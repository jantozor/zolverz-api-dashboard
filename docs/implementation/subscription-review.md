# Step 06 · Subscription database review

In [pgAdmin](http://127.0.0.1:5050), refresh Databases on **zolverz-iam-revision-qa**. Open **subreviewdev** as **reviewer**. Use the [subscription example](../../db/sales/03_example_subscriptions.sql) and [walkthrough](../../db/sales/subscriptions.md). Stop after section 5 to inspect. Running the entire example ends with **Subscription checks passed** and ROLLBACK.

The packaged Docker build passed development initialization and reload, fresh live and expected refusal of a second live initialization. All seven files passed on fresh subreviewdev and after two seed runs. The example verifies partial payment rejection, full monthly payment, coverage after renewal cancellation, direct and inherited membership, key restrictions, time boundaries, audit attribution, suspended people and revoked keys. It produced 11 expected rejections. An additional yearly check passed. Two concurrent transactions for one group produced one committed period and SQLSTATE 23P01 in the other connection. Only subqadev retains the race fixture. The review database contains three plans, zero periods and no IAM CSV permission. Both GiST exclusion indexes exist. No backend authorization, hosted authentication, payment services or UI checks were performed.

## Exact Docker and workspace commands

PowerShell from the platform root. The isolated server mounts the API db folder at /review. Set $qaAdmin and $qaRuntime privately to its disposable credentials. Choose new prefixes and replace all matching database names on a repeat run. Development bootstrap recreates tables. Never target a real installation or an active owner review. The fourth live/development check is expected to exit 1.

```powershell
docker exec zolverz-iam-revision-qa psql -X -U postgres -d postgres -At -c "select name from pg_available_extensions where name='btree_gist'; select datname from pg_database where datname LIKE 'subqa%' OR datname LIKE 'subreview%'"

docker build -q -t zolverz-subs:qa ./zolverz-api-dashboard
if ($LASTEXITCODE -ne 0) {throw 'Build failed'}

foreach ($envName in 'development','development','live','live') {
    docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subqa -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$envName --entrypoint python zolverz-subs:qa db_init.py 2>&1 | Select-String 'Loading|successfully|Warning|requires|exist|Error'
    Write-Output "subqa $envName exit $LASTEXITCODE"
}

docker exec zolverz-iam-revision-qa psql -X -U reviewer -d subqadev -v ON_ERROR_STOP=1 -f /review/sales/03_example_subscriptions.sql

docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development --entrypoint python zolverz-subs:qa db_init.py | Select-String 'Loading|successfully|Warning'
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql','sales/03_example_subscriptions.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d subreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-subs:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subreview -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e APP_ENV=development --entrypoint python zolverz-subs:qa db_seed.py
if ($LASTEXITCODE -ne 0) {throw "Sales review failed"}
foreach ($file in 'iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','iam/01_example_audit.sql','catalog/02_example_catalog.sql','catalog/02_example_relationships.sql','sales/03_example_sales.sql','sales/03_example_subscriptions.sql') {
    Write-Output $file
    docker exec zolverz-iam-revision-qa psql -X -U reviewer -d subreviewdev -v ON_ERROR_STOP=1 -f /review/$file 2>&1 | Select-String 'ERROR|FATAL|passed|ROLLBACK'
    if ($LASTEXITCODE -ne 0) {exit 1}
}

@'
import asyncio, os, asyncpg
from pathlib import Path
async def run():
    async def connect():
        return await asyncpg.connect(host="zolverz-iam-revision-qa", user="reviewer",
            password=os.environ["QA_PASS"], database="subqadev", command_timeout=10)
    a, b = await connect(), await connect()
    try:
        fixture=Path('/sample.sql').read_text()
        annual=fixture.split('-- 4. Simulated')[0].replace("product,'personal',1","product,'personal',12").replace("1 month","1 year")
        await a.execute(annual)
        assert await a.fetchval("""select count(*)=1 from sales.subscriptions join demo on individual_id=sam
                                   where ends_at=starts_at+interval '1 year' and sales.features_for(sam,east)=1""")
        await a.execute('ROLLBACK')
        print('Yearly term passed')
        await a.execute(fixture.split('-- 2. A complimentary')[0])
        actor, west=await a.fetchrow("select jo,west from demo")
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
        await race("""insert into sales.subscriptions(plan_key,group_id,starts_at,ends_at,reason)
            values ('company',$1,now(),now()+interval '1 day',$2) returning id""",
            lambda n:(west,f'Race {n}'),asyncpg.ExclusionViolationError)
        assert await a.fetchval("select count(*) from sales.subscriptions where group_id=$1",west)==1
        print("One committed period")
    finally:
        await a.close()
        await b.close()
asyncio.run(run())
'@ | docker run --rm -i --network zolverz -e QA_PASS=$qaRuntime -v "${PWD}/zolverz-api-dashboard/db/sales/03_example_subscriptions.sql:/sample.sql:ro" --entrypoint python zolverz-subs:qa -B -

docker exec zolverz-iam-revision-qa psql -X -U reviewer -d subreviewdev -v ON_ERROR_STOP=1 -c "SELECT current_database(),current_user,(SELECT count(*) FROM sales.subscriptions) AS periods,(SELECT count(*) FROM sales.subscription_plans) AS plans,(SELECT count(*) FROM iam.permissions WHERE key='catalog_csv_export') AS iam_csv_bits; SELECT indexdef FROM pg_indexes WHERE schemaname='sales' AND tablename='subscriptions' AND indexdef LIKE '%gist%';"
docker ps --format "{{.Names}} {{.Ports}}" | Select-String 'pgadmin|zolverz-iam-revision-qa'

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
$reviewFiles = 'README.md','db/README.md','db/sales/README.md','db/catalog/README.md','docs/implementation/sales-simplification-review.md','docs/implementation/subscription-review.md','db/sales/subscriptions.md','docs/backend.md','AGENTS.md','docs/implementation/audit-review.md','docs/implementation/sales-design.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
```
