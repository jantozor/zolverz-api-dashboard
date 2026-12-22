"""Restricted maintenance login and SMTP. The public API pool has no worker grants."""
import asyncio
import logging
import smtplib
import ssl
from email.message import EmailMessage
from email.headerregistry import Address
from urllib.parse import urlsplit

import asyncpg

from config import settings

log = logging.getLogger("uvicorn.error")


def _deliver(recipient: str, subject: str, text: str, attachment: bytes | None):
    message = EmailMessage()
    message["From"] = Address(addr_spec=settings.SMTP_FROM)
    message["To"] = Address(addr_spec=recipient)
    message["Subject"] = subject
    message.set_content(text)
    if attachment is not None:
        message.add_attachment(attachment, maintype="application", subtype="json", filename="account.json")
    with smtplib.SMTP(settings.SMTP_HOST, settings.SMTP_PORT, timeout=10) as smtp:
        if settings.SMTP_STARTTLS:
            smtp.starttls(context=ssl.create_default_context())
        if settings.SMTP_USER:
            smtp.login(settings.SMTP_USER, settings.SMTP_PASSWORD.get_secret_value())
        return not smtp.send_message(message, to_addrs=[recipient])


async def send_message(recipient, subject, text, attachment=None):
    if not settings.SMTP_HOST or not settings.SMTP_FROM:
        return False
    if settings.APP_ENV != "live" and settings.SMTP_HOST != "mailpit":
        return False
    if settings.APP_ENV == "live" and not settings.SMTP_STARTTLS:
        return False
    try:
        return await asyncio.to_thread(_deliver, recipient, subject, text, attachment)
    except Exception:
        log.warning("SMTP did not confirm delivery")
        return False


async def process_due(conn):
    """The database records retries. Never hold a row lock while talking to SMTP."""
    for row in await conn.fetch("SELECT * FROM iam.due_accounts()"):
        person, requested = row["person"], row["requested"]
        recipient, accepted = row["recipient"], row["accepted"]
        try:
            if accepted is None:
                note = "SELECT iam.note_delivery($1,$2,$3,$4)"
                if not await conn.fetchval(note, person, requested, recipient, False):
                    continue
                if not await send_message(recipient, "Your account deletion",
                                          "The waiting period has ended. Your account is scheduled for erasure."):
                    continue
                if not await conn.fetchval(note, person, requested, recipient, True):
                    continue
                accepted = await conn.fetchval(
                    "SELECT accepted FROM iam.due_accounts() WHERE person=$1 AND requested=$2", person, requested)
            if accepted:
                await conn.fetchval("SELECT iam.erase_account($1,$2,$3)", person, requested, accepted)
        except asyncpg.PostgresError as error:
            log.error("Account maintenance deferred (SQLSTATE %s)", error.sqlstate)


async def worker_connection():
    dsn = settings.PRIVACY_DATABASE_URL.get_secret_value()
    if not dsn:
        raise ValueError("No restricted maintenance connection configured")
    target, app = urlsplit(dsn), urlsplit(settings.DATABASE_URL.get_secret_value())
    if (target.hostname, target.port, target.path) != (app.hostname, app.port, app.path):
        raise ValueError("The maintenance login must use the current application database")
    conn = await asyncpg.connect(dsn, timeout=10, command_timeout=30)
    try:
        if await conn.fetchval("""SELECT rolsuper OR rolcreaterole OR rolcreatedb
                OR has_table_privilege('iam.individuals','UPDATE')
                OR has_table_privilege('iam.audit_events','DELETE')
                FROM pg_roles WHERE rolname=current_user"""):
            raise ValueError("Use a dedicated maintenance login with function grants only")
        return conn
    except BaseException:
        await conn.close()
        raise


async def maintenance():
    conn = await worker_connection()
    try:
        await process_due(conn)
        for action, days in settings.AUDIT_RETENTION_DAYS.items():
            await conn.fetchval("SELECT iam.expire_events($1,$2,true)", action, days)
    finally:
        await conn.close()
