-- Garage Manager — PostgreSQL schema (migration 001)
-- Principle: the database owns verification, events, calculations and procedures.
-- The UI only calls api.* procedures and reads ui.* views.
BEGIN;

-- gen_random_uuid() and sha256() are core PostgreSQL; no extension needed.
CREATE SCHEMA IF NOT EXISTS app;
CREATE SCHEMA IF NOT EXISTS api;
CREATE SCHEMA IF NOT EXISTS ui;

-- ---------- settings & numbering ----------
CREATE TABLE app.settings (
    id               int PRIMARY KEY CHECK (id = 1),
    workshop_name    text NOT NULL DEFAULT '',
    logo_path        text,
    rc               text, nif text, nis text,
    language         text NOT NULL DEFAULT 'ar' CHECK (language IN ('ar','fr')),
    timezone         text NOT NULL DEFAULT 'Africa/Algiers',
    tva_services     numeric(5,2) NOT NULL DEFAULT 0 CHECK (tva_services >= 0),
    tva_goods        numeric(5,2) NOT NULL DEFAULT 0 CHECK (tva_goods >= 0),
    -- standard working hours per weekday, keys '0'..'6' (0=Sunday), values hours
    standard_hours   jsonb NOT NULL DEFAULT '{"0":8,"1":8,"2":8,"3":8,"4":8,"5":8,"6":0}'::jsonb,
    week_start       int NOT NULL DEFAULT 6 CHECK (week_start BETWEEN 0 AND 6),
    payment_methods  text[] NOT NULL DEFAULT ARRAY['cash','transfer','cheque','other'],
    backup_destination text,
    backup_keep      int NOT NULL DEFAULT 14 CHECK (backup_keep >= 1),
    owner_password_hash text,
    schema_version   int NOT NULL DEFAULT 1,
    updated_at       timestamptz NOT NULL DEFAULT now()
);
INSERT INTO app.settings(id) VALUES (1) ON CONFLICT DO NOTHING;

CREATE TABLE app.number_sequences (
    series      text NOT NULL,
    year        int  NOT NULL,
    last_number bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (series, year)
);

-- ---------- master data ----------
CREATE TABLE app.customers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL CHECK (btrim(name) <> ''),
    phone text, address text, notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);
CREATE INDEX customers_phone_idx ON app.customers(phone) WHERE deleted_at IS NULL;
CREATE INDEX customers_name_idx  ON app.customers(lower(name)) WHERE deleted_at IS NULL;

CREATE TABLE app.vehicles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    make text NOT NULL, model text NOT NULL,
    year int CHECK (year BETWEEN 1950 AND 2100),
    plate text NOT NULL CHECK (btrim(plate) <> ''),
    vin text, engine text, notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);
CREATE UNIQUE INDEX vehicles_plate_uniq ON app.vehicles(upper(plate)) WHERE deleted_at IS NULL;
CREATE INDEX vehicles_customer_idx ON app.vehicles(customer_id);

CREATE TABLE app.suppliers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL, phone text, address text, notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);

CREATE TABLE app.services (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name_ar text NOT NULL, name_fr text,
    default_price numeric(14,2) NOT NULL DEFAULT 0 CHECK (default_price >= 0), -- HT
    description text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);

CREATE TABLE app.products (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL, sku text,
    default_purchase_price numeric(14,2) NOT NULL DEFAULT 0 CHECK (default_purchase_price >= 0),
    last_purchase_price    numeric(14,2) CHECK (last_purchase_price >= 0),
    sale_price numeric(14,2) NOT NULL DEFAULT 0 CHECK (sale_price >= 0), -- HT
    min_stock numeric(12,3) NOT NULL DEFAULT 0 CHECK (min_stock >= 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);
CREATE UNIQUE INDEX products_sku_uniq ON app.products(sku) WHERE sku IS NOT NULL AND deleted_at IS NULL;

CREATE TABLE app.workers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL, phone text,
    started_on date, ended_on date,
    active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz,
    CHECK (ended_on IS NULL OR started_on IS NULL OR ended_on >= started_on)
);

CREATE TABLE app.worker_pay_rates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    effective_from date NOT NULL,
    pay_type text NOT NULL CHECK (pay_type IN ('daily','per_service','monthly')),
    pay_rate numeric(14,2) NOT NULL DEFAULT 0 CHECK (pay_rate >= 0),
    overtime_hourly numeric(14,2) NOT NULL DEFAULT 0 CHECK (overtime_hourly >= 0),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (worker_id, effective_from)
);

CREATE TABLE app.worker_attendance (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    work_date date NOT NULL,
    status text NOT NULL CHECK (status IN
        ('present','absent','half_day','paid_leave','unpaid_leave','rest')),
    check_in  timestamptz,
    check_out timestamptz,
    overtime_hours_override numeric(6,2) CHECK (overtime_hours_override >= 0),
    notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (worker_id, work_date),
    CHECK (check_out IS NULL OR check_in IS NULL OR check_out > check_in),
    CHECK (status NOT IN ('present','half_day') OR check_in IS NOT NULL),
    CHECK (status IN ('present','half_day') OR (check_in IS NULL AND check_out IS NULL))
);

CREATE TABLE app.worker_earnings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    kind text NOT NULL CHECK (kind IN ('service','bonus')),
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    work_order_id uuid,
    earned_on date NOT NULL DEFAULT CURRENT_DATE,
    notes text,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.worker_payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    paid_on date NOT NULL DEFAULT CURRENT_DATE,
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    kind text NOT NULL CHECK (kind IN ('advance','payment')),
    method text NOT NULL DEFAULT 'cash',
    notes text,
    reversal_of uuid REFERENCES app.worker_payments(id),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.worker_monthly_statements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    month date NOT NULL CHECK (month = date_trunc('month', month)::date),
    pay_type text NOT NULL,
    base_amount numeric(14,2) NOT NULL DEFAULT 0,
    absence_deduction numeric(14,2) NOT NULL DEFAULT 0,
    overtime_hours numeric(8,2) NOT NULL DEFAULT 0,
    overtime_amount numeric(14,2) NOT NULL DEFAULT 0,
    bonuses numeric(14,2) NOT NULL DEFAULT 0,
    taken numeric(14,2) NOT NULL DEFAULT 0,
    remaining numeric(14,2) NOT NULL DEFAULT 0,
    detail jsonb NOT NULL DEFAULT '{}'::jsonb,
    closed_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (worker_id, month)
);

-- ---------- appointments & work orders ----------
CREATE TABLE app.appointments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    vehicle_id  uuid NOT NULL REFERENCES app.vehicles(id),
    starts_at timestamptz NOT NULL,
    duration_minutes int CHECK (duration_minutes > 0), -- optional
    reason text,
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal','urgent')),
    status text NOT NULL DEFAULT 'booked' CHECK (status IN
        ('booked','arrived','in_repair','completed','postponed','cancelled','no_show')),
    queue_position int,
    work_order_id uuid,
    notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX appointments_starts_idx ON app.appointments(starts_at) WHERE status IN ('booked','arrived');

CREATE TABLE app.appointment_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    appointment_id uuid NOT NULL REFERENCES app.appointments(id),
    action text NOT NULL,
    old_starts_at timestamptz, new_starts_at timestamptz,
    reason text, requested_by text CHECK (requested_by IN ('customer','workshop')),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.work_orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    number bigint NOT NULL, year int NOT NULL,
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    vehicle_id  uuid NOT NULL REFERENCES app.vehicles(id),
    appointment_id uuid REFERENCES app.appointments(id),
    received_at timestamptz NOT NULL DEFAULT now(),
    odometer_in int CHECK (odometer_in >= 0),
    odometer_out int CHECK (odometer_out >= 0),
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('normal','urgent')),
    status text NOT NULL DEFAULT 'in_repair' CHECK (status IN
        ('open','in_repair','waiting_part','ready','delivered','cancelled')),
    ready_at timestamptz, delivered_at timestamptz, closed_at timestamptz,
    notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (year, number),
    CHECK (odometer_out IS NULL OR odometer_in IS NULL OR odometer_out >= odometer_in)
);
ALTER TABLE app.appointments
    ADD CONSTRAINT appointments_work_order_fk
    FOREIGN KEY (work_order_id) REFERENCES app.work_orders(id);
ALTER TABLE app.worker_earnings
    ADD CONSTRAINT worker_earnings_work_order_fk
    FOREIGN KEY (work_order_id) REFERENCES app.work_orders(id);

CREATE TABLE app.work_order_workers (
    work_order_id uuid NOT NULL REFERENCES app.work_orders(id),
    worker_id uuid NOT NULL REFERENCES app.workers(id),
    role text,
    assigned_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (work_order_id, worker_id)
);

CREATE TABLE app.work_order_services (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    work_order_id uuid NOT NULL REFERENCES app.work_orders(id),
    service_id uuid REFERENCES app.services(id),
    description text NOT NULL,
    quantity numeric(12,3) NOT NULL DEFAULT 1 CHECK (quantity > 0),
    customer_price numeric(14,2) NOT NULL CHECK (customer_price >= 0), -- HT snapshot
    worker_id uuid REFERENCES app.workers(id),
    worker_fee numeric(14,2) CHECK (worker_fee >= 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.work_order_products (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    work_order_id uuid NOT NULL REFERENCES app.work_orders(id),
    product_id uuid NOT NULL REFERENCES app.products(id),
    quantity numeric(12,3) NOT NULL CHECK (quantity > 0),
    unit_price numeric(14,2) NOT NULL CHECK (unit_price >= 0), -- HT snapshot
    unit_cost numeric(14,2) NOT NULL CHECK (unit_cost >= 0),   -- last purchase price snapshot
    provisional_qty numeric(12,3) NOT NULL DEFAULT 0 CHECK (provisional_qty >= 0),
    -- Exact provisional repricing across several covering purchases:
    -- unit_cost = ((quantity - cost_covered_qty) * cost_base
    --              + cost_covered_value) / quantity
    cost_base numeric(14,2),
    cost_covered_qty numeric(12,3) NOT NULL DEFAULT 0 CHECK (cost_covered_qty >= 0),
    cost_covered_value numeric(18,4) NOT NULL DEFAULT 0 CHECK (cost_covered_value >= 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

-- ---------- purchases, sales, stock ----------
CREATE TABLE app.purchases (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    number bigint NOT NULL, year int NOT NULL,
    supplier_id uuid NOT NULL REFERENCES app.suppliers(id),
    purchased_on date NOT NULL DEFAULT CURRENT_DATE,
    total numeric(14,2) NOT NULL DEFAULT 0 CHECK (total >= 0),
    status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','cancelled')),
    notes text,
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (year, number)
);

CREATE TABLE app.purchase_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    purchase_id uuid NOT NULL REFERENCES app.purchases(id),
    product_id uuid NOT NULL REFERENCES app.products(id),
    quantity numeric(12,3) NOT NULL CHECK (quantity > 0),
    unit_cost numeric(14,2) NOT NULL CHECK (unit_cost >= 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.sales (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    number bigint NOT NULL, year int NOT NULL,
    customer_id uuid REFERENCES app.customers(id),
    sold_on date NOT NULL DEFAULT CURRENT_DATE,
    total numeric(14,2) NOT NULL DEFAULT 0 CHECK (total >= 0),
    status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','cancelled')),
    created_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (year, number)
);

CREATE TABLE app.sale_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    sale_id uuid NOT NULL REFERENCES app.sales(id),
    product_id uuid NOT NULL REFERENCES app.products(id),
    quantity numeric(12,3) NOT NULL CHECK (quantity > 0),
    unit_price numeric(14,2) NOT NULL CHECK (unit_price >= 0),
    unit_cost numeric(14,2) NOT NULL CHECK (unit_cost >= 0),
    provisional_qty numeric(12,3) NOT NULL DEFAULT 0 CHECK (provisional_qty >= 0),
    cost_base numeric(14,2),
    cost_covered_qty numeric(12,3) NOT NULL DEFAULT 0 CHECK (cost_covered_qty >= 0),
    cost_covered_value numeric(18,4) NOT NULL DEFAULT 0 CHECK (cost_covered_value >= 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.stock_movements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    product_id uuid NOT NULL REFERENCES app.products(id),
    movement_type text NOT NULL CHECK (movement_type IN
        ('purchase','sale','work_order','return','adjustment','reversal')),
    quantity_delta numeric(12,3) NOT NULL CHECK (quantity_delta <> 0),
    unit_cost numeric(14,2) CHECK (unit_cost >= 0),
    reference_type text, reference_id uuid,
    reason text,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX stock_movements_product_idx ON app.stock_movements(product_id, created_at);

-- ---------- money & invoices ----------
CREATE TABLE app.invoices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    number bigint, year int,
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    work_order_id uuid REFERENCES app.work_orders(id),
    sale_id uuid REFERENCES app.sales(id),
    issued_at timestamptz,
    with_tva boolean NOT NULL DEFAULT false, -- default: without TVA
    tva_services_rate numeric(5,2), tva_goods_rate numeric(5,2),
    total_ht numeric(14,2) NOT NULL DEFAULT 0,
    tva_services_amount numeric(14,2) NOT NULL DEFAULT 0,
    tva_goods_amount numeric(14,2) NOT NULL DEFAULT 0,
    total_ttc numeric(14,2) NOT NULL DEFAULT 0,
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','approved','credited')),
    corrects_invoice_id uuid REFERENCES app.invoices(id),
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK (work_order_id IS NOT NULL OR sale_id IS NOT NULL OR corrects_invoice_id IS NOT NULL),
    CHECK (status = 'draft' OR (number IS NOT NULL AND year IS NOT NULL AND issued_at IS NOT NULL))
);
CREATE UNIQUE INDEX invoices_number_uniq ON app.invoices(year, number) WHERE number IS NOT NULL;

CREATE TABLE app.invoice_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    invoice_id uuid NOT NULL REFERENCES app.invoices(id),
    kind text NOT NULL CHECK (kind IN ('service','goods')),
    description text NOT NULL,
    quantity numeric(12,3) NOT NULL CHECK (quantity <> 0),
    unit_price_ht numeric(14,2) NOT NULL,
    tva_rate numeric(5,2) NOT NULL DEFAULT 0,
    line_ht numeric(14,2) NOT NULL,
    line_tva numeric(14,2) NOT NULL DEFAULT 0
);

CREATE TABLE app.customer_payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    customer_id uuid NOT NULL REFERENCES app.customers(id),
    paid_on date NOT NULL DEFAULT CURRENT_DATE,
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    method text NOT NULL DEFAULT 'cash',
    notes text,
    reversal_of uuid REFERENCES app.customer_payments(id),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.customer_payment_allocations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    payment_id uuid NOT NULL REFERENCES app.customer_payments(id),
    invoice_id uuid NOT NULL REFERENCES app.invoices(id),
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    UNIQUE (payment_id, invoice_id)
);

CREATE TABLE app.supplier_payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    supplier_id uuid NOT NULL REFERENCES app.suppliers(id),
    purchase_id uuid REFERENCES app.purchases(id),
    paid_on date NOT NULL DEFAULT CURRENT_DATE,
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    method text NOT NULL DEFAULT 'cash',
    notes text,
    reversal_of uuid REFERENCES app.supplier_payments(id),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.expenses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    category text NOT NULL,
    spent_on date NOT NULL DEFAULT CURRENT_DATE,
    amount numeric(14,2) NOT NULL CHECK (amount > 0),
    notes text,
    reversal_of uuid REFERENCES app.expenses(id),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE app.attachments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_type text NOT NULL CHECK (owner_type IN ('customer','vehicle','work_order','product','purchase')),
    owner_id uuid NOT NULL,
    file_path text NOT NULL, mime_type text,
    size_bytes bigint CHECK (size_bytes >= 0),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    description text,
    created_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz
);

-- ---------- events: the single audit trail ----------
CREATE TABLE app.domain_events (
    seq bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type text NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid,
    payload jsonb NOT NULL DEFAULT '{}'::jsonb, -- old and new values
    prev_hash text NOT NULL,
    hash text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX domain_events_entity_idx ON app.domain_events(entity_type, entity_id, seq);

UPDATE app.settings SET schema_version = GREATEST(schema_version, 1) WHERE id = 1;

COMMIT;
