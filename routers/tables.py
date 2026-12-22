"""Authenticated table discovery and scoped reads for REST and MCP.

main.py mounts the three generic write tools only in development, for REST
testing. Applications change data through their dedicated feature routes.
"""

from fastapi import APIRouter

import db
from access import Caller
from routers.auth import VerifyAuth
from schemas import ERROR_RESPONSES, DeleteRequest, InsertRequest, RowsResponse, SelectRequest, UpdateRequest

def _table_router() -> APIRouter:
    return APIRouter(prefix="/api", tags=["tables"], dependencies=[VerifyAuth], responses=ERROR_RESPONSES)


router = _table_router()
development_router = _table_router()


@router.post("/tables", operation_id="list_tables", response_model=RowsResponse,
             tags=["mcp"], summary="List the tables you can read")
async def list_tables(caller: Caller) -> RowsResponse:
    """The tables select_rows reads for you, each with its columns and their types: every table
    for the platform team, else the tables of groups and people."""
    return RowsResponse.of([{"table": table, "columns": db.schema[table]} for table in await caller.readable_tables()])


# operation_id is the tool name agents see (mcp_server.py). The summary and docstring are its
# description, which agents read to decide when to use it.
@router.post("/select", operation_id="select_rows", response_model=RowsResponse,
             tags=["mcp"], summary="Read rows from a table")
async def select_rows(body: SelectRequest, caller: Caller) -> RowsResponse:
    """Read rows from a table with optional filters (see filters), sorting and paging.
    If you don't know the columns yet, call it with a small limit and no filters first.
    Tables of groups and people return only the rows you may see; the others only the platform
    team reads."""
    return RowsResponse.of(await db.select_rows(body, scope=await caller.scope_for(body.table)))


@development_router.post("/insert", operation_id="insert_row", response_model=RowsResponse,
             summary="Insert one row")
async def insert_row(body: InsertRequest, caller: Caller) -> RowsResponse:
    """Insert one row into a table. Returns the created row, including
    generated ids and default values. For the platform team; never personal data."""
    await caller.require_generic(body.table, "write")
    async with db.transaction(caller) as conn:
        row = await db.insert_row(body, conn=conn)
    return RowsResponse.of([row])


@development_router.post("/update", operation_id="update_rows", response_model=RowsResponse,
             summary="Update rows that match filters")
async def update_rows(body: UpdateRequest, caller: Caller) -> RowsResponse:
    """Update rows matching ALL filters and return the updated rows. If more than
    `max_affected` rows match, the change is rolled back and an error is returned. For the platform
    team; never personal data."""
    await caller.require_generic(body.table, "write")
    async with db.transaction(caller) as conn:
        row = await db.update_rows(body, conn=conn)
    return RowsResponse.of(row)


@development_router.post("/delete", operation_id="delete_rows", response_model=RowsResponse,
             summary="Delete rows that match filters")
async def delete_rows(body: DeleteRequest, caller: Caller) -> RowsResponse:
    """Delete rows matching ALL filters and return the deleted rows. If more than
    `max_affected` rows match, nothing is deleted and an error is returned.
    Check the rows with select_rows first if you are not sure what the filters match. For the
    platform team; never personal data."""
    await caller.require_generic(body.table, "delete")
    async with db.transaction(caller) as conn:
        row = await db.delete_rows(body, conn=conn)
    return RowsResponse.of(row)
