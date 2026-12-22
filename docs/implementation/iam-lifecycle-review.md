# Step 02 · Account lifecycle verification

## Owner review

The temporary Docker server is `zolverz-iam-5a-qa` on port 5432 inside the shared Docker network. In the existing pgAdmin at http://127.0.0.1:5050 register it as a new server. Use maintenance database `checkiamdev` and user `reviewer`. Use the disposable password supplied with the handoff. No host database port is published. Only synthetic data belongs here.

Follow the [example walkthrough](../../db/README.md#review-the-account-lifecycle-in-pgadmin). No other application setup is required. After review, `docker stop zolverz-iam-5a-qa` discards only this temporary server. It uses tmpfs and auto-removal. Do not remove any Compose volumes.

## Verification record

On 2026-12-19 the fresh development initialization and second development run passed. The first isolated live initialization passed and the second returned exit 1 with the expected empty-target message. The IAM, account lifecycle and Catalog examples all rolled back successfully as the ordinary runtime role. The clean database had one system person, one Platform group and zero inherited membership drift.

No deployment database was involved. Commands below are for reproducing the check from the platform root in PowerShell after disposing of the temporary server. They use the existing local db-init image for its Python dependencies and mount this checkout's initializer, config and SQL read-only. The commands generate disposable test passwords. Do not point these commands at an existing service.

```powershell
$qaAdmin = [guid]::NewGuid().ToString('N')
$qaRuntime = [guid]::NewGuid().ToString('N')
docker run -d --rm --name zolverz-iam-5a-qa --network zolverz --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$qaAdmin -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {throw 'Review container was not created'}
for ($i=0;$i -lt 30;$i++){docker exec zolverz-iam-5a-qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
if ($LASTEXITCODE -ne 0) {throw 'Review database unavailable'}
$qaRuntime
```

Record the generated local reviewer password privately. The following loop groups the four db-init invocations from the check. The output filter keeps bootstrap codes out of this record.

```powershell
$attempt = 0
foreach ($environment in @('development','development','live','live')) {
    $attempt += 1
    docker run --rm --network zolverz -v "${PWD}/zolverz-api-dashboard/db:/app/db:ro" -v "${PWD}/zolverz-api-dashboard/db_init.py:/app/db_init.py:ro" -v "${PWD}/zolverz-api-dashboard/config.py:/app/config.py:ro" -e PG_HOST=zolverz-iam-5a-qa -e PG_DATABASE=checkiam -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=$environment --entrypoint python zolverz-api-dashboard-db-init db_init.py | Select-String 'Loading|successfully|Warning'
    if ($attempt -lt 4 -and $LASTEXITCODE -ne 0) {throw 'Initialization failed'}
    if ($attempt -eq 4 -and $LASTEXITCODE -ne 1) {throw 'Expected repeat live refusal'}
}
foreach ($file in @('iam/01_example_iam.sql','iam/01_example_account_lifecycle.sql','catalog/02_example_catalog.sql')) {
  docker exec zolverz-iam-5a-qa psql -X -U reviewer -d checkiamdev -v ON_ERROR_STOP=1 -f "/review/$file" | Select-Object -Last 6
  if ($LASTEXITCODE -ne 0) {exit 1}
}
docker exec zolverz-iam-5a-qa psql -X -U reviewer -d checkiamdev -v ON_ERROR_STOP=1 -c "SELECT (SELECT count(*) FROM iam.individuals) AS system_only, (SELECT count(*) FROM iam.groups) AS platform_only, (SELECT count(*) FROM iam.v_inherited_members_drift) AS drift;"
```

## Concurrent membership change

Using two independent asyncpg connections in Docker, both lock orders passed. A committed join blocked a pending manager deactivation until handover. A committed deactivation blocked a pending join. This probe uses only the disposable `checkiam` database, leaving `checkiamdev` for the owner.

```powershell
@'
import asyncio, asyncpg
async def check():
    import os
    url = 'postgresql://reviewer:' + os.environ['QA_PASSWORD'] + '@zolverz-iam-5a-qa:5432/checkiam'
    a, b = await asyncio.gather(asyncpg.connect(url), asyncpg.connect(url))
    add = "INSERT INTO iam.group_members(group_id,individual_id,role_id) VALUES($1,$2,iam.system_role('member'))"
    off = "SELECT iam.deactivate_person($1)"
    for first_join in (True, False):
        owner, other = [r[0] for r in await a.fetch("INSERT INTO iam.individuals(display_name,email) VALUES('Owner','a@example.test'),('Other','b@example.test') RETURNING id")]
        group = await a.fetchval("INSERT INTO iam.groups(name,main_manager_id) VALUES('Race',$1) RETURNING id",owner)
        first, second = (add,group,other), (off,owner)
        if not first_join:
            first, second = second, first
        async with a.transaction():
            await a.execute(*first)
            attempt = asyncio.create_task(b.execute(*second, timeout=5))
            for _ in range(100):
                await asyncio.sleep(.01)
                if await a.fetchval('SELECT cardinality(pg_blocking_pids($1)) > 0',b.get_server_pid()):
                    break
            else:
                raise AssertionError('Expected competing transaction to wait')
        try:
            await attempt
            raise AssertionError('Conflicting change allowed')
        except asyncpg.CheckViolationError as e:
            assert ('Hand over' if first_join else 'archived') in str(e), e
            print('OK',e)
    await a.close()
    await b.close()
asyncio.run(check())
'@ | docker run --rm -i --network zolverz -e QA_PASSWORD=$qaRuntime --entrypoint python zolverz-api-dashboard-db-init -
```

Runtime and admin passwords are parameterized here. No production credentials, join codes or API secrets are needed.
