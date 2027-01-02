import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { conflictError } from '../config.mjs';
import { runPowerShellJson } from '../fsSafe.mjs';
import { formatLockConflict, pruneDeadLocks } from '../locks.mjs';
import { createAdoptActions } from './adopt.mjs';
import { createInstallActions } from './install.mjs';
import { createSettingsActions } from './settings.mjs';
import { createCleanupActions } from './cleanup.mjs';
import { createUninstallActions } from './uninstall.mjs';

const VALID_LOCK_SCOPES = new Set(['volume', 'builds', 'orphans', 'project', 'plugin', 'test-run']);

export function createActionDispatcher(deps) {
  const {
    dataDir,
    toolsDir,
    psDir,
    psWorker = null,
    configStore,
    buildStateSnapshot,
    getCachedSystemProbe = null,
    runOrJoinColdScan = null,
    setJobProgress,
    bumpSeq,
    setLastErrorBanner,
    clearActiveUiJob,
    resolveProcessStartTimes = null,
    runPsProjectJunctionHelper: runPsProjectJunctionHelperOverride = null,
  } = deps;

  let actionInFlight = null;

  function emitWarnings(res) {
    if (Array.isArray(res?.warnings)) {
      for (const w of res.warnings) {
        console.warn(w);
      }
    }
  }

  function finalizeUiJobSnapshot(snap) {
    clearActiveUiJob();
    if (snap && typeof snap === 'object') {
      snap.activeJob = null;
      snap.seq = bumpSeq();
    } else {
      bumpSeq();
    }
    return snap;
  }

  async function defaultRunPsProjectJunctionHelper(mode, argsObj) {
    const commonPs = path.join(toolsDir, '_RamBuildCommon.ps1');
    if (!fs.existsSync(commonPs)) return;

    if (mode === 'remove-project-junctions') {
      if (Array.isArray(argsObj?.entries)) {
        const validEntries = argsObj.entries.filter((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
        if (validEntries.length === 0) return;
        const res = await runPowerShellJson(
          'detach-project.ps1',
          { toolsDir, entries: validEntries },
          { psDir, dataDir, timeoutMs: 45000 }
        );
        emitWarnings(res);
        return;
      }
      const { sourcePath, ramRoot = '', historicalRamRoots = [], junctionedDirs = [] } = argsObj || {};
      if (!sourcePath || !fs.existsSync(sourcePath)) return;
      const res = await runPowerShellJson(
        'detach-project.ps1',
        { toolsDir, sourcePath, ramRoot, historicalRamRoots, junctionedDirs },
        { psDir, dataDir, timeoutMs: 45000 }
      );
      emitWarnings(res);
      return;
    }

    if (mode === 'relink-all') {
      const { oldRamRoot, newRamRoot } = argsObj;
      const store = configStore.readProjectsSync();
      const entries = Object.values(store.projects).filter((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
      if (entries.length === 0) return;

      const res = await runPowerShellJson(
        'relink-junctions.ps1',
        {
          toolsDir,
          oldRamRoot,
          newRamRoot,
          entries,
        },
        { psDir, dataDir, timeoutMs: 45000 }
      );
      emitWarnings(res);
      return;
    }

    if (mode === 'clean-dangling-libdeps') {
      const { ramRoot } = argsObj;
      const buildsDir = path.join(ramRoot, 'builds');
      if (!fs.existsSync(buildsDir)) return;
      await runPowerShellJson('clean-libdeps.ps1', { toolsDir, ramRoot }, { psDir, dataDir, timeoutMs: 45000 });
    }
  }

  async function runPsProjectJunctionHelper(mode, argsObj) {
    if (typeof runPsProjectJunctionHelperOverride === 'function') {
      return runPsProjectJunctionHelperOverride(mode, argsObj, {
        defaultRun: () => defaultRunPsProjectJunctionHelper(mode, argsObj),
        configStore,
        toolsDir,
        psDir,
        dataDir,
      });
    }
    return defaultRunPsProjectJunctionHelper(mode, argsObj);
  }

  async function withPendingJob(
    {
      action,
      targetDriveLetter = null,
      scope = 'volume',
      targetKey = null,
      ramRoot = null,
      secondaryRamRoot = null,
      nextState = null,
      preflightCheck = null,
      rollbackConfig = null,
      emitProgress = false,
    },
    fn
  ) {
    if (!VALID_LOCK_SCOPES.has(scope)) {
      throw new Error(`Invalid lock scope '${scope}'.`);
    }

    const requestId = crypto.randomUUID();
    let prevCfg = null;

    if (emitProgress && typeof setJobProgress === 'function') {
      setJobProgress({
        action,
        phase: 'preparing',
        message: 'Recording pending operation…',
      });
    }

    // Step 1: Atomically publish pendingJob to config.json FIRST (check-after-publish invariant)
    await configStore.updateConfigAtomic((fresh) => {
      if (fresh.pendingJob) {
        throw conflictError(`Cannot start '${action}' while '${fresh.pendingJob.action || 'job'}' is in progress.`);
      }
      if (typeof preflightCheck === 'function') {
        preflightCheck(fresh);
      }
      prevCfg = JSON.parse(JSON.stringify(fresh));
      const pending = {
        requestId,
        action,
        startedAt: new Date().toISOString(),
        targetDriveLetter: targetDriveLetter || fresh.volume.driveLetter || null,
        scope,
      };
      if (targetKey) {
        pending.targetKey = targetKey;
      }
      return {
        ...fresh,
        ...(nextState ? { state: nextState } : {}),
        pendingJob: pending,
      };
    });

    // Step 2: Scan locks AFTER pendingJob is on disk; single rollback path on conflict or failure
    try {
      const scanOpts = {
        scope,
        targetKey,
        psDir,
        dataDir,
        psWorker,
        readProjectsSync: configStore.readProjectsSync,
        resolveProcessStartTimes,
        ...(emitProgress && typeof setJobProgress === 'function'
          ? {
              onVerifyPids: () =>
                setJobProgress({
                  action,
                  phase: 'checking-locks',
                  message: 'Verifying active build, plugin & test locks…',
                }),
            }
          : {}),
      };

      if (ramRoot) {
        const { allLiveLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(ramRoot, scanOpts);
        if (allLiveLocks.length > 0) {
          throw conflictError(formatLockConflict(allLiveLocks[0], action));
        }
        if (scope === 'volume' && hasUnresolvedTestLocks) {
          throw conflictError(`Cannot ${action}: unresolved test locks exist on '${ramRoot}'.`);
        }
      }
      if (secondaryRamRoot && secondaryRamRoot.toLowerCase() !== String(ramRoot || '').toLowerCase()) {
        const { allLiveLocks, hasUnresolvedTestLocks } = await pruneDeadLocks(secondaryRamRoot, scanOpts);
        if (allLiveLocks.length > 0) {
          throw conflictError(formatLockConflict(allLiveLocks[0], action));
        }
        if (scope === 'volume' && hasUnresolvedTestLocks) {
          throw conflictError(`Cannot ${action}: unresolved test locks exist on '${secondaryRamRoot}'.`);
        }
      }

      return await fn({ prevCfg, requestId });
    } catch (err) {
      await configStore
        .updateConfigAtomic((fresh) => {
          if (typeof rollbackConfig === 'function') {
            return rollbackConfig(fresh, prevCfg, err);
          }
          return { ...prevCfg, pendingJob: null };
        })
        .catch(() => {});
      throw err;
    }
  }

  async function runSerializedInternal(fn) {
    if (actionInFlight) {
      return { skipped: true };
    }
    actionInFlight = 'internal-sweep';
    try {
      return await fn();
    } finally {
      actionInFlight = null;
    }
  }

  const shared = {
    ...deps,
    psWorker,
    withPendingJob,
    runPsProjectJunctionHelper,
    finalizeUiJobSnapshot,
    runSerializedInternal,
  };

  const adoptActions = createAdoptActions(shared);
  const installActions = createInstallActions(shared);
  const settingsActions = createSettingsActions(shared);
  const cleanupActions = createCleanupActions(shared);
  const uninstallActions = createUninstallActions(shared);

  const actionMap = new Map([
    ['adopt', adoptActions.adopt],
    ['takeover', adoptActions.takeOver],
    ['install', installActions.install],
    ['updateaim', installActions.updateAim],
    ['mount', installActions.mount],
    ['finishpostrebootmount', installActions.finishPostRebootMount],
    ['applysettings', settingsActions.applySettings],
    ['repairvolumeacl', settingsActions.repairVolumeAcl],
    ['deletebuild', cleanupActions.deleteBuild],
    ['deleteplugindata', cleanupActions.deletePluginData],
    ['deletetestrun', cleanupActions.deleteTestRun],
    ['pintestrun', cleanupActions.pinTestRun],
    ['unpintestrun', cleanupActions.unpinTestRun],
    ['clearcaches', cleanupActions.clearCaches],
    ['clearpooleddeps', cleanupActions.clearPooledDeps],
    ['pruneorphans', cleanupActions.pruneOrphans],
    ['uninstall', uninstallActions.uninstall],
    ['returntodormant', uninstallActions.uninstall],
    ['disconnect', uninstallActions.uninstall],
  ]);

  async function handleAction(rawPayload = {}) {
    const rawAction = typeof rawPayload.action === 'string' ? rawPayload.action.trim() : '';
    const actionKey = rawAction.toLowerCase().replace(/[^a-z0-9]/g, '');

    if (actionKey === 'refresh' || actionKey === 'recheck') {
      setLastErrorBanner(null);
      if (
        typeof getCachedSystemProbe === 'function' &&
        !getCachedSystemProbe() &&
        typeof runOrJoinColdScan === 'function'
      ) {
        const snap = await runOrJoinColdScan({ allowNetwork: true });
        bumpSeq();
        return { ok: true, state: snap };
      }
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      bumpSeq();
      return { ok: true, state: snap };
    }

    const handler = actionMap.get(actionKey);
    if (!handler) {
      const err = new Error(`Unknown action '${rawAction}'.`);
      err.httpStatus = 400;
      throw err;
    }

    if (actionInFlight) {
      throw conflictError(`Another action ('${actionInFlight}') is currently in progress.`);
    }

    actionInFlight = rawAction || actionKey || 'action';
    setLastErrorBanner(null);
    let failed = false;
    try {
      return await handler(rawPayload, actionKey);
    } catch (err) {
      failed = true;
      throw err;
    } finally {
      const cleared = clearActiveUiJob();
      actionInFlight = null;
      if (cleared || failed) bumpSeq();
    }
  }

  return {
    handleAction,
    withPendingJob,
    runPsProjectJunctionHelper,
    isActionInFlight: () => Boolean(actionInFlight),
    runSerializedInternal,
    sweepExpiredTestRuns: cleanupActions.sweepExpiredTestRuns,
  };
}
