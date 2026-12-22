# IAM lifecycle and audit revision · December 20, 2026

This earlier record measures the trigger and timezone changes. See [the current review](iam-deleted-review.md) for the updated account example and database. New schemas store only the request time.

## Review the revised schema

Register `zolverz-iam-revision-qa` in [pgAdmin](http://127.0.0.1:5050) as a new server. Use port `5432`, maintenance database `revisiondev`, user `reviewer` and the temporary password from the handoff. This disposable server uses the Docker network and tmpfs. The earlier IAM and Catalog servers still have the earlier schemas. After review, `docker stop zolverz-iam-revision-qa` discards only this instance.

1. Run [the IAM example](../../db/iam/01_example_iam.sql). Section 4 rejects an offset and an unknown zone, verifies the API constraint name and accepts America/New_York.
2. Run [the account example](../../db/iam/01_example_account_lifecycle.sql). Try a later deletion request and cancellation, a combined deactivation and request, automatic cancellation on recovery, prohibited status transitions and management handover.
3. Run [the original Catalog example](../../db/catalog/02_example_catalog.sql). Section 5 compares the audit UUID with the Watch UUID. A deleted item remains identifiable by ID without storing a copy of its name. The final checks inspect old and new snapshots.
4. Run [connected records](../../db/catalog/02_example_relationships.sql) for the open Stage 5B owner review.

These examples roll back when executed completely. Only use synthetic data. The default development and live databases were never targeted.

## Verification

The four examples passed as the runtime role on clean development data, after loading the development seed, and again after reinitialization. A separate live target initialized once and rejected the repeat with exit 1. The redaction probe below returned false for name and email on all three actions, true for both timestamps in individual event history and true for clearing both dates on the active account. Both enums measured four bytes.

Only future snapshots use the new exclusions. Historical data cleanup and permanent erasure remain planned. Business records are retained on account closure by default. The adopting developer supplies the rules for a separate, authorized customer cleanup.

## Reproduce the checks

Run in PowerShell from the platform root after the review instance has been discarded. Use the existing local db-init image for dependencies and generate fresh temporary credentials. Stop on any unexpected failure.

```powershell
$qaAdmin = [guid]::NewGuid().ToString('N')
$qaRuntime = [guid]::NewGuid().ToString('N')
docker run -d --rm --name zolverz-iam-revision-qa --network zolverz --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$qaAdmin -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {throw 'Could not start review server'}
for ($i=0;$i -lt 30;$i++){docker exec zolverz-iam-revision-qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
if ($LASTEXITCODE -ne 0) {throw 'Database unavailable'}
function Test-RevisionExamples {
    foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
        Write-Output $file
        docker exec zolverz-iam-revision-qa psql -X -U reviewer -d revisiondev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
        if ($LASTEXITCODE -ne 0) {throw $file}
    }
}
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=revision -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Init failed'}
Test-RevisionExamples
docker run --rm --network zolverz -e PGPASSWORD=$qaRuntime postgis/postgis:18-3.6 psql -X -h zolverz-iam-revision-qa -U reviewer -d revisiondev -v ON_ERROR_STOP=1 -c "SELECT current_user, current_database(), count(*) FROM catalog.element_links;"
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-iam-revision-qa|zolverz-iam-5a-qa'
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=revision -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py
Test-RevisionExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=revision -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Reload failed'}
Test-RevisionExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=revision -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Live init failed'}
# Expect the repeat to refuse a nonempty target.
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=revision -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 1) {throw 'Check the live guard'}
```

Run the following probe on the disposable server from the same directory.

```powershell
@'
BEGIN;
CREATE TEMP TABLE probe AS SELECT uuidv7() AS person;
INSERT INTO iam.individuals (id,display_name,email) SELECT person,'Probe Name','probe@example.test' FROM probe;
SELECT set_config('iam.actor_id',person::text,true) FROM probe;
INSERT INTO iam.groups (name,main_manager_id) SELECT 'Probe Name private group',person FROM probe;
INSERT INTO catalog.elements (type,key,contact_kind,name,data) VALUES ('contacts','contact_probe','person','Probe Name','{"email":"probe@example.test"}');
SELECT a.status, a.deletion_due_at - a.deletion_requested_at AS wait FROM probe, iam.deactivate_person(person,true) a;
SELECT a.status, a.deletion_requested_at IS NULL AS request_cleared, a.deletion_due_at IS NULL AS due_cleared FROM probe, iam.reactivate_person(person) a;
SELECT action, bool_or(details::text LIKE '%Probe Name%') AS name_logged, bool_or(details::text LIKE '%probe@example.test%') AS email_logged,
       bool_or(details->'new'->>'deletion_requested_at' IS NOT NULL) AS request_logged,
       bool_or(details->'new'->>'deletion_due_at' IS NOT NULL) AS due_logged
FROM iam.audit_events JOIN probe ON actor_id = person
WHERE action IN ('groups.insert','elements.insert','individuals.update') GROUP BY action;
SELECT pg_column_size('active'::iam.record_status) AS group_bytes, pg_column_size('active'::iam.person_status) AS person_bytes;
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -q -U reviewer -d revisiondev -v ON_ERROR_STOP=1
```

## Lifecycle timing

A separate PostgreSQL 18 Docker server with networking disabled compared the original schema, a snapshot with only the lifecycle split and the final schema. The original snapshots were captured before each edit, outside the repositories. To reproduce a historical comparison, supply those two revisions as `/tmp/initial.sql` and `/tmp/split.sql` inside the disposable container. The final schema alone can be measured with the current checkout.

Each batch inserts synthetic people and times three sequences on one account without managed groups. The request sequence includes a retry. The combined sequence deactivates with a deletion request and then recovers. Each time is the median of seven batch averages. These local runs measure database work in a transaction. They exclude authentication, network calls and client latency. Host load varied and some of the long runs overlapped.

| Run | Insert one person | Deactivate + recover | Request + retry + cancel | Combined request + recover |
| --- | ---: | ---: | ---: | ---: |
| Original, 600 iterations | 8.189 ms | 16.967 ms | 25.440 ms | 18.971 ms |
| Split only, 600 iterations | 8.800 ms | 16.739 ms | 26.670 ms | 17.827 ms |
| Final, 600 iterations | 11.711 ms | 0.308 ms | 1.095 ms | 1.949 ms |
| Original, alternating 20 iterations | 5.793 ms | 12.256 ms | 17.216 ms | 12.641 ms |
| Final, alternating 20 iterations | 5.953 ms | 0.277 ms | 0.174 ms | 0.160 ms |

For a closer comparison after concurrent work ended, the last two rows alternate original and final schemas within the same connection. New accounts still validate the zone. Their median was slightly higher in that run and the individual samples overlapped. There is no demonstrated insert speedup.

The large change on updates comes from skipping the expensive timezone lookup. The lifecycle split alone did not establish a general speed improvement. A separate diagnostic without the old timezone constraint showed small, mixed differences across paths. Only disposable data was used for that diagnostic. The final schema still validates timezone input.

The following PowerShell reproduces the final timings from the platform root. For the comparison we also copied the original and intermediate schemas with `docker exec $qa cp /review/iam/01_schema_iam.sql /tmp/initial.sql` and `docker exec $qa cp /review/iam/01_schema_iam.sql /tmp/split.sql` at their respective checkpoints. The two runs used separate databases in that same container.

```powershell
$qa = docker run --rm -d --network none --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$([guid]::NewGuid().ToString('N')) -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {throw 'Could not start disposable database'}
    for ($i=0;$i -lt 40;$i++){docker exec $qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
try {
    docker exec $qa createdb -U postgres review
    $batch = @'
DO $$
DECLARE
    t timestamptz;
    p uuid;
    ins numeric;
    trans numeric;
    retry numeric;
    combined numeric;
    n int := 600;
BEGIN
    t := clock_timestamp();
    INSERT INTO iam.individuals (display_name,email)
    SELECT 'Timing', i || '@example.test' FROM generate_series(1, n) i;
    ins := extract(epoch FROM clock_timestamp()-t)*1e6/n;
    SELECT id INTO p FROM iam.individuals WHERE email = '1@example.test';
    t := clock_timestamp();
    FOR i IN 1..n LOOP
        PERFORM iam.deactivate_person(p,false);
        PERFORM iam.reactivate_person(p);
    END LOOP;
    trans := extract(epoch FROM clock_timestamp()-t)*1e6/n;
    PERFORM iam.deactivate_person(p,false);
    t := clock_timestamp();
    FOR i IN 1..n LOOP
        PERFORM iam.set_deletion_request(p,true);
        PERFORM iam.set_deletion_request(p,true);
        PERFORM iam.set_deletion_request(p,false);
    END LOOP;
    retry := extract(epoch FROM clock_timestamp()-t)*1e6/n;
    PERFORM iam.reactivate_person(p);
    t := clock_timestamp();
    FOR i IN 1..n LOOP
        PERFORM iam.deactivate_person(p,true);
        PERFORM iam.reactivate_person(p);
    END LOOP;
    combined := extract(epoch FROM clock_timestamp()-t)*1e6/n;
    INSERT INTO timings VALUES (current_setting('qa.variant'),ins,trans,retry,combined);
END $$;
'@
    $setup = @'
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS ltree;
CREATE TEMP TABLE timings (variant text, new_person numeric, deactivate_recover numeric, request_retry_cancel numeric, combined_recover numeric);
\o /dev/null
'@
    $summary = @'
\o
SELECT variant, count(*), round(percentile_cont(.5) WITHIN GROUP (ORDER BY new_person)::numeric,1) AS insert_us, round(percentile_cont(.5) WITHIN GROUP (ORDER BY deactivate_recover)::numeric,1) AS recover_us, round(percentile_cont(.5) WITHIN GROUP (ORDER BY request_retry_cancel)::numeric,1) AS retry_us, round(percentile_cont(.5) WITHIN GROUP (ORDER BY combined_recover)::numeric,1) AS combined_us FROM timings GROUP BY variant;
TABLE timings;
'@
    function Measure-LifecycleRuns($database, $variants) {
        $runs = foreach ($variant in $variants) {
            $file = switch ($variant) {
                'baseline' { '/tmp/initial.sql' }
                'split' { '/tmp/split.sql' }
                'final' { '/review/iam/01_schema_iam.sql' }
            }
            "SET qa.variant = '$variant';"
            "\i $file"
            $batch
        }
        @($setup; $runs; $summary) | docker exec -i $qa psql -X -q -U postgres -d $database -v ON_ERROR_STOP=1
    }
    # Requires both historical inputs inside this container.
    # Measure-LifecycleRuns postgres (@('baseline','split','split','baseline') * 3 + @('baseline','split'))
    Measure-LifecycleRuns review (@('final') * 7)
    # For the alternating check with the original input available, uncomment both lines.
    # $batch = $batch.Replace('n int := 600', 'n int := 20')
    # Measure-LifecycleRuns review (@('baseline','final','final','baseline') * 3 + @('baseline','final'))
} finally {
    docker stop -t 3 $qa
}
```
