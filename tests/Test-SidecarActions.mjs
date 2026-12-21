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
  buildStoredZip,
  createIsolatedFixture,
  getProcessStartFileTimeUtc,
} from './lib/sidecarFixture.mjs';
import { deleteDirectorySafe } from '../sidecars/manager/main.mjs';
import { createActionDispatcher } from '../sidecars/manager/actions/index.mjs';
import { pruneDeadLocks } from '../sidecars/manager/locks.mjs';
import { runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import {
  TRUST_REFRESH_WARNING_BANNER,
  CLEAN_REINSTALL_WARNING_BANNER,
  CLEAN_UNINSTALL_WARNING_BANNER,
} from '../sidecars/manager/elevatedClient.mjs';
import { PINNED_AIM_RELEASE } from '../sidecars/manager/installer.mjs';
import { buildAffectedDisksSummary, buildTrustResolutionPlan, preflightInstalledAimTrust } from '../sidecars/manager/actions/trustPreflight.mjs';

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
      const rRebuild = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { driveLetter: newDrive, sizeGB: 8, label: 'NEWLBL' }, confirmRebuild: true });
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
      volume: { driveLetter: d2, sizeGB: 8, label: 'POSTMOVED' },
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
    const rReb409 = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8, label: 'DRIFTED' }, confirmRebuild: true });
    assert.equal(rReb409.status, 409);
    assert.equal(rReb409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
    assert.equal(fx.elevRequests.length, 0);

    const rRebOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 8, label: 'DRIFTED' },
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
      { action: 'apply-settings', volume: { sizeGB: 8, label: 'SIGBAD' }, confirmRebuild: true, refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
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
      volume: { sizeGB: 8, label: 'CLEANREB' },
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

test('11. Tier A latency, 409 state/seq/activeJob, single-write Defender toggle, batched detach-project, cleanup/disconnect finalization & unnumbered progress', async (t) => {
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
  const fx = await createIsolatedFixture({
    mountSubst: true,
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
    try {
      const nextDef = !rTakeOver.json.state.config.volume.defenderExclusion;
      const rDef = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: nextDef } });
      assert.equal(rDef.status, 200);
      assert.equal(rDef.json.tier, 'security');
      assert.equal(rDef.json.state.activeJob, null);
      assert.equal(configRenameCount, 1, 'Defender toggle with !buildChanged must write config.json exactly once');
    } finally {
      renameMock.mock.restore();
    }

    // 11c. Non-2xx 409 responses carry state with activeJob === null, rolled-back config.state, and bumped seq
    const seqBefore409 = (await fx.apiPost('/api/state', { cached: true })).json.seq;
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
    const myFt = getProcessStartFileTimeUtc(process.pid);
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
    }
    execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${ramRoot}' | Out-Null; foreach ($p in @('${p1}','${p2}')) { $c = Get-ProjectRamContext -Path $p; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${ramRoot}' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${ramRoot}' -JunctionedDirs @('build') -Stack 'CMake' | Out-Null }`,
      ],
      { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true }
    );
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
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(p3, 'build'), path.join(ramRoot, 'builds', 'p3', 'build')], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(p4, 'build'), path.join(ramRoot, 'builds', 'p4', 'build')], { windowsHide: true });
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
    let unitProjects = { schemaVersion: 1, projects: {} };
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
});

test('12. R2 & R4 PowerShell helpers: detect-env.ps1 *.old PFRO filter, probe-migration.ps1 & warmup-vm-memory.ps1', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  try {
    const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
    const toolsDir = path.join(REPO_ROOT, 'tools');

    // 12a. detect-env.ps1 PFRO *.old filter logic (extracted block tested with synthetic PFRO arrays)
    const detectText = fs.readFileSync(path.join(psDir, 'detect-env.ps1'), 'utf8');
    const pfroStart = detectText.indexOf('$rebootPending = $false');
    const pfroEnd = detectText.indexOf('$pinnedAimVersion =');
    assert.ok(pfroStart > 0 && pfroEnd > pfroStart, 'Expected PFRO filter block in detect-env.ps1');
    const pfroBlock = detectText.slice(pfroStart, pfroEnd);
    const testPfroCases = (pfroEntries) => {
      const psCmd = `
        $pfro = @(${pfroEntries.map((s) => `'${s.replace(/'/g, "''")}'`).join(',')})
        ${pfroBlock}
        if ($rebootPending) { 'TRUE' } else { 'FALSE' }
      `;
      return execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psCmd], {
        encoding: 'utf8',
        windowsHide: true,
      }).trim();
    };
    assert.equal(testPfroCases(['*1\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.old', '']), 'FALSE');
    assert.equal(testPfroCases(['\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.old', '\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.exe']), 'TRUE');
    assert.equal(testPfroCases(['\\??\\C:\\Program Files\\AIM Toolkit\\aim_ll.exe', '']), 'TRUE');
    assert.equal(testPfroCases(['\\??\\C:\\Windows\\System32\\drivers\\phdskmnt.sys', '']), 'TRUE');

    // 12b. probe-migration.ps1 real cold-PS run on subst drive
    const ramRoot = `${fx.ramDrive}:\\`;
    fs.mkdirSync(path.join(ramRoot, 'rambuild', 'builds'), { recursive: true });
    fs.mkdirSync(path.join(ramRoot, 'rambuild', 'cache'), { recursive: true });
    fs.mkdirSync(path.join(ramRoot, 'rambuild', 'plugins'), { recursive: true });
    fs.mkdirSync(path.join(ramRoot, 'rambuild', 'temp'), { recursive: true });
    fs.writeFileSync(path.join(ramRoot, 'rambuild', 'temp', 'scratch.tmp'), Buffer.alloc(2048));

    const planEmpty = await runPowerShellJson(
      'probe-migration.ps1',
      {
        currentDriveLetter: fx.ramDrive,
        targetDriveLetter: fx.ramDrive,
        sizeGB: 4,
        dynamic: true,
        blockSizeExp: 17,
        rootSubfolder: 'rambuild',
        tempRelPath: 'rambuild\\temp',
        isDriverUpgrade: false,
        maxStaticSizeGB: 8,
      },
      { psDir, dataDir: fx.handle.dataDir, timeoutMs: 25000 }
    );
    assert.equal(planEmpty.hasUserData, false, 'Empty skeleton dirs + temp files must yield hasUserData: false');
    assert.equal(planEmpty.userDataBytes, 0);
    assert.equal(planEmpty.neededMB, 0);
    assert.equal(planEmpty.inRamEligible, true);
    assert.ok(/^[A-Z]$/.test(planEmpty.tempRamDriveLetter || ''), 'Expected spare tempRamDriveLetter');
    assert.equal(planEmpty.onDisk.eligible, true, `Expected persistent on-disk staging eligible: ${JSON.stringify(planEmpty.onDisk)}`);
    assert.notEqual(
      String(planEmpty.onDisk.stagingDrive || '').toUpperCase(),
      `${fx.ramDrive}:`,
      'Staging drive must never select the RAMDisk drive'
    );

    // Add real user file outside rambuild\temp -> hasUserData: true
    fs.writeFileSync(path.join(ramRoot, 'rambuild', 'builds', 'artifact.bin'), Buffer.alloc(4096));
    const planWithData = await runPowerShellJson(
      'probe-migration.ps1',
      {
        currentDriveLetter: fx.ramDrive,
        targetDriveLetter: fx.ramDrive,
        sizeGB: 4,
        dynamic: true,
        blockSizeExp: 17,
        rootSubfolder: 'rambuild',
        tempRelPath: 'rambuild\\temp',
        isDriverUpgrade: false,
        maxStaticSizeGB: 8,
      },
      { psDir, dataDir: fx.handle.dataDir, timeoutMs: 25000 }
    );
    assert.equal(planWithData.hasUserData, true);
    assert.equal(planWithData.userDataBytes, 4096);
    assert.equal(planWithData.neededMB, 513);

    const planUpgrade = await runPowerShellJson(
      'probe-migration.ps1',
      {
        currentDriveLetter: fx.ramDrive,
        targetDriveLetter: fx.ramDrive,
        sizeGB: 4,
        dynamic: true,
        blockSizeExp: 17,
        rootSubfolder: 'rambuild',
        tempRelPath: 'rambuild\\temp',
        isDriverUpgrade: true,
        maxStaticSizeGB: 8,
      },
      { psDir, dataDir: fx.handle.dataDir, timeoutMs: 25000 }
    );
    assert.equal(planUpgrade.inRamEligible, false, 'Driver upgrade must disallow TempRamDisk');

    // 12c. warmup-vm-memory.ps1 real cold-PS run (verifies CrbCore.ps1 dot-sourced before CrbVmWarmup.ps1)
    const warmupRes = await runPowerShellJson(
      'warmup-vm-memory.ps1',
      { toolsDir, neededMB: 0 },
      { psDir, dataDir: fx.handle.dataDir, timeoutMs: 25000 }
    );
    assert.equal(warmupRes.ok, true);
    assert.equal(typeof warmupRes.finalFreeCommitMB, 'number');
    assert.equal(warmupRes.hotAddedMB, 0);
  } finally {
    await fx.cleanup();
  }
});

test('13. R3 Tier 2 SetVolumeLabel & direct 1-copy MoveDriveLetter (warmup stall, MIGRATION_CONFIRM_REQUIRED, REBOOT_REQUIRED & subfolder)', async () => {
  const verifiedTrust = {
    status: 'verified',
    installedVersion: '20260420',
    recordedVersion: '20260420',
    manifestSha256: 'A'.repeat(64),
    recordedManifestSha256: 'A'.repeat(64),
    signatureErrors: [],
    changedFiles: [],
  };

  let mockPlan = {
    userDataBytes: 1024,
    hasUserData: true,
    neededMB: 513,
    directMoveNeededMB: 513,
    estimatedWriteMB: 1,
    freeCommitMB: 8192,
    totalPhysMB: 8192,
    vmDynamicMemoryEnabled: false,
    maxMemoryMB: 0,
    potentialHeadroomMB: 8192,
    tempRamDriveLetter: 'Z',
    fitsInNewSize: true,
    inRamEligible: true,
    inRamReason: '',
    needsVmWarmup: false,
    directMoveEligible: true,
    onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
  };
  let mockWarmup = { ok: true, finalFreeCommitMB: 8192, hotAddedMB: 0, reason: '' };
  let warmupCalls = 0;

  const fx = await createIsolatedFixture({
    mountSubst: true,
    probeMigration: async () => mockPlan,
    warmupVmMemory: async () => {
      warmupCalls++;
      return mockWarmup;
    },
  });

  let newDrive = null;
  let newSubst = false;
  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' }],
      defenderAvailable: true,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });

    const projDir = path.join(fx.workRoot, 'R3MoveProj');
    fs.mkdirSync(projDir, { recursive: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    const projKey = execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output $c.ProjectKey`,
      ],
      { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true }
    ).trim();

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, generateManualReadme: true },
      })
    );

    // 13a. SetVolumeLabel without confirmRebuild, plus Defender toggle
    fx.elevRequests.length = 0;
    fx.explorerRefreshes.length = 0;
    const rLbl = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { label: 'TIER2_LBL', defenderExclusion: true },
    });
    assert.equal(rLbl.status, 200);
    assert.equal(rLbl.json.tier, 'in-place');
    assert.equal(rLbl.json.state.config.volume.label, 'TIER2_LBL');
    assert.equal(rLbl.json.state.config.volume.defenderExclusion, true);
    assert.equal(fx.elevRequests.length, 2, 'Expected SetVolumeLabel + SetDefenderExclusion');
    assert.equal(fx.elevRequests[0].args[1], 'SetVolumeLabel');
    assert.equal(fx.elevRequests[1].args[1], 'SetDefenderExclusion');
    assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: fx.ramDrive, oldDriveLetter: null }]);

    // 13b. MoveDriveLetter: MIGRATION_CONFIRM_REQUIRED (409) when headroom insufficient BEFORE UAC
    newDrive = await withSubstAllocationLock(async () => getFreeDriveLetters([fx.ramDrive])[0]);
    fx.elevRequests.length = 0;
    mockPlan = { ...mockPlan, potentialHeadroomMB: 256, directMoveNeededMB: 513, neededMB: 513 };
    const rLowHeadroom = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: newDrive },
    });
    assert.equal(rLowHeadroom.status, 409);
    assert.equal(rLowHeadroom.json.code, 'MIGRATION_CONFIRM_REQUIRED');
    assert.ok(rLowHeadroom.json.migrationPlan);
    assert.equal(fx.elevRequests.length, 0, 'Insufficient headroom must abort before UAC');

    // 13c. MoveDriveLetter: VM_WARMUP_STALLED (409) when Hyper-V warmup stalls BEFORE UAC
    mockPlan = {
      ...mockPlan,
      vmDynamicMemoryEnabled: true,
      freeCommitMB: 200,
      potentialHeadroomMB: 4096,
      neededMB: 1024,
      directMoveNeededMB: 1024,
    };
    mockWarmup = { ok: false, finalFreeCommitMB: 400, hotAddedMB: 200, reason: 'Host ballooning stalled' };
    warmupCalls = 0;
    const rStall = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: newDrive },
    });
    assert.equal(rStall.status, 409);
    assert.equal(rStall.json.code, 'VM_WARMUP_STALLED');
    assert.equal(rStall.json.migrationPlan.freeCommitMB, 400);
    assert.equal(warmupCalls, 1);
    assert.equal(fx.elevRequests.length, 0, 'VM warmup stall must abort before UAC');
    assert.equal(rStall.json.state.config.state, 'active');

    // 13d. MoveDriveLetter: REBOOT_REQUIRED persists previousDriveLetter
    mockPlan = { ...mockPlan, vmDynamicMemoryEnabled: false, freeCommitMB: 8192, potentialHeadroomMB: 8192 };
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));
    const rMoveReb = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: newDrive },
    });
    assert.equal(rMoveReb.status, 200);
    assert.equal(rMoveReb.json.rebootRequired, true);
    assert.equal(rMoveReb.json.state.config.state, 'reboot_required');
    assert.equal(rMoveReb.json.state.config.pendingPostRebootMount.previousDriveLetter, fx.ramDrive);

    // 13e. MoveDriveLetter direct 1-copy success + subfolderChanged + junction relink
    const cfgActive = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgActive.state = 'active';
    cfgActive.pendingPostRebootMount = null;
    cfgActive.volume.driveLetter = fx.ramDrive;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgActive));

    const newBacking = path.join(fx.root, 'r3NewBacking');
    fs.mkdirSync(newBacking, { recursive: true });
    fx.elevRequests.length = 0;
    fx.explorerRefreshes.length = 0;
    fx.setElevHandler(async () => {
      // Simulate MoveDriveLetter copying builds\ from old drive to new drive
      fs.cpSync(path.join(`${fx.ramDrive}:\\`, 'builds'), path.join(newBacking, 'builds'), { recursive: true });
      await withSubstAllocationLock(async () => {
        createSubst(newDrive, newBacking);
        newSubst = true;
      });
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${newDrive}: OLD_DRIVE=${fx.ramDrive}:\n` } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    const rMoveOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: newDrive },
      build: { rootSubfolder: 'subnew' },
    });
    assert.equal(rMoveOk.status, 200);
    assert.equal(rMoveOk.json.tier, 'in-place');
    assert.equal(fx.elevRequests[0].args[1], 'MoveDriveLetter');
    assert.equal(rMoveOk.json.state.config.volume.driveLetter, newDrive);
    assert.equal(rMoveOk.json.state.config.build.rootSubfolder, 'subnew');
    assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: newDrive, oldDriveLetter: fx.ramDrive }]);

    const relinked = execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
      ],
      { encoding: 'utf8', windowsHide: true }
    ).trim();
    assert.equal(relinked.toLowerCase(), path.join(`${newDrive}:\\`, 'subnew', 'builds', projKey, '.pio').toLowerCase());

    // 13f. Drive-letter move with confirmRebuild=true, migrationMode='in-ram', preserveData=true, forceDismount=true
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));

    mockPlan = { ...mockPlan, directMoveEligible: true, inRamEligible: true, vmDynamicMemoryEnabled: false, freeCommitMB: 8192, potentialHeadroomMB: 8192 };
    fx.elevRequests.length = 0;
    const rMoveInRamDirect = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: fx.ramDrive },
      confirmRebuild: true,
      migrationMode: 'in-ram',
      preserveData: true,
      forceDismount: true,
    });
    assert.equal(rMoveInRamDirect.status, 200);
    assert.equal(fx.elevRequests[0].args[1], 'MoveDriveLetter');
    assert.ok(fx.elevRequests[0].args.includes('-ForceDismount'));

    mockPlan = { ...mockPlan, directMoveEligible: false, inRamEligible: true };
    fx.elevRequests.length = 0;
    const rMoveInRamFallback = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { driveLetter: newDrive },
      confirmRebuild: true,
      migrationMode: 'in-ram',
      preserveData: true,
      forceDismount: true,
    });
    assert.equal(rMoveInRamFallback.status, 200);
    const fbArgs = fx.elevRequests[0].args;
    assert.equal(fbArgs[fbArgs.indexOf('-Action') + 1], 'Rebuild');
    assert.equal(fbArgs[fbArgs.indexOf('-MigrationMode') + 1], 'TempRamDisk');
    assert.ok(fbArgs.includes('-ForceDismount'));
  } finally {
    if (newSubst && newDrive) removeSubst(newDrive);
    await fx.cleanup();
  }
});

test('14. R4 POST /api/migration-plan non-blocking & Rebuild migrationMode + VM warmup', async () => {
  const verifiedTrust = {
    status: 'verified',
    installedVersion: '20260420',
    recordedVersion: '20260420',
    manifestSha256: 'A'.repeat(64),
    recordedManifestSha256: 'A'.repeat(64),
    signatureErrors: [],
    changedFiles: [],
  };

  let mockPlan = {
    userDataBytes: 2048,
    hasUserData: true,
    neededMB: 1024,
    directMoveNeededMB: 1024,
    estimatedWriteMB: 1,
    freeCommitMB: 500,
    totalPhysMB: 4096,
    vmDynamicMemoryEnabled: true,
    maxMemoryMB: 8192,
    potentialHeadroomMB: 4000,
    tempRamDriveLetter: 'Z',
    fitsInNewSize: true,
    inRamEligible: true,
    inRamReason: '',
    needsVmWarmup: true,
    directMoveEligible: true,
    onDisk: { eligible: true, stagingBase: 'C:\\AuthStage', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
  };
  let mockWarmup = { ok: true, finalFreeCommitMB: 1500, hotAddedMB: 1000, reason: '' };
  let releaseSlowAction;
  let enteredSlowAction;
  const slowActionGate = new Promise((r) => { releaseSlowAction = r; });
  const enteredSlowActionP = new Promise((r) => { enteredSlowAction = r; });

  const fx = await createIsolatedFixture({
    mountSubst: true,
    probeMigration: async () => mockPlan,
    warmupVmMemory: async () => mockWarmup,
  });

  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' }],
      defenderAvailable: true,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });

    // /api/migration-plan succeeds without mutating config.json and does not block on actionInFlight
    const rPlan1 = await fx.apiPost('/api/migration-plan', { sizeGB: 8, dynamic: true });
    assert.equal(rPlan1.status, 200);
    assert.equal(rPlan1.json.plan.tempRamDriveLetter, 'Z');
    assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'config.json')), false, '/api/migration-plan must not create config.json');
    assert.equal((await fx.apiPost('/api/migration-plan', { sizeGB: 0 })).status, 400);
    assert.equal((await fx.apiPost('/api/migration-plan', { targetDriveLetter: 'C' })).status, 400);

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

    fx.setElevHandler(async () => {
      enteredSlowAction();
      await slowActionGate;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    const slowDefP = fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
    await enteredSlowActionP;
    const rPlanDuringAction = await fx.apiPost('/api/migration-plan', { sizeGB: 8 });
    assert.equal(rPlanDuringAction.status, 200, '/api/migration-plan must not block on actionInFlight');
    releaseSlowAction();
    await slowDefP;

    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));

    // Warmup stall on Rebuild aborts with 409 VM_WARMUP_STALLED before UAC
    fx.elevRequests.length = 0;
    mockWarmup = { ok: false, finalFreeCommitMB: 700, hotAddedMB: 200, reason: 'Balloon stalled' };
    const rStallReb = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 8 },
      confirmRebuild: true,
      migrationMode: 'in-ram',
      preserveData: true,
    });
    assert.equal(rStallReb.status, 409);
    assert.equal(rStallReb.json.code, 'VM_WARMUP_STALLED');
    assert.equal(fx.elevRequests.length, 0);

    // Warmup succeeds -> TempRamDisk passed to Rebuild
    mockWarmup = { ok: true, finalFreeCommitMB: 1500, hotAddedMB: 1000, reason: '' };
    const rInRamOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 8 },
      confirmRebuild: true,
      migrationMode: 'in-ram',
      preserveData: true,
    });
    assert.equal(rInRamOk.status, 200);
    const args1 = fx.elevRequests.at(-1).args;
    assert.equal(args1[args1.indexOf('-MigrationMode') + 1], 'TempRamDisk');

    // On-disk staging passes -MigrationMode OnDisk -StagingDir
    const rOnDiskOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 10 },
      confirmRebuild: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rOnDiskOk.status, 200);
    const args2 = fx.elevRequests.at(-1).args;
    assert.equal(args2[args2.indexOf('-MigrationMode') + 1], 'OnDisk');
    assert.equal(args2[args2.indexOf('-StagingDir') + 1], 'C:\\AuthStage');
  } finally {
    await fx.cleanup();
  }
});

test('15. R5 update-aim on active managed (0 vs >0 other AIM disks, zero-reboot vs REBOOT_REQUIRED) & adopted', async () => {
  const fx = await createIsolatedFixture({
    mountSubst: true,
    inspectAimCab: async () => ({ version: '20260420' }),
    probeMigration: async () => ({
      userDataBytes: 4096,
      hasUserData: true,
      neededMB: 513,
      directMoveNeededMB: 513,
      estimatedWriteMB: 1,
      freeCommitMB: 8192,
      totalPhysMB: 8192,
      vmDynamicMemoryEnabled: false,
      maxMemoryMB: 0,
      potentialHeadroomMB: 8192,
      tempRamDriveLetter: null,
      fitsInNewSize: true,
      inRamEligible: false,
      inRamReason: 'Driver upgrade',
      needsVmWarmup: false,
      directMoveEligible: false,
      onDisk: { eligible: true, stagingBase: 'C:\\R5Stage', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
    }),
  });

  try {
    const localPkg = path.join(fx.root, 'aim_r5.zip');
    fs.writeFileSync(localPkg, buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-r5') }]));

    const projDir = path.join(fx.workRoot, 'R5Proj');
    fs.mkdirSync(projDir, { recursive: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    execFileSync(
      'powershell.exe',
      [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null`,
      ],
      { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true }
    );

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', aimVersion: '20250101' },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, generateManualReadme: true },
      })
    );

    // 15a. 0 other AIM disks + on-disk staging -> Rebuild, zero reboot -> active
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });
    fx.elevRequests.length = 0;
    const rZeroOther = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rZeroOther.status, 200);
    assert.equal(rZeroOther.json.rebootRequired, false);
    assert.equal(rZeroOther.json.state.config.state, 'active');
    const zArgs = fx.elevRequests[0].args;
    assert.equal(zArgs[zArgs.indexOf('-Action') + 1], 'Rebuild');
    assert.equal(zArgs[zArgs.indexOf('-MigrationMode') + 1], 'OnDisk');
    assert.equal(zArgs[zArgs.indexOf('-StagingDir') + 1], 'C:\\R5Stage');
    assert.equal(zArgs.includes('-DismountOtherAimDisks'), false);

    // 15b. 0 other AIM disks + REBOOT_REQUIRED -> state: 'reboot_required' + pendingPostRebootMount
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
      ],
    }));
    const rRebUpd = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rRebUpd.status, 200);
    assert.equal(rRebUpd.json.rebootRequired, true);
    assert.equal(rRebUpd.json.state.config.state, 'reboot_required');
    assert.equal(rRebUpd.json.state.config.pendingPostRebootMount.driveLetter, fx.ramDrive);

    // Restore active & test > 0 other AIM disks
    const cfgRest = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgRest.state = 'active';
    cfgRest.pendingPostRebootMount = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }, { driveLetter: 'T', mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });

    // 15c. > 0 other AIM disks with dismountOtherAimDisks: false -> Install -UpdateOnly (in-place)
    fx.elevRequests.length = 0;
    const rMultiKeep = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      dismountOtherAimDisks: false,
    });
    assert.equal(rMultiKeep.status, 200);
    assert.equal(fx.elevRequests[0].args[1], 'Install');
    assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly'));
    assert.equal(rMultiKeep.json.state.config.state, 'reboot_required');
    assert.equal(rMultiKeep.json.state.config.pendingPostRebootMount, null);

    // 15d. > 0 other AIM disks with dismountOtherAimDisks: true -> Rebuild -DismountOtherAimDisks
    cfgRest.state = 'active';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));
    fx.elevRequests.length = 0;
    const rMultiDismount = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      dismountOtherAimDisks: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rMultiDismount.status, 200);
    const mdArgs = fx.elevRequests[0].args;
    assert.equal(mdArgs[mdArgs.indexOf('-Action') + 1], 'Rebuild');
    assert.ok(mdArgs.includes('-DismountOtherAimDisks'));
    assert.equal(mdArgs[mdArgs.indexOf('-MigrationMode') + 1], 'OnDisk');
    assert.equal(rMultiDismount.json.state.config.state, 'active');

    // 15e. Adopted disk -> always Install -UpdateOnly (never dismounts)
    cfgRest.ownershipMode = 'adopted';
    cfgRest.state = 'active';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
    fx.elevRequests.length = 0;
    const rAdopted = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      dismountOtherAimDisks: true,
    });
    assert.equal(rAdopted.status, 200);
    assert.equal(fx.elevRequests[0].args[1], 'Install');
    assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly'));

    // 15f. Active-managed update-aim with pinned 404 -> 409 AIM_PINNED_UNAVAILABLE (install_latest) -> retry latest & clean_reinstall_latest (no infinite loop)
    cfgRest.ownershipMode = 'managed';
    cfgRest.state = 'active';
    cfgRest.pendingPostRebootMount = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });

    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const latestUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
    const cryptoMod = await import('node:crypto');
    const latestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest-r5') }]);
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

    fx.elevRequests.length = 0;
    const rPin404 = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'pinned',
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rPin404.status, 409);
    assert.equal(rPin404.json.code, 'AIM_PINNED_UNAVAILABLE');
    assert.equal(rPin404.json.resolutionPlan?.defaultOption, 'install_latest');
    assert.equal(fx.elevRequests.length, 0);

    const rRetryLatest = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'latest',
      allowUnpinnedInstaller: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rRetryLatest.status, 200);
    assert.equal(fx.elevRequests.length, 1);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller'));
    assert.equal(fx.elevRequests[0].args.includes('-CleanReinstall'), false);

    const rRetryCleanLatest = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimTrustResolution: 'clean_reinstall_latest',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: true,
      migrationMode: 'on-disk',
      preserveData: true,
    });
    assert.equal(rRetryCleanLatest.status, 200);
    assert.equal(fx.elevRequests.length, 2);
    assert.ok(fx.elevRequests[1].args.includes('-CleanReinstall'));
    assert.ok(fx.elevRequests[1].args.includes('-AllowUnpinnedInstaller'));
  } finally {
    await fx.cleanup();
  }
});

test('16. R6 POST /api/browse-aim-installer serialization (409 busy), cancel/select & independence from actionInFlight', async () => {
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
});
