-- Run as the ordinary development login after db-init. Do not use the owner.
BEGIN;
CREATE TEMP TABLE audit_sample ON COMMIT DROP AS SELECT uuidv7() AS person;
SELECT set_config('iam.actor_id', person::text, true) FROM audit_sample;
INSERT INTO iam.individuals (id, display_name, email)
SELECT person, 'Dana', person || '@example.test' FROM audit_sample;

-- 1. Preferences, display changes and an identical status generate no extra event.
UPDATE iam.individuals SET locale='es', time_zone='Europe/Madrid', display_name='Dana Lee'
WHERE id = iam.actor_id();
UPDATE iam.individuals SET status=status WHERE id = iam.actor_id();
SELECT count(*) AS events FROM iam.audit_events WHERE actor_id = iam.actor_id();
-- Result:
-- | events |
-- |--------|
-- |      1 |

-- 2. Record the email change without either address.
UPDATE iam.individuals SET email = id || '@new.example.test' WHERE id = iam.actor_id();
SELECT action, details->'changed' AS changed, details->'new' ? 'email' AS shows_address
FROM iam.audit_events WHERE actor_id = iam.actor_id() ORDER BY id;
-- Result:
-- | action             | changed   | shows_address |
-- |--------------------+-----------+---------------|
-- | individuals.insert | []        | f             |
-- | individuals.update | ["email"] | f             |

-- 3. Only try to modify this transaction's sample. Expect three permission denials.
DO $$
DECLARE
    event_id bigint;
BEGIN
    SELECT min(id) INTO event_id FROM iam.audit_events WHERE actor_id = iam.actor_id();
    IF (SELECT count(*) FROM iam.audit_events WHERE actor_id = iam.actor_id()) <> 2
       OR NOT EXISTS (SELECT FROM iam.audit_events WHERE actor_id = iam.actor_id()
                      AND action = 'individuals.update' AND details->'changed' = '["email"]'::jsonb)
       OR EXISTS (SELECT FROM iam.audit_events WHERE actor_id = iam.actor_id()
                  AND (details::text LIKE '%@%' OR details::text LIKE '%Dana%'))
       OR has_function_privilege(current_user, 'iam.tg_audit()', 'EXECUTE') THEN
        RAISE EXCEPTION 'Unexpected event payload, count or function grant';
    END IF;
    BEGIN
        INSERT INTO iam.audit_events(action) VALUES ('review.test');
        RAISE EXCEPTION 'Direct audit insert succeeded';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: insert';
    END;
    BEGIN
        UPDATE iam.audit_events SET action='review.test' WHERE id = event_id;
        RAISE EXCEPTION 'Direct audit update succeeded';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: update';
    END;
    BEGIN
        DELETE FROM iam.audit_events WHERE id = event_id;
        RAISE EXCEPTION 'Direct audit delete succeeded';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Expected rejection: delete';
    END;
    RAISE NOTICE 'Audit checks passed';
END $$;
ROLLBACK;
