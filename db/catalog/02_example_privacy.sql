-- Development owner only. Run after IAM and Catalog in one pgAdmin tab.
-- This example exercises restricted cleanup. Always finish with ROLLBACK.
BEGIN;

-- 1. Create a shop and two items, then inspect their insert events.
CREATE TEMP TABLE review_shop ON COMMIT DROP AS
SELECT uuidv7() AS operator_id, uuidv7() AS shop, uuidv7() AS watch, uuidv7() AS tv;
INSERT INTO iam.individuals(id, display_name, email)
SELECT operator_id, 'Jon', operator_id || '@example.test' FROM review_shop;
INSERT INTO iam.groups(id, name, main_manager_id)
SELECT shop, 'Repair shop', operator_id FROM review_shop;
SELECT set_config('iam.actor_id', operator_id::text, true) FROM review_shop;
INSERT INTO catalog.items(id, group_id, name)
SELECT watch, shop, 'Watch' FROM review_shop
UNION ALL SELECT tv, shop, 'TV' FROM review_shop;

CREATE TEMP TABLE review_events ON COMMIT DROP AS
SELECT i.id AS item_id, i.name, a.id AS event_id
FROM review_shop s JOIN catalog.items i ON i.group_id = s.shop
JOIN iam.audit_events a ON a.group_id = s.shop AND a.action = 'items.insert'
    AND a.details #>> '{new,id}' = i.id::text;

SELECT name, count(*) AS insert_events FROM review_events GROUP BY name ORDER BY name;
-- Result:
-- | name  | insert_events |
-- |-------+---------------|
-- | TV    |             1 |
-- | Watch |             1 |

-- 2. Selecting the TV event for the Watch must undo the attempted deletion.
DO $$
DECLARE
    shop_row review_shop;
    tv_event bigint;
    watch_event bigint;
BEGIN
    SELECT * INTO STRICT shop_row FROM review_shop;
    SELECT event_id INTO STRICT tv_event FROM review_events WHERE item_id = shop_row.tv;
    SELECT event_id INTO STRICT watch_event FROM review_events WHERE item_id = shop_row.watch;
    BEGIN
        PERFORM catalog.erase_item(shop_row.shop, shop_row.watch, ARRAY[tv_event], shop_row.operator_id);
        RAISE EXCEPTION 'Cleanup accepted an unrelated event';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection of the TV event';
    END;
    IF NOT catalog.erase_item(shop_row.shop, shop_row.watch, ARRAY[watch_event], shop_row.operator_id) THEN
        RAISE EXCEPTION 'Watch missing before the authorized cleanup';
    END IF;
END $$;

-- 3. Only the Watch disappears. Its original event retains its ID.
SELECT r.name, i.id IS NOT NULL AS present, a.details = '{"redacted":true}'::jsonb AS redacted
FROM review_events r JOIN iam.audit_events a ON a.id = r.event_id
LEFT JOIN catalog.items i ON i.id = r.item_id
ORDER BY r.name;
-- Result:
-- | name  | present | redacted |
-- |-------+---------+----------|
-- | TV    | t       | f        |
-- | Watch | f       | t        |

SELECT a.action, a.details->>'count' AS redacted_events
FROM review_shop s JOIN iam.audit_events a ON a.group_id = s.shop
WHERE a.action = 'catalog.erase_item' AND a.actor_id = s.operator_id;
-- Result:
-- | action             | redacted_events |
-- |--------------------+-----------------|
-- | catalog.erase_item | 1               |
ROLLBACK;
