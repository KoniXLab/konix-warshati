-- 010: admin password (settings.owner_password_hash) + worker month statement.
-- Critical UI operations (worker money/attendance edits) ask for the admin
-- password before editing; reading needs none. The password is only ever
-- stored as a salted SHA-256 hash ('salt:hash'), never logged or returned.
-- api.worker_month_stats is the read-only monthly statement behind the
-- worker popup: same math as close_worker_month (009), open or closed.

BEGIN;

-- ---------- admin password ----------
CREATE OR REPLACE FUNCTION api.admin_password_set()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
    SELECT COALESCE(owner_password_hash, '') <> '' FROM app.settings WHERE id = 1;
$$;

CREATE OR REPLACE FUNCTION api.verify_admin_password(p_password text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_stored text; v_salt text; v_hash text;
BEGIN
    IF p_password IS NULL THEN RETURN false; END IF;
    SELECT owner_password_hash INTO v_stored FROM app.settings WHERE id = 1;
    IF v_stored IS NULL OR position(':' IN v_stored) = 0 THEN RETURN false; END IF;
    v_salt := split_part(v_stored, ':', 1);
    v_hash := split_part(v_stored, ':', 2);
    RETURN encode(sha256((v_salt || p_password)::bytea), 'hex') = v_hash;
END $$;

CREATE OR REPLACE FUNCTION api.set_admin_password(p_current text, p_new text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_stored text; v_salt text;
BEGIN
    IF p_new IS NULL OR length(p_new) < 4 THEN
        RAISE EXCEPTION 'GM_ADMIN_PASSWORD_SHORT: admin password must be at least 4 characters';
    END IF;
    SELECT owner_password_hash INTO v_stored
      FROM app.settings WHERE id = 1 FOR UPDATE;
    IF COALESCE(v_stored, '') <> ''
       AND NOT api.verify_admin_password(p_current) THEN
        RAISE EXCEPTION 'GM_ADMIN_PASSWORD_WRONG: current admin password is incorrect';
    END IF;
    v_salt := gen_random_uuid()::text;
    UPDATE app.settings
       SET owner_password_hash =
           v_salt || ':' || encode(sha256((v_salt || p_new)::bytea), 'hex')
     WHERE id = 1;
    PERFORM api.log_event('admin.password_set', 'admin', NULL, '{}'::jsonb);
    RETURN true;
END $$;

-- ---------- worker monthly statement (read-only) ----------
CREATE OR REPLACE FUNCTION api.worker_month_stats(p_worker uuid, p_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_month date := date_trunc('month', p_month)::date;
    v_end date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    v_name text; r record;
    v_present numeric; v_absent numeric; v_ot_hours numeric;
    v_base numeric := 0; v_deduction numeric := 0; v_ot_amount numeric := 0;
    v_bonuses numeric; v_service numeric;
    v_advances numeric; v_payments numeric; v_taken numeric;
    v_remaining numeric;
BEGIN
    SELECT name INTO v_name FROM app.workers WHERE id = p_worker;

    SELECT * INTO r FROM app.worker_pay_rates
     WHERE worker_id = p_worker AND effective_from <= v_end
     ORDER BY effective_from DESC LIMIT 1;

    SELECT COALESCE(sum(CASE status WHEN 'present' THEN 1 WHEN 'half_day' THEN 0.5 ELSE 0 END), 0),
           COALESCE(sum(CASE status WHEN 'absent' THEN 1 WHEN 'unpaid_leave' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END), 0)
      INTO v_present, v_absent
      FROM app.worker_attendance
     WHERE worker_id = p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(api.attendance_overtime(id)), 0) INTO v_ot_hours
      FROM app.worker_attendance
     WHERE worker_id = p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(amount) FILTER (WHERE kind = 'bonus'), 0),
           COALESCE(sum(amount) FILTER (WHERE kind = 'service'), 0)
      INTO v_bonuses, v_service
      FROM app.worker_earnings
     WHERE worker_id = p_worker AND earned_on BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(amount) FILTER (WHERE kind = 'advance'), 0),
           COALESCE(sum(amount) FILTER (WHERE kind = 'payment'), 0)
      INTO v_advances, v_payments
      FROM app.worker_payments
     WHERE worker_id = p_worker AND paid_on BETWEEN v_month AND v_end;
    v_taken := v_advances + v_payments;

    -- No pay rate: base/deduction/overtime stay 0, operations still listed.
    IF r IS NOT NULL THEN
        v_ot_amount := round(v_ot_hours * r.overtime_hourly, 2);
        IF r.pay_type = 'monthly' THEN
            v_base := r.pay_rate;
            v_deduction := round(r.pay_rate / 26.0 * v_absent, 2);
        ELSIF r.pay_type = 'daily' THEN
            v_base := round(r.pay_rate * v_present, 2);
        ELSE -- per_service
            v_base := v_service;
        END IF;
    END IF;

    v_remaining := v_base - v_deduction + v_ot_amount + v_bonuses
                 + CASE WHEN r.pay_type = 'per_service' THEN 0 ELSE v_service END
                 - v_taken;

    RETURN jsonb_build_object(
        'worker_id', p_worker,
        'worker_name', v_name,
        'month', v_month,
        'pay_type', r.pay_type,
        'pay_rate', r.pay_rate,
        'present_days', v_present,
        'absent_days', v_absent,
        'overtime_hours', v_ot_hours,
        'overtime_amount', v_ot_amount,
        'base', v_base,
        'absence_deduction', v_deduction,
        'bonuses', v_bonuses,
        'advances', v_advances,
        'payments', v_payments,
        'taken', v_taken,
        'service_earnings', v_service,
        'remaining', v_remaining,
        'closed', EXISTS (SELECT 1 FROM app.worker_monthly_statements
                           WHERE worker_id = p_worker AND month = v_month),
        'bonus_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'earned_on', x->>'id')
            FROM (SELECT jsonb_build_object('id', id, 'earned_on', earned_on,
                        'amount', amount, 'notes', notes) AS x
                    FROM app.worker_earnings
                   WHERE worker_id = p_worker AND kind = 'bonus'
                     AND earned_on BETWEEN v_month AND v_end) b), '[]'::jsonb),
        'payment_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'paid_on', x->>'id')
            FROM (SELECT jsonb_build_object('id', id, 'paid_on', paid_on,
                        'amount', amount, 'kind', kind, 'method', method,
                        'notes', notes) AS x
                    FROM app.worker_payments
                   WHERE worker_id = p_worker
                     AND paid_on BETWEEN v_month AND v_end) p), '[]'::jsonb),
        'attendance_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'work_date')
            FROM (SELECT jsonb_build_object('work_date', work_date,
                        'status', status, 'check_in', check_in,
                        'check_out', check_out) AS x
                    FROM app.worker_attendance
                   WHERE worker_id = p_worker
                     AND work_date BETWEEN v_month AND v_end) a), '[]'::jsonb));
END $$;

GRANT EXECUTE ON FUNCTION api.admin_password_set(),
    api.verify_admin_password(text),
    api.set_admin_password(text, text),
    api.worker_month_stats(uuid, date) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 10) WHERE id = 1;

COMMIT;
