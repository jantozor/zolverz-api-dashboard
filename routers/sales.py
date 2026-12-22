"""Seller-scoped commerce. Keep subscription checkout and its receipts separate."""
import json

from fastapi import APIRouter, Body, HTTPException

import db
from access import Caller
from schemas import (ERROR_RESPONSES, ProductOffer, ChangeProduct, PriceVersion, PaymentWording,
                     SalesPage, OrderConfirmation, IssueInvoice, DocumentLanguage, DocumentCorrection,
                     SubscriptionReceipt)

router = APIRouter(prefix="/api/sales", tags=["sales"], responses=ERROR_RESPONSES)

# Checkout buyers and subscription offers are managed only by the billing router.
_ORDERS = """SELECT o.* FROM sales.orders o JOIN catalog.elements c ON c.id=o.buyer_id
             WHERE o.group_id=$1 AND c.group_id=$1 AND NOT starts_with(c.key,'subscription_')"""
_PRODUCTS = """SELECT p.* FROM sales.products p WHERE p.group_id=$1
               AND NOT EXISTS (SELECT FROM sales.subscription_offers f WHERE f.product_id=p.product_id)"""


def _found(record):
    if record is None:
        raise HTTPException(404, "Record not found in this workspace.")
    return record


@router.post("/workspace", operation_id="sales_workspace", tags=["mcp"])
async def workspace(caller: Caller, page: SalesPage = Body(default_factory=SalesPage)):
    """Read one page per seller collection. Money and bigint references use strings."""
    group = await caller.require_seller("read")
    async with db.transaction(caller) as conn:
        async def rows(sql):
            return await db.fetch_json(sql + " LIMIT $2 OFFSET $3", group, page.limit, page.offset, conn=conn)

        products = await rows(f"""
            SELECT p.product_id, p.sku, p.active, e.name, e.key,
              (SELECT coalesce(json_agg(json_build_object('id',r.id::text,'amount',r.amount::text,
                   'currency',r.currency,'valid_from',r.valid_from,'current',
                   r.valid_from<=now() AND NOT EXISTS (SELECT FROM sales.prices n
                       WHERE n.product_id=r.product_id AND n.currency=r.currency
                         AND n.valid_from>r.valid_from AND n.valid_from<=now()))
                   ORDER BY r.valid_from DESC),'[]') FROM sales.prices r WHERE r.product_id=p.product_id) prices
            FROM ({_PRODUCTS}) p JOIN catalog.elements e ON e.id=p.product_id ORDER BY e.id DESC""")
        terms = await rows("""SELECT t.id::text,t.body,
              (SELECT coalesce(json_object_agg(lang,body),'{}') FROM sales.payment_term_translations
               WHERE term_id=t.id) translations FROM sales.payment_terms t WHERE group_id=$1 ORDER BY t.id DESC""")
        orders = await rows(f"""SELECT o.id::text,o.buyer_id,o.confirmed_at, d.content->>'buyer' buyer,
               d.content->>'total' total,d.content->>'currency' currency,
               (SELECT json_agg(json_build_object('id',l.id::text,'sku',s.sku,'name',e.name,'quantity',l.quantity,
                    'amount',p.amount::text,'price_id',l.price_id::text,'invoice_id',il.invoice_id::text)
                    ORDER BY l.id)
                FROM sales.order_lines l JOIN sales.prices p ON p.id=l.price_id
                JOIN sales.products s USING(product_id) JOIN catalog.elements e ON e.id=s.product_id
                LEFT JOIN sales.invoice_lines il ON il.order_line_id=l.id WHERE l.order_id=o.id) lines
               FROM ({_ORDERS}) o JOIN sales.document_versions d ON d.order_id=o.id AND d.source IS NOT NULL
               ORDER BY o.id DESC""")
        invoices = await rows(f"""SELECT i.id::text,i.order_id::text,i.due_on,i.issued_at,b.currency,
                 b.total::text,b.paid::text,b.outstanding::text,
                 (SELECT coalesce(json_agg(json_build_object('reference',reference,'amount',amount::text,
                    'received_at',received_at) ORDER BY received_at),'[]') FROM sales.payments
                    WHERE invoice_id=i.id) payments
               FROM sales.invoices i JOIN ({_ORDERS}) o ON o.id=i.order_id
               CROSS JOIN LATERAL sales.invoice_balance(i.id) b ORDER BY i.id DESC""")
        versions = await rows(f"""SELECT v.id::text,v.order_id::text,v.invoice_id::text,v.created_at,
                        v.lang,v.revision,v.reason,v.content
                FROM sales.document_versions v LEFT JOIN sales.invoices i ON i.id=v.invoice_id
                JOIN ({_ORDERS}) o ON o.id=coalesce(v.order_id,i.order_id)
                WHERE v.group_id=$1 ORDER BY v.id DESC""")
    human = caller.key_id is None
    return {"products": products, "terms": terms, "orders": orders, "invoices": invoices,
            "versions": versions, "can_write": await caller.has("write"),
            "can_correct": human and await caller.has("correct_documents"),
            "can_receive": human and await caller.has("all_tables", "manage_managers", group=caller.app_group)}


@router.post("/products", operation_id="register_product", status_code=201)
async def register_product(body: ProductOffer, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        return {"product_id": _found(await conn.fetchval("""
            INSERT INTO sales.products(group_id,product_id,sku)
            SELECT $1,id,$3 FROM catalog.elements WHERE group_id=$1 AND id=$2 AND type='products'
            RETURNING product_id""", group, body.product_id, body.sku))}


@router.post("/products/status", operation_id="change_product_status")
async def product_status(body: ChangeProduct, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        return {"active": _found(await conn.fetchval(f"""UPDATE sales.products SET active=$3
            WHERE product_id=$2 AND product_id IN (SELECT product_id FROM ({_PRODUCTS}) p)
            RETURNING active""", group, body.product_id, body.active))}


@router.post("/prices", operation_id="add_price_version", status_code=201)
async def price(body: PriceVersion, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        return {"id": _found(await conn.fetchval(f"""
            INSERT INTO sales.prices(product_id,amount,currency,valid_from)
            SELECT product_id,$3,$4,coalesce($5,clock_timestamp()) FROM ({_PRODUCTS}) p
            WHERE product_id=$2 RETURNING id::text""", group, body.product_id, body.amount,
                                                 body.currency, body.valid_from))}


@router.post("/terms", operation_id="save_payment_terms")
async def save_terms(body: PaymentWording, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        if body.lang:
            uid = await conn.fetchval("""INSERT INTO sales.payment_term_translations(term_id,lang,body)
                SELECT id,$3,$4 FROM sales.payment_terms WHERE group_id=$1 AND id=$2
                ON CONFLICT(term_id,lang) DO UPDATE SET body=excluded.body RETURNING term_id""",
                                      group, body.term_id, body.lang, body.body)
        elif body.term_id:
            uid = await conn.fetchval("""UPDATE sales.payment_terms SET body=$3
                WHERE group_id=$1 AND id=$2 RETURNING id""", group, body.term_id, body.body)
        else:
            uid = await conn.fetchval("INSERT INTO sales.payment_terms(group_id,body) VALUES($1,$2) RETURNING id",
                                      group, body.body)
        return {"id": str(_found(uid))}


async def _issue(conn, group, lang, order=None, invoice=None):
    return await conn.fetchval("""INSERT INTO sales.document_versions(group_id,order_id,invoice_id,lang)
        VALUES ($1,$2,$3,coalesce($4,iam.default_language())) RETURNING id::text""", group, order, invoice, lang)


@router.post("/orders", operation_id="confirm_order", status_code=201)
async def confirm(body: OrderConfirmation, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        order = _found(await conn.fetchval("""INSERT INTO sales.orders(group_id,buyer_id,term_id)
            SELECT $1,id,$3 FROM catalog.elements WHERE group_id=$1 AND id=$2 AND type='contacts'
              AND NOT starts_with(key,'subscription_')
              AND ($3::bigint IS NULL OR EXISTS (SELECT FROM sales.payment_terms WHERE id=$3 AND group_id=$1))
            RETURNING id""", group, body.buyer_id, body.term_id))
        inserted = await conn.fetch(f"""INSERT INTO sales.order_lines(order_id,price_id,quantity)
            SELECT $2,p.id,q.qty FROM unnest($3::bigint[], $4::int[]) q(price,qty)
            JOIN sales.prices p ON p.id=q.price JOIN ({_PRODUCTS}) s USING(product_id)
            RETURNING id""", group, order, [l.price_id for l in body.lines], [l.quantity for l in body.lines])
        if len(inserted) != len(body.lines):
            raise HTTPException(404, "Unknown price in this workspace.")
        version = await _issue(conn, group, body.lang, order=order)
        return {"id": str(order), "version_id": version, "line_ids": [str(row["id"]) for row in inserted]}


@router.post("/invoices", operation_id="issue_invoice", status_code=201)
async def issue(body: IssueInvoice, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        invoice = _found(await conn.fetchval(f"""INSERT INTO sales.invoices(order_id,due_on)
            SELECT id,$3 FROM ({_ORDERS}) o WHERE id=$2 RETURNING id""", group, body.order_id, body.due_on))
        lines = await conn.fetch("""INSERT INTO sales.invoice_lines(invoice_id,order_line_id)
            SELECT $1,id FROM sales.order_lines WHERE order_id=$2 AND id=ANY($3::bigint[]) RETURNING order_line_id""",
                                 invoice, body.order_id, body.line_ids)
        if len(lines) != len(body.line_ids):
            raise HTTPException(422, "Select unique whole lines from this order.")
        return {"id": str(invoice), "version_id": await _issue(conn, group, body.lang, invoice=invoice)}


async def _version(conn, group, version):
    return _found(await conn.fetchrow(f"""SELECT v.* FROM sales.document_versions v
        LEFT JOIN sales.invoices i ON i.id=v.invoice_id JOIN ({_ORDERS}) o ON o.id=coalesce(v.order_id,i.order_id)
        WHERE v.id=$2 AND v.group_id=$1""", group, version))


@router.post("/documents/language", operation_id="render_document_language")
async def render(body: DocumentLanguage, caller: Caller):
    group = await caller.require_seller("write")
    async with db.transaction(caller) as conn:
        v = await _version(conn, group, body.version_id)
        existing = await conn.fetchval("""SELECT id::text FROM sales.document_versions
            WHERE (order_id=$1 OR invoice_id=$2) AND lang=$3 ORDER BY revision DESC LIMIT 1""",
                                       v["order_id"], v["invoice_id"], body.lang)
        return {"version_id": existing or await _issue(conn, group, body.lang, v["order_id"], v["invoice_id"])}


@router.post("/documents/correct", operation_id="correct_document")
async def correct(body: DocumentCorrection, caller: Caller):
    group = await caller.require_seller("correct_documents", human=True)
    async with db.transaction(caller) as conn:
        await _version(conn, group, body.version_id)
        changes = body.model_dump(exclude_none=True, exclude={"reason", "version_id"})
        # Merge inside PostgreSQL to preserve exact numeric facts.
        uid = await conn.fetchval("""INSERT INTO sales.document_versions
            (group_id,order_id,invoice_id,lang,previous_id,reason,content)
            SELECT group_id,order_id,invoice_id,lang,id,$3,content || $4::jsonb
            FROM sales.document_versions WHERE id=$1 AND group_id=$2 RETURNING id::text""",
                                  body.version_id, group, body.reason, json.dumps(changes))
        return {"version_id": uid}


@router.post("/receipts", operation_id="record_manual_receipt")
async def receipt(body: SubscriptionReceipt, caller: Caller):
    group = await caller.require_seller("read", human=True)
    if not await caller.has("all_tables", "manage_managers", group=caller.app_group):
        raise HTTPException(403, "Manual settlement requires a Platform manager.")
    async with db.transaction(caller) as conn:
        _found(await conn.fetchval(f"""SELECT i.id FROM sales.invoices i
            JOIN ({_ORDERS}) o ON i.order_id=o.id WHERE i.id=$2""", group, body.invoice_id))
        payment = await conn.fetchval("SELECT sales.record_payment($1,$2,$3,$4,$5)",
                                      group, body.invoice_id, body.reference, body.currency, body.amount)
        return {"id": str(payment)}
