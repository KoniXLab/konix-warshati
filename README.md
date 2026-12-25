# KoniX Warshati — Database (PostgreSQL)

The database owns verification, events, calculations and procedures.
The UI only calls `api.*` procedures and reads `ui.*` views; the `garage_ui`
role has no direct access to `app` tables and cannot execute internal
helper functions (event log, numbering, stock internals).

## Migrations (apply in order)
- `db/postgres/001_schema.sql` — 32 tables, constraints, indexes
- `db/postgres/002_core.sql` — hash-chained events, numbering, guard triggers, master-data procedures
- `db/postgres/003_operations.sql` — appointments, work orders, purchases, sales, stock
  (negative-stock confirmation + provisional-cost repricing)
- `db/postgres/004_workers_money.sql` — attendance, overtime, monthly statement,
  payments with allocation, invoices (HT prices, TVA per invoice, default without)
- `db/postgres/005_views_verify.sql` — UI views, `api.verify_all()`, permissions
- `db/postgres/006_reports_search_attachments.sql` — monthly reports, `api.search`
  (plate/phone/name), attachments/settings/supplier/purchase/sale views
- `db/postgres/007_customers_jobs.sql` — customer types, job cards (بطاقة المهمة),
  part install states, repair-tab views
- `db/postgres/008_free_lines_edit.sql` — free-name service/part lines, line editing
- `db/postgres/009_fixes.sql` — repair migration for existing databases:
  view columns the UI reads, expense date default, clearable settings,
  credit-note debt, duplicate-draft and payment-allocation validation,
  helper-function revokes, exact multi-step stock repricing, closed-month
  guards. Idempotent; also folded into the original files for fresh installs.
- `db/postgres/010_admin_worker_stats.sql` — admin password (salted hash)
  and `worker_month_stats` for the worker statement popup.
- `db/postgres/011_reopen_worker_edit.sql` — resume a ready/delivered job
  (`reopen_work_order`); worker phone/overtime in the monthly stats.
- `db/postgres/012_salary_day_close.sql` — salary settings (days/week,
  work start/end, late/overtime coefficients, ±15min tolerance),
  daily wage snapshots at day close, late/early/overtime formula.
- `db/postgres/013_day_overlap_fix.sql` — worked-interval overlap model: no
  minute is both late-deducted and overtime.
- `db/postgres/014_accrual_salary.sql` — accrual model: absence day earns and
  deducts 0; earned base = paid days × daily rate (D = n×4+3).
- `db/postgres/015_day_close_confirm.sql` — manual day close only:
  `preview_day_close` + `close_day_workers` behind a confirmation window
  (with date picker for forgotten days); no silent auto-close.
- `db/postgres/016_delivery_services.sql` — delivery blocked until the invoice
  is approved (debt allowed after approval); services always registered in
  the catalog with editable price, no duplicates.
- `db/postgres/017_invoice_reopen.sql` — job_id backfill + trigger so the
  job-card button never disappears; `reopen_invoice` (approved → draft when
  no payments were taken).
- `db/postgres/018_logo.sql` — workshop logo (PNG/JPG/SVG data URL) in
  settings, shown in the sidebar and invoice/job-card headers.
- `db/postgres/019_expense_categories.sql` — predefined expense categories
  table with add/edit/delete-unused; old expenses linked automatically.
- `db/postgres/020_purchase_items_view.sql` — `ui.purchase_items` so the
  purchase invoice popup shows item detail on the real database.

Each migration bumps `app.settings.schema_version` itself, so an interrupted
first run resumes instead of bricking the database.

> `db/mysql/` is an older MySQL 8 port (through 008) and does **not** include
> the 009–020 fixes. The app itself runs on PostgreSQL only.

## Tests
`tests/run_tests.py` applies the migrations to an embedded PostgreSQL
(`pip install pgserver psycopg2-binary`) and runs **265 scenario checks**
(all passing): stock and exact repricing across partial coverages,
appointment overlap/postponement/conversion guards, invoice HT/TVA/TTC,
locking, duplicate-draft rejection, credit-note debt, payment allocation
validation, worker month (accrual salary D=n×4+3, late/overtime, service
earnings, closed-month guards, manual day-close preview/confirm), delivery
guard, invoice reopen, logo validation, expense categories, purchase items,
append-only guards, hash-chain verification, UI-role permission
denial (tables and helpers), quick search, monthly reports, attachments,
job cards, free-name lines, and the 009 view/settings fixes.

## التطبيق (app/)
- `app/src/components/` مكتبة المكونات (انظر app/COMPONENTS.md)
- `app/src/screens/` كل الواجهات مركبة من المكونات: لوحة، مواعيد، إصلاحات
  (بطاقة المهمة نافذة منبثقة واسعة فقط، بلا قائمة/صفحة خاصة)، زبائن وسيارات،
  مخزون، مشتريات ومبيعات (فاتورة الشراء نافذة منبثقة بشكل facture A4)،
  عمال (كشف شهري، إضافة/حضور/مكافآت/سلف/إغلاق يوم يدوي مؤكد/إغلاق شهر،
  تعديلات حساسة بكلمة سر المدير)، مدفوعات وديون (قبض وتخصيص)، فواتير
  (إنشاء من بطاقة المهمة، اعتماد وإعادة فتح، طباعة A4 احترافية)، مصاريف
  بفئات معرفة مسبقاً قابلة للإدارة، مرفقات وصور محفوظة فعليًا على القرص
  (بصمة SHA-256)، تقارير شهرية، نظام (نسخ/إعدادات وشعار الورشة/تدقيق)،
  ومعرض مكونات.
- `app/src/data/client.ts` الواجهة تقرأ ui.* views وتنادي api.* procedures فقط؛
  في المتصفح يعمل عميل تجريبي ببيانات عينة للمعاينة (لا يُحفظ شيء).
- `app/electron/` Electron: يشغل PostgreSQL مدمجة على منفذ محلي خاص، يطبق
  ترحيلات db/postgres/ بالترتيب (وينشئ القاعدة إن غابت)، يتصل كمستخدم
  garage_ui محدود الصلاحيات بتوقيت Africa/Algiers، فحص verify_all عند البدء،
  نسخ احتياطي SQL لبيانات app.* مع تدوير حسب الإعدادات، حفظ الصور في
  userData/photos، طباعة PDF. إن فشلت القاعدة تفتح الواجهة بوضع تجريبي
  مع شريط تنبيه بدل أن يموت التطبيق.

## التشغيل
```sh
cd app && npm install
npm run dev            # معاينة متصفح ببيانات تجريبية — هي مرجع شكل الواجهة
npm run electron:dev   # أمر واحد: Vite + Electron + قاعدة حقيقية،
                       # تُزرع بيانات العرض نفسها إن كانت القاعدة فارغة
GM_SEED_DEMO=0 npm run electron:dev   # Electron بقاعدة حقيقية فارغة
npm run build          # tsc + vite build
npm run dist:win       # مثبّت Windows NSIS — يُبنى على Windows x64
                       # (ثنائيات PostgreSQL المدمجة خاصة بالمنصة)
```
واجهة `electron:dev` مطابقة لواجهة `dev`: نفس Vite، ثيم فاتح واحد، خط
IBM Plex Sans Arabic مضمّن محليًا (يعمل دون إنترنت)، نافذة مكبّرة.
الفرق الوحيد: Electron يحفظ في PostgreSQL حقيقية، والمتصفح معاينة فقط.

## بيانات تجريبية كبيرة (أداة تطوير فقط)

`scripts/seed_big_dataset.py` يولّد بيانات واقعية كبيرة لاختبار الأداء
والترقيم والبحث: آلاف الزبائن والسيارات والقطع والإصلاحات وفواتير
الشراء والبيع والدفعات والعمال والحضور، بأسماء ولوحات جزائرية وأسعار
بيع أكبر من الشراء وتواريخ على مدى سنتين. لا يعمل تلقائياً أبداً ولا
يلمس أي قاعدة دون `--confirm-test-db` صراحة، ولا توجّهه أبداً لقاعدة
الورشة الحقيقية:

```sh
python3 scripts/seed_big_dataset.py --confirm-test-db --out /tmp/seed.sql
python3 scripts/seed_big_dataset.py --confirm-test-db --scale 0.1 --out /tmp/seed.sql
python3 scripts/seed_big_dataset.py --confirm-test-db --dsn "postgresql://.../warshati_test"
```

للمسح وإعادة الزرع: أوقف التطبيق، احذف مجلد بيانات **الاختبار** فقط
(أو DROP DATABASE لقاعدة الاختبار)، ابدأ من جديد وازرع ثانية. لا تحذف
مجلد `%APPDATA%\com.konix.warshati` الحقيقي لهذا الغرض.
