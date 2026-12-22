# Development fixtures

For a shared installation use [demo-install and the restore worker](../../docs/demo.md). The basic seed below works independently and preserves edits.

The seed includes one example per catalog element type. The project and task also have translated data. To check for missing types in the development database, run the following query after seeding. Expect zero rows.

```sql
SELECT unnest(enum_range(NULL::catalog.element_type))
EXCEPT
SELECT type FROM catalog.elements;
```

Run this from the initialized API checkout or the platform checkout with PostgreSQL running.

```sh
docker compose run --build --rm db-seed
```

The job requires `APP_ENV=development` and uses the API runtime login. Normal Compose startup skips it. Development `db-init` rebuilds the schemas, so use the seed command alone to add samples to an existing development database.

## What to inspect in pgAdmin

Open the Query Tool for `PG_DATABASE` plus `dev` (normally `zolverz_apidev`). Inés Vidal manages Northline Repair Co-op. Lukas Weber manages its Berlin Workshop. Maya Reed edits workshop content and inherits a member role in the co-op. Their addresses under `northline.example` are fixture data. Signing in still requires an identity from your configured provider.

```sql
SELECT g.name AS owning_group, i.name, t.lang, t.name AS translation
FROM catalog.items i
JOIN iam.groups g ON g.id = i.group_id
JOIN catalog.item_translations t ON t.item_id = i.id
WHERE i.id IN (md5('demo.watch')::uuid, md5('demo.tv')::uuid)
ORDER BY g.name, t.lang;
```

With the template default of English, expect four rows. The workshop owns the TV and the co-op owns the watch. Each has a German and a Spanish name.

```sql
SELECT e.key, requested.lang AS requested_language, label.*
FROM catalog.elements e
CROSS JOIN (VALUES ('de-AT'), ('es'), ('fr')) AS requested(lang)
CROSS JOIN LATERAL catalog.element_label(e.id, requested.lang) AS label
WHERE e.key IN ('demo_screen_project', 'demo_watch_test')
ORDER BY e.key, requested.lang;
```

For the project, German resolves to the German repair text and French falls back to the English row with its `phase` field. The Spanish task returns its own empty object. Each result gets its name, description and JSON from one row.

## Extending the fixtures

Edit [01_iam.sql](01_iam.sql) for people, groups and direct memberships. IAM triggers create main-manager and inherited memberships. Edit [02_catalog.sql](02_catalog.sql) for group-owned items, shared elements and their translations. English is the base text in these fixtures. If you change the platform default, supply base text in that language and add any English translations you need.

Use a distinct stable fixture ID for each new record. Add parent rows before dependents and use explicit conflict targets to preserve local edits on rerun. Missing fixture rows are inserted again. Register additional SQL files in dependency order in `SEED_FILES` in [db_seed.py](../../db_seed.py). The loader runs them in a single transaction. A failure rolls back the entire run.

## Optional ViteDash Studio

Run these commands from the platform root or API root after development initialization. The first rehearses the import and rolls back. The second keeps the data.

```sh
docker compose run --build --rm -e CHECK=1 db-seed db_vitedash.py
docker compose run --rm db-seed db_vitedash.py
```

This separate installer checks both the environment and database name. Neither startup nor ordinary seeding runs it. It adds a shared fictional workspace and three Platform subscription offers. It never gives a visitor access. Grant membership through IAM. The version 1 to 2 update adds missing contributions, analytics, pricing and settings once. Existing Studio data stays in place on subsequent runs. If sample counts have changed, the verification can report differences. This command does not reset edits.

Open [03_example_vitedash.sql](03_example_vitedash.sql) in pgAdmin against development. Follow ORD-1048 from Ava Martinez to price and order document, then compare the five invoice balances. The sample installer uses the [ViteDash snapshot](vitedash.json) from b7e74bb, distributed under the [original license](VITEDASH-LICENSE.txt). Each Catalog record has a dataset, position and value. Use links for relationships and Sales for current products, prices, orders, frozen documents and payments. The sample people and companies are contacts. They have no login.
