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
import { isSubPath, isVolumeWritable } from '../fsSafe.mjs';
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
    const minFreePct = Number.isInteger(Number(params?.minFreePct))
      ? Math.min(20, Math.max(5, Number(params.minFreePct)))
      : 10;
    return createDefaultMigrationPlan('', {
      directMoveNeededMB: params?.dynamic ? 0 : Number(params?.sizeGB || 4) * 1024 + 512,
      inRamEligible: !params?.isDriverUpgrade,
      minFreePct,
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
    // Tier 1 / 2a: Combined in-place settings via single High-IL ApplyInPlaceSettings call
    if (!driveChanged && !geometryChanged) {
      const needsLabel = labelChanged;
      const needsSubfolder = Boolean(subfolderChanged && cfg.volume.driveLetter);
      const needsDefender = Boolean(defenderChanged && sys?.defenderAvailable && cfg.volume.driveLetter);
      const needsElevation = needsLabel || needsSubfolder || needsDefender;

      if (!needsElevation) {
        return { handled: false, precomputedTrustPre: null };
      }

      if (!cfg.volume.driveLetter) {
        throw conflictError('Cannot apply volume settings: no managed RAMDisk drive letter is configured.');
      }

      const driveLetter = cfg.volume.driveLetter;
      const driveRoot = `${driveLetter}:\\`;
      if (needsSubfolder) {
        if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
          throw conflictError(
            `Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`
          );
        }
        validateSubfolderNoOverlap(driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
      }

      const userSid = await resolveCurrentUserSidOrThrow(elevatedClient);
      const executeApplyInPlace = async (activeCfg) => {
        const oldSub = activeCfg.build.rootSubfolder || '';
        const newSub = nextBuild.rootSubfolder || '';
        const oldRamRoot = computeRamRoot(driveLetter, oldSub);
        const newRamRoot = computeRamRoot(driveLetter, newSub);
        const psArgs = [
          '-Action',
          'ApplyInPlaceSettings',
          '-DriveLetter',
          driveLetter,
          '-UserSid',
          userSid,
        ];
        const reasonParts = [];
        if (needsLabel) {
          psArgs.push('-Label', nextLabel);
          reasonParts.push(`label '${nextLabel}'`);
        }
        if (needsSubfolder) {
          const oldTempRel = oldSub ? `${oldSub}\\temp` : 'temp';
          const newTempRel = newSub ? `${newSub}\\temp` : 'temp';
          psArgs.push('-TempRelPath', oldTempRel, '-NewTempRelPath', newTempRel);
          reasonParts.push(`rootSubfolder '${oldSub || '\\'}' -> '${newSub || '\\'}'`);
        }
        if (needsDefender) {
          psArgs.push('-SetDefenderExclusion', nextDefender ? '1' : '0');
          reasonParts.push(`Defender exclusion ${nextDefender ? 'on' : 'off'}`);
        }

        setJobProgress({
          action: 'ApplyInPlaceSettings',
          phase: 'applying',
          message: needsSubfolder
            ? 'Relocating RAMDisk directories & applying settings (High IL)…'
            : needsLabel
              ? 'Updating volume label (High IL)…'
              : 'Updating Windows Defender RAMDisk exclusion…',
        });

        const reason = buildElevatedReason(
          `Apply in-place settings on ${driveLetter}:\\ (${reasonParts.join(', ')})`,
          {}
        );
        const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
          actionName: 'apply-in-place-settings',
          uninstallDriver: false,
          requiresCatalogSync: false,
        });
        assertElevatedOk(elevRes, { onError: setLastErrorBanner });

        if (needsLabel && fs.existsSync(driveRoot)) {
          setJobProgress({
            action: 'ApplyInPlaceSettings',
            phase: 'refreshing-explorer',
            elevatedState: null,
            message: 'Refreshing Explorer drive cache…',
          });
          await elevatedClient.refreshWindowsExplorerVolumeCache(driveLetter);
        }

        if (needsSubfolder) {
          ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
          if (hasExistingTrackedProjects(configStore)) {
            setJobProgress({
              action: 'ApplyInPlaceSettings',
              phase: 'relinking',
              elevatedState: null,
              message: 'Relinking tracked project junctions…',
            });
          }
          await runPsProjectJunctionHelper('relink-all', {
            oldRamRoot,
            newRamRoot,
            generateManualReadme: nextBuild.generateManualReadme,
          });
        } else if (buildChanged && fs.existsSync(driveRoot)) {
          syncCcacheConf(computeRamRoot(driveLetter, nextBuild.rootSubfolder), nextBuild.ccacheMaxSizeMB);
        }

        setJobProgress({
          action: 'ApplyInPlaceSettings',
          phase: 'saving',
          elevatedState: null,
          message: 'Saving configuration…',
        });
        await configStore.updateConfigAtomic((fresh) => ({
          ...fresh,
          ...(needsSubfolder ? { pendingJob: null } : {}),
          ...(needsLabel || needsDefender
            ? {
                volume: {
                  ...fresh.volume,
                  ...(needsLabel ? { label: nextLabel } : {}),
                  ...(needsDefender ? { defenderExclusion: nextDefender } : {}),
                },
              }
            : {}),
          ...(buildChanged ? { build: nextBuild } : {}),
        }));
      };

      if (needsSubfolder) {
        const oldRamRoot = computeRamRoot(driveLetter, cfg.build.rootSubfolder);
        await withPendingJob(
          {
            action: 'ApplyInPlaceSettings',
            targetDriveLetter: driveLetter,
            scope: 'volume',
            ramRoot: oldRamRoot,
            emitProgress: true,
          },
          async ({ prevCfg }) => executeApplyInPlace(prevCfg)
        );
      } else {
        await executeApplyInPlace(cfg);
      }

      setJobProgress({
        action: 'ApplyInPlaceSettings',
        phase: 'finalizing',
        elevatedState: null,
        message: 'Refreshing environment state…',
      });
      const snap = await buildStateSnapshot({ refreshScan: true });
      finalizeUiJobSnapshot(snap);
      return {
        handled: true,
        result: {
          ok: true,
          tier: needsLabel || needsSubfolder ? 'in-place' : 'security',
          state: snap,
        },
      };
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
          minFreePct: nextBuild.lowSpaceWarnPct,
        });
        if (prePlan && prePlan.directMoveEligible === false && prePlan.inRamEligible) {
          return { handled: false, precomputedTrustPre: trustPre };
        }
      }

      const oldRamRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder);
      const tempRelPath = cfg.build.rootSubfolder ? `${cfg.build.rootSubfolder}\\temp` : 'temp';
      const newTempRelPath = nextBuild.rootSubfolder ? `${nextBuild.rootSubfolder}\\temp` : 'temp';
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
            minFreePct: nextBuild.lowSpaceWarnPct,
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
            '-NewTempRelPath',
            newTempRelPath,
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
            oldDriveLetterForRefresh: prevCfg.volume.driveLetter,
            relink: oldRamRoot ? { oldRamRoot, newRamRoot } : null,
            buildPendingPostRebootMount: () => ({
              driveLetter: nextDrive,
              previousDriveLetter: prevCfg.volume.driveLetter.toUpperCase(),
              previousRootSubfolder: prevCfg.build.rootSubfolder || '',
              rootSubfolder: nextBuild.rootSubfolder || '',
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
        const newTempRelPath = nextBuild.rootSubfolder ? `${nextBuild.rootSubfolder}\\temp` : 'temp';

        let psMigrationMode = 'None';
        let stagingDir = '';

        if (!wantsWipe && prevMounted) {
          const isDriverUpgrade = Boolean(trustPre?.cleanReinstall);
          if (!isDriverUpgrade) {
            const plan = await doProbeMigration({
              targetDriveLetter: nextDrive,
              sizeGB: nextSizeGB,
              dynamic: nextDynamic,
              blockSizeExp: nextBlockExp,
              isDriverUpgrade: false,
              minFreePct: nextBuild.lowSpaceWarnPct,
            });
            if (plan?.hasUserData) {
              if (plan.fitsInNewSize === false) {
                const err = conflictError(
                  plan.inRamReason ||
                    plan.onDisk?.reason ||
                    'Target RAMDisk size cannot fit existing data with required free headroom.'
                );
                err.code = 'MIGRATION_CONFIRM_REQUIRED';
                err.migrationPlan = plan;
                throw err;
              }
              if (migrationMode === 'on-disk') {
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
              } else if (migrationMode === 'in-ram') {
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
          '-TempRelPath',
          tempRelPath,
          '-NewTempRelPath',
          newTempRelPath,
        ];
        if (psMigrationMode === 'OnDisk' && stagingDir) {
          psArgs.push('-StagingDir', stagingDir);
        }
        if (prevDrive && prevCfg.volume.sizeGB >= 1) {
          psArgs.push('-OldSizeGB', String(prevCfg.volume.sizeGB));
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
              oldDriveLetterForRefresh: prevCfg.volume.driveLetter,
              relink: oldRamRoot ? { oldRamRoot, newRamRoot } : null,
              buildPendingPostRebootMount: () => ({
                driveLetter: nextDrive,
                previousDriveLetter,
                previousRootSubfolder: prevCfg.build.rootSubfolder || '',
                rootSubfolder: nextBuild.rootSubfolder || '',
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
    nextBuild,
    buildChanged,
  }) {
    if (buildChanged) {
      if (cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
        const ramRoot = computeRamRoot(cfg.volume.driveLetter, nextBuild.rootSubfolder);
        syncCcacheConf(ramRoot, nextBuild.ccacheMaxSizeMB);
      }
      await configStore.updateConfigAtomic((fresh) => ({
        ...fresh,
        build: nextBuild,
      }));
    }

    const snap = await buildStateSnapshot({ refreshScan: true });
    finalizeUiJobSnapshot(snap);
    return { ok: true, tier: 'instant', state: snap };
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

  async function repairVolumeAcl() {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot repair permissions while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }
    if (cfg.state !== 'active') {
      throw conflictError('RAMDisk must be active to repair permissions.');
    }
    if (cfg.ownershipMode !== 'managed') {
      throw conflictError('Adopted RAMDisk permissions are not managed by Cached RAM Build.');
    }
    const driveLetter = cfg.volume.driveLetter;
    const driveRoot = driveLetter ? `${driveLetter}:\\` : null;
    if (!driveLetter || !fs.existsSync(driveRoot)) {
      throw conflictError(`RAMDisk '${driveRoot || ''}' is not mounted.`);
    }
    const elev = elevatedClient.getPublicElevatedExecPrereq();
    if (!elev?.ready) {
      throw conflictError(elev?.remediation || 'Elevated Execution is not ready.');
    }

    const userSid = await resolveCurrentUserSidOrThrow(elevatedClient);
    const rootSub = cfg.build.rootSubfolder || '';
    const tempRelPath = rootSub ? `${rootSub}\\temp` : 'temp';
    const ramRoot = computeRamRoot(driveLetter, rootSub);

    setJobProgress({
      action: 'InitVolumeAcl',
      phase: 'repairing',
      message: `Repairing RAMDisk permissions on ${driveLetter}:\\ (High IL)…`,
    });

    const reason = buildElevatedReason(
      `Repair RAMDisk steady-state ACLs and boot auto-initialization on ${driveLetter}:\\`,
      {}
    );
    const psArgs = [
      '-Action',
      'InitVolumeAcl',
      '-DriveLetter',
      driveLetter,
      '-UserSid',
      userSid,
      '-TempRelPath',
      tempRelPath,
      '-RegisterBootHook',
    ];
    const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
      actionName: 'repair-volume-acl',
      uninstallDriver: false,
      requiresCatalogSync: false,
    });
    assertElevatedOk(elevRes, { onError: setLastErrorBanner });

    const bootHookSkippedCimOnly =
      Array.isArray(elevRes?.stdoutLines) &&
      elevRes.stdoutLines.some((l) => String(l).includes('BOOT_HOOK_SKIPPED=CIM_ONLY'));

    ensureRamRootLayout(ramRoot, cfg.build.ccacheMaxSizeMB);

    setJobProgress({
      action: 'InitVolumeAcl',
      phase: 'finalizing',
      elevatedState: null,
      message: 'Refreshing environment state…',
    });
    const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
    finalizeUiJobSnapshot(snap);

    return {
      ok: true,
      state: snap,
      ...(bootHookSkippedCimOnly
        ? {
            warning:
              'Live permissions were repaired, but AIM registry persistence is missing. Run Remount or Rebuild to enable boot auto-initialization.',
          }
        : {}),
    };
  }

  return { applySettings, repairVolumeAcl };
}
