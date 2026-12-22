"""Who may do what. Every route asks here before it reads or changes data.

auth.py has checked the token (TokenAuth): a JWT's payload, or for an API key
{"sub": <its SHA-256>, "auth_method": "api_key"}. Here, in one database call (iam.caller): who calls
(the individual, and the key when it is one; a group key has no individual) and what they may do in
the group of the call (the X-Group-Id header). Each other group a check asks about costs one more
call (iam.mask_in), kept for the rest of the request. Only that group decides: what the caller may
do there, whatever group the call is for.

    async def list_group_members(caller: Caller) -> RowsResponse:
        await caller.require("view_members")                 # in X-Group-Id
        return RowsResponse.of(await db.call_function("iam.members_of", p_group=caller.working_group))

The group of a route is X-Group-Id (caller.working_group) and the person is the caller (caller.id):
request bodies carry neither. Every check is a method of Access, so routes ask caller.something().

Use Caller for a selected group and Person for operations without a working group.
mask, has, require and require_team enforce permissions. person, require_person and the
ownership helpers cover personal or group-owned rows. require_feature combines IAM with
a separate Sales mask. require_billing_manager limits receipts, offers and complimentary
terms to signed-in Platform managers. require_catalog_item resolves and
locks the item before checking its owning group. IAM helpers handle memberships, managers,
grants, join codes and keys. TABLE_RULES scopes generic reads, TEAM_READS_ALL grants
explicit team read overrides, and PROTECTED_TABLES limits development-only generic writes.
ACCESS_MODE=report logs permission denials and lets the request continue.
"""
import logging
import re
from dataclasses import dataclass, field
from datetime import timedelta
from typing import Annotated, Any
from uuid import UUID

import asyncpg
from fastapi import Depends, Header, HTTPException, Request, status

import db
import demo
from config import settings
from routers.auth import Token, TokenAuth, new_api_key

_log = logging.getLogger("uvicorn.error")

GROUP_HEADER = "X-Group-Id"
GroupHeader = Annotated[str | None, Header(
    alias=GROUP_HEADER,
    description="The group you work in, picked in the dashboard (list_my_groups lists yours).")]

_masks: dict[str, int] = {}          # permission name -> bit, from iam.permissions
_app_group: UUID | None = None
_feature_masks: dict[str, int] = {}  # Separate registry from IAM, also loaded at startup.

# The system key: the platform's own key, a group key of the app group with the team role and
# manage_members too (what the platform team does there, and people: create_user,
# members and their codes; never personal data). For the team's own calls and scripts: the
# cron jobs use the database directly, and agents bring their own keys. 24 hours, as it is shown in
# the log, and logs are kept and copied: whatever runs longer gets its own key with only what it
# needs (assign_api_key).
SYSTEM_KEY_NAME = "System key"
SYSTEM_KEY_VALID = timedelta(hours=24)

# Managers: whoever holds manage_members in a group; who appoints them holds manage_managers. The levels
# of the one rule for memberships (Access._require_change): 0 neither, 1 a manager, 2 appoints managers.
def _level(bits: int) -> int:
    return 2 if bits & mask_of("manage_managers") else 1 if bits & mask_of("manage_members") else 0

# The platform team's own permission: held only in the app group (require_within)
TEAM_ONLY = "all_tables"
# System roles nobody edits: who holds manage_managers gives them without holding their permissions
FIXED_ROLES = ("guest", "member", "editor", "manager")


async def create_system_key() -> None:
    """With CREATE_SYSTEM_KEY on (config.py), at start (load): a new system key, made like any group
    key (assign_api_key) and shown once, in the log. The system keys before it stop working. Made
    as System: no one is logged in at start."""
    if not settings.CREATE_SYSTEM_KEY:
        return
    key, key_hash, prefix = new_api_key()
    async with db.transaction() as conn:
        # Several workers start together (WEB_CONCURRENCY): one at a time, and only the first makes it
        await conn.execute("SELECT pg_advisory_xact_lock(hashtext('iam.system key'))")
        if await conn.fetchval("SELECT EXISTS (SELECT FROM iam.api_keys k JOIN iam.api_key_groups g"
                               " ON g.api_key_id = k.id AND g.group_id = $1 WHERE k.name = $2"
                               " AND k.individual_id IS NULL AND k.revoked_at IS NULL"
                               " AND k.created_at > now() - interval '1 minute')", _app_group, SYSTEM_KEY_NAME):
            _log.info("CREATE_SYSTEM_KEY is on: a system key was made less than a minute ago (by another worker, or "
                      "the start before), so no new one: it is in that one's line of the log.")
            return
        # The system key before it stops (as iam.revoke_api_key does): a group key (no person) of the
        # app group with this name. None, or already revoked: nothing to do.
        await conn.execute("UPDATE iam.api_keys k SET revoked_at = now() FROM iam.api_key_groups g"
                           " WHERE g.api_key_id = k.id AND g.group_id = $1"
                           " AND k.name = $2 AND k.individual_id IS NULL AND k.revoked_at IS NULL",
                           _app_group, SYSTEM_KEY_NAME)
        team = await conn.fetchval("SELECT iam.system_role('main_manager')")
        #permissions = mask_of('manage_members','manage_group')
        # Every permission, as before: the main_manager role no longer gives all_tables (the team's)
        permissions = mask_of(*_masks)
        rows = await db.call_function("iam.assign_api_key", p_below=True, p_group=_app_group, p_role=team,
                                      p_permissions=permissions, p_name=SYSTEM_KEY_NAME, p_hash=key_hash,
                                      p_prefix=prefix, p_valid=SYSTEM_KEY_VALID, conn=conn)
    _log.warning("CREATE_SYSTEM_KEY is on: the new system key, for the Platform group (X-Group-Id: %s), valid until %s:"
                 "\n\n    %s\n\nIt is shown only here; the system key before it no longer works. Turn CREATE_SYSTEM_KEY "
                 "off again once you have it.", _app_group, rows[0]["expires_at"], key)

async def load() -> None:
    """At start (main.py): the permission names and bits, and the app group."""
    global _app_group
    rows = await db.get_pool().fetch("SELECT key, mask FROM iam.permissions")
    _masks.clear()
    _masks.update({r["key"]: r["mask"] for r in rows})
    _app_group = await db.get_pool().fetchval("SELECT iam.system_group_id()")
    features = await db.get_pool().fetch("SELECT key, mask FROM sales.features")
    _feature_masks.clear()
    _feature_masks.update({r["key"]: r["mask"] for r in features})
    await create_system_key()


def feature_names(bits: int) -> list[str]:
    return [name for name, mask in _feature_masks.items() if mask & bits]


def mask_of(*names: str) -> int:
    """The bits of these permission names; an unknown name fails loudly (a typo in a route)."""
    unknown = [n for n in names if n not in _masks]
    if unknown:
        raise RuntimeError(f"Unknown permission {', '.join(unknown)}: see iam.permissions")
    bits = 0
    for name in names:
        bits |= _masks[name]
    return bits


def _uuid(value: Any) -> UUID | None:
    """A uuid as asyncpg gives it, or as text (rows as JSON): the same for comparing."""
    return value if value is None or isinstance(value, UUID) else UUID(str(value))


def names_of(bits: int) -> list[str]:
    """The permission names of these bits, in bit order: how answers show permissions."""
    return [name for name, bit in sorted(_masks.items(), key=lambda kv: kv[1]) if bits & bit]


def refuse(message: str, code: int = status.HTTP_403_FORBIDDEN) -> None:
    """403 (or the code given); with ACCESS_MODE=report only a warning in the log."""
    if settings.ACCESS_MODE == "report":
        _log.warning("ACCESS (report only, let through): %s", message)
        return
    raise HTTPException(code, message)


# --- The caller -------------------------------------------------------------------------------

@dataclass
class Access:
    """The caller of one request."""
    id: UUID | None                      # the individual; None: a group key (it acts as no one)
    key_id: int | None = None            # an API key: what it may do comes from iam.api_key_groups
    working_group: UUID | None = None    # X-Group-Id, checked
    working_mask: int = 0                # what the caller may do in working_group
    demo_revision: str | None = None
    _seen: dict[UUID, int] = field(default_factory=dict)   # other groups asked about: their bits
    _members: dict[UUID, int] = field(default_factory=dict)   # members asked about: their bits in working_group
    _reach: int | None = None            # reach_below, once asked

    _features: dict[UUID, int] = field(default_factory=dict)

    async def features(self, group: UUID) -> int:
        """One indexed lookup per group on this request, including the authenticated key."""
        if group not in self._features:
            self._features[group] = await db.get_pool().fetchval(
                "SELECT sales.features_for($1, $2, $3)", self.id, group, self.key_id)
        return self._features[group]

    async def require_feature(self, name: str, *permissions: str) -> None:
        await self.require(*permissions)
        if not (await self.features(self.working_group) & _feature_masks[name]):
            refuse(f"Your subscription does not include {name}.")

    async def is_platform_manager(self) -> bool:
        return (self.key_id is None and self.id is not None and self.working_group == self.app_group
                and await self.has(TEAM_ONLY, "manage_managers"))

    async def require_billing_manager(self) -> None:
        if not await self.is_platform_manager():
            refuse("Sign in as a Platform team manager and select Platform.")

    async def subscription_owner(self, scope: str) -> UUID:
        person = self.require_person("Managing a subscription")
        if scope == "personal":
            return person
        await self.require("manage_group")
        return self.working_group

    @property
    def app_group(self) -> UUID:
        return _app_group

    async def mask(self, group: UUID) -> int:
        """What the caller may do in a group (a key: its row there, 0 outside its groups). The
        working group's is known already; another costs one database call, kept for the request."""
        if group == self.working_group:
            return self.working_mask
        if group not in self._seen:
            self._seen[group] = await db.get_pool().fetchval(
                "SELECT iam.mask_in($1, $2, $3)", self.id, group, self.key_id) or 0
        return self._seen[group]

    async def has(self, *names: str, group: UUID | None = None) -> bool:
        """Whether the caller holds all these permissions in this group (defaults to working_group)."""
        need = mask_of(*names)
        return (await self.mask(group if group is not None else self.working_group) & need) == need

    async def require(self, *names: str, group: UUID | None = None) -> None:
        """has(), refused when not: 403 with the permissions missing."""
        if not await self.has(*names, group=group):
            refuse(f"You need {', '.join(names)} in this group for this.")

    def is_me(self, person: UUID | None) -> bool:
        """Whether this is the caller's own person (never for a group key)."""
        return self.id is not None and person == self.id

    async def require_team(self, *names: str) -> None:
        """The platform team's work: working in the app group (X-Group-Id), with these permissions there."""
        if self.working_group != self.app_group:
            refuse("Only the platform team can do this (in the Platform group).")
        else:
            await self.require(*names)

    # --- Whose data: from the caller and X-Group-Id, never from the body ------------------------

    def person(self, what: str) -> UUID:
        """The caller's own person, for their own data. A group key has none: 400."""
        if self.id is None:
            raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{what} needs a person: a group key has none.")
        return self.id

    async def require_entity(self, *names: str, entity: str) -> tuple[UUID | None, UUID | None]:
        """Authorize an ownership kind and return the owner as
        (group_id, individual_id).
          group            the group of X-Group-Id: these permissions there
          everyone         the platform group's: everybody reads it, the platform team changes it
          person           you: your own data, nobody else's
          person_in_group  you within the group of X-Group-Id
        A person's API key needs these permissions in X-Group-Id (its row there) for your own data too."""
        if entity == "group":
            await self.require(*names)
            return self.working_group, None
        if entity == "everyone":
            if set(names) - {"read"}:
                await self.require_team(*names)
            return self.app_group, None
        person = self.person(f"Content for {entity}")
        if self.key_id is not None:
            await self.require(*names)
        return (self.working_group if entity == "person_in_group" else None), person

    async def require_code_rights(self, purpose: str, role_id: UUID | None = None) -> None:
        """Join codes of X-Group-Id. A main-manager code hands the group over: the main manager's
        rights. Member codes are member management: manage_members always (as listing them), and
        for its role the one rule (require_add_member: a manager's role, manage_managers too)."""
        if purpose == "main_manager":
            await self.require_main_manager_rights()
            return
        await self.require("manage_members")
        if role_id is not None:
            await self.require_add_member(role_id)

    async def require_catalog_record(self, element: UUID, permission: str) -> UUID | None:
        """One lookup for every element operation. The working group must own a scoped row."""
        row = await db.get_pool().fetchrow("SELECT group_id, key FROM catalog.elements WHERE id=$1", element)
        if settings.demo_enabled and element == demo.MANIFEST and permission != "read":
            raise HTTPException(403, "Studio manages its own manifest.")
        if not row or row["key"].startswith(("subscription_", "offer_")):
            raise HTTPException(404, "Catalog record not found.")
        group = row["group_id"]
        if group is None:
            await self.require_team(permission)
        else:
            if group != self.working_group or not await self.has("read"):
                raise HTTPException(404, "Catalog record not found.")
            await self.require(permission)
        return group

    async def require_seller(self, permission: str, *, human=False) -> UUID:
        if human:
            self.require_person("Commercial administration")
        await self.require("read", permission)
        return self.working_group

    async def require_generic(self, table: str, *names: str) -> None:
        """Development tools only. Use dedicated operations for protected records."""
        table = db.resolve_table(table)
        if table in PROTECTED_TABLES or (settings.demo_enabled and table in {"iam.groups", "iam.group_subgroups"}):
            refuse("Use this table's feature routes to change its rows.")
        else:
            await self.require_team("all_tables", *names)

    # --- select_rows: the rows of a table this caller sees (TABLE_RULES, below) ---------------

    async def readable_tables(self) -> list[str]:
        """The tables select_rows reads for this caller (list_tables): every table for the platform
        team (all_tables in the app group), else the tables with a rule. So nobody learns the names
        of tables they cannot read."""
        if await self.has("all_tables", group=self.app_group):
            return sorted(db.schema)
        return sorted(TABLE_RULES)

    async def scope_for(self, table: str) -> tuple[str, list[Any]] | None:
        """The condition that keeps this caller's rows of the table, for db.select_rows, or None for
        every row. A table without a rule: 403 without all_tables in the app group."""
        table = db.resolve_table(table)                     # 400 for a table that is not the app's
        if table not in TABLE_RULES:
            if not await self.has("all_tables", group=self.app_group):
                refuse("Only the platform team reads this table.")
            return None
        rule = TABLE_RULES[table]
        if rule is None:
            return None
        if table in TEAM_READS_ALL and await self.has("all_tables", group=self.app_group):
            return None                                     # the team: every row, as without a rule
        values: list[Any] = [self.id, self.working_group, self.app_group, self.key_id]
        # Only the values the condition uses (PostgreSQL refuses a parameter it never sees), renumbered
        used = sorted({int(n) for n in re.findall(r"\{(\d)\}", rule)})
        sql = re.sub(r"\{(\d)\}", lambda m: "{" + str(used.index(int(m[1]))) + "}", rule)
        return sql, [values[i] for i in used]

    def require_person(self, what: str) -> UUID:
        """For what a person does only when logged in themselves: an API key (a person's or a group's)
        cannot (403). Returns the person."""
        if self.key_id is not None:
            refuse(f"{what} needs you logged in yourself: an API key cannot do it.")
        return self.id

    async def person_and_groups(self, what: str, permission: str) -> tuple[UUID, list[str]]:
        """require_person, then the person's groups where they hold this permission (iam.groups_of):
        write, the groups they answer for; read, the groups whose answers they see. One method, so the
        groups are never looked up for an API key: they are the person's, more than a key may hold."""
        person = self.require_person(what)
        return person, [g["group_id"] for g in await db.call_function("iam.groups_of", p_user=person)
                        if permission in (g["permissions"] or [])]

    # --- API keys: a key as iam.api_keys_of returns it, one row per group ------------------------

    def owns_key(self, key: list[dict]) -> bool:
        """Whether the key is a person's key of the caller (never a group key)."""
        return key[0]["individual_id"] is not None and UUID(key[0]["individual_id"]) == self.id

    async def require_revoke(self, key: list[dict]) -> None:
        """Revoking a key. Called with a key: only that key itself (403). A person's key: only its
        person (anyone else is told it does not exist, 404). A group key: manage_keys in each of its
        groups (a manager of only some takes it out of theirs: remove_api_key_from_group)."""
        key_id = key[0]["key_id"]
        if self.key_id is not None:
            if self.key_id != key_id:
                refuse("An API key can revoke only itself.")
        elif key[0]["individual_id"] is not None:
            if not self.owns_key(key):
                raise HTTPException(status.HTTP_404_NOT_FOUND, f"You have no API key with id '{key_id}'.")
        else:
            for row in key:
                if row["group_id"] is not None:
                    await self.require("manage_keys", group=UUID(row["group_id"]))

    async def require_catalog_item(self, item_id: UUID, permission: str, *, conn: asyncpg.Connection) -> UUID:
        """Return the item's group after checking the working group and requested permission.

        Use the same transaction for the lookup and operation. A read holds a share lock,
        and a write locks the row for update so concurrent changes cannot move its scope.
        """
        group = await conn.fetchval(
            "SELECT group_id FROM catalog.items WHERE id = $1 FOR SHARE"
            if permission == "read"
            else "SELECT group_id FROM catalog.items WHERE id = $1 FOR UPDATE",
            item_id,
        )
        if group is None:
            raise HTTPException(status.HTTP_404_NOT_FOUND, "Catalog item not found.")
        if group != self.working_group:
            refuse("Select the item's owning group.")
        await self.require(permission, group=group)
        return group

    async def require_owner(self, *names: str, group_id: UUID | None, individual_id: UUID | None) -> None:
        """Authorize a stored row by its group_id and individual_id, as
        require_entity does for X-Group-Id:
          a person's (alone or within a group)  only that person's: nobody else sees or changes it
                                                through the routes (the platform team reads every
                                                row with select_rows, and with require_owners)
          a group's                             these permissions in that group
          everyone's (the app group)            everybody reads it, the platform team changes it
        A person's API key needs these permissions in the group for that person's data within it."""
        if individual_id is not None:
            if individual_id != self.id:
                refuse("This is someone else's own data: only they see and change it.")   # (and the team: require_owners)
            if self.key_id is not None and group_id is not None:
                await self.require(*names, group=group_id)
            return
        if group_id == self.app_group:
            if set(names) - {"read"}:
                await self.require_team(*names)
            return
        await self.require(*names, group=group_id)

    async def require_owners(self, owners: Any, *names: str) -> None:
        """Authorize multiple stored rows by their (group_id, individual_id)
        pairs, as require_owner. A person's own rows are theirs, and the platform team's too: the team
        (all_tables and these permissions in the app group) sees and manages every person's record, never
        shown with the person's name. Each group asked about once (masks are kept for the request)."""
        for group_id, individual_id in {(_uuid(g), _uuid(i)) for g, i in owners}:
            if individual_id is not None and individual_id != self.id \
                    and await self.has(TEAM_ONLY, *names, group=self.app_group):
                continue
            await self.require_owner(*names, group_id=group_id, individual_id=individual_id)

    # Membership, hierarchy and grant changes share _require_change. It checks the higher
    # level of the member's current and proposed permissions. Manager changes need
    # manage_managers. Protected manager changes need a main manager or team manager.
    # require_within limits what a caller can grant here and below. Fixed roles, self-changes
    # and main-manager handovers have specific rules. PostgreSQL preserves those invariants
    # on writes. Request-local caches avoid repeating permission queries.

    async def require_within(self, bits: int, what: str, below: int = 0) -> None:
        """Nobody gives more than they hold: bits here (X-Group-Id), below in the groups below it (the
        caller's reach: their direct roles here or above). all_tables only in the app group, where the
        platform team works."""
        if (bits | below) & mask_of(TEAM_ONLY) and self.working_group != self.app_group:
            refuse(f"{what}: all_tables is the platform team's, given in the Platform group only.")
            return
        more = bits & ~await self.mask(self.working_group)
        if more:
            refuse(f"{what} gives {', '.join(names_of(more))}, which you do not hold in this group.")
            return
        more = below & ~await self.reach_below() if below else 0
        if more:
            refuse(f"{what} gives {', '.join(names_of(more))} in the groups below, which you do not hold there.")

    async def reach_below(self) -> int:
        """What the caller holds in every group below X-Group-Id: the subgroup permissions of their direct
        roles here and above. A key has no reach below. One database call, kept for the request."""
        if self._reach is None:
            self._reach = 0 if self.key_id is not None or self.id is None else await db.get_pool().fetchval(
                "SELECT COALESCE(bit_or(r.subgroup_permissions), 0) FROM iam.group_closure c"
                " JOIN iam.group_members m ON m.group_id = c.ancestor_id AND m.individual_id = $1"
                " AND m.via_group_id IS NULL JOIN iam.roles r ON r.id = m.role_id WHERE c.descendant_id = $2",
                self.id, self.working_group)
        return self._reach

    async def member_mask(self, person: UUID) -> int:
        """What a member may do in X-Group-Id (roles, grant, roles above). One database call, kept for
        the request."""
        if person not in self._members:
            self._members[person] = await db.get_pool().fetchval(
                "SELECT iam.effective_mask($1, $2)", person, self.working_group) or 0
        return self._members[person]

    async def _role(self, role_id: UUID) -> tuple[int, int, bool]:
        """A role's permissions here, its reach below, and whether it is a fixed system role (FIXED_ROLES:
        nobody edits them). 404: no such role."""
        row = await db.get_pool().fetchrow(
            "SELECT permissions, subgroup_permissions, group_id IS NULL AND key = ANY($2) AS fixed"
            " FROM iam.roles WHERE id = $1", role_id, list(FIXED_ROLES))
        if row is None:
            raise HTTPException(status.HTTP_404_NOT_FOUND, f"No role with id '{role_id}'.")
        return row["permissions"], row["subgroup_permissions"], row["fixed"]

    async def _require_main_manager(self, what: str, team_managers: bool = False) -> bool:
        """The group's main manager, or one above (iam.is_main_manager_or_above), logged in themselves
        (a key has no reach below its groups). team_managers: a team manager too (all_tables and
        manage_managers in the app group: no other role holds both), in every group, the app group
        too. False when refused."""
        if self.key_id is not None:
            refuse(f"{what} needs you logged in yourself: an API key cannot do it.")
            return False
        if team_managers and await self.has(TEAM_ONLY, "manage_managers", group=self.app_group):
            return True                                     # no query in the app group: working_mask
        if not await db.get_pool().fetchval("SELECT iam.is_main_manager_or_above($1, $2)",
                                            self.id, self.working_group):
            refuse(f"Only the group's main manager, or a main manager of a group above, can {what.lower()}.")
            return False
        return True

    async def _require_change(self, base: str, person: UUID | None, bits: int | None = None,
                              below: int = 0, fixed: bool = False, what: str = "This role") -> None:
        """The one rule (see above) for a change in X-Group-Id: base, the route's own permission; person,
        whom it touches (None: whoever redeems a join code, or a link's members); bits and below, what
        it gives here and below (None: a removal)."""
        if self.is_me(person):
            if base != "manage_members":
                refuse("You do not change your own permissions: someone with the rights in this group does.")
            elif await self.has("manage_members"):
                if bits is not None:
                    await self.require_within(bits, what, below)
            else:
                refuse("Changing your own membership (joining, your role, leaving) needs manage_members in this group.")
            return
        gives = bits | below if bits is not None else 0
        held = await self.member_mask(person) if person is not None else 0
        level = max(_level(gives), _level(held))
        # The route's own permission; for members (manage_members) the levels above stand in for it
        if (level == 0 or base != "manage_members") and not await self.has(base):
            refuse(f"You need {base} in this group for this.")
            return
        if level == 2:
            if not await self._require_main_manager("Change who appoints managers (manage_managers)", team_managers=True):
                return
        elif level == 1 and not await self.has("manage_managers"):
            refuse("Only the group's main manager, or someone they let (manage_managers), appoints, "
                   "demotes or removes managers.")
            return
        if bits is not None and not (fixed and await self.has("manage_managers")):
            await self.require_within(bits, what, below)

    async def require_add_member(self, role_id: UUID, person: UUID | None = None) -> None:
        """Adding someone (person; None: whoever redeems a member join code) to X-Group-Id with this role."""
        here, below, fixed = await self._role(role_id)
        await self._require_change("manage_members", person, here, below, fixed)

    async def require_change_role(self, person: UUID, role_id: UUID) -> None:
        """Giving a direct member of X-Group-Id another role there (a new role also wipes their grant)."""
        here, below, fixed = await self._role(role_id)
        await self._require_change("manage_members", person, here, below, fixed)

    async def require_remove(self, person: UUID) -> None:
        """Removing a member from X-Group-Id; yourself: leaving (the main manager hands the group over
        first: the database)."""
        await self._require_change("manage_members", person)

    async def require_grant(self, bits: int, person: UUID) -> None:
        """Giving a member of X-Group-Id exactly these permissions there (a grant replaces their roles'
        there). Never yourself; never the main manager (the database)."""
        await self._require_change("manage_grants", person, bits, what="These permissions")

    async def require_link(self, child: UUID, role_id: UUID) -> None:
        """Putting child inside X-Group-Id with this role, which its members get here: manage_subgroups
        here, manage_group in the child (it is yours to move: nobody pulls someone else's group into
        theirs), and the one rule for the role. all_tables never: a link would make its members the team."""
        if not await self.has("manage_group", group=child):
            refuse("You need manage_group in the group you put inside: it must be yours to move.")
            return
        here, below, _ = await self._role(role_id)
        if (here | below) & mask_of(TEAM_ONLY):
            refuse("A link role never gives all_tables: it is the platform team's own.")
            return
        await self._require_change("manage_subgroups", None, here, below)

    async def require_unlink(self, child: UUID) -> None:
        """Taking child out of X-Group-Id: either side may end the link, manage_subgroups here or
        manage_group in the child."""
        if not (await self.has("manage_subgroups") or await self.has("manage_group", group=child)):
            refuse("You need manage_subgroups in this group, or manage_group in the group inside, for this.")

    async def require_main_manager_rights(self, what: str = "Hand it over") -> None:
        """The owner's acts on X-Group-Id, which cannot be undone: handing it over (main_manager_id, a
        main-manager join code) and deleting it. Its main manager or one above
        (iam.is_main_manager_or_above), or a team manager; list_my_groups' may_hand_over flags only
        the main managers (the web adds the team managers). Holding the main manager's permissions
        here now. A key has no reach below its groups, so it cannot. Never the app group."""
        if self.working_group == self.app_group:
            refuse(f"You cannot {what.lower()}: this is the Platform group, whose main manager is always System.")
            return
        if await self._require_main_manager(what, team_managers=True):
            await self.require_within(
                await db.get_pool().fetchval("SELECT iam.main_manager_permissions()"), what)


# Auth0 subject -> (iat of the last token asked about at Auth0, the refusal then or None), in this
# worker: Auth0 is asked at most once per token, and a login refused stays refused until a new token
_asked: dict[str, tuple[Any, str | None]] = {}


async def _sync_login(token: Token) -> bool:
    """An Auth0 login the database does not know yet, or whose person's email is not confirmed yet:
    iam.provision_login with what Auth0 says about it (userinfo), never with what the request says:
    with a typed email, anyone could join someone else's account. True when it ran (the database may
    have changed); False when this token was asked about already. 403 when the login is refused."""
    sub, issued = token["sub"], token.get("iat")
    asked = _asked.get(sub)
    if asked is not None and asked[0] == issued:
        if asked[1]:
            raise HTTPException(status.HTTP_403_FORBIDDEN, asked[1])
        return False
    info = await token.userinfo()
    if info.get("sub") != sub:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "This login is not valid: log in again.")
    try:
        async with db.transaction() as conn:
            await db.call_function("iam.provision_login", conn=conn, p_subject=sub,
                                   p_email=info.get("email"), p_email_verified=info.get("email_verified") is True,
                                   p_given_name=info.get("given_name"), p_family_name=info.get("family_name"),
                                   p_name=info.get("name"))
    except asyncpg.exceptions.CheckViolationError as e:
        _asked[sub] = (issued, e.message)
        raise HTTPException(status.HTTP_403_FORBIDDEN, e.message)
    _asked[sub] = (issued, None)
    return True


async def _who(token: Token, group: UUID | None) -> Access:
    """iam.caller: the individual and the key behind the token, and their permissions in the group.
    401 when there is no such login or key (or its person is not active). working_group None: no
    group given; working_mask None: they cannot work there."""
    key = token.get("auth_method") == "api_key"
    caller_sql = """SELECT * FROM iam.caller($1, $2, $3)
                    WHERE NOT EXISTS (SELECT FROM iam.auth_identities a
                                      WHERE a.subject = $1 AND a.valid_from IS NOT NULL
                                        AND (a.valid_from > to_timestamp($4) OR $4 IS NULL))"""
    caller_args = (None if key else token.get("sub"), token["sub"] if key else None, group, token.get("iat"))
    row = await db.get_pool().fetchrow(caller_sql, *caller_args)
    if row is None:
        raise HTTPException(401, "Please sign in again.")
    if not key and (row["individual_id"] is None or row["email_verified"] is False) and await _sync_login(token):
        row = await db.get_pool().fetchrow(caller_sql, *caller_args)
    if row is None or (row["individual_id"] is None and row["key_id"] is None):
        raise HTTPException(status.HTTP_401_UNAUTHORIZED,
                            "This API key is not valid: wrong, revoked or expired." if key
                            else "No active account is linked to this login.")
    me = Access(id=row["individual_id"], key_id=row["key_id"], working_group=row["working_group"])
    me.working_mask = row["working_mask"]
    return me


async def person_of(token: TokenAuth) -> Access:
    """The caller without a group: for the routes that need none (list_my_groups, list_my_api_keys,
    create_api_key, revoke_api_key, redeem_group_code)."""
    me = await _who(token, None)
    me.working_mask = 0
    return me


async def caller_of(request: Request, token: TokenAuth, x_group_id: GroupHeader = None) -> Access:
    """Who calls, and what they may do in X-Group-Id. 400 without it (a key too); 403 when it is
    not one of the caller's groups."""
    try:
        group = UUID(x_group_id) if x_group_id else None
    except ValueError:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"{GROUP_HEADER} must be a group id (uuid), not '{x_group_id}'.")
    me = await _who(token, group)
    if me.working_group is None:
        refuse(f"Select a group first: send its id as the {GROUP_HEADER} header (list_my_groups lists yours).",
               status.HTTP_400_BAD_REQUEST)
    elif me.working_mask is None:
        whose = "this key's" if me.key_id else "your"
        refuse(f"{GROUP_HEADER}: this group is not one of {whose} groups.")
    me.working_mask = me.working_mask or 0      # report mode: let through with nothing
    if settings.demo_enabled and me.working_group == demo.WORKSPACE:
        demo.authorize(me, request)
    return me


# In routes: caller: Caller (with X-Group-Id), or me: Person (without)
Caller = Annotated[Access, Depends(caller_of)]
Person = Annotated[Access, Depends(person_of)]


# --- The generic tools -----------------------------------------------------------------------
# Development-only generic writes. List tables that need their own operation.
# Read scopes are independent and live in TABLE_RULES below.
PROTECTED_TABLES = {
    "iam.individuals", "iam.auth_identities", "iam.api_keys", "iam.api_key_groups",
    "iam.group_codes", "iam.group_members", "iam.permission_grants",
    "catalog.items", "catalog.elements", "catalog.element_translations", "catalog.element_links",
    "sales.products", "sales.prices", "sales.payment_terms", "sales.payment_term_translations",
    "iam.audit_events",
    "sales.features",
    "sales.subscription_plans",
    "sales.subscription_offers",
    "sales.subscriptions",
    "sales.orders",
    "sales.order_lines",
    "sales.invoices",
    "sales.invoice_lines",
    "sales.payments",
    "sales.document_versions",
}

# select_rows: the rows of each table a caller sees
# table -> a scoped SQL condition or None for unrestricted rows. An unlisted table
# is the team's: all_tables in the app group. In a condition: {0} the caller's id, {1} the working
# group, {2} the app group, {3} the key's id (NULL for a person).
# Tables with a rule that the team (all_tables in the app group) still reads whole
TEAM_READS_ALL = {"iam.individuals", "iam.roles", "iam.group_members", "iam.permission_grants"}


# The rows of the working group, for a caller with this permission there (a subquery: the mask is worked out once)
_IN_WORKING_GROUP = ("group_id = {1}::uuid AND (SELECT iam.mask_in({0}::uuid, {1}::uuid, {3}::text::bigint)"
                     " & iam.permission_mask('%s')) <> 0")

# Reuse the same mask on the owner column or on a joined parent row.
_READ = _IN_WORKING_GROUP % "read"
_ELEMENTS = "SELECT id FROM catalog.elements WHERE " + _READ + " AND NOT starts_with(key,'subscription_')"
_ORDERS = "SELECT id FROM sales.orders WHERE " + _READ + " AND buyer_id IN (" + _ELEMENTS + ")"
_BILLS = "SELECT id FROM sales.invoices WHERE order_id IN (" + _ORDERS + ")"

TABLE_RULES: dict[str, str | None] = {
    "catalog.elements": "id IN (" + _ELEMENTS + ")",
    "catalog.element_translations": "element_id IN (" + _ELEMENTS + ")",
    "catalog.element_links": _READ,
    "sales.products": _READ,
    "sales.prices": "product_id IN (SELECT product_id FROM sales.products WHERE " + _READ + ")",
    "sales.payment_terms": _READ,
    "sales.payment_term_translations": "term_id IN (SELECT id FROM sales.payment_terms WHERE " + _READ + ")",
    "sales.orders": "id IN (" + _ORDERS + ")",
    "sales.order_lines": "order_id IN (" + _ORDERS + ")",
    "sales.invoices": "id IN (" + _BILLS + ")",
    "sales.invoice_lines": "invoice_id IN (" + _BILLS + ")",
    "sales.payments": "invoice_id IN (" + _BILLS + ")",
    "sales.document_versions": "order_id IN (" + _ORDERS + ") OR invoice_id IN (" + _BILLS + ")",
    "catalog.items": _IN_WORKING_GROUP % "read",
    "catalog.item_translations": _IN_WORKING_GROUP % "read",
    # A person: their own row (their id, name, email, language ...): who they are, for the frontend.
    "iam.individuals": "id = {0}::uuid",
    # Roles usable in the working group (to choose one): the system roles and the custom roles of the
    # group and the groups above it. The team reads every role (TEAM_READS_ALL).
    "iam.roles": ("group_id IS NULL OR group_id IN (SELECT c.ancestor_id FROM iam.group_closure c"
                  " WHERE c.descendant_id = {1}::uuid)"),
    # A group key has no person ({0} NULL): no row. The team reads every row (TEAM_READS_ALL).
    "iam.groups": (
        # A person: every group where they hold read, as a member or from a group above
        "id IN (SELECT e.group_id FROM iam.effective_permissions({0}::uuid) e"
        "       WHERE {3}::text IS NULL"
        "         AND e.permissions & iam.permission_mask('read') <> 0)"
        # A key: its own groups where its row gives read
        " OR id IN (SELECT g.group_id FROM iam.api_key_groups g"
        "           JOIN iam.roles r ON r.id = g.role_id"
        "           WHERE g.api_key_id = {3}::text::bigint"
        "             AND COALESCE(g.permissions, r.permissions) & iam.permission_mask('read') <> 0)"
    ),
    # Who is in the working group, with which role: view_members there
    "iam.group_members": _IN_WORKING_GROUP % "view_members",
    # The personal permissions given in the working group: manage_grants there
    "iam.permission_grants": _IN_WORKING_GROUP % "manage_grants",
}
