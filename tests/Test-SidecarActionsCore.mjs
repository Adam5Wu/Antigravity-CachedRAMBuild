import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import {
  REPO_ROOT,
  getFreeDriveLetters,
  withSubstAllocationLock,
  allocateSubstDrive,
  removeSubst,
  spawnTestSleeper,
  createIsolatedFixture,
  readJunctionTarget,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
} from './lib/sidecarFixture.mjs';
import { startManager, deleteDirectorySafe } from '../sidecars/manager/main.mjs';
import { createActionDispatcher } from '../sidecars/manager/actions/index.mjs';
import { getCrbUserTempDir, getCrbUserTestsDir, getCurrentCrbUserKey } from '../sidecars/manager/config.mjs';
import { pruneDeadLocks } from '../sidecars/manager/locks.mjs';
import { runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import { preflightInstalledAimTrust } from '../sidecars/manager/actions/trustPreflight.mjs';
import { createProvisionerCatalog } from '../sidecars/manager/provisionerCatalog.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

registerOrderedTests(test, [
  {
    name: '1. Dormant startup, elevatedExec status, multi-disk & legacy adoption discovery + take-over',
    fn: async () => {
  const fx = await createIsolatedFixture({ useInProcessMutexOnly: true });
  try {
    const configPath = path.join(fx.handle.dataDir, 'config.json');
    assert.equal(fs.existsSync(configPath), false, 'Boot must not create or mutate config.json');

    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'LegacyRepo', 'wt-old', '.pio'), { recursive: true });

    const secondBacking = path.join(fx.root, 'secondBacking');
    fs.mkdirSync(secondBacking, { recursive: true });
    fs.writeFileSync(path.join(secondBacking, 'notes.txt'), 'external user data');
    let secondDrive = null;
    let altSubst = false;
    try {
      secondDrive = await allocateSubstDrive(secondBacking, { excludeLetters: [fx.ramDrive] });
      altSubst = true;
    } catch {
      altSubst = false;
    }

    try {
      fx.setProbeState({
        aimToolkit: { installed: true, version: '20250101', rebootPending: false },
        aimDisks: [
          { driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'LEGACY', freeBytes: 1e9 },
          ...(altSubst ? [{ driveLetter: secondDrive, mounted: true, sizeGB: 2, dynamic: false, blockSizeExp: 16, label: 'OTHER', freeBytes: 1e9 }] : []),
        ],
        defenderAvailable: false,
        freeDriveLetters: ['Q'],
        recommendedDriveLetter: 'Q',
      });

      const sReady = await fx.apiPost('/api/state');
      assert.equal(sReady.status, 200);
      assert.equal(sReady.json.state.config.state, 'dormant');
      assert.equal(sReady.json.state.prerequisites.elevatedExec.status, 'ready');
      assert.equal(sReady.json.state.detectedAimDisks[0].suggestedRootSubfolder, '');
      if (altSubst) {
        assert.equal(sReady.json.state.detectedAimDisks[1].suggestedRootSubfolder, 'rambuild');
      }

      const runnerFile = path.join(fx.root, 'Invoke-ElevatedRunner.ps1');
      fs.rmSync(runnerFile);
      assert.equal((await fx.apiPost('/api/state')).json.state.prerequisites.elevatedExec.status, 'runner_not_installed');

      fs.rmSync(path.join(fx.elevatedDataDir, 'runtime.json'));
      assert.equal((await fx.apiPost('/api/state')).json.state.prerequisites.elevatedExec.status, 'not_installed');

      fs.writeFileSync(runnerFile, '# restored\n');
      fs.writeFileSync(path.join(fx.elevatedDataDir, 'runtime.json'), JSON.stringify({ port: 1, token: 'x', pid: 999999 }));
      assert.equal((await fx.apiPost('/api/state')).json.state.prerequisites.elevatedExec.status, 'sidecar_stopped');

      const adoptRes = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive });
      assert.equal(adoptRes.status, 200);
      assert.equal(fx.elevRequests.length, 0);
      assert.equal(adoptRes.json.state.config.state, 'active');
      assert.equal(adoptRes.json.state.config.ownershipMode, 'adopted');

      const projects = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'projects.json'), 'utf8'));
      assert.ok(projects.projects['LegacyRepo\\wt-old']);

      const takeRes = await fx.apiPost('/api/action', { action: 'take-over' });
      assert.equal(takeRes.status, 200);
      assert.equal(takeRes.json.state.config.ownershipMode, 'managed');

      await runPowerShellJson(
        'projects-rmw.ps1',
        {
          projectsPath: path.join(fx.handle.dataDir, 'projects.json'),
          removeKeys: ['LegacyRepo\\wt-old'],
        },
        { psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'), dataDir: fx.handle.dataDir }
      );
      const projectsAfterRmw = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'projects.json'), 'utf8'));
      assert.equal('LegacyRepo\\wt-old' in projectsAfterRmw.projects, false, 'projects-rmw.ps1 must remove key under Local\\Crb-ProjectsJson');
    } finally {
      if (altSubst && secondDrive) removeSubst(secondDrive);
    }
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '2. 3-tier settings smart diff, rootSubfolder migration, rebuild tier & pendingPostRebootMount on REBOOT_REQUIRED',
    fn: async () => {
  let relinkCalls = 0;
  const fx = await createIsolatedFixture({
    runPsProjectJunctionHelper: async (mode, argsObj, ctx) => {
      if (mode === 'relink-all' && relinkCalls++ === 0) {
        return ctx.defaultRun();
      }
      return nodeProjectJunctionHelper(mode, argsObj, ctx);
    },
  });
  try {
    const projDir = path.join(fx.workRoot, 'ProjA');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

    const projKeyHash = seedProjectJunctionFixture({
      projDir,
      ramDrive: fx.ramDrive,
      appDataDir: fx.appDataDir,
      dirs: ['.pio'],
      stack: 'PlatformIO',
      isGit: true,
    });

    const poolTarget = path.join(`${fx.ramDrive}:\\`, 'cache', 'deps', 'pio-libdeps', 'ProjA', 'h1', 'esp01', 'Lib1');
    const wtLibEnv = path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash, '.pio', 'libdeps', 'esp01');
    fs.mkdirSync(poolTarget, { recursive: true });
    fs.mkdirSync(wtLibEnv, { recursive: true });
    fs.symlinkSync(path.resolve(poolTarget), path.join(wtLibEnv, 'Lib1'), 'junction');

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024, generateManualReadme: true },
      })
    );

    // Instant tier
    const rInst = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1536 } });
    assert.equal(rInst.status, 200);
    assert.equal(rInst.json.tier, 'instant');
    assert.equal(fx.elevRequests.length, 0);
    assert.match(fs.readFileSync(path.join(`${fx.ramDrive}:\\`, 'cache', 'ccache', 'ccache.conf'), 'utf8'), /max_size = 1536Mi/);

    // rootSubfolder migration without plugins\ then with plugins\
    deleteDirectorySafe(path.join(`${fx.ramDrive}:\\`, 'plugins'));
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb' } })).status, 200);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'builds', projKeyHash)));

    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug'), { recursive: true });
    fs.writeFileSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug', 'd.txt'), 'ok');
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb2' } })).status, 200);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb2', 'plugins', 'demo-plug', 'd.txt')));

    const getPioTarget = () => readJunctionTarget(path.join(projDir, '.pio'));
    assert.equal(getPioTarget().toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'crb2', 'builds', projKeyHash, '.pio').toLowerCase());

    // Security tier & combined tier
    const rSec = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
    assert.equal(rSec.json.tier, 'security');
    assert.equal(fx.elevRequests.at(-1).args[1], 'SetDefenderExclusion');

    const elevBefore = fx.elevRequests.length;
    const rCombo = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb3' }, volume: { defenderExclusion: false } });
    assert.equal(rCombo.status, 200);
    assert.equal(rCombo.json.tier, 'security');
    assert.equal(fx.elevRequests.length, elevBefore + 1);

    // Move back to ''
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: '' } })).status, 200);
    assert.equal(getPioTarget().toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());

    // Rebuild requires confirmRebuild & adopted blocks rebuild
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8 } })).status, 400);
    const cfgObj = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgObj.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgObj));
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8, label: 'NEWLBL' }, confirmRebuild: true })).status, 409);

    cfgObj.ownershipMode = 'managed';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgObj));

    // Rebuild returning REBOOT_REQUIRED persists pendingPostRebootMount
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));
    const rRebBoot = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 6, label: 'POSTREBOOT' },
      confirmRebuild: true,
    });
    assert.equal(rRebBoot.status, 200);
    assert.equal(rRebBoot.json.state.config.state, 'reboot_required');
    const savedPost = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.ok(savedPost.pendingPostRebootMount, 'Rebuild REBOOT_REQUIRED must persist pendingPostRebootMount');
    assert.equal(savedPost.pendingPostRebootMount.sizeGB, 6);
    assert.equal(savedPost.pendingPostRebootMount.label, 'POSTREBOOT');
    assert.equal('allowUnpinnedAim' in savedPost.pendingPostRebootMount, false, 'pendingPostRebootMount must not include removed allowUnpinnedAim');

    // Restore active state and test rebuild to a new drive letter
    savedPost.state = 'active';
    savedPost.pendingPostRebootMount = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(savedPost));

    const newDrive = await withSubstAllocationLock(async () => getFreeDriveLetters([fx.ramDrive])[0]);
    const newBacking = path.join(fx.root, 'newBacking');
    fs.mkdirSync(newBacking, { recursive: true });
    let newSubst = false;
    fx.setElevHandler(async () => {
      await allocateSubstDrive(newBacking, { driveLetter: newDrive });
      newSubst = true;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${newDrive}:\n` } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    try {
      fx.explorerRefreshes.length = 0;
      const rRebuild = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { driveLetter: newDrive, sizeGB: 8, label: 'NEWLBL' }, confirmRebuild: true });
      assert.equal(rRebuild.status, 200);
      assert.equal(rRebuild.json.tier, 'rebuild');
      assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: newDrive, oldDriveLetter: fx.ramDrive }]);
      assert.equal(getPioTarget().toLowerCase(), path.join(`${newDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());
    } finally {
      if (newSubst) removeSubst(newDrive);
    }
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '3. Lifecycle recovery, elevated-exec codes, uninstall guard & managed unmount ordering (UAC 1223 preserves junctions)',
    fn: async () => {
  const fx = await createIsolatedFixture({
    runPsProjectJunctionHelper: nodeProjectJunctionHelper,
  });
  try {
    // REBOOT_REQUIRED -> recheck -> active
    fx.setSubstMounted(false);
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: true },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rReb = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rReb.json.state.config.state, 'reboot_required');

    fx.setSubstMounted(true);
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rRecheck = await fx.apiPost('/api/action', { action: 'recheck' });
    assert.equal(rRecheck.json.state.config.state, 'active');

    // Partial rebuild -> unmounted -> return-to-dormant
    fx.setElevHandler(async () => {
      fx.setSubstMounted(false);
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: `[cached-ram-build] STATUS=UNMOUNTED OLD_DRIVE=${fx.ramDrive}: NEW_DRIVE=${fx.ramDrive}:\n` } },
          { event: 'done', data: { outcome: 'FAILED', exitCode: 1, message: 'Mount failed' } },
        ],
      };
    });
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8, label: 'FAIL' }, confirmRebuild: true })).status, 500);
    assert.equal((await fx.apiPost('/api/state')).json.state.config.state, 'unmounted');
    assert.equal((await fx.apiPost('/api/action', { action: 'return-to-dormant' })).json.state.config.state, 'dormant');

    // Failure codes (409, 1201..1207, 1460, 1223 zero-retry)
    fx.setElevHandler(async () => ({ httpStatus: 409, json: { ok: false, outcome: 'RUNNER_INVALID', exitCode: 1204, message: 'Runner bad' } }));
    assert.equal((await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false })).status, 409);

    for (const code of [1201, 1202, 1203, 1204, 1205, 1206, 1207, 1460, 1223]) {
      fx.elevRequests.length = 0;
      fx.setElevHandler(async () => ({
        httpStatus: 200,
        events: [{ event: 'done', data: { outcome: 'FAILED', exitCode: code, message: `err ${code}` } }],
      }));
      const rCode = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
      assert.equal(rCode.status, code === 1223 ? 409 : 500);
      assert.equal(fx.elevRequests.length, 1);
    }

    // Managed unmount runs elevated provisioner BEFORE detachAllProjects (UAC 1223 preserves project junctions)
    fx.setSubstMounted(true);
    const projDir = path.join(fx.workRoot, 'UnmountProj');
    fs.mkdirSync(projDir, { recursive: true });
    fs.writeFileSync(path.join(projDir, 'CMakeLists.txt'), 'cmake_minimum_required(VERSION 3.16)\n');
    seedProjectJunctionFixture({
      projDir,
      ramDrive: fx.ramDrive,
      appDataDir: fx.appDataDir,
      dirs: ['build'],
      stack: 'CMake',
      isGit: false,
    });

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
        build: { rootSubfolder: '' },
      })
    );
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }, { driveLetter: 'S', mounted: false }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });
    assert.equal((await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true })).status, 409);

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [{ event: 'done', data: { outcome: 'CANCELLED', exitCode: 1223, message: 'UAC cancelled' } }],
    }));
    const rCancel = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
    assert.equal(rCancel.status, 409);
    assert.equal(fs.lstatSync(path.join(projDir, 'build')).isSymbolicLink(), true, 'UAC 1223 during managed unmount must preserve project build junction');

    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));
    const rUniOk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
    assert.equal(rUniOk.status, 200);
    assert.throws(() => fs.lstatSync(path.join(projDir, 'build')), { code: 'ENOENT' }, 'Completed unmount must detach project junctions');
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '4. Mocked real-volume-root EPERM regression test for adopt & MoveRootSubfolder',
    fn: async (t) => {
  const fx = await createIsolatedFixture();
  try {
    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'RootProj', 'wt1', '.pio'), { recursive: true });
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });

    const origMkdirSync = fs.mkdirSync.bind(fs);
    const mkdirMock = t.mock.method(fs, 'mkdirSync', (p, opts) => {
      if (/^[A-Za-z]:[\\/]?$/.test(String(p))) {
        throw Object.assign(new Error(`EPERM: operation not permitted, mkdir '${p}'`), { code: 'EPERM' });
      }
      return origMkdirSync(p, opts);
    });
    try {
      const rAdopt = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive, rootSubfolder: '' });
      assert.equal(rAdopt.status, 200);
      assert.equal(rAdopt.json.state.config.ownershipMode, 'adopted');

      assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub' } })).status, 200);
      assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'sub', 'builds', 'RootProj', 'wt1', '.pio')));

      assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: '' } })).status, 200);
      assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'RootProj', 'wt1', '.pio')));
    } finally {
      mkdirMock.mock.restore();
    }
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '5. delete-build, prune-orphans, delete-plugin-data, clear-caches & clear-pooled-deps preserve NTFS junction targets',
    fn: async () => {
  const fx = await createIsolatedFixture({
    runPsProjectJunctionHelper: (mode, argsObj, ctx) =>
      mode === 'clean-dangling-libdeps' ? ctx.defaultRun() : nodeProjectJunctionHelper(mode, argsObj, ctx),
  });
  const savedUserProfile = process.env.USERPROFILE;
  const savedPath = process.env.PATH;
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

    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;
    assert.equal((await fx.apiPost('/api/action', { action: 'clear-pooled-deps' })).status, 200);
    assert.equal(fs.readdirSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps')).length, 0);
  } finally {
    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;
    await fx.cleanup();
  }
    },
  },

  {
    name: '6. MoveRootSubfolder self-nesting 400, non-empty dest 409, dangling junctions & same-volume rollback',
    fn: async (t) => {
  const fx = await createIsolatedFixture();
  try {
    const ramRoot = `${fx.ramDrive}:\\`;
    const sub1Root = path.join(ramRoot, 'sub1');
    const srcBuildDir = path.join(sub1Root, 'builds', 'RepoB', 'wt1');
    fs.mkdirSync(srcBuildDir, { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'cache', 'ccache'), { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'temp', 'ccache'), { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'plugins'), { recursive: true });
    fs.writeFileSync(path.join(srcBuildDir, 'file.txt'), 'src-content');

    const extLive = path.join(fx.workRoot, 'extLiveMove');
    fs.mkdirSync(extLive, { recursive: true });
    fs.writeFileSync(path.join(extLive, 'sentinel.txt'), 'keep-extLiveMove');
    const missingDang = path.join(fx.workRoot, 'missingDangMove');
    fs.mkdirSync(missingDang, { recursive: true });
    fs.symlinkSync(path.resolve(extLive), path.join(srcBuildDir, 'jLive'), 'junction');
    fs.symlinkSync(path.resolve(missingDang), path.join(srcBuildDir, 'jDang'), 'junction');
    fs.rmdirSync(missingDang);

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
        build: { rootSubfolder: 'sub1', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
      })
    );

    // Self-nesting guard -> 400
    const rSelfNest = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub1\\builds\\nested' } });
    assert.equal(rSelfNest.status, 400);

    // Non-empty destination conflict -> 409 refuse (never silently overwrite!)
    const conflictDest = path.join(ramRoot, 'sub2', 'builds', 'RepoB', 'wt1', 'file.txt');
    fs.mkdirSync(path.dirname(conflictDest), { recursive: true });
    fs.writeFileSync(conflictDest, 'existing-dest-data');

    const rConflict = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub2' } });
    assert.equal(rConflict.status, 409);
    assert.match(rConflict.json.error, /already exists and is not empty/i);
    assert.equal(fs.readFileSync(conflictDest, 'utf8'), 'existing-dest-data', 'Conflicting non-empty destination must remain untouched');
    assert.equal(fs.readFileSync(path.join(srcBuildDir, 'file.txt'), 'utf8'), 'src-content', 'Source must remain untouched after 409');
    deleteDirectorySafe(path.join(ramRoot, 'sub2'));

    // Same-volume failure mid-move rolls back earlier moved folders (undoMoves)
    const origRenameSync = fs.renameSync.bind(fs);
    let renameCalls = 0;
    const renameMock = t.mock.method(fs, 'renameSync', (oldP, newP) => {
      if (String(oldP).includes(`${fx.ramDrive}:\\sub1`) && String(newP).includes(`${fx.ramDrive}:\\sub_fail`)) {
        renameCalls++;
        if (renameCalls === 2) {
          throw Object.assign(new Error('EBUSY: simulated lock on second folder'), { code: 'EBUSY' });
        }
      }
      return origRenameSync(oldP, newP);
    });
    try {
      const rRollback = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub_fail' } });
      assert.equal(rRollback.status, 500);
      assert.ok(fs.existsSync(path.join(sub1Root, 'builds', 'RepoB', 'wt1', 'file.txt')), 'Rollback must restore builds\\ back to sub1');
      assert.equal(fs.existsSync(path.join(ramRoot, 'sub_fail', 'builds')), false, 'Rollback must undo partial sub_fail\\builds move');
      const cfgRoll = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
      assert.equal(cfgRoll.build.rootSubfolder, 'sub1');
      assert.equal(cfgRoll.pendingJob, null);
    } finally {
      renameMock.mock.restore();
    }

    // Dangling layout junctions survive atomic move cleanly
    const missingLayout = path.join(fx.workRoot, 'missingLayout');
    fs.mkdirSync(missingLayout, { recursive: true });
    deleteDirectorySafe(path.join(sub1Root, 'temp'));
    fs.symlinkSync(path.resolve(missingLayout), path.join(sub1Root, 'temp'), 'junction');
    fs.rmdirSync(missingLayout);

    const rMoveOk = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub3' } });
    assert.equal(rMoveOk.status, 200);
    assert.equal(fs.readFileSync(path.join(ramRoot, 'sub3', 'builds', 'RepoB', 'wt1', 'file.txt'), 'utf8'), 'src-content');
    assert.equal(fs.lstatSync(path.join(ramRoot, 'sub3', 'builds', 'RepoB', 'wt1', 'jLive')).isSymbolicLink(), true);
    assert.equal(fs.lstatSync(path.join(ramRoot, 'sub3', 'builds', 'RepoB', 'wt1', 'jDang')).isSymbolicLink(), true);
    assert.equal(fs.readFileSync(path.join(extLive, 'sentinel.txt'), 'utf8'), 'keep-extLiveMove');
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '7. Backend activeUiJob tracking for Unmount and SetDefenderExclusion',
    fn: async () => {
  const fxJob = await createIsolatedFixture();
  try {
    fs.writeFileSync(
      path.join(fxJob.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fxJob.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
      })
    );
    let releaseJob;
    let enteredJob;
    const jobGate = new Promise((r) => { releaseJob = r; });
    const enteredJobP = new Promise((r) => { enteredJob = r; });
    fxJob.setElevHandler(async () => {
      enteredJob();
      await jobGate;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });

    const defP = fxJob.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
    await enteredJobP;
    const defJob = (await fxJob.apiPost('/api/state', { cached: true })).json.state.activeJob;
    assert.equal(defJob?.action, 'SetDefenderExclusion');
    assert.ok(Array.isArray(defJob?.logs) && defJob.logs.length >= 1, 'activeJob.logs must accumulate progress lines');
    assert.equal(defJob.logs.some((l) => /^[1-6]\.\s/.test(l)), false, 'activeJob.logs must not contain numeric index prefixes');
    releaseJob();
    assert.equal((await defP).status, 200);
    assert.equal((await fxJob.apiPost('/api/state', { cached: true })).json.state.activeJob, null);

    let releaseUnm;
    let enteredUnm;
    const unmGate = new Promise((r) => { releaseUnm = r; });
    const enteredUnmP = new Promise((r) => { enteredUnm = r; });
    fxJob.setElevHandler(async () => {
      enteredUnm();
      await unmGate;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    const unmP = fxJob.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
    await enteredUnmP;
    const unmJob = (await fxJob.apiPost('/api/state', { cached: true })).json.state.activeJob;
    assert.equal(unmJob?.action, 'Unmount');
    assert.ok(Array.isArray(unmJob?.logs) && unmJob.logs.length >= 1, 'Unmount activeJob.logs must accumulate progress lines');
    assert.equal(unmJob.logs.some((l) => /^[1-6]\.\s/.test(l)), false, 'Unmount activeJob.logs must not contain numeric index prefixes');
    releaseUnm();
    assert.equal((await unmP).status, 200);
    assert.equal((await fxJob.apiPost('/api/state', { cached: true })).json.state.activeJob, null);
  } finally {
    await fxJob.cleanup();
  }
    },
  },

  {
    name: '8. Rebuild changing driveLetter with REBOOT_REQUIRED persists previousDriveLetter & relinks on finish-post-reboot-mount',
    fn: async () => {
  const fx = await createIsolatedFixture({ mountSubst: true, runPsProjectJunctionHelper: nodeProjectJunctionHelper });
  const d1 = fx.ramDrive;
  let d2 = null;
  let d2Subst = false;
  try {
    const d2Backing = path.join(fx.root, 'd2Backing');
    fs.mkdirSync(d2Backing, { recursive: true });
    const projDir = path.join(fx.workRoot, 'RelinkPostReboot');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

    const projKey = seedProjectJunctionFixture({
      projDir,
      ramDrive: d1,
      appDataDir: fx.appDataDir,
      dirs: ['.pio'],
      stack: 'PlatformIO',
      isGit: true,
    });

    d2 = await withSubstAllocationLock(async () => getFreeDriveLetters([d1])[0]);

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: d1, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, generateManualReadme: true },
      })
    );

    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));

    const rReb = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: d2, sizeGB: 8, label: 'POSTMOVED' },
      confirmRebuild: true,
    });
    assert.equal(rReb.status, 200);
    assert.equal(rReb.json.state.config.state, 'reboot_required');
    const savedCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(savedCfg.pendingPostRebootMount.driveLetter, d2);
    assert.equal(savedCfg.pendingPostRebootMount.previousDriveLetter, d1, 'previousDriveLetter must be persisted across reboot');

    // Simulate post-reboot: d2 is mounted when FinishPostRebootMount completes
    await allocateSubstDrive(d2Backing, { driveLetter: d2 });
    d2Subst = true;
    fx.explorerRefreshes.length = 0;
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${d2}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));

    const rFinish = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
    assert.equal(rFinish.status, 200, `finish-post-reboot-mount failed: ${JSON.stringify(rFinish.json)}`);
    assert.equal(rFinish.json.state.config.state, 'active');
    assert.equal(rFinish.json.state.config.volume.driveLetter, d2);
    assert.equal(rFinish.json.state.config.pendingPostRebootMount, null);
    assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: d2, oldDriveLetter: d1 }]);

    const relinkedTarget = readJunctionTarget(path.join(projDir, '.pio'));
    assert.equal(relinkedTarget.toLowerCase(), path.join(`${d2}:\\`, 'builds', projKey, '.pio').toLowerCase());
  } finally {
    if (d2Subst && d2) removeSubst(d2);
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
      build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, generateManualReadme: false },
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
      path.join(unitRam, 'builds', 'UnitRepo', 'wt1', '.build-locks', `${process.pid}-${myFt}.json`),
      JSON.stringify({ pid: process.pid, startFileTimeUtc: myFt, kind: 'build' })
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
    name: '16. R6 POST /api/browse-aim-installer serialization (409 busy), cancel/select & independence from actionInFlight',
    fn: async () => {
  let browseHandlerImpl = async () => ({ ok: true, cancelled: true, path: null });
  const fx = await createIsolatedFixture({
    mountSubst: false,
    browseAimInstaller: async (args) => browseHandlerImpl(args),
  });

  try {
    // 16a. Cancel & Select responses
    const rCancel = await fx.apiPost('/api/browse-aim-installer', {});
    assert.equal(rCancel.status, 200);
    assert.deepEqual(rCancel.json, { ok: true, cancelled: true, path: null });

    browseHandlerImpl = async () => ({ ok: true, cancelled: false, path: 'C:\\Downloads\\AIMtk20260420.zip' });
    const rSelect = await fx.apiPost('/api/browse-aim-installer', { currentPath: '' });
    assert.equal(rSelect.status, 200);
    assert.deepEqual(rSelect.json, { ok: true, cancelled: false, path: 'C:\\Downloads\\AIMtk20260420.zip' });

    // 16b. Concurrent browse returns 409 while first dialog is open
    let releaseBrowse;
    let enteredBrowse;
    const browseGate = new Promise((r) => { releaseBrowse = r; });
    const enteredBrowseP = new Promise((r) => { enteredBrowse = r; });
    browseHandlerImpl = async () => {
      enteredBrowse();
      await browseGate;
      return { ok: true, cancelled: false, path: 'C:\\Temp\\picked.cab' };
    };
    const b1 = fx.apiPost('/api/browse-aim-installer', {});
    await enteredBrowseP;
    const b2 = await fx.apiPost('/api/browse-aim-installer', {});
    assert.equal(b2.status, 409);
    releaseBrowse();
    assert.equal((await b1).status, 200);

    // 16c. Browse succeeds even while an elevated /api/action is in flight!
    browseHandlerImpl = async () => ({ ok: true, cancelled: false, path: 'C:\\Temp\\during_action.zip' });
    let releaseAct;
    let enteredAct;
    const actGate = new Promise((r) => { releaseAct = r; });
    const enteredActP = new Promise((r) => { enteredAct = r; });
    fx.setElevHandler(async () => {
      enteredAct();
      await actGate;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    const instP = fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    await enteredActP;
    const rDuringAct = await fx.apiPost('/api/browse-aim-installer', {});
    assert.equal(rDuringAct.status, 200, 'Browse must be independent of actionInFlight');
    assert.equal(rDuringAct.json.path, 'C:\\Temp\\during_action.zip');
    releaseAct();
    await instP;
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '17. v3.0.0 bootstrap vs skip_teardown trampolines, close() awaits waitAdvisoryCheck & CRB_PS_ARGS_B64 detect-env.ps1 resolution',
    fn: async () => {
  // 17a. Uninstalled provisioner -> bootstrap trampoline + banner
  const fxBoot = await createIsolatedFixture({ installedProvisioner: false, mountSubst: false });
  try {
    fxBoot.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fxBoot.ramDrive],
      recommendedDriveLetter: fxBoot.ramDrive,
    });
    const rBoot = await fxBoot.apiPost('/api/action', {
      action: 'install',
      driveLetter: fxBoot.ramDrive,
      installCcache: false,
    });
    assert.equal(rBoot.status, 200);
    assert.equal(fxBoot.elevRequests.length, 1);
    assert.match(fxBoot.elevRequests[0].script, /CRB-Provisioner\.zip/);
    assert.match(fxBoot.elevRequests[0].script, /-Action InstallSelf/);
    assert.match(fxBoot.elevRequests[0].reason, /\[Provisioner Sync: bootstrap -> v/);
  } finally {
    await fxBoot.cleanup();
  }

  // 17b. Installed provisioner + UninstallAll -UninstallDriver -> skip_teardown omits SelfUpdate
  const fxTeardown = await createIsolatedFixture({ mountSubst: true });
  try {
    fs.writeFileSync(
      path.join(fxTeardown.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fxTeardown.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 1024 },
      })
    );
    fxTeardown.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [{ driveLetter: fxTeardown.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fxTeardown.ramDrive,
    });
    const rUninst = await fxTeardown.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
    assert.equal(rUninst.status, 200);
    assert.equal(fxTeardown.elevRequests.length, 1);
    assert.equal(fxTeardown.elevRequests[0].script.includes('-Action SelfUpdate'), false, 'skip_teardown must omit SelfUpdate');
    assert.ok(fxTeardown.elevRequests[0].args.includes('-UninstallDriver=true'));
  } finally {
    await fxTeardown.cleanup();
  }

  // 17c. main.mjs close() awaits in-flight provisionerCatalog.waitAdvisoryCheck()
  const fxAdv = await createIsolatedFixture({
    mountSubst: false,
    disableAdvisoryFetch: true,
  });
  try {
    let releaseAdv;
    let advStarted;
    let advFinished = false;
    const advGate = new Promise((r) => { releaseAdv = r; });
    const advStartedP = new Promise((r) => { advStarted = r; });
    const customCatalog = createProvisionerCatalog({
      dataDir: fxAdv.appDataDir,
      installDir: fxAdv.provisionerInstallDir,
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: false,
      fetchFn: async () => {
        advStarted();
        await advGate;
        advFinished = true;
        return { ok: false, status: 404, headers: new Headers() };
      },
    });
    const mgr = await startManager({
      appDataDir: path.join(fxAdv.root, 'advApp'),
      elevatedDataDir: fxAdv.elevatedDataDir,
      provisionerInstallDir: fxAdv.provisionerInstallDir,
      provisionerCatalog: customCatalog,
      sidecarDir: fxAdv.root,
      argv: [],
      webPort: 0,
      uiToken: 'adv-close-tok',
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20260420', rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: [fxAdv.ramDrive],
        recommendedDriveLetter: fxAdv.ramDrive,
      }),
    });
    const bgCheck = customCatalog.checkAdvisoryCatalog({ allowNetwork: true });
    await advStartedP;
    let closeDone = false;
    const closeP = mgr.close().then(() => { closeDone = true; });
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(closeDone, false, 'close() must wait for in-flight waitAdvisoryCheck()');
    releaseAdv();
    await bgCheck;
    await closeP;
    assert.equal(advFinished, true);
    assert.equal(closeDone, true);
  } finally {
    await fxAdv.cleanup();
  }

  // 17d. detect-env.ps1 consumes forwarded readOnlyLibDir & authoritativeCatalogPath via CRB_PS_ARGS_B64
  const fxPs = await createIsolatedFixture({ mountSubst: false });
  try {
    const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
    const modPaths = createProvisionerCatalog({
      dataDir: fxPs.handle.dataDir,
      installDir: fxPs.provisionerInstallDir,
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: true,
    }).resolveReadOnlyModulePaths();
    assert.equal(modPaths?.tier, 1);
    const detRes = await runPowerShellJson(
      'detect-env.ps1',
      {
        readOnlyLibDir: modPaths.readOnlyLibDir,
        authoritativeCatalogPath: modPaths.authoritativeCatalogPath,
      },
      { psDir, dataDir: fxPs.handle.dataDir, timeoutMs: 30000 }
    );
    assert.equal(typeof detRes.aimToolkit?.installed, 'boolean');
    assert.ok(Array.isArray(detRes.freeDriveLetters));
  } finally {
    await fxPs.cleanup();
  }
    },
  },

  {
    name: '18. tests/ facility: clearCaches selective & fail-closed pruning, 409 volume-op blocking, settings.mjs overlap/move & test-lock-change IPC',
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

        // 18a. Pre-upgrade volume without tests\<userKey>: clearCaches() must never create missing tests\<userKey>
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        assert.equal(fs.existsSync(userTestsDir), false);
        assert.equal((await fx.apiPost('/api/action', { action: 'clear-caches' })).status, 200);
        assert.equal(fs.existsSync(userTestsDir), false, 'clearCaches() must not create missing tests/<userKey> on pre-upgrade volumes');

        // 18b. Selective pruning under tests\<userKey>\: preserves live-locked runDir and other users, prunes dead runs & dead locks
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
        assert.equal(fs.existsSync(deadRunDir), false, 'Dead unlocked runDir must be deleted');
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

        // 18f. settings.mjs OVERLAP_SUBDIRS vs MANAGED_SUBDIRS exclusion of tests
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

        const rMoveSub2 = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub2' } });
        assert.equal(rMoveSub2.status, 200);
        assert.equal(fs.readFileSync(path.join(ramRoot, 'sub2', 'builds', 'R', 'wt', 'f.txt'), 'utf8'), 'build-ok');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', userKey, 'old-run', 'old.tmp')), false, 'moveSubfoldersOnVolume must exclude tests');
        assert.equal(fs.existsSync(sub1TestFile), true, 'Old sub1/tests must not be moved by moveSubfoldersOnVolume');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', '.locks')), true, 'ensureRamRootLayout must provision new sub2/tests/.locks');
        assert.equal(fs.existsSync(path.join(ramRoot, 'sub2', 'tests', userKey)), true, 'ensureRamRootLayout must provision new sub2/tests/<userKey>');
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },
], { salt: 'crb-sidecar-actions-core' });
