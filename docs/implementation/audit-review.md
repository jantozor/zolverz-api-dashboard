# Selective audit review · December 20, 2026

The original runtime role could insert a synthetic event, edit it and delete it in one rollback-only transaction on the disposable baseline. No pre-existing event was touched. The same role on the revised database has only SELECT on `iam.audit_events`, cannot attach `iam.tg_audit()` and cannot create functions in IAM. Actual insert, update and delete attempts return insufficient privilege. Existing triggers can still record changes. The trigger uses a [fixed search path and restricted execution](https://www.postgresql.org/docs/18/sql-createfunction.html).

Use [01_example_audit.sql](../../db/iam/01_example_audit.sql) as the runtime login in pgAdmin. Check one creation event after the preference changes and an email change marker without the addresses. Review the three denied writes under Messages. Run through ROLLBACK. The runtime can still read history via SQL. Keep its credentials on the trusted backend. API reads continue through the existing team access rule. Generic insert, update and delete handlers returned 403 in both enforcement and report modes in a direct handler check, without HTTP or an identity provider. A database owner can still administer the database. Existing installations require a reviewed migration. Do not initialize a populated database for this change.

## Cost of the example workload

Three interleaved runs per bootstrap on one Docker PostgreSQL server. Each creates a new synthetic account, performs two series of 500 updates and rolls back. Time is the median wall time per series. Bytes sum PostgreSQL's stored size of the event details column, excluding indexes and row metadata.

| Metric | Baseline | Revised |
| --- | ---: | ---: |
| 500 locale changes | 28.083 ms | 15.969 ms |
| 500 verification changes | 62.796 ms | 67.953 ms |
| Events including account creation | 1,001 | 501 |
| Detail bytes | 544,288 | 150,176 |

Preference updates skip auditing. Verification changes cost about 8% more in this run and now retain the verification flag. The result depends on the workload. It is not a production throughput estimate.

## Reproduce the review

PowerShell in the platform root. These commands are specific to the isolated review server with the API db folder mounted at /review and the existing Docker image. Set $qaAdmin and $qaRuntime to its disposable credentials without recording them. The second command recreates the **disposable development** schemas. Keep the two-schema checkout to reproduce the original comparison. The first command requires the old baseline. The five examples passed both before and after the two successful seed runs. The seed contains all 19 Catalog types. The West Shop example matched the 12 links and 17 expected rejections.

```powershell
@'
BEGIN;
INSERT INTO iam.audit_events(action) VALUES ('review.probe') RETURNING id AS probe_id \gset
UPDATE iam.audit_events SET action='review.edited' WHERE id=:probe_id RETURNING action;
DELETE FROM iam.audit_events WHERE id=:probe_id RETURNING action;
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d iamfinaldev -v ON_ERROR_STOP=1

docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'

foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}

@'
import asyncio
from fastapi import HTTPException
import access, db
from routers import tables
from types import SimpleNamespace
async def check():
    db.schema['iam.audit_events'] = {}
    caller=object.__new__(access.Access)
    for mode in ('report','enforce'):
        access.settings.ACCESS_MODE = mode
        for route in [tables.insert_row, tables.update_rows, tables.delete_rows]:
            try:
                await route(SimpleNamespace(table='iam.audit_events'), caller)
            except HTTPException as e:
                assert e.status_code == 403
            else:
                raise AssertionError(route.__name__)
    print('Audit generic writes blocked in both modes')
asyncio.run(check())
'@ | docker run --rm -i --network none -v "${PWD}/zolverz-api-dashboard:/app:ro" -w /app --entrypoint python zolverz-api-dashboard-db-init -B -

foreach ($db in 'iamfinaldev','auditreviewdev','auditreviewdev','iamfinaldev','iamfinaldev','auditreviewdev') {
    Write-Output $db
@'
BEGIN;
CREATE TEMP TABLE bench AS SELECT uuidv7() AS person;
SELECT set_config('iam.actor_id',person::text,true) FROM bench;
INSERT INTO iam.individuals (id,display_name,email) SELECT person,'QA',person||'@example.test' FROM bench;
DO $$
DECLARE p uuid := iam.actor_id(); t timestamptz;
BEGIN
    t := clock_timestamp();
    FOR i IN 1..500 LOOP
        UPDATE iam.individuals SET locale = CASE WHEN i%2=1 THEN 'es' ELSE 'de' END WHERE id=p;
    END LOOP;
    RAISE NOTICE '500 preferences: %',clock_timestamp()-t;
    t := clock_timestamp();
    FOR i IN 1..500 LOOP
        UPDATE iam.individuals SET email_verified = NOT email_verified WHERE id=p;
    END LOOP;
    RAISE NOTICE '500 verification changes: %',clock_timestamp()-t;
END $$;
SELECT count(*) AS events, sum(pg_column_size(details)) AS detail_bytes FROM iam.audit_events WHERE actor_id=iam.actor_id();
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d $db -q -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) {throw $db}
}

docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py

docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py

foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}

docker exec zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1 -c "SELECT privilege_type FROM information_schema.role_table_grants WHERE grantee=current_user AND table_schema='iam' AND table_name='audit_events'; SELECT has_function_privilege(current_user,'iam.tg_audit()','EXECUTE') AS attach,has_schema_privilege(current_user,'iam','CREATE') AS create_iam; SELECT count(DISTINCT type) FROM catalog.elements;"
docker exec zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1 -f /review/catalog/02_example_relationships.sql 2>&1 | Select-String 'Expected rejection|West Shop|ERROR|passed'
```

## Repeatability and access checks

From the same directory on the isolated server, fresh development, development reload and fresh live initialization succeeded in that order. Repeated live initialization refused the existing schemas (exit 1). The field check returned zero missing columns. The access check used synthetic person and key masks. Enforcement mode denied discovery and read access without `all_tables` and permitted both with that bit in the Platform group. Report mode intentionally logs ordinary read refusals and allows them, so use enforcement for real user data. Protected writes are rejected in either mode.

```powershell
foreach ($envName in 'development','development','live','live') {
    docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditguard -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$envName --entrypoint python zolverz-api-dashboard-db-init db_init.py 2>&1 | Select-String 'Loading|successfully|Warning|requires|exist|Error'
    Write-Output "auditguard $envName exit $LASTEXITCODE"
}

@'
WITH fields AS (
   SELECT t.tgrelid::regclass AS target, trim(leading '@' from arg) AS field
   FROM pg_trigger t CROSS JOIN LATERAL
   unnest(string_to_array(encode(t.tgargs,'escape'), E'\\000')) AS a(arg)
   WHERE t.tgfoid='iam.tg_audit()'::regprocedure AND arg <> ''
)
SELECT * FROM fields f WHERE NOT EXISTS (
   SELECT FROM pg_attribute x WHERE x.attrelid=f.target AND x.attname=f.field AND NOT x.attisdropped
);
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1

@'
import asyncio
from fastapi import HTTPException
import access, db
from routers import tables
from types import SimpleNamespace
async def check():
    db.schema['iam.audit_events'] = {}
    from uuid import uuid4
    access._app_group = uuid4()
    access._masks['all_tables'] = 1
    access.settings.ACCESS_MODE = 'enforce'
    for key in (None, 42):
        caller = access.Access(uuid4(), key, access._app_group, 0)
        assert 'iam.audit_events' not in await caller.readable_tables()
        try:
            await caller.scope_for('iam.audit_events')
        except HTTPException as e:
            assert e.status_code == 403
        else:
            raise AssertionError('unauthorized read')
        caller.working_mask = 1
        assert 'iam.audit_events' in await caller.readable_tables()
        assert await caller.scope_for('iam.audit_events') is None
    print('Audit reads require all_tables in enforce mode')
    for mode in ('report','enforce'):
        access.settings.ACCESS_MODE = mode
        for route in [tables.insert_row, tables.update_rows, tables.delete_rows]:
            try:
                await route(SimpleNamespace(table='iam.audit_events'), caller)
            except HTTPException as e:
                assert e.status_code == 403
            else:
                raise AssertionError(route.__name__)
    print('Audit generic writes blocked in both modes')
asyncio.run(check())
'@ | docker run --rm -i --network none -v "${PWD}/zolverz-api-dashboard:/app:ro" -w /app --entrypoint python zolverz-api-dashboard-db-init -B -
```

The following additional rollback check denied attaching the trigger to a temporary table. It found no unexpected column grants or tested private keys in the seeded snapshots.

```powershell
@'
BEGIN;
CREATE TEMP TABLE attach_probe (id uuid);
DO $$
BEGIN
    BEGIN
        CREATE TRIGGER probe AFTER INSERT ON attach_probe
            FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('', 'id');
        RAISE EXCEPTION 'Runtime could attach privileged trigger';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Attach blocked';
    END;
    IF has_table_privilege(current_user,'iam.audit_events','TRUNCATE,TRIGGER,REFERENCES')
       OR has_any_column_privilege(current_user,'iam.audit_events','INSERT,UPDATE') THEN
        RAISE EXCEPTION 'Unexpected privileges';
    END IF;
END $$;
SELECT action, count(*) FROM iam.audit_events GROUP BY action ORDER BY action;
SELECT count(*) AS unsafe_snapshots
FROM iam.audit_events e
CROSS JOIN LATERAL jsonb_each(e.details) x
WHERE x.key IN ('old','new') AND x.value ?| ARRAY['name','description','key','data','display_name','given_name','family_name','email','locale','time_zone','subject','code_hash','key_hash','prefix'];
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d auditreviewdev -v ON_ERROR_STOP=1
```

## Built image

The separate Docker verification image included both bootstrap files and both seed files. Running the packaged initializer and seed without source mounts succeeded on auditguarddev. The five companion files also passed there using the review server's separate mount. Working-tree checks from the same directory found no whitespace errors.

```powershell
docker build -q -t zolverz-audit-review:qa ./zolverz-api-dashboard
if ($LASTEXITCODE -ne 0) {throw 'Build failed'}
docker run --rm --network none --entrypoint sh zolverz-audit-review:qa -c 'find db -type f; grep -F REVOKE db_init.py; grep -F SECURITY db/iam/01_schema_iam.sql | grep DEFINER'
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditguard -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-audit-review:qa db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) { throw "QA failed" }
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=auditguard -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-audit-review:qa db_seed.py
if ($LASTEXITCODE -ne 0) { throw "QA failed" }
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d auditguarddev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
foreach ($repo in '.', 'zolverz-api-dashboard', 'zolverz-vitedash-vite-antd-dashboard-template') {
    Write-Output $repo
    (git -C $repo status --short).Count
    git -C $repo diff --check 2>&1 | Where-Object {$_ -notmatch 'LF will be replaced'}
    Write-Output $LASTEXITCODE
}
$paths = git -C zolverz-api-dashboard ls-files --others --exclude-standard -- db docs
foreach ($path in $paths) {
    Select-String -LiteralPath (Join-Path 'zolverz-api-dashboard' $path) -Pattern '[ \t]+$' | ForEach-Object { Write-Output "$path $($_.LineNumber)" }
}
```
