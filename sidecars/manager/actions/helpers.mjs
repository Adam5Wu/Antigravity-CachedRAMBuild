import fs from 'node:fs';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  ensureRamRootLayout,
} from '../config.mjs';
import { isSubPath, isVolumeWritable } from '../fsSafe.mjs';
import { buildPinnedUnavailablePlan } from './trustPreflight.mjs';

export function hasExistingTrackedProjects(configStore) {
  const store = configStore.readProjectsSync();
  return Object.values(store.projects).some((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
}

export function createDefaultMigrationPlan(reason = '', overrides = {}) {
  const { onDisk: onDiskOverrides, ...rest } = overrides || {};
  return {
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
    minFreePct: 10,
    fitsStaticCap: true,
    fitsTargetHeadroom: true,
    fitsInNewSize: true,
    inRamEligible: true,
    inRamReason: reason,
    needsVmWarmup: false,
    directMoveEligible: true,
    ...rest,
    onDisk: {
      eligible: false,
      stagingBase: null,
      stagingDrive: null,
      freeBytes: 0,
      estimatedWriteMB: 0,
      reason: '',
      ...(onDiskOverrides || {}),
    },
  };
}

export async function resolveCurrentUserSidOrThrow(elevatedClient) {
  const userSid = await elevatedClient.resolveCurrentUserSid();
  if (!userSid) {
    throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
  }
  return userSid;
}

export async function withAcquiredAimInstaller(
  { installer, downloadsDir },
  {
    acquire = true,
    aimSource = 'pinned',
    localInstallerPath = '',
    allowUnpinned = false,
    authoritativeOnly = false,
    affectedDisks = [],
    alreadyInstalled = false,
    actionName = '',
  } = {},
  fn
) {
  let installerInfo = null;
  try {
    if (acquire) {
      try {
        installerInfo = await installer.acquireAimInstaller({
          aimSource,
          allowUnpinned,
          authoritativeOnly,
          ...(localInstallerPath ? { localInstallerPath } : {}),
        });
      } catch (dlErr) {
        if (dlErr?.isPinnedUnavailable) {
          const aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
          const catalog = authoritativeOnly
            ? installer?.getAuthoritativeCatalog?.() || null
            : installer?.getEffectiveCatalog?.() || null;
          const planErr = conflictError(dlErr.message);
          planErr.code = 'AIM_PINNED_UNAVAILABLE';
          planErr.resolutionPlan = buildPinnedUnavailablePlan({
            aimLatest,
            affectedDisks: typeof affectedDisks === 'function' ? affectedDisks() : affectedDisks,
            alreadyInstalled: Boolean(alreadyInstalled),
            actionName,
            catalog,
          });
          throw planErr;
        }
        throw dlErr;
      }
      if (installerInfo && !installerInfo.isPinned && allowUnpinned !== true) {
        throw badRequest('Unpinned AIM Toolkit installer requires allowUnpinnedInstaller: true.');
      }
    }
    return await fn(installerInfo);
  } finally {
    if (installerInfo?.installerPath && isSubPath(downloadsDir, installerInfo.installerPath)) {
      try {
        fs.rmSync(installerInfo.installerPath, { force: true });
      } catch {}
    }
  }
}

export function createVolumeRollbackConfig({
  getMountedNewVolume,
  mountedVolumePatch = null,
  mountedBuildPatch = null,
}) {
  return (fresh, prevCfg) => {
    if (typeof getMountedNewVolume === 'function' && getMountedNewVolume()) {
      return {
        ...prevCfg,
        state: 'active',
        pendingJob: null,
        pendingPostRebootMount: null,
        ...(mountedVolumePatch ? { volume: { ...prevCfg.volume, ...mountedVolumePatch } } : {}),
        ...(mountedBuildPatch ? { build: mountedBuildPatch } : {}),
      };
    }
    const prevDrive = prevCfg.volume.driveLetter;
    const prevDriveRoot = prevDrive ? `${prevDrive}:\\` : null;
    const prevMountedWritable = Boolean(
      prevDriveRoot && fs.existsSync(prevDriveRoot) && isVolumeWritable(prevDriveRoot)
    );
    const restoredState =
      prevCfg.state === 'reboot_required'
        ? 'reboot_required'
        : prevMountedWritable
          ? 'active'
          : prevDrive
            ? 'unmounted'
            : 'dormant';
    return { ...prevCfg, state: restoredState, pendingJob: null };
  };
}

export async function ensureVmCommitHeadroom({ setJobProgress, doWarmupVmMemory }, { action, neededMB, plan }) {
  const reqMB = Number(neededMB ?? 0);
  if (!plan?.vmDynamicMemoryEnabled || Number(plan?.freeCommitMB ?? 0) >= reqMB) {
    return;
  }
  setJobProgress({
    action,
    phase: 'vm-warmup',
    message: 'Warming up VM dynamic memory…',
  });
  const warmupRes = await doWarmupVmMemory(reqMB);
  const finalFree = Number(warmupRes?.finalFreeCommitMB ?? 0);
  if (!warmupRes?.ok || finalFree < reqMB) {
    const err = conflictError(
      warmupRes?.reason || `VM dynamic memory warmup stalled (${finalFree} MiB available, ${reqMB} MiB needed).`
    );
    err.code = 'VM_WARMUP_STALLED';
    err.migrationPlan = { ...plan, freeCommitMB: finalFree };
    throw err;
  }
}

export async function finalizeVolumeOperation(
  {
    configStore,
    scanner,
    elevatedClient,
    runPsProjectJunctionHelper,
    buildStateSnapshot,
    setJobProgress,
    finalizeUiJobSnapshot,
  },
  {
    action,
    rebootRequired,
    driveLetter,
    rootSubfolder = '',
    ccacheMaxSizeMB = 2048,
    generateManualReadme = true,
    tier = null,
    onMountedChange = null,
    ensureLayout = true,
    refreshExplorer = true,
    oldDriveLetterForRefresh = null,
    relink = null,
    buildPendingPostRebootMount = null,
    buildVolumePatch = null,
    buildBuildPatch = null,
    ownershipMode = undefined,
    resolveActiveState = null,
  }
) {
  if (rebootRequired) {
    scanner.setRebootRequiredWhileMounted(Boolean(driveLetter && fs.existsSync(`${driveLetter}:\\`)));
    setJobProgress({
      action,
      phase: 'saving',
      elevatedState: null,
      message: 'Saving configuration…',
    });
    await configStore.updateConfigAtomic((fresh) => {
      const pendingMount =
        typeof buildPendingPostRebootMount === 'function' ? buildPendingPostRebootMount(fresh) : null;
      const normalizedPendingMount =
        pendingMount && pendingMount.previousRootSubfolder === undefined
          ? { ...pendingMount, previousRootSubfolder: fresh.build?.rootSubfolder || '' }
          : pendingMount;
      return {
        ...fresh,
        state: 'reboot_required',
        ...(ownershipMode !== undefined ? { ownershipMode } : {}),
        pendingJob: null,
        pendingPostRebootMount: normalizedPendingMount,
        volume: {
          ...fresh.volume,
          ...(typeof buildVolumePatch === 'function'
            ? buildVolumePatch(fresh, { rebootRequired: true, mountedWritable: false })
            : {}),
        },
        ...(typeof buildBuildPatch === 'function'
          ? { build: buildBuildPatch(fresh, { rebootRequired: true }) }
          : {}),
      };
    });
  } else {
    scanner.setRebootRequiredWhileMounted(false);
    let mountedWritable = false;
    if (driveLetter && fs.existsSync(`${driveLetter}:\\`)) {
      mountedWritable = isVolumeWritable(`${driveLetter}:\\`);
      if (typeof onMountedChange === 'function') {
        onMountedChange(mountedWritable);
      }
      if (ensureLayout) {
        const newRamRoot = computeRamRoot(driveLetter, rootSubfolder);
        ensureRamRootLayout(newRamRoot, ccacheMaxSizeMB);
      }
      if (refreshExplorer) {
        setJobProgress({
          action,
          phase: 'refreshing-explorer',
          elevatedState: null,
          message: 'Refreshing Explorer drive cache…',
        });
        await elevatedClient.refreshWindowsExplorerVolumeCache(driveLetter, oldDriveLetterForRefresh);
      }
      if (relink) {
        const hasTracked = hasExistingTrackedProjects(configStore);
        if (!relink.onlyIfTrackedProjects || hasTracked) {
          if (hasTracked) {
            setJobProgress({
              action,
              phase: 'relinking',
              elevatedState: null,
              message: 'Relinking tracked project junctions…',
            });
          }
          await runPsProjectJunctionHelper('relink-all', {
            oldRamRoot: relink.oldRamRoot,
            newRamRoot: relink.newRamRoot,
            generateManualReadme,
          });
        }
      }
    }

    const nextState =
      typeof resolveActiveState === 'function'
        ? resolveActiveState({ mountedWritable })
        : mountedWritable
          ? 'active'
          : 'unmounted';
    setJobProgress({
      action,
      phase: 'saving',
      elevatedState: null,
      message: 'Saving configuration…',
    });
    await configStore.updateConfigAtomic((fresh) => ({
      ...fresh,
      state: nextState,
      ...(ownershipMode !== undefined ? { ownershipMode } : {}),
      pendingJob: null,
      pendingPostRebootMount: null,
      volume: {
        ...fresh.volume,
        ...(typeof buildVolumePatch === 'function'
          ? buildVolumePatch(fresh, { rebootRequired: false, mountedWritable })
          : {}),
      },
      ...(typeof buildBuildPatch === 'function'
        ? { build: buildBuildPatch(fresh, { rebootRequired: false }) }
        : {}),
    }));
  }

  setJobProgress({
    action,
    phase: 'finalizing',
    elevatedState: null,
    message: 'Refreshing environment state…',
  });
  const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
  finalizeUiJobSnapshot(snap);
  return { ok: true, ...(tier ? { tier } : {}), rebootRequired: Boolean(rebootRequired), state: snap };
}
