-- Garage Manager — UI views, verification, permissions (migration 005)
BEGIN;

-- Helper logic inlined (not api.product_cost/stock_balance calls) so the
-- view stays readable by garage_ui after helper EXECUTE is revoked.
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
WHERE p.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.current_repairs AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at, w.ready_at, w.delivered_at,
       c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.plate,
       (SELECT string_agg(wk.name, ', ' ORDER BY wk.name)
          FROM app.work_order_workers ww JOIN app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT sum(quantity * customer_price) FROM app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT sum(quantity * unit_price) FROM app.work_order_products p
                  WHERE p.work_order_id = w.id), 0) AS total_ht
FROM app.work_orders w
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
WHERE w.status IN ('open','in_repair','waiting_part','ready');

CREATE OR REPLACE VIEW ui.scheduled_repairs AS
SELECT a.id, a.starts_at, a.duration_minutes, a.reason, a.priority, a.status,
       a.queue_position,
       (SELECT count(*) FROM app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       c.name AS customer_name, c.phone AS customer_phone, v.make, v.model, v.plate
FROM app.appointments a
JOIN app.customers c ON c.id = a.customer_id
JOIN app.vehicles v ON v.id = a.vehicle_id
WHERE a.status IN ('booked','arrived')
ORDER BY a.starts_at::date, a.queue_position NULLS LAST,
         CASE a.priority WHEN 'urgent' THEN 0 ELSE 1 END, a.starts_at;

CREATE OR REPLACE VIEW ui.invoice_balances AS
SELECT i.id, i.number, i.year, i.customer_id, i.status, i.with_tva,
       i.total_ht, i.tva_services_amount, i.tva_goods_amount, i.total_ttc, i.issued_at,
       COALESCE((SELECT sum(amount) FROM app.customer_payment_allocations al
                  WHERE al.invoice_id = i.id), 0) AS paid,
       i.total_ttc - COALESCE((SELECT sum(amount) FROM app.customer_payment_allocations al
                                WHERE al.invoice_id = i.id), 0) AS remaining,
       c.name AS customer_name
FROM app.invoices i
JOIN app.customers c ON c.id = i.customer_id;

CREATE OR REPLACE VIEW ui.customer_balances AS
SELECT c.id, c.name, c.phone,
       COALESCE((SELECT sum(b.remaining) FROM ui.invoice_balances b
                  JOIN app.invoices i ON i.id = b.id
                  WHERE b.customer_id = c.id AND b.status = 'approved'
                    AND i.corrects_invoice_id IS NULL), 0) AS debt
FROM app.customers c WHERE c.deleted_at IS NULL;

-- Overtime inlined (same rules as api.attendance_overtime) so garage_ui
-- needs no EXECUTE on the helper to read this view.
CREATE OR REPLACE VIEW ui.worker_today AS
SELECT wk.id, wk.name,
       a.status, a.check_in, a.check_out,
       CASE WHEN a.id IS NULL THEN NULL
            WHEN a.status NOT IN ('present','half_day') THEN 0
            WHEN a.overtime_hours_override IS NOT NULL THEN a.overtime_hours_override
            WHEN a.check_in IS NULL OR a.check_out IS NULL THEN 0
            ELSE GREATEST(round((extract(epoch FROM (a.check_out - a.check_in)) / 3600.0
                - (SELECT COALESCE((standard_hours
                        ->> extract(dow FROM a.work_date)::int::text)::numeric, 8)
                     FROM app.settings WHERE id = 1)
                  / CASE WHEN a.status = 'half_day' THEN 2 ELSE 1 END)::numeric, 2), 0)
       END AS overtime_hours
FROM app.workers wk
LEFT JOIN app.worker_attendance a ON a.worker_id = wk.id AND a.work_date = CURRENT_DATE
WHERE wk.deleted_at IS NULL AND wk.active;

CREATE OR REPLACE VIEW ui.alerts AS
SELECT 'negative_stock' AS kind, id AS entity_id,
       name || ': ' || balance AS detail FROM ui.stock WHERE is_negative
UNION ALL
SELECT 'low_stock', id, name || ': ' || balance FROM ui.stock WHERE is_low AND NOT is_negative
UNION ALL
SELECT 'missing_checkout', worker_id, work_date::text
  FROM app.worker_attendance
 WHERE status IN ('present','half_day') AND check_out IS NULL AND work_date < CURRENT_DATE
UNION ALL
SELECT 'ready_not_delivered', id, plate || ' ready since ' || ready_at
  FROM ui.current_repairs WHERE status = 'ready'
UNION ALL
SELECT 'old_unpaid_invoice', id, year || '/' || number || ': ' || remaining
  FROM ui.invoice_balances
 WHERE status = 'approved' AND remaining > 0 AND issued_at < now() - interval '30 days'
UNION ALL
SELECT 'overdue_appointment', id, plate || ' at ' || starts_at
  FROM ui.scheduled_repairs WHERE starts_at < now();

CREATE OR REPLACE VIEW ui.dashboard_today AS
SELECT
  (SELECT count(*) FROM ui.current_repairs WHERE status IN ('open','in_repair')) AS repairs_in_progress,
  (SELECT count(*) FROM ui.current_repairs WHERE status = 'waiting_part') AS waiting_for_part,
  (SELECT count(*) FROM ui.current_repairs WHERE status = 'ready') AS ready_not_delivered,
  (SELECT count(*) FROM ui.scheduled_repairs WHERE starts_at::date = CURRENT_DATE) AS scheduled_today,
  (SELECT COALESCE(sum(amount),0) FROM app.customer_payments WHERE paid_on = CURRENT_DATE) AS cash_in_today,
  (SELECT COALESCE(sum(amount),0) FROM app.supplier_payments WHERE paid_on = CURRENT_DATE)
+ (SELECT COALESCE(sum(amount),0) FROM app.worker_payments   WHERE paid_on = CURRENT_DATE)
+ (SELECT COALESCE(sum(amount),0) FROM app.expenses          WHERE spent_on = CURRENT_DATE) AS cash_out_today,
  (SELECT COALESCE(sum(debt),0) FROM ui.customer_balances) AS customer_debt,
  (SELECT count(*) FROM ui.worker_today WHERE status IN ('present','half_day')) AS workers_present,
  (SELECT count(*) FROM ui.worker_today WHERE status = 'absent') AS workers_absent,
  (SELECT count(*) FROM ui.alerts) AS alerts_count;

CREATE OR REPLACE VIEW ui.audit_trail AS
SELECT seq, event_type, entity_type, entity_id, payload, created_at
FROM app.domain_events ORDER BY seq DESC;

CREATE OR REPLACE VIEW ui.invoice_print AS
SELECT i.*, c.name AS customer_name, c.phone AS customer_phone, c.address AS customer_address,
       s.workshop_name, s.rc, s.nif, s.nis,
       (SELECT jsonb_agg(to_jsonb(it) ORDER BY it.kind, it.description)
          FROM app.invoice_items it WHERE it.invoice_id = i.id) AS items
FROM app.invoices i
JOIN app.customers c ON c.id = i.customer_id
CROSS JOIN app.settings s;

-- ---------- verification: reports discrepancies, never silently fixes ----------
CREATE OR REPLACE FUNCTION api.verify_all()
RETURNS TABLE(check_name text, entity_id uuid, detail text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = app, api, ui, public AS $$
DECLARE r record; v_prev text := repeat('0',64); v_expect text;
BEGIN
    -- invoice totals vs items
    RETURN QUERY
    SELECT 'invoice_total_mismatch', i.id,
           'total_ht ' || i.total_ht || ' vs items ' || COALESCE(sum(it.line_ht),0)
      FROM app.invoices i LEFT JOIN app.invoice_items it ON it.invoice_id = i.id
     WHERE i.status <> 'draft'
     GROUP BY i.id, i.total_ht
    HAVING i.total_ht <> COALESCE(sum(it.line_ht),0);

    -- allocations never exceed payment or invoice
    RETURN QUERY
    SELECT 'allocation_exceeds_payment', p.id, sum(al.amount)::text || ' > ' || p.amount
      FROM app.customer_payments p JOIN app.customer_payment_allocations al ON al.payment_id = p.id
     GROUP BY p.id, p.amount HAVING sum(al.amount) > p.amount;

    RETURN QUERY
    SELECT 'allocation_exceeds_invoice', b.id, b.paid::text || ' > ' || b.total_ttc
      FROM ui.invoice_balances b
     WHERE b.status='approved' AND b.total_ttc > 0 AND b.paid > b.total_ttc;

    -- provisional costs still waiting for a covering purchase
    RETURN QUERY
    SELECT 'provisional_cost_waiting', product_id,
           'provisional qty ' || sum(provisional_qty)
      FROM (SELECT product_id, provisional_qty FROM app.sale_items WHERE provisional_qty > 0
            UNION ALL
            SELECT product_id, provisional_qty FROM app.work_order_products WHERE provisional_qty > 0) x
     GROUP BY product_id;

    -- missing check-outs block month closing
    RETURN QUERY
    SELECT 'missing_checkout', worker_id, count(*)::text || ' day(s)'
      FROM app.worker_attendance
     WHERE status IN ('present','half_day') AND check_out IS NULL AND work_date < CURRENT_DATE
     GROUP BY worker_id;

    -- event hash chain integrity
    FOR r IN SELECT * FROM app.domain_events ORDER BY seq LOOP
        IF r.prev_hash <> v_prev THEN
            RETURN QUERY SELECT 'event_chain_broken', r.entity_id,
                                'seq ' || r.seq || ' prev_hash mismatch';
        END IF;
        v_expect := encode(sha256(convert_to(r.prev_hash || '|' || r.event_type || '|' || r.entity_type ||
                           '|' || COALESCE(r.entity_id::text,'') || '|' || r.payload::text,
                           'UTF8')), 'hex');
        IF v_expect <> r.hash THEN
            RETURN QUERY SELECT 'event_hash_mismatch', r.entity_id, 'seq ' || r.seq;
        END IF;
        v_prev := r.hash;
    END LOOP;
    RETURN;
END $$;

-- ---------- permissions: UI executes procedures and reads views only ----------
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'garage_ui') THEN
        CREATE ROLE garage_ui LOGIN;
    END IF;
END $$;
REVOKE ALL ON SCHEMA app FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA app FROM PUBLIC;
GRANT USAGE ON SCHEMA api, ui TO garage_ui;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api TO garage_ui;
GRANT SELECT ON ALL TABLES IN SCHEMA ui TO garage_ui;
-- No blanket default EXECUTE for future api functions (helpers must stay
-- private); each migration grants its UI procedures explicitly / re-grants
-- all and re-revokes helpers. View SELECT default stays.
ALTER DEFAULT PRIVILEGES IN SCHEMA ui GRANT SELECT ON TABLES TO garage_ui;
-- Internal helpers are not UI-callable: SECURITY DEFINER procedures and
-- view-owner rights still reach them, direct garage_ui calls do not.
DO $$
DECLARE f record;
BEGIN
    FOR f IN SELECT p.oid::regprocedure AS sig
               FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'api'
                AND p.proname IN ('log_event','next_number','stock_out',
                    'reprice_provisional','ensure_job','assert_work_order_editable',
                    'assert_month_open','attendance_overtime','product_cost',
                    'stock_balance')
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, garage_ui', f.sig);
    END LOOP;
END $$;


UPDATE app.settings SET schema_version = GREATEST(schema_version, 5) WHERE id = 1;

COMMIT;
