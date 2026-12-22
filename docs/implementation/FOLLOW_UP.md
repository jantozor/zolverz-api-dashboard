# API Dashboard handoff

## December 22 · Step 24 · Adoption and extension documentation

Owner authorized [Step 24](../construction.md). Document private invitation recovery, site ownership, audit, access and subscription checks. Obtain separate database and API approvals for a real feature. Steps 25–26 remain separate acceptance work.

Files include README.md, AGENTS.md, docs/construction.md, this handoff and PLAN.md. Updated db/README.md and docs/backend.md.

From this repository root `git diff --check` passed. A PowerShell scan from the parent using `Resolve-Path`, `Test-Path` and heading comparisons checked 28 relative references across the three new guides and balanced Markdown fences. Commands were compared with local Compose, SQL and source definitions. Documentation only. No runtime tests, data changes, commits or publication.

Next, after owner assignment for Steps 25–26, start with `docker compose config --services` from this root and compare the standalone and integrated entry points. Keep tests in development. Live, device, hosted and published-clone checks remain subject to owner approval and availability.

## December 22 · Steps 22–23 · Shared Studio

Owner approved the shared demo, confirmed that email hints must never assign privileges and kept both real logins under ordinary IAM. No shared identities were provisioned. The owner asked to restore development port 3003. The ignored API environment activates only the development database. The API has no database administrator URL. A separate operator worker owns the scheduled and queued restores.

Files include config.py, compose.yaml, .env.example, demo.py, db_demo.py, db_vitedash.py, access.py, db.py, main.py, mcp_server.py, routers/account.py, routers/users.py, routers/studio.py, tests/demo.py, tests/demo_reset.py and tests/studio.py. Updated README, AGENTS, db/seed/README, the plan and the [operating guide](../demo.md). No bootstrap, role, password, live fixture or volume changes.

The existing Studio manifest stores its generation, UTC day and pending flag. Only the installed group can reset. Catalog UUIDs and the original order and invoice numbers survive. Other internal Sales rows are regenerated. The API rejects stale forms and writes while a restore is pending. The database worker serializes restores with a transaction advisory lock, validates the graph before commit and leaves pending work intact on rollback.

**From the API root.** Both setup and reset entry points were exercised across the API and parent. Checks passed for permissions, repeat join, denial for Member and keys, wrong group, manifest protection, stale edits, daily catch-up, lock contention, mid-restore failure rollback, preserved private price, item, membership, deletion request and audit history. Synthetic settings checked masked URL forms, validation errors and absent operator credentials.

```powershell
docker compose config --quiet
docker compose run --build --rm -e DEMO_DATABASE=zolverz_apidev demo-reset
docker compose run --build --rm -v ./tests:/app/tests:ro db-seed -m tests.demo_reset
docker compose run --build --rm api-test python -m tests.demo
@'
from config import Settings, settings
from pydantic import SecretStr, ValidationError
from urllib.parse import urlsplit
assert not settings.DATABASE_ADMIN_URL.get_secret_value()
assert not settings.PG_ADMIN_PASSWORD.get_secret_value()
assert not settings.PG_ADMIN_USER
for direct in (True, False):
    s = Settings(APP_ENV='development',PG_DATABASE='example', PG_USER='app', PG_PASSWORD='privateMarker',
                 PG_ADMIN_USER='operator', PG_ADMIN_PASSWORD='privateMarker',
                 DATABASE_URL='postgresql://app:privateMarker@postgres-db:5432?sslmode=require' if direct else '',
                 DATABASE_ADMIN_URL='postgresql://operator:privateMarker@postgres-db:5432' if direct else '')
    for field in (s.DATABASE_URL, s.DATABASE_ADMIN_URL):
        assert isinstance(field,SecretStr)
        assert urlsplit(field.get_secret_value()).path == '/exampledev'
        assert urlsplit(field.get_secret_value()).password == 'privateMarker'
    assert 'privateMarker' not in repr(s) and 'privateMarker' not in s.model_dump_json()
try:
    Settings(SMTP_PORT='privateMarker')
except ValidationError as error:
    assert 'privateMarker' not in str(error)
else:
    raise AssertionError()
print('PASS URL sources, masking, errors and API operator credential isolation')
'@ | docker compose run --rm -T api-test python -
if ($LASTEXITCODE) {throw 'Configuration checks failed'}
docker compose run --rm -v ./tests:/app/tests:ro db-seed -m tests.demo_reset
```

**From the platform root.** Passed demo installation and repeat installation, subscription, Studio, IAM lifecycle, commerce, privacy exercises, disabled-demo route absence and runtime OpenAPI checks. The worker consumed an explicit development queue marker and restored 358 elements. The queue check below intentionally replaces the Studio sample. Run only on an authorized demo reset. Real Auth0 accounts were not used.

```powershell
docker compose run --build --rm -e DEMO_DATABASE=zolverz_apidev demo-install
docker compose config --quiet
docker compose run --build --rm api-test
if ($LASTEXITCODE) {throw 'API checks failed'}
docker compose run --rm api-test python -m tests.demo
if ($LASTEXITCODE) {throw 'Demo checks failed'}
docker compose run --rm api-test python -m tests.studio
if ($LASTEXITCODE) {throw 'Studio checks failed'}
docker compose run --rm api-test python -m tests.lifecycle
if ($LASTEXITCODE) {throw 'Lifecycle checks failed'}
docker compose run --rm api-test python -m tests.commerce
Get-Content -Encoding utf8 zolverz-api-dashboard/db/iam/01_example_privacy.sql | docker compose exec -T postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
if ($LASTEXITCODE) {throw 'Account example failed'}
Get-Content -Encoding utf8 zolverz-api-dashboard/db/catalog/02_example_privacy.sql | docker compose exec -T postgres-db psql -X -v ON_ERROR_STOP=1 -U admin -d zolverz_apidev
if ($LASTEXITCODE) {throw 'Catalog example failed'}
docker compose run --rm -e DEMO_DATABASE= api-test python -c "from main import app; assert not any(path.startswith('/api/demo/') for path in app.openapi()['paths']); print('PASS demo off')"
docker compose exec -T postgres-db psql -X -U admin -d zolverz_apidev -v ON_ERROR_STOP=1 -c "UPDATE catalog.elements SET data=data || jsonb_build_object('requested',true) WHERE group_id='7d4c7305-2bcf-43dd-b81a-586b40671ec3' AND key='vd_manifest_0' AND data ? 'generation';"
Start-Sleep -Seconds 8
docker compose exec -T postgres-db psql -X -U admin -d zolverz_apidev -c "SELECT data ? 'requested' AS pending, data->>'day' AS utc_day, (SELECT count(*) FROM catalog.elements WHERE group_id=e.group_id) AS elements FROM catalog.elements e WHERE group_id='7d4c7305-2bcf-43dd-b81a-586b40671ec3' AND key='vd_manifest_0';"
docker compose logs --tail 3 demo-worker
docker compose config --quiet
docker compose ps --format "{{.Service}} {{.State}} {{.Health}} {{.Ports}}"
docker compose exec -T api-dev python -c "import json,urllib.request; from config import settings; assert settings.demo_enabled and not settings.DATABASE_ADMIN_URL.get_secret_value(); spec=json.load(urllib.request.urlopen('http://127.0.0.1:8000/openapi.json')); assert all('/api/demo/'+name in spec['paths'] for name in ['status','join','reset']); print('PASS development OpenAPI and operator isolation')"
if ($LASTEXITCODE) {throw 'Development review failed'}
docker compose run --build --rm demo-install
if ($LASTEXITCODE) {throw 'Repeat installation failed'}
docker compose run --build --rm api-test python -m tests.demo
```

Remaining owner review covers Auth0 sign-in and the intended memberships in the development database. The first read before installation showed only the System account there. No role was inferred from an email. No permission to refresh from live. Wait for the next assignment.

## December 21 · Secret settings

The owner approved all three settings changes and deferred tests. Updated `config.py`, `db.py`, `db_init.py`, `db_seed.py`, `db_copy.py`, `db_vitedash.py` and `privacy_job.py` to protect both URLs and unwrap them at use. Enabled hidden validation inputs. In `compose.yaml` the API services also clear the administrator URL override. Updated README, AGENTS, docs/backend and the API plan. No environment file changes.

No tests or Compose commands run. After owner approval, check both URL sources, masking, validation errors and credential isolation with synthetic values. From the API and parent roots run `docker compose config --quiet` and from the parent run `docker compose run --build --rm api-test` against development. No refresh or live writes. Await owner review.

## December 21 · B1 · Maintenance functions by domain

Owner approved this bounded source change despite the low five-hour allowance and requested fresh initialization without compatibility support. Verification is deferred. This entry supersedes the earlier privacy namespace and historical check instructions.

- In `db/iam/01_schema_iam.sql` IAM owns the two triggers, due requests, delivery, erasure, account event redaction and expiry. In `db/catalog/02_schema_catalog.sql` Catalog owns selected item cleanup. Each file revokes restricted signatures after its broad grants. Maintenance summaries use `iam.redact_account_events`, `iam.expire_events` and `catalog.erase_item`. No aliases or migration.
- Updated `privacy_job.py`, `routers/account.py`, `.env.example`, `db/iam/01_example_privacy.sql` and the new `db/catalog/02_example_privacy.sql`. Updated README, AGENTS, db/README, db/iam/privacy, db/catalog/README, docs/account-sales and implementation plan and historical review notes in privacy-review and through-21.
- No verification commands run in any directory. No database or Compose changes applied to the running stack. No staging, commit or publication. No technical blocker. Wait for the owner's instruction. After approval, use the normal development bootstrap, reapply any optional worker grants, then run both owner rollback examples in development and check ordinary runtime denial and restricted worker access. Steps 22–23 remain unassigned.

## December 21 · Step 21 · Studio access and browser data

Updated tests/studio.py. From the parent root `docker compose run --build --rm api-test python -m tests.studio` passed. A synthetic account receives 403 without membership. With Member it sees Studio and links but cannot edit the example profile. Platform manager inherits a selectable Studio group and can edit the fictional record. The test read the saved label, then rolled back all test mutations. Sample installation remains. From the dashboard root the integrated review used `docker compose -f ../compose.yaml run --build --rm -T api-test python -m tests.studio --layout` as input to the local Chromium check. Keep its JSON in the transient review pipe. It contains demonstration records. The review does not export private IAM data, authentication credentials or personal workspaces.

The API assignment through Step 21 is complete. Next owner review of Studio in development. No authorization for scheduled resets or demo credentials in this assignment.

## December 21 · Step 19 · Supplemental Studio datasets

Extended db/seed/vitedash.json and db_vitedash.py with the original weekly contribution cells, counts, analytics series, pricing plans, comparison and example preferences. A version 1 Studio receives only these additions when the optional seed runs. Version 2 preserves deletions. Development rehearsal, application and access verification passed in the parent folder. Result 358 Catalog records and 11 orders.

```powershell
docker compose run --build --rm -e CHECK=1 db-seed db_vitedash.py
if ($LASTEXITCODE) {throw 'Rehearsal failed'}
docker compose run --rm db-seed db_vitedash.py
if ($LASTEXITCODE) {throw 'Installation failed'}
docker compose run --build --rm api-test python -m tests.studio
```

Continue dashboard verification.

## December 21 · Step 18 · Studio access verified

From the platform root `docker compose run --build --rm api-test python -m tests.studio` passed. New tests/studio.py uses the existing development fixture and rolls back. Before membership, the synthetic user had no Studio selection and received 403 from both APIs. After joining as Member, 295 distinct Catalog rows and 11 orders loaded, with no write permission. This assumes the optional seed. No permanent memberships added.

## December 21 · Steps 16–17 · ViteDash Studio

Implemented the separate development installer in db_vitedash.py, .dockerignore and db/seed/ (snapshot, license, README and 03_example_vitedash.sql). See [verification](through-21.md). No reset or user grants. Next connect the original Home and Profile to these rows.

From the platform root, all passed on development.

```powershell
docker compose run --build --rm -e CHECK=1 db-seed db_vitedash.py
docker compose run --rm db-seed db_vitedash.py
docker compose run --rm db-seed db_vitedash.py
Get-Content -Raw zolverz-api-dashboard/db/seed/03_example_vitedash.sql | docker exec -i postgres-db psql -X -v ON_ERROR_STOP=1 -U zolverzapi -d zolverz_apidev
docker compose run --build --rm api-test
```

Rehearsal rolled back. The installer committed once and preserved edits on repeat. Runtime SQL confirmed ORD-1048, Ava Martinez, AUD-1001, USD 349, five invoices including two settled, 16 documents, 21 linked messages, 16 folder memberships and 10 linked tasks. The subscription suite still passes with these offers.

## December 21 · Account, Catalog and Sales APIs

Implemented account state, export, fresh signup, moderation and delivery with the optional restricted worker. Added grouped Catalog, links, seller operations, snapshots, correction bit 14, scoped cleanup and generic read rules. [Guide](../account-sales.md) and [commands](through-21.md). Changed access.py, config.py, schemas.py, main.py, db.py, cron_job.py, privacy_job.py, routers/{account,users,subscriptions,catalog,sales}.py, IAM and Catalog SQL, compose.yaml, .env.example, tests/{lifecycle,commerce}.py, README.md and docs. Three development suites passed, including REST, MCP, keys, partial receipts and cross-group denials. Worker credentials, actual external services and concurrent sessions remain untested. Next connect the dashboard.

## December 21 · IAM consolidation

Resumed with allowance restored and paused the existing heartbeat. Owner approved through Step 21. Consolidated 04_schema_privacy.sql into db/iam/01_schema_iam.sql, moved the example to 01_example_privacy.sql, added protected retries, accepted delivery checks, new UUID registration and stale credential cutoff. Updated db_init.py, AGENTS.md, db/README.md, db/iam/privacy.md and lifecycle example. [Exact commands and evidence](through-21.md). Only additive changes applied in dev. Full destructive bootstrap rehearsal rejected by automatic approval review. Next implement human-only lifecycle and worker, then Catalog and Sales.

## December 20 · Step 07 approved, continuation through Step 21

Owner approved the recommendations and requested resumption in three hours. The first action is merging 04_schema_privacy.sql into 01_schema_iam.sql, updating db_init.py, examples and documentation, and verifying restricted grants and reloads in Docker. Then implement verified fresh registration after erasure, lifecycle, Catalog and Sales, connected demo data and original ViteDash pages through Step 21. Preserve the previous UUID as erased history. No old profile, grants, keys or memberships transfer. Keep automatic provisioning blocked for retired logins. See the updated plan for the owner's scope. Pause for material decisions only.

Verified one active local continuation in this thread (19ccc169-a33d-46eb-938f-3c67b2e1c680) at approximately 02:18 Europe/Berlin on December 21. Five-hour allowance 9% remaining, weekly 41% remaining at scheduling. Recheck both on wake. If still limited, retime the same task for 02:26 Europe/Berlin, five minutes after the reported 02:21 reset, or use the latest reset if it changes. Pause the repeating schedule when starting work. No implementation or database changes during this scheduling turn. Only parent and API docs/implementation/PLAN.md and FOLLOW_UP.md updated.

From the platform root, ran `git -C <repo> status --short` and `git -C <repo> diff --check` for `.`, `zolverz-api-dashboard` and `zolverz-vitedash-vite-antd-dashboard-template`. Existing changes in all three trees preserved. No whitespace errors. Keep the regular development database and Docker-only tests. No live writes, resets, staging, commits or publication.

## December 20 · Step 07 ready for database approval

[Owner walkthrough](../../db/iam/privacy.md) · [Exact commands, root working directory and results](privacy-review.md)

Added db/iam/04_schema_privacy.sql, 04_example_privacy.sql and privacy.md. Registered the module in db_init.py. Updated comments in 01_schema_iam.sql and 01_example_account_lifecycle.sql, db/README.md, AGENTS.md, this plan, handoff and evidence. Installed the module once on zolverz_apidev. Tested schema reload in a rollback transaction. The new owner-only example and ordinary role lifecycle and audit regressions passed. Account and audit counts remained 1 and 12. No live changes. Five regular services running. No staging, commit or publication.

The worker will attest to final mail acceptance and use a restricted connection. Old provider subject digests remain protected and unlinked to a UUID to block silent signups. Expiry is disabled until configured per action. Business cleanup is independent. See the contract for restore, re-registration, scope and retention decisions.

Next action is owner review of [04_example_privacy.sql](../../db/iam/04_example_privacy.sql) as the existing development owner. Wait for approval per AGENTS.md. No continuation while awaiting this decision. The owner requested remaining lifecycle, Catalog, Sales and original ViteDash integration. After approval and allowance check start Step 08 with human-only identity and recovery before onboarding, exclude both protected tables from generic discovery, retire hard delete and test denied actions. Mail delivery, scheduled erasure, backend contracts, dashboard and linked demo data remain pending.

## December 20 · Monorepo copy service alignment

Owner requested the same workflow as takekontrol-monorepo/api/db_copy.py. Changed db_copy.py, compose.yaml, dockerfile, README.md, AGENTS.md, the plan, development-copy.md and this handoff. The parent already extends the service. Only db-copy installs the PostgreSQL 18 tools. The copy profile sets YES=1. It uses pg_dump with a read-only exported snapshot and pg_restore to generate data-only statements. psql applies them with truncation and count checks in one development transaction. CHECK=1 rolls back. Preserve the existing schema, copy the intersection of application schemas, skip public and system schemas. New nullable or defaulted columns are allowed.

From the platform root in PowerShell, executed these checks. The first rehearsal caught a delimiter error in the target guard. Corrected and reran successfully. Both entry points verified 33 tables and 43 rows. The client tools reported 18.7 and the container reported YES=1 and development. Live mode and an unanswered optional prompt both exited 1 as expected. Five regular services stayed healthy. Baseline counts and sampled sequence states were unchanged. No additional committed refresh was requested or performed.

```powershell
docker compose --profile copy build db-copy
docker compose --profile copy run --rm --entrypoint sh db-copy -c 'pg_dump --version && pg_restore --version && psql --version && echo "YES=$YES APP_ENV=$APP_ENV"'
docker compose --profile copy --profile test config --quiet
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM iam.group_members), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes), (SELECT last_value FROM iam.audit_events_id_seq), (SELECT last_value FROM iam.group_members_id_seq)"' sh $db
}
docker compose --profile copy run --build --rm -e CHECK=1 db-copy
docker compose --profile copy run --rm -e APP_ENV=live -e CHECK=1 db-copy
docker compose --profile copy run --rm -T -e YES=0 db-copy
Push-Location zolverz-api-dashboard
docker compose --profile copy --profile test config --quiet
docker compose --profile copy run --build --rm -e CHECK=1 db-copy
Pop-Location
foreach ($db in 'zolverz_api','zolverz_apidev') {
    docker exec postgres-db sh -c 'psql -X -U "$POSTGRES_USER" -d "$1" -Atc "SELECT current_database(), (SELECT count(*) FROM iam.individuals), (SELECT count(*) FROM iam.auth_identities), (SELECT count(*) FROM iam.audit_events), (SELECT count(*) FROM iam.group_members), (SELECT count(*) FROM sales.subscriptions), (SELECT count(*) FROM sales.subscription_offers), (SELECT count(*) FROM iam.group_codes), (SELECT last_value FROM iam.audit_events_id_seq), (SELECT last_value FROM iam.group_members_id_seq)"' sh $db
}
docker compose ps --format "{{.Service}} {{.Health}}"; docker compose config --services; docker compose -f zolverz-api-dashboard/compose.yaml config --services
```

The previous transfer notes are historical. The next requested refresh is `docker compose --profile copy run --rm db-copy` after pausing dev writers. Keep live as a read-only source. No further work scheduled.

## December 20 · Step 06 approved, normal dev workflow restored

The owner requested a live-to-dev data refresh and dev-only tests. [Usage](../../README.md#copy-live-data-into-development) · [Exact Docker commands and outcomes](development-copy.md). Changed compose.yaml, db_copy.py, tests/subscriptions.py, routers/subscriptions.py, README.md, AGENTS.md, db/README.md, docs/backend.md, implementation plan, handoff and evidence. No schema, seed, host dependencies or credential edits. Preserve preexisting edits, including Compose seed configuration.

Both entry points passed copy rehearsals, configuration and the development test suite. Live mode and missing confirmation were refused. Injected failure restored dev state. The requested copy then replaced dev with 33 tables, 43 rows and 13 sequences from the read-only live source. Verified all rows and sequence states after commit. This removed one dev login and replaced its invitation. Use the existing unused source manager invitation or issue a dev-only one using the README. Test account sign-in through the ordinary dashboard with api-dev on port 3003. No new review stack or scheduled work. Await the next assignment.

## December 20 · Step 06 API ready for integrated review

Completed subscription work ahead of Step 07 at the owner's request. [API guide](../subscriptions.md) · [Exact Docker commands, test results and isolated review](subscription-integration.md). Changed access.py, schemas.py, main.py, routers/catalog.py, routers/subscriptions.py, tests/subscriptions.py, README.md, AGENTS.md, db/sales/subscriptions.md and the local plan, handoff and evidence. No database or seed edits. The regular platform databases lack the approved schema. Do not start this build against them or reset them. The isolated review API is on port 3004.

Use the manager invitation in the private logs of zolverz-pricing-init. Checkout derives a reserved immutable contact key from the signed-in person or managed group. Pseudonymous contact labels keep profile names out of frozen documents. Explicit renewals, seven-day invoices, manual payments and no automatic charges. Pending orders cannot yet be voided. Confirm these template choices with the owner. Free/Personal/Company CSV requires the feature and IAM read. Human-only management uses Platform all_tables and manage_managers. Global element endpoints now exclude group-owned contacts and SKUs. API tests passed on disposable development and live, plus first-manager onboarding on development. External authentication, business retention, general Sales routes and production migration remain open. No task scheduled at owner review. Next action is the owner walkthrough, then confirm the next assignment.

## December 20 · Step 06 integration in progress

Owner requested API and UI together. The first isolated development run passed checkout, payments, renewals, grants, cancellation, IAM, keys, MCP discovery and CSV. Changed access.py, schemas.py, main.py, routers/catalog.py, routers/subscriptions.py and tests/subscriptions.py. No schema changes. From the parent with disposable credentials in PowerShell, ran

```powershell
docker build -q -t zolverz-sub-api:qa ./zolverz-api-dashboard
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=live zolverz-sub-api:qa python db_init.py | Select-String 'Loading|successfully'
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e PG_ADMIN_USER=postgres -e PG_ADMIN_PASSWORD=$qaAdmin -e APP_ENV=development zolverz-sub-api:qa python db_init.py | Select-String 'Loading|successfully'
docker run --rm --network zolverz -e PG_HOST=zolverz-iam-revision-qa -e PG_DATABASE=subintegration -e PG_USER=reviewer -e PG_PASSWORD=$qaRuntime -e ACCESS_MODE=enforce -e APP_ENV=development -v "${PWD}/zolverz-api-dashboard:/app:ro" zolverz-sub-api:qa python -m tests.subscriptions
```

Continue with dashboard integration, final disposable dev and live checks and owner handoff. Only repeat development initialization on an isolated test database.

## December 20 · Step 06 subscriptions ready for owner review

The owner authorized Step 06 only. Use **subreviewdev** on **zolverz-iam-revision-qa** as **reviewer**. [Walkthrough](../../db/sales/subscriptions.md) · [Exact commands and evidence](subscription-review.md). The review database has three plans and zero subscriptions. Previous reviews remain available. No further work scheduled at the owner gate.

Added permanent feature bits, plan masks, SKU billing cycles and individual or group periods to db/sales/03_schema_sales.sql. Added 03_example_subscriptions.sql and subscriptions.md alongside it. Updated AGENTS.md, README.md, db/README.md, db/sales/README.md, PLAN.md and this handoff. No initializer, IAM, backend, frontend or seed edits. The existing loader runs this schema. The PostgreSQL server needs btree_gist. Paid periods require a settled invoice line and matching cycle. Complimentary periods require a reason and expiry. Non-overlap is per beneficiary. Cancellation stops intended renewal and leaves existing coverage unchanged. Authorization and provider workflows are deferred.

Docker passed seven examples clean and twice-seeded, reload, live guard, annual billing, concurrent overlap and grants checks. Only the separate subqadev contains the committed race sample. The next planned database stage after owner approval is Step 07, platform export, erasure and retention. Reread PLAN.md, check usage and trees, and confirm the next owner assignment before proceeding.

## December 20 · Step 05 simplified Sales SQL ready for owner review

Use **postingreviewdev** on **zolverz-iam-revision-qa** as **reviewer** in [pgAdmin](http://127.0.0.1:5050). Run the [Sales example](../../db/sales/03_example_sales.sql) in one tab. Review through section 5 or run the entire example for 32 expected rejections and a rollback. [Commands and evidence from the platform root](sales-simplification-review.md) supersede earlier Sales function, grant and review instructions. Do not reset or stop this temporary review server.

* Changed db/sales/03_schema_sales.sql, 03_example_sales.sql and its README. Confirming, allocating, issuing, translating and correcting use explicit transactions with inserts. The schema seals facts, defers header completeness until commit, applies ownership and price checks, restricts posted changes and retains the locked receipt operation. No Python, routes, Compose, IAM, Catalog SQL or seed changes.
* Updated AGENTS.md, README.md, db/README.md, db/catalog/README.md, docs/backend.md, the local plan, sales-design.md, this handoff and the new verification record. Future contributors should use the existing transaction helpers, verify every requested line and the real owner, and keep presentation, authorization, workflow and request validation in the backend.
* Isolated Docker passed fresh and repeat initialization, live guard, six examples clean and twice-seeded, 32 rejection checks, real deferred commit failures, competing transactions, combined invoicing, frozen terms and grant checks. No outstanding database test failures. Older review databases and application data were preserved. Existing live upgrades require a migration. No staging, publication or volume reset.
* Stop for owner approval. No scheduled continuation at this decision. After approval reread the local plan and handoff, check the working trees and allowance and start the next authorized stage. Step 06 covers independent subscription masks. Backend work is gated by database approval and an owner assignment.

## December 20 · Step 05 access revision ready for owner review

**Use grantreviewdev as reviewer on zolverz-iam-revision-qa.** Refresh Databases in [pgAdmin](http://127.0.0.1:5050). [Commands, exact targets and outcomes](runtime-grants-review.md) supersede earlier handler and privilege notes below. No database approval yet. No continuation while awaiting the owner.

* db_init.py now substitutes the quoted application role in trusted schema files. IAM, Catalog and Sales own their runtime grants. Audit and posted business history retain integrity restrictions. SQL no longer authorizes Sales by actor kind. The updated Sales example rejects a cross-seller correction. Backend routes must check human-only access before permitting payment confirmation or corrections. They are still pending.
* main.py mounts the routers/tables.py write tools only in development. access.py uses PROTECTED_TABLES with normal report behavior. All live application changes must use dedicated routes. The operator must keep ACCESS_MODE=enforce for live traffic. Updated .env.example, README.md, AGENTS.md, db/README.md, db/catalog/README.md, db/sales/README.md, docs/backend.md, the plan, the verification record and this handoff.
* Docker checks passed for both Compose models, route availability and MCP tool discovery, schema loading with a quoted role, effective grant checks, six rollback examples clean and twice-seeded, live guard, development reload and concurrent billing and receipts. No hosted identity or real payment checks. No platform volumes or existing review databases changed. The old SQL review servers remain available. No commits or publication.
* Next after joint approval, open PLAN.md in this repository and start Step 06. Keep feature masks separate from IAM permission grants. Do not expose Sales operations until Stage 6 checks the backend access rules.

## December 20 · Step 05 ready for joint owner review

**Stop at database approval.** The owner approved the implementation design. Ask for review of the working SQL before implementing Step 06. Open [the six examples and results](sales-review.md) on **zolverz-iam-revision-qa → salesreviewdev** as **reviewer** in [pgAdmin](http://127.0.0.1:5050). The server is temporary. Do not stop it or reload this review database. No continuation while awaiting the owner.

* Added [Sales schema](../../db/sales/03_schema_sales.sql), [rollback example](../../db/sales/03_example_sales.sql) and [access handoff](../../db/sales/README.md). Updated db_init.py, README.md, db/README.md, db/catalog/README.md, the local plan, sales-design.md, sales-review.md and this handoff. The preceding audit checkpoint records IAM, Catalog, seed and generic guard changes.
* The packaged three-schema Docker build passed development reload, fresh live and repeat refusal. Six examples passed clean and twice-seeded. A separate disposable salesguarddev holds only the committed race test fixtures. Two real connections verified duplicate billing and overpayment protection. A single two-line invoice retained the original merchant terms even after the terms were deleted. See [exact commands and outcomes from the platform root](sales-review.md) and [audit evidence](audit-review.md). One initial offline handler check lacked required environment variables. The rerun with placeholder values passed. Whitespace checks and relative documentation targets passed.
* Commercial records use fixed price versions, one buyer per order and complete-line allocations. Posted rows are protected by database grants. Document corrections append a revision for one language. The template supplies stored data for rendering, not archived PDF output. The normal seed leaves Sales empty. Generic writes are rejected. No new routes, external authentication, payment services, subscriptions, retention operations or UI work. Keep the current API away from group-owned element data until its access rules and models are updated.
* After owner approval start Step 06 in the API root. Reread PLAN.md and this handoff, check the allowance and working trees, then add separate subscription masks and a runnable database example. Step 07 handles privacy and configurable retention. The Stage 6 backend must enforce human correction and payment permissions. No stage, commit, push or publication.

## December 20 · Audit and Catalog checkpoint before Step 05

The owner approved selective auditing and [Sales](sales-design.md). This supersedes both pending decisions below. The next review covers IAM, Catalog and Sales together. No new approval is needed to implement Step 05. Steps 06 onward and API integration remain gated.

* IAM schema, account example and new [audit example](../../db/iam/01_example_audit.sql), db_init.py and access.py now protect the event log. Significant operations have explicit fields. Preferences stay on the person. Generic writes to audit history and Sales are blocked. Existing deployed databases were not touched. Scoped cleanup and configurable retention are due in Step 07.
* Catalog schema, both examples and the on-demand Catalog seed remove commercial relationships and orders and invoices from the enum. The item sample retains ID-based auditing. Revised AGENTS.md, README.md, db/README.md, db/catalog/README.md, db/seed/README.md, PLAN.md and this handoff. Align API type models and route access only after the database gate.
* [Exact Docker commands and results](audit-review.md) from the parent root include the original successful write probe, revised denials, trigger check, benchmark, development reload, live guard, five examples before and after the repeat seed and synthetic handler checks. No external authentication test. Use auditreviewdev as reviewer on zolverz-iam-revision-qa for this checkpoint. The original databases and the platform volumes remain in place.
* Next implement db/sales/03_schema_sales.sql and its example following the approved table contract, register after Catalog, restrict grants, verify in separate disposable databases and prepare the joint review. No subscription implementation, publication or volume reset.

## December 20 · Sales design decision before implementation

The owner accepted owner-scoped element keys and same-owner relationships, wants the commercial links absorbed into Sales, and requested a table-by-table decision before implementation. [Review the proposed tables and trade-offs](sales-design.md). No product model, translation arrangement, invoice allocation or audit redesign approved yet.

Initial Catalog, example, seed and db-init edits made before the clarification were reversed in place. The executing schema remains IAM then Catalog. The existing owner changes remain. Only the API plan, this handoff, the new proposal and the parent handoff are part of this design review. No database changes, runtime tests or deployments this turn.

From the API root, `git diff -- db_init.py db/seed/02_catalog.sql` had no content differences, `git diff -- db/catalog/02_schema_catalog.sql db/catalog/02_example_catalog.sql` showed the prior changes, and the relationship example matched the pre-edit copy. From all three roots, `git status --short` and `git diff --check` reviewed the working trees. Next confirm the decisions in the proposal before editing the bootstrap, examples or seed. No continuation while awaiting the owner.

## Audit scope review · Awaiting owner decision

Reviewed `db/iam/01_schema_iam.sql`, `db/catalog/02_schema_catalog.sql` and the runtime grants in `db_init.py`. A locale-only edit creates an `individuals.update` event with no visible business change. The runtime role holds UPDATE and DELETE on `iam.audit_events` despite its append-only description. Checked privileges only. No audit entry was edited or deleted. The first probe needed parentheses for the JSON operators. The corrected probe below rolled back on the disposable instance.

From the platform root in PowerShell, with the temporary server running:

```powershell
@'
BEGIN;
SELECT has_table_privilege(current_user,'iam.audit_events','UPDATE') AS update_allowed,
       has_table_privilege(current_user,'iam.audit_events','DELETE') AS delete_allowed;
WITH person AS (INSERT INTO iam.individuals (display_name,email,locale,time_zone)
    VALUES ('Review',uuidv7() || '@example.test','de','Europe/Berlin') RETURNING id)
SELECT set_config('iam.actor_id', id::text,true) FROM person;
UPDATE iam.individuals SET locale='en' WHERE id = iam.actor_id();
SELECT action, details->'old' ? 'locale' AS locale_logged,
       ((details->'old') - 'updated_at') = ((details->'new') - 'updated_at') AS no_visible_change
FROM iam.audit_events WHERE actor_id=iam.actor_id() AND action='individuals.update';
ROLLBACK;
'@ | docker exec -i zolverz-iam-revision-qa psql -X -U reviewer -d iamfinaldev -v ON_ERROR_STOP=1
```

Both privilege flags were true, locale_logged was false and no_visible_change was true. Next confirm event selection and protection of the audit table with the owner. The review did not change SQL or authorize Sales.

## December 20 · Terminal account status and calculated deadline

The owner selected empty strings for erased names and email, retained locale and timezone, and a request timestamp with a derived deadline. Updated `db/iam/01_schema_iam.sql` and `db/iam/01_example_account_lifecycle.sql`. The two status enums remain distinct and `iam.record_status` is unchanged. Normal SQL cannot insert, enter or edit the terminal state. The erasure operation remains Step 07.

The four examples passed on clean, seeded and reloaded development data in `iamfinaldev` on `zolverz-iam-revision-qa`. Fresh live initialization passed in `iamfinal` and the repeat correctly refused the target. An isolated fixture verified that a deleted account cannot recover. Database checks verified a 720-hour deadline across both Berlin clock changes and index eligibility. [Review steps, exact Docker commands and outcomes](iam-deleted-review.md).

Updated `db/README.md`, `docs/implementation/PLAN.md` and the earlier review pointer in `docs/implementation/iam-revision-review.md`. The current response retains both dates. Audit snapshots contain only the request timestamp. Changing the waiting interval would affect pending requests. `git status --short` and `git diff --check` were run from each repository root. No staging, commits, publication, volume changes or edits to previous review databases. No API or frontend changes.

**Owner gate** — review sections 4–7 of the lifecycle example and the Catalog relationships example on `iamfinaldev`. After approval start Step 05 by defining Sales SQL with its adjacent example. No continuation scheduled while awaiting review.

## December 20 · Lifecycle and audit review revision

Owner choices implemented in `db/iam/01_schema_iam.sql`. Keep both status enums and deletion dates. Recovery cancels a request via the status trigger. Distinct triggers guard insertion and deletion requests. Validate timezone names only on insert or a change, retaining SQLSTATE 23514 and the API constraint name. Centralize common audit exclusions across tables. Preserve IDs and structured changes. No column rename or automatic business data removal.

Updated `db/iam/01_example_iam.sql`, `db/iam/01_example_account_lifecycle.sql` and `db/catalog/02_example_catalog.sql`. Documented new-column review, audit scope and business ownership in `db/README.md`, `AGENTS.md` and `docs/implementation/PLAN.md`. Steps 07 and 08–11 will supply platform erasure, a scoped audit cleanup procedure and a restricted backend extension point. The business defines customer retention and deletion. No historical cleanup, API, seed or frontend changes this turn.

[Commands, timings and revised pgAdmin instance](iam-revision-review.md). All four examples passed as reviewer on fresh development, seeded development and after a reload. Live initialized and refused the repeat. Names and email stayed out of new audit snapshots. Recovery cleared both dates. In seven alternating batches, median deactivation plus recovery fell from 12.26 ms to 0.28 ms. Inserts still validate zones and measured 5.79 ms before and 5.95 ms after. The isolated timing server was removed. Original review servers and volumes are untouched. From each repository root `git status --short` and `git diff --check` passed. No staging, commits or publication.

**Next action** — inspect the updated examples on `zolverz-iam-revision-qa` in `revisiondev` and confirm the revised IAM and Stage 5B SQL. Only after owner approval start Step 05 Sales. No scheduled continuation at this gate.

## Owner review · IAM deletion and audit privacy

The owner requires erasing personal data while preserving historical individual and group IDs. Recorded the requirement in Step 07 of `docs/implementation/PLAN.md`. This was a review only. No SQL, application or seed changes. Stage 5B review is still open.

In an isolated PostgreSQL 18 container the lifecycle example passed. Both status enums take four bytes per value. Reactivation cleared both pending dates. The audit history retained request and deadline timestamps. Individual updates omitted the test name and email, but group inserts recorded the name and Catalog contact inserts recorded both name and JSON email. No real data used. The disposable container was removed. The existing review servers were untouched.

**Review decision** — consider storing one request timestamp with a derived 720-hour deadline and a separate terminal deletion state. Before erasure, review an explicit allowlist of safe audit fields across tables. Include old and new snapshots, older retained logs, provider login links and re-registration. Update the Catalog audit example that currently displays item names from event details. Stable UUIDs preserve links between events and cannot guarantee anonymity. No irreversible erasure function exists yet.

Reproduce from the platform root in PowerShell with Docker. The test uses disposable storage and no network.

```powershell
$qa = docker run --rm -d --network none --tmpfs /var/lib/postgresql -e POSTGRES_PASSWORD=$([guid]::NewGuid().ToString('N')) -v "${PWD}/zolverz-api-dashboard/db:/review:ro" postgis/postgis:18-3.6
if ($LASTEXITCODE -ne 0) {throw 'Could not start disposable database'}
try {
    for ($i=0;$i -lt 40;$i++){docker exec $qa pg_isready -h 127.0.0.1 -U postgres -q; if ($LASTEXITCODE -eq 0){break}; Start-Sleep -Seconds 1}
    docker exec -e PGOPTIONS='-c client_min_messages=warning' $qa psql -X -q -U postgres -v ON_ERROR_STOP=1 -c 'CREATE EXTENSION IF NOT EXISTS ltree' -f /review/iam/01_schema_iam.sql -f /review/catalog/02_schema_catalog.sql -f /review/iam/01_example_account_lifecycle.sql | Select-Object -Last 4
    if ($LASTEXITCODE -ne 0) {throw 'Schema or example failed'}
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
'@ | docker exec -i $qa psql -X -U postgres -v ON_ERROR_STOP=1
    if ($LASTEXITCODE -ne 0) {throw 'Probe failed'}
} finally {docker stop -t 3 $qa}
```

## Stage 5B · Steps 03–04 · December 20, 2026

**Ready for owner review in pgAdmin.** Step 02 was approved for continuation. IAM stays unchanged. After the allowance reset, extended [02_schema_catalog.sql](../../db/catalog/02_schema_catalog.sql) with scoped keys, optional immutable group ownership, contact kinds, four types and validated links. Added [02_example_relationships.sql](../../db/catalog/02_example_relationships.sql) and linked it from the original `02_example_catalog.sql`. Updated `db/README.md` and `db/catalog/README.md` with review steps, link rules and the Stage 6 access contract. The original seed and db-init registration are unchanged.

[Docker commands, results and review connection](catalog-relationships-review.md). Both development reload and live repeat refusal passed on the new isolated server. All four examples passed with and without development fixtures. The final example includes message sender and conversation links, 14 elements, 13 links, 17 expected rejections and a targeted cascade. The rollback left no Catalog elements or links. No application services, existing databases, volumes or code outside the SQL and documentation were changed. No staging, commits or publication.

From each repository root `git status --short` showed 17 parent, 39 API and 117 frontend entries after the two new files. `git diff --check` passed. The one-time continuation was deleted at this approval gate. The allowance was 84% remaining for both windows before handoff.

**Next action** — inspect the [connected records example](../../db/README.md#review-catalog-relationships-in-pgadmin) in `catalogqadev`. Confirm owner-scoped keys, strictly same-owner links and the [single-target rules](../../db/catalog/README.md#directed-links). On approval, start Step 05 by defining the Sales schema and adjacent runnable example, then register it after Catalog in db-init. Keep one source for customer and invoice references. Sales must preserve price snapshots and historical lines. No API rollout of group elements until Stage 6 implements owner checks.

## 2026-12-20 · Steps 03–04 / Stage 5B authorized, awaiting allowance reset

The owner reviewed Step 02, authorized work on Catalog and asked to leave IAM unchanged. The five-hour allowance had 16% remaining on wake, below the 20% start threshold. The weekly window had 87% remaining. Updated the existing continuation in this thread for 04:49 CET on December 20 (five minutes after the reported 04:44 reset). Confirmed active in Codex. Only this handoff and the parent handoff changed. No implementation or Docker checks started.

From the platform root, `git status --short` in each repository showed 17 parent, 37 API and 117 dashboard entries. From the API root, `Get-Content AGENTS.md`, `Get-Content docs/implementation/PLAN.md -First 10` and `Get-Content docs/implementation/FOLLOW_UP.md -First 11` identify the SQL review boundary. Recheck both allowances and all three trees when resuming.

Next read db/README.md and db/catalog, implement optional ownership and constrained relationships with contacts, orders, projects and conversations. Add inline expected results in the companion example, verify in separate disposable Docker storage and pause for owner pgAdmin approval. Preserve existing volumes and Step 02 review server. No staging, publication, Sales or backend changes.

## 2026-12-19 · Step 02 / Stage 5A · awaiting owner review

Updated [IAM bootstrap](../../db/iam/01_schema_iam.sql), added the [account lifecycle example](../../db/iam/01_example_account_lifecycle.sql), and documented SQL and backend boundaries in [db/README.md](../../db/README.md#review-the-account-lifecycle-in-pgadmin). [Verification commands, review server and results](iam-lifecycle-review.md). In the API root `git diff --check` passed. No runtime application, seed or existing database was changed.

Other active members, including inherited members, require handover. Solo groups archive and reopen with their manager. Personal keys stay revoked and grants remain available after recovery. A deletion request reserves 720 hours from the explicit request. A retry preserves that deadline. Direct hard delete is rejected. Existing status-based access blocks ordinary access. The current backend is not lifecycle-aware yet. Use only a disposable database for this stage.

**Next action:** owner runs the companion in pgAdmin and reviews the results. After approval continue with Step 03, optional Catalog ownership and relationships. Final export/erasure and historical migration are Step 07. Human-only recovery, administrator route changes, generic filters and outbound delivery are Step 08. Full-stack acceptance remains open.

## 2026-12-19 · Step 01

Updated AGENTS.md, [PLAN.md](PLAN.md) and this handoff. The master's numbered sequence supersedes the earlier Stage 4 pause. Read-only inspection from this repository with `git status --short` confirmed existing edits. No index changes. The five-hour window remained above the pause threshold. Next implement Step 02 only. The existing active-manager guard blocks even solo managers. Preserve key revocation and replace that guard. No backend changes before database approval.

Updated 2026-12-10 (Europe/Berlin).

**Owner verified the seed.** Scope continues with backend work only. From the parent checkout, a disposable PostGIS 18/3.6 container with tmpfs storage was used with the development API image and test-only database settings. Ran the image's Python entry point with `db_init.py`, `db_seed.py`, then an inline FastAPI TestClient probe. The probe used a preverified test subject linked to Maya in the disposable database. Anonymous group discovery returned 401. Maya discovered the workshop and read its seeded TV. A private group was absent from discovery, listing it returned 403, and looking up its item ID from the workshop was denied. Real Auth0 sign-in remains unverified. Next backend assignment is owner-selected.

**Development seed completed.** The previous cutover had stopped with the retired seed loader and generator intact. Replaced them with `db_seed.py`, `db/seed/01_iam.sql` and `db/seed/02_catalog.sql`. Updated the seed guide, API README, Compose service, build context and component plan. Both phases run under the runtime role in a single transaction using the schema-init lock. Next manual check: run `docker compose run --build --rm db-seed` against your initialized development database and inspect the [pgAdmin queries](../../db/seed/README.md).

From the API checkout, used `docker compose --env-file .env.example -p zolverz-seed-review-1210 -f compose.yaml -f -` with an isolated stdin override pointing both jobs to a temporary PostGIS 18/3.6 service on a project-private network. Ran `up -d --wait seed-postgres`, `build db-init db-seed`, `run --rm -T db-init`, and `run --rm -T db-seed`. SQL checks via `exec -T seed-postgres psql -X -Atq -v ON_ERROR_STOP=1 -U zolverz_admin -d zolverz_apidev` found 3 demo people, 2 demo groups, 2 items, 2 elements and 4 translations per entity family. Confirmed Maya's inherited co-op membership, regional language fallback and empty translated JSON. Renamed the TV, recorded the audit count and repeated `run --rm -T db-seed`. The edited name, row counts and audit count were preserved. `run --rm -T -e APP_ENV=live db-seed` refused as expected. Removed the disposable project with `--profile '*' down -v`. Both parent and standalone Compose configurations passed `docker compose config --quiet`.

**Earlier catalog language check.** The preceding API work moved localized lookup language to the optional `X-Language` header and trimmed model exports. The disposable `zolverz-catalog-header-check` project verified omitted and explicit language, invalid language rejection, item and generic read scopes, and discovery and use of all fourteen MCP operations.

**Stable element keys and reusable API rules.** Updated catalog schema and examples, `schemas.py`, `access.py`, `routers/catalog.py`, agent and database guides, and the backend extension guide. Elements require an immutable and globally unique key. Translation requests use `Lang`, `LangName`, `LangNameDesc` and `LangNameDescData`. `TABLE_RULES` owns the platform-read rule and `Access.require_catalog_item` owns the locked parent lookup. Preserved IAM ownership helpers, `PERSONAL_TABLES` and `TEAM_READS_ALL`; removed the retired result check. From the API checkout, used `docker compose --env-file .env.catalog-key-rules-check -f compose.yaml -f - -p zolverz-catalog-key-rules-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` and `run --rm -T -e APP_ENV=live db-init` passed. `psql -X -q -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed. After `up --build -d api-dev`, `docker exec -i <api-dev-container> python -` ran the inline REST/MCP probe. The successful rerun used the existing `table` response field for discovery. It verified key validation and generic-write protection, matched table discovery and reads, translation behavior and all fourteen MCP calls. Person checks used preverified identity fixtures. Cleaned up with `--profile '*' down` and removed both disposable env files. Existing databases were not changed. For a deployed database, add and backfill keys with a versioned migration before switching clients. Next template assignment remains IAM/catalog seeds.

**IAM and catalog API cutover.** Removed the evidence, definitions, records, improvement and survey routers, their request models, access rules, error messages and domain SQL. Removed IAM group creation's optional geography and the evidence cron job. Added `routers/catalog.py`, fourteen REST/MCP operations, matching generic read scopes, and the backend extension guide. Kept the deferred seed sources and job. CORS now defaults to the local frontend origin. From the API checkout, disposable Compose projects `zolverz-catalog-api-check`, `zolverz-catalog-permission-check` and `zolverz-catalog-mcp-check` used fixture files `.env.catalog-api-check`, `.env.catalog-permission-check` and `.env.catalog-mcp-check` respectively, with an isolated stdin override with `docker compose --env-file <fixture> -f compose.yaml -f - -p <project>`. In that context, `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` and `run --rm -T -e APP_ENV=live db-init` passed. `up --build -d --wait --wait-timeout 130 api api-dev` brought up both services. Ran an inline FastAPI TestClient probe via `docker exec -i <api-dev-container> python -`. It covered OpenAPI, API-key CRUD, person and key authorization, both IAM group-creation paths, generic scope, JSON fallback and audit. The person tests used preverified Auth0 claims as a fixture. The external Auth0 handshake was not exercised. A full MCP probe found missing request bodies on unfiltered lists. Made list bodies optional and reran `up --build -d api-dev` and the probe. All fourteen tools were invoked successfully through `/mcp`, including unfiltered lists, and unauthorized calls were denied. Removed the test projects with `--profile '*' down` and removed their env fixtures. Parent `docker compose config --quiet` passed. Next assigned API work is to replace the legacy seed with IAM/catalog data. Frontend and whole-platform acceptance remain open.

**Backend-only section documented.** Updated the catalog section heading and the API agent instructions, database guide and plan. Functions used by database objects stay with their feature even when the backend calls them too. From the API checkout, compared `Get-Content -Raw -Encoding utf8 db/catalog/02_schema_catalog.sql` before and after the edit with comment-only lines removed. Executable SQL matched exactly, so the preceding disposable Docker results apply. Next, review the database example before backend work.

**Backend functions at the end of the catalog schema.** Moved both label lookups below the trigger declarations in `db/catalog/02_schema_catalog.sql`. Updated the database guide and agent instructions to distinguish dependency-ordered internal helpers from the final backend-facing section. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-functions-check -f compose.yaml -f - -p zolverz-catalog-functions-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` twice passed. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed and rolled back. The disposable project and fixture were removed. Next, review the database example before backend work.

**Catalog SQL ordering.** Matched the geography example's drop and declaration layout in `db/catalog/02_schema_catalog.sql`. Documented the convention in `AGENTS.md` and `db/README.md`. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-order-check -f compose.yaml -f - -p zolverz-catalog-order-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` twice passed. `run --rm -T -e APP_ENV=live db-init` passed once and refused the initialized database on repeat. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed and rolled back. Piping sections 1 and 2 and `COMMIT` into `psql -Xq -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev` preserved both elements and all three element translations. Removed the disposable project and fixture. Next, review the catalog database example before backend work.

**Platform-wide elements.** Removed group ownership from `catalog.elements` and `catalog.element_translations`, retained parent-ID cascade, indexed type and ID, and configured audit events without a group. Items retain their group scope. Updated the companion SQL, database guide, backend contract and plan. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-global-check -f compose.yaml -f - -p zolverz-catalog-global-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` twice passed. `run --rm -T -e APP_ENV=live db-init` succeeded once and refused the initialized database on repeat. Both targets lacked group columns on the element tables and retained item group ownership. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed, including orphan rejection, actor-only audit, cascade, and full rollback. Sections 1 and 2 followed by `COMMIT` kept the two elements and three translations. The disposable fixture was removed. Next, review the SQL and proposed platform-team authorization before implementing the API cutover.

**Typed catalog database ready for owner review.** Added the 17-value element enum, group-owned elements and translations, object-only JSON data and row-based localized lookup in `db/catalog/02_schema_catalog.sql`. Updated the companion example, database guide, catalog backend contract and implementation plan. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-elements-check -f compose.yaml -f - -p zolverz-catalog-elements-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` twice passed. `run --rm -T -e APP_ENV=live db-init` passed on first use and refused the initialized database on repeat. Queried `enum_range(NULL::catalog.element_type)` in both targets. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed with expected locale, JSON, constraint, timestamp, audit and cascade results. Verified the full rollback and a separate commit through section 2 with `psql -Xq -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev`; the commit kept two typed elements and three translations. Removed the disposable project and fixture. Next, review the SQL example in pgAdmin and obtain database approval before adapting routes, request schemas, access rules, cron or MCP. User databases were untouched.

**Catalog example with recognizable products.** Updated `db/catalog/02_example_catalog.sql`, the database guide and plan. The Digital Watch and Smart TV show stored translations, lookup fallback, expected constraint rejections, timestamp and audit triggers, and a delete scoped to the watch. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-products-check -f compose.yaml -f - -p zolverz-catalog-products-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init` and `run --rm -T -e APP_ENV=development db-init` passed. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` matched the expected product, timestamp, audit and cascade results. The full example rolled back. Piped sections 1 and 2 and `COMMIT` into `psql -Xq -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev` and verified two items and three translations persisted. Removed the disposable project and fixture. Next, review these results in the owner's development database before backend work.

**Interactive catalog example.** Removed role creation and switching from `db/catalog/02_example_catalog.sql`. Added a stored item and translations grid before fallback and deletion and documented commit and rollback in the database guide and agent instructions. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-play-check -f compose.yaml -f - -p zolverz-catalog-play-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init` and `run --rm -T -e APP_ENV=development db-init` passed. `psql -X -A -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev -f /tmp/02_example_catalog.sql` returned both expected rows and rolled back. Piped sections 1 and 2 followed by `COMMIT` into `psql -Xq -v ON_ERROR_STOP=1 -U step2_runtime -d zolverz_step2dev` and confirmed both translations persisted. Removed the disposable project and fixture. Next, inspect the stored translations and review the fallback separately in the development database.

**Default language and bootstrap scope.** Added immutable `iam.default_language()`, defaulting to English. Catalog returns the base label directly for default and omitted requests and rejects default-language rows in translations. Removed the legacy `catalog.allowed` drop. Updated the example, database guide, backend handoff, agent instructions and plan. From the API checkout, used disposable prefixes `docker compose --env-file .env.catalog-language-check -f compose.yaml -f - -p zolverz-catalog-language-check` and `docker compose --env-file .env.catalog-bootstrap-check -f compose.yaml -f - -p zolverz-catalog-bootstrap-check` with isolated stdin overrides. In both, `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init` and `run --rm -T -e APP_ENV=development db-init` passed. `psql -X -A -v ON_ERROR_STOP=1 -U step2_admin -d zolverz_step2dev -f /tmp/02_example_catalog.sql` passed for English and again after setting the constant to Spanish in the disposable database. Both runs verified default reads with no translation-table SELECT grant. In the second fixture, created a superseded helper, reran development init and checked that `to_regprocedure('catalog.allowed(uuid,varchar)')` still resolved. Removed both projects and their fixture files. Next, review the base-label and translation behavior in the catalog example before backend work.

**Expected SQL results documented.** Added result tables for translation fallback, audit attribution and cascade deletion to `db/catalog/02_example_catalog.sql`. Updated the database guide and API agent instructions. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-result-check -f compose.yaml -f - -p zolverz-catalog-result-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init` and `run --rm -T -e APP_ENV=development db-init` passed. Copied the example into the PostgreSQL container and ran `psql -X -A -v ON_ERROR_STOP=1 -U step2_admin -d zolverz_step2dev -f /tmp/02_example_catalog.sql`. Each documented row matched actual output and rollback left no item or example role. Removed the disposable project and fixture. Next, direct the owner to the example in pgAdmin for database approval.

**Catalog example paired with its schema.** Replaced the separate check with `db/catalog/02_example_catalog.sql`, a plain SQL companion for pgAdmin or psql. Updated the database guide, catalog handoff and plan. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-example-check -f compose.yaml -f - -p zolverz-catalog-example-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and the development and live `run --rm -T -e APP_ENV=… db-init` jobs passed. Copied the example into the PostgreSQL container and ran `psql -X -v ON_ERROR_STOP=1 -U step2_admin -d zolverz_step2dev -f /tmp/02_example_catalog.sql` twice. Both runs reported success. Queries after each run confirmed no example role, catalog rows or item audit events persisted. Removed the disposable project and fixture. Next, run the companion example in the owner's development Query Tool and confirm the database before backend work.

**Catalog database contract ready for approval.** Removed catalog row-level policies and added cleanup for the old helper during development reloads. Updated the catalog SQL checks, extension guide, backend handoff and plan. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-integrity-check -f compose.yaml -f - -p zolverz-catalog-integrity-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and the first `run --rm -T -e APP_ENV=development db-init` and `run --rm -T -e APP_ENV=live db-init` passed. Loaded the previous catalog SQL via container `psql -X -q -v ON_ERROR_STOP=1 -U step2_admin -d zolverz_step2dev` and confirmed its helper and eight policies existed. The next development init removed all of them. A repeated live init refused the existing target. `psql -X -q -U step2_admin -d zolverz_step2dev -f /tmp/catalog.sql` passed with a copy of `db/checks/catalog.sql`. The disposable Compose project was removed with `--profile '*' down`. Next, request owner review of the [catalog contract](../../db/catalog/README.md) before adapting REST, generic access, MCP or seed.

**Catalog integrated with db-init.** The ordered list in `db_init.py` now installs IAM and catalog. Removed the standalone installer, updated the catalog SQL, database guide, policy checks, README and plan. From the API checkout, used disposable prefix `docker compose --env-file .env.catalog-final-check -f compose.yaml -f - -p zolverz-catalog-final-check` with an isolated stdin override. `build db-init`, `run --rm -T -e APP_ENV=development db-init` twice, and `run --rm -T -e APP_ENV=live db-init` on a fresh target succeeded. A live repeat refused the existing schema. Inside the disposable PostgreSQL container, `psql -X -q -U step2_admin -d zolverz_step2dev -f /tmp/catalog.sql` ran the repository's `db/checks/catalog.sql` successfully, including language fallback, row visibility, item audit and zero translation audit events. The disposable project was removed. Next, review the catalog contract before adapting routes and seed.

**SQL template ready for schema review.** Added `db/template.sql`, `db/catalog/02_schema_catalog.sql`, `db/checks/catalog.sql` and `db/README.md`. The existing IAM schema installs independently of the earlier business schemas. The example uses its group permissions, transaction identity, timestamps and audit trigger. The existing Python file list and seed still serve the original application. From this API checkout, mounted `db` read-only as `/db` in a disposable, network-isolated `postgres:18` container. Inside it, `createdb -U postgres -T template0 platform_test`, `psql -Xq -U postgres -d platform_test -f /db/template.sql` and `psql -Xq -U postgres -d platform_test -f /db/checks/catalog.sql` passed. A repeat install exited 3 at the intended existing-IAM guard. The container was removed. Next, review the IAM/catalog boundary with the owner before changing API initialization, grants, routes or seed. Upgrade tooling and production-scale benchmarks remain open.

**Development schema reload.** Development reruns the ordered SQL in `db_init.py`. Live retains the empty-target guard. Updated the API README and plan. From the API checkout, used `docker compose --env-file .env.schema-reload-check -f compose.yaml -f - -p zolverz-schema-reload-check` with an isolated stdin override. With that prefix, `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and the first `run --rm -T -e APP_ENV=development db-init` and `run --rm -T -e APP_ENV=live db-init` passed. Repeating them recreated the development tables and refused the initialized live database. PostgreSQL table comments verified that development recreated its table and live preserved its table. `--profile '*' down` removed the test services and network, and the fixture env file was removed. Use the README's development command for the next local schema reload.

**Original initialization restored.** The owner removed the reset requirement for both environments. Restored the original empty-target guard and Docker entry point in `db_init.py` and `compose.yaml`, and updated the README and plan. From the API checkout and its parent, `docker compose --profile init config --no-env-resolution --format json` resolved to `python db_init.py` and `git diff --check` passed. No database was changed. Use the README's plain `db-init` commands when setting up fresh targets. The earlier reset verification below is historical.

**On-demand database rebuild.** Added `db-init --reset` in `db_init.py` and `compose.yaml` and documented the live and development workflows in `README.md` and the plan. The initializer serializes database setup on the configured server. Regular init refuses an existing application schema and points to the reset flag. Reset drops and recreates the selected database, reloads the ordered schemas and grants, and prints a fresh team-manager join code. PostgreSQL blocks the drop while other sessions are connected. The owner's databases were left intact.

From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, the disposable prefix was `docker compose --env-file .env.db-reset-check -f compose.yaml -f - -p zolverz-db-reset-check` with an isolated stdin override and PostgreSQL on tmpfs. With that prefix, `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `build db-init`, and `run --rm -T -e APP_ENV=development db-init` passed. `run --rm -T -e APP_ENV=live db-init` passed on first use and refused the initialized database on repeat. `run --rm -T -e APP_ENV=live db-init --reset` refused an active PostgreSQL session, then passed after it disconnected. PostgreSQL queries confirmed the live marker was deleted, the IAM schema returned, and the development marker survived the live reset. `run --rm -T -e APP_ENV=development db-init --reset` also restored the schema and cleared its marker. `up --build -d --wait --wait-timeout 130 api api-dev` brought both APIs up healthy. `--profile '*' down` removed the test services and network and the temporary env file was removed. When the owner wants to rebuild a local target, follow the [reset commands](../../README.md#rebuild-an-existing-api-database) from the Compose project that started its API.

**API Docker verification passed.** The active API builds and starts in Docker with separate development and live databases. Follow the [API README](../../README.md) to initialize new databases or start the development service. Seed execution and live Auth0 verification remain open.

**Platform database startup.** The API README now points platform checkouts to `docker compose -f compose.platform.yaml up -d --wait` for starting just PostgreSQL and pgAdmin before API initialization. The standalone API instructions still use this directory's `compose.yaml`.

**Zolverz favicon.** Copied the existing Zolverz dashboard icon into API `static/favicon.ico`, added it to `.dockerignore`'s allowlist, and added a public `GET` and `HEAD` route at `/favicon.ico` in `main.py`. The API can serve the icon from the standalone checkout. From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, the disposable Compose prefix was `docker compose --env-file .env.favicon-check -f compose.yaml -f - -p zolverz-favicon-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `run --build --rm -e APP_ENV=development db-init`, and `up --build -d --wait --wait-timeout 130 api-debug` passed. `Invoke-WebRequest` confirmed HTTP 200 for GET and HEAD and `image/vnd.microsoft.icon` for GET. The GET bytes matched the dashboard icon by SHA-256, and `Invoke-RestMethod` confirmed OpenAPI omits the favicon route. `--profile '*' down` removed the disposable services and network. The next local debug build includes the icon.

**Foreground debugger workflow.** The API README and plan now recommend `docker compose run --build --rm --service-ports api-debug` for normal debugging and document detached sessions as optional. From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, the disposable Compose prefix was `docker compose --env-file .env.foreground-debug-check -f compose.yaml -f - -p zolverz-foreground-debug-check` with an isolated stdin override. After `--profile qa up -d --wait --wait-timeout 160 qa-postgres` and `run --build --rm -e APP_ENV=development db-init`, the documented foreground command published both ports. `--profile debug ps -a api-debug` showed the healthy one-off container, the debug HTTP endpoint returned 200, and a debugger socket accepted a connection. `docker stop <one-off-container-id>` ended the process and a label-filtered `docker ps -aq` confirmed Compose removed it. Use the README command for the next local debug session.

**VS Code workspace mapping.** The owner's local platform-root `.vscode/launch.json` mapped the platform folder to `/app`. Corrected its `localRoot` to the API subfolder and expanded the API README with both workspace layouts, the debugger and HTTP ports, a breakpoint walkthrough, and troubleshooting commands. The Python Debugger extension was present. From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, `docker compose up --build -d --wait --wait-timeout 120 api-debug` passed. `docker compose --profile debug port api-debug 5678` and `docker compose --profile debug port api-debug 8000` returned host loopback ports 5678 and 3004. `Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 http://127.0.0.1:3004/health` returned `{"status":"ok"}`. From the platform root, a Windows-mode Debug Adapter Protocol probe piped to `docker exec -i -e "ZOLVERZ_DEBUG_TEST_LOCAL_ROOT=<resolved-localRoot>" api-debug python -` set a breakpoint using the corrected Windows source path, paused at `main.py:231`, resumed to HTTP 200, and disconnected. The next local action is to select **Attach to API in Docker** in VS Code and open `http://127.0.0.1:3004/` with the README breakpoint set.

**Editable PostgreSQL credentials.** Updated `.env.example`, `config.py`, `compose.yaml`, `db_init.py`, the API README, and the API plan. The default configuration uses separate host, port, application credentials, and administrator credentials. Each explicit legacy URL takes precedence for its connection. Compose clears the administrator fields for `api`, `api-dev`, and the inherited `api-debug` service.

From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, the disposable Compose prefix was `docker compose --env-file .env.step2-check -f compose.yaml -f - -p zolverz-api-step2-check` with an isolated stdin override. The initial QA fixture interpolated a literal dollar sign in the PostgreSQL password supplied through the YAML override. Moving the disposable passwords into single-quoted dotenv values corrected the test setup. `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `run --build --rm -e APP_ENV=development db-init`, and `run --rm -e APP_ENV=live db-init` passed. `up --build -d --wait --wait-timeout 130 api api-dev api-debug` passed. The in-container Python probe authenticated using split fields with reserved characters, verified explicit URL precedence and query options, confirmed administrator fields were empty in all API services, and returned HTTP 200 on `/health` and `/openapi.json`. `docker compose --env-file .env.example --profile '*' config --no-env-resolution --format json` confirmed `api-dev` still publishes `3003:8000`. Use the README's credential fields for new local configurations. Dashboard integration remains the next platform assignment when assigned.

**Single ordered schema list.** Changed `db_init.py`, `config.py`, the API README, and this repository's implementation plan. `SCHEMA_FILES` is the only initializer list a developer edits to add a schema file. PostgreSQL's catalog supplies the named schemas for both the empty-target guard and the runtime grants. Removed the unused `PG_HOST`, `PG_PORT`, `PG_USER`, and `PG_PASSWORD` settings. The connection URLs supply those values.

From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, the disposable Compose prefix was `docker compose --env-file .env.step2-check -f compose.yaml -f - -p zolverz-api-step2-check` with an isolated stdin override. `--profile qa up -d --wait --wait-timeout 160 qa-postgres` started PostgreSQL. `run --build --rm -T -e APP_ENV=development --entrypoint python db-init -c "<probe>"` wrote a temporary eighth SQL file, appended its path to `SCHEMA_FILES`, and called the initializer. `run --rm -e APP_ENV=live db-init` installed the regular schema list, and a second live invocation refused the existing schema. `up --build -d --wait --wait-timeout 130 api api-dev api-debug` passed. In-container probes reported HTTP 200 on `/health` and `/openapi.json` for all three services, verified the development runtime role could read and insert into the new schema, and verified the extra schema was absent in live. The env file included all four legacy keys with an invalid `PG_PORT`, and the URL-based connections succeeded. `--profile '*' down` removed the test services, and the disposable env file was removed. Use the README commands for new target databases. The next platform assignment remains dashboard integration when assigned.

**Standalone documentation and dev port.** Preserved the owner's `api-dev` mapping of host port `3003` to container port `8000`. Moved the API implementation plan and verification history into this repository, updated `README.md` and `AGENTS.md`, and linked to this record from the platform handoff. From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, `docker compose --env-file .env.example --profile '*' config --no-env-resolution --format json` resolved `api-dev` to `3003:8000` with no host IP restriction. `git diff --exit-code -- compose.yaml` confirmed the working copy matched the owner's staged Compose file. Relative links in the four API docs resolve within this checkout.

**Router build context.** The owner requested including the whole `routers/` directory. Simplified the API `.dockerignore` to a single `!routers/` rule and documented how to include new runtime directories in the API README. From `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`, `docker build -q -f dockerfile .` passed. A temporary nested `routers/` text file was present in the image and a root `.env.*` test file was absent, verified with `docker run --rm --entrypoint sh <image> -c 'test -f "$1" && test ! -e "$2"' sh <included-path> <excluded-path>`. Removed both test files.

**API Docker scope.** The owner designated the ignored API proposal as reference and chose the active root API modules and SQL files. Changed `{compose.yaml,dockerfile,.dockerignore,.env.example,requirements.txt,db_init.py}` and added the API `README.md` and `AGENTS.md`. The two explicit init runs provision the target database and application login, apply the initial SQL transactionally, and refuse an existing application schema. Live and development API services run with the app credentials. The debug service targets development, publishes loopback ports, and mounts the current API modules. Seed SQL, generator, and loader were untouched.

Checks ran from `C:/Users/jz/source/repos/zolverz-platform-template/zolverz-api-dashboard`.

| Command | Outcome |
|---|---|
| `docker build -t zolverz-api-step2-check:local -f dockerfile .`, `docker run --rm --entrypoint python zolverz-api-step2-check:local -m pip check` | Docker built the Python 3.14 image and reported no broken requirements. `docker run --rm --entrypoint sh zolverz-api-step2-check:local -c 'find /app -type f \| sort'` showed the seven schema files, seed inputs, and application modules. It excluded the proposal, env files, local docs, and editor files. |
| `docker compose --env-file .env.step2-check -f compose.yaml -f - -p zolverz-api-step2-check --profile "*" config --quiet` | Validated the services with a disposable env file and stdin override for isolated container names, network, ports, and in-memory PostgreSQL. `config --services` with no profile listed `api` and `api-dev`. |
| With the same test project and override, `--profile qa up -d --wait --wait-timeout 160 qa-postgres`, `run --build --rm -e APP_ENV=development db-init`, `run --rm -e APP_ENV=live db-init` | Both initialized the intended database from a fresh PostgreSQL instance. Repeating the live init exited with the existing-schema refusal. |
| With the same test project and override, `up --build -d --wait --wait-timeout 130 api api-dev api-debug` | All three services became healthy. An in-container Python probe confirmed the live/dev/dev database mapping, PostGIS 3.6.4, non-superuser access, an empty admin URL, and HTTP 200 on `/health` and `/openapi.json`. The published debug socket accepted a host loopback connection. |
| With the same test project and override, `up --build -d --wait --wait-timeout 130 api-debug` and `$dap \| docker exec -i <api-debug-container-id> python -` | The Debug Adapter Protocol probe attached to debugpy, stopped at the expected line in bind-mounted `/app/main.py`, resumed, and observed HTTP 200. |

Use the API README to run the first-time dev and live jobs against the parent stack when ready. Each test run cleaned up its own containers and network using `--profile '*' down`, and removed its temporary env file. Seed execution and live Auth0 credentials were outside scope.

Final `git diff --check` passed in the parent and API checkout. From the API checkout, `docker compose --env-file .env.example --profile '*' config --no-env-resolution --quiet` also passed against the example configuration.

## Catalog enum coverage, 2026-12-12

Extended db/seed/02_catalog.sql to include one realistic record per catalog.element_type and added a coverage query to db/seed/README.md. From the parent, ran a disposable postgis/postgis:18-3.6 server with tmpfs storage, then ran db_init.py once and db_seed.py twice using the API seed image with the current db/seed directory mounted read-only. The query `SELECT cardinality(enum_range(NULL::catalog.element_type)), count(DISTINCT type), count(*) FROM catalog.elements` returned 17, 17, 17. Removed the disposable database. To add the missing examples to an existing development database, run `docker compose run --build --rm db-seed`.
