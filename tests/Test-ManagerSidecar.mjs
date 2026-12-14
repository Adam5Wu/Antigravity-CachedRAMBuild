import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import crypto from 'node:crypto';
import vm from 'node:vm';
import { execFile, execFileSync, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';
import { startManager, ensureDirSync, deleteDirectorySafe } from '../sidecars/manager/main.mjs';

const execFileAsync = promisify(execFile);

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..');

function getFreeDriveLetter() {
  const psScript = `
    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) { if ($d.Name -match '^([A-Za-z]):') { [void]$used.Add($Matches[1].ToUpperInvariant()) } }
    try {
      $b = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
      $k = $b.OpenSubKey('SOFTWARE\\AIM-tk', $false)
      if ($k) {
        foreach ($vn in @($k.GetValueNames())) {
          if ($vn -match '^([A-Za-z])_WantedDrive$') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
          elseif ($vn -eq 'WantedDrive') {
            $c = 0; if ([int]::TryParse([string]$k.GetValue($vn,''),[ref]$c) -and $c -ge 65 -and $c -le 90) { [void]$used.Add(([char]$c).ToString().ToUpperInvariant()) }
          }
        }
        $k.Close()
      }
      $b.Close()
    } catch {}
    foreach ($l in @('Q','P','O','N','M','Z','Y','X','W','V','U','T','S','R')) {
      if (-not $used.Contains($l)) { Write-Output $l; break }
    }
  `;
  const out = execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psScript], {
    encoding: 'utf8',
    windowsHide: true,
  }).trim();
  if (!/^[A-Z]$/.test(out)) {
    throw new Error(`Failed to find free drive letter: '${out}'`);
  }
  return out;
}

function buildStoredZip(files) {
  // Pure JS store (method 0) ZIP builder supporting nested POSIX entry paths
  const localParts = [];
  const cdParts = [];
  let offset = 0;

  for (const { name, data } of files) {
    const nameBuf = Buffer.from(name, 'utf8');
    const dataBuf = Buffer.isBuffer(data) ? data : Buffer.from(data, 'utf8');
    // CRC32 not checked by parseZipEntries, set 0
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt16LE(0, 6);
    lfh.writeUInt16LE(0, 8); // method 0 (store)
    lfh.writeUInt16LE(0, 10);
    lfh.writeUInt16LE(0, 12);
    lfh.writeUInt32LE(0, 14);
    lfh.writeUInt32LE(dataBuf.length, 18);
    lfh.writeUInt32LE(dataBuf.length, 22);
    lfh.writeUInt16LE(nameBuf.length, 26);
    lfh.writeUInt16LE(0, 28);
    localParts.push(lfh, nameBuf, dataBuf);

    const cdfh = Buffer.alloc(46);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE(20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt16LE(0, 8);
    cdfh.writeUInt16LE(0, 10);
    cdfh.writeUInt16LE(0, 12);
    cdfh.writeUInt16LE(0, 14);
    cdfh.writeUInt32LE(0, 16);
    cdfh.writeUInt32LE(dataBuf.length, 20);
    cdfh.writeUInt32LE(dataBuf.length, 24);
    cdfh.writeUInt16LE(nameBuf.length, 28);
    cdfh.writeUInt16LE(0, 30);
    cdfh.writeUInt16LE(0, 32);
    cdfh.writeUInt16LE(0, 34);
    cdfh.writeUInt16LE(0, 36);
    cdfh.writeUInt32LE(0, 38);
    cdfh.writeUInt32LE(offset, 42);
    cdParts.push(cdfh, nameBuf);

    offset += 30 + nameBuf.length + dataBuf.length;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(files.length, 8);
  eocd.writeUInt16LE(files.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, cdBuf, eocd]);
}

function getProcessStartFileTimeUtc(pid) {
  return execFileSync(
    'powershell.exe',
    [
      '-NoProfile',
      '-Command',
      `(Get-Process -Id ${pid}).StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)`,
    ],
    { encoding: 'utf8', windowsHide: true }
  ).trim();
}

function createSubst(driveLetter, backingDir) {
  execFileSync('subst', [`${driveLetter}:`, backingDir], { windowsHide: true });
}

function removeSubst(driveLetter) {
  try {
    execFileSync('subst', [`${driveLetter}:`, '/d'], { windowsHide: true });
  } catch {}
}

async function createIsolatedFixture(opts = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-sidecar-test-'));
  const appDataDir = path.join(root, 'appData');
  const elevatedDataDir = path.join(root, 'elevData');
  const workRoot = path.join(root, 'work');
  const ramBacking = path.join(root, 'ramBacking');
  fs.mkdirSync(appDataDir, { recursive: true });
  fs.mkdirSync(elevatedDataDir, { recursive: true });
  fs.mkdirSync(workRoot, { recursive: true });
  fs.mkdirSync(ramBacking, { recursive: true });

  const ramDrive = opts.driveLetter || getFreeDriveLetter();
  let substActive = false;
  if (opts.mountSubst !== false) {
    createSubst(ramDrive, ramBacking);
    substActive = true;
  }

  const runnerPath = path.join(root, 'Invoke-ElevatedRunner.ps1');
  fs.writeFileSync(runnerPath, '# dummy runner\n');
  const savedRunnerEnv = process.env.ELEVATED_EXEC_RUNNER_PATH;
  process.env.ELEVATED_EXEC_RUNNER_PATH = runnerPath;

  const elevRequests = [];
  let elevHandler = async (reqBody) => ({
    httpStatus: 200,
    events: [
      { event: 'state', data: { state: 'AWAITING_CLICK1' } },
      { event: 'state', data: { state: 'RUNNING' } },
      { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
      { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
    ],
  });

  const mockElevServer = http.createServer((req, res) => {
    if (req.url === '/ipc/requests' && req.method === 'POST') {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', async () => {
        const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        elevRequests.push(body);
        const plan = await elevHandler(body);
        if (plan.httpStatus && plan.httpStatus !== 200) {
          res.writeHead(plan.httpStatus, { 'Content-Type': 'application/json; charset=utf-8' });
          res.end(JSON.stringify(plan.json || { ok: false, outcome: 'ERROR', exitCode: 1204, message: 'Mock error' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
        for (const ev of plan.events || []) {
          res.write(`event: ${ev.event}\n`);
          res.write(`data: ${JSON.stringify(ev.data)}\n\n`);
        }
        res.end();
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise((resolve) => mockElevServer.listen(0, '127.0.0.1', resolve));
  const elevPort = mockElevServer.address().port;
  fs.writeFileSync(
    path.join(elevatedDataDir, 'runtime.json'),
    JSON.stringify({ port: elevPort, token: 'elev-tok', pid: process.pid })
  );

  let probeState = opts.probeState || {
    aimToolkit: { installed: true, version: '20250101', rebootPending: false },
    aimDisks: [],
    defenderAvailable: true,
    freeDriveLetters: [ramDrive],
    recommendedDriveLetter: ramDrive,
    recommendedSizeGB: 4,
    maxStaticSizeGB: 8,
    totalVisibleMemoryGB: 16,
  };

  let fetchImpl = opts.fetchImpl || (async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }));

  const explorerRefreshes = [];
  const uiToken = 'test-ui-tok';
  const handle = await startManager({
    appDataDir,
    elevatedDataDir,
    webPort: 0,
    uiToken,
    skipAclHardening: true,
    useInProcessMutexOnly: opts.useInProcessMutexOnly !== undefined ? opts.useInProcessMutexOnly : true,
    registerSignalHandlers: false,
    disableAutoScan: true,
    userSid: 'S-1-5-21-1000-2000-3000',
    refreshExplorerVolume: async (info) => { explorerRefreshes.push(info); },
    probeSystem: async () => (typeof probeState === 'function' ? probeState() : probeState),
    fetchImpl: (url, init) => {
      if (String(url).startsWith('http://127.0.0.1:')) {
        return globalThis.fetch(url, init);
      }
      return fetchImpl(url, init);
    },
    resolveProcessStartTimes: opts.resolveProcessStartTimes,
  });

  const apiPost = (reqPath, body = {}) =>
    new Promise((resolve, reject) => {
      const payload = JSON.stringify(body);
      const req = http.request(
        {
          hostname: '127.0.0.1',
          port: handle.webPort,
          path: reqPath,
          method: 'POST',
          agent: false,
          headers: {
            'Content-Type': 'application/json',
            'Content-Length': Buffer.byteLength(payload, 'utf8'),
            'x-sidecar-token': uiToken,
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => {
            const text = Buffer.concat(chunks).toString('utf8');
            let json = null;
            try { json = JSON.parse(text); } catch {}
            resolve({
              status: res.statusCode,
              ok: res.statusCode >= 200 && res.statusCode < 300,
              json,
              text,
            });
          });
        }
      );
      req.on('error', reject);
      req.end(payload);
    });

  const ipcNotify = async (eventObj, bearer = handle.ipcBearerToken) => {
    const headers = { 'Content-Type': 'application/json' };
    if (bearer !== null) headers.Authorization = `Bearer ${bearer}`;
    const resp = await fetch(`http://127.0.0.1:${handle.ipcPort}/ipc/notify`, {
      method: 'POST',
      headers,
      body: JSON.stringify(eventObj),
    });
    const json = await resp.json().catch(() => null);
    return { status: resp.status, json };
  };

  const cleanup = async () => {
    await handle.close();
    await new Promise((resolve) => mockElevServer.close(resolve));
    if (substActive) {
      removeSubst(ramDrive);
      substActive = false;
    }
    if (savedRunnerEnv === undefined) delete process.env.ELEVATED_EXEC_RUNNER_PATH;
    else process.env.ELEVATED_EXEC_RUNNER_PATH = savedRunnerEnv;
    deleteDirectorySafe(root);
  };

  return {
    root,
    appDataDir,
    elevatedDataDir,
    workRoot,
    ramBacking,
    ramDrive,
    handle,
    elevRequests,
    explorerRefreshes,
    setElevHandler: (fn) => { elevHandler = fn; },
    setProbeState: (s) => { probeState = s; },
    setFetchImpl: (fn) => { fetchImpl = fn; },
    setSubstMounted: (mounted) => {
      if (mounted && !substActive) { createSubst(ramDrive, ramBacking); substActive = true; }
      if (!mounted && substActive) { removeSubst(ramDrive); substActive = false; }
    },
    apiPost,
    ipcNotify,
    cleanup,
  };
}

test('1. Dormant startup, prerequisite strip, multi-disk & legacy adoption discovery + take-over', async () => {
  const secondDrive = getFreeDriveLetter();
  // Pick a distinct drive letter for second mock disk (not mounted as subst, or check suggestedRootSubfolder)
  const fx = await createIsolatedFixture({ useInProcessMutexOnly: false });
  try {
    const configPath = path.join(fx.handle.dataDir, 'config.json');
    assert.equal(fs.existsSync(configPath), false, 'Boot must not create or mutate config.json');

    // Legacy builds\LegacyRepo\wt-old without .rambuild-meta.json on ramDrive
    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'LegacyRepo', 'wt-old', '.pio'), { recursive: true });

    // Create a second backing dir on a different subst drive to test suggestedRootSubfolder === 'rambuild'
    const secondBacking = path.join(fx.root, 'secondBacking');
    fs.mkdirSync(secondBacking, { recursive: true });
    fs.writeFileSync(path.join(secondBacking, 'notes.txt'), 'external user data');
    const altDrive = secondDrive === fx.ramDrive ? 'M' : secondDrive;
    let altSubst = false;
    try {
      createSubst(altDrive, secondBacking);
      altSubst = true;
    } catch {
      altSubst = false;
    }

    try {
      fx.setProbeState({
        aimToolkit: { installed: true, version: '20250101', rebootPending: false },
        aimDisks: [
          { driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'LEGACY', freeBytes: 1e9 },
          ...(altSubst ? [{ driveLetter: altDrive, mounted: true, sizeGB: 2, dynamic: false, blockSizeExp: 16, label: 'OTHER', freeBytes: 1e9 }] : []),
        ],
        defenderAvailable: false,
        freeDriveLetters: ['Q'],
        recommendedDriveLetter: 'Q',
      });

      // Verify elevatedExec status detection (ready vs runner_not_installed vs sidecar_stopped vs not_installed)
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
      const sNoRunner = await fx.apiPost('/api/state');
      assert.equal(sNoRunner.json.state.prerequisites.elevatedExec.status, 'runner_not_installed');

      fs.rmSync(path.join(fx.elevatedDataDir, 'runtime.json'));
      const sNoSidecar = await fx.apiPost('/api/state');
      assert.equal(sNoSidecar.json.state.prerequisites.elevatedExec.status, 'not_installed');

      fs.writeFileSync(runnerFile, '# restored\n');
      fs.writeFileSync(path.join(fx.elevatedDataDir, 'runtime.json'), JSON.stringify({ port: 1, token: 'x', pid: 999999 }));
      const sStopped = await fx.apiPost('/api/state');
      assert.equal(sStopped.json.state.prerequisites.elevatedExec.status, 'sidecar_stopped');

      // Adopt existing ramDrive (0 UAC / 0 elevated-exec calls)
      const adoptRes = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive });
      assert.equal(adoptRes.status, 200);
      assert.equal(fx.elevRequests.length, 0, 'Adopt must make 0 elevated-exec calls');
      assert.equal(adoptRes.json.state.config.state, 'active');
      assert.equal(adoptRes.json.state.config.ownershipMode, 'adopted');

      const projects = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'projects.json'), 'utf8'));
      assert.ok(projects.projects['LegacyRepo\\wt-old'], 'Adoption discovery must populate LegacyRepo\\wt-old');

      // Take-over transitions adopted -> managed
      const takeRes = await fx.apiPost('/api/action', { action: 'take-over' });
      assert.equal(takeRes.status, 200);
      assert.equal(takeRes.json.state.config.ownershipMode, 'managed');
    } finally {
      if (altSubst) removeSubst(altDrive);
    }
  } finally {
    await fx.cleanup();
  }
});

test('2. Install validation (400 guards), SourceForge/GitHub mock fetch (ZipSlip/HTML/SHA-256) & update-aim -UpdateOnly', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  const savedUserProfile = process.env.USERPROFILE;
  const savedPath = process.env.PATH;
  const fakeHome = path.join(fx.root, 'fakeHome');
  fs.mkdirSync(fakeHome, { recursive: true });
  process.env.USERPROFILE = fakeHome;
  process.env.PATH = (savedPath || '').split(';').filter((seg) => seg && !fs.existsSync(path.join(seg, 'ccache.exe'))).join(';');

  try {
    // 400 validation guards (including !Number.isInteger(blockSizeExp) and invalid rootSubfolder)
    for (const badSub of ['bad space', 'builds', '../x', 'CON']) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, rootSubfolder: badSub });
      assert.equal(r.status, 400, `Expected 400 for rootSubfolder='${badSub}', got ${r.status}`);
    }
    for (const badBlock of [17.5, 'abc', 99, null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, blockSizeExp: badBlock });
      assert.equal(r.status, 400, `Expected 400 for blockSizeExp=${badBlock}, got ${r.status}`);
    }
    for (const badSize of [0, -1, 1.5, 'abc', null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, sizeGB: badSize });
      assert.equal(r.status, 400, `Expected 400 for sizeGB=${badSize}, got ${r.status}`);
    }
    const rNullLabel = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, label: null });
    assert.equal(rNullLabel.status, 400, `Expected 400 for label=null, got ${rNullLabel.status}`);

    // Reactive ccache state with fakeHome (no Scoop ccache)
    fx.setProbeState({
      aimToolkit: { installed: false, version: null, rebootPending: false },
      aimDisks: [],
      defenderAvailable: true,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const sInit = await fx.apiPost('/api/state');
    assert.equal(sInit.json.state.prerequisites.ccache.installed, false);

    // 2a. HTML interstitial rejection
    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const aimZipDl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260101/AIMtk.zip';
    const validAimZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-valid-cab') }]);
    const validAimSha = crypto.createHash('sha256').update(validAimZip).digest('hex');

    let aimMode = 'html';
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            release: { filename: '/20260101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl },
          }),
        };
      }
      if (url === aimZipDl) {
        if (aimMode === 'html') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('<!DOCTYPE html><html>wait</html>') };
        if (aimMode === 'badbytes') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('short') };
        if (aimMode === 'badsha') return { ok: true, status: 200, arrayBuffer: async () => Buffer.alloc(validAimZip.length, 0x41) };
        if (aimMode === 'zipslip') {
          const evilZip = buildStoredZip([{ name: '../evil.txt', data: Buffer.from('x') }, { name: 'files.cab', data: Buffer.from('MSCF') }]);
          const evilSha = crypto.createHash('sha256').update(evilZip).digest('hex');
          return { ok: true, status: 200, arrayBuffer: async () => evilZip };
        }
        return { ok: true, status: 200, arrayBuffer: async () => validAimZip };
      }
      if (url.includes('api.github.com/repos/ccache/ccache/releases/latest')) {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        const ccSha = crypto.createHash('sha256').update(ccZip).digest('hex');
        return {
          ok: true,
          status: 200,
          json: async () => ({
            assets: [{ name: 'ccache-4.10-windows-x86_64.zip', browser_download_url: 'https://github.com/ccache.zip', digest: `sha256:${ccSha}` }],
          }),
        };
      }
      if (url === 'https://github.com/ccache.zip') {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        return { ok: true, status: 200, arrayBuffer: async () => ccZip };
      }
      return { ok: false, status: 404 };
    });

    const rHtml = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rHtml.status, 500);
    assert.match(rHtml.json.error, /HTML interstitial/i);

    aimMode = 'badbytes';
    const rBytes = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rBytes.status, 500);
    assert.match(rBytes.json.error, /size mismatch/i);

    aimMode = 'badsha';
    const rSha = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rSha.status, 500);
    assert.match(rSha.json.error, /SHA-256 mismatch/i);

    // ZipSlip test with matching sha/bytes in metadata
    const evilZip = buildStoredZip([{ name: '../evil.txt', data: Buffer.from('x') }, { name: 'files.cab', data: Buffer.from('MSCF') }]);
    const evilSha = crypto.createHash('sha256').update(evilZip).digest('hex');
    const origFetch = fx;
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return { ok: true, status: 200, json: async () => ({ release: { filename: '/20260101/AIMtk.zip', sha256sum: evilSha, bytes: evilZip.length, url: aimZipDl } }) };
      }
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => evilZip };
      return { ok: false, status: 404 };
    });
    const rZipSlip = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rZipSlip.status, 500);
    assert.match(rZipSlip.json.error, /Unsafe ZIP entry/i);

    // Valid AIMtk.zip + portable GitHub ccache extraction
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return { ok: true, status: 200, json: async () => ({ release: { filename: '/20260101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }) };
      }
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => validAimZip };
      if (url.includes('api.github.com/repos/ccache/ccache/releases/latest')) {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        const ccSha = crypto.createHash('sha256').update(ccZip).digest('hex');
        return {
          ok: true,
          status: 200,
          json: async () => ({
            assets: [{ name: 'ccache-4.10-windows-x86_64.zip', browser_download_url: 'https://github.com/ccache.zip', digest: `sha256:${ccSha}` }],
          }),
        };
      }
      if (url === 'https://github.com/ccache.zip') {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        return { ok: true, status: 200, arrayBuffer: async () => ccZip };
      }
      return { ok: false, status: 404 };
    });

    const rOk = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: true });
    assert.equal(rOk.status, 200);
    assert.equal(rOk.json.state.config.state, 'active');
    assert.ok(fs.existsSync(path.join(fx.handle.dataDir, 'bin', 'ccache.exe')), 'Portable ccache.exe must be extracted into DATA_DIR\\bin');

    // Adopt-style ownership preserved & -UpdateOnly passed on update-aim
    const curCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    curCfg.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(curCfg, null, 2));

    fx.elevRequests.length = 0;
    const rUpd = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true });
    assert.equal(rUpd.status, 200);
    assert.equal(fx.elevRequests.length, 1);
    assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly'), 'update-aim must pass -UpdateOnly to Elevated-AimProvisioner.ps1');
    assert.equal(rUpd.json.state.config.ownershipMode, 'adopted', 'update-aim must preserve ownershipMode');

    // update-aim while dormant must preserve state='dormant' even if driveLetter exists on disk
    const dormantCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    dormantCfg.state = 'dormant';
    dormantCfg.ownershipMode = 'managed';
    dormantCfg.volume.driveLetter = fx.ramDrive;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(dormantCfg, null, 2));
    fx.elevRequests.length = 0;
    const rUpdDormant = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true });
    assert.equal(rUpdDormant.status, 200);
    assert.equal(rUpdDormant.json.state.config.state, 'dormant', 'update-aim while dormant must stay dormant');
  } finally {
    if (savedUserProfile === undefined) delete process.env.USERPROFILE;
    else process.env.USERPROFILE = savedUserProfile;
    if (savedPath === undefined) delete process.env.PATH;
    else process.env.PATH = savedPath;
    await fx.cleanup();
  }
});

test('3. 3-tier settings smart diff, rootSubfolder migration (with/without plugins), rebuild tier & app.js VM dirty-form test', async () => {
  const fx = await createIsolatedFixture();
  try {
    // Seed active project with junction + nested .pio\libdeps junction
    const projDir = path.join(fx.workRoot, 'ProjA');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

    const ramBuildRoot = path.join(`${fx.ramDrive}:\\`, 'builds', '_projects');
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

    // 3a. Instant tier (ccacheMaxSizeMB) -> 0 elevated calls
    const rInst = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1536 } });
    assert.equal(rInst.status, 200);
    assert.equal(rInst.json.tier, 'instant');
    assert.equal(fx.elevRequests.length, 0);
    assert.match(fs.readFileSync(path.join(`${fx.ramDrive}:\\`, 'cache', 'ccache', 'ccache.conf'), 'utf8'), /max_size = 1536Mi/);

    // 3b. Instant rootSubfolder migration WITHOUT plugins\ directory present
    deleteDirectorySafe(path.join(`${fx.ramDrive}:\\`, 'plugins'));
    const rMove1 = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb' } });
    assert.equal(rMove1.status, 200, `rMove1 failed (${rMove1.status}): ${JSON.stringify(rMove1.json)}`);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'builds', projKeyHash)));

    // 3c. Instant rootSubfolder migration WITH plugins\ directory present -> moves plugins\ and relinks junctions
    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug'), { recursive: true });
    fs.writeFileSync(path.join(`${fx.ramDrive}:\\`, 'crb', 'plugins', 'demo-plug', 'd.txt'), 'ok');
    const rMove2 = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'crb2' } });
    assert.equal(rMove2.status, 200, `rMove2 failed (${rMove2.status}): ${JSON.stringify(rMove2.json)}`);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb2', 'plugins', 'demo-plug', 'd.txt')));
    const { stdout: newPioOut } = await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
    ], { encoding: 'utf8', windowsHide: true });
    const newPioTarget = newPioOut.trim();
    assert.equal(newPioTarget.toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'crb2', 'builds', projKeyHash, '.pio').toLowerCase());

    // 3d. Security tier (defenderExclusion)
    const rSec = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
    assert.equal(rSec.status, 200);
    assert.equal(rSec.json.tier, 'security');
    assert.equal(fx.elevRequests.at(-1).args[1], 'SetDefenderExclusion');

    // 3d-2. Combined rootSubfolder + defenderExclusion returns highest executed tier ('security')
    const elevCountBeforeCombo = fx.elevRequests.length;
    const rCombo = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { rootSubfolder: 'crb3' },
      volume: { defenderExclusion: false },
    });
    assert.equal(rCombo.status, 200, `rCombo failed: ${JSON.stringify(rCombo.json)}`);
    assert.equal(rCombo.json.tier, 'security', 'Combined rootSubfolder + defenderExclusion must return tier=security');
    assert.equal(fx.elevRequests.length, elevCountBeforeCombo + 1);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'crb3', 'builds', projKeyHash)));

    // 3d-3. Instant rootSubfolder migration BACK to '' (drive root) and verify .pio junction relinks
    const rMoveBack = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: '' } });
    assert.equal(rMoveBack.status, 200, `rMoveBack failed (${rMoveBack.status}): ${JSON.stringify(rMoveBack.json)}`);
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash)));
    assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'plugins', 'demo-plug', 'd.txt')));
    const { stdout: backPioOut } = await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
    ], { encoding: 'utf8', windowsHide: true });
    assert.equal(backPioOut.trim().toLowerCase(), path.join(`${fx.ramDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());

    // 3e. Volume rebuild tier requires confirmRebuild: true (400 without it)
    const rNoConfirm = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'NEWLBL' } });
    assert.equal(rNoConfirm.status, 400);

    // Adopted blocks rebuild (409)
    const cfgObj = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgObj.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgObj));
    const rAdoptedBlk = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'NEWLBL' }, confirmRebuild: true });
    assert.equal(rAdoptedBlk.status, 409);

    // Switch back to managed and test successful rebuild relinking to another drive letter
    cfgObj.ownershipMode = 'managed';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgObj));
    const newDrive = getFreeDriveLetter();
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
      assert.equal(rRebuild.status, 200, `Expected 200 on rebuild, got ${rRebuild.status}: ${JSON.stringify(rRebuild.json)}`);
      assert.equal(rRebuild.json.tier, 'rebuild');
      assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: newDrive, oldDriveLetter: fx.ramDrive }]);
      const { stdout: relinkedOut } = await execFileAsync('powershell.exe', [
        '-NoProfile', '-Command',
        `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; Write-Output (Get-JunctionTarget -Path '${path.join(projDir, '.pio')}')`,
      ], { encoding: 'utf8', windowsHide: true });
      const relinkedTarget = relinkedOut.trim();
      assert.equal(relinkedTarget.toLowerCase(), path.join(`${newDrive}:\\`, 'builds', projKeyHash, '.pio').toLowerCase());
    } finally {
      if (newSubst) removeSubst(newDrive);
    }

    // 3f. app.js VM test: dirty field highlighting, stream snapshot protection, Reset, and 2-click 250ms/1500ms guard
    const appJsCode = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'app.js'), 'utf8');
    const elements = new Map();
    const fieldRows = new Map();
    const makeClassList = () => {
      const s = new Set();
      return {
        add: (...c) => c.forEach((x) => s.add(x)),
        remove: (...c) => c.forEach((x) => s.delete(x)),
        toggle: (x, f) => (f === undefined ? (s.has(x) ? s.delete(x) : s.add(x)) : f ? s.add(x) : s.delete(x)),
        contains: (x) => s.has(x),
      };
    };
    const makeEl = (id = '', tagName = 'DIV') => {
      const listeners = new Map();
      const children = [];
      const el = {
        id,
        tagName,
        type: tagName === 'INPUT' ? 'text' : '',
        value: '',
        checked: false,
        disabled: false,
        textContent: '',
        innerHTML: '',
        style: {},
        dataset: {},
        children,
        classList: makeClassList(),
        setAttribute: () => {},
        appendChild: (c) => { children.push(c); return c; },
        append: (...c) => children.push(...c),
        remove: () => {},
        querySelector: (sel) => (sel === '.clear-audit-label' ? el._lbl || null : null),
        addEventListener: (t, fn) => {
          if (!listeners.has(t)) listeners.set(t, []);
          listeners.get(t).push(fn);
        },
        dispatch: async (t, ev = {}) => {
          for (const fn of listeners.get(t) || []) await fn({ preventDefault: () => {}, ...ev });
        },
      };
      return el;
    };
    const getEl = (id) => {
      if (!elements.has(id)) {
        const tag = id.startsWith('set-drive') || id.startsWith('set-block') || id.startsWith('inst-drive') || id.startsWith('inst-block') || id.startsWith('adopt-disk-select') ? 'SELECT' : 'INPUT';
        const el = makeEl(id, tag);
        if (['set-dynamic', 'set-defender', 'set-ccache-enabled', 'set-warmup-enabled', 'set-manual-readme', 'inst-dynamic', 'inst-defender', 'inst-ccache', 'dormant-update-aim', 'chk-uninstall-driver', 'rebuild-force-dismount'].includes(id)) {
          el.type = 'checkbox';
        }
        elements.set(id, el);
      }
      return elements.get(id);
    };
    for (const f of ['volume.driveLetter', 'volume.sizeGB', 'volume.blockSizeExp', 'volume.label', 'volume.dynamic', 'volume.defenderExclusion', 'build.rootSubfolder', 'build.ccacheEnabled', 'build.ccacheMaxSizeMB', 'build.ccachePath', 'build.vmWarmupEnabled', 'build.vmWarmupTriggerMB', 'build.vmWarmupTargetMB', 'build.lowSpaceWarnMB', 'build.generateManualReadme']) {
      fieldRows.set(f, makeEl(`row-${f}`));
    }
    let snapObj = {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
      },
      prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '1' }, ccache: { installed: true }, defenderAvailable: true },
      freeDriveLetters: ['R'],
      scan: { totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
    };
    const postedActions = [];
    let streamResolver = null;
    const docListeners = new Map();
    const docEl = { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} };
    const docObj = {
      documentElement: docEl,
      visibilityState: 'visible',
      getElementById: getEl,
      createElement: (tag) => makeEl('', tag.toUpperCase()),
      querySelector: (sel) => {
        const m = sel.match(/\.field-row\[data-field="([^"]+)"\]/);
        return m ? fieldRows.get(m[1]) || null : null;
      },
      addEventListener: (t, fn) => {
        if (!docListeners.has(t)) docListeners.set(t, []);
        docListeners.get(t).push(fn);
      },
    };
    const ctx = vm.createContext({
      console, setTimeout, clearTimeout, Date, Map, Set, Array, Number, String, Boolean, Math, JSON, Error, Headers,
      AbortController,
      ResizeObserver: class { observe() {} },
      MutationObserver: class { observe() {} },
      getComputedStyle: () => ({ color: 'rgb(255, 255, 255)' }),
      document: docObj,
      window: {
        addEventListener: () => {},
        sidecar: {
          fetch: async (p, opts = {}) => {
            if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
            if (p === '/api/stream') return new Promise((resolve) => { streamResolver = resolve; });
            if (p === '/api/action') {
              const payload = JSON.parse(opts.body);
              postedActions.push(payload);
              return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
            }
            return { ok: true, status: 200, json: async () => ({ ok: true }) };
          },
        },
      },
    });
    ctx.globalThis = ctx;
    vm.runInContext(appJsCode, ctx);
    await new Promise((r) => setTimeout(r, 20));
    await getEl('btn-settings').dispatch('click');
    assert.equal(getEl('set-ccache-max').value, '2048');

    // Dirty field highlighting + snapshot protection
    getEl('set-ccache-max').value = '4096';
    await getEl('set-ccache-max').dispatch('input');
    assert.equal(fieldRows.get('build.ccacheMaxSizeMB').classList.contains('is-dirty'), true);

    snapObj = { ...snapObj, seq: 2, config: { ...snapObj.config, build: { ...snapObj.config.build, ccacheMaxSizeMB: 1024 } } };
    if (streamResolver) streamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(getEl('set-ccache-max').value, '4096', 'Incoming /api/stream snapshot must NOT clobber dirty draft input');

    // Reset reverts to latest saved value
    await getEl('btn-settings-reset').dispatch('click');
    assert.equal(getEl('set-ccache-max').value, '1024');
    assert.equal(fieldRows.get('build.ccacheMaxSizeMB').classList.contains('is-dirty'), false);

    // Group-box enable/disable toggling (ccache & Hyper-V VM)
    assert.equal(getEl('set-ccache-max').disabled, false);
    assert.equal(getEl('set-ccache-path').disabled, false);
    assert.equal(getEl('set-ccache-group').classList.contains('is-group-disabled'), false);
    getEl('set-ccache-enabled').checked = false;
    await getEl('set-ccache-enabled').dispatch('change');
    assert.equal(getEl('set-ccache-max').disabled, true);
    assert.equal(getEl('set-ccache-path').disabled, true);
    assert.equal(getEl('set-ccache-group').classList.contains('is-group-disabled'), true);
    assert.equal(getEl('btn-apply-label').textContent, 'Apply');
    assert.equal(getEl('btn-apply-shield').classList.contains('hidden'), true);

    assert.equal(getEl('set-warmup-trigger').disabled, true);
    assert.equal(getEl('set-warmup-target').disabled, true);
    assert.equal(getEl('set-warmup-group').classList.contains('is-group-disabled'), true);
    getEl('set-warmup-enabled').checked = true;
    await getEl('set-warmup-enabled').dispatch('change');
    assert.equal(getEl('set-warmup-trigger').disabled, false);
    assert.equal(getEl('set-warmup-target').disabled, false);
    assert.equal(getEl('set-warmup-group').classList.contains('is-group-disabled'), false);

    // Security dirty shows UAC shield on Apply; volume dirty switches to Apply & Rebuild… with warn class
    await getEl('btn-settings-reset').dispatch('click');
    getEl('set-defender').checked = true;
    await getEl('set-defender').dispatch('change');
    assert.equal(getEl('btn-apply-label').textContent, 'Apply');
    assert.equal(getEl('btn-apply-shield').classList.contains('hidden'), false);

    getEl('set-size').value = '8';
    await getEl('set-size').dispatch('input');
    assert.equal(getEl('btn-apply-label').textContent, 'Apply & Rebuild…');
    assert.equal(getEl('btn-apply-shield').classList.contains('hidden'), false);
    assert.equal(getEl('btn-settings-apply').classList.contains('warn'), true);
    await getEl('btn-settings-reset').dispatch('click');

    // Managed vs Adopted uninstall button label, idleLabel, and UAC shield visibility
    assert.equal(getEl('btn-uninstall-label').textContent, 'Remove');
    assert.equal(getEl('btn-uninstall-label').dataset.idleLabel, 'Remove');
    assert.equal(getEl('btn-uninstall-shield').classList.contains('hidden'), false);

    snapObj = { ...snapObj, seq: 3, config: { ...snapObj.config, ownershipMode: 'adopted' } };
    if (streamResolver) streamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) });
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(getEl('btn-uninstall-label').textContent, 'Disconnect');
    assert.equal(getEl('btn-uninstall-label').dataset.idleLabel, 'Disconnect');
    assert.equal(getEl('btn-uninstall-shield').classList.contains('hidden'), true);

    // 2-click 250ms anti-double-click guard & 1500ms timeout disarm
    await getEl('btn-settings-back').dispatch('click');
    const clearBtn = getEl('btn-clear-caches');
    clearBtn._lbl = makeEl('lbl', 'SPAN');
    clearBtn._lbl.textContent = 'Clear Caches';
    clearBtn.disabled = false;
    await clearBtn.dispatch('click'); // Click 1 arms
    assert.equal(clearBtn.classList.contains('armed'), true);
    await clearBtn.dispatch('click'); // Immediate Click 2 (<250ms) ignored!
    assert.equal(postedActions.filter((a) => a.action === 'clear-caches').length, 0);
    await new Promise((r) => setTimeout(r, 1600)); // Timeout disarms
    assert.equal(clearBtn.classList.contains('armed'), false);
    await clearBtn.dispatch('click'); // Re-arm
    await new Promise((r) => setTimeout(r, 300)); // Past 250ms guard
    await clearBtn.dispatch('click'); // Click 2 confirms!
    assert.equal(postedActions.filter((a) => a.action === 'clear-caches').length, 1);

    // Abort long poll loop cleanly via visibilitychange
    docObj.visibilityState = 'hidden';
    for (const fn of docListeners.get('visibilitychange') || []) fn();
    if (streamResolver) streamResolver({ ok: false, status: 500, json: async () => ({}) });
  } finally {
    await fx.cleanup();
  }
});

test('4. Active dashboard usage bar, junction non-double-counting, locks & 2-click delete', async () => {
  const fx = await createIsolatedFixture();
  const childProcs = [];
  try {
    const projDir = path.join(fx.workRoot, 'ProjScan');
    fs.mkdirSync(projDir, { recursive: true });
    execFileSync('git', ['-C', projDir, 'init'], { windowsHide: true });
    fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
    fs.writeFileSync(path.join(projDir, '.gitignore'), '.pio/\n');

    const { stdout: projKeyOut4 } = await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${projDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output $c.ProjectKey`,
    ], { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true });
    const projKey = projKeyOut4.trim();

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

    // External file outside builds/cache/plugins/temp
    fs.writeFileSync(path.join(`${fx.ramDrive}:\\`, 'external.bin'), Buffer.alloc(4096));

    const s1 = await fx.apiPost('/api/state');
    const row1 = s1.json.state.scan.builds.find((b) => b.projectKey === projKey);
    assert.ok(row1);
    assert.ok(row1.bytes < 100000, `lstat scanner double-counted junction! buildsBytes=${row1.bytes}`);
    assert.ok(s1.json.state.scan.otherBytes > 0, 'otherBytes must be > 0 for external.bin');

    // Live child lock + malformed dead vs unparseable
    const sleeper = spawn('powershell.exe', ['-NoProfile', '-Command', 'Start-Sleep -Seconds 60'], { windowsHide: true });
    childProcs.push(sleeper);
    const liveFt = getProcessStartFileTimeUtc(sleeper.pid);
    const locksDir = path.join(ramBuildDir, '.build-locks');
    fs.mkdirSync(locksDir, { recursive: true });
    const liveLockPath = path.join(locksDir, `${sleeper.pid}-${liveFt}.json`);
    const badJsonDead = path.join(locksDir, '999999-111111111111111111.json');
    const unparseable = path.join(locksDir, 'unparseable.json');
    fs.writeFileSync(liveLockPath, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'build', command: 'pio run' }));
    fs.writeFileSync(badJsonDead, '{corrupt');
    fs.writeFileSync(unparseable, '{corrupt');

    const sLocked = await fx.apiPost('/api/state');
    const rowLocked = sLocked.json.state.scan.builds.find((b) => b.projectKey === projKey);
    assert.equal(rowLocked.locked, true);
    assert.equal(rowLocked.hasBuildLock, true);
    assert.equal(fs.existsSync(badJsonDead), false, 'Dead PID filename-fallback lock must be pruned');
    assert.equal(fs.existsSync(unparseable), true, 'Unparseable non-matching filename must never be pruned');

    // Shell lock kind check
    fs.writeFileSync(liveLockPath, JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, kind: 'shell', command: 'Enter-BuildEnv' }));
    const sShell = await fx.apiPost('/api/state');
    assert.equal(sShell.json.state.scan.builds.find((b) => b.projectKey === projKey).hasShellLock, true);

    const delBlocked = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: projKey });
    assert.equal(delBlocked.status, 409);

    sleeper.kill();
    await new Promise((r) => setTimeout(r, 400));

    const delOk = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: projKey });
    assert.equal(delOk.status, 200);
    assert.equal(fs.existsSync(ramBuildDir), false, 'RAM build tree must be deleted');
    assert.equal(fs.existsSync(path.join(projDir, '.pio')), false, 'SSD junction .pio must be unlinked');
    assert.equal(fs.existsSync(path.join(poolLib, 'big.bin')), true, 'Pooled pio-libdeps target must NOT be deleted when delete-build removes junction');
  } finally {
    for (const p of childProcs) { try { p.kill(); } catch {} }
    await fx.cleanup();
  }
});

test('5. plugins/ scanning, check-after-publish TOCTOU race, clear-caches/clear-pooled-deps & /ipc/notify', async () => {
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
      for (const p of pids) {
        if (p === sleeper.pid) m.set(p, liveFt);
      }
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

    // Cache & temp fixtures for clear-caches / clear-pooled-deps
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

    // Check-after-publish TOCTOU verification: seed lock and prove pendingJob is already written on disk BEFORE scanLocks resolves locks
    fs.writeFileSync(
      path.join(smLocks, `${sleeper.pid}-${liveFt}.json`),
      JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'monitor', reason: 'rfc2217://127.0.0.1:3030' })
    );
    injectRaceOnScan = true;
    const raceMove = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'raced' } });
    assert.equal(raceMove.status, 409, 'Check-after-publish race must abort with 409');
    assert.equal(observedPendingDuringScan, true, 'config.json must have pendingJob published BEFORE scanLocks runs');
    const postRaceCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(postRaceCfg.pendingJob, null, 'pendingJob must be rolled back to null on race abort');

    // Now live plugin lock exists: verify scan + hard-lock blocks
    const sScan = await fx.apiPost('/api/state');
    assert.ok(sScan.json.state.scan.pluginsBytes > 0);
    assert.equal(sScan.json.state.scan.plugins[0].pluginName, 'serial-monitor');
    assert.equal(sScan.json.state.scan.plugins[0].locked, true);
    assert.equal(sScan.json.state.scan.plugins[0].locks[0].reason, 'rfc2217://127.0.0.1:3030');

    for (const badPlug of ['../x', 'a b', '.']) {
      const rBad = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: badPlug });
      assert.equal(rBad.status, 400, `Expected 400 for invalid pluginName '${badPlug}'`);
    }

    const rDelPlugBlk = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'serial-monitor' });
    assert.equal(rDelPlugBlk.status, 409);
    assert.match(rDelPlugBlk.json.error, new RegExp(String(sleeper.pid)));

    const rMoveBlk = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub' } });
    assert.equal(rMoveBlk.status, 409);
    const rRebBlk = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'X' }, confirmRebuild: true });
    assert.equal(rRebBlk.status, 409);
    const rUniBlk = await fx.apiPost('/api/action', { action: 'uninstall' });
    assert.equal(rUniBlk.status, 409);

    // clear-caches preserves ccache.conf, temp\, temp\ccache\, plugins\, and pio-libdeps\
    const rClearC = await fx.apiPost('/api/action', { action: 'clear-caches' });
    assert.equal(rClearC.status, 200);
    assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'ccache', 'ccache.conf')), true);
    assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'ccache', '0', '0', 'obj.o')), false);
    assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'sccache', 's.bin')), false);
    assert.equal(fs.existsSync(path.join(ramRoot, 'cache', 'go-build', 'g.bin')), false);
    assert.equal(fs.existsSync(path.join(ramRoot, 'temp', 'junk.tmp')), false);
    assert.equal(fs.existsSync(path.join(ramRoot, 'temp', 'ccache')), true);
    assert.equal(fs.existsSync(path.join(ramRoot, 'temp', 'ccache', 'tmp.o')), false);
    assert.equal(fs.existsSync(path.join(smLogs, 'uart.log')), true, 'plugins\\ must be preserved by clear-caches');
    assert.equal(fs.existsSync(path.join(poolItem, 'x.h')), true, 'pio-libdeps\\ must be preserved by clear-caches');

    // clear-pooled-deps clears pio-libdeps and unlinks dangling .pio\libdeps junctions
    const rClearDeps = await fx.apiPost('/api/action', { action: 'clear-pooled-deps' });
    assert.equal(rClearDeps.status, 200);
    assert.equal(fs.existsSync(poolItem), false);
    assert.equal(fs.existsSync(path.join(buildLibEnv, 'LibX')), false);

    // /ipc/notify auth & /api/stream long-poll wakeup
    const nUnauth = await fx.ipcNotify({ event: 'plugin-lock-change' }, 'bad-tok');
    assert.equal(nUnauth.status, 401);
    const nBadEv = await fx.ipcNotify({ event: 'unknown-ev' });
    assert.equal(nBadEv.status, 400);

    const curSeq = (await fx.apiPost('/api/state')).json.seq;
    const streamPromise = fx.apiPost('/api/stream', { sinceSeq: curSeq, waitMs: 5000 });
    await new Promise((r) => setTimeout(r, 80));
    const nOk = await fx.ipcNotify({ event: 'plugin-lock-change', plugin: 'serial-monitor' });
    assert.equal(nOk.status, 200);
    const streamRes = await streamPromise;
    assert.equal(streamRes.status, 200);
    assert.equal(streamRes.json.changed, true);

    // Unlock plugin and delete cleanly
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

test('6. Lifecycle recovery (REBOOT_REQUIRED, UNMOUNTED, startup pendingJob), elevated-exec codes & uninstall guard', async () => {
  const fx = await createIsolatedFixture();
  try {
    // 6a. REBOOT_REQUIRED -> recheck -> active (volume unmounted until reboot clears)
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
    assert.equal(rReb.status, 200);
    assert.equal(rReb.json.state.config.state, 'reboot_required');

    // Clear rebootPending + mount volume -> recheck transitions to active
    fx.setSubstMounted(true);
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rRecheck = await fx.apiPost('/api/action', { action: 'recheck' });
    assert.equal(rRecheck.status, 200);
    assert.equal(rRecheck.json.state.config.state, 'active');

    // 6b. Partial rebuild failure (old unmounted, new failed) -> unmounted -> return-to-dormant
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
    const rPartial = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { label: 'FAIL' }, confirmRebuild: true });
    assert.equal(rPartial.status, 500);
    assert.equal((await fx.apiPost('/api/state')).json.state.config.state, 'unmounted');

    const rDormant = await fx.apiPost('/api/action', { action: 'return-to-dormant' });
    assert.equal(rDormant.status, 200);
    assert.equal(rDormant.json.state.config.state, 'dormant');

    // 6c. All elevated-exec failure codes (409, 1201..1207, 1460, 1223 zero-retry)
    fx.elevRequests.length = 0;
    fx.setElevHandler(async () => ({ httpStatus: 409, json: { ok: false, outcome: 'RUNNER_INVALID', exitCode: 1204, message: 'Runner bad' } }));
    const r409 = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(r409.status, 409);
    assert.equal(r409.json.exitCode, 1204);

    for (const code of [1201, 1202, 1203, 1204, 1205, 1206, 1207, 1460, 1223]) {
      fx.elevRequests.length = 0;
      fx.setElevHandler(async () => ({
        httpStatus: 200,
        events: [{ event: 'done', data: { outcome: 'FAILED', exitCode: code, message: `err ${code}` } }],
      }));
      const rCode = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
      assert.equal(rCode.status, code === 1223 ? 409 : 500, `Code ${code} status mismatch`);
      assert.equal(fx.elevRequests.length, 1, `Code ${code} must invoke elevated-exec exactly once (zero retries)`);
      assert.equal((await fx.apiPost('/api/state')).json.state.config.state, 'dormant');
    }

    // 6d. Uninstall multi-disk guard (409 when otherAimDisksCount > 0, succeeds when 0) & adopted disconnect (0 UAC)
    fx.setSubstMounted(true);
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
    const rUniGuard = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
    assert.equal(rUniGuard.status, 409);

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [],
    });
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [{ event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } }],
    }));
    const rUniOk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
    assert.equal(rUniOk.status, 200);
    assert.equal(rUniOk.json.state.config.state, 'dormant');

    // 6d-2. Adopted active disconnect (0 UAC, junctions unlinked, state returns to dormant)
    fx.setSubstMounted(true);
    const adoptedProjDir = path.join(fx.workRoot, 'AdoptedProj');
    fs.mkdirSync(adoptedProjDir, { recursive: true });
    const { stdout: adoptedKeyOut } = await execFileAsync('powershell.exe', [
      '-NoProfile', '-Command',
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}'; $c = Get-ProjectRamContext -Path '${adoptedProjDir}'; Ensure-RamDiskBaseLayout -RamDiskRoot '${fx.ramDrive}:\\' | Out-Null; Ensure-ProjectBuildJunctions -ProjectContext $c -RamDiskRoot '${fx.ramDrive}:\\' -BuildDirs @('.pio') -Quiet | Out-Null; Upsert-CrbProjectEntry -ProjectContext $c -RamRoot '${fx.ramDrive}:\\' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null; Write-Output $c.ProjectKey`,
    ], { encoding: 'utf8', env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir }, windowsHide: true });
    const adoptedKey = adoptedKeyOut.trim();
    assert.ok(adoptedKey.length > 0);
    assert.ok(fs.existsSync(path.join(adoptedProjDir, '.pio')), 'Adopted project .pio junction must exist before disconnect');

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'adopted',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '' },
      })
    );
    fx.elevRequests.length = 0;
    const rAdoptedDisc = await fx.apiPost('/api/action', { action: 'disconnect' });
    assert.equal(rAdoptedDisc.status, 200);
    assert.equal(fx.elevRequests.length, 0, 'Adopted active disconnect must make 0 elevated-exec calls');
    assert.equal(rAdoptedDisc.json.state.config.state, 'dormant');
    assert.ok(!fs.existsSync(path.join(adoptedProjDir, '.pio')), 'Adopted active disconnect must unlink project junctions');
  } finally {
    await fx.cleanup();
  }

  // 6e. Startup reconcilePendingJobOnStartup
  const fxStartup = await createIsolatedFixture({
    mountSubst: true,
    probeState: { aimToolkit: { installed: true, version: '20250101', rebootPending: false }, aimDisks: [], defenderAvailable: false, freeDriveLetters: [] },
  });
  try {
    // Seed stale pendingJob BEFORE starting a fresh manager against same appDataDir
    const staleAppData = path.join(fxStartup.root, 'staleAppData');
    const staleDataDir = path.join(staleAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
    fs.mkdirSync(staleDataDir, { recursive: true });
    fs.writeFileSync(
      path.join(staleDataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'rebuilding',
        ownershipMode: 'managed',
        pendingJob: { requestId: 'stale-1', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fxStartup.ramDrive },
        volume: { driveLetter: fxStartup.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '' },
      })
    );
    const mgr2 = await startManager({
      appDataDir: staleAppData,
      elevatedDataDir: fxStartup.elevatedDataDir,
      webPort: 0,
      uiToken: 't2',
      skipAclHardening: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20250101', rebootPending: false },
        aimDisks: [{ driveLetter: fxStartup.ramDrive, mounted: true }],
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
  } finally {
    await fxStartup.cleanup();
  }
});

test('7. Windows drive-root ensureDirSync & real-volume EPERM guard for adopt / MoveRootSubfolder', async (t) => {
  // 7a. Unit checks on ensureDirSync (read-only against C:\, zero writes to C:\ or R:\)
  ensureDirSync('C:\\');
  ensureDirSync('C:/');

  const freeDrive = getFreeDriveLetter();
  assert.throws(() => ensureDirSync(`${freeDrive}:\\`), { code: 'ENOENT' });
  assert.throws(() => ensureDirSync(`${freeDrive}:\\sub`), { code: 'ENOENT' });

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-ensuredir-'));
  try {
    const regFile = path.join(tmpRoot, 'file.txt');
    fs.writeFileSync(regFile, 'hello');
    assert.throws(() => ensureDirSync(regFile), { code: 'EEXIST' });
    assert.throws(() => ensureDirSync(path.join(regFile, 'sub')), { code: 'ENOTDIR' });

    const realTarget = path.join(tmpRoot, 'targetDir');
    fs.mkdirSync(realTarget, { recursive: true });
    const validJunction = path.join(tmpRoot, 'validJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJunction, realTarget], { windowsHide: true });
    ensureDirSync(validJunction);

    const missingTarget = path.join(tmpRoot, 'missingTarget');
    fs.mkdirSync(missingTarget, { recursive: true });
    const danglingJunction = path.join(tmpRoot, 'danglingJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', danglingJunction, missingTarget], { windowsHide: true });
    fs.rmdirSync(missingTarget);
    assert.throws(() => ensureDirSync(danglingJunction), { code: 'ENOENT' });

    const nestedDir = path.join(tmpRoot, 'nested', 'dir');
    ensureDirSync(nestedDir);
    assert.equal(fs.statSync(nestedDir).isDirectory(), true);
  } finally {
    deleteDirectorySafe(tmpRoot);
  }

  // 7b. Mocked real-volume-root EPERM regression test covering adopt ('') and MoveRootSubfolder ('sub' -> '')
  const fx = await createIsolatedFixture();
  try {
    fs.mkdirSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'RootProj', 'wt1', '.pio'), { recursive: true });
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [
        { driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 },
      ],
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
      assert.equal(rAdopt.status, 200, `adopt failed under drive-root EPERM guard: ${JSON.stringify(rAdopt.json)}`);
      assert.equal(rAdopt.json.state.config.state, 'active');
      assert.equal(rAdopt.json.state.config.ownershipMode, 'adopted');
      assert.equal(rAdopt.json.state.config.build.rootSubfolder, '');
      assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'RootProj', 'wt1', '.pio')));

      const rSub = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: 'sub' } });
      assert.equal(rSub.status, 200, `move to 'sub' failed: ${JSON.stringify(rSub.json)}`);
      assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'sub', 'builds', 'RootProj', 'wt1', '.pio')));

      const rRoot = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: '' } });
      assert.equal(rRoot.status, 200, `move back to '' failed under drive-root EPERM guard: ${JSON.stringify(rRoot.json)}`);
      assert.equal(rRoot.json.state.config.build.rootSubfolder, '');
      assert.ok(fs.existsSync(path.join(`${fx.ramDrive}:\\`, 'builds', 'RootProj', 'wt1', '.pio')));
    } finally {
      mkdirMock.mock.restore();
    }
  } finally {
    await fx.cleanup();
  }
});

test('8a. deleteDirectorySafe unit tests: Windows NTFS junctions, dangling junctions, read-only files & guards', () => {
  assert.equal(deleteDirectorySafe(null), false);
  assert.equal(deleteDirectorySafe(undefined), false);
  assert.throws(() => deleteDirectorySafe(''), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('   '), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('C:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:/'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\R:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\.\\R:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('//?/R:/'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\server\\share\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\sub\\..'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\R:\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\server\\share\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\UNC\\server\\share\\.'), /Refusing to delete/);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-del-safe-'));
  try {
    assert.equal(deleteDirectorySafe(path.join(tmpRoot, 'does-not-exist')), false);

    // Target directory with sentinel files that MUST survive all junction deletions
    const targetDir = path.join(tmpRoot, 'targetDir');
    fs.mkdirSync(path.join(targetDir, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(targetDir, 'keep.txt'), 'keep-1');
    fs.writeFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'keep-2');

    // 1. Direct valid NTFS junction (standard & extended-length \\?\ path)
    const validJ = path.join(tmpRoot, 'validJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJ, targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe(validJ), true);
    assert.throws(() => fs.lstatSync(validJ), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');
    assert.equal(fs.readFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'utf8'), 'keep-2');

    const validJExt = path.join(tmpRoot, 'validJExt');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJExt, targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe('\\\\?\\' + validJExt), true);
    assert.throws(() => fs.lstatSync(validJExt), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');

    const validSubdirExt = path.join(tmpRoot, 'validSubdirExt');
    fs.mkdirSync(path.join(validSubdirExt, 'inner'), { recursive: true });
    fs.writeFileSync(path.join(validSubdirExt, 'inner', 'f.txt'), 'ok');
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(validSubdirExt, 'jInner'), targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe('\\\\?\\' + validSubdirExt), true);
    assert.throws(() => fs.lstatSync(validSubdirExt), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');

    // 2. Direct dangling NTFS junction
    const missingDir = path.join(tmpRoot, 'missingTarget');
    fs.mkdirSync(missingDir, { recursive: true });
    const danglingJ = path.join(tmpRoot, 'danglingJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', danglingJ, missingDir], { windowsHide: true });
    fs.rmdirSync(missingDir);
    assert.equal(deleteDirectorySafe(danglingJ), true);
    assert.throws(() => fs.lstatSync(danglingJ), { code: 'ENOENT' });

    // 3. Nested tree containing valid junction + dangling junction + regular subdir + read-only file
    const tree = path.join(tmpRoot, 'tree');
    fs.mkdirSync(path.join(tree, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(tree, 'sub', 'a.txt'), 'regular');
    const roFile = path.join(tree, 'sub', 'ro.txt');
    fs.writeFileSync(roFile, 'readonly');
    fs.chmodSync(roFile, 0o444);

    const treeValidJ = path.join(tree, 'jValid');
    execFileSync('cmd', ['/c', 'mklink', '/J', treeValidJ, targetDir], { windowsHide: true });

    const missingNested = path.join(tmpRoot, 'missingNested');
    fs.mkdirSync(missingNested, { recursive: true });
    const treeDanglingJ = path.join(tree, 'sub', 'jDang');
    execFileSync('cmd', ['/c', 'mklink', '/J', treeDanglingJ, missingNested], { windowsHide: true });
    fs.rmdirSync(missingNested);

    assert.equal(deleteDirectorySafe(tree), true);
    assert.throws(() => fs.lstatSync(tree), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');
    assert.equal(fs.readFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'utf8'), 'keep-2');
  } finally {
    deleteDirectorySafe(tmpRoot);
  }
});

test('8b. delete-build & prune-orphans preserve shared pio-libdeps targets across NTFS junctions', async () => {
  const fx = await createIsolatedFixture();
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

    const psCmd = [
      `. '${path.join(REPO_ROOT, 'tools', '_RamBuildCommon.ps1')}';`,
      `Ensure-RamDiskBaseLayout -RamDiskRoot '${ramRoot}' | Out-Null;`,
      `$c1 = Get-ProjectRamContext -Path '${activeProj}';`,
      `Ensure-ProjectBuildJunctions -ProjectContext $c1 -RamDiskRoot '${ramRoot}' -Quiet | Out-Null;`,
      `Upsert-CrbProjectEntry -ProjectContext $c1 -RamRoot '${ramRoot}' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null;`,
      `$c2 = Get-ProjectRamContext -Path '${orphanProj}';`,
      `Ensure-ProjectBuildJunctions -ProjectContext $c2 -RamDiskRoot '${ramRoot}' -Quiet | Out-Null;`,
      `Upsert-CrbProjectEntry -ProjectContext $c2 -RamRoot '${ramRoot}' -JunctionedDirs @('.pio') -Stack 'PlatformIO' | Out-Null;`,
      `Write-Output "$($c1.ProjectKey)|$($c2.ProjectKey)"`,
    ].join(' ');
    const { stdout: keysOut } = await execFileAsync('powershell.exe', ['-NoProfile', '-Command', psCmd], {
      encoding: 'utf8',
      env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: fx.appDataDir },
      windowsHide: true,
    });
    const [activeKey, orphanKey] = keysOut.trim().split('|');

    // Seed shared pio-libdeps target
    const poolKeep = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'ProjX', 'h1', 'esp01', 'LibKeep');
    fs.mkdirSync(poolKeep, { recursive: true });
    fs.writeFileSync(path.join(poolKeep, 'lib.h'), '// keep me');

    const missingPool = path.join(fx.workRoot, 'deletedPoolTarget');
    fs.mkdirSync(missingPool, { recursive: true });

    const activeRamBuild = path.join(ramRoot, 'builds', activeKey);
    const orphanRamBuild = path.join(ramRoot, 'builds', orphanKey);
    const activeEnvDir = path.join(activeRamBuild, '.pio', 'libdeps', 'esp01');
    const orphanEnvDir = path.join(orphanRamBuild, '.pio', 'libdeps', 'esp01');
    fs.mkdirSync(activeEnvDir, { recursive: true });
    fs.mkdirSync(orphanEnvDir, { recursive: true });

    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(activeEnvDir, 'LibKeep'), poolKeep], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(activeEnvDir, 'LibDangling'), missingPool], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(orphanEnvDir, 'LibKeep'), poolKeep], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(orphanEnvDir, 'LibDangling'), missingPool], { windowsHide: true });
    fs.rmdirSync(missingPool);

    // Turn ProjOrphan into an orphan by removing its SSD directory
    deleteDirectorySafe(orphanProj);

    // 1. delete-build on ProjActive
    const rDel = await fx.apiPost('/api/action', { action: 'delete-build', projectKey: activeKey });
    assert.equal(rDel.status, 200, `delete-build failed: ${JSON.stringify(rDel.json)}`);
    assert.throws(() => fs.lstatSync(activeRamBuild), { code: 'ENOENT' });
    assert.throws(() => fs.lstatSync(path.join(activeProj, '.pio')), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(poolKeep, 'lib.h'), 'utf8'), '// keep me', 'delete-build must preserve shared pio-libdeps target');

    // 2. prune-orphans on ProjOrphan
    const rPrune = await fx.apiPost('/api/action', { action: 'prune-orphans' });
    assert.equal(rPrune.status, 200, `prune-orphans failed: ${JSON.stringify(rPrune.json)}`);
    assert.ok(rPrune.json.pruned >= 1, 'Expected at least 1 pruned orphan build');
    assert.throws(() => fs.lstatSync(orphanRamBuild), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(poolKeep, 'lib.h'), 'utf8'), '// keep me', 'prune-orphans must preserve shared pio-libdeps target');
  } finally {
    await fx.cleanup();
  }
});

test('8c. delete-plugin-data, clear-caches (JS fallback), & clear-pooled-deps preserve NTFS junction targets', async () => {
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

    const extTarget = path.join(fx.workRoot, 'extTarget');
    fs.mkdirSync(extTarget, { recursive: true });
    fs.writeFileSync(path.join(extTarget, 'sentinel.txt'), 'ext-sentinel');

    const missingTarget = path.join(fx.workRoot, 'missingTarget');
    fs.mkdirSync(missingTarget, { recursive: true });

    // 1. delete-plugin-data with valid & dangling junctions inside plugins\plug-junc
    const plugDir = path.join(ramRoot, 'plugins', 'plug-junc');
    fs.mkdirSync(path.join(plugDir, 'logs'), { recursive: true });
    fs.writeFileSync(path.join(plugDir, 'logs', 'a.log'), 'log');
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(plugDir, 'link'), extTarget], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(plugDir, 'dangling'), missingTarget], { windowsHide: true });
    fs.rmdirSync(missingTarget);

    const rDelPlug = await fx.apiPost('/api/action', { action: 'delete-plugin-data', pluginName: 'plug-junc' });
    assert.equal(rDelPlug.status, 200, `delete-plugin-data failed: ${JSON.stringify(rDelPlug.json)}`);
    assert.throws(() => fs.lstatSync(plugDir), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');

    // 2. clear-caches JS fallback (override USERPROFILE & PATH so detectCcacheInfo finds no ccache.exe)
    const emptyHome = path.join(fx.workRoot, 'emptyHome');
    fs.mkdirSync(emptyHome, { recursive: true });
    process.env.USERPROFILE = emptyHome;
    process.env.PATH = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32');

    const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
    const sccacheDir = path.join(ramRoot, 'cache', 'sccache');
    const goBuildDir = path.join(ramRoot, 'cache', 'go-build');
    const tempDir = path.join(ramRoot, 'temp');
    const tempCcacheDir = path.join(tempDir, 'ccache');
    fs.mkdirSync(ccacheDir, { recursive: true });
    fs.mkdirSync(sccacheDir, { recursive: true });
    fs.mkdirSync(goBuildDir, { recursive: true });
    fs.mkdirSync(tempCcacheDir, { recursive: true });
    fs.writeFileSync(path.join(ccacheDir, 'ccache.conf'), 'max_size = 1024Mi\n');

    const keepPoolLib = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'PKeep', 'h1', 'esp01', 'LibS');
    fs.mkdirSync(keepPoolLib, { recursive: true });
    fs.writeFileSync(path.join(keepPoolLib, 's.h'), '// keep-pool');

    const cacheJunctions = [
      path.join(ccacheDir, 'subJ'),
      path.join(sccacheDir, 'subJ'),
      path.join(goBuildDir, 'subJ'),
      path.join(tempCcacheDir, 'subJ'),
      path.join(tempDir, 'subJ'),
    ];
    for (const jPath of cacheJunctions) {
      execFileSync('cmd', ['/c', 'mklink', '/J', jPath, extTarget], { windowsHide: true });
    }
    const missingTempTarget = path.join(fx.workRoot, 'missingTempTarget');
    fs.mkdirSync(missingTempTarget, { recursive: true });
    const tempDangJ = path.join(tempDir, 'dangJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', tempDangJ, missingTempTarget], { windowsHide: true });
    fs.rmdirSync(missingTempTarget);

    const rClearCaches = await fx.apiPost('/api/action', { action: 'clear-caches' });
    assert.equal(rClearCaches.status, 200, `clear-caches failed: ${JSON.stringify(rClearCaches.json)}`);
    for (const jPath of [...cacheJunctions, tempDangJ]) {
      assert.throws(() => fs.lstatSync(jPath), { code: 'ENOENT' }, `Expected ${jPath} to be removed`);
    }
    assert.equal(fs.existsSync(path.join(ccacheDir, 'ccache.conf')), true);
    assert.equal(fs.existsSync(tempDir), true);
    assert.equal(fs.existsSync(tempCcacheDir), true);
    assert.equal(fs.readFileSync(path.join(keepPoolLib, 's.h'), 'utf8'), '// keep-pool');
    assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');

    // Restore PATH/USERPROFILE before clear-pooled-deps invokes powershell.exe helper
    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;

    // 3. clear-pooled-deps with junction inside pio-libdeps & dangling build .pio\libdeps junction
    const juncPoolEntry = path.join(ramRoot, 'cache', 'deps', 'pio-libdeps', 'P1', 'h1', 'esp01', 'LibJunc');
    fs.mkdirSync(path.dirname(juncPoolEntry), { recursive: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', juncPoolEntry, extTarget], { windowsHide: true });

    const buildLibEnv = path.join(ramRoot, 'builds', 'P1', 'wt1', '.pio', 'libdeps', 'esp01');
    fs.mkdirSync(buildLibEnv, { recursive: true });
    const buildDangJ = path.join(buildLibEnv, 'LibJunc');
    execFileSync('cmd', ['/c', 'mklink', '/J', buildDangJ, juncPoolEntry], { windowsHide: true });

    const rClearDeps = await fx.apiPost('/api/action', { action: 'clear-pooled-deps' });
    assert.equal(rClearDeps.status, 200, `clear-pooled-deps failed: ${JSON.stringify(rClearDeps.json)}`);
    assert.equal(fs.readdirSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps')).length, 0);
    assert.throws(() => fs.lstatSync(buildDangJ), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(extTarget, 'sentinel.txt'), 'utf8'), 'ext-sentinel');
  } finally {
    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;
    await fx.cleanup();
  }
});

test('8d. Top-level cache/temp/pool junctions, MoveRootSubfolder self-nesting 400 & read-only dest fallback', async () => {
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

    const mkExtSentinel = (name) => {
      const dir = path.join(fx.workRoot, name);
      fs.mkdirSync(dir, { recursive: true });
      fs.writeFileSync(path.join(dir, 'sentinel.txt'), `keep-${name}`);
      return dir;
    };
    const extCcache = mkExtSentinel('extCcache');
    const extSccache = mkExtSentinel('extSccache');
    const extGoBuild = mkExtSentinel('extGoBuild');
    const extTemp = mkExtSentinel('extTemp');
    const extPool = mkExtSentinel('extPool');

    // Replace top-level cache\ccache, cache\sccache, cache\go-build, temp, and cache\deps\pio-libdeps with NTFS junctions
    fs.mkdirSync(path.join(ramRoot, 'cache', 'deps'), { recursive: true });
    const topJunctions = [
      [path.join(ramRoot, 'cache', 'ccache'), extCcache],
      [path.join(ramRoot, 'cache', 'sccache'), extSccache],
      [path.join(ramRoot, 'cache', 'go-build'), extGoBuild],
      [path.join(ramRoot, 'temp'), extTemp],
      [path.join(ramRoot, 'cache', 'deps', 'pio-libdeps'), extPool],
    ];
    for (const [jPath, tPath] of topJunctions) {
      execFileSync('cmd', ['/c', 'mklink', '/J', jPath, tPath], { windowsHide: true });
    }

    // 1. clear-caches JS fallback must unlink junctions without traversing targets
    const emptyHome = path.join(fx.workRoot, 'emptyHome8d');
    fs.mkdirSync(emptyHome, { recursive: true });
    process.env.USERPROFILE = emptyHome;
    process.env.PATH = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32');

    const rClearCaches = await fx.apiPost('/api/action', { action: 'clear-caches' });
    assert.equal(rClearCaches.status, 200, `clear-caches failed: ${JSON.stringify(rClearCaches.json)}`);
    assert.equal(fs.readFileSync(path.join(extCcache, 'sentinel.txt'), 'utf8'), 'keep-extCcache');
    assert.equal(fs.readFileSync(path.join(extSccache, 'sentinel.txt'), 'utf8'), 'keep-extSccache');
    assert.equal(fs.readFileSync(path.join(extGoBuild, 'sentinel.txt'), 'utf8'), 'keep-extGoBuild');
    assert.equal(fs.readFileSync(path.join(extTemp, 'sentinel.txt'), 'utf8'), 'keep-extTemp');

    assert.throws(() => fs.lstatSync(path.join(ramRoot, 'cache', 'sccache')), { code: 'ENOENT' });
    assert.throws(() => fs.lstatSync(path.join(ramRoot, 'cache', 'go-build')), { code: 'ENOENT' });
    const newCcacheStat = fs.lstatSync(path.join(ramRoot, 'cache', 'ccache'));
    assert.equal(newCcacheStat.isSymbolicLink(), false);
    assert.equal(newCcacheStat.isDirectory(), true);
    const newTempStat = fs.lstatSync(path.join(ramRoot, 'temp'));
    assert.equal(newTempStat.isSymbolicLink(), false);
    assert.equal(newTempStat.isDirectory(), true);
    assert.equal(fs.lstatSync(path.join(ramRoot, 'temp', 'ccache')).isSymbolicLink(), false);

    // 2. clear-pooled-deps must unlink top-level pio-libdeps junction without touching target
    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;

    const rClearDeps = await fx.apiPost('/api/action', { action: 'clear-pooled-deps' });
    assert.equal(rClearDeps.status, 200, `clear-pooled-deps failed: ${JSON.stringify(rClearDeps.json)}`);
    assert.throws(() => fs.lstatSync(path.join(ramRoot, 'cache', 'deps', 'pio-libdeps')), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(extPool, 'sentinel.txt'), 'utf8'), 'keep-extPool');

    // 3. MoveRootSubfolder self-nesting guard (sub1 -> sub1\builds\nested => 400, zero mutations)
    const sub1Root = path.join(ramRoot, 'sub1');
    const srcBuildDir = path.join(sub1Root, 'builds', 'RepoB', 'wt1');
    fs.mkdirSync(srcBuildDir, { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'cache'), { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'temp'), { recursive: true });
    fs.mkdirSync(path.join(sub1Root, 'plugins'), { recursive: true });
    fs.writeFileSync(path.join(srcBuildDir, 'file.txt'), 'src-content');

    const extLive = mkExtSentinel('extLiveMove');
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

    const rSelfNest = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { rootSubfolder: 'sub1\\builds\\nested' },
    });
    assert.equal(rSelfNest.status, 400, `Expected 400 for self-nested rootSubfolder, got ${rSelfNest.status}: ${JSON.stringify(rSelfNest.json)}`);
    const cfgAfterReject = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(cfgAfterReject.build.rootSubfolder, 'sub1');
    assert.equal(cfgAfterReject.pendingJob, null);
    assert.equal(fs.existsSync(path.join(sub1Root, 'builds', 'nested')), false);

    // 4. MoveRootSubfolder fallback when destDir exists and contains a pre-existing attrib +R file
    const destRoFile = path.join(ramRoot, 'sub2', 'builds', 'RepoB', 'wt1', 'file.txt');
    fs.mkdirSync(path.dirname(destRoFile), { recursive: true });
    fs.writeFileSync(destRoFile, 'stale-readonly-dest');
    fs.chmodSync(destRoFile, 0o444);
    execFileSync('attrib', ['+R', destRoFile], { windowsHide: true });

    const rMoveFallback = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { rootSubfolder: 'sub2' },
    });
    assert.equal(rMoveFallback.status, 200, `MoveRootSubfolder fallback failed: ${JSON.stringify(rMoveFallback.json)}`);
    assert.equal(rMoveFallback.json.state.config.build.rootSubfolder, 'sub2');
    assert.equal(fs.readFileSync(destRoFile, 'utf8'), 'src-content');
    assert.equal(fs.lstatSync(path.join(ramRoot, 'sub2', 'builds', 'RepoB', 'wt1', 'jLive')).isSymbolicLink(), true);
    assert.equal(fs.lstatSync(path.join(ramRoot, 'sub2', 'builds', 'RepoB', 'wt1', 'jDang')).isSymbolicLink(), true);
    assert.throws(() => fs.lstatSync(path.join(sub1Root, 'builds')), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(extLive, 'sentinel.txt'), 'utf8'), 'keep-extLiveMove');

    // 5. MoveRootSubfolder when oldRamRoot\cache\go-build and oldRamRoot\temp are dangling junctions
    const sub2Root = path.join(ramRoot, 'sub2');
    const sub3Root = path.join(ramRoot, 'sub3');
    const missingLayoutTarget = path.join(fx.workRoot, 'missingLayoutTarget');
    fs.mkdirSync(missingLayoutTarget, { recursive: true });
    deleteDirectorySafe(path.join(sub2Root, 'cache', 'go-build'));
    deleteDirectorySafe(path.join(sub2Root, 'temp'));
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(sub2Root, 'cache', 'go-build'), missingLayoutTarget], { windowsHide: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(sub2Root, 'temp'), missingLayoutTarget], { windowsHide: true });
    fs.rmdirSync(missingLayoutTarget);
    assert.equal(fs.lstatSync(path.join(sub2Root, 'cache', 'go-build')).isSymbolicLink(), true);
    assert.equal(fs.lstatSync(path.join(sub2Root, 'temp')).isSymbolicLink(), true);

    const rMoveDanglingLayout = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { rootSubfolder: 'sub3' },
    });
    assert.equal(rMoveDanglingLayout.status, 200, `MoveRootSubfolder with dangling layout junctions failed: ${JSON.stringify(rMoveDanglingLayout.json)}`);
    assert.equal(rMoveDanglingLayout.json.state.config.build.rootSubfolder, 'sub3');
    assert.equal(rMoveDanglingLayout.json.state.config.pendingJob, null);
    const cfgAfterDanglingMove = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(cfgAfterDanglingMove.build.rootSubfolder, 'sub3');
    assert.equal(cfgAfterDanglingMove.pendingJob, null);
    assert.throws(() => fs.lstatSync(path.join(sub2Root, 'temp')), { code: 'ENOENT' });
    assert.throws(() => fs.lstatSync(path.join(sub2Root, 'cache')), { code: 'ENOENT' });
    const goBuildMovedStat = fs.lstatSync(path.join(sub3Root, 'cache', 'go-build'));
    assert.equal(goBuildMovedStat.isSymbolicLink(), false);
    assert.equal(goBuildMovedStat.isDirectory(), true);
    const tempMovedStat = fs.lstatSync(path.join(sub3Root, 'temp'));
    assert.equal(tempMovedStat.isSymbolicLink(), false);
    assert.equal(tempMovedStat.isDirectory(), true);
    const tempCcacheMovedStat = fs.lstatSync(path.join(sub3Root, 'temp', 'ccache'));
    assert.equal(tempCcacheMovedStat.isSymbolicLink(), false);
    assert.equal(tempCcacheMovedStat.isDirectory(), true);
    assert.equal(fs.readFileSync(path.join(sub3Root, 'builds', 'RepoB', 'wt1', 'file.txt'), 'utf8'), 'src-content');
  } finally {
    process.env.USERPROFILE = savedUserProfile;
    process.env.PATH = savedPath;
    await fx.cleanup();
  }
});

test('9. Adversarial regression guards: validation, lifecycle/concurrency 409s, Entra/empty SID, /ipc/notify 413, stream waitMs:0, UI DOM', async () => {
  // 9a. ccacheMaxSizeMB & non-negative int validation (install/adopt/apply-settings 400 + normalizeConfig fallback)
  const fx = await createIsolatedFixture();
  const childProcs = [];
  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });

    for (const badMax of [-5, 0, 'abc', 1.5, null, false, '']) {
      const rInstBad = await fx.apiPost('/api/action', {
        action: 'install',
        driveLetter: fx.ramDrive,
        ccacheMaxSizeMB: badMax,
        installCcache: false,
      });
      assert.equal(rInstBad.status, 400, `install must reject ccacheMaxSizeMB=${JSON.stringify(badMax)} with 400`);
      const rAdoptBad = await fx.apiPost('/api/action', {
        action: 'adopt',
        driveLetter: fx.ramDrive,
        ccacheMaxSizeMB: badMax,
      });
      assert.equal(rAdoptBad.status, 400, `adopt must reject ccacheMaxSizeMB=${JSON.stringify(badMax)} with 400`);
    }
    assert.equal(fx.elevRequests.length, 0, 'Rejected install payloads must not invoke elevated-exec');

    // apply-settings rejects invalid ccacheMaxSizeMB & non-negative ints with 400 without corrupting persisted config
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: {
          rootSubfolder: '',
          ccacheEnabled: true,
          ccacheMaxSizeMB: 2048,
          vmWarmupTriggerMB: 1024,
          vmWarmupTargetMB: 2048,
          lowSpaceWarnMB: 1024,
        },
      })
    );
    for (const badMax of ['', null, false, 0, -50, 1.5, 'abc']) {
      const rSetBadMax = await fx.apiPost('/api/action', {
        action: 'apply-settings',
        build: { ccacheMaxSizeMB: badMax },
      });
      assert.equal(rSetBadMax.status, 400, `apply-settings must reject ccacheMaxSizeMB=${JSON.stringify(badMax)} with 400`);
    }
    for (const field of ['lowSpaceWarnMB', 'vmWarmupTriggerMB', 'vmWarmupTargetMB']) {
      for (const badNonNeg of ['', null, false, -1, 1.5, 'abc']) {
        const rSetBadNonNeg = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          build: { [field]: badNonNeg },
        });
        assert.equal(rSetBadNonNeg.status, 400, `apply-settings must reject ${field}=${JSON.stringify(badNonNeg)} with 400`);
      }
    }
    const cfgAfterBadSettings = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(cfgAfterBadSettings.build.ccacheMaxSizeMB, 2048);
    assert.equal(cfgAfterBadSettings.build.lowSpaceWarnMB, 1024);
    assert.equal(cfgAfterBadSettings.build.vmWarmupTriggerMB, 1024);
    assert.equal(cfgAfterBadSettings.build.vmWarmupTargetMB, 2048);

    // 0 is still valid for lowSpaceWarnMB / vmWarmupTriggerMB / vmWarmupTargetMB
    const rSetZeroOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { lowSpaceWarnMB: 0, vmWarmupTriggerMB: 0, vmWarmupTargetMB: 0 },
    });
    assert.equal(rSetZeroOk.status, 200);
    assert.equal(rSetZeroOk.json.state.config.build.lowSpaceWarnMB, 0);

    // normalizeConfig sanitizes invalid ccacheMaxSizeMB & non-negative ints in persisted config.json
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'dormant',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: null },
        build: {
          rootSubfolder: '',
          ccacheMaxSizeMB: -9,
          lowSpaceWarnMB: -5,
          vmWarmupTriggerMB: false,
          vmWarmupTargetMB: 1.5,
        },
      })
    );
    const sNorm = await fx.apiPost('/api/state');
    assert.equal(sNorm.json.state.config.build.ccacheMaxSizeMB, 2048);
    assert.equal(sNorm.json.state.config.build.lowSpaceWarnMB, 1024);
    assert.equal(sNorm.json.state.config.build.vmWarmupTriggerMB, 1024);
    assert.equal(sNorm.json.state.config.build.vmWarmupTargetMB, 2048);

    // 9b. Lifecycle state/lock/pendingJob & concurrent /api/action 409 guards (adopt, install, mount, take-over, apply-settings, uninstall)
    // adopt rejects 409 when pendingJob is active
    const keepPendingJob = { requestId: 'req-123', action: 'Rebuild', startedAt: new Date().toISOString(), targetDriveLetter: fx.ramDrive };
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'rebuilding',
        ownershipMode: 'managed',
        pendingJob: keepPendingJob,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: 'sub', ccacheMaxSizeMB: 2048 },
      })
    );
    const rAdoptPending = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive, rootSubfolder: 'sub' });
    assert.equal(rAdoptPending.status, 409, 'adopt during pendingJob must return 409');

    // install, mount, apply-settings, and uninstall reject 409 when pendingJob is active (and preserve pendingJob!)
    const rInstallPending = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rInstallPending.status, 409, 'install during pendingJob must return 409');
    const rMountPending = await fx.apiPost('/api/action', { action: 'mount' });
    assert.equal(rMountPending.status, 409, 'mount during pendingJob must return 409');
    const rSettingsPending = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1024 } });
    assert.equal(rSettingsPending.status, 409, 'apply-settings during pendingJob must return 409');
    const rUninstallPending = await fx.apiPost('/api/action', { action: 'uninstall' });
    assert.equal(rUninstallPending.status, 409, 'uninstall during pendingJob must return 409');
    const cfgKeepPending = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(cfgKeepPending.pendingJob?.requestId, 'req-123', 'pendingJob must be preserved after 409 rejections');
    assert.equal(fx.elevRequests.length, 0, '409 pendingJob guards must not invoke elevated-exec');

    // take-over rejects 409 when pendingJob is active
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'adopted',
        pendingJob: keepPendingJob,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
      })
    );
    const rTakeoverPending = await fx.apiPost('/api/action', { action: 'take-over' });
    assert.equal(rTakeoverPending.status, 409, 'take-over during pendingJob must return 409');

    // adopt & install reject 409 when already active
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
      })
    );
    const rAdoptActive = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive });
    assert.equal(rAdoptActive.status, 409, 'adopt while state=active must return 409');
    const rInstallActive = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rInstallActive.status, 409, 'install while state=active must return 409');
    assert.equal(fx.elevRequests.length, 0);

    // adopt & install reject 409 when live plugin .locks\ (or .build-locks\) exists on target RAM root
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'dormant',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: null },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
      })
    );
    const sleeper = spawn('powershell.exe', ['-NoProfile', '-Command', 'Start-Sleep -Seconds 60'], { windowsHide: true });
    childProcs.push(sleeper);
    const liveFt = getProcessStartFileTimeUtc(sleeper.pid);
    const plugLocksDir = path.join(`${fx.ramDrive}:\\`, 'plugins', 'serial-monitor', '.locks');
    fs.mkdirSync(plugLocksDir, { recursive: true });
    fs.writeFileSync(
      path.join(plugLocksDir, `${sleeper.pid}-${liveFt}.json`),
      JSON.stringify({ pid: sleeper.pid, startFileTimeUtc: liveFt, plugin: 'serial-monitor', kind: 'serial-broker' })
    );
    const rAdoptLocked = await fx.apiPost('/api/action', { action: 'adopt', driveLetter: fx.ramDrive, rootSubfolder: '' });
    assert.equal(rAdoptLocked.status, 409, 'adopt with live .locks\\ must return 409');
    const rInstallLocked = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, rootSubfolder: '', installCcache: false });
    assert.equal(rInstallLocked.status, 409, 'install with live .locks\\ must return 409');
    assert.equal(fx.elevRequests.length, 0);
    fs.rmSync(plugLocksDir, { recursive: true, force: true });

    // Concurrent mutating /api/action guard returns 409 while another mutating action is executing (refresh still allowed)
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'unmounted',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
      })
    );
    let releaseSlowElev;
    let enteredSlowElev;
    const slowElevGate = new Promise((resolve) => { releaseSlowElev = resolve; });
    const enteredSlowElevPromise = new Promise((resolve) => { enteredSlowElev = resolve; });
    fx.setElevHandler(async () => {
      enteredSlowElev();
      await slowElevGate;
      return {
        httpStatus: 200,
        events: [
          { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
          { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
        ],
      };
    });
    const slowMountP = fx.apiPost('/api/action', { action: 'mount' });
    await enteredSlowElevPromise;
    const rConcurrentMut = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1024 } });
    assert.equal(rConcurrentMut.status, 409, 'Concurrent mutating /api/action must return 409');
    const rConcurrentRefresh = await fx.apiPost('/api/action', { action: 'refresh' });
    assert.equal(rConcurrentRefresh.status, 200, 'refresh must still succeed while mutating action is in flight');
    releaseSlowElev();
    const slowMountRes = await slowMountP;
    assert.equal(slowMountRes.status, 200);
    const rAfterInFlight = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: 1024 } });
    assert.equal(rAfterInFlight.status, 200, 'actionInFlight lock must release cleanly after completion');

    // /ipc/notify 413 payload_too_large (>256 KB) & /api/stream waitMs: 0
    const bigPayload = JSON.stringify({ event: 'plugin-lock-change', pad: 'x'.repeat(270 * 1024) });
    const resp413 = await fetch(`http://127.0.0.1:${fx.handle.ipcPort}/ipc/notify`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${fx.handle.ipcBearerToken}`,
      },
      body: bigPayload,
    });
    assert.equal(resp413.status, 413);

    const curSeq = (await fx.apiPost('/api/state')).json.seq;
    const t0 = Date.now();
    const rWait0 = await fx.apiPost('/api/stream', { sinceSeq: curSeq, waitMs: 0 });
    const elapsed = Date.now() - t0;
    assert.equal(rWait0.status, 200);
    assert.equal(rWait0.json.changed, false);
    assert.ok(elapsed < 1000, `waitMs: 0 should return promptly (took ${elapsed}ms)`);
  } finally {
    for (const p of childProcs) { try { p.kill(); } catch {} }
    await fx.cleanup();
  }

  // 9c. Entra ID S-1-12-1-... SID acceptance + fail-fast empty SID before UAC elevation
  const fxEntra = await createIsolatedFixture();
  try {
    const entraSid = 'S-1-12-1-123456789-987654321-111111111-222222222';
    const mgrEntra = await startManager({
      appDataDir: fxEntra.appDataDir,
      elevatedDataDir: fxEntra.elevatedDataDir,
      webPort: 0,
      uiToken: 'entra-tok',
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      userSid: entraSid,
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20260420', rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: [fxEntra.ramDrive],
        recommendedDriveLetter: fxEntra.ramDrive,
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
      }),
    });
    try {
      const resp = await fetch(`http://127.0.0.1:${mgrEntra.webPort}/api/action`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'entra-tok' },
        body: JSON.stringify({ action: 'install', driveLetter: fxEntra.ramDrive, installCcache: false }),
      });
      assert.equal(resp.status, 200);
      assert.equal(fxEntra.elevRequests.length, 1);
      const sidIdx = fxEntra.elevRequests[0].args.indexOf('-UserSid');
      assert.ok(sidIdx >= 0);
      assert.equal(fxEntra.elevRequests[0].args[sidIdx + 1], entraSid);
    } finally {
      await mgrEntra.close();
    }

    // Empty SID must fail fast before launching UAC elevation in install, mount, and rebuild
    fxEntra.elevRequests.length = 0;
    const mgrEmpty = await startManager({
      appDataDir: path.join(fxEntra.root, 'emptySidAppData'),
      elevatedDataDir: fxEntra.elevatedDataDir,
      webPort: 0,
      uiToken: 'empty-tok',
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      userSid: '',
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20260420', rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: [fxEntra.ramDrive],
        recommendedDriveLetter: fxEntra.ramDrive,
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
      }),
    });
    try {
      const postEmpty = async (payload) => {
        const r = await fetch(`http://127.0.0.1:${mgrEmpty.webPort}/api/action`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'empty-tok' },
          body: JSON.stringify(payload),
        });
        return { status: r.status, json: await r.json().catch(() => null) };
      };
      const rInst = await postEmpty({ action: 'install', driveLetter: fxEntra.ramDrive, installCcache: false });
      assert.equal(rInst.status, 500);
      assert.match(rInst.json.error, /SID/i);

      fs.writeFileSync(
        path.join(mgrEmpty.dataDir, 'config.json'),
        JSON.stringify({
          schemaVersion: 1,
          state: 'unmounted',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fxEntra.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
        })
      );
      const rMount = await postEmpty({ action: 'mount' });
      assert.equal(rMount.status, 500);
      assert.match(rMount.json.error, /SID/i);

      const rRebuild = await postEmpty({ action: 'apply-settings', volume: { label: 'NEWLBL' }, confirmRebuild: true });
      assert.equal(rRebuild.status, 500);
      assert.match(rRebuild.json.error, /SID/i);
      assert.equal(fxEntra.elevRequests.length, 0, 'Empty SID must fail fast before any elevated-exec UAC call');
    } finally {
      await mgrEmpty.close();
    }
  } finally {
    await fxEntra.cleanup();
  }

  // 9d. app.js VM DOM tests: #low-space-warn, #btn-toggle-create-new, & collectSettingsPayload blank fields
  const appJsCode = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'app.js'), 'utf8');
  const elements = new Map();
  const makeClassList = () => {
    const s = new Set();
    return {
      add: (...c) => c.forEach((x) => s.add(x)),
      remove: (...c) => c.forEach((x) => s.delete(x)),
      toggle: (x, f) => (f === undefined ? (s.has(x) ? s.delete(x) : s.add(x)) : f ? s.add(x) : s.delete(x)),
      contains: (x) => s.has(x),
    };
  };
  const makeEl = (id = '', tagName = 'DIV') => {
    const listeners = new Map();
    const children = [];
    return {
      id,
      tagName,
      type: tagName === 'INPUT' ? 'text' : '',
      value: '',
      checked: false,
      disabled: false,
      textContent: '',
      innerHTML: '',
      style: {},
      dataset: {},
      children,
      classList: makeClassList(),
      setAttribute: () => {},
      appendChild: (c) => { children.push(c); return c; },
      append: (...c) => children.push(...c),
      remove: () => {},
      querySelector: () => null,
      addEventListener: (t, fn) => {
        if (!listeners.has(t)) listeners.set(t, []);
        listeners.get(t).push(fn);
      },
      dispatch: async (t, ev = {}) => {
        for (const fn of listeners.get(t) || []) await fn({ preventDefault: () => {}, ...ev });
      },
    };
  };
  const getEl = (id) => {
    if (!elements.has(id)) elements.set(id, makeEl(id));
    return elements.get(id);
  };
  let uiSnap = {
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
    scan: { mounted: false, totalBytes: 0, usedBytes: 0, freeBytes: 0, buildsBytes: 0, cachesBytes: 0, compilerCacheBytes: 0, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
  };
  let uiStreamResolver = null;
  const capturedUiActions = [];
  const docListeners = new Map();
  const docObj = {
    documentElement: { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} },
    visibilityState: 'visible',
    getElementById: getEl,
    createElement: (tag) => makeEl('', tag.toUpperCase()),
    querySelector: () => null,
    addEventListener: (t, fn) => {
      if (!docListeners.has(t)) docListeners.set(t, []);
      docListeners.get(t).push(fn);
    },
  };
  const ctx = vm.createContext({
    console, setTimeout, clearTimeout, Date, Map, Set, Array, Number, String, Boolean, Math, JSON, Error, Headers, AbortController,
    ResizeObserver: class { observe() {} },
    MutationObserver: class { observe() {} },
    getComputedStyle: () => ({ color: 'rgb(255, 255, 255)' }),
    document: docObj,
    window: {
      addEventListener: () => {},
      sidecar: {
        fetch: async (p, opts = {}) => {
          if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: uiSnap }) };
          if (p === '/api/stream') return new Promise((resolve) => { uiStreamResolver = resolve; });
          if (p === '/api/action') {
            const parsed = opts?.body ? JSON.parse(opts.body) : {};
            capturedUiActions.push(parsed);
            if (parsed.action === 'apply-settings' && parsed.build?.ccacheMaxSizeMB === '') {
              return { ok: false, status: 400, json: async () => ({ ok: false, error: 'ccacheMaxSizeMB must be a positive integer >= 1.' }) };
            }
          }
          return { ok: true, status: 200, json: async () => ({ ok: true, state: uiSnap }) };
        },
      },
    },
  });
  ctx.globalThis = ctx;
  vm.runInContext(appJsCode, ctx);
  await new Promise((r) => setTimeout(r, 20));

  // Dormant with detected disk: install form starts hidden; #btn-toggle-create-new toggles it
  assert.equal(getEl('install-form-card').classList.contains('hidden'), true);
  await getEl('btn-toggle-create-new').dispatch('click');
  assert.equal(getEl('install-form-card').classList.contains('hidden'), false);
  await getEl('btn-toggle-create-new').dispatch('click');
  assert.equal(getEl('install-form-card').classList.contains('hidden'), true);

  // Active with lowSpaceWarnMB: 0 and 500 MB free -> #low-space-warn stays hidden
  uiSnap = {
    ...uiSnap,
    seq: 2,
    config: { ...uiSnap.config, state: 'active', volume: { ...uiSnap.config.volume, driveLetter: 'R' } },
    scan: { ...uiSnap.scan, mounted: true, totalBytes: 4 * 1024 ** 3, usedBytes: 3.5 * 1024 ** 3, freeBytes: 500 * 1024 * 1024 },
  };
  if (uiStreamResolver) uiStreamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: uiSnap }) });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(getEl('low-space-warn').classList.contains('hidden'), true, 'lowSpaceWarnMB: 0 must hide #low-space-warn');

  // Active with lowSpaceWarnMB: 1024 and 500 MB free -> #low-space-warn is shown
  uiSnap = {
    ...uiSnap,
    seq: 3,
    config: { ...uiSnap.config, build: { ...uiSnap.config.build, lowSpaceWarnMB: 1024 } },
  };
  if (uiStreamResolver) uiStreamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: uiSnap }) });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(getEl('low-space-warn').classList.contains('hidden'), false, 'free < threshold must show #low-space-warn');
  assert.match(getEl('low-space-warn').textContent, /500\.0 MB remaining \(threshold 1024 MB\)/);

  // Blank numeric Settings fields must preserve '' (never Number('') -> 0) in collectSettingsPayload()
  await getEl('btn-settings').dispatch('click');
  getEl('set-ccache-max').value = '';
  getEl('set-low-space').value = '';
  getEl('set-warmup-trigger').value = '';
  getEl('set-warmup-target').value = '';
  await getEl('set-ccache-max').dispatch('input');
  await getEl('set-low-space').dispatch('input');
  await getEl('set-warmup-trigger').dispatch('input');
  await getEl('set-warmup-target').dispatch('input');
  await getEl('btn-settings-apply').dispatch('click');
  const blankApply = capturedUiActions.find((a) => a.action === 'apply-settings');
  assert.ok(blankApply, 'Expected apply-settings payload capture');
  assert.equal(blankApply.build.ccacheMaxSizeMB, '', 'Blank #set-ccache-max must preserve "" instead of 0');
  assert.equal(blankApply.build.lowSpaceWarnMB, '', 'Blank #set-low-space must preserve "" instead of 0');
  assert.equal(blankApply.build.vmWarmupTriggerMB, '', 'Blank #set-warmup-trigger must preserve "" instead of 0');
  assert.equal(blankApply.build.vmWarmupTargetMB, '', 'Blank #set-warmup-target must preserve "" instead of 0');

  // 9e. Shared app-wide floating dock, zero top-of-page banners, view-level locking, & inline stability
  const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
  const stylesCss = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'styles.css'), 'utf8');

  assert.doesNotMatch(indexHtml, /id="global-error-banner"/, 'index.html must not contain #global-error-banner');
  assert.doesNotMatch(indexHtml, /id="job-progress-card"/, 'index.html must not contain top #job-progress-card');
  const mainEnd = indexHtml.indexOf('</main>');
  const dockStart = indexHtml.indexOf('id="floating-dock"');
  const errPopIdx = indexHtml.indexOf('id="dock-error-popover"');
  const jobPopIdx = indexHtml.indexOf('id="dock-job-popover"');
  const modalIdx = indexHtml.indexOf('id="rebuild-modal"');
  const footerIdx = indexHtml.indexOf('id="settings-sticky-footer"');
  const toastIdx = indexHtml.indexOf('id="toast-banner"');
  assert.ok(mainEnd > 0 && dockStart > mainEnd, '#floating-dock must reside outside </main>');
  assert.ok(toastIdx > footerIdx, '#floating-dock must appear before #toast-banner');
  assert.ok(errPopIdx > dockStart, '#dock-error-popover must be nested inside #floating-dock');
  assert.ok(jobPopIdx > errPopIdx, '#dock-job-popover must be nested inside #floating-dock');
  assert.ok(modalIdx > jobPopIdx, '#rebuild-modal must be nested inside #floating-dock');
  assert.ok(footerIdx > modalIdx, '#rebuild-modal, #dock-job-popover, and #dock-error-popover must appear before #settings-sticky-footer');
  assert.match(indexHtml, /id="dock-error-title"/, 'index.html must define #dock-error-title');
  assert.match(indexHtml, /id="btn-dismiss-dock-error"/, 'index.html must define #btn-dismiss-dock-error');
  assert.match(indexHtml, /id="settings-volume-card"/, 'index.html must define #settings-volume-card');
  assert.match(indexHtml, /id="settings-build-card"/, 'index.html must define #settings-build-card');
  assert.match(indexHtml, /id="status-badge" class="summary-badge hidden"><\/span>/, '#status-badge must start hidden without hardcoded Dormant text');
  assert.match(indexHtml, /id="floating-dock" class="floating-dock hidden"/, '#floating-dock must start hidden when clean');
  assert.match(indexHtml, /id="settings-sticky-footer" class="sticky-settings-footer hidden"/, '#settings-sticky-footer must start hidden when clean');
  assert.match(indexHtml, /id="settings-maintenance-card"/, 'index.html must define #settings-maintenance-card');
  assert.match(indexHtml, /id="maintenance-dirty-note"/, 'index.html must define #maintenance-dirty-note');

  // Checkboxes in Settings must omit inline .mod-pill to prevent label wrapping, while text/select fields keep .mod-pill
  const checkFieldMatches = indexHtml.match(/<div class="field-row check-field[\s\S]*?<\/div>/g) || [];
  assert.equal(checkFieldMatches.length, 5, 'Expected 5 checkbox .field-row.check-field blocks in Settings');
  for (const blk of checkFieldMatches) {
    assert.doesNotMatch(blk, /class="mod-pill"/, `Checkbox field must not contain inline .mod-pill: ${blk}`);
  }
  assert.match(indexHtml, /for="set-size">Size \(GB\) <span class="mod-pill">Modified<\/span>/, 'Text/number fields must retain .mod-pill');

  const uacBlock = stylesCss.match(/(?:^|\n)\.uac-shield\s*\{([^}]*)\}/);
  assert.ok(uacBlock, 'styles.css must define .uac-shield');
  assert.doesNotMatch(uacBlock[1], /z-index\s*:/, 'Global .uac-shield must not set z-index outside .clear-audit-btn');
  const clearBtnBlock = stylesCss.match(/(?:^|\n)\.clear-audit-btn\s*\{([^}]*)\}/);
  assert.ok(clearBtnBlock, 'styles.css must define .clear-audit-btn');
  assert.match(clearBtnBlock[1], /isolation\s*:\s*isolate\s*;/, '.clear-audit-btn must isolate its internal stacking context');
  const dockBlock = stylesCss.match(/(?:^|\n)\.floating-dock\s*\{([^}]*)\}/);
  assert.ok(dockBlock, 'styles.css must define .floating-dock');
  assert.match(dockBlock[1], /position\s*:\s*absolute\s*;/);
  assert.match(dockBlock[1], /z-index\s*:\s*20\s*;/);
  const toastBlock = stylesCss.match(/(?:^|\n)\.toast\s*\{([^}]*)\}/);
  assert.ok(toastBlock && /z-index\s*:\s*40\s*;/.test(toastBlock[1]), '.toast must remain above .floating-dock');
  const cardHeaderTitleBlock = stylesCss.match(/(?:^|\n)\.card-header\s+\.card-title\s*\{([^}]*)\}/);
  assert.ok(cardHeaderTitleBlock && /white-space\s*:\s*nowrap\s*;/.test(cardHeaderTitleBlock[1]), '.card-header .card-title must prevent wrapping');
  const fieldLabelBlock = stylesCss.match(/(?:^|\n)\.field-row\s*>\s*label\s*\{([^}]*)\}/);
  assert.ok(fieldLabelBlock, 'styles.css must define .field-row > label');
  assert.doesNotMatch(fieldLabelBlock[1], /justify-content\s*:\s*space-between/, '.field-row > label must not spread inline children with space-between');
  const modPillBlock = stylesCss.match(/(?:^|\n)\.mod-pill\s*\{([^}]*)\}/);
  assert.ok(modPillBlock && /margin-left\s*:\s*auto\s*;/.test(modPillBlock[1]), '.mod-pill must align right via margin-left: auto');
  const footerBlock = stylesCss.match(/(?:^|\n)\.sticky-settings-footer\s*\{([^}]*)\}/);
  assert.ok(footerBlock && /box-shadow\s*:/.test(footerBlock[1]), '.sticky-settings-footer must define elevated box-shadow');
  assert.match(stylesCss, /(?:^|\n)\.rebuild-diff-changed\s*\{/, 'styles.css must define .rebuild-diff-changed');
  assert.match(stylesCss, /(?:^|\n)\.card\.is-card-disabled\s*\{/, 'styles.css must define .card.is-card-disabled');
  assert.match(stylesCss, /(?:^|\n)\.card\.is-card-locked\s*\{/, 'styles.css must define .card.is-card-locked');
  assert.match(stylesCss, /(?:^|\n)\.main-scroll\.is-view-locked\s+\.card\s*\{/, 'styles.css must define .main-scroll.is-view-locked .card');
  assert.match(stylesCss, /(?:^|\n)\.dock-error-popover\s*\{/, 'styles.css must define .dock-error-popover');
  assert.match(stylesCss, /(?:^|\n)\.dock-job-popover\s*\{/, 'styles.css must define .dock-job-popover');
  assert.match(stylesCss, /(?:^|\n)\.rebuild-popover\s*\{/, 'styles.css must define .rebuild-popover');
  assert.match(stylesCss, /(?:^|\n)\.sticky-settings-footer\.is-locked\s*\{/, 'styles.css must define .sticky-settings-footer.is-locked');
  for (const variant of ['primary', 'warn', 'danger']) {
    const hoverBlock = stylesCss.match(new RegExp(`(?:^|\\n)\\.btn\\.${variant}:hover:not\\(:disabled\\)\\s*\\{([^}]*)\\}`));
    assert.ok(hoverBlock && /background\s*:/.test(hoverBlock[1]), `.btn.${variant}:hover:not(:disabled) must explicitly set background`);
  }

  // Behavioral VM checks: dirty/rebuild footer classes, dock/maintenance mutual exclusivity, & rebuild popover lifecycle
  await getEl('btn-settings-reset').dispatch('click');
  assert.equal(getEl('floating-dock').classList.contains('hidden'), true, 'Floating dock must be hidden when clean');
  assert.equal(getEl('settings-sticky-footer').classList.contains('hidden'), true, 'Settings footer must be hidden when clean');
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-dirty'), false);
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-rebuild'), false);
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-disabled'), false);
  assert.equal(getEl('set-security-card').classList.contains('is-card-locked'), true, 'Volume Security card must be greyed out when Defender is absent');
  assert.equal(getEl('set-defender').disabled, true, '#set-defender must be disabled when Defender is absent');
  assert.equal(getEl('maintenance-dirty-note').classList.contains('hidden'), true);
  assert.equal(getEl('btn-uninstall').disabled, false);
  assert.equal(getEl('btn-settings-update-aim').disabled, false);
  assert.equal(getEl('chk-uninstall-driver').disabled, false);
  assert.equal(getEl('btn-clear-pooled-deps').disabled, true, 'Clear Deps must remain disabled when pioLibdepsBytes === 0');

  // Block-size-only change must reveal floating dock, disable Maintenance card, and highlight Block 128 KB -> 64 KB
  getEl('set-block').value = '16';
  await getEl('set-block').dispatch('input');
  assert.equal(getEl('floating-dock').classList.contains('hidden'), false, 'Floating dock must appear when dirty');
  assert.equal(getEl('settings-sticky-footer').classList.contains('hidden'), false, 'Settings footer must appear when dirty');
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-rebuild'), true);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-disabled'), true, 'Maintenance card must be greyed out while dirty');
  assert.equal(getEl('maintenance-dirty-note').classList.contains('hidden'), false);
  assert.equal(getEl('btn-uninstall').disabled, true);
  assert.equal(getEl('btn-settings-update-aim').disabled, true);
  assert.equal(getEl('chk-uninstall-driver').disabled, true);
  assert.equal(getEl('btn-clear-pooled-deps').disabled, true);
  getEl('rebuild-diff-list').children.length = 0;
  await getEl('btn-settings-apply').dispatch('click');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), false, 'Block-size change must open #rebuild-modal');
  const blockDiffChildren = getEl('rebuild-diff-list').children;
  const changedSpans = blockDiffChildren.filter((c) => c.className === 'rebuild-diff-changed');
  const unchangedSpans = blockDiffChildren.filter((c) => c.className === 'rebuild-diff-item');
  assert.deepEqual(changedSpans.map((c) => c.textContent), ['Block 128 KB \u2192 64 KB']);
  assert.deepEqual(unchangedSpans.map((c) => c.textContent), ['R:\\', '4 GB', 'Dynamic', "Label 'RAMBUILD'"]);

  // While confirming rebuild, view and all settings cards (including Maintenance without "Apply or Reset first") must lock
  assert.equal(getEl('main-scroll').classList.contains('is-view-locked'), true);
  assert.equal(getEl('settings-volume-card').classList.contains('is-card-locked'), true);
  assert.equal(getEl('set-security-card').classList.contains('is-card-locked'), true);
  assert.equal(getEl('settings-build-card').classList.contains('is-card-locked'), true);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-locked'), true);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-disabled'), false);
  assert.equal(getEl('maintenance-dirty-note').classList.contains('hidden'), true, 'Must hide "Apply or Reset first" while locked');
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-locked'), true);
  assert.equal(getEl('set-size').disabled, true);
  assert.equal(getEl('set-block').disabled, true);
  assert.equal(getEl('set-ccache-max').disabled, true);
  assert.equal(getEl('btn-settings-back').disabled, true);
  assert.equal(getEl('btn-refresh').disabled, true);
  assert.equal(getEl('btn-settings-reset').disabled, true);
  assert.equal(getEl('btn-settings-apply').disabled, true);

  // Cancel unlocks settings & footer while preserving base disabled states (vmWarmupEnabled is false)
  await getEl('btn-cancel-rebuild').dispatch('click');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(getEl('main-scroll').classList.contains('is-view-locked'), false);
  assert.equal(getEl('settings-volume-card').classList.contains('is-card-locked'), false);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-locked'), false);
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-disabled'), true);
  assert.equal(getEl('maintenance-dirty-note').classList.contains('hidden'), false);
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-locked'), false);
  assert.equal(getEl('set-size').disabled, false);
  assert.equal(getEl('set-warmup-trigger').disabled, true, 'Cancel must preserve disabled group inputs');
  assert.equal(getEl('btn-settings-reset').disabled, false);
  assert.equal(getEl('btn-settings-apply').disabled, false);

  await getEl('btn-settings-reset').dispatch('click');
  assert.equal(getEl('floating-dock').classList.contains('hidden'), true, 'Reset must hide floating dock');
  assert.equal(getEl('settings-sticky-footer').classList.contains('hidden'), true, 'Reset must hide settings footer');
  assert.equal(getEl('settings-maintenance-card').classList.contains('is-card-disabled'), false, 'Reset must re-enable Maintenance card');
  assert.equal(getEl('btn-uninstall').disabled, false);
  assert.equal(getEl('btn-settings-update-aim').disabled, false);
  assert.equal(getEl('chk-uninstall-driver').disabled, false);
  assert.equal(getEl('btn-clear-pooled-deps').disabled, true, 'Reset must preserve Clear Deps base disabled state');

  const actionsBeforeRebuild = capturedUiActions.length;
  getEl('set-size').value = '8';
  await getEl('set-size').dispatch('input');
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-dirty'), true);
  assert.equal(getEl('settings-sticky-footer').classList.contains('is-rebuild'), true);

  await getEl('btn-settings-apply').dispatch('click');
  assert.equal(capturedUiActions.length, actionsBeforeRebuild, 'Clicking Apply & Rebuild must open confirmation without posting yet');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), false, '#rebuild-modal must open above the footer');

  // Background stream update must NOT close an active confirmation popover
  uiSnap = { ...uiSnap, seq: 4 };
  if (uiStreamResolver) uiStreamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: uiSnap }) });
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), false, 'Background stream refresh must keep #rebuild-modal open');

  // Pressing Escape hides #rebuild-modal
  for (const fn of docListeners.get('keydown') || []) fn({ key: 'Escape' });
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), true, 'Escape must dismiss #rebuild-modal');

  // Editing any setting while #rebuild-modal is open hides it so diff cannot go stale
  await getEl('btn-settings-apply').dispatch('click');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), false);
  getEl('set-label').value = 'RAMFAST';
  await getEl('set-label').dispatch('input');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), true, 'Editing a setting must hide stale #rebuild-modal');

  // Closing settings via #btn-settings hides #rebuild-modal
  await getEl('btn-settings-apply').dispatch('click');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), false);
  await getEl('btn-settings').dispatch('click');
  assert.equal(getEl('rebuild-modal').classList.contains('hidden'), true, 'Closing settings must hide #rebuild-modal');

  docObj.visibilityState = 'hidden';
  for (const fn of docListeners.get('visibilitychange') || []) fn();
  if (uiStreamResolver) uiStreamResolver({ ok: false, status: 500, json: async () => ({}) });

  // 9f. Instant Frame-1 hydration from #crb-initial-state + GET / SSR injection + fast cached /api/state
  {
    const hElements = new Map();
    const hGetEl = (id) => {
      if (!hElements.has(id)) hElements.set(id, makeEl(id));
      return hElements.get(id);
    };
    hGetEl('status-badge').classList.add('hidden');
    hGetEl('view-active').classList.add('hidden');
    hGetEl('crb-initial-state').textContent = JSON.stringify(uiSnap);

    const hDocListeners = new Map();
    const hDoc = {
      documentElement: { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} },
      visibilityState: 'visible',
      getElementById: hGetEl,
      createElement: (tag) => makeEl('', tag.toUpperCase()),
      querySelector: () => null,
      addEventListener: (t, fn) => {
        if (!hDocListeners.has(t)) hDocListeners.set(t, []);
        hDocListeners.get(t).push(fn);
      },
    };
    let hStateCalls = 0;
    const hCtx = vm.createContext({
      console, setTimeout, clearTimeout, Date, Map, Set, Array, Number, String, Boolean, Math, JSON, Error, Headers, AbortController,
      ResizeObserver: class { observe() {} },
      MutationObserver: class { observe() {} },
      getComputedStyle: () => ({ color: 'rgb(255, 255, 255)' }),
      document: hDoc,
      window: {
        addEventListener: () => {},
        sidecar: {
          fetch: async (p) => {
            if (p === '/api/state') {
              hStateCalls++;
              return new Promise(() => {});
            }
            return new Promise(() => {});
          },
        },
      },
    });
    hCtx.globalThis = hCtx;
    vm.runInContext(appJsCode, hCtx);

    assert.equal(hGetEl('status-badge').textContent, 'Active · R:\\', 'Hydration must paint Active badge synchronously before /api/state resolves');
    assert.equal(hGetEl('status-badge').classList.contains('hidden'), false);
    assert.equal(hGetEl('view-active').classList.contains('hidden'), false, 'Hydration must show #view-active synchronously');
    assert.equal(hStateCalls, 1);

    hDoc.visibilityState = 'hidden';
    for (const fn of hDocListeners.get('visibilitychange') || []) fn();
  }

  // Live sidecar GET / SSR injection & fast POST /api/state { cached: true }
  const fxFast = await createIsolatedFixture();
  try {
    const sWarm = await fxFast.apiPost('/api/state');
    assert.equal(sWarm.status, 200);
    const seqBefore = sWarm.json.seq;

    const pageRes = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/`, {
      headers: { 'x-sidecar-token': 'test-ui-tok' },
    });
    assert.equal(pageRes.status, 200);
    const pageHtml = await pageRes.text();
    const ssrMatch = pageHtml.match(/<script id="crb-initial-state" type="application\/json">([\s\S]*?)<\/script>/);
    assert.ok(ssrMatch, 'GET / must inject #crb-initial-state JSON when warm');
    const ssrState = JSON.parse(ssrMatch[1]);
    assert.equal(ssrState.config.state, 'dormant');

    // Slow down probeSystem to prove { cached: true } does not block on PowerShell/probe
    let probeCalls = 0;
    fxFast.setProbeState(async () => {
      probeCalls++;
      await new Promise((r) => setTimeout(r, 350));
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
    const elapsedMs = Date.now() - t0;
    assert.equal(sCached.status, 200);
    assert.equal(sCached.json.cached, true);
    assert.ok(elapsedMs < 200, `Expected fast cached /api/state (< 200ms), got ${elapsedMs}ms`);

    // Wait for background refresh to complete and bump seq
    const streamAfter = await fxFast.apiPost('/api/stream', { sinceSeq: seqBefore, waitMs: 3000 });
    assert.equal(streamAfter.status, 200);
    assert.equal(streamAfter.json.changed, true);
    assert.ok(probeCalls >= 1, 'Background refresh must have run after cached /api/state');
  } finally {
    await fxFast.cleanup();
  }

  // 9g. Shared floating dock: Rebuild, Remove RAMDisk, Update AIM, 200ms delayed Clear Deps, Dormant Install, & Unmounted Remount
  {
    const eElements = new Map();
    const eGetEl = (id) => {
      if (!eElements.has(id)) eElements.set(id, makeEl(id));
      return eElements.get(id);
    };
    eGetEl('toast-banner').classList.add('hidden');
    eGetEl('floating-dock').classList.add('hidden');
    eGetEl('dock-job-popover').classList.add('hidden');
    eGetEl('dock-error-popover').classList.add('hidden');
    eGetEl('rebuild-modal').classList.add('hidden');
    eGetEl('settings-sticky-footer').classList.add('hidden');

    const eSnap = {
      ...uiSnap,
      seq: 10,
      lastError: null,
      prerequisites: { ...uiSnap.prerequisites, defenderAvailable: true },
      config: { ...uiSnap.config, state: 'active', volume: { ...uiSnap.config.volume, driveLetter: 'R', sizeGB: 4, blockSizeExp: 17 } },
      scan: { ...uiSnap.scan, pioLibdepsBytes: 1024 * 1024 },
    };
    let eStreamResolver = null;
    let eActionResolver = null;
    const eDocListeners = new Map();
    const eDoc = {
      documentElement: { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} },
      visibilityState: 'visible',
      getElementById: eGetEl,
      createElement: (tag) => makeEl('', tag.toUpperCase()),
      querySelector: () => null,
      addEventListener: (t, fn) => {
        if (!eDocListeners.has(t)) eDocListeners.set(t, []);
        eDocListeners.get(t).push(fn);
      },
    };
    // Intercept timers >= 1000ms (auto-close error timers) so we can verify pause/resume/auto-close deterministically
    let nextFakeTimerId = 90000;
    const capturedErrorTimers = new Map();
    const wrappedSetTimeout = (fn, ms) => {
      if (ms >= 1400 && ms <= 6000) {
        const id = ++nextFakeTimerId;
        capturedErrorTimers.set(id, { fn, ms, cleared: false });
        return id;
      }
      return setTimeout(fn, ms);
    };
    const wrappedClearTimeout = (id) => {
      if (capturedErrorTimers.has(id)) {
        capturedErrorTimers.get(id).cleared = true;
        return;
      }
      clearTimeout(id);
    };

    const eCtx = vm.createContext({
      console, setTimeout: wrappedSetTimeout, clearTimeout: wrappedClearTimeout,
      Date, Map, Set, Array, Number, String, Boolean, Math, JSON, Error, Headers, AbortController,
      ResizeObserver: class { observe() {} },
      MutationObserver: class { observe() {} },
      getComputedStyle: () => ({ color: 'rgb(255, 255, 255)' }),
      document: eDoc,
      window: {
        addEventListener: () => {},
        sidecar: {
          fetch: async (p) => {
            if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: eSnap }) };
            if (p === '/api/stream') return new Promise((resolve) => { eStreamResolver = resolve; });
            if (p === '/api/action') return new Promise((resolve) => { eActionResolver = resolve; });
            return { ok: true, status: 200, json: async () => ({ ok: true }) };
          },
        },
      },
    });
    eCtx.globalThis = eCtx;
    vm.runInContext(appJsCode, eCtx);
    await new Promise((r) => setTimeout(r, 20));

    await eGetEl('btn-settings').dispatch('click');
    assert.equal(eGetEl('set-security-card').classList.contains('is-card-locked'), false, 'Volume Security card must stay unlocked when Defender is available');
    eGetEl('set-size').value = '8';
    await eGetEl('set-size').dispatch('input');
    await eGetEl('btn-settings-apply').dispatch('click');
    assert.equal(eGetEl('rebuild-modal').classList.contains('hidden'), false);
    assert.equal(eGetEl('set-security-card').classList.contains('is-card-locked'), true, 'Volume Security card must lock while confirming rebuild');

    // Confirm rebuild: start in-flight apply without resolving yet
    const confirmPromise = eGetEl('btn-confirm-rebuild').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('rebuild-modal').classList.contains('hidden'), true);
    assert.equal(eGetEl('floating-dock').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false, 'Rebuild progress must appear inside floating dock');
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true, 'View must be locked while rebuild is in flight');
    assert.equal(eGetEl('settings-volume-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('settings-build-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('settings-maintenance-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('maintenance-dirty-note').classList.contains('hidden'), true);
    assert.equal(eGetEl('set-size').disabled, true);
    assert.equal(eGetEl('btn-settings-reset').disabled, true);
    assert.equal(eGetEl('btn-settings-apply').disabled, true);
    assert.equal(eGetEl('btn-settings').disabled, true);
    assert.equal(eGetEl('btn-refresh').disabled, true);
    assert.equal(eGetEl('btn-apply-label').textContent, 'Rebuilding…');

    // Live /api/stream activeJob update must render in #dock-job-popover
    if (eStreamResolver) {
      eStreamResolver({
        ok: true,
        status: 200,
        json: async () => ({
          ok: true,
          state: {
            ...eSnap,
            seq: 11,
            activeJob: {
              action: 'Rebuild',
              elevatedState: 'AWAITING_CLICK1',
              message: '4. Awaiting Click-1 Approval…',
              logs: ['step1'],
            },
          },
        }),
      });
    }
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-job-title').textContent, 'Rebuild');
    assert.equal(eGetEl('dock-job-elev-badge').textContent, 'AWAITING_CLICK1');
    assert.equal(eGetEl('dock-job-phase-text').textContent, '4. Awaiting Click-1 Approval…');
    assert.equal(eGetEl('dock-job-log-output').textContent, 'step1');

    // Simulate server setting lastError & pushing /api/stream right before /api/action returns 500
    const errText = 'Pre-flight timed out after 3.9s';
    if (eStreamResolver) {
      eStreamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: { ...eSnap, seq: 12, activeJob: null, lastError: errText } }) });
    }
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), true, 'Error popover must not flash prematurely while action is in flight');

    // Resolve /api/action with HTTP 500 failure -> persistent Settings Apply error
    eActionResolver({ ok: false, status: 500, json: async () => ({ ok: false, error: errText }) });
    await confirmPromise;

    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), true, 'Rebuild progress popover must hide once finished/failed');
    assert.equal(eGetEl('toast-banner').classList.contains('hidden'), true, 'Settings failure must not show toast');
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false, 'Settings failure must appear in floating dock');
    assert.equal(eGetEl('dock-error-title').textContent, 'Failed to Apply Settings');
    assert.equal(eGetEl('dock-error-text').textContent, errText);
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), false, 'View must unlock after failure');
    assert.equal(eGetEl('settings-volume-card').classList.contains('is-card-locked'), false);
    assert.equal(eGetEl('btn-settings-reset').disabled, false);
    assert.equal(eGetEl('btn-settings-apply').disabled, false);

    // Escape & field edit must NOT dismiss persistent #dock-error-popover
    for (const fn of eDocListeners.get('keydown') || []) fn({ key: 'Escape' });
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    eGetEl('set-size').value = '16';
    await eGetEl('set-size').dispatch('input');
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);

    // Top-right cross button dismisses error
    await eGetEl('btn-dismiss-dock-error').dispatch('click');
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), true);

    // Re-trigger failure, verify re-clicking Apply clears error
    await eGetEl('btn-settings-apply').dispatch('click');
    const confirmPromise2 = eGetEl('btn-confirm-rebuild').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    eActionResolver({ ok: false, status: 500, json: async () => ({ ok: false, error: 'Second failure' }) });
    await confirmPromise2;
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    await eGetEl('btn-settings-apply').dispatch('click');
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), true, 'Re-clicking Apply must clear error popover');
    await eGetEl('btn-cancel-rebuild').dispatch('click');

    // Re-trigger failure, verify Reset clears error and hides dock
    await eGetEl('btn-settings-apply').dispatch('click');
    const confirmPromise3 = eGetEl('btn-confirm-rebuild').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    eActionResolver({ ok: false, status: 500, json: async () => ({ ok: false, error: 'Third failure' }) });
    await confirmPromise3;
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    await eGetEl('btn-settings-reset').dispatch('click');
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), true, 'Reset must clear error popover');
    assert.equal(eGetEl('floating-dock').classList.contains('hidden'), true);

    // 9g-2. Remove RAMDisk (#btn-uninstall): immediate view lock, floating progress without footer, auto-closing error with hover-pause
    const uninstallBtn = eGetEl('btn-uninstall');
    uninstallBtn._lbl = makeEl('uninst-lbl', 'SPAN');
    uninstallBtn._lbl.textContent = 'Remove';
    capturedErrorTimers.clear();
    await uninstallBtn.dispatch('click'); // Arm 2-click confirm
    await new Promise((r) => setTimeout(r, 270));
    const uninstallClick2 = uninstallBtn.dispatch('click'); // Confirm!
    await new Promise((r) => setTimeout(r, 10));

    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true, 'Settings must be greyed out during Remove RAMDisk');
    assert.equal(eGetEl('settings-volume-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('set-security-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('settings-build-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('settings-maintenance-card').classList.contains('is-card-locked'), true);
    assert.equal(eGetEl('maintenance-dirty-note').classList.contains('hidden'), true, 'Must not show Apply or Reset first during Remove');
    assert.equal(eGetEl('btn-settings-back').disabled, true);
    assert.equal(eGetEl('btn-settings').disabled, true);
    assert.equal(eGetEl('btn-refresh').disabled, true);
    assert.equal(eGetEl('floating-dock').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false, 'Remove progress must float in dock');
    assert.equal(eGetEl('settings-sticky-footer').classList.contains('hidden'), true, 'Apply/Reset footer must stay hidden during clean Remove');

    if (eStreamResolver) {
      eStreamResolver({
        ok: true,
        status: 200,
        json: async () => ({
          ok: true,
          state: { ...eSnap, seq: 13, activeJob: { action: 'Unmount', elevatedState: 'AWAITING_CLICK1', message: '4. Awaiting Click-1 Approval…', logs: [] } },
        }),
      });
    }
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('dock-job-title').textContent, 'Removing RAMDisk');

    // Fail removal -> auto-closing floating error at bottom
    capturedErrorTimers.clear();
    eActionResolver({ ok: false, status: 409, json: async () => ({ ok: false, error: 'UAC cancelled by user' }) });
    await uninstallClick2;
    await new Promise((r) => setTimeout(r, 10));

    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), true);
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), false);
    assert.equal(eGetEl('toast-banner').classList.contains('hidden'), true);
    assert.equal(eGetEl('settings-sticky-footer').classList.contains('hidden'), true);
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-error-title').textContent, 'Failed to Remove RAMDisk');
    assert.equal(eGetEl('dock-error-text').textContent, 'UAC cancelled by user');

    const firstTimerEntry = [...capturedErrorTimers.values()].find((t) => t.ms === 5000);
    assert.ok(firstTimerEntry, 'Removal error must schedule a 5000ms auto-close timer');
    await eGetEl('dock-error-popover').dispatch('mouseenter');
    assert.equal(firstTimerEntry.cleared, true, 'Hovering error popover must pause auto-close timer');
    await eGetEl('dock-error-popover').dispatch('mouseleave');
    const resumedTimers = [...capturedErrorTimers.values()].filter((t) => !t.cleared);
    assert.equal(resumedTimers.length, 1, 'Leaving error popover must reschedule auto-close timer');
    resumedTimers[0].fn();
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), true, 'Auto-close timer must dismiss removal error');
    assert.equal(eGetEl('floating-dock').classList.contains('hidden'), true);

    // 9g-3. Update AIM (#btn-settings-update-aim): immediate lock + docked progress + auto-exit Settings on rebootRequired
    const updClick = eGetEl('btn-settings-update-aim').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true);
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-job-title').textContent, 'Updating AIM Toolkit');
    assert.equal(eGetEl('settings-sticky-footer').classList.contains('hidden'), true);
    eActionResolver({
      ok: true,
      status: 200,
      json: async () => ({
        ok: true,
        rebootRequired: true,
        state: { ...eSnap, seq: 14, config: { ...eSnap.config, state: 'reboot_required' } },
      }),
    });
    await updClick;
    assert.equal(eGetEl('view-settings').classList.contains('hidden'), true, 'Update AIM rebootRequired must exit Settings');
    assert.equal(eGetEl('view-reboot').classList.contains('hidden'), false, 'Update AIM rebootRequired must show Reboot Required view');

    // Return to active + Settings to test 200ms delayed progress for Clear Deps
    if (eStreamResolver) {
      eStreamResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: { ...eSnap, seq: 15 } }) });
    }
    await new Promise((r) => setTimeout(r, 10));
    await eGetEl('btn-settings').dispatch('click');
    const depsBtn = eGetEl('btn-clear-pooled-deps');
    depsBtn._lbl = makeEl('deps-lbl', 'SPAN');
    depsBtn._lbl.textContent = 'Clear Deps';
    await depsBtn.dispatch('click');
    await new Promise((r) => setTimeout(r, 270));
    const depsClick2 = depsBtn.dispatch('click');
    await new Promise((r) => setTimeout(r, 30));
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true, 'Clear Deps must lock view immediately');
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), true, 'Clear Deps must not flicker progress before 200ms');
    await new Promise((r) => setTimeout(r, 210));
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false, 'Clear Deps must reveal progress popover after 200ms');
    assert.equal(eGetEl('dock-job-title').textContent, 'Clearing Pooled Dependencies');
    eActionResolver({ ok: true, status: 200, json: async () => ({ ok: true, state: { ...eSnap, seq: 16 } }) });
    await depsClick2;
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), true);
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), false);

    // 9g-4. Non-Settings shared dock: Dormant Install & Unmounted Remount
    if (eStreamResolver) {
      eStreamResolver({
        ok: true,
        status: 200,
        json: async () => ({ ok: true, state: { ...eSnap, seq: 17, config: { ...eSnap.config, state: 'dormant' } } }),
      });
    }
    await new Promise((r) => setTimeout(r, 10));
    const instClick = eGetEl('btn-install').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true, 'Dormant Install must lock view');
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false, 'Dormant Install must show docked progress');
    assert.equal(eGetEl('dock-job-title').textContent, 'Installing RAMDisk');
    assert.equal(eGetEl('settings-sticky-footer').classList.contains('hidden'), true);
    eActionResolver({ ok: false, status: 500, json: async () => ({ ok: false, error: 'AIM download failed' }) });
    await instClick;
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-error-title').textContent, 'Failed to Install RAMDisk');
    await eGetEl('btn-dismiss-dock-error').dispatch('click');

    if (eStreamResolver) {
      eStreamResolver({
        ok: true,
        status: 200,
        json: async () => ({ ok: true, state: { ...eSnap, seq: 18, config: { ...eSnap.config, state: 'unmounted' } } }),
      });
    }
    await new Promise((r) => setTimeout(r, 10));
    const remountClick = eGetEl('btn-remount').dispatch('click');
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(eGetEl('main-scroll').classList.contains('is-view-locked'), true, 'Unmounted Remount must lock view');
    assert.equal(eGetEl('dock-job-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-job-title').textContent, 'Remounting RAMDisk');
    eActionResolver({ ok: false, status: 500, json: async () => ({ ok: false, error: 'Remount rejected' }) });
    await remountClick;
    assert.equal(eGetEl('dock-error-popover').classList.contains('hidden'), false);
    assert.equal(eGetEl('dock-error-title').textContent, 'Failed to Remount RAMDisk');
    await eGetEl('btn-dismiss-dock-error').dispatch('click');

    eDoc.visibilityState = 'hidden';
    for (const fn of eDocListeners.get('visibilitychange') || []) fn();
    if (eStreamResolver) eStreamResolver({ ok: false, status: 500, json: async () => ({}) });
  }

  // 9h. Backend activeUiJob tracking for Unmount and SetDefenderExclusion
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
    const sDuringDef = await fxJob.apiPost('/api/state', { cached: true });
    assert.equal(sDuringDef.json.state.activeJob?.action, 'SetDefenderExclusion', 'Defender update must publish SetDefenderExclusion activeJob');
    releaseJob();
    const defRes = await defP;
    assert.equal(defRes.status, 200);
    assert.equal(defRes.json.state.activeJob, null, 'activeJob must clear after SetDefenderExclusion');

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
    const sDuringUnm = await fxJob.apiPost('/api/state', { cached: true });
    assert.equal(sDuringUnm.json.state.activeJob?.action, 'Unmount', 'Managed uninstall must publish Unmount activeJob');
    releaseUnm();
    const unmRes = await unmP;
    assert.equal(unmRes.status, 200);
    assert.equal(unmRes.json.state.activeJob, null, 'activeJob must clear after Unmount');
  } finally {
    await fxJob.cleanup();
  }
});
