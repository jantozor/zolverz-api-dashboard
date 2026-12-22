-- CATALOG EXAMPLES
-- See 02_example_relationships.sql for group elements, contacts and links.
-- Run in pgAdmin Query Tool after db-init with your development database login.
-- Running the whole file checks the catalog and rolls back all changes.
-- To keep the sample, run from BEGIN through the stored rows at the end of section 2,
-- then run COMMIT instead of continuing to the deletion example. Use ROLLBACK to discard it.
BEGIN;

-- 1. Stock a digital watch and a smart TV in the same group's catalog.
WITH created AS (
    INSERT INTO iam.individuals(display_name,email) VALUES ('Manager','catalog-example@example.test') RETURNING id
)
SELECT set_config('qa.actor', id::text, true) FROM created;
WITH created AS (
    INSERT INTO iam.groups(name,main_manager_id) VALUES ('Electronics Shop', current_setting('qa.actor')::uuid) RETURNING id
)
SELECT set_config('qa.grp', id::text, true) FROM created;
WITH created AS (
    INSERT INTO iam.groups(name,main_manager_id) VALUES ('Other group', current_setting('qa.actor')::uuid) RETURNING id
)
SELECT set_config('qa.other_grp', id::text, true) FROM created;
SELECT set_config('iam.actor_id', current_setting('qa.actor'), true);
WITH created AS (
    INSERT INTO catalog.items(group_id,name,updated_at)
    VALUES (current_setting('qa.grp')::uuid, 'Digital Watch', '2000-01-01') RETURNING id
)
SELECT set_config('qa.item_id', id::text, true) FROM created;
WITH created AS (
    INSERT INTO catalog.items(group_id,name)
    VALUES (current_setting('qa.grp')::uuid, 'Smart TV') RETURNING id
)
SELECT set_config('qa.tv_id', id::text, true) FROM created;
-- Keep the example runnable if a downstream template chooses Spanish as its default.
SELECT set_config('qa.translation_lang',
    CASE WHEN split_part(iam.default_language(), '-', 1) = 'es' THEN 'fr' ELSE 'es' END, true);
INSERT INTO catalog.item_translations(item_id,group_id,lang,name,updated_at)
SELECT current_setting(sample.item_setting)::uuid, current_setting('qa.grp')::uuid,
       current_setting('qa.translation_lang') || sample.suffix,
       CASE current_setting('qa.translation_lang') WHEN 'es' THEN sample.es_name ELSE sample.fr_name END,
       '2000-01-01'::timestamptz
FROM (VALUES ('qa.item_id', '', 'Reloj', 'Montre'),
             ('qa.item_id', '-MX', 'Reloj digital de pulsera', 'Montre-bracelet numerique'),
             ('qa.tv_id', '', 'Televisor inteligente', 'Televiseur intelligent'))
     AS sample(item_setting, suffix, es_name, fr_name);
UPDATE catalog.item_translations
SET name=CASE current_setting('qa.translation_lang') WHEN 'es' THEN 'Reloj digital' ELSE 'Montre numerique' END
WHERE item_id=current_setting('qa.item_id')::uuid AND lang=current_setting('qa.translation_lang');

-- Add a platform-wide article and task with different typed and localized data.
DO $sample$
DECLARE
    sample_lang text := current_setting('qa.translation_lang');
    article_id uuid;
    task_id uuid;
BEGIN
    INSERT INTO catalog.elements (key, type, name, description, data, updated_at)
    VALUES ('repair_article', 'articles', 'Watch care', 'Watch battery replacement',
            '{"minutes": 25}', '2000-01-01')
    RETURNING id INTO article_id;

    INSERT INTO catalog.elements (key, type, name, description)
    VALUES ('pack_tv', 'tasks', 'Pack TV', 'Protect the screen before shipping')
    RETURNING id INTO task_id;

    INSERT INTO catalog.element_translations (element_id, lang, name, description, data, updated_at)
    VALUES (article_id, sample_lang, 'Cuidado del reloj', 'Cambio de pila',
            '{"topic": "pilas"}', '2000-01-01'),
           (article_id, sample_lang || '-MX', 'Guía del reloj', NULL, '{}', '2000-01-01');

    INSERT INTO catalog.element_translations (element_id, lang, name)
    VALUES (task_id, sample_lang, 'Embalar televisor');

    PERFORM set_config('qa.article_id', article_id::text, true);
    PERFORM set_config('qa.task_id', task_id::text, true);
END $sample$;

-- 2. Inspect the stored item and element rows with their translations.
SELECT i.name AS item_name, iam.default_language() AS item_language,
       tr.lang AS translation_language, tr.name AS translated_name
FROM catalog.items i
JOIN catalog.item_translations tr ON tr.item_id = i.id AND tr.group_id = i.group_id
WHERE i.id IN (current_setting('qa.item_id')::uuid, current_setting('qa.tv_id')::uuid)
ORDER BY i.name, tr.lang;
-- Result with the template default:
-- | item_name     | item_language | translation_language | translated_name         |
-- |---------------|---------------|----------------------|-------------------------|
-- | Digital Watch | en            | es                   | Reloj digital           |
-- | Digital Watch | en            | es-MX                | Reloj digital de pulsera |
-- | Smart TV      | en            | es                   | Televisor inteligente   |

SELECT e.key, e.type, e.name, e.description, e.data, t.lang,
       t.name AS translated_name, t.description AS translated_description, t.data AS translated_data
FROM catalog.elements e
JOIN catalog.element_translations t ON t.element_id = e.id
WHERE e.id IN (current_setting('qa.article_id')::uuid, current_setting('qa.task_id')::uuid)
ORDER BY e.key DESC, t.lang;
-- Result with the template default (NULL cells appear blank in psql):
-- | key            | type     | name           | description                       | data           | lang  | translated_name       | translated_description | translated_data              |
-- |----------------|----------|----------------|-----------------------------------|----------------|-------|-----------------------|------------------------|------------------------------|
-- | repair_article | articles | Watch care | Watch battery replacement         | {"minutes": 25} | es    | Cuidado del reloj | Cambio de pila         | {"topic": "pilas"} |
-- | repair_article | articles | Watch care | Watch battery replacement         | {"minutes": 25} | es-MX | Guía del reloj   | NULL                   | {}                           |
-- | pack_tv        | tasks    | Pack TV        | Protect the screen before shipping | {}             | es    | Embalar televisor     | NULL                   | {}                           |

-- 3. Compare exact language, base language and the platform default.
SELECT requested.lang AS requested_language, label.*
FROM (VALUES (1, current_setting('qa.translation_lang') || '-MX'),
             (2, current_setting('qa.translation_lang') || '-AR'),
             (3, 'de'), (4, iam.default_language())) AS requested(position, lang)
CROSS JOIN LATERAL catalog.item_label(current_setting('qa.item_id')::uuid, requested.lang) label
ORDER BY requested.position;
-- Result with the template default:
-- | requested_language | lang  | name                     |
-- |--------------------|-------|--------------------------|
-- | es-MX              | es-MX | Reloj digital de pulsera  |
-- | es-AR              | es    | Reloj digital            |
-- | de                 | en    | Digital Watch            |
-- | en                 | en    | Digital Watch            |

DO $check$
DECLARE
    item uuid := current_setting('qa.item_id')::uuid;
    sample_lang text := current_setting('qa.translation_lang');
BEGIN
    IF (SELECT lang FROM catalog.item_label(item, sample_lang || '-MX')) IS DISTINCT FROM sample_lang || '-MX'
       OR (SELECT lang FROM catalog.item_label(item, sample_lang || '-AR')) IS DISTINCT FROM sample_lang
       OR (SELECT lang FROM catalog.item_label(item,'de')) IS DISTINCT FROM iam.default_language() THEN
        RAISE EXCEPTION 'incorrect translated name or fallback';
    END IF;
END $check$;
-- 4. Check rejected writes and translation timestamps.
-- Expected: wrong group raises foreign_key_violation.
-- Expected: duplicate item/language raises unique_violation.
-- Expected: duplicating the base language in translations raises check_violation.
-- These errors are caught so the example can continue.
DO $check$
BEGIN
    BEGIN
        INSERT INTO catalog.item_translations(item_id,group_id,lang,name)
        VALUES (current_setting('qa.item_id')::uuid, current_setting('qa.other_grp')::uuid,
                current_setting('qa.translation_lang') || '-AR', 'Wrong group');
        RAISE EXCEPTION 'mismatched item and group accepted';
    EXCEPTION WHEN foreign_key_violation THEN
        RAISE NOTICE 'Expected rejection: a watch translation cannot belong to another group';
    END;
    BEGIN
        INSERT INTO catalog.item_translations(item_id,group_id,lang,name)
        VALUES (current_setting('qa.item_id')::uuid, current_setting('qa.grp')::uuid,
                current_setting('qa.translation_lang'), 'Duplicate');
        RAISE EXCEPTION 'duplicate translation accepted';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'Expected rejection: the watch already has a translation in this language';
    END;
    BEGIN
        INSERT INTO catalog.item_translations(item_id,group_id,lang,name)
        VALUES (current_setting('qa.item_id')::uuid, current_setting('qa.grp')::uuid,
                iam.default_language(), 'Default belongs on the item');
        RAISE EXCEPTION 'default-language translation accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: the default-language name belongs on the watch';
    END;
    IF NOT EXISTS (
        SELECT FROM catalog.item_translations
        WHERE item_id=current_setting('qa.item_id')::uuid
          AND lang=current_setting('qa.translation_lang') AND updated_at=now()
    ) THEN
        RAISE EXCEPTION 'missing translation timestamp update';
    END IF;
END $check$;
UPDATE catalog.items SET name='Waterproof Digital Watch' WHERE id=current_setting('qa.item_id')::uuid;

SELECT 'Watch item' AS record, updated_at = now() AS timestamp_refreshed
FROM catalog.items WHERE id=current_setting('qa.item_id')::uuid
UNION ALL
SELECT 'Watch translation', updated_at = now()
FROM catalog.item_translations
WHERE item_id=current_setting('qa.item_id')::uuid AND lang=current_setting('qa.translation_lang')
ORDER BY record;
-- Result:
-- | record            | timestamp_refreshed |
-- |-------------------|---------------------|
-- | Watch item        | t                   |
-- | Watch translation | t                   |

DO $check$
BEGIN
    IF NOT EXISTS (SELECT FROM catalog.items WHERE id=current_setting('qa.item_id')::uuid
                   AND name='Waterproof Digital Watch' AND updated_at=now()) THEN
        RAISE EXCEPTION 'expected item name and timestamp update';
    END IF;
END $check$;
-- Reads work after clearing the audit actor.
SELECT set_config('iam.actor_id', '', true);
DO $check$
BEGIN
    IF NULLIF(current_setting('iam.actor_id', true), '') IS NOT NULL
       OR (SELECT lang FROM catalog.item_label(current_setting('qa.item_id')::uuid,
                  current_setting('qa.translation_lang'))) IS DISTINCT FROM current_setting('qa.translation_lang') THEN
        RAISE EXCEPTION 'runtime read without actor context failed';
    END IF;
END $check$;
-- Check the default and omitted language using the connected login.
DO $check$
DECLARE item uuid := current_setting('qa.item_id')::uuid;
BEGIN
    IF (SELECT name FROM catalog.item_label(item, iam.default_language())) IS DISTINCT FROM 'Waterproof Digital Watch'
       OR (SELECT lang FROM catalog.item_label(item, NULL)) IS DISTINCT FROM iam.default_language() THEN
        RAISE EXCEPTION 'default-language lookup failed';
    END IF;
END $check$;
SELECT set_config('iam.actor_id', current_setting('qa.actor'), true);
DELETE FROM catalog.items WHERE id=current_setting('qa.item_id')::uuid;

-- 5. Review the audit events and the result of the cascading delete.
-- Compare the stored UUID with our sample IDs. Names stay in the item table.
SELECT action,
       coalesce(details->'new'->>'id', details->'old'->>'id') = current_setting('qa.item_id') AS is_watch,
       actor_id = current_setting('qa.actor')::uuid AS expected_actor,
       group_id = current_setting('qa.grp')::uuid AS expected_group
FROM iam.audit_events
WHERE group_id = current_setting('qa.grp')::uuid
  AND (action LIKE 'items.%' OR action LIKE 'item_translations.%')
ORDER BY action, is_watch DESC;
-- Result:
-- | action       | is_watch | expected_actor | expected_group |
-- |--------------|----------|----------------|----------------|
-- | items.delete | t        | t              | t              |
-- | items.insert | t        | t              | t              |
-- | items.insert | f        | t              | t              |
-- | items.update | t        | t              | t              |

SELECT count(*) FILTER (WHERE item_id=current_setting('qa.item_id')::uuid) AS watch_translations,
       count(*) FILTER (WHERE item_id=current_setting('qa.tv_id')::uuid) AS tv_translations
FROM catalog.item_translations
WHERE item_id IN (current_setting('qa.item_id')::uuid, current_setting('qa.tv_id')::uuid);
-- Result:
-- | watch_translations | tv_translations |
-- |--------------------|-----------------|
-- | 0                  | 1               |

DO $check$
BEGIN
    IF (SELECT count(*) FROM iam.audit_events
        WHERE group_id=current_setting('qa.grp')::uuid
          AND actor_id=current_setting('qa.actor')::uuid
          AND action IN ('items.insert','items.update','items.delete')) <> 4
    THEN
        RAISE EXCEPTION 'missing item audit';
    END IF;
    IF EXISTS (SELECT FROM iam.audit_events WHERE group_id=current_setting('qa.grp')::uuid
               AND action LIKE 'item_translations.%')
       OR EXISTS (SELECT FROM catalog.item_translations WHERE item_id=current_setting('qa.item_id')::uuid)
       OR (SELECT count(*) FROM catalog.item_translations WHERE item_id=current_setting('qa.tv_id')::uuid) <> 1 THEN
        RAISE EXCEPTION 'unexpected translation audit or incorrect cascade';
    END IF;
END $check$;

-- 6. Resolve an article label. Each result gets its JSON and description from one row.
SELECT requested.lang AS requested_language, label.*
FROM (VALUES (1, current_setting('qa.translation_lang') || '-MX'),
             (2, current_setting('qa.translation_lang') || '-AR'),
             (3, 'de'), (4, NULL)) AS requested(position, lang)
CROSS JOIN LATERAL catalog.element_label(current_setting('qa.article_id')::uuid, requested.lang) label
ORDER BY requested.position;
-- Result with the template default:
-- | requested_language | lang  | name                  | description               | data                         |
-- |--------------------|-------|-----------------------|---------------------------|------------------------------|
-- | es-MX              | es-MX | Guía del reloj   | NULL                      | {}                           |
-- | es-AR              | es    | Cuidado del reloj | Cambio de pila            | {"topic": "pilas"} |
-- | de                 | en    | Watch care        | Watch battery replacement | {"minutes": 25}               |
-- | NULL               | en    | Watch care        | Watch battery replacement | {"minutes": 25}               |

-- 7. Check constraints, update triggers, audit attribution, and the scoped cascade.
DO $check$
DECLARE
    article_id uuid := current_setting('qa.article_id')::uuid;
    task_id uuid := current_setting('qa.task_id')::uuid;
    sample_lang text := current_setting('qa.translation_lang');
BEGIN
    IF NOT EXISTS (SELECT FROM catalog.element_label(article_id, sample_lang || '-MX')
                   WHERE lang = sample_lang || '-MX' AND name = 'Guía del reloj'
                     AND description IS NULL AND data = '{}')
       OR NOT EXISTS (SELECT FROM catalog.element_label(article_id, sample_lang || '-AR')
                      WHERE lang = sample_lang AND name = 'Cuidado del reloj'
                        AND description = 'Cambio de pila' AND data = '{"topic": "pilas"}')
       OR EXISTS (
           SELECT FROM (VALUES (NULL), ('de'), (iam.default_language())) AS requested(lang)
           WHERE NOT EXISTS (SELECT FROM catalog.element_label(article_id, requested.lang) label
                             WHERE label.lang = iam.default_language() AND label.name = 'Watch care'
                               AND label.description = 'Watch battery replacement' AND label.data = '{"minutes": 25}')
       )
       OR NOT EXISTS (SELECT FROM catalog.elements WHERE id = task_id AND data = '{}')
       OR NOT EXISTS (SELECT FROM catalog.element_translations WHERE element_id = task_id AND data = '{}') THEN
        RAISE EXCEPTION 'unexpected element JSON default or locale fallback';
    END IF;

    BEGIN
        INSERT INTO catalog.elements (key, type, name) VALUES ('invalid_type', 'receipts', 'Invalid type');
        RAISE EXCEPTION 'unknown element type accepted';
    EXCEPTION WHEN invalid_text_representation THEN
        RAISE NOTICE 'Expected rejection: receipts is outside catalog.element_type';
    END;
    BEGIN
        INSERT INTO catalog.elements (key, type, name) VALUES ('Invalid-key', 'tasks', 'Invalid key');
        RAISE EXCEPTION 'invalid element key accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: keys use lowercase letters, digits and underscores';
    END;
    BEGIN
        INSERT INTO catalog.elements (key, type, name) VALUES ('repair_article', 'tasks', 'Duplicate key');
        RAISE EXCEPTION 'duplicate element key accepted';
    EXCEPTION WHEN unique_violation THEN
        RAISE NOTICE 'Expected rejection: element keys are unique across types within one owner';
    END;
    BEGIN
        UPDATE catalog.elements SET key = 'renamed_article' WHERE id = article_id;
        RAISE EXCEPTION 'element key change accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: element keys cannot change after creation';
    END;
    BEGIN
        UPDATE catalog.elements SET data = '[]' WHERE id = article_id;
        RAISE EXCEPTION 'element array accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: element data must be a JSON object';
    END;
    BEGIN
        UPDATE catalog.element_translations SET data = 'null' WHERE element_id = article_id AND lang = sample_lang;
        RAISE EXCEPTION 'translation JSON null accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: translated data must be a JSON object';
    END;
    BEGIN
        INSERT INTO catalog.element_translations (element_id, lang, name)
        VALUES (uuidv7(), sample_lang || '-AR', 'Missing article');
        RAISE EXCEPTION 'orphan element translation accepted';
    EXCEPTION WHEN foreign_key_violation THEN
        RAISE NOTICE 'Expected rejection: a translation must reference an existing element';
    END;
    BEGIN
        INSERT INTO catalog.element_translations (element_id, lang, name)
        VALUES (article_id, iam.default_language(), 'Default belongs on the element');
        RAISE EXCEPTION 'default-language element translation accepted';
    EXCEPTION WHEN check_violation THEN
        RAISE NOTICE 'Expected rejection: default-language content belongs on the element';
    END;

    UPDATE catalog.elements SET data = '{"minutes": 30}' WHERE id = article_id;
    UPDATE catalog.element_translations SET data = '{"topic": "baterías"}'
    WHERE element_id = article_id AND lang = sample_lang;
    IF NOT EXISTS (SELECT FROM catalog.elements WHERE id = article_id AND updated_at = now())
       OR NOT EXISTS (SELECT FROM catalog.element_translations
                      WHERE element_id = article_id AND lang = sample_lang AND updated_at = now()) THEN
        RAISE EXCEPTION 'missing element or translation timestamp update';
    END IF;
END $check$;

SELECT e.updated_at = now() AS element_refreshed, t.updated_at = now() AS translation_refreshed
FROM catalog.elements e
JOIN catalog.element_translations t ON t.element_id = e.id
WHERE e.id = current_setting('qa.article_id')::uuid AND t.lang = current_setting('qa.translation_lang');
-- Result:
-- | element_refreshed | translation_refreshed |
-- |-------------------|-----------------------|
-- | t                 | t                     |

DELETE FROM catalog.elements WHERE id = current_setting('qa.article_id')::uuid;

SELECT count(*) FILTER (WHERE action = 'elements.insert') AS inserts,
       count(*) FILTER (WHERE action = 'elements.update') AS updates,
       count(*) FILTER (WHERE action = 'elements.delete') AS deletes
FROM iam.audit_events
WHERE group_id IS NULL AND actor_id = current_setting('qa.actor')::uuid;
-- Result:
-- | inserts | updates | deletes |
-- |---------|---------|---------|
-- | 0       | 0       | 0       |

SELECT count(*) FILTER (WHERE element_id = current_setting('qa.article_id')::uuid) AS article_translations,
       count(*) FILTER (WHERE element_id = current_setting('qa.task_id')::uuid) AS task_translations
FROM catalog.element_translations
WHERE element_id IN (current_setting('qa.article_id')::uuid, current_setting('qa.task_id')::uuid);
-- Result:
-- | article_translations | task_translations |
-- |----------------------|-------------------|
-- | 0                    | 1                 |

DO $check$
BEGIN
    IF EXISTS (SELECT FROM iam.audit_events
               WHERE actor_id = current_setting('qa.actor')::uuid AND action LIKE 'element%') THEN
        RAISE EXCEPTION 'Unexpected generic element audit';
    END IF;
    -- Only item IDs and ownership are stored. No copied name in either snapshot.
    IF EXISTS (
        SELECT FROM iam.audit_events a
        CROSS JOIN LATERAL jsonb_each(a.details) snapshot
        WHERE a.actor_id = current_setting('qa.actor')::uuid
          AND a.action LIKE 'items.%' AND snapshot.key IN ('old', 'new')
          AND snapshot.value <> 'null'::jsonb
          AND (snapshot.value ?| ARRAY['name', 'description', 'key', 'data']
               OR NOT (snapshot.value ? 'id'))
    ) THEN
        RAISE EXCEPTION 'Catalog audit stored private fields or lost a record ID';
    END IF;
    IF EXISTS (SELECT FROM catalog.element_translations WHERE element_id = current_setting('qa.article_id')::uuid)
       OR NOT EXISTS (SELECT FROM catalog.elements WHERE id = current_setting('qa.task_id')::uuid)
       OR NOT EXISTS (SELECT FROM catalog.element_translations WHERE element_id = current_setting('qa.task_id')::uuid) THEN
        RAISE EXCEPTION 'incorrect element cascade';
    END IF;
    RAISE NOTICE 'Catalog example passed: items, typed elements, localized data, integrity and audit verified';
END $check$;

ROLLBACK;
