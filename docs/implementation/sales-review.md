# Step 05 · Joint database review

In [pgAdmin](http://127.0.0.1:5050), refresh **Databases** on the existing **zolverz-iam-revision-qa** server and open **salesreviewdev** as **reviewer**. Use Query Tool. This disposable server uses port 5432 on the Docker network. Keep it running until review. The previous review databases have older schemas. No platform volumes were changed.

The [Sales walkthrough](../../db/sales/README.md) explains how to inspect a grid and where to keep or discard the sample. The original seed is optional. It creates no sales, so the example creates its own seller, buyer, orders and invoices.

| Review file | Checked result |
| --- | --- |
| [IAM](../../db/iam/01_example_iam.sql) | Five example transactions rolled back without SQL errors. |
| [Lifecycle](../../db/iam/01_example_account_lifecycle.sql) | Account lifecycle example passed. |
| [Audit](../../db/iam/01_example_audit.sql) | Three direct writes denied, preferences skipped and email change recorded without the address. [Baseline and benchmark](audit-review.md). |
| [Catalog](../../db/catalog/02_example_catalog.sql) | Watch and TV, localized rows, constraints and selective audit passed. |
| [Relationships](../../db/catalog/02_example_relationships.sql) | Ownership, type rules, direction, localization and deletion checks passed. |
| [Sales](../../db/sales/03_example_sales.sql) | EUR 380 order, two complete-line invoices, three languages on one invoice, two wording revisions, two receipts. Six version events, two receipt events and 20 expected rejections. Final notice **Sales checks passed** and rollback. |

## Disposable Docker evidence

PowerShell from the platform root. Commands depend on the existing disposable server with the API db folder mounted at /review and the external zolverz network. Set $qaAdmin and $qaRuntime to its disposable credentials privately. Use new database prefixes for a separate review. **These initializers recreate development tables.** The salesguard prefix was unused at the first run. Never run these against an application database.

The first development run used the existing job image with source mounts. The packaged build included all three schemas and both seed scripts. The first development and live runs succeeded on the unused salesguard targets. Reloading development succeeded. The second live run refused the populated database with exit 1. All six companion scripts completed on the packaged salesreviewdev reload, both before and after the two successful seed runs.

```powershell
docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=salesreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'

docker exec zolverz-iam-revision-qa psql -X -U reviewer -d salesreviewdev -v ON_ERROR_STOP=1 -f /review/sales/03_example_sales.sql

docker build -q -t zolverz-sales-review:qa ./zolverz-api-dashboard
if ($LASTEXITCODE -ne 0) {throw 'Build failed'}
docker run --rm --network none --entrypoint sh zolverz-sales-review:qa -c 'find db -type f; grep -F REVOKE db_init.py; grep -F SECURITY db/iam/01_schema_iam.sql | grep DEFINER'

foreach ($envName in 'development','development','live','live') {
    docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=salesguard -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$envName --entrypoint python zolverz-sales-review:qa db_init.py 2>&1 | Select-String 'Loading|successfully|Warning|requires|exist|Error'
    Write-Output "salesguard $envName exit $LASTEXITCODE"
}

docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=salesreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-sales-review:qa db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d salesreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=salesreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-sales-review:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=salesreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-sales-review:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d salesreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
```

The last checks confirmed pgAdmin on 127.0.0.1 port 5050, reviewer access, zero orders before the extra test and no missing local document targets. One additional rollback-only check combined both lines on one EUR 380 invoice after deleting the merchant terms. The original German wording survived.

```powershell
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-iam-revision-qa'
docker exec zolverz-iam-revision-qa psql -X -U reviewer -d salesreviewdev -At -c "select current_database(),current_user,count(*) from sales.orders"
$root = 'zolverz-api-dashboard'
$reviewFiles = 'README.md','db/README.md','db/sales/README.md','db/catalog/README.md','docs/implementation/sales-review.md','docs/implementation/audit-review.md','docs/implementation/sales-design.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
@'
from pathlib import Path
import asyncio,asyncpg,os
async def check():
    c=await asyncpg.connect(host="zolverz-iam-revision-qa",user="reviewer",
        database="salesreviewdev",password=os.environ["QA_PASS"])
    try:
        await c.execute(Path("/sample.sql").read_text().split("-- 3. Issue")[0])
        d=await c.fetchrow("""
           select west,sale, array(select line_id from purchased) as lines,
                  (select term_id from sales.payment_term_translations t
                   join sales.payment_terms p on p.id=t.term_id where p.group_id=west limit 1) as term
           from shop cross join agreement""")
        await c.execute("DELETE FROM sales.payment_terms WHERE id=$1",d['term'])
        bill=await c.fetchval("SELECT sales.issue_invoice($1,$2,$3,current_date+1,'de')",
                             d["west"],d["sale"],d["lines"])
        doc=await c.fetchrow("""select content->>'total' as total, jsonb_array_length(content->'lines') as lines,
                              content->>'terms' as terms from sales.document_versions where invoice_id=$1""",bill)
        assert tuple(doc)==("380",2,"Per Überweisung bezahlen"),doc
        print("One two-line invoice retained the original terms after source deletion")
    finally:
        await c.execute("ROLLBACK")
        await c.close()
asyncio.run(check())
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_sales.sql:/sample.sql:ro" --entrypoint python zolverz-sales-review:qa -B -
```

## Concurrent payments and line allocation

Only salesguarddev holds the race test's committed examples. Two independent asyncpg connections verified a lock wait using PostgreSQL's blocking PID list. The second request for the same order line failed with 23505. Two EUR 200 receipts competed for EUR 300 due. The second failed with 23514, leaving one invoice, one receipt and EUR 100 outstanding. These are local database records only.

```powershell
@'
import asyncio, os, asyncpg
from pathlib import Path
async def run():
    async def connect():
        return await asyncpg.connect(host="zolverz-iam-revision-qa", user="reviewer",
            password=os.environ["QA_PASS"], database="salesguarddev", command_timeout=10)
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
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_sales.sql:/sample.sql:ro" --entrypoint python zolverz-sales-review:qa -B -
```

## Privileges and generic handlers

The runtime could read the posted tables but could not insert, update, delete or truncate their records directly. Prices allow insert only. Editable offer fields and merchant terms follow the explicit grants. The four internal Sales helpers were not executable by the runtime. There were 19 seeded Catalog types and zero orders on salesreviewdev. The generic insert, update and delete handlers returned 403 for document versions under both access modes.

The initial standalone offline handler probe omitted database settings and stopped during configuration loading. The repeat below supplies dummy values with networking disabled. No Auth0, HTTP, MCP, frontend or real payments were exercised. Runtime SQL access is trusted. The later backend must enforce the [Sales access contract](../../db/sales/README.md#stage-6-access-contract).

```powershell
@'
SELECT relname, has_table_privilege(current_user, oid, 'INSERT') AS ins,
    has_any_column_privilege(current_user, oid, 'UPDATE') AS upd,
    has_table_privilege(current_user, oid, 'DELETE,TRUNCATE') AS del
FROM pg_class WHERE relkind='r' AND (relnamespace='sales'::regnamespace OR oid='iam.audit_events'::regclass)
ORDER BY relname;
SELECT proname, prosecdef, has_function_privilege(current_user, oid, 'EXECUTE') AS callable
FROM pg_proc WHERE pronamespace='sales'::regnamespace ORDER BY proname;
SELECT count(DISTINCT type) AS types, (SELECT count(*) FROM sales.orders) AS orders FROM catalog.elements;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d salesreviewdev -v ON_ERROR_STOP=1

@'
import asyncio
from fastapi import HTTPException
import access, db
from routers import tables
from types import SimpleNamespace
async def check():
    db.schema['sales.document_versions'] = {}
    caller=object.__new__(access.Access)
    for mode in ('report','enforce'):
        access.settings.ACCESS_MODE = mode
        for route in [tables.insert_row, tables.update_rows, tables.delete_rows]:
            try:
                await route(SimpleNamespace(table='sales.document_versions'), caller)
            except HTTPException as e:
                assert e.status_code == 403
            else:
                raise AssertionError(route.__name__)
    print('Sales generic writes blocked in both modes')
asyncio.run(check())
'@ | docker run --rm -i --network none -e PG_USER=offline -e PG_PASSWORD=unused -w /app --entrypoint python zolverz-sales-review:qa -B -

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
