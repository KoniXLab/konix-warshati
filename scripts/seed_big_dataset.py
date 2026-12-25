#!/usr/bin/env python3
"""Seed a BIG realistic dataset into a THROWAWAY KoniX Warshati database.

Dev/test tool only (dear, 22 Dec 2026): performance, pagination and
search testing with thousands of clients, vehicles, pieces, repairs,
achat/vente factures, payments/debts, workers and attendance.
Algerian names/plates, prices always vente > achat, dates spread over
the last ~2 years. Everything goes through the api.* functions, so
stock movements, invoices and the audit log stay consistent.

NEVER auto-runs and NEVER touches a database by itself:
  * without --confirm-test-db it only prints this help and exits;
  * default output is a SQL file you review and apply yourself;
  * --dsn executes directly (needs psycopg2) — point it ONLY at a
    throwaway database, never at the workshop's real data folder.

Examples:
  # generate SQL (default big volumes)
  python3 scripts/seed_big_dataset.py --confirm-test-db --out /tmp/seed.sql
  # smaller/faster run
  python3 scripts/seed_big_dataset.py --confirm-test-db --scale 0.1 --out /tmp/seed.sql
  # execute against a throwaway DB
  python3 scripts/seed_big_dataset.py --confirm-test-db \
      --dsn "postgresql://garage_owner@localhost:5433/warshati_test"

Wipe / reseed: stop the app, delete the TEST data folder (or DROP
DATABASE the test DB), start fresh, apply migrations, seed again.
Never wipe the real %APPDATA%\\com.konix.warshati folder to reseed.
"""
import argparse, random, sys

FIRST = ["أمين","محمد","يوسف","خالد","رشيد","سفيان","وليد","نبيل","كريم","عمر",
         "ياسين","بلال","حسان","فارس","سليم","طارق","عادل","منير","رامي","زهير",
         "فاطمة","خديجة","مريم","أسماء","نادية","سارة","ليلى","حنان","ريم","دنيا"]
LAST = ["بن عمر","حاجي","مرابط","قادري","بلعيد","شريف","عمراني","بوزيد","سعدي",
        "حمداني","زيتوني","مقراني","بوقرة","عثماني","رحماني","سليماني","براهيمي",
        "مزيان","قاسمي","حبيب"]
MAKES = [("Renault","Symbol"),("Renault","Clio"),("Dacia","Logan"),("Dacia","Sandero"),
         ("Peugeot","208"),("Peugeot","301"),("Hyundai","Accent"),("Hyundai","i10"),
         ("Kia","Picanto"),("Kia","Rio"),("Toyota","Yaris"),("Toyota","Corolla"),
         ("Volkswagen","Polo"),("Seat","Ibiza"),("Fiat","Tipo"),("Chevrolet","Sail")]
PARTS = ["فلتر زيت","فلتر هواء","طقم فرامل","أقراص فرامل","ممتص صدمات","بطارية",
         "شمعة احتراق","حزام توقيت","مضخة ماء","رادياتور","زيت محرك 5W40",
         "زيت محرك 10W40","سائل تبريد","قابض","محمل عجلة","ذراع تعليق",
         "مصباح أمامي","مرآة جانبية","مساحات زجاج","فلتر وقود","دينامو",
         "بادئ تشغيل","عادم","حساس أكسجين","ثروتل","كمبروسر مكيف"]
SERVICES = ["تغيير زيت وفلاتر","فرامل أمامية","فرامل خلفية","فحص كليماتيزور",
            "تشخيص إلكتروني","ضبط زوايا العجلات","تغيير قابض","تغيير حزام توقيت",
            "تنظيف بخاخات","إصلاح تعليق","تغيير بطارية","صيانة دورية"]
REASONS = ["صوت في المحرك","تغيير زيت","فرامل ضعيفة","كليماتيزور لا يبرد",
           "اهتزاز عند السرعة","تسرب زيت","بطارية فارغة","فحص شامل قبل السفر"]

def q(s): return "'" + str(s).replace("'", "''") + "'"

def build_sql(rng, n):
    L = []
    L.append("-- KoniX Warshati BIG seed dataset (dev/test only).")
    L.append("BEGIN;")
    L.append("CREATE TEMP TABLE seed_customers(id uuid) ON COMMIT DROP;")
    L.append("CREATE TEMP TABLE seed_vehicles(id uuid, customer_id uuid) ON COMMIT DROP;")
    L.append("CREATE TEMP TABLE seed_products(id uuid, cost numeric, price numeric) ON COMMIT DROP;")
    L.append("CREATE TEMP TABLE seed_suppliers(id uuid) ON COMMIT DROP;")
    L.append("CREATE TEMP TABLE seed_services(id uuid, price numeric) ON COMMIT DROP;")
    L.append("CREATE TEMP TABLE seed_workers(id uuid) ON COMMIT DROP;")
    # workers + pay rates
    for i in range(n["workers"]):
        name = f"{rng.choice(FIRST)} {rng.choice(LAST)}"
        L.append(f"INSERT INTO seed_workers SELECT api.upsert_worker(NULL,{q(name)},"
                 f"{q('05%08d' % rng.randint(0,99999999))});")
    L.append("SELECT api.set_worker_pay_rate(id, CURRENT_DATE - 730, 'monthly', "
             "60000 + (random()*40000)::int, 500) FROM seed_workers;")
    # attendance: sampled days over 2 years (weekdays-ish)
    L.append(f"""DO $$ DECLARE w record; d date;
    BEGIN FOR w IN SELECT id FROM seed_workers LOOP
      FOR i IN 1..{n['attendance_days']} LOOP
        d := CURRENT_DATE - (random()*730)::int;
        BEGIN PERFORM api.set_attendance(w.id, d,
          (ARRAY['present','present','present','present','absent','late'])[1+(random()*5)::int],
          (d + time '08:00')::timestamptz, (d + time '17:00')::timestamptz);
        EXCEPTION WHEN OTHERS THEN NULL; END;
      END LOOP; END LOOP; END $$;""")
    # suppliers / services / products (vente > achat always)
    for i in range(n["suppliers"]):
        L.append(f"INSERT INTO seed_suppliers SELECT api.upsert_supplier(NULL,"
                 f"{q('مورد قطع ' + str(i+1))},{q('05%08d' % rng.randint(0,99999999))},NULL);")
    for i in range(n["services"]):
        name = SERVICES[i % len(SERVICES)] + (f" {i//len(SERVICES)+1}" if i >= len(SERVICES) else "")
        price = rng.randrange(1500, 30001, 500)
        L.append(f"INSERT INTO seed_services SELECT api.upsert_service(NULL,{q(name)},NULL,{price}), {price};")
    for i in range(n["products"]):
        name = PARTS[i % len(PARTS)] + f" {i//len(PARTS)+1}" if i >= len(PARTS) else PARTS[i]
        cost = rng.randrange(200, 40001, 50)
        price = round(cost * rng.uniform(1.25, 1.9) / 10) * 10
        L.append(f"INSERT INTO seed_products SELECT api.upsert_product(NULL,{q(name)},"
                 f"{q('SKU-%05d' % (i+1))},{cost},{price},{rng.randint(0,5)}), {cost}, {price};")
    # customers + vehicles
    for i in range(n["customers"]):
        name = f"{rng.choice(FIRST)} {rng.choice(LAST)}"
        L.append(f"INSERT INTO seed_customers SELECT api.upsert_customer(NULL,{q(name)},"
                 f"{q('05%08d' % rng.randint(0,99999999))});")
    L.append(f"""DO $$ DECLARE c record; mk text; md text; i int := 0;
    BEGIN FOR c IN SELECT id FROM seed_customers LOOP
      FOR j IN 1..(1 + (random() < {n['extra_vehicle_ratio']})::int) LOOP
        i := i + 1;
        SELECT * INTO mk, md FROM (VALUES {','.join(f"({q(a)},{q(b)})" for a,b in MAKES)}) v(a,b)
          ORDER BY random() LIMIT 1;
        INSERT INTO seed_vehicles SELECT api.upsert_vehicle(NULL, c.id, mk, md,
          lpad((10000 + (random()*89999)::int)::text,5,'0') || '-'
          || lpad((100 + (random()*899)::int)::text,3,'0') || '-'
          || (ARRAY['16','31','25','19','09','35','06','15'])[1+(random()*7)::int],
          2008 + (random()*17)::int), c.id;
      END LOOP; END LOOP; END $$;""")
    # purchases (achat factures) spread over 2 years, 1-4 lines
    L.append(f"""DO $$ DECLARE i int; sup uuid; items jsonb;
    BEGIN FOR i IN 1..{n['purchases']} LOOP
      SELECT id INTO sup FROM seed_suppliers ORDER BY random() LIMIT 1;
      SELECT jsonb_agg(jsonb_build_object('product_id', id, 'quantity',
               1 + (random()*20)::int, 'unit_cost', cost, 'sale_price', price))
        INTO items FROM (SELECT * FROM seed_products ORDER BY random()
                         LIMIT 1 + (random()*3)::int) p;
      PERFORM api.record_purchase(sup, items,
        CURRENT_DATE - (random()*730)::int);
    END LOOP; END $$;""")
    # direct sales (vente factures), confirm negative stock like a busy shop
    L.append(f"""DO $$ DECLARE i int; cust uuid; items jsonb;
    BEGIN FOR i IN 1..{n['sales']} LOOP
      SELECT id INTO cust FROM seed_customers ORDER BY random() LIMIT 1;
      SELECT jsonb_agg(jsonb_build_object('product_id', id, 'quantity',
               1 + (random()*4)::int, 'unit_price', price))
        INTO items FROM (SELECT * FROM seed_products ORDER BY random()
                         LIMIT 1 + (random()*2)::int) p;
      PERFORM api.record_sale(cust, items, true,
        CURRENT_DATE - (random()*730)::int);
    END LOOP; END $$;""")
    # repairs/job cards with services + parts, invoice, payment/debt mix
    L.append(f"""DO $$ DECLARE i int; v record; wo jsonb; svc record; prd record;
      inv uuid; total numeric;
    BEGIN FOR i IN 1..{n['repairs']} LOOP
      SELECT * INTO v FROM seed_vehicles ORDER BY random() LIMIT 1;
      wo := api.start_repair(v.customer_id, v.id,
        ARRAY(SELECT id FROM seed_workers ORDER BY random() LIMIT 1),
        NULL, 'normal', 50000 + (random()*200000)::int,
        (ARRAY[{','.join(q(r) for r in REASONS)}])[1+(random()*{len(REASONS)-1})::int]);
      FOR svc IN SELECT * FROM seed_services ORDER BY random()
                 LIMIT 1 + (random()*2)::int LOOP
        PERFORM api.add_work_order_service((wo->>'id')::uuid, svc.id,
          'خدمة', 1, svc.price, NULL, NULL);
      END LOOP;
      FOR prd IN SELECT * FROM seed_products ORDER BY random()
                 LIMIT 1 + (random()*2)::int LOOP
        PERFORM api.add_work_order_product((wo->>'id')::uuid, prd.id,
          1 + (random()*2)::int, prd.price, true, 'installed',
          NULL, NULL);
      END LOOP;
      IF random() < 0.8 THEN
        inv := api.create_invoice_draft(v.customer_id, (wo->>'id')::uuid,
                 NULL, random() < 0.3);
        PERFORM api.approve_invoice(inv);
        SELECT total_ttc INTO total FROM app.invoices WHERE id = inv;
        IF random() < 0.7 AND total > 0 THEN
          PERFORM api.record_customer_payment(v.customer_id,
            round((total * 0.5)::numeric, 2), 'cash',
            jsonb_build_array(jsonb_build_object('invoice_id', inv,
              'amount', round((total * 0.5)::numeric, 2))),
            CURRENT_DATE - (random()*60)::int);
        END IF;
        PERFORM api.set_work_order_status((wo->>'id')::uuid,
          (ARRAY['ready','delivered','delivered'])[1+(random()*2)::int]);
      END IF;
    END LOOP; END $$;""")
    # future appointments
    L.append(f"""DO $$ DECLARE i int; v record;
    BEGIN FOR i IN 1..{n['appointments']} LOOP
      SELECT * INTO v FROM seed_vehicles ORDER BY random() LIMIT 1;
      BEGIN PERFORM api.create_appointment(v.customer_id, v.id,
        now() + (random()*30)::int * interval '1 day'
              + (8 + (random()*8)::int) * interval '1 hour',
        60, 'موعد صيانة', 'normal', true);
      EXCEPTION WHEN OTHERS THEN NULL; END;
    END LOOP; END $$;""")
    L.append("COMMIT;")
    L.append("SELECT 'customers' k, count(*) FROM app.customers UNION ALL "
             "SELECT 'vehicles', count(*) FROM app.vehicles UNION ALL "
             "SELECT 'products', count(*) FROM app.products UNION ALL "
             "SELECT 'purchases', count(*) FROM app.purchases UNION ALL "
             "SELECT 'sales', count(*) FROM app.sales UNION ALL "
             "SELECT 'work_orders', count(*) FROM app.work_orders UNION ALL "
             "SELECT 'invoices', count(*) FROM app.invoices UNION ALL "
             "SELECT 'payments', count(*) FROM app.customer_payments UNION ALL "
             "SELECT 'attendance', count(*) FROM app.worker_attendance;")
    return "\n".join(L) + "\n"

def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--confirm-test-db", action="store_true",
                    help="required: confirms this targets a throwaway test DB")
    ap.add_argument("--scale", type=float, default=1.0,
                    help="volume multiplier (0.1 = tenth, for a quick run)")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--out", help="write SQL to this file (default: stdout)")
    ap.add_argument("--dsn", help="execute directly via psycopg2 (test DB only!)")
    a = ap.parse_args()
    if not a.confirm_test_db:
        print(__doc__); print("Refusing: pass --confirm-test-db to generate/run.")
        return 2
    base = dict(customers=2000, products=1200, suppliers=60, services=40,
                workers=35, purchases=800, sales=800, repairs=1500,
                appointments=600, attendance_days=120, extra_vehicle_ratio=0.35)
    n = {k: max(1, round(v * a.scale)) if isinstance(v, int) else v
         for k, v in base.items()}
    sql = build_sql(random.Random(a.seed), n)
    if a.dsn:
        import psycopg2, time
        t = time.time()
        conn = psycopg2.connect(a.dsn); conn.autocommit = True
        cur = conn.cursor(); cur.execute(sql)
        print(f"seeded in {time.time()-t:.1f}s")
        for k, c in cur.fetchall(): print(f"  {k}: {c}")
    elif a.out:
        open(a.out, "w", encoding="utf-8").write(sql)
        print(f"wrote {a.out} ({len(sql)} bytes, scale={a.scale})")
    else:
        sys.stdout.write(sql)
    return 0

if __name__ == "__main__":
    sys.exit(main())
