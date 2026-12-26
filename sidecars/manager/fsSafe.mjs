import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFile, execFileSync } from 'node:child_process';
import {
  deleteDirectorySafeSync,
  emptyDirectoryReparseSafeSync,
} from '../../shared/js/fsSafeDelete.mjs';

export const deleteDirectorySafe = deleteDirectorySafeSync;
export const emptyDirectoryReparseSafe = emptyDirectoryReparseSafeSync;

export function stripBom(text) {
  return typeof text === 'string' && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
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
  const dir = path.dirname(targetPath);
  ensureDirSync(dir);
  const tmpPath = `${targetPath}.tmp.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmpPath, content, 'utf8');
  try {
    fs.renameSync(tmpPath, targetPath);
    return;
  } catch (err) {
    try {
      fs.rmSync(tmpPath, { force: true });
    } catch {}
    throw err;
  }
}

export async function writeAtomicUtf8Async(targetPath, content) {
  const dir = path.dirname(targetPath);
  ensureDirSync(dir);
  const tmpPath = `${targetPath}.tmp.${process.pid}.${Date.now()}.${crypto.randomBytes(4).toString('hex')}`;
  await fs.promises.writeFile(tmpPath, content, 'utf8');
  let lastErr = null;
  for (let attempt = 1; attempt <= 6; attempt++) {
    try {
      await fs.promises.rename(tmpPath, targetPath);
      return;
    } catch (err) {
      lastErr = err;
      if (attempt < 6) {
        await new Promise((resolve) => setTimeout(resolve, 20 * attempt));
      }
    }
  }
  try {
    await fs.promises.rm(tmpPath, { force: true });
  } catch {}
  throw lastErr;
}

export function isSubPath(parentDir, childDir) {
  const p = path.resolve(parentDir).replace(/[\\/]+$/, '').toLowerCase();
  const c = path.resolve(childDir).replace(/[\\/]+$/, '').toLowerCase();
  return c === p || c.startsWith(p + path.sep);
}

export function moveDirSameVolume(srcDir, destDir) {
  if (isSubPath(srcDir, destDir) || isSubPath(destDir, srcDir)) {
    const err = new Error(`Cannot move overlapping paths: '${srcDir}' -> '${destDir}'.`);
    err.httpStatus = 400;
    throw err;
  }
  try {
    fs.lstatSync(srcDir);
  } catch (err) {
    if (err?.code === 'ENOENT') return false;
    throw err;
  }
  ensureDirSync(path.dirname(destDir));
  fs.renameSync(srcDir, destDir);
  return true;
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

export function runExe(filePath, args, { timeoutMs = 15000, dataDir = null, extraEnv = {} } = {}) {
  return new Promise((resolve, reject) => {
    execFile(
      filePath,
      args,
      {
        timeout: timeoutMs,
        windowsHide: true,
        maxBuffer: 4 * 1024 * 1024,
        env: buildChildEnv(dataDir, extraEnv),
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

export function runPowerShellJson(scriptName, argsObj = {}, { psDir, dataDir = null, timeoutMs = 25000, extraEnv = {}, sta = false } = {}) {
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
      },
      (err, stdout, stderr) => {
        const outText = stripBom(String(stdout || '')).trim();
        const errText = String(stderr || '').trim();
        if (err) {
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

export function queryCurrentUserSidSync({ timeoutMs = 10000, strict = false } = {}) {
  if (!strict && cachedUserSidSync) return cachedUserSidSync;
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

export async function hardenDataDirAcls(dataDir) {
  const sid = await queryCurrentUserSid({ timeoutMs: 1500, strict: false });
  if (!sid) return;
  await new Promise((resolve) => {
    execFile(
      'icacls.exe',
      [
        dataDir,
        '/inheritance:r',
        '/grant:r',
        '*S-1-5-18:(OI)(CI)F',
        '*S-1-5-32-544:(OI)(CI)F',
        `*${sid}:(OI)(CI)F`,
      ],
      { timeout: 2500, windowsHide: true },
      () => resolve()
    );
  });
}
