import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFile, execFileSync } from 'node:child_process';
import { promisify } from 'node:util';
import {
  REPO_ROOT,
  getFreeDriveLetters,
  withSubstAllocationLock,
  createSubst,
  removeSubst,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import { deleteDirectorySafe } from '../sidecars/manager/main.mjs';
import {
  TRUST_REFRESH_WARNING_BANNER,
  CLEAN_REINSTALL_WARNING_BANNER,
  CLEAN_UNINSTALL_WARNING_BANNER,
} from '../sidecars/manager/elevatedClient.mjs';
import { PINNED_AIM_RELEASE } from '../sidecars/manager/installer.mjs';
import { buildAffectedDisksSummary, buildTrustResolutionPlan } from '../sidecars/manager/actions/trustPreflight.mjs';

const execFileAsync = promisify(execFile);

test('1. Dormant startup, elevatedExec status, multi-disk & legacy adoption discovery + take-over', async () => {
  const fx = await createIsolatedFixture({ useInProcessMutexOnly: false });
  const secondDrive = await withSubstAllocationLock(async () => getFreeDriveLetters([fx.ramDrive])[0]);
  try {
    const configPath = path.join(fx.handle.dataDir, 'config.json');
    assert.equal(fs.existsSync(configPath), false, 'Boot must not create or mutate config.json');

    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'LegacyRepo', 'wt-old', '.pio'), { recursive: true });

    const secondBacking = path.join(fx.root, 'secondBacking');
    fs.mkdirSync(secondBacking, { recursive: true });
    fs.writeFileSync(path.join(secondBacking, 'notes.txt'), 'external user data');
    let altSubst = false;
    try {
      createSubst(secondDrive, secondBacking);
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
    } finally {
      if (altSubst) removeSubst(secondDrive);
    }
  } finally {
    await fx.cleanup();
  }
});

test('2. 3-tier settings smart diff, rootSubfolder migration, rebuild tier & pendingPostRebootMount on REBOOT_REQUIRED', async () => {
  const fx = await createIsolatedFixture();
  try {
    const projDir = path.join(fx.workRoot, 'ProjA');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

    const { stdout: projKeyOut } = await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output $c.ProjectKey`,
    ], { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true });
    const projKeyHash = projKeyOut.trim();

    const poolTarget = path.join(`${fx.ramDrive}:\\`, 'cache', 'deps', 'pio-libdeps', 'ProjA', 'h1', 'esp01', 'Lib1');
    const wtLibEnv = path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash, '.pio', 'libdeps', 'esp01');
    fs.mkdirSync(poolTarget, { recursive: true });
    fs.mkdirSync(wtLibEnv, { recursive: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(wtLibEnv, 'Lib1'), poolTarget], { windowsHide: true });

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

    const getPioTarget = async () => (await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
    ], { encoding: 'utf8', windowsHide: true })).stdout.trim();
    assert.equal((await getPioTarget()).toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'crb2', 'builds', projKeyHash, '.pio').toLowerCase());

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
    assert.equal((await getPioTarget()).toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());

    // Rebuild requires confirmRebuild & adopted blocks rebuild
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'NEWLBL' } })).status, 400);
    const cfgObj = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgObj.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgObj));
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'NEWLBL' }, confirmRebuild: true })).status, 409);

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
      createSubst(newDrive, newBacking);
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
      const rRebuild = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { driveLetter: newDrive, label: 'NEWLBL' }, confirmRebuild: true });
      assert.equal(rRebuild.status, 200);
      assert.equal(rRebuild.json.tier, 'rebuild');
      assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: newDrive, oldDriveLetter: fx.ramDrive }]);
      assert.equal((await getPioTarget()).toLowerCase(), path.join(`${newDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());
    } finally {
      if (newSubst) removeSubst(newDrive);
    }
  } finally {
    await fx.cleanup();
  }
});

test('3. Lifecycle recovery, elevated-exec codes, uninstall guard & managed unmount ordering (UAC 1223 preserves junctions)', async () => {
  const fx = await createIsolatedFixture();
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
    assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'FAIL' }, confirmRebuild: true })).status, 500);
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
    await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('build') -Stack 'CMake' | Out-Null`,
    ], { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true });

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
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
});

test('4. Mocked real-volume-root EPERM regression test for adopt & MoveRootSubfolder', async (t) => {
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
});

test('5. delete-build, prune-orphans, delete-plugin-data, clear-caches & clear-pooled-deps preserve NTFS junction targets', async () => {
  const fx = await createIsolatedFixture();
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
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
      })
    );

    const activeProj = path.join(fx.workRoot, 'ProjActive');
    const orphanProj = path.join(fx.workRoot, 'ProjOrphan');
    fs.mkdirSync(activeProj, { recursive: true });
    fs.mkdirSync(orphanProj, { recursive: true });
    fs.writeFileSync(path.join(activeProj, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(orphanProj, 'platformio.ini'), '[env:esp01]\n');

    const keysOut = execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${ramRoot}' | Out-Null; $c1 = Get-ProjectRamContext -Path '${activeProj}'; Ensure-ProjectBuildJunctions -ProjectContext $c1 -RamDiskRoot '${ramRoot}' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c1 -RamRoot '${ramRoot}' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; $c2 = Get-ProjectRamContext -Path '${orphanProj}'; Ensure-ProjectBuildJunctions -ProjectContext $c2 -RamDiskRoot '${ramRoot}' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c2 -RamRoot '${ramRoot}' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output "$($c1.ProjectKey)|$($c2.ProjectKey)"`,
      ],
      { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true }
    ).trim();
    const [activeKey, orphanKey] = keysOut.split('|');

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
      execFileSync('cmd', ['/c', 'mklink', '/J', path.join(envDir, 'LibKeep'), poolKeep], { windowsHide: true });
      execFileSync('cmd', ['/c', 'mklink', '/J', path.join(envDir, 'LibDangling'), missingPool], { windowsHide: true });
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
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(plugDir, 'link'), extTarget], { windowsHide: true });
    assert.equal((await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'plug-junc' })).status, 200);
    assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');

    const emptyHome = path.join(fx.workRoot, 'emptyHome');
    fs.mkdirSync(emptyHome, { recursive: true });
    process.env.USERPROFILE = emptyHome;
    process.env.PATH = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32');

    const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
    fs.mkdirSync(ccacheDir, { recursive: true });
    fs.writeFileSync(path.join(ccacheDir, 'ccache.conf'), 'max_size = 1024Mi\n');
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(ccacheDir, 'subJ'), extTarget], { windowsHide: true });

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
});

test('6. MoveRootSubfolder self-nesting 400, non-empty dest 409, dangling junctions & same-volume rollback', async (t) => {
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
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(srcBuildDir, 'jLive'), extLive], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(srcBuildDir, 'jDang'), missingDang], { windowsHide: true });
    fs.rmdirSync(missingDang);

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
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
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(sub1Root, 'temp'), missingLayout], { windowsHide: true });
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
});

test('7. Backend activeUiJob tracking for Unmount and SetDefenderExclusion', async () => {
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
});

test('8. Rebuild changing driveLetter with REBOOT_REQUIRED persists previousDriveLetter & relinks on finish-post-reboot-mount', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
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

    const projKey = execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${d1}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${d1}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${d1}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output $c.ProjectKey`,
      ],
      { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true }
    ).trim();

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
      volume: { driveLetter: d2, label: 'POSTMOVED' },
      confirmRebuild: true,
    });
    assert.equal(rReb.status, 200);
    assert.equal(rReb.json.state.config.state, 'reboot_required');
    const savedCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(savedCfg.pendingPostRebootMount.driveLetter, d2);
    assert.equal(savedCfg.pendingPostRebootMount.previousDriveLetter, d1, 'previousDriveLetter must be persisted across reboot');

    // Simulate post-reboot: d2 is mounted when FinishPostRebootMount completes
    await withSubstAllocationLock(async () => {
      createSubst(d2, d2Backing);
      d2Subst = true;
    });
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

    const relinkedTarget = execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
      ],
      { encoding: 'utf8', windowsHide: true }
    ).trim();
    assert.equal(relinkedTarget.toLowerCase(), path.join(`${d2}:\\`, 'builds', projKey, '.pio').toLowerCase());
  } finally {
    if (d2Subst && d2) removeSubst(d2);
    await fx.cleanup();
  }
});

test('9. Model 5B preflightInstalledAimTrust: AIM_TRUST_CONFIRM_REQUIRED (409), refresh escalation, stale digest, signature_invalid & signed-only ops', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  try {
    const digestA = 'A'.repeat(64);
    const digestB = 'B'.repeat(64);
    const driftedTrust = {
      status: 'drifted',
      installedVersion: '20260420',
      recordedVersion: '20260420',
      recordedAtUtc: '2026-12-16T00:00:00Z',
      trustSource: 'pinned-install',
      manifestSha256: digestA,
      recordedManifestSha256: digestB,
      signatureErrors: [],
      changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
    };
    const unrecordedTrust = {
      status: 'unrecorded',
      installedVersion: '20260420',
      recordedVersion: null,
      recordedAtUtc: null,
      trustSource: null,
      manifestSha256: digestA,
      recordedManifestSha256: null,
      signatureErrors: [],
      changedFiles: [],
    };
    const sigInvalidTrust = {
      status: 'signature_invalid',
      installedVersion: '20260420',
      recordedVersion: '20260420',
      recordedAtUtc: '2026-12-16T00:00:00Z',
      trustSource: 'pinned-install',
      manifestSha256: digestA,
      recordedManifestSha256: digestA,
      signatureErrors: ["Authenticode signature invalid for 'aim_ll.exe' (Status=NotSigned)."],
      changedFiles: [],
    };

    // 9a. Install reusing already-installed AIM: unrecorded -> 409 AIM_TRUST_CONFIRM_REQUIRED; matching refresh -> 200
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: unrecordedTrust },
      aimDisks: [],
      defenderAvailable: true,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rInst409 = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rInst409.status, 409);
    assert.equal(rInst409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(rInst409.json.trust.status, 'unrecorded');
    assert.equal(fx.elevRequests.length, 0);

    // Stale/mismatched digest rejected with 409 AIM_TRUST_CONFIRM_REQUIRED
    const rInstStale = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestB,
    });
    assert.equal(rInstStale.status, 409);
    assert.equal(rInstStale.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(fx.elevRequests.length, 0);

    const rInstOk = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestA.toLowerCase(),
    });
    assert.equal(rInstOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'));
    assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-ExpectedInstalledDigest') + 1], digestA);
    assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

    // 9b. Mount & finish-post-reboot-mount under drifted trust
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: driftedTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: true,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });
    const cfgPath = path.join(fx.handle.dataDir, 'config.json');
    const cfgMount = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgMount.state = 'unmounted';
    cfgMount.ownershipMode = 'managed';
    fs.writeFileSync(cfgPath, JSON.stringify(cfgMount, null, 2));

    fx.elevRequests.length = 0;
    const rMount409 = await fx.apiPost('/api/action', { action: 'mount' });
    assert.equal(rMount409.status, 409);
    assert.equal(rMount409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(rMount409.json.trust.changedFiles[0].name, 'ramdyn.exe');
    assert.equal(fx.elevRequests.length, 0);

    const rMountOk = await fx.apiPost('/api/action', {
      action: 'mount',
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestA,
    });
    assert.equal(rMountOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'));
    assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));
    assert.match(String(fx.elevRequests[0].reason || ''), /ramdyn\.exe \(modified\)/);

    const cfgPost = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgPost.state = 'reboot_required';
    cfgPost.pendingPostRebootMount = {
      driveLetter: fx.ramDrive,
      sizeGB: 4,
      dynamic: true,
      blockSizeExp: 17,
      label: 'RAMBUILD',
      defenderExclusion: false,
      createdAt: new Date().toISOString(),
    };
    fs.writeFileSync(cfgPath, JSON.stringify(cfgPost, null, 2));

    fx.elevRequests.length = 0;
    const rFprm409 = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
    assert.equal(rFprm409.status, 409);
    assert.equal(rFprm409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    const rFprmOk = await fx.apiPost('/api/action', {
      action: 'finish-post-reboot-mount',
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestA,
    });
    assert.equal(rFprmOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'));

    // 9c. apply-settings Rebuild under drifted trust, vs Defender exclusion (signed-only) succeeding under drifted trust!
    fx.elevRequests.length = 0;
    const rDefOk = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
    assert.equal(rDefOk.status, 200, 'Signed-only SetDefenderExclusion must succeed under unsigned drift');
    assert.equal(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'), false);

    fx.elevRequests.length = 0;
    const rReb409 = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'DRIFTED' }, confirmRebuild: true });
    assert.equal(rReb409.status, 409);
    assert.equal(rReb409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(fx.elevRequests.length, 0);

    const rRebOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { label: 'DRIFTED' },
      confirmRebuild: true,
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestA,
    });
    assert.equal(rRebOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'));
    assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

    // 9d. uninstallDriver: true requires trust confirmation under drift; signature_invalid is hard 409 (no bypass); uninstallDriver: false succeeds under drift!
    fx.elevRequests.length = 0;
    const rUniDrv409 = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
    assert.equal(rUniDrv409.status, 409);
    assert.equal(rUniDrv409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(fx.elevRequests.length, 0);

    const rUniDrvOk = await fx.apiPost('/api/action', {
      action: 'uninstall',
      uninstallDriver: true,
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: digestA,
    });
    assert.equal(rUniDrvOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'));
    assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

    // Restore active state and test signature_invalid hard 409 vs uninstallDriver: false under unsigned drift
    const cfgAct = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgAct.state = 'active';
    cfgAct.ownershipMode = 'managed';
    cfgAct.volume.driveLetter = fx.ramDrive;
    fs.writeFileSync(cfgPath, JSON.stringify(cfgAct, null, 2));

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: sigInvalidTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: true,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });
    fx.elevRequests.length = 0;
    for (const reqBody of [
      { action: 'mount', refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
      { action: 'apply-settings', volume: { label: 'SIGBAD' }, confirmRebuild: true, refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
      { action: 'uninstall', uninstallDriver: true, refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
    ]) {
      const rSig = await fx.apiPost('/api/action', reqBody);
      assert.equal(rSig.status, 409, `signature_invalid must hard-fail 409 for ${reqBody.action}`);
      assert.equal(rSig.json.code, null, 'signature_invalid must NOT offer AIM_TRUST_CONFIRM_REQUIRED bypass');
      assert.match(rSig.json.error, /Authenticode/i);
    }
    assert.equal(fx.elevRequests.length, 0);

    // uninstallDriver: false (Unmount) succeeds under unsigned drift
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: driftedTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: true,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rUnmountOk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
    assert.equal(rUnmountOk.status, 200);
    assert.equal(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'), false);
  } finally {
    await fx.cleanup();
  }
});

test('10. Clean re-install resolution plans, affectedDisks accuracy & -CleanReinstall forwarding across actions', async () => {
  // 10a. buildAffectedDisksSummary distinguishes managed, persistent external, and ephemeral cim-only disks
  const disks = buildAffectedDisksSummary(
    {
      aimDisks: [
        { driveLetter: 'R', mounted: true, sizeGB: 4, label: 'RAMBUILD', registrySource: 'prefixed', totalBytes: 4e9, freeBytes: 3e9 },
        { driveLetter: 'S', mounted: true, sizeGB: 2, label: 'EXTPERS', registrySource: 'prefixed', totalBytes: 2e9, freeBytes: 1e9 },
        { driveLetter: 'T', mounted: true, sizeGB: 1, label: 'EXTEPH', registrySource: 'cim-only', totalBytes: 1e9, freeBytes: 5e8 },
      ],
    },
    { volume: { driveLetter: 'R' } },
    { usedBytes: 1e9 },
    'mount'
  );
  assert.match(disks[0].impactSummary, /builds, caches, and plugin data will be cleared, then remounted/i);
  assert.match(disks[1].impactSummary, /saved in registry.*drive remounts empty/i);
  assert.match(disks[2].impactSummary, /temporary.*files and drive letter will be lost.*no saved registry setting/i);

  // 10b. buildTrustResolutionPlan decision tree
  const planPinMismatch = buildTrustResolutionPlan({
    trust: { status: 'unrecorded', installedVersion: '20260420', changedFiles: [{ name: 'ramdyn.exe', kind: 'modified' }] },
    upstreamCheck: { status: 'pinned_unchanged', pinnedUpstreamChanged: false },
    aimLatest: { version: '20260501' },
    affectedDisks: disks,
    actionName: 'mount',
  });
  assert.equal(planPinMismatch.scenario, 'pinned_mismatch_upstream_unchanged');
  assert.equal(planPinMismatch.severity, 'error');
  assert.equal(planPinMismatch.defaultOption, 'clean_reinstall_pinned');
  assert.deepEqual(planPinMismatch.options.map((o) => o.id), ['clean_reinstall_pinned', 'clean_reinstall_latest', 'trust_current']);
  assert.equal(planPinMismatch.options[2].discouraged, true);

  const planPinUpChangedUnrec = buildTrustResolutionPlan({
    trust: { status: 'unrecorded', installedVersion: '20260420', changedFiles: [] },
    upstreamCheck: { status: 'pinned_upstream_changed', pinnedUpstreamChanged: true },
    aimLatest: { version: '20260501' },
    affectedDisks: [],
    actionName: 'install',
  });
  assert.equal(planPinUpChangedUnrec.scenario, 'pinned_upstream_changed');
  assert.equal(planPinUpChangedUnrec.defaultOption, 'trust_current');
  assert.deepEqual(planPinUpChangedUnrec.options.map((o) => o.id), ['trust_current', 'clean_reinstall_latest']);

  const planOtherMatched = buildTrustResolutionPlan({
    trust: { status: 'unrecorded', installedVersion: '20251022', changedFiles: [] },
    upstreamCheck: { status: 'matched', matched: true },
    aimLatest: { version: '20260420' },
    affectedDisks: [],
    actionName: 'mount',
  });
  assert.equal(planOtherMatched.scenario, 'other_version_upstream_matched');
  assert.equal(planOtherMatched.severity, 'warn');
  assert.equal(planOtherMatched.defaultOption, 'trust_current');
  assert.match(planOtherMatched.headline, /matches the official SourceForge release/i);

  const planOtherMismatch = buildTrustResolutionPlan({
    trust: { status: 'unrecorded', installedVersion: '20251022', changedFiles: [] },
    upstreamCheck: { status: 'mismatched', matched: false, changedFiles: [{ name: 'config.exe', kind: 'modified' }] },
    aimLatest: { version: '20260420' },
    affectedDisks: [],
    actionName: 'mount',
  });
  assert.equal(planOtherMismatch.scenario, 'other_version_upstream_mismatched');
  assert.equal(planOtherMismatch.severity, 'error');
  assert.equal(planOtherMismatch.defaultOption, 'clean_reinstall_pinned');

  const planSigBad = buildTrustResolutionPlan({
    trust: { status: 'signature_invalid', installedVersion: '20260420', signatureErrors: ['bad sig'] },
    aimLatest: { version: '20260501' },
    affectedDisks: disks,
    actionName: 'mount',
  });
  assert.equal(planSigBad.scenario, 'signature_invalid');
  assert.equal(planSigBad.options.some((o) => o.id === 'trust_current'), false);
  assert.equal(planSigBad.defaultOption, 'clean_reinstall_pinned');

  // 10c. End-to-end -CleanReinstall forwarding + REBOOT_REQUIRED persistence + clean_uninstall
  const fx = await createIsolatedFixture({ mountSubst: true });
  try {
    const pinnedBytes = Buffer.alloc(PINNED_AIM_RELEASE.bytes, 0);
    // Stub fetch for pinned URL by mocking acquireAimInstaller response via real installer path?
    // Wait: downloadAndVerifyAimZip verifies real SHA-256 of pinned release; test with latest zip for clean_reinstall_latest
    // and verify pinned path via unit-level check below.
    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const latestUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
    const cryptoMod = await import('node:crypto');
    const { buildStoredZip } = await import('./lib/sidecarFixture.mjs');
    const latestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest') }]);
    const latestSha = cryptoMod.createHash('sha256').update(latestZip).digest('hex');

    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl },
          }),
        };
      }
      if (url === latestUrl) {
        return { ok: true, status: 200, arrayBuffer: async () => latestZip };
      }
      return { ok: false, status: 404 };
    });

    const sigInvalidTrust = {
      status: 'signature_invalid',
      installedVersion: '20260420',
      manifestSha256: 'A'.repeat(64),
      signatureErrors: ['bad aim_ll.exe'],
      changedFiles: [],
    };
    const pinnedUnrecVerified = {
      status: 'verified',
      installedVersion: '20260420',
      trustSource: 'pinned-unrecorded',
      pinnedMatch: true,
      needsHklmSeed: true,
      manifestSha256: 'C'.repeat(64),
      signatureErrors: [],
      changedFiles: [],
    };

    // Verified pinned-unrecorded passes silently without 409 or -RefreshTrustedAimHashes
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: pinnedUnrecVerified },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rAutoSeedPass = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rAutoSeedPass.status, 200, 'Exact pinned unrecorded match must proceed with zero 409 modal');
    assert.equal(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes'), false);
    assert.equal(fx.elevRequests[0].args.includes('-CleanReinstall'), false);
    assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'install with defenderAvailable:false must pass -SetDefenderExclusion 0');

    // Clean re-install latest on Mount forwards -CleanReinstall, -AllowUnpinnedInstaller, banner, and persists pendingPostRebootMount on REBOOT_REQUIRED
    const cfgPath = path.join(fx.handle.dataDir, 'config.json');
    const cfgObj = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgObj.state = 'unmounted';
    cfgObj.ownershipMode = 'managed';
    cfgObj.volume.driveLetter = fx.ramDrive;
    fs.writeFileSync(cfgPath, JSON.stringify(cfgObj, null, 2));

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: sigInvalidTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, label: 'RAMBUILD', registrySource: 'prefixed' }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });

    fx.elevRequests.length = 0;
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));

    const rMountClean = await fx.apiPost('/api/action', {
      action: 'mount',
      aimTrustResolution: 'clean_reinstall_latest',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: true,
      forceDismount: true,
    });
    assert.equal(rMountClean.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall'));
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller'));
    assert.ok(fx.elevRequests[0].args.includes('-ForceDismount'));
    assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'mount with defenderAvailable:false must pass -SetDefenderExclusion 0');
    assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_REINSTALL_WARNING_BANNER));
    assert.equal(rMountClean.json.state.config.state, 'reboot_required');
    assert.ok(rMountClean.json.state.config.pendingPostRebootMount, 'CleanReinstall REBOOT_REQUIRED on Mount must persist pendingPostRebootMount');
    assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'downloads', 'AIMtk.zip')), false);

    // Clean re-install latest on Rebuild
    const cfgReb = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgReb.state = 'active';
    cfgReb.pendingPostRebootMount = null;
    fs.writeFileSync(cfgPath, JSON.stringify(cfgReb, null, 2));

    fx.elevRequests.length = 0;
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));
    const rRebClean = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { label: 'CLEANREB' },
      confirmRebuild: true,
      aimTrustResolution: 'clean_reinstall_latest',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: true,
    });
    assert.equal(rRebClean.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall'));
    assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'rebuild with defenderAvailable:false must pass -SetDefenderExclusion 0');
    assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_REINSTALL_WARNING_BANNER));
    assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'downloads', 'AIMtk.zip')), false);

    // mount with clean_reinstall_latest and allowUnpinnedInstaller: false -> HTTP 400 (while managed disk exists)
    const rCleanReinstNoUnpin = await fx.apiPost('/api/action', {
      action: 'mount',
      aimTrustResolution: 'clean_reinstall_latest',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: false,
    });
    assert.equal(rCleanReinstNoUnpin.status, 400);
    assert.match(rCleanReinstNoUnpin.json.error, /allowUnpinnedInstaller/i);

    // Clean uninstall forwards -CleanReinstall & CLEAN_UNINSTALL_WARNING_BANNER (and handles AIM_PINNED_UNAVAILABLE -> unpinned latest)
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl },
          }),
        };
      }
      if (url === latestUrl) {
        return { ok: true, status: 200, arrayBuffer: async () => latestZip };
      }
      if (url === PINNED_AIM_RELEASE.url) {
        return { ok: false, status: 404 };
      }
      return { ok: false, status: 404 };
    });
    fx.elevRequests.length = 0;
    const rCleanUninst409 = await fx.apiPost('/api/action', {
      action: 'uninstall',
      uninstallDriver: true,
      aimTrustResolution: 'clean_uninstall',
      confirmCleanReinstall: true,
    });
    assert.equal(rCleanUninst409.status, 409);
    assert.equal(rCleanUninst409.json.code, 'AIM_PINNED_UNAVAILABLE');
    assert.equal(rCleanUninst409.json.resolutionPlan?.defaultOption, 'clean_uninstall');
    assert.equal(rCleanUninst409.json.resolutionPlan?.options?.[0]?.allowUnpinned, true);
    assert.equal(fx.elevRequests.length, 0);

    // Retry clean_uninstall with allowUnpinnedInstaller: true -> downloads latest and forwards -CleanReinstall -AllowUnpinnedInstaller
    fx.elevRequests.length = 0;
    const rCleanUninstLatest = await fx.apiPost('/api/action', {
      action: 'uninstall',
      uninstallDriver: true,
      aimTrustResolution: 'clean_uninstall',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: true,
    });
    assert.equal(rCleanUninstLatest.status, 200, `clean_uninstall latest failed: ${JSON.stringify(rCleanUninstLatest.json)}`);
    assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall'));
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller'));
    assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_UNINSTALL_WARNING_BANNER));

    // update-aim pinned 404 -> 409 AIM_PINNED_UNAVAILABLE with defaultOption: 'install_latest' and clean lastError; retry latest -> 200
    fx.elevRequests.length = 0;
    const rUpdPin404 = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'pinned',
    });
    assert.equal(rUpdPin404.status, 409);
    assert.equal(rUpdPin404.json.code, 'AIM_PINNED_UNAVAILABLE');
    assert.equal(rUpdPin404.json.resolutionPlan?.defaultOption, 'install_latest');
    const stAfter409 = await fx.apiPost('/api/state', { cached: true });
    assert.equal(stAfter409.json.state.lastError || null, null, '409 AIM_PINNED_UNAVAILABLE must not pollute lastError');

    const rUpdLatestOk = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'latest',
      allowUnpinnedInstaller: true,
    });
    assert.equal(rUpdLatestOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller'));
    assert.ok(pinnedBytes.length === PINNED_AIM_RELEASE.bytes);
  } finally {
    await fx.cleanup();
  }
});
