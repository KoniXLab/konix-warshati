-- 024: version column on every app table + editable purchase/sale invoices
-- (dear, 20 Dec 2026).
--
-- version: bigint epoch MICROseconds of last row change, maintained by a
-- shared BEFORE INSERT OR UPDATE trigger on every table in schema app.
-- Existing rows backfilled with apply-time epoch microseconds. Restore
-- inserts get a fresh version from the trigger (values in the dump are
-- overwritten), which is correct: the row changed at restore time.
--
-- update_purchase / update_sale replace items, reverse old stock with
-- 'reversal' movements, apply new stock exactly like record_*.
-- Purchase edit allowed even if supplier payments exist (warning flag in
-- result; payments untouched). Sale edit blocked when an approved invoice
-- exists (GM_SALE_INVOICED: reopen the invoice first); a draft invoice is
-- refreshed after the edit. Provisional-cost coverage from the original
-- purchase is not unwound on edit (reprice runs for new items only).

BEGIN;

-- ---------- 1. version columns + touch trigger on every app table ----------
CREATE OR REPLACE FUNCTION app.touch_version()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.version := (extract(epoch FROM clock_timestamp()) * 1000000)::bigint;
    RETURN NEW;
END $$;

-- Backfill UPDATEs must not trip guard triggers on existing installs:
-- append-only tables (appointment_history, domain_events,
-- stock_movements, *_payments, worker_monthly_statements) raise
-- GM_APPEND_ONLY on any UPDATE, and approved invoices raise
-- GM_INVOICE_LOCKED. session_replication_role = replica disables user
-- triggers (and FK checks) for this transaction only; the backfill
-- touches nothing but the new version column, so that is safe.
-- Migrations run as garage_owner, the initdb superuser, and restore
-- already uses the same mechanism. SET LOCAL dies with the
-- transaction, so a failed apply rolls back cleanly and the fixed
-- file simply reruns on next start.
DO $$
DECLARE t record;
BEGIN
    PERFORM set_config('session_replication_role', 'replica', true);
    FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'app' LOOP
        EXECUTE format('ALTER TABLE app.%I ADD COLUMN IF NOT EXISTS version bigint',
                       t.tablename);
        EXECUTE format(
            'UPDATE app.%I SET version = '
            '(extract(epoch FROM clock_timestamp()) * 1000000)::bigint '
            'WHERE version IS NULL', t.tablename);
        EXECUTE format('DROP TRIGGER IF EXISTS zz_touch_version ON app.%I',
                       t.tablename);
        EXECUTE format(
            'CREATE TRIGGER zz_touch_version BEFORE INSERT OR UPDATE ON app.%I '
            'FOR EACH ROW EXECUTE FUNCTION app.touch_version()', t.tablename);
    END LOOP;
    PERFORM set_config('session_replication_role', 'origin', true);
END $$;

-- sales gains notes so update_sale can store them (purchases already has)
ALTER TABLE app.sales ADD COLUMN IF NOT EXISTS notes text;

-- ---------- 2. editable purchase invoice ----------
CREATE OR REPLACE FUNCTION api.update_purchase(p_id uuid, p_supplier uuid,
    p_items jsonb, p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE pur record; it jsonb; v_total numeric := 0; v_paid numeric;
BEGIN
    SELECT * INTO pur FROM app.purchases WHERE id = p_id FOR UPDATE;
    IF pur IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: purchase'; END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'GM_ITEMS_EMPTY: purchase needs at least one item';
    END IF;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        IF (it->>'quantity') IS NULL OR (it->>'quantity')::numeric <= 0 THEN
            RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
        END IF;
        IF (it->>'unit_cost') IS NULL OR (it->>'unit_cost')::numeric < 0 THEN
            RAISE EXCEPTION 'GM_PRICE: unit_cost required and >= 0';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM app.products
                        WHERE id = (it->>'product_id')::uuid) THEN
            RAISE EXCEPTION 'GM_NOT_FOUND: product';
        END IF;
    END LOOP;
    -- reverse old stock, then replace items
    INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta,
                                    unit_cost, reference_type, reference_id, reason)
    SELECT product_id, 'reversal', -quantity, unit_cost, 'purchase', p_id,
           'purchase edited'
      FROM app.purchase_items WHERE purchase_id = p_id;
    DELETE FROM app.purchase_items WHERE purchase_id = p_id;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        INSERT INTO app.purchase_items(purchase_id, product_id, quantity, unit_cost)
        VALUES (p_id, (it->>'product_id')::uuid, (it->>'quantity')::numeric,
                (it->>'unit_cost')::numeric);
        INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta,
                                        unit_cost, reference_type, reference_id)
        VALUES ((it->>'product_id')::uuid, 'purchase', (it->>'quantity')::numeric,
                (it->>'unit_cost')::numeric, 'purchase', p_id);
        UPDATE app.products SET last_purchase_price = (it->>'unit_cost')::numeric,
            sale_price = CASE WHEN it ? 'sale_price' AND (it->>'sale_price') IS NOT NULL
                              THEN (it->>'sale_price')::numeric ELSE sale_price END,
            updated_at = now()
        WHERE id = (it->>'product_id')::uuid;
        PERFORM api.reprice_provisional((it->>'product_id')::uuid,
            (it->>'quantity')::numeric, (it->>'unit_cost')::numeric);
        v_total := v_total + (it->>'quantity')::numeric * (it->>'unit_cost')::numeric;
    END LOOP;
    UPDATE app.purchases
       SET supplier_id = COALESCE(p_supplier, supplier_id),
           notes = p_notes, total = v_total
     WHERE id = p_id;
    SELECT COALESCE(sum(amount), 0) INTO v_paid
      FROM app.supplier_payments WHERE purchase_id = p_id;
    PERFORM api.log_event('purchase.updated', 'purchase', p_id,
        jsonb_build_object('number', pur.number, 'old_total', pur.total,
                           'total', v_total, 'items', p_items));
    RETURN jsonb_build_object('id', p_id, 'number', pur.number, 'total', v_total,
        'paid', v_paid, 'warning', CASE WHEN v_paid > 0
            THEN 'supplier payments exist; totals changed, payments untouched'
            END);
END $$;

-- ---------- 3. editable direct-sale invoice ----------
CREATE OR REPLACE FUNCTION api.update_sale(p_id uuid, p_customer uuid,
    p_items jsonb, p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE sal record; it jsonb; v_total numeric := 0; v_item uuid;
        v_out jsonb; v_price numeric; v_draft uuid;
BEGIN
    SELECT * INTO sal FROM app.sales WHERE id = p_id FOR UPDATE;
    IF sal IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: sale'; END IF;
    IF EXISTS (SELECT 1 FROM app.invoices WHERE sale_id = p_id
                AND status = 'approved' AND corrects_invoice_id IS NULL) THEN
        RAISE EXCEPTION 'GM_SALE_INVOICED: sale has an approved invoice; '
                        'reopen the invoice before editing the sale';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
       OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'GM_ITEMS_EMPTY: sale needs at least one item';
    END IF;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        IF (it->>'quantity') IS NULL OR (it->>'quantity')::numeric <= 0 THEN
            RAISE EXCEPTION 'GM_QUANTITY: quantity must be > 0';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM app.products
                        WHERE id = (it->>'product_id')::uuid) THEN
            RAISE EXCEPTION 'GM_NOT_FOUND: product';
        END IF;
    END LOOP;
    INSERT INTO app.stock_movements(product_id, movement_type, quantity_delta,
                                    unit_cost, reference_type, reference_id, reason)
    SELECT product_id, 'reversal', quantity, unit_cost, 'sale', p_id,
           'sale edited'
      FROM app.sale_items WHERE sale_id = p_id;
    DELETE FROM app.sale_items WHERE sale_id = p_id;
    FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
        SELECT COALESCE((it->>'unit_price')::numeric, sale_price) INTO v_price
          FROM app.products WHERE id = (it->>'product_id')::uuid;
        INSERT INTO app.sale_items(sale_id, product_id, quantity, unit_price, unit_cost)
        VALUES (p_id, (it->>'product_id')::uuid, (it->>'quantity')::numeric,
                v_price, 0)
        RETURNING id INTO v_item;
        -- confirm_negative = true: an edit must not strand the sale half-done
        v_out := api.stock_out((it->>'product_id')::uuid,
                     (it->>'quantity')::numeric, 'sale', 'sale_item', v_item, true);
        UPDATE app.sale_items SET unit_cost = (v_out->>'unit_cost')::numeric,
               provisional_qty = (v_out->>'provisional_qty')::numeric
         WHERE id = v_item;
        v_total := v_total + (it->>'quantity')::numeric * v_price;
    END LOOP;
    UPDATE app.sales SET customer_id = p_customer, notes = p_notes,
           total = v_total
     WHERE id = p_id;
    SELECT id INTO v_draft FROM app.invoices
     WHERE sale_id = p_id AND status = 'draft' AND corrects_invoice_id IS NULL
     LIMIT 1;
    IF v_draft IS NOT NULL THEN
        PERFORM app.refresh_invoice_draft(v_draft);
    END IF;
    PERFORM api.log_event('sale.updated', 'sale', p_id,
        jsonb_build_object('number', sal.number, 'old_total', sal.total,
                           'total', v_total, 'items', p_items));
    RETURN jsonb_build_object('id', p_id, 'number', sal.number, 'total', v_total);
END $$;

GRANT EXECUTE ON FUNCTION api.update_purchase(uuid, uuid, jsonb, text),
    api.update_sale(uuid, uuid, jsonb, text) TO garage_ui;

-- ---------- 4. sale items view (mirror of ui.purchase_items, 020) ----------
CREATE OR REPLACE VIEW ui.sale_items AS
SELECT i.id, i.sale_id, i.product_id,
       p.name AS product_name, p.name, p.sku,
       i.quantity, i.unit_price,
       (i.quantity * i.unit_price)::numeric(14,2) AS line_total,
       i.created_at
FROM app.sale_items i
JOIN app.products p ON p.id = i.product_id
ORDER BY i.created_at, i.id;

GRANT SELECT ON ui.sale_items TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 24)
WHERE id = 1;

COMMIT;
