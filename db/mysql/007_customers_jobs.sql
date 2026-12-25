-- Garage Manager — customer types, job card (بطاقة المهمة), part install
-- states, purchase sale price, repair tabs (migration 007)
-- Port of db/postgres/007_customers_jobs.sql. New IN parameters are appended
-- after the existing IN parameters (before the OUT parameter); pass NULL for
-- the ones you do not set. NULL type/email/photo/color on update = keep
-- current value, mirroring PostgreSQL.
-- The job card is opened by the first appointment OR the first repair and
-- then gathers appointment + repair + invoice + waiting parts + photos.

USE garage_api;

-- ---------- 1. customers: regular / walk-in, email, photo ----------
ALTER TABLE garage_app.customers
    ADD COLUMN customer_type VARCHAR(16) NOT NULL DEFAULT 'regular'
        CHECK (customer_type IN ('regular','walk_in')),
    ADD COLUMN email VARCHAR(255),
    ADD COLUMN photo_path VARCHAR(1024),
    ADD INDEX customers_email_idx (email),
    ADD INDEX customers_type_idx (customer_type);

-- ---------- 2. vehicles: color (vin/year/plate already exist) ----------
ALTER TABLE garage_app.vehicles ADD COLUMN color VARCHAR(64);

-- ---------- 3. job card ----------
CREATE TABLE IF NOT EXISTS garage_app.jobs (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    number BIGINT NOT NULL, year INT NOT NULL,
    customer_id CHAR(36) NOT NULL,
    vehicle_id  CHAR(36) NOT NULL,
    status VARCHAR(16) NOT NULL DEFAULT 'open'
        CHECK (status IN ('open','completed','cancelled')),
    title TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    closed_at DATETIME(6),
    UNIQUE KEY uq_job_number (year, number),
    INDEX jobs_customer_idx (customer_id, created_at),
    INDEX jobs_vehicle_idx (vehicle_id, created_at),
    INDEX jobs_status_idx (status, created_at),
    CONSTRAINT fk_jobs_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id),
    CONSTRAINT fk_jobs_vehicle FOREIGN KEY (vehicle_id)
        REFERENCES garage_app.vehicles(id)
) ENGINE=InnoDB;

ALTER TABLE garage_app.appointments
    ADD COLUMN job_id CHAR(36),
    ADD INDEX appointments_job_idx (job_id),
    ADD CONSTRAINT fk_appointments_job FOREIGN KEY (job_id)
        REFERENCES garage_app.jobs(id);
ALTER TABLE garage_app.work_orders
    ADD COLUMN job_id CHAR(36),
    ADD INDEX work_orders_job_idx (job_id),
    ADD CONSTRAINT fk_work_orders_job FOREIGN KEY (job_id)
        REFERENCES garage_app.jobs(id);

-- ---------- 4. part install states ----------
ALTER TABLE garage_app.work_order_products
    ADD COLUMN install_status VARCHAR(16) NOT NULL DEFAULT 'installed'
        CHECK (install_status IN ('to_order','waiting_install','installed')),
    ADD COLUMN installed_at DATETIME(6),
    ADD INDEX work_order_products_waiting_idx (install_status);

-- Attachments: photo gallery on job / appointment / customer too.
-- ('customer' was already allowed; add 'job' and 'appointment'.)
-- The 001 CHECK is unnamed, so find it by its clause and drop it dynamically.
SET @gm_chk := (SELECT tc.CONSTRAINT_NAME
                  FROM information_schema.TABLE_CONSTRAINTS tc
                  JOIN information_schema.CHECK_CONSTRAINTS cc
                    ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA
                   AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
                 WHERE tc.TABLE_SCHEMA = 'garage_app'
                   AND tc.TABLE_NAME = 'attachments'
                   AND tc.CONSTRAINT_TYPE = 'CHECK'
                   AND cc.CHECK_CLAUSE LIKE '%owner_type%'
                 LIMIT 1);
SET @gm_sql := IF(@gm_chk IS NULL, 'SELECT 1',
    CONCAT('ALTER TABLE garage_app.attachments DROP CHECK `', @gm_chk, '`'));
PREPARE gm_stmt FROM @gm_sql;
EXECUTE gm_stmt;
DEALLOCATE PREPARE gm_stmt;
ALTER TABLE garage_app.attachments
    ADD CONSTRAINT attachments_owner_type_check
    CHECK (owner_type IN ('customer','vehicle','work_order','product',
                          'purchase','job','appointment')),
    MODIFY owner_type VARCHAR(16) NOT NULL;

DELIMITER $$

-- ---------- job helpers ----------
-- Internal: resolve or open the job card. Explicit job wins; otherwise a
-- new card is created (first appointment or first repair opens it).
-- No transaction control of its own, like log_event / stock_out.
DROP PROCEDURE IF EXISTS garage_api.ensure_job$$
CREATE PROCEDURE garage_api.ensure_job(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_title TEXT,
    IN p_job CHAR(36), OUT p_job_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_cust CHAR(36);
    DECLARE v_veh CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT DEFAULT YEAR(NOW());
    DECLARE v_seq BIGINT;
    IF p_job IS NOT NULL THEN
        SELECT customer_id, vehicle_id INTO v_cust, v_veh
          FROM garage_app.jobs WHERE id = p_job;
        IF v_cust IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: job';
        END IF;
        IF v_cust <> p_customer OR v_veh <> p_vehicle THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'GM_JOB_MISMATCH: job belongs to another customer/vehicle';
        END IF;
        SET p_job_id = p_job;
    ELSE
        CALL garage_api.next_number('job', v_year, v_number);
        SET p_job_id = UUID();
        INSERT INTO garage_app.jobs(id, number, year, customer_id, vehicle_id, title)
        VALUES (p_job_id, v_number, v_year, p_customer, p_vehicle, p_title);
        CALL garage_api.log_event('job.created', 'job', p_job_id,
            JSON_OBJECT('number', v_number, 'year', v_year,
                        'customer_id', p_customer, 'vehicle_id', p_vehicle,
                        'title', p_title), v_seq);
    END IF;
END$$

DROP PROCEDURE IF EXISTS garage_api.create_job$$
CREATE PROCEDURE garage_api.create_job(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_title TEXT,
    OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    CALL garage_api.ensure_job(p_customer, p_vehicle, p_title, NULL, v_id);
    SELECT JSON_OBJECT('id', id, 'number', number, 'year', year, 'status', status)
      INTO p_result FROM garage_app.jobs WHERE id = v_id;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.set_job_status$$
CREATE PROCEDURE garage_api.set_job_status(
    IN p_job CHAR(36), IN p_status VARCHAR(16))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old VARCHAR(16);
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT status INTO v_old FROM garage_app.jobs WHERE id = p_job FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: job';
    END IF;
    UPDATE garage_app.jobs SET status = p_status,
        closed_at = IF(p_status IN ('completed','cancelled'), NOW(6), NULL)
     WHERE id = p_job;
    CALL garage_api.log_event('job.status', 'job', p_job,
        JSON_OBJECT('old', v_old, 'new', p_status), v_seq);
    COMMIT;
END$$

-- Backfill: existing appointments / work orders get a card so nothing is
-- orphaned. Appointment first, then its work order reuses the same card.
DROP PROCEDURE IF EXISTS garage_api._gm_backfill_jobs$$
CREATE PROCEDURE garage_api._gm_backfill_jobs()
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_customer CHAR(36);
    DECLARE v_vehicle CHAR(36);
    DECLARE v_title TEXT;
    DECLARE v_job CHAR(36);
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur_appt CURSOR FOR
        SELECT id, customer_id, vehicle_id, reason
          FROM garage_app.appointments WHERE job_id IS NULL ORDER BY created_at;
    DECLARE cur_wo CURSOR FOR
        SELECT id, customer_id, vehicle_id, notes
          FROM garage_app.work_orders WHERE job_id IS NULL ORDER BY created_at;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    OPEN cur_appt;
    appt_loop: LOOP
        FETCH cur_appt INTO v_id, v_customer, v_vehicle, v_title;
        IF v_done THEN LEAVE appt_loop; END IF;
        CALL garage_api.ensure_job(v_customer, v_vehicle, v_title, NULL, v_job);
        UPDATE garage_app.appointments SET job_id = v_job WHERE id = v_id;
        UPDATE garage_app.work_orders SET job_id = v_job
         WHERE appointment_id = v_id AND job_id IS NULL;
    END LOOP;
    CLOSE cur_appt;
    SET v_done = 0;
    OPEN cur_wo;
    wo_loop: LOOP
        FETCH cur_wo INTO v_id, v_customer, v_vehicle, v_title;
        IF v_done THEN LEAVE wo_loop; END IF;
        CALL garage_api.ensure_job(v_customer, v_vehicle, v_title, NULL, v_job);
        UPDATE garage_app.work_orders SET job_id = v_job WHERE id = v_id;
    END LOOP;
    CLOSE cur_wo;
    COMMIT;
END$$
CALL garage_api._gm_backfill_jobs()$$
DROP PROCEDURE garage_api._gm_backfill_jobs$$

-- ---------- 1b. upsert_customer / upsert_vehicle: new fields ----------
DROP PROCEDURE IF EXISTS garage_api.upsert_customer$$
CREATE PROCEDURE garage_api.upsert_customer(
    IN p_id CHAR(36), IN p_name VARCHAR(255), IN p_phone VARCHAR(64),
    IN p_address TEXT, IN p_notes TEXT,
    IN p_customer_type VARCHAR(16), IN p_email VARCHAR(255),
    IN p_photo_path VARCHAR(1024), OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_old JSON;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_customer_type IS NOT NULL
       AND p_customer_type NOT IN ('regular','walk_in') THEN
        SET v_msg = CONCAT('GM_CUSTOMER_TYPE: ', p_customer_type, ' (regular|walk_in)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.customers(id, name, phone, address, notes,
                                         customer_type, email, photo_path)
        VALUES (p_result_id, p_name, p_phone, p_address, p_notes,
                COALESCE(p_customer_type, 'regular'), p_email, p_photo_path);
        CALL garage_api.log_event('customer.created', 'customer', p_result_id,
            JSON_OBJECT('name', p_name, 'phone', p_phone,
                        'customer_type', COALESCE(p_customer_type, 'regular'),
                        'email', p_email), v_seq);
    ELSE
        SELECT JSON_OBJECT('id', id, 'name', name, 'phone', phone,
                           'address', address, 'notes', notes,
                           'customer_type', customer_type, 'email', email)
          INTO v_old
          FROM garage_app.customers WHERE id = p_id AND deleted_at IS NULL;
        IF v_old IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: customer';
        END IF;
        UPDATE garage_app.customers SET name = p_name, phone = p_phone,
            address = p_address, notes = p_notes,
            customer_type = COALESCE(p_customer_type, customer_type),
            email = COALESCE(p_email, email),
            photo_path = COALESCE(p_photo_path, photo_path),
            updated_at = NOW(6)
         WHERE id = p_id;
        SET p_result_id = p_id;
        CALL garage_api.log_event('customer.updated', 'customer', p_result_id,
            JSON_OBJECT('old', v_old,
                        'new', JSON_OBJECT('name', p_name, 'phone', p_phone,
                                           'customer_type', p_customer_type,
                                           'email', p_email)), v_seq);
    END IF;
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.upsert_vehicle$$
CREATE PROCEDURE garage_api.upsert_vehicle(
    IN p_id CHAR(36), IN p_customer CHAR(36), IN p_make VARCHAR(128),
    IN p_model VARCHAR(128), IN p_plate VARCHAR(64), IN p_year INT,
    IN p_vin VARCHAR(64), IN p_engine VARCHAR(128), IN p_color VARCHAR(64),
    OUT p_result_id CHAR(36))
    MODIFIES SQL DATA
BEGIN
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_id IS NULL THEN
        SET p_result_id = UUID();
        INSERT INTO garage_app.vehicles(id, customer_id, make, model, plate,
                                        year, vin, engine, color)
        VALUES (p_result_id, p_customer, p_make, p_model, p_plate,
                p_year, p_vin, p_engine, p_color);
        CALL garage_api.log_event('vehicle.created', 'vehicle', p_result_id,
            JSON_OBJECT('plate', p_plate, 'customer_id', p_customer,
                        'color', p_color), v_seq);
    ELSE
        UPDATE garage_app.vehicles SET customer_id = p_customer, make = p_make,
            model = p_model, plate = p_plate, year = p_year, vin = p_vin,
            engine = p_engine, color = COALESCE(p_color, color),
            updated_at = NOW(6)
         WHERE id = p_id AND deleted_at IS NULL;
        IF ROW_COUNT() = 0 AND NOT EXISTS (SELECT 1 FROM garage_app.vehicles
                                            WHERE id = p_id AND deleted_at IS NULL) THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: vehicle';
        END IF;
        SET p_result_id = p_id;
        CALL garage_api.log_event('vehicle.updated', 'vehicle', p_result_id,
            JSON_OBJECT('plate', p_plate, 'color', p_color), v_seq);
    END IF;
    COMMIT;
END$$

-- ---------- 3b. appointment / repair open or reuse the job card ----------
DROP PROCEDURE IF EXISTS garage_api.create_appointment$$
CREATE PROCEDURE garage_api.create_appointment(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_starts_at DATETIME(6),
    IN p_duration_minutes INT, IN p_reason TEXT, IN p_priority VARCHAR(16),
    IN p_confirm_overlap BOOLEAN, IN p_job CHAR(36), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_overlap INT DEFAULT 0;
    DECLARE v_job CHAR(36);
    DECLARE v_job_number BIGINT;
    DECLARE v_job_year INT;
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
    CALL garage_api.ensure_job(p_customer, p_vehicle, p_reason, p_job, v_job);
    SET v_id = UUID();
    INSERT INTO garage_app.appointments(id, customer_id, vehicle_id, starts_at,
                                        duration_minutes, reason, priority, job_id)
    VALUES (v_id, p_customer, p_vehicle, p_starts_at,
            p_duration_minutes, p_reason, COALESCE(p_priority, 'normal'), v_job);
    INSERT INTO garage_app.appointment_history(id, appointment_id, action, new_starts_at)
    VALUES (UUID(), v_id, 'created', p_starts_at);
    SELECT number, year INTO v_job_number, v_job_year
      FROM garage_app.jobs WHERE id = v_job;
    CALL garage_api.log_event('appointment.created', 'appointment', v_id,
        JSON_OBJECT('starts_at', p_starts_at, 'priority', p_priority,
                    'overlap', v_overlap, 'job_id', v_job), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'overlap', v_overlap, 'job_id', v_job,
                               'job_number', v_job_number, 'job_year', v_job_year);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.start_repair$$
CREATE PROCEDURE garage_api.start_repair(
    IN p_customer CHAR(36), IN p_vehicle CHAR(36), IN p_worker_ids JSON,
    IN p_appointment CHAR(36), IN p_priority VARCHAR(16),
    IN p_odometer_in INT, IN p_notes TEXT, IN p_job CHAR(36),
    OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_number BIGINT;
    DECLARE v_year INT DEFAULT YEAR(NOW());
    DECLARE v_job CHAR(36);
    DECLARE v_appt_job CHAR(36);
    DECLARE v_appt_found INT DEFAULT 0;
    DECLARE v_job_number BIGINT;
    DECLARE v_job_year INT;
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    -- Reuse the appointment's card; explicit p_job must agree with it.
    IF p_appointment IS NOT NULL THEN
        SELECT job_id, 1 INTO v_appt_job, v_appt_found
          FROM garage_app.appointments WHERE id = p_appointment;
        IF v_appt_found = 0 THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: appointment';
        END IF;
        IF p_job IS NOT NULL AND v_appt_job IS NOT NULL AND p_job <> v_appt_job THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'GM_JOB_MISMATCH: appointment already belongs to another job';
        END IF;
        CALL garage_api.ensure_job(p_customer, p_vehicle, p_notes,
                                   COALESCE(p_job, v_appt_job), v_job);
        UPDATE garage_app.appointments SET job_id = v_job WHERE id = p_appointment;
    ELSE
        CALL garage_api.ensure_job(p_customer, p_vehicle, p_notes, p_job, v_job);
    END IF;
    CALL garage_api.next_number('work_order', v_year, v_number);
    SET v_id = UUID();
    INSERT INTO garage_app.work_orders(id, number, year, customer_id, vehicle_id,
                                       appointment_id, priority, odometer_in,
                                       notes, status, job_id)
    VALUES (v_id, v_number, v_year, p_customer, p_vehicle,
            p_appointment, COALESCE(p_priority, 'normal'), p_odometer_in,
            p_notes, 'in_repair', v_job);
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
    SELECT number, year INTO v_job_number, v_job_year
      FROM garage_app.jobs WHERE id = v_job;
    CALL garage_api.log_event('work_order.started', 'work_order', v_id,
        JSON_OBJECT('number', v_number, 'year', v_year, 'workers', p_worker_ids,
                    'appointment_id', p_appointment, 'job_id', v_job), v_seq);
    SET p_result = JSON_OBJECT('id', v_id, 'number', v_number, 'year', v_year,
                               'job_id', v_job, 'job_number', v_job_number,
                               'job_year', v_job_year);
    COMMIT;
END$$

-- ---------- 4b. parts: to order / waiting install / installed ----------
DROP PROCEDURE IF EXISTS garage_api.add_work_order_product$$
CREATE PROCEDURE garage_api.add_work_order_product(
    IN p_work_order CHAR(36), IN p_product CHAR(36), IN p_quantity DECIMAL(12,3),
    IN p_unit_price DECIMAL(14,2), IN p_confirm_negative BOOLEAN,
    IN p_install_status VARCHAR(16), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_price DECIMAL(14,2);
    DECLARE v_status VARCHAR(16);
    DECLARE v_out JSON;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SET v_status = COALESCE(p_install_status, 'installed');
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        SET v_msg = CONCAT('GM_PART_STATE: ', v_status,
                           ' (to_order|waiting_install|installed)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SELECT COALESCE(p_unit_price, sale_price) INTO v_price
      FROM garage_app.products WHERE id = p_product;
    IF v_price IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: product';
    END IF;
    SET v_id = UUID();
    INSERT INTO garage_app.work_order_products(id, work_order_id, product_id, quantity,
                                               unit_price, unit_cost,
                                               install_status, installed_at)
    VALUES (v_id, p_work_order, p_product, p_quantity, v_price,
            IF(v_status = 'installed', 0, garage_api.product_cost(p_product)),
            v_status, IF(v_status = 'installed', NOW(6), NULL));
    IF v_status = 'installed' THEN
        CALL garage_api.stock_out(p_product, p_quantity, 'work_order',
                                  'work_order_product', v_id,
                                  p_confirm_negative, v_out);
        UPDATE garage_app.work_order_products
           SET unit_cost = CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)),
               provisional_qty = CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
         WHERE id = v_id;
    ELSE
        -- Not deducted, not invoiced until installed.
        SET v_out = JSON_OBJECT('unit_cost', garage_api.product_cost(p_product),
            'provisional_qty', 0,
            'balance_after', garage_api.stock_balance(p_product));
    END IF;
    CALL garage_api.log_event('work_order.product_added', 'work_order', p_work_order,
        JSON_MERGE_PATCH(JSON_OBJECT('product_id', p_product, 'qty', p_quantity,
                                     'price', v_price,
                                     'install_status', v_status), v_out), v_seq);
    SET p_result = JSON_MERGE_PATCH(
        JSON_OBJECT('id', v_id, 'install_status', v_status), v_out);
    COMMIT;
END$$

DROP PROCEDURE IF EXISTS garage_api.set_part_install_status$$
CREATE PROCEDURE garage_api.set_part_install_status(
    IN p_line CHAR(36), IN p_status VARCHAR(16),
    IN p_confirm_negative BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_work_order CHAR(36);
    DECLARE v_product CHAR(36);
    DECLARE v_qty DECIMAL(12,3);
    DECLARE v_old VARCHAR(16);
    DECLARE v_out JSON DEFAULT CAST('{}' AS JSON);
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(160);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_status NOT IN ('to_order','waiting_install','installed') THEN
        SET v_msg = CONCAT('GM_PART_STATE: ', p_status,
                           ' (to_order|waiting_install|installed)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SELECT work_order_id, product_id, quantity, install_status
      INTO v_work_order, v_product, v_qty, v_old
      FROM garage_app.work_order_products WHERE id = p_line FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order product line';
    END IF;
    IF v_old = p_status THEN
        SET p_result = JSON_OBJECT('id', p_line, 'install_status', p_status,
                                   'changed', FALSE);
        COMMIT;
    ELSEIF v_old = 'installed' THEN
        SET v_msg = CONCAT('GM_PART_STATE: installed part cannot go back to ',
                           p_status, '; correct by reversal');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    ELSE
        IF p_status = 'installed' THEN
            -- Stock leaves now, negative warning / provisional cost included.
            CALL garage_api.stock_out(v_product, v_qty, 'work_order',
                                      'work_order_product', p_line,
                                      p_confirm_negative, v_out);
            UPDATE garage_app.work_order_products
               SET install_status = 'installed', installed_at = NOW(6),
                   unit_cost = CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)),
                   provisional_qty = CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
             WHERE id = p_line;
        ELSE
            UPDATE garage_app.work_order_products
               SET install_status = p_status WHERE id = p_line;
        END IF;
        CALL garage_api.log_event('work_order.part_install_status', 'work_order',
            v_work_order,
            JSON_MERGE_PATCH(JSON_OBJECT('line_id', p_line,
                                         'product_id', v_product,
                                         'old', v_old, 'new', p_status),
                             v_out), v_seq);
        SET p_result = JSON_MERGE_PATCH(
            JSON_OBJECT('id', p_line, 'install_status', p_status,
                        'changed', TRUE), v_out);
        COMMIT;
    END IF;
END$$

-- Invoice draft: only installed parts are invoiced.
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
         WHERE w.work_order_id = p_work_order AND w.install_status = 'installed';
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

-- ---------- 5. purchase items may carry the customer sale price ----------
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
    DECLARE v_sale_price DECIMAL(14,2);
    DECLARE v_done INT DEFAULT 0;
    DECLARE cur CURSOR FOR
        SELECT jt.product_id, jt.quantity, jt.unit_cost, jt.sale_price
          FROM JSON_TABLE(p_items, '$[*]' COLUMNS (
                   product_id CHAR(36) PATH '$.product_id',
                   quantity DECIMAL(12,3) PATH '$.quantity',
                   unit_cost DECIMAL(14,2) PATH '$.unit_cost',
                   sale_price DECIMAL(14,2) PATH '$.sale_price')) jt;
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
        FETCH cur INTO v_product, v_qty, v_cost, v_sale_price;
        IF v_done THEN LEAVE read_loop; END IF;
        INSERT INTO garage_app.purchase_items(id, purchase_id, product_id, quantity, unit_cost)
        VALUES (UUID(), v_id, v_product, v_qty, v_cost);
        INSERT INTO garage_app.stock_movements(id, product_id, movement_type, quantity_delta,
                                               unit_cost, reference_type, reference_id)
        VALUES (UUID(), v_product, 'purchase', v_qty, v_cost, 'purchase', v_id);
        UPDATE garage_app.products SET last_purchase_price = v_cost,
            sale_price = COALESCE(v_sale_price, sale_price),
            updated_at = NOW(6)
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

-- ---------- 3c. the whole card in one JSON ----------
-- Read-only stored function (like search) so callers can SELECT it.
-- JSON_ARRAYAGG element order is unspecified in MySQL.
DROP FUNCTION IF EXISTS garage_api.job_card$$
CREATE FUNCTION garage_api.job_card(p_job CHAR(36))
    RETURNS JSON NOT DETERMINISTIC READS SQL DATA
BEGIN
    DECLARE v_result JSON;
    IF NOT EXISTS (SELECT 1 FROM garage_app.jobs WHERE id = p_job) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: job';
    END IF;
    SELECT JSON_OBJECT(
        'job', (SELECT JSON_OBJECT('id', id, 'number', number, 'year', year,
                    'customer_id', customer_id, 'vehicle_id', vehicle_id,
                    'status', status, 'title', title,
                    'created_at', created_at, 'closed_at', closed_at)
                  FROM garage_app.jobs WHERE id = p_job),
        'customer', (SELECT JSON_OBJECT('id', c.id, 'name', c.name,
                    'phone', c.phone, 'address', c.address, 'notes', c.notes,
                    'customer_type', c.customer_type, 'email', c.email,
                    'photo_path', c.photo_path)
                  FROM garage_app.customers c
                  JOIN garage_app.jobs j ON j.customer_id = c.id
                 WHERE j.id = p_job),
        'vehicle', (SELECT JSON_OBJECT('id', v.id, 'customer_id', v.customer_id,
                    'make', v.make, 'model', v.model, 'year', v.year,
                    'plate', v.plate, 'vin', v.vin, 'engine', v.engine,
                    'color', v.color, 'notes', v.notes)
                  FROM garage_app.vehicles v
                  JOIN garage_app.jobs j ON j.vehicle_id = v.id
                 WHERE j.id = p_job),
        'appointments', COALESCE((SELECT JSON_ARRAYAGG(x) FROM (
            SELECT JSON_OBJECT('id', a.id, 'job_id', a.job_id,
                    'starts_at', a.starts_at,
                    'duration_minutes', a.duration_minutes, 'reason', a.reason,
                    'priority', a.priority, 'status', a.status,
                    'work_order_id', a.work_order_id) AS x
              FROM garage_app.appointments a WHERE a.job_id = p_job) t),
            CAST('[]' AS JSON)),
        'work_orders', COALESCE((SELECT JSON_ARRAYAGG(x) FROM (
            SELECT JSON_OBJECT('id', w.id, 'number', w.number, 'year', w.year,
                    'job_id', w.job_id, 'appointment_id', w.appointment_id,
                    'status', w.status, 'priority', w.priority,
                    'received_at', w.received_at, 'ready_at', w.ready_at,
                    'delivered_at', w.delivered_at,
                    'odometer_in', w.odometer_in,
                    'odometer_out', w.odometer_out, 'notes', w.notes,
                    'workers', COALESCE((SELECT JSON_ARRAYAGG(wk.name)
                        FROM garage_app.work_order_workers ww
                        JOIN garage_app.workers wk ON wk.id = ww.worker_id
                       WHERE ww.work_order_id = w.id), CAST('[]' AS JSON)),
                    'services', COALESCE((SELECT JSON_ARRAYAGG(y) FROM (
                        SELECT JSON_OBJECT('id', s.id, 'service_id', s.service_id,
                                'description', s.description,
                                'quantity', s.quantity,
                                'customer_price', s.customer_price,
                                'worker_id', s.worker_id,
                                'worker_fee', s.worker_fee) AS y
                          FROM garage_app.work_order_services s
                         WHERE s.work_order_id = w.id) ts), CAST('[]' AS JSON)),
                    'products', COALESCE((SELECT JSON_ARRAYAGG(y) FROM (
                        SELECT JSON_OBJECT('id', p.id, 'product_id', p.product_id,
                                'product_name', pr.name, 'quantity', p.quantity,
                                'unit_price', p.unit_price,
                                'unit_cost', p.unit_cost,
                                'provisional_qty', p.provisional_qty,
                                'install_status', p.install_status,
                                'installed_at', p.installed_at) AS y
                          FROM garage_app.work_order_products p
                          JOIN garage_app.products pr ON pr.id = p.product_id
                         WHERE p.work_order_id = w.id) tp), CAST('[]' AS JSON))
                   ) AS x
              FROM garage_app.work_orders w WHERE w.job_id = p_job) t),
            CAST('[]' AS JSON)),
        'invoices', COALESCE((SELECT JSON_ARRAYAGG(x) FROM (
            SELECT JSON_OBJECT('id', b.id, 'number', b.number, 'year', b.year,
                    'customer_id', b.customer_id, 'status', b.status,
                    'with_tva', b.with_tva, 'total_ht', b.total_ht,
                    'tva_services_amount', b.tva_services_amount,
                    'tva_goods_amount', b.tva_goods_amount,
                    'total_ttc', b.total_ttc, 'paid', b.paid,
                    'remaining', b.remaining, 'issued_at', b.issued_at,
                    'items', COALESCE((SELECT JSON_ARRAYAGG(y) FROM (
                        SELECT JSON_OBJECT('id', it.id, 'kind', it.kind,
                                'description', it.description,
                                'quantity', it.quantity,
                                'unit_price_ht', it.unit_price_ht,
                                'tva_rate', it.tva_rate, 'line_ht', it.line_ht,
                                'line_tva', it.line_tva) AS y
                          FROM garage_app.invoice_items it
                         WHERE it.invoice_id = b.id) ti), CAST('[]' AS JSON))
                   ) AS x
              FROM garage_ui.invoice_balances b
              JOIN garage_app.invoices i ON i.id = b.id
              JOIN garage_app.work_orders w ON w.id = i.work_order_id
             WHERE w.job_id = p_job) t), CAST('[]' AS JSON)),
        'parts_waiting', COALESCE((SELECT JSON_ARRAYAGG(x) FROM (
            SELECT JSON_OBJECT('id', p.id, 'work_order_id', p.work_order_id,
                    'product_id', p.product_id, 'product_name', pr.name,
                    'quantity', p.quantity, 'unit_price', p.unit_price,
                    'unit_cost', p.unit_cost,
                    'install_status', p.install_status,
                    'created_at', p.created_at) AS x
              FROM garage_app.work_order_products p
              JOIN garage_app.products pr ON pr.id = p.product_id
              JOIN garage_app.work_orders w ON w.id = p.work_order_id
             WHERE w.job_id = p_job
               AND p.install_status IN ('to_order','waiting_install')) t),
            CAST('[]' AS JSON)),
        'attachments', COALESCE((SELECT JSON_ARRAYAGG(x) FROM (
            SELECT JSON_OBJECT('id', at.id, 'owner_type', at.owner_type,
                    'owner_id', at.owner_id, 'file_path', at.file_path,
                    'mime_type', at.mime_type, 'size_bytes', at.size_bytes,
                    'sha256', at.sha256, 'description', at.description,
                    'created_at', at.created_at) AS x
              FROM garage_app.attachments at
             WHERE at.deleted_at IS NULL AND (
                   (at.owner_type = 'job' AND at.owner_id = p_job)
                OR (at.owner_type = 'appointment' AND at.owner_id IN
                      (SELECT id FROM garage_app.appointments WHERE job_id = p_job))
                OR (at.owner_type = 'work_order' AND at.owner_id IN
                      (SELECT id FROM garage_app.work_orders WHERE job_id = p_job))
             )) t), CAST('[]' AS JSON))
    ) INTO v_result;
    RETURN v_result;
END$$

DELIMITER ;

-- ---------- 6. views: jobs, waiting parts, appointments, repair tabs ----------
CREATE OR REPLACE VIEW garage_ui.jobs AS
SELECT j.id, j.number, j.year, j.status, j.title, j.created_at, j.closed_at,
       j.customer_id, c.name AS customer_name, c.customer_type,
       c.phone AS customer_phone, c.email AS customer_email,
       c.photo_path AS customer_photo,
       j.vehicle_id, v.make, v.model, v.plate, v.color, v.vin,
       v.year AS vehicle_year,
       (SELECT COUNT(*) FROM garage_app.appointments a
         WHERE a.job_id = j.id) AS appointments_count,
       (SELECT COUNT(*) FROM garage_app.work_orders w
         WHERE w.job_id = j.id) AS work_orders_count,
       (SELECT MIN(a.starts_at) FROM garage_app.appointments a
         WHERE a.job_id = j.id AND a.status IN ('booked','arrived')
           AND a.starts_at >= NOW(6)) AS next_appointment_at,
       (SELECT COUNT(*) FROM garage_app.work_order_products p
          JOIN garage_app.work_orders w ON w.id = p.work_order_id
         WHERE w.job_id = j.id
           AND p.install_status IN ('to_order','waiting_install'))
           AS parts_waiting_count,
       COALESCE((SELECT SUM(b.remaining) FROM garage_ui.invoice_balances b
          JOIN garage_app.invoices i ON i.id = b.id
          JOIN garage_app.work_orders w ON w.id = i.work_order_id
         WHERE w.job_id = j.id AND b.status = 'approved'), 0)
           AS invoice_remaining
FROM garage_app.jobs j
JOIN garage_app.customers c ON c.id = j.customer_id
JOIN garage_app.vehicles v ON v.id = j.vehicle_id
ORDER BY j.created_at DESC;

CREATE OR REPLACE VIEW garage_ui.job_parts_waiting AS
SELECT p.id AS line_id, w.job_id, j.number AS job_number, j.year AS job_year,
       p.work_order_id, w.number AS work_order_number, w.year AS work_order_year,
       p.product_id, pr.name AS product_name, pr.sku,
       p.quantity, p.unit_price, p.unit_cost, p.install_status, p.created_at,
       c.name AS customer_name, v.make, v.model, v.plate
FROM garage_app.work_order_products p
JOIN garage_app.products pr ON pr.id = p.product_id
JOIN garage_app.work_orders w ON w.id = p.work_order_id
LEFT JOIN garage_app.jobs j ON j.id = w.job_id
JOIN garage_app.customers c ON c.id = w.customer_id
JOIN garage_app.vehicles v ON v.id = w.vehicle_id
WHERE p.install_status IN ('to_order','waiting_install')
ORDER BY p.created_at;

-- All appointments (any status) so the UI can filter from/to by date.
CREATE OR REPLACE VIEW garage_ui.appointments_all AS
SELECT a.id, a.job_id, a.starts_at, a.duration_minutes, a.reason, a.priority,
       a.status, a.queue_position, a.work_order_id, a.created_at,
       (SELECT COUNT(*) FROM garage_app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       a.customer_id, c.name AS customer_name, c.customer_type,
       c.phone AS customer_phone, c.email AS customer_email,
       a.vehicle_id, v.make, v.model, v.plate, v.color
FROM garage_app.appointments a
JOIN garage_app.customers c ON c.id = a.customer_id
JOIN garage_app.vehicles v ON v.id = a.vehicle_id
ORDER BY a.starts_at;

-- Refresh existing views with the new fields; totals count installed parts.
CREATE OR REPLACE VIEW garage_ui.current_repairs AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at,
       w.ready_at, w.delivered_at, w.job_id,
       c.name AS customer_name, c.phone AS customer_phone,
       c.customer_type, c.email AS customer_email,
       v.make, v.model, v.plate, v.color, v.vin, v.year AS vehicle_year,
       (SELECT GROUP_CONCAT(wk.name ORDER BY wk.name SEPARATOR ', ')
          FROM garage_app.work_order_workers ww
          JOIN garage_app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT SUM(quantity * customer_price)
                   FROM garage_app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT SUM(quantity * unit_price)
                   FROM garage_app.work_order_products p
                  WHERE p.work_order_id = w.id
                    AND p.install_status = 'installed'), 0) AS total_ht,
       (SELECT COUNT(*) FROM garage_app.work_order_products p
         WHERE p.work_order_id = w.id
           AND p.install_status IN ('to_order','waiting_install'))
           AS parts_waiting_count
FROM garage_app.work_orders w
JOIN garage_app.customers c ON c.id = w.customer_id
JOIN garage_app.vehicles v ON v.id = w.vehicle_id
WHERE w.status IN ('open','in_repair','waiting_part','ready');

CREATE OR REPLACE VIEW garage_ui.scheduled_repairs AS
SELECT a.id, a.job_id, a.starts_at, a.duration_minutes, a.reason, a.priority,
       a.status, a.queue_position,
       (SELECT COUNT(*) FROM garage_app.appointment_history h
         WHERE h.appointment_id = a.id AND h.action = 'postponed') AS postponements,
       c.name AS customer_name, c.phone AS customer_phone, c.customer_type,
       v.make, v.model, v.plate, v.color
FROM garage_app.appointments a
JOIN garage_app.customers c ON c.id = a.customer_id
JOIN garage_app.vehicles v ON v.id = a.vehicle_id
WHERE a.status IN ('booked','arrived')
ORDER BY DATE(a.starts_at), a.queue_position IS NULL, a.queue_position,
         CASE a.priority WHEN 'urgent' THEN 0 ELSE 1 END, a.starts_at;

CREATE OR REPLACE VIEW garage_ui.customer_balances AS
SELECT c.id, c.name, c.phone, c.customer_type, c.email, c.photo_path,
       COALESCE((SELECT SUM(remaining) FROM garage_ui.invoice_balances b
                  WHERE b.customer_id = c.id AND b.status = 'approved'), 0) AS debt
FROM garage_app.customers c WHERE c.deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.vehicles AS
SELECT v.id, v.customer_id, c.name AS customer_name, c.phone AS customer_phone,
       c.customer_type, v.make, v.model, v.year, v.plate, v.vin, v.color, v.engine
FROM garage_app.vehicles v
JOIN garage_app.customers c ON c.id = v.customer_id
WHERE v.deleted_at IS NULL;

CREATE OR REPLACE VIEW garage_ui.attachments AS
SELECT a.id, a.owner_type, a.owner_id, a.file_path, a.mime_type,
       a.size_bytes, a.sha256, a.description, a.created_at,
       CASE a.owner_type
         WHEN 'customer'    THEN (SELECT name FROM garage_app.customers
                                   WHERE id = a.owner_id)
         WHEN 'vehicle'     THEN (SELECT plate FROM garage_app.vehicles
                                   WHERE id = a.owner_id)
         WHEN 'work_order'  THEN (SELECT CONCAT(year, '/', number)
                                   FROM garage_app.work_orders
                                  WHERE id = a.owner_id)
         WHEN 'product'     THEN (SELECT name FROM garage_app.products
                                   WHERE id = a.owner_id)
         WHEN 'purchase'    THEN (SELECT CONCAT(year, '/', number)
                                   FROM garage_app.purchases
                                  WHERE id = a.owner_id)
         WHEN 'job'         THEN (SELECT CONCAT(year, '/', number)
                                   FROM garage_app.jobs
                                  WHERE id = a.owner_id)
         WHEN 'appointment' THEN (SELECT CAST(starts_at AS CHAR)
                                   FROM garage_app.appointments
                                  WHERE id = a.owner_id)
       END AS owner_label
FROM garage_app.attachments a WHERE a.deleted_at IS NULL
ORDER BY a.created_at DESC;

-- Repair tabs: scheduled today / done (ready) / delivered today.
-- (Ongoing = garage_ui.current_repairs.)
CREATE OR REPLACE VIEW garage_ui.repairs_today_scheduled AS
SELECT * FROM garage_ui.scheduled_repairs
WHERE DATE(starts_at) = CURRENT_DATE;

CREATE OR REPLACE VIEW garage_ui.repairs_done AS
SELECT * FROM garage_ui.current_repairs WHERE status = 'ready';

CREATE OR REPLACE VIEW garage_ui.repairs_delivered_today AS
SELECT w.id, w.number, w.year, w.status, w.priority, w.received_at,
       w.ready_at, w.delivered_at, w.job_id,
       c.name AS customer_name, c.phone AS customer_phone,
       c.customer_type, c.email AS customer_email,
       v.make, v.model, v.plate, v.color, v.vin, v.year AS vehicle_year,
       (SELECT GROUP_CONCAT(wk.name ORDER BY wk.name SEPARATOR ', ')
          FROM garage_app.work_order_workers ww
          JOIN garage_app.workers wk ON wk.id = ww.worker_id
         WHERE ww.work_order_id = w.id) AS workers,
       COALESCE((SELECT SUM(quantity * customer_price)
                   FROM garage_app.work_order_services s
                  WHERE s.work_order_id = w.id), 0)
     + COALESCE((SELECT SUM(quantity * unit_price)
                   FROM garage_app.work_order_products p
                  WHERE p.work_order_id = w.id
                    AND p.install_status = 'installed'), 0) AS total_ht,
       (SELECT COUNT(*) FROM garage_app.work_order_products p
         WHERE p.work_order_id = w.id
           AND p.install_status IN ('to_order','waiting_install'))
           AS parts_waiting_count
FROM garage_app.work_orders w
JOIN garage_app.customers c ON c.id = w.customer_id
JOIN garage_app.vehicles v ON v.id = w.vehicle_id
WHERE w.status = 'delivered' AND DATE(w.delivered_at) = CURRENT_DATE
ORDER BY w.delivered_at DESC;

GRANT SELECT ON garage_ui.jobs TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.job_parts_waiting TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.appointments_all TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.repairs_today_scheduled TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.repairs_done TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.repairs_delivered_today TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.current_repairs TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.scheduled_repairs TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.customer_balances TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.vehicles TO 'garage_ui'@'localhost';
GRANT SELECT ON garage_ui.attachments TO 'garage_ui'@'localhost';
GRANT EXECUTE ON garage_api.* TO 'garage_ui'@'localhost';

UPDATE garage_app.settings
   SET schema_version = GREATEST(schema_version, 7) WHERE id = 1;

-- Aliases matching the repairs-tab names used by the UI.
CREATE OR REPLACE VIEW garage_ui.repairs_ongoing AS SELECT * FROM garage_ui.current_repairs;
CREATE OR REPLACE VIEW garage_ui.repairs_scheduled_today AS SELECT * FROM garage_ui.repairs_today_scheduled;
