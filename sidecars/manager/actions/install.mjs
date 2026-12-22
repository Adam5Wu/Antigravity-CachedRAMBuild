import fs from 'node:fs';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  ensureRamRootLayout,
  validateAimSource,
  validateBooleanStrict,
  validateDriveLetter,
  validateIntRange,
  validateLabel,
  validateMigrationMode,
  validateRootSubfolder,
} from '../config.mjs';
import { isSubPath, isVolumeWritable } from '../fsSafe.mjs';
import { buildElevatedReason, formatElevatedFailure } from '../elevatedClient.mjs';
import {
  buildAffectedDisksSummary,
  buildPinnedUnavailablePlan,
  preflightInstalledAimTrust,
} from './trustPreflight.mjs';

export function createInstallActions({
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
      directMoveNeededMB: 0,
      estimatedWriteMB: 0,
      freeCommitMB: 8192,
      totalPhysMB: 8192,
      vmDynamicMemoryEnabled: false,
      maxMemoryMB: 0,
      potentialHeadroomMB: 8192,
      tempRamDriveLetter: null,
      fitsInNewSize: true,
      inRamEligible: false,
      inRamReason: 'Driver upgrades require on-disk staging.',
      needsVmWarmup: false,
      directMoveEligible: false,
      onDisk: { eligible: false, stagingBase: null, stagingDrive: null, freeBytes: 0, estimatedWriteMB: 0, reason: '' },
    };
  }

  async function runMountFlow({ actionName, mountSpec, trustPre = null, prevCfg, oldDriveLetterForRefresh = null }) {
    const driveLetter = validateDriveLetter(mountSpec.driveLetter);
    const sizeGB = validateIntRange(mountSpec.sizeGB, 4, { min: 1, max: 128, name: 'RAMDisk sizeGB' });
    const dynamic = Boolean(mountSpec.dynamic);
    const blockSizeExp = validateIntRange(mountSpec.blockSizeExp, 17, { min: 12, max: 30, name: 'blockSizeExp' });
    const label = validateLabel(mountSpec.label ?? 'RAMBUILD');
    const defenderExclusion = Boolean(mountSpec.defenderExclusion);

    const userSid = await elevatedClient.resolveCurrentUserSid();
    if (!userSid) {
      throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
    }

    const sys = trustPre?.sys || scanner.getCachedSystemProbe() || (await scanner.detectSystemEnvironment());
    const psArgs = [
      '-Action',
      'Mount',
      '-DriveLetter',
      driveLetter,
      '-Label',
      label,
      '-SizeGB',
      String(sizeGB),
      '-Dynamic',
      dynamic ? '1' : '0',
      '-BlockSizeExp',
      String(blockSizeExp),
      '-WaitTimeoutSec',
      '30',
      '-UserSid',
      userSid,
    ];
    psArgs.push('-SetDefenderExclusion', sys?.defenderAvailable && defenderExclusion ? '1' : '0');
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
        if (trustPre.forceDismount) {
          psArgs.push('-ForceDismount');
        }
      } else if (trustPre?.refreshTrustedAimHashes) {
        psArgs.push('-RefreshTrustedAimHashes', '-ExpectedInstalledDigest', trustPre.expectedInstalledDigest);
      }

      setJobProgress({
        action: actionName,
        phase: 'mounting',
        message: trustPre?.cleanReinstall
          ? `Clean re-installing AIM Toolkit & mounting ${driveLetter}:\\…`
          : actionName === 'FinishPostRebootMount'
            ? `Mounting ${driveLetter}:\\ after reboot…`
            : `Remounting ${driveLetter}:\\…`,
      });

      const reason = buildElevatedReason(`Mount ${driveLetter}:\\ RAMDisk`, {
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

      const nextState = elevRes.rebootRequired ? 'reboot_required' : 'active';
      scanner.setRebootRequiredWhileMounted(elevRes.rebootRequired && fs.existsSync(`${driveLetter}:\\`));

      const newRamRoot = computeRamRoot(driveLetter, prevCfg.build.rootSubfolder);
      if (nextState === 'active' && fs.existsSync(`${driveLetter}:\\`)) {
        ensureRamRootLayout(newRamRoot, prevCfg.build.ccacheMaxSizeMB);
        setJobProgress({
          action: actionName,
          phase: 'refreshing-explorer',
          elevatedState: null,
          message: 'Refreshing Explorer drive cache…',
        });
        await elevatedClient.refreshWindowsExplorerVolumeCache(driveLetter, oldDriveLetterForRefresh);
        if (actionName === 'FinishPostRebootMount' && hasExistingTrackedProjects()) {
          const prevDrive = mountSpec.previousDriveLetter || null;
          const oldRamRoot =
            prevDrive && prevDrive.toUpperCase() !== driveLetter.toUpperCase()
              ? computeRamRoot(prevDrive, prevCfg.build.rootSubfolder)
              : '';
          setJobProgress({
            action: actionName,
            phase: 'relinking',
            elevatedState: null,
            message: 'Relinking tracked project junctions…',
          });
          await runPsProjectJunctionHelper('relink-all', {
            oldRamRoot,
            newRamRoot,
            generateManualReadme: prevCfg.build.generateManualReadme,
          });
        }
      }

      setJobProgress({
        action: actionName,
        phase: 'saving',
        elevatedState: null,
        message: 'Saving configuration…',
      });
      await configStore.updateConfigAtomic((fresh) => ({
        ...fresh,
        state: nextState,
        ownershipMode: 'managed',
        pendingJob: null,
        pendingPostRebootMount: elevRes.rebootRequired
          ? fresh.pendingPostRebootMount || {
              driveLetter,
              previousDriveLetter: mountSpec.previousDriveLetter || null,
              sizeGB,
              dynamic,
              blockSizeExp,
              label,
              defenderExclusion: sys?.defenderAvailable ? defenderExclusion : fresh.volume.defenderExclusion,
              createdAt: new Date().toISOString(),
            }
          : null,
        volume: {
          ...fresh.volume,
          driveLetter,
          sizeGB,
          dynamic,
          blockSizeExp,
          fileSystem: 'NTFS',
          label,
          defenderExclusion: sys?.defenderAvailable ? defenderExclusion : fresh.volume.defenderExclusion,
          ...(installerInfo?.version ? { aimVersion: installerInfo.version } : {}),
        },
      }));

      setJobProgress({
        action: actionName,
        phase: 'finalizing',
        elevatedState: null,
        message: 'Refreshing environment state…',
      });
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      finalizeUiJobSnapshot(snap);
      return { ok: true, rebootRequired: elevRes.rebootRequired, state: snap };
    } finally {
      if (installerInfo?.installerPath && isSubPath(downloadsDir, installerInfo.installerPath)) {
        try {
          fs.rmSync(installerInfo.installerPath, { force: true });
        } catch {}
      }
    }
  }

  async function installOrUpdateAim(rawPayload = {}, isAimUpdateOnly = false) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(
        `Cannot ${isAimUpdateOnly ? 'update AIM' : 'install'} while '${cfg.pendingJob.action || 'job'}' is in progress.`
      );
    }
    if (!isAimUpdateOnly && cfg.state === 'active') {
      throw conflictError('A RAMDisk is already active. Disconnect or uninstall it before installing a new volume.');
    }

    const localInstallerPath =
      rawPayload.localInstallerPath !== undefined && rawPayload.localInstallerPath !== null
        ? String(rawPayload.localInstallerPath).trim()
        : '';
    if (localInstallerPath && /^[/\\]{2}/.test(localInstallerPath)) {
      throw badRequest('UNC network paths are rejected for offline AIM installers.');
    }

    const allowUnpinnedInstaller = validateBooleanStrict(
      rawPayload.allowUnpinnedInstaller,
      false,
      'allowUnpinnedInstaller'
    );
    const dismountOtherAimDisks = validateBooleanStrict(
      rawPayload.dismountOtherAimDisks,
      false,
      'dismountOtherAimDisks'
    );
    const forceDismount = validateBooleanStrict(rawPayload.forceDismount, false, 'forceDismount');
    const preserveData =
      rawPayload.preserveData === undefined
        ? false
        : validateBooleanStrict(rawPayload.preserveData, false, 'preserveData');
    const migrationMode = validateMigrationMode(rawPayload.migrationMode, '');
    if (isAimUpdateOnly && migrationMode === 'in-ram') {
      throw badRequest('In-RAM temporary RAMDisk migration cannot be used for AIM Toolkit driver upgrades.');
    }

    const defaultSource = localInstallerPath ? 'local' : 'pinned';
    const aimSource = validateAimSource(rawPayload.aimSource, defaultSource);
    if ((aimSource === 'pinned' || aimSource === 'latest') && localInstallerPath) {
      throw badRequest(`localInstallerPath cannot be used when aimSource is '${aimSource}'.`);
    }
    if (aimSource === 'local' && !localInstallerPath) {
      throw badRequest("localInstallerPath is required when aimSource is 'local'.");
    }

    const rawTrustResolution =
      typeof rawPayload.aimTrustResolution === 'string' ? rawPayload.aimTrustResolution.trim() : '';
    const confirmCleanReinstall = validateBooleanStrict(
      rawPayload.confirmCleanReinstall,
      false,
      'confirmCleanReinstall'
    );
    let effectiveUpdateAimSource = aimSource;
    let effectiveUpdateCleanReinstall = false;
    if (isAimUpdateOnly && rawTrustResolution === 'clean_reinstall_latest') {
      if (allowUnpinnedInstaller !== true) {
        throw badRequest("aimTrustResolution 'clean_reinstall_latest' requires allowUnpinnedInstaller: true.");
      }
      if (localInstallerPath) {
        throw badRequest("localInstallerPath cannot be used when aimSource is 'latest'.");
      }
      effectiveUpdateAimSource = 'latest';
      effectiveUpdateCleanReinstall = Boolean(confirmCleanReinstall);
    }

    const installCcache = validateBooleanStrict(rawPayload.installCcache, false, 'installCcache');
    const updateAim = isAimUpdateOnly || validateBooleanStrict(rawPayload.updateAim, false, 'updateAim');
    const jobAction = isAimUpdateOnly ? 'UpdateAim' : 'Install';

    const hadCachedProbe = Boolean(scanner.getCachedSystemProbe());
    let sys = isAimUpdateOnly && cfg.state === 'active' && cfg.ownershipMode === 'managed'
      ? await scanner.detectSystemEnvironment()
      : scanner.getCachedSystemProbe();
    if (!sys) {
      setJobProgress({
        action: jobAction,
        phase: 'inspecting',
        message: 'Inspecting AIM Toolkit & virtual disks…',
      });
      sys = await scanner.detectSystemEnvironment();
    }

    let driveLetter = null;
    let sizeGB = cfg.volume.sizeGB;
    let dynamic = cfg.volume.dynamic;
    let blockSizeExp = cfg.volume.blockSizeExp;
    let label = cfg.volume.label;
    let rootSubfolder = cfg.build.rootSubfolder;
    let ccacheMaxSizeMB = cfg.build.ccacheMaxSizeMB;
    let ccacheEnabled = cfg.build.ccacheEnabled;
    let defenderExclusion = cfg.volume.defenderExclusion;

    if (!isAimUpdateOnly) {
      driveLetter = validateDriveLetter(rawPayload.driveLetter || sys?.recommendedDriveLetter || 'R');
      sizeGB = validateIntRange(rawPayload.sizeGB, cfg.volume.sizeGB ?? 4, {
        min: 1,
        max: 128,
        name: 'RAMDisk sizeGB',
      });
      dynamic = validateBooleanStrict(rawPayload.dynamic, cfg.volume.dynamic, 'dynamic');
      if (!dynamic && sys?.maxStaticSizeGB && sizeGB > sys.maxStaticSizeGB) {
        const err = new Error(
          `Static RAMDisk size ${sizeGB} GB exceeds safe available virtual commit (${sys.maxStaticSizeGB} GB).`
        );
        err.httpStatus = 400;
        throw err;
      }
      blockSizeExp = validateIntRange(rawPayload.blockSizeExp, cfg.volume.blockSizeExp ?? 17, {
        min: 12,
        max: 30,
        name: 'blockSizeExp',
      });
      label = validateLabel(rawPayload.label !== undefined ? rawPayload.label : (cfg.volume.label ?? 'RAMBUILD'));
      rootSubfolder = validateRootSubfolder(rawPayload.rootSubfolder ?? cfg.build.rootSubfolder ?? '');
      ccacheMaxSizeMB = validateIntRange(rawPayload.ccacheMaxSizeMB, cfg.build.ccacheMaxSizeMB ?? 2048, {
        min: 1,
        name: 'ccacheMaxSizeMB',
      });
      ccacheEnabled = validateBooleanStrict(rawPayload.ccacheEnabled, cfg.build.ccacheEnabled, 'ccacheEnabled');
      defenderExclusion =
        sys?.defenderAvailable && rawPayload.defenderExclusion !== undefined
          ? validateBooleanStrict(rawPayload.defenderExclusion, cfg.volume.defenderExclusion, 'defenderExclusion')
          : sys?.defenderAvailable
            ? cfg.volume.defenderExclusion
            : false;
    } else if (cfg.volume.driveLetter) {
      driveLetter = cfg.volume.driveLetter;
    }

    const elev = elevatedClient.getPublicElevatedExecPrereq();
    if (!elev.ready) {
      throw conflictError(elev.remediation);
    }

    // R5: Active managed disk zero-reboot Rebuild upgrade orchestration
    if (isAimUpdateOnly && cfg.state === 'active' && cfg.ownershipMode === 'managed' && driveLetter) {
      const activeUpper = driveLetter.toUpperCase();
      const otherAimDisks = (sys?.aimDisks || []).filter(
        (d) => String(d.driveLetter || '').toUpperCase() !== activeUpper
      );
      if (otherAimDisks.length === 0 || dismountOtherAimDisks) {
        const updateSid = await elevatedClient.resolveCurrentUserSid();
        if (!updateSid) {
          throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
        }
        const activeRamRoot = computeRamRoot(activeUpper, cfg.build.rootSubfolder);
        const tempRelPath = cfg.build.rootSubfolder ? `${cfg.build.rootSubfolder}\\temp` : 'temp';
        const useOnDisk = migrationMode === 'on-disk' || (migrationMode !== 'wipe' && migrationMode !== 'none' && preserveData);

        let elevMountedNewVolume = false;
        return withPendingJob(
          {
            action: 'UpdateAim',
            targetDriveLetter: activeUpper,
            scope: 'volume',
            ramRoot: fs.existsSync(`${activeUpper}:\\`) ? activeRamRoot : null,
            nextState: 'rebuilding',
            emitProgress: true,
            rollbackConfig: (fresh, prevCfg) => {
              if (elevMountedNewVolume) {
                return {
                  ...prevCfg,
                  state: 'active',
                  pendingJob: null,
                  pendingPostRebootMount: null,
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
            let psMigrationMode = 'None';
            let stagingDir = '';
            if (useOnDisk && fs.existsSync(`${activeUpper}:\\`)) {
              const plan = await doProbeMigration({
                targetDriveLetter: activeUpper,
                sizeGB: prevCfg.volume.sizeGB,
                dynamic: prevCfg.volume.dynamic,
                blockSizeExp: prevCfg.volume.blockSizeExp,
                isDriverUpgrade: true,
              });
              if (plan?.hasUserData) {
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
              }
            }

            let installerInfo = null;
            try {
              try {
                installerInfo = await installer.acquireAimInstaller({
                  aimSource: effectiveUpdateAimSource,
                  localInstallerPath,
                });
              } catch (dlErr) {
                if (dlErr?.isPinnedUnavailable) {
                  const aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
                  const affected = buildAffectedDisksSummary(sys, prevCfg, null, 'update-aim');
                  const planErr = conflictError(dlErr.message);
                  planErr.code = 'AIM_PINNED_UNAVAILABLE';
                  planErr.resolutionPlan = buildPinnedUnavailablePlan({
                    error: dlErr,
                    aimLatest,
                    affectedDisks: affected,
                    alreadyInstalled: false,
                  });
                  throw planErr;
                }
                throw dlErr;
              }
              if (installerInfo && !installerInfo.isPinned && allowUnpinnedInstaller !== true) {
                throw badRequest('Unpinned AIM Toolkit installer requires allowUnpinnedInstaller: true.');
              }

              setJobProgress({
                action: 'UpdateAim',
                phase: 'updating',
                message: 'Updating AIM Toolkit…',
              });

              const defenderFlag = sys?.defenderAvailable && prevCfg.volume.defenderExclusion ? '1' : '0';
              const psArgs = [
                '-Action',
                'Rebuild',
                '-DriveLetter',
                activeUpper,
                '-OldDriveLetter',
                activeUpper,
                '-Label',
                prevCfg.volume.label,
                '-SizeGB',
                String(prevCfg.volume.sizeGB),
                '-Dynamic',
                prevCfg.volume.dynamic ? '1' : '0',
                '-BlockSizeExp',
                String(prevCfg.volume.blockSizeExp),
                '-WaitTimeoutSec',
                '30',
                '-UserSid',
                updateSid,
                '-TempRelPath',
                tempRelPath,
                '-OldSizeGB',
                String(prevCfg.volume.sizeGB),
                '-SetDefenderExclusion',
                defenderFlag,
                '-InstallerPath',
                installerInfo.installerPath,
                '-ExpectedSha256',
                installerInfo.sha256,
                '-MigrationMode',
                psMigrationMode,
              ];
              if (psMigrationMode === 'OnDisk' && stagingDir) {
                psArgs.push('-StagingDir', stagingDir);
              }
              if (!installerInfo.isPinned) {
                psArgs.push('-AllowUnpinnedInstaller');
              }
              if (effectiveUpdateCleanReinstall) {
                psArgs.push('-CleanReinstall');
              }
              if (dismountOtherAimDisks) {
                psArgs.push('-DismountOtherAimDisks');
              }
              if (forceDismount) {
                psArgs.push('-ForceDismount');
              }

              const reason = buildElevatedReason('Update AIM Toolkit', {
                cleanReinstall: effectiveUpdateCleanReinstall,
                affectedDiskLetters: effectiveUpdateCleanReinstall
                  ? buildAffectedDisksSummary(sys, prevCfg, null, 'update-aim').map((d) => d.driveLetter)
                  : [],
                allowUnpinnedInstaller: Boolean(installerInfo && !installerInfo.isPinned),
                installerSha256: installerInfo?.sha256 || '',
              });
              const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs);
              if (!elevRes.ok) {
                const msg = formatElevatedFailure(elevRes);
                const err = new Error(msg);
                err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
                err.exitCode = elevRes.exitCode;
                err.outcome = elevRes.outcome;
                throw err;
              }

              const nextAimVersion = installerInfo?.version || sys?.aimToolkit?.version || prevCfg.volume.aimVersion;
              if (elevRes.rebootRequired) {
                scanner.setRebootRequiredWhileMounted(Boolean(fs.existsSync(`${activeUpper}:\\`)));
                const pendingPost = {
                  driveLetter: activeUpper,
                  previousDriveLetter: null,
                  sizeGB: prevCfg.volume.sizeGB,
                  dynamic: prevCfg.volume.dynamic,
                  blockSizeExp: prevCfg.volume.blockSizeExp,
                  label: prevCfg.volume.label,
                  defenderExclusion: Boolean(sys?.defenderAvailable && prevCfg.volume.defenderExclusion),
                  createdAt: new Date().toISOString(),
                };
                setJobProgress({
                  action: 'UpdateAim',
                  phase: 'saving',
                  elevatedState: null,
                  message: 'Saving configuration…',
                });
                await configStore.updateConfigAtomic((fresh) => ({
                  ...fresh,
                  state: 'reboot_required',
                  pendingJob: null,
                  pendingPostRebootMount: pendingPost,
                  volume: {
                    ...fresh.volume,
                    aimVersion: nextAimVersion,
                  },
                }));
              } else {
                scanner.setRebootRequiredWhileMounted(false);
                const activeDriveRoot = `${activeUpper}:\\`;
                if (fs.existsSync(activeDriveRoot)) {
                  elevMountedNewVolume = isVolumeWritable(activeDriveRoot);
                  ensureRamRootLayout(activeRamRoot, prevCfg.build.ccacheMaxSizeMB);
                  setJobProgress({
                    action: 'UpdateAim',
                    phase: 'refreshing-explorer',
                    elevatedState: null,
                    message: 'Refreshing Explorer drive cache…',
                  });
                  await elevatedClient.refreshWindowsExplorerVolumeCache(activeUpper);
                  if (hasExistingTrackedProjects()) {
                    setJobProgress({
                      action: 'UpdateAim',
                      phase: 'relinking',
                      elevatedState: null,
                      message: 'Relinking tracked project junctions…',
                    });
                  }
                  await runPsProjectJunctionHelper('relink-all', {
                    oldRamRoot: activeRamRoot,
                    newRamRoot: activeRamRoot,
                    generateManualReadme: prevCfg.build.generateManualReadme,
                  });
                }
                setJobProgress({
                  action: 'UpdateAim',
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
                    aimVersion: nextAimVersion,
                  },
                }));
              }

              setJobProgress({
                action: 'UpdateAim',
                phase: 'finalizing',
                elevatedState: null,
                message: 'Refreshing environment state…',
              });
              const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
              finalizeUiJobSnapshot(snap);
              return { ok: true, rebootRequired: elevRes.rebootRequired, state: snap };
            } catch (err) {
              if (
                err?.code !== 'AIM_PINNED_UNAVAILABLE' &&
                err?.code !== 'AIM_TRUST_CONFIRM_REQUIRED' &&
                err?.code !== 'MIGRATION_CONFIRM_REQUIRED'
              ) {
                setLastErrorBanner(err.message);
              }
              throw err;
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
    }

    const userSid = isAimUpdateOnly ? '' : await elevatedClient.resolveCurrentUserSid();
    if (!isAimUpdateOnly && !userSid) {
      throw new Error('Unable to resolve current Windows user SID (expected S-1-5-21-... or S-1-12-1-...).');
    }

    const targetRamRoot = driveLetter ? computeRamRoot(driveLetter, rootSubfolder) : null;
    const lockCheckRamRoot =
      isAimUpdateOnly && cfg.state !== 'active' ? null : targetRamRoot;
    const secondaryRamRoot =
      !isAimUpdateOnly && rootSubfolder && driveLetter ? `${driveLetter}:\\` : null;

    const willAcquireInstaller =
      !sys?.aimToolkit?.installed || updateAim || aimSource !== 'pinned' || Boolean(localInstallerPath);
    const trustPre = !willAcquireInstaller
      ? await preflightInstalledAimTrust(scanner, rawPayload, {
          installer,
          configStore,
          actionName: isAimUpdateOnly ? 'update-aim' : 'install',
          jobAction,
          setJobProgress,
          preProbedSys: hadCachedProbe ? null : sys,
        })
      : null;
    const isCleanReinstall = Boolean(trustPre?.cleanReinstall) || effectiveUpdateCleanReinstall;
    const effectiveAimSource = trustPre?.cleanReinstall ? trustPre.aimSource : effectiveUpdateAimSource;
    const effectiveAllowUnpinned = trustPre?.cleanReinstall
      ? Boolean(trustPre.allowUnpinnedInstaller)
      : allowUnpinnedInstaller;
    const needsAcquire = willAcquireInstaller || isCleanReinstall;

    return withPendingJob(
      {
        action: jobAction,
        targetDriveLetter: driveLetter,
        scope: 'volume',
        ramRoot: lockCheckRamRoot,
        secondaryRamRoot,
        nextState: isAimUpdateOnly ? null : 'provisioning',
        emitProgress: true,
        preflightCheck: (fresh) => {
          if (!isAimUpdateOnly && fresh.state === 'active') {
            throw conflictError(
              'A RAMDisk is already active. Disconnect or uninstall it before installing a new volume.'
            );
          }
        },
      },
      async ({ prevCfg }) => {
        let installerInfo = null;
        try {
          if (needsAcquire) {
            try {
              installerInfo = await installer.acquireAimInstaller({ aimSource: effectiveAimSource, localInstallerPath });
            } catch (dlErr) {
              if (dlErr?.isPinnedUnavailable) {
                const aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
                const affected = trustPre?.affectedDisks || buildAffectedDisksSummary(sys, prevCfg, null, 'install');
                const planErr = conflictError(dlErr.message);
                planErr.code = 'AIM_PINNED_UNAVAILABLE';
                planErr.resolutionPlan = buildPinnedUnavailablePlan({
                  error: dlErr,
                  aimLatest,
                  affectedDisks: affected,
                  alreadyInstalled: Boolean(sys?.aimToolkit?.installed) && isCleanReinstall,
                });
                throw planErr;
              }
              throw dlErr;
            }
            if (installerInfo && !installerInfo.isPinned && effectiveAllowUnpinned !== true) {
              throw badRequest('Unpinned AIM Toolkit installer requires allowUnpinnedInstaller: true.');
            }
          }

          if (!isAimUpdateOnly && installCcache) {
            const ccacheNow = await scanner.detectCcacheInfo(prevCfg);
            if (!ccacheNow.installed) {
              await installer.installCcacheNonElevated();
              scanner.invalidateCcacheCache?.();
            }
          }

          const psArgs = ['-Action', 'Install', '-WaitTimeoutSec', '30'];
          if (isAimUpdateOnly) {
            psArgs.push('-UpdateOnly');
          } else {
            psArgs.push(
              '-DriveLetter',
              driveLetter,
              '-Label',
              label,
              '-SizeGB',
              String(sizeGB),
              '-Dynamic',
              dynamic ? '1' : '0',
              '-BlockSizeExp',
              String(blockSizeExp)
            );
            if (userSid) psArgs.push('-UserSid', userSid);
            psArgs.push('-SetDefenderExclusion', sys?.defenderAvailable && defenderExclusion ? '1' : '0');
          }
          if (installerInfo) {
            psArgs.push('-InstallerPath', installerInfo.installerPath, '-ExpectedSha256', installerInfo.sha256);
            if (!installerInfo.isPinned) {
              psArgs.push('-AllowUnpinnedInstaller');
            }
            if (isCleanReinstall) {
              psArgs.push('-CleanReinstall');
              if (trustPre?.forceDismount || forceDismount) psArgs.push('-ForceDismount');
            }
          } else if (trustPre?.refreshTrustedAimHashes) {
            psArgs.push('-RefreshTrustedAimHashes', '-ExpectedInstalledDigest', trustPre.expectedInstalledDigest);
          }

          const baseReason = isAimUpdateOnly ? 'Update AIM Toolkit' : `Install & Mount ${driveLetter}:\\ RAMDisk`;
          const elevRes = await elevatedClient.invokeElevatedProvisioner(
            buildElevatedReason(baseReason, {
              cleanReinstall: isCleanReinstall,
              affectedDiskLetters: (trustPre?.affectedDisks || []).map((d) => d.driveLetter),
              allowUnpinnedInstaller: Boolean(installerInfo && !installerInfo.isPinned),
              installerSha256: installerInfo?.sha256 || '',
              refreshTrustedAimHashes: Boolean(trustPre?.refreshTrustedAimHashes),
              expectedInstalledDigest: trustPre?.expectedInstalledDigest || '',
              changedSummary: trustPre?.changedSummary || [],
            }),
            psArgs
          );

          if (!elevRes.ok) {
            const msg = formatElevatedFailure(elevRes);
            const err = new Error(msg);
            err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
            err.exitCode = elevRes.exitCode;
            err.outcome = elevRes.outcome;
            throw err;
          }

          const nextAimVersion = installerInfo?.version || sys?.aimToolkit?.version || prevCfg.volume.aimVersion;
          const preservedOwnership = isAimUpdateOnly ? prevCfg.ownershipMode : 'managed';

          if (elevRes.rebootRequired) {
            scanner.setRebootRequiredWhileMounted(Boolean(driveLetter && fs.existsSync(`${driveLetter}:\\`)));
            const pendingPost =
              !isAimUpdateOnly && driveLetter
                ? {
                    driveLetter,
                    previousDriveLetter: null,
                    sizeGB,
                    dynamic,
                    blockSizeExp,
                    label,
                    defenderExclusion,
                    createdAt: new Date().toISOString(),
                  }
                : null;
            setJobProgress({
              action: jobAction,
              phase: 'saving',
              elevatedState: null,
              message: 'Saving configuration…',
            });
            await configStore.updateConfigAtomic((fresh) => ({
              ...fresh,
              state: 'reboot_required',
              ownershipMode: preservedOwnership,
              pendingJob: null,
              pendingPostRebootMount: pendingPost,
              volume: {
                ...fresh.volume,
                ...(isAimUpdateOnly
                  ? {}
                  : {
                      driveLetter,
                      sizeGB,
                      dynamic,
                      blockSizeExp,
                      label,
                      defenderExclusion,
                    }),
                aimVersion: nextAimVersion,
              },
              build: {
                ...fresh.build,
                ...(isAimUpdateOnly ? {} : { rootSubfolder, ccacheMaxSizeMB, ccacheEnabled }),
              },
            }));
          } else {
            scanner.setRebootRequiredWhileMounted(false);
            if (!isAimUpdateOnly && driveLetter && fs.existsSync(`${driveLetter}:\\`)) {
              const ramRoot = computeRamRoot(driveLetter, rootSubfolder);
              ensureRamRootLayout(ramRoot, ccacheMaxSizeMB);
              setJobProgress({
                action: jobAction,
                phase: 'refreshing-explorer',
                elevatedState: null,
                message: 'Refreshing Explorer drive cache…',
              });
              await elevatedClient.refreshWindowsExplorerVolumeCache(driveLetter);
            } else if (isAimUpdateOnly && prevCfg.state !== 'dormant' && driveLetter && fs.existsSync(`${driveLetter}:\\`)) {
              const ramRoot = computeRamRoot(driveLetter, prevCfg.build.rootSubfolder);
              ensureRamRootLayout(ramRoot, prevCfg.build.ccacheMaxSizeMB);
            }

            setJobProgress({
              action: jobAction,
              phase: 'saving',
              elevatedState: null,
              message: 'Saving configuration…',
            });
            await configStore.updateConfigAtomic((fresh) => ({
              ...fresh,
              state: isAimUpdateOnly
                ? prevCfg.state === 'dormant'
                  ? 'dormant'
                  : driveLetter && fs.existsSync(`${driveLetter}:\\`)
                    ? 'active'
                    : prevCfg.state
                : 'active',
              ownershipMode: preservedOwnership,
              pendingJob: null,
              pendingPostRebootMount: null,
              volume: {
                ...fresh.volume,
                ...(isAimUpdateOnly
                  ? {}
                  : {
                      driveLetter,
                      sizeGB,
                      dynamic,
                      blockSizeExp,
                      fileSystem: 'NTFS',
                      label,
                      defenderExclusion,
                    }),
                aimVersion: nextAimVersion,
              },
              build: {
                ...fresh.build,
                ...(isAimUpdateOnly ? {} : { rootSubfolder, ccacheMaxSizeMB, ccacheEnabled }),
              },
            }));
          }

          setJobProgress({
            action: jobAction,
            phase: 'finalizing',
            elevatedState: null,
            message: 'Refreshing environment state…',
          });
          const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
          finalizeUiJobSnapshot(snap);
          return { ok: true, rebootRequired: elevRes.rebootRequired, state: snap };
        } catch (err) {
          if (err?.code !== 'AIM_PINNED_UNAVAILABLE' && err?.code !== 'AIM_TRUST_CONFIRM_REQUIRED') {
            setLastErrorBanner(err.message);
          }
          throw err;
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

  async function install(rawPayload = {}) {
    return installOrUpdateAim(rawPayload, false);
  }

  async function updateAim(rawPayload = {}) {
    return installOrUpdateAim(rawPayload, true);
  }

  async function mount(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot mount while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }

    const postRebootSpec = cfg.pendingPostRebootMount;
    if (!postRebootSpec && (cfg.ownershipMode !== 'managed' || !cfg.volume.driveLetter)) {
      throw conflictError('Mount is only available for a managed RAMDisk.');
    }

    const mountSpec = postRebootSpec || cfg.volume;
    const jobAction = postRebootSpec ? 'FinishPostRebootMount' : 'Mount';
    const trustPre = await preflightInstalledAimTrust(scanner, rawPayload, {
      installer,
      configStore,
      actionName: postRebootSpec ? 'finish-post-reboot-mount' : 'mount',
      jobAction,
      setJobProgress,
    });

    return withPendingJob(
      {
        action: jobAction,
        targetDriveLetter: mountSpec.driveLetter,
        scope: 'volume',
        ramRoot: null,
        emitProgress: true,
      },
      async ({ prevCfg }) =>
        runMountFlow({
          actionName: jobAction,
          mountSpec,
          trustPre,
          prevCfg,
          oldDriveLetterForRefresh: postRebootSpec ? (postRebootSpec.previousDriveLetter || null) : null,
        })
    );
  }

  async function finishPostRebootMount(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot mount while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }
    if (!cfg.pendingPostRebootMount) {
      throw conflictError('No pending post-reboot mount specification is present.');
    }

    const mountSpec = cfg.pendingPostRebootMount;
    const trustPre = await preflightInstalledAimTrust(scanner, rawPayload, {
      installer,
      configStore,
      actionName: 'finish-post-reboot-mount',
      jobAction: 'FinishPostRebootMount',
      setJobProgress,
    });

    return withPendingJob(
      {
        action: 'FinishPostRebootMount',
        targetDriveLetter: mountSpec.driveLetter,
        scope: 'volume',
        ramRoot: null,
        emitProgress: true,
        preflightCheck: (fresh) => {
          if (!fresh.pendingPostRebootMount) {
            throw conflictError('No pending post-reboot mount specification is present.');
          }
        },
      },
      async ({ prevCfg }) =>
        runMountFlow({
          actionName: 'FinishPostRebootMount',
          mountSpec: prevCfg.pendingPostRebootMount,
          trustPre,
          prevCfg,
          oldDriveLetterForRefresh: prevCfg.pendingPostRebootMount?.previousDriveLetter || null,
        })
    );
  }

  return { install, updateAim, mount, finishPostRebootMount };
}
