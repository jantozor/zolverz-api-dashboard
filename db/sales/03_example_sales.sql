-- Step 05. Use the ordinary development login in one pgAdmin Query Tool.
-- Run through section 5 to inspect or keep the example. The full file rolls back.
-- Illustrative EUR prices only. No charges, messages or external services.
BEGIN;
SET LOCAL TIME ZONE 'UTC';

-- 1. Olivia sells to a company that has no login. East is a different tenant.
CREATE TEMP TABLE shop ON COMMIT DROP AS
SELECT uuidv7() AS person, uuidv7() AS west, uuidv7() AS east, uuidv7() AS buyer,
       uuidv7() AS watch, uuidv7() AS tv, uuidv7() AS outsider,
       CASE WHEN iam.default_language() = 'de' THEN 'es' ELSE 'de' END AS alt;
INSERT INTO iam.individuals(id, display_name, email)
SELECT person, 'Olivia Chen', person || '@example.test' FROM shop;
SELECT set_config('iam.actor_id', person::text, true), set_config('iam.key_id', '', true) FROM shop;
INSERT INTO iam.groups(id, name, main_manager_id)
SELECT west, 'West Shop', person FROM shop UNION ALL SELECT east, 'East Shop', person FROM shop;
INSERT INTO catalog.elements(id, group_id, key, type, contact_kind, name)
SELECT buyer, west, 'acme', 'contacts'::catalog.element_type, 'company'::catalog.contact_kind, 'Acme Studio' FROM shop
UNION ALL SELECT uuidv7(), east, 'east_buyer', 'contacts', 'company', 'East Studio' FROM shop;
INSERT INTO catalog.elements(id, group_id, key, type, name, description)
SELECT watch, west, 'watch', 'products'::catalog.element_type, 'Field Watch', 'Steel case' FROM shop
UNION ALL SELECT tv, west, 'tv', 'products', 'Smart TV', '32 inches' FROM shop
UNION ALL SELECT outsider, east, 'radio', 'products', 'Radio', NULL FROM shop;
INSERT INTO catalog.element_translations(element_id, lang, name, description)
SELECT watch, alt, 'Armbanduhr', 'Stahl' FROM shop
UNION ALL SELECT watch, alt || '-AT', 'Felduhr', NULL FROM shop;

INSERT INTO sales.products(product_id, group_id, sku)
SELECT watch, west, 'W40' FROM shop UNION ALL SELECT tv, west, 'TV32' FROM shop;
INSERT INTO sales.prices(product_id, currency, amount)
SELECT watch, 'EUR', 40 FROM shop UNION ALL SELECT tv, 'EUR', 300 FROM shop;
INSERT INTO sales.payment_terms(group_id, body) SELECT west, 'Pay by bank transfer' FROM shop;
INSERT INTO sales.payment_term_translations(term_id, lang, body)
SELECT id, alt, 'Per Überweisung bezahlen' FROM sales.payment_terms JOIN shop ON group_id = west;

SELECT sku, e.name, currency, amount FROM sales.products s
JOIN catalog.elements e ON e.id = s.product_id JOIN sales.prices p ON p.product_id = e.id
JOIN shop ON s.group_id = west ORDER BY sku;
-- Result:
-- | sku  | name        | currency | amount |
-- |------+-------------+----------+--------|
-- | TV32 | Smart TV    | EUR      |    300 |
-- | W40  | Field Watch | EUR      |     40 |

-- 2. A backend transaction will choose the buyer, prices and language.
-- Use ordinary inserts here. Never infer the buyer from the signed-in actor.
INSERT INTO sales.orders(group_id, buyer_id, term_id)
SELECT west, buyer, id FROM shop JOIN sales.payment_terms ON group_id = west;
CREATE TEMP TABLE agreement ON COMMIT DROP AS
SELECT id AS sale FROM sales.orders JOIN shop ON group_id = west;

-- Resolve the entire basket at once. A route must check that every requested
-- SKU was found. An unknown SKU cannot be detected from rows never submitted.
INSERT INTO sales.order_lines(order_id, price_id, quantity)
SELECT o.id, price.id, basket.qty
FROM agreement JOIN sales.orders o ON o.id = sale
CROSS JOIN (VALUES ('W40', 2), ('TV32', 1)) basket(sku, qty)
JOIN sales.products s ON s.group_id = o.group_id AND s.sku = basket.sku AND s.active
JOIN LATERAL (
    SELECT id FROM sales.prices WHERE product_id = s.product_id
        AND currency = 'EUR' AND valid_from <= o.confirmed_at ORDER BY valid_from DESC LIMIT 1
) price ON true;

-- Freeze the first version before commit. No totals or customer wording supplied.
INSERT INTO sales.document_versions(group_id, order_id)
SELECT west, sale FROM shop CROSS JOIN agreement;
CREATE TEMP TABLE purchased ON COMMIT DROP AS
SELECT s.sku, l.id AS line_id, l.quantity, p.amount AS unit_price, l.quantity * p.amount AS subtotal
FROM agreement JOIN sales.order_lines l ON l.order_id = sale
JOIN sales.prices p ON p.id = l.price_id JOIN sales.products s ON s.product_id = p.product_id;
SELECT sku, quantity, unit_price, subtotal FROM purchased ORDER BY sku;
-- Result:
-- | sku  | quantity | unit_price | subtotal |
-- |------+----------+------------+----------|
-- | TV32 |        1 |        300 |      300 |
-- | W40  |        2 |         40 |       80 |

-- Edit today's offer BEFORE invoicing. These changes apply to future orders.
INSERT INTO sales.prices(product_id, currency, amount) SELECT watch, 'EUR', 45 FROM shop;
UPDATE catalog.elements SET name = 'New watch' WHERE id = (SELECT watch FROM shop);
UPDATE catalog.element_translations SET name = 'Neu' WHERE element_id = (SELECT watch FROM shop);
UPDATE sales.payment_term_translations SET body = 'Neue Bedingungen'
WHERE term_id IN (SELECT id FROM sales.payment_terms JOIN shop ON group_id = west);

-- 3. Issue two invoices from one order. Request another language without billing again.
-- Create one invoice for each complete line. A second allocation of the same
-- line fails even if the two transactions overlap.
DO $$
DECLARE
    line bigint;
    bill_id bigint;
BEGIN
    FOR line IN SELECT line_id FROM purchased LOOP
        INSERT INTO sales.invoices(order_id, due_on)
        SELECT sale, current_date + 14 FROM agreement RETURNING id INTO bill_id;
        INSERT INTO sales.invoice_lines(invoice_id, order_line_id) VALUES (bill_id, line);
        INSERT INTO sales.document_versions(group_id, invoice_id, lang)
        SELECT west, bill_id, alt || '-AT' FROM shop;
    END LOOP;
END $$;
CREATE TEMP TABLE bills ON COMMIT DROP AS
SELECT sku, invoice_id AS bill FROM sales.invoice_lines JOIN purchased ON line_id = order_line_id;
CREATE TEMP TABLE issued ON COMMIT DROP AS
SELECT d.id AS original, b.bill, b.sku FROM bills b JOIN sales.document_versions d ON d.invoice_id = b.bill;

-- Additional languages belong to the same invoice. No new allocation or receipt.
INSERT INTO sales.document_versions(group_id, invoice_id, lang)
SELECT west, bill, alt || '-CH' FROM shop CROSS JOIN bills WHERE sku = 'W40'
UNION ALL SELECT west, bill, 'fr' FROM shop CROSS JOIN bills WHERE sku = 'W40';

SELECT b.sku, d.lang, content #>> '{lines,0,lang}' AS resolved,
       content #>> '{lines,0,name}' AS title, content #>> '{lines,0,description}' AS description,
       content->>'terms_lang' AS terms_lang, content->>'total' AS total
FROM bills b JOIN sales.document_versions d ON d.invoice_id = b.bill ORDER BY b.sku, d.lang;
-- Result with the template default (blank description means SQL NULL):
-- | sku  | lang  | resolved | title       | description | terms_lang | total |
-- |------+-------+----------+-------------+-------------+------------+-------|
-- | TV32 | de-AT | en       | Smart TV    | 32 inches   | de         |   300 |
-- | W40  | de-AT | de-AT    | Felduhr     |             | de         |    80 |
-- | W40  | de-CH | de       | Armbanduhr  | Stahl       | de         |    80 |
-- | W40  | fr    | en       | Field Watch | Steel case  | en         |    80 |

-- 4. Correct just the printed buyer name in one language, keeping both versions.
INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
SELECT group_id, invoice_id, lang, id, 'Correct printed company name',
       content || '{"buyer":"Acme Studio Ltd"}'
FROM sales.document_versions JOIN issued ON id = original WHERE sku = 'W40';
SELECT revision, previous_id IS NOT NULL AS corrected, content->>'buyer' AS buyer,
       content->>'terms' AS terms, content->>'total' AS total
FROM sales.document_versions d JOIN issued ON invoice_id = bill CROSS JOIN shop
WHERE sku = 'W40' AND d.lang = alt || '-AT' ORDER BY revision;
-- Result:
-- | revision | corrected | buyer           | terms                    | total |
-- |----------+-----------+-----------------+--------------------------+-------|
-- |        1 | f         | Acme Studio     | Per Überweisung bezahlen |    80 |
-- |        2 | t         | Acme Studio Ltd | Per Überweisung bezahlen |    80 |

-- 5. Two receipts for one invoice. Check the first balance before paying the rest.
SELECT sales.record_payment(west, bill, 'bank-1', 'EUR', 50) FROM shop CROSS JOIN bills WHERE sku = 'W40';
SELECT currency, total, paid, outstanding FROM bills
CROSS JOIN LATERAL sales.invoice_balance(bill) WHERE sku = 'W40';
-- Result:
-- | currency | total | paid | outstanding |
-- |----------+-------+------+-------------|
-- | EUR      |    80 |   50 |          30 |
SELECT sales.record_payment(west, bill, 'bank-2', 'EUR', 30) FROM shop CROSS JOIN bills WHERE sku = 'W40';
SELECT sku, currency, total, paid, outstanding FROM bills
CROSS JOIN LATERAL sales.invoice_balance(bill) ORDER BY sku;
-- Result:
-- | sku  | currency | total | paid | outstanding |
-- |------+----------+-------+------+-------------|
-- | TV32 | EUR      |   300 |    0 |         300 |
-- | W40  | EUR      |    80 |   80 |           0 |

SELECT action, count(*) AS events, bool_and(actor_id = person AND group_id = west) AS attributed
FROM iam.audit_events CROSS JOIN shop
WHERE actor_id = person AND action IN ('document_versions.insert', 'payments.insert')
GROUP BY action ORDER BY action;
-- Result:
-- | action                   | events | attributed |
-- |--------------------------+--------+------------|
-- | document_versions.insert |      6 | t          |
-- | payments.insert          |      2 | t          |

-- Exercise the commit-time checks even when running the rollback example.
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;

-- Inspection point. Stop here and run COMMIT; to keep these samples in development.
-- Otherwise continue to test rejected operations and roll everything back.

-- 6. Check receipts, attribution and the issued record before deliberately failing writes.
DO $$
DECLARE
    w shop%ROWTYPE;
    watch_bill issued%ROWTYPE;
    tv_bill bigint;
    sale_id bigint;
    revision_id bigint;
    other_order bigint;
    other_line bigint;
    term bigint;
    test_order bigint;
    test_invoice bigint;
    current_price bigint;
    tv_price bigint;
BEGIN
    SELECT * INTO STRICT w FROM shop;
    SELECT * INTO STRICT watch_bill FROM issued WHERE sku = 'W40';
    SELECT bill INTO STRICT tv_bill FROM issued WHERE sku = 'TV32';
    SELECT sale INTO STRICT sale_id FROM agreement;
    SELECT id INTO STRICT term FROM sales.payment_terms WHERE group_id = w.west;
    SELECT id INTO STRICT revision_id FROM sales.document_versions
    WHERE invoice_id = watch_bill.bill AND lang = w.alt || '-AT' ORDER BY revision DESC LIMIT 1;
    IF NOT EXISTS (SELECT FROM sales.document_versions WHERE id = revision_id
            AND previous_id = watch_bill.original AND revision = 2 AND actor_id = w.person
            AND content->>'buyer' = 'Acme Studio Ltd' AND content->>'total' = '80'
            AND content->>'terms' = 'Per Überweisung bezahlen')
       OR NOT EXISTS (SELECT FROM sales.document_versions WHERE id = watch_bill.original
            AND content->>'buyer' = 'Acme Studio' AND content #>> '{lines,0,name}' = 'Felduhr'
            AND content #> '{lines,0,description}' = 'null'::jsonb)
       OR NOT EXISTS (SELECT FROM sales.document_versions WHERE invoice_id = watch_bill.bill
            AND lang = w.alt || '-CH' AND content #>> '{lines,0,name}' = 'Armbanduhr')
       OR NOT EXISTS (SELECT FROM sales.document_versions WHERE invoice_id = watch_bill.bill
            AND lang = 'fr' AND content #>> '{lines,0,name}' = 'Field Watch')
       OR NOT EXISTS (SELECT FROM sales.document_versions WHERE order_id = sale_id
            AND content->>'total' = '380' AND content->>'currency' = 'EUR') THEN
        RAISE EXCEPTION 'Frozen order, translation or correction changed';
    END IF;
    IF NOT EXISTS (SELECT FROM sales.invoice_balance(watch_bill.bill) WHERE paid = 80 AND outstanding = 0)
       OR NOT EXISTS (SELECT FROM sales.invoice_balance(tv_bill) WHERE paid = 0 AND outstanding = 300)
       OR (SELECT count(*) FROM iam.audit_events WHERE actor_id = w.person AND group_id = w.west
           AND action = 'document_versions.insert') <> 6
       OR (SELECT count(*) FROM iam.audit_events WHERE actor_id = w.person AND group_id = w.west
           AND action = 'payments.insert') <> 2
       OR EXISTS (SELECT FROM iam.audit_events WHERE group_id = w.west
           AND details::text ~ 'Acme|Olivia|bank-|W40|Felduhr') THEN
        RAISE EXCEPTION 'Unexpected balance or audit';
    END IF;

    -- A later order uses the new price and name. Old invoices remain unchanged.
    SELECT id INTO STRICT current_price FROM sales.prices WHERE product_id = w.watch AND amount = 45;
    INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO other_order;
    INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (other_order, current_price, 1)
    RETURNING id INTO other_line;
    INSERT INTO sales.document_versions(group_id, order_id) VALUES (w.west, other_order);
    IF NOT EXISTS (SELECT FROM sales.document_versions WHERE order_id = other_order
            AND content->>'total' = '45' AND content #>> '{lines,0,name}' = 'New watch'
            AND content->>'terms' IS NULL) THEN
        RAISE EXCEPTION 'New order missed the new offer';
    END IF;

    -- Every nested block should fail with the specified constraint or privilege error.
    BEGIN
        INSERT INTO sales.products(product_id, group_id, sku) VALUES (w.outsider, w.west, 'X');
        RAISE EXCEPTION 'Accepted cross-group product';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong owner';
    END;
    BEGIN
        INSERT INTO sales.products(product_id, group_id, sku) VALUES (w.buyer, w.west, 'X');
        RAISE EXCEPTION 'Accepted contact as product';
    EXCEPTION WHEN foreign_key_violation THEN RAISE NOTICE 'Expected rejection: wrong type';
    END;
    BEGIN
        INSERT INTO sales.payment_term_translations VALUES (term, iam.default_language(), 'Default');
        RAISE EXCEPTION 'Accepted default translation';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: default translation';
    END;
    BEGIN
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, (SELECT id FROM catalog.elements WHERE group_id = w.east AND type = 'contacts')) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        INSERT INTO sales.document_versions(group_id, order_id) VALUES (w.west, test_order);
        RAISE EXCEPTION 'Accepted wrong buyer';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong buyer';
    END;
    BEGIN
        INSERT INTO sales.payment_terms(group_id,body) VALUES (w.east,'East only') RETURNING id INTO term;
        INSERT INTO sales.orders(group_id,buyer_id,term_id) VALUES (w.west,w.buyer,term) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        INSERT INTO sales.document_versions(group_id, order_id) VALUES (w.west, test_order);
        RAISE EXCEPTION 'Accepted wrong terms';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong terms';
    END;
    BEGIN
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.document_versions(group_id, order_id) VALUES (w.west, test_order);
        RAISE EXCEPTION 'Accepted empty order';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: empty order';
    END;
    BEGIN
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        SET CONSTRAINTS ALL IMMEDIATE;
        RAISE EXCEPTION 'Accepted unconfirmed order at commit';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: unconfirmed order at commit';
    END;
    BEGIN
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 0);
        RAISE EXCEPTION 'Accepted quantity';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: quantity';
    END;
    BEGIN
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, (SELECT id FROM sales.prices WHERE product_id=w.watch AND amount=40), 1);
        RAISE EXCEPTION 'Accepted old price';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: old price';
    END;
    BEGIN
        UPDATE sales.products SET active = false WHERE product_id = w.watch;
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        RAISE EXCEPTION 'Accepted inactive offer';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: inactive offer';
    END;
    BEGIN
        INSERT INTO sales.prices(product_id, currency, amount) VALUES (w.tv, 'USD', 330) RETURNING id INTO tv_price;
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        INSERT INTO sales.order_lines(order_id,price_id,quantity) VALUES(test_order,tv_price,1);
        INSERT INTO sales.document_versions(group_id, order_id) VALUES (w.west, test_order);
        RAISE EXCEPTION 'Accepted mixed currencies';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: mixed currencies';
    END;
    BEGIN
        INSERT INTO sales.products(product_id, group_id, sku) VALUES (w.outsider, w.east, 'RADIO');
        INSERT INTO sales.prices(product_id,currency,amount) VALUES(w.outsider,'EUR',12) RETURNING id INTO current_price;
        INSERT INTO sales.orders(group_id, buyer_id) VALUES (w.west, w.buyer) RETURNING id INTO test_order;
        INSERT INTO sales.order_lines(order_id, price_id, quantity) VALUES (test_order, current_price, 1);
        RAISE EXCEPTION 'Accepted another seller’s price';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: another seller’s price';
    END;
    BEGIN
        INSERT INTO sales.order_lines(order_id,price_id,quantity)
        SELECT other_order,id,1 FROM sales.prices WHERE product_id = w.tv;
        RAISE EXCEPTION 'Accepted late order line';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: late order line';
    END;
    BEGIN
        INSERT INTO sales.invoices(order_id, due_on) VALUES (sale_id, current_date) RETURNING id INTO test_invoice;
        INSERT INTO sales.document_versions(group_id,invoice_id) VALUES (w.west,test_invoice);
        RAISE EXCEPTION 'Accepted empty invoice';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: empty invoice';
    END;
    BEGIN
        INSERT INTO sales.invoices(order_id, due_on) VALUES (sale_id, current_date) RETURNING id INTO test_invoice;
        SET CONSTRAINTS ALL IMMEDIATE;
        RAISE EXCEPTION 'Accepted unissued invoice at commit';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: unissued invoice at commit';
    END;
    BEGIN
        INSERT INTO sales.invoices(order_id, due_on) VALUES (sale_id, current_date) RETURNING id INTO test_invoice;
        INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES(test_invoice,other_line);
        RAISE EXCEPTION 'Accepted wrong order';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong order';
    END;
    BEGIN
        INSERT INTO sales.invoices(order_id,due_on) VALUES(other_order,current_date) RETURNING id INTO test_invoice;
        INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES(test_invoice,other_line);
        INSERT INTO sales.document_versions(group_id,invoice_id) VALUES(w.west,test_invoice);
        INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES(test_invoice,other_line);
        RAISE EXCEPTION 'Accepted late invoice line';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: late invoice line';
    END;
    BEGIN
        INSERT INTO sales.invoices(order_id, due_on) VALUES (sale_id, current_date) RETURNING id INTO test_invoice;
        INSERT INTO sales.invoice_lines(invoice_id,order_line_id) SELECT test_invoice,line_id FROM purchased;
        RAISE EXCEPTION 'Accepted double billing';
    EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'Expected rejection: double billing';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, content)
        VALUES (w.west, tv_bill, 'it', '{"total":1}');
        RAISE EXCEPTION 'Accepted forged first version';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: forged first version';
    END;
    BEGIN
        PERFORM sales.record_payment(w.west, tv_bill, 'bank-3', 'USD', 10);
        RAISE EXCEPTION 'Accepted wrong currency';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong currency';
    END;
    BEGIN
        PERFORM sales.record_payment(w.east, tv_bill, 'bank-3', 'EUR', 10);
        RAISE EXCEPTION 'Accepted wrong seller';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong seller';
    END;
    BEGIN
        PERFORM sales.record_payment(w.west, watch_bill.bill, 'bank-3', 'EUR', 1);
        RAISE EXCEPTION 'Accepted overpayment';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: excess receipt';
    END;
    BEGIN
        PERFORM sales.record_payment(w.west, tv_bill, 'bank-3', 'EUR', 10);
        PERFORM sales.record_payment(w.west, tv_bill, 'bank-3', 'EUR', 10);
        RAISE EXCEPTION 'Accepted duplicate payment';
    EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'Expected rejection: duplicate reference';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
        SELECT w.west, invoice_id, lang, id, 'Change totals', content || '{"total":0}'
        FROM sales.document_versions WHERE id = revision_id;
        RAISE EXCEPTION 'Accepted amount correction';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: financial edit';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
        SELECT w.west, invoice_id, lang, id, 'Stale correction', content || '{"buyer":"ABC"}'
        FROM sales.document_versions WHERE id = watch_bill.original;
        RAISE EXCEPTION 'Accepted second branch';
    EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'Expected rejection: stale revision';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
        SELECT w.west, invoice_id, lang, id, ' ', content || '{"buyer":"ABC"}'
        FROM sales.document_versions WHERE id = revision_id;
        RAISE EXCEPTION 'Accepted empty reason';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: missing reason';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
        SELECT w.east, invoice_id, lang, id, 'Wrong seller', content || '{"buyer":"ABC"}'
        FROM sales.document_versions WHERE id = revision_id;
        RAISE EXCEPTION 'Accepted a correction for another seller';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: wrong document owner';
    END;
    BEGIN
        INSERT INTO sales.document_versions(group_id, invoice_id, lang, previous_id, reason, content)
        SELECT w.west, tv_bill, lang, id, 'Replace text', content || '{"buyer":"ABC"}'
        FROM sales.document_versions WHERE id = revision_id;
        RAISE EXCEPTION 'Accepted different invoice for revision';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: different invoice for revision';
    END;
    BEGIN
        UPDATE sales.prices SET amount = 5 WHERE product_id = w.watch;
        RAISE EXCEPTION 'Changed a price version';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: price overwrite';
    END;
    BEGIN
        UPDATE sales.document_versions SET content = '{}' WHERE id = revision_id;
        RAISE EXCEPTION 'Rewrote a document';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: history overwrite';
    END;
    BEGIN
        DELETE FROM sales.document_versions WHERE id = revision_id;
        RAISE EXCEPTION 'Erased history';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: history deletion';
    END;
    BEGIN
        INSERT INTO sales.payments(invoice_id, group_id, reference, amount, actor_id)
        VALUES (tv_bill, w.west, 'fake', 1, w.person);
        RAISE EXCEPTION 'Inserted a receipt directly';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: direct receipt';
    END;
    IF (SELECT count(*) FROM sales.invoices WHERE order_id = sale_id) <> 2
       OR EXISTS (SELECT FROM sales.payments WHERE invoice_id = tv_bill)
       OR (SELECT count(*) FROM sales.document_versions WHERE invoice_id = watch_bill.bill) <> 4 THEN
        RAISE EXCEPTION 'A refused operation changed the records';
    END IF;
    SET CONSTRAINTS ALL IMMEDIATE;
    RAISE NOTICE 'Sales checks passed';
END $$;
ROLLBACK;
