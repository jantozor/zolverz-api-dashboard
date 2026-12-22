# Zolverz API Dashboard

[Recover a lost setup invitation](docs/construction.md#recover-initial-access) · [Design your first group-owned feature](docs/construction.md#decide-ownership-before-writing-sql)

[Optional shared Studio demo](docs/demo.md) includes Member invitations, manager resets and a midnight UTC worker. Normal installations leave it disabled.

Account maintenance is optional. Leave `PRIVACY_DATABASE_URL` blank to disable the scheduled worker. To enable it, follow the [IAM grants and optional Catalog cleanup instructions](docs/account-sales.md#scheduled-maintenance).

[Account recovery, optional mail, privacy worker, grouped Catalog and Sales](docs/account-sales.md) · [Development checks](docs/implementation/through-21.md)

This template serves a FastAPI application with OpenAPI documentation and an MCP endpoint backed by PostgreSQL/PostGIS. Docker Compose builds the API from this directory. You need Docker with Compose and a reachable PostgreSQL server with PostGIS installed. Python, pip, and the debugger run in Docker.

## Configure the API

1. Start PostgreSQL/PostGIS. If you use this repository within Zolverz Platform Template, start the database stack from the platform checkout with `docker compose -f compose.platform.yaml up -d --wait`. For a standalone checkout, supply your own PostgreSQL/PostGIS server and create the external Docker network with `docker network create zolverz` if it is missing. The example uses `postgres-db:5432` on that network.
2. From this API directory, copy `.env.example` to `.env` and fill in the values below. On Windows Command Prompt you can run `if not exist .env copy .env.example .env`. You can also use your file manager.

| Variable | Value |
| --- | --- |
| `PG_HOST`, `PG_PORT` | PostgreSQL server address and port. The platform stack provides `postgres-db:5432`. |
| `PG_DATABASE` | Live database name. Development appends `dev` with no separator. For example, `zolverz_api` and `zolverz_apidev`. |
| `PG_USER`, `PG_PASSWORD` | Application login and its password. The init job creates the login if it is missing. |
| `PG_ADMIN_USER`, `PG_ADMIN_PASSWORD` | Existing PostgreSQL administrator credentials for database jobs. For the platform stack, use its `POSTGRES_USER` and `POSTGRES_PASSWORD` values. |
| `AUTH_DOMAIN`, `API_AUDIENCE` | Auth0 tenant domain and API audience for authenticated requests. Health and OpenAPI can be checked without signing in. |
| `APP_ENV` | Compose selects `live` for the API and `development` for development and debugging. Only development registers generic REST insert, update and delete. |
| `ACCESS_MODE` | Use `enforce` in production. `report` logs permission refusals and continues. Use it only with isolated development data. |

```dotenv
PG_HOST=postgres-db
PG_PORT=5432
PG_DATABASE=zolverz_api
PG_USER=zolverzapi
PG_PASSWORD=change-me-api
PG_ADMIN_USER=zolverz_admin
PG_ADMIN_PASSWORD=change-me-admin
```

Enter passwords as plain values. Use single quotes in `.env` to preserve literal characters such as `$`. The application encodes credentials when it constructs the URLs.

Existing `DATABASE_URL` and `DATABASE_ADMIN_URL` settings still work. Each takes precedence over its corresponding user and password fields. Use an explicit server URL for connection options such as `sslmode`, and supply the application database name through `PG_DATABASE`.

Keep credentials in the API's private environment. Compose clears `PG_ADMIN_USER`, `PG_ADMIN_PASSWORD` and `DATABASE_ADMIN_URL` for the running API services. Database jobs can still use the administrator login. The optional maintenance connection uses its own restricted login.

Pydantic masks passwords and credential-bearing URLs when displaying settings and hides input values in formatted validation errors. The values in `.env` remain plain text. Never share that file, resolved Compose output or raw error details. [Adding a secret setting](docs/backend.md#secret-settings)

## Initialize development and live

Run these commands from this API directory after PostgreSQL is healthy. Each run creates its target database if needed and loads the application schemas. The first run also creates the shared runtime login if it is missing. For an existing login, use its current password.

```text
docker compose run --build --rm -e APP_ENV=development db-init
docker compose run --rm -e APP_ENV=live db-init
```

The initializer loads IAM, Catalog and [Sales](db/sales/README.md). [Review the SQL examples](docs/implementation/subscription-review.md) in isolation. [Subscription API and checkout](docs/subscriptions.md) require the current Sales and Catalog schema. Rerunning development initialization deletes data in the application tables it recreates. Live initialization requires an empty database. Keep the team-manager join code printed after a successful run private. Use a fresh development database when moving from the old domain schemas. The bootstrap does not migrate those schemas.

Sales includes [subscription features and periods](db/sales/subscriptions.md). PostgreSQL needs the bundled `btree_gist` extension. Only plan definitions are initialized. The example runs separately.

The [database extension guide](db/README.md) shows how to register another schema with `db-init`, add translated labels and choose which changes to audit.

Live applications use dedicated feature routes for changes. Generic table discovery and reads remain available to authorized callers through REST and MCP. Never put the runtime database login in a browser or mobile client. [Backend access and development tools](docs/backend.md#generic-tools-and-production)

## Copy live data into development

Run from the API repository or the parent. Use the existing PostgreSQL server and the same administrator settings as `db-init`. Initialize both databases first. Once they exist, copying needs no further initialization.

The on-demand `copy` profile follows the monorepo. **The following command replaces dev application data immediately**, including local sign-ins, memberships, codes, keys and history. Use trusted test data only. Pause dev writes and close any debugger session first.

```sh
docker compose --profile copy run --rm db-copy
```

For a rehearsal that rolls back after the transfer and row count checks, run

```sh
docker compose --profile copy run --rm -e CHECK=1 db-copy
```

Compose sets `APP_ENV=development` and `YES=1`. To require confirmation override the latter.

```sh
docker compose --profile copy run --rm -e YES=0 db-copy
```

Normal `docker compose up` skips this job. After editing the copy script or switching PostgreSQL client versions, add `--build` after `run`. To avoid concurrent changes during a refresh, stop dev writers and restart the API when done. A restart also reloads the permissions and feature registries.

```sh
docker compose stop api-dev
docker compose --profile copy run --build --rm db-copy
docker compose up --build -d --wait api-dev
```

[db_copy.py](db_copy.py) uses `pg_dump` on a read-only snapshot of `PG_DATABASE`. It selects the application schemas present on both sides. Public extension objects and dev-only schemas stay local. All tables inside shared schemas are emptied, including dev-only tables there. `pg_restore` renders the data and sequence statements, then `psql` applies them to `PG_DATABASE` plus `dev` in one transaction with truncation and row-count checks. Triggers are suppressed only for this restore because the source already includes history and derived rows. A failed transfer rolls back. Temporary files are removed with the job.

Keep source writes paused if you need exact sequence positions. The template uses table-owned sequences. The installed development schema must accept live rows. Additional columns should allow null or supply defaults. Renames, removed columns and changed relationships may require migrations. Use only trusted test data. Reconcile any changes to built-in permissions or roles after a copy. Real customer data and credentials require an approved sanitization workflow.

Only the `db-copy` image sets `PG_CLIENT=1`. Its `PG_CLIENT_VERSION` defaults to 18 and should match or exceed the server major version. No local installation is required.

After a copy, use an account that belongs to the source Platform group or redeem an unused source invitation in dev. The previous dev invitation is replaced. Run `db-seed` after copying only if you want additional development data.

If the original invitation is unavailable, an authorized local administrator can issue a fresh single-use code in pgAdmin. Open the Query Tool on **the development database only**, verify the database name below matches your configuration, and keep the result private. This adds a dev invitation after the copy.

```sql
BEGIN;
DO $$
BEGIN
    IF current_database() <> 'zolverz_apidev' THEN
        RAISE EXCEPTION 'Select the development database first';
    END IF;
END $$;
SELECT code, expires_at
FROM iam.create_group_code(
    iam.system_group_id(), 'member', iam.system_role('team_manager')
);
COMMIT;
```

## Test in development

Use the normal checkout and the initialized dev database. Both Compose entry points support the same command.

```sh
docker compose run --build --rm api-test
```

This runs [the subscription checks](tests/subscriptions.py) with enforcement enabled and synthetic login claims. It verifies the first manager, permissions, keys, MCP capability lookup, CSV, checkout, receipts, grants and renewal. The test uses a single dev transaction with savepoints, verifies deferred constraints, then rolls back the rows. PostgreSQL may leave gaps in generated IDs. Manual changes through the normal dashboard remain available for review. The job rejects live mode. No copy or seed is required before a normal test.

## Start the APIs

```text
docker compose up --build -d --wait
docker compose ps
```

| Service | Database | HTTP endpoint |
| --- | --- | --- |
| `api-dev` | `PG_DATABASE` plus `dev` | Host port `3003` maps to container port `8000` on all host interfaces. [Swagger UI](http://localhost:3003/docs) · [Health](http://localhost:3003/health) |
| `api` | `PG_DATABASE` | `http://api:8000` from containers on `zolverz`, including a reverse proxy |

Start just the development service with `docker compose up --build -d --wait api-dev`. For the live service, use `docker compose up --build -d --wait api`. Both health checks query their configured database.

## Extend the API

Follow the [backend extension guide](docs/backend.md) to define request models, authorize operations, register routers in `main.py`, expose approved MCP tools, or register a scheduled job.

## Development sample data

After development initialization, run this from the API checkout or the parent checkout. The command builds the current fixtures, loads them once, and removes the job container.

```sh
docker compose run --build --rm db-seed
```

In pgAdmin, open the development database (`PG_DATABASE` plus `dev`). Look for Northline Repair Co-op, its Berlin Workshop, a field watch and a workshop TV. The repair project and maintenance task show how Spanish and German translations carry their own JSON. You can run the seed again after editing a sample. Existing rows keep your edits and missing fixture rows are inserted. [Sample identities and pgAdmin checks](db/seed/README.md)

## Debug in VS Code

### 1. Start the debug container

Run this command from the API directory, where this repository's `compose.yaml` and `main.py` live. PostgreSQL must be running and the development database must already be initialized.

```text
docker compose run --build --rm --service-ports api-debug
```

Keep the terminal open while you debug. When Uvicorn reports that startup is complete, attach from VS Code. Press **Ctrl+C** in that terminal when you finish. Compose removes the container after it exits. To load edits to mounted files, end the session, run the same command again, and reattach.

If a previous detached session is still running, use `docker compose stop api-debug` before starting the foreground command so the debug ports are available.

The debug container exposes two host ports. VS Code attaches to **5678**. Send HTTP requests to **3004** to execute code in that container. Port **3003** serves the regular development API.

### 2. Configure VS Code to attach

With the **Python Debugger** extension installed, add this configuration to `.vscode/launch.json` in the folder open in VS Code. This example assumes you opened the API folder directly, with `main.py` at the top level in Explorer.

```json
{
  "version": "0.2.0",
  "configurations": [
    {
      "name": "Attach to API in Docker",
      "type": "debugpy",
      "request": "attach",
      "connect": { "host": "127.0.0.1", "port": 5678 },
      "pathMappings": [
        { "localRoot": "${workspaceFolder}", "remoteRoot": "/app" }
      ]
    }
  ]
}
```

If you opened the platform checkout in VS Code, use `"${workspaceFolder}/zolverz-api-dashboard"` for `localRoot`. Set `remoteRoot` to `"/app"` in either workspace. If you already have a `launch.json`, add the attach configuration to its `configurations` array. [VS Code debugging guide](https://code.visualstudio.com/docs/python/debugging)

### 3. Hit a breakpoint

1. Open `main.py` in the API folder. Set a breakpoint on the `return` line in `public_route()`.
2. Open **Run and Debug**, select **Attach to API in Docker**, and press **F5**.
3. Open or refresh [http://127.0.0.1:3004/](http://127.0.0.1:3004/). VS Code should pause on the return line. Use **F10** to step over or **F5** to continue.

### Troubleshoot

| What you see | Check |
| --- | --- |
| Connection refused when attaching | Check that the foreground terminal is still running the debug service. Use `docker compose --profile debug ps -a api-debug` to check the published ports. Match the debugger port to `connect.port` in VS Code. |
| The debugger attaches but the breakpoint stays hollow | Make sure `localRoot` is the folder that contains the API's `main.py`. Reload the VS Code window if it still shows the old mapping. |
| The breakpoint is solid but never hits | Request the debug API on port `3004` and use the route that contains the breakpoint. For `public_route()`, request `/`. |
| The container fails to start | Read the error in the foreground terminal. Check that PostgreSQL is healthy and the development database has been initialized. |

The debug service uses development, a single worker, and read-only mounts for the root API modules and `routers/`. Add a mount in `compose.yaml` for a new root module you want to edit from the host.

Change the debug host ports with `API_DEBUG_PORT` or `API_DEBUGGER_PORT` in `.env` as needed. Match the debugger port in VS Code when changing it.

### Optional detached session

Use this workflow when you want to close the terminal and keep the debug container running.

```text
docker compose up --build -d --wait api-debug
```

Use `docker compose restart api-debug` to load edits to mounted source files, then reattach in VS Code. Use `docker compose up --build -d --wait api-debug` after changing dependencies. Use `docker compose stop api-debug` when you finish. For startup errors, check `docker compose --profile debug logs --tail 50 api-debug`.

## Maintain the Docker build

Each API service uses the local build context. Docker includes the entire `routers/` directory, including nested packages and supporting files. Add any new runtime directories outside `routers/` to `.dockerignore` as needed. Keep credentials and local files outside included directories or exclude them explicitly.

See the [implementation plan](docs/implementation/PLAN.md) and [handoff](docs/implementation/FOLLOW_UP.md) for API decisions and verification.
