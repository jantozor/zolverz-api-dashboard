-- =====================================================================
-- IAM: individuals, groups, hierarchy, roles, permissions, audit
-- PostgreSQL 18+
-- WARNING: drops and recreates every object below. Development only.
--
-- Permissions of a person in a group:
--   1. a permission_grants row for (person, group): its mask is final, the source of truth.
--      Grants exist only for members of the group, and are wiped whenever the person's role
--      there changes: the backend sets them again if they still apply.
--   2. otherwise the OR of
--        - the person's roles in group_members for that group, and
--        - roles.subgroup_permissions of their DIRECT roles in groups above it.
--
-- System roles (usable in every group):
--   guest         no permissions
--   member        read, view_members                         in its group only
--   editor        read, write, delete, view_members          in its group only
--   manager       every permission but all_tables and manage_managers (iam.manager_permissions)
--                 in its group only
--   main_manager  a manager's and manage_managers (iam.main_manager_permissions), in its group and
--                 in every group below it (a manager there too).
--                 Held by the group's main manager only (groups.main_manager_id).
--   team          read, write, delete, view_members, view_audit, manage_subgroups and all_tables, for
--                 the team in the app group, and read, view_members and view_statistics in every group below it (every
--                 customer group, also the ones created later): manage_subgroups to create the
--                 customers' groups, all_tables to read and change every table with the generic tools
--                 (never another person's personal data: that rule is the backend's, in access.py)
--   team_support  the team's in the app group, and in every group below it also manage_members,
--                 manage_managers and view_statistics: the people of the customers' groups (members, managers, member join
--                 codes), never their content, grants, roles, keys or settings, nor a main manager's
--                 code (that is the team managers'). Given by a team manager only (access.py).
--   team_manager  every permission in the app group (all_tables too), and a main manager's in every
--                 group below it: the team's managers. They add team members and team managers
--                 (join codes: the first comes from db_init.py), and act as a main manager above every
--                 customer group (access.py; giving manage_managers: access.py, all_tables and
--                 manage_managers in the app group). The app group itself is never handed over: its
--                 main manager stays System.
-- all_tables is held by the platform team only, in the app group: no other role holds it, and the
-- backend gives it nowhere else (access.py). Holding it means being the team.
-- manage_managers: appointing, demoting and removing managers (whoever holds manage_members there).
-- The main manager holds it, and gives it (access.py, with iam.is_main_manager_or_above); managers do not.
-- view_statistics: the group's statistics (group results, aggregated over its members; the backend
-- withholds those counting too few people). Managers, main managers and the team have it; members
-- and editors do not, unless a grant gives it.
-- Who owns a group (hands it over, deletes it) is its main manager or one above, by who they are
-- (groups.main_manager_id: iam.is_main_manager_or_above), never by a role's bits; and the team
-- managers in every customer group, which the backend checks (access.py).
-- Adding a permission: INSERT its row with the next free bit (a key and bit never change, a row is
-- never deleted: a10_permission_fixed, a10_permission_kept), then in the same transaction store the
-- system roles' masks again (manager, main_manager, team_manager: they are written out at seed
-- time) and add it where the team roles should have it. On a development database the seed below
-- does this.
-- The main_manager role is the main manager's only: it comes with groups.main_manager_id, never as
-- a member's, a subgroup link's or a join code's role.
-- A custom role of a group (roles.group_id) mixes its own masks: what it gives in the group
-- (permissions) and what it also gives in every group below (subgroup_permissions).
--
-- Joining without a manager: a join code (iam.group_codes). A main-manager code makes whoever
-- redeems it the group's main manager (the previous one leaves the group); a member code adds them
-- with the code's role. Only the code's SHA-256 is stored. Tries are limited per person
-- (iam.code_attempts): 10 that did not succeed in 15 minutes, set by the backend.
--
-- API keys, for scripts and agents (iam.api_keys). A person's key (individual_id) acts as that
-- person; a group key (individual_id NULL) acts as no one, only as itself in its groups. A key never
-- changes once created, except being revoked. Its rows in iam.api_key_groups give it a role and
-- permissions (NULL: the role's) in each group it works in, never more than its person holds
-- there (a group key: than whoever gives it the row). No hierarchy: a key works only in its groups.
-- A person's key lives as long as its person: it gets groups whenever its person gives them, keeps
-- working without groups, is revoked when its person is no longer active, and goes when they are
-- deleted. When the person's permissions in a group go down, the database lowers the row's
-- permissions to what they still hold, or removes the row at nothing (iam.reduce_keys). A group key
-- is made with its groups (iam.assign_api_key, in one transaction: a group key without groups is
-- refused at commit); its rows never change, and once it has no group left it is revoked. Keys
-- never create keys or give them groups. Only the key's SHA-256 is stored.
-- The system key: the platform's own key, a group key of the Platform group with the team role.
-- The backend makes it with iam.assign_api_key at startup when CREATE_SYSTEM_KEY is on
-- (api/access.py create_system_key).
--
-- Maintained by the database:
--   - every group's main manager is a direct member with the main_manager role; when the main
--     manager changes, the previous one keeps a direct membership as manager
--   - a group with no other parent sits directly under the app group as guest (no permissions
--     there): every new group, and one whose last parent goes. Once it has another parent that
--     link goes: the app group reaches it through its parents. A group can have several parents
--   - members of a subgroup get a row in each parent group with the link's role
--     (group_members.via_group_id = that subgroup), at every level
--   - only active people join groups, manage them, get grants or create personal keys
--   - inactive people keep memberships and grants but lose access and personal keys
--   - hand over groups with other active members first. Solo groups sleep with their manager.
-- See 01_example_account_lifecycle.sql for the reversible steps. Erasure is a later migration.
--
-- Called by the backend: the last section of this file.
-- The backend only writes direct memberships (via_group_id NULL), subgroup links,
-- roles, grants and groups.main_manager_id.
-- =====================================================================

CREATE SCHEMA IF NOT EXISTS iam;
-- Trigram indexes: a select_rows 'contains' filter (ILIKE '%text%') stays fast on millions of rows
CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- DROP
DROP VIEW IF EXISTS iam.v_inherited_members_drift CASCADE;
DROP VIEW IF EXISTS iam.v_expected_inherited_members CASCADE;

DROP TABLE IF EXISTS iam.erasures, iam.retired_logins, iam.deletion_delivery;
DROP TABLE IF EXISTS iam.code_attempts CASCADE;
DROP TABLE IF EXISTS iam.api_key_groups CASCADE;
DROP TABLE IF EXISTS iam.api_keys CASCADE;
DROP TABLE IF EXISTS iam.group_codes CASCADE;
DROP TABLE IF EXISTS iam.audit_events CASCADE;
DROP TABLE IF EXISTS iam.auth_identities CASCADE;
DROP TABLE IF EXISTS iam.permission_grants CASCADE;
DROP TABLE IF EXISTS iam.group_closure CASCADE;
DROP TABLE IF EXISTS iam.group_members CASCADE;
DROP TABLE IF EXISTS iam.group_subgroups CASCADE;
DROP TABLE IF EXISTS iam.roles CASCADE;
DROP TABLE IF EXISTS iam.permissions CASCADE;
DROP TABLE IF EXISTS iam.groups CASCADE;
DROP TABLE IF EXISTS iam.individuals CASCADE;

DROP TYPE IF EXISTS iam.record_status CASCADE;
DROP TYPE IF EXISTS iam.account_state CASCADE;
DROP TYPE IF EXISTS iam.person_status CASCADE;
DROP TYPE IF EXISTS iam.code_purpose CASCADE;

DROP FUNCTION IF EXISTS iam.deletion_wait() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_set_updated_at() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_status_ts() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_reject_change() CASCADE;
DROP FUNCTION IF EXISTS iam.system_role(varchar) CASCADE;
DROP FUNCTION IF EXISTS iam.all_permissions() CASCADE;
DROP FUNCTION IF EXISTS iam.manager_permissions() CASCADE;
DROP FUNCTION IF EXISTS iam.main_manager_permissions() CASCADE;
DROP FUNCTION IF EXISTS iam.permission_mask(varchar[]) CASCADE;
DROP FUNCTION IF EXISTS iam.permission_keys(bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_valid_mask() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_grant_requires_member() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_reset_grant() CASCADE;
DROP FUNCTION IF EXISTS iam.code_hash(text) CASCADE;
DROP FUNCTION IF EXISTS iam.create_group_code(uuid, iam.code_purpose, uuid, integer, interval) CASCADE;
DROP FUNCTION IF EXISTS iam.redeem_group_code(uuid, text, bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.codes_of(uuid, bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.revoke_group_code(bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.code_attempt(uuid, integer, interval) CASCADE;
DROP FUNCTION IF EXISTS iam.members_of(uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.subgroups_of(uuid, text, integer, integer) CASCADE;
DROP FUNCTION IF EXISTS iam.can_hand_over(uuid, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.is_main_manager_or_above(uuid, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.key_id() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_individual_time_zone() CASCADE;
DROP FUNCTION IF EXISTS iam.is_time_zone(text) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_new_key() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_group_key_needs_groups() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_revoke_keys_of_inactive() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_key_group_within() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_key_group_gone() CASCADE;
DROP FUNCTION IF EXISTS iam.reduce_keys(uuid[]) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_reduce_keys() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_reduce_keys_role() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_reduce_keys_unlink() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_key_role_frozen() CASCADE;
DROP FUNCTION IF EXISTS iam.key_bits(bigint, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.caller(text, bytea, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.provision_login(text, varchar, boolean, varchar, varchar, varchar) CASCADE;
DROP FUNCTION IF EXISTS iam.spread_api_key(bigint, uuid, boolean) CASCADE;
DROP FUNCTION IF EXISTS iam.assign_api_key(uuid, uuid, bigint, boolean, bigint, varchar, bytea, varchar, interval) CASCADE;
DROP FUNCTION IF EXISTS iam.api_keys_of(uuid, uuid, bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.revoke_api_key(bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.remove_key_from_group(bigint, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.groups_of_key(bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_main_manager_member() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_protect_main_manager() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_no_grant_for_main_manager() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_active_person() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_account_state() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_deletion_request() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_archive_managed_groups() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_managed_archive() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_check_joinable() CASCADE;
DROP FUNCTION IF EXISTS iam.handover_required(uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_main_manager_role_only() CASCADE;
DROP FUNCTION IF EXISTS iam.closure_paths_via(uuid, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_group_closure_self() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_subgroup_added() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_subgroup_removed() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_app_link() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_role_in_scope() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_audit() CASCADE;
DROP FUNCTION IF EXISTS iam.effective_permissions(uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.effective_mask(uuid, uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.groups_of(uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.mask_in(uuid, uuid, bigint) CASCADE;
DROP FUNCTION IF EXISTS iam.sync_inherited_members(uuid[]) CASCADE;
DROP FUNCTION IF EXISTS iam.sync_inherited_members_below(uuid) CASCADE;
DROP FUNCTION IF EXISTS iam.tg_inherited_rows_guard() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_sync_person() CASCADE;
DROP FUNCTION IF EXISTS iam.tg_sync_subtree() CASCADE;


-- =====================================================================
-- TYPES
-- =====================================================================

-- Groups and other archivable records can be suspended or archived.
CREATE TYPE iam.record_status AS ENUM ('active', 'suspended', 'archived');
-- People may deactivate themselves. Only an administrator can lift a suspension.
-- Deleted is permanent. Only the future erasure procedure may enter that state.
CREATE TYPE iam.person_status AS ENUM ('active', 'suspended', 'deactivated', 'deleted');

-- Common response for account actions. The deadline is calculated from the request.
CREATE TYPE iam.account_state AS (
    individual_id uuid, status iam.person_status, status_changed_at timestamptz,
    deletion_requested_at timestamptz, deletion_due_at timestamptz
);

-- What a join code does: make its redeemer the group's main manager, or add them as a member
CREATE TYPE iam.code_purpose AS ENUM ('main_manager', 'member');


-- =====================================================================
-- THE SYSTEM INDIVIDUAL AND THE APP GROUP
-- Fixed ids, before the tables, so column defaults and every function below may use them
-- =====================================================================

CREATE OR REPLACE FUNCTION iam.system_id() RETURNS uuid
LANGUAGE sql IMMUTABLE AS $$
    SELECT '01a13f5b-a3c7-7d1f-b282-2ef51296ce0b'::uuid
$$;

-- Canonical language of the base labels. Choose it before loading product data.
CREATE OR REPLACE FUNCTION iam.default_language() RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT 'en'::text
$$;

-- Who is writing: iam.actor_id, or the System individual when it is not set
CREATE OR REPLACE FUNCTION iam.actor_id() RETURNS uuid
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('iam.actor_id', true), '')::uuid, iam.system_id())
$$;

-- The API key acting, when a key makes the call (set by the backend with iam.actor_id, for this
-- transaction only). NULL: a person logged in, or SQL.
CREATE OR REPLACE FUNCTION iam.key_id() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT NULLIF(current_setting('iam.key_id', true), '')::bigint
$$;

CREATE OR REPLACE FUNCTION iam.system_group_id() RETURNS uuid
LANGUAGE sql IMMUTABLE AS $$
    SELECT '01a13f63-f5a7-7c48-8e7d-5c01b615e9e4'::uuid
$$;

-- A time zone name PostgreSQL knows (Europe/Berlin), for the check on individuals.time_zone. Only
-- names: offsets (+02:00) and POSIX rules (UTC+3, which means 3 hours west of UTC) are refused.
CREATE OR REPLACE FUNCTION iam.is_time_zone(p_name text) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM pg_timezone_names z WHERE z.name = p_name)
$$;

-- Thirty elapsed days from the request, independent of DST or the date of deactivation.
CREATE OR REPLACE FUNCTION iam.deletion_wait() RETURNS interval
LANGUAGE sql IMMUTABLE AS $$ SELECT interval '720 hours' $$;


-- =====================================================================
-- TABLES
-- =====================================================================

CREATE TABLE iam.individuals (
    id                 uuid PRIMARY KEY DEFAULT uuidv7(),
    display_name       varchar(200) NOT NULL,
    email              varchar(320) NOT NULL,
    email_verified     boolean NOT NULL DEFAULT false,
    given_name         varchar(100),
    family_name        varchar(100),
    locale             varchar(16),
    -- Validate the time zone on insert and when the person changes it.
    time_zone          varchar(64) NOT NULL DEFAULT 'Europe/Berlin',
    status             iam.person_status NOT NULL DEFAULT 'active',
    status_changed_at  timestamptz NOT NULL DEFAULT now(),
    deletion_requested_at timestamptz,
    CONSTRAINT chk_deletion_request CHECK (
        deletion_requested_at IS NULL OR status = 'deactivated'
    ),
    -- Erasure preserves the UUID, locale and time zone. Optional names must also
    -- be empty strings once erased. A NULL comparison must not pass the check.
    CONSTRAINT chk_individual_profile CHECK (
        CASE WHEN status = 'deleted' THEN
            display_name = '' AND email = '' AND NOT email_verified
            AND given_name IS NOT DISTINCT FROM '' AND family_name IS NOT DISTINCT FROM ''
        ELSE
            btrim(display_name) <> '' AND btrim(email) <> ''
        END
    ),
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX uq_individuals_email ON iam.individuals (lower(email)) WHERE email_verified;


-- Compare the indexed request time with now() - iam.deletion_wait().
CREATE INDEX ix_individuals_deletion ON iam.individuals (deletion_requested_at, id)
    WHERE deletion_requested_at IS NOT NULL;

CREATE TABLE iam.groups (
    id                 uuid PRIMARY KEY DEFAULT uuidv7(),
    name               varchar(200) NOT NULL,
    description        text,
    main_manager_id    uuid NOT NULL REFERENCES iam.individuals (id) ON DELETE RESTRICT,
    status             iam.record_status NOT NULL DEFAULT 'active',
    archived_with_manager boolean NOT NULL DEFAULT false CHECK (NOT archived_with_manager OR status = 'archived'),
    status_changed_at  timestamptz NOT NULL DEFAULT now(),
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_groups_main_manager ON iam.groups (main_manager_id);
-- Searching by name in long lists ({"name": {"contains": ...}} in select_rows: ILIKE '%...%'): trigrams
CREATE INDEX ix_groups_name_trgm ON iam.groups USING gin (name gin_trgm_ops);
COMMENT ON COLUMN iam.groups.main_manager_id IS
    'Always a direct member with the Manager role (added by triggers on insert and change). '
    'That membership cannot be removed or demoted while they are main manager.';


CREATE TABLE iam.permissions (
    bit_index    smallint PRIMARY KEY CHECK (bit_index BETWEEN 0 AND 62),
    mask         bigint GENERATED ALWAYS AS (1::bigint << bit_index) STORED,
    key          varchar(100) NOT NULL UNIQUE,
    description  text NOT NULL
);
COMMENT ON TABLE iam.permissions IS
    'Checked by application code. Added only by migrations. '
    'Bit positions are permanent: never renumber or reuse one. Bit 63 (sign bit) is not used.';


CREATE TABLE iam.roles (
    id                    uuid PRIMARY KEY DEFAULT uuidv7(),
    group_id              uuid REFERENCES iam.groups (id) ON DELETE CASCADE,
    key                   varchar(100) NOT NULL,
    name                  varchar(200) NOT NULL,
    description           text,
    permissions           bigint NOT NULL DEFAULT 0 CHECK (permissions >= 0),
    subgroup_permissions  bigint NOT NULL DEFAULT 0 CHECK (subgroup_permissions >= 0),
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_roles_scope_key UNIQUE NULLS NOT DISTINCT (group_id, key)
);
COMMENT ON COLUMN iam.roles.group_id IS
    'NULL = system role usable everywhere. Set = custom role usable in this group and below. Cannot change.';
COMMENT ON COLUMN iam.roles.permissions IS
    'Bitmask of iam.permissions.mask: what the role gives in the group where it is held.';
COMMENT ON COLUMN iam.roles.subgroup_permissions IS
    'Bitmask: what the role also gives in every group below, when held as a DIRECT membership. 0 = nothing below.';


CREATE TABLE iam.group_subgroups (
    parent_id   uuid NOT NULL REFERENCES iam.groups (id) ON DELETE RESTRICT,
    child_id    uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,   -- a group goes with its links up
    role_id     uuid NOT NULL REFERENCES iam.roles (id) ON DELETE NO ACTION,
    created_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (parent_id, child_id),
    CONSTRAINT uq_subgroup_link_role UNIQUE (parent_id, child_id, role_id),   -- target of fk_member_link
    CONSTRAINT chk_subgroup_not_self CHECK (parent_id <> child_id)
);
CREATE INDEX ix_group_subgroups_child ON iam.group_subgroups (child_id, parent_id);
CREATE INDEX ix_group_subgroups_role ON iam.group_subgroups (role_id);
COMMENT ON TABLE iam.group_subgroups IS
    'Source of truth for the hierarchy: one row per direct link and the role it gives. A group can have '
    'several parents; the app group is a direct parent only of groups with no other.';
COMMENT ON COLUMN iam.group_subgroups.role_id IS
    'Role every member of the child group gets in the parent group (as group_members rows with via_group_id = child).';


CREATE TABLE iam.group_members (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id       uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    individual_id  uuid NOT NULL REFERENCES iam.individuals (id) ON DELETE CASCADE,
    via_group_id   uuid,
    role_id        uuid NOT NULL REFERENCES iam.roles (id) ON DELETE NO ACTION,
    created_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT uq_group_member UNIQUE NULLS NOT DISTINCT (group_id, individual_id, via_group_id),
    -- Inherited rows must match an existing link and carry its role:
    -- link deleted -> rows deleted, link role changed -> rows follow
    CONSTRAINT fk_member_link FOREIGN KEY (group_id, via_group_id, role_id)
        REFERENCES iam.group_subgroups (parent_id, child_id, role_id)
        ON UPDATE CASCADE ON DELETE CASCADE
);
CREATE INDEX ix_group_members_individual ON iam.group_members (individual_id, group_id);
CREATE INDEX ix_group_members_role ON iam.group_members (role_id);
CREATE INDEX ix_group_members_via ON iam.group_members (via_group_id, group_id) WHERE via_group_id IS NOT NULL;
COMMENT ON COLUMN iam.group_members.via_group_id IS
    'NULL = direct member, role chosen by an admin. '
    'Set = member because they belong to this subgroup (always one level down); role is the link''s role. '
    'Maintained by the database; writes from anywhere else are rejected.';


CREATE TABLE iam.group_closure (
    ancestor_id    uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    descendant_id  uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    path_count     bigint NOT NULL DEFAULT 1 CHECK (path_count > 0),
    PRIMARY KEY (ancestor_id, descendant_id)
);
CREATE INDEX ix_group_closure_up ON iam.group_closure (descendant_id, ancestor_id);
COMMENT ON TABLE iam.group_closure IS
    'Derived from group_subgroups by triggers: every ancestor/descendant pair, incl. one self row per group. '
    'Never written directly; holds no original data.';


CREATE TABLE iam.permission_grants (
    individual_id  uuid NOT NULL REFERENCES iam.individuals (id) ON DELETE CASCADE,
    group_id       uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    permissions    bigint NOT NULL CHECK (permissions >= 0),
    created_at     timestamptz NOT NULL DEFAULT now(),
    updated_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (individual_id, group_id)
);
CREATE INDEX ix_permission_grants_group ON iam.permission_grants (group_id);
COMMENT ON TABLE iam.permission_grants IS
    'Personal override for one group, only for members of that group, never inherited. '
    'Its permissions replace everything else in that group (0 = no access there). '
    'Deleted automatically when the person stops being a member.';


CREATE TABLE iam.auth_identities (
    subject            varchar(255) PRIMARY KEY,
    individual_id      uuid NOT NULL REFERENCES iam.individuals (id) ON DELETE CASCADE,
    provider           varchar(50) NOT NULL,
    -- issuer             varchar(500) NOT NULL,
    -- subject            varchar(255) NOT NULL,
    valid_from         timestamptz, -- exclude older access tokens after fresh registration
    email_at_provider  varchar(320),
    last_login_at      timestamptz,
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now()
    -- CONSTRAINT uq_identity_issuer_subject UNIQUE (issuer, subject)
);
CREATE INDEX ix_auth_identities_individual ON iam.auth_identities (individual_id);
COMMENT ON TABLE iam.auth_identities IS
    'One row per login method. All subjects come from one issuer (the Auth0 tenant); '
    'the backend rejects tokens from any other issuer. Add an issuer column if that ever changes.';


-- A receipt belongs to one completed request. No recipient, mail contents or token.
CREATE TABLE iam.erasures (
    individual_id uuid PRIMARY KEY REFERENCES iam.individuals,
    requested_at timestamptz NOT NULL,
    accepted_at timestamptz NOT NULL,
    erased_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (requested_at <= accepted_at AND accepted_at <= erased_at)
);

-- One issuer, as in iam.auth_identities. Prevent the very next token from
-- recreating an account. No link to a person. Treat digests as sensitive.
CREATE TABLE iam.retired_logins (
    subject_digest bytea PRIMARY KEY,
    retired_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- No recipient addresses or mail bodies in retry state.
CREATE TABLE iam.deletion_delivery (
    individual_id uuid PRIMARY KEY REFERENCES iam.individuals,
    requested_at timestamptz NOT NULL,
    attempts integer NOT NULL DEFAULT 0,
    last_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    accepted_at timestamptz
);

CREATE TABLE iam.audit_events (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    occurred_at  timestamptz NOT NULL DEFAULT now(),
    actor_id     uuid,                              -- who acted (System: SQL); NULL: a group key
    key_id       bigint,                            -- the API key that acted; NULL: a person logged in, or SQL
    action       varchar(100) NOT NULL,
    group_id     uuid,
    details      jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX ix_audit_action_time ON iam.audit_events (action, occurred_at, id);
CREATE INDEX ix_audit_events_group ON iam.audit_events (group_id, occurred_at);
CREATE INDEX ix_audit_events_actor ON iam.audit_events (actor_id, occurred_at);
CREATE INDEX ix_audit_events_key ON iam.audit_events (key_id, occurred_at) WHERE key_id IS NOT NULL;
COMMENT ON TABLE iam.audit_events IS 'Append-only. No foreign keys on purpose, so history survives deletions.';


CREATE TABLE iam.group_codes (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id    uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    code_hash   bytea NOT NULL,                -- SHA-256 of the code (iam.code_hash); the code is never stored
    purpose     iam.code_purpose NOT NULL,
    role_id     uuid REFERENCES iam.roles (id) ON DELETE CASCADE,       -- the role a member code gives
    max_uses    integer NOT NULL DEFAULT 1 CHECK (max_uses > 0),
    uses        integer NOT NULL DEFAULT 0 CHECK (uses >= 0),
    expires_at  timestamptz NOT NULL,
    created_by  uuid NOT NULL DEFAULT iam.actor_id(),
    created_at  timestamptz NOT NULL DEFAULT now(),
    revoked_at  timestamptz,
    CONSTRAINT uq_group_codes_hash UNIQUE (code_hash),
    CONSTRAINT chk_group_codes_uses CHECK (uses <= max_uses),
    CONSTRAINT chk_group_codes_purpose CHECK (CASE purpose
        WHEN 'main_manager' THEN role_id IS NULL AND max_uses = 1
        ELSE role_id IS NOT NULL END)
);
CREATE INDEX ix_group_codes_group ON iam.group_codes (group_id);
CREATE INDEX ix_group_codes_role ON iam.group_codes (role_id) WHERE role_id IS NOT NULL;
COMMENT ON TABLE iam.group_codes IS
    'Join codes. main_manager: whoever redeems it becomes the main manager (one use); member: whoever '
    'redeems it joins with role_id, up to max_uses times. Valid until expires_at or revoked_at.';


-- One row per try at a join code that has not succeeded (iam.code_attempt). Old rows are removed by
-- the next try of the same person.
CREATE TABLE iam.code_attempts (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    individual_id  uuid NOT NULL REFERENCES iam.individuals (id) ON DELETE CASCADE,
    attempted_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ix_code_attempts_individual ON iam.code_attempts (individual_id, attempted_at);


CREATE TABLE iam.api_keys (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name           varchar(200) NOT NULL,             -- what it is for, e.g. "Household report agent"
    individual_id  uuid REFERENCES iam.individuals (id) ON DELETE CASCADE,   -- whom it acts as; NULL: a group key
    key_hash       bytea NOT NULL,                    -- SHA-256 of the key; the key is never stored
    prefix         varchar(16) NOT NULL,              -- its first characters, to recognise it in a list
    expires_at     timestamptz,                       -- NULL: never expires
    created_at     timestamptz NOT NULL DEFAULT now(),
    revoked_at     timestamptz,
    last_used_at   timestamptz,                       -- updated at most once a minute
    CONSTRAINT uq_api_keys_hash UNIQUE (key_hash)
);
CREATE INDEX ix_api_keys_individual ON iam.api_keys (individual_id) WHERE individual_id IS NOT NULL;
COMMENT ON TABLE iam.api_keys IS
    'Keys for scripts and agents: a person''s (individual_id) or a group''s (individual_id NULL). What it '
    'may do, group by group: iam.api_key_groups. Only revoked_at and last_used_at change. '
    'expires_at NULL means the key never expires: it works until revoked, until its person stops '
    'being active (a person''s key), or until it has no group left (a group key).';


CREATE TABLE iam.api_key_groups (
    api_key_id     bigint NOT NULL REFERENCES iam.api_keys (id) ON DELETE CASCADE,
    group_id       uuid NOT NULL REFERENCES iam.groups (id) ON DELETE CASCADE,
    role_id        uuid NOT NULL REFERENCES iam.roles (id) ON DELETE CASCADE,
    permissions    bigint CHECK (permissions >= 0),   -- what it may do here; NULL: the role's permissions
    created_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (api_key_id, group_id)
);
CREATE INDEX ix_api_key_groups_group ON iam.api_key_groups (group_id);
CREATE INDEX ix_api_key_groups_role ON iam.api_key_groups (role_id);
COMMENT ON TABLE iam.api_key_groups IS
    'The groups a key works in, each with its role and permissions there (permissions NULL: the role''s). '
    'Never more than the key''s person holds there; a person''s key is lowered when their permissions go down.';


-- =====================================================================
-- FUNCTIONS
-- =====================================================================



CREATE OR REPLACE FUNCTION iam.tg_set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END $$;


-- Reading pg_timezone_names on every profile or status update is expensive.
-- Preserve the constraint name used by the API to explain invalid input.
CREATE OR REPLACE FUNCTION iam.tg_individual_time_zone() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.time_zone IS NOT DISTINCT FROM OLD.time_zone THEN
        RETURN NEW;
    END IF;
    IF NEW.time_zone IS NOT NULL AND NOT iam.is_time_zone(NEW.time_zone) THEN
        RAISE EXCEPTION 'Choose a known time zone such as Europe/Berlin'
            USING ERRCODE = 'check_violation', CONSTRAINT = 'chk_individuals_time_zone';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION iam.tg_status_ts() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        NEW.status_changed_at := now();
    END IF;
    RETURN NEW;
END $$;


-- Refuses the change with the message given as the trigger's argument (TG_ARGV[0]). Shared: the
-- evidence and survey schemas attach it to their tables too.
CREATE OR REPLACE FUNCTION iam.tg_reject_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '%', TG_ARGV[0] USING ERRCODE = 'check_violation';
END $$;


-- iam.system_role('manager') -> id of the system role with that key
CREATE OR REPLACE FUNCTION iam.system_role(p_key varchar) RETURNS uuid
LANGUAGE sql STABLE AS $$
    SELECT r.id FROM iam.roles r WHERE r.group_id IS NULL AND r.key = p_key
$$;


-- ---------------------------------------------------------------------
-- Permission masks
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION iam.all_permissions() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(bit_or(mask), 0) FROM iam.permissions
$$;


-- iam.permission_mask('read', 'write') -> 3. Unknown keys raise an error.
CREATE OR REPLACE FUNCTION iam.permission_mask(VARIADIC p_keys varchar[]) RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_mask     bigint;
    v_unknown  varchar[];
BEGIN
    SELECT COALESCE(bit_or(p.mask), 0),
           array_agg(u.key) FILTER (WHERE p.key IS NULL)
    INTO v_mask, v_unknown
    FROM unnest(p_keys) AS u(key)
    LEFT JOIN iam.permissions p ON p.key = u.key;

    IF v_unknown IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown permission(s): %', v_unknown;
    END IF;
    RETURN v_mask;
END $$;


-- iam.permission_keys(3) -> {read,write}
CREATE OR REPLACE FUNCTION iam.permission_keys(p_mask bigint) RETURNS varchar[]
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(array_agg(key ORDER BY bit_index), '{}')
    FROM iam.permissions
    WHERE (p_mask & mask) <> 0
$$;


-- What a manager holds: every permission but the reserved ones, listed here once. all_tables is the
-- platform team's (in the Platform group only), manage_managers the main manager's (and whom they
-- give it). A new permission reaches managers and main managers unless it is listed here.
CREATE OR REPLACE FUNCTION iam.manager_permissions() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT iam.all_permissions() & ~iam.permission_mask('all_tables', 'manage_managers')
$$;


-- What a main manager holds, in their group and in every group below: a manager's, and manage_managers.
CREATE OR REPLACE FUNCTION iam.main_manager_permissions() RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT iam.manager_permissions() | iam.permission_mask('manage_managers')
$$;


-- Masks can't have a foreign key, so reject bits not defined in iam.permissions.
-- Roles have two masks, grants one.
CREATE OR REPLACE FUNCTION iam.tg_valid_mask() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_used     bigint;
    v_unknown  bigint;
BEGIN
    v_used := NEW.permissions
              | COALESCE((to_jsonb(NEW) ->> 'subgroup_permissions')::bigint, 0);
    v_unknown := v_used & ~ iam.all_permissions();
    IF v_unknown <> 0 THEN
        RAISE EXCEPTION 'Unknown permission bits in %: %', TG_TABLE_NAME, v_unknown
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- ---------------------------------------------------------------------
-- Grants only for members
-- ---------------------------------------------------------------------

CREATE OR REPLACE FUNCTION iam.tg_grant_requires_member() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- Lock the membership rows like a foreign key would, so they can't vanish before commit
    PERFORM 1
    FROM iam.group_members m
    WHERE m.group_id = NEW.group_id
      AND m.individual_id = NEW.individual_id
    FOR KEY SHARE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Individual % is not a member of group %, so they cannot have a grant there',
                        NEW.individual_id, NEW.group_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;
    RETURN NEW;
END $$;


-- A grant is the final word on what a person may do in a group, so it holds only for the role it
-- was given with: when the person's role there changes (a membership row added, its role changed,
-- or removed: also through a group below), their grant there is wiped. The backend sets it again.
CREATE OR REPLACE FUNCTION iam.tg_reset_grant() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_row iam.group_members := CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
BEGIN
    DELETE FROM iam.permission_grants gr
    WHERE gr.group_id = v_row.group_id
      AND gr.individual_id = v_row.individual_id;
    RETURN NULL;
END $$;


-- ---------------------------------------------------------------------
-- Main manager
-- ---------------------------------------------------------------------

-- Makes the group's main manager a direct member with the main_manager role. When the main manager
-- changes, the previous one keeps their direct membership as manager (only in this group); the
-- backend removes it when they should leave (as redeeming a main-manager code does).
CREATE OR REPLACE FUNCTION iam.tg_main_manager_member() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_manager uuid := iam.system_role('main_manager');
BEGIN
    IF TG_OP = 'UPDATE' THEN
        UPDATE iam.group_members m
        SET role_id = iam.system_role('manager')
        WHERE m.group_id = NEW.id
          AND m.individual_id = OLD.main_manager_id
          AND m.via_group_id IS NULL;
    END IF;
    IF EXISTS (SELECT 1 FROM iam.group_members m
               WHERE m.group_id = NEW.id
                 AND m.individual_id = NEW.main_manager_id
                 AND m.via_group_id IS NULL) THEN
        UPDATE iam.group_members m
        SET role_id = v_manager
        WHERE m.group_id = NEW.id
          AND m.individual_id = NEW.main_manager_id
          AND m.via_group_id IS NULL
          AND m.role_id <> v_manager;
    ELSE
        INSERT INTO iam.group_members (group_id, individual_id, role_id)
        VALUES (NEW.id, NEW.main_manager_id, v_manager);
    END IF;
    RETURN NULL;
END $$;


-- The main manager's direct membership can't be removed or demoted.
-- When the whole group is deleted, the group row is already gone, so this lets the cascade through.
-- Before a member, a subgroup link or a join code gets the main_manager role: only the group's
-- main manager holds it (given by groups.main_manager_id or a main-manager join code)
CREATE OR REPLACE FUNCTION iam.tg_main_manager_role_only() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_ok boolean := false;
BEGIN
    -- A field the table does not have may not even be named, so each table has its branch
    IF TG_TABLE_NAME = 'group_members' THEN
        v_ok := NEW.via_group_id IS NULL
                AND EXISTS (SELECT 1 FROM iam.groups g WHERE g.id = NEW.group_id AND g.main_manager_id = NEW.individual_id);
    END IF;
    IF NOT v_ok THEN
        RAISE EXCEPTION 'The main_manager role is the main manager''s only: change the group''s main manager, or give a main-manager join code'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- The main manager's permissions come with their role: never a personal grant for them in their group
-- (it would replace what the role gives, and lock them out of their own group). To change them, hand
-- the group over. Taking a grant away (DELETE) stays possible: it gives the role's back.
CREATE OR REPLACE FUNCTION iam.tg_no_grant_for_main_manager() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM iam.groups g WHERE g.id = NEW.group_id AND g.main_manager_id = NEW.individual_id) THEN
        RAISE EXCEPTION 'The main manager''s permissions come with their role: no personal permissions for them. Hand the group over instead.'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


CREATE OR REPLACE FUNCTION iam.tg_protect_main_manager() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM iam.groups g
               WHERE g.id = OLD.group_id
                 AND g.main_manager_id = OLD.individual_id) THEN
        IF TG_OP = 'DELETE' THEN
            RAISE EXCEPTION 'Individual % is the main manager of group %. Change the main manager first.',
                            OLD.individual_id, OLD.group_id
                USING ERRCODE = 'check_violation';
        ELSIF NEW.role_id <> iam.system_role('main_manager') THEN
            RAISE EXCEPTION 'The main manager of group % keeps the main_manager role', OLD.group_id
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END $$;


-- ---------------------------------------------------------------------
-- Hierarchy
-- ---------------------------------------------------------------------

-- Paths through the link parent -> child:
-- (every ancestor of parent, incl. itself) x (every descendant of child, incl. itself)
CREATE OR REPLACE FUNCTION iam.closure_paths_via(p_parent uuid, p_child uuid)
RETURNS TABLE (ancestor_id uuid, descendant_id uuid, n bigint)
LANGUAGE sql STABLE AS $$
    SELECT a.ancestor_id, d.descendant_id, a.path_count * d.path_count
    FROM iam.group_closure a
    JOIN iam.group_closure d ON d.ancestor_id = p_child
    WHERE a.descendant_id = p_parent
$$;


CREATE OR REPLACE FUNCTION iam.tg_group_closure_self() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO iam.group_closure (ancestor_id, descendant_id, path_count)
    VALUES (NEW.id, NEW.id, 1);
    RETURN NULL;
END $$;


CREATE OR REPLACE FUNCTION iam.tg_subgroup_added() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- One hierarchy write at a time, so two concurrent links can't form a cycle together.
    -- Effective under READ COMMITTED (default) or SERIALIZABLE, not REPEATABLE READ.
    PERFORM pg_advisory_xact_lock(hashtext('iam.group_hierarchy'));

    IF EXISTS (SELECT 1 FROM iam.group_closure
               WHERE ancestor_id = NEW.child_id
                 AND descendant_id = NEW.parent_id) THEN
        RAISE EXCEPTION 'Cycle: group % already contains group %', NEW.child_id, NEW.parent_id
            USING ERRCODE = 'check_violation';
    END IF;

    INSERT INTO iam.group_closure AS gc (ancestor_id, descendant_id, path_count)
    SELECT v.ancestor_id, v.descendant_id, v.n
    FROM iam.closure_paths_via(NEW.parent_id, NEW.child_id) v
    ON CONFLICT (ancestor_id, descendant_id)
    DO UPDATE SET path_count = gc.path_count + EXCLUDED.path_count;

    RETURN NULL;
END $$;


CREATE OR REPLACE FUNCTION iam.tg_subgroup_removed() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.group_hierarchy'));

    DELETE FROM iam.group_closure t                     -- pairs that lost their last path
    USING iam.closure_paths_via(OLD.parent_id, OLD.child_id) v
    WHERE t.ancestor_id = v.ancestor_id
      AND t.descendant_id = v.descendant_id
      AND t.path_count = v.n;

    UPDATE iam.group_closure t                          -- pairs still linked another way
    SET path_count = t.path_count - v.n
    FROM iam.closure_paths_via(OLD.parent_id, OLD.child_id) v
    WHERE t.ancestor_id = v.ancestor_id
      AND t.descendant_id = v.descendant_id;

    -- Join codes and key rows below the cut that give a custom role from above it: that role is no
    -- longer available there. The codes are revoked (redeeming one says it is not valid), the key rows
    -- go, as when their role is deleted (a group key left with no group is revoked: a30_key_without_groups).
    UPDATE iam.group_codes gc SET revoked_at = now()
    FROM iam.group_closure d, iam.roles r
    WHERE d.ancestor_id = OLD.child_id AND gc.group_id = d.descendant_id
      AND gc.revoked_at IS NULL
      AND r.id = gc.role_id AND r.group_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM iam.group_closure c
                      WHERE c.ancestor_id = r.group_id AND c.descendant_id = gc.group_id);

    DELETE FROM iam.api_key_groups kg
    USING iam.group_closure d, iam.roles r
    WHERE d.ancestor_id = OLD.child_id AND kg.group_id = d.descendant_id
      AND r.id = kg.role_id AND r.group_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM iam.group_closure c
                      WHERE c.ancestor_id = r.group_id AND c.descendant_id = kg.group_id);

    -- Custom roles from above the cut may no longer be available below it: members and links are
    -- not changed on their own, so the unlink is refused until they are reassigned
    IF EXISTS (
        SELECT 1
        FROM iam.group_closure d
        JOIN iam.group_members m ON m.group_id = d.descendant_id
        JOIN iam.roles r         ON r.id = m.role_id
        WHERE d.ancestor_id = OLD.child_id
          AND r.group_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM iam.group_closure c
                          WHERE c.ancestor_id = r.group_id
                            AND c.descendant_id = m.group_id)
        UNION ALL
        SELECT 1
        FROM iam.group_closure d
        JOIN iam.group_subgroups e ON e.parent_id = d.descendant_id
        JOIN iam.roles r           ON r.id = e.role_id
        WHERE d.ancestor_id = OLD.child_id
          AND r.group_id IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM iam.group_closure c
                          WHERE c.ancestor_id = r.group_id
                            AND c.descendant_id = e.parent_id)
    ) THEN
        RAISE EXCEPTION 'Unlinking group % from % would leave roles that are not available there. Reassign them first.',
                        OLD.child_id, OLD.parent_id
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NULL;
END $$;


-- TG_ARGV[0] = column holding the group where the role applies
CREATE OR REPLACE FUNCTION iam.tg_role_in_scope() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_group uuid;
BEGIN
    -- Hold the hierarchy steady until commit, so no unlink slips in after this check.
    -- Shared for members (they don't block each other), exclusive for links (they change the hierarchy).
    IF TG_TABLE_NAME = 'group_subgroups' THEN
        PERFORM pg_advisory_xact_lock(hashtext('iam.group_hierarchy'));
    ELSE
        PERFORM pg_advisory_xact_lock_shared(hashtext('iam.group_hierarchy'));
    END IF;

    v_group := (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;

    IF NOT EXISTS (
        SELECT 1 FROM iam.roles r
        WHERE r.id = NEW.role_id
          AND (r.group_id IS NULL
               OR EXISTS (SELECT 1 FROM iam.group_closure c
                          WHERE c.ancestor_id = r.group_id
                            AND c.descendant_id = v_group))
    ) THEN
        RAISE EXCEPTION 'Role % is not available in group %', NEW.role_id, v_group
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- ---------------------------------------------------------------------
-- Audit
-- ---------------------------------------------------------------------

-- Only the schema owner attaches this trigger. db-init removes the runtime
-- EXECUTE grant so callers cannot attach it to a table of their own.
-- First argument: group UUID column ('' for none). Then explicitly selected fields.
-- Prefix a field with @ to record only that it changed, never either value.
CREATE OR REPLACE FUNCTION iam.tg_audit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    previous jsonb := to_jsonb(OLD);
    current_row jsonb := to_jsonb(NEW);
    v_old jsonb := CASE WHEN TG_OP <> 'INSERT' THEN '{}'::jsonb END;
    v_new jsonb := CASE WHEN TG_OP <> 'DELETE' THEN '{}'::jsonb END;
    changed text[] := '{}';
    field text;
BEGIN
    FOREACH field IN ARRAY TG_ARGV[1:TG_NARGS-1] LOOP
        IF left(field, 1) = '@' THEN
            field := substr(field, 2);
            IF TG_OP = 'UPDATE' AND previous->field IS DISTINCT FROM current_row->field THEN
                changed := array_append(changed, field);
            END IF;
        ELSE
            IF previous IS NOT NULL THEN
                v_old := v_old || jsonb_build_object(field, previous->field);
            END IF;
            IF current_row IS NOT NULL THEN
                v_new := v_new || jsonb_build_object(field, current_row->field);
            END IF;
        END IF;
    END LOOP;
    IF TG_OP = 'UPDATE' AND v_old = v_new AND cardinality(changed) = 0 THEN
        RETURN NULL;
    END IF;

    INSERT INTO iam.audit_events (actor_id, key_id, action, group_id, details)
    VALUES (
        CASE WHEN iam.key_id() IS NULL THEN iam.actor_id()                     -- a person, or System
             ELSE NULLIF(current_setting('iam.actor_id', true), '')::uuid END,  -- a key: its person; none for a group key
        iam.key_id(),
        TG_TABLE_NAME || '.' || lower(TG_OP),
        (COALESCE(current_row, previous) ->> TG_ARGV[0])::uuid,
        jsonb_build_object('old', v_old, 'new', v_new, 'changed', changed)
    );
    RETURN NULL;
END $$;


-- ---------------------------------------------------------------------
-- Permission checks
-- ---------------------------------------------------------------------

-- What p_user may do in p_group. 0 if the person is not active.
-- plpgsql on purpose: it runs on every API call, and plpgsql keeps the plans of its queries for the
-- connection, while a SQL function with sub-selects is planned again on every call (until PostgreSQL
-- 18). Measured on 3,000 groups: 0.12 ms here, 0.47 ms as a SQL function.
CREATE OR REPLACE FUNCTION iam.effective_mask(p_user uuid, p_group uuid) RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN CASE
        WHEN NOT EXISTS (SELECT 1 FROM iam.individuals i
                         WHERE i.id = p_user AND i.status = 'active')
          OR EXISTS (SELECT 1 FROM iam.groups WHERE id = p_group AND archived_with_manager) THEN 0
        ELSE COALESCE(
            -- 1. personal grant in this group: final
            (SELECT gr.permissions
             FROM iam.permission_grants gr
             WHERE gr.individual_id = p_user AND gr.group_id = p_group),
            -- 2. roles held in this group (direct or via)
            COALESCE((SELECT bit_or(r.permissions)
                      FROM iam.group_members m
                      JOIN iam.roles r ON r.id = m.role_id
                      WHERE m.individual_id = p_user
                        AND m.group_id = p_group), 0)
            -- 3. plus what direct roles in groups above reach down
            | COALESCE((SELECT bit_or(r.subgroup_permissions)
                        FROM iam.group_closure c
                        JOIN iam.group_members m ON m.group_id = c.ancestor_id
                        JOIN iam.roles r         ON r.id = m.role_id
                        WHERE c.descendant_id = p_group
                          AND c.ancestor_id <> p_group
                          AND m.individual_id = p_user
                          AND m.via_group_id IS NULL), 0))
    END;
END $$;


-- ---------------------------------------------------------------------
-- API keys: their rows within what their person (or whoever gave them) holds
-- ---------------------------------------------------------------------

-- Before a new key: made by a person (or SQL), never by a key; a person's key for an active person.
CREATE OR REPLACE FUNCTION iam.tg_new_key() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF iam.key_id() IS NOT NULL THEN
        RAISE EXCEPTION 'An API key cannot create keys or give them groups: its person does'
            USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.individual_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM iam.individuals i
                                                     WHERE i.id = NEW.individual_id AND i.status = 'active' FOR SHARE) THEN
        RAISE EXCEPTION 'Only an active person gets API keys' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- At commit, after a group key is made: it has a group (iam.assign_api_key makes it with them).
CREATE OR REPLACE FUNCTION iam.tg_group_key_needs_groups() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM iam.api_key_groups g WHERE g.api_key_id = NEW.id) THEN
        RAISE EXCEPTION 'A group key is made with its groups (iam.assign_api_key): "%" has none', NEW.name
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
END $$;


-- After a person is suspended or deactivated, their keys are revoked. A revoked key
-- stays revoked: back to active, they create new ones. iam.caller then needs no check per call.
CREATE OR REPLACE FUNCTION iam.tg_revoke_keys_of_inactive() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE iam.api_keys k SET revoked_at = now()
    WHERE k.individual_id = NEW.id AND k.revoked_at IS NULL;
    RETURN NULL;
END $$;


-- Before a key gets a group: given by a person (or SQL), never by a key; the key is live, and the
-- row gives no more than the key's person holds in that group now (a group key: than the person
-- giving it). A group key given by System (no one logged in: SQL, the API's system key at start,
-- the nightly spread) may give every permission: System is the platform itself, above the team
-- (its own role, main_manager, no longer gives all_tables). A change only lowers it
-- (iam.reduce_keys, iam.tg_key_role_frozen).
CREATE OR REPLACE FUNCTION iam.tg_key_group_within() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_key     iam.api_keys;
    v_bits    bigint;
    v_old     bigint;
    v_holder  uuid;
    v_holds   bigint;
BEGIN
    SELECT COALESCE(NEW.permissions, r.permissions) INTO v_bits FROM iam.roles r WHERE r.id = NEW.role_id;
    IF TG_OP = 'UPDATE' THEN
        SELECT COALESCE(OLD.permissions, r.permissions) INTO v_old FROM iam.roles r WHERE r.id = OLD.role_id;
        IF (NEW.api_key_id, NEW.group_id) IS DISTINCT FROM (OLD.api_key_id, OLD.group_id) OR v_bits & ~v_old <> 0 THEN
            RAISE EXCEPTION 'A key''s rights in a group only go down, when its person''s do'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF iam.key_id() IS NOT NULL THEN
        RAISE EXCEPTION 'An API key cannot create keys or give them groups: its person does'
            USING ERRCODE = 'check_violation';
    END IF;
    SELECT * INTO v_key FROM iam.api_keys k WHERE k.id = NEW.api_key_id;
    IF v_key.revoked_at IS NOT NULL OR (v_key.expires_at IS NOT NULL AND v_key.expires_at <= now()) THEN
        RAISE EXCEPTION 'The key "%" is revoked or expired: create a new one', v_key.name USING ERRCODE = 'check_violation';
    END IF;
    v_holder := COALESCE(v_key.individual_id, iam.actor_id());
    v_holds := CASE WHEN v_holder = iam.system_id() THEN iam.all_permissions()
                    ELSE iam.effective_mask(v_holder, NEW.group_id) END;
    IF v_bits & ~v_holds <> 0 THEN
        RAISE EXCEPTION 'A key cannot do more than % in group %, who does not hold % there',
            (SELECT i.display_name FROM iam.individuals i WHERE i.id = v_holder),
            (SELECT g.name FROM iam.groups g WHERE g.id = NEW.group_id),
            array_to_string(iam.permission_keys(v_bits & ~v_holds), ', ')
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- After a key's row for a group goes: a group key without groups is revoked (a person's key stays,
-- and can get groups again).
CREATE OR REPLACE FUNCTION iam.tg_key_group_gone() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE iam.api_keys k SET revoked_at = now()
    WHERE k.id = OLD.api_key_id AND k.individual_id IS NULL AND k.revoked_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM iam.api_key_groups g WHERE g.api_key_id = OLD.api_key_id);
    RETURN NULL;
END $$;


-- The live keys of these people, after their permissions may have gone down: each row that now
-- gives more than its person holds in its group gets permissions = what they still hold there (its
-- role stays: permissions, when set, is what the row gives); a row left with nothing is removed.
-- Rows the change does not touch stay as they are. Group keys belong to no one: never lowered.
-- One statement for all the rows: the triggers call it once per statement, not once per row.
CREATE OR REPLACE FUNCTION iam.reduce_keys(p_individuals uuid[]) RETURNS void
LANGUAGE sql AS $$
    WITH k AS (
        SELECT g.api_key_id, g.group_id, COALESCE(g.permissions, r.permissions) AS bits,
               iam.effective_mask(a.individual_id, g.group_id) AS person
        FROM iam.api_keys a
        JOIN iam.api_key_groups g ON g.api_key_id = a.id
        JOIN iam.roles r          ON r.id = g.role_id
        WHERE a.individual_id = ANY (p_individuals) AND a.revoked_at IS NULL
    ),
    gone AS (                                                       -- nothing left
        DELETE FROM iam.api_key_groups g USING k
        WHERE g.api_key_id = k.api_key_id AND g.group_id = k.group_id AND k.bits & k.person = 0
    )
    UPDATE iam.api_key_groups g SET permissions = k.bits & k.person   -- lowered
    FROM k
    WHERE g.api_key_id = k.api_key_id AND g.group_id = k.group_id
      AND k.bits & ~k.person <> 0 AND k.bits & k.person <> 0;
$$;


-- After memberships change or go (also through a group below, or when a main manager is handed
-- over), and after grants are set, changed or wiped: the keys of those people, once per statement
-- (new_rows / old_rows: the statement's rows, as the trigger names them).
CREATE OR REPLACE FUNCTION iam.tg_reduce_keys() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM iam.reduce_keys(ARRAY(SELECT DISTINCT n.individual_id FROM new_rows n));
    ELSE
        PERFORM iam.reduce_keys(ARRAY(SELECT DISTINCT o.individual_id FROM old_rows o));
    END IF;
    RETURN NULL;
END $$;


-- After a role gives less: the keys of everyone who holds it.
CREATE OR REPLACE FUNCTION iam.tg_reduce_keys_role() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM iam.reduce_keys(ARRAY(SELECT DISTINCT m.individual_id FROM iam.group_members m WHERE m.role_id = NEW.id));
    RETURN NULL;
END $$;


-- After a link between groups goes: the main managers above (and any role that reaches down) no
-- longer reach the groups below it, without any membership of theirs changing. The people's keys
-- in every group of the unlinked subtree.
CREATE OR REPLACE FUNCTION iam.tg_reduce_keys_unlink() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    PERFORM iam.reduce_keys(ARRAY(SELECT DISTINCT a.individual_id
                                  FROM iam.api_key_groups g
                                  JOIN iam.api_keys a      ON a.id = g.api_key_id AND a.individual_id IS NOT NULL
                                  JOIN iam.group_closure c ON c.descendant_id = g.group_id
                                  WHERE c.ancestor_id = OLD.child_id));
    RETURN NULL;
END $$;


-- Before a role's permissions change: the keys' rows that use the role's permissions (permissions
-- NULL) keep the old ones, written out. A key never gets more than it was given, and loses only
-- what its person loses (iam.reduce_keys, after the change).
CREATE OR REPLACE FUNCTION iam.tg_key_role_frozen() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    UPDATE iam.api_key_groups g SET permissions = OLD.permissions
    WHERE g.role_id = OLD.id AND g.permissions IS NULL;
    RETURN NEW;
END $$;


-- =====================================================================
-- INHERITED MEMBERSHIPS
-- =====================================================================

-- What the inherited rows should be: for every group a person is in, directly or through
-- any chain of subgroups, one row in each parent of that group with the link's role.
CREATE OR REPLACE VIEW iam.v_expected_inherited_members AS
SELECT DISTINCT e.parent_id AS group_id, m.individual_id, e.child_id AS via_group_id, e.role_id
FROM iam.group_members m
JOIN iam.group_closure c   ON c.descendant_id = m.group_id
JOIN iam.group_subgroups e ON e.child_id = c.ancestor_id
WHERE m.via_group_id IS NULL;


-- Should always be empty. Use it as an assertion in tests and as a production check.
CREATE OR REPLACE VIEW iam.v_inherited_members_drift AS
SELECT 'missing' AS problem, x.group_id, x.individual_id, x.via_group_id
FROM iam.v_expected_inherited_members x
WHERE NOT EXISTS (SELECT 1 FROM iam.group_members m
                  WHERE m.group_id = x.group_id
                    AND m.individual_id = x.individual_id
                    AND m.via_group_id = x.via_group_id)
UNION ALL
SELECT 'not expected', m.group_id, m.individual_id, m.via_group_id
FROM iam.group_members m
WHERE m.via_group_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM iam.v_expected_inherited_members x
                  WHERE x.group_id = m.group_id
                    AND x.individual_id = m.individual_id
                    AND x.via_group_id = m.via_group_id);


-- Makes the inherited rows of these people match the hierarchy. Idempotent.
-- Called by triggers; call it by hand only to repair drift.
-- iam.syncing = 'on' only while it runs, which lets it past tg_inherited_rows_guard.
CREATE OR REPLACE FUNCTION iam.sync_inherited_members(p_individuals uuid[])
RETURNS void
LANGUAGE sql
SET iam.syncing = 'on'
AS $$
    -- Wait for any hierarchy change in progress and keep the hierarchy steady until commit
    SELECT pg_advisory_xact_lock_shared(hashtext('iam.group_hierarchy'));

    DELETE FROM iam.group_members m
    WHERE m.individual_id = ANY (p_individuals)
      AND m.via_group_id IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM iam.v_expected_inherited_members x
                      WHERE x.individual_id = ANY (p_individuals)
                        AND x.group_id = m.group_id
                        AND x.individual_id = m.individual_id
                        AND x.via_group_id = m.via_group_id);

    INSERT INTO iam.group_members (group_id, individual_id, via_group_id, role_id)
    SELECT x.group_id, x.individual_id, x.via_group_id, x.role_id
    FROM iam.v_expected_inherited_members x
    WHERE x.individual_id = ANY (p_individuals)
    ON CONFLICT ON CONSTRAINT uq_group_member DO NOTHING;
$$;


-- Same, for everyone in p_group or any group below it
CREATE OR REPLACE FUNCTION iam.sync_inherited_members_below(p_group uuid)
RETURNS void
LANGUAGE sql AS $$
    SELECT iam.sync_inherited_members(ARRAY(
        SELECT DISTINCT m.individual_id
        FROM iam.group_closure c
        JOIN iam.group_members m ON m.group_id = c.descendant_id
        WHERE c.ancestor_id = p_group
          AND m.via_group_id IS NULL));
$$;


-- Inherited rows may only be written by the sync and by foreign-key cascades
-- (those run inside another trigger, so the depth here is 2 or more)
CREATE OR REPLACE FUNCTION iam.tg_inherited_rows_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('iam.syncing', true) IS DISTINCT FROM 'on'
       AND pg_trigger_depth() < 2 THEN
        RAISE EXCEPTION 'Inherited memberships are maintained by the database. Change direct memberships or subgroup links instead.'
            USING ERRCODE = 'check_violation';
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END $$;


-- A direct membership was added or removed: recompute that person's inherited rows
CREATE OR REPLACE FUNCTION iam.tg_sync_person() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        PERFORM iam.sync_inherited_members(ARRAY[OLD.individual_id]);
    ELSE
        PERFORM iam.sync_inherited_members(ARRAY[NEW.individual_id]);
    END IF;
    RETURN NULL;
END $$;


-- A link was added or removed: recompute everyone below the child
CREATE OR REPLACE FUNCTION iam.tg_sync_subtree() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        PERFORM iam.sync_inherited_members_below(OLD.child_id);
    ELSE
        PERFORM iam.sync_inherited_members_below(NEW.child_id);
    END IF;
    RETURN NULL;
END $$;

-- ---------------------------------------------------------------------
-- Groups
-- ---------------------------------------------------------------------

-- Links every new group under the app group as guest: its members belong to the app group but get
-- no permission there (with member they could read it and see every user of the app). The team
-- gets its permissions in the app group from direct roles. Once the group gets another parent, this
-- link goes (iam.tg_app_link). Must run after a20_closure_self (closure self row) and
-- a25_main_manager (main manager membership).
CREATE OR REPLACE FUNCTION iam.tg_link_to_app_group() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_role uuid := iam.system_role('guest');
BEGIN
    -- The app group is inserted by the seed at the bottom and cannot link to itself
    IF NEW.id = iam.system_group_id() THEN
        RETURN NULL;
    END IF;

    -- The seed creates the system roles first, so this only fails if they were deleted
    IF v_role IS NULL THEN
        RAISE EXCEPTION 'System role "guest" is missing, cannot link group %', NEW.id
            USING ERRCODE = 'check_violation';
    END IF;

    -- Closure, inherited memberships and role scope are handled by the existing triggers
    INSERT INTO iam.group_subgroups (parent_id, child_id, role_id)
    VALUES (iam.system_group_id(), NEW.id, v_role);

    RETURN NULL;
END $$;

-- Before a new direct membership, a group's main manager or a grant: the person (in the column
-- TG_ARGV[0]) is active. Inactive people keep what they have, but get nothing new.
CREATE OR REPLACE FUNCTION iam.tg_active_person() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_person uuid := (to_jsonb(NEW) ->> TG_ARGV[0])::uuid;
BEGIN
    PERFORM pg_advisory_xact_lock_shared(hashtext('iam.group_hierarchy'));
    IF NOT EXISTS (SELECT 1 FROM iam.individuals i WHERE i.id = v_person AND i.status = 'active') THEN
        RAISE EXCEPTION '% is not active: only active people join groups, manage them or get permissions',
            COALESCE((SELECT i.display_name FROM iam.individuals i WHERE i.id = v_person), 'This person')
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- Account lifecycle. See 01_example_account_lifecycle.sql.
-- Both direct and inherited memberships count. A manager with several groups
-- only needs to hand over the ones where somebody else is still active.
CREATE OR REPLACE FUNCTION iam.handover_required(p_person uuid)
RETURNS TABLE (group_id uuid, name varchar)
LANGUAGE sql STABLE AS $$
    SELECT g.id, g.name FROM iam.groups g
    WHERE g.main_manager_id = p_person AND EXISTS (
        SELECT 1 FROM iam.group_members m JOIN iam.individuals i ON i.id = m.individual_id
        WHERE m.group_id = g.id AND m.individual_id <> p_person AND i.status = 'active'
    )
    ORDER BY g.name, g.id
$$;

-- Serialize login attachment with erasure, including direct identity inserts.
CREATE OR REPLACE FUNCTION iam.tg_login_target() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.provision_login'));
    IF NOT EXISTS (SELECT FROM iam.individuals
                   WHERE id = NEW.individual_id AND status <> 'deleted' FOR SHARE)
       OR EXISTS (SELECT FROM iam.retired_logins
                  WHERE subject_digest = sha256(convert_to(NEW.subject, 'UTF8'))) THEN
        RAISE EXCEPTION 'This login cannot be attached' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

-- The ordinary runtime cannot mint a receipt. A transaction that fails anywhere
-- during erasure rolls back the receipt and every credential change together.
CREATE OR REPLACE FUNCTION iam.tg_terminal_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF OLD.status <> 'deactivated' OR NEW.id <> OLD.id
       OR NOT EXISTS (SELECT FROM iam.erasures
                      WHERE individual_id = OLD.id AND requested_at = OLD.deletion_requested_at) THEN
        RAISE EXCEPTION 'Only the erasure transaction may finalize a pending account'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

-- Only actual status transitions need to serialize with membership changes.
CREATE OR REPLACE FUNCTION iam.tg_account_state() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_groups text;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.group_hierarchy'));
    IF NEW.status = 'active' THEN
        -- Recovery always cancels deletion, even on a status-only UPDATE.
        NEW.deletion_requested_at := NULL;
    ELSIF OLD.status <> 'active' THEN
        RAISE EXCEPTION 'Restore the account before changing its inactive state' USING ERRCODE = 'check_violation';
    ELSE
        SELECT string_agg(h.name, ', ' ORDER BY h.name) INTO v_groups FROM iam.handover_required(OLD.id) h;
        IF v_groups IS NOT NULL THEN
            RAISE EXCEPTION 'Hand over these groups first: %', v_groups USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- Trust the database clock on first request. A retry preserves the original time.
CREATE OR REPLACE FUNCTION iam.tg_deletion_request() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.deletion_requested_at := COALESCE(OLD.deletion_requested_at, clock_timestamp());
    RETURN NEW;
END $$;

-- Existing manual archives and suspensions must not be undone on recovery.
CREATE OR REPLACE FUNCTION iam.tg_archive_managed_groups() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'active' THEN
        UPDATE iam.groups SET status = 'active', archived_with_manager = false
        WHERE main_manager_id = NEW.id AND archived_with_manager;
    ELSE
        UPDATE iam.groups SET status = 'archived', archived_with_manager = true
        WHERE main_manager_id = NEW.id AND status = 'active';
    END IF;
    RETURN NULL;
END $$;

-- A handover or independent status change ends automatic restoration.
CREATE OR REPLACE FUNCTION iam.tg_managed_archive() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' OR NEW.main_manager_id <> OLD.main_manager_id OR NEW.status <> 'archived' THEN
        NEW.archived_with_manager := false;
    END IF;
    IF NEW.status = 'active' AND NOT EXISTS (
        SELECT 1 FROM iam.individuals WHERE id = NEW.main_manager_id AND status = 'active'
    ) THEN
        RAISE EXCEPTION 'An active group needs an active manager' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.archived_with_manager AND EXISTS (
        SELECT 1 FROM iam.individuals WHERE id = NEW.main_manager_id AND status = 'active'
    ) THEN
        RAISE EXCEPTION 'Cannot archive automatically with an active manager' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION iam.tg_check_joinable() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM iam.groups WHERE id = NEW.group_id AND archived_with_manager) THEN
        RAISE EXCEPTION 'This group is archived with its manager' USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;


-- The app group's direct link is for groups with no other parent. After a link to another parent:
-- the group's app link goes (the app group still reaches it through that parent). After a group's
-- last parent goes: it is linked under the app group again, as guest. An app link for a group that
-- has another parent is refused, and so is taking the app link from a group with no other parent.
-- So every group is below the app group, its members are guests there once per top group, and a
-- statistic of the app group over the groups directly below counts each group once.
CREATE OR REPLACE FUNCTION iam.tg_app_link() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_app uuid := iam.system_group_id();
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.parent_id <> v_app THEN
            DELETE FROM iam.group_subgroups s WHERE s.parent_id = v_app AND s.child_id = NEW.child_id;
        ELSIF EXISTS (SELECT 1 FROM iam.group_subgroups s WHERE s.child_id = NEW.child_id AND s.parent_id <> v_app) THEN
            RAISE EXCEPTION 'Group % has another parent: it belongs to the platform through it',
                (SELECT g.name FROM iam.groups g WHERE g.id = NEW.child_id) USING ERRCODE = 'check_violation';
        END IF;
    ELSIF EXISTS (SELECT 1 FROM iam.groups g WHERE g.id = OLD.child_id)       -- not a group being deleted
          AND NOT EXISTS (SELECT 1 FROM iam.group_subgroups s WHERE s.child_id = OLD.child_id) THEN
        IF OLD.parent_id = v_app THEN
            RAISE EXCEPTION 'Group % has no other parent: it stays directly under the platform',
                (SELECT g.name FROM iam.groups g WHERE g.id = OLD.child_id) USING ERRCODE = 'check_violation';
        END IF;
        INSERT INTO iam.group_subgroups (parent_id, child_id, role_id)
        VALUES (v_app, OLD.child_id, iam.system_role('guest'));
    END IF;
    RETURN NULL;
END $$;

-- =====================================================================
-- TRIGGERS
-- =====================================================================

-- Only active people may join, manage groups or receive grants.
CREATE OR REPLACE TRIGGER a12_active_person
    BEFORE INSERT ON iam.group_members
    FOR EACH ROW
    WHEN (NEW.via_group_id IS NULL)                       -- through a group below: already a member there
    EXECUTE FUNCTION iam.tg_active_person('individual_id');

CREATE OR REPLACE TRIGGER a12_active_person
    BEFORE INSERT OR UPDATE OF main_manager_id ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_active_person('main_manager_id');

CREATE OR REPLACE TRIGGER a12_active_person
    BEFORE INSERT OR UPDATE OF individual_id, permissions ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_active_person('individual_id');

CREATE TRIGGER a12_individual_time_zone
    BEFORE INSERT OR UPDATE OF time_zone ON iam.individuals
    FOR EACH ROW EXECUTE FUNCTION iam.tg_individual_time_zone();

CREATE TRIGGER a12_initial_status
    BEFORE INSERT ON iam.individuals
    FOR EACH ROW WHEN (NEW.status IN ('deactivated', 'deleted'))
    EXECUTE FUNCTION iam.tg_reject_change('A new account must be active or suspended');

CREATE OR REPLACE TRIGGER a11_login_target
    BEFORE INSERT OR UPDATE OF subject, individual_id ON iam.auth_identities
    FOR EACH ROW EXECUTE FUNCTION iam.tg_login_target();

CREATE OR REPLACE TRIGGER a11_deleted_person
    BEFORE UPDATE ON iam.individuals
    FOR EACH ROW WHEN (OLD.status = 'deleted' OR NEW.status = 'deleted')
    EXECUTE FUNCTION iam.tg_terminal_status();

CREATE OR REPLACE TRIGGER a12_account_state
    BEFORE UPDATE OF status ON iam.individuals
    FOR EACH ROW WHEN (NEW.status IS DISTINCT FROM OLD.status AND NEW.status <> 'deleted')
    EXECUTE FUNCTION iam.tg_account_state();

CREATE TRIGGER a13_deletion_request
    BEFORE UPDATE OF deletion_requested_at ON iam.individuals
    FOR EACH ROW WHEN (NEW.deletion_requested_at IS NOT NULL
                       AND NEW.deletion_requested_at IS DISTINCT FROM OLD.deletion_requested_at)
    EXECUTE FUNCTION iam.tg_deletion_request();

CREATE TRIGGER a13_no_hard_delete
    BEFORE DELETE ON iam.individuals
    FOR EACH ROW EXECUTE FUNCTION iam.tg_reject_change('Use the account lifecycle instead of deleting a person.');

CREATE TRIGGER a96_archive_managed_groups
    AFTER UPDATE OF status ON iam.individuals
    FOR EACH ROW WHEN (OLD.status <> NEW.status)
    EXECUTE FUNCTION iam.tg_archive_managed_groups();

CREATE TRIGGER a13_managed_archive
    BEFORE INSERT OR UPDATE OF status, main_manager_id, archived_with_manager ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_managed_archive();

CREATE TRIGGER a13_check_joinable
    BEFORE INSERT ON iam.group_members
    FOR EACH ROW EXECUTE FUNCTION iam.tg_check_joinable();

-- Timestamps
CREATE OR REPLACE TRIGGER a10_status_ts
    BEFORE UPDATE ON iam.individuals
    FOR EACH ROW EXECUTE FUNCTION iam.tg_status_ts();

CREATE OR REPLACE TRIGGER a10_status_ts
    BEFORE UPDATE ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_status_ts();

CREATE OR REPLACE TRIGGER a10_updated_at
    BEFORE UPDATE ON iam.roles
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

CREATE OR REPLACE TRIGGER a10_updated_at
    BEFORE UPDATE ON iam.auth_identities
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

CREATE OR REPLACE TRIGGER a10_updated_at
    BEFORE UPDATE ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

-- Permission masks
CREATE OR REPLACE TRIGGER a15_valid_mask
    BEFORE INSERT OR UPDATE OF permissions, subgroup_permissions ON iam.roles
    FOR EACH ROW EXECUTE FUNCTION iam.tg_valid_mask();

CREATE OR REPLACE TRIGGER a15_valid_mask
    BEFORE INSERT OR UPDATE OF permissions ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_valid_mask();

-- Grants only for members
CREATE OR REPLACE TRIGGER a10_no_move
    BEFORE UPDATE OF individual_id, group_id ON iam.permission_grants
    FOR EACH ROW
    WHEN (OLD.individual_id <> NEW.individual_id OR OLD.group_id <> NEW.group_id)
    EXECUTE FUNCTION iam.tg_reject_change('Delete and re-insert a grant instead of moving it');

CREATE OR REPLACE TRIGGER a20_requires_member
    BEFORE INSERT OR UPDATE OF individual_id, group_id ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_grant_requires_member();

CREATE OR REPLACE TRIGGER a21_no_grant_for_main_manager
    BEFORE INSERT OR UPDATE ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_no_grant_for_main_manager();

-- Groups: closure self row, then main manager membership, auto app group assign
CREATE OR REPLACE TRIGGER a20_closure_self
    AFTER INSERT ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_group_closure_self();

CREATE OR REPLACE TRIGGER a25_main_manager
    AFTER INSERT ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_main_manager_member();

CREATE OR REPLACE TRIGGER a25_main_manager_change
    AFTER UPDATE OF main_manager_id ON iam.groups
    FOR EACH ROW
    WHEN (OLD.main_manager_id IS DISTINCT FROM NEW.main_manager_id)
    EXECUTE FUNCTION iam.tg_main_manager_member();

CREATE OR REPLACE TRIGGER a30_link_to_app_group
    AFTER INSERT ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_link_to_app_group();

-- Subgroup links
CREATE OR REPLACE TRIGGER a10_no_move
    BEFORE UPDATE OF parent_id, child_id ON iam.group_subgroups
    FOR EACH ROW
    WHEN (OLD.parent_id <> NEW.parent_id OR OLD.child_id <> NEW.child_id)
    EXECUTE FUNCTION iam.tg_reject_change('Delete and re-insert a subgroup link instead of changing parent or child');

CREATE OR REPLACE TRIGGER a15_main_manager_role_only
    BEFORE INSERT OR UPDATE OF role_id ON iam.group_subgroups
    FOR EACH ROW
    WHEN (NEW.role_id = iam.system_role('main_manager'))
    EXECUTE FUNCTION iam.tg_main_manager_role_only();

CREATE OR REPLACE TRIGGER a20_role_scope
    BEFORE INSERT OR UPDATE OF role_id ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_role_in_scope('parent_id');

CREATE OR REPLACE TRIGGER a30_closure_add
    AFTER INSERT ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_subgroup_added();

CREATE OR REPLACE TRIGGER a30_closure_remove
    AFTER DELETE ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_subgroup_removed();

CREATE OR REPLACE TRIGGER a50_sync_inherited
    AFTER INSERT OR DELETE ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_sync_subtree();

-- The app group's direct link only for groups with no other parent (after the closure and the
-- memberships of the link itself)
CREATE OR REPLACE TRIGGER a60_app_link
    AFTER INSERT OR DELETE ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_app_link();

-- Memberships
CREATE OR REPLACE TRIGGER a05_guard_inherited_insert
    BEFORE INSERT ON iam.group_members
    FOR EACH ROW
    WHEN (NEW.via_group_id IS NOT NULL)
    EXECUTE FUNCTION iam.tg_inherited_rows_guard();

CREATE OR REPLACE TRIGGER a05_guard_inherited_delete
    BEFORE DELETE ON iam.group_members
    FOR EACH ROW
    WHEN (OLD.via_group_id IS NOT NULL)
    EXECUTE FUNCTION iam.tg_inherited_rows_guard();

CREATE OR REPLACE TRIGGER a10_no_move
    BEFORE UPDATE OF group_id, individual_id, via_group_id ON iam.group_members
    FOR EACH ROW
    WHEN (OLD.group_id <> NEW.group_id
          OR OLD.individual_id <> NEW.individual_id
          OR OLD.via_group_id IS DISTINCT FROM NEW.via_group_id)
    EXECUTE FUNCTION iam.tg_reject_change('Delete and re-insert a membership instead of moving it; only role_id can change');

CREATE OR REPLACE TRIGGER a15_main_manager_role_only
    BEFORE INSERT OR UPDATE OF role_id ON iam.group_members
    FOR EACH ROW
    WHEN (NEW.role_id = iam.system_role('main_manager'))
    EXECUTE FUNCTION iam.tg_main_manager_role_only();

CREATE OR REPLACE TRIGGER a10_protect_main_manager
    BEFORE DELETE OR UPDATE OF role_id ON iam.group_members
    FOR EACH ROW
    WHEN (OLD.via_group_id IS NULL)
    EXECUTE FUNCTION iam.tg_protect_main_manager();

CREATE OR REPLACE TRIGGER a20_role_scope
    BEFORE INSERT OR UPDATE OF role_id, group_id ON iam.group_members
    FOR EACH ROW EXECUTE FUNCTION iam.tg_role_in_scope('group_id');

CREATE OR REPLACE TRIGGER a40_reset_grant
    AFTER INSERT OR DELETE ON iam.group_members
    FOR EACH ROW EXECUTE FUNCTION iam.tg_reset_grant();

CREATE OR REPLACE TRIGGER a40_reset_grant_role
    AFTER UPDATE OF role_id ON iam.group_members
    FOR EACH ROW
    WHEN (OLD.role_id IS DISTINCT FROM NEW.role_id)
    EXECUTE FUNCTION iam.tg_reset_grant();

CREATE OR REPLACE TRIGGER a50_sync_on_insert
    AFTER INSERT ON iam.group_members
    FOR EACH ROW
    WHEN (NEW.via_group_id IS NULL)
    EXECUTE FUNCTION iam.tg_sync_person();

CREATE OR REPLACE TRIGGER a50_sync_on_delete
    AFTER DELETE ON iam.group_members
    FOR EACH ROW
    WHEN (OLD.via_group_id IS NULL)
    EXECUTE FUNCTION iam.tg_sync_person();

-- The permission catalogue: a permission's key and bit never change and it is never deleted (the
-- masks of every role, grant and key, and the functions such as iam.manager_permissions, name them).
-- New permissions are added (INSERT); a description may change.
CREATE OR REPLACE TRIGGER a10_permission_fixed
    BEFORE UPDATE OF key, bit_index ON iam.permissions
    FOR EACH ROW
    WHEN (OLD.key IS DISTINCT FROM NEW.key OR OLD.bit_index IS DISTINCT FROM NEW.bit_index)
    EXECUTE FUNCTION iam.tg_reject_change('A permission''s key and bit never change: add a new permission instead.');

CREATE OR REPLACE TRIGGER a10_permission_kept
    BEFORE DELETE ON iam.permissions
    FOR EACH ROW
    EXECUTE FUNCTION iam.tg_reject_change('A permission is never deleted: roles, grants and keys may hold its bit.');

-- Roles
CREATE OR REPLACE TRIGGER a10_no_rescope
    BEFORE UPDATE OF group_id ON iam.roles
    FOR EACH ROW
    WHEN (OLD.group_id IS DISTINCT FROM NEW.group_id)
    EXECUTE FUNCTION iam.tg_reject_change('A role cannot move to another group. Create a new role instead.');

-- Audit significant operations only. See 01_example_audit.sql.
CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OF status, email, email_verified, deletion_requested_at ON iam.individuals
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('', 'id', 'status', 'email_verified', 'deletion_requested_at', '@email');

CREATE TRIGGER a90_audit
    AFTER INSERT OR DELETE ON iam.auth_identities
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('', 'individual_id');

CREATE TRIGGER a90_audit
    AFTER INSERT OR DELETE OR UPDATE OF main_manager_id, status ON iam.groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('id', 'id', 'main_manager_id', 'status');

CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OR DELETE ON iam.group_members
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'individual_id', 'role_id', 'via_group_id');

CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OR DELETE ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('parent_id', 'child_id', 'role_id');

CREATE TRIGGER a90_audit
    AFTER INSERT OR DELETE OR UPDATE OF permissions, subgroup_permissions ON iam.roles
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'permissions', 'subgroup_permissions');

CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OR DELETE ON iam.permission_grants
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'individual_id', 'permissions');

CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OR DELETE ON iam.group_codes
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'purpose', 'role_id', 'uses', 'max_uses', 'expires_at', 'revoked_at');

CREATE TRIGGER a90_audit
    AFTER INSERT OR DELETE OR UPDATE OF revoked_at ON iam.api_keys
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('', 'id', 'individual_id', 'expires_at', 'revoked_at');

CREATE TRIGGER a90_audit
    AFTER INSERT OR UPDATE OR DELETE ON iam.api_key_groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'api_key_id', 'role_id', 'permissions');

-- Join codes: a member code's role must be usable in its group, and is never main_manager
CREATE OR REPLACE TRIGGER a15_main_manager_role_only
    BEFORE INSERT OR UPDATE OF role_id ON iam.group_codes
    FOR EACH ROW
    WHEN (NEW.role_id = iam.system_role('main_manager'))
    EXECUTE FUNCTION iam.tg_main_manager_role_only();

CREATE OR REPLACE TRIGGER a20_role_scope
    BEFORE INSERT OR UPDATE OF role_id, group_id ON iam.group_codes
    FOR EACH ROW
    WHEN (NEW.role_id IS NOT NULL)
    EXECUTE FUNCTION iam.tg_role_in_scope('group_id');

-- API keys: made by a person (or SQL), never by a key, a person's for an active person; a group key
-- with its groups (checked at commit); nothing but revoked_at and last_used_at changes, and a
-- revoked key stays revoked
CREATE OR REPLACE TRIGGER a05_new_key
    BEFORE INSERT ON iam.api_keys
    FOR EACH ROW EXECUTE FUNCTION iam.tg_new_key();

DROP TRIGGER IF EXISTS a40_group_key_needs_groups ON iam.api_keys;     -- a constraint trigger has no OR REPLACE
CREATE CONSTRAINT TRIGGER a40_group_key_needs_groups
    AFTER INSERT ON iam.api_keys
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW
    WHEN (NEW.individual_id IS NULL)
    EXECUTE FUNCTION iam.tg_group_key_needs_groups();

CREATE OR REPLACE TRIGGER a10_fixed
    BEFORE UPDATE ON iam.api_keys
    FOR EACH ROW
    WHEN ((OLD.name, OLD.individual_id, OLD.key_hash, OLD.prefix, OLD.expires_at, OLD.created_at)
          IS DISTINCT FROM (NEW.name, NEW.individual_id, NEW.key_hash, NEW.prefix, NEW.expires_at, NEW.created_at))
    EXECUTE FUNCTION iam.tg_reject_change('A key never changes once created: create a new key and revoke this one.');

CREATE OR REPLACE TRIGGER a10_stays_revoked
    BEFORE UPDATE OF revoked_at ON iam.api_keys
    FOR EACH ROW
    WHEN (OLD.revoked_at IS NOT NULL AND NEW.revoked_at IS DISTINCT FROM OLD.revoked_at)
    EXECUTE FUNCTION iam.tg_reject_change('A revoked key stays revoked: create a new one.');

-- A key's groups: a role usable in the group (the main manager's too: the row never gives more than
-- the holder holds), known bits, given by a person within what the holder holds
CREATE OR REPLACE TRIGGER a15_valid_mask
    BEFORE INSERT OR UPDATE OF permissions ON iam.api_key_groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_valid_mask();

CREATE OR REPLACE TRIGGER a20_role_scope
    BEFORE INSERT OR UPDATE OF role_id ON iam.api_key_groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_role_in_scope('group_id');

CREATE OR REPLACE TRIGGER a25_within_person
    BEFORE INSERT OR UPDATE ON iam.api_key_groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_key_group_within();

CREATE OR REPLACE TRIGGER a30_key_without_groups
    AFTER DELETE ON iam.api_key_groups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_key_group_gone();

-- When a person's permissions may go down, their keys follow (iam.reduce_keys; a group key's rows
-- never change): a membership changed or gone (also through a group below, or a main manager
-- handed over), a grant written, a role that gives less, a link between groups gone. Last of each table's triggers, so the
-- memberships through groups below, the grants and the closure are settled first. A role whose
-- permissions change leaves the keys using it with the old ones (a30_key_role_frozen).
-- Once per statement, with the statement's rows (a trigger with a transition table has one event).
CREATE OR REPLACE TRIGGER a95_reduce_keys_update
    AFTER UPDATE ON iam.group_members REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION iam.tg_reduce_keys();

CREATE OR REPLACE TRIGGER a95_reduce_keys_delete
    AFTER DELETE ON iam.group_members REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION iam.tg_reduce_keys();

CREATE OR REPLACE TRIGGER a95_reduce_keys_insert
    AFTER INSERT ON iam.permission_grants REFERENCING NEW TABLE AS new_rows
    FOR EACH STATEMENT EXECUTE FUNCTION iam.tg_reduce_keys();

CREATE OR REPLACE TRIGGER a95_reduce_keys_update
    AFTER UPDATE ON iam.permission_grants REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION iam.tg_reduce_keys();

CREATE OR REPLACE TRIGGER a95_reduce_keys_delete
    AFTER DELETE ON iam.permission_grants REFERENCING OLD TABLE AS old_rows
    FOR EACH STATEMENT EXECUTE FUNCTION iam.tg_reduce_keys();

CREATE OR REPLACE TRIGGER a30_key_role_frozen
    BEFORE UPDATE OF permissions ON iam.roles
    FOR EACH ROW
    WHEN (OLD.permissions <> NEW.permissions)
    EXECUTE FUNCTION iam.tg_key_role_frozen();

CREATE OR REPLACE TRIGGER a95_reduce_keys
    AFTER DELETE ON iam.group_subgroups
    FOR EACH ROW EXECUTE FUNCTION iam.tg_reduce_keys_unlink();

CREATE OR REPLACE TRIGGER a95_reduce_keys
    AFTER UPDATE OF permissions, subgroup_permissions ON iam.roles
    FOR EACH ROW
    WHEN (OLD.permissions & ~NEW.permissions <> 0 OR OLD.subgroup_permissions & ~NEW.subgroup_permissions <> 0)
    EXECUTE FUNCTION iam.tg_reduce_keys_role();

-- A person no longer active: their personal API keys are permanently revoked.
CREATE OR REPLACE TRIGGER a95_revoke_keys
    AFTER UPDATE OF status ON iam.individuals
    FOR EACH ROW
    WHEN (NEW.status <> 'active' AND OLD.status = 'active')
    EXECUTE FUNCTION iam.tg_revoke_keys_of_inactive();

-- =====================================================================
-- System Function Admin Triggers
-- =====================================================================

CREATE OR REPLACE FUNCTION iam.tg_protect_system() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- Maintenance escape hatch: SET LOCAL iam.allow_system_change = 'on';
    IF current_setting('iam.allow_system_change', true) = 'on' THEN
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;

    IF TG_TABLE_NAME = 'individuals' AND OLD.id = iam.system_id() THEN
        RAISE EXCEPTION 'The System individual is protected and cannot be changed or deleted';
    END IF;

    IF TG_TABLE_NAME = 'groups' AND OLD.id = iam.system_group_id() THEN
        RAISE EXCEPTION 'The Platform group is protected and cannot be changed or deleted';
    END IF;

    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;

CREATE OR REPLACE TRIGGER a04_individuals_protect_system
BEFORE UPDATE OR DELETE ON iam.individuals
FOR EACH ROW EXECUTE FUNCTION iam.tg_protect_system();

CREATE OR REPLACE TRIGGER a04_groups_protect_system
BEFORE UPDATE OR DELETE ON iam.groups
FOR EACH ROW EXECUTE FUNCTION iam.tg_protect_system();

-- =====================================================================
-- SEED: permissions and system roles
-- =====================================================================

INSERT INTO iam.individuals (
    id,
    display_name, 
    email, 
    email_verified
)
VALUES (
    iam.system_id(),
    'System', 
    'system@takekontrol.de', 
    true
);

INSERT INTO iam.permissions (bit_index, key, description) VALUES
-- content
(0, 'read',             'View the group and its content'),
(1, 'write',            'Create and edit content in the group'),
(2, 'delete',           'Delete content in the group'),
-- visibility
(3, 'view_members',     'See members, subgroups and roles of the group'),
(4, 'view_audit',       'Read the audit log of the group'),
-- administration
(5, 'manage_members',   'Add and remove individuals, change their role'),
(6, 'manage_subgroups', 'Link and unlink subgroups, change their role'),
(7, 'manage_roles',     'Create, edit and delete custom roles of the group'),
(8, 'manage_grants',    'Give and remove personal permission grants'),
(9, 'manage_group',     'Edit name, description and status of the group'),
(10, 'manage_keys',      'See the API keys that work in the group, give it group keys, take keys out and revoke group keys'),
-- the team
(11, 'all_tables',      'Read and change every table with the generic tools: the platform team, in the Platform group'),
-- the main manager's
(12, 'manage_managers', 'Appoint, demote and remove managers (members holding manage_members)'),
-- results
(13, 'view_statistics', 'See the group''s statistics: results aggregated over its members, never one person''s'),
(14, 'correct_documents', 'Correct wording on an issued order or invoice');

INSERT INTO iam.roles (key, name, description, permissions, subgroup_permissions) VALUES
('guest',   'Guest',   'Belongs to the group, no permissions of its own',
            0, 0),
('member',  'Member',  'Can read and see who is in the group',
            iam.permission_mask('read', 'view_members'), 0),                       -- 9
('editor',  'Editor',  'Can read, write and delete content',
            iam.permission_mask('read', 'write', 'delete', 'view_members'), 0),    -- 15
('manager', 'Manager', 'Can do everything in this group but appoint, demote or remove managers; reads the groups below',
            iam.manager_permissions(), iam.permission_mask('read')),
('main_manager', 'Main manager', 'The group''s main manager: everything here and in every group below, managers included',
            iam.main_manager_permissions(), iam.main_manager_permissions()),
('team_manager', 'Team manager', 'Manages the platform team, in the Platform group: every permission there, and a main manager''s in every customer group',
            iam.all_permissions(), iam.main_manager_permissions()),   -- all_tables in the Platform group only
('team',    'Team',    'The platform team, in the Platform group: content, members, the audit log, the customers'' groups and every table with the generic tools',
            iam.permission_mask('read', 'write', 'delete', 'view_members', 'view_audit', 'manage_subgroups', 'all_tables'),
            iam.permission_mask('read', 'view_members', 'view_statistics')),   -- in every customer group below the app group
('team_support', 'Team support', 'The platform team''s support: the team''s work in the Platform group, and the people of every customer group (members, managers, member join codes)',
            iam.permission_mask('read', 'write', 'delete', 'view_members', 'view_audit', 'manage_subgroups', 'all_tables'),
            iam.permission_mask('read', 'view_members', 'manage_members', 'manage_managers', 'view_statistics'));

INSERT INTO iam.groups (
    id,
    name, 
    description, 
    main_manager_id
)
VALUES (
    iam.system_group_id(),
    'Platform',
    'The platform: the platform team works here, and every group is below it',
    iam.system_id()
);


-- =====================================================================
-- CALLED BY THE BACKEND
-- Functions the database itself never calls: the API calls them (and the examples).
-- Also called by the backend, defined above because the database uses them too:
-- iam.effective_mask, iam.system_id, iam.system_group_id, iam.actor_id, iam.system_role.
-- =====================================================================

-- One row per group where the person has anything, with where it comes from.
CREATE OR REPLACE FUNCTION iam.effective_permissions(p_user uuid)
RETURNS TABLE (group_id uuid, permissions bigint, source text)
LANGUAGE sql STABLE AS $$
    WITH by_roles AS (            -- roles held in the group itself (direct or via)
        SELECT m.group_id,
               bit_or(r.permissions) AS permissions,
               string_agg(r.name || COALESCE(' via ' || v.name, ''), ', '
                          ORDER BY m.via_group_id IS NOT NULL, r.name) AS source
        FROM iam.group_members m
        JOIN iam.roles r       ON r.id = m.role_id
        LEFT JOIN iam.groups v ON v.id = m.via_group_id
        WHERE m.individual_id = p_user
        GROUP BY m.group_id
    ),
    by_above AS (                 -- direct roles in groups above that reach down
        SELECT c.descendant_id AS group_id,
               bit_or(r.subgroup_permissions) AS permissions,
               string_agg(r.name || ' in ' || a.name, ', ' ORDER BY a.name) AS source
        FROM iam.group_members m
        JOIN iam.roles r         ON r.id = m.role_id
        JOIN iam.groups a        ON a.id = m.group_id
        JOIN iam.group_closure c ON c.ancestor_id = m.group_id
                                AND c.descendant_id <> m.group_id
        WHERE m.individual_id = p_user
          AND m.via_group_id IS NULL
          AND r.subgroup_permissions <> 0
        GROUP BY c.descendant_id
    ),
    by_grant AS (
        SELECT gr.group_id, gr.permissions
        FROM iam.permission_grants gr
        WHERE gr.individual_id = p_user
    )
    SELECT COALESCE(br.group_id, ba.group_id),
           COALESCE(g.permissions,
                    COALESCE(br.permissions, 0) | COALESCE(ba.permissions, 0)),
           CASE WHEN g.group_id IS NOT NULL THEN 'personal grant (final)'
                ELSE concat_ws('; ', 'roles: ' || br.source, 'from above: ' || ba.source)
           END
    FROM by_roles br
    FULL JOIN by_above ba ON ba.group_id = br.group_id
    LEFT JOIN by_grant g  ON g.group_id = br.group_id       -- grants exist only for members
    WHERE EXISTS (SELECT 1 FROM iam.individuals i
                  WHERE i.id = p_user AND i.status = 'active')
      AND NOT EXISTS (SELECT 1 FROM iam.groups x
                      WHERE x.id = COALESCE(br.group_id, ba.group_id) AND x.archived_with_manager)
$$;


-- ---------------------------------------------------------------------
-- The groups a person works in (the dashboard), and the check of every API call
-- ---------------------------------------------------------------------

-- The drop-down: every group p_user can work in, with their roles and permissions there.
--   - groups they are a member of, directly or through a group below, where they are a direct
--     member or have a permission
--   - every group below where a direct role of theirs reaches down (subgroup_permissions): the
--     teams and households of an organization they are main manager of
-- The groups they joined directly come first, in the order they joined (the app group last), so
-- the first row is the group to open when the browser remembers none; then the rest by name.
--   roles        "Main manager", "Member through Team 2" (a member of a group below),
--                "Main manager in Organization 1, above" (a role above that reaches down),
--                "Personal grant (replaces the roles)"
--   permissions  the keys of what they may do there, as iam.effective_mask works it out
--   parent_ids   the groups it sits directly under (not the app group): for a tree in the page
-- One pass over the person's own rows: 0.15 to 0.3 ms on 3,000 groups, where calling
-- iam.effective_mask once per group took 1 to 2 ms.
-- may_hand_over: whether they are its main manager or one above (iam.is_main_manager_or_above), so
-- may hand it over and delete it: by role, never bits: the main_manager role here or reaching down
-- from above (only groups.main_manager_id holds it). Worked out in the same pass, from the rows read
-- anyway. A team manager may too, in every customer group: the frontend sees that from the
-- permissions (all_tables and manage_managers in the app group), and the backend checks again
-- (access.require_main_manager_rights). main_manager is the only role named here.
CREATE OR REPLACE FUNCTION iam.groups_of(p_user uuid)
RETURNS TABLE (group_id uuid, name varchar, roles text[], permissions varchar[], parent_ids uuid[],
               may_hand_over boolean)
LANGUAGE sql STABLE AS $$
    WITH active AS (
        SELECT 1 FROM iam.individuals i WHERE i.id = p_user AND i.status = 'active'
    ),
    main AS (SELECT iam.system_role('main_manager') AS mm),   -- once
    mine AS (                            -- the person's rows: one per group and way in
        SELECT m.group_id, m.via_group_id IS NULL AS direct, m.created_at, m.id,
               r.permissions AS bits, r.name || COALESCE(' through ' || v.name, '') AS role,
               m.via_group_id IS NULL AND m.role_id = main.mm AS hands   -- the main manager (by role, not bits)
        FROM main, iam.group_members m
        JOIN iam.roles r       ON r.id = m.role_id
        LEFT JOIN iam.groups v ON v.id = m.via_group_id
        WHERE m.individual_id = p_user AND EXISTS (SELECT 1 FROM active)
    ),
    above AS (                           -- their direct roles that reach the groups below
        SELECT c.descendant_id AS group_id, r.subgroup_permissions AS bits,
               r.name || ' in ' || a.name || ', above' AS role, r.id = main.mm AS hands
        FROM main, iam.group_members m
        JOIN iam.roles r         ON r.id = m.role_id AND r.subgroup_permissions <> 0
        JOIN iam.group_closure c ON c.ancestor_id = m.group_id AND c.descendant_id <> m.group_id
        JOIN iam.groups a        ON a.id = m.group_id
        WHERE m.individual_id = p_user AND m.via_group_id IS NULL AND EXISTS (SELECT 1 FROM active)
    ),
    per_group AS (                       -- one row per group: how they are in it, and the bits
        SELECT x.group_id, bool_or(x.direct) AS direct,
               min(x.created_at) FILTER (WHERE x.direct) AS joined,
               min(x.id) FILTER (WHERE x.direct) AS first_row,
               bit_or(x.bits) AS bits,
               array_agg(x.role ORDER BY x.kind, x.role) AS roles,
               bool_or(x.hands) AS hands
        FROM (SELECT mine.group_id, mine.direct, mine.created_at, mine.id, mine.bits, mine.role,
                     CASE WHEN mine.direct THEN 1 ELSE 2 END AS kind, mine.hands
              FROM mine
              UNION ALL
              SELECT above.group_id, false, NULL, NULL, above.bits, above.role, 3, above.hands
              FROM above) x
        GROUP BY x.group_id
    )
    SELECT g.id, g.name,
           p.roles || CASE WHEN gr.permissions IS NULL THEN '{}'::text[]
                           ELSE ARRAY['Personal grant (replaces the roles)'] END,
           iam.permission_keys(COALESCE(gr.permissions, p.bits)),         -- a grant is final
           ARRAY(SELECT s.parent_id FROM iam.group_subgroups s
                 WHERE s.child_id = g.id AND s.parent_id <> iam.system_group_id()
                 ORDER BY s.parent_id),
           p.hands
    FROM per_group p
    JOIN iam.groups g ON g.id = p.group_id
    LEFT JOIN iam.permission_grants gr ON gr.individual_id = p_user AND gr.group_id = p.group_id
    WHERE NOT g.archived_with_manager AND (p.direct OR COALESCE(gr.permissions, p.bits) <> 0)
    ORDER BY p.joined IS NULL, g.id = iam.system_group_id(), p.joined, p.first_row, g.name
$$;


-- ---------------------------------------------------------------------
-- API keys
-- The backend makes the key (tk_, random characters and a checksum) and sends only its SHA-256:
-- the key itself never reaches the database, its logs or its backups.
-- ---------------------------------------------------------------------

-- What a key may do in p_group: its row's permissions there, or its role's. NULL: not one of its
-- groups, or the key is revoked or expired.
CREATE OR REPLACE FUNCTION iam.key_bits(p_key bigint, p_group uuid) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT COALESCE(g.permissions, r.permissions)
    FROM iam.api_key_groups g
    JOIN iam.api_keys k ON k.id = g.api_key_id AND k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now())
    JOIN iam.roles r    ON r.id = g.role_id
    WHERE g.api_key_id = p_key AND g.group_id = p_group
      AND NOT EXISTS (SELECT 1 FROM iam.groups x WHERE x.id = p_group AND x.archived_with_manager)
$$;


-- What a caller may do in p_group: a key's row there (p_key; 0 outside its groups), or p_user's
-- permissions there. Only the group decides, not the group of the call (X-Group-Id). access.py
-- asks it for each group a check names besides that one. One expression: PostgreSQL inlines it.
CREATE OR REPLACE FUNCTION iam.mask_in(p_user uuid, p_group uuid, p_key bigint DEFAULT NULL) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_key IS NULL THEN iam.effective_mask(p_user, p_group)
                ELSE COALESCE(iam.key_bits(p_key, p_group), 0) END
$$;


-- Who calls and what they may do in the group of the call (X-Group-Id), in one round trip: the
-- first thing access.py asks on every call.
--   p_subject   a person's login: the JWT's sub, found in iam.auth_identities
--   p_key_hash  or a key's SHA-256: a live key (not revoked, not expired; expires_at NULL never
--               expires). A person's key is revoked
--               when its person is no longer active (iam.tg_revoke_keys_of_inactive): no check here
--   p_group     the X-Group-Id header; NULL: none sent (the routes without a group)
-- Returns individual_id (a person, or a person's key; NULL for a group key), key_id (a key's),
-- working_group and working_mask: what the caller may do there (a key: its row), NULL when it is
-- not one of their groups (other groups: iam.mask_in). individual_id and key_id both NULL: no such
-- login, or its person is not active. email_verified: whether the person's email is confirmed
-- (a login only; access.py then asks Auth0 again, iam.provision_login). Notes a key's use in
-- last_used_at, at most once a minute.
-- plpgsql, as it runs on every call: it keeps its plans for the connection.
CREATE OR REPLACE FUNCTION iam.caller(p_subject text, p_key_hash bytea, p_group uuid,
                                      OUT individual_id uuid, OUT key_id bigint,
                                      OUT working_group uuid, OUT working_mask bigint,
                                      OUT email_verified boolean)
LANGUAGE plpgsql AS $$
DECLARE
    v_last timestamptz;
BEGIN
    working_group := p_group;
    IF p_key_hash IS NOT NULL THEN
        SELECT k.id, k.individual_id, k.last_used_at INTO key_id, individual_id, v_last
        FROM iam.api_keys k
        WHERE k.key_hash = p_key_hash AND k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now());
        IF NOT FOUND THEN
            RETURN;
        END IF;
        IF v_last IS NULL OR v_last < now() - interval '1 minute' THEN
            UPDATE iam.api_keys k SET last_used_at = now() WHERE k.id = key_id;
        END IF;
    ELSE
        -- A login: its person must be active (Auth0's token stays valid when they are suspended)
        SELECT a.individual_id, i.email_verified INTO individual_id, email_verified
        FROM iam.auth_identities a JOIN iam.individuals i ON i.id = a.individual_id AND i.status = 'active'
        WHERE a.subject = p_subject;
        IF NOT FOUND THEN
            RETURN;
        END IF;
    END IF;

    -- What they may do in the group of the call. NULL: not one of their groups (a key: not one of
    -- its groups; a person: neither a direct member nor any permission there)
    IF working_group IS NULL THEN
        RETURN;
    ELSIF key_id IS NOT NULL THEN
        working_mask := iam.key_bits(key_id, working_group);
    ELSE
        working_mask := iam.effective_mask(individual_id, working_group);
        IF working_mask = 0 AND NOT EXISTS (
            SELECT 1 FROM iam.group_members m JOIN iam.groups g ON g.id = m.group_id
            WHERE m.group_id = working_group AND m.individual_id = caller.individual_id
              AND m.via_group_id IS NULL AND NOT g.archived_with_manager
        ) THEN
            working_mask := NULL;
        END IF;
    END IF;
END $$;


-- Keys, newest first, without the hash: a person's (p_user), those that work in a group (p_group),
-- or one (p_key). One row per key and group; a key without groups once, its group columns empty.
-- individual_id and person NULL: a group key (key_id and the group say which). permissions: what it
-- may do there. usable: not revoked, not expired (expires_at NULL: never expires).
CREATE OR REPLACE FUNCTION iam.api_keys_of(p_user uuid DEFAULT NULL, p_group uuid DEFAULT NULL,
                                           p_key bigint DEFAULT NULL)
RETURNS TABLE (key_id bigint, name varchar, prefix varchar, individual_id uuid, person varchar,
               group_id uuid, group_name varchar, role varchar, permissions varchar[],
               expires_at timestamptz, created_at timestamptz, revoked_at timestamptz,
               last_used_at timestamptz, usable boolean)
LANGUAGE sql STABLE AS $$
    SELECT k.id, k.name, k.prefix, k.individual_id, i.display_name, g.group_id, gr.name, r.name,
           iam.permission_keys(COALESCE(g.permissions, r.permissions)),
           k.expires_at, k.created_at, k.revoked_at, k.last_used_at,
           k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now())
    FROM iam.api_keys k
    LEFT JOIN iam.individuals i    ON i.id = k.individual_id
    LEFT JOIN iam.api_key_groups g ON g.api_key_id = k.id
    LEFT JOIN iam.groups gr        ON gr.id = g.group_id
    LEFT JOIN iam.roles r          ON r.id = g.role_id
    WHERE (p_user IS NULL OR k.individual_id = p_user)
      AND (p_group IS NULL OR g.group_id = p_group)
      AND (p_key IS NULL OR k.id = p_key)
      AND num_nonnulls(p_user, p_group, p_key) > 0                -- never every key
    ORDER BY k.id DESC, gr.name
$$;


-- Gives a key p_role (and p_permissions, NULL: the role's) in p_group (the backend's X-Group-Id),
-- and with p_below in every group below it too (the groups there now: iam.spread_api_key gives it the
-- ones created or linked below later). p_key: a key that exists, a person's (the backend
-- inserts those into iam.api_keys). Without p_key, a new group key from p_name, p_hash (the backend
-- makes the key) and p_prefix, in the same transaction: the only way to make a group key; p_valid:
-- how long it is valid, NULL (the default) for a key that never expires. Refused
-- as a whole when a group already has the key, or would get more than the key's person (a group
-- key: the person giving it) holds there; the trigger names the group. The backend checks who may.
-- Returns the key as iam.api_keys_of shows it.
CREATE OR REPLACE FUNCTION iam.assign_api_key(p_group uuid, p_role uuid, p_permissions bigint DEFAULT NULL,
                                              p_below boolean DEFAULT false, p_key bigint DEFAULT NULL,
                                              p_name varchar DEFAULT NULL, p_hash bytea DEFAULT NULL,
                                              p_prefix varchar DEFAULT NULL,
                                              p_valid interval DEFAULT interval '90 days')
RETURNS TABLE (key_id bigint, name varchar, prefix varchar, individual_id uuid, person varchar,
               group_id uuid, group_name varchar, role varchar, permissions varchar[],
               expires_at timestamptz, created_at timestamptz, revoked_at timestamptz,
               last_used_at timestamptz, usable boolean)
LANGUAGE plpgsql AS $$
DECLARE
    v_key bigint := p_key;
BEGIN
    IF v_key IS NULL THEN
        INSERT INTO iam.api_keys AS k (name, key_hash, prefix, expires_at)
        VALUES (p_name, p_hash, p_prefix, now() + p_valid)          -- p_valid NULL: NULL, never expires
        RETURNING k.id INTO v_key;
    END IF;
    INSERT INTO iam.api_key_groups (api_key_id, group_id, role_id, permissions)
    SELECT v_key, c.descendant_id, p_role, p_permissions
    FROM iam.group_closure c
    WHERE c.ancestor_id = p_group AND (p_below OR c.descendant_id = p_group);
    RETURN QUERY SELECT * FROM iam.api_keys_of(p_key => v_key);
END $$;


-- Gives a key, in every group below p_group, the role and permissions its row in p_group has: the
-- groups created or linked below since it was given p_group (with p_below, assign_api_key gives only the
-- groups there at that moment). Run by the nightly job for the system key, and by whoever may manage
-- the key (the backend checks who may). The keys keep one row per group, so every check stays one
-- lookup.
--   p_replace  false (default): only the groups below that do not have the key yet
--              true: also the groups below that have it, with another role or permissions: they get
--              p_group's (their rows are replaced, since a key's row can only go down by itself)
-- A person's key gets no more in a group than its person holds there, and no row where that is
-- nothing; a group key no more than whoever runs it (the system for the nightly job), as for
-- assign_api_key. Returns how many groups got the key or got it anew.
CREATE OR REPLACE FUNCTION iam.spread_api_key(p_key bigint, p_group uuid, p_replace boolean DEFAULT false)
RETURNS integer
LANGUAGE plpgsql AS $$
DECLARE
    v_top  iam.api_key_groups;
    v_key  iam.api_keys;
    v_n    integer;
BEGIN
    SELECT * INTO v_top FROM iam.api_key_groups g WHERE g.api_key_id = p_key AND g.group_id = p_group;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'The key % does not work in group %: give it the group first (assign_api_key)', p_key, p_group
            USING ERRCODE = 'no_data_found';
    END IF;
    SELECT * INTO v_key FROM iam.api_keys k WHERE k.id = p_key;

    -- what each group below gets: the row's permissions (NULL: the role's), for a person's key no more
    -- than they hold there (then written out); none where that is nothing
    IF p_replace THEN                                  -- rows below that differ go, to be given anew
        DELETE FROM iam.api_key_groups g
        USING (SELECT c.descendant_id AS group_id,
                      CASE WHEN v_key.individual_id IS NULL THEN v_top.permissions
                           WHEN COALESCE(v_top.permissions, r.permissions)
                                & ~iam.effective_mask(v_key.individual_id, c.descendant_id) = 0 THEN v_top.permissions
                           ELSE COALESCE(v_top.permissions, r.permissions)
                                & iam.effective_mask(v_key.individual_id, c.descendant_id) END AS permissions
               FROM iam.group_closure c JOIN iam.roles r ON r.id = v_top.role_id
               WHERE c.ancestor_id = p_group AND c.descendant_id <> p_group) w
        WHERE g.api_key_id = p_key AND g.group_id = w.group_id
          AND (g.role_id <> v_top.role_id OR g.permissions IS DISTINCT FROM w.permissions);
    END IF;

    INSERT INTO iam.api_key_groups (api_key_id, group_id, role_id, permissions)
    SELECT p_key, x.group_id, v_top.role_id,
           CASE WHEN x.bits & ~x.holds = 0 THEN v_top.permissions ELSE x.bits & x.holds END
    FROM (SELECT c.descendant_id AS group_id,
                 COALESCE(v_top.permissions, r.permissions) AS bits,
                 CASE WHEN v_key.individual_id IS NULL THEN iam.all_permissions()
                      ELSE iam.effective_mask(v_key.individual_id, c.descendant_id) END AS holds
          FROM iam.group_closure c
          JOIN iam.roles r ON r.id = v_top.role_id
          WHERE c.ancestor_id = p_group AND c.descendant_id <> p_group
            AND NOT EXISTS (SELECT 1 FROM iam.api_key_groups g
                            WHERE g.api_key_id = p_key AND g.group_id = c.descendant_id)) x
    WHERE x.bits & x.holds <> 0
    ON CONFLICT (api_key_id, group_id) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;


-- Stops a key at once in every group (once: revoking it again keeps the first time) and returns it
-- as iam.api_keys_of shows it. No row: no such key. The backend checks who may revoke it.
CREATE OR REPLACE FUNCTION iam.revoke_api_key(p_key bigint)
RETURNS TABLE (key_id bigint, name varchar, prefix varchar, individual_id uuid, person varchar,
               group_id uuid, group_name varchar, role varchar, permissions varchar[],
               expires_at timestamptz, created_at timestamptz, revoked_at timestamptz,
               last_used_at timestamptz, usable boolean)
LANGUAGE sql AS $$
    UPDATE iam.api_keys SET revoked_at = now() WHERE id = p_key AND revoked_at IS NULL;
    SELECT * FROM iam.api_keys_of(p_key => p_key);
$$;


-- Takes a group away from a key and returns the key's remaining groups. A group key left without
-- groups is revoked (trigger). The backend checks who may.
CREATE OR REPLACE FUNCTION iam.remove_key_from_group(p_key bigint, p_group uuid)
RETURNS TABLE (key_id bigint, name varchar, prefix varchar, individual_id uuid, person varchar,
               group_id uuid, group_name varchar, role varchar, permissions varchar[],
               expires_at timestamptz, created_at timestamptz, revoked_at timestamptz,
               last_used_at timestamptz, usable boolean)
LANGUAGE sql AS $$
    DELETE FROM iam.api_key_groups WHERE api_key_id = p_key AND group_id = p_group;
    SELECT * FROM iam.api_keys_of(p_key => p_key);
$$;


-- The drop-down for a key (list_my_groups): its groups, with what it may do there.
CREATE OR REPLACE FUNCTION iam.groups_of_key(p_key bigint)
RETURNS TABLE (group_id uuid, name varchar, roles text[], permissions varchar[], parent_ids uuid[])
LANGUAGE sql STABLE AS $$
    SELECT g.group_id, gr.name, ARRAY['Key: ' || r.name],
           iam.permission_keys(COALESCE(g.permissions, r.permissions)),
           ARRAY(SELECT s.parent_id FROM iam.group_subgroups s
                 WHERE s.child_id = g.group_id AND s.parent_id <> iam.system_group_id() ORDER BY s.parent_id)
    FROM iam.api_key_groups g
    JOIN iam.api_keys k  ON k.id = g.api_key_id AND k.revoked_at IS NULL AND (k.expires_at IS NULL OR k.expires_at > now())
    JOIN iam.groups gr   ON gr.id = g.group_id AND NOT gr.archived_with_manager
    JOIN iam.roles r     ON r.id = g.role_id
    WHERE g.api_key_id = p_key
    ORDER BY g.group_id = iam.system_group_id(), gr.name
$$;


-- ---------------------------------------------------------------------
-- A group's members, and who may hand a group over
-- ---------------------------------------------------------------------

-- The groups directly inside a group, by name, a page at a time (list_subgroups): id and name only.
-- p_text: part of the name, ignoring case (%, _ and \ in it match themselves). Ordered by name, then
-- id, so pages stay stable. Not part of groups_of: a group can hold very many (the Platform group
-- holds every customer group). The backend checks read in p_group first.
--   SELECT * FROM iam.subgroups_of(<group id>, 'team', 50, 0);
CREATE OR REPLACE FUNCTION iam.subgroups_of(p_group uuid, p_text text DEFAULT NULL,
                                           p_limit integer DEFAULT 50, p_offset integer DEFAULT 0)
RETURNS TABLE (group_id uuid, name varchar)
LANGUAGE sql STABLE AS $$
    SELECT g.id, g.name
    FROM iam.group_subgroups s
    JOIN iam.groups g ON g.id = s.child_id
    WHERE s.parent_id = p_group AND NOT g.archived_with_manager
      AND (NULLIF(btrim(p_text), '') IS NULL
           OR g.name ILIKE '%' || replace(replace(replace(btrim(p_text), '\', '\\'), '%', '\%'), '_', '\_') || '%')
    ORDER BY g.name, g.id
    LIMIT p_limit OFFSET p_offset
$$;


-- A group's members by name only (list_group_members): direct members first, then those in it
-- through a group below (via). Email, locale and the rest of a profile are the person's own.
-- role_permissions: what the row's role gives here (not grants, not roles above), so the frontend
-- tells managers (manage_members) apart without a call per member; the backend decides (access.py).
CREATE OR REPLACE FUNCTION iam.members_of(p_group uuid)
RETURNS TABLE (individual_id uuid, display_name varchar, role varchar, via varchar, joined timestamptz,
               role_permissions bigint)
LANGUAGE sql STABLE AS $$
    SELECT m.individual_id, i.display_name, r.name, v.name, m.created_at, r.permissions
    FROM iam.group_members m
    JOIN iam.individuals i ON i.id = m.individual_id
    JOIN iam.roles r       ON r.id = m.role_id
    LEFT JOIN iam.groups v ON v.id = m.via_group_id
    WHERE m.group_id = p_group AND i.status = 'active'
    ORDER BY m.via_group_id IS NOT NULL, i.display_name, v.name
$$;


-- Whether p_user is the main manager of p_group or of a group above it (groups.main_manager_id): by
-- who they are, never by a role's bits, so a custom role with the main manager's permissions makes
-- no one a main manager, and adding a permission changes nothing here. The backend
-- (access._require_main_manager) checks the team managers itself, before calling this, and asks it
-- to hand a group over, delete it or give manage_managers. The app group's main manager is System.
CREATE OR REPLACE FUNCTION iam.is_main_manager_or_above(p_user uuid, p_group uuid)
RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM iam.group_closure c
                   JOIN iam.groups g ON g.id = c.ancestor_id
                   JOIN iam.individuals i ON i.id = g.main_manager_id AND i.status = 'active'
                   WHERE c.descendant_id = p_group AND g.main_manager_id = p_user)
$$;



-- ---------------------------------------------------------------------
-- Join codes
-- ---------------------------------------------------------------------

-- The stored form of a code: SHA-256 of its letters and digits in capitals, so "k7qm 4xpd" and
-- "K7QM-4XPD" are the same code.
CREATE OR REPLACE FUNCTION iam.code_hash(p_code text) RETURNS bytea
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT sha256(convert_to(upper(regexp_replace(p_code, '[^A-Za-z0-9]', '', 'g')), 'UTF8'))
$$;


-- A new join code for p_group, returned once as text like K7QM-4XPD (8 characters out of 31,
-- without 0/O, 1/I/L: about 850 billion possible codes). The backend checks who may create it.
--   main_manager  one use; whoever redeems it becomes the main manager
--   member        p_max_uses uses; whoever redeems it joins with p_role
CREATE OR REPLACE FUNCTION iam.create_group_code(p_group uuid, p_purpose iam.code_purpose,
                                                 p_role uuid DEFAULT NULL, p_max_uses integer DEFAULT 1,
                                                 p_valid interval DEFAULT interval '7 days')
RETURNS TABLE (code_id bigint, code text, expires_at timestamptz)
LANGUAGE plpgsql AS $$
DECLARE
    v_letters constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
    v_bytes bytea := uuid_send(gen_random_uuid()) || uuid_send(gen_random_uuid());
    v_code text := '';
    i int;
BEGIN
    FOR i IN 0..7 LOOP
        v_code := v_code || substr(v_letters, get_byte(v_bytes, i * 2) % 31 + 1, 1);
    END LOOP;
    v_code := substr(v_code, 1, 4) || '-' || substr(v_code, 5, 4);
    RETURN QUERY
    INSERT INTO iam.group_codes AS gc (group_id, code_hash, purpose, role_id, max_uses, expires_at)
    VALUES (p_group, iam.code_hash(v_code), p_purpose, p_role,
            CASE WHEN p_purpose = 'main_manager' THEN 1 ELSE p_max_uses END, now() + p_valid)
    RETURNING gc.id, v_code, gc.expires_at;
END $$;


-- p_user redeems a code: becomes the group's main manager (the previous main manager leaves the
-- group) or joins it with the code's role. Returns the group as iam.groups_of shows it.
-- p_attempt: the try iam.code_attempt noted before; it is removed when the code works, so only
-- tries that failed count.
CREATE OR REPLACE FUNCTION iam.redeem_group_code(p_user uuid, p_code text, p_attempt bigint DEFAULT NULL)
RETURNS TABLE (group_id uuid, name varchar, roles text[], permissions varchar[], parent_ids uuid[],
               may_hand_over boolean)
LANGUAGE plpgsql AS $$
DECLARE
    c iam.group_codes;
    v_previous uuid;
BEGIN
    -- This also guards manager handover codes, which can bypass an ordinary join.
    PERFORM pg_advisory_xact_lock_shared(hashtext('iam.group_hierarchy'));
    SELECT * INTO c FROM iam.group_codes gc WHERE gc.code_hash = iam.code_hash(p_code) FOR UPDATE;
    IF NOT FOUND OR c.revoked_at IS NOT NULL OR c.expires_at <= now() OR c.uses >= c.max_uses
       OR EXISTS (SELECT 1 FROM iam.groups g WHERE g.id = c.group_id AND g.archived_with_manager) THEN
        RAISE EXCEPTION 'This code is not valid: wrong, used up, expired or revoked'
            USING ERRCODE = 'check_violation';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM iam.individuals i WHERE i.id = p_user AND i.status = 'active') THEN
        RAISE EXCEPTION 'Only an active person can redeem a code' USING ERRCODE = 'check_violation';
    END IF;

    IF c.purpose = 'main_manager' THEN
        SELECT g.main_manager_id INTO v_previous FROM iam.groups g WHERE g.id = c.group_id;
        IF v_previous = p_user THEN
            RAISE EXCEPTION 'You are already the main manager of this group' USING ERRCODE = 'check_violation';
        END IF;
        UPDATE iam.groups SET main_manager_id = p_user WHERE id = c.group_id;
        DELETE FROM iam.group_members m                -- the previous main manager leaves
        WHERE m.group_id = c.group_id AND m.individual_id = v_previous AND m.via_group_id IS NULL;
    ELSE
        IF EXISTS (SELECT 1 FROM iam.group_members m WHERE m.group_id = c.group_id
                   AND m.individual_id = p_user AND m.via_group_id IS NULL) THEN
            RAISE EXCEPTION 'You are already a member of this group' USING ERRCODE = 'check_violation';
        END IF;
        INSERT INTO iam.group_members (group_id, individual_id, role_id)
        VALUES (c.group_id, p_user, c.role_id);
    END IF;

    UPDATE iam.group_codes SET uses = uses + 1 WHERE id = c.id;
    DELETE FROM iam.code_attempts a WHERE a.id = p_attempt AND a.individual_id = p_user;
    RETURN QUERY SELECT * FROM iam.groups_of(p_user) o WHERE o.group_id = c.group_id;
END $$;


-- Before each try at a code: notes the try and says whether it may go ahead. p_max tries that did
-- not succeed within p_window, then none until the oldest of them is p_window old (retry_after, in
-- seconds). Returns attempt_id (for iam.redeem_group_code, which removes it when the code works)
-- and tries_left after this one; attempt_id NULL = refused. One person's tries take turns (a lock),
-- so tries sent at the same moment all count. Run it on its own, before the redeem's transaction:
-- it commits, so the try stays noted when the redeem fails and rolls back.
CREATE OR REPLACE FUNCTION iam.code_attempt(p_user uuid, p_max integer DEFAULT 10,
                                            p_window interval DEFAULT interval '15 minutes')
RETURNS TABLE (attempt_id bigint, tries_left integer, retry_after integer)
LANGUAGE plpgsql AS $$
DECLARE
    v_count   integer;
    v_oldest  timestamptz;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.code_attempts'), hashtext(p_user::text));
    DELETE FROM iam.code_attempts a WHERE a.individual_id = p_user AND a.attempted_at <= now() - p_window;
    SELECT count(*), min(a.attempted_at) INTO v_count, v_oldest
    FROM iam.code_attempts a WHERE a.individual_id = p_user;

    IF v_count >= p_max THEN
        RETURN QUERY SELECT NULL::bigint, 0, greatest(1, ceil(extract(epoch FROM v_oldest + p_window - now())))::integer;
        RETURN;
    END IF;
    RETURN QUERY
    INSERT INTO iam.code_attempts AS a (individual_id) VALUES (p_user)
    RETURNING a.id, p_max - v_count - 1, NULL::integer;
END $$;


-- A group's join codes (p_group), or one code (p_code), newest first, without the codes themselves:
-- only their hash is stored, and the hash is not shown either. usable: it can still be redeemed.
CREATE OR REPLACE FUNCTION iam.codes_of(p_group uuid DEFAULT NULL, p_code bigint DEFAULT NULL)
RETURNS TABLE (code_id bigint, group_id uuid, purpose iam.code_purpose, role_id uuid, role varchar,
               uses integer, max_uses integer, expires_at timestamptz, created_by uuid,
               created_at timestamptz, revoked_at timestamptz, usable boolean)
LANGUAGE sql STABLE AS $$
    SELECT c.id, c.group_id, c.purpose, c.role_id, r.name, c.uses, c.max_uses, c.expires_at,
           c.created_by, c.created_at, c.revoked_at,
           c.revoked_at IS NULL AND c.expires_at > now() AND c.uses < c.max_uses
           AND NOT EXISTS (SELECT 1 FROM iam.groups g WHERE g.id = c.group_id AND g.archived_with_manager)
    FROM iam.group_codes c
    LEFT JOIN iam.roles r ON r.id = c.role_id
    WHERE (p_group IS NULL OR c.group_id = p_group)
      AND (p_code IS NULL OR c.id = p_code)
      AND (p_group IS NOT NULL OR p_code IS NOT NULL)          -- never every code
    ORDER BY c.id DESC
$$;


-- Stops a code (once: revoking it again keeps the first time) and returns it as iam.codes_of shows
-- it. No row: no such code. The backend checks who may revoke it.
CREATE OR REPLACE FUNCTION iam.revoke_group_code(p_code bigint)
RETURNS TABLE (code_id bigint, group_id uuid, purpose iam.code_purpose, role_id uuid, role varchar,
               uses integer, max_uses integer, expires_at timestamptz, created_by uuid,
               created_at timestamptz, revoked_at timestamptz, usable boolean)
LANGUAGE sql AS $$
    UPDATE iam.group_codes SET revoked_at = now() WHERE id = p_code AND revoked_at IS NULL;
    SELECT * FROM iam.codes_of(p_code => p_code);
$$;


-- ---------------------------------------------------------------------
-- First login
-- ---------------------------------------------------------------------

-- A login, from what Auth0 says about it (its /userinfo: the backend asks it, never the browser), for
-- a login the database does not know yet, or whose person's email is not confirmed yet. In this order:
--   1. the login is known: its person. Their email becomes confirmed once Auth0 says it is (the
--      backend asks again for each new token while it is not)
--   2. the email is confirmed and a person has it, confirmed too: this login joins that person. So
--      one person logs in with several methods (Google, email and password...), one row each in
--      iam.auth_identities. Only confirmed emails on both sides: anyone can type any email
--   3. another person has this email (one side not confirmed): refused, until the email is
--      confirmed on both sides. So no second account with the same email, and no login joins an
--      account whose email nobody proved
--   4. otherwise a new person, in no group yet: the frontend asks them to join their family's
--      household with a code (iam.redeem_group_code) or to create their own (the API's create_my_group).
--      An email not confirmed yet is fine here: nobody else has it
-- Returns the person, inactive ones too: iam.caller refuses them afterwards. First logins take
-- turns (a lock), so two requests of the same new login make one person.
CREATE OR REPLACE FUNCTION iam.provision_login(p_subject text,
                                               p_email varchar DEFAULT NULL,
                                               p_email_verified boolean DEFAULT false,
                                               p_given_name varchar DEFAULT NULL,
                                               p_family_name varchar DEFAULT NULL,
                                               p_name varchar DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
    v_person uuid;
    v_name   varchar;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.provision_login'));

    SELECT a.individual_id INTO v_person FROM iam.auth_identities a WHERE a.subject = p_subject;
    IF v_person IS NOT NULL THEN
        IF p_email_verified THEN
            UPDATE iam.individuals i SET email_verified = true
            WHERE i.id = v_person AND NOT i.email_verified AND lower(i.email) = lower(p_email)
              AND NOT EXISTS (SELECT 1 FROM iam.individuals o
                              WHERE lower(o.email) = lower(p_email) AND o.email_verified);
        END IF;
        RETURN v_person;
    END IF;

    IF p_email IS NULL THEN
        RAISE EXCEPTION 'This login gives no email address: log in with a method that does'
            USING ERRCODE = 'check_violation';
    END IF;

    IF p_email_verified THEN
        SELECT i.id INTO v_person
        FROM iam.individuals i
        WHERE lower(i.email) = lower(p_email) AND i.email_verified;
    END IF;

    IF v_person IS NULL AND EXISTS (SELECT 1 FROM iam.individuals i WHERE lower(i.email) = lower(p_email)) THEN
        IF p_email_verified THEN
            RAISE EXCEPTION 'An account with this email already exists, but its email is not confirmed yet: '
                            'log in the way you did before, confirm your email with the link you were sent, '
                            'then log in here again' USING ERRCODE = 'check_violation';
        END IF;
        RAISE EXCEPTION 'An account with this email already exists: confirm your email with the link you '
                        'were sent, then log in again. Your login then joins that account'
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_person IS NULL THEN
        v_name := left(COALESCE(NULLIF(trim(p_name), ''),
                                NULLIF(trim(concat_ws(' ', p_given_name, p_family_name)), ''),
                                p_email), 200);
        INSERT INTO iam.individuals (display_name, email, email_verified, given_name, family_name)
        VALUES (v_name, p_email, COALESCE(p_email_verified, false), left(p_given_name, 100), left(p_family_name, 100))
        RETURNING id INTO v_person;
    END IF;

    INSERT INTO iam.auth_identities (subject, individual_id, provider, email_at_provider, last_login_at)
    VALUES (p_subject, v_person, split_part(p_subject, '|', 1), p_email, now());
    RETURN v_person;
END $$;

-- Account actions for authenticated people. The API resolves the person from
-- the login, even during recovery. No request body or group selects the person.
CREATE OR REPLACE FUNCTION iam.deactivate_person(p_person uuid, p_request_deletion boolean DEFAULT false)
RETURNS iam.account_state LANGUAGE plpgsql AS $$
DECLARE result iam.account_state;
BEGIN
    UPDATE iam.individuals SET status = 'deactivated',
        deletion_requested_at = CASE WHEN p_request_deletion THEN clock_timestamp() END
    WHERE id = p_person AND status = 'active'
    RETURNING id, status, status_changed_at, deletion_requested_at,
              deletion_requested_at + iam.deletion_wait() INTO result;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Only an active account can deactivate' USING ERRCODE = 'check_violation';
    END IF;
    RETURN result;
END $$;

-- Returning never restores a revoked key. The status trigger cancels any request.
CREATE OR REPLACE FUNCTION iam.reactivate_person(p_person uuid)
RETURNS iam.account_state LANGUAGE plpgsql AS $$
DECLARE result iam.account_state;
BEGIN
    UPDATE iam.individuals SET status = 'active'
    WHERE id = p_person AND status = 'deactivated'
    RETURNING id, status, status_changed_at, deletion_requested_at,
              deletion_requested_at + iam.deletion_wait() INTO result;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Only a deactivated account can reactivate' USING ERRCODE = 'check_violation';
    END IF;
    RETURN result;
END $$;

-- Repeated requests preserve the original deadline. Cancellation leaves the
-- account deactivated. The caller must explicitly supply the desired action.
CREATE OR REPLACE FUNCTION iam.set_deletion_request(p_person uuid, p_requested boolean)
RETURNS iam.account_state LANGUAGE plpgsql AS $$
DECLARE result iam.account_state;
BEGIN
    UPDATE iam.individuals SET deletion_requested_at =
        CASE WHEN p_requested THEN COALESCE(deletion_requested_at, clock_timestamp()) END
    WHERE id = p_person AND status = 'deactivated' AND p_requested IS NOT NULL
    RETURNING id, status, status_changed_at, deletion_requested_at,
              deletion_requested_at + iam.deletion_wait() INTO result;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Choose request or cancel for a deactivated account' USING ERRCODE = 'check_violation';
    END IF;
    RETURN result;
END $$;

-- Only the trusted backend calls these with a verified Auth0 subject.
CREATE OR REPLACE FUNCTION iam.login_retired(p_subject text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT EXISTS (SELECT FROM iam.retired_logins
                   WHERE subject_digest = sha256(convert_to(p_subject, 'UTF8')))
$$;

-- An explicit signup after erasure can only create a new UUID. Never run the
-- usual email-linking branch here. A collision rolls back the digest removal.
CREATE OR REPLACE FUNCTION iam.register_again(p_subject text, p_email text, p_name text,
                                              p_issued_at timestamptz) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE fresh uuid;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.provision_login'));
    IF p_issued_at IS NULL OR p_issued_at > clock_timestamp()
       OR p_issued_at < clock_timestamp() - interval '10 minutes'
       OR NULLIF(btrim(p_email), '') IS NULL OR NULLIF(btrim(p_name), '') IS NULL
       OR EXISTS (SELECT FROM iam.individuals WHERE lower(email) = lower(p_email)) THEN
        RAISE EXCEPTION 'A recent login and an unused verified email are required'
            USING ERRCODE = 'check_violation';
    END IF;
    DELETE FROM iam.retired_logins
    WHERE subject_digest = sha256(convert_to(p_subject, 'UTF8')) AND retired_at < p_issued_at;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Sign in again before registering a new account' USING ERRCODE = 'check_violation';
    END IF;
    INSERT INTO iam.individuals(display_name, email, email_verified)
    VALUES (btrim(p_name), p_email, true) RETURNING id INTO fresh;
    INSERT INTO iam.auth_identities(subject, individual_id, provider, email_at_provider, valid_from)
    VALUES (p_subject, fresh, split_part(p_subject, '|', 1), p_email, p_issued_at);
    RETURN fresh;
END $$;

-- Resolve the human from their authenticated login in the backend. Explicit
-- column lists keep future fields, other people and credential material out.
CREATE OR REPLACE FUNCTION iam.account_export(person uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY INVOKER AS $$
    SELECT jsonb_build_object(
        'version', 1, 'exported_at', statement_timestamp(),
        'profile', to_jsonb(p),
        'logins', COALESCE((SELECT jsonb_agg(to_jsonb(l) ORDER BY l.provider, l.created_at)
            FROM (SELECT provider, email_at_provider, last_login_at, created_at
                  FROM iam.auth_identities WHERE individual_id = person) l), '[]'::jsonb),
        'memberships', COALESCE((SELECT jsonb_agg(to_jsonb(m) ORDER BY m.group_id, m.via_group_id)
            FROM (SELECT group_id, role_id, via_group_id, created_at
                  FROM iam.group_members WHERE individual_id = person) m), '[]'::jsonb),
        'grants', COALESCE((SELECT jsonb_agg(to_jsonb(g) ORDER BY g.group_id)
            FROM (SELECT group_id, permissions, created_at, updated_at
                  FROM iam.permission_grants WHERE individual_id = person) g), '[]'::jsonb),
        'managed_groups', COALESCE((SELECT jsonb_agg(id ORDER BY id) FROM iam.groups
                                    WHERE main_manager_id = person), '[]'::jsonb),
        'keys', COALESCE((SELECT jsonb_agg(to_jsonb(k) ORDER BY k.id)
            FROM (SELECT id, name, created_at, expires_at, revoked_at, last_used_at
                  FROM iam.api_keys WHERE individual_id = person) k), '[]'::jsonb)
    )
    FROM (SELECT id, display_name, given_name, family_name, email, email_verified, locale,
                 time_zone, status, status_changed_at, deletion_requested_at, created_at, updated_at
          FROM iam.individuals WHERE id = person AND status IN ('active', 'deactivated')
          AND id <> iam.system_id()) p
$$;

-- =====================================================================
-- MAINTENANCE ONLY. Grant each operation separately to a restricted login.
-- =====================================================================

-- The request timestamp distinguishes a new request after cancellation.
CREATE OR REPLACE FUNCTION iam.due_accounts()
RETURNS TABLE(person uuid, requested timestamptz, recipient text, accepted timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    SELECT i.id, i.deletion_requested_at, i.email::text, d.accepted_at
    FROM iam.individuals i
    LEFT JOIN iam.deletion_delivery d ON d.individual_id = i.id AND d.requested_at = i.deletion_requested_at
    WHERE i.status = 'deactivated' AND i.email_verified
      AND i.deletion_requested_at <= now() - iam.deletion_wait()
      AND NOT EXISTS (SELECT FROM iam.handover_required(i.id))
    ORDER BY d.last_attempt_at NULLS FIRST, i.deletion_requested_at, i.id
$$;

-- One short transaction before sending, another after SMTP accepts. Return
-- false on a cancellation, changed address, handover or superseded request.
CREATE OR REPLACE FUNCTION iam.note_delivery(person uuid, requested timestamptz,
                                             recipient text, delivered boolean) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM 1 FROM iam.individuals i WHERE i.id = person AND i.status = 'deactivated'
        AND i.deletion_requested_at = requested AND requested <= clock_timestamp() - iam.deletion_wait()
        AND i.email_verified AND i.email = recipient FOR UPDATE;
    IF NOT FOUND OR EXISTS (SELECT FROM iam.handover_required(person)) THEN RETURN false; END IF;
    IF delivered THEN
        UPDATE iam.deletion_delivery SET accepted_at = clock_timestamp()
        WHERE individual_id = person AND requested_at = requested AND accepted_at IS NULL;
    ELSE
        INSERT INTO iam.deletion_delivery AS d (individual_id, requested_at, attempts)
        VALUES (person, requested, 1)
        ON CONFLICT (individual_id) DO UPDATE SET requested_at = requested,
            attempts = CASE WHEN d.requested_at = requested THEN d.attempts + 1 ELSE 1 END,
            last_attempt_at = clock_timestamp(), accepted_at = NULL
        WHERE d.requested_at <> requested OR d.accepted_at IS NULL;
    END IF;
    RETURN FOUND;
END $$;

-- Maintenance worker only. Supply the original database timestamp and the time
-- the final notification was accepted. A stale delivery can never authorize a retry.
CREATE OR REPLACE FUNCTION iam.erase_account(person uuid, requested timestamptz,
                                                 accepted timestamptz) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    target iam.individuals;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('iam.provision_login'));
    PERFORM pg_advisory_xact_lock(hashtext('iam.group_hierarchy'));
    SELECT * INTO target FROM iam.individuals WHERE id = person FOR UPDATE;
    IF NOT FOUND OR person = iam.system_id() OR target.status <> 'deactivated'
       OR requested IS NULL OR target.deletion_requested_at IS DISTINCT FROM requested
       OR accepted IS NULL OR accepted < requested + iam.deletion_wait()
       OR NOT target.email_verified
       OR NOT EXISTS (SELECT FROM iam.deletion_delivery d WHERE d.individual_id = person
                      AND d.requested_at = requested AND d.accepted_at = accepted)
       OR accepted > clock_timestamp() OR EXISTS (SELECT FROM iam.handover_required(person)) THEN
        RETURN false;
    END IF;

    INSERT INTO iam.erasures (individual_id, requested_at, accepted_at)
    VALUES (person, requested, accepted);
    INSERT INTO iam.retired_logins (subject_digest)
    SELECT sha256(convert_to(subject, 'UTF8')) FROM iam.auth_identities WHERE individual_id = person;
    DELETE FROM iam.deletion_delivery WHERE individual_id = person;
    DELETE FROM iam.auth_identities WHERE individual_id = person;
    DELETE FROM iam.api_keys WHERE individual_id = person;
    DELETE FROM iam.code_attempts WHERE individual_id = person;
    DELETE FROM iam.group_codes WHERE created_by = person;
    DELETE FROM iam.permission_grants WHERE individual_id = person;
    -- The manager of an archived personal group must remain a direct member.
    -- The hierarchy triggers maintain inherited rows. Deleted people have zero access.
    DELETE FROM iam.group_members m WHERE m.individual_id = person AND m.via_group_id IS NULL
        AND NOT EXISTS (SELECT FROM iam.groups g WHERE g.id = m.group_id AND g.main_manager_id = person);

    UPDATE iam.individuals SET status = 'deleted', display_name = '', given_name = '',
        family_name = '', email = '', email_verified = false, deletion_requested_at = NULL
    WHERE id = person;
    RETURN true;
END $$;

-- Redact a reviewed list of legacy events for one subject. The actor is never
-- evidence of ownership. Keep event metadata, omit all prior snapshot values.
CREATE OR REPLACE FUNCTION iam.redact_account_events(person uuid, events bigint[])
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE affected integer;
BEGIN
    IF person IS NULL OR person = iam.system_id() OR cardinality(events) > 500 THEN
        RAISE EXCEPTION 'Choose one person and up to 500 event IDs' USING ERRCODE = 'check_violation';
    END IF;
    WITH candidates AS (
        SELECT id, CASE WHEN action LIKE 'individuals.%' THEN 'id' ELSE 'individual_id' END AS field
        FROM iam.audit_events WHERE id = ANY(events)
          AND action IN ('individuals.insert','individuals.update','individuals.delete',
                         'auth_identities.insert','auth_identities.delete',
                         'api_keys.insert','api_keys.update','api_keys.delete')
    )
    UPDATE iam.audit_events e SET details = jsonb_build_object('redacted', true)
    FROM candidates c WHERE e.id = c.id
        AND COALESCE(e.details->'old'->>c.field, e.details->'new'->>c.field) = person::text
        AND COALESCE(e.details->'new'->>c.field, e.details->'old'->>c.field) = person::text;
    GET DIAGNOSTICS affected = ROW_COUNT;
    IF affected > 0 THEN
        INSERT INTO iam.audit_events(actor_id, action, details)
        VALUES (iam.actor_id(), 'iam.redact_account_events', jsonb_build_object('individual_id', person, 'count', affected));
    END IF;
    RETURN affected;
END $$;

-- No default expiry. Supply an approved retention period for one exact action.
-- Preview by default. Apply in bounded batches and leave all other actions alone.
CREATE OR REPLACE FUNCTION iam.expire_events(event_action text, keep_days integer DEFAULT NULL,
                                                 apply_changes boolean DEFAULT false)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    selected bigint[];
    affected integer;
BEGIN
    IF keep_days IS NULL THEN RETURN 0; END IF;
    IF keep_days < 1 OR event_action IS NULL OR event_action NOT IN
        ('individuals.insert','individuals.update','auth_identities.insert','auth_identities.delete',
         'api_keys.insert','api_keys.update','api_keys.delete') THEN
        RAISE EXCEPTION 'Choose an account action and a positive retention period' USING ERRCODE = 'check_violation';
    END IF;
    SELECT ARRAY(SELECT id FROM iam.audit_events
                 WHERE action = event_action AND occurred_at < statement_timestamp() - keep_days * interval '24 hours'
                 ORDER BY occurred_at, id LIMIT 500) INTO selected;
    IF apply_changes IS NOT TRUE THEN RETURN cardinality(selected); END IF;
    DELETE FROM iam.audit_events WHERE id = ANY(selected) AND action = event_action;
    GET DIAGNOSTICS affected = ROW_COUNT;
    IF affected > 0 THEN
        INSERT INTO iam.audit_events(actor_id, action, details)
        VALUES (iam.actor_id(), 'iam.expire_events', jsonb_build_object('action', event_action,
                'keep_days', keep_days, 'count', affected));
    END IF;
    RETURN affected;
END $$;

-- =====================================================================
-- DATABASE PRIVILEGES
-- =====================================================================

GRANT USAGE ON SCHEMA iam TO {{APP_ROLE}};
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA iam TO {{APP_ROLE}};
GRANT SELECT ON ALL SEQUENCES IN SCHEMA iam TO {{APP_ROLE}};
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA iam TO {{APP_ROLE}};

-- Only triggers installed by the owner append audit events.
REVOKE ALL ON iam.audit_events FROM PUBLIC, {{APP_ROLE}};
GRANT SELECT ON iam.audit_events TO {{APP_ROLE}};
REVOKE ALL ON FUNCTION iam.tg_audit() FROM PUBLIC, {{APP_ROLE}};

REVOKE ALL ON iam.erasures, iam.retired_logins, iam.deletion_delivery FROM PUBLIC, {{APP_ROLE}};
-- Apply exceptions after the schema-wide grant. Only the owner installs triggers.
REVOKE ALL ON FUNCTION
    iam.tg_login_target(),
    iam.tg_terminal_status(),
    iam.due_accounts(),
    iam.note_delivery(uuid, timestamptz, text, boolean),
    iam.erase_account(uuid, timestamptz, timestamptz),
    iam.redact_account_events(uuid, bigint[]),
    iam.expire_events(text, integer, boolean)
FROM PUBLIC, {{APP_ROLE}};

REVOKE ALL ON FUNCTION iam.account_export(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION iam.account_export(uuid) TO {{APP_ROLE}};

REVOKE ALL ON FUNCTION iam.login_retired(text), iam.register_again(text,text,text,timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION iam.login_retired(text), iam.register_again(text,text,text,timestamptz) TO {{APP_ROLE}};

-- Check effective privileges too. Revoking a direct grant does not remove
-- one inherited from another role. Keep the identifier outside the DO body.
SET LOCAL zolverz.runtime_role = {{APP_ROLE}};
DO $$
DECLARE
    runtime_role text := current_setting('zolverz.runtime_role');
BEGIN
    IF has_table_privilege(runtime_role, 'iam.audit_events', 'DELETE,TRUNCATE,TRIGGER')
       OR has_any_column_privilege(runtime_role, 'iam.audit_events', 'INSERT,UPDATE')
       OR has_function_privilege(runtime_role, 'iam.tg_audit()', 'EXECUTE') THEN
        RAISE EXCEPTION 'Use a runtime role without inherited audit write privileges';
    END IF;
END $$;
