-- Garage Manager — reports, quick search, attachments, settings (migration 006)
-- Closes the UI gaps disclosed with the first app build: detailed period
-- reports, top-bar search, an attachments list, readable settings, and
-- purchase/sale/supplier history views for the entry forms.
BEGIN;

-- Settings the UI may read (never the owner password hash).
CREATE OR REPLACE VIEW ui.settings AS
SELECT workshop_name, logo_path, rc, nif, nis, language, timezone,
       tva_services, tva_goods, standard_hours, week_start,
       payment_methods, backup_destination, backup_keep, schema_version
FROM app.settings WHERE id = 1;

CREATE OR REPLACE VIEW ui.suppliers AS
SELECT id, name, phone, address FROM app.suppliers WHERE deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.vehicles AS
SELECT v.id, v.customer_id, c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.year, v.plate
FROM app.vehicles v JOIN app.customers c ON c.id = v.customer_id
WHERE v.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.purchases AS
SELECT p.id, p.number, p.year, p.supplier_id, s.name AS supplier_name,
       p.purchased_on, p.total, p.status, p.notes,
       (SELECT count(*) FROM app.purchase_items i WHERE i.purchase_id = p.id) AS items_count
FROM app.purchases p JOIN app.suppliers s ON s.id = p.supplier_id
ORDER BY p.purchased_on DESC, p.number DESC;

CREATE OR REPLACE VIEW ui.sales AS
SELECT s.id, s.number, s.year, s.customer_id, c.name AS customer_name,
       s.sold_on, s.total, s.status,
       (SELECT count(*) FROM app.sale_items i WHERE i.sale_id = s.id) AS items_count,
       (SELECT COALESCE(sum(i.quantity * i.unit_cost), 0) FROM app.sale_items i
         WHERE i.sale_id = s.id) AS total_cost
FROM app.sales s LEFT JOIN app.customers c ON c.id = s.customer_id
ORDER BY s.sold_on DESC, s.number DESC;

CREATE OR REPLACE VIEW ui.expenses AS
SELECT id, category, spent_on, amount, notes FROM app.expenses
ORDER BY spent_on DESC, created_at DESC;

CREATE OR REPLACE VIEW ui.attachments AS
SELECT a.id, a.owner_type, a.owner_id, a.file_path, a.mime_type,
       a.size_bytes, a.sha256, a.description, a.created_at,
       CASE a.owner_type
         WHEN 'customer'   THEN (SELECT name FROM app.customers WHERE id = a.owner_id)
         WHEN 'vehicle'    THEN (SELECT plate FROM app.vehicles WHERE id = a.owner_id)
         WHEN 'work_order' THEN (SELECT year || '/' || number FROM app.work_orders WHERE id = a.owner_id)
         WHEN 'product'    THEN (SELECT name FROM app.products WHERE id = a.owner_id)
         WHEN 'purchase'   THEN (SELECT year || '/' || number FROM app.purchases WHERE id = a.owner_id)
       END AS owner_label
FROM app.attachments a WHERE a.deleted_at IS NULL
ORDER BY a.created_at DESC;

CREATE OR REPLACE VIEW ui.worker_statements AS
SELECT st.id, st.worker_id, w.name AS worker_name, st.month, st.pay_type,
       st.base_amount, st.absence_deduction, st.overtime_hours,
       st.overtime_amount, st.bonuses, st.taken, st.remaining, st.closed_at
FROM app.worker_monthly_statements st JOIN app.workers w ON w.id = st.worker_id
ORDER BY st.month DESC, w.name;

-- One row per month that has any activity. Cash (payments) stays separate
-- from accrual (approved invoices); margin uses snapshotted line costs.
CREATE OR REPLACE VIEW ui.report_monthly AS
WITH months AS (
  SELECT date_trunc('month', issued_at)::date AS m FROM app.invoices WHERE issued_at IS NOT NULL
  UNION SELECT date_trunc('month', paid_on)::date FROM app.customer_payments
  UNION SELECT date_trunc('month', purchased_on)::date FROM app.purchases
  UNION SELECT date_trunc('month', sold_on)::date FROM app.sales
  UNION SELECT date_trunc('month', spent_on)::date FROM app.expenses
  UNION SELECT date_trunc('month', paid_on)::date FROM app.worker_payments
  UNION SELECT date_trunc('month', paid_on)::date FROM app.supplier_payments
)
SELECT m AS month,
  (SELECT COALESCE(sum(total_ht),0) FROM app.invoices
    WHERE status IN ('approved','credited')
      AND date_trunc('month', issued_at)::date = m) AS invoiced_ht,
  (SELECT COALESCE(sum(total_ttc),0) FROM app.invoices
    WHERE status IN ('approved','credited')
      AND date_trunc('month', issued_at)::date = m) AS invoiced_ttc,
  (SELECT COALESCE(sum(amount),0) FROM app.customer_payments
    WHERE date_trunc('month', paid_on)::date = m) AS cash_in,
  (SELECT COALESCE(sum(amount),0) FROM app.supplier_payments
    WHERE date_trunc('month', paid_on)::date = m)
+ (SELECT COALESCE(sum(amount),0) FROM app.worker_payments
    WHERE date_trunc('month', paid_on)::date = m)
+ (SELECT COALESCE(sum(amount),0) FROM app.expenses
    WHERE date_trunc('month', spent_on)::date = m) AS cash_out,
  (SELECT COALESCE(sum(total),0) FROM app.purchases
    WHERE date_trunc('month', purchased_on)::date = m) AS purchases_total,
  (SELECT COALESCE(sum(total),0) FROM app.sales
    WHERE date_trunc('month', sold_on)::date = m) AS sales_total,
  (SELECT COALESCE(sum(i.quantity * (i.unit_price - i.unit_cost)),0)
     FROM app.sale_items i JOIN app.sales s ON s.id = i.sale_id
    WHERE date_trunc('month', s.sold_on)::date = m) AS sales_margin,
  (SELECT COALESCE(sum(amount),0) FROM app.expenses
    WHERE date_trunc('month', spent_on)::date = m) AS expenses_total,
  (SELECT COALESCE(sum(amount),0) FROM app.worker_payments
    WHERE date_trunc('month', paid_on)::date = m) AS worker_taken
FROM months ORDER BY m DESC;

-- Quick search for the top bar: plate, phone, or name. Returns a jsonb
-- array of {kind, id, title, detail, screen}; empty query returns [].
CREATE OR REPLACE FUNCTION api.search(p_query text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
  -- Escape LIKE wildcards in the user query; deterministic order before LIMIT.
  WITH q AS (
    SELECT '%' || replace(replace(replace(btrim(COALESCE(p_query,'')),
               '\', '\'), '%', '\%'), '_', '\_') || '%' AS pat,
           btrim(COALESCE(p_query,'')) AS raw
  )
  SELECT CASE WHEN (SELECT raw FROM q) = '' THEN '[]'::jsonb
  ELSE COALESCE((SELECT jsonb_agg(x ORDER BY kind, title, id) FROM (
    SELECT 'customer' AS kind, name AS title, id,
           jsonb_build_object('kind','customer','id',id,'title',name,
             'detail',COALESCE(phone,''),'screen','customers') AS x
      FROM app.customers, q
     WHERE deleted_at IS NULL
       AND (name ILIKE q.pat ESCAPE '\' OR phone ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'vehicle', v.make || ' ' || v.model || ' — ' || v.plate, v.id,
           jsonb_build_object('kind','vehicle','id',v.id,
             'title',v.make || ' ' || v.model || ' — ' || v.plate,
             'detail',c.name || COALESCE(' · ' || c.phone,''),'screen','customers')
      FROM app.vehicles v JOIN app.customers c ON c.id = v.customer_id, q
     WHERE v.deleted_at IS NULL
       AND (v.plate ILIKE q.pat ESCAPE '\'
            OR (v.make || ' ' || v.model) ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'product', name, id,
           jsonb_build_object('kind','product','id',id,'title',name,
             'detail',COALESCE(sku,''),'screen','stock')
      FROM app.products, q
     WHERE deleted_at IS NULL
       AND (name ILIKE q.pat ESCAPE '\' OR sku ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'worker', name, id,
           jsonb_build_object('kind','worker','id',id,'title',name,
             'detail',COALESCE(phone,''),'screen','workers')
      FROM app.workers, q
     WHERE deleted_at IS NULL AND name ILIKE q.pat ESCAPE '\'
    ORDER BY kind, title, id
    LIMIT 20) s), '[]'::jsonb) END;
$$;

-- Grant explicitly (no blanket default EXECUTE for api functions).
GRANT SELECT ON ui.settings, ui.suppliers, ui.vehicles, ui.purchases,
  ui.sales, ui.expenses, ui.attachments, ui.worker_statements,
  ui.report_monthly TO garage_ui;
GRANT EXECUTE ON FUNCTION api.search(text) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 6) WHERE id = 1;

COMMIT;
