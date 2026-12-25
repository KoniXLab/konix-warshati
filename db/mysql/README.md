# Garage Manager — MySQL 8 port

Port of `db/postgres/` (001–006, same filenames) to MySQL 8. Same business
rules, same 32 tables, same procedure/view names, same `GM_*` error codes.
**Executed and scenario-tested on MySQL 8.0.46** (2026-12-15, see
"Validation" below): 001–006 apply cleanly in order and the ported
PostgreSQL scenario suite passes 30/30.

## Apply order

Run as the owner/admin account (routines and views execute with their
creator's rights — SQL SECURITY DEFINER is the MySQL default — so the
creator must own `garage_app`):

```sh
for f in 001_schema.sql 002_core.sql 003_operations.sql \
         004_workers_money.sql 005_views_verify.sql \
         006_reports_search_attachments.sql; do
  mysql -u root -p < "$f"
done
```

Requires MySQL **8.0.16+** (enforced CHECK constraints), 8.0.21+
recommended (JSON_VALUE). Then change the UI user's password, created in
005 with the placeholder `CHANGE_ME_garage_ui_password`:

```sql
ALTER USER 'garage_ui'@'localhost' IDENTIFIED BY '<real password>';
```

Set the server/session time zone to `Africa/Algiers`: MySQL `DATETIME`
stores no time zone, unlike PostgreSQL `timestamptz`.

## Design mapping

| PostgreSQL | MySQL 8 |
| --- | --- |
| schemas `app` / `api` / `ui` | databases `garage_app` / `garage_api` / `garage_ui` (no schemas separate from databases; cross-database InnoDB FKs are fine) |
| `uuid` + `gen_random_uuid()` | `CHAR(36) DEFAULT (UUID())` |
| `timestamptz` | `DATETIME(6) DEFAULT CURRENT_TIMESTAMP(6)` (no stored zone) |
| `jsonb` / `text[]` | `JSON` / JSON array (`payment_methods`) |
| `boolean` / `numeric` | `BOOLEAN` / `DECIMAL` (same precision) |
| identity | `BIGINT AUTO_INCREMENT` (`domain_events.seq`) |
| partial unique indexes (plate, SKU, invoice number) | generated column, `NULL` when excluded, + `UNIQUE` (`plate_active`, `sku_active`, `number_key`) |
| partial/plain indexes | plain indexes; `_ci` collation covers `lower(name)`/`upper(plate)` |
| PL/pgSQL functions returning values | procedures with `OUT` params (`p_result` JSON / `p_result_id` / `p_balance`); read-only helpers views need (`stock_balance`, `product_cost`, `attendance_overtime`, `search`) stay stored functions, `READS SQL DATA` |
| `RAISE EXCEPTION 'GM_*'` | `SIGNAL SQLSTATE '45000'` with the same `GM_*` code prefix (message capped at 128 chars by MySQL) |
| exception rolls back the transaction | top-level procedures `START TRANSACTION` + `EXIT HANDLER … ROLLBACK; RESIGNAL`; internal helpers (`log_event`, `next_number`, `stock_out`, `reprice_provisional`) never commit |
| `pg_advisory_xact_lock` for the event chain | `SELECT … FOR UPDATE` on the settings row, held to the caller's COMMIT; prev-hash read is also a locking read |
| `sha256()` / `encode(...,'hex')` | `SHA2(..., 256)` |
| `ON CONFLICT DO UPDATE` | `ON DUPLICATE KEY UPDATE` (+ `LAST_INSERT_ID(expr)` idiom for numbering) |
| `jsonb_array_elements` loops | cursors over `JSON_TABLE(... '$[*]')` |
| `uuid[]` worker lists | JSON array of uuid strings, `INSERT … SELECT FROM JSON_TABLE` |
| `FILTER (WHERE …)` aggregates | `SUM(CASE WHEN … THEN … ELSE 0 END)` |
| `string_agg` | `GROUP_CONCAT(... ORDER BY ... SEPARATOR ', ')` |
| `ILIKE` | `LIKE` under `utf8mb4_unicode_ci` |
| guard trigger per table (UPDATE OR DELETE) | two triggers per table (MySQL: one event per trigger) — 18 triggers where PostgreSQL had 9 |
| `verify_all()` returning a table | procedure returning one result set via a temporary table |
| role `garage_ui`, EXECUTE + SELECT grants | user `'garage_ui'@'localhost'`, `GRANT EXECUTE ON garage_api.*`, `GRANT SELECT ON garage_ui.*`, nothing on `garage_app` |

Calling convention differs from PostgreSQL: `SELECT api.create_appointment(...)`
becomes `CALL garage_api.create_appointment(..., @result); SELECT @result;`
Optional parameters have no defaults in MySQL procedures — pass `NULL`
explicitly. Call **one top-level procedure per operation**, not inside your
own transaction: its `START TRANSACTION` would implicitly commit earlier work.

## Parity notes

- Hash-chained `domain_events` with the same formula shape
  (`prev|type|entity|id|payload`). JSON text rendering differs between the
  engines (key order/spacing), so hashes are internally consistent per
  engine but **not portable** between PostgreSQL and MySQL; `verify_all`
  recomputes with the MySQL rendering.
- Negative-stock warning (`GM_STOCK_NEGATIVE` unless confirmed),
  provisional-cost repricing oldest-first with weighted-average partial
  coverage, appointment overlap (`GM_APPOINTMENT_OVERLAP`, only when a
  duration is given), worker month close (absence = wage/26, half-day and
  unpaid leave pro-rata, overtime auto/manual, bonus as earning deducted
  when paid, missing check-out blocks closing), TVA per invoice default
  off with separate service/goods rates snapshotted on approval, prices
  HT — all preserved.
- One deliberate improvement: PostgreSQL's `reprice_provisional` ordered
  work-order lines last (NULL `created_at` in its UNION); MySQL uses the
  real `created_at` for both sources — true oldest-first.
- One deliberate tightening: PostgreSQL silently cancelled invoice
  DELETEs; MySQL signals `GM_INVOICE_LOCKED` instead. Same protection,
  clearer error.

## Known limitations / no MySQL equivalent

- **`pg_notify`**: no equivalent. The UI must poll
  `SELECT MAX(seq) FROM garage_ui.audit_trail` (or the trail itself)
  instead of LISTEN/NOTIFY.
- **Time zones**: `DATETIME` has no zone; all timestamps are server-local.
  Keep the server on `Africa/Algiers`.
- **View ORDER BY** (`scheduled_repairs`, `audit_trail`, history views):
  kept for parity, but MySQL may ignore it without `LIMIT` — repeat the
  ordering in the caller's SELECT where order matters (queue, audit).
- **`JSON_ARRAYAGG` has no ORDER BY**: `invoice_print.items` and
  `search()` element order is unspecified (PostgreSQL ordered items by
  kind/description). Sort client-side if needed.
- **`verify_all`** uses a temporary table, which implicitly commits in
  MySQL: call it outside any transaction. It is otherwise read-only.
- **No default parameter values** in MySQL procedures: pass `NULL` for
  optionals (the procedures `COALESCE` them to the PostgreSQL defaults).
- **Event-chain lock granularity**: appends serialize on the settings row
  until commit; a procedure that also updates settings in the same
  transaction is fine, but long transactions will block other writers'
  event appends. Acceptable for a single-workshop app; noted for honesty.
- Extra helper view `garage_ui.report_months` exists because MySQL views
  cannot contain a subquery/CTE in FROM; `report_monthly` reads it.
- Generated columns `plate_active`, `sku_active`, `number_key` are extra
  physical columns the UI views do not expose.

## Validation

Executed 2026-12-15 on a real **MySQL 8.0.46-0ubuntu0.24.04.6**
(Ubuntu 24.04 packages, scratch datadir/socket, server time zone
`Africa/Algiers`), after an initial port that had only been syntax-reviewed
and sqlglot-parsed. Applying 001–006 in order as root produced three bugs,
all fixed in the MySQL files only (PostgreSQL untouched):

1. `003_operations.sql` — `reprice_provisional`'s cursor used `lines` as a
   derived-table alias; `LINES` is reserved in MySQL 8 (ERROR 1064).
   Renamed to `prov_lines`.
2. `004_workers_money.sql` — `attendance_overtime` built its JSON path with
   `CONCAT(...)` inside `JSON_VALUE`, which only accepts a literal path
   (ERROR 1064). Switched to `JSON_EXTRACT`, which takes an expression.
3. `005_views_verify.sql` — the `alerts` view's `UNION ALL` branches mixed
   the tables' `utf8mb4_unicode_ci` with the connection collation from
   literals/`CAST(... AS CHAR)` (ERROR 1271, illegal mix of collations).
   Every branch expression is now pinned with `COLLATE utf8mb4_unicode_ci`.

After the fixes, a clean-slate apply of 001–006 exits 0 for every file
(only `DROP ... IF EXISTS` notes; 32 tables, 40 routines, 20 views,
18 triggers). The PostgreSQL scenario suite (`tests/run_tests.py`) was
ported to MySQL procedure calls and passes **30/30**, including:
negative-stock `GM_STOCK_NEGATIVE` + confirmed provisional qty 3 +
repricing to 530; appointment `GM_APPOINTMENT_OVERLAP` + postpone history;
TVA invoice HT 11,600 → TTC 12,804 at 9%/19% and remaining 6,804 after a
6,000 payment; worker month close (salary 60,000, 2 absent → deduction
4,615.38, overtime 2h → 1,000, bonus 5,000, advance 20,000 → remaining
**41,384.62**); `GM_MISSING_CHECKOUT` block; `GM_APPEND_ONLY` on
stock-movement delete; `GM_INVOICE_LOCKED` on approved-invoice update;
`verify_all` empty (hash chain intact, 31 events); search by plate/phone/
SKU and empty query; monthly report (invoiced 11,600, cash in 6,000);
attachment owner label; settings view hiding the password hash; and the
`garage_ui` user denied SELECT/INSERT on `garage_app` while able to read
views, call `search`, and execute procedures. Extra probes beyond the
suite also passed: stock adjust/return, work-order status + worker
assignment, credit note (−12,804.00, original marked `credited`),
duplicate-key upserts, expense and supplier payment.

One observed behaviour is PostgreSQL parity, not a port bug: after a credit
note, `verify_all` reports `allocation_exceeds_invoice` for the credit note
itself (paid 0 > TTC −12,804) — the identical check exists in
`db/postgres/005_views_verify.sql`. Fix it in both engines together if it
is ever addressed.

Still unverified: concurrency (parallel writers on the event-chain lock),
large data volumes, MySQL 8.4/9.x (e.g. deprecated `VALUES()` in
`ON DUPLICATE KEY UPDATE`), and any app-side MySQL client integration —
the app still targets PostgreSQL calling conventions.
