"""Operator-only reset checks. Run with db-seed and its development connection."""
import asyncio
from unittest.mock import patch
from uuid import uuid4

import asyncpg
import demo
import db_demo
from config import settings, TEST_DATABASE_SUFFIX


async def run():
    assert settings.demo_enabled and settings.APP_ENV == "development"
    conn = await asyncpg.connect(settings.DATABASE_ADMIN_URL.get_secret_value())
    try:
        assert await conn.fetchval("SELECT current_database()") == settings.PG_DATABASE + TEST_DATABASE_SUFFIX
        transaction = conn.transaction()
        await transaction.start()
        try:
            await conn.execute("SELECT pg_advisory_xact_lock(hashtext($1))", demo.LOCK)
            studio = demo.WORKSPACE
            await db_demo.install(conn)
            old = (await demo.state(conn))["generation"]
            person = await conn.fetchval("""INSERT INTO iam.individuals(display_name,email)
                VALUES ('Visitor',$1) RETURNING id""", str(uuid4())+"@example.test")
            private = await conn.fetchval("""INSERT INTO iam.groups(name,main_manager_id)
                VALUES('Private', $1) RETURNING id""", person)
            await conn.execute("""INSERT INTO iam.group_members(group_id,individual_id,role_id)
                VALUES($1,$2,iam.system_role('member'))""", studio, person)
            await conn.execute("INSERT INTO catalog.items(group_id,name) VALUES($1,'Keep'),($2,'Remove')",
                               private, studio)
            product = await conn.fetchval("""INSERT INTO catalog.elements(group_id,key,type,name)
                VALUES($1,'private_product','products','Private product') RETURNING id""", private)
            await conn.execute("""INSERT INTO sales.products(product_id,group_id,sku)
                VALUES($1,$2,'PRIVATE')""", product, private)
            price = await conn.fetchval("""INSERT INTO sales.prices(product_id,currency,amount)
                VALUES($1,'USD',10) RETURNING id""", product)
            await conn.execute("SELECT iam.deactivate_person($1,true)", person)
            audit = await conn.fetchval("SELECT max(id) FROM iam.audit_events")
            await conn.execute("UPDATE catalog.elements SET name='Changed' WHERE group_id=$1 AND key='vd_products_0'", studio)
            assert not await db_demo.restore(conn, due_only=True)
            # A second worker cannot enter the critical section while a write is open.
            other = await asyncpg.connect(settings.DATABASE_ADMIN_URL.get_secret_value())
            try:
                assert not await other.fetchval("SELECT pg_try_advisory_xact_lock(hashtext($1))", demo.LOCK)
            finally:
                await other.close()
            await conn.execute("""UPDATE catalog.elements SET data=data || '{"day":"2000-01-01"}'::jsonb
                WHERE id=$1""", demo.MANIFEST)
            async def ids():
                return await conn.fetch("SELECT id FROM sales.orders WHERE group_id=$1 ORDER BY id", studio)
            before = await ids()
            # Simulate a failure after every deletion. The job must roll back even
            # when the snapshot cannot be read or the seed cannot be inserted.
            try:
                async with conn.transaction():
                    with patch.object(db_demo, "seed", side_effect=ValueError("broken snapshot")):
                        await db_demo.restore(conn)
            except ValueError as error:
                assert str(error) == "broken snapshot"
            else:
                raise AssertionError("The failure was not propagated")
            assert (await demo.state(conn))["generation"] == old
            assert await ids() == before
            assert await db_demo.restore(conn, due_only=True)
            assert before == await ids()
            assert not await db_demo.restore(conn, due_only=True)
            assert (await demo.state(conn))["generation"] != old
            await conn.execute("""UPDATE catalog.elements SET data=data || '{"requested":true}'::jsonb
                WHERE id=$1""", demo.MANIFEST)
            await conn.execute("SET CONSTRAINTS ALL DEFERRED")
            assert await db_demo.restore(conn, due_only=True)
            assert not (await demo.state(conn))["requested"]
            assert await conn.fetchval("""SELECT EXISTS(SELECT FROM iam.individuals i
                JOIN iam.group_members m ON i.id=m.individual_id WHERE m.group_id=$1 AND i.id=$2
                AND i.deletion_requested_at IS NOT NULL)""", studio, person)
            assert await conn.fetchval("SELECT EXISTS(SELECT FROM iam.audit_events WHERE id=$1)", audit)
            assert await conn.fetchval("SELECT count(*) FROM catalog.items WHERE group_id=$1", private) == 1
            assert await conn.fetchval("SELECT product_id FROM sales.prices WHERE id=$1", price) == product
            assert not await conn.fetchval("SELECT count(*) FROM catalog.items WHERE group_id=$1", studio)
            assert await conn.fetchval("""SELECT name <> 'Changed' FROM catalog.elements
                WHERE group_id=$1 AND key='vd_products_0'""", studio)
            print("PASS daily catch-up once, manual reset, stable orders, private items, memberships, deletion and audit")
        finally:
            await transaction.rollback()
    finally:
        await conn.close()


if __name__ == "__main__":
    asyncio.run(run())
