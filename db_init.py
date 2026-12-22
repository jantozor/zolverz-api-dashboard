"""Initialize a live database or reload the development schemas."""
import asyncio
from datetime import timedelta
from pathlib import Path
from urllib.parse import unquote, urlsplit
import asyncpg
from config import settings, with_database


# Add new schema files here, in dependency order.
SCHEMA_FILES = [
    "db/iam/01_schema_iam.sql",
    "db/catalog/02_schema_catalog.sql",
    "db/sales/03_schema_sales.sql",
]

# The application keeps its objects in named schemas. Extensions use public.
APPLICATION_SCHEMAS_SQL = """
    SELECT quote_ident(nspname)
    FROM pg_namespace
    WHERE nspname NOT IN ('information_schema', 'public')
      AND left(nspname, 3) <> 'pg_'
    ORDER BY nspname
"""

# The first way into the platform: a join code for the Platform group with the team_manager role, for
# one person. Whoever redeems it (redeem_group_code, logged in) becomes the first team manager, as
# themselves, audited by name: every permission in the Platform group, a main manager's in every
# customer group. They add the rest of the team (team and team manager join codes) through the API.
# No API key is made: a key works on its own wherever it is copied, a code only lets a person join.
TEAM_CODE_USES = 1
TEAM_CODE_VALID = timedelta(days=7)


async def provision_database(admin_url: str, app_user: str, app_password: str) -> None:
    """Create missing database and runtime role on the configured PostgreSQL server."""
    database = unquote(urlsplit(admin_url).path.lstrip("/"))
    conn = await asyncpg.connect(with_database(admin_url, "postgres"))
    try:
        await conn.execute("SELECT pg_advisory_lock(hashtext('zolverz-api-db-init'))")
        role = await conn.fetchrow(
            "SELECT rolcanlogin, rolsuper FROM pg_roles WHERE rolname = $1", app_user
        )
        if role is None:
            sql = await conn.fetchval(
                "SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', $1::text, $2::text)",
                app_user,
                app_password,
            )
            await conn.execute(sql)
        elif not role["rolcanlogin"] or role["rolsuper"]:
            raise RuntimeError("DATABASE_URL must use a non-superuser login role.")
        if not await conn.fetchval("SELECT 1 FROM pg_database WHERE datname = $1", database):
            sql = await conn.fetchval("SELECT format('CREATE DATABASE %I', $1::text)", database)
            await conn.execute(sql)
    finally:
        await conn.close()


async def create_team_code(conn: asyncpg.Connection) -> None:
    """A one-use join code for the first team manager (Platform group, team_manager role), shown once."""
    try:
        row = await conn.fetchrow(
            "SELECT * FROM iam.create_group_code(p_group => iam.system_group_id(), p_purpose => 'member',"
            " p_role => iam.system_role('team_manager'), p_max_uses => $1, p_valid => $2)",
            TEAM_CODE_USES, TEAM_CODE_VALID)
    except Exception as e:
        print(f"⚠️  Warning: Could not create the team manager join code: {e}")
        return                                  # the schema is loaded: do not fail the whole init
    print(f"\n{'='*70}")
    print("🎟️  TEAM MANAGER JOIN CODE CREATED")
    print(f"{'='*70}")
    print(f"\nCode: {row['code']}")
    print(f"Joins: the Platform group, as Team manager (one person)")
    print(f"Expires: {row['expires_at']}")
    print("\nLog in and redeem it (Join a group with a code). It is shown only here: only its hash is stored.")
    print(f"{'='*70}\n")


async def load_schemas(conn: asyncpg.Connection, app_user: str) -> None:
    """Load trusted bootstrap SQL in dependency order. Each schema owns its grants."""
    role = await conn.fetchval("SELECT quote_ident($1::text)", app_user)
    for schema_file in SCHEMA_FILES:
        print(f"Loading {schema_file}...")
        sql = Path(schema_file).read_text(encoding="utf-8")
        await conn.execute(sql.replace("{{APP_ROLE}}", role))


async def init_database():
    """Create the database and load the initial schema in one transaction."""
    admin_url = settings.DATABASE_ADMIN_URL.get_secret_value()
    if not admin_url:
        raise SystemExit("Set PG_ADMIN_USER and PG_ADMIN_PASSWORD, or DATABASE_ADMIN_URL, before running db-init.")
    app_url = settings.DATABASE_URL.get_secret_value()
    app = urlsplit(app_url)
    admin = urlsplit(admin_url)
    if not app.username or not app.password:
        raise SystemExit("DATABASE_URL must contain the application role and its password.")
    if (app.hostname, app.port or 5432) != (admin.hostname, admin.port or 5432):
        raise SystemExit("DATABASE_URL and DATABASE_ADMIN_URL must use the same PostgreSQL host and port.")

    app_user = unquote(app.username)
    await provision_database(admin_url, app_user, unquote(app.password))
    runtime = await asyncpg.connect(app_url)
    await runtime.close()
    conn = await asyncpg.connect(admin_url)
    try:
        async with conn.transaction():
            await conn.execute("SELECT pg_advisory_xact_lock(hashtext('zolverz-api-schema-init'))")
            if settings.APP_ENV == "live" and await conn.fetchval(APPLICATION_SCHEMAS_SQL):
                raise SystemExit("Application schemas already exist. db-init requires an empty target.")
            await conn.execute("CREATE EXTENSION IF NOT EXISTS ltree")
            await conn.execute("CREATE EXTENSION IF NOT EXISTS postgis")
            await load_schemas(conn, app_user)
        await create_team_code(conn)
        print(f"Database initialized successfully for APP_ENV={settings.APP_ENV}.")
    finally:
        await conn.close()


if __name__ == "__main__":
    asyncio.run(init_database())
