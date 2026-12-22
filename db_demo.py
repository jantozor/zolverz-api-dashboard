"""Operator jobs for the single, explicitly installed ViteDash Studio."""
import asyncio
import logging
import sys
from uuid import uuid4

import asyncpg

import demo
from config import settings
from db_vitedash import HERE, WORKSPACE, seed

# The manifest is inside the same transaction as the restored graph. A crash
# leaves the previous generation and its pending request intact for retry.
async def install(conn):
    # Auth0 and existing IAM memberships are authoritative. Never seed logins.
    await seed(conn)
    await check_owner(conn)
    if not await conn.fetchval("SELECT data ? 'generation' FROM catalog.elements WHERE id=$1", demo.MANIFEST):
        await mark(conn)
    await demo.state(conn)


async def check_owner(conn):
    if not await conn.fetchval("""SELECT EXISTS(SELECT FROM iam.groups
        WHERE id=$1 AND main_manager_id=$2 AND status='active')""", WORKSPACE, demo.OWNER):
        raise RuntimeError("Refusing to replace an unrecognized workspace.")


async def mark(conn):
    await conn.execute("""UPDATE catalog.elements SET data=data || jsonb_build_object(
        'generation',$1::text,'day',(clock_timestamp() AT TIME ZONE 'UTC')::date)
        WHERE id=$2 AND group_id=$3 AND key='vd_manifest_0'""", str(uuid4()), demo.MANIFEST, WORKSPACE)


# Every deletion starts from the fixed Studio group, never from an actor, label
# or a list supplied by a client. Unexpected external references abort the job.
CLEANUP = (
    "DELETE FROM sales.payments WHERE group_id=$1",
    "DELETE FROM sales.document_versions WHERE group_id=$1",
    """DELETE FROM sales.invoice_lines l USING sales.invoices i,sales.orders o
       WHERE l.invoice_id=i.id AND i.order_id=o.id AND o.group_id=$1""",
    "DELETE FROM sales.invoices i USING sales.orders o WHERE i.order_id=o.id AND o.group_id=$1",
    "DELETE FROM sales.order_lines l USING sales.orders o WHERE l.order_id=o.id AND o.group_id=$1",
    "DELETE FROM sales.orders WHERE group_id=$1",
    "DELETE FROM sales.prices p USING sales.products s WHERE p.product_id=s.product_id AND s.group_id=$1",
    "DELETE FROM sales.products WHERE group_id=$1",
    "DELETE FROM sales.payment_terms WHERE group_id=$1",
    "DELETE FROM catalog.items WHERE group_id=$1",
    "DELETE FROM catalog.elements WHERE group_id=$1",
)


async def restore(conn, *, due_only=False):
    await check_owner(conn)
    await demo.state(conn)
    if due_only and not await conn.fetchval("""SELECT data ? 'requested'
        OR (data->>'day')::date < (clock_timestamp() AT TIME ZONE 'UTC')::date
        FROM catalog.elements WHERE id=$1""", demo.MANIFEST):
        return False
    if await conn.fetchval("""SELECT EXISTS(SELECT FROM sales.orders o JOIN sales.payment_terms t
            ON t.id=o.term_id WHERE t.group_id=$1 AND o.group_id<>$1)""", WORKSPACE):
        raise RuntimeError("A different organization references Studio terms.")
    # Keep the original customer-facing order and invoice numbers across resets.
    # Use trusted IDs from the sales tables, never editable JSON as an identity override.
    ids = await conn.fetchrow("""SELECT
        ARRAY(SELECT id FROM sales.orders WHERE group_id=$1 ORDER BY id LIMIT 11) AS orders,
        ARRAY(SELECT i.id FROM sales.invoices i JOIN sales.orders o ON o.id=i.order_id
              WHERE o.group_id=$1 ORDER BY i.id LIMIT 5) AS invoices""", WORKSPACE)
    for sql in CLEANUP:
        await conn.execute(sql, WORKSPACE)
    await seed(conn, restore=True, ids=ids)
    await mark(conn)
    await conn.execute("SET CONSTRAINTS ALL IMMEDIATE")
    await conn.execute((HERE / "03_example_vitedash.sql").read_text(encoding="utf-8"))
    return True


async def run(conn, mode):
    async with conn.transaction():
        if not await conn.fetchval("SELECT pg_try_advisory_xact_lock(hashtext($1))", demo.LOCK):
            if mode == "watch":
                return
            raise RuntimeError("Studio is busy. Retry shortly.")
        if mode == "install":
            await install(conn)
            print("Studio installed. Existing edits preserved.", flush=True)
        elif await restore(conn, due_only=mode == "watch"):
            print("Studio restored.", flush=True)


async def main():
    mode, = sys.argv[1:]
    if (mode not in {"install", "reset", "watch"} or settings.APP_ENV not in {"development", "live"}
            or not settings.demo_enabled):
        raise SystemExit("Set DEMO_DATABASE to the exact target database before running demo jobs.")
    url = settings.DATABASE_ADMIN_URL.get_secret_value()
    if not url or settings.ACCESS_MODE != "enforce":
        raise SystemExit("Demo jobs require the operator login and ACCESS_MODE=enforce.")
    while True:
        try:
            conn = await asyncpg.connect(url, timeout=10, command_timeout=90)
            try:
                if await conn.fetchval("SELECT current_database()") != settings.DEMO_DATABASE:
                    raise SystemExit("Unexpected demo database.")
                while True:
                    await run(conn, mode)
                    if mode != "watch":
                        break
                    await asyncio.sleep(5)
            finally:
                await conn.close()
        except Exception as error:
            logging.error("Studio job failed (%s). No credentials logged.", type(error).__name__)
            if mode != "watch":
                raise SystemExit(1) from None
        if mode != "watch":
            return
        await asyncio.sleep(5)


if __name__ == "__main__":
    asyncio.run(main())
