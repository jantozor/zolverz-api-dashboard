-- =====================================================================
-- IAM EXAMPLE: three levels of groups, roles, grants, the drop-down, the check of every call, join
-- codes and API keys. Run after 01_schema_iam.sql. Needs no other file and leaves nothing behind: it runs
-- in one transaction and rolls back at the end. What each query returns is in the '-- |' lines
-- below it (ids are shown as <id>, since they differ on every run).
--
-- psql -f 01_example_iam.sql shows every result. In pgAdmin, run the whole file once (F5), or
-- select from BEGIN down to a query and run that, since pgAdmin shows only the last result.
--
--   Company       Ana (main manager)
--   └── Engineering   Carla (main manager); its members are Member in Company
--       └── Backend       Bob (main manager), Dave (editor); its members are Editor in Engineering
-- =====================================================================

BEGIN;

-- Helpers so the example can use names instead of uuids (this session only)
CREATE OR REPLACE FUNCTION pg_temp.person(p_name text) RETURNS uuid
LANGUAGE sql STABLE AS $$ SELECT id FROM iam.individuals WHERE display_name = p_name $$;

CREATE OR REPLACE FUNCTION pg_temp.grp(p_name text) RETURNS uuid
LANGUAGE sql STABLE AS $$ SELECT id FROM iam.groups WHERE name = p_name $$;

-- Who is where, and why (level 1 = top, under the app group)
CREATE OR REPLACE TEMP VIEW members AS
SELECT i.display_name                AS person,
       (SELECT count(*) FROM iam.group_closure c
        WHERE c.descendant_id = g.id) - 1 AS level,
       g.name                        AS group_name,
       COALESCE(v.name, '(direct)')  AS via,
       r.key                         AS role
FROM iam.group_members m
JOIN iam.individuals i ON i.id = m.individual_id
JOIN iam.groups g      ON g.id = m.group_id
LEFT JOIN iam.groups v ON v.id = m.via_group_id
JOIN iam.roles r       ON r.id = m.role_id
WHERE g.id <> iam.system_group_id()
ORDER BY person, level, m.via_group_id IS NOT NULL, via;

-- What everyone may do in every group (14 permissions exist; 'all': a main manager's, every one but
-- all_tables, which only the platform team holds, in the Platform group)
CREATE OR REPLACE TEMP VIEW access AS
SELECT i.display_name AS person, g.name AS group_name,
       CASE WHEN m = iam.main_manager_permissions() THEN 'all'
            WHEN cardinality(iam.permission_keys(m)) > 5
            THEN 'all but ' || array_to_string(iam.permission_keys(iam.main_manager_permissions() & ~m), ', ')
            ELSE array_to_string(iam.permission_keys(m), ', ') END AS permissions
FROM iam.individuals i
CROSS JOIN iam.groups g
CROSS JOIN LATERAL iam.effective_mask(i.id, g.id) AS m
WHERE i.display_name IN ('Ana', 'Bob', 'Carla', 'Dave', 'Eva') AND g.name IN ('Company', 'Engineering', 'Backend')
ORDER BY person, (SELECT count(*) FROM iam.group_closure c WHERE c.descendant_id = g.id);


-- ---------------------------------------------------------------------
-- 1. People, groups (each main manager joins automatically), links, Dave
-- ---------------------------------------------------------------------
INSERT INTO iam.individuals (display_name, email) VALUES
    ('Ana',   'ana@example.com'),
    ('Bob',   'bob@example.com'),
    ('Carla', 'carla@example.com'),
    ('Dave',  'dave@example.com'),
    ('Eva',   'eva@example.com');

INSERT INTO iam.groups (name, main_manager_id) VALUES
    ('Company',     pg_temp.person('Ana')),
    ('Engineering', pg_temp.person('Carla')),
    ('Backend',     pg_temp.person('Bob'));

INSERT INTO iam.group_subgroups (parent_id, child_id, role_id) VALUES
    (pg_temp.grp('Company'),     pg_temp.grp('Engineering'), iam.system_role('member')),
    (pg_temp.grp('Engineering'), pg_temp.grp('Backend'),     iam.system_role('editor'));

INSERT INTO iam.group_members (group_id, individual_id, role_id)
VALUES (pg_temp.grp('Backend'), pg_temp.person('Dave'), iam.system_role('editor'));

SELECT * FROM members;
-- Result:
-- |  person | level | group_name  |     via     |     role
-- | --------+-------+-------------+-------------+--------------
-- |  Ana    |     1 | Company     | (direct)    | main_manager
-- |  Bob    |     1 | Company     | Engineering | member
-- |  Bob    |     2 | Engineering | Backend     | editor
-- |  Bob    |     3 | Backend     | (direct)    | main_manager
-- |  Carla  |     1 | Company     | Engineering | member
-- |  Carla  |     2 | Engineering | (direct)    | main_manager
-- |  Dave   |     1 | Company     | Engineering | member
-- |  Dave   |     2 | Engineering | Backend     | editor
-- |  Dave   |     3 | Backend     | (direct)    | editor

-- The links: each new group was put under the app group (as guest) and left it when it got another
-- parent, so the app group is directly above Company only and reaches the others through it
SELECT p.name AS parent, c.name AS child, r.key AS role
FROM iam.group_subgroups s
JOIN iam.groups p ON p.id = s.parent_id
JOIN iam.groups c ON c.id = s.child_id
JOIN iam.roles r  ON r.id = s.role_id
WHERE c.name IN ('Company', 'Engineering', 'Backend')
ORDER BY c.name = 'Company' DESC, c.name = 'Engineering' DESC;
-- Result:
-- |    parent    |    child    |  role
-- | -------------+-------------+--------
-- |  Platform    | Company     | guest
-- |  Company     | Engineering | member
-- |  Engineering | Backend     | editor


-- ---------------------------------------------------------------------
-- 2. What reaches down. A main manager has every permission in its group and in every group below
-- it. Every other role (manager, editor, member) stays in the group where it is held: members
-- through a group below get the link's role there, never more.
-- ---------------------------------------------------------------------
SELECT * FROM access;
-- Result:
-- |  person | group_name  |            permissions
-- | --------+-------------+-----------------------------------
-- |  Ana    | Company     | all
-- |  Ana    | Engineering | all
-- |  Ana    | Backend     | all
-- |  Bob    | Company     | read, view_members
-- |  Bob    | Engineering | read, write, delete, view_members
-- |  Bob    | Backend     | all
-- |  Carla  | Company     | read, view_members
-- |  Carla  | Engineering | all
-- |  Carla  | Backend     | all
-- |  Dave   | Company     | read, view_members
-- |  Dave   | Engineering | read, write, delete, view_members
-- |  Dave   | Backend     | read, write, delete, view_members
-- |  Eva    | Company     |
-- |  Eva    | Engineering |
-- |  Eva    | Backend     |


-- ---------------------------------------------------------------------
-- 3. Grants: the final word in a group, until the person's role there changes.
-- Dave is in Company (through Engineering, as Member), so he can get a grant there.
-- ---------------------------------------------------------------------
INSERT INTO iam.permission_grants (individual_id, group_id, permissions)
VALUES (pg_temp.person('Dave'), pg_temp.grp('Company'), iam.permission_mask('read', 'write'));

SELECT o.name, o.roles, o.permissions FROM iam.groups_of(pg_temp.person('Dave')) o;
-- Result:
-- |     name     |                                roles                                 |           permissions
-- | -------------+----------------------------------------------------------------------+----------------------------------
-- |  Backend     | {Editor}                                                             | {read,write,delete,view_members}
-- |  Company     | {"Member through Engineering","Personal grant (replaces the roles)"} | {read,write}
-- |  Engineering | {"Editor through Backend"}                                           | {read,write,delete,view_members}

-- Dave's role in Company changes: he joins it directly as guest. The grant is wiped.
INSERT INTO iam.group_members (group_id, individual_id, role_id)
VALUES (pg_temp.grp('Company'), pg_temp.person('Dave'), iam.system_role('guest'));

SELECT count(*) AS daves_grants FROM iam.permission_grants WHERE individual_id = pg_temp.person('Dave');
-- Result:
-- |  daves_grants
-- | --------------
-- |             0

DELETE FROM iam.group_members
WHERE group_id = pg_temp.grp('Company') AND individual_id = pg_temp.person('Dave') AND via_group_id IS NULL;


-- ---------------------------------------------------------------------
-- 4. What the database refuses (each prints a NOTICE)
-- ---------------------------------------------------------------------
DO $$
BEGIN
    -- Ana is not a member of Backend (what she may do there comes from above)
    INSERT INTO iam.permission_grants (individual_id, group_id, permissions)
    VALUES (pg_temp.person('Ana'), pg_temp.grp('Backend'), iam.permission_mask('read'));
EXCEPTION WHEN foreign_key_violation OR check_violation THEN
    RAISE NOTICE '4.1 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Bob is Backend's main manager: his membership stays while he is
    DELETE FROM iam.group_members
    WHERE group_id = pg_temp.grp('Backend') AND individual_id = pg_temp.person('Bob') AND via_group_id IS NULL;
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.2 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- ... and keeps the main_manager role
    UPDATE iam.group_members SET role_id = iam.system_role('editor')
    WHERE group_id = pg_temp.grp('Backend') AND individual_id = pg_temp.person('Bob') AND via_group_id IS NULL;
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.3 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Inherited rows are written only by the database
    INSERT INTO iam.group_members (group_id, individual_id, via_group_id, role_id)
    VALUES (pg_temp.grp('Company'), pg_temp.person('Ana'), pg_temp.grp('Engineering'), iam.system_role('member'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.4 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- The main_manager role is the main manager's only (Dave is not Backend's)
    UPDATE iam.group_members SET role_id = iam.system_role('main_manager')
    WHERE group_id = pg_temp.grp('Backend') AND individual_id = pg_temp.person('Dave') AND via_group_id IS NULL;
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.5 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Engineering still has a group inside it (Backend): that one goes first (section 11)
    DELETE FROM iam.groups WHERE id = pg_temp.grp('Engineering');
EXCEPTION WHEN foreign_key_violation OR restrict_violation THEN
    RAISE NOTICE '4.6 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Only active people join groups: Eva, suspended, cannot be added
    UPDATE iam.individuals SET status = 'suspended' WHERE id = pg_temp.person('Eva');
    INSERT INTO iam.group_members (group_id, individual_id, role_id)
    VALUES (pg_temp.grp('Backend'), pg_temp.person('Eva'), iam.system_role('member'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.7 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- ... nor manage one
    UPDATE iam.individuals SET status = 'suspended' WHERE id = pg_temp.person('Eva');
    UPDATE iam.groups SET main_manager_id = pg_temp.person('Eva') WHERE id = pg_temp.grp('Company');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.8 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Carla manages Engineering: she stays active until she hands it over
    UPDATE iam.individuals SET status = 'suspended' WHERE id = pg_temp.person('Carla');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.9 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Engineering is inside Company: the app group reaches it through Company, not directly
    INSERT INTO iam.group_subgroups (parent_id, child_id, role_id)
    VALUES (iam.system_group_id(), pg_temp.grp('Engineering'), iam.system_role('guest'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.10 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Company has no other parent: it stays under the app group
    DELETE FROM iam.group_subgroups WHERE parent_id = iam.system_group_id() AND child_id = pg_temp.grp('Company');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '4.11 Rejected: %', SQLERRM;
END $$;

-- Time zone validation on both insert and change. The API recognizes the constraint name.
DO $$
DECLARE
    rejected_by text;
BEGIN
    BEGIN
        UPDATE iam.individuals SET time_zone = '+02:00' WHERE id = pg_temp.person('Ana');
        RAISE EXCEPTION 'Accepted an offset as a time zone';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS rejected_by = CONSTRAINT_NAME;
        IF rejected_by IS DISTINCT FROM 'chk_individuals_time_zone' THEN RAISE; END IF;
        RAISE NOTICE '4.12 Rejected: %', SQLERRM;
    END;
    BEGIN
        INSERT INTO iam.individuals(display_name, email, time_zone)
        VALUES ('Example', uuidv7() || '@example.test', 'Unknown/City');
        RAISE EXCEPTION 'Accepted an unknown time zone';
    EXCEPTION WHEN check_violation THEN
        GET STACKED DIAGNOSTICS rejected_by = CONSTRAINT_NAME;
        IF rejected_by IS DISTINCT FROM 'chk_individuals_time_zone' THEN RAISE; END IF;
        RAISE NOTICE '4.13 Rejected: %', SQLERRM;
    END;
    UPDATE iam.individuals SET time_zone = 'America/New_York' WHERE id = pg_temp.person('Ana');
    IF NOT FOUND THEN RAISE EXCEPTION 'Expected an existing person'; END IF;
END $$;
-- Result:
-- | NOTICE:  4.1 Rejected: Individual <id> is not a member of group <id>, so they cannot have a grant there
-- | NOTICE:  4.2 Rejected: Individual <id> is the main manager of group <id>. Change the main manager first.
-- | NOTICE:  4.3 Rejected: The main manager of group <id> keeps the main_manager role
-- | NOTICE:  4.4 Rejected: Inherited memberships are maintained by the database. Change direct memberships or subgroup links instead.
-- | NOTICE:  4.5 Rejected: The main_manager role is the main manager's only: change the group's main manager, or give a main-manager join code
-- | NOTICE:  4.6 Rejected: update or delete on table "groups" violates foreign key constraint "group_subgroups_parent_id_fkey" on table "group_subgroups"
-- | NOTICE:  4.7 Rejected: Eva is not active: only active people join groups, manage them or get permissions
-- | NOTICE:  4.8 Rejected: Eva is not active: only active people join groups, manage them or get permissions
-- | NOTICE:  4.9 Rejected: Hand over these groups first: Engineering
-- | NOTICE:  4.10 Rejected: Group Engineering has another parent: it belongs to the platform through it
-- | NOTICE:  4.11 Rejected: Group Company has no other parent: it stays directly under the platform
-- | NOTICE:  4.12 Rejected: Choose a known time zone such as Europe/Berlin
-- | NOTICE:  4.13 Rejected: Choose a known time zone such as Europe/Berlin


-- ---------------------------------------------------------------------
-- 5. Carla joins Backend directly, then leaves: only the Backend path comes and goes
-- ---------------------------------------------------------------------
INSERT INTO iam.group_members (group_id, individual_id, role_id)
VALUES (pg_temp.grp('Backend'), pg_temp.person('Carla'), iam.system_role('member'));

SELECT * FROM members WHERE person = 'Carla';
-- Result:
-- |  person | level | group_name  |     via     |     role
-- | --------+-------+-------------+-------------+--------------
-- |  Carla  |     1 | Company     | Engineering | member
-- |  Carla  |     2 | Engineering | (direct)    | main_manager
-- |  Carla  |     2 | Engineering | Backend     | editor
-- |  Carla  |     3 | Backend     | (direct)    | member

DELETE FROM iam.group_members
WHERE group_id = pg_temp.grp('Backend') AND individual_id = pg_temp.person('Carla') AND via_group_id IS NULL;

SELECT * FROM members WHERE person = 'Carla';
-- Result:
-- |  person | level | group_name  |     via     |     role
-- | --------+-------+-------------+-------------+--------------
-- |  Carla  |     1 | Company     | Engineering | member
-- |  Carla  |     2 | Engineering | (direct)    | main_manager


-- ---------------------------------------------------------------------
-- 6. Dave becomes Backend's main manager: Bob stays as manager (only in Backend), then leaves
-- ---------------------------------------------------------------------
UPDATE iam.groups SET main_manager_id = pg_temp.person('Dave') WHERE id = pg_temp.grp('Backend');

SELECT * FROM members WHERE person IN ('Bob', 'Dave') AND group_name = 'Backend';
-- Result:
-- |  person | level | group_name |   via    |     role
-- | --------+-------+------------+----------+--------------
-- |  Bob    |     3 | Backend    | (direct) | manager
-- |  Dave   |     3 | Backend    | (direct) | main_manager

DELETE FROM iam.group_members
WHERE group_id = pg_temp.grp('Backend') AND individual_id = pg_temp.person('Bob') AND via_group_id IS NULL;


-- ---------------------------------------------------------------------
-- 7. The drop-down (iam.groups_of): every group a person can work in, with their roles and
-- permissions. Ana's role in Company reaches Engineering and Backend, so they are hers to pick too.
-- ---------------------------------------------------------------------
SELECT i.display_name AS person, o.name, o.roles, cardinality(o.permissions) AS n,
       (SELECT array_agg(g.name) FROM iam.groups g WHERE g.id = ANY (o.parent_ids)) AS under
FROM iam.individuals i
CROSS JOIN LATERAL iam.groups_of(i.id) WITH ORDINALITY o
WHERE i.display_name IN ('Ana', 'Carla', 'Dave')
ORDER BY person, o.ordinality;      -- groups_of's own order: direct groups first, by joining date
-- Result:
-- |  person |    name     |                 roles                  | n  |     under
-- | --------+-------------+----------------------------------------+----+---------------
-- |  Ana    | Company     | {"Main manager"}                       | 12 |
-- |  Ana    | Backend     | {"Main manager in Company, above"}     | 12 | {Engineering}
-- |  Ana    | Engineering | {"Main manager in Company, above"}     | 12 | {Company}
-- |  Carla  | Engineering | {"Main manager"}                       | 12 | {Company}
-- |  Carla  | Backend     | {"Main manager in Engineering, above"} | 12 | {Engineering}
-- |  Carla  | Company     | {"Member through Engineering"}         |  2 |
-- |  Dave   | Backend     | {"Main manager"}                       | 12 | {Engineering}
-- |  Dave   | Company     | {"Member through Engineering"}         |  2 |
-- |  Dave   | Engineering | {"Editor through Backend"}             |  4 | {Company}

-- Who is in Engineering, by name only (iam.members_of, list_group_members): no email, no locale
SELECT display_name, role, via FROM iam.members_of(pg_temp.grp('Engineering'));
-- Result:
-- |  display_name |     role     |   via
-- | --------------+--------------+---------
-- |  Carla        | Main manager |
-- |  Dave         | Editor       | Backend


-- ---------------------------------------------------------------------
-- 8. The check of every API call. iam.caller, once per call: who calls (here a login, its Auth0
-- sub) and what they may do in the group of the call (X-Group-Id); NULL = not one of their groups.
-- iam.mask_in, for any other group a check names: only that group decides, not the group of the call.
-- ---------------------------------------------------------------------
INSERT INTO iam.auth_identities (subject, individual_id, provider)
SELECT 'example|' || lower(n), pg_temp.person(n), 'example' FROM unnest(ARRAY['Carla', 'Dave', 'Eva']) n;

SELECT who, working, c.working_mask IS NOT NULL AS can_work_there,
       cardinality(iam.permission_keys(c.working_mask)) AS n_permissions_there
FROM (VALUES ('Carla', 'Engineering'), ('Dave', 'Backend'), ('Eva', 'Company')) AS v(who, working)
CROSS JOIN LATERAL iam.caller('example|' || lower(who), NULL, pg_temp.grp(working)) c;
-- Result:
-- |   who  |   working   | can_work_there | n_permissions_there
-- | -------+-------------+----------------+---------------------
-- |  Carla | Engineering | t              |                  13
-- |  Dave  | Backend     | t              |                  13
-- |  Eva   | Company     | f              |                   0

SELECT who, target, iam.permission_keys(iam.mask_in(pg_temp.person(who), pg_temp.grp(target))) AS permissions
FROM (VALUES ('Carla', 'Backend'), ('Carla', 'Company'), ('Dave', 'Company')) AS v(who, target);
-- Result:
-- |   who  | target  |                                                                permissions
-- | -------+---------+--------------------------------------------------------------------------------------------------------------------------------------------
-- |  Carla | Backend | {read,write,delete,view_members,view_audit,manage_members,manage_subgroups,manage_roles,manage_grants,manage_group,manage_keys,manage_managers,view_statistics}
-- |  Carla | Company | {read,view_members}
-- |  Dave  | Company | {read,view_members}


-- ---------------------------------------------------------------------
-- 9. Join codes. The team (here System) creates Backend's codes; only their SHA-256 is stored.
-- Eva redeems the main-manager code: she becomes main manager and Dave, the previous one, leaves.
-- Then Carla's member code lets two people join as editor.
-- ---------------------------------------------------------------------

-- Who may create a main-manager code for Backend (hand it over): its main manager Dave, and the
-- main managers above it (iam.is_main_manager_or_above). A manager of Backend alone could not.
SELECT who, iam.is_main_manager_or_above(pg_temp.person(who), pg_temp.grp('Backend')) AS may_hand_over
FROM (VALUES ('Dave'), ('Carla'), ('Ana'), ('Eva')) AS v(who);
-- Result:
-- |   who  | may_hand_over
-- | -------+---------------
-- |  Dave  | t
-- |  Carla | t
-- |  Ana   | t
-- |  Eva   | f

CREATE TEMP TABLE codes AS
SELECT 'main' AS kind, c.* FROM iam.create_group_code(pg_temp.grp('Backend'), 'main_manager') c
UNION ALL
SELECT 'member', c.* FROM iam.create_group_code(pg_temp.grp('Backend'), 'member', iam.system_role('editor'), 2) c;

SELECT kind, code ~ '^[A-Z2-9]{4}-[A-Z2-9]{4}$' AS looks_right, expires_at > now() + interval '6 days' AS valid_a_week
FROM codes;
-- Result:
-- |   kind  | looks_right | valid_a_week
-- | --------+-------------+--------------
-- |  main   | t           | t
-- |  member | t           | t

SELECT name, roles FROM iam.redeem_group_code(pg_temp.person('Eva'), (SELECT code FROM codes WHERE kind = 'main'));
-- Result:
-- |   name   |      roles
-- | ---------+------------------
-- |  Backend | {"Main manager"}

SELECT * FROM members WHERE group_name = 'Backend' AND via = '(direct)';
-- Result:
-- |  person | level | group_name |   via    |     role
-- | --------+-------+------------+----------+--------------
-- |  Eva    |     3 | Backend    | (direct) | main_manager

SELECT name, roles FROM iam.redeem_group_code(pg_temp.person('Carla'), lower((SELECT code FROM codes WHERE kind = 'member')));
-- Result:
-- |   name   |                     roles
-- | ---------+-----------------------------------------------
-- |  Backend | {Editor,"Main manager in Engineering, above"}

DO $$
BEGIN
    -- the main-manager code is used up
    PERFORM iam.redeem_group_code(pg_temp.person('Ana'), (SELECT code FROM codes WHERE kind = 'main'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '9.1 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- Carla joined with it already
    PERFORM iam.redeem_group_code(pg_temp.person('Carla'), (SELECT code FROM codes WHERE kind = 'member'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '9.2 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a code nobody made
    PERFORM iam.redeem_group_code(pg_temp.person('Ana'), 'AAAA-AAAA');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '9.3 Rejected: %', SQLERRM;
END $$;
-- Result:
-- | NOTICE:  9.1 Rejected: This code is not valid: wrong, used up, expired or revoked
-- | NOTICE:  9.2 Rejected: You are already a member of this group
-- | NOTICE:  9.3 Rejected: This code is not valid: wrong, used up, expired or revoked

-- Backend's codes as list_group_codes shows them (iam.codes_of): never the code, nor its hash
SELECT purpose, role, uses, max_uses, usable, created_by = iam.system_id() AS by_system
FROM iam.codes_of(pg_temp.grp('Backend'));
-- Result:
-- |    purpose    |  role  | uses | max_uses | usable | by_system
-- | --------------+--------+------+----------+--------+-----------
-- |  member       | Editor |    1 |        2 | t      | t
-- |  main_manager |        |    1 |        1 | f      | t

-- The member code is stopped before its second use (iam.revoke_group_code)
SELECT purpose, uses, max_uses, revoked_at IS NOT NULL AS revoked, usable
FROM iam.revoke_group_code((SELECT code_id FROM codes WHERE kind = 'member'));
-- Result:
-- |  purpose | uses | max_uses | revoked | usable
-- | ---------+------+----------+---------+--------
-- |  member  |    1 |        2 | t       | f

-- The audit keeps every change of a code, without its hash: view_audit lets managers read it
SELECT action, details -> 'new' ? 'code_hash' AS shows_hash, details -> 'new' ? 'purpose' AS shows_purpose
FROM iam.audit_events WHERE action = 'group_codes.insert';
-- Result:
-- |        action       | shows_hash | shows_purpose
-- | --------------------+------------+---------------
-- |  group_codes.insert | f          | t
-- |  group_codes.insert | f          | t

-- 9.4 The limit on tries (iam.code_attempt, before each redeem): 10 that did not succeed in 15
-- minutes. Eva guesses. Each try is noted first; a code that works removes its try again.
CREATE TEMP TABLE tries (n int, may_try boolean, tries_left int, retry_after_seconds int);
DO $$
BEGIN
    FOR n IN 1 .. 11 LOOP
        INSERT INTO tries
        SELECT n, a.attempt_id IS NOT NULL, a.tries_left, a.retry_after
        FROM iam.code_attempt(pg_temp.person('Eva')) a;
    END LOOP;
END $$;
SELECT * FROM tries WHERE n IN (1, 2, 10, 11);
-- Result:
-- |  n  | may_try | tries_left | retry_after_seconds
-- | ----+---------+------------+---------------------
-- |   1 | t       |          9 |
-- |   2 | t       |          8 |
-- |  10 | t       |          0 |
-- |  11 | f       |          0 |                 900


-- ---------------------------------------------------------------------
-- 10. API keys. A person's key acts as that person; a group key (no person) acts as no one, only as
-- itself in its groups. Its rows in iam.api_key_groups give it, group by group, a role and its
-- permissions there. No hierarchy: it works only in its groups. The backend makes the key and sends
-- only its SHA-256; here the keys are written out, so the example can log in with them.
--   "Carla's script", her key (the backend inserts it into iam.api_keys, as create_api_key does),
--   then given Backend as member, and Engineering with the main manager's role narrowed to read
--   and write (iam.assign_api_key)
--   "Engineering report", a group key Carla gives Engineering and every group below it as member
--   (iam.assign_api_key without a key: it is made in the same call, the only way to make one)
-- The routes run as the caller (db.transaction): here Carla, as when she calls them logged in.
-- ---------------------------------------------------------------------
DO $$ BEGIN PERFORM set_config('iam.actor_id', pg_temp.person('Carla')::text, true); END $$;

CREATE TEMP TABLE keys (key text, key_id bigint, name varchar);
WITH k AS (
    INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at)
    VALUES ('Carla''s script', pg_temp.person('Carla'), sha256(convert_to('tk_example-carlas-script', 'UTF8')),
            left('tk_example-carlas-script', 11), now() + interval '90 days')
    RETURNING id, name)
INSERT INTO keys SELECT 'tk_example-carlas-script', k.id, k.name FROM k;
DO $$
BEGIN
    PERFORM iam.assign_api_key(pg_temp.grp('Backend'), iam.system_role('member'), p_key => k.key_id)
    FROM keys k;
    PERFORM iam.assign_api_key(pg_temp.grp('Engineering'), iam.system_role('main_manager'),
                               iam.permission_mask('read', 'write'), p_key => k.key_id)
    FROM keys k;
END $$;
INSERT INTO keys
SELECT DISTINCT 'tk_example-engineering-report', a.key_id, a.name FROM iam.assign_api_key(
    pg_temp.grp('Engineering'), iam.system_role('member'), p_below => true,
    p_name => 'Engineering report', p_hash => sha256(convert_to('tk_example-engineering-report', 'UTF8')),
    p_prefix => left('tk_example-engineering-report', 11), p_valid => interval '30 days') a;

-- Carla's keys (list_my_api_keys) and the keys that work in Backend (list_group_api_keys), as
-- iam.api_keys_of shows them: one row per key and group, never the key nor its hash
SELECT name, person, group_name, role, permissions, usable FROM iam.api_keys_of(pg_temp.person('Carla'));
-- Result:
-- |       name      | person | group_name  |     role     |     permissions     | usable
-- | ----------------+--------+-------------+--------------+---------------------+--------
-- |  Carla's script | Carla  | Backend     | Member       | {read,view_members} | t
-- |  Carla's script | Carla  | Engineering | Main manager | {read,write}        | t
SELECT name, person, role, permissions FROM iam.api_keys_of(p_group => pg_temp.grp('Backend'));
-- Result:
-- |         name        | person |  role  |     permissions
-- | --------------------+--------+--------+---------------------
-- |  Engineering report |        | Member | {read,view_members}
-- |  Carla's script     | Carla  | Member | {read,view_members}

-- Every call, as access.py asks it (iam.caller): the key's hash and the X-Group-Id header give the
-- key, its person (none for a group key), and what it may do there. Without the header: no group
-- (the routes that need one answer 400).
SELECT v.call, (SELECT display_name FROM iam.individuals WHERE id = c.individual_id) AS person,
       c.key_id IS NOT NULL AS key, (SELECT name FROM iam.groups WHERE id = c.working_group) AS works_in,
       c.working_mask IS NOT NULL AS can_work_there, iam.permission_keys(c.working_mask) AS permissions
FROM (VALUES ('script, X-Group-Id Backend',      'tk_example-carlas-script',      'Backend'),
             ('script, X-Group-Id Engineering',  'tk_example-carlas-script',      'Engineering'),
             ('script, X-Group-Id Company',      'tk_example-carlas-script',      'Company'),
             ('script, no header',               'tk_example-carlas-script',      NULL),
             ('report, X-Group-Id Backend',      'tk_example-engineering-report', 'Backend'),
             ('a key nobody made',               'tk_example-nobody',             'Backend')) AS v(call, key, grp)
CROSS JOIN LATERAL iam.caller(NULL, sha256(convert_to(v.key, 'UTF8')), pg_temp.grp(v.grp)) c;
-- Result:
-- |               call              | person | key |  works_in   | can_work_there |     permissions
-- | --------------------------------+--------+-----+-------------+----------------+---------------------
-- |  script, X-Group-Id Backend     | Carla  | t   | Backend     | t              | {read,view_members}
-- |  script, X-Group-Id Engineering | Carla  | t   | Engineering | t              | {read,write}
-- |  script, X-Group-Id Company     | Carla  | t   | Company     | f              | {}
-- |  script, no header              | Carla  | t   |             | f              | {}
-- |  report, X-Group-Id Backend     |        | t   | Backend     | t              | {read,view_members}
-- |  a key nobody made              |        | f   | Backend     | f              | {}

-- Carla suspended: her script is revoked (iam.tg_revoke_keys_of_inactive), the group key goes on
-- (it is the group's). iam.caller does not look at the person of a key.
SAVEPOINT suspended;
UPDATE iam.groups SET main_manager_id = pg_temp.person('Ana') WHERE id = pg_temp.grp('Engineering');   -- 4.9
UPDATE iam.individuals SET status = 'suspended' WHERE id = pg_temp.person('Carla');
SELECT k.name, a.usable, c.key_id IS NOT NULL AS works FROM keys k
CROSS JOIN LATERAL (SELECT DISTINCT a.usable FROM iam.api_keys_of(p_key => k.key_id) a) a
CROSS JOIN LATERAL iam.caller(NULL, sha256(convert_to(k.key, 'UTF8')), pg_temp.grp('Backend')) c;
-- Result:
-- |         name        | usable | works
-- | --------------------+--------+-------
-- |  Carla's script     | f      | f
-- |  Engineering report | t      | t
ROLLBACK TO SAVEPOINT suspended;

-- The drop-down for a key (iam.groups_of_key): its groups, with what it may do there
SELECT name, roles, permissions FROM iam.groups_of_key((SELECT key_id FROM keys WHERE name = 'Engineering report'));
-- Result:
-- |     name     |      roles      |     permissions
-- | -------------+-----------------+---------------------
-- |  Backend     | {"Key: Member"} | {read,view_members}
-- |  Engineering | {"Key: Member"} | {read,view_members}

-- A key that never expires: without p_valid (iam.assign_api_key) its expires_at is NULL, as when the
-- API is asked for valid_days null. It works until it is revoked, until its person stops being active
-- (a person's key) or until it has no group left (a group key). A key past its expires_at works nowhere,
-- not even without groups ("Carla's old script", made the day before yesterday for one day).
SAVEPOINT never_expires;
SELECT DISTINCT name, expires_at IS NULL AS never_expires, usable FROM iam.assign_api_key(
    pg_temp.grp('Backend'), iam.system_role('member'),
    p_name => 'Backend sync', p_hash => sha256(convert_to('tk_example-backend-sync', 'UTF8')),
    p_prefix => left('tk_example-backend-sync', 11));
INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at)
VALUES ('Carla''s old script', pg_temp.person('Carla'), sha256(convert_to('tk_example-old-script', 'UTF8')),
        left('tk_example-old-script', 11), now() - interval '1 day');
SELECT v.name, k.expires_at IS NULL AS never_expires, c.key_id IS NOT NULL AS works,
       iam.permission_keys(c.working_mask) AS permissions
FROM (VALUES ('Backend sync',        'tk_example-backend-sync'),
             ('Engineering report',  'tk_example-engineering-report'),
             ('Carla''s old script', 'tk_example-old-script')) AS v(name, key)
JOIN iam.api_keys k ON k.key_hash = sha256(convert_to(v.key, 'UTF8'))
CROSS JOIN LATERAL iam.caller(NULL, sha256(convert_to(v.key, 'UTF8')), pg_temp.grp('Backend')) c
ORDER BY v.name;
-- Result:
-- |      name     | never_expires | usable
-- | --------------+---------------+--------
-- |  Backend sync | t             | t
-- |         name        | never_expires | works |     permissions
-- | --------------------+---------------+-------+---------------------
-- |  Backend sync       | t             | t     | {read,view_members}
-- |  Carla's old script | f             | f     | {}
-- |  Engineering report | f             | t     | {read,view_members}
ROLLBACK TO SAVEPOINT never_expires;

-- When Carla's permissions go down, her key follows (iam.reduce_keys); the group key does not: its
-- rows never change. With a grant of nothing in Backend (she is a member there, not its main manager:
-- a main manager gets no grant in their own group), the script loses Backend; a person's key without
-- groups stays, and can get groups again.
SAVEPOINT lose_rights;
INSERT INTO iam.permission_grants (individual_id, group_id, permissions)
VALUES (pg_temp.person('Carla'), pg_temp.grp('Backend'), 0);
SELECT name, group_name, role, permissions, usable FROM iam.api_keys_of(p_group => pg_temp.grp('Engineering'))
UNION ALL
SELECT name, group_name, role, permissions, usable FROM iam.api_keys_of(p_group => pg_temp.grp('Backend'));
-- Result:
-- |         name        | group_name  |     role     |     permissions     | usable
-- | --------------------+-------------+--------------+---------------------+--------
-- |  Engineering report | Engineering | Member       | {read,view_members} | t
-- |  Carla's script     | Engineering | Main manager | {read,write}        | t
-- |  Engineering report | Backend     | Member       | {read,view_members} | t
ROLLBACK TO SAVEPOINT lose_rights;

-- A group key without groups is revoked: the managers take it out of Backend and Engineering
SAVEPOINT report_gone;
SELECT count(*) AS groups_left FROM keys k, iam.remove_key_from_group(k.key_id, pg_temp.grp('Backend')) r
WHERE k.name = 'Engineering report' AND r.group_id IS NOT NULL;
SELECT r.group_id IS NULL AS no_groups, r.usable FROM keys k, iam.remove_key_from_group(k.key_id, pg_temp.grp('Engineering')) r
WHERE k.name = 'Engineering report';
-- Result:
-- |  groups_left
-- | -------------
-- |            1
-- |  no_groups | usable
-- | -----------+--------
-- |  t         | f
ROLLBACK TO SAVEPOINT report_gone;

-- A call made with Carla's script: the backend sets iam.key_id too, and the audit records it. The
-- script revokes itself; logging in with it then finds no one.
DO $$ BEGIN PERFORM set_config('iam.key_id', k.key_id::text, true) FROM keys k WHERE k.name = 'Carla''s script'; END $$;
SELECT DISTINCT name, usable FROM iam.revoke_api_key((SELECT key_id FROM keys WHERE name = 'Carla''s script'));
SELECT c.individual_id IS NULL AND c.key_id IS NULL AS refused
FROM iam.caller(NULL, sha256(convert_to('tk_example-carlas-script', 'UTF8')), NULL) c;
-- Result:
-- |       name      | usable
-- | ----------------+--------
-- |  Carla's script | f
-- |  refused
-- | ---------
-- |  t

DO $$
BEGIN
    -- a key never makes keys (iam.key_id is still the script's)
    INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at)
    VALUES ('Made by a key', pg_temp.person('Carla'), '\x01', 'x', now() + interval '1 day');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.1 Rejected: %', SQLERRM;
END $$;
DO $$ BEGIN PERFORM set_config('iam.key_id', '', true); END $$;          -- Carla, logged in again

DO $$
BEGIN
    -- a revoked key gets no groups
    PERFORM iam.assign_api_key(pg_temp.grp('Company'), iam.system_role('member'),
                               p_key => (SELECT key_id FROM keys WHERE name = 'Carla''s script'));
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.2 Rejected: %', SQLERRM;
END $$;

DO $$
DECLARE v_key bigint;
BEGIN
    -- more than its person holds: Carla is only a member in Company
    INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at)
    VALUES ('Company manager', pg_temp.person('Carla'), '\x02', 'x', now() + interval '1 day') RETURNING id INTO v_key;
    PERFORM iam.assign_api_key(pg_temp.grp('Company'), iam.system_role('manager'), p_key => v_key);
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.3 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a group key: no more than the person who gives it holds there
    PERFORM iam.assign_api_key(pg_temp.grp('Company'), iam.system_role('manager'),
                               p_name => 'Company report', p_hash => '\x03', p_prefix => 'x');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.4 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a group key alone, without its groups: refused at commit (here at once, to show it)
    INSERT INTO iam.api_keys (name, key_hash, prefix, expires_at)
    VALUES ('Alone', '\x05', 'x', now() + interval '1 day');
    SET CONSTRAINTS iam.a40_group_key_needs_groups IMMEDIATE;
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.5 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a person no longer active gets no keys
    UPDATE iam.individuals SET status = 'suspended' WHERE id = pg_temp.person('Dave');
    INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at)
    VALUES ('Dave''s', pg_temp.person('Dave'), '\x06', 'x', now() + interval '1 day');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.6 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a group already has the key
    PERFORM iam.assign_api_key(pg_temp.grp('Engineering'), iam.system_role('member'),
                               p_key => (SELECT key_id FROM keys WHERE name = 'Engineering report'));
EXCEPTION WHEN unique_violation THEN
    RAISE NOTICE '10.7 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a key never changes
    UPDATE iam.api_keys SET name = 'Renamed' WHERE name = 'Engineering report';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.8 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- a revoked key stays revoked
    UPDATE iam.api_keys SET revoked_at = NULL WHERE name = 'Carla''s script';
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.9 Rejected: %', SQLERRM;
END $$;

DO $$
BEGIN
    -- its rights in a group only go down
    UPDATE iam.api_key_groups SET permissions = iam.all_permissions()
    WHERE api_key_id = (SELECT key_id FROM keys WHERE name = 'Engineering report');
EXCEPTION WHEN check_violation THEN
    RAISE NOTICE '10.10 Rejected: %', SQLERRM;
END $$;
-- Result:
-- | NOTICE:  10.1 Rejected: An API key cannot create keys or give them groups: its person does
-- | NOTICE:  10.2 Rejected: The key "Carla's script" is revoked or expired: create a new one
-- | NOTICE:  10.3 Rejected: A key cannot do more than Carla in group Company, who does not hold write, delete, view_audit, manage_members, manage_subgroups, manage_roles, manage_grants, manage_group, manage_keys, view_statistics there
-- | NOTICE:  10.4 Rejected: A key cannot do more than Carla in group Company, who does not hold write, delete, view_audit, manage_members, manage_subgroups, manage_roles, manage_grants, manage_group, manage_keys, view_statistics there
-- | NOTICE:  10.5 Rejected: A group key is made with its groups (iam.assign_api_key): "Alone" has none
-- | NOTICE:  10.6 Rejected: Only an active person gets API keys
-- | NOTICE:  10.7 Rejected: duplicate key value violates unique constraint "api_key_groups_pkey"
-- | NOTICE:  10.8 Rejected: A key never changes once created: create a new key and revoke this one.
-- | NOTICE:  10.9 Rejected: A revoked key stays revoked: create a new one.
-- | NOTICE:  10.10 Rejected: A key's rights in a group only go down, when its person's do

-- A call made with the group key: it acts as no one. It takes itself out of Backend.
DO $$
BEGIN
    PERFORM set_config('iam.actor_id', '', true);
    PERFORM set_config('iam.key_id', k.key_id::text, true) FROM keys k WHERE k.name = 'Engineering report';
    PERFORM iam.remove_key_from_group(k.key_id, pg_temp.grp('Backend')) FROM keys k WHERE k.name = 'Engineering report';
    PERFORM set_config('iam.key_id', '', true);
    PERFORM set_config('iam.actor_id', pg_temp.person('Carla')::text, true);
END $$;

-- The audit: who acted (none for a group key), with which key (key_id), never the hash; a group's
-- rows carry their group. This example's events only (they happen at now(), in its transaction),
-- not a system key the API made before
SELECT e.action, (SELECT name FROM iam.groups WHERE id = e.group_id) AS grp,
       (SELECT display_name FROM iam.individuals WHERE id = e.actor_id) AS actor, k.name AS by_key,
       COALESCE(e.details -> 'new', e.details -> 'old') ? 'key_hash' AS shows_hash, count(*) AS events
FROM iam.audit_events e LEFT JOIN iam.api_keys k ON k.id = e.key_id
WHERE e.action LIKE 'api_key%' AND e.occurred_at = now() GROUP BY 1, 2, 3, 4, 5 ORDER BY 1, 2, 4;
-- Result:
-- |         action         |     grp     | actor |       by_key       | shows_hash | events
-- | -----------------------+-------------+-------+--------------------+------------+--------
-- |  api_key_groups.delete | Backend     |       | Engineering report | f          |      1
-- |  api_key_groups.insert | Backend     | Carla |                    | f          |      2
-- |  api_key_groups.insert | Engineering | Carla |                    | f          |      2
-- |  api_keys.insert       |             | Carla |                    | f          |      2
-- |  api_keys.update       |             | Carla | Carla's script     | f          |      1
DO $$ BEGIN PERFORM set_config('iam.actor_id', '', true); END $$;        -- System again

-- ---------------------------------------------------------------------
-- 11. Deleting Backend, the lowest level: its links to its parents go with it (a group that still
-- has groups inside it is refused, 4.6)
-- ---------------------------------------------------------------------
DELETE FROM iam.groups WHERE id = pg_temp.grp('Backend');

SELECT * FROM members;
-- Result:
-- |  person | level | group_name  |     via     |     role
-- | --------+-------+-------------+-------------+--------------
-- |  Ana    |     1 | Company     | (direct)    | main_manager
-- |  Carla  |     1 | Company     | Engineering | member
-- |  Carla  |     2 | Engineering | (direct)    | main_manager

-- Backend's history survives: audit_events has no foreign keys
SELECT e.action, count(*) AS events
FROM iam.audit_events e
WHERE e.group_id = (SELECT (d.details -> 'old' ->> 'id')::uuid FROM iam.audit_events d WHERE d.action = 'groups.delete')
GROUP BY e.action
ORDER BY e.action;
-- Result:
-- |         action         | events
-- | -----------------------+--------
-- |  api_key_groups.delete |      2
-- |  api_key_groups.insert |      2
-- |  group_codes.delete    |      2
-- |  group_codes.insert    |      2
-- |  group_codes.update    |      3
-- |  group_members.delete  |      5
-- |  group_members.insert  |      5
-- |  group_members.update  |      3
-- |  groups.delete         |      1
-- |  groups.insert         |      1
-- |  groups.update         |      2

-- ---------------------------------------------------------------------
-- The team, and keys in the groups created later (iam.spread_api_key)
-- ---------------------------------------------------------------------
-- Tina is in the team (role team in the app group): she reads and sees the members of every customer
-- group, also the ones created later. A key given a group with p_below gets the groups below there at
-- that moment, one row each; iam.spread_api_key gives it the groups created below since (the nightly
-- job does it for the system key).
INSERT INTO iam.individuals (display_name, email) VALUES ('Tina', 'tina@example.com'), ('Uwe', 'uwe@example.com'),
       ('Sam', 'sam@example.com');
INSERT INTO iam.group_members (group_id, individual_id, role_id)
VALUES (iam.system_group_id(), pg_temp.person('Tina'), iam.system_role('team')),
       (iam.system_group_id(), pg_temp.person('Sam'), iam.system_role('team_support'));
INSERT INTO iam.groups (name, main_manager_id) VALUES ('Shop', pg_temp.person('Uwe'));
SELECT count(*) AS key_groups
FROM iam.assign_api_key(pg_temp.grp('Shop'), iam.system_role('member'), p_below => true,
    p_name => 'Shop report', p_hash => sha256(convert_to('tk_example-shop-report', 'UTF8')),
    p_prefix => 'tk_example-', p_valid => NULL);
-- Groups created after the key, below Shop: not the key's yet
INSERT INTO iam.groups (name, main_manager_id) VALUES ('Shop Berlin', pg_temp.person('Uwe')), ('Shop Hamburg', pg_temp.person('Uwe'));
INSERT INTO iam.group_subgroups (parent_id, child_id, role_id)
SELECT pg_temp.grp('Shop'), id, iam.system_role('member') FROM iam.groups WHERE name IN ('Shop Berlin', 'Shop Hamburg');
SELECT iam.spread_api_key((SELECT id FROM iam.api_keys WHERE name = 'Shop report'), pg_temp.grp('Shop')) AS groups_added;
-- Result: Shop Berlin and Shop Hamburg get the key, with its role in Shop (run again: 0)
-- |  groups_added
-- | --------------
-- |             2

SELECT name AS group_name, roles, permissions
FROM iam.groups_of_key((SELECT id FROM iam.api_keys WHERE name = 'Shop report'));
-- Result: one row per group, so every check stays one lookup
-- |  group_name   |      roles      |     permissions
-- | --------------+-----------------+---------------------
-- |  Shop         | {"Key: Member"} | {read,view_members}
-- |  Shop Berlin  | {"Key: Member"} | {read,view_members}
-- |  Shop Hamburg | {"Key: Member"} | {read,view_members}

SELECT name AS group_name, roles, permissions FROM iam.groups_of(pg_temp.person('Tina'))
WHERE name LIKE 'Shop%' OR name = 'Platform' ORDER BY name;
-- Result: the team reaches every customer group; all_tables only in Platform
-- |   group_name  |            roles            |                       permissions
-- | --------------+-----------------------------+---------------------------------------------------------
-- |  Platform     | {Team}                      | {read,write,delete,view_members,view_audit,manage_subgroups,all_tables}
-- |  Shop         | {"Team in Platform, above"} | {read,view_members,view_statistics}
-- |  Shop Berlin  | {"Team in Platform, above"} | {read,view_members,view_statistics}
-- |  Shop Hamburg | {"Team in Platform, above"} | {read,view_members,view_statistics}

SELECT name AS group_name, permissions FROM iam.groups_of(pg_temp.person('Sam')) WHERE name = 'Shop';
-- Result: team support also manages the people of every customer group
-- |  group_name |                         permissions
-- | ------------+-------------------------------------------------------------
-- |  Shop       | {read,view_members,manage_members,manage_managers,view_statistics}

SELECT count(*) AS drift FROM iam.v_inherited_members_drift;    -- always 0
-- Repair, if the drift view ever shows rows:
-- SELECT iam.sync_inherited_members(ARRAY(SELECT DISTINCT individual_id FROM iam.v_inherited_members_drift));

ROLLBACK;
