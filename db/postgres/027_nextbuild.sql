-- 027: next-build DB contracts (dear, 22 Dec 2026).
--
-- 1. DB-side paging for the audit log and the attachments page, so the
--    UI fetches one page + total instead of whole views:
--      api.audit_trail_page(page, page_size, search)
--      api.attachments_page(page, page_size, search)
--    Rows keep the exact ui.audit_trail / ui.attachments shape.
-- 2. api.owner_search(search, limit): bounded owner picker for a new
--    attachment ({kind,id,label}, kind in customer|vehicle|job -- all
--    valid register_attachment owner_types, see 004 + 007).
-- 3. Closed-day lock + reopen: set_attendance refuses a day that has a
--    worker_day_wages snapshot (GM_DAY_CLOSED); api.reopen_day(date,
--    admin_password) deletes the snapshots (admin password verified on
--    every call when one is set) except month-closed workers.
-- 4. api.update_product(...): sale price must exceed purchase price in
--    the DB (GM_PRICE_ORDER); a stock delta is an 'adjustment'
--    stock_movements row (already an allowed movement_type, 001),
--    never a direct stock number.
-- 5. In-app big seed dataset (port of scripts/seed_big_dataset.py):
--    api.seed_big_dataset(scale, confirm) / api.wipe_seed_data(confirm),
--    seeded rows marked in app.seed_batches + app.seed_rows so wipe
--    removes only seeded data.
-- 6. register_attachment (004) already accepts any mime_type / size /
--    file_path (original name): no image restriction and no DB size
--    cap exist (only size_bytes >= 0 and sha256 = 64 hex), so it is
--    left unchanged.

BEGIN;

-- Paging support: newest-first page reads without a full sort.
CREATE INDEX IF NOT EXISTS attachments_created_idx
    ON app.attachments(created_at DESC, id DESC) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS worker_day_wages_date_idx
    ON app.worker_day_wages(work_date);

-- ---------- 1. audit log paging ----------
-- Search matches event_type / entity_type / payload text (ILIKE,
-- wildcards escaped); null/empty search = all. Page is 1-based,
-- page_size clamped to 1..100.
CREATE OR REPLACE FUNCTION api.audit_trail_page(p_page int, p_page_size int,
    p_search text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, ui, public AS $$
DECLARE
    v_page int := GREATEST(COALESCE(p_page, 1), 1);
    v_size int := LEAST(GREATEST(COALESCE(p_page_size, 20), 1), 100);
    v_pat text;
    v_total bigint;
    v_rows jsonb;
BEGIN
    IF p_search IS NOT NULL AND btrim(p_search) <> '' THEN
        v_pat := '%' || replace(replace(replace(btrim(p_search),
                     '\', '\\'), '%', '\%'), '_', '\_') || '%';
    END IF;
    SELECT count(*) INTO v_total
      FROM ui.audit_trail a
     WHERE v_pat IS NULL
        OR a.event_type ILIKE v_pat ESCAPE '\'
        OR a.entity_type ILIKE v_pat ESCAPE '\'
        OR a.payload::text ILIKE v_pat ESCAPE '\'
        OR COALESCE(a.entity_id::text, '') ILIKE v_pat ESCAPE '\';
    SELECT COALESCE(jsonb_agg(to_jsonb(r) ORDER BY r.seq DESC), '[]'::jsonb)
      INTO v_rows
      FROM (SELECT a.seq, a.event_type, a.entity_type, a.entity_id,
                   a.payload, a.created_at
              FROM ui.audit_trail a
             WHERE v_pat IS NULL
                OR a.event_type ILIKE v_pat ESCAPE '\'
                OR a.entity_type ILIKE v_pat ESCAPE '\'
                OR a.payload::text ILIKE v_pat ESCAPE '\'
                OR COALESCE(a.entity_id::text, '') ILIKE v_pat ESCAPE '\'
             ORDER BY a.seq DESC
             LIMIT v_size OFFSET (v_page - 1) * v_size) r;
    RETURN jsonb_build_object('rows', v_rows, 'total', v_total);
END $$;

-- ---------- 2. attachments paging ----------
-- Search matches file_path / description / owner_label / mime_type /
-- owner_type (ILIKE, wildcards escaped); null/empty = all.
CREATE OR REPLACE FUNCTION api.attachments_page(p_page int, p_page_size int,
    p_search text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, ui, public AS $$
DECLARE
    v_page int := GREATEST(COALESCE(p_page, 1), 1);
    v_size int := LEAST(GREATEST(COALESCE(p_page_size, 20), 1), 100);
    v_pat text;
    v_total bigint;
    v_rows jsonb;
BEGIN
    IF p_search IS NOT NULL AND btrim(p_search) <> '' THEN
        v_pat := '%' || replace(replace(replace(btrim(p_search),
                     '\', '\\'), '%', '\%'), '_', '\_') || '%';
    END IF;
    SELECT count(*) INTO v_total
      FROM ui.attachments a
     WHERE v_pat IS NULL
        OR a.file_path ILIKE v_pat ESCAPE '\'
        OR COALESCE(a.description, '') ILIKE v_pat ESCAPE '\'
        OR COALESCE(a.owner_label, '') ILIKE v_pat ESCAPE '\'
        OR COALESCE(a.mime_type, '') ILIKE v_pat ESCAPE '\'
        OR a.owner_type ILIKE v_pat ESCAPE '\';
    SELECT COALESCE(jsonb_agg(to_jsonb(r)
                       ORDER BY r.created_at DESC, r.id DESC), '[]'::jsonb)
      INTO v_rows
      FROM (SELECT a.id, a.owner_type, a.owner_id, a.file_path, a.mime_type,
                   a.size_bytes, a.sha256, a.description, a.created_at,
                   a.owner_label
              FROM ui.attachments a
             WHERE v_pat IS NULL
                OR a.file_path ILIKE v_pat ESCAPE '\'
                OR COALESCE(a.description, '') ILIKE v_pat ESCAPE '\'
                OR COALESCE(a.owner_label, '') ILIKE v_pat ESCAPE '\'
                OR COALESCE(a.mime_type, '') ILIKE v_pat ESCAPE '\'
                OR a.owner_type ILIKE v_pat ESCAPE '\'
             ORDER BY a.created_at DESC, a.id DESC
             LIMIT v_size OFFSET (v_page - 1) * v_size) r;
    RETURN jsonb_build_object('rows', v_rows, 'total', v_total);
END $$;

-- ---------- 3. attachment owner picker ----------
-- Bounded search over customers / vehicles / jobs for the new-attachment
-- card; kinds are register_attachment owner_types. Empty search returns
-- the first page (limit rows) so the picker is never blank. Limit
-- defaults to 20 and is clamped to 1..50.
CREATE OR REPLACE FUNCTION api.owner_search(p_search text DEFAULT NULL,
    p_limit int DEFAULT 20)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_limit int := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 50);
    v_pat text;
    v_result jsonb;
BEGIN
    IF p_search IS NOT NULL AND btrim(p_search) <> '' THEN
        v_pat := '%' || replace(replace(replace(btrim(p_search),
                     '\', '\\'), '%', '\%'), '_', '\_') || '%';
    END IF;
    SELECT COALESCE(jsonb_agg(x ORDER BY x->>'kind', x->>'label', x->>'id'),
                    '[]'::jsonb)
      INTO v_result
      FROM (SELECT jsonb_build_object('kind', kind, 'id', id,
                                      'label', label) AS x
              FROM (
                SELECT 'customer' AS kind, c.id,
                       c.name || COALESCE(' · ' || c.phone, '') AS label
                  FROM app.customers c
                 WHERE c.deleted_at IS NULL
                   AND (v_pat IS NULL
                        OR c.name ILIKE v_pat ESCAPE '\'
                        OR COALESCE(c.phone, '') ILIKE v_pat ESCAPE '\')
                UNION ALL
                SELECT 'vehicle', v.id,
                       v.plate || ' — ' || v.make || ' ' || v.model
                           || ' · ' || c.name
                  FROM app.vehicles v
                  JOIN app.customers c ON c.id = v.customer_id
                 WHERE v.deleted_at IS NULL
                   AND (v_pat IS NULL
                        OR v.plate ILIKE v_pat ESCAPE '\'
                        OR (v.make || ' ' || v.model) ILIKE v_pat ESCAPE '\'
                        OR c.name ILIKE v_pat ESCAPE '\')
                UNION ALL
                SELECT 'job', j.id,
                       j.year || '/' || j.number
                           || COALESCE(' — ' || NULLIF(btrim(j.title), ''), '')
                           || ' · ' || c.name || ' · ' || v.plate
                  FROM app.jobs j
                  JOIN app.customers c ON c.id = j.customer_id
                  JOIN app.vehicles v ON v.id = j.vehicle_id
                 WHERE v_pat IS NULL
                    OR (j.year || '/' || j.number) ILIKE v_pat ESCAPE '\'
                    OR COALESCE(j.title, '') ILIKE v_pat ESCAPE '\'
                    OR c.name ILIKE v_pat ESCAPE '\'
                    OR v.plate ILIKE v_pat ESCAPE '\'
              ) owners
             ORDER BY kind, label, id
             LIMIT v_limit) picked;
    RETURN v_result;
END $$;

-- ---------- 4. reopen a closed day ----------
-- Admin password is required on every call when one is set (no session
-- concept). Deletes the day's worker_day_wages snapshots except workers
-- whose month is already closed; attendance is editable again after.
CREATE OR REPLACE FUNCTION api.reopen_day(p_date date,
    p_admin_password text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_total int;
    v_workers int;
    v_skipped int;
BEGIN
    IF api.admin_password_set()
       AND NOT api.verify_admin_password(p_admin_password) THEN
        RAISE EXCEPTION 'GM_ADMIN_PASSWORD: admin password is incorrect';
    END IF;
    SELECT count(*) INTO v_total
      FROM app.worker_day_wages WHERE work_date = p_date;
    IF v_total = 0 THEN
        RAISE EXCEPTION 'GM_DAY_NOT_CLOSED: % has no closed-day snapshot',
            p_date;
    END IF;
    SELECT count(*) INTO v_skipped
      FROM app.worker_day_wages dw
     WHERE dw.work_date = p_date
       AND EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                    WHERE st.worker_id = dw.worker_id
                      AND st.month = date_trunc('month', p_date)::date);
    IF v_skipped = v_total THEN
        RAISE EXCEPTION 'GM_MONTH_CLOSED: % is in a closed month for every worker',
            p_date;
    END IF;
    DELETE FROM app.worker_day_wages dw
     WHERE dw.work_date = p_date
       AND NOT EXISTS (SELECT 1 FROM app.worker_monthly_statements st
                        WHERE st.worker_id = dw.worker_id
                          AND st.month = date_trunc('month', p_date)::date);
    GET DIAGNOSTICS v_workers = ROW_COUNT;
    PERFORM api.log_event('day.reopened', 'settings', NULL,
        jsonb_build_object('date', p_date, 'workers', v_workers,
                           'skipped_month_closed', v_skipped));
    RETURN jsonb_build_object('date', p_date, 'workers', v_workers,
                              'skipped_month_closed', v_skipped);
END $$;

-- ---------- 5. closed-day lock on attendance ----------
-- Same signature/body as 009, plus the GM_DAY_CLOSED guard before any
-- write. set_attendance is the only direct day-edit path (the only
-- writer of worker_attendance); bonus/payment money records dated on a
-- closed day stay allowed, guarded only by assert_month_open as before.
CREATE OR REPLACE FUNCTION api.set_attendance(p_worker uuid, p_date date, p_status text,
    p_check_in timestamptz DEFAULT NULL, p_check_out timestamptz DEFAULT NULL,
    p_overtime_override numeric DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_old jsonb;
BEGIN
    PERFORM api.assert_month_open(p_worker, p_date);
    IF EXISTS (SELECT 1 FROM app.worker_day_wages
                WHERE worker_id = p_worker AND work_date = p_date) THEN
        RAISE EXCEPTION 'GM_DAY_CLOSED: % is closed for this worker; reopen the day first',
            p_date;
    END IF;
    SELECT to_jsonb(a) INTO v_old FROM app.worker_attendance a
     WHERE worker_id=p_worker AND work_date=p_date;
    INSERT INTO app.worker_attendance(worker_id, work_date, status, check_in, check_out,
                                      overtime_hours_override, notes)
    VALUES (p_worker, p_date, p_status, p_check_in, p_check_out, p_overtime_override, p_notes)
    ON CONFLICT (worker_id, work_date) DO UPDATE SET
        status=EXCLUDED.status, check_in=EXCLUDED.check_in, check_out=EXCLUDED.check_out,
        overtime_hours_override=EXCLUDED.overtime_hours_override, notes=EXCLUDED.notes,
        updated_at=now()
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.attendance_set','worker',p_worker,
        jsonb_build_object('date',p_date,'old',v_old,'status',p_status,
                           'check_in',p_check_in,'check_out',p_check_out,
                           'overtime_override',p_overtime_override));
    RETURN v_id;
END $$;

-- ---------- 6. product edit with price order + stock delta ----------
-- p_reference is products.sku, p_purchase_price is
-- products.default_purchase_price (same mapping as upsert_product, 002);
-- min_stock is untouched. NULL fields keep their current value (an
-- empty reference clears the sku). A non-zero stock delta inserts an
-- 'adjustment' movement; the balance is always derived, never stored.
CREATE OR REPLACE FUNCTION api.update_product(p_id uuid, p_name text,
    p_reference text, p_purchase_price numeric, p_sale_price numeric,
    p_stock_delta numeric DEFAULT 0, p_reason text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_old jsonb;
    v_delta numeric := COALESCE(p_stock_delta, 0);
    v_balance numeric;
BEGIN
    IF p_purchase_price IS NOT NULL AND p_sale_price IS NOT NULL
       AND p_sale_price <= p_purchase_price THEN
        RAISE EXCEPTION 'GM_PRICE_ORDER: sale price must exceed purchase price';
    END IF;
    SELECT to_jsonb(p) INTO v_old FROM app.products p
     WHERE p.id = p_id AND p.deleted_at IS NULL FOR UPDATE;
    IF v_old IS NULL THEN
        RAISE EXCEPTION 'GM_NOT_FOUND: product';
    END IF;
    UPDATE app.products SET
        name = COALESCE(NULLIF(btrim(p_name), ''), name),
        sku = CASE WHEN p_reference IS NULL THEN sku
                   ELSE NULLIF(btrim(p_reference), '') END,
        default_purchase_price = COALESCE(p_purchase_price,
                                          default_purchase_price),
        sale_price = COALESCE(p_sale_price, sale_price),
        updated_at = now()
     WHERE id = p_id;
    IF v_delta <> 0 THEN
        INSERT INTO app.stock_movements(product_id, movement_type,
            quantity_delta, unit_cost, reference_type, reason)
        VALUES (p_id, 'adjustment', v_delta, api.product_cost(p_id),
                'adjustment',
                COALESCE(NULLIF(btrim(p_reason), ''), 'product.updated'));
    END IF;
    v_balance := api.stock_balance(p_id);
    PERFORM api.log_event('product.updated', 'product', p_id,
        jsonb_build_object('old', v_old,
            'new', jsonb_build_object('name', p_name,
                'reference', p_reference,
                'purchase_price', p_purchase_price,
                'sale_price', p_sale_price),
            'stock_delta', v_delta, 'reason', p_reason,
            'balance', v_balance));
    RETURN jsonb_build_object('id', p_id, 'stock', v_balance);
END $$;

-- ---------- 7. big seed dataset (in-app, dear 22 Dec 2026) ----------
-- Port of scripts/seed_big_dataset.py into SQL: everything goes through
-- the api.* functions so stock, invoices and the audit log stay
-- consistent, and every created row (roots + derived lines/movements)
-- is recorded in app.seed_rows under a batch, so wipe_seed_data can
-- delete exactly the seeded rows and nothing else. Both functions
-- require p_confirm = true (GM_SEED_CONFIRM otherwise); the frontend
-- additionally admin-gates and confirms. Audit events (domain_events)
-- are append-only and stay; number sequences are not rolled back.
CREATE TABLE IF NOT EXISTS app.seed_batches (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scale numeric NOT NULL,
    counts jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now(),
    wiped_at timestamptz
);
CREATE TABLE IF NOT EXISTS app.seed_rows (
    batch_id uuid NOT NULL REFERENCES app.seed_batches(id),
    entity text NOT NULL,
    entity_id uuid NOT NULL,
    PRIMARY KEY (batch_id, entity, entity_id)
);
CREATE INDEX IF NOT EXISTS seed_rows_entity_idx
    ON app.seed_rows(entity, entity_id);
-- version columns + touch trigger, same as every app table in 024.
ALTER TABLE app.seed_batches ADD COLUMN IF NOT EXISTS version bigint;
ALTER TABLE app.seed_rows    ADD COLUMN IF NOT EXISTS version bigint;
DROP TRIGGER IF EXISTS zz_touch_version ON app.seed_batches;
CREATE TRIGGER zz_touch_version BEFORE INSERT OR UPDATE ON app.seed_batches
    FOR EACH ROW EXECUTE FUNCTION app.touch_version();
DROP TRIGGER IF EXISTS zz_touch_version ON app.seed_rows;
CREATE TRIGGER zz_touch_version BEFORE INSERT OR UPDATE ON app.seed_rows
    FOR EACH ROW EXECUTE FUNCTION app.touch_version();

CREATE OR REPLACE FUNCTION api.seed_big_dataset(p_scale numeric DEFAULT 1,
    p_confirm boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_batch uuid;
    v_scale numeric := COALESCE(p_scale, 1);
    n_customers int; n_products int; n_suppliers int; n_services int;
    n_workers int; n_purchases int; n_sales int; n_repairs int;
    n_appointments int; n_attendance int;
    v_first text[] := ARRAY['أمين','محمد','يوسف','خالد','رشيد','سفيان','وليد',
        'نبيل','كريم','عمر','ياسين','بلال','حسان','فارس','سليم','طارق','عادل',
        'منير','رامي','زهير','فاطمة','خديجة','مريم','أسماء','نادية','سارة',
        'ليلى','حنان','ريم','دنيا'];
    v_last text[] := ARRAY['بن عمر','حاجي','مرابط','قادري','بلعيد','شريف',
        'عمراني','بوزيد','سعدي','حمداني','زيتوني','مقراني','بوقرة','عثماني',
        'رحماني','سليماني','براهيمي','مزيان','قاسمي','حبيب'];
    v_makes text[] := ARRAY['Renault','Renault','Dacia','Dacia','Peugeot',
        'Peugeot','Hyundai','Hyundai','Kia','Kia','Toyota','Toyota',
        'Volkswagen','Seat','Fiat','Chevrolet'];
    v_models text[] := ARRAY['Symbol','Clio','Logan','Sandero','208','301',
        'Accent','i10','Picanto','Rio','Yaris','Corolla','Polo','Ibiza',
        'Tipo','Sail'];
    v_parts text[] := ARRAY['فلتر زيت','فلتر هواء','طقم فرامل','أقراص فرامل',
        'ممتص صدمات','بطارية','شمعة احتراق','حزام توقيت','مضخة ماء','رادياتور',
        'زيت محرك 5W40','زيت محرك 10W40','سائل تبريد','قابض','محمل عجلة',
        'ذراع تعليق','مصباح أمامي','مرآة جانبية','مساحات زجاج','فلتر وقود',
        'دينامو','بادئ تشغيل','عادم','حساس أكسجين','ثروتل','كمبروسر مكيف'];
    v_services text[] := ARRAY['تغيير زيت وفلاتر','فرامل أمامية','فرامل خلفية',
        'فحص كليماتيزور','تشخيص إلكتروني','ضبط زوايا العجلات','تغيير قابض',
        'تغيير حزام توقيت','تنظيف بخاخات','إصلاح تعليق','تغيير بطارية',
        'صيانة دورية'];
    v_reasons text[] := ARRAY['صوت في المحرك','تغيير زيت','فرامل ضعيفة',
        'كليماتيزور لا يبرد','اهتزاز عند السرعة','تسرب زيت','بطارية فارغة',
        'فحص شامل قبل السفر'];
    v_wilayas text[] := ARRAY['16','31','25','19','09','35','06','15'];
    v_customers uuid[] := '{}'; v_vehicles uuid[] := '{}';
    v_products uuid[] := '{}'; v_suppliers uuid[] := '{}';
    v_service_ids uuid[] := '{}'; v_workers uuid[] := '{}';
    i int; j int; k int; v_id uuid; v_id2 uuid; v_json jsonb;
    v_items jsonb; v_picked uuid[]; v_cost numeric; v_price numeric;
    v_name text; v_status text; v_date date; v_total numeric; v_pick uuid;
    v_counts jsonb;
BEGIN
    IF NOT COALESCE(p_confirm, false) THEN
        RAISE EXCEPTION 'GM_SEED_CONFIRM: seed_big_dataset requires p_confirm = true';
    END IF;
    IF v_scale <= 0 OR v_scale > 5 THEN
        RAISE EXCEPTION 'GM_SEED_SCALE: scale must be in (0, 5]';
    END IF;
    n_customers    := GREATEST(1, round(2000 * v_scale)::int);
    n_products     := GREATEST(1, round(1200 * v_scale)::int);
    n_suppliers    := GREATEST(1, round(60 * v_scale)::int);
    n_services     := GREATEST(1, round(40 * v_scale)::int);
    n_workers      := GREATEST(1, round(35 * v_scale)::int);
    n_purchases    := GREATEST(1, round(800 * v_scale)::int);
    n_sales        := GREATEST(1, round(800 * v_scale)::int);
    n_repairs      := GREATEST(1, round(1500 * v_scale)::int);
    n_appointments := GREATEST(1, round(600 * v_scale)::int);
    n_attendance   := GREATEST(1, round(120 * v_scale)::int);

    INSERT INTO app.seed_batches(scale) VALUES (v_scale)
    RETURNING id INTO v_batch;

    -- workers + pay rates + sampled attendance over ~2 years
    FOR i IN 1..n_workers LOOP
        v_id := api.upsert_worker(NULL,
            v_first[1 + floor(random() * array_length(v_first, 1))::int]
            || ' ' ||
            v_last[1 + floor(random() * array_length(v_last, 1))::int],
            '05' || lpad(floor(random() * 100000000)::bigint::text, 8, '0'));
        v_workers := v_workers || v_id;
        INSERT INTO app.seed_rows VALUES (v_batch, 'workers', v_id);
        v_id2 := api.set_worker_pay_rate(v_id, CURRENT_DATE - 730, 'monthly',
                     60000 + floor(random() * 40000)::int, 500);
        INSERT INTO app.seed_rows VALUES (v_batch, 'worker_pay_rates', v_id2);
    END LOOP;
    FOREACH v_id IN ARRAY v_workers LOOP
        FOR i IN 1..n_attendance LOOP
            v_date := CURRENT_DATE - floor(random() * 730)::int;
            v_status := (ARRAY['present','present','present','present',
                               'absent','half_day','rest','paid_leave'])
                        [1 + floor(random() * 8)::int];
            BEGIN
                v_id2 := api.set_attendance(v_id, v_date, v_status,
                    CASE WHEN v_status IN ('present','half_day')
                         THEN (v_date + time '08:00')::timestamptz END,
                    CASE WHEN v_status IN ('present','half_day')
                         THEN (v_date + time '17:00')::timestamptz END);
                INSERT INTO app.seed_rows VALUES (v_batch, 'worker_attendance', v_id2)
                ON CONFLICT DO NOTHING;
            EXCEPTION WHEN OTHERS THEN NULL;  -- duplicate sampled day etc.
            END;
        END LOOP;
    END LOOP;

    -- suppliers / services / products (vente > achat always)
    FOR i IN 1..n_suppliers LOOP
        v_id := api.upsert_supplier(NULL, 'مورد قطع تجريبي ' || i,
            '05' || lpad(floor(random() * 100000000)::bigint::text, 8, '0'), NULL);
        v_suppliers := v_suppliers || v_id;
        INSERT INTO app.seed_rows VALUES (v_batch, 'suppliers', v_id);
    END LOOP;
    FOR i IN 1..n_services LOOP
        v_name := v_services[1 + (i - 1) % array_length(v_services, 1)]
            || CASE WHEN i > array_length(v_services, 1)
                    THEN ' ' || ((i - 1) / array_length(v_services, 1) + 1)
                    ELSE '' END;
        v_id := api.upsert_service(NULL, v_name, NULL,
                    1500 + floor(random() * 58)::int * 500);
        v_service_ids := v_service_ids || v_id;
        INSERT INTO app.seed_rows VALUES (v_batch, 'services', v_id);
    END LOOP;
    FOR i IN 1..n_products LOOP
        v_name := v_parts[1 + (i - 1) % array_length(v_parts, 1)]
            || CASE WHEN i > array_length(v_parts, 1)
                    THEN ' ' || ((i - 1) / array_length(v_parts, 1) + 1)
                    ELSE '' END;
        v_cost := 200 + floor(random() * 797)::int * 50;
        v_price := round(v_cost * (1.25 + random() * 0.65) / 10) * 10;
        IF v_price <= v_cost THEN v_price := v_cost + 10; END IF;
        v_id := api.upsert_product(NULL, v_name,
                    'SEED-' || substr(v_batch::text, 1, 8) || '-'
                        || lpad(i::text, 5, '0'),
                    v_cost, v_price, floor(random() * 6)::int);
        v_products := v_products || v_id;
        INSERT INTO app.seed_rows VALUES (v_batch, 'products', v_id);
    END LOOP;

    -- customers + vehicles (1, sometimes 2 per customer; Algerian plates)
    FOR i IN 1..n_customers LOOP
        v_id := api.upsert_customer(NULL,
            v_first[1 + floor(random() * array_length(v_first, 1))::int]
            || ' ' ||
            v_last[1 + floor(random() * array_length(v_last, 1))::int],
            '05' || lpad(floor(random() * 100000000)::bigint::text, 8, '0'),
            NULL, 'seed:' || v_batch);
        v_customers := v_customers || v_id;
        INSERT INTO app.seed_rows VALUES (v_batch, 'customers', v_id);
        FOR j IN 1..(1 + (random() < 0.35)::int) LOOP
            k := 1 + floor(random() * array_length(v_makes, 1))::int;
            v_id2 := NULL;
            FOR attempt IN 1..10 LOOP
                BEGIN
                    v_id2 := api.upsert_vehicle(NULL, v_id, v_makes[k], v_models[k],
                        lpad((10000 + floor(random() * 89999)::int)::text, 5, '0')
                        || '-' || lpad((100 + floor(random() * 899)::int)::text, 3, '0')
                        || '-' || v_wilayas[1 + floor(random() * array_length(v_wilayas, 1))::int],
                        2008 + floor(random() * 17)::int);
                    EXIT;
                EXCEPTION WHEN unique_violation THEN v_id2 := NULL;
                END;
            END LOOP;
            IF v_id2 IS NOT NULL THEN
                v_vehicles := v_vehicles || v_id2;
                INSERT INTO app.seed_rows VALUES (v_batch, 'vehicles', v_id2);
            END IF;
        END LOOP;
    END LOOP;

    -- purchases (achat factures) spread over 2 years, 1-4 lines
    FOR i IN 1..n_purchases LOOP
        v_items := '[]'::jsonb; v_picked := '{}';
        FOR j IN 1..(1 + floor(random() * 4)::int) LOOP
            v_id := v_products[1 + floor(random() * array_length(v_products, 1))::int];
            IF v_id = ANY (v_picked) THEN CONTINUE; END IF;
            v_picked := v_picked || v_id;
            SELECT default_purchase_price, sale_price INTO v_cost, v_price
              FROM app.products WHERE id = v_id;
            v_items := v_items || jsonb_build_object('product_id', v_id,
                'quantity', 1 + floor(random() * 20)::int,
                'unit_cost', v_cost, 'sale_price', v_price);
        END LOOP;
        v_json := api.record_purchase(
            v_suppliers[1 + floor(random() * array_length(v_suppliers, 1))::int],
            v_items, CURRENT_DATE - floor(random() * 730)::int);
        v_id := (v_json->>'id')::uuid;
        INSERT INTO app.seed_rows VALUES (v_batch, 'purchases', v_id);
        INSERT INTO app.seed_rows
            SELECT v_batch, 'purchase_items', id FROM app.purchase_items
             WHERE purchase_id = v_id ON CONFLICT DO NOTHING;
        INSERT INTO app.seed_rows
            SELECT v_batch, 'stock_movements', id FROM app.stock_movements
             WHERE reference_type = 'purchase' AND reference_id = v_id
            ON CONFLICT DO NOTHING;
    END LOOP;

    -- direct sales (vente factures), negative stock confirmed
    FOR i IN 1..n_sales LOOP
        v_items := '[]'::jsonb; v_picked := '{}';
        FOR j IN 1..(1 + floor(random() * 3)::int) LOOP
            v_id := v_products[1 + floor(random() * array_length(v_products, 1))::int];
            IF v_id = ANY (v_picked) THEN CONTINUE; END IF;
            v_picked := v_picked || v_id;
            SELECT sale_price INTO v_price FROM app.products WHERE id = v_id;
            v_items := v_items || jsonb_build_object('product_id', v_id,
                'quantity', 1 + floor(random() * 4)::int,
                'unit_price', v_price);
        END LOOP;
        v_json := api.record_sale(
            v_customers[1 + floor(random() * array_length(v_customers, 1))::int],
            v_items, true, CURRENT_DATE - floor(random() * 730)::int);
        v_id := (v_json->>'id')::uuid;
        INSERT INTO app.seed_rows VALUES (v_batch, 'sales', v_id);
        INSERT INTO app.seed_rows
            SELECT v_batch, 'sale_items', id FROM app.sale_items
             WHERE sale_id = v_id ON CONFLICT DO NOTHING;
        INSERT INTO app.seed_rows
            SELECT v_batch, 'stock_movements', sm.id FROM app.stock_movements sm
              JOIN app.sale_items si ON si.id = sm.reference_id
             WHERE sm.reference_type = 'sale_item' AND si.sale_id = v_id
            ON CONFLICT DO NOTHING;
    END LOOP;

    -- repairs / job cards with services + parts, invoice, payment/debt mix
    FOR i IN 1..n_repairs LOOP
        v_pick := v_vehicles[1 + floor(random() * array_length(v_vehicles, 1))::int];
        SELECT id, customer_id INTO v_id, v_id2 FROM app.vehicles
         WHERE id = v_pick;
        v_json := api.start_repair(v_id2, v_id,
            ARRAY[v_workers[1 + floor(random() * array_length(v_workers, 1))::int]],
            NULL, 'normal', 50000 + floor(random() * 200000)::int,
            v_reasons[1 + floor(random() * array_length(v_reasons, 1))::int]);
        v_id := (v_json->>'id')::uuid;  -- work order; v_id2 = customer
        INSERT INTO app.seed_rows VALUES (v_batch, 'work_orders', v_id);
        INSERT INTO app.seed_rows VALUES (v_batch, 'jobs', (v_json->>'job_id')::uuid)
        ON CONFLICT DO NOTHING;
        FOR j IN 1..(1 + floor(random() * 3)::int) LOOP
            v_pick := v_service_ids[1 + floor(random() * array_length(v_service_ids, 1))::int];
            SELECT id, default_price INTO v_id2, v_price FROM app.services
             WHERE id = v_pick;
            INSERT INTO app.seed_rows VALUES (v_batch, 'work_order_services',
                api.add_work_order_service(v_id, v_id2, 'خدمة', 1, v_price, NULL, NULL));
        END LOOP;
        SELECT customer_id INTO v_id2 FROM app.work_orders WHERE id = v_id;
        FOR j IN 1..(1 + floor(random() * 3)::int) LOOP
            v_pick := v_products[1 + floor(random() * array_length(v_products, 1))::int];
            SELECT id, sale_price INTO v_id2, v_price FROM app.products
             WHERE id = v_pick;
            v_json := api.add_work_order_product(v_id, v_id2,
                          1 + floor(random() * 2)::int, v_price, true,
                          'installed', NULL, NULL);
            INSERT INTO app.seed_rows VALUES (v_batch, 'work_order_products',
                (v_json->>'id')::uuid);
            INSERT INTO app.seed_rows
                SELECT v_batch, 'stock_movements', id FROM app.stock_movements
                 WHERE reference_type = 'work_order_product'
                   AND reference_id = (v_json->>'id')::uuid
                ON CONFLICT DO NOTHING;
        END LOOP;
        IF random() < 0.8 THEN
            SELECT customer_id INTO v_id2 FROM app.work_orders WHERE id = v_id;
            v_id2 := api.create_invoice_draft(v_id2, v_id, NULL, random() < 0.3);
            INSERT INTO app.seed_rows VALUES (v_batch, 'invoices', v_id2);
            PERFORM api.approve_invoice(v_id2);
            INSERT INTO app.seed_rows
                SELECT v_batch, 'invoice_items', id FROM app.invoice_items
                 WHERE invoice_id = v_id2 ON CONFLICT DO NOTHING;
            SELECT total_ttc, customer_id INTO v_total, v_id
              FROM app.invoices WHERE id = v_id2;
            IF random() < 0.7 AND v_total > 0 THEN
                v_id := api.record_customer_payment(v_id,
                    round(v_total * 0.5, 2), 'cash',
                    jsonb_build_array(jsonb_build_object('invoice_id', v_id2,
                        'amount', round(v_total * 0.5, 2))),
                    CURRENT_DATE - floor(random() * 60)::int);
                INSERT INTO app.seed_rows VALUES (v_batch, 'customer_payments', v_id);
                INSERT INTO app.seed_rows
                    SELECT v_batch, 'customer_payment_allocations', id
                      FROM app.customer_payment_allocations
                     WHERE payment_id = v_id ON CONFLICT DO NOTHING;
            END IF;
            SELECT work_order_id INTO v_id FROM app.invoices WHERE id = v_id2;
            PERFORM api.set_work_order_status(v_id,
                (ARRAY['ready','delivered','delivered'])
                [1 + floor(random() * 3)::int]);
        END IF;
    END LOOP;

    -- future appointments
    FOR i IN 1..n_appointments LOOP
        v_pick := v_vehicles[1 + floor(random() * array_length(v_vehicles, 1))::int];
        SELECT id, customer_id INTO v_id, v_id2 FROM app.vehicles
         WHERE id = v_pick;
        BEGIN
            v_json := api.create_appointment(v_id2, v_id,
                now() + floor(random() * 30)::int * interval '1 day'
                      + (8 + floor(random() * 8)::int) * interval '1 hour',
                60, 'موعد صيانة', 'normal', true);
            INSERT INTO app.seed_rows VALUES (v_batch, 'appointments',
                (v_json->>'id')::uuid);
            INSERT INTO app.seed_rows VALUES (v_batch, 'jobs',
                (v_json->>'job_id')::uuid) ON CONFLICT DO NOTHING;
            INSERT INTO app.seed_rows
                SELECT v_batch, 'appointment_history', id
                  FROM app.appointment_history
                 WHERE appointment_id = (v_json->>'id')::uuid
                ON CONFLICT DO NOTHING;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END LOOP;

    SELECT jsonb_build_object(
        'batch_id', v_batch, 'scale', v_scale,
        'customers',    (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'customers'),
        'vehicles',     (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'vehicles'),
        'products',     (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'products'),
        'suppliers',    (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'suppliers'),
        'services',     (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'services'),
        'workers',      (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'workers'),
        'attendance',   (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'worker_attendance'),
        'purchases',    (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'purchases'),
        'sales',        (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'sales'),
        'repairs',      (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'work_orders'),
        'jobs',         (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'jobs'),
        'invoices',     (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'invoices'),
        'payments',     (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'customer_payments'),
        'appointments', (SELECT count(*) FROM app.seed_rows WHERE batch_id = v_batch AND entity = 'appointments'))
      INTO v_counts;
    UPDATE app.seed_batches SET counts = v_counts WHERE id = v_batch;
    PERFORM api.log_event('seed.created', 'seed', v_batch, v_counts);
    RETURN v_counts;
END $$;

-- Deletes ONLY rows recorded in app.seed_rows (all batches), FK-safe
-- order. Append-only / invoice guards are bypassed for this delete via
-- session_replication_role (garage_owner is the initdb superuser, see
-- 024); FK order is still honoured manually. Real rows that reference
-- seeded rows (e.g. a real payment on a seeded invoice, a closed month
-- for a seeded worker) are NOT deleted: their FK then blocks the wipe
-- and the whole call rolls back. Audit events stay (append-only).
CREATE OR REPLACE FUNCTION api.wipe_seed_data(p_confirm boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE
    v_counts jsonb := '{}'::jsonb;
    v_n int;
    r record;
BEGIN
    IF NOT COALESCE(p_confirm, false) THEN
        RAISE EXCEPTION 'GM_SEED_CONFIRM: wipe_seed_data requires p_confirm = true';
    END IF;
    PERFORM set_config('session_replication_role', 'replica', true);
    FOR r IN SELECT * FROM (VALUES
        ('customer_payment_allocations', 'payments_allocations'),
        ('customer_payments', 'payments'),
        ('invoice_items', 'invoice_items'),
        ('invoices', 'invoices'),
        ('appointment_history', 'appointment_history'),
        ('work_order_services', 'work_order_services'),
        ('work_order_products', 'work_order_products'),
        ('purchase_items', 'purchase_items'),
        ('sale_items', 'sale_items'),
        ('stock_movements', 'stock_movements'),
        ('purchases', 'purchases'),
        ('sales', 'sales'),
        ('appointments', 'appointments'),
        ('work_orders', 'repairs'),
        ('jobs', 'jobs'),
        ('worker_attendance', 'attendance'),
        ('worker_pay_rates', 'worker_pay_rates'),
        ('workers', 'workers'),
        ('vehicles', 'vehicles'),
        ('customers', 'customers'),
        ('products', 'products'),
        ('services', 'services'),
        ('suppliers', 'suppliers')
    ) AS t(entity, label) LOOP
        IF r.entity = 'work_orders' THEN
            DELETE FROM app.work_order_workers
             WHERE work_order_id IN (SELECT entity_id FROM app.seed_rows
                                      WHERE entity = 'work_orders');
            GET DIAGNOSTICS v_n = ROW_COUNT;
            v_counts := v_counts || jsonb_build_object('work_order_workers', v_n);
        END IF;
        IF r.entity = 'workers' THEN
            -- Derived day-close snapshots of seeded workers go with them;
            -- earnings/payments/statements (real money) do not and will
            -- FK-block the worker delete instead.
            DELETE FROM app.worker_day_wages
             WHERE worker_id IN (SELECT entity_id FROM app.seed_rows
                                  WHERE entity = 'workers');
            GET DIAGNOSTICS v_n = ROW_COUNT;
            v_counts := v_counts || jsonb_build_object('worker_day_wages', v_n);
        END IF;
        EXECUTE format('DELETE FROM app.%I WHERE id IN '
                       '(SELECT entity_id FROM app.seed_rows WHERE entity = $1)',
                       r.entity) USING r.entity;
        GET DIAGNOSTICS v_n = ROW_COUNT;
        v_counts := v_counts || jsonb_build_object(r.label, v_n);
    END LOOP;
    DELETE FROM app.seed_rows;
    UPDATE app.seed_batches SET wiped_at = now() WHERE wiped_at IS NULL;
    PERFORM set_config('session_replication_role', 'origin', true);
    PERFORM api.log_event('seed.wiped', 'seed', NULL, v_counts);
    RETURN v_counts;
END $$;


GRANT EXECUTE ON FUNCTION api.audit_trail_page(int, int, text),
    api.attachments_page(int, int, text),
    api.owner_search(text, int),
    api.reopen_day(date, text),
    api.set_attendance(uuid, date, text, timestamptz, timestamptz, numeric, text),
    api.update_product(uuid, text, text, numeric, numeric, numeric, text),
    api.seed_big_dataset(numeric, boolean),
    api.wipe_seed_data(boolean)
    TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 27)
WHERE id = 1;

COMMIT;
