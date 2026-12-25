-- 016: delivery only after invoice approval; services catalog; manual
-- day close only (dear, 18 Dec 2026).
--  * set_work_order_status('delivered') raises GM_INVOICE_NOT_APPROVED
--    unless an approved invoice exists for the work order. Approved with
--    remaining debt > 0 is allowed (delivery with debt after approval);
--    an approved zero-total invoice is allowed too.
--  * upsert_service dedupes by normalized Arabic name when no id is
--    given, updating the editable default price instead of duplicating.
--  * add_work_order_service always registers/reuses a row in
--    app.services (by id, or by normalized description when name-only)
--    and the line keeps the editable price passed in; that price also
--    becomes the catalog default price.
--  * close_pending_days is no longer callable by garage_ui: every day
--    close is manual, through preview_day_close + close_day_workers.

BEGIN;

-- ---------- 1. delivery guard ----------
CREATE OR REPLACE FUNCTION api.set_work_order_status(p_id uuid, p_status text,
    p_odometer_out int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_old text;
BEGIN
    SELECT status INTO v_old FROM app.work_orders WHERE id=p_id FOR UPDATE;
    IF v_old IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order'; END IF;
    IF p_status = 'delivered' AND v_old <> 'delivered' AND NOT EXISTS (
        SELECT 1 FROM app.invoices
         WHERE work_order_id = p_id AND status = 'approved'
           AND corrects_invoice_id IS NULL) THEN
        RAISE EXCEPTION 'GM_INVOICE_NOT_APPROVED: car cannot be delivered '
                        'before the invoice is reviewed and approved';
    END IF;
    UPDATE app.work_orders SET status=p_status, updated_at=now(),
        ready_at = CASE WHEN p_status='ready' THEN now() ELSE ready_at END,
        delivered_at = CASE WHEN p_status='delivered' THEN now() ELSE delivered_at END,
        closed_at = CASE WHEN p_status IN ('delivered','cancelled') THEN now() ELSE closed_at END,
        odometer_out = COALESCE(p_odometer_out, odometer_out)
    WHERE id=p_id;
    PERFORM api.log_event('work_order.status','work_order',p_id,
        jsonb_build_object('old',v_old,'new',p_status));
END $$;

-- ---------- 2. services catalog: dedupe + editable price ----------
-- Unique normalized name where the existing data allows it; if legacy
-- duplicates exist the index is skipped and the functions below still
-- dedupe by reusing the oldest matching row.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM app.services WHERE deleted_at IS NULL
         GROUP BY lower(btrim(name_ar)) HAVING count(*) > 1) THEN
        CREATE UNIQUE INDEX IF NOT EXISTS services_name_ar_norm_uniq
            ON app.services (lower(btrim(name_ar)))
            WHERE deleted_at IS NULL;
    END IF;
END $$;

CREATE OR REPLACE FUNCTION api.upsert_service(p_id uuid, p_name_ar text, p_name_fr text,
    p_default_price numeric)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    IF p_name_ar IS NULL OR btrim(p_name_ar) = '' THEN
        RAISE EXCEPTION 'GM_SERVICE_INVALID: service name is required';
    END IF;
    IF COALESCE(p_default_price, 0) < 0 THEN
        RAISE EXCEPTION 'GM_SERVICE_INVALID: service price cannot be negative';
    END IF;
    IF p_id IS NOT NULL THEN
        UPDATE app.services SET name_ar=btrim(p_name_ar),
            name_fr=COALESCE(p_name_fr, name_fr),
            default_price=COALESCE(p_default_price, default_price),
            updated_at=now()
        WHERE id=p_id AND deleted_at IS NULL RETURNING id INTO v_id;
        IF v_id IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: service'; END IF;
        PERFORM api.log_event('service.updated','service',v_id,
            jsonb_build_object('name',btrim(p_name_ar),'price',p_default_price));
        RETURN v_id;
    END IF;
    -- No id: reuse the catalog row with the same normalized name and
    -- update its editable price instead of creating a duplicate.
    SELECT id INTO v_id FROM app.services
     WHERE deleted_at IS NULL
       AND lower(btrim(name_ar)) = lower(btrim(p_name_ar))
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF v_id IS NOT NULL THEN
        UPDATE app.services SET
            name_fr=COALESCE(p_name_fr, name_fr),
            default_price=COALESCE(p_default_price, default_price),
            updated_at=now()
        WHERE id=v_id;
        PERFORM api.log_event('service.updated','service',v_id,
            jsonb_build_object('name',btrim(p_name_ar),'price',p_default_price));
        RETURN v_id;
    END IF;
    INSERT INTO app.services(name_ar, name_fr, default_price)
    VALUES (btrim(p_name_ar), p_name_fr, COALESCE(p_default_price, 0))
    RETURNING id INTO v_id;
    PERFORM api.log_event('service.created','service',v_id,
        jsonb_build_object('name',btrim(p_name_ar),'price',p_default_price));
    RETURN v_id;
END $$;

-- Adding a service line registers/reuses the catalog row; the line price
-- is the editable price passed in (catalog default when none is passed),
-- and that price becomes the catalog default price.
CREATE OR REPLACE FUNCTION api.add_work_order_service(p_work_order uuid, p_service uuid,
    p_description text, p_quantity numeric, p_customer_price numeric,
    p_worker uuid DEFAULT NULL, p_worker_fee numeric DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_service uuid := p_service;
        v_description text := NULLIF(btrim(COALESCE(p_description, '')), '');
        v_price numeric := p_customer_price;
BEGIN
    PERFORM api.assert_work_order_editable(p_work_order);
    IF v_service IS NOT NULL THEN
        SELECT COALESCE(v_description, name_ar),
               COALESCE(v_price, default_price)
          INTO v_description, v_price
          FROM app.services WHERE id = v_service AND deleted_at IS NULL;
        IF v_description IS NULL THEN
            RAISE EXCEPTION 'GM_NOT_FOUND: service';
        END IF;
        IF p_customer_price IS NOT NULL THEN
            UPDATE app.services SET default_price = p_customer_price,
                updated_at = now()
            WHERE id = v_service;
        END IF;
    ELSE
        IF v_description IS NULL THEN
            RAISE EXCEPTION 'GM_SERVICE_INVALID: service name is required';
        END IF;
        SELECT id INTO v_service FROM app.services
         WHERE deleted_at IS NULL
           AND lower(btrim(name_ar)) = lower(v_description)
         ORDER BY created_at LIMIT 1 FOR UPDATE;
        IF v_service IS NOT NULL THEN
            SELECT COALESCE(v_price, default_price) INTO v_price
              FROM app.services WHERE id = v_service;
            IF p_customer_price IS NOT NULL THEN
                UPDATE app.services SET default_price = p_customer_price,
                    updated_at = now()
                WHERE id = v_service;
            END IF;
        ELSE
            INSERT INTO app.services(name_ar, default_price)
            VALUES (v_description, COALESCE(v_price, 0))
            RETURNING id INTO v_service;
            PERFORM api.log_event('service.created','service',v_service,
                jsonb_build_object('name',v_description,'price',v_price));
        END IF;
    END IF;
    INSERT INTO app.work_order_services(work_order_id, service_id, description, quantity,
                                        customer_price, worker_id, worker_fee)
    VALUES (p_work_order, v_service, v_description, p_quantity,
            COALESCE(v_price, 0), p_worker, p_worker_fee)
    RETURNING id INTO v_id;
    IF p_worker IS NOT NULL AND COALESCE(p_worker_fee,0) > 0 THEN
        INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                        work_order_service_id)
        VALUES (p_worker, 'service', p_worker_fee * p_quantity, p_work_order, v_id);
    END IF;
    PERFORM api.log_event('work_order.service_added','work_order',p_work_order,
        jsonb_build_object('line_id',v_id,'service_id',v_service,
                           'description',v_description,'price',COALESCE(v_price,0),
                           'worker_id',p_worker,'worker_fee',p_worker_fee));
    RETURN v_id;
END $$;

-- ---------- 3. manual day close only ----------
-- PUBLIC is revoked too, otherwise garage_ui could still call it through
-- the default PUBLIC execute grant. The function itself is kept.
REVOKE EXECUTE ON FUNCTION api.close_pending_days() FROM PUBLIC, garage_ui;

GRANT EXECUTE ON FUNCTION
    api.set_work_order_status(uuid, text, int),
    api.upsert_service(uuid, text, text, numeric),
    api.add_work_order_service(uuid, uuid, text, numeric, numeric, uuid, numeric)
TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 16) WHERE id = 1;

COMMIT;
