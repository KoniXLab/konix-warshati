-- 013: fix overlapping late/overtime computation in compute_worker_day.
-- Dear's photo: check_in = check_out = 22:06 with 08:00-16:00 settings
-- produced 831 late minutes AND 351 overtime minutes for zero worked time,
-- because 012 derived late from check-in and overtime from check-out
-- independently. The day is now measured as an interval:
--   worked   = [check_in, check_out] (missing in = start, missing out = end;
--              out before in means zero worked time)
--   overlap  = worked minutes inside the official [start, end] window
--   missing  = H*60 - overlap
--   deducted = max(0, missing - tolerance), reported split as
--              late_minutes + early_minutes = deducted
--   overtime = worked minutes after (end + tolerance)
-- So the same minute can never be both deducted and paid as overtime.
-- half_day: the 0.5 absence day covers the shortfall, so no minute
-- deduction (overtime still counts). paid_leave/rest/absent unchanged.
-- Open-month snapshots computed with the old model are deleted so they
-- recompute live / at next close; closed-month snapshots stay frozen.

BEGIN;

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
        CASE WHEN r.pay_type = 'monthly'
             THEN round(v_absence * v_daily * s.absence_coeff, 2) ELSE 0 END,
        round((v_late + v_early) / 60.0 * v_hourly * s.late_coeff, 2),
        round(v_ot / 60.0 * v_hourly * v_coeff, 2);
END $$;
REVOKE EXECUTE ON FUNCTION api.compute_worker_day(uuid, date) FROM PUBLIC, garage_ui;

-- Snapshots from the overlapping model: drop open-month ones so they
-- recompute; closed months keep their frozen figures.
DELETE FROM app.worker_day_wages w
 WHERE NOT EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                    WHERE st.worker_id = w.worker_id
                      AND st.month = date_trunc('month', w.work_date)::date);

UPDATE app.settings SET schema_version = GREATEST(schema_version, 13) WHERE id = 1;

COMMIT;
