# From site inspection to API contract

This worked design is for a project adopting the API. The construction schema and endpoints below are proposed additions. For the existing runnable example use [Catalog](../db/README.md).

## Recover initial access

Follow [first setup](../README.md) with the intended environment selected. Each initialized database gets its own single-use Platform Team Manager invitation valid for seven days. Redeem privately with the intended signed-in person. A seed person has no Auth0 password.

If another authorized manager can issue the invitation, use the normal group controls. Otherwise the authorized operator can recover development access in a private pgAdmin Query Tool session. Check the target against `PG_DATABASE` plus `dev`. Never rerun initialization for invitation recovery.

```sql
SELECT current_database(), current_user;
SELECT id, created_at, expires_at, uses, max_uses, revoked_at
FROM iam.group_codes
WHERE group_id = iam.system_group_id()
  AND role_id = iam.system_role('team_manager')
ORDER BY created_at DESC;
```

An expired or exhausted invitation cannot be used. For a lost, still-valid invitation, identify its specific row, replace `123` in `SELECT * FROM iam.revoke_group_code(123);` and confirm revocation. Investigate unexpected uses before granting more access. After confirming the development target, issue one replacement. Change the guard only to your verified development name.

```sql
BEGIN;
DO $$
BEGIN
    IF current_database() <> 'zolverz_apidev' THEN
        RAISE EXCEPTION 'Check the development target';
    END IF;
END $$;
SELECT code_id, code, expires_at FROM iam.create_group_code(
    p_group => iam.system_group_id(), p_purpose => 'member',
    p_role => iam.system_role('team_manager'), p_max_uses => 1,
    p_valid => interval '7 days');
COMMIT;
```

Deliver the code privately. Confirm the recipient's membership and one use in the same database. Keep codes out of tickets, screenshots and handoffs. Live recovery requires the operator's separate access procedure.

## Decide ownership before writing SQL

Each site is an IAM group. An inspection belongs to exactly one site. A company can reuse inspection codes across sites. The title is user content. The UI translates fixed state labels. Keep site membership in IAM, reusable product descriptions in Catalog and billing in Sales. A dedicated inspection table makes the unique code and closing invariant enforceable without parsing JSON.

## Prepare a database review

Create `db/construction/04_schema_construction.sql`. Append its path after Sales in `SCHEMA_FILES` in [db_init.py](../db_init.py). Only register the schema. Keep the example and grants in their appropriate files. The following bootstrap fragment assumes an approved fresh development reload. For a populated installation prepare a reviewed migration separately.

```sql
CREATE SCHEMA IF NOT EXISTS construction;
DROP TABLE IF EXISTS construction.inspections;
CREATE TABLE construction.inspections (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    group_id uuid NOT NULL REFERENCES iam.groups(id) ON DELETE RESTRICT,
    code varchar(40) NOT NULL CHECK (btrim(code) <> ''),
    title varchar(200) NOT NULL CHECK (btrim(title) <> ''),
    status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','closed')),
    closed_at timestamptz,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (group_id, code),
    CHECK ((status = 'closed') = (closed_at IS NOT NULL))
);
CREATE INDEX inspections_site_page ON construction.inspections(group_id, id);
CREATE TRIGGER stamp BEFORE UPDATE ON construction.inspections
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();
CREATE TRIGGER history AFTER INSERT OR UPDATE OR DELETE ON construction.inspections
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id','id','group_id','status','@title');

GRANT USAGE ON SCHEMA construction TO {{APP_ROLE}};
GRANT SELECT, INSERT (group_id, code, title), UPDATE (status, closed_at)
    ON construction.inspections TO {{APP_ROLE}};
```

The bootstrap substitutes the quoted runtime role. Keep schema privileges here. The history projection captures identifiers, status and a title-change marker. Keep title text out of snapshots. Decide business retention, export and erasure before collecting real data. Follow [schema ordering and audit review](../db/README.md) for additional functions and translations.

Create `db/construction/04_example_construction.sql` beside the schema. Use the existing development login. This example requires one non-Platform test site. Select the intended test site explicitly if several exist.

```sql
BEGIN;
CREATE TEMP TABLE review_site ON COMMIT DROP AS
SELECT id FROM iam.groups WHERE id <> iam.system_group_id() AND status = 'active'
ORDER BY id LIMIT 1;

INSERT INTO construction.inspections(group_id, code, title)
VALUES ((SELECT id FROM review_site), 'REVIEW-01', 'Check scaffold ties')
RETURNING code, status, closed_at;
-- | code      | status | closed_at |
-- | REVIEW-01 | open   | NULL      |

UPDATE construction.inspections SET status = 'closed', closed_at = now()
WHERE group_id = (SELECT id FROM review_site) AND code = 'REVIEW-01'
  AND status = 'open'
RETURNING code, status, closed_at IS NOT NULL AS stamped;
-- | code      | status | stamped |
-- | REVIEW-01 | closed | t       |

-- Inspect the row and its two audit events in this session before finishing.
ROLLBACK;
```

Stop on an insert error and roll back. In the companion example also exercise duplicate code in one site, reuse across sites, unknown group, invalid closing timestamp and a repeat close affecting zero rows. Isolate expected failures with savepoints. Inspect actor and group, confirm the title is absent from history and verify rollback removes both rows and events. Obtain owner approval in pgAdmin before starting Python.

## Hand off to the backend

Record this matrix beside the SQL. Use POST under `/api/construction/inspections` with JSON and `X-Group-Id`. Return `RowsResponse.of(rows)` using the approved projection of `id, code, title, status, closed_at`.

| Path and operation ID | Input | Decision |
| --- | --- | --- |
| `/list` · `list_inspections` | Optional UUID cursor, limit 1–100 | Require read, filter by working group, order by ID after cursor |
| `/create` · `create_inspection` | Trimmed code and title | Require write, derive group server-side and use open defaults |
| `/close` · `close_inspection` | Inspection UUID | Require write in the owning site and close once |

Define explicit models in `schemas.py` and export imported types. Register `routers/construction.py` in `main.py`. Use [the existing route patterns](backend.md) for caller injection and error handling. Bind the ID and `caller.working_group` in the same query. Never accept ownership, status or timestamps from a create body. For closing, after `await caller.require("write")` use `db.transaction(caller)` and pass its connection to `db.fetch_json` with bound arguments.

```sql
UPDATE construction.inspections SET status = 'closed', closed_at = now()
WHERE id = $1 AND group_id = $2 AND status = 'open'
RETURNING id, code, title, status, closed_at;
```

An empty result reveals no other site's row. Use a consistent missing-or-unavailable response. For generic reads add `"construction.inspections": _READ` to `TABLE_RULES` in `access.py` only if all exposed columns are approved. Include the table in `PROTECTED_TABLES` for dedicated writes. Generic controls do not replace route checks. For a future paid export register a [feature](subscriptions.md) and call `await caller.require_feature("inspection_export", "read")` only after registration. Test entitled and unentitled callers with and without read. An entitlement alone grants no row access.

Verify the OpenAPI contract and allowed and refused requests for people and API keys in development. Check wrong-site IDs, repeated close, generic reads, unchanged denied rows and actor/key attribution. Add the `mcp` tag only for approved operations and verify the same outcomes through MCP. Record sample responses without secrets, role matrix and outstanding decisions. Stop for API review before building the page.
