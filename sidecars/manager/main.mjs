/**
 * Antigravity Sidecar Backend for Cached RAM Build (`cached-ram-build/manager`).
 *
 * Serves the Auxiliary Side Pane Web UI via `sidecar_sdk` (`SidecarApp`),
 * exposes a dedicated `127.0.0.1:0` loopback IPC server (`POST /ipc/notify`)
 * authenticated by `DATA_DIR\runtime.json`, bridges High-IL AIM provisioning
 * over `elevated-exec` HTTP/SSE IPC, verifies process locks via batched Win32
 * FILETIME lookups, and manages RAMDisk lifecycle, caches, and project junctions.
 */

import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { execFile, spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { StringDecoder } from 'node:string_decoder';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const BOOT_ASSET_VERSION = Date.now().toString(36);
const MAX_STREAM_WAIT_MS = 15000;
const MAX_IPC_BODY_BYTES = 256 * 1024;
const VALID_IPC_EVENTS = new Set([
  'build-start',
  'build-end',
  'shell-start',
  'shell-end',
  'plugin-lock-change',
  'projects-change',
]);
const PLUGIN_NAME_RE = /^[A-Za-z0-9._-]+$/;
const PROJECT_KEY_SEG_RE = /^[A-Za-z0-9._-]+$/;
const DRIVE_LETTER_RE = /^[A-Za-z]$/;
const LABEL_RE = /^[A-Za-z0-9 _-]{1,32}$/;
const USER_SID_RE = /^S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*$/;
const RESERVED_WIN_NAMES = /^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i;
const RESERVED_RAMROOT_DIRS = /^(builds|cache|temp|plugins)$/i;
const DEFAULT_RUNNER_PATH = 'C:\\Program Files\\AgentElevation\\Invoke-ElevatedRunner.ps1';
const SOURCEFORGE_BEST_RELEASE_URL = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
const CCACHE_LATEST_RELEASE_URL = 'https://api.github.com/repos/ccache/ccache/releases/latest';

async function loadSidecarSdk() {
  try {
    return await import('sidecar_sdk');
  } catch (err) {
    if (err?.code !== 'ERR_MODULE_NOT_FOUND' && err?.code !== 'MODULE_NOT_FOUND') {
      throw err;
    }
    const fallbackPath = path.join(
      os.homedir(),
      '.gemini',
      'antigravity',
      'lib',
      'node_modules',
      'sidecar_sdk',
      'index.mjs'
    );
    return import(pathToFileURL(fallbackPath).href);
  }
}

function isEntrypoint() {
  if (!process.argv[1]) return false;
  try {
    const argPath = fs.realpathSync(process.argv[1]);
    const selfPath = fs.realpathSync(__filename);
    if (process.platform === 'win32') {
      return argPath.toLowerCase() === selfPath.toLowerCase();
    }
    return argPath === selfPath;
  } catch {
    return false;
  }
}

function getAppDataRoot(options = {}) {
  if (options.appDataDir && String(options.appDataDir).trim()) {
    return path.resolve(String(options.appDataDir).trim());
  }
  if (process.env.ANTIGRAVITY_APP_DATA_DIR && process.env.ANTIGRAVITY_APP_DATA_DIR.trim()) {
    return path.resolve(process.env.ANTIGRAVITY_APP_DATA_DIR.trim());
  }
  return path.join(os.homedir(), '.gemini', 'antigravity');
}

function resolveDataDir(options = {}) {
  if (options.dataDir && String(options.dataDir).trim()) {
    return path.resolve(String(options.dataDir).trim());
  }
  if (process.env.CACHED_RAM_BUILD_DATA_DIR && process.env.CACHED_RAM_BUILD_DATA_DIR.trim()) {
    return path.resolve(process.env.CACHED_RAM_BUILD_DATA_DIR.trim());
  }
  if (process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR && process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR.trim()) {
    return path.resolve(process.env.ANTIGRAVITY_EXECUTABLE_DATA_DIR.trim());
  }
  return path.join(getAppDataRoot(options), 'sidecar_data', 'cached-ram-build', 'manager', 'data');
}

function resolveElevatedDataDir(options = {}) {
  if (options.elevatedDataDir && String(options.elevatedDataDir).trim()) {
    return path.resolve(String(options.elevatedDataDir).trim());
  }
  const elevRoot = options.elevatedAppDataDir && String(options.elevatedAppDataDir).trim()
    ? path.resolve(String(options.elevatedAppDataDir).trim())
    : getAppDataRoot(options);
  return path.join(elevRoot, 'sidecar_data', 'elevated-exec', 'broker', 'data');
}

function resolveToolsDir(options = {}) {
  if (options.toolsDir && String(options.toolsDir).trim()) {
    return path.resolve(String(options.toolsDir).trim());
  }
  if (process.env.CACHED_RAM_BUILD_TOOLS_DIR && process.env.CACHED_RAM_BUILD_TOOLS_DIR.trim()) {
    return path.resolve(process.env.CACHED_RAM_BUILD_TOOLS_DIR.trim());
  }
  return path.resolve(__dirname, '..', '..', 'tools');
}

function stripBom(text) {
  return typeof text === 'string' && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

function readJsonSafe(filePath, fallback = null) {
  try {
    if (!fs.existsSync(filePath)) return fallback;
    const raw = stripBom(fs.readFileSync(filePath, 'utf8'));
    if (!raw.trim()) return fallback;
    return JSON.parse(raw);
  } catch {
    return fallback;
  }
}

export function ensureDirSync(dirPath) {
  try {
    if (fs.statSync(dirPath).isDirectory()) return;
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  fs.mkdirSync(dirPath, { recursive: true });
}

export function deleteDirectorySafe(targetPath) {
  if (targetPath == null) return false;
  const trimmed = String(targetPath).trim();
  const norm = trimmed.replace(/\//g, '\\');
  const normNoTrail = norm.replace(/\\+$/, '');
  const withoutDevicePrefix = normNoTrail.replace(/^\\\\[?.]\\(?:UNC\\)?/i, (m) => (/UNC\\$/i.test(m) ? '\\\\' : ''));
  const collapsed = withoutDevicePrefix ? path.win32.normalize(withoutDevicePrefix) : '';
  const resolved = collapsed ? path.win32.resolve(collapsed) : '';
  if (
    !trimmed ||
    /^[\\/]*\.{0,2}[\\/]*$/.test(norm) ||
    /^[\\/]*\.{0,2}[\\/]*$/.test(collapsed) ||
    /^\\\\[?.](?:\\UNC)?$/i.test(normNoTrail) ||
    /^\\\\[?.]\\Volume\{[^}]+\}$/i.test(normNoTrail) ||
    /^Volume\{[^}]+\}[\\/]*$/i.test(collapsed) ||
    /^[A-Za-z]:(?:\.{0,2}[\\/]*)$/.test(withoutDevicePrefix) ||
    /^[A-Za-z]:(?:\.{0,2}[\\/]*)$/.test(collapsed) ||
    /^[A-Za-z]:[\\/]*$/.test(resolved) ||
    /^\\\\[^\\]+(?:\\[^\\]+)?\\?$/.test(withoutDevicePrefix) ||
    /^\\\\[^\\]+(?:\\[^\\]+)?\\?$/.test(collapsed)
  ) {
    throw new Error(`Refusing to delete drive root or empty path: '${targetPath}'`);
  }

  let st;
  try {
    st = fs.lstatSync(trimmed);
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }

  // Never descend into NTFS junctions or symlinks — unlink only the reparse point.
  if (st.isSymbolicLink()) {
    try {
      fs.rmdirSync(trimmed);
      return true;
    } catch (err) {
      if (err?.code === 'ENOENT') return false;
      try {
        fs.unlinkSync(trimmed);
        return true;
      } catch (err2) {
        if (err2?.code === 'ENOENT') return false;
        if (err2?.code === 'EPERM' || err2?.code === 'EACCES') {
          try { fs.chmodSync(trimmed, 0o666); } catch {}
          try {
            fs.rmdirSync(trimmed);
            return true;
          } catch (err3) {
            if (err3?.code === 'ENOENT') return false;
            try {
              fs.unlinkSync(trimmed);
              return true;
            } catch (err4) {
              if (err4?.code === 'ENOENT') return false;
              throw err4;
            }
          }
        }
        throw err2;
      }
    }
  }

  if (!st.isDirectory()) {
    try {
      fs.unlinkSync(trimmed);
      return true;
    } catch (err) {
      if (err?.code === 'ENOENT') return false;
      if (err?.code === 'EPERM' || err?.code === 'EACCES') {
        try { fs.chmodSync(trimmed, 0o666); } catch {}
        try {
          fs.unlinkSync(trimmed);
          return true;
        } catch (err2) {
          if (err2?.code === 'ENOENT') return false;
          throw err2;
        }
      }
      throw err;
    }
  }

  let entries;
  try {
    entries = fs.readdirSync(trimmed, { withFileTypes: true });
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }

  for (const ent of entries) {
    deleteDirectorySafe(path.join(trimmed, ent.name));
  }

  try {
    fs.rmdirSync(trimmed);
    return true;
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    if (err?.code === 'EPERM' || err?.code === 'EACCES') {
      try { fs.chmodSync(trimmed, 0o777); } catch {}
      try {
        fs.rmdirSync(trimmed);
        return true;
      } catch (err2) {
        if (err2?.code === 'ENOENT') return false;
        throw err2;
      }
    }
    throw err;
  }
}

function writeAtomicUtf8(targetPath, content) {
  const dir = path.dirname(targetPath);
  ensureDirSync(dir);
  const tmpPath = `${targetPath}.tmp.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmpPath, content, 'utf8');
  let lastErr = null;
  for (let attempt = 1; attempt <= 6; attempt++) {
    try {
      fs.renameSync(tmpPath, targetPath);
      return;
    } catch (err) {
      lastErr = err;
      if (attempt < 6) {
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 20 * attempt);
      }
    }
  }
  try {
    fs.rmSync(tmpPath, { force: true });
  } catch {}
  throw lastErr;
}

function hardenDataDirAcls(dataDir) {
  return new Promise((resolve) => {
    if (process.platform !== 'win32') return resolve();
    execFile('whoami.exe', ['/user', '/fo', 'csv', '/nh'], { timeout: 1500, windowsHide: true }, (err, stdout) => {
      const match = !err && String(stdout || '').match(/"(S-1-[0-9-]+)"/);
      if (!match) return resolve();
      execFile(
        'icacls.exe',
        [
          dataDir,
          '/inheritance:r',
          '/grant:r',
          '*S-1-5-18:(OI)(CI)F',
          '*S-1-5-32-544:(OI)(CI)F',
          `*${match[1]}:(OI)(CI)F`,
        ],
        { timeout: 2500, windowsHide: true },
        () => resolve()
      );
    });
  });
}

function getAssetVersion(filename) {
  try {
    return Math.trunc(fs.statSync(path.join(__dirname, filename)).mtimeMs).toString(36);
  } catch {
    return BOOT_ASSET_VERSION;
  }
}

function createDefaultConfig() {
  return {
    schemaVersion: 1,
    state: 'dormant',
    ownershipMode: 'managed',
    pendingJob: null,
    volume: {
      driveLetter: null,
      sizeGB: 4,
      dynamic: true,
      blockSizeExp: 17,
      fileSystem: 'NTFS',
      label: 'RAMBUILD',
      defenderExclusion: true,
      aimVersion: null,
    },
    build: {
      rootSubfolder: '',
      ccacheEnabled: true,
      ccacheMaxSizeMB: 2048,
      ccachePath: '',
      vmWarmupEnabled: true,
      vmWarmupTriggerMB: 1024,
      vmWarmupTargetMB: 2048,
      lowSpaceWarnMB: 1024,
      generateManualReadme: true,
      extraDefaultBuildDirs: [],
    },
  };
}

function sanitizePositiveInt(val, fallback) {
  if (typeof val === 'boolean' || val === null || val === undefined || (typeof val === 'string' && !val.trim())) {
    return fallback;
  }
  const n = Number(val);
  if (!Number.isInteger(n)) return fallback;
  return n >= 1 ? n : fallback;
}

function sanitizeNonNegativeInt(val, fallback) {
  if (typeof val === 'boolean' || val === null || val === undefined || (typeof val === 'string' && !val.trim())) {
    return fallback;
  }
  const n = Number(val);
  if (!Number.isInteger(n)) return fallback;
  return n >= 0 ? n : fallback;
}

function normalizeConfig(raw) {
  const def = createDefaultConfig();
  if (!raw || typeof raw !== 'object') return def;
  const vol = raw.volume && typeof raw.volume === 'object' ? raw.volume : {};
  const bld = raw.build && typeof raw.build === 'object' ? raw.build : {};
  let pendingJob = null;
  if (raw.pendingJob && typeof raw.pendingJob === 'object') {
    pendingJob = {
      requestId: raw.pendingJob.requestId ?? null,
      action: raw.pendingJob.action ?? null,
      startedAt: raw.pendingJob.startedAt ?? null,
      targetDriveLetter: raw.pendingJob.targetDriveLetter ?? null,
    };
  }
  const driveLetter =
    typeof vol.driveLetter === 'string' && DRIVE_LETTER_RE.test(vol.driveLetter.trim())
      ? vol.driveLetter.trim().toUpperCase()
      : null;

  return {
    schemaVersion: 1,
    state: typeof raw.state === 'string' && raw.state.trim() ? raw.state.trim() : def.state,
    ownershipMode:
      raw.ownershipMode === 'adopted' || raw.ownershipMode === 'managed'
        ? raw.ownershipMode
        : def.ownershipMode,
    pendingJob,
    volume: {
      driveLetter,
      sizeGB: Number.isFinite(Number(vol.sizeGB)) ? Number(vol.sizeGB) : def.volume.sizeGB,
      dynamic: vol.dynamic !== undefined ? Boolean(vol.dynamic) : def.volume.dynamic,
      blockSizeExp: Number.isFinite(Number(vol.blockSizeExp)) ? Number(vol.blockSizeExp) : def.volume.blockSizeExp,
      fileSystem: typeof vol.fileSystem === 'string' && vol.fileSystem.trim() ? vol.fileSystem.trim() : 'NTFS',
      label: typeof vol.label === 'string' && vol.label.trim() ? vol.label.trim() : def.volume.label,
      defenderExclusion:
        vol.defenderExclusion !== undefined ? Boolean(vol.defenderExclusion) : def.volume.defenderExclusion,
      aimVersion: typeof vol.aimVersion === 'string' && vol.aimVersion.trim() ? vol.aimVersion.trim() : null,
    },
    build: {
      rootSubfolder: typeof bld.rootSubfolder === 'string' ? bld.rootSubfolder : def.build.rootSubfolder,
      ccacheEnabled: bld.ccacheEnabled !== undefined ? Boolean(bld.ccacheEnabled) : def.build.ccacheEnabled,
      ccacheMaxSizeMB: sanitizePositiveInt(bld.ccacheMaxSizeMB, def.build.ccacheMaxSizeMB),
      ccachePath: typeof bld.ccachePath === 'string' ? bld.ccachePath : def.build.ccachePath,
      vmWarmupEnabled: bld.vmWarmupEnabled !== undefined ? Boolean(bld.vmWarmupEnabled) : def.build.vmWarmupEnabled,
      vmWarmupTriggerMB: sanitizeNonNegativeInt(bld.vmWarmupTriggerMB, def.build.vmWarmupTriggerMB),
      vmWarmupTargetMB: sanitizeNonNegativeInt(bld.vmWarmupTargetMB, def.build.vmWarmupTargetMB),
      lowSpaceWarnMB: sanitizeNonNegativeInt(bld.lowSpaceWarnMB, def.build.lowSpaceWarnMB),
      generateManualReadme:
        bld.generateManualReadme !== undefined ? Boolean(bld.generateManualReadme) : def.build.generateManualReadme,
      extraDefaultBuildDirs: Array.isArray(bld.extraDefaultBuildDirs)
        ? bld.extraDefaultBuildDirs.map((d) => String(d).trim()).filter(Boolean)
        : [],
    },
  };
}

function normalizeProjectsStore(raw) {
  const projects = {};
  if (raw && typeof raw === 'object' && raw.projects) {
    if (Array.isArray(raw.projects)) {
      for (const item of raw.projects) {
        if (item && typeof item === 'object' && typeof item.projectKey === 'string' && item.projectKey.trim()) {
          projects[item.projectKey.trim()] = item;
        }
      }
    } else if (typeof raw.projects === 'object') {
      for (const [k, v] of Object.entries(raw.projects)) {
        if (v && typeof v === 'object') {
          projects[k] = { ...v, projectKey: v.projectKey || k };
        }
      }
    }
  }
  return { schemaVersion: 1, projects };
}

function badRequest(message) {
  const err = new Error(message);
  err.httpStatus = 400;
  return err;
}

function validateDriveLetter(letter) {
  const s = String(letter || '').trim().toUpperCase();
  if (!DRIVE_LETTER_RE.test(s) || s === 'C') {
    throw badRequest(`Invalid RAMDisk drive letter '${letter}'. Must be a single letter other than C.`);
  }
  return s;
}

function validateCcacheMaxSizeMB(rawValue, fallback) {
  if (rawValue === undefined) return fallback;
  const num =
    typeof rawValue === 'boolean' ||
    rawValue === null ||
    (typeof rawValue === 'string' && !rawValue.trim())
      ? NaN
      : Number(rawValue);
  if (!Number.isInteger(num) || num < 1) {
    throw badRequest('ccacheMaxSizeMB must be a positive integer >= 1.');
  }
  return num;
}

function validateNonNegativeInt(rawValue, fallback, fieldName) {
  if (rawValue === undefined) return fallback;
  const num =
    typeof rawValue === 'boolean' ||
    rawValue === null ||
    (typeof rawValue === 'string' && !rawValue.trim())
      ? NaN
      : Number(rawValue);
  if (!Number.isInteger(num) || num < 0) {
    throw badRequest(`${fieldName} must be a non-negative integer >= 0.`);
  }
  return num;
}

function validateLabel(label) {
  const s = String(label || '').trim();
  if (!LABEL_RE.test(s)) {
    throw badRequest('Volume label must be 1-32 characters matching [A-Za-z0-9 _-].');
  }
  return s;
}

function validateRootSubfolder(rootSubfolder) {
  if (rootSubfolder === null || rootSubfolder === undefined || rootSubfolder === '') {
    return '';
  }
  const raw = String(rootSubfolder);
  if (/\s/.test(raw)) {
    throw badRequest(`Invalid rootSubfolder '${raw}': whitespace is not allowed.`);
  }
  const norm = raw.replace(/\//g, '\\').replace(/^\\+|\\+$/g, '');
  if (!norm) {
    throw badRequest(`Invalid rootSubfolder '${raw}': cannot consist solely of path separators.`);
  }
  const segments = norm.split('\\');
  if (RESERVED_RAMROOT_DIRS.test(segments[0])) {
    throw badRequest(`Invalid rootSubfolder '${raw}': '${segments[0]}' is a reserved top-level RAMDisk folder name.`);
  }
  for (const seg of segments) {
    if (!seg || seg === '.' || seg === '..') {
      throw badRequest(`Invalid rootSubfolder '${raw}': empty, '.', or '..' segments are not allowed.`);
    }
    if (/[\x00-\x1F]/.test(seg) || /[<>:"|?*]/.test(seg) || seg.endsWith('.')) {
      throw badRequest(`Invalid rootSubfolder '${raw}': invalid Windows path characters.`);
    }
    const base = seg.split('.', 2)[0];
    if (RESERVED_WIN_NAMES.test(base)) {
      throw badRequest(`Invalid rootSubfolder '${raw}': Windows reserved device name '${seg}' is not allowed.`);
    }
  }
  return segments.join('\\');
}

function validatePluginName(name) {
  const s = String(name || '').trim();
  if (!s || s === '.' || s === '..' || !PLUGIN_NAME_RE.test(s)) {
    throw badRequest(`Invalid plugin name '${name}'. Must match ^[A-Za-z0-9._-]+$.`);
  }
  return s;
}

function validateProjectKey(rawKey) {
  const raw = String(rawKey || '').trim();
  if (!raw || raw.startsWith('\\') || raw.startsWith('/') || raw.endsWith('\\') || raw.endsWith('/') || raw.includes(':')) {
    throw badRequest('Invalid projectKey.');
  }
  const normalized = raw.replace(/\//g, '\\');
  const segs = normalized.split('\\');
  if (segs.length !== 2) {
    throw badRequest('Invalid projectKey.');
  }
  for (const seg of segs) {
    if (!seg || seg === '.' || seg === '..' || !PROJECT_KEY_SEG_RE.test(seg)) {
      throw badRequest('Invalid projectKey.');
    }
  }
  return `${segs[0]}\\${segs[1]}`;
}

function computeSuggestedRootSubfolder(driveLetter, mounted) {
  if (!mounted || !driveLetter) return '';
  const root = `${driveLetter}:\\`;
  try {
    if (fs.existsSync(path.join(root, 'builds')) || fs.existsSync(path.join(root, 'cache'))) {
      return '';
    }
    const entries = fs
      .readdirSync(root)
      .filter((n) => !/^(System Volume Information|\$RECYCLE\.BIN)$/i.test(n));
    return entries.length > 0 ? 'rambuild' : '';
  } catch {
    return '';
  }
}

function computeRamRoot(driveLetter, rootSubfolder = '') {
  const letter = validateDriveLetter(driveLetter);
  const sub = validateRootSubfolder(rootSubfolder);
  return sub ? `${letter}:\\${sub}` : `${letter}:\\`;
}

function syncCcacheConf(ramRoot, maxSizeMB) {
  const mb = Number.isFinite(Number(maxSizeMB)) && Number(maxSizeMB) > 0 ? Math.trunc(Number(maxSizeMB)) : 2048;
  const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
  ensureDirSync(ccacheDir);
  const confPath = path.join(ccacheDir, 'ccache.conf');
  const targetLine = `max_size = ${mb}Mi`;
  if (fs.existsSync(confPath)) {
    const lines = stripBom(fs.readFileSync(confPath, 'utf8')).split(/\r?\n/);
    const out = [];
    let replaced = false;
    for (const line of lines) {
      if (/^\s*max_size\s*=/.test(line)) {
        if (!replaced) {
          out.push(targetLine);
          replaced = true;
        }
      } else if (line !== '' || out.length > 0) {
        out.push(line);
      }
    }
    while (out.length > 0 && out[out.length - 1] === '') out.pop();
    if (!replaced) out.push(targetLine);
    writeAtomicUtf8(confPath, out.join('\n') + '\n');
  } else {
    writeAtomicUtf8(confPath, targetLine + '\n');
  }
  return confPath;
}

function ensureRamRootLayout(ramRoot, ccacheMaxSizeMB = 2048) {
  const dirs = [
    ramRoot,
    path.join(ramRoot, 'builds'),
    path.join(ramRoot, 'cache'),
    path.join(ramRoot, 'cache', 'ccache'),
    path.join(ramRoot, 'cache', 'sccache'),
    path.join(ramRoot, 'cache', 'go-build'),
    path.join(ramRoot, 'cache', 'deps'),
    path.join(ramRoot, 'cache', 'deps', 'pio-libdeps'),
    path.join(ramRoot, 'plugins'),
    path.join(ramRoot, 'temp'),
    path.join(ramRoot, 'temp', 'ccache'),
  ];
  for (const d of dirs) {
    try {
      const st = fs.lstatSync(d);
      if (st.isSymbolicLink()) {
        try {
          fs.statSync(d);
        } catch (statErr) {
          if (statErr?.code === 'ENOENT') {
            deleteDirectorySafe(d);
          } else {
            throw statErr;
          }
        }
      }
    } catch (lstatErr) {
      if (lstatErr?.code !== 'ENOENT') throw lstatErr;
    }
    ensureDirSync(d);
  }
  syncCcacheConf(ramRoot, ccacheMaxSizeMB);
}

function isPidAliveBasic(pid) {
  const num = Number(pid);
  if (!Number.isInteger(num) || num <= 0) return false;
  try {
    process.kill(num, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

function isSubPath(parentDir, childDir) {
  const p = path.resolve(parentDir).replace(/[\\/]+$/, '').toLowerCase();
  const c = path.resolve(childDir).replace(/[\\/]+$/, '').toLowerCase();
  return c === p || c.startsWith(p + path.sep);
}

function getDirBytesNoFollow(rootDir) {
  if (!rootDir || !fs.existsSync(rootDir)) return 0;
  let rootStat;
  try {
    rootStat = fs.lstatSync(rootDir);
  } catch {
    return 0;
  }
  if (rootStat.isSymbolicLink()) return 0;
  if (rootStat.isFile()) return rootStat.size;
  if (!rootStat.isDirectory()) return 0;

  let total = 0;
  const stack = [rootDir];
  while (stack.length > 0) {
    const cur = stack.pop();
    let entries;
    try {
      entries = fs.readdirSync(cur, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const ent of entries) {
      if (ent.isSymbolicLink()) continue;
      const full = path.join(cur, ent.name);
      try {
        const st = fs.lstatSync(full);
        if (st.isSymbolicLink()) continue;
        if (st.isFile()) total += st.size;
        else if (st.isDirectory()) stack.push(full);
      } catch {
        // Ignore transient build file vanishes
      }
    }
  }
  return total;
}

function getVolumeSpaceStats(driveRoot) {
  try {
    if (typeof fs.statfsSync === 'function') {
      const st = fs.statfsSync(driveRoot);
      const totalBytes = Number(st.bsize) * Number(st.blocks);
      const freeBytes = Number(st.bsize) * Number(st.bavail ?? st.bfree);
      return { totalBytes, freeBytes, usedBytes: Math.max(0, totalBytes - freeBytes) };
    }
  } catch {}
  return { totalBytes: 0, freeBytes: 0, usedBytes: 0 };
}

function parseZipEntries(zipBuffer) {
  if (!Buffer.isBuffer(zipBuffer) || zipBuffer.length < 22) {
    throw new Error('Archive is too small to be a valid ZIP file.');
  }
  if (zipBuffer[0] !== 0x50 || zipBuffer[1] !== 0x4b) {
    throw new Error('Archive does not start with ZIP PK magic bytes.');
  }
  // Find End of Central Directory (EOCD) signature 0x06054b50
  const minOffset = Math.max(0, zipBuffer.length - 65557);
  let eocdOffset = -1;
  for (let i = zipBuffer.length - 22; i >= minOffset; i--) {
    if (zipBuffer.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  if (eocdOffset < 0) {
    throw new Error('ZIP End of Central Directory signature not found.');
  }
  const cdEntries = zipBuffer.readUInt16LE(eocdOffset + 10);
  const cdSize = zipBuffer.readUInt32LE(eocdOffset + 12);
  const cdOffset = zipBuffer.readUInt32LE(eocdOffset + 16);
  if (cdOffset + cdSize > zipBuffer.length) {
    throw new Error('ZIP Central Directory exceeds buffer bounds.');
  }

  const entries = [];
  let cursor = cdOffset;
  for (let i = 0; i < cdEntries; i++) {
    if (cursor + 46 > zipBuffer.length || zipBuffer.readUInt32LE(cursor) !== 0x02014b50) {
      throw new Error('Corrupt ZIP Central Directory entry.');
    }
    const method = zipBuffer.readUInt16LE(cursor + 10);
    const compSize = zipBuffer.readUInt32LE(cursor + 20);
    const uncompSize = zipBuffer.readUInt32LE(cursor + 24);
    const nameLen = zipBuffer.readUInt16LE(cursor + 28);
    const extraLen = zipBuffer.readUInt16LE(cursor + 30);
    const commentLen = zipBuffer.readUInt16LE(cursor + 32);
    const localHeaderOffset = zipBuffer.readUInt32LE(cursor + 42);
    const rawName = zipBuffer.subarray(cursor + 46, cursor + 46 + nameLen).toString('utf8');

    // Strict ZipSlip validation
    if (
      rawName.includes('\0') ||
      rawName.startsWith('/') ||
      rawName.startsWith('\\') ||
      /^[A-Za-z]:/.test(rawName)
    ) {
      throw new Error(`Unsafe ZIP entry path rejected (rooted/drive): '${rawName}'`);
    }
    const parts = rawName.split(/[\\/]+/).filter(Boolean);
    if (parts.includes('..') || parts.includes('.')) {
      throw new Error(`Unsafe ZIP entry path rejected (traversal): '${rawName}'`);
    }

    entries.push({
      name: rawName,
      method,
      compSize,
      uncompSize,
      localHeaderOffset,
      isDir: rawName.endsWith('/') || rawName.endsWith('\\'),
    });
    cursor += 46 + nameLen + extraLen + commentLen;
  }
  return entries;
}

function extractZipEntryBuffer(zipBuffer, entry) {
  const off = entry.localHeaderOffset;
  if (off + 30 > zipBuffer.length || zipBuffer.readUInt32LE(off) !== 0x04034b50) {
    throw new Error(`Invalid ZIP local file header for '${entry.name}'.`);
  }
  const nameLen = zipBuffer.readUInt16LE(off + 26);
  const extraLen = zipBuffer.readUInt16LE(off + 28);
  const dataStart = off + 30 + nameLen + extraLen;
  const dataEnd = dataStart + entry.compSize;
  if (dataEnd > zipBuffer.length) {
    throw new Error(`ZIP entry '${entry.name}' compressed data exceeds archive bounds.`);
  }
  const compSlice = zipBuffer.subarray(dataStart, dataEnd);
  if (entry.method === 0) {
    return Buffer.from(compSlice);
  }
  if (entry.method === 8) {
    return zlib.inflateRawSync(compSlice);
  }
  throw new Error(`Unsupported ZIP compression method ${entry.method} for '${entry.name}'.`);
}

function extractLockMetadataFromFile(filePath, fileName) {
  let pid = 0;
  let startFileTimeUtc = null;
  let kind = 'build';
  let startedAt = null;
  let command = '';
  let plugin = null;
  let reason = '';
  let parsedOk = false;

  try {
    const rawText = stripBom(fs.readFileSync(filePath, 'utf8'));
    if (rawText.trim()) {
      // Preserve exact 64-bit decimal digits for startFileTimeUtc before JSON.parse
      const ftRegexMatch = rawText.match(/"startFileTimeUtc"\s*:\s*"?(\d+)"?/);
      const parsed = JSON.parse(rawText);
      if (parsed && typeof parsed === 'object') {
        const pVal = Number(parsed.pid);
        const ftVal = ftRegexMatch ? ftRegexMatch[1] : parsed.startFileTimeUtc != null ? String(parsed.startFileTimeUtc) : '';
        if (Number.isInteger(pVal) && pVal > 0 && /^\d+$/.test(ftVal)) {
          pid = pVal;
          startFileTimeUtc = ftVal;
          if (typeof parsed.kind === 'string' && parsed.kind.trim()) kind = parsed.kind.trim();
          if (typeof parsed.startedAt === 'string') startedAt = parsed.startedAt;
          if (typeof parsed.command === 'string') command = parsed.command;
          if (typeof parsed.plugin === 'string') plugin = parsed.plugin;
          if (typeof parsed.reason === 'string') reason = parsed.reason;
          parsedOk = true;
        }
      }
    }
  } catch {
    parsedOk = false;
  }

  if (!parsedOk) {
    const m = fileName.match(/^(\d+)-(\d+)\.json$/);
    if (!m) {
      return { parseable: false, filePath, fileName };
    }
    pid = Number(m[1]);
    startFileTimeUtc = m[2];
    if (!Number.isInteger(pid) || pid <= 0) {
      return { parseable: false, filePath, fileName };
    }
  }

  return {
    parseable: true,
    filePath,
    fileName,
    pid,
    startFileTimeUtc,
    kind,
    startedAt,
    command,
    plugin,
    reason,
  };
}

export async function startManager(options = {}) {
  const { SidecarApp, Response } = await loadSidecarSdk();

  const DATA_DIR = resolveDataDir(options);
  const ELEVATED_DATA_DIR = resolveElevatedDataDir(options);
  const TOOLS_DIR = resolveToolsDir(options);
  const RUNTIME_PATH = path.join(DATA_DIR, 'runtime.json');
  const CONFIG_PATH = path.join(DATA_DIR, 'config.json');
  const PROJECTS_PATH = path.join(DATA_DIR, 'projects.json');
  const DOWNLOADS_DIR = path.join(DATA_DIR, 'downloads');
  const BIN_DIR = path.join(DATA_DIR, 'bin');
  const LOGO_PATH = path.resolve(__dirname, '..', '..', 'assets', 'logo.svg');
  const fetchFn = options.fetchImpl || globalThis.fetch;

  ensureDirSync(DATA_DIR);
  const aclPromise = options.skipAclHardening ? Promise.resolve() : hardenDataDirAcls(DATA_DIR);

  function buildChildEnv(extra = {}) {
    const env = { ...process.env, ...extra };
    delete env.ANTIGRAVITY_EXECUTABLE_DATA_DIR;
    env.CACHED_RAM_BUILD_DATA_DIR = DATA_DIR;
    return env;
  }

  function runPowerShell(scriptText, { timeoutMs = 15000, extraEnv = {} } = {}) {
    return new Promise((resolve, reject) => {
      const encoded = Buffer.from(scriptText, 'utf16le').toString('base64');
      execFile(
        'powershell.exe',
        ['-NoProfile', '-NonInteractive', '-OutputFormat', 'Text', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encoded],
        {
          timeout: timeoutMs,
          windowsHide: true,
          maxBuffer: 8 * 1024 * 1024,
          env: buildChildEnv(extraEnv),
        },
        (err, stdout, stderr) => {
          const outText = String(stdout || '').trim();
          const errText = String(stderr || '').trim();
          if (err) {
            const diag = `exitCode=${err.code ?? 'null'} signal=${err.signal ?? 'null'} killed=${Boolean(err.killed)}`;
            const stdoutSnippet = outText ? `\nstdout: ${outText.slice(0, 500)}` : '';
            const stderrSnippet = errText ? `\nstderr: ${errText.slice(0, 1500)}` : '';
            return reject(new Error(`${err.message} [${diag}]${stderrSnippet}${stdoutSnippet}`));
          }
          resolve({ stdout: String(stdout || ''), stderr: String(stderr || '') });
        }
      );
    });
  }

  function runExe(filePath, args, { timeoutMs = 15000, extraEnv = {} } = {}) {
    return new Promise((resolve, reject) => {
      execFile(
        filePath,
        args,
        {
          timeout: timeoutMs,
          windowsHide: true,
          maxBuffer: 4 * 1024 * 1024,
          env: buildChildEnv(extraEnv),
        },
        (err, stdout, stderr) => {
          if (err) {
            return reject(new Error(`${err.message}${stderr ? `\n${stderr}` : ''}`));
          }
          resolve({ stdout: String(stdout || ''), stderr: String(stderr || '') });
        }
      );
    });
  }

  // Serialized mutex queues for config.json and projects.json
  let configQueue = Promise.resolve();
  let projectsQueue = Promise.resolve();

  function withConfigQueue(fn) {
    const next = configQueue.then(fn, fn);
    configQueue = next.catch(() => {});
    return next;
  }

  function withProjectsQueue(fn) {
    const next = projectsQueue.then(fn, fn);
    projectsQueue = next.catch(() => {});
    return next;
  }

  async function writeTextWithNamedMutex(mutexName, targetPath, content) {
    if (options.useInProcessMutexOnly || process.platform !== 'win32') {
      writeAtomicUtf8(targetPath, content);
      return;
    }
    const commonPs = path.join(TOOLS_DIR, '_RamBuildCommon.ps1');
    if (fs.existsSync(commonPs)) {
      const b64 = Buffer.from(content, 'utf8').toString('base64');
      const psEscPath = targetPath.replace(/'/g, "''");
      const psEscMutex = mutexName.replace(/'/g, "''");
      const psEscCommon = commonPs.replace(/'/g, "''");
      const script = `
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        . '${psEscCommon}'
        $text = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('${b64}'))
        Invoke-WithCrbMutex -MutexName '${psEscMutex}' -ScriptBlock {
          Write-TextFileAtomicUtf8NoBom -Path '${psEscPath}' -Content $text
        } | Out-Null
        exit 0
      `;
      await runPowerShell(script, { timeoutMs: 45000 });
      return;
    }
    writeAtomicUtf8(targetPath, content);
  }

  function readConfigSync() {
    return normalizeConfig(readJsonSafe(CONFIG_PATH, null));
  }

  async function writeConfigSafe(cfg) {
    const normalized = normalizeConfig(cfg);
    return withConfigQueue(async () => {
      await writeTextWithNamedMutex('Local\\Crb-ConfigJson', CONFIG_PATH, JSON.stringify(normalized, null, 2) + '\n');
      return normalized;
    });
  }

  function readProjectsSync() {
    return normalizeProjectsStore(readJsonSafe(PROJECTS_PATH, null));
  }

  async function writeProjectsSafe(store) {
    const normalized = normalizeProjectsStore(store);
    return withProjectsQueue(async () => {
      await writeTextWithNamedMutex('Local\\Crb-ProjectsJson', PROJECTS_PATH, JSON.stringify(normalized, null, 2) + '\n');
      return normalized;
    });
  }

  async function removeProjectsKeysSafe(keysToDelete = [], { pruneMissingSources = false } = {}) {
    const uniqueKeys = [...new Set((keysToDelete || []).filter((k) => typeof k === 'string' && k.length > 0))];
    return withProjectsQueue(async () => {
      const commonPs = path.join(TOOLS_DIR, '_RamBuildCommon.ps1');
      if (options.useInProcessMutexOnly || process.platform !== 'win32' || !fs.existsSync(commonPs)) {
        const fresh = readProjectsSync();
        let changed = false;
        for (const k of uniqueKeys) {
          if (Object.prototype.hasOwnProperty.call(fresh.projects, k)) {
            delete fresh.projects[k];
            changed = true;
          }
        }
        if (pruneMissingSources) {
          for (const [k, v] of Object.entries(fresh.projects)) {
            if (!v?.sourcePath || !fs.existsSync(v.sourcePath)) {
              delete fresh.projects[k];
              changed = true;
            }
          }
        }
        if (changed || !fs.existsSync(PROJECTS_PATH)) {
          writeAtomicUtf8(PROJECTS_PATH, JSON.stringify(fresh, null, 2) + '\n');
        }
        return fresh;
      }

      const keysB64 = Buffer.from(JSON.stringify(uniqueKeys), 'utf8').toString('base64');
      const psEscCommon = commonPs.replace(/'/g, "''");
      const psEscPath = PROJECTS_PATH.replace(/'/g, "''");
      const pruneFlag = pruneMissingSources ? '$true' : '$false';
      const script = `
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        . '${psEscCommon}'
        $keysJson = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('${keysB64}'))
        $keysToRemove = @($keysJson | ConvertFrom-Json)
        $pruneMissing = ${pruneFlag}
        Invoke-WithCrbMutex -MutexName 'Local\\Crb-ProjectsJson' -ScriptBlock {
          $store = Read-CrbProjectsUnlocked
          $changed = $false
          foreach ($k in $keysToRemove) {
            if (-not [string]::IsNullOrWhiteSpace([string]$k) -and $store.projects.Contains([string]$k)) {
              $store.projects.Remove([string]$k)
              $changed = $true
            }
          }
          if ($pruneMissing) {
            $toDrop = New-Object System.Collections.Generic.List[string]
            foreach ($k in @($store.projects.Keys)) {
              $v = $store.projects[$k]
              $sp = Get-CrbJsonPropertyValue $v 'sourcePath' ''
              if ([string]::IsNullOrWhiteSpace([string]$sp) -or (-not [System.IO.Directory]::Exists([string]$sp))) {
                $toDrop.Add([string]$k)
              }
            }
            foreach ($dk in $toDrop) {
              $store.projects.Remove($dk)
              $changed = $true
            }
          }
          if ($changed -or (-not [System.IO.File]::Exists('${psEscPath}'))) {
            $json = $store | ConvertTo-Json -Depth 10
            Write-TextFileAtomicUtf8NoBom -Path '${psEscPath}' -Content ($json + "\`n")
          }
        } | Out-Null
        exit 0
      `;
      await runPowerShell(script, { timeoutMs: 45000 });
      return readProjectsSync();
    });
  }

  async function resolveProcessStartTimesBatch(pids) {
    const uniquePids = [...new Set(pids.map((p) => Number(p)).filter((p) => Number.isInteger(p) && p > 0))];
    if (uniquePids.length === 0) return new Map();

    if (typeof options.resolveProcessStartTimes === 'function') {
      const res = await options.resolveProcessStartTimes(uniquePids);
      if (res instanceof Map) return res;
      const m = new Map();
      if (res && typeof res === 'object') {
        for (const [k, v] of Object.entries(res)) {
          if (v != null) m.set(Number(k), String(v));
        }
      }
      return m;
    }

    const psList = uniquePids.join(',');
    const script = `
      $ErrorActionPreference = 'SilentlyContinue'
      $ProgressPreference = 'SilentlyContinue'
      $out = @{}
      foreach ($pidVal in @(${psList})) {
        try {
          $p = [System.Diagnostics.Process]::GetProcessById([int]$pidVal)
          if ($p -and (-not $p.HasExited)) {
            $out[[string]$pidVal] = $p.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
          }
        } catch {}
      }
      $out | ConvertTo-Json -Compress
      exit 0
    `;
    const { stdout } = await runPowerShell(script, { timeoutMs: 25000 });
    const parsed = JSON.parse(stripBom(stdout).trim() || '{}');
    const result = new Map();
    if (parsed && typeof parsed === 'object') {
      for (const [k, v] of Object.entries(parsed)) {
        if (typeof v === 'string' && /^\d+$/.test(v)) {
          result.set(Number(k), v);
        }
      }
    }
    return result;
  }

  async function scanLocks(ramRoot) {
    const buildLockFiles = [];
    const pluginLockFiles = [];

    if (ramRoot && fs.existsSync(ramRoot)) {
      const buildsDir = path.join(ramRoot, 'builds');
      if (fs.existsSync(buildsDir)) {
        let lvl1 = [];
        try {
          lvl1 = fs.readdirSync(buildsDir, { withFileTypes: true });
        } catch {}
        for (const d1 of lvl1) {
          if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
          const p1 = path.join(buildsDir, d1.name);
          let lvl2 = [];
          try {
            lvl2 = fs.readdirSync(p1, { withFileTypes: true });
          } catch {}
          for (const d2 of lvl2) {
            if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
            const projectKey = `${d1.name}\\${d2.name}`;
            const locksDir = path.join(p1, d2.name, '.build-locks');
            if (!fs.existsSync(locksDir)) continue;
            let files = [];
            try {
              files = fs.readdirSync(locksDir, { withFileTypes: true });
            } catch {}
            for (const f of files) {
              if (!f.isFile() || !f.name.endsWith('.json') || f.name.includes('.tmp.')) continue;
              const info = extractLockMetadataFromFile(path.join(locksDir, f.name), f.name);
              buildLockFiles.push({ ...info, projectKey, scope: 'build' });
            }
          }
        }
      }

      const pluginsDir = path.join(ramRoot, 'plugins');
      if (fs.existsSync(pluginsDir)) {
        let pDirs = [];
        try {
          pDirs = fs.readdirSync(pluginsDir, { withFileTypes: true });
        } catch {}
        for (const pd of pDirs) {
          if (!pd.isDirectory() || pd.isSymbolicLink() || !PLUGIN_NAME_RE.test(pd.name)) continue;
          const locksDir = path.join(pluginsDir, pd.name, '.locks');
          if (!fs.existsSync(locksDir)) continue;
          let files = [];
          try {
            files = fs.readdirSync(locksDir, { withFileTypes: true });
          } catch {}
          for (const f of files) {
            if (!f.isFile() || !f.name.endsWith('.json') || f.name.includes('.tmp.')) continue;
            const info = extractLockMetadataFromFile(path.join(locksDir, f.name), f.name);
            pluginLockFiles.push({ ...info, pluginName: pd.name, scope: 'plugin' });
          }
        }
      }
    }

    const allFiles = [...buildLockFiles, ...pluginLockFiles];
    const buildLocksByKey = new Map();
    const pluginLocksByName = new Map();
    const allLiveLocks = [];

    if (allFiles.length === 0) {
      return { buildLocksByKey, pluginLocksByName, allLiveLocks };
    }

    // Pre-filter candidate PIDs via cheap process.kill(pid, 0) before spawning PS
    const candidatePids = [];
    const aliveCandidates = [];
    for (const item of allFiles) {
      if (!item.parseable) continue; // NEVER auto-prune unparseable files
      if (!isPidAliveBasic(item.pid)) {
        try {
          fs.rmSync(item.filePath, { force: true });
        } catch {}
        continue;
      }
      candidatePids.push(item.pid);
      aliveCandidates.push(item);
    }

    if (aliveCandidates.length === 0) {
      return { buildLocksByKey, pluginLocksByName, allLiveLocks };
    }

    const startTimes = await resolveProcessStartTimesBatch(candidatePids);
    for (const item of aliveCandidates) {
      const actualFt = startTimes.get(item.pid);
      if (actualFt && actualFt === item.startFileTimeUtc) {
        allLiveLocks.push(item);
        if (item.scope === 'build') {
          if (!buildLocksByKey.has(item.projectKey)) buildLocksByKey.set(item.projectKey, []);
          buildLocksByKey.get(item.projectKey).push(item);
        } else {
          if (!pluginLocksByName.has(item.pluginName)) pluginLocksByName.set(item.pluginName, []);
          pluginLocksByName.get(item.pluginName).push(item);
        }
      } else {
        try {
          fs.rmSync(item.filePath, { force: true });
        } catch {}
      }
    }

    return { buildLocksByKey, pluginLocksByName, allLiveLocks };
  }

  async function detectSystemEnvironment() {
    if (typeof options.probeSystem === 'function') {
      return options.probeSystem();
    }
    if (process.platform !== 'win32') {
      return {
        aimToolkit: { installed: false, version: null, rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: ['R'],
        recommendedDriveLetter: 'R',
        recommendedSizeGB: 4,
        maxStaticSizeGB: 4,
      };
    }

    const script = `
      $ErrorActionPreference = 'SilentlyContinue'
      $ProgressPreference = 'SilentlyContinue'
      Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrbDriveProbe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, StringBuilder lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue

      # 1. AIM Toolkit install detection
      $aimReg = Get-ItemProperty 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\AIM-tk' -ErrorAction SilentlyContinue
      $aimDir = 'C:\\Program Files\\AIM Toolkit'
      $aimBinsOk = (Test-Path (Join-Path $aimDir 'aim_ll.exe')) -and (Test-Path (Join-Path $aimDir 'RamDiskUI.exe')) -and (Test-Path (Join-Path $aimDir 'RamDyn.exe'))
      $aimVersion = if ($aimReg -and $aimReg.DisplayVersion) { [string]$aimReg.DisplayVersion } else { $null }
      $phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
      $pfro = (Get-ItemProperty 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
      $rebootPending = $false
      if ($pfro) {
        foreach ($line in @($pfro)) {
          if ([string]$line -match 'phdskmnt|AIM Toolkit') { $rebootPending = $true }
        }
      }

      # 2. HKLM:\\SOFTWARE\\AIM-tk unprefixed + <Letter>_* registry inspection
      $aimTkKey = Get-Item 'HKLM:\\SOFTWARE\\AIM-tk' -ErrorAction SilentlyContinue
      $aimTkProps = if ($aimTkKey) { Get-ItemProperty 'HKLM:\\SOFTWARE\\AIM-tk' -ErrorAction SilentlyContinue } else { $null }
      $regDisks = @{}
      $usedAimLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

      if ($aimTkProps) {
        $unprefLetter = $null
        if ($null -ne $aimTkProps.WantedDrive) {
          try {
            $wd = [int]$aimTkProps.WantedDrive
            if ($wd -ge 65 -and $wd -le 90) { $unprefLetter = [string][char]$wd }
          } catch {}
        }
        if (-not $unprefLetter -and $aimTkProps.RDMountPoint) {
          if ([string]$aimTkProps.RDMountPoint -match '^([A-Za-z]):') { $unprefLetter = $Matches[1].ToUpperInvariant() }
        }
        if ($unprefLetter) {
          [void]$usedAimLetters.Add($unprefLetter)
          $rawSize = if ($null -ne $aimTkProps.DriveSize) { [int64]$aimTkProps.DriveSize } else { 4 }
          $unit = if ($null -ne $aimTkProps.Unit) { [int]$aimTkProps.Unit } else { 2 }
          $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
          $regDisks[$unprefLetter] = @{
            driveLetter = $unprefLetter
            sizeGB = $sizeGB
            dynamic = if ($null -ne $aimTkProps.Dynamic) { ([int]$aimTkProps.Dynamic) -ne 0 } else { $true }
            blockSizeExp = if ($null -ne $aimTkProps.BlockSize) { [int]$aimTkProps.BlockSize } else { 17 }
            label = if ($aimTkProps.Label) { [string]$aimTkProps.Label } else { 'RAMBUILD' }
            mountedFlag = if ($null -ne $aimTkProps.RDMountCurrent) { ([int]$aimTkProps.RDMountCurrent) -ne 0 } else { $false }
            source = 'unprefixed'
          }
        }

        foreach ($prop in $aimTkProps.PSObject.Properties) {
          if ($prop.Name -match '^([A-Za-z])_DriveSize$') {
            $ltr = $Matches[1].ToUpperInvariant()
            [void]$usedAimLetters.Add($ltr)
            $getP = { param($suffix, $def) $n = ($ltr + '_' + $suffix); $p = $aimTkProps.PSObject.Properties[$n]; if ($p) { $p.Value } else { $def } }
            $rawSize = [int64](& $getP 'DriveSize' 4)
            $unit = [int](& $getP 'Unit' 2)
            $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
            $regDisks[$ltr] = @{
              driveLetter = $ltr
              sizeGB = $sizeGB
              dynamic = ([int](& $getP 'Dynamic' 1)) -ne 0
              blockSizeExp = [int](& $getP 'BlockSize' 17)
              label = [string](& $getP 'Label' 'RAMBUILD')
              mountedFlag = $true
              source = 'prefixed'
            }
          }
        }
      }

      # 3. CIM Win32_DiskDrive *VEN_ARSENAL*PROD_VIRTUAL* -> Partition -> LogicalDisk
      $mountedByLetter = @{}
      $cimDisks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceID -like '*VEN_ARSENAL*PROD_VIRTUAL*' })
      foreach ($dd in $cimDisks) {
        $parts = @(Get-CimAssociatedInstance -InputObject $dd -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
        foreach ($pt in $parts) {
          $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
          foreach ($ld in $lds) {
            if ($ld.DeviceID -match '^([A-Za-z]):$') {
              $ltr = $Matches[1].ToUpperInvariant()
              [void]$usedAimLetters.Add($ltr)
              $mountedByLetter[$ltr] = @{
                driveLetter = $ltr
                volumeName = [string]$ld.VolumeName
                totalBytes = [int64]$ld.Size
                freeBytes = [int64]$ld.FreeSpace
                fileSystem = [string]$ld.FileSystem
                diskSizeBytes = [int64]$dd.Size
                model = [string]$dd.Model
              }
            }
          }
        }
      }

      $allLetters = @($regDisks.Keys) + @($mountedByLetter.Keys) | Select-Object -Unique
      $aimDisks = @()
      foreach ($ltr in $allLetters) {
        $regInfo = $regDisks[$ltr]
        $mntInfo = $mountedByLetter[$ltr]
        $totalBytes = if ($mntInfo) { [int64]$mntInfo.totalBytes } elseif ($regInfo) { [int64]$regInfo.sizeGB * 1GB } else { 0 }
        $freeBytes = if ($mntInfo) { [int64]$mntInfo.freeBytes } else { 0 }
        $label = if ($mntInfo -and $mntInfo.volumeName) { $mntInfo.volumeName } elseif ($regInfo) { $regInfo.label } else { 'RAMBUILD' }
        $aimDisks += [ordered]@{
          driveLetter = $ltr
          mounted = ($null -ne $mntInfo)
          totalBytes = $totalBytes
          freeBytes = $freeBytes
          sizeGB = if ($regInfo) { [int]$regInfo.sizeGB } elseif ($totalBytes -gt 0) { [math]::Max(1, [int][math]::Round($totalBytes / 1GB)) } else { 4 }
          dynamic = if ($regInfo) { [bool]$regInfo.dynamic } else { $true }
          blockSizeExp = if ($regInfo) { [int]$regInfo.blockSizeExp } else { 17 }
          label = $label
          fileSystem = if ($mntInfo -and $mntInfo.fileSystem) { $mntInfo.fileSystem } else { 'NTFS' }
          registrySource = if ($regInfo) { $regInfo.source } else { 'cim-only' }
        }
      }

      # 4. Free drive letters (R..Z, M..Q)
      $occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
      foreach ($ld in [System.Environment]::GetLogicalDrives()) {
        if ($ld -match '^([A-Za-z]):') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
      }
      foreach ($ltr in $usedAimLetters) { [void]$occupied.Add($ltr) }
      $netKey = Get-ChildItem 'HKCU:\\Network' -ErrorAction SilentlyContinue
      foreach ($nk in @($netKey)) {
        $nName = [string]$nk.PSChildName
        if ($nName -match '^([A-Za-z])$') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
      }
      $sb = New-Object System.Text.StringBuilder 512
      foreach ($ch in ([char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ')) {
        $dev = ($ch + ':')
        if ([CrbDriveProbe]::QueryDosDeviceW($dev, $sb, 512) -gt 0) {
          [void]$occupied.Add([string]$ch)
        }
      }
      $freeLetters = @()
      foreach ($cand in @('R','S','T','U','V','W','X','Y','Z','M','N','O','P','Q')) {
        if (-not $occupied.Contains($cand)) { $freeLetters += $cand }
      }

      # 5. Defender & Memory sizing
      $winDef = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
      $mpCmd = Get-Command 'Add-MpPreference' -ErrorAction SilentlyContinue
      $defenderAvailable = ($null -ne $winDef) -and ($null -ne $mpCmd)

      $osCim = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
      $freeVirtGB = if ($osCim -and $osCim.FreeVirtualMemory) { [math]::Floor(([int64]$osCim.FreeVirtualMemory * 1024) / 1GB) } else { 8 }
      $totalVisGB = if ($osCim -and $osCim.TotalVisibleMemorySize) { [math]::Round(([int64]$osCim.TotalVisibleMemorySize * 1024) / 1GB, 1) } else { 8 }
      $recDynamicGB = [math]::Min(8, [math]::Max(4, [int][math]::Floor($totalVisGB / 2)))
      $maxStaticGB = [math]::Max(1, [int][math]::Floor($freeVirtGB * 0.75))

      [ordered]@{
        aimToolkit = [ordered]@{
          installed = $aimBinsOk
          version = $aimVersion
          phdskmntStatus = if ($phdskSvc) { [string]$phdskSvc.Status } else { 'Missing' }
          rebootPending = $rebootPending
        }
        aimDisks = @($aimDisks)
        defenderAvailable = $defenderAvailable
        freeDriveLetters = @($freeLetters)
        recommendedDriveLetter = if ($freeLetters.Count -gt 0) { $freeLetters[0] } else { 'R' }
        recommendedSizeGB = $recDynamicGB
        maxStaticSizeGB = $maxStaticGB
        totalVisibleMemoryGB = $totalVisGB
      } | ConvertTo-Json -Depth 6 -Compress
      exit 0
    `;

    const { stdout } = await runPowerShell(script, { timeoutMs: 25000 });
    return JSON.parse(stripBom(stdout).trim());
  }

  function detectElevatedExecPrereq() {
    const runnerPath = process.env.ELEVATED_EXEC_RUNNER_PATH || DEFAULT_RUNNER_PATH;
    const elevRtPath = path.join(ELEVATED_DATA_DIR, 'runtime.json');
    const runnerExists = fs.existsSync(runnerPath);
    const rt = readJsonSafe(elevRtPath, null);
    const rtPid = Number(rt?.pid || 0);
    const rtPort = Number(rt?.port || 0);
    const rtToken = typeof rt?.token === 'string' ? rt.token.trim() : '';
    const brokerAlive = rtPort >= 1 && rtPort <= 65535 && rtToken.length > 0 && isPidAliveBasic(rtPid);

    let status = 'not_installed';
    let remediation =
      'Install and enable Antigravity-ElevatedExecution (elevated-exec), then run its installer to set up Invoke-ElevatedRunner.ps1.';
    if (brokerAlive && runnerExists) {
      status = 'ready';
      remediation = '';
    } else if (!runnerExists && brokerAlive) {
      status = 'runner_not_installed';
      remediation = `High-IL runner '${runnerPath}' is missing. Open the Elevated Execution side panel and install the runner.`;
    } else if (runnerExists && !brokerAlive) {
      status = 'sidecar_stopped';
      remediation = 'Elevated Execution sidecar broker is not running. Open the Elevated Execution side panel to start it.';
    }

    return {
      status,
      ready: status === 'ready',
      port: brokerAlive ? rtPort : null,
      token: brokerAlive ? rtToken : null,
      runnerPath,
      runnerExists,
      remediation,
    };
  }

  async function detectCcacheInfo(config) {
    const candidates = [];
    if (config?.build?.ccachePath && String(config.build.ccachePath).trim()) {
      candidates.push({ path: String(config.build.ccachePath).trim(), source: 'config' });
    }
    const scoopExe = path.join(os.homedir(), 'scoop', 'apps', 'ccache', 'current', 'ccache.exe');
    candidates.push({ path: scoopExe, source: 'scoop' });
    candidates.push({ path: path.join(BIN_DIR, 'ccache.exe'), source: 'portable' });

    let resolved = null;
    for (const c of candidates) {
      if (fs.existsSync(c.path)) {
        resolved = c;
        break;
      }
    }
    if (!resolved && process.platform === 'win32') {
      try {
        const { stdout } = await runExe('where.exe', ['ccache.exe'], { timeoutMs: 3000 });
        const firstLine = stdout
          .split(/\r?\n/)
          .map((l) => l.trim())
          .find((l) => l && fs.existsSync(l));
        if (firstLine) resolved = { path: firstLine, source: 'path' };
      } catch {}
    }

    if (!resolved) {
      const res = { installed: false, path: null, version: null, source: null };
      cachedCcacheInfo = res;
      cachedCcachePathKey = String(config?.build?.ccachePath || '');
      return res;
    }

    let version = null;
    try {
      const { stdout } = await runExe(resolved.path, ['--version'], { timeoutMs: 3000 });
      const m = stdout.match(/ccache version\s+([^\s\r\n]+)/i);
      if (m) version = m[1];
    } catch {}

    const res = {
      installed: true,
      path: resolved.path,
      version,
      source: resolved.source,
    };
    cachedCcacheInfo = res;
    cachedCcachePathKey = String(config?.build?.ccachePath || '');
    return res;
  }

  async function getCcacheStats(ccacheExe, ramRoot) {
    if (!ccacheExe || !ramRoot || !fs.existsSync(ccacheExe)) {
      return { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
    }
    const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
    if (!fs.existsSync(ccacheDir)) {
      return { available: true, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
    }

    try {
      const { stdout } = await runExe(ccacheExe, ['--print-stats'], {
        timeoutMs: 4000,
        extraEnv: { CCACHE_DIR: ccacheDir },
      });
      const map = new Map();
      for (const line of stdout.split(/\r?\n/)) {
        const parts = line.split('\t');
        if (parts.length >= 2) {
          map.set(parts[0].trim(), Number(parts[1].trim()));
        }
      }
      const direct = Number(map.get('direct_cache_hit') || 0);
      const pre = Number(map.get('preprocessed_cache_hit') || 0);
      const misses = Number(map.get('cache_miss') || 0);
      const kib = Number(map.get('cache_size_kibibyte') || 0);
      const maxKib = map.has('max_cache_size_kibibyte') ? Number(map.get('max_cache_size_kibibyte')) : null;
      const hits = direct + pre;
      const totalLookups = hits + misses;
      const hitRate = totalLookups > 0 ? Math.round((hits / totalLookups) * 1000) / 10 : null;
      return {
        available: true,
        cacheSizeMB: Math.round((kib / 1024) * 10) / 10,
        maxSizeMB: maxKib != null ? Math.round((maxKib / 1024) * 10) / 10 : null,
        hits,
        misses,
        totalLookups,
        hitRate,
      };
    } catch {
      try {
        const { stdout } = await runExe(ccacheExe, ['-s'], {
          timeoutMs: 4000,
          extraEnv: { CCACHE_DIR: ccacheDir },
        });
        const hitsMatch = stdout.match(/Hits:\s+(\d+)/i);
        const missesMatch = stdout.match(/Misses:\s+(\d+)/i);
        const hits = hitsMatch ? Number(hitsMatch[1]) : 0;
        const misses = missesMatch ? Number(missesMatch[1]) : 0;
        const totalLookups = hits + misses;
        const hitRate = totalLookups > 0 ? Math.round((hits / totalLookups) * 1000) / 10 : null;
        return {
          available: true,
          cacheSizeMB: Math.round((getDirBytesNoFollow(ccacheDir) / (1024 * 1024)) * 10) / 10,
          maxSizeMB: null,
          hits,
          misses,
          totalLookups,
          hitRate,
        };
      } catch {
        return { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
      }
    }
  }

  // Runtime state & long-poll cursor
  let stateSeq = 1;
  const streamWaiters = new Set();
  let cachedSystemProbe = null;
  let cachedCcacheInfo = null;
  let cachedCcachePathKey = null;
  let cachedAimLatest = null;
  let aimCheckPromise = null;
  let lastAimFailureAt = 0;
  let backgroundRefreshPromise = null;
  let closed = false;
  let cachedScan = {
    ramRoot: null,
    driveRoot: null,
    mounted: false,
    writable: false,
    totalBytes: 0,
    freeBytes: 0,
    usedBytes: 0,
    buildsBytes: 0,
    cachesBytes: 0,
    compilerCacheBytes: 0,
    pioLibdepsBytes: 0,
    tempBytes: 0,
    pluginsBytes: 0,
    otherBytes: 0,
    builds: [],
    plugins: [],
    orphanCount: 0,
    ccacheStats: null,
    scannedAt: null,
  };
  let activeUiJob = null; // { action, phase, message, logs: [], elevatedState, startedAt, error }
  let lastErrorBanner = null;
  let rebootRequiredWhileMounted = false;
  let actionInFlight = null;

  function bumpSeq() {
    stateSeq += 1;
    for (const waiter of streamWaiters) {
      clearTimeout(waiter.timer);
      waiter.resolve(true);
    }
    streamWaiters.clear();
    return stateSeq;
  }

  function setJobProgress(patch) {
    if (!activeUiJob) {
      activeUiJob = {
        action: patch.action || 'job',
        phase: patch.phase || '',
        message: patch.message || '',
        logs: [],
        elevatedState: null,
        startedAt: new Date().toISOString(),
        error: null,
      };
    }
    Object.assign(activeUiJob, patch);
    if (patch.logLine) {
      activeUiJob.logs.push(patch.logLine);
      if (activeUiJob.logs.length > 200) activeUiJob.logs.shift();
      delete activeUiJob.logLine;
    }
    bumpSeq();
  }

  async function checkAimLatestRelease({ allowNetwork = true } = {}) {
    if (cachedAimLatest && Date.now() - cachedAimLatest.checkedAt < 10 * 60 * 1000) {
      return cachedAimLatest;
    }
    if (!allowNetwork) {
      if (
        !closed &&
        !aimCheckPromise &&
        typeof fetchFn === 'function' &&
        (!lastAimFailureAt || Date.now() - lastAimFailureAt >= 60 * 1000)
      ) {
        checkAimLatestRelease({ allowNetwork: true })
          .then((res) => {
            if (res && !closed) bumpSeq();
          })
          .catch(() => {});
      }
      return cachedAimLatest;
    }
    if (typeof fetchFn !== 'function') return cachedAimLatest;
    if (aimCheckPromise) return aimCheckPromise;

    aimCheckPromise = (async () => {
      try {
        const init = {
          headers: { Accept: 'application/json', 'User-Agent': 'cached-ram-build/1.0' },
        };
        if (typeof AbortSignal?.timeout === 'function') {
          init.signal = AbortSignal.timeout(3500);
        }
        const resp = await fetchFn(SOURCEFORGE_BEST_RELEASE_URL, init);
        if (!resp.ok) {
          lastAimFailureAt = Date.now();
          return cachedAimLatest;
        }
        const json = await resp.json();
        const rel = json?.platform_releases?.windows || json?.release;
        if (!rel?.filename) {
          lastAimFailureAt = Date.now();
          return cachedAimLatest;
        }
        const verMatch = String(rel.filename).match(/(\d{8})/);
        cachedAimLatest = {
          checkedAt: Date.now(),
          filename: String(rel.filename),
          version: verMatch ? verMatch[1] : null,
          sha256: typeof rel.sha256sum === 'string' ? rel.sha256sum.toLowerCase() : null,
          bytes: Number.isFinite(Number(rel.bytes)) ? Number(rel.bytes) : null,
          url: rel.url ? String(rel.url).replace(/^http:\/\//i, 'https://') : null,
        };
        return cachedAimLatest;
      } catch {
        lastAimFailureAt = Date.now();
        return cachedAimLatest;
      } finally {
        aimCheckPromise = null;
      }
    })();
    return aimCheckPromise;
  }

  function isVolumeWritable(targetDir) {
    if (!targetDir || !fs.existsSync(targetDir)) return false;
    const probe = path.join(targetDir, `.crb-probe-${process.pid}-${Date.now()}`);
    try {
      fs.writeFileSync(probe, '');
      fs.rmSync(probe, { force: true });
      return true;
    } catch {
      return false;
    }
  }

  async function discoverAndScanRamDisk(config, ccacheInfo, { skipProbe = false } = {}) {
    if (!skipProbe || !cachedSystemProbe) {
      try {
        cachedSystemProbe = await detectSystemEnvironment();
      } catch {}
    }

    const driveLetter = config.volume.driveLetter;
    let ramRoot = null;
    let driveRoot = null;
    if (driveLetter) {
      driveRoot = `${driveLetter}:\\`;
      try {
        ramRoot = computeRamRoot(driveLetter, config.build.rootSubfolder);
      } catch {
        ramRoot = driveRoot;
      }
    }

    const mounted = Boolean(driveRoot && fs.existsSync(driveRoot));
    if (!mounted) {
      rebootRequiredWhileMounted = false;
    }
    const writable = mounted && (fs.existsSync(ramRoot) ? isVolumeWritable(ramRoot) : isVolumeWritable(driveRoot));
    const rebootPending = Boolean(cachedSystemProbe?.aimToolkit?.rebootPending);

    // Reconcile active vs unmounted / reboot_required transitions cleanly
    if (config.state === 'active' && !mounted) {
      config.state = 'unmounted';
      await writeConfigSafe(config);
    } else if (
      (config.state === 'unmounted' ||
        (config.state === 'reboot_required' && !rebootPending && !rebootRequiredWhileMounted)) &&
      mounted &&
      writable &&
      !config.pendingJob
    ) {
      config.state = 'active';
      await writeConfigSafe(config);
    }

    if (!mounted || !ramRoot || !fs.existsSync(ramRoot)) {
      cachedScan = {
        ramRoot,
        driveRoot,
        mounted,
        writable,
        totalBytes: 0,
        freeBytes: 0,
        usedBytes: 0,
        buildsBytes: 0,
        cachesBytes: 0,
        compilerCacheBytes: 0,
        pioLibdepsBytes: 0,
        tempBytes: 0,
        pluginsBytes: 0,
        otherBytes: 0,
        builds: [],
        plugins: [],
        orphanCount: 0,
        ccacheStats: null,
        scannedAt: new Date().toISOString(),
      };
      return cachedScan;
    }

    const volSpace = getVolumeSpaceStats(driveRoot);
    const { buildLocksByKey, pluginLocksByName } = await scanLocks(ramRoot);
    const projectsStore = readProjectsSync();

    // Scan <RamRoot>\builds\*\*\ and union with projects.json
    const buildsMap = new Map();
    const buildsDir = path.join(ramRoot, 'builds');
    let buildsBytes = 0;

    if (fs.existsSync(buildsDir)) {
      let lvl1 = [];
      try {
        lvl1 = fs.readdirSync(buildsDir, { withFileTypes: true });
      } catch {}
      for (const d1 of lvl1) {
        if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
        const p1 = path.join(buildsDir, d1.name);
        let lvl2 = [];
        try {
          lvl2 = fs.readdirSync(p1, { withFileTypes: true });
        } catch {}
        for (const d2 of lvl2) {
          if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
          const projectKey = `${d1.name}\\${d2.name}`;
          const ramBuildRoot = path.join(p1, d2.name);
          const bytes = getDirBytesNoFollow(ramBuildRoot);
          buildsBytes += bytes;

          const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
          const stored = projectsStore.projects[projectKey] || null;
          const sourcePath = meta?.sourcePath || stored?.sourcePath || '';
          const locks = buildLocksByKey.get(projectKey) || [];
          const hasBuildLock = locks.some((l) => l.kind === 'build');
          const hasShellLock = locks.some((l) => l.kind === 'shell');
          const isOrphan = !sourcePath || !fs.existsSync(sourcePath);

          buildsMap.set(projectKey, {
            projectKey,
            name: meta?.name || stored?.name || d2.name,
            worktreeId: meta?.worktreeId ?? stored?.worktreeId ?? (d1.name === '_projects' ? null : d2.name),
            kind: meta?.kind || stored?.kind || (d1.name === '_projects' ? 'folder' : 'git-worktree'),
            stack: meta?.stack || stored?.stack || 'Generic',
            sourcePath,
            ramBuildRoot,
            bytes,
            lastBuildAt: meta?.lastBuildAt || stored?.lastSeenAt || null,
            isOrphan,
            locks: locks.map((l) => ({
              pid: l.pid,
              startFileTimeUtc: l.startFileTimeUtc,
              kind: l.kind,
              startedAt: l.startedAt,
              command: l.command,
            })),
            hasBuildLock,
            hasShellLock,
            locked: locks.length > 0,
          });
        }
      }
    }

    const builds = [...buildsMap.values()].sort((a, b) => {
      if (b.bytes !== a.bytes) return b.bytes - a.bytes;
      return String(b.lastBuildAt || '').localeCompare(String(a.lastBuildAt || ''));
    });
    const orphanCount = builds.filter((b) => b.isOrphan).length;

    // Caches & temp (never follow junctions)
    const ccacheBytes = getDirBytesNoFollow(path.join(ramRoot, 'cache', 'ccache'));
    const sccacheBytes = getDirBytesNoFollow(path.join(ramRoot, 'cache', 'sccache'));
    const goBuildBytes = getDirBytesNoFollow(path.join(ramRoot, 'cache', 'go-build'));
    const pioLibdepsBytes = getDirBytesNoFollow(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps'));
    const tempBytes = getDirBytesNoFollow(path.join(ramRoot, 'temp'));
    const compilerCacheBytes = ccacheBytes + sccacheBytes + goBuildBytes;
    const cachesBytes = compilerCacheBytes + pioLibdepsBytes + tempBytes;

    // Plugins (<RamRoot>\plugins\<pluginName>\)
    const pluginsDir = path.join(ramRoot, 'plugins');
    const plugins = [];
    let pluginsBytes = 0;
    if (fs.existsSync(pluginsDir)) {
      let pEntries = [];
      try {
        pEntries = fs.readdirSync(pluginsDir, { withFileTypes: true });
      } catch {}
      for (const pe of pEntries) {
        if (!pe.isDirectory() || pe.isSymbolicLink() || !PLUGIN_NAME_RE.test(pe.name)) continue;
        const pRoot = path.join(pluginsDir, pe.name);
        const bytes = getDirBytesNoFollow(pRoot);
        pluginsBytes += bytes;
        const locks = pluginLocksByName.get(pe.name) || [];
        plugins.push({
          pluginName: pe.name,
          path: pRoot,
          bytes,
          locked: locks.length > 0,
          locks: locks.map((l) => ({
            pid: l.pid,
            startFileTimeUtc: l.startFileTimeUtc,
            kind: l.kind,
            reason: l.reason,
            startedAt: l.startedAt,
          })),
        });
      }
      plugins.sort((a, b) => b.bytes - a.bytes || a.pluginName.localeCompare(b.pluginName));
    }

    const otherBytes = Math.max(0, volSpace.usedBytes - buildsBytes - cachesBytes - pluginsBytes);
    const ccacheStats = config.build.ccacheEnabled
      ? await getCcacheStats(ccacheInfo?.path, ramRoot)
      : { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };

    cachedScan = {
      ramRoot,
      driveRoot,
      mounted,
      writable,
      totalBytes: volSpace.totalBytes,
      freeBytes: volSpace.freeBytes,
      usedBytes: volSpace.usedBytes,
      buildsBytes,
      cachesBytes,
      compilerCacheBytes,
      pioLibdepsBytes,
      tempBytes,
      pluginsBytes,
      otherBytes,
      builds,
      plugins,
      orphanCount,
      ccacheStats,
      scannedAt: new Date().toISOString(),
    };
    return cachedScan;
  }

  function assembleStateSnapshot({ config, elevatedExec, ccacheInfo, aimLatest }) {
    const sys = cachedSystemProbe || {
      aimToolkit: { installed: false, version: null, rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      recommendedSizeGB: 4,
      maxStaticSizeGB: 4,
    };

    const installedVer = sys.aimToolkit?.version || config.volume.aimVersion || null;
    const aimUpdateAvailable = Boolean(
      sys.aimToolkit?.installed && aimLatest?.version && installedVer && aimLatest.version > installedVer
    );

    const detectedAimDisks = (sys.aimDisks || []).map((d) => ({
      ...d,
      suggestedRootSubfolder:
        typeof d.suggestedRootSubfolder === 'string'
          ? d.suggestedRootSubfolder
          : computeSuggestedRootSubfolder(d.driveLetter, d.mounted),
    }));

    const activeDriveUpper = config.volume.driveLetter ? config.volume.driveLetter.toUpperCase() : null;
    const otherAimDisks = detectedAimDisks.filter(
      (d) => !activeDriveUpper || String(d.driveLetter).toUpperCase() !== activeDriveUpper
    );

    return {
      seq: stateSeq,
      config,
      prerequisites: {
        elevatedExec,
        aimToolkit: {
          ...sys.aimToolkit,
          installedVersion: installedVer,
          latestVersion: aimLatest?.version || null,
          updateAvailable: aimUpdateAvailable,
        },
        ccache: ccacheInfo,
        defenderAvailable: Boolean(sys.defenderAvailable),
      },
      detectedAimDisks,
      otherAimDisksCount: otherAimDisks.length,
      freeDriveLetters: sys.freeDriveLetters || ['R'],
      recommendedDriveLetter: sys.recommendedDriveLetter || 'R',
      recommendedSizeGB: sys.recommendedSizeGB || 4,
      maxStaticSizeGB: sys.maxStaticSizeGB || 8,
      totalVisibleMemoryGB: sys.totalVisibleMemoryGB || 8,
      scan: cachedScan,
      activeJob: activeUiJob,
      lastError: lastErrorBanner,
    };
  }

  function buildCachedStateSnapshotSync() {
    if (!cachedSystemProbe) return null;
    const config = readConfigSync();
    const elevatedExec = detectElevatedExecPrereq();
    const ccacheInfo = cachedCcacheInfo || { installed: false, path: null, version: null, source: null };
    return assembleStateSnapshot({
      config,
      elevatedExec,
      ccacheInfo,
      aimLatest: cachedAimLatest,
    });
  }

  function scheduleBackgroundRefresh() {
    if (closed || backgroundRefreshPromise) return backgroundRefreshPromise;
    backgroundRefreshPromise = buildStateSnapshot({ refreshScan: true, refreshProbe: true, allowNetwork: false })
      .then((snap) => {
        if (!closed) bumpSeq();
        return snap;
      })
      .catch(() => null)
      .finally(() => {
        backgroundRefreshPromise = null;
      });
    return backgroundRefreshPromise;
  }

  async function buildStateSnapshot({ refreshScan = false, refreshProbe = false, allowNetwork = true } = {}) {
    const config = readConfigSync();
    const elevatedExec = detectElevatedExecPrereq();
    const ccachePathKey = String(config?.build?.ccachePath || '');
    const ccacheInfo =
      !refreshScan && !refreshProbe && cachedCcacheInfo && cachedCcachePathKey === ccachePathKey
        ? cachedCcacheInfo
        : await detectCcacheInfo(config);
    if (refreshScan || !cachedSystemProbe) {
      await discoverAndScanRamDisk(config, ccacheInfo, { skipProbe: !refreshProbe && Boolean(cachedSystemProbe) });
    }
    const aimLatest = await checkAimLatestRelease({ allowNetwork });
    return assembleStateSnapshot({ config, elevatedExec, ccacheInfo, aimLatest });
  }

  async function runAdoptionDiscovery(ramRoot) {
    const buildsDir = path.join(ramRoot, 'builds');
    if (!fs.existsSync(buildsDir)) return 0;
    const store = readProjectsSync();
    let discovered = 0;

    let lvl1 = [];
    try {
      lvl1 = fs.readdirSync(buildsDir, { withFileTypes: true });
    } catch {}

    for (const d1 of lvl1) {
      if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
      const p1 = path.join(buildsDir, d1.name);
      let lvl2 = [];
      try {
        lvl2 = fs.readdirSync(p1, { withFileTypes: true });
      } catch {}

      for (const d2 of lvl2) {
        if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
        const projectKey = `${d1.name}\\${d2.name}`;
        if (store.projects[projectKey]) continue;

        const ramBuildRoot = path.join(p1, d2.name);
        const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
        if (meta && typeof meta === 'object') {
          store.projects[projectKey] = {
            projectKey,
            kind: meta.kind || (d1.name === '_projects' ? 'folder' : 'git-worktree'),
            name: meta.name || d2.name,
            worktreeId: meta.worktreeId ?? (d1.name === '_projects' ? null : d2.name),
            sourcePath: meta.sourcePath || '',
            ramRoot,
            historicalRamRoots: [],
            junctionedDirs: [],
            stack: meta.stack || 'Generic',
            lastSeenAt: meta.lastBuildAt || new Date().toISOString(),
          };
          discovered++;
        } else {
          // Legacy R:\builds\<repo>\<wtId> without .rambuild-meta.json
          let guessedSource = '';
          const candidateCentral = path.join(os.homedir(), 'Documents', 'GitHub', d1.name, '.git', 'worktrees', d2.name, 'gitdir');
          if (d1.name !== '_projects' && fs.existsSync(candidateCentral)) {
            try {
              const gitFile = stripBom(fs.readFileSync(candidateCentral, 'utf8')).trim().replace(/\//g, '\\');
              if (gitFile) guessedSource = path.dirname(gitFile);
            } catch {}
          }
          store.projects[projectKey] = {
            projectKey,
            kind: d1.name === '_projects' ? 'folder' : 'git-worktree',
            name: d1.name === '_projects' ? d2.name : d1.name,
            worktreeId: d1.name === '_projects' ? null : d2.name,
            sourcePath: guessedSource,
            ramRoot,
            historicalRamRoots: [],
            junctionedDirs: [],
            stack: fs.existsSync(path.join(ramBuildRoot, '.pio')) ? 'PlatformIO' : 'Generic',
            lastSeenAt: new Date().toISOString(),
          };
          discovered++;
        }
      }
    }

    if (discovered > 0) {
      await writeProjectsSafe(store);
    }
    return discovered;
  }

  async function runPsProjectJunctionHelper(mode, argsObj) {
    const commonPs = path.join(TOOLS_DIR, '_RamBuildCommon.ps1');
    if (!fs.existsSync(commonPs)) return;
    const esc = (s) => String(s || '').replace(/'/g, "''");

    if (mode === 'remove-project-junctions') {
      const { sourcePath, ramRoot, historicalRamRoots = [], junctionedDirs = [] } = argsObj;
      if (!sourcePath || !fs.existsSync(sourcePath)) return;
      const histArr = historicalRamRoots.map((r) => `'${esc(r)}'`).join(',');
      const dirArr = junctionedDirs.map((d) => `'${esc(d)}'`).join(',');
      const script = `
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        . '${esc(commonPs)}'
        $src = '${esc(sourcePath)}'
        $ram = '${esc(ramRoot)}'
        $hist = @(${histArr})
        $dirs = @(${dirArr})
        $ctx = Get-ProjectRamContext -Path $src
        Remove-ProjectBuildJunctions -ProjectRoot $src -RamDiskRoot $ram -AdditionalRamRoots $hist -CandidateRelDirs $dirs -ProjectContext $ctx | Out-Null
        Remove-ProjectManualBuildReadme -ProjectRoot $src | Out-Null
        exit 0
      `;
      await runPowerShell(script, { timeoutMs: 45000 });
    } else if (mode === 'relink-all') {
      const { oldRamRoot, newRamRoot, generateManualReadme } = argsObj;
      const store = readProjectsSync();
      const entries = Object.values(store.projects).filter((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
      if (entries.length === 0) return;

      const entriesJsonB64 = Buffer.from(JSON.stringify(entries), 'utf8').toString('base64');
      const script = `
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        . '${esc(commonPs)}'
        $entries = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('${entriesJsonB64}')) | ConvertFrom-Json
        $oldRam = '${esc(oldRamRoot)}'
        $newRam = '${esc(newRamRoot)}'
        $genReadme = $${generateManualReadme ? 'true' : 'false'}
        foreach ($ent in @($entries)) {
          $src = [string]$ent.sourcePath
          if (-not [System.IO.Directory]::Exists($src)) { continue }
          try {
            $ctx = Get-ProjectRamContext -Path $src
            $known = @($ent.junctionedDirs)
            $res = Relink-ProjectJunctions -ProjectContext $ctx -OldRamRoot $oldRam -NewRamRoot $newRam -KnownDirs $known
            $dirs = if (@($res.RelinkedDirs).Count -gt 0) { @($res.RelinkedDirs) } else { $known }
            Upsert-CrbProjectEntry -ProjectContext $ctx -RamRoot $newRam -JunctionedDirs $dirs -Stack ([string]$ent.stack) | Out-Null
            if ($genReadme -and $ctx.IsGit -and @($dirs).Count -gt 0) {
              Write-ProjectManualBuildReadme -ProjectContext $ctx -RedirectedDirs $dirs -RamDiskRoot $newRam -RamDiskAvailable $true -PluginToolsDir '${esc(TOOLS_DIR)}' | Out-Null
            }
          } catch {
            [Console]::Error.WriteLine("[relink-all] Warning: failed relinking '$src': $($_.Exception.Message)")
          }
        }
        exit 0
      `;
      const relinkRes = await runPowerShell(script, { timeoutMs: 45000 });
      if (relinkRes.stderr && relinkRes.stderr.trim()) {
        console.warn(`[relink-all] ${relinkRes.stderr.trim()}`);
      }
    } else if (mode === 'clean-dangling-libdeps') {
      const { ramRoot } = argsObj;
      const buildsDir = path.join(ramRoot, 'builds');
      if (!fs.existsSync(buildsDir)) return;
      const script = `
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        . '${esc(commonPs)}'
        $buildsDir = '${esc(buildsDir)}'
        foreach ($d1 in (Get-ChildItem -LiteralPath $buildsDir -Directory -ErrorAction SilentlyContinue)) {
          foreach ($d2 in (Get-ChildItem -LiteralPath $d1.FullName -Directory -ErrorAction SilentlyContinue)) {
            Remove-DanglingPioLibDepsJunctions -RamBuildRoot $d2.FullName | Out-Null
          }
        }
        exit 0
      `;
      await runPowerShell(script, { timeoutMs: 45000 });
    }
  }

  async function acquireAimInstaller(localInstallerPath) {
    ensureDirSync(DOWNLOADS_DIR);
    if (localInstallerPath && String(localInstallerPath).trim()) {
      const p = String(localInstallerPath).trim();
      if (p.startsWith('\\\\')) {
        throw new Error('UNC network paths are rejected for offline AIM installers.');
      }
      if (!fs.existsSync(p)) {
        throw new Error(`Local AIM installer not found: ${p}`);
      }
      const st = fs.lstatSync(p);
      if (st.isSymbolicLink() || !st.isFile()) {
        throw new Error('Local AIM installer must be a regular local file (not a symlink/junction).');
      }
      const buf = fs.readFileSync(p);
      const lower = p.toLowerCase();
      if (lower.endsWith('.cab')) {
        if (buf.length < 4 || buf.toString('ascii', 0, 4) !== 'MSCF') {
          throw new Error('Local .cab file does not contain valid MSCF header.');
        }
      } else if (lower.endsWith('.zip')) {
        const entries = parseZipEntries(buf);
        const hasCab = entries.some((e) => path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'files.cab');
        if (!hasCab) {
          throw new Error('Local .zip installer does not contain files.cab.');
        }
      } else {
        throw new Error('Local AIM installer must be a .zip (containing files.cab) or .cab file.');
      }
      const sha256 = crypto.createHash('sha256').update(buf).digest('hex');
      return { installerPath: path.resolve(p), sha256, version: null };
    }

    if (typeof fetchFn !== 'function') {
      throw new Error('HTTP fetch implementation unavailable for SourceForge AIM Toolkit download.');
    }

    setJobProgress({ phase: 'downloading-aim', message: '2. Resolving latest AIM Toolkit release from SourceForge…', logLine: 'Fetching best_release.json…' });
    const metaResp = await fetchFn(SOURCEFORGE_BEST_RELEASE_URL, {
      headers: { Accept: 'application/json', 'User-Agent': 'curl/8.0' },
    });
    if (!metaResp.ok) {
      throw new Error(`Failed to fetch SourceForge release metadata (HTTP ${metaResp.status}).`);
    }
    const metaJson = await metaResp.json();
    const rel = metaJson?.platform_releases?.windows || metaJson?.release;
    if (!rel?.filename || !rel?.sha256sum) {
      throw new Error('SourceForge best_release.json did not return filename and sha256sum.');
    }

    const expectedSha = String(rel.sha256sum).trim().toLowerCase();
    const expectedBytes = Number.isFinite(Number(rel.bytes)) ? Number(rel.bytes) : null;
    const downloadUrl = rel.url
      ? String(rel.url).replace(/^http:\/\//i, 'https://')
      : `https://downloads.sourceforge.net/project/aim-toolkit${String(rel.filename).startsWith('/') ? '' : '/'}${rel.filename}`;

    setJobProgress({
      phase: 'downloading-aim',
      message: `2. Downloading AIM Toolkit (${path.posix.basename(rel.filename)})…`,
      logLine: `Downloading ${downloadUrl}…`,
    });

    const dlResp = await fetchFn(downloadUrl, {
      headers: { 'User-Agent': 'curl/8.0' },
      redirect: 'follow',
    });
    if (!dlResp.ok) {
      throw new Error(`AIM Toolkit download failed (HTTP ${dlResp.status}).`);
    }

    const chunks = [];
    let received = 0;
    if (dlResp.body && typeof dlResp.body.getReader === 'function') {
      const reader = dlResp.body.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        const buf = Buffer.from(value);
        chunks.push(buf);
        received += buf.length;
        if (expectedBytes) {
          const pct = Math.min(100, Math.round((received / expectedBytes) * 100));
          setJobProgress({ message: `2. Downloading AIM Toolkit (${pct}%)…` });
        }
      }
    } else {
      const ab = await dlResp.arrayBuffer();
      chunks.push(Buffer.from(ab));
      received = chunks[0].length;
    }

    const archiveBuf = Buffer.concat(chunks);
    const headStr = archiveBuf.subarray(0, 256).toString('utf8').trimStart().toLowerCase();
    if (headStr.startsWith('<!doctype') || headStr.startsWith('<html')) {
      throw new Error('SourceForge download returned an HTML interstitial page instead of the ZIP archive.');
    }
    if (expectedBytes !== null && archiveBuf.length !== expectedBytes) {
      throw new Error(`AIM Toolkit size mismatch: expected ${expectedBytes} bytes, got ${archiveBuf.length} bytes.`);
    }
    const actualSha = crypto.createHash('sha256').update(archiveBuf).digest('hex');
    if (actualSha !== expectedSha) {
      throw new Error(`AIM Toolkit SHA-256 mismatch: expected ${expectedSha}, got ${actualSha}.`);
    }

    const entries = parseZipEntries(archiveBuf);
    const hasCab = entries.some((e) => path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'files.cab');
    if (!hasCab) {
      throw new Error('Downloaded AIM Toolkit archive does not contain files.cab.');
    }

    const outPath = path.join(DOWNLOADS_DIR, 'AIMtk.zip');
    fs.writeFileSync(outPath, archiveBuf);
    const verMatch = String(rel.filename).match(/(\d{8})/);
    setJobProgress({ logLine: `Verified AIMtk.zip (${archiveBuf.length} bytes, sha256=${actualSha.slice(0, 12)}…).` });
    return { installerPath: outPath, sha256: actualSha, version: verMatch ? verMatch[1] : null };
  }

  async function installCcacheNonElevated() {
    setJobProgress({ phase: 'installing-ccache', message: '3. Installing ccache (user-space)…', logLine: 'Checking Scoop for ccache install…' });
    const scoopPs1 = path.join(os.homedir(), 'scoop', 'shims', 'scoop.ps1');
    if (fs.existsSync(scoopPs1)) {
      await new Promise((resolve, reject) => {
        execFile(
          'powershell.exe',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', scoopPs1, 'install', 'ccache'],
          { timeout: 120000, windowsHide: true, env: buildChildEnv() },
          (err, stdout, stderr) => {
            if (err) return reject(new Error(`Scoop ccache install failed: ${err.message}\n${stderr || stdout}`));
            resolve();
          }
        );
      });
      setJobProgress({ logLine: 'Installed ccache via Scoop.' });
      return;
    }

    if (typeof fetchFn !== 'function') {
      throw new Error('HTTP fetch unavailable for portable ccache download.');
    }
    const resp = await fetchFn(CCACHE_LATEST_RELEASE_URL, {
      headers: { Accept: 'application/vnd.github+json', 'User-Agent': 'cached-ram-build/1.0' },
    });
    if (!resp.ok) {
      throw new Error(`Failed to query GitHub ccache release (HTTP ${resp.status}).`);
    }
    const rel = await resp.json();
    const archRe = process.arch === 'arm64' ? /windows-aarch64\.zip$/i : /windows-x86_64\.zip$/i;
    const asset = (rel?.assets || []).find((a) => archRe.test(String(a?.name || '')));
    if (!asset?.browser_download_url) {
      throw new Error('Could not find Windows ccache zip asset in latest GitHub release.');
    }
    const dlResp = await fetchFn(asset.browser_download_url, {
      headers: { 'User-Agent': 'cached-ram-build/1.0' },
      redirect: 'follow',
    });
    if (!dlResp.ok) {
      throw new Error(`Failed to download ccache release zip (HTTP ${dlResp.status}).`);
    }
    const zipBuf = Buffer.from(await dlResp.arrayBuffer());
    if (typeof asset.digest === 'string' && asset.digest.startsWith('sha256:')) {
      const expected = asset.digest.slice('sha256:'.length).trim().toLowerCase();
      const actual = crypto.createHash('sha256').update(zipBuf).digest('hex');
      if (actual !== expected) {
        throw new Error(`ccache archive SHA-256 mismatch: expected ${expected}, got ${actual}.`);
      }
    }

    const entries = parseZipEntries(zipBuf);
    const exeEntry = entries.find((e) => !e.isDir && path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'ccache.exe');
    if (!exeEntry) {
      throw new Error('Downloaded ccache archive does not contain ccache.exe.');
    }
    const exeBuf = extractZipEntryBuffer(zipBuf, exeEntry);
    ensureDirSync(BIN_DIR);
    const destExe = path.join(BIN_DIR, 'ccache.exe');
    fs.writeFileSync(destExe, exeBuf);
    setJobProgress({ logLine: `Extracted portable ccache.exe into ${destExe}.` });
  }

  async function invokeElevatedProvisioner(reason, psArgs) {
    const elev = detectElevatedExecPrereq();
    if (!elev.ready) {
      const err = new Error(elev.remediation || 'Elevated Execution is not ready.');
      err.code = elev.status === 'runner_not_installed' ? 1204 : 1203;
      throw err;
    }

    const provPath = path.join(TOOLS_DIR, 'Elevated-AimProvisioner.ps1');
    if (!fs.existsSync(provPath)) {
      throw new Error(`High-IL provisioner script not found: ${provPath}`);
    }
    const scriptText = stripBom(fs.readFileSync(provPath, 'utf8'));
    const scriptSha256 = crypto.createHash('sha256').update(Buffer.from(scriptText, 'utf8')).digest('hex');

    let canonicalPath = provPath;
    try {
      canonicalPath = fs.realpathSync(provPath);
    } catch {}

    const url = `http://127.0.0.1:${elev.port}/ipc/requests`;
    const body = {
      mode: 'ScriptFile',
      reason,
      script: scriptText,
      args: psArgs,
      workDir: DATA_DIR,
      encoding: 'auto',
      normalWindow: false,
      targetMeta: {
        originalPath: provPath,
        canonicalPath,
        extension: '.ps1',
        subsystem: 'PS1',
        publisher: 'ScriptFile',
        scriptSha256,
      },
      sourceMeta: {
        conversationId: '',
        stepIndex: 0,
        toolCallId: '',
      },
    };

    const resp = await fetchFn(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${elev.token}`,
        'Content-Type': 'application/json; charset=utf-8',
        Accept: 'text/event-stream',
      },
      body: JSON.stringify(body),
    });

    if (!resp.ok) {
      let errJson = null;
      try {
        errJson = await resp.json();
      } catch {}
      const msg = errJson?.message || errJson?.error || `elevated-exec returned HTTP ${resp.status}`;
      const e = new Error(msg);
      e.httpStatus = resp.status;
      e.outcome = errJson?.outcome || null;
      e.exitCode = errJson?.exitCode ?? null;
      throw e;
    }

    // Parse SSE stream
    const stdoutLines = [];
    const stderrLines = [];
    let finalOutcome = null;
    let currentEvent = 'message';
    let dataLines = [];
    const decoder = new StringDecoder('utf8');
    let lineBuf = '';

    const processLine = (rawLine) => {
      const line = rawLine.replace(/\r$/, '');
      if (line === '') {
        if (dataLines.length > 0) {
          const payloadStr = dataLines.join('\n');
          dataLines = [];
          let payload = null;
          try {
            payload = JSON.parse(payloadStr);
          } catch {
            payload = { text: payloadStr };
          }
          if (currentEvent === 'pending' || currentEvent === 'state') {
            const st = payload?.state || 'RUNNING';
            const runningMsgMap = {
              Unmount: 'Removing RAMDisk (High IL)…',
              UninstallAll: 'Removing RAMDisk & AIM Toolkit driver (High IL)…',
              UpdateAim: 'Updating AIM Toolkit (High IL)…',
              SetDefenderExclusion: 'Updating Windows Defender exclusion (High IL)…',
              Rebuild: 'Rebuilding RAMDisk (High IL)…',
              Mount: 'Remounting RAMDisk (High IL)…',
            };
            const runningMsg = runningMsgMap[activeUiJob?.action] || '6. Provisioning RAMDisk (High IL)…';
            const msg =
              st === 'AWAITING_CLICK1'
                ? '4. Awaiting Click-1 Approval in Elevated Execution…'
                : st === 'AWAITING_UAC'
                  ? '5. Awaiting Windows UAC prompt…'
                  : st === 'RUNNING'
                    ? runningMsg
                    : `Queued (${st})…`;
            setJobProgress({ elevatedState: st, phase: st.toLowerCase(), message: msg });
          } else if (currentEvent === 'stdout' && payload?.text != null) {
            const txt = String(payload.text);
            for (const l of txt.split(/\r?\n/)) {
              if (l) {
                stdoutLines.push(l);
                setJobProgress({ logLine: l });
              }
            }
          } else if (currentEvent === 'stderr' && payload?.text != null) {
            const txt = String(payload.text);
            for (const l of txt.split(/\r?\n/)) {
              if (l) {
                stderrLines.push(l);
                setJobProgress({ logLine: `[stderr] ${l}` });
              }
            }
          } else if (currentEvent === 'outcome' || (currentEvent === 'done' && !finalOutcome)) {
            finalOutcome = payload;
          }
        }
        currentEvent = 'message';
        return;
      }
      if (line.startsWith(':')) return;
      if (line.startsWith('event:')) {
        currentEvent = line.slice(6).trim();
      } else if (line.startsWith('data:')) {
        dataLines.push(line.slice(5).trimStart());
      }
    };

    if (resp.body && typeof resp.body.getReader === 'function') {
      const reader = resp.body.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        lineBuf += decoder.write(Buffer.from(value));
        const parts = lineBuf.split('\n');
        lineBuf = parts.pop() || '';
        for (const p of parts) processLine(p);
      }
      lineBuf += decoder.end();
      if (lineBuf) {
        for (const p of lineBuf.split('\n')) processLine(p);
      }
      processLine('');
    } else {
      const fullText = await resp.text();
      for (const p of fullText.split('\n')) processLine(p);
      processLine('');
    }

    const rebootRequired = stdoutLines.some((l) => l.includes('[cached-ram-build] STATUS=REBOOT_REQUIRED'));
    const exitCode = finalOutcome?.exitCode ?? 0;
    const outcome = finalOutcome?.outcome || (exitCode === 0 ? 'COMPLETED' : 'FAILED');
    return {
      ok: outcome === 'COMPLETED' && exitCode === 0,
      outcome,
      exitCode,
      message: finalOutcome?.message || '',
      rebootRequired,
      stdoutLines,
      stderrLines,
    };
  }

  async function refreshWindowsExplorerVolumeCache(newDriveLetter, oldDriveLetter = null) {
    const newLtr =
      typeof newDriveLetter === 'string' && DRIVE_LETTER_RE.test(newDriveLetter.trim())
        ? newDriveLetter.trim().toUpperCase()
        : null;
    const oldLtr =
      typeof oldDriveLetter === 'string' && DRIVE_LETTER_RE.test(oldDriveLetter.trim())
        ? oldDriveLetter.trim().toUpperCase()
        : null;
    if (typeof options.refreshExplorerVolume === 'function') {
      try {
        await options.refreshExplorerVolume({ driveLetter: newLtr, oldDriveLetter: oldLtr });
      } catch {}
      return;
    }
    if (options.skipExplorerRefresh || process.platform !== 'win32' || (!newLtr && !oldLtr)) {
      return;
    }

    const script = `
$ErrorActionPreference = 'SilentlyContinue'
$cs = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrbShellRefresh {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  public static extern bool GetVolumeNameForVolumeMountPointW(string lpszVolumeMountPoint, StringBuilder lpszVolumeName, uint cchBufferLength);
  [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, string dwItem1, IntPtr dwItem2);
  [DllImport("shell32.dll")]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
  [DllImport("shell32.dll")]
  public static extern int SHGetSpecialFolderLocation(IntPtr hwndOwner, int nFolder, out IntPtr ppidl);
  [DllImport("ole32.dll")]
  public static extern void CoTaskMemFree(IntPtr pv);
}
'@
if (-not ('CrbShellRefresh' -as [type])) {
  Add-Type -TypeDefinition $cs -Language CSharp | Out-Null
}
$flags = [uint32]0x1005
${
  newLtr
    ? `
$drive = '${newLtr}:\\'
$sb = New-Object System.Text.StringBuilder 64
if ([CrbShellRefresh]::GetVolumeNameForVolumeMountPointW($drive, $sb, 64) -and $sb.ToString() -match '(\\{[0-9a-fA-F-]+\\})') {
  $guid = $Matches[1]
  try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\MountPoints2\\CPC\\Volume\\$guid", $false) } catch {}
  try {
    $mpKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\MountPoints2\\$guid", $true)
    if ($mpKey) { $mpKey.DeleteValue('_LabelFromReg', $false); $mpKey.Close() }
  } catch {}
}
foreach ($ev in @(0x00000080, 0x00000040, 0x00000100, 0x00000020, 0x00002000)) {
  [CrbShellRefresh]::SHChangeNotify($ev, $flags, $drive, [IntPtr]::Zero)
}
`
    : ''
}
${
  oldLtr && oldLtr !== newLtr
    ? `[CrbShellRefresh]::SHChangeNotify(0x00000080, $flags, '${oldLtr}:\\', [IntPtr]::Zero)\n`
    : ''
}
$pidl = [IntPtr]::Zero
if ([CrbShellRefresh]::SHGetSpecialFolderLocation([IntPtr]::Zero, 0x0011, [ref]$pidl) -eq 0 -and $pidl -ne [IntPtr]::Zero) {
  try { [CrbShellRefresh]::SHChangeNotify(0x00001000, [uint32]0x1000, $pidl, [IntPtr]::Zero) } finally { [CrbShellRefresh]::CoTaskMemFree($pidl) }
}
`;
    try {
      await runPowerShell(script, { timeoutMs: 5000 });
    } catch {}
  }

  async function resolveCurrentUserSid() {
    if (options.userSid !== undefined && options.userSid !== null) {
      const cand = String(options.userSid).trim();
      return USER_SID_RE.test(cand) ? cand : '';
    }
    if (process.platform !== 'win32') return 'S-1-5-21-0-0-0-1000';
    return new Promise((resolve) => {
      execFile('whoami.exe', ['/user', '/fo', 'csv', '/nh'], { timeout: 2000, windowsHide: true }, (err, stdout) => {
        const match = !err && String(stdout || '').match(/"(S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*)"/);
        resolve(match ? match[1] : '');
      });
    });
  }

  function formatElevatedFailure(res) {
    const ec = Number(res?.exitCode);
    if (ec === 1223) return 'Elevation was denied by user (1223).';
    if (ec === 1201) return 'Elevation request was cancelled (1201).';
    if (ec === 1207) return 'Elevated process was terminated (1207).';
    if (ec === 1460) return 'Click-1 approval timed out (1460).';
    if (ec === 1202) return 'Interactive session unavailable (1202). Unlock WinSta0\\Default and retry.';
    if (ec === 1203) return 'Elevated Execution sidecar broker is unavailable (1203).';
    if (ec === 1204) return 'Elevated Execution High-IL runner is not installed (1204).';
    if (ec === 1205 || ec === 1206) return `Integrity or argument validation failed (${ec}): ${res?.message || ''}`.trim();
    return res?.message || `Provisioner failed with outcome '${res?.outcome || 'ERROR'}' (exit ${ec}).`;
  }

  async function publishPendingJobAndVerifyUnlocked(action, targetDriveLetter, ramRoot) {
    const requestId = crypto.randomUUID();
    const prevCfg = readConfigSync();
    if (prevCfg.pendingJob) {
      const err = new Error(`Cannot start '${action}' while '${prevCfg.pendingJob.action || 'job'}' is in progress.`);
      err.httpStatus = 409;
      throw err;
    }
    const pending = {
      requestId,
      action,
      startedAt: new Date().toISOString(),
      targetDriveLetter: targetDriveLetter || prevCfg.volume.driveLetter || null,
    };

    // Check-after-publish Step 1: atomically write pendingJob into config.json FIRST
    await writeConfigSafe({ ...prevCfg, pendingJob: pending });

    // Check-after-publish Step 2: scan both .build-locks\ and plugins\*\.locks\
    try {
      const { allLiveLocks } = await scanLocks(ramRoot);
      if (allLiveLocks.length > 0) {
        const first = allLiveLocks[0];
        const holder = first.scope === 'plugin' ? `plugin '${first.pluginName}'` : `build '${first.projectKey}'`;
        await writeConfigSafe({ ...prevCfg, pendingJob: null });
        const err = new Error(`Blocked by active lock held by ${holder} (PID ${first.pid}).`);
        err.httpStatus = 409;
        throw err;
      }
      return { requestId, prevCfg };
    } catch (err) {
      await writeConfigSafe({ ...prevCfg, pendingJob: null });
      throw err;
    }
  }

  function copyDirPreserveJunctions(srcPath, destPath) {
    if (isSubPath(srcPath, destPath) || isSubPath(destPath, srcPath)) {
      throw badRequest(`Cannot copy overlapping paths: '${srcPath}' -> '${destPath}'.`);
    }
    const st = fs.lstatSync(srcPath);
    if (st.isSymbolicLink()) {
      ensureDirSync(path.dirname(destPath));
      deleteDirectorySafe(destPath);
      const linkTarget = fs.readlinkSync(srcPath);
      let symType = 'junction';
      try {
        const tStat = fs.statSync(srcPath);
        if (!tStat.isDirectory()) {
          symType = 'file';
        }
      } catch {
        // Dangling symlink/junction -> default to 'junction'
      }
      fs.symlinkSync(linkTarget, destPath, symType);
      return;
    }
    if (st.isDirectory()) {
      let destStat = null;
      try {
        destStat = fs.lstatSync(destPath);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (destStat && (destStat.isSymbolicLink() || !destStat.isDirectory())) {
        deleteDirectorySafe(destPath);
      }
      ensureDirSync(destPath);
      for (const ent of fs.readdirSync(srcPath)) {
        copyDirPreserveJunctions(path.join(srcPath, ent), path.join(destPath, ent));
      }
      return;
    }
    ensureDirSync(path.dirname(destPath));
    let destStat = null;
    try {
      destStat = fs.lstatSync(destPath);
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }
    if (destStat) {
      if (destStat.isSymbolicLink() || destStat.isDirectory()) {
        deleteDirectorySafe(destPath);
      } else {
        try { fs.chmodSync(destPath, 0o666); } catch {}
        try {
          fs.unlinkSync(destPath);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
      }
    }
    fs.copyFileSync(srcPath, destPath);
  }

  function moveDirAcrossOrSameVolume(srcDir, destDir) {
    if (isSubPath(srcDir, destDir) || isSubPath(destDir, srcDir)) {
      throw badRequest(`Cannot move overlapping paths: '${srcDir}' -> '${destDir}'.`);
    }
    try {
      fs.lstatSync(srcDir);
    } catch (err) {
      if (err?.code === 'ENOENT') return;
      throw err;
    }
    ensureDirSync(path.dirname(destDir));
    try {
      fs.renameSync(srcDir, destDir);
    } catch {
      copyDirPreserveJunctions(srcDir, destDir);
      deleteDirectorySafe(srcDir);
    }
  }

  async function reconcilePendingJobOnStartup() {
    const cfg = readConfigSync();
    if (!cfg.pendingJob) return;
    const driveLetter = cfg.pendingJob.targetDriveLetter || cfg.volume.driveLetter;
    const sys = await detectSystemEnvironment().catch(() => null);
    const matchingDisk = driveLetter
      ? (sys?.aimDisks || []).find((d) => String(d.driveLetter).toUpperCase() === driveLetter.toUpperCase())
      : null;

    if (matchingDisk?.mounted) {
      cfg.state = 'active';
      cfg.volume.driveLetter = driveLetter.toUpperCase();
    } else if (sys?.aimToolkit?.rebootPending) {
      cfg.state = 'reboot_required';
    } else if (cfg.volume.driveLetter && cfg.state !== 'dormant') {
      cfg.state = 'unmounted';
    } else {
      cfg.state = 'dormant';
    }
    cfg.pendingJob = null;
    await writeConfigSafe(cfg);
  }

  async function handleAction(rawPayload = {}) {
    const rawAction = typeof rawPayload.action === 'string' ? rawPayload.action.trim() : '';
    const actionKey = rawAction.toLowerCase().replace(/[^a-z0-9]/g, '');

    if (actionKey === 'refresh') {
      lastErrorBanner = null;
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionInFlight) {
      const err = new Error(`Another action ('${actionInFlight}') is currently in progress.`);
      err.httpStatus = 409;
      throw err;
    }

    actionInFlight = rawAction || actionKey || 'action';
    lastErrorBanner = null;
    try {

    if (actionKey === 'adopt') {
      const cfg = readConfigSync();
      if (cfg.pendingJob) {
        const err = new Error(`Cannot adopt while '${cfg.pendingJob.action || 'job'}' is in progress.`);
        err.httpStatus = 409;
        throw err;
      }
      if (cfg.state === 'active') {
        const err = new Error('A RAMDisk is already active. Disconnect or remove it before adopting another disk.');
        err.httpStatus = 409;
        throw err;
      }
      const sys = cachedSystemProbe || (await detectSystemEnvironment());
      const driveLetter = validateDriveLetter(rawPayload.driveLetter || sys?.aimDisks?.[0]?.driveLetter);
      const ccacheMaxSizeMB = validateCcacheMaxSizeMB(
        rawPayload.ccacheMaxSizeMB,
        cfg.build.ccacheMaxSizeMB ?? 2048
      );
      const disk = (sys?.aimDisks || []).find((d) => String(d.driveLetter).toUpperCase() === driveLetter);
      if (!disk || !disk.mounted) {
        const err = new Error(`AIM RAMDisk '${driveLetter}:\\' is not mounted.`);
        err.httpStatus = 409;
        throw err;
      }

      let rootSubfolder = '';
      if (rawPayload.rootSubfolder !== undefined) {
        rootSubfolder = validateRootSubfolder(rawPayload.rootSubfolder);
      } else {
        const rootBuilds = fs.existsSync(`${driveLetter}:\\builds`) || fs.existsSync(`${driveLetter}:\\cache`);
        if (rootBuilds) {
          rootSubfolder = '';
        } else {
          const entries = fs.readdirSync(`${driveLetter}:\\`).filter((n) => !/^(System Volume Information|\$RECYCLE\.BIN)$/i.test(n));
          rootSubfolder = entries.length > 0 ? 'rambuild' : '';
        }
      }

      const ramRoot = computeRamRoot(driveLetter, rootSubfolder);
      const { allLiveLocks } = await scanLocks(ramRoot);
      if (allLiveLocks.length > 0) {
        const first = allLiveLocks[0];
        const holder = first.scope === 'plugin' ? `plugin '${first.pluginName}'` : `build '${first.projectKey}'`;
        const err = new Error(`Cannot adopt '${ramRoot}': blocked by active lock held by ${holder} (PID ${first.pid}).`);
        err.httpStatus = 409;
        throw err;
      }
      ensureRamRootLayout(ramRoot, ccacheMaxSizeMB);
      await runAdoptionDiscovery(ramRoot);

      const nextCfg = {
        ...cfg,
        state: 'active',
        ownershipMode: 'adopted',
        pendingJob: null,
        volume: {
          ...cfg.volume,
          driveLetter,
          sizeGB: disk.sizeGB || cfg.volume.sizeGB,
          dynamic: disk.dynamic !== undefined ? Boolean(disk.dynamic) : cfg.volume.dynamic,
          blockSizeExp: disk.blockSizeExp || cfg.volume.blockSizeExp,
          fileSystem: disk.fileSystem || 'NTFS',
          label: disk.label || cfg.volume.label,
          aimVersion: sys?.aimToolkit?.version || cfg.volume.aimVersion,
        },
        build: {
          ...cfg.build,
          rootSubfolder,
          ccacheMaxSizeMB,
          ccacheEnabled:
            rawPayload.ccacheEnabled !== undefined ? Boolean(rawPayload.ccacheEnabled) : cfg.build.ccacheEnabled,
        },
      };
      await writeConfigSafe(nextCfg);
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'takeover') {
      const cfg = readConfigSync();
      if (cfg.pendingJob) {
        const err = new Error(`Cannot take over while '${cfg.pendingJob.action || 'job'}' is in progress.`);
        err.httpStatus = 409;
        throw err;
      }
      if (cfg.ownershipMode !== 'adopted' || !cfg.volume.driveLetter) {
        const err = new Error('Take Over is only available for an active adopted RAMDisk.');
        err.httpStatus = 409;
        throw err;
      }
      const sys = await detectSystemEnvironment();
      const disk = (sys.aimDisks || []).find(
        (d) => String(d.driveLetter).toUpperCase() === cfg.volume.driveLetter.toUpperCase()
      );
      const nextCfg = {
        ...cfg,
        ownershipMode: 'managed',
        volume: {
          ...cfg.volume,
          sizeGB: disk?.sizeGB || cfg.volume.sizeGB,
          dynamic: disk?.dynamic !== undefined ? Boolean(disk.dynamic) : cfg.volume.dynamic,
          blockSizeExp: disk?.blockSizeExp || cfg.volume.blockSizeExp,
          label: disk?.label || cfg.volume.label,
          aimVersion: sys?.aimToolkit?.version || cfg.volume.aimVersion,
        },
      };
      await writeConfigSafe(nextCfg);
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'install' || actionKey === 'updateaim') {
      const cfg = readConfigSync();
      const isAimUpdateOnly = actionKey === 'updateaim';
      if (cfg.pendingJob) {
        const err = new Error(
          `Cannot ${isAimUpdateOnly ? 'update AIM' : 'install'} while '${cfg.pendingJob.action || 'job'}' is in progress.`
        );
        err.httpStatus = 409;
        throw err;
      }
      if (!isAimUpdateOnly && cfg.state === 'active') {
        const err = new Error('A RAMDisk is already active. Disconnect or uninstall it before installing a new volume.');
        err.httpStatus = 409;
        throw err;
      }
      const sys = cachedSystemProbe || (await detectSystemEnvironment());

      const driveLetter = isAimUpdateOnly
        ? validateDriveLetter(cfg.volume.driveLetter || sys?.recommendedDriveLetter || 'R')
        : validateDriveLetter(rawPayload.driveLetter || sys?.recommendedDriveLetter || 'R');
      const rawSizeInput = rawPayload.sizeGB !== undefined ? rawPayload.sizeGB : (cfg.volume.sizeGB ?? 4);
      const rawSizeNum = typeof rawSizeInput === 'boolean' || rawSizeInput === '' || rawSizeInput === null ? NaN : Number(rawSizeInput);
      if (!Number.isInteger(rawSizeNum) || rawSizeNum < 1 || rawSizeNum > 128) {
        throw badRequest('RAMDisk sizeGB must be an integer between 1 and 128.');
      }
      const sizeGB = rawSizeNum;
      const dynamic = rawPayload.dynamic !== undefined ? Boolean(rawPayload.dynamic) : cfg.volume.dynamic;
      if (!isAimUpdateOnly && !dynamic && sys?.maxStaticSizeGB && sizeGB > sys.maxStaticSizeGB) {
        throw badRequest(`Static RAMDisk size ${sizeGB} GB exceeds safe available virtual commit (${sys.maxStaticSizeGB} GB).`);
      }
      const rawBlockInput = rawPayload.blockSizeExp !== undefined ? rawPayload.blockSizeExp : (cfg.volume.blockSizeExp ?? 17);
      const rawBlockNum = typeof rawBlockInput === 'boolean' || rawBlockInput === '' || rawBlockInput === null ? NaN : Number(rawBlockInput);
      if (!Number.isInteger(rawBlockNum) || rawBlockNum < 12 || rawBlockNum > 30) {
        throw badRequest('blockSizeExp must be an integer between 12 and 30.');
      }
      const blockSizeExp = rawBlockNum;
      const label = validateLabel(rawPayload.label !== undefined ? rawPayload.label : (cfg.volume.label ?? 'RAMBUILD'));
      const rootSubfolder = validateRootSubfolder(rawPayload.rootSubfolder ?? cfg.build.rootSubfolder ?? '');
      const ccacheMaxSizeMB = validateCcacheMaxSizeMB(
        rawPayload.ccacheMaxSizeMB,
        cfg.build.ccacheMaxSizeMB ?? 2048
      );
      const defenderExclusion =
        sys?.defenderAvailable && rawPayload.defenderExclusion !== undefined
          ? Boolean(rawPayload.defenderExclusion)
          : sys?.defenderAvailable
            ? cfg.volume.defenderExclusion
            : false;

      if (!isAimUpdateOnly) {
        const targetRamRoot = computeRamRoot(driveLetter, rootSubfolder);
        const { allLiveLocks } = await scanLocks(targetRamRoot);
        if (allLiveLocks.length > 0) {
          const first = allLiveLocks[0];
          const holder = first.scope === 'plugin' ? `plugin '${first.pluginName}'` : `build '${first.projectKey}'`;
          const err = new Error(
            `Cannot install on '${targetRamRoot}': blocked by active lock held by ${holder} (PID ${first.pid}).`
          );
          err.httpStatus = 409;
          throw err;
        }
        if (rootSubfolder) {
          const { allLiveLocks: rootLocks } = await scanLocks(`${driveLetter}:\\`);
          if (rootLocks.length > 0) {
            const first = rootLocks[0];
            const holder = first.scope === 'plugin' ? `plugin '${first.pluginName}'` : `build '${first.projectKey}'`;
            const err = new Error(
              `Cannot install on '${driveLetter}:\\': blocked by active lock held by ${holder} (PID ${first.pid}).`
            );
            err.httpStatus = 409;
            throw err;
          }
        }
      }

      const elev = detectElevatedExecPrereq();
      if (!elev.ready) {
        const err = new Error(elev.remediation);
        err.httpStatus = 409;
        throw err;
      }

      const userSid = isAimUpdateOnly ? '' : await resolveCurrentUserSid();
      if (!isAimUpdateOnly && !userSid) {
        throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
      }

      const installCcache = Boolean(rawPayload.installCcache);
      const updateAim = isAimUpdateOnly || Boolean(rawPayload.updateAim);
      const localInstallerPath = rawPayload.localInstallerPath ? String(rawPayload.localInstallerPath).trim() : '';

      let prevCfg = readConfigSync();
      let lockRequestId = null;
      if (isAimUpdateOnly && prevCfg.state === 'active') {
        const ramRoot = computeRamRoot(driveLetter, rootSubfolder);
        const lockRes = await publishPendingJobAndVerifyUnlocked('UpdateAim', driveLetter, ramRoot);
        prevCfg = lockRes.prevCfg;
        lockRequestId = lockRes.requestId;
      }

      activeUiJob = {
        action: isAimUpdateOnly ? 'UpdateAim' : 'Install',
        phase: 'checking',
        message: '1. Checking prerequisites…',
        logs: [],
        elevatedState: null,
        startedAt: new Date().toISOString(),
        error: null,
      };
      bumpSeq();

      let installerInfo = null;
      try {
        if (!sys?.aimToolkit?.installed || updateAim || localInstallerPath) {
          installerInfo = await acquireAimInstaller(localInstallerPath);
        }

        const ccacheNow = await detectCcacheInfo(cfg);
        if (!isAimUpdateOnly && installCcache && !ccacheNow.installed) {
          await installCcacheNonElevated();
        }

        const requestId = lockRequestId || crypto.randomUUID();
        const pending = {
          requestId,
          action: isAimUpdateOnly ? 'UpdateAim' : 'Install',
          startedAt: new Date().toISOString(),
          targetDriveLetter: driveLetter,
        };
        await writeConfigSafe({
          ...prevCfg,
          state: isAimUpdateOnly ? prevCfg.state : 'provisioning',
          pendingJob: pending,
        });

        const psArgs = [
          '-Action',
          'Install',
          '-DriveLetter',
          driveLetter,
          '-Label',
          label,
          '-SizeGB',
          String(sizeGB),
          '-Dynamic',
          dynamic ? '1' : '0',
          '-BlockSizeExp',
          String(blockSizeExp),
          '-WaitTimeoutSec',
          '30',
        ];
        if (userSid) psArgs.push('-UserSid', userSid);
        if (sys?.defenderAvailable) psArgs.push('-SetDefenderExclusion', defenderExclusion ? '1' : '0');
        if (installerInfo) {
          psArgs.push('-InstallerPath', installerInfo.installerPath, '-ExpectedSha256', installerInfo.sha256);
        }
        if (isAimUpdateOnly) {
          psArgs.push('-UpdateOnly');
        }

        const elevRes = await invokeElevatedProvisioner(
          isAimUpdateOnly ? 'Update AIM Toolkit' : `Install & Mount ${driveLetter}:\\ RAMDisk`,
          psArgs
        );

        if (!elevRes.ok) {
          const msg = formatElevatedFailure(elevRes);
          await writeConfigSafe({ ...prevCfg, pendingJob: null });
          lastErrorBanner = msg;
          activeUiJob = null;
          bumpSeq();
          const err = new Error(msg);
          err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
          throw err;
        }

        const nextAimVersion = installerInfo?.version || sys?.aimToolkit?.version || prevCfg.volume.aimVersion;
        const preservedOwnership = isAimUpdateOnly ? prevCfg.ownershipMode : 'managed';
        if (elevRes.rebootRequired) {
          rebootRequiredWhileMounted = Boolean(fs.existsSync(`${driveLetter}:\\`));
          await writeConfigSafe({
            ...prevCfg,
            state: 'reboot_required',
            ownershipMode: preservedOwnership,
            pendingJob: null,
            volume: {
              ...prevCfg.volume,
              driveLetter,
              sizeGB,
              dynamic,
              blockSizeExp,
              label,
              defenderExclusion,
              aimVersion: nextAimVersion,
            },
            build: {
              ...prevCfg.build,
              rootSubfolder,
              ccacheMaxSizeMB,
              ccacheEnabled:
                rawPayload.ccacheEnabled !== undefined ? Boolean(rawPayload.ccacheEnabled) : prevCfg.build.ccacheEnabled,
            },
          });
        } else {
          rebootRequiredWhileMounted = false;
          const ramRoot = computeRamRoot(driveLetter, rootSubfolder);
          if ((!isAimUpdateOnly || prevCfg.state !== 'dormant') && fs.existsSync(`${driveLetter}:\\`)) {
            ensureRamRootLayout(ramRoot, ccacheMaxSizeMB);
            if (!isAimUpdateOnly) {
              await refreshWindowsExplorerVolumeCache(driveLetter);
            }
          }
          await writeConfigSafe({
            ...prevCfg,
            state: isAimUpdateOnly
              ? prevCfg.state === 'dormant'
                ? 'dormant'
                : fs.existsSync(`${driveLetter}:\\`)
                  ? 'active'
                  : prevCfg.state
              : 'active',
            ownershipMode: preservedOwnership,
            pendingJob: null,
            volume: {
              ...prevCfg.volume,
              driveLetter,
              sizeGB,
              dynamic,
              blockSizeExp,
              fileSystem: 'NTFS',
              label,
              defenderExclusion,
              aimVersion: nextAimVersion,
            },
            build: {
              ...prevCfg.build,
              rootSubfolder,
              ccacheMaxSizeMB,
              ccacheEnabled:
                rawPayload.ccacheEnabled !== undefined ? Boolean(rawPayload.ccacheEnabled) : prevCfg.build.ccacheEnabled,
            },
          });
        }

        if (installerInfo?.installerPath && isSubPath(DOWNLOADS_DIR, installerInfo.installerPath)) {
          try {
            fs.rmSync(installerInfo.installerPath, { force: true });
          } catch {}
        }

        activeUiJob = null;
        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        bumpSeq();
        return { ok: true, rebootRequired: elevRes.rebootRequired, state: snap };
      } catch (err) {
        await writeConfigSafe({ ...prevCfg, pendingJob: null });
        activeUiJob = null;
        lastErrorBanner = err.message;
        bumpSeq();
        throw err;
      }
    }

    if (actionKey === 'mount') {
      const cfg = readConfigSync();
      if (cfg.pendingJob) {
        const err = new Error(`Cannot mount while '${cfg.pendingJob.action || 'job'}' is in progress.`);
        err.httpStatus = 409;
        throw err;
      }
      if (cfg.ownershipMode !== 'managed' || !cfg.volume.driveLetter) {
        const err = new Error('Mount is only available for a managed RAMDisk.');
        err.httpStatus = 409;
        throw err;
      }
      const userSid = await resolveCurrentUserSid();
      if (!userSid) {
        throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
      }
      const sys = cachedSystemProbe || (await detectSystemEnvironment());
      const psArgs = [
        '-Action',
        'Mount',
        '-DriveLetter',
        cfg.volume.driveLetter,
        '-Label',
        cfg.volume.label,
        '-SizeGB',
        String(cfg.volume.sizeGB),
        '-Dynamic',
        cfg.volume.dynamic ? '1' : '0',
        '-BlockSizeExp',
        String(cfg.volume.blockSizeExp),
        '-WaitTimeoutSec',
        '30',
      ];
      if (userSid) psArgs.push('-UserSid', userSid);
      if (sys?.defenderAvailable) psArgs.push('-SetDefenderExclusion', cfg.volume.defenderExclusion ? '1' : '0');

      const { prevCfg } = await publishPendingJobAndVerifyUnlocked('Mount', cfg.volume.driveLetter, null);
      try {
        activeUiJob = { action: 'Mount', phase: 'mounting', message: `Remounting ${cfg.volume.driveLetter}:\\…`, logs: [], elevatedState: null, startedAt: new Date().toISOString(), error: null };
        bumpSeq();
        const elevRes = await invokeElevatedProvisioner(`Mount ${cfg.volume.driveLetter}:\\ RAMDisk`, psArgs);
        if (!elevRes.ok) {
          throw new Error(formatElevatedFailure(elevRes));
        }
        const nextState = elevRes.rebootRequired ? 'reboot_required' : 'active';
        if (elevRes.rebootRequired) {
          rebootRequiredWhileMounted = Boolean(fs.existsSync(`${cfg.volume.driveLetter}:\\`));
        } else {
          rebootRequiredWhileMounted = false;
        }
        if (nextState === 'active' && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
          ensureRamRootLayout(computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder), cfg.build.ccacheMaxSizeMB);
          await refreshWindowsExplorerVolumeCache(cfg.volume.driveLetter);
        }
        await writeConfigSafe({ ...prevCfg, state: nextState, pendingJob: null });
        activeUiJob = null;
        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        bumpSeq();
        return { ok: true, state: snap };
      } catch (err) {
        await writeConfigSafe({ ...prevCfg, pendingJob: null });
        activeUiJob = null;
        lastErrorBanner = err.message;
        bumpSeq();
        throw err;
      }
    }

    if (actionKey === 'recheck') {
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'applysettings') {
      const cfg = readConfigSync();
      if (cfg.pendingJob) {
        const err = new Error(`Cannot apply settings while '${cfg.pendingJob.action || 'job'}' is in progress.`);
        err.httpStatus = 409;
        throw err;
      }
      const sys = cachedSystemProbe || (await detectSystemEnvironment());
      const nextVolRaw = rawPayload.volume && typeof rawPayload.volume === 'object' ? rawPayload.volume : {};
      const nextBuildRaw = rawPayload.build && typeof rawPayload.build === 'object' ? rawPayload.build : {};

      const nextDrive = nextVolRaw.driveLetter !== undefined ? validateDriveLetter(nextVolRaw.driveLetter) : cfg.volume.driveLetter;
      const rawNextSizeInput = nextVolRaw.sizeGB !== undefined ? nextVolRaw.sizeGB : cfg.volume.sizeGB;
      const rawNextSizeNum =
        typeof rawNextSizeInput === 'boolean' || rawNextSizeInput === '' || rawNextSizeInput === null
          ? NaN
          : Number(rawNextSizeInput);
      if (!Number.isInteger(rawNextSizeNum) || rawNextSizeNum < 1 || rawNextSizeNum > 128) {
        throw badRequest('RAMDisk sizeGB must be an integer between 1 and 128.');
      }
      const nextSizeGB = rawNextSizeNum;
      const nextDynamic = nextVolRaw.dynamic !== undefined ? Boolean(nextVolRaw.dynamic) : cfg.volume.dynamic;
      const rawNextBlockInput = nextVolRaw.blockSizeExp !== undefined ? nextVolRaw.blockSizeExp : cfg.volume.blockSizeExp;
      const rawNextBlockNum =
        typeof rawNextBlockInput === 'boolean' || rawNextBlockInput === '' || rawNextBlockInput === null
          ? NaN
          : Number(rawNextBlockInput);
      if (!Number.isInteger(rawNextBlockNum) || rawNextBlockNum < 12 || rawNextBlockNum > 30) {
        throw badRequest('blockSizeExp must be an integer between 12 and 30.');
      }
      const nextBlockExp = rawNextBlockNum;
      const nextLabel = nextVolRaw.label !== undefined ? validateLabel(nextVolRaw.label) : cfg.volume.label;
      const nextDefender =
        sys?.defenderAvailable && nextVolRaw.defenderExclusion !== undefined
          ? Boolean(nextVolRaw.defenderExclusion)
          : cfg.volume.defenderExclusion;

      const nextSubfolder =
        nextBuildRaw.rootSubfolder !== undefined ? validateRootSubfolder(nextBuildRaw.rootSubfolder) : cfg.build.rootSubfolder;
      const nextBuild = {
        ...cfg.build,
        ...nextBuildRaw,
        rootSubfolder: nextSubfolder,
        ccacheMaxSizeMB: validateCcacheMaxSizeMB(nextBuildRaw.ccacheMaxSizeMB, cfg.build.ccacheMaxSizeMB),
        vmWarmupTriggerMB: validateNonNegativeInt(
          nextBuildRaw.vmWarmupTriggerMB,
          cfg.build.vmWarmupTriggerMB,
          'vmWarmupTriggerMB'
        ),
        vmWarmupTargetMB: validateNonNegativeInt(
          nextBuildRaw.vmWarmupTargetMB,
          cfg.build.vmWarmupTargetMB,
          'vmWarmupTargetMB'
        ),
        lowSpaceWarnMB: validateNonNegativeInt(
          nextBuildRaw.lowSpaceWarnMB,
          cfg.build.lowSpaceWarnMB,
          'lowSpaceWarnMB'
        ),
      };

      const volumeChanged =
        nextDrive !== cfg.volume.driveLetter ||
        nextSizeGB !== cfg.volume.sizeGB ||
        nextDynamic !== cfg.volume.dynamic ||
        nextBlockExp !== cfg.volume.blockSizeExp ||
        nextLabel !== cfg.volume.label;

      const defenderChanged = Boolean(sys?.defenderAvailable) && nextDefender !== cfg.volume.defenderExclusion;
      const subfolderChanged = nextSubfolder !== cfg.build.rootSubfolder;

      if (volumeChanged && cfg.ownershipMode === 'adopted') {
        const err = new Error('Adopted RAMDisk volume settings are locked. Click "Take Over / Manage Volume" first.');
        err.httpStatus = 409;
        throw err;
      }

      if (volumeChanged) {
        if (!rawPayload.confirmRebuild) {
          const err = new Error('Volume setting changes require confirmRebuild: true.');
          err.httpStatus = 400;
          throw err;
        }
        if (!nextDynamic && sys?.maxStaticSizeGB && nextSizeGB > sys.maxStaticSizeGB) {
          throw badRequest(`Static size ${nextSizeGB} GB exceeds safe virtual commit (${sys.maxStaticSizeGB} GB).`);
        }
        const userSid = await resolveCurrentUserSid();
        if (!userSid) {
          throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
        }
        const oldRamRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
        const { prevCfg } = await publishPendingJobAndVerifyUnlocked('Rebuild', nextDrive, oldRamRoot);

        let elevMountedNewVolume = false;
        try {
          await writeConfigSafe({ ...prevCfg, state: 'rebuilding', pendingJob: { requestId: crypto.randomUUID(), action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: nextDrive } });
          activeUiJob = { action: 'Rebuild', phase: 'rebuilding', message: `Rebuilding RAMDisk ${nextDrive}:\\…`, logs: [], elevatedState: null, startedAt: new Date().toISOString(), error: null };
          bumpSeq();

          const psArgs = [
            '-Action',
            'Rebuild',
            '-DriveLetter',
            nextDrive,
            '-OldDriveLetter',
            cfg.volume.driveLetter || nextDrive,
            '-Label',
            nextLabel,
            '-SizeGB',
            String(nextSizeGB),
            '-Dynamic',
            nextDynamic ? '1' : '0',
            '-BlockSizeExp',
            String(nextBlockExp),
            '-WaitTimeoutSec',
            '30',
          ];
          if (userSid) psArgs.push('-UserSid', userSid);
          if (sys?.defenderAvailable) psArgs.push('-SetDefenderExclusion', nextDefender ? '1' : '0');
          if (rawPayload.forceDismount) psArgs.push('-ForceDismount');

          const elevRes = await invokeElevatedProvisioner(`Rebuild RAMDisk ${nextDrive}:\\`, psArgs);
          if (!elevRes.ok) {
            const err = new Error(formatElevatedFailure(elevRes));
            err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
            throw err;
          }

          const newRamRoot = computeRamRoot(nextDrive, nextSubfolder);
          if (elevRes.rebootRequired) {
            rebootRequiredWhileMounted = Boolean(fs.existsSync(`${nextDrive}:\\`));
            await writeConfigSafe({
              ...prevCfg,
              state: 'reboot_required',
              pendingJob: null,
              volume: { ...prevCfg.volume, driveLetter: nextDrive, sizeGB: nextSizeGB, dynamic: nextDynamic, blockSizeExp: nextBlockExp, label: nextLabel, defenderExclusion: nextDefender },
              build: nextBuild,
            });
          } else {
            rebootRequiredWhileMounted = false;
            const nextDriveRoot = `${nextDrive}:\\`;
            if (fs.existsSync(nextDriveRoot)) {
              elevMountedNewVolume = isVolumeWritable(nextDriveRoot);
              ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
              await refreshWindowsExplorerVolumeCache(nextDrive, cfg.volume.driveLetter);
              if (oldRamRoot) {
                await runPsProjectJunctionHelper('relink-all', {
                  oldRamRoot,
                  newRamRoot,
                  generateManualReadme: nextBuild.generateManualReadme,
                });
              }
            }
            await writeConfigSafe({
              ...prevCfg,
              state: elevMountedNewVolume ? 'active' : 'unmounted',
              pendingJob: null,
              volume: { ...prevCfg.volume, driveLetter: nextDrive, sizeGB: nextSizeGB, dynamic: nextDynamic, blockSizeExp: nextBlockExp, label: nextLabel, defenderExclusion: nextDefender },
              build: nextBuild,
            });
          }

          activeUiJob = null;
          const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
          bumpSeq();
          return { ok: true, tier: 'rebuild', state: snap };
        } catch (err) {
          if (elevMountedNewVolume) {
            await writeConfigSafe({
              ...prevCfg,
              state: 'active',
              pendingJob: null,
              volume: { ...prevCfg.volume, driveLetter: nextDrive, sizeGB: nextSizeGB, dynamic: nextDynamic, blockSizeExp: nextBlockExp, label: nextLabel, defenderExclusion: nextDefender },
              build: nextBuild,
            });
          } else {
            const prevDrive = prevCfg.volume.driveLetter;
            const prevDriveRoot = prevDrive ? `${prevDrive}:\\` : null;
            const prevMountedWritable = Boolean(prevDriveRoot && fs.existsSync(prevDriveRoot) && isVolumeWritable(prevDriveRoot));
            const restoredState =
              prevCfg.state === 'reboot_required'
                ? 'reboot_required'
                : prevMountedWritable
                  ? 'active'
                  : prevDrive
                    ? 'unmounted'
                    : 'dormant';
            await writeConfigSafe({ ...prevCfg, state: restoredState, pendingJob: null });
          }
          activeUiJob = null;
          lastErrorBanner = err.message;
          bumpSeq();
          throw err;
        }
      }

      if (defenderChanged && !subfolderChanged) {
        try {
          activeUiJob = {
            action: 'SetDefenderExclusion',
            phase: 'defender',
            message: 'Updating Windows Defender RAMDisk exclusion…',
            logs: [],
            elevatedState: null,
            startedAt: new Date().toISOString(),
            error: null,
          };
          bumpSeq();
          const psArgs = [
            '-Action',
            'SetDefenderExclusion',
            '-DriveLetter',
            cfg.volume.driveLetter,
            '-SetDefenderExclusion',
            nextDefender ? '1' : '0',
          ];
          const elevRes = await invokeElevatedProvisioner('Update Windows Defender RAMDisk Exclusion', psArgs);
          if (!elevRes.ok) {
            const err = new Error(formatElevatedFailure(elevRes));
            err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
            throw err;
          }
          if (cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
            const ramRoot = computeRamRoot(cfg.volume.driveLetter, nextSubfolder);
            syncCcacheConf(ramRoot, nextBuild.ccacheMaxSizeMB);
          }
          await writeConfigSafe({
            ...cfg,
            volume: { ...cfg.volume, defenderExclusion: nextDefender },
            build: nextBuild,
          });
          activeUiJob = null;
          const snap = await buildStateSnapshot({ refreshScan: true });
          bumpSeq();
          return { ok: true, tier: 'security', state: snap };
        } catch (err) {
          activeUiJob = null;
          lastErrorBanner = err.message;
          bumpSeq();
          throw err;
        }
      }

      // Instant Tier (Build, Cache & Warm-Up only; optional atomic MoveRootSubfolder)
      if (subfolderChanged && cfg.volume.driveLetter) {
        const oldRamRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder);
        const newRamRoot = computeRamRoot(cfg.volume.driveLetter, nextSubfolder);
        for (const sub of ['builds', 'cache', 'temp', 'plugins']) {
          const oldSubDir = path.join(oldRamRoot, sub);
          const newSubDir = path.join(newRamRoot, sub);
          if (isSubPath(oldSubDir, newSubDir) || isSubPath(newSubDir, oldSubDir)) {
            throw badRequest(
              `Cannot move rootSubfolder from '${cfg.build.rootSubfolder || '\\'}' to '${nextSubfolder || '\\'}': '${oldSubDir}' and '${newSubDir}' overlap.`
            );
          }
        }
        const { prevCfg } = await publishPendingJobAndVerifyUnlocked('MoveRootSubfolder', cfg.volume.driveLetter, oldRamRoot);
        try {
          if (fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
            ensureDirSync(newRamRoot);
            for (const sub of ['builds', 'cache', 'temp', 'plugins']) {
              const sPath = path.join(oldRamRoot, sub);
              let sExists = true;
              try {
                fs.lstatSync(sPath);
              } catch (err) {
                if (err?.code === 'ENOENT') {
                  sExists = false;
                } else {
                  throw err;
                }
              }
              if (sExists) {
                moveDirAcrossOrSameVolume(sPath, path.join(newRamRoot, sub));
              }
            }
            ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
            await runPsProjectJunctionHelper('relink-all', {
              oldRamRoot,
              newRamRoot,
              generateManualReadme: nextBuild.generateManualReadme,
            });
          }
          await writeConfigSafe({ ...prevCfg, pendingJob: null, build: nextBuild });
        } catch (err) {
          await writeConfigSafe({ ...prevCfg, pendingJob: null });
          throw err;
        }
      } else {
        if (cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
          const ramRoot = computeRamRoot(cfg.volume.driveLetter, nextSubfolder);
          syncCcacheConf(ramRoot, nextBuild.ccacheMaxSizeMB);
        }
        await writeConfigSafe({ ...cfg, build: nextBuild });
      }

      let appliedTier = 'instant';
      if (defenderChanged && sys?.defenderAvailable) {
        try {
          activeUiJob = {
            action: 'SetDefenderExclusion',
            phase: 'defender',
            message: 'Updating Windows Defender RAMDisk exclusion…',
            logs: [],
            elevatedState: null,
            startedAt: new Date().toISOString(),
            error: null,
          };
          bumpSeq();
          const psArgs = ['-Action', 'SetDefenderExclusion', '-DriveLetter', cfg.volume.driveLetter, '-SetDefenderExclusion', nextDefender ? '1' : '0'];
          const elevRes = await invokeElevatedProvisioner('Update Windows Defender RAMDisk Exclusion', psArgs);
          if (!elevRes.ok) {
            const err = new Error(formatElevatedFailure(elevRes));
            err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
            throw err;
          }
          const cur = readConfigSync();
          await writeConfigSafe({ ...cur, volume: { ...cur.volume, defenderExclusion: nextDefender } });
          activeUiJob = null;
          appliedTier = 'security';
        } catch (err) {
          activeUiJob = null;
          lastErrorBanner = err.message;
          bumpSeq();
          throw err;
        }
      }

      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, tier: appliedTier, state: snap };
    }

    if (actionKey === 'deletebuild') {
      const cfg = readConfigSync();
      let projectKey;
      try {
        projectKey = validateProjectKey(rawPayload.projectKey);
      } catch (err) {
        err.httpStatus = 400;
        throw err;
      }
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      if (!ramRoot) {
        const err = new Error('No active RAMDisk configured.');
        err.httpStatus = 409;
        throw err;
      }

      const buildsRoot = path.resolve(path.join(ramRoot, 'builds'));
      const ramBuildRoot = path.resolve(path.join(buildsRoot, projectKey));
      const rel = path.relative(buildsRoot, ramBuildRoot);
      const relSegs = rel ? rel.split(/[\\/]/).filter(Boolean) : [];
      if (
        !rel ||
        path.isAbsolute(rel) ||
        relSegs.length !== 2 ||
        relSegs[0] === '.' ||
        relSegs[0] === '..' ||
        relSegs[1] === '.' ||
        relSegs[1] === '..' ||
        path.dirname(path.dirname(ramBuildRoot)).toLowerCase() !== buildsRoot.toLowerCase()
      ) {
        const err = new Error('Invalid projectKey path containment.');
        err.httpStatus = 400;
        throw err;
      }

      const { buildLocksByKey } = await scanLocks(ramRoot);
      const locks = buildLocksByKey.get(projectKey) || [];
      if (locks.length > 0) {
        const err = new Error(`Cannot delete '${projectKey}': locked by PID ${locks[0].pid} (${locks[0].kind}).`);
        err.httpStatus = 409;
        throw err;
      }

      const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
      const store = readProjectsSync();
      const stored = store.projects[projectKey] || null;
      const sourcePath = meta?.sourcePath || stored?.sourcePath || '';

      deleteDirectorySafe(ramBuildRoot);
      // Remove empty parent folder inside builds\
      const parentDir = path.dirname(ramBuildRoot);
      try {
        const pStat = fs.lstatSync(parentDir);
        if (!pStat.isSymbolicLink() && pStat.isDirectory() && fs.readdirSync(parentDir).length === 0) {
          fs.rmdirSync(parentDir);
        }
      } catch {}

      if (sourcePath && fs.existsSync(sourcePath)) {
        await runPsProjectJunctionHelper('remove-project-junctions', {
          sourcePath,
          ramRoot,
          historicalRamRoots: stored?.historicalRamRoots || [],
          junctionedDirs: stored?.junctionedDirs || [],
        });
      }

      await removeProjectsKeysSafe([projectKey]);

      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'deleteplugindata') {
      const cfg = readConfigSync();
      let pluginName;
      try {
        pluginName = validatePluginName(rawPayload.pluginName);
      } catch (err) {
        err.httpStatus = 400;
        throw err;
      }
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      if (!ramRoot) {
        const err = new Error('No active RAMDisk configured.');
        err.httpStatus = 409;
        throw err;
      }

      const { pluginLocksByName } = await scanLocks(ramRoot);
      const locks = pluginLocksByName.get(pluginName) || [];
      if (locks.length > 0) {
        const err = new Error(`Cannot delete plugin data '${pluginName}': in use by PID ${locks[0].pid}.`);
        err.httpStatus = 409;
        throw err;
      }

      const pluginDir = path.join(ramRoot, 'plugins', pluginName);
      deleteDirectorySafe(pluginDir);
      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'clearcaches') {
      const cfg = readConfigSync();
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      if (!ramRoot || !fs.existsSync(ramRoot)) {
        const err = new Error('RAMDisk is not mounted.');
        err.httpStatus = 409;
        throw err;
      }
      const { buildLocksByKey } = await scanLocks(ramRoot);
      if (buildLocksByKey.size > 0) {
        const first = [...buildLocksByKey.values()][0][0];
        const err = new Error(`Cannot clear caches while build '${first.projectKey}' (PID ${first.pid}) is active.`);
        err.httpStatus = 409;
        throw err;
      }

      const ccacheInfo = await detectCcacheInfo(cfg);
      const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
      let ccacheStat = null;
      try {
        ccacheStat = fs.lstatSync(ccacheDir);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (ccacheStat?.isSymbolicLink()) {
        deleteDirectorySafe(ccacheDir);
      } else if (ccacheInfo.installed && ccacheInfo.path) {
        try {
          await runExe(ccacheInfo.path, ['-C'], { timeoutMs: 10000, extraEnv: { CCACHE_DIR: ccacheDir } });
        } catch {}
      } else if (ccacheStat && !ccacheStat.isSymbolicLink() && ccacheStat.isDirectory()) {
        for (const ent of fs.readdirSync(ccacheDir)) {
          if (ent.toLowerCase() === 'ccache.conf') continue;
          deleteDirectorySafe(path.join(ccacheDir, ent));
        }
      }
      syncCcacheConf(ramRoot, cfg.build.ccacheMaxSizeMB);

      for (const sub of ['cache\\sccache', 'cache\\go-build']) {
        const target = path.join(ramRoot, sub);
        let tStat = null;
        try {
          tStat = fs.lstatSync(target);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (tStat?.isSymbolicLink()) {
          deleteDirectorySafe(target);
        } else if (tStat && !tStat.isSymbolicLink() && tStat.isDirectory()) {
          for (const ent of fs.readdirSync(target)) {
            deleteDirectorySafe(path.join(target, ent));
          }
        }
      }

      // Empty temp\* children while preserving temp\ and temp\ccache\ (never touch plugins\ or cache\deps\pio-libdeps\)
      const tempDir = path.join(ramRoot, 'temp');
      let tempStat = null;
      try {
        tempStat = fs.lstatSync(tempDir);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (tempStat?.isSymbolicLink()) {
        deleteDirectorySafe(tempDir);
        ensureDirSync(tempDir);
      } else if (tempStat && !tempStat.isSymbolicLink() && tempStat.isDirectory()) {
        for (const ent of fs.readdirSync(tempDir)) {
          const full = path.join(tempDir, ent);
          if (ent.toLowerCase() === 'ccache') {
            let cStat = null;
            try {
              cStat = fs.lstatSync(full);
            } catch (err) {
              if (err?.code !== 'ENOENT') throw err;
            }
            if (cStat?.isSymbolicLink()) {
              deleteDirectorySafe(full);
            } else if (cStat && !cStat.isSymbolicLink() && cStat.isDirectory()) {
              for (const cEnt of fs.readdirSync(full)) {
                deleteDirectorySafe(path.join(full, cEnt));
              }
            } else if (cStat) {
              deleteDirectorySafe(full);
            }
          } else {
            deleteDirectorySafe(full);
          }
        }
      }
      ensureDirSync(path.join(tempDir, 'ccache'));

      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'clearpooleddeps') {
      const cfg = readConfigSync();
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      if (!ramRoot || !fs.existsSync(ramRoot)) {
        const err = new Error('RAMDisk is not mounted.');
        err.httpStatus = 409;
        throw err;
      }
      const { buildLocksByKey } = await scanLocks(ramRoot);
      if (buildLocksByKey.size > 0) {
        const first = [...buildLocksByKey.values()][0][0];
        const err = new Error(`Cannot clear pooled deps while build '${first.projectKey}' (PID ${first.pid}) is active.`);
        err.httpStatus = 409;
        throw err;
      }

      const poolDir = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps');
      let poolStat = null;
      try {
        poolStat = fs.lstatSync(poolDir);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (poolStat?.isSymbolicLink()) {
        deleteDirectorySafe(poolDir);
      } else if (poolStat && !poolStat.isSymbolicLink() && poolStat.isDirectory()) {
        for (const ent of fs.readdirSync(poolDir)) {
          deleteDirectorySafe(path.join(poolDir, ent));
        }
      }
      await runPsProjectJunctionHelper('clean-dangling-libdeps', { ramRoot });

      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    if (actionKey === 'pruneorphans') {
      const cfg = readConfigSync();
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      if (!ramRoot || !fs.existsSync(ramRoot)) {
        const err = new Error('RAMDisk is not mounted.');
        err.httpStatus = 409;
        throw err;
      }
      await discoverAndScanRamDisk(cfg, await detectCcacheInfo(cfg), { skipProbe: true });
      const lockedOrphans = cachedScan.builds.filter((b) => b.isOrphan && b.locked);
      if (lockedOrphans.length > 0) {
        const err = new Error(`Orphan '${lockedOrphans[0].projectKey}' is locked by PID ${lockedOrphans[0].locks[0].pid}.`);
        err.httpStatus = 409;
        throw err;
      }
      let pruned = 0;
      const orphanKeys = [];
      for (const b of cachedScan.builds) {
        if (!b.isOrphan) continue;
        if (deleteDirectorySafe(b.ramBuildRoot)) {
          pruned++;
        }
        const parentDir = path.dirname(b.ramBuildRoot);
        try {
          const pStat = fs.lstatSync(parentDir);
          if (!pStat.isSymbolicLink() && pStat.isDirectory() && fs.readdirSync(parentDir).length === 0) {
            fs.rmdirSync(parentDir);
          }
        } catch {}
        orphanKeys.push(b.projectKey);
      }
      await removeProjectsKeysSafe(orphanKeys, { pruneMissingSources: true });
      const snap = await buildStateSnapshot({ refreshScan: true });
      bumpSeq();
      return { ok: true, pruned, state: snap };
    }

    if (actionKey === 'uninstall' || actionKey === 'returntodormant' || actionKey === 'disconnect') {
      const cfg = readConfigSync();
      if (cfg.pendingJob) {
        const err = new Error(
          `Cannot ${rawAction || 'uninstall'} while '${cfg.pendingJob.action || 'job'}' is in progress.`
        );
        err.httpStatus = 409;
        throw err;
      }
      const uninstallDriver = Boolean(rawPayload.uninstallDriver);
      const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
      const mounted = Boolean(cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`));

      const store = readProjectsSync();
      const detachAllProjects = async () => {
        for (const ent of Object.values(store.projects)) {
          if (ent?.sourcePath && fs.existsSync(ent.sourcePath)) {
            await runPsProjectJunctionHelper('remove-project-junctions', {
              sourcePath: ent.sourcePath,
              ramRoot: ramRoot || ent.ramRoot || '',
              historicalRamRoots: ent.historicalRamRoots || [],
              junctionedDirs: ent.junctionedDirs || [],
            });
          }
        }
      };

      if (cfg.state === 'reboot_required' || (cfg.ownershipMode === 'adopted' && !mounted) || actionKey === 'returntodormant') {
        if (mounted && ramRoot) {
          const { prevCfg } = await publishPendingJobAndVerifyUnlocked('Disconnect', cfg.volume.driveLetter, ramRoot);
          try {
            await detachAllProjects();
            rebootRequiredWhileMounted = false;
            await writeConfigSafe({ ...createDefaultConfig(), build: { ...prevCfg.build, rootSubfolder: '' } });
          } catch (err) {
            await writeConfigSafe({ ...prevCfg, pendingJob: null });
            throw err;
          }
        } else {
          await detachAllProjects();
          rebootRequiredWhileMounted = false;
          await writeConfigSafe({ ...createDefaultConfig(), build: { ...cfg.build, rootSubfolder: '' } });
        }
        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        bumpSeq();
        return { ok: true, state: snap };
      }

      if (cfg.ownershipMode === 'adopted') {
        const { prevCfg } = await publishPendingJobAndVerifyUnlocked('Disconnect', cfg.volume.driveLetter, mounted ? ramRoot : null);
        try {
          await detachAllProjects();
          rebootRequiredWhileMounted = false;
          await writeConfigSafe({ ...createDefaultConfig(), build: { ...prevCfg.build, rootSubfolder: '' } });
        } catch (err) {
          await writeConfigSafe({ ...prevCfg, pendingJob: null });
          throw err;
        }
        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        bumpSeq();
        return { ok: true, state: snap };
      }

      // Managed disk unmount / uninstall
      const sys = await detectSystemEnvironment();
      const activeUpper = cfg.volume.driveLetter ? cfg.volume.driveLetter.toUpperCase() : null;
      const otherAimDisks = (sys.aimDisks || []).filter(
        (d) => !activeUpper || String(d.driveLetter).toUpperCase() !== activeUpper
      );
      if (uninstallDriver && otherAimDisks.length > 0) {
        const err = new Error('Cannot uninstall AIM Toolkit driver while other non-managed AIM virtual disks exist.');
        err.httpStatus = 409;
        throw err;
      }

      const provAction = uninstallDriver ? 'UninstallAll' : 'Unmount';
      const { prevCfg } = await publishPendingJobAndVerifyUnlocked(provAction, cfg.volume.driveLetter, mounted ? ramRoot : null);
      try {
        activeUiJob = {
          action: provAction,
          phase: 'detaching',
          message: '1. Detaching tracked project junctions…',
          logs: [],
          elevatedState: null,
          startedAt: new Date().toISOString(),
          error: null,
        };
        bumpSeq();
        await detachAllProjects();
        const psArgs = ['-Action', provAction, '-OldDriveLetter', cfg.volume.driveLetter, '-WaitTimeoutSec', '30'];
        if (rawPayload.forceDismount) psArgs.push('-ForceDismount');
        if (uninstallDriver) psArgs.push('-UninstallDriver');

        const elevRes = await invokeElevatedProvisioner(
          uninstallDriver ? `Unmount ${cfg.volume.driveLetter}:\\ & Uninstall AIM Toolkit` : `Unmount RAMDisk ${cfg.volume.driveLetter}:\\`,
          psArgs
        );
        if (!elevRes.ok) {
          const err = new Error(formatElevatedFailure(elevRes));
          err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
          throw err;
        }

        activeUiJob = null;
        rebootRequiredWhileMounted = false;
        await refreshWindowsExplorerVolumeCache(null, cfg.volume.driveLetter);
        await writeConfigSafe({ ...createDefaultConfig(), build: { ...prevCfg.build, rootSubfolder: '' } });
        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        bumpSeq();
        return { ok: true, state: snap };
      } catch (err) {
        activeUiJob = null;
        await writeConfigSafe({ ...prevCfg, pendingJob: null });
        lastErrorBanner = err.message;
        bumpSeq();
        throw err;
      }
    }

    const err = new Error(`Unknown action '${rawAction}'.`);
    err.httpStatus = 400;
    throw err;
    } finally {
      actionInFlight = null;
    }
  }

  // Dedicated 127.0.0.1:0 Loopback IPC Server
  const ipcBearerToken = crypto.randomBytes(32).toString('hex');
  const expectedBearer = Buffer.from(`Bearer ${ipcBearerToken}`, 'utf8');

  const ipcServer = http.createServer((req, res) => {
    const reqUrl = new URL(req.url || '/', 'http://127.0.0.1');
    if (reqUrl.pathname !== '/ipc/notify') {
      res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'not_found' }));
      return;
    }
    if (req.method !== 'POST') {
      res.writeHead(405, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'method_not_allowed' }));
      return;
    }

    const authHeader = Buffer.from(String(req.headers.authorization || ''), 'utf8');
    if (authHeader.length !== expectedBearer.length || !crypto.timingSafeEqual(authHeader, expectedBearer)) {
      res.writeHead(401, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'unauthorized' }));
      return;
    }

    const chunks = [];
    let total = 0;
    let aborted = false;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_IPC_BODY_BYTES) {
        aborted = true;
        res.writeHead(413, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'payload_too_large' }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (aborted) return;
      let parsed = null;
      try {
        parsed = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      } catch {
        res.writeHead(400, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'invalid_json' }));
        return;
      }
      const eventName = typeof parsed?.event === 'string' ? parsed.event.trim() : '';
      if (!VALID_IPC_EVENTS.has(eventName)) {
        res.writeHead(400, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: `invalid_event: ${eventName}` }));
        return;
      }

      const seq = bumpSeq();
      // Trigger non-blocking lazy rescan so /api/stream receives fresh lock/size state immediately
      buildStateSnapshot({ refreshScan: true })
        .then(() => bumpSeq())
        .catch(() => {});

      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, seq }));
    });
  });

  await new Promise((resolve, reject) => {
    ipcServer.once('error', reject);
    ipcServer.listen(0, '127.0.0.1', () => {
      ipcServer.removeListener('error', reject);
      resolve();
    });
  });

  const ipcPort = ipcServer.address().port;
  await aclPromise;
  writeAtomicUtf8(
    RUNTIME_PATH,
    JSON.stringify({
      port: ipcPort,
      token: ipcBearerToken,
      pid: process.pid,
      startedAt: new Date().toISOString(),
    }) + '\n'
  );

  await reconcilePendingJobOnStartup();
  if (!options.disableAutoScan) {
    await buildStateSnapshot({ refreshScan: true, refreshProbe: true, allowNetwork: false }).catch(() => {});
  }

  // SidecarApp setup (save/restore ANTIGRAVITY_* env around construction for isolated tests)
  const hasCustomWebPort = options.webPort !== undefined && options.webPort !== null;
  const hasCustomUiToken = options.uiToken !== undefined && options.uiToken !== null;
  const savedSidecarEnv = {
    ANTIGRAVITY_LS_ADDRESS: process.env.ANTIGRAVITY_LS_ADDRESS,
    ANTIGRAVITY_CSRF_TOKEN: process.env.ANTIGRAVITY_CSRF_TOKEN,
    ANTIGRAVITY_SIDECAR_WEB_PORT: process.env.ANTIGRAVITY_SIDECAR_WEB_PORT,
    ANTIGRAVITY_SIDECAR_UI_TOKEN: process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN,
  };
  let app;
  try {
    if (hasCustomWebPort || hasCustomUiToken) {
      if (!process.env.ANTIGRAVITY_LS_ADDRESS) process.env.ANTIGRAVITY_LS_ADDRESS = '127.0.0.1:1';
      if (!process.env.ANTIGRAVITY_CSRF_TOKEN) process.env.ANTIGRAVITY_CSRF_TOKEN = 'sidecar-local';
    }
    if (hasCustomWebPort) process.env.ANTIGRAVITY_SIDECAR_WEB_PORT = String(options.webPort);
    if (hasCustomUiToken) process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN = String(options.uiToken);
    app = new SidecarApp();
  } finally {
    if (hasCustomWebPort || hasCustomUiToken) {
      for (const [k, v] of Object.entries(savedSidecarEnv)) {
        if (v === undefined) delete process.env[k];
        else process.env[k] = v;
      }
    }
  }

  app.page('/', () => {
    const html = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8');
    const initialSnap = buildCachedStateSnapshotSync();
    const initialStateTag = initialSnap
      ? `<script id="crb-initial-state" type="application/json">${JSON.stringify(initialSnap)
          .replace(/</g, '\\u003c')
          .replace(/\u2028/g, '\\u2028')
          .replace(/\u2029/g, '\\u2029')}</script>\n  `
      : '';
    const rendered = html
      .replace('href="/styles.css"', `href="/styles.css?v=${getAssetVersion('styles.css')}"`)
      .replace('src="/app.js"', `src="/app.js?v=${getAssetVersion('app.js')}"`)
      .replace('<script src="/app.js', `${initialStateTag}<script src="/app.js`);
    return new Response(rendered, {
      contentType: 'text/html; charset=utf-8',
      headers: { 'Cache-Control': 'no-store' },
    });
  });

  app.api(
    '/styles.css',
    () =>
      new Response(fs.readFileSync(path.join(__dirname, 'styles.css'), 'utf8'), {
        contentType: 'text/css; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

  app.api(
    '/app.js',
    () =>
      new Response(fs.readFileSync(path.join(__dirname, 'app.js'), 'utf8'), {
        contentType: 'application/javascript; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

  app.api(
    '/assets/logo.svg',
    () =>
      new Response(fs.readFileSync(LOGO_PATH, 'utf8'), {
        contentType: 'image/svg+xml; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

  app.api(
    '/api/state',
    async (data) => {
      if (data?.cached === true && cachedSystemProbe) {
        const snap = buildCachedStateSnapshotSync();
        scheduleBackgroundRefresh();
        return { ok: true, seq: stateSeq, cached: true, state: snap };
      }
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      return { ok: true, seq: stateSeq, state: snap };
    },
    'POST'
  );

  app.api(
    '/api/stream',
    async (data) => {
      const sinceSeq = Number(data?.sinceSeq ?? 0);
      const rawWait = Number(data?.waitMs ?? 12000);
      const waitMs = Number.isFinite(rawWait) ? Math.min(Math.max(0, rawWait), MAX_STREAM_WAIT_MS) : 12000;

      if (stateSeq > sinceSeq || waitMs === 0) {
        return {
          ok: true,
          seq: stateSeq,
          changed: stateSeq > sinceSeq,
          state: await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork: false }),
        };
      }

      const changed = await new Promise((resolve) => {
        const waiter = { resolve, timer: null };
        waiter.timer = setTimeout(() => {
          streamWaiters.delete(waiter);
          resolve(false);
        }, waitMs);
        streamWaiters.add(waiter);
      });

      return {
        ok: true,
        seq: stateSeq,
        changed: Boolean(changed) || stateSeq > sinceSeq,
        state: await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork: false }),
      };
    },
    'POST'
  );

  app.api(
    '/api/action',
    async (data) => {
      try {
        return await handleAction(data || {});
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return new Response(
          JSON.stringify({
            ok: false,
            error: err?.message || 'Action failed',
            exitCode: err?.exitCode ?? null,
            outcome: err?.outcome ?? null,
          }),
          {
            status,
            contentType: 'application/json; charset=utf-8',
          }
        );
      }
    },
    'POST'
  );

  const webServer = await app.run();
  const webPort = webServer?.address?.()?.port ?? Number(options.webPort || process.env.ANTIGRAVITY_SIDECAR_WEB_PORT || 0);

  async function close() {
    if (closed) return;
    closed = true;
    for (const w of streamWaiters) {
      clearTimeout(w.timer);
      w.resolve(false);
    }
    streamWaiters.clear();
    if (backgroundRefreshPromise) {
      await backgroundRefreshPromise.catch(() => {});
    }
    if (aimCheckPromise) {
      await aimCheckPromise.catch(() => {});
    }

    try {
      const rt = readJsonSafe(RUNTIME_PATH, null);
      if (rt && rt.pid === process.pid && rt.port === ipcPort) {
        fs.rmSync(RUNTIME_PATH, { force: true });
      }
    } catch {}

    await new Promise((resolve) => {
      try {
        ipcServer.close(() => resolve());
      } catch {
        resolve();
      }
    });
    try {
      await app.close();
    } catch {}
  }

  if (options.registerSignalHandlers !== false) {
    const onSig = () => {
      close().finally(() => process.exit(0));
    };
    process.on('SIGINT', onSig);
    process.on('SIGTERM', onSig);
  }

  return {
    app,
    ipcServer,
    ipcPort,
    ipcBearerToken,
    webServer,
    webPort,
    dataDir: DATA_DIR,
    close,
  };
}

if (isEntrypoint()) {
  startManager().catch((err) => {
    console.error('[cached-ram-build] fatal startup error:', err);
    process.exit(1);
  });
}
