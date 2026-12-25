-- Garage Manager — customer types, job card (بطاقة المهمة), part install
-- states, purchase sale price, repair tabs (migration 007)
-- The job card is opened by the first appointment OR the first repair and
-- then gathers appointment + repair + invoice + waiting parts + photos.
BEGIN;

-- ---------- 1. customers: regular / walk-in, email, photo ----------
ALTER TABLE app.customers
    ADD COLUMN IF NOT EXISTS customer_type text NOT NULL DEFAULT 'regular',
    ADD COLUMN IF NOT EXISTS email text,
    ADD COLUMN IF NOT EXISTS photo_path text;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'customers_customer_type_check') THEN
        ALTER TABLE app.customers ADD CONSTRAINT customers_customer_type_check
            CHECK (customer_type IN ('regular','walk_in'));
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS customers_email_idx
    ON app.customers(lower(email)) WHERE deleted_at IS NULL AND email IS NOT NULL;
CREATE INDEX IF NOT EXISTS customers_type_idx
    ON app.customers(customer_type) WHERE deleted_at IS NULL;

-- ---------- 2. vehicles: color (vin/year/plate already exist) ----------
ALTER TABLE app.vehicles ADD COLUMN IF NOT EXISTS color text;

-- ---------- 3. job card ----------
CREATE TABLE IF NOT EXISTS app.jobs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    number bigint NOT NULL, year int NOT NULL,
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    vehicle_id  uuid NOT NULL REFERENCES app.vehicles(id),
    status text NOT NULL DEFAULT 'open'
        CHECK (status IN ('open','completed','cancelled')),
    title text,
    created_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    UNIQUE (year, number)
);
CREATE INDEX IF NOT EXISTS jobs_customer_idx ON app.jobs(customer_id, created_at DESC);
CREATE INDEX IF NOT EXISTS jobs_vehicle_idx  ON app.jobs(vehicle_id, created_at DESC);
CREATE INDEX IF NOT EXISTS jobs_status_idx   ON app.jobs(status, created_at DESC);

ALTER TABLE app.appointments
    ADD COLUMN IF NOT EXISTS job_id uuid REFERENCES app.jobs(id);
ALTER TABLE app.work_orders
    ADD COLUMN IF NOT EXISTS job_id uuid REFERENCES app.jobs(id);
CREATE INDEX IF NOT EXISTS appointments_job_idx ON app.appointments(job_id);
CREATE INDEX IF NOT EXISTS work_orders_job_idx  ON app.work_orders(job_id);

-- ---------- 4. part install states ----------
ALTER TABLE app.work_order_products
    ADD COLUMN IF NOT EXISTS install_status text NOT NULL DEFAULT 'installed',
    ADD COLUMN IF NOT EXISTS installed_at timestamptz;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'work_order_products_install_status_check') THEN
        ALTER TABLE app.work_order_products
            ADD CONSTRAINT work_order_products_install_status_check
            CHECK (install_status IN ('to_order','waiting_install','installed'));
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS work_order_products_waiting_idx
    ON app.work_order_products(install_status)
    WHERE install_status IN ('to_order','waiting_install');

-- Attachments: photo gallery on job / appointment / customer too.
-- ('customer' was already allowed; add 'job' and 'appointment'.)
DO $$
DECLARE c record;
BEGIN
    FOR c IN SELECT conname FROM pg_constraint
              WHERE conrelid = 'app.attachments'::regclass AND contype = 'c'
                AND pg_get_constraintdef(oid) LIKE '%owner_type%'
    LOOP
        EXECUTE format('ALTER TABLE app.attachments DROP CONSTRAINT %I', c.conname);
    END LOOP;
    ALTER TABLE app.attachments ADD CONSTRAINT attachments_owner_type_check
        CHECK (owner_type IN ('customer','vehicle','work_order','product',
                              'purchase','job','appointment'));
END $$;

-- ---------- job helpers ----------
-- Internal: resolve or open the job card. Explicit job wins; otherwise a
-- new card is created (first appointment or first repair opens it).
CREATE OR REPLACE FUNCTION api.ensure_job(p_customer uuid, p_vehicle uuid,
    p_title text DEFAULT NULL, p_job uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_number bigint; v_year int := extract(year FROM now())::int;
        v_cust uuid; v_veh uuid;
BEGIN
    IF p_job IS NOT NULL THEN
        SELECT customer_id, vehicle_id INTO v_cust, v_veh FROM app.jobs WHERE id = p_job;
        IF v_cust IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: job'; END IF;
        IF v_cust <> p_customer OR v_veh <> p_vehicle THEN
            RAISE EXCEPTION 'GM_JOB_MISMATCH: job belongs to another customer/vehicle';
        END IF;
        RETURN p_job;
    END IF;
    v_number := api.next_number('job', v_year);
    INSERT INTO app.jobs(number, year, customer_id, vehicle_id, title)
    VALUES (v_number, v_year, p_customer, p_vehicle, p_title)
    RETURNING id INTO v_id;
    PERFORM api.log_event('job.created','job',v_id,
        jsonb_build_object('number',v_number,'year',v_year,
                           'customer_id',p_customer,'vehicle_id',p_vehicle,'title',p_title));
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.create_job(p_customer uuid, p_vehicle uuid,
    p_title text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    v_id := api.ensure_job(p_customer, p_vehicle, p_title, NULL);
    RETURN (SELECT jsonb_build_object('id',id,'number',number,'year',year,'status',status)
              FROM app.jobs WHERE id = v_id);
END $$;

CREATE OR REPLACE FUNCTION api.set_job_status(p_job uuid, p_status text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old text;
BEGIN
    SELECT status INTO v_old FROM app.jobs WHERE id = p_job FOR UPDATE;
    IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: job'; END IF;
    UPDATE app.jobs SET status = p_status,
        closed_at = CASE WHEN p_status IN ('completed','cancelled')
                         THEN now() ELSE NULL END
     WHERE id = p_job;
    PERFORM api.log_event('job.status','job',p_job,
        jsonb_build_object('old',v_old,'new',p_status));
END $$;

-- Backfill: existing appointments / work orders get a card so nothing is
-- orphaned. Appointment first, then its work order reuses the same card.
DO $$
DECLARE r record; v_job uuid;
BEGIN
    FOR r IN SELECT * FROM app.appointments WHERE job_id IS NULL ORDER BY created_at LOOP
        v_job := api.ensure_job(r.customer_id, r.vehicle_id, r.reason, NULL);
        UPDATE app.appointments SET job_id = v_job WHERE id = r.id;
        UPDATE app.work_orders SET job_id = v_job
         WHERE appointment_id = r.id AND job_id IS NULL;
    END LOOP;
    FOR r IN SELECT * FROM app.work_orders WHERE job_id IS NULL ORDER BY created_at LOOP
        v_job := api.ensure_job(r.customer_id, r.vehicle_id, r.notes, NULL);
        UPDATE app.work_orders SET job_id = v_job WHERE id = r.id;
    END LOOP;
END $$;

-- ---------- 1b. upsert_customer / upsert_vehicle: new fields ----------
-- Old signatures are dropped so the new defaulted parameters do not create
-- ambiguous overloads. NULL type/email/photo/color on update = keep current
-- (so old callers keep working); on insert type defaults to 'regular'.
DROP FUNCTION IF EXISTS api.upsert_customer(uuid, text, text, text, text);
CREATE OR REPLACE FUNCTION api.upsert_customer(p_id uuid, p_name text, p_phone text,
    p_address text DEFAULT NULL, p_notes text DEFAULT NULL,
    p_customer_type text DEFAULT NULL, p_email text DEFAULT NULL,
    p_photo_path text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_old jsonb;
BEGIN
    IF p_customer_type IS NOT NULL
       AND p_customer_type NOT IN ('regular','walk_in') THEN
        RAISE EXCEPTION 'GM_CUSTOMER_TYPE: % (regular|walk_in)', p_customer_type;
    END IF;
    IF p_id IS NULL THEN
        INSERT INTO app.customers(name, phone, address, notes,
                                  customer_type, email, photo_path)
        VALUES (p_name, p_phone, p_address, p_notes,
                COALESCE(p_customer_type,'regular'), p_email, p_photo_path)
        RETURNING id INTO v_id;
        PERFORM api.log_event('customer.created','customer',v_id,
            jsonb_build_object('name',p_name,'phone',p_phone,
                'customer_type',COALESCE(p_customer_type,'regular'),'email',p_email));
    ELSE
        SELECT to_jsonb(c) INTO v_old FROM app.customers c
         WHERE c.id = p_id AND deleted_at IS NULL;
        IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: customer'; END IF;
        UPDATE app.customers SET name=p_name, phone=p_phone, address=p_address,
            notes=p_notes,
            customer_type=COALESCE(p_customer_type, customer_type),
            email=COALESCE(p_email, email),
            photo_path=COALESCE(p_photo_path, photo_path),
            updated_at=now() WHERE id=p_id RETURNING id INTO v_id;
        PERFORM api.log_event('customer.updated','customer',v_id,
            jsonb_build_object('old',v_old,'new',jsonb_build_object(
                'name',p_name,'phone',p_phone,'customer_type',p_customer_type,
                'email',p_email)));
    END IF;
    RETURN v_id;
END $$;

DROP FUNCTION IF EXISTS api.upsert_vehicle(uuid, uuid, text, text, text, int, text, text);
CREATE OR REPLACE FUNCTION api.upsert_vehicle(p_id uuid, p_customer uuid, p_make text,
    p_model text, p_plate text, p_year int DEFAULT NULL, p_vin text DEFAULT NULL,
    p_engine text DEFAULT NULL, p_color text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.vehicles(customer_id, make, model, plate, year, vin, engine, color)
        VALUES (p_customer, p_make, p_model, p_plate, p_year, p_vin, p_engine, p_color)
        RETURNING id INTO v_id;
        PERFORM api.log_event('vehicle.created','vehicle',v_id,
            jsonb_build_object('plate',p_plate,'customer_id',p_customer,'color',p_color));
    ELSE
        UPDATE app.vehicles SET customer_id=p_customer, make=p_make, model=p_model,
            plate=p_plate, year=p_year, vin=p_vin, engine=p_engine,
            color=COALESCE(p_color, color), updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: vehicle'; END IF;
        PERFORM api.log_event('vehicle.updated','vehicle',v_id,
            jsonb_build_object('plate',p_plate,'color',p_color));
    END IF;
    RETURN v_id;
END $$;

-- ---------- 3b. appointment / repair open or reuse the job card ----------
DROP FUNCTION IF EXISTS api.create_appointment(uuid, uuid, timestamptz, int, text, text, boolean);
CREATE OR REPLACE FUNCTION api.create_appointment(p_customer uuid, p_vehicle uuid,
    p_starts_at timestamptz, p_duration_minutes int DEFAULT NULL, p_reason text DEFAULT NULL,
    p_priority text DEFAULT 'normal', p_confirm_overlap boolean DEFAULT false,
    p_job uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_overlap int := 0; v_job uuid; v_job_number bigint; v_job_year int;
BEGIN
    IF p_duration_minutes IS NOT NULL THEN
        SELECT count(*) INTO v_overlap FROM app.appointments a
        WHERE a.status IN ('booked','arrived') AND a.duration_minutes IS NOT NULL
          AND tstzrange(a.starts_at, a.starts_at + make_interval(mins => a.duration_minutes))
              && tstzrange(p_starts_at, p_starts_at + make_interval(mins => p_duration_minutes));
        IF v_overlap > 0 AND NOT p_confirm_overlap THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_OVERLAP: % overlapping appointment(s); confirm to proceed', v_overlap;
        END IF;
    END IF;
    v_job := api.ensure_job(p_customer, p_vehicle, p_reason, p_job);
    INSERT INTO app.appointments(customer_id, vehicle_id, starts_at, duration_minutes,
                                 reason, priority, job_id)
    VALUES (p_customer, p_vehicle, p_starts_at, p_duration_minutes, p_reason, p_priority, v_job)
    RETURNING id INTO v_id;
    INSERT INTO app.appointment_history(appointment_id, action, new_starts_at)
    VALUES (v_id, 'created', p_starts_at);
    SELECT number, year INTO v_job_number, v_job_year FROM app.jobs WHERE id = v_job;
    PERFORM api.log_event('appointment.created','appointment',v_id,
        jsonb_build_object('starts_at',p_starts_at,'priority',p_priority,
                           'overlap',v_overlap,'job_id',v_job));
    RETURN jsonb_build_object('id',v_id,'overlap',v_overlap,'job_id',v_job,
                              'job_number',v_job_number,'job_year',v_job_year);
END $$;

DROP FUNCTION IF EXISTS api.start_repair(uuid, uuid, uuid[], uuid, text, int, text);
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

-- ---------- 4b. parts: to order / waiting install / installed ----------
DROP FUNCTION IF EXISTS api.add_work_order_product(uuid, uuid, numeric, numeric, boolean);
CREATE OR REPLACE FUNCTION api.add_work_order_product(p_work_order uuid, p_product uuid,
    p_quantity numeric, p_unit_price numeric DEFAULT NULL,
    p_confirm_negative boolean DEFAULT false,
    p_install_status text DEFAULT 'installed')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_price numeric; v_out jsonb; v_status text;
BEGIN
    v_status := COALESCE(p_install_status, 'installed');
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        RAISE EXCEPTION 'GM_PART_STATE: % (to_order|waiting_install|installed)', v_status;
    END IF;
    SELECT COALESCE(p_unit_price, sale_price) INTO v_price FROM app.products WHERE id=p_product;
    IF v_price IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: product'; END IF;
    INSERT INTO app.work_order_products(work_order_id, product_id, quantity, unit_price,
                                        unit_cost, install_status, installed_at)
    VALUES (p_work_order, p_product, p_quantity, v_price,
            CASE WHEN v_status = 'installed' THEN 0 ELSE api.product_cost(p_product) END,
            v_status, CASE WHEN v_status = 'installed' THEN now() END)
    RETURNING id INTO v_id;
    IF v_status = 'installed' THEN
        v_out := api.stock_out(p_product, p_quantity, 'work_order',
                               'work_order_product', v_id, p_confirm_negative);
        UPDATE app.work_order_products
           SET unit_cost = (v_out->>'unit_cost')::numeric,
               provisional_qty = (v_out->>'provisional_qty')::numeric
         WHERE id = v_id;
    ELSE
        -- Not deducted, not invoiced until installed.
        v_out := jsonb_build_object('unit_cost', api.product_cost(p_product),
            'provisional_qty', 0, 'balance_after', api.stock_balance(p_product));
    END IF;
    PERFORM api.log_event('work_order.product_added','work_order',p_work_order,
        jsonb_build_object('product_id',p_product,'qty',p_quantity,'price',v_price,
                           'install_status',v_status) || v_out);
    RETURN jsonb_build_object('id',v_id,'install_status',v_status) || v_out;
END $$;

CREATE OR REPLACE FUNCTION api.set_part_install_status(p_line uuid, p_status text,
    p_confirm_negative boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE r record; v_out jsonb := '{}'::jsonb;
BEGIN
    IF p_status NOT IN ('to_order','waiting_install','installed') THEN
        RAISE EXCEPTION 'GM_PART_STATE: % (to_order|waiting_install|installed)', p_status;
    END IF;
    SELECT * INTO r FROM app.work_order_products WHERE id = p_line FOR UPDATE;
    IF r IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order product line'; END IF;
    IF r.install_status = p_status THEN
        RETURN jsonb_build_object('id',p_line,'install_status',p_status,'changed',false);
    END IF;
    IF r.install_status = 'installed' THEN
        RAISE EXCEPTION 'GM_PART_STATE: installed part cannot go back to %; correct by reversal',
            p_status;
    END IF;
    IF p_status = 'installed' THEN
        -- Stock leaves now, with the usual negative warning / provisional cost.
        v_out := api.stock_out(r.product_id, r.quantity, 'work_order',
                               'work_order_product', p_line, p_confirm_negative);
        UPDATE app.work_order_products
           SET install_status = 'installed', installed_at = now(),
               unit_cost = (v_out->>'unit_cost')::numeric,
               provisional_qty = (v_out->>'provisional_qty')::numeric
         WHERE id = p_line;
    ELSE
        UPDATE app.work_order_products SET install_status = p_status WHERE id = p_line;
    END IF;
    PERFORM api.log_event('work_order.part_install_status','work_order',r.work_order_id,
        jsonb_build_object('line_id',p_line,'product_id',r.product_id,
                           'old',r.install_status,'new',p_status) || v_out);
    RETURN jsonb_build_object('id',p_line,'install_status',p_status,'changed',true) || v_out;
END $$;

-- Invoice draft: only installed parts are invoiced.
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

-- ---------- 5. purchase items may carry the customer sale price ----------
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

-- ---------- 3c. the whole card in one JSON ----------
CREATE OR REPLACE FUNCTION api.job_card(p_job uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, ui, public AS $$
DECLARE v jsonb;
BEGIN
    SELECT jsonb_build_object(
        'job', to_jsonb(j),
        'customer', (SELECT to_jsonb(c) - 'deleted_at' FROM app.customers c
                      WHERE c.id = j.customer_id),
        'vehicle', (SELECT to_jsonb(vh) - 'deleted_at' FROM app.vehicles vh
                     WHERE vh.id = j.vehicle_id),
        'appointments', COALESCE((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.starts_at)
            FROM app.appointments a WHERE a.job_id = j.id), '[]'::jsonb),
        'work_orders', COALESCE((SELECT jsonb_agg(wo ORDER BY wo->>'created_at') FROM (
            SELECT to_jsonb(w) || jsonb_build_object(
                'workers', COALESCE((SELECT jsonb_agg(wk.name ORDER BY wk.name)
                    FROM app.work_order_workers ww JOIN app.workers wk ON wk.id = ww.worker_id
                   WHERE ww.work_order_id = w.id), '[]'::jsonb),
                'services', COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.created_at)
                    FROM app.work_order_services s WHERE s.work_order_id = w.id), '[]'::jsonb),
                'products', COALESCE((SELECT jsonb_agg(
                        to_jsonb(p) || jsonb_build_object('product_name', pr.name)
                        ORDER BY p.created_at)
                    FROM app.work_order_products p
                    JOIN app.products pr ON pr.id = p.product_id
                   WHERE p.work_order_id = w.id), '[]'::jsonb)
            ) AS wo
              FROM app.work_orders w WHERE w.job_id = j.id) x), '[]'::jsonb),
        'invoices', COALESCE((SELECT jsonb_agg(inv ORDER BY inv->>'created_at') FROM (
            SELECT to_jsonb(b) || jsonb_build_object(
                'items', COALESCE((SELECT jsonb_agg(to_jsonb(it))
                    FROM app.invoice_items it WHERE it.invoice_id = b.id), '[]'::jsonb)
            ) AS inv
              FROM ui.invoice_balances b
              JOIN app.invoices i ON i.id = b.id
              JOIN app.work_orders w ON w.id = i.work_order_id
             WHERE w.job_id = j.id) y), '[]'::jsonb),
        'parts_waiting', COALESCE((SELECT jsonb_agg(
                to_jsonb(p) || jsonb_build_object('product_name', pr.name)
                ORDER BY p.created_at)
            FROM app.work_order_products p
            JOIN app.products pr ON pr.id = p.product_id
            JOIN app.work_orders w ON w.id = p.work_order_id
           WHERE w.job_id = j.id
             AND p.install_status IN ('to_order','waiting_install')), '[]'::jsonb),
        'attachments', COALESCE((SELECT jsonb_agg(to_jsonb(at) ORDER BY at.created_at)
            FROM app.attachments at
           WHERE at.deleted_at IS NULL AND (
                 (at.owner_type = 'job' AND at.owner_id = j.id)
              OR (at.owner_type = 'appointment' AND at.owner_id IN
                    (SELECT id FROM app.appointments WHERE job_id = j.id))
              OR (at.owner_type = 'work_order' AND at.owner_id IN
                    (SELECT id FROM app.work_orders WHERE job_id = j.id))
           )), '[]'::jsonb)
    ) INTO v FROM app.jobs j WHERE j.id = p_job;
    IF v IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: job'; END IF;
    RETURN v;
END $$;

-- ---------- 6. views: jobs, waiting parts, appointments, repair tabs ----------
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

CREATE OR REPLACE VIEW ui.job_parts_waiting AS
SELECT p.id AS line_id, w.job_id, j.number AS job_number, j.year AS job_year,
       p.work_order_id, w.number AS work_order_number, w.year AS work_order_year,
       p.product_id, pr.name AS product_name, pr.sku,
       p.quantity, p.unit_price, p.unit_cost, p.install_status, p.created_at,
       c.name AS customer_name, v.make, v.model, v.plate
FROM app.work_order_products p
JOIN app.products pr ON pr.id = p.product_id
JOIN app.work_orders w ON w.id = p.work_order_id
LEFT JOIN app.jobs j ON j.id = w.job_id
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
WHERE p.install_status IN ('to_order','waiting_install')
ORDER BY p.created_at;

-- All appointments (any status) so the UI can filter from/to by date.
CREATE OR REPLACE VIEW ui.appointments_all AS
SELECT a.id, a.starts_at, a.duration_minutes, a.reason, a.priority,
       a.status, a.queue_position, a.work_order_id, a.job_id, a.created_at,
       (SELECT count(*) FROM app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       a.customer_id, c.name AS customer_name, c.customer_type,
       c.phone AS customer_phone, c.email AS customer_email,
       a.vehicle_id, v.make, v.model, v.plate, v.color
FROM app.appointments a
JOIN app.customers c ON c.id = a.customer_id
JOIN app.vehicles v ON v.id = a.vehicle_id
ORDER BY a.starts_at;

-- Refresh existing views with the new fields; totals count installed parts.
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

CREATE OR REPLACE VIEW ui.customer_balances AS
SELECT c.id, c.name, c.phone,
       COALESCE((SELECT sum(b.remaining) FROM ui.invoice_balances b
                  JOIN app.invoices i ON i.id = b.id
                  WHERE b.customer_id = c.id AND b.status = 'approved'
                    AND i.corrects_invoice_id IS NULL), 0) AS debt,
       c.customer_type, c.email, c.photo_path
FROM app.customers c WHERE c.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.vehicles AS
SELECT v.id, v.customer_id, c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.year, v.plate,
       c.customer_type, v.vin, v.color, v.engine
FROM app.vehicles v JOIN app.customers c ON c.id = v.customer_id
WHERE v.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.attachments AS
SELECT a.id, a.owner_type, a.owner_id, a.file_path, a.mime_type,
       a.size_bytes, a.sha256, a.description, a.created_at,
       CASE a.owner_type
         WHEN 'customer'    THEN (SELECT name FROM app.customers WHERE id = a.owner_id)
         WHEN 'vehicle'     THEN (SELECT plate FROM app.vehicles WHERE id = a.owner_id)
         WHEN 'work_order'  THEN (SELECT year || '/' || number FROM app.work_orders WHERE id = a.owner_id)
         WHEN 'product'     THEN (SELECT name FROM app.products WHERE id = a.owner_id)
         WHEN 'purchase'    THEN (SELECT year || '/' || number FROM app.purchases WHERE id = a.owner_id)
         WHEN 'job'         THEN (SELECT year || '/' || number FROM app.jobs WHERE id = a.owner_id)
         WHEN 'appointment' THEN (SELECT starts_at::text FROM app.appointments WHERE id = a.owner_id)
       END AS owner_label
FROM app.attachments a WHERE a.deleted_at IS NULL
ORDER BY a.created_at DESC;

-- Repair tabs: scheduled today / done (ready) / delivered today.
-- (Ongoing = ui.current_repairs.)
CREATE OR REPLACE VIEW ui.repairs_today_scheduled AS
SELECT * FROM ui.scheduled_repairs WHERE starts_at::date = CURRENT_DATE;

CREATE OR REPLACE VIEW ui.repairs_done AS
SELECT * FROM ui.current_repairs WHERE status = 'ready';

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

-- Aliases matching the repairs-tab names used by the UI. Ongoing excludes
-- 'ready' (that is repairs_done), matching the UI demo derivation.
CREATE OR REPLACE VIEW ui.repairs_ongoing AS
SELECT * FROM ui.current_repairs WHERE status <> 'ready';
CREATE OR REPLACE VIEW ui.repairs_scheduled_today AS SELECT * FROM ui.repairs_today_scheduled;

GRANT SELECT ON ui.jobs, ui.job_parts_waiting, ui.appointments_all,
  ui.repairs_today_scheduled, ui.repairs_done, ui.repairs_delivered_today,
  ui.repairs_ongoing, ui.repairs_scheduled_today,
  ui.current_repairs, ui.scheduled_repairs, ui.customer_balances,
  ui.vehicles, ui.attachments TO garage_ui;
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

UPDATE app.settings SET schema_version = GREATEST(schema_version, 7) WHERE id = 1;

COMMIT;
