# Step 05 · Runtime grants and generic route verification

This review supersedes the earlier handler and privilege setup in [audit-review.md](audit-review.md) and [sales-review.md](sales-review.md). The same six examples run on **grantreviewdev** at **zolverz-iam-revision-qa** in [pgAdmin](http://127.0.0.1:5050), connected as **reviewer**. The earlier salesreviewdev and auditreviewdev databases remain unchanged. Review with the normal runtime login. Use [the Sales walkthrough](../../db/sales/README.md) to inspect each grid. The Sales rejection check for a key was replaced with a cross-seller correction test because the future dedicated backend routes must enforce human access.

## What passed

* The isolated build initialized fresh development and live targets. A development reload succeeded, and the second live initialization refused the existing target. All six SQL files completed before and after two seed runs. The review database contains 19 Catalog types and no posted Sales samples.
* PostgreSQL grants denied direct changes to audit, confirmed orders, invoice allocations, payments and versions. Using a role containing spaces and quotes worked. An unrelated schema received no permissions. IAM refused an inherited write grant. The test creating that temporary role rolled back.
* Two real connections in grantqadev reproduced the duplicate invoice rejection (23505) and overpayment rejection (23514). One EUR 200 receipt remained on a EUR 300 invoice in that separate test database.
* The packaged FastAPI app returned 404 for generic write paths in live and test. OpenAPI included them only in development. MCP exposed discovery and reads in all three modes without any generic writes. Synthetic callers verified team checks, table restrictions, and report-mode logging. No HTTP identity-provider or hosted MCP session was used.
* Both Compose models resolved api to live, api-dev and api-debug to development and ACCESS_MODE to enforce. No running stack was restarted. Existing live installations need a reviewed migration for SQL changes.

## Reproduction

PowerShell in the platform root. The temporary server mounts the API db folder at /review. Set $qaAdmin and $qaRuntime privately to that server's disposable credentials. Use fresh database prefixes and update every matching connection for a new run. These commands recreate development data and the concurrency test commits synthetic records in grantqadev. Never point them at your own application database or an active owner review.

```powershell
docker build -q -t zolverz-grants-review:qa ./zolverz-api-dashboard
if ($LASTEXITCODE -ne 0) {throw 'Build failed'}
docker exec zolverz-iam-revision-qa psql -X -U postgres -d postgres -At -c "SELECT datname FROM pg_database WHERE datname LIKE 'grantqa%' OR datname LIKE 'grantreview%'"

docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=grantreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-grants-review:qa db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d grantreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=grantreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-grants-review:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=grantreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-grants-review:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d grantreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}

foreach ($envName in 'development','development','live','live') {
    docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=grantqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$envName --entrypoint python zolverz-grants-review:qa db_init.py 2>&1 | Select-String 'Loading|successfully|Warning|requires|exist|Error'
    Write-Output "grantqa $envName exit $LASTEXITCODE"
}

@'
SELECT relname, has_table_privilege(current_user, oid, 'INSERT') AS ins,
    has_any_column_privilege(current_user, oid, 'UPDATE') AS upd,
    has_table_privilege(current_user, oid, 'DELETE,TRUNCATE') AS del
FROM pg_class WHERE relkind='r' AND (relnamespace='sales'::regnamespace OR oid='iam.audit_events'::regclass)
ORDER BY relname;
SELECT proname, prosecdef, has_function_privilege(current_user, oid, 'EXECUTE') AS callable
FROM pg_proc WHERE pronamespace='sales'::regnamespace ORDER BY proname;
SELECT count(DISTINCT type) AS types, (SELECT count(*) FROM sales.orders) AS orders FROM catalog.elements;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d grantreviewdev -v ON_ERROR_STOP=1

@'
import asyncio, os, asyncpg
from pathlib import Path
async def run():
    async def connect():
        return await asyncpg.connect(host="zolverz-iam-revision-qa", user="reviewer",
            password=os.environ["QA_PASS"], database="grantqadev", command_timeout=10)
    a, b = await connect(), await connect()
    try:
        # Keep synthetic committed rows only in this isolated race-test database.
        await a.execute(Path("/sample.sql").read_text().split("-- 3. Issue")[0])
        actor, west, sale, line = await a.fetchrow(
            "select person,west,sale,line_id from shop cross join agreement cross join purchased where sku='TV32'")
        await a.execute("COMMIT")
        async def race(query, args, expected):
            async def submit(c, n):
                async with c.transaction():
                    await c.execute("select set_config('iam.actor_id',$1,true)", str(actor))
                    result = await c.fetchval(query, *args(n))
                    if n == 1:
                        ready.set()
                        await release.wait()
                    return result
            ready, release = asyncio.Event(), asyncio.Event()
            first = asyncio.create_task(submit(a,1))
            await asyncio.wait_for(ready.wait(),5)
            second = asyncio.create_task(submit(b,2))
            try:
                for _ in range(100):
                    if await a.fetchval("select pg_backend_pid()=any(pg_blocking_pids($1))",b.get_server_pid()):
                        break
                    await asyncio.sleep(.02)
                else:
                    raise AssertionError("did not observe waiting client")
            finally:
                release.set()
            result = await first
            try:
                await second
            except expected as exc:
                print("Concurrent rejection",exc.sqlstate)
            else:
                raise AssertionError("both writers committed")
            return result
        bill = await race("select sales.issue_invoice($1,$2,$3,current_date+7)",
                          lambda n:(west,sale,[line]), asyncpg.UniqueViolationError)
        await race("select sales.record_payment($1,$2,$3,'EUR',200)",
                   lambda n:(west,bill,f"transfer-{n}"), asyncpg.CheckViolationError)
        assert tuple(await a.fetchrow("select * from sales.invoice_balance($1)",bill)) == ("EUR",300,200,100)
        assert await a.fetchval("select count(*) from sales.invoices where order_id=$1",sale) == 1
        print("One invoice, one receipt, EUR 100 outstanding")
    finally:
        await a.close()
        await b.close()
asyncio.run(run())
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_sales.sql:/sample.sql:ro" --entrypoint python zolverz-grants-review:qa -B -
```

The following checks use the same directory. The unusual role and schema exist only in the rolled-back test on grantqadev. The API route check uses dummy values and no network.

```powershell
@'
import asyncio, os, asyncpg, db_init
from uuid import uuid4
async def check():
    conn=await asyncpg.connect(host='zolverz-iam-revision-qa',database='grantqadev',
        user='postgres',password=os.environ['QA_ADMIN'])
    role='QA "Mixed" '+uuid4().hex[:8]
    tx=conn.transaction()
    await tx.start()
    try:
        quoted=await conn.fetchval('select quote_ident($1)',role)
        await conn.execute(f'CREATE ROLE {quoted} NOLOGIN; CREATE SCHEMA unrelated; CREATE TABLE unrelated.note (id integer)')
        await db_init.load_schemas(conn,role)
        assert not await conn.fetchval("SELECT has_table_privilege($1::text,'unrelated.note','SELECT,INSERT,UPDATE,DELETE')",role)
        assert await conn.fetchval("SELECT has_table_privilege($1::text,'catalog.items','INSERT')",role)
        assert not await conn.fetchval("SELECT has_any_column_privilege($1::text,'iam.audit_events','INSERT,UPDATE')",role)
        print('Quoted role and unrelated schema passed')
        await conn.execute(f'GRANT pg_write_all_data TO {quoted}')
        try:
            async with conn.transaction():
                await db_init.load_schemas(conn,role)
        except asyncpg.RaiseError as exc:
            assert 'inherited audit write' in str(exc), exc
            print('Inherited writes rejected')
        else: raise AssertionError('unsafe role')
    finally:
        await tx.rollback()
        await conn.close()
asyncio.run(check())
'@ | docker run --rm -i --network zolverz -e PG_USER=offline -e PG_PASSWORD=unused -e QA_ADMIN=$qaAdmin --entrypoint python zolverz-grants-review:qa -B -

@'
import asyncio, os, subprocess, sys
check = """
import asyncio
from uuid import uuid4
import httpx
import main, access, db
from fastapi import HTTPException
async def run():
    env=main.settings.APP_ENV
    dev=env=='development'
    paths=main.app.openapi()['paths']
    writes={'/api/insert','/api/update','/api/delete'}
    assert set(paths) & writes == (writes if dev else set())
    assert {'/api/tables','/api/select'} <= set(paths)
    names={t.name for t in main.agent_mcp.tools}
    assert {'list_tables','select_rows'} <= names
    assert not {'insert_row','update_rows','delete_rows'} & names
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=main.app),base_url='http://test') as client:
        for path in writes:
            r=await client.post(path,json={})
            assert r.status_code in ((401,403,422) if dev else (404,)), (env,path,r.status_code)
    print(env,'routes and MCP passed')
    if not dev:
        return
    access._app_group=uuid4()
    access._masks.update(all_tables=1,write=2,delete=4)
    for table in access.PROTECTED_TABLES | {'sales.products','sales.payment_terms'}:
        db.schema[table]={}
    caller=access.Access(uuid4(),None,access._app_group,7)
    for table in access.PROTECTED_TABLES:
        try:
            await caller.require_generic(table,'write')
        except HTTPException as e:
            assert e.status_code==403
        else: raise AssertionError(table)
    await caller.require_generic('sales.products','write')
    await caller.require_generic('sales.payment_terms','delete')
    caller.working_mask=2
    try:
        await caller.require_generic('sales.products','write')
    except HTTPException as e:
        assert e.status_code==403
    else: raise AssertionError('missing all_tables')
    access.settings.ACCESS_MODE='report'
    await caller.require_generic('sales.document_versions','write')
    await caller.require_generic('sales.products','write')
    print('development enforcement and report behavior passed')
asyncio.run(run())
"""
for name in ['live','development','test']:
    subprocess.run([sys.executable,'-B','-c',check],env=dict(os.environ,APP_ENV=name),check=True)
'@ | docker run --rm -i --network none -e PG_USER=offline -e PG_PASSWORD=unused -e ACCESS_MODE=enforce --entrypoint python zolverz-grants-review:qa -B -

foreach ($file in 'compose.yaml','zolverz-api-dashboard/compose.yaml') {
    $model = docker compose -f $file --profile debug config --format json | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) {throw $file}
    foreach ($service in 'api','api-dev','api-debug') {
        $envConfig = $model.services.$service.environment
        Write-Output "$file $service APP_ENV=$($envConfig.APP_ENV) ACCESS_MODE=$($envConfig.ACCESS_MODE)"
    }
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

$root = 'zolverz-api-dashboard'
$reviewFiles = 'README.md','db/README.md','db/sales/README.md','db/catalog/README.md','docs/implementation/sales-review.md','docs/implementation/audit-review.md','docs/implementation/sales-design.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
```
