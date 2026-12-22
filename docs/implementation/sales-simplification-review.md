# Step 05 · Sales insert and integrity review

In [pgAdmin](http://127.0.0.1:5050), refresh **Databases** on **zolverz-iam-revision-qa**. Open **postingreviewdev** as **reviewer**. This temporary server has older databases for earlier checkpoints. The current review database contains the 19 seeded Catalog types and zero Sales orders. Keep this server running for the owner review.

Run [03_example_sales.sql](../../db/sales/03_example_sales.sql) in one Query Tool tab. For individual result grids, stop at each section in order. Only commit at the marked inspection point after section 5 if you want to keep those records. The full script checks the deferred constraints and rolls back. See the [walkthrough](../../db/sales/README.md) for the application transaction boundaries.

## Observed results

* Fresh initialization, development reload and a fresh live install passed. The second live run returned 1 and refused the nonempty target. All six IAM, Catalog and Sales examples passed before and after the two successful seed runs.
* Two watches at EUR 40 and a TV at EUR 300 produced EUR 380. The next watch order used EUR 45. The original invoice retained exact, base and default translations, the blank regional description and the original terms. A wording correction created a new revision. Both receipts cleared EUR 80, leaving EUR 300 outstanding on the TV. Six versions and two receipts had the correct actor and seller.
* Counted 32 expected rejections, including wrong ownership, mixed currencies, invalid prices, incomplete transactions, adding lines after issuance, duplicate billing, stale revisions, changed amounts and forbidden direct history changes. The example ended with Sales checks passed and ROLLBACK.
* Two actual commits without versions failed. Concurrent allocation of one line allowed one writer (23505 for the other). Competing EUR 200 receipts on a EUR 300 invoice rejected the excess receipt (23514) after a verified lock wait. Only the disposable race database postingfinaldev retains that committed example.
* The combined invoice test froze both lines for EUR 380 using format 2 after deleting the merchant terms. The original German terms were retained. Early payment, forged source, history edits, duplicate language and mismatched revision language were rejected. The role has column-level insert access on headers, lines and versions. Only the locked payment function can append a receipt.
* Early development checks found an incorrect SQL block delimiter in the example and an asyncpg test helper that tried to nest a managed transaction inside an explicit BEGIN. The example delimiter and test savepoints were corrected before the final passes. No backend code, routes, authentication or frontend were changed or tested in this review.

## Reproduce in Docker

These are the PowerShell commands used from the platform root. Supply the disposable server credentials privately as $qaRuntime and $qaAdmin. The server mounts the API db folder at /review. Use new prefixes for the next run and update all references in the commands. The initializer recreates development tables. Never target a real installation or overwrite a pending owner review. The previous checkpoint's databases remain unchanged. Production upgrades need a migration, including retiring obsolete SQL functions.

### Build, examples and seed

```powershell
docker build -q -t zolverz-posting:qa ./zolverz-api-dashboard
if ($LASTEXITCODE -ne 0) {throw 'Build failed'}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=postingreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-posting:qa db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d postingreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=postingreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-posting:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=postingreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-posting:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d postingreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
```

### Commit, reload, live guard and concurrency

```powershell
$found = docker exec zolverz-iam-revision-qa psql -X -U postgres -d postgres -At -c "select datname from pg_database where datname LIKE 'postingfinal%'"
if ($LASTEXITCODE -ne 0 -or $found) {throw 'Use a fresh disposable prefix'}
foreach ($envName in 'development','development','live','live') {
    docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=postingfinal -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$envName --entrypoint python zolverz-posting:qa db_init.py 2>&1 | Select-String 'Loading|successfully|Warning|requires|exist|Error'
    Write-Output "postingfinal $envName exit $LASTEXITCODE"
}

@'
import asyncio, os, asyncpg
from pathlib import Path
async def run():
    async def connect():
        return await asyncpg.connect(host="zolverz-iam-revision-qa", user="reviewer",
            password=os.environ["QA_PASS"], database="postingfinaldev", command_timeout=10)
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
                    if query is None:
                        result = await c.fetchval("INSERT INTO sales.invoices(order_id,due_on) VALUES($1,current_date+7) RETURNING id",sale)
                        await c.execute("INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES($1,$2)",result,line)
                        await c.execute("INSERT INTO sales.document_versions(group_id,invoice_id) VALUES($1,$2)",west,result)
                    else:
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
        for query, values in [
            ("INSERT INTO sales.invoices(order_id,due_on) VALUES($1,current_date+1)",[sale]),
            ("INSERT INTO sales.orders(group_id,buyer_id) SELECT group_id,buyer_id FROM sales.orders WHERE id=$1",[sale])
        ]:
            try:
                async with a.transaction():
                    await a.execute(query,*values)
            except asyncpg.CheckViolationError as exc:
                assert 'Missing first version' in str(exc)
                print('Incomplete header rejected on commit')
            else:
                raise AssertionError('missing snapshot accepted')
        bill = await race(None,None,asyncpg.UniqueViolationError)
        await race("select sales.record_payment($1,$2,$3,'EUR',200)",
                   lambda n:(west,bill,f"transfer-{n}"), asyncpg.CheckViolationError)
        assert tuple(await a.fetchrow("select * from sales.invoice_balance($1)",bill)) == ("EUR",300,200,100)
        assert await a.fetchval("select count(*) from sales.invoices where order_id=$1",sale) == 1
        print("One invoice, one receipt, EUR 100 outstanding")
    finally:
        await a.close()
        await b.close()
asyncio.run(run())
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_sales.sql:/sample.sql:ro" --entrypoint python zolverz-posting:qa -B -
```

### Combined invoice and effective privileges

```powershell
@'
import asyncio, os, asyncpg
from pathlib import Path
async def run():
    async def connect():
        return await asyncpg.connect(host="zolverz-iam-revision-qa", user="reviewer",
            password=os.environ["QA_PASS"], database="postingfinaldev", command_timeout=10)
    c=await connect()
    try:
        await c.execute(Path("/sample.sql").read_text().split("-- 3. Issue")[0])
        west,order,term=await c.fetchrow("""
            select west,sale,term_id from shop cross join agreement
            join sales.orders on id=sale""")
        await c.execute("DELETE FROM sales.payment_terms WHERE id=$1",term)
        bill=await c.fetchval("INSERT INTO sales.invoices(order_id,due_on) VALUES($1,current_date+7) RETURNING id",order)
        await c.execute("INSERT INTO sales.invoice_lines(invoice_id,order_line_id) SELECT $1,line_id FROM purchased",bill)
        async def reject(sql,*args):
            await c.execute("SAVEPOINT probe")
            try:
                await c.execute(sql,*args)
            except (asyncpg.CheckViolationError,asyncpg.InsufficientPrivilegeError,asyncpg.UniqueViolationError) as e:
                await c.execute("ROLLBACK TO SAVEPOINT probe; RELEASE SAVEPOINT probe")
                print(e.sqlstate,sql[:46])
            else: raise AssertionError(sql)
        await reject("select sales.record_payment($1,$2,'early','EUR',100)",west,bill)
        doc=await c.fetchrow("""
            INSERT INTO sales.document_versions(group_id,invoice_id,lang,format_version)
            VALUES($1,$2,'de',2) RETURNING id,content->>'total',content->>'terms',
                  jsonb_array_length(content->'lines'),format_version
        """,west,bill)
        assert tuple(doc)[1:]==('380','Per Überweisung bezahlen',2,2),doc
        print("Two lines, 380 EUR, original terms after deletion, format 2")
        await reject("UPDATE sales.orders SET buyer_id=buyer_id WHERE id=$1",order)
        await reject("DELETE FROM sales.invoice_lines WHERE invoice_id=$1",bill)
        await reject("INSERT INTO sales.document_versions(group_id,invoice_id,source) VALUES($1,$2,'{}')",west,bill)
        await reject("INSERT INTO sales.document_versions(group_id,invoice_id,lang) VALUES($1,$2,'de')",west,bill)
        await reject("""INSERT INTO sales.document_versions(group_id,invoice_id,lang,previous_id,reason,content)
            SELECT group_id,invoice_id,'es',id,'wrong language',content || '{"seller":"new"}'
            FROM sales.document_versions WHERE id=$1""",doc[0])
        await c.execute("SET CONSTRAINTS ALL IMMEDIATE")
    finally:
        await c.execute("ROLLBACK")
        await c.close()
asyncio.run(run())
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_sales.sql:/sample.sql:ro" --entrypoint python zolverz-posting:qa -B -

@'
SELECT relname, has_any_column_privilege(current_user, oid, 'INSERT') AS ins,
    has_any_column_privilege(current_user, oid, 'UPDATE') AS upd,
    has_table_privilege(current_user, oid, 'DELETE,TRUNCATE') AS del
FROM pg_class WHERE relkind='r' AND (relnamespace='sales'::regnamespace OR oid='iam.audit_events'::regclass)
ORDER BY relname;
SELECT proname, prosecdef, has_function_privilege(current_user, oid, 'EXECUTE') AS callable
FROM pg_proc WHERE pronamespace='sales'::regnamespace ORDER BY proname;
SELECT count(DISTINCT type) AS types, (SELECT count(*) FROM sales.orders) AS orders FROM catalog.elements;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d postingreviewdev -v ON_ERROR_STOP=1

$result = docker exec zolverz-iam-revision-qa psql -X -U reviewer -d postingreviewdev -v ON_ERROR_STOP=1 -f /review/sales/03_example_sales.sql 2>&1
if ($LASTEXITCODE -ne 0) {throw 'Example failed'}
($result | Select-String 'Expected rejection').Count
$result | Select-String 'Sales checks passed|ROLLBACK|W40  |TV32 |document_versions.insert|payments.insert'
docker exec zolverz-iam-revision-qa psql -X -U reviewer -d postingreviewdev -At -c "select current_database(),current_user,count(*) from sales.orders"
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-iam-revision-qa'
```

### Workspace and document checks

```powershell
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
$reviewFiles = 'README.md','db/README.md','db/sales/README.md','db/catalog/README.md','docs/implementation/sales-simplification-review.md','docs/implementation/sales-review.md','docs/backend.md','AGENTS.md','docs/implementation/audit-review.md','docs/implementation/sales-design.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
```
