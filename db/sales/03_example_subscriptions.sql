-- Step 06. Use the existing runtime login in a disposable development database.
-- One pgAdmin tab. Inspect through section 5 or run the entire file to roll back.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

-- 1. Free is automatic. No customer subscription row or IAM role is required.
SELECT key AS plan, feature_mask, (feature_mask & sales.feature_mask('catalog_csv_export')) <> 0 AS csv
FROM sales.subscription_plans ORDER BY key;
-- Result:
-- | plan     | feature_mask | csv |
-- |----------+--------------+-----|
-- | company  |            1 | t   |
-- | free     |            0 | f   |
-- | personal |            1 | t   |

CREATE TEMP TABLE demo ON COMMIT DROP AS
SELECT uuidv7() AS jo, uuidv7() AS mia, uuidv7() AS sam, uuidv7() AS west, uuidv7() AS crew,
       uuidv7() AS east, uuidv7() AS buyer, uuidv7() AS product, iam.system_group_id() AS platform;
INSERT INTO iam.individuals(id, display_name, email)
SELECT id, label, id || '@example.test' FROM demo
CROSS JOIN LATERAL (VALUES (jo,'Jo'),(mia,'Mia'),(sam,'Sam')) people(id,label);
SELECT set_config('iam.actor_id',jo::text,true), set_config('iam.key_id','',true) FROM demo;
INSERT INTO iam.groups(id,name,main_manager_id)
SELECT west,'West Builders',jo FROM demo UNION ALL SELECT crew,'Site crew',jo FROM demo
UNION ALL SELECT east,'East Builders',jo FROM demo;
INSERT INTO iam.group_members(group_id,individual_id,role_id)
SELECT crew,mia,iam.system_role('member') FROM demo UNION ALL SELECT east,sam,iam.system_role('member') FROM demo;
INSERT INTO iam.group_subgroups(parent_id,child_id,role_id)
SELECT west,crew,iam.system_role('member') FROM demo;

-- 2. A complimentary Company term for West. Its crew members benefit only
-- when working in West. Back-to-back periods meet exactly at now().
INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
SELECT 'company',west,now()-interval '7 days',now(),'Pilot week' FROM demo
UNION ALL SELECT 'company',west,now(),now()+interval '30 days','Builder trial' FROM demo
UNION ALL SELECT 'company',east,now()+interval '1 day',now()+interval '8 days','Future trial' FROM demo;
SELECT label, sales.features_for(person_id, target) AS features
FROM demo CROSS JOIN LATERAL (VALUES
    ('Jo in West',jo,west), ('Mia in West',mia,west), ('Mia in crew',mia,crew),
    ('Sam in East',sam,east), ('Sam outside West',sam,west)
) cases(label,person_id,target) ORDER BY label COLLATE "C";
-- Result:
-- | label            | features |
-- |------------------+----------|
-- | Jo in West       |        1 |
-- | Mia in West      |        1 |
-- | Mia in crew      |        0 |
-- | Sam in East      |        0 |
-- | Sam outside West |        0 |

-- 3. Sam buys a monthly Personal plan. Use a unique platform SKU on every run.
INSERT INTO catalog.elements(id,group_id,key,type,name,contact_kind)
SELECT buyer,platform,'buyer_'||replace(buyer::text,'-',''),'contacts'::catalog.element_type,
       'Sam (billing contact)','person'::catalog.contact_kind FROM demo
UNION ALL SELECT product,platform,'personal_'||replace(product::text,'-',''),'products','Personal monthly',NULL FROM demo;
INSERT INTO sales.products(product_id,group_id,sku) SELECT product,platform,'SUB-'||product FROM demo;
INSERT INTO sales.subscription_offers(product_id,plan_key,months) SELECT product,'personal',1 FROM demo;
INSERT INTO sales.prices(product_id,currency,amount) SELECT product,'EUR',12 FROM demo;
INSERT INTO sales.orders(group_id,buyer_id) SELECT platform,buyer FROM demo;
INSERT INTO sales.order_lines(order_id,price_id,quantity)
SELECT o.id,p.id,1 FROM demo JOIN sales.orders o ON o.buyer_id=buyer JOIN sales.prices p ON p.product_id=product;
INSERT INTO sales.document_versions(group_id,order_id)
SELECT platform,id FROM demo JOIN sales.orders ON buyer_id=buyer;
INSERT INTO sales.invoices(order_id,due_on)
SELECT id,current_date+7 FROM demo JOIN sales.orders ON buyer_id=buyer;
CREATE TEMP TABLE purchase ON COMMIT DROP AS
SELECT l.id AS line,i.id AS bill FROM demo JOIN sales.orders o ON o.buyer_id=buyer
JOIN sales.order_lines l ON l.order_id=o.id JOIN sales.invoices i ON i.order_id=o.id;
INSERT INTO sales.invoice_lines(order_line_id,invoice_id) SELECT line,bill FROM purchase;
INSERT INTO sales.document_versions(group_id,invoice_id) SELECT platform,bill FROM demo CROSS JOIN purchase;
SELECT sales.record_payment(platform,bill,'transfer-1','EUR',5) FROM demo CROSS JOIN purchase;
DO $$
BEGIN
    INSERT INTO sales.subscriptions(plan_key,individual_id,paid_line_id,starts_at,ends_at)
    SELECT 'personal',sam,line,now(),now()+interval '1 month' FROM demo CROSS JOIN purchase;
    RAISE EXCEPTION 'Accepted partial payment';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: partial payment';
END $$;
SELECT sales.record_payment(platform,bill,'transfer-2','EUR',7) FROM demo CROSS JOIN purchase;
INSERT INTO sales.subscriptions(plan_key,individual_id,paid_line_id,starts_at,ends_at)
SELECT 'personal',sam,line,now(),now()+interval '1 month' FROM demo CROSS JOIN purchase;
UPDATE sales.subscriptions SET renewal_cancelled_at=clock_timestamp()
WHERE paid_line_id=(SELECT line FROM purchase);
SELECT plan_key, renewal_cancelled_at IS NOT NULL AS cancelled, sales.features_for(sam,east) AS still_covered
FROM sales.subscriptions JOIN demo ON individual_id=sam;
-- Result:
-- | plan_key | cancelled | still_covered |
-- |----------+-----------+---------------|
-- | personal | t         |             1 |

-- 4. Simulated keys. No real credentials or external calls. A feature bit
-- cannot restore a permission omitted from a personal API key.
CREATE TEMP TABLE sample_keys (label text, kid bigint) ON COMMIT DROP;
SELECT set_config('iam.actor_id',sam::text,true) FROM demo;
WITH k AS (
    INSERT INTO iam.api_keys(name,individual_id,key_hash,prefix)
    SELECT 'Restricted script',sam,sha256(convert_to(sam::text,'UTF8')),'demo' FROM demo RETURNING id
) INSERT INTO sample_keys SELECT 'Personal key',id FROM k;
SELECT a.key_id FROM demo CROSS JOIN sample_keys
CROSS JOIN LATERAL iam.assign_api_key(east,iam.system_role('member'),0::bigint,p_key=>kid) a;
SELECT set_config('iam.actor_id',jo::text,true) FROM demo;
INSERT INTO sample_keys
SELECT 'West group key',a.key_id FROM demo CROSS JOIN LATERAL iam.assign_api_key(
    west,iam.system_role('member'),p_name=>'West export',
    p_hash=>sha256(convert_to(west::text,'UTF8')),p_prefix=>'demo',p_valid=>interval '7 days') a;

CREATE TEMP TABLE results ON COMMIT DROP AS
SELECT label, (iam.mask_in(person_id,target,kid) & iam.permission_mask('read')) <> 0 AS can_read,
       (sales.features_for(person_id,target,kid) & sales.feature_mask('catalog_csv_export')) <> 0 AS has_csv
FROM demo CROSS JOIN LATERAL (VALUES
    ('Free crew',mia,crew,NULL::bigint),
    ('Inherited member',mia,west,NULL),
    ('Personal key',sam,east,(SELECT kid FROM sample_keys WHERE label='Personal key')),
    ('Sam',sam,east,NULL),
    ('West group key',NULL,west,(SELECT kid FROM sample_keys WHERE label='West group key'))
) checks(label,person_id,target,kid);
SELECT *,can_read AND has_csv AS may_export FROM results ORDER BY label COLLATE "C";
-- Result:
-- | label            | can_read | has_csv | may_export |
-- |------------------+----------+---------+------------|
-- | Free crew        | t        | f       | f          |
-- | Inherited member | t        | t       | t          |
-- | Personal key     | f        | t       | f          |
-- | Sam              | t        | t       | t          |
-- | West group key   | t        | t       | t          |

-- 5. The private explanation stays on the period. Audit keeps IDs and dates.
SELECT action,count(*) AS events,bool_and(actor_id=jo) AS actor_ok,
       bool_or(details::text LIKE '%Builder trial%') AS copied_reason
FROM iam.audit_events CROSS JOIN demo
WHERE actor_id=jo AND action LIKE 'subscriptions.%' GROUP BY action ORDER BY action;
-- Result:
-- | action               | events | actor_ok | copied_reason |
-- |----------------------+--------+----------+---------------|
-- | subscriptions.insert |      4 | t        | f             |
-- | subscriptions.update |      1 | t        | f             |
SET CONSTRAINTS ALL IMMEDIATE;
-- Inspection point. Stop and COMMIT; only to keep the sample in development.
-- Otherwise continue through the rejection checks and ROLLBACK.

-- 6. Check membership, keys, expiry, overlap and the funding source.
DO $$
DECLARE
    w demo%ROWTYPE;
    group_key bigint;
BEGIN
    SELECT * INTO STRICT w FROM demo;
    SELECT kid INTO STRICT group_key FROM sample_keys WHERE label='West group key';
    IF (SELECT count(*) FROM results WHERE can_read AND has_csv) <> 3
       OR NOT EXISTS (SELECT FROM results WHERE label='Personal key' AND NOT can_read AND has_csv)
       OR sales.features_for(w.mia,w.west) <> 1 OR sales.features_for(w.mia,w.crew) <> 0
       OR sales.features_for(w.jo,w.east) <> 0 OR sales.features_for(w.sam,w.west,group_key) <> 0
       OR sales.features_for(NULL,w.east,group_key) <> 0 OR sales.features_for(NULL,w.west,group_key) <> 1
       OR (SELECT count(*) FROM iam.audit_events WHERE action LIKE 'subscriptions.%'
           AND actor_id=w.jo AND details::text NOT LIKE '%Builder trial%') <> 5 THEN
        RAISE EXCEPTION 'Unexpected coverage, key scope or audit';
    END IF;
    INSERT INTO sales.subscriptions(plan_key,individual_id,starts_at,ends_at,reason)
    VALUES ('personal',w.jo,now()-interval '1 month',now(),'Expired');
    IF sales.features_for(w.jo,w.east) <> 0 THEN RAISE EXCEPTION 'Expired term active'; END IF;
    UPDATE iam.individuals SET status='suspended' WHERE id=w.mia;
    IF sales.features_for(w.mia,w.west) <> 0 THEN RAISE EXCEPTION 'Suspended member covered'; END IF;
    UPDATE iam.api_keys SET revoked_at=clock_timestamp() WHERE id=group_key;
    IF sales.features_for(NULL,w.west,group_key) <> 0 THEN RAISE EXCEPTION 'Revoked key covered'; END IF;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
        VALUES ('company',w.west,now(),now()+interval '1 day','Duplicate');
        RAISE EXCEPTION 'Accepted overlap';
    EXCEPTION WHEN exclusion_violation THEN RAISE NOTICE 'Expected rejection: overlap';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
        VALUES ('personal',w.crew,now(),now()+interval '1 day','Wrong scope');
        RAISE EXCEPTION 'Accepted wrong beneficiary';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong beneficiary';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
        VALUES ('company',w.crew,now(),now()+interval '1 day',' ');
        RAISE EXCEPTION 'Accepted missing reason';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: missing reason';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
        VALUES ('company',w.crew,now(),'infinity','Unlimited');
        RAISE EXCEPTION 'Accepted open-ended grant';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: open-ended grant';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
        VALUES ('company',w.crew,now(),now(),'Empty');
        RAISE EXCEPTION 'Accepted empty interval';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: empty interval';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,individual_id,paid_line_id,starts_at,ends_at)
        SELECT 'personal',w.jo,line,now(),now()+interval '1 year' FROM purchase;
        RAISE EXCEPTION 'Accepted wrong paid duration';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong paid duration';
    END;
    BEGIN
        INSERT INTO sales.subscriptions(plan_key,individual_id,paid_line_id,starts_at,ends_at)
        SELECT 'personal',w.jo,line,now(),now()+interval '1 month' FROM purchase;
        RAISE EXCEPTION 'Accepted reused paid line';
    EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'Expected rejection: reused paid line';
    END;
    BEGIN
        PERFORM sales.feature_mask('unknown_service');
        RAISE EXCEPTION 'Accepted unknown feature';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: unknown feature';
    END;
    BEGIN
        UPDATE sales.subscription_plans SET feature_mask=1 WHERE key='free';
        RAISE EXCEPTION 'Accepted mask edit';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: mask edit';
    END;
    BEGIN
        UPDATE sales.subscriptions SET ends_at=ends_at+interval '1 month' WHERE group_id=w.west;
        RAISE EXCEPTION 'Accepted term extension';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: term extension';
    END;
    RAISE NOTICE 'Subscription checks passed';
END $$;
ROLLBACK;
