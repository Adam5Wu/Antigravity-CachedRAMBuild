import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  checkSafePathChain,
  readJsonSafe,
  runPowerShellJson,
  splitRamRootChain,
  stripBom,
  validateTestRunDir,
} from './fsSafe.mjs';
import { getCurrentCrbUserKey, PLUGIN_NAME_RE } from './config.mjs';

// SYNC-INVARIANT [SYNC-CRB-ESPRS-LOCKS]: Mirror of PluginCommon/ps/TestRamScratch.ps1, ESPRS/tools/_serial_monitor/{daemon,ramdisk}.py, and ESPRS/sidecars/monitor/brokerIpc.mjs. Keep both implementations in sync.
const NEW_LOCK_NAME_RE = /^(\d+)-(\d+)-(build|shell|test)-([0-9a-f]{8})\.json$/i;
const PLUGIN_LOCK_NAME_RE = /^(\d+)-(\d+)-([a-z][a-z0-9-]{0,31})-([0-9a-f]{8})\.json$/;
// END SYNC-INVARIANT [SYNC-CRB-ESPRS-LOCKS]
const PIN_LOCK_NAME_RE = /^pin-([a-z0-9._-]+)-([0-9a-f]{8})\.json$/;

export function isPidAliveBasic(pid) {
  const num = Number(pid);
  if (!Number.isInteger(num) || num <= 0) return false;
  try {
    process.kill(num, 0);
    return true;
  } catch (err) {
    return err?.code === 'EPERM';
  }
}

export function extractLockMetadataFromFile(filePath, fileName, { scope = null } = {}) {
  if (scope === 'test' && fileName.toLowerCase().startsWith('pin-')) {
    const pinMatch = fileName.match(PIN_LOCK_NAME_RE);
    if (!pinMatch) {
      return { parseable: false, kind: 'pin', filePath, fileName };
    }
    const fnUserKey = pinMatch[1];
    const fnHash8 = pinMatch[2];
    try {
      const rawText = stripBom(fs.readFileSync(filePath, 'utf8'));
      if (!rawText.trim()) {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      const parsed = JSON.parse(rawText);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      if (parsed.kind !== 'pin') {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      if (typeof parsed.userKey !== 'string' || parsed.userKey !== fnUserKey) {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      if (typeof parsed.runDir !== 'string' || parsed.runDir.trim() !== parsed.runDir) {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      const safeRunDir = validateTestRunDir(parsed.runDir);
      const hash8 = crypto.createHash('sha256').update(safeRunDir.toLowerCase(), 'utf8').digest('hex').slice(0, 8);
      if (hash8 !== fnHash8) {
        return { parseable: false, kind: 'pin', filePath, fileName };
      }
      const project =
        typeof parsed.project === 'string' && parsed.project.trim() ? parsed.project.trim() : null;
      const pinnedAt =
        typeof parsed.pinnedAt === 'string' && parsed.pinnedAt.trim() ? parsed.pinnedAt.trim() : null;
      return {
        parseable: true,
        filePath,
        fileName,
        pid: null,
        startFileTimeUtc: null,
        kind: 'pin',
        nonce: null,
        startedAt: null,
        pinnedAt,
        command: '',
        plugin: null,
        reason: '',
        project,
        userKey: parsed.userKey,
        runDir: safeRunDir,
      };
    } catch {
      return { parseable: false, kind: 'pin', filePath, fileName };
    }
  }

  let pid = 0;
  let startFileTimeUtc = null;
  let kind = 'build';
  let nonce = null;
  let startedAt = null;
  let command = '';
  let plugin = null;
  let reason = '';
  let project = null;
  let userKey = null;
  let runDir = null;
  let parsedOk = false;

  const nameRe = scope === 'plugin' ? PLUGIN_LOCK_NAME_RE : NEW_LOCK_NAME_RE;
  const fnNewMatch = fileName.match(nameRe);
  if (fnNewMatch) {
    kind = fnNewMatch[3].toLowerCase();
    nonce = fnNewMatch[4].toLowerCase();
  }

  try {
    const rawText = stripBom(fs.readFileSync(filePath, 'utf8'));
    if (rawText.trim()) {
      // Preserve exact 64-bit decimal digits for startFileTimeUtc before JSON.parse
      const ftRegexMatch = rawText.match(/"startFileTimeUtc"\s*:\s*"?(\d+)"?/);
      const parsed = JSON.parse(rawText);
      if (parsed && typeof parsed === 'object') {
        const pVal = Number(parsed.pid);
        const ftVal = ftRegexMatch
          ? ftRegexMatch[1]
          : parsed.startFileTimeUtc != null
            ? String(parsed.startFileTimeUtc)
            : '';
        if (Number.isInteger(pVal) && pVal > 0 && /^\d+$/.test(ftVal)) {
          pid = pVal;
          startFileTimeUtc = ftVal;
          if (typeof parsed.kind === 'string' && parsed.kind.trim()) kind = parsed.kind.trim();
          if (typeof parsed.nonce === 'string' && parsed.nonce.trim()) nonce = parsed.nonce.trim();
          if (typeof parsed.startedAt === 'string') startedAt = parsed.startedAt;
          if (typeof parsed.command === 'string') command = parsed.command;
          if (typeof parsed.plugin === 'string') plugin = parsed.plugin;
          if (typeof parsed.reason === 'string') reason = parsed.reason;
          if (typeof parsed.project === 'string' && parsed.project.trim()) project = parsed.project.trim();
          if (typeof parsed.userKey === 'string' && parsed.userKey.trim()) userKey = parsed.userKey.trim();
          if (typeof parsed.runDir === 'string' && parsed.runDir.trim()) runDir = parsed.runDir.trim();
          parsedOk = true;
        }
      }
    }
  } catch {
    parsedOk = false;
  }

  if (!parsedOk) {
    if (!fnNewMatch) {
      return { parseable: false, filePath, fileName };
    }
    pid = Number(fnNewMatch[1]);
    startFileTimeUtc = fnNewMatch[2];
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
    nonce,
    startedAt,
    command,
    plugin,
    reason,
    project,
    userKey,
    runDir,
  };
}

function normalizeLivenessEntry(val) {
  if (typeof val === 'string' && /^\d+$/.test(val)) {
    return { alive: true, unverified: false, startFileTimeUtc: val };
  }
  if (val && typeof val === 'object') {
    const alive = Boolean(val.alive);
    const unverified = Boolean(val.unverified);
    const ft = typeof val.startFileTimeUtc === 'string' && /^\d+$/.test(val.startFileTimeUtc) ? val.startFileTimeUtc : null;
    return { alive, unverified, startFileTimeUtc: ft };
  }
  return { alive: false, unverified: false, startFileTimeUtc: null };
}

async function resolveProcessStartTimesBatch(pids, { resolveProcessStartTimes, psWorker, psDir, dataDir, signal = null } = {}) {
  const uniquePids = [...new Set(pids.map((p) => Number(p)).filter((p) => Number.isInteger(p) && p > 0))];
  if (uniquePids.length === 0) return new Map();

  if (typeof resolveProcessStartTimes === 'function') {
    if (signal?.aborted) {
      throw Object.assign(new Error('Operation aborted.'), { name: 'AbortError' });
    }
    const res = await resolveProcessStartTimes(uniquePids, { signal });
    const m = new Map();
    if (res instanceof Map) {
      for (const [k, v] of res.entries()) {
        m.set(Number(k), normalizeLivenessEntry(v));
      }
    } else if (res && typeof res === 'object') {
      for (const [k, v] of Object.entries(res)) {
        if (v != null) m.set(Number(k), normalizeLivenessEntry(v));
      }
    }
    return m;
  }

  const parsed =
    psWorker && typeof psWorker.invoke === 'function'
      ? await psWorker.invoke('query-locks', { pids: uniquePids }, { timeoutMs: 25000, signal })
      : await runPowerShellJson('query-locks.ps1', { pids: uniquePids }, { psDir, dataDir, timeoutMs: 25000, signal });
  const result = new Map();
  if (parsed && typeof parsed === 'object') {
    for (const [k, v] of Object.entries(parsed)) {
      const numPid = Number(k);
      if (Number.isInteger(numPid) && numPid > 0) {
        result.set(numPid, normalizeLivenessEntry(v));
      }
    }
  }
  return result;
}

function readLockDirFiles(locksDir, baseMeta) {
  if (!fs.existsSync(locksDir)) return [];
  let files = [];
  try {
    files = fs.readdirSync(locksDir, { withFileTypes: true });
  } catch {
    return [];
  }
  const out = [];
  for (const f of files) {
    if (!f.isFile() || !f.name.toLowerCase().endsWith('.json') || f.name.includes('.tmp.')) continue;
    const info = extractLockMetadataFromFile(path.join(locksDir, f.name), f.name, { scope: baseMeta?.scope || null });
    out.push({ ...info, ...baseMeta });
  }
  return out;
}

function isBuildProjectOrphan(ramBuildRoot, projectKey, projectsStore) {
  const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
  const stored = projectsStore?.projects?.[projectKey] || null;
  const sourcePath = meta?.sourcePath || stored?.sourcePath || '';
  return !sourcePath || !fs.existsSync(sourcePath);
}

function collectLockCandidates(ramRoot, { scope = 'volume', targetKey = null, readProjectsSync = null } = {}) {
  const buildLockFiles = [];
  const pluginLockFiles = [];
  const testLockFiles = [];
  if (!ramRoot || !fs.existsSync(ramRoot)) {
    return { buildLockFiles, pluginLockFiles, testLockFiles };
  }

  const scanBuildLocks = scope === 'volume' || scope === 'builds' || scope === 'orphans' || scope === 'project';
  const scanPluginLocks = scope === 'volume' || scope === 'plugin';
  const scanTestLocks = scope === 'volume' || scope === 'tests';

  if (scanBuildLocks) {
    if (scope === 'project' && targetKey) {
      const locksDir = path.join(ramRoot, 'builds', targetKey, '.build-locks');
      buildLockFiles.push(...readLockDirFiles(locksDir, { projectKey: targetKey, scope: 'build' }));
    } else {
      const buildsDir = path.join(ramRoot, 'builds');
      if (fs.existsSync(buildsDir)) {
        const projectsStore = scope === 'orphans' && typeof readProjectsSync === 'function' ? readProjectsSync() : null;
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
            if (scope === 'orphans' && !isBuildProjectOrphan(ramBuildRoot, projectKey, projectsStore)) {
              continue;
            }
            const locksDir = path.join(ramBuildRoot, '.build-locks');
            buildLockFiles.push(...readLockDirFiles(locksDir, { projectKey, scope: 'build' }));
          }
        }
      }
    }
  }

  if (scanPluginLocks) {
    if (scope === 'plugin' && targetKey) {
      if (PLUGIN_NAME_RE.test(targetKey)) {
        const locksDir = path.join(ramRoot, 'plugins', targetKey, '.locks');
        pluginLockFiles.push(...readLockDirFiles(locksDir, { pluginName: targetKey, scope: 'plugin' }));
      }
    } else {
      const pluginsDir = path.join(ramRoot, 'plugins');
      if (fs.existsSync(pluginsDir)) {
        let pDirs = [];
        try {
          pDirs = fs.readdirSync(pluginsDir, { withFileTypes: true });
        } catch {}
        for (const pd of pDirs) {
          if (!pd.isDirectory() || pd.isSymbolicLink() || !PLUGIN_NAME_RE.test(pd.name)) continue;
          const locksDir = path.join(pluginsDir, pd.name, '.locks');
          pluginLockFiles.push(...readLockDirFiles(locksDir, { pluginName: pd.name, scope: 'plugin' }));
        }
      }
    }
  }

  if (scanTestLocks) {
    const testsDir = path.join(ramRoot, 'tests');
    const testLocksDir = path.join(testsDir, '.locks');
    try {
      const stTests = fs.existsSync(testsDir) ? fs.lstatSync(testsDir) : null;
      const stLocks =
        stTests && !stTests.isSymbolicLink() && fs.existsSync(testLocksDir) ? fs.lstatSync(testLocksDir) : null;
      if (stLocks && !stLocks.isSymbolicLink() && stLocks.isDirectory()) {
        testLockFiles.push(...readLockDirFiles(testLocksDir, { scope: 'test' }));
      }
    } catch {}
  }

  return { buildLockFiles, pluginLockFiles, testLockFiles };
}

async function evaluateLockCandidates(allFiles, opts = {}) {
  const buildLocksByKey = new Map();
  const pluginLocksByName = new Map();
  const testLocks = [];
  const allLiveLocks = [];
  const deadLocks = [];
  let hasUnresolvedTestLocks = false;

  if (allFiles.length === 0) {
    return { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, deadLocks, hasUnresolvedTestLocks };
  }

  const ramRoot = opts.ramRoot || null;
  const currentUserKey = String(opts.currentUserKey || getCurrentCrbUserKey()).toLowerCase();

  const candidatePids = [];
  const aliveCandidates = [];
  for (const item of allFiles) {
    if (!item.parseable) {
      if (item.scope === 'test') {
        hasUnresolvedTestLocks = true;
      }
      continue; // NEVER auto-prune unparseable files
    }
    if (item.scope === 'test' && item.kind === 'pin') {
      let pinAlive = true;
      if (ramRoot && item.userKey && item.userKey.toLowerCase() === currentUserKey) {
        const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
        const parentCheck = checkSafePathChain(baseRoot, [...baseSegments, 'tests', item.userKey], {
          allowMissing: false,
        });
        if (!parentCheck.ok) {
          if (parentCheck.reason === 'missing') {
            pinAlive = false;
          } else {
            // Reparse point, non-directory, or access error -> fail closed (live)
            pinAlive = true;
          }
        } else {
          const targetPath = path.join(ramRoot, 'tests', item.userKey, item.runDir);
          try {
            fs.lstatSync(targetPath);
            pinAlive = true;
          } catch (err) {
            if (err?.code === 'ENOENT') {
              pinAlive = false;
            } else {
              // EACCES / EPERM / I/O error -> fail closed (live)
              pinAlive = true;
            }
          }
        }
      }
      if (pinAlive) {
        const liveEntry = { ...item, unverified: false };
        allLiveLocks.push(liveEntry);
        testLocks.push(liveEntry);
      } else {
        deadLocks.push(item);
      }
      continue;
    }
    if (!isPidAliveBasic(item.pid)) {
      deadLocks.push(item);
      continue;
    }
    candidatePids.push(item.pid);
    aliveCandidates.push(item);
  }

  if (aliveCandidates.length === 0) {
    return { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, deadLocks, hasUnresolvedTestLocks };
  }

  if (typeof opts.onVerifyPids === 'function') {
    opts.onVerifyPids(candidatePids);
  }
  const livenessMap = await resolveProcessStartTimesBatch(candidatePids, opts);
  for (const item of aliveCandidates) {
    const info = livenessMap.get(item.pid) || { alive: false, unverified: false, startFileTimeUtc: null };
    const isVerifiedLive = info.alive && info.startFileTimeUtc && info.startFileTimeUtc === item.startFileTimeUtc;
    const isFailClosedLive = info.alive && info.unverified;

    if (isVerifiedLive || isFailClosedLive) {
      const liveEntry = { ...item, unverified: Boolean(isFailClosedLive) };
      allLiveLocks.push(liveEntry);
      if (item.scope === 'build') {
        if (!buildLocksByKey.has(item.projectKey)) buildLocksByKey.set(item.projectKey, []);
        buildLocksByKey.get(item.projectKey).push(liveEntry);
      } else if (item.scope === 'plugin') {
        if (!pluginLocksByName.has(item.pluginName)) pluginLocksByName.set(item.pluginName, []);
        pluginLocksByName.get(item.pluginName).push(liveEntry);
      } else if (item.scope === 'test') {
        testLocks.push(liveEntry);
        if (!liveEntry.runDir) {
          hasUnresolvedTestLocks = true;
        }
      }
    } else {
      deadLocks.push(item);
    }
  }

  return { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, deadLocks, hasUnresolvedTestLocks };
}

// Pure read-only lock scan — NEVER deletes files on disk.
export async function scanLocks(ramRoot, opts = {}) {
  const { buildLockFiles, pluginLockFiles, testLockFiles } = collectLockCandidates(ramRoot, opts);
  const evalOpts = {
    ...opts,
    ramRoot,
    currentUserKey: opts.currentUserKey || getCurrentCrbUserKey(),
  };
  const { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, hasUnresolvedTestLocks } =
    await evaluateLockCandidates([...buildLockFiles, ...pluginLockFiles, ...testLockFiles], evalOpts);
  return { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, hasUnresolvedTestLocks };
}

// Explicit mutating lock pruning — deletes only confirmed-dead/recycled parseable locks, never AccessDenied or unparseable files.
export async function pruneDeadLocks(ramRoot, opts = {}) {
  const { buildLockFiles, pluginLockFiles, testLockFiles } = collectLockCandidates(ramRoot, opts);
  const evalOpts = {
    ...opts,
    ramRoot,
    currentUserKey: opts.currentUserKey || getCurrentCrbUserKey(),
  };
  const { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, deadLocks, hasUnresolvedTestLocks } =
    await evaluateLockCandidates([...buildLockFiles, ...pluginLockFiles, ...testLockFiles], evalOpts);
  let pruned = 0;
  for (const dead of deadLocks) {
    try {
      fs.rmSync(dead.filePath, { force: true });
      pruned++;
    } catch {}
  }
  return { buildLocksByKey, pluginLocksByName, testLocks, allLiveLocks, hasUnresolvedTestLocks, pruned };
}

export function formatLockConflict(lock, verb = 'complete operation') {
  if (lock.scope === 'test' && lock.kind === 'pin') {
    return `Cannot ${verb}: blocked by pinned test run '${lock.project || 'test'}' (unpin or delete in Cached RAM Build panel first).`;
  }
  const holder =
    lock.scope === 'plugin'
      ? `plugin '${lock.pluginName}'`
      : lock.scope === 'test'
        ? `test run '${lock.project || 'test'}'`
        : `build '${lock.projectKey}'`;
  const kindPart = lock.kind ? ` (${lock.kind})` : '';
  const unverifiedPart = lock.unverified ? ' [unverified: access denied]' : '';
  return `Cannot ${verb}: blocked by active lock held by ${holder} (PID ${lock.pid}${kindPart})${unverifiedPart}.`;
}
