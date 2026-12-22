# Sales · Database review and backend handoff

For Step 06 use the [subscription walkthrough](subscriptions.md) and its [separate example](03_example_subscriptions.sql). Subscription tables share this bootstrap.

Open [03_example_sales.sql](03_example_sales.sql) with your normal runtime login in a disposable development database initialized by `db-init`. The [schema](03_schema_sales.sql) loads after IAM and Catalog. Never run the bootstrap in Query Tool to inspect existing records. No separate Sales seed or service is required.

## Walk through the example

1. Run from `BEGIN` through section 1. Olivia manages West Shop. Acme Studio is a Catalog contact with no login. Two products have SKUs and EUR prices.
2. Run section 2 in the same tab. The shop confirms two watches at 40 and one TV at 300. The current watch price and descriptions then change.
3. Section 3 issues one invoice per complete line. Look at the exact Austrian label, the Swiss request falling back to German, and the French request falling back to the original English label. All three watch documents belong to **one** invoice. The Austrian description is intentionally empty.
4. Section 4 corrects the printed buyer name. Compare revisions 1 and 2. Both still show 80 and the original terms.
5. Section 5 records receipts of 50 and 30. The TV invoice still has 300 outstanding. Six document events and two payments should have Olivia's actor ID and the selling group. Stop here and run `COMMIT;` only to keep the example in development.
6. Alternatively run the entire file. In Messages, expect 32 rejections followed by **Sales checks passed** and a rollback. Use `ROLLBACK;` before restarting an interrupted run.

## Extend the commercial model

| Question | Where to look |
| --- | --- |
| Who acts, who sells, who buys? | IAM provides the actor and selling group. A group-owned Catalog contact identifies the buyer. A buyer can place many orders. A contact representing a company or person does not require an IAM identity. |
| What is sold? | Catalog keeps the current translated product text. `sales.products` extends one group product with one SKU. Disable an offer with `active`. Append a row to `sales.prices` when the price changes. |
| What did the buyer agree to? | A confirmed order has one buyer. Each line references a fixed price version and holds an integer quantity. Follow the price to the product. The server selects the latest applicable version for the requested currency. One currency applies across the order. |
| Which lines are billed? | An invoice belongs to one order. `invoice_lines` maps each selected order line to exactly one invoice at most. A single order ID could not distinguish the watch invoice from the TV invoice. One invoice may contain several whole lines. |
| What remains due? | `invoice_balance` calculates the sum of quantity times unit price less confirmed receipts. A reference is unique within one invoice. A receipt must be in the invoice currency. The invoice lock serializes receipts at PostgreSQL's default READ COMMITTED isolation. |
| Which words may change? | Developer-owned labels and formatting belong in the frontend. Merchant-entered payment terms live on the parent with separate translations, using the IAM default. Never translate currency or infer an exchange rate from a language. |

The example accepts positive exact amounts with up to four decimal places and three uppercase currency letters. Configure supported currencies, precision and rounding for your business before deployment. The generated order and invoice IDs serve as sample numbers. They can have gaps. This template does not charge a customer or implement tax, refunds, inventory or jurisdiction-specific numbering.

## Reproduce an issued document

The agreement and invoice tables contain no presentation language or copied display text. A confirmed order freezes the seller and buyer names, terms, product wording and available translations once in the initial document's `source`. This extra work at confirmation lets a later language request use the old text. Ordinary Catalog lookups keep their direct default-language path.

Each version's `content` holds the selected names, descriptions, resolved languages, SKUs, quantities, prices, totals, currency, dates and identifiers. The backend chooses `format_version` on the version row. Render the stored content without joining current Catalog text. Keep a renderer for each format version or archive the rendered file if you need byte-for-byte output. Never expose the internal source with an ordinary document response.

Issue once. Look up the latest revision for that document and language. Insert a first version for a missing language only. A concurrent insert can conflict on the version key. Read the winning row after rolling back the conflicting insert. Exact language takes priority over base language and then the frozen platform default. New translations entered after confirmation are unavailable to historical documents. A wording correction is local to one language and document. Other languages and future invoices continue from the original frozen agreement. A stale correction fails. Change financial values through a separate financial correction workflow in the adopting application.

## Where the transaction starts and ends

The [example](03_example_sales.sql) plays the role of the future backend using ordinary SQL. The six sections share a transaction for inspection and rollback. In the application, each confirmation, invoice, language request or correction gets its own transaction.

1. Insert the order header with the seller, buyer and optional `term_id`. Obtain the generated ID with `RETURNING id`. Choose prices in one query and insert the complete basket. Check that the returned rows match **every requested SKU**. PostgreSQL cannot detect a missing request line it never received. See section 2.
2. Insert the first `document_versions` row for this order, specifying the group and any requested language and format. The database derives the facts from the lines and saves the translated source once. The optional pointer to editable terms clears on deletion. The frozen terms remain intact.
3. For an invoice, insert the header with its order and deadline, allocate the selected complete lines, then insert the first version with the invoice ID. Compare the allocated IDs to the full requested selection before committing. Section 3 demonstrates two invoices.
4. Insert an additional language against the existing order or invoice. For a correction, copy the prior content and replace the authorized wording. Insert with the same target and language, `previous_id` and a reason. The database derives the next revision and preserves the format. Section 4 shows this directly.

Use separate statements on one connection. A deferred constraint prevents committing a header without a version. The first version needs valid, nonempty lines. Later additions to the lines are rejected. The example runs `SET CONSTRAINTS ALL IMMEDIATE` to test the commit checks even during rollback. The runtime cannot change posted facts, assign its own actor to the version or inject the original source.

The SQL helpers `order_source`, `resolved_lang`, `document_data` and `invoice_balance` read or project data. The version trigger derives fixed facts only. Product text selection uses the frozen translations. Backend code will choose the workflow, correction fields, presentation, format, downloads and delivery. Keep an unmodified version of the commercial facts when generating files.

Only `record_payment` is a dedicated SQL write operation. The invoice lock, current balance check and receipt insert must run together. Do not replace it with an unlocked read followed by a separate insert.

## Stage 6 access contract

The database enforces integrity. The trusted runtime login can write across groups. Keep its credentials on the server. Resolve the real owner and authorize the actor in `access.py` before calling any function. Set transaction-local actor and key IDs. A supplied seller ID alone never proves access.

| Action | Resolve and authorize |
| --- | --- |
| Read an offer, order, invoice, balance or version | Require group read on the product or order's seller. Follow the invoice to the order. Restrict document data to people entitled to see commercial records. |
| Manage products, prices and terms | Require the seller's write permission. Verify the Catalog product and terms owner. Only the active flag and terms text can be updated in place. |
| Confirm or issue | Verify seller write access, same-owner buyer and ordered products. Coordinate the inserts above in one `db.transaction(caller)`. Validate the request model and reject arbitrary client prices, payment totals and overrides. |
| Create a language rendering | Authorize against the source document's group. Read the existing revision or insert a language version. A download of an existing stored version is a read. |
| Correct a rendering | Require a signed-in human with an explicit document-correction capability in the seller group. Apply the permitted changes to a copy of the current content. The insert guard preserves every field except buyer, seller and terms wording. The permission check belongs to the future backend. |
| Record a receipt | For the template's manual confirmation flow require a signed-in Platform Team Manager. Resolve the invoice owner and validate the payment evidence in the backend. Use `record_payment`. Never grant a feature from a browser success callback. |

Production exposes only scoped generic reads. Dedicated Sales routes must verify the caller, including the human-only checks for corrections and receipts. SQL stores actor and key context for audit and validates transaction integrity. Anyone with runtime database credentials can invoke the posted operations. Keep those credentials server-side. Development REST tools can manage offers and terms with team permissions. Posted tables remain in `PROTECTED_TABLES` for development tools. The trusted service can insert the permitted columns in a transaction. Only the payment operation may append receipts. Report mode is for isolated development. Verify allowed and denied calls under enforcement before selecting MCP tools. No Sales endpoints ship with this SQL stage.

**Privacy and retention.** Versions include customer wording and correction reasons. Keep them out of audit snapshots. Events retain IDs, revision references and attribution. A customer's business records have their own retention policy. Account deletion alone must never delete orders entered by that employee. The future authorized privacy operation must account for source copies, translations, archived renderings, exports, backups and any applicable retention periods.

[Approved design and trade-offs](../../docs/implementation/sales-design.md) · [Verification record](../../docs/implementation/sales-simplification-review.md)
