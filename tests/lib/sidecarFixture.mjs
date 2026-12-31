import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import { execFileSync, spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { startManager, deleteDirectorySafe } from '../../sidecars/manager/main.mjs';
import { readJsonSafe, writeAtomicUtf8 } from '../../sidecars/manager/fsSafe.mjs';
import { EXPECTED_PROVISIONER_FILES } from '../../sidecars/manager/provisionerCatalog.mjs';
import { bootCrbUi } from '../../sidecars/manager/app.js';
import { createEnvGuard } from '../../shared/test/headlessBrowser.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
export const REPO_ROOT = path.resolve(__dirname, '..', '..');

const FALLBACK_DRIVE_LETTERS = ['Q', 'P', 'O', 'N', 'M', 'Z', 'Y', 'X', 'W', 'V', 'U', 'T', 'S', 'R'];
let cachedStaticReservedLetters = null;

function normalizeDriveLetterList(letters = []) {
  const out = new Set();
  for (const item of letters || []) {
    const m = String(item ?? '').trim().match(/^([A-Za-z])(?::\\?)?$/);
    if (m) out.add(m[1].toUpperCase());
  }
  return out;
}

function getStaticReservedDriveLetters() {
  if (cachedStaticReservedLetters !== null) {
    return cachedStaticReservedLetters;
  }

  const parseSubstDrives = () => {
    const out = new Set();
    try {
      const stdout = execFileSync('subst', [], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
        windowsHide: true,
      });
      for (const line of String(stdout || '').split(/\r?\n/)) {
        const m = line.trim().match(/^([A-Za-z]):\\/);
        if (m) out.add(m[1].toUpperCase());
      }
    } catch {}
    return out;
  };

  const reserved = new Set();
  const subst1 = parseSubstDrives();
  let fsutilOut = '';
  try {
    fsutilOut = execFileSync('fsutil', ['fsinfo', 'drives'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      windowsHide: true,
    });
  } catch {}
  const subst2 = parseSubstDrives();
  const substUnion = new Set([...subst1, ...subst2]);

  for (const m of String(fsutilOut || '').matchAll(/\b([A-Za-z]):\\/g)) {
    const ltr = m[1].toUpperCase();
    if (!substUnion.has(ltr)) {
      reserved.add(ltr);
    }
  }

  try {
    const netOut = execFileSync('reg.exe', ['query', 'HKCU\\Network'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      windowsHide: true,
    });
    for (const line of String(netOut || '').split(/\r?\n/)) {
      const m = line.trim().match(/\\([A-Za-z])$/);
      if (m) reserved.add(m[1].toUpperCase());
    }
  } catch {}

  for (const regPath of ['HKLM\\SOFTWARE\\AIM-tk', 'HKLM\\SOFTWARE\\WOW6432Node\\AIM-tk']) {
    try {
      const aimOut = execFileSync('reg.exe', ['query', regPath], {
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'pipe'],
        windowsHide: true,
      });
      for (const line of String(aimOut || '').split(/\r?\n/)) {
        const trimmed = line.trim();
        const m1 = trimmed.match(/^([A-Za-z])_(?:WantedDrive|DriveSize)\b/);
        if (m1) {
          reserved.add(m1[1].toUpperCase());
          continue;
        }
        const m2 = trimmed.match(/^WantedDrive\s+REG_DWORD\s+0x([0-9a-fA-F]+)/i);
        if (m2) {
          const code = parseInt(m2[1], 16);
          if (code >= 65 && code <= 90) {
            reserved.add(String.fromCharCode(code));
          }
        }
      }
    } catch {}
  }

  cachedStaticReservedLetters = reserved;
  return cachedStaticReservedLetters;
}

export function getFreeDriveLetters(excludeLetters = []) {
  const excl = normalizeDriveLetterList(excludeLetters);
  const poolRaw = process.env.CRB_TEST_DRIVE_POOL || '';
  if (poolRaw.trim().length > 0) {
    const seenPool = new Set();
    const poolMatches = poolRaw.toUpperCase().match(/[A-Z]/g) || [];
    const poolAvailable = [];
    for (const l of poolMatches) {
      if (seenPool.has(l)) continue;
      seenPool.add(l);
      if (excl.has(l)) continue;
      if (!fs.existsSync(`${l}:\\`)) {
        poolAvailable.push(l);
      }
    }
    if (poolAvailable.length > 0) {
      return poolAvailable;
    }
  }

  const staticReserved = getStaticReservedDriveLetters();
  const available = FALLBACK_DRIVE_LETTERS.filter(
    (l) => !staticReserved.has(l) && !excl.has(l) && !fs.existsSync(`${l}:\\`)
  );
  if (available.length === 0) {
    throw new Error('Failed to find free drive letter');
  }
  return available;
}

export function getFreeDriveLetter(excludeLetters = []) {
  return getFreeDriveLetters(excludeLetters)[0];
}

export function buildStoredZip(files) {
  const localParts = [];
  const cdParts = [];
  let offset = 0;

  for (const { name, data } of files) {
    const nameBuf = Buffer.from(name, 'utf8');
    const dataBuf = Buffer.isBuffer(data) ? data : Buffer.from(data, 'utf8');
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt16LE(0, 6);
    lfh.writeUInt16LE(0, 8);
    lfh.writeUInt16LE(0, 10);
    lfh.writeUInt16LE(0, 12);
    lfh.writeUInt32LE(0, 14);
    lfh.writeUInt32LE(dataBuf.length, 18);
    lfh.writeUInt32LE(dataBuf.length, 22);
    lfh.writeUInt16LE(nameBuf.length, 26);
    lfh.writeUInt16LE(0, 28);
    localParts.push(lfh, nameBuf, dataBuf);

    const cdfh = Buffer.alloc(46);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE(20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt16LE(0, 8);
    cdfh.writeUInt16LE(0, 10);
    cdfh.writeUInt16LE(0, 12);
    cdfh.writeUInt16LE(0, 14);
    cdfh.writeUInt32LE(0, 16);
    cdfh.writeUInt32LE(dataBuf.length, 20);
    cdfh.writeUInt32LE(dataBuf.length, 24);
    cdfh.writeUInt16LE(nameBuf.length, 28);
    cdfh.writeUInt16LE(0, 30);
    cdfh.writeUInt16LE(0, 32);
    cdfh.writeUInt16LE(0, 34);
    cdfh.writeUInt16LE(0, 36);
    cdfh.writeUInt32LE(0, 38);
    cdfh.writeUInt32LE(offset, 42);
    cdParts.push(cdfh, nameBuf);

    offset += 30 + nameBuf.length + dataBuf.length;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(files.length, 8);
  eocd.writeUInt16LE(files.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, cdBuf, eocd]);
}

export async function withTestFileLock(lockName, fn, { timeoutMs = 30000, staleMs = 60000 } = {}) {
  const lockDir =
    (process.env.AGY_TEST_FIXED_TEMP_DIR || '').trim() ||
    (process.env.CRB_TEST_FIXED_TEMP_DIR || '').trim() ||
    os.tmpdir();
  fs.mkdirSync(lockDir, { recursive: true });
  const lockPath = path.join(lockDir, `${lockName}.lock`);
  const deadline = Date.now() + timeoutMs;
  let acquired = false;
  while (true) {
    try {
      const fd = fs.openSync(lockPath, 'wx');
      try {
        fs.writeFileSync(fd, `${process.pid}:${Date.now()}`, 'utf8');
      } finally {
        fs.closeSync(fd);
      }
      acquired = true;
      break;
    } catch (err) {
      if (err?.code !== 'EEXIST') throw err;
      let reclaimed = false;
      try {
        const st = fs.statSync(lockPath);
        if (Date.now() - st.mtimeMs > staleMs) {
          fs.rmSync(lockPath, { force: true });
          reclaimed = true;
        }
      } catch {}
      if (reclaimed) continue;
      if (Date.now() >= deadline) break;
      await new Promise((r) => setTimeout(r, 25));
    }
  }
  if (!acquired) {
    throw new Error(`Timed out after ${timeoutMs}ms waiting for test file lock '${lockName}' (${lockPath})`);
  }
  try {
    return await fn();
  } finally {
    try { fs.rmSync(lockPath, { force: true }); } catch {}
  }
}

export async function withSubstAllocationLock(fn, opts) {
  return withTestFileLock('crb_test_subst_alloc', fn, opts);
}

export async function withProvisionerMutexTestLock(fn, opts = {}) {
  return withTestFileLock('crb_test_prov_mutex', fn, { timeoutMs: 60000, staleMs: 90000, ...opts });
}

function createSubst(driveLetter, backingDir) {
  execFileSync('subst', [`${driveLetter}:`, backingDir], { windowsHide: true });
}

export function makeRelocateElevHandler(ramDrive, { onRelocate = null, mounted = false } = {}) {
  const ramRoot = `${ramDrive}:\\`;
  const MANAGED = ['builds', 'cache', 'plugins'];
  return async (body) => {
    const args = Array.isArray(body?.args) ? body.args : [];
    const actionIdx = args.indexOf('-Action');
    const action = actionIdx >= 0 ? args[actionIdx + 1] : '';
    if (action === 'ApplyInPlaceSettings' || action === 'MoveDriveLetter' || action === 'Rebuild') {
      const oldTempIdx = args.indexOf('-TempRelPath');
      const newTempIdx = args.indexOf('-NewTempRelPath');
      const oldTemp = oldTempIdx >= 0 ? args[oldTempIdx + 1] : '';
      const newTemp = newTempIdx >= 0 ? args[newTempIdx + 1] : oldTemp;
      if (oldTempIdx >= 0 && newTempIdx >= 0 && oldTemp !== newTemp) {
        const toSub = (t) => String(t || '').replace(/^temp$/i, '').replace(/\\temp$/i, '');
        const oldSub = toSub(oldTemp);
        const newSub = toSub(newTemp);
        const oldRoot = oldSub ? path.join(ramRoot, ...oldSub.split(/[\\/]+/).filter(Boolean)) : ramRoot;
        const newRoot = newSub ? path.join(ramRoot, ...newSub.split(/[\\/]+/).filter(Boolean)) : ramRoot;
        if (typeof onRelocate === 'function') {
          onRelocate({ action, oldRoot, newRoot, oldSub, newSub, args });
        }
        if (newSub && !fs.existsSync(newRoot)) {
          fs.mkdirSync(newRoot, { recursive: true });
        }
        for (const dirName of MANAGED) {
          const src = path.join(oldRoot, dirName);
          const dst = path.join(newRoot, dirName);
          if (fs.existsSync(src) && src.toLowerCase() !== dst.toLowerCase()) {
            const parentDir = path.dirname(dst);
            if (!fs.existsSync(parentDir)) {
              fs.mkdirSync(parentDir, { recursive: true });
            }
            fs.renameSync(src, dst);
          }
        }
      }
    }
    const statusLine = mounted
      ? `[cached-ram-build] STATUS=OK MOUNTED=${ramDrive}:\n`
      : '[cached-ram-build] STATUS=OK\n';
    return {
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: statusLine } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    };
  };
}

export function removeSubst(driveLetter) {
  try {
    execFileSync('subst', [`${driveLetter}:`, '/d'], { windowsHide: true });
  } catch {}
}

export async function allocateSubstDrive(backingDir, { driveLetter = null, excludeLetters = [] } = {}) {
  return withSubstAllocationLock(async () => {
    if (driveLetter) {
      const m = String(driveLetter).trim().match(/^([A-Za-z])(?::\\?)?$/);
      if (!m) {
        throw new Error(`Invalid drive letter '${driveLetter}' for subst allocation`);
      }
      const ltr = m[1].toUpperCase();
      createSubst(ltr, backingDir);
      return ltr;
    }
    const candidates = getFreeDriveLetters(excludeLetters);
    let lastSubstErr = null;
    for (const cand of candidates) {
      try {
        createSubst(cand, backingDir);
        return cand;
      } catch (err) {
        lastSubstErr = err;
      }
    }
    throw lastSubstErr || new Error('Failed to map subst drive on any free candidate letter');
  });
}

export function readJunctionTarget(linkPath) {
  return fs.readlinkSync(linkPath).replace(/^\\\\\?\\/, '').replace(/[\\\/]+$/, '');
}

function convertToSafeRamSegment(name, maxLength = 64, fallback = 'project') {
  let s = String(name ?? '')
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, '-')
    .replace(/^[.-]+|[.-]+$/g, '');
  if (s.length > maxLength) {
    s = s.slice(0, maxLength).replace(/[.-]+$/g, '');
  }
  if (!s || !s.trim() || s === '.' || s === '..') {
    s = fallback;
  }
  const dotIdx = s.indexOf('.');
  const base = dotIdx === -1 ? s : s.slice(0, dotIdx);
  if (/^(con|prn|aux|nul|com[1-9]|lpt[1-9])$/i.test(base)) {
    s = `${s}-dir`;
  }
  return s;
}

export function seedProjectJunctionFixture({
  projDir,
  ramDrive,
  rootSubfolder = '',
  appDataDir,
  dirs = ['.pio'],
  stack = 'PlatformIO',
  isGit = null,
}) {
  const fullProj = path.win32.resolve(String(projDir));
  const resolvedProj = /^[A-Za-z]:\\?$/.test(fullProj)
    ? `${fullProj[0].toUpperCase()}:\\`
    : fullProj.replace(/[\\\/]+$/, '');

  const detectedGit = isGit === null ? fs.existsSync(path.join(resolvedProj, '.git')) : Boolean(isGit);
  const kind = detectedGit ? 'git-repo' : 'folder';
  const gitCommonDir = kind === 'git-repo' ? path.join(resolvedProj, '.git') : null;

  const projName = path.win32.basename(resolvedProj) || `${resolvedProj.replace(/[:\\/]+$/, '')}-root`;
  const fallback = kind === 'git-repo' ? 'repo' : 'project';
  const safeName = convertToSafeRamSegment(projName, 64, fallback);
  const hash8 = crypto.createHash('sha256').update(resolvedProj.toLowerCase(), 'utf8').digest('hex').slice(0, 8);
  const projectKey = `_projects\\${safeName}-${hash8}`;

  const driveUpper = String(ramDrive).trim().replace(/[:\\/]+$/, '').toUpperCase();
  const subTrim = String(rootSubfolder ?? '').trim().replace(/\//g, '\\').replace(/^\\+|\\+$/g, '');
  const ramRoot = subTrim ? `${driveUpper}:\\${subTrim}` : `${driveUpper}:\\`;

  for (const sub of ['builds', 'cache', 'temp', 'plugins']) {
    fs.mkdirSync(path.join(ramRoot, sub), { recursive: true });
  }
  const ramBuildRoot = path.join(ramRoot, 'builds', projectKey);
  fs.mkdirSync(ramBuildRoot, { recursive: true });

  const cleanDirs = [];
  for (const d of dirs || []) {
    const relDir = String(d ?? '').trim().replace(/\//g, '\\').replace(/^\\+|\\+$/g, '');
    if (!relDir) continue;
    cleanDirs.push(relDir);
    const targetDir = path.join(ramBuildRoot, relDir);
    fs.mkdirSync(targetDir, { recursive: true });
    const linkDir = path.join(resolvedProj, relDir);
    fs.mkdirSync(path.dirname(linkDir), { recursive: true });
    deleteDirectorySafe(linkDir);
    fs.symlinkSync(path.resolve(targetDir), linkDir, 'junction');
  }

  const nowIso = new Date().toISOString();
  const resolvedStack = String(stack ?? '').trim() || 'Generic';
  const meta = {
    projectKey,
    kind,
    name: projName,
    worktreeId: null,
    sourcePath: resolvedProj,
    gitCommonDir,
    stack: resolvedStack,
    lastBuildAt: nowIso,
  };
  writeAtomicUtf8(path.join(ramBuildRoot, '.rambuild-meta.json'), JSON.stringify(meta, null, 2) + '\n');

  const projectsPath = path.join(appDataDir, 'sidecar_data', 'cached-ram-build', 'manager', 'data', 'projects.json');
  const existingStore = readJsonSafe(projectsPath, null);
  const projects =
    existingStore && typeof existingStore.projects === 'object' && existingStore.projects !== null
      ? { ...existingStore.projects }
      : {};

  const prev = projects[projectKey];
  const histRoots = [];
  const seenRoots = new Set([ramRoot.toLowerCase()]);
  if (prev && typeof prev === 'object') {
    if (typeof prev.ramRoot === 'string' && prev.ramRoot.trim()) {
      const prevNorm = prev.ramRoot.trim();
      if (!seenRoots.has(prevNorm.toLowerCase())) {
        seenRoots.add(prevNorm.toLowerCase());
        histRoots.push(prevNorm);
      }
    }
    if (Array.isArray(prev.historicalRamRoots)) {
      for (const hr of prev.historicalRamRoots) {
        if (typeof hr === 'string' && hr.trim() && !seenRoots.has(hr.trim().toLowerCase())) {
          seenRoots.add(hr.trim().toLowerCase());
          histRoots.push(hr.trim());
        }
      }
    }
  }

  projects[projectKey] = {
    projectKey,
    kind,
    name: projName,
    worktreeId: null,
    sourcePath: resolvedProj,
    gitCommonDir,
    ramRoot,
    historicalRamRoots: histRoots,
    junctionedDirs: cleanDirs,
    stack: resolvedStack,
    lastSeenAt: nowIso,
  };
  writeAtomicUtf8(projectsPath, JSON.stringify({ schemaVersion: 1, projects }, null, 2) + '\n');

  return projectKey;
}

export async function nodeProjectJunctionHelper(mode, argsObj, { configStore } = {}) {
  if (mode === 'remove-project-junctions') {
    const entries = Array.isArray(argsObj?.entries)
      ? argsObj.entries
      : argsObj?.sourcePath
        ? [argsObj]
        : [];
    for (const ent of entries) {
      if (!ent?.sourcePath || !fs.existsSync(ent.sourcePath)) continue;
      for (const d of ent.junctionedDirs || []) {
        const linkDir = path.join(ent.sourcePath, d);
        try {
          if (fs.lstatSync(linkDir).isSymbolicLink()) {
            deleteDirectorySafe(linkDir);
          }
        } catch {}
      }
    }
    return;
  }

  if (mode === 'relink-all') {
    const { oldRamRoot = '', newRamRoot } = argsObj || {};
    if (!newRamRoot || !configStore) return;
    await configStore.updateProjectsAtomic((store) => {
      for (const [key, ent] of Object.entries(store.projects || {})) {
        if (!ent?.sourcePath || !fs.existsSync(ent.sourcePath)) continue;
        const projKey = ent.projectKey || key;
        const dirs = Array.isArray(ent.junctionedDirs) ? ent.junctionedDirs : [];
        for (const d of dirs) {
          const linkDir = path.join(ent.sourcePath, d);
          const targetDir = path.join(newRamRoot, 'builds', projKey, d);
          fs.mkdirSync(targetDir, { recursive: true });
          fs.mkdirSync(path.dirname(linkDir), { recursive: true });
          deleteDirectorySafe(linkDir);
          fs.symlinkSync(path.resolve(targetDir), linkDir, 'junction');
        }
        const prevRam = ent.ramRoot || oldRamRoot;
        const hist = Array.isArray(ent.historicalRamRoots) ? [...ent.historicalRamRoots] : [];
        if (prevRam && prevRam.toLowerCase() !== newRamRoot.toLowerCase()) {
          if (!hist.some((h) => String(h).toLowerCase() === prevRam.toLowerCase())) {
            hist.push(prevRam);
          }
        }
        store.projects[key] = {
          ...ent,
          ramRoot: newRamRoot,
          historicalRamRoots: hist,
          lastSeenAt: new Date().toISOString(),
        };
      }
      return store;
    });
    return;
  }

  if (mode === 'clean-dangling-libdeps') {
    const buildsDir = path.join(argsObj?.ramRoot || '', 'builds');
    if (!buildsDir || !fs.existsSync(buildsDir)) return;
    for (const d1 of fs.readdirSync(buildsDir, { withFileTypes: true })) {
      if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
      const p1 = path.join(buildsDir, d1.name);
      for (const d2 of fs.readdirSync(p1, { withFileTypes: true })) {
        if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
        const buildRoot = path.join(p1, d2.name);
        for (const relLib of [path.join('.pio', 'libdeps'), 'libdeps']) {
          const libBase = path.join(buildRoot, relLib);
          if (!fs.existsSync(libBase)) continue;
          for (const envEnt of fs.readdirSync(libBase, { withFileTypes: true })) {
            if (!envEnt.isDirectory() || envEnt.isSymbolicLink()) continue;
            const envDir = path.join(libBase, envEnt.name);
            for (const pkgEnt of fs.readdirSync(envDir, { withFileTypes: true })) {
              const pkgPath = path.join(envDir, pkgEnt.name);
              try {
                if (fs.lstatSync(pkgPath).isSymbolicLink()) {
                  try {
                    fs.statSync(pkgPath);
                  } catch (stErr) {
                    if (stErr?.code === 'ENOENT') {
                      deleteDirectorySafe(pkgPath);
                    }
                  }
                }
              } catch {}
            }
          }
        }
      }
    }
  }
}

export async function spawnTestSleeper(seconds = 60, { needStartFileTime = false } = {}) {
  const secs = Math.max(1, Math.floor(Number(seconds) || 60));
  if (!needStartFileTime) {
    const proc = spawn(
      process.execPath,
      ['-e', 'console.log(process.pid);setTimeout(()=>{},Number(process.argv[1]))', String(secs * 1000)],
      {
        windowsHide: true,
        stdio: ['ignore', 'pipe', 'ignore'],
      }
    );

    const kill = () => {
      try { proc.kill(); } catch {}
    };

    await new Promise((resolve, reject) => {
      let stdoutBuf = '';
      let settled = false;

      const cleanup = () => {
        clearTimeout(timer);
        proc.stdout?.removeListener('data', onStdout);
        proc.removeListener('error', onError);
        proc.removeListener('exit', onExit);
      };

      const fail = (err) => {
        if (settled) return;
        settled = true;
        cleanup();
        kill();
        reject(err);
      };

      const onStdout = (chunk) => {
        stdoutBuf += chunk.toString('utf8');
        const nlIdx = stdoutBuf.indexOf('\n');
        if (nlIdx !== -1) {
          const line = stdoutBuf.slice(0, nlIdx).trim();
          if (!/^\d+$/.test(line)) {
            fail(new Error(`Unexpected Node sleeper stdout line: '${line}'`));
            return;
          }
          settled = true;
          cleanup();
          resolve(line);
        }
      };

      const onError = (err) => {
        fail(err);
      };

      const onExit = (code, signal) => {
        fail(new Error(`Node test sleeper exited before emitting pid (code=${code}, signal=${signal})`));
      };

      const timer = setTimeout(() => {
        fail(new Error(`Timed out after 15000ms waiting for Node test sleeper pid (stdout=${stdoutBuf.trim()})`));
      }, 15000);

      proc.stdout.on('data', onStdout);
      proc.on('error', onError);
      proc.on('exit', onExit);
    });

    return { proc, pid: proc.pid, startFileTimeUtc: '133500000000000000', kill };
  }

  const cmd = [
    '$ft = (Get-Process -Id $PID).StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture);',
    '[Console]::Out.WriteLine($ft);',
    '[Console]::Out.Flush();',
    `Start-Sleep -Seconds ${secs}`,
  ].join(' ');
  const proc = spawn('powershell.exe', ['-NoProfile', '-Command', cmd], {
    windowsHide: true,
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  const kill = () => {
    try { proc.kill(); } catch {}
  };

  const startFileTimeUtc = await new Promise((resolve, reject) => {
    let stdoutBuf = '';
    let stderrBuf = '';
    let settled = false;

    const cleanup = () => {
      clearTimeout(timer);
      proc.stdout?.removeListener('data', onStdout);
      proc.stderr?.removeListener('data', onStderr);
      proc.removeListener('error', onError);
      proc.removeListener('exit', onExit);
    };

    const fail = (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      kill();
      reject(err);
    };

    const onStdout = (chunk) => {
      stdoutBuf += chunk.toString('utf8');
      const nlIdx = stdoutBuf.indexOf('\n');
      if (nlIdx !== -1) {
        const line = stdoutBuf.slice(0, nlIdx).trim();
        if (!/^\d+$/.test(line)) {
          fail(new Error(`Unexpected sleeper stdout line: '${line}'`));
          return;
        }
        settled = true;
        cleanup();
        resolve(line);
      }
    };

    const onStderr = (chunk) => {
      stderrBuf += chunk.toString('utf8');
    };

    const onError = (err) => {
      fail(err);
    };

    const onExit = (code, signal) => {
      fail(new Error(`Test sleeper exited before emitting startFileTimeUtc (code=${code}, signal=${signal}, stderr=${stderrBuf.trim()})`));
    };

    const timer = setTimeout(() => {
      fail(new Error(`Timed out after 15000ms waiting for test sleeper startFileTimeUtc (stdout=${stdoutBuf.trim()}, stderr=${stderrBuf.trim()})`));
    }, 15000);

    proc.stdout.on('data', onStdout);
    proc.stderr.on('data', onStderr);
    proc.on('error', onError);
    proc.on('exit', onExit);
  });

  return { proc, pid: proc.pid, startFileTimeUtc, kill };
}

export function seedSyntheticProvisionerInstall(
  installDir,
  {
    sourceProvisionerDir = path.join(REPO_ROOT, 'provisioner'),
    protocol = 1,
    version = '3.0.0',
    releaseTag = 'v3.0.0',
    catalogVersion = null,
    catalogOverride = null,
    omitProvisionerJson = false,
  } = {}
) {
  fs.mkdirSync(path.join(installDir, 'lib'), { recursive: true });

  for (const rel of EXPECTED_PROVISIONER_FILES) {
    let srcPath = path.join(sourceProvisionerDir, ...rel.split('/'));
    if (rel === 'lib/SafeDelete.ps1' && !fs.existsSync(srcPath)) {
      srcPath = path.join(REPO_ROOT, 'shared', 'ps', 'SafeDelete.ps1');
    }
    const dstPath = path.join(installDir, ...rel.split('/'));
    fs.mkdirSync(path.dirname(dstPath), { recursive: true });
    if (rel === 'manifest-meta.json') {
      const meta = { protocol, version, releaseTag };
      fs.writeFileSync(dstPath, JSON.stringify(meta, null, 2) + '\n', 'utf8');
    } else if (rel === 'trusted-aim-releases.json' && catalogOverride) {
      fs.writeFileSync(dstPath, JSON.stringify(catalogOverride, null, 2) + '\n', 'utf8');
    } else {
      fs.copyFileSync(srcPath, dstPath);
    }
  }

  const files = {};
  for (const rel of EXPECTED_PROVISIONER_FILES) {
    const buf = fs.readFileSync(path.join(installDir, ...rel.split('/')));
    files[rel] = crypto.createHash('sha256').update(buf).digest('hex').toUpperCase();
  }

  const catRaw = JSON.parse(
    fs.readFileSync(path.join(installDir, 'trusted-aim-releases.json'), 'utf8').replace(/^\uFEFF/, '')
  );
  const effectiveCatVer = Number.isInteger(catalogVersion) ? catalogVersion : Number(catRaw.catalogVersion || 1);
  const provMeta = {
    protocol,
    version,
    releaseTag,
    catalogVersion: effectiveCatVer,
    installedAtUtc: '2026-12-26T00:00:00Z',
    files,
  };
  if (!omitProvisionerJson) {
    fs.writeFileSync(path.join(installDir, 'provisioner.json'), JSON.stringify(provMeta, null, 2) + '\n', 'utf8');
  }
  return provMeta;
}

export async function createIsolatedFixture(opts = {}) {
  const root = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'crb-sidecar-test-')));
  const appDataDir = path.join(root, 'appData');
  const elevatedDataDir = path.join(root, 'elevData');
  const workRoot = path.join(root, 'work');
  const ramBacking = path.join(root, 'ramBacking');
  const provisionerInstallDir = opts.provisionerInstallDir || path.join(root, 'provisionerInstall');
  fs.mkdirSync(appDataDir, { recursive: true });
  fs.mkdirSync(elevatedDataDir, { recursive: true });
  fs.mkdirSync(workRoot, { recursive: true });
  fs.mkdirSync(ramBacking, { recursive: true });

  if (opts.installedProvisioner !== false) {
    seedSyntheticProvisionerInstall(provisionerInstallDir, opts.installedProvisionerOptions || {});
  }

  let ramDrive = opts.driveLetter || null;
  let substActive = false;
  if (opts.mountSubst !== false) {
    ramDrive = await allocateSubstDrive(ramBacking, {
      driveLetter: opts.driveLetter || null,
      excludeLetters: opts.excludeLetters || [],
    });
    substActive = true;
  } else if (!ramDrive) {
    ramDrive = await withSubstAllocationLock(async () => getFreeDriveLetter(opts.excludeLetters || []));
  }

  const runnerPath = path.join(root, 'Invoke-ElevatedRunner.ps1');
  fs.writeFileSync(runnerPath, '# dummy runner\n');
  const runnerEnvGuard = createEnvGuard(['ELEVATED_EXEC_RUNNER_PATH']);
  process.env.ELEVATED_EXEC_RUNNER_PATH = runnerPath;

  const elevRequests = [];
  let elevHandler = async () => ({
    httpStatus: 200,
    events: [
      { event: 'state', data: { state: 'AWAITING_CLICK1' } },
      { event: 'state', data: { state: 'RUNNING' } },
      { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
      { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
    ],
  });

  const mockElevServer = http.createServer((req, res) => {
    if (req.url === '/ipc/requests' && req.method === 'POST') {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', async () => {
        const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        elevRequests.push(body);
        const plan = await elevHandler(body);
        if (plan.httpStatus && plan.httpStatus !== 200) {
          res.writeHead(plan.httpStatus, { 'Content-Type': 'application/json; charset=utf-8', 'Connection': 'close' });
          res.end(JSON.stringify(plan.json || { ok: false, outcome: 'ERROR', exitCode: 1204, message: 'Mock error' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', 'Connection': 'close' });
        for (const ev of plan.events || []) {
          res.write(`event: ${ev.event}\n`);
          res.write(`data: ${JSON.stringify(ev.data)}\n\n`);
        }
        res.end();
      });
      return;
    }
    res.writeHead(404, { 'Connection': 'close' });
    res.end();
  });

  await new Promise((resolve) => mockElevServer.listen(0, '127.0.0.1', resolve));
  const elevPort = mockElevServer.address().port;
  const elevToken = opts.elevToken || 'elev-tok';
  fs.writeFileSync(
    path.join(elevatedDataDir, 'runtime.json'),
    JSON.stringify({
      port: elevPort,
      token: elevToken,
      pid: process.pid,
      ...(opts.elevProtocolVersion === null ? {} : { protocolVersion: opts.elevProtocolVersion ?? 2 }),
    })
  );

  let probeState = opts.probeState || {
    aimToolkit: { installed: true, version: '20250101', rebootPending: false },
    aimDisks: [],
    defenderAvailable: true,
    freeDriveLetters: [ramDrive],
    recommendedDriveLetter: ramDrive,
    recommendedSizeGB: 4,
    maxStaticSizeGB: 8,
    totalVisibleMemoryGB: 16,
  };

  let fetchImpl = opts.fetchImpl || (async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }));

  const explorerRefreshes = [];
  const uiToken = 'test-ui-tok';
  const handle = await startManager({
    appDataDir,
    elevatedDataDir,
    provisionerInstallDir,
    provisionerDir: opts.provisionerDir,
    toolsDir: opts.toolsDir,
    sidecarDir: opts.sidecarDir || root,
    argv: opts.argv !== undefined ? opts.argv : [],
    testTrustSourceDir: opts.testTrustSourceDir !== undefined ? opts.testTrustSourceDir : null,
    testProvisionerInstallDir: opts.testProvisionerInstallDir !== undefined ? opts.testProvisionerInstallDir : null,
    testOnlyTrustSource: opts.testOnlyTrustSource,
    sidecarVersion: opts.sidecarVersion,
    expectedProtocol: opts.expectedProtocol,
    disableAdvisoryFetch: opts.disableAdvisoryFetch !== undefined ? Boolean(opts.disableAdvisoryFetch) : true,
    webPort: 0,
    uiToken,
    skipAclHardening: true,
    useInProcessMutexOnly: opts.useInProcessMutexOnly !== undefined ? opts.useInProcessMutexOnly : true,
    psWorker: opts.psWorker,
    openFolder: opts.openFolder,
    openGuideExternal: opts.openGuideExternal,
    registerSignalHandlers: false,
    disableAutoScan: true,
    userSid: opts.userSid !== undefined ? opts.userSid : 'S-1-5-21-1000-2000-3000',
    refreshExplorerVolume: async (info) => { explorerRefreshes.push(info); },
    probeSystem: async () => (typeof probeState === 'function' ? probeState() : probeState),
    detectCcacheInfo: opts.detectCcacheInfo,
    fetchImpl: (url, init) => {
      if (String(url).startsWith('http://127.0.0.1:')) {
        return globalThis.fetch(url, init);
      }
      return fetchImpl(url, init);
    },
    resolveProcessStartTimes: opts.resolveProcessStartTimes,
    probeProvisionerMutex:
      opts.probeProvisionerMutex !== undefined
        ? opts.probeProvisionerMutex
        : async () => ({ held: false, abandoned: false, unverified: false }),
    inspectAimCab: opts.inspectAimCab,
    probeMigration:
      opts.probeMigration !== undefined
        ? opts.probeMigration
        : async () => ({
            hasUserData: false,
            userDataBytes: 0,
            neededMB: 0,
            directMoveNeededMB: 0,
            estimatedWriteMB: 0,
            freeCommitMB: 8192,
            totalPhysMB: 8192,
            vmDynamicMemoryEnabled: false,
            maxMemoryMB: 0,
            potentialHeadroomMB: 8192,
            tempRamDriveLetter: null,
            fitsInNewSize: true,
            inRamEligible: true,
            inRamReason: '',
            directMoveEligible: true,
            needsVmWarmup: false,
            onDisk: {
              eligible: true,
              stagingBase: '',
              stagingDrive: '',
              freeBytes: 50 * 1024 * 1024 * 1024,
              estimatedWriteMB: 0,
              reason: '',
            },
          }),
    warmupVmMemory:
      opts.warmupVmMemory !== undefined
        ? opts.warmupVmMemory
        : async () => ({ ok: true, finalFreeCommitMB: 8192, hotAddedMB: 0, reason: '' }),
    browseAimInstaller: opts.browseAimInstaller,
    runPsProjectJunctionHelper: opts.runPsProjectJunctionHelper,
  });

  const apiPost = (reqPath, body = {}) =>
    new Promise((resolve, reject) => {
      const payload = JSON.stringify(body);
      const req = http.request(
        {
          hostname: '127.0.0.1',
          port: handle.webPort,
          path: reqPath,
          method: 'POST',
          agent: false,
          headers: {
            'Content-Type': 'application/json',
            'Content-Length': Buffer.byteLength(payload, 'utf8'),
            'x-sidecar-token': uiToken,
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => {
            const text = Buffer.concat(chunks).toString('utf8');
            let json = null;
            try { json = JSON.parse(text); } catch {}
            resolve({
              status: res.statusCode,
              ok: res.statusCode >= 200 && res.statusCode < 300,
              json,
              text,
            });
          });
        }
      );
      req.on('error', reject);
      req.end(payload);
    });

  const ipcNotify = async (eventObj, bearer = handle.ipcBearerToken) => {
    const headers = { 'Content-Type': 'application/json' };
    if (bearer !== null) headers.Authorization = `Bearer ${bearer}`;
    const resp = await fetch(`http://127.0.0.1:${handle.ipcPort}/ipc/notify`, {
      method: 'POST',
      headers,
      body: JSON.stringify(eventObj),
    });
    const json = await resp.json().catch(() => null);
    return { status: resp.status, json };
  };

  const cleanup = async () => {
    await handle.close();
    await new Promise((resolve) => {
      try {
        mockElevServer.close(() => resolve());
        mockElevServer.closeAllConnections?.();
      } catch {
        resolve();
      }
    });
    if (substActive) {
      removeSubst(ramDrive);
      substActive = false;
    }
    runnerEnvGuard.restore();
    deleteDirectorySafe(root);
  };

  return {
    root,
    appDataDir,
    elevatedDataDir,
    provisionerInstallDir,
    workRoot,
    ramBacking,
    ramDrive,
    handle,
    uiToken,
    elevRequests,
    explorerRefreshes,
    setElevHandler: (fn) => { elevHandler = fn; },
    setProbeState: (s) => { probeState = s; },
    setFetchImpl: (fn) => { fetchImpl = fn; },
    setSubstMounted: (mounted) => {
      if (mounted && !substActive) { createSubst(ramDrive, ramBacking); substActive = true; }
      if (!mounted && substActive) { removeSubst(ramDrive); substActive = false; }
    },
    apiPost,
    ipcNotify,
    cleanup,
  };
}

export function parseHtmlDom(html) {
  const voidTags = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr']);
  const root = { tag: 'root', id: '', attrs: {}, classes: new Set(), children: [], parent: null, innerStart: 0, innerEnd: html.length };
  const byId = new Map();
  const all = [];
  const stack = [root];

  const tagRe = /<!--[\s\S]*?-->|<\/?([a-zA-Z][a-zA-Z0-9-]*)([^>]*?)\s*(\/?)>/g;
  let m;
  while ((m = tagRe.exec(html)) !== null) {
    if (m[0].startsWith('<!--')) continue;
    const isClosing = m[0].startsWith('</');
    const tag = m[1].toLowerCase();
    if (isClosing) {
      for (let i = stack.length - 1; i >= 1; i--) {
        if (stack[i].tag === tag) {
          stack[i].innerEnd = m.index;
          stack.length = i;
          break;
        }
      }
      continue;
    }
    const attrs = {};
    const attrRe = /([a-zA-Z0-9_:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
    let am;
    while ((am = attrRe.exec(m[2])) !== null) {
      attrs[am[1].toLowerCase()] = am[2] !== undefined ? am[2] : (am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : ''));
    }
    const classes = new Set(String(attrs.class || '').split(/\s+/).filter(Boolean));
    const parent = stack[stack.length - 1];
    const node = {
      tag,
      id: attrs.id || '',
      attrs,
      classes,
      children: [],
      parent,
      innerStart: m.index + m[0].length,
      innerEnd: m.index + m[0].length,
      innerHtml() { return html.slice(this.innerStart, this.innerEnd); },
      isDescendantOf(ancestor) {
        let cur = this.parent;
        while (cur) { if (cur === ancestor) return true; cur = cur.parent; }
        return false;
      },
    };
    parent.children.push(node);
    all.push(node);
    if (node.id) byId.set(node.id, node);
    const selfClosing = m[3] === '/' || voidTags.has(tag);
    if (!selfClosing) stack.push(node);
  }

  return {
    root,
    byId,
    all,
    getById(id) { return byId.get(id) || null; },
    findAll(pred) { return all.filter(pred); },
  };
}

export async function createAppJsHarness({
  initialSnap,
  actionHandler,
  migrationPlanHandler,
  browseHandler,
  openFolderHandler,
  buildGuideHandler,
  embeddedAgy = false,
  fakeTimers = false,
} = {}) {
  const elements = new Map();
  const fieldRows = new Map();
  const makeClassList = () => {
    const s = new Set();
    return {
      add: (...c) => c.forEach((x) => s.add(x)),
      remove: (...c) => c.forEach((x) => s.delete(x)),
      toggle: (x, f) => (f === undefined ? (s.has(x) ? s.delete(x) : s.add(x)) : f ? s.add(x) : s.delete(x)),
      contains: (x) => s.has(x),
    };
  };
  const makeEl = (id = '', tagName = 'DIV') => {
    const listeners = new Map();
    const children = [];
    const attrs = {};
    let _innerHtml = '';
    const el = {
      id,
      tagName,
      type: tagName === 'INPUT' ? 'text' : '',
      value: '',
      checked: false,
      disabled: false,
      textContent: '',
      scrollTop: 0,
      scrollHeight: 120,
      offsetWidth: 300,
      get innerHTML() { return _innerHtml; },
      set innerHTML(v) { _innerHtml = String(v ?? ''); if (_innerHtml === '') children.length = 0; },
      style: { setProperty(k, v) { this[k] = v; } },
      dataset: {},
      attrs,
      children,
      classList: makeClassList(),
      setAttribute: (k, v) => { attrs[String(k).toLowerCase()] = String(v); },
      getAttribute: (k) => {
        const key = String(k).toLowerCase();
        return Object.prototype.hasOwnProperty.call(attrs, key) ? attrs[key] : null;
      },
      hasAttribute: (k) => Object.prototype.hasOwnProperty.call(attrs, String(k).toLowerCase()),
      removeAttribute: (k) => { delete attrs[String(k).toLowerCase()]; },
      appendChild: (c) => { children.push(c); return c; },
      append: (...c) => children.push(...c),
      remove: () => {},
      contains: (other) => other === el || children.includes(other),
      querySelector: (sel) => {
        if (sel === '.crb-confirm-label') return el._lbl || null;
        const matchNode = (node) => {
          if (!node || typeof node !== 'object') return false;
          if (sel === '.crb-confirm-label') return node.classList?.contains?.('crb-confirm-label');
          const roleM = sel.match(/^\[data-role=["']([^"']+)["']\]$/);
          if (roleM) {
            return node.dataset?.role === roleM[1] || node.getAttribute?.('data-role') === roleM[1];
          }
          const roM = sel.match(/^\[data-readonly=["']([^"']+)["']\]$/);
          if (roM) {
            return node.dataset?.readonly === roM[1] || node.getAttribute?.('data-readonly') === roM[1];
          }
          if (sel.startsWith('.')) {
            return node.classList?.contains?.(sel.slice(1));
          }
          return false;
        };
        const dfs = (cur) => {
          for (const c of cur.children || []) {
            if (matchNode(c)) return c;
            const found = dfs(c);
            if (found) return found;
          }
          return null;
        };
        return dfs(el);
      },
      addEventListener: (t, fn) => {
        if (!listeners.has(t)) listeners.set(t, []);
        listeners.get(t).push(fn);
      },
      removeEventListener: (t, fn) => {
        const arr = listeners.get(t);
        if (arr) listeners.set(t, arr.filter((f) => f !== fn));
      },
      dispatch: async (t, ev = {}) => {
        for (const fn of listeners.get(t) || []) await fn({ preventDefault: () => {}, ...ev });
      },
      dispatchEvent: async (ev = {}) => {
        const t = ev?.type;
        if (!t) return true;
        for (const fn of listeners.get(t) || []) await fn(ev);
        return true;
      },
    };
    return el;
  };
  const checkboxIds = new Set([
    'set-dynamic', 'set-defender', 'set-ccache-enabled', 'set-warmup-enabled',
    'inst-dynamic', 'inst-defender', 'inst-ccache', 'dormant-update-aim',
    'chk-uninstall-driver', 'rebuild-force-dismount', 'rebuild-dismount-other-disks', 'rebuild-preserve-data',
    'set-update-confirm-unpinned', 'aim-trust-force-dismount',
  ]);
  const radioIds = new Set(['rebuild-mode-inram', 'rebuild-mode-ondisk']);
  const divIds = new Set(['rebuild-migration-mode-wrap', 'elev-compat-banner', 'tests-section', 'tests-list']);
  const spanIds = new Set(['rebuild-mode-inram-label', 'rebuild-mode-ondisk-label', 'tests-count-badge']);
  const getEl = (id) => {
    if (!elements.has(id)) {
      let tag = 'INPUT';
      if (id.startsWith('set-drive') || id.startsWith('set-block') || id.startsWith('inst-drive') || id.startsWith('inst-block') || id.startsWith('adopt-disk-select') || id === 'inst-aim-source') {
        tag = 'SELECT';
      } else if (divIds.has(id)) {
        tag = 'DIV';
      } else if (spanIds.has(id)) {
        tag = 'SPAN';
      }
      const el = makeEl(id, tag);
      if (checkboxIds.has(id)) el.type = 'checkbox';
      if (radioIds.has(id)) {
        el.type = 'radio';
        el.name = 'rebuild-migration-mode';
        el.value = id === 'rebuild-mode-inram' ? 'in-ram' : 'on-disk';
      }
      if (id === 'inst-aim-source') el.value = 'pinned';
      elements.set(id, el);
      if (id === 'btn-confirm-aim-trust') el._lbl = getEl('btn-confirm-aim-trust-label');
    }
    return elements.get(id);
  };
  for (const preId of [
    'rebuild-mode-inram', 'rebuild-mode-ondisk', 'rebuild-migration-mode-wrap',
    'rebuild-mode-inram-label', 'rebuild-mode-ondisk-label', 'elev-compat-banner',
    'tests-section', 'tests-count-badge', 'tests-list',
  ]) {
    getEl(preId);
  }
  for (const f of [
    'volume.driveLetter', 'volume.sizeGB', 'volume.blockSizeExp', 'volume.label', 'volume.dynamic', 'volume.defenderExclusion',
    'build.rootSubfolder', 'build.ccacheEnabled', 'build.ccacheMaxSizeMB', 'build.ccachePath',
    'build.vmWarmupEnabled', 'build.vmWarmupMinMB', 'build.vmWarmupTargetMB', 'build.lowSpaceWarnPct',
  ]) {
    fieldRows.set(f, makeEl(`row-${f}`));
  }

  let snapObj = initialSnap || {
    seq: 1,
    config: {
      state: 'active',
      ownershipMode: 'managed',
      volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
      build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
    },
    prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '1' }, ccache: { installed: true }, defenderAvailable: true },
    freeDriveLetters: ['R'],
    scan: { totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], tests: [], orphanCount: 0 },
  };
  const postedActions = [];
  const openFolderRequests = [];
  const buildGuideRequests = [];
  const toggleAuxPaneCalls = [];
  let streamResolver = null;
  const docListeners = new Map();
  const winListeners = new Map();
  const docEl = { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} };
  const collectButtonsInTree = (node, out = []) => {
    for (const c of node?.children || []) {
      if (c.tagName === 'BUTTON') out.push(c);
      collectButtonsInTree(c, out);
    }
    return out;
  };
  const docObj = {
    documentElement: docEl,
    visibilityState: 'visible',
    getElementById: getEl,
    createElement: (tag) => makeEl('', tag.toUpperCase()),
    querySelector: (sel) => {
      const m = sel.match(/\.field-row\[data-field="([^"]+)"\]/);
      return m ? fieldRows.get(m[1]) || null : null;
    },
    querySelectorAll: (sel) => {
      const lockSel =
        '#builds-list button:not([data-readonly="1"]), #plugins-list button:not([data-readonly="1"]), #tests-list button:not([data-readonly="1"])';
      const plainSel = '#builds-list button, #plugins-list button, #tests-list button';
      if (sel === lockSel || sel === plainSel || sel === '#builds-list button, #plugins-list button') {
        const excludeReadonly = sel === lockSel;
        const listIds = sel.includes('#tests-list')
          ? ['builds-list', 'plugins-list', 'tests-list']
          : ['builds-list', 'plugins-list'];
        const btns = [];
        for (const listId of listIds) {
          const listEl = getEl(listId);
          for (const b of collectButtonsInTree(listEl)) {
            if (excludeReadonly && (b.dataset?.readonly === '1' || b.getAttribute?.('data-readonly') === '1')) {
              continue;
            }
            btns.push(b);
          }
        }
        return btns;
      }
      return [];
    },
    addEventListener: (t, fn) => {
      if (!docListeners.has(t)) docListeners.set(t, []);
      docListeners.get(t).push(fn);
    },
    removeEventListener: (t, fn) => {
      const arr = docListeners.get(t);
      if (arr) docListeners.set(t, arr.filter((f) => f !== fn));
    },
  };

  let fakeNow = 0;
  let nextTimerId = 1;
  const scheduledTimers = new Map();
  const scheduledIntervals = new Map();
  const timerSetTimeout = fakeTimers
    ? (fn, ms = 0) => {
        const id = nextTimerId++;
        scheduledTimers.set(id, { id, fn, at: fakeNow + Math.max(0, Number(ms) || 0) });
        return id;
      }
    : setTimeout;
  const timerClearTimeout = fakeTimers
    ? (id) => {
        scheduledTimers.delete(id);
      }
    : clearTimeout;
  const timerSetInterval = fakeTimers
    ? (fn, ms = 1000) => {
        const id = nextTimerId++;
        const period = Math.max(1, Number(ms) || 1000);
        scheduledIntervals.set(id, { id, fn, period, at: fakeNow + period });
        return id;
      }
    : (fn, ms = 1000) => {
        const id = setInterval(fn, ms);
        scheduledIntervals.set(id, { id });
        return id;
      };
  const timerClearInterval = fakeTimers
    ? (id) => {
        scheduledIntervals.delete(id);
      }
    : (id) => {
        scheduledIntervals.delete(id);
        clearInterval(id);
      };
  const advanceTimers = async (ms) => {
    if (!fakeTimers) {
      await new Promise((r) => setTimeout(r, ms));
      return;
    }
    const target = fakeNow + Math.max(0, Number(ms) || 0);
    while (true) {
      let earliest = null;
      let isInterval = false;
      for (const t of scheduledTimers.values()) {
        if (t.at <= target && (!earliest || t.at < earliest.at || (t.at === earliest.at && t.id < earliest.id))) {
          earliest = t;
          isInterval = false;
        }
      }
      for (const iv of scheduledIntervals.values()) {
        if (iv.at <= target && (!earliest || iv.at < earliest.at || (iv.at === earliest.at && iv.id < earliest.id))) {
          earliest = iv;
          isInterval = true;
        }
      }
      if (!earliest) break;
      fakeNow = earliest.at;
      if (isInterval) {
        earliest.at = fakeNow + earliest.period;
      } else {
        scheduledTimers.delete(earliest.id);
      }
      await earliest.fn();
    }
    fakeNow = target;
  };

  const win = {
    addEventListener: (t, fn) => {
      if (!winListeners.has(t)) winListeners.set(t, []);
      winListeners.get(t).push(fn);
    },
    removeEventListener: (t, fn) => {
      const arr = winListeners.get(t);
      if (arr) winListeners.set(t, arr.filter((f) => f !== fn));
    },
    sidecar: {
      ui: {
        toggleAuxPane: (req) => {
          toggleAuxPaneCalls.push(req);
        },
      },
      fetch: async (p, opts = {}) => {
        if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
        if (p === '/api/stream') return new Promise((resolve) => { streamResolver = resolve; });
        if (p === '/api/migration-plan') {
          const payload = opts?.body ? JSON.parse(opts.body) : {};
          if (migrationPlanHandler) {
            const custom = await migrationPlanHandler(payload, snapObj);
            if (custom) return custom;
          }
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              plan: {
                userDataBytes: 0,
                hasUserData: false,
                neededMB: 0,
                directMoveNeededMB: 0,
                estimatedWriteMB: 0,
                freeCommitMB: 8192,
                totalPhysMB: 8192,
                vmDynamicMemoryEnabled: false,
                maxMemoryMB: 0,
                potentialHeadroomMB: 8192,
                tempRamDriveLetter: 'Z',
                fitsInNewSize: true,
                inRamEligible: true,
                inRamReason: '',
                needsVmWarmup: false,
                directMoveEligible: true,
                onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 0, reason: '' },
              },
            }),
          };
        }
        if (p === '/api/browse-aim-installer') {
          const payload = opts?.body ? JSON.parse(opts.body) : {};
          if (browseHandler) {
            const custom = await browseHandler(payload, snapObj);
            if (custom) return custom;
          }
          return { ok: true, status: 200, json: async () => ({ ok: true, cancelled: true, path: null }) };
        }
        if (p === '/api/open-folder') {
          const payload = opts?.body ? JSON.parse(opts.body) : {};
          openFolderRequests.push(payload);
          if (openFolderHandler) {
            const custom = await openFolderHandler(payload, snapObj);
            if (custom) return custom;
          }
          return { ok: true, status: 200, json: async () => ({ ok: true }) };
        }
        if (p === '/api/build-guide') {
          const payload = opts?.body ? JSON.parse(opts.body) : {};
          buildGuideRequests.push(payload);
          if (buildGuideHandler) {
            const custom = await buildGuideHandler(payload, snapObj);
            if (custom) return custom;
          }
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              uri: `file:///R:/builds/${String(payload.projectKey || '').replace(/\\/g, '/')}/Manual-Build-Guide.md`,
              title: `Manual Build Guide — ${payload.projectKey || 'project'}`,
            }),
          };
        }
        if (p === '/api/action') {
          const payload = opts?.body ? JSON.parse(opts.body) : {};
          postedActions.push(payload);
          if (actionHandler) {
            const custom = await actionHandler(payload, snapObj);
            if (custom) return custom;
          }
          return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
        }
        return { ok: true, status: 200, json: async () => ({ ok: true }) };
      },
    },
  };

  win.parent = embeddedAgy ? { isMockParent: true } : win;

  const env = {
    console,
    setTimeout: timerSetTimeout,
    clearTimeout: timerClearTimeout,
    setInterval: timerSetInterval,
    clearInterval: timerClearInterval,
    now: fakeTimers ? () => fakeNow : () => Date.now(),
    Date,
    Headers,
    AbortController,
    Event: globalThis.Event,
    ResizeObserver: class { observe() {} disconnect() {} },
    MutationObserver: class { observe() {} disconnect() {} },
    getComputedStyle: () => ({ color: 'rgb(255, 255, 255)', getPropertyValue: () => '' }),
    document: docObj,
    window: win,
  };

  const crb = bootCrbUi(env);
  await new Promise((r) => setTimeout(r, 20));

  return {
    crb,
    env,
    elements,
    fieldRows,
    getEl,
    postedActions,
    openFolderRequests,
    buildGuideRequests,
    toggleAuxPaneCalls,
    getActiveIntervalCount: () => scheduledIntervals.size,
    advanceTimers,
    advanceClock: advanceTimers,
    setNow: (ms) => {
      fakeNow = ms;
    },
    dispatchWindowEvent: async (t, ev = {}) => {
      for (const fn of winListeners.get(t) || []) await fn({ preventDefault: () => {}, ...ev });
    },
    getSnap: () => snapObj,
    setSnap: (next) => { snapObj = next; },
    pushStream: async (nextSnap) => {
      if (nextSnap !== undefined) snapObj = nextSnap;
      if (streamResolver) {
        const resFn = streamResolver;
        streamResolver = null;
        resFn({ ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) });
        await new Promise((r) => setTimeout(r, 20));
      }
    },
    dispatchDocKey: async (key) => {
      for (const fn of docListeners.get('keydown') || []) {
        await fn({ key, preventDefault: () => {} });
      }
    },
    dispatchDocEvent: async (t, ev = {}) => {
      for (const fn of docListeners.get(t) || []) {
        await fn({ preventDefault: () => {}, ...ev });
      }
    },
    destroy: () => crb.destroy(),
  };
}
