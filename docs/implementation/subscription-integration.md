# Step 06 · Subscription API and dashboard review

December 20, 2026. The owner requested both integrations after SQL approval. [Contract](../subscriptions.md) · [SQL results](subscription-review.md) · [API verification](../../tests/subscriptions.py).

## Results

The commands below used the platform root in PowerShell. Use only a **fresh disposable server** for repeats. The live bootstrap refuses a nonempty target. The development command rebuilds the test schema. The test inserts permanent synthetic records into its test target and expects a fresh database. Never reuse the review database for it. Supply the two isolated QA credentials privately as `$qaRuntime` and `$qaAdmin`. Only the initializer needs the admin password.

Development and live passed the FastAPI tests with PostgreSQL, IAM and enforcement enabled. Both covered health, route and MCP discovery, execution of the capability adapter, raw table read denials, scoped CSV, inherited membership, key restrictions, duplicate grant, payment and checkout checks, Personal monthly and Company annual activation, cancellation, contiguous renewals, protected contacts and safe audit attribution. Development rejected generic subscription inserts. Live omitted all three generic write routes. The added first-login and team-manager code redemption check passed on the final development rerun. JWT and userinfo were simulated in the test process. External Auth0 and the MCP HTTP transport were not exercised. TestClient emitted a dependency deprecation warning.

```powershell
docker build -q -t zolverz-sub-api:qa ./zolverz-api-dashboard
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live zolverz-sub-api:qa python db_init.py | Select-String 'Loading|successfully'
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e ACCESS_MODE=enforce -e APP_ENV=live -v "${PWD}/zolverz-api-dashboard:/app:ro" zolverz-sub-api:qa python -m tests.subscriptions
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development zolverz-sub-api:qa python db_init.py | Select-String 'Loading|successfully'
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e ACCESS_MODE=enforce -e APP_ENV=development -v "${PWD}/zolverz-api-dashboard:/app:ro" zolverz-sub-api:qa python -m tests.subscriptions
```

## Owner review instance

Read-only checks showed that the normal platform databases have neither Sales nor group ownership on Catalog elements. They were left untouched. A fresh database named `pricingreviewdev` on the existing isolated QA server was initialized once using the live empty-target guard, then opened by a development API with the prefix `pricingreview`. No application seeds. The only role code for this review can be retrieved privately by the owner from the initializer log. Never paste the value into a handoff. The API reads the existing Auth0 environment and uses a separate port. Both services reported healthy, the browser route returned HTTP 200, CORS allowed the local origin, OpenAPI listed nine subscription routes and unsigned requests returned 401. The Compose project created a separate unused pgdata volume. No existing volumes were reset.

These are setup records. Use `docker start zolverz-pricing-api zolverz-pricing-web` if stopped. Keep the existing QA PostgreSQL container running. Use `docker stop zolverz-pricing-web zolverz-pricing-api` to release the two ports. No changes were made to the regular Compose services or environment files.

```powershell
docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d postgres -Atc "SELECT datname FROM pg_database WHERE NOT datistemplate"'
foreach ($db in 'zolverz_apidev','zolverz_api') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), to_regclass(''sales.subscriptions''), to_regclass(''sales.features'')"' sh $db
}
foreach ($db in 'zolverz_apidev','zolverz_api') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), to_regclass(''sales.products''), to_regclass(''catalog.element_links''), exists(select from information_schema.columns where table_schema=''catalog'' and table_name=''elements'' and column_name=''group_id'')"' sh $db
}
docker run -d --name zolverz-pricing-init --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=pricingreviewdev -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live zolverz-sub-api:qa python db_init.py
if ($LASTEXITCODE -eq 0) {docker wait zolverz-pricing-init}
docker compose -p zolverz-pricing run --build --no-deps -d --name zolverz-pricing-api -p 127.0.0.1:3004:8000 -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=pricingreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e ACCESS_MODE=enforce -e CREATE_SYSTEM_KEY=false api-dev
docker compose -p zolverz-pricing run --build --no-deps -d --name zolverz-pricing-web -p 127.0.0.1:5173:5173 -e VITE_API_BASE_URL=http://127.0.0.1:3004 -e VITE_ENABLE_CATALOG=true dashboard-dev
docker inspect --format "{{.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}" zolverz-pricing-api zolverz-pricing-web
(Invoke-RestMethod -Uri 'http://127.0.0.1:3004/health').status
(Invoke-WebRequest -Uri 'http://localhost:5173/dashboard/pricing' -UseBasicParsing).StatusCode
(Invoke-RestMethod -Uri 'http://127.0.0.1:3004/openapi.json').paths.PSObject.Properties.Name | Where-Object { $_ -like '/api/subscriptions/*' }
docker exec zolverz-pricing-api python -c "from config import settings; print(settings.PG_HOST, settings.PG_DATABASE, settings.APP_ENV, settings.ACCESS_MODE)"
docker exec zolverz-pricing-web node -e "console.log(process.env.VITE_API_BASE_URL, process.env.VITE_ENABLE_CATALOG)"
docker logs zolverz-pricing-init 2>&1 | Select-String 'TEAM MANAGER JOIN CODE CREATED|initialized successfully'
docker exec zolverz-pricing-api python -c "import requests; r=requests.options('http://127.0.0.1:8000/api/subscriptions/overview',headers={'Origin':'http://localhost:5173','Access-Control-Request-Method':'POST','Access-Control-Request-Headers':'authorization,content-type,x-group-id'});print('CORS',r.status_code,r.headers.get('access-control-allow-origin'));print('Unauthenticated',requests.post('http://127.0.0.1:8000/api/subscriptions/overview').status_code)"
```

For manual review, open [Pricing](http://localhost:5173/dashboard/pricing) and [API docs](http://127.0.0.1:3004/docs). Keep sign-in and payment testing on the isolated instance. A regular installation requires the approved current schema before rebuilding. Use a fresh database name or prepare a reviewed migration. No migration of existing platform records is authorized.
