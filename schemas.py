"""Pydantic models: the API contract.

Every route is a REST endpoint for the frontend; routes tagged "mcp" are also tools for AI agents
(mcp_server.py). The inputs are declared here and the SQL is in db.py; a route only
connects the URL to the two. Field descriptions are what agents read to fill in a tool's input.
"""
import typing
from datetime import date
from decimal import Decimal
from pydantic import AwareDatetime
from typing import Annotated, Any, ClassVar
from uuid import UUID
from pydantic import BaseModel, ConfigDict, Field, ValidationInfo, field_validator, model_validator
from pydantic_core import PydanticCustomError
from config import settings

__all__ = ["CreateGroupRequest", "CreateUserRequest", "DeleteRequest", "RowsResponse", "ERROR_RESPONSES", "AssignUserGroupRequest", "ChangeMemberRoleRequest", "InsertRequest", "UserId",
           "UpdateUserRequest", "UpdateRequest", "UpdateGroupRequest", "SubgroupLink", "AddSubgroupRequest",
           "SetGrantRequest", "CreateGroupCodeRequest", "RedeemGroupCodeRequest", "CreateMyGroupRequest", "ListSubgroupsRequest", "GroupCodeId",
           "CreateApiKeyRequest", "AssignApiKeyRequest", "SpreadApiKeyRequest", "ApiKeyId",
           "SelectRequest", "LANG_PATTERN", "SubscriptionCheckout", "SubscriptionCancellation",
           "SubscriptionGrant", "SubscriptionReceipt", "SubscriptionSearch", "SubscriptionOffer",
           "AccountAction", "RegisterAgain", "AccountModeration", "BusinessCleanup",
           "ProductOffer", "ChangeProduct", "PriceVersion", "OrderConfirmation", "IssueInvoice",
           "SalesPage", "PaymentWording", "DocumentLanguage", "DocumentCorrection",
           "CatalogPage", "ElementPage", "ItemId", "ElementId", "ElementLink",
           "CreateItemRequest", "UpdateItemRequest", "ItemTranslationRequest", "SaveItemTranslationRequest",
           "CreateElementRequest", "UpdateElementRequest", "ElementTranslationRequest", "SaveElementTranslationRequest"]

TABLES_HINT = "Table name as schema.table, as list_tables gives it."
FILTERS_HINT = (
    'Conditions combined with AND, e.g. {"city": "Berlin", "active": true}. '
    "Use null to match NULL. A list matches any of its values ({\"id\": [1, 2]}); "
    '{"not": null} matches NOT NULL; {"contains": "text"} matches text containing it, ignoring case; '
    '{"overlaps": ["a", "b"]} matches an array column holding any of them.'
)
MAX_AFFECTED_HINT = "Safety limit. If more rows match, nothing is changed and an error is returned."
EMAIL_PATTERN = r"^[^@\s]+@[^@\s]+\.[^@\s]+$"
LANG_PATTERN = r"^[a-z]{2}(-[A-Z]{2})?$"
KEY_PATTERN = r"^[a-z][a-z0-9_]*$"
KEY_HINT = (
    "Unique, permanent identifier for code and scripts. Start with a lowercase letter, then use "
    "lowercase letters, digits or underscores. The key cannot change after creation."
)
# --- Base -----------------------------------------------------------------------------
def db_enum(type_name: str):  # schema-qualified, e.g. "iam.record_status"
    """For Field(json_schema_extra=...): lists the values of a PostgreSQL enum in Swagger and the
    MCP tool schema. The values are read from the database at startup, so they are declared only
    there; PostgreSQL itself rejects anything else."""
    def add_values(field_schema: dict) -> None:
        import db  # here, not at the top of the file: db.py imports this module
        if type_name in db.enums:
            field_schema["enum"] = db.enums[type_name]
    return add_values

def permissions_hint(field_schema: dict) -> None:
    """For Field(json_schema_extra=...): lists the permissions (bit_index = key) on a list-of-
    bit_index field, with a matching example. Read from the permissions table at startup, so
    the list is declared only in the database."""
    import db  # here, not at the top of the file: db.py imports this module
    if not db.permissions:
        return
    listing = "; ".join(f"{p['bit_index']} = {p['key']} ({p['description']})" for p in db.permissions)
    field_schema["description"] += f" Available: {listing}."
    # the list itself, also when the field may be null (anyOf: [array, null])
    array = next((s for s in field_schema.get("anyOf", []) if s.get("type") == "array"), field_schema)
    array["items"]["enum"] = [p["bit_index"] for p in db.permissions]
    array["items"]["x-enum-varnames"] = [p["key"] for p in db.permissions]   # each number's name
    if len(db.permissions) >= 2:
        a, b = db.permissions[:2]
        field_schema["description"] += f" Example: [{a['bit_index']}, {b['bit_index']}] = {a['key']} + {b['key']}."
        field_schema["examples"] = [[a["bit_index"], b["bit_index"]]]

class RequestModel(BaseModel):
    """Base for every request body. Unknown fields get a 422 instead of being silently
    ignored, so a typo like "filter" instead of "filters" can't return the wrong rows."""
    
    model_config = ConfigDict(str_strip_whitespace=True,extra="forbid")

    @field_validator("*", mode="before")
    @classmethod
    def reject_empty_strings(cls, v: Any) -> Any:
        if isinstance(v, str) and not v.strip():
            raise PydanticCustomError(
                "empty_strings",
                "This field cannot be empty. Omit it or provide a valid value."
            )
        return v

# Sales IDs are bigint. Return them as strings to the browser.
SalesId = Annotated[int, Field(gt=0, le=2**63 - 1)]
PlanKey = Annotated[str, Field(pattern=KEY_PATTERN, max_length=100, description=KEY_HINT)]


class SalesPage(RequestModel):
    limit: int = Field(100, ge=1, le=200)
    offset: int = Field(0, ge=0)


class ProductOffer(RequestModel):
    product_id: UUID
    sku: str = Field(max_length=80)


class ChangeProduct(RequestModel):
    product_id: UUID
    active: bool


class PriceVersion(RequestModel):
    product_id: UUID
    amount: Decimal = Field(gt=0, max_digits=19, decimal_places=4, lt=10**15)
    currency: str = Field(pattern=r"^[A-Z]{3}$")
    valid_from: AwareDatetime | None = None


class PaymentWording(RequestModel):
    term_id: SalesId | None = None
    body: str = Field(max_length=8000)
    lang: str | None = Field(None, pattern=LANG_PATTERN)


class OrderLine(RequestModel):
    price_id: SalesId
    quantity: int = Field(ge=1, le=2**31 - 1)


class OrderConfirmation(RequestModel):
    buyer_id: UUID
    term_id: SalesId | None = None
    lines: list[OrderLine] = Field(min_length=1, max_length=200)
    lang: str | None = Field(None, pattern=LANG_PATTERN)


class IssueInvoice(RequestModel):
    order_id: SalesId
    line_ids: list[SalesId] = Field(min_length=1, max_length=200)
    due_on: date
    lang: str | None = Field(None, pattern=LANG_PATTERN)


class DocumentLanguage(RequestModel):
    version_id: SalesId
    lang: str = Field(pattern=LANG_PATTERN)


class DocumentCorrection(RequestModel):
    version_id: SalesId
    reason: str = Field(max_length=500)
    buyer: str | None = Field(None, max_length=200)
    seller: str | None = Field(None, max_length=200)
    terms: str | None = Field(None, max_length=8000)


class SubscriptionCheckout(RequestModel):
    price_id: SalesId


class SubscriptionCancellation(RequestModel):
    subscription_id: SalesId


class SubscriptionSearch(RequestModel):
    scope: typing.Literal["personal", "company"]
    search: str = Field(min_length=2, max_length=100)


class SubscriptionGrant(RequestModel):
    plan_key: PlanKey
    beneficiary_id: UUID
    ends_at: AwareDatetime
    reason: str = Field(max_length=250, description="Internal justification without personal details.")


class SubscriptionReceipt(RequestModel):
    invoice_id: SalesId
    reference: str = Field(max_length=120)
    amount: Decimal = Field(gt=0, max_digits=29, decimal_places=4, lt=10**25)
    currency: str = Field(pattern=r"^[A-Z]{3}$")


class SubscriptionOffer(RequestModel):
    plan_key: PlanKey
    months: typing.Literal[1, 12]
    sku: str = Field(max_length=80)
    name: str = Field(max_length=200)
    currency: str = Field(pattern=r"^[A-Z]{3}$")
    amount: Decimal = Field(gt=0, max_digits=19, decimal_places=4, lt=10**15)


class UpdateModel(RequestModel):
    """Base for update requests. The key fields pick the row; every other field the caller
    sends is changed, and fields they leave out stay as they are.

    Null clears a field only where its type allows None (str | None): that column may be empty.
    A field typed without None (name: str = Field(None, ...)) can be left out, but not sent as
    null: its column cannot be empty. The type also tells Swagger and agents which is which."""
 
    key_fields: ClassVar[tuple[str, ...]] = ()  # set in each subclass, e.g. ("user_id",)

    @field_validator("*", mode="before")
    @classmethod
    def no_null_unless_clearable(cls, v: Any, info: ValidationInfo) -> Any:
        annotation = cls.model_fields[info.field_name].annotation
        if v is None and annotation is not Any and type(None) not in typing.get_args(annotation):
            raise PydanticCustomError("cannot_clear",
                                      "This field cannot be empty. Leave it out to keep it as it is.")
        return v
 
    @model_validator(mode="after")
    def at_least_one_change(self):
        if not self.model_fields_set - set(self.key_fields):
            raise PydanticCustomError("nothing_to_change", "Send at least one field to change.")
        return self
 
    def changes(self) -> dict[str, Any]:
        """The fields the caller sent, minus the key fields: {column: new value}."""
        return self.model_dump(exclude=set(self.key_fields), exclude_unset=True)

# --- Shared ---------------------------------------------------------------------------

class RowsResponse(BaseModel):
    """The answer of most routes: the rows returned or changed, as stored."""
    count: int = Field(description="Number of rows returned or changed.")
    rows: list[dict[str, Any]] = Field(description="The rows: each a JSON object of its columns, as the route describes.")

    @classmethod
    def of(cls, rows: list[dict[str, Any]]) -> "RowsResponse":
        return cls(count=len(rows), rows=rows)

class ErrorResponse(BaseModel):
    """A refusal: detail says what went wrong and what to do instead."""
    detail: str = Field(description="What went wrong, in plain words, and what to do instead.")

# The errors every route behind a login can answer, documented once for all of them: each router
# passes them (APIRouter(responses=ERROR_RESPONSES)). 422 (a body that does not fit) FastAPI adds itself.
ERROR_RESPONSES: dict[int | str, dict[str, Any]] = {
    400: {"model": ErrorResponse, "description": "Refused by a rule (often the database's): detail says which."},
    401: {"model": ErrorResponse, "description": "Not logged in: send a login token or an API key as Authorization: Bearer ..."},
    403: {"model": ErrorResponse, "description": "Not allowed: a permission, the group (X-Group-Id) or a login of your own is missing; detail says which."},
}

class UserId(RequestModel):
    user_id: UUID = Field(serialization_alias="individual_id", description="The user's id.")


class RoleId(RequestModel):
    role_id: UUID = Field(description="The role's id.")

class OptionalRoleId(RequestModel):
    role_id: UUID | None = Field(default=None, description="The role's id.")


# --- Generic table tools (routers/tables.py) -----------------------------------------

class SelectRequest(RequestModel):
    table: str = Field(description=TABLES_HINT)
    columns: list[str] | None = Field(None, description="Columns to return. Omit for all columns.")
    filters: dict[str, Any] = Field(default_factory=dict, description=FILTERS_HINT)
    order_by: str | None = Field(None, description="Column to sort by. Set it when paging, so pages stay stable.")
    descending: bool = Field(False, description="Sort descending instead of ascending.")
    limit: int = Field(50, ge=1, le=settings.MAX_ROWS, description="Maximum rows to return.")
    offset: int = Field(0, ge=0, description="Rows to skip, for paging.")

class InsertRequest(RequestModel):
    table: str = Field(description=TABLES_HINT)
    values: dict[str, Any] = Field(
        min_length=1,
        description='Column values for the new row, e.g. {"name": "Anna", "city": "Berlin"}.',
    )

class UpdateRequest(RequestModel):
    table: str = Field(description=TABLES_HINT)
    values: dict[str, Any] = Field(min_length=1, description="Columns to change and their new values.")
    filters: dict[str, Any] = Field(
        min_length=1,
        description=FILTERS_HINT + " Required, so a whole table is never updated by accident.",
    )
    max_affected: int = Field(1, ge=1, le=settings.MAX_ROWS, description=MAX_AFFECTED_HINT)

class DeleteRequest(RequestModel):
    table: str = Field(description=TABLES_HINT)
    filters: dict[str, Any] = Field(
        min_length=1,
        description=FILTERS_HINT + " Required, so a whole table is never deleted by accident.",
    )
    max_affected: int = Field(1, ge=1, le=settings.MAX_ROWS, description=MAX_AFFECTED_HINT)

# --- Users (routers/users.py) ---------------------------------------------------------

class AccountAction(RequestModel):
    action: typing.Literal["deactivate", "request_deletion", "cancel_deletion", "reactivate"]


class RegisterAgain(RequestModel):
    display_name: str = Field(min_length=1, max_length=200)
    confirm_new_account: typing.Literal[True]


class AccountModeration(UserId):
    action: typing.Literal["suspend", "restore"]


class BusinessCleanup(RequestModel):
    domain: typing.Literal["catalog_contact", "catalog_item"]
    record_id: UUID
    audit_events: list[int] = Field(default_factory=list, max_length=500)


class CreateUserRequest(RequestModel):
    """Field names must match columns in the users table; add or remove fields to fit yours."""
    email: str = Field(
        pattern=EMAIL_PATTERN,
        max_length=320,
        examples=["anna@example.de"],
        description="The user's email address. Unique once verified; stored lowercase.",
    )
    display_name: str = Field(min_length=1, max_length=200, examples=["Anna Schmidt"], description="Display name.")

    @field_validator("email", mode="before")
    @classmethod
    def normalise_email(cls, v: Any) -> Any:
        return v.lower() if isinstance(v, str) else v

class UpdateUserRequest(UpdateModel):
    """Your own profile. Fields you send are changed; fields you leave out stay as they are. Your
    email and the status of your account are changed by the platform team."""

    display_name: str = Field(None, min_length=1, max_length=200, examples=["Anna Schmidt"],
                                     description="Display name.")
    given_name: str | None = Field(None, max_length=100, examples=["Anna"],
                                   description="Given name. Send null to clear it.")
    family_name: str | None = Field(None, max_length=100, examples=["Schmidt"],
                                    description="Family name. Send null to clear it.")
    locale: str | None = Field(None, max_length=16, examples=["de-DE"],
                               description="Preferred locale. Send null to clear it.")
    time_zone: str = Field(None, max_length=64, examples=["Europe/Berlin"], description=(
        "Your time zone, used to interpret and display local times. Defaults to Europe/Berlin."))

# --- Groups ---------------------------------------------------------------------------

class ListSubgroupsRequest(RequestModel):
    """The groups inside the working group, by name, a page at a time (the Platform group has every customer group)."""
    text: str | None = Field(None, max_length=200, description="Part of the name, ignoring case.")
    limit: int = Field(50, ge=1, le=settings.MAX_ROWS, description="Groups per page.")
    offset: int = Field(0, ge=0, description="Groups to skip, for the next page.")

class CreateGroupRequest(RequestModel):
    """Field names must match columns in the groups table; add or remove fields to fit yours."""
    name: str = Field(min_length=1, max_length=200, description="The group's name.")
    description: str | None = Field(None, min_length=1, description="Group description.")
    main_manager_id: UUID = Field(description=(
        "The group's main manager. They become a direct member with the Main manager role, which gives every "
        "permission here and in every group below. It can not be null. To hand the group to someone who has "
        "no account here yet, make yourself main manager and give them a main-manager join code."))

class UpdateGroupRequest(UpdateModel):
    """The group of X-Group-Id. Fields you send are changed; fields you leave out stay as they are."""
 
    name: str = Field(None, min_length=1, max_length=200, examples=["Ops team"],
                      description="The group's name.")
    description: str | None = Field(None, examples=["Operations"],
                                    description="Group description. Send null to clear it.")
    main_manager_id: UUID = Field(
        None, description=("New main manager. They become a direct member with the Main manager role; the previous "
                           "one stays a direct member with the Manager role (only in this group)."))
    status: str = Field(None, json_schema_extra=db_enum("iam.record_status"), description="Group status.")

# --- Memberships and hierarchy --------------------------------------------------------

class AssignUserGroupRequest(UserId, RoleId):
    """Someone to add to the group of X-Group-Id, with a role there."""

class ChangeMemberRoleRequest(UserId, RoleId):
    """A direct member of the group of X-Group-Id, and the role they get there instead."""

class SubgroupLink(RequestModel):
    """A group directly inside the group of X-Group-Id (the parent)."""
    child_id: UUID = Field(description="The group inside the group of X-Group-Id.")

class AddSubgroupRequest(SubgroupLink, RoleId):
    """child_id goes inside the group of X-Group-Id; role_id is what its members get there."""

# --- Permissions ----------------------------------------------------------------------
 
class SetGrantRequest(UserId):
    """A member of the group of X-Group-Id, and the permissions they get there."""
    permissions: list[Annotated[int, Field(ge=0, le=62)]] = Field(
        json_schema_extra=permissions_hint,
        description=("The permissions to give, as bit_index numbers (listed below). They replace "
                        "everything the user's roles give in this group; [] = no access there."))

    def mask(self) -> int:
        """The permissions as one number, the way permission_grants stores them: bit n set = bit_index n."""
        return sum(1 << bit for bit in set(self.permissions))

# --- Join codes -----------------------------------------------------------------------

class CreateGroupCodeRequest(RequestModel):
    """A join code for the group of X-Group-Id."""
    purpose: str = Field(json_schema_extra=db_enum("iam.code_purpose"), description=(
        "main_manager: whoever redeems it becomes the group's main manager, and the previous main manager "
        "leaves the group (one use). member: whoever redeems it joins with role_id."))
    role_id: UUID | None = Field(None, description="Member codes only: the role the people who join get.")
    max_uses: int = Field(1, ge=1, le=1000, description=(
        "Member codes: how many people can join with it. A main-manager code is used once."))
    valid_days: int = Field(7, ge=1, le=90, description="Days until it expires.")

    @model_validator(mode="after")
    def role_for_members_only(self):
        if (self.purpose == "member") != (self.role_id is not None):
            raise PydanticCustomError("code_role", "A member code needs role_id; a main-manager code takes none.")
        return self

class RedeemGroupCodeRequest(RequestModel):
    code: str = Field(min_length=8, max_length=40, examples=["K7QM-4XPD"], description=(
        "The code as it was given. Upper or lower case, spaces and dashes do not matter."))

class CreateMyGroupRequest(RequestModel):
    name: str = Field(min_length=1, max_length=200, examples=["Lopez"], description=(
        "The group's name: for a household, the family name."))

class GroupCodeId(RequestModel):
    code_id: int = Field(gt=0, description="The code's id, from create_group_code or list_group_codes.")

# --- API keys -------------------------------------------------------------------------

class CreateApiKeyRequest(RequestModel):
    """A key of yours, for a script or an agent. It acts as you, in the groups you give it afterwards
    (assign_api_key); it never changes once created, except being revoked."""
    name: str = Field(min_length=1, max_length=200, examples=["Household report agent"],
                      description="What the key is for, to recognise it in a list.")
    valid_days: int | None = Field(90, ge=1, le=366, description=(
        "Days until it expires; null: it never expires (it still stops when it is revoked or you are no "
        "longer active)."))

class AssignApiKeyRequest(RequestModel):
    """Gives a key a role (and permissions) in the group of X-Group-Id: one of your keys (key_id), or,
    without key_id, a new group key, made in the same call. A key never does more in a group than you
    hold there."""
    below: bool = Field(False, description=(
        "true: also every group below it, as they are now (groups created later: spread_api_key)."))
    role_id: UUID = Field(description="The key's role there: what it may do there, unless permissions says less.")
    permissions: list[Annotated[int, Field(ge=0, le=62)]] | None = Field(None, json_schema_extra=permissions_hint,
        description=("What the key may do there instead of its role's permissions, as bit_index numbers "
                     "(listed below). Leave it out for the role's."))
    key_id: int | None = Field(None, gt=0, description=(
        "One of your keys (create_api_key, list_my_api_keys). Leave it out for a new group key: it belongs to "
        "the groups, not to you, and is revoked once it has no group left."))
    name: str | None = Field(None, min_length=1, max_length=200, examples=["Household report agent"],
                             description="A new group key: what it is for. Needed without key_id.")
    valid_days: int | None = Field(90, ge=1, le=366, description=(
        "A new group key: days until it expires; null: it never expires (it still stops when it is revoked "
        "or has no group left)."))

    def mask(self) -> int | None:
        """The permissions as one number (bit n = bit_index n), or None for the role's."""
        return None if self.permissions is None else sum(1 << bit for bit in set(self.permissions))


class SpreadApiKeyRequest(RequestModel):
    """Gives a key, in every group below the group of X-Group-Id, its role and permissions there."""
    key_id: int = Field(gt=0, description="A key that works in the group of X-Group-Id: one of yours, or a group key of it.")
    replace: bool = Field(False, description=(
        "false: only the groups below that do not have the key yet. true: also the groups below where it has "
        "another role or permissions get this group's."))

class ApiKeyId(RequestModel):
    key_id: int = Field(gt=0, description="The key's id, from create_api_key, assign_api_key or list_my_api_keys.")


# --- Shared translation fields ---------------------------------------------------------

class Lang(RequestModel):
    lang: str = Field(pattern=LANG_PATTERN, examples=["de", "es", "de-AT"],
                      description="Translation language. The platform default is stored on the parent row.")

class LangName(Lang):
    """A name in the requested translation language."""
    name: str = Field(min_length=1, max_length=200, description="The name in that language.")

class LangNameDesc(LangName):
    """A name and optional description in the requested translation language."""
    description: str | None = Field(None, description=(
        "The description in that language. Leave it out to keep the one saved; send null to clear it."))

class LangNameDescData(LangNameDesc):
    data: dict[str, Any] = Field(
        default_factory=dict,
        description="Localized JSON object. Omit to keep the current value or send an empty object to clear it.",
    )


# --- Catalog (routers/catalog.py) -----------------------------------------------------

CatalogName = Annotated[str, Field(min_length=1, max_length=200)]
CatalogType = Annotated[str, Field(json_schema_extra=db_enum("catalog.element_type"))]


class CatalogPage(RequestModel):
    after: UUID | None = Field(None, description="Last ID from the previous page.")
    limit: int = Field(min(50, settings.MAX_ROWS), ge=1, le=settings.MAX_ROWS)


class ElementLink(RequestModel):
    source_id: UUID
    relation: str = Field(json_schema_extra=db_enum("catalog.relation_type"))
    target_id: UUID


class ElementPage(CatalogPage):
    scope: typing.Literal["platform", "group"] = "platform"
    type: CatalogType | None = None


class ItemId(RequestModel):
    item_id: UUID


class ElementId(RequestModel):
    element_id: UUID


class CreateItemRequest(RequestModel):
    name: CatalogName


class UpdateItemRequest(ItemId):
    name: CatalogName


class ItemTranslationRequest(ItemId, Lang):
    pass


class SaveItemTranslationRequest(ItemId, LangName):
    pass


class CreateElementRequest(RequestModel):
    scope: typing.Literal["platform", "group"] = "platform"
    contact_kind: typing.Literal["person", "company"] | None = None
    key: str = Field(max_length=100, pattern=KEY_PATTERN, examples=["repair_invoice"], description=KEY_HINT)
    type: CatalogType
    name: CatalogName
    description: str | None = None
    data: dict[str, Any] = Field(default_factory=dict)


class UpdateElementRequest(UpdateModel, ElementId):
    key_fields = ("element_id",)
    type: CatalogType = None
    name: CatalogName = None
    description: str | None = None
    data: dict[str, Any] = Field(default_factory=dict)


class ElementTranslationRequest(ElementId, Lang):
    pass


class SaveElementTranslationRequest(ElementId, LangNameDescData):
    pass
