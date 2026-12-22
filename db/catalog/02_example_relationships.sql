-- Catalog ownership and relationships · Steps 03–04
-- Use your development login in one pgAdmin Query Tool. Run each numbered
-- section to see the grids. The whole script asserts the results and rolls back.
BEGIN;

-- 1. One manager, two shops. The customers below never receive a login.
CREATE TEMP TABLE shops ON COMMIT DROP AS
SELECT uuidv7() AS manager, uuidv7() AS west, uuidv7() AS east,
       CASE WHEN iam.default_language() = 'es' THEN 'de' ELSE 'es' END AS lang;
INSERT INTO iam.individuals (id, display_name, email)
SELECT manager, 'Jo Morgan', manager || '@example.test' FROM shops;
SELECT set_config('iam.actor_id', manager::text, true) FROM shops;
INSERT INTO iam.groups (id, name, main_manager_id)
SELECT west, 'West Shop', manager FROM shops
UNION ALL SELECT east, 'East Shop', manager FROM shops;

-- Give the sample rows short handles so every check uses real UUIDs, even
-- if a developer keeps a previous run. Platform keys get a unique suffix.
CREATE TEMP TABLE sample ON COMMIT DROP AS
SELECT uuidv7() AS id, v.*
FROM (VALUES
    ('buyer',     'contacts',      'person',  'Olivia Chen'),
    ('company',   'contacts',      'company', 'Acme Studio'),
    ('launch',    'projects',      NULL,      'Store launch'),
    ('packing',   'tasks',         NULL,      'Pack watches'),
    ('opening',   'events',        NULL,      'Opening day'),
    ('media',     'folders',       NULL,      'Press kit'),
    ('poster',    'files',         NULL,      'Poster.pdf'),
    ('chat',      'conversations', NULL,      'Launch team'),
    ('message',   'messages',      NULL,      'Shipment ready'),
    ('reply',     'messages',      NULL,      'Thank you'),
    ('support',   'conversations', NULL,      'Store support'),
    ('east',      'contacts',      'person',  'Sam Patel'),
    ('global_p',  'projects',      NULL,      'Template'),
    ('global_t',  'tasks',         NULL,      'Read guide')
) AS v(handle, kind, contact, label);
ALTER TABLE sample ADD PRIMARY KEY (handle);

INSERT INTO catalog.elements (id, group_id, key, type, contact_kind, name, description, data)
SELECT s.id,
       CASE WHEN handle = 'east' THEN east WHEN handle NOT IN ('global_p','global_t') THEN west END,
       CASE WHEN handle = 'east' THEN 'buyer'
            WHEN handle IN ('global_p','global_t') THEN handle || '_' || replace(s.id::text, '-', '')
            ELSE handle END,
       kind::catalog.element_type, contact::catalog.contact_kind, label,
       CASE WHEN handle = 'launch' THEN 'New store' END,
       CASE WHEN handle = 'launch' THEN '{"phase":"packing"}'::jsonb ELSE '{}'::jsonb END
FROM sample s CROSS JOIN shops;

SELECT g.name AS shop, e.key, e.name, e.contact_kind, i.id IS NOT NULL AS has_login
FROM catalog.elements e JOIN sample s ON s.id = e.id
JOIN iam.groups g ON g.id = e.group_id LEFT JOIN iam.individuals i ON i.id = e.id
WHERE e.type = 'contacts' ORDER BY shop, e.key;
-- Result:
-- | shop      | key     | name        | contact_kind | has_login |
-- |-----------+---------+-------------+--------------+-----------|
-- | East Shop | buyer   | Sam Patel   | person       | f         |
-- | West Shop | buyer   | Olivia Chen | person       | f         |
-- | West Shop | company | Acme Studio | company      | f         |

-- 2. Supply only the two IDs and a relation. The trigger fills in the owner and types.
INSERT INTO catalog.element_links (source_id, relation, target_id)
SELECT a.id, edge.relation::catalog.relation_type, b.id
FROM (VALUES
    ('buyer',   'works_for',       'company'),
    ('buyer',   'participates_in', 'launch'),
    ('launch',  'has_task',        'packing'),
    ('packing', 'assigned_to',     'buyer'),
    ('launch',  'has_event',       'opening'),
    ('launch',  'has_folder',      'media'),
    ('poster',  'stored_in',       'media'),
    ('chat',    'has_participant', 'buyer'),
    ('message', 'in_conversation', 'chat'),
    ('message', 'sent_by',         'buyer'),
    ('reply',   'in_conversation', 'chat'),
    ('support', 'has_participant', 'buyer'),
    ('global_p','has_task',        'global_t')
) AS edge(src, relation, dst)
JOIN sample a ON a.handle = edge.src JOIN sample b ON b.handle = edge.dst;

SELECT coalesce(g.name, 'Platform') AS owner, a.name AS source, l.relation, b.name AS target
FROM catalog.element_links l JOIN sample s ON s.id = l.source_id
JOIN catalog.elements a ON a.id = l.source_id JOIN catalog.elements b ON b.id = l.target_id
LEFT JOIN iam.groups g ON g.id = l.group_id
ORDER BY owner, l.relation, a.name;
-- Result:
-- | owner     | source         | relation        | target        |
-- |-----------+----------------+-----------------+---------------|
-- | Platform  | Template       | has_task        | Read guide    |
-- | West Shop | Olivia Chen    | works_for       | Acme Studio   |
-- | West Shop | Olivia Chen    | participates_in | Store launch  |
-- | West Shop | Store launch   | has_task        | Pack watches  |
-- | West Shop | Pack watches   | assigned_to     | Olivia Chen   |
-- | West Shop | Store launch   | has_event       | Opening day   |
-- | West Shop | Store launch   | has_folder      | Press kit     |
-- | West Shop | Poster.pdf     | stored_in       | Press kit     |
-- | West Shop | Launch team    | has_participant | Olivia Chen   |
-- | West Shop | Store support  | has_participant | Olivia Chen   |
-- | West Shop | Shipment ready | in_conversation | Launch team   |
-- | West Shop | Thank you      | in_conversation | Launch team   |
-- | West Shop | Shipment ready | sent_by         | Olivia Chen   |
-- Two messages share Launch team. Each message can belong to only one conversation.

-- 3. The translation belongs to the project. Its empty object and NULL are intentional.
INSERT INTO catalog.element_translations (element_id, lang, name)
SELECT id, lang, CASE WHEN lang = 'es' THEN 'Apertura' ELSE 'Eröffnung' END
FROM sample CROSS JOIN shops WHERE handle = 'launch';
SELECT r.request, x.lang, x.name, x.description, x.data
FROM sample CROSS JOIN shops
CROSS JOIN LATERAL (VALUES (1, NULL::text), (2, lang || CASE lang WHEN 'de' THEN '-AT' ELSE '-MX' END)) r(seq, request)
CROSS JOIN LATERAL catalog.element_label(id, r.request) x
WHERE handle = 'launch' ORDER BY r.seq;
-- Result:
-- | request | lang | name         | description | data                 |
-- |---------+------+--------------+-------------+----------------------|
-- | NULL    | en   | Store launch | New store   | {"phase": "packing"} |
-- | es-MX   | es   | Apertura     | NULL        | {}                   |

SELECT count(*) AS element_events FROM iam.audit_events a JOIN shops ON a.actor_id = manager
WHERE a.action LIKE 'element%';
-- Result:
-- | element_events |
-- |----------------|
-- |              0 |

-- Inspection point. To keep these rows in development, stop here and run COMMIT.
-- To check the constraints and see what deletion does, continue through ROLLBACK.

-- 4. Each rejected change prints a notice. Unexpected success stops the example.
DO $$
DECLARE
    w uuid := (SELECT west FROM shops);
    p uuid := (SELECT id FROM sample WHERE handle = 'launch');
    test record;
BEGIN
    IF (SELECT count(*) FROM catalog.element_links WHERE group_id = w) <> 12
       OR (SELECT count(*) FROM catalog.element_links l JOIN sample s ON s.id = l.source_id
           WHERE l.group_id IS NULL) <> 1
       OR EXISTS (SELECT FROM catalog.element_links l JOIN sample s ON s.id = l.source_id
                  JOIN catalog.elements e ON e.id = l.source_id
                  WHERE e.group_id IS DISTINCT FROM l.group_id)
       OR EXISTS (SELECT FROM iam.individuals i JOIN sample s ON i.id = s.id)
       OR NOT EXISTS (SELECT FROM shops q CROSS JOIN LATERAL catalog.element_label(p, q.lang || CASE q.lang WHEN 'de' THEN '-AT' ELSE '-MX' END) x
                      WHERE x.lang = q.lang AND x.description IS NULL AND x.data = '{}'::jsonb) THEN
        RAISE EXCEPTION 'Unexpected links, contacts, audit attribution or translation';
    END IF;
    FOR test IN
        SELECT cases.*, a.id AS src_id, b.id AS dst_id
        FROM (VALUES
            ('cross-group',    'packing', 'assigned_to', 'east',     '23514'),
            ('mixed owners',   'global_p','has_task',    'packing',  '23514'),
            ('self link',      'launch',  'has_task',    'launch',   '23514'),
            ('wrong types',    'packing', 'has_task',    'launch',   '23514'),
            ('wrong kind',     'company', 'works_for',   'buyer',    '23514'),
            ('no kind',        'packing', 'assigned_to', 'opening',  '23514'),
            ('duplicate',      'launch',  'has_task',    'packing',  '23505'),
            ('second chat',    'message', 'in_conversation', 'support', '23505'),
            ('missing target', 'packing', 'assigned_to', 'missing',  '23503'),
            ('unknown link',   'packing', 'other',       'buyer',    '22P02')
        ) AS cases(reason, src, rel, dst, expected_state)
        JOIN sample a ON a.handle = cases.src LEFT JOIN sample b ON b.handle = cases.dst
    LOOP
        BEGIN
            INSERT INTO catalog.element_links (source_id, relation, target_id)
            VALUES (test.src_id, test.rel::catalog.relation_type, coalesce(test.dst_id, uuidv7()));
            RAISE EXCEPTION 'Unexpected success: %', test.reason;
        EXCEPTION WHEN check_violation OR unique_violation OR foreign_key_violation OR invalid_text_representation THEN
            IF SQLSTATE <> test.expected_state THEN RAISE; END IF;
            RAISE NOTICE 'Expected rejection: % (%)', test.reason, SQLSTATE;
        END;
    END LOOP;

    BEGIN
        INSERT INTO catalog.elements (group_id, key, type, name) VALUES (w, 'buyer', 'tasks', 'Duplicate');
        RAISE EXCEPTION 'Duplicate key accepted within West Shop';
    EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'Expected rejection: duplicate key in one scope';
    END;
    BEGIN
        INSERT INTO catalog.elements (group_id, key, type, name) VALUES (w, 'guest', 'contacts', 'Guest');
        RAISE EXCEPTION 'Contact without kind accepted';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: missing contact kind';
    END;
    BEGIN
        INSERT INTO catalog.elements (group_id, key, type, name, contact_kind)
        VALUES (w, 'delivery', 'tasks', 'Deliver', 'person');
        RAISE EXCEPTION 'Contact kind accepted on a task';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: kind on a non-contact';
    END;
    BEGIN
        UPDATE catalog.elements SET contact_kind = 'company' WHERE group_id = w AND key = 'buyer';
        RAISE EXCEPTION 'Changed contact kind';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: changed person into company';
    END;
    BEGIN
        UPDATE catalog.elements SET group_id = NULL WHERE id = p;
        RAISE EXCEPTION 'Moved group project to platform';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: changed owner';
    END;
    BEGIN
        UPDATE catalog.elements SET type = 'tasks' WHERE id = p;
        RAISE EXCEPTION 'Changed linked project type';
    EXCEPTION WHEN foreign_key_violation THEN RAISE NOTICE 'Expected rejection: changed linked type';
    END;
    BEGIN
        UPDATE catalog.element_links SET group_id = NULL WHERE source_id = p;
        RAISE EXCEPTION 'Edited link in place';
    EXCEPTION WHEN check_violation THEN RAISE NOTICE 'Expected rejection: edited link';
    END;
END $$;

-- 5. Delete just the project. Its four links and translation disappear.
-- Its participants, tasks, event and folder are independent elements.
DELETE FROM catalog.elements WHERE id = (SELECT id FROM sample WHERE handle = 'launch');
SELECT coalesce(g.name, 'Platform') AS owner, count(DISTINCT e.id) AS elements,
       count(l.source_id) AS links
FROM sample s JOIN catalog.elements e ON e.id = s.id
LEFT JOIN iam.groups g ON g.id = e.group_id
LEFT JOIN catalog.element_links l ON l.source_id = e.id
GROUP BY g.name ORDER BY owner;
-- Result:
-- | owner     | elements | links |
-- |-----------+----------+-------|
-- | East Shop |        1 |     0 |
-- | Platform  |        2 |     1 |
-- | West Shop |       10 |     8 |

DO $$
DECLARE
    p uuid := (SELECT id FROM sample WHERE handle = 'launch');
BEGIN
    IF EXISTS (SELECT FROM catalog.element_translations WHERE element_id = p)
       OR EXISTS (SELECT FROM catalog.element_links WHERE source_id = p OR target_id = p)
       OR (SELECT count(*) FROM catalog.elements e JOIN sample s ON e.id = s.id) <> 13
       OR (SELECT count(*) FROM catalog.element_links l JOIN sample s ON l.source_id = s.id) <> 9
       OR EXISTS (SELECT FROM iam.audit_events a JOIN shops ON a.actor_id = manager
                  WHERE a.action LIKE 'element%') THEN
        RAISE EXCEPTION 'Unexpected cascade or audit events';
    END IF;
    RAISE NOTICE 'Catalog ownership, relationships, localization and deletion checks passed';
END $$;
ROLLBACK;
