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
import { buildElevatedReason, formatElevatedFailure } from '../elevatedClient.mjs';
import { buildPinnedUnavailablePlan, preflightInstalledAimTrust } from './trustPreflight.mjs';

const MANAGED_SUBDIRS = ['builds', 'cache', 'temp', 'plugins'];
const RESTORE_SUBDIRS = ['builds', 'cache', 'plugins'];

export function createSettingsActions({
  downloadsDir,
  configStore,
  scanner,
  installer,
  elevatedClient,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  setJobProgress,
  finalizeUiJobSnapshot,
  setLastErrorBanner,
  probeMigration = null,
  warmupVmMemory = null,
}) {
  function hasExistingTrackedProjects() {
    const store = configStore.readProjectsSync();
    return Object.values(store.projects).some((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
  }

  async function doProbeMigration(params) {
    if (typeof probeMigration === 'function') {
      return probeMigration(params);
    }
    return {
      userDataBytes: 0,
      hasUserData: false,
      neededMB: 0,
      directMoveNeededMB: params?.dynamic ? 0 : (Number(params?.sizeGB || 4) * 1024) + 512,
      estimatedWriteMB: 0,
      freeCommitMB: 8192,
      totalPhysMB: 8192,
      vmDynamicMemoryEnabled: false,
      maxMemoryMB: 0,
      potentialHeadroomMB: 8192,
      tempRamDriveLetter: 'Z',
      fitsInNewSize: true,
      inRamEligible: !params?.isDriverUpgrade,
      inRamReason: '',
      needsVmWarmup: false,
      directMoveEligible: true,
      onDisk: { eligible: false, stagingBase: null, stagingDrive: null, freeBytes: 0, estimatedWriteMB: 0, reason: '' },
    };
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
    for (const sub of MANAGED_SUBDIRS) {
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
    const elevRes = await elevatedClient.invokeElevatedProvisioner('Update Windows Defender RAMDisk Exclusion', psArgs);
    if (!elevRes.ok) {
      const err = new Error(formatElevatedFailure(elevRes));
      err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
      err.exitCode = elevRes.exitCode;
      err.outcome = elevRes.outcome;
      setLastErrorBanner(err.message);
      throw err;
    }
  }

  async function applySettings(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot apply settings while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }

    const sys = scanner.getCachedSystemProbe() || (await scanner.detectSystemEnvironment());
    const {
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
    } = validateApplySettings(rawPayload, cfg, sys);

    const driveChanged = nextDrive !== cfg.volume.driveLetter;
    const labelChanged = nextLabel !== cfg.volume.label;
    const geometryChanged =
      nextSizeGB !== cfg.volume.sizeGB ||
      nextDynamic !== cfg.volume.dynamic ||
      nextBlockExp !== cfg.volume.blockSizeExp;
    const volumeChanged = driveChanged || labelChanged || geometryChanged;

    const defenderChanged = Boolean(sys?.defenderAvailable) && nextDefender !== cfg.volume.defenderExclusion;
    const subfolderChanged = nextBuild.rootSubfolder !== cfg.build.rootSubfolder;
    const buildChanged = JSON.stringify(nextBuild) !== JSON.stringify(cfg.build);

    if (volumeChanged && cfg.ownershipMode === 'adopted') {
      throw conflictError('Adopted RAMDisk volume settings are locked. Click "Take Over / Manage Volume" first.');
    }

    // Tier 2: In-place Volume Label Change (labelChanged && !driveChanged && !geometryChanged)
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
        psArgs
      );
      if (!elevRes.ok) {
        const err = new Error(formatElevatedFailure(elevRes));
        err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
        err.exitCode = elevRes.exitCode;
        err.outcome = elevRes.outcome;
        setLastErrorBanner(err.message);
        throw err;
      }

      if (fs.existsSync(`${cfg.volume.driveLetter}:\\`)) {
        await elevatedClient.refreshWindowsExplorerVolumeCache(cfg.volume.driveLetter);
      }

      if (subfolderChanged) {
        const { oldRamRoot, newRamRoot } = validateSubfolderNoOverlap(
          cfg.volume.driveLetter,
          cfg.build.rootSubfolder,
          nextBuild.rootSubfolder
        );
        await withPendingJob(
          {
            action: 'MoveRootSubfolder',
            targetDriveLetter: cfg.volume.driveLetter,
            scope: 'volume',
            ramRoot: oldRamRoot,
            emitProgress: true,
          },
          async () => {
            const driveRoot = `${cfg.volume.driveLetter}:\\`;
            if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
              throw conflictError(
                `Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`
              );
            }
            setJobProgress({
              action: 'MoveRootSubfolder',
              phase: 'moving',
              message: 'Moving RAMDisk directories…',
            });
            moveSubfoldersOnVolume(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
            ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
            if (hasExistingTrackedProjects()) {
              setJobProgress({
                action: 'MoveRootSubfolder',
                phase: 'relinking',
                message: 'Relinking tracked project junctions…',
              });
            }
            await runPsProjectJunctionHelper('relink-all', {
              oldRamRoot,
              newRamRoot,
              generateManualReadme: nextBuild.generateManualReadme,
            });
            setJobProgress({
              action: 'MoveRootSubfolder',
              phase: 'saving',
              message: 'Saving configuration…',
            });
            await configStore.updateConfigAtomic((fresh) => ({
              ...fresh,
              pendingJob: null,
              volume: { ...fresh.volume, label: nextLabel },
              build: nextBuild,
            }));
          }
        );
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
        await applyDefenderExclusion(cfg.volume.driveLetter, nextDefender);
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

      setJobProgress({
        action: 'SetVolumeLabel',
        phase: 'finalizing',
        elevatedState: null,
        message: 'Refreshing environment state…',
      });
      const snap = await buildStateSnapshot({ refreshScan: true });
      finalizeUiJobSnapshot(snap);
      return { ok: true, tier: 'in-place', state: snap };
    }

    // Tier 2 / Tier 3: Drive-letter-only move or Geometry Rebuild
    let precomputedTrustPre = null;
    const explicitFallbackRebuild =
      migrationMode === 'on-disk' || migrationMode === 'wipe' || migrationMode === 'none' || preserveData === false;

    if (driveChanged && !geometryChanged && cfg.volume.driveLetter && !explicitFallbackRebuild) {
      if (subfolderChanged) {
        validateSubfolderNoOverlap(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
      }
      if (!nextDynamic && sys?.maxStaticSizeGB && nextSizeGB > sys.maxStaticSizeGB) {
        throw badRequest(`Static size ${nextSizeGB} GB exceeds safe virtual commit (${sys.maxStaticSizeGB} GB).`);
      }
      const userSid = await elevatedClient.resolveCurrentUserSid();
      if (!userSid) {
        throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
      }

      const trustPre = await preflightInstalledAimTrust(scanner, rawPayload, {
        installer,
        configStore,
        actionName: 'move-drive-letter',
        jobAction: 'MoveDriveLetter',
        setJobProgress,
      });

      if (trustPre?.cleanReinstall) {
        precomputedTrustPre = trustPre;
      } else {
        let fallbackToTwoCopyInRam = false;
        if (confirmRebuild && migrationMode === 'in-ram') {
          const prePlan = await doProbeMigration({
            targetDriveLetter: nextDrive,
            sizeGB: nextSizeGB,
            dynamic: nextDynamic,
            blockSizeExp: nextBlockExp,
            isDriverUpgrade: false,
          });
          if (prePlan && prePlan.directMoveEligible === false && prePlan.inRamEligible) {
            fallbackToTwoCopyInRam = true;
            precomputedTrustPre = trustPre;
          }
        }

        if (!fallbackToTwoCopyInRam) {
          const oldRamRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder);
          const tempRelPath = cfg.build.rootSubfolder ? `${cfg.build.rootSubfolder}\\temp` : 'temp';
          let elevMountedNewVolume = false;

          return withPendingJob(
          {
            action: 'MoveDriveLetter',
            targetDriveLetter: nextDrive,
            scope: 'volume',
            ramRoot: fs.existsSync(`${cfg.volume.driveLetter}:\\`) ? oldRamRoot : null,
            nextState: 'rebuilding',
            emitProgress: true,
            rollbackConfig: (fresh, prevCfg) => {
              if (elevMountedNewVolume) {
                return {
                  ...prevCfg,
                  state: 'active',
                  pendingJob: null,
                  pendingPostRebootMount: null,
                  volume: {
                    ...prevCfg.volume,
                    driveLetter: nextDrive,
                    sizeGB: nextSizeGB,
                    dynamic: nextDynamic,
                    blockSizeExp: nextBlockExp,
                    label: nextLabel,
                    defenderExclusion: nextDefender,
                  },
                  build: nextBuild,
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
            },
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

            if (plan?.vmDynamicMemoryEnabled && Number(plan?.freeCommitMB ?? 0) < directMoveNeededMB) {
              setJobProgress({
                action: 'MoveDriveLetter',
                phase: 'vm-warmup',
                message: 'Warming up VM dynamic memory…',
              });
              const warmupRes = await doWarmupVmMemory(directMoveNeededMB);
              const finalFree = Number(warmupRes?.finalFreeCommitMB ?? 0);
              if (!warmupRes?.ok || finalFree < directMoveNeededMB) {
                const err = conflictError(
                  warmupRes?.reason ||
                    `VM dynamic memory warmup stalled (${finalFree} MiB available, ${directMoveNeededMB} MiB needed).`
                );
                err.code = 'VM_WARMUP_STALLED';
                err.migrationPlan = { ...plan, freeCommitMB: finalFree };
                throw err;
              }
            }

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

            const reason = buildElevatedReason(
              `Move RAMDisk ${prevCfg.volume.driveLetter}:\\ to ${nextDrive}:\\`,
              {
                refreshTrustedAimHashes: Boolean(trustPre?.refreshTrustedAimHashes),
                expectedInstalledDigest: trustPre?.expectedInstalledDigest || '',
                changedSummary: trustPre?.changedSummary || [],
              }
            );
            const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs);
            if (!elevRes.ok) {
              const err = new Error(formatElevatedFailure(elevRes));
              err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
              err.exitCode = elevRes.exitCode;
              err.outcome = elevRes.outcome;
              setLastErrorBanner(err.message);
              throw err;
            }

            const newRamRoot = computeRamRoot(nextDrive, nextBuild.rootSubfolder);
            if (elevRes.rebootRequired) {
              scanner.setRebootRequiredWhileMounted(Boolean(fs.existsSync(`${nextDrive}:\\`)));
              const pendingPostRebootMount = {
                driveLetter: nextDrive,
                previousDriveLetter: prevCfg.volume.driveLetter.toUpperCase(),
                sizeGB: nextSizeGB,
                dynamic: nextDynamic,
                blockSizeExp: nextBlockExp,
                label: nextLabel,
                defenderExclusion: nextDefender,
                createdAt: new Date().toISOString(),
              };
              setJobProgress({
                action: 'MoveDriveLetter',
                phase: 'saving',
                elevatedState: null,
                message: 'Saving configuration…',
              });
              await configStore.updateConfigAtomic((fresh) => ({
                ...fresh,
                state: 'reboot_required',
                pendingJob: null,
                pendingPostRebootMount,
                volume: {
                  ...fresh.volume,
                  driveLetter: nextDrive,
                  sizeGB: nextSizeGB,
                  dynamic: nextDynamic,
                  blockSizeExp: nextBlockExp,
                  label: nextLabel,
                  defenderExclusion: nextDefender,
                },
                build: nextBuild,
              }));
            } else {
              scanner.setRebootRequiredWhileMounted(false);
              const nextDriveRoot = `${nextDrive}:\\`;
              if (fs.existsSync(nextDriveRoot)) {
                elevMountedNewVolume = isVolumeWritable(nextDriveRoot);
                if (subfolderChanged) {
                  moveSubfoldersOnVolume(nextDrive, prevCfg.build.rootSubfolder, nextBuild.rootSubfolder, {
                    skipTemp: true,
                  });
                }
                ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
                setJobProgress({
                  action: 'MoveDriveLetter',
                  phase: 'refreshing-explorer',
                  elevatedState: null,
                  message: 'Refreshing Explorer drive cache…',
                });
                await elevatedClient.refreshWindowsExplorerVolumeCache(nextDrive, prevCfg.volume.driveLetter);
                if (oldRamRoot) {
                  if (hasExistingTrackedProjects()) {
                    setJobProgress({
                      action: 'MoveDriveLetter',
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
                }
              }
              setJobProgress({
                action: 'MoveDriveLetter',
                phase: 'saving',
                elevatedState: null,
                message: 'Saving configuration…',
              });
              await configStore.updateConfigAtomic((fresh) => ({
                ...fresh,
                state: elevMountedNewVolume ? 'active' : 'unmounted',
                pendingJob: null,
                pendingPostRebootMount: null,
                volume: {
                  ...fresh.volume,
                  driveLetter: nextDrive,
                  sizeGB: nextSizeGB,
                  dynamic: nextDynamic,
                  blockSizeExp: nextBlockExp,
                  label: nextLabel,
                  defenderExclusion: nextDefender,
                },
                build: nextBuild,
              }));
            }

            setJobProgress({
              action: 'MoveDriveLetter',
              phase: 'finalizing',
              elevatedState: null,
              message: 'Refreshing environment state…',
            });
            const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
            finalizeUiJobSnapshot(snap);
            return { ok: true, tier: 'in-place', rebootRequired: elevRes.rebootRequired, state: snap };
          }
        );
        }
      }
    }

    // Tier 3: Unified Rebuild Migration Pipeline (geometryChanged or fallback from drive move)
    if (volumeChanged) {
      if (!confirmRebuild && !precomputedTrustPre?.cleanReinstall) {
        throw badRequest('Volume setting changes require confirmRebuild: true.');
      }
      if (!nextDynamic && sys?.maxStaticSizeGB && nextSizeGB > sys.maxStaticSizeGB) {
        throw badRequest(`Static size ${nextSizeGB} GB exceeds safe virtual commit (${sys.maxStaticSizeGB} GB).`);
      }
      if (subfolderChanged && cfg.volume.driveLetter) {
        validateSubfolderNoOverlap(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);
      }
      const userSid = await elevatedClient.resolveCurrentUserSid();
      if (!userSid) {
        throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
      }
      const trustPre =
        precomputedTrustPre ||
        (await preflightInstalledAimTrust(scanner, rawPayload, {
          installer,
          configStore,
          actionName: 'rebuild',
          jobAction: 'Rebuild',
          setJobProgress,
        }));
      const oldRamRoot = cfg.volume.driveLetter
        ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder)
        : null;

      let elevMountedNewVolume = false;
      return withPendingJob(
        {
          action: 'Rebuild',
          targetDriveLetter: nextDrive,
          scope: 'volume',
          ramRoot: oldRamRoot,
          nextState: 'rebuilding',
          emitProgress: true,
          rollbackConfig: (fresh, prevCfg) => {
            if (elevMountedNewVolume) {
              return {
                ...prevCfg,
                state: 'active',
                pendingJob: null,
                pendingPostRebootMount: null,
                volume: {
                  ...prevCfg.volume,
                  driveLetter: nextDrive,
                  sizeGB: nextSizeGB,
                  dynamic: nextDynamic,
                  blockSizeExp: nextBlockExp,
                  label: nextLabel,
                  defenderExclusion: nextDefender,
                },
                build: nextBuild,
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
          },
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
                if (plan.vmDynamicMemoryEnabled && Number(plan.freeCommitMB ?? 0) < Number(plan.neededMB ?? 0)) {
                  setJobProgress({
                    action: 'Rebuild',
                    phase: 'vm-warmup',
                    message: 'Warming up VM dynamic memory…',
                  });
                  const warmupRes = await doWarmupVmMemory(plan.neededMB);
                  const finalFree = Number(warmupRes?.finalFreeCommitMB ?? 0);
                  if (!warmupRes?.ok || finalFree < Number(plan.neededMB ?? 0)) {
                    const err = conflictError(
                      warmupRes?.reason ||
                        `VM dynamic memory warmup stalled (${finalFree} MiB available, ${plan.neededMB} MiB needed).`
                    );
                    err.code = 'VM_WARMUP_STALLED';
                    err.migrationPlan = { ...plan, freeCommitMB: finalFree };
                    throw err;
                  }
                }
                psMigrationMode = 'TempRamDisk';
              } else {
                // 'auto' or omitted
                if (plan.inRamEligible) {
                  if (plan.vmDynamicMemoryEnabled && Number(plan.freeCommitMB ?? 0) < Number(plan.neededMB ?? 0)) {
                    setJobProgress({
                      action: 'Rebuild',
                      phase: 'vm-warmup',
                      message: 'Warming up VM dynamic memory…',
                    });
                    const warmupRes = await doWarmupVmMemory(plan.neededMB);
                    const finalFree = Number(warmupRes?.finalFreeCommitMB ?? 0);
                    if (!warmupRes?.ok || finalFree < Number(plan.neededMB ?? 0)) {
                      const err = conflictError(
                        warmupRes?.reason ||
                          `VM dynamic memory warmup stalled (${finalFree} MiB available, ${plan.neededMB} MiB needed).`
                      );
                      err.code = 'VM_WARMUP_STALLED';
                      err.migrationPlan = { ...plan, freeCommitMB: finalFree };
                      throw err;
                    }
                  }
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

          let installerInfo = null;
          try {
            if (trustPre?.cleanReinstall) {
              try {
                installerInfo = await installer.acquireAimInstaller({ aimSource: trustPre.aimSource });
              } catch (dlErr) {
                if (dlErr?.isPinnedUnavailable) {
                  const aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
                  const planErr = conflictError(dlErr.message);
                  planErr.code = 'AIM_PINNED_UNAVAILABLE';
                  planErr.resolutionPlan = buildPinnedUnavailablePlan({
                    error: dlErr,
                    aimLatest,
                    affectedDisks: trustPre.affectedDisks || [],
                    alreadyInstalled: true,
                  });
                  throw planErr;
                }
                throw dlErr;
              }
              if (installerInfo && !installerInfo.isPinned && trustPre.allowUnpinnedInstaller !== true) {
                throw badRequest('Unpinned AIM Toolkit installer requires allowUnpinnedInstaller: true.');
              }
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
            const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs);
            if (!elevRes.ok) {
              const err = new Error(formatElevatedFailure(elevRes));
              err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
              err.exitCode = elevRes.exitCode;
              err.outcome = elevRes.outcome;
              setLastErrorBanner(err.message);
              throw err;
            }

            const newRamRoot = computeRamRoot(nextDrive, nextBuild.rootSubfolder);
            if (elevRes.rebootRequired) {
              scanner.setRebootRequiredWhileMounted(Boolean(fs.existsSync(`${nextDrive}:\\`)));
              const previousDriveLetter =
                typeof prevCfg.volume.driveLetter === 'string' && prevCfg.volume.driveLetter.trim()
                  ? prevCfg.volume.driveLetter.trim().toUpperCase()
                  : null;
              const pendingPostRebootMount = {
                driveLetter: nextDrive,
                previousDriveLetter,
                sizeGB: nextSizeGB,
                dynamic: nextDynamic,
                blockSizeExp: nextBlockExp,
                label: nextLabel,
                defenderExclusion: nextDefender,
                createdAt: new Date().toISOString(),
              };
              setJobProgress({
                action: 'Rebuild',
                phase: 'saving',
                elevatedState: null,
                message: 'Saving configuration…',
              });
              await configStore.updateConfigAtomic((fresh) => ({
                ...fresh,
                state: 'reboot_required',
                pendingJob: null,
                pendingPostRebootMount,
                volume: {
                  ...fresh.volume,
                  driveLetter: nextDrive,
                  sizeGB: nextSizeGB,
                  dynamic: nextDynamic,
                  blockSizeExp: nextBlockExp,
                  label: nextLabel,
                  defenderExclusion: nextDefender,
                  ...(installerInfo?.version ? { aimVersion: installerInfo.version } : {}),
                },
                build: nextBuild,
              }));
            } else {
              scanner.setRebootRequiredWhileMounted(false);
              const nextDriveRoot = `${nextDrive}:\\`;
              if (fs.existsSync(nextDriveRoot)) {
                elevMountedNewVolume = isVolumeWritable(nextDriveRoot);
                if (subfolderChanged) {
                  moveSubfoldersOnVolume(nextDrive, prevCfg.build.rootSubfolder, nextBuild.rootSubfolder, {
                    skipTemp: true,
                  });
                }
                ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
                setJobProgress({
                  action: 'Rebuild',
                  phase: 'refreshing-explorer',
                  elevatedState: null,
                  message: 'Refreshing Explorer drive cache…',
                });
                await elevatedClient.refreshWindowsExplorerVolumeCache(nextDrive, prevCfg.volume.driveLetter);
                if (oldRamRoot) {
                  if (hasExistingTrackedProjects()) {
                    setJobProgress({
                      action: 'Rebuild',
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
                }
              }
              setJobProgress({
                action: 'Rebuild',
                phase: 'saving',
                elevatedState: null,
                message: 'Saving configuration…',
              });
              await configStore.updateConfigAtomic((fresh) => ({
                ...fresh,
                state: elevMountedNewVolume ? 'active' : 'unmounted',
                pendingJob: null,
                pendingPostRebootMount: null,
                volume: {
                  ...fresh.volume,
                  driveLetter: nextDrive,
                  sizeGB: nextSizeGB,
                  dynamic: nextDynamic,
                  blockSizeExp: nextBlockExp,
                  label: nextLabel,
                  defenderExclusion: nextDefender,
                  ...(installerInfo?.version ? { aimVersion: installerInfo.version } : {}),
                },
                build: nextBuild,
              }));
            }

            setJobProgress({
              action: 'Rebuild',
              phase: 'finalizing',
              elevatedState: null,
              message: 'Refreshing environment state…',
            });
            const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
            finalizeUiJobSnapshot(snap);
            return { ok: true, tier: 'rebuild', rebootRequired: elevRes.rebootRequired, state: snap };
          } finally {
            if (installerInfo?.installerPath && isSubPath(downloadsDir, installerInfo.installerPath)) {
              try {
                fs.rmSync(installerInfo.installerPath, { force: true });
              } catch {}
            }
          }
        }
      );
    }

    // Tier 1 / 2: Build settings + optional MoveRootSubfolder + optional Defender toggle
    if (subfolderChanged && cfg.volume.driveLetter) {
      const driveRoot = `${cfg.volume.driveLetter}:\\`;
      if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
        throw conflictError(
          `Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`
        );
      }
      const { oldRamRoot, newRamRoot } = validateSubfolderNoOverlap(
        cfg.volume.driveLetter,
        cfg.build.rootSubfolder,
        nextBuild.rootSubfolder
      );

      await withPendingJob(
        {
          action: 'MoveRootSubfolder',
          targetDriveLetter: cfg.volume.driveLetter,
          scope: 'volume',
          ramRoot: oldRamRoot,
          emitProgress: true,
        },
        async () => {
          if (!fs.existsSync(driveRoot) || !isVolumeWritable(driveRoot)) {
            throw conflictError(
              `Cannot move rootSubfolder: RAMDisk '${driveRoot}' is not mounted or not writable.`
            );
          }

          setJobProgress({
            action: 'MoveRootSubfolder',
            phase: 'moving',
            message: 'Moving RAMDisk directories…',
          });
          moveSubfoldersOnVolume(cfg.volume.driveLetter, cfg.build.rootSubfolder, nextBuild.rootSubfolder);

          ensureRamRootLayout(newRamRoot, nextBuild.ccacheMaxSizeMB);
          if (hasExistingTrackedProjects()) {
            setJobProgress({
              action: 'MoveRootSubfolder',
              phase: 'relinking',
              message: 'Relinking tracked project junctions…',
            });
          }
          await runPsProjectJunctionHelper('relink-all', {
            oldRamRoot,
            newRamRoot,
            generateManualReadme: nextBuild.generateManualReadme,
          });

          setJobProgress({
            action: 'MoveRootSubfolder',
            phase: 'saving',
            message: 'Saving configuration…',
          });
          await configStore.updateConfigAtomic((fresh) => ({
            ...fresh,
            pendingJob: null,
            build: nextBuild,
          }));
        }
      );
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
      await applyDefenderExclusion(cfg.volume.driveLetter, nextDefender);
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

  return { applySettings };
}
