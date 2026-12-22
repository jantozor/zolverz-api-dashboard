# Catalog and Sales · Step 05

The owner approved shared Catalog descriptions, one product per SKU, whole-line invoicing, partial manual payments and immutable document versions. This is the contract for the SQL review. Backend permissions and screens follow database approval.

## A worked example

A shop sells two field watches at EUR 40 each and a television at EUR 300 to Acme Studio. Olivia, a member of the shop, enters the order. The order totals EUR 380. The shop invoices the watches for EUR 80 and the television for EUR 300. Acme pays EUR 50 and EUR 30 towards the first invoice. Its balance is zero. The second invoice still has EUR 300 outstanding.

| Question | Authority |
| --- | --- |
| Who signed in and which organization can they act for? | IAM stores the individual, group, membership, grants and effective masks. The backend authorizes the operation. |
| Who is buying? | A Catalog contact. The company needs no IAM login. The employee who placed the order is a separate actor. |
| What is the watch called today in German? | Catalog stores the editable product text and translations. |
| What did the customer agree to pay and what is still owed? | Sales stores the agreed line values, invoice allocations and confirmed payments. |

Changing the watch price to EUR 45 or rewriting the German description must leave the previous order and issued invoices intact. All examples and figures here are illustrative. No tax, discount, shipping or accounting rules are implied.

## Where each fact belongs

| Record | Purpose and constraint |
| --- | --- |
| IAM | Identifies the person or key acting in a group. A buyer can be an unrelated company or person without a login. |
| Catalog elements and translations | Keep the current product description in one place. A product can exist before it is offered for sale. A contact supplies a buyer. Keep generic relationships for content. |
| Sales products | One optional extension per group-owned Catalog product. One stable SKU per product, unique within a seller. Prevent reassignment to a different owner or type. |
| Prices | Each version belongs to one product and has an exact unit amount, currency and effective start. Select the applicable price on the server. Adding a new price never changes an agreement. |
| Orders | One selling group and one buyer from that group. A buyer may place many orders. Keep the agreement independent of display language. All lines must agree on one currency. |
| Order lines | Each line belongs to one order and records quantity and a fixed price version. That version already identifies the product, unit amount and currency. Calculate totals on the server. |
| Invoices | A numbered invoice covers one order. One order can have many invoices. Derive the customer and currency through the order. |
| Invoice lines | Map an invoice to the specific complete order lines it covers. The order ID alone would bill all EUR 380 twice in the example. Reject an empty invoice, lines from another order and duplicate allocations, including concurrent attempts. Never copy the quantity or price here. |
| Payments | Many receipts per invoice. Record a positive exact amount, unique reference within the invoice, actor and confirmation time. Lock the invoice while validating outstanding balance and currency. No provider or money movement. |
| Payment terms and translations | Demonstrate merchant-authored text scoped to the seller. Keep default text on the parent. Resolve other languages by exact match, base, then default. |
| Document versions | Append one frozen rendering per order confirmation or invoice issue, language and revision. Keep a reference to the transaction. Preserve the document independently of subsequent Catalog, price or terms changes. |

The file-to-folder, message-to-conversation and message-to-sender limits apply to **each source**. A folder can contain many files. A conversation and a sender can each have many messages. Those links are optional. A confirmed order requires one buyer and an invoice requires one order. Line quantity is a different concept.

## Current text and issued documents

Developers translate fixed screen labels and presentation in the frontend. Merchant-entered text such as payment instructions belongs in translated business records. Changing a UI language never converts money. The issued rendering needs the exact selected terms and the document values as they appeared when issued.

1. Accept a requested document language at confirmation or issue. Freeze seller, buyer, numbers, dates, SKU, resolved names and descriptions, quantities, amounts, currency, totals, terms, resolved languages and format version. Snapshot only the fields needed to reproduce the document. Preserve the source wording for later translations or issue all required languages together.
2. Download or send an existing version without re-reading mutable descriptions. A new language creates a rendering of the same commercial transaction. An untranslated field falls back to its frozen value. It must never silently pick up a newer product name or bill a line twice.
3. For an authorized wording correction append a revision linked to its predecessor. Require an actor and reason. Keep the original and audit the action by ID, excluding customer text. Protect history against direct or generic changes. The backend must enforce a distinct correction capability. Never let a document patch change an agreed quantity, price, currency, payment or invoice allocation.
4. Production adopters must choose their numbering, record retention, rendered file storage and financial correction workflow. Taxes, inventory, shipping, refunds, credit notes, payment providers and subscriptions are outside Step 05.

[Stripe partial payments](https://docs.stripe.com/invoicing/partial-payments) illustrates applying several payments to one invoice. [Odoo credit notes](https://www.odoo.com/documentation/18.0/applications/finance/accounting/customer_invoices/credit_notes.html) illustrates keeping a separate financial correction record. The example uses these distinctions without implementing either integration.

## SQL review boundary

The database accepts ordinary inserts for the header, selected lines and a version within one transaction. Each first version freezes consistent facts and closes the set of lines. Versions retain their own content and format number. Later corrections insert a successor. Only payment confirmation uses a specialized SQL write because it serializes receipts. See [the insert sequence](../../db/sales/README.md#where-the-transaction-starts-and-ends).

The later backend must authorize the actual owner, validate the entire request, resolve the basket in one query, compare submitted and returned rows, and decide when to confirm, invoice, translate, correct or deliver a document. No Sales API work precedes owner review.

## Verification and handoff

Register `db/sales/03_schema_sales.sql` after IAM and Catalog. Supply a rollback-safe companion example with inline results and an inspection point. Test a clean bootstrap, development reload, repeat seed, live refusal, ownership, language fallback, price changes, historical wording, correction revisions, duplicate billing and concurrent partial payments in disposable Docker. Present all three schemas together in pgAdmin before subscription or API work.
