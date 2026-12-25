-- Garage Manager — free-name lines + editable repair lines (migration 008)
-- A part/service line on a repair (job card) can be added three ways:
--   (a) from the database catalog, (b) entered new and saved to the catalog
--       first (existing upsert_product / upsert_service, then (a)), or
--   (c) name only: a free-text line that is not in the catalog.
-- Free-name parts never touch stock; once installed they invoice at the
-- entered price with the entered cost (default 0). Every line field stays
-- editable until the work order has an approved invoice.
BEGIN;

-- ---------- 1. work_order_products: free-name lines ----------
ALTER TABLE app.work_order_products
    ADD COLUMN IF NOT EXISTS description text;
UPDATE app.work_order_products w SET description = p.name
  FROM app.products p
 WHERE p.id = w.product_id AND w.description IS NULL;
ALTER TABLE app.work_order_products
    ALTER COLUMN product_id DROP NOT NULL;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint
                    WHERE conname = 'work_order_products_name_check') THEN
        ALTER TABLE app.work_order_products
            ADD CONSTRAINT work_order_products_name_check
            CHECK (product_id IS NOT NULL
                   OR (description IS NOT NULL AND btrim(description) <> ''));
    END IF;
END $$;

-- ---------- 2. worker earnings: link to the service line, allow corrections --
-- Editing a worker fee posts a delta earning (negative when the fee drops),
-- never edits the original earning row. amount may therefore be negative
-- for kind='service' corrections; bonuses stay positive.
ALTER TABLE app.worker_earnings
    ADD COLUMN IF NOT EXISTS work_order_service_id uuid
        REFERENCES app.work_order_services(id) ON DELETE SET NULL;
DO $$
DECLARE c record;
BEGIN
    FOR c IN SELECT conname FROM pg_constraint
              WHERE conrelid = 'app.worker_earnings'::regclass AND contype = 'c'
                AND pg_get_constraintdef(oid) LIKE '%amount%'
    LOOP
        EXECUTE format('ALTER TABLE app.worker_earnings DROP CONSTRAINT %I', c.conname);
    END LOOP;
    ALTER TABLE app.worker_earnings ADD CONSTRAINT worker_earnings_amount_check
        CHECK (amount <> 0 AND (kind = 'service' OR amount > 0));
END $$;

-- ---------- 3. edit guard: approved invoice freezes the repair lines ----------
CREATE OR REPLACE FUNCTION api.assert_work_order_editable(p_work_order uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = app, api, public AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM app.invoices
                WHERE work_order_id = p_work_order
                  AND status IN ('approved','credited')) THEN
        RAISE EXCEPTION 'GM_INVOICE_LOCKED: work order has an approved invoice; '
                        'lines can no longer be edited';
    END IF;
END $$;

-- ---------- 4. add part line: catalog or name-only ----------
DROP FUNCTION IF EXISTS api.add_work_order_product(uuid, uuid, numeric, numeric, boolean, text);
CREATE OR REPLACE FUNCTION api.add_work_order_product(p_work_order uuid, p_product uuid,
    p_quantity numeric, p_unit_price numeric DEFAULT NULL,
    p_confirm_negative boolean DEFAULT false,
    p_install_status text DEFAULT 'installed',
    p_description text DEFAULT NULL, p_unit_cost numeric DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_price numeric; v_cost numeric; v_name text;
        v_out jsonb; v_status text;
BEGIN
    PERFORM api.assert_work_order_editable(p_work_order);
    v_status := COALESCE(p_install_status, 'installed');
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        RAISE EXCEPTION 'GM_PART_STATE: % (to_order|waiting_install|installed)', v_status;
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_product IS NOT NULL THEN
        SELECT name, COALESCE(p_unit_price, sale_price) INTO v_name, v_price
          FROM app.products WHERE id = p_product;
        IF v_name IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: product'; END IF;
        v_name := COALESCE(NULLIF(btrim(p_description), ''), v_name);
        v_cost := COALESCE(p_unit_cost,
                    CASE WHEN v_status = 'installed' THEN 0
                         ELSE api.product_cost(p_product) END);
    ELSE
        -- Name-only line: not in the catalog, never touches stock.
        v_name := NULLIF(btrim(p_description), '');
        IF v_name IS NULL THEN
            RAISE EXCEPTION 'GM_LINE_NAME_REQUIRED: give a product or a name';
        END IF;
        v_price := COALESCE(p_unit_price, 0);
        v_cost := COALESCE(p_unit_cost, 0);
    END IF;
    INSERT INTO app.work_order_products(work_order_id, product_id, description,
                                        quantity, unit_price, unit_cost,
                                        install_status, installed_at)
    VALUES (p_work_order, p_product, v_name, p_quantity, v_price, v_cost,
            v_status, CASE WHEN v_status = 'installed' THEN now() END)
    RETURNING id INTO v_id;
    IF v_status = 'installed' AND p_product IS NOT NULL THEN
        v_out := api.stock_out(p_product, p_quantity, 'work_order',
                               'work_order_product', v_id, p_confirm_negative);
        UPDATE app.work_order_products
           SET unit_cost = COALESCE(p_unit_cost, (v_out->>'unit_cost')::numeric),
               provisional_qty = (v_out->>'provisional_qty')::numeric
         WHERE id = v_id;
        v_out := v_out || jsonb_build_object(
            'unit_cost', COALESCE(p_unit_cost, (v_out->>'unit_cost')::numeric));
    ELSE
        v_out := jsonb_build_object('unit_cost', v_cost, 'provisional_qty', 0,
            'balance_after', CASE WHEN p_product IS NULL THEN NULL
                                  ELSE api.stock_balance(p_product) END);
    END IF;
    PERFORM api.log_event('work_order.product_added','work_order',p_work_order,
        jsonb_build_object('product_id',p_product,'description',v_name,
                           'qty',p_quantity,'price',v_price,
                           'install_status',v_status) || v_out);
    RETURN jsonb_build_object('id',v_id,'install_status',v_status,
                              'product_id',p_product,'description',v_name,
                              'name',v_name) || v_out;
END $$;

-- Service lines were already name-only capable (service_id nullable,
-- description required); recreate to link the earning to its line and to
-- respect the approved-invoice freeze.
CREATE OR REPLACE FUNCTION api.add_work_order_service(p_work_order uuid, p_service uuid,
    p_description text, p_quantity numeric, p_customer_price numeric,
    p_worker uuid DEFAULT NULL, p_worker_fee numeric DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
    PERFORM api.assert_work_order_editable(p_work_order);
    INSERT INTO app.work_order_services(work_order_id, service_id, description, quantity,
                                        customer_price, worker_id, worker_fee)
    VALUES (p_work_order, p_service, p_description, p_quantity, p_customer_price, p_worker, p_worker_fee)
    RETURNING id INTO v_id;
    IF p_worker IS NOT NULL AND COALESCE(p_worker_fee,0) > 0 THEN
        INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                        work_order_service_id)
        VALUES (p_worker, 'service', p_worker_fee * p_quantity, p_work_order, v_id);
    END IF;
    PERFORM api.log_event('work_order.service_added','work_order',p_work_order,
        jsonb_build_object('line_id',v_id,'service_id',p_service,
                           'description',p_description,'price',p_customer_price,
                           'worker_id',p_worker,'worker_fee',p_worker_fee));
    RETURN v_id;
END $$;

-- ---------- 5. install-status transition: free lines skip stock ----------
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
    PERFORM api.assert_work_order_editable(r.work_order_id);
    IF r.install_status = p_status THEN
        RETURN jsonb_build_object('id',p_line,'install_status',p_status,'changed',false);
    END IF;
    IF r.install_status = 'installed' THEN
        RAISE EXCEPTION 'GM_PART_STATE: installed part cannot go back to %; correct by reversal',
            p_status;
    END IF;
    IF p_status = 'installed' AND r.product_id IS NOT NULL THEN
        v_out := api.stock_out(r.product_id, r.quantity, 'work_order',
                               'work_order_product', p_line, p_confirm_negative);
        UPDATE app.work_order_products
           SET install_status = 'installed', installed_at = now(),
               unit_cost = (v_out->>'unit_cost')::numeric,
               provisional_qty = (v_out->>'provisional_qty')::numeric
         WHERE id = p_line;
    ELSIF p_status = 'installed' THEN
        -- Free-name line: nothing to deduct, entered cost stands.
        UPDATE app.work_order_products
           SET install_status = 'installed', installed_at = now()
         WHERE id = p_line;
    ELSE
        UPDATE app.work_order_products SET install_status = p_status WHERE id = p_line;
    END IF;
    PERFORM api.log_event('work_order.part_install_status','work_order',r.work_order_id,
        jsonb_build_object('line_id',p_line,'product_id',r.product_id,
                           'description',r.description,
                           'old',r.install_status,'new',p_status) || v_out);
    RETURN jsonb_build_object('id',p_line,'install_status',p_status,'changed',true) || v_out;
END $$;

-- ---------- 6. edit a part line (full-form values; NULL unit_cost = keep) --
CREATE OR REPLACE FUNCTION api.update_work_order_product(p_line uuid,
    p_description text, p_quantity numeric, p_unit_price numeric,
    p_unit_cost numeric DEFAULT NULL, p_install_status text DEFAULT NULL,
    p_confirm_negative boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE r record; v_status text; v_name text; v_cost numeric;
        v_delta numeric; v_out jsonb := '{}'::jsonb; v_old jsonb;
BEGIN
    SELECT * INTO r FROM app.work_order_products WHERE id = p_line FOR UPDATE;
    IF r IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order product line'; END IF;
    PERFORM api.assert_work_order_editable(r.work_order_id);
    v_old := to_jsonb(r);
    v_status := COALESCE(p_install_status, r.install_status);
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        RAISE EXCEPTION 'GM_PART_STATE: % (to_order|waiting_install|installed)', v_status;
    END IF;
    IF r.install_status = 'installed' AND v_status <> 'installed' THEN
        RAISE EXCEPTION 'GM_PART_STATE: installed part cannot go back to %; correct by reversal',
            v_status;
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_unit_price IS NULL OR p_unit_price < 0
       OR (p_unit_cost IS NOT NULL AND p_unit_cost < 0) THEN
        RAISE EXCEPTION 'GM_PRICE: price/cost must be >= 0';
    END IF;
    v_name := COALESCE(NULLIF(btrim(p_description), ''), r.description,
                       (SELECT name FROM app.products WHERE id = r.product_id));
    IF r.product_id IS NULL AND v_name IS NULL THEN
        RAISE EXCEPTION 'GM_LINE_NAME_REQUIRED: give a product or a name';
    END IF;
    v_cost := COALESCE(p_unit_cost, r.unit_cost);

    IF r.product_id IS NOT NULL THEN
        IF r.install_status = 'installed' THEN
            -- Quantity change on an installed catalog part adjusts stock by
            -- the delta only; movement rows are never edited.
            v_delta := p_quantity - r.quantity;
            IF v_delta > 0 THEN
                v_out := api.stock_out(r.product_id, v_delta, 'work_order',
                                       'work_order_product', p_line,
                                       p_confirm_negative);
                UPDATE app.work_order_products
                   SET provisional_qty = provisional_qty
                       + (v_out->>'provisional_qty')::numeric
                 WHERE id = p_line;
            ELSIF v_delta < 0 THEN
                INSERT INTO app.stock_movements(product_id, movement_type,
                        quantity_delta, unit_cost, reference_type, reference_id, reason)
                VALUES (r.product_id, 'reversal', -v_delta, r.unit_cost,
                        'work_order_product', p_line, 'line quantity reduced');
                UPDATE app.work_order_products
                   SET provisional_qty = GREATEST(provisional_qty + v_delta, 0)
                 WHERE id = p_line;
                v_out := jsonb_build_object('balance_after',
                                            api.stock_balance(r.product_id));
            END IF;
        ELSIF v_status = 'installed' THEN
            v_out := api.stock_out(r.product_id, p_quantity, 'work_order',
                                   'work_order_product', p_line, p_confirm_negative);
            v_cost := COALESCE(p_unit_cost, (v_out->>'unit_cost')::numeric);
            UPDATE app.work_order_products
               SET provisional_qty = (v_out->>'provisional_qty')::numeric
             WHERE id = p_line;
        END IF;
    END IF;

    UPDATE app.work_order_products
       SET description = v_name, quantity = p_quantity, unit_price = p_unit_price,
           unit_cost = v_cost, install_status = v_status,
           installed_at = CASE WHEN v_status = 'installed'
                               THEN COALESCE(installed_at, now()) END
     WHERE id = p_line;
    PERFORM api.log_event('work_order.product_updated','work_order',r.work_order_id,
        jsonb_build_object('line_id',p_line,'old',v_old,
                           'new',jsonb_build_object('description',v_name,
                               'quantity',p_quantity,'unit_price',p_unit_price,
                               'unit_cost',v_cost,'install_status',v_status)) || v_out);
    RETURN jsonb_build_object('id',p_line,'description',v_name,'name',v_name,
                              'quantity',p_quantity,'unit_price',p_unit_price,
                              'unit_cost',v_cost,'install_status',v_status) || v_out;
END $$;

-- ---------- 7. edit a service line (NULL worker/fee = clear them) ----------
CREATE OR REPLACE FUNCTION api.update_work_order_service(p_line uuid,
    p_description text, p_quantity numeric, p_customer_price numeric,
    p_worker uuid DEFAULT NULL, p_worker_fee numeric DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE r record; v_old jsonb; v_old_total numeric; v_new_total numeric;
BEGIN
    SELECT * INTO r FROM app.work_order_services WHERE id = p_line FOR UPDATE;
    IF r IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order service line'; END IF;
    PERFORM api.assert_work_order_editable(r.work_order_id);
    v_old := to_jsonb(r);
    IF NULLIF(btrim(p_description), '') IS NULL THEN
        RAISE EXCEPTION 'GM_LINE_NAME_REQUIRED: service needs a name';
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_customer_price IS NULL OR p_customer_price < 0
       OR (p_worker_fee IS NOT NULL AND p_worker_fee < 0) THEN
        RAISE EXCEPTION 'GM_PRICE: price/fee must be >= 0';
    END IF;

    -- Worker earnings follow the fee by delta entries, never by editing
    -- the original earning row.
    v_old_total := CASE WHEN r.worker_id IS NULL THEN 0
                        ELSE COALESCE(r.worker_fee,0) * r.quantity END;
    v_new_total := CASE WHEN p_worker IS NULL THEN 0
                        ELSE COALESCE(p_worker_fee,0) * p_quantity END;
    IF r.worker_id IS NOT NULL AND r.worker_id IS NOT DISTINCT FROM p_worker THEN
        IF v_new_total - v_old_total <> 0 THEN
            INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                            work_order_service_id, notes)
            VALUES (p_worker, 'service', v_new_total - v_old_total,
                    r.work_order_id, p_line, 'service fee correction');
        END IF;
    ELSE
        IF r.worker_id IS NOT NULL AND v_old_total <> 0 THEN
            INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                            work_order_service_id, notes)
            VALUES (r.worker_id, 'service', -v_old_total,
                    r.work_order_id, p_line, 'service fee correction');
        END IF;
        IF p_worker IS NOT NULL AND v_new_total <> 0 THEN
            INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                            work_order_service_id, notes)
            VALUES (p_worker, 'service', v_new_total,
                    r.work_order_id, p_line, 'service fee correction');
        END IF;
    END IF;

    UPDATE app.work_order_services
       SET description = p_description, quantity = p_quantity,
           customer_price = p_customer_price, worker_id = p_worker,
           worker_fee = p_worker_fee
     WHERE id = p_line;
    PERFORM api.log_event('work_order.service_updated','work_order',r.work_order_id,
        jsonb_build_object('line_id',p_line,'old',v_old,
                           'new',jsonb_build_object('description',p_description,
                               'quantity',p_quantity,'customer_price',p_customer_price,
                               'worker_id',p_worker,'worker_fee',p_worker_fee)));
    RETURN jsonb_build_object('id',p_line,'description',p_description,
                              'quantity',p_quantity,'customer_price',p_customer_price,
                              'worker_id',p_worker,'worker_fee',p_worker_fee);
END $$;

-- ---------- 8. delete a line (before approved invoice only) ----------
CREATE OR REPLACE FUNCTION api.delete_work_order_line(p_kind text, p_line uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE r record; s record; v_wo uuid;
BEGIN
    IF p_kind = 'product' THEN
        SELECT * INTO r FROM app.work_order_products WHERE id = p_line FOR UPDATE;
        IF r IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order product line'; END IF;
        v_wo := r.work_order_id;
        PERFORM api.assert_work_order_editable(v_wo);
        IF r.install_status = 'installed' AND r.product_id IS NOT NULL THEN
            INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta,
                    unit_cost, reference_type, reference_id, reason)
            VALUES (r.product_id, 'reversal', r.quantity, r.unit_cost,
                    'work_order_product', p_line, 'line deleted');
        END IF;
        DELETE FROM app.work_order_products WHERE id = p_line;
        PERFORM api.log_event('work_order.product_deleted','work_order',v_wo,
            jsonb_build_object('line_id',p_line,'old',to_jsonb(r)));
    ELSIF p_kind = 'service' THEN
        SELECT * INTO s FROM app.work_order_services WHERE id = p_line FOR UPDATE;
        IF s IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: work order service line'; END IF;
        v_wo := s.work_order_id;
        PERFORM api.assert_work_order_editable(v_wo);
        IF s.worker_id IS NOT NULL AND COALESCE(s.worker_fee,0) * s.quantity <> 0 THEN
            INSERT INTO app.worker_earnings(worker_id, kind, amount, work_order_id,
                                            work_order_service_id, notes)
            VALUES (s.worker_id, 'service', -s.worker_fee * s.quantity,
                    v_wo, p_line, 'service line deleted');
        END IF;
        DELETE FROM app.work_order_services WHERE id = p_line;
        PERFORM api.log_event('work_order.service_deleted','work_order',v_wo,
            jsonb_build_object('line_id',p_line,'old',to_jsonb(s)));
    ELSE
        RAISE EXCEPTION 'GM_LINE_KIND: % (product|service)', p_kind;
    END IF;
    RETURN jsonb_build_object('id',p_line,'kind',p_kind,'deleted',true);
END $$;

-- ---------- 9. invoice draft: free-name installed parts invoice too ----------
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

-- ---------- 10. job_card + waiting-parts view expose the line name ----------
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
                        to_jsonb(p) || jsonb_build_object(
                            'product_name', pr.name,
                            'name', COALESCE(p.description, pr.name))
                        ORDER BY p.created_at)
                    FROM app.work_order_products p
                    LEFT JOIN app.products pr ON pr.id = p.product_id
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
                to_jsonb(p) || jsonb_build_object(
                    'product_name', pr.name,
                    'name', COALESCE(p.description, pr.name))
                ORDER BY p.created_at)
            FROM app.work_order_products p
            LEFT JOIN app.products pr ON pr.id = p.product_id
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

-- product_name now falls back to the free-text description; description/name
-- appended at the end (CREATE OR REPLACE VIEW cannot reorder columns).
CREATE OR REPLACE VIEW ui.job_parts_waiting AS
SELECT p.id AS line_id, w.job_id, j.number AS job_number, j.year AS job_year,
       p.work_order_id, w.number AS work_order_number, w.year AS work_order_year,
       p.product_id, COALESCE(p.description, pr.name) AS product_name, pr.sku,
       p.quantity, p.unit_price, p.unit_cost, p.install_status, p.created_at,
       c.name AS customer_name, v.make, v.model, v.plate,
       p.description, COALESCE(p.description, pr.name) AS name
FROM app.work_order_products p
LEFT JOIN app.products pr ON pr.id = p.product_id
JOIN app.work_orders w ON w.id = p.work_order_id
LEFT JOIN app.jobs j ON j.id = w.job_id
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
WHERE p.install_status IN ('to_order','waiting_install')
ORDER BY p.created_at;

-- Service catalog for the UI picker (name-only / new / from-database modes).
CREATE OR REPLACE VIEW ui.services AS
SELECT id, name_ar, name_fr, default_price, description
FROM app.services WHERE deleted_at IS NULL ORDER BY name_ar;

GRANT SELECT ON ui.job_parts_waiting, ui.services TO garage_ui;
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

UPDATE app.settings SET schema_version = GREATEST(schema_version, 8) WHERE id = 1;

COMMIT;
