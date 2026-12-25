-- 017: job card always reachable + invoice open/close freely
-- (dear, 19 Dec 2026).
--  * Ongoing repair cards lost their «بطاقة المهمة» button because
--    ui.current_repairs exposed w.job_id as-is and it can be NULL:
--    api.start_repair / api.create_appointment always set it through
--    ensure_job, but rows inserted directly (dev seed, imports, old
--    data predating 007 backfill on an already-migrated DB) bypass
--    them. Fix in three layers: backfill every NULL now, a trigger
--    fills job_id on any future insert/update that leaves it NULL,
--    and the ui views COALESCE the appointment's card as a fallback.
--  * api.reopen_invoice: an approved invoice with no allocated
--    payments goes back to draft (number/year/issued_at cleared, so
--    re-approval takes a fresh number from the sequence and can never
--    duplicate; the old number is simply skipped). With payments it
--    raises GM_INVOICE_HAS_PAYMENTS. Delivery is then blocked again
--    by the 016 guard until re-approval. The invoice guard trigger
--    learns this one extra transition, with the same no-payments
--    condition, so direct updates cannot bypass it.

BEGIN;

-- ---------- 1. backfill NULL job_id (appointment first, then repair) ----------
DO $$
DECLARE r record; v_job uuid;
BEGIN
    FOR r IN SELECT * FROM app.appointments WHERE job_id IS NULL
             ORDER BY created_at LOOP
        v_job := api.ensure_job(r.customer_id, r.vehicle_id, r.reason, NULL);
        UPDATE app.appointments SET job_id = v_job WHERE id = r.id;
        UPDATE app.work_orders SET job_id = v_job
         WHERE appointment_id = r.id AND job_id IS NULL;
    END LOOP;
    FOR r IN SELECT * FROM app.work_orders WHERE job_id IS NULL
             ORDER BY created_at LOOP
        -- Reuse the appointment's card when there is one.
        SELECT job_id INTO v_job FROM app.appointments
         WHERE id = r.appointment_id;
        IF v_job IS NULL THEN
            v_job := api.ensure_job(r.customer_id, r.vehicle_id, r.notes, NULL);
        END IF;
        UPDATE app.work_orders SET job_id = v_job WHERE id = r.id;
    END LOOP;
END $$;

-- ---------- 2. never NULL again: fill on insert/update ----------
CREATE OR REPLACE FUNCTION app.fill_job_id() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = app, api, public AS $$
DECLARE v_job uuid;
BEGIN
    IF NEW.job_id IS NOT NULL THEN
        RETURN NEW;
    END IF;
    IF TG_TABLE_NAME = 'work_orders' THEN
        SELECT job_id INTO v_job FROM app.appointments
         WHERE id = NEW.appointment_id;
        NEW.job_id := COALESCE(v_job,
            api.ensure_job(NEW.customer_id, NEW.vehicle_id, NEW.notes, NULL));
    ELSE  -- appointments
        SELECT job_id INTO v_job FROM app.work_orders
         WHERE id = NEW.work_order_id;
        NEW.job_id := COALESCE(v_job,
            api.ensure_job(NEW.customer_id, NEW.vehicle_id, NEW.reason, NULL));
    END IF;
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS work_orders_fill_job ON app.work_orders;
DROP TRIGGER IF EXISTS appointments_fill_job ON app.appointments;
CREATE TRIGGER work_orders_fill_job
    BEFORE INSERT OR UPDATE OF job_id ON app.work_orders
    FOR EACH ROW EXECUTE FUNCTION app.fill_job_id();
CREATE TRIGGER appointments_fill_job
    BEFORE INSERT OR UPDATE OF job_id ON app.appointments
    FOR EACH ROW EXECUTE FUNCTION app.fill_job_id();

-- ---------- 3. ui views: job_id always usable ----------
-- Same columns in the same order as 009; only the job_id expression
-- gains the appointment fallback.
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
       COALESCE(w.job_id, a.job_id) AS job_id, c.customer_type, c.email AS customer_email,
       v.color, v.vin, v.year AS vehicle_year,
       w.customer_id, w.vehicle_id
FROM app.work_orders w
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
LEFT JOIN app.appointments a ON a.id = w.appointment_id
WHERE w.status IN ('open','in_repair','waiting_part','ready');

CREATE OR REPLACE VIEW ui.scheduled_repairs AS
SELECT a.id, a.starts_at, a.duration_minutes, a.reason, a.priority, a.status,
       a.queue_position,
       (SELECT count(*) FROM app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       c.name AS customer_name, c.phone AS customer_phone, v.make, v.model, v.plate,
       COALESCE(a.job_id, w.job_id) AS job_id, c.customer_type, v.color,
       a.customer_id, a.vehicle_id
FROM app.appointments a
JOIN app.customers c ON c.id = a.customer_id
JOIN app.vehicles v ON v.id = a.vehicle_id
LEFT JOIN app.work_orders w ON w.id = a.work_order_id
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
       COALESCE(w.job_id, a.job_id) AS job_id, c.customer_type, c.email AS customer_email,
       v.color, v.vin, v.year AS vehicle_year,
       w.customer_id, w.vehicle_id
FROM app.work_orders w
JOIN app.customers c ON c.id = w.customer_id
JOIN app.vehicles v ON v.id = w.vehicle_id
LEFT JOIN app.appointments a ON a.id = w.appointment_id
WHERE w.status = 'delivered' AND w.delivered_at::date = CURRENT_DATE
ORDER BY w.delivered_at DESC;

GRANT SELECT ON ui.current_repairs, ui.scheduled_repairs,
    ui.repairs_delivered_today, ui.repairs_done, ui.repairs_ongoing,
    ui.repairs_today_scheduled, ui.repairs_scheduled_today TO garage_ui;

-- ---------- 4. invoice guard: approved -> draft when unpaid ----------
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
            DELETE FROM app.invoice_items WHERE invoice_id = OLD.id;
            RETURN OLD;
        END IF;
        IF OLD.status = 'draft' THEN
            RETURN NEW;
        END IF;
        IF OLD.status = 'approved' AND NEW.status = 'credited'
           AND (to_jsonb(NEW) - 'status') = (to_jsonb(OLD) - 'status') THEN
            RETURN NEW;  -- status only: credit note issued
        END IF;
        IF OLD.status = 'approved' AND NEW.status = 'draft'
           AND OLD.corrects_invoice_id IS NULL
           AND NOT EXISTS (SELECT 1 FROM app.customer_payment_allocations
                            WHERE invoice_id = OLD.id)
           AND NOT EXISTS (SELECT 1 FROM app.invoices
                            WHERE corrects_invoice_id = OLD.id) THEN
            RETURN NEW;  -- reopened for review/editing, nothing paid yet
        END IF;
        RAISE EXCEPTION 'GM_INVOICE_LOCKED: approved invoice cannot be modified';
    ELSE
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

-- ---------- 5. reopen_invoice: open/close freely until paid ----------
CREATE OR REPLACE FUNCTION api.reopen_invoice(p_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE inv record;
BEGIN
    SELECT * INTO inv FROM app.invoices WHERE id = p_invoice_id FOR UPDATE;
    IF inv IS NULL THEN RAISE EXCEPTION 'GM_NOT_FOUND: invoice'; END IF;
    IF inv.status = 'draft' THEN
        RETURN jsonb_build_object('id', inv.id, 'status', 'draft',
                                  'number', inv.number, 'year', inv.year);
    END IF;
    IF inv.status <> 'approved' OR inv.corrects_invoice_id IS NOT NULL THEN
        RAISE EXCEPTION 'GM_INVOICE_LOCKED: a % invoice cannot be reopened',
            inv.status;
    END IF;
    IF EXISTS (SELECT 1 FROM app.customer_payment_allocations
                WHERE invoice_id = p_invoice_id) THEN
        RAISE EXCEPTION 'GM_INVOICE_HAS_PAYMENTS: invoice has allocated '
                        'payments and cannot be reopened';
    END IF;
    IF EXISTS (SELECT 1 FROM app.invoices
                WHERE corrects_invoice_id = p_invoice_id) THEN
        RAISE EXCEPTION 'GM_INVOICE_LOCKED: a credit note exists for this invoice';
    END IF;
    -- Back to draft: number/year/issued_at cleared so re-approval takes
    -- a fresh sequence number (never a duplicate), totals reset until
    -- the next approval recomputes them from the items.
    UPDATE app.invoices SET status = 'draft', number = NULL, year = NULL,
        issued_at = NULL, tva_services_rate = NULL, tva_goods_rate = NULL,
        total_ht = 0, tva_services_amount = 0, tva_goods_amount = 0,
        total_ttc = 0
     WHERE id = p_invoice_id;
    UPDATE app.invoice_items SET tva_rate = 0, line_tva = 0
     WHERE invoice_id = p_invoice_id;
    PERFORM api.log_event('invoice.reopened','invoice',p_invoice_id,
        jsonb_build_object('previous_number',inv.number,
                           'previous_year',inv.year,
                           'previous_total_ttc',inv.total_ttc));
    RETURN jsonb_build_object('id', p_invoice_id, 'status', 'draft',
                              'previous_number', inv.number,
                              'previous_year', inv.year);
END $$;

GRANT EXECUTE ON FUNCTION api.reopen_invoice(uuid) TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 17) WHERE id = 1;

COMMIT;
