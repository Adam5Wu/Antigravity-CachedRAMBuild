import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import {
  REPO_ROOT,
  allocateSubstDrive,
  removeSubst,
  withProvisionerMutexTestLock,
  spawnTestSleeper,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import { runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import { createConfigStore, getCrbUserTempDir, getCrbUserTestsDir } from '../sidecars/manager/config.mjs';
import { createScanner } from '../sidecars/manager/scanner.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

registerOrderedTests(test, [
  {
    name: '6. /ipc/notify 150ms burst coalescing, concurrent refresh/settings & real probe-provisioner-mutex startup',
    fn: async () => {
      let probeCount = 0;
      const fx = await createIsolatedFixture({
        mountSubst: false,
        probeState: () => {
          probeCount++;
          return {
            aimToolkit: { installed: true, version: '20250101', rebootPending: false },
            aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
            defenderAvailable: false,
            freeDriveLetters: [],
            recommendedDriveLetter: fx.ramDrive,
          };
        },
      });
      const childProcs = [];
      try {
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 10 },
          })
        );

        // 6a. Burst-coalesce 5 rapid /ipc/notify events + concurrent apply-settings & refresh
        await fx.apiPost('/api/state');
        const probesBeforeBurst = probeCount;
        const seqBefore = (await fx.apiPost('/api/state', { cached: true })).json.seq;
        const notifyEvents = ['build-start', 'build-end', 'plugin-lock-change', 'projects-change', 'build-start'];
        const notifyResults = await Promise.all(notifyEvents.map((ev) => fx.ipcNotify({ event: ev })));
        for (const nr of notifyResults) assert.equal(nr.status, 200);

        await new Promise((r) => setTimeout(r, 350));
        const probesDuringBurst = probeCount - probesBeforeBurst;
        assert.ok(probesDuringBurst <= 1, `Expected 5 rapid /ipc/notify calls to coalesce into <=1 refresh probe, got ${probesDuringBurst}`);
        const seqAfter = (await fx.apiPost('/api/state', { cached: true })).json.seq;
        assert.ok(seqAfter > seqBefore);

        const [rSet1, rRefresh] = await Promise.all([
          fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 3072, lowSpaceWarnPct: 15 } }),
          fx.apiPost('/api/action', { action: 'refresh' }),
        ]);
        assert.equal(rSet1.status, 200);
        assert.equal(rRefresh.status, 200);
        const savedCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
        assert.equal(savedCfg.build.ccacheMaxSizeMB, 3072);
        assert.equal(savedCfg.build.lowSpaceWarnPct, 15);

        // 6b. Real cold-PS probe-provisioner-mutex.ps1 in reconcilePendingJobOnStartup (NO mock!)
        await withProvisionerMutexTestLock(async () => {
          const realAppData = path.join(fx.root, 'realMutexAppData');
          const realDataDir = path.join(realAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
          fs.mkdirSync(realDataDir, { recursive: true });
          fs.writeFileSync(
            path.join(realDataDir, 'config.json'),
            JSON.stringify({
              schemaVersion: 1,
              state: 'rebuilding',
              ownershipMode: 'managed',
              pendingJob: { requestId: 'real-1', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive },
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: '' },
            })
          );

          const holdFlag = path.join(fx.root, 'real_mutex_hold.flag');
          fs.writeFileSync(holdFlag, 'hold');
          const holdScript = [
            `$m = New-Object System.Threading.Mutex($false, 'Local\\Antigravity-CRB-Provisioner-Active')`,
            `$acq = $false`,
            `try { $acq = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acq = $true }`,
            `if (-not $acq) { throw 'Failed to acquire test Local mutex' }`,
            `[Console]::Out.WriteLine('MUTEX_ACQUIRED')`,
            `[Console]::Out.Flush()`,
            `$dl = [DateTime]::UtcNow.AddSeconds(45)`,
            `while ([System.IO.File]::Exists('${holdFlag.replace(/'/g, "''")}') -and [DateTime]::UtcNow -lt $dl) { Start-Sleep -Milliseconds 50 }`,
            `if ($acq) { try { $m.ReleaseMutex() } catch {} }`,
            `$m.Dispose()`,
          ].join('; ');
          const encHold = Buffer.from(holdScript, 'utf16le').toString('base64');
          const holder = spawn('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encHold], {
            windowsHide: true,
            stdio: ['ignore', 'pipe', 'pipe'],
          });
          childProcs.push(holder);

          try {
            await new Promise((resolve, reject) => {
              let buf = '';
              let errBuf = '';
              const timer = setTimeout(() => reject(new Error(`Timed out waiting for mutex holder (${errBuf})`)), 15000);
              holder.stdout.on('data', (chunk) => {
                buf += chunk.toString('utf8');
                if (buf.includes('MUTEX_ACQUIRED')) {
                  clearTimeout(timer);
                  resolve();
                }
              });
              holder.stderr.on('data', (c) => { errBuf += c.toString('utf8'); });
              holder.once('exit', (code) => {
                clearTimeout(timer);
                if (!buf.includes('MUTEX_ACQUIRED')) reject(new Error(`Holder exited early (${code}): ${errBuf}`));
              });
            });

            const mgrReal = await startManager({
              appDataDir: realAppData,
              elevatedDataDir: fx.elevatedDataDir,
              webPort: 0,
              uiToken: 't-real',
              skipAclHardening: true,
              disableAdvisoryFetch: true,
              skipExplorerRefresh: true,
              useInProcessMutexOnly: true,
              registerSignalHandlers: false,
              disableAutoScan: true,
              detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
              probeSystem: async () => ({
                aimToolkit: { installed: true, version: '20250101', rebootPending: false },
                aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
                defenderAvailable: false,
                freeDriveLetters: [],
              }),
            });
            try {
              const duringSnap = await fetch(`http://127.0.0.1:${mgrReal.webPort}/api/state`, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 't-real' },
                body: JSON.stringify({ cached: true }),
              }).then((r) => r.json());
              assert.equal(duringSnap.state.activeJob?.action, 'Rebuild');
              const midCfg = JSON.parse(fs.readFileSync(path.join(realDataDir, 'config.json'), 'utf8'));
              assert.ok(midCfg.pendingJob, 'pendingJob must remain preserved while real Local provisioner mutex is held');

              fs.rmSync(holdFlag, { force: true });
              let finalized = false;
              for (let i = 0; i < 200; i++) {
                await new Promise((r) => setTimeout(r, 75));
                const afterSnap = await fetch(`http://127.0.0.1:${mgrReal.webPort}/api/state`, {
                  method: 'POST',
                  headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 't-real' },
                  body: JSON.stringify({ cached: true }),
                }).then((r) => r.json());
                if (!afterSnap.state.activeJob && afterSnap.state.config.state === 'active') {
                  finalized = true;
                  break;
                }
              }
              assert.equal(finalized, true, 'Real provisioner mutex release must finalize pendingJob to active');
            } finally {
              await mgrReal.close();
            }
          } finally {
            fs.rmSync(holdFlag, { force: true });
            try { holder.kill(); } catch {}
          }
        });
      } finally {
        for (const p of childProcs) { try { p.kill(); } catch {} }
        await fx.cleanup();
      }
    },
  },

  {
    name: '9. Dormant startup, elevatedExec status, multi-disk & legacy adoption discovery + take-over',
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
          const freeOther = ['Q', 'P', 'O', 'N', 'M', 'Z'].find((d) => d !== fx.ramDrive && d !== secondDrive);
          fx.setProbeState({
            aimToolkit: { installed: true, version: '20250101', rebootPending: false },
            aimDisks: [
              { driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'LEGACY', freeBytes: 1e9 },
              ...(altSubst ? [{ driveLetter: secondDrive, mounted: true, sizeGB: 2, dynamic: false, blockSizeExp: 16, label: 'OTHER', freeBytes: 1e9 }] : []),
            ],
            defenderAvailable: false,
            freeDriveLetters: [freeOther],
            recommendedDriveLetter: freeOther,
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
    name: '10. Item 5 scan.tests[] enumeration (current-user, stray file, cross-user lock, sort order) & Item 10 protocol_unsupported adopt',
    fn: async () => {
      let sleeper = null;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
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
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        // Current-user runs: locked smaller run, unlocked larger run, unlocked smaller run, stray file, and cross-user lock
        const lockedRunName = 'MyApp-20261229-010000-aabbcc';
        const bigUnlockedName = 'BigProj-20261229-010000-112233';
        const smallUnlockedName = 'SmallProj-20261229-010000-445566';
        const strayFileName = 'stray-log.txt';
        fs.mkdirSync(path.join(userTestsDir, lockedRunName), { recursive: true });
        fs.mkdirSync(path.join(userTestsDir, bigUnlockedName), { recursive: true });
        fs.mkdirSync(path.join(userTestsDir, smallUnlockedName), { recursive: true });
        fs.writeFileSync(path.join(userTestsDir, lockedRunName, 'out.bin'), Buffer.alloc(128));
        fs.writeFileSync(path.join(userTestsDir, bigUnlockedName, 'big.bin'), Buffer.alloc(1024));
        fs.writeFileSync(path.join(userTestsDir, smallUnlockedName, 'sm.bin'), Buffer.alloc(64));
        fs.writeFileSync(path.join(userTestsDir, strayFileName), Buffer.alloc(256));

        // Cross-user directory exists on disk with 4096 bytes, MUST NOT be stat-ed for cross-user lock!
        const crossUserDir = path.join(ramRoot, 'tests', 'other_user_9999', 'OtherProj-20261229-010000-ddeeff');
        fs.mkdirSync(crossUserDir, { recursive: true });
        fs.writeFileSync(path.join(crossUserDir, 'secret.bin'), Buffer.alloc(4096));

        fs.writeFileSync(
          path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-aa11bb22.json`),
          JSON.stringify({
            pid: sleeper.pid,
            startFileTimeUtc: liveFt,
            kind: 'test',
            nonce: 'aa11bb22',
            project: 'MyApp',
            runDir: lockedRunName,
            startedAt: '2026-12-29T01:00:00.000Z',
          })
        );
        fs.writeFileSync(
          path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-cc33dd44.json`),
          JSON.stringify({
            pid: sleeper.pid,
            startFileTimeUtc: liveFt,
            kind: 'test',
            nonce: 'cc33dd44',
            project: 'OtherProj',
            userKey: 'other_user_9999',
            runDir: 'OtherProj-20261229-010000-ddeeff',
            startedAt: '2026-12-29T01:00:01.000Z',
          })
        );

        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 10 },
          })
        );

        const st = await fx.apiPost('/api/state');
        assert.equal(st.status, 200);
        const testsList = st.json.state.scan.tests;
        assert.equal(Array.isArray(testsList), true);
        assert.equal(testsList.length, 5, `Expected 5 scan.tests entries, got ${JSON.stringify(testsList)}`);

        // Locked entries sort first (current-user locked bytes=128 before cross-user bytes=null), then unlocked by bytes descending (1024 -> 256 -> 64)
        assert.equal(testsList[0].runDir, lockedRunName);
        assert.equal(testsList[0].locked, true);
        assert.equal(testsList[0].currentUser, true);
        assert.equal(testsList[0].bytes, 128);
        assert.equal(testsList[0].project, 'MyApp');

        assert.equal(testsList[1].runDir, 'OtherProj-20261229-010000-ddeeff');
        assert.equal(testsList[1].locked, true);
        assert.equal(testsList[1].currentUser, false);
        assert.equal(testsList[1].path, null, 'Cross-user entry must not expose path');
        assert.equal(testsList[1].bytes, null, 'Cross-user entry must not stat other user dir');

        assert.deepEqual(
          testsList.slice(2).map((x) => [x.runDir, x.bytes, x.locked, x.currentUser]),
          [
            [bigUnlockedName, 1024, false, true],
            [strayFileName, 256, false, true],
            [smallUnlockedName, 64, false, true],
          ]
        );

        // Item 10: protocol_unsupported in dormant allows zero-UAC adopt while blocking elevated install
        sleeper.kill();
        fs.rmSync(testLocksDir, { recursive: true, force: true });
        fs.rmSync(path.join(fx.handle.dataDir, 'config.json'));
        const rtPath = path.join(fx.elevatedDataDir, 'runtime.json');
        const rt = JSON.parse(fs.readFileSync(rtPath, 'utf8'));
        fs.writeFileSync(rtPath, JSON.stringify({ ...rt, protocolVersion: 1, version: '1.0.0' }));
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        const sDormProto = await fx.apiPost('/api/state');
        assert.equal(sDormProto.json.state.prerequisites.elevatedExec.status, 'protocol_unsupported');
        assert.equal(sDormProto.json.state.prerequisites.elevatedExec.ready, false);

        const rInstBlocked = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
        assert.ok(rInstBlocked.status >= 400);
        assert.equal(fx.elevRequests.length, 0);

        const rAdoptOk = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive });
        assert.equal(rAdoptOk.status, 200);
        assert.equal(rAdoptOk.json.state.config.state, 'active');
        assert.equal(rAdoptOk.json.state.config.ownershipMode, 'adopted');
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '11. Startup auto-layout (managed, adopted, unmounted->active) & boot mutex deferral/re-probe/reset',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const wipeDriveContents = () => {
          for (const ent of fs.readdirSync(fx.ramBacking)) {
            fs.rmSync(path.join(fx.ramBacking, ent), { recursive: true, force: true });
          }
        };
        const assertFullLayoutExists = (ramRoot) => {
          for (const rel of [
            'builds',
            'cache',
            path.join('cache', 'ccache'),
            'plugins',
            'temp',
            'tests',
            path.join('tests', '.locks'),
          ]) {
            assert.equal(fs.existsSync(path.join(ramRoot, rel)), true, `Expected layout dir '${path.join(ramRoot, rel)}'`);
          }
          assert.equal(fs.existsSync(getCrbUserTempDir(ramRoot)), true, `Expected user temp dir '${getCrbUserTempDir(ramRoot)}'`);
          assert.equal(fs.existsSync(getCrbUserTestsDir(ramRoot)), true, `Expected user tests dir '${getCrbUserTestsDir(ramRoot)}'`);
          assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'ccache', 'ccache.conf')), true, 'Expected ccache.conf');
        };
        const startStartupMgr = async ({ label, cfg, probeMutex, probeSystem }) => {
          const appDataDir = path.join(fx.root, `startup_${label}`);
          const dataDir = path.join(appDataDir, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
          fs.mkdirSync(dataDir, { recursive: true });
          fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify(cfg));
          return startManager({
            appDataDir,
            elevatedDataDir: fx.elevatedDataDir,
            webPort: 0,
            uiToken: `tok-${label}`,
            skipAclHardening: true,
            disableAdvisoryFetch: true,
            skipExplorerRefresh: true,
            useInProcessMutexOnly: true,
            registerSignalHandlers: false,
            disableAutoScan: false,
            fetchImpl: async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }),
            detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
            probeProvisionerMutex: probeMutex,
            probeSystem,
          });
        };

        // 11a. Startup auto-layout on managed active drive with rootSubfolder, adopted active drive, and unmounted -> active recomputation
        for (const sc of [
          { label: 'managed', state: 'active', ownershipMode: 'managed', rootSubfolder: 'crb-mgr' },
          { label: 'adopted', state: 'active', ownershipMode: 'adopted', rootSubfolder: 'crb-adopt' },
          { label: 'unmounted_to_active', state: 'unmounted', ownershipMode: 'managed', rootSubfolder: 'crb-boot' },
        ]) {
          wipeDriveContents();
          const mgr = await startStartupMgr({
            label: sc.label,
            cfg: {
              schemaVersion: 1,
              state: sc.state,
              ownershipMode: sc.ownershipMode,
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: sc.rootSubfolder, ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
            },
            probeMutex: async () => ({ held: false }),
            probeSystem: async () => ({
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
              defenderAvailable: false,
              freeDriveLetters: [],
            }),
          });
          try {
            await mgr.initialScanPromise;
            const snapRes = await fetch(`http://127.0.0.1:${mgr.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': `tok-${sc.label}` },
              body: JSON.stringify({ cached: true }),
            }).then((r) => r.json());
            assert.equal(snapRes.state.config.state, 'active', `${sc.label}: expected active state after startup`);
            const expectedRoot = `${fx.ramDrive}:\\${sc.rootSubfolder}`;
            assert.equal(snapRes.state.scan.ramRoot.toLowerCase(), expectedRoot.toLowerCase());
            assert.equal(snapRes.state.scan.writable, true);
            assertFullLayoutExists(expectedRoot);
          } finally {
            await mgr.close();
          }
        }

        // 11b. Startup mutex-held read-only deferral, aclDrift suppression & background re-probe once released
        wipeDriveContents();
        let mutexHeld = true;
        const deferSub = 'crb-defer';
        const deferRoot = `${fx.ramDrive}:\\${deferSub}`;
        const mgrDefer = await startStartupMgr({
          label: 'defer',
          cfg: {
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: deferSub, ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          },
          probeMutex: async () => ({ held: mutexHeld }),
          probeSystem: async () => ({
            aimToolkit: { installed: true, version: '20260420', rebootPending: false },
            aimDisks: [{
              driveLetter: fx.ramDrive,
              mounted: true,
              steadyStateAcl: mutexHeld ? { compliant: false, reasons: ['Boot init in progress'] } : { compliant: true, reasons: [] },
              bootHook: { compliant: true, cimOnly: false, reasons: [] },
            }],
            defenderAvailable: false,
            freeDriveLetters: [],
          }),
        });
        try {
          await mgrDefer.initialScanPromise;
          assert.equal(fs.existsSync(deferRoot), false, 'Initial startup scan must remain read-only while boot mutex is held');
          assert.equal(fs.existsSync(getCrbUserTempDir(deferRoot)), false);
          assert.equal(fs.existsSync(getCrbUserTestsDir(deferRoot)), false);

          const duringSnap = await fetch(`http://127.0.0.1:${mgrDefer.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-defer' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(duringSnap.state.aclDrift.drifted, false, 'aclDrift must be suppressed while bootMutexHeld');

          // Release mutex and wait for background re-probe + auto-layout
          mutexHeld = false;
          let settled = false;
          for (let i = 0; i < 60; i++) {
            await new Promise((r) => setTimeout(r, 150));
            if (fs.existsSync(getCrbUserTestsDir(deferRoot))) {
              const afterSnap = await fetch(`http://127.0.0.1:${mgrDefer.webPort}/api/state`, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-defer' },
                body: JSON.stringify({ cached: true }),
              }).then((r) => r.json());
              if (afterSnap.seq > duringSnap.seq && afterSnap.state.aclDrift.drifted === false) {
                settled = true;
                break;
              }
            }
          }
          assert.equal(settled, true, 'Background watcher must re-probe and run auto-layout once boot mutex releases');
          assertFullLayoutExists(deferRoot);
        } finally {
          await mgrDefer.close();
        }

        // 11c. Scanner bootMutexHeld clean reset when !canAutoLayout, probe throws, or held !== true
        const unitRoot = path.join(fx.root, 'scannerResetUnit');
        const unitData = path.join(unitRoot, 'data');
        const unitPs = path.join(unitRoot, 'ps');
        fs.mkdirSync(unitData, { recursive: true });
        fs.mkdirSync(unitPs, { recursive: true });
        const configStore = createConfigStore({ dataDir: unitData, psDir: unitPs, useInProcessMutexOnly: true });
        const setUnitCfg = (patch = {}) => {
          fs.writeFileSync(
            configStore.configPath,
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: 'reset-unit', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
              ...patch,
            })
          );
        };
        let unitMutexMode = 'held';
        const unitScanner = createScanner({
          dataDir: unitData,
          psDir: unitPs,
          binDir: path.join(unitRoot, 'bin'),
          configStore,
          probeSystem: async () => ({
            aimToolkit: { installed: true, version: '20260420', rebootPending: false },
            aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
            defenderAvailable: false,
            freeDriveLetters: [],
          }),
          probeProvisionerMutex: async () => {
            if (unitMutexMode === 'throw') throw new Error('simulated mutex probe error');
            if (unitMutexMode === 'held') return { held: true };
            return { held: false };
          },
        });
        try {
          // Reset on !canAutoLayout (pendingJob present)
          wipeDriveContents();
          setUnitCfg();
          unitMutexMode = 'held';
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), true);
          setUnitCfg({ pendingJob: { requestId: 'p1', action: 'Rebuild', startedAt: new Date().toISOString() } });
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), false, 'bootMutexHeld must reset when !canAutoLayout');

          // Reset on probe error (non-fatal + runs auto-layout)
          wipeDriveContents();
          setUnitCfg();
          unitMutexMode = 'held';
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), true);
          unitMutexMode = 'throw';
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), false, 'bootMutexHeld must reset when mutex probe throws');
          assertFullLayoutExists(`${fx.ramDrive}:\\reset-unit`);

          // Reset on held !== true
          wipeDriveContents();
          setUnitCfg();
          unitMutexMode = 'held';
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), true);
          unitMutexMode = 'free';
          await unitScanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(unitScanner.isBootMutexHeld(), false, 'bootMutexHeld must reset when held !== true');
          assertFullLayoutExists(`${fx.ramDrive}:\\reset-unit`);
        } finally {
          unitScanner.stopBootMutexWatcher();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '12. aclDrift suppression (adopted, reboot_required, rebuilding) & bootHook/cimOnly aggregation',
    fn: async () => {
      let fx = null;
      fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const writeCfg = (patch = {}) => {
          fs.writeFileSync(
            cfgPath,
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: '' },
              ...patch,
            })
          );
        };

        // 12a. Managed active mounted aggregates deduplicated steadyStateAcl + bootHook reasons & cimOnly
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false },
          aimDisks: [{
            driveLetter: fx.ramDrive,
            mounted: true,
            steadyStateAcl: { compliant: true, reasons: [] },
            bootHook: {
              compliant: false,
              cimOnly: true,
              reasons: ['AIM registry persistence missing — remount or rebuild required for boot auto-init.'],
            },
          }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        writeCfg();
        const sCim = await fx.apiPost('/api/state');
        assert.equal(sCim.status, 200);
        assert.equal(sCim.json.state.aclDrift.drifted, true);
        assert.equal(sCim.json.state.aclDrift.cimOnly, true);
        assert.deepEqual(sCim.json.state.aclDrift.issues, [
          'AIM registry persistence missing — remount or rebuild required for boot auto-init.',
        ]);

        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false },
          aimDisks: [{
            driveLetter: fx.ramDrive,
            mounted: true,
            steadyStateAcl: { compliant: false, reasons: ['ACL drift on R:\\temp', 'Shared dup'] },
            bootHook: { compliant: false, cimOnly: false, reasons: ['Shared dup', 'boot-R.cmd missing'] },
          }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        const sAgg = await fx.apiPost('/api/state');
        assert.equal(sAgg.json.state.aclDrift.drifted, true);
        assert.equal(sAgg.json.state.aclDrift.cimOnly, false);
        assert.deepEqual(sAgg.json.state.aclDrift.issues, [
          'ACL drift on R:\\temp',
          'Shared dup',
          'boot-R.cmd missing',
        ]);

        // 12b. Suppressed on adopted, reboot_required & rebuilding
        for (const suppressCase of [
          { label: 'adopted', patch: { state: 'active', ownershipMode: 'adopted' } },
          { label: 'reboot_required', patch: { state: 'reboot_required', ownershipMode: 'managed' } },
          { label: 'rebuilding', patch: { state: 'rebuilding', ownershipMode: 'managed' } },
        ]) {
          writeCfg(suppressCase.patch);
          const sSup = await fx.apiPost('/api/state', { cached: true });
          assert.equal(sSup.status, 200, `${suppressCase.label}: /api/state failed`);
          assert.equal(sSup.json.state.aclDrift.drifted, false, `${suppressCase.label}: aclDrift.drifted must be suppressed`);
          assert.equal(sSup.json.state.aclDrift.cimOnly, false, `${suppressCase.label}: aclDrift.cimOnly must be false`);
          assert.deepEqual(sSup.json.state.aclDrift.issues, [], `${suppressCase.label}: aclDrift.issues must be empty`);
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '13. repair-volume-acl: succeeds with active build/test locks, -RegisterBootHook, CIM_ONLY warning & 409 when EE unavailable',
    fn: async () => {
      let sleeper = null;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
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
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        fs.writeFileSync(
          cfgPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: 'work', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );

        const ramRoot = `${fx.ramDrive}:\\work`;
        const buildLocksDir = path.join(ramRoot, 'builds', 'ProjA', 'wt1', '.build-locks');
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });
        fs.writeFileSync(
          path.join(buildLocksDir, `${sleeper.pid}-${liveFt}-build-a1b2c3d4.json`),
          JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'build', command: 'pio run' })
        );
        fs.writeFileSync(
          path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-11223344.json`),
          JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'test', nonce: '11223344', project: 'ProjA', runDir: 'run1' })
        );

        // Remove temp/ so we also verify ensureRamRootLayout recreates it during repair
        deleteDirectorySafe(path.join(ramRoot, 'temp'));

        let emitCimOnly = false;
        fx.setProbeState(() => ({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false },
          aimDisks: [{
            driveLetter: fx.ramDrive,
            mounted: true,
            steadyStateAcl: { compliant: true, reasons: [] },
            bootHook: emitCimOnly
              ? { compliant: false, cimOnly: true, reasons: ['AIM registry persistence missing'] }
              : { compliant: true, cimOnly: false, reasons: [] },
          }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        }));
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            ...(emitCimOnly ? [{ event: 'stdout', data: { text: '[cached-ram-build] BOOT_HOOK_SKIPPED=CIM_ONLY\n' } }] : []),
            { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));

        // 13a. Succeeds despite active build + test locks, passes -RegisterBootHook & recreates missing layout dirs
        const rOk = await fx.apiPost('/api/action', { action: 'repair-volume-acl' });
        assert.equal(rOk.status, 200, `repair-volume-acl must succeed with active locks (got ${rOk.status}: ${rOk.text})`);
        assert.equal(rOk.json.ok, true);
        assert.equal('warning' in rOk.json, false);
        assert.equal(fx.elevRequests.length, 1);
        const args = fx.elevRequests[0].args;
        assert.equal(args[args.indexOf('-Action') + 1], 'InitVolumeAcl');
        assert.equal(args[args.indexOf('-DriveLetter') + 1], fx.ramDrive);
        assert.equal(args[args.indexOf('-UserSid') + 1], 'S-1-5-21-1000-2000-3000');
        assert.equal(args[args.indexOf('-TempRelPath') + 1], 'work\\temp');
        assert.ok(args.some((a) => /^-RegisterBootHook(?:=true)?$/i.test(a)), `Expected -RegisterBootHook in ${args.join(' ')}`);
        assert.equal(fs.existsSync(getCrbUserTempDir(ramRoot)), true, 'repair-volume-acl must ensure user temp dir');
        assert.equal(fs.existsSync(getCrbUserTestsDir(ramRoot)), true, 'repair-volume-acl must ensure user tests dir');

        // 13b. BOOT_HOOK_SKIPPED=CIM_ONLY surfaces warning & cimOnly state
        emitCimOnly = true;
        const rCim = await fx.apiPost('/api/action', { action: 'repair-volume-acl' });
        assert.equal(rCim.status, 200);
        assert.equal(rCim.json.ok, true);
        assert.match(rCim.json.warning || '', /AIM registry persistence is missing.*Remount or Rebuild/i);
        assert.equal(rCim.json.state.aclDrift.cimOnly, true);

        // 13c. Returns 409 when elevated-exec is unavailable
        const elevCountBefore = fx.elevRequests.length;
        fs.rmSync(path.join(fx.root, 'Invoke-ElevatedRunner.ps1'), { force: true });
        const rNoElev = await fx.apiPost('/api/action', { action: 'repair-volume-acl' });
        assert.equal(rNoElev.status, 409);
        assert.equal(fx.elevRequests.length, elevCountBefore, 'Unavailable elevated-exec must fail fast with 409');
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '14. scheduleBackgroundRefresh queues follow-up when onBootMutexSettled fires mid-flight',
    fn: async () => {
      let mutexHeld = true;
      let delayNextResolve = false;
      let resolveInFlight = false;
      let settledWhileResolveInFlight = false;
      let probeCalls = 0;

      const fx = await createIsolatedFixture({
        mountSubst: true,
        backgroundRefreshCooldownMs: 0,
        detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
        probeProvisionerMutex: async () => {
          if (!mutexHeld && resolveInFlight) {
            settledWhileResolveInFlight = true;
          }
          return { held: mutexHeld };
        },
        resolveProcessStartTimes: async () => {
          if (delayNextResolve) {
            delayNextResolve = false;
            resolveInFlight = true;
            try {
              await new Promise((r) => setTimeout(r, 900));
            } finally {
              resolveInFlight = false;
            }
          }
          return new Map();
        },
        probeState: () => {
          probeCalls += 1;
          return {
            aimToolkit: { installed: true, version: '20260420', rebootPending: false },
            aimDisks: [{
              driveLetter: fx.ramDrive,
              mounted: true,
              steadyStateAcl: mutexHeld
                ? { compliant: false, reasons: ['Boot init in progress'] }
                : { compliant: true, reasons: [] },
              bootHook: { compliant: true, cimOnly: false, reasons: [] },
            }],
            defenderAvailable: false,
            freeDriveLetters: [],
            recommendedDriveLetter: fx.ramDrive,
          };
        },
      });

      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        // Seed a build lock file so scanLocks invokes resolveProcessStartTimes while keeping temp/ and tests/ absent
        const buildLocksDir = path.join(ramRoot, 'builds', 'RaceProj', 'wt1', '.build-locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        fs.writeFileSync(
          path.join(buildLocksDir, `${process.pid}-111111111111111111-build-a1b2c3d4.json`),
          JSON.stringify({ pid: process.pid, startFileTimeUtc: '111111111111111111', kind: 'build', command: 'pio run' })
        );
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

        // Warm cachedSystemProbe with mutexHeld=true (initial scan stays read-only & starts 500ms watcher)
        const warmRes = await fx.apiPost('/api/state');
        assert.equal(warmRes.status, 200);
        assert.equal(warmRes.json.state.aclDrift.drifted, false, 'aclDrift must be suppressed while bootMutexHeld');
        assert.equal(fs.existsSync(path.join(ramRoot, 'temp')), false);
        assert.equal(fs.existsSync(path.join(ramRoot, 'tests')), false);

        // Trigger cached POST /api/state so backgroundRefreshPromise runs while resolveProcessStartTimes sleeps 900ms
        delayNextResolve = true;
        const probesBeforeRace = probeCalls;
        const cachedRes = await fx.apiPost('/api/state', { cached: true });
        assert.equal(cachedRes.status, 200);
        assert.equal(cachedRes.json.cached, true);
        const seqAtCached = cachedRes.json.seq;

        // Wait until backgroundRefreshPromise is mid-flight inside resolveProcessStartTimes, then release mutex
        for (let i = 0; i < 50 && !resolveInFlight; i++) {
          await new Promise((r) => setTimeout(r, 20));
        }
        assert.equal(resolveInFlight, true, 'backgroundRefreshPromise must enter resolveProcessStartTimes before releasing mutex');
        mutexHeld = false;

        // Wait for the queued follow-up refresh (after the 900ms resolve finishes) to re-probe, auto-layout & clear drift
        let settledSnap = null;
        for (let i = 0; i < 60; i++) {
          await new Promise((r) => setTimeout(r, 100));
          if (
            !resolveInFlight &&
            fs.existsSync(getCrbUserTempDir(ramRoot)) &&
            fs.existsSync(getCrbUserTestsDir(ramRoot)) &&
            probeCalls >= probesBeforeRace + 2
          ) {
            const st = await fx.apiPost('/api/stream', { sinceSeq: seqAtCached, waitMs: 0 });
            if (st.json?.state?.aclDrift?.drifted === false && st.json.seq > seqAtCached) {
              settledSnap = st.json;
              break;
            }
          }
        }

        assert.equal(settledWhileResolveInFlight, true, 'Boot mutex watcher must have fired while backgroundRefreshPromise was mid-flight');
        assert.ok(settledSnap, 'Queued follow-up refresh must complete after in-flight backgroundRefreshPromise settles');
        assert.equal(settledSnap.state.aclDrift.drifted, false);
        assert.equal(fs.existsSync(path.join(ramRoot, 'temp')), true);
        assert.equal(fs.existsSync(path.join(ramRoot, 'tests')), true);
        assert.equal(fs.existsSync(getCrbUserTempDir(ramRoot)), true);
        assert.equal(fs.existsSync(getCrbUserTestsDir(ramRoot)), true);
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '15. onBootMutexSettled follow-up refresh fires with backgroundRefreshCooldownMs: 5000 active',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        for (const ent of fs.readdirSync(fx.ramBacking)) {
          fs.rmSync(path.join(fx.ramBacking, ent), { recursive: true, force: true });
        }
        const subDir = 'cd5s';
        const cdRoot = `${fx.ramDrive}:\\${subDir}`;
        const buildLocksDir = path.join(cdRoot, 'builds', 'CdProj', 'wt1', '.build-locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        fs.writeFileSync(
          path.join(buildLocksDir, `${process.pid}-111111111111111111-build-cd55cd55.json`),
          JSON.stringify({ pid: process.pid, startFileTimeUtc: '111111111111111111', kind: 'build', command: 'pio run' })
        );

        const appDataDir = path.join(fx.root, 'appCooldown5s');
        const dataDir = path.join(appDataDir, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        fs.mkdirSync(dataDir, { recursive: true });
        fs.writeFileSync(
          path.join(dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: subDir, ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );

        let mutexHeld = true;
        let delayFirstResolve = true;
        let resolveInFlight = false;
        let settledWhileResolveInFlight = false;
        let probeCalls = 0;

        const mgr = await startManager({
          appDataDir,
          elevatedDataDir: fx.elevatedDataDir,
          webPort: 0,
          uiToken: 'tok-cd5s',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: false,
          backgroundRefreshCooldownMs: 5000,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => {
            if (!mutexHeld && resolveInFlight) {
              settledWhileResolveInFlight = true;
            }
            return { held: mutexHeld };
          },
          resolveProcessStartTimes: async () => {
            if (delayFirstResolve) {
              delayFirstResolve = false;
              resolveInFlight = true;
              try {
                await new Promise((r) => setTimeout(r, 900));
              } finally {
                resolveInFlight = false;
              }
            }
            return new Map();
          },
          probeSystem: async () => {
            probeCalls += 1;
            return {
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [{
                driveLetter: fx.ramDrive,
                mounted: true,
                steadyStateAcl: mutexHeld
                  ? { compliant: false, reasons: ['Boot init in progress'] }
                  : { compliant: true, reasons: [] },
                bootHook: { compliant: true, cimOnly: false, reasons: [] },
              }],
              defenderAvailable: false,
              freeDriveLetters: [],
              recommendedDriveLetter: fx.ramDrive,
            };
          },
        });
        try {
          for (let i = 0; i < 60 && !resolveInFlight; i++) {
            await new Promise((r) => setTimeout(r, 20));
          }
          assert.equal(resolveInFlight, true, 'Initial cold scan must enter resolveProcessStartTimes');
          mutexHeld = false;
          await mgr.initialScanPromise;

          let settledSnap = null;
          for (let i = 0; i < 60; i++) {
            await new Promise((r) => setTimeout(r, 100));
            if (
              !resolveInFlight &&
              probeCalls >= 2 &&
              fs.existsSync(getCrbUserTempDir(cdRoot)) &&
              fs.existsSync(getCrbUserTestsDir(cdRoot))
            ) {
              const st = await fetch(`http://127.0.0.1:${mgr.webPort}/api/state`, {
                method: 'POST',
                headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cd5s' },
                body: JSON.stringify({ cached: true }),
              }).then((r) => r.json());
              if (st.state?.aclDrift?.drifted === false) {
                settledSnap = st;
                break;
              }
            }
          }

          assert.equal(settledWhileResolveInFlight, true, 'Boot mutex watcher must fire while initial scan is mid-flight');
          assert.ok(settledSnap, 'Queued onBootMutexSettled follow-up must bypass 5000ms cooldown and run auto-layout');
          assert.equal(probeCalls, 2);

          // Confirm normal cached /api/state within 5000ms cooldown is suppressed
          const probesBeforeNormalCached = probeCalls;
          const cachedWithinCooldown = await fetch(`http://127.0.0.1:${mgr.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cd5s' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(cachedWithinCooldown.cached, true);
          await new Promise((r) => setTimeout(r, 120));
          assert.equal(probeCalls, probesBeforeNormalCached, 'Non-forced cached /api/state must stay throttled during 5000ms cooldown');
        } finally {
          await mgr.close();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '16. Crash-recovery Branch B (reconcilePendingJobOnStartup) & Branch A (scheduleReconcilePoll) with disableAutoScan: false & 5s cooldown',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const wipeAndSeedBuild = (projName, byteSize) => {
          for (const ent of fs.readdirSync(fx.ramBacking)) {
            fs.rmSync(path.join(fx.ramBacking, ent), { recursive: true, force: true });
          }
          const bDir = path.join(`${fx.ramDrive}:\\`, 'builds', projName, 'wt1');
          fs.mkdirSync(bDir, { recursive: true });
          fs.writeFileSync(path.join(bDir, 'out.bin'), Buffer.alloc(byteSize));
        };

        // 16a. Branch B: reconcilePendingJobOnStartup finalizes pendingJob before initialScanPromise runs force:true, refreshProbe:false
        wipeAndSeedBuild('BranchBProj', 4096);
        const appB = path.join(fx.root, 'appBranchB');
        const dataB = path.join(appB, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        fs.mkdirSync(dataB, { recursive: true });
        fs.writeFileSync(
          path.join(dataB, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'rebuilding',
            ownershipMode: 'managed',
            pendingJob: { requestId: 'rec-b', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive },
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        let probeCallsB = 0;
        const mgrB = await startManager({
          appDataDir: appB,
          elevatedDataDir: fx.elevatedDataDir,
          webPort: 0,
          uiToken: 'tok-branch-b',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: false,
          backgroundRefreshCooldownMs: 5000,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => ({ held: false }),
          probeSystem: async () => {
            probeCallsB += 1;
            return {
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
              defenderAvailable: false,
              freeDriveLetters: [],
              recommendedDriveLetter: fx.ramDrive,
            };
          },
        });
        try {
          await mgrB.initialScanPromise;
          assert.equal(probeCallsB, 1, 'Branch B must probe once in reconcile and reuse cached probe for initial disk/layout scan');
          const snapB = await fetch(`http://127.0.0.1:${mgrB.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-branch-b' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(snapB.state.config.state, 'active');
          assert.equal(snapB.state.config.pendingJob, null);
          assert.equal(snapB.state.scan.mounted, true);
          assert.equal(snapB.state.scan.writable, true);
          assert.ok(snapB.state.scan.buildsBytes >= 4096, `Expected buildsBytes >= 4096, got ${snapB.state.scan.buildsBytes}`);
          assert.equal(fs.existsSync(getCrbUserTempDir(`${fx.ramDrive}:\\`)), true);
          assert.equal(fs.existsSync(getCrbUserTestsDir(`${fx.ramDrive}:\\`)), true);
        } finally {
          await mgrB.close();
        }

        // 16b. Branch A: scheduleReconcilePoll runs post-reconcile disk/layout scan before clearing activeJob
        wipeAndSeedBuild('BranchAProj', 8192);
        const appA = path.join(fx.root, 'appBranchA');
        const dataA = path.join(appA, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        fs.mkdirSync(dataA, { recursive: true });
        fs.writeFileSync(
          path.join(dataA, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'rebuilding',
            ownershipMode: 'managed',
            pendingJob: { requestId: 'rec-a', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive },
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        let elevMutexHeld = true;
        const mgrA = await startManager({
          appDataDir: appA,
          elevatedDataDir: fx.elevatedDataDir,
          webPort: 0,
          uiToken: 'tok-branch-a',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: false,
          backgroundRefreshCooldownMs: 5000,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => ({ held: elevMutexHeld }),
          probeSystem: async () => ({
            aimToolkit: { installed: true, version: '20260420', rebootPending: false },
            aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
            defenderAvailable: false,
            freeDriveLetters: [],
            recommendedDriveLetter: fx.ramDrive,
          }),
        });
        try {
          await mgrA.initialScanPromise;
          const duringA = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-branch-a' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(duringA.state.activeJob?.action, 'Rebuild');
          assert.equal(fs.existsSync(getCrbUserTempDir(`${fx.ramDrive}:\\`)), false, 'Auto-layout must defer while pendingJob is active');

          elevMutexHeld = false;
          let finalizedA = null;
          for (let i = 0; i < 60; i++) {
            await new Promise((r) => setTimeout(r, 80));
            const cur = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-branch-a' },
              body: JSON.stringify({ cached: true }),
            }).then((r) => r.json());
            if (!cur.state.activeJob && cur.state.config.state === 'active') {
              finalizedA = cur.state;
              break;
            }
          }
          assert.ok(finalizedA, 'scheduleReconcilePoll must finalize pendingJob to active');
          assert.equal(finalizedA.scan.mounted, true, 'Post-reconcile scan must populate scan.mounted before activeJob clears');
          assert.equal(finalizedA.scan.writable, true);
          assert.ok(finalizedA.scan.buildsBytes >= 8192, `Expected buildsBytes >= 8192 immediately on reconcile, got ${finalizedA.scan.buildsBytes}`);
          assert.equal(fs.existsSync(getCrbUserTempDir(`${fx.ramDrive}:\\`)), true);
          assert.equal(fs.existsSync(getCrbUserTestsDir(`${fx.ramDrive}:\\`)), true);
        } finally {
          await mgrA.close();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },
], { salt: 'crb-sidecar-boot-acl' });
