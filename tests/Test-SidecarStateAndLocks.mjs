import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { execFileSync, spawn } from 'node:child_process';
import {
  REPO_ROOT,
  allocateSubstDrive,
  removeSubst,
  withProvisionerMutexTestLock,
  spawnTestSleeper,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import { startManager, deleteDirectorySafe } from '../sidecars/manager/main.mjs';
import { isVolumeWritable, runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import { createConfigStore, getCrbUserTempDir, getCrbUserTestsDir } from '../sidecars/manager/config.mjs';
import { createScanner } from '../sidecars/manager/scanner.mjs';
import {
  extractLockMetadataFromFile,
  scanLocks,
  pruneDeadLocks,
  formatLockConflict,
} from '../sidecars/manager/locks.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

registerOrderedTests(test, [
  {
    name: '1. locks.mjs pure read-only scanLocks, pruneDeadLocks, new/legacy lock names & fail-closed AccessDenied',
    fn: async () => {
      const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-locks-unit-'));
      let sleeper = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;

        const buildLocksDir = path.join(tmpRoot, 'builds', 'Repo', 'wt', '.build-locks');
        const pluginLocksDir = path.join(tmpRoot, 'plugins', 'serial-monitor', '.locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        fs.mkdirSync(pluginLocksDir, { recursive: true });

        // New multi-role format + legacy format + dead/unparseable
        const buildLockNew = path.join(buildLocksDir, `${sleeper.pid}-${liveFt}-build-a1b2c3d4.json`);
        const shellLockNew = path.join(buildLocksDir, `${sleeper.pid}-${liveFt}-shell-deadbeef.json`);
        const pluginLockLegacy = path.join(pluginLocksDir, `${sleeper.pid}-${liveFt}.json`);
        const deadNewLock = path.join(buildLocksDir, '999999-111111111111111111-build-00112233.json');
        const unparseableLock = path.join(buildLocksDir, 'not-a-lock.json');

        fs.writeFileSync(buildLockNew, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'build', command: 'pio run' }));
        fs.writeFileSync(shellLockNew, '{corrupt'); // filename-fallback must still parse pid, ft, kind=shell
        fs.writeFileSync(pluginLockLegacy, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'monitor' }));
        fs.writeFileSync(deadNewLock, '{corrupt');
        fs.writeFileSync(unparseableLock, '{corrupt');

        const metaNew = extractLockMetadataFromFile(shellLockNew, path.basename(shellLockNew));
        assert.equal(metaNew.parseable, true);
        assert.equal(metaNew.pid, sleeper.pid);
        assert.equal(metaNew.startFileTimeUtc, liveFt);
        assert.equal(metaNew.kind, 'shell');

        const metaBad = extractLockMetadataFromFile(unparseableLock, path.basename(unparseableLock));
        assert.equal(metaBad.parseable, false);

        // Pure read-only scanLocks must NEVER delete deadNewLock
        const scanRes = await scanLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(scanRes.allLiveLocks.length, 3);
        assert.equal(fs.existsSync(deadNewLock), true, 'scanLocks must be pure read-only and never delete dead locks');
        assert.equal(fs.existsSync(unparseableLock), true);

        // Fail-closed AccessDenied (unverified: true) must preserve lock and label conflict as [unverified: access denied]
        const failClosedScan = await scanLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, { alive: true, unverified: true, startFileTimeUtc: null }]]),
        });
        assert.equal(failClosedScan.allLiveLocks.length, 3, 'AccessDenied must fail closed and treat locks as live');
        assert.equal(failClosedScan.allLiveLocks[0].unverified, true);
        assert.match(formatLockConflict(failClosedScan.allLiveLocks[0], 'delete build'), /\[unverified: access denied\]/);

        // Explicit pruneDeadLocks under AccessDenied still preserves AccessDenied & unparseable locks, only deletes confirmed dead
        const pruneUnderAd = await pruneDeadLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, { alive: true, unverified: true, startFileTimeUtc: null }]]),
        });
        assert.equal(pruneUnderAd.pruned, 1, 'Only confirmed dead lock should be pruned');
        assert.equal(fs.existsSync(deadNewLock), false);
        assert.equal(fs.existsSync(buildLockNew), true);
        assert.equal(fs.existsSync(unparseableLock), true);
      } finally {
        sleeper?.kill();
        deleteDirectorySafe(tmpRoot);
      }
    },
  },

  {
    name: '2. Active dashboard usage bar, pure scanLocks on /api/state, prune on mutating action & AccessDenied 409',
    fn: async () => {
      let injectAccessDenied = false;
      let sleeper = null;
      let fx = null;

      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;

        fx = await createIsolatedFixture({
          runPsProjectJunctionHelper: nodeProjectJunctionHelper,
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
        const projDir = path.join(fx.workRoot, 'ProjScan');
        fs.mkdirSync(projDir, { recursive: true });
        execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
        fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
        fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

        const projKey = seedProjectJunctionFixture({
          projDir,
          ramDrive: fx.ramDrive,
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: true,
        });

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

        const ramBuildDir = path.join(`${fx.ramDrive}:\\`, 'builds', projKey);
        fs.writeFileSync(path.join(ramBuildDir, '.pio', 'firmware.bin'), Buffer.alloc(1024));
        const poolLib = path.join(`${fx.ramDrive}:\\`, 'cache', 'deps', 'pio-libdeps', 'ProjScan', 'h1', 'esp01', 'BigLib');
        fs.mkdirSync(poolLib, { recursive: true });
        fs.writeFileSync(path.join(poolLib, 'big.bin'), Buffer.alloc(1024 * 1024));
        const wtLibEnv = path.join(ramBuildDir, '.pio', 'libdeps', 'esp01');
        fs.mkdirSync(wtLibEnv, { recursive: true });
        fs.symlinkSync(path.resolve(poolLib), path.join(wtLibEnv, 'BigLib'), 'junction');
        fs.writeFileSync(path.join(`${fx.ramDrive}:\\`, 'external.bin'), Buffer.alloc(4096));

        const s1 = await fx.apiPost('/api/state');
        const row1 = s1.json.state.scan.builds.find((b) => b.projectKey === projKey);
        assert.ok(row1);
        assert.ok(row1.bytes < 100000, `lstat scanner double-counted junction! buildsBytes=${row1.bytes}`);
        assert.ok(s1.json.state.scan.otherBytes > 0);

        const locksDir = path.join(ramBuildDir, '.build-locks');
        fs.mkdirSync(locksDir, { recursive: true });
        const liveLockPath = path.join(locksDir, `${sleeper.pid}-${liveFt}-build-a1b2c3d4.json`);
        const badJsonDead = path.join(locksDir, '999999-111111111111111111.json');
        const unparseable = path.join(locksDir, 'unparseable.json');
        fs.writeFileSync(liveLockPath, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'build', command: 'pio run' }));
        fs.writeFileSync(badJsonDead, '{corrupt');
        fs.writeFileSync(unparseable, '{corrupt');

        // /api/state uses pure read-only scanLocks (must NOT delete badJsonDead)
        const sLocked = await fx.apiPost('/api/state');
        const rowLocked = sLocked.json.state.scan.builds.find((b) => b.projectKey === projKey);
        assert.equal(rowLocked.locked, true);
        assert.equal(rowLocked.hasBuildLock, true);
        assert.equal(fs.existsSync(badJsonDead), true, '/api/state must stay pure read-only');
        assert.equal(fs.existsSync(unparseable), true);

        // Fail-closed AccessDenied blocks mutating actions with [unverified: access denied]
        injectAccessDenied = true;
        const delAd = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: projKey });
        assert.equal(delAd.status, 409);
        assert.match(delAd.json.error, /\[unverified: access denied\]/);
        // Mutating delete-build ran withPendingJob -> pruneDeadLocks pruned badJsonDead even while live lock blocked it
        assert.equal(fs.existsSync(badJsonDead), false, 'Mutating action pruneDeadLocks must prune dead locks');
        assert.equal(fs.existsSync(unparseable), true, 'Unparseable non-matching filename must never be pruned');
        injectAccessDenied = false;

        // Shell lock kind check
        const shellLockPath = path.join(locksDir, `${sleeper.pid}-${liveFt}-shell-deadbeef.json`);
        fs.rmSync(liveLockPath, { force: true });
        fs.writeFileSync(shellLockPath, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'shell', command: 'Enter-BuildEnv' }));
        const sShell = await fx.apiPost('/api/state');
        assert.equal(sShell.json.state.scan.builds.find((b) => b.projectKey === projKey).hasShellLock, true);

        const delBlocked = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: projKey });
        assert.equal(delBlocked.status, 409);

        sleeper.kill();
        await new Promise((r) => setTimeout(r, 400));

        const delOk = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: projKey });
        assert.equal(delOk.status, 200);
        assert.equal(fs.existsSync(ramBuildDir), false);
        assert.equal(fs.existsSync(path.join(projDir, '.pio')), false);
        assert.equal(fs.existsSync(path.join(poolLib, 'big.bin')), true);
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '3. plugins/ scanning, TOCTOU race, clear-caches/clear-pooled-deps, /ipc/notify 401/413 & /api/stream waitMs:0',
    fn: async () => {
      let injectRaceOnScan = false;
      let observedPendingDuringScan = false;
      let racePluginLocksDir = null;
      let sleeper = null;
      let fx = null;

      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;

        fx = await createIsolatedFixture({
          runPsProjectJunctionHelper: nodeProjectJunctionHelper,
          resolveProcessStartTimes: async (pids) => {
            if (injectRaceOnScan) {
              injectRaceOnScan = false;
              const cfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
              observedPendingDuringScan = Boolean(cfg.pendingJob && cfg.pendingJob.action);
              fs.mkdirSync(racePluginLocksDir, { recursive: true });
              fs.writeFileSync(
                path.join(racePluginLocksDir, `${sleeper.pid}-${liveFt}.json`),
                JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'monitor', reason: 'rfc2217://127.0.0.1:3030' })
              );
            }
            const m = new Map();
            for (const p of pids) { if (p === sleeper.pid) m.set(p, liveFt); }
            return m;
          },
        });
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

        const ramRoot = `${fx.ramDrive}:\\`;
        const smDir = path.join(ramRoot, 'plugins', 'serial-monitor');
        const smLogs = path.join(smDir, 'logs');
        const smLocks = path.join(smDir, '.locks');
        racePluginLocksDir = smLocks;
        fs.mkdirSync(smLogs, { recursive: true });
        fs.mkdirSync(smLocks, { recursive: true });
        fs.writeFileSync(path.join(smLogs, 'uart.log'), 'hello');

        fs.mkdirSync(path.join(ramRoot, 'cache', 'ccache', '0', '0'), { recursive: true });
        fs.writeFileSync(path.join(ramRoot, 'cache', 'ccache', 'ccache.conf'), 'max_size = 1024Mi\n');
        fs.writeFileSync(path.join(ramRoot, 'cache', 'ccache', '0', '0', 'obj.o'), 'obj');
        fs.mkdirSync(path.join(ramRoot, 'cache', 'sccache'), { recursive: true });
        fs.writeFileSync(path.join(ramRoot, 'cache', 'sccache', 's.bin'), 's');
        fs.mkdirSync(path.join(ramRoot, 'cache', 'go-build'), { recursive: true });
        fs.writeFileSync(path.join(ramRoot, 'cache', 'go-build', 'g.bin'), 'g');
        const userTempDir = getCrbUserTempDir(ramRoot);
        const otherUserTempFile = path.join(ramRoot, 'temp', 'other_user_9999', 'keep.tmp');
        fs.mkdirSync(path.join(userTempDir, 'ccache'), { recursive: true });
        fs.mkdirSync(path.dirname(otherUserTempFile), { recursive: true });
        fs.writeFileSync(path.join(userTempDir, 'junk.tmp'), 'j');
        fs.writeFileSync(path.join(userTempDir, 'ccache', 'tmp.o'), 't');
        fs.writeFileSync(otherUserTempFile, 'other-user');

        const poolItem = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'P1', 'h1', 'esp01', 'LibX');
        const buildLibEnv = path.join(ramRoot, 'builds', 'P1', 'wt1', '.pio', 'libdeps', 'esp01');
        fs.mkdirSync(poolItem, { recursive: true });
        fs.writeFileSync(path.join(poolItem, 'x.h'), '//x');
        fs.mkdirSync(buildLibEnv, { recursive: true });
        fs.symlinkSync(path.resolve(poolItem), path.join(buildLibEnv, 'LibX'), 'junction');

        // Check-after-publish TOCTOU
        fs.writeFileSync(
          path.join(smLocks, `${sleeper.pid}-${liveFt}.json`),
          JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'monitor', reason: 'rfc2217://127.0.0.1:3030' })
        );
        injectRaceOnScan = true;
        const raceMove = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'raced' } });
        assert.equal(raceMove.status, 409);
        assert.equal(observedPendingDuringScan, true);
        const postRaceCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
        assert.equal(postRaceCfg.pendingJob, null);

        const sScan = await fx.apiPost('/api/state');
        assert.ok(sScan.json.state.scan.pluginsBytes > 0);
        assert.equal(sScan.json.state.scan.plugins[0].pluginName, 'serial-monitor');
        assert.equal(sScan.json.state.scan.plugins[0].locked, true);

        const rDelPlugBlk = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'serial-monitor' });
        assert.equal(rDelPlugBlk.status, 409);
        assert.match(rDelPlugBlk.json.error, new RegExp(String(sleeper.pid)));
        assert.equal((await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub' } })).status, 409);
        assert.equal((await fx.apiPost('/api/action', { action: 'uninstall' })).status, 409);

        const rClearC = await fx.apiPost('/api/action', { action: 'clear-caches' });
        assert.equal(rClearC.status, 200);
        assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'ccache', 'ccache.conf')), true);
        assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'ccache', '0', '0', 'obj.o')), false);
        assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'sccache', 's.bin')), false);
        assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'go-build', 'g.bin')), false);
        assert.equal(fs.existsSync(path.join(userTempDir, 'junk.tmp')), false);
        assert.equal(fs.existsSync(path.join(userTempDir, 'ccache', 'tmp.o')), false);
        assert.equal(fs.existsSync(path.join(userTempDir, 'ccache')), true);
        assert.equal(fs.existsSync(otherUserTempFile), true, 'Clear Caches must only clear current user temp subdir');
        assert.equal(fs.existsSync(path.join(smLogs, 'uart.log')), true);
        assert.equal(fs.existsSync(path.join(poolItem, 'x.h')), true);

        const rClearDeps = await fx.apiPost('/api/action', { action: 'clear-pooled-deps' });
        assert.equal(rClearDeps.status, 200);
        assert.equal(fs.existsSync(poolItem), false);
        assert.equal(fs.existsSync(path.join(buildLibEnv, 'LibX')), false);

        // /ipc/notify auth, 400, 413 & /api/stream waitMs:0 + live wakeup
        assert.equal((await fx.ipcNotify({ event: 'plugin-lock-change' }, 'bad-tok')).status, 401);
        assert.equal((await fx.ipcNotify({ event: 'unknown-ev' })).status, 400);

        const bigPayload = JSON.stringify({ event: 'plugin-lock-change', pad: 'x'.repeat(270 * 1024) });
        const resp413 = await fetch(`http://127.0.0.1:${fx.handle.ipcPort}/ipc/notify`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${fx.handle.ipcBearerToken}` },
          body: bigPayload,
        });
        assert.equal(resp413.status, 413);

        const curSeq = (await fx.apiPost('/api/state')).json.seq;
        const t0 = Date.now();
        const rWait0 = await fx.apiPost('/api/stream', { sinceSeq: curSeq, waitMs: 0 });
        assert.equal(rWait0.status, 200);
        assert.equal(rWait0.json.changed, false);
        assert.ok(Date.now() - t0 < 1000);

        const streamPromise = fx.apiPost('/api/stream', { sinceSeq: curSeq, waitMs: 5000 });
        await new Promise((r) => setTimeout(r, 80));
        const nOk = await fx.ipcNotify({ event: 'plugin-lock-change', plugin: 'serial-monitor' });
        assert.equal(nOk.status, 200);
        const streamRes = await streamPromise;
        assert.equal(streamRes.status, 200);
        assert.equal(streamRes.json.changed, true);

        sleeper.kill();
        await new Promise((r) => setTimeout(r, 400));
        const rDelPlugOk = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'serial-monitor' });
        assert.equal(rDelPlugOk.status, 200);
        assert.equal(fs.existsSync(smDir), false);
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
      }
    },
  },

  {
    name: '4. Startup reconcilePendingJobOnStartup & live provisioner mutex resumption',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: false });
      try {
        // 4a. Stale pendingJob (mutex NOT held) reconciles to active
        const staleAppData = path.join(fx.root, 'staleAppData');
        const staleDataDir = path.join(staleAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        fs.mkdirSync(staleDataDir, { recursive: true });
        fs.writeFileSync(
          path.join(staleDataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'rebuilding',
            ownershipMode: 'managed',
            pendingJob: { requestId: 'stale-1', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive },
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '' },
          })
        );
        const mgr2 = await startManager({
          appDataDir: staleAppData,
          elevatedDataDir: fx.elevatedDataDir,
          webPort: 0,
          uiToken: 't2',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: true,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => false,
          probeSystem: async () => ({
            aimToolkit: { installed: true, version: '20250101', rebootPending: false },
            aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
            defenderAvailable: false,
            freeDriveLetters: [],
          }),
        });
        try {
          const reconciled = JSON.parse(fs.readFileSync(path.join(staleDataDir, 'config.json'), 'utf8'));
          assert.equal(reconciled.pendingJob, null);
          assert.equal(reconciled.state, 'active');
        } finally {
          await mgr2.close();
        }

        // 4b. Active provisioner mutex held at startup -> resumes monitoring activeJob & reconciles on release
        let mutexHeld = true;
        const liveAppData = path.join(fx.root, 'liveMutexAppData');
        const liveDataDir = path.join(liveAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        fs.mkdirSync(liveDataDir, { recursive: true });
        fs.writeFileSync(
          path.join(liveDataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'rebuilding',
            ownershipMode: 'managed',
            pendingJob: { requestId: 'live-1', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive },
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '' },
          })
        );
        const mgrLive = await startManager({
          appDataDir: liveAppData,
          elevatedDataDir: fx.elevatedDataDir,
          webPort: 0,
          uiToken: 't3',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: true,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => mutexHeld,
          probeSystem: async () => ({
            aimToolkit: { installed: true, version: '20250101', rebootPending: false },
            aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
            defenderAvailable: false,
            freeDriveLetters: [],
          }),
        });
        try {
          const sDuring = await fetch(`http://127.0.0.1:${mgrLive.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 't3' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(sDuring.state.activeJob?.action, 'Rebuild');
          assert.match(sDuring.state.activeJob?.message || '', /Resuming monitoring of active elevated operation/i);

          mutexHeld = false;
          let cleared = false;
          for (let i = 0; i < 100; i++) {
            await new Promise((r) => setTimeout(r, 150));
            const st = await fetch(`http://127.0.0.1:${mgrLive.webPort}/api/state`, {
              method: 'POST',
              headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 't3' },
              body: JSON.stringify({ cached: true }),
            }).then((r) => r.json());
            if (!st.state.activeJob && st.state.config.state === 'active') {
              cleared = true;
              break;
            }
          }
          assert.equal(cleared, true, 'Startup activeJob must reconcile once provisioner mutex releases');
        } finally {
          await mgrLive.close();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '5. Steady-state (RX+AD) isVolumeWritable probe & Test-RamDiskSteadyStateAcl aclDrift wiring',
    fn: async () => {
      const probeTmpRoot = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'crb-adrx-probe-')));
      const adRxDir = path.join(probeTmpRoot, 'steady_ad_rx');
      fs.mkdirSync(adRxDir, { recursive: true });
      const icaclsExe = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'icacls.exe');
      const curUser = `${os.userInfo().username}`;
      try {
        execFileSync(
          icaclsExe,
          [adRxDir, '/inheritance:r', '/grant', `${curUser}:(RX,AD)`, '/deny', `${curUser}:(WD)`, '/grant', '*S-1-3-0:(OI)(CI)(IO)F'],
          { windowsHide: true }
        );
        assert.throws(() => fs.writeFileSync(path.join(adRxDir, 'file_must_fail.tmp'), ''), 'File creation must be denied under (RX,AD)');
        assert.equal(isVolumeWritable(adRxDir), true, 'isVolumeWritable must succeed via directory probe under (RX,AD)');
        assert.equal(isVolumeWritable(path.join(probeTmpRoot, 'missing_dir')), false);
      } finally {
        try { execFileSync(icaclsExe, [adRxDir, '/remove:d', curUser], { windowsHide: true }); } catch {}
        try { execFileSync(icaclsExe, [adRxDir, '/grant', `${curUser}:(OI)(CI)F`], { windowsHide: true }); } catch {}
        fs.rmSync(probeTmpRoot, { recursive: true, force: true });
      }

      for (const aclShape of [
        { compliant: false, reasons: ['ACL drift on R:\\temp'], issues: ['ACL drift on R:\\temp'] },
        { compliant: false, reasons: ['Fallback reasons-only drift'] },
      ]) {
        let fxDrift = null;
        fxDrift = await createIsolatedFixture({
          mountSubst: true,
          probeState: () => ({
            aimToolkit: { installed: true, version: '20260420', phdskmntStatus: 'Running', rebootPending: false, trust: null },
            aimDisks: [{ driveLetter: fxDrift.ramDrive, mounted: true, steadyStateAcl: aclShape }],
            defenderAvailable: false,
            freeDriveLetters: [],
            recommendedDriveLetter: fxDrift.ramDrive,
            recommendedSizeGB: 4,
            maxStaticSizeGB: 8,
            totalVisibleMemoryGB: 16,
          }),
        });
        try {
          fs.writeFileSync(
            path.join(fxDrift.handle.dataDir, 'config.json'),
            JSON.stringify({
              schemaVersion: 1,
              state: 'active',
              ownershipMode: 'managed',
              pendingJob: null,
              volume: { driveLetter: fxDrift.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
              build: { rootSubfolder: '' },
            })
          );
          const stateRes = await fxDrift.apiPost('/api/state', {});
          assert.equal(stateRes.status, 200);
          assert.equal(stateRes.json.state.aclDrift.drifted, true);
          assert.equal(stateRes.json.state.aclDrift.driveLetter, fxDrift.ramDrive);
          assert.deepEqual(stateRes.json.state.aclDrift.issues, aclShape.reasons);
        } finally {
          if (fxDrift) await fxDrift.cleanup();
        }
      }
    },
  },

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
    name: '7. createScanner forwards real tempRelPath & activeDriveLetter, enforces parent-junction guards & counts loose test files',
    fn: async () => {
      const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-scanner-cfg-'));
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const dataDir = path.join(tmpRoot, 'data');
        const psDir = path.join(tmpRoot, 'ps');
        fs.mkdirSync(dataDir, { recursive: true });
        fs.mkdirSync(psDir, { recursive: true });
        fs.writeFileSync(
          path.join(psDir, 'detect-env.ps1'),
          [
            '$raw = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:CRB_PS_ARGS_B64))',
            '$obj = $raw | ConvertFrom-Json',
            '[ordered]@{ captured = $obj } | ConvertTo-Json -Depth 6 -Compress',
          ].join('\n'),
          'utf8'
        );
        const configStore = createConfigStore({ dataDir, psDir });
        fs.writeFileSync(
          configStore.configPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive.toLowerCase(), sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: 'work' },
          }),
          'utf8'
        );
        const scanner = createScanner({
          dataDir,
          psDir,
          binDir: path.join(tmpRoot, 'bin'),
          configStore,
        });
        const probeOut = await scanner.detectSystemEnvironment();
        assert.equal(probeOut.captured.tempRelPath, 'work\\temp');
        assert.equal(probeOut.captured.activeDriveLetter, fx.ramDrive);

        // Scanner parent-junction guard on <ramRoot>\tests and <ramRoot>\temp + loose-file accounting via isolated subst drive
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

        const victimTests = path.join(fx.workRoot, 'victimTests7');
        const victimTemp = path.join(fx.workRoot, 'victimTemp7');
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const userTempDir = getCrbUserTempDir(ramRoot);
        const userSubRel = path.relative(path.join(ramRoot, 'tests'), userTestsDir);
        fs.mkdirSync(path.join(victimTests, userSubRel, 'run1'), { recursive: true });
        fs.writeFileSync(path.join(victimTests, userSubRel, 'run1', 'out.bin'), Buffer.alloc(512));
        fs.mkdirSync(path.join(victimTemp, userSubRel), { recursive: true });
        fs.writeFileSync(path.join(victimTemp, userSubRel, 't.bin'), Buffer.alloc(256));
        fs.symlinkSync(path.resolve(victimTests), path.join(ramRoot, 'tests'), 'junction');
        fs.symlinkSync(path.resolve(victimTemp), path.join(ramRoot, 'temp'), 'junction');

        const scanGuarded = await fx.apiPost('/api/state');
        assert.equal(scanGuarded.status, 200);
        assert.equal(scanGuarded.json.state.scan.testsBytes, 0, 'scanner must refuse junctioned tests/ directory');
        assert.equal(scanGuarded.json.state.scan.unlockedTestsBytes, 0);
        assert.equal(scanGuarded.json.state.scan.tempBytes, 0, 'scanner must refuse junctioned temp/ directory');

        // Real tests/ + temp/ dirs with loose files directly in tests/<userKey>/
        deleteDirectorySafe(path.join(ramRoot, 'tests'));
        deleteDirectorySafe(path.join(ramRoot, 'temp'));
        fs.mkdirSync(path.join(userTestsDir, 'runA'), { recursive: true });
        fs.writeFileSync(path.join(userTestsDir, 'runA', 'a.log'), Buffer.alloc(128));
        fs.writeFileSync(path.join(userTestsDir, 'loose.log'), Buffer.alloc(320));
        fs.mkdirSync(userTempDir, { recursive: true });
        fs.writeFileSync(path.join(userTempDir, 'tmp.bin'), Buffer.alloc(64));

        const scanReal = await fx.apiPost('/api/state');
        assert.equal(scanReal.status, 200);
        assert.equal(scanReal.json.state.scan.testsBytes, 448, 'scanner must count both run subdirs and loose files under tests/<userKey>');
        assert.equal(scanReal.json.state.scan.unlockedTestsBytes, 448);
        assert.equal(scanReal.json.state.scan.tempBytes, 64);
      } finally {
        await fx.cleanup();
        deleteDirectorySafe(tmpRoot);
      }
    },
  },

  {
    name: '8. locks.mjs tests/.locks scanning, NEW_LOCK_NAME_RE test kind, hasUnresolvedTestLocks fail-closed & Unmount 409 semantics',
    fn: async () => {
      const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-test-locks-unit-'));
      let sleeper = null;
      let fx = null;
      try {
        sleeper = await spawnTestSleeper(60);
        const liveFt = sleeper.startFileTimeUtc;
        const testLocksDir = path.join(tmpRoot, 'tests', '.locks');
        fs.mkdirSync(testLocksDir, { recursive: true });

        const validLockPath = path.join(testLocksDir, `${sleeper.pid}-${liveFt}-test-a1b2c3d4.json`);
        fs.writeFileSync(
          validLockPath,
          JSON.stringify({
            pid: sleeper.pid,
            startFileTimeUtc: liveFt,
            kind: 'test',
            nonce: 'a1b2c3d4',
            project: 'Antigravity-ZWAppsScanner',
            userKey: 'adam_1001',
            runDir: 'Antigravity-ZWAppsScanner-20261227-114000-f9e8d7',
            startedAt: '2026-12-27T03:40:00.000Z',
          }),
          'utf8'
        );

        const metaValid = extractLockMetadataFromFile(validLockPath, path.basename(validLockPath));
        assert.equal(metaValid.parseable, true);
        assert.equal(metaValid.kind, 'test');
        assert.equal(metaValid.nonce, 'a1b2c3d4');
        assert.equal(metaValid.project, 'Antigravity-ZWAppsScanner');
        assert.equal(metaValid.userKey, 'adam_1001');
        assert.equal(metaValid.runDir, 'Antigravity-ZWAppsScanner-20261227-114000-f9e8d7');

        const fallbackName = `${sleeper.pid}-${liveFt}-test-cafebabe.json`;
        const fallbackPath = path.join(tmpRoot, fallbackName);
        fs.writeFileSync(fallbackPath, '{corrupt', 'utf8');
        const metaFallback = extractLockMetadataFromFile(fallbackPath, fallbackName);
        assert.equal(metaFallback.parseable, true);
        assert.equal(metaFallback.pid, sleeper.pid);
        assert.equal(metaFallback.startFileTimeUtc, liveFt);
        assert.equal(metaFallback.kind, 'test');
        assert.equal(metaFallback.nonce, 'cafebabe');
        assert.equal(metaFallback.project, null);
        assert.equal(metaFallback.userKey, null);
        assert.equal(metaFallback.runDir, null);

        // Scope filtering: builds / plugin scopes do NOT scan tests/.locks
        const buildsOnly = await scanLocks(tmpRoot, {
          scope: 'builds',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(buildsOnly.testLocks.length, 0);
        assert.equal(buildsOnly.hasUnresolvedTestLocks, false);

        // Valid live test lock -> testLocks + allLiveLocks, hasUnresolvedTestLocks === false
        const scanValid = await scanLocks(tmpRoot, {
          scope: 'tests',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(scanValid.testLocks.length, 1);
        assert.equal(scanValid.allLiveLocks.length, 1);
        assert.equal(scanValid.hasUnresolvedTestLocks, false);
        assert.equal(scanValid.testLocks[0].project, 'Antigravity-ZWAppsScanner');
        assert.match(formatLockConflict(scanValid.testLocks[0], 'Unmount'), /test run 'Antigravity-ZWAppsScanner'.*\(test\)/);

        // Dead filename-fallback test lock -> hasUnresolvedTestLocks === false, and pruneDeadLocks prunes it
        const deadTestLock = path.join(testLocksDir, '999999-111111111111111111-test-dead0001.json');
        fs.writeFileSync(deadTestLock, '{corrupt', 'utf8');
        const scanWithDead = await scanLocks(tmpRoot, {
          scope: 'volume',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(scanWithDead.hasUnresolvedTestLocks, false);
        const pruneDeadRes = await pruneDeadLocks(tmpRoot, {
          scope: 'tests',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(pruneDeadRes.pruned, 1);
        assert.equal(fs.existsSync(deadTestLock), false);

        // Live filename-fallback test lock (runDir === null) -> hasUnresolvedTestLocks === true AND enters allLiveLocks
        fs.rmSync(validLockPath, { force: true });
        const fallbackInLocks = path.join(testLocksDir, fallbackName);
        fs.writeFileSync(fallbackInLocks, '{corrupt', 'utf8');
        const scanFallbackLive = await scanLocks(tmpRoot, {
          scope: 'tests',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(scanFallbackLive.hasUnresolvedTestLocks, true);
        assert.equal(scanFallbackLive.testLocks.length, 1);
        assert.equal(scanFallbackLive.allLiveLocks.length, 1);
        assert.equal(scanFallbackLive.testLocks[0].runDir, null);
        assert.match(formatLockConflict(scanFallbackLive.allLiveLocks[0], 'Unmount'), /test run 'test'/);

        // AccessDenied (unverified) on fallback test lock -> preserves lock, hasUnresolvedTestLocks === true, enters allLiveLocks
        const scanAdFallback = await scanLocks(tmpRoot, {
          scope: 'volume',
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, { alive: true, unverified: true, startFileTimeUtc: null }]]),
        });
        assert.equal(scanAdFallback.hasUnresolvedTestLocks, true);
        assert.equal(scanAdFallback.testLocks.length, 1);
        assert.equal(scanAdFallback.testLocks[0].unverified, true);
        assert.match(formatLockConflict(scanAdFallback.allLiveLocks[0], 'Unmount'), /\[unverified: access denied\]/);

        // Unparseable junk .json alone -> hasUnresolvedTestLocks === true, never pruned, allLiveLocks empty (does NOT brick Unmount)
        fs.rmSync(fallbackInLocks, { force: true });
        const junkLock = path.join(testLocksDir, 'junk-not-a-lock.json');
        fs.writeFileSync(junkLock, '{not valid json', 'utf8');
        const pruneJunkRes = await pruneDeadLocks(tmpRoot, {
          scope: 'volume',
          resolveProcessStartTimes: async () => new Map(),
        });
        assert.equal(pruneJunkRes.hasUnresolvedTestLocks, true);
        assert.equal(pruneJunkRes.testLocks.length, 0);
        assert.equal(pruneJunkRes.allLiveLocks.length, 0);
        assert.equal(pruneJunkRes.pruned, 0);
        assert.equal(fs.existsSync(junkLock), true, 'Unparseable junk .json in tests/.locks must never be auto-pruned');

        // Junction guard on tests/.locks
        const juncRoot = path.join(tmpRoot, 'juncRoot');
        fs.mkdirSync(path.join(juncRoot, 'tests'), { recursive: true });
        execFileSync('cmd', ['/c', 'mklink', '/J', path.join(juncRoot, 'tests', '.locks'), testLocksDir], { windowsHide: true });
        const scanJunc = await scanLocks(juncRoot, { scope: 'volume', resolveProcessStartTimes: async () => new Map() });
        assert.equal(scanJunc.testLocks.length, 0);
        assert.equal(scanJunc.hasUnresolvedTestLocks, false);

        // End-to-end Unmount: unparseable junk .json in tests/.locks must NOT brick Unmount (200), while AccessDenied test lock blocks Unmount (409)
        fx = await createIsolatedFixture({
          mountSubst: true,
          resolveProcessStartTimes: async (pids) => {
            const m = new Map();
            for (const p of pids) {
              if (p === sleeper.pid) m.set(p, { alive: true, unverified: true, startFileTimeUtc: null });
            }
            return m;
          },
        });
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const ramRoot = `${fx.ramDrive}:\\`;
        const fxTestLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(fxTestLocksDir, { recursive: true });
        fs.writeFileSync(path.join(fxTestLocksDir, 'junk.json'), '{corrupt', 'utf8');
        const activeCfgObj = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };
        fs.writeFileSync(cfgPath, JSON.stringify(activeCfgObj));

        const rJunkState = await fx.apiPost('/api/state');
        assert.equal(rJunkState.json.state.scan.hasUnresolvedTestLocks, true);

        const rUnmountWithJunk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
        assert.equal(rUnmountWithJunk.status, 200, 'Unparseable junk .json in tests/.locks must not brick Unmount');

        // Restore active state and place unverified fallback test lock -> Unmount blocked with 409
        fs.writeFileSync(cfgPath, JSON.stringify(activeCfgObj));
        fs.writeFileSync(path.join(fxTestLocksDir, `${sleeper.pid}-${liveFt}-test-11223344.json`), '{corrupt', 'utf8');
        const rUnmountLocked = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
        assert.equal(rUnmountLocked.status, 409);
        assert.match(rUnmountLocked.json.error, /\[unverified: access denied\]/);
      } finally {
        sleeper?.kill();
        if (fx) await fx.cleanup();
        deleteDirectorySafe(tmpRoot);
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
            steadyStateAcl: { compliant: false, issues: ['ACL drift on R:\\temp', 'Shared dup'] },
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
], { salt: 'crb-sidecar-state-locks' });
