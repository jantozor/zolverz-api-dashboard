# Subscription API

The [Sales bootstrap](../db/sales/subscriptions.md) provides the feature registry and Free, Personal and Company definitions. Use all three current schemas. Older databases require a reviewed migration or a separate fresh database before starting this API. Keep the existing platform databases intact during review.

## Follow one purchase

Use POST with a bearer token, `X-Group-Id` and JSON bodies. The paths in this table start at `/api/subscriptions`. See [OpenAPI](http://localhost:3003/docs) on a normal development installation.

| Operation | Inputs and result |
| --- | --- |
| `/capabilities` | Returns feature keys and the effective `can_export` flag. People and assigned keys may use it. MCP exposes only this subscription operation as `subscription_capabilities`. |
| `/overview` | A person sees plans, latest available prices per SKU and currency, coverage, pending invoices they manage and action flags for the selected group. No setup data is required for Free. |
| `/offers` | A Platform billing manager publishes a new SKU, product and initial price with `plan_key`, `name`, `sku`, `months` (1 or 12), `currency` and `amount`. Use a separate SKU per billing cycle. |
| `/checkout` | Send only the selected `price_id`. Personal uses the signed-in person. Company requires `manage_group` on the selected group. Returns an invoice ID. A renewal uses the same operation. |
| `/pending` | A Platform billing manager sees outstanding subscription invoices. Match the invoice number and currency to the external receipt. |
| `/receipt` | A Platform billing manager records `invoice_id`, unique per-invoice `reference`, `currency` and positive `amount`. Partial receipts reduce the balance. Full settlement activates the term in the same transaction. |
| `/cancel` | Send `subscription_id` for your own or the managed workspace's paid term. Records cancellation of intended renewal while preserving paid coverage. |
| `/beneficiaries` | A Platform billing manager searches by `scope` and two or more characters in `search`. Returns up to 25 active people or groups. |
| `/grant` | The manager submits `plan_key`, selected `beneficiary_id`, timezone-aware `ends_at` and a brief `reason` without personal details. Coverage starts now. |

Billing managers must be signed-in people working in Platform with both `all_tables` and `manage_managers`. API keys cannot manage billing. Enforce access on the server. Keep the four subscription tables protected from development writes. Their raw generic reads follow the existing Platform `all_tables` rule. Ordinary members use the scoped API. The approved Sales SQL still protects invoice balances, paid-line reuse and overlapping periods. [Router](../routers/subscriptions.py) · [Access](../access.py) · [Models](../schemas.py)

## What is stored

The service reserves Platform-owned Catalog contact keys `subscription_personal_<uuidhex>` and `subscription_company_<uuidhex>`. The trusted caller and selected group determine the UUID. Never allow customers to choose a buyer, invoice beneficiary or price amount. Keep those reserved keys out of unrelated order flows. The key and owner are immutable. Use the invoice number for reconciliation. The contact label is a pseudonymous reference. Account names and emails are excluded from the generated documents. The key still links to an IAM identifier. Review this link and issued records when designing business retention. Global Catalog routes only address elements with a null owner.

Checkout serializes requests per beneficiary, builds one order, one line, one invoice and both frozen document versions. The due date is seven days after issue in UTC. An outstanding invoice or future term blocks duplicate checkout. Renewal is explicit. After full settlement the next term begins at the later of now or the last paid or complimentary end date. No scheduled billing, automatic charging, refunds or invoice voiding are implemented. An unpaid order stays pending until settled. Use test payments only on isolated data. Real billing requires an agreed corrections and retention policy.

## Add a paid action

Register the feature and plan masks in [Sales](../db/sales/subscriptions.md#adding-a-feature), restart the API for new bit assignments, then check both permissions in a dedicated route.

```python
await caller.require_feature("catalog_csv_export", "read")
```

This checks IAM and the separately cached feature mask for this request and workspace. Still filter the query to that owner. See [POST /api/catalog/items/export](../routers/catalog.py). It streams default-language item IDs, names and timestamps as CSV. It escapes formula-like names. It does not expose a generic SQL export or restrict ordinary authorized reads. Expose a display flag in capabilities and add translated labels in the dashboard. Verify denial for people and keys, including cross-group requests. See [Docker checks](implementation/subscription-integration.md).
