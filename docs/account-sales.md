# Account and commercial integration

The [IAM review](../db/iam/privacy.md) covers deactivation, permanent erasure, retention and fresh registration. The consolidated bootstrap now consists of IAM, Catalog and Sales. Running db-init in development recreates the application tables.

## Account access

Use the human login with POST /api/users/me/state before provisioning and group selection. New and active sessions continue to /api/users/me. Recovery, suspended and retired sessions stay outside the workspace. The self-service routes reject API keys. The backend obtains the subject from the token. No endpoint accepts a destination email or arbitrary person ID for export.

| Path under /api/users | Body and effect |
| --- | --- |
| me/lifecycle | action is deactivate, request_deletion, cancel_deletion or reactivate. The request starts a 720-hour wait. Cancel keeps the account inactive. Reactivation cancels the request. |
| me/export | Download account.json. Treat the response as private. |
| me/export-email | Send the file only to the verified account address. |
| me/register-again | Send display_name and confirm_new_account true after signing in again. Require a matching verified provider profile, an unused email and token issued after erasure within ten minutes. Create a fresh UUID. |
| moderate | A human Platform manager working in Platform may suspend or restore another account using user_id and action. No hard-delete API. |
| privacy/cleanup | Restricted handler for catalog_item or catalog_contact with a record_id. Requires a human Platform manager with delete and manage_group in the selected workspace. Only an item supports an explicit audit_events ID list. |

Review the `_CLEANUP` registry in routers/account.py when adding a domain. Identify the owner before changing anything. Test wrong group, missing authority, commercial references, rollback when one event is unrelated and preservation of other records.

## Development mail

Run from the API repository or parent. Set SMTP_HOST=mailpit, SMTP_PORT=1025, SMTP_FROM=accounts@example.test and SMTP_STARTTLS=false in the API .env for development. Keep the production service on a separate configuration. Development sends only to mailpit. Production requires STARTTLS.

```text
docker compose --profile mail up -d mailpit
docker compose up --build -d --wait api-dev
```

Open [the local mailbox](http://localhost:8025). Use synthetic accounts for testing. Keep credentials server-side. No email leaves the test mailbox.

## Scheduled maintenance

PRIVACY_DATABASE_URL is optional. Leave it empty to keep the worker disabled. Use a separate limited login and the full database name for the current environment. The scheduled job in cron_job.py runs at 00:30 Europe/Berlin. It uses the same server and database as the API. Configure a separate login per environment. No volume or administrative credentials are needed. Never give these grants to the ordinary API role.

The database owner provisions a dedicated login such as `account_worker` without inherited application or administrative rights. Apply these grants in the target database after loading the schemas. The worker needs no table grants.

```sql
GRANT USAGE ON SCHEMA iam TO account_worker;
GRANT EXECUTE ON FUNCTION iam.due_accounts(),
    iam.note_delivery(uuid, timestamptz, text, boolean),
    iam.erase_account(uuid, timestamptz, timestamptz)
TO account_worker;
```

Only add the following grant when the scheduled job has an approved retention policy.

```sql
GRANT EXECUTE ON FUNCTION iam.expire_events(text, integer, boolean) TO account_worker;
```

The optional item cleanup handler uses the same restricted connection for requests with selected audit events. Enable it separately if the business needs this operation. An installation with account maintenance alone can omit both lines.

```sql
GRANT USAGE ON SCHEMA catalog TO account_worker;
GRANT EXECUTE ON FUNCTION catalog.erase_item(uuid, uuid, bigint[], uuid) TO account_worker;
```

The scheduler never needs `iam.redact_account_events(uuid, bigint[])`. Reserve that operation for a separately authorized manual review. Trigger functions require no worker grants.

For a fresh template, apply the selected worker grants after `db-init` creates the functions. The audit actions `iam.redact_account_events`, `iam.expire_events` and `catalog.erase_item` identify the operation that produced each maintenance summary.

Keep AUDIT_RETENTION_DAYS={} until an approved policy exists. Each entry maps one supported action to a positive day count. Each run expires at most 500 events per configured action. Use the review guide for previews, holds, restore and backup policy. The final notification must be accepted by SMTP. Failed or missing confirmations remain pending for another run. A crash between SMTP acceptance and recording it can cause a repeat notification. Auth0 tenant operations and external data deletion are outside this worker.

## Catalog and Sales

The header X-Group-Id selects the working group. Use scope group on Catalog element creation and listing. The default scope is platform. Select contact_kind person or company for contacts. Keys beginning with subscription_ or offer_ are reserved. Use links/list, links/create and links/remove under /api/catalog for relationships. The server verifies both endpoints and PostgreSQL validates the relationship type.

Use POST /api/sales/workspace with limit and offset to read products, current and prior prices, terms, confirmed orders, invoice balances and document versions. This read is available through MCP. For a sale, create a group contact and product in Catalog, register the SKU through /products, add a /prices version and optionally save /terms and translations. Send buyer_id and whole quantities with price IDs to /orders. Pass whole order line IDs and due_on to /invoices. The backend derives the seller and prices. The first version freezes all wording and commercial facts.

Use /documents/language for another rendering and /documents/correct for a new revision. Correction is human-only with correct_documents, bit 14. Only buyer, seller or terms wording may change. Manual /receipts require a signed-in Platform manager with access in the seller group. Use the subscription workflow for subscription orders. Commercial writes and account operations have no MCP tag.

Run from the API or platform root using the existing development database.

```text
docker compose run --build --rm api-test
docker compose run --rm api-test python -m tests.lifecycle
docker compose run --rm api-test python -m tests.commerce
```
