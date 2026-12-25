-- Garage Manager — business procedures inside the database (migration 003)
BEGIN;

-- ---------- appointments ----------
CREATE OR REPLACE FUNCTION api.create_appointment(p_customer uuid, p_vehicle uuid,
    p_starts_at timestamptz, p_duration_minutes int DEFAULT NULL, p_reason text DEFAULT NULL,
    p_priority text DEFAULT 'normal', p_confirm_overlap boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_overlap int := 0;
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
    INSERT INTO app.appointments(customer_id, vehicle_id, starts_at, duration_minutes, reason, priority)
    VALUES (p_customer, p_vehicle, p_starts_at, p_duration_minutes, p_reason, p_priority)
    RETURNING id INTO v_id;
    INSERT INTO app.appointment_history(appointment_id, action, new_starts_at)
    VALUES (v_id, 'created', p_starts_at);
    PERFORM api.log_event('appointment.created','appointment',v_id,
        jsonb_build_object('starts_at',p_starts_at,'priority',p_priority,'overlap',v_overlap));
    RETURN jsonb_build_object('id',v_id,'overlap',v_overlap);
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

CREATE OR REPLACE FUNCTION api.set_appointment_status(p_id uuid, p_status text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old text;
BEGIN
    SELECT status INTO v_old FROM app.appointments WHERE id=p_id FOR UPDATE;
    IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: appointment'; END IF;
    UPDATE app.appointments SET status=p_status, updated_at=now() WHERE id=p_id;
    INSERT INTO app.appointment_history(appointment_id, action) VALUES (p_id, 'status:'||p_status);
    PERFORM api.log_event('appointment.status','appointment',p_id,
        jsonb_build_object('old',v_old,'new',p_status));
END $$;

-- ---------- work orders ----------
CREATE OR REPLACE FUNCTION api.start_repair(p_customer uuid, p_vehicle uuid,
    p_worker_ids uuid[] DEFAULT '{}', p_appointment uuid DEFAULT NULL,
    p_priority text DEFAULT 'normal', p_odometer_in int DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_number bigint; v_year int := extract(year FROM now())::int; w uuid;
        v_appt_status text; v_appt_wo uuid;
BEGIN
    IF p_appointment IS NOT NULL THEN
        SELECT status, work_order_id INTO v_appt_status, v_appt_wo
          FROM app.appointments WHERE id = p_appointment FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'GM_NOT_FOUND: appointment'; END IF;
        IF v_appt_wo IS NOT NULL OR v_appt_status IN ('in_repair','completed') THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_CONVERTED: appointment already became a repair';
        END IF;
        IF v_appt_status IN ('cancelled','no_show') THEN
            RAISE EXCEPTION 'GM_APPOINTMENT_STATE: appointment is %', v_appt_status;
        END IF;
    END IF;
    v_number := api.next_number('work_order', v_year);
    INSERT INTO app.work_orders(number, year, customer_id, vehicle_id, appointment_id,
                                priority, odometer_in, notes, status)
    VALUES (v_number, v_year, p_customer, p_vehicle, p_appointment,
            p_priority, p_odometer_in, p_notes, 'in_repair')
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
    PERFORM api.log_event('work_order.started','work_order',v_id,
        jsonb_build_object('number',v_number,'year',v_year,'workers',to_jsonb(p_worker_ids),
                           'appointment_id',p_appointment));
    RETURN jsonb_build_object('id',v_id,'number',v_number,'year',v_year);
END $$;

CREATE OR REPLACE FUNCTION api.assign_workers(p_work_order uuid, p_worker_ids uuid[])
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE w uuid;
BEGIN
    FOREACH w IN ARRAY p_worker_ids LOOP
        INSERT INTO app.work_order_workers(work_order_id, worker_id) VALUES (p_work_order, w)
        ON CONFLICT DO NOTHING;
    END LOOP;
    PERFORM api.log_event('work_order.workers_assigned','work_order',p_work_order,
        jsonb_build_object('workers',to_jsonb(p_worker_ids)));
END $$;

CREATE OR REPLACE FUNCTION api.add_work_order_service(p_work_order uuid, p_service uuid,
    p_description text, p_quantity numeric, p_customer_price numeric,
    p_worker uuid DEFAULT NULL, p_worker_fee numeric DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    INSERT INTO app.work_order_services(work_order_id, service_id, description, quantity,
                                        customer_price, worker_id, worker_fee)
    VALUES (p_work_order, p_service, p_description, p_quantity, p_customer_price, p_worker, p_worker_fee)
    RETURNING id INTO v_id;
    IF p_worker IS NOT NULL AND COALESCE(p_worker_fee,0) > 0 THEN
        INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id)
        VALUES (p_worker, 'service', p_worker_fee * p_quantity, p_work_order);
    END IF;
    PERFORM api.log_event('work_order.service_added','work_order',p_work_order,
        jsonb_build_object('description',p_description,'price',p_customer_price,'worker_fee',p_worker_fee));
    RETURN v_id;
END $$;

-- Shared stock-out logic: warns (raises) before going negative unless confirmed,
-- snapshots cost at last purchase price, marks the uncovered part provisional.
CREATE OR REPLACE FUNCTION api.stock_out(p_product uuid, p_qty numeric, p_type text,
    p_ref_type text, p_ref_id uuid, p_confirm_negative boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_balance numeric; v_cost numeric; v_provisional numeric;
BEGIN
    v_balance := api.stock_balance(p_product);
    IF v_balance - p_qty < 0 AND NOT p_confirm_negative THEN
        RAISE EXCEPTION 'GM_STOCK_NEGATIVE: balance % , requested % , result % ; confirm to proceed',
            v_balance, p_qty, v_balance - p_qty;
    END IF;
    v_cost := api.product_cost(p_product);
    v_provisional := GREATEST(p_qty - GREATEST(v_balance, 0), 0);
    INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta, unit_cost,
                                    reference_type, reference_id)
    VALUES (p_product, p_type, -p_qty, v_cost, p_ref_type, p_ref_id);
    RETURN jsonb_build_object('unit_cost', v_cost, 'provisional_qty', v_provisional,
                              'balance_after', v_balance - p_qty);
END $$;

CREATE OR REPLACE FUNCTION api.add_work_order_product(p_work_order uuid, p_product uuid,
    p_quantity numeric, p_unit_price numeric DEFAULT NULL, p_confirm_negative boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_price numeric; v_out jsonb;
BEGIN
    SELECT COALESCE(p_unit_price, sale_price) INTO v_price FROM app.products WHERE id=p_product;
    IF v_price IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: product'; END IF;
    INSERT INTO app.work_order_products(work_order_id, product_id, quantity, unit_price, unit_cost)
    VALUES (p_work_order, p_product, p_quantity, v_price, 0) RETURNING id INTO v_id;
    v_out := api.stock_out(p_product, p_quantity, 'work_order', 'work_order_product', v_id, p_confirm_negative);
    UPDATE app.work_order_products
       SET unit_cost = (v_out->>'unit_cost')::numeric,
           provisional_qty = (v_out->>'provisional_qty')::numeric
     WHERE id = v_id;
    PERFORM api.log_event('work_order.product_added','work_order',p_work_order,
        jsonb_build_object('product_id',p_product,'qty',p_quantity,'price',v_price) || v_out);
    RETURN jsonb_build_object('id',v_id) || v_out;
END $$;

CREATE OR REPLACE FUNCTION api.set_work_order_status(p_id uuid, p_status text,
    p_odometer_out int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old text;
BEGIN
    SELECT status INTO v_old FROM app.work_orders WHERE id=p_id FOR UPDATE;
    IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order'; END IF;
    UPDATE app.work_orders SET status=p_status, updated_at=now(),
        ready_at = CASE WHEN p_status='ready' THEN now() ELSE ready_at END,
        delivered_at = CASE WHEN p_status='delivered' THEN now() ELSE delivered_at END,
        closed_at = CASE WHEN p_status IN ('delivered','cancelled') THEN now() ELSE closed_at END,
        odometer_out = COALESCE(p_odometer_out, odometer_out)
    WHERE id=p_id;
    PERFORM api.log_event('work_order.status','work_order',p_id,
        jsonb_build_object('old',v_old,'new',p_status));
END $$;

-- ---------- purchases / sales / stock ----------
-- Reprice provisional (negative-stock) line costs when a covering purchase arrives,
-- oldest first; partial coverage reprices by weighted average and shrinks provisional_qty.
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
        UPDATE app.products SET last_purchase_price=(it->>'unit_cost')::numeric, updated_at=now()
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

CREATE OR REPLACE FUNCTION api.adjust_stock(p_product uuid, p_delta numeric, p_reason text)
RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
BEGIN
    IF p_reason IS NULL OR btrim(p_reason)='' THEN
        RAISE EXCEPTION 'GM_REASON_REQUIRED: stock adjustment needs a reason';
    END IF;
    INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta, unit_cost,
                                    reference_type, reason)
    VALUES (p_product, 'adjustment', p_delta, api.product_cost(p_product), 'adjustment', p_reason);
    PERFORM api.log_event('stock.adjusted','product',p_product,
        jsonb_build_object('delta',p_delta,'reason',p_reason,'balance',api.stock_balance(p_product)));
    RETURN api.stock_balance(p_product);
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

UPDATE app.settings SET schema_version = GREATEST(schema_version, 3) WHERE id = 1;

COMMIT;
