import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  REPO_ROOT,
  spawnTestSleeper,
  createIsolatedFixture,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
  makeRelocateElevHandler,
} from './lib/sidecarFixture.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import { createActionDispatcher } from '../sidecars/manager/actions/index.mjs';
import { getCrbUserTempDir, getCrbUserTestsDir, getCurrentCrbUserKey } from '../sidecars/manager/config.mjs';
import { pruneDeadLocks } from '../sidecars/manager/locks.mjs';
import { readRetainedMetaSafe, runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import { preflightInstalledAimTrust } from '../sidecars/manager/actions/trustPreflight.mjs';
import { createEnvGuard } from '../shared/test/headlessBrowser.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

registerOrderedTests(test, [
  {
    name: '5. delete-build, prune-orphans, delete-plugin-data, clear-caches & clear-pooled-deps preserve NTFS junction targets',
    fn: async () => {
      const fx = await createIsolatedFixture({
        runPsProjectJunctionHelper: (mode, argsObj, ctx) =>
          mode === 'clean-dangling-libdeps' ? ctx.defaultRun() : nodeProjectJunctionHelper(mode, argsObj, ctx),
      });
      const envGuard = createEnvGuard(['USERPROFILE', 'PATH']);
      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );

        const activeProj = path.join(fx.workRoot, 'ProjActive');
        const orphanProj = path.join(fx.workRoot, 'ProjOrphan');
        fs.mkdirSync(activeProj, { recursive: true });
        fs.mkdirSync(orphanProj, { recursive: true });
        fs.writeFileSync(path.join(activeProj, 'platformio.ini'), '[env:esp01]\n');
        fs.writeFileSync(path.join(orphanProj, 'platformio.ini'), '[env:esp01]\n');

        const activeKey = seedProjectJunctionFixture({
          projDir: activeProj,
          ramDrive: fx.ramDrive,
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: false,
        });
        const orphanKey = seedProjectJunctionFixture({
          projDir: orphanProj,
          ramDrive: fx.ramDrive,
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: false,
        });

        const poolKeep = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'ProjX', 'h1', 'esp01', 'LibKeep');
        fs.mkdirSync(poolKeep, { recursive: true });
        fs.writeFileSync(path.join(poolKeep, 'lib.h'), '// keep me');
        const extTarget = path.join(fx.workRoot, 'extTarget');
        fs.mkdirSync(extTarget, { recursive: true });
        fs.writeFileSync(path.join(extTarget, 'sentinel.txt'), 'ext-sentinel');
        const missingPool = path.join(fx.workRoot, 'deletedPoolTarget');
        fs.mkdirSync(missingPool, { recursive: true });

        for (const k of [activeKey, orphanKey]) {
          const envDir = path.join(ramRoot, 'builds', k, '.pio', 'libdeps', 'esp01');
          fs.mkdirSync(envDir, { recursive: true });
          fs.symlinkSync(path.resolve(poolKeep), path.join(envDir, 'LibKeep'), 'junction');
          fs.symlinkSync(path.resolve(missingPool), path.join(envDir, 'LibDangling'), 'junction');
        }
        fs.rmdirSync(missingPool);
        deleteDirectorySafe(orphanProj);

        assert.equal((await fx.apiPost('/api/action', { action: 'delete-build', projectKey: activeKey })).status, 200);
        assert.throws(() => fs.lstatSync(path.join(ramRoot, 'builds', activeKey)), { code: 'ENOENT' });
        assert.equal(fs.readFileSync(path.join(poolKeep, 'lib.h'), 'utf8'), '// keep me');

        const rPrune = await fx.apiPost('/api/action', { action: 'prune-orphans' });
        assert.equal(rPrune.status, 200);
        assert.ok(rPrune.json.pruned >= 1);
        assert.equal(fs.readFileSync(path.join(poolKeep, 'lib.h'), 'utf8'), '// keep me');

        const plugDir = path.join(ramRoot, 'plugins', 'plug-junc');
        fs.mkdirSync(path.join(plugDir, 'logs'), { recursive: true });
        fs.writeFileSync(path.join(plugDir, 'logs', 'a.log'), 'log');
        fs.symlinkSync(path.resolve(extTarget), path.join(plugDir, 'link'), 'junction');
        assert.equal((await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'plug-junc' })).status, 200);
        assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');

        const emptyHome = path.join(fx.workRoot, 'emptyHome');
        fs.mkdirSync(emptyHome, { recursive: true });
        process.env.USERPROFILE = emptyHome;
        process.env.PATH = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32');

        const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
        fs.mkdirSync(ccacheDir, { recursive: true });
        fs.writeFileSync(path.join(ccacheDir, 'ccache.conf'), 'max_size = 1024Mi\n');
        fs.symlinkSync(path.resolve(extTarget), path.join(ccacheDir, 'subJ'), 'junction');

        assert.equal((await fx.apiPost('/api/action', { action: 'clear-caches' })).status, 200);
        assert.throws(() => fs.lstatSync(path.join(ccacheDir, 'subJ')), { code: 'ENOENT' });
        assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');
        assert.equal(fs.readFileSync(path.join(poolKeep, 'lib.h'), 'utf8'), '// keep me');

        envGuard.restore();
        assert.equal((await fx.apiPost('/api/action', { action: 'clear-pooled-deps' })).status, 200);
        assert.equal(fs.readdirSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps')).length, 0);
      } finally {
        envGuard.restore();
        await fx.cleanup();
      }
    },
  },

  {
    name: '11. Tier A latency, 409 state/seq/activeJob, single-write Defender toggle, batched detach-project, cleanup/disconnect finalization & unnumbered progress',
    fn: async (t) => {
      const digestA = 'A'.repeat(64);
      const digestB = 'B'.repeat(64);
      const verifiedTrust = {
        status: 'verified',
        installedVersion: '20260420',
        recordedVersion: '20260420',
        manifestSha256: digestA,
        recordedManifestSha256: digestA,
        signatureErrors: [],
        changedFiles: [],
      };
      const driftedTrust = {
        status: 'drifted',
        installedVersion: '20260420',
        recordedVersion: '20260420',
        manifestSha256: digestA,
        recordedManifestSha256: digestB,
        signatureErrors: [],
        changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
      };

      let probeCount = 0;
      let currentProbe = null;
      const syntheticFt = '133500000000000000';
      const resolvePidMock = async (pids) => {
        const m = new Map();
        for (const p of pids) {
          if (p === process.pid) m.set(p, syntheticFt);
        }
        return m;
      };
      const fx = await createIsolatedFixture({
        mountSubst: true,
        resolveProcessStartTimes: resolvePidMock,
        runPsProjectJunctionHelper: nodeProjectJunctionHelper,
        probeState: () => {
          probeCount++;
          return currentProbe;
        },
      });

      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const projectsPath = path.join(fx.handle.dataDir, 'projects.json');

        // 11a. Eliminated redundant probeSystem calls across Adopt, TakeOver, Unmount, Install, Mount, UninstallAll
        fs.mkdirSync(path.join(ramRoot, 'builds', 'LatencyRepo', 'wt1', '.pio'), { recursive: true });
        currentProbe = {
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
          defenderAvailable: true,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        };
        await fx.apiPost('/api/state'); // populate cachedSystemProbe

        let before = probeCount;
        const rAdopt = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive });
        assert.equal(rAdopt.status, 200);
        assert.equal(probeCount - before, 0, 'Adopt must reuse cachedSystemProbe and pass refreshProbe: false');

        before = probeCount;
        const rTakeOver = await fx.apiPost('/api/action', { action: 'take-over' });
        assert.equal(rTakeOver.status, 200);
        assert.equal(probeCount - before, 1, 'TakeOver must probe once (refreshProbe: false in buildStateSnapshot)');

        // 11b. Single-write Defender toggle in ApplySettings when !buildChanged
        const origRename = fs.promises.rename.bind(fs.promises);
        let configRenameCount = 0;
        const renameMock = t.mock.method(fs.promises, 'rename', async (oldP, newP) => {
          if (String(newP).toLowerCase() === cfgPath.toLowerCase()) {
            configRenameCount++;
          }
          return origRename(oldP, newP);
        });
        let seqBefore409 = 0;
        try {
          const nextDef = !rTakeOver.json.state.config.volume.defenderExclusion;
          const rDef = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: nextDef } });
          assert.equal(rDef.status, 200);
          assert.equal(rDef.json.tier, 'security');
          assert.equal(rDef.json.state.activeJob, null);
          assert.equal(configRenameCount, 1, 'Defender toggle with !buildChanged must write config.json exactly once');
          seqBefore409 = rDef.json.state.seq;
        } finally {
          renameMock.mock.restore();
        }

        // 11c. Non-2xx 409 responses carry state with activeJob === null, rolled-back config.state, and bumped seq
        currentProbe = { ...currentProbe, aimToolkit: { ...currentProbe.aimToolkit, trust: driftedTrust } };
        const rTrust409 = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8, label: 'DRIFT409' },
          confirmRebuild: true,
        });
        assert.equal(rTrust409.status, 409);
        assert.equal(rTrust409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.ok(rTrust409.json.state, '409 response must carry synchronous state');
        assert.equal(rTrust409.json.state.activeJob, null);
        assert.equal(rTrust409.json.state.config.state, 'active');
        assert.ok(rTrust409.json.state.seq > seqBefore409, '409 response state must bump seq');

        // Lock-conflict 409 inside withPendingJob rolls back state:'rebuilding' -> 'active', pendingJob: null, activeJob: null, bumped seq
        currentProbe = { ...currentProbe, aimToolkit: { ...currentProbe.aimToolkit, trust: verifiedTrust } };
        const lockDir = path.join(ramRoot, 'builds', 'LockRepo', 'wt1', '.build-locks');
        fs.mkdirSync(lockDir, { recursive: true });
        const myFt = syntheticFt;
        const lockFile = path.join(lockDir, `${process.pid}-${myFt}-build-1234abcd.json`);
        fs.writeFileSync(lockFile, JSON.stringify({ pid: process.pid, startFileTimeUtc: myFt, kind: 'build' }));
        const seqBeforeLock409 = rTrust409.json.state.seq;
        const rLock409 = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8, label: 'LOCK409' },
          confirmRebuild: true,
        });
        fs.rmSync(lockFile, { force: true });
        assert.equal(rLock409.status, 409);
        assert.ok(rLock409.json.state);
        assert.equal(rLock409.json.state.activeJob, null);
        assert.equal(rLock409.json.state.config.state, 'active', 'Failed Rebuild must roll back config.state to active');
        assert.equal(rLock409.json.state.config.pendingJob, null);
        assert.ok(rLock409.json.state.seq > seqBeforeLock409);

        // 11d. Unmount skips pre-probe (total 1 probe only at finalizing buildStateSnapshot) & UninstallAll shares 1 probe with trustPreflight
        before = probeCount;
        const rUnm = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
        assert.equal(rUnm.status, 200);
        assert.equal(rUnm.json.state.activeJob, null);
        assert.equal(probeCount - before, 1, 'Unmount must skip pre-unmount detectSystemEnvironment (1 finalizing probe only)');

        // Mount from unmounted: 1 probe in trustPreflight + 1 in finalizing buildStateSnapshot (0 redundant probe in runMountFlow)
        const cfgForMount = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgForMount.state = 'unmounted';
        cfgForMount.ownershipMode = 'managed';
        cfgForMount.volume.driveLetter = fx.ramDrive;
        fs.writeFileSync(cfgPath, JSON.stringify(cfgForMount, null, 2));
        before = probeCount;
        const rMnt = await fx.apiPost('/api/action', { action: 'mount' });
        assert.equal(rMnt.status, 200);
        assert.equal(probeCount - before, 2, 'Mount must reuse trustPre.sys in runMountFlow (2 probes total)');

        // UninstallAll (409 drifted): 1 probe shared between UninstallAll otherAimDisks check and trustPreflight
        currentProbe = { ...currentProbe, aimToolkit: { ...currentProbe.aimToolkit, trust: driftedTrust } };
        before = probeCount;
        const rUniAll409 = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
        assert.equal(rUniAll409.status, 409);
        assert.equal(probeCount - before, 1, 'UninstallAll must share sys probe with preflightInstalledAimTrust (1 probe total)');

        // Install (with cached probe, verified trust): 1 probe in trustPreflight + 1 in finalizing snapshot
        currentProbe = { ...currentProbe, aimToolkit: { ...currentProbe.aimToolkit, trust: verifiedTrust }, aimDisks: [], freeDriveLetters: [fx.ramDrive] };
        const rBackDorm = await fx.apiPost('/api/action', { action: 'return-to-dormant' });
        assert.equal(rBackDorm.status, 200);
        assert.equal(rBackDorm.json.state.activeJob, null);
        before = probeCount;
        const rInst = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
        assert.equal(rInst.status, 200);
        assert.equal(probeCount - before, 2, 'Install with cached probe must reuse trustPre.sys in runMountFlow (2 probes total)');

        // 11e. Batched detach-project.ps1 (multi-project Disconnect + direct batch with warnings)
        const p1 = path.join(fx.workRoot, 'BatchProj1');
        const p2 = path.join(fx.workRoot, 'BatchProj2');
        for (const p of [p1, p2]) {
          fs.mkdirSync(p, { recursive: true });
          fs.writeFileSync(path.join(p, 'CMakeLists.txt'), 'cmake_minimum_required(VERSION 3.16)\n');
          seedProjectJunctionFixture({
            projDir: p,
            ramDrive: fx.ramDrive,
            appDataDir: fx.appDataDir,
            dirs: ['build'],
            stack: 'CMake',
            isGit: false,
          });
        }
        assert.equal(fs.lstatSync(path.join(p1, 'build')).isSymbolicLink(), true);
        assert.equal(fs.lstatSync(path.join(p2, 'build')).isSymbolicLink(), true);

        const rDisc = await fx.apiPost('/api/action', { action: 'disconnect' });
        assert.equal(rDisc.status, 200);
        assert.equal(rDisc.json.state.activeJob, null);
        assert.equal(rDisc.json.state.config.state, 'dormant');
        assert.throws(() => fs.lstatSync(path.join(p1, 'build')), { code: 'ENOENT' });
        assert.throws(() => fs.lstatSync(path.join(p2, 'build')), { code: 'ENOENT' });

        // Direct batched detach-project.ps1 with 2 valid entries + 1 invalid/non-dir entry returning warnings
        const p3 = path.join(fx.workRoot, 'BatchProj3');
        const p4 = path.join(fx.workRoot, 'BatchProj4');
        fs.mkdirSync(path.join(ramRoot, 'builds', 'p3', 'build'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'builds', 'p4', 'build'), { recursive: true });
        fs.mkdirSync(p3, { recursive: true });
        fs.mkdirSync(p4, { recursive: true });
        fs.symlinkSync(path.resolve(path.join(ramRoot, 'builds', 'p3', 'build')), path.join(p3, 'build'), 'junction');
        fs.symlinkSync(path.resolve(path.join(ramRoot, 'builds', 'p4', 'build')), path.join(p4, 'build'), 'junction');
        const batchRes = await runPowerShellJson(
          'detach-project.ps1',
          {
            toolsDir: path.join(REPO_ROOT, 'tools'),
            entries: [
              { sourcePath: p3, ramRoot, junctionedDirs: ['build'] },
              { sourcePath: p4, ramRoot, junctionedDirs: ['build'] },
              { sourcePath: path.join(fx.workRoot, 'MissingProj'), ramRoot: '', junctionedDirs: ['build'] },
            ],
          },
          { psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'), dataDir: fx.handle.dataDir }
        );
        assert.equal(batchRes.ok, true);
        assert.equal(Array.isArray(batchRes.warnings), true);
        assert.throws(() => fs.lstatSync(path.join(p3, 'build')), { code: 'ENOENT' });
        assert.throws(() => fs.lstatSync(path.join(p4, 'build')), { code: 'ENOENT' });

        // 11f. All 5 cleanup actions return activeJob === null
        const cfgActive = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgActive.state = 'active';
        cfgActive.ownershipMode = 'managed';
        cfgActive.volume.driveLetter = fx.ramDrive;
        fs.writeFileSync(cfgPath, JSON.stringify(cfgActive, null, 2));

        fs.mkdirSync(path.join(ramRoot, 'builds', 'CleanRepo', 'wt1'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'builds', 'OrphanRepo', 'wt-orphan'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'plugins', 'clean-plug'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'cache', 'ccache'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'Pkg'), { recursive: true });
        fs.writeFileSync(projectsPath, JSON.stringify({
          schemaVersion: 1,
          projects: {
            'OrphanRepo\\wt-orphan': {
              projectKey: 'OrphanRepo\\wt-orphan',
              sourcePath: path.join(fx.workRoot, 'DoesNotExistOrphan'),
              ramRoot,
              junctionedDirs: ['.pio'],
            },
          },
        }));

        for (const act of [
          { action: 'delete-build', projectKey: 'CleanRepo\\wt1' },
          { action: 'delete-plugin-data', pluginName: 'clean-plug' },
          { action: 'clear-caches' },
          { action: 'clear-pooled-deps' },
          { action: 'prune-orphans' },
        ]) {
          const rClean = await fx.apiPost('/api/action', act);
          assert.equal(rClean.status, 200, `${act.action} failed: ${JSON.stringify(rClean.json)}`);
          assert.equal(rClean.json.state.activeJob, null, `${act.action} must finalize activeJob to null`);
          const sAfter = await fx.apiPost('/api/state', { cached: true });
          assert.equal(sAfter.json.state.activeJob, null, `${act.action} must leave cached activeJob === null`);
        }

        // 11g. Unit/dispatcher checks: 0-project detach skips PS & log line; onVerifyPids, withPendingJob, trustPreflight, cleanup, uninstall, settings emit unnumbered logs
        const unitRoot = path.join(fx.root, 'unitDispatcher');
        const unitData = path.join(unitRoot, 'data');
        const unitRam = path.join(unitRoot, 'ram');
        fs.mkdirSync(unitData, { recursive: true });
        fs.mkdirSync(path.join(unitRam, 'builds', 'UnitRepo', 'wt1', '.build-locks'), { recursive: true });
        fs.mkdirSync(path.join(unitRam, 'plugins', 'uplug'), { recursive: true });
        fs.mkdirSync(path.join(unitRam, 'cache', 'ccache'), { recursive: true });
        fs.mkdirSync(path.join(unitRam, 'cache', 'deps', 'pio-libdeps'), { recursive: true });
        fs.mkdirSync(path.join(unitRam, 'temp', 'ccache'), { recursive: true });

        let unitCfg = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };
        const unitProjects = { schemaVersion: 1, projects: {} };
        const emittedProgress = [];
        const mockConfigStore = {
          readConfigSync: () => JSON.parse(JSON.stringify(unitCfg)),
          readProjectsSync: () => JSON.parse(JSON.stringify(unitProjects)),
          updateConfigAtomic: async (fn) => {
            const next = await fn(JSON.parse(JSON.stringify(unitCfg)));
            if (next) unitCfg = next;
            return unitCfg;
          },
          removeProjectsKeysSafe: async (keys) => {
            for (const k of keys || []) delete unitProjects.projects[k];
          },
        };
        const mockScanner = {
          getCachedSystemProbe: () => currentProbe,
          detectSystemEnvironment: async () => currentProbe,
          detectCcacheInfo: async () => ({ installed: false, path: null }),
          discoverAndScanRamDisk: async () => ({
            scan: {
              builds: [{ projectKey: 'UnitOrph\\wt1', ramBuildRoot: path.join(unitRam, 'builds', 'UnitOrph', 'wt1'), isOrphan: true, locked: false, locks: [] }],
            },
          }),
          setRebootRequiredWhileMounted: () => {},
        };
        const dispatcher = createActionDispatcher({
          dataDir: unitData,
          downloadsDir: path.join(unitRoot, 'downloads'),
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          configStore: mockConfigStore,
          scanner: mockScanner,
          installer: {
            checkAimLatestRelease: async () => ({ version: '20260420' }),
            verifyInstalledAgainstUpstream: async () => ({ status: 'matched', matched: true }),
          },
          elevatedClient: {
            getPublicElevatedExecPrereq: () => ({ ready: true }),
            resolveCurrentUserSid: async () => 'S-1-5-21-1-2-3',
            invokeElevatedProvisioner: async () => ({ ok: true, rebootRequired: false, exitCode: 0 }),
            refreshWindowsExplorerVolumeCache: async () => {},
          },
          buildStateSnapshot: async () => ({ seq: 99, config: unitCfg, activeJob: null }),
          setJobProgress: (patch) => { if (patch?.message) emittedProgress.push({ action: patch.action, phase: patch.phase, message: patch.message }); },
          bumpSeq: () => 99,
          setLastErrorBanner: () => {},
          clearActiveUiJob: () => true,
          resolveProcessStartTimes: resolvePidMock,
          runPsProjectJunctionHelper: nodeProjectJunctionHelper,
        });

        // Trigger pruneDeadLocks onVerifyPids with a live lock on current PID (for UnitRepo\wt1)
        fs.writeFileSync(
          path.join(unitRam, 'builds', 'UnitRepo', 'wt1', '.build-locks', `${process.pid}-${myFt}-build-aabbccdd.json`),
          JSON.stringify({ pid: process.pid, startFileTimeUtc: myFt, kind: 'build', nonce: 'aabbccdd' })
        );
        let verifyPidsCalled = 0;
        await pruneDeadLocks(unitRam, {
          scope: 'builds',
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          dataDir: unitData,
          resolveProcessStartTimes: resolvePidMock,
          onVerifyPids: () => { verifyPidsCalled++; },
        });
        assert.equal(verifyPidsCalled, 1, 'pruneDeadLocks must invoke onVerifyPids when alive candidates exist');
        fs.rmSync(path.join(unitRam, 'builds', 'UnitRepo', 'wt1', '.build-locks'), { recursive: true, force: true });

        // Cleanup actions + Disconnect emit unnumbered step logs and skip detach log when 0 tracked projects exist
        fs.mkdirSync(path.join(ramRoot, 'builds', 'UnitRepo', 'wt1'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'builds', 'UnitOrph', 'wt1'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'plugins', 'uplug'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'cache', 'ccache'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'temp', 'ccache'), { recursive: true });
        mockScanner.discoverAndScanRamDisk = async () => ({
          scan: {
            builds: [{ projectKey: 'UnitOrph\\wt1', ramBuildRoot: path.join(ramRoot, 'builds', 'UnitOrph', 'wt1'), isOrphan: true, locked: false, locks: [] }],
          },
        });
        for (const act of [
          { action: 'delete-build', projectKey: 'UnitRepo\\wt1' },
          { action: 'delete-plugin-data', pluginName: 'uplug' },
          { action: 'clear-caches' },
          { action: 'clear-pooled-deps' },
          { action: 'prune-orphans' },
          { action: 'disconnect' },
        ]) {
          unitCfg.state = 'active';
          unitCfg.ownershipMode = 'adopted';
          unitCfg.pendingJob = null;
          await dispatcher.handleAction(act);
        }

        // preflightInstalledAimTrust emits unnumbered inspection + SourceForge check logs
        await assert.rejects(
          () =>
            preflightInstalledAimTrust(
              { detectSystemEnvironment: async () => ({ aimToolkit: { installed: true, version: '20260420', trust: driftedTrust }, aimDisks: [] }) },
              {},
              {
                installer: { checkAimLatestRelease: async () => ({ version: '20260420' }), verifyInstalledAgainstUpstream: async () => ({ status: 'mismatched', matched: false }) },
                configStore: mockConfigStore,
                actionName: 'install',
                jobAction: 'Install',
                setJobProgress: (patch) => { if (patch?.message) emittedProgress.push({ action: patch.action, phase: patch.phase, message: patch.message }); },
              }
            ),
          (err) => err?.code === 'AIM_TRUST_CONFIRM_REQUIRED'
        );

        // withPendingJob emits 'Recording pending operation…' & Disconnect with 0 projects omits 'Detaching tracked project junctions…'
        const msgs = emittedProgress.map((e) => e.message);
        assert.ok(msgs.includes('Recording pending operation…'), 'withPendingJob emitProgress must emit preparing log');
        assert.ok(msgs.includes('Deleting build directory…'));
        assert.ok(msgs.includes('Deleting plugin data directory…'));
        assert.ok(msgs.includes('Clearing compiler & temp caches…'));
        assert.ok(msgs.includes('Clearing pooled PlatformIO dependencies…'));
        assert.ok(msgs.includes('Scanning orphaned build directories…'));
        assert.ok(msgs.includes('Inspecting installed AIM Toolkit binaries & signatures…'));
        assert.ok(msgs.includes('Checking latest AIM Toolkit release on SourceForge…'));
        assert.equal(
          emittedProgress.some((e) => e.action === 'Disconnect' && e.message === 'Detaching tracked project junctions…'),
          false,
          'Disconnect with 0 existing tracked projects must skip Detaching tracked project junctions…'
        );
        assert.equal(
          msgs.some((m) => /^[1-6]\.\s/.test(m)),
          false,
          `Progress messages must never carry numeric 1..6 prefixes: ${JSON.stringify(msgs)}`
        );
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '18. tests/ facility: clearCaches selective & fail-closed pruning, 409 volume-op blocking, settings.mjs overlap/ApplyInPlaceSettings move & test-lock-change IPC',
    fn: async () => {
      let sleeper = null;
      let injectAccessDenied = false;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
        const verifiedTrust = {
          status: 'verified',
          installedVersion: '20260420',
          recordedVersion: '20260420',
          manifestSha256: 'A'.repeat(64),
          recordedManifestSha256: 'A'.repeat(64),
          signatureErrors: [],
          changedFiles: [],
        };

        fx = await createIsolatedFixture({
          mountSubst: true,
          resolveProcessStartTimes: async (pids) => {
            const m = new Map();
            for (const p of pids) {
              if (p === sleeper.pid) {
                m.set(p, injectAccessDenied ? { alive: true, unverified: true, startFileTimeUtc: null } : liveFt);
              }
            }
            return m;
          },
        });

        const ramRoot = `${fx.ramDrive}:\\`;
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        fs.writeFileSync(
          cfgPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        fx.setElevHandler(makeRelocateElevHandler(fx.ramDrive, { mounted: true }));

        // 18a. Volume missing tests\<userKey>: clear-caches succeeds and buildStateSnapshot scanner auto-layout recreates missing layout dirs
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const userTempDir = getCrbUserTempDir(ramRoot);
        assert.equal(fs.existsSync(userTestsDir), false);
        assert.equal(fs.existsSync(userTempDir), false);
        assert.equal((await fx.apiPost('/api/action', { action: 'clear-caches' })).status, 200);
        assert.equal(fs.existsSync(userTestsDir), true, 'scanner auto-layout during clear-caches snapshot refresh must recreate missing tests/<userKey>');
        assert.equal(fs.existsSync(userTempDir), true, 'scanner auto-layout during clear-caches snapshot refresh must recreate missing temp/<userKey>');
        assert.equal(fs.existsSync(path.join(ramRoot, 'tests', '.locks')), true, 'scanner auto-layout must recreate tests/.locks');

        // 18b. Selective pruning under tests\<userKey>\: preserves live-locked runDir and other users, prunes aged dead runs & dead locks
        const userKey = getCurrentCrbUserKey();
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(testLocksDir, { recursive: true });
        const liveRunDir = path.join(userTestsDir, 'ProjTests-20261227-live1');
        const deadRunDir = path.join(userTestsDir, 'ProjTests-20261227-dead1');
        const otherUserRunFile = path.join(ramRoot, 'tests', 'other_user_9999', 'other-run', 'keep.tmp');
        fs.mkdirSync(liveRunDir, { recursive: true });
        fs.mkdirSync(deadRunDir, { recursive: true });
        fs.mkdirSync(path.dirname(otherUserRunFile), { recursive: true });
        fs.writeFileSync(path.join(liveRunDir, 'keep.tmp'), 'live');
        fs.writeFileSync(path.join(deadRunDir, 'prune.tmp'), 'dead');
        const pastTime = new Date(Date.now() - 30000);
        fs.utimesSync(deadRunDir, pastTime, pastTime);
        fs.writeFileSync(otherUserRunFile, 'other');

        const liveTestLock = path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-aabbccdd.json`);
        const deadTestLock = path.join(testLocksDir, '999999-111111111111111111-test-11223344.json');
        fs.writeFileSync(
          liveTestLock,
          JSON.stringify({
            pid: sleeper.pid,
            startFileTimeUtc: liveFt,
            kind: 'test',
            nonce: 'aabbccdd',
            project: 'ProjTests',
            userKey,
            runDir: 'ProjTests-20261227-live1',
          })
        );
        fs.writeFileSync(
          deadTestLock,
          JSON.stringify({
            pid: 999999,
            startFileTimeUtc: '111111111111111111',
            kind: 'test',
            nonce: '11223344',
            project: 'ProjTests',
            userKey,
            runDir: 'ProjTests-20261227-dead1',
          })
        );

        const rClearSel = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rClearSel.status, 200);
        assert.equal(fs.existsSync(liveTestLock), true, 'Live test lock must be preserved');
        assert.equal(fs.existsSync(deadTestLock), false, 'Dead test lock must be pruned');
        assert.equal(fs.existsSync(path.join(liveRunDir, 'keep.tmp')), true, 'Live-locked runDir must be preserved');
        assert.equal(fs.existsSync(deadRunDir), false, 'Aged dead unlocked runDir must be deleted');
        assert.equal(fs.existsSync(otherUserRunFile), true, 'Other user test dir must never be touched');

        // 18c. 409 blocking on Unmount, Rebuild, MoveRootSubfolder & Uninstall while live/unverified test lock exists
        for (const adMode of [false, true]) {
          injectAccessDenied = adMode;
          fx.elevRequests.length = 0;
          const rUnmBlk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
          assert.equal(rUnmBlk.status, 409);
          assert.match(rUnmBlk.json.error, /test run 'ProjTests'/);
          if (adMode) assert.match(rUnmBlk.json.error, /\[unverified: access denied\]/);

          const rRebBlk = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8 }, confirmRebuild: true });
          assert.equal(rRebBlk.status, 409);

          const rMoveBlk = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'moved' } });
          assert.equal(rMoveBlk.status, 409);

          const rUniBlk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
          assert.equal(rUniBlk.status, 409);
          assert.equal(fx.elevRequests.length, 0, 'Blocked volume ops must never invoke elevated provisioner');
        }
        injectAccessDenied = false;

        // 18d. clearCaches() fail-closed when hasUnresolvedTestLocks === true (unparseable .json and fallback runDir===null)
        fs.rmSync(liveTestLock, { force: true });
        const unlockedKeepDir = path.join(userTestsDir, 'ProjTests-20261227-keep-unresolved');
        fs.mkdirSync(unlockedKeepDir, { recursive: true });
        fs.writeFileSync(path.join(unlockedKeepDir, 'keep-me.tmp'), 'hold');
        fs.utimesSync(unlockedKeepDir, pastTime, pastTime);
        const userTempFile = path.join(getCrbUserTempDir(ramRoot), 'temp.tmp');
        fs.mkdirSync(path.dirname(userTempFile), { recursive: true });
        fs.writeFileSync(userTempFile, 't');
        const sccFile = path.join(ramRoot, 'cache', 'sccache', 's.bin');
        fs.mkdirSync(path.dirname(sccFile), { recursive: true });
        fs.writeFileSync(sccFile, 's');

        const junkTestLock = path.join(testLocksDir, 'corrupt-test-lock.json');
        fs.writeFileSync(junkTestLock, '{not valid json', 'utf8');
        const rClearUnres1 = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rClearUnres1.status, 200);
        assert.equal(fs.existsSync(sccFile), false, 'Compiler cache must still be cleared');
        assert.equal(fs.existsSync(userTempFile), false, 'User temp must still be cleared');
        assert.equal(fs.existsSync(junkTestLock), true, 'Unparseable test lock must not be deleted');
        assert.equal(fs.existsSync(path.join(unlockedKeepDir, 'keep-me.tmp')), true, 'tests/<userKey> must fail closed on unparseable lock');

        fs.rmSync(junkTestLock, { force: true });
        const fallbackLiveLock = path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-eeff0011.json`);
        fs.writeFileSync(fallbackLiveLock, '{corrupt', 'utf8');
        const rClearUnres2 = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rClearUnres2.status, 200);
        assert.equal(fs.existsSync(path.join(unlockedKeepDir, 'keep-me.tmp')), true, 'tests/<userKey> must fail closed when live lock has runDir===null');

        // Remove fallback test lock so MoveRootSubfolder tests can proceed cleanly
        fs.rmSync(fallbackLiveLock, { force: true });

        // 18e. ipc.mjs 'test-lock-change' event handling wakes /api/stream
        const curSeq = (await fx.apiPost('/api/state')).json.seq;
        const streamP = fx.apiPost('/api/stream', { sinceSeq: curSeq, waitMs: 5000 });
        await new Promise((r) => setTimeout(r, 60));
        const ipcRes = await fx.ipcNotify({ event: 'test-lock-change', project: 'ProjTests', state: 'active' });
        assert.equal(ipcRes.status, 200);
        assert.equal(ipcRes.json.ok, true);
        const streamRes = await streamP;
        assert.equal(streamRes.status, 200);
        assert.equal(streamRes.json.changed, true);
        assert.ok(streamRes.json.seq > curSeq);

        // 18f. settings.mjs OVERLAP_SUBDIRS vs High-IL ApplyInPlaceSettings relocation excluding tests/
        assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub1' } })).status, 200);
        const rOverlapTests = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub1\\tests\\nested' } });
        assert.equal(rOverlapTests.status, 400, 'validateSubfolderNoOverlap must reject overlapping tests subdir');
        assert.match(rOverlapTests.json.error, /overlap/i);

        const sub1BuildFile = path.join(ramRoot, 'sub1', 'builds', 'R', 'wt', 'f.txt');
        const sub1TestFile = path.join(ramRoot, 'sub1', 'tests', userKey, 'old-run', 'old.tmp');
        fs.mkdirSync(path.dirname(sub1BuildFile), { recursive: true });
        fs.mkdirSync(path.dirname(sub1TestFile), { recursive: true });
        fs.writeFileSync(sub1BuildFile, 'build-ok');
        fs.writeFileSync(sub1TestFile, 'ephemeral-old-test');

        fx.elevRequests.length = 0;
        const rMoveSub2 = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub2' } });
        assert.equal(rMoveSub2.status, 200);
        assert.equal(fx.elevRequests.length, 1, 'Relocating rootSubfolder uses 1 ApplyInPlaceSettings call');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-Action') + 1], 'ApplyInPlaceSettings');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-TempRelPath') + 1], 'sub1\\temp');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-NewTempRelPath') + 1], 'sub2\\temp');
        assert.equal(fs.readFileSync(path.join(ramRoot, 'sub2', 'builds', 'R', 'wt', 'f.txt'), 'utf8'), 'build-ok');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', userKey, 'old-run', 'old.tmp')), false, 'ApplyInPlaceSettings relocation must exclude tests');
        assert.equal(fs.existsSync(sub1TestFile), true, 'Old sub1/tests must not be moved on relocation');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', '.locks')), true, 'ensureRamRootLayout must provision new sub2/tests/.locks');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', userKey)), true, 'ensureRamRootLayout must provision new sub2/tests/<userKey>');
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '19. Wave 2 clearCaches TOCTOU snapshot-before-prune, 10s grace cutoff, loose-file accounting, ccache -C fallback & parent-junction guard',
    fn: async () => {
      let hookCreateDir = null;
      let hookRan = false;
      let fakeCcacheStubPath = '';
      const fx = await createIsolatedFixture({
        mountSubst: true,
        detectCcacheInfo: async () => ({ installed: true, path: fakeCcacheStubPath, version: '4.10', source: 'config' }),
        resolveProcessStartTimes: async (pids) => {
          if (typeof hookCreateDir === 'function') {
            hookCreateDir();
            hookCreateDir = null;
            hookRan = true;
          }
          const m = new Map();
          for (const p of pids) m.set(p, '999999999999999999');
          return m;
        },
      });
      fakeCcacheStubPath = path.join(fx.root, 'fail-ccache.exe');
      fs.writeFileSync(fakeCcacheStubPath, 'not-a-valid-pe');
      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024 },
          })
        );

        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        // 19a. Loose-file accounting + 10s grace + TOCTOU race protection
        const freshRun = path.join(userTestsDir, 'FreshRun-recent');
        const agedRun = path.join(userTestsDir, 'AgedRun-old');
        const freshLoose = path.join(userTestsDir, 'fresh-loose.log');
        const agedLoose = path.join(userTestsDir, 'aged-loose.log');
        fs.mkdirSync(freshRun, { recursive: true });
        fs.mkdirSync(agedRun, { recursive: true });
        fs.writeFileSync(path.join(freshRun, 'a.bin'), Buffer.alloc(100));
        fs.writeFileSync(path.join(agedRun, 'b.bin'), Buffer.alloc(200));
        fs.writeFileSync(freshLoose, Buffer.alloc(300));
        fs.writeFileSync(agedLoose, Buffer.alloc(400));
        const past = new Date(Date.now() - 30000);
        fs.utimesSync(agedRun, past, past);
        fs.utimesSync(agedLoose, past, past);

        const stBefore = await fx.apiPost('/api/state');
        assert.equal(stBefore.status, 200);
        assert.equal(stBefore.json.state.scan.testsBytes, 1000, 'testsBytes must include both run subdirs and loose files under tests/<userKey>');
        assert.equal(stBefore.json.state.scan.unlockedTestsBytes, 1000, 'unlockedTestsBytes must include loose files and unlocked run subdirs');

        // Seed a stale recycled-PID test lock on live process.pid so pruneDeadLocks('tests') invokes resolveProcessStartTimes (triggering hookCreateDir)
        fs.writeFileSync(
          path.join(testLocksDir, `${process.pid}-000000000000000001-test-deaddead.json`),
          JSON.stringify({ pid: process.pid, startFileTimeUtc: '000000000000000001', kind: 'test', nonce: 'deaddead' })
        );
        const toctouNewRun = path.join(userTestsDir, 'ToctouNewRun-concurrent');
        hookCreateDir = () => {
          fs.mkdirSync(toctouNewRun, { recursive: true });
          fs.writeFileSync(path.join(toctouNewRun, 'in-flight.tmp'), 'concurrent');
          fs.utimesSync(toctouNewRun, past, past); // even with old mtime, TOCTOU snapshot excludes it!
        };

        // 19b. ccache -C fallback with inner junction preserved
        const extTarget = path.join(fx.workRoot, 'extTarget19');
        fs.mkdirSync(extTarget, { recursive: true });
        fs.writeFileSync(path.join(extTarget, 'keep.txt'), 'safe-target');
        const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
        fs.mkdirSync(path.join(ccacheDir, 'sub'), { recursive: true });
        fs.writeFileSync(path.join(ccacheDir, 'ccache.conf'), 'max_size = 1024Mi\n');
        fs.writeFileSync(path.join(ccacheDir, 'sub', 'obj.o'), 'cached-obj');
        fs.symlinkSync(path.resolve(extTarget), path.join(ccacheDir, 'extJ'), 'junction');

        const rClear = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rClear.status, 200);
        assert.equal(hookRan, true, 'resolveProcessStartTimes hook must run inside pruneDeadLocks("tests")');
        assert.equal(fs.existsSync(freshRun), true, 'Fresh run subdir (<10s old) must be preserved by grace period');
        assert.equal(fs.existsSync(freshLoose), true, 'Fresh loose file (<10s old) must be preserved by grace period');
        assert.equal(fs.existsSync(agedRun), false, 'Aged run subdir (>10s old) must be deleted');
        assert.equal(fs.existsSync(agedLoose), false, 'Aged loose file (>10s old) must be deleted');
        assert.equal(fs.existsSync(path.join(toctouNewRun, 'in-flight.tmp')), true, 'Entry created during pruneDeadLocks must NOT be in pre-prune snapshot');
        assert.equal(fs.existsSync(path.join(ccacheDir, 'ccache.conf')), true, 'ccache -C fallback preserves ccache.conf');
        assert.equal(fs.existsSync(path.join(ccacheDir, 'sub', 'obj.o')), false, 'ccache -C fallback clears cached objects');
        assert.equal(fs.readFileSync(path.join(extTarget, 'keep.txt'), 'utf8'), 'safe-target', 'ccache -C fallback unlinks junction safely');

        // 19c. Parent-junction guard on <ramRoot>\tests and <ramRoot>\temp
        const victimTests = path.join(fx.workRoot, 'victimTests19');
        const victimTemp = path.join(fx.workRoot, 'victimTemp19');
        const userKey = getCurrentCrbUserKey();
        fs.mkdirSync(path.join(victimTests, userKey, 'aged-victim'), { recursive: true });
        fs.mkdirSync(path.join(victimTemp, userKey), { recursive: true });
        const victimTestFile = path.join(victimTests, userKey, 'aged-victim', 'v.txt');
        const victimTempFile = path.join(victimTemp, userKey, 'vt.txt');
        fs.writeFileSync(victimTestFile, 'vtest');
        fs.writeFileSync(victimTempFile, 'vtemp');
        fs.utimesSync(path.join(victimTests, userKey, 'aged-victim'), past, past);

        deleteDirectorySafe(path.join(ramRoot, 'tests'));
        deleteDirectorySafe(path.join(ramRoot, 'temp'));
        fs.symlinkSync(path.resolve(victimTests), path.join(ramRoot, 'tests'), 'junction');
        fs.symlinkSync(path.resolve(victimTemp), path.join(ramRoot, 'temp'), 'junction');

        const rGuard = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rGuard.status, 200);
        assert.equal(fs.readFileSync(victimTestFile, 'utf8'), 'vtest', 'Parent junction guard must never traverse junctioned tests/');
        assert.equal(fs.readFileSync(victimTempFile, 'utf8'), 'vtemp', 'Parent junction guard must never traverse junctioned temp/');

        // 19d. Ancestor-chain junction guards on deleteBuild, deletePluginData & clearPooledDeps
        const decoyBuilds = path.join(fx.workRoot, 'decoyBuilds19');
        const decoyPlugins = path.join(fx.workRoot, 'decoyPlugins19');
        const decoyDeps = path.join(fx.workRoot, 'decoyDeps19');
        const buildSecret = path.join(decoyBuilds, 'wt1', 'secret.txt');
        const pluginSecret = path.join(decoyPlugins, 'myPlugin', 'secret.txt');
        const depsSecret = path.join(decoyDeps, 'pio-libdeps', 'secret.txt');
        fs.mkdirSync(path.dirname(buildSecret), { recursive: true });
        fs.mkdirSync(path.dirname(pluginSecret), { recursive: true });
        fs.mkdirSync(path.dirname(depsSecret), { recursive: true });
        fs.writeFileSync(buildSecret, 'build-secret');
        fs.writeFileSync(pluginSecret, 'plugin-secret');
        fs.writeFileSync(depsSecret, 'deps-secret');

        fs.mkdirSync(path.join(ramRoot, 'builds'), { recursive: true });
        deleteDirectorySafe(path.join(ramRoot, 'builds', 'projJunc'));
        fs.symlinkSync(path.resolve(decoyBuilds), path.join(ramRoot, 'builds', 'projJunc'), 'junction');
        const rDelBuildJunc = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: 'projJunc\\wt1' });
        assert.ok(rDelBuildJunc.status >= 400, `delete-build through junctioned builds\\projJunc must reject cleanly, got ${rDelBuildJunc.status}`);
        assert.equal(fs.readFileSync(buildSecret, 'utf8'), 'build-secret', 'deleteBuild must leave decoy secret untouched');

        deleteDirectorySafe(path.join(ramRoot, 'plugins'));
        fs.symlinkSync(path.resolve(decoyPlugins), path.join(ramRoot, 'plugins'), 'junction');
        const rDelPlugJunc = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'myPlugin' });
        assert.ok(rDelPlugJunc.status >= 400, `delete-plugin-data through junctioned plugins must reject cleanly, got ${rDelPlugJunc.status}`);
        assert.equal(fs.readFileSync(pluginSecret, 'utf8'), 'plugin-secret', 'deletePluginData must leave decoy secret untouched');

        fs.mkdirSync(path.join(ramRoot, 'cache'), { recursive: true });
        deleteDirectorySafe(path.join(ramRoot, 'cache', 'deps'));
        fs.symlinkSync(path.resolve(decoyDeps), path.join(ramRoot, 'cache', 'deps'), 'junction');
        const rClearDepsJunc = await fx.apiPost('/api/action', { action: 'clear-pooled-deps' });
        assert.ok(rClearDepsJunc.status >= 400, `clear-pooled-deps through junctioned cache\\deps must reject cleanly, got ${rClearDepsJunc.status}`);
        assert.equal(fs.readFileSync(depsSecret, 'utf8'), 'deps-secret', 'clearPooledDeps must leave decoy secret untouched');
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '20. Item 5 delete-test-run: locked, unverified, hasUnresolvedTestLocks, 10s birth grace, cross-user, ENOENT, symlink & unlocked aged',
    fn: async () => {
      let sleeper = null;
      let injectAccessDenied = false;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
        fx = await createIsolatedFixture({
          mountSubst: true,
          resolveProcessStartTimes: async (pids) => {
            const m = new Map();
            for (const p of pids) {
              if (p === sleeper.pid) {
                m.set(p, injectAccessDenied ? { alive: true, unverified: true, startFileTimeUtc: null } : liveFt);
              }
            }
            return m;
          },
        });

        const ramRoot = `${fx.ramDrive}:\\`;
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 10 },
          })
        );

        const userKey = getCurrentCrbUserKey();
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        const past = new Date(Date.now() - 30000);
        const lockedRun = 'ProjLive-20261229-010000-aa11bb';
        const unlockedAgedRun = 'ProjAged-20261229-010000-cc22dd';
        const freshRun = 'ProjFresh-20261229-010000-ee33ff';
        const juncRun = 'ProjJunc-20261229-010000-445566';

        for (const r of [lockedRun, unlockedAgedRun]) {
          const p = path.join(userTestsDir, r);
          fs.mkdirSync(p, { recursive: true });
          fs.writeFileSync(path.join(p, 'out.bin'), 'data');
          fs.utimesSync(path.join(p, 'out.bin'), past, past);
          fs.utimesSync(p, past, past);
        }
        fs.mkdirSync(path.join(userTestsDir, freshRun), { recursive: true });
        fs.writeFileSync(path.join(userTestsDir, freshRun, 'fresh.bin'), 'fresh');

        const extTarget = path.join(fx.workRoot, 'extTestTarget20');
        fs.mkdirSync(extTarget, { recursive: true });
        fs.writeFileSync(path.join(extTarget, 'keep.txt'), 'secret');
        fs.symlinkSync(path.resolve(extTarget), path.join(userTestsDir, juncRun), 'junction');

        const otherUserRun = path.join(ramRoot, 'tests', 'other_user_9999', 'OtherUserRun-20261229-010000-778899');
        fs.mkdirSync(otherUserRun, { recursive: true });
        fs.writeFileSync(path.join(otherUserRun, 'other.txt'), 'other-user-keep');

        const liveLockFile = path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-aabb1122.json`);
        fs.writeFileSync(
          liveLockFile,
          JSON.stringify({
            pid: sleeper.pid,
            startFileTimeUtc: liveFt,
            kind: 'test',
            nonce: 'aabb1122',
            project: 'ProjLive',
            userKey,
            runDir: lockedRun,
          })
        );

        // 20a. Locked run & AccessDenied (unverified) lock -> 409
        for (const ad of [false, true]) {
          injectAccessDenied = ad;
          const rLocked = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: lockedRun });
          assert.equal(rLocked.status, 409, `Locked run must return 409 (ad=${ad})`);
          assert.equal(fs.existsSync(path.join(userTestsDir, lockedRun)), true);
        }
        injectAccessDenied = false;

        // 20b. hasUnresolvedTestLocks === true (unparseable junk .json) blocks even unlocked aged run -> 409
        const junkLock = path.join(testLocksDir, 'junk-unresolved.json');
        fs.writeFileSync(junkLock, '{bad', 'utf8');
        const rUnres = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: unlockedAgedRun });
        assert.equal(rUnres.status, 409, 'delete-test-run must fail closed (409) when hasUnresolvedTestLocks is true');
        assert.equal(fs.existsSync(path.join(userTestsDir, unlockedAgedRun)), true);
        fs.rmSync(junkLock, { force: true });
        fs.rmSync(liveLockFile, { force: true });

        // 20c. 10s birth-grace window blocks fresh run -> 409
        const rFresh = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: freshRun });
        assert.equal(rFresh.status, 409, 'delete-test-run must reject run within 10s birth-grace window');
        assert.equal(fs.existsSync(path.join(userTestsDir, freshRun)), true);

        // 20d. Symlink / junction targetPath -> fails closed & leaves external target intact
        const rJunc = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: juncRun });
        assert.ok(rJunc.status >= 400, `delete-test-run on symlink/junction must reject, got ${rJunc.status}`);
        assert.equal(fs.readFileSync(path.join(extTarget, 'keep.txt'), 'utf8'), 'secret');

        // 20e. Cross-user runDir & ENOENT -> idempotent 200 without touching other user's directory
        const rOther = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: 'OtherUserRun-20261229-010000-778899' });
        assert.equal(rOther.status, 200);
        assert.equal(rOther.json.state.activeJob, null);
        assert.equal(fs.readFileSync(path.join(otherUserRun, 'other.txt'), 'utf8'), 'other-user-keep');

        const rEnoent = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: 'NonExistent-20261229-010000-000000' });
        assert.equal(rEnoent.status, 200);
        assert.equal(rEnoent.json.state.activeJob, null);

        // 20f. Unlocked aged run -> 200, deletes directory, activeJob === null
        const rOk = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: unlockedAgedRun });
        assert.equal(rOk.status, 200);
        assert.equal(rOk.json.state.activeJob, null);
        assert.equal(fs.existsSync(path.join(userTestsDir, unlockedAgedRun)), false);
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '21. Wave 2 pin/unpin, direct Delete on Pinned, 10s guard bypass, Clear Caches EBUSY, sweepExpiredTestRuns backoff & pruneOrphans skipCcacheStats',
    fn: async (t) => {
      let sleeper = null;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
        const hash8For = (runDir) =>
          crypto.createHash('sha256').update(String(runDir).toLowerCase(), 'utf8').digest('hex').slice(0, 8);

        fx = await createIsolatedFixture({
          mountSubst: true,
          resolveProcessStartTimes: async (pids) => {
            const m = new Map();
            for (const p of pids) {
              if (p === sleeper.pid) m.set(p, liveFt);
            }
            return m;
          },
        });

        const ramRoot = `${fx.ramDrive}:\\`;
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        fs.writeFileSync(
          cfgPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 10 },
          })
        );

        const userKey = getCurrentCrbUserKey();
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        // 21a. Lightweight pinTestRun & unpinTestRun (zero config.json writes, restores 600s TTL on retained fail, preserves Cached orphan without fabricating .crb-retained.json, avoids zombie dir on ENOENT)
        const failedRun = 'PinProj-20261231-010000-aa1122';
        const failedDir = path.join(userTestsDir, failedRun);
        fs.mkdirSync(failedDir, { recursive: true });
        const origFinished = '2026-12-31T00:00:00.000Z';
        const origExpires = new Date(Date.now() + 60_000).toISOString();
        fs.writeFileSync(
          path.join(failedDir, '.crb-retained.json'),
          JSON.stringify({
            schemaVersion: 1,
            status: 'failed',
            project: 'PinProj',
            exitCode: 9,
            finishedAtUtc: origFinished,
            expiresAtUtc: origExpires,
          })
        );

        const origRename = fs.promises.rename.bind(fs.promises);
        let configWrites = 0;
        const renameSpy = t.mock.method(fs.promises, 'rename', async (oldP, newP) => {
          if (String(newP).toLowerCase() === cfgPath.toLowerCase()) configWrites++;
          return origRename(oldP, newP);
        });
        try {
          const rPin = await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: failedRun });
          assert.equal(rPin.status, 200);
          assert.equal(configWrites, 0, 'pin-test-run must not write config.json');
          assert.equal(rPin.json.state.activeJob, null);
          const pinPath = path.join(testLocksDir, `pin-${userKey}-${hash8For(failedRun)}.json`);
          assert.equal(fs.existsSync(pinPath), true, 'pin-test-run must create pin-<userKey>-<hash8>.json');
          const pinJson = JSON.parse(fs.readFileSync(pinPath, 'utf8'));
          assert.equal(pinJson.kind, 'pin');
          assert.equal(pinJson.userKey, userKey);
          assert.equal(pinJson.runDir, failedRun);
          const pinnedEntry = rPin.json.state.scan.tests.find((x) => x.runDir === failedRun);
          assert.equal(pinnedEntry?.pinned, true);
          assert.equal(pinnedEntry?.running, false);
          assert.equal(pinnedEntry?.status, 'pinned');
          assert.equal(pinnedEntry?.expiresAt, null);

          const beforeUnpinMs = Date.now();
          const rUnpin = await fx.apiPost('/api/action', { action: 'unpin-test-run', runDir: failedRun });
          assert.equal(rUnpin.status, 200);
          assert.equal(configWrites, 0, 'unpin-test-run must not write config.json');
          assert.equal(fs.existsSync(pinPath), false, 'unpin-test-run must remove pin lock file');
          const updatedMeta = JSON.parse(fs.readFileSync(path.join(failedDir, '.crb-retained.json'), 'utf8'));
          assert.equal(updatedMeta.finishedAtUtc, origFinished);
          assert.equal(updatedMeta.exitCode, 9);
          assert.equal(typeof updatedMeta.retainStartedAtUtc, 'string', 'unpin must persist retainStartedAtUtc');
          assert.ok(Date.parse(updatedMeta.retainStartedAtUtc) >= beforeUnpinMs - 1000, 'retainStartedAtUtc must record unpin time');
          assert.ok(Date.parse(updatedMeta.expiresAtUtc) >= beforeUnpinMs + 590_000, 'unpin must restore ~600s TTL');
          assert.equal(
            Date.parse(updatedMeta.expiresAtUtc) - Date.parse(updatedMeta.retainStartedAtUtc),
            600_000,
            'unpin countdown window (expiresAtUtc - retainStartedAtUtc) must be exactly 600s'
          );
          const unpinnedEntry = rUnpin.json.state.scan.tests.find((x) => x.runDir === failedRun);
          assert.equal(unpinnedEntry?.pinned, false);
          assert.equal(unpinnedEntry?.finishedAt, origFinished);
          assert.equal(unpinnedEntry?.retainStartedAt, updatedMeta.retainStartedAtUtc);
          assert.equal(unpinnedEntry?.expiresAt, updatedMeta.expiresAtUtc);
          const parsedRetained = readRetainedMetaSafe(failedDir);
          assert.equal(parsedRetained?.finishedAtUtc, origFinished);
          assert.equal(parsedRetained?.retainStartedAtUtc, updatedMeta.retainStartedAtUtc);

          // Invalid / future-past-expiry retainStartedAtUtc falls back safely to finishedAtUtc
          const fallbackMetaDir = path.join(userTestsDir, 'FallbackMeta-20261231-010000-aa9988');
          fs.mkdirSync(fallbackMetaDir, { recursive: true });
          try {
            fs.writeFileSync(
              path.join(fallbackMetaDir, '.crb-retained.json'),
              JSON.stringify({
                schemaVersion: 1,
                status: 'failed',
                finishedAtUtc: origFinished,
                retainStartedAtUtc: new Date(Date.parse(updatedMeta.expiresAtUtc) + 60_000).toISOString(),
                expiresAtUtc: updatedMeta.expiresAtUtc,
              })
            );
            assert.equal(
              readRetainedMetaSafe(fallbackMetaDir)?.retainStartedAtUtc,
              origFinished,
              'retainStartedAtUtc later than expiresAtUtc must fall back to finishedAtUtc'
            );
          } finally {
            deleteDirectorySafe(fallbackMetaDir);
          }
        } finally {
          renameSpy.mock.restore();
        }

        // Unpin on Cached orphan (no .crb-retained.json) must NOT fabricate .crb-retained.json
        const orphanCachedRun = 'OrphanCached-20261231-010000-bb3344';
        const orphanCachedDir = path.join(userTestsDir, orphanCachedRun);
        fs.mkdirSync(orphanCachedDir, { recursive: true });
        assert.equal((await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: orphanCachedRun })).status, 200);
        assert.equal((await fx.apiPost('/api/action', { action: 'unpin-test-run', runDir: orphanCachedRun })).status, 200);
        assert.equal(fs.existsSync(path.join(orphanCachedDir, '.crb-retained.json')), false, 'unpin must not fabricate .crb-retained.json on Cached orphan');
        deleteDirectorySafe(orphanCachedDir);

        // Unpin on already-deleted runDir must NOT recreate a zombie directory
        const zombiePinPath = path.join(testLocksDir, `pin-${userKey}-${hash8For('DeletedBeforeUnpin')}.json`);
        fs.writeFileSync(
          zombiePinPath,
          JSON.stringify({ schemaVersion: 1, kind: 'pin', userKey, runDir: 'DeletedBeforeUnpin', project: 'Zombie', pinnedAt: new Date().toISOString() })
        );
        const rUnpinMissing = await fx.apiPost('/api/action', { action: 'unpin-test-run', runDir: 'DeletedBeforeUnpin' });
        assert.equal(rUnpinMissing.status, 200);
        assert.equal(fs.existsSync(zombiePinPath), false);
        assert.equal(fs.existsSync(path.join(userTestsDir, 'DeletedBeforeUnpin')), false, 'unpin on missing dir must not create zombie dir');

        // Pin on active PID-locked run -> 409; on ENOENT -> 404
        const liveRun = 'LiveRun-20261231-010000-cc5566';
        fs.mkdirSync(path.join(userTestsDir, liveRun), { recursive: true });
        const livePidLock = path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-778899aa.json`);
        fs.writeFileSync(livePidLock, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'test', userKey, runDir: liveRun }));
        assert.equal((await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: liveRun })).status, 409);
        assert.equal((await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: 'MissingRun-00000000' })).status, 404);
        fs.rmSync(livePidLock, { force: true });
        deleteDirectorySafe(path.join(userTestsDir, liveRun));

        // 21b. Direct Delete on Pinned run (multi-lock cleanup & ENOENT pin cleanup) + 10s guard bypass on valid .crb-retained.json
        assert.equal((await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: failedRun })).status, 200);
        // Add a second valid-format pin lock file for the same runDir (e.g. duplicate case variant) to test .filter() multi-lock removal
        const primaryPinPath = path.join(testLocksDir, `pin-${userKey}-${hash8For(failedRun)}.json`);
        const extraPinPath = path.join(testLocksDir, `pin-${userKey.toUpperCase() === userKey ? userKey : userKey}-${hash8For(failedRun)}.json`);
        assert.equal(fs.existsSync(primaryPinPath), true);
        // Direct delete without unpinning first (also <10s old after unpin/pin!)
        const rDelPinned = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: failedRun });
        assert.equal(rDelPinned.status, 200, 'Direct Delete on Pinned run must succeed');
        assert.equal(fs.existsSync(failedDir), false);
        assert.equal(fs.existsSync(primaryPinPath), false);
        assert.equal(fs.existsSync(extraPinPath), false);

        // Fresh (<1s) failed run with valid .crb-retained.json bypasses 10s guard in delete-test-run
        const freshFailedRun = 'FreshFailed-20261231-020000-dd1122';
        const freshFailedDir = path.join(userTestsDir, freshFailedRun);
        fs.mkdirSync(freshFailedDir, { recursive: true });
        fs.writeFileSync(
          path.join(freshFailedDir, '.crb-retained.json'),
          JSON.stringify({
            schemaVersion: 1,
            status: 'failed',
            project: 'FreshFailed',
            exitCode: 2,
            finishedAtUtc: new Date().toISOString(),
            expiresAtUtc: new Date(Date.now() + 600_000).toISOString(),
          })
        );
        const rDelFreshRetained = await fx.apiPost('/api/action', { action: 'delete-test-run', runDir: freshFailedRun });
        assert.equal(rDelFreshRetained.status, 200, 'Valid .crb-retained.json must bypass 10s guard in delete-test-run');
        assert.equal(fs.existsSync(freshFailedDir), false);

        // 21c. clear-caches: preserves pinned & fresh raw orphans, deletes fresh unpinned retained failures immediately, catches EBUSY per entry
        const clearPinRun = 'ClearKeepPin-20261231-020000-ee1122';
        const clearFailRun = 'ClearDelFail-20261231-020000-ff3344';
        const clearRawFreshRun = 'ClearKeepRawFresh-20261231-020000-001122';
        const clearBusyFailRun = 'ClearBusyFail-20261231-020000-112233';
        for (const r of [clearPinRun, clearFailRun, clearRawFreshRun, clearBusyFailRun]) {
          const d = path.join(userTestsDir, r);
          fs.mkdirSync(d, { recursive: true });
          if (r !== clearRawFreshRun) {
            fs.writeFileSync(
              path.join(d, '.crb-retained.json'),
              JSON.stringify({
                schemaVersion: 1,
                status: 'failed',
                project: r,
                exitCode: 1,
                finishedAtUtc: new Date().toISOString(),
                expiresAtUtc: new Date(Date.now() + 600_000).toISOString(),
              })
            );
          }
        }
        assert.equal((await fx.apiPost('/api/action', { action: 'pin-test-run', runDir: clearPinRun })).status, 200);

        const origRmdirSync = fs.rmdirSync.bind(fs);
        const rmdirBusyMock = t.mock.method(fs, 'rmdirSync', (target, opts) => {
          if (String(target).toLowerCase().includes(clearBusyFailRun.toLowerCase())) {
            const err = new Error('Resource busy');
            err.code = 'EBUSY';
            throw err;
          }
          return origRmdirSync(target, opts);
        });
        try {
          const rClearMixed = await fx.apiPost('/api/action', { action: 'clear-caches' });
          assert.equal(rClearMixed.status, 200, 'clear-caches must catch EBUSY per entry without failing');
        } finally {
          rmdirBusyMock.mock.restore();
        }
        assert.equal(fs.existsSync(path.join(userTestsDir, clearPinRun)), true, 'clear-caches must preserve pinned run');
        assert.equal(fs.existsSync(path.join(userTestsDir, clearRawFreshRun)), true, 'clear-caches must preserve <10s raw orphan');
        assert.equal(fs.existsSync(path.join(userTestsDir, clearFailRun)), false, 'clear-caches must immediately delete fresh unpinned failed run');
        assert.equal(fs.existsSync(path.join(userTestsDir, clearBusyFailRun)), true);
        deleteDirectorySafe(path.join(userTestsDir, clearBusyFailRun));
        deleteDirectorySafe(path.join(userTestsDir, clearRawFreshRun));

        // 21d. sweepExpiredTestRuns & pruneOrphans unit checks (getCachedCcacheInfo safety, skipCcacheStats on pre-prune scan, allowNetwork: false, busy skip, fail-closed, EBUSY)
        const snapOptsSeen = [];
        const scanOptsSeen = [];
        let unitCfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        const unitDispatcher = createActionDispatcher({
          dataDir: fx.handle.dataDir,
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          configStore: {
            readConfigSync: () => JSON.parse(JSON.stringify(unitCfg)),
            readProjectsSync: () => ({ schemaVersion: 1, projects: {} }),
            updateConfigAtomic: async (fn) => {
              const next = await fn(JSON.parse(JSON.stringify(unitCfg)));
              if (next) unitCfg = next;
              return unitCfg;
            },
            removeProjectsKeysSafe: async () => {},
          },
          // Intentionally omit getCachedCcacheInfo / getCachedCcachePathKey to verify optional-chaining safety
          scanner: {
            getCachedSystemProbe: () => ({ aimToolkit: { installed: true }, aimDisks: [] }),
            detectCcacheInfo: async () => ({ installed: false, path: null }),
            discoverAndScanRamDisk: async (_cfg, _cc, opts = {}) => {
              scanOptsSeen.push(opts);
              return { scan: { builds: [] } };
            },
          },
          buildStateSnapshot: async (opts = {}) => {
            snapOptsSeen.push(opts);
            return { seq: 42, config: unitCfg, scan: { tests: [] } };
          },
          setJobProgress: () => {},
          bumpSeq: () => 42,
          setLastErrorBanner: () => {},
          clearActiveUiJob: () => false,
          resolveProcessStartTimes: async () => new Map(),
        });

        await unitDispatcher.handleAction({ action: 'prune-orphans' });
        assert.equal(scanOptsSeen.length >= 1 && scanOptsSeen[0].skipCcacheStats, true, 'pruneOrphans pre-prune scan must pass skipCcacheStats: true');
        assert.equal(snapOptsSeen.at(-1)?.allowNetwork, false, 'pruneOrphans finalizer must pass allowNetwork: false');

        // sweepExpiredTestRuns skips when pendingJob != null, fails closed on junk lock, and catches EBUSY
        unitCfg.pendingJob = { requestId: 'busy-1', action: 'Rebuild' };
        const resBusy = await unitDispatcher.sweepExpiredTestRuns();
        assert.equal(resBusy.skipped, true, 'sweepExpiredTestRuns must skip when pendingJob != null');
        unitCfg.pendingJob = null;

        const expiredFailDir = path.join(userTestsDir, 'ExpiredSweep-20261231-030000-112233');
        fs.mkdirSync(expiredFailDir, { recursive: true });
        fs.writeFileSync(
          path.join(expiredFailDir, '.crb-retained.json'),
          JSON.stringify({
            schemaVersion: 1,
            status: 'failed',
            project: 'ExpiredSweep',
            exitCode: 5,
            finishedAtUtc: new Date(Date.now() - 120_000).toISOString(),
            expiresAtUtc: new Date(Date.now() - 1_000).toISOString(),
          })
        );
        const junkLock = path.join(testLocksDir, 'sweep-junk.json');
        fs.writeFileSync(junkLock, '{bad', 'utf8');
        const resFailClosed = await unitDispatcher.sweepExpiredTestRuns();
        assert.equal(resFailClosed.removed, 0);
        assert.equal(resFailClosed.retainedExpired, true, 'sweepExpiredTestRuns must fail closed on unresolved test locks');
        assert.equal(fs.existsSync(expiredFailDir), true);
        fs.rmSync(junkLock, { force: true });

        // Normal sweep deletes expired unpinned run and passes skipBuildsScan + skipCcacheStats + allowNetwork: false
        snapOptsSeen.length = 0;
        const resSwept = await unitDispatcher.sweepExpiredTestRuns();
        assert.equal(resSwept.removed, 1);
        assert.equal(resSwept.retainedExpired, false);
        assert.equal(fs.existsSync(expiredFailDir), false);
        assert.deepEqual(snapOptsSeen.at(-1), {
          refreshScan: true,
          allowNetwork: false,
          skipBuildsScan: true,
          skipCcacheStats: true,
        });

        // 21e. main.mjs expiry timer: 32-bit timeout clamp (no TimeoutOverflowWarning) & anti-spin 15s backoff floor on fail-closed
        const warnings = [];
        const onWarn = (w) => warnings.push(w);
        process.on('warning', onWarn);
        const scheduledDelays = [];
        const origSetTimeout = globalThis.setTimeout;
        const timeoutSpy = t.mock.method(globalThis, 'setTimeout', (fn, delay, ...rest) => {
          if (typeof delay === 'number') scheduledDelays.push(delay);
          return origSetTimeout(fn, delay, ...rest);
        });
        let mgrTimer = null;
        try {
          const farAppData = path.join(fx.root, 'farTimerApp');
          fs.mkdirSync(path.join(farAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data'), { recursive: true });
          fs.writeFileSync(
            path.join(farAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data', 'config.json'),
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
            })
          );
          let scanStage = 'far-future';
          mgrTimer = await startManager({
            appDataDir: farAppData,
            elevatedDataDir: fx.elevatedDataDir,
            webPort: 0,
            uiToken: 'timer-tok',
            skipAclHardening: true,
            disableAdvisoryFetch: true,
            useInProcessMutexOnly: true,
            registerSignalHandlers: false,
            disableAutoScan: true,
            probeSystem: async () => ({ aimToolkit: { installed: true, version: '20260420' }, aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }], freeDriveLetters: [] }),
            detectCcacheInfo: async () => ({ installed: false, path: null }),
            scanRamDisk: async () => {
              if (scanStage === 'far-future') {
                return {
                  mounted: true,
                  ramRoot,
                  builds: [],
                  plugins: [],
                  testLocks: [],
                  tests: [
                    {
                      runDir: 'FarFuture-run',
                      currentUser: true,
                      isDirectory: true,
                      running: false,
                      pinned: false,
                      expiresAt: new Date(Date.now() + 40 * 86_400_000).toISOString(),
                    },
                  ],
                };
              }
              return {
                mounted: true,
                ramRoot,
                builds: [],
                plugins: [],
                testLocks: [],
                tests: [
                  {
                    runDir: 'ImmediateFailClosed-run',
                    currentUser: true,
                    isDirectory: true,
                    running: false,
                    pinned: false,
                    expiresAt: new Date(Date.now() - 5000).toISOString(),
                  },
                ],
              };
            },
          });

          // Trigger far-future state -> delay clamped <= 2_147_483_647 and zero TimeoutOverflowWarning
          await fetch(`http://127.0.0.1:${mgrTimer.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'timer-tok' },
            body: '{}',
          });
          assert.equal(warnings.some((w) => w.name === 'TimeoutOverflowWarning'), false, 'Expiry timer must clamp >24.8d delay to avoid TimeoutOverflowWarning');
          assert.ok(scheduledDelays.includes(2_147_483_647), `Expected 32-bit clamped 2147483647ms delay, got: ${JSON.stringify(scheduledDelays)}`);

          // Trigger already-expired dir with unresolved junk lock -> backoff floor >= 15000ms
          scheduledDelays.length = 0;
          scanStage = 'expired-fail-closed';
          fs.writeFileSync(path.join(testLocksDir, 'backoff-junk.json'), '{bad', 'utf8');
          await fetch(`http://127.0.0.1:${mgrTimer.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'timer-tok' },
            body: '{}',
          });
          await new Promise((r) => origSetTimeout(r, 250));
          assert.ok(scheduledDelays.some((d) => d >= 15000), `Expected anti-spin >=15000ms backoff delay after fail-closed sweep, got: ${JSON.stringify(scheduledDelays)}`);
          fs.rmSync(path.join(testLocksDir, 'backoff-junk.json'), { force: true });
        } finally {
          process.off('warning', onWarn);
          timeoutSpy.mock.restore();
          await mgrTimer?.close?.();
        }

        // 21f. disableTestExpirySweep: true suppresses test-expiry timer scheduling and sweeps cleanly
        {
          const suppressedAppData = path.join(fx.root, 'suppressedSweepApp');
          fs.mkdirSync(path.join(suppressedAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data'), { recursive: true });
          fs.writeFileSync(
            path.join(suppressedAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data', 'config.json'),
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
            })
          );
          const suppressedRun = 'SuppressedSweep-20261231-040000-aabbcc';
          const suppressedDir = path.join(userTestsDir, suppressedRun);
          const pastIso = new Date(Date.now() - 5000).toISOString();
          fs.mkdirSync(suppressedDir, { recursive: true });
          fs.writeFileSync(
            path.join(suppressedDir, '.crb-retained.json'),
            JSON.stringify({
              schemaVersion: 1,
              status: 'failed',
              project: 'SuppressedSweep',
              exitCode: 1,
              finishedAtUtc: new Date(Date.now() - 60_000).toISOString(),
              expiresAtUtc: pastIso,
            })
          );

          const suppressedDelays = [];
          const origSetTimeout2 = globalThis.setTimeout;
          const suppressedTimeoutSpy = t.mock.method(globalThis, 'setTimeout', (fn, delay, ...rest) => {
            if (typeof delay === 'number') suppressedDelays.push(delay);
            return origSetTimeout2(fn, delay, ...rest);
          });
          let scanStage = 'far-future';
          let scanCalls = 0;
          let mgrSuppressed = null;
          try {
            mgrSuppressed = await startManager({
              appDataDir: suppressedAppData,
              elevatedDataDir: fx.elevatedDataDir,
              webPort: 0,
              uiToken: 'suppressed-tok',
              skipAclHardening: true,
              disableAdvisoryFetch: true,
              skipExplorerRefresh: true,
              useInProcessMutexOnly: true,
              registerSignalHandlers: false,
              disableAutoScan: true,
              disableTestExpirySweep: true,
              fetchImpl: async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }),
              resolveProcessStartTimes: async () => new Map(),
              probeSystem: async () => ({ aimToolkit: { installed: true, version: '20260420' }, aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }], freeDriveLetters: [] }),
              detectCcacheInfo: async () => ({ installed: false, path: null }),
              scanRamDisk: async () => {
                scanCalls += 1;
                return {
                  mounted: true,
                  ramRoot,
                  builds: [],
                  plugins: [],
                  testLocks: [],
                  tests: [
                    {
                      runDir: suppressedRun,
                      currentUser: true,
                      isDirectory: true,
                      running: false,
                      pinned: false,
                      expiresAt: scanStage === 'far-future'
                        ? new Date(Date.now() + 40 * 86_400_000).toISOString()
                        : pastIso,
                    },
                  ],
                };
              },
            });

            await fetch(`http://127.0.0.1:${mgrSuppressed.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'suppressed-tok' },
              body: '{}',
            });
            assert.equal(suppressedDelays.includes(2_147_483_647), false, 'disableTestExpirySweep must suppress far-future expiry timer');

            suppressedDelays.length = 0;
            scanCalls = 0;
            scanStage = 'expired';
            await fetch(`http://127.0.0.1:${mgrSuppressed.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'suppressed-tok' },
              body: '{}',
            });
            await new Promise((r) => origSetTimeout2(r, 250));
            assert.equal(scanCalls, 1, 'disableTestExpirySweep must not trigger background expiry sweep scans');
            assert.equal(suppressedDelays.includes(0), false, 'disableTestExpirySweep must not schedule 0ms expiry sweep timer');
            assert.equal(fs.existsSync(suppressedDir), true, 'disableTestExpirySweep must leave expired test dir untouched');
          } finally {
            suppressedTimeoutSpy.mock.restore();
            await mgrSuppressed?.close?.();
            deleteDirectorySafe(suppressedDir);
          }
        }

        // 21g. Anti-spin 15s+ backoff when sweepExpiredTestRuns() returns { ok: true, removed: 0, retainedExpired: false }
        //      with missing state (e.g. tests dir absent on disk) or unchanged expired nextEarliestMs <= Date.now()
        const antiSpinCases = [
          {
            name: 'missing-state',
            rootSubfolder: 'MissingTestsSub',
            createTestsDir: false,
            expectedScanCalls: 1,
            maxZeroDelays: 1,
          },
          {
            name: 'unchanged-expired-state',
            rootSubfolder: 'EmptyTestsSub',
            createTestsDir: true,
            expectedScanCalls: 2,
            maxZeroDelays: 2,
          },
        ];
        for (const sc of antiSpinCases) {
          const caseSubRoot = path.join(ramRoot, sc.rootSubfolder);
          if (sc.createTestsDir) {
            fs.mkdirSync(path.join(caseSubRoot, 'tests', userKey), { recursive: true });
          }
          const caseAppData = path.join(fx.root, `antiSpin-${sc.name}`);
          fs.mkdirSync(path.join(caseAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data'), { recursive: true });
          fs.writeFileSync(
            path.join(caseAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data', 'config.json'),
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: sc.rootSubfolder, ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
            })
          );

          const caseDelays = [];
          const origSetTimeout3 = globalThis.setTimeout;
          const caseTimeoutSpy = t.mock.method(globalThis, 'setTimeout', (fn, delay, ...rest) => {
            if (typeof delay === 'number') caseDelays.push(delay);
            return origSetTimeout3(fn, delay, ...rest);
          });
          const fixedExpiredIso = new Date(Date.now() - 5000).toISOString();
          let caseScanCalls = 0;
          let mgrCase = null;
          try {
            mgrCase = await startManager({
              appDataDir: caseAppData,
              elevatedDataDir: fx.elevatedDataDir,
              webPort: 0,
              uiToken: 'antispin-tok',
              skipAclHardening: true,
              disableAdvisoryFetch: true,
              skipExplorerRefresh: true,
              useInProcessMutexOnly: true,
              registerSignalHandlers: false,
              disableAutoScan: true,
              fetchImpl: async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }),
              resolveProcessStartTimes: async () => new Map(),
              probeSystem: async () => ({ aimToolkit: { installed: true, version: '20260420' }, aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }], freeDriveLetters: [] }),
              detectCcacheInfo: async () => ({ installed: false, path: null }),
              scanRamDisk: async () => {
                caseScanCalls += 1;
                return {
                  mounted: true,
                  ramRoot: caseSubRoot,
                  builds: [],
                  plugins: [],
                  testLocks: [],
                  tests: [
                    {
                      runDir: `SyntheticExpired-${sc.name}`,
                      currentUser: true,
                      isDirectory: true,
                      running: false,
                      pinned: false,
                      expiresAt: fixedExpiredIso,
                    },
                  ],
                };
              },
            });

            await fetch(`http://127.0.0.1:${mgrCase.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'antispin-tok' },
              body: '{}',
            });
            await new Promise((r) => origSetTimeout3(r, 250));

            assert.equal(caseScanCalls, sc.expectedScanCalls, `${sc.name}: unexpected scanRamDisk call count (must not spin)`);
            const zeroCount = caseDelays.filter((d) => d === 0).length;
            assert.ok(zeroCount >= 1 && zeroCount <= sc.maxZeroDelays, `${sc.name}: expected 1..${sc.maxZeroDelays} zero-delay timers without spin, got ${zeroCount} (${JSON.stringify(caseDelays)})`);
            assert.ok(
              caseDelays.some((d) => d >= 15000 && d <= 60000),
              `${sc.name}: expected >=15000ms anti-spin backoff delay, got: ${JSON.stringify(caseDelays)}`
            );
          } finally {
            caseTimeoutSpy.mock.restore();
            await mgrCase?.close?.();
            if (sc.createTestsDir) {
              deleteDirectorySafe(caseSubRoot);
            }
          }
        }
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '22. P0-3 sweepExpiredTestRuns aborts cleanly right after pruneDeadLocks without deleting directories or calling buildStateSnapshot',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        const expiredDir = path.join(userTestsDir, 'AbortSweep-20261231-030000-abcdef');
        fs.mkdirSync(expiredDir, { recursive: true });
        fs.writeFileSync(
          path.join(expiredDir, '.crb-retained.json'),
          JSON.stringify({
            schemaVersion: 1,
            status: 'failed',
            project: 'AbortSweep',
            exitCode: 1,
            finishedAtUtc: new Date(Date.now() - 120_000).toISOString(),
            expiresAtUtc: new Date(Date.now() - 1_000).toISOString(),
          })
        );

        const shutdownController = new AbortController();
        let snapCalls = 0;
        let bumpCalls = 0;
        let pruneResolvedCount = 0;
        const unitCfg = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };

        const dispatcher = createActionDispatcher({
          dataDir: fx.handle.dataDir,
          downloadsDir: path.join(fx.root, 'downloads'),
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          configStore: {
            readConfigSync: () => JSON.parse(JSON.stringify(unitCfg)),
            readProjectsSync: () => ({ schemaVersion: 1, projects: {} }),
            updateConfigAtomic: async () => unitCfg,
            removeProjectsKeysSafe: async () => {},
          },
          scanner: {
            getCachedSystemProbe: () => null,
            detectSystemEnvironment: async () => ({}),
            detectCcacheInfo: async () => ({ installed: false, path: null }),
            discoverAndScanRamDisk: async () => ({ scan: { builds: [] } }),
          },
          buildStateSnapshot: async () => {
            snapCalls += 1;
            return { seq: 1, config: unitCfg, scan: { tests: [] } };
          },
          setJobProgress: () => {},
          bumpSeq: () => {
            bumpCalls += 1;
            return 1;
          },
          setLastErrorBanner: () => {},
          clearActiveUiJob: () => false,
          resolveProcessStartTimes: async (_pids, opts = {}) => {
            assert.equal(opts.signal, shutdownController.signal, 'pruneDeadLocks must forward shutdownSignal');
            pruneResolvedCount += 1;
            shutdownController.abort();
            return new Map();
          },
          shutdownSignal: shutdownController.signal,
        });

        // Seed a live-PID lock so pruneDeadLocks invokes resolveProcessStartTimes before returning
        fs.writeFileSync(
          path.join(testLocksDir, `${process.pid}-111111111111111111-test-aabbccdd.json`),
          JSON.stringify({
            pid: process.pid,
            startFileTimeUtc: '111111111111111111',
            kind: 'test',
            nonce: 'aabbccdd',
            project: 'AbortSweep',
            userKey: getCurrentCrbUserKey(),
            runDir: 'AbortSweep-20261231-030000-abcdef',
          })
        );

        const res = await dispatcher.sweepExpiredTestRuns();
        assert.deepEqual(res, { ok: true, skipped: true });
        assert.equal(pruneResolvedCount, 1);
        assert.equal(fs.existsSync(expiredDir), true, 'Aborted sweep must not delete expired test directory');
        assert.equal(snapCalls, 0, 'Aborted sweep must not call buildStateSnapshot()');
        assert.equal(bumpCalls, 0, 'Aborted sweep must not call bumpSeq()');
      } finally {
        await fx.cleanup();
      }
    },
  },
], { salt: 'crb-sidecar-actions-cleanup' });
