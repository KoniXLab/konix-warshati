-- Garage Manager — MySQL 8 schema (migration 001)
-- Port of db/postgres/001_schema.sql. Same principle: the database owns
-- verification, events, calculations and procedures; the UI only calls
-- garage_api procedures and reads garage_ui views.
--
-- Design mapping PostgreSQL -> MySQL 8:
--   schemas app/api/ui      -> databases garage_app / garage_api / garage_ui
--                              (MySQL has no schemas separate from databases;
--                              cross-database InnoDB foreign keys are fine)
--   uuid                    -> CHAR(36) DEFAULT (UUID())
--   timestamptz             -> DATETIME(6) DEFAULT CURRENT_TIMESTAMP(6)
--                              (no timezone stored: server/session time zone
--                              must be Africa/Algiers, see README)
--   jsonb                   -> JSON ; text[] -> JSON array
--   boolean                 -> BOOLEAN ; numeric -> DECIMAL (same precision)
--   identity                -> BIGINT AUTO_INCREMENT
--   partial unique indexes  -> generated column (NULL when excluded) + UNIQUE
--   PL/pgSQL functions      -> stored procedures with OUT parameters, plus
--                              read-only stored functions where views need them
--   RAISE EXCEPTION 'GM_*'  -> SIGNAL SQLSTATE '45000' with the same GM_* code
--   SECURITY DEFINER        -> SQL SECURITY DEFINER (the MySQL default):
--                              routines/views run with their creator's rights,
--                              so create them as the owner account, never as
--                              the garage_ui user.
-- Requires MySQL 8.0.16+ (enforced CHECK constraints); 8.0.21+ recommended
-- (JSON_VALUE). utf8mb4 everywhere; the _ci collation makes plate/SKU/search
-- comparisons case-insensitive like the PostgreSQL upper()/ILIKE originals.

CREATE DATABASE IF NOT EXISTS garage_app
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS garage_api
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE DATABASE IF NOT EXISTS garage_ui
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

USE garage_app;

-- ---------- settings & numbering ----------
CREATE TABLE IF NOT EXISTS garage_app.settings (
    id               INT PRIMARY KEY CHECK (id = 1),
    workshop_name    VARCHAR(255) NOT NULL DEFAULT '',
    logo_path        VARCHAR(1024),
    rc               VARCHAR(64), nif VARCHAR(64), nis VARCHAR(64),
    language         VARCHAR(2) NOT NULL DEFAULT 'ar' CHECK (language IN ('ar','fr')),
    timezone         VARCHAR(64) NOT NULL DEFAULT 'Africa/Algiers',
    tva_services     DECIMAL(5,2) NOT NULL DEFAULT 0 CHECK (tva_services >= 0),
    tva_goods        DECIMAL(5,2) NOT NULL DEFAULT 0 CHECK (tva_goods >= 0),
    -- standard working hours per weekday, keys '0'..'6' (0=Sunday), values hours
    standard_hours   JSON NOT NULL
                     DEFAULT (CAST('{"0":8,"1":8,"2":8,"3":8,"4":8,"5":8,"6":0}' AS JSON)),
    week_start       INT NOT NULL DEFAULT 6 CHECK (week_start BETWEEN 0 AND 6),
    payment_methods  JSON NOT NULL
                     DEFAULT (CAST('["cash","transfer","cheque","other"]' AS JSON)),
    backup_destination VARCHAR(1024),
    backup_keep      INT NOT NULL DEFAULT 14 CHECK (backup_keep >= 1),
    owner_password_hash VARCHAR(255),
    schema_version   INT NOT NULL DEFAULT 1,
    updated_at       DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
) ENGINE=InnoDB;
INSERT IGNORE INTO garage_app.settings(id) VALUES (1);

CREATE TABLE IF NOT EXISTS garage_app.number_sequences (
    series      VARCHAR(64) NOT NULL,
    year        INT NOT NULL,
    last_number BIGINT NOT NULL DEFAULT 0,
    PRIMARY KEY (series, year)
) ENGINE=InnoDB;

-- ---------- master data ----------
CREATE TABLE IF NOT EXISTS garage_app.customers (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    name VARCHAR(255) NOT NULL CHECK (TRIM(name) <> ''),
    phone VARCHAR(64), address TEXT, notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6),
    INDEX customers_phone_idx (phone),
    INDEX customers_name_idx (name)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.vehicles (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    customer_id CHAR(36) NOT NULL,
    make VARCHAR(128) NOT NULL, model VARCHAR(128) NOT NULL,
    year INT CHECK (year BETWEEN 1950 AND 2100),
    plate VARCHAR(64) NOT NULL CHECK (TRIM(plate) <> ''),
    vin VARCHAR(64), engine VARCHAR(128), notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6),
    -- partial unique index (plate unique among non-deleted) via generated column
    plate_active VARCHAR(64) GENERATED ALWAYS AS
        (IF(deleted_at IS NULL, UPPER(plate), NULL)) STORED,
    UNIQUE KEY vehicles_plate_uniq (plate_active),
    INDEX vehicles_customer_idx (customer_id),
    CONSTRAINT fk_vehicles_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.suppliers (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    name VARCHAR(255) NOT NULL, phone VARCHAR(64), address TEXT, notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.services (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    name_ar VARCHAR(255) NOT NULL, name_fr VARCHAR(255),
    default_price DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (default_price >= 0), -- HT
    description TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.products (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    name VARCHAR(255) NOT NULL, sku VARCHAR(128),
    default_purchase_price DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (default_purchase_price >= 0),
    last_purchase_price    DECIMAL(14,2) CHECK (last_purchase_price >= 0),
    sale_price DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (sale_price >= 0), -- HT
    min_stock DECIMAL(12,3) NOT NULL DEFAULT 0 CHECK (min_stock >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6),
    sku_active VARCHAR(128) GENERATED ALWAYS AS
        (IF(sku IS NOT NULL AND deleted_at IS NULL, sku, NULL)) STORED,
    UNIQUE KEY products_sku_uniq (sku_active)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.workers (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    name VARCHAR(255) NOT NULL, phone VARCHAR(64),
    started_on DATE, ended_on DATE,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6),
    CHECK (ended_on IS NULL OR started_on IS NULL OR ended_on >= started_on)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.worker_pay_rates (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    worker_id CHAR(36) NOT NULL,
    effective_from DATE NOT NULL,
    pay_type VARCHAR(16) NOT NULL CHECK (pay_type IN ('daily','per_service','monthly')),
    pay_rate DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (pay_rate >= 0),
    overtime_hourly DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (overtime_hourly >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_pay_rate (worker_id, effective_from),
    CONSTRAINT fk_pay_rates_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.worker_attendance (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    worker_id CHAR(36) NOT NULL,
    work_date DATE NOT NULL,
    status VARCHAR(16) NOT NULL CHECK (status IN
        ('present','absent','half_day','paid_leave','unpaid_leave','rest')),
    check_in  DATETIME(6),
    check_out DATETIME(6),
    overtime_hours_override DECIMAL(6,2) CHECK (overtime_hours_override >= 0),
    notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_attendance (worker_id, work_date),
    CHECK (check_out IS NULL OR check_in IS NULL OR check_out > check_in),
    CHECK (status NOT IN ('present','half_day') OR check_in IS NOT NULL),
    CHECK (status IN ('present','half_day') OR (check_in IS NULL AND check_out IS NULL)),
    CONSTRAINT fk_attendance_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.worker_earnings (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    worker_id CHAR(36) NOT NULL,
    kind VARCHAR(16) NOT NULL CHECK (kind IN ('service','bonus')),
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    work_order_id CHAR(36),
    earned_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_earnings_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.worker_payments (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    worker_id CHAR(36) NOT NULL,
    paid_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    kind VARCHAR(16) NOT NULL CHECK (kind IN ('advance','payment')),
    method VARCHAR(32) NOT NULL DEFAULT 'cash',
    notes TEXT,
    reversal_of CHAR(36),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_worker_payments_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id),
    CONSTRAINT fk_worker_payments_reversal FOREIGN KEY (reversal_of)
        REFERENCES garage_app.worker_payments(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.worker_monthly_statements (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    worker_id CHAR(36) NOT NULL,
    month DATE NOT NULL CHECK (DAY(month) = 1),
    pay_type VARCHAR(16) NOT NULL,
    base_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
    absence_deduction DECIMAL(14,2) NOT NULL DEFAULT 0,
    overtime_hours DECIMAL(8,2) NOT NULL DEFAULT 0,
    overtime_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
    bonuses DECIMAL(14,2) NOT NULL DEFAULT 0,
    taken DECIMAL(14,2) NOT NULL DEFAULT 0,
    remaining DECIMAL(14,2) NOT NULL DEFAULT 0,
    detail JSON NOT NULL DEFAULT (CAST('{}' AS JSON)),
    closed_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_statement (worker_id, month),
    CONSTRAINT fk_statements_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

-- ---------- appointments & work orders ----------
CREATE TABLE IF NOT EXISTS garage_app.appointments (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    customer_id CHAR(36) NOT NULL,
    vehicle_id  CHAR(36) NOT NULL,
    starts_at DATETIME(6) NOT NULL,
    duration_minutes INT CHECK (duration_minutes > 0), -- optional
    reason TEXT,
    priority VARCHAR(16) NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal','urgent')),
    status VARCHAR(16) NOT NULL DEFAULT 'booked' CHECK (status IN
        ('booked','arrived','in_repair','completed','postponed','cancelled','no_show')),
    queue_position INT,
    work_order_id CHAR(36),
    notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    INDEX appointments_starts_idx (starts_at, status),
    CONSTRAINT fk_appointments_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id),
    CONSTRAINT fk_appointments_vehicle FOREIGN KEY (vehicle_id)
        REFERENCES garage_app.vehicles(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.appointment_history (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    appointment_id CHAR(36) NOT NULL,
    action VARCHAR(64) NOT NULL,
    old_starts_at DATETIME(6), new_starts_at DATETIME(6),
    reason TEXT,
    requested_by VARCHAR(16) CHECK (requested_by IN ('customer','workshop')),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_appt_history_appointment FOREIGN KEY (appointment_id)
        REFERENCES garage_app.appointments(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.work_orders (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    number BIGINT NOT NULL, year INT NOT NULL,
    customer_id CHAR(36) NOT NULL,
    vehicle_id  CHAR(36) NOT NULL,
    appointment_id CHAR(36),
    received_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    odometer_in INT CHECK (odometer_in >= 0),
    odometer_out INT CHECK (odometer_out >= 0),
    priority VARCHAR(16) NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal','urgent')),
    status VARCHAR(16) NOT NULL DEFAULT 'in_repair' CHECK (status IN
        ('open','in_repair','waiting_part','ready','delivered','cancelled')),
    ready_at DATETIME(6), delivered_at DATETIME(6), closed_at DATETIME(6),
    notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    updated_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_work_order_number (year, number),
    CHECK (odometer_out IS NULL OR odometer_in IS NULL OR odometer_out >= odometer_in),
    CONSTRAINT fk_work_orders_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id),
    CONSTRAINT fk_work_orders_vehicle FOREIGN KEY (vehicle_id)
        REFERENCES garage_app.vehicles(id),
    CONSTRAINT fk_work_orders_appointment FOREIGN KEY (appointment_id)
        REFERENCES garage_app.appointments(id)
) ENGINE=InnoDB;

ALTER TABLE garage_app.appointments
    ADD CONSTRAINT appointments_work_order_fk
    FOREIGN KEY (work_order_id) REFERENCES garage_app.work_orders(id);
ALTER TABLE garage_app.worker_earnings
    ADD CONSTRAINT worker_earnings_work_order_fk
    FOREIGN KEY (work_order_id) REFERENCES garage_app.work_orders(id);

CREATE TABLE IF NOT EXISTS garage_app.work_order_workers (
    work_order_id CHAR(36) NOT NULL,
    worker_id CHAR(36) NOT NULL,
    `role` VARCHAR(64),
    assigned_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    PRIMARY KEY (work_order_id, worker_id),
    CONSTRAINT fk_wo_workers_order FOREIGN KEY (work_order_id)
        REFERENCES garage_app.work_orders(id),
    CONSTRAINT fk_wo_workers_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.work_order_services (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    work_order_id CHAR(36) NOT NULL,
    service_id CHAR(36),
    description VARCHAR(512) NOT NULL,
    quantity DECIMAL(12,3) NOT NULL DEFAULT 1 CHECK (quantity > 0),
    customer_price DECIMAL(14,2) NOT NULL CHECK (customer_price >= 0), -- HT snapshot
    worker_id CHAR(36),
    worker_fee DECIMAL(14,2) CHECK (worker_fee >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_wo_services_order FOREIGN KEY (work_order_id)
        REFERENCES garage_app.work_orders(id),
    CONSTRAINT fk_wo_services_service FOREIGN KEY (service_id)
        REFERENCES garage_app.services(id),
    CONSTRAINT fk_wo_services_worker FOREIGN KEY (worker_id)
        REFERENCES garage_app.workers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.work_order_products (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    work_order_id CHAR(36) NOT NULL,
    product_id CHAR(36) NOT NULL,
    quantity DECIMAL(12,3) NOT NULL CHECK (quantity > 0),
    unit_price DECIMAL(14,2) NOT NULL CHECK (unit_price >= 0), -- HT snapshot
    unit_cost DECIMAL(14,2) NOT NULL CHECK (unit_cost >= 0),   -- last purchase price snapshot
    provisional_qty DECIMAL(12,3) NOT NULL DEFAULT 0 CHECK (provisional_qty >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_wo_products_order FOREIGN KEY (work_order_id)
        REFERENCES garage_app.work_orders(id),
    CONSTRAINT fk_wo_products_product FOREIGN KEY (product_id)
        REFERENCES garage_app.products(id)
) ENGINE=InnoDB;

-- ---------- purchases, sales, stock ----------
CREATE TABLE IF NOT EXISTS garage_app.purchases (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    number BIGINT NOT NULL, year INT NOT NULL,
    supplier_id CHAR(36) NOT NULL,
    purchased_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    total DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (total >= 0),
    status VARCHAR(16) NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','cancelled')),
    notes TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_purchase_number (year, number),
    CONSTRAINT fk_purchases_supplier FOREIGN KEY (supplier_id)
        REFERENCES garage_app.suppliers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.purchase_items (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    purchase_id CHAR(36) NOT NULL,
    product_id CHAR(36) NOT NULL,
    quantity DECIMAL(12,3) NOT NULL CHECK (quantity > 0),
    unit_cost DECIMAL(14,2) NOT NULL CHECK (unit_cost >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_purchase_items_purchase FOREIGN KEY (purchase_id)
        REFERENCES garage_app.purchases(id),
    CONSTRAINT fk_purchase_items_product FOREIGN KEY (product_id)
        REFERENCES garage_app.products(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.sales (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    number BIGINT NOT NULL, year INT NOT NULL,
    customer_id CHAR(36),
    sold_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    total DECIMAL(14,2) NOT NULL DEFAULT 0 CHECK (total >= 0),
    status VARCHAR(16) NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','cancelled')),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    UNIQUE KEY uq_sale_number (year, number),
    CONSTRAINT fk_sales_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.sale_items (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    sale_id CHAR(36) NOT NULL,
    product_id CHAR(36) NOT NULL,
    quantity DECIMAL(12,3) NOT NULL CHECK (quantity > 0),
    unit_price DECIMAL(14,2) NOT NULL CHECK (unit_price >= 0),
    unit_cost DECIMAL(14,2) NOT NULL CHECK (unit_cost >= 0),
    provisional_qty DECIMAL(12,3) NOT NULL DEFAULT 0 CHECK (provisional_qty >= 0),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_sale_items_sale FOREIGN KEY (sale_id)
        REFERENCES garage_app.sales(id),
    CONSTRAINT fk_sale_items_product FOREIGN KEY (product_id)
        REFERENCES garage_app.products(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.stock_movements (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    product_id CHAR(36) NOT NULL,
    movement_type VARCHAR(16) NOT NULL CHECK (movement_type IN
        ('purchase','sale','work_order','return','adjustment','reversal')),
    quantity_delta DECIMAL(12,3) NOT NULL CHECK (quantity_delta <> 0),
    unit_cost DECIMAL(14,2) CHECK (unit_cost >= 0),
    reference_type VARCHAR(64), reference_id CHAR(36),
    reason TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    INDEX stock_movements_product_idx (product_id, created_at),
    CONSTRAINT fk_stock_movements_product FOREIGN KEY (product_id)
        REFERENCES garage_app.products(id)
) ENGINE=InnoDB;

-- ---------- money & invoices ----------
CREATE TABLE IF NOT EXISTS garage_app.invoices (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    number BIGINT, year INT,
    customer_id CHAR(36) NOT NULL,
    work_order_id CHAR(36),
    sale_id CHAR(36),
    issued_at DATETIME(6),
    with_tva BOOLEAN NOT NULL DEFAULT FALSE, -- default: without TVA
    tva_services_rate DECIMAL(5,2), tva_goods_rate DECIMAL(5,2),
    total_ht DECIMAL(14,2) NOT NULL DEFAULT 0,
    tva_services_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
    tva_goods_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
    total_ttc DECIMAL(14,2) NOT NULL DEFAULT 0,
    status VARCHAR(16) NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','approved','credited')),
    corrects_invoice_id CHAR(36),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    -- partial unique index (number unique per year when present)
    number_key VARCHAR(32) GENERATED ALWAYS AS
        (IF(number IS NOT NULL, CONCAT(year, '-', number), NULL)) STORED,
    UNIQUE KEY invoices_number_uniq (number_key),
    CHECK (work_order_id IS NOT NULL OR sale_id IS NOT NULL OR corrects_invoice_id IS NOT NULL),
    CHECK (status = 'draft' OR (number IS NOT NULL AND year IS NOT NULL AND issued_at IS NOT NULL)),
    CONSTRAINT fk_invoices_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id),
    CONSTRAINT fk_invoices_work_order FOREIGN KEY (work_order_id)
        REFERENCES garage_app.work_orders(id),
    CONSTRAINT fk_invoices_sale FOREIGN KEY (sale_id)
        REFERENCES garage_app.sales(id),
    CONSTRAINT fk_invoices_corrects FOREIGN KEY (corrects_invoice_id)
        REFERENCES garage_app.invoices(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.invoice_items (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    invoice_id CHAR(36) NOT NULL,
    kind VARCHAR(16) NOT NULL CHECK (kind IN ('service','goods')),
    description VARCHAR(512) NOT NULL,
    quantity DECIMAL(12,3) NOT NULL CHECK (quantity <> 0),
    unit_price_ht DECIMAL(14,2) NOT NULL,
    tva_rate DECIMAL(5,2) NOT NULL DEFAULT 0,
    line_ht DECIMAL(14,2) NOT NULL,
    line_tva DECIMAL(14,2) NOT NULL DEFAULT 0,
    CONSTRAINT fk_invoice_items_invoice FOREIGN KEY (invoice_id)
        REFERENCES garage_app.invoices(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.customer_payments (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    customer_id CHAR(36) NOT NULL,
    paid_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    method VARCHAR(32) NOT NULL DEFAULT 'cash',
    notes TEXT,
    reversal_of CHAR(36),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_customer_payments_customer FOREIGN KEY (customer_id)
        REFERENCES garage_app.customers(id),
    CONSTRAINT fk_customer_payments_reversal FOREIGN KEY (reversal_of)
        REFERENCES garage_app.customer_payments(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.customer_payment_allocations (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    payment_id CHAR(36) NOT NULL,
    invoice_id CHAR(36) NOT NULL,
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    UNIQUE KEY uq_allocation (payment_id, invoice_id),
    CONSTRAINT fk_allocations_payment FOREIGN KEY (payment_id)
        REFERENCES garage_app.customer_payments(id),
    CONSTRAINT fk_allocations_invoice FOREIGN KEY (invoice_id)
        REFERENCES garage_app.invoices(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.supplier_payments (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    supplier_id CHAR(36) NOT NULL,
    purchase_id CHAR(36),
    paid_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    method VARCHAR(32) NOT NULL DEFAULT 'cash',
    notes TEXT,
    reversal_of CHAR(36),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_supplier_payments_supplier FOREIGN KEY (supplier_id)
        REFERENCES garage_app.suppliers(id),
    CONSTRAINT fk_supplier_payments_purchase FOREIGN KEY (purchase_id)
        REFERENCES garage_app.purchases(id),
    CONSTRAINT fk_supplier_payments_reversal FOREIGN KEY (reversal_of)
        REFERENCES garage_app.supplier_payments(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.expenses (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    category VARCHAR(128) NOT NULL,
    spent_on DATE NOT NULL DEFAULT (CURRENT_DATE),
    amount DECIMAL(14,2) NOT NULL CHECK (amount > 0),
    notes TEXT,
    reversal_of CHAR(36),
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    CONSTRAINT fk_expenses_reversal FOREIGN KEY (reversal_of)
        REFERENCES garage_app.expenses(id)
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS garage_app.attachments (
    id CHAR(36) PRIMARY KEY DEFAULT (UUID()),
    owner_type VARCHAR(16) NOT NULL CHECK (owner_type IN
        ('customer','vehicle','work_order','product','purchase')),
    owner_id CHAR(36) NOT NULL,
    file_path VARCHAR(1024) NOT NULL, mime_type VARCHAR(128),
    size_bytes BIGINT CHECK (size_bytes >= 0),
    sha256 CHAR(64) NOT NULL CHECK (REGEXP_LIKE(sha256, '^[0-9a-f]{64}$')),
    description TEXT,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    deleted_at DATETIME(6)
) ENGINE=InnoDB;

-- ---------- events: the single audit trail ----------
CREATE TABLE IF NOT EXISTS garage_app.domain_events (
    seq BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
    event_type VARCHAR(64) NOT NULL,
    entity_type VARCHAR(64) NOT NULL,
    entity_id CHAR(36),
    payload JSON NOT NULL DEFAULT (CAST('{}' AS JSON)), -- old and new values
    prev_hash CHAR(64) NOT NULL,
    hash CHAR(64) NOT NULL,
    created_at DATETIME(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    INDEX domain_events_entity_idx (entity_type, entity_id, seq)
) ENGINE=InnoDB;
