"""Development-only Catalog, Sales, MCP and privacy checks. All writes rolled back."""
from datetime import date, timedelta
import httpx
import db
from main import agent_mcp, app
from tests.lifecycle import exercise, fixture


async def workspace_tool(key, group):
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test",
                                 headers={"Authorization": "Bearer " + key}) as http:
        result = await agent_mcp._execute_api_tool(http, "sales_workspace",
            {"x_group_id": str(group)}, agent_mcp.operation_map)
        return result[0].text


def run(client):
    platform, people, west, east, crew, key, restricted = client.portal.call(fixture)

    def call(path, body=None, user="Manager", group=west, code=200):
        res = client.post("/api/" + path, json=body or {}, headers={
            "X-Group-Id": str(group), "Authorization": "Bearer " + user})
        assert res.status_code == code, (path, code, res.status_code, res.text[:300])
        return res.json()

    def create(kind, name, **fields):
        return call("catalog/elements/create", dict(scope="group", key=name.lower(), type=kind, name=name,
                                                    **fields), code=201)["rows"][0]["id"]

    company = create("contacts", "Lumen", contact_kind="company")
    buyer = create("contacts", "Mira", contact_kind="person")
    product = create("products", "Watch", data={"size": 45})
    link = dict(source_id=buyer, target_id=company, relation="works_for")
    call("catalog/links/create", link, code=201)
    assert call("catalog/links/list", {"element_id": buyer}, key)["count"] == 1
    call("catalog/links/remove", link, key, code=403)
    call("catalog/links/list", {"element_id": buyer}, group=east, code=404)
    call("catalog/elements/delete", {"element_id": buyer}, "Member", code=403)
    call("catalog/elements/translations/save", dict(element_id=product, lang="de", name="Uhr", data={}))
    call("sales/products", dict(product_id=product, sku="W1"), code=201)
    call("sales/products/status", dict(product_id=product, active=True))
    price = dict(product_id=product, currency="EUR", amount="12.25")
    call("sales/prices", price, group=east, code=404)
    price_id = call("sales/prices", price, code=201)["id"]
    term = call("sales/terms", dict(body="Within 7 days"))["id"]
    call("sales/terms", dict(term_id=term, body="In 7 Tagen", lang="de"))
    order = dict(buyer_id=buyer, lines=[dict(price_id=price_id, quantity=2)], term_id=term)
    call("sales/orders", order, key, code=403)
    call("sales/orders", order, group=east, code=404)
    sale = call("sales/orders", order, code=201)
    bill = dict(order_id=sale["id"], line_ids=sale["line_ids"], due_on=str(date.today()+timedelta(days=7)), lang="de")
    call("sales/invoices", bill, group=east, code=404)
    invoice = call("sales/invoices", bill, code=201)
    version = invoice["version_id"]
    doc = call("sales/workspace", user=key)
    assert doc["versions"][0]["content"]["lines"][0]["name"] == "Uhr", doc
    assert doc["versions"][0]["content"]["terms"] == "In 7 Tagen"
    assert doc["orders"][0]["lines"][0]["invoice_id"] == invoice["id"]
    assert not call("sales/workspace", group=east)["invoices"]
    assert "Uhr" in client.portal.call(workspace_tool, key, west)
    correction = dict(version_id=version, buyer="Mira Green", reason="Spelling")
    call("sales/documents/correct", correction, "Member", code=403)
    call("sales/documents/correct", correction)
    call("sales/documents/language", dict(version_id=version, lang="en"))
    pay = dict(invoice_id=invoice["id"], currency="EUR", reference="TEST-1", amount="10")
    call("sales/receipts", pay, code=403)
    call("sales/receipts", pay, "Admin")
    call("sales/receipts", {**pay, "reference":"TEST-2", "amount":"14.50"}, "Admin")
    assert float(call("sales/workspace")["invoices"][0]["outstanding"]) == 0
    for table in ("sales.prices", "sales.order_lines", "sales.invoices", "sales.invoice_lines",
                  "sales.document_versions", "sales.payments", "catalog.elements", "catalog.element_translations"):
        assert call("select", {"table":table}, key)["count"], table
        assert not call("select", {"table":table}, group=east)["count"], table
    cleanup = dict(domain="catalog_contact", record_id=company)
    call("users/privacy/cleanup", cleanup, "Member", code=403)
    call("users/privacy/cleanup", cleanup, "Admin", east, 404)
    call("users/privacy/cleanup", cleanup, "Admin")
    assert call("catalog/links/list", {"element_id":buyer})["count"] == 0
    print("PASS workspace links, localized versions, scope, keys, MCP, corrections, partial receipts and cleanup")


if __name__ == "__main__":
    exercise(run)
