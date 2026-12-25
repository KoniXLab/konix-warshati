-- 028: dashboard alerts (dear, 23 Dec 2026).
--
-- api.dashboard_alerts(p_limit): ONE bounded call for the dashboard
-- alerts section -- a count plus the top N rows per group, never a
-- whole view. Thresholds reuse the existing ui.alerts logic (005):
--   * appointments: still booked/arrived, overdue + today + next
--     7 days (ui.scheduled_repairs, starts_at < CURRENT_DATE + 8);
--     overdue = starts_at < now() (ui.alerts overdue_appointment).
--   * low stock: ui.stock.is_low (balance <= min_stock), which
--     includes negative stock (ui.alerts low_stock/negative_stock).
--   * old debts: approved invoice, remaining > 0, issued more than
--     30 days ago (ui.alerts old_unpaid_invoice).
-- p_limit is clamped to 1..20 (default 5).

BEGIN;

CREATE INDEX IF NOT EXISTS appointments_status_starts_idx
    ON app.appointments(status, starts_at);
CREATE INDEX IF NOT EXISTS invoices_status_issued_idx
    ON app.invoices(status, issued_at);

CREATE OR REPLACE FUNCTION api.dashboard_alerts(p_limit int DEFAULT 5)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, ui, public AS $$
DECLARE
    v_limit int := LEAST(GREATEST(COALESCE(p_limit, 5), 1), 20);
    v_appt jsonb; v_stock jsonb; v_debts jsonb;
BEGIN
    SELECT jsonb_build_object(
        'total',   count(*),
        'overdue', count(*) FILTER (WHERE starts_at < now()),
        'today',   count(*) FILTER (WHERE starts_at::date = CURRENT_DATE),
        'rows', COALESCE((SELECT jsonb_agg(to_jsonb(r) ORDER BY r.starts_at)
                            FROM (SELECT id, job_id, starts_at, reason,
                                         priority, status, customer_name,
                                         make, model, plate
                                    FROM ui.scheduled_repairs
                                   WHERE starts_at < CURRENT_DATE + 8
                                   ORDER BY starts_at
                                   LIMIT v_limit) r), '[]'::jsonb))
      INTO v_appt
      FROM ui.scheduled_repairs
     WHERE starts_at < CURRENT_DATE + 8;

    SELECT jsonb_build_object(
        'total',    count(*),
        'negative', count(*) FILTER (WHERE is_negative),
        'rows', COALESCE((SELECT jsonb_agg(to_jsonb(r)
                                            ORDER BY r.balance, r.name)
                            FROM (SELECT id, name, sku, balance, min_stock,
                                         is_negative
                                    FROM ui.stock
                                   WHERE is_low
                                   ORDER BY balance, name
                                   LIMIT v_limit) r), '[]'::jsonb))
      INTO v_stock
      FROM ui.stock
     WHERE is_low;

    SELECT jsonb_build_object(
        'total',           count(*),
        'total_remaining', COALESCE(sum(remaining), 0),
        'rows', COALESCE((SELECT jsonb_agg(to_jsonb(r)
                                            ORDER BY r.issued_at)
                            FROM (SELECT id, year, number, customer_id,
                                         customer_name, remaining, issued_at,
                                         (CURRENT_DATE
                                          - issued_at::date) AS age_days
                                    FROM ui.invoice_balances
                                   WHERE status = 'approved'
                                     AND remaining > 0
                                     AND issued_at < now()
                                                     - interval '30 days'
                                   ORDER BY issued_at
                                   LIMIT v_limit) r), '[]'::jsonb))
      INTO v_debts
      FROM ui.invoice_balances
     WHERE status = 'approved' AND remaining > 0
       AND issued_at < now() - interval '30 days';

    RETURN jsonb_build_object('appointments', v_appt,
                              'low_stock', v_stock,
                              'old_debts', v_debts);
END $$;

GRANT EXECUTE ON FUNCTION api.dashboard_alerts(int) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 28)
WHERE id = 1;

COMMIT;
