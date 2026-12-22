"""Connection pool, table metadata and helpers for building safe SQL."""
import json
import re
from collections.abc import AsyncGenerator, Iterable
from contextlib import asynccontextmanager
from typing import Any, Sequence
from uuid import UUID


import asyncpg
import schemas
from config import settings
import demo

_pool: asyncpg.Pool | None = None

# {"schema.table": {column: exact SQL type}} loaded from the PostgreSQL catalog at startup:
# every table and view of the app's schemas. Who may use which is decided in access.py.
schema: dict[str, dict[str, str]] = {}
# The app's schemas: every schema of the database but PostgreSQL's own and public, where the
# extensions keep their tables (PostGIS: spatial_ref_sys...). A new schema file needs no setting.
NOT_APP_SCHEMAS = ("pg_catalog", "information_schema", "public")
app_schemas: list[str] = []
# {"schema.enum_type": [labels]} for every database enum, e.g. "catalog.element_type".
# Columns can use enum types from another schema.
enums: dict[str, list[str]] = {}
permissions: list[dict[str, Any]] = []

class QueryError(Exception):
    """A mistake the caller can fix (unknown table/column, too many rows...). Returned as HTTP 400."""


async def connect() -> None:
    """Connect to the database based on APP_ENV setting.

    settings.DATABASE_URL, as config.py builds it: DATABASE_URL (the server) + "/" + PG_DATABASE with
    APP_ENV live, or + "/" + PG_DATABASE + "dev" with APP_ENV test (dbapp, dbappdev)
    """
    global _pool
    _pool = await asyncpg.create_pool(
        dsn=settings.DATABASE_URL.get_secret_value(),
        min_size=settings.POOL_MIN,
        max_size=settings.POOL_MAX,
        command_timeout=settings.COMMAND_TIMEOUT,
    )
    await load_schema()


async def disconnect() -> None:
    if _pool is not None:
        await _pool.close()


def get_pool() -> asyncpg.Pool:
    if _pool is None:
        raise RuntimeError("Database pool is not initialised")
    return _pool

async def load_schema() -> None:
    rows = await get_pool().fetch(
        """
        SELECT n.nspname || '.' || c.relname AS table_name,
               a.attname AS column_name,
               format_type(a.atttypid, a.atttypmod) AS sql_type   -- schema-qualified when needed
        FROM pg_namespace n
        JOIN pg_class c ON c.relnamespace = n.oid
        JOIN pg_attribute a ON a.attrelid = c.oid
        WHERE n.nspname <> ALL ($1::text[])
          AND n.nspname NOT LIKE 'pg\\_%'
          AND c.relkind IN ('r', 'p', 'v')
          AND has_table_privilege(c.oid, 'SELECT')
          AND a.attnum > 0
          AND NOT a.attisdropped
        ORDER BY 1, a.attnum
        """,
        list(NOT_APP_SCHEMAS),
    )
    schema.clear()
    for row in rows:
        schema.setdefault(row["table_name"], {})[row["column_name"]] = row["sql_type"]

    app_schemas[:] = sorted({t.split(".", 1)[0] for t in schema})
    if not app_schemas:
        raise RuntimeError("The database has no tables: run the schema files first (db/).")

    enum_rows = await get_pool().fetch(
        """
        SELECT n.nspname || '.' || t.typname AS type_name,
               array_agg(e.enumlabel ORDER BY e.enumsortorder) AS labels
        FROM pg_type t
        JOIN pg_enum e ON e.enumtypid = t.oid
        JOIN pg_namespace n ON n.oid = t.typnamespace
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
          AND n.nspname NOT LIKE 'pg\\_%'
        GROUP BY 1
        """
    )
    enums.clear()
    enums.update({row["type_name"]: list(row["labels"]) for row in enum_rows})

    if "iam.permissions" in schema:
        permissions[:] = await fetch_json(
            f"SELECT bit_index, key, description FROM {table_ref('iam.permissions')} ORDER BY bit_index")

# --- SQL building helpers ----------------

def quote_ident(name: str) -> str:
    """Quote an identifier. Only called with names already validated against `schema`."""
    return '"' + name.replace('"', '""') + '"'


def resolve_table(table: str) -> str:
    """Check the table against the app's tables (app_schemas) and return it. Always written
    schema.table.

    This is the allow-list of the generic tools, whose table name comes from the request:
    without it a caller could read or write any table the database user can reach (pg_catalog,
    other schemas). Who may use which of these tables is decided in access.py."""
    if table in schema:
        return table
    hint = " Write it as schema.table, e.g. iam.individuals." if "." not in table else ""
    raise QueryError(f"Unknown table '{table}'.{hint} The app's schemas: {', '.join(app_schemas)}.")


def table_ref(table: str) -> str:
    """The quoted reference of an allowed table, e.g. "iam"."individuals"."""
    schema_name, table_name = resolve_table(table).split(".", 1)
    return f"{quote_ident(schema_name)}.{quote_ident(table_name)}"


def require_columns(table: str, names: Iterable[str]) -> dict[str, str]:
    """Validate table and column names against the allow-list; return {column: type}."""
    qualified = resolve_table(table)
    types = schema[qualified]
    unknown = [n for n in names if n not in types]
    if unknown:
        raise QueryError(f"Unknown column(s) {unknown} in '{qualified}'. Valid columns: {', '.join(types)}")
    return types


def to_text(value: Any) -> str | None:
    """Send every value as text; PostgreSQL converts it to the column's real type."""
    if value is None:
        return None
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (dict, list)):
        return json.dumps(value)
    return str(value)


# A database function written schema.function, and a PostgreSQL name (a function's parameter)
_FUNCTION_NAME = re.compile(r"[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*")
_PARAMETER_NAME = re.compile(r"[a-z_][a-z0-9_]*")

# Text types with a length limit, as format_type writes them: varchar(200), char(2), and their arrays
_TEXT_LIMIT = re.compile(r"^(character varying|character)\(\d+\)")


def param(index: int, sql_type: str) -> str:
    """Placeholder for value number `index`, converted to the column type."""
    # Cast text types without their length: an explicit CAST to varchar(200) silently cuts a
    # longer text to 200 characters, while storing it in the column refuses it ("value too long").
    # char(n) becomes bpchar: a plain "character" is char(1).
    sql_type = _TEXT_LIMIT.sub(lambda m: "character varying" if m[1] == "character varying" else "bpchar", sql_type)
    if sql_type.endswith("[]"):
        # to_text sends lists as JSON '["a","b"]'; unpack that into a Postgres array.
        # NULL stays NULL and [] stays {}: they differ, e.g. threat_ids NULL = all hazards.
        return (f"CASE WHEN ${index}::text IS NULL THEN NULL "
                f"ELSE CAST(ARRAY(SELECT jsonb_array_elements_text(CAST(${index}::text AS jsonb))) AS {sql_type}) END")
    return f"CAST(${index}::text AS {sql_type})"


_TEXT_TYPES = re.compile(r"^(text|character varying|character|citext)(\(\d+\))?$")


def _condition(column: str, sql_type: str, value: Any, args: list[Any]) -> str:
    """One filter: a value (=), null (IS NULL), a list on a non-array column (= ANY), or one operator
    {"not": null} (IS NOT NULL), {"contains": text} (ILIKE, text columns), {"overlaps": list} (&&,
    array columns)."""
    name = quote_ident(column)
    is_array = sql_type.endswith("[]")
    if value is None:
        return f"{name} IS NULL"
    if isinstance(value, list) and not is_array:
        args.append(to_text(value))
        return f"{name} = ANY({param(len(args), sql_type + '[]')})"
    if not isinstance(value, dict):
        args.append(to_text(value))
        return f"{name} = {param(len(args), sql_type)}"
    if len(value) != 1:
        raise QueryError(f"Filter on '{column}': one operator per column (not, contains or overlaps).")
    operator, operand = next(iter(value.items()))
    if operator == "not" and operand is None:
        return f"{name} IS NOT NULL"
    if operator == "contains" and isinstance(operand, str):
        if not _TEXT_TYPES.match(sql_type):
            raise QueryError(f"Filter on '{column}': contains works on text columns only.")
        escaped = operand.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
        args.append(escaped)
        return f"{name} ILIKE '%' || ${len(args)}::text || '%'"
    if operator == "overlaps" and isinstance(operand, list):
        if not is_array:
            raise QueryError(f"Filter on '{column}': overlaps works on array columns only.")
        args.append(to_text(operand))
        return f"{name} && {param(len(args), sql_type)}"
    raise QueryError(f"Filter on '{column}': unknown operator {value!r}. "
                     'Use {"not": null}, {"contains": "text"} or {"overlaps": [..]}.')


def where_clause(types: dict[str, str], filters: dict[str, Any], args: list[Any]) -> str:
    """Build 'WHERE a = ... AND b IS NULL ...' (see _condition) and append the values to `args`."""
    parts = [_condition(column, types[column], value, args) for column, value in filters.items()]
    return ("WHERE " + " AND ".join(parts)) if parts else ""


async def fetch_json(sql: str, *args: Any, conn: asyncpg.Connection | None = None) -> list[dict[str, Any]]:
    """Run a SELECT (or INSERT/UPDATE/DELETE ... RETURNING) and get rows as JSON-ready dicts.

    PostgreSQL does the JSON conversion, so dates, decimals, UUIDs and arrays
    arrive in a format FastAPI and the LLM can read directly.
    Pass SQL without a trailing semicolon.
    """
    wrapped = f"WITH q AS ({sql}) SELECT coalesce(json_agg(q), '[]'::json)::text FROM q"
    executor = conn if conn is not None else get_pool()
    return json.loads(await executor.fetchval(wrapped, *args))

async def call_function(function: str, /, *, conn: asyncpg.Connection | None = None,
                        columns: Sequence[str] | None = None, **params: Any) -> list[dict[str, Any]]:
    """Call a database function and get its rows as JSON-ready dicts, like fetch_json.

    Arguments go by the names the function declares, so their order does not matter and those with a
    DEFAULT can be left out (the database then uses the default; None sends NULL):
        await db.call_function("catalog.item_label", p_item=item_id, p_lang="es", conn=conn)
    A function returning a row or a table gives one dict per row with its columns; one returning a
    single value gives [{"<function name>": value}].
    PostgreSQL takes each argument's type from the function, so no casts are needed (unless several
    functions share the name). A dict is sent as JSON, for jsonb parameters; a list as an array.
    columns: only these of the function's columns, in this order (the database sends no others):
        await db.call_function("iam.groups_of", p_user=person_id, columns=["group_id", "name"])
    The SQL depends only on the function and the names given, so asyncpg prepares it once per
    connection and reuses it, like a constant. Function names come from our code, never from a request.
    """
    if not _FUNCTION_NAME.fullmatch(function):
        raise ValueError(f"Write the function as schema.function: {function!r}")
    bad = [name for name in params if not _PARAMETER_NAME.fullmatch(name)]
    if bad:
        raise ValueError(f"Not parameter names: {bad}")
    bad = [name for name in columns or () if not _PARAMETER_NAME.fullmatch(name)]
    if bad:
        raise ValueError(f"Not column names: {bad}")
    select = ", ".join(quote_ident(c) for c in columns) if columns else "*"
    schema_name, function_name = function.split(".", 1)
    arguments = ", ".join(f"{quote_ident(name)} => ${i}" for i, name in enumerate(params, start=1))
    values = [json.dumps(v) if isinstance(v, dict) else v for v in params.values()]
    return await fetch_json(
        f"SELECT {select} FROM {quote_ident(schema_name)}.{quote_ident(function_name)}({arguments})", *values, conn=conn)


async def set_config(name: str, value: str | None, *, conn: asyncpg.Connection) -> None:
    """Set a database setting for the rest of the transaction, e.g. who is acting or why a record
    changes; the database triggers read it with current_setting(). It ends with the transaction, so
    it never reaches the next request that gets this pooled connection. None clears it.
        async with db.transaction(caller) as conn:
            await db.set_config("catalog.change_reason", "corrected", conn=conn)
    """
    if not conn.is_in_transaction():
        raise RuntimeError("db.set_config works inside db.transaction() only: outside it the setting is lost at once")
    await conn.execute("SELECT set_config($1, $2, true)", name, value or "")   # true = this transaction only


@asynccontextmanager
async def transaction(caller: Any = None) -> AsyncGenerator[asyncpg.Connection, None]:
    """Group statements atomically; any exception inside rolls everything back.

    caller is who makes the changes (the route's Caller or Person): the database records its
    individual (iam.actor_id) and, when it calls with an API key, the key (iam.key_id), in the
    audit and in who wrote each record. A group key has no individual: System, with the key.
    Pass None only for work with no one behind it (System).
    """
    actor_id, key_id = (caller.id, caller.key_id) if caller is not None else (None, None)
    async with get_pool().acquire() as conn:
        async with conn.transaction():
            await conn.execute("SELECT set_config('iam.actor_id', $1, true), set_config('iam.key_id', $2, true)",
                               str(actor_id) if actor_id else "", str(key_id) if key_id else "")
            if getattr(caller, "demo_revision", None) is not None:
                await demo.guard_write(conn, caller.demo_revision)
            yield conn

# --- Table operations -----------------

async def select_rows(req: schemas.SelectRequest, *, scope: tuple[str, list[Any]] | None = None,
                      conn: asyncpg.Connection | None = None) -> list[dict[str, Any]]:
    """scope: an extra condition that keeps only the caller's rows, from caller.scope_for() (access.py): SQL
    written in access.py with {0}, {1}... where its values go, and the values."""
    order = [req.order_by] if req.order_by else []
    types = require_columns(req.table, [*(req.columns or []), *req.filters, *order])
    args: list[Any] = []
    select_list = ", ".join(quote_ident(c) for c in req.columns) if req.columns else "*"
    where = where_clause(types, req.filters, args)
    if scope is not None:
        condition, values = scope
        first = len(args) + 1
        args += [to_text(v) for v in values]
        scoped = "(" + condition.format(*(f"${first + i}" for i in range(len(values)))) + ")"
        where = f"{where} AND {scoped}" if where else f"WHERE {scoped}"
    sql = f"SELECT {select_list} FROM {table_ref(req.table)} {where}"
    if req.order_by:
        sql += f" ORDER BY {quote_ident(req.order_by)} {'DESC' if req.descending else 'ASC'}"
    args += [req.limit, req.offset]
    sql += f" LIMIT ${len(args) - 1} OFFSET ${len(args)}"
    return await fetch_json(sql, *args, conn=conn)


async def insert_row(req: schemas.InsertRequest, *, upsert_key: Sequence[str] = (), conn: asyncpg.Connection) -> dict[str, Any]:
    """Insert one row and return it, including generated ids and defaults.

    upsert_key: the columns of a primary key or unique constraint. If a row with the same
    values already exists, it is updated with the other values instead (INSERT ... ON CONFLICT
    DO UPDATE): one statement, so two requests at the same moment can't both try to insert.
    """
    types = require_columns(req.table, [*req.values, *upsert_key])
    names = list(req.values)
    args = [to_text(req.values[n]) for n in names]
    placeholders = ", ".join(param(i, types[n]) for i, n in enumerate(names, start=1))
    sql = (
        f"INSERT INTO {table_ref(req.table)} ({', '.join(quote_ident(n) for n in names)}) "
        f"VALUES ({placeholders})"
    )
    if upsert_key:
        changes = [n for n in names if n not in upsert_key]
        if not changes:
            raise QueryError("upsert_key covers every value, so there is nothing to update.")
        sql += (
            f" ON CONFLICT ({', '.join(quote_ident(c) for c in upsert_key)}) DO UPDATE SET "
            + ", ".join(f"{quote_ident(n)} = EXCLUDED.{quote_ident(n)}" for n in changes)
        )
    rows = await fetch_json(sql + " RETURNING *", *args, conn=conn)
    if not rows:
        raise QueryError(f"No row was inserted into '{req.table}' (blocked by a trigger or rule).")
    return rows[0]
 
 
async def update_rows(req: schemas.UpdateRequest, *, conn: asyncpg.Connection) -> list[dict[str, Any]]:
    types = require_columns(req.table, [*req.values, *req.filters])
    args: list[Any] = []
    assignments = []
    for name, value in req.values.items():
        args.append(to_text(value))
        assignments.append(f"{quote_ident(name)} = {param(len(args), types[name])}")
    sql = (
        f"UPDATE {table_ref(req.table)} SET {', '.join(assignments)} "
        f"{where_clause(types, req.filters, args)} RETURNING *"
    )
    return await _change_rows(sql, args, req.max_affected, "changed", conn)
 
 
async def delete_rows(req: schemas.DeleteRequest, *, conn: asyncpg.Connection) -> list[dict[str, Any]]:
    types = require_columns(req.table, req.filters)
    args: list[Any] = []
    sql = f"DELETE FROM {table_ref(req.table)} {where_clause(types, req.filters, args)} RETURNING *"
    return await _change_rows(sql, args, req.max_affected, "deleted", conn)

async def _change_rows(sql: str, args: list[Any], max_affected: int, action: str, conn: asyncpg.Connection) -> list[dict[str, Any]]:
    """Run an UPDATE/DELETE ... RETURNING and undo it if it hit more than `max_affected` rows.

    Runs as a savepoint inside the caller's transaction: only this statement is undone,
    and the error still reaches the caller.
    """
    async with conn.transaction():
        rows = await fetch_json(sql, *args, conn=conn)
        if len(rows) > max_affected:
            raise QueryError(
                f"{len(rows)} rows matched but max_affected is {max_affected}. "
                f"Nothing was {action}. Narrow the filters or raise max_affected."
            )
    return rows
