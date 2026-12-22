"""User operations: the business rules for users.
 
Every route is a POST that receives all its input in the JSON body; the body is
declared in schemas.py. The routes reuse the generic operations from db.py by building
the same request models the generic tools receive (InsertRequest, DeleteRequest...),
and keep related rows consistent by running several operations in one transaction.
Constraint errors (duplicate email, missing required column...) come straight from
PostgreSQL as a 400.
"""

from datetime import timedelta
from uuid import UUID

import asyncpg
from fastapi import APIRouter, HTTPException, status

import crud
import demo
import db
import access
from access import Caller, Person
from config import settings
from routers.auth import VerifyAuth, new_api_key
from schemas import *

# Adjust these to your schema.
USERS_TABLE = "iam.individuals"
ID_COLUMN = "id"
GROUPS_TABLE = "iam.groups"
MEMBERSHIP_TABLE = "iam.group_members"
SUBGROUPS_TABLE = "iam.group_subgroups"
GRANTS_TABLE = "iam.permission_grants"
PERMISSIONS_TABLE = "iam.permissions"

router = APIRouter(
    prefix="/api/users",
    tags=["users"],
    dependencies=[VerifyAuth],
    responses=ERROR_RESPONSES,     # 400, 401, 403: documented once for every route here
)

# --- the person logged in -------------------------------------------------------------------

@router.post("/my-groups", operation_id="list_my_groups", response_model=RowsResponse, tags=["mcp"], summary="List my groups")
async def list_my_groups(me: Person) -> RowsResponse:
    """Return the groups the person logged in can work in, for the dashboard's drop-down: the
    groups they are a direct member of, those they are in through a group below where that gives a
    permission, and the groups below theirs that a role above reaches (a main manager's role reaches
    every group below). Each row: group_id, name, roles (how they are in it, e.g. "Main manager in
    Organization 1, above"), permissions (the keys of what they may do there), parent_ids (the
    groups it sits in, to draw the tree) and may_hand_over (whether they may hand it over or delete
    it: its main manager, or one above; a team manager may too in every customer group, which this
    flag does not show). The groups they joined directly come first, in the order
    they joined: open the one the browser remembers, otherwise the first. One of the two routes
    without X-Group-Id (with redeem_group_code and list_my_api_keys), since it is how the frontend
    finds one; keep the permissions to show or hide what the page offers. With an API key: its
    groups, with what it may do there."""
    if me.key_id is not None:
        rows = await db.call_function("iam.groups_of_key", p_key=me.key_id)
        return RowsResponse.of([{**row, "may_hand_over": False} for row in rows])   # a key never does
    return RowsResponse.of(await db.call_function("iam.groups_of", p_user=me.id))

@router.post("/create-my-group", operation_id="create_my_group", response_model=RowsResponse,
             summary="Create a group of my own")
async def create_my_group(body: CreateMyGroupRequest, caller: Person) -> RowsResponse:
    """Create a group of the person logged in, with this name (for a household, the family
    name) and them as its main manager, and return it as list_my_groups shows it: work in it with its
    group_id as X-Group-Id. For someone with no code to join their family's household
    (redeem_group_code), typically a new person in no group yet (list_my_groups is empty); each call
    makes one more group. Needs the person logged in: an API key cannot."""
    me = caller.require_person("Creating a group of your own")
    async with db.transaction(caller) as conn:
        # As create_group does; the database makes them its main manager and puts it under the Platform group
        row = await db.insert_row(InsertRequest(table=GROUPS_TABLE, values={"name": body.name.strip(), "main_manager_id": me}),
                                  conn=conn)
        groups = await db.call_function("iam.groups_of", p_user=me, conn=conn)
    return RowsResponse.of([g for g in groups if g["group_id"] == row["id"]])


@router.post("/subgroups", operation_id="list_subgroups", response_model=RowsResponse,
             summary="List the groups inside a group")
async def list_subgroups(body: ListSubgroupsRequest, caller: Caller) -> RowsResponse:
    """Return the groups directly inside the group of X-Group-Id, by name, a page at a time (text: part
    of the name): group_id and name only, for the group's page. Needs read in the group; what is inside
    them (members and subgroups) needs rights in those groups. Not part of list_my_groups: a group
    can hold very many (the Platform group holds every customer group)."""
    await caller.require("read")
    rows = await db.call_function("iam.subgroups_of", p_group=caller.working_group, p_text=body.text,
                                  p_limit=body.limit, p_offset=body.offset)
    return RowsResponse.of(rows)

@router.post("/members", operation_id="list_group_members", response_model=RowsResponse, summary="List a group's members")
async def list_group_members(caller: Caller) -> RowsResponse:
    """Return the members of the group of X-Group-Id, by name only: individual_id, display_name, role, via (the group
    below they are in it through, or null for a direct member), joined, role_permissions (what that
    role gives here, as a bit mask: a manager's includes manage_members) and is_me (your own rows).
    Email, locale and the rest of a person's profile are theirs: only they see them. Needs
    view_members in the group."""
    await caller.require("view_members")
    rows = await db.call_function("iam.members_of", p_group=caller.working_group)
    me = str(caller.id) if caller.id is not None else None
    return RowsResponse.of([{**row, "is_me": me is not None and str(row["individual_id"]) == me} for row in rows])

# --- users ---------------------------------------------------------------------------

@router.post("/create", operation_id="create_user", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Create a user")
async def create_user(body: CreateUserRequest, caller: Caller) -> RowsResponse:
    """Create a user and return it, including its generated id."""
    await caller.require_team("manage_members")
    async with db.transaction(caller) as conn:
        row = await db.insert_row(InsertRequest(table=USERS_TABLE, values=body.model_dump(exclude_none=True)), conn=conn)
        # await conn.execute(
        #     """
        #     INSERT INTO iam.group_members (group_id, individual_id, role_id)
        #     SELECT iam.system_group_id(), $1::uuid, iam.system_role('member')
        #     WHERE NOT EXISTS (
        #         SELECT 1 FROM iam.group_members
        #         WHERE group_id = iam.system_group_id()
        #           AND individual_id = $1::uuid
        #           AND via_group_id IS NULL
        #     )
        #     """,
        #     row["id"],
        # )
    return RowsResponse.of([row])

PROFILE_COLUMNS = ["id", "display_name", "email", "email_verified", "given_name", "family_name", "locale",
                   "time_zone", "status", "created_at"]

@router.post("/me", operation_id="get_my_profile", response_model=RowsResponse,
             summary="Get your profile")
async def get_my_profile(me: Person) -> RowsResponse:
    """Return your own profile: your id, display name, email (and whether it is verified), given and
    family name, language, time zone, the status of your account and when it was created. Without
    X-Group-Id, like update_user: it needs no group. A key of yours reads it too; a group key has no
    profile (400)."""
    person = me.person("A profile")
    rows = await db.select_rows(SelectRequest(table=USERS_TABLE, columns=PROFILE_COLUMNS,
                                              filters={ID_COLUMN: person}, limit=1))
    return RowsResponse.of(rows)

@router.post("/update", operation_id="update_user", response_model=RowsResponse,
             summary="Update your profile")
async def update_user(body: UpdateUserRequest, me: Person) -> RowsResponse:
    """Change the fields of your own profile that you send and return it. Fields you leave out stay
    as they are; send null to clear an optional field. Without X-Group-Id. Your email and the status
    of your account are changed by the platform team. A key of yours may change it too; a group key
    has no profile (400)."""
    person = me.person("A profile")
    async with db.transaction(me) as conn:
        rows = await db.update_rows(
            UpdateRequest(table=USERS_TABLE, values=body.changes(), filters={ID_COLUMN: person}), conn=conn)
    return RowsResponse.of(rows)

# Account moderation and self-service lifecycle actions live in account.py.

# --- groups ---------------------------------------------------------------------------

@router.post("/create-group", operation_id="create_group", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Create a group")
async def create_group(body: CreateGroupRequest, caller: Caller) -> RowsResponse:
    """Create a group inside the group you work in (X-Group-Id) and return it, including its
    generated id. Needs manage_subgroups there. The main manager becomes a direct member with the
    Main manager role. It is linked there as guest (no role there for its members: add_subgroup's
    role_id gives one). For a customer: the platform team creates the group in the Platform group with a
    team member as main manager, then gives the customer a main-manager join code
    (create_group_code); redeeming it hands the group over."""
    await caller.require("manage_subgroups")
    async with db.transaction(caller) as conn:
        row = await db.insert_row(InsertRequest(table=GROUPS_TABLE, values=body.model_dump(exclude_none=True)),
                                  conn=conn)
        if caller.working_group != caller.app_group:     # the database links a group without parent under the app group
            await conn.execute("INSERT INTO iam.group_subgroups (parent_id, child_id, role_id) "
                               "VALUES ($1, $2, iam.system_role('guest'))", caller.working_group, row["id"])
    return RowsResponse.of([row])

@router.post("/update-group", operation_id="update_group", response_model=RowsResponse,
             summary="Update a group")
async def update_group(body: UpdateGroupRequest, caller: Caller) -> RowsResponse:
    """Change the fields you send of the group of X-Group-Id and return it. Fields you leave out
    stay as they are. A new main manager becomes a direct member with the Main manager role; the
    previous one stays a direct member as Manager. Only the main manager (or one above) can hand it
    over; the rest needs manage_group."""
    if "main_manager_id" in body.changes():
        await caller.require_main_manager_rights()
    else:
        await caller.require("manage_group")
    async with db.transaction(caller) as conn:
        rows = await db.update_rows(
            UpdateRequest(table=GROUPS_TABLE, values=body.changes(), filters={ID_COLUMN: caller.working_group}),
            conn=conn)
    return RowsResponse.of(rows)

@router.post("/delete-group", operation_id="delete_group", response_model=RowsResponse,
             summary="Delete a group")
async def delete_group(caller: Caller) -> RowsResponse:
    """Delete the group of X-Group-Id and return it. Its memberships, personal permissions, custom
    roles and its links to the groups above are removed with it. Fails with 400 while groups are
    inside it (remove_subgroup them first). To keep the group and its members, set its status to
    archived with update_group instead (manage_group). Deleting cannot be undone, so it is the
    owner's, as handing it over: its main manager, or one above, logged in themselves."""
    await caller.require_main_manager_rights("Delete the group")
    async with db.transaction(caller) as conn:
        rows = await db.delete_rows(
            DeleteRequest(table=GROUPS_TABLE, filters={ID_COLUMN: caller.working_group}), conn=conn)
    return RowsResponse.of(rows)
 
# --- memberships and hierarchy --------------------------------------------------------

@router.post("/assign-groups", operation_id="assign_group", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Add a user to a group")
async def assign_group(body: AssignUserGroupRequest, caller: Caller) -> RowsResponse:
    """Add a user to the group of X-Group-Id and return the new membership. The role must be within
    what you hold there. A role that makes them a manager (manage_members) needs manage_managers:
    the group's main manager, whom they let, or the platform team. Yourself: with manage_members, a
    role within what you hold.
    For people who are not on the platform yet, a member join code (create_group_code)."""
    await caller.require_add_member(body.role_id, body.user_id)
    values = {**body.model_dump(by_alias=True), "group_id": caller.working_group}
    return await crud.create(MEMBERSHIP_TABLE, values, caller)

@router.post("/change-role", operation_id="change_member_role", response_model=RowsResponse,
             summary="Change a member's role")
async def change_member_role(body: ChangeMemberRoleRequest, caller: Caller) -> RowsResponse:
    """Give a direct member of the group of X-Group-Id another role there and return the membership.
    Their permissions follow the role (the database works them out); a personal grant they had there
    is removed, as on every role change. Needs manage_members there, and a role that gives no more
    than you hold there (its permissions and its reach into the groups below). A manager (who holds
    manage_members) is demoted, and someone made a manager, only with manage_managers: the group's
    main manager, whom they let, or the platform team. Your own role: with manage_members, within
    what you hold. The main manager's role does not change this way: hand the group over instead (update_group, a
    main-manager join code). Memberships through a subgroup keep their link's role: change that on the link."""
    # Who may (the database leaves it to the backend): access.require_change_role. The rest is the
    # database's (iam.group_members triggers): only the role changes, the main manager's role
    # neither goes nor is given, the role fits the group, grants reset, keys lowered, audit.
    await caller.require_change_role(body.user_id, body.role_id)
    filters = {"group_id": caller.working_group, "individual_id": body.user_id, "via_group_id": None}
    async with db.transaction(caller) as conn:
        rows = await db.update_rows(UpdateRequest(table=MEMBERSHIP_TABLE, values={"role_id": body.role_id},
                                                  filters=filters), conn=conn)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"User '{body.user_id}' is not a direct member of this group.")
    return RowsResponse.of(rows)

@router.post("/remove-from-group", operation_id="remove_user_from_group", response_model=RowsResponse,
             summary="Remove a user from a group")
async def remove_user_from_group(body: UserId, caller: Caller) -> RowsResponse:
    """Remove the user's direct membership of the group of X-Group-Id and return it. Memberships
    they have through a subgroup stay: remove them from that subgroup instead. If this was their
    last membership in the group, their personal permissions there are removed too. Needs
    manage_members, also to leave yourself (the main manager hands the group over first); a manager
    (who holds manage_members) only with manage_managers: the group's main manager, whom they let,
    or the platform team."""
    await caller.require_remove(body.user_id)               # yourself (leaving) too: manage_members
    filters = {**body.model_dump(by_alias=True), "group_id": caller.working_group, "via_group_id": None}
    async with db.transaction(caller) as conn:
        rows = await db.delete_rows(DeleteRequest(table=MEMBERSHIP_TABLE, filters=filters), conn=conn)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"User '{body.user_id}' is not a direct member of this group.")
    return RowsResponse.of(rows)

@router.post("/add-subgroup", operation_id="add_subgroup", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Put a group inside another group")
async def add_subgroup(body: AddSubgroupRequest, caller: Caller) -> RowsResponse:
    """Put child_id inside the group of X-Group-Id and return the link. Members of child_id
    (including members of its own subgroups) become members of the group with role_id. A group can
    sit inside several groups; one that was directly under the Platform group leaves it (it belongs
    to the platform through this one). Fails if it would create a cycle. A role_id that makes the
    members managers (manage_members) needs manage_managers too; all_tables never."""
    if settings.demo_enabled and body.child_id == demo.WORKSPACE:
        raise HTTPException(403, "Keep Studio independent of other groups.")
    await caller.require_link(body.child_id, body.role_id)
    values = {**body.model_dump(), "parent_id": caller.working_group}
    return await crud.create(SUBGROUPS_TABLE, values, caller)

@router.post("/remove-subgroup", operation_id="remove_subgroup", response_model=RowsResponse,
             summary="Take a group out of another group")
async def remove_subgroup(body: SubgroupLink, caller: Caller) -> RowsResponse:
    """Take child_id out of the group of X-Group-Id and return the removed link. The memberships it
    gave in the group and above disappear; a group left without parents goes back directly under
    the Platform group. Fails with 404 if child_id is not directly inside it."""
    if settings.demo_enabled and body.child_id == demo.WORKSPACE:
        raise HTTPException(403, "Keep Studio independent of other groups.")
    await caller.require_unlink(body.child_id)
    filters = {**body.model_dump(), "parent_id": caller.working_group}
    async with db.transaction(caller) as conn:
        rows = await db.delete_rows(DeleteRequest(table=SUBGROUPS_TABLE, filters=filters), conn=conn)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"Group '{body.child_id}' is not directly inside this group.")
    return RowsResponse.of(rows)
 
# --- permissions ----------------------------------------------------------------------

@router.post("/set-permissions", operation_id="set_user_permissions", response_model=RowsResponse,
             summary="Give a user permissions in a group")
async def set_user_permissions(body: SetGrantRequest, caller: Caller) -> RowsResponse:
    """Give the user exactly these permissions in the group of X-Group-Id, replacing what their roles give
    there: the grant is the final word, until their role in the group changes (then it is removed,
    and has to be given again if it still applies). Only possible for members of the group,
    and only permissions you hold there. Making someone a manager (manage_members), or taking it
    from a manager, needs manage_managers; giving manage_managers, the group's main manager. Someone
    who holds manage_managers is changed only by the group's main manager (or a team manager), and
    the main manager never gets personal permissions (their role gives them: hand the group over).
    Never your own.
    all_tables only in the Platform group. Returns the grant, with its permissions by name."""
    await caller.require_grant(body.mask(), body.user_id)
    key = {**body.model_dump(by_alias=True, exclude={"permissions"}), "group_id": caller.working_group}  # one per pair
    async with db.transaction(caller) as conn:
        row = await db.insert_row(
            InsertRequest(table=GRANTS_TABLE, values={**key, "permissions": body.mask()}),
            upsert_key=list(key), conn=conn)
    return RowsResponse.of([{**row, "permissions": access.names_of(row["permissions"])}])

# --- join codes -----------------------------------------------------------------------
# A way into a group without a manager adding you: the manager creates a code and passes it on
# (on paper, by mail, in a chat); whoever redeems it joins. Only its SHA-256 is stored, so the code
# itself is shown once, when it is created.

@router.post("/create-code", operation_id="create_group_code", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Create a join code for a group")
async def create_group_code(body: CreateGroupCodeRequest, caller: Caller) -> RowsResponse:
    """Create a join code for the group of X-Group-Id and return it once: code_id, code (like K7QM-4XPD) and
    expires_at. Keep the code: only its hash is stored, it cannot be shown again.
    main_manager: whoever redeems it becomes the main manager, and the previous one leaves the
    group; needs the main manager's rights (you are its main manager, or one above). member: whoever
    redeems it joins with role_id, up to max_uses people; needs manage_members (as listing and
    revoking codes) and a role within yours: a fixed role (Member, Editor, Manager …) with
    manage_managers, a manager's role only with manage_managers."""
    await caller.require_code_rights(body.purpose, body.role_id)
    async with db.transaction(caller) as conn:
        rows = await db.call_function("iam.create_group_code", p_group=caller.working_group, p_purpose=body.purpose,
                                      p_role=body.role_id, p_max_uses=body.max_uses,
                                      p_valid=timedelta(days=body.valid_days), conn=conn)
    return RowsResponse.of(rows)


@router.post("/redeem-code", operation_id="redeem_group_code", response_model=RowsResponse,
             summary="Join a group with a code")
async def redeem_group_code(body: RedeemGroupCodeRequest, caller: Person) -> RowsResponse:
    """Join the group of a code, or become its main manager, and return the group as
    list_my_groups shows it. The second route without X-Group-Id: whoever redeems may have no group
    yet. A wrong, used up, expired or revoked code is refused with 400, all with the same message,
    which also says how many tries are left. After REDEEM_MAX_FAILURES tries that failed within
    REDEEM_WINDOW_MINUTES (10 in 15 minutes): 429, with Retry-After in seconds. Needs the person
    logged in: an API key cannot redeem codes."""
    me = caller.require_person("Redeeming a join code")
    window = settings.REDEEM_WINDOW_MINUTES
    attempt = await db.get_pool().fetchrow(            # on its own: the try stays noted if the redeem fails
        "SELECT * FROM iam.code_attempt($1, $2, make_interval(mins => $3))", me, settings.REDEEM_MAX_FAILURES, window)
    if attempt["attempt_id"] is None:
        raise HTTPException(status.HTTP_429_TOO_MANY_REQUESTS,
                            f"Too many tries with codes that did not work. Try again in "
                            f"{-(-attempt['retry_after'] // 60)} minutes.",
                            headers={"Retry-After": str(attempt["retry_after"])})
    try:
        async with db.transaction(caller) as conn:
            rows = await db.call_function("iam.redeem_group_code", p_user=me, p_code=body.code,
                                          p_attempt=attempt["attempt_id"], conn=conn)
    except asyncpg.CheckViolationError as e:
        left = attempt["tries_left"]
        more = (f"You can try {left} more {'time' if left == 1 else 'times'} in the next {window} minutes."
                if left else f"That was the last try for now: wait {window} minutes.")
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{e.message}. {more}")
    return RowsResponse.of(rows)


@router.post("/list-codes", operation_id="list_group_codes", response_model=RowsResponse,
             summary="List a group's join codes")
async def list_group_codes(caller: Caller) -> RowsResponse:
    """Return the join codes of the group of X-Group-Id, newest first, without the codes themselves (only their hash is
    stored): purpose, role, uses of max_uses, expires_at, revoked_at and whether it can still be
    used. Needs manage_members in the group."""
    await caller.require("manage_members")
    return RowsResponse.of(await db.call_function("iam.codes_of", p_group=caller.working_group))


@router.post("/revoke-code", operation_id="revoke_group_code", response_model=RowsResponse,
             summary="Revoke a join code")
async def revoke_group_code(body: GroupCodeId, caller: Caller) -> RowsResponse:
    """Revoke a join code of the group of X-Group-Id so it can no longer be redeemed, and return it.
    Needs what creating it needs: the main manager's rights for a main-manager code, manage_members
    for a member code."""
    code = await db.call_function("iam.codes_of", p_code=body.code_id)
    if not code or UUID(code[0]["group_id"]) != caller.working_group:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"This group has no join code with id '{body.code_id}'.")
    await caller.require_code_rights(code[0]["purpose"])
    async with db.transaction(caller) as conn:
        rows = await db.call_function("iam.revoke_group_code", p_code=body.code_id, conn=conn)
    return RowsResponse.of(rows)


# --- API keys -------------------------------------------------------------------------
# Keys for scripts and agents (iam.api_keys). A person's key acts as its person; a group key (no
# person) acts as no one, only as itself. Each works only in its groups, each with its role and
# permissions there (iam.api_key_groups), never more than its person holds there (a group key: than
# whoever gave it the group). The database checks it, and lowers a person's key when their
# permissions go down. A person's key lives as long as its person is active; a group key's groups
# never change, and once it has none it is revoked. Managing the keys of a group needs manage_keys
# there. Only its SHA-256 is stored: the key is shown once.

# A person's key, as create_api_key returns it (never the hash). $5 NULL: expires_at NULL, never expires
NEW_KEY_SQL = ("INSERT INTO iam.api_keys (name, individual_id, key_hash, prefix, expires_at) "
               "VALUES ($1, $2, $3, $4, now() + $5) RETURNING id AS key_id, name, prefix, expires_at")


def _valid(days: int | None) -> timedelta | None:
    """How long a new key is valid: None (valid_days null) for a key that never expires."""
    return None if days is None else timedelta(days=days)

async def _key(key_id: int) -> list[dict]:
    """The key as iam.api_keys_of shows it (one row per group), 404 when there is no such key."""
    rows = await db.call_function("iam.api_keys_of", p_key=key_id)
    if not rows:
        raise HTTPException(status.HTTP_404_NOT_FOUND, f"No API key with id '{key_id}'.")
    return rows


@router.post("/create-key", operation_id="create_api_key", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Create an API key")
async def create_api_key(body: CreateApiKeyRequest, me: Person) -> RowsResponse:
    """Create an API key of yours, for a script or an agent, and return it once: key (tk_...), then
    key_id, name, prefix and expires_at (null: it never expires, with valid_days null). Keep the key:
    only its hash is stored, it cannot be shown again. It acts as you, but has no group yet: give it groups with assign_api_key. Use it as
    Authorization: Bearer tk_... with X-Group-Id one of its groups. Without X-Group-Id. Needs you logged in yourself: a key cannot create keys."""
    me.require_person("Creating an API key")
    key, key_hash, prefix = new_api_key()
    async with db.transaction(me) as conn:
        rows = await db.fetch_json(NEW_KEY_SQL, body.name, me.id, key_hash, prefix,
                                   _valid(body.valid_days), conn=conn)
    return RowsResponse.of([{"key": key}, *rows])


@router.post("/assign-key", operation_id="assign_api_key", response_model=RowsResponse,
             status_code=status.HTTP_201_CREATED, summary="Give an API key groups")
async def assign_api_key(body: AssignApiKeyRequest, caller: Caller) -> RowsResponse:
    """Give an API key role_id (or only permissions, when sent) in the group of X-Group-Id, and with
    below = true in every group below it too, and return the key with all its groups. With key_id:
    one of your keys; it then also acts as you there. Without key_id: a new group key, made now and
    returned once as key (tk_...) first: it belongs to the groups, acts as no one, its groups never
    change, it expires after valid_days (null: never), and it is revoked once it has no group left; it needs manage_keys in the group. Refused
    as a whole when a group already has the key, or when it would do more than you hold in one of
    the groups: the answer names the group. Needs you logged in yourself: a key cannot give keys groups."""
    caller.require_person("Giving an API key groups")
    if body.key_id is not None:
        if not caller.owns_key(await _key(body.key_id)):
            raise HTTPException(status.HTTP_404_NOT_FOUND, f"You have no API key with id '{body.key_id}'.")
        key = key_hash = prefix = None
    else:
        if body.name is None:
            raise HTTPException(status.HTTP_400_BAD_REQUEST, "A new group key needs a name (or send key_id).")
        await caller.require("manage_keys")
        key, key_hash, prefix = new_api_key()
    async with db.transaction(caller) as conn:
        rows = await db.call_function("iam.assign_api_key", p_group=caller.working_group, p_role=body.role_id,
                                      p_permissions=body.mask(), p_below=body.below, p_key=body.key_id,
                                      p_name=body.name, p_hash=key_hash, p_prefix=prefix,
                                      p_valid=_valid(body.valid_days), conn=conn)
    return RowsResponse.of([{"key": key}, *rows] if key else rows)


@router.post("/spread-key", operation_id="spread_api_key", response_model=RowsResponse,
             summary="Give an API key the groups below")
async def spread_api_key(body: SpreadApiKeyRequest, caller: Caller) -> RowsResponse:
    """Give a key, in every group below the group of X-Group-Id, the role and permissions it has
    there: the groups created or linked below since it got this group (below = true gives only the
    groups there at that moment). With replace = true, also the groups below where it has another role
    or permissions. Return the key with all its groups. One of your keys: it gets no more in a group
    than you hold there. A group key of this group: needs manage_keys here. Needs you logged in
    yourself: a key cannot give keys groups."""
    caller.require_person("Giving an API key the groups below")
    key = await _key(body.key_id)
    if not caller.owns_key(key):
        if key[0]["individual_id"] is not None:
            raise HTTPException(status.HTTP_404_NOT_FOUND, f"You have no API key with id '{body.key_id}'.")
        await caller.require("manage_keys")
    if not any(r["group_id"] is not None and UUID(str(r["group_id"])) == caller.working_group for r in key):
        raise HTTPException(status.HTTP_404_NOT_FOUND,
                            f"The key '{body.key_id}' does not work in this group: give it the group first (assign_api_key).")
    async with db.transaction(caller) as conn:
        await db.call_function("iam.spread_api_key", p_key=body.key_id, p_group=caller.working_group,
                               p_replace=body.replace, conn=conn)
    return RowsResponse.of(await _key(body.key_id))


@router.post("/my-keys", operation_id="list_my_api_keys", response_model=RowsResponse, summary="List my API keys")
async def list_my_api_keys(me: Person) -> RowsResponse:
    """Return your API keys, newest first, one row per key and group (a key without groups once),
    without the keys themselves: key_id, name, prefix (the key's first characters), group_name,
    role, permissions, expires_at, revoked_at, last_used_at and usable. Without X-Group-Id. Called
    with a key: that key only."""
    if me.key_id is not None:
        return RowsResponse.of(await db.call_function("iam.api_keys_of", p_key=me.key_id))
    return RowsResponse.of(await db.call_function("iam.api_keys_of", p_user=me.id))


@router.post("/group-keys", operation_id="list_group_api_keys", response_model=RowsResponse,
             summary="List the API keys of a group")
async def list_group_api_keys(caller: Caller) -> RowsResponse:
    """Return the API keys that work in the group of X-Group-Id, newest first, with whose they are (person; none:
    a group key: key_id and the group say which), their role and permissions there; never the keys.
    Needs manage_keys in the group: its managers can take a key out of the group
    (remove_api_key_from_group)."""
    await caller.require("manage_keys")
    return RowsResponse.of(await db.call_function("iam.api_keys_of", p_group=caller.working_group))


@router.post("/remove-key-from-group", operation_id="remove_api_key_from_group", response_model=RowsResponse,
             summary="Take an API key out of a group")
async def remove_api_key_from_group(body: ApiKeyId, caller: Caller) -> RowsResponse:
    """Take an API key out of the group of X-Group-Id and return the groups it keeps. A group key
    left without groups is revoked; a key of yours stays, and can get groups again. Needs
    manage_keys in the group, or the key to be yours."""
    if not caller.owns_key(await _key(body.key_id)):
        await caller.require("manage_keys")
    async with db.transaction(caller) as conn:
        rows = await db.call_function("iam.remove_key_from_group", p_key=body.key_id, p_group=caller.working_group,
                                      conn=conn)
    return RowsResponse.of(rows)


@router.post("/revoke-key", operation_id="revoke_api_key", response_model=RowsResponse, summary="Revoke an API key")
async def revoke_api_key(body: ApiKeyId, me: Person) -> RowsResponse:
    """Revoke an API key at once, in every group, and return it. Without X-Group-Id. One of your
    keys, or a group key with manage_keys in each of its groups (a manager of only some of them
    takes it out of theirs: remove_api_key_from_group). A key can revoke only itself. A person's
    keys are revoked when the person is suspended."""
    await me.require_revoke(await _key(body.key_id))
    async with db.transaction(me) as conn:
        rows = await db.call_function("iam.revoke_api_key", p_key=body.key_id, conn=conn)
    return RowsResponse.of(rows)
