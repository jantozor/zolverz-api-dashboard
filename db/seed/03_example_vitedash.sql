-- ViteDash Studio. Read-only inspection in development after the optional seed.
-- Run the sections separately in pgAdmin. These checks describe an unedited installation.
SELECT type, contact_kind, count(*) AS records FROM catalog.elements
WHERE group_id='7d4c7305-2bcf-43dd-b81a-586b40671ec3'
  AND type IN ('contacts','products','projects','conversations','messages','tasks')
GROUP BY type, contact_kind ORDER BY type, contact_kind;
-- Result:
-- | type          | contact_kind | records |
-- |---------------+--------------+---------|
-- | products      | NULL         |      18 |
-- | tasks         | NULL         |      14 |
-- | messages      | NULL         |      21 |
-- | contacts      | person       |      12 |
-- | contacts      | company      |       5 |
-- | projects      | NULL         |      13 |
-- | conversations | NULL         |       6 |

SELECT e.name AS reference, c.name AS customer, p.sku, l.quantity, r.amount, d.content->>'total' AS total
FROM catalog.elements e
JOIN sales.orders o ON o.id::text=e.data #>> '{value,order_id}' AND o.group_id=e.group_id
JOIN catalog.elements c ON c.id=o.buyer_id JOIN sales.order_lines l ON l.order_id=o.id
JOIN sales.prices r ON r.id=l.price_id JOIN sales.products p ON p.product_id=r.product_id
JOIN sales.document_versions d ON d.order_id=o.id AND d.source IS NOT NULL
WHERE e.group_id='7d4c7305-2bcf-43dd-b81a-586b40671ec3' AND e.key='vd_recent_orders_0';
-- Result:
-- | reference | customer     | sku      | quantity | amount | total |
-- |-----------+--------------+----------+----------+--------+-------|
-- | ORD-1048  | Ava Martinez | AUD-1001 |        1 |    349 | 349   |

SELECT c.name, b.currency, b.total, b.paid, b.outstanding FROM sales.invoices i
JOIN sales.orders o ON o.id=i.order_id JOIN catalog.elements c ON c.id=o.buyer_id
CROSS JOIN LATERAL sales.invoice_balance(i.id) b
WHERE o.group_id='7d4c7305-2bcf-43dd-b81a-586b40671ec3' ORDER BY i.id;
-- Result:
-- | name         | currency | total | paid | outstanding |
-- |--------------+----------+-------+------+-------------|
-- | Acme Corp    | USD      |  4200 | 4200 |           0 |
-- | Globex Inc   | USD      |  1850 |    0 |        1850 |
-- | Initech      | USD      |  3120 |    0 |        3120 |
-- | Umbrella LLC | USD      |   960 |  960 |           0 |
-- | Hooli        | USD      |  5400 |    0 |        5400 |

DO $$
DECLARE
    studio CONSTANT uuid := '7d4c7305-2bcf-43dd-b81a-586b40671ec3';
BEGIN
    IF (SELECT count(*) FROM sales.orders WHERE group_id=studio) <> 11
       OR (SELECT count(*) FROM sales.invoices i JOIN sales.orders o ON o.id=i.order_id WHERE o.group_id=studio) <> 5
       OR (SELECT count(*) FROM sales.document_versions WHERE group_id=studio) <> 16
       OR (SELECT count(*) FROM sales.products WHERE group_id=studio AND active) <> 16
       OR (SELECT count(*) FROM sales.products p JOIN sales.subscription_offers f USING(product_id)
           WHERE p.sku LIKE 'VD-%' AND p.group_id=iam.system_group_id()) <> 3
       OR (SELECT count(*) FROM catalog.element_links WHERE group_id=studio AND relation='sent_by') <> 21
       OR (SELECT count(*) FROM catalog.element_links WHERE group_id=studio AND relation='in_conversation') <> 21
       OR (SELECT count(*) FROM catalog.element_links WHERE group_id=studio AND relation='stored_in') <> 16
       OR (SELECT count(*) FROM catalog.element_links WHERE group_id=studio AND relation='has_task') <> 10 THEN
        RAISE EXCEPTION 'The workspace differs from the original sample. Inspect the records before continuing.';
    END IF;
    RAISE NOTICE 'ViteDash relationships and commercial documents verified';
END $$;
