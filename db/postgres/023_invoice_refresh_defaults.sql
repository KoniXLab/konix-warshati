-- 023: invoice draft refresh + default customer/vehicle (dear, 19 Dec 2026).
--
-- Bug: create_invoice_draft snapshots invoice_items at creation; services
-- or parts added to the repair afterwards never reach the draft, so the
-- job card shows TTC 0 and approve fails GM_INVOICE_EMPTY even though the
-- repair has lines. Fix: refresh a draft's items from the CURRENT repair
-- (or sale) lines at approval time, at draft creation, and for every
-- existing stale draft when this migration applies. Draft totals fields
-- are set to the items sum (no TVA; TVA is computed at approval) so the
-- UI shows a non-zero draft before approval.
--
-- Also seed the undeletable defaults dear asked for: customer '<زبون>'
-- and its vehicle '<سيارة>', fixed well-known UUIDs, is_default flag,
-- guard trigger blocks delete / soft-delete / rename / un-defaulting.

BEGIN;

-- ---------- 1. draft refresh helper (internal, not for garage_ui) ----------
CREATE OR REPLACE FUNCTION app.refresh_invoice_draft(p_invoice uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE inv record; v_total numeric;
BEGIN
    SELECT * INTO inv FROM app.invoices WHERE id = p_invoice;
    IF inv IS NULL OR inv.status <> 'draft' THEN RETURN; END IF;
    IF inv.work_order_id IS NOT NULL THEN
        DELETE FROM app.invoice_items WHERE invoice_id = p_invoice;
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT p_invoice, 'service', description, quantity, customer_price,
               round(quantity * customer_price, 2)
          FROM app.work_order_services WHERE work_order_id = inv.work_order_id;
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT p_invoice, 'goods', COALESCE(w.description, p.name), w.quantity, w.unit_price,
               round(w.quantity * w.unit_price, 2)
          FROM app.work_order_products w
          LEFT JOIN app.products p ON p.id = w.product_id
         WHERE w.work_order_id = inv.work_order_id AND w.install_status = 'installed';
    ELSIF inv.sale_id IS NOT NULL THEN
        DELETE FROM app.invoice_items WHERE invoice_id = p_invoice;
        INSERT INTO app.invoice_items(invoice_id, kind, description, quantity, unit_price_ht, line_ht)
        SELECT p_invoice, 'goods', p.name, s.quantity, s.unit_price,
               round(s.quantity * s.unit_price, 2)
          FROM app.sale_items s JOIN app.products p ON p.id = s.product_id
         WHERE s.sale_id = inv.sale_id;
    ELSE
        RETURN;  -- credit-note draft etc.: items are not derived, leave them
    END IF;
    SELECT COALESCE(sum(line_ht), 0) INTO v_total
      FROM app.invoice_items WHERE invoice_id = p_invoice;
    UPDATE app.invoices
       SET total_ht = v_total, total_ttc = v_total,
           tva_services_amount = 0, tva_goods_amount = 0
     WHERE id = p_invoice;
END $$;
REVOKE EXECUTE ON FUNCTION app.refresh_invoice_draft(uuid) FROM PUBLIC, garage_ui;

-- ---------- 2. approve_invoice: refresh first, then 009 totals logic ----------
CREATE OR REPLACE FUNCTION api.approve_invoice(p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE inv record; s record; v_number bigint; v_year int := extract(year FROM now())::int;
        v_ht_s numeric; v_ht_g numeric; v_tva_s numeric := 0; v_tva_g numeric := 0;
        v_items int;
BEGIN
    SELECT * INTO inv FROM app.invoices WHERE id=p_id FOR UPDATE;
    IF inv IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: invoice'; END IF;
    IF inv.status <> 'draft' THEN RAISE EXCEPTION 'GM_INVOICE_LOCKED: already %', inv.status; END IF;
    -- Lines added to the repair/sale after the draft was created (or
    -- edited since) must be what gets approved.
    PERFORM app.refresh_invoice_draft(p_id);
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
GRANT EXECUTE ON FUNCTION api.approve_invoice(uuid) TO garage_ui;

-- ---------- 3. create_invoice_draft: 009 body + totals via refresh ----------
CREATE OR REPLACE FUNCTION api.create_invoice_draft(p_customer uuid,
    p_work_order uuid DEFAULT NULL, p_sale uuid DEFAULT NULL, p_with_tva boolean DEFAULT false)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_id uuid;
BEGIN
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
    -- Snapshot current lines AND set draft totals (009 left totals at 0,
    -- so even a draft created after the lines displayed TTC 0).
    PERFORM app.refresh_invoice_draft(v_id);
    PERFORM api.log_event('invoice.draft_created','invoice',v_id,
        jsonb_build_object('with_tva',p_with_tva,'work_order_id',p_work_order,'sale_id',p_sale));
    RETURN v_id;
END $$;
GRANT EXECUTE ON FUNCTION api.create_invoice_draft(uuid, uuid, uuid, boolean) TO garage_ui;

-- ---------- 4. repair every existing stale draft now ----------
DO $$
DECLARE r record;
BEGIN
    FOR r IN SELECT id FROM app.invoices WHERE status = 'draft' LOOP
        PERFORM app.refresh_invoice_draft(r.id);
    END LOOP;
END $$;

-- ---------- 5. default customer '<زبون>' + vehicle '<سيارة>' ----------
ALTER TABLE app.customers
    ADD COLUMN IF NOT EXISTS is_default boolean NOT NULL DEFAULT false;
ALTER TABLE app.vehicles
    ADD COLUMN IF NOT EXISTS is_default boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX IF NOT EXISTS customers_one_default_idx
    ON app.customers(is_default) WHERE is_default;
CREATE UNIQUE INDEX IF NOT EXISTS vehicles_one_default_idx
    ON app.vehicles(is_default) WHERE is_default;

-- Fixed well-known UUIDs so UI/other code can recognise the defaults.
INSERT INTO app.customers(id, name, customer_type, is_default)
VALUES ('00000000-0000-4000-8000-000000000001', '<زبون>', 'walk_in', true)
ON CONFLICT (id) DO UPDATE
   SET name = '<زبون>', is_default = true, deleted_at = NULL;
INSERT INTO app.vehicles(id, customer_id, make, model, plate, is_default)
VALUES ('00000000-0000-4000-8000-000000000002',
        '00000000-0000-4000-8000-000000000001', '<سيارة>', '', '—', true)
ON CONFLICT (id) DO UPDATE
   SET customer_id = '00000000-0000-4000-8000-000000000001',
       make = '<سيارة>', is_default = true, deleted_at = NULL;

-- Guard: defaults cannot be deleted, soft-deleted, renamed or
-- un-defaulted (name kept recognisable per dear's default option);
-- other fields (phone, notes, plate...) stay editable. Covers the
-- upsert functions and any direct write. The seed above runs before
-- the trigger exists; on re-apply it changes nothing protected.
CREATE OR REPLACE FUNCTION app.guard_default_rows() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NOT OLD.is_default THEN
        RETURN COALESCE(NEW, OLD);
    END IF;
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'GM_DEFAULT_PROTECTED: default % cannot be deleted', TG_TABLE_NAME;
    END IF;
    IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
        RAISE EXCEPTION 'GM_DEFAULT_PROTECTED: default % cannot be deleted', TG_TABLE_NAME;
    END IF;
    IF NOT NEW.is_default THEN
        RAISE EXCEPTION 'GM_DEFAULT_PROTECTED: default % cannot lose its default flag', TG_TABLE_NAME;
    END IF;
    -- jsonb field access: NEW.make would not resolve on customers rows
    IF TG_TABLE_NAME = 'customers'
       AND (to_jsonb(NEW)->>'name') IS DISTINCT FROM (to_jsonb(OLD)->>'name') THEN
        RAISE EXCEPTION 'GM_DEFAULT_PROTECTED: default customer cannot be renamed';
    END IF;
    IF TG_TABLE_NAME = 'vehicles'
       AND ((to_jsonb(NEW)->>'make') IS DISTINCT FROM (to_jsonb(OLD)->>'make')
         OR (to_jsonb(NEW)->>'customer_id') IS DISTINCT FROM (to_jsonb(OLD)->>'customer_id')) THEN
        RAISE EXCEPTION 'GM_DEFAULT_PROTECTED: default vehicle cannot be renamed or moved';
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS customers_guard_default ON app.customers;
CREATE TRIGGER customers_guard_default
    BEFORE UPDATE OR DELETE ON app.customers
    FOR EACH ROW EXECUTE FUNCTION app.guard_default_rows();
DROP TRIGGER IF EXISTS vehicles_guard_default ON app.vehicles;
CREATE TRIGGER vehicles_guard_default
    BEFORE UPDATE OR DELETE ON app.vehicles
    FOR EACH ROW EXECUTE FUNCTION app.guard_default_rows();

-- ---------- 6. expose is_default in the list views (appended last) ----------
CREATE OR REPLACE VIEW ui.customer_balances AS
SELECT c.id, c.name, c.phone,
       COALESCE((SELECT sum(b.remaining) FROM ui.invoice_balances b
                  JOIN app.invoices i ON i.id = b.id
                  WHERE b.customer_id = c.id AND b.status = 'approved'
                    AND i.corrects_invoice_id IS NULL), 0) AS debt,
       c.customer_type, c.email, c.photo_path, c.is_default
FROM app.customers c WHERE c.deleted_at IS NULL;

CREATE OR REPLACE VIEW ui.vehicles AS
SELECT v.id, v.customer_id, c.name AS customer_name, c.phone AS customer_phone,
       v.make, v.model, v.year, v.plate,
       c.customer_type, v.vin, v.color, v.engine, v.is_default
FROM app.vehicles v JOIN app.customers c ON c.id = v.customer_id
WHERE v.deleted_at IS NULL;

GRANT SELECT ON ui.customer_balances, ui.vehicles TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 23)
WHERE id = 1;

COMMIT;
