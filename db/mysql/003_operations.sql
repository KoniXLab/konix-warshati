-- Garage Manager — business procedures inside the database (migration 003)
-- Port of db/postgres/003_operations.sql. JSON return values become OUT
-- p_result JSON; worker id arrays become JSON arrays of uuid strings;
-- item lists stay JSON arrays of objects, iterated with JSON_TABLE.

USE garage_api;

DELIMITER $$

-- ---------- appointments ----------
DROP PROCEDURE IF EXISTS garage_api.create_appointment$$
CREATE PROCEDURE garage_api.create_appointment(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_starts_at DATETIME(6),
    IN p_duration_minutes INT, IN p_reason TEXT, IN p_priority VARCHAR(16),
    IN p_confirm_overlap BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_overlap INT DEFAULT 0;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_duration_minutes IS NOT NULL THEN
        SELECT COUNT(*) INTO v_overlap FROM garage_app.appointments a
         WHERE a.status IN ('booked','arrived') AND a.duration_minutes IS NOT NULL
           AND a.starts_at < TIMESTAMPADD(MINUTE, p_duration_minutes, p_starts_at)
           AND p_starts_at < TIMESTAMPADD(MINUTE, a.duration_minutes, a.starts_at);
        IF v_overlap > 0 AND NOT COALESCE(p_confirm_overlap, FALSE) THEN
            SET v_msg = CONCAT('GM_APPOINTMENT_OVERLAP: ', v_overlap,
                               ' overlapping appointment(s); confirm to proceed');
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
        END IF;
    END IF;
    SET v_id = UUID();
    INSERT INTO garage_app.appointments(id, customer_id, vehicle_id, starts_at,
                                        duration_minutes, reason, priority)
    VALUES (v_id, p_customer, p_vehicle, p_starts_at,
            p_duration_minutes, p_reason, COALESCE(p_priority, 'normal'));
    INSERT INTO garage_app.appointment_history(id, appointment_id, action, new_starts_at)
    VALUES (UUID(), v_id, 'created', p_starts_at);
    CALL garage_api.log_event('appointment.created', 'appointment', v_id,
        JSON_OBJECT('starts_at', p_starts_at, 'priority', p_priority,
                    'overlap', v_overlap), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'overlap', v_overlap);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.postpone_appointment$$
CREATE PROCEDURE garage_api.postpone_appointment(
    IN p_id CHAR(36), IN p_new_starts_at DATETIME(6),
    IN p_reason TEXT, IN p_requested_by VARCHAR(16))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old DATETIME(6);
    DECLARE v_status VARCHAR(16);
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT starts_at, status INTO v_old, v_status
      FROM garage_app.appointments WHERE id = p_id FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: appointment';
    END IF;
    IF v_status NOT IN ('booked','arrived') THEN
        SET v_msg = CONCAT('GM_APPOINTMENT_STATE: only booked/arrived can be postponed (now ',
                           v_status, ')');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    UPDATE garage_app.appointments
       SET starts_at = p_new_starts_at, status = 'booked', updated_at = NOW(6)
     WHERE id = p_id;
    INSERT INTO garage_app.appointment_history(id, appointment_id, action,
                                               old_starts_at, new_starts_at, reason, requested_by)
    VALUES (UUID(), p_id, 'postponed', v_old, p_new_starts_at, p_reason,
            COALESCE(p_requested_by, 'customer'));
    CALL garage_api.log_event('appointment.postponed', 'appointment', p_id,
        JSON_OBJECT('old', v_old, 'new', p_new_starts_at,
                    'reason', p_reason, 'by', p_requested_by), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.set_appointment_status$$
CREATE PROCEDURE garage_api.set_appointment_status(
    IN p_id CHAR(36), IN p_status VARCHAR(16))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old VARCHAR(16);
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT status INTO v_old FROM garage_app.appointments WHERE id = p_id FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: appointment';
    END IF;
    UPDATE garage_app.appointments SET status = p_status, updated_at = NOW(6)
     WHERE id = p_id;
    INSERT INTO garage_app.appointment_history(id, appointment_id, action)
    VALUES (UUID(), p_id, CONCAT('status:', p_status));
    CALL garage_api.log_event('appointment.status', 'appointment', p_id,
        JSON_OBJECT('old', v_old, 'new', p_status), v_seq);
    COMMIT;
END$$

-- ---------- work orders ----------
DROP PROCEDURE IF EXISTS garage_api.start_repair$$
CREATE PROCEDURE garage_api.start_repair(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_worker_ids JSON,
    IN p_appointment CHAR(36), IN p_priority VARCHAR(16),
    IN p_odometer_in INT, IN p_notes TEXT, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT DEFAULT YEAR(NOW());
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    CALL garage_api.next_number('work_order', v_year, v_number);
    SET v_id = UUID();
    INSERT INTO garage_app.work_orders(id, number, year, customer_id, vehicle_id,
                                       appointment_id, priority, odometer_in, notes, status)
    VALUES (v_id, v_number, v_year, p_customer, p_vehicle,
            p_appointment, COALESCE(p_priority, 'normal'), p_odometer_in, p_notes, 'in_repair');
    IF p_worker_ids IS NOT NULL THEN
        INSERT IGNORE INTO garage_app.work_order_workers(work_order_id, worker_id)
        SELECT v_id, jt.worker_id
          FROM JSON_TABLE(p_worker_ids, '$[*]'
                   COLUMNS (worker_id CHAR(36) PATH '$')) jt;
    END IF;
    IF p_appointment IS NOT NULL THEN
        UPDATE garage_app.appointments
           SET status = 'in_repair', work_order_id = v_id, updated_at = NOW(6)
         WHERE id = p_appointment;
        INSERT INTO garage_app.appointment_history(id, appointment_id, action)
        VALUES (UUID(), p_appointment, 'converted_to_work_order');
    END IF;
    CALL garage_api.log_event('work_order.started', 'work_order', v_id,
        JSON_OBJECT('number', v_number, 'year', v_year, 'workers', p_worker_ids,
                    'appointment_id', p_appointment), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'number', v_number, 'year', v_year);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.assign_workers$$
CREATE PROCEDURE garage_api.assign_workers(
    IN p_work_order CHAR(36), IN p_worker_ids JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    INSERT IGNORE INTO garage_app.work_order_workers(work_order_id, worker_id)
    SELECT p_work_order, jt.worker_id
      FROM JSON_TABLE(p_worker_ids, '$[*]'
               COLUMNS (worker_id CHAR(36) PATH '$')) jt;
    CALL garage_api.log_event('work_order.workers_assigned', 'work_order', p_work_order,
        JSON_OBJECT('workers', p_worker_ids), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.add_work_order_service$$
CREATE PROCEDURE garage_api.add_work_order_service(
    IN p_work_order CHAR(36), IN p_service CHAR(36), IN p_description VARCHAR(512),
    IN p_quantity DECIMAL(12,3), IN p_customer_price DECIMAL(14,2),
    IN p_worker CHAR(36), IN p_worker_fee DECIMAL(14,2), OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET p_result_id = UUID();
    INSERT INTO garage_app.work_order_services(id, work_order_id, service_id, description,
                                               quantity, customer_price, worker_id, worker_fee)
    VALUES (p_result_id, p_work_order, p_service, p_description,
            p_quantity, p_customer_price, p_worker, p_worker_fee);
    IF p_worker IS NOT NULL AND COALESCE(p_worker_fee, 0) > 0 THEN
        INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount, work_order_id)
        VALUES (UUID(), p_worker, 'service', p_worker_fee * p_quantity, p_work_order);
    END IF;
    CALL garage_api.log_event('work_order.service_added', 'work_order', p_work_order,
        JSON_OBJECT('description', p_description, 'price', p_customer_price,
                    'worker_fee', p_worker_fee), v_seq);
    COMMIT;
END$$

-- Shared stock-out logic: warns (signals) before going negative unless
-- confirmed, snapshots cost at last purchase price, marks the uncovered
-- part provisional. Internal helper: no transaction control of its own.
DROP PROCEDURE IF EXISTS garage_api.stock_out$$
CREATE PROCEDURE garage_api.stock_out(
    IN p_product CHAR(36), IN p_qty DECIMAL(12,3), IN p_type VARCHAR(16),
    IN p_ref_type VARCHAR(64), IN p_ref_id CHAR(36),
    IN p_confirm_negative BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_balance DECIMAL(12,3);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_provisional DECIMAL(12,3);
    DECLARE v_msg VARCHAR(128);
    SET v_balance = garage_api.stock_balance(p_product);
    IF v_balance - p_qty < 0 AND NOT COALESCE(p_confirm_negative, FALSE) THEN
        SET v_msg = CONCAT('GM_STOCK_NEGATIVE: balance ', v_balance,
                           ' , requested ', p_qty, ' , result ', v_balance - p_qty,
                           ' ; confirm to proceed');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SET v_cost = garage_api.product_cost(p_product);
    SET v_provisional = GREATEST(p_qty - GREATEST(v_balance, 0), 0);
    INSERT INTO garage_app.stock_movements(id, product_id, movement_type, quantity_delta,
                                           unit_cost, reference_type, reference_id)
    VALUES (UUID(), p_product, p_type, -p_qty, v_cost, p_ref_type, p_ref_id);
    SET p_result = JSON_OBJECT('unit_cost', v_cost,
                               'provisional_qty', v_provisional,
                               'balance_after', v_balance - p_qty);
END$$

DROP PROCEDURE IF EXISTS garage_api.add_work_order_product$$
CREATE PROCEDURE garage_api.add_work_order_product(
    IN p_work_order CHAR(36), IN p_product CHAR(36), IN p_quantity DECIMAL(12,3),
    IN p_unit_price DECIMAL(14,2), IN p_confirm_negative BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_price DECIMAL(14,2);
    DECLARE v_out JSON;
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT COALESCE(p_unit_price, sale_price) INTO v_price
      FROM garage_app.products WHERE id = p_product;
    IF v_price IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: product';
    END IF;
    SET v_id = UUID();
    INSERT INTO garage_app.work_order_products(id, work_order_id, product_id, quantity,
                                               unit_price, unit_cost)
    VALUES (v_id, p_work_order, p_product, p_quantity, v_price, 0);
    CALL garage_api.stock_out(p_product, p_quantity, 'work_order',
                              'work_order_product', v_id, p_confirm_negative, v_out);
    UPDATE garage_app.work_order_products
       SET unit_cost = CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)),
           provisional_qty = CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
     WHERE id = v_id;
    CALL garage_api.log_event('work_order.product_added', 'work_order', p_work_order,
        JSON_MERGE_PATCH(JSON_OBJECT('product_id', p_product, 'qty', p_quantity,
                                     'price', v_price), v_out), v_seq);
    SET p_result = JSON_MERGE_PATCH(JSON_OBJECT('id', v_id), v_out);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.set_work_order_status$$
CREATE PROCEDURE garage_api.set_work_order_status(
    IN p_id CHAR(36), IN p_status VARCHAR(16), IN p_odometer_out INT)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old VARCHAR(16);
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT status INTO v_old FROM garage_app.work_orders WHERE id = p_id FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order';
    END IF;
    UPDATE garage_app.work_orders SET status = p_status, updated_at = NOW(6),
        ready_at = IF(p_status = 'ready', NOW(6), ready_at),
        delivered_at = IF(p_status = 'delivered', NOW(6), delivered_at),
        closed_at = IF(p_status IN ('delivered','cancelled'), NOW(6), closed_at),
        odometer_out = COALESCE(p_odometer_out, odometer_out)
     WHERE id = p_id;
    CALL garage_api.log_event('work_order.status', 'work_order', p_id,
        JSON_OBJECT('old', v_old, 'new', p_status), v_seq);
    COMMIT;
END$$

-- ---------- purchases / sales / stock ----------
-- Reprice provisional (negative-stock) line costs when a covering purchase
-- arrives, oldest first; partial coverage reprices by weighted average and
-- shrinks provisional_qty. Internal helper: no transaction control.
-- Note: PostgreSQL ordered work-order lines last (NULL created_at in its
-- UNION); MySQL uses the real created_at for both, i.e. true oldest-first.
DROP PROCEDURE IF EXISTS garage_api.reprice_provisional$$
CREATE PROCEDURE garage_api.reprice_provisional(
    IN p_product CHAR(36), IN p_cover_qty DECIMAL(12,3),
    IN p_cover_cost DECIMAL(14,2))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_left DECIMAL(12,3) DEFAULT p_cover_qty;
    DECLARE v_id CHAR(36);
    DECLARE v_src VARCHAR(16);
    DECLARE v_qty DECIMAL(12,3);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_prov DECIMAL(12,3);
    DECLARE v_take DECIMAL(12,3);
    DECLARE v_new_cost DECIMAL(14,2);
    DECLARE v_seq BIGINT;
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur CURSOR FOR
        SELECT id, src, quantity, unit_cost, provisional_qty FROM (
            SELECT id, 'sale' AS src, quantity, unit_cost, provisional_qty, created_at
              FROM garage_app.sale_items
             WHERE product_id = p_product AND provisional_qty > 0
            UNION ALL
            SELECT id, 'work_order', quantity, unit_cost, provisional_qty, created_at
              FROM garage_app.work_order_products
             WHERE product_id = p_product AND provisional_qty > 0
        ) prov_lines ORDER BY created_at;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_id, v_src, v_qty, v_cost, v_prov;
        IF v_done OR v_left <= 0 THEN LEAVE read_loop; END IF;
        SET v_take = LEAST(v_left, v_prov);
        SET v_new_cost = ROUND((v_cost * (v_qty - v_take) + p_cover_cost * v_take) / v_qty, 2);
        IF v_src = 'sale' THEN
            UPDATE garage_app.sale_items SET unit_cost = v_new_cost,
                   provisional_qty = provisional_qty - v_take WHERE id = v_id;
        ELSE
            UPDATE garage_app.work_order_products SET unit_cost = v_new_cost,
                   provisional_qty = provisional_qty - v_take WHERE id = v_id;
        END IF;
        CALL garage_api.log_event('stock.cost_repriced', 'product', p_product,
            JSON_OBJECT('line_id', v_id, 'source', v_src, 'covered_qty', v_take,
                        'old_cost', v_cost, 'new_cost', v_new_cost), v_seq);
        SET v_left = v_left - v_take;
    END LOOP;
    CLOSE cur;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_purchase$$
CREATE PROCEDURE garage_api.record_purchase(
    IN p_supplier CHAR(36), IN p_items JSON, IN p_purchased_on DATE,
    IN p_notes TEXT, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT;
    DECLARE v_total DECIMAL(14,2) DEFAULT 0;
    DECLARE v_seq BIGINT;
    DECLARE v_product CHAR(36);
    DECLARE v_qty DECIMAL(12,3);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur CURSOR FOR
        SELECT jt.product_id, jt.quantity, jt.unit_cost
          FROM JSON_TABLE(p_items, '$[*]' COLUMNS (
                   product_id CHAR(36) PATH '$.product_id',
                   quantity DECIMAL(12,3) PATH '$.quantity',
                   unit_cost DECIMAL(14,2) PATH '$.unit_cost')) jt;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    SET p_purchased_on = COALESCE(p_purchased_on, CURRENT_DATE);
    SET v_year = YEAR(p_purchased_on);
    START TRANSACTION;
    CALL garage_api.next_number('purchase', v_year, v_number);
    SET v_id = UUID();
    INSERT INTO garage_app.purchases(id, number, year, supplier_id, purchased_on, notes)
    VALUES (v_id, v_number, v_year, p_supplier, p_purchased_on, p_notes);
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_product, v_qty, v_cost;
        IF v_done THEN LEAVE read_loop; END IF;
        INSERT INTO garage_app.purchase_items(id, purchase_id, product_id, quantity, unit_cost)
        VALUES (UUID(), v_id, v_product, v_qty, v_cost);
        INSERT INTO garage_app.stock_movements(id, product_id, movement_type, quantity_delta,
                                               unit_cost, reference_type, reference_id)
        VALUES (UUID(), v_product, 'purchase', v_qty, v_cost, 'purchase', v_id);
        UPDATE garage_app.products SET last_purchase_price = v_cost, updated_at = NOW(6)
         WHERE id = v_product;
        CALL garage_api.reprice_provisional(v_product, v_qty, v_cost);
        SET v_total = v_total + v_qty * v_cost;
    END LOOP;
    CLOSE cur;
    UPDATE garage_app.purchases SET total = v_total WHERE id = v_id;
    CALL garage_api.log_event('purchase.recorded', 'purchase', v_id,
        JSON_OBJECT('number', v_number, 'total', v_total, 'items', p_items), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'number', v_number, 'total', v_total);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_sale$$
CREATE PROCEDURE garage_api.record_sale(
    IN p_customer CHAR(36), IN p_items JSON, IN p_confirm_negative BOOLEAN,
    IN p_sold_on DATE, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT;
    DECLARE v_total DECIMAL(14,2) DEFAULT 0;
    DECLARE v_seq BIGINT;
    DECLARE v_product CHAR(36);
    DECLARE v_qty DECIMAL(12,3);
    DECLARE v_item_price DECIMAL(14,2);
    DECLARE v_price DECIMAL(14,2);
    DECLARE v_item CHAR(36);
    DECLARE v_out JSON;
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur CURSOR FOR
        SELECT jt.product_id, jt.quantity, jt.unit_price
          FROM JSON_TABLE(p_items, '$[*]' COLUMNS (
                   product_id CHAR(36) PATH '$.product_id',
                   quantity DECIMAL(12,3) PATH '$.quantity',
                   unit_price DECIMAL(14,2) PATH '$.unit_price')) jt;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    SET p_sold_on = COALESCE(p_sold_on, CURRENT_DATE);
    SET v_year = YEAR(p_sold_on);
    START TRANSACTION;
    CALL garage_api.next_number('sale', v_year, v_number);
    SET v_id = UUID();
    INSERT INTO garage_app.sales(id, number, year, customer_id, sold_on)
    VALUES (v_id, v_number, v_year, p_customer, p_sold_on);
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_product, v_qty, v_item_price;
        IF v_done THEN LEAVE read_loop; END IF;
        SELECT COALESCE(v_item_price, sale_price) INTO v_price
          FROM garage_app.products WHERE id = v_product;
        IF v_price IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: product';
        END IF;
        SET v_item = UUID();
        INSERT INTO garage_app.sale_items(id, sale_id, product_id, quantity, unit_price, unit_cost)
        VALUES (v_item, v_id, v_product, v_qty, v_price, 0);
        CALL garage_api.stock_out(v_product, v_qty, 'sale', 'sale_item', v_item,
                                  p_confirm_negative, v_out);
        UPDATE garage_app.sale_items
           SET unit_cost = CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)),
               provisional_qty = CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
         WHERE id = v_item;
        SET v_total = v_total + v_qty * v_price;
    END LOOP;
    CLOSE cur;
    UPDATE garage_app.sales SET total = v_total WHERE id = v_id;
    CALL garage_api.log_event('sale.recorded', 'sale', v_id,
        JSON_OBJECT('number', v_number, 'total', v_total, 'items', p_items), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'number', v_number, 'total', v_total);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.adjust_stock$$
CREATE PROCEDURE garage_api.adjust_stock(
    IN p_product CHAR(36), IN p_delta DECIMAL(12,3), IN p_reason TEXT,
    OUT p_balance DECIMAL(12,3))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_reason IS NULL OR TRIM(p_reason) = '' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_REASON_REQUIRED: stock adjustment needs a reason';
    END IF;
    INSERT INTO garage_app.stock_movements(id, product_id, movement_type, quantity_delta,
                                           unit_cost, reference_type, reason)
    VALUES (UUID(), p_product, 'adjustment', p_delta,
            garage_api.product_cost(p_product), 'adjustment', p_reason);
    SET p_balance = garage_api.stock_balance(p_product);
    CALL garage_api.log_event('stock.adjusted', 'product', p_product,
        JSON_OBJECT('delta', p_delta, 'reason', p_reason, 'balance', p_balance), v_seq);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.record_return$$
CREATE PROCEDURE garage_api.record_return(
    IN p_product CHAR(36), IN p_quantity DECIMAL(12,3), IN p_reason TEXT,
    OUT p_balance DECIMAL(12,3))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    INSERT INTO garage_app.stock_movements(id, product_id, movement_type, quantity_delta,
                                           unit_cost, reference_type, reason)
    VALUES (UUID(), p_product, 'return', p_quantity,
            garage_api.product_cost(p_product), 'return', p_reason);
    CALL garage_api.log_event('stock.returned', 'product', p_product,
        JSON_OBJECT('qty', p_quantity, 'reason', p_reason), v_seq);
    SET p_balance = garage_api.stock_balance(p_product);
    COMMIT;
END$$

DELIMITER ;
