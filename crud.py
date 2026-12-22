"""One-row writes for the routes: create, update, delete or upsert one row of a table, as the caller.

Each runs in its own transaction as the caller (db.transaction: the audit records who, and the key
when it is one), answers 404 when the id matches no row, and returns the API's answer (RowsResponse).
The SQL is db.py's (insert_row, update_rows, delete_rows); the permission check stays in the route,
before the call. A route that does more than one thing in its transaction writes it out itself.

    await caller.require_team("write")
    return await crud.update(ELEMENTS, body.element_id, body.changes(), caller, "catalog element")
"""
from typing import Any, Sequence

from fastapi import HTTPException, status

import db
from access import Access
from schemas import DeleteRequest, InsertRequest, RowsResponse, UpdateRequest

ID_COLUMN = "id"        # the primary key of the app's tables


async def create(table: str, values: dict[str, Any], caller: Access) -> RowsResponse:
    """Insert one row and return it, with its id and defaults."""
    async with db.transaction(caller) as conn:
        row = await db.insert_row(InsertRequest(table=table, values=values), conn=conn)
    return RowsResponse.of([row])


async def upsert(table: str, values: dict[str, Any], key: Sequence[str], caller: Access) -> RowsResponse:
    """Insert one row, or change the row that has the same values in the key columns (a translation:
    its row's id and lang), and return it."""
    async with db.transaction(caller) as conn:
        row = await db.insert_row(InsertRequest(table=table, values=values), upsert_key=key, conn=conn)
    return RowsResponse.of([row])


async def update(table: str, row_id: Any, values: dict[str, Any], caller: Access, what: str) -> RowsResponse:
    """Change the row with this id and return it. No such row: 404 "No <what> with id '<row_id>'."."""
    async with db.transaction(caller) as conn:
        rows = await db.update_rows(UpdateRequest(table=table, values=values, filters={ID_COLUMN: row_id}), conn=conn)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"No {what} with {ID_COLUMN} '{row_id}'.")
    return RowsResponse.of(rows)


async def delete(table: str, row_id: Any, caller: Access, what: str) -> RowsResponse:
    """Delete the row with this id and return it. No such row: 404 "No <what> with id '<row_id>'."."""
    async with db.transaction(caller) as conn:
        rows = await db.delete_rows(DeleteRequest(table=table, filters={ID_COLUMN: row_id}), conn=conn)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"No {what} with {ID_COLUMN} '{row_id}'.")
    return RowsResponse.of(rows)
