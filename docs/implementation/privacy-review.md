# Step 07 · December 20 development verification

[Review instructions and backend contract](../../db/iam/privacy.md) · [Current SQL exercise](../../db/iam/01_example_privacy.sql)

The recorded commands below predate B1. The current bootstrap defines account maintenance in IAM and item cleanup in Catalog. Use the linked exercise for the current version.

Run from the platform root in PowerShell. These are historical verification commands for this checkout. For normal owner review use only the example in pgAdmin. PostgreSQL ran in Docker. No live writes, resets, new databases, staging or publication.

## Prerequisites and initial rehearsal

The development owner was admin. The ordinary runtime was zolverzapi. There was one individual and 12 audit events. The first rehearsal loaded only the new module and the exercise in a rollback transaction **before installation**.

```powershell
docker compose ps --services --status running
docker exec postgres-db psql -X -U zolverzapi -d zolverz_apidev -Atc "select current_database(), current_user, tableowner from pg_tables where schemaname='iam' and tablename='individuals'; select count(*) from iam.individuals; select count(*) from iam.audit_events;"
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$ddl = (Get-Content -Raw zolverz-api-dashboard/db/iam/04_schema_privacy.sql).Replace('{{APP_ROLE}}','zolverzapi')
$example = Get-Content -Raw zolverz-api-dashboard/db/iam/04_example_privacy.sql
"BEGIN;`n$ddl`n" + $example.Replace('BEGIN;', '') | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
```

## Bootstrap and reload rehearsal

Loaded the four schema files twice in one transaction on development, ran the privacy exercise, then rolled back. Repeated after installation with the final example. Passed both times. This checks SQL ordering and repeated initialization without committing a destructive dev reload. It does not execute the Python provisioning or team code steps.

```powershell
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$files = Select-String -Path zolverz-api-dashboard/db_init.py -Pattern '"(db/[^"]+_schema_[^"]+\.sql)"' | ForEach-Object { $_.Matches[0].Groups[1].Value }
if ($files.Count -ne 4) { throw 'Check the schema list' }
$bundle = ($files | ForEach-Object { (Get-Content -Raw "zolverz-api-dashboard/$_").Replace('{{APP_ROLE}}','zolverzapi') }) -join "`n"
$example = Get-Content -Raw zolverz-api-dashboard/db/iam/04_example_privacy.sql
"BEGIN; SET LOCAL client_min_messages=warning; SET LOCAL lock_timeout='3s';`n$bundle`n$bundle`nSET LOCAL client_min_messages=notice;`n" + $example.Replace('BEGIN;', '') | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev -q
```

## One-time development installation

Applied only the new module to the existing development baseline. The guard deliberately refuses a second installation. The module committed. The example rolled back. Mira's provider, Planner key name and one grant appeared in the export. Her erased row retained de and Europe/Berlin, the Studio was archived, and the same-named Catalog contact survived. Missing, stale, early and future mail acceptance, cancellation, an active colleague, direct updates, reattachment, recovery and silent provisioning were covered. Scoped redaction and expiry passed.

```powershell
$OutputEncoding = [Text.UTF8Encoding]::new($false)
$ddl = (Get-Content -Raw zolverz-api-dashboard/db/iam/04_schema_privacy.sql).Replace('{{APP_ROLE}}','zolverzapi')
$example = Get-Content -Raw zolverz-api-dashboard/db/iam/04_example_privacy.sql
$guard = @'
BEGIN;
DO $$ BEGIN
    IF current_database() <> 'zolverz_apidev' OR to_regnamespace('privacy') IS NOT NULL
       OR to_regclass('iam.erasures') IS NOT NULL OR to_regclass('iam.retired_logins') IS NOT NULL THEN
        RAISE EXCEPTION 'Only apply once to the existing development baseline';
    END IF;
END $$;
'@
"$guard`n$ddl`nCOMMIT;`n$example" | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
```

## Ordinary login and regression checks

The runtime could provision a synthetic login and export the account. It had no access to the maintenance schema or protected tables. The direct erasure call was denied. Lifecycle and audit examples passed, counts returned 1, 12, 0, 0. Five normal services remained running.

```powershell
$OutputEncoding = [Text.UTF8Encoding]::new($false)
@'
BEGIN;
DO $$
DECLARE p uuid;
BEGIN
    IF has_schema_privilege(current_user, 'privacy', 'USAGE')
       OR has_table_privilege(current_user, 'iam.erasures', 'INSERT,SELECT')
       OR has_table_privilege(current_user, 'iam.retired_logins', 'SELECT,DELETE')
       OR EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'privacy'::regnamespace
                  AND has_function_privilege(current_user, oid, 'EXECUTE')) THEN
        RAISE EXCEPTION 'Runtime privilege leak';
    END IF;
    p := iam.provision_login('test|' || uuidv7(), uuidv7() || '@example.test', true);
    IF iam.account_export(p) IS NULL THEN RAISE EXCEPTION 'No export'; END IF;
    BEGIN
        PERFORM privacy.erase_account(p, now(), now());
        RAISE EXCEPTION 'Runtime erased an account';
    EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'Worker access denied as expected'; END;
END $$;
ROLLBACK;
'@ | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev
if ($LASTEXITCODE) {throw 'runtime check failed'}
foreach ($file in '01_example_account_lifecycle','01_example_audit') {
    Get-Content -Raw "zolverz-api-dashboard/db/iam/$file.sql" | docker exec -i postgres-db psql -qX -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev -o /dev/null
    if ($LASTEXITCODE) {throw $file}
}
docker exec postgres-db psql -X -U admin -d zolverz_apidev -Atc "select (select count(*) from iam.individuals),(select count(*) from iam.audit_events),(select count(*) from iam.erasures),(select count(*) from iam.retired_logins)"
docker compose ps --status running --services
```

## Repository checks

```powershell
foreach ($repo in '.', 'zolverz-api-dashboard', 'zolverz-vitedash-vite-antd-dashboard-template') {
    Write-Output $repo
    (git -C $repo status --short).Count
    git -C $repo diff --check 2>&1 | Where-Object {$_ -notmatch 'LF will be replaced'}
    Write-Output $LASTEXITCODE
}
$root = '.'
$reviewFiles = 'docs/implementation/FOLLOW_UP.md','docs/implementation/PLAN.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
$root = 'zolverz-api-dashboard'
$reviewFiles = 'docs/implementation/FOLLOW_UP.md','docs/implementation/PLAN.md','docs/subscriptions.md','README.md','AGENTS.md','db/sales/subscriptions.md','docs/implementation/subscription-integration.md','db/README.md','db/iam/privacy.md','docs/implementation/privacy-review.md'
foreach ($file in $reviewFiles) {
    $path = Join-Path $root $file
    foreach ($match in [regex]::Matches((Get-Content -Raw -LiteralPath $path),'\]\(([^)#]+)')) {
        $ref = $match.Groups[1].Value
        if ($ref -notmatch '^https?://' -and -not (Test-Path -LiteralPath (Join-Path (Split-Path $path) $ref))) { Write-Output "$file -> $ref" }
    }
}
```

No real SMTP, provider deletion, simultaneous sessions, live migration, external backup restore or production scheduler was tested. The receipt is supplied by a trusted worker, which is still pending. Before shipping, test the worker with a dedicated role, cancellation during delivery, recovery before onboarding, retries and the scoped maintenance API. Decide retention periods and re-registration explicitly. The existing db-init image needs rebuilding before future initialization from this source.
