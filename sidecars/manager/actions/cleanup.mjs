import fs from 'node:fs';
import path from 'node:path';
import {
  badRequest,
  computeRamRoot,
  conflictError,
  syncCcacheConf,
  validatePluginName,
  validateProjectKey,
} from '../config.mjs';
import { deleteDirectorySafe, ensureDirSync, readJsonSafe, runExe } from '../fsSafe.mjs';

export function createCleanupActions({
  dataDir,
  configStore,
  scanner,
  withPendingJob,
  runPsProjectJunctionHelper,
  buildStateSnapshot,
  bumpSeq,
}) {
  async function clearPendingJobFlag() {
    await configStore.updateConfigAtomic((fresh) => ({ ...fresh, pendingJob: null }));
  }

  async function deleteBuild(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    const projectKey = validateProjectKey(rawPayload.projectKey);
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot) {
      throw conflictError('No active RAMDisk configured.');
    }

    const buildsRoot = path.resolve(path.join(ramRoot, 'builds'));
    const ramBuildRoot = path.resolve(path.join(buildsRoot, projectKey));
    const rel = path.relative(buildsRoot, ramBuildRoot);
    const relSegs = rel ? rel.split(/[\\/]/).filter(Boolean) : [];
    if (
      !rel ||
      path.isAbsolute(rel) ||
      relSegs.length !== 2 ||
      /^\.+$/.test(relSegs[0]) ||
      /^\.+$/.test(relSegs[1]) ||
      path.dirname(path.dirname(ramBuildRoot)).toLowerCase() !== buildsRoot.toLowerCase()
    ) {
      throw badRequest('Invalid projectKey path containment.');
    }

    return withPendingJob(
      {
        action: 'DeleteBuild',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'project',
        targetKey: projectKey,
        ramRoot,
      },
      async () => {
        const meta = readJsonSafe(path.join(ramBuildRoot, '.rambuild-meta.json'), null);
        const store = configStore.readProjectsSync();
        const stored = store.projects[projectKey] || null;
        const sourcePath = meta?.sourcePath || stored?.sourcePath || '';

        deleteDirectorySafe(ramBuildRoot);
        const parentDir = path.dirname(ramBuildRoot);
        try {
          const pStat = fs.lstatSync(parentDir);
          if (!pStat.isSymbolicLink() && pStat.isDirectory() && fs.readdirSync(parentDir).length === 0) {
            fs.rmdirSync(parentDir);
          }
        } catch {}

        if (sourcePath && fs.existsSync(sourcePath)) {
          await runPsProjectJunctionHelper('remove-project-junctions', {
            sourcePath,
            ramRoot,
            historicalRamRoots: stored?.historicalRamRoots || [],
            junctionedDirs: stored?.junctionedDirs || [],
          });
        }

        await configStore.removeProjectsKeysSafe([projectKey]);
        await clearPendingJobFlag();

        const snap = await buildStateSnapshot({ refreshScan: true });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  async function deletePluginData(rawPayload = {}) {
    const cfg = configStore.readConfigSync();
    const pluginName = validatePluginName(rawPayload.pluginName);
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot) {
      throw conflictError('No active RAMDisk configured.');
    }

    return withPendingJob(
      {
        action: 'DeletePluginData',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'plugin',
        targetKey: pluginName,
        ramRoot,
      },
      async () => {
        const pluginDir = path.join(ramRoot, 'plugins', pluginName);
        deleteDirectorySafe(pluginDir);
        await clearPendingJobFlag();

        const snap = await buildStateSnapshot({ refreshScan: true });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  async function clearCaches() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'ClearCaches',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'builds',
        ramRoot,
      },
      async ({ prevCfg }) => {
        const ccacheInfo = await scanner.detectCcacheInfo(prevCfg);
        const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
        let ccacheStat = null;
        try {
          ccacheStat = fs.lstatSync(ccacheDir);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (ccacheStat?.isSymbolicLink()) {
          deleteDirectorySafe(ccacheDir);
        } else if (ccacheInfo.installed && ccacheInfo.path) {
          try {
            await runExe(ccacheInfo.path, ['-C'], {
              timeoutMs: 10000,
              dataDir,
              extraEnv: { CCACHE_DIR: ccacheDir },
            });
          } catch {}
        } else if (ccacheStat && !ccacheStat.isSymbolicLink() && ccacheStat.isDirectory()) {
          for (const ent of fs.readdirSync(ccacheDir)) {
            if (ent.toLowerCase() === 'ccache.conf') continue;
            deleteDirectorySafe(path.join(ccacheDir, ent));
          }
        }
        syncCcacheConf(ramRoot, prevCfg.build.ccacheMaxSizeMB);

        for (const sub of ['cache\\sccache', 'cache\\go-build']) {
          const target = path.join(ramRoot, sub);
          let tStat = null;
          try {
            tStat = fs.lstatSync(target);
          } catch (err) {
            if (err?.code !== 'ENOENT') throw err;
          }
          if (tStat?.isSymbolicLink()) {
            deleteDirectorySafe(target);
          } else if (tStat && !tStat.isSymbolicLink() && tStat.isDirectory()) {
            for (const ent of fs.readdirSync(target)) {
              deleteDirectorySafe(path.join(target, ent));
            }
          }
        }

        // Empty temp\* children while preserving temp\ and temp\ccache\ (never touch plugins\ or cache\deps\pio-libdeps\)
        const tempDir = path.join(ramRoot, 'temp');
        let tempStat = null;
        try {
          tempStat = fs.lstatSync(tempDir);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (tempStat?.isSymbolicLink()) {
          deleteDirectorySafe(tempDir);
          ensureDirSync(tempDir);
        } else if (tempStat && !tempStat.isSymbolicLink() && tempStat.isDirectory()) {
          for (const ent of fs.readdirSync(tempDir)) {
            const full = path.join(tempDir, ent);
            if (ent.toLowerCase() === 'ccache') {
              let cStat = null;
              try {
                cStat = fs.lstatSync(full);
              } catch (err) {
                if (err?.code !== 'ENOENT') throw err;
              }
              if (cStat?.isSymbolicLink()) {
                deleteDirectorySafe(full);
              } else if (cStat && !cStat.isSymbolicLink() && cStat.isDirectory()) {
                for (const cEnt of fs.readdirSync(full)) {
                  deleteDirectorySafe(path.join(full, cEnt));
                }
              } else if (cStat) {
                deleteDirectorySafe(full);
              }
            } else {
              deleteDirectorySafe(full);
            }
          }
        }
        ensureDirSync(path.join(tempDir, 'ccache'));

        await clearPendingJobFlag();
        const snap = await buildStateSnapshot({ refreshScan: true });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  async function clearPooledDeps() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'ClearPooledDeps',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'builds',
        ramRoot,
      },
      async () => {
        const poolDir = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps');
        let poolStat = null;
        try {
          poolStat = fs.lstatSync(poolDir);
        } catch (err) {
          if (err?.code !== 'ENOENT') throw err;
        }
        if (poolStat?.isSymbolicLink()) {
          deleteDirectorySafe(poolDir);
        } else if (poolStat && !poolStat.isSymbolicLink() && poolStat.isDirectory()) {
          for (const ent of fs.readdirSync(poolDir)) {
            deleteDirectorySafe(path.join(poolDir, ent));
          }
        }
        await runPsProjectJunctionHelper('clean-dangling-libdeps', { ramRoot });
        await clearPendingJobFlag();

        const snap = await buildStateSnapshot({ refreshScan: true });
        bumpSeq();
        return { ok: true, state: snap };
      }
    );
  }

  async function pruneOrphans() {
    const cfg = configStore.readConfigSync();
    const ramRoot = cfg.volume.driveLetter ? computeRamRoot(cfg.volume.driveLetter, cfg.build.rootSubfolder) : null;
    if (!ramRoot || !fs.existsSync(ramRoot)) {
      throw conflictError('RAMDisk is not mounted.');
    }

    return withPendingJob(
      {
        action: 'PruneOrphans',
        targetDriveLetter: cfg.volume.driveLetter,
        scope: 'orphans',
        ramRoot,
      },
      async ({ prevCfg }) => {
        const { scan } = await scanner.discoverAndScanRamDisk(prevCfg, await scanner.detectCcacheInfo(prevCfg), {
          skipProbe: true,
        });
        const lockedOrphans = scan.builds.filter((b) => b.isOrphan && b.locked);
        if (lockedOrphans.length > 0) {
          throw conflictError(
            `Orphan '${lockedOrphans[0].projectKey}' is locked by PID ${lockedOrphans[0].locks[0].pid}.`
          );
        }

        let pruned = 0;
        const orphanKeys = [];
        for (const b of scan.builds) {
          if (!b.isOrphan) continue;
          if (deleteDirectorySafe(b.ramBuildRoot)) {
            pruned++;
          }
          const parentDir = path.dirname(b.ramBuildRoot);
          try {
            const pStat = fs.lstatSync(parentDir);
            if (!pStat.isSymbolicLink() && pStat.isDirectory() && fs.readdirSync(parentDir).length === 0) {
              fs.rmdirSync(parentDir);
            }
          } catch {}
          orphanKeys.push(b.projectKey);
        }
        await configStore.removeProjectsKeysSafe(orphanKeys, { pruneMissingSources: true });
        await clearPendingJobFlag();

        const snap = await buildStateSnapshot({ refreshScan: true });
        bumpSeq();
        return { ok: true, pruned, state: snap };
      }
    );
  }

  return {
    deleteBuild,
    deletePluginData,
    clearCaches,
    clearPooledDeps,
    pruneOrphans,
  };
}
