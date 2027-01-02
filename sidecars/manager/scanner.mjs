import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import {
  getDirBytesNoFollow,
  getVolumeSpaceStats,
  isSafeNonSymlinkDir,
  isSafePathChain,
  isVolumeWritable,
  readJsonSafe,
  readRetainedMetaSafe,
  runExe,
  runPowerShellJson,
  splitRamRootChain,
  splitSubPathSegments,
  stripBom,
} from './fsSafe.mjs';
import {
  computeRamRoot,
  ensureRamRootLayout,
  getCrbUserTempDir,
  getCrbUserTestsDir,
  getCurrentCrbUserKey,
  PLUGIN_NAME_RE,
} from './config.mjs';
import { scanLocks } from './locks.mjs';
import { probeProvisionerMutexState as probeSharedProvisionerMutexState } from './elevatedClient.mjs';

function createEmptyScan() {
  return {
    ramRoot: null,
    driveRoot: null,
    mounted: false,
    writable: false,
    totalBytes: 0,
    freeBytes: 0,
    usedBytes: 0,
    buildsBytes: 0,
    cachesBytes: 0,
    worktreesBytes: 0,
    compilerCacheBytes: 0,
    pioLibdepsBytes: 0,
    tempBytes: 0,
    testsBytes: 0,
    unlockedTestsBytes: 0,
    pluginsBytes: 0,
    otherBytes: 0,
    builds: [],
    plugins: [],
    tests: [],
    testLocks: [],
    hasUnresolvedTestLocks: false,
    orphanCount: 0,
    ccacheStats: null,
    scannedAt: null,
  };
}

export function createEmptyCcacheInfo() {
  return { installed: false, path: null, version: null, source: null };
}

export function createDefaultSystemProbe() {
  return {
    aimToolkit: { installed: false, version: null, rebootPending: false, trust: null },
    aimDisks: [],
    defenderAvailable: false,
    freeDriveLetters: ['R'],
    recommendedDriveLetter: 'R',
    recommendedSizeGB: 4,
    maxStaticSizeGB: 8,
    totalVisibleMemoryGB: 8,
  };
}

export function createScanner({
  dataDir,
  psDir,
  binDir,
  configStore,
  probeSystem = null,
  detectCcacheInfo: detectCcacheInfoOverride = null,
  scanRamDisk = null,
  getCcacheStats: getCcacheStatsOverride = null,
  resolveProcessStartTimes = null,
  provisionerCatalog = null,
  probeProvisionerMutex = null,
  psWorker = null,
  onBootMutexSettled = null,
  onProbeCompleted = null,
  shutdownSignal = null,
}) {
  const BOOT_MUTEX_POLL_INTERVAL_MS = 500;
  const BOOT_MUTEX_WATCH_TIMEOUT_MS = 15000;
  let cachedSystemProbe = null;
  let lastProbeError = null;
  let cachedCcacheInfo = null;
  let cachedCcachePathKey = null;
  let cachedCcacheEnvKey = null;
  let cachedScan = createEmptyScan();
  let rebootRequiredWhileMounted = false;
  let bootMutexHeld = false;
  let bootMutexTimer = null;
  let bootMutexWatcherGen = 0;
  let watcherRunning = false;
  let activeWatchScanGen = 0;
  let scanGen = 0;

  function createAbortError(message = 'Operation aborted.') {
    return Object.assign(new Error(message), { name: 'AbortError' });
  }

  function stopBootMutexWatcher() {
    bootMutexWatcherGen += 1;
    watcherRunning = false;
    if (bootMutexTimer) {
      clearTimeout(bootMutexTimer);
      bootMutexTimer = null;
    }
  }

  async function probeProvisionerMutexState({ signal = shutdownSignal } = {}) {
    if (signal?.aborted) {
      return { held: false, error: false, aborted: true };
    }
    return probeSharedProvisionerMutexState({
      probeProvisionerMutex,
      psWorker,
      psDir,
      dataDir,
      logPrefix: 'scanner',
      signal,
    });
  }

  function ensureBootMutexWatcher(watchScanGen) {
    if (shutdownSignal?.aborted) return;
    activeWatchScanGen = watchScanGen;
    if (watcherRunning) return;
    watcherRunning = true;
    const myWatcherGen = bootMutexWatcherGen;
    const deadline = Date.now() + BOOT_MUTEX_WATCH_TIMEOUT_MS;

    const scheduleTick = () => {
      if (!watcherRunning || myWatcherGen !== bootMutexWatcherGen || shutdownSignal?.aborted) return;
      bootMutexTimer = setTimeout(async () => {
        bootMutexTimer = null;
        if (!watcherRunning || myWatcherGen !== bootMutexWatcherGen || shutdownSignal?.aborted) return;
        let held = false;
        if (Date.now() < deadline) {
          const probe = await probeProvisionerMutexState({ signal: shutdownSignal });
          if (
            !watcherRunning ||
            myWatcherGen !== bootMutexWatcherGen ||
            shutdownSignal?.aborted ||
            probe?.aborted
          ) {
            return;
          }
          held = Boolean(probe?.held);
        }
        if (held && Date.now() < deadline) {
          scheduleTick();
          return;
        }
        bootMutexHeld = false;
        const settledGen = activeWatchScanGen;
        stopBootMutexWatcher();
        if (settledGen === scanGen && !shutdownSignal?.aborted && typeof onBootMutexSettled === 'function') {
          Promise.resolve(onBootMutexSettled()).catch(() => {});
        }
      }, BOOT_MUTEX_POLL_INTERVAL_MS);
      if (typeof bootMutexTimer.unref === 'function') {
        bootMutexTimer.unref();
      }
    };

    scheduleTick();
  }

  function hasMissingLayoutDirs(ramRoot) {
    if (!ramRoot) return false;
    const requiredDirs = [
      ramRoot,
      path.join(ramRoot, 'builds'),
      path.join(ramRoot, 'cache'),
      path.join(ramRoot, 'cache', 'ccache'),
      path.join(ramRoot, 'plugins'),
      path.join(ramRoot, 'temp'),
      path.join(ramRoot, 'tests'),
      path.join(ramRoot, 'tests', '.locks'),
      getCrbUserTempDir(ramRoot),
      getCrbUserTestsDir(ramRoot),
    ];
    for (const dir of requiredDirs) {
      if (!fs.existsSync(dir)) return true;
    }
    return false;
  }

  async function detectSystemEnvironment({ signal = null } = {}) {
    const effSignal = signal || shutdownSignal;
    if (effSignal?.aborted) {
      throw createAbortError();
    }
    try {
      let res;
      if (typeof probeSystem === 'function') {
        res = await probeSystem({ signal: effSignal });
      } else {
        const modPaths = provisionerCatalog?.resolveReadOnlyModulePaths?.();
        const cfg = configStore?.readConfigSync?.();
        const rootSub = typeof cfg?.build?.rootSubfolder === 'string' ? cfg.build.rootSubfolder.trim() : '';
        const tempRelPath = rootSub ? `${rootSub}\\temp` : 'temp';
        const activeDriveLetter =
          typeof cfg?.volume?.driveLetter === 'string' ? cfg.volume.driveLetter.trim().toUpperCase() : '';
        const payload = modPaths
          ? {
              readOnlyLibDir: modPaths.readOnlyLibDir,
              authoritativeCatalogPath: modPaths.authoritativeCatalogPath,
              tempRelPath,
              activeDriveLetter,
            }
          : { tempRelPath, activeDriveLetter };
        if (psWorker && typeof psWorker.invoke === 'function') {
          res = await psWorker.invoke('detect-env', payload, { timeoutMs: 25000, signal: effSignal });
        } else {
          res = await runPowerShellJson('detect-env.ps1', payload, {
            psDir,
            dataDir,
            timeoutMs: 25000,
            signal: effSignal,
          });
        }
      }
      if (!res || typeof res !== 'object' || Array.isArray(res) || Object.keys(res).length === 0) {
        throw new Error('Empty or invalid detect-env response.');
      }
      cachedSystemProbe = res;
      lastProbeError = null;
      onProbeCompleted?.(Date.now());
      return res;
    } catch (err) {
      if (err?.name === 'AbortError' || effSignal?.aborted) {
        throw err?.name === 'AbortError' ? err : createAbortError();
      }
      lastProbeError = err;
      throw err;
    }
  }

  function getCurrentCcacheEnvKey() {
    return `${process.env.USERPROFILE || ''}\0${process.env.PATH || ''}`;
  }

  async function detectCcacheInfo(config) {
    if (shutdownSignal?.aborted) {
      throw createAbortError();
    }
    const envKey = getCurrentCcacheEnvKey();
    if (typeof detectCcacheInfoOverride === 'function') {
      const res = await detectCcacheInfoOverride(config);
      cachedCcacheInfo = res;
      cachedCcachePathKey = String(config?.build?.ccachePath || '');
      cachedCcacheEnvKey = envKey;
      return res;
    }

    const candidates = [];
    if (config?.build?.ccachePath && String(config.build.ccachePath).trim()) {
      candidates.push({ path: String(config.build.ccachePath).trim(), source: 'config' });
    }
    const scoopExe = path.join(os.homedir(), 'scoop', 'apps', 'ccache', 'current', 'ccache.exe');
    candidates.push({ path: scoopExe, source: 'scoop' });
    candidates.push({ path: path.join(binDir, 'ccache.exe'), source: 'portable' });

    let resolved = null;
    for (const c of candidates) {
      if (fs.existsSync(c.path)) {
        resolved = c;
        break;
      }
    }
    if (!resolved) {
      try {
        const { stdout } = await runExe('where.exe', ['ccache.exe'], {
          timeoutMs: 3000,
          dataDir,
          signal: shutdownSignal,
        });
        const firstLine = stdout
          .split(/\r?\n/)
          .map((l) => l.trim())
          .find((l) => l && fs.existsSync(l));
        if (firstLine) resolved = { path: firstLine, source: 'path' };
      } catch (err) {
        if (err?.name === 'AbortError' || shutdownSignal?.aborted) {
          throw err?.name === 'AbortError' ? err : createAbortError();
        }
      }
    }

    if (!resolved) {
      const res = createEmptyCcacheInfo();
      cachedCcacheInfo = res;
      cachedCcachePathKey = String(config?.build?.ccachePath || '');
      cachedCcacheEnvKey = envKey;
      return res;
    }

    let version = null;
    try {
      const { stdout } = await runExe(resolved.path, ['--version'], {
        timeoutMs: 3000,
        dataDir,
        signal: shutdownSignal,
      });
      const m = stdout.match(/ccache version\s+([^\s\r\n]+)/i);
      if (m) version = m[1];
    } catch (err) {
      if (err?.name === 'AbortError' || shutdownSignal?.aborted) {
        throw err?.name === 'AbortError' ? err : createAbortError();
      }
    }

    const res = {
      installed: true,
      path: resolved.path,
      version,
      source: resolved.source,
    };
    cachedCcacheInfo = res;
    cachedCcachePathKey = String(config?.build?.ccachePath || '');
    cachedCcacheEnvKey = envKey;
    return res;
  }

  async function getCcacheStats(ccacheExe, ramRoot) {
    if (shutdownSignal?.aborted) {
      throw createAbortError();
    }
    if (typeof getCcacheStatsOverride === 'function') {
      return await getCcacheStatsOverride(ccacheExe, ramRoot);
    }
    if (!ccacheExe || !ramRoot || !fs.existsSync(ccacheExe)) {
      return { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
    }
    const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
    const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
    if (!isSafePathChain(baseRoot, [...baseSegments, 'cache', 'ccache'], { allowMissing: false })) {
      return { available: true, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
    }

    try {
      const { stdout } = await runExe(ccacheExe, ['--print-stats'], {
        timeoutMs: 4000,
        dataDir,
        extraEnv: { CCACHE_DIR: ccacheDir },
        signal: shutdownSignal,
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
    } catch (err) {
      if (err?.name === 'AbortError' || shutdownSignal?.aborted) {
        throw err?.name === 'AbortError' ? err : createAbortError();
      }
      try {
        const { stdout } = await runExe(ccacheExe, ['-s'], {
          timeoutMs: 4000,
          dataDir,
          extraEnv: { CCACHE_DIR: ccacheDir },
          signal: shutdownSignal,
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
      } catch (err2) {
        if (err2?.name === 'AbortError' || shutdownSignal?.aborted) {
          throw err2?.name === 'AbortError' ? err2 : createAbortError();
        }
        return { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
      }
    }
  }

  async function discoverAndScanRamDisk(
    initialConfig,
    ccacheInfo,
    { skipProbe = false, skipBuildsScan = false, skipCcacheStats = false } = {}
  ) {
    const currentScanGen = ++scanGen;

    if (!skipProbe || !cachedSystemProbe) {
      try {
        await detectSystemEnvironment({ signal: shutdownSignal });
      } catch (err) {
        if (err?.name === 'AbortError' || shutdownSignal?.aborted) {
          throw err?.name === 'AbortError' ? err : createAbortError();
        }
        lastProbeError = err;
        if (!cachedSystemProbe && !(typeof scanRamDisk === 'function' && typeof probeSystem !== 'function')) {
          throw err;
        }
      }
    }

    if (typeof scanRamDisk === 'function') {
      const res = await scanRamDisk({
        config: initialConfig,
        ccacheInfo,
        systemProbe: cachedSystemProbe,
        skipProbe,
        skipBuildsScan,
        skipCcacheStats,
      });
      const rawScan = res && typeof res === 'object' && 'scan' in res ? res.scan : res;
      cachedScan = {
        ...createEmptyScan(),
        ...(rawScan && typeof rawScan === 'object' ? rawScan : {}),
        scannedAt: rawScan?.scannedAt || new Date().toISOString(),
      };
      return {
        scan: cachedScan,
        config: (res && typeof res === 'object' && res.config) || initialConfig,
      };
    }

    let config = initialConfig;
    const initialDriveLetter = config.volume.driveLetter;
    let ramRoot = null;
    let driveRoot = null;
    if (initialDriveLetter) {
      driveRoot = `${initialDriveLetter}:\\`;
      try {
        ramRoot = computeRamRoot(initialDriveLetter, config.build.rootSubfolder);
      } catch {
        ramRoot = driveRoot;
      }
    }

    const initialMounted = Boolean(driveRoot && fs.existsSync(driveRoot));
    if (!initialMounted) {
      rebootRequiredWhileMounted = false;
    }
    const initialWritable =
      initialMounted && (fs.existsSync(ramRoot) ? isVolumeWritable(ramRoot) : isVolumeWritable(driveRoot));
    const rebootPending = Boolean(cachedSystemProbe?.aimToolkit?.rebootPending);

    // Reconcile active vs unmounted / reboot_required transitions atomically using latest disk state
    if (
      (config.state === 'active' && !initialMounted) ||
      ((config.state === 'unmounted' ||
        (config.state === 'reboot_required' && !rebootPending && !rebootRequiredWhileMounted)) &&
        initialMounted &&
        initialWritable &&
        !config.pendingJob)
    ) {
      if (shutdownSignal?.aborted) {
        throw createAbortError();
      }
      config = await configStore.updateConfigAtomic((fresh) => {
        if (fresh.pendingJob) return null;
        const freshDl = fresh.volume.driveLetter;
        const freshDriveRoot = freshDl ? `${freshDl}:\\` : null;
        let freshRamRoot = freshDriveRoot;
        if (freshDl) {
          try {
            freshRamRoot = computeRamRoot(freshDl, fresh.build.rootSubfolder);
          } catch {}
        }
        const freshMounted = Boolean(freshDriveRoot && fs.existsSync(freshDriveRoot));
        const freshWritable =
          freshMounted &&
          (fs.existsSync(freshRamRoot) ? isVolumeWritable(freshRamRoot) : isVolumeWritable(freshDriveRoot));

        if (fresh.state === 'active' && !freshMounted) {
          return { ...fresh, state: 'unmounted' };
        }
        if (
          (fresh.state === 'unmounted' ||
            (fresh.state === 'reboot_required' && !rebootPending && !rebootRequiredWhileMounted)) &&
          freshMounted &&
          freshWritable
        ) {
          return { ...fresh, state: 'active', pendingPostRebootMount: null };
        }
        return null;
      });
    }

    const driveLetter = config.volume.driveLetter;
    driveRoot = driveLetter ? `${driveLetter}:\\` : null;
    ramRoot = null;
    if (driveLetter) {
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
    const writable =
      mounted && (ramRoot && fs.existsSync(ramRoot) ? isVolumeWritable(ramRoot) : isVolumeWritable(driveRoot));

    const canAutoLayout = Boolean(config.state === 'active' && !config.pendingJob && mounted && writable);
    const needsAutoLayout = canAutoLayout && hasMissingLayoutDirs(ramRoot);

    if (!canAutoLayout) {
      if (currentScanGen === scanGen) {
        bootMutexHeld = false;
        stopBootMutexWatcher();
      }
    } else if (!skipProbe || needsAutoLayout) {
      if (shutdownSignal?.aborted) {
        throw createAbortError();
      }
      const probe = await probeProvisionerMutexState({ signal: shutdownSignal });
      if (probe?.aborted || shutdownSignal?.aborted) {
        throw createAbortError();
      }
      if (currentScanGen === scanGen) {
        if (probe?.held === true) {
          bootMutexHeld = true;
          ensureBootMutexWatcher(currentScanGen);
        } else {
          bootMutexHeld = false;
          stopBootMutexWatcher();
          if (needsAutoLayout && ramRoot) {
            try {
              ensureRamRootLayout(ramRoot, config.build.ccacheMaxSizeMB);
            } catch {}
          }
        }
      }
    } else if (watcherRunning && currentScanGen === scanGen) {
      activeWatchScanGen = currentScanGen;
    }

    if (!mounted || !ramRoot || !fs.existsSync(ramRoot)) {
      cachedScan = {
        ...createEmptyScan(),
        ramRoot,
        driveRoot,
        mounted,
        writable,
        scannedAt: new Date().toISOString(),
      };
      return { scan: cachedScan, config };
    }

    if (shutdownSignal?.aborted) {
      throw createAbortError();
    }
    const volSpace = getVolumeSpaceStats(driveRoot);
    const { buildLocksByKey, pluginLocksByName, testLocks, hasUnresolvedTestLocks } = await scanLocks(ramRoot, {
      psDir,
      dataDir,
      psWorker,
      resolveProcessStartTimes,
      signal: shutdownSignal,
    });
    const projectsStore = configStore.readProjectsSync();

    const hasWarmMatchingScan = Boolean(
      cachedScan &&
      cachedScan.scannedAt != null &&
      cachedScan.mounted &&
      cachedScan.ramRoot &&
      String(cachedScan.ramRoot).toLowerCase() === String(ramRoot).toLowerCase()
    );

    const subSegs = splitSubPathSegments(config.build.rootSubfolder || '');
    const ramRootSafe = isSafePathChain(driveRoot, subSegs, { allowMissing: false });

    let builds = [];
    let buildsBytes = 0;
    let orphanCount = 0;

    if (skipBuildsScan && hasWarmMatchingScan) {
      builds = (cachedScan.builds || []).map((b) => {
        const locks = buildLocksByKey.get(b.projectKey) || [];
        const hasBuildLock = locks.some((l) => l.kind === 'build');
        const hasShellLock = locks.some((l) => l.kind === 'shell');
        return {
          ...b,
          locks: locks.map((l) => ({
            pid: l.pid,
            startFileTimeUtc: l.startFileTimeUtc,
            kind: l.kind,
            startedAt: l.startedAt,
            command: l.command,
            unverified: Boolean(l.unverified),
          })),
          hasBuildLock,
          hasShellLock,
          locked: locks.length > 0,
        };
      });
      buildsBytes = Number(cachedScan.buildsBytes || 0);
      orphanCount = Number(cachedScan.orphanCount || 0);
    } else {
      const buildsMap = new Map();
      const buildsDir = path.join(ramRoot, 'builds');

      if (ramRootSafe && isSafeNonSymlinkDir(buildsDir)) {
        let lvl1 = [];
        try {
          lvl1 = fs.readdirSync(buildsDir, { withFileTypes: true });
        } catch {}
        for (const d1 of lvl1) {
          if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
          const p1 = path.join(buildsDir, d1.name);
          if (!isSafeNonSymlinkDir(p1)) continue;
          let lvl2 = [];
          try {
            lvl2 = fs.readdirSync(p1, { withFileTypes: true });
          } catch {}
          for (const d2 of lvl2) {
            if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
            const projectKey = `${d1.name}\\${d2.name}`;
            const ramBuildRoot = path.join(p1, d2.name);
            if (!isSafeNonSymlinkDir(ramBuildRoot)) continue;
            const bytes = getDirBytesNoFollow(ramBuildRoot);
            buildsBytes += bytes;

            const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
            const stored = projectsStore.projects[projectKey] || null;
            const sourcePath = meta?.sourcePath || stored?.sourcePath || '';
            const locks = buildLocksByKey.get(projectKey) || [];
            const hasBuildLock = locks.some((l) => l.kind === 'build');
            const hasShellLock = locks.some((l) => l.kind === 'shell');
            const isOrphan = !sourcePath || !fs.existsSync(sourcePath);

            let hasManualGuide = false;
            try {
              const gSt = fs.lstatSync(path.join(ramBuildRoot, 'Manual-Build-Guide.md'));
              hasManualGuide = !gSt.isSymbolicLink() && gSt.isFile();
            } catch {
              hasManualGuide = false;
            }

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
              hasManualGuide,
              locks: locks.map((l) => ({
                pid: l.pid,
                startFileTimeUtc: l.startFileTimeUtc,
                kind: l.kind,
                startedAt: l.startedAt,
                command: l.command,
                unverified: Boolean(l.unverified),
              })),
              hasBuildLock,
              hasShellLock,
              locked: locks.length > 0,
            });
          }
        }
      }

      builds = [...buildsMap.values()].sort((a, b) => {
        if (b.bytes !== a.bytes) return b.bytes - a.bytes;
        return String(b.lastBuildAt || '').localeCompare(String(a.lastBuildAt || ''));
      });
      orphanCount = builds.filter((b) => b.isOrphan).length;
    }

    const cacheDir = path.join(ramRoot, 'cache');
    const cacheSafe = ramRootSafe && isSafeNonSymlinkDir(cacheDir);
    const depsSafe = cacheSafe && isSafeNonSymlinkDir(path.join(cacheDir, 'deps'));
    const ccacheBytes = cacheSafe ? getDirBytesNoFollow(path.join(cacheDir, 'ccache')) : 0;
    const sccacheBytes = cacheSafe ? getDirBytesNoFollow(path.join(cacheDir, 'sccache')) : 0;
    const goBuildBytes = cacheSafe ? getDirBytesNoFollow(path.join(cacheDir, 'go-build')) : 0;
    const pioLibdepsBytes = depsSafe ? getDirBytesNoFollow(path.join(cacheDir, 'deps', 'pio-libdeps')) : 0;
    const sharedTempDir = path.join(ramRoot, 'temp');
    const tempBytes = ramRootSafe && isSafeNonSymlinkDir(sharedTempDir) ? getDirBytesNoFollow(getCrbUserTempDir(ramRoot)) : 0;
    const compilerCacheBytes = ccacheBytes + sccacheBytes + goBuildBytes;
    const cachesBytes = compilerCacheBytes + pioLibdepsBytes + tempBytes;

    const sharedTestsDir = path.join(ramRoot, 'tests');
    const userTestsDir = getCrbUserTestsDir(ramRoot);
    const testsSafe = ramRootSafe && isSafeNonSymlinkDir(sharedTestsDir) && isSafeNonSymlinkDir(userTestsDir);
    const currentUserKey = getCurrentCrbUserKey().toLowerCase();

    const formattedTestLocks = testLocks.map((l) => ({
      pid: l.pid,
      startFileTimeUtc: l.startFileTimeUtc,
      kind: l.kind,
      nonce: l.nonce,
      project: l.project,
      userKey: l.userKey,
      runDir: l.runDir,
      startedAt: l.startedAt,
      pinned: l.kind === 'pin',
      pinnedAt: l.pinnedAt || null,
      running: l.kind !== 'pin',
      unverified: Boolean(l.unverified),
    }));

    const currentUserLocksByRunDir = new Map();
    const matchedLockIndices = new Set();
    formattedTestLocks.forEach((tl, idx) => {
      if (tl.runDir && (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)) {
        const key = String(tl.runDir).toLowerCase();
        if (!currentUserLocksByRunDir.has(key)) currentUserLocksByRunDir.set(key, []);
        currentUserLocksByRunDir.get(key).push({ lock: tl, idx });
      }
    });

    let testsBytes = 0;
    let unlockedTestsBytes = 0;
    const tests = [];
    if (testsSafe) {
      let testEntries = [];
      try {
        testEntries = fs.readdirSync(userTestsDir, { withFileTypes: true });
      } catch {}
      for (const ent of testEntries) {
        if (ent.isSymbolicLink()) continue;
        const full = path.join(userTestsDir, ent.name);
        let st = null;
        try {
          st = fs.lstatSync(full);
        } catch {
          continue;
        }
        if (st.isSymbolicLink()) continue;
        if (ent.isDirectory() && st.isDirectory()) {
          const bytes = getDirBytesNoFollow(full);
          testsBytes += bytes;
          const matchedEntries = currentUserLocksByRunDir.get(ent.name.toLowerCase()) || [];
          const locks = matchedEntries.map((m) => {
            matchedLockIndices.add(m.idx);
            return m.lock;
          });
          const running = locks.some((l) => l.kind !== 'pin');
          const pinned = locks.some((l) => l.kind === 'pin');
          const pinnedAt = locks.find((l) => l.kind === 'pin')?.pinnedAt || null;
          const locked = locks.length > 0;
          if (!hasUnresolvedTestLocks && !locked) {
            unlockedTestsBytes += bytes;
          }
          const retainedMeta = readRetainedMetaSafe(full);
          const prefixMatch = ent.name.match(/^(.*)-\d{8}-\d{6}-[0-9a-f]{6}$/i);
          const parsedProject =
            locks[0]?.project ||
            retainedMeta?.project ||
            (prefixMatch && prefixMatch[1] ? prefixMatch[1] : ent.name);
          const mtimeAt = Number.isFinite(st.mtimeMs)
            ? new Date(st.mtimeMs).toISOString()
            : locks[0]?.startedAt || pinnedAt || null;
          const status = running
            ? 'running'
            : pinned
              ? 'pinned'
              : retainedMeta?.status === 'failed'
                ? 'failed'
                : 'cached';
          const finishedAt = retainedMeta?.finishedAtUtc || mtimeAt || null;
          let retainStartedAt = null;
          let expiresAt = null;
          if (!running && !pinned) {
            if (retainedMeta?.expiresAtUtc) {
              retainStartedAt = retainedMeta.retainStartedAtUtc || finishedAt;
              expiresAt = retainedMeta.expiresAtUtc;
            } else if (Number.isFinite(st.mtimeMs)) {
              retainStartedAt = mtimeAt;
              expiresAt = new Date(st.mtimeMs + 600_000).toISOString();
            }
          }
          tests.push({
            runDir: ent.name,
            project: parsedProject,
            path: full,
            bytes,
            isDirectory: true,
            locked,
            running,
            pinned,
            pinnedAt,
            status,
            exitCode: retainedMeta?.exitCode ?? null,
            finishedAt,
            retainStartedAt,
            expiresAt,
            currentUser: true,
            unverified: locks.some((l) => Boolean(l.unverified)),
            locks,
            mtimeAt,
          });
        } else if (ent.isFile() && st.isFile()) {
          const bytes = st.size;
          testsBytes += bytes;
          if (!hasUnresolvedTestLocks) {
            unlockedTestsBytes += bytes;
          }
          const prefixMatch = ent.name.match(/^(.*)-\d{8}-\d{6}-[0-9a-f]{6}$/i);
          const parsedProject = prefixMatch && prefixMatch[1] ? prefixMatch[1] : ent.name;
          const mtimeAt = Number.isFinite(st.mtimeMs) ? new Date(st.mtimeMs).toISOString() : null;
          tests.push({
            runDir: ent.name,
            project: parsedProject,
            path: full,
            bytes,
            isDirectory: false,
            locked: false,
            running: false,
            pinned: false,
            pinnedAt: null,
            status: 'cached',
            exitCode: null,
            finishedAt: mtimeAt,
            retainStartedAt: null,
            expiresAt: null,
            currentUser: true,
            unverified: false,
            locks: [],
            mtimeAt,
          });
        }
      }
    }

    formattedTestLocks.forEach((tl, idx) => {
      if (matchedLockIndices.has(idx)) return;
      const isPin = Boolean(tl.pinned || tl.kind === 'pin');
      tests.push({
        runDir: tl.runDir || null,
        project: tl.project || 'test',
        path: null,
        bytes: null,
        isDirectory: true,
        locked: true,
        running: !isPin,
        pinned: isPin,
        pinnedAt: tl.pinnedAt || null,
        status: isPin ? 'pinned' : 'running',
        exitCode: null,
        finishedAt: null,
        retainStartedAt: null,
        expiresAt: null,
        currentUser: false,
        unverified: Boolean(tl.unverified),
        locks: [tl],
        mtimeAt: tl.startedAt || tl.pinnedAt || null,
      });
    });

    tests.sort((a, b) => {
      const lockDiff = Number(Boolean(b.locked)) - Number(Boolean(a.locked));
      if (lockDiff !== 0) return lockDiff;
      const aBytes = a.bytes ?? -1;
      const bBytes = b.bytes ?? -1;
      if (bBytes !== aBytes) return bBytes - aBytes;
      return String(b.mtimeAt || '').localeCompare(String(a.mtimeAt || ''));
    });

    const pluginsDir = path.join(ramRoot, 'plugins');
    const plugins = [];
    let pluginsBytes = 0;
    if (ramRootSafe && isSafeNonSymlinkDir(pluginsDir)) {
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
            unverified: Boolean(l.unverified),
          })),
        });
      }
      plugins.sort((a, b) => b.bytes - a.bytes || a.pluginName.localeCompare(b.pluginName));
    }

    let worktreesBytes = 0;
    if (skipBuildsScan && hasWarmMatchingScan && Number.isFinite(Number(cachedScan.worktreesBytes))) {
      worktreesBytes = Number(cachedScan.worktreesBytes || 0);
    } else {
      const canScanWorktrees = subSegs.length === 0 || subSegs[0].toLowerCase() !== 'worktrees';
      const worktreesDir = path.join(driveRoot, 'worktrees');
      if (canScanWorktrees && isSafePathChain(driveRoot, ['worktrees'], { allowMissing: false })) {
        worktreesBytes = getDirBytesNoFollow(worktreesDir);
      }
    }

    const otherBytes = Math.max(
      0,
      volSpace.usedBytes - buildsBytes - cachesBytes - worktreesBytes - pluginsBytes - testsBytes
    );
    let ccacheStats;
    if (!config.build.ccacheEnabled) {
      ccacheStats = { available: false, cacheSizeMB: 0, maxSizeMB: null, hits: 0, misses: 0, totalLookups: 0, hitRate: null };
    } else if (skipCcacheStats && hasWarmMatchingScan && cachedScan.ccacheStats != null) {
      ccacheStats = cachedScan.ccacheStats;
    } else {
      ccacheStats = await getCcacheStats(ccacheInfo?.path, ramRoot);
    }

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
      worktreesBytes,
      compilerCacheBytes,
      pioLibdepsBytes,
      tempBytes,
      testsBytes,
      unlockedTestsBytes,
      pluginsBytes,
      otherBytes,
      builds,
      plugins,
      tests,
      testLocks: formattedTestLocks,
      hasUnresolvedTestLocks,
      orphanCount,
      ccacheStats,
      scannedAt: new Date().toISOString(),
    };
    return { scan: cachedScan, config };
  }

  async function runAdoptionDiscovery(ramRoot) {
    const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
    if (!isSafePathChain(baseRoot, [...baseSegments, 'builds'], { allowMissing: false })) return 0;
    const buildsDir = path.join(ramRoot, 'builds');

    let discovered = 0;
    await configStore.updateProjectsAtomic((store) => {
      let lvl1 = [];
      try {
        lvl1 = fs.readdirSync(buildsDir, { withFileTypes: true });
      } catch {}

      for (const d1 of lvl1) {
        if (!d1.isDirectory() || d1.isSymbolicLink()) continue;
        const p1 = path.join(buildsDir, d1.name);
        if (!isSafeNonSymlinkDir(p1)) continue;
        let lvl2 = [];
        try {
          lvl2 = fs.readdirSync(p1, { withFileTypes: true });
        } catch {}

        for (const d2 of lvl2) {
          if (!d2.isDirectory() || d2.isSymbolicLink()) continue;
          const projectKey = `${d1.name}\\${d2.name}`;
          if (store.projects[projectKey]) continue;

          const ramBuildRoot = path.join(p1, d2.name);
          if (!isSafeNonSymlinkDir(ramBuildRoot)) continue;
          const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
          if (meta && typeof meta === 'object') {
            store.projects[projectKey] = {
              projectKey,
              kind: meta.kind || (d1.name === '_projects' ? 'folder' : 'git-worktree'),
              name: meta.name || d2.name,
              worktreeId: meta.worktreeId ?? (d1.name === '_projects' ? null : d2.name),
              sourcePath: meta.sourcePath || '',
              gitCommonDir: meta.gitCommonDir || '',
              ramRoot,
              historicalRamRoots: [],
              junctionedDirs: [],
              stack: meta.stack || 'Generic',
              lastSeenAt: meta.lastBuildAt || new Date().toISOString(),
            };
            discovered++;
          } else {
            let guessedSource = '';
            const candidateCentral = path.join(
              os.homedir(),
              'Documents',
              'GitHub',
              d1.name,
              '.git',
              'worktrees',
              d2.name,
              'gitdir'
            );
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
              gitCommonDir: '',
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
      return discovered > 0 ? store : null;
    });
    return discovered;
  }

  return {
    detectSystemEnvironment,
    detectCcacheInfo,
    getCcacheStats,
    discoverAndScanRamDisk,
    runAdoptionDiscovery,
    getCachedSystemProbe: () => cachedSystemProbe,
    getLastProbeError: () => lastProbeError,
    getCachedCcacheInfo: () =>
      cachedCcacheInfo && cachedCcacheEnvKey === getCurrentCcacheEnvKey() ? cachedCcacheInfo : null,
    getCachedCcachePathKey: () => cachedCcachePathKey,
    invalidateCcacheCache: () => {
      cachedCcacheInfo = null;
      cachedCcachePathKey = null;
      cachedCcacheEnvKey = null;
    },
    getCachedScan: () => cachedScan,
    getRebootRequiredWhileMounted: () => rebootRequiredWhileMounted,
    setRebootRequiredWhileMounted: (v) => {
      rebootRequiredWhileMounted = Boolean(v);
    },
    isBootMutexHeld: () => bootMutexHeld,
    stopBootMutexWatcher,
  };
}
