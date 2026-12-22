# December 21 · Verification through Step 21

**Historical results before B1.** The commands below refer to the previous database layout. For the new layout use the [IAM example](../../db/iam/01_example_privacy.sql), [Catalog example](../../db/catalog/02_example_privacy.sql) and [worker grants](../account-sales.md#scheduled-maintenance). Verification of B1 is pending.

PowerShell from the platform root unless noted. Docker uses the normal development stack. Preserve the running database and all local edits.

## IAM consolidation

An automatic approval review rejected the full twice-loaded bootstrap rehearsal because the script contains DROP TABLE statements against existing development data. No bootstrap was run. Applied only the additive changes below to the Step 07 database. Ran the companion example and role checks. Fixed a same-statement retry check and a dollar-quote typo, then reran. The final privacy, lifecycle, audit and role checks passed. The example rolled back. Counts were 1 individual, 12 audit events and zero receipts and retired subjects.

```powershell
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$iam = (Get-Content -Raw zolverz-api-dashboard/db/iam/01_schema_iam.sql).Replace('{{APP_ROLE}}','zolverzapi')
$functions = $iam.Substring($iam.IndexOf('-- Only the trusted backend calls'), $iam.IndexOf('-- DATABASE PRIVILEGES') - $iam.IndexOf('-- Only the trusted backend calls'))
$grants = $iam.Substring($iam.IndexOf('REVOKE ALL ON iam.erasures'), $iam.IndexOf('-- Check effective privileges') - $iam.IndexOf('REVOKE ALL ON iam.erasures'))
if (($functions + $grants) -match '(?im)^\s*(DROP|TRUNCATE|COMMIT)\b') {throw 'Expected additive functions and grants'}
$change = @'
BEGIN;
DO $$ BEGIN IF current_database() <> 'zolverz_apidev' THEN RAISE EXCEPTION 'Development only'; END IF; END $$;
ALTER TABLE iam.auth_identities ADD COLUMN IF NOT EXISTS valid_from timestamptz;
ALTER TABLE iam.retired_logins ADD COLUMN IF NOT EXISTS retired_at timestamptz NOT NULL DEFAULT clock_timestamp();
-- No recipient addresses or mail bodies in retry state.
CREATE TABLE IF NOT EXISTS iam.deletion_delivery (
    individual_id uuid PRIMARY KEY REFERENCES iam.individuals,
    requested_at timestamptz NOT NULL,
    attempts integer NOT NULL DEFAULT 0,
    last_attempt_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    accepted_at timestamptz
);


'@
"$change`n$functions`n$grants`nCOMMIT;" | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
$OutputEncoding = [Text.UTF8Encoding]::new($false)
Get-Content -Raw zolverz-api-dashboard/db/iam/01_example_privacy.sql | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
$OutputEncoding = [Text.UTF8Encoding]::new($false)
@'
BEGIN;
DO $$
DECLARE p uuid;
BEGIN
    IF has_schema_privilege(current_user, 'privacy', 'USAGE')
       OR has_table_privilege(current_user, 'iam.erasures', 'INSERT,SELECT')
       OR has_table_privilege(current_user, 'iam.retired_logins', 'SELECT,DELETE')
       OR EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'privacy'::regnamespace
                  AND has_function_privilege(current_user, oid, 'EXECUTE')) THEN
        RAISE EXCEPTION 'Runtime privilege leak';
    END IF;
    p := iam.provision_login('test|' || uuidv7(), uuidv7() || '@example.test', true);
    IF iam.account_export(p) IS NULL THEN RAISE EXCEPTION 'No export'; END IF;
    BEGIN
        PERFORM privacy.erase_account(p, now(), now());
        RAISE EXCEPTION 'Runtime erased an account';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Worker access denied as expected'; END;
END $$;
ROLLBACK;
'@ | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev
if ($LASTEXITCODE) {throw 'runtime check failed'}
foreach ($file in '01_example_account_lifecycle','01_example_audit') {
    Get-Content -Raw "zolverz-api-dashboard/db/iam/$file.sql" | docker exec -i postgres-db psql -qX -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev -o /dev/null
    if ($LASTEXITCODE) {throw $file}
}
docker exec postgres-db psql -X -U admin -d zolverz_apidev -Atc "select (select count(*) from iam.individuals),(select count(*) from iam.audit_events),(select count(*) from iam.erasures),(select count(*) from iam.retired_logins)"
docker compose ps --status running --services
```

## Account, Sales and Catalog integration

From the same platform root in PowerShell. Added only the approved correction bit to the development manager masks and installed a narrowly scoped cleanup operation. Verified selected audit events against Watch and TV. Existing runtime lacked access to protected tables. Both Compose launchers expose mailpit in the mail profile. Development subscriptions, lifecycle and commerce tests passed and rolled back. api-dev was rebuilt and healthy. All five standard services remained up.

```powershell
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$catalog = (Get-Content -Raw zolverz-api-dashboard/db/catalog/02_schema_catalog.sql).Replace('{{APP_ROLE}}','zolverzapi')
$handler = $catalog.Substring($catalog.IndexOf('-- Maintenance login only'), $catalog.IndexOf('-- DATABASE PRIVILEGES') - $catalog.IndexOf('-- Maintenance login only'))
$change = @'
BEGIN;
DO $$ BEGIN IF current_database() <> 'zolverz_apidev' THEN RAISE EXCEPTION 'Development only'; END IF; END $$;
INSERT INTO iam.permissions(bit_index,key,description) VALUES
(14,'correct_documents','Correct wording on an issued order or invoice') ON CONFLICT (key) DO NOTHING;
UPDATE iam.roles SET permissions=permissions | iam.permission_mask('correct_documents'),
subgroup_permissions=CASE WHEN key='manager' THEN subgroup_permissions
ELSE subgroup_permissions | iam.permission_mask('correct_documents') END
WHERE group_id IS NULL AND key IN ('manager','main_manager','team_manager');
'@
"$change`n$handler`nCOMMIT;" | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
@'
BEGIN;
DO $$
DECLARE
    person uuid := uuidv7();
    grp uuid;
    watch uuid;
    tv uuid;
    ev bigint;
    bad bigint;
BEGIN
    INSERT INTO iam.individuals (id,display_name,email) VALUES(person,'Test',person||'@example.test');
    INSERT INTO iam.groups(name,main_manager_id) VALUES('Shop',person) RETURNING id INTO grp;
    INSERT INTO catalog.items(group_id,name) VALUES(grp,'Watch') RETURNING id INTO watch;
    INSERT INTO catalog.items(group_id,name) VALUES(grp,'TV') RETURNING id INTO tv;
    SELECT id INTO ev FROM iam.audit_events WHERE group_id=grp AND details #>> '{new,id}'=watch::text;
    SELECT id INTO bad FROM iam.audit_events WHERE group_id=grp AND details #>> '{new,id}'=tv::text;
    BEGIN
        PERFORM privacy.erase_item(grp,watch,ARRAY[bad],person);
        RAISE EXCEPTION 'Unrelated event accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    IF NOT privacy.erase_item(grp,watch,ARRAY[ev],person) THEN RAISE EXCEPTION 'Cleanup skipped'; END IF;
    IF NOT EXISTS (SELECT FROM catalog.items WHERE id=tv) OR
       NOT EXISTS (SELECT FROM iam.audit_events WHERE id=ev AND details='{"redacted":true}') OR
       NOT EXISTS (SELECT FROM iam.audit_events WHERE id=bad AND details #>> '{new,id}'=tv::text) THEN
        RAISE EXCEPTION 'Scope check failed';
    END IF;
    RAISE NOTICE 'Item cleanup passed';
END $$;
ROLLBACK;
'@ | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
docker compose run --build --rm api-test
if ($LASTEXITCODE) {throw 'Docker check failed'}
docker compose run --rm api-test python -m tests.lifecycle
if ($LASTEXITCODE) {throw 'Docker check failed'}
docker compose run --rm api-test python -m tests.commerce
if ($LASTEXITCODE) {throw 'Docker check failed'}
docker compose up -d --build --no-deps --wait api-dev
if ($LASTEXITCODE) {throw 'Docker check failed'}
docker compose ps --status running --services
docker compose --profile mail config --services
Set-Location -LiteralPath zolverz-api-dashboard
docker compose --profile mail config --services
```

The Python checks replace external JWT verification. They use the actual IAM and Sales database logic. SMTP accepted delivery was simulated. The restricted worker login is optional and was not provisioned. Real Auth0, SMTP, timed execution and simultaneous sessions remain unverified. No live writes. The running live service retains its earlier image and schema.

## Steps 16–17

From the platform root, all passed on development.

```powershell
docker compose run --build --rm -e CHECK=1 db-seed db_vitedash.py
docker compose run --rm db-seed db_vitedash.py
docker compose run --rm db-seed db_vitedash.py
Get-Content -Raw zolverz-api-dashboard/db/seed/03_example_vitedash.sql | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev
docker compose run --build --rm api-test
```

Rehearsal rolled back. The installer committed once and preserved edits on repeat. Runtime SQL confirmed ORD-1048, Ava Martinez, AUD-1001, USD 349, five invoices including two settled, 16 documents, 21 linked messages, 16 folder memberships and 10 linked tasks. The subscription suite still passes with these offers.
