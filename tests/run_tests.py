"""Apply migrations to an embedded PostgreSQL and run scenario tests."""
import pathlib, sys, tempfile
import pgserver, psycopg2

ROOT = pathlib.Path(__file__).resolve().parent.parent
srv = pgserver.get_server(tempfile.mkdtemp(prefix="garage_pg_test_"),
                          cleanup_mode="delete")
conn = psycopg2.connect(srv.get_uri())
conn.autocommit = True
cur = conn.cursor()

for f in sorted((ROOT / "db" / "postgres").glob("*.sql")):
    cur.execute(f.read_text(encoding="utf-8"))
    print(f"applied {f.name}")

passed = failed = 0
def check(name, cond, extra=""):
    global passed, failed
    if cond: passed += 1; print(f"PASS {name}")
    else: failed += 1; print(f"FAIL {name} {extra}")

def one(sql, args=None):
    cur.execute(sql, args or ()); return cur.fetchone()[0]

def expect_error(name, sql, args, needle):
    try:
        cur.execute(sql, args); conn.rollback()
        check(name, False, "no error raised")
    except Exception as e:
        conn.rollback(); check(name, needle in str(e), str(e)[:200])

# settings: TVA services 9%, goods 19%
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"workshop_name":"ورشة النور","tva_services":9,"tva_goods":19}',))

cust = one("SELECT api.upsert_customer(NULL,'أمين ب.','0550000000')")
veh  = one("SELECT api.upsert_vehicle(NULL,%s,'Renault','Symbol','12345-116-16',2018)", (cust,))
sup  = one("SELECT api.upsert_supplier(NULL,'مورد القطع','0551111111')")
prod = one("SELECT api.upsert_product(NULL,'فلتر زيت','OF-1',450,800,2)")
svc  = one("SELECT api.upsert_service(NULL,'تغيير فرامل','Freinage',4000)")
work = one("SELECT api.upsert_worker(NULL,'سفيان')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-12-01','monthly',60000,500)", (work,))

# purchase 10 @500, sell 3 @800 -> balance 7
import json
pur = one("SELECT api.record_purchase(%s,%s::jsonb,'2026-12-10')",
          (sup, json.dumps([{"product_id": str(prod), "quantity": 10, "unit_cost": 500}])))
sale = one("SELECT api.record_sale(%s,%s::jsonb,false,'2026-12-11')",
           (cust, json.dumps([{"product_id": str(prod), "quantity": 3}])))
bal = one("SELECT api.stock_balance(%s)", (prod,))
check("stock balance after purchase/sale = 7", float(bal) == 7, bal)

# negative sale needs confirmation, then provisional cost
expect_error("negative sale blocked without confirmation",
    "SELECT api.record_sale(%s,%s::jsonb,false,'2026-12-11')",
    (cust, json.dumps([{"product_id": str(prod), "quantity": 10}])), "GM_STOCK_NEGATIVE")
sale2 = one("SELECT api.record_sale(%s,%s::jsonb,true,'2026-12-11')",
            (cust, json.dumps([{"product_id": str(prod), "quantity": 10}])))
prov = one("SELECT provisional_qty FROM app.sale_items WHERE sale_id=%s", (sale2["id"],))
check("provisional qty = 3 after selling into negative", float(prov) == 3, prov)

# covering purchase 5 @600 reprices: (500*7 + 600*3)/10 = 530
cur.execute("SELECT api.record_purchase(%s,%s::jsonb,'2026-12-12')",
            (sup, json.dumps([{"product_id": str(prod), "quantity": 5, "unit_cost": 600}])))
cost, prov = cur.execute(
    "SELECT unit_cost, provisional_qty FROM app.sale_items WHERE sale_id=%s", (sale2["id"],)) or cur.fetchone()
check("provisional cost repriced to 530", float(cost) == 530 and float(prov) == 0, (cost, prov))

# appointment overlap + postponement history
appt = one("SELECT api.create_appointment(%s,%s,'2026-12-16 10:30+01',60,'زيت','normal')", (cust, veh))
expect_error("overlapping appointment blocked",
    "SELECT api.create_appointment(%s,%s,'2026-12-16 11:00+01',60,'x','normal')",
    (cust, veh), "GM_APPOINTMENT_OVERLAP")
cur.execute("SELECT api.postpone_appointment(%s,'2026-12-17 10:30+01','طلب الزبون','customer')",
            (appt["id"],))
hist = one("SELECT count(*) FROM app.appointment_history WHERE appointment_id=%s AND action='postponed'",
           (appt["id"],))
check("postponement recorded in history", hist == 1, hist)

# start repair with worker, add service + product, invoice with TVA
wo = one("SELECT api.start_repair(%s,%s,%s::uuid[],%s,'urgent',120000)",
         (cust, veh, [str(work)], appt["id"]))
cur.execute("SELECT api.add_work_order_service(%s,%s,'تغيير فرامل',1,10000)", (wo["id"], svc))
cur.execute("SELECT api.add_work_order_product(%s,%s,2,NULL,false)", (wo["id"], prod))
inv = one("SELECT api.create_invoice_draft(%s,%s,NULL,true)", (cust, wo["id"]))
approved = one("SELECT api.approve_invoice(%s)", (inv,))
# HT: service 10000 + goods 2*800=1600 -> 11600; TVA 900 + 304 = 1204; TTC 12804
check("invoice HT/TVA/TTC", float(approved["total_ht"]) == 11600
      and float(approved["total_ttc"]) == 12804, approved)
expect_error("approved invoice cannot be modified",
    "UPDATE app.invoices SET total_ttc=1 WHERE id=%s", (inv,), "GM_INVOICE_LOCKED")

pay = one("SELECT api.record_customer_payment(%s,6000,'cash',%s::jsonb)",
          (cust, json.dumps([{"invoice_id": str(inv), "amount": 6000}])))
rem = one("SELECT remaining FROM ui.invoice_balances WHERE id=%s", (inv,))
check("invoice remaining after partial payment = 6804", float(rem) == 6804, rem)

# worker month: salary 60000, 2 absent, overtime 2h*500, bonus 5000, advance 20000
for d in ("2026-12-01", "2026-12-02"):
    cur.execute("SELECT api.set_attendance(%s,%s,'absent')", (work, d))
cur.execute("SELECT api.set_attendance(%s,'2026-12-03','present',"
            "'2026-12-03 08:00+01','2026-12-03 18:00+01')", (work,))
cur.execute("SELECT api.record_worker_bonus(%s,5000,'2026-12-05')", (work,))
cur.execute("SELECT api.record_worker_payment(%s,20000,'advance','cash','2026-12-06')", (work,))
for dd in range(4, 32):
    cur.execute("SELECT api.set_attendance(%s,%s,'rest')", (work, f"2026-12-{dd:02d}"))
stmt = one("SELECT api.close_worker_month(%s,'2026-12-01')", (work,))
check("accrual: absence deduction always 0, base = 1 paid day x 60000/27",
      float(stmt["absence_deduction"]) == 0
      and float(stmt["paid_days"]) == 1
      and float(stmt["base"]) == 2222.22
      and float(stmt["monthly_salary"]) == 60000, stmt)
check("overtime 105min past end+15 x hourly x1.25 = 607.64",
      float(stmt["overtime_amount"]) == 607.64, stmt)
check("remaining = 2222.22+607.64+5000-20000 = -12170.14",
      float(stmt["remaining"]) == -12170.14, stmt)

# missing check-out blocks closing
work2 = one("SELECT api.upsert_worker(NULL,'وليد')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-12-01','daily',2500,300)", (work2,))
cur.execute("SELECT api.set_attendance(%s,'2026-12-03','present','2026-12-03 08:00+01',NULL)", (work2,))
for dd in range(1, 32):
    if dd != 3:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work2, f"2026-12-{dd:02d}"))
stmt2 = one("SELECT api.close_worker_month(%s,'2026-12-01')", (work2,))
check("missing check-out defaults to work end, month closes",
      float(stmt2["remaining"]) == 2500 and float(stmt2["overtime_amount"]) == 0
      and float(stmt2["late_deduction"]) == 0, stmt2)

# append-only guard
expect_error("stock movements are append-only",
    "DELETE FROM app.stock_movements WHERE product_id=%s", (prod,), "GM_APPEND_ONLY")

# verification: no integrity failures (provisional cleared, chain intact)
cur.execute("SELECT check_name, detail FROM api.verify_all()")
rows = cur.fetchall()
check("verify_all clean", rows == [], rows)

# UI role cannot write tables directly
cur.execute("SET ROLE garage_ui")
expect_error("garage_ui cannot insert into app tables",
    "INSERT INTO app.customers(name) VALUES ('x')", (), "permission denied")
cur.execute("RESET ROLE")
dash = one("SELECT row_to_json(d) FROM ui.dashboard_today d")
check("dashboard view readable", dash["alerts_count"] >= 0, dash)

# dashboard alerts (028): bounded counts + top-N, existing thresholds
al = one("SELECT api.dashboard_alerts(2)")
check("dashboard_alerts shape",
      set(al) == {"appointments", "low_stock", "old_debts"}
      and all(len(al[k]["rows"]) <= 2 for k in al), al)
check("dashboard_alerts low stock = balance <= min_stock (prod 2 <= 2)",
      al["low_stock"]["total"] >= 1
      and any(r["id"] == str(prod) for r in al["low_stock"]["rows"]),
      al["low_stock"])
check("dashboard_alerts limit clamped to 20",
      len(one("SELECT api.dashboard_alerts(999)")["low_stock"]["rows"]) <= 20)
cur.execute("SET ROLE garage_ui")
check("garage_ui can call dashboard_alerts",
      one("SELECT api.dashboard_alerts(5)") is not None)
cur.execute("RESET ROLE")
# L: admin password + worker monthly statement (010)
check("admin password initially not set",
      one("SELECT api.admin_password_set()") is False)
check("verify fails when no admin password set",
      one("SELECT api.verify_admin_password('admin123')") is False)
expect_error("short admin password rejected",
    "SELECT api.set_admin_password(NULL,'abc')", (), "GM_ADMIN_PASSWORD_SHORT")
check("set first admin password (current ignored)",
      one("SELECT api.set_admin_password(NULL,'admin123')") is True)
check("admin password now set", one("SELECT api.admin_password_set()") is True)
check("verify wrong admin password fails",
      one("SELECT api.verify_admin_password('wrong-pass')") is False)
check("verify right admin password works",
      one("SELECT api.verify_admin_password('admin123')") is True)
check("stored admin password is a salted hash, not plaintext",
      ':' in one("SELECT owner_password_hash FROM app.settings WHERE id=1")
      and 'admin123' not in one(
          "SELECT owner_password_hash FROM app.settings WHERE id=1"))
expect_error("change admin password with wrong current rejected",
    "SELECT api.set_admin_password('wrong-pass','newpass456')", (),
    "GM_ADMIN_PASSWORD_WRONG")
check("change admin password with right current works",
      one("SELECT api.set_admin_password('admin123','newpass456')") is True)
check("old admin password no longer verifies",
      one("SELECT api.verify_admin_password('admin123')") is False)
check("new admin password verifies",
      one("SELECT api.verify_admin_password('newpass456')") is True)

work4 = one("SELECT api.upsert_worker(NULL,'عامل كشف')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-11-01','monthly',26000,500)",
            (work4,))
cur.execute("SELECT api.set_attendance(%s,'2026-11-02','present',"
            "'2026-11-02 08:00+01','2026-11-02 16:00+01')", (work4,))
cur.execute("SELECT api.set_attendance(%s,'2026-11-03','absent')", (work4,))
cur.execute("SELECT api.record_worker_bonus(%s,1000,'2026-11-05','مكافأة اختبار')",
            (work4,))
cur.execute("SELECT api.record_worker_payment(%s,2000,'advance','cash',"
            "'2026-11-06','تسليف')", (work4,))
cur.execute("SELECT api.record_worker_payment(%s,3000,'payment','transfer',"
            "'2026-11-07','دفعة')", (work4,))
for dd in range(1, 31):
    if dd not in (2, 3):
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work4, f"2026-11-{dd:02d}"))
stats = one("SELECT api.worker_month_stats(%s,'2026-11-15')", (work4,))
check("worker stats month truncated", stats["month"] == "2026-11-01", stats)
check("worker stats pay type/rate",
      stats["pay_type"] == "monthly" and float(stats["pay_rate"]) == 26000, stats)
check("worker stats present/absent days",
      float(stats["present_days"]) == 1 and float(stats["absent_days"]) == 1, stats)
check("worker stats accrual base = 1 paid day x 26000/27, absence 0",
      float(stats["base"]) == 962.96
      and float(stats["paid_days"]) == 1
      and float(stats["monthly_salary"]) == 26000
      and float(stats["absence_deduction"]) == 0, stats)
check("worker stats bonuses/advances/payments/taken",
      float(stats["bonuses"]) == 1000 and float(stats["advances"]) == 2000
      and float(stats["payments"]) == 3000 and float(stats["taken"]) == 5000, stats)
check("worker stats remaining 962.96+1000-5000=-3037.04",
      float(stats["remaining"]) == -3037.04, stats)
check("worker stats open month not closed", stats["closed"] is False, stats)
check("worker stats bonus list",
      len(stats["bonus_list"]) == 1
      and float(stats["bonus_list"][0]["amount"]) == 1000
      and stats["bonus_list"][0]["notes"] == "مكافأة اختبار", stats)
check("worker stats payment list ordered with kinds",
      [x["kind"] for x in stats["payment_list"]] == ["advance", "payment"]
      and stats["payment_list"][1]["method"] == "transfer", stats)
check("worker stats attendance list",
      [x["status"] for x in stats["attendance_list"]
       if x["status"] in ("present", "absent")] == ["present", "absent"]
      and stats["attendance_list"][1]["check_in"] is not None, stats)
work5 = one("SELECT api.upsert_worker(NULL,'عامل بلا أجر')")
cur.execute("SELECT api.record_worker_bonus(%s,700,'2026-11-05')", (work5,))
stats5 = one("SELECT api.worker_month_stats(%s,'2026-11-01')", (work5,))
check("worker stats without pay rate still lists operations",
      stats5["pay_type"] is None and stats5["pay_rate"] is None
      and float(stats5["base"]) == 0 and float(stats5["bonuses"]) == 700
      and float(stats5["remaining"]) == 700
      and len(stats5["bonus_list"]) == 1, stats5)
check("schema version at least 10",
      one("SELECT schema_version FROM app.settings WHERE id=1") >= 10)


# N: salary formula + day close (012)
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"work_days_per_week":5,"work_start":"08:00","work_end":"16:00",'
             '"absence_coeff":1.0,"late_coeff":1.25,"overtime_coeff":1.25,'
             '"tolerance_minutes":15}',))
check("ui.settings exposes salary settings",
      one("SELECT work_start || '/' || work_end || '/' || work_days_per_week "
          "FROM ui.settings") == "08:00/16:00/5")
# dear's example: S=40000 n=5 H=8 D=23, 2 absent, 3h late beyond tolerance
work7 = one("SELECT api.upsert_worker(NULL,'عامل مثال')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-10-01','monthly',40000,0)",
            (work7,))
for dd in range(1, 32):
    if dd in (1, 2):
        cur.execute("SELECT api.set_attendance(%s,%s,'absent')",
                    (work7, f"2026-10-{dd:02d}"))
    elif dd == 5:
        cur.execute("SELECT api.set_attendance(%s,'2026-10-05','present',"
                    "'2026-10-05 11:15+01','2026-10-05 16:00+01')", (work7,))
    elif dd <= 23:
        cur.execute("SELECT api.set_attendance(%s,%s,'present',"
                    "%s,%s)", (work7, f"2026-10-{dd:02d}",
                               f"2026-10-{dd:02d} 08:00+01",
                               f"2026-10-{dd:02d} 16:00+01"))
    else:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work7, f"2026-10-{dd:02d}"))
stats7 = one("SELECT api.worker_month_stats(%s,'2026-10-01')", (work7,))
check("dear example accrual: 21 paid days earned 36521.74, absence 0",
      float(stats7["paid_days"]) == 21
      and float(stats7["base"]) == 36521.74
      and float(stats7["absence_deduction"]) == 0, stats7)
check("dear example late 180min deduction 815.22",
      stats7["late_minutes"] == 180 and float(stats7["late_deduction"]) == 815.22, stats7)
check("dear example daily/hourly/D",
      float(stats7["daily_rate"]) == 1739.13 and float(stats7["hourly_rate"]) == 217.39
      and float(stats7["work_days_month"]) == 23, stats7)
check("dear example net 35706.52", float(stats7["remaining"]) == 35706.52, stats7)

# tolerance, early departure, overtime, worker coeff override (daily 1000, hourly 125)
work8 = one("SELECT api.upsert_worker(NULL,'عامل معامل')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-10-01','monthly',23000,0,2.0)",
            (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-01','present',"
            "'2026-10-01 08:14+01','2026-10-01 16:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-02','present',"
            "'2026-10-02 08:20+01','2026-10-02 16:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-03','present',"
            "'2026-10-03 08:00+01','2026-10-03 15:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-04','present',"
            "'2026-10-04 08:00+01','2026-10-04 17:15+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-07','present',"
            "'2026-10-07 08:00+01',NULL)", (work8,))
for dd in (1, 2, 3, 4, 6, 7):
    one("SELECT api.close_day(%s)", (f"2026-10-{dd:02d}",))
cur.execute("SELECT work_date, status, late_minutes, early_minutes, "
            "overtime_minutes, overtime_amount, late_deduction "
            "FROM app.worker_day_wages WHERE worker_id=%s ORDER BY work_date",
            (work8,))
snap = {str(r[0]): r for r in cur.fetchall()}
check("tolerance: 14min late = 0", snap["2026-10-01"][2] == 0, snap)
check("tolerance: 20min late = 5", snap["2026-10-02"][2] == 5, snap)
check("early departure 15:00 = 45min early", snap["2026-10-03"][3] == 45, snap)
check("overtime after end+15: 17:15 = 60min, coeff override 2.0 -> 250",
      snap["2026-10-04"][4] == 60 and float(snap["2026-10-04"][5]) == 250, snap)
check("unmarked day at close = absent", snap["2026-10-06"][1] == "absent", snap)
check("missing checkout = work end (no early/overtime)",
      snap["2026-10-07"][3] == 0 and snap["2026-10-07"][4] == 0, snap)
stats8 = one("SELECT api.worker_month_stats(%s,'2026-10-01')", (work8,))
check("stats effective overtime coeff is worker override",
      float(stats8["overtime_coeff"]) == 2.0, stats8)

# close_pending_days catches up yesterday
work9 = one("SELECT api.upsert_worker(NULL,'عامل أمس')")
cur.execute("SELECT api.set_worker_pay_rate(%s,CURRENT_DATE-30,'monthly',23000,0)",
            (work9,))
cur.execute("SELECT api.set_attendance(%s,CURRENT_DATE-1,'present',"
            "(CURRENT_DATE-1 + time '09:00') AT TIME ZONE 'Africa/Algiers',"
            "(CURRENT_DATE-1 + time '16:00') AT TIME ZONE 'Africa/Algiers')",
            (work9,))
pend = one("SELECT api.close_pending_days()")
check("close_pending_days closed at least yesterday", pend["days_closed"] >= 1, pend)
check("pending snapshot late 45min",
      one("SELECT late_minutes FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date=CURRENT_DATE-1", (work9,)) == 45)
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"work_days_per_week":6}',))


# P: accrual salary model (014) — absence earns 0, deducts 0.
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"work_days_per_week":5,"work_start":"08:00","work_end":"16:00",'
             '"late_coeff":1.25,"overtime_coeff":1.25,'
             '"tolerance_minutes":15}',))
# worked 1 day, absent 1 day: earned = daily, not zero (dear's injustice case)
work11 = one("SELECT api.upsert_worker(NULL,'عامل استحقاق')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',23000,0)",
            (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-03','present',"
            "'2026-08-03 08:00+01','2026-08-03 16:00+01')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-04','absent')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-05','paid_leave')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-06','half_day',"
            "'2026-08-06 08:00+01','2026-08-06 12:00+01')", (work11,))
for dd in range(1, 32):
    if dd not in (3, 4, 5, 6):
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work11, f"2026-08-{dd:02d}"))
stats11 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work11,))
check("accrual worked1+absent1+paid_leave1+half0.5: paid 2.5, base 2500",
      float(stats11["paid_days"]) == 2.5
      and float(stats11["base"]) == 2500
      and float(stats11["absence_deduction"]) == 0
      and float(stats11["remaining"]) == 2500, stats11)
# mid-month: 1 present day only -> base = daily, not full salary
work12 = one("SELECT api.upsert_worker(NULL,'عامل منتصف شهر')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',23000,0)",
            (work12,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-03','present',"
            "'2026-08-03 08:00+01','2026-08-03 16:00+01')", (work12,))
for dd in range(1, 32):
    if dd != 3:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work12, f"2026-08-{dd:02d}"))
stats12 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work12,))
check("accrual mid-month present1: base = daily 1000, monthly_salary 23000",
      float(stats12["base"]) == 1000
      and float(stats12["monthly_salary"]) == 23000, stats12)
# full attendance D=23 days earns exactly S (no rounding drift)
work13 = one("SELECT api.upsert_worker(NULL,'عامل كامل')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',40000,0)",
            (work13,))
for dd in range(1, 32):
    if dd <= 23:
        cur.execute("SELECT api.set_attendance(%s,%s,'present',%s,%s)",
                    (work13, f"2026-08-{dd:02d}",
                     f"2026-08-{dd:02d} 08:00+01",
                     f"2026-08-{dd:02d} 16:00+01"))
    else:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work13, f"2026-08-{dd:02d}"))
stats13 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work13,))
check("accrual full attendance 23 days: base = S exactly 40000",
      float(stats13["paid_days"]) == 23
      and float(stats13["base"]) == 40000, stats13)
# snapshot carries paid_days/earned_amount; absent day earns 0
one("SELECT api.close_day('2026-08-04')")
check("accrual snapshot absent day: paid 0, earned 0, deduction 0",
      one("SELECT paid_days || '/' || earned_amount || '/' || "
          "absence_deduction FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-08-04'", (work11,))
      == "0.00/0.00/0.00")
one("SELECT api.close_day('2026-08-03')")
check("accrual snapshot present day: paid 1, earned = daily 1000",
      one("SELECT paid_days || '/' || earned_amount FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-08-03'", (work11,))
      == "1.00/1000.00")
# close month on accrual: base_amount earned, absence_deduction 0, detail fields
stmt11 = one("SELECT api.close_worker_month(%s,'2026-08-01')", (work11,))
check("accrual close month base 2500 absence 0 paid_days 2.5",
      float(stmt11["base"]) == 2500
      and float(stmt11["absence_deduction"]) == 0
      and float(stmt11["paid_days"]) == 2.5
      and float(stmt11["monthly_salary"]) == 23000, stmt11)
check("accrual statement row/detail frozen with paid_days",
      float(one("SELECT base_amount FROM app.worker_monthly_statements "
                "WHERE worker_id=%s AND month='2026-08-01'", (work11,))) == 2500
      and float(one("SELECT detail->>'paid_days' FROM "
                    "app.worker_monthly_statements "
                    "WHERE worker_id=%s AND month='2026-08-01'",
                    (work11,))) == 2.5)
check("schema_version = 28 after 016",
      one("SELECT schema_version FROM ui.settings") == 28)
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"work_days_per_week":6}',))
# ---- AC: new piece from a purchase facture shows in ui.stock (026) ----
prod_new = one("SELECT api.upsert_product(NULL,'قطعة جديدة من فاتورة','NF-1',1000,1500,0)")
cur.execute("SELECT api.record_purchase(%s,%s::jsonb,'2026-12-22')",
            (sup, json.dumps([{"product_id": str(prod_new), "quantity": 4,
                               "unit_cost": 1000, "sale_price": 1500}])))
row_new = cur.execute(
    "SELECT balance, sale_price FROM ui.stock WHERE id=%s", (prod_new,)) or cur.fetchone()
check("new piece from purchase facture appears in ui.stock with balance 4",
      row_new is not None and float(row_new[0]) == 4 and float(row_new[1]) == 1500,
      row_new)
names = [r[0] for r in cur.execute("SELECT name FROM ui.stock").fetchall()] \
    if False else None
cur.execute("SELECT name FROM ui.stock")
names = [r[0] for r in cur.fetchall()]
check("ui.stock ordered by name", names == sorted(names), names)


events = one("SELECT count(*) FROM app.domain_events")
check("events recorded", events >= 15, events)


# migration 006: search, reports, attachments, settings view
hits = one("SELECT api.search('12345')")
check("search finds vehicle by plate", any(h["kind"] == "vehicle" for h in hits), hits)
hits = one("SELECT api.search('0550000')")
check("search finds customer by phone", any(h["kind"] == "customer" for h in hits), hits)
check("search empty query returns []", one("SELECT api.search('  ')") == [])
cur.execute("SELECT invoiced_ht, cash_in, sales_total, sales_margin FROM ui.report_monthly "
            "WHERE month = '2026-12-01'")
rep = cur.fetchone()
check("report_monthly Dec: invoiced 11600, cash in 6000", float(rep[0]) == 11600 and float(rep[1]) == 6000, rep)
att = one("SELECT api.register_attachment('work_order',%s,'photos/before.jpg',%s,'image/jpeg',482000,'before')",
          (wo["id"], "a" * 64))
label = one("SELECT owner_label FROM ui.attachments WHERE id=%s", (att,))
check("attachment listed with work-order label", label == "2026/1" or "/" in str(label), label)
cur.execute("SELECT workshop_name, tva_services FROM ui.settings")
check("settings view readable", cur.fetchone()[0] == "ورشة النور")
cols = one("SELECT count(*) FROM information_schema.columns "
           "WHERE table_schema='ui' AND table_name='settings' AND column_name='owner_password_hash'")
check("settings view hides password hash", cols == 0, cols)
cur.execute("SET ROLE garage_ui")
check("garage_ui can search", len(one("SELECT api.search('OF-1')")) >= 1)
check("garage_ui can read report_monthly",
      one("SELECT count(*) FROM ui.report_monthly") >= 1)
cur.execute("RESET ROLE")

# migration 007: customer types, job card, part install states
walk = one("SELECT api.upsert_customer(NULL,'زبون عابر','0662222222',NULL,NULL,"
           "'walk_in','walk@example.dz','photos/walk.jpg')")
cur.execute("SELECT customer_type, email, photo_path FROM app.customers WHERE id=%s", (walk,))
check("walk-in customer with email/photo", cur.fetchone() ==
      ("walk_in", "walk@example.dz", "photos/walk.jpg"))
check("existing customer defaults to regular",
      one("SELECT customer_type FROM app.customers WHERE id=%s", (cust,)) == "regular")
veh2 = one("SELECT api.upsert_vehicle(NULL,%s,'Hyundai','Accent','99999-116-16',"
           "2020,'VIN123',NULL,'أبيض')", (walk,))
check("vehicle color stored",
      one("SELECT color FROM app.vehicles WHERE id=%s", (veh2,)) == "أبيض")
prod2 = one("SELECT api.upsert_product(NULL,'مضخة ماء','WP-1',3000,5000,1)")
cur.execute("SELECT api.record_purchase(%s,%s::jsonb,'2026-12-13')",
            (sup, json.dumps([{"product_id": str(prod2), "quantity": 4,
                               "unit_cost": 3200, "sale_price": 5500}])))
check("purchase sale_price updates product",
      float(one("SELECT sale_price FROM app.products WHERE id=%s", (prod2,))) == 5500)

appt2 = one("SELECT api.create_appointment(%s,%s,'2026-12-20 09:00+01',2880,"
            "'مضخة ماء','normal')", (walk, veh2))
check("first appointment opens job card", appt2.get("job_id") is not None
      and appt2.get("job_number") is not None, appt2)
wo2 = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],%s,'normal',90000)",
          (walk, veh2, appt2["id"]))
check("repair reuses appointment job", str(wo2["job_id"]) == str(appt2["job_id"]), wo2)
check("job count for walk-in = 1",
      one("SELECT count(*) FROM app.jobs WHERE customer_id=%s", (walk,)) == 1)

bal_before = float(one("SELECT api.stock_balance(%s)", (prod2,)))
line = one("SELECT api.add_work_order_product(%s,%s,1,NULL,false,'to_order')",
           (wo2["id"], prod2))
check("to_order part does not deduct stock",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_before, line)
inv2 = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (walk, wo2["id"]))
check("invoice draft excludes non-installed part",
      one("SELECT count(*) FROM app.invoice_items WHERE invoice_id=%s", (inv2,)) == 0)
cur.execute("SELECT api.set_part_install_status(%s,'waiting_install')", (line["id"],))
check("waiting_install still no deduction",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_before)
cur.execute("SELECT api.set_part_install_status(%s,'installed')", (line["id"],))
check("installed part deducts stock",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_before - 1)
expect_error("installed part cannot go back",
    "SELECT api.set_part_install_status(%s,'to_order')", (line["id"],), "GM_PART_STATE")
# a second waiting part + photo on the job, then read the whole card
line2 = one("SELECT api.add_work_order_product(%s,%s,1,NULL,false,'to_order')",
            (wo2["id"], prod2))
cur.execute("SELECT api.add_work_order_service(%s,%s,'تركيب مضخة',1,4000)", (wo2["id"], svc))
att2 = one("SELECT api.register_attachment('job',%s,'photos/job1.jpg',%s,'image/jpeg',1000,'gallery')",
           (appt2["job_id"], "b" * 64))
card = one("SELECT api.job_card(%s)", (appt2["job_id"],))
check("job_card has customer type/email",
      card["customer"]["customer_type"] == "walk_in"
      and card["customer"]["email"] == "walk@example.dz", card["customer"])
check("job_card has vehicle color", card["vehicle"]["color"] == "أبيض", card["vehicle"])
check("job_card gathers appointment+repair",
      len(card["appointments"]) == 1 and len(card["work_orders"]) == 1
      and len(card["work_orders"][0]["services"]) == 1, card.keys())
check("job_card parts_waiting has to_order line",
      len(card["parts_waiting"]) == 1
      and card["parts_waiting"][0]["install_status"] == "to_order", card["parts_waiting"])
check("job_card has photo attachment",
      any(a["id"] == str(att2) for a in card["attachments"]), card["attachments"])
check("ui.jobs lists card with waiting count",
      one("SELECT parts_waiting_count FROM ui.jobs WHERE id=%s", (appt2["job_id"],)) == 1)
check("ui.appointments_all filterable by date",
      one("SELECT count(*) FROM ui.appointments_all "
          "WHERE starts_at >= '2026-12-20' AND starts_at < '2026-12-21'") == 1)
check("repair tab views exist",
      one("SELECT count(*) FROM ui.repairs_done") >= 0
      and one("SELECT count(*) FROM ui.repairs_delivered_today") >= 0
      and one("SELECT count(*) FROM ui.repairs_today_scheduled") >= 0)
cur.execute("SET ROLE garage_ui")
check("garage_ui can read job_card",
      one("SELECT (api.job_card(%s)->'job'->>'number') IS NOT NULL", (appt2["job_id"],)))
cur.execute("RESET ROLE")

# migration 008: free-name lines + editable lines
wo3 = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',91000)",
          (walk, veh2))
bal_free = float(one("SELECT api.stock_balance(%s)", (prod2,)))
free = one("SELECT api.add_work_order_product(%s,NULL,2,1200,false,'installed',"
           "'قطعة حرة',700)", (wo3["id"],))
check("free-name part added without catalog product",
      free["product_id"] is None and free["name"] == "قطعة حرة", free)
check("free-name part does not touch stock",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_free)
expect_error("free-name part needs a name",
    "SELECT api.add_work_order_product(%s,NULL,1,100,false,'installed','  ')",
    (wo3["id"],), "GM_LINE_NAME_REQUIRED")
upd = one("SELECT api.update_work_order_product(%s,'قطعة حرة معدلة',3,1500,750,"
          "'installed',false)", (free["id"],))
check("free-name part edited (name/qty/price/cost)",
      upd["name"] == "قطعة حرة معدلة" and float(upd["quantity"]) == 3
      and float(upd["unit_price"]) == 1500 and float(upd["unit_cost"]) == 750, upd)

svc_line = one("SELECT api.add_work_order_service(%s,NULL,'خدمة حرة',1,3000,%s,500)",
               (wo3["id"], work))
one("SELECT api.update_work_order_service(%s,'خدمة حرة معدلة',2,3500,%s,800)",
    (svc_line, work))
earn = one("SELECT COALESCE(sum(amount),0) FROM app.worker_earnings "
           "WHERE work_order_service_id=%s", (svc_line,))
check("service edit price+fee: earnings follow by delta (800*2=1600)",
      float(earn) == 1600, earn)
cur.execute("SELECT description, customer_price FROM app.work_order_services WHERE id=%s",
            (svc_line,))
check("service line edited", cur.fetchone()[0] == "خدمة حرة معدلة")

# catalog part quantity edit adjusts stock by delta (wo2 has draft invoice only)
bal_cat = float(one("SELECT api.stock_balance(%s)", (prod2,)))
one("SELECT api.update_work_order_product(%s,NULL,3,5500,NULL,'installed',false)",
    (line["id"],))
check("installed catalog qty 1->3 deducts 2 more",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_cat - 2)
one("SELECT api.update_work_order_product(%s,NULL,2,5500,NULL,'installed',false)",
    (line["id"],))
check("installed catalog qty 3->2 returns 1 to stock",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_cat - 1)
check("catalog line keeps name snapshot",
      one("SELECT description FROM app.work_order_products WHERE id=%s",
          (line["id"],)) == "مضخة ماء")

# delete lines before approved invoice; installed catalog delete returns stock
tmp_line = one("SELECT api.add_work_order_product(%s,%s,1,NULL,false,'installed')",
               (wo2["id"], prod2))
bal_del = float(one("SELECT api.stock_balance(%s)", (prod2,)))
one("SELECT api.delete_work_order_line('product',%s)", (tmp_line["id"],))
check("deleting installed catalog line returns stock",
      float(one("SELECT api.stock_balance(%s)", (prod2,))) == bal_del + 1)

# free-name installed part invoices at entered price; then lines freeze
inv3 = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (walk, wo3["id"]))
goods = one("SELECT COALESCE(sum(line_ht),0) FROM app.invoice_items "
            "WHERE invoice_id=%s AND kind='goods'", (inv3,))
check("free-name part invoiced 3*1500=4500", float(goods) == 4500, goods)
check("invoice item carries free name",
      one("SELECT description FROM app.invoice_items WHERE invoice_id=%s "
          "AND kind='goods'", (inv3,)) == "قطعة حرة معدلة")
one("SELECT api.approve_invoice(%s)", (inv3,))
expect_error("edit part blocked after approved invoice",
    "SELECT api.update_work_order_product(%s,'x',1,100,NULL,'installed',false)",
    (free["id"],), "GM_INVOICE_LOCKED")
expect_error("edit service blocked after approved invoice",
    "SELECT api.update_work_order_service(%s,'x',1,100,NULL,NULL)",
    (svc_line,), "GM_INVOICE_LOCKED")
expect_error("delete line blocked after approved invoice",
    "SELECT api.delete_work_order_line('product',%s)",
    (free["id"],), "GM_INVOICE_LOCKED")
card3 = one("SELECT api.job_card(%s)", (wo3["job_id"],))
check("job_card exposes free part name",
      any(p["name"] == "قطعة حرة معدلة"
          for p in card3["work_orders"][0]["products"]), card3["work_orders"])

# migration 009: view ids/counts, expense/settings, audit fixes A-L
check("schema_version = 28",
      one("SELECT schema_version FROM ui.settings") == 28)
appt3 = one("SELECT api.create_appointment(%s,%s,'2027-02-01 09:00+01',60,"
            "'فحص','normal')", (cust, veh))
cur.execute("SELECT customer_id, vehicle_id FROM ui.scheduled_repairs WHERE id=%s",
            (appt3["id"],))
row = cur.fetchone()
check("scheduled_repairs has customer_id/vehicle_id",
      str(row[0]) == str(cust) and str(row[1]) == str(veh), row)
cur.execute("SELECT customer_id, vehicle_id FROM ui.current_repairs WHERE id=%s",
            (wo["id"],))
row = cur.fetchone()
check("current_repairs has customer_id/vehicle_id",
      str(row[0]) == str(cust) and str(row[1]) == str(veh), row)
check("invoice_balances.customer_name",
      one("SELECT customer_name FROM ui.invoice_balances WHERE id=%s", (inv,))
      == "أمين ب.")
cur.execute("SELECT photos_count, waiting_parts, appointment_id, work_order_id, "
            "invoice_id FROM ui.jobs WHERE id=%s", (appt2["job_id"],))
row = cur.fetchone()
check("jobs.photos_count counts job attachments", row[0] == 1, row)
check("jobs waiting_parts/appointment/work_order/invoice ids for UI list",
      row[1] == 1 and str(row[2]) == str(appt2["id"])
      and str(row[3]) == str(wo2["id"]) and str(row[4]) == str(inv2), row)

wo_ready = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',92000)",
               (walk, veh2))
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_ready["id"],))
check("repairs_ongoing excludes ready",
      one("SELECT count(*) FROM ui.repairs_ongoing WHERE id=%s",
          (wo_ready["id"],)) == 0
      and one("SELECT count(*) FROM ui.repairs_done WHERE id=%s",
              (wo_ready["id"],)) == 1)

exp = one("SELECT api.record_expense('كهرباء',3500,NULL,NULL)")
check("record_expense with NULL date uses today",
      one("SELECT spent_on = CURRENT_DATE FROM app.expenses WHERE id=%s", (exp,)))
expect_error("record_expense rejects amount <= 0",
    "SELECT api.record_expense('x',0,NULL,NULL)", (), "GM_EXPENSE_AMOUNT")
expect_error("record_expense rejects empty category",
    "SELECT api.record_expense('  ',100,NULL,NULL)", (), "GM_EXPENSE_CATEGORY")

cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"rc":"RC-1","nif":"NIF-1","backup_destination":"D:/bk"}',))
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"rc":null}',))
cur.execute("SELECT rc, nif, backup_destination FROM ui.settings")
row = cur.fetchone()
check("update_settings clears rc with JSON null, keeps absent keys",
      row[0] is None and row[1] == "NIF-1" and row[2] == "D:/bk", row)
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"nif":null,"nis":null,"backup_destination":null,"tva_goods":null}',))
cur.execute("SELECT nif, backup_destination, tva_goods FROM ui.settings")
row = cur.fetchone()
check("update_settings clears nif/backup, numeric null is ignored",
      row[0] is None and row[1] is None and float(row[2]) == 19, row)

# A: credit note does not double-count debt
debt_before = float(one("SELECT debt FROM ui.customer_balances WHERE id=%s", (walk,)))
wo_cn = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',93000)",
            (walk, veh2))
cur.execute("SELECT api.add_work_order_service(%s,%s,'خدمة',1,2000)", (wo_cn["id"], svc))
inv_cn = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (walk, wo_cn["id"]))
one("SELECT api.approve_invoice(%s)", (inv_cn,))
check("debt includes approved invoice",
      float(one("SELECT debt FROM ui.customer_balances WHERE id=%s", (walk,)))
      == debt_before + 2000)
one("SELECT api.credit_note(%s,'خطأ')", (inv_cn,))
check("credit note removes debt (no double count)",
      float(one("SELECT debt FROM ui.customer_balances WHERE id=%s", (walk,)))
      == debt_before)
cur.execute("SELECT check_name FROM api.verify_all() "
            "WHERE check_name='allocation_exceeds_invoice'")
check("verify_all ignores credit-note allocations", cur.fetchall() == [])

# B: duplicate draft + empty approve; I: guard trigger
expect_error("second invoice draft for same repair rejected",
    "SELECT api.create_invoice_draft(%s,%s,NULL,false)", (cust, wo["id"]),
    "GM_INVOICE_EXISTS")
wo_empty = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',94000)",
               (cust, veh))
inv_empty = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)",
                (cust, wo_empty["id"]))
expect_error("approving empty invoice rejected",
    "SELECT api.approve_invoice(%s)", (inv_empty,), "GM_INVOICE_EMPTY")
cur.execute("DELETE FROM app.invoices WHERE id=%s", (inv_empty,))
check("draft invoice delete actually deletes",
      one("SELECT count(*) FROM app.invoices WHERE id=%s", (inv_empty,)) == 0)
expect_error("item insert into approved invoice blocked",
    "INSERT INTO app.invoice_items(invoice_id,kind,description,quantity,"
    "unit_price_ht,line_ht) VALUES (%s,'goods','x',1,10,10)", (inv,),
    "GM_INVOICE_LOCKED")
expect_error("approved->credited may change status only",
    "UPDATE app.invoices SET status='credited', total_ttc=1 WHERE id=%s",
    (inv,), "GM_INVOICE_LOCKED")

# C: allocation validation
expect_error("allocation to draft invoice rejected",
    "SELECT api.record_customer_payment(%s,100,'cash',%s::jsonb)",
    (walk, json.dumps([{"invoice_id": str(inv2), "amount": 100}])),
    "GM_ALLOCATION_STATUS")
expect_error("allocation to another customer's invoice rejected",
    "SELECT api.record_customer_payment(%s,100,'cash',%s::jsonb)",
    (cust, json.dumps([{"invoice_id": str(inv3), "amount": 100}])),
    "GM_ALLOCATION_CUSTOMER")
expect_error("allocation above remaining rejected",
    "SELECT api.record_customer_payment(%s,999999,'cash',%s::jsonb)",
    (cust, json.dumps([{"invoice_id": str(inv), "amount": 999999}])),
    "GM_ALLOCATION_EXCEEDS")
expect_error("allocation to missing invoice rejected",
    "SELECT api.record_customer_payment(%s,100,'cash',%s::jsonb)",
    (cust, json.dumps([{"invoice_id": "00000000-0000-0000-0000-000000000001",
                        "amount": 100}])), "GM_ALLOCATION_INVOICE")

# D: helpers revoked from garage_ui, normal paths still work
cur.execute("SET ROLE garage_ui")
expect_error("garage_ui cannot call log_event helper",
    "SELECT api.log_event('x','y',NULL,'{}'::jsonb)", (), "permission denied")
expect_error("garage_ui cannot call stock_balance helper",
    "SELECT api.stock_balance(%s)", (prod,), "permission denied")
check("garage_ui can read worker_today (inlined overtime)",
      one("SELECT count(*) FROM ui.worker_today") >= 1)
check("garage_ui can read stock (inlined cost/balance)",
      one("SELECT count(*) FROM ui.stock") >= 1)
check("garage_ui can read jobs/current/scheduled with new columns",
      one("SELECT count(*) FROM ui.jobs WHERE photos_count >= 0") >= 1
      and one("SELECT count(*) FROM ui.current_repairs "
              "WHERE customer_id IS NOT NULL") >= 1
      and one("SELECT count(*) FROM ui.scheduled_repairs "
              "WHERE vehicle_id IS NOT NULL") >= 1)
gui_cust = one("SELECT api.upsert_customer(NULL,'زبون واجهة','0553333333')")
check("garage_ui procedure calling helpers internally works", gui_cust is not None)
cur.execute("RESET ROLE")

# F: future month, service earnings on monthly pay, closed month frozen
future_month = str(one("SELECT (date_trunc('month',CURRENT_DATE) "
                       "+ interval '1 month')::date"))
expect_error("closing a future month rejected",
    "SELECT api.close_worker_month(%s,%s)", (work, future_month), "GM_MONTH_FUTURE")
work3 = one("SELECT api.upsert_worker(NULL,'عامل شهري')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-01-01','monthly',26000,0)",
            (work3,))
wo_svc = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',95000)",
             (cust, veh))
cur.execute("SELECT api.add_work_order_service(%s,%s,'خدمة بأجرة',1,5000,%s,1000)",
            (wo_svc["id"], svc, work3))
cur_month = str(one("SELECT date_trunc('month',CURRENT_DATE)::date"))
cur.execute("SELECT extract(day FROM CURRENT_DATE)::int")
for dd in range(1, cur.fetchone()[0]):
    cur.execute("SELECT api.set_attendance(%s,date_trunc('month',CURRENT_DATE)::date + %s,'rest')",
                (work3, dd - 1))
stmt3 = one("SELECT api.close_worker_month(%s,%s)", (work3, cur_month))
check("accrual: rest days earn 0, service earnings still added (1000)",
      float(stmt3["base"]) == 0 and float(stmt3["remaining"]) == 1000, stmt3)
expect_error("attendance in closed month blocked",
    "SELECT api.set_attendance(%s,CURRENT_DATE,'absent')", (work3,),
    "GM_MONTH_CLOSED")
expect_error("bonus in closed month blocked",
    "SELECT api.record_worker_bonus(%s,100,CURRENT_DATE)", (work3,),
    "GM_MONTH_CLOSED")
expect_error("worker payment in closed month blocked",
    "SELECT api.record_worker_payment(%s,100,'advance','cash',CURRENT_DATE)",
    (work3,), "GM_MONTH_CLOSED")

# G: exact repricing across two partial coverages (500 -> 550 -> 650)
prod3 = one("SELECT api.upsert_product(NULL,'قطعة تجريبية','T-1',500,900,0)")
sale3 = one("SELECT api.record_sale(%s,%s::jsonb,true)",
            (cust, json.dumps([{"product_id": str(prod3), "quantity": 10}])))
cur.execute("SELECT api.record_purchase(%s,%s::jsonb)",
            (sup, json.dumps([{"product_id": str(prod3), "quantity": 5,
                               "unit_cost": 600}])))
check("first partial coverage reprices to 550",
      float(one("SELECT unit_cost FROM app.sale_items WHERE sale_id=%s",
                (sale3["id"],))) == 550)
cur.execute("SELECT api.record_purchase(%s,%s::jsonb)",
            (sup, json.dumps([{"product_id": str(prod3), "quantity": 5,
                               "unit_cost": 700}])))
check("second partial coverage reprices to exactly 650",
      float(one("SELECT unit_cost FROM app.sale_items WHERE sale_id=%s",
                (sale3["id"],))) == 650)

# H: empty / zero-quantity items
expect_error("purchase with empty items rejected",
    "SELECT api.record_purchase(%s,'[]'::jsonb)", (sup,), "GM_ITEMS_EMPTY")
expect_error("sale with empty items rejected",
    "SELECT api.record_sale(%s,'[]'::jsonb)", (cust,), "GM_ITEMS_EMPTY")
expect_error("purchase with qty 0 rejected",
    "SELECT api.record_purchase(%s,%s::jsonb)",
    (sup, json.dumps([{"product_id": str(prod3), "quantity": 0, "unit_cost": 1}])),
    "GM_QUANTITY")
expect_error("sale with qty 0 rejected",
    "SELECT api.record_sale(%s,%s::jsonb,true)",
    (cust, json.dumps([{"product_id": str(prod3), "quantity": 0}])), "GM_QUANTITY")
expect_error("return with qty 0 rejected",
    "SELECT api.record_return(%s,0,'x')", (prod3,), "GM_QUANTITY")

# J: converted appointment + postpone overlap
expect_error("starting repair from converted appointment rejected",
    "SELECT api.start_repair(%s,%s,'{}'::uuid[],%s,'normal',90000)",
    (walk, veh2, appt2["id"]), "GM_APPOINTMENT_CONVERTED")
appt_a = one("SELECT api.create_appointment(%s,%s,'2027-03-01 10:00+01',60,"
             "'أ','normal')", (cust, veh))
appt_b = one("SELECT api.create_appointment(%s,%s,'2027-03-01 12:00+01',60,"
             "'ب','normal')", (cust, veh))
expect_error("postpone onto overlapping appointment rejected",
    "SELECT api.postpone_appointment(%s,'2027-03-01 10:30+01','x','customer')",
    (appt_b["id"],), "GM_APPOINTMENT_OVERLAP")

# K: search wildcards are literal
check("search '%' is literal, not a wildcard", one("SELECT api.search('%%')") == [])
check("search '_' is literal, not a wildcard", one("SELECT api.search('_')") == [])
check("search still finds by sku", len(one("SELECT api.search('OF-1')")) >= 1)

# M: reopen work order + worker stats phone/overtime (011)
work6 = one("SELECT api.upsert_worker(NULL,'عامل هاتف','0559999999')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-11-01','daily',3000,750)",
            (work6,))
stats6 = one("SELECT api.worker_month_stats(%s,'2026-11-01')", (work6,))
check("worker stats include phone and overtime_hourly",
      stats6["phone"] == "0559999999"
      and float(stats6["overtime_hourly"]) == 750, stats6)
stats5b = one("SELECT api.worker_month_stats(%s,'2026-11-01')", (work5,))
check("worker stats phone/overtime_hourly null without rate/phone",
      stats5b["phone"] is None and stats5b["overtime_hourly"] is None, stats5b)

wo_r = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',96000)",
           (cust, veh))
expect_error("reopen in_repair work order rejected",
    "SELECT api.reopen_work_order(%s)", (wo_r["id"],), "GM_NOT_REOPENABLE")
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_r["id"],))
check("ready_at set before reopen",
      one("SELECT ready_at IS NOT NULL FROM app.work_orders WHERE id=%s",
          (wo_r["id"],)) is True)
check("reopen ready returns in_repair",
      one("SELECT api.reopen_work_order(%s)", (wo_r["id"],)) == "in_repair")
cur.execute("SELECT status, ready_at, delivered_at, closed_at "
            "FROM app.work_orders WHERE id=%s", (wo_r["id"],))
row = cur.fetchone()
check("reopen ready clears timestamps",
      row[0] == "in_repair" and row[1] is None and row[2] is None
      and row[3] is None, row)
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_r["id"],))
expect_error("delivery blocked before invoice approval (016)",
    "SELECT api.set_work_order_status(%s,'delivered')", (wo_r["id"],),
    "GM_INVOICE_NOT_APPROVED")
cur.execute("SELECT api.add_work_order_service(%s,%s,'خدمة',1,2000)",
            (wo_r["id"], svc))
inv_r = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)",
            (cust, wo_r["id"]))
one("SELECT api.approve_invoice(%s)", (inv_r,))
cur.execute("SELECT api.set_work_order_status(%s,'delivered')", (wo_r["id"],))
check("reopen delivered returns in_repair",
      one("SELECT api.reopen_work_order(%s)", (wo_r["id"],)) == "in_repair")
cur.execute("SELECT status, ready_at, delivered_at, closed_at "
            "FROM app.work_orders WHERE id=%s", (wo_r["id"],))
row = cur.fetchone()
check("reopen delivered clears timestamps",
      row[0] == "in_repair" and row[1] is None and row[2] is None
      and row[3] is None, row)
check("reopen event logged",
      one("SELECT count(*) FROM app.domain_events "
          "WHERE event_type='work_order.reopened' AND entity_id=%s",
          (wo_r["id"],)) == 2)
# approved invoice still freezes lines after reopen
cur.execute("SELECT api.set_work_order_status(%s,'delivered')", (wo_r["id"],))
one("SELECT api.reopen_work_order(%s)", (wo_r["id"],))
expect_error("line edit still blocked by approved invoice after reopen",
    "SELECT api.add_work_order_service(%s,%s,'خدمة أخرى',1,1000)",
    (wo_r["id"], svc), "GM_INVOICE_LOCKED")
check("schema version at least 13",
      one("SELECT schema_version FROM app.settings WHERE id=1") >= 13)


# N: salary formula + day close (012)
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"work_days_per_week":5,"work_start":"08:00","work_end":"16:00",'
             '"absence_coeff":1.0,"late_coeff":1.25,"overtime_coeff":1.25,'
             '"tolerance_minutes":15}',))
check("ui.settings exposes salary settings",
      one("SELECT work_start || '/' || work_end || '/' || work_days_per_week "
          "FROM ui.settings") == "08:00/16:00/5")
# dear's example: S=40000 n=5 H=8 D=23, 2 absent, 3h late beyond tolerance
work7 = one("SELECT api.upsert_worker(NULL,'عامل مثال')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-10-01','monthly',40000,0)",
            (work7,))
for dd in range(1, 32):
    if dd in (1, 2):
        cur.execute("SELECT api.set_attendance(%s,%s,'absent')",
                    (work7, f"2026-10-{dd:02d}"))
    elif dd == 5:
        cur.execute("SELECT api.set_attendance(%s,'2026-10-05','present',"
                    "'2026-10-05 11:15+01','2026-10-05 16:00+01')", (work7,))
    elif dd <= 23:
        cur.execute("SELECT api.set_attendance(%s,%s,'present',"
                    "%s,%s)", (work7, f"2026-10-{dd:02d}",
                               f"2026-10-{dd:02d} 08:00+01",
                               f"2026-10-{dd:02d} 16:00+01"))
    else:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work7, f"2026-10-{dd:02d}"))
stats7 = one("SELECT api.worker_month_stats(%s,'2026-10-01')", (work7,))
check("dear example accrual: 21 paid days earned 36521.74, absence 0",
      float(stats7["paid_days"]) == 21
      and float(stats7["base"]) == 36521.74
      and float(stats7["absence_deduction"]) == 0, stats7)
check("dear example late 180min deduction 815.22",
      stats7["late_minutes"] == 180 and float(stats7["late_deduction"]) == 815.22, stats7)
check("dear example daily/hourly/D",
      float(stats7["daily_rate"]) == 1739.13 and float(stats7["hourly_rate"]) == 217.39
      and float(stats7["work_days_month"]) == 23, stats7)
check("dear example net 35706.52", float(stats7["remaining"]) == 35706.52, stats7)

# tolerance, early departure, overtime, worker coeff override (daily 1000, hourly 125)
work8 = one("SELECT api.upsert_worker(NULL,'عامل معامل')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-10-01','monthly',23000,0,2.0)",
            (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-01','present',"
            "'2026-10-01 08:14+01','2026-10-01 16:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-02','present',"
            "'2026-10-02 08:20+01','2026-10-02 16:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-03','present',"
            "'2026-10-03 08:00+01','2026-10-03 15:00+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-04','present',"
            "'2026-10-04 08:00+01','2026-10-04 17:15+01')", (work8,))
cur.execute("SELECT api.set_attendance(%s,'2026-10-07','present',"
            "'2026-10-07 08:00+01',NULL)", (work8,))
for dd in (1, 2, 3, 4, 6, 7):
    one("SELECT api.close_day(%s)", (f"2026-10-{dd:02d}",))
cur.execute("SELECT work_date, status, late_minutes, early_minutes, "
            "overtime_minutes, overtime_amount, late_deduction "
            "FROM app.worker_day_wages WHERE worker_id=%s ORDER BY work_date",
            (work8,))
snap = {str(r[0]): r for r in cur.fetchall()}
check("tolerance: 14min late = 0", snap["2026-10-01"][2] == 0, snap)
check("tolerance: 20min late = 5", snap["2026-10-02"][2] == 5, snap)
check("early departure 15:00 = 45min early", snap["2026-10-03"][3] == 45, snap)
check("overtime after end+15: 17:15 = 60min, coeff override 2.0 -> 250",
      snap["2026-10-04"][4] == 60 and float(snap["2026-10-04"][5]) == 250, snap)
check("unmarked day at close = absent", snap["2026-10-06"][1] == "absent", snap)
check("missing checkout = work end (no early/overtime)",
      snap["2026-10-07"][3] == 0 and snap["2026-10-07"][4] == 0, snap)
stats8 = one("SELECT api.worker_month_stats(%s,'2026-10-01')", (work8,))
check("stats effective overtime coeff is worker override",
      float(stats8["overtime_coeff"]) == 2.0, stats8)

# close_pending_days catches up yesterday
work9 = one("SELECT api.upsert_worker(NULL,'عامل أمس')")
cur.execute("SELECT api.set_worker_pay_rate(%s,CURRENT_DATE-30,'monthly',23000,0)",
            (work9,))
cur.execute("SELECT api.set_attendance(%s,CURRENT_DATE-1,'present',"
            "(CURRENT_DATE-1 + time '09:00') AT TIME ZONE 'Africa/Algiers',"
            "(CURRENT_DATE-1 + time '16:00') AT TIME ZONE 'Africa/Algiers')",
            (work9,))
pend = one("SELECT api.close_pending_days()")
check("close_pending_days closed at least yesterday", pend["days_closed"] >= 1, pend)
check("pending snapshot late 45min",
      one("SELECT late_minutes FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date=CURRENT_DATE-1", (work9,)) == 45)
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"work_days_per_week":6}',))


# O: day-overlap fix (013) — late and overtime never share a minute.
# Settings back to dear's example frame: n=5, 08:00-16:00, tol 15.
# Worker monthly 23000, D=23 -> daily 1000, hourly 125.
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"work_days_per_week":5,"work_start":"08:00","work_end":"16:00",'
             '"absence_coeff":1.0,"late_coeff":1.25,"overtime_coeff":1.25,'
             '"tolerance_minutes":15}',))
work10 = one("SELECT api.upsert_worker(NULL,'عمر')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-09-01','monthly',23000,0)",
            (work10,))
overlap_cases = [
    # (day, status, check_in, check_out)
    (1, 'present', '22:06:00', '22:06:30'),  # dear's photo: ~zero worked
    (2, 'present', '11:15', '16:00'),   # 3h late beyond tolerance
    (3, 'present', '08:14', '16:00'),   # inside tolerance
    (4, 'present', '08:20', '16:00'),   # 5min beyond tolerance
    (5, 'present', '08:00', '15:00'),   # early departure
    (6, 'present', '08:00', '17:15'),   # overtime past end+15
    (7, 'half_day', '08:00', '12:00'),  # half day, no double count
    (8, 'present', '17:00', '19:00'),   # night work only
    (9, 'present', '10:00:00', '10:00:30'),  # ~zero worked mid-day
]
for dd, status, tin, tout in overlap_cases:
    cur.execute("SELECT api.set_attendance(%s,%s,%s,%s,%s)",
                (work10, f"2026-09-{dd:02d}", status,
                 f"2026-09-{dd:02d} {tin}+01", f"2026-09-{dd:02d} {tout}+01"))
    one("SELECT api.close_day(%s)", (f"2026-09-{dd:02d}",))
cur.execute("SELECT work_date, late_minutes, early_minutes, overtime_minutes, "
            "absence_days, absence_deduction, late_deduction, overtime_amount "
            "FROM app.worker_day_wages WHERE worker_id=%s "
            "AND work_date >= '2026-09-01' ORDER BY work_date", (work10,))
ov = {str(r[0]): r for r in cur.fetchall()}
check("overlap: in=out=22:06 -> late 465, overtime 0",
      ov["2026-09-01"][1] == 465 and ov["2026-09-01"][2] == 0
      and ov["2026-09-01"][3] == 0
      and float(ov["2026-09-01"][6]) == 1210.94
      and float(ov["2026-09-01"][7]) == 0, ov)
check("overlap: 11:15-16:00 -> late 180 (dear example unchanged)",
      ov["2026-09-02"][1] == 180 and ov["2026-09-02"][2] == 0
      and ov["2026-09-02"][3] == 0, ov)
check("overlap: tolerance 14min late = 0 deduction",
      ov["2026-09-03"][1] == 0 and ov["2026-09-03"][2] == 0, ov)
check("overlap: tolerance 20min late = 5",
      ov["2026-09-04"][1] == 5 and ov["2026-09-04"][2] == 0, ov)
check("overlap: early departure 15:00 = 45 early",
      ov["2026-09-05"][1] == 0 and ov["2026-09-05"][2] == 45, ov)
check("overlap: overtime 17:15 = 60min, no deduction",
      ov["2026-09-06"][3] == 60 and ov["2026-09-06"][1] == 0
      and ov["2026-09-06"][2] == 0, ov)
check("overlap: half_day 08-12 -> 0.5 absence, no minute deduction",
      float(ov["2026-09-07"][4]) == 0.5
      and ov["2026-09-07"][1] == 0 and ov["2026-09-07"][2] == 0
      and float(ov["2026-09-07"][5]) == 0
      and float(ov["2026-09-07"][6]) == 0, ov)
check("overlap: night 17-19 -> deduction 465 and overtime 120",
      ov["2026-09-08"][1] == 465 and ov["2026-09-08"][2] == 0
      and ov["2026-09-08"][3] == 120, ov)
check("overlap: zero worked mid-day -> late+early = 465",
      ov["2026-09-09"][1] + ov["2026-09-09"][2] == 465
      and ov["2026-09-09"][3] == 0, ov)

# purge on reapply (014): open-month snapshots recompute, closed frozen.
cur.execute("INSERT INTO app.worker_monthly_statements(worker_id, month, "
            "pay_type) VALUES (%s,'2026-08-01','monthly')", (work10,))
cur.execute("INSERT INTO app.worker_day_wages(worker_id, work_date, status, "
            "late_minutes, overtime_minutes) "
            "VALUES (%s,'2026-08-15','present',831,351)", (work10,))
cur.execute((ROOT / "db" / "postgres" / "014_accrual_salary.sql")
            .read_text(encoding="utf-8"))
check("purge drops open-month snapshots",
      one("SELECT count(*) FROM app.worker_day_wages WHERE worker_id=%s "
          "AND work_date >= '2026-09-01'", (work10,)) == 0)
check("purge keeps closed-month snapshots frozen",
      one("SELECT late_minutes FROM app.worker_day_wages WHERE worker_id=%s "
          "AND work_date='2026-08-15'", (work10,)) == 831)
check("schema_version = 28 after 014 reapply",
      one("SELECT schema_version FROM ui.settings") == 28)
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"work_days_per_week":6}',))


# P: accrual salary model (014) — absence earns 0, deducts 0.
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"work_days_per_week":5,"work_start":"08:00","work_end":"16:00",'
             '"late_coeff":1.25,"overtime_coeff":1.25,'
             '"tolerance_minutes":15}',))
# worked 1 day, absent 1 day: earned = daily, not zero (dear's injustice case)
work11 = one("SELECT api.upsert_worker(NULL,'عامل استحقاق')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',23000,0)",
            (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-03','present',"
            "'2026-08-03 08:00+01','2026-08-03 16:00+01')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-04','absent')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-05','paid_leave')", (work11,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-06','half_day',"
            "'2026-08-06 08:00+01','2026-08-06 12:00+01')", (work11,))
for dd in range(1, 32):
    if dd not in (3, 4, 5, 6):
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work11, f"2026-08-{dd:02d}"))
stats11 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work11,))
check("accrual worked1+absent1+paid_leave1+half0.5: paid 2.5, base 2500",
      float(stats11["paid_days"]) == 2.5
      and float(stats11["base"]) == 2500
      and float(stats11["absence_deduction"]) == 0
      and float(stats11["remaining"]) == 2500, stats11)
# mid-month: 1 present day only -> base = daily, not full salary
work12 = one("SELECT api.upsert_worker(NULL,'عامل منتصف شهر')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',23000,0)",
            (work12,))
cur.execute("SELECT api.set_attendance(%s,'2026-08-03','present',"
            "'2026-08-03 08:00+01','2026-08-03 16:00+01')", (work12,))
for dd in range(1, 32):
    if dd != 3:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work12, f"2026-08-{dd:02d}"))
stats12 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work12,))
check("accrual mid-month present1: base = daily 1000, monthly_salary 23000",
      float(stats12["base"]) == 1000
      and float(stats12["monthly_salary"]) == 23000, stats12)
# full attendance D=23 days earns exactly S (no rounding drift)
work13 = one("SELECT api.upsert_worker(NULL,'عامل كامل')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-08-01','monthly',40000,0)",
            (work13,))
for dd in range(1, 32):
    if dd <= 23:
        cur.execute("SELECT api.set_attendance(%s,%s,'present',%s,%s)",
                    (work13, f"2026-08-{dd:02d}",
                     f"2026-08-{dd:02d} 08:00+01",
                     f"2026-08-{dd:02d} 16:00+01"))
    else:
        cur.execute("SELECT api.set_attendance(%s,%s,'rest')",
                    (work13, f"2026-08-{dd:02d}"))
stats13 = one("SELECT api.worker_month_stats(%s,'2026-08-01')", (work13,))
check("accrual full attendance 23 days: base = S exactly 40000",
      float(stats13["paid_days"]) == 23
      and float(stats13["base"]) == 40000, stats13)
# snapshot carries paid_days/earned_amount; absent day earns 0
one("SELECT api.close_day('2026-08-04')")
check("accrual snapshot absent day: paid 0, earned 0, deduction 0",
      one("SELECT paid_days || '/' || earned_amount || '/' || "
          "absence_deduction FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-08-04'", (work11,))
      == "0.00/0.00/0.00")
one("SELECT api.close_day('2026-08-03')")
check("accrual snapshot present day: paid 1, earned = daily 1000",
      one("SELECT paid_days || '/' || earned_amount FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-08-03'", (work11,))
      == "1.00/1000.00")
# close month on accrual: base_amount earned, absence_deduction 0, detail fields
stmt11 = one("SELECT api.close_worker_month(%s,'2026-08-01')", (work11,))
check("accrual close month base 2500 absence 0 paid_days 2.5",
      float(stmt11["base"]) == 2500
      and float(stmt11["absence_deduction"]) == 0
      and float(stmt11["paid_days"]) == 2.5
      and float(stmt11["monthly_salary"]) == 23000, stmt11)
check("accrual statement row/detail frozen with paid_days",
      float(one("SELECT base_amount FROM app.worker_monthly_statements "
                "WHERE worker_id=%s AND month='2026-08-01'", (work11,))) == 2500
      and float(one("SELECT detail->>'paid_days' FROM "
                    "app.worker_monthly_statements "
                    "WHERE worker_id=%s AND month='2026-08-01'",
                    (work11,))) == 2.5)
check("schema_version = 28 after 016",
      one("SELECT schema_version FROM ui.settings") == 28)
cur.execute("SELECT api.update_settings(%s::jsonb)", ('{"work_days_per_week":6}',))


# --- Q: manual per-worker day-close confirmation (015) ---
# n=6 -> D=27, 08:00-16:00, tolerance 15. Salary 27000 -> daily 1000.
work14 = one("SELECT api.upsert_worker(NULL,'عامل تأكيد أ')")
work15 = one("SELECT api.upsert_worker(NULL,'عامل تأكيد ب')")
for wq in (work14, work15):
    cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-09-01','monthly',27000,0)",
                (wq,))
# A present, 1h late beyond tolerance (09:15 in), out on time.
cur.execute("SELECT api.set_attendance(%s,'2026-09-07','present',%s,%s)",
            (work14, "2026-09-07 09:15+01", "2026-09-07 16:00+01"))
# B unrecorded that day.
snap_before = one("SELECT count(*) FROM app.worker_day_wages "
                  "WHERE work_date='2026-09-07' AND worker_id IN (%s,%s)",
                  (work14, work15))
preview = one("SELECT api.preview_day_close('2026-09-07')")
pv = {r["worker_id"]: r for r in preview}
check("preview persists nothing",
      one("SELECT count(*) FROM app.worker_day_wages "
          "WHERE work_date='2026-09-07' AND worker_id IN (%s,%s)",
          (work14, work15)) == snap_before == 0)
check("preview A: present recorded late 60 earned 1000 net 1000-156.25",
      pv[str(work14)]["status"] == "present"
      and pv[str(work14)]["recorded"] is True
      and pv[str(work14)]["late_minutes"] == 60
      and float(pv[str(work14)]["earned_amount"]) == 1000
      and float(pv[str(work14)]["late_deduction"]) == 156.25
      and float(pv[str(work14)]["net_day"]) == 843.75
      and pv[str(work14)]["already_closed"] is False
      and pv[str(work14)]["month_closed"] is False, pv.get(str(work14)))
check("preview B: unrecorded absent earned 0 net 0",
      pv[str(work15)]["status"] == "absent"
      and pv[str(work15)]["recorded"] is False
      and float(pv[str(work15)]["earned_amount"]) == 0
      and float(pv[str(work15)]["net_day"]) == 0, pv.get(str(work15)))
# close only A
res_q = one("SELECT api.close_day_workers('2026-09-07', %s::uuid[])",
            ([str(work14)],))
check("close_day_workers subset: workers 1 late 60",
      res_q["workers"] == 1 and res_q["late_minutes"] == 60, res_q)
check("close subset snapshot matches preview, B untouched",
      one("SELECT late_minutes || '/' || earned_amount || '/' || "
          "late_deduction FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-09-07'", (work14,))
      == "60/1000.00/156.25"
      and one("SELECT count(*) FROM app.worker_day_wages "
              "WHERE worker_id=%s AND work_date='2026-09-07'",
              (work15,)) == 0)
preview2 = one("SELECT api.preview_day_close('2026-09-07')")
pv2 = {r["worker_id"]: r for r in preview2}
check("preview already_closed flag after close",
      pv2[str(work14)]["already_closed"] is True
      and pv2[str(work15)]["already_closed"] is False)
# month_closed: close B's month, drop B snapshot, subset close must skip B
one("SELECT api.close_worker_month(%s,'2026-09-01')", (work15,))
cur.execute("DELETE FROM app.worker_day_wages "
            "WHERE worker_id=%s AND work_date='2026-09-07'", (work15,))
preview3 = one("SELECT api.preview_day_close('2026-09-07')")
pv3 = {r["worker_id"]: r for r in preview3}
check("preview month_closed flag",
      pv3[str(work15)]["month_closed"] is True
      and pv3[str(work14)]["month_closed"] is False)
res_q2 = one("SELECT api.close_day_workers('2026-09-07', %s::uuid[])",
             ([str(work15)],))
check("close_day_workers skips month-closed worker",
      res_q2["workers"] == 0
      and one("SELECT count(*) FROM app.worker_day_wages "
              "WHERE worker_id=%s AND work_date='2026-09-07'",
              (work15,)) == 0, res_q2)
check("close_day_workers empty list closes nobody",
      one("SELECT api.close_day_workers('2026-09-07', ARRAY[]::uuid[])")
      ["workers"] == 0)


# --- R: delivery guard + services catalog + manual close only (016) ---
wo_d = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',97000)",
           (cust, veh))
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_d["id"],))
expect_error("delivery blocked with no invoice",
    "SELECT api.set_work_order_status(%s,'delivered')", (wo_d["id"],),
    "GM_INVOICE_NOT_APPROVED")
# name-only service line registers in the services catalog at passed price
line_d = one("SELECT api.add_work_order_service(%s,NULL,'خدمة تسليم تجريبية',1,1500)",
             (wo_d["id"],))
svc_d = one("SELECT service_id FROM app.work_order_services WHERE id=%s",
            (line_d,))
check("service line registers catalog row with editable price",
      svc_d is not None
      and float(one("SELECT default_price FROM app.services WHERE id=%s",
                    (svc_d,))) == 1500
      and float(one("SELECT customer_price FROM app.work_order_services "
                    "WHERE id=%s", (line_d,))) == 1500)
inv_d = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)",
            (cust, wo_d["id"]))
expect_error("delivery blocked with draft invoice",
    "SELECT api.set_work_order_status(%s,'delivered')", (wo_d["id"],),
    "GM_INVOICE_NOT_APPROVED")
one("SELECT api.approve_invoice(%s)", (inv_d,))
check("approved invoice remaining is full debt 1500",
      float(one("SELECT remaining FROM ui.invoice_balances WHERE id=%s",
                (inv_d,))) == 1500)
cur.execute("SELECT api.set_work_order_status(%s,'delivered')", (wo_d["id"],))
check("delivery allowed after approval with debt",
      one("SELECT status FROM app.work_orders WHERE id=%s",
          (wo_d["id"],)) == "delivered")
# approved and fully paid also delivers
wo_p = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',98000)",
           (cust, veh))
cur.execute("SELECT api.add_work_order_service(%s,%s,'خدمة مدفوعة',1,2000)",
            (wo_p["id"], svc))
inv_p = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)",
            (cust, wo_p["id"]))
one("SELECT api.approve_invoice(%s)", (inv_p,))
one("SELECT api.record_customer_payment(%s,2000,'cash',%s::jsonb)",
    (cust, json.dumps([{"invoice_id": str(inv_p), "amount": 2000}])))
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_p["id"],))
cur.execute("SELECT api.set_work_order_status(%s,'delivered')", (wo_p["id"],))
check("delivery allowed after approval fully paid",
      one("SELECT status FROM app.work_orders WHERE id=%s",
          (wo_p["id"],)) == "delivered"
      and float(one("SELECT remaining FROM ui.invoice_balances WHERE id=%s",
                    (inv_p,))) == 0)
# upsert_service: create, then same normalized name updates price, no dup
svc_u = one("SELECT api.upsert_service(NULL,'خدمة كتالوج','Catalogue',1000)")
svc_u2 = one("SELECT api.upsert_service(NULL,'  خدمة كتالوج  ',NULL,1250)")
check("upsert_service same name updates price without duplicate",
      str(svc_u) == str(svc_u2)
      and one("SELECT count(*) FROM app.services WHERE deleted_at IS NULL "
              "AND lower(btrim(name_ar))='خدمة كتالوج'") == 1
      and float(one("SELECT default_price FROM app.services WHERE id=%s",
                    (svc_u,))) == 1250)
svc_u3 = one("SELECT api.upsert_service(%s,'خدمة كتالوج','Catalogue',1400)",
             (svc_u,))
check("upsert_service by id updates editable price",
      str(svc_u3) == str(svc_u)
      and float(one("SELECT default_price FROM app.services WHERE id=%s",
                    (svc_u,))) == 1400)
# name-only line reusing existing catalog name updates its price
wo_s = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',99000)",
           (cust, veh))
line_s = one("SELECT api.add_work_order_service(%s,NULL,'خدمة كتالوج',2,1600)",
             (wo_s["id"],))
check("service line reuses catalog row and edited price",
      str(one("SELECT service_id FROM app.work_order_services WHERE id=%s",
              (line_s,))) == str(svc_u)
      and float(one("SELECT default_price FROM app.services WHERE id=%s",
                    (svc_u,))) == 1600
      and float(one("SELECT customer_price FROM app.work_order_services "
                    "WHERE id=%s", (line_s,))) == 1600)
# manual day close only: garage_ui cannot call close_pending_days
cur.execute("SET ROLE garage_ui")
expect_error("garage_ui cannot call close_pending_days",
    "SELECT api.close_pending_days()", (), "permission denied")
cur.execute("RESET ROLE")
check("schema_version = 28 after 016",
      one("SELECT schema_version FROM ui.settings") == 28)


# --- S: job_id never NULL + invoice reopen (017) ---
# direct insert bypassing start_repair (dev seed / import): trigger fills job
wo_direct = one("INSERT INTO app.work_orders(number,year,customer_id,vehicle_id,status) "
                "VALUES (900001,2026,%s,%s,'in_repair') RETURNING id", (cust, veh))
check("direct work order insert gets job_id (trigger)",
      one("SELECT job_id FROM app.work_orders WHERE id=%s", (wo_direct,)) is not None
      and one("SELECT job_id FROM ui.repairs_ongoing WHERE id=%s",
              (wo_direct,)) is not None)
appt_direct = one("INSERT INTO app.appointments(customer_id,vehicle_id,starts_at,status) "
                  "VALUES (%s,%s,now()+interval '1 day','booked') RETURNING id",
                  (cust, veh))
check("direct appointment insert gets job_id, scheduled view exposes it",
      one("SELECT job_id FROM ui.scheduled_repairs WHERE id=%s",
          (appt_direct,)) is not None)
# legacy NULL row (trigger disabled): reapplying 017 backfills it
cur.execute("ALTER TABLE app.work_orders DISABLE TRIGGER work_orders_fill_job")
wo_legacy = one("INSERT INTO app.work_orders(number,year,customer_id,vehicle_id,status) "
                "VALUES (900002,2026,%s,%s,'waiting_part') RETURNING id", (cust, veh))
cur.execute("ALTER TABLE app.work_orders ENABLE TRIGGER work_orders_fill_job")
check("legacy row really has NULL job_id before backfill",
      one("SELECT job_id FROM app.work_orders WHERE id=%s", (wo_legacy,)) is None)
cur.execute((ROOT / "db" / "postgres" / "017_invoice_reopen.sql")
            .read_text(encoding="utf-8"))
check("017 backfill: ongoing view job_id non-null and job exists in ui.jobs",
      one("SELECT job_id FROM ui.repairs_ongoing WHERE id=%s",
          (wo_legacy,)) is not None
      and one("SELECT count(*) FROM ui.jobs WHERE id="
              "(SELECT job_id FROM app.work_orders WHERE id=%s)",
              (wo_legacy,)) == 1)
check("no NULL job_id anywhere in repair views",
      one("SELECT count(*) FROM ui.current_repairs WHERE job_id IS NULL") == 0
      and one("SELECT count(*) FROM ui.scheduled_repairs WHERE job_id IS NULL") == 0
      and one("SELECT count(*) FROM ui.repairs_delivered_today "
              "WHERE job_id IS NULL") == 0)
# invoice open/close freely until paid (wo_s: service 2 x 1600 = 3200)
inv_r = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (cust, wo_s["id"]))
appr_r = one("SELECT api.approve_invoice(%s)", (inv_r,))
cur.execute("SELECT api.set_work_order_status(%s,'ready')", (wo_s["id"],))
reopened = one("SELECT api.reopen_invoice(%s)", (inv_r,))
check("reopen approved unpaid invoice -> draft, number cleared",
      reopened["status"] == "draft"
      and one("SELECT status FROM app.invoices WHERE id=%s", (inv_r,)) == "draft"
      and one("SELECT number FROM app.invoices WHERE id=%s", (inv_r,)) is None)
expect_error("delivery blocked again after reopen (draft)",
    "SELECT api.set_work_order_status(%s,'delivered')", (wo_s["id"],),
    "GM_INVOICE_NOT_APPROVED")
check("reopen of a draft is a no-op",
      one("SELECT api.reopen_invoice(%s)", (inv_r,))["status"] == "draft")
appr_r2 = one("SELECT api.approve_invoice(%s)", (inv_r,))
check("re-approve works with a fresh number, totals recomputed",
      appr_r2["number"] != appr_r["number"]
      and float(appr_r2["total_ttc"]) == 3200, appr_r2)
one("SELECT api.record_customer_payment(%s,1000,'cash',%s::jsonb)",
    (cust, json.dumps([{"invoice_id": str(inv_r), "amount": 1000}])))
expect_error("reopen with allocated payment rejected",
    "SELECT api.reopen_invoice(%s)", (inv_r,), "GM_INVOICE_HAS_PAYMENTS")
cur.execute("SET ROLE garage_ui")
expect_error("garage_ui can call reopen_invoice (grant, paid guard fires)",
    "SELECT api.reopen_invoice(%s)", (inv_r,), "GM_INVOICE_HAS_PAYMENTS")
cur.execute("RESET ROLE")
check("schema_version = 28 after 017",
      one("SELECT schema_version FROM ui.settings") == 28)



# --- T: workshop logo in settings (018) ---
logo_png = "data:image/png;base64,iVBORw0KGgo="
cur.execute("SELECT api.update_settings(%s::jsonb)",
            (json.dumps({"logo_data": logo_png}),))
check("logo set via update_settings, exposed in ui.settings",
      one("SELECT logo_data FROM ui.settings") == logo_png)
cur.execute("SELECT api.update_settings(%s::jsonb)",
            (json.dumps({"logo_data": "data:image/svg+xml;base64,PHN2Zz48L3N2Zz4="}),))
check("svg logo accepted",
      one("SELECT logo_data FROM ui.settings").startswith("data:image/svg+xml"))
expect_error("logo with bad prefix rejected",
    "SELECT api.update_settings(%s::jsonb)",
    (json.dumps({"logo_data": "data:text/html;base64,PGI+"}),),
    "GM_LOGO_INVALID")
expect_error("oversized logo rejected",
    "SELECT api.update_settings(%s::jsonb)",
    (json.dumps({"logo_data": "data:image/png;base64," + "A" * 2000001}),),
    "GM_LOGO_TOO_BIG")
cur.execute("SELECT api.update_settings(%s::jsonb)",
            (json.dumps({"logo_data": None}),))
check("logo cleared with null",
      one("SELECT logo_data FROM ui.settings") is None)
check("logo payload not copied into event log",
      one("SELECT count(*) FROM app.domain_events "
          "WHERE payload::text LIKE '%%iVBORw0KGgo%%'") == 0)
check("schema_version = 28 after 018",
      one("SELECT schema_version FROM ui.settings") == 28)

# --- U: predefined expense categories (019) ---
check("predefined expense categories seeded",
      one("SELECT count(*) FROM ui.expense_categories WHERE name IN "
          "('كراء','كهرباء وماء','وقود','أدوات ومعدات','صيانة','نقل',"
          "'ضرائب ورسوم','أجور وخدمات','أخرى')") == 9)
# earlier free-text expense ('كهرباء', section I) was backfilled
check("backfill linked legacy expense to a category",
      one("SELECT count(*) FROM app.expenses WHERE category_id IS NULL") == 0)
check("backfill created category for legacy name",
      one("SELECT count(*) FROM ui.expense_categories WHERE name='كهرباء' "
          "AND usage_count >= 1") == 1)
cat_fuel = one("SELECT id FROM ui.expense_categories WHERE name='وقود'")
exp_id = one("SELECT api.record_expense(%s::uuid, 2000, NULL, 'بنزين')",
             (cat_fuel,))
check("record_expense by category_id syncs text + id",
      one("SELECT category='وقود' AND category_id=%s FROM app.expenses "
          "WHERE id=%s", (cat_fuel, exp_id)))
exp_new = one("SELECT api.record_expense('قهوة للعمال', 300, NULL, NULL)")
check("record_expense by new name creates category",
      one("SELECT count(*) FROM ui.expense_categories "
          "WHERE name='قهوة للعمال' AND usage_count=1") == 1
      and one("SELECT category_id IS NOT NULL FROM app.expenses WHERE id=%s",
              (exp_new,)))
cat_coffee = one("SELECT id FROM ui.expense_categories WHERE name='قهوة للعمال'")
check("upsert same normalized name merges, no duplicate",
      one("SELECT api.upsert_expense_category(NULL,'  قهوة للعمال ')") == cat_coffee
      and one("SELECT count(*) FROM app.expense_categories "
              "WHERE lower(btrim(name))='قهوة للعمال'") == 1)
cat_new = one("SELECT api.upsert_expense_category(NULL,'تنظيف',true,95)")
check("add category via upsert",
      one("SELECT sort_order FROM ui.expense_categories WHERE id=%s",
          (cat_new,)) == 95)
one("SELECT api.upsert_expense_category(%s,'تنظيف الورشة',false,96)",
    (cat_new,))
check("edit category name/active/sort",
      one("SELECT name='تنظيف الورشة' AND NOT is_active AND sort_order=96 "
          "FROM ui.expense_categories WHERE id=%s", (cat_new,)))
exp_clean = one("SELECT api.record_expense(%s::uuid, 500, NULL, NULL)",
                (cat_new,))
one("SELECT api.upsert_expense_category(%s,'تنظيف عام',true,96)", (cat_new,))
check("rename syncs linked expense text",
      one("SELECT category FROM app.expenses WHERE id=%s",
          (exp_clean,)) == 'تنظيف عام')
expect_error("edit to another category's name rejected",
    "SELECT api.upsert_expense_category(%s,'وقود')", (cat_new,),
    "GM_CATEGORY_EXISTS")
expect_error("empty category name rejected",
    "SELECT api.upsert_expense_category(NULL,'  ')", (), "GM_CATEGORY_NAME")
expect_error("delete used category rejected",
    "SELECT api.delete_expense_category(%s)", (cat_fuel,),
    "GM_CATEGORY_IN_USE")
cat_tmp = one("SELECT api.upsert_expense_category(NULL,'مؤقتة')")
cur.execute("SELECT api.delete_expense_category(%s)", (cat_tmp,))
check("delete unused category works",
      one("SELECT count(*) FROM app.expense_categories WHERE id=%s",
          (cat_tmp,)) == 0)
expect_error("record_expense unknown category_id rejected",
    "SELECT api.record_expense(gen_random_uuid(),100,NULL,NULL)", (),
    "GM_EXPENSE_CATEGORY_NOT_FOUND")
# direct insert (seed/import path) gets category via trigger
cur.execute("INSERT INTO app.expenses(category, amount) "
            "VALUES ('إعلانات', 700) RETURNING id")
exp_direct = cur.fetchone()[0]
check("direct expense insert auto-links category",
      one("SELECT category_id IS NOT NULL FROM app.expenses WHERE id=%s",
          (exp_direct,))
      and one("SELECT count(*) FROM ui.expense_categories "
              "WHERE name='إعلانات'") == 1)
cur.execute("SET ROLE garage_ui")
check("garage_ui reads expense categories with usage",
      one("SELECT usage_count FROM ui.expense_categories "
          "WHERE name='وقود'") >= 1)
cur.execute("RESET ROLE")
# idempotent re-apply: seeds/backfill do not duplicate
cur.execute((ROOT / "db" / "postgres" /
             "019_expense_categories.sql").read_text(encoding="utf-8"))
check("019 reapply idempotent, seeds not duplicated",
      one("SELECT count(*) FROM app.expense_categories WHERE name='كراء'") == 1
      and one("SELECT count(*) FROM app.expenses "
              "WHERE category_id IS NULL") == 0)
check("schema_version = 28 after 019",
      one("SELECT schema_version FROM ui.settings") == 28)


# --- V: purchase invoice lines view (020) ---
pur_v = one("SELECT api.record_purchase(%s,%s::jsonb)",
            (sup, json.dumps([
                {"product_id": str(prod), "quantity": 10, "unit_cost": 500},
                {"product_id": str(prod2), "quantity": 2, "unit_cost": 3000}])))
cur.execute("SELECT product_name, quantity, unit_cost, line_total "
            "FROM ui.purchase_items WHERE purchase_id=%s ORDER BY line_total",
            (pur_v["id"],))
rows_v = cur.fetchall()
check("purchase_items view returns lines with names and totals",
      len(rows_v) == 2
      and rows_v[0][0] == 'فلتر زيت' and float(rows_v[0][1]) == 10
      and float(rows_v[0][2]) == 500 and float(rows_v[0][3]) == 5000
      and rows_v[1][0] == 'مضخة ماء' and float(rows_v[1][3]) == 6000, rows_v)
check("purchase_items line totals sum to purchase total",
      float(one("SELECT sum(line_total) FROM ui.purchase_items "
                "WHERE purchase_id=%s", (pur_v["id"],)))
      == float(one("SELECT total FROM ui.purchases WHERE id=%s",
                   (pur_v["id"],))))
cur.execute("SET ROLE garage_ui")
check("garage_ui reads purchase_items",
      one("SELECT count(*) FROM ui.purchase_items WHERE purchase_id=%s",
          (pur_v["id"],)) == 2)
cur.execute("RESET ROLE")
cur.execute((ROOT / "db" / "postgres" /
             "020_purchase_items_view.sql").read_text(encoding="utf-8"))
check("020 reapply idempotent",
      one("SELECT count(*) FROM ui.purchase_items WHERE purchase_id=%s",
          (pur_v["id"],)) == 2)
check("schema_version = 28 after 020",
      one("SELECT schema_version FROM ui.settings") == 28)

# --- W: first-run setup flag (021) ---
check("fresh install setup_done false (migration ran on empty DB)",
      one("SELECT setup_done FROM ui.settings") is False)
cur.execute("SELECT api.update_settings(%s::jsonb)",
            ('{"setup_done": true}',))
check("update_settings sets setup_done true, exposed in ui.settings",
      one("SELECT setup_done FROM ui.settings") is True)
cur.execute("SET ROLE garage_ui")
check("garage_ui reads setup_done",
      one("SELECT setup_done FROM ui.settings") is True)
cur.execute("RESET ROLE")
# existing-install backfill: flag cleared by hand, re-apply marks done
# again because workshop is named and customers exist
cur.execute("UPDATE app.settings SET setup_done=false WHERE id=1")
cur.execute((ROOT / "db" / "postgres" /
             "021_setup_done.sql").read_text(encoding="utf-8"))
check("021 reapply idempotent, existing install backfilled done",
      one("SELECT setup_done FROM ui.settings") is True)
check("schema_version = 28 after 021",
      one("SELECT schema_version FROM ui.settings") == 28)

# --- X: expense category UUID mix-up repair (022) ---
real_cat = one("SELECT id FROM app.expense_categories WHERE name='كراء'")
bogus_cat = one("INSERT INTO app.expense_categories(name) VALUES (%s) RETURNING id",
                (str(real_cat),))
# simulate dear's rows: expense linked to bogus uuid-named category,
# trigger disabled so the bogus text survives as it did in production
cur.execute("ALTER TABLE app.expenses DISABLE TRIGGER expenses_sync_category")
exp_bogus = one("INSERT INTO app.expenses(category, category_id, amount) "
                "VALUES (%s,%s,9000) RETURNING id", (str(real_cat), bogus_cat))
exp_text = one("INSERT INTO app.expenses(category, category_id, amount) "
               "VALUES (%s,NULL,5000) RETURNING id", (str(real_cat),))
cur.execute("ALTER TABLE app.expenses ENABLE TRIGGER expenses_sync_category")
cur.execute((ROOT / "db" / "postgres" /
             "022_expense_category_uuid_fix.sql").read_text(encoding="utf-8"))
check("022 repairs bogus-linked expense to real category name",
      one("SELECT category FROM ui.expenses WHERE id=%s", (exp_bogus,)) == 'كراء'
      and one("SELECT category_id FROM app.expenses WHERE id=%s",
              (exp_bogus,)) == real_cat)
check("022 repairs uuid-text expense to real category name",
      one("SELECT category FROM ui.expenses WHERE id=%s", (exp_text,)) == 'كراء'
      and one("SELECT category_id FROM app.expenses WHERE id=%s",
              (exp_text,)) == real_cat)
check("022 deletes bogus uuid-named category",
      one("SELECT count(*) FROM app.expense_categories WHERE id=%s",
          (bogus_cat,)) == 0)
exp_guard = one("SELECT api.record_expense(%s::text, 700)", (str(real_cat),))
check("record_expense text with uuid records under real name, no bogus",
      one("SELECT category FROM ui.expenses WHERE id=%s", (exp_guard,)) == 'كراء'
      and one("SELECT count(*) FROM app.expense_categories WHERE name=%s",
              (str(real_cat),)) == 0)
cur.execute((ROOT / "db" / "postgres" /
             "022_expense_category_uuid_fix.sql").read_text(encoding="utf-8"))
check("022 reapply idempotent",
      one("SELECT category FROM ui.expenses WHERE id=%s", (exp_bogus,)) == 'كراء')
check("schema_version = 28 after 022",
      one("SELECT schema_version FROM ui.settings") == 28)


# --- Y: invoice draft refresh + default customer/vehicle (023) ---
# dear's photo: draft created, services added after, approve said EMPTY
wo_y = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',95000)",
           (cust, veh))
inv_y = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (cust, wo_y["id"]))
check("draft on empty repair starts at 0",
      float(one("SELECT total_ttc FROM ui.invoice_balances WHERE id=%s",
                (inv_y,))) == 0)
cur.execute("SELECT api.add_work_order_service(%s,NULL,'repair x',1,1250)",
            (wo_y["id"],))
cur.execute("SELECT api.add_work_order_service(%s,NULL,'let sexy',1,1250)",
            (wo_y["id"],))
approved_y = one("SELECT api.approve_invoice(%s)", (inv_y,))
check("approve refreshes lines added after draft, total 2500",
      float(approved_y["total_ht"]) == 2500
      and float(approved_y["total_ttc"]) == 2500, approved_y)
# stale draft totals refreshed by re-applying 023 (migration repair path)
wo_y2 = one("SELECT api.start_repair(%s,%s,'{}'::uuid[],NULL,'normal',96000)",
            (cust, veh))
inv_y2 = one("SELECT api.create_invoice_draft(%s,%s,NULL,false)", (cust, wo_y2["id"]))
cur.execute("SELECT api.add_work_order_service(%s,NULL,'خدمة لاحقة',2,1000)",
            (wo_y2["id"],))
check("stale draft still shows 0 before refresh",
      float(one("SELECT total_ttc FROM ui.invoice_balances WHERE id=%s",
                (inv_y2,))) == 0)
cur.execute((ROOT / "db" / "postgres" /
             "023_invoice_refresh_defaults.sql").read_text(encoding="utf-8"))
check("023 reapply refreshes stale draft totals to 2000",
      float(one("SELECT total_ht FROM ui.invoice_balances WHERE id=%s",
                (inv_y2,))) == 2000
      and float(one("SELECT total_ttc FROM ui.invoice_balances WHERE id=%s",
                    (inv_y2,))) == 2000)
# sale draft: items wiped by hand (stale), approve re-derives from sale_items
sale_y = one("SELECT api.record_sale(%s,%s::jsonb,true,'2026-12-19')",
             (cust, json.dumps([{"product_id": str(prod), "quantity": 1}])))
inv_y3 = one("SELECT api.create_invoice_draft(%s,NULL,%s,false)", (cust, sale_y["id"]))
cur.execute("DELETE FROM app.invoice_items WHERE invoice_id=%s", (inv_y3,))
approved_y3 = one("SELECT api.approve_invoice(%s)", (inv_y3,))
check("approve refreshes sale draft from sale_items, total 800",
      float(approved_y3["total_ttc"]) == 800, approved_y3)
# defaults: exist once, visible in list views, undeletable/unrenamable
DEF_CUST = "00000000-0000-4000-8000-000000000001"
DEF_VEH = "00000000-0000-4000-8000-000000000002"
check("default customer <زبون> once in customer_balances, is_default",
      one("SELECT count(*) FROM ui.customer_balances WHERE id=%s AND name='<زبون>' "
          "AND is_default", (DEF_CUST,)) == 1)
check("default vehicle <سيارة> once in ui.vehicles under default customer",
      one("SELECT count(*) FROM ui.vehicles WHERE id=%s AND make='<سيارة>' "
          "AND customer_id=%s AND is_default", (DEF_VEH, DEF_CUST)) == 1)
expect_error("default customer delete rejected",
    "DELETE FROM app.customers WHERE id=%s", (DEF_CUST,), "GM_DEFAULT_PROTECTED")
expect_error("default vehicle delete rejected",
    "DELETE FROM app.vehicles WHERE id=%s", (DEF_VEH,), "GM_DEFAULT_PROTECTED")
expect_error("default customer soft-delete rejected",
    "UPDATE app.customers SET deleted_at=now() WHERE id=%s", (DEF_CUST,),
    "GM_DEFAULT_PROTECTED")
expect_error("default vehicle soft-delete rejected",
    "UPDATE app.vehicles SET deleted_at=now() WHERE id=%s", (DEF_VEH,),
    "GM_DEFAULT_PROTECTED")
expect_error("default customer rename via upsert rejected",
    "SELECT api.upsert_customer(%s,'اسم آخر',NULL)", (DEF_CUST,),
    "GM_DEFAULT_PROTECTED")
cur.execute((ROOT / "db" / "postgres" /
             "023_invoice_refresh_defaults.sql").read_text(encoding="utf-8"))
check("023 reapply idempotent, defaults still exactly one each",
      one("SELECT count(*) FROM app.customers WHERE is_default") == 1
      and one("SELECT count(*) FROM app.vehicles WHERE is_default") == 1)
check("schema_version = 28 after 023",
      one("SELECT schema_version FROM ui.settings") == 28)


# ---------- Z: version columns + editable purchase/sale (024) ----------
check("every app table has version column",
      one("""SELECT count(*) FROM pg_tables t WHERE t.schemaname='app'
             AND NOT EXISTS (SELECT 1 FROM information_schema.columns c
              WHERE c.table_schema='app' AND c.table_name=t.tablename
                AND c.column_name='version')""") == 0)
check("existing rows backfilled with epoch-microsecond version",
      one("SELECT min(version) FROM app.customers") > 1700000000000000)
cust_z = one("SELECT api.upsert_customer(NULL,'زبون النسخة','0552222222')")
v1 = one("SELECT version FROM app.customers WHERE id=%s", (cust_z,))
cur.execute("SELECT pg_sleep(0.01)")
cur.execute("UPDATE app.customers SET phone='0553333333' WHERE id=%s", (cust_z,))
v2 = one("SELECT version FROM app.customers WHERE id=%s", (cust_z,))
check("version set on insert, grows on update (microseconds)",
      v1 > 1700000000000000 and v2 > v1, (v1, v2))
cur.execute((ROOT / "db" / "postgres" /
             "024_version_columns.sql").read_text(encoding="utf-8"))
check("024 reapply idempotent, one touch trigger per table",
      one("""SELECT count(*) FROM pg_trigger WHERE tgname='zz_touch_version'
             AND NOT tgisinternal""")
      == one("SELECT count(*) FROM pg_tables WHERE schemaname='app'"))
bal_z0 = float(one("SELECT api.stock_balance(%s)", (prod,)))
pur_z = one("SELECT api.record_purchase(%s,%s::jsonb)",
            (sup, json.dumps([{"product_id": str(prod), "quantity": 10,
                               "unit_cost": 500}])))
check("purchase recorded, stock +10",
      float(one("SELECT api.stock_balance(%s)", (prod,))) == bal_z0 + 10)
upd_z = one("SELECT api.update_purchase(%s,%s,%s::jsonb,'معدلة')",
            (pur_z["id"], sup, json.dumps([{"product_id": str(prod),
                                            "quantity": 4, "unit_cost": 600}])))
check("update_purchase total 2400, stock now +4, notes saved",
      float(upd_z["total"]) == 2400
      and float(one("SELECT api.stock_balance(%s)", (prod,))) == bal_z0 + 4
      and one("SELECT notes FROM app.purchases WHERE id=%s",
              (pur_z["id"],)) == 'معدلة', upd_z)
sale_z = one("SELECT api.record_sale(%s,%s::jsonb,true)",
             (cust, json.dumps([{"product_id": str(prod), "quantity": 2,
                                 "unit_price": 800}])))
bal_z1 = float(one("SELECT api.stock_balance(%s)", (prod,)))
upd_s = one("SELECT api.update_sale(%s,%s,%s::jsonb,'بيع معدل')",
            (sale_z["id"], cust, json.dumps([{"product_id": str(prod),
                                              "quantity": 3,
                                              "unit_price": 900}])))
check("update_sale total 2700, stock -1 more, notes saved",
      float(upd_s["total"]) == 2700
      and float(one("SELECT api.stock_balance(%s)", (prod,))) == bal_z1 - 1
      and one("SELECT notes FROM app.sales WHERE id=%s",
              (sale_z["id"],)) == 'بيع معدل', upd_s)
check("ui.sale_items exposes edited sale lines",
      one("SELECT count(*) FROM ui.sale_items WHERE sale_id=%s AND quantity=3 "
          "AND unit_price=900 AND line_total=2700", (sale_z["id"],)) == 1)
inv_z = one("SELECT api.create_invoice_draft(%s,NULL,%s,false)",
            (cust, sale_z["id"]))
one("SELECT api.approve_invoice(%s)", (inv_z,))
expect_error("update_sale blocked when approved invoice exists",
    "SELECT api.update_sale(%s,%s,%s::jsonb)",
    (sale_z["id"], cust, json.dumps([{"product_id": str(prod),
                                      "quantity": 1, "unit_price": 900}])),
    "GM_SALE_INVOICED")
check("schema_version = 28 after 024",
      one("SELECT schema_version FROM ui.settings") == 28)


# ---- AA: vehicle photos unlimited (025) ----
veh_aa = one("SELECT api.upsert_vehicle(NULL,%s,'Kia','Rio','77777-116-16',2020)", (cust,))
p1 = one("SELECT api.add_vehicle_photo(%s,'photos/a1.jpg','أمام')", (veh_aa,))
p2 = one("SELECT api.add_vehicle_photo(%s,'photos/a2.jpg',NULL)", (veh_aa,))
p3 = one("SELECT api.add_vehicle_photo(%s,'photos/a3.jpg','خلف')", (veh_aa,))
check("3 vehicle photos listed in ui.vehicle_photos",
      one("SELECT count(*) FROM ui.vehicle_photos WHERE vehicle_id=%s",
          (veh_aa,)) == 3)
check("vehicle photo path/caption stored",
      one("SELECT path || '/' || caption FROM ui.vehicle_photos WHERE id=%s",
          (p1,)) == 'photos/a1.jpg/أمام')
one("SELECT api.delete_vehicle_photo(%s)", (p2,))
check("delete one vehicle photo leaves 2",
      one("SELECT count(*) FROM ui.vehicle_photos WHERE vehicle_id=%s",
          (veh_aa,)) == 2)
expect_error("delete missing vehicle photo rejected",
    "SELECT api.delete_vehicle_photo(%s)", (p2,), "GM_NOT_FOUND")
expect_error("photo for unknown vehicle rejected",
    "SELECT api.add_vehicle_photo(%s,'photos/x.jpg',NULL)",
    ("00000000-0000-0000-0000-000000000001",), "GM_NOT_FOUND")
cur.execute("DELETE FROM app.vehicles WHERE id=%s", (veh_aa,))
check("vehicle hard delete cascades photo rows",
      one("SELECT count(*) FROM app.attachments WHERE owner_type='vehicle' "
          "AND owner_id=%s", (veh_aa,)) == 0)
check("schema_version = 28 after 026",
      one("SELECT schema_version FROM ui.settings") == 28)


# ---- AB: 024 backfill on existing install (dear Windows bug) ----
# Simulate pre-024 data: rows exist in append-only tables and an approved
# invoice, version not yet filled. Nulling version needs replica mode
# (guards + touch trigger would block/fill it), exactly the state dear's
# database was in when 024 first ran there.
cur.execute("SET session_replication_role = replica")
for tbl in ("appointment_history", "domain_events", "stock_movements",
            "customer_payments", "invoices", "invoice_items"):
    cur.execute(f"UPDATE app.{tbl} SET version = NULL")
cur.execute("SET session_replication_role = origin")
check("pre-024 state: append-only rows exist with null version",
      one("SELECT count(*) FROM app.appointment_history "
          "WHERE version IS NULL") > 0
      and one("SELECT count(*) FROM app.invoices "
              "WHERE status='approved' AND version IS NULL") > 0)
cur.execute((ROOT / "db" / "postgres" /
             "024_version_columns.sql").read_text(encoding="utf-8"))
check("024 backfill survives append-only + approved invoice guards",
      one("SELECT count(*) FROM app.appointment_history "
          "WHERE version IS NULL") == 0
      and one("SELECT count(*) FROM app.domain_events "
              "WHERE version IS NULL") == 0
      and one("SELECT count(*) FROM app.invoices "
              "WHERE version IS NULL") == 0
      and one("SELECT min(version) FROM app.appointment_history")
          > 1700000000000000)
expect_error("append-only guard still active after 024",
    "UPDATE app.appointment_history SET action = action", None,
    "GM_APPEND_ONLY")


# ---- AC: 027 paging / owner search / reopen day / update_product ----
prod_ac = one("SELECT api.upsert_product(NULL,'قطعة 027','AC-1',100,200,0)")
expect_error("update_product sale <= purchase rejected GM_PRICE_ORDER",
    "SELECT api.update_product(%s,'قطعة 027','AC-1',150,150,0,NULL)",
    (prod_ac,), "GM_PRICE_ORDER")
upd_ac = one("SELECT api.update_product(%s,'قطعة 027 معدلة','AC-2',120,260,5,'جرد أولي')",
             (prod_ac,))
check("update_product returns id + stock 5 after +5 delta",
      str(upd_ac["id"]) == str(prod_ac) and float(upd_ac["stock"]) == 5, upd_ac)
check("update_product fields + adjustment movement recorded",
      one("SELECT name='قطعة 027 معدلة' AND sku='AC-2' AND sale_price=260 "
          "AND default_purchase_price=120 FROM app.products WHERE id=%s",
          (prod_ac,))
      and one("SELECT count(*) FROM app.stock_movements WHERE product_id=%s "
              "AND movement_type='adjustment' AND quantity_delta=5 "
              "AND reason='جرد أولي'", (prod_ac,)) == 1)
upd_ac2 = one("SELECT api.update_product(%s,NULL,NULL,NULL,NULL,-2,'تصحيح جرد')",
              (prod_ac,))
check("update_product -2 delta, balance 3, fields kept on NULL",
      float(upd_ac2["stock"]) == 3
      and one("SELECT name FROM app.products WHERE id=%s", (prod_ac,))
          == 'قطعة 027 معدلة', upd_ac2)

audit1 = one("SELECT api.audit_trail_page(1,5,NULL)")
audit2 = one("SELECT api.audit_trail_page(2,5,NULL)")
check("audit_trail_page total = domain_events, page1 5 newest-first",
      audit1["total"] == one("SELECT count(*) FROM app.domain_events")
      and len(audit1["rows"]) == 5
      and audit1["rows"][0]["seq"] > audit1["rows"][4]["seq"]
      and set(audit1["rows"][0]) == {"seq","event_type","entity_type",
                                     "entity_id","payload","created_at"},
      audit1["rows"][:1])
check("audit_trail_page page2 continues without overlap",
      len(audit2["rows"]) == 5
      and audit2["rows"][0]["seq"] < audit1["rows"][4]["seq"], audit2["rows"][:1])
audit_s = one("SELECT api.audit_trail_page(1,100,'product.updated')")
check("audit_trail_page search matches event type",
      audit_s["total"] >= 2
      and all(r["event_type"] == 'product.updated' for r in audit_s["rows"]),
      audit_s["total"])
check("audit_trail_page page_size clamped to 100",
      len(one("SELECT api.audit_trail_page(1,5000,NULL)")["rows"]) == 100)

import hashlib
for i in range(3):
    one("SELECT api.register_attachment('customer',%s,%s,%s,'application/pdf',"
        "52428800,'027attach ملف')",
        (cust, f"docs/manual-{i}.pdf",
         hashlib.sha256(f"027-{i}".encode()).hexdigest()))
att_p1 = one("SELECT api.attachments_page(1,2,'027attach')")
att_p2 = one("SELECT api.attachments_page(2,2,'027attach')")
check("attachments_page search total 3, pages 2+1, any mime/size accepted",
      att_p1["total"] == 3 and len(att_p1["rows"]) == 2
      and len(att_p2["rows"]) == 1
      and att_p1["rows"][0]["mime_type"] == 'application/pdf'
      and att_p1["rows"][0]["size_bytes"] == 52428800
      and att_p1["rows"][0]["owner_label"] is not None, att_p1)
check("attachments_page newest first, no overlap",
      att_p1["rows"][0]["created_at"] >= att_p1["rows"][1]["created_at"]
      and att_p2["rows"][0]["id"] not in [r["id"] for r in att_p1["rows"]])
owners_ac = one("SELECT api.owner_search('أمين',20)")
check("owner_search finds customer by name with kind/id/label",
      any(o["kind"] == 'customer' and str(o["id"]) == str(cust)
          for o in owners_ac), owners_ac)
check("owner_search kinds valid + limit clamped to 50",
      len(one("SELECT api.owner_search(NULL,999)") or []) <= 50
      and all(o["kind"] in ('customer','vehicle','job')
              for o in one("SELECT api.owner_search(NULL,50)")))

work_ac = one("SELECT api.upsert_worker(NULL,'عامل إعادة فتح')")
cur.execute("SELECT api.set_worker_pay_rate(%s,'2026-07-01','monthly',27000,500)",
            (work_ac,))
cur.execute("SELECT api.set_attendance(%s,'2026-07-15','present',"
            "'2026-07-15 08:00+01','2026-07-15 16:00+01')", (work_ac,))
one("SELECT api.close_day_workers('2026-07-15',%s::uuid[])", ([str(work_ac)],))
check("day closed: snapshot exists",
      one("SELECT count(*) FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-07-15'", (work_ac,)) == 1)
expect_error("set_attendance on closed day raises GM_DAY_CLOSED",
    "SELECT api.set_attendance(%s,'2026-07-15','absent')", (work_ac,),
    "GM_DAY_CLOSED")
expect_error("reopen_day wrong admin password raises GM_ADMIN_PASSWORD",
    "SELECT api.reopen_day('2026-07-15','wrong-pass')", (), "GM_ADMIN_PASSWORD")
expect_error("reopen_day not-closed day raises GM_DAY_NOT_CLOSED",
    "SELECT api.reopen_day('2026-07-16','newpass456')", (), "GM_DAY_NOT_CLOSED")
reopened = one("SELECT api.reopen_day('2026-07-15','newpass456')")
check("reopen_day correct password reopens, snapshot deleted, event logged",
      reopened["workers"] >= 1 and reopened["date"] == '2026-07-15'
      and one("SELECT count(*) FROM app.worker_day_wages "
              "WHERE worker_id=%s AND work_date='2026-07-15'", (work_ac,)) == 0
      and one("SELECT count(*) FROM app.domain_events "
              "WHERE event_type='day.reopened'") >= 1, reopened)
cur.execute("SELECT api.set_attendance(%s,'2026-07-15','absent')", (work_ac,))
check("attendance editable again after reopen",
      one("SELECT status FROM app.worker_attendance "
          "WHERE worker_id=%s AND work_date='2026-07-15'", (work_ac,)) == 'absent')
one("SELECT api.close_day_workers('2026-07-15',%s::uuid[])", ([str(work_ac)],))
check("re-close after reopen works",
      one("SELECT status FROM app.worker_day_wages "
          "WHERE worker_id=%s AND work_date='2026-07-15'", (work_ac,)) == 'absent')
cur.execute("SET ROLE garage_ui")
check("garage_ui can execute 027 paging functions",
      one("SELECT (api.audit_trail_page(1,1,NULL)->>'total')::int") > 0
      and one("SELECT (api.attachments_page(1,1,NULL)->>'total')::int") >= 3)
cur.execute("RESET ROLE")
cur.execute((ROOT / "db" / "postgres" /
             "027_nextbuild.sql").read_text(encoding="utf-8"))
check("027 reapply idempotent, schema_version = 28",
      one("SELECT schema_version FROM ui.settings") == 28)
cur.execute((ROOT / "db" / "postgres" /
             "028_dashboard_alerts.sql").read_text(encoding="utf-8"))
check("028 reapply idempotent, schema_version = 28",
      one("SELECT schema_version FROM ui.settings") == 28)

# ---- AD: 027 big seed dataset + wipe (small scale) ----
import time as _time
cust_real = one("SELECT api.upsert_customer(NULL,'زبون حقيقي قبل البذرة','0559999999')")
cust_before = one("SELECT count(*) FROM app.customers")
expect_error("seed without confirm raises GM_SEED_CONFIRM",
    "SELECT api.seed_big_dataset(0.02,false)", (), "GM_SEED_CONFIRM")
expect_error("wipe without confirm raises GM_SEED_CONFIRM",
    "SELECT api.wipe_seed_data(false)", (), "GM_SEED_CONFIRM")
_t0 = _time.time()
seeded = one("SELECT api.seed_big_dataset(0.02,true)")
_seed_secs = _time.time() - _t0
print(f"seed scale 0.02 in {_seed_secs:.2f}s: {seeded}")
check("seed 0.02 counts: 40 customers, 24 products, 16 purchases/sales, 30 repairs",
      seeded["customers"] == 40 and seeded["products"] == 24
      and seeded["purchases"] == 16 and seeded["sales"] == 16
      and seeded["repairs"] == 30 and seeded["workers"] == 1, seeded)
check("seed vehicles/invoices/payments/attendance/appointments > 0",
      seeded["vehicles"] >= 40 and seeded["invoices"] > 0
      and seeded["payments"] > 0 and seeded["attendance"] > 0
      and seeded["appointments"] > 0 and seeded["jobs"] > 0, seeded)
check("seeded products vente > achat always",
      one("SELECT count(*) FROM app.products p JOIN app.seed_rows sr "
          "ON sr.entity='products' AND sr.entity_id=p.id "
          "WHERE p.sale_price <= p.default_purchase_price") == 0)
check("seed.created audit event logged",
      one("SELECT count(*) FROM app.domain_events "
          "WHERE event_type='seed.created'") >= 1)
_t0 = _time.time()
wiped = one("SELECT api.wipe_seed_data(true)")
print(f"wipe in {_time.time()-_t0:.2f}s: {wiped}")
check("wipe deletes seeded counts",
      wiped["customers"] == 40 and wiped["products"] == 24
      and wiped["repairs"] == 30 and wiped["purchases"] == 16
      and wiped["sales"] == 16, wiped)
check("wipe leaves real rows intact, seed markers empty",
      one("SELECT count(*) FROM app.customers WHERE id=%s", (cust_real,)) == 1
      and one("SELECT count(*) FROM app.customers") == cust_before
      and one("SELECT count(*) FROM app.products WHERE id=%s", (prod_ac,)) == 1
      and one("SELECT count(*) FROM app.seed_rows") == 0)
check("seed.wiped audit event logged, second wipe deletes 0",
      one("SELECT count(*) FROM app.domain_events "
          "WHERE event_type='seed.wiped'") >= 1
      and one("SELECT api.wipe_seed_data(true)")["customers"] == 0)
check("verify_all clean after seed+wipe",
      one("SELECT count(*) FROM api.verify_all()") == 0)


events = one("SELECT count(*) FROM app.domain_events")

print(f"\n{passed} passed, {failed} failed, {events} events")
sys.exit(1 if failed else 0)
