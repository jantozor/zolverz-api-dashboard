# Subscriptions · Database review and backend handoff

The [Sales bootstrap](03_schema_sales.sql) already runs through db-init. Use [03_example_subscriptions.sql](03_example_subscriptions.sql) in one pgAdmin Query Tool tab as the normal development login. No seed, external payment or sign-in required. [Docker verification](../../docs/implementation/subscription-review.md)

## Review the example

1. Inspect the three plans. Free is automatic. Personal and Company both enable the example CSV export. They differ in who benefits.
2. West Builders gets a complimentary term. Jo is a direct member. Mia belongs through Site crew. They both receive coverage in West. Working directly in Site crew does not inherit the parent's subscription. East's future term has not started.
3. Sam buys a monthly Personal offer. A payment of EUR 5 leaves EUR 7 unpaid and activation fails. After the second receipt Sam receives a month of coverage. Cancelling renewal leaves the current period intact.
4. Compare the IAM read and Sales feature columns. Sam's restricted key cannot export even though the feature is present. The West group key can use West's plan only.
5. Check four creation events and one cancellation event. Audit keeps the actor, beneficiary, dates and funding reference. The explanation stays on the period. Stop here and run `COMMIT;` only to retain these synthetic records in development.
6. Alternatively run the entire script. Expect 11 rejection notices including partial payment, followed by **Subscription checks passed** and rollback. Run `ROLLBACK;` before restarting an interrupted example.

## What to extend

| Table | Purpose |
| --- | --- |
| `sales.features` | Permanent bit indices 0 through 62. The generated bigint mask is independent of every IAM permission bit. Never recycle a bit. |
| `sales.subscription_plans` | Stable plan key, scope and feature mask. Free contributes the baseline. Add new definitions through bootstrap SQL or a reviewed migration. |
| `sales.subscription_offers` | A platform product SKU maps to a paid plan and one or twelve months. Use a separate SKU per cycle. Keep names and translations in Catalog and price versions in Sales. |
| `sales.subscriptions` | One finite period for one person or one group. Link one settled invoice line or give a nonblank complimentary reason. Payment and coverage are separate facts. |

A paid term requires one unit of the matching platform offer, full settlement of its invoice, and the specified number of calendar months in UTC. The line can fund only one term. The billing contact need not have an IAM login. The backend must establish the intended beneficiary from the trusted purchase, never from an email match or an arbitrary client ID.

Coverage includes the start and excludes the end. PostgreSQL's bundled `btree_gist` extension supplies the indexed exclusion constraints. The database administrator must allow that extension. Terms for the same beneficiary may touch but cannot overlap. Add the next term after its renewal invoice is paid. `renewal_cancelled_at` records an intention to stop future renewal. It does not remove existing paid coverage or schedule any work. Complimentary periods expire without a job. No automatic billing or provider integration is included.

## Adding a feature

Choose a previously unused bit in the bootstrap and add the key to the plans that include it. For example, in a migration run by the schema owner:

```sql
INSERT INTO sales.features(bit_index, key, description)
VALUES (1, 'project_reports', 'Generate project reports');

UPDATE sales.subscription_plans
SET feature_mask = feature_mask | sales.feature_mask('project_reports')
WHERE key = 'company';
```

Lookups use the current plan mask. A mask edit affects existing subscribers immediately. For grandfathered benefits issue a new plan key instead. Do not copy feature bits into roles, grants, memberships or API key permissions. Fixed plan labels can use frontend translations. Merchant-authored offer descriptions use the Catalog product.

## Backend integration

[API contract and review](../../docs/subscriptions.md) · [Subscription routes](../../routers/subscriptions.py)

Use authenticated IDs from `iam.caller`. Resolve the numeric masks once per request and target group. Cache the feature name registry separately from the IAM registry. Never cache a result across people, keys or workspaces. The built-in CSV export requires both checks shown in section 4.

```sql
SELECT iam.mask_in($1, $2, $3) AS permissions,
       sales.features_for($1, $2, $3) AS features;
```

Check the IAM read bit and the independent CSV feature bit in the backend, then apply the normal row scope. A Personal plan follows the active individual. Company covers active direct and inherited members of the selected active group only. A personal key keeps its own IAM limits. A group key has no personal coverage. Verify key assignment and revocation when resolving the caller. Export coverage never grants access to additional rows.

Only authenticated Platform Team Managers may publish subscription offers, confirm receipts or grant complimentary periods. Resolve the real beneficiary, verify authorization and set transaction-local actor and key context. Use ordinary inserts in a transaction. The database trusts the runtime login and does not check manager status. Require reasons without personal details. Keep customer-specific retention decisions separate from IAM account deletion.

Keep all four subscription tables in `PROTECTED_TABLES`. The API controls checkout, renewal and cancellation. The dashboard displays authorized actions. Test the complete permission matrix in enforcement mode for REST, keys and selected MCP tools.
