// electron:dev — start Vite, wait for it, then start Electron against it.
// Parity with `npm run dev`: Electron gets the demo seed by default
// (GM_SEED_DEMO=1); opt out with:  GM_SEED_DEMO=0 npm run electron:dev
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const appDir = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(import.meta.url);
const VITE_URL = 'http://localhost:5173';
const WAIT_TIMEOUT_MS = 30000;

let vite = null;
let electron = null;
let shuttingDown = false;

function kill(child) {
  if (child && !child.killed && child.exitCode === null) {
    try { child.kill(); } catch { /* already gone */ }
  }
}
function shutdown(code) {
  if (shuttingDown) return;
  shuttingDown = true;
  kill(electron);
  kill(vite);
  process.exit(code);
}
process.on('SIGINT', () => shutdown(130));
process.on('SIGTERM', () => shutdown(143));

async function waitForVite() {
  const deadline = Date.now() + WAIT_TIMEOUT_MS;
  while (Date.now() < deadline) {
    if (vite.exitCode !== null) {
      throw new Error(`Vite exited early (code ${vite.exitCode}) — is port 5173 already in use?`);
    }
    try {
      const res = await fetch(VITE_URL);
      if (res.ok || res.status === 404) return;
    } catch { /* not up yet */ }
    await new Promise(resolve => setTimeout(resolve, 300));
  }
  throw new Error(`Vite did not respond at ${VITE_URL} within ${WAIT_TIMEOUT_MS / 1000}s`);
}

vite = spawn(process.execPath,
  [path.join(appDir, 'node_modules', 'vite', 'bin', 'vite.js'),
   '--port', '5173', '--strictPort'],
  { cwd: appDir, stdio: 'inherit', env: process.env });
vite.on('exit', code => {
  if (!shuttingDown) {
    console.error(`[electron-dev] Vite exited (code ${code}), stopping Electron`);
    shutdown(code ?? 1);
  }
});

try {
  await waitForVite();
} catch (err) {
  console.error(`[electron-dev] ${err.message}`);
  shutdown(1);
}

const electronBin = require('electron'); // path to the Electron binary
electron = spawn(electronBin, ['.'], {
  cwd: appDir,
  stdio: 'inherit',
  env: {
    ...process.env,
    VITE_DEV_URL: VITE_URL,
    // Demo seed parity with browser `npm run dev`, unless explicitly set.
    GM_SEED_DEMO: process.env.GM_SEED_DEMO ?? '1',
  },
});
electron.on('exit', code => {
  console.log(`[electron-dev] Electron exited (code ${code}), stopping Vite`);
  shutdown(code ?? 1); // null = killed by signal, not a clean quit
});
electron.on('error', err => {
  console.error(`[electron-dev] failed to start Electron: ${err.message}`);
  shutdown(1);
});
