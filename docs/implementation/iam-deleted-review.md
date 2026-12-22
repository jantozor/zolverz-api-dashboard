# IAM review · Deleted status and request time

## Owner review in pgAdmin

In [pgAdmin](http://127.0.0.1:5050), refresh **Databases** on `zolverz-iam-revision-qa` and open **iamfinaldev** with the existing `reviewer` login. Use the existing server connection on port 5432. The earlier `revisiondev` database still has the previous schema. The same temporary server hosts both databases. Stopping it discards both.

1. Open [01_example_account_lifecycle.sql](../../db/iam/01_example_account_lifecycle.sql) in Query Tool. Run the entire file for the pass notice and rollback. For individual grids, run the numbered sections in order in the same tab.
2. In section 4, expect `full_wait = t`. Cancellation returns two null dates while the status remains deactivated. The request time alone is stored, including in the audit history.
3. Section 5 verifies recovery with an outstanding request. In section 7, inspect the preview of a retained UUID, empty name fields and email, false verification, locale `de`, timezone `Europe/Berlin` and no pending request. It uses a temporary table. All real accounts remain intact.
4. Review the [connected Catalog example](../../db/catalog/02_example_relationships.sql) in the same database. Confirm owner-scoped keys, links limited to one owner and [single-target relationships](../../db/catalog/README.md#directed-links) before Step 05.

Step 07 will implement the actual erasure transaction. Until then ordinary account changes cannot set `deleted`. The current bootstrap is for new installations. Existing installations require a versioned migration.

## Checks on December 20, 2026

All four examples passed as the ordinary role in freshly initialized, seeded and reloaded development data. The separate live target initialized once and rejected a second run with exit 1. Both Europe/Berlin daylight-saving boundaries gave 720 hours. The deadline column was absent and EXPLAIN with sequential scans disabled found `ix_individuals_deletion`. This demonstrates index eligibility only. The terminal-state fixture in a separate container rejected direct restoration, self-service recovery and editing. Its effective permission mask was zero.

### Docker commands

Ran from the parent platform root in PowerShell. These are verification commands, not startup instructions. The earlier [Docker review record](iam-revision-review.md) describes the disposable server and the temporary variables `$qaAdmin` and `$qaRuntime`. Use a fresh disposable instance for reproduction with those credentials. Check that the names below are unused before starting. Never reload an existing review target.

```powershell
docker exec zolverz-iam-revision-qa psql -X -U postgres -At -c "SELECT datname FROM pg_database WHERE datname IN ('iamfinaldev','iamfinal');"
# Only proceed when the preceding query returns no rows.
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=iamfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Init failed'}
function Test-AccountExamples {
    foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
        Write-Output $file
        docker exec zolverz-iam-revision-qa psql -X -U reviewer -d iamfinaldev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
        if ($LASTEXITCODE -ne 0) {throw $file}
    }
}
Test-AccountExamples
docker run --rm --network zolverz -e PGPASSWORD=$qaRuntime postgis/postgis:18-3.6 psql -X -h zolverz-iam-revision-qa -U reviewer -d iamfinaldev -v ON_ERROR_STOP=1 -c "SELECT current_user, current_database(), count(*) FROM catalog.element_links;"
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-iam-revision-qa|zolverz-iam-5a-qa'
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=iamfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py
if ($LASTEXITCODE -ne 0) {throw 'Seed failed'}
Test-AccountExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=iamfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Reload failed'}
Test-AccountExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=iamfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Live init failed'}
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=iamfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 1) {throw 'Check the live guard'}
@'
BEGIN;
SET LOCAL TIME ZONE 'Europe/Berlin';
SELECT enum_range(NULL::iam.person_status), enum_range(NULL::iam.record_status);
SELECT count(*) AS stored_deadlines FROM information_schema.columns
WHERE table_schema='iam' AND table_name='individuals' AND column_name='deletion_due_at';
SELECT d, d + iam.deletion_wait() AS due_at,
       extract(epoch FROM ((d + iam.deletion_wait()) - d))/3600 AS hours
FROM (VALUES ('2026-03-20 12:00'::timestamptz), ('2026-10-20 12:00'::timestamptz)) t(d);
SET LOCAL enable_seqscan = off;
EXPLAIN SELECT id FROM iam.individuals
WHERE status = 'deactivated' AND deletion_requested_at <= now() - iam.deletion_wait()
ORDER BY deletion_requested_at, id LIMIT 50;
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d iamfinaldev -v ON_ERROR_STOP=1
```

### Terminal-state fixture

This test only loads a fictional pre-existing deleted row while building a disposable schema in a separate container without networking. The checked-in schema remains read-only. The first attempts required corrections to Windows line endings in the shell input and the fixture marker. This final command passed.

```powershell
$qa = docker run --rm -d --network none --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$([guid]::NewGuid().ToString('N')) -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {throw 'Could not start disposable database'}
try {
    for ($i=0;$i -lt 40;$i++){docker exec $qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
@'
set -eu
cat > /tmp/erased.sql <<'SQL'
INSERT INTO iam.individuals (display_name, given_name, family_name, email, status, locale)
VALUES ('', '', '', '', 'deleted', 'de');
SQL
sed '/^-- TRIGGERS/r /tmp/erased.sql' /review/iam/01_schema_iam.sql > /tmp/fixture.sql
psql -X -U postgres -q -v ON_ERROR_STOP=1 <<'SQL'
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS ltree;
\i /tmp/fixture.sql
DO $$
DECLARE
    p uuid;
BEGIN
    SELECT id INTO STRICT p FROM iam.individuals WHERE status = 'deleted';
    BEGIN
        UPDATE iam.individuals SET status = 'active', display_name = 'New', email = 'new@example.test' WHERE id = p;
        RAISE EXCEPTION 'Restored a deleted account';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        PERFORM iam.reactivate_person(p);
        RAISE EXCEPTION 'Reactivated a deleted account';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        UPDATE iam.individuals SET locale = 'en' WHERE id = p;
        RAISE EXCEPTION 'Edited a deleted account';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    IF iam.effective_mask(p, iam.system_group_id()) IS DISTINCT FROM 0 THEN
        RAISE EXCEPTION 'Deleted account has permissions';
    END IF;
END $$;
SELECT status, locale, time_zone FROM iam.individuals WHERE status = 'deleted';
SQL
'@ | docker exec -i $qa sh -c 'tr -d "\r" | sh'
    if ($LASTEXITCODE -ne 0) {throw 'Failed terminal-state check'}
} finally {docker stop -t 3 $qa}
```
