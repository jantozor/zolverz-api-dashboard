"""Catalog REST operations. MCP exposes the same routes and permission checks."""

import csv
from io import StringIO
from typing import Annotated

from fastapi import APIRouter, Body, Header, HTTPException, status
from fastapi.responses import StreamingResponse

import crud
import db
from access import Caller
from routers.auth import VerifyAuth
from schemas import (
    ERROR_RESPONSES,
    LANG_PATTERN,
    CatalogPage,
    CreateElementRequest,
    CreateItemRequest,
    DeleteRequest,
    ElementId,
    ElementLink,
    ElementPage,
    ElementTranslationRequest,
    InsertRequest,
    ItemId,
    ItemTranslationRequest,
    RowsResponse,
    SaveElementTranslationRequest,
    SaveItemTranslationRequest,
    UpdateElementRequest,
    UpdateItemRequest,
    UpdateRequest,
)

downloads = APIRouter(prefix="/api/catalog", tags=["catalog"], dependencies=[VerifyAuth], responses=ERROR_RESPONSES)

router = APIRouter(
    prefix="/api/catalog",
    tags=["catalog", "mcp"],
    dependencies=[VerifyAuth],
    responses=ERROR_RESPONSES,
)

ITEMS = "catalog.items"
ITEM_TRANSLATIONS = "catalog.item_translations"
ELEMENTS = "catalog.elements"
ELEMENT_TRANSLATIONS = "catalog.element_translations"
CatalogLanguage = Annotated[str | None, Header(
    alias="X-Language", pattern=LANG_PATTERN, description="Omit to read the platform's default label.",
)]


def require_rows(rows: list[dict], detail: str) -> RowsResponse:
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, detail)
    return RowsResponse.of(rows)


@router.post("/items/list", operation_id="list_catalog_items")
async def list_items(caller: Caller, body: CatalogPage = Body(default_factory=CatalogPage)) -> RowsResponse:
    """List items in the selected group, ordered by ID."""
    await caller.require("read")
    rows = await db.fetch_json(
        "SELECT * FROM catalog.items WHERE group_id = $1 AND ($2::uuid IS NULL OR id > $2)"
        " ORDER BY id LIMIT $3", caller.working_group, body.after, body.limit,
    )
    return RowsResponse.of(rows)


@downloads.post("/items/export", operation_id="export_catalog_items",
             response_class=StreamingResponse, responses={200: {"content": {"text/csv": {}}}})
async def export_items(caller: Caller) -> StreamingResponse:
    """Download only the selected group's items, in ID order."""
    await caller.require_feature("catalog_csv_export", "read")

    async def chunks():
        output = StringIO()
        writer = csv.writer(output)
        writer.writerow(["id", "name", "created_at", "updated_at"])
        async with db.transaction(caller) as conn:
            query = "SELECT id, name, created_at, updated_at FROM catalog.items WHERE group_id=$1 ORDER BY id"
            async for uid, name, created, updated in conn.cursor(query, caller.working_group):
                # Spreadsheet applications can interpret user-entered names as formulas.
                if name.lstrip().startswith(("=", "+", "-", "@")) or name.startswith(("\r", "\t", "\n")):
                    name = "'" + name
                writer.writerow([uid, name, created.isoformat(), updated.isoformat()])
                if output.tell() >= 65536:
                    yield output.getvalue()
                    output.seek(0)
                    output.truncate()
            yield output.getvalue()

    return StreamingResponse(chunks(), media_type="text/csv", headers={
        "Content-Disposition": 'attachment; filename="catalog-items.csv"', "Cache-Control": "no-store",
    })


@router.post("/items/label", operation_id="get_catalog_item_label")
async def item_label(body: ItemId, caller: Caller, language: CatalogLanguage = None) -> RowsResponse:
    """Read an item's label in the requested language, with database fallback."""
    async with db.transaction() as conn:
        await caller.require_catalog_item(body.item_id, "read", conn=conn)
        return RowsResponse.of(await db.call_function(
            "catalog.item_label", p_item=body.item_id, p_lang=language, conn=conn,
        ))


@router.post("/items/create", operation_id="create_catalog_item", status_code=201)
async def create_item(body: CreateItemRequest, caller: Caller) -> RowsResponse:
    """Create an item in the selected group using its default-language name."""
    await caller.require("write")
    return await crud.create(ITEMS, {"name": body.name, "group_id": caller.working_group}, caller)


@router.post("/items/update", operation_id="update_catalog_item")
async def update_item(body: UpdateItemRequest, caller: Caller) -> RowsResponse:
    """Change the default-language name of an item in its owning group."""
    async with db.transaction(caller) as conn:
        group = await caller.require_catalog_item(body.item_id, "write", conn=conn)
        rows = await db.update_rows(UpdateRequest(
            table=ITEMS, values={"name": body.name}, filters={"id": body.item_id, "group_id": group},
        ), conn=conn)
    return RowsResponse.of(rows)


@router.post("/items/delete", operation_id="delete_catalog_item")
async def delete_item(body: ItemId, caller: Caller) -> RowsResponse:
    """Delete an item and its translations."""
    async with db.transaction(caller) as conn:
        group = await caller.require_catalog_item(body.item_id, "delete", conn=conn)
        rows = await db.delete_rows(DeleteRequest(
            table=ITEMS, filters={"id": body.item_id, "group_id": group},
        ), conn=conn)
    return RowsResponse.of(rows)


@router.post("/items/translations/save", operation_id="save_catalog_item_translation")
async def save_item_translation(body: SaveItemTranslationRequest, caller: Caller) -> RowsResponse:
    """Add or replace a non-default-language item label."""
    async with db.transaction(caller) as conn:
        group = await caller.require_catalog_item(body.item_id, "write", conn=conn)
        row = await db.insert_row(InsertRequest(
            table=ITEM_TRANSLATIONS, values={**body.model_dump(), "group_id": group},
        ), upsert_key=("item_id", "lang"), conn=conn)
    return RowsResponse.of([row])


@router.post("/items/translations/remove", operation_id="remove_catalog_item_translation")
async def remove_item_translation(body: ItemTranslationRequest, caller: Caller) -> RowsResponse:
    """Remove a translation from an item in its owning group."""
    async with db.transaction(caller) as conn:
        group = await caller.require_catalog_item(body.item_id, "delete", conn=conn)
        rows = await db.delete_rows(DeleteRequest(
            table=ITEM_TRANSLATIONS, filters={**body.model_dump(), "group_id": group},
        ), conn=conn)
    return require_rows(rows, "Catalog item translation not found.")


@router.post("/elements/list", operation_id="list_catalog_elements")
async def list_elements(caller: Caller, body: ElementPage = Body(default_factory=ElementPage)) -> RowsResponse:
    """List elements in one authorized scope, with a stable UUID cursor."""
    if body.scope == "platform":
        await caller.require_team("read")
        owner = None
    else:
        await caller.require("read")
        owner = caller.working_group
    rows = await db.fetch_json(
        "SELECT * FROM catalog.elements WHERE group_id IS NOT DISTINCT FROM $4::uuid"
        " AND NOT starts_with(key, 'subscription_') AND NOT starts_with(key, 'offer_')"
        " AND ($1::catalog.element_type IS NULL OR type = $1)"
        " AND ($2::uuid IS NULL OR id > $2) ORDER BY id LIMIT $3", body.type, body.after, body.limit, owner,
    )
    return RowsResponse.of(rows)


@router.post("/elements/label", operation_id="get_catalog_element_label")
async def element_label(body: ElementId, caller: Caller, language: CatalogLanguage = None) -> RowsResponse:
    """Read the name, description and JSON from the resolved language row."""
    await caller.require_catalog_record(body.element_id, "read")
    rows = await db.call_function("catalog.element_label", p_element=body.element_id, p_lang=language)
    return require_rows(rows, "Catalog element not found.")


@router.post("/elements/create", operation_id="create_catalog_element", status_code=201)
async def create_element(body: CreateElementRequest, caller: Caller) -> RowsResponse:
    """Create in the selected workspace or the Platform. Checkout keys are reserved."""
    if body.key.startswith(("subscription_", "offer_")):
        raise HTTPException(422, "This key is reserved for subscription checkout.")
    values = body.model_dump(exclude={"scope"})
    if body.scope == "group":
        await caller.require("write")
        values["group_id"] = caller.working_group
    else:
        await caller.require_team("write")
    return await crud.create(ELEMENTS, values, caller)


@router.post("/elements/update", operation_id="update_catalog_element")
async def update_element(body: UpdateElementRequest, caller: Caller) -> RowsResponse:
    """Change the supplied fields. Use an empty object to clear element data."""
    await caller.require_catalog_record(body.element_id, "write")
    return await crud.update(ELEMENTS, body.element_id, body.changes(), caller, "catalog element")


@router.post("/elements/delete", operation_id="delete_catalog_element")
async def delete_element(body: ElementId, caller: Caller) -> RowsResponse:
    """Delete an authorized element and its translations."""
    await caller.require_catalog_record(body.element_id, "delete")
    return await crud.delete(ELEMENTS, body.element_id, caller, "catalog element")


@router.post("/elements/translations/save", operation_id="save_catalog_element_translation")
async def save_element_translation(body: SaveElementTranslationRequest, caller: Caller) -> RowsResponse:
    """Save a non-default language. Omitted data keeps any existing object."""
    await caller.require_catalog_record(body.element_id, "write")
    return await crud.upsert(
        ELEMENT_TRANSLATIONS, body.model_dump(exclude_unset=True), ("element_id", "lang"), caller,
    )


@router.post("/elements/translations/remove", operation_id="remove_catalog_element_translation")
async def remove_element_translation(body: ElementTranslationRequest, caller: Caller) -> RowsResponse:
    """Remove one language from an authorized element."""
    await caller.require_catalog_record(body.element_id, "delete")
    async with db.transaction(caller) as conn:
        rows = await db.delete_rows(DeleteRequest(table=ELEMENT_TRANSLATIONS, filters=body.model_dump()), conn=conn)
    return require_rows(rows, "Catalog element translation not found.")


@router.post("/links/list", operation_id="list_element_links")
async def links(body: ElementId, caller: Caller) -> RowsResponse:
    """Incoming and outgoing relationships of one visible record."""
    await caller.require_catalog_record(body.element_id, "read")
    return RowsResponse.of(await db.fetch_json("""
        SELECT * FROM catalog.element_links WHERE source_id=$1 OR target_id=$1
        ORDER BY relation, source_id, target_id""", body.element_id))


async def _endpoints(body, caller, permission):
    source = await caller.require_catalog_record(body.source_id, permission)
    target = await caller.require_catalog_record(body.target_id, permission)
    if source != target:
        raise HTTPException(404, "Choose two records from the same workspace.")


@router.post("/links/create", operation_id="link_catalog_elements", status_code=201)
async def link(body: ElementLink, caller: Caller) -> RowsResponse:
    await _endpoints(body, caller, "write")
    return await crud.create("catalog.element_links", body.model_dump(), caller)


@router.post("/links/remove", operation_id="unlink_catalog_elements")
async def unlink(body: ElementLink, caller: Caller) -> RowsResponse:
    await _endpoints(body, caller, "delete")
    async with db.transaction(caller) as conn:
        return require_rows(await db.delete_rows(DeleteRequest(
            table="catalog.element_links", filters=body.model_dump()), conn=conn), "Relationship not found.")
