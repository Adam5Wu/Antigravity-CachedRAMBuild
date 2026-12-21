import fs from 'node:fs';
import {
  computeRamRoot,
  conflictError,
  ensureRamRootLayout,
  validateBooleanStrict,
  validateDriveLetter,
  validateIntRange,
  validateRootSubfolder,
} from '../config.mjs';

export function createAdoptActions({
  configStore,
  scanner,
  withPendingJob,
  buildStateSnapshot,
  bumpSeq,
}) {
  async function adopt(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot adopt while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }
    if (cfg.state === 'active') {
      throw conflictError('A RAMDisk is already active. Disconnect or remove it before adopting another disk.');
    }

    const sys = scanner.getCachedSystemProbe() || (await scanner.detectSystemEnvironment());
    const driveLetter = validateDriveLetter(rawPayload.driveLetter || sys?.aimDisks?.[0]?.driveLetter);
    const ccacheMaxSizeMB = validateIntRange(rawPayload.ccacheMaxSizeMB, cfg.build.ccacheMaxSizeMB ?? 2048, {
      min: 1,
      name: 'ccacheMaxSizeMB',
    });
    const ccacheEnabled = validateBooleanStrict(
      rawPayload.ccacheEnabled,
      cfg.build.ccacheEnabled,
      'ccacheEnabled'
    );

    const disk = (sys?.aimDisks || []).find((d) => String(d.driveLetter).toUpperCase() === driveLetter);
    if (!disk || !disk.mounted) {
      throw conflictError(`AIM RAMDisk '${driveLetter}:\\' is not mounted.`);
    }

    let rootSubfolder = '';
    if (rawPayload.rootSubfolder !== undefined) {
      rootSubfolder = validateRootSubfolder(rawPayload.rootSubfolder);
    } else {
      const rootBuilds = fs.existsSync(`${driveLetter}:\\builds`) || fs.existsSync(`${driveLetter}:\\cache`);
      if (rootBuilds) {
        rootSubfolder = '';
      } else {
        const entries = fs
          .readdirSync(`${driveLetter}:\\`)
          .filter((n) => !/^(System Volume Information|\$RECYCLE\.BIN)$/i.test(n));
        rootSubfolder = entries.length > 0 ? 'rambuild' : '';
      }
    }

    const ramRoot = computeRamRoot(driveLetter, rootSubfolder);

    return withPendingJob(
      {
        action: 'Adopt',
        targetDriveLetter: driveLetter,
        scope: 'volume',
        ramRoot,
        preflightCheck: (fresh) => {
          if (fresh.state === 'active') {
            throw conflictError('A RAMDisk is already active. Disconnect or remove it before adopting another disk.');
          }
        },
      },
      async () => {
        ensureRamRootLayout(ramRoot, ccacheMaxSizeMB);
        await scanner.runAdoptionDiscovery(ramRoot);

        await configStore.updateConfigAtomic((fresh) => ({
          ...fresh,
          state: 'active',
          ownershipMode: 'adopted',
          pendingJob: null,
          pendingPostRebootMount: null,
          volume: {
            ...fresh.volume,
            driveLetter,
            sizeGB: disk.sizeGB || fresh.volume.sizeGB,
            dynamic: disk.dynamic !== undefined ? Boolean(disk.dynamic) : fresh.volume.dynamic,
            blockSizeExp: disk.blockSizeExp || fresh.volume.blockSizeExp,
            fileSystem: disk.fileSystem || 'NTFS',
            label: disk.label || fresh.volume.label,
            aimVersion: sys?.aimToolkit?.version || fresh.volume.aimVersion,
          },
          build: {
            ...fresh.build,
            rootSubfolder,
            ccacheMaxSizeMB,
            ccacheEnabled,
          },
        }));

        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: false });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  async function takeOver() {
    const cfg = configStore.readConfigSync();
    if (cfg.pendingJob) {
      throw conflictError(`Cannot take over while '${cfg.pendingJob.action || 'job'}' is in progress.`);
    }
    if (cfg.ownershipMode !== 'adopted' || !cfg.volume.driveLetter) {
      throw conflictError('Take Over is only available for an active adopted RAMDisk.');
    }

    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    return withPendingJob(
      {
        action: 'TakeOver',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'volume',
        ramRoot: ramRoot && fs.existsSync(ramRoot) ? ramRoot : null,
        preflightCheck: (fresh) => {
          if (fresh.ownershipMode !== 'adopted' || !fresh.volume.driveLetter) {
            throw conflictError('Take Over is only available for an active adopted RAMDisk.');
          }
        },
      },
      async () => {
        const sys = await scanner.detectSystemEnvironment();
        const disk = (sys.aimDisks || []).find(
          (d) => String(d.driveLetter).toUpperCase() === cfg.volume.driveLetter.toUpperCase()
        );
        await configStore.updateConfigAtomic((fresh) => ({
          ...fresh,
          ownershipMode: 'managed',
          pendingJob: null,
          volume: {
            ...fresh.volume,
            sizeGB: disk?.sizeGB || fresh.volume.sizeGB,
            dynamic: disk?.dynamic !== undefined ? Boolean(disk.dynamic) : fresh.volume.dynamic,
            blockSizeExp: disk?.blockSizeExp || fresh.volume.blockSizeExp,
            label: disk?.label || fresh.volume.label,
            aimVersion: sys?.aimToolkit?.version || fresh.volume.aimVersion,
          },
        }));

        const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: false });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  return { adopt, takeOver };
}
