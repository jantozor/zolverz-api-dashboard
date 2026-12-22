import logging
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

from fastapi.responses import FileResponse, JSONResponse
from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from contextlib import asynccontextmanager
import db
import asyncpg
import cron_job
import mcp_server
import access
from config import settings
from routers import account, catalog, sales, subscriptions, tables, users
from routers import studio

@dataclass(frozen=True)
class SystemIds:
    system_user_id: UUID
    system_group_id: UUID

@asynccontextmanager
async def lifespan(app: FastAPI):
    if settings.demo_enabled and settings.ACCESS_MODE != "enforce":
        raise RuntimeError("The shared demo requires ACCESS_MODE=enforce.")
    await db.connect()
    rows = await db.fetch_json(
        "SELECT iam.system_id() AS system_id, iam.system_group_id() AS system_group_id"
    )
    if not rows or rows[0]["system_id"] is None:
        raise RuntimeError("System IDs are unavailable; run db-init first.")

    app.state.system_ids = SystemIds(
        system_user_id=UUID(rows[0]["system_id"]),
        system_group_id=UUID(rows[0]["system_group_id"]),
    )
    await access.load()                             # permission names and bits, the app group, the system key (access.py)
    mcp_server.refresh(agent_mcp)                   # after db.connect: the input fields list the enum values
    cron_job.start()                                # the daily jobs, cron_job.py
    yield
    cron_job.stop()
    await db.disconnect()

app = FastAPI(
    title="Zolverz Platform API",
    version="1.0.0",
    description="REST + MCP access to selected PostgreSQL tables. Click 'Authorize' and paste your API key.",
    lifespan=lifespan,
    # Every tag a route uses, with what its section holds (tests/api_controls checks that none is missing)
    openapi_tags=[
            {"name": "mcp", "description": "Also tools for AI agents, through the MCP server at /mcp."},
            {"name": "users", "description": "People, groups, members and their permissions, join codes, API keys and your profile."},
            {"name": "catalog", "description": "Group-owned items and platform-wide typed elements."},
            {"name": "tables", "description": "Scoped table reads. Generic writes are development tools only."},
            {"name": "sales", "description": "Workspace products, orders, issued documents and receipts."},
            {"name": "subscriptions", "description": "Coverage, checkout, renewals and manual receipts."},
            {"name": "system", "description": "Health and diagnostics."},
        ],
)

class CatchUnexpectedErrors:
    """Turns an error no handler caught into a 500 with a JSON detail, inside the CORS middleware.
    Without it Starlette answers such errors outside CORS, without access-control-allow-origin, so
    the browser hides the answer and every bug in a route looks like a CORS problem in the frontend.
    The full error still goes to the log. A plain ASGI middleware, so streamed answers (/mcp) pass
    through untouched."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        started = False

        async def send_tracking(message):
            nonlocal started
            if message["type"] == "http.response.start":
                started = True
            await send(message)

        try:
            await self.app(scope, receive, send_tracking)
        except Exception:
            if started:              # part of the answer is already out: nothing else can be sent
                raise
            logging.getLogger("uvicorn.error").exception("Unexpected error in %s %s", scope["method"], scope["path"])
            response = JSONResponse(status_code=500, content={
                "detail": "Unexpected error in the API. Its console shows what happened."})
            await response(scope, receive, send)


# Added before CORS, so CORS wraps it and its 500s carry the CORS headers too
app.add_middleware(CatchUnexpectedErrors)

# Add the deployed frontend's origin when adapting the template.
origins = ["http://localhost:5173"]

app.add_middleware(
    CORSMiddleware,
    allow_origins=origins,  # In production, restrict this to your frontend URL
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

@app.exception_handler(db.QueryError)
async def handle_query_error(request: Request, exc: db.QueryError) -> JSONResponse:
    return JSONResponse(status_code=400, content={"detail": str(exc)})


# A refusal from the database. Its own rules (the triggers) say why in plain words, and pass as
# they are. Its constraints would name tables and keys, so they get a sentence the user can act on:
# by the constraint's name, or by the kind of constraint.
#
# To add one when the database grows:
#   - the log line in handle_postgres_error shows the SQLSTATE and the constraint of every refusal
#     a user gets: copy that name here with a sentence
#   - or list every constraint in the database:
#       SELECT conrelid::regclass AS table_name, conname, contype, pg_get_constraintdef(oid)
#       FROM pg_constraint
#       WHERE connamespace::regnamespace::text NOT IN ('pg_catalog', 'information_schema')
#       ORDER BY 1, 2;
#     contype: f foreign key, u unique, p primary key, c check, x exclusion. A unique index
#     (CREATE UNIQUE INDEX) is reported under its own name too: \di in psql lists them.
#   - names PostgreSQL makes up: <table>_pkey, <table>_<column>_key (unique), <table>_<column>_fkey,
#     <table>_<column>_check; a CONSTRAINT name in the schema files is used as written
CONSTRAINT_MESSAGES = {
    "group_subgroups_parent_id_fkey": "Groups are still inside this group: take them out first.",
    "group_subgroups_pkey": "That group is already inside this group.",
    "chk_subgroup_not_self": "A group cannot be inside itself.",
    "uq_group_member": "That person is already a member of this group.",
    "groups_main_manager_id_fkey": "This person is the main manager of a group: hand the group over first.",
    "chk_individuals_time_zone": "Not a time zone: use a name like Europe/Berlin (an IANA name), not an offset.",
    "api_key_groups_pkey": "The key already works in this group.",
}
# By SQLSTATE, for constraints without a sentence above: class 23, integrity constraint violations
# (https://www.postgresql.org/docs/current/errcodes-appendix.html). The triggers' refusals use 23514
# too, but come without a constraint name, so they keep their own message.
CONSTRAINT_KINDS = {
    "23505": "That already exists.",                                          # unique_violation
    "23503": "It is still in use, or it refers to something that does not exist.",  # foreign_key_violation
    "23502": "A required value is missing.",                                  # not_null_violation
    "23514": "A value is not allowed here.",                                  # check_violation
    "23P01": "That overlaps with something that already exists.",             # exclusion_violation
}

@app.exception_handler(asyncpg.PostgresError)
async def handle_postgres_error(request: Request, exc: asyncpg.PostgresError) -> JSONResponse:
    constraint = getattr(exc, "constraint_name", None)
    if constraint:
        detail = CONSTRAINT_MESSAGES.get(constraint) or CONSTRAINT_KINDS.get(exc.sqlstate, "This change is not possible.")
    else:
        detail = exc.message              # the database's rules: written for the user (and lets an agent fix its call)
    logging.getLogger("uvicorn.error").info("Database refusal %s (constraint %s): %s", exc.sqlstate, constraint, exc)
    return JSONResponse(status_code=400, content={"detail": detail})


# The database too slow (the pool's command_timeout, config COMMAND_TIMEOUT) or not reachable: not a
# bug in the route, so a 503 the user can act on instead of the 500 "unexpected error"
@app.exception_handler(TimeoutError)
@app.exception_handler(asyncpg.ConnectionDoesNotExistError)   # the connection broke (a PostgresError, but no refusal: 503, not 400)
@app.exception_handler(ConnectionError)                      # the server refused or reset it
async def handle_database_unavailable(request: Request, exc: Exception) -> JSONResponse:
    logging.getLogger("uvicorn.error").warning("Database unavailable in %s %s: %r", request.method, request.url.path, exc)
    return JSONResponse(status_code=503, content={
        "detail": "The database took too long or was not reachable: try a smaller selection, or again later."})


@app.get("/health", tags=["system"], operation_id="health_check", summary="Check the API and its database")
async def health() -> dict[str, str]:
    """Answer {"status": "ok"} when the API runs and reaches its database. No login: for monitoring."""
    await db.get_pool().fetchval("SELECT 1")
    return {"status": "ok"}

# --- API Endpoints ---


@app.get("/", tags=["system"], operation_id="welcome", summary="Say the API is there")
def public_route() -> dict[str, str]:
    """A welcome message, without login: shows the API answers. The documentation is at /docs and /redoc."""
    return {"message": "Welcome! This is a public endpoint requiring no authentication."}

@app.api_route("/favicon.ico", methods=["GET", "HEAD"], include_in_schema=False)
def favicon() -> FileResponse:
    return FileResponse(Path(__file__).with_name("static") / "favicon.ico", media_type="image/vnd.microsoft.icon")

# Register new feature routers here, before mounting MCP.
app.include_router(tables.router)
if settings.APP_ENV == "development":
    app.include_router(tables.development_router)
if settings.demo_enabled:
    app.include_router(studio.router)
app.include_router(users.router)
app.include_router(account.router)
app.include_router(catalog.router)
app.include_router(catalog.downloads)
app.include_router(sales.router)
app.include_router(subscriptions.router)

# MCP server for AI agents, after the routers: it turns the routes tagged "mcp" into tools
agent_mcp = mcp_server.mount(app)
