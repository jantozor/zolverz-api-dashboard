-- Step 05. Catalog owns current wording. Sales owns commercial commitments.
CREATE SCHEMA IF NOT EXISTS sales;
-- PostgreSQL's bundled GiST operators for non-overlapping subscription periods.
CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;

-- =====================================================================
-- DROP (development bootstrap only)
-- =====================================================================

DROP TABLE IF EXISTS sales.subscriptions;
DROP TABLE IF EXISTS sales.subscription_offers;
DROP TABLE IF EXISTS sales.subscription_plans;
DROP TABLE IF EXISTS sales.features;
DROP TABLE IF EXISTS sales.document_versions;
DROP TABLE IF EXISTS sales.payments;
DROP TABLE IF EXISTS sales.invoice_lines;
DROP TABLE IF EXISTS sales.invoices;
DROP TABLE IF EXISTS sales.order_lines;
DROP TABLE IF EXISTS sales.orders;
DROP TABLE IF EXISTS sales.prices;
DROP TABLE IF EXISTS sales.products;
DROP TABLE IF EXISTS sales.payment_term_translations;
DROP TABLE IF EXISTS sales.payment_terms;

-- =====================================================================
-- TABLES
-- =====================================================================

-- A SKU extends exactly one product. The type FK also protects later edits.
CREATE TABLE sales.products (
    product_id uuid PRIMARY KEY,
    product_type catalog.element_type GENERATED ALWAYS AS ('products'::catalog.element_type) STORED,
    group_id uuid NOT NULL REFERENCES iam.groups,
    sku varchar(80) NOT NULL CHECK (btrim(sku) <> '' AND sku = btrim(sku)),
    active boolean NOT NULL DEFAULT true,
    FOREIGN KEY (product_id, product_type) REFERENCES catalog.elements(id, type),
    UNIQUE (group_id, sku)
);

-- Append price versions. Refuse excess decimal places instead of rounding silently.
CREATE TABLE sales.prices (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id uuid NOT NULL REFERENCES sales.products,
    currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    amount numeric NOT NULL CHECK (amount > 0 AND amount < 1e15 AND amount = round(amount, 4)),
    valid_from timestamptz NOT NULL DEFAULT clock_timestamp() CHECK (isfinite(valid_from)),
    UNIQUE (product_id, currency, valid_from)
);

-- Merchant wording, not the fixed UI labels. Translations inherit ownership.
CREATE TABLE sales.payment_terms (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id uuid NOT NULL REFERENCES iam.groups,
    body text NOT NULL CHECK (btrim(body) <> '')
);
CREATE INDEX terms_by_group ON sales.payment_terms (group_id, id);

CREATE TABLE sales.payment_term_translations (
    term_id bigint NOT NULL REFERENCES sales.payment_terms ON DELETE CASCADE,
    lang text NOT NULL CHECK (lang ~ '^[a-z]{2}(-[A-Z]{2})?$' AND lang <> iam.default_language()),
    body text NOT NULL CHECK (btrim(body) <> ''),
    PRIMARY KEY (term_id, lang)
);

-- Orders start at confirmation. The generated ID is the example order number.
CREATE TABLE sales.orders (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id uuid NOT NULL REFERENCES iam.groups,
    buyer_id uuid NOT NULL,
    buyer_type catalog.element_type GENERATED ALWAYS AS ('contacts'::catalog.element_type) STORED,
    -- Only a reference to the current terms. Issued wording survives deletion.
    term_id bigint REFERENCES sales.payment_terms ON DELETE SET NULL,
    confirmed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY (buyer_id, buyer_type) REFERENCES catalog.elements(id, type)
);
CREATE INDEX orders_by_group ON sales.orders (group_id, id);
CREATE INDEX orders_by_term ON sales.orders (term_id) WHERE term_id IS NOT NULL;
CREATE INDEX orders_by_buyer ON sales.orders (buyer_id, id);

CREATE TABLE sales.order_lines (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id bigint NOT NULL REFERENCES sales.orders,
    price_id bigint NOT NULL REFERENCES sales.prices,
    quantity integer NOT NULL CHECK (quantity > 0),
    UNIQUE (order_id, price_id)
);
CREATE INDEX lines_by_price ON sales.order_lines (price_id);

CREATE TABLE sales.invoices (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id bigint NOT NULL REFERENCES sales.orders,
    issued_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    due_on date NOT NULL CHECK (isfinite(due_on) AND due_on >= (issued_at AT TIME ZONE 'UTC')::date)
);
CREATE INDEX invoices_by_order ON sales.invoices (order_id, id);

-- Each whole line can be billed only once, including concurrent attempts.
CREATE TABLE sales.invoice_lines (
    order_line_id bigint PRIMARY KEY REFERENCES sales.order_lines,
    invoice_id bigint NOT NULL REFERENCES sales.invoices
);
CREATE INDEX lines_by_invoice ON sales.invoice_lines (invoice_id);

CREATE TABLE sales.payments (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    invoice_id bigint NOT NULL REFERENCES sales.invoices,
    group_id uuid NOT NULL REFERENCES iam.groups,
    reference varchar(120) NOT NULL CHECK (btrim(reference) <> '' AND reference = btrim(reference)),
    amount numeric NOT NULL CHECK (amount > 0 AND amount < 1e25 AND amount = round(amount, 4)),
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_id uuid NOT NULL REFERENCES iam.individuals,
    UNIQUE (invoice_id, reference)
);

-- Each row belongs to an order OR invoice. Only the first order version
-- retains the source text needed to issue additional languages later.
CREATE TABLE sales.document_versions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    group_id uuid NOT NULL REFERENCES iam.groups,
    order_id bigint REFERENCES sales.orders,
    invoice_id bigint REFERENCES sales.invoices,
    lang text NOT NULL DEFAULT iam.default_language() CHECK (lang ~ '^[a-z]{2}(-[A-Z]{2})?$'),
    format_version integer NOT NULL DEFAULT 1 CHECK (format_version > 0),
    revision integer NOT NULL DEFAULT 1 CHECK (revision > 0),
    previous_id bigint UNIQUE REFERENCES sales.document_versions,
    reason text,
    actor_id uuid NOT NULL DEFAULT iam.actor_id() REFERENCES iam.individuals,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    content jsonb NOT NULL CHECK (jsonb_typeof(content) = 'object'),
    source jsonb,
    CHECK (num_nonnulls(order_id, invoice_id) = 1),
    CHECK (source IS NULL OR (order_id IS NOT NULL AND revision = 1)),
    CHECK ((revision = 1 AND previous_id IS NULL AND reason IS NULL) OR
           (revision > 1 AND previous_id IS NOT NULL AND reason IS NOT NULL AND btrim(reason) <> '')),
    UNIQUE NULLS NOT DISTINCT (order_id, invoice_id, lang, revision)
);
CREATE UNIQUE INDEX one_order_source ON sales.document_versions (order_id) WHERE source IS NOT NULL;
CREATE INDEX versions_by_invoice ON sales.document_versions (invoice_id, lang, revision) WHERE invoice_id IS NOT NULL;
CREATE INDEX versions_by_group ON sales.document_versions (group_id, id);

-- Subscription features and IAM permissions are independent bit spaces.
-- Assign a permanent bit in the bootstrap or a migration. Never recycle it.
CREATE TABLE sales.features (
    bit_index smallint PRIMARY KEY CHECK (bit_index BETWEEN 0 AND 62),
    mask bigint GENERATED ALWAYS AS (1::bigint << bit_index) STORED,
    key varchar(100) NOT NULL UNIQUE CHECK (key ~ '^[a-z][a-z0-9_]*$'),
    description text NOT NULL
);

CREATE TABLE sales.subscription_plans (
    key varchar(100) PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*$'),
    scope text NOT NULL CHECK (scope IN ('free','personal','company')),
    feature_mask bigint NOT NULL CHECK (feature_mask >= 0),
    CHECK ((scope = 'free') = (key = 'free'))
);

-- One platform SKU per plan and billing cycle. Reuse Sales price versions.
CREATE TABLE sales.subscription_offers (
    product_id uuid PRIMARY KEY REFERENCES sales.products,
    plan_key varchar(100) NOT NULL REFERENCES sales.subscription_plans CHECK (plan_key <> 'free'),
    months smallint NOT NULL CHECK (months IN (1, 12))
);

-- One period per paid order line or complimentary grant. Free needs no row.
-- Adjacent terms are valid. Concurrent overlapping grants cannot both commit.
CREATE TABLE sales.subscriptions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    plan_key varchar(100) NOT NULL REFERENCES sales.subscription_plans CHECK (plan_key <> 'free'),
    individual_id uuid REFERENCES iam.individuals,
    group_id uuid REFERENCES iam.groups,
    starts_at timestamptz NOT NULL,
    ends_at timestamptz NOT NULL,
    paid_line_id bigint UNIQUE REFERENCES sales.invoice_lines(order_line_id),
    reason text,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    actor_id uuid NOT NULL DEFAULT iam.actor_id() REFERENCES iam.individuals,
    renewal_cancelled_at timestamptz,
    CHECK (num_nonnulls(individual_id, group_id) = 1),
    CHECK (isfinite(starts_at) AND isfinite(ends_at) AND starts_at < ends_at),
    CHECK ((paid_line_id IS NOT NULL AND reason IS NULL) OR
           (paid_line_id IS NULL AND reason IS NOT NULL AND reason ~ '[^[:space:]]')),
    CHECK (renewal_cancelled_at IS NULL OR (paid_line_id IS NOT NULL
           AND isfinite(renewal_cancelled_at) AND renewal_cancelled_at >= created_at)),
    EXCLUDE USING gist (individual_id WITH =, tstzrange(starts_at, ends_at, '[)') WITH &&)
        WHERE (individual_id IS NOT NULL),
    EXCLUDE USING gist (group_id WITH =, tstzrange(starts_at, ends_at, '[)') WITH &&)
        WHERE (group_id IS NOT NULL)
);
CREATE INDEX subscriptions_by_plan ON sales.subscriptions (plan_key);

-- =====================================================================
-- FUNCTIONS
-- =====================================================================

CREATE OR REPLACE FUNCTION sales.tg_product_owner() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT FROM catalog.elements WHERE id = NEW.product_id AND group_id = NEW.group_id) THEN
        RAISE EXCEPTION 'Product must belong to this seller' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

-- Snapshot only the published fields. Retain the available translations once,
-- so later invoice languages can never pick up a newer product or terms edit.
CREATE OR REPLACE FUNCTION sales.order_source(p_order bigint)
RETURNS jsonb LANGUAGE sql STABLE SET TimeZone = 'UTC' AS $$
    SELECT jsonb_build_object(
        'order_id', o.id, 'confirmed_at', o.confirmed_at, 'seller', g.name, 'buyer', b.name,
        'default_lang', iam.default_language(), 'currency', min(p.currency),
        'terms', CASE WHEN t.id IS NOT NULL THEN jsonb_build_object(iam.default_language(), t.body)
            || coalesce((SELECT jsonb_object_agg(tr.lang, tr.body)
                         FROM sales.payment_term_translations tr WHERE tr.term_id = t.id), '{}') END,
        'lines', jsonb_agg(jsonb_build_object(
            'line_id', l.id, 'sku', s.sku, 'quantity', l.quantity, 'unit_price', p.amount,
            'amount', l.quantity * p.amount,
            'labels', jsonb_build_object(iam.default_language(),
                          jsonb_build_object('name', e.name, 'description', e.description))
                   || coalesce((SELECT jsonb_object_agg(tr.lang,
                                  jsonb_build_object('name', tr.name, 'description', tr.description))
                                FROM catalog.element_translations tr WHERE tr.element_id = e.id), '{}')
        ) ORDER BY l.id)
    )
    FROM sales.orders o JOIN iam.groups g ON g.id = o.group_id
    JOIN catalog.elements b ON b.id = o.buyer_id
    JOIN sales.order_lines l ON l.order_id = o.id
    JOIN sales.prices p ON p.id = l.price_id
    JOIN sales.products s ON s.product_id = p.product_id
    JOIN catalog.elements e ON e.id = s.product_id
    LEFT JOIN sales.payment_terms t ON t.id = o.term_id AND t.group_id = o.group_id
    WHERE o.id = p_order AND (o.term_id IS NULL OR t.id IS NOT NULL) AND b.group_id = o.group_id
    GROUP BY o.id, g.name, b.name, t.id
    HAVING count(DISTINCT p.currency) = 1
$$;

CREATE OR REPLACE FUNCTION sales.resolved_lang(labels jsonb, requested text, fallback text)
RETURNS text LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN labels ? requested THEN requested
                WHEN labels ? split_part(requested, '-', 1) THEN split_part(requested, '-', 1)
                ELSE fallback END
$$;

-- Return the fixed commercial facts for one language. The backend decides
-- which version to request and how to render it. No current Catalog reads.
CREATE OR REPLACE FUNCTION sales.document_data(src jsonb, bill bigint, requested text)
RETURNS jsonb LANGUAGE sql STABLE SET TimeZone = 'UTC' AS $$
    WITH selected AS (
        SELECT pos, line, sales.resolved_lang(line->'labels', requested, src->>'default_lang') AS chosen
        FROM jsonb_array_elements(src->'lines') WITH ORDINALITY AS lines(line, pos)
        WHERE bill IS NULL OR EXISTS (SELECT FROM sales.invoice_lines
            WHERE invoice_id = bill AND order_line_id = (line->>'line_id')::bigint)
    ), amounts AS (
        SELECT sum((line->>'amount')::numeric) AS total,
               jsonb_agg((line - 'labels') || (line->'labels'->chosen)
                         || jsonb_build_object('lang', chosen) ORDER BY pos) AS items,
               sales.resolved_lang(nullif(src->'terms', 'null'), requested, src->>'default_lang') AS term_lang
        FROM selected
    )
    SELECT (src - 'lines' - 'terms' - 'default_lang')
        || jsonb_build_object('lang', requested, 'terms_lang', term_lang, 'terms', src->'terms'->term_lang,
                              'total', total, 'lines', items)
        || CASE WHEN bill IS NULL THEN '{}'::jsonb
                ELSE jsonb_build_object('invoice_id', bill, 'issued_at', i.issued_at, 'due_on', i.due_on) END
    FROM amounts LEFT JOIN sales.invoices i ON i.id = bill WHERE total IS NOT NULL
$$;

-- Invoice balances are computed from posted lines and receipts.
CREATE OR REPLACE FUNCTION sales.invoice_balance(bill bigint)
RETURNS TABLE(currency text, total numeric, paid numeric, outstanding numeric)
LANGUAGE sql STABLE AS $$
    SELECT a.currency, a.total, b.paid, a.total - b.paid
    FROM (SELECT min(p.currency) AS currency, sum(l.quantity * p.amount) AS total
          FROM sales.invoice_lines il JOIN sales.order_lines l ON l.id = il.order_line_id
          JOIN sales.prices p ON p.id = l.price_id WHERE il.invoice_id = bill) a
    CROSS JOIN (SELECT coalesce(sum(amount), 0) AS paid FROM sales.payments WHERE invoice_id = bill) b
    WHERE a.total IS NOT NULL
$$;

-- No new lines once a version exists. A header can only commit with its
-- first version, so an open set of lines is private to the creating transaction.
CREATE OR REPLACE FUNCTION sales.tg_order_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM sales.document_versions WHERE order_id = NEW.order_id) OR NOT EXISTS (
        SELECT FROM sales.orders o JOIN sales.products s ON s.group_id = o.group_id
        JOIN sales.prices p ON p.product_id = s.product_id
        WHERE o.id = NEW.order_id AND s.active AND p.id = NEW.price_id
          AND p.valid_from <= o.confirmed_at AND NOT EXISTS (
              SELECT FROM sales.prices newer WHERE newer.product_id = p.product_id
              AND newer.currency = p.currency AND newer.valid_from > p.valid_from
              AND newer.valid_from <= o.confirmed_at)
    ) THEN
        RAISE EXCEPTION 'Frozen order or invalid price for this seller and date' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION sales.tg_invoice_line() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS (SELECT FROM sales.document_versions WHERE invoice_id = NEW.invoice_id) OR NOT EXISTS (
        SELECT FROM sales.invoices i JOIN sales.order_lines l ON l.order_id = i.order_id
        WHERE i.id = NEW.invoice_id AND l.id = NEW.order_line_id
    ) THEN
        RAISE EXCEPTION 'Frozen invoice or line from another order' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

-- A version is an explicit INSERT. Derive and seal its facts here so even
-- direct SQL cannot forge totals, substitute another seller or rewrite a line.
CREATE OR REPLACE FUNCTION sales.tg_version() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    sale bigint;
    src jsonb;
    prior sales.document_versions%ROWTYPE;
BEGIN
    SELECT id INTO sale FROM sales.orders
    WHERE group_id = NEW.group_id AND id = coalesce(NEW.order_id,
        (SELECT order_id FROM sales.invoices WHERE id = NEW.invoice_id));
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Wrong document owner' USING ERRCODE = '23514';
    END IF;

    IF NEW.previous_id IS NOT NULL THEN
        SELECT * INTO prior FROM sales.document_versions WHERE id = NEW.previous_id;
        IF NOT FOUND OR (NEW.order_id, NEW.invoice_id, NEW.lang) IS DISTINCT FROM
                        (prior.order_id, prior.invoice_id, prior.lang)
           OR NEW.content IS NULL OR NEW.content = prior.content
           OR NEW.content - 'buyer' - 'seller' - 'terms' <> prior.content - 'buyer' - 'seller' - 'terms'
           OR EXISTS (SELECT FROM unnest(ARRAY['buyer','seller','terms']) k
               WHERE NEW.content->k IS DISTINCT FROM prior.content->k
                 AND (jsonb_typeof(NEW.content->k) IS DISTINCT FROM 'string' OR btrim(NEW.content->>k) = '')) THEN
            RAISE EXCEPTION 'Invalid revision or changed commercial facts' USING ERRCODE = '23514';
        END IF;
        NEW.revision := prior.revision + 1;
        NEW.format_version := prior.format_version;
        RETURN NEW;
    END IF;

    IF NEW.content IS NOT NULL THEN
        RAISE EXCEPTION 'First versions derive their own facts' USING ERRCODE = '23514';
    END IF;
    SELECT source INTO src FROM sales.document_versions WHERE order_id = sale AND source IS NOT NULL;
    IF NOT FOUND AND NEW.order_id IS NOT NULL THEN
        src := sales.order_source(sale);
        NEW.source := src;
    END IF;
    NEW.content := sales.document_data(src, NEW.invoice_id, NEW.lang);
    IF NEW.content IS NULL THEN
        RAISE EXCEPTION 'Check lines, buyer, terms, currency and confirmed source' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

-- Defer only completeness. An order or invoice may be empty between
-- statements in the same transaction, never after commit.
CREATE OR REPLACE FUNCTION sales.tg_require_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_TABLE_NAME = 'orders' THEN
        PERFORM FROM sales.document_versions WHERE order_id = NEW.id AND source IS NOT NULL;
    ELSE
        PERFORM FROM sales.document_versions WHERE invoice_id = NEW.id;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Missing first version for % %', TG_TABLE_NAME, NEW.id USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END $$;

-- Resolve a permanent key when loading the feature registry or defining plans.
CREATE OR REPLACE FUNCTION sales.feature_mask(VARIADIC keys text[]) RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
DECLARE
    bits bigint;
    missing text[];
BEGIN
    SELECT coalesce(bit_or(f.mask), 0), array_agg(k) FILTER (WHERE f.mask IS NULL)
    INTO bits, missing FROM unnest(keys) k LEFT JOIN sales.features f ON f.key = k;
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown subscription features: %', missing USING ERRCODE = '23514';
    END IF;
    RETURN bits;
END $$;

-- The seller is the platform. The beneficiary is a separate person or group.
CREATE OR REPLACE FUNCTION sales.tg_subscription() RETURNS trigger
LANGUAGE plpgsql SET TimeZone = 'UTC' AS $$
DECLARE
    cycle smallint;
    bill bigint;
BEGIN
    IF NOT EXISTS (SELECT FROM sales.subscription_plans WHERE key = NEW.plan_key
                   AND scope = CASE WHEN NEW.group_id IS NULL THEN 'personal' ELSE 'company' END) THEN
        RAISE EXCEPTION 'Plan and beneficiary must match' USING ERRCODE = '23514';
    END IF;
    IF NEW.paid_line_id IS NOT NULL THEN
        SELECT offer.months, il.invoice_id INTO cycle, bill
        FROM sales.invoice_lines il
        JOIN sales.order_lines l ON l.id = il.order_line_id
        JOIN sales.prices p ON p.id = l.price_id
        JOIN sales.subscription_offers offer ON offer.product_id = p.product_id
        JOIN sales.products product ON product.product_id = offer.product_id AND product.group_id = iam.system_group_id()
        WHERE il.order_line_id = NEW.paid_line_id AND l.quantity = 1 AND offer.plan_key = NEW.plan_key;
        IF NOT FOUND OR NOT EXISTS (SELECT FROM sales.invoice_balance(bill) WHERE outstanding = 0)
           OR NEW.ends_at <> NEW.starts_at + make_interval(months => cycle) THEN
            RAISE EXCEPTION 'Require one matching offer, settled invoice and correct billing period'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- =====================================================================
-- TRIGGERS
-- =====================================================================

CREATE TRIGGER product_owner BEFORE INSERT ON sales.products
    FOR EACH ROW EXECUTE FUNCTION sales.tg_product_owner();
CREATE TRIGGER valid_price BEFORE INSERT ON sales.order_lines
    FOR EACH ROW EXECUTE FUNCTION sales.tg_order_line();
CREATE TRIGGER valid_allocation BEFORE INSERT ON sales.invoice_lines
    FOR EACH ROW EXECUTE FUNCTION sales.tg_invoice_line();
CREATE TRIGGER frozen_facts BEFORE INSERT ON sales.document_versions
    FOR EACH ROW EXECUTE FUNCTION sales.tg_version();

CREATE CONSTRAINT TRIGGER confirmed_order AFTER INSERT ON sales.orders
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION sales.tg_require_version();
CREATE CONSTRAINT TRIGGER issued_invoice AFTER INSERT ON sales.invoices
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION sales.tg_require_version();

-- These two events cover confirmation, issuance, revision and receipt.
-- History contains the wording. The audit log records identifiers only.
CREATE TRIGGER document_audit AFTER INSERT ON sales.document_versions
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'order_id', 'invoice_id', 'revision', 'previous_id');
CREATE TRIGGER payment_audit AFTER INSERT ON sales.payments
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'invoice_id');

CREATE TRIGGER subscription_period BEFORE INSERT ON sales.subscriptions
    FOR EACH ROW EXECUTE FUNCTION sales.tg_subscription();
CREATE TRIGGER subscription_audit AFTER INSERT OR UPDATE OF renewal_cancelled_at ON sales.subscriptions
    FOR EACH ROW EXECUTE FUNCTION iam.tg_audit('group_id', 'id', 'plan_key', 'individual_id', 'group_id',
        'starts_at', 'ends_at', 'paid_line_id', 'renewal_cancelled_at');

-- Built-in definitions only. No mock customers, prices or active subscriptions.
INSERT INTO sales.features(bit_index, key, description)
VALUES (0, 'catalog_csv_export', 'Export readable Catalog records as CSV');

INSERT INTO sales.subscription_plans(key, scope, feature_mask) VALUES
    ('free', 'free', 0),
    ('personal', 'personal', sales.feature_mask('catalog_csv_export')),
    ('company', 'company', sales.feature_mask('catalog_csv_export'));

-- =====================================================================
-- CALLED BY THE BACKEND: see 03_example_sales.sql.
-- The trusted service checks permissions and sets the actor in the transaction.
-- =====================================================================
-- Serialize confirmations on the invoice. The balance query after the lock
-- must see receipts committed by a previous confirmer, even after a wait.
CREATE OR REPLACE FUNCTION sales.record_payment(
    seller uuid, bill bigint, receipt text, currency_code text, received numeric
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    balance record;
    payment bigint;
BEGIN
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Record payments at READ COMMITTED';
    END IF;
    PERFORM i.id FROM sales.invoices i JOIN sales.orders o ON o.id = i.order_id
    WHERE i.id = bill AND o.group_id = seller
      AND EXISTS (SELECT FROM sales.document_versions WHERE invoice_id = bill)
    FOR UPDATE OF i;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown invoice for this seller' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO STRICT balance FROM sales.invoice_balance(bill);
    IF currency_code IS DISTINCT FROM balance.currency OR received > balance.outstanding THEN
        RAISE EXCEPTION 'Wrong currency or payment exceeds balance' USING ERRCODE = '23514';
    END IF;
    INSERT INTO sales.payments(group_id, invoice_id, reference, amount, actor_id)
    VALUES (seller, bill, receipt, received, iam.actor_id()) RETURNING id INTO payment;
    RETURN payment;
END $$;

-- Supply authenticated IDs from iam.caller. This is coverage only. The API
-- also needs the separate IAM mask for the same person, key and target group.
CREATE OR REPLACE FUNCTION sales.features_for(person uuid, target_group uuid, key_id bigint DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql STABLE AS $$
DECLARE
    bits bigint := (SELECT feature_mask FROM sales.subscription_plans WHERE key = 'free');
BEGIN
    IF key_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT FROM iam.api_keys k JOIN iam.api_key_groups g ON g.api_key_id = k.id
                       WHERE k.id = key_id AND k.individual_id IS NOT DISTINCT FROM person
                         AND g.group_id = target_group AND k.revoked_at IS NULL
                         AND (k.expires_at IS NULL OR k.expires_at > now())) THEN
            RETURN 0;
        END IF;
    ELSIF person IS NULL THEN
        RETURN 0;
    END IF;

    IF person IS NOT NULL THEN
        IF NOT EXISTS (SELECT FROM iam.individuals WHERE id = person AND status = 'active') THEN
            RETURN 0;
        END IF;
        bits := bits | coalesce((
            SELECT p.feature_mask FROM sales.subscriptions s JOIN sales.subscription_plans p ON p.key = s.plan_key
            WHERE s.individual_id = person AND tstzrange(s.starts_at, s.ends_at, '[)') @> now()
        ), 0);
    END IF;

    -- IAM materializes inherited members. Coverage stays on this exact group.
    IF target_group IS NOT NULL AND EXISTS (SELECT FROM iam.groups WHERE id = target_group AND status = 'active')
       AND (person IS NULL OR EXISTS (SELECT FROM iam.group_members
                                     WHERE group_id = target_group AND individual_id = person)) THEN
        bits := bits | coalesce((
            SELECT p.feature_mask FROM sales.subscriptions s JOIN sales.subscription_plans p ON p.key = s.plan_key
            WHERE s.group_id = target_group AND tstzrange(s.starts_at, s.ends_at, '[)') @> now()
        ), 0);
    END IF;
    RETURN bits;
END $$;

-- =====================================================================
-- DATABASE PRIVILEGES
-- =====================================================================

GRANT USAGE ON SCHEMA sales TO {{APP_ROLE}};

-- Headers, lines and versions are insert-only. IDs, clocks, revision numbers,
-- actor and the original source are never supplied by the runtime.
REVOKE ALL ON ALL TABLES IN SCHEMA sales FROM PUBLIC, {{APP_ROLE}};
GRANT SELECT ON ALL TABLES IN SCHEMA sales TO {{APP_ROLE}};
-- Plan masks and permanent bits change only in a bootstrap or migration.
GRANT INSERT ON sales.subscription_offers TO {{APP_ROLE}};
GRANT INSERT (plan_key, individual_id, group_id, starts_at, ends_at, paid_line_id, reason)
    ON sales.subscriptions TO {{APP_ROLE}};
GRANT UPDATE (renewal_cancelled_at) ON sales.subscriptions TO {{APP_ROLE}};
GRANT INSERT (group_id, buyer_id, term_id) ON sales.orders TO {{APP_ROLE}};
GRANT INSERT (order_id, price_id, quantity) ON sales.order_lines TO {{APP_ROLE}};
GRANT INSERT (order_id, due_on) ON sales.invoices TO {{APP_ROLE}};
GRANT INSERT (invoice_id, order_line_id) ON sales.invoice_lines TO {{APP_ROLE}};
GRANT INSERT (group_id, order_id, invoice_id, lang, format_version, previous_id, reason, content)
    ON sales.document_versions TO {{APP_ROLE}};
GRANT INSERT ON sales.products, sales.prices, sales.payment_terms,
                sales.payment_term_translations TO {{APP_ROLE}};
GRANT UPDATE (active) ON sales.products TO {{APP_ROLE}};
GRANT UPDATE (body) ON sales.payment_terms, sales.payment_term_translations TO {{APP_ROLE}};
GRANT DELETE ON sales.payment_terms, sales.payment_term_translations TO {{APP_ROLE}};

REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA sales FROM PUBLIC, {{APP_ROLE}};
GRANT EXECUTE ON FUNCTION sales.order_source(bigint), sales.resolved_lang, sales.document_data,
    sales.invoice_balance, sales.record_payment, sales.feature_mask, sales.features_for TO {{APP_ROLE}};
