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
}) {
  function hasExistingTrackedProjects() {
    const store = configStore.readProjectsSync();
    return Object.values(store.projects).some((e) => e && e.sourcePath && fs.existsSync(e.sourcePath));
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
    } = validateApplySettings(rawPayload, cfg, sys);

    const volumeChanged =
      nextDrive !== cfg.volume.driveLetter ||
      nextSizeGB !== cfg.volume.sizeGB ||
      nextDynamic !== cfg.volume.dynamic ||
      nextBlockExp !== cfg.volume.blockSizeExp ||
      nextLabel !== cfg.volume.label;

    const defenderChanged = Boolean(sys?.defenderAvailable) && nextDefender !== cfg.volume.defenderExclusion;
    const subfolderChanged = nextBuild.rootSubfolder !== cfg.build.rootSubfolder;
    const buildChanged = JSON.stringify(nextBuild) !== JSON.stringify(cfg.build);

    if (volumeChanged && cfg.ownershipMode === 'adopted') {
      throw conflictError('Adopted RAMDisk volume settings are locked. Click "Take Over / Manage Volume" first.');
    }

    // Tier 3: Destructive Volume Rebuild
    if (volumeChanged) {
      if (!confirmRebuild) {
        throw badRequest('Volume setting changes require confirmRebuild: true.');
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
        actionName: 'rebuild',
        jobAction: 'Rebuild',
        setJobProgress,
      });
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
            prevCfg.volume.driveLetter || nextDrive,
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
          ];
          psArgs.push('-SetDefenderExclusion', sys?.defenderAvailable && nextDefender ? '1' : '0');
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
      const oldRamRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder);
      const newRamRoot = computeRamRoot(cfg.volume.driveLetter, nextBuild.rootSubfolder);
      for (const sub of MANAGED_SUBDIRS) {
        const oldSubDir = path.join(oldRamRoot, sub);
        const newSubDir = path.join(newRamRoot, sub);
        if (isSubPath(oldSubDir, newSubDir) || isSubPath(newSubDir, oldSubDir)) {
          throw badRequest(
            `Cannot move rootSubfolder from '${cfg.build.rootSubfolder || '\\'}' to '${nextBuild.rootSubfolder || '\\'}': '${oldSubDir}' and '${newSubDir}' overlap.`
          );
        }
      }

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

          // Verify destination subdirectories do not conflict before moving anything
          const plannedMoves = [];
          for (const sub of MANAGED_SUBDIRS) {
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
                throw conflictError(
                  `Cannot move rootSubfolder: destination '${dPath}' already exists and is not empty.`
                );
              }
            }
            plannedMoves.push({ sPath, dPath, destWasEmptyDir: Boolean(dStat) });
          }

          setJobProgress({
            action: 'MoveRootSubfolder',
            phase: 'moving',
            message: 'Moving RAMDisk directories…',
          });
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
          } catch (err) {
            for (let i = undoMoves.length - 1; i >= 0; i--) {
              try {
                fs.renameSync(undoMoves[i].to, undoMoves[i].from);
              } catch {}
            }
            throw err;
          }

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
