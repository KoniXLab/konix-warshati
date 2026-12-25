-- Garage Manager — free-name lines + editable repair lines (migration 008)
-- Port of db/postgres/008_free_lines_edit.sql. A part/service line on a
-- repair (job card) can be added three ways: (a) from the database catalog,
-- (b) entered new and saved to the catalog first (existing upsert_product /
-- upsert_service, then (a)), or (c) name only: a free-text line that is not
-- in the catalog. Free-name parts never touch stock; once installed they
-- invoice at the entered price with the entered cost (default 0). Every
-- line field stays editable until the work order has an approved invoice.
-- New IN parameters are appended after the existing IN parameters (before
-- the OUT parameter); pass NULL for the ones you do not set.

USE garage_api;

-- ---------- 1. work_order_products: free-name lines ----------
ALTER TABLE garage_app.work_order_products
    ADD COLUMN description VARCHAR(512);
UPDATE garage_app.work_order_products w
  JOIN garage_app.products p ON p.id = w.product_id
   SET w.description = p.name
 WHERE w.description IS NULL;
ALTER TABLE garage_app.work_order_products
    MODIFY product_id CHAR(36) NULL,
    ADD CONSTRAINT work_order_products_name_check
        CHECK (product_id IS NOT NULL
               OR (description IS NOT NULL AND TRIM(description) <> ''));

-- ---------- 2. worker earnings: link to the service line, allow corrections --
-- Editing a worker fee posts a delta earning (negative when the fee drops),
-- never edits the original earning row. amount may therefore be negative
-- for kind='service' corrections; bonuses stay positive.
-- The 001 amount CHECK is unnamed, so find it by its clause and drop it.
SET @gm_chk := (SELECT tc.CONSTRAINT_NAME
                  FROM information_schema.TABLE_CONSTRAINTS tc
                  JOIN information_schema.CHECK_CONSTRAINTS cc
                    ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA
                   AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME
                 WHERE tc.TABLE_SCHEMA = 'garage_app'
                   AND tc.TABLE_NAME = 'worker_earnings'
                   AND tc.CONSTRAINT_TYPE = 'CHECK'
                   AND cc.CHECK_CLAUSE LIKE '%amount%'
                 LIMIT 1);
SET @gm_sql := IF(@gm_chk IS NULL, 'SELECT 1',
    CONCAT('ALTER TABLE garage_app.worker_earnings DROP CHECK `', @gm_chk, '`'));
PREPARE gm_stmt FROM @gm_sql;
EXECUTE gm_stmt;
DEALLOCATE PREPARE gm_stmt;
ALTER TABLE garage_app.worker_earnings
    ADD COLUMN work_order_service_id CHAR(36),
    ADD CONSTRAINT fk_earnings_service_line
        FOREIGN KEY (work_order_service_id)
        REFERENCES garage_app.work_order_services(id) ON DELETE SET NULL,
    ADD CONSTRAINT worker_earnings_amount_check
        CHECK (amount <> 0 AND (kind = 'service' OR amount > 0));

DELIMITER $$

-- ---------- 3. edit guard: approved invoice freezes the repair lines ----------
DROP PROCEDURE IF EXISTS garage_api.assert_work_order_editable$$
CREATE PROCEDURE garage_api.assert_work_order_editable(IN p_work_order CHAR(36))
    READS SQL DATA
BEGIN
    IF EXISTS (SELECT 1 FROM garage_app.invoices
                WHERE work_order_id = p_work_order
                  AND status IN ('approved','credited')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT =
            'GM_INVOICE_LOCKED: work order has an approved invoice; lines can no longer be edited';
    END IF;
END$$

-- ---------- 4. add part line: catalog or name-only ----------
DROP PROCEDURE IF EXISTS garage_api.add_work_order_product$$
CREATE PROCEDURE garage_api.add_work_order_product(
    IN p_work_order CHAR(36), IN p_product CHAR(36), IN p_quantity DECIMAL(12,3),
    IN p_unit_price DECIMAL(14,2), IN p_confirm_negative BOOLEAN,
    IN p_install_status VARCHAR(16), IN p_description VARCHAR(512),
    IN p_unit_cost DECIMAL(14,2), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_id CHAR(36);
    DECLARE v_price DECIMAL(14,2);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_name VARCHAR(512);
    DECLARE v_status VARCHAR(16);
    DECLARE v_out JSON;
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(160);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    CALL garage_api.assert_work_order_editable(p_work_order);
    SET v_status = COALESCE(p_install_status, 'installed');
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        SET v_msg = CONCAT('GM_PART_STATE: ', v_status,
                           ' (to_order|waiting_install|installed)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_product IS NOT NULL THEN
        SELECT name, COALESCE(p_unit_price, sale_price) INTO v_name, v_price
          FROM garage_app.products WHERE id = p_product;
        IF v_name IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'GM_NOT_FOUND: product';
        END IF;
        SET v_name = COALESCE(NULLIF(TRIM(p_description), ''), v_name);
        SET v_cost = COALESCE(p_unit_cost,
                        IF(v_status = 'installed', 0,
                           garage_api.product_cost(p_product)));
    ELSE
        -- Name-only line: not in the catalog, never touches stock.
        SET v_name = NULLIF(TRIM(p_description), '');
        IF v_name IS NULL THEN
            SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT =
                'GM_LINE_NAME_REQUIRED: give a product or a name';
        END IF;
        SET v_price = COALESCE(p_unit_price, 0);
        SET v_cost = COALESCE(p_unit_cost, 0);
    END IF;
    SET v_id = UUID();
    INSERT INTO garage_app.work_order_products(id, work_order_id, product_id,
                                               description, quantity, unit_price,
                                               unit_cost, install_status,
                                               installed_at)
    VALUES (v_id, p_work_order, p_product, v_name, p_quantity, v_price, v_cost,
            v_status, IF(v_status = 'installed', NOW(6), NULL));
    IF v_status = 'installed' AND p_product IS NOT NULL THEN
        CALL garage_api.stock_out(p_product, p_quantity, 'work_order',
                                  'work_order_product', v_id,
                                  p_confirm_negative, v_out);
        UPDATE garage_app.work_order_products
           SET unit_cost = COALESCE(p_unit_cost,
                   CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2))),
               provisional_qty =
                   CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
         WHERE id = v_id;
        SET v_out = JSON_SET(v_out, '$.unit_cost',
            COALESCE(p_unit_cost,
                     CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2))));
    ELSE
        SET v_out = JSON_OBJECT('unit_cost', v_cost, 'provisional_qty', 0,
            'balance_after', IF(p_product IS NULL, NULL,
                                garage_api.stock_balance(p_product)));
    END IF;
    CALL garage_api.log_event('work_order.product_added', 'work_order',
        p_work_order,
        JSON_MERGE_PATCH(JSON_OBJECT('product_id', p_product,
                                     'description', v_name,
                                     'qty', p_quantity, 'price', v_price,
                                     'install_status', v_status), v_out),
        v_seq);
    SET p_result = JSON_MERGE_PATCH(
        JSON_OBJECT('id', v_id, 'install_status', v_status,
                    'product_id', p_product, 'description', v_name,
                    'name', v_name), v_out);
    COMMIT;
END$$

-- Service lines were already name-only capable (service_id nullable,
-- description required); recreate to link the earning to its line and to
-- respect the approved-invoice freeze.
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
    CALL garage_api.assert_work_order_editable(p_work_order);
    SET p_result_id = UUID();
    INSERT INTO garage_app.work_order_services(id, work_order_id, service_id, description,
                                               quantity, customer_price, worker_id, worker_fee)
    VALUES (p_result_id, p_work_order, p_service, p_description,
            p_quantity, p_customer_price, p_worker, p_worker_fee);
    IF p_worker IS NOT NULL AND COALESCE(p_worker_fee, 0) > 0 THEN
        INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount,
                                               work_order_id, work_order_service_id)
        VALUES (UUID(), p_worker, 'service', p_worker_fee * p_quantity,
                p_work_order, p_result_id);
    END IF;
    CALL garage_api.log_event('work_order.service_added', 'work_order', p_work_order,
        JSON_OBJECT('line_id', p_result_id, 'service_id', p_service,
                    'description', p_description, 'price', p_customer_price,
                    'worker_id', p_worker, 'worker_fee', p_worker_fee), v_seq);
    COMMIT;
END$$

-- ---------- 5. install-status transition: free lines skip stock ----------
DROP PROCEDURE IF EXISTS garage_api.set_part_install_status$$
CREATE PROCEDURE garage_api.set_part_install_status(
    IN p_line CHAR(36), IN p_status VARCHAR(16),
    IN p_confirm_negative BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_work_order CHAR(36);
    DECLARE v_product CHAR(36);
    DECLARE v_description VARCHAR(512);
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
    SELECT work_order_id, product_id, description, quantity, install_status
      INTO v_work_order, v_product, v_description, v_qty, v_old
      FROM garage_app.work_order_products WHERE id = p_line FOR UPDATE;
    IF v_old IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order product line';
    END IF;
    CALL garage_api.assert_work_order_editable(v_work_order);
    IF v_old = p_status THEN
        SET p_result = JSON_OBJECT('id', p_line, 'install_status', p_status,
                                   'changed', FALSE);
        COMMIT;
    ELSEIF v_old = 'installed' THEN
        SET v_msg = CONCAT('GM_PART_STATE: installed part cannot go back to ',
                           p_status, '; correct by reversal');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    ELSE
        IF p_status = 'installed' AND v_product IS NOT NULL THEN
            CALL garage_api.stock_out(v_product, v_qty, 'work_order',
                                      'work_order_product', p_line,
                                      p_confirm_negative, v_out);
            UPDATE garage_app.work_order_products
               SET install_status = 'installed', installed_at = NOW(6),
                   unit_cost = CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)),
                   provisional_qty = CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
             WHERE id = p_line;
        ELSEIF p_status = 'installed' THEN
            -- Free-name line: nothing to deduct, entered cost stands.
            UPDATE garage_app.work_order_products
               SET install_status = 'installed', installed_at = NOW(6)
             WHERE id = p_line;
        ELSE
            UPDATE garage_app.work_order_products
               SET install_status = p_status WHERE id = p_line;
        END IF;
        CALL garage_api.log_event('work_order.part_install_status', 'work_order',
            v_work_order,
            JSON_MERGE_PATCH(JSON_OBJECT('line_id', p_line,
                                         'product_id', v_product,
                                         'description', v_description,
                                         'old', v_old, 'new', p_status),
                             v_out), v_seq);
        SET p_result = JSON_MERGE_PATCH(
            JSON_OBJECT('id', p_line, 'install_status', p_status,
                        'changed', TRUE), v_out);
        COMMIT;
    END IF;
END$$

-- ---------- 6. edit a part line (full-form values; NULL unit_cost = keep) --
DROP PROCEDURE IF EXISTS garage_api.update_work_order_product$$
CREATE PROCEDURE garage_api.update_work_order_product(
    IN p_line CHAR(36), IN p_description VARCHAR(512),
    IN p_quantity DECIMAL(12,3), IN p_unit_price DECIMAL(14,2),
    IN p_unit_cost DECIMAL(14,2), IN p_install_status VARCHAR(16),
    IN p_confirm_negative BOOLEAN, OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_work_order CHAR(36);
    DECLARE v_product CHAR(36);
    DECLARE v_old_desc VARCHAR(512);
    DECLARE v_old_qty DECIMAL(12,3);
    DECLARE v_old_price DECIMAL(14,2);
    DECLARE v_old_cost DECIMAL(14,2);
    DECLARE v_old_status VARCHAR(16);
    DECLARE v_status VARCHAR(16);
    DECLARE v_name VARCHAR(512);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_delta DECIMAL(12,3);
    DECLARE v_out JSON DEFAULT CAST('{}' AS JSON);
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(160);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT work_order_id, product_id, description, quantity, unit_price,
           unit_cost, install_status
      INTO v_work_order, v_product, v_old_desc, v_old_qty, v_old_price,
           v_old_cost, v_old_status
      FROM garage_app.work_order_products WHERE id = p_line FOR UPDATE;
    IF v_old_status IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order product line';
    END IF;
    CALL garage_api.assert_work_order_editable(v_work_order);
    SET v_status = COALESCE(p_install_status, v_old_status);
    IF v_status NOT IN ('to_order','waiting_install','installed') THEN
        SET v_msg = CONCAT('GM_PART_STATE: ', v_status,
                           ' (to_order|waiting_install|installed)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    IF v_old_status = 'installed' AND v_status <> 'installed' THEN
        SET v_msg = CONCAT('GM_PART_STATE: installed part cannot go back to ',
                           v_status, '; correct by reversal');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_unit_price IS NULL OR p_unit_price < 0
       OR (p_unit_cost IS NOT NULL AND p_unit_cost < 0) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_PRICE: price/cost must be >= 0';
    END IF;
    SET v_name = COALESCE(NULLIF(TRIM(p_description), ''), v_old_desc,
                          (SELECT name FROM garage_app.products
                            WHERE id = v_product));
    IF v_product IS NULL AND v_name IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT =
            'GM_LINE_NAME_REQUIRED: give a product or a name';
    END IF;
    SET v_cost = COALESCE(p_unit_cost, v_old_cost);

    IF v_product IS NOT NULL THEN
        IF v_old_status = 'installed' THEN
            -- Quantity change on an installed catalog part adjusts stock by
            -- the delta only; movement rows are never edited.
            SET v_delta = p_quantity - v_old_qty;
            IF v_delta > 0 THEN
                CALL garage_api.stock_out(v_product, v_delta, 'work_order',
                                          'work_order_product', p_line,
                                          p_confirm_negative, v_out);
                UPDATE garage_app.work_order_products
                   SET provisional_qty = provisional_qty
                       + CAST(JSON_VALUE(v_out, '$.provisional_qty')
                              AS DECIMAL(12,3))
                 WHERE id = p_line;
            ELSEIF v_delta < 0 THEN
                INSERT INTO garage_app.stock_movements(id, product_id,
                        movement_type, quantity_delta, unit_cost,
                        reference_type, reference_id, reason)
                VALUES (UUID(), v_product, 'reversal', -v_delta, v_old_cost,
                        'work_order_product', p_line, 'line quantity reduced');
                UPDATE garage_app.work_order_products
                   SET provisional_qty = GREATEST(provisional_qty + v_delta, 0)
                 WHERE id = p_line;
                SET v_out = JSON_OBJECT('balance_after',
                                        garage_api.stock_balance(v_product));
            END IF;
        ELSEIF v_status = 'installed' THEN
            CALL garage_api.stock_out(v_product, p_quantity, 'work_order',
                                      'work_order_product', p_line,
                                      p_confirm_negative, v_out);
            SET v_cost = COALESCE(p_unit_cost,
                CAST(JSON_VALUE(v_out, '$.unit_cost') AS DECIMAL(14,2)));
            UPDATE garage_app.work_order_products
               SET provisional_qty =
                   CAST(JSON_VALUE(v_out, '$.provisional_qty') AS DECIMAL(12,3))
             WHERE id = p_line;
        END IF;
    END IF;

    UPDATE garage_app.work_order_products
       SET description = v_name, quantity = p_quantity, unit_price = p_unit_price,
           unit_cost = v_cost, install_status = v_status,
           installed_at = IF(v_status = 'installed',
                             COALESCE(installed_at, NOW(6)), installed_at)
     WHERE id = p_line;
    CALL garage_api.log_event('work_order.product_updated', 'work_order',
        v_work_order,
        JSON_MERGE_PATCH(JSON_OBJECT('line_id', p_line,
            'old', JSON_OBJECT('description', v_old_desc, 'quantity', v_old_qty,
                               'unit_price', v_old_price,
                               'unit_cost', v_old_cost,
                               'install_status', v_old_status),
            'new', JSON_OBJECT('description', v_name, 'quantity', p_quantity,
                               'unit_price', p_unit_price,
                               'unit_cost', v_cost,
                               'install_status', v_status)), v_out),
        v_seq);
    SET p_result = JSON_MERGE_PATCH(
        JSON_OBJECT('id', p_line, 'description', v_name, 'name', v_name,
                    'quantity', p_quantity, 'unit_price', p_unit_price,
                    'unit_cost', v_cost, 'install_status', v_status), v_out);
    COMMIT;
END$$

-- ---------- 7. edit a service line (NULL worker/fee = clear them) ----------
DROP PROCEDURE IF EXISTS garage_api.update_work_order_service$$
CREATE PROCEDURE garage_api.update_work_order_service(
    IN p_line CHAR(36), IN p_description VARCHAR(512),
    IN p_quantity DECIMAL(12,3), IN p_customer_price DECIMAL(14,2),
    IN p_worker CHAR(36), IN p_worker_fee DECIMAL(14,2), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_work_order CHAR(36);
    DECLARE v_old_desc VARCHAR(512);
    DECLARE v_old_qty DECIMAL(12,3);
    DECLARE v_old_price DECIMAL(14,2);
    DECLARE v_old_worker CHAR(36);
    DECLARE v_old_fee DECIMAL(14,2);
    DECLARE v_old_total DECIMAL(14,2);
    DECLARE v_new_total DECIMAL(14,2);
    DECLARE v_seq BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    SELECT work_order_id, description, quantity, customer_price, worker_id,
           worker_fee
      INTO v_work_order, v_old_desc, v_old_qty, v_old_price, v_old_worker,
           v_old_fee
      FROM garage_app.work_order_services WHERE id = p_line FOR UPDATE;
    IF v_work_order IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order service line';
    END IF;
    CALL garage_api.assert_work_order_editable(v_work_order);
    IF NULLIF(TRIM(p_description), '') IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT =
            'GM_LINE_NAME_REQUIRED: service needs a name';
    END IF;
    IF p_quantity IS NULL OR p_quantity <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_QUANTITY: quantity must be > 0';
    END IF;
    IF p_customer_price IS NULL OR p_customer_price < 0
       OR (p_worker_fee IS NOT NULL AND p_worker_fee < 0) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'GM_PRICE: price/fee must be >= 0';
    END IF;

    -- Worker earnings follow the fee by delta entries, never by editing
    -- the original earning row.
    SET v_old_total = IF(v_old_worker IS NULL, 0,
                         COALESCE(v_old_fee, 0) * v_old_qty);
    SET v_new_total = IF(p_worker IS NULL, 0,
                         COALESCE(p_worker_fee, 0) * p_quantity);
    IF v_old_worker IS NOT NULL AND v_old_worker <=> p_worker THEN
        IF v_new_total - v_old_total <> 0 THEN
            INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount,
                    work_order_id, work_order_service_id, notes)
            VALUES (UUID(), p_worker, 'service', v_new_total - v_old_total,
                    v_work_order, p_line, 'service fee correction');
        END IF;
    ELSE
        IF v_old_worker IS NOT NULL AND v_old_total <> 0 THEN
            INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount,
                    work_order_id, work_order_service_id, notes)
            VALUES (UUID(), v_old_worker, 'service', -v_old_total,
                    v_work_order, p_line, 'service fee correction');
        END IF;
        IF p_worker IS NOT NULL AND v_new_total <> 0 THEN
            INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount,
                    work_order_id, work_order_service_id, notes)
            VALUES (UUID(), p_worker, 'service', v_new_total,
                    v_work_order, p_line, 'service fee correction');
        END IF;
    END IF;

    UPDATE garage_app.work_order_services
       SET description = p_description, quantity = p_quantity,
           customer_price = p_customer_price, worker_id = p_worker,
           worker_fee = p_worker_fee
     WHERE id = p_line;
    CALL garage_api.log_event('work_order.service_updated', 'work_order',
        v_work_order,
        JSON_OBJECT('line_id', p_line,
            'old', JSON_OBJECT('description', v_old_desc, 'quantity', v_old_qty,
                               'customer_price', v_old_price,
                               'worker_id', v_old_worker,
                               'worker_fee', v_old_fee),
            'new', JSON_OBJECT('description', p_description,
                               'quantity', p_quantity,
                               'customer_price', p_customer_price,
                               'worker_id', p_worker,
                               'worker_fee', p_worker_fee)),
        v_seq);
    SET p_result = JSON_OBJECT('id', p_line, 'description', p_description,
                               'quantity', p_quantity,
                               'customer_price', p_customer_price,
                               'worker_id', p_worker,
                               'worker_fee', p_worker_fee);
    COMMIT;
END$$

-- ---------- 8. delete a line (before approved invoice only) ----------
DROP PROCEDURE IF EXISTS garage_api.delete_work_order_line$$
CREATE PROCEDURE garage_api.delete_work_order_line(
    IN p_kind VARCHAR(16), IN p_line CHAR(36), OUT p_result JSON)
    MODIFIES SQL DATA
BEGIN
    DECLARE v_work_order CHAR(36);
    DECLARE v_product CHAR(36);
    DECLARE v_description VARCHAR(512);
    DECLARE v_qty DECIMAL(12,3);
    DECLARE v_cost DECIMAL(14,2);
    DECLARE v_status VARCHAR(16);
    DECLARE v_worker CHAR(36);
    DECLARE v_fee DECIMAL(14,2);
    DECLARE v_seq BIGINT;
    DECLARE v_msg VARCHAR(128);
    DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; RESIGNAL; END;
    START TRANSACTION;
    IF p_kind = 'product' THEN
        SELECT work_order_id, product_id, description, quantity, unit_cost,
               install_status
          INTO v_work_order, v_product, v_description, v_qty, v_cost, v_status
          FROM garage_app.work_order_products WHERE id = p_line FOR UPDATE;
        IF v_work_order IS NULL THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order product line';
        END IF;
        CALL garage_api.assert_work_order_editable(v_work_order);
        IF v_status = 'installed' AND v_product IS NOT NULL THEN
            INSERT INTO garage_app.stock_movements(id, product_id, movement_type,
                    quantity_delta, unit_cost, reference_type, reference_id, reason)
            VALUES (UUID(), v_product, 'reversal', v_qty, v_cost,
                    'work_order_product', p_line, 'line deleted');
        END IF;
        DELETE FROM garage_app.work_order_products WHERE id = p_line;
        CALL garage_api.log_event('work_order.product_deleted', 'work_order',
            v_work_order,
            JSON_OBJECT('line_id', p_line,
                'old', JSON_OBJECT('product_id', v_product,
                                   'description', v_description,
                                   'quantity', v_qty, 'unit_cost', v_cost,
                                   'install_status', v_status)),
            v_seq);
    ELSEIF p_kind = 'service' THEN
        SELECT work_order_id, description, quantity, worker_id, worker_fee
          INTO v_work_order, v_description, v_qty, v_worker, v_fee
          FROM garage_app.work_order_services WHERE id = p_line FOR UPDATE;
        IF v_work_order IS NULL THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'GM_NOT_FOUND: work order service line';
        END IF;
        CALL garage_api.assert_work_order_editable(v_work_order);
        IF v_worker IS NOT NULL AND COALESCE(v_fee, 0) * v_qty <> 0 THEN
            INSERT INTO garage_app.worker_earnings(id, worker_id, kind, amount,
                    work_order_id, work_order_service_id, notes)
            VALUES (UUID(), v_worker, 'service', -v_fee * v_qty,
                    v_work_order, p_line, 'service line deleted');
        END IF;
        DELETE FROM garage_app.work_order_services WHERE id = p_line;
        CALL garage_api.log_event('work_order.service_deleted', 'work_order',
            v_work_order,
            JSON_OBJECT('line_id', p_line,
                'old', JSON_OBJECT('description', v_description,
                                   'quantity', v_qty, 'worker_id', v_worker,
                                   'worker_fee', v_fee)),
            v_seq);
    ELSE
        SET v_msg = CONCAT('GM_LINE_KIND: ', p_kind, ' (product|service)');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    SET p_result = JSON_OBJECT('id', p_line, 'kind', p_kind, 'deleted', TRUE);
    COMMIT;
END$$

-- ---------- 9. invoice draft: free-name installed parts invoice too ----------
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
        SELECT UUID(), p_result_id, 'goods', COALESCE(w.description, p.name),
               w.quantity, w.unit_price, ROUND(w.quantity * w.unit_price, 2)
          FROM garage_app.work_order_products w
          LEFT JOIN garage_app.products p ON p.id = w.product_id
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

-- ---------- 10. job_card exposes the line name ----------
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
                                'description', p.description,
                                'product_name', pr.name,
                                'name', COALESCE(p.description, pr.name),
                                'quantity', p.quantity,
                                'unit_price', p.unit_price,
                                'unit_cost', p.unit_cost,
                                'provisional_qty', p.provisional_qty,
                                'install_status', p.install_status,
                                'installed_at', p.installed_at) AS y
                          FROM garage_app.work_order_products p
                          LEFT JOIN garage_app.products pr
                                 ON pr.id = p.product_id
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
                    'product_id', p.product_id, 'description', p.description,
                    'product_name', pr.name,
                    'name', COALESCE(p.description, pr.name),
                    'quantity', p.quantity, 'unit_price', p.unit_price,
                    'unit_cost', p.unit_cost,
                    'install_status', p.install_status,
                    'created_at', p.created_at) AS x
              FROM garage_app.work_order_products p
              LEFT JOIN garage_app.products pr ON pr.id = p.product_id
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

-- product_name now falls back to the free-text description; description/name
-- appended at the end (CREATE OR REPLACE VIEW cannot reorder columns).
CREATE OR REPLACE VIEW garage_ui.job_parts_waiting AS
SELECT p.id AS line_id, w.job_id, j.number AS job_number, j.year AS job_year,
       p.work_order_id, w.number AS work_order_number, w.year AS work_order_year,
       p.product_id, COALESCE(p.description, pr.name) AS product_name, pr.sku,
       p.quantity, p.unit_price, p.unit_cost, p.install_status, p.created_at,
       c.name AS customer_name, v.make, v.model, v.plate,
       p.description, COALESCE(p.description, pr.name) AS name
FROM garage_app.work_order_products p
LEFT JOIN garage_app.products pr ON pr.id = p.product_id
JOIN garage_app.work_orders w ON w.id = p.work_order_id
LEFT JOIN garage_app.jobs j ON j.id = w.job_id
JOIN garage_app.customers c ON c.id = w.customer_id
JOIN garage_app.vehicles v ON v.id = w.vehicle_id
WHERE p.install_status IN ('to_order','waiting_install')
ORDER BY p.created_at;

GRANT SELECT ON garage_ui.job_parts_waiting TO 'garage_ui'@'localhost';
GRANT EXECUTE ON garage_api.* TO 'garage_ui'@'localhost';

UPDATE garage_app.settings
   SET schema_version = GREATEST(schema_version, 8) WHERE id = 1;

-- Service catalog for the UI picker (name-only / new / from-database modes).
CREATE OR REPLACE VIEW garage_ui.services AS
SELECT id, name_ar, name_fr, default_price, description
FROM garage_app.services WHERE deleted_at IS NULL ORDER BY name_ar;
