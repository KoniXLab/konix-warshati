-- Garage Manager — core internal operations: events, numbering, guards (migration 002)
BEGIN;

-- Append an event with a hash chain and notify the UI. Called inside every procedure.
CREATE OR REPLACE FUNCTION api.log_event(p_type text, p_entity text, p_id uuid, p_payload jsonb)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_prev text; v_hash text; v_seq bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('garage_domain_events'));
    SELECT hash INTO v_prev FROM app.domain_events ORDER BY seq DESC LIMIT 1;
    v_prev := COALESCE(v_prev, repeat('0', 64));
    v_hash := encode(sha256(convert_to(v_prev || '|' || p_type || '|' || p_entity || '|' ||
                            COALESCE(p_id::text,'') || '|' || p_payload::text, 'UTF8')), 'hex');
    INSERT INTO app.domain_events(event_type, entity_type, entity_id, payload, prev_hash, hash)
    VALUES (p_type, p_entity, p_id, p_payload, v_prev, v_hash)
    RETURNING seq INTO v_seq;
    PERFORM pg_notify('garage_events', json_build_object(
        'seq', v_seq, 'type', p_type, 'entity', p_entity, 'id', p_id)::text);
    RETURN v_seq;
END $$;

CREATE OR REPLACE FUNCTION api.next_number(p_series text, p_year int)
RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v bigint;
BEGIN
    INSERT INTO app.number_sequences(series, year, last_number) VALUES (p_series, p_year, 1)
    ON CONFLICT (series, year) DO UPDATE SET last_number = app.number_sequences.last_number + 1
    RETURNING last_number INTO v;
    RETURN v;
END $$;

CREATE OR REPLACE FUNCTION api.stock_balance(p_product uuid)
RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
    SELECT COALESCE(sum(quantity_delta), 0) FROM app.stock_movements WHERE product_id = p_product
$$;

CREATE OR REPLACE FUNCTION api.product_cost(p_product uuid)
RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path = app, api, public AS $$
    SELECT COALESCE(last_purchase_price, default_purchase_price)
    FROM app.products WHERE id = p_product
$$;

-- ---------- guard triggers: append-only and frozen records ----------
CREATE OR REPLACE FUNCTION app.guard_append_only() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'GM_APPEND_ONLY: % is append-only; correct by reversal', TG_TABLE_NAME
        USING ERRCODE = 'raise_exception';
END $$;

CREATE TRIGGER stock_movements_append_only BEFORE UPDATE OR DELETE ON app.stock_movements
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER domain_events_append_only BEFORE UPDATE OR DELETE ON app.domain_events
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER customer_payments_append_only BEFORE UPDATE OR DELETE ON app.customer_payments
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER supplier_payments_append_only BEFORE UPDATE OR DELETE ON app.supplier_payments
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER worker_payments_append_only BEFORE UPDATE OR DELETE ON app.worker_payments
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER worker_statements_frozen BEFORE UPDATE OR DELETE ON app.worker_monthly_statements
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();
CREATE TRIGGER appointment_history_append_only BEFORE UPDATE OR DELETE ON app.appointment_history
    FOR EACH ROW EXECUTE FUNCTION app.guard_append_only();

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

CREATE TRIGGER invoices_guard BEFORE INSERT OR UPDATE OR DELETE ON app.invoices
    FOR EACH ROW EXECUTE FUNCTION app.guard_approved_invoice();
CREATE TRIGGER invoice_items_guard BEFORE INSERT OR UPDATE OR DELETE ON app.invoice_items
    FOR EACH ROW EXECUTE FUNCTION app.guard_approved_invoice();

-- ---------- master data procedures (UI never writes tables directly) ----------
CREATE OR REPLACE FUNCTION api.upsert_customer(p_id uuid, p_name text, p_phone text,
    p_address text DEFAULT NULL, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_old jsonb;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.customers(name, phone, address, notes)
        VALUES (p_name, p_phone, p_address, p_notes) RETURNING id INTO v_id;
        PERFORM api.log_event('customer.created','customer',v_id,
            jsonb_build_object('name',p_name,'phone',p_phone));
    ELSE
        SELECT to_jsonb(c) INTO v_old FROM app.customers c WHERE c.id = p_id AND deleted_at IS NULL;
        IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: customer'; END IF;
        UPDATE app.customers SET name=p_name, phone=p_phone, address=p_address,
            notes=p_notes, updated_at=now() WHERE id=p_id RETURNING id INTO v_id;
        PERFORM api.log_event('customer.updated','customer',v_id,
            jsonb_build_object('old',v_old,'new',jsonb_build_object('name',p_name,'phone',p_phone)));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_vehicle(p_id uuid, p_customer uuid, p_make text,
    p_model text, p_plate text, p_year int DEFAULT NULL, p_vin text DEFAULT NULL,
    p_engine text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.vehicles(customer_id, make, model, plate, year, vin, engine)
        VALUES (p_customer, p_make, p_model, p_plate, p_year, p_vin, p_engine)
        RETURNING id INTO v_id;
        PERFORM api.log_event('vehicle.created','vehicle',v_id,
            jsonb_build_object('plate',p_plate,'customer_id',p_customer));
    ELSE
        UPDATE app.vehicles SET customer_id=p_customer, make=p_make, model=p_model,
            plate=p_plate, year=p_year, vin=p_vin, engine=p_engine, updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: vehicle'; END IF;
        PERFORM api.log_event('vehicle.updated','vehicle',v_id,
            jsonb_build_object('plate',p_plate));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_product(p_id uuid, p_name text, p_sku text,
    p_purchase_price numeric, p_sale_price numeric, p_min_stock numeric DEFAULT 0)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.products(name, sku, default_purchase_price, sale_price, min_stock)
        VALUES (p_name, p_sku, p_purchase_price, p_sale_price, p_min_stock)
        RETURNING id INTO v_id;
        PERFORM api.log_event('product.created','product',v_id, jsonb_build_object('name',p_name));
    ELSE
        UPDATE app.products SET name=p_name, sku=p_sku,
            default_purchase_price=p_purchase_price, sale_price=p_sale_price,
            min_stock=p_min_stock, updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: product'; END IF;
        PERFORM api.log_event('product.updated','product',v_id, jsonb_build_object('name',p_name));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_service(p_id uuid, p_name_ar text, p_name_fr text,
    p_default_price numeric)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.services(name_ar, name_fr, default_price)
        VALUES (p_name_ar, p_name_fr, p_default_price) RETURNING id INTO v_id;
        PERFORM api.log_event('service.created','service',v_id, jsonb_build_object('name',p_name_ar));
    ELSE
        UPDATE app.services SET name_ar=p_name_ar, name_fr=p_name_fr,
            default_price=p_default_price, updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: service'; END IF;
        PERFORM api.log_event('service.updated','service',v_id, jsonb_build_object('name',p_name_ar));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_supplier(p_id uuid, p_name text, p_phone text,
    p_address text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.suppliers(name, phone, address) VALUES (p_name, p_phone, p_address)
        RETURNING id INTO v_id;
        PERFORM api.log_event('supplier.created','supplier',v_id, jsonb_build_object('name',p_name));
    ELSE
        UPDATE app.suppliers SET name=p_name, phone=p_phone, address=p_address, updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: supplier'; END IF;
        PERFORM api.log_event('supplier.updated','supplier',v_id, jsonb_build_object('name',p_name));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_worker(p_id uuid, p_name text, p_phone text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_id IS NULL THEN
        INSERT INTO app.workers(name, phone, started_on) VALUES (p_name, p_phone, CURRENT_DATE)
        RETURNING id INTO v_id;
        PERFORM api.log_event('worker.created','worker',v_id, jsonb_build_object('name',p_name));
    ELSE
        UPDATE app.workers SET name=p_name, phone=p_phone, updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: worker'; END IF;
        PERFORM api.log_event('worker.updated','worker',v_id, jsonb_build_object('name',p_name));
    END IF;
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION api.set_worker_pay_rate(p_worker uuid, p_effective_from date,
    p_pay_type text, p_pay_rate numeric, p_overtime_hourly numeric DEFAULT 0)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    INSERT INTO app.worker_pay_rates(worker_id, effective_from, pay_type, pay_rate, overtime_hourly)
    VALUES (p_worker, p_effective_from, p_pay_type, p_pay_rate, p_overtime_hourly)
    ON CONFLICT (worker_id, effective_from) DO UPDATE
        SET pay_type=EXCLUDED.pay_type, pay_rate=EXCLUDED.pay_rate,
            overtime_hourly=EXCLUDED.overtime_hourly
    RETURNING id INTO v_id;
    PERFORM api.log_event('worker.pay_rate_set','worker',p_worker,
        jsonb_build_object('effective_from',p_effective_from,'pay_type',p_pay_type,
                           'pay_rate',p_pay_rate,'overtime_hourly',p_overtime_hourly));
    RETURN v_id;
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

UPDATE app.settings SET schema_version = GREATEST(schema_version, 2) WHERE id = 1;

COMMIT;
