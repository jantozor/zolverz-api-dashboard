# Database template

See the [site inspection walkthrough](../docs/construction.md#prepare-a-database-review) for a proposed new schema, adjacent example and API decisions.

The template loads IAM, Catalog and Sales in dependency order. IAM owns identities, groups, roles, permissions, API keys, join codes and audit events. Catalog shows current product descriptions, contacts, ownership and links. Sales adds prices, orders, invoicing, document history and receipts. IAM works independently. A fresh template can omit Sales, or both examples, by removing their entries from `SCHEMA_FILES` and adapting dependent seeds and API models.

| File | Purpose |
| --- | --- |
| [iam/01_schema_iam.sql](iam/01_schema_iam.sql) | Shared IAM implementation, built-in permissions and roles |
| [iam/01_example_audit.sql](iam/01_example_audit.sql) | Selected audit events and denied direct writes |
| [iam/01_example_iam.sql](iam/01_example_iam.sql) | Memberships, hierarchy, grants, keys and authorization calculations |
| [iam/01_example_account_lifecycle.sql](iam/01_example_account_lifecycle.sql) | Handover, deactivation, recovery, cancellation and suspended accounts |
| [iam/01_example_privacy.sql](iam/01_example_privacy.sql) | Account erasure, retention and fresh registration as the development owner |
| [catalog/02_schema_catalog.sql](catalog/02_schema_catalog.sql) | Example table, foreign key, list index, audit trigger and localized labels |
| [catalog/02_example_catalog.sql](catalog/02_example_catalog.sql) | Runnable companion example for checking the catalog directly in PostgreSQL |
| [catalog/02_example_relationships.sql](catalog/02_example_relationships.sql) | Contacts, projects and constrained links |
| [catalog/02_example_privacy.sql](catalog/02_example_privacy.sql) | Selected item cleanup and audit redaction as the development owner |
| [sales/03_schema_sales.sql](sales/03_schema_sales.sql) | Commercial records, terms and immutable document versions |
| [sales/03_example_sales.sql](sales/03_example_sales.sql) | [Review orders, two invoices and two receipts](sales/README.md) |
| [sales/03_example_subscriptions.sql](sales/03_example_subscriptions.sql) | [Subscription features, paid periods and complimentary grants](sales/subscriptions.md) |

Use the normal development database. The audit and Sales exercises test forbidden writes, so run those as the ordinary development login.

## Review account privacy in pgAdmin

Use the existing development owner for the [account example](iam/01_example_privacy.sql) and [item example](catalog/02_example_privacy.sql). Run each in its own transaction through the final rollback. [Account review guide](iam/privacy.md) · [Catalog review guide](catalog/README.md#selected-item-cleanup)

Each schema defines its own maintenance functions and privileges. IAM handles account erasure, delivery receipts and audit retention. Catalog handles item cleanup. After each schema-wide grant, revoke the exact restricted signatures from both `PUBLIC` and `{{APP_ROLE}}`. Keep worker grants in the [deployment instructions](../docs/account-sales.md#scheduled-maintenance). The normal API can export the signed-in person's data without receiving maintenance rights.

## Review the account lifecycle in pgAdmin

Use the ordinary development login. The [terminal status review](../docs/implementation/iam-deleted-review.md) documents the earlier lifecycle tests.

Use the normal development database initialized from this revision. The schema file recreates tables. **Run only the [companion example](iam/01_example_account_lifecycle.sql) in the Query Tool**, never the bootstrap in a populated database. The example uses your connected development login, creates fresh IDs and needs no seed. Keep the same Query Tool tab throughout.

1. Run the entire example. In Messages, expect the rejected operations, then `Account lifecycle example passed` and a rollback.
2. Run the numbered sections separately from BEGIN to inspect each table against its inline result. Noah belongs to Studio through Design. Maya must hand over Studio first. Her personal Journal is archived automatically. Old projects was archived separately and stays archived when she returns.
3. At the inspection point Maya is active with her read override, her old key remains revoked and no deletion is scheduled. Run `ROLLBACK;` to discard the example or `COMMIT;` here to retain the sample. The final section is for the rollback path only.

Use `iam.record_status` for groups and other archivable records. Only `iam.person_status` has the permanent `deleted` state. Suspension is administrative. A person can recover from their own deactivation. A pending request is a deactivated account with a non-null `deletion_requested_at`. Only a status change enters the handover and recovery logic. The database supplies the first request time and preserves it on retries. Reactivation clears it even on a status-only update.

### Recognize a permanently deleted person

Check `status = 'deleted'`. Use `status_changed_at` for the actual deletion time. Reaching the deadline alone never implies erasure. The retained row keeps its UUID, locale and time zone. `display_name`, `given_name`, `family_name` and `email` must each be the empty string, `email_verified` must be false and the pending request must be cleared. Other accounts require a nonblank display name and email. Given and family names remain optional for those accounts.

Section 7 of the lifecycle example uses a temporary copy of the row constraints to show that shape. Ordinary inserts and updates cannot create a deleted person or restore one. [Step 07](iam/privacy.md) tests the complete terminal transition. Retained identifiers and preferences leave historical rows linkable.

### Calculate a pending deadline

Store only `deletion_requested_at`. The `iam.account_state` response still includes `deletion_due_at`, calculated as `deletion_requested_at + iam.deletion_wait()`. A missing request gives a null deadline. Audit snapshots record the request timestamp. A change to the waiting interval would affect existing requests, so plan any policy change explicitly.

For scheduled maintenance, compare the indexed timestamp directly. Recheck each candidate under lock before erasure.

```sql
SELECT id, deletion_requested_at
FROM iam.individuals
WHERE status = 'deactivated'
  AND deletion_requested_at <= now() - iam.deletion_wait()
ORDER BY deletion_requested_at, id
LIMIT 50;
```

PostgreSQL validates `individuals.time_zone` on insert or when the value changes. An unknown name or offset raises SQLSTATE `23514` with `chk_individuals_time_zone`, the identifier already handled by the API. Other account updates skip the timezone lookup.

| Operation | SQL contract |
| --- | --- |
| Preview blockers | `iam.handover_required(person_id)` lists groups with other active direct or inherited members. |
| Deactivate | `iam.deactivate_person(person_id, false)` pauses indefinitely. Pass true to request deletion immediately. |
| Request or cancel | `iam.set_deletion_request(person_id, true)` schedules 720 elapsed hours from the explicit request. A retry preserves the deadline. False cancels without reactivation. |
| Recover | `iam.reactivate_person(person_id)` cancels any request, restores only automatically archived groups and refuses administrative suspensions. |

### Backend handoff for Step 02

The API must derive the person from their authenticated login, set transaction-local audit context, and never trust a supplied person ID for self-service. The SQL functions enforce state and data integrity. They do not authenticate requests. Ordinary access through `iam.caller` still requires an active person. Recovery will need a separate human-only dependency before onboarding. Use the returned `iam.account_state` dates in the UI.

Keep grants and memberships for recovery. Use `iam.members_of` for current rosters. Raw membership tables still contain inactive rows. Direct person deletion is rejected. New individual audit snapshots omit personal profile fields.

The [privacy handoff](iam/privacy.md) defines historical audit cleanup, export, erasure and retention. See [account routes](../routers/account.py) and [scheduled maintenance](../docs/account-sales.md#scheduled-maintenance).

## Register a schema with db-init

The ordered `SCHEMA_FILES` list in [db_init.py](../db_init.py) is the source of truth. It loads IAM, Catalog and Sales. To add inventory, create `db/inventory/04_schema_inventory.sql` and append its path:

```python
SCHEMA_FILES = [
    "db/iam/01_schema_iam.sql",
    "db/catalog/02_schema_catalog.sql",
    "db/sales/03_schema_sales.sql",
    "db/inventory/04_schema_inventory.sql",
]
```

Put prerequisites before their dependents. Use PostgreSQL SQL with the role placeholder described below. The initializer resolves it and executes the files in one transaction. Follow the `*_schema_*.sql` filename convention so the Docker build includes the file. Rebuild the job after editing SQL. Development reruns the list, so design each bootstrap file for a second run and document the current tables it recreates. Start with a fresh development database when you want a clean baseline. Put cleanup of superseded objects and changes to existing live databases in versioned migrations. Live initialization requires an empty target. [Compose commands](../README.md#initialize-development-and-live)

### Order the schema file

1. **Drop.** List table drops first, children before parents. Follow with type drops and any required drops of current functions.
2. **Types, tables and indexes.** Define types before the tables that use them, and keep indexes with their tables. Define a helper earlier if a table needs it during creation.
3. **Database functions, triggers and seed rows.** Keep internal functions with the feature they support. Declare trigger functions before their triggers and place required bootstrap rows after the objects they need. A function used by both SQL and the backend belongs with the feature or database operation that calls it. Check indirect uses, including dynamically assembled SQL, before treating a function as backend-only.
4. **Called by the backend.** Put functions with no database-object callers in the last function section, `CALLED BY THE BACKEND`, after triggers and any bootstrap rows. Standalone examples can call these functions too. The catalog's `item_label` and `element_label` are examples. Link the companion SQL in the section comment so reviewers can find the expected results.

5. **Database privileges.** End the file with the runtime grants required for this schema.

### Database privileges

The only initializer edit for a new module is its path in `SCHEMA_FILES`. The loader uses PostgreSQL's `quote_ident` on the configured login. It substitutes `{{APP_ROLE}}` before executing trusted bootstrap files. Write the token as a bare identifier, never inside quotes, comments or function bodies. Run bootstraps through `db-init`. Companion examples remain ordinary SQL for the connected development login.

For an ordinary module with directly editable tables, follow Catalog. For example, an inventory schema could end with this section.

```sql
-- DATABASE PRIVILEGES
GRANT USAGE ON SCHEMA inventory TO {{APP_ROLE}};
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA inventory TO {{APP_ROLE}};
GRANT SELECT ON ALL SEQUENCES IN SCHEMA inventory TO {{APP_ROLE}};
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA inventory TO {{APP_ROLE}};
```

Only grant the database operations needed by the service. When direct writes could break an invariant, expose the validating operation instead. See Sales for immutable price versions, whole-line invoice allocation and receipts. See IAM for append-only audit events and the check for inherited privileges. Review default PUBLIC execution for every privileged function. Check privileges with the runtime role after changing SQL. Unrelated schemas get no automatic grants from this loader. Existing installations require a migration to change previous grants.

### Choose the smallest database operation

* Validate the request model and decide who may act in the API. Use existing CRUD helpers for ordinary records and one transaction for related inserts. The caller must check that every requested row was handled.
* Use constraints and indexes for uniqueness, valid ranges and relationships. Add a trigger for facts involving other rows. A deferred constraint is useful when an operation is temporarily incomplete between statements. Test it explicitly before rolling back an example.
* Keep set-based reads and aggregates close to their data. Keep document layout, delivery, workflow and the selection of editable fields in the backend. Protect the original commercial values on insert.
* Reserve specialized writes for cases such as a payment where a concurrent write can invalidate a balance. [Sales transaction example](sales/README.md#where-the-transaction-starts-and-ends) · [Verification](../docs/implementation/subscription-review.md)

## Translate a catalog item

Store the name in the platform's default language on `catalog.items`. The default lives in the immutable `iam.default_language()` function and ships as `en`. A downstream developer can change the literal in the IAM schema before loading data. Use a language tag such as `es` or `pt-BR`. Changing it after deployment requires migrating the base labels and translation rows together so existing text keeps its correct language.

Store only additional labels in `catalog.item_translations`, keyed by item and language. The table rejects the default language. A composite foreign key ties the translation's group to the item's group, and deleting the item removes its translations. The backend uses the parent item's group when authorizing requests.

The following parameterized statements assume the trusted backend has already authorized the operation and the platform uses the shipped English default. Supply the item UUID as `$1`. The write takes its group from the item.

```sql
INSERT INTO catalog.item_translations (item_id, group_id, lang, name)
SELECT id, group_id, 'es', 'Elemento' FROM catalog.items WHERE id = $1
ON CONFLICT (item_id, lang) DO UPDATE SET name = EXCLUDED.name;

SELECT lang, name FROM catalog.item_label($1, 'es-MX');
```

A request for the default language or a `NULL` language reads the item directly and skips the translation table. Other requests try the exact language (`es-MX`), then its base (`es`), then the default label. The lookup returns the actual language alongside the label. The translation update trigger maintains `updated_at`. Item changes enter `iam.audit_events`. Translation changes create zero audit rows.

## Choose which tables to audit

Attach an audit trigger to a business table when someone needs to know who changed its records and in which group. The catalog item demonstrates the complete registration:

```sql
CREATE TRIGGER items_audit AFTER INSERT OR UPDATE OR DELETE ON catalog.items
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'group_id', '@name');
```

The first argument selects the group UUID column, or use `''` for platform events. Following arguments explicitly select fields for old and new snapshots. `@name` records a changed field name on updates without its value. Prefer `UPDATE OF` for selected operations. Identical projected values produce no event. A rollback discards the event.

### Review every new or renamed column

Start with the event's purpose. New columns stay out of audit history unless explicitly selected. Include only identifiers and relevant structured state. Never select secrets, unrestricted JSON or personal text. Keep the actor and key in the transaction context. Test both a real change and a no-op. The [runtime-role example](iam/01_example_audit.sql) checks preferences, email markers and denial of direct writes.

Audit significant IAM changes and Catalog items as an example. Generic elements, their links and translations have no default audit triggers. The schema owner attaches the protected trigger. It uses a fixed search path and the runtime cannot attach it to another table. Backend read permissions still apply. Live generic routes are read-only. Development report mode logs permission refusals and continues. PostgreSQL still forbids direct audit writes. Before deployment Step 07 must define the restricted privacy cleanup, retention configuration and its review process.

### Distinguish audit history from account erasure

Audit exclusions leave the source row intact. The template owns platform account privacy. Step 07 covers the profile, login associations, credentials and identifying content in historical audit events. The account and group UUIDs preserve relationships. A remaining stable identifier can still link records.

The adopting business decides how to handle its customers, messages, orders and other business data. For example, when a shop employee closes their own account, the shop keeps its customers and orders. A customer erasure request is a separate operation.

For a new business feature, document the customer ID, ownership scope, records to clear or retain and whether a previous audit snapshot needs cleanup. Stage 6 will provide a restricted backend operation with a registered handler for each supported domain. Use the Catalog example as a starting point. Verify that another customer's data and other groups' events survive. Never select records for erasure using the audit actor, a matching email or a column prefix.

The current SQL records account requests and filters new audit events. Permanent erasure, historical cleanup and business handlers remain planned work.

## Add a product feature

Start with these IAM interfaces when designing a new schema.

| Question | IAM interface |
| --- | --- |
| Which individual or API key made the request? | The trusted backend resolves the subject or key through `iam.caller`. Product tables reference the stable individual UUID. |
| Which group owns this row? | Store a foreign key to `iam.groups`. IAM maintains group membership and hierarchy, including multiple parents. |
| May this caller act in this particular group? | Use `iam.mask_in(person_id, group_id, key_id)` and compare the required bit from `iam.permission_mask`. Roles, grants and inherited permissions are resolved by IAM. |
| How do I add an attribute specific to my platform? | For example, put `individual_id uuid PRIMARY KEY REFERENCES iam.individuals(id)` on a product-owned profile table. This gives each person at most one product profile and keeps the shared identity table compatible with upstream updates. Apply policies appropriate to the profile's audience. |

1. Give your product its own SQL schema and directory, for example `inventory`. Use the catalog file as a starting point. Keep the product file in your downstream repository so future changes to the upstream example cannot overwrite your feature.
2. Reference `iam.groups(id)` for group ownership and `iam.individuals(id)` when a persistent relationship to a person is needed. Choose the foreign key's delete behavior deliberately. Catalog uses `RESTRICT` so deleting a group first requires handling its items. Keep product columns, relationships and functions in the product schema.
3. Choose immutable identifiers and required fields. Use unique constraints for natural keys, checks for valid values, and indexes that match common queries. Catalog uses `(group_id, id)` for group pagination and `(item_id, lang)` for localized lookups.
4. Use `iam.tg_set_updated_at()` for updates and `iam.tg_audit('group_id', 'id', 'group_id', '@name')` for selected business events. [Review selected fields and erasure rules](#review-every-new-or-renamed-column) before recording data.
5. Register the feature in `SCHEMA_FILES` as shown above. Test with a new database and a non-owner runtime role. Cover invalid ownership, uniqueness, lifecycle behavior and the audit actor.

## Hand the feature to the backend

Follow this order for each feature. Extend the SQL, verify it in the configured development database, and get the owner's approval of the database example. Then implement access rules and routes, and expose selected routes through MCP. Keep an ownership and permission contract beside the feature SQL. [Catalog backend handoff](catalog/README.md)

The [backend extension guide](../docs/backend.md) shows where to register request models, routes, access rules, MCP tools and scheduled jobs after database approval.

PostgreSQL handles data integrity and IAM supplies effective permission calculations. The backend applies request permissions through its access layer. The trusted backend holds the runtime database credentials. A direct SQL connection with that role can access the rows its PostgreSQL grants allow. Use a separate owner for DDL and grant the runtime service the privileges it needs.

For audited writes, the trusted backend sets `iam.actor_id` and, for key-authenticated requests, `iam.key_id` in the same transaction. Use parameterized `set_config(..., true)` calls so the context expires at transaction end. These fields identify the actor for auditing.

## Verify the database contract

After `db-init`, open the development database in pgAdmin using your existing login with write access to the IAM and catalog tables. Open [02_example_catalog.sql](catalog/02_example_catalog.sql) in Query Tool. To inspect what was added, run from `BEGIN` through the stored-translations query in section 2. That grid shows the item name and each translation stored for it. Run `COMMIT;` to keep the sample or `ROLLBACK;` to discard it.

The sample uses a digital watch and a smart TV. Run the whole file to see the watch's language fallback, expected rejections, timestamp changes and audit events. Deleting the watch removes its translations and preserves the TV translation. The **Messages** tab reports expected rejections and the final pass notice. The final rollback discards the sample records and audit events. If a statement fails and the transaction remains open, run `ROLLBACK;` before retrying.

The same file adds a repair article and a packing task as platform-wide typed elements. The last grid in section 2 shows their stable keys, descriptions and JSON objects. Section 6 shows that a localized lookup gets all fields from one row. The `es-MX` article returns a blank description and `{}`, even though the default-language article has a description and a duration. Section 7 checks key format, uniqueness and immutability, JSON constraints, missing parent IDs, timestamp and audit triggers, and that deleting the article preserves the task. [Typed element contract](catalog/README.md#typed-elements)

The example shows the language fallback results and checks ownership, language uniqueness, timestamp updates, cascading deletes, runtime reads without actor context, and item audit attribution. Pair each new `NN_schema_feature.sql` with an `NN_example_feature.sql` beside it. Register the schema file in `SCHEMA_FILES` and run the example separately for database review. After the owner confirms the database behavior, use the feature's handoff to build the backend request schemas, access rules and routes.

### Review Catalog relationships in pgAdmin

Use the normal development database with the approved Catalog schema. Open [02_example_relationships.sql](catalog/02_example_relationships.sql) in Query Tool. Keep the same tab throughout. The original Watch and TV example can run independently.

1. Run from `BEGIN` through section 1. Compare the two shops' `buyer` rows. Olivia and Sam are different contacts with no IAM login.
2. Run section 2. Follow Shipment ready to the Launch team conversation and Olivia. Thank you belongs to the same conversation. There are 12 West Shop links and one independent platform link.
3. Run section 3 to compare the localized project and the audit counts. This is the inspection point. Use `COMMIT;` only to keep the sample in development, or continue to test deletion.
4. Run sections 4–5. Look for 17 expected rejections under **Messages**. Deleting Store launch removes four links and its translation. West Shop keeps ten elements and eight links. East Shop and the platform keep their records.

The full file ends with `Catalog ownership, relationships, localization and deletion checks passed` and rolls back. After an interrupted check, execute `ROLLBACK;` before restarting. The [Catalog handoff](catalog/README.md) lists the allowed pairs and the access checks required before using group elements in the API.

### Write an example for database review

- Number the sections and state the feature behavior each one demonstrates. Use plain SQL and the developer's existing login in pgAdmin Query Tool. Create sample data inside a transaction, show the stored rows before destructive demonstrations, and explain where the developer can commit the sample or roll it back.
- Use recognizable sample records. For updates or deletes that should affect only one record, include a second record so reviewers can verify that the unrelated data stays intact.
- Put a `-- Result:` table immediately below each query meant for review. Match its column names and add an explicit `ORDER BY` when row order matters. Use stable labels, counts or boolean comparisons for generated IDs and timestamps.
- Describe the expected error beside each operation that should fail. Catch the specific error in the example so the rest of the script runs, and raise an exception if the operation unexpectedly succeeds.
- Give the owner the example path, the development database and required role, how to see the output, and the expected success message. In pgAdmin, run the full file for the pass notice. To view an individual result grid, select from `BEGIN` through that query, run the selection, then run `ROLLBACK;`. Record the database review in the handoff before starting backend work.

## Keep group queries fast

Filter by group and use the indexed cursor for list endpoints:

```sql
SELECT id, name
FROM catalog.items
WHERE group_id = $1 AND id > $2
ORDER BY id
LIMIT 50;
```

Omit the cursor condition for the first page. The composite index supports the group filter, ordering and foreign-key lookup. Check `EXPLAIN (ANALYZE, BUFFERS)` as the runtime role with representative group sizes before adding another index.

## Receive template updates in a downstream platform

Keep the original template as a Git remote and record the commit or release used for each deployment. Review upstream IAM changes separately from downstream features. Keep stable schema names, UUID identifiers, permission bit positions, public function signatures and role keys across compatible updates.

For an existing database, deliver each approved change as an ordered, versioned SQL migration, for example `migrations/001_add_item_description.sql` containing `ALTER TABLE catalog.items ADD COLUMN description text;`. Record applied versions and checksums, serialize upgrades, and apply each transactional migration and its history entry together. Released migrations are immutable. Update the fresh-install SQL to produce the same result. Test an upgrade on a copy of the previous release with representative data and permissions, then compare it with a fresh installation. Back up the database before deployment. This schema proposal supplies the baseline; a migration runner and release process are future integration work.
