// Garage Manager — Tauri v2 shell (trial replacement for Electron).
// Same contract as app/electron/main.cjs: spawn embedded PostgreSQL on a
// private localhost port, apply migrations 001-027 tracked by
// app.settings.schema_version, renderer talks as garage_ui only through
// the bridge methods (window.garage injected below).
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use base64::{engine::general_purpose::STANDARD, Engine};
use postgres::{Client, NoTls};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read as IoRead, Write as IoWrite};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{Manager, State, WebviewUrl, WebviewWindowBuilder, WindowEvent};

const PORT: u16 = 55432;
// Actual port chosen at startup: a leftover PostgreSQL (Electron or a
// previous Tauri run) may already hold PORT with a different password,
// which surfaced as 28P01. Pick a free port instead of colliding.
static ACTIVE_PORT: std::sync::atomic::AtomicU16 = std::sync::atomic::AtomicU16::new(PORT);
fn active_port() -> u16 {
    ACTIVE_PORT.load(std::sync::atomic::Ordering::SeqCst)
}
fn pick_free_port() -> u16 {
    if std::net::TcpListener::bind(("127.0.0.1", PORT)).is_ok() {
        return PORT;
    }
    std::net::TcpListener::bind(("127.0.0.1", 0))
        .and_then(|l| l.local_addr())
        .map(|a| a.port())
        .unwrap_or(PORT)
}

// Hide console windows for spawned PostgreSQL binaries on Windows
// (otherwise a black CMD-like window opens beside the app).
fn no_window(cmd: &mut Command) -> &mut Command {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd
}

const DB_NAME: &str = "garage_manager";
const APP_VERSION: &str = env!("CARGO_PKG_VERSION");
// Fixed in-app password for AES-256 backup zip encryption, as requested.
// Honest limits: this is obfuscation, not real secrecy — anyone with the
// app binary can extract it, and backups cannot be opened manually
// outside the app. Its value is that auto-backup on close needs no
// password prompt and the file does not open by accident.
const BACKUP_ZIP_PASSWORD: &str = "konix-garage-manager-backup-v1";
const PHOTO_MAX_BYTES: usize = 25 * 1024 * 1024;

// Migrations embedded at compile time from the shared db/ folder, applied
// in filename order exactly like main.cjs reads the directory.
const MIGRATIONS: &[&str] = &[
    include_str!("../../db/postgres/001_schema.sql"),
    include_str!("../../db/postgres/002_core.sql"),
    include_str!("../../db/postgres/003_operations.sql"),
    include_str!("../../db/postgres/004_workers_money.sql"),
    include_str!("../../db/postgres/005_views_verify.sql"),
    include_str!("../../db/postgres/006_reports_search_attachments.sql"),
    include_str!("../../db/postgres/007_customers_jobs.sql"),
    include_str!("../../db/postgres/008_free_lines_edit.sql"),
    include_str!("../../db/postgres/009_fixes.sql"),
    include_str!("../../db/postgres/010_admin_worker_stats.sql"),
    include_str!("../../db/postgres/011_reopen_worker_edit.sql"),
    include_str!("../../db/postgres/012_salary_day_close.sql"),
    include_str!("../../db/postgres/013_day_overlap_fix.sql"),
    include_str!("../../db/postgres/014_accrual_salary.sql"),
    include_str!("../../db/postgres/015_day_close_confirm.sql"),
    include_str!("../../db/postgres/016_delivery_services.sql"),
    include_str!("../../db/postgres/017_invoice_reopen.sql"),
    include_str!("../../db/postgres/018_logo.sql"),
    include_str!("../../db/postgres/019_expense_categories.sql"),
    include_str!("../../db/postgres/020_purchase_items_view.sql"),
    include_str!("../../db/postgres/021_setup_done.sql"),
    include_str!("../../db/postgres/022_expense_category_uuid_fix.sql"),
    include_str!("../../db/postgres/023_invoice_refresh_defaults.sql"),
    include_str!("../../db/postgres/024_version_columns.sql"),
    include_str!("../../db/postgres/025_vehicle_photos.sql"),
    include_str!("../../db/postgres/026_stock_order.sql"),
    include_str!("../../db/postgres/027_nextbuild.sql"),
    include_str!("../../db/postgres/028_dashboard_alerts.sql"),
];

// Allowlists derived from app/src call/view usage (main.cjs only regex-
// checked ^[a-z_]+$; Tauri shell is stricter).
const VIEWS: &[&str] = &[
    "alerts",
    "appointments_all",
    "attachments",
    "audit_trail",
    "current_repairs",
    "customer_balances",
    "customers",
    "dashboard_today",
    "expense_categories",
    "expenses",
    "invoice_balances",
    "jobs",
    "products",
    "purchase_items",
    "purchases",
    "repairs_delivered_today",
    "repairs_done",
    "repairs_ongoing",
    "repairs_scheduled_today",
    "report_monthly",
    "sale_items",
    "sales",
    "scheduled_repairs",
    "services",
    "settings",
    "stock",
    "suppliers",
    "vehicle_photos",
    "vehicles",
    "worker_statements",
    "worker_today",
    "workers",
];
const FUNCTIONS: &[&str] = &[
    "add_vehicle_photo",
    "add_work_order_product",
    "add_work_order_service",
    "admin_password_set",
    "approve_invoice",
    "attachments_page",
    "audit_trail_page",
    "close_day",
    "close_day_workers",
    "close_worker_month",
    "create_appointment",
    "dashboard_alerts",
    "create_invoice_draft",
    "delete_expense_category",
    "delete_vehicle_photo",
    "delete_work_order_line",
    "job_card",
    "owner_search",
    "postpone_appointment",
    "preview_day_close",
    "record_customer_payment",
    "record_expense",
    "record_purchase",
    "record_sale",
    "record_worker_bonus",
    "record_worker_payment",
    "register_attachment",
    "reopen_day",
    "reopen_invoice",
    "reopen_work_order",
    "search",
    "seed_big_dataset",
    "set_admin_password",
    "set_attendance",
    "set_part_install_status",
    "set_work_order_status",
    "set_worker_pay_rate",
    "start_repair",
    "update_product",
    "update_purchase",
    "update_sale",
    "update_settings",
    "update_work_order_product",
    "update_work_order_service",
    "upsert_customer",
    "upsert_expense_category",
    "upsert_product",
    "upsert_service",
    "upsert_supplier",
    "upsert_vehicle",
    "upsert_worker",
    "verify_admin_password",
    "verify_all",
    "wipe_seed_data",
    "worker_month_stats",
];

struct AppState {
    ui: Mutex<Option<Client>>,
    owner_password: Mutex<String>,
    ui_password: Mutex<String>,
    db_error: Mutex<Option<String>>,
    data_root: PathBuf, // app data dir (userData equivalent)
    documents: PathBuf,
    pg_child: Mutex<Option<Child>>,
    closing: Mutex<bool>,
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn random_hex() -> String {
    // 24 random bytes like main.cjs crypto.randomBytes(24).toString('hex').
    let mut buf = [0u8; 24];
    #[cfg(unix)]
    {
        use std::io::Read;
        if let Ok(mut f) = fs::File::open("/dev/urandom") {
            let _ = f.read_exact(&mut buf);
            return hex(&buf);
        }
    }
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let mut h = Sha256::new();
    h.update(seed.to_le_bytes());
    h.update(std::process::id().to_le_bytes());
    hex(&h.finalize()[..24])
}

fn load_secrets(root: &Path) -> Result<(String, String), String> {
    let file = root.join("db-secret.json");
    if file.exists() {
        let v: Value = serde_json::from_str(&fs::read_to_string(&file).map_err(|e| e.to_string())?)
            .map_err(|_| {
                "db-secret.json is malformed (expected {owner, ui} strings)".to_string()
            })?;
        let owner = v["owner"].as_str().filter(|s| !s.is_empty());
        let ui = v["ui"].as_str().filter(|s| !s.is_empty());
        match (owner, ui) {
            (Some(o), Some(u)) => return Ok((o.to_string(), u.to_string())),
            _ => return Err("db-secret.json is malformed (expected {owner, ui} strings)".into()),
        }
    }
    let (owner, ui) = (random_hex(), random_hex());
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    let tmp = root.join(format!("db-secret.json.tmp-{}", std::process::id()));
    fs::write(&tmp, json!({"owner": owner, "ui": ui}).to_string()).map_err(|e| e.to_string())?;
    fs::rename(&tmp, &file).map_err(|e| e.to_string())?;
    Ok((owner, ui))
}

fn de_verbatim(p: PathBuf) -> PathBuf {
    // Tauri resource/data dirs on Windows can carry the \\?\ verbatim
    // prefix; PostgreSQL's initdb then cannot locate postgres.exe beside
    // itself. Strip the prefix for paths handed to PG binaries.
    let s = p.to_string_lossy().to_string();
    if let Some(rest) = s.strip_prefix(r"\\?\UNC\") {
        PathBuf::from(format!(r"\\{rest}"))
    } else if let Some(rest) = s.strip_prefix(r"\\?\") {
        PathBuf::from(rest)
    } else {
        p
    }
}

fn pg_bin_dir(app: &tauri::AppHandle) -> PathBuf {
    // Packaged: bundle resources pg/bin (from
    // app/node_modules/@embedded-postgres/<platform>/native, see README).
    if let Ok(res) = app.path().resource_dir() {
        let p = res.join("pg").join("bin");
        if p.join(exe("postgres")).exists() {
            return de_verbatim(p);
        }
    }
    // Dev fallback: the embedded-postgres package already in app/.
    let platform = if cfg!(windows) {
        "windows-x64"
    } else {
        "linux-x64"
    };
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../app/node_modules/@embedded-postgres")
        .join(platform)
        .join("native/bin")
}

fn exe(name: &str) -> String {
    if cfg!(windows) {
        format!("{name}.exe")
    } else {
        name.to_string()
    }
}

fn db_err(e: postgres::Error) -> String {
    // postgres::Error Display is just "db error"; surface the server message.
    match e.as_db_error() {
        Some(d) => format!("{}: {}", d.code().code(), d.message()),
        None => e.to_string(),
    }
}

fn connect(user: &str, password: &str, database: &str) -> Result<Client, String> {
    let conn = format!(
        "host=127.0.0.1 port={} user={user} password={password} dbname={database} \
         options='-c timezone=Africa/Algiers'",
        active_port()
    );
    Client::connect(&conn, NoTls).map_err(db_err)
}

fn start_database(app: &tauri::AppHandle, state: &AppState) -> Result<(), String> {
    let root = &state.data_root;
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    let (owner_pw, ui_pw) = load_secrets(root)?;
    *state.owner_password.lock().unwrap() = owner_pw.clone();
    *state.ui_password.lock().unwrap() = ui_pw.clone();
    let bin = pg_bin_dir(app);
    let data_dir = de_verbatim(root.join("postgres-data"));

    if !data_dir.join("PG_VERSION").exists() {
        // initdb with owner password via pwfile, UTF8 forced (Arabic).
        let pwfile = root.join(".pg-pwfile");
        fs::write(&pwfile, &owner_pw).map_err(|e| e.to_string())?;
        let out = no_window(&mut Command::new(bin.join(exe("initdb"))))
            .args([
                "-D",
                &data_dir.to_string_lossy(),
                "-U",
                "garage_owner",
                "--encoding=UTF8",
                "--locale=C",
                "--auth=scram-sha-256",
                &format!("--pwfile={}", pwfile.display()),
            ])
            .output()
            .map_err(|e| format!("initdb spawn failed: {e}"))?;
        let _ = fs::remove_file(&pwfile);
        if !out.status.success() {
            return Err(format!(
                "initdb failed: {}",
                String::from_utf8_lossy(&out.stderr)
            ));
        }
    }
    ACTIVE_PORT.store(pick_free_port(), std::sync::atomic::Ordering::SeqCst);
    let child = no_window(&mut Command::new(bin.join(exe("postgres"))))
        .args([
            "-D",
            &data_dir.to_string_lossy(),
            "-p",
            &active_port().to_string(),
            "-h",
            "127.0.0.1",
            "-c",
            "timezone=Africa/Algiers",
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("postgres spawn failed: {e}"))?;
    *state.pg_child.lock().unwrap() = Some(child);

    // Wait for the server to accept connections.
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut admin = loop {
        match connect("garage_owner", &owner_pw, "postgres") {
            Ok(c) => break c,
            Err(e) if Instant::now() > deadline => {
                return Err(format!("postgres did not start: {e}"))
            }
            Err(_) => std::thread::sleep(Duration::from_millis(300)),
        }
    };

    // Create DB if missing; UTF8 recreation guard identical to main.cjs.
    let rows = admin
        .query(
            "SELECT pg_encoding_to_char(encoding) AS enc FROM pg_database WHERE datname = $1",
            &[&DB_NAME],
        )
        .map_err(db_err)?;
    let create = |admin: &mut Client| -> Result<(), String> {
        admin
            .batch_execute(&format!(
                "CREATE DATABASE \"{DB_NAME}\" ENCODING 'UTF8' TEMPLATE template0 \
             LC_COLLATE 'C' LC_CTYPE 'C'"
            ))
            .map_err(db_err)
    };
    if rows.is_empty() {
        if let Err(e) = create(&mut admin) {
            if !e.contains("already exists") {
                return Err(e);
            }
        }
    } else {
        let enc: String = rows[0].get("enc");
        if enc != "UTF8" {
            let customers: Option<i64> = (|| {
                let mut probe = connect("garage_owner", &owner_pw, DB_NAME).ok()?;
                let t = probe
                    .query_one("SELECT to_regclass('app.customers')::text AS t", &[])
                    .ok()?;
                let t: Option<String> = t.get("t");
                if t.is_none() {
                    return Some(0);
                }
                let c = probe
                    .query_one("SELECT count(*)::int AS n FROM app.customers", &[])
                    .ok()?;
                Some(c.get::<_, i32>("n") as i64)
            })();
            if customers == Some(0) {
                eprintln!("database encoding is {enc}, recreating empty DB as UTF8");
                admin
                    .batch_execute(&format!(
                        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity \
                     WHERE datname = '{DB_NAME}' AND pid <> pg_backend_pid(); \
                     DROP DATABASE \"{DB_NAME}\""
                    ))
                    .map_err(db_err)?;
                create(&mut admin)?;
            } else {
                return Err(format!(
                    "database encoding is {enc}, not UTF8: Arabic text cannot be stored. \
                     Export the data, delete the database folder, and restart."
                ));
            }
        }
    }
    drop(admin);

    // Migrations in order, tracked by schema_version, GREATEST bump.
    let mut owner = connect("garage_owner", &owner_pw, DB_NAME)?;
    let mut applied: i32 = 0;
    let t = owner
        .query_one("SELECT to_regclass('app.settings')::text AS t", &[])
        .map_err(db_err)?;
    if t.get::<_, Option<String>>("t").is_some() {
        let v = owner
            .query_one("SELECT schema_version FROM app.settings WHERE id=1", &[])
            .map_err(db_err)?;
        applied = v.get::<_, Option<i32>>("schema_version").unwrap_or(0);
    }
    for (i, sql) in MIGRATIONS.iter().enumerate() {
        let version = (i + 1) as i32;
        if version <= applied {
            continue;
        }
        owner
            .batch_execute(sql)
            .map_err(|e| format!("migration {version} failed: {}", db_err(e)))?;
        if let Err(e) = owner.execute(
            "UPDATE app.settings SET schema_version = GREATEST(schema_version, $1) WHERE id=1",
            &[&version],
        ) {
            eprintln!("schema_version bump after migration {version} failed: {e}");
        }
        applied = version;
    }
    owner
        .batch_execute(&format!(
            "ALTER ROLE garage_ui PASSWORD '{}'",
            ui_pw.replace('\'', "''")
        ))
        .map_err(db_err)?;
    drop(owner);

    let mut ui = connect("garage_ui", &ui_pw, DB_NAME)?;
    // Startup verification: report, never silently fix.
    match query_json(
        &mut ui,
        "SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) FROM api.verify_all() t",
    ) {
        Ok(rows) if rows.as_array().map(|a| !a.is_empty()).unwrap_or(false) => {
            eprintln!("verify_all found differences: {rows}");
        }
        Ok(_) => {}
        Err(e) => {
            *state.db_error.lock().unwrap() = Some(e.clone());
            eprintln!("verify_all startup check failed: {e}");
        }
    }
    *state.ui.lock().unwrap() = Some(ui);
    Ok(())
}

fn query_json(client: &mut Client, sql: &str) -> Result<Value, String> {
    let row = client.query_one(sql, &[]).map_err(db_err)?;
    let v: Value = row.get(0);
    Ok(v)
}

/// SQL literal for a JSON argument, mirroring main.cjs param handling:
/// objects / arrays containing objects go as jsonb, plain arrays as
/// ARRAY[...] (uuid[] worker ids), scalars as typed literals. Identifiers
/// never come from here; function/view names are allowlisted.
fn is_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && [8, 13, 18, 23].iter().all(|&i| b[i] == b'-')
        && b.iter()
            .enumerate()
            .all(|(i, c)| [8, 13, 18, 23].contains(&i) || c.is_ascii_hexdigit())
}

fn sql_literal(v: &Value) -> Result<String, String> {
    Ok(match v {
        Value::Null => "NULL".into(),
        Value::Bool(b) => {
            if *b {
                "TRUE".into()
            } else {
                "FALSE".into()
            }
        }
        Value::Number(n) => n.to_string(),
        Value::String(s) => {
            if s.contains('\0') {
                return Err("bad string argument".into());
            }
            if is_uuid(s) {
                // Typed uuid literal: untyped 'uuid' text made PostgreSQL
                // pick record_expense(text,...) over (uuid,...), creating
                // an expense category named by the UUID. No legitimate
                // text argument in the UI is UUID-shaped.
                format!("'{s}'::uuid")
            } else {
                format!("'{}'", s.replace('\'', "''"))
            }
        }
        Value::Array(items) => {
            if items.is_empty() {
                // Only empty-array argument in the UI is worker uuid[];
                // bare ARRAY[] has no inferable type (42P18).
                "ARRAY[]::uuid[]".into()
            } else if items.iter().any(|x| x.is_object() || x.is_array()) {
                format!("'{}'::jsonb", v.to_string().replace('\'', "''"))
            } else {
                let parts: Result<Vec<_>, _> = items.iter().map(sql_literal).collect();
                format!("ARRAY[{}]", parts?.join(","))
            }
        }
        Value::Object(_) => format!("'{}'::jsonb", v.to_string().replace('\'', "''")),
    })
}

fn with_ui<T>(
    state: &State<Arc<AppState>>,
    f: impl FnOnce(&mut Client) -> Result<T, String>,
) -> Result<T, String> {
    let mut guard = state.ui.lock().unwrap();
    match guard.as_mut() {
        Some(client) => f(client),
        None => Err(format!(
            "GM_DB_OFFLINE: {}",
            state
                .db_error
                .lock()
                .unwrap()
                .clone()
                .unwrap_or_else(|| "database not connected".into())
        )),
    }
}

#[tauri::command]
fn view(state: State<Arc<AppState>>, name: String) -> Result<Value, String> {
    if !VIEWS.contains(&name.as_str()) {
        return Err("bad view name".into());
    }
    with_ui(&state, |c| {
        query_json(
            c,
            &format!("SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) FROM ui.{name} t"),
        )
    })
}

#[tauri::command]
fn call(state: State<Arc<AppState>>, function: String, args: Vec<Value>) -> Result<Value, String> {
    if !FUNCTIONS.contains(&function.as_str()) {
        return Err("bad function name".into());
    }
    let parts: Result<Vec<_>, _> = args.iter().map(sql_literal).collect();
    let params = parts?.join(",");
    with_ui(&state, |c| {
        if function == "verify_all" {
            query_json(c, &format!(
                "SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) FROM api.verify_all({params}) t"))
        } else {
            let v = query_json(c, &format!("SELECT to_jsonb(api.{function}({params}))"))?;
            Ok(if v.is_null() { Value::Null } else { v })
        }
    })
}

#[tauri::command]
fn status(state: State<Arc<AppState>>) -> Value {
    let connected = state.ui.lock().unwrap().is_some() && state.db_error.lock().unwrap().is_none();
    json!({"connected": connected, "error": *state.db_error.lock().unwrap()})
}

fn quote_ident(name: &str) -> String {
    format!("\"{}\"", name.replace('"', "\"\""))
}

fn backup_literal(v: &Value) -> String {
    match v {
        Value::Null => "NULL".into(),
        Value::String(s) => format!("'{}'", s.replace('\'', "''")),
        other => format!("'{}'", other.to_string().replace('\'', "''")),
    }
}

// ---- Backup (single encrypted zip) / restore / list ----
// New format: garage-<epoch>.zip with backup.sql + manifest.json
// (deflate level 9) and photos/ (stored; JPGs are already compressed,
// max-compressing them would threaten the 15s auto-backup-on-close cap),
// all AES-256 encrypted with BACKUP_ZIP_PASSWORD (see its honest limits).
// Legacy .sql + sibling -photos/ sets remain listable and restorable.

fn iso_from_epoch(secs: i64) -> String {
    // UTC ISO-8601 from epoch seconds (civil-from-days algorithm).
    let days = secs.div_euclid(86400);
    let tod = secs.rem_euclid(86400);
    let z = days + 719468;
    let era = z.div_euclid(146097);
    let doe = z.rem_euclid(146097);
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = if m <= 2 { y + 1 } else { y };
    format!(
        "{y:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        tod / 3600,
        (tod % 3600) / 60,
        tod % 60
    )
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn backup_settings(state: &AppState) -> Result<(PathBuf, i64), String> {
    let (mut dest, mut keep) = (String::new(), 14i64);
    {
        let mut guard = state.ui.lock().unwrap();
        if let Some(client) = guard.as_mut() {
            if let Ok(s) = query_json(
                client,
                "SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) FROM ui.settings t",
            ) {
                if let Some(row) = s.as_array().and_then(|a| a.first()) {
                    if let Some(d) = row["backup_destination"].as_str() {
                        dest = d.trim().to_string();
                    }
                    if let Some(k) = row["backup_keep"].as_i64() {
                        if k >= 1 {
                            keep = k;
                        }
                    }
                }
            }
        }
    }
    let dest = if dest.is_empty() {
        state.documents.join("GarageBackup")
    } else {
        PathBuf::from(dest)
    };
    Ok((dest, keep))
}

fn collect_photo_files(dir: &Path, base: &Path, out: &mut Vec<(String, PathBuf)>) {
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                collect_photo_files(&path, base, out);
            } else if let Ok(rel) = path.strip_prefix(base) {
                out.push((rel.to_string_lossy().replace('\\', "/"), path));
            }
        }
    }
}

/// SQL data dump of app.* (same logic as the old .sql backup) plus the
/// manifest facts: schema version and customer/invoice counts.
fn dump_sql(state: &AppState) -> Result<(String, i64, i64, i64), String> {
    let owner_pw = state.owner_password.lock().unwrap().clone();
    let mut owner = connect("garage_owner", &owner_pw, DB_NAME)?;
    let meta = query_json(
        &mut owner,
        "SELECT jsonb_build_object(\
           'schema', COALESCE((SELECT schema_version FROM app.settings WHERE id=1),0),\
           'customers', (SELECT count(*) FROM app.customers),\
           'invoices', (SELECT count(*) FROM app.invoices))",
    )?;
    let mut lines = vec![
        "-- Garage Manager data backup (app schema tables only).".to_string(),
        "BEGIN;".into(),
        "SET session_replication_role = replica;".into(),
    ];
    let tables = query_json(
        &mut owner,
        "SELECT COALESCE(jsonb_agg(table_name ORDER BY table_name), '[]'::jsonb) \
         FROM information_schema.tables \
         WHERE table_schema='app' AND table_type='BASE TABLE'",
    )?;
    for table in tables.as_array().cloned().unwrap_or_default() {
        let table = table.as_str().unwrap_or_default();
        let cols = query_json(
            &mut owner,
            &format!(
                "SELECT COALESCE(jsonb_agg(jsonb_build_object('name', column_name, \
             'identity', is_identity, 'generated', is_generated) \
             ORDER BY ordinal_position), '[]'::jsonb) \
             FROM information_schema.columns \
             WHERE table_schema='app' AND table_name='{}'",
                table.replace('\'', "''")
            ),
        )?;
        let usable: Vec<&Value> = cols
            .as_array()
            .map(|a| a.iter().filter(|c| c["generated"] == "NEVER").collect())
            .unwrap_or_default();
        if usable.is_empty() {
            continue;
        }
        let names: Vec<&str> = usable.iter().filter_map(|c| c["name"].as_str()).collect();
        let select_list = names
            .iter()
            .map(|n| format!("{}::text AS {}", quote_ident(n), quote_ident(n)))
            .collect::<Vec<_>>()
            .join(", ");
        let rows = query_json(
            &mut owner,
            &format!(
                "SELECT COALESCE(jsonb_agg(to_jsonb(t)), '[]'::jsonb) \
             FROM (SELECT {select_list} FROM app.{}) t",
                quote_ident(table)
            ),
        )?;
        let overriding = if usable.iter().any(|c| c["identity"] == "YES") {
            " OVERRIDING SYSTEM VALUE"
        } else {
            ""
        };
        let col_list = names
            .iter()
            .map(|n| quote_ident(n))
            .collect::<Vec<_>>()
            .join(", ");
        if let Some(rows) = rows.as_array() {
            for chunk in rows.chunks(500) {
                let values = chunk
                    .iter()
                    .map(|r| {
                        format!(
                            "({})",
                            names
                                .iter()
                                .map(|n| backup_literal(&r[*n]))
                                .collect::<Vec<_>>()
                                .join(", ")
                        )
                    })
                    .collect::<Vec<_>>()
                    .join(",\n");
                lines.push(format!(
                    "INSERT INTO app.{} ({col_list}){overriding} VALUES\n{values}\nON CONFLICT DO NOTHING;",
                    quote_ident(table)));
            }
        }
        for c in usable.iter().filter(|c| c["identity"] == "YES") {
            let col = c["name"].as_str().unwrap_or_default();
            lines.push(format!(
                "SELECT setval(pg_get_serial_sequence('app.{table}', '{col}'), \
                 COALESCE((SELECT MAX({}) FROM app.{}), 1), true);",
                quote_ident(col),
                quote_ident(table)
            ));
        }
    }
    lines.push("SET session_replication_role = origin;".into());
    lines.push("COMMIT;".into());
    lines.push(String::new());
    Ok((
        lines.join("\n"),
        meta["schema"].as_i64().unwrap_or(0),
        meta["customers"].as_i64().unwrap_or(0),
        meta["invoices"].as_i64().unwrap_or(0),
    ))
}

fn write_backup_zip_file(
    file: &Path,
    sql: &str,
    manifest: &Value,
    photos: &[(String, Vec<u8>)],
) -> Result<(), String> {
    let out = fs::File::create(file).map_err(|e| e.to_string())?;
    let mut zip = zip::ZipWriter::new(out);
    let text_opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated)
        .compression_level(Some(9))
        .with_aes_encryption(zip::AesMode::Aes256, BACKUP_ZIP_PASSWORD);
    let photo_opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Stored)
        .with_aes_encryption(zip::AesMode::Aes256, BACKUP_ZIP_PASSWORD);
    zip.start_file("manifest.json", text_opts)
        .map_err(|e| e.to_string())?;
    zip.write_all(manifest.to_string().as_bytes())
        .map_err(|e| e.to_string())?;
    zip.start_file("backup.sql", text_opts)
        .map_err(|e| e.to_string())?;
    zip.write_all(sql.as_bytes()).map_err(|e| e.to_string())?;
    for (rel, data) in photos {
        zip.start_file(format!("photos/{rel}"), photo_opts)
            .map_err(|e| e.to_string())?;
        zip.write_all(data).map_err(|e| e.to_string())?;
    }
    zip.finish().map_err(|e| e.to_string())?;
    Ok(())
}

/// kind: "auto" | "manual" | "pre-restore". Rotation (backup_keep)
/// applies to auto backups only; manual and pre-restore are never
/// auto-deleted, and legacy .sql sets are left alone (kind unknown).
fn do_backup_kind(state: &AppState, kind: &str) -> Result<String, String> {
    if state.ui.lock().unwrap().is_none() {
        return Err("GM_DB_OFFLINE: database not connected".into());
    }
    let (dest, keep) = backup_settings(state)?;
    fs::create_dir_all(&dest).map_err(|e| e.to_string())?;
    let (sql, schema, customers, invoices) = dump_sql(state)?;
    let photos_dir = state.data_root.join("photos");
    let mut photo_files = Vec::new();
    if photos_dir.exists() {
        collect_photo_files(&photos_dir, &photos_dir, &mut photo_files);
    }
    let mut photos = Vec::new();
    for (rel, path) in &photo_files {
        photos.push((rel.clone(), fs::read(path).map_err(|e| e.to_string())?));
    }
    let epoch = now_epoch();
    let manifest = json!({
        "datetime": iso_from_epoch(epoch),
        "timestamp": epoch,
        "kind": kind,
        "schema_version": schema,
        "app_version": APP_VERSION,
        "counts": {"customers": customers, "invoices": invoices, "photos": photos.len()},
        "sql_sha256": hex(&Sha256::digest(sql.as_bytes())),
    });
    let mut file = dest.join(format!("garage-{epoch}.zip"));
    let mut n = 1;
    while file.exists() {
        file = dest.join(format!("garage-{epoch}-{n}.zip"));
        n += 1;
    }
    if let Err(e) = write_backup_zip_file(&file, &sql, &manifest, &photos) {
        let _ = fs::remove_file(&file);
        return Err(e);
    }
    if kind == "auto" {
        rotate_auto_backups(&dest, keep);
    }
    Ok(file.to_string_lossy().to_string())
}

fn read_zip_manifest(path: &Path) -> Option<Value> {
    let f = fs::File::open(path).ok()?;
    let mut archive = zip::ZipArchive::new(f).ok()?;
    let mut entry = archive
        .by_name_decrypt("manifest.json", BACKUP_ZIP_PASSWORD.as_bytes())
        .ok()?;
    let mut text = String::new();
    entry.read_to_string(&mut text).ok()?;
    serde_json::from_str(&text).ok()
}

fn rotate_auto_backups(dest: &Path, keep: i64) {
    let mut autos: Vec<(i64, PathBuf)> = Vec::new();
    if let Ok(entries) = fs::read_dir(dest) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().map(|e| e == "zip").unwrap_or(false) {
                if let Some(m) = read_zip_manifest(&path) {
                    if m["kind"] == "auto" {
                        autos.push((m["timestamp"].as_i64().unwrap_or(0), path));
                    }
                }
            }
        }
    }
    autos.sort_by(|a, b| b.0.cmp(&a.0));
    for (_, old) in autos.into_iter().skip(keep.max(0) as usize) {
        let _ = fs::remove_file(old);
    }
}

struct LoadedBackup {
    sql: String,
    photos: Vec<(String, Vec<u8>)>,
    manifest: Option<Value>,
    datetime: String,
    kind: String,
    schema_version: Option<i64>,
    size: u64,
}

fn load_backup(path: &Path) -> Result<LoadedBackup, String> {
    let size = fs::metadata(path).map(|m| m.len()).unwrap_or(0);
    let ext = path
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    if ext == "zip" {
        let f = fs::File::open(path).map_err(|e| e.to_string())?;
        let mut archive =
            zip::ZipArchive::new(f).map_err(|e| format!("not a readable backup zip: {e}"))?;
        let mut manifest: Option<Value> = None;
        let mut sql = None;
        let mut photos = Vec::new();
        for i in 0..archive.len() {
            let mut entry = archive
                .by_index_decrypt(i, BACKUP_ZIP_PASSWORD.as_bytes())
                .map_err(|e| format!("cannot decrypt backup entry (wrong password?): {e}"))?;
            let name = entry.name().to_string();
            let mut data = Vec::new();
            entry.read_to_end(&mut data).map_err(|e| e.to_string())?;
            if name == "manifest.json" {
                manifest = serde_json::from_slice(&data).ok();
            } else if name == "backup.sql" {
                sql = Some(String::from_utf8(data).map_err(|_| "backup.sql is not UTF-8")?);
            } else if let Some(rel) = name.strip_prefix("photos/") {
                if !rel.is_empty() && !rel.ends_with('/') {
                    photos.push((rel.to_string(), data));
                }
            }
        }
        let sql = sql.ok_or("backup zip has no backup.sql")?;
        if let Some(m) = &manifest {
            if let Some(expected) = m["sql_sha256"].as_str() {
                if hex(&Sha256::digest(sql.as_bytes())) != expected {
                    return Err("backup.sql checksum mismatch: file is corrupted".into());
                }
            }
        }
        let (datetime, kind, schema) = match &manifest {
            Some(m) => (
                m["datetime"].as_str().unwrap_or_default().to_string(),
                m["kind"].as_str().unwrap_or("manual").to_string(),
                m["schema_version"].as_i64(),
            ),
            None => (String::new(), "manual".into(), None),
        };
        Ok(LoadedBackup {
            sql,
            photos,
            manifest,
            datetime,
            kind,
            schema_version: schema,
            size,
        })
    } else if ext == "sql" {
        // Legacy set: garage-<stamp>.sql + garage-<stamp>-photos/
        let sql = fs::read_to_string(path).map_err(|e| e.to_string())?;
        let stem = path.file_stem().unwrap_or_default().to_string_lossy();
        let photos_dir = path.with_file_name(format!("{stem}-photos"));
        let mut files = Vec::new();
        let mut total = size;
        if photos_dir.exists() {
            collect_photo_files(&photos_dir, &photos_dir, &mut files);
        }
        let mut photos = Vec::new();
        for (rel, p) in &files {
            let data = fs::read(p).map_err(|e| e.to_string())?;
            total += data.len() as u64;
            photos.push((rel.clone(), data));
        }
        let mtime = fs::metadata(path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        Ok(LoadedBackup {
            sql,
            photos,
            manifest: None,
            datetime: iso_from_epoch(mtime),
            kind: "legacy".into(),
            schema_version: None,
            size: total,
        })
    } else {
        Err("unsupported backup file: choose a .zip or legacy .sql backup".into())
    }
}

fn backup_summary(path: &Path, loaded: &LoadedBackup) -> Value {
    let counts = loaded
        .manifest
        .as_ref()
        .map(|m| m["counts"].clone())
        .unwrap_or_else(
            || json!({"customers": null, "invoices": null, "photos": loaded.photos.len()}),
        );
    json!({
        "path": path.to_string_lossy(),
        "name": path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default(),
        "datetime": loaded.datetime,
        "kind": loaded.kind,
        "size": loaded.size,
        "schema_version": loaded.schema_version,
        "customers": counts["customers"],
        "invoices": counts["invoices"],
        "photos": counts["photos"],
    })
}

fn check_schema(loaded: &LoadedBackup) -> Result<(), String> {
    if let Some(schema) = loaded.schema_version {
        let current = MIGRATIONS.len() as i64;
        if schema > current {
            return Err(format!(
                "backup schema {schema} is newer than this app (schema {current}); \
                 update the app before restoring"
            ));
        }
    }
    Ok(())
}

fn list_backups_inner(state: &AppState) -> Result<Value, String> {
    let (dest, _) = backup_settings(state)?;
    let mut items = Vec::new();
    if let Ok(entries) = fs::read_dir(&dest) {
        for entry in entries.flatten() {
            let path = entry.path();
            let name = entry.file_name().to_string_lossy().to_string();
            if !name.starts_with("garage-") {
                continue;
            }
            let ext = path
                .extension()
                .map(|e| e.to_string_lossy().to_lowercase())
                .unwrap_or_default();
            if ext == "zip" {
                let size = entry.metadata().map(|m| m.len()).unwrap_or(0);
                let m = read_zip_manifest(&path);
                items.push(json!({
                    "path": path.to_string_lossy(),
                    "name": name,
                    "datetime": m.as_ref().and_then(|m| m["datetime"].as_str()).unwrap_or_default(),
                    "timestamp": m.as_ref().and_then(|m| m["timestamp"].as_i64()),
                    "kind": m.as_ref().and_then(|m| m["kind"].as_str()).unwrap_or("manual"),
                    "size": size,
                    "schema_version": m.as_ref().and_then(|m| m["schema_version"].as_i64()),
                }));
            } else if ext == "sql" {
                // Legacy set; size includes the sibling photos folder.
                let stem = path.file_stem().unwrap_or_default().to_string_lossy();
                let photos_dir = path.with_file_name(format!("{stem}-photos"));
                let mut files = Vec::new();
                if photos_dir.exists() {
                    collect_photo_files(&photos_dir, &photos_dir, &mut files);
                }
                let size = entry.metadata().map(|m| m.len()).unwrap_or(0)
                    + files
                        .iter()
                        .map(|(_, p)| fs::metadata(p).map(|m| m.len()).unwrap_or(0))
                        .sum::<u64>();
                let mtime = entry
                    .metadata()
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs() as i64)
                    .unwrap_or(0);
                items.push(json!({
                    "path": path.to_string_lossy(),
                    "name": name,
                    "datetime": iso_from_epoch(mtime),
                    "timestamp": mtime,
                    "kind": "legacy",
                    "size": size,
                    "schema_version": null,
                }));
            }
        }
    }
    items.sort_by(|a, b| {
        b["timestamp"]
            .as_i64()
            .unwrap_or(0)
            .cmp(&a["timestamp"].as_i64().unwrap_or(0))
    });
    Ok(Value::Array(items))
}

fn preview_restore_inner(path: &Path) -> Result<Value, String> {
    let loaded = load_backup(path)?;
    check_schema(&loaded)?;
    Ok(backup_summary(path, &loaded))
}

fn restore_backup_inner(state: &AppState, path: &Path) -> Result<Value, String> {
    let loaded = load_backup(path)?;
    check_schema(&loaded)?;
    // Safety backup of the current state first; abort if it fails.
    let safety = do_backup_kind(state, "pre-restore")
        .map_err(|e| format!("pre-restore safety backup failed, restore aborted: {e}"))?;
    let owner_pw = state.owner_password.lock().unwrap().clone();
    let mut owner = connect("garage_owner", &owner_pw, DB_NAME)?;
    let tables = query_json(
        &mut owner,
        "SELECT COALESCE(jsonb_agg(table_name ORDER BY table_name), '[]'::jsonb) \
         FROM information_schema.tables \
         WHERE table_schema='app' AND table_type='BASE TABLE'",
    )?;
    let table_list = tables
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|t| t.as_str())
                .map(|t| format!("app.{}", quote_ident(t)))
                .collect::<Vec<_>>()
                .join(", ")
        })
        .unwrap_or_default();
    // Dump carries its own BEGIN/COMMIT; strip them, we own the transaction.
    let body: Vec<&str> = loaded
        .sql
        .lines()
        .filter(|l| !matches!(l.trim(), "BEGIN;" | "COMMIT;"))
        .collect();
    let mut tx = owner.transaction().map_err(db_err)?;
    let restore_result = (|| -> Result<(), String> {
        tx.batch_execute("SET session_replication_role = replica;")
            .map_err(db_err)?;
        if !table_list.is_empty() {
            tx.batch_execute(&format!("TRUNCATE {table_list} RESTART IDENTITY CASCADE;"))
                .map_err(db_err)?;
        }
        tx.batch_execute(&body.join("\n")).map_err(db_err)?;
        tx.batch_execute("SET session_replication_role = origin;")
            .map_err(db_err)?;
        let diffs = tx
            .query_one("SELECT count(*)::int AS n FROM api.verify_all()", &[])
            .map_err(db_err)?;
        let n: i32 = diffs.get("n");
        if n > 0 {
            return Err(format!(
                "verify_all found {n} difference(s) after restore; rolled back"
            ));
        }
        Ok(())
    })();
    if let Err(e) = restore_result {
        let _ = tx.rollback();
        return Err(format!(
            "{e} (current data untouched; safety backup: {safety})"
        ));
    }
    tx.commit().map_err(db_err)?;

    // Older backup: migrate forward to current schema, re-assert ui role.
    let ui_pw = state.ui_password.lock().unwrap().clone();
    let mut applied: i32 = owner
        .query_one("SELECT schema_version FROM app.settings WHERE id=1", &[])
        .map(|r| r.get::<_, Option<i32>>("schema_version").unwrap_or(0))
        .unwrap_or(0);
    for (i, sql) in MIGRATIONS.iter().enumerate() {
        let version = (i + 1) as i32;
        if version <= applied {
            continue;
        }
        owner
            .batch_execute(sql)
            .map_err(|e| format!("post-restore migration {version} failed: {}", db_err(e)))?;
        let _ = owner.execute(
            "UPDATE app.settings SET schema_version = GREATEST(schema_version, $1) WHERE id=1",
            &[&version],
        );
        applied = version;
    }
    if !ui_pw.is_empty() {
        let _ = owner.batch_execute(&format!(
            "ALTER ROLE garage_ui PASSWORD '{}'",
            ui_pw.replace('\'', "''")
        ));
    }
    drop(owner);

    // Replace photos, keeping the old folder until the new one is in place.
    let photos_dir = state.data_root.join("photos");
    let old_dir = state.data_root.join("photos.pre-restore");
    let _ = fs::remove_dir_all(&old_dir);
    if photos_dir.exists() {
        fs::rename(&photos_dir, &old_dir).map_err(|e| e.to_string())?;
    }
    let write_result = (|| -> Result<(), String> {
        fs::create_dir_all(&photos_dir).map_err(|e| e.to_string())?;
        for (rel, data) in &loaded.photos {
            let target = normalize(&photos_dir.join(rel));
            if !target.starts_with(&normalize(&photos_dir)) {
                return Err(format!("bad photo path in backup: {rel}"));
            }
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent).map_err(|e| e.to_string())?;
            }
            fs::write(&target, data).map_err(|e| e.to_string())?;
        }
        Ok(())
    })();
    if let Err(e) = write_result {
        let _ = fs::remove_dir_all(&photos_dir);
        let _ = fs::rename(&old_dir, &photos_dir);
        return Err(format!("photo restore failed, old photos kept: {e}"));
    }
    let _ = fs::remove_dir_all(&old_dir);

    let mut summary = backup_summary(path, &loaded);
    summary["safety_backup"] = json!(safety);
    summary["restart_required"] = json!(true);
    Ok(summary)
}

fn pick_backup_file(app: &tauri::AppHandle) -> Result<PathBuf, String> {
    use tauri_plugin_dialog::DialogExt;
    app.dialog()
        .file()
        .set_title("اختر ملف النسخة الاحتياطية")
        .add_filter("KoniX Warshati backup", &["zip", "sql"])
        .blocking_pick_file()
        .and_then(|p| p.as_path().map(|p| p.to_path_buf()))
        .ok_or_else(|| "no backup file selected".to_string())
}

#[tauri::command]
async fn list_backups(state: State<'_, Arc<AppState>>) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || list_backups_inner(&st))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn preview_restore(app: tauri::AppHandle, path: Option<String>) -> Result<Value, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let p = match path {
            Some(p) if !p.is_empty() => PathBuf::from(p),
            _ => pick_backup_file(&app)?,
        };
        preview_restore_inner(&p)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn restore_backup(
    app: tauri::AppHandle,
    state: State<'_, Arc<AppState>>,
    path: Option<String>,
) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let p = match path {
            Some(p) if !p.is_empty() => PathBuf::from(p),
            _ => pick_backup_file(&app)?,
        };
        restore_backup_inner(&st, &p)
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn delete_backup(state: State<'_, Arc<AppState>>, path: String) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let (dest, _) = backup_settings(&st)?;
        let target = PathBuf::from(&path);
        // Only files inside the backup destination may be deleted.
        let dest_canon = fs::canonicalize(&dest).map_err(|e| e.to_string())?;
        let target_canon =
            fs::canonicalize(&target).map_err(|_| "backup file not found".to_string())?;
        if target_canon.parent() != Some(dest_canon.as_path())
            || !target_canon
                .file_name()
                .map(|n| n.to_string_lossy().starts_with("garage-"))
                .unwrap_or(false)
        {
            return Err("refusing to delete a file outside the backup folder".into());
        }
        let ext = target_canon
            .extension()
            .map(|e| e.to_string_lossy().to_lowercase())
            .unwrap_or_default();
        fs::remove_file(&target_canon).map_err(|e| e.to_string())?;
        if ext == "sql" {
            let stem = target_canon
                .file_stem()
                .unwrap_or_default()
                .to_string_lossy();
            let _ = fs::remove_dir_all(dest_canon.join(format!("{stem}-photos")));
        }
        Ok(json!({"deleted": path}))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[tauri::command]
async fn open_backup_folder(state: State<'_, Arc<AppState>>) -> Result<Value, String> {
    let st = state.inner().clone();
    tauri::async_runtime::spawn_blocking(move || {
        let (dest, _) = backup_settings(&st)?;
        fs::create_dir_all(&dest).map_err(|e| e.to_string())?;
        let mut cmd = if cfg!(windows) {
            let mut c = Command::new("explorer");
            c.arg(&dest);
            c
        } else if cfg!(target_os = "macos") {
            let mut c = Command::new("open");
            c.arg(&dest);
            c
        } else {
            let mut c = Command::new("xdg-open");
            c.arg(&dest);
            c
        };
        cmd.spawn().map_err(|e| e.to_string())?;
        Ok(json!({"path": dest.to_string_lossy()}))
    })
    .await
    .map_err(|e| e.to_string())?
}

#[cfg(test)]
mod backup_tests {
    use super::*;

    #[test]
    fn iso_epoch() {
        assert_eq!(iso_from_epoch(0), "1970-01-01T00:00:00Z");
        assert_eq!(iso_from_epoch(1766188800), "2025-12-20T00:00:00Z");
    }

    #[test]
    fn zip_roundtrip_and_legacy() {
        let dir = std::env::temp_dir().join(format!("gm-backup-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let sql = "BEGIN;\nINSERT INTO app.customers VALUES (1);\nCOMMIT;\n";
        let manifest = json!({
            "datetime": iso_from_epoch(1766188800), "timestamp": 1766188800,
            "kind": "manual", "schema_version": 21, "app_version": "0.1.0",
            "counts": {"customers": 1, "invoices": 2, "photos": 1},
            "sql_sha256": hex(&Sha256::digest(sql.as_bytes())),
        });
        let file = dir.join("garage-1766188800.zip");
        write_backup_zip_file(&file, sql, &manifest, &[("a/b.jpg".into(), vec![1, 2, 3])]).unwrap();
        let loaded = load_backup(&file).unwrap();
        assert_eq!(loaded.sql, sql);
        assert_eq!(loaded.photos.len(), 1);
        assert_eq!(loaded.photos[0].1, vec![1, 2, 3]);
        assert_eq!(loaded.kind, "manual");
        assert!(check_schema(&loaded).is_ok());
        // Newer schema is rejected.
        let mut newer = load_backup(&file).unwrap();
        newer.schema_version = Some(999);
        assert!(check_schema(&newer).is_err());
        // Legacy .sql + -photos set.
        let legacy = dir.join("garage-123.sql");
        fs::write(&legacy, sql).unwrap();
        fs::create_dir_all(dir.join("garage-123-photos")).unwrap();
        fs::write(dir.join("garage-123-photos/x.png"), [9u8; 4]).unwrap();
        let loaded = load_backup(&legacy).unwrap();
        assert_eq!(loaded.kind, "legacy");
        assert_eq!(loaded.photos.len(), 1);
        let _ = fs::remove_dir_all(&dir);
    }
}

#[tauri::command]
fn backup(state: State<Arc<AppState>>) -> Result<String, String> {
    do_backup_kind(state.inner(), "manual")
}

#[tauri::command]
fn save_photo(state: State<Arc<AppState>>, name: String, data: Vec<u8>) -> Result<String, String> {
    if data.is_empty() {
        return Err("savePhoto: empty or invalid data".into());
    }
    if data.len() > PHOTO_MAX_BYTES {
        return Err("savePhoto: file exceeds 25MB".into());
    }
    let raw = Path::new(&name)
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "photo".into());
    let mut base: String = raw
        .chars()
        .map(|c| {
            if c.is_alphanumeric() || "._-".contains(c) {
                c
            } else {
                '_'
            }
        })
        .collect();
    if base.is_empty() || base.starts_with('.') {
        base = format!("photo{base}");
    }
    // Char-safe cap (truncate() panics off a char boundary, e.g. Arabic names).
    base = base.chars().take(100).collect();
    let hash = hex(&Sha256::digest(&data))[..16].to_string();
    let file_name = format!("{hash}-{base}");
    let dir = state.data_root.join("photos");
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    fs::write(dir.join(&file_name), &data).map_err(|e| e.to_string())?;
    Ok(format!("photos/{file_name}"))
}

#[tauri::command]
fn read_photo(state: State<Arc<AppState>>, path: String) -> Option<String> {
    if path.is_empty() {
        return None;
    }
    // Traversal guard identical to main.cjs: resolved path must stay
    // inside <data>/photos.
    let dir = state.data_root.join("photos");
    let full = normalize(&state.data_root.join(&path));
    let dir_norm = normalize(&dir);
    if full != dir_norm && !full.starts_with(&dir_norm) {
        return None;
    }
    let data = fs::read(&full).ok()?;
    let ext = full
        .extension()
        .map(|e| e.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    let mime = match ext.as_str() {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "bmp" => "image/bmp",
        "svg" => "image/svg+xml",
        "avif" => "image/avif",
        "pdf" => "application/pdf",
        "txt" => "text/plain",
        "csv" => "text/csv",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "mp4" => "video/mp4",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        _ => "application/octet-stream",
    };
    Some(format!("data:{mime};base64,{}", STANDARD.encode(data)))
}

fn normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            std::path::Component::ParentDir => {
                out.pop();
            }
            std::path::Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    out
}

// حفظ PDF: save the current page to a PDF file chosen by the user.
// طباعة (the print dialog) is window.print() in the frontend, not this.
// Returns Ok(None) when the save dialog is canceled.
#[tauri::command]
async fn save_pdf(
    app: tauri::AppHandle,
    window: tauri::WebviewWindow,
    title: String,
) -> Result<Option<String>, String> {
    let _ = (&app, &window, &title);
    #[cfg(not(windows))]
    return Err(
        "GM_PDF_UNSUPPORTED: saving PDF is only implemented on Windows (WebView2 PrintToPdf)"
            .into(),
    );
    #[cfg(windows)]
    {
        // Default file name from the document title, minus characters
        // Windows forbids in file names; Arabic titles stay as-is.
        let mut name: String = title
            .chars()
            .map(|c| {
                if c.is_control() || "<>:\"/\\|?*".contains(c) {
                    '_'
                } else {
                    c
                }
            })
            .collect();
        name = name.trim().trim_end_matches('.').to_string();
        if name.is_empty() {
            name = "document".into();
        }
        if !name.to_lowercase().ends_with(".pdf") {
            name.push_str(".pdf");
        }
        // blocking_save_file must not run on the async runtime / main
        // thread (same pattern as pick_backup_file's callers).
        let chosen = tauri::async_runtime::spawn_blocking(move || {
            use tauri_plugin_dialog::DialogExt;
            app.dialog()
                .file()
                .set_title("حفظ PDF")
                .set_file_name(name)
                .add_filter("PDF", &["pdf"])
                .blocking_save_file()
                .and_then(|p| p.as_path().map(|p| p.to_path_buf()))
        })
        .await
        .map_err(|e| e.to_string())?;
        let Some(mut path) = chosen else {
            return Ok(None); // user canceled
        };
        // The dialog filter usually appends .pdf; make sure anyway.
        let is_pdf = path
            .extension()
            .map(|e| e.to_string_lossy().eq_ignore_ascii_case("pdf"))
            .unwrap_or(false);
        if !is_pdf {
            if path.extension().is_none() {
                path.set_extension("pdf");
            } else {
                let mut os = path.into_os_string();
                os.push(".pdf");
                path = PathBuf::from(os);
            }
        }
        // PrintToPdf rejects relative paths; the dialog returns an
        // absolute one, this only normalizes defensively.
        let path = std::path::absolute(&path).unwrap_or(path);
        print_to_pdf_windows(&window, &path).await?;
        Ok(Some(path.to_string_lossy().to_string()))
    }
}

// WebView2 ICoreWebView2_7::PrintToPdf. Threading: with_webview runs the
// closure on the UI thread, and the completion handler also fires on the
// UI thread, so nothing here may block waiting for it. The handler sends
// the outcome through an mpsc channel and the wait happens in
// spawn_blocking; setup failures inside the closure are sent on a cloned
// sender so the receiver never hangs if PrintToPdf is never started.
#[cfg(windows)]
async fn print_to_pdf_windows(
    window: &tauri::WebviewWindow,
    path: &Path,
) -> Result<(), String> {
    use std::sync::mpsc;
    use webview2_com::Microsoft::Web::WebView2::Win32::{
        ICoreWebView2Environment6, ICoreWebView2_7,
    };
    use webview2_com::PrintToPdfCompletedHandler;
    use windows_core::{HSTRING, Interface};

    let (tx, rx) = mpsc::channel::<Result<(), String>>();
    let tx_setup = tx.clone();
    let path_w = HSTRING::from(path.as_os_str());
    window
        .with_webview(move |wv| {
            let setup = (|| -> Result<(), String> {
                unsafe {
                    let env6: ICoreWebView2Environment6 =
                        wv.environment().cast().map_err(|e| e.to_string())?;
                    let settings =
                        env6.CreatePrintSettings().map_err(|e| e.to_string())?;
                    // A4 portrait (units are inches); the print CSS
                    // isolates the A4 sheet, backgrounds must print,
                    // and no browser header/footer (date + URL).
                    settings
                        .SetPageWidth(210.0 / 25.4)
                        .map_err(|e| e.to_string())?;
                    settings
                        .SetPageHeight(297.0 / 25.4)
                        .map_err(|e| e.to_string())?;
                    settings
                        .SetShouldPrintBackgrounds(true)
                        .map_err(|e| e.to_string())?;
                    settings
                        .SetShouldPrintHeaderAndFooter(false)
                        .map_err(|e| e.to_string())?;
                    let core7: ICoreWebView2_7 = wv
                        .controller()
                        .CoreWebView2()
                        .map_err(|e| e.to_string())?
                        .cast()
                        .map_err(|e| e.to_string())?;
                    let handler = PrintToPdfCompletedHandler::create(Box::new(
                        move |hr, ok| {
                            let _ = tx.send(match hr {
                                Ok(()) if ok => Ok(()),
                                Ok(()) => Err("PrintToPdf failed".to_string()),
                                Err(e) => Err(e.to_string()),
                            });
                            Ok(())
                        },
                    ));
                    core7
                        .PrintToPdf(&path_w, &settings, &handler)
                        .map_err(|e| e.to_string())?;
                    Ok(())
                }
            })();
            if let Err(e) = setup {
                let _ = tx_setup.send(Err(e));
            }
        })
        .map_err(|e| e.to_string())?;
    tauri::async_runtime::spawn_blocking(move || rx.recv_timeout(Duration::from_secs(120)))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|_| "PrintToPdf timed out after 120s".to_string())?
}

// Open a stored attachment (any file type, under <data>/photos) with the
// OS default application. Never opens anything outside the photos dir:
// same normalize traversal guard as read_photo, plus a canonicalize
// check so a symlink inside photos cannot point outside it.
#[tauri::command]
fn open_attachment(state: State<Arc<AppState>>, path: String) -> Result<String, String> {
    if path.is_empty() {
        return Err("openAttachment: empty path".into());
    }
    let dir = state.data_root.join("photos");
    let full = normalize(&state.data_root.join(&path));
    let dir_norm = normalize(&dir);
    if full == dir_norm || !full.starts_with(&dir_norm) {
        return Err("openAttachment: path outside attachments folder".into());
    }
    let canon = fs::canonicalize(&full)
        .map_err(|_| "openAttachment: file not found".to_string())?;
    let dir_canon = fs::canonicalize(&dir)
        .map_err(|_| "openAttachment: attachments folder not found".to_string())?;
    if !canon.is_file() || !canon.starts_with(&dir_canon) {
        return Err("openAttachment: path outside attachments folder".into());
    }
    let mut cmd = if cfg!(windows) {
        let mut c = Command::new("cmd");
        c.args(["/C", "start", ""]).arg(&full);
        c
    } else if cfg!(target_os = "macos") {
        let mut c = Command::new("open");
        c.arg(&full);
        c
    } else {
        let mut c = Command::new("xdg-open");
        c.arg(&full);
        c
    };
    no_window(&mut cmd)
        .spawn()
        .map_err(|e| format!("openAttachment: {e}"))?;
    Ok(full.to_string_lossy().to_string())
}

// window.garage bridge (based on app/electron/preload.cjs; savePdf and
// openAttachment are Tauri-shell additions).
const BRIDGE_JS: &str = r#"
window.garage = {
  view: (name) => window.__TAURI__.core.invoke('view', { name }),
  call: (fn, args) => window.__TAURI__.core.invoke('call', { function: fn, args: args || [] }),
  backup: () => window.__TAURI__.core.invoke('backup'),
  status: () => window.__TAURI__.core.invoke('status'),
  savePdf: (title) => window.__TAURI__.core.invoke('save_pdf', { title }),
  openAttachment: (path) => window.__TAURI__.core.invoke('open_attachment', { path }),
  savePhoto: async (name, data) => {
    const buf = data instanceof ArrayBuffer ? new Uint8Array(data)
      : ArrayBuffer.isView(data) ? new Uint8Array(data.buffer, data.byteOffset, data.byteLength)
      : new Uint8Array(data);
    return window.__TAURI__.core.invoke('save_photo', { name, data: Array.from(buf) });
  },
  readPhoto: (path) => window.__TAURI__.core.invoke('read_photo', { path }),
  listBackups: () => window.__TAURI__.core.invoke('list_backups'),
  previewRestore: (path) => window.__TAURI__.core.invoke('preview_restore', { path: path ?? null }),
  restoreBackup: (path) => window.__TAURI__.core.invoke('restore_backup', { path: path ?? null }),
  deleteBackup: (path) => window.__TAURI__.core.invoke('delete_backup', { path }),
  openBackupFolder: () => window.__TAURI__.core.invoke('open_backup_folder'),
};
"#;

/// Graceful PostgreSQL shutdown, called on close AFTER the auto-backup
/// attempt: close our UI connection, ask the postmaster to stop fast
/// (checkpoint + disconnect sessions) via pg_ctl, wait briefly for the
/// child to exit, and only kill it if that fails or times out. A plain
/// kill (previous behaviour) forces crash recovery on next start.
fn stop_database(app: &tauri::AppHandle, state: &AppState) {
    let Some(mut child) = state.pg_child.lock().unwrap().take() else {
        return;
    };
    if matches!(child.try_wait(), Ok(Some(_))) {
        return; // already exited on its own
    }
    // Release our session so fast shutdown has nothing of ours to wait on.
    *state.ui.lock().unwrap() = None;
    let data_dir = de_verbatim(state.data_root.join("postgres-data"));
    let pg_ctl = pg_bin_dir(app).join(exe("pg_ctl"));
    let graceful = pg_ctl.exists()
        && no_window(&mut Command::new(&pg_ctl))
            .args([
                "stop",
                "-D",
                &data_dir.to_string_lossy(),
                "-m",
                "fast",
                "-t",
                "8",
                "-w",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
    if graceful {
        // pg_ctl -w already waited for shutdown; the child should exit
        // immediately. Give it a short grace period before killing.
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            match child.try_wait() {
                Ok(Some(_)) => {
                    println!("postgres stopped cleanly (pg_ctl fast)");
                    return;
                }
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(Duration::from_millis(100));
                }
                _ => break,
            }
        }
        eprintln!("postgres did not exit after pg_ctl stop, killing it");
    } else {
        eprintln!("pg_ctl stop unavailable/failed, killing postgres");
    }
    let _ = child.kill();
    let _ = child.wait();
}

fn main() {
    tauri::Builder::default()
        // Single-instance first: a second launch exits and this callback
        // raises the existing window instead of spawning a second
        // PostgreSQL against the same data directory.
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window("main") {
                let _ = window.show();
                let _ = window.unminimize();
                let _ = window.set_focus();
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .setup(|app| {
            let data_root = app.path().app_data_dir().expect("app data dir");
            let documents = app
                .path()
                .document_dir()
                .unwrap_or_else(|_| data_root.clone());
            let state = AppState {
                ui: Mutex::new(None),
                owner_password: Mutex::new(String::new()),
                ui_password: Mutex::new(String::new()),
                db_error: Mutex::new(None),
                data_root,
                documents,
                pg_child: Mutex::new(None),
                closing: Mutex::new(false),
            };
            // Database down must not take the app down (same as Electron):
            // open the UI anyway, status() reports the error.
            if let Err(e) = start_database(app.handle(), &state) {
                eprintln!("database start failed, opening UI offline: {e}");
                *state.db_error.lock().unwrap() = Some(e);
            }
            app.manage(Arc::new(state));

            let window =
                WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                    .title("KoniX Warshati — كونيكس ورشتي")
                    .inner_size(1400.0, 900.0)
                    .maximized(true)
                    .decorations(false)
                    .theme(Some(tauri::Theme::Light))
                    .background_color(tauri::window::Color(0xf8, 0xfa, 0xfc, 255))
                    .initialization_script(BRIDGE_JS)
                    .build()?;
            let handle = app.handle().clone();
            window.on_window_event(move |event| {
                if let WindowEvent::CloseRequested { api, .. } = event {
                    let state = handle.state::<Arc<AppState>>();
                    let mut closing = state.closing.lock().unwrap();
                    if *closing {
                        return;
                    }
                    *closing = true;
                    drop(closing);
                    api.prevent_close();
                    // Auto-backup on close, 15s bound, failures only log;
                    // then stop postgres and exit. Runs once (closing flag).
                    let handle2 = handle.clone();
                    std::thread::spawn(move || {
                        let state = handle2.state::<Arc<AppState>>();
                        if state.ui.lock().unwrap().is_some() {
                            let (tx, rx) = std::sync::mpsc::channel();
                            let handle3 = handle2.clone();
                            std::thread::spawn(move || {
                                let state = handle3.state::<Arc<AppState>>();
                                let _ = tx.send(do_backup_kind(state.inner(), "auto"));
                            });
                            match rx.recv_timeout(Duration::from_secs(15)) {
                                Ok(Ok(file)) => println!("auto-backup on close: {file}"),
                                Ok(Err(e)) => eprintln!("auto-backup on close failed: {e}"),
                                Err(_) => eprintln!(
                                    "auto-backup on close timed out after 15s, quitting anyway"
                                ),
                            }
                        }
                        // Backup attempt above always runs first; only
                        // then shut PostgreSQL down cleanly.
                        stop_database(&handle2, state.inner());
                        handle2.exit(0);
                    });
                }
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            view,
            call,
            backup,
            status,
            save_pdf,
            open_attachment,
            save_photo,
            read_photo,
            list_backups,
            preview_restore,
            restore_backup,
            delete_backup,
            open_backup_folder
        ])
        .run(tauri::generate_context!())
        .expect("error while running KoniX Warshati (Tauri)");
}
