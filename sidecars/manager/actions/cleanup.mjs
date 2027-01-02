import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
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
  deleteDirectorySafeSync,
  emptyDirectoryReparseSafeSync,
} from '../../../shared/js/fsSafeDelete.mjs';
import {
  assertSafeAncestorChain,
  checkSafePathChain,
  ensureDirSync,
  isSafeNonSymlinkDir,
  isSafePathChain,
  readJsonSafe,
  readRetainedMetaSafe,
  runExe,
  splitSubPathSegments,
  validateTestRunDir,
  writeAtomicUtf8Async,
} from '../fsSafe.mjs';
import { pruneDeadLocks } from '../locks.mjs';

export function createCleanupActions({
  dataDir,
  psDir,
  psWorker = null,
  resolveProcessStartTimes = null,
  configStore,
  scanner,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  setJobProgress,
  finalizeUiJobSnapshot,
  bumpSeq,
  runSerializedInternal = async (fn) => fn(),
  shutdownSignal = null,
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
      emptyDirectoryReparseSafeSync(targetDir, { excludeNames, ensureExists: true, deleteFile });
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
        deleteDirectorySafeSync(path.join(targetDir, ent));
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

  async function finalizeCleanupJob(
    action,
    extraResult = {},
    { skipBuildsScan = false, skipCcacheStats = false } = {}
  ) {
    await clearPendingJobFlag();
    setJobProgress({
      action,
      phase: 'finalizing',
      message: 'Refreshing environment state…',
    });
    const snap = await buildStateSnapshot({
      refreshScan: true,
      allowNetwork: false,
      skipBuildsScan,
      skipCcacheStats,
    });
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
        deleteDirectorySafeSync(ramBuildRoot);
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
        deleteDirectorySafeSync(pluginDir);
        return finalizeCleanupJob('DeletePluginData');
      }
    );
  }

  function computePinLockPath(ramRoot, userKey, runDir) {
    const hash8 = crypto
      .createHash('sha256')
      .update(String(runDir).toLowerCase(), 'utf8')
      .digest('hex')
      .slice(0, 8);
    return path.join(ramRoot, 'tests', '.locks', `pin-${userKey}-${hash8}.json`);
  }

  async function deleteTestRun(rawPayload = {}) {
    const runDir = validateTestRunDir(rawPayload?.runDir);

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
          psWorker,
          resolveProcessStartTimes,
        });
        if (hasUnresolvedTestLocks) {
          throw conflictError('Cannot delete test run while unresolved test locks exist.');
        }
        const currentUserKey = userKey.toLowerCase();
        const matchingLocks = testLocks.filter(
          (tl) =>
            tl.runDir &&
            String(tl.runDir).toLowerCase() === runDir.toLowerCase() &&
            (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)
        );
        const blockingPidLock = matchingLocks.find((tl) => tl.kind !== 'pin');
        if (blockingPidLock) {
          throw conflictError(
            `Cannot delete test run '${runDir}': locked by active test process (PID ${blockingPidLock.pid}).`
          );
        }
        const ownPinLocks = matchingLocks.filter((tl) => tl.kind === 'pin');

        assertSafeAncestorChain(loc.driveRoot, ancestorSegs, { allowMissing: true });

        let st = null;
        try {
          st = fs.lstatSync(targetPath);
        } catch (err) {
          if (err?.code === 'ENOENT') {
            for (const pl of ownPinLocks) {
              try {
                fs.rmSync(pl.filePath, { force: true });
              } catch {}
            }
            return finalizeCleanupJob('DeleteTestRun', {}, { skipBuildsScan: true, skipCcacheStats: true });
          }
          throw err;
        }
        if (st.isSymbolicLink()) {
          throw conflictError(`Refusing to delete symbolic link or reparse point at '${targetPath}'.`);
        }
        if (!st.isDirectory() && !st.isFile()) {
          throw conflictError(`Refusing to delete unsupported entry at '${targetPath}'.`);
        }
        const retainedMeta = st.isDirectory() ? readRetainedMetaSafe(targetPath) : null;
        const bypassMtimeGuard = Boolean(retainedMeta) || ownPinLocks.length > 0;
        if (!bypassMtimeGuard && Date.now() - st.mtimeMs < 10000) {
          throw conflictError(`Test run '${runDir}' was modified less than 10 seconds ago; wait before deleting.`);
        }

        setJobProgress({
          action: 'DeleteTestRun',
          phase: 'deleting',
          message: `Deleting test run '${runDir}'…`,
        });
        deleteDirectorySafeSync(targetPath);
        for (const pl of ownPinLocks) {
          try {
            fs.rmSync(pl.filePath, { force: true });
          } catch {}
        }
        return finalizeCleanupJob('DeleteTestRun', {}, { skipBuildsScan: true, skipCcacheStats: true });
      }
    );
  }

  async function pinTestRun(rawPayload = {}) {
    const runDir = validateTestRunDir(rawPayload?.runDir);
    const cfg = configStore.readConfigSync();
    if (cfg.state !== 'active' || cfg.pendingJob != null) {
      throw conflictError(
        cfg.pendingJob
          ? `Cannot pin test run while '${cfg.pendingJob.action || 'job'}' is in progress.`
          : 'RAMDisk must be active to pin a test run.'
      );
    }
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

    const userTestsCheck = checkSafePathChain(loc.driveRoot, [...loc.subSegs, 'tests', userKey], {
      allowMissing: false,
    });
    if (!userTestsCheck.ok) {
      if (userTestsCheck.reason === 'missing') {
        const err = new Error(`Test run '${runDir}' not found.`);
        err.httpStatus = 404;
        throw err;
      }
      assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, 'tests', userKey], { allowMissing: false });
    }
    assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, 'tests', '.locks'], { allowMissing: true });

    let st;
    try {
      st = fs.lstatSync(targetPath);
    } catch (err) {
      if (err?.code === 'ENOENT') {
        const notFound = new Error(`Test run '${runDir}' not found.`);
        notFound.httpStatus = 404;
        throw notFound;
      }
      throw err;
    }
    if (st.isSymbolicLink() || !st.isDirectory()) {
      throw conflictError(`Refusing to pin non-directory or reparse point '${runDir}'.`);
    }

    const { testLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, {
      scope: 'tests',
      psDir,
      dataDir,
      psWorker,
      resolveProcessStartTimes,
    });
    if (hasUnresolvedTestLocks) {
      throw conflictError('Cannot pin test run while unresolved test locks exist.');
    }

    const currentUserKey = userKey.toLowerCase();
    const blockingPidLock = testLocks.find(
      (tl) =>
        tl.kind !== 'pin' &&
        tl.runDir &&
        String(tl.runDir).toLowerCase() === runDir.toLowerCase() &&
        (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)
    );
    if (blockingPidLock) {
      throw conflictError(
        `Cannot pin test run '${runDir}': locked by active test process (PID ${blockingPidLock.pid}).`
      );
    }

    // Re-verify non-symlink directory and locks dir before writing
    try {
      const st2 = fs.lstatSync(targetPath);
      if (st2.isSymbolicLink() || !st2.isDirectory()) {
        throw conflictError(`Refusing to pin non-directory or reparse point '${runDir}'.`);
      }
    } catch (err) {
      if (err?.code === 'ENOENT') {
        const notFound = new Error(`Test run '${runDir}' not found.`);
        notFound.httpStatus = 404;
        throw notFound;
      }
      throw err;
    }
    assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, 'tests', '.locks'], { allowMissing: true });
    const locksDir = path.join(ramRoot, 'tests', '.locks');
    ensureDirSync(locksDir);
    if (!isSafeNonSymlinkDir(locksDir)) {
      throw conflictError(`Refusing to write pin lock into unsafe locks directory '${locksDir}'.`);
    }

    const retainedMeta = readRetainedMetaSafe(targetPath);
    const prefixMatch = runDir.match(/^(.*)-\d{8}-\d{6}-[0-9a-f]{6}$/i);
    const project = retainedMeta?.project || (prefixMatch && prefixMatch[1] ? prefixMatch[1] : runDir);
    const pinLockPath = computePinLockPath(ramRoot, userKey, runDir);
    const pinPayload = {
      schemaVersion: 1,
      kind: 'pin',
      userKey,
      runDir,
      project,
      pinnedAt: new Date().toISOString(),
    };
    await writeAtomicUtf8Async(pinLockPath, JSON.stringify(pinPayload, null, 2) + '\n');

    const snap = await buildStateSnapshot({
      refreshScan: true,
      allowNetwork: false,
      skipBuildsScan: true,
      skipCcacheStats: true,
    });
    if (snap && typeof snap === 'object') {
      snap.seq = bumpSeq();
    } else {
      bumpSeq();
    }
    return { ok: true, state: snap };
  }

  async function unpinTestRun(rawPayload = {}) {
    const runDir = validateTestRunDir(rawPayload?.runDir);
    const cfg = configStore.readConfigSync();
    if (cfg.state !== 'active' || cfg.pendingJob != null) {
      throw conflictError(
        cfg.pendingJob
          ? `Cannot unpin test run while '${cfg.pendingJob.action || 'job'}' is in progress.`
          : 'RAMDisk must be active to unpin a test run.'
      );
    }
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

    assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, 'tests', userKey], { allowMissing: true });
    assertSafeAncestorChain(loc.driveRoot, [...loc.subSegs, 'tests', '.locks'], { allowMissing: true });

    const pinLockPath = computePinLockPath(ramRoot, userKey, runDir);
    try {
      fs.rmSync(pinLockPath, { force: true });
    } catch {}

    let st = null;
    try {
      st = fs.lstatSync(targetPath);
    } catch (err) {
      if (err?.code !== 'ENOENT') throw err;
    }

    if (st && !st.isSymbolicLink() && st.isDirectory()) {
      const now = new Date();
      const retained = readRetainedMetaSafe(targetPath);
      if (retained) {
        const metaPath = path.join(targetPath, '.crb-retained.json');
        let metaSafe = false;
        try {
          const mst = fs.lstatSync(metaPath);
          metaSafe = !mst.isSymbolicLink() && mst.isFile();
        } catch {}
        if (metaSafe) {
          const updatedMeta = {
            schemaVersion: 1,
            status: 'failed',
            ...(retained.project ? { project: retained.project } : {}),
            ...(retained.exitCode !== null ? { exitCode: retained.exitCode } : {}),
            finishedAtUtc: retained.finishedAtUtc,
            retainStartedAtUtc: now.toISOString(),
            expiresAtUtc: new Date(now.getTime() + 600_000).toISOString(),
          };
          await writeAtomicUtf8Async(metaPath, JSON.stringify(updatedMeta) + '\n');
        }
      }
      try {
        fs.utimesSync(targetPath, now, now);
      } catch {}
    }

    const snap = await buildStateSnapshot({
      refreshScan: true,
      allowNetwork: false,
      skipBuildsScan: true,
      skipCcacheStats: true,
    });
    if (snap && typeof snap === 'object') {
      snap.seq = bumpSeq();
    } else {
      bumpSeq();
    }
    return { ok: true, state: snap };
  }

  async function sweepExpiredTestRuns() {
    if (shutdownSignal?.aborted) {
      return { ok: true, skipped: true };
    }
    return runSerializedInternal(async () => {
      if (shutdownSignal?.aborted) {
        return { ok: true, skipped: true };
      }
      const cfg = configStore.readConfigSync();
      if (cfg.state !== 'active' || cfg.pendingJob != null) {
        return { ok: true, skipped: true };
      }
      const loc = getRamRootLocation(cfg);
      if (!loc) {
        return { ok: true, skipped: true };
      }
      const { ramRoot } = loc;
      const userKey = getCurrentCrbUserKey();
      const userTestsDir = getCrbUserTestsDir(ramRoot);
      const chainCheck = checkSafePathChain(loc.driveRoot, [...loc.subSegs, 'tests', userKey], {
        allowMissing: false,
      });
      if (!chainCheck.ok) {
        if (chainCheck.reason === 'missing') {
          return { ok: true, removed: 0, retainedExpired: false };
        }
        return { ok: true, removed: 0, retainedExpired: true };
      }

      const candidates = [];
      try {
        const entries = fs.readdirSync(userTestsDir, { withFileTypes: true });
        for (const ent of entries) {
          if (ent.isSymbolicLink()) continue;
          const full = path.join(userTestsDir, ent.name);
          try {
            const st = fs.lstatSync(full);
            if (!st.isSymbolicLink() && st.isDirectory()) {
              candidates.push({ name: ent.name, fullPath: full, mtimeMs: st.mtimeMs });
            }
          } catch {}
        }
      } catch (err) {
        if (err?.code === 'ENOENT') {
          return { ok: true, removed: 0, retainedExpired: false };
        }
        return { ok: true, removed: 0, retainedExpired: true };
      }

      const { testLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, {
        scope: 'tests',
        psDir,
        dataDir,
        psWorker,
        resolveProcessStartTimes,
        signal: shutdownSignal,
      });
      if (shutdownSignal?.aborted) {
        return { ok: true, skipped: true };
      }
      if (hasUnresolvedTestLocks) {
        const snap = await buildStateSnapshot({
          refreshScan: true,
          allowNetwork: false,
          skipBuildsScan: true,
          skipCcacheStats: true,
        });
        if (snap && typeof snap === 'object') snap.seq = bumpSeq();
        else bumpSeq();
        return { ok: true, removed: 0, retainedExpired: true, state: snap };
      }

      const currentUserKey = userKey.toLowerCase();
      const lockedRunDirs = new Set();
      for (const tl of testLocks) {
        if (tl.runDir && (!tl.userKey || String(tl.userKey).toLowerCase() === currentUserKey)) {
          lockedRunDirs.add(String(tl.runDir).toLowerCase());
        }
      }

      const nowMs = Date.now();
      let removed = 0;
      let retainedExpired = false;
      for (const cand of candidates) {
        if (lockedRunDirs.has(cand.name.toLowerCase())) continue;
        const meta = readRetainedMetaSafe(cand.fullPath);
        const isExpired = meta
          ? nowMs >= meta.expiresMs
          : nowMs - cand.mtimeMs >= 600_000 && nowMs - cand.mtimeMs >= 10_000;
        if (!isExpired) continue;

        if (!isSafePathChain(loc.driveRoot, [...loc.subSegs, 'tests', userKey], { allowMissing: false })) {
          retainedExpired = true;
          break;
        }
        try {
          if (deleteDirectorySafeSync(cand.fullPath)) {
            removed++;
          }
        } catch (err) {
          if (
            err?.code === 'EBUSY' ||
            err?.code === 'EACCES' ||
            err?.code === 'EPERM' ||
            err?.code === 'ENOTEMPTY'
          ) {
            retainedExpired = true;
          } else {
            retainedExpired = true;
          }
        }
      }

      const snap = await buildStateSnapshot({
        refreshScan: true,
        allowNetwork: false,
        skipBuildsScan: true,
        skipCcacheStats: true,
      });
      if (snap && typeof snap === 'object') snap.seq = bumpSeq();
      else bumpSeq();
      return { ok: true, removed, retainedExpired, state: snap };
    });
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
        const ccachePathKey = String(prevCfg?.build?.ccachePath || '');
        const cachedCcache =
          scanner.getCachedCcacheInfo?.() &&
          scanner.getCachedCcachePathKey?.() === ccachePathKey
            ? scanner.getCachedCcacheInfo()
            : null;
        const ccacheInfo = cachedCcache || (await scanner.detectCcacheInfo(prevCfg));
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
              emptyDirectoryReparseSafeSync(ccacheDir, { excludeNames: ['ccache.conf'] });
            }
            syncCcacheConf(ramRoot, prevCfg.build.ccacheMaxSizeMB);
          }

          for (const sub of ['sccache', 'go-build']) {
            const subDir = path.join(cacheParentDir, sub);
            if (isSafeNonSymlinkDir(subDir, { allowMissing: true })) {
              emptyDirectoryReparseSafeSync(subDir);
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
            psWorker,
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
              const hasValidRetainedMeta = cand.isDirectory && readRetainedMetaSafe(cand.fullPath) !== null;
              if (!hasValidRetainedMeta && cand.mtimeMs >= cutoffMs) continue;
              try {
                deleteDirectorySafeSync(cand.fullPath);
              } catch (err) {
                if (err?.code !== 'EACCES' && err?.code !== 'EPERM' && err?.code !== 'EBUSY') throw err;
              }
            }
          }
        }

        return finalizeCleanupJob('ClearCaches', {}, { skipBuildsScan: true });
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
        emptyDirectoryReparseSafeSync(poolDir);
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
        const ccachePathKey = String(prevCfg?.build?.ccachePath || '');
        const cachedCcache =
          scanner.getCachedCcacheInfo?.() &&
          scanner.getCachedCcachePathKey?.() === ccachePathKey
            ? scanner.getCachedCcacheInfo()
            : null;
        const ccacheInfo = cachedCcache || (await scanner.detectCcacheInfo(prevCfg));
        const { scan } = await scanner.discoverAndScanRamDisk(prevCfg, ccacheInfo, {
          skipProbe: true,
          skipCcacheStats: true,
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
          if (deleteDirectorySafeSync(b.ramBuildRoot)) {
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
    pinTestRun,
    unpinTestRun,
    sweepExpiredTestRuns,
    clearCaches,
    clearPooledDeps,
    pruneOrphans,
  };
}
