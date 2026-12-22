# Shared Studio demo

A clean installation needs no demo settings or jobs. The optional **ViteDash Studio** is a shared fictional workspace. Keep real business data outside it. The operator owns its installation. People sign in through the usual Auth0 tenant. Existing IAM permissions apply in every group.

## Run locally

Initialize the development database first. Set these values in the API checkout's private `.env`. Use the actual development database name, including the `dev` suffix.

```dotenv
ACCESS_MODE=enforce
DEMO_DATABASE=zolverz_apidev
```

From either the platform or API root run the following.

```sh
docker compose run --build --rm demo-install
docker compose up --build -d --wait api-dev demo-worker
docker compose ps
```

The installer reuses the [optional seed](../db/seed/README.md). Repeating it keeps shared edits. It adds a synthetic workspace owner without a login. It never creates Auth0 accounts, promotes people or modifies their Platform roles. The full database name prevents accidental activation on the other API sharing this environment file. Leave `DEMO_DATABASE` blank in ordinary deployments.

Enable Showcase and configure public login hints in the frontend only. Email hints prefill Auth0. Users still authenticate and the usual IAM provisioning and permissions determine access. Verify the intended accounts have memberships **in the target database**. The first operator of a new database uses its private one-time Team Manager code. Protect this code and never share administrator credentials with visitors. A real Platform manager retains access outside Studio. Use a dedicated demo deployment with fictional data for public evaluation.

## Invitation and restore

The dashboard's `/join?studio=1` is an open invitation for signed-in people. Opening it makes no changes. On confirmation, `POST /api/demo/join` derives the person from the verified login, targets the installed Studio and inserts the built-in Member role only if no direct membership exists. It cannot grant an arbitrary role. Existing direct roles and permission overrides stay in place. Ordinary private invitations still use their original fragment codes.

`POST /api/demo/status` returns the group, current generation, pending state and reset capability. Only a human with both `manage_group` and `delete` in Studio may submit `POST /api/demo/reset`. The API returns 202 for a queued request. It cannot run the operator SQL. API keys cannot join or reset. The worker checks for requests and a changed UTC date every five seconds. It handles missed midnight runs on restart. A pending request stays queued on failure. If queued for longer than expected, inspect the worker and retry after correcting the cause.

```sh
docker compose logs --tail 30 demo-worker
docker compose up --build -d --wait demo-worker
```

An operator can restore immediately without the dashboard. **This discards everyone's edits inside Studio.**

```sh
docker compose run --build --rm demo-reset
```

A restore deletes only Studio Catalog items, elements, translations, links and their scoped Sales records in dependency order. It retains IAM, memberships, private workspaces, audit history, subscriptions and Platform offers. Studio element UUIDs and the original order and invoice numbers stay stable. Internal versions, line, price and payment IDs can change. Reload after a reset.

The worker and jobs use the database operator connection in separate containers. The web services clear all administrator credentials. Restrict access to the jobs and their environment. The dashboard never receives those credentials. For an explicitly dedicated hosted demo, select `DEMO_ENV=live` in the Compose project environment and set the API's `DEMO_DATABASE` to that demo database's exact name. Run the jobs only against dedicated sample data. Local tests always use development.

## Extending the example

- [demo.py](../demo.py) reserves the Studio owner and manifest, protects the workspace and checks the generation inside the transaction. [routers/studio.py](../routers/studio.py) exposes the human workflow. Keep changes in the normal authenticated transaction with `db.transaction(caller)`. Register any new read operations in the read list.
- Send `X-Group-Id` and `X-Demo-Generation` from the state used to render an edit. MCP forwards the same header. A mismatch or pending restore returns 409. Discard stale forms and reload. Never replay a write automatically.
- [db_demo.py](../db_demo.py) serializes restores with an exclusive advisory lock. The generation, request and last UTC day live on the protected manifest. Extend cleanup for new dependent records, scope every query to Studio and keep the seed and validation inside the same transaction. Never truncate shared tables, rewind sequences or select records by email or actor.
- Run [the read-only example](../db/seed/03_example_vitedash.sql) as the development owner after restoration. Compare the connected orders and invoices, then confirm the unrelated group and membership have survived.

From the API root with the demo installed, the following checks use development and roll back their test changes.

```sh
docker compose run --build --rm api-test python -m tests.demo
docker compose run --build --rm -v ./tests:/app/tests:ro db-seed -m tests.demo_reset
```

## Disable the demo

Stop the optional worker, clear `DEMO_DATABASE`, disable Showcase and clear the public login hints, then recreate the API and frontend. Existing data remains. Stop the worker before reinitializing or copying development.

```sh
docker compose stop demo-worker
```
