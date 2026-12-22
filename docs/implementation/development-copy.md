# Development refresh and tests · December 20, 2026

## Current copy profile

The earlier asyncpg transfer and its historical verification commands below were superseded by the monorepo-style copy service. Use [the current commands](../../README.md#copy-live-data-into-development). The default now writes immediately. Set `CHECK=1` for rollback checks. See [the latest handoff](FOLLOW_UP.md).

The owner approved Step 06 and requested the existing databases, normal ports and source files during construction. These commands were run from the parent checkout in PowerShell unless a change of folder is shown. Component developers can use the [short ordinary workflow](../../README.md#copy-live-data-into-development).

## What changed

The reference was the sibling monorepo's api/db_copy.py. Keep the initialized target schema and copy data, history and sequence positions. This template uses asyncpg COPY instead of installing PostgreSQL command-line tools. The copy service checks that the actual database names match PG_DATABASE and its dev suffix. It uses a read-only repeatable-read source and one transaction in dev. Check mode requests rollback after the same transfer. A failure during transfer also rolls back. The job rejects missing or different table layouts and foreign keys, foreign or partitioned tables and unowned sequences. This is data refresh for matching template schemas. Review schema changes separately, especially functions, enum definitions and triggers.

The subscription test service shares the normal API image and mounts tests read-only. It runs only in dev with access enforcement and creation of system keys disabled. It wraps requests in one rollback transaction with real nested savepoints and flushes deferred constraints. Generated IDs may have gaps after tests. Subscription offer discovery uses statement time so a just-published price is visible on the next statement inside this transaction. No authorization change. JWT and userinfo are simulated. No live test fixtures or external Auth0 login.

## Checks

The parent stack was already running with the correct checkout, volume labels and dashboard API URL. Existing data had one dev-only sign-in and no live user sign-ins. Both had the current Sales schema. Compared reference code and checked both working trees. Compose config passed for both launchers. The first rehearsal rejected ordinary tables because asyncpg returns pg_class.relkind as a byte. A text cast corrected the preflight. Both final rehearsals verified 33 tables, 43 rows and 13 sequences. Both test runs passed the complete subscription suite. Tests and db-copy refused live mode, and an unattended invocation without confirmation stopped before writing. TestClient emitted its existing deprecation warning.

```powershell
docker compose ls -a
docker compose config --volumes
docker ps -a --format "{{.Names}} {{.Status}}"
docker volume ls --format "{{.Name}} {{.Labels}}" | Select-String 'zolverz'
docker network ls --format "{{.Name}}" | Select-String 'zolverz'
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.groups), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM catalog.elements), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes)"' sh $db
}
docker exec api-dev python -c "from config import settings;print(settings.PG_HOST,settings.PG_DATABASE,settings.APP_ENV)"
docker exec api python -c "from config import settings;print(settings.PG_HOST,settings.PG_DATABASE,settings.APP_ENV)"
docker exec zolverz-platform-template-dashboard-dev-1 node -e "console.log(process.env.VITE_API_BASE_URL)"
docker compose --profile copy --profile test config --quiet
docker compose run --build --rm db-copy --check
docker compose run --rm --entrypoint python db-copy -c "import asyncio,asyncpg,db_copy as m
async def inspect():
 c=await asyncpg.connect(m.settings.DATABASE_ADMIN_URL)
 print({(r['nspname'],r['relkind'],r['relispartition'],bool(r['writable'])) for r in await c.fetch(m.TABLES)})
 print([(r['name'],r['owned']) for r in await c.fetch(m.SEQUENCES)])
 await c.close()
asyncio.run(inspect())"
docker compose run --build --rm api-test
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM iam.group_members), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes), (SELECT last_value FROM iam.audit_events_id_seq), (SELECT last_value FROM iam.group_members_id_seq)"' sh $db
}
docker compose run --rm -e APP_ENV=live db-copy --check
docker compose run --rm -T db-copy
Push-Location zolverz-api-dashboard
docker compose --profile copy --profile test config --quiet
docker compose run --build --rm db-copy --check
docker compose run --build --rm api-test
docker compose run --rm -e APP_ENV=live api-test
Pop-Location
```

A comparison of all application rows and sequence states passed in the copy transaction. A forced division-by-zero error restored the previous dev data and sequence states. Source data stayed unchanged. This check is for small local data only.

```powershell
docker compose run --rm --entrypoint python db-copy -c "import asyncio,asyncpg,db_copy as m
async def fingerprint(c):
 tables = await c.fetch(m.TABLES)
 sequences = await c.fetch(m.SEQUENCES)
 rows = [await c.fetchval('SELECT md5(string_agg(to_jsonb(t)::text,chr(10) ORDER BY to_jsonb(t)::text)) FROM '+m.qualified(t)+' t') for t in tables]
 ids = [await c.fetchrow('SELECT last_value,is_called FROM '+s['name']) for s in sequences]
 return rows,ids
async def verify():
 assert m.settings.APP_ENV == 'development'
 url=m.settings.DATABASE_ADMIN_URL
 src=m.settings.PG_DATABASE
 live=await asyncpg.connect(m.with_database(url,src),server_settings={'default_transaction_read_only':'on'})
 dev=await asyncpg.connect(url)
 assert await dev.fetchval('SELECT current_database()')==src+m.TEST_DATABASE_SUFFIX
 async with live.transaction(isolation='repeatable_read',readonly=True):
  before=await fingerprint(dev)
  origin=await fingerprint(live)
  tx=dev.transaction()
  await tx.start()
  try:
   await m.transfer(live,dev)
   assert await fingerprint(dev)==origin
   print('PASS every table content and sequence state matches the source')
   try:
    await dev.execute('SELECT 1/0')
   except asyncpg.DivisionByZeroError:
    pass
  finally:
   await tx.rollback()
  assert await fingerprint(dev)==before
  assert await fingerprint(live)==origin
  print('PASS injected failure restored dev rows and sequences. Live unchanged.')
 await dev.close()
 await live.close()
asyncio.run(verify())"
```

## Actual refresh

The owner requested a clone of the test data. Ran the write once after the test jobs. The existing dev-only identity and invitation were replaced. No new manager code was issued. An unused source invitation is present in dev. See the [README](../../README.md#copy-live-data-into-development) for a dev-only replacement when the operator no longer has the original code. No code, credentials or identity values are recorded here. No new databases or volume resets. Only api-dev was stopped and rebuilt. The running parent stack has five healthy services.

```powershell
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM iam.group_members), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes WHERE expires_at>now() AND revoked_at IS NULL AND uses<max_uses), (SELECT count(*) FROM catalog.items)"' sh $db
}
docker compose stop api-dev
if ($LASTEXITCODE -ne 0) { throw 'Development API did not stop.' }
try {
    docker compose run --rm db-copy --yes
    if ($LASTEXITCODE -ne 0) { throw 'Copy did not complete.' }
} finally {
    docker compose up --build --no-deps -d --wait api-dev
}
docker compose run --rm --entrypoint python db-copy -c "import asyncio,asyncpg,db_copy as m
async def fingerprint(c):
 tables = await c.fetch(m.TABLES)
 sequences = await c.fetch(m.SEQUENCES)
 rows = [await c.fetchval('SELECT md5(string_agg(to_jsonb(t)::text,chr(10) ORDER BY to_jsonb(t)::text)) FROM '+m.qualified(t)+' t') for t in tables]
 ids = [await c.fetchrow('SELECT last_value,is_called FROM '+s['name']) for s in sequences]
 return rows,ids
async def verify():
 assert m.settings.APP_ENV == 'development'
 url=m.settings.DATABASE_ADMIN_URL
 src=m.settings.PG_DATABASE
 live=await asyncpg.connect(m.with_database(url,src),server_settings={'default_transaction_read_only':'on'})
 dev=await asyncpg.connect(url)
 assert await dev.fetchval('SELECT current_database()')==src+m.TEST_DATABASE_SUFFIX
 async with live.transaction(isolation='repeatable_read',readonly=True):
  before=await fingerprint(dev)
  origin=await fingerprint(live)
  assert before==origin
  print('PASS all committed development rows and sequence states match live.')
 await dev.close()
 await live.close()
asyncio.run(verify())"
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM iam.group_members), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes WHERE expires_at>now() AND revoked_at IS NULL AND uses<max_uses), (SELECT count(*) FROM catalog.items)"' sh $db
}
docker compose ps --format "{{.Service}} {{.Health}}"; docker compose config --services; docker compose -f zolverz-api-dashboard/compose.yaml config --services
```

After the committed copy the table contents and all sequence states matched. This comparison is specific to the time of review. Future dev activity will naturally diverge. The jobs do not run on normal startup. Earlier alternate-stack instructions in subscription-integration.md are historical only.
