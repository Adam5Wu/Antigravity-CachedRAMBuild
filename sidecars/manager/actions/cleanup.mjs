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
  assertSafeAncestorChain,
  deleteDirectorySafe,
  emptyDirectoryReparseSafe,
  ensureDirSync,
  isSafeNonSymlinkDir,
  isSafePathChain,
  readJsonSafe,
  runExe,
  splitSubPathSegments,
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

  function getRamRootLocation(cfg) {
    const drive = cfg?.volume?.driveLetter ? String(cfg.volume.driveLetter).trim().toUpperCase() : '';
    if (!drive) return null;
    const rootSubfolder = cfg?.build?.rootSubfolder || '';
    return {
      driveRoot: `${drive}:\\`,
      subSegs: splitSubPathSegments(rootSubfolder),
      ramRoot: computeRamRoot(drive, rootSubfolder),
    };
  }

  function clearUserTempSubtreeSafe(
    targetDir,
    { excludeNames = [], deleteFile = false, ancestorBaseRoot = null, ancestorRelSegments = null } = {}
  ) {
    if (
      ancestorBaseRoot &&
      ancestorRelSegments &&
      !isSafePathChain(ancestorBaseRoot, ancestorRelSegments, { allowMissing: true })
    ) {
      return;
    }
    if (!isSafeNonSymlinkDir(path.dirname(targetDir), { allowMissing: true })) {
      return;
    }
    try {
      const st = fs.lstatSync(targetDir);
      if (st.isSymbolicLink()) return;
      if (!st.isDirectory() && !deleteFile) return;
    } catch (err) {
      if (err?.code !== 'ENOENT') return;
    }
    try {
      emptyDirectoryReparseSafe(targetDir, { excludeNames, ensureExists: true, deleteFile });
      return;
    } catch (err) {
      if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
    }
    if (
      ancestorBaseRoot &&
      ancestorRelSegments &&
      !isSafePathChain(ancestorBaseRoot, ancestorRelSegments, { allowMissing: false })
    ) {
      return;
    }
    if (!isSafeNonSymlinkDir(targetDir)) return;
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
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('No active RAMDisk configured.');
    }
    const { ramRoot } = loc;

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

    const ancestorSegs = [...loc.subSegs, 'builds', relSegs[0]];
    assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });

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
        assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });
        const meta = isSafeNonSymlinkDir(ramBuildRoot)
          ? readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null)
          : null;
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
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('No active RAMDisk configured.');
    }
    const { ramRoot } = loc;
    const ancestorSegs = [...loc.subSegs, 'plugins'];
    assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });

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
        assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });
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

  async function deleteTestRun(rawPayload = {}) {
    if (typeof rawPayload?.runDir !== 'string' || !rawPayload.runDir.trim()) {
      throw badRequest('Invalid runDir.');
    }
    const runDir = rawPayload.runDir.trim();
    if (
      /[\x00-\x1f<>:"/\\|?*]/.test(runDir) ||
      /^\.+$/.test(runDir) ||
      runDir.endsWith('.')
    ) {
      throw badRequest(`Invalid runDir '${rawPayload.runDir}'.`);
    }

    const cfg = configStore.readConfigSync();
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('No active RAMDisk configured.');
    }
    const { ramRoot } = loc;
    const userKey = getCurrentCrbUserKey();
    const userTestsDir = getCrbUserTestsDir(ramRoot);
    const targetPath = path.join(userTestsDir, runDir);
    if (path.dirname(path.resolve(targetPath)).toLowerCase() !== path.resolve(userTestsDir).toLowerCase()) {
      throw badRequest('Invalid runDir path containment.');
    }

    const ancestorSegs = [...loc.subSegs, 'tests', userKey];
    assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });

    return withPendingJob(
      {
        action: 'DeleteTestRun',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'test-run',
        targetKey: runDir,
        ramRoot,
        emitProgress: true,
      },
      async () => {
        const { testLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, {
          scope: 'tests',
          psDir,
          dataDir,
          resolveProcessStartTimes,
        });
        if (hasUnresolvedTestLocks) {
          throw conflictError('Cannot delete test run while unresolved test locks exist.');
        }
        const currentUserKey = userKey.toLowerCase();
        const matchingLock = testLocks.find(
          (tl) =>
            tl.runDir &&
            String(tl.runDir).toLowerCase() === runDir.toLowerCase() &&
            (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)
        );
        if (matchingLock) {
          throw conflictError(
            `Cannot delete test run '${runDir}': locked by active test process (PID ${matchingLock.pid}).`
          );
        }

        assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });

        let st = null;
        try {
          st = fs.lstatSync(targetPath);
        } catch (err) {
          if (err?.code === 'ENOENT') {
            return finalizeCleanupJob('DeleteTestRun');
          }
          throw err;
        }
        if (st.isSymbolicLink()) {
          throw conflictError(`Refusing to delete symbolic link or reparse point at '${targetPath}'.`);
        }
        if (!st.isDirectory() && !st.isFile()) {
          throw conflictError(`Refusing to delete unsupported entry at '${targetPath}'.`);
        }
        if (Date.now() - st.mtimeMs < 10000) {
          throw conflictError(`Test run '${runDir}' was modified less than 10 seconds ago; wait before deleting.`);
        }

        setJobProgress({
          action: 'DeleteTestRun',
          phase: 'deleting',
          message: `Deleting test run '${runDir}'…`,
        });
        deleteDirectorySafe(targetPath);
        return finalizeCleanupJob('DeleteTestRun');
      }
    );
  }

  async function clearCaches() {
    const cfg = configStore.readConfigSync();
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('RAMDisk is not mounted.');
    }
    assertSafeAncestorChain(loc.driveRoot, loc.subSegs, { allowMissing: true });
    const { ramRoot } = loc;
    if (!fs.existsSync(ramRoot)) {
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
        assertSafeAncestorChain(loc.driveRoot, loc.subSegs, { allowMissing: false });
        setJobProgress({
          action: 'ClearCaches',
          phase: 'clearing',
          message: 'Clearing compiler & temp caches…',
        });
        const ccacheInfo = await scanner.detectCcacheInfo(prevCfg);
        const cacheParentDir = path.join(ramRoot, 'cache');
        const cacheParentSafe = isSafePathChain(loc.driveRoot, [...loc.subSegs, 'cache'], { allowMissing: true });
        if (cacheParentSafe) {
          const ccacheDir = path.join(cacheParentDir, 'ccache');
          if (isSafeNonSymlinkDir(ccacheDir, { allowMissing: true })) {
            let ccacheCleared = false;
            if (ccacheInfo.installed && ccacheInfo.path) {
              try {
                await runExe(ccacheInfo.path, ['-C'], {
                  timeoutMs: 10000,
                  dataDir,
                  extraEnv: { CCACHE_DIR: ccacheDir },
                });
                ccacheCleared = true;
              } catch {}
            }
            if (!ccacheCleared) {
              emptyDirectoryReparseSafe(ccacheDir, { excludeNames: ['ccache.conf'] });
            }
            syncCcacheConf(ramRoot, prevCfg.build.ccacheMaxSizeMB);
          }

          for (const sub of ['sccache', 'go-build']) {
            const subDir = path.join(cacheParentDir, sub);
            if (isSafeNonSymlinkDir(subDir, { allowMissing: true })) {
              emptyDirectoryReparseSafe(subDir);
            }
          }
        }

        // Empty current user's temp\<userKey>\* children while preserving temp\<userKey>\ and ccache\
        const userKey = getCurrentCrbUserKey();
        const userTempDir = getCrbUserTempDir(ramRoot);
        const tempAncestorSegs = [...loc.subSegs, 'temp', userKey];
        if (isSafePathChain(loc.driveRoot, tempAncestorSegs, { allowMissing: true })) {
          clearUserTempSubtreeSafe(userTempDir, {
            excludeNames: ['ccache'],
            ancestorBaseRoot: loc.driveRoot,
            ancestorRelSegments: tempAncestorSegs,
          });
          clearUserTempSubtreeSafe(path.join(userTempDir, 'ccache'), {
            deleteFile: true,
            ancestorBaseRoot: loc.driveRoot,
            ancestorRelSegments: tempAncestorSegs,
          });
        }

        // Snapshot tests\<userKey>\ BEFORE pruning locks, then prune dead locks, then delete unlocked entries older than 10 s
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testsAncestorSegs = [...loc.subSegs, 'tests', userKey];
        if (isSafePathChain(loc.driveRoot, testsAncestorSegs, { allowMissing: false })) {
          const candidates = [];
          try {
            const entries = fs.readdirSync(userTestsDir, { withFileTypes: true });
            for (const ent of entries) {
              if (ent.isSymbolicLink()) continue;
              const full = path.join(userTestsDir, ent.name);
              try {
                const st = fs.lstatSync(full);
                if (st.isSymbolicLink()) continue;
                if (st.isDirectory() || st.isFile()) {
                  candidates.push({
                    name: ent.name,
                    fullPath: full,
                    isDirectory: st.isDirectory(),
                    isFile: st.isFile(),
                    mtimeMs: st.mtimeMs,
                  });
                }
              } catch {}
            }
          } catch (err) {
            if (err?.code !== 'ENOENT' && err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
          }

          const { testLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, {
            scope: 'tests',
            psDir,
            dataDir,
            resolveProcessStartTimes,
          });
          if (!hasUnresolvedTestLocks && isSafePathChain(loc.driveRoot, testsAncestorSegs, { allowMissing: false })) {
            const currentUserKey = userKey.toLowerCase();
            const lockedRunDirs = new Set();
            for (const tl of testLocks) {
              if (tl.runDir && (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)) {
                lockedRunDirs.add(String(tl.runDir).toLowerCase());
              }
            }
            const cutoffMs = Date.now() - 10000;
            for (const cand of candidates) {
              if (cand.isDirectory && lockedRunDirs.has(cand.name.toLowerCase())) continue;
              if (cand.mtimeMs >= cutoffMs) continue;
              try {
                deleteDirectorySafe(cand.fullPath);
              } catch (err) {
                if (err?.code !== 'EACCES' && err?.code !== 'EPERM') throw err;
              }
            }
          }
        }

        return finalizeCleanupJob('ClearCaches');
      }
    );
  }

  async function clearPooledDeps() {
    const cfg = configStore.readConfigSync();
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('RAMDisk is not mounted.');
    }
    assertSafeAncestorChain(loc.driveRoot, loc.subSegs, { allowMissing: true });
    const { ramRoot } = loc;
    if (!fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }
    const poolAncestorSegs = [...loc.subSegs, 'cache', 'deps', 'pio-libdeps'];
    const buildsAncestorSegs = [...loc.subSegs, 'builds'];
    assertSafeAncestorChain(loc.driveRoot, poolAncestorSegs, { allowMissing: true });

    return withPendingJob(
      {
        action: 'ClearPooledDeps',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'builds',
        ramRoot,
        emitProgress: true,
      },
      async () => {
        assertSafeAncestorChain(loc.driveRoot, poolAncestorSegs, { allowMissing: true });
        setJobProgress({
          action: 'ClearPooledDeps',
          phase: 'clearing',
          message: 'Clearing pooled PlatformIO dependencies…',
        });
        const poolDir = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps');
        emptyDirectoryReparseSafe(poolDir);
        assertSafeAncestorChain(loc.driveRoot, buildsAncestorSegs, { allowMissing: true });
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
    const loc = getRamRootLocation(cfg);
    if (!loc) {
      throw conflictError('RAMDisk is not mounted.');
    }
    assertSafeAncestorChain(loc.driveRoot, loc.subSegs, { allowMissing: true });
    const { ramRoot } = loc;
    if (!fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }
    const buildsAncestorSegs = [...loc.subSegs, 'builds'];
    assertSafeAncestorChain(loc.driveRoot, buildsAncestorSegs, { allowMissing: true });

    return withPendingJob(
      {
        action: 'PruneOrphans',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'orphans',
        ramRoot,
        emitProgress: true,
      },
      async ({ prevCfg }) => {
        assertSafeAncestorChain(loc.driveRoot, buildsAncestorSegs, { allowMissing: true });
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
          const relFromRam = path.win32.relative(path.win32.resolve(ramRoot), path.win32.resolve(b.ramBuildRoot));
          if (!relFromRam || path.win32.isAbsolute(relFromRam) || relFromRam.startsWith('..')) {
            throw conflictError(`Refusing to delete orphan outside RAMDisk root: '${b.ramBuildRoot}'.`);
          }
          const relSegs = splitSubPathSegments(relFromRam);
          if (relSegs.length > 1) {
            assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, ...relSegs.slice(0, -1)], { allowMissing: true });
          }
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
    deleteTestRun,
    clearCaches,
    clearPooledDeps,
    pruneOrphans,
  };
}
