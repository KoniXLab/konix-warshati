-- 022: expense category UUID mix-up repair (dear, 19 Dec 2026).
-- The Tauri bridge passed the category id as untyped text, so
-- PostgreSQL chose record_expense(text,...) and created a category
-- NAMED by the UUID; expenses showed the UUID instead of e.g. كراء.
-- Repair: repoint those expenses to the real category the UUID names,
-- delete the bogus uuid-named categories. Guard: a UUID-shaped
-- category text that matches an existing category id is treated as
-- that category, never as a new category name.

BEGIN;

-- 1) Expenses linked to a bogus uuid-named category -> real category.
--    Updating category_id fires the sync trigger, which rewrites the
--    legacy category text to the real name.
UPDATE app.expenses e SET category_id = real.id
FROM app.expense_categories bogus
JOIN app.expense_categories real
  ON bogus.name ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 AND real.id = bogus.name::uuid
 AND real.id <> bogus.id
WHERE e.category_id = bogus.id;

-- 2) Expenses whose category TEXT is a UUID naming a real category
--    (category_id null or pointing elsewhere) -> real category.
UPDATE app.expenses e SET category_id = real.id
FROM app.expense_categories real
WHERE e.category ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  AND real.id = e.category::uuid
  AND e.category_id IS DISTINCT FROM real.id;

-- 3) Delete bogus uuid-named categories now unused. A uuid-named
--    category whose UUID matches no real category is left alone:
--    it may be a name dear typed deliberately.
DELETE FROM app.expense_categories bogus
WHERE bogus.name ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  AND EXISTS (SELECT 1 FROM app.expense_categories real
              WHERE real.id = bogus.name::uuid AND real.id <> bogus.id)
  AND NOT EXISTS (SELECT 1 FROM app.expenses e
                  WHERE e.category_id = bogus.id);

-- Guard in the sync trigger (covers direct inserts/imports): bare
-- category text that is a UUID matching a category id links to it.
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
        IF btrim(NEW.category) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
            SELECT id, name INTO NEW.category_id, NEW.category
            FROM app.expense_categories
            WHERE id = btrim(NEW.category)::uuid;
        END IF;
        IF NEW.category_id IS NULL THEN
            INSERT INTO app.expense_categories(name, sort_order)
            VALUES (btrim(NEW.category), 100)
            ON CONFLICT (lower(btrim(name))) DO NOTHING;
            SELECT id, name INTO NEW.category_id, NEW.category
            FROM app.expense_categories
            WHERE lower(btrim(name)) = lower(btrim(NEW.category));
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- Guard in record_expense(text,...): same UUID-as-id treatment before
-- upsert would create the bogus category.
CREATE OR REPLACE FUNCTION api.record_expense(p_category text, p_amount numeric,
    p_spent_on date DEFAULT CURRENT_DATE, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER
SET search_path = app, api, public AS $$
DECLARE v_id uuid; v_cat uuid; v_name text;
BEGIN
    IF p_category IS NULL OR btrim(p_category) = '' THEN
        RAISE EXCEPTION 'GM_EXPENSE_CATEGORY: category is required';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'GM_EXPENSE_AMOUNT: amount must be > 0';
    END IF;
    IF btrim(p_category) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
        SELECT id, name INTO v_cat, v_name FROM app.expense_categories
        WHERE id = btrim(p_category)::uuid;
    END IF;
    IF v_cat IS NULL THEN
        v_cat := api.upsert_expense_category(NULL, btrim(p_category));
        v_name := btrim(p_category);
    END IF;
    INSERT INTO app.expenses(category, category_id, amount, spent_on, notes)
    VALUES (v_name, v_cat, p_amount,
            COALESCE(p_spent_on, CURRENT_DATE), p_notes)
    RETURNING id INTO v_id;
    PERFORM api.log_event('expense.recorded','expense',v_id,
        jsonb_build_object('category',v_name,'category_id',v_cat,
                           'amount',p_amount));
    RETURN v_id;
END $$;

GRANT EXECUTE ON FUNCTION api.record_expense(text, numeric, date, text)
TO garage_ui;

UPDATE app.settings SET schema_version = GREATEST(schema_version, 22)
WHERE id = 1;

COMMIT;
