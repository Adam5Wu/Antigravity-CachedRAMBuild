import fs from 'node:fs';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  createDefaultConfig,
  validateBooleanStrict,
} from '../config.mjs';
import { isSubPath } from '../fsSafe.mjs';
import { buildElevatedReason, formatElevatedFailure } from '../elevatedClient.mjs';
import { buildPinnedUnavailablePlan, preflightInstalledAimTrust } from './trustPreflight.mjs';

export function createUninstallActions({
  downloadsDir,
  configStore,
  scanner,
  installer,
  elevatedClient,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  setJobProgress,
  clearActiveUiJob,
  setLastErrorBanner,
  bumpSeq,
}) {
  async function detachAllProjects(ramRoot) {
    const store = configStore.readProjectsSync();
    for (const ent of Object.values(store.projects)) {
      if (ent?.sourcePath && fs.existsSync(ent.sourcePath)) {
        await runPsProjectJunctionHelper('remove-project-junctions', {
          sourcePath: ent.sourcePath,
          ramRoot: ramRoot || ent.ramRoot || '',
          historicalRamRoots: ent.historicalRamRoots || [],
          junctionedDirs: ent.junctionedDirs || [],
        });
      }
    }
  }

  async function resetToDormant(prevBuild) {
    scanner.setRebootRequiredWhileMounted(false);
    const def = createDefaultConfig();
    await configStore.updateConfigAtomic(() => ({
      ...def,
      pendingPostRebootMount: null,
      build: { ...prevBuild, rootSubfolder: '' },
    }));
  }

  async function uninstall(rawPayload = {}, actionKey = 'uninstall') {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(
        `Cannot ${rawPayload.action || 'uninstall'} while '${cfg.pendingJob.action || 'job'}' is in progress.`
      );
    }

    const uninstallDriver = validateBooleanStrict(rawPayload.uninstallDriver, false, 'uninstallDriver');
    const forceDismount = validateBooleanStrict(rawPayload.forceDismount, false, 'forceDismount');
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    const mounted = Boolean(cfg.volume.driveLetter && fs.existsSync(`${cfg.volume.driveLetter}:\\`));

    if (cfg.state === 'reboot_required' || cfg.ownershipMode === 'adopted' || actionKey === 'returntodormant') {
      return withPendingJob(
        {
          action: 'Disconnect',
          targetDriveLetter: cfg.volume.driveLetter,
          scope: 'volume',
          ramRoot: mounted ? ramRoot : null,
        },
        async ({ prevCfg }) => {
          await detachAllProjects(ramRoot);
          await resetToDormant(prevCfg.build);
          const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
          bumpSeq();
          return { ok: true, state: snap };
        }
      );
    }

    // Managed disk unmount / uninstall
    const sys = await scanner.detectSystemEnvironment();
    const activeUpper = cfg.volume.driveLetter ? cfg.volume.driveLetter.toUpperCase() : null;
    const otherAimDisks = (sys.aimDisks || []).filter(
      (d) => !activeUpper || String(d.driveLetter).toUpperCase() !== activeUpper
    );
    if (uninstallDriver && otherAimDisks.length > 0) {
      throw conflictError('Cannot uninstall AIM Toolkit driver while other non-managed AIM virtual disks exist.');
    }

    const trustPre = uninstallDriver
      ? await preflightInstalledAimTrust(scanner, rawPayload, {
          installer,
          configStore,
          actionName: 'uninstall',
          setJobProgress,
        })
      : null;
    const isCleanUninstall = Boolean(uninstallDriver && trustPre?.mode === 'clean_uninstall');
    const provAction = uninstallDriver ? 'UninstallAll' : 'Unmount';
    return withPendingJob(
      {
        action: provAction,
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'volume',
        ramRoot: mounted ? ramRoot : null,
      },
      async ({ prevCfg }) => {
        let installerInfo = null;
        try {
          setJobProgress({
            action: provAction,
            phase: 'unmounting',
            message: isCleanUninstall
              ? 'Preparing clean uninstall of AIM Toolkit…'
              : uninstallDriver
                ? 'Preparing RAMDisk & AIM Toolkit removal…'
                : 'Preparing RAMDisk removal…',
          });

          const psArgs = ['-Action', provAction, '-OldDriveLetter', prevCfg.volume.driveLetter, '-WaitTimeoutSec', '30'];
          if (forceDismount || trustPre?.forceDismount) psArgs.push('-ForceDismount');
          if (uninstallDriver) psArgs.push('-UninstallDriver');

          if (isCleanUninstall) {
            try {
              installerInfo = await installer.acquireAimInstaller({ aimSource: trustPre.aimSource || 'pinned' });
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
                  actionName: 'uninstall',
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
          } else if (uninstallDriver && trustPre?.refreshTrustedAimHashes) {
            psArgs.push('-RefreshTrustedAimHashes', '-ExpectedInstalledDigest', trustPre.expectedInstalledDigest);
          }

          const baseReason = uninstallDriver
            ? `Unmount ${prevCfg.volume.driveLetter}:\\ & Uninstall AIM Toolkit`
            : `Unmount RAMDisk ${prevCfg.volume.driveLetter}:\\`;
          const reason = uninstallDriver
            ? buildElevatedReason(baseReason, {
                cleanUninstall: isCleanUninstall,
                affectedDiskLetters: (trustPre?.affectedDisks || []).map((d) => d.driveLetter),
                allowUnpinnedInstaller: Boolean(installerInfo && !installerInfo.isPinned),
                installerSha256: installerInfo?.sha256 || '',
                refreshTrustedAimHashes: Boolean(trustPre?.refreshTrustedAimHashes),
                expectedInstalledDigest: trustPre?.expectedInstalledDigest || '',
                changedSummary: trustPre?.changedSummary || [],
              })
            : buildElevatedReason(baseReason);

          const elevRes = await elevatedClient.invokeElevatedProvisioner(reason, psArgs);
          if (!elevRes.ok) {
            const err = new Error(formatElevatedFailure(elevRes));
            err.httpStatus = elevRes.exitCode === 1223 ? 409 : 500;
            err.exitCode = elevRes.exitCode;
            err.outcome = elevRes.outcome;
            setLastErrorBanner(err.message);
            throw err;
          }

          setJobProgress({
            action: provAction,
            phase: 'detaching',
            elevatedState: null,
            message: 'Detaching tracked project junctions…',
          });
          await detachAllProjects(ramRoot);

          setJobProgress({
            action: provAction,
            phase: 'finalizing',
            elevatedState: null,
            message: 'Refreshing environment state…',
          });
          await elevatedClient.refreshWindowsExplorerVolumeCache(null, prevCfg.volume.driveLetter);
          await resetToDormant(prevCfg.build);
          const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
          clearActiveUiJob();
          snap.activeJob = null;
          snap.seq = bumpSeq();
          return { ok: true, state: snap };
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

  return { uninstall };
}
