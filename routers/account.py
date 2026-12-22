"""Human-only recovery precedes group choice. No self-service body contains an account ID."""
import json
from datetime import datetime, timezone

import asyncpg
from fastapi import APIRouter, HTTPException, Response

import access
import db
import demo
from config import settings
from access import Caller
from privacy_job import send_message, worker_connection
from routers.auth import TokenAuth
from schemas import AccountAction, AccountModeration, RegisterAgain, BusinessCleanup, ERROR_RESPONSES

router = APIRouter(prefix="/api/users", tags=["users"], responses=ERROR_RESPONSES)


def _human(token):
    if token.get("auth_method") or not token.get("sub"):
        raise HTTPException(403, "Use your own login for this action.")
    return token["sub"]


async def _account(conn, token, *, lock=False):
    subject = _human(token)
    row = await conn.fetchrow("""
        SELECT i.id, i.status, i.email, i.email_verified, i.deletion_requested_at,
               i.deletion_requested_at + iam.deletion_wait() AS deletion_due_at,
               a.valid_from IS NULL OR a.valid_from <= to_timestamp($2) AS valid
        FROM iam.auth_identities a JOIN iam.individuals i ON i.id = a.individual_id
        WHERE a.subject = $1""" + (" FOR UPDATE OF i" if lock else ""), subject, token.get("iat"))
    if row and not row["valid"]:
        raise HTTPException(401, "Please sign in again.")
    if not row and lock:
        raise HTTPException(403, "No current account.")
    return row


async def _state(conn, row):
    blockers = await conn.fetch("SELECT * FROM iam.handover_required($1)", row["id"]) if row["status"] == "active" else []
    return {**{k: row[k] for k in ("status", "email_verified", "deletion_requested_at", "deletion_due_at")},
            "handover": [dict(g) for g in blockers]}


@router.post("/me/state", operation_id="account_state")
async def account_state(token: TokenAuth, response: Response):
    """Check recovery before ordinary first-login provisioning. Never provision here."""
    response.headers["Cache-Control"] = "no-store"
    pool = db.get_pool()
    row = await _account(pool, token)
    # An uninstalled demo must never block normal sign-in or account recovery.
    installed = settings.demo_enabled and await pool.fetchval(
        "SELECT EXISTS(SELECT FROM catalog.elements WHERE id=$1 AND group_id=$2 AND data ? 'generation')",
        demo.MANIFEST, demo.WORKSPACE)
    if row is None:
        retired = await pool.fetchval("SELECT iam.login_retired($1)", token["sub"])
        return {"status": "deleted" if retired else "new", "demo": installed}
    if row["status"] == "suspended":
        return {"status": "suspended"}
    return {**await _state(pool, row), "demo": installed}


@router.post("/me/register-again", operation_id="register_new_account", status_code=201)
async def register_again(body: RegisterAgain, token: TokenAuth):
    """Explicit fresh registration. Never join an existing account by matching its email."""
    subject = _human(token)
    info = await token.userinfo()
    if (subject != info.get("sub") or info.get("email_verified") is not True
            or not info.get("email") or not isinstance(token.get("iat"), int)):
        raise HTTPException(403, "Sign in again with a verified email.")
    try:
        async with db.transaction() as conn:
            uid = await conn.fetchval("SELECT iam.register_again($1,$2,$3,$4)", subject, info["email"],
                                      body.display_name, datetime.fromtimestamp(token["iat"], timezone.utc))
    except (asyncpg.CheckViolationError, asyncpg.UniqueViolationError):
        raise HTTPException(409, "Sign in again with a recent login and an unused verified email.")
    access._asked.pop(subject, None)
    return {"id": uid, "status": "active"}


@router.post("/me/lifecycle", operation_id="change_my_account")
async def lifecycle(body: AccountAction, token: TokenAuth):
    async with db.transaction() as conn:
        row = await _account(conn, token, lock=True)
        uid = row["id"]
        await db.set_config("iam.actor_id", str(uid), conn=conn)
        if body.action == "request_deletion" and not row["email_verified"]:
            raise HTTPException(409, "Verify your login email before requesting deletion.")
        if body.action == "reactivate":
            await conn.execute("SELECT iam.reactivate_person($1)", uid)
        elif body.action == "deactivate" or (body.action == "request_deletion" and row["status"] == "active"):
            await conn.execute("SELECT iam.deactivate_person($1,$2)", uid, body.action == "request_deletion")
        else:
            await conn.execute("SELECT iam.set_deletion_request($1,$2)", uid, body.action == "request_deletion")
        return await _state(conn, await _account(conn, token))


async def _export(token):
    async with db.transaction() as conn:
        row = await _account(conn, token, lock=True)
        data = await conn.fetchval("SELECT iam.account_export($1)", row["id"])
        if not data:
            raise HTTPException(403, "Account export unavailable.")
        return row, data


@router.post("/me/export", operation_id="download_my_account", response_class=Response)
async def download(token: TokenAuth):
    _, data = await _export(token)
    return Response(data, media_type="application/json", headers={
        "Cache-Control": "private, no-store", "Content-Disposition": 'attachment; filename="account.json"'})


@router.post("/me/export-email", operation_id="email_my_account")
async def email_export(token: TokenAuth):
    row, data = await _export(token)
    if not row["email_verified"]:
        raise HTTPException(403, "Verify your email first.")
    if not await send_message(row["email"], "Your account export", "Your requested account data is attached.",
                              json.dumps(json.loads(data), ensure_ascii=False, indent=2).encode()):
        raise HTTPException(503, "Delivery unavailable. Download your export instead.")
    return {"accepted": True}


@router.post("/moderate", operation_id="moderate_account")
async def moderate(body: AccountModeration, caller: Caller):
    if not await caller.is_platform_manager() or caller.id == body.user_id:
        raise HTTPException(403, "Only a Platform manager can moderate another account.")
    before, after = ("active", "suspended") if body.action == "suspend" else ("suspended", "active")
    async with db.transaction(caller) as conn:
        row = await conn.fetchrow("""
            UPDATE iam.individuals SET status = $3 WHERE id = $1 AND status = $2 AND id <> iam.system_id()
            RETURNING id, status""", body.user_id, before, after)
        if not row:
            raise HTTPException(409, "The account cannot make that transition.")
        return dict(row)


# Register one reviewed handler per business domain. No SQL identifiers come from the client.
async def _contact(body, caller):
    if body.audit_events:
        raise HTTPException(422, "Contacts have no audited snapshots.")
    async with db.transaction(caller) as conn:
        return await conn.fetchval("""DELETE FROM catalog.elements
            WHERE id=$1 AND group_id=$2 AND type='contacts' AND NOT starts_with(key,'subscription_')
            RETURNING id""", body.record_id, caller.working_group)


async def _item(body, caller):
    if body.audit_events:
        # Only the maintenance login can redact selected legacy events.
        try:
            conn = await worker_connection()
        except ValueError:
            raise HTTPException(503, "Configure the restricted audit cleanup login.")
        try:
            return await conn.fetchval("SELECT catalog.erase_item($1,$2,$3,$4)",
                                       caller.working_group, body.record_id, body.audit_events, caller.id)
        finally:
            await conn.close()
    async with db.transaction(caller) as conn:
        return await conn.fetchval("DELETE FROM catalog.items WHERE id=$1 AND group_id=$2 RETURNING id",
                                   body.record_id, caller.working_group)


_CLEANUP = {"catalog_contact": _contact, "catalog_item": _item}


@router.post("/privacy/cleanup", operation_id="cleanup_business_record")
async def cleanup(body: BusinessCleanup, caller: Caller):
    if (caller.key_id is not None or not await caller.has("delete", "manage_group")
            or not await caller.has("all_tables", "manage_managers", group=caller.app_group)):
        raise HTTPException(403, "Restricted to a Platform manager with authority in this workspace.")
    if not await _CLEANUP[body.domain](body, caller):
        raise HTTPException(404, "Record not found in this workspace.")
    return {"deleted": body.record_id}
