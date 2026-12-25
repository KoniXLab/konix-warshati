// Garage Manager — Electron main process.
// Starts the embedded PostgreSQL on a private localhost port, applies the
// SQL migrations, then serves the UI. The renderer connects as garage_ui:
// it can only execute api.* procedures and read ui.* views.
const { app, BrowserWindow, ipcMain, dialog, nativeTheme } = require('electron');
const path = require('path');
const fs = require('fs');
const crypto = require('crypto');
const { Pool } = require('pg');

const PORT = 55432;
const DB_NAME = 'garage_manager';
const PHOTO_MAX_BYTES = 25 * 1024 * 1024;
let pg = null;
let pool = null;
let uiPassword = null;
let dbError = null;
let ownerPassword = null;
let mainWindow = null;
let shutdownPromise = null;
let shutdownDone = false;
let backupPromise = null;

// Workshop local day: CURRENT_DATE / today views must follow Africa/Algiers,
// not the server/session default timezone.
const PG_OPTIONS = '-c timezone=Africa/Algiers';

function dataDir() {
  return path.join(app.getPath('userData'), 'postgres-data');
}
function secretFile() {
  return path.join(app.getPath('userData'), 'db-secret.json');
}
function loadSecrets() {
  const file = secretFile();
  if (fs.existsSync(file)) {
    // Validate shape; never silently regenerate over an existing file —
    // new passwords would lock us out of the existing database.
    const secrets = JSON.parse(fs.readFileSync(file, 'utf8'));
    if (!secrets || typeof secrets !== 'object' ||
        typeof secrets.owner !== 'string' || !secrets.owner ||
        typeof secrets.ui !== 'string' || !secrets.ui) {
      throw new Error('db-secret.json is malformed (expected {owner, ui} strings)');
    }
    return secrets;
  }
  const secrets = {
    owner: crypto.randomBytes(24).toString('hex'),
    ui: crypto.randomBytes(24).toString('hex'),
  };
  fs.mkdirSync(path.dirname(file), { recursive: true });
  // Atomic write: tmp file in the same directory, then rename.
  const tmp = `${file}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(secrets), { mode: 0o600 });
  fs.renameSync(tmp, file);
  return secrets;
}

function ownerPool(database) {
  const p = new Pool({
    host: '127.0.0.1', port: PORT, database,
    user: 'garage_owner', password: ownerPassword,
    options: PG_OPTIONS,
  });
  p.on('error', err => console.error('owner pool error:', err));
  return p;
}

async function startDatabase() {
  const secrets = loadSecrets();
  uiPassword = secrets.ui;
  ownerPassword = secrets.owner;
  // Dynamic import: a missing/broken embedded-postgres binary must not
  // kill the app at require() time; the UI still opens offline.
  const { default: EmbeddedPostgres } = await import('embedded-postgres');
  if (!EmbeddedPostgres) throw new Error('embedded-postgres has no default export');
  pg = new EmbeddedPostgres({
    databaseDir: dataDir(),
    user: 'garage_owner',
    password: secrets.owner,
    port: PORT,
    persistent: true,
    autoRehydrateSymlinks: true,
    // Arabic data must work on a French/English Windows: without this,
    // initdb inherits the OS locale encoding (WIN1252) and every Arabic
    // name is rejected at insert time.
    initdbFlags: ['--encoding=UTF8', '--locale=C'],
  });
  const fresh = !fs.existsSync(path.join(dataDir(), 'PG_VERSION'));
  if (fresh) await pg.initialise();
  await pg.start();

  // Create the database if missing, fresh or not (e.g. data dir exists
  // but the database was dropped / never created).
  const admin = ownerPool('postgres');
  const createDb = () => admin.query(
    `CREATE DATABASE "${DB_NAME}" ENCODING 'UTF8' TEMPLATE template0 ` +
    `LC_COLLATE 'C' LC_CTYPE 'C'`);
  try {
    const { rows } = await admin.query(
      'SELECT pg_encoding_to_char(encoding) AS enc FROM pg_database WHERE datname = $1',
      [DB_NAME]);
    if (!rows.length) {
      try {
        await createDb();
      } catch (err) {
        if (err.code !== '42P04') throw err; // duplicate_database: race, fine
      }
    } else if (rows[0].enc !== 'UTF8') {
      // Cluster created before the UTF8 fix (e.g. WIN1252 on Windows):
      // Arabic cannot be stored at all. Recreate only when the database
      // holds no customers yet; never destroy real data automatically.
      let customers = null;
      const probe = ownerPool(DB_NAME);
      try {
        const t = await probe.query("SELECT to_regclass('app.customers') AS t");
        if (t.rows[0].t) {
          const c = await probe.query('SELECT count(*)::int AS n FROM app.customers');
          customers = c.rows[0].n;
        } else customers = 0;
      } catch { customers = null; } finally {
        await probe.end().catch(() => {});
      }
      if (customers === 0) {
        console.error(`database encoding is ${rows[0].enc}, recreating empty DB as UTF8`);
        await admin.query(
          'SELECT pg_terminate_backend(pid) FROM pg_stat_activity ' +
          'WHERE datname = $1 AND pid <> pg_backend_pid()', [DB_NAME]);
        await admin.query(`DROP DATABASE "${DB_NAME}"`);
        await createDb();
      } else {
        throw new Error(
          `database encoding is ${rows[0].enc}, not UTF8: Arabic text cannot ` +
          'be stored. Export the data, delete the database folder, and restart.');
      }
    }
  } finally {
    await admin.end().catch(() => {});
  }

  const owner = ownerPool(DB_NAME);
  try {
    // Apply migrations once, in order, tracked in app.settings.schema_version.
    const dbDir = app.isPackaged
      ? path.join(process.resourcesPath, 'db')
      : path.join(__dirname, '..', '..', 'db', 'postgres');
    const files = fs.readdirSync(dbDir).filter(f => f.endsWith('.sql')).sort();
    const { rows } = await owner.query(
      "SELECT to_regclass('app.settings') AS t").catch(() => ({ rows: [{ t: null }] }));
    let applied = 0;
    if (rows[0].t) {
      const v = await owner.query('SELECT schema_version FROM app.settings WHERE id=1');
      applied = v.rows[0]?.schema_version ?? 0;
    }
    for (const [i, file] of files.entries()) {
      if (i + 1 <= applied) continue;
      // Files carry their own BEGIN/COMMIT; bump the version right after
      // each file succeeds so a later failure resumes from here.
      // GREATEST: never lower it (files may bump it themselves too).
      await owner.query(fs.readFileSync(path.join(dbDir, file), 'utf8'));
      await owner.query(
        'UPDATE app.settings SET schema_version = GREATEST(schema_version, $1) WHERE id=1',
        [i + 1]).catch(err =>
        console.error(`schema_version bump after ${file} failed:`, err));
      applied = i + 1;
    }
    await owner.query(`ALTER ROLE garage_ui PASSWORD '${uiPassword.replace(/'/g, "''")}'`);
    // Dev demo seed parity with browser `npm run dev`: unpackaged only,
    // opt-in via GM_SEED_DEMO=1 (electron-dev.mjs sets it; =0 opts out),
    // and only into an empty database. Never in packaged/production.
    if (!app.isPackaged && process.env.GM_SEED_DEMO === '1') {
      try {
        const { rows: c } = await owner.query(
          'SELECT count(*)::int AS n FROM app.customers');
        if (c[0].n === 0) {
          await owner.query(fs.readFileSync(
            path.join(__dirname, 'dev-seed.sql'), 'utf8'));
          console.log('dev demo seed applied (GM_SEED_DEMO=1, empty DB)');
        }
      } catch (err) {
        // Seed failure must not block the window or mark the DB offline.
        console.error('dev demo seed failed, continuing without it:', err);
      }
    }
  } finally {
    await owner.end().catch(() => {});
  }

  pool = new Pool({
    host: '127.0.0.1', port: PORT, database: DB_NAME,
    user: 'garage_ui', password: uiPassword,
    options: PG_OPTIONS,
  });
  pool.on('error', err => {
    dbError = String(err?.message ?? err ?? 'database pool error');
    console.error('ui pool error:', err);
  });
  // Verification at startup: report, never silently fix or swallow.
  try {
    const check = await pool.query('SELECT * FROM api.verify_all()');
    if (check.rows.length) {
      console.error('verify_all found differences:', check.rows);
      dialog.showMessageBox({
        type: 'warning', title: 'KoniX Warshati — تحقق القاعدة',
        message: 'وجد فحص السلامة اختلافات:\n' +
          check.rows.map(r => `${r.check_name}: ${r.detail}`).join('\n'),
      }).catch(err => console.error('verify dialog failed:', err));
    }
  } catch (err) {
    dbError = String(err?.message ?? err ?? 'verify_all failed');
    console.error('verify_all startup check failed:', err);
  }
}

const VIEW_RE = /^[a-z_]+$/;
const FN_RE = /^[a-z_]+$/;

ipcMain.handle('garage:view', async (_e, name) => {
  if (!pool) throw new Error('GM_DB_OFFLINE: ' + (dbError || 'database not connected'));
  if (!VIEW_RE.test(name)) throw new Error('bad view name');
  const { rows } = await pool.query(`SELECT * FROM ui.${name}`);
  return rows;
});
ipcMain.handle('garage:call', async (_e, fn, args = []) => {
  if (!pool) throw new Error('GM_DB_OFFLINE: ' + (dbError || 'database not connected'));
  if (!FN_RE.test(fn)) throw new Error('bad function name');
  const placeholders = args.map((_, i) => `$${i + 1}`).join(',');
  // jsonb parameters (settings patch, purchase/sale/payment items) must go
  // as JSON text; arrays of plain strings stay native (uuid[] worker ids).
  const params = args.map(a =>
    (a !== null && typeof a === 'object' &&
     (!Array.isArray(a) || a.some(x => x !== null && typeof x === 'object')))
      ? JSON.stringify(a) : a);
  // verify_all is set-returning: return its rows, not a scalar.
  if (fn === 'verify_all') {
    const { rows } = await pool.query(`SELECT * FROM api.verify_all(${placeholders})`, params);
    return rows;
  }
  const { rows } = await pool.query(`SELECT api.${fn}(${placeholders}) AS result`, params);
  return rows[0]?.result ?? null;
});

// ---- backup: pg_dump is not shipped, dump app.* tables as INSERTs ----
function quoteIdent(name) {
  return '"' + String(name).replace(/"/g, '""') + '"';
}
function sqlLiteral(value) {
  if (value === null || value === undefined) return 'NULL';
  if (typeof value === 'boolean') return value ? 'TRUE' : 'FALSE';
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) throw new Error('cannot back up non-finite number');
    return String(value);
  }
  if (typeof value === 'bigint') return value.toString();
  if (Buffer.isBuffer(value)) return `'\\x${value.toString('hex')}'`;
  if (value instanceof Date) return `'${value.toISOString().replace(/'/g, "''")}'`;
  if (Array.isArray(value)) return `ARRAY[${value.map(sqlLiteral).join(',')}]`;
  if (typeof value === 'object') {
    return `'${JSON.stringify(value).replace(/'/g, "''")}'`;
  }
  // strings (incl. numeric/uuid/date/jsonb/array/bytea read as ::text):
  // single-quote doubled; standard_conforming_strings keeps backslashes literal.
  return `'${String(value).replace(/'/g, "''")}'`;
}

// One backup set = garage-<stamp>.sql + garage-<stamp>-photos/ beside it,
// so database and photos restore together. Concurrent callers (manual
// button + auto-backup on quit) share a single run.
function runBackup() {
  if (!backupPromise) {
    backupPromise = doBackup().finally(() => { backupPromise = null; });
  }
  return backupPromise;
}
async function doBackup() {
  if (!pool) throw new Error('GM_DB_OFFLINE: ' + (dbError || 'database not connected'));
  let dest = '';
  let keep = 14;
  try {
    const { rows } = await pool.query(
      'SELECT backup_destination, backup_keep FROM ui.settings');
    dest = typeof rows[0]?.backup_destination === 'string'
      ? rows[0].backup_destination.trim() : '';
    if (Number.isInteger(rows[0]?.backup_keep) && rows[0].backup_keep >= 1) {
      keep = rows[0].backup_keep;
    }
  } catch (err) {
    console.error('reading backup settings failed, using defaults:', err);
  }
  if (!dest) dest = path.join(app.getPath('documents'), 'GarageBackup');
  fs.mkdirSync(dest, { recursive: true });
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const file = path.join(dest, `garage-${stamp}.sql`);
  const photosDest = path.join(dest, `garage-${stamp}-photos`);

  const owner = ownerPool(DB_NAME);
  try {
    const lines = [
      '-- Garage Manager data backup (app schema tables only).',
      '-- Restore as superuser into a database where the migrations already ran,',
      `-- then copy the contents of garage-${stamp}-photos/ into the app`,
      '-- userData/photos folder so photo paths in the data resolve again.',
      'BEGIN;',
      'SET session_replication_role = replica;',
    ];
    const { rows: tables } = await owner.query(
      `SELECT table_name FROM information_schema.tables
       WHERE table_schema = 'app' AND table_type = 'BASE TABLE'
       ORDER BY table_name`);
    for (const { table_name: table } of tables) {
      const { rows: cols } = await owner.query(
        `SELECT column_name, is_identity, is_generated
         FROM information_schema.columns
         WHERE table_schema = 'app' AND table_name = $1
         ORDER BY ordinal_position`, [table]);
      // Generated columns cannot be inserted into; identity columns can,
      // with OVERRIDING SYSTEM VALUE.
      const usable = cols.filter(c => c.is_generated === 'NEVER');
      if (!usable.length) continue;
      const names = usable.map(c => c.column_name);
      // ::text keeps exact DB representation (dates, numeric, uuid, jsonb,
      // arrays, bytea hex) with no JS type-conversion surprises.
      const selectList = names.map(n => `${quoteIdent(n)}::text AS ${quoteIdent(n)}`).join(', ');
      const { rows } = await owner.query(
        `SELECT ${selectList} FROM app.${quoteIdent(table)}`);
      const overriding = usable.some(c => c.is_identity === 'YES')
        ? ' OVERRIDING SYSTEM VALUE' : '';
      const colList = names.map(quoteIdent).join(', ');
      for (let i = 0; i < rows.length; i += 500) {
        const values = rows.slice(i, i + 500)
          .map(r => `(${names.map(n => sqlLiteral(r[n])).join(', ')})`)
          .join(',\n');
        lines.push(
          `INSERT INTO app.${quoteIdent(table)} (${colList})${overriding} VALUES\n${values}\nON CONFLICT DO NOTHING;`);
      }
      for (const c of usable.filter(c => c.is_identity === 'YES')) {
        lines.push(
          `SELECT setval(pg_get_serial_sequence('app.${table}', '${c.column_name}'), ` +
          `COALESCE((SELECT MAX(${quoteIdent(c.column_name)}) FROM app.${quoteIdent(table)}), 1), true);`);
      }
    }
    lines.push('SET session_replication_role = origin;', 'COMMIT;', '');
    fs.writeFileSync(file, lines.join('\n'), 'utf8');
    // Photos live outside the DB (userData/photos): copy them into the
    // backup set, or a restore brings back records without their photos.
    fs.mkdirSync(photosDest, { recursive: true });
    if (fs.existsSync(photosDir())) {
      fs.cpSync(photosDir(), photosDest, { recursive: true });
    }
  } catch (err) {
    try { fs.unlinkSync(file); } catch { /* partial file may not exist */ }
    try { fs.rmSync(photosDest, { recursive: true, force: true }); } catch { /* ignore */ }
    throw err;
  } finally {
    await owner.end().catch(() => {});
  }

  // Rotate whole sets: keep the newest `keep` backups, deleting each old
  // SQL file together with its photos folder (orphan photo folders whose
  // SQL is already gone count as sets too).
  try {
    const entries = fs.readdirSync(dest);
    const stamps = new Map();
    for (const f of entries) {
      const m = f.match(/^(garage-.+?)(\.sql|-photos)$/);
      if (!m) continue;
      const stampName = m[1];
      const mtime = fs.statSync(path.join(dest, f)).mtimeMs;
      stamps.set(stampName, Math.max(stamps.get(stampName) ?? 0, mtime));
    }
    const sets = [...stamps.entries()]
      .map(([name, mtime]) => ({ name, mtime }))
      .sort((a, b) => b.mtime - a.mtime);
    for (const old of sets.slice(keep)) {
      fs.rmSync(path.join(dest, `${old.name}.sql`), { force: true });
      fs.rmSync(path.join(dest, `${old.name}-photos`),
        { recursive: true, force: true });
    }
  } catch (err) {
    console.error('backup rotation failed:', err);
  }
  return file;
}
ipcMain.handle('garage:backup', () => runBackup());

// ---- photos: stored under userData/photos, referenced by relative path ----
function photosDir() {
  return path.join(app.getPath('userData'), 'photos');
}
ipcMain.handle('garage:savePhoto', async (_e, name, data) => {
  const buf = Buffer.isBuffer(data) ? data
    : data instanceof ArrayBuffer ? Buffer.from(data)
    : ArrayBuffer.isView(data) ? Buffer.from(data.buffer, data.byteOffset, data.byteLength)
    : null;
  if (!buf || !buf.length) throw new Error('savePhoto: empty or invalid data');
  if (buf.length > PHOTO_MAX_BYTES) throw new Error('savePhoto: photo exceeds 25MB');
  let base = path.basename(String(name || 'photo')).replace(/[^\w.\-]+/g, '_');
  if (!base || base.startsWith('.')) base = `photo${base}`;
  base = base.slice(0, 100);
  const hash = crypto.createHash('sha256').update(buf).digest('hex').slice(0, 16);
  const fileName = `${hash}-${base}`;
  fs.mkdirSync(photosDir(), { recursive: true });
  fs.writeFileSync(path.join(photosDir(), fileName), buf);
  return `photos/${fileName}`;
});
const PHOTO_MIME = {
  '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.png': 'image/png',
  '.gif': 'image/gif', '.webp': 'image/webp', '.bmp': 'image/bmp',
  '.svg': 'image/svg+xml', '.avif': 'image/avif',
};
ipcMain.handle('garage:readPhoto', async (_e, relPath) => {
  if (typeof relPath !== 'string' || !relPath) return null;
  const dir = photosDir();
  const full = path.resolve(app.getPath('userData'), relPath);
  if (full !== dir && !full.startsWith(dir + path.sep)) return null;
  let data;
  try {
    data = fs.readFileSync(full);
  } catch {
    return null; // missing photo: UI shows placeholder
  }
  const mime = PHOTO_MIME[path.extname(full).toLowerCase()] || 'application/octet-stream';
  return `data:${mime};base64,${data.toString('base64')}`;
});

ipcMain.handle('garage:printPdf', async (e, title) => {
  const win = BrowserWindow.fromWebContents(e.sender) || mainWindow;
  let safe = String(title || 'garage').replace(/[\\/:*?"<>|]/g, '_').trim() || 'garage';
  if (!/\.pdf$/i.test(safe)) safe += '.pdf';
  const { canceled, filePath } = await dialog.showSaveDialog(win, {
    defaultPath: path.join(app.getPath('documents'), safe),
    filters: [{ name: 'PDF', extensions: ['pdf'] }],
  });
  if (canceled || !filePath) return null;
  const data = await e.sender.printToPDF({
    printBackground: true, pageSize: 'A4',
    preferCSSPageSize: true, margins: { marginType: 'none' },
  });
  fs.writeFileSync(filePath, data);
  return filePath;
});

async function createWindow() {
  // Match the forced-light browser UI regardless of OS dark mode.
  nativeTheme.themeSource = 'light';
  const win = new BrowserWindow({
    width: 1400, height: 900, autoHideMenuBar: true,
    backgroundColor: '#f8fafc',
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true, nodeIntegration: false, sandbox: true,
    },
  });
  mainWindow = win;
  // Browser preview is full-screen; a fixed 1400x900 window + Windows
  // scaling hits responsive breakpoints differently. Maximize + zoom 1.
  win.maximize();
  win.webContents.setZoomFactor(1);
  win.on('closed', () => { if (mainWindow === win) mainWindow = null; });
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', (event, url) => {
    const allowed = url.startsWith('file://') ||
      url.startsWith('http://localhost:5173') ||
      url.startsWith('http://127.0.0.1:5173');
    if (!allowed) event.preventDefault();
  });
  try {
    if (app.isPackaged) {
      await win.loadFile(path.join(__dirname, '..', 'dist', 'index.html'));
    } else {
      await win.loadURL(process.env.VITE_DEV_URL || 'http://localhost:5173');
    }
  } catch (err) {
    console.error('window load failed:', err);
  }
}

ipcMain.handle('garage:status', () => ({
  connected: !!pool && !dbError,
  error: dbError,
}));

function withTimeout(promise, ms) {
  return Promise.race([
    promise,
    new Promise(resolve => setTimeout(resolve, ms)),
  ]);
}
function shutdown() {
  if (!shutdownPromise) {
    shutdownPromise = (async () => {
      // Automatic backup on close (database + photos). Runs once: this
      // shutdown promise is shared by window-all-closed and before-quit.
      // Bounded by a timeout and failures only log, so closing the app
      // can never hang or be blocked by a backup problem.
      if (pool) {
        const backup = runBackup()
          .then(file => console.log('auto-backup on close:', file))
          .catch(err => console.error('auto-backup on close failed:', err));
        const done = await Promise.race([
          backup.then(() => true),
          new Promise(resolve => setTimeout(() => resolve(false), 15000)),
        ]);
        if (!done) console.error('auto-backup on close timed out after 15s, quitting anyway');
      }
      if (pool) {
        const p = pool;
        pool = null;
        await withTimeout(p.end().catch(() => {}), 3000);
      }
      if (pg) {
        const instance = pg;
        pg = null;
        try {
          await withTimeout(instance.stop(), 8000);
        } catch (err) {
          console.error('postgres stop failed:', err);
        }
      }
      shutdownDone = true;
    })();
  }
  return shutdownPromise;
}

if (!app.requestSingleInstanceLock()) {
  app.quit();
} else {
  app.on('second-instance', () => {
    if (mainWindow) {
      if (mainWindow.isMinimized()) mainWindow.restore();
      mainWindow.show();
      mainWindow.focus();
    }
  });
  app.whenReady().then(async () => {
    try {
      await startDatabase();
    } catch (err) {
      // Database down must not take the whole app down: open the interface
      // anyway; the renderer falls back to demo data and shows a banner.
      dbError = String(err?.message ?? err ?? 'database start failed');
      console.error('database start failed, opening UI offline:', err);
    } finally {
      await createWindow();
    }
  });
}
app.on('window-all-closed', async () => {
  await shutdown();
  app.quit();
});
app.on('before-quit', event => {
  if (shutdownDone) return;
  event.preventDefault();
  // Quit anyway even if postgres stop hangs.
  withTimeout(shutdown(), 30000).finally(() => app.quit());
});
