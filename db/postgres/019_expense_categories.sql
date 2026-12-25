-- 019: predefined expense categories (dear, 19 Dec 2026).
-- Expenses get a real category table: seeded with the usual workshop
-- categories, addable/editable from the UI. expenses.category_id links
-- to it; the legacy expenses.category text is kept in sync (trigger +
-- record_expense) so old views/reports keep working. Existing expense
-- rows are backfilled, creating categories for their free-text names.

BEGIN;

CREATE TABLE IF NOT EXISTS app.expense_categories (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL CHECK (btrim(name) <> ''),
    is_active boolean NOT NULL DEFAULT true,
    sort_order integer NOT NULL DEFAULT 100,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS expense_categories_name_norm_uidx
    ON app.expense_categories (lower(btrim(name)));

-- Predefined categories (idempotent: re-applying never duplicates or
-- renames what dear may have edited, matched by normalized name).
INSERT INTO app.expense_categories(name, sort_order) VALUES
    ('كراء', 10),
    ('كهرباء وماء', 20),
    ('وقود', 30),
    ('أدوات ومعدات', 40),
    ('صيانة', 50),
    ('نقل', 60),
    ('ضرائب ورسوم', 70),
    ('أجور وخدمات', 80),
    ('أخرى', 90)
ON CONFLICT (lower(btrim(name))) DO NOTHING;

ALTER TABLE app.expenses
    ADD COLUMN IF NOT EXISTS category_id uuid
        REFERENCES app.expense_categories(id);
CREATE INDEX IF NOT EXISTS expenses_category_id_idx
    ON app.expenses(category_id);

-- Backfill: one category per distinct legacy free-text name, then link.
INSERT INTO app.expense_categories(name, sort_order)
SELECT DISTINCT btrim(e.category), 100
FROM app.expenses e
WHERE e.category_id IS NULL AND btrim(e.category) <> ''
ON CONFLICT (lower(btrim(name))) DO NOTHING;

UPDATE app.expenses e SET category_id = c.id
FROM app.expense_categories c
WHERE e.category_id IS NULL
  AND lower(btrim(c.name)) = lower(btrim(e.category));

-- Keep category_id and the legacy category text in sync on any write:
-- an explicit category_id wins; a bare text name creates/reuses its
-- category row. This also covers direct inserts (seed/import).
CREATE OR REPLACE FUNCTION app.sync_expense_category()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_name text;
BEGIN
    IF NEW.category_id IS NOT NULL THEN
        SELECT name INTO v_name FROM app.expense_categories
        WHERE id = NEW.category_id;
        IF v_name IS NULL THEN
            RAISE EXCEPTION 'GM_EXPENSE_CATEGORY_NOT_FOUND: unknown expense category';
        END IF;
        NEW.category := v_name;
    ELSIF NEW.category IS NOT NULL AND btrim(NEW.category) <> '' THEN
        INSERT INTO app.expense_categories(name, sort_order)
        VALUES (btrim(NEW.category), 100)
        ON CONFLICT (lower(btrim(name))) DO NOTHING;
        SELECT id, name INTO NEW.category_id, NEW.category
        FROM app.expense_categories
        WHERE lower(btrim(name)) = lower(btrim(NEW.category));
    END IF;
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS expenses_sync_category ON app.expenses;
CREATE TRIGGER expenses_sync_category
    BEFORE INSERT OR UPDATE OF category, category_id ON app.expenses
    FOR EACH ROW EXECUTE FUNCTION app.sync_expense_category();

-- Add (id NULL: create, or reuse the row with the same normalized name)
-- or edit (id given: rename / activate / reorder). Renaming rewrites
-- the synced text on linked expenses.
CREATE OR REPLACE FUNCTION api.upsert_expense_category(
    p_id uuid, p_name text,
    p_is_active boolean DEFAULT NULL, p_sort_order integer DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_name text := btrim(COALESCE(p_name, ''));
BEGIN
    IF v_name = '' THEN
        RAISE EXCEPTION 'GM_CATEGORY_NAME: category name is required';
    END IF;
    IF p_id IS NULL THEN
        INSERT INTO app.expense_categories(name, is_active, sort_order)
        VALUES (v_name, COALESCE(p_is_active, true),
                COALESCE(p_sort_order, 100))
        ON CONFLICT (lower(btrim(name))) DO UPDATE
            SET is_active = COALESCE(p_is_active,
                                     app.expense_categories.is_active),
                sort_order = COALESCE(p_sort_order,
                                      app.expense_categories.sort_order)
        RETURNING id INTO v_id;
    ELSE
        IF EXISTS (SELECT 1 FROM app.expense_categories
                   WHERE id <> p_id
                     AND lower(btrim(name)) = lower(v_name)) THEN
            RAISE EXCEPTION 'GM_CATEGORY_EXISTS: another category has this name';
        END IF;
        UPDATE app.expense_categories SET
            name = v_name,
            is_active = COALESCE(p_is_active, is_active),
            sort_order = COALESCE(p_sort_order, sort_order)
        WHERE id = p_id RETURNING id INTO v_id;
        IF v_id IS NULL THEN
            RAISE EXCEPTION 'GM_EXPENSE_CATEGORY_NOT_FOUND: unknown expense category';
        END IF;
        UPDATE app.expenses SET category = v_name WHERE category_id = v_id;
    END IF;
    PERFORM api.log_event('expense_category.upserted','expense_category',
        v_id, jsonb_build_object('name', v_name));
    RETURN v_id;
END $$;

-- Delete only when unused; a used category must stay (deactivate it
-- via upsert_expense_category instead).
CREATE OR REPLACE FUNCTION api.delete_expense_category(p_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM app.expense_categories WHERE id = p_id) THEN
        RAISE EXCEPTION 'GM_EXPENSE_CATEGORY_NOT_FOUND: unknown expense category';
    END IF;
    IF EXISTS (SELECT 1 FROM app.expenses WHERE category_id = p_id) THEN
        RAISE EXCEPTION 'GM_CATEGORY_IN_USE: category has expenses; deactivate it instead';
    END IF;
    DELETE FROM app.expense_categories WHERE id = p_id;
    PERFORM api.log_event('expense_category.deleted','expense_category',
        p_id, '{}'::jsonb);
END $$;

-- record_expense by category name (existing signature): creates/reuses
-- the category and stores both id and synced text.
CREATE OR REPLACE FUNCTION api.record_expense(p_category text, p_amount numeric,
    p_spent_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_cat uuid;
BEGIN
    IF p_category IS NULL OR btrim(p_category) = '' THEN
        RAISE EXCEPTION 'GM_EXPENSE_CATEGORY: category is required';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'GM_EXPENSE_AMOUNT: amount must be > 0';
    END IF;
    v_cat := api.upsert_expense_category(NULL, btrim(p_category));
    INSERT INTO app.expenses(category, category_id, amount, spent_on, notes)
    VALUES (btrim(p_category), v_cat, p_amount,
            COALESCE(p_spent_on, CURRENT_DATE), p_notes)
    RETURNING id INTO v_id;
    PERFORM api.log_event('expense.recorded','expense',v_id,
        jsonb_build_object('category',p_category,'category_id',v_cat,
                           'amount',p_amount));
    RETURN v_id;
END $$;

-- record_expense by category id (predefined/edited table entry).
CREATE OR REPLACE FUNCTION api.record_expense(p_category_id uuid,
    p_amount numeric, p_spent_on date DEFAULT CURRENT_DATE,
    p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_name text;
BEGIN
    SELECT name INTO v_name FROM app.expense_categories
    WHERE id = p_category_id;
    IF v_name IS NULL THEN
        RAISE EXCEPTION 'GM_EXPENSE_CATEGORY_NOT_FOUND: unknown expense category';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'GM_EXPENSE_AMOUNT: amount must be > 0';
    END IF;
    INSERT INTO app.expenses(category, category_id, amount, spent_on, notes)
    VALUES (v_name, p_category_id, p_amount,
            COALESCE(p_spent_on, CURRENT_DATE), p_notes)
    RETURNING id INTO v_id;
    PERFORM api.log_event('expense.recorded','expense',v_id,
        jsonb_build_object('category',v_name,'category_id',p_category_id,
                           'amount',p_amount));
    RETURN v_id;
END $$;

CREATE OR REPLACE VIEW ui.expense_categories AS
SELECT c.id, c.name, c.is_active, c.sort_order, c.created_at,
       count(e.id)::integer AS usage_count,
       COALESCE(sum(e.amount), 0) AS total_amount
FROM app.expense_categories c
LEFT JOIN app.expenses e ON e.category_id = c.id
GROUP BY c.id, c.name, c.is_active, c.sort_order, c.created_at
ORDER BY c.sort_order, c.name;

CREATE OR REPLACE VIEW ui.expenses AS
SELECT id, category, spent_on, amount, notes, category_id
FROM app.expenses
ORDER BY spent_on DESC, created_at DESC;

GRANT SELECT ON ui.expense_categories, ui.expenses TO garage_ui;
GRANT EXECUTE ON FUNCTION
    api.upsert_expense_category(uuid, text, boolean, integer),
    api.delete_expense_category(uuid),
    api.record_expense(text, numeric, date, text),
    api.record_expense(uuid, numeric, date, text)
TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 19)
WHERE id = 1;

COMMIT;
