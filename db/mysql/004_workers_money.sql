-- Garage Manager — workers, payments, invoices (migration 004)
-- Port of db/postgres/004_workers_money.sql.

USE garage_api;

DELIMITER $$

-- ---------- workers ----------
DROP PROCEDURE IF EXISTS garage_api.set_attendance$$
CREATE PROCEDURE garage_api.set_attendance(
    IN p_worker CHAR(36), IN p_date DATE, IN p_status VARCHAR(16),
    IN p_check_in DATETIME(6), IN p_check_out DATETIME(6),
    IN p_overtime_override DECIMAL(6,2), IN p_notes TEXT,
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old JSON;
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT JSON_OBJECT('id', id, 'status', status, 'check_in', check_in,
                       'check_out', check_out,
                       'overtime_hours_override', overtime_hours_override)
      INTO v_old FROM garage_app.worker_attendance
     WHERE worker_id = p_worker AND work_date = p_date;
    SET p_result_id = UUID();
    INSERT INTO garage_app.worker_attendance(id, worker_id, work_date, status,
                                             check_in, check_out,
                                             overtime_hours_override, notes)
    VALUES (p_result_id, p_worker, p_date, p_status,
            p_check_in, p_check_out, p_overtime_override, p_notes)
    ON DUPLICATE KEY UPDATE status = VALUES(status), check_in = VALUES(check_in),
        check_out = VALUES(check_out),
        overtime_hours_override = VALUES(overtime_hours_override),
        notes = VALUES(notes), updated_at = NOW(6);
    SELECT id INTO p_result_id FROM garage_app.worker_attendance
     WHERE worker_id = p_worker AND work_date = p_date;
    CALL garage_api.log_event('worker.attendance_set', 'worker', p_worker,
        JSON_OBJECT('date', p_date, 'old', v_old, 'status', p_status,
                    'check_in', p_check_in, 'check_out', p_check_out,
                    'overtime_override', p_overtime_override), v_seq);
    COMMIT;
END$$

-- Overtime hours for one attendance row: manual override wins, else worked
-- duration minus that weekday's standard hours from settings.
-- DAYOFWEEK() is 1=Sunday, so -1 matches the settings keys '0'..'6' and
-- PostgreSQL extract(dow ...). Kept as a function: views call it.
DROP FUNCTION IF EXISTS garage_api.attendance_overtime$$
CREATE FUNCTION garage_api.attendance_overtime(p_attendance CHAR(36))
    RETURNS DECIMAL(8,2) NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v_status VARCHAR(16);
    DECLARE v_date DATE;
    DECLARE v_in DATETIME(6);
    DECLARE v_out DATETIME(6);
    DECLARE v_override DECIMAL(6,2);
    DECLARE v_std DECIMAL(8,2);
    DECLARE v_worked DECIMAL(10,4);
    SELECT status, work_date, check_in, check_out, overtime_hours_override
      INTO v_status, v_date, v_in, v_out, v_override
      FROM garage_app.worker_attendance WHERE id = p_attendance;
    IF v_status IS NULL OR v_status NOT IN ('present','half_day') THEN
        RETURN 0;
    END IF;
    IF v_override IS NOT NULL THEN RETURN v_override; END IF;
    IF v_in IS NULL OR v_out IS NULL THEN RETURN 0; END IF;
    -- JSON_VALUE only accepts a literal path; JSON_EXTRACT takes an expression.
    SELECT COALESCE(CAST(JSON_EXTRACT(standard_hours,
                        CONCAT('$."', DAYOFWEEK(v_date) - 1, '"')) AS DECIMAL(8,2)), 8)
      INTO v_std FROM garage_app.settings WHERE id = 1;
    IF v_status = 'half_day' THEN SET v_std = v_std / 2; END IF;
    SET v_worked = TIMESTAMPDIFF(SECOND, v_in, v_out) / 3600.0;
    RETURN GREATEST(ROUND(v_worked - v_std, 2), 0);
END$$

DROP PROCEDURE IF EXISTS garage_api.record_worker_bonus$$
CREATE PROCEDURE garage_api.record_worker_bonus(
    IN p_worker CHAR(36), IN p_amount DECIMAL(14,2), IN p_earned_on DATE,
    IN p_notes TEXT, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount, earned_on, notes)
    VALUES (p_result_id, p_worker, 'bonus', p_amount,
            COALESCE(p_earned_on, CURRENT_DATE), p_notes);
    CALL garage_api.log_event('worker.bonus_earned', 'worker', p_worker,
        JSON_OBJECT('amount', p_amount, 'earned_on', p_earned_on), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_worker_payment$$
CREATE PROCEDURE garage_api.record_worker_payment(
    IN p_worker CHAR(36), IN p_amount DECIMAL(14,2), IN p_kind VARCHAR(16),
    IN p_method VARCHAR(32), IN p_paid_on DATE, IN p_notes TEXT,
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.worker_payments(id, worker_id, amount, kind, method, paid_on, notes)
    VALUES (p_result_id, p_worker, p_amount, p_kind,
            COALESCE(p_method, 'cash'), COALESCE(p_paid_on, CURRENT_DATE), p_notes);
    CALL garage_api.log_event('worker.money_taken', 'worker', p_worker,
        JSON_OBJECT('amount', p_amount, 'kind', p_kind,
                    'method', p_method, 'paid_on', p_paid_on), v_seq);
    COMMIT;
END$$

-- Monthly statement. Absence deduction = monthly wage / 26 per absent day
-- (half day and unpaid leave pro-rata). Bonus counts when earned, is deducted
-- only when later paid. Refuses to close with a missing check-out.
DROP PROCEDURE IF EXISTS garage_api.close_worker_month$$
CREATE PROCEDURE garage_api.close_worker_month(
    IN p_worker CHAR(36), IN p_month DATE, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_month DATE;
    DECLARE v_end DATE;
    DECLARE v_pay_type VARCHAR(16);
    DECLARE v_pay_rate DECIMAL(14,2);
    DECLARE v_ot_hourly DECIMAL(14,2);
    DECLARE v_missing INT;
    DECLARE v_present DECIMAL(8,2);
    DECLARE v_absent DECIMAL(8,2);
    DECLARE v_ot_hours DECIMAL(8,2);
    DECLARE v_base DECIMAL(14,2) DEFAULT 0;
    DECLARE v_deduction DECIMAL(14,2) DEFAULT 0;
    DECLARE v_ot_amount DECIMAL(14,2);
    DECLARE v_bonuses DECIMAL(14,2);
    DECLARE v_service DECIMAL(14,2);
    DECLARE v_taken DECIMAL(14,2);
    DECLARE v_remaining DECIMAL(14,2);
    DECLARE v_id CHAR(36);
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    SET v_month = CAST(DATE_FORMAT(p_month, '%Y-%m-01') AS DATE);
    SET v_end = LAST_DAY(v_month);
    START TRANSACTION;
    IF EXISTS (SELECT 1 FROM garage_app.worker_monthly_statements
                WHERE worker_id = p_worker AND month = v_month) THEN
        SET v_msg = CONCAT('GM_STATEMENT_CLOSED: month ', v_month,
                           ' already closed for this worker');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SELECT pay_type, pay_rate, overtime_hourly
      INTO v_pay_type, v_pay_rate, v_ot_hourly
      FROM garage_app.worker_pay_rates
     WHERE worker_id = p_worker AND effective_from <= v_end
     ORDER BY effective_from DESC LIMIT 1;
    IF v_pay_type IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_NO_PAY_RATE: set a pay rate first';
    END IF;

    SELECT COUNT(*) INTO v_missing FROM garage_app.worker_attendance
     WHERE worker_id = p_worker AND work_date BETWEEN v_month AND v_end
       AND status IN ('present','half_day') AND check_out IS NULL;
    IF v_missing > 0 THEN
        SET v_msg = CONCAT('GM_MISSING_CHECKOUT: ', v_missing,
                           ' day(s) without check-out; complete them first');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;

    SELECT COALESCE(SUM(CASE status WHEN 'present' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END), 0),
           COALESCE(SUM(CASE status WHEN 'absent' THEN 1
                                    WHEN 'unpaid_leave' THEN 1
                                    WHEN 'half_day' THEN 0.5 ELSE 0 END), 0)
      INTO v_present, v_absent
      FROM garage_app.worker_attendance
     WHERE worker_id = p_worker AND work_date BETWEEN v_month AND v_end;

    SELECT COALESCE(SUM(garage_api.attendance_overtime(id)), 0) INTO v_ot_hours
      FROM garage_app.worker_attendance
     WHERE worker_id = p_worker AND work_date BETWEEN v_month AND v_end;
    SET v_ot_amount = ROUND(v_ot_hours * v_ot_hourly, 2);

    SELECT COALESCE(SUM(CASE WHEN kind = 'bonus' THEN amount ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN kind = 'service' THEN amount ELSE 0 END), 0)
      INTO v_bonuses, v_service
      FROM garage_app.worker_earnings
     WHERE worker_id = p_worker AND earned_on BETWEEN v_month AND v_end;

    SELECT COALESCE(SUM(amount), 0) INTO v_taken FROM garage_app.worker_payments
     WHERE worker_id = p_worker AND paid_on BETWEEN v_month AND v_end;

    IF v_pay_type = 'monthly' THEN
        SET v_base = v_pay_rate;
        SET v_deduction = ROUND(v_pay_rate / 26.0 * v_absent, 2);
    ELSEIF v_pay_type = 'daily' THEN
        SET v_base = ROUND(v_pay_rate * v_present, 2);
    ELSE -- per_service
        SET v_base = v_service;
    END IF;

    SET v_remaining = v_base - v_deduction + v_ot_amount + v_bonuses - v_taken;

    SET v_id = UUID();
    INSERT INTO garage_app.worker_monthly_statements(
        id, worker_id, month, pay_type, base_amount, absence_deduction,
        overtime_hours, overtime_amount, bonuses, taken, remaining, detail)
    VALUES (v_id, p_worker, v_month, v_pay_type, v_base, v_deduction,
            v_ot_hours, v_ot_amount, v_bonuses, v_taken, v_remaining,
            JSON_OBJECT('present_days', v_present, 'absent_days', v_absent,
                        'pay_rate', v_pay_rate, 'service_earnings', v_service));
    CALL garage_api.log_event('worker.month_closed', 'worker', p_worker,
        JSON_OBJECT('month', v_month, 'base', v_base, 'deduction', v_deduction,
                    'overtime_amount', v_ot_amount, 'bonuses', v_bonuses,
                    'taken', v_taken, 'remaining', v_remaining), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'month', v_month, 'pay_type', v_pay_type,
        'base', v_base, 'absence_deduction', v_deduction,
        'overtime_hours', v_ot_hours, 'overtime_amount', v_ot_amount,
        'bonuses', v_bonuses, 'taken', v_taken, 'remaining', v_remaining);
    COMMIT;
END$$

-- ---------- payments & expenses ----------
DROP PROCEDURE IF EXISTS garage_api.record_customer_payment$$
CREATE PROCEDURE garage_api.record_customer_payment(
    IN p_customer CHAR(36), IN p_amount DECIMAL(14,2), IN p_method VARCHAR(32),
    IN p_allocations JSON, IN p_paid_on DATE, IN p_notes TEXT,
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_allocated DECIMAL(14,2) DEFAULT 0;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.customer_payments(id, customer_id, amount, method, paid_on, notes)
    VALUES (p_result_id, p_customer, p_amount, COALESCE(p_method, 'cash'),
            COALESCE(p_paid_on, CURRENT_DATE), p_notes);
    IF p_allocations IS NOT NULL THEN
        INSERT INTO garage_app.customer_payment_allocations(id, payment_id, invoice_id, amount)
        SELECT UUID(), p_result_id, jt.invoice_id, jt.amount
          FROM JSON_TABLE(p_allocations, '$[*]' COLUMNS (
                   invoice_id CHAR(36) PATH '$.invoice_id',
                   amount DECIMAL(14,2) PATH '$.amount')) jt;
        SELECT COALESCE(SUM(amount), 0) INTO v_allocated
          FROM garage_app.customer_payment_allocations WHERE payment_id = p_result_id;
    END IF;
    IF v_allocated > p_amount THEN
        SET v_msg = CONCAT('GM_ALLOCATION_EXCEEDS: allocated ', v_allocated,
                           ' > payment ', p_amount);
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    CALL garage_api.log_event('customer.payment_recorded', 'customer', p_customer,
        JSON_OBJECT('amount', p_amount, 'method', p_method,
                    'allocations', p_allocations), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_supplier_payment$$
CREATE PROCEDURE garage_api.record_supplier_payment(
    IN p_supplier CHAR(36), IN p_amount DECIMAL(14,2), IN p_purchase CHAR(36),
    IN p_method VARCHAR(32), IN p_paid_on DATE, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.supplier_payments(id, supplier_id, purchase_id, amount, method, paid_on)
    VALUES (p_result_id, p_supplier, p_purchase, p_amount,
            COALESCE(p_method, 'cash'), COALESCE(p_paid_on, CURRENT_DATE));
    CALL garage_api.log_event('supplier.payment_recorded', 'supplier', p_supplier,
        JSON_OBJECT('amount', p_amount, 'purchase_id', p_purchase), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_expense$$
CREATE PROCEDURE garage_api.record_expense(
    IN p_category VARCHAR(128), IN p_amount DECIMAL(14,2), IN p_spent_on DATE,
    IN p_notes TEXT, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.expenses(id, category, amount, spent_on, notes)
    VALUES (p_result_id, p_category, p_amount,
            COALESCE(p_spent_on, CURRENT_DATE), p_notes);
    CALL garage_api.log_event('expense.recorded', 'expense', p_result_id,
        JSON_OBJECT('category', p_category, 'amount', p_amount), v_seq);
    COMMIT;
END$$

-- ---------- invoices: entered prices are HT; TVA per invoice, default without ----------
DROP PROCEDURE IF EXISTS garage_api.create_invoice_draft$$
CREATE PROCEDURE garage_api.create_invoice_draft(
    IN p_customer CHAR(36), IN p_work_order CHAR(36), IN p_sale CHAR(36),
    IN p_with_tva BOOLEAN, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.invoices(id, customer_id, work_order_id, sale_id, with_tva)
    VALUES (p_result_id, p_customer, p_work_order, p_sale,
            COALESCE(p_with_tva, FALSE));
    IF p_work_order IS NOT NULL THEN
        INSERT INTO garage_app.invoice_items(id, invoice_id, kind, description,
                                             quantity, unit_price_ht, line_ht)
        SELECT UUID(), p_result_id, 'service', description, quantity, customer_price,
               ROUND(quantity * customer_price, 2)
          FROM garage_app.work_order_services WHERE work_order_id = p_work_order;
        INSERT INTO garage_app.invoice_items(id, invoice_id, kind, description,
                                             quantity, unit_price_ht, line_ht)
        SELECT UUID(), p_result_id, 'goods', p.name, w.quantity, w.unit_price,
               ROUND(w.quantity * w.unit_price, 2)
          FROM garage_app.work_order_products w
          JOIN garage_app.products p ON p.id = w.product_id
         WHERE w.work_order_id = p_work_order;
    ELSEIF p_sale IS NOT NULL THEN
        INSERT INTO garage_app.invoice_items(id, invoice_id, kind, description,
                                             quantity, unit_price_ht, line_ht)
        SELECT UUID(), p_result_id, 'goods', p.name, s.quantity, s.unit_price,
               ROUND(s.quantity * s.unit_price, 2)
          FROM garage_app.sale_items s
          JOIN garage_app.products p ON p.id = s.product_id
         WHERE s.sale_id = p_sale;
    END IF;
    CALL garage_api.log_event('invoice.draft_created', 'invoice', p_result_id,
        JSON_OBJECT('with_tva', p_with_tva, 'work_order_id', p_work_order,
                    'sale_id', p_sale), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.approve_invoice$$
CREATE PROCEDURE garage_api.approve_invoice(IN p_id CHAR(36), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_status VARCHAR(16);
    DECLARE v_with_tva BOOLEAN;
    DECLARE v_tva_s_rate DECIMAL(5,2);
    DECLARE v_tva_g_rate DECIMAL(5,2);
    DECLARE v_number BIGINT;
    DECLARE v_year INT DEFAULT YEAR(NOW());
    DECLARE v_ht_s DECIMAL(14,2);
    DECLARE v_ht_g DECIMAL(14,2);
    DECLARE v_tva_s DECIMAL(14,2) DEFAULT 0;
    DECLARE v_tva_g DECIMAL(14,2) DEFAULT 0;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT status, with_tva INTO v_status, v_with_tva
      FROM garage_app.invoices WHERE id = p_id FOR UPDATE;
    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: invoice';
    END IF;
    IF v_status <> 'draft' THEN
        SET v_msg = CONCAT('GM_INVOICE_LOCKED: already ', v_status);
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SELECT tva_services, tva_goods INTO v_tva_s_rate, v_tva_g_rate
      FROM garage_app.settings WHERE id = 1;
    SELECT COALESCE(SUM(CASE WHEN kind = 'service' THEN line_ht ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN kind = 'goods' THEN line_ht ELSE 0 END), 0)
      INTO v_ht_s, v_ht_g
      FROM garage_app.invoice_items WHERE invoice_id = p_id;
    IF v_with_tva THEN
        SET v_tva_s = ROUND(v_ht_s * v_tva_s_rate / 100.0, 2);
        SET v_tva_g = ROUND(v_ht_g * v_tva_g_rate / 100.0, 2);
        -- items are still draft here, so the guard trigger lets this through
        UPDATE garage_app.invoice_items SET
            tva_rate = IF(kind = 'service', v_tva_s_rate, v_tva_g_rate),
            line_tva = ROUND(line_ht * IF(kind = 'service', v_tva_s_rate, v_tva_g_rate) / 100.0, 2)
         WHERE invoice_id = p_id;
    END IF;
    CALL garage_api.next_number('invoice', v_year, v_number);
    UPDATE garage_app.invoices SET status = 'approved', number = v_number,
        year = v_year, issued_at = NOW(6),
        tva_services_rate = IF(v_with_tva, v_tva_s_rate, NULL),
        tva_goods_rate    = IF(v_with_tva, v_tva_g_rate, NULL),
        total_ht = v_ht_s + v_ht_g,
        tva_services_amount = v_tva_s, tva_goods_amount = v_tva_g,
        total_ttc = v_ht_s + v_ht_g + v_tva_s + v_tva_g
     WHERE id = p_id;
    CALL garage_api.log_event('invoice.approved', 'invoice', p_id,
        JSON_OBJECT('number', v_number, 'year', v_year, 'with_tva', v_with_tva,
                    'total_ht', v_ht_s + v_ht_g,
                    'total_ttc', v_ht_s + v_ht_g + v_tva_s + v_tva_g), v_seq);
    SET p_result = JSON_OBJECT('id', p_id, 'number', v_number, 'year', v_year,
        'total_ht', v_ht_s + v_ht_g, 'tva_services', v_tva_s,
        'tva_goods', v_tva_g, 'total_ttc', v_ht_s + v_ht_g + v_tva_s + v_tva_g);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.credit_note$$
CREATE PROCEDURE garage_api.credit_note(
    IN p_invoice CHAR(36), IN p_reason TEXT, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_status VARCHAR(16);
    DECLARE v_customer CHAR(36);
    DECLARE v_work_order CHAR(36);
    DECLARE v_sale CHAR(36);
    DECLARE v_with_tva BOOLEAN;
    DECLARE v_tva_s_rate DECIMAL(5,2);
    DECLARE v_tva_g_rate DECIMAL(5,2);
    DECLARE v_total_ht DECIMAL(14,2);
    DECLARE v_tva_s DECIMAL(14,2);
    DECLARE v_tva_g DECIMAL(14,2);
    DECLARE v_total_ttc DECIMAL(14,2);
    DECLARE v_id CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT DEFAULT YEAR(NOW());
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT status, customer_id, work_order_id, sale_id, with_tva,
           tva_services_rate, tva_goods_rate, total_ht,
           tva_services_amount, tva_goods_amount, total_ttc
      INTO v_status, v_customer, v_work_order, v_sale, v_with_tva,
           v_tva_s_rate, v_tva_g_rate, v_total_ht, v_tva_s, v_tva_g, v_total_ttc
      FROM garage_app.invoices WHERE id = p_invoice FOR UPDATE;
    IF v_status IS NULL OR v_status <> 'approved' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_INVOICE_STATE: only an approved invoice can be credited';
    END IF;
    CALL garage_api.next_number('invoice', v_year, v_number);
    SET v_id = UUID();
    INSERT INTO garage_app.invoices(id, customer_id, work_order_id, sale_id, with_tva,
        tva_services_rate, tva_goods_rate, total_ht, tva_services_amount,
        tva_goods_amount, total_ttc, status, number, year, issued_at, corrects_invoice_id)
    VALUES (v_id, v_customer, v_work_order, v_sale, v_with_tva,
        v_tva_s_rate, v_tva_g_rate, -v_total_ht, -v_tva_s,
        -v_tva_g, -v_total_ttc, 'approved', v_number, v_year, NOW(6), p_invoice);
    INSERT INTO garage_app.invoice_items(id, invoice_id, kind, description, quantity,
                                         unit_price_ht, tva_rate, line_ht, line_tva)
    SELECT UUID(), v_id, kind, description, -quantity, unit_price_ht,
           tva_rate, -line_ht, -line_tva
      FROM garage_app.invoice_items WHERE invoice_id = p_invoice;
    UPDATE garage_app.invoices SET status = 'credited' WHERE id = p_invoice;
    CALL garage_api.log_event('invoice.credited', 'invoice', p_invoice,
        JSON_OBJECT('credit_note_id', v_id, 'number', v_number,
                    'reason', p_reason), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'number', v_number, 'year', v_year,
                               'total_ttc', -v_total_ttc);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.register_attachment$$
CREATE PROCEDURE garage_api.register_attachment(
    IN p_owner_type VARCHAR(16), IN p_owner_id CHAR(36),
    IN p_file_path VARCHAR(1024), IN p_sha256 CHAR(64),
    IN p_mime_type VARCHAR(128), IN p_size_bytes BIGINT,
    IN p_description TEXT, OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.attachments(id, owner_type, owner_id, file_path, sha256,
                                       mime_type, size_bytes, description)
    VALUES (p_result_id, p_owner_type, p_owner_id, p_file_path, LOWER(p_sha256),
            p_mime_type, p_size_bytes, p_description);
    CALL garage_api.log_event('attachment.registered', p_owner_type, p_owner_id,
        JSON_OBJECT('attachment_id', p_result_id, 'sha256', LOWER(p_sha256)), v_seq);
    COMMIT;
END$$

DELIMITER ;
