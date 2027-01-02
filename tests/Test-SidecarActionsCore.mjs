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
  buildStoredZip,
  createIsolatedFixture,
  readJunctionTarget,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
  makeRelocateElevHandler,
} from './lib/sidecarFixture.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import { runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import { createProvisionerCatalog } from '../sidecars/manager/provisionerCatalog.mjs';
import { createInstaller } from '../sidecars/manager/installer.mjs';
import { createElevatedClient } from '../sidecars/manager/elevatedClient.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

registerOrderedTests(test, [
  {
    name: '2. 3-tier settings smart diff, High-IL ApplyInPlaceSettings rootSubfolder, rebuild tier & pendingPostRebootMount',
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
            build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024 },
          })
        );

        // Instant tier
        const rInst = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1536 } });
        assert.equal(rInst.status, 200);
        assert.equal(rInst.json.tier, 'instant');
        assert.equal(fx.elevRequests.length, 0);
        assert.match(fs.readFileSync(path.join(`${fx.ramDrive}:\\`, 'cache', 'ccache', 'ccache.conf'), 'utf8'), /max_size = 1536Mi/);

        // High-IL ApplyInPlaceSettings rootSubfolder migration without plugins\ then with plugins\
        fx.setElevHandler(makeRelocateElevHandler(fx.ramDrive));
        deleteDirectorySafe(path.join(`${fx.ramDrive}:\\`, 'plugins'));
        const rSub1 = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb' } });
        assert.equal(rSub1.status, 200);
        assert.equal(rSub1.json.tier, 'in-place');
        assert.equal(fx.elevRequests.at(-1).args[1], 'ApplyInPlaceSettings');
        assert.equal(fx.elevRequests.at(-1).args[fx.elevRequests.at(-1).args.indexOf('-TempRelPath') + 1], 'temp');
        assert.equal(fx.elevRequests.at(-1).args[fx.elevRequests.at(-1).args.indexOf('-NewTempRelPath') + 1], 'crb\\temp');
        assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'builds', projKeyHash)));

        fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug'), { recursive: true });
        fs.writeFileSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug', 'd.txt'), 'ok');
        assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb2' } })).status, 200);
        assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb2', 'plugins', 'demo-plug', 'd.txt')));

        const getPioTarget = () => readJunctionTarget(path.join(projDir, '.pio'));
        assert.equal(getPioTarget().toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'crb2', 'builds', projKeyHash, '.pio').toLowerCase());

        // Security tier & combined ApplyInPlaceSettings (1 UAC prompt for subfolder + defender + label)
        const rSec = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
        assert.equal(rSec.json.tier, 'security');
        assert.equal(fx.elevRequests.at(-1).args[1], 'ApplyInPlaceSettings');
        assert.equal(fx.elevRequests.at(-1).args[fx.elevRequests.at(-1).args.indexOf('-SetDefenderExclusion') + 1], '1');

        const elevBefore = fx.elevRequests.length;
        const rCombo = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          build: { rootSubfolder: 'crb3' },
          volume: { defenderExclusion: false, label: 'COMBO_LBL' },
        });
        assert.equal(rCombo.status, 200);
        assert.equal(rCombo.json.tier, 'in-place');
        assert.equal(fx.elevRequests.length, elevBefore + 1, 'Combined label + subfolder + defender must invoke 1 UAC prompt');
        const comboArgs = fx.elevRequests.at(-1).args;
        assert.equal(comboArgs[1], 'ApplyInPlaceSettings');
        assert.equal(comboArgs[comboArgs.indexOf('-Label') + 1], 'COMBO_LBL');
        assert.equal(comboArgs[comboArgs.indexOf('-TempRelPath') + 1], 'crb2\\temp');
        assert.equal(comboArgs[comboArgs.indexOf('-NewTempRelPath') + 1], 'crb3\\temp');
        assert.equal(comboArgs[comboArgs.indexOf('-SetDefenderExclusion') + 1], '0');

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
        assert.equal(savedPost.pendingPostRebootMount.previousRootSubfolder, '');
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
    name: '3. Lifecycle recovery, -TempRelPath forwarding on Install/Mount, elevated-exec codes & managed unmount ordering (UAC 1223 preserves junctions)',
    fn: async () => {
      const fx = await createIsolatedFixture({
        runPsProjectJunctionHelper: nodeProjectJunctionHelper,
      });
      try {
        // Install with rootSubfolder forwards -TempRelPath; REBOOT_REQUIRED -> recheck -> active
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
        const rReb = await fx.apiPost('/api/action', {
          action: 'install',
          driveLetter: fx.ramDrive,
          rootSubfolder: 'work/crb',
          installCcache: false,
        });
        assert.equal(rReb.json.state.config.state, 'reboot_required');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-TempRelPath') + 1], 'work\\crb\\temp', 'Install must forward -TempRelPath');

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

        // unmounted -> Mount forwards -TempRelPath
        const cfgForMntPath = path.join(fx.handle.dataDir, 'config.json');
        const cfgForMnt = JSON.parse(fs.readFileSync(cfgForMntPath, 'utf8'));
        cfgForMnt.state = 'unmounted';
        fs.writeFileSync(cfgForMntPath, JSON.stringify(cfgForMnt, null, 2));
        fx.elevRequests.length = 0;
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20250101', rebootPending: false },
          aimDisks: [],
          defenderAvailable: false,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });
        const rMnt = await fx.apiPost('/api/action', { action: 'mount' });
        assert.equal(rMnt.status, 200);
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-TempRelPath') + 1], 'work\\crb\\temp', 'Mount must forward -TempRelPath');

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
        const otherDrive = ['S', 'T', 'U', 'V', 'W', 'Y', 'Z'].find((d) => d !== fx.ramDrive);
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20250101', rebootPending: false },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }, { driveLetter: otherDrive, mounted: false }],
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
    name: '4. Mocked real-volume-root EPERM regression test for adopt & ApplyInPlaceSettings rootSubfolder',
    fn: async (t) => {
      const fx = await createIsolatedFixture();
      try {
        fx.setElevHandler(makeRelocateElevHandler(fx.ramDrive));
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
    name: '6. Wave 2 High-IL rootSubfolder orchestration: zero non-elevated onBeforeLayout moves, overlap 400 & Tier 1/2a/2b/3 args',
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

        // 6a. Self-nesting / overlap guard -> 400 before UAC
        const rSelfNest = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub1\\builds\\nested' } });
        assert.equal(rSelfNest.status, 400);
        assert.equal(fx.elevRequests.length, 0);

        // 6b. High-IL failure preserves config.build.rootSubfolder and clears pendingJob without non-elevated folder moves
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [{ event: 'done', data: { outcome: 'FAILED', exitCode: 1, message: 'Relocate failed at High IL' } }],
        }));
        const volumeRenameCalls = [];
        const origRenameSync = fs.renameSync.bind(fs);
        const renameMock = t.mock.method(fs, 'renameSync', (oldP, newP) => {
          const oldStr = String(oldP);
          if (oldStr.toLowerCase().startsWith(`${fx.ramDrive.toLowerCase()}:\\`)) {
            try {
              if (fs.lstatSync(oldP).isDirectory()) {
                volumeRenameCalls.push({ oldP: oldStr, newP: String(newP) });
              }
            } catch {}
          }
          return origRenameSync(oldP, newP);
        });
        try {
          const rFail = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub_fail' } });
          assert.equal(rFail.status, 500);
          assert.equal(volumeRenameCalls.length, 0, 'settings.mjs must perform ZERO non-elevated fs.renameSync moves on volume directories');
          const cfgAfterFail = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
          assert.equal(cfgAfterFail.build.rootSubfolder, 'sub1');
          assert.equal(cfgAfterFail.pendingJob, null);

          // 6c. Tier 1/2a 1-UAC ApplyInPlaceSettings single & combined subset orchestration (with multi-segment work\crb)
          fx.setElevHandler(async () => ({
            httpStatus: 200,
            events: [
              { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
              { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
            ],
          }));
          fx.elevRequests.length = 0;

          // Label-only
          const rLblOnly = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'LBLONLY' } });
          assert.equal(rLblOnly.status, 200);
          assert.equal(rLblOnly.json.tier, 'in-place');
          assert.equal(fx.elevRequests.length, 1);
          assert.equal(fx.elevRequests[0].args[1], 'ApplyInPlaceSettings');
          assert.equal(fx.elevRequests[0].args.includes('-TempRelPath'), false);
          assert.equal(fx.elevRequests[0].args.includes('-SetDefenderExclusion'), false);

          // Defender-only
          const rDefOnly = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
          assert.equal(rDefOnly.status, 200);
          assert.equal(rDefOnly.json.tier, 'security');
          assert.equal(fx.elevRequests.length, 2);
          assert.equal(fx.elevRequests[1].args[1], 'ApplyInPlaceSettings');
          assert.equal(fx.elevRequests[1].args.includes('-Label'), false);
          assert.equal(fx.elevRequests[1].args.includes('-TempRelPath'), false);

          // Combined multi-segment rootSubfolder + label + defender in 1 UAC prompt (with zero non-elevated volume renames!)
          const rCombined = await fx.apiPost('/api/action', {
            action: 'apply-settings',
            volume: { label: 'MULTI_SEG', defenderExclusion: false },
            build: { rootSubfolder: 'work/crb' },
          });
          assert.equal(rCombined.status, 200);
          assert.equal(rCombined.json.tier, 'in-place');
          assert.equal(fx.elevRequests.length, 3, 'Combined label + subfolder + defender must use exactly 1 UAC request');
          const cArgs = fx.elevRequests[2].args;
          assert.equal(cArgs[1], 'ApplyInPlaceSettings');
          assert.equal(cArgs[cArgs.indexOf('-DriveLetter') + 1], fx.ramDrive);
          assert.equal(cArgs[cArgs.indexOf('-UserSid') + 1], 'S-1-5-21-1000-2000-3000');
          assert.equal(cArgs[cArgs.indexOf('-Label') + 1], 'MULTI_SEG');
          assert.equal(cArgs[cArgs.indexOf('-TempRelPath') + 1], 'sub1\\temp');
          assert.equal(cArgs[cArgs.indexOf('-NewTempRelPath') + 1], 'work\\crb\\temp');
          assert.equal(cArgs[cArgs.indexOf('-SetDefenderExclusion') + 1], '0');
          assert.equal(volumeRenameCalls.length, 0, 'settings.mjs must never rename volume dirs during ApplyInPlaceSettings');

          // 6d. Tier 3 Rebuild forwards -TempRelPath & -NewTempRelPath with zero non-elevated volume renames
          const rRebSub = await fx.apiPost('/api/action', {
            action: 'apply-settings',
            volume: { sizeGB: 8 },
            build: { rootSubfolder: 'work/crb2' },
            confirmRebuild: true,
          });
          assert.equal(rRebSub.status, 200);
          assert.equal(fx.elevRequests.length, 4);
          const rebArgs = fx.elevRequests[3].args;
          assert.equal(rebArgs[rebArgs.indexOf('-Action') + 1], 'Rebuild');
          assert.equal(rebArgs[rebArgs.indexOf('-TempRelPath') + 1], 'work\\crb\\temp');
          assert.equal(rebArgs[rebArgs.indexOf('-NewTempRelPath') + 1], 'work\\crb2\\temp');
          assert.equal(volumeRenameCalls.length, 0, 'settings.mjs must never rename volume dirs during Rebuild');
        } finally {
          renameMock.mock.restore();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '7. Backend activeUiJob tracking for Unmount and ApplyInPlaceSettings',
    fn: async () => {
      const fxJob = await createIsolatedFixture({ mountSubst: false });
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
        assert.equal(defJob?.action, 'ApplyInPlaceSettings');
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
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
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
        assert.equal(savedCfg.pendingPostRebootMount.previousRootSubfolder, '');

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
      const fxTeardown = await createIsolatedFixture({ mountSubst: false });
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
    name: '18. Item 10 invokeElevatedProvisioner fail-fast on protocol_unsupported & Item 6/7 minFreePct forwarding to probeMigration',
    fn: async () => {
      let capturedProbeMinFreePct = null;
      const fx = await createIsolatedFixture({
        mountSubst: false,
        probeMigration: async (args) => {
          capturedProbeMinFreePct = args?.minFreePct;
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
            tempRamDriveLetter: 'Z',
            fitsInNewSize: true,
            inRamEligible: true,
            inRamReason: '',
            needsVmWarmup: false,
            directMoveEligible: true,
            onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 0, reason: '' },
          };
        },
      });
      try {
        // Verify /api/migration-plan forwards config default lowSpaceWarnPct and explicit minFreePct
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 14 },
          })
        );
        const rPlanDef = await fx.apiPost('/api/migration-plan', { sizeGB: 8 });
        assert.equal(rPlanDef.status, 200);
        assert.equal(capturedProbeMinFreePct, 14, '/api/migration-plan must forward config lowSpaceWarnPct when minFreePct is omitted');

        const rPlanExp = await fx.apiPost('/api/migration-plan', { sizeGB: 8, minFreePct: 18 });
        assert.equal(rPlanExp.status, 200);
        assert.equal(capturedProbeMinFreePct, 18, '/api/migration-plan must forward explicit minFreePct');

        // Swap EE runtime.json to v1, v3, invalid -> direct invokeElevatedProvisioner fails fast before fetchFn
        const rtPath = path.join(fx.elevatedDataDir, 'runtime.json');
        const baseRt = JSON.parse(fs.readFileSync(rtPath, 'utf8'));
        let fetchCalls = 0;
        const elevCli = createElevatedClient({
          dataDir: fx.handle.dataDir,
          elevatedDataDir: fx.elevatedDataDir,
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          fetchFn: async () => {
            fetchCalls++;
            throw new Error('fetchFn must not be called when protocol is unsupported');
          },
          configStore: {
            readConfigSync: () => JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8')),
          },
          scanner: { getCachedSystemProbe: () => null },
          getActiveUiJob: () => null,
          setJobProgress: () => {},
          clearActiveUiJob: () => true,
          bumpSeq: () => 1,
          isClosed: () => false,
          userSid: 'S-1-5-21-1000-2000-3000',
          skipExplorerRefresh: true,
        });

        for (const [proto, expectedDet] of [[1, 1], [3, 3], ['bad', null]]) {
          fs.writeFileSync(rtPath, JSON.stringify({ ...baseRt, protocolVersion: proto }));
          await assert.rejects(
            () =>
              elevCli.invokeElevatedProvisioner('Test fail-fast', ['-Action', 'Install'], { actionName: 'Install' }),
            (err) => {
              assert.equal(err.exitCode, 1203);
              assert.equal(err.code, 'ELEVATED_PROTOCOL_UNSUPPORTED');
              assert.equal(err.detectedProtocolVersion, expectedDet);
              assert.equal(err.requiredProtocolVersion, 2);
              return true;
            }
          );
          assert.equal(fetchCalls, 0);
        }

        // Instant (zero-UAC) settings succeed under protocol_unsupported while elevated label change fails fast
        fs.writeFileSync(rtPath, JSON.stringify({ ...baseRt, protocolVersion: 1 }));
        const rInstant = await fx.apiPost('/api/action', { action: 'apply-settings', build: { lowSpaceWarnPct: 12 } });
        assert.equal(rInstant.status, 200);
        assert.equal(rInstant.json.state.config.build.lowSpaceWarnPct, 12);

        fx.elevRequests.length = 0;
        const rElevBlocked = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'BLOCKED' } });
        assert.ok(rElevBlocked.status >= 400);
        assert.equal(fx.elevRequests.length, 0);
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '19. Wave 2: all action finalizers (adopt, settings, install, helpers, uninstall) pass allowNetwork: false',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const netCalls = [];
        const unitRoot = path.join(fx.root, 'unitFinalizerNet');
        const unitData = path.join(unitRoot, 'data');
        fs.mkdirSync(unitData, { recursive: true });
        let uCfg = {
          schemaVersion: 1,
          state: 'dormant',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: null, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false, aimVersion: '20260420' },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };
        const uConfigStore = {
          readConfigSync: () => JSON.parse(JSON.stringify(uCfg)),
          readProjectsSync: () => ({ schemaVersion: 1, projects: {} }),
          updateConfigAtomic: async (fn) => {
            const next = await fn(JSON.parse(JSON.stringify(uCfg)));
            if (next) uCfg = next;
            return uCfg;
          },
          removeProjectsKeysSafe: async () => {},
        };
        const currentProbe = {
          aimToolkit: {
            installed: true,
            version: '20260420',
            rebootPending: false,
            trust: { status: 'verified', installedVersion: '20260420', recordedVersion: '20260420', manifestSha256: 'A'.repeat(64), recordedManifestSha256: 'A'.repeat(64), signatureErrors: [], changedFiles: [] },
          },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
          defenderAvailable: true,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        };
        const { createActionDispatcher } = await import('../sidecars/manager/actions/index.mjs');
        const netDispatcher = createActionDispatcher({
          dataDir: unitData,
          downloadsDir: path.join(unitRoot, 'downloads'),
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          configStore: uConfigStore,
          scanner: {
            getCachedSystemProbe: () => currentProbe,
            detectSystemEnvironment: async () => currentProbe,
            detectCcacheInfo: async () => ({ installed: false, path: null }),
            discoverAndScanRamDisk: async () => ({ scan: { builds: [] } }),
            runAdoptionDiscovery: async () => ({}),
            setRebootRequiredWhileMounted: () => {},
          },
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
          buildStateSnapshot: async (opts = {}) => {
            netCalls.push(opts);
            return { seq: 1, config: uCfg, activeJob: null };
          },
          setJobProgress: () => {},
          bumpSeq: () => 1,
          setLastErrorBanner: () => {},
          clearActiveUiJob: () => true,
          resolveProcessStartTimes: async () => new Map(),
          runPsProjectJunctionHelper: async () => {},
        });
        await netDispatcher.handleAction({ action: 'adopt', driveLetter: fx.ramDrive });
        await netDispatcher.handleAction({ action: 'take-over' });
        await netDispatcher.handleAction({ action: 'apply-settings', build: { ccacheMaxSizeMB: 1536 } });
        await netDispatcher.handleAction({ action: 'uninstall', uninstallDriver: false });
        await netDispatcher.handleAction({ action: 'install', driveLetter: fx.ramDrive, installCcache: false });
        await netDispatcher.handleAction({ action: 'return-to-dormant' });
        assert.equal(netCalls.length >= 6, true, 'Expected buildStateSnapshot calls across action finalizers');
        assert.equal(
          netCalls.every((c) => c.allowNetwork === false),
          true,
          `All action finalizers must pass allowNetwork: false, got: ${JSON.stringify(netCalls)}`
        );
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '20. P1-1 elevatedClient triggers psWorker.recycle() on STATUS=SYNC_OK and STATUS=INSTALL_SELF_OK (including on stream error)',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: false });
      try {
        let recycleCount = 0;
        let sseChunks = [];
        let throwAfterChunks = false;

        const makeClient = () =>
          createElevatedClient({
            dataDir: fx.handle.dataDir,
            elevatedDataDir: fx.elevatedDataDir,
            toolsDir: path.join(REPO_ROOT, 'tools'),
            psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
            fetchFn: async () => ({
              ok: true,
              status: 200,
              body: {
                getReader() {
                  let idx = 0;
                  return {
                    async read() {
                      if (idx < sseChunks.length) {
                        const val = Buffer.from(sseChunks[idx++], 'utf8');
                        return { done: false, value: val };
                      }
                      if (throwAfterChunks) {
                        throw new Error('simulated SSE drop after install');
                      }
                      return { done: true, value: undefined };
                    },
                  };
                },
              },
            }),
            configStore: {
              readConfigSync: () => ({
                schemaVersion: 1,
                state: 'dormant',
                ownershipMode: 'managed',
                pendingJob: null,
                volume: { driveLetter: null },
                build: {},
              }),
            },
            scanner: { getCachedSystemProbe: () => null },
            getActiveUiJob: () => null,
            setJobProgress: () => {},
            clearActiveUiJob: () => true,
            bumpSeq: () => 1,
            isClosed: () => false,
            userSid: 'S-1-5-21-1000-2000-3000',
            skipExplorerRefresh: true,
            psWorker: {
              recycle: async () => {
                recycleCount += 1;
              },
            },
          });

        const cli = makeClient();

        // 20a. Normal completion without SYNC_OK / INSTALL_SELF_OK -> no recycle
        sseChunks = [
          'event: stdout\ndata: {"text":"[cached-ram-build] STATUS=SYNC_UP_TO_DATE"}\n\n',
          'event: outcome\ndata: {"outcome":"COMPLETED","exitCode":0}\n\n',
        ];
        throwAfterChunks = false;
        const rNoSync = await cli.invokeElevatedProvisioner('Test no-sync', ['-Action', 'Mount'], {
          actionName: 'Mount',
        });
        assert.equal(rNoSync.ok, true);
        assert.equal(recycleCount, 0, 'STATUS=SYNC_UP_TO_DATE alone must not recycle psWorker');

        // 20b. STATUS=SYNC_OK triggers psWorker.recycle()
        sseChunks = [
          'event: stdout\ndata: {"text":"[cached-ram-build] STATUS=SYNC_OK"}\n\n',
          'event: outcome\ndata: {"outcome":"COMPLETED","exitCode":0}\n\n',
        ];
        const rSyncOk = await cli.invokeElevatedProvisioner('Test sync-ok', ['-Action', 'Mount'], {
          actionName: 'Mount',
        });
        assert.equal(rSyncOk.ok, true);
        assert.equal(recycleCount, 1, 'STATUS=SYNC_OK must trigger psWorker.recycle()');

        // 20c. STATUS=INSTALL_SELF_OK triggers psWorker.recycle() even when SSE stream throws afterwards
        sseChunks = ['event: stdout\ndata: {"text":"[cached-ram-build] STATUS=INSTALL_SELF_OK"}\n\n'];
        throwAfterChunks = true;
        await assert.rejects(
          () => cli.invokeElevatedProvisioner('Test install-self-ok drop', ['-Action', 'Install'], {
            actionName: 'Install',
          }),
          /simulated SSE drop after install/
        );
        assert.equal(recycleCount, 2, 'STATUS=INSTALL_SELF_OK must trigger psWorker.recycle() in finally even on stream error');
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '21. P0-3 provisionerCatalog.checkAdvisoryCatalog (HEAD/GET) & installer.verifyInstalledAgainstUpstream/inspectAimCab abort cleanly without cache poisoning',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: false });
      try {
        // 21a. provisionerCatalog.checkAdvisoryCatalog() abort during HEAD, between HEAD/GET, and during GET
        for (const abortPhase of ['head', 'between-head-get', 'get']) {
          const ctrl = new AbortController();
          const catDataDir = path.join(fx.root, `adv-abort-${abortPhase}`);
          fs.mkdirSync(catDataDir, { recursive: true });
          let fetchCalls = 0;
          const seenMethods = [];

          const catalog = createProvisionerCatalog({
            dataDir: catDataDir,
            installDir: fx.provisionerInstallDir,
            provisionerDir: path.join(REPO_ROOT, 'provisioner'),
            disableAdvisoryFetch: false,
            shutdownSignal: ctrl.signal,
            fetchFn: async (_url, init = {}) => {
              fetchCalls += 1;
              const method = String(init.method || 'GET').toUpperCase();
              seenMethods.push(method);

              if (method === 'HEAD') {
                assert.ok(init.signal, 'HEAD request must carry composed shutdownSignal');
                if (abortPhase === 'head') {
                  ctrl.abort();
                  assert.equal(init.signal.aborted, true);
                  throw Object.assign(new Error('HEAD aborted'), { name: 'AbortError' });
                }
                if (abortPhase === 'between-head-get') {
                  ctrl.abort();
                }
                return {
                  ok: false,
                  status: 302,
                  headers: new Headers({
                    location: 'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0',
                  }),
                };
              }

              assert.ok(init.signal, 'GET request must carry composed shutdownSignal');
              ctrl.abort();
              assert.equal(init.signal.aborted, true);
              throw Object.assign(new Error('GET aborted'), { name: 'AbortError' });
            },
          });

          const res = await catalog.checkAdvisoryCatalog({ allowNetwork: true });
          assert.equal(res, null, `${abortPhase}: aborted checkAdvisoryCatalog must resolve cleanly to cachedAdvisory (null)`);
          assert.equal(fs.existsSync(path.join(catDataDir, 'advisory-catalog.json')), false, `${abortPhase}: must not persist advisory-catalog.json on abort`);
          if (abortPhase === 'head' || abortPhase === 'between-head-get') {
            assert.deepEqual(seenMethods, ['HEAD'], `${abortPhase}: must not proceed to GET after abort`);
          } else {
            assert.deepEqual(seenMethods, ['HEAD', 'GET']);
          }
          const callsAfterAbort = fetchCalls;
          const resPostAbort = await catalog.checkAdvisoryCatalog({ allowNetwork: true });
          assert.equal(resPostAbort, null);
          assert.equal(fetchCalls, callsAfterAbort, `${abortPhase}: subsequent call after abort must bail without fetching`);
        }

        // 21b. installer.verifyInstalledAgainstUpstream() abort during download fetch without poisoning upstreamVerifyCache
        {
          const ctrl = new AbortController();
          let fetchCalls = 0;
          const instDataDir = path.join(fx.root, 'inst-abort-dl');
          fs.mkdirSync(instDataDir, { recursive: true });

          const installer = createInstaller({
            dataDir: instDataDir,
            downloadsDir: path.join(instDataDir, 'downloads'),
            binDir: path.join(instDataDir, 'bin'),
            psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
            setJobProgress: () => {},
            bumpSeq: () => 1,
            isClosed: () => ctrl.signal.aborted,
            shutdownSignal: ctrl.signal,
            fetchFn: async (_url, init = {}) => {
              fetchCalls += 1;
              assert.ok(init.signal, 'verifyInstalledAgainstUpstream fetch must carry composed shutdownSignal');
              ctrl.abort();
              assert.equal(init.signal.aborted, true);
              throw Object.assign(new Error('download aborted'), { name: 'AbortError' });
            },
          });

          const first = await installer.verifyInstalledAgainstUpstream({
            version: '20260420',
            installedFiles: { 'aim_ll.exe': 'A'.repeat(64) },
            manifestSha256: 'A'.repeat(64),
          });
          assert.deepEqual(first, { status: 'unavailable', version: '20260420', reason: 'aborted' });
          assert.equal(fetchCalls, 1);

          // Must NOT have cached { reason: 'network_error' } in upstreamVerifyCache
          const second = await installer.verifyInstalledAgainstUpstream({
            version: '20260420',
            installedFiles: { 'aim_ll.exe': 'A'.repeat(64) },
            manifestSha256: 'A'.repeat(64),
          });
          assert.deepEqual(second, { status: 'unavailable', version: '20260420', reason: 'aborted' });
          assert.equal(fetchCalls, 1);
        }

        // 21c. installer.verifyInstalledAgainstUpstream() / inspectAimCab() real PS abort on shutdownSignal without poisoning upstreamVerifyCache
        {
          const ctrl = new AbortController();
          let fetchCalls = 0;
          const instCabDir = path.join(fx.root, 'inst-abort-cab');
          const fakePsDir = path.join(instCabDir, 'ps');
          const markerFile = path.join(instCabDir, 'cab-started.flag');
          fs.mkdirSync(fakePsDir, { recursive: true });
          const escapedMarker = markerFile.replace(/'/g, "''");
          fs.writeFileSync(
            path.join(fakePsDir, 'inspect-aim-cab.ps1'),
            [
              `Set-Content -LiteralPath '${escapedMarker}' -Value 'started' -Encoding utf8`,
              'Start-Sleep -Seconds 15',
              '[ordered]@{ ok = $true; signatureValid = $true; files = @{} } | ConvertTo-Json -Compress',
            ].join('\n'),
            'utf8'
          );

          const zipBytes = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-fake-cab-data', 'utf8') }]);
          const installer = createInstaller({
            dataDir: instCabDir,
            downloadsDir: path.join(instCabDir, 'downloads'),
            binDir: path.join(instCabDir, 'bin'),
            psDir: fakePsDir,
            setJobProgress: () => {},
            bumpSeq: () => 1,
            isClosed: () => ctrl.signal.aborted,
            shutdownSignal: ctrl.signal,
            fetchFn: async () => {
              fetchCalls += 1;
              return {
                ok: true,
                status: 200,
                arrayBuffer: async () =>
                  zipBytes.buffer.slice(zipBytes.byteOffset, zipBytes.byteOffset + zipBytes.byteLength),
              };
            },
          });

          const verifyPromise = installer.verifyInstalledAgainstUpstream({
            version: '20260499',
            installedFiles: { 'aim_ll.exe': 'B'.repeat(64) },
            manifestSha256: 'C'.repeat(64),
          });

          const waitDeadline = Date.now() + 8000;
          while (!fs.existsSync(markerFile) && Date.now() < waitDeadline) {
            await new Promise((r) => setTimeout(r, 25));
          }
          assert.equal(fs.existsSync(markerFile), true, 'inspect-aim-cab.ps1 must have started before aborting');

          ctrl.abort();
          const res = await verifyPromise;
          assert.deepEqual(res, { status: 'unavailable', version: '20260499', reason: 'aborted' });
          assert.equal(fetchCalls, 1);

          // Must NOT have cached { reason: 'cab_inspect_failed' } in upstreamVerifyCache
          const resAfter = await installer.verifyInstalledAgainstUpstream({
            version: '20260499',
            installedFiles: { 'aim_ll.exe': 'B'.repeat(64) },
            manifestSha256: 'C'.repeat(64),
          });
          assert.deepEqual(resAfter, { status: 'unavailable', version: '20260499', reason: 'aborted' });
          assert.equal(fetchCalls, 1);
        }
      } finally {
        await fx.cleanup();
      }
    },
  },
], { salt: 'crb-sidecar-actions-core' });
