import fs from 'node:fs';
import path from 'node:path';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  ensureRamRootLayout,
  syncCcacheConf,
  validateApplySettings,
} from '../config.mjs';
import { ensureDirSync, isSubPath, isVolumeWritable, moveDirSameVolume } from '../fsSafe.mjs';
import { assertElevatedOk, buildElevatedReason } from '../elevatedClient.mjs';
import {
  createDefaultMigrationPlan,
  createVolumeRollbackConfig,
  ensureVmCommitHeadroom,
  finalizeVolumeOperation,
  hasExistingTrackedProjects,
  resolveCurrentUserSidOrThrow,
  withAcquiredAimInstaller,
} from './helpers.mjs';
import { preflightInstalledAimTrust } from './trustPreflight.mjs';

const OVERLAP_SUBDIRS = ['builds', 'cache', 'temp', 'plugins', 'tests'];
const MANAGED_SUBDIRS = ['builds', 'cache', 'temp', 'plugins'];
const RESTORE_SUBDIRS = ['builds', 'cache', 'plugins'];

export function createSettingsActions({
  downloadsDir,
  configStore,
  scanner,
  installer,
  elevatedClient,
  provisionerCatalog = null,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  setJobProgress,
  finalizeUiJobSnapshot,
  setLastErrorBanner,
  probeMigration = null,
  warmupVmMemory = null,
}) {
  const opCtx = {
    configStore,
    scanner,
    elevatedClient,
    runPsProjectJunctionHelper,
    buildStateSnapshot,
    setJobProgress,
    finalizeUiJobSnapshot,
  };

  async function doProbeMigration(params) {
    if (typeof probeMigration === 'function') {
      return probeMigration(params);
    }
    return createDefaultMigrationPlan('', {
      directMoveNeededMB: params?.dynamic ? 0 : Number(params?.sizeGB || 4) * 1024 + 512,
      inRamEligible: !params?.isDriverUpgrade,
    });
  }

  async function doWarmupVmMemory(neededMB) {
    if (typeof warmupVmMemory === 'function') {
      return warmupVmMemory(neededMB);
    }
    return { ok: true, finalFreeCommitMB: 8192, hotAddedMB: 0, reason: 'Unavailable' };
  }

  function validateSubfolderNoOverlap(driveLetter, oldSubfolder, newSubfolder) {
    const oldRamRoot = computeRamRoot(driveLetter, oldSubfolder);
    const newRamRoot = computeRamRoot(driveLetter, newSubfolder);
    for (const sub of OVERLAP_SUBDIRS) {
      const oldSubDir = path.join(oldRamRoot, sub);
      const newSubDir = path.join(newRamRoot, sub);
      if (isSubPath(oldSubDir, newSubDir) || isSubPath(newSubDir, oldSubDir)) {
        throw badRequest(
          `Cannot move rootSubfolder from '${oldSubfolder || '\\'}' to '${newSubfolder || '\\'}': '${oldSubDir}' and '${newSubDir}' overlap.`
        );
      }
    }
    return { oldRamRoot, newRamRoot };
  }

  function moveSubfoldersOnVolume(driveLetter, oldSubfolder, newSubfolder, { skipTemp = false } = {}) {
    const subdirs = skipTemp ? RESTORE_SUBDIRS : MANAGED_SUBDIRS;
    const oldRamRoot = computeRamRoot(driveLetter, oldSubfolder);
    const newRamRoot = computeRamRoot(driveLetter, newSubfolder);
    const plannedMoves = [];
    for (const sub of subdirs) {
      const sPath = path.join(oldRamRoot, sub);
      let sExists = true;
      try {
        fs.lstatSync(sPath);
      } catch (err) {
        if (err?.code === 'ENOENT') sExists = false;
        else throw err;
      }
      if (!sExists) continue;

      const dPath = path.join(newRamRoot, sub);
      let dStat = null;
      try {
        dStat = fs.lstatSync(dPath);
      } catch (err) {
        if (err?.code !== 'ENOENT') throw err;
      }
      if (dStat) {
        if (dStat.isSymbolicLink() || !dStat.isDirectory()) {
          throw conflictError(`Cannot move rootSubfolder: destination '${dPath}' already exists.`);
        }
        const entries = fs.readdirSync(dPath);
        if (entries.length > 0) {
          throw conflictError(`Cannot move rootSubfolder: destination '${dPath}' already exists and is not empty.`);
        }
      }
      plannedMoves.push({ sPath, dPath, destWasEmptyDir: Boolean(dStat) });
    }

    if (plannedMoves.length === 0) return;

    ensureDirSync(newRamRoot);
    const undoMoves = [];
    try {
      for (const { sPath, dPath, destWasEmptyDir } of plannedMoves) {
        if (destWasEmptyDir) {
          fs.rmdirSync(dPath);
        }
        if (moveDirSameVolume(sPath, dPath)) {
          undoMoves.push({ from: sPath, to: dPath });
        }
      }
    } catch (err) {
      for (let i = undoMoves.length - 1; i >= 0; i--) {
        try {
          fs.renameSync(undoMoves[i].to, undoMoves[i].from);
        } catch {}
      }
      throw err;
    }
  }

  async function applyDefenderExclusion(driveLetter, enable) {
    setJobProgress({
      action: 'SetDefenderExclusion',
      phase: 'defender',
      message: 'Updating Windows Defender RAMDisk exclusion…',
    });
    const psArgs = [
      '-Action',
      'SetDefenderExclusion',
      '-DriveLetter',
      driveLetter,
      '-SetDefenderExclusion',
      enable ? '1' : '0',
    ];
    const elevRes = await elevatedClient.invokeElevatedProvisioner('Update Windows Defender RAMDisk Exclusion', psArgs, {
      actionName: 'set-defender-exclusion',
      uninstallDriver: false,
      requiresCatalogSync: false,
    });
    assertElevatedOk(elevRes, { onError: setLastErrorBanner });
  }

  async function applyAndSaveDefenderExclusion(driveLetter, nextDefender) {
    await applyDefenderExclusion(driveLetter, nextDefender);
    setJobProgress({
      action: 'SetDefenderExclusion',
      phase: 'saving',
      elevatedState: null,
      message: 'Saving configuration…',
    });
    await configStore.updateConfigAtomic((fresh) => ({
      ...fresh,
      volume: { ...fresh.volume, defenderExclusion: nextDefender },
    }));
  }

  async function runMoveRootSubfolder(
    driveLetter,
    oldSubfolder,
    newBuild,
    { volumePatch = null, checkBeforeJob = false } = {}
  ) {
    const driveRoot = `${driveLetter}:\\`;
    if (checkBeforeJob && (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot))) {
      throw conflictError(`Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`);
    }
    const { oldRamRoot, newRamRoot } = validateSubfolderNoOverlap(driveLetter, oldSubfolder, newBuild.rootSubfolder);

    await withPendingJob(
      {
        action: 'MoveRootSubfolder',
        targetDriveLetter: driveLetter,
        scope: 'volume',
        ramRoot: oldRamRoot,
        emitProgress: true,
      },
      async () => {
        if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
          throw conflictError(`Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`);
        }
        setJobProgress({
          action: 'MoveRootSubfolder',
          phase: 'moving',
          message: 'Moving RAMDisk directories…',
        });
        moveSubfoldersOnVolume(driveLetter, oldSubfolder, newBuild.rootSubfolder);
        ensureRamRootLayout(newRamRoot, newBuild.ccacheMaxSizeMB);
        if (hasExistingTrackedProjects(configStore)) {
          setJobProgress({
            action: 'MoveRootSubfolder',
            phase: 'relinking',
            message: 'Relinking tracked project junctions…',
          });
        }
        await runPsProjectJunctionHelper('relink-all', {
          oldRamRoot,
          newRamRoot,
          generateManualReadme: newBuild.generateManualReadme,
        });
        setJobProgress({
          action: 'MoveRootSubfolder',
          phase: 'saving',
          message: 'Saving configuration…',
        });
        await configStore.updateConfigAtomic((fresh) => ({
          ...fresh,
          pendingJob: null,
          ...(volumePatch ? { volume: { ...fresh.volume, ...volumePatch } } : {}),
          build: newBuild,
        }));
      }
    );
  }

  async function applyTier2InPlaceVolumeEdit({
    rawPayload,
    cfg,
    sys,
    nextDrive,
    nextSizeGB,
    nextDynamic,
    nextBlockExp,
    nextLabel,
    nextDefender,
    nextBuild,
    confirmRebuild,
    forceDismount,
    migrationMode,
    preserveData,
    driveChanged,
    labelChanged,
    geometryChanged,
    defenderChanged,
    subfolderChanged,
    buildChanged,
  }) {
    // Tier 2a: In-place Volume Label Change (labelChanged && !driveChanged && !geometryChanged)
    if (labelChanged && !driveChanged && !geometryChanged) {
      if (!cfg.volume.driveLetter) {
        throw conflictError('Cannot update volume label: no managed RAMDisk drive letter is configured.');
      }
      if (subfolderChanged) {
        const driveRoot = `${cfg.volume.driveLetter}:\\`;
        if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
          throw conflictError(
            `Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`
          );
        }
        validateSubfolderNoOverlap(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
      }

      setJobProgress({
        action: 'SetVolumeLabel',
        phase: 'label',
        message: 'Updating volume label…',
      });
      const psArgs = [
        '-Action',
        'SetVolumeLabel',
        '-DriveLetter',
        cfg.volume.driveLetter,
        '-Label',
        nextLabel,
      ];
      const elevRes = await elevatedClient.invokeElevatedProvisioner(
        `Update RAMDisk ${cfg.volume.driveLetter}:\\ volume label`,
        psArgs,
        {
          actionName: 'set-volume-label',
          uninstallDriver: false,
          requiresCatalogSync: false,
        }
      );
      assertElevatedOk(elevRes, { onError: setLastErrorBanner });

      if (fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
        await elevatedClient.refreshWindowsExplorerVolumeCache(cfg.volume.driveLetter);
      }

      if (subfolderChanged) {
        await runMoveRootSubfolder(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild, {
          volumePatch: { label: nextLabel },
        });
      } else {
        if (buildChanged && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
          const ramRoot = computeRamRoot(cfg.volume.driveLetter, nextBuild.rootSubfolder);
          syncCcacheConf(ramRoot, nextBuild.ccacheMaxSizeMB);
        }
        await configStore.updateConfigAtomic((fresh) => ({
          ...fresh,
          volume: { ...fresh.volume, label: nextLabel },
          ...(buildChanged ? { build: nextBuild } : {}),
        }));
      }

      if (defenderChanged && sys?.defenderAvailable) {
        await applyAndSaveDefenderExclusion(cfg.volume.driveLetter, nextDefender);
      }

      setJobProgress({
        action: 'SetVolumeLabel',
        phase: 'finalizing',
        elevatedState: null,
        message: 'Refreshing environment state…',
      });
      const snap = await buildStateSnapshot({ refreshScan: true });
      finalizeUiJobSnapshot(snap);
      return { handled: true, result: { ok: true, tier: 'in-place', state: snap } };
    }

    // Tier 2b: Drive-letter-only move
    const explicitFallbackRebuild =
      migrationMode === 'on-disk' || migrationMode === 'wipe' || migrationMode === 'none' || preserveData === false;

    if (driveChanged && !geometryChanged && cfg.volume.driveLetter && !explicitFallbackRebuild) {
      if (subfolderChanged) {
        validateSubfolderNoOverlap(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
      }
      if (!nextDynamic && sys?.maxStaticSizeGB && nextSizeGB > sys.maxStaticSizeGB) {
        throw badRequest(`Static size ${nextSizeGB} GB exceeds safe virtual commit (${sys.maxStaticSizeGB} GB).`);
      }
      const userSid = await resolveCurrentUserSidOrThrow(elevatedClient);

      const trustPre = await preflightInstalledAimTrust(scanner, rawPayload, {
        installer,
        configStore,
        provisionerCatalog,
        actionName: 'move-drive-letter',
        jobAction: 'MoveDriveLetter',
        setJobProgress,
      });

      if (trustPre?.cleanReinstall) {
        return { handled: false, precomputedTrustPre: trustPre };
      }

      if (confirmRebuild && migrationMode === 'in-ram') {
        const prePlan = await doProbeMigration({
          targetDriveLetter: nextDrive,
          sizeGB: nextSizeGB,
          dynamic: nextDynamic,
          blockSizeExp: nextBlockExp,
          isDriverUpgrade: false,
        });
        if (prePlan && prePlan.directMoveEligible === false && prePlan.inRamEligible) {
          return { handled: false, precomputedTrustPre: trustPre };
        }
      }

      const oldRamRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder);
      const tempRelPath = cfg.build.rootSubfolder ? `${cfg.build.rootSubfolder}\\temp` : 'temp';
      let elevMountedNewVolume = false;

      const volumePatch = {
        driveLetter: nextDrive,
        sizeGB: nextSizeGB,
        dynamic: nextDynamic,
        blockSizeExp: nextBlockExp,
        label: nextLabel,
        defenderExclusion: nextDefender,
      };

      const result = await withPendingJob(
        {
          action: 'MoveDriveLetter',
          targetDriveLetter: nextDrive,
          scope: 'volume',
          ramRoot: fs.existsSync(`${cfg.volume.driveLetter}:\\`) ? oldRamRoot : null,
          nextState: 'rebuilding',
          emitProgress: true,
          rollbackConfig: createVolumeRollbackConfig({
            getMountedNewVolume: () => elevMountedNewVolume,
            mountedVolumePatch: volumePatch,
            mountedBuildPatch: nextBuild,
          }),
        },
        async ({ prevCfg }) => {
          const plan = await doProbeMigration({
            targetDriveLetter: nextDrive,
            sizeGB: nextSizeGB,
            dynamic: nextDynamic,
            blockSizeExp: nextBlockExp,
            isDriverUpgrade: false,
          });
          const directMoveNeededMB = !nextDynamic
            ? Math.max(Number(plan?.neededMB || 0), nextSizeGB * 1024 + 512)
            : plan?.hasUserData
              ? Number(plan?.neededMB || 0)
              : 0;

          if (Number(plan?.potentialHeadroomMB ?? 0) < directMoveNeededMB) {
            const err = conflictError(
              `Insufficient RAM headroom for direct move to ${nextDrive}:\\ (${plan?.potentialHeadroomMB ?? 0} MiB available, ${directMoveNeededMB} MiB needed).`
            );
            err.code = 'MIGRATION_CONFIRM_REQUIRED';
            err.migrationPlan = plan;
            throw err;
          }

          await ensureVmCommitHeadroom(
            { setJobProgress, doWarmupVmMemory },
            { action: 'MoveDriveLetter', neededMB: directMoveNeededMB, plan }
          );

          setJobProgress({
            action: 'MoveDriveLetter',
            phase: 'moving',
            message: `Moving RAMDisk ${prevCfg.volume.driveLetter}:\\ to ${nextDrive}:\\…`,
          });

          const psArgs = [
            '-Action',
            'MoveDriveLetter',
            '-DriveLetter',
            nextDrive,
            '-OldDriveLetter',
            prevCfg.volume.driveLetter,
            '-Label',
            nextLabel,
            '-SizeGB',
            String(nextSizeGB),
            '-Dynamic',
            nextDynamic ? '1' : '0',
            '-BlockSizeExp',
            String(nextBlockExp),
            '-WaitTimeoutSec',
            '30',
            '-UserSid',
            userSid,
            '-SetDefenderExclusion',
            sys?.defenderAvailable && nextDefender ? '1' : '0',
            '-TempRelPath',
            tempRelPath,
          ];
          if (trustPre?.refreshTrustedAimHashes) {
            psArgs.push('-RefreshTrustedAimHashes', '-ExpectedInstalledDigest', trustPre.expectedInstalledDigest);
          }
          if (forceDismount || trustPre?.forceDismount) {
            psArgs.push('-ForceDismount');
          }

          const reason = buildElevatedReason(`Move RAMDisk ${prevCfg.volume.driveLetter}:\\ to ${nextDrive}:\\`, {
            refreshTrustedAimHashes: Boolean(trustPre?.refreshTrustedAimHashes),
            expectedInstalledDigest: trustPre?.expectedInstalledDigest || '',
            changedSummary: trustPre?.changedSummary || [],
          });
          const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
            actionName: 'move-drive-letter',
            uninstallDriver: false,
            requiresCatalogSync: false,
          });
          assertElevatedOk(elevRes, { onError: setLastErrorBanner });

          const newRamRoot = computeRamRoot(nextDrive, nextBuild.rootSubfolder);
          return finalizeVolumeOperation(opCtx, {
            action: 'MoveDriveLetter',
            rebootRequired: elevRes.rebootRequired,
            driveLetter: nextDrive,
            rootSubfolder: nextBuild.rootSubfolder,
            ccacheMaxSizeMB: nextBuild.ccacheMaxSizeMB,
            generateManualReadme: nextBuild.generateManualReadme,
            tier: 'in-place',
            onMountedChange: (v) => {
              elevMountedNewVolume = v;
            },
            onBeforeLayout: subfolderChanged
              ? () =>
                  moveSubfoldersOnVolume(nextDrive, prevCfg.build.rootSubfolder, nextBuild.rootSubfolder, {
                    skipTemp: true,
                  })
              : null,
            oldDriveLetterForRefresh: prevCfg.volume.driveLetter,
            relink: oldRamRoot ? { oldRamRoot, newRamRoot } : null,
            buildPendingPostRebootMount: () => ({
              driveLetter: nextDrive,
              previousDriveLetter: prevCfg.volume.driveLetter.toUpperCase(),
              sizeGB: nextSizeGB,
              dynamic: nextDynamic,
              blockSizeExp: nextBlockExp,
              label: nextLabel,
              defenderExclusion: nextDefender,
              createdAt: new Date().toISOString(),
            }),
            buildVolumePatch: () => volumePatch,
            buildBuildPatch: () => nextBuild,
          });
        }
      );

      return { handled: true, result };
    }

    return { handled: false, precomputedTrustPre: null };
  }

  async function applyTier3RebuildVolume({
    rawPayload,
    cfg,
    sys,
    nextDrive,
    nextSizeGB,
    nextDynamic,
    nextBlockExp,
    nextLabel,
    nextDefender,
    nextBuild,
    confirmRebuild,
    forceDismount,
    migrationMode,
    preserveData,
    dismountOtherAimDisks,
    subfolderChanged,
    precomputedTrustPre,
  }) {
    if (!confirmRebuild && !precomputedTrustPre?.cleanReinstall) {
      throw badRequest('Volume setting changes require confirmRebuild: true.');
    }
    if (!nextDynamic && sys?.maxStaticSizeGB && nextSizeGB > sys.maxStaticSizeGB) {
      throw badRequest(`Static size ${nextSizeGB} GB exceeds safe virtual commit (${sys.maxStaticSizeGB} GB).`);
    }
    if (subfolderChanged && cfg.volume.driveLetter) {
      validateSubfolderNoOverlap(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
    }
    const userSid = await resolveCurrentUserSidOrThrow(elevatedClient);
    const trustPre =
      precomputedTrustPre ||
      (await preflightInstalledAimTrust(scanner, rawPayload, {
        installer,
        configStore,
        provisionerCatalog,
        actionName: 'rebuild',
        jobAction: 'Rebuild',
        setJobProgress,
      }));
    const oldRamRoot = cfg.volume.driveLetter
      ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder)
      : null;

    let elevMountedNewVolume = false;
    const volumePatch = {
      driveLetter: nextDrive,
      sizeGB: nextSizeGB,
      dynamic: nextDynamic,
      blockSizeExp: nextBlockExp,
      label: nextLabel,
      defenderExclusion: nextDefender,
    };

    return withPendingJob(
      {
        action: 'Rebuild',
        targetDriveLetter: nextDrive,
        scope: 'volume',
        ramRoot: oldRamRoot,
        nextState: 'rebuilding',
        emitProgress: true,
        rollbackConfig: createVolumeRollbackConfig({
          getMountedNewVolume: () => elevMountedNewVolume,
          mountedVolumePatch: volumePatch,
          mountedBuildPatch: nextBuild,
        }),
      },
      async ({ prevCfg }) => {
        const wantsWipe = migrationMode === 'wipe' || migrationMode === 'none' || preserveData === false;
        const prevDrive = prevCfg.volume.driveLetter;
        const prevMounted = Boolean(prevDrive && fs.existsSync(`${prevDrive}:\\`));
        const tempRelPath = prevCfg.build.rootSubfolder ? `${prevCfg.build.rootSubfolder}\\temp` : 'temp';

        let psMigrationMode = 'None';
        let stagingDir = '';

        if (!wantsWipe && prevMounted) {
          const isDriverUpgrade = Boolean(trustPre?.cleanReinstall);
          const plan = await doProbeMigration({
            targetDriveLetter: nextDrive,
            sizeGB: nextSizeGB,
            dynamic: nextDynamic,
            blockSizeExp: nextBlockExp,
            isDriverUpgrade,
          });
          if (plan?.hasUserData) {
            const requestedMode =
              isDriverUpgrade && (migrationMode === '' || migrationMode === 'auto' || migrationMode === 'in-ram')
                ? 'on-disk'
                : migrationMode;

            if (requestedMode === 'on-disk') {
              if (!plan.onDisk?.eligible || !plan.onDisk?.stagingBase) {
                const err = conflictError(
                  plan.onDisk?.reason || 'No eligible persistent on-disk staging directory is available.'
                );
                err.code = 'MIGRATION_CONFIRM_REQUIRED';
                err.migrationPlan = plan;
                throw err;
              }
              psMigrationMode = 'OnDisk';
              stagingDir = plan.onDisk.stagingBase;
            } else if (requestedMode === 'in-ram') {
              if (!plan.inRamEligible) {
                const err = conflictError(plan.inRamReason || 'In-RAM migration is not eligible.');
                err.code = 'MIGRATION_CONFIRM_REQUIRED';
                err.migrationPlan = plan;
                throw err;
              }
              await ensureVmCommitHeadroom(
                { setJobProgress, doWarmupVmMemory },
                { action: 'Rebuild', neededMB: plan.neededMB, plan }
              );
              psMigrationMode = 'TempRamDisk';
            } else {
              // 'auto' or omitted
              if (plan.inRamEligible) {
                await ensureVmCommitHeadroom(
                  { setJobProgress, doWarmupVmMemory },
                  { action: 'Rebuild', neededMB: plan.neededMB, plan }
                );
                psMigrationMode = 'TempRamDisk';
              } else if (plan.onDisk?.eligible && plan.onDisk?.stagingBase) {
                psMigrationMode = 'OnDisk';
                stagingDir = plan.onDisk.stagingBase;
              } else {
                const err = conflictError(
                  plan.inRamReason || plan.onDisk?.reason || 'Insufficient headroom for data migration.'
                );
                err.code = 'MIGRATION_CONFIRM_REQUIRED';
                err.migrationPlan = plan;
                throw err;
              }
            }
          }
        }

        setJobProgress({
          action: 'Rebuild',
          phase: 'rebuilding',
          message: `Rebuilding RAMDisk ${nextDrive}:\\…`,
        });

        const psArgs = [
          '-Action',
          'Rebuild',
          '-DriveLetter',
          nextDrive,
          '-OldDriveLetter',
          prevDrive || nextDrive,
          '-Label',
          nextLabel,
          '-SizeGB',
          String(nextSizeGB),
          '-Dynamic',
          nextDynamic ? '1' : '0',
          '-BlockSizeExp',
          String(nextBlockExp),
          '-WaitTimeoutSec',
          '30',
          '-UserSid',
          userSid,
          '-SetDefenderExclusion',
          sys?.defenderAvailable && nextDefender ? '1' : '0',
          '-MigrationMode',
          psMigrationMode,
        ];
        if (psMigrationMode === 'OnDisk' && stagingDir) {
          psArgs.push('-StagingDir', stagingDir);
        }
        if (prevDrive) {
          psArgs.push('-TempRelPath', tempRelPath);
          if (prevCfg.volume.sizeGB >= 1) {
            psArgs.push('-OldSizeGB', String(prevCfg.volume.sizeGB));
          }
        }
        if (dismountOtherAimDisks) {
          psArgs.push('-DismountOtherAimDisks');
        }

        return withAcquiredAimInstaller(
          { installer, downloadsDir },
          {
            acquire: Boolean(trustPre?.cleanReinstall),
            aimSource: trustPre?.aimSource,
            allowUnpinned: trustPre?.allowUnpinnedInstaller,
            affectedDisks: trustPre?.affectedDisks || [],
            alreadyInstalled: true,
          },
          async (installerInfo) => {
            if (installerInfo) {
              psArgs.push(
                '-InstallerPath',
                installerInfo.installerPath,
                '-ExpectedSha256',
                installerInfo.sha256,
                '-CleanReinstall'
              );
              if (!installerInfo.isPinned) {
                psArgs.push('-AllowUnpinnedInstaller');
              }
            } else if (trustPre?.refreshTrustedAimHashes) {
              psArgs.push('-RefreshTrustedAimHashes', '-ExpectedInstalledDigest', trustPre.expectedInstalledDigest);
            }
            if (forceDismount || trustPre?.forceDismount) psArgs.push('-ForceDismount');

            const reason = buildElevatedReason(`Rebuild RAMDisk ${nextDrive}:\\`, {
              cleanReinstall: Boolean(trustPre?.cleanReinstall),
              affectedDiskLetters: (trustPre?.affectedDisks || []).map((d) => d.driveLetter),
              allowUnpinnedInstaller: Boolean(installerInfo && !installerInfo.isPinned),
              installerSha256: installerInfo?.sha256 || '',
              refreshTrustedAimHashes: Boolean(trustPre?.refreshTrustedAimHashes),
              expectedInstalledDigest: trustPre?.expectedInstalledDigest || '',
              changedSummary: trustPre?.changedSummary || [],
            });
            const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
              actionName: 'rebuild',
              uninstallDriver: false,
              requiresCatalogSync: Boolean(installerInfo?.requiresCatalogSync),
              bestEffortCatalogSync: Boolean(installerInfo?.bestEffortCatalogSync),
              targetVersion: installerInfo?.matchedTrustedVersion || installerInfo?.version || null,
            });
            assertElevatedOk(elevRes, { onError: setLastErrorBanner });

            const newRamRoot = computeRamRoot(nextDrive, nextBuild.rootSubfolder);
            const previousDriveLetter =
              typeof prevCfg.volume.driveLetter === 'string' && prevCfg.volume.driveLetter.trim()
                ? prevCfg.volume.driveLetter.trim().toUpperCase()
                : null;

            return finalizeVolumeOperation(opCtx, {
              action: 'Rebuild',
              rebootRequired: elevRes.rebootRequired,
              driveLetter: nextDrive,
              rootSubfolder: nextBuild.rootSubfolder,
              ccacheMaxSizeMB: nextBuild.ccacheMaxSizeMB,
              generateManualReadme: nextBuild.generateManualReadme,
              tier: 'rebuild',
              onMountedChange: (v) => {
                elevMountedNewVolume = v;
              },
              onBeforeLayout: subfolderChanged
                ? () =>
                    moveSubfoldersOnVolume(nextDrive, prevCfg.build.rootSubfolder, nextBuild.rootSubfolder, {
                      skipTemp: true,
                    })
                : null,
              oldDriveLetterForRefresh: prevCfg.volume.driveLetter,
              relink: oldRamRoot ? { oldRamRoot, newRamRoot } : null,
              buildPendingPostRebootMount: () => ({
                driveLetter: nextDrive,
                previousDriveLetter,
                sizeGB: nextSizeGB,
                dynamic: nextDynamic,
                blockSizeExp: nextBlockExp,
                label: nextLabel,
                defenderExclusion: nextDefender,
                createdAt: new Date().toISOString(),
              }),
              buildVolumePatch: () => ({
                ...volumePatch,
                ...(installerInfo?.version ? { aimVersion: installerInfo.version } : {}),
              }),
              buildBuildPatch: () => nextBuild,
            });
          }
        );
      }
    );
  }

  async function applyTier1InstantSettings({
    cfg,
    sys,
    nextDefender,
    nextBuild,
    defenderChanged,
    subfolderChanged,
    buildChanged,
  }) {
    if (subfolderChanged && cfg.volume.driveLetter) {
      await runMoveRootSubfolder(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild, {
        checkBeforeJob: true,
      });
    } else if (buildChanged) {
      if (cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
        const ramRoot = computeRamRoot(cfg.volume.driveLetter, nextBuild.rootSubfolder);
        syncCcacheConf(ramRoot, nextBuild.ccacheMaxSizeMB);
      }
      await configStore.updateConfigAtomic((fresh) => ({
        ...fresh,
        build: nextBuild,
      }));
    }

    let appliedTier = 'instant';
    if (defenderChanged && sys?.defenderAvailable) {
      await applyAndSaveDefenderExclusion(cfg.volume.driveLetter, nextDefender);
      appliedTier = 'security';
    }

    if ((subfolderChanged && cfg.volume.driveLetter) || (defenderChanged && sys?.defenderAvailable)) {
      setJobProgress({
        action: defenderChanged && sys?.defenderAvailable ? 'SetDefenderExclusion' : 'MoveRootSubfolder',
        phase: 'finalizing',
        elevatedState: null,
        message: 'Refreshing environment state…',
      });
    }
    const snap = await buildStateSnapshot({ refreshScan: true });
    finalizeUiJobSnapshot(snap);
    return { ok: true, tier: appliedTier, state: snap };
  }

  async function applySettings(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot apply settings while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }

    const sys = scanner.getCachedSystemProbe() || (await scanner.detectSystemEnvironment());
    const validated = validateApplySettings(rawPayload, cfg, sys);
    const {
      nextDrive,
      nextSizeGB,
      nextDynamic,
      nextBlockExp,
      nextLabel,
      nextBuild,
    } = validated;

    const driveChanged = nextDrive !== cfg.volume.driveLetter;
    const labelChanged = nextLabel !== cfg.volume.label;
    const geometryChanged =
      nextSizeGB !== cfg.volume.sizeGB ||
      nextDynamic !== cfg.volume.dynamic ||
      nextBlockExp !== cfg.volume.blockSizeExp;
    const volumeChanged = driveChanged || labelChanged || geometryChanged;

    const defenderChanged = Boolean(sys?.defenderAvailable) && validated.nextDefender !== cfg.volume.defenderExclusion;
    const subfolderChanged = nextBuild.rootSubfolder !== cfg.build.rootSubfolder;
    const buildChanged = JSON.stringify(nextBuild) !== JSON.stringify(cfg.build);

    if (volumeChanged && cfg.ownershipMode === 'adopted') {
      throw conflictError('Adopted RAMDisk volume settings are locked. Click "Take Over / Manage Volume" first.');
    }

    const phaseCtx = {
      rawPayload,
      cfg,
      sys,
      ...validated,
      driveChanged,
      labelChanged,
      geometryChanged,
      defenderChanged,
      subfolderChanged,
      buildChanged,
    };

    const tier2 = await applyTier2InPlaceVolumeEdit(phaseCtx);
    if (tier2.handled) {
      return tier2.result;
    }

    if (volumeChanged) {
      return applyTier3RebuildVolume({
        ...phaseCtx,
        precomputedTrustPre: tier2.precomputedTrustPre,
      });
    }

    return applyTier1InstantSettings(phaseCtx);
  }

  return { applySettings };
}
