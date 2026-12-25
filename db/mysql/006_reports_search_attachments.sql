-- Garage Manager — reports, quick search, attachments, settings (migration 006)
-- Port of db/postgres/006_reports_search_attachments.sql.

USE garage_ui;

-- Settings the UI may read (never the owner password hash).
CREATE OR REPLACE VIEW garage_ui.settings AS
SELECT workshop_name, logo_path, rc, nif, nis, language, timezone,
       tva_services, tva_goods, standard_hours, week_start,
       payment_methods, backup_destination, backup_keep, schema_version
FROM garage_app.settings WHERE id = 1;

CREATE OR REPLACE VIEW garage_ui.suppliers AS
SELECT id, name, phone, address FROM garage_app.suppliers WHERE deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.vehicles AS
SELECT v.id, v.customer_id, c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.year, v.plate
FROM garage_app.vehicles v
JOIN garage_app.customers c ON c.id = v.customer_id
WHERE v.deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.purchases AS
SELECT p.id, p.number, p.year, p.supplier_id, s.name AS supplier_name,
       p.purchased_on, p.total, p.status, p.notes,
       (SELECT COUNT(*) FROM garage_app.purchase_items i
         WHERE i.purchase_id = p.id) AS items_count
FROM garage_app.purchases p
JOIN garage_app.suppliers s ON s.id = p.supplier_id
ORDER BY p.purchased_on DESC, p.number DESC;

CREATE OR REPLACE VIEW garage_ui.sales AS
SELECT s.id, s.number, s.year, s.customer_id, c.name AS customer_name,
       s.sold_on, s.total, s.status,
       (SELECT COUNT(*) FROM garage_app.sale_items i
         WHERE i.sale_id = s.id) AS items_count,
       (SELECT COALESCE(SUM(i.quantity * i.unit_cost), 0)
          FROM garage_app.sale_items i WHERE i.sale_id = s.id) AS total_cost
FROM garage_app.sales s
LEFT JOIN garage_app.customers c ON c.id = s.customer_id
ORDER BY s.sold_on DESC, s.number DESC;

CREATE OR REPLACE VIEW garage_ui.expenses AS
SELECT id, category, spent_on, amount, notes FROM garage_app.expenses
ORDER BY spent_on DESC, created_at DESC;

CREATE OR REPLACE VIEW garage_ui.attachments AS
SELECT a.id, a.owner_type, a.owner_id, a.file_path, a.mime_type,
       a.size_bytes, a.sha256, a.description, a.created_at,
       CASE a.owner_type
         WHEN 'customer'   THEN (SELECT name FROM garage_app.customers
                                  WHERE id = a.owner_id)
         WHEN 'vehicle'    THEN (SELECT plate FROM garage_app.vehicles
                                  WHERE id = a.owner_id)
         WHEN 'work_order' THEN (SELECT CONCAT(year, '/', number)
                                   FROM garage_app.work_orders
                                  WHERE id = a.owner_id)
         WHEN 'product'    THEN (SELECT name FROM garage_app.products
                                  WHERE id = a.owner_id)
         WHEN 'purchase'   THEN (SELECT CONCAT(year, '/', number)
                                   FROM garage_app.purchases
                                  WHERE id = a.owner_id)
       END AS owner_label
FROM garage_app.attachments a WHERE a.deleted_at IS NULL
ORDER BY a.created_at DESC;

CREATE OR REPLACE VIEW garage_ui.worker_statements AS
SELECT st.id, st.worker_id, w.name AS worker_name, st.month, st.pay_type,
       st.base_amount, st.absence_deduction, st.overtime_hours,
       st.overtime_amount, st.bonuses, st.taken, st.remaining, st.closed_at
FROM garage_app.worker_monthly_statements st
JOIN garage_app.workers w ON w.id = st.worker_id
ORDER BY st.month DESC, w.name;

-- One row per month that has any activity. Cash (payments) stays separate
-- from accrual (approved invoices); margin uses snapshotted line costs.
-- MySQL views cannot contain a subquery/CTE in FROM, so the month list is a
-- helper view and report_monthly reads it with scalar subqueries.
CREATE OR REPLACE VIEW garage_ui.report_months AS
SELECT CAST(DATE_FORMAT(issued_at, '%Y-%m-01') AS DATE) AS month
  FROM garage_app.invoices WHERE issued_at IS NOT NULL
UNION SELECT CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE)
  FROM garage_app.customer_payments
UNION SELECT CAST(DATE_FORMAT(purchased_on, '%Y-%m-01') AS DATE)
  FROM garage_app.purchases
UNION SELECT CAST(DATE_FORMAT(sold_on, '%Y-%m-01') AS DATE)
  FROM garage_app.sales
UNION SELECT CAST(DATE_FORMAT(spent_on, '%Y-%m-01') AS DATE)
  FROM garage_app.expenses
UNION SELECT CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE)
  FROM garage_app.worker_payments
UNION SELECT CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE)
  FROM garage_app.supplier_payments;

CREATE OR REPLACE VIEW garage_ui.report_monthly AS
SELECT m.month AS month,
  (SELECT COALESCE(SUM(total_ht),0) FROM garage_app.invoices
    WHERE status IN ('approved','credited')
      AND CAST(DATE_FORMAT(issued_at, '%Y-%m-01') AS DATE) = m.month) AS invoiced_ht,
  (SELECT COALESCE(SUM(total_ttc),0) FROM garage_app.invoices
    WHERE status IN ('approved','credited')
      AND CAST(DATE_FORMAT(issued_at, '%Y-%m-01') AS DATE) = m.month) AS invoiced_ttc,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.customer_payments
    WHERE CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE) = m.month) AS cash_in,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.supplier_payments
    WHERE CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE) = m.month)
+ (SELECT COALESCE(SUM(amount),0) FROM garage_app.worker_payments
    WHERE CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE) = m.month)
+ (SELECT COALESCE(SUM(amount),0) FROM garage_app.expenses
    WHERE CAST(DATE_FORMAT(spent_on, '%Y-%m-01') AS DATE) = m.month) AS cash_out,
  (SELECT COALESCE(SUM(total),0) FROM garage_app.purchases
    WHERE CAST(DATE_FORMAT(purchased_on, '%Y-%m-01') AS DATE) = m.month) AS purchases_total,
  (SELECT COALESCE(SUM(total),0) FROM garage_app.sales
    WHERE CAST(DATE_FORMAT(sold_on, '%Y-%m-01') AS DATE) = m.month) AS sales_total,
  (SELECT COALESCE(SUM(i.quantity * (i.unit_price - i.unit_cost)),0)
     FROM garage_app.sale_items i
     JOIN garage_app.sales s ON s.id = i.sale_id
    WHERE CAST(DATE_FORMAT(s.sold_on, '%Y-%m-01') AS DATE) = m.month) AS sales_margin,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.expenses
    WHERE CAST(DATE_FORMAT(spent_on, '%Y-%m-01') AS DATE) = m.month) AS expenses_total,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.worker_payments
    WHERE CAST(DATE_FORMAT(paid_on, '%Y-%m-01') AS DATE) = m.month) AS worker_taken
FROM garage_ui.report_months m ORDER BY m.month DESC;

-- Quick search for the top bar: plate, phone, or name. Returns a JSON array
-- of {kind, id, title, detail, screen}; empty query returns [].
-- LIKE under utf8mb4_unicode_ci is case-insensitive, matching ILIKE.
-- Kept as a stored function (read-only) so callers can SELECT it directly;
-- JSON_ARRAYAGG element order is unspecified in MySQL.
DELIMITER $$

DROP FUNCTION IF EXISTS garage_api.search$$
CREATE FUNCTION garage_api.search(p_query VARCHAR(255))
    RETURNS JSON NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v_result JSON;
    IF p_query IS NULL OR TRIM(p_query) = '' THEN
        RETURN CAST('[]' AS JSON);
    END IF;
    SELECT COALESCE(JSON_ARRAYAGG(x), CAST('[]' AS JSON)) INTO v_result FROM (
        SELECT JSON_OBJECT('kind','customer','id',id,'title',name,
                 'detail',COALESCE(phone,''),'screen','customers') AS x
          FROM garage_app.customers
         WHERE deleted_at IS NULL
           AND (name LIKE CONCAT('%', p_query, '%')
                OR phone LIKE CONCAT('%', p_query, '%'))
        UNION ALL
        SELECT JSON_OBJECT('kind','vehicle','id',v.id,
                 'title',CONCAT(v.make, ' ', v.model, ' — ', v.plate),
                 'detail',CONCAT(c.name, COALESCE(CONCAT(' · ', c.phone), '')),
                 'screen','customers')
          FROM garage_app.vehicles v
          JOIN garage_app.customers c ON c.id = v.customer_id
         WHERE v.deleted_at IS NULL
           AND (v.plate LIKE CONCAT('%', p_query, '%')
                OR CONCAT(v.make, ' ', v.model) LIKE CONCAT('%', p_query, '%'))
        UNION ALL
        SELECT JSON_OBJECT('kind','product','id',id,'title',name,
                 'detail',COALESCE(sku,''),'screen','stock')
          FROM garage_app.products
         WHERE deleted_at IS NULL
           AND (name LIKE CONCAT('%', p_query, '%')
                OR sku LIKE CONCAT('%', p_query, '%'))
        UNION ALL
        SELECT JSON_OBJECT('kind','worker','id',id,'title',name,
                 'detail',COALESCE(phone,''),'screen','workers')
          FROM garage_app.workers
         WHERE deleted_at IS NULL AND name LIKE CONCAT('%', p_query, '%')
        LIMIT 20) s;
    RETURN v_result;
END$$

DELIMITER ;

-- Database-level grants from 005 already cover these; grant explicitly anyway
-- so 006 also works if 005's grants were narrowed.
GRANT SELECT ON garage_ui.settings TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.suppliers TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.vehicles TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.purchases TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.sales TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.expenses TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.attachments TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.worker_statements TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.report_monthly TO 'garage_ui'@'localhost';
GRANT EXECUTE ON FUNCTION garage_api.search TO 'garage_ui'@'localhost';
