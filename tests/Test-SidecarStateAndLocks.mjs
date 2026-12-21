import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { execFileSync, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import {
  REPO_ROOT,
  getProcessStartFileTimeUtc,
  createIsolatedFixture,
  createAppJsHarness,
  parseHtmlDom,
} from './lib/sidecarFixture.mjs';
import { startManager, deleteDirectorySafe } from '../sidecars/manager/main.mjs';
import {
  extractLockMetadataFromFile,
  scanLocks,
  pruneDeadLocks,
  formatLockConflict,
} from '../sidecars/manager/locks.mjs';

const execFileAsync = promisify(execFileSync);

test('1. locks.mjs pure read-only scanLocks, pruneDeadLocks, new/legacy lock names & fail-closed AccessDenied', async () => {
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-locks-unit-'));
  const childProcs = [];
  try {
    const sleeper = spawn('powershell.exe', ['-NoProfile', '-Command', 'Start-Sleep -Seconds 60'], { windowsHide: true });
    childProcs.push(sleeper);
    const liveFt = getProcessStartFileTimeUtc(sleeper.pid);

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
    for (const p of childProcs) { try { p.kill(); } catch {} }
    deleteDirectorySafe(tmpRoot);
  }
});

test('2. Active dashboard usage bar, pure scanLocks on /api/state, prune on mutating action & AccessDenied 409', async () => {
  let injectAccessDenied = false;
  const childProcs = [];
  const sleeper = spawn('powershell.exe', ['-NoProfile', '-Command', 'Start-Sleep -Seconds 60'], { windowsHide: true });
  childProcs.push(sleeper);
  const liveFt = getProcessStartFileTimeUtc(sleeper.pid);

  const fx = await createIsolatedFixture({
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

  try {
    const projDir = path.join(fx.workRoot, 'ProjScan');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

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
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(wtLibEnv, 'BigLib'), poolLib], { windowsHide: true });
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
    for (const p of childProcs) { try { p.kill(); } catch {} }
    await fx.cleanup();
  }
});

test('3. plugins/ scanning, TOCTOU race, clear-caches/clear-pooled-deps, /ipc/notify 401/413 & /api/stream waitMs:0', async () => {
  let injectRaceOnScan = false;
  let observedPendingDuringScan = false;
  let racePluginLocksDir = null;
  const childProcs = [];

  const sleeper = spawn('powershell.exe', ['-NoProfile', '-Command', 'Start-Sleep -Seconds 60'], { windowsHide: true });
  childProcs.push(sleeper);
  const liveFt = getProcessStartFileTimeUtc(sleeper.pid);

  let fx;
  fx = await createIsolatedFixture({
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

  try {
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
    fs.mkdirSync(path.join(ramRoot, 'temp', 'ccache'), { recursive: true });
    fs.writeFileSync(path.join(ramRoot, 'temp', 'junk.tmp'), 'j');
    fs.writeFileSync(path.join(ramRoot, 'temp', 'ccache', 'tmp.o'), 't');

    const poolItem = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'P1', 'h1', 'esp01', 'LibX');
    const buildLibEnv = path.join(ramRoot, 'builds', 'P1', 'wt1', '.pio', 'libdeps', 'esp01');
    fs.mkdirSync(poolItem, { recursive: true });
    fs.writeFileSync(path.join(poolItem, 'x.h'), '//x');
    fs.mkdirSync(buildLibEnv, { recursive: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(buildLibEnv, 'LibX'), poolItem], { windowsHide: true });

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
    assert.equal(fs.existsSync(path.join(ramRoot, 'temp', 'junk.tmp')), false);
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
    for (const p of childProcs) { try { p.kill(); } catch {} }
    await fx.cleanup();
  }
});

test('4. Startup reconcilePendingJobOnStartup & live provisioner mutex resumption', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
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
      registerSignalHandlers: false,
      disableAutoScan: true,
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
      registerSignalHandlers: false,
      disableAutoScan: true,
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
      for (let i = 0; i < 40; i++) {
        await new Promise((r) => setTimeout(r, 250));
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
});

test('5. Web UI DOM, unpinned controls, stale snap.seq drop, SSR hydration & fast cached /api/state', async () => {
  // 5a. HTML structural DOM checks (no brittle attribute-order regexes)
  const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
  const dom = parseHtmlDom(indexHtml);
  const mainEl = dom.findAll((n) => n.tag === 'main')[0];
  const dockEl = dom.getById('floating-dock');
  assert.ok(mainEl && dockEl);
  assert.equal(dom.getById('toast-banner'), null, '#toast-banner must be retired');
  assert.equal(dom.getById('dock-error-popover'), null, '#dock-error-popover must be retired');
  assert.equal(dockEl.isDescendantOf(mainEl), false, '#floating-dock must live outside <main>');
  assert.equal(dockEl.classes.has('hidden'), true);
  assert.equal(dom.getById('status-badge').classes.has('hidden'), true);
  assert.equal(dom.getById('settings-sticky-footer').classes.has('hidden'), true);
  assert.equal(dom.getById('global-error-banner'), null);
  assert.equal(dom.getById('job-progress-card'), null);
  assert.deepEqual(
    dockEl.children.map((c) => c.id),
    ['rebuild-modal', 'aim-trust-modal', 'dock-job-popover', 'settings-sticky-footer'],
    '#floating-dock children must be ordered top-to-bottom: #rebuild-modal -> #aim-trust-modal -> #dock-job-popover -> #settings-sticky-footer'
  );
  assert.equal(dom.getById('dock-job-phase-text'), null, '#dock-job-phase-text must be replaced by append-only log box');
  const jobPopEl = dom.getById('dock-job-popover');
  assert.equal(jobPopEl.attrs.role, 'status');
  for (const jobChildId of ['dock-job-log-output', 'dock-job-autoclose-track', 'dock-job-autoclose-bar', 'btn-dismiss-dock-job']) {
    const jc = dom.getById(jobChildId);
    assert.ok(jc && jc.isDescendantOf(jobPopEl), `#${jobChildId} must be nested inside #dock-job-popover`);
  }
  const stylesCss = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'styles.css'), 'utf8');
  assert.match(stylesCss, /\.floating-dock\s*\{[^}]*max-height:\s*calc\(100vh - 60px\)/s);
  assert.match(stylesCss, /\.dock-job-popover\s*\{[^}]*flex-shrink:\s*0/s);
  assert.match(stylesCss, /\.dock-job-popover\s*\{[^}]*position:\s*relative/s);
  assert.match(stylesCss, /\.dock-job-popover\s*\{[^}]*overflow:\s*hidden/s);
  assert.match(stylesCss, /\.dock-job-autoclose-track\s*\{[^}]*position:\s*absolute/s);
  assert.match(stylesCss, /\.dock-job-autoclose-track\s*\{[^}]*height:\s*3px/s);
  assert.match(stylesCss, /\.dock-job-popover\.is-awaiting\s*\{/);
  assert.match(stylesCss, /\.dock-job-popover\.is-complete\.is-cancelled\s*\{/);
  assert.match(stylesCss, /\.dock-job-popover\.is-error\s*\{/);
  assert.match(stylesCss, /\.dock-job-popover\.is-compact\s+\.job-log\s*\{/);
  assert.match(stylesCss, /\.job-log\s*\{[^}]*height:\s*calc\(5 \* 1\.45em \+ 14px\)/s);
  assert.match(stylesCss, /\.job-log\s*\{[^}]*overflow-x:\s*hidden/s);
  assert.match(stylesCss, /\.job-log\s*\{[^}]*white-space:\s*pre-wrap/s);
  assert.match(stylesCss, /\.dock-job-popover\.is-autoclose-running\s+\.dock-job-autoclose-bar/);
  assert.match(stylesCss, /\.dock-job-popover\.is-autoclose-paused\s+\.dock-job-autoclose-bar/);
  assert.equal(/\.dock-error-popover\b|\.toast\b/.test(stylesCss), false, 'Retired .dock-error-popover / .toast styles must be removed');
  const appJsSrc = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'app.js'), 'utf8');
  assert.equal(/\b(showDockError|clearDockError|showToast)\b|dock-error-popover|toast-banner/.test(appJsSrc), false, 'Retired dock-error-popover / toast-banner references must be removed from app.js');
  for (const removedId of [
    'inst-allow-unpinned',
    'unmounted-allow-unpinned',
    'reboot-allow-unpinned',
    'set-update-allow-unpinned',
    'rebuild-allow-unpinned',
    'unmounted-unpinned-wrap',
    'reboot-unpinned-wrap',
  ]) {
    assert.equal(dom.getById(removedId), null, `Legacy v1.2.0 element #${removedId} must be removed`);
  }
  for (const reqId of [
    'btn-finish-post-reboot-mount',
    'inst-aim-source',
    'inst-local-aim-wrap',
    'inst-local-aim',
    'inst-aim-source-warning',
    'set-update-unpinned-wrap',
    'set-update-confirm-unpinned',
    'aim-trust-modal',
    'aim-trust-modal-title',
    'aim-trust-summary',
    'aim-trust-detail',
    'aim-trust-diff-heading',
    'aim-trust-diff-list',
    'aim-trust-options',
    'aim-trust-disks-warning',
    'aim-trust-force-dismount-wrap',
    'aim-trust-force-dismount',
    'btn-confirm-aim-trust',
    'btn-confirm-aim-trust-label',
    'btn-cancel-aim-trust',
  ]) {
    assert.ok(dom.getById(reqId), `index.html must define #${reqId}`);
  }
  assert.equal(dom.getById('rebuild-trust-section'), null, 'Legacy inline #rebuild-trust-section must be unified into #aim-trust-modal');
  assert.equal(dom.getById('aim-trust-confirm-check'), null, '#aim-trust-confirm-check must be replaced by two-click proceed button');
  assert.equal(dom.getById('aim-trust-confirm-label'), null, '#aim-trust-confirm-label must be removed');
  assert.equal(dom.getById('btn-confirm-aim-trust').classes.has('clear-audit-btn'), true, '#btn-confirm-aim-trust must use two-click .clear-audit-btn');
  assert.equal(indexHtml.includes('<summary>Advanced</summary>'), true, 'Advanced details summary must not repeat AIM Toolkit Source');
  assert.equal(indexHtml.includes('Advanced (AIM Toolkit Source)'), false, 'Legacy redundant Advanced summary must be removed');
  assert.equal(dom.getById('aim-trust-modal-title').innerHtml().trim(), 'Verify AIM Toolkit');
  assert.equal(dom.getById('aim-trust-diff-heading').innerHtml().trim(), 'Changed Files');
  assert.equal(dom.getById('rebuild-modal').innerHtml().includes('aim_ll.exe -D'), false, '#rebuild-modal must not mention aim_ll.exe -D');
  assert.equal(dom.getById('aim-trust-modal').innerHtml().includes('aim_ll.exe -D'), false, '#aim-trust-modal must not mention aim_ll.exe -D');
  assert.equal(dom.getById('inst-local-aim').isDescendantOf(dom.getById('install-form-card')), true, '#inst-local-aim must stay inside Dormant #install-form-card');
  assert.equal(dom.getById('inst-local-aim').isDescendantOf(dom.getById('view-settings')), false, '#inst-local-aim must not be inside Settings');
  const checkFields = dom.findAll((n) => n.classes.has('field-row') && n.classes.has('check-field'));
  assert.ok(checkFields.length >= 5);
  for (const cf of checkFields) {
    assert.equal(cf.innerHtml().includes('mod-pill'), false, `Checkbox field must not contain .mod-pill: ${cf.innerHtml()}`);
  }

  // 5b. app.js VM checks: dirty form, stale snap.seq drop, group-box toggle, rebuild modal & low-space warn
  const h = await createAppJsHarness();
  await h.getEl('btn-settings').dispatch('click');
  assert.equal(h.getEl('set-ccache-max').value, '2048');

  h.getEl('set-ccache-max').value = '4096';
  await h.getEl('set-ccache-max').dispatch('input');
  assert.equal(h.fieldRows.get('build.ccacheMaxSizeMB').classList.contains('is-dirty'), true);

  // Incoming higher-seq snapshot preserves dirty draft
  const snap2 = { ...h.getSnap(), seq: 2, config: { ...h.getSnap().config, build: { ...h.getSnap().config.build, ccacheMaxSizeMB: 1024 } } };
  await h.pushStream(snap2);
  assert.equal(h.getEl('set-ccache-max').value, '4096', 'Stream snapshot must not clobber dirty input');

  await h.getEl('btn-settings-reset').dispatch('click');
  assert.equal(h.getEl('set-ccache-max').value, '1024');

  // Stale lower-seq snapshot (seq: 1 < ui.seq: 2) must be dropped cleanly
  const staleLowerSnap = {
    ...snap2,
    seq: 1,
    config: { ...snap2.config, build: { ...snap2.config.build, ccacheMaxSizeMB: 9999 } },
  };
  await h.pushStream(staleLowerSnap);
  assert.equal(h.getEl('set-ccache-max').value, '1024', 'Stale lower snap.seq must be ignored by app.js');

  // Group-box toggle
  h.getEl('set-ccache-enabled').checked = false;
  await h.getEl('set-ccache-enabled').dispatch('change');
  assert.equal(h.getEl('set-ccache-max').disabled, true);
  assert.equal(h.getEl('set-ccache-group').classList.contains('is-group-disabled'), true);
  h.getEl('set-ccache-enabled').checked = true;
  await h.getEl('set-ccache-enabled').dispatch('change');
  await h.getEl('btn-settings-reset').dispatch('click');

  // Rebuild popover lifecycle & Escape / edit close
  h.getEl('set-block').value = '16';
  await h.getEl('set-block').dispatch('change');
  assert.equal(h.getEl('floating-dock').classList.contains('hidden'), false);
  h.getEl('rebuild-diff-list').children.length = 0;
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('main-scroll').classList.contains('is-view-locked'), true);
  await h.pushStream({ ...h.getSnap(), seq: 4 });
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false, 'Stream update must keep rebuild modal open');
  await h.dispatchDocKey('Escape');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), true);
  await h.getEl('btn-settings-reset').dispatch('click');

  // Dormant + lowSpaceWarnMB + blank numeric field check
  const hDorm = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 0, generateManualReadme: true },
      },
      prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '1' }, ccache: { installed: true }, defenderAvailable: false },
      detectedAimDisks: [{ driveLetter: 'R', mounted: true, sizeGB: 4, dynamic: true, label: 'RAMBUILD', freeBytes: 500 * 1024 * 1024, suggestedRootSubfolder: '' }],
      freeDriveLetters: ['Q'],
      recommendedDriveLetter: 'Q',
      scan: { mounted: false, builds: [], plugins: [] },
    },
  });
  assert.equal(hDorm.getEl('install-form-card').classList.contains('hidden'), true);
  await hDorm.getEl('btn-toggle-create-new').dispatch('click');
  assert.equal(hDorm.getEl('install-form-card').classList.contains('hidden'), false);

  await hDorm.pushStream({
    ...hDorm.getSnap(),
    seq: 2,
    config: { ...hDorm.getSnap().config, state: 'active', volume: { ...hDorm.getSnap().config.volume, driveLetter: 'R' }, build: { ...hDorm.getSnap().config.build, lowSpaceWarnMB: 1024 } },
    scan: { mounted: true, totalBytes: 4e9, usedBytes: 3.5e9, freeBytes: 500 * 1024 * 1024, builds: [], plugins: [] },
  });
  assert.equal(hDorm.getEl('low-space-warn').classList.contains('hidden'), false);

  await hDorm.getEl('btn-settings').dispatch('click');
  hDorm.getEl('set-ccache-max').value = '';
  await hDorm.getEl('set-ccache-max').dispatch('input');
  await hDorm.getEl('btn-settings-apply').dispatch('click');
  assert.equal(hDorm.postedActions.at(-1).build.ccacheMaxSizeMB, '', 'Blank numeric field must send empty string, not 0');

  // 5c. Live sidecar SSR #crb-initial-state + fast /api/state { cached: true }
  const fxFast = await createIsolatedFixture();
  try {
    const sWarm = await fxFast.apiPost('/api/state');
    const seqBefore = sWarm.json.seq;
    const pageHtml = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/`, {
      headers: { 'x-sidecar-token': fxFast.uiToken },
    }).then((r) => r.text());
    const ssrDom = parseHtmlDom(pageHtml);
    const ssrNode = ssrDom.getById('crb-initial-state');
    assert.ok(ssrNode, 'GET / must inject #crb-initial-state');
    assert.equal(JSON.parse(ssrNode.innerHtml()).config.state, 'dormant');

    let probeCalls = 0;
    fxFast.setProbeState(async () => {
      probeCalls++;
      await new Promise((r) => setTimeout(r, 300));
      return {
        aimToolkit: { installed: true, version: '20250101', rebootPending: false },
        aimDisks: [],
        defenderAvailable: true,
        freeDriveLetters: [fxFast.ramDrive],
        recommendedDriveLetter: fxFast.ramDrive,
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
        totalVisibleMemoryGB: 16,
      };
    });

    const t0 = Date.now();
    const sCached = await fxFast.apiPost('/api/state', { cached: true });
    assert.equal(sCached.status, 200);
    assert.equal(sCached.json.cached, true);
    assert.ok(Date.now() - t0 < 200);

    const streamAfter = await fxFast.apiPost('/api/stream', { sinceSeq: seqBefore, waitMs: 3000 });
    assert.equal(streamAfter.json.changed, true);
    assert.ok(probeCalls >= 1);
  } finally {
    await fxFast.cleanup();
  }
});

test('6. /ipc/notify 150ms burst coalescing, concurrent refresh/settings & real probe-provisioner-mutex startup', async () => {
  let probeCount = 0;
  const fx = await createIsolatedFixture({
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
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024, lowSpaceWarnMB: 512 },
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
      fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 3072, lowSpaceWarnMB: 256 } }),
      fx.apiPost('/api/action', { action: 'refresh' }),
    ]);
    assert.equal(rSet1.status, 200);
    assert.equal(rRefresh.status, 200);
    const savedCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(savedCfg.build.ccacheMaxSizeMB, 3072);
    assert.equal(savedCfg.build.lowSpaceWarnMB, 256);

    // 6b. Real cold-PS probe-provisioner-mutex.ps1 in reconcilePendingJobOnStartup (NO mock!)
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
      `while ([System.IO.File]::Exists('${holdFlag.replace(/'/g, "''")}') -and [DateTime]::UtcNow -lt $dl) { Start-Sleep -Milliseconds 100 }`,
      `if ($acq) { try { $m.ReleaseMutex() } catch {} }`,
      `$m.Dispose()`,
    ].join('; ');
    const encHold = Buffer.from(holdScript, 'utf16le').toString('base64');
    const holder = spawn('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', encHold], {
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    childProcs.push(holder);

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
      registerSignalHandlers: false,
      disableAutoScan: true,
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20250101', rebootPending: false },
        aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
        defenderAvailable: false,
        freeDriveLetters: [],
      }),
    });
    try {
      // Wait >1s to verify cold-PS probe-provisioner-mutex.ps1 keeps pendingJob intact (no premature fail-open)
      await new Promise((r) => setTimeout(r, 1200));
      const duringSnap = await fetch(`http://127.0.0.1:${mgrReal.webPort}/api/state`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 't-real' },
        body: JSON.stringify({ cached: true }),
      }).then((r) => r.json());
      assert.equal(duringSnap.state.activeJob?.action, 'Rebuild');
      const midCfg = JSON.parse(fs.readFileSync(path.join(realDataDir, 'config.json'), 'utf8'));
      assert.ok(midCfg.pendingJob, 'pendingJob must remain preserved while real Local provisioner mutex is held');

      // Release holder and wait for real cold-PS reconcile poll to finalize
      fs.rmSync(holdFlag, { force: true });
      let finalized = false;
      for (let i = 0; i < 120; i++) {
        await new Promise((r) => setTimeout(r, 250));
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
      fs.rmSync(holdFlag, { force: true });
      await mgrReal.close();
    }
  } finally {
    for (const p of childProcs) { try { p.kill(); } catch {} }
    await fx.cleanup();
  }
});

test('7. Model 5B UI harness: #inst-aim-source, conditional Update AIM & unified #aim-trust-modal (radio options, disks warning, force dismount, reactive 409)', async () => {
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
    recordedVersion: '20250101',
    manifestSha256: digestA,
    recordedManifestSha256: digestB,
    signatureErrors: [],
    changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
  };
  const sigInvalidTrust = {
    status: 'signature_invalid',
    installedVersion: '20260420',
    manifestSha256: digestA,
    signatureErrors: ['Tampered aim_ll.exe'],
    changedFiles: [],
  };
  const driftedPlan = {
    scenario: 'pinned_mismatch_upstream_unchanged',
    severity: 'error',
    headline: 'Installed AIM Toolkit binaries do NOT match official pinned v20260420.',
    detail: 'Do NOT run the on-disk uninstaller.',
    defaultOption: 'clean_reinstall_pinned',
    hasMountedDisks: true,
    affectedDisks: [
      { driveLetter: 'R', sizeGB: 4, mounted: true, impactSummary: 'R:\\ (RAMBUILD, 4 GB, CRB managed): wiped, remounted.' },
    ],
    diffFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
    options: [
      {
        id: 'clean_reinstall_pinned',
        label: 'Clean re-install pinned v20260420',
        description: 'Reinstalls pinned release.',
        submitButtonLabel: 'Clean Re-install v20260420',
        buttonVariant: 'danger',
        destructive: true,
      },
      {
        id: 'trust_current',
        label: 'Explicitly trust current installation (highly discouraged)',
        description: 'Records current hashes.',
        submitButtonLabel: 'Trust Anyway',
        buttonVariant: 'warn',
        destructive: false,
        discouraged: true,
      },
    ],
  };
  const sigInvalidPlan = {
    scenario: 'signature_invalid',
    severity: 'error',
    headline: 'AIM Toolkit signed binary failed Authenticode verification.',
    detail: 'Use clean re-install.',
    defaultOption: 'clean_reinstall_pinned',
    hasMountedDisks: true,
    affectedDisks: driftedPlan.affectedDisks,
    diffFiles: [],
    options: [driftedPlan.options[0]],
  };
  const pinnedUnavailPlan = {
    scenario: 'pinned_unavailable',
    severity: 'warn',
    headline: 'Pinned AIM Toolkit v20260420 could not be fetched as trusted from SourceForge.',
    detail: 'SHA-256 mismatch.',
    defaultOption: 'install_latest',
    hasMountedDisks: false,
    affectedDisks: [],
    diffFiles: [],
    options: [
      {
        id: 'install_latest',
        label: 'Download & install v20260501 (unpinned)',
        description: 'Installs latest.',
        submitButtonLabel: 'Install v20260501',
        buttonVariant: 'warn',
        destructive: false,
      },
    ],
  };

  // 7a. Dormant #inst-aim-source selector & reactive 409 trust modal on reuse-install
  const hDorm = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: {
          installed: true,
          installedVersion: '20250101',
          pinnedVersion: '20260420',
          latestVersion: '20990101',
          updateTargetVersion: '20260420',
          updateTargetPinned: true,
          updateAvailable: true,
          trust: verifiedTrust,
        },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'install' && payload.aimSource === 'pinned' && !payload.aimTrustResolution && !payload.refreshTrustedAimHashes) {
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Trust confirmation required',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: driftedTrust,
            resolutionPlan: driftedPlan,
          }),
        };
      }
      return null;
    },
  });

  // renderPrereqs surfaces pinned update target & dynamic #inst-aim-source options
  assert.match(hDorm.getEl('dormant-update-aim-label').textContent, /20260420 \(verified\)/);
  assert.deepEqual(
    hDorm.getEl('inst-aim-source').children.map((o) => o.value),
    ['pinned', 'latest', 'local']
  );
  assert.match(hDorm.getEl('inst-aim-source').children[1].textContent, /v20990101/);
  assert.equal(hDorm.getEl('inst-local-aim-wrap').classList.contains('hidden'), true);
  assert.equal(hDorm.getEl('inst-aim-source-warning').classList.contains('hidden'), true);

  hDorm.getEl('inst-aim-source').value = 'latest';
  await hDorm.getEl('inst-aim-source').dispatch('change');
  assert.equal(hDorm.getEl('inst-local-aim-wrap').classList.contains('hidden'), true);
  assert.equal(hDorm.getEl('inst-aim-source-warning').classList.contains('hidden'), false);
  assert.match(hDorm.getEl('inst-aim-source-warning').textContent, /v20990101/);
  await hDorm.getEl('btn-install').dispatch('click');
  assert.equal(hDorm.postedActions.at(-1).aimSource, 'latest');
  assert.equal(hDorm.postedActions.at(-1).allowUnpinnedInstaller, true);
  assert.equal('localInstallerPath' in hDorm.postedActions.at(-1), false);

  hDorm.getEl('inst-aim-source').value = 'local';
  await hDorm.getEl('inst-aim-source').dispatch('change');
  assert.equal(hDorm.getEl('inst-local-aim-wrap').classList.contains('hidden'), false);
  assert.equal(hDorm.getEl('inst-aim-source-warning').classList.contains('hidden'), false);

  const countBeforeEmptyLocal = hDorm.postedActions.length;
  hDorm.getEl('inst-local-aim').value = '';
  await hDorm.getEl('btn-install').dispatch('click');
  assert.equal(hDorm.postedActions.length, countBeforeEmptyLocal, 'Empty local path must not submit');
  assert.equal(hDorm.getEl('dock-job-popover').classList.contains('hidden'), false);
  assert.equal(hDorm.getEl('dock-job-popover').classList.contains('is-error'), true);
  assert.equal(hDorm.getEl('dock-job-popover').classList.contains('is-compact'), true);
  assert.equal(hDorm.getEl('dock-job-popover').getAttribute('role'), 'alert');

  hDorm.getEl('inst-local-aim').value = 'C:\\Temp\\AIMtk.zip';
  await hDorm.getEl('btn-install').dispatch('click');
  assert.equal(hDorm.postedActions.at(-1).aimSource, 'local');
  assert.equal(hDorm.postedActions.at(-1).allowUnpinnedInstaller, true);
  assert.equal(hDorm.postedActions.at(-1).localInstallerPath, 'C:\\Temp\\AIMtk.zip');

  // Reusing drifted existing AIM with default 'pinned' triggers reactive 409 -> opens unified #aim-trust-modal with default clean_reinstall_pinned
  hDorm.getEl('inst-aim-source').value = 'pinned';
  await hDorm.getEl('inst-aim-source').dispatch('change');
  await hDorm.getEl('btn-install').dispatch('click');
  assert.equal(hDorm.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.equal(hDorm.getEl('dock-job-popover').classList.contains('is-awaiting'), true);
  assert.equal(hDorm.getEl('dock-job-elev-badge').textContent, 'Action Required');
  assert.equal(hDorm.getEl('aim-trust-disks-warning').classList.contains('hidden'), false);
  assert.equal(hDorm.getEl('aim-trust-force-dismount-wrap').classList.contains('hidden'), false);
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').disabled, false);
  assert.equal(hDorm.getEl('btn-confirm-aim-trust-label').textContent, 'Clean Re-install v20260420');

  // First click arms two-click button (does not submit yet); switching radio disarms & resets label
  const postCountBeforeArm = hDorm.postedActions.length;
  await hDorm.getEl('btn-confirm-aim-trust').dispatch('click');
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').classList.contains('armed'), true);
  assert.equal(hDorm.getEl('btn-confirm-aim-trust-label').textContent, 'Confirm');
  assert.equal(hDorm.postedActions.length, postCountBeforeArm);

  // Switch radio to trust_current -> disarms button, hides RAMDisk warning & force dismount
  const trustRadio = hDorm.getEl('aim-trust-options').children[1].children[0];
  await trustRadio.dispatch('change');
  assert.equal(hDorm.getEl('aim-trust-disks-warning').classList.contains('hidden'), true);
  assert.equal(hDorm.getEl('aim-trust-force-dismount-wrap').classList.contains('hidden'), true);
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').classList.contains('armed'), false);
  assert.equal(hDorm.getEl('btn-confirm-aim-trust-label').textContent, 'Trust Anyway');
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').disabled, false);

  // Two-click confirm: click 1 arms, stream refresh keeps it armed, click 2 after guard window submits
  await hDorm.getEl('btn-confirm-aim-trust').dispatch('click');
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').classList.contains('armed'), true);
  await hDorm.pushStream({ ...hDorm.getSnap(), seq: 2 });
  assert.equal(hDorm.getEl('btn-confirm-aim-trust').classList.contains('armed'), true, 'Stream refresh must not disarm active #btn-confirm-aim-trust');
  await new Promise((r) => setTimeout(r, 270));
  await hDorm.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(hDorm.postedActions.at(-1).action, 'install');
  assert.equal(hDorm.postedActions.at(-1).aimTrustResolution, 'trust_current');
  assert.equal(hDorm.postedActions.at(-1).refreshTrustedAimHashes, true);
  assert.equal(hDorm.postedActions.at(-1).expectedInstalledDigest, digestA);

  // Dynamic #inst-aim-source hides 'latest' when latestVersion === pinnedVersion and re-shows on pinnedUpstreamMismatch
  hDorm.getEl('inst-aim-source').value = 'latest';
  await hDorm.pushStream({
    ...hDorm.getSnap(),
    seq: 3,
    prerequisites: {
      ...hDorm.getSnap().prerequisites,
      aimToolkit: {
        ...hDorm.getSnap().prerequisites.aimToolkit,
        latestVersion: '20260420',
        pinnedUpstreamMismatch: false,
      },
    },
  });
  assert.deepEqual(
    hDorm.getEl('inst-aim-source').children.map((o) => o.value),
    ['pinned', 'local']
  );
  assert.match(hDorm.getEl('inst-aim-source').children[0].textContent, /v20260420.*latest/i);
  assert.equal(hDorm.getEl('inst-aim-source').value, 'pinned');
  assert.equal(hDorm.getEl('inst-aim-source-warning').classList.contains('hidden'), true);

  await hDorm.pushStream({
    ...hDorm.getSnap(),
    seq: 4,
    prerequisites: {
      ...hDorm.getSnap().prerequisites,
      aimToolkit: {
        ...hDorm.getSnap().prerequisites.aimToolkit,
        latestVersion: '20260420',
        pinnedUpstreamMismatch: true,
      },
    },
  });
  assert.deepEqual(
    hDorm.getEl('inst-aim-source').children.map((o) => o.value),
    ['pinned', 'latest', 'local']
  );
  assert.match(hDorm.getEl('inst-aim-source').children[1].textContent, /v20260420.*re-uploaded, unverified/i);
  assert.equal(hDorm.getEl('inst-aim-source-warning').classList.contains('hidden'), false);

  // 7b. Settings conditional Update AIM + unified reactive 409 on Rebuild & Uninstall
  let setMode = 'rebuild409';
  const hSet = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: {
          installed: true,
          installedVersion: '20250101',
          pinnedVersion: '20260420',
          latestVersion: '20990101',
          updateTargetVersion: '20260420',
          updateTargetPinned: true,
          updateAvailable: true,
          trust: verifiedTrust,
        },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      otherAimDisksCount: 0,
      freeDriveLetters: ['R'],
      scan: { totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
    },
    actionHandler: async (payload) => {
      if (setMode === 'rebuild409' && payload.action === 'apply-settings' && payload.confirmRebuild && !payload.aimTrustResolution) {
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Trust confirmation required',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: driftedTrust,
            resolutionPlan: driftedPlan,
          }),
        };
      }
      if (setMode === 'sig409' && payload.action === 'uninstall' && payload.uninstallDriver && !payload.aimTrustResolution) {
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Authenticode failed',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: sigInvalidTrust,
            resolutionPlan: sigInvalidPlan,
          }),
        };
      }
      if (setMode === 'pinUnavail' && payload.action === 'update-aim' && payload.aimSource === 'pinned') {
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Pinned archive SHA-256 mismatch',
            code: 'AIM_PINNED_UNAVAILABLE',
            resolutionPlan: pinnedUnavailPlan,
          }),
        };
      }
      return null;
    },
  });
  await hSet.getEl('btn-settings').dispatch('click');

  // Pinned update target on active managed disk: opens #rebuild-modal in 'update-aim' mode, then confirm posts update-aim
  assert.equal(hSet.getEl('set-update-unpinned-wrap').classList.contains('hidden'), true);
  assert.equal(hSet.getEl('btn-settings-update-aim').disabled, false);
  await hSet.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(hSet.getEl('rebuild-modal').classList.contains('hidden'), false);
  await hSet.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(hSet.postedActions.at(-1).action, 'update-aim');
  assert.equal(hSet.postedActions.at(-1).aimSource, 'pinned');

  // Reactive 409 on Rebuild closes #rebuild-modal and opens unified #aim-trust-modal with Clean Re-install selected
  hSet.getEl('set-block').value = '16';
  await hSet.getEl('set-block').dispatch('change');
  await hSet.getEl('btn-settings-apply').dispatch('click');
  await hSet.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(hSet.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(hSet.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.equal(hSet.getEl('dock-job-popover').classList.contains('is-awaiting'), true);
  assert.equal(hSet.getEl('dock-job-popover').classList.contains('is-error'), false);
  assert.equal(hSet.getEl('btn-confirm-aim-trust').disabled, false);
  hSet.getEl('aim-trust-force-dismount').checked = true;
  await hSet.getEl('btn-confirm-aim-trust').dispatch('click');
  assert.equal(hSet.getEl('btn-confirm-aim-trust').classList.contains('armed'), true);
  await new Promise((r) => setTimeout(r, 270));
  await hSet.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(hSet.postedActions.at(-1).action, 'apply-settings');
  assert.equal(hSet.postedActions.at(-1).aimTrustResolution, 'clean_reinstall_pinned');
  assert.equal(hSet.postedActions.at(-1).confirmCleanReinstall, true);
  assert.equal(hSet.postedActions.at(-1).forceDismount, true);

  // Reactive 409 signature_invalid on Uninstall(driver) renders single Clean Re-install option (no trust_current)
  setMode = 'sig409';
  hSet.getEl('chk-uninstall-driver').checked = true;
  await hSet.getEl('btn-uninstall').dispatch('click');
  await new Promise((r) => setTimeout(r, 270));
  await hSet.getEl('btn-uninstall').dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(hSet.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.equal(hSet.getEl('aim-trust-options').children.length, 1);

  await hSet.dispatchDocKey('Escape');
  assert.equal(hSet.getEl('aim-trust-modal').classList.contains('hidden'), true);

  // Reactive 409 AIM_PINNED_UNAVAILABLE opens modal offering install_latest
  setMode = 'pinUnavail';
  await hSet.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(hSet.getEl('rebuild-modal').classList.contains('hidden'), false);
  await hSet.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(hSet.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.match(hSet.getEl('aim-trust-modal-title').textContent, /Verified AIM Toolkit Unavailable/);
  await hSet.getEl('btn-confirm-aim-trust').dispatch('click');
  assert.equal(hSet.getEl('btn-confirm-aim-trust').classList.contains('armed'), true);
  await new Promise((r) => setTimeout(r, 270));
  await hSet.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(hSet.postedActions.at(-1).aimSource, 'latest');
  assert.equal(hSet.postedActions.at(-1).allowUnpinnedInstaller, true);
});

test('8. Progress log UX: unnumbered messages, append-only auto-scroll log, no snap-back & hover-reset auto-close bar', async () => {
  // 8a. Zero numeric index prefixes in progress messages across backend & frontend
  const progressSources = [
    'sidecars/manager/app.js',
    'sidecars/manager/elevatedClient.mjs',
    'sidecars/manager/installer.mjs',
    'sidecars/manager/locks.mjs',
    'sidecars/manager/actions/index.mjs',
    'sidecars/manager/actions/trustPreflight.mjs',
    'sidecars/manager/actions/install.mjs',
    'sidecars/manager/actions/uninstall.mjs',
    'sidecars/manager/actions/settings.mjs',
    'sidecars/manager/actions/cleanup.mjs',
  ];
  for (const rel of progressSources) {
    const text = fs.readFileSync(path.join(REPO_ROOT, rel), 'utf8');
    const bad = text.match(/['"`]\s*[1-6]\.\s+(?:Checking|Downloading|Resolving|Installing|Awaiting|Provisioning|Unmounting|Detaching)/g);
    assert.equal(bad, null, `Found legacy numeric index prefix in ${rel}: ${JSON.stringify(bad)}`);
  }

  // 8b. Append-only log, no duplicate initialMessage, no snap-back on intermediate null activeJob, completion + hover pause/reset/restart
  let resolveInstall;
  const installPromise = new Promise((r) => { resolveInstall = r; });
  const h = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: false, pinnedVersion: '20260420' },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'install') {
        await installPromise;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            state: {
              ...h.getSnap(),
              seq: 5,
              config: { ...h.getSnap().config, state: 'active', volume: { ...h.getSnap().config.volume, driveLetter: 'R' } },
              activeJob: null,
            },
          }),
        };
      }
      return null;
    },
  });

  const clickPromise = h.getEl('btn-install').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));

  const logEl = h.getEl('dock-job-log-output');
  const card = h.getEl('dock-job-popover');
  const track = h.getEl('dock-job-autoclose-track');
  const dismissBtn = h.getEl('btn-dismiss-dock-job');

  assert.equal(card.classList.contains('hidden'), false);
  assert.equal(logEl.textContent, 'Checking prerequisites…');
  assert.equal(logEl.scrollTop, logEl.scrollHeight);

  // Server sends accumulated logs matching initialMessage (must NOT duplicate first line)
  logEl.scrollHeight = 240;
  await h.pushStream({
    ...h.getSnap(),
    seq: 2,
    activeJob: {
      action: 'Install',
      phase: 'downloading-aim',
      message: 'Downloading AIM Toolkit (100%)…',
      elevatedState: null,
      logs: [
        'Checking prerequisites…',
        'Downloading AIM Toolkit (100%)…',
        'Source: https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip',
      ],
    },
  });
  const lines2 = logEl.textContent.split('\n');
  assert.deepEqual(lines2, [
    'Checking prerequisites…',
    'Downloading AIM Toolkit (100%)…',
    'Source: https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip',
  ]);
  assert.equal(logEl.scrollTop, 240);

  // Intermediate stream snapshot with activeJob: null while action is still in flight must NOT snap back to initialMessage
  await h.pushStream({ ...h.getSnap(), seq: 3, activeJob: null });
  assert.deepEqual(logEl.textContent.split('\n'), lines2, 'Intermediate null activeJob must not revert log to first line');

  // Resolve install -> transitions to complete with receding countdown bar and unlocked view
  logEl.scrollHeight = 320;
  resolveInstall();
  await clickPromise;
  assert.equal(card.classList.contains('hidden'), false);
  assert.equal(card.classList.contains('is-complete'), true);
  assert.equal(card.classList.contains('is-autoclose-running'), true);
  assert.equal(track.classList.contains('hidden'), false);
  assert.equal(dismissBtn.classList.contains('hidden'), false);
  assert.equal(h.getEl('main-scroll').classList.contains('is-view-locked'), false);
  assert.equal(card.classList.contains('is-compact'), false);
  assert.equal(card.getAttribute('role'), 'status');
  assert.match(logEl.textContent, /RAMDisk installed and mounted\./);
  assert.equal(logEl.scrollTop, 320);

  // Subsequent stream update preserves completed log & does not reset user scroll
  logEl.scrollTop = 42;
  await h.pushStream({ ...h.getSnap(), seq: 6, activeJob: null });
  assert.equal(card.classList.contains('hidden'), false);
  assert.equal(logEl.scrollTop, 42, 'Unchanged completed log must preserve user scroll position');

  // Hover pauses & resets countdown; stays open past 5000ms
  await h.advanceTimers(3000);
  await card.dispatch('mouseenter');
  assert.equal(card.classList.contains('is-autoclose-running'), false);
  assert.equal(card.classList.contains('is-autoclose-paused'), true);
  await h.advanceTimers(7000);
  assert.equal(card.classList.contains('hidden'), false, 'Hovered completed log must stay open');

  // Mouse leave restarts full 5000ms countdown
  await card.dispatch('mouseleave');
  assert.equal(card.classList.contains('is-autoclose-running'), true);
  assert.equal(card.classList.contains('is-autoclose-paused'), false);
  await h.advanceTimers(4900);
  assert.equal(card.classList.contains('hidden'), false, 'Log must remain visible before full 5000ms restart elapses');
  await h.advanceTimers(100);
  assert.equal(card.classList.contains('hidden'), true, 'Log must close after full 5000ms countdown');

  // Hovering while running starts paused upon completion until mouseleave; dismiss closes immediately
  let resolveRemount;
  const remountPromise = new Promise((r) => { resolveRemount = r; });
  const h2 = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'unmounted',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: true, installedVersion: '20260420' },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      freeDriveLetters: ['R'],
      scan: { mounted: false, builds: [], plugins: [] },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'mount') {
        await remountPromise;
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            state: { ...h2.getSnap(), seq: 2, config: { ...h2.getSnap().config, state: 'active' }, activeJob: null },
          }),
        };
      }
      return null;
    },
  });
  const remountClick = h2.getEl('btn-remount').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  await h2.getEl('dock-job-popover').dispatch('mouseenter');
  resolveRemount();
  await remountClick;
  assert.equal(h2.getEl('dock-job-popover').classList.contains('is-autoclose-paused'), true);
  await h2.advanceTimers(10000);
  assert.equal(h2.getEl('dock-job-popover').classList.contains('hidden'), false);
  await h2.getEl('btn-dismiss-dock-job').dispatch('click');
  assert.equal(h2.getEl('dock-job-popover').classList.contains('hidden'), true);
});

test('9. Item 1 & Item 4 UI harness: 409 awaiting/cancel/retry continuity, failJobProgress, compact notices, Escape precedence & cleanup delayed progress', async () => {
  const digestA = 'A'.repeat(64);
  const digestB = 'B'.repeat(64);
  const driftedTrust = {
    status: 'drifted',
    installedVersion: '20260420',
    recordedVersion: '20250101',
    manifestSha256: digestA,
    recordedManifestSha256: digestB,
    signatureErrors: [],
    changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
  };
  const driftedPlan = {
    scenario: 'pinned_mismatch_upstream_unchanged',
    severity: 'error',
    headline: 'Installed AIM Toolkit binaries do NOT match official pinned v20260420.',
    detail: 'Choose an option.',
    defaultOption: 'trust_current',
    hasMountedDisks: false,
    affectedDisks: [],
    diffFiles: driftedTrust.changedFiles,
    options: [
      {
        id: 'trust_current',
        label: 'Trust current installation',
        description: 'Records current hashes.',
        submitButtonLabel: 'Trust Anyway',
        buttonVariant: 'warn',
        destructive: false,
      },
    ],
  };

  // 9a-9c. 409 AIM_TRUST_CONFIRM_REQUIRED -> awaiting state -> cancel (.is-cancelled) -> retry (priorLines continuity)
  let resolve409 = null;
  let holdFirst409 = true;
  let resolveRetry;
  let retryAttempt = 0;
  let h1;
  h1 = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: true, installedVersion: '20260420', pinnedVersion: '20260420', trust: driftedTrust },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'install' && !payload.aimTrustResolution) {
        if (holdFirst409) {
          holdFirst409 = false;
          await new Promise((r) => { resolve409 = r; });
        }
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Trust confirmation required',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: driftedTrust,
            resolutionPlan: driftedPlan,
            state: {
              ...h1.getSnap(),
              seq: 3,
              activeJob: null,
            },
          }),
        };
      }
      if (payload.action === 'install' && payload.aimTrustResolution === 'trust_current') {
        retryAttempt++;
        if (retryAttempt === 1) {
          await new Promise((r) => { resolveRetry = r; });
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              state: {
                ...h1.getSnap(),
                seq: 6,
                config: { ...h1.getSnap().config, state: 'active', volume: { ...h1.getSnap().config.volume, driveLetter: 'R' } },
                activeJob: null,
              },
            }),
          };
        }
      }
      return null;
    },
  });

  const card1 = h1.getEl('dock-job-popover');
  const badge1 = h1.getEl('dock-job-elev-badge');
  const log1 = h1.getEl('dock-job-log-output');
  const track1 = h1.getEl('dock-job-autoclose-track');
  const dismiss1 = h1.getEl('btn-dismiss-dock-job');

  // Trigger 409 while server has streamed an unnumbered step log
  const p409 = h1.getEl('btn-install').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  await h1.pushStream({
    ...h1.getSnap(),
    seq: 2,
    activeJob: {
      action: 'Install',
      phase: 'verifying-aim',
      message: 'Checking latest AIM Toolkit release on SourceForge…',
      logs: ['Checking prerequisites…', 'Checking latest AIM Toolkit release on SourceForge…'],
    },
  });
  resolve409();
  await p409;

  assert.equal(card1.classList.contains('hidden'), false);
  assert.equal(card1.classList.contains('is-awaiting'), true);
  assert.equal(card1.getAttribute('role'), 'status');
  assert.equal(badge1.textContent, 'Action Required');
  assert.equal(badge1.className, 'summary-badge warn');
  assert.equal(dismiss1.classList.contains('hidden'), true);
  assert.equal(track1.classList.contains('hidden'), true);
  assert.equal(h1.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.equal(h1.getEl('btn-confirm-aim-trust').disabled, false, '#btn-confirm-aim-trust must be immediately clickable');
  assert.deepEqual(log1.textContent.split('\n'), [
    'Checking prerequisites…',
    'Checking latest AIM Toolkit release on SourceForge…',
    'AIM Toolkit trust confirmation required — waiting for your choice.',
  ]);

  // Incoming stream snapshot with activeJob: null while awaiting must preserve awaiting state & log
  await h1.pushStream({ ...h1.getSnap(), seq: 4, activeJob: null });
  assert.equal(card1.classList.contains('is-awaiting'), true);
  assert.equal(badge1.textContent, 'Action Required');

  // 9b. Cancelling #aim-trust-modal while awaiting -> .is-complete.is-cancelled (non-green) + 5s auto-close
  await h1.getEl('btn-cancel-aim-trust').dispatch('click');
  assert.equal(h1.getEl('aim-trust-modal').classList.contains('hidden'), true);
  assert.equal(card1.classList.contains('is-awaiting'), false);
  assert.equal(card1.classList.contains('is-complete'), true);
  assert.equal(card1.classList.contains('is-cancelled'), true);
  assert.equal(badge1.textContent, 'Cancelled');
  assert.equal(badge1.className, 'summary-badge');
  assert.equal(dismiss1.classList.contains('hidden'), false);
  assert.equal(track1.classList.contains('hidden'), false);
  assert.match(log1.textContent, /Operation cancelled\./);
  await h1.advanceTimers(5000);
  assert.equal(card1.classList.contains('hidden'), true);

  // 9c. Re-trigger 409, then confirm retry -> snapshots priorLines + resumeLine & keeps prior lines during retried run
  await h1.getEl('btn-install').dispatch('click');
  assert.equal(card1.classList.contains('is-awaiting'), true);
  await h1.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 270));
  const retryClickP = h1.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(h1.getEl('aim-trust-modal').classList.contains('hidden'), true);
  assert.equal(card1.classList.contains('is-awaiting'), false);
  assert.equal(card1.classList.contains('hidden'), false);
  assert.equal(card1.getAttribute('role'), 'status');
  const linesDuringRetry = log1.textContent.split('\n');
  assert.equal(linesDuringRetry.includes('AIM Toolkit trust confirmation required — waiting for your choice.'), true);
  assert.equal(linesDuringRetry.some((l) => /^Selected: Trust current installation/.test(l)), true);

  await h1.pushStream({
    ...h1.getSnap(),
    seq: 5,
    activeJob: {
      action: 'Install',
      phase: 'mounting',
      message: 'Formatting & mounting R:\\…',
      logs: ['Formatting & mounting R:\\…'],
    },
  });
  const linesWithServer = log1.textContent.split('\n');
  assert.equal(linesWithServer.includes('AIM Toolkit trust confirmation required — waiting for your choice.'), true, 'Retried run must preserve priorLines across server updates');
  assert.equal(linesWithServer.includes('Formatting & mounting R:\\…'), true);

  resolveRetry();
  await retryClickP;
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(card1.classList.contains('is-complete'), true);
  assert.equal(card1.classList.contains('is-cancelled'), false);
  assert.equal(badge1.textContent, 'Done');
  await h1.advanceTimers(5000);
  assert.equal(card1.classList.contains('hidden'), true);

  // 9d. failJobProgress: preserves accumulated log during running vs compact standalone error + external lastError + compact success notice
  let rejectFail;
  const hErr = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: false, pinnedVersion: '20260420' },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'install') {
        await new Promise((_, rej) => { rejectFail = rej; });
      }
      if (payload.action === 'refresh') {
        return {
          ok: false,
          status: 500,
          json: async () => ({ ok: false, error: 'Standalone probe error' }),
        };
      }
      return null;
    },
  });

  const errCard = hErr.getEl('dock-job-popover');
  const errLog = hErr.getEl('dock-job-log-output');
  const errBadge = hErr.getEl('dock-job-elev-badge');
  const errTrack = hErr.getEl('dock-job-autoclose-track');

  // Running job fails -> preserves accumulated log, !is-compact, is-error, role="alert"
  const failRunP = hErr.getEl('btn-install').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  await hErr.pushStream({
    ...hErr.getSnap(),
    seq: 2,
    activeJob: {
      action: 'Install',
      phase: 'downloading',
      message: 'Downloading AIM Toolkit…',
      logs: ['Checking prerequisites…', 'Downloading AIM Toolkit…'],
    },
  });
  rejectFail(new Error('Network timeout'));
  await failRunP;
  assert.equal(errCard.classList.contains('hidden'), false);
  assert.equal(errCard.classList.contains('is-error'), true);
  assert.equal(errCard.classList.contains('is-compact'), false);
  assert.equal(errCard.getAttribute('role'), 'alert');
  assert.equal(errBadge.textContent, 'Failed');
  assert.equal(errTrack.classList.contains('hidden'), false);
  assert.deepEqual(errLog.textContent.split('\n'), [
    'Checking prerequisites…',
    'Downloading AIM Toolkit…',
    'Network timeout',
  ]);
  await hErr.advanceTimers(5000);
  assert.equal(errCard.classList.contains('hidden'), true);

  // Standalone failure -> .is-error.is-compact, role="alert"
  await hErr.getEl('btn-refresh').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(errCard.classList.contains('hidden'), false);
  assert.equal(errCard.classList.contains('is-error'), true);
  assert.equal(errCard.classList.contains('is-compact'), true);
  assert.equal(errCard.getAttribute('role'), 'alert');
  assert.equal(errLog.textContent, 'Standalone probe error');
  await hErr.dispatchDocKey('Escape');
  assert.equal(errCard.classList.contains('hidden'), true);

  // External snap.lastError routes through #dock-job-popover
  await hErr.pushStream({ ...hErr.getSnap(), seq: 4, activeJob: null, lastError: 'External background failure' });
  assert.equal(errCard.classList.contains('hidden'), false);
  assert.equal(errCard.classList.contains('is-error'), true);
  assert.equal(errCard.classList.contains('is-compact'), true);
  assert.equal(errLog.textContent, 'External background failure');
  await hErr.advanceTimers(5000);
  assert.equal(errCard.classList.contains('hidden'), true);

  // 9e. Escape precedence (aimTrustModal > rebuildConfirmOpen > completed/error jobProgress) & 9f. 4 quick cleanup delayed progress + compact success notice
  let releaseCleanup = null;
  let hAct;
  hAct = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: true, installedVersion: '20260420', pinnedVersion: '20260420', trust: driftedTrust },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      freeDriveLetters: ['R'],
      scan: {
        mounted: true,
        totalBytes: 4e9,
        usedBytes: 5e8,
        freeBytes: 3.5e9,
        buildsBytes: 1e6,
        cachesBytes: 1e6,
        compilerCacheBytes: 1e6,
        pioLibdepsBytes: 0,
        tempBytes: 0,
        pluginsBytes: 1e6,
        otherBytes: 0,
        orphanCount: 1,
        builds: [{ projectKey: 'Demo/wt', name: 'Demo', worktreeId: 'wt', stack: 'PlatformIO', bytes: 1e6, locked: false, isOrphan: false, locks: [] }],
        plugins: [{ pluginName: 'esp-serial', bytes: 1e6, path: 'R:\\plugins\\esp-serial', locked: false, locks: [] }],
      },
    },
    actionHandler: async (payload) => {
      if (payload.action === 'apply-settings' && payload.confirmRebuild && !payload.aimTrustResolution) {
        return {
          ok: false,
          status: 409,
          json: async () => ({
            ok: false,
            error: 'Trust confirmation required',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: driftedTrust,
            resolutionPlan: driftedPlan,
            state: { ...hAct.getSnap(), seq: hAct.getSnap().seq + 1, activeJob: null },
          }),
        };
      }
      if (releaseCleanup) {
        await new Promise((r) => { releaseCleanup = r; });
      }
      return {
        ok: true,
        status: 200,
        json: async () => ({
          ok: true,
          state: { ...hAct.getSnap(), seq: hAct.getSnap().seq + 1, activeJob: null },
        }),
      };
    },
  });

  // Escape precedence: open settings, trigger 409 from rebuild -> aimTrustModal + awaiting popover
  await hAct.getEl('btn-settings').dispatch('click');
  hAct.getEl('set-block').value = '16';
  await hAct.getEl('set-block').dispatch('change');
  await hAct.getEl('btn-settings-apply').dispatch('click');
  await hAct.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(hAct.getEl('aim-trust-modal').classList.contains('hidden'), false);
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('is-awaiting'), true);

  // Escape 1: closes aimTrustModal (cancels awaiting -> completed is-cancelled), keeps dock-job-popover open
  await hAct.dispatchDocKey('Escape');
  assert.equal(hAct.getEl('aim-trust-modal').classList.contains('hidden'), true);
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('is-complete'), true);
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('is-cancelled'), true);
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('hidden'), false);

  // Escape 2: clears completed/cancelled dock-job-popover
  await hAct.dispatchDocKey('Escape');
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('hidden'), true);

  // Open rebuild-modal (fetchMigrationPlan clears prior dock state), then surface dock-job-popover while rebuild-modal is open -> Escape closes rebuild-modal first, next Escape clears dock-job-popover
  await hAct.getEl('btn-settings-apply').dispatch('click');
  assert.equal(hAct.getEl('rebuild-modal').classList.contains('hidden'), false);
  await hAct.pushStream({ ...hAct.getSnap(), seq: hAct.getSnap().seq + 5, activeJob: null, lastError: 'Background notice while rebuild open' });
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('hidden'), false);
  await hAct.dispatchDocKey('Escape');
  assert.equal(hAct.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('hidden'), false);
  await hAct.dispatchDocKey('Escape');
  assert.equal(hAct.getEl('dock-job-popover').classList.contains('hidden'), true);
  await hAct.pushStream({ ...hAct.getSnap(), seq: hAct.getSnap().seq + 1, activeJob: null, lastError: null });

  await hAct.getEl('btn-settings-reset').dispatch('click');
  await hAct.getEl('btn-settings-back').dispatch('click');

  // 9f. 4 quick cleanup actions: fast finish (<200ms) -> compact success notice (3600ms); slow (>200ms) -> lockView + delayed full progress
  const actCard = hAct.getEl('dock-job-popover');
  // Fast prune-orphans (<200ms) -> compact success notice
  await hAct.getEl('btn-prune-orphans').dispatch('click');
  assert.equal(actCard.classList.contains('hidden'), false);
  assert.equal(actCard.classList.contains('is-complete'), true);
  assert.equal(actCard.classList.contains('is-compact'), true);
  assert.equal(actCard.getAttribute('role'), 'status');
  await hAct.advanceTimers(3500);
  assert.equal(actCard.classList.contains('hidden'), false, 'Compact notice must stay visible before 3600ms');
  await hAct.advanceTimers(100);
  assert.equal(actCard.classList.contains('hidden'), true, 'Compact notice must auto-close at 3600ms');

  // Delayed progress (>200ms) across delete-build, delete-plugin-data, clear-caches, prune-orphans
  for (const opName of ['delete-build', 'delete-plugin-data', 'clear-caches', 'prune-orphans']) {
    let finishOp;
    releaseCleanup = () => {}; // truthy sentinel for actionHandler
    hAct.ctx.window.sidecar.fetch = async (p, opts = {}) => {
      if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: hAct.getSnap() }) };
      if (p === '/api/action') {
        const payload = opts?.body ? JSON.parse(opts.body) : {};
        hAct.postedActions.push(payload);
        await new Promise((r) => { finishOp = r; });
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, state: { ...hAct.getSnap(), seq: hAct.getSnap().seq + 1, activeJob: null } }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    };

    let targetBtn;
    if (opName === 'delete-build') {
      targetBtn = hAct.getEl('builds-list').children[0].children[1].children[0];
    } else if (opName === 'delete-plugin-data') {
      targetBtn = hAct.getEl('plugins-list').children[0].children[1].children[0];
    } else if (opName === 'clear-caches') {
      targetBtn = hAct.getEl('btn-clear-caches');
    } else {
      targetBtn = hAct.getEl('btn-prune-orphans');
    }
    if (opName !== 'prune-orphans') {
      await targetBtn.dispatch('click');
      await new Promise((r) => setTimeout(r, 270));
    }
    const opP = targetBtn.dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(hAct.getEl('main-scroll').classList.contains('is-view-locked'), true, `${opName} must opt into lockView: true`);
    assert.equal(actCard.classList.contains('hidden'), true, `${opName} must delay progress popover until 200ms`);
    await hAct.advanceTimers(200);
    assert.equal(actCard.classList.contains('hidden'), false, `${opName} must reveal progress popover after 200ms`);
    assert.equal(actCard.classList.contains('is-compact'), false);
    assert.equal(actCard.getAttribute('role'), 'status');
    finishOp();
    await opP;
    await new Promise((r) => setTimeout(r, 15));
    assert.equal(actCard.classList.contains('is-complete'), true);
    assert.equal(hAct.getEl('main-scroll').classList.contains('is-view-locked'), false);
    await hAct.advanceTimers(5000);
    assert.equal(actCard.classList.contains('hidden'), true);
  }
});

test('10. R1 UI harness: single-click delete for orphaned builds vs two-click confirmation for non-orphan builds', async () => {
  const h = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: true }, defenderAvailable: false },
      freeDriveLetters: ['R'],
      scan: {
        mounted: true,
        totalBytes: 4e9,
        usedBytes: 2e6,
        freeBytes: 3.998e9,
        buildsBytes: 2e6,
        cachesBytes: 0,
        compilerCacheBytes: 0,
        pioLibdepsBytes: 0,
        tempBytes: 0,
        pluginsBytes: 0,
        otherBytes: 0,
        orphanCount: 1,
        builds: [
          { projectKey: 'OrphanRepo/wt-dead', name: 'OrphanRepo', worktreeId: 'wt-dead', stack: 'PlatformIO', bytes: 1e6, locked: false, isOrphan: true, locks: [] },
          { projectKey: 'LiveRepo/wt-live', name: 'LiveRepo', worktreeId: 'wt-live', stack: 'PlatformIO', bytes: 1e6, locked: false, isOrphan: false, locks: [] },
        ],
        plugins: [],
      },
    },
  });

  const rows = h.getEl('builds-list').children;
  assert.equal(rows.length, 2);
  const orphanDelBtn = rows[0].children[1].children[0];

  // Single click on orphan build triggers delete-build immediately without .armed
  await orphanDelBtn.dispatch('click');
  assert.equal(orphanDelBtn.classList.contains('armed'), false, 'Orphan delete button must never enter .armed state');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(h.postedActions.length, 1);
  assert.deepEqual(h.postedActions[0], { action: 'delete-build', projectKey: 'OrphanRepo/wt-dead' });

  // Single click on non-orphan build arms two-click confirmation without posting
  const liveDelBtn = h.getEl('builds-list').children[1].children[1].children[0];
  await liveDelBtn.dispatch('click');
  assert.equal(liveDelBtn.classList.contains('armed'), true, 'Non-orphan delete button must arm first');
  assert.equal(h.postedActions.length, 1);

  await new Promise((r) => setTimeout(r, 270));
  await liveDelBtn.dispatch('click');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(h.postedActions.length, 2);
  assert.deepEqual(h.postedActions[1], { action: 'delete-build', projectKey: 'LiveRepo/wt-live' });
});

test('11. R3 & R4 UI harness: Tier 2 label/drive apply, 409 fallback & #rebuild-modal in-ram/on-disk/none modes', async () => {
  let currentPlan = {
    userDataBytes: 2048,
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
  let nextActionOverride = null;

  const h = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: true }, defenderAvailable: true },
      freeDriveLetters: ['R', 'S', 'T'],
      scan: { totalBytes: 4e9, usedBytes: 2048, freeBytes: 3.99e9, buildsBytes: 1024, cachesBytes: 1024, compilerCacheBytes: 1024, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
    },
    migrationPlanHandler: async () => ({
      ok: true,
      status: 200,
      json: async () => ({ ok: true, plan: currentPlan }),
    }),
    actionHandler: async (payload) => {
      if (nextActionOverride) {
        const fn = nextActionOverride;
        nextActionOverride = null;
        return fn(payload);
      }
      return null;
    },
  });

  await h.getEl('btn-settings').dispatch('click');

  // 11a. Label-only change -> Apply with UAC shield, submits directly without #rebuild-modal
  h.getEl('set-label').value = 'NEWLBL';
  await h.getEl('set-label').dispatch('input');
  assert.equal(h.getEl('btn-apply-label').textContent, 'Apply');
  assert.equal(h.getEl('btn-apply-shield').classList.contains('hidden'), false);
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(h.postedActions.at(-1).action, 'apply-settings');
  assert.equal(h.postedActions.at(-1).volume.label, 'NEWLBL');

  await h.pushStream({
    ...h.getSnap(),
    seq: 2,
    config: { ...h.getSnap().config, volume: { ...h.getSnap().config.volume, label: 'NEWLBL' } },
  });
  await h.getEl('btn-settings-reset').dispatch('click');

  // 11b. Drive-letter change: direct apply when unlocked & directMoveEligible=true
  h.getEl('set-drive').value = 'S';
  await h.getEl('set-drive').dispatch('change');
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(h.postedActions.at(-1).volume.driveLetter, 'S');

  // Drive-letter 409 VM_WARMUP_STALLED falls back to #rebuild-modal
  h.getEl('set-drive').value = 'S';
  await h.getEl('set-drive').dispatch('change');
  nextActionOverride = async () => ({
    ok: false,
    status: 409,
    json: async () => ({
      ok: false,
      error: 'VM warmup stalled',
      code: 'VM_WARMUP_STALLED',
      migrationPlan: { ...currentPlan, inRamEligible: false },
    }),
  });
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  await h.getEl('btn-cancel-rebuild').dispatch('click');
  await h.getEl('btn-settings-reset').dispatch('click');

  // 11c. Geometry change opens #rebuild-modal: 'in-ram' (checked by default), 'on-disk' (unchecked by default), 'none' (disabled)
  h.getEl('set-size').value = '8';
  await h.getEl('set-size').dispatch('input');
  currentPlan = { ...currentPlan, hasUserData: true, inRamEligible: true, tempRamDriveLetter: 'Z' };
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-preserve-data').checked, true);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  assert.match(h.getEl('rebuild-preserve-data-label').textContent, /Z:\\/);
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).migrationMode, 'in-ram');
  assert.equal(h.postedActions.at(-1).preserveData, true);

  // On-disk fallback when inRamEligible=false
  h.getEl('set-size').value = '8';
  await h.getEl('set-size').dispatch('input');
  currentPlan = { ...currentPlan, hasUserData: true, inRamEligible: false, inRamReason: 'Too large' };
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  assert.match(h.getEl('rebuild-preserve-data-label').textContent, /Smart On-Disk Staging/);
  h.getEl('rebuild-preserve-data').checked = true;
  await h.getEl('rebuild-preserve-data').dispatch('change');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).migrationMode, 'on-disk');
  assert.equal(h.postedActions.at(-1).preserveData, true);

  // Empty volume (hasUserData=false) -> 'none'
  h.getEl('set-size').value = '8';
  await h.getEl('set-size').dispatch('input');
  currentPlan = { ...currentPlan, hasUserData: false, userDataBytes: 0 };
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, true);
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).migrationMode, 'none');
  assert.equal(h.postedActions.at(-1).preserveData, false);

  // 11d. Locked drive-letter move with inRamEligible=true defaults to in-ram migration & shows #rebuild-lock-blocker without fallback notice
  await h.getEl('btn-settings-reset').dispatch('click');
  await h.pushStream({
    ...h.getSnap(),
    seq: 10,
    scan: {
      ...h.getSnap().scan,
      plugins: [{ pluginName: 'serial-monitor', bytes: 1024, path: 'R:\\plugins\\serial-monitor', locked: true, locks: [{ pid: process.pid }] }],
    },
  });
  currentPlan = { ...currentPlan, hasUserData: true, userDataBytes: 2048, inRamEligible: true, tempRamDriveLetter: 'Z' };
  h.getEl('set-drive').value = 'S';
  await h.getEl('set-drive').dispatch('change');
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-lock-blocker').classList.contains('hidden'), false);
  assert.match(h.getEl('rebuild-lock-blocker').textContent, /Blocked:\s*plugin 'serial-monitor'/);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  assert.equal(h.getEl('rebuild-preserve-data').checked, true);
  assert.match(h.getEl('rebuild-preserve-data-label').textContent, /Temp Dynamic RAMDisk Z:\\/);
  assert.equal(h.getEl('rebuild-impact-text').textContent.includes('Active locks prevent direct drive-letter move.'), false);
  h.getEl('rebuild-force-dismount').checked = true;
  await h.getEl('rebuild-force-dismount').dispatch('change');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).migrationMode, 'in-ram');
  assert.equal(h.postedActions.at(-1).preserveData, true);
  assert.equal(h.postedActions.at(-1).forceDismount, true);
  assert.equal(h.postedActions.at(-1).confirmRebuild, true);
});

test('12. R5 UI harness: Update AIM modal for 0 vs >0 other AIM disks & adopted direct submit', async () => {
  const planOnDisk = {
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
    onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
  };

  const h = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: {
          installed: true,
          installedVersion: '20250101',
          pinnedVersion: '20260420',
          updateTargetVersion: '20260420',
          updateTargetPinned: true,
          updateAvailable: true,
        },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [{ driveLetter: 'R', mounted: true }],
      otherAimDisksCount: 0,
      freeDriveLetters: ['R'],
      scan: { totalBytes: 4e9, usedBytes: 4096, freeBytes: 3.99e9, buildsBytes: 4096, cachesBytes: 0, compilerCacheBytes: 0, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
    },
    migrationPlanHandler: async () => ({
      ok: true,
      status: 200,
      json: async () => ({ ok: true, plan: planOnDisk }),
    }),
  });

  await h.getEl('btn-settings').dispatch('click');

  // 0 other AIM disks: #rebuild-other-disks-wrap hidden, #rebuild-preserve-data unchecked by default, confirm label 'Update AIM'
  await h.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-other-disks-wrap').classList.contains('hidden'), true);
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update AIM');
  h.getEl('rebuild-preserve-data').checked = true;
  await h.getEl('rebuild-preserve-data').dispatch('change');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).action, 'update-aim');
  assert.equal(h.postedActions.at(-1).migrationMode, 'on-disk');
  assert.equal(h.postedActions.at(-1).preserveData, true);
  assert.equal(h.postedActions.at(-1).dismountOtherAimDisks, false);

  // >0 other AIM disks: lists T:\, unchecked -> 'Update In-Place (Reboot Required)', toggle dismount -> 'Update AIM' + enables staging
  await h.pushStream({
    ...h.getSnap(),
    seq: 2,
    detectedAimDisks: [{ driveLetter: 'R', mounted: true }, { driveLetter: 'T', mounted: true }],
    otherAimDisksCount: 1,
  });
  await h.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(h.getEl('rebuild-other-disks-wrap').classList.contains('hidden'), false);
  assert.match(h.getEl('rebuild-dismount-other-disks-label').textContent, /T:\\/);
  assert.equal(h.getEl('rebuild-dismount-other-disks').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, true);
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update In-Place (Reboot Required)');

  h.getEl('rebuild-dismount-other-disks').checked = true;
  await h.getEl('rebuild-dismount-other-disks').dispatch('change');
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update AIM');
  assert.equal(h.getEl('rebuild-preserve-data').disabled, false);
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  h.getEl('rebuild-preserve-data').checked = true;
  await h.getEl('rebuild-preserve-data').dispatch('change');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).dismountOtherAimDisks, true);
  assert.equal(h.postedActions.at(-1).migrationMode, 'on-disk');

  // Adopted disk: submits update-aim directly without opening #rebuild-modal
  await h.pushStream({
    ...h.getSnap(),
    seq: 3,
    config: { ...h.getSnap().config, ownershipMode: 'adopted' },
  });
  await h.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(h.postedActions.at(-1).action, 'update-aim');
});

test('13. R6 DOM & UI harness: #btn-browse-local-aim scoped to #inst-local-aim, browseOpen/viewLocked disable, cancel & select', async () => {
  // 13a. HTML structural check
  const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
  const dom = parseHtmlDom(indexHtml);
  const browseBtn = dom.getById('btn-browse-local-aim');
  const localInput = dom.getById('inst-local-aim');
  const installCard = dom.getById('install-form-card');
  const settingsView = dom.getById('view-settings');
  assert.ok(browseBtn && localInput && installCard && settingsView);
  assert.equal(browseBtn.isDescendantOf(installCard), true, '#btn-browse-local-aim must live inside #install-form-card');
  assert.equal(browseBtn.isDescendantOf(settingsView), false, '#btn-browse-local-aim must be outside #view-settings');
  assert.equal(browseBtn.parent, localInput.parent, '#btn-browse-local-aim must share .input-with-btn wrapper with #inst-local-aim');
  assert.equal(browseBtn.parent.classes.has('input-with-btn'), true);
  assert.equal(dom.getById('set-ccache-path').parent.classes.has('input-with-btn'), false, 'R6 Browse must be scoped to #inst-local-aim only');

  // 13b. App.js harness: disable while browseOpen or viewLocked, cancel preserves, select populates
  let resolveBrowse;
  let browseMode = 'cancel';
  const h = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: true }, defenderAvailable: false },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
    browseHandler: async () => {
      if (browseMode === 'hold') {
        await new Promise((r) => { resolveBrowse = r; });
        return { ok: true, status: 200, json: async () => ({ ok: true, cancelled: false, path: 'C:\\Packages\\AIMtk20260420.zip' }) };
      }
      if (browseMode === 'select') {
        return { ok: true, status: 200, json: async () => ({ ok: true, cancelled: false, path: 'C:\\Packages\\AIMtk.cab' }) };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true, cancelled: true, path: null }) };
    },
  });

  h.getEl('inst-local-aim').value = 'C:\\Existing\\old.zip';

  // Cancel preserves existing value
  browseMode = 'cancel';
  await h.getEl('btn-browse-local-aim').dispatch('click');
  assert.equal(h.getEl('inst-local-aim').value, 'C:\\Existing\\old.zip');

  // While browseOpen -> button disabled; upon selection -> populates #inst-local-aim & re-enables
  browseMode = 'hold';
  const holdP = h.getEl('btn-browse-local-aim').dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(h.getEl('btn-browse-local-aim').disabled, true, '#btn-browse-local-aim must be disabled while ui.browseOpen');
  resolveBrowse();
  await holdP;
  assert.equal(h.getEl('btn-browse-local-aim').disabled, false);
  assert.equal(h.getEl('inst-local-aim').value, 'C:\\Packages\\AIMtk20260420.zip');

  // viewLocked disables #btn-browse-local-aim
  await h.pushStream({
    ...h.getSnap(),
    seq: 2,
    activeJob: { action: 'Install', phase: 'installing', message: 'Installing…', logs: ['Installing…'] },
  });
  assert.equal(h.getEl('btn-browse-local-aim').disabled, true, '#btn-browse-local-aim must be disabled when viewLocked');
});
