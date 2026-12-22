"""Copy live data into the schema already installed in development.

docker compose --profile copy run --rm db-copy
docker compose --profile copy run --rm -e CHECK=1 db-copy  # roll back

Like db-init, this job needs the database administrator connection. Only its
Docker image needs the PostgreSQL client. Stop dev writers before replacing data.
"""
import argparse
import asyncio
import os
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import unquote, urlsplit

import asyncpg

from config import TEST_DATABASE_SUFFIX, settings, with_database
from db import quote_ident


def run(url: str, *command: str) -> None:
    """Keep passwords out of command arguments and errors containing private rows out of logs."""
    target = urlsplit(url)
    host = target.netloc.rsplit("@", 1)[-1]
    user = target.netloc.split(":", 1)[0] + "@" if target.username else ""
    address = target._replace(netloc=user + host).geturl()
    env = {**os.environ, "PGPASSWORD": unquote(target.password or "")}
    result = subprocess.run([*command, "--dbname", address], env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    if result.returncode:
        # The first line identifies the failing object. COPY context can contain the actual data.
        error = result.stderr.decode(errors="replace").partition("\n")[0]
        raise SystemExit(f"{command[0]} failed. {error}")


async def schemas(conn):
    return await conn.fetchval("""
        SELECT ARRAY(SELECT nspname FROM pg_namespace
            WHERE nspname NOT IN ('information_schema','public') AND left(nspname,3)<>'pg_'
            ORDER BY nspname)
    """)


async def tables(conn, names):
    rows = await conn.fetch("""
        SELECT format('%I.%I', schemaname, tablename) AS name FROM pg_tables
        WHERE schemaname = ANY($1) ORDER BY 1
    """, names)
    return [r["name"] for r in rows]


async def copy_data(live, dev, live_url, dev_url, folder, check):
    common = sorted(set(await schemas(live)) & set(await schemas(dev)))
    source = await tables(live, common)
    target = await tables(dev, common)
    if not source or not target:
        raise SystemExit("No shared application tables. Initialize both databases first with db-init.")
    if not set(source).issubset(target):
        raise SystemExit("A live table is missing in development. Apply the schema changes first.")

    # TRUNCATE RESTART IDENTITY makes setval transactional for owned sequences.
    if await dev.fetchval("""
        SELECT EXISTS (SELECT FROM pg_class s JOIN pg_namespace n ON n.oid=s.relnamespace
            WHERE s.relkind='S' AND n.nspname=ANY($1) AND NOT EXISTS (
                SELECT FROM pg_depend d JOIN pg_class t ON t.oid=d.refobjid
                JOIN pg_namespace tn ON tn.oid=t.relnamespace
                WHERE d.objid=s.oid AND d.classid='pg_class'::regclass
                  AND d.refclassid='pg_class'::regclass AND d.deptype IN ('a','i')
                  AND tn.nspname=ANY($1)))
    """, common):
        raise SystemExit("Only table-owned sequences can be restored transactionally.")

    dump = str(folder / "live.dump")
    sql = str(folder / "restore.sql")
    print("1/4 Dumping live data from", ", ".join(common))
    snapshot = await live.fetchval("SELECT pg_export_snapshot()")
    run(live_url, "pg_dump", "--format=custom", "--data-only", "--snapshot", snapshot,
        "--file", dump, *[arg for name in common for arg in ("--schema", quote_ident(name))])

    print("2/4 Preparing data and sequence restoration")
    # Render the archive so psql can include TRUNCATE and verification in the same transaction.
    subprocess.run(["pg_restore", "--data-only", "--exit-on-error", "--file", sql, dump], check=True)

    print("3/4 Counting live rows from the same snapshot")
    counts = {name: await live.fetchval(f"SELECT count(*) FROM {name}") for name in source}
    checks = "\n".join(
        f"IF (SELECT count(*) FROM {name}) <> {count} THEN RAISE EXCEPTION 'Row count mismatch'; END IF;"
        for name, count in counts.items()
    )

    print("4/4 Restoring and checking development")
    expected = (settings.PG_DATABASE + TEST_DATABASE_SUFFIX).replace("'", "''")
    run(dev_url, "psql", "-X", "-q", "--set", "ON_ERROR_STOP=1",
        "-c", "BEGIN; SET LOCAL lock_timeout='10s';"
              f"DO $$ BEGIN IF current_database() <> '{expected}' THEN RAISE EXCEPTION 'Wrong target'; END IF; END $$;"
              "SELECT pg_advisory_xact_lock(hashtext('zolverz-api-schema-init'));"
              "SET LOCAL session_replication_role=replica;",
        "-c", "TRUNCATE " + ", ".join(target) + " RESTART IDENTITY",
        "-f", sql, "-c", f"DO $$ BEGIN {checks} END $$",
        "-c", "ROLLBACK" if check else "COMMIT")
    print(f"Verified {len(counts)} tables and {sum(counts.values())} rows.")


async def main():
    dev_url = settings.DATABASE_ADMIN_URL.get_secret_value()
    if settings.APP_ENV != "development" or not dev_url:
        raise SystemExit("db-copy requires APP_ENV=development and the db-init admin connection.")
    src = settings.PG_DATABASE
    dst = src + TEST_DATABASE_SUFFIX
    live_url = with_database(dev_url, src)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Roll back after checking the copy.")
    args = parser.parse_args()
    if os.getenv("CHECK", "0") not in ("0", "1"):
        raise SystemExit("Set CHECK=1 to rehearse or omit it to copy.")
    check = args.check or os.getenv("CHECK") == "1"
    print(f"Live (read only): {src}. Replace data in development: {dst}.")
    if not check and os.getenv("YES") != "1":
        try:
            if input(f"Type {dst} to confirm: ").strip() != dst:
                raise SystemExit("Copy cancelled.")
        except EOFError:
            raise SystemExit("No confirmation. Copy cancelled.")

    live = await asyncpg.connect(live_url, server_settings={"default_transaction_read_only": "on"})
    try:
        dev = await asyncpg.connect(dev_url)
        try:
            if (src == dst or await live.fetchval("SELECT current_database()") != src
                    or await dev.fetchval("SELECT current_database()") != dst):
                raise SystemExit("Unexpected database name. Copy cancelled.")
            async with live.transaction(isolation="repeatable_read", readonly=True):
                with TemporaryDirectory() as tmp:
                    await copy_data(live, dev, live_url, dev_url, Path(tmp), check)
        finally:
            await dev.close()
    finally:
        await live.close()
    print("Check passed. Development changes rolled back." if check else f"Copied {src} into {dst}.")


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except subprocess.CalledProcessError:
        raise SystemExit("pg_restore could not read the archive.")
    except asyncpg.PostgresError as error:
        raise SystemExit(f"Copy failed ({type(error).__name__}, {error.sqlstate}). Check schema and access.")
