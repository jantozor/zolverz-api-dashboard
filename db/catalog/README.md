# Catalog backend handoff

Run the [Watch and TV example](02_example_catalog.sql) and the [connected records example](02_example_relationships.sql) in pgAdmin against the development database initialized by `db-init`. [Review steps](../README.md#review-catalog-relationships-in-pgadmin) · [Verification record](../../docs/implementation/sales-simplification-review.md)

## Selected item cleanup

Open [02_example_privacy.sql](02_example_privacy.sql) in development as the database owner. Run through the final rollback. The Watch and TV share a shop. Supplying the TV event for the Watch must reject the entire operation. With the Watch event selected, only the Watch disappears and only its selected snapshot is redacted.

The backend authorizes the operation and supplies the working group and operator. For selected audit events the restricted connection calls `catalog.erase_item(group, item, events, operator)`. The function checks the group, item and every event in one transaction. Ordinary item deletion does not redact events. Keep the exception to the general execution grant at the end of the Catalog schema. [Optional cleanup grant](../../docs/account-sales.md#scheduled-maintenance)

## Group items

The item row owns the feature's group scope through `catalog.items.group_id`. Resolve the actual item and its group by item ID. A translation inherits that group from its parent item. Check the owning group through the backend access layer and scope the SQL to the same group. A request's group ID can select the context for a create or list. The backend must independently authorize that context and must use the existing row's actual group for operations on an item ID.

| Operation | IAM permission | API input |
| --- | --- | --- |
| List items or get a localized label | `read` | Authorized group for lists. Item ID and optional `X-Language` header for a label. |
| Create item | `write` | Name and authorized group context. |
| Edit item | `write` | Item ID and new name. |
| Delete item | `delete` | Item ID. PostgreSQL deletes its translations. |
| Save translation | `write` | Item ID, language and localized name. Derive the group from the item. |
| Remove translation | `delete` | Item ID and language. Derive the group from the item. |

The service supplies timestamps, IDs and translation group ownership. Item edits expose the name only. If a separate ownership transfer is added later, define its rules explicitly. Apply the same group scope to feature routes and any generic table access. Select MCP operations only after the backend access tests pass. Reuse existing permission keys and introduce a new key only for a distinct capability.

Treat the item name as `iam.default_language()`. Save other languages as translations and route default-language edits to the item name. Pass `NULL` for an omitted requested language so the lookup uses the base label directly.

After database approval, verify that REST, generic table reads and exposed MCP operations deny unauthorized cross-group requests. Verify both person and API-key callers. Use actor and key context for item audit events.

## Typed elements

Omit `group_id` for platform elements or supply one owning IAM group. Group removal is restricted while it owns elements. Ownership and the stable `key` are fixed at creation. A key such as `repair_article` must match `^[a-z][a-z0-9_]*$` and be at most 100 characters. It is unique across types **within an owner**. PostgreSQL treats the platform as one owner for uniqueness. Two shops can each have a `buyer`. Always use UUIDs in links.

For a group, filter by `group_id = $1`. For the platform, filter by `group_id IS NULL`. Use the same filter for key lookups and cursor pagination, with optional `type`, `id > $cursor` and `ORDER BY id LIMIT …`. The two indexes start with the owner. Never omit the ownership predicate to request platform rows.

The 19 values of `catalog.element_type` include `contacts`, `projects`, `conversations` and `products`. Only contacts require and allow `contact_kind` (`person` or `company`). A customer or chat participant lives in Catalog without an IAM account or membership. A contact cannot switch kind in place. Changing a linked element's type is blocked by its links. Use a versioned migration for an existing installation. Development bootstrap recreates the tables.

`catalog.element_label(element_id, language)` returns `lang`, `name`, `description` and `data` from the row it resolves. Missing or default language uses the element. Other requests try exact language, base language and then the element. A selected translation's `NULL` description and `{}` object are returned as stored.

Both tables accept a JSON object in `data`. Default to `{}` on insert. Preserve existing data when a client omits the field on an update or translation upsert. Replace the whole object when supplied, including clearing it with `{}`. Reject arrays, scalars and `null`.

## Directed links

Insert only the source UUID, relation and target UUID. For example, assign a task to a contact with a parameterized statement after checking access to both endpoints.

```sql
INSERT INTO catalog.element_links (source_id, relation, target_id)
VALUES ($1, 'assigned_to', $2);
```

| Source | Relation | Target | Maximum targets per source |
| --- | --- | --- | --- |
| Person | `works_for` | Company | Many |
| Person | `participates_in` | Project | Many |
| Project | `has_task`, `has_event`, `has_folder` | Task, event, folder respectively | Many |
| Task | `assigned_to` | Person | Many |
| File | `stored_in` | Folder | One |
| Conversation | `has_participant` | Person | Many |
| Message | `in_conversation` | Conversation | One |
| Message | `sent_by` | Person | One |

Both endpoints must belong to the same group or both be platform elements. The trigger reads and locks both endpoints, derives their owner and types, and checks the pair. Foreign keys preserve endpoint types. The primary key prevents duplicate edges and supports forward traversal. The reverse index supports incoming links. One-target relations are optional and have a partial unique index. Links describe independent facts. A sender link alone does not establish conversation membership or grant access.

Replace a link by deleting and inserting in one transaction. Deleting an element removes its translations and incident links. Other elements survive. Only the item example records changes through IAM. Elements, links and translations are unaudited by default. A folder may hold many files and a conversation may contain many messages. Each file has at most one folder, and each message has at most one conversation and one sender.

To add a relation, extend `catalog.relation_type`, validate its direction and kinds in `catalog.tg_link_endpoints`, decide whether it needs the single-target index and add a positive and negative example. For facts with quantities, prices or financial retention rules, use the [Sales tables](../sales/README.md). Resolve buyer and invoice relationships from a single authoritative source when integrating those tables. Never keep a second independently editable copy in JSON.

## Stage 6 access checklist

* Register all 19 types in request models and OpenAPI. Expose `contact_kind` on contact creation. Limit ordinary edits to name, description, object data and valid type changes. Translation inputs are language, name, description and data.
* Keep the existing platform team rules for platform rows. Use the actual owner's `read`, `write` or `delete` for group rows following the item table above. Resolve both endpoints before reading or changing a link. Require read access to both, write to create and delete to remove. Set transaction-local actor and key IDs for writes.
* Scope every query, including counts, translations, label lookups and both ends of a link. The label function takes an ID and assumes the caller has authorized it. Apply equivalent scope to generic reads and preserve restricted generic writes. Test person and API-key callers across groups and platform scope through REST, generic access and selected MCP operations. [Current router](../../routers/catalog.py)
