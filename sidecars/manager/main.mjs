/**
 * Antigravity Sidecar Backend for Cached RAM Build (`cached-ram-build/manager`).
 *
 * Thin entrypoint wiring config/projects stores, RAMDisk/ccache scanner,
 * Win32 lock verification, elevated-exec client, loopback IPC server,
 * SidecarApp UI/API routes, and action handlers.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { getAntigravityAppDataDir, hardenDataDirAcls, resolveCrbDataDir } from '../../shared/js/dataDir.mjs';
import {
  constructSidecarApp,
  createSidecarApp,
  isEntrypoint as isSharedEntrypoint,
  loadSidecarSdk,
  readSidecarVersion,
} from '../../shared/js/sidecarBootstrap.mjs';
import {
  ensureDirSync,
  readJsonSafe,
  runPowerShellJson,
  writeAtomicUtf8,
} from './fsSafe.mjs';
import {
  computeSuggestedRootSubfolder,
  createConfigStore,
  validateBooleanStrict,
  validateDriveLetter,
  validateIntRange,
} from './config.mjs';
import { createDefaultSystemProbe, createEmptyCcacheInfo, createScanner } from './scanner.mjs';
import { createInstaller } from './installer.mjs';
import { createElevatedClient } from './elevatedClient.mjs';
import {
  compareSemver,
  computePluginUpdateAdvisory,
  createProvisionerCatalog,
  findTrustedReleaseByArchiveSha256,
  parseSemver,
} from './provisionerCatalog.mjs';
import { createIpcServer } from './ipc.mjs';
import { createPsWorker } from './psWorker.mjs';
import { registerUiApi } from './uiApi.mjs';
import { createActionDispatcher } from './actions/index.mjs';

export { ensureDirSync };

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const PKG_VERSION = readSidecarVersion(__dirname, { prefix: '' }) || '3.0.0';
const EXPECTED_PROTOCOL = 1;

export function parseCliArgs(argv = []) {
  const args = Array.isArray(argv) ? argv : [];
  let testTrustSourceDir = null;
  let testProvisionerInstallDir = null;

  for (let i = 0; i < args.length; i += 1) {
    const tok = String(args[i] ?? '');
    if (tok === '--test-trust-source-dir' && i + 1 < args.length) {
      const val = String(args[++i] ?? '').trim();
      if (val) testTrustSourceDir = val;
    } else if (tok.startsWith('--test-trust-source-dir=')) {
      const val = tok.slice('--test-trust-source-dir='.length).trim();
      if (val) testTrustSourceDir = val;
    } else if (tok === '--test-provisioner-install-dir' && i + 1 < args.length) {
      const val = String(args[++i] ?? '').trim();
      if (val) testProvisionerInstallDir = val;
    } else if (tok.startsWith('--test-provisioner-install-dir=')) {
      const val = tok.slice('--test-provisioner-install-dir='.length).trim();
      if (val) testProvisionerInstallDir = val;
    }
  }

  return { testTrustSourceDir, testProvisionerInstallDir };
}

export function resolveTestTrustSourceConfig(argv = [], { sidecarDir = __dirname } = {}) {
  const cli = parseCliArgs(argv);
  if (cli.testTrustSourceDir || cli.testProvisionerInstallDir) {
    return cli;
  }
  const fbPath = path.join(sidecarDir, 'test-trust-source.json');
  const fb = readJsonSafe(fbPath, null);
  if (fb && typeof fb === 'object' && !Array.isArray(fb)) {
    const src =
      typeof fb.testTrustSourceDir === 'string' && fb.testTrustSourceDir.trim()
        ? fb.testTrustSourceDir.trim()
        : null;
    const inst =
      typeof fb.testProvisionerInstallDir === 'string' && fb.testProvisionerInstallDir.trim()
        ? fb.testProvisionerInstallDir.trim()
        : null;
    if (src || inst) {
      return { testTrustSourceDir: src, testProvisionerInstallDir: inst };
    }
  }
  return { testTrustSourceDir: null, testProvisionerInstallDir: null };
}

function compareVersionStrings(left, right) {
  const a = String(left ?? '').trim();
  const b = String(right ?? '').trim();
  if (!a || !b) return a.localeCompare(b);
  if (parseSemver(a) && parseSemver(b)) {
    return compareSemver(a, b);
  }
  if (/^\d+$/.test(a) && /^\d+$/.test(b)) {
    const na = BigInt(a);
    const nb = BigInt(b);
    return na < nb ? -1 : na > nb ? 1 : 0;
  }
  const pa = a.split('.').map((p) => (/^\d+$/.test(p) ? Number(p) : p));
  const pb = b.split('.').map((p) => (/^\d+$/.test(p) ? Number(p) : p));
  const len = Math.max(pa.length, pb.length);
  for (let i = 0; i < len; i += 1) {
    const va = pa[i] ?? 0;
    const vb = pb[i] ?? 0;
    if (typeof va === 'number' && typeof vb === 'number') {
      if (va !== vb) return va < vb ? -1 : 1;
    } else {
      const cmp = String(va).localeCompare(String(vb));
      if (cmp !== 0) return cmp;
    }
  }
  return 0;
}

function getAppDataRoot(options = {}) {
  if (options.appDataDir && String(options.appDataDir).trim()) {
    return path.resolve(String(options.appDataDir).trim());
  }
  return getAntigravityAppDataDir();
}

function resolveDataDir(options = {}) {
  const envView =
    options.appDataDir && String(options.appDataDir).trim()
      ? { ...process.env, ANTIGRAVITY_APP_DATA_DIR: getAppDataRoot(options) }
      : process.env;
  return resolveCrbDataDir({
    overrideDir: options.dataDir ? String(options.dataDir).trim() : null,
    env: envView,
  });
}

function resolveElevatedDataDir(options = {}) {
  if (options.elevatedDataDir && String(options.elevatedDataDir).trim()) {
    return path.resolve(String(options.elevatedDataDir).trim());
  }
  const elevRoot =
    options.elevatedAppDataDir && String(options.elevatedAppDataDir).trim()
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

export async function startManager(options = {}) {
  const disableTestExpirySweep = Boolean(options.disableTestExpirySweep);

  const DATA_DIR = resolveDataDir(options);
  const ELEVATED_DATA_DIR = resolveElevatedDataDir(options);
  const TOOLS_DIR = resolveToolsDir(options);
  const PS_DIR = path.join(__dirname, 'ps');
  const RUNTIME_PATH = path.join(DATA_DIR, 'runtime.json');
  const DOWNLOADS_DIR = path.join(DATA_DIR, 'downloads');
  const BIN_DIR = path.join(DATA_DIR, 'bin');
  const LOGO_PATH = path.resolve(__dirname, '..', '..', 'assets', 'logo.svg');
  const fetchFn = options.fetchImpl || globalThis.fetch;

  ensureDirSync(DATA_DIR);
  const aclOpts = options.execFileImpl ? { execFileImpl: options.execFileImpl } : undefined;
  const aclHardener = !options.skipAclHardening
    ? typeof options.hardenDataDirAcls === 'function'
      ? options.hardenDataDirAcls(DATA_DIR, aclOpts)
      : hardenDataDirAcls(DATA_DIR, aclOpts)
    : Promise.resolve();
  const [{ SidecarApp, Response }] = await Promise.all([loadSidecarSdk(), aclHardener]);

  const shutdownController = new AbortController();
  const shutdownSignal = shutdownController.signal;
  const backgroundRefreshCooldownMs =
    options.backgroundRefreshCooldownMs !== undefined
      ? Math.max(0, Number(options.backgroundRefreshCooldownMs) || 0)
      : 5000;
  const initialScanRetryDelayMs =
    options.initialScanRetryDelayMs !== undefined ? Number(options.initialScanRetryDelayMs) : 2000;

  let stateSeq = 1;
  const streamWaiters = new Set();
  let backgroundRefreshPromise = null;
  let backgroundRefreshPending = false;
  let backgroundRefreshPendingForce = false;
  let backgroundRefreshPendingProbe = false;
  let lastProbeCompletedAt = 0;
  let activeColdScanPromise = null;
  let initialScanFailed = false;
  let lastInitialScanError = null;
  let initialScanRetryTimer = null;
  let initialScanRetryWake = null;
  let initialScanRetryAttempted = false;
  let closed = false;
  let activeUiJob = null;
  let lastJobLogReplaceable = false;
  let lastErrorBanner = null;

  function clearActiveUiJob() {
    const hadJob = Boolean(activeUiJob);
    activeUiJob = null;
    lastJobLogReplaceable = false;
    return hadJob;
  }

  function appendJobLogLine(line, { replaceLast = false } = {}) {
    if (!activeUiJob) return;
    const text = String(line ?? '').trim();
    if (!text) return;
    const logs = activeUiJob.logs;
    if (replaceLast && lastJobLogReplaceable && logs.length > 0) {
      logs[logs.length - 1] = text;
      return;
    }
    if (logs.length > 0 && logs[logs.length - 1] === text) {
      lastJobLogReplaceable = Boolean(replaceLast);
      return;
    }
    logs.push(text);
    while (logs.length > 200) logs.shift();
    lastJobLogReplaceable = Boolean(replaceLast);
  }

  function bumpSeq() {
    stateSeq += 1;
    for (const waiter of streamWaiters) {
      clearTimeout(waiter.timer);
      waiter.resolve(true);
    }
    streamWaiters.clear();
    return stateSeq;
  }

  function setJobProgress(patch = {}) {
    const { logLine, replaceLastLog = false, ...rest } = patch;
    if (!activeUiJob) {
      activeUiJob = {
        action: rest.action || 'job',
        phase: rest.phase || '',
        message: rest.message || '',
        logs: [],
        elevatedState: null,
        startedAt: new Date().toISOString(),
        error: null,
      };
      lastJobLogReplaceable = false;
    }
    Object.assign(activeUiJob, rest);
    if (rest.message) {
      appendJobLogLine(rest.message, { replaceLast: Boolean(replaceLastLog) });
    }
    if (logLine) {
      appendJobLogLine(logLine, { replaceLast: false });
    }
    bumpSeq();
  }

  const psWorker =
    options.psWorker !== undefined
      ? options.psWorker
      : options.useInProcessMutexOnly
        ? null
        : createPsWorker({ psDir: PS_DIR, dataDir: DATA_DIR });

  const configStore = createConfigStore({
    dataDir: DATA_DIR,
    psDir: PS_DIR,
    useInProcessMutexOnly: Boolean(options.useInProcessMutexOnly),
    psWorker,
  });

  const resolvedCliTestCfg = resolveTestTrustSourceConfig(
    options.argv !== undefined ? options.argv : process.argv.slice(2),
    { sidecarDir: options.sidecarDir || __dirname }
  );
  const testTrustSourceDir =
    options.testTrustSourceDir !== undefined ? options.testTrustSourceDir : resolvedCliTestCfg.testTrustSourceDir;
  const testProvisionerInstallDir =
    options.testProvisionerInstallDir !== undefined
      ? options.testProvisionerInstallDir
      : resolvedCliTestCfg.testProvisionerInstallDir;

  const provisionerCatalog =
    options.provisionerCatalog ||
    createProvisionerCatalog({
      dataDir: DATA_DIR,
      toolsDir: TOOLS_DIR,
      provisionerDir: options.provisionerDir || path.resolve(__dirname, '..', '..', 'provisioner'),
      installDir: options.provisionerInstallDir || null,
      testTrustSourceDir,
      testProvisionerInstallDir,
      fetchFn,
      bumpSeq,
      isClosed: () => closed,
      disableAdvisoryFetch: Boolean(options.disableAdvisoryFetch),
      testOnlyTrustSource: Boolean(options.testOnlyTrustSource),
      shutdownSignal,
    });

  const scanner = createScanner({
    dataDir: DATA_DIR,
    psDir: PS_DIR,
    binDir: BIN_DIR,
    configStore,
    probeSystem: options.probeSystem,
    detectCcacheInfo: options.detectCcacheInfo,
    scanRamDisk: options.scanRamDisk,
    getCcacheStats: options.getCcacheStats,
    resolveProcessStartTimes: options.resolveProcessStartTimes,
    provisionerCatalog,
    probeProvisionerMutex: options.probeProvisionerMutex,
    psWorker,
    shutdownSignal,
    onProbeCompleted: (ts) => {
      lastProbeCompletedAt = ts;
      initialScanFailed = false;
      lastInitialScanError = null;
    },
    onBootMutexSettled: () =>
      scheduleBackgroundRefresh({ force: true, forceFollowUp: true, refreshProbe: true }),
  });

  const installer = createInstaller({
    dataDir: DATA_DIR,
    downloadsDir: DOWNLOADS_DIR,
    binDir: BIN_DIR,
    psDir: PS_DIR,
    fetchFn,
    inspectCab: options.inspectAimCab || null,
    setJobProgress,
    bumpSeq,
    isClosed: () => closed,
    provisionerCatalog,
    shutdownSignal,
  });

  const elevatedClient = createElevatedClient({
    dataDir: DATA_DIR,
    elevatedDataDir: ELEVATED_DATA_DIR,
    toolsDir: TOOLS_DIR,
    psDir: PS_DIR,
    fetchFn,
    configStore,
    scanner,
    getActiveUiJob: () => activeUiJob,
    setJobProgress,
    clearActiveUiJob,
    bumpSeq,
    isClosed: () => closed,
    userSid: options.userSid,
    refreshExplorerVolume: options.refreshExplorerVolume,
    skipExplorerRefresh: Boolean(options.skipExplorerRefresh),
    probeProvisionerMutex: options.probeProvisionerMutex,
    psWorker,
    provisionerCatalog,
    sidecarVersion: options.sidecarVersion || PKG_VERSION,
    expectedProtocol: options.expectedProtocol || EXPECTED_PROTOCOL,
    testTrustSourceDir,
    testProvisionerInstallDir,
    shutdownSignal,
    onPendingJobReconciled: !options.disableAutoScan
      ? () => buildStateSnapshot({ refreshScan: true, refreshProbe: false, allowNetwork: false })
      : null,
  });

  function assembleStateSnapshot({ config, elevatedExec, ccacheInfo, aimLatest, advisoryState = null }) {
    const sys = scanner.getCachedSystemProbe() || createDefaultSystemProbe();
    const installedVer = sys.aimToolkit?.version || config.volume.aimVersion || null;
    const installed = Boolean(sys.aimToolkit?.installed);
    const effectiveCatalog = provisionerCatalog.getEffectiveCatalog();
    const authoritativeCatalog = provisionerCatalog.loadAuthoritativeCatalog();
    const pinnedVer = effectiveCatalog?.defaultVersion || null;
    const pinnedRelease = pinnedVer ? effectiveCatalog?.releases?.[pinnedVer] || null : null;

    let updateTargetVersion = null;
    let updateTargetPinned = false;
    let updateAvailable = false;
    let updateRequiresCatalogSync = false;
    if (installed && installedVer && pinnedVer && compareVersionStrings(pinnedVer, installedVer) > 0) {
      updateTargetVersion = pinnedVer;
      updateTargetPinned = true;
      updateAvailable = true;
      const authRel = authoritativeCatalog?.releases?.[pinnedVer] || null;
      updateRequiresCatalogSync = Boolean(
        pinnedRelease && (!authRel || authRel.archiveSha256 !== pinnedRelease.archiveSha256)
      );
    } else if (
      installed &&
      installedVer &&
      aimLatest?.version &&
      compareVersionStrings(aimLatest.version, installedVer) > 0
    ) {
      updateTargetVersion = aimLatest.version;
      const effMatch = findTrustedReleaseByArchiveSha256(effectiveCatalog, aimLatest.sha256);
      const authMatch = findTrustedReleaseByArchiveSha256(authoritativeCatalog, aimLatest.sha256);
      updateTargetPinned = Boolean(effMatch);
      updateAvailable = true;
      updateRequiresCatalogSync = Boolean(effMatch && !authMatch);
    }

    const detectedAimDisks = (sys.aimDisks || []).map((d) => ({
      ...d,
      suggestedRootSubfolder:
        typeof d.suggestedRootSubfolder === 'string'
          ? d.suggestedRootSubfolder
          : computeSuggestedRootSubfolder(d.driveLetter, d.mounted),
    }));

    const activeDriveUpper = config.volume.driveLetter ? config.volume.driveLetter.toUpperCase() : null;
    const activeDisk = activeDriveUpper
      ? detectedAimDisks.find((d) => String(d.driveLetter).toUpperCase() === activeDriveUpper) || null
      : null;
    const canReportAclDrift =
      config.state === 'active' &&
      config.ownershipMode === 'managed' &&
      Boolean(activeDisk?.mounted) &&
      !scanner.isBootMutexHeld();
    const activeAcl = activeDisk?.steadyStateAcl || null;
    const activeBootHook = activeDisk?.bootHook || null;
    const aclDrifted = Boolean(
      canReportAclDrift &&
        (activeAcl?.compliant === false || activeBootHook?.compliant === false)
    );
    const aclIssues = [];
    if (aclDrifted) {
      const steadyIssues = Array.isArray(activeAcl?.reasons) ? activeAcl.reasons : [];
      const bootIssues = Array.isArray(activeBootHook?.reasons) ? activeBootHook.reasons : [];
      for (const item of [...steadyIssues, ...bootIssues]) {
        const msg = typeof item === 'string' ? item.trim() : String(item ?? '').trim();
        if (msg && !aclIssues.includes(msg)) {
          aclIssues.push(msg);
        }
      }
    }
    const aclDrift = {
      drifted: aclDrifted,
      driveLetter: activeDisk?.driveLetter || activeDriveUpper || null,
      issues: aclIssues,
      cimOnly: Boolean(canReportAclDrift && activeBootHook?.cimOnly),
    };
    const otherAimDisks = detectedAimDisks.filter(
      (d) => !activeDriveUpper || String(d.driveLetter).toUpperCase() !== activeDriveUpper
    );

    const latestVer = aimLatest?.version || null;
    const pinnedUpstreamMismatch = Boolean(
      pinnedRelease &&
        pinnedVer &&
        latestVer === pinnedVer &&
        ((aimLatest?.sha256 && aimLatest.sha256.toLowerCase() !== pinnedRelease.archiveSha256) ||
          (aimLatest?.bytes !== null && aimLatest?.bytes !== undefined && aimLatest.bytes !== pinnedRelease.bytes))
    );
    const pluginUpdateAdvisory = computePluginUpdateAdvisory({
      currentVersion: options.sidecarVersion || PKG_VERSION,
      advisoryLatestTag: advisoryState?.latestTag || null,
      advisorySchemaVersion: advisoryState?.schemaVersion ?? null,
    });

    return {
      seq: stateSeq,
      config,
      pluginUpdateAdvisory,
      prerequisites: {
        elevatedExec,
        aimToolkit: {
          ...sys.aimToolkit,
          installedVersion: installedVer,
          pinnedVersion: pinnedVer,
          latestVersion: latestVer,
          pinnedUpstreamMismatch,
          updateTargetVersion,
          updateTargetPinned,
          updateRequiresCatalogSync,
          updateAvailable,
          trust: sys.aimToolkit?.trust || null,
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
      scan: scanner.getCachedScan(),
      aclDrift,
      activeJob: activeUiJob,
      lastError: lastErrorBanner,
    };
  }

  function buildCachedStateSnapshotSync() {
    if (!scanner.getCachedSystemProbe()) return null;
    const config = configStore.readConfigSync();
    const elevatedExec = elevatedClient.getPublicElevatedExecPrereq();
    const ccacheInfo = scanner.getCachedCcacheInfo() || createEmptyCcacheInfo();
    return assembleStateSnapshot({
      config,
      elevatedExec,
      ccacheInfo,
      aimLatest: installer.getCachedAimLatest(),
      advisoryState: provisionerCatalog.getCachedAdvisory(),
    });
  }

  let testExpiryTimer = null;
  let scheduledExpiryEarliestMs = null;
  let scheduledExpiryDelayMs = null;
  let testExpiryBackoffMs = 0;
  let lastAttemptedMinExpiryMs = null;
  let testExpirySweepInFlight = null;

  function clearTestExpiryTimer() {
    if (testExpiryTimer) {
      clearTimeout(testExpiryTimer);
      testExpiryTimer = null;
    }
    scheduledExpiryEarliestMs = null;
    scheduledExpiryDelayMs = null;
  }

  function getEarliestUnpinnedTestExpiryMs(scan, cfg) {
    if (cfg?.state !== 'active' || !scan?.mounted || !Array.isArray(scan?.tests)) {
      return null;
    }
    let earliestMs = null;
    for (const t of scan.tests) {
      if (!t || !t.currentUser || !t.isDirectory || t.running || t.pinned || typeof t.expiresAt !== 'string') {
        continue;
      }
      const ms = Date.parse(t.expiresAt);
      if (!Number.isFinite(ms)) continue;
      if (earliestMs === null || ms < earliestMs) {
        earliestMs = ms;
      }
    }
    return earliestMs;
  }

  function scheduleNextTestExpiry(snap = null) {
    if (closed || disableTestExpirySweep) {
      clearTestExpiryTimer();
      return;
    }
    const cfg = snap?.config || configStore.readConfigSync();
    const scan = snap?.scan || scanner.getCachedScan();
    const earliestMs = getEarliestUnpinnedTestExpiryMs(scan, cfg);
    if (earliestMs === null) {
      clearTestExpiryTimer();
      testExpiryBackoffMs = 0;
      lastAttemptedMinExpiryMs = null;
      return;
    }
    if (lastAttemptedMinExpiryMs === null || earliestMs < lastAttemptedMinExpiryMs) {
      testExpiryBackoffMs = 0;
    }
    const rawDelay = Math.max(0, earliestMs - Date.now());
    const effectiveDelay = Math.max(rawDelay, testExpiryBackoffMs);
    const clampedDelay = Math.min(2_147_483_647, Math.max(0, effectiveDelay));

    if (
      testExpiryTimer &&
      scheduledExpiryEarliestMs === earliestMs &&
      (clampedDelay === 0
        ? scheduledExpiryDelayMs === 0
        : scheduledExpiryDelayMs !== null && Math.abs(scheduledExpiryDelayMs - clampedDelay) <= 50)
    ) {
      return;
    }

    clearTestExpiryTimer();
    scheduledExpiryEarliestMs = earliestMs;
    scheduledExpiryDelayMs = clampedDelay;

    testExpiryTimer = setTimeout(() => {
      testExpiryTimer = null;
      scheduledExpiryEarliestMs = null;
      scheduledExpiryDelayMs = null;
      if (closed) return;
      const curCfg = configStore.readConfigSync();
      if (actions.isActionInFlight() || curCfg.pendingJob != null) {
        testExpiryTimer = setTimeout(() => {
          testExpiryTimer = null;
          scheduledExpiryEarliestMs = null;
          scheduledExpiryDelayMs = null;
          if (!closed) scheduleNextTestExpiry();
        }, 2000);
        if (typeof testExpiryTimer.unref === 'function') {
          testExpiryTimer.unref();
        }
        return;
      }
      lastAttemptedMinExpiryMs = earliestMs;
      const run = Promise.resolve()
        .then(() => actions.sweepExpiredTestRuns())
        .then((res) => {
          if (closed) return;
          if (res?.skipped) {
            testExpiryTimer = setTimeout(() => {
              testExpiryTimer = null;
              scheduledExpiryEarliestMs = null;
              scheduledExpiryDelayMs = null;
              if (!closed) scheduleNextTestExpiry();
            }, 2000);
            if (typeof testExpiryTimer.unref === 'function') {
              testExpiryTimer.unref();
            }
            return;
          }
          const nextEarliestMs = res?.state
            ? getEarliestUnpinnedTestExpiryMs(res.state.scan, res.state.config)
            : null;
          if (
            res?.retainedExpired ||
            !res?.state ||
            (nextEarliestMs !== null && nextEarliestMs <= Date.now())
          ) {
            testExpiryBackoffMs = testExpiryBackoffMs > 0 ? Math.min(60000, testExpiryBackoffMs * 2) : 15000;
          } else {
            testExpiryBackoffMs = 0;
          }
          scheduleNextTestExpiry(res?.state ? { config: res.state.config, scan: res.state.scan } : null);
        })
        .catch(() => {
          if (closed) return;
          testExpiryBackoffMs = testExpiryBackoffMs > 0 ? Math.min(60000, testExpiryBackoffMs * 2) : 15000;
          scheduleNextTestExpiry();
        })
        .finally(() => {
          if (testExpirySweepInFlight === run) {
            testExpirySweepInFlight = null;
          }
        });
      testExpirySweepInFlight = run;
    }, clampedDelay);
    if (typeof testExpiryTimer.unref === 'function') {
      testExpiryTimer.unref();
    }
  }

  async function buildStateSnapshot({
    refreshScan = false,
    refreshProbe = false,
    allowNetwork = true,
    skipBuildsScan = false,
    skipCcacheStats = false,
  } = {}) {
    let config = configStore.readConfigSync();
    const elevatedExec = elevatedClient.getPublicElevatedExecPrereq();
    const ccachePathKey = String(config?.build?.ccachePath || '');
    const ccacheInfo =
      !refreshProbe &&
      scanner.getCachedCcacheInfo() &&
      scanner.getCachedCcachePathKey() === ccachePathKey
        ? scanner.getCachedCcacheInfo()
        : await scanner.detectCcacheInfo(config);
    if (refreshScan || !scanner.getCachedSystemProbe()) {
      const scanRes = await scanner.discoverAndScanRamDisk(config, ccacheInfo, {
        skipProbe: !refreshProbe && Boolean(scanner.getCachedSystemProbe()),
        skipBuildsScan,
        skipCcacheStats,
      });
      if (scanRes?.config) config = scanRes.config;
    }
    const [aimLatest, advisoryState] = await Promise.all([
      installer.checkAimLatestRelease({ allowNetwork }),
      provisionerCatalog.checkAdvisoryCatalog({ allowNetwork }),
    ]);
    const snap = assembleStateSnapshot({ config, elevatedExec, ccacheInfo, aimLatest, advisoryState });
    scheduleNextTestExpiry({ config, scan: snap.scan });
    return snap;
  }

  function scheduleBackgroundRefresh({ force = false, forceFollowUp = false, refreshProbe = true } = {}) {
    if (closed) return backgroundRefreshPromise;
    if (backgroundRefreshPromise) {
      if (forceFollowUp) {
        backgroundRefreshPending = true;
        if (force) backgroundRefreshPendingForce = true;
        if (refreshProbe) backgroundRefreshPendingProbe = true;
      }
      return backgroundRefreshPromise;
    }
    if (
      !force &&
      backgroundRefreshCooldownMs > 0 &&
      lastProbeCompletedAt > 0 &&
      Date.now() - lastProbeCompletedAt < backgroundRefreshCooldownMs
    ) {
      return null;
    }
    backgroundRefreshPromise = buildStateSnapshot({ refreshScan: true, refreshProbe, allowNetwork: false })
      .then((snap) => {
        if (!closed) bumpSeq();
        return snap;
      })
      .catch(() => null)
      .finally(() => {
        backgroundRefreshPromise = null;
        if (backgroundRefreshPending && !closed) {
          const nextForce = backgroundRefreshPendingForce;
          const nextProbe = backgroundRefreshPendingProbe;
          backgroundRefreshPending = false;
          backgroundRefreshPendingForce = false;
          backgroundRefreshPendingProbe = false;
          scheduleBackgroundRefresh({ force: nextForce, refreshProbe: nextProbe });
        }
      });
    return backgroundRefreshPromise;
  }

  function isBackgroundRefreshInFlight() {
    return Boolean(backgroundRefreshPromise || activeColdScanPromise);
  }

  function waitRetryDelay(ms) {
    if (ms <= 0 || closed || shutdownSignal.aborted) {
      return Promise.resolve();
    }
    return new Promise((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        if (initialScanRetryTimer) {
          clearTimeout(initialScanRetryTimer);
          initialScanRetryTimer = null;
        }
        if (initialScanRetryWake === finish) {
          initialScanRetryWake = null;
        }
        resolve();
      };
      initialScanRetryWake = finish;
      initialScanRetryTimer = setTimeout(finish, ms);
      if (typeof initialScanRetryTimer.unref === 'function') {
        initialScanRetryTimer.unref();
      }
    });
  }

  async function runOrJoinColdScan({ allowNetwork = true } = {}) {
    if (activeColdScanPromise) {
      initialScanRetryWake?.();
      await activeColdScanPromise;
    } else {
      if (initialScanFailed) {
        initialScanFailed = false;
        lastInitialScanError = null;
        bumpSeq();
      }
      const p = Promise.resolve()
        .then(() => scheduleBackgroundRefresh({ force: true, refreshProbe: true }))
        .catch(() => null)
        .finally(() => {
          if (activeColdScanPromise === p) {
            activeColdScanPromise = null;
          }
        });
      activeColdScanPromise = p;
      await p;
      if (!scanner.getCachedSystemProbe() && !closed && !shutdownSignal.aborted) {
        initialScanFailed = true;
        lastInitialScanError = scanner.getLastProbeError()?.message || 'Failed to probe system environment.';
        bumpSeq();
      }
    }
    if (!scanner.getCachedSystemProbe()) {
      throw scanner.getLastProbeError() || new Error(lastInitialScanError || 'Failed to probe system environment.');
    }
    return await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork });
  }

  async function probeMigration(params = {}) {
    const cfg = configStore.readConfigSync();
    const sys = scanner.getCachedSystemProbe();
    const currentDriveLetter = cfg.volume.driveLetter || null;
    const rawTarget = params?.targetDriveLetter;
    const targetDriveLetter =
      rawTarget !== undefined && rawTarget !== null && String(rawTarget).trim() !== ''
        ? validateDriveLetter(rawTarget)
        : currentDriveLetter;
    const sizeGB = validateIntRange(params?.sizeGB, cfg.volume.sizeGB, {
      min: 1,
      max: 128,
      name: 'RAMDisk sizeGB',
    });
    const dynamic = validateBooleanStrict(params?.dynamic, cfg.volume.dynamic, 'dynamic');
    const blockSizeExp = validateIntRange(params?.blockSizeExp, cfg.volume.blockSizeExp, {
      min: 12,
      max: 30,
      name: 'blockSizeExp',
    });
    const isDriverUpgrade = validateBooleanStrict(params?.isDriverUpgrade, false, 'isDriverUpgrade');
    const minFreePct = validateIntRange(params?.minFreePct, cfg.build.lowSpaceWarnPct, {
      min: 5,
      max: 20,
      name: 'minFreePct',
    });
    const rootSubfolder = cfg.build.rootSubfolder || '';
    const tempRelPath = rootSubfolder ? `${rootSubfolder}\\temp` : 'temp';
    const modPaths = provisionerCatalog.resolveReadOnlyModulePaths?.();

    const probeArgs = {
      currentDriveLetter,
      targetDriveLetter,
      sizeGB,
      dynamic,
      blockSizeExp,
      rootSubfolder,
      tempRelPath,
      isDriverUpgrade,
      minFreePct,
      ...(modPaths ? { readOnlyLibDir: modPaths.readOnlyLibDir } : {}),
      ...(Number.isInteger(sys?.maxStaticSizeGB) && sys.maxStaticSizeGB > 0
        ? { maxStaticSizeGB: sys.maxStaticSizeGB }
        : {}),
    };

    if (typeof options.probeMigration === 'function') {
      return options.probeMigration({ ...probeArgs, cfg, sys });
    }
    return runPowerShellJson('probe-migration.ps1', probeArgs, {
      psDir: PS_DIR,
      dataDir: DATA_DIR,
      timeoutMs: 25000,
    });
  }

  async function warmupVmMemory(neededMB = 0) {
    const reqMB = Math.max(0, Math.trunc(Number(neededMB) || 0));
    if (typeof options.warmupVmMemory === 'function') {
      return options.warmupVmMemory({ neededMB: reqMB, toolsDir: TOOLS_DIR });
    }
    return runPowerShellJson(
      'warmup-vm-memory.ps1',
      { toolsDir: TOOLS_DIR, neededMB: reqMB },
      { psDir: PS_DIR, dataDir: DATA_DIR, timeoutMs: 45000 }
    );
  }

  const actions = createActionDispatcher({
    dataDir: DATA_DIR,
    downloadsDir: DOWNLOADS_DIR,
    toolsDir: TOOLS_DIR,
    psDir: PS_DIR,
    psWorker,
    configStore,
    scanner,
    installer,
    elevatedClient,
    provisionerCatalog,
    buildStateSnapshot,
    getCachedSystemProbe: scanner.getCachedSystemProbe,
    runOrJoinColdScan,
    setJobProgress,
    clearActiveUiJob,
    setLastErrorBanner: (msg) => {
      lastErrorBanner = msg;
    },
    bumpSeq,
    resolveProcessStartTimes: options.resolveProcessStartTimes,
    runPsProjectJunctionHelper: options.runPsProjectJunctionHelper,
    probeMigration,
    warmupVmMemory,
    shutdownSignal,
  });

  async function handleUiAction(payload = {}) {
    const res = await actions.handleAction(payload);
    const actionKey = typeof payload?.action === 'string' ? payload.action.trim().toLowerCase().replace(/[^a-z0-9]/g, '') : '';
    if (actionKey === 'deletetestrun' || actionKey === 'unpintestrun' || actionKey === 'clearcaches') {
      testExpiryBackoffMs = 0;
      lastAttemptedMinExpiryMs = null;
      scheduleNextTestExpiry(res?.state ? { config: res.state.config, scan: res.state.scan } : null);
    }
    return res;
  }

  const ipc = createIpcServer({
    bumpSeq,
    isClosed: () => closed,
    onNotifyBurst: async () => {
      if (!scanner.getCachedSystemProbe() && (activeColdScanPromise || backgroundRefreshPromise)) {
        await (activeColdScanPromise || backgroundRefreshPromise).catch(() => {});
        if (!closed && scanner.getCachedSystemProbe()) bumpSeq();
        return;
      }
      await buildStateSnapshot({ refreshScan: true, allowNetwork: false });
      if (!closed) bumpSeq();
    },
  });

  const ipcPort = await ipc.listen();
  writeAtomicUtf8(
    RUNTIME_PATH,
    JSON.stringify({
      port: ipcPort,
      token: ipc.ipcBearerToken,
      pid: process.pid,
      startedAt: new Date().toISOString(),
    }) + '\n'
  );

  await elevatedClient.reconcilePendingJobOnStartup();
  let initialScanPromise;
  if (!options.disableAutoScan) {
    initialScanPromise = (async () => {
      try {
        await scheduleBackgroundRefresh({
          force: true,
          refreshProbe: !scanner.getCachedSystemProbe(),
        });
        if (
          !scanner.getCachedSystemProbe() &&
          !closed &&
          !shutdownSignal.aborted &&
          !initialScanRetryAttempted &&
          initialScanRetryDelayMs >= 0
        ) {
          initialScanRetryAttempted = true;
          await waitRetryDelay(initialScanRetryDelayMs);
          if (!closed && !shutdownSignal.aborted && !scanner.getCachedSystemProbe()) {
            await scheduleBackgroundRefresh({ force: true, refreshProbe: true });
          }
        }
        if (!scanner.getCachedSystemProbe() && !closed && !shutdownSignal.aborted) {
          initialScanFailed = true;
          lastInitialScanError =
            scanner.getLastProbeError()?.message || 'Failed to probe system environment.';
          bumpSeq();
        }
      } catch {
        if (!scanner.getCachedSystemProbe() && !closed && !shutdownSignal.aborted) {
          initialScanFailed = true;
          lastInitialScanError =
            scanner.getLastProbeError()?.message || 'Failed to probe system environment.';
          bumpSeq();
        }
      } finally {
        if (activeColdScanPromise === initialScanPromise) {
          activeColdScanPromise = null;
        }
      }
      return null;
    })();
    activeColdScanPromise = initialScanPromise;
  } else {
    initialScanPromise = Promise.resolve(null);
  }

  let webServer = null;
  let webPort = 0;

  async function closeResources() {
    if (closed) return;
    closed = true;
    backgroundRefreshPending = false;
    backgroundRefreshPendingForce = false;
    backgroundRefreshPendingProbe = false;
    if (initialScanRetryTimer) {
      clearTimeout(initialScanRetryTimer);
      initialScanRetryTimer = null;
    }
    initialScanRetryWake?.();
    shutdownController.abort();
    clearTestExpiryTimer();
    elevatedClient.stopReconcilePoll();
    scanner.stopBootMutexWatcher();
    for (const w of streamWaiters) {
      clearTimeout(w.timer);
      w.resolve(false);
    }
    streamWaiters.clear();
    if (activeColdScanPromise) {
      await activeColdScanPromise.catch(() => {});
    }
    if (backgroundRefreshPromise) {
      await backgroundRefreshPromise.catch(() => {});
    }
    scanner.stopBootMutexWatcher();
    if (testExpirySweepInFlight) {
      await testExpirySweepInFlight.catch(() => {});
    }
    await installer.waitAimCheck();
    await provisionerCatalog.waitAdvisoryCheck();

    try {
      const rt = readJsonSafe(RUNTIME_PATH, null);
      if (rt && rt.pid === process.pid && rt.port === ipcPort) {
        fs.rmSync(RUNTIME_PATH, { force: true });
      }
    } catch {}

    await ipc.close();
    if (psWorker && typeof psWorker.stop === 'function') {
      await psWorker.stop().catch(() => {});
    }
    try { webServer?.closeIdleConnections?.(); } catch {}
    try { webServer?.closeAllConnections?.(); } catch {}
  }

  const sidecarLifecycle = createSidecarApp({
    createApp: (opts) =>
      constructSidecarApp({
        SidecarApp,
        webPort: opts.webPort,
        uiToken: opts.uiToken,
      }),
    registerRoutes: (app) => {
      registerUiApi(app, Response, {
        webRoot: __dirname,
        logoPath: LOGO_PATH,
        bootAssetVersion: Date.now().toString(36),
        psDir: PS_DIR,
        dataDir: DATA_DIR,
        getSeq: () => stateSeq,
        streamWaiters,
        readConfigSync: () => configStore.readConfigSync(),
        readProjectsSync: () => configStore.readProjectsSync(),
        getCachedSystemProbe: scanner.getCachedSystemProbe,
        buildCachedStateSnapshotSync,
        buildStateSnapshot,
        scheduleBackgroundRefresh,
        handleAction: handleUiAction,
        probeMigration,
        browseAimInstaller: options.browseAimInstaller || null,
        openFolder: options.openFolder || null,
        openGuideExternal: options.openGuideExternal || null,
        isClosed: () => closed,
        isBackgroundRefreshInFlight,
        isInitialScanFailed: () => initialScanFailed,
        getLastInitialScanError: () => lastInitialScanError,
        runOrJoinColdScan,
      });
    },
    onServer: (server) => {
      webServer = server;
      webPort =
        server?.address?.()?.port ?? Number(options.webPort || process.env.ANTIGRAVITY_SIDECAR_WEB_PORT || 0);
    },
    onShutdown: async () => {
      await closeResources();
    },
  });

  let started;
  try {
    started = await sidecarLifecycle.start(options);
  } catch (err) {
    await closeResources();
    throw err;
  }

  return {
    app: started.app,
    ipcServer: ipc.server,
    ipcPort,
    ipcBearerToken: ipc.ipcBearerToken,
    webServer,
    webPort,
    dataDir: DATA_DIR,
    initialScanPromise,
    close: async () => {
      await started.stop('close');
    },
  };
}

if (isSharedEntrypoint(import.meta.url)) {
  startManager().catch((err) => {
    console.error('[cached-ram-build] fatal startup error:', err);
    process.exit(1);
  });
}
