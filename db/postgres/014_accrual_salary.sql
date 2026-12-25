-- 014: accrual salary model (dear approved 18 Dec 2026).
-- An absence day earns 0 and deducts 0: it is simply not paid, never
-- charged on top. Monthly base earned = paid_days * DailyRate
-- (DailyRate = S / D, D = n*4+3); paid_days: present 1, half_day 0.5,
-- paid_leave 1, absent/unpaid/rest/unrecorded 0. Daily worker base =
-- paid_days * rate; per_service base = service earnings.
-- remaining = base_earned - late_deduction + overtime + bonuses
--             + service (non per_service) - taken.
-- absence_deduction is always 0 (absence_coeff setting kept, unused).
-- Full attendance D days earns exactly S: base is computed from
-- paid_days * unrounded DailyRate, not summed rounded day amounts.
-- Open-month snapshots are dropped to recompute; closed stay frozen.

BEGIN;

ALTER TABLE app.worker_day_wages
    ADD COLUMN IF NOT EXISTS paid_days numeric(6,2) NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS earned_amount numeric(14,2) NOT NULL DEFAULT 0;

DROP FUNCTION IF EXISTS api.compute_worker_day(uuid, date);

CREATE OR REPLACE FUNCTION api.compute_worker_day(p_worker uuid, p_date date)
RETURNS TABLE(status text, late_minutes int, early_minutes int,
              overtime_minutes int, absence_days numeric,
              daily_rate numeric, hourly_rate numeric,
              absence_deduction numeric, late_deduction numeric,
              overtime_amount numeric, paid_days numeric,
              earned_amount numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE
    s record; r record; a record;
    v_d numeric; v_h numeric; v_daily numeric := 0; v_hourly numeric := 0;
    v_status text; v_absence numeric := 0; v_paid numeric := 0;
    v_late int := 0; v_early int := 0; v_ot int := 0;
    v_in timestamp; v_out timestamp; v_coeff numeric;
    v_start timestamp; v_end timestamp;
    v_overlap int; v_missing int; v_deduct int; v_late_raw int;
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
        v_paid := CASE a.status WHEN 'present' THEN 1
                                WHEN 'half_day' THEN 0.5
                                WHEN 'paid_leave' THEN 1 ELSE 0 END;
        IF a.status IN ('present','half_day') THEN
            v_start := p_date + s.work_start;
            v_end   := p_date + s.work_end;
            v_in  := COALESCE(a.check_in  AT TIME ZONE s.timezone, v_start);
            v_out := COALESCE(a.check_out AT TIME ZONE s.timezone, v_end);
            IF v_out < v_in THEN v_out := v_in; END IF;

            -- Official-window minutes actually worked.
            v_overlap := GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                (LEAST(v_out, v_end) - GREATEST(v_in, v_start))) / 60))::int;
            v_missing := GREATEST(0, ROUND(v_h * 60)::int - v_overlap);
            v_deduct := GREATEST(0, v_missing - s.tolerance_minutes);
            IF a.status = 'half_day' THEN
                -- The 0.5 absence day already covers the shortfall.
                v_deduct := 0;
            END IF;

            -- Report the deduction as late + early, summing exactly.
            v_late_raw := CASE WHEN v_in > v_start
                THEN GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                    (LEAST(v_in, v_end) - v_start)) / 60)::int
                    - s.tolerance_minutes)
                ELSE 0 END;
            v_late  := LEAST(v_deduct, v_late_raw);
            v_early := v_deduct - v_late;

            -- Overtime only for worked minutes past end + tolerance.
            v_ot := GREATEST(0, FLOOR(EXTRACT(EPOCH FROM
                (v_out - GREATEST(v_in, v_end
                    + make_interval(mins => s.tolerance_minutes)))) / 60))::int;
        END IF;
    END IF;

    RETURN QUERY SELECT v_status, v_late, v_early, v_ot, v_absence,
        round(v_daily,4), round(v_hourly,4),
        0::numeric,
        round((v_late + v_early) / 60.0 * v_hourly * s.late_coeff, 2),
        round(v_ot / 60.0 * v_hourly * v_coeff, 2),
        v_paid, round(v_paid * v_daily, 2);
END $$;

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
            overtime_amount, paid_days, earned_amount, computed_at)
        VALUES (w.id, p_date, c.status, c.late_minutes, c.early_minutes,
            c.overtime_minutes, c.absence_days, c.daily_rate, c.hourly_rate,
            c.absence_deduction, c.late_deduction, c.overtime_amount,
            c.paid_days, c.earned_amount, now())
        ON CONFLICT (worker_id, work_date) DO UPDATE SET
            status=EXCLUDED.status, late_minutes=EXCLUDED.late_minutes,
            early_minutes=EXCLUDED.early_minutes,
            overtime_minutes=EXCLUDED.overtime_minutes,
            absence_days=EXCLUDED.absence_days,
            daily_rate=EXCLUDED.daily_rate, hourly_rate=EXCLUDED.hourly_rate,
            absence_deduction=EXCLUDED.absence_deduction,
            late_deduction=EXCLUDED.late_deduction,
            overtime_amount=EXCLUDED.overtime_amount,
            paid_days=EXCLUDED.paid_days, earned_amount=EXCLUDED.earned_amount,
            computed_at=now();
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
    v_paid numeric; v_earned numeric;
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
               COALESCE(w.overtime_amount, c.overtime_amount) AS overtime_amount,
               COALESCE(w.paid_days, c.paid_days) AS paid_days,
               COALESCE(w.earned_amount, c.earned_amount) AS earned_amount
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
           COALESCE(sum(overtime_amount),0),
           COALESCE(sum(paid_days),0), COALESCE(sum(earned_amount),0)
      INTO v_present, v_absent, v_late, v_early, v_ot_min,
           v_abs_ded, v_late_ded, v_ot_amount, v_paid, v_earned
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
        IF r.pay_type = 'monthly' THEN v_base := round(v_paid * v_daily, 2);
        ELSIF r.pay_type = 'daily' THEN v_base := round(v_paid * r.pay_rate, 2);
        ELSE v_base := v_service; END IF;
    END IF;
    v_remaining := v_base - v_late_ded + v_ot_amount + v_bonuses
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
        'base', v_base, 'earned_amount', v_base,
        'monthly_salary', CASE WHEN r.pay_type='monthly' THEN r.pay_rate END,
        'paid_days', v_paid, 'absence_deduction', 0,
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


CREATE OR REPLACE FUNCTION api.close_worker_month(p_worker uuid, p_month date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE
    v_month date := date_trunc('month', p_month)::date;
    v_end date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    v_last date; d date; r record; s record;
    v_present numeric; v_absent numeric; v_late int; v_early int; v_ot_min int;
    v_abs_ded numeric; v_late_ded numeric; v_ot_amount numeric;
    v_paid numeric; v_earned numeric;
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
                overtime_amount, paid_days, earned_amount, computed_at)
            SELECT p_worker, d, c.status, c.late_minutes, c.early_minutes,
                c.overtime_minutes, c.absence_days, c.daily_rate, c.hourly_rate,
                c.absence_deduction, c.late_deduction, c.overtime_amount,
                c.paid_days, c.earned_amount, now()
              FROM api.compute_worker_day(p_worker, d) c
            ON CONFLICT (worker_id, work_date) DO UPDATE SET
                status=EXCLUDED.status, late_minutes=EXCLUDED.late_minutes,
                early_minutes=EXCLUDED.early_minutes,
                overtime_minutes=EXCLUDED.overtime_minutes,
                absence_days=EXCLUDED.absence_days,
                daily_rate=EXCLUDED.daily_rate, hourly_rate=EXCLUDED.hourly_rate,
                absence_deduction=EXCLUDED.absence_deduction,
                late_deduction=EXCLUDED.late_deduction,
                overtime_amount=EXCLUDED.overtime_amount,
            paid_days=EXCLUDED.paid_days, earned_amount=EXCLUDED.earned_amount,
            computed_at=now();
        END LOOP;
    END IF;

    SELECT COALESCE(sum(CASE status WHEN 'present' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END),0),
           COALESCE(sum(absence_days),0),
           COALESCE(sum(late_minutes),0), COALESCE(sum(early_minutes),0),
           COALESCE(sum(overtime_minutes),0),
           COALESCE(sum(absence_deduction),0), COALESCE(sum(late_deduction),0),
           COALESCE(sum(overtime_amount),0),
           COALESCE(sum(paid_days),0), COALESCE(sum(earned_amount),0)
      INTO v_present, v_absent, v_late, v_early, v_ot_min,
           v_abs_ded, v_late_ded, v_ot_amount, v_paid, v_earned
      FROM app.worker_day_wages
     WHERE worker_id=p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(amount) FILTER (WHERE kind='bonus'),0),
           COALESCE(sum(amount) FILTER (WHERE kind='service'),0)
      INTO v_bonuses, v_service FROM app.worker_earnings
     WHERE worker_id=p_worker AND earned_on BETWEEN v_month AND v_end;
    SELECT COALESCE(sum(amount),0) INTO v_taken FROM app.worker_payments
     WHERE worker_id=p_worker AND paid_on BETWEEN v_month AND v_end;

    IF r.pay_type = 'monthly' THEN v_base := round(v_paid * v_daily, 2);
    ELSIF r.pay_type = 'daily' THEN v_base := round(v_paid * r.pay_rate, 2);
    ELSE v_base := v_service; END IF;
    v_remaining := v_base - v_late_ded + v_ot_amount + v_bonuses
                 + CASE WHEN r.pay_type='per_service' THEN 0 ELSE v_service END
                 - v_taken;

    INSERT INTO app.worker_monthly_statements(worker_id, month, pay_type, base_amount,
        absence_deduction, overtime_hours, overtime_amount, bonuses, taken,
        remaining, detail)
    VALUES (p_worker, v_month, r.pay_type, v_base, 0,
            round(v_ot_min/60.0,2), v_ot_amount, v_bonuses, v_taken, v_remaining,
            jsonb_build_object('present_days',v_present,'absent_days',v_absent,
                'pay_rate',r.pay_rate,'service_earnings',v_service,
                'late_minutes',v_late,'early_minutes',v_early,
                'late_deduction',v_late_ded,'daily_rate',round(v_daily,2),
                'hourly_rate',round(v_hourly,2),'work_days_month',v_d,
                'overtime_coeff',v_coeff,'paid_days',v_paid,
                'monthly_salary',CASE WHEN r.pay_type='monthly'
                                      THEN r.pay_rate END))
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.month_closed','worker',p_worker,
        jsonb_build_object('month',v_month,'base',v_base,
            'absence_deduction',v_abs_ded,'late_deduction',v_late_ded,
            'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
            'taken',v_taken,'remaining',v_remaining));
    RETURN jsonb_build_object('id',v_id,'month',v_month,'pay_type',r.pay_type,
        'base',v_base,'earned_amount',v_base,'absence_deduction',0,
        'paid_days',v_paid,
        'monthly_salary',CASE WHEN r.pay_type='monthly' THEN r.pay_rate END,
        'late_minutes',v_late,'early_minutes',v_early,
        'late_deduction',v_late_ded,
        'overtime_hours',round(v_ot_min/60.0,2),
        'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
        'service_earnings',v_service,'taken',v_taken,'remaining',v_remaining,
        'present_days',v_present,'absent_days',v_absent,
        'daily_rate',round(v_daily,2),'hourly_rate',round(v_hourly,2),
        'work_days_month',v_d,'overtime_coeff',v_coeff);
END $$;


REVOKE EXECUTE ON FUNCTION api.compute_worker_day(uuid, date) FROM PUBLIC, garage_ui;

DELETE FROM app.worker_day_wages w
 WHERE NOT EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                    WHERE st.worker_id = w.worker_id
                      AND st.month = date_trunc('month', w.work_date)::date);

UPDATE app.settings SET schema_version = GREATEST(schema_version, 14) WHERE id = 1;

COMMIT;
