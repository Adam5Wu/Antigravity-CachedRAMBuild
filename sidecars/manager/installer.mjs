import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import zlib from 'node:zlib';
import { execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { readSidecarVersion } from '../../shared/js/sidecarBootstrap.mjs';
import { buildChildEnv, ensureDirSync, runPowerShellJson } from './fsSafe.mjs';
import {
  composeAbortSignal,
  createProvisionerCatalog,
  findTrustedReleaseByArchiveSha256,
  getDefaultTrustedRelease,
} from './provisionerCatalog.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PKG_VERSION = readSidecarVersion(__dirname, { prefix: '' }) || '3.0.0';
const USER_AGENT = `cached-ram-build/${PKG_VERSION}`;

const SOURCEFORGE_BEST_RELEASE_URL = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
const CCACHE_LATEST_RELEASE_URL = 'https://api.github.com/repos/ccache/ccache/releases/latest';

const DOWNLOAD_PROGRESS_THROTTLE_MS = 150;
const UPSTREAM_VERIFY_CACHE_TTL_MS = 10 * 60 * 1000;

function diffManifestFiles(expectedFiles, actualFiles) {
  const exp = {};
  for (const [k, v] of Object.entries(expectedFiles || {})) {
    exp[String(k).toLowerCase()] = String(v).trim().toUpperCase();
  }
  const act = {};
  for (const [k, v] of Object.entries(actualFiles || {})) {
    act[String(k).toLowerCase()] = String(v).trim().toUpperCase();
  }
  const allKeys = [...new Set([...Object.keys(exp), ...Object.keys(act)])].sort((a, b) =>
    a < b ? -1 : a > b ? 1 : 0
  );
  const diff = [];
  for (const name of allKeys) {
    const inExp = Object.prototype.hasOwnProperty.call(exp, name);
    const inAct = Object.prototype.hasOwnProperty.call(act, name);
    if (inAct && !inExp) {
      diff.push({ name, kind: 'added', recordedSha256: null, actualSha256: act[name] });
    } else if (inExp && !inAct) {
      diff.push({ name, kind: 'removed', recordedSha256: exp[name], actualSha256: null });
    } else if (exp[name] !== act[name]) {
      diff.push({ name, kind: 'modified', recordedSha256: exp[name], actualSha256: act[name] });
    }
  }
  return diff;
}

function parseZipEntries(zipBuffer) {
  if (!Buffer.isBuffer(zipBuffer) || zipBuffer.length < 22) {
    throw new Error('Archive is too small to be a valid ZIP file.');
  }
  if (zipBuffer[0] !== 0x50 || zipBuffer[1] !== 0x4b) {
    throw new Error('Archive does not start with ZIP PK magic bytes.');
  }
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

export function createInstaller({
  dataDir,
  downloadsDir,
  binDir,
  psDir,
  fetchFn,
  inspectCab = null,
  setJobProgress,
  bumpSeq,
  isClosed,
  provisionerCatalog = null,
  shutdownSignal = null,
}) {
  let cachedAimLatest = null;
  let aimCheckPromise = null;
  let lastAimFailureAt = 0;
  const upstreamVerifyCache = new Map();

  const catalogProvider =
    provisionerCatalog ||
    createProvisionerCatalog({
      dataDir,
      toolsDir: path.resolve(__dirname, '..', '..', 'tools'),
      fetchFn,
      bumpSeq,
      isClosed,
      disableAdvisoryFetch: true,
      shutdownSignal,
    });

  function getAuthoritativeCatalog() {
    return catalogProvider.loadAuthoritativeCatalog();
  }

  function getEffectiveCatalog() {
    return catalogProvider.getEffectiveCatalog();
  }

  async function checkAimLatestRelease({ allowNetwork = true } = {}) {
    if (cachedAimLatest && Date.now() - cachedAimLatest.checkedAt < 10 * 60 * 1000) {
      return cachedAimLatest;
    }
    if (!allowNetwork) {
      if (
        !isClosed() &&
        !shutdownSignal?.aborted &&
        !aimCheckPromise &&
        typeof fetchFn === 'function' &&
        (!lastAimFailureAt || Date.now() - lastAimFailureAt >= 60 * 1000)
      ) {
        checkAimLatestRelease({ allowNetwork: true })
          .then((res) => {
            if (res && !isClosed()) bumpSeq();
          })
          .catch(() => {});
      }
      return cachedAimLatest;
    }
    if (typeof fetchFn !== 'function' || shutdownSignal?.aborted) return cachedAimLatest;
    if (aimCheckPromise) return aimCheckPromise;

    aimCheckPromise = (async () => {
      try {
        const init = {
          headers: { Accept: 'application/json', 'User-Agent': USER_AGENT },
        };
        const sig = composeAbortSignal(3500, shutdownSignal);
        if (sig) {
          init.signal = sig;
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
        if (!shutdownSignal?.aborted) {
          lastAimFailureAt = Date.now();
        }
        return cachedAimLatest;
      } finally {
        aimCheckPromise = null;
      }
    })();
    return aimCheckPromise;
  }

  async function downloadAndVerifyAimZip({ downloadUrl, expectedBytes, expectedSha, label }) {
    setJobProgress({
      phase: 'downloading-aim',
      message: `Downloading AIM Toolkit (${label})…`,
      logLine: `Source: ${downloadUrl}`,
    });

    const dlResp = await fetchFn(downloadUrl, {
      headers: { 'User-Agent': 'curl/8.0' },
      redirect: 'follow',
    });
    if (!dlResp.ok) {
      const err = new Error(`AIM Toolkit download failed (HTTP ${dlResp.status}).`);
      err.downloadFailureReason = 'http_error';
      err.httpStatusCode = dlResp.status;
      throw err;
    }

    const chunks = [];
    let received = 0;
    let lastProgressAt = 0;
    let lastPct = -1;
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
          const now = Date.now();
          if (pct !== lastPct && (now - lastProgressAt >= DOWNLOAD_PROGRESS_THROTTLE_MS || received >= expectedBytes)) {
            lastProgressAt = now;
            lastPct = pct;
            setJobProgress({ message: `Downloading AIM Toolkit (${pct}%)…`, replaceLastLog: true });
          }
        }
      }
      if (expectedBytes && lastPct < 100 && received >= expectedBytes) {
        setJobProgress({ message: 'Downloading AIM Toolkit (100%)…', replaceLastLog: true });
      }
    } else {
      const ab = await dlResp.arrayBuffer();
      chunks.push(Buffer.from(ab));
      received = chunks[0].length;
    }

    const archiveBuf = Buffer.concat(chunks);
    const headStr = archiveBuf.subarray(0, 256).toString('utf8').trimStart().toLowerCase();
    if (headStr.startsWith('<!doctype') || headStr.startsWith('<html')) {
      const err = new Error('SourceForge download returned an HTML interstitial page instead of the ZIP archive.');
      err.downloadFailureReason = 'html_interstitial';
      throw err;
    }
    if (expectedBytes !== null && archiveBuf.length !== expectedBytes) {
      const err = new Error(`AIM Toolkit size mismatch: expected ${expectedBytes} bytes, got ${archiveBuf.length} bytes.`);
      err.downloadFailureReason = 'size_mismatch';
      throw err;
    }
    const actualSha = crypto.createHash('sha256').update(archiveBuf).digest('hex');
    if (actualSha !== expectedSha) {
      const err = new Error(`AIM Toolkit SHA-256 mismatch: expected ${expectedSha}, got ${actualSha}.`);
      err.downloadFailureReason = 'sha256_mismatch';
      throw err;
    }

    let entries;
    try {
      entries = parseZipEntries(archiveBuf);
    } catch (zipErr) {
      zipErr.downloadFailureReason = 'zip_invalid';
      throw zipErr;
    }
    const hasCab = entries.some((e) => path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'files.cab');
    if (!hasCab) {
      const err = new Error('Downloaded AIM Toolkit archive does not contain files.cab.');
      err.downloadFailureReason = 'zip_invalid';
      throw err;
    }

    const outPath = path.join(downloadsDir, 'AIMtk.zip');
    await fs.promises.writeFile(outPath, archiveBuf);
    setJobProgress({ logLine: `Verified AIMtk.zip (${archiveBuf.length} bytes, sha256=${actualSha.slice(0, 12)}…).` });
    return { outPath, actualSha };
  }

  async function acquireAimInstaller(options = {}) {
    if (options !== undefined && options !== null && (typeof options !== 'object' || Array.isArray(options))) {
      const err = new Error('acquireAimInstaller options must be an object.');
      err.httpStatus = 400;
      throw err;
    }
    const localInstallerPath =
      options?.localInstallerPath !== undefined && options?.localInstallerPath !== null
        ? String(options.localInstallerPath).trim()
        : '';
    const aimSource =
      options?.aimSource !== undefined && options?.aimSource !== null
        ? String(options.aimSource).trim()
        : localInstallerPath
          ? 'local'
          : 'pinned';
    const allowUnpinnedConsent = Boolean(options?.allowUnpinned);
    const authoritativeOnly = Boolean(options?.authoritativeOnly);

    if (aimSource !== 'pinned' && aimSource !== 'latest' && aimSource !== 'local') {
      const err = new Error(`Invalid aimSource '${aimSource}'. Must be 'pinned', 'latest', or 'local'.`);
      err.httpStatus = 400;
      throw err;
    }

    const authCat = getAuthoritativeCatalog();
    const effCat = authoritativeOnly ? authCat : getEffectiveCatalog();

    ensureDirSync(downloadsDir);
    if (aimSource === 'local') {
      if (!localInstallerPath) {
        const err = new Error("localInstallerPath is required when aimSource is 'local'.");
        err.httpStatus = 400;
        throw err;
      }
      if (/^[/\\]{2}/.test(localInstallerPath)) {
        const err = new Error('UNC network paths are rejected for offline AIM installers.');
        err.httpStatus = 400;
        throw err;
      }
      if (!fs.existsSync(localInstallerPath)) {
        throw new Error(`Local AIM installer not found: ${localInstallerPath}`);
      }
      const st = fs.lstatSync(localInstallerPath);
      if (st.isSymbolicLink() || !st.isFile()) {
        throw new Error('Local AIM installer must be a regular local file (not a symlink/junction).');
      }
      const buf = fs.readFileSync(localInstallerPath);
      const lower = localInstallerPath.toLowerCase();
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
      const authMatch = findTrustedReleaseByArchiveSha256(authCat, sha256);
      const effMatch = authoritativeOnly ? null : findTrustedReleaseByArchiveSha256(effCat, sha256);

      if (authMatch) {
        return {
          installerPath: path.resolve(localInstallerPath),
          sha256,
          version: authMatch.version,
          isPinned: true,
          matchedTrustedVersion: authMatch.version,
          requiresCatalogSync: false,
          bestEffortCatalogSync: false,
          source: 'local',
        };
      }
      if (effMatch) {
        if (allowUnpinnedConsent) {
          return {
            installerPath: path.resolve(localInstallerPath),
            sha256,
            version: effMatch.version,
            isPinned: false,
            matchedTrustedVersion: effMatch.version,
            requiresCatalogSync: true,
            bestEffortCatalogSync: true,
            source: 'local',
          };
        }
        return {
          installerPath: path.resolve(localInstallerPath),
          sha256,
          version: effMatch.version,
          isPinned: true,
          matchedTrustedVersion: effMatch.version,
          requiresCatalogSync: true,
          bestEffortCatalogSync: false,
          source: 'local',
        };
      }
      return {
        installerPath: path.resolve(localInstallerPath),
        sha256,
        version: null,
        isPinned: false,
        matchedTrustedVersion: null,
        requiresCatalogSync: false,
        bestEffortCatalogSync: false,
        source: 'local',
      };
    }

    if (typeof fetchFn !== 'function') {
      throw new Error('HTTP fetch implementation unavailable for SourceForge AIM Toolkit download.');
    }

    if (aimSource === 'pinned') {
      const pinnedRel = getDefaultTrustedRelease(effCat);
      if (!pinnedRel) {
        throw new Error('No default trusted AIM Toolkit release is configured in catalog.');
      }
      try {
        const { outPath, actualSha } = await downloadAndVerifyAimZip({
          downloadUrl: pinnedRel.url,
          expectedBytes: pinnedRel.bytes,
          expectedSha: pinnedRel.archiveSha256,
          label: `pinned v${pinnedRel.version}`,
        });
        const inAuth = Boolean(findTrustedReleaseByArchiveSha256(authCat, actualSha));
        return {
          installerPath: outPath,
          sha256: actualSha,
          version: pinnedRel.version,
          isPinned: true,
          matchedTrustedVersion: pinnedRel.version,
          requiresCatalogSync: !inAuth,
          bestEffortCatalogSync: false,
          source: 'pinned',
        };
      } catch (err) {
        const isChanged =
          err?.downloadFailureReason === 'size_mismatch' ||
          err?.downloadFailureReason === 'sha256_mismatch' ||
          (err?.downloadFailureReason === 'http_error' &&
            (err?.httpStatusCode === 404 || err?.httpStatusCode === 410));
        if (isChanged) {
          err.isPinnedUnavailable = true;
          err.pinnedUnavailableReason = err.downloadFailureReason;
        }
        throw err;
      }
    }

    setJobProgress({
      phase: 'downloading-aim',
      message: 'Resolving latest AIM Toolkit release from SourceForge…',
      logLine: 'Fetching best_release.json…',
    });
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

    const { outPath, actualSha } = await downloadAndVerifyAimZip({
      downloadUrl,
      expectedBytes,
      expectedSha,
      label: path.posix.basename(rel.filename),
    });
    const verMatch = String(rel.filename).match(/(\d{8})/);
    const authMatch = findTrustedReleaseByArchiveSha256(authCat, actualSha);
    const effMatch = authoritativeOnly ? authMatch : findTrustedReleaseByArchiveSha256(effCat, actualSha);
    const inEff = Boolean(effMatch);
    return {
      installerPath: outPath,
      sha256: actualSha,
      version: verMatch ? verMatch[1] : null,
      isPinned: inEff,
      matchedTrustedVersion: effMatch?.version || null,
      requiresCatalogSync: Boolean(effMatch && !authMatch),
      bestEffortCatalogSync: false,
      source: 'latest',
    };
  }

  async function installCcacheNonElevated() {
    setJobProgress({
      phase: 'installing-ccache',
      message: 'Installing ccache (user-space)…',
      logLine: 'Checking Scoop for ccache install…',
    });
    const scoopPs1 = path.join(os.homedir(), 'scoop', 'shims', 'scoop.ps1');
    if (fs.existsSync(scoopPs1)) {
      await new Promise((resolve, reject) => {
        execFile(
          'powershell.exe',
          ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', scoopPs1, 'install', 'ccache'],
          { timeout: 120000, windowsHide: true, env: buildChildEnv(dataDir) },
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
      headers: { Accept: 'application/vnd.github+json', 'User-Agent': USER_AGENT },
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
      headers: { 'User-Agent': USER_AGENT },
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
    const exeEntry = entries.find(
      (e) => !e.isDir && path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'ccache.exe'
    );
    if (!exeEntry) {
      throw new Error('Downloaded ccache archive does not contain ccache.exe.');
    }
    const exeBuf = extractZipEntryBuffer(zipBuf, exeEntry);
    ensureDirSync(binDir);
    const destExe = path.join(binDir, 'ccache.exe');
    await fs.promises.writeFile(destExe, exeBuf);
    setJobProgress({ logLine: `Extracted portable ccache.exe into ${destExe}.` });
  }

  async function inspectAimCab(cabPath) {
    if (typeof inspectCab === 'function') {
      return inspectCab(cabPath);
    }
    const modPaths = catalogProvider.resolveReadOnlyModulePaths?.();
    return runPowerShellJson(
      'inspect-aim-cab.ps1',
      {
        cabPath,
        ...(modPaths ? { readOnlyLibDir: modPaths.readOnlyLibDir } : {}),
      },
      { psDir, dataDir, timeoutMs: 60000, signal: shutdownSignal }
    );
  }

  async function verifyInstalledAgainstUpstream({ version, installedFiles = {}, manifestSha256 = '' } = {}) {
    const ver = typeof version === 'string' ? version.trim() : '';
    if (!/^\d{8}$/.test(ver)) {
      return { status: 'unavailable', version: ver || null, reason: 'invalid_version' };
    }
    const effCat = getEffectiveCatalog();
    const trustedRel = effCat?.releases?.[ver] || null;
    const isKnownTrusted = Boolean(trustedRel);

    const cacheKey = `${ver}:${String(manifestSha256 || '').toUpperCase()}:${trustedRel ? trustedRel.archiveSha256 : ''}`;
    const cached = upstreamVerifyCache.get(cacheKey);
    if (cached && Date.now() - cached.checkedAt < UPSTREAM_VERIFY_CACHE_TTL_MS) {
      return cached.result;
    }

    const storeAndReturn = (result) => {
      upstreamVerifyCache.set(cacheKey, { checkedAt: Date.now(), result });
      return result;
    };

    if (typeof fetchFn !== 'function') {
      return { status: 'unavailable', version: ver, reason: 'fetch_unavailable' };
    }
    if (shutdownSignal?.aborted) {
      return { status: 'unavailable', version: ver, reason: 'aborted' };
    }

    const downloadUrl =
      trustedRel?.url ||
      (cachedAimLatest?.version === ver && cachedAimLatest?.url
        ? cachedAimLatest.url
        : `https://downloads.sourceforge.net/project/aim-toolkit/${ver}/AIMtk.zip`);

    let archiveBuf;
    try {
      const init = {
        headers: { 'User-Agent': 'curl/8.0' },
        redirect: 'follow',
      };
      const sig = composeAbortSignal(10000, shutdownSignal);
      if (sig) {
        init.signal = sig;
      }
      const resp = await fetchFn(downloadUrl, init);
      if (!resp.ok) {
        if (isKnownTrusted && (resp.status === 404 || resp.status === 410)) {
          return storeAndReturn({
            status: 'pinned_unavailable',
            version: ver,
            pinnedUpstreamChanged: true,
            reason: `http_${resp.status}`,
            matched: false,
          });
        }
        return storeAndReturn({ status: 'unavailable', version: ver, reason: `http_${resp.status}` });
      }
      const ab = await resp.arrayBuffer();
      archiveBuf = Buffer.from(ab);
    } catch {
      if (shutdownSignal?.aborted) {
        return { status: 'unavailable', version: ver, reason: 'aborted' };
      }
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'network_error' });
    }

    const headStr = archiveBuf.subarray(0, 256).toString('utf8').trimStart().toLowerCase();
    if (headStr.startsWith('<!doctype') || headStr.startsWith('<html')) {
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'html_interstitial' });
    }

    const actualSha = crypto.createHash('sha256').update(archiveBuf).digest('hex');

    if (
      trustedRel &&
      archiveBuf.length === trustedRel.bytes &&
      actualSha === trustedRel.archiveSha256
    ) {
      const diff = diffManifestFiles(trustedRel.installedFiles, installedFiles);
      return storeAndReturn({
        status: 'pinned_unchanged',
        version: ver,
        archiveSha256: actualSha,
        pinnedUpstreamChanged: false,
        matched: diff.length === 0,
        changedFiles: diff,
      });
    }

    let entries;
    try {
      entries = parseZipEntries(archiveBuf);
    } catch {
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'zip_invalid' });
    }
    const cabEntry = entries.find(
      (e) => !e.isDir && path.posix.basename(e.name.replace(/\\/g, '/')).toLowerCase() === 'files.cab'
    );
    if (!cabEntry) {
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'missing_cab' });
    }

    const tmpCabDir = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-verify-cab-'));
    const tmpCabPath = path.join(tmpCabDir, 'files.cab');
    let cabRes;
    try {
      const cabBuf = extractZipEntryBuffer(archiveBuf, cabEntry);
      fs.writeFileSync(tmpCabPath, cabBuf);
      cabRes = await inspectAimCab(tmpCabPath);
    } catch {
      if (shutdownSignal?.aborted) {
        return { status: 'unavailable', version: ver, reason: 'aborted' };
      }
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'cab_inspect_failed' });
    } finally {
      try {
        fs.rmSync(tmpCabDir, { recursive: true, force: true });
      } catch {}
    }

    if (shutdownSignal?.aborted) {
      return { status: 'unavailable', version: ver, reason: 'aborted' };
    }

    if (!cabRes || !cabRes.ok || !cabRes.files || typeof cabRes.files !== 'object') {
      return storeAndReturn({ status: 'unavailable', version: ver, reason: 'cab_inspect_failed' });
    }

    const diff = diffManifestFiles(cabRes.files, installedFiles);
    const sigValid = Boolean(cabRes.signatureValid);

    if (isKnownTrusted) {
      return storeAndReturn({
        status: 'pinned_upstream_changed',
        version: ver,
        archiveSha256: actualSha,
        pinnedUpstreamChanged: true,
        matchedUpstream: sigValid && diff.length === 0,
        upstreamSignatureValid: sigValid,
        changedFilesVsUpstream: diff,
      });
    }

    if (sigValid && diff.length === 0) {
      return storeAndReturn({
        status: 'matched',
        version: ver,
        archiveSha256: actualSha,
        matched: true,
        changedFiles: [],
      });
    }
    return storeAndReturn({
      status: 'mismatched',
      version: ver,
      archiveSha256: actualSha,
      matched: false,
      upstreamSignatureValid: sigValid,
      changedFiles: diff,
    });
  }

  return {
    checkAimLatestRelease,
    acquireAimInstaller,
    verifyInstalledAgainstUpstream,
    installCcacheNonElevated,
    getEffectiveCatalog,
    getAuthoritativeCatalog,
    getCachedAimLatest: () => cachedAimLatest,
    waitAimCheck: () => (aimCheckPromise ? aimCheckPromise.catch(() => {}) : Promise.resolve()),
  };
}
