-- Garage Manager — audit fixes (migration 009)
-- Existing installs apply only new files, so every fix below also lives in
-- the original migration that defines the object (fresh installs get the
-- same final definitions). Contents:
--  * ui views: customer_id/vehicle_id on current/scheduled/delivered
--    repairs, photos_count (+ waiting_parts / latest appointment, work
--    order, invoice ids the UI reads) on jobs, customer_name on
--    invoice_balances, repairs_ongoing excludes 'ready', credit notes
--    excluded from customer/job debt, stock/worker_today helper logic
--    inlined so helper EXECUTE can be revoked from garage_ui.
--  * record_expense NULL date + validation; update_settings can clear
--    rc/nif/nis/backup_destination with JSON null.
--  * Invoice integrity: no duplicate draft per repair/sale, no approving
--    an empty invoice, guard trigger (no items into approved invoices,
--    approved->credited changes status only, draft delete works),
--    payment allocation validation, verify_all ignores credit notes.
--  * Workers: no closing a future month, service earnings paid on top of
--    monthly/daily pay, closed months frozen for attendance/bonus/payment.
--  * Exact provisional-cost repricing across partial coverages
--    (cost_base / cost_covered_qty / cost_covered_value).
--  * Empty/zero-quantity purchase/sale/return rejected; converted
--    appointment cannot start a second repair; postpone checks overlap;
--    search escapes LIKE wildcards with deterministic ordering.
BEGIN;

-- ---------- exact provisional repricing columns (backfill base cost) ----------
ALTER TABLE app.sale_items
    ADD COLUMN IF NOT EXISTS cost_base numeric(14,2),
    ADD COLUMN IF NOT EXISTS cost_covered_qty numeric(12,3) NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS cost_covered_value numeric(18,4) NOT NULL DEFAULT 0;
ALTER TABLE app.work_order_products
    ADD COLUMN IF NOT EXISTS cost_base numeric(14,2),
    ADD COLUMN IF NOT EXISTS cost_covered_qty numeric(12,3) NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS cost_covered_value numeric(18,4) NOT NULL DEFAULT 0;
-- Lines not yet covered: current unit_cost IS the base snapshot. Lines
-- already partially covered before 009 keep their blended cost as base
-- (exact from the next coverage onward only for uncovered lines).
UPDATE app.sale_items SET cost_base = unit_cost
 WHERE cost_base IS NULL AND provisional_qty > 0;
UPDATE app.work_order_products SET cost_base = unit_cost
 WHERE cost_base IS NULL AND provisional_qty > 0;

-- ---------- invoice guard trigger ----------
CREATE OR REPLACE FUNCTION app.guard_approved_invoice() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE v_status text; v_corrects uuid;
BEGIN
    IF TG_TABLE_NAME = 'invoices' THEN
        IF TG_OP = 'INSERT' THEN
            RETURN NEW;
        ELSIF TG_OP = 'DELETE' THEN
            IF OLD.status <> 'draft' THEN
                RAISE EXCEPTION 'GM_INVOICE_LOCKED: only a draft invoice can be deleted';
            END IF;
            -- Draft delete actually deletes (items first, FK has no cascade).
            DELETE FROM app.invoice_items WHERE invoice_id = OLD.id;
            RETURN OLD;
        END IF;
        -- UPDATE
        IF OLD.status = 'draft' THEN
            RETURN NEW;
        END IF;
        IF OLD.status = 'approved' AND NEW.status = 'credited'
           AND (to_jsonb(NEW) - 'status') = (to_jsonb(OLD) - 'status') THEN
            RETURN NEW;  -- the one allowed change: status only
        END IF;
        RAISE EXCEPTION 'GM_INVOICE_LOCKED: approved invoice cannot be modified';
    ELSE
        -- invoice_items: frozen once the invoice leaves draft. A credit
        -- note is inserted already approved, so its own items may be
        -- inserted (corrects_invoice_id IS NOT NULL) but never changed.
        SELECT status, corrects_invoice_id INTO v_status, v_corrects
          FROM app.invoices WHERE id = COALESCE(NEW.invoice_id, OLD.invoice_id);
        IF TG_OP = 'INSERT' THEN
            IF v_status = 'draft' OR v_corrects IS NOT NULL THEN
                RETURN NEW;
            END IF;
            RAISE EXCEPTION 'GM_INVOICE_LOCKED: cannot add items to an approved invoice';
        END IF;
        IF v_status <> 'draft' THEN
            RAISE EXCEPTION 'GM_INVOICE_LOCKED: items of an approved invoice are frozen';
        END IF;
        RETURN COALESCE(NEW, OLD);
    END IF;
END $$;
DROP TRIGGER IF EXISTS invoices_guard ON app.invoices;
DROP TRIGGER IF EXISTS invoice_items_guard ON app.invoice_items;
CREATE TRIGGER invoices_guard BEFORE INSERT OR UPDATE OR DELETE ON app.invoices
    FOR EACH ROW EXECUTE FUNCTION app.guard_approved_invoice();
CREATE TRIGGER invoice_items_guard BEFORE INSERT OR UPDATE OR DELETE ON app.invoice_items
    FOR EACH ROW EXECUTE FUNCTION app.guard_approved_invoice();

-- ---------- procedures (final definitions) ----------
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

CREATE OR REPLACE FUNCTION api.update_settings(p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old jsonb;
BEGIN
    SELECT to_jsonb(s) - 'owner_password_hash' INTO v_old FROM app.settings s WHERE id=1;
    -- Clearable text fields: key present with JSON null clears the value,
    -- key absent keeps it. NOT NULL / numeric fields ignore a JSON null.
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
        updated_at = now()
    WHERE id=1;
    PERFORM api.log_event('settings.updated','settings',NULL,
        jsonb_build_object('old',v_old,'patch',p_patch));
END $$;

CREATE OR REPLACE FUNCTION api.postpone_appointment(p_id uuid, p_new_starts_at timestamptz,
    p_reason text DEFAULT NULL, p_requested_by text DEFAULT 'customer')
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old timestamptz; v_status text; v_duration int; v_overlap int := 0;
BEGIN
    SELECT starts_at, status, duration_minutes INTO v_old, v_status, v_duration
      FROM app.appointments WHERE id=p_id FOR UPDATE;
    IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: appointment'; END IF;
    IF v_status NOT IN ('booked','arrived') THEN
        RAISE EXCEPTION 'GM_APPOINTMENT_STATE: only booked/arrived can be postponed (now %)', v_status;
    END IF;
    IF v_duration IS NOT NULL THEN
        SELECT count(*) INTO v_overlap FROM app.appointments a
        WHERE a.id <> p_id AND a.status IN ('booked','arrived')
          AND a.duration_minutes IS NOT NULL
          AND tstzrange(a.starts_at, a.starts_at + make_interval(mins => a.duration_minutes))
              && tstzrange(p_new_starts_at,
                           p_new_starts_at + make_interval(mins => v_duration));
        IF v_overlap > 0 THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_OVERLAP: % overlapping appointment(s) at the new time',
                v_overlap;
        END IF;
    END IF;
    UPDATE app.appointments SET starts_at=p_new_starts_at, status='booked', updated_at=now()
    WHERE id=p_id;
    INSERT INTO app.appointment_history(appointment_id, action, old_starts_at, new_starts_at, reason, requested_by)
    VALUES (p_id, 'postponed', v_old, p_new_starts_at, p_reason, p_requested_by);
    PERFORM api.log_event('appointment.postponed','appointment',p_id,
        jsonb_build_object('old',v_old,'new',p_new_starts_at,'reason',p_reason,'by',p_requested_by));
END $$;

CREATE OR REPLACE FUNCTION api.start_repair(p_customer uuid, p_vehicle uuid,
    p_worker_ids uuid[] DEFAULT '{}', p_appointment uuid DEFAULT NULL,
    p_priority text DEFAULT 'normal', p_odometer_in int DEFAULT NULL,
    p_notes text DEFAULT NULL, p_job uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_number bigint; v_year int := extract(year FROM now())::int; w uuid;
        v_job uuid; v_appt_job uuid; v_job_number bigint; v_job_year int;
        v_appt_status text; v_appt_wo uuid;
BEGIN
    -- Reuse the appointment's card; explicit p_job must agree with it.
    IF p_appointment IS NOT NULL THEN
        SELECT job_id, status, work_order_id
          INTO v_appt_job, v_appt_status, v_appt_wo
          FROM app.appointments WHERE id = p_appointment FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'GM_NOT_FOUND: appointment'; END IF;
        IF v_appt_wo IS NOT NULL OR v_appt_status IN ('in_repair','completed') THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_CONVERTED: appointment already became a repair';
        END IF;
        IF v_appt_status IN ('cancelled','no_show') THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_STATE: appointment is %', v_appt_status;
        END IF;
        IF p_job IS NOT NULL AND v_appt_job IS NOT NULL AND p_job <> v_appt_job THEN
            RAISE EXCEPTION 'GM_JOB_MISMATCH: appointment already belongs to another job';
        END IF;
        v_job := api.ensure_job(p_customer, p_vehicle, p_notes,
                                COALESCE(p_job, v_appt_job));
        UPDATE app.appointments SET job_id = v_job WHERE id = p_appointment;
    ELSE
        v_job := api.ensure_job(p_customer, p_vehicle, p_notes, p_job);
    END IF;
    v_number := api.next_number('work_order', v_year);
    INSERT INTO app.work_orders(number, year, customer_id, vehicle_id, appointment_id,
                                priority, odometer_in, notes, status, job_id)
    VALUES (v_number, v_year, p_customer, p_vehicle, p_appointment,
            p_priority, p_odometer_in, p_notes, 'in_repair', v_job)
    RETURNING id INTO v_id;
    FOREACH w IN ARRAY COALESCE(p_worker_ids, '{}') LOOP
        INSERT INTO app.work_order_workers(work_order_id, worker_id) VALUES (v_id, w)
        ON CONFLICT DO NOTHING;
    END LOOP;
    IF p_appointment IS NOT NULL THEN
        UPDATE app.appointments SET status='in_repair', work_order_id=v_id, updated_at=now()
        WHERE id=p_appointment;
        INSERT INTO app.appointment_history(appointment_id, action)
        VALUES (p_appointment, 'converted_to_work_order');
    END IF;
    SELECT number, year INTO v_job_number, v_job_year FROM app.jobs WHERE id = v_job;
    PERFORM api.log_event('work_order.started','work_order',v_id,
        jsonb_build_object('number',v_number,'year',v_year,'workers',to_jsonb(p_worker_ids),
                           'appointment_id',p_appointment,'job_id',v_job));
    RETURN jsonb_build_object('id',v_id,'number',v_number,'year',v_year,
                              'job_id',v_job,'job_number',v_job_number,'job_year',v_job_year);
END $$;

CREATE OR REPLACE FUNCTION api.reprice_provisional(p_product uuid, p_cover_qty numeric, p_cover_cost numeric)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE r record; v_left numeric := p_cover_qty; v_take numeric; v_new_cost numeric;
        v_base numeric; v_covered_qty numeric; v_covered_value numeric;
BEGIN
    FOR r IN
        SELECT id, 'sale' AS src, quantity, unit_cost, provisional_qty, created_at,
               cost_base, cost_covered_qty, cost_covered_value
          FROM app.sale_items WHERE product_id=p_product AND provisional_qty > 0
        UNION ALL
        SELECT id, 'work_order', quantity, unit_cost, provisional_qty, NULL,
               cost_base, cost_covered_qty, cost_covered_value
          FROM app.work_order_products WHERE product_id=p_product AND provisional_qty > 0
        ORDER BY created_at NULLS LAST
    LOOP
        EXIT WHEN v_left <= 0;
        v_take := LEAST(v_left, r.provisional_qty);
        -- Exact across partial coverages: the uncovered remainder keeps the
        -- original base cost, covered parts keep their own purchase cost.
        -- (Blending from the already-blended unit_cost would drift, e.g.
        -- 625 instead of 650 after 5@600 then 5@700 on a 10@500 line.)
        v_base := COALESCE(r.cost_base, r.unit_cost);
        v_covered_qty := r.cost_covered_qty + v_take;
        v_covered_value := r.cost_covered_value + v_take * p_cover_cost;
        v_new_cost := (GREATEST(r.quantity - v_covered_qty, 0) * v_base
                       + v_covered_value) / r.quantity;
        IF r.src = 'sale' THEN
            UPDATE app.sale_items SET unit_cost=round(v_new_cost,2),
                   provisional_qty=provisional_qty - v_take,
                   cost_base=v_base, cost_covered_qty=v_covered_qty,
                   cost_covered_value=v_covered_value WHERE id=r.id;
        ELSE
            UPDATE app.work_order_products SET unit_cost=round(v_new_cost,2),
                   provisional_qty=provisional_qty - v_take,
                   cost_base=v_base, cost_covered_qty=v_covered_qty,
                   cost_covered_value=v_covered_value WHERE id=r.id;
        END IF;
        PERFORM api.log_event('stock.cost_repriced','product',p_product,
            jsonb_build_object('line_id',r.id,'source',r.src,'covered_qty',v_take,
                               'cover_cost',p_cover_cost,
                               'old_cost',r.unit_cost,'new_cost',round(v_new_cost,2)));
        v_left := v_left - v_take;
    END LOOP;
END $$;

CREATE OR REPLACE FUNCTION api.record_purchase(p_supplier uuid, p_items jsonb,
    p_purchased_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_number bigint; v_year int := extract(year FROM p_purchased_on)::int;
        it jsonb; v_total numeric := 0;
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'GM_ITEMS_EMPTY: purchase needs at least one item';
    END IF;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        IF (it->>'quantity') IS NULL OR (it->>'quantity')::numeric <= 0 THEN
            RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
        END IF;
    END LOOP;
    p_purchased_on := COALESCE(p_purchased_on, CURRENT_DATE);
    v_year := extract(year FROM p_purchased_on)::int;
    v_number := api.next_number('purchase', v_year);
    INSERT INTO app.purchases(number, year, supplier_id, purchased_on, notes)
    VALUES (v_number, v_year, p_supplier, p_purchased_on, p_notes) RETURNING id INTO v_id;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        INSERT INTO app.purchase_items(purchase_id, product_id, quantity, unit_cost)
        VALUES (v_id, (it->>'product_id')::uuid, (it->>'quantity')::numeric, (it->>'unit_cost')::numeric);
        INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta, unit_cost,
                                        reference_type, reference_id)
        VALUES ((it->>'product_id')::uuid, 'purchase', (it->>'quantity')::numeric,
                (it->>'unit_cost')::numeric, 'purchase', v_id);
        UPDATE app.products SET last_purchase_price=(it->>'unit_cost')::numeric,
            sale_price = CASE WHEN it ? 'sale_price' AND (it->>'sale_price') IS NOT NULL
                              THEN (it->>'sale_price')::numeric ELSE sale_price END,
            updated_at=now()
        WHERE id=(it->>'product_id')::uuid;
        PERFORM api.reprice_provisional((it->>'product_id')::uuid,
            (it->>'quantity')::numeric, (it->>'unit_cost')::numeric);
        v_total := v_total + (it->>'quantity')::numeric * (it->>'unit_cost')::numeric;
    END LOOP;
    UPDATE app.purchases SET total=v_total WHERE id=v_id;
    PERFORM api.log_event('purchase.recorded','purchase',v_id,
        jsonb_build_object('number',v_number,'total',v_total,'items',p_items));
    RETURN jsonb_build_object('id',v_id,'number',v_number,'total',v_total);
END $$;

CREATE OR REPLACE FUNCTION api.record_sale(p_customer uuid, p_items jsonb,
    p_confirm_negative boolean DEFAULT false, p_sold_on date DEFAULT CURRENT_DATE)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_number bigint; v_year int := extract(year FROM p_sold_on)::int;
        it jsonb; v_total numeric := 0; v_item uuid; v_out jsonb; v_price numeric;
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'GM_ITEMS_EMPTY: sale needs at least one item';
    END IF;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        IF (it->>'quantity') IS NULL OR (it->>'quantity')::numeric <= 0 THEN
            RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
        END IF;
    END LOOP;
    p_sold_on := COALESCE(p_sold_on, CURRENT_DATE);
    v_year := extract(year FROM p_sold_on)::int;
    v_number := api.next_number('sale', v_year);
    INSERT INTO app.sales(number, year, customer_id, sold_on)
    VALUES (v_number, v_year, p_customer, p_sold_on) RETURNING id INTO v_id;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        SELECT COALESCE((it->>'unit_price')::numeric, sale_price) INTO v_price
          FROM app.products WHERE id=(it->>'product_id')::uuid;
        IF v_price IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: product'; END IF;
        INSERT INTO app.sale_items(sale_id, product_id, quantity, unit_price, unit_cost)
        VALUES (v_id, (it->>'product_id')::uuid, (it->>'quantity')::numeric, v_price, 0)
        RETURNING id INTO v_item;
        v_out := api.stock_out((it->>'product_id')::uuid, (it->>'quantity')::numeric,
                     'sale', 'sale_item', v_item, p_confirm_negative);
        UPDATE app.sale_items SET unit_cost=(v_out->>'unit_cost')::numeric,
               provisional_qty=(v_out->>'provisional_qty')::numeric WHERE id=v_item;
        v_total := v_total + (it->>'quantity')::numeric * v_price;
    END LOOP;
    UPDATE app.sales SET total=v_total WHERE id=v_id;
    PERFORM api.log_event('sale.recorded','sale',v_id,
        jsonb_build_object('number',v_number,'total',v_total,'items',p_items));
    RETURN jsonb_build_object('id',v_id,'number',v_number,'total',v_total);
END $$;

CREATE OR REPLACE FUNCTION api.record_return(p_product uuid, p_quantity numeric, p_reason text)
RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
BEGIN
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
    END IF;
    INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta, unit_cost,
                                    reference_type, reason)
    VALUES (p_product, 'return', p_quantity, api.product_cost(p_product), 'return', p_reason);
    PERFORM api.log_event('stock.returned','product',p_product,
        jsonb_build_object('qty',p_quantity,'reason',p_reason));
    RETURN api.stock_balance(p_product);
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
        SELECT v_id, 'goods', COALESCE(w.description, p.name), w.quantity, w.unit_price,
               round(w.quantity * w.unit_price, 2)
          FROM app.work_order_products w
          LEFT JOIN app.products p ON p.id = w.product_id
         WHERE w.work_order_id = p_work_order AND w.install_status = 'installed';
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

CREATE OR REPLACE FUNCTION api.search(p_query text)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
  -- Escape LIKE wildcards in the user query; deterministic order before LIMIT.
  WITH q AS (
    SELECT '%' || replace(replace(replace(btrim(COALESCE(p_query,'')),
               '\', '\'), '%', '\%'), '_', '\_') || '%' AS pat,
           btrim(COALESCE(p_query,'')) AS raw
  )
  SELECT CASE WHEN (SELECT raw FROM q) = '' THEN '[]'::jsonb
  ELSE COALESCE((SELECT jsonb_agg(x ORDER BY kind, title, id) FROM (
    SELECT 'customer' AS kind, name AS title, id,
           jsonb_build_object('kind','customer','id',id,'title',name,
             'detail',COALESCE(phone,''),'screen','customers') AS x
      FROM app.customers, q
     WHERE deleted_at IS NULL
       AND (name ILIKE q.pat ESCAPE '\' OR phone ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'vehicle', v.make || ' ' || v.model || ' — ' || v.plate, v.id,
           jsonb_build_object('kind','vehicle','id',v.id,
             'title',v.make || ' ' || v.model || ' — ' || v.plate,
             'detail',c.name || COALESCE(' · ' || c.phone,''),'screen','customers')
      FROM app.vehicles v JOIN app.customers c ON c.id = v.customer_id, q
     WHERE v.deleted_at IS NULL
       AND (v.plate ILIKE q.pat ESCAPE '\'
            OR (v.make || ' ' || v.model) ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'product', name, id,
           jsonb_build_object('kind','product','id',id,'title',name,
             'detail',COALESCE(sku,''),'screen','stock')
      FROM app.products, q
     WHERE deleted_at IS NULL
       AND (name ILIKE q.pat ESCAPE '\' OR sku ILIKE q.pat ESCAPE '\')
    UNION ALL
    SELECT 'worker', name, id,
           jsonb_build_object('kind','worker','id',id,'title',name,
             'detail',COALESCE(phone,''),'screen','workers')
      FROM app.workers, q
     WHERE deleted_at IS NULL AND name ILIKE q.pat ESCAPE '\'
    ORDER BY kind, title, id
    LIMIT 20) s), '[]'::jsonb) END;
$$;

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

    -- missing check-outs block month closing
    RETURN QUERY
    SELECT 'missing_checkout', worker_id, count(*)::text || ' day(s)'
      FROM app.worker_attendance
     WHERE status IN ('present','half_day') AND check_out IS NULL AND work_date < CURRENT_DATE
     GROUP BY worker_id;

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

-- ---------- views (new columns appended at the end) ----------
CREATE OR REPLACE VIEW ui.stock AS
SELECT p.id, p.name, p.sku, p.sale_price,
       COALESCE(p.last_purchase_price, p.default_purchase_price) AS unit_cost,
       bal.balance, p.min_stock,
       round(bal.balance
             * COALESCE(p.last_purchase_price, p.default_purchase_price), 2) AS stock_value,
       (bal.balance < 0) AS is_negative,
       (bal.balance <= p.min_stock) AS is_low
FROM app.products p
CROSS JOIN LATERAL (SELECT COALESCE(sum(quantity_delta), 0) AS balance
                      FROM app.stock_movements WHERE product_id = p.id) bal
WHERE p.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.invoice_balances AS
SELECT i.id, i.number, i.year, i.customer_id, i.status, i.with_tva,
       i.total_ht, i.tva_services_amount, i.tva_goods_amount, i.total_ttc, i.issued_at,
       COALESCE((SELECT sum(amount) FROM app.customer_payment_allocations al
                  WHERE al.invoice_id = i.id), 0) AS paid,
       i.total_ttc - COALESCE((SELECT sum(amount) FROM app.customer_payment_allocations al
                                WHERE al.invoice_id = i.id), 0) AS remaining,
       c.name AS customer_name
FROM app.invoices i
JOIN app.customers c ON c.id = i.customer_id;

CREATE OR REPLACE VIEW ui.customer_balances AS
SELECT c.id, c.name, c.phone,
       COALESCE((SELECT sum(b.remaining) FROM ui.invoice_balances b
                  JOIN app.invoices i ON i.id = b.id
                  WHERE b.customer_id = c.id AND b.status = 'approved'
                    AND i.corrects_invoice_id IS NULL), 0) AS debt,
       c.customer_type, c.email, c.photo_path
FROM app.customers c WHERE c.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.worker_today AS
SELECT wk.id, wk.name,
       a.status, a.check_in, a.check_out,
       CASE WHEN a.id IS NULL THEN NULL
            WHEN a.status NOT IN ('present','half_day') THEN 0
            WHEN a.overtime_hours_override IS NOT NULL THEN a.overtime_hours_override
            WHEN a.check_in IS NULL OR a.check_out IS NULL THEN 0
            ELSE GREATEST(round((extract(epoch FROM (a.check_out - a.check_in)) / 3600.0
                - (SELECT COALESCE((standard_hours
                        ->> extract(dow FROM a.work_date)::int::text)::numeric, 8)
                     FROM app.settings WHERE id = 1)
                  / CASE WHEN a.status = 'half_day' THEN 2 ELSE 1 END)::numeric, 2), 0)
       END AS overtime_hours
FROM app.workers wk
LEFT JOIN app.worker_attendance a ON a.worker_id = wk.id AND a.work_date = CURRENT_DATE
WHERE wk.deleted_at IS NULL AND wk.active;

CREATE OR REPLACE VIEW ui.jobs AS
SELECT j.id, j.number, j.year, j.status, j.title, j.created_at, j.closed_at,
       j.customer_id, c.name AS customer_name, c.customer_type, c.phone AS customer_phone,
       c.email AS customer_email, c.photo_path AS customer_photo,
       j.vehicle_id, v.make, v.model, v.plate, v.color, v.vin, v.year AS vehicle_year,
       (SELECT count(*) FROM app.appointments a WHERE a.job_id = j.id) AS appointments_count,
       (SELECT count(*) FROM app.work_orders w WHERE w.job_id = j.id) AS work_orders_count,
       (SELECT min(a.starts_at) FROM app.appointments a
         WHERE a.job_id = j.id AND a.status IN ('booked','arrived')
           AND a.starts_at >= now()) AS next_appointment_at,
       (SELECT count(*) FROM app.work_order_products p
          JOIN app.work_orders w ON w.id = p.work_order_id
         WHERE w.job_id = j.id
           AND p.install_status IN ('to_order','waiting_install')) AS parts_waiting_count,
       COALESCE((SELECT sum(b.remaining) FROM ui.invoice_balances b
          JOIN app.invoices i ON i.id = b.id
          JOIN app.work_orders w ON w.id = i.work_order_id
         WHERE w.job_id = j.id AND b.status = 'approved'
           AND i.corrects_invoice_id IS NULL), 0) AS invoice_remaining,
       (SELECT count(*) FROM app.attachments at
         WHERE at.deleted_at IS NULL AND (
               (at.owner_type = 'job' AND at.owner_id = j.id)
            OR (at.owner_type = 'appointment' AND at.owner_id IN
                  (SELECT id FROM app.appointments WHERE job_id = j.id))
            OR (at.owner_type = 'work_order' AND at.owner_id IN
                  (SELECT id FROM app.work_orders WHERE job_id = j.id))
         )) AS photos_count,
       -- Names the UI job list reads (waiting_parts, latest linked rows).
       (SELECT count(*) FROM app.work_order_products p
          JOIN app.work_orders w ON w.id = p.work_order_id
         WHERE w.job_id = j.id
           AND p.install_status IN ('to_order','waiting_install')) AS waiting_parts,
       (SELECT a.id FROM app.appointments a WHERE a.job_id = j.id
         ORDER BY a.starts_at DESC, a.created_at DESC LIMIT 1) AS appointment_id,
       (SELECT w.id FROM app.work_orders w WHERE w.job_id = j.id
         ORDER BY w.created_at DESC LIMIT 1) AS work_order_id,
       (SELECT i.id FROM app.invoices i
          JOIN app.work_orders w ON w.id = i.work_order_id
         WHERE w.job_id = j.id
         ORDER BY i.created_at DESC LIMIT 1) AS invoice_id
FROM app.jobs j
JOIN app.customers c ON c.id = j.customer_id
JOIN app.vehicles v ON v.id = j.vehicle_id
ORDER BY j.created_at DESC;

CREATE OR REPLACE VIEW ui.current_repairs AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at, w.ready_at, w.delivered_at,
       c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.plate,
       (SELECT string_agg(wk.name, ', ' ORDER BY wk.name)
          FROM app.work_order_workers ww JOIN app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT sum(quantity * customer_price) FROM app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT sum(quantity * unit_price) FROM app.work_order_products p
                  WHERE p.work_order_id = w.id AND p.install_status = 'installed'), 0) AS total_ht,
       (SELECT count(*) FROM app.work_order_products p
         WHERE p.work_order_id = w.id
           AND p.install_status IN ('to_order','waiting_install')) AS parts_waiting_count,
       w.job_id, c.customer_type, c.email AS customer_email,
       v.color, v.vin, v.year AS vehicle_year,
       w.customer_id, w.vehicle_id
FROM app.work_orders w
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
WHERE w.status IN ('open','in_repair','waiting_part','ready');

CREATE OR REPLACE VIEW ui.scheduled_repairs AS
SELECT a.id, a.starts_at, a.duration_minutes, a.reason, a.priority, a.status,
       a.queue_position,
       (SELECT count(*) FROM app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       c.name AS customer_name, c.phone AS customer_phone, v.make, v.model, v.plate,
       a.job_id, c.customer_type, v.color,
       a.customer_id, a.vehicle_id
FROM app.appointments a
JOIN app.customers c ON c.id = a.customer_id
JOIN app.vehicles v ON v.id = a.vehicle_id
WHERE a.status IN ('booked','arrived')
ORDER BY a.starts_at::date, a.queue_position NULLS LAST,
         CASE a.priority WHEN 'urgent' THEN 0 ELSE 1 END, a.starts_at;

CREATE OR REPLACE VIEW ui.repairs_delivered_today AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at, w.ready_at,
       w.delivered_at,
       c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.plate,
       (SELECT string_agg(wk.name, ', ' ORDER BY wk.name)
          FROM app.work_order_workers ww JOIN app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT sum(quantity * customer_price) FROM app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT sum(quantity * unit_price) FROM app.work_order_products p
                  WHERE p.work_order_id = w.id AND p.install_status = 'installed'), 0) AS total_ht,
       (SELECT count(*) FROM app.work_order_products p
         WHERE p.work_order_id = w.id
           AND p.install_status IN ('to_order','waiting_install')) AS parts_waiting_count,
       w.job_id, c.customer_type, c.email AS customer_email,
       v.color, v.vin, v.year AS vehicle_year,
       w.customer_id, w.vehicle_id
FROM app.work_orders w
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
WHERE w.status = 'delivered' AND w.delivered_at::date = CURRENT_DATE
ORDER BY w.delivered_at DESC;

CREATE OR REPLACE VIEW ui.repairs_today_scheduled AS
SELECT * FROM ui.scheduled_repairs WHERE starts_at::date = CURRENT_DATE;

CREATE OR REPLACE VIEW ui.repairs_done AS
SELECT * FROM ui.current_repairs WHERE status = 'ready';

CREATE OR REPLACE VIEW ui.repairs_ongoing AS
SELECT * FROM ui.current_repairs WHERE status <> 'ready';

CREATE OR REPLACE VIEW ui.repairs_scheduled_today AS SELECT * FROM ui.repairs_today_scheduled;

-- ---------- permissions ----------
GRANT SELECT ON ui.stock, ui.invoice_balances, ui.customer_balances,
  ui.worker_today, ui.jobs, ui.current_repairs, ui.scheduled_repairs,
  ui.repairs_delivered_today, ui.repairs_today_scheduled, ui.repairs_done,
  ui.repairs_ongoing, ui.repairs_scheduled_today TO garage_ui;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA api TO garage_ui;
-- Internal helpers are not UI-callable: SECURITY DEFINER procedures and
-- view-owner rights still reach them, direct garage_ui calls do not.
DO $$
DECLARE f record;
BEGIN
    FOR f IN SELECT p.oid::regprocedure AS sig
               FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'api'
                AND p.proname IN ('log_event','next_number','stock_out',
                    'reprice_provisional','ensure_job','assert_work_order_editable',
                    'assert_month_open','attendance_overtime','product_cost',
                    'stock_balance')
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, garage_ui', f.sig);
    END LOOP;
END $$;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 9) WHERE id = 1;

COMMIT;
