import fs from 'node:fs';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  validateAimSource,
  validateBooleanStrict,
  validateDriveLetter,
  validateIntRange,
  validateLabel,
  validateMigrationMode,
  validateRootSubfolder,
} from '../config.mjs';
import { assertElevatedOk, buildElevatedReason } from '../elevatedClient.mjs';
import {
  createVolumeRollbackConfig,
  finalizeVolumeOperation,
  resolveCurrentUserSidOrThrow,
  withAcquiredAimInstaller,
} from './helpers.mjs';
import {
  buildAffectedDisksSummary,
  preflightInstalledAimTrust,
} from './trustPreflight.mjs';

export function createInstallActions({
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

  async function runMountFlow({ actionName, mountSpec, trustPre = null, prevCfg, oldDriveLetterForRefresh = null }) {
    const driveLetter = validateDriveLetter(mountSpec.driveLetter);
    const sizeGB = validateIntRange(mountSpec.sizeGB, 4, { min: 1, max: 128, name: 'RAMDisk sizeGB' });
    const dynamic = Boolean(mountSpec.dynamic);
    const blockSizeExp = validateIntRange(mountSpec.blockSizeExp, 17, { min: 12, max: 30, name: 'blockSizeExp' });
    const label = validateLabel(mountSpec.label ?? 'RAMBUILD');
    const defenderExclusion = Boolean(mountSpec.defenderExclusion);
    const nextRootSubfolder = validateRootSubfolder(mountSpec.rootSubfolder ?? prevCfg.build.rootSubfolder ?? '');
    const tempRelPath = nextRootSubfolder ? `${nextRootSubfolder}\\temp` : 'temp';

    const userSid = await resolveCurrentUserSidOrThrow(elevatedClient);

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
      '-SetDefenderExclusion',
      sys?.defenderAvailable && defenderExclusion ? '1' : '0',
      '-TempRelPath',
      tempRelPath,
    ];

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
        const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
          actionName: actionName === 'FinishPostRebootMount' ? 'finish-post-reboot-mount' : 'mount',
          uninstallDriver: false,
          requiresCatalogSync: Boolean(installerInfo?.requiresCatalogSync),
          bestEffortCatalogSync: Boolean(installerInfo?.bestEffortCatalogSync),
        });
        assertElevatedOk(elevRes, { onError: setLastErrorBanner });

        const prevDrive = mountSpec.previousDriveLetter || null;
        const prevSubfolder =
          mountSpec.previousRootSubfolder !== undefined && mountSpec.previousRootSubfolder !== null
            ? validateRootSubfolder(mountSpec.previousRootSubfolder)
            : prevCfg.build.rootSubfolder;
        const newRamRoot = computeRamRoot(driveLetter, nextRootSubfolder);
        const driveDiffers = Boolean(prevDrive && prevDrive.toUpperCase() !== driveLetter.toUpperCase());
        const subfolderDiffers = prevSubfolder.toLowerCase() !== nextRootSubfolder.toLowerCase();
        const relinkOldRamRoot = driveDiffers
          ? computeRamRoot(prevDrive, prevSubfolder)
          : subfolderDiffers
            ? computeRamRoot(prevDrive || driveLetter, prevSubfolder)
            : '';

        return finalizeVolumeOperation(opCtx, {
          action: actionName,
          rebootRequired: elevRes.rebootRequired,
          driveLetter,
          rootSubfolder: nextRootSubfolder,
          ccacheMaxSizeMB: prevCfg.build.ccacheMaxSizeMB,
          generateManualReadme: prevCfg.build.generateManualReadme,
          oldDriveLetterForRefresh,
          relink:
            actionName === 'FinishPostRebootMount'
              ? { oldRamRoot: relinkOldRamRoot, newRamRoot, onlyIfTrackedProjects: true }
              : null,
          ownershipMode: 'managed',
          resolveActiveState: () => 'active',
          buildPendingPostRebootMount: (fresh) =>
            fresh.pendingPostRebootMount || {
              driveLetter,
              previousDriveLetter: mountSpec.previousDriveLetter || null,
              previousRootSubfolder: prevSubfolder,
              rootSubfolder: nextRootSubfolder,
              sizeGB,
              dynamic,
              blockSizeExp,
              label,
              defenderExclusion: sys?.defenderAvailable ? defenderExclusion : fresh.volume.defenderExclusion,
              createdAt: new Date().toISOString(),
            },
          buildVolumePatch: (fresh, { rebootRequired }) => ({
            driveLetter,
            sizeGB,
            dynamic,
            blockSizeExp,
            ...(rebootRequired ? {} : { fileSystem: 'NTFS' }),
            label,
            defenderExclusion: sys?.defenderAvailable ? defenderExclusion : fresh.volume.defenderExclusion,
            ...(installerInfo?.version ? { aimVersion: installerInfo.version } : {}),
          }),
          ...(mountSpec.rootSubfolder !== undefined
            ? {
                buildBuildPatch: (fresh) => ({
                  ...fresh.build,
                  rootSubfolder: nextRootSubfolder,
                }),
              }
            : {}),
        });
      }
    );
  }

  async function runActiveUpdateAim({
    cfg,
    sys,
    driveLetter,
    localInstallerPath,
    allowUnpinnedInstaller,
    dismountOtherAimDisks,
    forceDismount,
    effectiveUpdateAimSource,
    effectiveUpdateCleanReinstall,
  }) {
    const activeUpper = driveLetter.toUpperCase();
    const updateSid = await resolveCurrentUserSidOrThrow(elevatedClient);
    const activeRamRoot = computeRamRoot(activeUpper, cfg.build.rootSubfolder);
    const tempRelPath = cfg.build.rootSubfolder ? `${cfg.build.rootSubfolder}\\temp` : 'temp';

    let elevMountedNewVolume = false;
    return withPendingJob(
      {
        action: 'UpdateAim',
        targetDriveLetter: activeUpper,
        scope: 'volume',
        ramRoot: fs.existsSync(`${activeUpper}:\\`) ? activeRamRoot : null,
        nextState: 'rebuilding',
        emitProgress: true,
        rollbackConfig: createVolumeRollbackConfig({
          getMountedNewVolume: () => elevMountedNewVolume,
        }),
      },
      async ({ prevCfg }) => {
        try {
          // Q4: Skip OnDisk staging on driver-binary upgrades where REBOOT_REQUIRED may discard staged data.
          const psMigrationMode = 'None';

          return await withAcquiredAimInstaller(
            { installer, downloadsDir },
            {
              acquire: true,
              aimSource: effectiveUpdateAimSource,
              localInstallerPath,
              allowUnpinned: allowUnpinnedInstaller,
              affectedDisks: () => buildAffectedDisksSummary(sys, prevCfg, null, 'update-aim'),
              alreadyInstalled: false,
            },
            async (installerInfo) => {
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
                '-NewTempRelPath',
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
              const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs, {
                actionName: 'update-aim',
                uninstallDriver: false,
                requiresCatalogSync: Boolean(installerInfo?.requiresCatalogSync),
                bestEffortCatalogSync: Boolean(installerInfo?.bestEffortCatalogSync),
              });
              assertElevatedOk(elevRes);

              const nextAimVersion = installerInfo?.version || sys?.aimToolkit?.version || prevCfg.volume.aimVersion;
              return finalizeVolumeOperation(opCtx, {
                action: 'UpdateAim',
                rebootRequired: elevRes.rebootRequired,
                driveLetter: activeUpper,
                rootSubfolder: prevCfg.build.rootSubfolder,
                ccacheMaxSizeMB: prevCfg.build.ccacheMaxSizeMB,
                generateManualReadme: prevCfg.build.generateManualReadme,
                onMountedChange: (v) => {
                  elevMountedNewVolume = v;
                },
                relink: { oldRamRoot: activeRamRoot, newRamRoot: activeRamRoot },
                buildPendingPostRebootMount: () => ({
                  driveLetter: activeUpper,
                  previousDriveLetter: null,
                  previousRootSubfolder: prevCfg.build.rootSubfolder || '',
                  rootSubfolder: prevCfg.build.rootSubfolder || '',
                  sizeGB: prevCfg.volume.sizeGB,
                  dynamic: prevCfg.volume.dynamic,
                  blockSizeExp: prevCfg.volume.blockSizeExp,
                  label: prevCfg.volume.label,
                  defenderExclusion: Boolean(sys?.defenderAvailable && prevCfg.volume.defenderExclusion),
                  createdAt: new Date().toISOString(),
                }),
                buildVolumePatch: () => ({ aimVersion: nextAimVersion }),
              });
            }
          );
        } catch (err) {
          if (
            err?.code !== 'AIM_PINNED_UNAVAILABLE' &&
            err?.code !== 'AIM_TRUST_CONFIRM_REQUIRED' &&
            err?.code !== 'MIGRATION_CONFIRM_REQUIRED'
          ) {
            setLastErrorBanner(err.message);
          }
          throw err;
        }
      }
    );
  }

  async function runFreshInstallOrUpdate({
    rawPayload,
    cfg,
    sys,
    hadCachedProbe,
    isAimUpdateOnly,
    jobAction,
    updateAim,
    aimSource,
    localInstallerPath,
    allowUnpinnedInstaller,
    forceDismount,
    effectiveUpdateAimSource,
    effectiveUpdateCleanReinstall,
    installCcache,
    driveLetter,
    sizeGB,
    dynamic,
    blockSizeExp,
    label,
    rootSubfolder,
    ccacheMaxSizeMB,
    ccacheEnabled,
    defenderExclusion,
  }) {
    const userSid = isAimUpdateOnly ? '' : await resolveCurrentUserSidOrThrow(elevatedClient);

    const targetRamRoot = driveLetter ? computeRamRoot(driveLetter, rootSubfolder) : null;
    const lockCheckRamRoot = isAimUpdateOnly && cfg.state !== 'active' ? null : targetRamRoot;
    const secondaryRamRoot = !isAimUpdateOnly && rootSubfolder && driveLetter ? `${driveLetter}:\\` : null;

    const willAcquireInstaller =
      !sys?.aimToolkit?.installed || updateAim || aimSource !== 'pinned' || Boolean(localInstallerPath);
    const trustPre = !willAcquireInstaller
      ? await preflightInstalledAimTrust(scanner, rawPayload, {
          installer,
          configStore,
          provisionerCatalog,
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
        try {
          return await withAcquiredAimInstaller(
            { installer, downloadsDir },
            {
              acquire: needsAcquire,
              aimSource: effectiveAimSource,
              localInstallerPath,
              allowUnpinned: effectiveAllowUnpinned,
              affectedDisks: () => trustPre?.affectedDisks || buildAffectedDisksSummary(sys, prevCfg, null, 'install'),
              alreadyInstalled: Boolean(sys?.aimToolkit?.installed) && isCleanReinstall,
            },
            async (installerInfo) => {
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
                const tempRelPath = rootSubfolder ? `${rootSubfolder}\\temp` : 'temp';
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
                  String(blockSizeExp),
                  '-TempRelPath',
                  tempRelPath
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
                psArgs,
                {
                  actionName: isAimUpdateOnly ? 'update-aim' : 'install',
                  uninstallDriver: false,
                  requiresCatalogSync: Boolean(installerInfo?.requiresCatalogSync),
                  bestEffortCatalogSync: Boolean(installerInfo?.bestEffortCatalogSync),
                }
              );
              assertElevatedOk(elevRes);

              const nextAimVersion = installerInfo?.version || sys?.aimToolkit?.version || prevCfg.volume.aimVersion;
              const preservedOwnership = isAimUpdateOnly ? prevCfg.ownershipMode : 'managed';

              return finalizeVolumeOperation(opCtx, {
                action: jobAction,
                rebootRequired: elevRes.rebootRequired,
                driveLetter,
                rootSubfolder: isAimUpdateOnly ? prevCfg.build.rootSubfolder : rootSubfolder,
                ccacheMaxSizeMB: isAimUpdateOnly ? prevCfg.build.ccacheMaxSizeMB : ccacheMaxSizeMB,
                ensureLayout: !(isAimUpdateOnly && prevCfg.state === 'dormant'),
                refreshExplorer: !isAimUpdateOnly,
                ownershipMode: preservedOwnership,
                resolveActiveState: () =>
                  isAimUpdateOnly
                    ? prevCfg.state === 'dormant'
                      ? 'dormant'
                      : driveLetter && fs.existsSync(`${driveLetter}:\\`)
                        ? 'active'
                        : prevCfg.state
                    : 'active',
                buildPendingPostRebootMount: () =>
                  !isAimUpdateOnly && driveLetter
                    ? {
                        driveLetter,
                        previousDriveLetter: null,
                        previousRootSubfolder: rootSubfolder || '',
                        rootSubfolder: rootSubfolder || '',
                        sizeGB,
                        dynamic,
                        blockSizeExp,
                        label,
                        defenderExclusion,
                        createdAt: new Date().toISOString(),
                      }
                    : null,
                buildVolumePatch: (fresh, { rebootRequired }) => ({
                  ...(isAimUpdateOnly
                    ? {}
                    : {
                        driveLetter,
                        sizeGB,
                        dynamic,
                        blockSizeExp,
                        ...(rebootRequired ? {} : { fileSystem: 'NTFS' }),
                        label,
                        defenderExclusion,
                      }),
                  aimVersion: nextAimVersion,
                }),
                buildBuildPatch: (fresh) => ({
                  ...fresh.build,
                  ...(isAimUpdateOnly ? {} : { rootSubfolder, ccacheMaxSizeMB, ccacheEnabled }),
                }),
              });
            }
          );
        } catch (err) {
          if (err?.code !== 'AIM_PINNED_UNAVAILABLE' && err?.code !== 'AIM_TRUST_CONFIRM_REQUIRED') {
            setLastErrorBanner(err.message);
          }
          throw err;
        }
      }
    );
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
    if (preserveData === true) {
      throw badRequest(
        isAimUpdateOnly
          ? 'preserveData is not supported for AIM Toolkit updates.'
          : 'preserveData is not supported for fresh RAMDisk installation.'
      );
    }
    if (migrationMode !== '' && migrationMode !== 'none') {
      throw badRequest(
        isAimUpdateOnly
          ? `Data migration mode '${migrationMode}' is not supported for AIM Toolkit driver upgrades.`
          : `Data migration mode '${migrationMode}' is not supported for fresh RAMDisk installation.`
      );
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
        throw badRequest(
          `Static RAMDisk size ${sizeGB} GB exceeds safe available virtual commit (${sys.maxStaticSizeGB} GB).`
        );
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

    const params = {
      rawPayload,
      cfg,
      sys,
      hadCachedProbe,
      isAimUpdateOnly,
      jobAction,
      updateAim,
      aimSource,
      localInstallerPath,
      allowUnpinnedInstaller,
      dismountOtherAimDisks,
      forceDismount,
      effectiveUpdateAimSource,
      effectiveUpdateCleanReinstall,
      installCcache,
      driveLetter,
      sizeGB,
      dynamic,
      blockSizeExp,
      label,
      rootSubfolder,
      ccacheMaxSizeMB,
      ccacheEnabled,
      defenderExclusion,
    };

    // R5: Active managed disk zero-reboot Rebuild upgrade orchestration
    if (isAimUpdateOnly && cfg.state === 'active' && cfg.ownershipMode === 'managed' && driveLetter) {
      const activeUpper = driveLetter.toUpperCase();
      const otherAimDisks = (sys?.aimDisks || []).filter(
        (d) => String(d.driveLetter || '').toUpperCase() !== activeUpper
      );
      if (otherAimDisks.length === 0 || dismountOtherAimDisks) {
        return runActiveUpdateAim(params);
      }
    }

    return runFreshInstallOrUpdate(params);
  }

  async function install(rawPayload = {}) {
    return installOrUpdateAim(rawPayload, false);
  }

  async function updateAim(rawPayload = {}) {
    return installOrUpdateAim(rawPayload, true);
  }

  async function runMountVolume(rawPayload = {}, { requirePostRebootSpec = false } = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot mount while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }

    const postRebootSpec = cfg.pendingPostRebootMount;
    if (requirePostRebootSpec) {
      if (!postRebootSpec) {
        throw conflictError('No pending post-reboot mount specification is present.');
      }
    } else if (!postRebootSpec && (cfg.ownershipMode !== 'managed' || !cfg.volume.driveLetter)) {
      throw conflictError('Mount is only available for a managed RAMDisk.');
    }

    const mountSpec = postRebootSpec || cfg.volume;
    const jobAction = postRebootSpec || requirePostRebootSpec ? 'FinishPostRebootMount' : 'Mount';
    const actionName = postRebootSpec || requirePostRebootSpec ? 'finish-post-reboot-mount' : 'mount';
    const trustPre = await preflightInstalledAimTrust(scanner, rawPayload, {
      installer,
      configStore,
      provisionerCatalog,
      actionName,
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
        ...(requirePostRebootSpec
          ? {
              preflightCheck: (fresh) => {
                if (!fresh.pendingPostRebootMount) {
                  throw conflictError('No pending post-reboot mount specification is present.');
                }
              },
            }
          : {}),
      },
      async ({ prevCfg }) => {
        const resolvedMountSpec = requirePostRebootSpec ? prevCfg.pendingPostRebootMount : mountSpec;
        const oldDriveLetterForRefresh = requirePostRebootSpec
          ? prevCfg.pendingPostRebootMount?.previousDriveLetter || null
          : postRebootSpec
            ? postRebootSpec.previousDriveLetter || null
            : null;
        return runMountFlow({
          actionName: jobAction,
          mountSpec: resolvedMountSpec,
          trustPre,
          prevCfg,
          oldDriveLetterForRefresh,
        });
      }
    );
  }

  async function mount(rawPayload = {}) {
    return runMountVolume(rawPayload, { requirePostRebootSpec: false });
  }

  async function finishPostRebootMount(rawPayload = {}) {
    return runMountVolume(rawPayload, { requirePostRebootSpec: true });
  }

  return { install, updateAim, mount, finishPostRebootMount };
}
