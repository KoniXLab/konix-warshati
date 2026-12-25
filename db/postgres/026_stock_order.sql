-- 026: stock table ordered by piece name (dear, 22 Dec 2026).
--
-- Bug report: pieces created from a purchase/sale facture did not show
-- in Pièces et stock. Root cause was the Tauri shell allowlist missing
-- the 'stock' view (fixed in tauri-app/src/main.rs, together with 8
-- other used views and 4 used functions). This migration only makes
-- the table deterministic: ui.stock ordered by name so a new piece is
-- findable alphabetically instead of appended past the first page.
-- Same columns as 009; CREATE OR REPLACE keeps existing grants.

BEGIN;

CREATE OR REPLACE VIEW ui.stock AS
SELECT p.id, p.name, p.sku, p.sale_price,
       COALESCE(p.last_purchase_price, p.default_purchase_price) AS unit_cost,
       bal.balance, p.min_stock,
       round(bal.balance
             * COALESCE(p.last_purchase_price, p.default_purchase_price), 2) AS stock_value,
       (bal.balance < 0) AS is_negative,
       (bal.balance <= p.min_stock) AS is_low
FROM app.products p
CROSS JOIN LATERAL (SELECT COALESCE(sum(quantity_delta), 0) AS balance
                      FROM app.stock_movements WHERE product_id = p.id) bal
WHERE p.deleted_at IS NULL
ORDER BY p.name, p.id;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 26)
WHERE id = 1;

COMMIT;
