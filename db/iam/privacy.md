# Platform account privacy · Step 07

## Review in pgAdmin

Open the normal development database with its existing PostgreSQL owner login. On the local template this is `admin` on `zolverz_apidev`. Open the [example](01_example_privacy.sql) in one Query Tool tab. Use a database with the current [IAM](01_schema_iam.sql) and [Catalog](../catalog/02_schema_catalog.sql) definitions. The example uses a Catalog customer to demonstrate that account erasure preserves independent business records. Reloading the bootstrap recreates application tables.

1. Run the entire example. Look for `Privacy example passed` and `ROLLBACK` in Messages. Sequence numbers can advance during a rollback.
2. To inspect the rows, run the numbered sections in order in the same tab. Section 1 shows Mira's login provider, key name and grant without the key prefix. You may commit the active fixtures at that inspection point and stop. For a full rehearsal continue without committing.
3. Section 2 rejects a direct status change. Section 3 backdates only the synthetic request using a session-local owner privilege. It simulates mail acceptance and Alex returning during the waiting period. A group with another active member must be handed over first. The final row shows cleared profile fields, retained locale and time zone, an archived Studio and the customer still named Mira Chen.
4. Section 4 checks redaction and expiry. Section 5 rejects stale credentials and checks explicit fresh signup. Always roll back the maintenance exercise. If a section fails, run `ROLLBACK;` before restarting.

The maintenance worker uses `iam.due_accounts()`, records every attempt and acceptance via `iam.note_delivery`, and passes the stored acceptance to erasure. The protected tables include `iam.deletion_delivery`. For an erased login, require explicit consent, provider-verified email, a fresh token issued after erasure and a new display name. Call `iam.register_again` once. The result has a new UUID, no previous memberships or grants, and a minimum credential issue time. Do not recover a deleted profile.

The standard API login runs the other IAM examples. This exercise needs the owner because it simulates elapsed time and tests maintenance-only operations. Never grant those privileges to the web API or enable fixture backdating in a service.

## Account contract for the backend

- Resolve the authenticated person on the server. Only a human session may export its own account. Use `iam.account_export(person)` in a consistent read transaction. Version 1 contains profile, login provider metadata, direct and inherited memberships, grants, managed group IDs and personal key metadata. It returns SQL NULL for an unknown, suspended, deleted or System account. Never expose a caller-supplied UUID, key material, join codes, provider subjects, other profiles or raw audit details. The SQL function cannot authenticate a person. Send the download with private, no-store caching and keep the JSON out of logs.
- The worker selects [due requests](../README.md#calculate-a-pending-deadline) at 00:30 Europe/Berlin. Before contacting the mail provider, verify the current address, request, deadline and handover. Use a retry key tied to the person and the exact database request timestamp. Preserve timestamp precision. Record retries separately. After final email acceptance, call `iam.erase_account(person, requested, accepted)` in a short transaction with the actual acceptance timestamp. Never hold a database lock during external delivery. A timestamp is the worker's attestation, PostgreSQL cannot verify delivery.
- Follow the [worker grants](../../docs/account-sales.md#scheduled-maintenance). IAM owns account maintenance and audit retention. Catalog owns [selected item cleanup](../catalog/02_example_privacy.sql). Grant schema usage and only the required function signatures to the restricted login. Keep `iam.erasures`, `iam.retired_logins` and `iam.deletion_delivery` out of generic discovery and reads. Never expose maintenance operations through generic routes or MCP.
- A false result means no erasure. Re-read state after cancellation, changed request, early or missing receipt, previous completion or handover. The function serializes login and hierarchy changes and locks the individual. A failure rolls back the receipt, login changes, keys and terminal transition together. The original owner UUID remains on archived personal groups. The archived manager membership and required inherited references can remain. Deleted accounts have no effective permissions. Group keys belong to the group.
- The local identity link is removed. A protected SHA-256 digest of the issuer's subject blocks silent signup, including through the current provisioning flow. There is no person ID on that digest. It is still linkable. This template assumes one issuer. Decide the digest retention and verified re-registration policy before deployment. No automatic release is enabled. Provider account deletion and session revocation are separate external operations.
- Keep the receipt and stable references protected. A retained UUID, timestamps, locale and time zone can still be linked to other records. The template makes no claim of anonymous history.

## Business extension example

A business can extend the export with a registered Sales handler. Bind the authenticated person's UUID to $1 and use a direct relationship. This example returns personal plan periods and omits operator notes, group plans and other customers.

```sql
SELECT plan_key, starts_at, ends_at, renewal_cancelled_at
FROM sales.subscriptions
WHERE individual_id = $1
ORDER BY starts_at;
```

Record whether the business must retain, redact or remove each field. Account closure leaves Sales history, issued versions, Catalog contacts and business data intact. A customer with the same name or email might be someone else. The actor who wrote a row might be an employee. When a real relationship is needed, model it with an explicit ID and ownership scope. A separate restricted backend workflow must check authority and scope, invoke a registered domain handler and verify unrelated records survive. Never pass arbitrary table names or SQL. Decide payment renewal and ongoing service obligations before enabling automated erasure.

## Audit operations and recovery

For reviewed legacy snapshots, the maintenance operator calls `iam.redact_account_events(person, event_ids)` with up to 500 event IDs. It matches the subject in old/new individual, identity or personal key snapshots and skips mixed or unrelated subjects. It replaces the selected details with a redaction marker, preserving event metadata. The summary records the target UUID and count. Review unfamiliar historical formats separately.

The default expiry policy is off. Define an approved positive number of elapsed 24-hour days per supported action in server-side configuration. Leave unconfigured actions untouched. Preview before applying. For example, a hypothetical 365-day policy would use these calls in separate review and execution steps.

```sql
SELECT iam.expire_events('auth_identities.delete', 365);
-- Only after policy approval, with the dedicated maintenance login
SELECT iam.expire_events('auth_identities.delete', 365, true);
```

Each call covers up to 500 oldest eligible events at execution time. A preview does not reserve rows. Repeat approved batches until zero. Expiry covers the explicit IAM action list in the function. Business events, privacy summaries, receipts, backups and retired login digests require their own decisions. Keep holds out of scheduled processing until a hold-aware policy exists.

Set backup lifetimes and access rules before deployment. Maintain an independent restricted record of completed erasures and redactions for restore reconciliation. Restore in isolation, replay decisions newer than the backup, verify old logins stay blocked and check downstream caches, exports, mail and logs before reopening. Treat live-to-development copies as sensitive. The template's full db-copy is for trusted test data.
