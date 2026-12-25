-- Garage Manager — workers, payments, invoices (migration 004)
BEGIN;

-- ---------- workers ----------
-- Internal: a closed month is frozen for attendance/bonus/payment entries.
CREATE OR REPLACE FUNCTION api.assert_month_open(p_worker uuid, p_date date)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM app.worker_monthly_statements
                WHERE worker_id = p_worker
                  AND month = date_trunc('month', p_date)::date) THEN
        RAISE EXCEPTION 'GM_MONTH_CLOSED: % is already closed for this worker',
            date_trunc('month', p_date)::date;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION api.set_attendance(p_worker uuid, p_date date, p_status text,
    p_check_in timestamptz DEFAULT NULL, p_check_out timestamptz DEFAULT NULL,
    p_overtime_override numeric DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_old jsonb;
BEGIN
    PERFORM api.assert_month_open(p_worker, p_date);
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

-- Overtime hours for one attendance row: manual override wins, else
-- worked duration minus that weekday's standard hours from settings.
CREATE OR REPLACE FUNCTION api.attendance_overtime(p_attendance uuid)
RETURNS numeric LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE a record; v_std numeric; v_worked numeric;
BEGIN
    SELECT * INTO a FROM app.worker_attendance WHERE id=p_attendance;
    IF a IS NULL OR a.status NOT IN ('present','half_day') THEN RETURN 0; END IF;
    IF a.overtime_hours_override IS NOT NULL THEN RETURN a.overtime_hours_override; END IF;
    IF a.check_in IS NULL OR a.check_out IS NULL THEN RETURN 0; END IF;
    SELECT COALESCE((standard_hours ->> extract(dow FROM a.work_date)::int::text)::numeric, 8)
      INTO v_std FROM app.settings WHERE id=1;
    IF a.status='half_day' THEN v_std := v_std / 2; END IF;
    v_worked := extract(epoch FROM (a.check_out - a.check_in)) / 3600.0;
    RETURN GREATEST(round((v_worked - v_std)::numeric, 2), 0);
END $$;

CREATE OR REPLACE FUNCTION api.record_worker_bonus(p_worker uuid, p_amount numeric,
    p_earned_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    p_earned_on := COALESCE(p_earned_on, CURRENT_DATE);
    PERFORM api.assert_month_open(p_worker, p_earned_on);
    INSERT INTO app.worker_earnings(worker_id, kind, amount, earned_on, notes)
    VALUES (p_worker, 'bonus', p_amount, p_earned_on, p_notes) RETURNING id INTO v_id;
    PERFORM api.log_event('worker.bonus_earned','worker',p_worker,
        jsonb_build_object('amount',p_amount,'earned_on',p_earned_on));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.record_worker_payment(p_worker uuid, p_amount numeric,
    p_kind text, p_method text DEFAULT 'cash', p_paid_on date DEFAULT CURRENT_DATE,
    p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    p_paid_on := COALESCE(p_paid_on, CURRENT_DATE);
    PERFORM api.assert_month_open(p_worker, p_paid_on);
    INSERT INTO app.worker_payments(worker_id, amount, kind, method, paid_on, notes)
    VALUES (p_worker, p_amount, p_kind, p_method, p_paid_on, p_notes) RETURNING id INTO v_id;
    PERFORM api.log_event('worker.money_taken','worker',p_worker,
        jsonb_build_object('amount',p_amount,'kind',p_kind,'method',p_method,'paid_on',p_paid_on));
    RETURN v_id;
END $$;

-- Monthly statement. Absence deduction = monthly wage / 26 per absent day
-- (half day and unpaid leave pro-rata). Bonus counts when earned, is deducted
-- only when later paid. Refuses to close with a missing check-out.
CREATE OR REPLACE FUNCTION api.close_worker_month(p_worker uuid, p_month date)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE
    v_month date := date_trunc('month', p_month)::date;
    v_end date := (date_trunc('month', p_month) + interval '1 month - 1 day')::date;
    r record; v_missing int;
    v_present numeric; v_absent numeric; v_ot_hours numeric;
    v_base numeric := 0; v_deduction numeric := 0; v_ot_amount numeric;
    v_bonuses numeric; v_service numeric; v_taken numeric; v_remaining numeric; v_id uuid;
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
    IF r IS NULL THEN RAISE EXCEPTION 'GM_NO_PAY_RATE: set a pay rate first'; END IF;

    SELECT count(*) INTO v_missing FROM app.worker_attendance
     WHERE worker_id=p_worker AND work_date BETWEEN v_month AND v_end
       AND status IN ('present','half_day') AND check_out IS NULL;
    IF v_missing > 0 THEN
        RAISE EXCEPTION 'GM_MISSING_CHECKOUT: % day(s) without check-out; complete them first', v_missing;
    END IF;

    SELECT COALESCE(sum(CASE status WHEN 'present' THEN 1 WHEN 'half_day' THEN 0.5 ELSE 0 END),0),
           COALESCE(sum(CASE status WHEN 'absent' THEN 1 WHEN 'unpaid_leave' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END),0)
      INTO v_present, v_absent
      FROM app.worker_attendance
     WHERE worker_id=p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(api.attendance_overtime(id)),0) INTO v_ot_hours
      FROM app.worker_attendance
     WHERE worker_id=p_worker AND work_date BETWEEN v_month AND v_end;
    v_ot_amount := round(v_ot_hours * r.overtime_hourly, 2);

    SELECT COALESCE(sum(amount) FILTER (WHERE kind='bonus'),0),
           COALESCE(sum(amount) FILTER (WHERE kind='service'),0)
      INTO v_bonuses, v_service
      FROM app.worker_earnings
     WHERE worker_id=p_worker AND earned_on BETWEEN v_month AND v_end;

    SELECT COALESCE(sum(amount),0) INTO v_taken FROM app.worker_payments
     WHERE worker_id=p_worker AND paid_on BETWEEN v_month AND v_end;

    IF r.pay_type = 'monthly' THEN
        v_base := r.pay_rate;
        v_deduction := round(r.pay_rate / 26.0 * v_absent, 2);
    ELSIF r.pay_type = 'daily' THEN
        v_base := round(r.pay_rate * v_present, 2);
    ELSE -- per_service
        v_base := v_service;
    END IF;

    -- Service earnings are owed on top of monthly/daily pay too; for
    -- per_service they already are the base, so do not count them twice.
    v_remaining := v_base - v_deduction + v_ot_amount + v_bonuses
                 + CASE WHEN r.pay_type = 'per_service' THEN 0 ELSE v_service END
                 - v_taken;

    INSERT INTO app.worker_monthly_statements(worker_id, month, pay_type, base_amount,
        absence_deduction, overtime_hours, overtime_amount, bonuses, taken, remaining, detail)
    VALUES (p_worker, v_month, r.pay_type, v_base, v_deduction, v_ot_hours, v_ot_amount,
            v_bonuses, v_taken, v_remaining,
            jsonb_build_object('present_days',v_present,'absent_days',v_absent,
                               'pay_rate',r.pay_rate,'service_earnings',v_service))
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.month_closed','worker',p_worker,
        jsonb_build_object('month',v_month,'base',v_base,'deduction',v_deduction,
                           'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
                           'taken',v_taken,'remaining',v_remaining));
    RETURN jsonb_build_object('id',v_id,'month',v_month,'pay_type',r.pay_type,'base',v_base,
        'absence_deduction',v_deduction,'overtime_hours',v_ot_hours,
        'overtime_amount',v_ot_amount,'bonuses',v_bonuses,
        'service_earnings',v_service,'taken',v_taken,
        'remaining',v_remaining);
END $$;

-- ---------- payments & expenses ----------
CREATE OR REPLACE FUNCTION api.record_customer_payment(p_customer uuid, p_amount numeric,
    p_method text DEFAULT 'cash', p_allocations jsonb DEFAULT '[]'::jsonb,
    p_paid_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; it jsonb; r record; v_allocated numeric := 0;
        inv record; v_remaining numeric;
BEGIN
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'GM_PAYMENT_AMOUNT: amount must be > 0';
    END IF;
    p_paid_on := COALESCE(p_paid_on, CURRENT_DATE);
    -- Validate every allocation first (rows locked, duplicates merged):
    -- invoice exists, is approved, belongs to this customer, and the
    -- allocated amount is positive and within the remaining balance.
    FOR r IN
        SELECT jsonb_build_object('invoice_id', invoice_id, 'amount', sum(amount)) AS x
          FROM (SELECT (e->>'invoice_id')::uuid AS invoice_id,
                       (e->>'amount')::numeric AS amount
                  FROM jsonb_array_elements(COALESCE(p_allocations,'[]'::jsonb)) e) s
         GROUP BY invoice_id ORDER BY invoice_id
    LOOP
        it := r.x;
        IF (it->>'amount') IS NULL OR (it->>'amount')::numeric <= 0 THEN
            RAISE EXCEPTION 'GM_ALLOCATION_AMOUNT: allocation amount must be > 0';
        END IF;
        SELECT * INTO inv FROM app.invoices
         WHERE id = (it->>'invoice_id')::uuid FOR UPDATE;
        IF inv IS NULL THEN
            RAISE EXCEPTION 'GM_ALLOCATION_INVOICE: invoice % not found', it->>'invoice_id';
        END IF;
        IF inv.status <> 'approved' OR inv.corrects_invoice_id IS NOT NULL THEN
            RAISE EXCEPTION 'GM_ALLOCATION_STATUS: invoice is %, not an approved invoice',
                inv.status;
        END IF;
        IF inv.customer_id <> p_customer THEN
            RAISE EXCEPTION 'GM_ALLOCATION_CUSTOMER: invoice belongs to another customer';
        END IF;
        v_remaining := inv.total_ttc - COALESCE(
            (SELECT sum(amount) FROM app.customer_payment_allocations
              WHERE invoice_id = inv.id), 0);
        IF (it->>'amount')::numeric > v_remaining THEN
            RAISE EXCEPTION 'GM_ALLOCATION_EXCEEDS: allocated % > remaining %',
                (it->>'amount')::numeric, v_remaining;
        END IF;
        v_allocated := v_allocated + (it->>'amount')::numeric;
    END LOOP;
    IF v_allocated > p_amount THEN
        RAISE EXCEPTION 'GM_ALLOCATION_EXCEEDS: allocated % > payment %', v_allocated, p_amount;
    END IF;
    INSERT INTO app.customer_payments(customer_id, amount, method, paid_on, notes)
    VALUES (p_customer, p_amount, p_method, p_paid_on, p_notes) RETURNING id INTO v_id;
    FOR r IN
        SELECT jsonb_build_object('invoice_id', invoice_id, 'amount', sum(amount)) AS x
          FROM (SELECT (e->>'invoice_id')::uuid AS invoice_id,
                       (e->>'amount')::numeric AS amount
                  FROM jsonb_array_elements(COALESCE(p_allocations,'[]'::jsonb)) e) s
         GROUP BY invoice_id ORDER BY invoice_id
    LOOP
        it := r.x;
        INSERT INTO app.customer_payment_allocations(payment_id, invoice_id, amount)
        VALUES (v_id, (it->>'invoice_id')::uuid, (it->>'amount')::numeric);
    END LOOP;
    PERFORM api.log_event('customer.payment_recorded','customer',p_customer,
        jsonb_build_object('amount',p_amount,'method',p_method,'allocations',p_allocations));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.record_supplier_payment(p_supplier uuid, p_amount numeric,
    p_purchase uuid DEFAULT NULL, p_method text DEFAULT 'cash',
    p_paid_on date DEFAULT CURRENT_DATE)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    INSERT INTO app.supplier_payments(supplier_id, purchase_id, amount, method, paid_on)
    VALUES (p_supplier, p_purchase, p_amount, p_method, p_paid_on) RETURNING id INTO v_id;
    PERFORM api.log_event('supplier.payment_recorded','supplier',p_supplier,
        jsonb_build_object('amount',p_amount,'purchase_id',p_purchase));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.record_expense(p_category text, p_amount numeric,
    p_spent_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_category IS NULL OR btrim(p_category) = '' THEN
        RAISE EXCEPTION 'GM_EXPENSE_CATEGORY: category is required';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'GM_EXPENSE_AMOUNT: amount must be > 0';
    END IF;
    INSERT INTO app.expenses(category, amount, spent_on, notes)
    VALUES (btrim(p_category), p_amount, COALESCE(p_spent_on, CURRENT_DATE), p_notes)
    RETURNING id INTO v_id;
    PERFORM api.log_event('expense.recorded','expense',v_id,
        jsonb_build_object('category',p_category,'amount',p_amount));
    RETURN v_id;
END $$;

-- ---------- invoices: entered prices are HT; TVA per invoice, default without ----------
CREATE OR REPLACE FUNCTION api.create_invoice_draft(p_customer uuid,
    p_work_order uuid DEFAULT NULL, p_sale uuid DEFAULT NULL, p_with_tva boolean DEFAULT false)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    -- One live invoice per repair/sale: a second draft (or a draft beside
    -- an approved invoice) is a stale duplicate. A credited original and
    -- its credit note do not block a fresh draft.
    IF p_work_order IS NOT NULL AND EXISTS (
        SELECT 1 FROM app.invoices WHERE work_order_id = p_work_order
          AND status <> 'credited' AND corrects_invoice_id IS NULL) THEN
        RAISE EXCEPTION 'GM_INVOICE_EXISTS: this repair already has an invoice';
    END IF;
    IF p_sale IS NOT NULL AND EXISTS (
        SELECT 1 FROM app.invoices WHERE sale_id = p_sale
          AND status <> 'credited' AND corrects_invoice_id IS NULL) THEN
        RAISE EXCEPTION 'GM_INVOICE_EXISTS: this sale already has an invoice';
    END IF;
    INSERT INTO app.invoices(customer_id, work_order_id, sale_id, with_tva)
    VALUES (p_customer, p_work_order, p_sale, p_with_tva) RETURNING id INTO v_id;
    IF p_work_order IS NOT NULL THEN
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT v_id, 'service', description, quantity, customer_price,
               round(quantity * customer_price, 2)
          FROM app.work_order_services WHERE work_order_id = p_work_order;
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT v_id, 'goods', p.name, w.quantity, w.unit_price, round(w.quantity * w.unit_price, 2)
          FROM app.work_order_products w JOIN app.products p ON p.id = w.product_id
         WHERE w.work_order_id = p_work_order;
    ELSIF p_sale IS NOT NULL THEN
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT v_id, 'goods', p.name, s.quantity, s.unit_price, round(s.quantity * s.unit_price, 2)
          FROM app.sale_items s JOIN app.products p ON p.id = s.product_id
         WHERE s.sale_id = p_sale;
    END IF;
    PERFORM api.log_event('invoice.draft_created','invoice',v_id,
        jsonb_build_object('with_tva',p_with_tva,'work_order_id',p_work_order,'sale_id',p_sale));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.approve_invoice(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE inv record; s record; v_number bigint; v_year int := extract(year FROM now())::int;
        v_ht_s numeric; v_ht_g numeric; v_tva_s numeric := 0; v_tva_g numeric := 0;
        v_items int;
BEGIN
    SELECT * INTO inv FROM app.invoices WHERE id=p_id FOR UPDATE;
    IF inv IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: invoice'; END IF;
    IF inv.status <> 'draft' THEN RAISE EXCEPTION 'GM_INVOICE_LOCKED: already %', inv.status; END IF;
    SELECT * INTO s FROM app.settings WHERE id=1;
    SELECT COALESCE(sum(line_ht) FILTER (WHERE kind='service'),0),
           COALESCE(sum(line_ht) FILTER (WHERE kind='goods'),0), count(*)
      INTO v_ht_s, v_ht_g, v_items FROM app.invoice_items WHERE invoice_id=p_id;
    IF v_items = 0 OR v_ht_s + v_ht_g = 0 THEN
        RAISE EXCEPTION 'GM_INVOICE_EMPTY: invoice has no items / zero total';
    END IF;
    IF inv.with_tva THEN
        v_tva_s := round(v_ht_s * s.tva_services / 100.0, 2);
        v_tva_g := round(v_ht_g * s.tva_goods / 100.0, 2);
        UPDATE app.invoice_items SET
            tva_rate = CASE kind WHEN 'service' THEN s.tva_services ELSE s.tva_goods END,
            line_tva = round(line_ht * (CASE kind WHEN 'service' THEN s.tva_services
                                                  ELSE s.tva_goods END) / 100.0, 2)
        WHERE invoice_id=p_id;
    END IF;
    v_number := api.next_number('invoice', v_year);
    UPDATE app.invoices SET status='approved', number=v_number, year=v_year, issued_at=now(),
        tva_services_rate = CASE WHEN inv.with_tva THEN s.tva_services END,
        tva_goods_rate    = CASE WHEN inv.with_tva THEN s.tva_goods END,
        total_ht = v_ht_s + v_ht_g,
        tva_services_amount = v_tva_s, tva_goods_amount = v_tva_g,
        total_ttc = v_ht_s + v_ht_g + v_tva_s + v_tva_g
    WHERE id=p_id;
    PERFORM api.log_event('invoice.approved','invoice',p_id,
        jsonb_build_object('number',v_number,'year',v_year,'with_tva',inv.with_tva,
                           'total_ht',v_ht_s+v_ht_g,'total_ttc',v_ht_s+v_ht_g+v_tva_s+v_tva_g));
    RETURN jsonb_build_object('id',p_id,'number',v_number,'year',v_year,
        'total_ht',v_ht_s+v_ht_g,'tva_services',v_tva_s,'tva_goods',v_tva_g,
        'total_ttc',v_ht_s+v_ht_g+v_tva_s+v_tva_g);
END $$;

CREATE OR REPLACE FUNCTION api.credit_note(p_invoice uuid, p_reason text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE inv record; v_id uuid; v_number bigint; v_year int := extract(year FROM now())::int;
BEGIN
    SELECT * INTO inv FROM app.invoices WHERE id=p_invoice FOR UPDATE;
    IF inv IS NULL OR inv.status <> 'approved' THEN
        RAISE EXCEPTION 'GM_INVOICE_STATE: only an approved invoice can be credited';
    END IF;
    v_number := api.next_number('invoice', v_year);
    INSERT INTO app.invoices(customer_id, work_order_id, sale_id, with_tva,
        tva_services_rate, tva_goods_rate, total_ht, tva_services_amount, tva_goods_amount,
        total_ttc, status, number, year, issued_at, corrects_invoice_id)
    VALUES (inv.customer_id, inv.work_order_id, inv.sale_id, inv.with_tva,
        inv.tva_services_rate, inv.tva_goods_rate, -inv.total_ht, -inv.tva_services_amount,
        -inv.tva_goods_amount, -inv.total_ttc, 'approved', v_number, v_year, now(), p_invoice)
    RETURNING id INTO v_id;
    INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht,
                                  tva_rate, line_ht, line_tva)
    SELECT v_id, kind, description, -quantity, unit_price_ht, tva_rate, -line_ht, -line_tva
      FROM app.invoice_items WHERE invoice_id=p_invoice;
    UPDATE app.invoices SET status='credited' WHERE id=p_invoice;
    PERFORM api.log_event('invoice.credited','invoice',p_invoice,
        jsonb_build_object('credit_note_id',v_id,'number',v_number,'reason',p_reason));
    RETURN jsonb_build_object('id',v_id,'number',v_number,'year',v_year,'total_ttc',-inv.total_ttc);
END $$;

CREATE OR REPLACE FUNCTION api.register_attachment(p_owner_type text, p_owner_id uuid,
    p_file_path text, p_sha256 text, p_mime_type text DEFAULT NULL,
    p_size_bytes bigint DEFAULT NULL, p_description text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    INSERT INTO app.attachments(owner_type, owner_id, file_path, sha256, mime_type, size_bytes, description)
    VALUES (p_owner_type, p_owner_id, p_file_path, lower(p_sha256), p_mime_type, p_size_bytes, p_description)
    RETURNING id INTO v_id;
    PERFORM api.log_event('attachment.registered',p_owner_type,p_owner_id,
        jsonb_build_object('attachment_id',v_id,'sha256',lower(p_sha256)));
    RETURN v_id;
END $$;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 4) WHERE id = 1;

COMMIT;
