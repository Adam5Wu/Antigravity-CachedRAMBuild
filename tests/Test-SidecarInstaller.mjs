import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import {
  REPO_ROOT,
  buildStoredZip,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import * as installerMod from '../sidecars/manager/installer.mjs';
import {
  createInstaller,
} from '../sidecars/manager/installer.mjs';
import {
  createProvisionerCatalog,
  normalizeCatalog,
  getDefaultTrustedRelease,
  findTrustedReleaseByArchiveSha256,
  mergeEffectiveCatalog,
} from '../sidecars/manager/provisionerCatalog.mjs';
import { runPowerShellJson } from '../sidecars/manager/fsSafe.mjs';
import {
  UNPINNED_INSTALLER_WARNING_BANNER,
  TRUST_REFRESH_WARNING_BANNER,
  CLEAN_REINSTALL_WARNING_BANNER,
  CLEAN_UNINSTALL_WARNING_BANNER,
  buildElevatedReason,
} from '../sidecars/manager/elevatedClient.mjs';
import { createEnvGuard } from '../shared/test/headlessBrowser.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

const CANONICAL_CATALOG = normalizeCatalog(
  JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8'))
);
const PINNED_AIM_RELEASE = getDefaultTrustedRelease(CANONICAL_CATALOG);
const PINNED_AIM_INSTALLED_FILES = PINNED_AIM_RELEASE.installedFiles;

function computeTestManifestSha256(filesMap) {
  const norm = {};
  for (const [k, v] of Object.entries(filesMap || {})) {
    norm[String(k).toLowerCase()] = String(v).trim().toUpperCase();
  }
  const keys = Object.keys(norm).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  const canonical = keys.map((k) => `${k}=${norm[k]}`).join('\n');
  return crypto.createHash('sha256').update(Buffer.from(canonical, 'utf8')).digest('hex').toUpperCase();
}

registerOrderedTests(test, [
  {
    name: '1. Install 400 guards, SourceForge/GitHub mock fetch (ZipSlip/HTML/SHA-256/pinned) & update-aim -UpdateOnly without driveLetter',
    fn: async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  const envGuard = createEnvGuard(['USERPROFILE', 'PATH']);
  const fakeHome = path.join(fx.root, 'fakeHome');
  fs.mkdirSync(fakeHome, { recursive: true });
  process.env.USERPROFILE = fakeHome;
  process.env.PATH = (process.env.PATH || '').split(';').filter((seg) => seg && !fs.existsSync(path.join(seg, 'ccache.exe'))).join(';');

  try {
    for (const badSub of ['bad space', 'builds', '../x', 'CON']) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, rootSubfolder: badSub });
      assert.equal(r.status, 400);
    }
    for (const badBlock of [17.5, 'abc', 99, null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, blockSizeExp: badBlock });
      assert.equal(r.status, 400);
    }
    for (const badSize of [0, -1, 1.5, 'abc', null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, sizeGB: badSize });
      assert.equal(r.status, 400);
    }
    assert.equal((await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, label: null })).status, 400);

    fx.setProbeState({
      aimToolkit: { installed: false, version: null, rebootPending: false },
      aimDisks: [],
      defenderAvailable: true,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const sInit = await fx.apiPost('/api/state');
    assert.equal(sInit.json.state.prerequisites.ccache.installed, false);
    assert.equal(sInit.json.state.prerequisites.aimToolkit.pinnedVersion, PINNED_AIM_RELEASE.version);

    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const aimZipDl = 'https://downloads.sourceforge.net/project/aim-toolkit/20990101/AIMtk.zip';
    const validAimZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-valid-cab') }]);
    const validAimSha = crypto.createHash('sha256').update(validAimZip).digest('hex');

    // Default aimSource: 'pinned' fetches PINNED_AIM_RELEASE.url directly (independent of best_release.json)
    // and enforces HTML interstitial, exact bytes (2115314), and pinned SHA-256
    let pinnedMode = 'html';
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ release: { filename: '/20990101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }),
        };
      }
      if (url === PINNED_AIM_RELEASE.url) {
        if (pinnedMode === 'html') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('<!DOCTYPE html><html>wait</html>') };
        if (pinnedMode === 'badbytes') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('short') };
        if (pinnedMode === 'badsha') return { ok: true, status: 200, arrayBuffer: async () => Buffer.alloc(PINNED_AIM_RELEASE.bytes, 0x41) };
      }
      return { ok: false, status: 404 };
    });

    const rPinHtml = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rPinHtml.status, 500);
    assert.match(rPinHtml.json.error, /HTML interstitial/i);

    pinnedMode = 'badbytes';
    const rPinBytes = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rPinBytes.status, 409);
    assert.equal(rPinBytes.json.code, 'AIM_PINNED_UNAVAILABLE');
    assert.equal(rPinBytes.json.resolutionPlan?.scenario, 'pinned_unavailable');
    assert.equal(rPinBytes.json.resolutionPlan?.options?.[0]?.id, 'install_latest');
    assert.match(rPinBytes.json.error, /size mismatch/i);

    pinnedMode = 'badsha';
    const rPinSha = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rPinSha.status, 409);
    assert.equal(rPinSha.json.code, 'AIM_PINNED_UNAVAILABLE');
    assert.match(rPinSha.json.error, /SHA-256 mismatch/i);

    let aimMode = 'html';
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ release: { filename: '/20990101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }),
        };
      }
      if (url === aimZipDl) {
        if (aimMode === 'html') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('<!DOCTYPE html><html>wait</html>') };
        if (aimMode === 'badbytes') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('short') };
        if (aimMode === 'badsha') return { ok: true, status: 200, arrayBuffer: async () => Buffer.alloc(validAimZip.length, 0x41) };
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

    const rHtml = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rHtml.status, 500);
    assert.match(rHtml.json.error, /HTML interstitial/i);

    aimMode = 'badbytes';
    const rBytes = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rBytes.status, 500);
    assert.match(rBytes.json.error, /size mismatch/i);

    aimMode = 'badsha';
    const rSha = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rSha.status, 500);
    assert.match(rSha.json.error, /SHA-256 mismatch/i);

    const evilZip = buildStoredZip([{ name: '../evil.txt', data: Buffer.from('x') }, { name: 'files.cab', data: Buffer.from('MSCF') }]);
    const evilSha = crypto.createHash('sha256').update(evilZip).digest('hex');
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) return { ok: true, status: 200, json: async () => ({ release: { filename: '/20990101/AIMtk.zip', sha256sum: evilSha, bytes: evilZip.length, url: aimZipDl } }) };
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => evilZip };
      return { ok: false, status: 404 };
    });
    const rZipSlip = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rZipSlip.status, 500);
    assert.match(rZipSlip.json.error, /Unsafe ZIP entry/i);

    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) return { ok: true, status: 200, json: async () => ({ release: { filename: '/20990101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }) };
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

    const rOk = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: true, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rOk.status, 200);
    assert.equal(rOk.json.state.config.state, 'active');
    assert.ok(fs.existsSync(path.join(fx.handle.dataDir, 'bin', 'ccache.exe')));

    // update-aim works with no driveLetter when dormant and preserves ownership/dormant state
    const curCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    curCfg.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(curCfg, null, 2));

    fx.elevRequests.length = 0;
    const rUpd = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rUpd.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly=true'));
    assert.equal(rUpd.json.state.config.ownershipMode, 'adopted');

    const dormantCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    dormantCfg.state = 'dormant';
    dormantCfg.ownershipMode = 'managed';
    dormantCfg.volume.driveLetter = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(dormantCfg, null, 2));
    fx.elevRequests.length = 0;
    const rUpdDormant = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true, aimSource: 'latest', allowUnpinnedInstaller: true });
    assert.equal(rUpdDormant.status, 200);
    assert.equal(rUpdDormant.json.state.config.state, 'dormant');
    assert.equal(fx.elevRequests[0].args.includes('-DriveLetter'), false, 'update-aim without driveLetter must omit -DriveLetter');
  } finally {
    envGuard.restore();
    await fx.cleanup();
  }
    },
  },

  {
    name: '2. aimSource (pinned/latest/local), PINNED_AIM_RELEASE, banners, updateTargetVersion/Pinned & finish-post-reboot-mount',
    fn: async () => {
  assert.equal(PINNED_AIM_RELEASE.version, '20260420');
  assert.equal(PINNED_AIM_RELEASE.bytes, 2115314);
  assert.equal(PINNED_AIM_RELEASE.archiveSha256, '83b88e533dd10917ee38e6b2de3181c7dabb830c9afc76cea366ddc662bbc400');

  // 2a. buildElevatedReason banners (UNPINNED_INSTALLER_WARNING_BANNER & TRUST_REFRESH_WARNING_BANNER)
  const reasonPin = buildElevatedReason('Install & Mount R:\\ RAMDisk');
  assert.equal(reasonPin, 'Install & Mount R:\\ RAMDisk');

  const reasonUnp = buildElevatedReason('Install & Mount R:\\ RAMDisk', {
    allowUnpinnedInstaller: true,
    installerSha256: 'deadbeef'.repeat(8),
  });
  assert.ok(reasonUnp.startsWith(UNPINNED_INSTALLER_WARNING_BANNER));
  assert.match(reasonUnp, /Archive SHA-256: deadbeefdeadbeef/);

  const reasonRef = buildElevatedReason('Remount R:\\ RAMDisk', {
    refreshTrustedAimHashes: true,
    expectedInstalledDigest: 'CAFEBABE'.repeat(8),
    changedSummary: ['ramdyn.exe (modified)'],
  });
  assert.ok(reasonRef.startsWith(TRUST_REFRESH_WARNING_BANNER));
  assert.match(reasonRef, /Manifest SHA-256: CAFEBABECAFEBABE/);
  assert.match(reasonRef, /Changed binaries: ramdyn\.exe \(modified\)/);

  const reasonClean = buildElevatedReason('Mount R:\\ RAMDisk', {
    cleanReinstall: true,
    affectedDiskLetters: ['R', 'S'],
  });
  assert.ok(reasonClean.startsWith(CLEAN_REINSTALL_WARNING_BANNER));
  assert.match(reasonClean, /Affected RAMDisks \(files wiped\): R:, S:/);

  const reasonCleanUninst = buildElevatedReason('Uninstall R:\\', {
    cleanUninstall: true,
    affectedDiskLetters: ['R'],
  });
  assert.ok(reasonCleanUninst.startsWith(CLEAN_UNINSTALL_WARNING_BANNER));
  assert.match(reasonCleanUninst, /Affected RAMDisks \(files wiped\): R:/);

  // Unit test verifyInstalledAgainstUpstream (pinned unchanged, pinned upstream changed, 404, non-pinned match/mismatch, caching)
  const expectedPinnedMap = { ...PINNED_AIM_INSTALLED_FILES };
  const modifiedPinnedMap = { ...PINNED_AIM_INSTALLED_FILES, 'ramdyn.exe': 'F'.repeat(64) };
  const fakeCabZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-spot') }]);
  let spotCalls = 0;
  let spotMode = 'pinned404';
  const spotDummyDir = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-spot-dummy-'));
  try {
    const spotCatalog = createProvisionerCatalog({
      dataDir: spotDummyDir,
      installDir: path.join(spotDummyDir, 'missing-install'),
      toolsDir: path.join(spotDummyDir, 'missing-tools'),
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: true,
    });
    const spotInstaller = createInstaller({
      dataDir: spotDummyDir,
      downloadsDir: spotDummyDir,
      binDir: spotDummyDir,
      psDir: spotDummyDir,
      provisionerCatalog: spotCatalog,
      fetchFn: async (url) => {
        spotCalls++;
        if (spotMode === 'pinned404') return { ok: false, status: 404 };
        if (spotMode === 'reupload') return { ok: true, status: 200, arrayBuffer: async () => fakeCabZip };
        if (url.includes('/20251022/AIMtk.zip')) return { ok: true, status: 200, arrayBuffer: async () => fakeCabZip };
        return { ok: false, status: 404 };
      },
      inspectCab: async () => ({
        ok: true,
        signatureValid: true,
        signatureErrors: [],
        manifestSha256: computeTestManifestSha256(expectedPinnedMap),
        files: expectedPinnedMap,
      }),
      setJobProgress: () => {},
      bumpSeq: () => {},
      isClosed: () => false,
    });

    const vPin404 = await spotInstaller.verifyInstalledAgainstUpstream({
      version: '20260420',
      installedFiles: modifiedPinnedMap,
      manifestSha256: '1'.repeat(64),
    });
    assert.equal(vPin404.status, 'pinned_unavailable');
    assert.equal(vPin404.pinnedUpstreamChanged, true);
    assert.equal(spotCalls, 1);

    // Cache hit avoids second network fetch
    const vPin404Cached = await spotInstaller.verifyInstalledAgainstUpstream({
      version: '20260420',
      installedFiles: modifiedPinnedMap,
      manifestSha256: '1'.repeat(64),
    });
    assert.equal(vPin404Cached.status, 'pinned_unavailable');
    assert.equal(spotCalls, 1, 'verifyInstalledAgainstUpstream must cache results by version+manifestSha256');

    spotMode = 'reupload';
    const vPinChanged = await spotInstaller.verifyInstalledAgainstUpstream({
      version: '20260420',
      installedFiles: modifiedPinnedMap,
      manifestSha256: '2'.repeat(64),
    });
    assert.equal(vPinChanged.status, 'pinned_upstream_changed');
    assert.equal(vPinChanged.pinnedUpstreamChanged, true);

    const vOtherMatch = await spotInstaller.verifyInstalledAgainstUpstream({
      version: '20251022',
      installedFiles: expectedPinnedMap,
      manifestSha256: '3'.repeat(64),
    });
    assert.equal(vOtherMatch.status, 'matched');

    const vOtherMismatch = await spotInstaller.verifyInstalledAgainstUpstream({
      version: '20251022',
      installedFiles: modifiedPinnedMap,
      manifestSha256: '4'.repeat(64),
    });
    assert.equal(vOtherMismatch.status, 'mismatched');
    assert.equal(vOtherMismatch.changedFiles[0].name, 'ramdyn.exe');
  } finally {
    fs.rmSync(spotDummyDir, { recursive: true, force: true });
  }

  const fx = await createIsolatedFixture({ mountSubst: true });
  try {
    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const latestZipDl = 'https://downloads.sourceforge.net/project/aim-toolkit/20990101/AIMtk.zip';
    const validLatestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest-cab') }]);
    const validLatestSha = crypto.createHash('sha256').update(validLatestZip).digest('hex');

    let fetchedPinnedUrl = 0;
    let fetchedLatestUrl = 0;
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            release: { filename: '/20990101/AIMtk.zip', sha256sum: validLatestSha, bytes: validLatestZip.length, url: latestZipDl },
          }),
        };
      }
      if (url === PINNED_AIM_RELEASE.url) {
        fetchedPinnedUrl++;
        return { ok: false, status: 503 };
      }
      if (url === latestZipDl) {
        fetchedLatestUrl++;
        return { ok: true, status: 200, arrayBuffer: async () => validLatestZip };
      }
      return { ok: false, status: 404 };
    });

    // 2b. updateTargetVersion & updateTargetPinned across installed < 20260420, == 20260420, == 20990101
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20250101', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const stOld = await fx.apiPost('/api/state');
    assert.equal(stOld.json.state.prerequisites.aimToolkit.pinnedVersion, '20260420');
    assert.equal(stOld.json.state.prerequisites.aimToolkit.latestVersion, '20990101');
    assert.equal(stOld.json.state.prerequisites.aimToolkit.pinnedUpstreamMismatch, false);
    assert.equal(stOld.json.state.prerequisites.aimToolkit.updateTargetVersion, '20260420');
    assert.equal(stOld.json.state.prerequisites.aimToolkit.updateTargetPinned, true);
    assert.equal(stOld.json.state.prerequisites.aimToolkit.updateAvailable, true);

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const stPin = await fx.apiPost('/api/state');
    assert.equal(stPin.json.state.prerequisites.aimToolkit.updateTargetVersion, '20990101');
    assert.equal(stPin.json.state.prerequisites.aimToolkit.updateTargetPinned, false);
    assert.equal(stPin.json.state.prerequisites.aimToolkit.updateAvailable, true);

    fx.setProbeState({
      aimToolkit: { installed: true, version: '20990101', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const stCur = await fx.apiPost('/api/state');
    assert.equal(stCur.json.state.prerequisites.aimToolkit.updateTargetVersion, null);
    assert.equal(stCur.json.state.prerequisites.aimToolkit.updateTargetPinned, false);
    assert.equal(stCur.json.state.prerequisites.aimToolkit.updateAvailable, false);

    // 2b-ii. pinnedUpstreamMismatch false when best_release.json matches exact pinned 20260420 digest+bytes, true when digest differs
    for (const expectMismatch of [false, true]) {
      const fxMis = await createIsolatedFixture({ mountSubst: false });
      try {
        const repSha = expectMismatch ? 'f'.repeat(64) : PINNED_AIM_RELEASE.archiveSha256;
        fxMis.setFetchImpl(async (url) => {
          if (url === sfUrl) {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                release: {
                  filename: '/20260420/AIMtk.zip',
                  sha256sum: repSha,
                  bytes: PINNED_AIM_RELEASE.bytes,
                  url: PINNED_AIM_RELEASE.url,
                },
              }),
            };
          }
          return { ok: false, status: 404 };
        });
        const stMis = await fxMis.apiPost('/api/state');
        assert.equal(stMis.json.state.prerequisites.aimToolkit.latestVersion, '20260420');
        assert.equal(stMis.json.state.prerequisites.aimToolkit.pinnedUpstreamMismatch, expectMismatch);
      } finally {
        await fxMis.cleanup();
      }
    }

    // 2c. Direct acquireAimInstaller unit tests: pinned fetches PINNED_AIM_RELEASE.url even when best_release.json points to 20990101
    const dlDir = path.join(fx.root, 'unitDownloads');
    const unitCatalog = createProvisionerCatalog({
      dataDir: path.join(fx.root, 'unitCatData'),
      installDir: path.join(fx.root, 'missing-install'),
      toolsDir: path.join(fx.root, 'missing-tools'),
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: true,
    });
    const unitInst = createInstaller({
      dataDir: fx.root,
      downloadsDir: dlDir,
      binDir: path.join(fx.root, 'unitBin'),
      provisionerCatalog: unitCatalog,
      fetchFn: async (url) => {
        if (url === sfUrl) {
          return {
            ok: true,
            status: 200,
            json: async () => ({ release: { filename: '/20990101/AIMtk.zip', sha256sum: validLatestSha, bytes: validLatestZip.length, url: latestZipDl } }),
          };
        }
        if (url === PINNED_AIM_RELEASE.url) {
          fetchedPinnedUrl++;
          return { ok: true, status: 200, arrayBuffer: async () => Buffer.alloc(PINNED_AIM_RELEASE.bytes, 0x22) };
        }
        if (url === latestZipDl) {
          fetchedLatestUrl++;
          return { ok: true, status: 200, arrayBuffer: async () => validLatestZip };
        }
        return { ok: false, status: 404 };
      },
      setJobProgress: () => {},
      bumpSeq: () => {},
      isClosed: () => false,
    });
    await assert.rejects(() => unitInst.acquireAimInstaller({ aimSource: 'pinned' }), /SHA-256 mismatch/);
    assert.ok(fetchedPinnedUrl >= 1, "aimSource: 'pinned' must fetch PINNED_AIM_RELEASE.url directly");

    const latestRes = await unitInst.acquireAimInstaller({ aimSource: 'latest' });
    assert.equal(latestRes.source, 'latest');
    assert.equal(latestRes.isPinned, false);
    assert.equal(latestRes.version, '20990101');
    assert.equal(latestRes.sha256, validLatestSha);
    assert.ok(fetchedLatestUrl >= 1);

    // 2d. aimSource: 'local' validates .zip and .cab and preserves local file
    const localZipPath = path.join(fx.root, 'local_aim.zip');
    const localCabPath = path.join(fx.root, 'local_aim.cab');
    const localBadPath = path.join(fx.root, 'local_bad.txt');
    fs.writeFileSync(localZipPath, validLatestZip);
    fs.writeFileSync(localCabPath, Buffer.from('MSCF-local-cab'));
    fs.writeFileSync(localBadPath, 'bad');

    const localZipRes = await unitInst.acquireAimInstaller({ aimSource: 'local', localInstallerPath: localZipPath });
    assert.equal(localZipRes.source, 'local');
    assert.equal(localZipRes.isPinned, false);
    assert.equal(localZipRes.installerPath, path.resolve(localZipPath));

    const localCabRes = await unitInst.acquireAimInstaller({ aimSource: 'local', localInstallerPath: localCabPath });
    assert.equal(localCabRes.source, 'local');
    assert.equal(localCabRes.isPinned, false);
    await assert.rejects(() => unitInst.acquireAimInstaller({ aimSource: 'local', localInstallerPath: localBadPath }), /\.zip.*\.cab/i);

    // 2e. install with aimSource: 'latest' requires allowUnpinnedInstaller: true (400 if false), then forwards -AllowUnpinnedInstaller + banner and cleans downloadsDir zip
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rMissingAllow = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      aimSource: 'latest',
      allowUnpinnedInstaller: false,
    });
    assert.equal(rMissingAllow.status, 400);
    assert.match(rMissingAllow.json.error, /allowUnpinnedInstaller/i);
    const downloadsDir = path.join(fx.handle.dataDir, 'downloads');
    assert.equal(fs.existsSync(path.join(downloadsDir, 'AIMtk.zip')), false, 'Rejected unpinned download must still clean up downloadsDir temp zip');

    fx.elevRequests.length = 0;
    const rInstLatest = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      aimSource: 'latest',
      allowUnpinnedInstaller: true,
    });
    assert.equal(rInstLatest.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'), 'unpinned latest install must forward -AllowUnpinnedInstaller=true');
    assert.equal(fx.elevRequests[0].args.some((a) => /^-AllowUnpinnedAimVersion(?:=|$)/.test(a)), false, 'must never forward legacy -AllowUnpinnedAimVersion');
    assert.ok(String(fx.elevRequests[0].reason || '').includes(UNPINNED_INSTALLER_WARNING_BANNER), 'must prepend UNPINNED_INSTALLER_WARNING_BANNER');
    assert.equal(fs.existsSync(path.join(downloadsDir, 'AIMtk.zip')), false, 'Completed install must clean up downloadsDir temp zip');

    // Local installer file must NOT be deleted on success or error
    const cfgForLocal = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    cfgForLocal.state = 'dormant';
    cfgForLocal.volume.driveLetter = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgForLocal, null, 2));

    const rLocalMissingAllow = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      aimSource: 'local',
      localInstallerPath: localZipPath,
      allowUnpinnedInstaller: false,
    });
    assert.equal(rLocalMissingAllow.status, 400);
    assert.equal(fs.existsSync(localZipPath), true, 'User local installer file must NEVER be deleted on 400 rejection');

    fx.elevRequests.length = 0;
    const rLocalOk = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      aimSource: 'local',
      localInstallerPath: localZipPath,
      allowUnpinnedInstaller: true,
    });
    assert.equal(rLocalOk.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
    assert.equal(fs.existsSync(localZipPath), true, 'User local installer file must NEVER be deleted after install');

    // 2f. update-aim with aimSource: 'latest' & allowUnpinnedInstaller: true forwards -AllowUnpinnedInstaller=true
    fx.elevRequests.length = 0;
    const rUpdLatest = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'latest',
      allowUnpinnedInstaller: true,
    });
    assert.equal(rUpdLatest.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
    assert.ok(String(fx.elevRequests[0].reason || '').includes(UNPINNED_INSTALLER_WARNING_BANNER));

    // 2g. finish-post-reboot-mount consumes pendingPostRebootMount & clears it on completion (no legacy -AllowUnpinnedAimVersion)
    const cfgPath = path.join(fx.handle.dataDir, 'config.json');
    const cfgReboot = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgReboot.state = 'reboot_required';
    cfgReboot.pendingPostRebootMount = {
      driveLetter: fx.ramDrive,
      sizeGB: 6,
      dynamic: true,
      blockSizeExp: 17,
      label: 'POSTREBOOT',
      defenderExclusion: false,
      createdAt: new Date().toISOString(),
    };
    fs.writeFileSync(cfgPath, JSON.stringify(cfgReboot, null, 2));

    fx.elevRequests.length = 0;
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));
    const rFinish = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
    assert.equal(rFinish.status, 200, `finish-post-reboot-mount failed: ${JSON.stringify(rFinish.json)}`);
    assert.equal(rFinish.json.state.config.state, 'active');
    assert.equal(rFinish.json.state.config.volume.sizeGB, 6);
    assert.equal(rFinish.json.state.config.volume.label, 'POSTREBOOT');
    assert.equal(rFinish.json.state.config.pendingPostRebootMount, null, 'pendingPostRebootMount must clear after finish-post-reboot-mount');
    assert.equal(fx.elevRequests[0].args.some((a) => /^-AllowUnpinnedAimVersion(?:=|$)/.test(a)), false);
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '3. inspect-aim-cab.ps1 extracts real makecab.exe CAB cleanly under StrictMode Latest',
    fn: async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-cab-e2e-'));
  try {
    const srcDir = path.join(tmpDir, 'src');
    fs.mkdirSync(srcDir, { recursive: true });
    const fileContents = {
      'aim_ll.exe': 'synthetic-aim-ll',
      'aim_cli.exe': 'synthetic-aim-cli',
      'aimapi.dll': 'synthetic-aimapi',
      'RamDyn.exe': 'synthetic-ramdyn',
    };
    for (const [name, text] of Object.entries(fileContents)) {
      fs.writeFileSync(path.join(srcDir, name), text);
    }

    const cabPath = path.join(tmpDir, 'files.cab');
    const ddfPath = path.join(tmpDir, 'make.ddf');
    const ddfLines = [
      '.OPTION EXPLICIT',
      `.Set CabinetNameTemplate=files.cab`,
      `.Set DiskDirectory1=${tmpDir}`,
      '.Set Cabinet=on',
      '.Set Compress=off',
      ...Object.keys(fileContents).map((n) => `"${path.join(srcDir, n)}" "${n}"`),
    ];
    fs.writeFileSync(ddfPath, ddfLines.join('\r\n'));

    execFileSync('makecab.exe', ['/F', ddfPath], { cwd: tmpDir, windowsHide: true });
    assert.ok(fs.existsSync(cabPath), 'makecab.exe must produce files.cab');

    const psDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', 'sidecars', 'manager', 'ps');
    const res = await runPowerShellJson(
      'inspect-aim-cab.ps1',
      { cabPath, readOnlyLibDir: path.join(REPO_ROOT, 'provisioner', 'lib') },
      { psDir, dataDir: tmpDir, timeoutMs: 30000 }
    );
    assert.equal(res.ok, true, `inspect-aim-cab.ps1 failed: ${JSON.stringify(res)}`);
    assert.equal(res.signatureValid, false, 'unsigned synthetic binaries must report signatureValid: false');
    assert.ok(Array.isArray(res.signatureErrors) && res.signatureErrors.length >= 3);
    for (const [name, text] of Object.entries(fileContents)) {
      const expected = crypto.createHash('sha256').update(text).digest('hex').toUpperCase();
      assert.equal(res.files[name.toLowerCase()], expected, `SHA-256 mismatch for ${name}`);
    }
    assert.equal(res.manifestSha256, computeTestManifestSha256(res.files));
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
    },
  },

  {
    name: '4. Single-SoT trusted-aim-releases.json parity, zero hardcoded 20260420/hashes in sidecars/manager/ & removed legacy exports',
    fn: () => {
  assert.equal('PINNED_AIM_RELEASE' in installerMod, false, 'installer.mjs must not export removed PINNED_AIM_RELEASE');
  assert.equal('PINNED_AIM_INSTALLED_FILES' in installerMod, false, 'installer.mjs must not export removed PINNED_AIM_INSTALLED_FILES');
  assert.equal(fs.existsSync(path.join(REPO_ROOT, 'tools', 'Elevated-AimProvisioner.ps1')), false, 'Removed monolith tools/Elevated-AimProvisioner.ps1 must not exist');

  const rawCat = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8'));
  const normCat = normalizeCatalog(rawCat);
  assert.equal(normCat.schemaVersion, 1);
  assert.equal(normCat.defaultVersion, '20260420');
  const defRel = getDefaultTrustedRelease(normCat);
  assert.equal(defRel.version, '20260420');
  assert.equal(defRel.archiveSha256, rawCat.releases['20260420'].archiveSha256.toLowerCase());
  assert.equal(Object.keys(defRel.installedFiles).length, 10);

  const sidecarDir = path.join(REPO_ROOT, 'sidecars', 'manager');
  const walkFiles = (dir) => {
    const out = [];
    for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
      if (ent.name === 'node_modules') continue;
      const full = path.join(dir, ent.name);
      if (ent.isDirectory()) out.push(...walkFiles(full));
      else if (/\.(mjs|js|ps1)$/i.test(ent.name)) out.push(full);
    }
    return out;
  };
  for (const filePath of walkFiles(sidecarDir)) {
    const text = fs.readFileSync(filePath, 'utf8').replace(/^\uFEFF/, '');
    const rel = path.relative(REPO_ROOT, filePath);
    assert.equal(text.includes('20260420'), false, `${rel} must not contain hardcoded AIM version '20260420'`);
  }

  const detectText = fs.readFileSync(path.join(sidecarDir, 'ps', 'detect-env.ps1'), 'utf8').replace(/^\uFEFF/, '');
  assert.equal(/[0-9A-Fa-f]{64}/.test(detectText), false, 'detect-env.ps1 must not hardcode 64-char SHA-256 hex literals');
  const workerHandlersText = fs
    .readFileSync(path.join(sidecarDir, 'ps', '_worker-handlers.ps1'), 'utf8')
    .replace(/^\uFEFF/, '');
  assert.equal(
    /[0-9A-Fa-f]{64}/.test(workerHandlersText),
    false,
    '_worker-handlers.ps1 must not hardcode 64-char SHA-256 hex literals'
  );
    },
  },

  {
    name: '5. Multi-version catalog normalization, monotonic mergeEffectiveCatalog, requiresCatalogSync & offline local policy',
    fn: async () => {
  const mkFiles = (fillChar) => ({
    'Aim_LL.exe': fillChar.repeat(64),
    'AIM_CLI.exe': fillChar.repeat(64),
    'aimapi.dll': fillChar.repeat(64),
    'config.exe': fillChar.repeat(64),
    'RamDiskUI.exe': fillChar.repeat(64),
    'RamDyn.exe': fillChar.repeat(64),
    'driver:phdskmnt.sys': fillChar.repeat(64),
  });

  // 5a. Case normalization: archiveSha256 -> lowercase, installedFiles keys -> lowercase, values -> uppercase
  const zipA = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-cat-v1') }]);
  const shaA = crypto.createHash('sha256').update(zipA).digest('hex');
  const zipB = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-cat-v2') }]);
  const shaB = crypto.createHash('sha256').update(zipB).digest('hex');
  const zipUnknown = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-cat-unknown') }]);

  const normAuth = normalizeCatalog({
    schemaVersion: 1,
    catalogVersion: 1,
    defaultVersion: '20260420',
    releases: {
      '20260420': {
        url: 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip',
        bytes: zipA.length,
        archiveSha256: shaA.toUpperCase(),
        installedFiles: Object.fromEntries(Object.entries(mkFiles('a')).map(([k, v]) => [k, v.toLowerCase()])),
      },
    },
  });
  assert.equal(normAuth.releases['20260420'].version, '20260420');
  assert.equal(normAuth.releases['20260420'].archiveSha256, shaA.toLowerCase());
  assert.equal(normAuth.releases['20260420'].installedFiles['aim_ll.exe'], 'A'.repeat(64));
  assert.equal(findTrustedReleaseByArchiveSha256(normAuth, shaA.toUpperCase())?.version, '20260420');

  const normAdvNewer = normalizeCatalog({
    schemaVersion: 1,
    catalogVersion: 2,
    defaultVersion: '20260701',
    releases: {
      '20260420': normAuth.releases['20260420'],
      '20260701': {
        url: 'https://downloads.sourceforge.net/project/aim-toolkit/20260701/AIMtk.zip',
        bytes: zipB.length,
        archiveSha256: shaB.toUpperCase(),
        installedFiles: mkFiles('B'),
      },
    },
  });

  // 5b. Monotonic mergeEffectiveCatalog
  const mergedNewer = mergeEffectiveCatalog(normAuth, normAdvNewer);
  assert.equal(mergedNewer.catalogVersion, 2);
  assert.equal(mergedNewer.defaultVersion, '20260701');
  assert.ok(mergedNewer.releases['20260420'] && mergedNewer.releases['20260701']);

  const mergedSameVer = mergeEffectiveCatalog(normAuth, { ...normAdvNewer, catalogVersion: 1 });
  assert.equal(mergedSameVer.defaultVersion, '20260420', 'mergeEffectiveCatalog must not adopt equal catalogVersion');
  const mergedBadSchema = mergeEffectiveCatalog(normAuth, { ...normAdvNewer, schemaVersion: 2 });
  assert.equal(mergedBadSchema.defaultVersion, '20260420', 'mergeEffectiveCatalog must ignore schemaVersion !== 1');

  // 5c. Multi-version isPinned, matchedTrustedVersion, requiresCatalogSync & offline local policy
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-inst-multiver-'));
  try {
    const dataDir = path.join(tmpDir, 'data');
    const dlDir = path.join(tmpDir, 'dl');
    const authDir = path.join(tmpDir, 'auth');
    fs.mkdirSync(dataDir, { recursive: true });
    fs.mkdirSync(path.join(authDir, 'lib'), { recursive: true });
    fs.writeFileSync(path.join(authDir, 'trusted-aim-releases.json'), JSON.stringify(normAuth, null, 2));
    for (const ro of ['AimReadOnlyCommon.ps1', 'AimDiscovery.ps1', 'AimTrust.ps1']) {
      fs.copyFileSync(path.join(REPO_ROOT, 'provisioner', 'lib', ro), path.join(authDir, 'lib', ro));
    }
    fs.copyFileSync(path.join(REPO_ROOT, 'shared', 'ps', 'PsPrimitives.ps1'), path.join(authDir, 'lib', 'PsPrimitives.ps1'));
    fs.writeFileSync(
      path.join(dataDir, 'advisory-catalog.json'),
      JSON.stringify({ checkedAt: Date.now(), latestTag: 'v3.1.0', schemaVersion: 1, catalog: normAdvNewer })
    );

    const catProv = createProvisionerCatalog({
      dataDir,
      installDir: authDir,
      toolsDir: path.join(tmpDir, 'missing-tools'),
      provisionerDir: path.join(tmpDir, 'missing-prov'),
      disableAdvisoryFetch: true,
    });

    let sfLatestMode = 'auth';
    const inst = createInstaller({
      dataDir,
      downloadsDir: dlDir,
      binDir: path.join(tmpDir, 'bin'),
      psDir: path.join(tmpDir, 'ps'),
      provisionerCatalog: catProv,
      fetchFn: async (url) => {
        if (url === 'https://sourceforge.net/projects/aim-toolkit/best_release.json') {
          if (sfLatestMode === 'auth') {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                release: {
                  filename: '/20260420/AIMtk.zip',
                  sha256sum: shaA,
                  bytes: zipA.length,
                  url: normAuth.releases['20260420'].url,
                },
              }),
            };
          }
          return {
            ok: true,
            status: 200,
            json: async () => ({
              release: {
                filename: '/20260701/AIMtk.zip',
                sha256sum: shaB,
                bytes: zipB.length,
                url: normAdvNewer.releases['20260701'].url,
              },
            }),
          };
        }
        if (url === normAuth.releases['20260420'].url) return { ok: true, status: 200, arrayBuffer: async () => zipA };
        if (url === normAdvNewer.releases['20260701'].url) return { ok: true, status: 200, arrayBuffer: async () => zipB };
        return { ok: false, status: 404 };
      },
      setJobProgress: () => {},
      bumpSeq: () => {},
      isClosed: () => false,
    });

    // pinned uses effectiveCatalog.defaultVersion (20260701, advisory-only) -> requiresCatalogSync: true
    const pinAdvRes = await inst.acquireAimInstaller({ aimSource: 'pinned' });
    assert.equal(pinAdvRes.isPinned, true);
    assert.equal(pinAdvRes.matchedTrustedVersion, '20260701');
    assert.equal(pinAdvRes.requiresCatalogSync, true);

    // latest matching auth release -> isPinned: true, requiresCatalogSync: false
    sfLatestMode = 'auth';
    const latAuthRes = await inst.acquireAimInstaller({ aimSource: 'latest' });
    assert.equal(latAuthRes.isPinned, true);
    assert.equal(latAuthRes.matchedTrustedVersion, '20260420');
    assert.equal(latAuthRes.requiresCatalogSync, false);

    // latest matching advisory-only release -> isPinned: true, requiresCatalogSync: true
    sfLatestMode = 'adv';
    const latAdvRes = await inst.acquireAimInstaller({ aimSource: 'latest' });
    assert.equal(latAdvRes.isPinned, true);
    assert.equal(latAdvRes.matchedTrustedVersion, '20260701');
    assert.equal(latAdvRes.requiresCatalogSync, true);

    // Offline aimSource: 'local' policy
    const localAuthPath = path.join(tmpDir, 'local_auth.zip');
    const localAdvPath = path.join(tmpDir, 'local_adv.zip');
    const localUnknownPath = path.join(tmpDir, 'local_unk.zip');
    fs.writeFileSync(localAuthPath, zipA);
    fs.writeFileSync(localAdvPath, zipB);
    fs.writeFileSync(localUnknownPath, zipUnknown);

    const locAuth = await inst.acquireAimInstaller({ aimSource: 'local', localInstallerPath: localAuthPath });
    assert.equal(locAuth.isPinned, true);
    assert.equal(locAuth.matchedTrustedVersion, '20260420');
    assert.equal(locAuth.requiresCatalogSync, false);
    assert.equal(locAuth.bestEffortCatalogSync, false);

    const locAdvStrict = await inst.acquireAimInstaller({
      aimSource: 'local',
      localInstallerPath: localAdvPath,
      allowUnpinned: false,
    });
    assert.equal(locAdvStrict.isPinned, true);
    assert.equal(locAdvStrict.matchedTrustedVersion, '20260701');
    assert.equal(locAdvStrict.requiresCatalogSync, true);
    assert.equal(locAdvStrict.bestEffortCatalogSync, false);

    const locAdvConsent = await inst.acquireAimInstaller({
      aimSource: 'local',
      localInstallerPath: localAdvPath,
      allowUnpinned: true,
    });
    assert.equal(locAdvConsent.isPinned, false);
    assert.equal(locAdvConsent.matchedTrustedVersion, '20260701');
    assert.equal(locAdvConsent.requiresCatalogSync, true);
    assert.equal(locAdvConsent.bestEffortCatalogSync, true);

    const locUnk = await inst.acquireAimInstaller({
      aimSource: 'local',
      localInstallerPath: localUnknownPath,
      allowUnpinned: true,
    });
    assert.equal(locUnk.isPinned, false);
    assert.equal(locUnk.matchedTrustedVersion, null);
    assert.equal(locUnk.requiresCatalogSync, false);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
    },
  },
], { salt: 'crb-sidecar-installer' });
