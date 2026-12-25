-- 021: first-run setup flag (dear, 19 Dec 2026).
-- settings.setup_done gates the first-run shop-info form: false on a
-- fresh install, set true when the form completes (or a backup is
-- restored). Existing installs (workshop named, admin password set, or
-- customers present) are marked done so the form never appears for them.

BEGIN;

ALTER TABLE app.settings
    ADD COLUMN IF NOT EXISTS setup_done boolean NOT NULL DEFAULT false;

UPDATE app.settings SET setup_done = true
WHERE id = 1 AND NOT setup_done AND (
    COALESCE(btrim(workshop_name), '') <> ''
    OR COALESCE(owner_password_hash, '') <> ''
    OR EXISTS (SELECT 1 FROM app.customers));

CREATE OR REPLACE FUNCTION api.update_settings(p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old jsonb; v_logo text;
BEGIN
    IF p_patch ? 'logo_data' AND p_patch->'logo_data' <> 'null'::jsonb THEN
        v_logo := p_patch->>'logo_data';
        IF length(v_logo) > 2000000 THEN
            RAISE EXCEPTION 'GM_LOGO_TOO_BIG: logo data URL exceeds 2MB';
        END IF;
        IF v_logo !~ '^data:image/(png|jpeg|svg\+xml);base64,' THEN
            RAISE EXCEPTION 'GM_LOGO_INVALID: logo must be a PNG, JPEG or SVG data URL';
        END IF;
    END IF;
    SELECT to_jsonb(s) - 'owner_password_hash' - 'logo_data'
      INTO v_old FROM app.settings s WHERE id=1;
    UPDATE app.settings SET
        workshop_name = COALESCE(p_patch->>'workshop_name', workshop_name),
        logo_data = CASE WHEN p_patch ? 'logo_data'
                         THEN p_patch->>'logo_data' ELSE logo_data END,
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
        setup_done = COALESCE((p_patch->>'setup_done')::boolean, setup_done),
        updated_at = now()
    WHERE id=1;
    -- The logo payload itself is never copied into the event log.
    PERFORM api.log_event('settings.updated','settings',NULL,
        jsonb_build_object('old',v_old,'patch',p_patch - 'logo_data',
                           'logo_changed', p_patch ? 'logo_data'));
END $$;

CREATE OR REPLACE VIEW ui.settings AS
SELECT workshop_name, logo_path, rc, nif, nis, language, timezone,
       tva_services, tva_goods, standard_hours, week_start,
       payment_methods, backup_destination, backup_keep, schema_version,
       work_days_per_week, to_char(work_start,'HH24:MI') AS work_start,
       to_char(work_end,'HH24:MI') AS work_end,
       absence_coeff, late_coeff, overtime_coeff, tolerance_minutes,
       logo_data, setup_done
FROM app.settings WHERE id = 1;

GRANT EXECUTE ON FUNCTION api.update_settings(jsonb) TO garage_ui;
GRANT SELECT ON ui.settings TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 21) WHERE id = 1;

COMMIT;
