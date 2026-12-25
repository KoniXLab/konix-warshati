-- Garage Manager — DEV DEMO SEED (never applied in packaged builds).
-- Mirrors the browser demo seed in app/src/data/client.ts so that
-- `npm run dev` (browser demo) and `npm run electron:dev` (real DB)
-- show the same workshop. main.cjs applies this only when
-- !app.isPackaged && GM_SEED_DEMO=1 && app.customers is empty.
-- Uses api.* functions with CURRENT_DATE-relative times (Africa/Algiers).
BEGIN;
DO $$
DECLARE
    c_amine uuid; c_khaled uuid; c_youcef uuid; c_mohamed uuid;
    v_symbol uuid; v_208 uuid; v_clio uuid; v_logan uuid;
    w_soufiane uuid; w_walid uuid; w_nabil uuid; w_omar uuid;
    p_filter uuid; p_brakes uuid; p_oil uuid;
    svc_brakes uuid; svc_vidange uuid; svc_clim uuid;
    sup uuid;
    wo1 uuid; wo2 uuid; wo3 uuid;
    inv uuid;
    today date := CURRENT_DATE;
BEGIN
    IF EXISTS (SELECT 1 FROM app.customers) THEN
        RAISE NOTICE 'dev-seed: customers already exist, skipping';
        RETURN;
    END IF;

    PERFORM api.update_settings(
        '{"workshop_name":"ورشة النور","tva_services":9,"tva_goods":19}'::jsonb);

    -- customers + vehicles (demo: أمين/خالد/يوسف + محمد for waiting_part)
    c_amine   := api.upsert_customer(NULL, 'أمين ب.', '0550000000');
    c_khaled  := api.upsert_customer(NULL, 'خالد س.', '0661111111');
    c_youcef  := api.upsert_customer(NULL, 'يوسف م.', '0772222222');
    c_mohamed := api.upsert_customer(NULL, 'محمد ل.', '0553333333');
    v_symbol := api.upsert_vehicle(NULL, c_amine,   'Renault', 'Symbol', '12345-116-16', 2019, 'VF1ABC12345678901');
    v_208    := api.upsert_vehicle(NULL, c_khaled,  'Peugeot', '208',    '22222-116-16', 2021, 'VF3XYZ98765432109');
    v_clio   := api.upsert_vehicle(NULL, c_youcef,  'Renault', 'Clio',   '11111-114-16', 2018, NULL);
    v_logan  := api.upsert_vehicle(NULL, c_mohamed, 'Dacia',   'Logan',  '67890-115-16', 2017, NULL);

    -- workers + pay rates + today's attendance (3 present, عمر absent)
    w_soufiane := api.upsert_worker(NULL, 'سفيان', '0552222222');
    w_walid    := api.upsert_worker(NULL, 'وليد', NULL);
    w_nabil    := api.upsert_worker(NULL, 'نبيل', NULL);
    w_omar     := api.upsert_worker(NULL, 'عمر', NULL);
    PERFORM api.set_worker_pay_rate(w_soufiane, date_trunc('month', today)::date, 'monthly', 60000, 500);
    PERFORM api.set_worker_pay_rate(w_walid,    date_trunc('month', today)::date, 'monthly', 50000, 400);
    PERFORM api.set_worker_pay_rate(w_nabil,    date_trunc('month', today)::date, 'daily',    2500, 300);
    PERFORM api.set_worker_pay_rate(w_omar,     date_trunc('month', today)::date, 'monthly', 45000, 350);
    PERFORM api.set_attendance(w_soufiane, today, 'present',
        (today + time '08:02') AT TIME ZONE 'Africa/Algiers', NULL);
    PERFORM api.set_attendance(w_walid, today, 'present',
        (today + time '07:58') AT TIME ZONE 'Africa/Algiers',
        (today + time '17:40') AT TIME ZONE 'Africa/Algiers');
    PERFORM api.set_attendance(w_nabil, today, 'present',
        (today + time '08:15') AT TIME ZONE 'Africa/Algiers',
        (today + time '16:05') AT TIME ZONE 'Africa/Algiers');
    PERFORM api.set_attendance(w_omar, today, 'absent', NULL, NULL);

    -- services + products + supplier + opening stock via purchase
    svc_brakes  := api.upsert_service(NULL, 'تغيير فرامل أمامية', 'Freins avant', 10000);
    svc_vidange := api.upsert_service(NULL, 'تغيير زيت وفلاتر', 'Vidange', 3500);
    svc_clim    := api.upsert_service(NULL, 'فحص كليماتيزور', 'Climatisation', 5000);
    p_filter := api.upsert_product(NULL, 'فلتر زيت', 'OF-1', 530, 800, 2);
    p_brakes := api.upsert_product(NULL, 'طقم فرامل', 'BR-7', 4200, 6500, 2);
    p_oil    := api.upsert_product(NULL, 'زيت محرك 5W40 (لتر)', 'OIL-5', 610, 900, 10);
    sup := api.upsert_supplier(NULL, 'مورد القطع', '0551111111');
    PERFORM api.upsert_supplier(NULL, 'قطع الغيار الجنوب', '0663333333');
    PERFORM api.record_purchase(sup, jsonb_build_array(
        jsonb_build_object('product_id', p_filter, 'quantity', 10, 'unit_cost', 530),
        jsonb_build_object('product_id', p_brakes, 'quantity', 8,  'unit_cost', 4200),
        jsonb_build_object('product_id', p_oil,    'quantity', 50, 'unit_cost', 610)),
        today, 'مخزون افتتاحي (demo)');

    -- today's appointments
    PERFORM api.create_appointment(c_khaled, v_208,
        (today + time '10:30') AT TIME ZONE 'Africa/Algiers',
        180, 'تغيير زيت وفلاتر', 'normal', true);
    PERFORM api.create_appointment(c_mohamed, v_logan,
        (today + time '13:00') AT TIME ZONE 'Africa/Algiers',
        NULL, 'كليماتيزور', 'urgent', true);

    -- WO1 in_repair: أمين, فرامل + 2× فلتر = 11600 HT (demo invoice)
    wo1 := (api.start_repair(c_amine, v_symbol,
        ARRAY[w_soufiane, w_walid], NULL, 'normal')->>'id')::uuid;
    PERFORM api.add_work_order_service(wo1, svc_brakes,
        'تغيير فرامل أمامية', 1, 10000, w_soufiane, 2000);
    PERFORM api.add_work_order_product(wo1, p_filter, 2, 800);

    -- WO2 waiting_part: محمد, كليماتيزور
    wo2 := (api.start_repair(c_mohamed, v_logan,
        ARRAY[w_soufiane], NULL, 'normal')->>'id')::uuid;
    PERFORM api.add_work_order_service(wo2, svc_clim,
        'فحص كليماتيزور', 1, 5000, w_soufiane, 1000);
    PERFORM api.add_work_order_service(wo2, svc_vidange,
        'تغيير زيت وفلاتر', 1, 3500, w_soufiane, 700);
    PERFORM api.set_work_order_status(wo2, 'waiting_part');

    -- WO3 ready: يوسف, فرامل + طقم + زيت
    wo3 := (api.start_repair(c_youcef, v_clio,
        ARRAY[w_nabil], NULL, 'urgent')->>'id')::uuid;
    PERFORM api.add_work_order_service(wo3, svc_brakes,
        'تغيير فرامل أمامية', 1, 10000, w_nabil, 2000);
    PERFORM api.add_work_order_product(wo3, p_brakes, 1, 6500);
    PERFORM api.add_work_order_product(wo3, p_oil, 5, 900);
    PERFORM api.set_work_order_status(wo3, 'ready');

    -- approved invoice on WO1 (TVA) with partial payment 6000
    inv := api.create_invoice_draft(c_amine, wo1, NULL, true);
    PERFORM api.approve_invoice(inv);
    BEGIN
        PERFORM api.record_customer_payment(c_amine, 6000, 'cash',
            jsonb_build_array(jsonb_build_object('invoice_id', inv, 'amount', 6000)),
            today, NULL);
    EXCEPTION WHEN OTHERS THEN
        -- Older DB builds break on allocations; keep the cash-in anyway.
        RAISE NOTICE 'dev-seed: allocated payment failed (%), recording unallocated', SQLERRM;
        PERFORM api.record_customer_payment(c_amine, 6000, 'cash',
            '[]'::jsonb, today, NULL);
    END;

    -- today's expenses
    PERFORM api.record_expense('كهرباء', 3500, today, NULL);
    PERFORM api.record_expense('وقود', 2000, today, 'نقل قطع');

    RAISE NOTICE 'dev-seed: demo data applied';
END $$;
COMMIT;
