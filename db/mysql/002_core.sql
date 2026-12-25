-- Garage Manager — core internal operations: events, numbering, guards (migration 002)
-- Port of db/postgres/002_core.sql.
-- Conventions: value-returning PL/pgSQL functions become procedures with an
-- OUT parameter (p_result / p_id / p_number), except read-only helpers that
-- views need (stock_balance, product_cost), which stay stored functions.
-- Every top-level procedure wraps its work in a transaction and rolls back
-- on error, mirroring the PostgreSQL exception behaviour. Internal helpers
-- (log_event, next_number, stock_out, reprice_provisional) never commit:
-- call one top-level procedure per operation, not inside your own transaction
-- (START TRANSACTION would implicitly commit earlier work).

USE garage_api;

DELIMITER $$

-- Append an event with a hash chain. Called inside every procedure.
-- Serialization: locking the settings row FOR UPDATE holds until the caller's
-- COMMIT, replacing pg_advisory_xact_lock. pg_notify has no MySQL equivalent:
-- the UI must poll garage_ui.audit_trail (or MAX(seq)) instead — see README.
DROP PROCEDURE IF EXISTS garage_api.log_event$$
CREATE PROCEDURE garage_api.log_event(
    IN p_type VARCHAR(64), IN p_entity VARCHAR(64), IN p_id CHAR(36),
    IN p_payload JSON, OUT p_seq BIGINT)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_prev CHAR(64);
    DECLARE v_hash CHAR(64);
    DECLARE v_lock INT;
    SELECT id INTO v_lock FROM garage_app.settings WHERE id = 1 FOR UPDATE;
    SELECT hash INTO v_prev FROM garage_app.domain_events
     ORDER BY seq DESC LIMIT 1 FOR UPDATE;
    SET v_prev = COALESCE(v_prev, REPEAT('0', 64));
    SET v_hash = SHA2(CONCAT(v_prev, '|', p_type, '|', p_entity, '|',
                             COALESCE(p_id, ''), '|',
                             CAST(COALESCE(p_payload, CAST('{}' AS JSON)) AS CHAR)), 256);
    INSERT INTO garage_app.domain_events(event_type, entity_type, entity_id, payload, prev_hash, hash)
    VALUES (p_type, p_entity, p_id,
            COALESCE(p_payload, CAST('{}' AS JSON)), v_prev, v_hash);
    SET p_seq = LAST_INSERT_ID();
END$$

DROP PROCEDURE IF EXISTS garage_api.next_number$$
CREATE PROCEDURE garage_api.next_number(
    IN p_series VARCHAR(64), IN p_year INT, OUT p_number BIGINT)
    MODIFIES SQL DATA
BEGIN
    -- LAST_INSERT_ID(expr) idiom: atomic increment, no read-back race.
    INSERT INTO garage_app.number_sequences(series, year, last_number)
    VALUES (p_series, p_year, LAST_INSERT_ID(1))
    ON DUPLICATE KEY UPDATE last_number = LAST_INSERT_ID(last_number + 1);
    SET p_number = LAST_INSERT_ID();
END$$

DROP FUNCTION IF EXISTS garage_api.stock_balance$$
CREATE FUNCTION garage_api.stock_balance(p_product CHAR(36))
    RETURNS DECIMAL(12,3) NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v DECIMAL(12,3);
    SELECT COALESCE(SUM(quantity_delta), 0) INTO v
      FROM garage_app.stock_movements WHERE product_id = p_product;
    RETURN v;
END$$

DROP FUNCTION IF EXISTS garage_api.product_cost$$
CREATE FUNCTION garage_api.product_cost(p_product CHAR(36))
    RETURNS DECIMAL(14,2) NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v DECIMAL(14,2);
    SELECT COALESCE(last_purchase_price, default_purchase_price) INTO v
      FROM garage_app.products WHERE id = p_product;
    RETURN v;
END$$

-- ---------- guard triggers: append-only and frozen records ----------
-- MySQL allows one event per trigger, so UPDATE and DELETE get separate
-- triggers (18 total where PostgreSQL had 9). Triggers live in garage_app,
-- the database of their table.
DROP TRIGGER IF EXISTS garage_app.stock_movements_append_only_upd$$
CREATE TRIGGER garage_app.stock_movements_append_only_upd
    BEFORE UPDATE ON garage_app.stock_movements FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: stock_movements is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.stock_movements_append_only_del$$
CREATE TRIGGER garage_app.stock_movements_append_only_del
    BEFORE DELETE ON garage_app.stock_movements FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: stock_movements is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.domain_events_append_only_upd$$
CREATE TRIGGER garage_app.domain_events_append_only_upd
    BEFORE UPDATE ON garage_app.domain_events FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: domain_events is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.domain_events_append_only_del$$
CREATE TRIGGER garage_app.domain_events_append_only_del
    BEFORE DELETE ON garage_app.domain_events FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: domain_events is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.customer_payments_append_only_upd$$
CREATE TRIGGER garage_app.customer_payments_append_only_upd
    BEFORE UPDATE ON garage_app.customer_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: customer_payments is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.customer_payments_append_only_del$$
CREATE TRIGGER garage_app.customer_payments_append_only_del
    BEFORE DELETE ON garage_app.customer_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: customer_payments is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.supplier_payments_append_only_upd$$
CREATE TRIGGER garage_app.supplier_payments_append_only_upd
    BEFORE UPDATE ON garage_app.supplier_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: supplier_payments is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.supplier_payments_append_only_del$$
CREATE TRIGGER garage_app.supplier_payments_append_only_del
    BEFORE DELETE ON garage_app.supplier_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: supplier_payments is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.worker_payments_append_only_upd$$
CREATE TRIGGER garage_app.worker_payments_append_only_upd
    BEFORE UPDATE ON garage_app.worker_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: worker_payments is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.worker_payments_append_only_del$$
CREATE TRIGGER garage_app.worker_payments_append_only_del
    BEFORE DELETE ON garage_app.worker_payments FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: worker_payments is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.worker_statements_frozen_upd$$
CREATE TRIGGER garage_app.worker_statements_frozen_upd
    BEFORE UPDATE ON garage_app.worker_monthly_statements FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: worker_monthly_statements is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.worker_statements_frozen_del$$
CREATE TRIGGER garage_app.worker_statements_frozen_del
    BEFORE DELETE ON garage_app.worker_monthly_statements FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: worker_monthly_statements is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.appointment_history_append_only_upd$$
CREATE TRIGGER garage_app.appointment_history_append_only_upd
    BEFORE UPDATE ON garage_app.appointment_history FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: appointment_history is append-only; correct by reversal';
END$$
DROP TRIGGER IF EXISTS garage_app.appointment_history_append_only_del$$
CREATE TRIGGER garage_app.appointment_history_append_only_del
    BEFORE DELETE ON garage_app.appointment_history FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_APPEND_ONLY: appointment_history is append-only; correct by reversal';
END$$

DROP TRIGGER IF EXISTS garage_app.invoices_guard_upd$$
CREATE TRIGGER garage_app.invoices_guard_upd
    BEFORE UPDATE ON garage_app.invoices FOR EACH ROW
BEGIN
    IF OLD.status <> 'draft' AND NEW.status = OLD.status THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_INVOICE_LOCKED: approved invoice cannot be modified';
    END IF;
    IF OLD.status <> 'draft' AND NEW.status <> 'credited' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_INVOICE_LOCKED: approved invoice can only be credited';
    END IF;
END$$
-- PostgreSQL silently cancelled every invoice DELETE (RETURN NEW is NULL in a
-- delete trigger). MySQL has no such trick, so deletion signals explicitly:
-- stricter and clearer, same protective effect.
DROP TRIGGER IF EXISTS garage_app.invoices_guard_del$$
CREATE TRIGGER garage_app.invoices_guard_del
    BEFORE DELETE ON garage_app.invoices FOR EACH ROW
BEGIN
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'GM_INVOICE_LOCKED: invoices cannot be deleted; use a credit note';
END$$

DROP TRIGGER IF EXISTS garage_app.invoice_items_guard_upd$$
CREATE TRIGGER garage_app.invoice_items_guard_upd
    BEFORE UPDATE ON garage_app.invoice_items FOR EACH ROW
BEGIN
    IF EXISTS (SELECT 1 FROM garage_app.invoices i
                WHERE i.id = OLD.invoice_id AND i.status <> 'draft') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_INVOICE_LOCKED: items of an approved invoice are frozen';
    END IF;
END$$
DROP TRIGGER IF EXISTS garage_app.invoice_items_guard_del$$
CREATE TRIGGER garage_app.invoice_items_guard_del
    BEFORE DELETE ON garage_app.invoice_items FOR EACH ROW
BEGIN
    IF EXISTS (SELECT 1 FROM garage_app.invoices i
                WHERE i.id = OLD.invoice_id AND i.status <> 'draft') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_INVOICE_LOCKED: items of an approved invoice are frozen';
    END IF;
END$$

-- ---------- master data procedures (UI never writes tables directly) ----------
DROP PROCEDURE IF EXISTS garage_api.upsert_customer$$
CREATE PROCEDURE garage_api.upsert_customer(
    IN p_id CHAR(36), IN p_name VARCHAR(255), IN p_phone VARCHAR(64),
    IN p_address TEXT, IN p_notes TEXT, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old JSON;
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.customers(id, name, phone, address, notes)
        VALUES (p_result_id, p_name, p_phone, p_address, p_notes);
        CALL garage_api.log_event('customer.created', 'customer', p_result_id,
            JSON_OBJECT('name', p_name, 'phone', p_phone), v_seq);
    ELSE
        SELECT JSON_OBJECT('id', id, 'name', name, 'phone', phone,
                           'address', address, 'notes', notes) INTO v_old
          FROM garage_app.customers WHERE id = p_id AND deleted_at IS NULL;
        IF v_old IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: customer';
        END IF;
        UPDATE garage_app.customers SET name = p_name, phone = p_phone,
            address = p_address, notes = p_notes, updated_at = NOW(6)
         WHERE id = p_id;
        SET p_result_id = p_id;
        CALL garage_api.log_event('customer.updated', 'customer', p_result_id,
            JSON_OBJECT('old', v_old,
                        'new', JSON_OBJECT('name', p_name, 'phone', p_phone)), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_vehicle$$
CREATE PROCEDURE garage_api.upsert_vehicle(
    IN p_id CHAR(36), IN p_customer CHAR(36), IN p_make VARCHAR(128),
    IN p_model VARCHAR(128), IN p_plate VARCHAR(64), IN p_year INT,
    IN p_vin VARCHAR(64), IN p_engine VARCHAR(128), OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.vehicles(id, customer_id, make, model, plate, year, vin, engine)
        VALUES (p_result_id, p_customer, p_make, p_model, p_plate, p_year, p_vin, p_engine);
        CALL garage_api.log_event('vehicle.created', 'vehicle', p_result_id,
            JSON_OBJECT('plate', p_plate, 'customer_id', p_customer), v_seq);
    ELSE
        UPDATE garage_app.vehicles SET customer_id = p_customer, make = p_make,
            model = p_model, plate = p_plate, year = p_year, vin = p_vin,
            engine = p_engine, updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.vehicles
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: vehicle';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('vehicle.updated', 'vehicle', p_result_id,
            JSON_OBJECT('plate', p_plate), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_product$$
CREATE PROCEDURE garage_api.upsert_product(
    IN p_id CHAR(36), IN p_name VARCHAR(255), IN p_sku VARCHAR(128),
    IN p_purchase_price DECIMAL(14,2), IN p_sale_price DECIMAL(14,2),
    IN p_min_stock DECIMAL(12,3), OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.products(id, name, sku, default_purchase_price, sale_price, min_stock)
        VALUES (p_result_id, p_name, p_sku, p_purchase_price, p_sale_price, p_min_stock);
        CALL garage_api.log_event('product.created', 'product', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    ELSE
        UPDATE garage_app.products SET name = p_name, sku = p_sku,
            default_purchase_price = p_purchase_price, sale_price = p_sale_price,
            min_stock = p_min_stock, updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.products
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: product';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('product.updated', 'product', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_service$$
CREATE PROCEDURE garage_api.upsert_service(
    IN p_id CHAR(36), IN p_name_ar VARCHAR(255), IN p_name_fr VARCHAR(255),
    IN p_default_price DECIMAL(14,2), OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.services(id, name_ar, name_fr, default_price)
        VALUES (p_result_id, p_name_ar, p_name_fr, p_default_price);
        CALL garage_api.log_event('service.created', 'service', p_result_id,
            JSON_OBJECT('name', p_name_ar), v_seq);
    ELSE
        UPDATE garage_app.services SET name_ar = p_name_ar, name_fr = p_name_fr,
            default_price = p_default_price, updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.services
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: service';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('service.updated', 'service', p_result_id,
            JSON_OBJECT('name', p_name_ar), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_supplier$$
CREATE PROCEDURE garage_api.upsert_supplier(
    IN p_id CHAR(36), IN p_name VARCHAR(255), IN p_phone VARCHAR(64),
    IN p_address TEXT, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.suppliers(id, name, phone, address)
        VALUES (p_result_id, p_name, p_phone, p_address);
        CALL garage_api.log_event('supplier.created', 'supplier', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    ELSE
        UPDATE garage_app.suppliers SET name = p_name, phone = p_phone,
            address = p_address, updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.suppliers
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: supplier';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('supplier.updated', 'supplier', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_worker$$
CREATE PROCEDURE garage_api.upsert_worker(
    IN p_id CHAR(36), IN p_name VARCHAR(255), IN p_phone VARCHAR(64),
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.workers(id, name, phone, started_on)
        VALUES (p_result_id, p_name, p_phone, CURRENT_DATE);
        CALL garage_api.log_event('worker.created', 'worker', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    ELSE
        UPDATE garage_app.workers SET name = p_name, phone = p_phone, updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.workers
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: worker';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('worker.updated', 'worker', p_result_id,
            JSON_OBJECT('name', p_name), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.set_worker_pay_rate$$
CREATE PROCEDURE garage_api.set_worker_pay_rate(
    IN p_worker CHAR(36), IN p_effective_from DATE, IN p_pay_type VARCHAR(16),
    IN p_pay_rate DECIMAL(14,2), IN p_overtime_hourly DECIMAL(14,2),
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.worker_pay_rates(id, worker_id, effective_from, pay_type, pay_rate, overtime_hourly)
    VALUES (p_result_id, p_worker, p_effective_from, p_pay_type, p_pay_rate, p_overtime_hourly)
    ON DUPLICATE KEY UPDATE pay_type = VALUES(pay_type), pay_rate = VALUES(pay_rate),
        overtime_hourly = VALUES(overtime_hourly);
    SELECT id INTO p_result_id FROM garage_app.worker_pay_rates
     WHERE worker_id = p_worker AND effective_from = p_effective_from;
    CALL garage_api.log_event('worker.pay_rate_set', 'worker', p_worker,
        JSON_OBJECT('effective_from', p_effective_from, 'pay_type', p_pay_type,
                    'pay_rate', p_pay_rate, 'overtime_hourly', p_overtime_hourly), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.update_settings$$
CREATE PROCEDURE garage_api.update_settings(IN p_patch JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old JSON;
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT JSON_OBJECT('workshop_name', workshop_name, 'rc', rc, 'nif', nif,
                       'nis', nis, 'language', language,
                       'tva_services', tva_services, 'tva_goods', tva_goods,
                       'standard_hours', standard_hours, 'week_start', week_start,
                       'backup_destination', backup_destination,
                       'backup_keep', backup_keep)
      INTO v_old FROM garage_app.settings WHERE id = 1;
    UPDATE garage_app.settings SET
        workshop_name = COALESCE(JSON_VALUE(p_patch, '$.workshop_name'), workshop_name),
        rc  = COALESCE(JSON_VALUE(p_patch, '$.rc'), rc),
        nif = COALESCE(JSON_VALUE(p_patch, '$.nif'), nif),
        nis = COALESCE(JSON_VALUE(p_patch, '$.nis'), nis),
        language = COALESCE(JSON_VALUE(p_patch, '$.language'), language),
        tva_services = COALESCE(CAST(JSON_VALUE(p_patch, '$.tva_services') AS DECIMAL(5,2)), tva_services),
        tva_goods    = COALESCE(CAST(JSON_VALUE(p_patch, '$.tva_goods') AS DECIMAL(5,2)), tva_goods),
        standard_hours = COALESCE(JSON_EXTRACT(p_patch, '$.standard_hours'), standard_hours),
        week_start = COALESCE(CAST(JSON_VALUE(p_patch, '$.week_start') AS SIGNED), week_start),
        backup_destination = COALESCE(JSON_VALUE(p_patch, '$.backup_destination'), backup_destination),
        backup_keep = COALESCE(CAST(JSON_VALUE(p_patch, '$.backup_keep') AS SIGNED), backup_keep),
        updated_at = NOW(6)
    WHERE id = 1;
    CALL garage_api.log_event('settings.updated', 'settings', NULL,
        JSON_OBJECT('old', v_old, 'patch', p_patch), v_seq);
    COMMIT;
END$$

DELIMITER ;
