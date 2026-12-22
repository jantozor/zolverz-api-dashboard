-- Step 07. Use the existing development database owner in pgAdmin.
-- This maintenance example rolls back. Never run on live. No external email or Auth0 calls.
BEGIN;

-- 1. Mira has a personal workspace and a login. Jon owns a separate customer record.
CREATE TEMP TABLE review_privacy ON COMMIT DROP AS
SELECT uuidv7() AS mira, uuidv7() AS jon, uuidv7() AS studio, uuidv7() AS shop,
       uuidv7() AS contact, uuidv7() AS colleague;
INSERT INTO iam.individuals(id, display_name, given_name, family_name, email, email_verified, locale)
SELECT mira, 'Mira Chen', 'Mira', 'Chen', mira || '@example.test', true, 'de' FROM review_privacy
UNION ALL SELECT jon, 'Jon', NULL, NULL, jon || '@example.test', true, 'en' FROM review_privacy
UNION ALL SELECT colleague, 'Alex', NULL, NULL, colleague || '@example.test', true, 'en' FROM review_privacy;
INSERT INTO iam.groups(id, name, main_manager_id)
SELECT studio, 'Studio', mira FROM review_privacy
UNION ALL SELECT shop, 'Shop', jon FROM review_privacy;
INSERT INTO iam.group_members(group_id, individual_id, role_id)
SELECT shop, mira, iam.system_role('member') FROM review_privacy
UNION ALL SELECT studio, colleague, iam.system_role('member') FROM review_privacy;
DO $$ BEGIN PERFORM iam.deactivate_person(colleague) FROM review_privacy; END $$;
INSERT INTO iam.permission_grants(individual_id, group_id, permissions)
SELECT mira, shop, iam.permission_mask('read') FROM review_privacy;
INSERT INTO catalog.elements(id, group_id, key, type, contact_kind, name)
SELECT contact, shop, 'customer', 'contacts', 'person', 'Mira Chen' FROM review_privacy;
INSERT INTO iam.auth_identities(subject, individual_id, provider)
SELECT 'demo|' || mira, mira, 'demo' FROM review_privacy;
INSERT INTO iam.api_keys(individual_id, name, key_hash, prefix)
SELECT mira, 'Planner', sha256(uuid_send(mira)), 'private-prefix' FROM review_privacy;
INSERT INTO iam.code_attempts(individual_id) SELECT mira FROM review_privacy;
INSERT INTO iam.group_codes(group_id, code_hash, purpose, role_id, expires_at, created_by)
SELECT studio, sha256(uuid_send(studio)), 'member', iam.system_role('member'), now()+interval '1 day', mira
FROM review_privacy;

SELECT doc #>> '{profile,display_name}' AS name, doc #>> '{logins,0,provider}' AS provider,
       doc #>> '{keys,0,name}' AS personal_key, jsonb_array_length(doc->'grants') AS grants,
       doc::text LIKE '%private-prefix%' AS exposed_prefix
FROM (SELECT iam.account_export(mira) AS doc FROM review_privacy) s;
-- Result:
-- | name      | provider | personal_key | grants | exposed_prefix |
-- |-----------+----------+--------------+--------+----------------|
-- | Mira Chen | demo     | Planner      |      1 | f              |
-- Inspection point. COMMIT here only to keep the active sample. Otherwise continue.

-- 2. A request can be cancelled. A direct terminal update is always rejected.
DO $$
DECLARE
    x review_privacy;
    request_time timestamptz;
    doc jsonb;
BEGIN
    SELECT * INTO x FROM review_privacy;
    doc := iam.account_export(x.mira);
    IF doc IS NULL OR doc::text ~ 'private-prefix|key_hash|demo[|]|Jon'
       OR jsonb_array_length(doc->'grants') <> 1 THEN RAISE EXCEPTION 'Export scope failed'; END IF;
    request_time := (iam.deactivate_person(x.mira, true)).deletion_requested_at;
    IF iam.erase_account(x.mira, request_time, clock_timestamp()) THEN RAISE EXCEPTION 'Too early'; END IF;
    PERFORM iam.set_deletion_request(x.mira, false);
    IF iam.erase_account(x.mira, request_time, clock_timestamp()) THEN RAISE EXCEPTION 'Cancelled'; END IF;
    PERFORM iam.set_deletion_request(x.mira, true);
    BEGIN
        UPDATE iam.individuals SET status = 'deleted', display_name = '', given_name = '', family_name = '',
            email = '', email_verified = false, deletion_requested_at = NULL WHERE id = x.mira;
        RAISE EXCEPTION 'Direct terminal update succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
END $$;

-- 3. Simulate 31 elapsed days only on Mira's synthetic request. This owner-only
-- block bypasses the request timestamp trigger for one statement in this session.
DO $$
BEGIN
    SET LOCAL session_replication_role = replica;
    UPDATE iam.individuals SET deletion_requested_at = now() - interval '744 hours'
    WHERE id = (SELECT mira FROM review_privacy);
    SET LOCAL session_replication_role = origin;
END $$;

DO $$
DECLARE
    x review_privacy;
    req timestamptz;
    accepted timestamptz;
    recipient text;
BEGIN
    SELECT * INTO x FROM review_privacy;
    SELECT deletion_requested_at INTO req FROM iam.individuals WHERE id = x.mira;
    IF iam.erase_account(x.mira, req, NULL)
       OR iam.erase_account(x.mira, req - interval '1 second', clock_timestamp())
       OR iam.erase_account(x.mira, req, req + interval '719 hours')
       OR iam.erase_account(x.mira, req, now() + interval '1 day') THEN
        RAISE EXCEPTION 'Missing, stale, premature or future receipt accepted';
    END IF;
    SELECT d.recipient INTO recipient FROM iam.due_accounts() d WHERE d.person = x.mira;
    IF NOT iam.note_delivery(x.mira, req, recipient, false) THEN RAISE EXCEPTION 'Missing attempt'; END IF;
    IF iam.erase_account(x.mira, req, clock_timestamp()) THEN RAISE EXCEPTION 'Unconfirmed delivery'; END IF;
    IF NOT iam.note_delivery(x.mira, req, recipient, false) THEN RAISE EXCEPTION 'Rejected retry'; END IF;
    IF (SELECT attempts FROM iam.deletion_delivery WHERE individual_id = x.mira) <> 2
       THEN RAISE EXCEPTION 'Missing retry'; END IF;
    IF NOT iam.note_delivery(x.mira, req, recipient, true) THEN RAISE EXCEPTION 'No receipt'; END IF;
    SELECT d.accepted_at INTO accepted FROM iam.deletion_delivery d WHERE d.individual_id = x.mira;
    -- Alex returns during Mira's waiting period. The workspace needs a handover again.
    PERFORM iam.reactivate_person(x.colleague);
    IF iam.erase_account(x.mira, req, accepted) THEN RAISE EXCEPTION 'Handover bypassed'; END IF;
    PERFORM iam.deactivate_person(x.colleague);
    IF NOT iam.erase_account(x.mira, req, accepted) THEN RAISE EXCEPTION 'Due request skipped'; END IF;
    IF iam.erase_account(x.mira, req, accepted) THEN RAISE EXCEPTION 'Repeated erasure'; END IF;
END $$;

SELECT i.status, i.display_name = '' AND i.email = '' AS cleared, i.locale, i.time_zone,
       g.status AS studio, e.name AS customer
FROM review_privacy x JOIN iam.individuals i ON i.id = x.mira
JOIN iam.groups g ON g.id = x.studio JOIN catalog.elements e ON e.id = x.contact;
-- Result:
-- | status  | cleared | locale | time_zone     | studio   | customer  |
-- |---------+---------+--------+---------------+----------+-----------|
-- | deleted | t       | de     | Europe/Berlin | archived | Mira Chen |

DO $$
DECLARE x review_privacy;
BEGIN
    SELECT * INTO x FROM review_privacy;
    IF iam.account_export(x.mira) IS NOT NULL OR iam.account_export(x.jon) IS NULL
       OR EXISTS (SELECT FROM iam.api_keys WHERE individual_id = x.mira)
       OR EXISTS (SELECT FROM iam.auth_identities WHERE individual_id = x.mira)
       OR EXISTS (SELECT FROM iam.code_attempts WHERE individual_id = x.mira)
       OR EXISTS (SELECT FROM iam.group_codes WHERE created_by = x.mira)
       OR EXISTS (SELECT FROM iam.permission_grants WHERE individual_id = x.mira)
       OR EXISTS (SELECT FROM iam.group_members WHERE individual_id = x.mira AND group_id = x.shop)
       OR NOT EXISTS (SELECT FROM catalog.elements WHERE id = x.contact AND name = 'Mira Chen')
       OR NOT EXISTS (SELECT FROM iam.erasures WHERE individual_id = x.mira) THEN
        RAISE EXCEPTION 'Credential cleanup or isolation failed';
    END IF;
    BEGIN
        PERFORM iam.reactivate_person(x.mira);
        RAISE EXCEPTION 'Recovery succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        INSERT INTO iam.auth_identities(subject, individual_id, provider) VALUES ('new|' || x.mira, x.mira, 'new');
        RAISE EXCEPTION 'Reattachment succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        PERFORM iam.provision_login('demo|' || x.mira, x.mira || '@example.test', true);
        RAISE EXCEPTION 'Silent provisioning succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
END $$;

-- 4. Both old snapshots have the same actor. Only one describes Mira.
DO $$
DECLARE
    x review_privacy;
    own_event bigint;
    other_event bigint;
BEGIN
    SELECT * INTO x FROM review_privacy;
    INSERT INTO iam.audit_events(actor_id, action, details)
    VALUES (x.mira, 'individuals.update', jsonb_build_object('old', jsonb_build_object('id', x.mira, 'email', 'legacy-private')))
    RETURNING id INTO own_event;
    INSERT INTO iam.audit_events(actor_id, action, details)
    VALUES (x.mira, 'individuals.update', jsonb_build_object('new', jsonb_build_object('id', x.jon, 'email', 'unchanged')))
    RETURNING id INTO other_event;
    IF iam.redact_account_events(x.mira, ARRAY[own_event, other_event]) <> 1 THEN
        RAISE EXCEPTION 'Wrong audit scope';
    END IF;
    IF (SELECT details FROM iam.audit_events WHERE id = own_event) <> '{"redacted": true}'::jsonb
       OR (SELECT details #>> '{new,email}' FROM iam.audit_events WHERE id = other_event) <> 'unchanged'
       OR EXISTS (SELECT FROM iam.audit_events WHERE action = 'iam.redact_account_events' AND details::text LIKE '%legacy-private%')
       THEN RAISE EXCEPTION 'Redaction failed'; END IF;

    -- The synthetic event is over 250 years old. Refuse to touch any other event.
    INSERT INTO iam.audit_events(occurred_at, action) VALUES (now() - interval '100001 days', 'api_keys.delete');
    IF iam.expire_events('api_keys.delete') <> 0 OR iam.expire_events('api_keys.delete', 100000) <> 1
        THEN RAISE EXCEPTION 'Unexpected retention preview'; END IF;
    IF iam.expire_events('api_keys.delete', 100000, true) <> 1 THEN RAISE EXCEPTION 'Expected one expiry'; END IF;
END $$;

-- 5. Only explicit registration with a fresh verified login creates a new UUID.
DO $$
DECLARE x review_privacy; fresh uuid;
BEGIN
    SELECT * INTO x FROM review_privacy;
    BEGIN
        PERFORM iam.register_again('demo|' || x.mira, x.mira || '@example.test', 'Mira', now() - interval '1 day');
        RAISE EXCEPTION 'Stale token accepted';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    fresh := iam.register_again('demo|' || x.mira, x.mira || '@example.test', 'Mira', clock_timestamp());
    IF fresh = x.mira OR EXISTS (SELECT FROM iam.group_members WHERE individual_id = fresh)
       OR EXISTS (SELECT FROM iam.permission_grants WHERE individual_id = fresh)
       OR EXISTS (SELECT FROM iam.api_keys WHERE individual_id = fresh)
       OR NOT EXISTS (SELECT FROM iam.individuals WHERE id = x.mira AND status = 'deleted')
       OR iam.login_retired('demo|' || x.mira) THEN RAISE EXCEPTION 'Registration reused history'; END IF;
    RAISE NOTICE 'Privacy example passed';
END $$;
-- Expected: Privacy example passed. Discard the maintenance exercise.
ROLLBACK;
