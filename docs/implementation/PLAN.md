# API Dashboard implementation plan

## December 22 · Step 24 · Adoption and extension documentation

Owner authorized [Step 24](../construction.md). Document private invitation recovery, site ownership, audit, access and subscription checks. Obtain separate database and API approvals for a real feature. Steps 25–26 remain separate acceptance work.

## December 22 · Steps 22–23 approved

Use the two existing Auth0 accounts through public login hints only. Preserve their normal IAM access inside and outside Studio. Never provision privileged logins or publish passwords. This owner decision supersedes the earlier Studio-only Admin proposal. Personal registration and explicit Member join remain separate. Restore only Studio Catalog and Sales data through an opt-in operator job with locking, generation checks, manual requests and catch-up at 00:00 UTC. Keep private groups, accounts, memberships, deletion requests and audit history. Stop for review before Step 24.

## December 21 · Configuration review

Protect explicit and generated database URLs with `SecretStr`, hide validation inputs and document the convention. Preserve the separation between database jobs and running API services. The owner deferred testing until review is complete.

## December 21 · B1 privacy ownership

The owner approved moving account maintenance, its triggers and audit retention to IAM and selected item cleanup to Catalog. Each owning schema defines its own privilege exceptions. Keep the restricted login separate. Update the backend, SQL examples and guides together. Defer database changes and verification until owner review. Steps 22–23 require a new instruction.

## December 20 · Owner approval through Step 21

Step 07 and the recommendations are approved. The owner authorized implementation through Step 21 inclusive unless a material decision needs clarification. This approval supersedes earlier instructions to pause for routine interim reviews within this assignment. Keep the SQL examples, verification, contract checks and visual comparisons in order. Report the evidence and any major original ViteDash page changes. Stop after Step 21.

Consolidate the privacy bootstrap into IAM first. Preserve the separation of maintenance privileges, the disabled default expiry policy and protection against silent re-provisioning. After permanent erasure, offer explicit verified registration that creates a fresh UUID without recovering old profile data, memberships, grants, keys or other access. Keep recovery for deactivation distinct. Complete lifecycle, Catalog and Sales integration, optional connected demo data and the original ViteDash pages in sequence.

## December 20 · Privacy through the connected demo

The owner requested Step 07, remaining account lifecycle, Catalog and Sales integration and database-backed ViteDash examples. [Step 07](../../db/iam/privacy.md) is in the normal development database for final database approval. After approval start with human-only recovery, export and lifecycle APIs, verified mail and the maintenance worker. Finish the Catalog and Sales contracts and test before dashboard integration. Keep the optional connected demo seed review separate before the original pages consume the data.

## December 20 · Copy service

Match the monorepo's on-demand copy profile, PostgreSQL client tools and YES=1 setting. The owner requests a data refresh explicitly. For routine verification use CHECK=1 to roll back. Test the job from both Compose roots.

## December 20 · Normal development workflow

Step 06 approved. Use the regular Compose services and the existing development database for tests and reviews. The optional db-copy job reads live test data into dev. No new QA databases, alternate ports, live test writes or Git commits. Earlier isolated test instructions are historical. The next feature stage remains subject to assignment.

## December 20 · Step 06 integration

The owner approved the subscription database and requested its API and dashboard together ahead of Step 07. Verify the API in Docker first. Adapt the existing Pricing page, connect monthly and annual checkout, manual settlement and complimentary grants, cancellation and scoped Catalog CSV. Keep unrelated Sales, privacy and demo stages in the sequence below.

## Current sequence

Follow the local handoff and AGENTS.md. Each SQL stage needs a Docker run on the configured dev database, an adjacent example with inline expected results and an owner review in pgAdmin before further implementation. Keep database integrity here and request authorization in access.py. Stage 5 includes the approved development-only generic write router. Live generic tools are read-only. Use ACCESS_MODE=enforce in production. Report is an operator-controlled development option.

* **02 · 5A** Split person and group states. Require handover for other active direct or inherited members. Archive solo groups, restore only lifecycle archives, retain memberships and grants, revoke personal keys permanently. Allow deactivation, recovery, explicit deletion request and cancellation with 30 days from the request. Separate suspension from self-service recovery. Keep recovery cancellation in the status trigger. Select fields explicitly per audit trigger, omit preference changes, and protect history against direct and generic writes. [Audit review](audit-review.md). Validate the timezone only on insert or a change to that field. Reserve `deleted` for people. Store the request timestamp alone, calculate the 720-hour deadline in `iam.account_state`, and use `status_changed_at` for completed deletion.
* **03–04 · 5B** Preserve Watch and TV, platform and group scopes, stable keys, exact/base/default whole-row translations and same-owner links. The 19 Catalog types include products, contacts, conversations and projects. Only items demonstrate auditing. Sales owns orders and invoices.
* **05 · 5C** Implement the [approved Sales design](sales-design.md) after IAM and Catalog. Check immutable price and document versions, commercial ownership, invoice allocation and partial manual payments. Review all three schemas together in pgAdmin before Step 06. Simulation belongs only in optional demos. Use insert-only transactions for orders, allocations and document versions. Keep receipt locking in SQL. Stage 6 owns request validation, authorization, workflow and rendering. [Revised review](sales-simplification-review.md).
* **06 · 5D** Store permanent feature bits 0–62 in sales.features and independent masks on subscription plans. Free by default. Personal covers an individual. Company covers active direct and inherited members in the subscribed group only. Resolve indexed active dates once per scope per request. Require read and catalog_csv_export for built-in CSV. Personal keys retain their own limits, group keys use target Company only. Only authenticated Platform Team Managers can confirm payments or grant audited, expiring complimentary plans with reasons. Test generic reads and key restrictions in enforcement mode. Never place paid bits in IAM roles or grants. [Database contract](../../db/sales/subscriptions.md) · [Verification](subscription-review.md). Periods are finite and non-overlapping per beneficiary. Paid periods require a settled invoice line.
* **07 · 5E** Define the platform account export and erasure contract. Preserve historical individual and group UUIDs and retain locale and time zone. Empty all three name fields and email with empty strings, clear verification and the request timestamp, and remove authentication links and credentials. Integrate the terminal transition with the authorized erasure transaction. Keep direct status edits and recovery blocked. Prevent reattachment of erased identities. Recheck the request, deadline, handover and cancellation under lock. Define configurable retention before production and a scoped, authorized procedure for removing identifying content from previous audit events without copying it back into the log. Treat stable references as linkable history. Document restore and backup considerations. Each adopting business supplies its own customer-data relationships, retention decisions and cleanup rules. The template supplies one worked integration example. Never discover customer records by matching names, email addresses or the actor who wrote a row.
* **08–11 · 6** Human-only /api/users/me lifecycle actions, JSON download and verified email, suspension and restoration, no administrator hard delete or silent reprovisioning. Recovery precedes onboarding. SMTP stays server-side, Docker mail catcher for development. Require final email acceptance, record retries, lock and recheck before erasing per person at 00:30 Europe/Berlin in cron_job.py. Implement Catalog, Sales, subscriptions, monthly/yearly renewal and cancellation. Verify REST, generic access, selected MCP, keys and cross-group denials before UI approval. Provide a restricted backend operation for authorized cleanup of explicitly selected business records and, when requested and permitted, related audit information. Use a developer-registered handler for each supported domain. No arbitrary table or SQL inputs, blanket audit deletion or automatic customer deletion on account closure. Test scope, denial and preservation of unrelated records.
* **16–17 · 8** Separate optional demo migration. Seed 12 people, five companies, 16 visible and two historical products, three subscription products, six recent and five historical orders, five invoices, 13 projects, ten board tasks, six conversations, 21 messages and remaining original datasets with linked records and relative dates. Preserve original historical aggregates without double counting changes.
* **22–23 · 10** Use existing Auth0 accounts with their normal IAM permissions. Preserve memberships and lifecycle state. Follow the [shared demo contract](../demo.md) for stale writes, locked manual and daily restoration and installation.
* **24–26** Document extension, setup, expired-code recovery, feature checks and deployment. Verify both Compose launchers, isolated initialization, seed, restore, permissions and fresh-clone integration.

The active template consists of the root Python modules, `routers/`, and SQL under `db/`. The ignored proposal folder is reference material. Keep API changes, documentation and verification in this repository so it can be used as a standalone checkout or as a platform submodule.

## Docker workflow

- Build from the repository root with `build: .`. Keep Python dependencies and tooling inside the image. Include all of `routers/` and update `.dockerignore` for new runtime inputs outside the existing allowlist.
- Use a reachable PostgreSQL/PostGIS server and the external `zolverz` Docker network. The platform stack provides `postgres-db:5432` by default.
- Configure PostgreSQL through separate host, port, and login fields. Explicit connection URLs remain supported and take precedence. Pass administrator credentials only to database jobs.
- Run `docker compose run --build --rm -e APP_ENV=development db-init` to initialize or reload the development schemas. The schema SQL recreates application tables and deletes their existing data. Run `docker compose run --rm -e APP_ENV=live db-init` to initialize an empty live target. Maintain initial SQL files in the single ordered `SCHEMA_FILES` list. Each schema ends with its own database privileges using `{{APP_ROLE}}`. The initializer quotes the login and substitutes the identifier. Versioned migrations and full application acceptance remain separate work.
- Run the existing `db-seed` job on demand in development. Changes to seed data or the loader require a separate assignment.
- Keep the `api-dev` host mapping at `3003:8000`. Run `api-debug` in the foreground with `docker compose run --build --rm --service-ports api-debug` for VS Code attachment to development. Its debugging and HTTP ports are bound to loopback. Detached debugging remains available for longer sessions.

## Verification

Pair each new feature schema with adjacent SQL examples. Run the example directly in PostgreSQL after `db-init` and review the result with the owner before backend work begins.

Use the connected development login for examples. Use recognizable records and show stored rows before cascade or deletion checks so reviewers can inspect the sample and choose whether to commit it. For operations scoped to one record, show what happens to a second record as well.

Use the immutable IAM default language for source labels. Translation lookups skip the translation table for default or omitted language requests.

Keep bootstrap SQL scoped to the current schema objects. Use versioned migrations for changes to deployed databases and removal of superseded objects.

Follow the [schema declaration order](../../db/README.md#order-the-schema-file). Keep shared SQL and backend functions with their database feature. Reserve the final section for functions called only by the backend or standalone examples.

The catalog contains group-owned items and platform-wide typed elements with localized names, descriptions and JSON objects. The API registers seven operations per entity for REST and MCP and applies the matching scopes to generic reads. Retired routers, domain SQL and the evidence scheduler job have been removed from the template. Both IAM group-creation paths create groups without geography. The optional development seed loads IAM people and group relationships followed by catalog fixtures in one transaction. Verify REST and MCP with both person and API-key callers, including denied cross-group item requests and denied platform-wide element requests. [Catalog backend contract](../../db/catalog/README.md)

The db-init baseline is IAM followed by catalog. PostgreSQL enforces relational integrity and records audits for items and elements. Translation rows use timestamp tracking. The backend enforces request authorization using IAM permission calculations. The [database guide](../../db/README.md) explains how to register and verify new features and obtain database approval before implementing access rules, routes and MCP operations. Frontend integration remains a separate assignment.

Platform elements require stable unique keys on creation. Reuse shared translation request models and use the table-rule registry for generic read policies. Keep direct ownership checks in the access layer and perform scope-sensitive writes in the same transaction as the owner lookup. [Backend extension guide](../backend.md)

Run build and Compose checks inside Docker. Run all tests against the configured dev database. Verify the development and live database mapping, database-backed health, and a breakpoint through the bind-mounted debug source. Record exact commands and observed results in the [API handoff](FOLLOW_UP.md). [Operator commands](../../README.md)
