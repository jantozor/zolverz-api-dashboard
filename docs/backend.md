# Extend the backend

For a concrete [site inspection handoff](construction.md#hand-off-to-the-backend), follow one record from its group constraint to its API checks.

## Secret settings

Use Pydantic `SecretStr` for passwords, tokens, private keys and connection URLs that can include credentials. For an optional integration, declare the setting in `config.py` and use a blank placeholder in `.env.example`.

```python
PAYMENT_API_TOKEN: SecretStr = SecretStr("")
```

Keep derived credentials wrapped too. For example, `Settings` stores the complete database URL as a `SecretStr` even when it builds the URL from separate PostgreSQL fields. Unwrap it only where a parser or client needs the actual string.

```python
conn = await asyncpg.connect(settings.DATABASE_URL.get_secret_value())
```

Using `str(secret)` returns a masked value. Keep `hide_input_in_errors=True` for formatted validation errors. Avoid logging raw inputs, unwrapped values or structured validation errors that may contain inputs. Supply administrator credentials only to jobs that need them.

## Feature workflow

1. Run the new feature's SQL companion example in the normal development database initialized by `db-init`. Present the results for database approval. [Database workflow](../db/README.md#verify-the-database-contract)
2. Define request models in `schemas.py`. Inherit from `RequestModel` to reject unknown fields and from `UpdateModel` for partial edits. List identifier fields in `key_fields` and pass `changes()` to the write helper. Export models in `__all__` when a router relies on wildcard imports. Use `db_enum("schema.type")` for PostgreSQL enums so OpenAPI and MCP receive the database values.
3. Add a feature router under `routers/` with stable operation IDs, `VerifyAuth` and shared error responses. Use the existing `Caller` dependency. Check the actual owning group for rows addressed by ID. Scope the query or write to that same group. For platform-wide records, use `require_team` with the relevant permission. Keep generic reads in `access.py` aligned with feature reads. Use `db.transaction(caller)` for audited writes and reuse `crud.py` for single-row writes where its scope is sufficient.
4. Import the router in `main.py` and call `app.include_router(...)` above the MCP mount. Register its feature tag in `openapi_tags`. After REST permissions are verified, tag the operations intended for MCP with `mcp`. Verify authorized and denied calls with both people and API keys. [Catalog example](../routers/catalog.py)

Add your deployed frontend origin to the CORS allowlist in `main.py`. The template starts with the local Vite origin.

## Reuse request and write patterns

- Use `Lang` for a translation addressed by language, `LangName` for a translated name, `LangNameDesc` for name and description, and `LangNameDescData` when the translation also stores a JSON object. Combine the model with the parent's ID model. A label lookup can accept an omitted language or the platform default. Save default-language fields on the parent. PostgreSQL rejects translations in that language.
- Use `KEY_PATTERN` and `KEY_HINT` for stable keys such as `repair_invoice`. Require the key at creation and leave it out of update bodies. Mirror format, uniqueness and immutability in PostgreSQL so direct SQL and generic tools follow the same rules.
- Use `crud.create`, `crud.update`, `crud.delete`, or `crud.upsert` when authorization is complete and the operation fits a single-row write. These helpers create the audit transaction. For a lookup and write that must share a transaction, use `db.transaction(caller)` with `db.insert_row`, `db.update_rows`, or `db.delete_rows`. Preserve the owner in the write filter. In an upsert, `model_dump(exclude_unset=True)` preserves omitted fields while passing explicit `null` or `{}` through. For reads, use `db.fetch_json` for parameterized SQL and `db.call_function` for the backend functions declared in the feature schema.

## Choose how to write

For one record, reuse the existing CRUD helpers. For a header, its lines and a frozen version, validate and authorize first, then use one `db.transaction(caller)` connection for every statement. Compare requested and inserted rows before commit. Several helpers that each open their own transaction cannot provide that guarantee. Compare the [Sales transaction boundary](../db/sales/README.md#where-the-transaction-starts-and-ends) with [the implemented routes](../routers/sales.py).

## Define access for a feature

For a group-owned record, follow `Access.require_catalog_item`. Look up the actual owner by row ID, compare it with the selected group, and check the operation's permission. Do this inside the same transaction as the write and lock the parent if its ownership needs to remain stable. For translations, derive the owner from the parent and include it in the write. Use `require_owner` and `require_owners` for features whose rules include personal ownership. Review their Platform-group read behavior before reusing them.

Keep generic reads in `TABLE_RULES` in `access.py`. Both `readable_tables()` and `scope_for()` consult this registry:

| Rule | Use |
|---|---|
| `_IN_WORKING_GROUP % "read"` | Only rows in the selected group when the caller holds `read` there. |
| `None` | Every row is available to an authenticated caller. Use for deliberately shared reference data. |
| No entry | Generic access falls back to the existing `all_tables` requirement. |

`TEAM_READS_ALL` lets the Platform team bypass row scopes on explicitly reviewed tables. Leave team-only tables such as the two element tables out of `TABLE_RULES`. Generic access uses `all_tables` in the Platform group. Dedicated element operations still check the permission for that operation. List tables requiring dedicated operations in `PROTECTED_TABLES` for the development tools. This list has no effect on reads.

### Generic tools and production

The shared router exposes `POST /api/tables` and `POST /api/select` for REST and MCP. In `main.py` only `APP_ENV=development` mounts the second router with `/api/insert`, `/api/update` and `/api/delete`. They never receive the MCP tag. Use a dedicated authenticated feature endpoint for every application write. Reuse the internal database helpers in that endpoint.

In enforcement mode generic development writes require `all_tables` and the appropriate `write` or `delete` bit in the Platform working group. Protected tables are refused even for that team. Report mode logs refusals and continues. It can disclose rows and allow changes. Only use it with isolated development data. Production requires `APP_ENV=live` and `ACCESS_MODE=enforce`. Neither setting substitutes for the other. The operator is responsible for both.

In each new feature, test real owner resolution and person versus API key restrictions in the backend. The database login is shared. Its grants limit the kinds of statements the service can run and protect stored invariants. Session actor and key identifiers provide attribution only.

## Request a localized label

Catalog lists and ordinary writes use the stored default-language fields. For a localized label call, send only the item or element UUID in the POST body and set `X-Language` on the request. Omit the header to use the default and skip the translation lookup. MCP forwards `X-Language` from the HTTP request. Translation save and remove operations take an explicit `lang` in the body to identify the row they change.

## Schedule a backend job

Add a `Job` to `JOBS` in `cron_job.py`. Give it a unique name, a daily Berlin time, a SQL statement or procedure call, and a timeout if the default is unsuitable. The FastAPI lifespan starts and stops the scheduler. The scheduler uses a PostgreSQL advisory lock to coordinate workers. The existing `system_key_groups` job is the IAM example. Exercise new SQL against the development schema before adding its job.
