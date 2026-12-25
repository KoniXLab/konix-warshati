-- Garage Manager — UI views, verification, permissions (migration 005)
-- Port of db/postgres/005_views_verify.sql. Views live in garage_ui and run
-- with their creator's rights (SQL SECURITY DEFINER, the default), so the
-- garage_ui user needs SELECT on garage_ui.* only, never on garage_app.

USE garage_ui;

CREATE OR REPLACE VIEW garage_ui.stock AS
SELECT p.id, p.name, p.sku, p.sale_price,
       garage_api.product_cost(p.id) AS unit_cost,
       garage_api.stock_balance(p.id) AS balance, p.min_stock,
       ROUND(garage_api.stock_balance(p.id) * garage_api.product_cost(p.id), 2) AS stock_value,
       (garage_api.stock_balance(p.id) < 0) AS is_negative,
       (garage_api.stock_balance(p.id) <= p.min_stock) AS is_low
FROM garage_app.products p WHERE p.deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.current_repairs AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at,
       w.ready_at, w.delivered_at,
       c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.plate,
       (SELECT GROUP_CONCAT(wk.name ORDER BY wk.name SEPARATOR ', ')
          FROM garage_app.work_order_workers ww
          JOIN garage_app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT SUM(quantity * customer_price)
                   FROM garage_app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT SUM(quantity * unit_price)
                   FROM garage_app.work_order_products p
                  WHERE p.work_order_id = w.id), 0) AS total_ht
FROM garage_app.work_orders w
JOIN garage_app.customers c ON c.id = w.customer_id
JOIN garage_app.vehicles v ON v.id = w.vehicle_id
WHERE w.status IN ('open','in_repair','waiting_part','ready');

-- ORDER BY inside a view is kept for parity but MySQL may ignore it without
-- LIMIT: callers that need queue order should repeat it in their SELECT.
CREATE OR REPLACE VIEW garage_ui.scheduled_repairs AS
SELECT a.id, a.starts_at, a.duration_minutes, a.reason, a.priority, a.status,
       a.queue_position,
       (SELECT COUNT(*) FROM garage_app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       c.name AS customer_name, c.phone AS customer_phone, v.make, v.model, v.plate
FROM garage_app.appointments a
JOIN garage_app.customers c ON c.id = a.customer_id
JOIN garage_app.vehicles v ON v.id = a.vehicle_id
WHERE a.status IN ('booked','arrived')
ORDER BY DATE(a.starts_at), a.queue_position IS NULL, a.queue_position,
         CASE a.priority WHEN 'urgent' THEN 0 ELSE 1 END, a.starts_at;

CREATE OR REPLACE VIEW garage_ui.invoice_balances AS
SELECT i.id, i.number, i.year, i.customer_id, i.status, i.with_tva,
       i.total_ht, i.tva_services_amount, i.tva_goods_amount, i.total_ttc, i.issued_at,
       COALESCE((SELECT SUM(amount) FROM garage_app.customer_payment_allocations al
                  WHERE al.invoice_id = i.id), 0) AS paid,
       i.total_ttc - COALESCE((SELECT SUM(amount)
                                 FROM garage_app.customer_payment_allocations al
                                WHERE al.invoice_id = i.id), 0) AS remaining
FROM garage_app.invoices i;

CREATE OR REPLACE VIEW garage_ui.customer_balances AS
SELECT c.id, c.name, c.phone,
       COALESCE((SELECT SUM(remaining) FROM garage_ui.invoice_balances b
                  WHERE b.customer_id = c.id AND b.status = 'approved'), 0) AS debt
FROM garage_app.customers c WHERE c.deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.worker_today AS
SELECT wk.id, wk.name,
       a.status, a.check_in, a.check_out,
       CASE WHEN a.id IS NOT NULL THEN garage_api.attendance_overtime(a.id) END
           AS overtime_hours
FROM garage_app.workers wk
LEFT JOIN garage_app.worker_attendance a
       ON a.worker_id = wk.id AND a.work_date = CURRENT_DATE
WHERE wk.deleted_at IS NULL AND wk.active;

-- COLLATE pins every UNION branch to the tables' collation; literals and
-- CAST(... AS CHAR) would otherwise take the connection collation and
-- MySQL rejects the UNION with "illegal mix of collations".
CREATE OR REPLACE VIEW garage_ui.alerts AS
SELECT 'negative_stock' COLLATE utf8mb4_unicode_ci AS kind,
       id COLLATE utf8mb4_unicode_ci AS entity_id,
       CONCAT(name, ': ', balance) COLLATE utf8mb4_unicode_ci AS detail
  FROM garage_ui.stock WHERE is_negative
UNION ALL
SELECT 'low_stock' COLLATE utf8mb4_unicode_ci, id COLLATE utf8mb4_unicode_ci,
       CONCAT(name, ': ', balance) COLLATE utf8mb4_unicode_ci
  FROM garage_ui.stock WHERE is_low AND NOT is_negative
UNION ALL
SELECT 'missing_checkout' COLLATE utf8mb4_unicode_ci,
       worker_id COLLATE utf8mb4_unicode_ci,
       CAST(work_date AS CHAR) COLLATE utf8mb4_unicode_ci
  FROM garage_app.worker_attendance
 WHERE status IN ('present','half_day') AND check_out IS NULL
   AND work_date < CURRENT_DATE
UNION ALL
SELECT 'ready_not_delivered' COLLATE utf8mb4_unicode_ci,
       id COLLATE utf8mb4_unicode_ci,
       CONCAT(plate, ' ready since ', ready_at) COLLATE utf8mb4_unicode_ci
  FROM garage_ui.current_repairs WHERE status = 'ready'
UNION ALL
SELECT 'old_unpaid_invoice' COLLATE utf8mb4_unicode_ci,
       id COLLATE utf8mb4_unicode_ci,
       CONCAT(year, '/', number, ': ', remaining) COLLATE utf8mb4_unicode_ci
  FROM garage_ui.invoice_balances
 WHERE status = 'approved' AND remaining > 0
   AND issued_at < NOW() - INTERVAL 30 DAY
UNION ALL
SELECT 'overdue_appointment' COLLATE utf8mb4_unicode_ci,
       id COLLATE utf8mb4_unicode_ci,
       CONCAT(plate, ' at ', starts_at) COLLATE utf8mb4_unicode_ci
  FROM garage_ui.scheduled_repairs WHERE starts_at < NOW();

CREATE OR REPLACE VIEW garage_ui.dashboard_today AS
SELECT
  (SELECT COUNT(*) FROM garage_ui.current_repairs
    WHERE status IN ('open','in_repair')) AS repairs_in_progress,
  (SELECT COUNT(*) FROM garage_ui.current_repairs
    WHERE status = 'waiting_part') AS waiting_for_part,
  (SELECT COUNT(*) FROM garage_ui.current_repairs
    WHERE status = 'ready') AS ready_not_delivered,
  (SELECT COUNT(*) FROM garage_ui.scheduled_repairs
    WHERE DATE(starts_at) = CURRENT_DATE) AS scheduled_today,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.customer_payments
    WHERE paid_on = CURRENT_DATE) AS cash_in_today,
  (SELECT COALESCE(SUM(amount),0) FROM garage_app.supplier_payments
    WHERE paid_on = CURRENT_DATE)
+ (SELECT COALESCE(SUM(amount),0) FROM garage_app.worker_payments
    WHERE paid_on = CURRENT_DATE)
+ (SELECT COALESCE(SUM(amount),0) FROM garage_app.expenses
    WHERE spent_on = CURRENT_DATE) AS cash_out_today,
  (SELECT COALESCE(SUM(debt),0) FROM garage_ui.customer_balances) AS customer_debt,
  (SELECT COUNT(*) FROM garage_ui.worker_today
    WHERE status IN ('present','half_day')) AS workers_present,
  (SELECT COUNT(*) FROM garage_ui.worker_today
    WHERE status = 'absent') AS workers_absent,
  (SELECT COUNT(*) FROM garage_ui.alerts) AS alerts_count;

CREATE OR REPLACE VIEW garage_ui.audit_trail AS
SELECT seq, event_type, entity_type, entity_id, payload, created_at
FROM garage_app.domain_events ORDER BY seq DESC;

-- items is a JSON array of item objects. MySQL JSON_ARRAYAGG has no ORDER BY
-- (unlike PostgreSQL jsonb_agg ... ORDER BY), so item order is unspecified.
CREATE OR REPLACE VIEW garage_ui.invoice_print AS
SELECT i.id, i.number, i.year, i.customer_id, i.work_order_id, i.sale_id,
       i.issued_at, i.with_tva, i.tva_services_rate, i.tva_goods_rate,
       i.total_ht, i.tva_services_amount, i.tva_goods_amount, i.total_ttc,
       i.status, i.corrects_invoice_id, i.created_at,
       c.name AS customer_name, c.phone AS customer_phone,
       c.address AS customer_address,
       s.workshop_name, s.rc, s.nif, s.nis,
       (SELECT JSON_ARRAYAGG(JSON_OBJECT(
                   'id', it.id, 'invoice_id', it.invoice_id, 'kind', it.kind,
                   'description', it.description, 'quantity', it.quantity,
                   'unit_price_ht', it.unit_price_ht, 'tva_rate', it.tva_rate,
                   'line_ht', it.line_ht, 'line_tva', it.line_tva))
          FROM garage_app.invoice_items it WHERE it.invoice_id = i.id) AS items
FROM garage_app.invoices i
JOIN garage_app.customers c ON c.id = i.customer_id
CROSS JOIN garage_app.settings s;

-- ---------- verification: reports discrepancies, never silently fixes ----------
-- Returns one result set (check_name, entity_id, detail); empty = healthy.
-- Uses a temporary table, which implicitly commits in MySQL: call it outside
-- any transaction (it is read-only apart from the temp table).
DELIMITER $$

DROP PROCEDURE IF EXISTS garage_api.verify_all$$
CREATE PROCEDURE garage_api.verify_all()
    READS SQL DATA
BEGIN
    DECLARE v_prev CHAR(64) DEFAULT REPEAT('0', 64);
    DECLARE v_expect CHAR(64);
    DECLARE v_seq BIGINT;
    DECLARE v_type VARCHAR(64);
    DECLARE v_entity VARCHAR(64);
    DECLARE v_entity_id CHAR(36);
    DECLARE v_payload JSON;
    DECLARE v_prev_hash CHAR(64);
    DECLARE v_hash CHAR(64);
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur CURSOR FOR
        SELECT seq, event_type, entity_type, entity_id, payload, prev_hash, hash
          FROM garage_app.domain_events ORDER BY seq;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;

    DROP TEMPORARY TABLE IF EXISTS _gm_verify;
    CREATE TEMPORARY TABLE _gm_verify (
        check_name VARCHAR(64), entity_id CHAR(36), detail TEXT
    );

    -- invoice totals vs items
    INSERT INTO _gm_verify
    SELECT 'invoice_total_mismatch', i.id,
           CONCAT('total_ht ', i.total_ht, ' vs items ',
                  COALESCE(SUM(it.line_ht), 0))
      FROM garage_app.invoices i
      LEFT JOIN garage_app.invoice_items it ON it.invoice_id = i.id
     WHERE i.status <> 'draft'
     GROUP BY i.id, i.total_ht
    HAVING i.total_ht <> COALESCE(SUM(it.line_ht), 0);

    -- allocations never exceed payment or invoice
    INSERT INTO _gm_verify
    SELECT 'allocation_exceeds_payment', p.id,
           CONCAT(SUM(al.amount), ' > ', p.amount)
      FROM garage_app.customer_payments p
      JOIN garage_app.customer_payment_allocations al ON al.payment_id = p.id
     GROUP BY p.id, p.amount HAVING SUM(al.amount) > p.amount;

    INSERT INTO _gm_verify
    SELECT 'allocation_exceeds_invoice', b.id, CONCAT(b.paid, ' > ', b.total_ttc)
      FROM garage_ui.invoice_balances b
     WHERE b.status = 'approved' AND b.paid > b.total_ttc;

    -- provisional costs still waiting for a covering purchase
    INSERT INTO _gm_verify
    SELECT 'provisional_cost_waiting', product_id,
           CONCAT('provisional qty ', SUM(provisional_qty))
      FROM (SELECT product_id, provisional_qty FROM garage_app.sale_items
             WHERE provisional_qty > 0
            UNION ALL
            SELECT product_id, provisional_qty FROM garage_app.work_order_products
             WHERE provisional_qty > 0) x
     GROUP BY product_id;

    -- missing check-outs block month closing
    INSERT INTO _gm_verify
    SELECT 'missing_checkout', worker_id, CONCAT(COUNT(*), ' day(s)')
      FROM garage_app.worker_attendance
     WHERE status IN ('present','half_day') AND check_out IS NULL
       AND work_date < CURRENT_DATE
     GROUP BY worker_id;

    -- event hash chain integrity (same formula as log_event)
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_seq, v_type, v_entity, v_entity_id,
                       v_payload, v_prev_hash, v_hash;
        IF v_done THEN LEAVE read_loop; END IF;
        IF v_prev_hash <> v_prev THEN
            INSERT INTO _gm_verify VALUES
                ('event_chain_broken', v_entity_id,
                 CONCAT('seq ', v_seq, ' prev_hash mismatch'));
        END IF;
        SET v_expect = SHA2(CONCAT(v_prev_hash, '|', v_type, '|', v_entity, '|',
                                   COALESCE(v_entity_id, ''), '|',
                                   CAST(v_payload AS CHAR)), 256);
        IF v_expect <> v_hash THEN
            INSERT INTO _gm_verify VALUES
                ('event_hash_mismatch', v_entity_id, CONCAT('seq ', v_seq));
        END IF;
        SET v_prev = v_hash;
    END LOOP;
    CLOSE cur;

    SELECT check_name, entity_id, detail FROM _gm_verify;
    DROP TEMPORARY TABLE _gm_verify;
END$$

DELIMITER ;

-- ---------- permissions: UI executes procedures and reads views only ----------
-- CHANGE THE PASSWORD before any real use. Routines and views must be created
-- by the owner account (their definer); garage_ui itself gets no access to
-- garage_app tables at all.
CREATE USER IF NOT EXISTS 'garage_ui'@'localhost'
    IDENTIFIED BY 'CHANGE_ME_garage_ui_password';
GRANT EXECUTE ON garage_api.* TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.* TO 'garage_ui'@'localhost';
