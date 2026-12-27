import fs from 'node:fs';
import path from 'node:path';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  getCrbUserTempDir,
  getCrbUserTestsDir,
  getCurrentCrbUserKey,
  syncCcacheConf,
  validatePluginName,
  validateProjectKey,
} from '../config.mjs';
import {
  deleteDirectorySafe,
  emptyDirectoryReparseSafe,
  ensureDirSync,
  readJsonSafe,
  runExe,
} from '../fsSafe.mjs';
import { pruneDeadLocks } from '../locks.mjs';

export function createCleanupActions({
  dataDir,
  psDir,
  resolveProcessStartTimes = null,
  configStore,
  scanner,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  setJobProgress,
  finalizeUiJobSnapshot,
}) {
  async function clearPendingJobFlag() {
    await configStore.updateConfigAtomic((fresh) => ({ ...fresh, pendingJob: null }));
  }

  function rmdirIfEmpty(dirPath) {
    try {
      const st = fs.lstatSync(dirPath);
      if (!st.isSymbolicLink() && st.isDirectory() && fs.readdirSync(dirPath).length === 0) {
        fs.rmdirSync(dirPath);
      }
    } catch {}
  }

  function clearUserTempSubtreeSafe(targetDir, { excludeNames = [], deleteFile = false } = {}) {
    try {
      emptyDirectoryReparseSafe(targetDir, { excludeNames, ensureExists: true, deleteFile });
      return;
    } catch (err) {
      if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
    }
    const excl = new Set(excludeNames.map((n) => n.toLowerCase()));
    let entries = [];
    try {
      entries = fs.readdirSync(targetDir);
    } catch (err) {
      if (err?.code === 'ENOENT' || err?.code === 'EACCES' || err?.code === 'EPERM') return;
      throw err;
    }
    for (const ent of entries) {
      if (excl.has(ent.toLowerCase())) continue;
      try {
        deleteDirectorySafe(path.join(targetDir, ent));
      } catch (err) {
        if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
      }
    }
    try {
      ensureDirSync(targetDir);
    } catch (err) {
      if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
    }
  }

  async function finalizeCleanupJob(action, extraResult = {}) {
    await clearPendingJobFlag();
    setJobProgress({
      action,
      phase: 'finalizing',
      message: 'Refreshing environment state…',
    });
    const snap = await buildStateSnapshot({ refreshScan: true });
    finalizeUiJobSnapshot(snap);
    return { ok: true, ...extraResult, state: snap };
  }

  async function deleteBuild(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    const projectKey = validateProjectKey(rawPayload.projectKey);
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot) {
      throw conflictError('No active RAMDisk configured.');
    }

    const buildsRoot = path.resolve(path.join(ramRoot, 'builds'));
    const ramBuildRoot = path.resolve(path.join(buildsRoot, projectKey));
    const rel = path.relative(buildsRoot, ramBuildRoot);
    const relSegs = rel ? rel.split(/[\\/]/).filter(Boolean) : [];
    if (
      !rel ||
      path.isAbsolute(rel) ||
      relSegs.length !== 2 ||
      /^\.+$/.test(relSegs[0]) ||
      /^\.+$/.test(relSegs[1]) ||
      path.dirname(path.dirname(ramBuildRoot)).toLowerCase() !== buildsRoot.toLowerCase()
    ) {
      throw badRequest('Invalid projectKey path containment.');
    }

    return withPendingJob(
      {
        action: 'DeleteBuild',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'project',
        targetKey: projectKey,
        ramRoot,
        emitProgress: true,
      },
      async () => {
        const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
        const store = configStore.readProjectsSync();
        const stored = store.projects[projectKey] || null;
        const sourcePath = meta?.sourcePath || stored?.sourcePath || '';

        setJobProgress({
          action: 'DeleteBuild',
          phase: 'deleting',
          message: 'Deleting build directory…',
        });
        deleteDirectorySafe(ramBuildRoot);
        rmdirIfEmpty(path.dirname(ramBuildRoot));

        if (sourcePath && fs.existsSync(sourcePath)) {
          setJobProgress({
            action: 'DeleteBuild',
            phase: 'detaching',
            message: 'Detaching project junctions…',
          });
          await runPsProjectJunctionHelper('remove-project-junctions', {
            sourcePath,
            ramRoot,
            historicalRamRoots: stored?.historicalRamRoots || [],
            junctionedDirs: stored?.junctionedDirs || [],
          });
        }

        setJobProgress({
          action: 'DeleteBuild',
          phase: 'updating-registry',
          message: 'Updating project registry…',
        });
        await configStore.removeProjectsKeysSafe([projectKey]);
        return finalizeCleanupJob('DeleteBuild');
      }
    );
  }

  async function deletePluginData(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    const pluginName = validatePluginName(rawPayload.pluginName);
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot) {
      throw conflictError('No active RAMDisk configured.');
    }

    return withPendingJob(
      {
        action: 'DeletePluginData',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'plugin',
        targetKey: pluginName,
        ramRoot,
        emitProgress: true,
      },
      async () => {
        setJobProgress({
          action: 'DeletePluginData',
          phase: 'deleting',
          message: 'Deleting plugin data directory…',
        });
        const pluginDir = path.join(ramRoot, 'plugins', pluginName);
        deleteDirectorySafe(pluginDir);
        return finalizeCleanupJob('DeletePluginData');
      }
    );
  }

  async function clearCaches() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'ClearCaches',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'builds',
        ramRoot,
        emitProgress: true,
      },
      async ({ prevCfg }) => {
        setJobProgress({
          action: 'ClearCaches',
          phase: 'clearing',
          message: 'Clearing compiler & temp caches…',
        });
        const ccacheInfo = await scanner.detectCcacheInfo(prevCfg);
        const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
        let ccacheStat = null;
        try {
          ccacheStat = fs.lstatSync(ccacheDir);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (!ccacheStat?.isSymbolicLink() && ccacheInfo.installed && ccacheInfo.path) {
          try {
            await runExe(ccacheInfo.path, ['-C'], {
              timeoutMs: 10000,
              dataDir,
              extraEnv: { CCACHE_DIR: ccacheDir },
            });
          } catch {}
        } else {
          emptyDirectoryReparseSafe(ccacheDir, { excludeNames: ['ccache.conf'] });
        }
        syncCcacheConf(ramRoot, prevCfg.build.ccacheMaxSizeMB);

        for (const sub of ['cache\\sccache', 'cache\\go-build']) {
          emptyDirectoryReparseSafe(path.join(ramRoot, sub));
        }

        // Empty current user's temp\<userKey>\* children while preserving temp\<userKey>\ and ccache\
        const userTempDir = getCrbUserTempDir(ramRoot);
        clearUserTempSubtreeSafe(userTempDir, { excludeNames: ['ccache'] });
        clearUserTempSubtreeSafe(path.join(userTempDir, 'ccache'), { deleteFile: true });

        // Prune dead test locks and unlocked test run directories under tests\<userKey>\ (never creating missing tests\<userKey>)
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        if (fs.existsSync(userTestsDir)) {
          const { testLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, {
            scope: 'tests',
            psDir,
            dataDir,
            resolveProcessStartTimes,
          });
          if (!hasUnresolvedTestLocks) {
            const currentUserKey = getCurrentCrbUserKey().toLowerCase();
            const lockedRunDirs = new Set();
            for (const tl of testLocks) {
              if (tl.runDir && (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)) {
                lockedRunDirs.add(String(tl.runDir).toLowerCase());
              }
            }
            try {
              const stTests = fs.lstatSync(userTestsDir);
              if (!stTests.isSymbolicLink() && stTests.isDirectory()) {
                const entries = fs.readdirSync(userTestsDir, { withFileTypes: true });
                for (const ent of entries) {
                  if (ent.isSymbolicLink() || !ent.isDirectory()) continue;
                  if (lockedRunDirs.has(ent.name.toLowerCase())) continue;
                  try {
                    deleteDirectorySafe(path.join(userTestsDir, ent.name));
                  } catch (err) {
                    if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
                  }
                }
              }
            } catch (err) {
              if (err?.code !== 'ENOENT' && err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
            }
          }
        }

        return finalizeCleanupJob('ClearCaches');
      }
    );
  }

  async function clearPooledDeps() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'ClearPooledDeps',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'builds',
        ramRoot,
        emitProgress: true,
      },
      async () => {
        setJobProgress({
          action: 'ClearPooledDeps',
          phase: 'clearing',
          message: 'Clearing pooled PlatformIO dependencies…',
        });
        const poolDir = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps');
        emptyDirectoryReparseSafe(poolDir);
        if (fs.existsSync(path.join(ramRoot, 'builds'))) {
          setJobProgress({
            action: 'ClearPooledDeps',
            phase: 'cleaning-libdeps',
            message: 'Cleaning dangling libdeps junctions…',
          });
        }
        await runPsProjectJunctionHelper('clean-dangling-libdeps', { ramRoot });
        return finalizeCleanupJob('ClearPooledDeps');
      }
    );
  }

  async function pruneOrphans() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'PruneOrphans',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'orphans',
        ramRoot,
        emitProgress: true,
      },
      async ({ prevCfg }) => {
        setJobProgress({
          action: 'PruneOrphans',
          phase: 'scanning',
          message: 'Scanning orphaned build directories…',
        });
        const { scan } = await scanner.discoverAndScanRamDisk(prevCfg, await scanner.detectCcacheInfo(prevCfg), {
          skipProbe: true,
        });
        const lockedOrphans = scan.builds.filter((b) => b.isOrphan && b.locked);
        if (lockedOrphans.length > 0) {
          throw conflictError(
            `Orphan '${lockedOrphans[0].projectKey}' is locked by PID ${lockedOrphans[0].locks[0].pid}.`
          );
        }

        const orphans = scan.builds.filter((b) => b.isOrphan);
        if (orphans.length > 0) {
          setJobProgress({
            action: 'PruneOrphans',
            phase: 'pruning',
            message: 'Removing orphaned build directories…',
          });
        }
        let pruned = 0;
        const orphanKeys = [];
        for (const b of orphans) {
          if (deleteDirectorySafe(b.ramBuildRoot)) {
            pruned++;
          }
          rmdirIfEmpty(path.dirname(b.ramBuildRoot));
          orphanKeys.push(b.projectKey);
        }
        setJobProgress({
          action: 'PruneOrphans',
          phase: 'updating-registry',
          message: 'Updating project registry…',
        });
        await configStore.removeProjectsKeysSafe(orphanKeys, { pruneMissingSources: true });
        return finalizeCleanupJob('PruneOrphans', { pruned });
      }
    );
  }

  return {
    deleteBuild,
    deletePluginData,
    clearCaches,
    clearPooledDeps,
    pruneOrphans,
  };
}
