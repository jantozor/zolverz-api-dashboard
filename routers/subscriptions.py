"""Subscription checkout and manual settlement. Only capabilities are exposed to agents."""

from uuid import UUID, uuid4

from fastapi import APIRouter, HTTPException

import db
from access import Caller, feature_names
from routers.auth import VerifyAuth
from schemas import (
    ERROR_RESPONSES, RowsResponse, SubscriptionCancellation, SubscriptionCheckout,
    SubscriptionGrant, SubscriptionOffer, SubscriptionReceipt, SubscriptionSearch,
)

router = APIRouter(prefix="/api/subscriptions", tags=["subscriptions"],
                   dependencies=[VerifyAuth], responses=ERROR_RESPONSES)


@router.post("/capabilities", operation_id="subscription_capabilities", tags=["mcp"])
async def capabilities(caller: Caller) -> dict:
    """Effective features for this caller and workspace. Export also requires IAM read."""
    features = feature_names(await caller.features(caller.working_group))
    return {"features": features, "can_export": "catalog_csv_export" in features and await caller.has("read")}


# Immutable scoped contact keys bind a checkout to one beneficiary without email matching.
# Only this workflow creates these Platform contacts. Never take a buyer ID from checkout.
def contact_key(scope: str, owner: UUID) -> str:
    return f"subscription_{scope}_{owner.hex}"


OFFERS = """
    SELECT DISTINCT ON (p.product_id, p.currency) p.id AS price_id, p.amount::text, p.currency,
           f.plan_key, f.months, plan.scope, e.name, s.sku
    FROM sales.subscription_offers f
    JOIN sales.products s USING (product_id)
    JOIN catalog.elements e ON e.id = s.product_id
    JOIN sales.prices p ON p.product_id = s.product_id
    JOIN sales.subscription_plans plan ON plan.key = f.plan_key
    WHERE s.group_id = iam.system_group_id() AND s.active AND p.valid_from <= statement_timestamp()
    ORDER BY p.product_id, p.currency, p.valid_from DESC
"""

# Only invoices created for a single subscription unit and still awaiting activation.
PENDING = """
    SELECT i.id AS invoice_id, l.id AS line_id, f.plan_key, plan.scope, f.months,
           c.key AS buyer_key, c.name AS buyer, i.due_on, b.currency,
           b.total::text, b.outstanding::text
    FROM sales.orders o JOIN sales.invoices i ON i.order_id = o.id
    JOIN sales.invoice_lines il ON il.invoice_id = i.id
    JOIN sales.order_lines l ON l.id = il.order_line_id
    JOIN sales.prices p ON p.id = l.price_id
    JOIN sales.subscription_offers f USING (product_id)
    JOIN sales.subscription_plans plan ON plan.key = f.plan_key
    JOIN catalog.elements c ON c.id = o.buyer_id AND c.group_id = o.group_id
    CROSS JOIN LATERAL sales.invoice_balance(i.id) b
    WHERE o.group_id = iam.system_group_id() AND l.quantity = 1
      AND c.key ~ ('^subscription_' || plan.scope || '_[0-9a-f]{32}$')
      AND NOT EXISTS (SELECT FROM sales.invoice_lines other
                      WHERE other.invoice_id = i.id AND other.order_line_id <> l.id)
      AND NOT EXISTS (SELECT FROM sales.subscriptions WHERE paid_line_id = l.id)
"""


@router.post("/overview", operation_id="subscription_overview")
async def overview(caller: Caller) -> dict:
    """Plans, current offers, concrete terms and the signed-in buyer's pending invoices."""
    person = caller.require_person("Subscription overview")
    group = caller.working_group
    manager = await caller.has("manage_group")
    plans = await db.fetch_json("""
        SELECT key, scope, feature_mask FROM sales.subscription_plans ORDER BY feature_mask, key DESC
    """)
    for plan in plans:
        plan["features"] = feature_names(plan.pop("feature_mask"))
    offers = await db.fetch_json(f"SELECT price_id::text, amount, currency, plan_key, months, name, sku FROM ({OFFERS}) x")
    terms = await db.fetch_json("""
        SELECT s.id::text, s.plan_key, s.starts_at, s.ends_at, s.starts_at <= now() AS active,
               s.renewal_cancelled_at, s.paid_line_id IS NOT NULL AS paid,
               s.individual_id IS NOT NULL OR $3 AS can_manage
        FROM sales.subscriptions s WHERE s.ends_at > now() AND
            (s.individual_id = $1 OR (s.group_id = $2 AND ($3 OR EXISTS (
                SELECT FROM iam.group_members WHERE group_id = $2 AND individual_id = $1))))
        ORDER BY s.starts_at
    """, person, group, manager)
    keys = [contact_key("personal", person)]
    if manager:
        keys.append(contact_key("company", group))
    pending = await db.fetch_json(f"""
        SELECT invoice_id::text, plan_key, months, due_on, total, outstanding, currency
        FROM ({PENDING}) q WHERE buyer_key = ANY($1::text[])""", keys)
    return {**await capabilities(caller), "plans": plans, "offers": offers, "terms": terms,
            "pending": pending, "manage_company": manager, "billing_manager": await caller.is_platform_manager()}


async def lock_owner(conn, scope: str, owner: UUID) -> None:
    """Serialize checkouts, grants and payments for this beneficiary in the same order."""
    key = contact_key(scope, owner)
    await conn.execute("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", key)
    table = "iam.individuals" if scope == "personal" else "iam.groups"
    if not await conn.fetchval(f"SELECT id FROM {table} WHERE id=$1 AND status='active' FOR SHARE", owner):
        raise HTTPException(404, "Active beneficiary not found.")


@router.post("/checkout", operation_id="checkout_subscription", status_code=201)
async def checkout(body: SubscriptionCheckout, caller: Caller) -> dict:
    """Confirm a purchase or explicit renewal. Issue a pending invoice, never a payment."""
    caller.require_person("Subscription checkout")
    async with db.transaction(caller) as conn:
        offer = await conn.fetchrow(f"SELECT * FROM ({OFFERS}) x WHERE price_id=$1", body.price_id)
        if not offer:
            raise HTTPException(409, "That price is no longer available. Refresh Pricing.")
        scope = offer["scope"]
        owner = await caller.subscription_owner(scope)
        await lock_owner(conn, scope, owner)
        key = contact_key(scope, owner)
        # The approved template has no billing profile. Keep real names and email
        # out of immutable receipts. The invoice number identifies a payment.
        name = f"{scope.title()} subscription {owner.hex[-8:]}"
        if await conn.fetchval(f"SELECT EXISTS (SELECT FROM ({PENDING}) q WHERE buyer_key=$1)", key):
            raise HTTPException(409, "An invoice is already pending for this subscription.")
        if await conn.fetchval("""SELECT EXISTS (SELECT FROM sales.subscriptions
                WHERE (individual_id=$1 OR group_id=$2) AND starts_at > now())""",
                owner if scope == "personal" else None, owner if scope == "company" else None):
            raise HTTPException(409, "A future term is already scheduled.")
        seller = caller.app_group
        await conn.execute("""
            INSERT INTO catalog.elements(group_id,key,type,name,contact_kind)
            VALUES ($1,$2,'contacts',$3,$4) ON CONFLICT (group_id,key) DO NOTHING
        """, seller, key, name, "person" if scope == "personal" else "company")
        buyer = await conn.fetchval("""SELECT id FROM catalog.elements
            WHERE group_id=$1 AND key=$2 AND type='contacts'""", seller, key)
        if not buyer:
            raise HTTPException(409, "The billing contact key is reserved.")
        order = await conn.fetchval(
            "INSERT INTO sales.orders(group_id,buyer_id) VALUES ($1,$2) RETURNING id", seller, buyer)
        line = await conn.fetchval("""INSERT INTO sales.order_lines(order_id,price_id,quantity)
            VALUES ($1,$2,1) RETURNING id""", order, body.price_id)
        await conn.execute("INSERT INTO sales.document_versions(group_id,order_id) VALUES ($1,$2)", seller, order)
        bill = await conn.fetchval("""INSERT INTO sales.invoices(order_id,due_on)
            VALUES ($1,(clock_timestamp() AT TIME ZONE 'UTC')::date + 7) RETURNING id""", order)
        await conn.execute("INSERT INTO sales.invoice_lines(invoice_id,order_line_id) VALUES ($1,$2)", bill, line)
        await conn.execute("INSERT INTO sales.document_versions(group_id,invoice_id) VALUES ($1,$2)", seller, bill)
        return {"invoice_id": str(bill)}


@router.post("/cancel", operation_id="cancel_subscription_renewal")
async def cancel(body: SubscriptionCancellation, caller: Caller) -> dict:
    """Stop intended renewal for your paid term. Neither refunds nor voids posted invoices."""
    person = caller.require_person("Stopping renewal")
    group = caller.working_group if await caller.has("manage_group") else None
    async with db.transaction(caller) as conn:
        changed = await conn.fetchval("""
            UPDATE sales.subscriptions SET renewal_cancelled_at=clock_timestamp()
            WHERE id=$1 AND (individual_id=$2 OR group_id=$3) AND ends_at > now()
              AND renewal_cancelled_at IS NULL AND paid_line_id IS NOT NULL RETURNING ends_at
        """, body.subscription_id, person, group)
        if not changed:
            raise HTTPException(404, "No cancellable term found.")
        return {"ends_at": changed}


@router.post("/beneficiaries", operation_id="search_subscription_beneficiaries")
async def beneficiaries(body: SubscriptionSearch, caller: Caller) -> RowsResponse:
    """Find active people or groups for a complimentary term."""
    await caller.require_billing_manager()
    table, label = ("iam.individuals", "display_name") if body.scope == "personal" else ("iam.groups", "name")
    return RowsResponse.of(await db.fetch_json(f"""
        SELECT id, {label} AS name FROM {table} WHERE status='active'
        AND strpos(lower({label}),lower($1)) > 0 AND id <> iam.system_id()
        ORDER BY {label}, id LIMIT 25""", body.search))


@router.post("/grant", operation_id="grant_complimentary_subscription", status_code=201)
async def grant(body: SubscriptionGrant, caller: Caller) -> dict:
    """Grant an audited, expiring complimentary term without creating an invoice."""
    await caller.require_billing_manager()
    async with db.transaction(caller) as conn:
        scope = await conn.fetchval("""SELECT scope FROM sales.subscription_plans
            WHERE key=$1 AND scope <> 'free' AND $2 <> iam.system_id()""", body.plan_key, body.beneficiary_id)
        if not scope:
            raise HTTPException(400, "Choose a paid plan and active beneficiary.")
        await lock_owner(conn, scope, body.beneficiary_id)
        sid = await conn.fetchval("""
            INSERT INTO sales.subscriptions(plan_key,individual_id,group_id,starts_at,ends_at,reason)
            VALUES ($1,$2,$3,now(),$4,$5) RETURNING id""", body.plan_key,
            body.beneficiary_id if scope == "personal" else None,
            body.beneficiary_id if scope == "company" else None, body.ends_at, body.reason)
        return {"subscription_id": str(sid)}


@router.post("/pending", operation_id="pending_subscription_invoices")
async def pending(caller: Caller) -> RowsResponse:
    await caller.require_billing_manager()
    return RowsResponse.of(await db.fetch_json(f"""
        SELECT invoice_id::text, plan_key, buyer, months, due_on, total, outstanding, currency
        FROM ({PENDING}) q ORDER BY q.invoice_id"""))


@router.post("/receipt", operation_id="record_subscription_receipt")
async def receipt(body: SubscriptionReceipt, caller: Caller) -> dict:
    """Record a real manual receipt. Activate or extend only after settlement."""
    await caller.require_billing_manager()
    async with db.transaction(caller) as conn:
        bill = await conn.fetchrow(f"SELECT * FROM ({PENDING}) q WHERE invoice_id=$1", body.invoice_id)
        if not bill:
            raise HTTPException(404, "Pending subscription invoice not found.")
        scope = bill["scope"]
        owner = UUID(bill["buyer_key"].split("_")[-1])
        await lock_owner(conn, scope, owner)
        await conn.fetchval("SELECT sales.record_payment($1,$2,$3,$4,$5)", caller.app_group,
                            body.invoice_id, body.reference, body.currency, body.amount)
        balance = await conn.fetchval("SELECT outstanding FROM sales.invoice_balance($1)", body.invoice_id)
        if balance:
            return {"outstanding": str(balance)}
        await conn.execute("SET LOCAL TIME ZONE 'UTC'")
        sid = await conn.fetchval("""
            WITH term AS (
                SELECT greatest(now(), max(ends_at)) AS start FROM sales.subscriptions
                WHERE individual_id=$1 OR group_id=$2
            )
            INSERT INTO sales.subscriptions(plan_key,individual_id,group_id,starts_at,ends_at,paid_line_id)
            SELECT $3,$1,$2,start,start+make_interval(months => $4),$5 FROM term RETURNING id""",
            owner if scope == "personal" else None, owner if scope == "company" else None,
            bill["plan_key"], bill["months"], bill["line_id"])
        return {"outstanding": "0", "subscription_id": str(sid)}


@router.post("/offers", operation_id="create_subscription_offer", status_code=201)
async def create_offer(body: SubscriptionOffer, caller: Caller) -> dict:
    """Publish a new Platform SKU with its initial price. No hardcoded demo pricing."""
    await caller.require_billing_manager()
    async with db.transaction(caller) as conn:
        product = await conn.fetchval("""
            INSERT INTO catalog.elements(group_id,key,type,name) VALUES ($1,$2,'products',$3)
            RETURNING id""", caller.app_group, "offer_" + uuid4().hex, body.name)
        await conn.execute("INSERT INTO sales.products(product_id,group_id,sku) VALUES ($1,$2,$3)",
                           product, caller.app_group, body.sku)
        await conn.execute("INSERT INTO sales.subscription_offers(product_id,plan_key,months) VALUES ($1,$2,$3)",
                           product, body.plan_key, body.months)
        price = await conn.fetchval("INSERT INTO sales.prices(product_id,currency,amount) VALUES ($1,$2,$3) RETURNING id",
                                    product, body.currency, body.amount)
        return {"price_id": str(price)}
