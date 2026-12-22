-- Account lifecycle · Step 02. Use your development login, in one pgAdmin Query Tool.
-- Run section by section to inspect the results. Running everything verifies and rolls back.
-- No email, erasure or external login. Temporary IDs keep this sample apart from existing data.
BEGIN;

-- 1. Maya runs the studio and two personal groups. Noah runs a team inside the studio.
CREATE TEMP TABLE lifecycle_sample ON COMMIT DROP AS
SELECT uuidv7() AS maya, uuidv7() AS noah, uuidv7() AS studio, uuidv7() AS design,
       uuidv7() AS journal, uuidv7() AS archive;
INSERT INTO iam.individuals (id, display_name, email)
SELECT maya, 'Maya', maya || '@example.test' FROM lifecycle_sample
UNION ALL SELECT noah, 'Noah', noah || '@example.test' FROM lifecycle_sample;
SELECT set_config('iam.actor_id', maya::text, true) FROM lifecycle_sample;
INSERT INTO iam.groups (id, name, main_manager_id)
SELECT studio, 'Studio', maya FROM lifecycle_sample
UNION ALL SELECT design, 'Design', noah FROM lifecycle_sample
UNION ALL SELECT journal, 'My journal', maya FROM lifecycle_sample
UNION ALL SELECT archive, 'Old projects', maya FROM lifecycle_sample;
UPDATE iam.groups SET status = 'archived' WHERE id = (SELECT archive FROM lifecycle_sample);
INSERT INTO iam.group_subgroups(parent_id, child_id, role_id)
SELECT studio, design, iam.system_role('member') FROM lifecycle_sample;

SELECT h.name AS hand_over, m.display_name AS member, m.via
FROM lifecycle_sample x, iam.handover_required(x.maya) h, iam.members_of(h.group_id) m
WHERE m.individual_id <> x.maya;
-- Result:
-- | hand_over | member | via    |
-- |-----------+--------+--------|
-- | Studio    | Noah   | Design |

DO $$
DECLARE x lifecycle_sample;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    BEGIN
        PERFORM iam.deactivate_person(x.maya);
        RAISE EXCEPTION 'An inherited member should block deactivation';
    EXCEPTION WHEN check_violation THEN
        IF SQLERRM <> 'Hand over these groups first: Studio' THEN RAISE; END IF;
        RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
END $$;

-- 2. Noah takes over. Maya remains a member, with a personal read-only override.
UPDATE iam.groups SET main_manager_id = x.noah FROM lifecycle_sample x WHERE id = x.studio;
INSERT INTO iam.permission_grants(individual_id, group_id, permissions)
SELECT maya, studio, iam.permission_mask('read') FROM lifecycle_sample;
WITH created AS (
    INSERT INTO iam.api_keys(individual_id, name, key_hash, prefix)
    SELECT maya, 'Journal reader', sha256(convert_to(maya::text, 'UTF8')), 'review' FROM lifecycle_sample
    RETURNING id
)
INSERT INTO iam.api_key_groups(api_key_id, group_id, role_id)
SELECT id, journal, iam.system_role('member') FROM created, lifecycle_sample;

SELECT m.display_name, m.role, iam.permission_keys(iam.effective_mask(x.maya, x.studio)) AS rights,
       k.revoked_at IS NULL AS key_live
FROM lifecycle_sample x, iam.members_of(x.studio) m, iam.api_keys k
WHERE m.individual_id = x.maya AND k.individual_id = x.maya;
-- Result:
-- | display_name | role    | rights | key_live |
-- |--------------+---------+--------+----------|
-- | Maya         | Manager | {read} | t        |

-- Studio now has another active direct member. Noah cannot leave without a handover either.
DO $$
DECLARE x lifecycle_sample;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    PERFORM iam.deactivate_person(x.noah);
    RAISE EXCEPTION 'A direct member should block deactivation';
EXCEPTION WHEN check_violation THEN
    IF SQLERRM <> 'Hand over these groups first: Studio' THEN RAISE; END IF;
    RAISE NOTICE 'Expected rejection: %', SQLERRM;
END $$;

-- Keep a one-use invitation inside this transaction. Never print its value.
CREATE TEMP TABLE pending_invite ON COMMIT DROP AS
SELECT c.code_id, c.code FROM lifecycle_sample x, iam.create_group_code(x.journal, 'main_manager') c;

-- 3. Deactivate without requesting deletion. Inspect the stored groups and the roster.
SELECT a.status, a.deletion_due_at FROM lifecycle_sample x, iam.deactivate_person(x.maya) a;
-- | status      | deletion_due_at |
-- |-------------+-----------------|
-- | deactivated | NULL            |

SELECT g.name, g.status, g.archived_with_manager
FROM lifecycle_sample x JOIN iam.groups g ON g.id IN (x.journal, x.archive, x.studio)
ORDER BY g.name;
-- | name         | status   | archived_with_manager |
-- |--------------+----------+-----------------------|
-- | My journal   | archived | t                     |
-- | Old projects | archived | f                     |
-- | Studio       | active   | f                     |

SELECT iam.effective_mask(x.maya,x.studio) AS mask, k.revoked_at IS NOT NULL AS revoked,
       EXISTS (SELECT FROM iam.members_of(x.studio) WHERE individual_id = x.maya) AS listed,
       EXISTS (SELECT FROM iam.permission_grants WHERE individual_id = x.maya) AS grant_kept
FROM lifecycle_sample x JOIN iam.api_keys k ON k.individual_id = x.maya;
-- | mask | revoked | listed | grant_kept |
-- |------+---------+--------+------------|
-- |    0 | t       | f      | t          |

DO $$
DECLARE x lifecycle_sample;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    IF EXISTS (SELECT FROM iam.groups_of(x.maya)) OR EXISTS (SELECT FROM iam.effective_permissions(x.maya))
       OR EXISTS (SELECT FROM iam.members_of(x.studio) WHERE individual_id = x.maya)
       OR iam.mask_in(x.maya,x.studio) <> 0 OR iam.mask_in(x.noah,x.journal) <> 0
       OR NOT EXISTS (SELECT FROM iam.api_keys WHERE individual_id = x.maya AND revoked_at IS NOT NULL)
       OR NOT EXISTS (SELECT FROM iam.groups WHERE id = x.journal AND archived_with_manager)
       OR EXISTS (SELECT FROM iam.groups WHERE id = x.archive AND archived_with_manager) THEN
        RAISE EXCEPTION 'Inactive visibility, key, or archive mismatch';
    END IF;
    BEGIN
        INSERT INTO iam.group_members (group_id,individual_id,role_id)
        VALUES (x.journal,x.noah,iam.system_role('member'));
        RAISE EXCEPTION 'A dormant group accepted a new member';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
END $$;

DO $$
DECLARE x lifecycle_sample;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    IF EXISTS (SELECT FROM iam.codes_of(x.journal) WHERE usable) THEN
        RAISE EXCEPTION 'Dormant group invitation is still usable';
    END IF;
    PERFORM iam.redeem_group_code(x.noah,(SELECT code FROM pending_invite));
    RAISE EXCEPTION 'A handover invite bypassed the archive';
EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
END $$;

-- 4. Request later, retry, then cancel. The deadline runs from the first request.
SELECT a.status, a.deletion_due_at - a.deletion_requested_at = interval '720 hours' AS full_wait
FROM lifecycle_sample x, iam.set_deletion_request(x.maya, true) a;
-- | status      | full_wait |
-- |-------------+-----------|
-- | deactivated | t         |
DO $$
DECLARE
    x lifecycle_sample;
    before_retry iam.individuals;
    retry iam.account_state;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    SELECT * INTO before_retry FROM iam.individuals WHERE id = x.maya;
    retry := iam.set_deletion_request(x.maya, true);
    IF retry.deletion_requested_at IS DISTINCT FROM before_retry.deletion_requested_at
       OR retry.deletion_due_at IS NULL OR retry.deletion_due_at - retry.deletion_requested_at <> interval '720 hours'
       OR retry.deletion_requested_at <= before_retry.status_changed_at THEN
        RAISE EXCEPTION 'The deadline must start at the explicit request and survive a retry';
    END IF;
    -- A direct edit cannot backdate or restart the pending request.
    UPDATE iam.individuals SET deletion_requested_at = '2000-01-01' WHERE id = x.maya;
    IF NOT EXISTS (SELECT FROM iam.individuals WHERE id = x.maya
                   AND deletion_requested_at = before_retry.deletion_requested_at) THEN
        RAISE EXCEPTION 'A direct edit changed the original request or deadline';
    END IF;
    IF to_jsonb(before_retry) ? 'deletion_due_at' OR NOT EXISTS (
        SELECT FROM iam.audit_events e WHERE e.actor_id = x.maya AND e.action = 'individuals.update'
        AND (e.details->'new'->>'deletion_requested_at')::timestamptz = retry.deletion_requested_at
        AND NOT (e.details->'new' ? 'deletion_due_at')
    ) THEN
        RAISE EXCEPTION 'Only the request timestamp should be stored in the account and its audit';
    END IF;
END $$;

SELECT a.status, a.deletion_requested_at, a.deletion_due_at
FROM lifecycle_sample x, iam.set_deletion_request(x.maya, false) a;
-- | status      | deletion_requested_at | deletion_due_at |
-- |-------------+-----------------------+-----------------|
-- | deactivated | NULL                  | NULL            |

-- 5. Return. Also exercise the combined request and implicit cancellation on return.
DO $$
DECLARE
    x lifecycle_sample;
    a iam.account_state;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    IF NOT EXISTS (SELECT FROM iam.individuals WHERE id = x.maya AND status = 'deactivated'
                   AND deletion_requested_at IS NULL) THEN
        RAISE EXCEPTION 'Cancellation must keep the account deactivated';
    END IF;
    PERFORM iam.reactivate_person(x.maya);
    a := iam.deactivate_person(x.maya, true);
    IF a.deletion_due_at IS NULL THEN RAISE EXCEPTION 'Combined request failed'; END IF;
    a := iam.reactivate_person(x.maya);
    IF a.status <> 'active' OR a.deletion_due_at IS NOT NULL OR a.deletion_requested_at IS NOT NULL
       OR iam.effective_mask(x.maya,x.studio) <> iam.permission_mask('read')
       OR NOT EXISTS (SELECT FROM iam.members_of(x.studio) WHERE individual_id = x.maya)
       OR EXISTS (SELECT FROM iam.api_keys WHERE individual_id = x.maya AND revoked_at IS NULL)
       OR NOT EXISTS (SELECT FROM iam.groups WHERE id = x.journal AND status = 'active' AND NOT archived_with_manager)
       OR NOT EXISTS (SELECT FROM iam.groups WHERE id = x.archive AND status = 'archived') THEN
        RAISE EXCEPTION 'Unexpected recovery state';
    END IF;
    IF NOT EXISTS (SELECT FROM iam.audit_events WHERE actor_id = x.maya AND action = 'individuals.update'
                   AND details->'new'->>'status' = 'deactivated')
       OR EXISTS (
           SELECT FROM iam.audit_events e
           CROSS JOIN LATERAL jsonb_each(e.details) snapshot
           WHERE e.actor_id = x.maya AND snapshot.key IN ('old', 'new')
             AND snapshot.value ?| ARRAY['display_name', 'email', 'given_name', 'family_name',
                                         'locale', 'time_zone', 'name', 'description',
                                         'key_hash', 'prefix', 'code_hash']
       ) THEN
        RAISE EXCEPTION 'Check audit attribution and removal of private fields in both snapshots';
    END IF;
END $$;

-- Discard the unused invitation before the optional commit.
DELETE FROM iam.group_codes WHERE id = (SELECT code_id FROM pending_invite);

SELECT i.display_name, i.status, j.status AS journal, o.status AS old_projects,
       k.revoked_at IS NOT NULL AS revoked, iam.permission_keys(iam.effective_mask(i.id,x.studio)) AS rights
FROM lifecycle_sample x JOIN iam.individuals i ON i.id = x.maya
JOIN iam.groups j ON j.id = x.journal JOIN iam.groups o ON o.id = x.archive
JOIN iam.api_keys k ON k.individual_id = i.id;
-- | display_name | status | journal | old_projects | revoked | rights |
-- |--------------+--------+---------+--------------+---------+--------|
-- | Maya         | active | active  | archived     | t       | {read} |

-- INSPECTION POINT. Stop here and run COMMIT to keep this synthetic example, or
-- continue to test rejected operations and automatically discard the sample.

-- 6. Administrative suspension cannot be undone by self-service recovery.
DO $$
DECLARE x lifecycle_sample;
BEGIN
    SELECT * INTO x FROM lifecycle_sample;
    BEGIN
        INSERT INTO iam.individuals (display_name, email, status)
        VALUES ('Test', uuidv7() || '@example.test', 'deactivated');
        RAISE EXCEPTION 'An account started deactivated';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        PERFORM iam.set_deletion_request(x.maya, true);
        RAISE EXCEPTION 'An active account scheduled deletion';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    UPDATE iam.individuals SET status = 'suspended' WHERE id = x.maya;
    BEGIN
        UPDATE iam.individuals SET status = 'deactivated' WHERE id = x.maya;
        RAISE EXCEPTION 'A suspension became a self-service deactivation';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        PERFORM iam.reactivate_person(x.maya);
        RAISE EXCEPTION 'A suspended account reactivated itself';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        DELETE FROM iam.individuals WHERE id = x.maya;
        RAISE EXCEPTION 'Direct deletion succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
END $$;

-- 7. Only the protected erasure transaction may produce a deleted account. See 01_example_privacy.sql.
-- A temporary copy checks the row constraints without changing the real account.
-- It copies no production data or triggers. This is a preview, not erasure.
CREATE TEMP TABLE erased_preview (LIKE iam.individuals INCLUDING DEFAULTS INCLUDING CONSTRAINTS)
ON COMMIT DROP;
INSERT INTO erased_preview (id, status, display_name, email, given_name, family_name, locale, time_zone)
SELECT maya, 'deleted', '', '', '', '', 'de', 'Europe/Berlin' FROM lifecycle_sample;
SELECT status, id = maya AS same_id,
       display_name = '' AND email = '' AND given_name = '' AND family_name = '' AS empty_names_and_email,
       email_verified, locale, time_zone, deletion_requested_at
FROM erased_preview CROSS JOIN lifecycle_sample;
-- Result:
-- | status  | same_id | empty_names_and_email | email_verified | locale | time_zone     | deletion_requested_at |
-- |---------+---------+-----------------------+----------------+--------+---------------+-----------------------|
-- | deleted | t       | t                     | f              | de     | Europe/Berlin | NULL                  |

DO $$
BEGIN
    BEGIN
        UPDATE erased_preview SET given_name = NULL;
        RAISE EXCEPTION 'A deleted name was NULL instead of an empty string';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: NULL name on a deleted person';
    END;
    BEGIN
        UPDATE erased_preview SET email = 'someone@example.test';
        RAISE EXCEPTION 'A deleted profile retained email';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: retained email';
    END;
    BEGIN
        INSERT INTO iam.individuals (status, display_name, email, given_name, family_name)
        VALUES ('deleted', '', '', '', '');
        RAISE EXCEPTION 'Direct creation of a deleted person succeeded';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        UPDATE iam.individuals SET status = 'deleted', display_name = '', email = '',
               given_name = '', family_name = '', email_verified = false
        WHERE id = (SELECT maya FROM lifecycle_sample);
        RAISE EXCEPTION 'An ordinary update bypassed the erasure procedure';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: %', SQLERRM;
    END;
    BEGIN
        UPDATE iam.individuals SET email = '' WHERE id = (SELECT maya FROM lifecycle_sample);
        RAISE EXCEPTION 'An account without an email remained recoverable';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: empty email before erasure';
    END;
    RAISE NOTICE 'Account lifecycle example passed';
END $$;
ROLLBACK;
