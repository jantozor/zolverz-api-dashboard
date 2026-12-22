"""One opt-in Studio. No role, group or identity comes from a demo request body."""
from uuid import uuid5

from fastapi import HTTPException

from db_vitedash import WORKSPACE

OWNER = uuid5(WORKSPACE, "manager")
MANIFEST = uuid5(WORKSPACE, "vd_manifest_0")
LOCK = "zolverz-vitedash-restore"
# Catalog and Sales require a generation for every new mutation by default.
READS = {"list_catalog_items", "get_catalog_item_label", "export_catalog_items",
         "list_catalog_elements", "get_catalog_element_label", "list_element_links", "sales_workspace"}
PROTECTED = {"update_group", "delete_group", "create_group", "add_subgroup", "remove_subgroup",
             "create_group_code", "cleanup_business_record"}


def authorize(caller, request):
    route = request.scope["route"]
    if route.operation_id in PROTECTED:
        raise HTTPException(403, "Studio is reserved for shared examples.")
    if route.operation_id == "reset_demo" or (
            {"catalog", "sales"}.intersection(route.tags) and route.operation_id not in READS):
        caller.demo_revision = request.headers.get("X-Demo-Generation", "")


async def state(conn):
    row = await conn.fetchrow("""
        SELECT data->>'generation' AS generation, data->>'requested' AS requested,
               created_at FROM catalog.elements WHERE id=$1 AND group_id=$2
        AND key='vd_manifest_0'""", MANIFEST, WORKSPACE)
    if not row or not row["generation"]:
        raise HTTPException(503, "Studio requires demo-install.")
    return row


async def guard_write(conn, revision):
    # Hold the lock through the mutation, including writes through CRUD and MCP.
    await conn.execute("SELECT pg_advisory_xact_lock_shared(hashtext($1))", LOCK)
    row = await state(conn)
    if row["requested"] or revision != row["generation"]:
        raise HTTPException(409, "Studio is being restored or has changed. Reload the page.")
