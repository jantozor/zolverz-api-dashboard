"""Docker smoke test on the configured development database. Roll back all test rows."""
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from unittest.mock import patch
from uuid import uuid4

import httpx
from fastapi.testclient import TestClient

import db
from config import TEST_DATABASE_SUFFIX, settings
from main import app, agent_mcp
from routers import auth


RUN = uuid4().hex


class TestSession:
    """Share one outer transaction across HTTP calls. Route transactions become savepoints."""

    def __init__(self, conn):
        self.conn = conn

    @asynccontextmanager
    async def acquire(self):
        yield self.conn

    def __getattr__(self, name):
        return getattr(self.conn, name)


async def start_test():
    conn = await db.get_pool().acquire()
    if await conn.fetchval("SELECT current_database()") != settings.PG_DATABASE + TEST_DATABASE_SUFFIX:
        raise RuntimeError("Unexpected test database.")
    transaction = conn.transaction()
    await transaction.start()
    return conn, transaction


async def fixture():
    async with db.transaction() as conn:
        platform = await conn.fetchval("SELECT iam.system_group_id()")
        people = {}
        for name in ("Admin", "Manager", "Member", "Support"):
            uid = await conn.fetchval("""INSERT INTO iam.individuals(display_name,email,email_verified)
                VALUES ($1,$2,true) RETURNING id""", name, str(uuid4()) + "@example.test")
            await conn.execute("INSERT INTO iam.auth_identities(subject,individual_id,provider) VALUES ($1,$2,'test')",
                               RUN + name, uid)
            people[name] = uid
        for name, role in (("Admin", "team_manager"), ("Support", "team_support")):
            await conn.execute("""INSERT INTO iam.group_members(group_id,individual_id,role_id)
                VALUES ($1,$2,iam.system_role($3))""", platform, people[name], role)
        west, east, crew = [await conn.fetchval(
            "INSERT INTO iam.groups(name,main_manager_id) VALUES ($1,$2) RETURNING id", name + RUN, people["Manager"])
            for name in ("West", "East", "Crew")]
        await conn.execute("""INSERT INTO iam.group_members(group_id,individual_id,role_id)
            VALUES ($1,$3,iam.system_role('member')),($2,$3,iam.system_role('member'))""",
            crew, east, people["Member"])
        await conn.execute("""INSERT INTO iam.group_subgroups(parent_id,child_id,role_id)
            VALUES ($1,$2,iam.system_role('member'))""", west, crew)
        await conn.execute("""INSERT INTO catalog.items(group_id,name) VALUES
            ($1,'West watch'),($1,'=1+1'),($2,'East TV')""", west, east)
        key, digest, prefix = auth.new_api_key()
        await conn.fetchval("""SELECT key_id FROM iam.assign_api_key($1,iam.system_role('member'),
            p_name=>'Export',p_hash=>$2,p_prefix=>$3,p_valid=>interval '1 day')""", west, digest, prefix)
        restricted, digest, prefix = auth.new_api_key()
        await conn.execute("SELECT set_config('iam.actor_id',$1,true)", str(people["Member"]))
        kid = await conn.fetchval("""INSERT INTO iam.api_keys(name,individual_id,key_hash,prefix)
            VALUES ('Restricted',$1,$2,$3) RETURNING id""", people["Member"], digest, prefix)
        await conn.fetchval("SELECT key_id FROM iam.assign_api_key($1,iam.system_role('member'),0::bigint,p_key=>$2)",
                            east, kid)
        return platform, people, west, east, crew, key, restricted


async def mcp_capabilities(key, group):
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test",
                                 headers={"Authorization": "Bearer " + key}) as http:
        result = await agent_mcp._execute_api_tool(http, "subscription_capabilities",
            {"x_group_id": str(group)}, agent_mcp.operation_map)
        return result[0].text


def run(client):
    platform, people, west, east, crew, key, restricted = client.portal.call(fixture)

    def call(path, body=None, user="Admin", group=platform, code=200):
        endpoint = path if path.startswith("/") else "/api/subscriptions/" + path
        res = client.post(endpoint, json=body, headers={"X-Group-Id": str(group), "Authorization": "Bearer " + user})
        assert res.status_code == code, (path, code, res.status_code, res.text[:300])
        return res.text if res.headers.get("content-type", "").startswith("text/csv") else res.json()

    # Exercise the same first-manager path as db-init without consuming a real invitation.
    with patch.object(auth.Token, "userinfo", return_value={
            "sub": RUN + "test|first", "email": RUN + "@example.test", "email_verified": True, "name": "First"}):
        assert call("/api/users/me", user="test|first")["count"] == 1
        assert not call("/api/users/my-groups", user="test|first")["count"]
        code = client.portal.call(db.get_pool().fetchval, """SELECT code FROM iam.create_group_code(
            iam.system_group_id(),'member',iam.system_role('team_manager'))""")
        call("/api/users/redeem-code", {"code": code}, "test|first")
        assert call("overview", user="test|first")["billing_manager"]
        print("PASS first login, one-use Platform manager invitation and billing access")
    paths = client.get("/openapi.json").json()["paths"]
    assert client.get("/health").status_code == 200
    tools = {t.name for t in agent_mcp.tools}
    assert "subscription_capabilities" in tools and "export_catalog_items" not in tools
    assert {op["post"]["operationId"] for path, op in paths.items()
            if path.startswith("/api/subscriptions/")} & tools == {"subscription_capabilities"}
    for write in ("insert", "update", "delete"):
        assert "/api/" + write in paths
    for table in ("sales.subscriptions", "sales.subscription_plans", "sales.features", "sales.subscription_offers"):
        call("/api/select", {"table": table}, "Member", west, 403)
        call("/api/insert", {"table": table, "values": {"key": "bad"}}, code=403)
    csv = "/api/catalog/items/export"
    assert not call("overview", user="Member", group=east)["terms"]
    call(csv, user="Member", group=west, code=403)
    call("pending", user="Support", code=403)
    call("pending", user="Manager", group=west, code=403)
    grant = dict(plan_key="company", reason="Pilot", beneficiary_id=str(west),
                 ends_at=(datetime.now(timezone.utc) + timedelta(days=3)).isoformat())
    call("grant", grant, "Support", platform, 403)
    call("grant", grant, key, west, 403)
    call("grant", {**grant, "reason": "  "}, code=422)
    assert call("beneficiaries", {"scope": "company", "search": "West" + RUN})["rows"][0]["id"] == str(west)
    call("grant", grant, code=201)
    call("grant", grant, code=400)
    for user in (key, "Member"):
        data = call(csv, user=user, group=west)
        assert "West watch" in data and "East TV" not in data and "'=1+1" in data
    call(csv, user=key, group=east, code=403)
    call(csv, user="Member", group=crew, code=403)
    call("overview", user=key, group=west, code=403)
    assert "catalog_csv_export" in client.portal.call(mcp_capabilities, key, west)
    print("PASS OpenAPI, MCP capability tool, generic guards, complimentary, inherited and group-key CSV")
    issued = set()
    for scope, months, user, group in (("personal", 1, "Member", east), ("company", 12, "Manager", east)):
        offer = dict(plan_key=scope, months=months, sku=scope.upper() + RUN, name=scope, currency="EUR", amount="12")
        call("offers", offer, user, group, 403)
        price = call("offers", offer, code=201)
        if scope == "company":
            call("checkout", price, "Member", east, 403)
        call("checkout", {**price, "beneficiary_id": str(west)}, user, group, 422)
        order = call("checkout", price, user, group, 201)
        issued.add(order["invoice_id"])
        call("checkout", price, user, group, 409)
        assert call("overview", user=user, group=group)["pending"][0]["invoice_id"] == order["invoice_id"]
        assert any(row["invoice_id"] == order["invoice_id"] for row in call("pending")["rows"])
        receipt = {**order, "reference": "first", "amount": "5", "currency": "EUR"}
        call("receipt", receipt, user, group, 403)
        call("receipt", {**receipt, "amount": "13"}, code=400)
        assert call("receipt", receipt)["outstanding"] == "7"
        assert not call("capabilities", user=user, group=group)["can_export"]
        call("receipt", receipt, code=400)
        sid = call("receipt", {**receipt, "amount": "7", "reference": "second"})["subscription_id"]
        call("receipt", receipt, code=404)
        assert "East TV" in call(csv, user=user, group=group)
        assert "false" in client.portal.call(mcp_capabilities, restricted, east).lower()
        call(csv, user=restricted, group=east, code=403)
        assert not call("capabilities", user=restricted, group=east)["can_export"]
        cancel = {"subscription_id": sid}
        call("cancel", cancel, "Manager" if user == "Member" else "Member", east, 404)
        call("cancel", cancel, user, group)
        call("cancel", cancel, user, group, 404)
        assert call("capabilities", user=user, group=group)["can_export"]
        renewal = call("checkout", price, user, group, 201)
        issued.add(renewal["invoice_id"])
        call("receipt", {**receipt, **renewal, "amount": "12"})
        terms = call("overview", user=user, group=group)["terms"]
        assert len(terms) == 2 and terms[0]["ends_at"] == terms[1]["starts_at"]
        assert terms[0]["renewal_cancelled_at"] and not terms[1]["active"]
        call("checkout", price, user, group, 409)
        print("PASS", scope, months, "month checkout, partial payment, activation, cancellation and renewal")
    assert not issued.intersection(row["invoice_id"] for row in call("pending")["rows"])
    assert all(row["group_id"] is None for row in call("/api/catalog/elements/list", {})["rows"])
    assert client.portal.call(db.get_pool().fetchval, """SELECT count(*) FROM iam.audit_events
        WHERE action='subscriptions.insert' AND actor_id=$1 AND details::text NOT LIKE '%Pilot%'""", people["Admin"]) == 5
    print("PASS actor, privacy, pending list and global catalog isolation")


if __name__ == "__main__":
    if settings.APP_ENV != "development" or settings.ACCESS_MODE != "enforce" or settings.CREATE_SYSTEM_KEY:
        raise SystemExit("Tests require development, enforcement and CREATE_SYSTEM_KEY=false.")
    # Replace external JWT verification only. API keys and IAM lookup use their actual paths.
    with patch.object(auth, "_verify_jwt", lambda request, token: auth.Token({"sub": RUN + token})):
        with TestClient(app) as client:
            pool = db.get_pool()
            conn, transaction = client.portal.call(start_test)
            try:
                with patch.object(db, "get_pool", return_value=TestSession(conn)):
                    run(client)
                    client.portal.call(conn.execute, "SET CONSTRAINTS ALL IMMEDIATE")
            finally:
                client.portal.call(transaction.rollback)
                client.portal.call(pool.release, conn)
                print("Development test rows rolled back.")
