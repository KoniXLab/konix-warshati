-- Garage Manager — purchase invoice lines view (migration 020)
-- The purchase-invoice popup reads ui.purchase_items; expose the lines
-- joined with the part name, exactly the fields the UI/demo use
-- (id, purchase_id, product_id, product_name, quantity, unit_cost)
-- plus sku and the computed line_total.
BEGIN;

CREATE OR REPLACE VIEW ui.purchase_items AS
SELECT i.id, i.purchase_id, i.product_id,
       p.name AS product_name, p.name, p.sku,
       i.quantity, i.unit_cost,
       (i.quantity * i.unit_cost)::numeric(14,2) AS line_total,
       i.created_at
FROM app.purchase_items i
JOIN app.products p ON p.id = i.product_id
ORDER BY i.created_at, i.id;

GRANT SELECT ON ui.purchase_items TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 20)
WHERE id = 1;

COMMIT;
