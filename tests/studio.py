"""Run after the optional Studio seed. Synthetic membership changes roll back."""
import json
import sys
from uuid import UUID, uuid5

import db
from config import settings
from tests.lifecycle import exercise, fixture

STUDIO = UUID("7d4c7305-2bcf-43dd-b81a-586b40671ec3")


async def join(member):
    await db.get_pool().execute("""INSERT INTO iam.group_members(group_id,individual_id,role_id)
        VALUES ($1,$2,iam.system_role('member'))""", STUDIO, member)


def run(client):
    _, people, *_ = client.portal.call(fixture)

    headers = {}
    if settings.demo_enabled:
        response = client.post("/api/demo/status", headers={"Authorization": "Bearer Admin"})
        headers["X-Demo-Generation"] = response.json()["generation"]

    def call(path, body=None, user="Member", status=200):
        res = client.post("/api/" + path, json=body or {}, headers={
            **headers, "X-Group-Id": str(STUDIO), "Authorization": "Bearer " + user})
        assert res.status_code == status, (path, status, res.status_code, res.text[:180])
        return res.json()

    def sees_studio():
        return any(g["group_id"] == str(STUDIO) for g in call("users/my-groups")["rows"])

    assert not sees_studio()
    assert any(g["group_id"] == str(STUDIO) and "write" in g["permissions"]
               for g in call("users/my-groups", user="Admin")["rows"])
    call("catalog/elements/list", {"scope": "group"}, status=403)
    call("sales/workspace", status=403)
    client.portal.call(join, people["Member"])
    assert sees_studio()
    rows = []
    while True:
        page = call("catalog/elements/list", {"scope": "group", "limit": 21,
                    "after": rows[-1]["id"] if rows else None})["rows"]
        rows.extend(page)
        if len(page) < 21:
            break
    assert len({r["id"] for r in rows}) == len(rows)
    assert any(r["data"].get("dataset") == "MANIFEST" for r in rows)
    workspace = call("sales/workspace", {"limit": 100})
    assert workspace["orders"] and workspace["invoices"]
    assert {o["buyer_id"] for o in workspace["orders"]} <= {r["id"] for r in rows}
    links = call("select", {"table": "catalog.element_links", "filters": {"group_id": str(STUDIO)},
                            "order_by": "source_id", "limit": 200})["rows"]
    assert links and all(r["group_id"] == str(STUDIO) for r in links)
    detail = next(r for r in rows if r["data"].get("dataset") == "PROFILE_DETAILS")
    change = {"element_id": detail["id"], "name": "Fictional test",
              "data": {**detail["data"], "value": {"name": "Fictional test"}}}
    call("catalog/elements/update", change, status=403)
    call("catalog/elements/update", change, user="Admin")
    assert call("catalog/elements/label", {"element_id": detail["id"]})["rows"][0]["name"] == change["name"]
    assert not call("sales/workspace")["can_write"]
    assert call("sales/workspace", user="Admin")["can_write"]
    if sys.argv[1:] == ["--layout"]:
        # Pipe the optional seeded workspace to the local UI test, never a visitor or credentials.
        examples = [row for row in rows if row["key"].startswith("vd_")
                    and str(uuid5(STUDIO, row["key"])) == row["id"]]
        ids = {row["id"] for row in examples}
        sales = dict(workspace, terms=[], versions=[])
        sales["products"] = [p for p in sales["products"] if p["product_id"] in ids]
        sales["orders"] = [o for o in sales["orders"] if o["buyer_id"] in ids]
        sales["invoices"] = [dict(i, payments=[]) for i in sales["invoices"]
                             if i["order_id"] in {o["id"] for o in sales["orders"]}]
        edges = [r for r in links if r["source_id"] in ids and r["target_id"] in ids]
        print("STUDIO_JSON " + json.dumps({"rows": examples, "sales": sales, "links": edges}))
    print("PASS Studio hidden and denied before membership, then visible with", len(rows),
          "elements and", len(workspace["orders"]), "orders. Can write:", workspace["can_write"])


if __name__ == "__main__":
    exercise(run)
