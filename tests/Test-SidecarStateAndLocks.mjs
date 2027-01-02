import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import {
  REPO_ROOT,
  spawnTestSleeper,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import { createPsWorker } from '../sidecars/manager/psWorker.mjs';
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
        const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
        const [qRes, rExp] = await Promise.all([
          runPowerShellJson(
            'query-locks.ps1',
            { pids: [sleeper.pid, process.pid, 999999] },
            { psDir, dataDir: tmpRoot }
          ),
          runPowerShellJson(
            'refresh-explorer.ps1',
            { newDriveLetter: '', oldDriveLetter: '' },
            { psDir, dataDir: tmpRoot }
          ),
        ]);
        assert.equal(qRes?.[String(sleeper.pid)]?.alive, true, 'query-locks.ps1 must report sleeper PID alive');
        assert.equal(qRes?.[String(process.pid)]?.alive, true, 'query-locks.ps1 must report current PID alive');
        assert.match(String(qRes?.[String(process.pid)]?.startFileTimeUtc || ''), /^\d{17,}$/);
        assert.equal(qRes?.['999999']?.alive, false, 'query-locks.ps1 must report dead PID 999999 not alive');
        assert.deepEqual(rExp, { ok: true }, 'refresh-explorer.ps1 with empty drive letters must return { ok: true }');
        const liveFt = qRes[String(sleeper.pid)].startFileTimeUtc;
        assert.match(String(liveFt || ''), /^\d{17,}$/);

        const buildLocksDir = path.join(tmpRoot, 'builds', 'Repo', 'wt', '.build-locks');
        const pluginLocksDir = path.join(tmpRoot, 'plugins', 'serial-monitor', '.locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        fs.mkdirSync(pluginLocksDir, { recursive: true });

        // New multi-role format + plugin lock + dead/unparseable + rejected legacy <pid>-<ft>.json
        const buildLockNew = path.join(buildLocksDir, `${sleeper.pid}-${liveFt}-build-a1b2c3d4.json`);
        const shellLockNew = path.join(buildLocksDir, `${sleeper.pid}-${liveFt}-shell-deadbeef.json`);
        const pluginLockNew = path.join(pluginLocksDir, `${sleeper.pid}-${liveFt}-serial-broker-cafe1234.json`);
        const corruptBrokerPluginLock = path.join(pluginLocksDir, `${sleeper.pid}-${liveFt}-serial-broker-feed1234.json`);
        const corruptLegacyBuildLock = path.join(buildLocksDir, `${sleeper.pid}-${liveFt}.json`);
        const corruptLegacyPluginLock = path.join(pluginLocksDir, `${sleeper.pid}-${liveFt}.json`);
        const deadNewLock = path.join(buildLocksDir, '999999-111111111111111111-build-00112233.json');
        const unparseableLock = path.join(buildLocksDir, 'not-a-lock.json');

        fs.writeFileSync(buildLockNew, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'build', command: 'pio run' }));
        fs.writeFileSync(shellLockNew, '{corrupt'); // filename-fallback must still parse pid, ft, kind=shell
        fs.writeFileSync(pluginLockNew, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'serial-broker', nonce: 'cafe1234' }));
        fs.writeFileSync(corruptBrokerPluginLock, '{corrupt'); // plugin scope serial-broker filename fallback must still parse
        fs.writeFileSync(corruptLegacyBuildLock, '{corrupt'); // retired legacy <pid>-<ft>.json must fail closed
        fs.writeFileSync(corruptLegacyPluginLock, '{corrupt'); // retired legacy <pid>-<ft>.json must fail closed
        fs.writeFileSync(deadNewLock, '{corrupt');
        fs.writeFileSync(unparseableLock, '{corrupt');

        const metaNew = extractLockMetadataFromFile(shellLockNew, path.basename(shellLockNew));
        assert.equal(metaNew.parseable, true);
        assert.equal(metaNew.pid, sleeper.pid);
        assert.equal(metaNew.startFileTimeUtc, liveFt);
        assert.equal(metaNew.kind, 'shell');

        const metaBrokerFallback = extractLockMetadataFromFile(corruptBrokerPluginLock, path.basename(corruptBrokerPluginLock), { scope: 'plugin' });
        assert.equal(metaBrokerFallback.parseable, true, 'corrupt serial-broker lock filename must fall back parseable=true in plugin scope');
        assert.equal(metaBrokerFallback.pid, sleeper.pid);
        assert.equal(metaBrokerFallback.startFileTimeUtc, liveFt);
        assert.equal(metaBrokerFallback.kind, 'serial-broker');
        fs.rmSync(corruptBrokerPluginLock, { force: true });

        const metaLegacyBuild = extractLockMetadataFromFile(corruptLegacyBuildLock, path.basename(corruptLegacyBuildLock), { scope: 'builds' });
        assert.equal(metaLegacyBuild.parseable, false, 'corrupt legacy <pid>-<ft>.json build lock must return parseable=false');
        const metaLegacyPlugin = extractLockMetadataFromFile(corruptLegacyPluginLock, path.basename(corruptLegacyPluginLock), { scope: 'plugin' });
        assert.equal(metaLegacyPlugin.parseable, false, 'corrupt legacy <pid>-<ft>.json plugin lock must return parseable=false');

        const metaBad = extractLockMetadataFromFile(unparseableLock, path.basename(unparseableLock));
        assert.equal(metaBad.parseable, false);

        // Pure read-only scanLocks must NEVER delete deadNewLock or unparseable corrupt legacy locks
        const scanRes = await scanLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, liveFt]]),
        });
        assert.equal(scanRes.allLiveLocks.length, 3);
        assert.equal(fs.existsSync(deadNewLock), true, 'scanLocks must be pure read-only and never delete dead locks');
        assert.equal(fs.existsSync(unparseableLock), true);
        assert.equal(fs.existsSync(corruptLegacyBuildLock), true);
        assert.equal(fs.existsSync(corruptLegacyPluginLock), true);

        // End-to-end unmocked scanLocks (via query-locks.ps1) (Q6)
        const liveScanRes = await scanLocks(tmpRoot, { psDir, dataDir: tmpRoot });
        assert.equal(liveScanRes.allLiveLocks.length, 3, 'Live unmocked scanLocks must find all 3 live sleeper locks');
        assert.equal(fs.existsSync(deadNewLock), true, 'Live scanLocks must stay pure read-only');

        // Fail-closed AccessDenied (unverified: true) must preserve lock and label conflict as [unverified: access denied]
        const failClosedScan = await scanLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, { alive: true, unverified: true, startFileTimeUtc: null }]]),
        });
        assert.equal(failClosedScan.allLiveLocks.length, 3, 'AccessDenied must fail closed and treat locks as live');
        assert.equal(failClosedScan.allLiveLocks[0].unverified, true);
        assert.match(formatLockConflict(failClosedScan.allLiveLocks[0], 'delete build'), /\[unverified: access denied\]/);

        // Explicit pruneDeadLocks under AccessDenied still preserves AccessDenied & unparseable/legacy-corrupt locks, only deletes confirmed dead
        const pruneUnderAd = await pruneDeadLocks(tmpRoot, {
          resolveProcessStartTimes: async () => new Map([[sleeper.pid, { alive: true, unverified: true, startFileTimeUtc: null }]]),
        });
        assert.equal(pruneUnderAd.pruned, 1, 'Only confirmed dead lock should be pruned');
        assert.equal(fs.existsSync(deadNewLock), false);
        assert.equal(fs.existsSync(buildLockNew), true);
        assert.equal(fs.existsSync(unparseableLock), true);
        assert.equal(fs.existsSync(corruptLegacyBuildLock), true, 'Corrupt legacy <pid>-<ft>.json build lock must never be auto-pruned');
        assert.equal(fs.existsSync(corruptLegacyPluginLock), true, 'Corrupt legacy <pid>-<ft>.json plugin lock must never be auto-pruned');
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
        const badJsonDead = path.join(locksDir, '999999-111111111111111111-build-22334455.json');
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
                path.join(racePluginLocksDir, `${sleeper.pid}-${liveFt}-serial-broker-dead1122.json`),
                JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'serial-broker', nonce: 'dead1122', reason: 'rfc2217://127.0.0.1:3030' })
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
          path.join(smLocks, `${sleeper.pid}-${liveFt}-serial-broker-a1b2c3d4.json`),
          JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'serial-broker', nonce: 'a1b2c3d4', reason: 'rfc2217://127.0.0.1:3030' })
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
        { compliant: false, reasons: ['ACL drift on R:\\temp'] },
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

        // End-to-end Unmount: unparseable junk .json in tests/.locks MUST fail closed (409) on volume-scoped destructive ops, and AccessDenied test lock blocks Unmount (409)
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
        assert.equal(rUnmountWithJunk.status, 409, 'Unparseable junk .json in tests/.locks must fail closed (409) on volume-scoped ops');
        assert.match(rUnmountWithJunk.json.error, /unresolved test locks/i);

        // Restore active state and place unverified fallback test lock -> Unmount blocked with 409
        fs.rmSync(path.join(fxTestLocksDir, 'junk.json'), { force: true });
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
    name: '9. Wave 2 persistent PS 5.1 worker (UTF-8, >80-col, FreeConsole, monotonic id, timeout kill, no mutating retry, isolation, crash restart)',
    fn: async () => {
      const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-psworker-test-'));
      const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
      const dataDirA = path.join(tmpRoot, 'dataA');
      const dataDirB = path.join(tmpRoot, 'dataB');
      fs.mkdirSync(dataDirA, { recursive: true });
      fs.mkdirSync(dataDirB, { recursive: true });

      const wA = createPsWorker({ psDir, dataDir: dataDirA });
      const wB = createPsWorker({ psDir, dataDir: dataDirB });
      let sleeper = null;

      try {
        sleeper = await spawnTestSleeper(60);

        // 9a. Per-instance isolation, UTF-8 non-ASCII + >80-col payload roundtrip
        const longUnicode = '测试-αβγ-🚀-' + 'x'.repeat(320);
        const cfgFileA = path.join(dataDirA, 'config.json');
        const projFileB = path.join(dataDirB, 'projects.json');
        const cfgPayload = JSON.stringify({ schemaVersion: 1, note: longUnicode }) + '\n';
        const projPayload = JSON.stringify({ schemaVersion: 1, projects: { 'Repo\\wt': { note: longUnicode } } }) + '\n';

        const [resA, resB] = await Promise.all([
          wA.invoke('config-rmw', { configPath: cfgFileA, content: cfgPayload }),
          wB.invoke('projects-rmw', { projectsPath: projFileB, mode: 'write', content: projPayload }),
        ]);
        assert.equal(resA.ok, true);
        assert.equal(resB.ok, true);
        assert.equal(fs.readFileSync(cfgFileA, 'utf8'), cfgPayload, 'UTF-8 & >80-col config-rmw must roundtrip identically');
        assert.equal(fs.readFileSync(projFileB, 'utf8'), projPayload, 'UTF-8 & >80-col projects-rmw must roundtrip identically');

        const pidA1 = wA.getPid();
        const pidB1 = wB.getPid();
        assert.ok(pidA1 && pidB1 && pidA1 !== pidB1, 'Separate createPsWorker instances must isolate worker PIDs');

        // 9b. Serialization + query-locks + probe-provisioner-mutex reuse same worker PID
        const [q1, q2, m1] = await Promise.all([
          wA.invoke('query-locks', { pids: [sleeper.pid, 999999] }),
          wA.invoke('query-locks', { pids: [process.pid] }),
          wA.invoke('probe-provisioner-mutex', {}),
        ]);
        assert.equal(q1[String(sleeper.pid)]?.alive, true);
        assert.equal(q1['999999']?.alive, false);
        assert.equal(q2[String(process.pid)]?.alive, true);
        assert.equal(typeof m1.held, 'boolean');
        assert.equal(wA.getPid(), pidA1, 'Concurrent calls must serialize on the same warm worker PID');

        // 9c. Crash auto-restart
        process.kill(pidA1);
        await new Promise((r) => setTimeout(r, 150));
        const qAfterCrash = await wA.invoke('query-locks', { pids: [process.pid] });
        assert.equal(qAfterCrash[String(process.pid)]?.alive, true);
        const pidA2 = wA.getPid();
        assert.ok(pidA2 && pidA2 !== pidA1, 'Worker must auto-restart after unexpected exit');

        // 9d. FreeConsole() console-less stability via detached Node child (no console attached)
        const detachedProbeOut = path.join(tmpRoot, 'detached-worker-out.json');
        const detachedScript = [
          `import fs from 'node:fs';`,
          `import { createPsWorker } from ${JSON.stringify(new URL('../sidecars/manager/psWorker.mjs', import.meta.url).href)};`,
          `const w = createPsWorker({ psDir: ${JSON.stringify(psDir)}, dataDir: ${JSON.stringify(dataDirA)} });`,
          `try {`,
          `  const r = await w.invoke('query-locks', { pids: [process.pid] });`,
          `  fs.writeFileSync(${JSON.stringify(detachedProbeOut)}, JSON.stringify({ ok: Boolean(r?.[String(process.pid)]?.alive), pid: w.getPid() }));`,
          `} finally { await w.stop(); }`,
        ].join('\n');
        const detachedJs = path.join(tmpRoot, 'detached_probe.mjs');
        fs.writeFileSync(detachedJs, detachedScript, 'utf8');
        const { spawn } = await import('node:child_process');
        await new Promise((resolve, reject) => {
          const c = spawn(process.execPath, [detachedJs], { detached: true, stdio: 'ignore', windowsHide: true });
          c.on('error', reject);
          c.on('exit', (code) => (code === 0 ? resolve() : reject(new Error(`Detached probe exit ${code}`))));
        });
        const detRes = JSON.parse(fs.readFileSync(detachedProbeOut, 'utf8'));
        assert.equal(detRes.ok, true, 'sidecar-worker.ps1 must operate cleanly when spawned without an attached console');

        // 9e. Monotonic id, kill-on-timeout desync protection & no mid-flight mutating retry vs pre-dispatch fallback
        const { EventEmitter } = await import('node:events');
        const { PassThrough } = await import('node:stream');
        let fallbackCalls = 0;
        let spawnCount = 0;
        const lastSentIds = [];
        let killedCount = 0;

        const makeFakeChild = ({ delayMs = 0, badId = false, emitReady = true } = {}) => {
          spawnCount++;
          const child = new EventEmitter();
          child.pid = 50000 + spawnCount;
          child.stdin = new PassThrough();
          child.stdout = new PassThrough();
          child.stderr = new PassThrough();
          child.kill = () => {
            killedCount++;
            setTimeout(() => child.emit('exit', 1, null), 0);
          };
          if (emitReady) {
            setTimeout(() => child.stdout.write('{"ready":true}\n'), 0);
          }
          let inBuf = '';
          child.stdin.on('data', (chunk) => {
            inBuf += chunk.toString('utf8');
            let idx;
            while ((idx = inBuf.indexOf('\n')) !== -1) {
              const raw = inBuf.slice(0, idx).trim();
              inBuf = inBuf.slice(idx + 1);
              if (!raw) continue;
              const req = JSON.parse(raw);
              lastSentIds.push(req.id);
              if (delayMs >= 0) {
                setTimeout(() => {
                  if (!child.stdout.destroyed) {
                    const replyId = badId ? req.id + 999 : req.id;
                    child.stdout.write(JSON.stringify({ id: replyId, ok: true, result: { ok: true, reqId: req.id } }) + '\n');
                  }
                }, delayMs);
              }
            }
          });
          return child;
        };

        let mode = 'timeout';
        const wUnit = createPsWorker({
          psDir,
          dataDir: dataDirA,
          spawnImpl: () => {
            if (mode === 'spawn-fail') throw new Error('ENOENT spawn');
            if (mode === 'timeout') return makeFakeChild({ delayMs: 500 });
            if (mode === 'bad-id') return makeFakeChild({ delayMs: 5, badId: true });
            return makeFakeChild({ delayMs: 5 });
          },
          runPowerShellJsonImpl: async (scriptName) => {
            fallbackCalls++;
            return { fallback: scriptName };
          },
        });
        try {
          // Mid-flight timeout on mutating config-rmw must kill worker and MUST NOT retry via fallback
          await assert.rejects(
            () => wUnit.invoke('config-rmw', { configPath: cfgFileA, content: '{}' }, { timeoutMs: 40 }),
            /timed out/i
          );
          assert.equal(fallbackCalls, 0, 'Mid-flight mutating timeout must NOT invoke one-shot fallback');
          assert.equal(killedCount, 1, 'Timed-out worker must be killed & discarded');

          // Mismatched id kills worker and rejects
          mode = 'bad-id';
          await assert.rejects(
            () => wUnit.invoke('query-locks', { pids: [1] }),
            /Mismatched worker response id/i
          );
          assert.equal(killedCount, 2, 'Mismatched id must kill & discard worker');

          // Subsequent healthy call uses fresh worker with monotonically increasing id
          mode = 'ok';
          const okAfter = await wUnit.invoke('query-locks', { pids: [1] });
          assert.equal(okAfter.ok, true);
          assert.deepEqual(lastSentIds, [1, 2, 3], 'Request ids must be strictly monotonic across worker respawns');

          // Pre-dispatch spawn failure DOES use one-shot fallback
          await wUnit.stop();
          const wFallback = createPsWorker({
            psDir,
            dataDir: dataDirA,
            spawnImpl: () => { throw new Error('spawn failed pre-dispatch'); },
            runPowerShellJsonImpl: async (scriptName) => {
              fallbackCalls++;
              return { fallback: scriptName };
            },
          });
          const fbRes = await wFallback.invoke('query-locks', { pids: [1] });
          assert.equal(fbRes.fallback, 'query-locks.ps1');
          assert.equal(fallbackCalls, 1);
          await wFallback.stop();
        } finally {
          await wUnit.stop();
        }
      } finally {
        sleeper?.kill();
        await wA.stop();
        await wB.stop();
        assert.equal(wA.isRunning(), false, 'stop() must terminate worker A');
        assert.equal(wB.isRunning(), false, 'stop() must terminate worker B');
        assert.equal(wA.getPid(), null);
        assert.equal(wB.getPid(), null);
        deleteDirectorySafe(tmpRoot);
      }
    },
  },

  {
    name: '10. Wave 2 scanner single-pass tests[]/hasManualGuide, skipBuildsScan/skipCcacheStats warm gating, buildLocksByKey re-projection & ipc.onNotifyBurst allowNetwork:false',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      let networkFetchCount = 0;
      let ccacheStatsCalls = 0;
      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        const userKey = (await import('../sidecars/manager/config.mjs')).getCurrentCrbUserKey();
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        // Build dirs: one with valid Manual-Build-Guide.md, one without
        const buildWithGuide = path.join(ramRoot, 'builds', 'RepoG', 'wt1');
        const buildNoGuide = path.join(ramRoot, 'builds', 'RepoN', 'wt1');
        fs.mkdirSync(buildWithGuide, { recursive: true });
        fs.mkdirSync(buildNoGuide, { recursive: true });
        fs.writeFileSync(path.join(buildWithGuide, 'Manual-Build-Guide.md'), '# Guide\n', 'utf8');

        // Tests: 1 retained failed dir, 1 pinned dir, 1 loose file, 1 other-user pin lock
        const failDir = path.join(userTestsDir, 'FailProj-20261231-010000-aa1122');
        const pinDir = path.join(userTestsDir, 'PinProj-20261231-010000-bb3344');
        fs.mkdirSync(failDir, { recursive: true });
        fs.mkdirSync(pinDir, { recursive: true });
        fs.writeFileSync(path.join(failDir, 'fail.log'), Buffer.alloc(100));
        fs.writeFileSync(path.join(pinDir, 'pin.log'), Buffer.alloc(200));
        const loosePath = path.join(userTestsDir, 'loose.tmp');
        fs.writeFileSync(loosePath, Buffer.alloc(50));
        const finIso = '2026-12-31T01:00:00.000Z';
        const expIso = new Date(Date.now() + 300_000).toISOString();
        fs.writeFileSync(
          path.join(failDir, '.crb-retained.json'),
          JSON.stringify({ schemaVersion: 1, status: 'failed', project: 'FailProj', exitCode: 3, finishedAtUtc: finIso, expiresAtUtc: expIso })
        );
        const cryptoMod = await import('node:crypto');
        const pinHash8 = cryptoMod.createHash('sha256').update('pinproj-20261231-010000-bb3344', 'utf8').digest('hex').slice(0, 8);
        const otherHash8 = cryptoMod.createHash('sha256').update('other-pin-dir', 'utf8').digest('hex').slice(0, 8);
        fs.writeFileSync(
          path.join(testLocksDir, `pin-${userKey}-${pinHash8}.json`),
          JSON.stringify({ schemaVersion: 1, kind: 'pin', userKey, runDir: 'PinProj-20261231-010000-bb3344', project: 'PinProj', pinnedAt: finIso })
        );
        fs.writeFileSync(
          path.join(testLocksDir, `pin-other_999-${otherHash8}.json`),
          JSON.stringify({ schemaVersion: 1, kind: 'pin', userKey: 'other_999', runDir: 'other-pin-dir', project: 'OtherPinned', pinnedAt: finIso })
        );

        const configStore = createConfigStore({ dataDir: fx.handle.dataDir, psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'), useInProcessMutexOnly: true });
        const cfgObj = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024 },
        };
        fs.writeFileSync(configStore.configPath, JSON.stringify(cfgObj));

        const scanner = createScanner({
          dataDir: fx.handle.dataDir,
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          binDir: path.join(fx.handle.dataDir, 'bin'),
          configStore,
          probeSystem: async () => ({ aimToolkit: { installed: true, version: '20260420' }, aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }], freeDriveLetters: [] }),
          getCcacheStats: async () => {
            ccacheStatsCalls++;
            return { available: true, cacheSizeMB: 1, maxSizeMB: 1024, hits: 5, misses: 1, totalLookups: 6, hitRate: 83.3 };
          },
        });
        const ccInfo = { installed: true, path: 'mock-ccache.exe', version: '4.10', source: 'config' };

        // Cold scan with skipBuildsScan: true & skipCcacheStats: true MUST still run full scan when cache is cold!
        const coldRes = await scanner.discoverAndScanRamDisk(cfgObj, ccInfo, { skipBuildsScan: true, skipCcacheStats: true });
        assert.equal(ccacheStatsCalls, 1, 'Cold scan must not skip ccacheStats');
        assert.equal(coldRes.scan.builds.length, 2, 'Cold scan must not skip builds scan');
        assert.equal(coldRes.scan.builds.find((b) => b.projectKey === 'RepoG\\wt1')?.hasManualGuide, true);
        assert.equal(coldRes.scan.builds.find((b) => b.projectKey === 'RepoN\\wt1')?.hasManualGuide, false);

        // Verify single-pass tests[] fields & unlockedTestsBytes excluding pinned runs
        const failItem = coldRes.scan.tests.find((t) => t.runDir === 'FailProj-20261231-010000-aa1122');
        const pinItem = coldRes.scan.tests.find((t) => t.runDir === 'PinProj-20261231-010000-bb3344');
        const looseItem = coldRes.scan.tests.find((t) => t.runDir === 'loose.tmp');
        const otherPinItem = coldRes.scan.tests.find((t) => t.runDir === 'other-pin-dir');
        assert.equal(failItem?.isDirectory, true);
        assert.equal(failItem?.status, 'failed');
        assert.equal(failItem?.exitCode, 3);
        assert.equal(failItem?.expiresAt, expIso);
        assert.equal(pinItem?.isDirectory, true);
        assert.equal(pinItem?.pinned, true);
        assert.equal(pinItem?.running, false);
        assert.equal(pinItem?.status, 'pinned');
        assert.equal(pinItem?.expiresAt, null);
        assert.equal(looseItem?.isDirectory, false);
        assert.equal(looseItem?.expiresAt, null);
        assert.equal(otherPinItem?.currentUser, false);
        assert.equal(otherPinItem?.pinned, true);
        assert.equal(otherPinItem?.running, false);
        assert.equal(otherPinItem?.status, 'pinned');
        assert.ok(coldRes.scan.unlockedTestsBytes < coldRes.scan.testsBytes, 'unlockedTestsBytes must exclude pinned run bytes');

        // Warm scan with skipBuildsScan: true & skipCcacheStats: true skips ccacheStats & builds walk while re-projecting fresh buildLocksByKey!
        const bLocksDir = path.join(buildWithGuide, '.build-locks');
        fs.mkdirSync(bLocksDir, { recursive: true });
        fs.writeFileSync(
          path.join(bLocksDir, `${process.pid}-133500000000000000-build-aabbccdd.json`),
          JSON.stringify({ pid: process.pid, startFileTimeUtc: '133500000000000000', kind: 'build', command: 'pio run' })
        );
        const scannerWithPidMock = createScanner({
          dataDir: fx.handle.dataDir,
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          binDir: path.join(fx.handle.dataDir, 'bin'),
          configStore,
          probeSystem: async () => ({ aimToolkit: { installed: true, version: '20260420' }, aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }], freeDriveLetters: [] }),
          getCcacheStats: async () => {
            ccacheStatsCalls++;
            return { available: true, cacheSizeMB: 1, maxSizeMB: 1024, hits: 5, misses: 1, totalLookups: 6, hitRate: 83.3 };
          },
          resolveProcessStartTimes: async () => new Map([[process.pid, '133500000000000000']]),
        });
        await scannerWithPidMock.discoverAndScanRamDisk(cfgObj, ccInfo, { skipBuildsScan: false, skipCcacheStats: false });
        const statsBeforeWarmSkip = ccacheStatsCalls;
        // Remove RepoN\wt1 on disk; warm skipBuildsScan must reuse cached builds list AND still re-project fresh buildLocksByKey!
        deleteDirectorySafe(buildNoGuide);
        const warmSkipRes = await scannerWithPidMock.discoverAndScanRamDisk(cfgObj, ccInfo, { skipBuildsScan: true, skipCcacheStats: true });
        assert.equal(ccacheStatsCalls, statsBeforeWarmSkip, 'Warm skipCcacheStats: true must skip getCcacheStats');
        assert.equal(warmSkipRes.scan.builds.length, 2, 'Warm skipBuildsScan: true must reuse cached builds');
        const reprojectedBuild = warmSkipRes.scan.builds.find((b) => b.projectKey === 'RepoG\\wt1');
        assert.equal(reprojectedBuild?.locked, true, 'Warm skipBuildsScan must re-project fresh buildLocksByKey');
        assert.equal(reprojectedBuild?.hasBuildLock, true);

        // ipc.onNotifyBurst must pass allowNetwork: false (zero outbound fetch calls even with cold advisory/release cache)
        const fxNet = await createIsolatedFixture({
          mountSubst: true,
          disableAdvisoryFetch: false,
          fetchImpl: async () => {
            networkFetchCount++;
            return { ok: false, status: 500 };
          },
        });
        try {
          const seqBefore = (await fxNet.apiPost('/api/state', { cached: true })).json.seq;
          const burstBefore = networkFetchCount;
          const streamWait = fxNet.apiPost('/api/stream', { sinceSeq: seqBefore, waitMs: 4000 });
          await new Promise((r) => setTimeout(r, 50));
          const notifyRes = await fxNet.ipcNotify({ event: 'test-lock-change', project: 'IpcNet', state: 'idle' });
          assert.equal(notifyRes.status, 200);
          const streamDone = await streamWait;
          assert.equal(streamDone.json.changed, true);
          assert.equal(networkFetchCount, burstBefore, 'ipc.onNotifyBurst must pass allowNetwork: false and never trigger outbound network fetches');
        } finally {
          await fxNet.cleanup();
        }
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '11. P1-1 psWorker detect-env forwarding, mtime/length invalidation, queueTail recycle, fast read-only stop/abort & scanner cold/warm policy',
    fn: async () => {
      const tmpRoot = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'crb-p1-1-unit-')));
      const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
      const dataDir = path.join(tmpRoot, 'data');
      const roDir = path.join(tmpRoot, 'ro-lib');
      const catPath = path.join(tmpRoot, 'trusted-aim-releases.json');
      fs.mkdirSync(dataDir, { recursive: true });
      fs.mkdirSync(roDir, { recursive: true });
      fs.writeFileSync(
        catPath,
        JSON.stringify({ schemaVersion: 1, catalogVersion: 1, defaultVersion: '20260420', releases: {} }),
        'utf8'
      );

      const writeStubModules = (driveLetter) => {
        fs.writeFileSync(path.join(roDir, 'AimReadOnlyCommon.ps1'), '# stub common\n', 'utf8');
        fs.writeFileSync(
          path.join(roDir, 'AimDiscovery.ps1'),
          [
            'function Get-CrbEnvironmentDiscovery {',
            '  param([string]$TempRelPath = "", [string]$ActiveDriveLetter = "")',
            '  [pscustomobject]@{',
            '    aimInstalled = $true; aimVersion = "20260420"; phdskmntStatus = "Running"; rebootPending = $false;',
            '    aimDisks = @(); defenderAvailable = $true; freeDriveLetters = @("X", "Y");',
            `    recommendedDriveLetter = "${driveLetter}"; recommendedSizeGB = 4; maxStaticSizeGB = 8; totalVisibleMemoryGB = 16.0;`,
            '    tempRelSeen = $TempRelPath; activeSeen = $ActiveDriveLetter',
            '  }',
            '}',
          ].join('\n'),
          'utf8'
        );
        fs.writeFileSync(
          path.join(roDir, 'AimTrust.ps1'),
          [
            'function Get-AimTrustInspection {',
            '  param([string]$CatalogPath = "")',
            '  [ordered]@{ status = "verified"; catalogPath = $CatalogPath }',
            '}',
          ].join('\n'),
          'utf8'
        );
      };

      writeStubModules('X');
      const wLive = createPsWorker({ psDir, dataDir });
      try {
        // 11a. detect-env via persistent worker + readOnlyLibDir/authoritativeCatalogPath forwarding
        const det1 = await wLive.invoke('detect-env', {
          readOnlyLibDir: roDir,
          authoritativeCatalogPath: catPath,
          tempRelPath: 'work\\temp',
          activeDriveLetter: 'R',
        });
        assert.equal(det1.aimToolkit?.installed, true);
        assert.equal(det1.aimToolkit?.version, '20260420');
        assert.equal(det1.aimToolkit?.trust?.catalogPath, catPath);
        assert.equal(det1.recommendedDriveLetter, 'X');
        assert.equal(det1.recommendedSizeGB, 4);
        assert.equal(det1.maxStaticSizeGB, 8);
        assert.equal(det1.totalVisibleMemoryGB, 16);
        assert.deepEqual(det1.freeDriveLetters, ['X', 'Y']);
        const pid1 = wLive.getPid();
        assert.ok(pid1);

        // Second call reuses same worker PID
        const det1b = await wLive.invoke('detect-env', {
          readOnlyLibDir: roDir,
          authoritativeCatalogPath: catPath,
        });
        assert.equal(det1b.recommendedDriveLetter, 'X');
        assert.equal(wLive.getPid(), pid1);

        // 11b. mtime/length change on AimDiscovery.ps1 invalidates script-scope module cache on same PID
        writeStubModules('Y');
        const futureSec = Date.now() / 1000 + 5;
        fs.writeFileSync(
          path.join(roDir, 'AimDiscovery.ps1'),
          fs.readFileSync(path.join(roDir, 'AimDiscovery.ps1'), 'utf8') + '# cache-bust-extra\n',
          'utf8'
        );
        fs.utimesSync(path.join(roDir, 'AimDiscovery.ps1'), futureSec, futureSec);
        const det2 = await wLive.invoke('detect-env', {
          readOnlyLibDir: roDir,
          authoritativeCatalogPath: catPath,
        });
        assert.equal(wLive.getPid(), pid1, 'Module cache invalidation must reuse existing worker PID');
        assert.equal(det2.recommendedDriveLetter, 'Y', 'Updated AimDiscovery.ps1 must be re-dot-sourced when mtime/length changes');

        // 11c. queueTail-serialized recycle() lets queued config-rmw finish, then spawns fresh PID
        const cfgFile = path.join(dataDir, 'config-recycle.json');
        const cfgPromise = wLive.invoke('config-rmw', { configPath: cfgFile, content: '{"recycled":true}\n' });
        const recyclePromise = wLive.recycle();
        const detAfterRecyclePromise = wLive.invoke('detect-env', {
          readOnlyLibDir: roDir,
          authoritativeCatalogPath: catPath,
        });
        const [cfgRes, , det3] = await Promise.all([cfgPromise, recyclePromise, detAfterRecyclePromise]);
        assert.equal(cfgRes.ok, true);
        assert.equal(fs.readFileSync(cfgFile, 'utf8'), '{"recycled":true}\n');
        assert.equal(det3.recommendedDriveLetter, 'Y');
        const pid2 = wLive.getPid();
        assert.ok(pid2 && pid2 !== pid1, 'recycle() must cause subsequent invoke to spawn a fresh worker PID');

        // 11d. Fast stop() on idle/read-only worker & AbortSignal across ensureWorkerReady/sendRequestToWorker
        const { EventEmitter } = await import('node:events');
        const { PassThrough } = await import('node:stream');
        let fbCount = 0;
        let fakeMode = 'ready-slow-op';
        const makeFake = () => {
          const child = new EventEmitter();
          child.pid = 61000;
          child.stdin = new PassThrough();
          child.stdout = new PassThrough();
          child.stderr = new PassThrough();
          child.kill = () => {
            setTimeout(() => child.emit('exit', 1, null), 5);
          };
          if (fakeMode !== 'hang-ready') {
            setTimeout(() => child.stdout.write('{"ready":true}\n'), 0);
          }
          let buf = '';
          child.stdin.on('data', (chunk) => {
            buf += chunk.toString('utf8');
            let idx;
            while ((idx = buf.indexOf('\n')) !== -1) {
              const raw = buf.slice(0, idx).trim();
              buf = buf.slice(idx + 1);
              if (!raw) continue;
              const req = JSON.parse(raw);
              const delay = fakeMode === 'mutating-finish' ? 60 : 5000;
              const t = setTimeout(() => {
                if (!child.stdout.destroyed) {
                  child.stdout.write(JSON.stringify({ id: req.id, ok: true, result: { ok: true } }) + '\n');
                }
              }, delay);
              t.unref?.();
            }
          });
          return child;
        };

        // Fast stop on idle worker
        fakeMode = 'ready-slow-op';
        const wIdleStop = createPsWorker({
          psDir,
          dataDir,
          stopGraceMs: 3000,
          spawnImpl: makeFake,
          runPowerShellJsonImpl: async () => {
            fbCount++;
            return {};
          },
        });
        const abortEarly = new AbortController();
        abortEarly.abort();
        await assert.rejects(
          () => wIdleStop.invoke('detect-env', {}, { signal: abortEarly.signal }),
          (e) => e?.name === 'AbortError'
        );

        // Abort during sendRequestToWorker (read-only) -> immediate AbortError, no fallback
        const abortInFlight = new AbortController();
        const inFlightP = wIdleStop.invoke('detect-env', {}, { signal: abortInFlight.signal });
        await new Promise((r) => setTimeout(r, 20));
        abortInFlight.abort();
        await assert.rejects(() => inFlightP, (e) => e?.name === 'AbortError');
        assert.equal(fbCount, 0);

        // Abort during ensureWorkerReady -> immediate AbortError, no fallback
        fakeMode = 'hang-ready';
        const abortReady = new AbortController();
        const readyHangP = wIdleStop.invoke('detect-env', {}, { signal: abortReady.signal });
        await new Promise((r) => setTimeout(r, 20));
        abortReady.abort();
        await assert.rejects(() => readyHangP, (e) => e?.name === 'AbortError');
        assert.equal(fbCount, 0);

        // Fast stop() while read-only detect-env is in flight completes well under stopGraceMs (3000ms)
        fakeMode = 'ready-slow-op';
        const wReadOnlyStop = createPsWorker({
          psDir,
          dataDir,
          stopGraceMs: 3000,
          spawnImpl: makeFake,
          runPowerShellJsonImpl: async () => {
            fbCount++;
            return {};
          },
        });
        const slowDetP = wReadOnlyStop.invoke('detect-env', {});
        await new Promise((r) => setTimeout(r, 20));
        const tStop0 = Date.now();
        await wReadOnlyStop.stop();
        const stopElapsed = Date.now() - tStop0;
        assert.ok(stopElapsed < 1000, `Read-only stop() should abort quickly, took ${stopElapsed}ms`);
        await assert.rejects(() => slowDetP);
        assert.equal(fbCount, 0);
        await wIdleStop.stop();

        // Mutating config-rmw still completes gracefully on stop()
        fakeMode = 'mutating-finish';
        const wMutStop = createPsWorker({
          psDir,
          dataDir,
          stopGraceMs: 2000,
          spawnImpl: makeFake,
        });
        const mutP = wMutStop.invoke('config-rmw', { configPath: cfgFile, content: '{}' });
        await new Promise((r) => setTimeout(r, 10));
        await wMutStop.stop();
        assert.deepEqual(await mutP, { ok: true });

        // 11e. scanner.mjs empty {} rejection, cold error propagation vs warm preservation, and onProbeCompleted
        const cfgStoreUnit = createConfigStore({ dataDir, psDir, useInProcessMutexOnly: true });
        fs.writeFileSync(
          cfgStoreUnit.configPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'dormant',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: null, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        let probeCompletedCount = 0;
        let probeMode = 'empty';
        let updateCalls = 0;
        const wrappedStore = {
          ...cfgStoreUnit,
          updateConfigAtomic: async (fn) => {
            updateCalls++;
            return cfgStoreUnit.updateConfigAtomic(fn);
          },
        };
        const scUnit = createScanner({
          dataDir,
          psDir,
          binDir: path.join(tmpRoot, 'bin'),
          configStore: wrappedStore,
          onProbeCompleted: () => {
            probeCompletedCount++;
          },
          probeSystem: async () => {
            if (probeMode === 'empty') return {};
            if (probeMode === 'fail') throw new Error('simulated detect-env outage');
            return {
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [],
              defenderAvailable: false,
              freeDriveLetters: ['R'],
              recommendedDriveLetter: 'R',
              recommendedSizeGB: 4,
              maxStaticSizeGB: 8,
              totalVisibleMemoryGB: 8,
            };
          },
        });

        await assert.rejects(() => scUnit.detectSystemEnvironment(), /Empty or invalid detect-env response/);
        assert.match(scUnit.getLastProbeError()?.message || '', /Empty or invalid/);
        assert.equal(scUnit.getCachedSystemProbe(), null);
        assert.equal(probeCompletedCount, 0);

        // Cold failure in discoverAndScanRamDisk rethrows without running updateConfigAtomic
        probeMode = 'fail';
        await assert.rejects(
          () => scUnit.discoverAndScanRamDisk(cfgStoreUnit.readConfigSync(), { installed: false }),
          /simulated detect-env outage/
        );
        assert.equal(updateCalls, 0, 'Cold probe failure must rethrow before updateConfigAtomic');
        assert.match(scUnit.getLastProbeError()?.message || '', /simulated detect-env outage/);

        // Healthy probe populates cache, clears lastProbeError, fires onProbeCompleted
        probeMode = 'ok';
        const warmRes = await scUnit.discoverAndScanRamDisk(cfgStoreUnit.readConfigSync(), { installed: false });
        assert.equal(warmRes.scan.mounted, false);
        assert.equal(scUnit.getLastProbeError(), null);
        assert.equal(probeCompletedCount, 1);
        const warmProbeRef = scUnit.getCachedSystemProbe();

        // Warm failure preserves cachedSystemProbe, records lastProbeError, stays non-fatal
        probeMode = 'fail';
        const afterWarmFail = await scUnit.discoverAndScanRamDisk(cfgStoreUnit.readConfigSync(), { installed: false });
        assert.equal(afterWarmFail.scan.mounted, false);
        assert.equal(scUnit.getCachedSystemProbe(), warmProbeRef, 'Warm probe failure must preserve cachedSystemProbe');
        assert.match(scUnit.getLastProbeError()?.message || '', /simulated detect-env outage/);
      } finally {
        await wLive.stop();
        deleteDirectorySafe(tmpRoot);
      }
    },
  },

  {
    name: '12. P0-3 mid-detect-env PS abort via shutdownSignal & bootMutexTimer non-re-arm after abort/stopBootMutexWatcher',
    fn: async (t) => {
      const { EventEmitter } = await import('node:events');
      const { PassThrough } = await import('node:stream');
      const tmpRoot = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'crb-p0-3-scanner-')));
      const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
      const dataDir = path.join(tmpRoot, 'data');
      fs.mkdirSync(dataDir, { recursive: true });

      const cfgStore = createConfigStore({ dataDir, psDir, useInProcessMutexOnly: true });
      fs.writeFileSync(
        cfgStore.configPath,
        JSON.stringify({
          schemaVersion: 1,
          state: 'dormant',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: null, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        })
      );

      // 12a. Mid-detect-env PS abort via shutdownSignal (both startup and in-flight) without fallback/respawn
      for (const mode of ['hang-startup', 'hang-inflight']) {
        const ctrl = new AbortController();
        let spawnCalls = 0;
        let fallbackCalls = 0;
        let workerReadySent = false;
        let detectReqReceived = false;

        const spawnImpl = () => {
          spawnCalls += 1;
          const child = new EventEmitter();
          child.pid = 62000 + spawnCalls;
          child.stdin = new PassThrough();
          child.stdout = new PassThrough();
          child.stderr = new PassThrough();
          child.kill = () => {
            setTimeout(() => child.emit('exit', 1, null), 5);
          };
          if (mode === 'hang-inflight') {
            setTimeout(() => {
              workerReadySent = true;
              child.stdout.write('{"ready":true}\n');
            }, 0);
          }
          child.stdin.on('data', (chunk) => {
            const text = chunk.toString('utf8');
            if (text.includes('"detect-env"')) {
              detectReqReceived = true;
            }
          });
          return child;
        };

        const wAbort = createPsWorker({
          psDir,
          dataDir,
          spawnImpl,
          runPowerShellJsonImpl: async () => {
            fallbackCalls += 1;
            return { aimToolkit: { installed: false }, aimDisks: [], freeDriveLetters: ['R'] };
          },
        });
        const scAbort = createScanner({
          dataDir,
          psDir,
          binDir: path.join(tmpRoot, 'bin'),
          configStore: cfgStore,
          psWorker: wAbort,
          shutdownSignal: ctrl.signal,
        });

        try {
          const detP = scAbort.detectSystemEnvironment();
          const deadline = Date.now() + 2000;
          while (Date.now() < deadline) {
            if (mode === 'hang-startup' && spawnCalls === 1) break;
            if (mode === 'hang-inflight' && workerReadySent && detectReqReceived) break;
            await new Promise((r) => setTimeout(r, 10));
          }
          assert.equal(spawnCalls, 1);
          if (mode === 'hang-inflight') {
            assert.equal(detectReqReceived, true, 'detect-env request must have been dispatched before abort');
          }

          ctrl.abort();
          await assert.rejects(() => detP, (err) => err?.name === 'AbortError');
          assert.equal(fallbackCalls, 0, `${mode}: aborted detect-env must not fall back to cold PS`);
          assert.equal(spawnCalls, 1, `${mode}: aborted detect-env must not respawn cold PS`);
          assert.equal(scAbort.getCachedSystemProbe(), null);

          // Subsequent call after abort rejects immediately without spawning or falling back
          await assert.rejects(() => scAbort.detectSystemEnvironment(), (err) => err?.name === 'AbortError');
          assert.equal(fallbackCalls, 0);
          assert.equal(spawnCalls, 1);
        } finally {
          await wAbort.stop();
        }
      }

      // Warm cache in scanner must still rethrow AbortError (never swallow shutdown abort)
      {
        const ctrlWarm = new AbortController();
        let probeStep = 0;
        const scWarm = createScanner({
          dataDir,
          psDir,
          binDir: path.join(tmpRoot, 'bin'),
          configStore: cfgStore,
          shutdownSignal: ctrlWarm.signal,
          probeSystem: async ({ signal }) => {
            probeStep += 1;
            if (probeStep === 1) {
              return {
                aimToolkit: { installed: true, version: '20260420', rebootPending: false },
                aimDisks: [],
                defenderAvailable: false,
                freeDriveLetters: ['R'],
                recommendedDriveLetter: 'R',
              };
            }
            ctrlWarm.abort();
            assert.equal(signal?.aborted, true);
            throw Object.assign(new Error('aborted'), { name: 'AbortError' });
          },
        });
        await scWarm.discoverAndScanRamDisk(cfgStore.readConfigSync(), { installed: false });
        assert.ok(scWarm.getCachedSystemProbe());
        await assert.rejects(
          () => scWarm.discoverAndScanRamDisk(cfgStore.readConfigSync(), { installed: false }),
          (err) => err?.name === 'AbortError'
        );
      }

      // 12b. bootMutexTimer does not re-arm after shutdownSignal.abort() or stopBootMutexWatcher()
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const activeCfg = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };
        const fxCfgStore = createConfigStore({ dataDir: fx.handle.dataDir, psDir, useInProcessMutexOnly: true });
        fs.writeFileSync(fxCfgStore.configPath, JSON.stringify(activeCfg));

        for (const stopMode of ['abort-in-tick', 'stop-in-tick', 'abort-before-tick']) {
          const ctrl = new AbortController();
          let probeCalls = 0;
          let settledCalls = 0;
          let timer500Count = 0;
          const origSetTimeout = globalThis.setTimeout;
          const timerSpy = t.mock.method(globalThis, 'setTimeout', (fn, delay, ...rest) => {
            if (delay === 500) timer500Count += 1;
            return origSetTimeout(fn, delay, ...rest);
          });

          let scannerRef = null;
          try {
            scannerRef = createScanner({
              dataDir: fx.handle.dataDir,
              psDir,
              binDir: path.join(fx.handle.dataDir, 'bin'),
              configStore: fxCfgStore,
              shutdownSignal: ctrl.signal,
              probeSystem: async () => ({
                aimToolkit: { installed: true, version: '20260420', rebootPending: false },
                aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
                defenderAvailable: false,
                freeDriveLetters: [],
              }),
              probeProvisionerMutex: async () => {
                probeCalls += 1;
                if (probeCalls === 1) {
                  return { held: true, abandoned: false, unverified: false };
                }
                if (stopMode === 'abort-in-tick') {
                  ctrl.abort();
                  return { held: true, abandoned: false, unverified: false };
                }
                if (stopMode === 'stop-in-tick') {
                  scannerRef.stopBootMutexWatcher();
                  return { held: false, abandoned: false, unverified: false };
                }
                return { held: true, abandoned: false, unverified: false };
              },
              onBootMutexSettled: () => {
                settledCalls += 1;
              },
            });

            await scannerRef.discoverAndScanRamDisk(activeCfg, { installed: false });
            assert.equal(probeCalls, 1);
            assert.equal(timer500Count, 1, `${stopMode}: initial bootMutexTimer must arm once`);

            if (stopMode === 'abort-before-tick') {
              ctrl.abort();
            }

            await new Promise((r) => origSetTimeout(r, 700));
            assert.equal(timer500Count, 1, `${stopMode}: bootMutexTimer must NOT re-arm after abort/stopBootMutexWatcher`);
            assert.equal(settledCalls, 0, `${stopMode}: onBootMutexSettled must not fire after abort/stopBootMutexWatcher`);
            if (stopMode === 'abort-before-tick') {
              assert.equal(probeCalls, 1, 'abort-before-tick must skip mutex probe on timer callback');
            } else {
              assert.equal(probeCalls, 2, `${stopMode}: probe must not continue polling after initial tick`);
            }
          } finally {
            scannerRef?.stopBootMutexWatcher();
            timerSpy.mock.restore();
          }
        }
      } finally {
        await fx.cleanup();
        deleteDirectorySafe(tmpRoot);
      }
    },
  },
], { salt: 'crb-sidecar-state-locks' });
