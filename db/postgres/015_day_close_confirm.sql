-- 015: manual per-worker day-close confirmation (dear, 18 Dec 2026).
-- preview_day_close computes every active worker's day live and persists
-- nothing, so the UI can show a confirmation window; close_day_workers
-- then closes only the workers the user confirmed. close_day(date)
-- (all workers) is unchanged for automatic pending-day closing.

BEGIN;

CREATE OR REPLACE FUNCTION api.preview_day_close(p_date date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_result jsonb;
BEGIN
    IF p_date > CURRENT_DATE THEN
        RAISE EXCEPTION 'GM_DAY_FUTURE: cannot close a future day (%)', p_date;
    END IF;
    SELECT COALESCE(jsonb_agg(row ORDER BY row->>'worker_name'), '[]'::jsonb)
      INTO v_result
      FROM (
        SELECT jsonb_build_object(
            'worker_id', w.id,
            'worker_name', w.name,
            'status', c.status,
            'recorded', a.id IS NOT NULL,
            'check_in', a.check_in,
            'check_out', a.check_out,
            'late_minutes', c.late_minutes,
            'early_minutes', c.early_minutes,
            'overtime_minutes', c.overtime_minutes,
            'paid_days', c.paid_days,
            'earned_amount', c.earned_amount,
            'late_deduction', c.late_deduction,
            'overtime_amount', c.overtime_amount,
            'net_day', round(c.earned_amount - c.late_deduction
                             + c.overtime_amount, 2),
            'already_closed', EXISTS (
                SELECT 1 FROM app.worker_day_wages dw
                 WHERE dw.worker_id = w.id AND dw.work_date = p_date),
            'month_closed', EXISTS (
                SELECT 1 FROM app.worker_monthly_statements st
                 WHERE st.worker_id = w.id
                   AND st.month = date_trunc('month', p_date)::date)
        ) AS row
        FROM app.workers w
        LEFT JOIN app.worker_attendance a
               ON a.worker_id = w.id AND a.work_date = p_date
        CROSS JOIN LATERAL api.compute_worker_day(w.id, p_date) c
        WHERE w.active AND w.deleted_at IS NULL
      ) rows;
    RETURN v_result;
END $$;

CREATE OR REPLACE FUNCTION api.close_day_workers(p_date date, p_worker_ids uuid[])
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE w record; c record; v_workers int := 0; v_absent int := 0;
        v_late int := 0; v_ot int := 0;
BEGIN
    IF p_date > CURRENT_DATE THEN
        RAISE EXCEPTION 'GM_DAY_FUTURE: cannot close a future day (%)', p_date;
    END IF;
    FOR w IN SELECT id FROM app.workers
              WHERE active AND deleted_at IS NULL
                AND id = ANY (COALESCE(p_worker_ids, ARRAY[]::uuid[]))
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
        jsonb_build_object('date',p_date,'workers',v_workers,'manual',true));
    RETURN jsonb_build_object('date',p_date,'workers',v_workers,
        'absent',v_absent,'late_minutes',v_late,'overtime_minutes',v_ot);
END $$;

GRANT EXECUTE ON FUNCTION api.preview_day_close(date),
    api.close_day_workers(date, uuid[]) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 15) WHERE id = 1;

COMMIT;
