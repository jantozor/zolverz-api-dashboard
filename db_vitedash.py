"""Optional connected development examples. Run as the db-seed command db_vitedash.py."""
import asyncio
from datetime import timedelta
from decimal import Decimal
import json
import os
from pathlib import Path
from uuid import UUID, uuid5

import asyncpg

from config import settings, TEST_DATABASE_SUFFIX

HERE = Path(__file__).parent / "db" / "seed"
WORKSPACE = UUID("7d4c7305-2bcf-43dd-b81a-586b40671ec3")
# Stable keys are local to the synthetic workspace. No visitor identities are queried.
TYPES = {
    "CHAT_PEOPLE": "contacts", "CHAT_CONVERSATIONS": "conversations", "CHAT_MESSAGES": "messages",
    "PRODUCTS": "products", "HISTORICAL_PRODUCTS": "products", "FILE_FOLDERS": "folders", "FILES": "files",
    "KANBAN_TASKS": "tasks", "DASHBOARD_TASKS": "tasks", "MAILS": "mails", "NOTIFICATIONS": "notifications",
    "PROFILE_SKILLS": "skills", "PROFILE_BADGES": "badges", "PROFILE_CONNECTIONS": "connections",
    "OFFERS": "products", "PROFILE_PROJECTS": "projects", "TABLE_PROJECTS": "projects", "CALENDAR": "events", "FAQ": "articles",
    "PROFILE_DETAILS": "page", "PERIODS": "traffic", "TRAFFIC_SOURCES": "traffic", "GOALS": "component",
    "WEEKLY_VISITORS": "traffic", "REVENUE_SERIES": "traffic", "CONVERSION_FUNNEL": "traffic",
    "PROFILE_ACTIVITY": "events", "DASHBOARD_ACTIVITY": "events", "ACTIVITY_LOG": "events",
}


async def seed(conn, *, restore=False, ids=None):
    await conn.execute("SET LOCAL TIME ZONE 'UTC'")
    await conn.execute("SELECT pg_advisory_xact_lock(hashtext('zolverz-api-schema-init'))")
    existing = await conn.fetchval("SELECT EXISTS(SELECT FROM iam.groups WHERE id=$1)", WORKSPACE)
    fixture = json.loads((HERE / "vitedash.json").read_text(encoding="utf-8"))
    platform = await conn.fetchval("SELECT iam.system_group_id()")
    now = await conn.fetchval("SELECT clock_timestamp()")
    manager = uuid5(WORKSPACE, "manager")
    if not existing:
        await conn.execute("""INSERT INTO iam.individuals(id,display_name,email)
            VALUES ($1,'Demo workspace owner','owner@vitedash.example')""", manager)
        await conn.execute("""INSERT INTO iam.groups(id,name,description,main_manager_id)
            VALUES ($1,'ViteDash Studio','Shared fictional examples', $2)""", WORKSPACE, manager)

    async def put(dataset, pos, value, *, title=None, kind=None, group=WORKSPACE, key=None):
        key = key or f"vd_{dataset.lower()}_{pos}"
        uid = uuid5(WORKSPACE, key)
        fields = value if isinstance(value, dict) else {}
        name = title or next((fields.get(k) for k in ("name","title","subject","label","text","rangeLabel")
                              if fields.get(k)), None) or f"{dataset.replace('_',' ').title()} {pos+1}"
        payload = {"dataset": dataset, "position": pos, "value": value}
        await conn.execute("""INSERT INTO catalog.elements(id,group_id,key,type,contact_kind,name,description,data)
            VALUES($1,$2,$3,$4,$5,$6,$7,$8)""", uid, group, key, "contacts" if kind else TYPES.get(dataset,"content"),
            kind, str(name)[:200], fields.get("description"), json.dumps(payload))
        return uid

    async def link(source, relation, target):
        await conn.execute("""INSERT INTO catalog.element_links(source_id,relation,target_id)
            VALUES ($1,$2,$3)""", source, relation, target)

    if existing and not restore:
        # A v1 installation gains only the datasets added in v2, once. Never reseed edited records.
        upgraded = await conn.fetchval("""UPDATE catalog.elements
            SET data=jsonb_set(data,'{value,version}','2')
            WHERE id=$1 AND group_id=$2 AND data #>> '{value,version}'='1' RETURNING id""",
            uuid5(WORKSPACE, "vd_manifest_0"), WORKSPACE)
        if upgraded:
            for dataset, rows in fixture.items():
                if dataset in {"PROFILE_WEEKS", "PROFILE_STATS", "WORKSPACE_SETTINGS"} or dataset.startswith(
                        ("ANALYTICS_", "PRICING_")):
                    for pos, value in enumerate(rows):
                        await put(dataset, pos, value)
        print("ViteDash workspace already exists. Preserving all edits.")
        return

    people = {}
    fixtures = fixture["CHAT_PEOPLE"] + fixture["EXTRA_PEOPLE"]
    for pos, entry in enumerate(fixtures):
        entry["email"] = entry["id"] + "@example.test"
        people[entry["id"]] = await put("CHAT_PEOPLE" if pos < 7 else "EXTRA_PEOPLE", pos, entry, kind="person")
    companies = []
    for pos, bill in enumerate(fixture["INVOICES"]):
        companies.append(await put("COMPANIES", pos, {"name":bill["client"]}, kind="company"))
    for pos, uid in enumerate(people.values()):
        await link(uid, "works_for", companies[pos % len(companies)])

    # Alias mapping is confined to this local, fictional input. Only UUIDs reach the database.
    actors = {row["name"]: people[row["id"]] for row in fixtures}
    projects = []
    folders = {}
    for dataset in ("PROFILE_PROJECTS", "TABLE_PROJECTS"):
        for pos, row in enumerate(fixture[dataset]):
            project = await put(dataset, pos, row)
            projects.append(project)
            for name in row.get("members", [m["name"] for m in row.get("team", [])]):
                await link(actors[name], "participates_in", project)
    for pos, task in enumerate(fixture["KANBAN_TASKS"]):
        uid = await put("KANBAN_TASKS", pos, task)
        await link(projects[pos], "has_task", uid)
        for assigned in task["assignees"]:
            await link(uid, "assigned_to", actors[assigned])
    for pos, folder in enumerate(fixture["FILE_FOLDERS"]):
        uid = await put("FILE_FOLDERS", pos, folder)
        folders[folder["id"]] = uid
        await link(projects[pos], "has_folder", uid)
    for pos, file in enumerate(fixture["FILES"]):
        await link(await put("FILES", pos, file), "stored_in", folders[file["folderId"]])
    for pos, event in enumerate(fixture["CALENDAR"]):
        await link(projects[pos], "has_event", await put("CALENDAR", pos, event))
    message_index = 0
    for pos, thread in enumerate(fixture["CHAT_CONVERSATIONS"]):
        messages = thread.pop("messages")
        uid = await put("CHAT_CONVERSATIONS", pos, thread)
        for actor in ["me", *thread["memberIds"]]:
            await link(uid, "has_participant", people[actor])
        for message in messages:
            msg = await put("CHAT_MESSAGES", message_index, message)
            message_index += 1
            await link(msg, "in_conversation", uid)
            await link(msg, "sent_by", people[message["senderId"]])

    # The static chart series are a historical baseline. The UI adds only later orders.
    handled = {"CHAT_PEOPLE","EXTRA_PEOPLE","CHAT_CONVERSATIONS","PROFILE_PROJECTS","TABLE_PROJECTS",
               "KANBAN_TASKS","FILE_FOLDERS","FILES","CALENDAR","PRODUCTS","RECENT_ORDERS","INVOICES"}
    for dataset, rows in fixture.items():
        if dataset not in handled:
            for pos, value in enumerate(rows if isinstance(rows,list) else [rows]):
                await put(dataset, pos, value)

    products = []
    retired = [{"name":"Ergonomic Desk Chair","sku":"HIST-01"},
               {"name":"4K Monitor 27 inch","sku":"HIST-02"}]
    for pos, row in enumerate(fixture["PRODUCTS"] + retired):
        product = await put("PRODUCTS" if pos < 16 else "HISTORICAL_PRODUCTS", pos, row)
        products.append(product)
        await conn.execute("INSERT INTO sales.products(product_id,group_id,sku) VALUES($1,$2,$3)",
                           product, WORKSPACE, row["sku"])
    await conn.execute("""INSERT INTO catalog.element_translations(element_id,lang,name,description,data)
        VALUES ($1,'es','Auriculares de estudio','Auriculares inalámbricos','{"color":"negro"}')""", products[0])

    # Reuse the initial public document numbers. Fresh installations allocate
    # numbers normally. No shared sequence is rewound during a restore.
    order_ids = iter(ids["orders"] if ids else ())
    invoice_ids = iter(ids["invoices"] if ids else ())

    async def sale(index, buyer, total, units, when, invoice=None):
        price = await conn.fetchval("""INSERT INTO sales.prices(product_id,currency,amount,valid_from)
            VALUES ($1,'USD',$2,$3) RETURNING id""", products[index], Decimal(total)/units, when-timedelta(seconds=1))
        order = await conn.fetchval("""INSERT INTO sales.orders(group_id,buyer_id,confirmed_at,id)
            OVERRIDING SYSTEM VALUE VALUES ($1,$2,$3,coalesce($4::bigint,
                nextval(pg_get_serial_sequence('sales.orders','id')))) RETURNING id""",
            WORKSPACE, buyer, when, next(order_ids, None))
        line = await conn.fetchval("""INSERT INTO sales.order_lines(order_id,price_id,quantity)
            VALUES ($1,$2,$3) RETURNING id""", order, price, units)
        await conn.execute("""INSERT INTO sales.document_versions(group_id,order_id,created_at)
            VALUES ($1,$2,$3)""", WORKSPACE, order, when)
        if invoice is None:
            return str(order)
        due = (when + timedelta(days=14)).date()
        bill = await conn.fetchval("""INSERT INTO sales.invoices(order_id,issued_at,due_on,id)
            OVERRIDING SYSTEM VALUE VALUES($1,$2,$3,coalesce($4::bigint,
                nextval(pg_get_serial_sequence('sales.invoices','id')))) RETURNING id""",
            order, when, due, next(invoice_ids, None))
        await conn.execute("INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES($1,$2)", bill, line)
        await conn.execute("""INSERT INTO sales.document_versions(group_id,invoice_id,created_at)
            VALUES ($1,$2,$3)""", WORKSPACE, bill, when)
        if invoice["status"] == "paid":
            await conn.fetchval("SELECT sales.record_payment($1,$2,$3,'USD',$4)",
                                WORKSPACE, bill, invoice["key"], Decimal(total))
        return str(bill)

    # Legacy prices and dates are real Sales rows. A later price version restores
    # the current shop price without changing the commercial facts in issued documents.
    for pos, invoice in enumerate(fixture["INVOICES"]):
        when = now - timedelta(days=[29,7,23,19,3][pos])
        bill = await sale([0,2,6,9,15][pos], companies[pos], invoice["amount"], 10, when, invoice)
        await put("INVOICES", pos, {"key": invoice["key"], "invoice_id": bill}, title=invoice["key"])
    for pos, row in enumerate(fixture["RECENT_ORDERS"]):
        customer = ["ava","noah","olivia","liam","sophia","james"][pos]
        when = now - timedelta(minutes=row["minutesAgo"])
        order = await sale([0,16,6,17,9,2][pos], people[customer], row["amount"], 1, when)
        await put("RECENT_ORDERS", pos, {"id":row["id"], "order_id":order, "status":row["status"]}, title=row["id"])
    for product, row in zip(products, fixture["PRODUCTS"]):
        await conn.execute("INSERT INTO sales.prices(product_id,currency,amount) VALUES($1,'USD',$2)",
                           product, Decimal(row["price"]))
    await conn.execute("UPDATE sales.products SET active=false WHERE product_id=ANY($1::uuid[])", products[16:])
    # Platform offers can have real subscribers. Only the initial seed creates them.
    offers = [] if restore else [("personal",1,9),("company",1,29),("company",12,290)]
    for pos, (plan, months, price) in enumerate(offers):
        name = f"Demo {plan} · {months} months"
        product = await put("OFFERS", pos, {}, title=name, group=platform, key=f"offer_vitedash_{pos}")
        await conn.execute("INSERT INTO sales.products(product_id,group_id,sku) VALUES($1,$2,$3)",
                           product, platform, f"VD-{plan}-{months}")
        await conn.execute("INSERT INTO sales.subscription_offers(product_id,plan_key,months) VALUES($1,$2,$3)",
                           product, plan, months)
        await conn.execute("INSERT INTO sales.prices(product_id,currency,amount) VALUES($1,'USD',$2)",
                           product, Decimal(price))
    await put("MANIFEST", 0, {"version":2,"as_of":now.isoformat()}, title="ViteDash demo")


async def main():
    admin_url = settings.DATABASE_ADMIN_URL.get_secret_value()
    if settings.APP_ENV != "development" or not admin_url:
        raise SystemExit("ViteDash fixtures require the development db-seed service and owner login.")
    conn = await asyncpg.connect(admin_url)
    try:
        if await conn.fetchval("SELECT current_database()") != settings.PG_DATABASE + TEST_DATABASE_SUFFIX:
            raise SystemExit("Wrong development database.")
        transaction = conn.transaction()
        await transaction.start()
        try:
            await seed(conn)
            await conn.execute("SET CONSTRAINTS ALL IMMEDIATE")
            await conn.execute((HERE / "03_example_vitedash.sql").read_text(encoding="utf-8"))
        except BaseException:
            await transaction.rollback()
            raise
        if os.getenv("CHECK") == "1":
            await transaction.rollback()
            print("Connected examples verified and rolled back.")
        else:
            await transaction.commit()
            print("Connected examples verified in development.")
    finally:
        await conn.close()


if __name__ == "__main__":
    asyncio.run(main())
