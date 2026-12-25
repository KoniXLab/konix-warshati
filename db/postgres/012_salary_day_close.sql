-- 012: salary formula + daily wage snapshots (dear's rules, 18 Dec 2026).
-- Settings: n work days/week, work start/end, coefficients, tolerance.
-- D_month = n*4+3, H = end-start (no lunch deduction).
-- Monthly: DailyRate=S/D, HourlyRate=DailyRate/H. Daily: rate, rate/H.
-- Per-service: hourly 0. Absence x absence_coeff (monthly only),
-- late+early-departure x late_coeff, overtime x overtime_coeff
-- (worker contract override beats settings). Tolerance window at
-- start/end is excluded from deduction and overtime; early arrival
-- is never overtime. Missing check-in = start, missing check-out = end.
-- No attendance row at day close = absent. Day wages are snapshotted
-- at close_day (or close_pending_days next morning) so later settings
-- changes do not rewrite history.

BEGIN;

-- ---------- settings ----------
ALTER TABLE app.settings
    ADD COLUMN IF NOT EXISTS work_days_per_week int NOT NULL DEFAULT 6
        CHECK (work_days_per_week BETWEEN 1 AND 7),
    ADD COLUMN IF NOT EXISTS work_start time NOT NULL DEFAULT '08:00',
    ADD COLUMN IF NOT EXISTS work_end   time NOT NULL DEFAULT '16:00',
    ADD COLUMN IF NOT EXISTS absence_coeff  numeric(6,3) NOT NULL DEFAULT 1.0
        CHECK (absence_coeff >= 0),
    ADD COLUMN IF NOT EXISTS late_coeff     numeric(6,3) NOT NULL DEFAULT 1.25
        CHECK (late_coeff >= 0),
    ADD COLUMN IF NOT EXISTS overtime_coeff numeric(6,3) NOT NULL DEFAULT 1.25
        CHECK (overtime_coeff >= 0),
    ADD COLUMN IF NOT EXISTS tolerance_minutes int NOT NULL DEFAULT 15
        CHECK (tolerance_minutes >= 0);

ALTER TABLE app.worker_pay_rates
    ADD COLUMN IF NOT EXISTS overtime_coeff numeric(6,3)
        CHECK (overtime_coeff IS NULL OR overtime_coeff >= 0);

CREATE TABLE IF NOT EXISTS app.worker_day_wages (
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    work_date date NOT NULL,
    status text NOT NULL,
    late_minutes int NOT NULL DEFAULT 0,
    early_minutes int NOT NULL DEFAULT 0,
    overtime_minutes int NOT NULL DEFAULT 0,
    absence_days numeric(4,1) NOT NULL DEFAULT 0,
    daily_rate numeric(14,4) NOT NULL DEFAULT 0,
    hourly_rate numeric(14,4) NOT NULL DEFAULT 0,
    absence_deduction numeric(14,2) NOT NULL DEFAULT 0,
    late_deduction numeric(14,2) NOT NULL DEFAULT 0,
    overtime_amount numeric(14,2) NOT NULL DEFAULT 0,
    computed_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (worker_id, work_date)
);

-- ---------- pay rate with optional overtime coefficient override ----------
DROP FUNCTION IF EXISTS api.set_worker_pay_rate(uuid, date, text, numeric, numeric);
CREATE OR REPLACE FUNCTION api.set_worker_pay_rate(p_worker uuid, p_effective_from date,
    p_pay_type text, p_pay_rate numeric, p_overtime_hourly numeric DEFAULT 0,
    p_overtime_coeff numeric DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    INSERT INTO app.worker_pay_rates(worker_id, effective_from, pay_type, pay_rate,
                                     overtime_hourly, overtime_coeff)
    VALUES (p_worker, p_effective_from, p_pay_type, p_pay_rate,
            p_overtime_hourly, p_overtime_coeff)
    ON CONFLICT (worker_id, effective_from) DO UPDATE
        SET pay_type=EXCLUDED.pay_type, pay_rate=EXCLUDED.pay_rate,
            overtime_hourly=EXCLUDED.overtime_hourly,
            overtime_coeff=EXCLUDED.overtime_coeff
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.pay_rate_set','worker',p_worker,
        jsonb_build_object('effective_from',p_effective_from,'pay_type',p_pay_type,
                           'pay_rate',p_pay_rate,'overtime_hourly',p_overtime_hourly,
                           'overtime_coeff',p_overtime_coeff));
    RETURN v_id;
END $$;

-- ---------- settings patch + view ----------
CREATE OR REPLACE FUNCTION api.update_settings(p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old jsonb;
BEGIN
    SELECT to_jsonb(s) - 'owner_password_hash' INTO v_old FROM app.settings s WHERE id=1;
    UPDATE app.settings SET
        workshop_name = COALESCE(p_patch->>'workshop_name', workshop_name),
        rc  = CASE WHEN p_patch ? 'rc'  THEN p_patch->>'rc'  ELSE rc  END,
        nif = CASE WHEN p_patch ? 'nif' THEN p_patch->>'nif' ELSE nif END,
        nis = CASE WHEN p_patch ? 'nis' THEN p_patch->>'nis' ELSE nis END,
        language = COALESCE(p_patch->>'language', language),
        tva_services = COALESCE((p_patch->>'tva_services')::numeric, tva_services),
        tva_goods    = COALESCE((p_patch->>'tva_goods')::numeric, tva_goods),
        standard_hours = CASE WHEN p_patch ? 'standard_hours'
                                   AND p_patch->'standard_hours' IS NOT NULL
                                   AND p_patch->'standard_hours' <> 'null'::jsonb
                              THEN p_patch->'standard_hours' ELSE standard_hours END,
        week_start = COALESCE((p_patch->>'week_start')::int, week_start),
        backup_destination = CASE WHEN p_patch ? 'backup_destination'
                                  THEN p_patch->>'backup_destination'
                                  ELSE backup_destination END,
        backup_keep = COALESCE((p_patch->>'backup_keep')::int, backup_keep),
        work_days_per_week = COALESCE((p_patch->>'work_days_per_week')::int,
                                      work_days_per_week),
        work_start = COALESCE((p_patch->>'work_start')::time, work_start),
        work_end   = COALESCE((p_patch->>'work_end')::time, work_end),
        absence_coeff  = COALESCE((p_patch->>'absence_coeff')::numeric, absence_coeff),
        late_coeff     = COALESCE((p_patch->>'late_coeff')::numeric, late_coeff),
        overtime_coeff = COALESCE((p_patch->>'overtime_coeff')::numeric, overtime_coeff),
        tolerance_minutes = COALESCE((p_patch->>'tolerance_minutes')::int,
                                     tolerance_minutes),
        updated_at = now()
    WHERE id=1;
    PERFORM api.log_event('settings.updated','settings',NULL,
        jsonb_build_object('old',v_old,'patch',p_patch));
END $$;

CREATE OR REPLACE VIEW ui.settings AS
SELECT workshop_name, logo_path, rc, nif, nis, language, timezone,
       tva_services, tva_goods, standard_hours, week_start,
       payment_methods, backup_destination, backup_keep, schema_version,
       work_days_per_week, to_char(work_start,'HH24:MI') AS work_start,
       to_char(work_end,'HH24:MI') AS work_end,
       absence_coeff, late_coeff, overtime_coeff, tolerance_minutes
FROM app.settings WHERE id = 1;

-- ---------- one worker-day computation (internal helper) ----------
CREATE OR REPLACE FUNCTION api.compute_worker_day(p_worker uuid, p_date date)
RETURNS TABLE(status text, late_minutes int, early_minutes int,
              overtime_minutes int, absence_days numeric,
              daily_rate numeric, hourly_rate numeric,
              absence_deduction numeric, late_deduction numeric,
              overtime_amount numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE
    s record; r record; a record;
    v_d numeric; v_h numeric; v_daily numeric := 0; v_hourly numeric := 0;
    v_status text; v_absence numeric := 0;
    v_late int := 0; v_early int := 0; v_ot int := 0;
    v_in timestamp; v_out timestamp; v_coeff numeric;
BEGIN
    SELECT * INTO s FROM app.settings WHERE id = 1;
    v_d := s.work_days_per_week * 4 + 3;
    v_h := EXTRACT(EPOCH FROM (s.work_end - s.work_start)) / 3600.0;
    IF v_h <= 0 THEN v_h := 8; END IF;

    SELECT * INTO r FROM app.worker_pay_rates
     WHERE worker_id = p_worker AND effective_from <= p_date
     ORDER BY effective_from DESC LIMIT 1;
    IF r.id IS NOT NULL THEN
        IF r.pay_type = 'monthly' THEN
            v_daily := r.pay_rate / v_d;  v_hourly := v_daily / v_h;
        ELSIF r.pay_type = 'daily' THEN
            v_daily := r.pay_rate;        v_hourly := r.pay_rate / v_h;
        ELSE
            v_daily := 0;                 v_hourly := 0;
        END IF;
    END IF;
    v_coeff := COALESCE(r.overtime_coeff, s.overtime_coeff);

    SELECT * INTO a FROM app.worker_attendance
     WHERE worker_id = p_worker AND work_date = p_date;
    IF a IS NULL THEN
        v_status := 'absent'; v_absence := 1;
    ELSE
        v_status := a.status;
        v_absence := CASE a.status WHEN 'absent' THEN 1
                                   WHEN 'unpaid_leave' THEN 1
                                   WHEN 'half_day' THEN 0.5 ELSE 0 END;
        IF a.status IN ('present','half_day') THEN
            v_in  := COALESCE(a.check_in  AT TIME ZONE s.timezone,
                              p_date + s.work_start);
            v_out := COALESCE(a.check_out AT TIME ZONE s.timezone,
                              p_date + s.work_end);
            v_late := GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                (v_in - (p_date + s.work_start
                         + make_interval(mins => s.tolerance_minutes)))) / 60))::int;
            v_early := GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                ((p_date + s.work_end
                  - make_interval(mins => s.tolerance_minutes)) - v_out)) / 60))::int;
            v_ot := GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                (v_out - (p_date + s.work_end
                          + make_interval(mins => s.tolerance_minutes)))) / 60))::int;
        END IF;
    END IF;

    RETURN QUERY SELECT v_status, v_late, v_early, v_ot, v_absence,
        round(v_daily,4), round(v_hourly,4),
        CASE WHEN r.pay_type = 'monthly'
             THEN round(v_absence * v_daily * s.absence_coeff, 2) ELSE 0 END,
        round((v_late + v_early) / 60.0 * v_hourly * s.late_coeff, 2),
        round(v_ot / 60.0 * v_hourly * v_coeff, 2);
END $$;
REVOKE EXECUTE ON FUNCTION api.compute_worker_day(uuid, date) FROM PUBLIC, garage_ui;

-- ---------- day close ----------
CREATE OR REPLACE FUNCTION api.close_day(p_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE w record; c record; v_workers int := 0; v_absent int := 0;
        v_late int := 0; v_ot int := 0;
BEGIN
    IF p_date > CURRENT_DATE THEN
        RAISE EXCEPTION 'GM_DAY_FUTURE: cannot close a future day (%)', p_date;
    END IF;
    FOR w IN SELECT id FROM app.workers
              WHERE active AND deleted_at IS NULL
                AND NOT EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                                 WHERE st.worker_id = workers.id
                                   AND st.month = date_trunc('month', p_date)::date)
    LOOP
        SELECT * INTO c FROM api.compute_worker_day(w.id, p_date);
        INSERT INTO app.worker_day_wages(worker_id, work_date, status,
            late_minutes, early_minutes, overtime_minutes, absence_days,
            daily_rate, hourly_rate, absence_deduction, late_deduction,
            overtime_amount, computed_at)
        VALUES (w.id, p_date, c.status, c.late_minutes, c.early_minutes,
            c.overtime_minutes, c.absence_days, c.daily_rate, c.hourly_rate,
            c.absence_deduction, c.late_deduction, c.overtime_amount, now())
        ON CONFLICT (worker_id, work_date) DO UPDATE SET
            status=EXCLUDED.status, late_minutes=EXCLUDED.late_minutes,
            early_minutes=EXCLUDED.early_minutes,
            overtime_minutes=EXCLUDED.overtime_minutes,
            absence_days=EXCLUDED.absence_days,
            daily_rate=EXCLUDED.daily_rate, hourly_rate=EXCLUDED.hourly_rate,
            absence_deduction=EXCLUDED.absence_deduction,
            late_deduction=EXCLUDED.late_deduction,
            overtime_amount=EXCLUDED.overtime_amount, computed_at=now();
        v_workers := v_workers + 1;
        IF c.absence_days > 0 THEN v_absent := v_absent + 1; END IF;
        v_late := v_late + c.late_minutes + c.early_minutes;
        v_ot := v_ot + c.overtime_minutes;
    END LOOP;
    PERFORM api.log_event('day.closed','settings',NULL,
        jsonb_build_object('date',p_date,'workers',v_workers));
    RETURN jsonb_build_object('date',p_date,'workers',v_workers,
        'absent',v_absent,'late_minutes',v_late,'overtime_minutes',v_ot);
END $$;

CREATE OR REPLACE FUNCTION api.close_pending_days()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_from date; d date; v_closed int := 0; v_expected int; v_have int;
BEGIN
    v_from := GREATEST(CURRENT_DATE - 62,
        COALESCE((SELECT min(work_date) FROM app.worker_attendance),
                 CURRENT_DATE - 1));
    FOR d IN SELECT generate_series(v_from, CURRENT_DATE - 1, interval '1 day')::date
    LOOP
        IF d <> CURRENT_DATE - 1
           AND NOT EXISTS (SELECT 1 FROM app.worker_attendance
                            WHERE work_date = d) THEN
            CONTINUE;
        END IF;
        SELECT count(*) INTO v_expected FROM app.workers
         WHERE active AND deleted_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                            WHERE st.worker_id = workers.id
                              AND st.month = date_trunc('month', d)::date);
        SELECT count(*) INTO v_have FROM app.worker_day_wages
         WHERE work_date = d;
        IF v_have < v_expected THEN
            PERFORM api.close_day(d);
            v_closed := v_closed + 1;
        END IF;
    END LOOP;
    RETURN jsonb_build_object('days_closed', v_closed);
END $$;

-- ---------- month aggregation shared shape ----------
-- Days in month up to CURRENT_DATE: snapshot when closed, live otherwise.
-- Closed statement month: snapshots only (frozen).
CREATE OR REPLACE FUNCTION api.worker_month_stats(p_worker uuid, p_month date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_month date := date_trunc('month', p_month)::date;
    v_end date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    v_name text; v_phone text; r record; s record;
    v_closed boolean;
    v_present numeric; v_absent numeric;
    v_late int; v_early int; v_ot_min int;
    v_abs_ded numeric; v_late_ded numeric; v_ot_amount numeric;
    v_base numeric := 0; v_bonuses numeric; v_service numeric;
    v_advances numeric; v_payments numeric; v_taken numeric;
    v_d numeric; v_h numeric; v_daily numeric := 0; v_hourly numeric := 0;
    v_coeff numeric; v_remaining numeric;
BEGIN
    SELECT * INTO s FROM app.settings WHERE id = 1;
    v_d := s.work_days_per_week * 4 + 3;
    v_h := EXTRACT(EPOCH FROM (s.work_end - s.work_start)) / 3600.0;
    IF v_h <= 0 THEN v_h := 8; END IF;
    SELECT name, phone INTO v_name, v_phone FROM app.workers WHERE id = p_worker;
    SELECT * INTO r FROM app.worker_pay_rates
     WHERE worker_id = p_worker AND effective_from <= v_end
     ORDER BY effective_from DESC LIMIT 1;
    v_closed := EXISTS (SELECT 1 FROM app.worker_monthly_statements
                         WHERE worker_id = p_worker AND month = v_month);
    IF r.id IS NOT NULL THEN
        IF r.pay_type = 'monthly' THEN
            v_daily := r.pay_rate / v_d; v_hourly := v_daily / v_h;
        ELSIF r.pay_type = 'daily' THEN
            v_daily := r.pay_rate; v_hourly := r.pay_rate / v_h;
        END IF;
    END IF;
    v_coeff := COALESCE(r.overtime_coeff, s.overtime_coeff);

    WITH days AS (
        SELECT g::date AS d FROM generate_series(v_month,
            LEAST(v_end, CURRENT_DATE), interval '1 day') g
    ), calc AS (
        SELECT d.d,
               COALESCE(w.status, c.status) AS status,
               COALESCE(w.late_minutes, c.late_minutes) AS late_minutes,
               COALESCE(w.early_minutes, c.early_minutes) AS early_minutes,
               COALESCE(w.overtime_minutes, c.overtime_minutes) AS overtime_minutes,
               COALESCE(w.absence_days, c.absence_days) AS absence_days,
               COALESCE(w.absence_deduction, c.absence_deduction) AS absence_deduction,
               COALESCE(w.late_deduction, c.late_deduction) AS late_deduction,
               COALESCE(w.overtime_amount, c.overtime_amount) AS overtime_amount
          FROM days d
          LEFT JOIN app.worker_day_wages w
            ON w.worker_id = p_worker AND w.work_date = d.d
          LEFT JOIN LATERAL api.compute_worker_day(p_worker, d.d) c
            ON w.worker_id IS NULL AND NOT v_closed
         WHERE w.worker_id IS NOT NULL OR NOT v_closed
    )
    SELECT COALESCE(sum(CASE status WHEN 'present' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END),0),
           COALESCE(sum(absence_days),0),
           COALESCE(sum(late_minutes),0), COALESCE(sum(early_minutes),0),
           COALESCE(sum(overtime_minutes),0),
           COALESCE(sum(absence_deduction),0), COALESCE(sum(late_deduction),0),
           COALESCE(sum(overtime_amount),0)
      INTO v_present, v_absent, v_late, v_early, v_ot_min,
           v_abs_ded, v_late_ded, v_ot_amount
      FROM calc;

    SELECT COALESCE(sum(amount) FILTER (WHERE kind='bonus'),0),
           COALESCE(sum(amount) FILTER (WHERE kind='service'),0)
      INTO v_bonuses, v_service FROM app.worker_earnings
     WHERE worker_id = p_worker AND earned_on BETWEEN v_month AND v_end;
    SELECT COALESCE(sum(amount) FILTER (WHERE kind='advance'),0),
           COALESCE(sum(amount) FILTER (WHERE kind='payment'),0)
      INTO v_advances, v_payments FROM app.worker_payments
     WHERE worker_id = p_worker AND paid_on BETWEEN v_month AND v_end;
    v_taken := v_advances + v_payments;

    IF r.id IS NOT NULL THEN
        IF r.pay_type = 'monthly' THEN v_base := r.pay_rate;
        ELSIF r.pay_type = 'daily' THEN v_base := round(r.pay_rate * v_present, 2);
        ELSE v_base := v_service; END IF;
    END IF;
    v_remaining := v_base - v_abs_ded - v_late_ded + v_ot_amount + v_bonuses
                 + CASE WHEN r.pay_type = 'per_service' THEN 0 ELSE v_service END
                 - v_taken;

    RETURN jsonb_build_object(
        'worker_id', p_worker, 'worker_name', v_name, 'phone', v_phone,
        'month', v_month, 'pay_type', r.pay_type, 'pay_rate', r.pay_rate,
        'overtime_hourly', r.overtime_hourly, 'overtime_coeff', v_coeff,
        'daily_rate', round(v_daily,2), 'hourly_rate', round(v_hourly,2),
        'work_days_month', v_d,
        'present_days', v_present, 'absent_days', v_absent,
        'late_minutes', v_late, 'early_minutes', v_early,
        'overtime_hours', round(v_ot_min / 60.0, 2),
        'overtime_amount', v_ot_amount,
        'base', v_base, 'absence_deduction', v_abs_ded,
        'late_deduction', v_late_ded,
        'bonuses', v_bonuses, 'advances', v_advances, 'payments', v_payments,
        'taken', v_taken, 'service_earnings', v_service,
        'remaining', v_remaining, 'closed', v_closed,
        'bonus_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'earned_on', x->>'id')
            FROM (SELECT jsonb_build_object('id',id,'earned_on',earned_on,
                        'amount',amount,'notes',notes) AS x
                    FROM app.worker_earnings
                   WHERE worker_id=p_worker AND kind='bonus'
                     AND earned_on BETWEEN v_month AND v_end) b), '[]'::jsonb),
        'payment_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'paid_on', x->>'id')
            FROM (SELECT jsonb_build_object('id',id,'paid_on',paid_on,
                        'amount',amount,'kind',kind,'method',method,
                        'notes',notes) AS x
                    FROM app.worker_payments
                   WHERE worker_id=p_worker
                     AND paid_on BETWEEN v_month AND v_end) p), '[]'::jsonb),
        'attendance_list', COALESCE((SELECT jsonb_agg(x ORDER BY x->>'work_date')
            FROM (SELECT jsonb_build_object('work_date',work_date,'status',status,
                        'check_in',check_in,'check_out',check_out) AS x
                    FROM app.worker_attendance
                   WHERE worker_id=p_worker
                     AND work_date BETWEEN v_month AND v_end) a), '[]'::jsonb));
END $$;

-- ---------- close month on snapshots ----------
CREATE OR REPLACE FUNCTION api.close_worker_month(p_worker uuid, p_month date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE
    v_month date := date_trunc('month', p_month)::date;
    v_end date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    v_last date; d date; r record; s record;
    v_present numeric; v_absent numeric; v_late int; v_early int; v_ot_min int;
    v_abs_ded numeric; v_late_ded numeric; v_ot_amount numeric;
    v_base numeric := 0; v_bonuses numeric; v_service numeric;
    v_taken numeric; v_remaining numeric; v_id uuid;
    v_d numeric; v_h numeric; v_daily numeric := 0; v_hourly numeric := 0;
    v_coeff numeric;
BEGIN
    IF v_month > date_trunc('month', CURRENT_DATE)::date THEN
        RAISE EXCEPTION 'GM_MONTH_FUTURE: cannot close a future month (%)', v_month;
    END IF;
    IF EXISTS (SELECT 1 FROM app.worker_monthly_statements
               WHERE worker_id=p_worker AND month=v_month) THEN
        RAISE EXCEPTION 'GM_STATEMENT_CLOSED: month % already closed for this worker', v_month;
    END IF;
    SELECT * INTO r FROM app.worker_pay_rates
     WHERE worker_id=p_worker AND effective_from <= v_end
     ORDER BY effective_from DESC LIMIT 1;
    IF r.id IS NULL THEN RAISE EXCEPTION 'GM_NO_PAY_RATE: set a pay rate first'; END IF;
    SELECT * INTO s FROM app.settings WHERE id = 1;
    v_d := s.work_days_per_week * 4 + 3;
    v_h := EXTRACT(EPOCH FROM (s.work_end - s.work_start)) / 3600.0;
    IF v_h <= 0 THEN v_h := 8; END IF;
    IF r.pay_type = 'monthly' THEN
        v_daily := r.pay_rate / v_d; v_hourly := v_daily / v_h;
    ELSIF r.pay_type = 'daily' THEN
        v_daily := r.pay_rate; v_hourly := r.pay_rate / v_h;
    END IF;
    v_coeff := COALESCE(r.overtime_coeff, s.overtime_coeff);

    -- Snapshot every elapsed day of the month first (missing checkout
    -- defaults to work end; unmarked day = absent). No missing-checkout block.
    v_last := LEAST(v_end, CURRENT_DATE - 1);
    IF v_last >= v_month THEN
        FOR d IN SELECT generate_series(v_month, v_last, interval '1 day')::date
        LOOP
            INSERT INTO app.worker_day_wages(worker_id, work_date, status,
                late_minutes, early_minutes, overtime_minutes, absence_days,
                daily_rate, hourly_rate, absence_deduction, late_deduction,
                overtime_amount, computed_at)
            SELECT p_worker, d, c.status, c.late_minutes, c.early_minutes,
                c.overtime_minutes, c.absence_days, c.daily_rate, c.hourly_rate,
                c.absence_deduction, c.late_deduction, c.overtime_amount, now()
              FROM api.compute_worker_day(p_worker, d) c
            ON CONFLICT (worker_id, work_date) DO UPDATE SET
                status=EXCLUDED.status, late_minutes=EXCLUDED.late_minutes,
                early_minutes=EXCLUDED.early_minutes,
                overtime_minutes=EXCLUDED.overtime_minutes,
                absence_days=EXCLUDED.absence_days,
                daily_rate=EXCLUDED.daily_rate, hourly_rate=EXCLUDED.hourly_rate,
                absence_deduction=EXCLUDED.absence_deduction,
                late_deduction=EXCLUDED.late_deduction,
                overtime_amount=EXCLUDED.overtime_amount, computed_at=now();
        END LOOP;
    END IF;

    SELECT COALESCE(sum(CASE status WHEN 'present' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END),0),
           COALESCE(sum(absence_days),0),
           COALESCE(sum(late_minutes),0), COALESCE(sum(early_minutes),0),
           COALESCE(sum(overtime_minutes),0),
           COALESCE(sum(absence_deduction),0), COALESCE(sum(late_deduction),0),
           COALESCE(sum(overtime_amount),0)
      INTO v_present, v_absent, v_late, v_early, v_ot_min,
           v_abs_ded, v_late_ded, v_ot_amount
      FROM app.worker_day_wages
     WHERE worker_id=p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(amount) FILTER (WHERE kind='bonus'),0),
           COALESCE(sum(amount) FILTER (WHERE kind='service'),0)
      INTO v_bonuses, v_service FROM app.worker_earnings
     WHERE worker_id=p_worker AND earned_on BETWEEN v_month AND v_end;
    SELECT COALESCE(sum(amount),0) INTO v_taken FROM app.worker_payments
     WHERE worker_id=p_worker AND paid_on BETWEEN v_month AND v_end;

    IF r.pay_type = 'monthly' THEN v_base := r.pay_rate;
    ELSIF r.pay_type = 'daily' THEN v_base := round(r.pay_rate * v_present, 2);
    ELSE v_base := v_service; END IF;
    v_remaining := v_base - v_abs_ded - v_late_ded + v_ot_amount + v_bonuses
                 + CASE WHEN r.pay_type='per_service' THEN 0 ELSE v_service END
                 - v_taken;

    INSERT INTO app.worker_monthly_statements(worker_id, month, pay_type, base_amount,
        absence_deduction, overtime_hours, overtime_amount, bonuses, taken,
        remaining, detail)
    VALUES (p_worker, v_month, r.pay_type, v_base, v_abs_ded,
            round(v_ot_min/60.0,2), v_ot_amount, v_bonuses, v_taken, v_remaining,
            jsonb_build_object('present_days',v_present,'absent_days',v_absent,
                'pay_rate',r.pay_rate,'service_earnings',v_service,
                'late_minutes',v_late,'early_minutes',v_early,
                'late_deduction',v_late_ded,'daily_rate',round(v_daily,2),
                'hourly_rate',round(v_hourly,2),'work_days_month',v_d,
                'overtime_coeff',v_coeff))
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.month_closed','worker',p_worker,
        jsonb_build_object('month',v_month,'base',v_base,
            'absence_deduction',v_abs_ded,'late_deduction',v_late_ded,
            'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
            'taken',v_taken,'remaining',v_remaining));
    RETURN jsonb_build_object('id',v_id,'month',v_month,'pay_type',r.pay_type,
        'base',v_base,'absence_deduction',v_abs_ded,
        'late_minutes',v_late,'early_minutes',v_early,
        'late_deduction',v_late_ded,
        'overtime_hours',round(v_ot_min/60.0,2),
        'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
        'service_earnings',v_service,'taken',v_taken,'remaining',v_remaining,
        'present_days',v_present,'absent_days',v_absent,
        'daily_rate',round(v_daily,2),'hourly_rate',round(v_hourly,2),
        'work_days_month',v_d,'overtime_coeff',v_coeff);
END $$;

-- verify_all without the missing-checkout check (defaults to work end now)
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

    -- missing check-out defaults to work end (012): not an integrity issue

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


GRANT SELECT ON ui.settings TO garage_ui;
GRANT EXECUTE ON FUNCTION
    api.set_worker_pay_rate(uuid, date, text, numeric, numeric, numeric),
    api.update_settings(jsonb),
    api.close_day(date), api.close_pending_days(),
    api.worker_month_stats(uuid, date),
    api.close_worker_month(uuid, date), api.verify_all()
TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 12) WHERE id = 1;

COMMIT;
