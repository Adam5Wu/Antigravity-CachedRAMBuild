import fs from 'node:fs';
import path from 'node:path';
import { execFile, execFileSync } from 'node:child_process';
import { getCachedUserSid, isWindowsReservedName } from '../../shared/js/dataDir.mjs';
import { writeFileAtomicAsync, writeFileAtomicSync } from '../../shared/js/fsAtomic.mjs';

export function stripBom(text) {
  return typeof text === 'string' && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
}

export function validateTestRunDir(raw) {
  if (typeof raw !== 'string' || !raw.trim()) {
    const err = new Error('Invalid runDir.');
    err.httpStatus = 400;
    throw err;
  }
  const runDir = raw.trim();
  if (
    /[\x00-\x1f<>:"/\\|?*]/.test(runDir) ||
    /^\.+$/.test(runDir) ||
    runDir.includes('..') ||
    runDir.endsWith('.') ||
    isWindowsReservedName(runDir)
  ) {
    const err = new Error(`Invalid runDir '${raw}'.`);
    err.httpStatus = 400;
    throw err;
  }
  return runDir;
}

const RETAINED_ISO_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;
const MIN_VALID_TS_MS = Date.UTC(2000, 0, 1);
const MAX_VALID_TS_MS = Date.UTC(2100, 0, 1);

export function readRetainedMetaSafe(runDir) {
  if (!runDir || typeof runDir !== 'string') return null;
  const metaPath = path.join(runDir, '.crb-retained.json');
  let st;
  try {
    st = fs.lstatSync(metaPath);
  } catch {
    return null;
  }
  if (st.isSymbolicLink() || !st.isFile() || st.size <= 0 || st.size > 16384) {
    return null;
  }
  let parsed;
  try {
    const raw = stripBom(fs.readFileSync(metaPath, 'utf8'));
    if (!raw.trim()) return null;
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
  if (parsed.schemaVersion !== 1 || parsed.status !== 'failed') return null;
  if (typeof parsed.finishedAtUtc !== 'string' || typeof parsed.expiresAtUtc !== 'string') return null;
  if (!RETAINED_ISO_RE.test(parsed.finishedAtUtc) || !RETAINED_ISO_RE.test(parsed.expiresAtUtc)) return null;
  const finishedMs = Date.parse(parsed.finishedAtUtc);
  const expiresMs = Date.parse(parsed.expiresAtUtc);
  if (
    !Number.isFinite(finishedMs) ||
    !Number.isFinite(expiresMs) ||
    finishedMs < MIN_VALID_TS_MS ||
    finishedMs > MAX_VALID_TS_MS ||
    expiresMs < MIN_VALID_TS_MS ||
    expiresMs > MAX_VALID_TS_MS
  ) {
    return null;
  }
  let retainStartedMs = finishedMs;
  if (typeof parsed.retainStartedAtUtc === 'string' && RETAINED_ISO_RE.test(parsed.retainStartedAtUtc)) {
    const parsedStartMs = Date.parse(parsed.retainStartedAtUtc);
    if (
      Number.isFinite(parsedStartMs) &&
      parsedStartMs >= MIN_VALID_TS_MS &&
      parsedStartMs <= MAX_VALID_TS_MS &&
      parsedStartMs <= expiresMs
    ) {
      retainStartedMs = parsedStartMs;
    }
  }
  return {
    schemaVersion: 1,
    status: 'failed',
    project: typeof parsed.project === 'string' && parsed.project.trim() ? parsed.project.trim() : null,
    exitCode: Number.isInteger(parsed.exitCode) ? parsed.exitCode : null,
    finishedAtUtc: new Date(finishedMs).toISOString(),
    retainStartedAtUtc: new Date(retainStartedMs).toISOString(),
    expiresAtUtc: new Date(expiresMs).toISOString(),
    finishedMs,
    retainStartedMs,
    expiresMs,
  };
}

export function readJsonSafe(filePath, fallback = null) {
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

export function writeAtomicUtf8(targetPath, content) {
  writeFileAtomicSync(targetPath, content, { encoding: 'utf8', ensureDir: true });
}

export async function writeAtomicUtf8Async(targetPath, content) {
  await writeFileAtomicAsync(targetPath, content, { encoding: 'utf8', ensureDir: true });
}

export function isSubPath(parentDir, childDir) {
  const p = path.resolve(parentDir).replace(/[\\/]+$/, '').toLowerCase();
  const c = path.resolve(childDir).replace(/[\\/]+$/, '').toLowerCase();
  return c === p || c.startsWith(p + path.sep);
}

export function splitSubPathSegments(relPath) {
  if (!relPath || typeof relPath !== 'string') return [];
  return relPath.split(/[\\/]+/).filter(Boolean);
}

export function splitRamRootChain(ramRoot) {
  const resolved = path.win32.resolve(String(ramRoot || ''));
  const parsed = path.win32.parse(resolved);
  const rootDriveMatch = parsed.root.match(/^([A-Za-z]):\\$/);
  if (rootDriveMatch && rootDriveMatch[1].toUpperCase() !== 'C') {
    return {
      baseRoot: parsed.root,
      baseSegments: splitSubPathSegments(resolved.slice(parsed.root.length)),
    };
  }
  return { baseRoot: resolved, baseSegments: [] };
}

export function isSafeNonSymlinkDir(dirPath, { allowMissing = false } = {}) {
  try {
    const st = fs.lstatSync(dirPath);
    return !st.isSymbolicLink() && st.isDirectory();
  } catch (err) {
    if (allowMissing && err?.code === 'ENOENT') return true;
    return false;
  }
}

// SYNC-INVARIANT [SYNC-CRB-RO-RESOLVER]: Mirror of CRB/sidecars/manager/ps/_ps-common.ps1:Test-CrbNoReparseChain. Keep both implementations in sync.
export function checkSafePathChain(baseRoot, relSegments = [], { allowMissing = false } = {}) {
  if (!baseRoot || typeof baseRoot !== 'string') {
    return { ok: false, reason: 'invalid-base', target: String(baseRoot || '') };
  }
  const segs = Array.isArray(relSegments) ? relSegments : splitSubPathSegments(relSegments);
  let cur = path.win32.resolve(baseRoot);
  const checkOne = (target) => {
    let st;
    try {
      st = fs.lstatSync(target);
    } catch (err) {
      if (allowMissing && err?.code === 'ENOENT') {
        return { ok: true, exists: false, target };
      }
      return {
        ok: false,
        reason: err?.code === 'ENOENT' ? 'missing' : 'stat-failed',
        target,
        error: err,
      };
    }
    if (st.isSymbolicLink()) {
      return { ok: false, reason: 'reparse-point', target };
    }
    if (!st.isDirectory()) {
      return { ok: false, reason: 'not-directory', target };
    }
    return { ok: true, exists: true, target };
  };

  const baseCheck = checkOne(cur);
  if (!baseCheck.ok) return baseCheck;
  if (!baseCheck.exists && allowMissing) {
    return { ok: true, exists: false, target: cur };
  }

  for (const rawSeg of segs) {
    const seg = String(rawSeg || '').trim();
    if (!seg || seg === '.' || seg === '..') {
      return { ok: false, reason: 'invalid-segment', target: cur, segment: String(rawSeg || '') };
    }
    cur = path.win32.join(cur, seg);
    const segCheck = checkOne(cur);
    if (!segCheck.ok) return segCheck;
    if (!segCheck.exists && allowMissing) {
      return { ok: true, exists: false, target: cur };
    }
  }
  return { ok: true, exists: true, target: cur };
}
// END SYNC-INVARIANT [SYNC-CRB-RO-RESOLVER]

export function isSafePathChain(baseRoot, relSegments = [], opts = {}) {
  return checkSafePathChain(baseRoot, relSegments, opts).ok;
}

export function assertSafeAncestorChain(baseRoot, relSegments = [], opts = {}) {
  const res = checkSafePathChain(baseRoot, relSegments, opts);
  if (res.ok) return res;
  let message;
  let code = 'UNSAFE_ANCESTOR_PATH';
  if (res.reason === 'reparse-point') {
    code = 'UNSAFE_REPARSE_POINT';
    message = `Refusing to traverse reparse point or symbolic link at '${res.target}'.`;
  } else if (res.reason === 'not-directory') {
    message = `Refusing to traverse non-directory ancestor at '${res.target}'.`;
  } else if (res.reason === 'missing') {
    code = 'ANCESTOR_NOT_FOUND';
    message = `Required directory ancestor '${res.target}' does not exist.`;
  } else if (res.reason === 'invalid-segment') {
    code = 'INVALID_PATH_SEGMENT';
    message = `Refusing to traverse invalid path segment '${res.segment}' under '${res.target}'.`;
  } else {
    message = `Unable to verify directory ancestor '${res.target}': ${res.error?.message || res.reason}.`;
  }
  const err = new Error(message);
  err.httpStatus = 409;
  err.code = code;
  throw err;
}

export function getDirBytesNoFollow(rootDir) {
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

export function getVolumeSpaceStats(driveRoot) {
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

export function isVolumeWritable(targetDir) {
  if (!targetDir || !fs.existsSync(targetDir)) return false;
  const probe = path.join(targetDir, `.crb-probe-${process.pid}-${Date.now()}`);
  try {
    fs.mkdirSync(probe);
    fs.rmdirSync(probe);
    return true;
  } catch {
    try {
      if (fs.existsSync(probe)) fs.rmdirSync(probe);
    } catch {}
    return false;
  }
}

export function buildChildEnv(dataDir, extra = {}) {
  const env = { ...process.env, ...extra };
  delete env.ANTIGRAVITY_EXECUTABLE_DATA_DIR;
  if (dataDir) {
    env.CACHED_RAM_BUILD_DATA_DIR = dataDir;
  }
  return env;
}

function createAbortError(message = 'Operation aborted.', extra = {}) {
  return Object.assign(new Error(message), { name: 'AbortError', ...extra });
}

export function runExe(filePath, args, { timeoutMs = 15000, dataDir = null, extraEnv = {}, signal = null } = {}) {
  if (signal?.aborted) {
    return Promise.reject(createAbortError());
  }
  return new Promise((resolve, reject) => {
    execFile(
      filePath,
      args,
      {
        timeout: timeoutMs,
        windowsHide: true,
        maxBuffer: 4 * 1024 * 1024,
        env: buildChildEnv(dataDir, extraEnv),
        ...(signal ? { signal } : {}),
      },
      (err, stdout, stderr) => {
        if (err) {
          if (err.name === 'AbortError' || err.code === 'ABORT_ERR' || signal?.aborted) {
            return reject(createAbortError(err.message || 'Operation aborted.', { code: err.code }));
          }
          return reject(new Error(`${err.message}${stderr ? `\n${stderr}` : ''}`));
        }
        resolve({ stdout: String(stdout || ''), stderr: String(stderr || '') });
      }
    );
  });
}

export function runPowerShellJson(
  scriptName,
  argsObj = {},
  { psDir, dataDir = null, timeoutMs = 25000, extraEnv = {}, sta = false, signal = null } = {}
) {
  if (signal?.aborted) {
    return Promise.reject(createAbortError());
  }
  return new Promise((resolve, reject) => {
    const scriptPath = path.join(psDir, scriptName);
    const argsB64 = Buffer.from(JSON.stringify(argsObj ?? {}), 'utf8').toString('base64');
    const psArgs = ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', ...(sta ? ['-STA'] : []), '-File', scriptPath];
    execFile(
      'powershell.exe',
      psArgs,
      {
        timeout: timeoutMs,
        windowsHide: true,
        maxBuffer: 8 * 1024 * 1024,
        env: buildChildEnv(dataDir, { ...extraEnv, CRB_PS_ARGS_B64: argsB64 }),
        ...(signal ? { signal } : {}),
      },
      (err, stdout, stderr) => {
        const outText = stripBom(String(stdout || '')).trim();
        const errText = String(stderr || '').trim();
        if (err) {
          if (err.name === 'AbortError' || err.code === 'ABORT_ERR' || signal?.aborted) {
            return reject(createAbortError(err.message || 'Operation aborted.', { code: err.code }));
          }
          const diag = `exitCode=${err.code ?? 'null'} signal=${err.signal ?? 'null'} killed=${Boolean(err.killed)}`;
          const stdoutSnippet = outText ? `\nstdout: ${outText.slice(0, 500)}` : '';
          const stderrSnippet = errText ? `\nstderr: ${errText.slice(0, 1500)}` : '';
          return reject(new Error(`${err.message} [${diag}]${stderrSnippet}${stdoutSnippet}`));
        }
        if (!outText) {
          return resolve({});
        }
        try {
          resolve(JSON.parse(outText));
        } catch (parseErr) {
          reject(new Error(`Invalid JSON from ${scriptName}: ${parseErr.message}\nstdout: ${outText.slice(0, 500)}`));
        }
      }
    );
  });
}

let cachedUserSidSync = null;
const STRICT_SID_RE = /^S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*$/;
const LOOSE_SID_RE = /^S-1-[0-9-]+$/;

export function queryCurrentUserSidSync({ timeoutMs = 10000, strict = false } = {}) {
  const validRe = strict ? STRICT_SID_RE : LOOSE_SID_RE;
  if (cachedUserSidSync && validRe.test(cachedUserSidSync)) return cachedUserSidSync;
  const sharedSid = getCachedUserSid();
  if (sharedSid && validRe.test(sharedSid)) {
    cachedUserSidSync = sharedSid;
    return sharedSid;
  }
  const re = strict ? /"(S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*)"/ : /"(S-1-[0-9-]+)"/;
  try {
    const stdout = execFileSync('whoami.exe', ['/user', '/fo', 'csv', '/nh'], {
      timeout: timeoutMs,
      windowsHide: true,
      encoding: 'utf8',
    });
    const match = String(stdout || '').match(re);
    const sid = match ? match[1] : '';
    if (sid) cachedUserSidSync = sid;
    return sid;
  } catch {
    return '';
  }
}

export function queryCurrentUserSid({ timeoutMs = 10000, strict = false } = {}) {
  const validRe = strict ? STRICT_SID_RE : LOOSE_SID_RE;
  if (cachedUserSidSync && validRe.test(cachedUserSidSync)) return Promise.resolve(cachedUserSidSync);
  const sharedSid = getCachedUserSid();
  if (sharedSid && validRe.test(sharedSid)) {
    cachedUserSidSync = sharedSid;
    return Promise.resolve(sharedSid);
  }
  return new Promise((resolve) => {
    const re = strict ? /"(S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*)"/ : /"(S-1-[0-9-]+)"/;
    execFile('whoami.exe', ['/user', '/fo', 'csv', '/nh'], { timeout: timeoutMs, windowsHide: true }, (err, stdout) => {
      const match = !err && String(stdout || '').match(re);
      const sid = match ? match[1] : '';
      if (sid) cachedUserSidSync = sid;
      resolve(sid);
    });
  });
}
