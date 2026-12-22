-- Example extension. IAM is installed first and never references this schema.
CREATE SCHEMA IF NOT EXISTS catalog;

-- =====================================================================
-- DROP
-- =====================================================================

DROP TABLE IF EXISTS catalog.element_links;
DROP TABLE IF EXISTS catalog.element_translations;
-- Development reload recreates downstream Sales references after Catalog.
DROP TABLE IF EXISTS catalog.elements CASCADE;
DROP TABLE IF EXISTS catalog.item_translations;
DROP TABLE IF EXISTS catalog.items;

DROP TYPE IF EXISTS catalog.relation_type;
DROP TYPE IF EXISTS catalog.contact_kind;
DROP TYPE IF EXISTS catalog.element_type CASCADE;

DROP FUNCTION IF EXISTS catalog.tg_link_endpoints();

-- =====================================================================
-- TYPES
-- =====================================================================

CREATE TYPE catalog.element_type AS ENUM (
    'products', 'tasks', 'traffic', 'messages', 'mails', 'events',
    'folders', 'files', 'articles', 'content', 'component', 'page', 'skills',
    'badges', 'connections', 'notifications',
    'contacts', 'projects', 'conversations'
);

CREATE TYPE catalog.contact_kind AS ENUM ('person', 'company');

CREATE TYPE catalog.relation_type AS ENUM (
    'works_for', 'participates_in', 'has_task', 'assigned_to', 'has_event', 'has_folder',
    'stored_in', 'has_participant', 'in_conversation', 'sent_by'
);

-- =====================================================================
-- TABLES
-- =====================================================================

-- Items are group-owned. The unique index also supports group pagination.
CREATE TABLE catalog.items (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    group_id uuid NOT NULL REFERENCES iam.groups(id) ON DELETE RESTRICT,
    name varchar(200) NOT NULL CHECK (btrim(name) <> ''),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (group_id, id)
);

-- Keep the parent group on each translation for backend query scoping.
-- The composite foreign key enforces that it matches the item's group.
CREATE TABLE catalog.item_translations (
    item_id uuid NOT NULL,
    group_id uuid NOT NULL,
    lang varchar(10) NOT NULL CHECK (lang ~ '^[a-z]{2}(-[A-Z]{2})?$' AND lang <> iam.default_language()),
    name varchar(200) NOT NULL CHECK (btrim(name) <> ''),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (item_id, lang),
    FOREIGN KEY (group_id, item_id) REFERENCES catalog.items(group_id, id)
        ON DELETE CASCADE
);

-- Omit group_id for a platform element. A group can reuse another group's key.
-- A contact is a person or company in the Catalog and needs no IAM identity.
CREATE TABLE catalog.elements (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    group_id uuid REFERENCES iam.groups(id) ON DELETE RESTRICT,
    key varchar(100) NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]*$'),
    type catalog.element_type NOT NULL,
    contact_kind catalog.contact_kind,
    CHECK ((type = 'contacts') = (contact_kind IS NOT NULL)),
    UNIQUE NULLS NOT DISTINCT (group_id, key),
    UNIQUE (id, type),
    name varchar(200) NOT NULL CHECK (btrim(name) <> ''),
    description text,
    data jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(data) = 'object'),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX elements_group_id_idx ON catalog.elements (group_id, id);
CREATE INDEX elements_group_type_id_idx ON catalog.elements (group_id, type, id);

-- The parent ID alone determines ownership, including for platform translations.
CREATE TABLE catalog.element_translations (
    element_id uuid NOT NULL REFERENCES catalog.elements(id) ON DELETE CASCADE,
    lang varchar(10) NOT NULL CHECK (lang ~ '^[a-z]{2}(-[A-Z]{2})?$' AND lang <> iam.default_language()),
    name varchar(200) NOT NULL CHECK (btrim(name) <> ''),
    description text,
    data jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(data) = 'object'),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (element_id, lang)
);

-- Links are directed. Record both endpoint types so the foreign keys also
-- protect an existing link against a later or concurrent type change.
-- The caller supplies only source_id, relation and target_id.
CREATE TABLE catalog.element_links (
    source_id uuid NOT NULL,
    relation catalog.relation_type NOT NULL,
    target_id uuid NOT NULL,
    group_id uuid,
    source_type catalog.element_type NOT NULL,
    target_type catalog.element_type NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (source_id, relation, target_id),
    CHECK (source_id <> target_id),
    FOREIGN KEY (source_id, source_type) REFERENCES catalog.elements(id, type) ON DELETE CASCADE,
    FOREIGN KEY (target_id, target_type) REFERENCES catalog.elements(id, type) ON DELETE CASCADE
);

CREATE INDEX links_target_idx ON catalog.element_links (target_id, relation, source_id);
CREATE INDEX links_group_idx ON catalog.element_links (group_id, source_id, relation, target_id);
-- Per source: one conversation and one sender per message, one folder per file.
CREATE UNIQUE INDEX links_single_target_idx ON catalog.element_links (source_id, relation)
    WHERE relation IN ('in_conversation', 'sent_by', 'stored_in');

-- =====================================================================
-- FUNCTIONS
-- =====================================================================

-- Owner and contact kind cannot change under an existing link. A type edit
-- on an unlinked element can enter or leave the contacts type explicitly.
CREATE OR REPLACE FUNCTION catalog.tg_link_endpoints() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    src record;
    dst record;
BEGIN
    SELECT group_id, type, contact_kind INTO src FROM catalog.elements WHERE id = NEW.source_id FOR KEY SHARE;
    SELECT group_id, type, contact_kind INTO dst FROM catalog.elements WHERE id = NEW.target_id FOR KEY SHARE;
    IF src.type IS NULL OR dst.type IS NULL THEN
        RAISE EXCEPTION 'Both linked elements must exist' USING ERRCODE = 'foreign_key_violation';
    END IF;
    -- NULL means platform-wide. Even one NULL and one group is a mismatch.
    IF src.group_id IS DISTINCT FROM dst.group_id THEN
        RAISE EXCEPTION 'Linked elements must have the same owner' USING ERRCODE = 'check_violation';
    END IF;
    NEW.group_id := src.group_id;
    NEW.source_type := src.type;
    NEW.target_type := dst.type;

    IF (CASE NEW.relation
        WHEN 'works_for'        THEN src.contact_kind = 'person' AND dst.contact_kind = 'company'
        WHEN 'participates_in'  THEN src.contact_kind = 'person' AND dst.type = 'projects'
        WHEN 'has_task'         THEN src.type = 'projects' AND dst.type = 'tasks'
        WHEN 'assigned_to'      THEN src.type = 'tasks' AND dst.contact_kind = 'person'
        WHEN 'has_event'        THEN src.type = 'projects' AND dst.type = 'events'
        WHEN 'has_folder'       THEN src.type = 'projects' AND dst.type = 'folders'
        WHEN 'stored_in'        THEN src.type = 'files' AND dst.type = 'folders'
        WHEN 'has_participant'  THEN src.type = 'conversations' AND dst.contact_kind = 'person'
        WHEN 'in_conversation'  THEN src.type = 'messages' AND dst.type = 'conversations'
        WHEN 'sent_by'          THEN src.type = 'messages' AND dst.contact_kind = 'person'
        ELSE false
    END) IS NOT TRUE THEN
        RAISE EXCEPTION 'Invalid endpoints for %', NEW.relation USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;

-- =====================================================================
-- TRIGGERS
-- =====================================================================

CREATE TRIGGER items_updated BEFORE UPDATE ON catalog.items
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

CREATE TRIGGER items_audit AFTER INSERT OR UPDATE OR DELETE ON catalog.items
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'group_id', '@name');

CREATE TRIGGER translations_updated BEFORE UPDATE ON catalog.item_translations
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

CREATE TRIGGER elements_updated BEFORE UPDATE ON catalog.elements
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

CREATE TRIGGER elements_key_immutable BEFORE UPDATE OF key ON catalog.elements
    FOR EACH ROW WHEN (OLD.key IS DISTINCT FROM NEW.key)
    EXECUTE FUNCTION iam.tg_reject_change('An element key cannot change after creation.');

CREATE TRIGGER elements_owner_immutable BEFORE UPDATE OF group_id ON catalog.elements
    FOR EACH ROW WHEN (OLD.group_id IS DISTINCT FROM NEW.group_id)
    EXECUTE FUNCTION iam.tg_reject_change('An element cannot move between owners.');

CREATE TRIGGER contacts_kind_immutable BEFORE UPDATE OF contact_kind ON catalog.elements
    FOR EACH ROW WHEN (OLD.type = 'contacts' AND NEW.type = 'contacts'
                       AND OLD.contact_kind IS DISTINCT FROM NEW.contact_kind)
    EXECUTE FUNCTION iam.tg_reject_change('A person cannot become a company or vice versa.');

CREATE TRIGGER links_endpoints BEFORE INSERT ON catalog.element_links
    FOR EACH ROW EXECUTE FUNCTION catalog.tg_link_endpoints();

CREATE TRIGGER links_immutable BEFORE UPDATE ON catalog.element_links
    FOR EACH ROW EXECUTE FUNCTION iam.tg_reject_change('Remove and recreate the link instead.');

CREATE TRIGGER element_translations_updated BEFORE UPDATE ON catalog.element_translations
    FOR EACH ROW EXECUTE FUNCTION iam.tg_set_updated_at();

-- =====================================================================
-- CALLED BY THE BACKEND (and by the examples): no database object calls these.
-- Usage and expected results: 02_example_catalog.sql and 02_example_relationships.sql.
-- =====================================================================

-- Load translations only for requests outside the platform default language.
CREATE OR REPLACE FUNCTION catalog.item_label(p_item uuid, p_lang text)
RETURNS TABLE (lang text, name text) LANGUAGE plpgsql STABLE SECURITY INVOKER AS $$
DECLARE
    default_lang CONSTANT text := iam.default_language();
BEGIN
    IF p_lang IS NULL OR p_lang = default_lang THEN
        RETURN QUERY
        SELECT default_lang, i.name::text FROM catalog.items i WHERE i.id = p_item;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT coalesce(t.lang::text, default_lang), coalesce(t.name, i.name)::text
    FROM catalog.items i
    LEFT JOIN LATERAL (
        SELECT tr.lang, tr.name FROM catalog.item_translations tr
        WHERE tr.item_id = i.id AND tr.lang IN (p_lang, split_part(p_lang, '-', 1))
        ORDER BY (tr.lang = p_lang) DESC LIMIT 1
    ) t ON true
    WHERE i.id = p_item;
END;
$$;

-- Resolve a whole label row, including a NULL description or an empty JSON object.
CREATE OR REPLACE FUNCTION catalog.element_label(p_element uuid, p_lang text)
RETURNS TABLE (lang text, name text, description text, data jsonb)
LANGUAGE plpgsql STABLE SECURITY INVOKER AS $$
DECLARE
    default_lang CONSTANT text := iam.default_language();
BEGIN
    IF p_lang IS NULL OR p_lang = default_lang THEN
        RETURN QUERY
        SELECT default_lang, e.name::text, e.description, e.data
        FROM catalog.elements e WHERE e.id = p_element;
        RETURN;
    END IF;

    RETURN QUERY
    SELECT coalesce(t.lang::text, default_lang), coalesce(t.name, e.name)::text,
           CASE WHEN t.lang IS NULL THEN e.description ELSE t.description END,
           coalesce(t.data, e.data)
    FROM catalog.elements e
    LEFT JOIN LATERAL (
        SELECT tr.lang, tr.name, tr.description, tr.data
        FROM catalog.element_translations tr
        WHERE tr.element_id = e.id AND tr.lang IN (p_lang, split_part(p_lang, '-', 1))
        ORDER BY (tr.lang = p_lang) DESC LIMIT 1
    ) t ON true
    WHERE e.id = p_element;
END;
$$;

-- =====================================================================
-- Maintenance login only. Check both the owner and subject for every selected
-- legacy event before deleting one item and redacting in the same transaction.
CREATE OR REPLACE FUNCTION catalog.erase_item(owner_group uuid, item uuid, events bigint[], operator_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE affected int;
BEGIN
    IF cardinality(events) NOT BETWEEN 1 AND 500 OR events IS NULL OR operator_id IS NULL THEN
        RAISE EXCEPTION 'Choose the item events to redact' USING ERRCODE = 'check_violation';
    END IF;
    PERFORM set_config('iam.actor_id', operator_id::text, true);
    DELETE FROM catalog.items WHERE group_id = owner_group AND id = item;
    IF NOT FOUND THEN RETURN false; END IF;
    UPDATE iam.audit_events SET details = '{"redacted": true}'::jsonb
    WHERE id = ANY(events) AND group_id = owner_group AND action IN ('items.insert','items.update')
      AND COALESCE(details #>> '{new,id}',details #>> '{old,id}') = item::text
      AND COALESCE(details #>> '{old,id}',details #>> '{new,id}') = item::text;
    GET DIAGNOSTICS affected = ROW_COUNT;
    IF affected <> cardinality(events) THEN
        RAISE EXCEPTION 'Check the selected item events' USING ERRCODE = 'check_violation';
    END IF;
    INSERT INTO iam.audit_events(actor_id, group_id, action, details)
    VALUES (operator_id, owner_group, 'catalog.erase_item', jsonb_build_object('item_id', item, 'count', affected));
    RETURN true;
END $$;

-- =====================================================================
-- DATABASE PRIVILEGES
-- =====================================================================

GRANT USAGE ON SCHEMA catalog TO {{APP_ROLE}};
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA catalog TO {{APP_ROLE}};
GRANT SELECT ON ALL SEQUENCES IN SCHEMA catalog TO {{APP_ROLE}};
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA catalog TO {{APP_ROLE}};

-- Keep selected item cleanup exclusive to the maintenance login.
REVOKE ALL ON FUNCTION catalog.erase_item(uuid, uuid, bigint[], uuid) FROM PUBLIC, {{APP_ROLE}};
