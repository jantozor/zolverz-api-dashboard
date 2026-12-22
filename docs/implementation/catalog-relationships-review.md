# Steps 03–04 · Catalog relationships review

## Open the example

In [pgAdmin](http://127.0.0.1:5050), register a separate server named **Catalog 5B**. Use host `zolverz-catalog-5b-qa`, port `5432`, maintenance database `catalogqadev`, username `reviewer` and the temporary password provided in the handoff. The Docker network carries the connection. No host database port is published. Only use synthetic data here.

Open [02_example_relationships.sql](../../db/catalog/02_example_relationships.sql) in Query Tool. [Section-by-section instructions](../../db/README.md#review-catalog-relationships-in-pgadmin) · [Ownership and link rules](../../db/catalog/README.md). Please review whether keys should be unique within an owner, whether to prohibit all mixed-owner links and whether the one-target rules fit the platform. This example allows several invoices to refer to the same order. Each invoice can point to one order.

Leave the server running for the review. Afterward the owner can discard only this temporary instance with `docker stop zolverz-catalog-5b-qa`. It uses tmpfs and auto-removal. The earlier IAM server and Compose volumes are independent.

## Docker verification on December 20, 2026

| Check | Result |
| --- | --- |
| First development initialization and development reloads | Passed using the local db-init image and read-only mounts from this checkout. |
| Isolated live target `catalogqa` | First run passed. Second exited 1 with `Application schemas already exist. db-init requires an empty target.` |
| IAM, lifecycle, original Catalog and connected records | All four files passed as the runtime role on clean and seeded development data. Each rolled back. |
| Connected example | 14 elements, 13 links including message sender and conversation, one translation and 27 insert audit events for elements and links. All 17 expected failures were caught. Deleting the project removed four links and its translation. The other 13 elements and nine links survived. |
| Development seed twice | 17 rows of 17 types after both runs. The new types are exercised in the companion. Demo fixtures come later. |
| Final development reload and example | 21 enum values and zero elements and links after rollback. A separate container connected by hostname and password as `reviewer`. |
| Index eligibility | With sequential scans disabled, EXPLAIN found the owner, owner/type and reverse link indexes. This checks available paths only. No throughput benchmark was run. |

## Reproduce in isolation

Run from the platform root in PowerShell with Docker, the existing `zolverz` network and local `zolverz-api-dashboard-db-init` image. Use only after the previous temporary server has been discarded. Stop if the new container fails to start. Passwords below are regenerated for each new server. No first-admin code is needed.

```powershell
$qaAdmin = [guid]::NewGuid().ToString('N')
$qaRuntime = [guid]::NewGuid().ToString('N')
docker run -d --rm --name zolverz-catalog-5b-qa --network zolverz --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$qaAdmin -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {exit 1}
for ($i=0;$i -lt 30;$i++){docker exec zolverz-catalog-5b-qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
if ($LASTEXITCODE -ne 0) {throw 'Review server unavailable'}

function Initialize-CatalogReviewDev {
    docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-catalog-5b-qa -e PG_DATABASE=catalogqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
    if ($LASTEXITCODE -ne 0) {throw 'Development init failed'}
}
function Test-CatalogReviewExamples {
    foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql') {
        Write-Output $file
        docker exec zolverz-catalog-5b-qa psql -X -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
        if ($LASTEXITCODE -ne 0) {throw $file}
    }
}
Initialize-CatalogReviewDev
Test-CatalogReviewExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-catalog-5b-qa -e PG_DATABASE=catalogqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_seed.py:/app/db_seed.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-catalog-5b-qa -e PG_DATABASE=catalogqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_seed.py
docker exec zolverz-catalog-5b-qa psql -X -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -c "SELECT cardinality(enum_range(NULL::catalog.element_type)) AS types, count(*) AS elements, count(DISTINCT type) AS used, (SELECT count(*) FROM catalog.element_links) AS links FROM catalog.elements;"
Test-CatalogReviewExamples
Initialize-CatalogReviewDev
Test-CatalogReviewExamples
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-catalog-5b-qa -e PG_DATABASE=catalogqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw 'Live init failed'}
# Expect the empty-target refusal on the repeat.
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-catalog-5b-qa -e PG_DATABASE=catalogqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 1) {throw 'Check the live guard'}
docker exec zolverz-catalog-5b-qa psql -X -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -f /review/catalog/02_example_relationships.sql
docker exec zolverz-catalog-5b-qa psql -X -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -c "SELECT cardinality(enum_range(NULL::catalog.element_type)) AS types, count(*) AS elements, count(DISTINCT type) AS used, (SELECT count(*) FROM catalog.element_links) AS links FROM catalog.elements;"
docker run --rm --network zolverz -e PGPASSWORD=$qaRuntime postgis/postgis:18-3.6 psql -X -h zolverz-catalog-5b-qa -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -c "SELECT current_user, current_database(), count(*) FROM catalog.element_links;"
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-catalog-5b-qa|zolverz-iam-5a-qa'
docker inspect --format '{{range .Mounts}}{{.Type}} {{.Destination}}{{println}}{{end}}' zolverz-catalog-5b-qa
docker exec zolverz-catalog-5b-qa psql -X -U reviewer -d catalogqadev -v ON_ERROR_STOP=1 -c "BEGIN; SET LOCAL enable_seqscan = off; EXPLAIN SELECT id FROM catalog.elements WHERE group_id IS NULL AND type = 'projects' ORDER BY id LIMIT 20; EXPLAIN SELECT id FROM catalog.elements WHERE group_id = '00000000-0000-0000-0000-000000000001' ORDER BY id LIMIT 20; EXPLAIN SELECT source_id FROM catalog.element_links WHERE target_id = '00000000-0000-0000-0000-000000000001'; ROLLBACK;"
```

The SQL review is independent of the dashboard, external authentication and API authorization tests. Those paths were outside this step.
