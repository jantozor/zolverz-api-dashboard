"""Opt-in membership and restore requests. No operator credentials in HTTP handlers."""
from fastapi import APIRouter, HTTPException, Response

import db
import demo
from access import Caller, Person

router = APIRouter(prefix="/api/demo", tags=["users"])


@router.post("/status", operation_id="demo_status")
async def status(me: Person, response: Response):
    me.require_person("Studio status")
    response.headers["Cache-Control"] = "no-store"
    state = await demo.state(db.get_pool())
    return {"group": demo.WORKSPACE, "generation": state["generation"],
            "pending": bool(state["requested"]),
            "can_reset": await can_reset(me)}


async def can_reset(me):
    return (me.key_id is None and me.id is not None
            and await me.has("manage_group", "delete", group=demo.WORKSPACE))


@router.post("/join", operation_id="join_demo")
async def join(me: Person):
    person = me.require_person("Join Studio")
    async with db.transaction(me) as conn:
        await demo.state(conn)
        # A public invitation can only add the built-in Member role. Never
        # replace an existing role or an explicit permission override.
        await conn.execute("""INSERT INTO iam.group_members(group_id, individual_id, role_id)
            VALUES($1,$2,iam.system_role('member'))
            ON CONFLICT ON CONSTRAINT uq_group_member DO NOTHING""", demo.WORKSPACE, person)
    return {"group_id": demo.WORKSPACE}


@router.post("/reset", status_code=202, operation_id="reset_demo")
async def reset(caller: Caller):
    if caller.working_group != demo.WORKSPACE or not await can_reset(caller):
        raise HTTPException(403, "Only a Studio manager can reset examples.")
    async with db.transaction(caller) as conn:
        queued = await conn.fetchval("""UPDATE catalog.elements
            SET data=data || '{"requested":true}'::jsonb
            WHERE id=$1 AND group_id=$2 AND NOT data ? 'requested'
            RETURNING id""", demo.MANIFEST, demo.WORKSPACE)
        if not queued:
            raise HTTPException(409, "A restore is already pending.")
    return {"pending": True}
