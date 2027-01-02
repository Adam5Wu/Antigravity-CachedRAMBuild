import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { registerOrderedTests, runOrderedSubtests } from '../shared/test/orderGuard.mjs';
import {
  createEnvGuard,
  launchBrowser,
  resolveChromiumExecutable,
  shouldFailOnMissingBrowser,
  waitUntil,
} from '../shared/test/headlessBrowser.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { readSidecarVersion } from '../shared/js/sidecarBootstrap.mjs';
import {
  buildPinnedUnavailablePlan,
  buildTrustResolutionPlan,
} from '../sidecars/manager/actions/trustPreflight.mjs';
import {
  getDefaultTrustedRelease,
  normalizeCatalog,
} from '../sidecars/manager/provisionerCatalog.mjs';
import {
  buildStoredZip,
  createIsolatedFixture,
  getFreeDriveLetter,
  makeBaseProbe,
  writeTestConfig,
} from './lib/sidecarFixture.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..');
const EXPECTED_PANEL_VERSION = readSidecarVersion(path.join(REPO_ROOT, 'sidecars', 'manager'));
assert.match(EXPECTED_PANEL_VERSION, /^v\d+\.\d+\.\d+/);
const CANONICAL_CATALOG = normalizeCatalog(
  JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8')),
);
const PINNED_AIM_RELEASE = getDefaultTrustedRelease(CANONICAL_CATALOG);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const DIGEST_A = 'A'.repeat(64);
const DIGEST_B = 'B'.repeat(64);
const SF_BEST_URL = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
const LATEST_ZIP_URL = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';

const DRIFTED_TRUST = {
  status: 'drifted',
  installedVersion: PINNED_AIM_RELEASE.version,
  recordedVersion: PINNED_AIM_RELEASE.version,
  recordedAtUtc: '2026-12-16T00:00:00Z',
  trustSource: 'pinned-install',
  manifestSha256: DIGEST_A,
  recordedManifestSha256: DIGEST_B,
  signatureErrors: [],
  changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: DIGEST_B, actualSha256: DIGEST_A }],
};

const UNRECORDED_TRUST = {
  status: 'unrecorded',
  installedVersion: PINNED_AIM_RELEASE.version,
  recordedVersion: null,
  recordedAtUtc: null,
  trustSource: null,
  manifestSha256: DIGEST_A,
  recordedManifestSha256: null,
  signatureErrors: [],
  changedFiles: [],
};

const MOUNTED_OTHER_DISK = {
  driveLetter: 'Q',
  mounted: true,
  label: 'OTHER',
  sizeGB: 2,
  dynamic: true,
  blockSizeExp: 17,
  fileSystem: 'NTFS',
  registrySource: 'prefixed',
  totalBytes: 2 * 1024 * 1024 * 1024,
  freeBytes: 1024 * 1024 * 1024,
};

async function createAndBootManager(opts) {
  const token = 'crb-browser-tok';
  process.env.ANTIGRAVITY_LS_ADDRESS = '127.0.0.1:1';
  process.env.ANTIGRAVITY_CSRF_TOKEN = 'crb-csrf';
  process.env.ANTIGRAVITY_SIDECAR_WEB_PORT = '0';
  process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN = token;

  const mgr = await startManager({
    webPort: 0,
    uiToken: token,
    skipAclHardening: true,
    disableAdvisoryFetch: true,
    skipExplorerRefresh: true,
    useInProcessMutexOnly: true,
    registerSignalHandlers: false,
    disableAutoScan: true,
    fetchImpl: async () => new Response(JSON.stringify({}), { status: 404 }),
    ...opts,
  });
  return {
    mgr,
    token,
    baseUrl: `http://127.0.0.1:${mgr.webPort}/?token=${encodeURIComponent(token)}`,
  };
}

async function withManager(dataDir, elevDir, mgrOpts, browser, artifactName, fn) {
  const guard = createEnvGuard([
    'CACHED_RAM_BUILD_DATA_DIR',
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
  ]);
  process.env.CACHED_RAM_BUILD_DATA_DIR = dataDir;
  let boot = null;
  try {
    boot = await createAndBootManager({ dataDir, elevatedDataDir: elevDir, ...mgrOpts });
    return await browser.withPage(artifactName, (page) => fn(page, boot));
  } finally {
    await boot?.mgr.close();
    guard.restore();
  }
}

registerOrderedTests(test, [
  {
    name: 'BrowserUi: full Cached RAM Build side-pane workflows in Headless Chromium',
    fn: async (t) => {
  const browserExe = resolveChromiumExecutable();
  if (!browserExe) {
    if (shouldFailOnMissingBrowser()) {
      assert.fail('No Chromium/Chrome/Edge executable available in CI.');
    }
    t.skip('No local Chromium/Chrome/Edge executable available.');
    return;
  }

  const envGuard = createEnvGuard([
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
    'CACHED_RAM_BUILD_DATA_DIR',
    'ELEVATED_EXEC_RUNNER_PATH',
  ]);
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-browser-ui-'));
  const makeSubtestDirs = (label) => {
    const subDataDir = path.join(tempRoot, `${label}-data`);
    const subElevDir = path.join(tempRoot, `${label}-elev`);
    fs.mkdirSync(subDataDir, { recursive: true });
    fs.mkdirSync(subElevDir, { recursive: true });
    return { dataDir: subDataDir, elevDir: subElevDir };
  };
  const testDriveLetter = getFreeDriveLetter();
  const altDriveLetter = ['S', 'T', 'U', 'V', 'W', 'Y'].find((d) => d !== testDriveLetter);
  const otherDiskLetter = ['Q', 'P', 'O', 'N', 'M'].find((d) => d !== testDriveLetter && d !== altDriveLetter);
  const otherMountedDisk = { ...MOUNTED_OTHER_DISK, driveLetter: otherDiskLetter };
  assert.equal(fs.existsSync(`${testDriveLetter}:\\`), false, `Leased testDriveLetter ${testDriveLetter}: must not be mounted`);

  const adoptProbe = {
    ...makeBaseProbe([{ ...otherMountedDisk, label: 'RAMBUILD', sizeGB: 4 }]),
    freeDriveLetters: [testDriveLetter, altDriveLetter],
    recommendedDriveLetter: testDriveLetter,
  };
  const browser = await launchBrowser({ executablePath: browserExe, viewport: { width: 420, height: 800 } });

  const latestZipBuf = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest') }]);
  const latestZipSha = crypto.createHash('sha256').update(latestZipBuf).digest('hex');

  async function withIsolatedFx(trust, aimDisks, opts, fn) {
    const fx = await createIsolatedFixture({ mountSubst: false, driveLetter: testDriveLetter, ...opts });
    try {
      fx.setFetchImpl(async (url) => {
        if (url === SF_BEST_URL) {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              release: { filename: '/20260501/AIMtk.zip', sha256sum: latestZipSha, bytes: latestZipBuf.length, url: LATEST_ZIP_URL },
            }),
          };
        }
        if (url === LATEST_ZIP_URL) {
          return { ok: true, status: 200, arrayBuffer: async () => latestZipBuf };
        }
        return { ok: false, status: 404 };
      });
      fx.setProbeState({
        ...makeBaseProbe(aimDisks, trust, PINNED_AIM_RELEASE.version),
        freeDriveLetters: [testDriveLetter, altDriveLetter],
        recommendedDriveLetter: testDriveLetter,
      });
      const fxBaseUrl = `http://127.0.0.1:${fx.handle.webPort}/?token=${encodeURIComponent(fx.uiToken)}`;
      return await fn(fx, fxBaseUrl);
    } finally {
      await fx.cleanup();
    }
  }

  try {
    await runOrderedSubtests(t, [
      {
        name: 'dormant view, adopt card, create form, theme & POST auth',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub1-dormant');
          await withManager(
            dataDir,
            elevDir,
            {
              probeSystem: async () => adoptProbe,
              detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
            },
            browser,
            'crb-browser-ui-dormant',
            async (page, boot) => {
              await page.goto(boot.baseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });
              await page.waitForSelector('#adopt-card', { visible: true });
              assert.equal(await page.isVisible('#panel-version'), true);
              assert.equal(await page.getText('#panel-version'), EXPECTED_PANEL_VERSION);
              await page.setViewport(280, 800);
              await page.assertNoHorizontalOverflow();
              const pvFit = await page.evaluate(() => {
                const el = document.getElementById('panel-version');
                if (!el) return null;
                const r = el.getBoundingClientRect();
                return { left: r.left, right: r.right, width: r.width, height: r.height, vw: window.innerWidth };
              });
              assert.ok(
                pvFit && pvFit.width > 0 && pvFit.height > 0 && pvFit.left >= 0 && pvFit.right <= pvFit.vw,
                `#panel-version must fit within 280px viewport, got ${JSON.stringify(pvFit)}`,
              );
              await page.setViewport(420, 800);
              await page.assertNoHorizontalOverflow();
              await page.assertThemeAndApiContract({
                token: boot.token,
                darkBg: '#1e1e1e',
                darkFg: '#e6e6e6',
                lightBg: '#f7f7f8',
                lightFg: '#222222',
              });

              await page.click('#btn-toggle-create-new');
              await page.waitForSelector('#install-form-card', { visible: true });
              const instDriveOpts = await page.evaluate(() => Array.from(document.querySelectorAll('#inst-drive option')).map((o) => o.textContent));
              assert.ok(instDriveOpts.length >= 2 && instDriveOpts.every((t) => /^[M-Z]:$/.test(t)), `Expected M:-Z: without \\, got ${JSON.stringify(instDriveOpts)}`);
              assert.deepEqual(instDriveOpts, [...instDriveOpts].sort());
              await page.setChecked('#inst-ccache', false);
              await page.waitForSelector('#ccache-tradeoff-callout', { visible: true });
              await page.setChecked('#inst-ccache', true);
              await page.setChecked('#inst-dynamic', false);
              await page.waitForSelector('#inst-static-cap-note', { visible: true });
              await page.setChecked('#inst-dynamic', true);

              await page.click('.advanced-details summary');
              await page.selectOption('#inst-aim-source', 'local');
              await page.waitForSelector('#inst-local-aim-wrap', { visible: true });
              await page.waitForSelector('#inst-aim-source-warning', { visible: true });
              await page.selectOption('#inst-aim-source', 'pinned');
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            },
          );
        },
      },
      {
        name: 'unmounted managed view, settings dirty tracking, apply & rebuild modal',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub2-unmounted');
          const runnerStub = path.join(elevDir, 'Invoke-ElevatedRunner.ps1');
          fs.writeFileSync(runnerStub, '# stub runner\n');
          fs.writeFileSync(
            path.join(elevDir, 'runtime.json'),
            JSON.stringify({ port: 45000, token: 'test-tok', pid: process.pid, protocolVersion: 2 }),
          );
          const runnerEnvGuard = createEnvGuard(['ELEVATED_EXEC_RUNNER_PATH']);
          process.env.ELEVATED_EXEC_RUNNER_PATH = runnerStub;
          writeTestConfig(dataDir, { state: 'unmounted', ownershipMode: 'managed' }, testDriveLetter);
          try {
            await withManager(
            dataDir,
            elevDir,
            {
              probeSystem: async () => ({
                ...makeBaseProbe([]),
                freeDriveLetters: [testDriveLetter, altDriveLetter],
                recommendedDriveLetter: testDriveLetter,
              }),
              detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
              probeMigration: async () => ({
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
                onDisk: {
                  eligible: true,
                  stagingBase: 'C:\\staging',
                  stagingDrive: 'C:',
                  freeBytes: 50 * 1024 * 1024 * 1024,
                  estimatedWriteMB: 1,
                  reason: '',
                },
              }),
            },
            browser,
            'crb-browser-ui-unmounted-settings',
            async (page, boot) => {
              await page.goto(boot.baseUrl);
              await page.waitForSelector('#view-unmounted', { visible: true });
              await page.waitForSelector('#unmounted-managed-actions', { visible: true });
              assert.equal(await page.isDisabled('#btn-remount'), false);
              await page.assertNoHorizontalOverflow();

              await page.click('#btn-unmounted-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              const lowSpaceMeta = await page.evaluate(() => {
                const row = document.querySelector('.field-row[data-field="build.lowSpaceWarnPct"]');
                const lbl = row?.querySelector('label[for="set-low-space"]');
                return {
                  labelText: lbl ? lbl.textContent.trim() : '',
                  title: row?.getAttribute('title') || '',
                  noteCount: row ? row.querySelectorAll('.muted-note').length : -1,
                };
              });
              assert.match(lowSpaceMeta.labelText, /Min Free Headroom \(5–20%\)/);
              assert.equal(lowSpaceMeta.noteCount, 0, 'Min Free Headroom must not render an inline .muted-note');
              assert.match(lowSpaceMeta.title, /Warns on dashboard.*gates rebuild migration.*test-runner scratch headroom/i);
              assert.equal(await page.getValue('#set-warmup-min'), '512');
              assert.equal(await page.getValue('#set-warmup-target'), '2048');
              await page.fill('#set-low-space', '15');
              await page.setChecked('#set-warmup-enabled', false);
              assert.equal(await page.isDisabled('#set-warmup-min'), true);
              assert.equal(await page.isDisabled('#set-warmup-target'), true);
              await page.waitForSelector('#settings-dirty-count', { visible: true });
              assert.match(await page.getText('#settings-dirty-count'), /2 changed/);
              await page.waitForSelector('#settings-sticky-footer', { visible: true });
              assert.equal(await page.hasClass('.field-row[data-field="build.lowSpaceWarnPct"]', 'is-dirty'), true);

              await page.click('#btn-settings-reset');
              await page.waitForHidden('#settings-sticky-footer');
              assert.equal(await page.getValue('#set-low-space'), '10');

              await page.fill('#set-low-space', '12');
              await page.click('#btn-settings-apply');
              await page.waitForHidden('#settings-sticky-footer');

              await page.fill('#set-size', '6');
              assert.equal(await page.isDisabled('#btn-settings-apply'), false);
              await page.click('#btn-settings-apply');
              await page.waitForSelector('#rebuild-modal', { visible: true });
              assert.equal(await page.isVisible('#floating-dock'), true);
              assert.equal(await page.isVisible('#rebuild-migration-mode-wrap'), true);
              assert.equal(await page.evaluate(() => document.getElementById('rebuild-mode-inram')?.checked), true);
              await page.click('#rebuild-mode-ondisk');
              assert.equal(await page.evaluate(() => document.getElementById('rebuild-mode-ondisk')?.checked), true);
              assert.match(await page.getText('#rebuild-preserve-data-note'), /Temporarily writes ~1 MB to C:/);
              await page.click('#btn-cancel-rebuild');
              await page.waitForHidden('#rebuild-modal');
              await page.click('#btn-settings-reset');
              await page.waitForHidden('#settings-sticky-footer');

              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            },
          );
          } finally {
            runnerEnvGuard.restore();
          }
        },
      },
      {
        name: 'reboot required view',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub3-reboot');
          writeTestConfig(dataDir, {
            state: 'reboot_required',
            ownershipMode: 'managed',
            pendingPostRebootMount: {
              driveLetter: testDriveLetter,
              previousDriveLetter: null,
              sizeGB: 4,
              dynamic: true,
              blockSizeExp: 17,
              label: 'RAMBUILD',
              defenderExclusion: true,
              createdAt: new Date().toISOString(),
            },
          }, testDriveLetter);
          await withManager(
            dataDir,
            elevDir,
            {
              probeSystem: async () => ({
                ...makeBaseProbe([]),
                freeDriveLetters: [testDriveLetter, altDriveLetter],
                recommendedDriveLetter: testDriveLetter,
              }),
              detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
            },
            browser,
            'crb-browser-ui-reboot',
            async (page, boot) => {
              await page.goto(boot.baseUrl);
              await page.waitForSelector('#view-reboot', { visible: true });
              await page.waitForSelector('#btn-finish-post-reboot-mount', { visible: true });
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            },
          );
        },
      },
      {
        name: 'active adopted dashboard, dock job hover pause & AIM trust modal UI',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub4-active');
          const runnerStub = path.join(elevDir, 'Invoke-ElevatedRunner.ps1');
          fs.writeFileSync(runnerStub, '# stub runner\n');
          fs.writeFileSync(
            path.join(elevDir, 'runtime.json'),
            JSON.stringify({ port: 1, token: 'test-tok', pid: process.pid, protocolVersion: 2, version: '2.0.0' }),
          );
          const runnerEnvGuard = createEnvGuard(['ELEVATED_EXEC_RUNNER_PATH']);
          process.env.ELEVATED_EXEC_RUNNER_PATH = runnerStub;
          writeTestConfig(dataDir, { state: 'unmounted', ownershipMode: 'adopted', pendingPostRebootMount: null }, testDriveLetter);
          try {
            await withManager(
            dataDir,
            elevDir,
            {
              probeSystem: async () => adoptProbe,
              detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
            },
            browser,
            'crb-browser-ui-active-dock',
            async (page, boot) => {
              await page.goto(boot.baseUrl);
              await page.waitForSelector('#view-unmounted', { visible: true });
              await page.waitForSelector('#unmounted-adopted-actions', { visible: true });
              assert.equal(await page.isVisible('#status-badge'), true);
              assert.equal(await page.getText('#status-badge'), 'Unmounted');
              assert.equal(await page.isVisible('#ownership-badge'), false);
              assert.equal(await page.getText('#unmounted-status-badge'), `Offline (${testDriveLetter}:\\)`);

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  seq: (G.ui.seq || 0) + 10,
                  config: { ...G.ui.snapshot.config, state: 'active', ownershipMode: 'adopted' },
                  activeJob: null,
                  prerequisites: G.ui.snapshot.prerequisites,
                  detectedAimDisks: [],
                  aclDrift: {
                    drifted: true,
                    driveLetter: 'R',
                    issues: ['R:\\temp allows non-owner read'],
                  },
                  scan: {
                    ramRoot: 'R:\\',
                    driveRoot: 'R:\\',
                    mounted: true,
                    writable: true,
                    totalBytes: 4 * 1024 * 1024 * 1024,
                    freeBytes: 3 * 1024 * 1024 * 1024,
                    usedBytes: 1024 * 1024 * 1024,
                    buildsBytes: 512 * 1024 * 1024,
                    cachesBytes: 256 * 1024 * 1024,
                    pluginsBytes: 128 * 1024 * 1024,
                    testsBytes: 64 * 1024 * 1024,
                    unlockedTestsBytes: 64 * 1024 * 1024,
                    hasUnresolvedTestLocks: false,
                    testLocks: [{ pid: 4455, project: 'zw-scanner', userKey: 'u_1', runDir: 'zw-run-1', unverified: false }],
                    pioLibdepsBytes: 64 * 1024 * 1024,
                    compilerCacheBytes: 32 * 1024 * 1024,
                    tempBytes: 16 * 1024 * 1024,
                    otherBytes: 64 * 1024 * 1024,
                    orphanCount: 1,
                    builds: [
                      {
                        projectKey: 'demo-repo/wt1',
                        name: 'demo-repo',
                        worktreeId: 'wt1',
                        stack: 'PlatformIO',
                        sourcePath: 'C:\\src\\demo-repo',
                        ramBuildRoot: 'R:\\builds\\demo-repo\\wt1',
                        bytes: 512 * 1024 * 1024,
                        isOrphan: false,
                        locked: false,
                        hasBuildLock: false,
                        hasShellLock: false,
                        locks: [],
                      },
                    ],
                    plugins: [
                      {
                        pluginName: 'serial-monitor',
                        path: 'R:\\plugins\\serial-monitor',
                        bytes: 128 * 1024 * 1024,
                        locked: false,
                        locks: [],
                      },
                    ],
                    tests: [
                      {
                        runDir: 'zw-run-1',
                        project: 'zw-scanner',
                        path: 'R:\\tests\\u_1\\zw-run-1',
                        bytes: 32 * 1024 * 1024,
                        locked: true,
                        currentUser: true,
                        unverified: false,
                        locks: [{ pid: 4455, unverified: false }],
                      },
                      {
                        runDir: 'old-cached-run',
                        project: 'crb',
                        path: 'R:\\tests\\u_1\\old-cached-run',
                        bytes: 32 * 1024 * 1024,
                        locked: false,
                        currentUser: true,
                        unverified: false,
                        locks: [],
                      },
                    ],
                    ccacheStats: {
                      available: true,
                      cacheSizeMB: 64,
                      maxSizeMB: 2048,
                      hits: 10,
                      misses: 2,
                      totalLookups: 12,
                      hitRate: 83.3,
                    },
                  },
                });
              });

              await page.waitForSelector('#view-active', { visible: true });
              assert.equal(await page.isVisible('#plugins-section'), true);
              assert.equal(await page.isVisible('#tests-section'), true);
              assert.equal(await page.getText('#tests-count-badge'), '2');
              assert.match(await page.getText('#view-active'), /Cached Builds/);
              assert.match(await page.getText('#view-active'), /Cached Tests/);
              assert.equal(await page.isVisible('#btn-prune-orphans'), true);
              assert.equal(await page.isVisible('#seg-tests'), true);
              assert.match(await page.getText('#usage-legend'), /Test Runs:/);
              assert.equal(await page.isVisible('#status-badge'), false);
              assert.equal(await page.isVisible('#ownership-badge'), false);
              assert.equal(await page.isVisible('#volume-identity-badge'), true);
              assert.equal(await page.getText('#volume-identity-badge'), `Adopted (${testDriveLetter}:\\)`);
              assert.equal(await page.getText('#builds-count-badge'), '1');
              assert.equal(await page.getText('#plugins-count-badge'), '1');
              await page.assertNoHorizontalOverflow();

              // #btn-clear-caches enablement respects unlockedTestsBytes and hasUnresolvedTestLocks
              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  scan: {
                    ...G.ui.snapshot.scan,
                    compilerCacheBytes: 0,
                    tempBytes: 0,
                    testsBytes: 64 * 1024 * 1024,
                    unlockedTestsBytes: 32 * 1024 * 1024,
                    hasUnresolvedTestLocks: false,
                    testLocks: [{ pid: 4455, project: 'zw-scanner', runDir: 'zw-run-1', unverified: false }],
                  },
                });
              });
              assert.equal(await page.isDisabled('#btn-clear-caches'), false);

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  scan: {
                    ...G.ui.snapshot.scan,
                    compilerCacheBytes: 0,
                    tempBytes: 0,
                    testsBytes: 64 * 1024 * 1024,
                    unlockedTestsBytes: 0,
                    hasUnresolvedTestLocks: true,
                    testLocks: [
                      { pid: 4455, project: 'zw-scanner', runDir: null, unverified: true },
                      { pid: 5566, project: 'esp-serial', runDir: 'esp-1', unverified: false },
                    ],
                  },
                });
              });
              assert.equal(await page.isDisabled('#btn-clear-caches'), true);
              assert.equal(await page.isVisible('#tests-section'), true);

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  scan: {
                    ...G.ui.snapshot.scan,
                    compilerCacheBytes: 32 * 1024 * 1024,
                    tempBytes: 16 * 1024 * 1024,
                    testsBytes: 0,
                    unlockedTestsBytes: 0,
                    hasUnresolvedTestLocks: false,
                    testLocks: [],
                    tests: [],
                  },
                });
              });
              assert.equal(await page.isVisible('#seg-tests'), false);
              assert.equal(await page.isVisible('#tests-section'), false);
              assert.equal(await page.isDisabled('#btn-clear-caches'), false);

              await page.click('#btn-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              await page.waitForSelector('#adopted-lock-banner', { visible: true });
              assert.equal(await page.isVisible('#settings-ownership-badge'), true);
              assert.equal(await page.getText('#settings-ownership-badge'), 'Adopted');
              await page.click('#btn-clear-pooled-deps');
              await page.waitFor(() => document.getElementById('btn-clear-pooled-deps')?.classList.contains('armed'), {
                message: 'clear pooled deps button armed',
              });
              await page.press('Escape');
              await page.waitFor(() => !document.getElementById('btn-clear-pooled-deps')?.classList.contains('armed'), {
                message: 'clear pooled deps disarmed on Escape',
              });
              await page.click('#btn-settings-back');
              await page.waitForSelector('#view-active', { visible: true });

              await page.click('#btn-clear-caches');
              await page.waitFor(() => document.getElementById('btn-clear-caches')?.classList.contains('armed'), {
                message: 'clear caches button armed',
              });
              await page.press('Escape');
              await page.waitFor(() => !document.getElementById('btn-clear-caches')?.classList.contains('armed'), {
                message: 'clear caches disarmed',
              });

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.openAimTrustModal({
                  action: 'mount',
                  payload: {},
                  trust: {
                    status: 'drifted',
                    installedVersion: '2026.02',
                    recordedVersion: '2026.01',
                    changedFiles: [{ name: 'phdskmnt.sys', kind: 'modified' }],
                  },
                });
              });
              await page.waitForSelector('#aim-trust-modal', { visible: true });
              assert.equal(await page.isVisible('#aim-trust-diff-list'), true);
              await page.click('#btn-confirm-aim-trust');
              await page.waitFor(() => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'), {
                message: 'AIM trust confirm button armed',
              });
              await page.click('#btn-cancel-aim-trust');
              await page.waitForHidden('#aim-trust-modal');

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.showCompactSuccessNotice({
                  title: 'Settings Applied',
                  message: 'Saved low-space threshold.',
                  autoCloseMs: 6000,
                });
              });
              await page.waitForSelector('#dock-job-popover', { visible: true });
              await page.hover('#dock-job-popover');
              await sleep(80);
              assert.equal(await page.hasClass('#dock-job-popover', 'is-autoclose-paused'), true);
              await page.click('#btn-dismiss-dock-job');
              await page.waitForHidden('#dock-job-popover');

              await page.assertClean();
            },
          );
          } finally {
            runnerEnvGuard.restore();
          }
        },
      },
      {
        name: 'dormant upstream mismatch, local browse & live HTTP 409 AIM trust round-trip',
        fn: async () => {
          await withIsolatedFx(
            DRIFTED_TRUST,
            [otherMountedDisk],
            { browseAimInstaller: async () => ({ cancelled: false, path: 'C:\\Temp\\AIM-local.zip' }) },
            async (fx, fxBaseUrl) => browser.withPage('crb-browser-ui-aim-cases', async (page) => {
              await page.goto(fxBaseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });
              await page.click('#btn-toggle-create-new');
              await page.waitForSelector('#install-form-card', { visible: true });
              await page.click('.advanced-details summary');

              await page.evaluate(async (pinnedVer) => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 10,
                  prerequisites: {
                    ...G.ui.snapshot.prerequisites,
                    aimToolkit: {
                      ...G.ui.snapshot.prerequisites.aimToolkit,
                      installed: true,
                      installedVersion: '20260101',
                      pinnedVersion: pinnedVer,
                      latestVersion: pinnedVer,
                      pinnedUpstreamMismatch: true,
                      updateAvailable: true,
                      updateTargetVersion: pinnedVer,
                      updateTargetPinned: false,
                    },
                  },
                });
              }, PINNED_AIM_RELEASE.version);
              await page.waitForSelector('#dormant-update-aim-row', { visible: true });
              assert.match(await page.getText('#inst-aim-source-warning'), new RegExp(`SourceForge changed the file for v${PINNED_AIM_RELEASE.version}`));
              await page.selectOption('#inst-aim-source', 'latest');
              assert.match(await page.getText('#inst-aim-source-warning'), new RegExp(`SourceForge replaced v${PINNED_AIM_RELEASE.version} with a different file`));
              await page.selectOption('#inst-aim-source', 'local');
              await page.waitForSelector('#inst-local-aim-wrap', { visible: true });
              await page.click('#btn-browse-local-aim');
              await page.waitFor(() => document.getElementById('inst-local-aim')?.value === 'C:\\Temp\\AIM-local.zip', {
                message: 'local AIM browse populated path',
              });
              await page.selectOption('#inst-aim-source', 'pinned');
              await page.assertClean();

              // Live HTTP 409 (drifted trust) -> Cancel path (allow expected 409 without wiping diagnostics)
              page.allowHttpStatus('/api/action', 409);
              await page.click('#btn-install');
              await page.waitForSelector('#aim-trust-modal', { visible: true });
              assert.ok(page.networkRequests.some((r) => new URL(r.url).pathname === '/api/action' && r.status === 409), 'Expected HTTP 409 AIM_TRUST_CONFIRM_REQUIRED');
              assert.equal(await page.hasClass('#dock-job-popover', 'is-awaiting'), true);
              assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
              assert.match(await page.getText('#aim-trust-diff-list'), /ramdyn\.exe/);
              assert.match(await page.getText('#aim-trust-diff-list'), /modified/);
              assert.equal(
                await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="trust_current"]')?.closest('.trust-option-card')?.classList.contains('is-discouraged'))),
                true,
                'trust_current option should be discouraged on drifted pinned mismatch',
              );
              assert.equal(await page.evaluate(() => document.querySelector('input[name="aim-trust-option"]:checked')?.value), 'clean_reinstall_latest');
              assert.match(await page.getText('#aim-trust-summary'), /also changed on SourceForge/);
              assert.equal(await page.isVisible('#aim-trust-disks-warning'), true);
              assert.match(await page.getText('#aim-trust-disks-warning'), new RegExp(`${otherDiskLetter}:\\\\`));
              assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), true);

              await page.click('#btn-cancel-aim-trust');
              await page.waitForHidden('#aim-trust-modal');
              await page.waitFor(() => document.getElementById('dock-job-popover')?.classList.contains('is-cancelled'), {
                message: 'dock job popover shows cancelled after AIM trust cancel',
              });
              assert.equal(fx.elevRequests.length, 0);

              await page.click('#btn-dismiss-dock-job');
              await page.waitForHidden('#dock-job-popover');

              // Re-trigger 409 -> arm confirm -> radio switch disarms & hides warnings -> clean_reinstall_latest + force dismount -> retry
              await page.click('#btn-install');
              await page.waitForSelector('#aim-trust-modal', { visible: true });
              await page.click('#btn-confirm-aim-trust');
              await page.waitFor(() => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'), {
                message: 'confirm armed before radio switch',
              });
              await page.click('input[name="aim-trust-option"][value="trust_current"]');
              await page.waitFor(() => !document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'), {
                message: 'switching radio disarms confirm button',
              });
              assert.equal(await page.getText('#btn-confirm-aim-trust-label'), 'Trust Anyway');
              assert.equal(await page.isVisible('#aim-trust-disks-warning'), false);
              assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), false);

              await page.click('input[name="aim-trust-option"][value="clean_reinstall_latest"]');
              assert.equal(await page.isVisible('#aim-trust-disks-warning'), true);
              assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), true);
              await page.setChecked('#aim-trust-force-dismount', true);

              await page.clickTwoClickArm('#btn-confirm-aim-trust');
              await page.waitForHidden('#aim-trust-modal');
              await waitUntil(() => fx.elevRequests.length >= 1, {
                pollMs: 50,
                message: 'elevated request dispatched after clean_reinstall_latest confirm',
              });
              const cleanArgs = fx.elevRequests[0].args || [];
              assert.ok(cleanArgs.some((a) => /^-CleanReinstall(?:=true)?$/i.test(a)), `Expected -CleanReinstall in ${cleanArgs.join(' ')}`);
              assert.ok(cleanArgs.some((a) => /^-ForceDismount(?:=true)?$/i.test(a)), `Expected -ForceDismount in ${cleanArgs.join(' ')}`);
              assert.ok(cleanArgs.some((a) => /^-AllowUnpinnedInstaller(?:=true)?$/i.test(a)), `Expected -AllowUnpinnedInstaller in ${cleanArgs.join(' ')}`);
              await page.assertClean();
            }),
          );
        },
      },
      {
        name: 'AIM trust & pinned-unavailable resolution scenario matrix',
        fn: async () => {
          await withIsolatedFx(DRIFTED_TRUST, [otherMountedDisk], {}, async (_fx, fxBaseUrl) =>
            browser.withPage('crb-browser-ui-aim-scenarios', async (page) => {
              await page.goto(fxBaseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });

              const affected = [{ driveLetter: otherDiskLetter, label: 'OTHER', sizeGB: 2, mounted: true, impactSummary: `${otherDiskLetter}:\\ (2 GB): wiped.` }];
              const scenarioPlans = [
                {
                  name: 'pinned_mismatch_upstream_unchanged',
                  code: 'AIM_TRUST_CONFIRM_REQUIRED',
                  trust: DRIFTED_TRUST,
                  plan: buildTrustResolutionPlan({
                    trust: DRIFTED_TRUST,
                    upstreamCheck: { status: 'pinned_unchanged', pinnedUpstreamChanged: false },
                    aimLatest: { version: '20260501' },
                    affectedDisks: affected,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
                    assert.equal(await page.evaluate(() => document.querySelector('input[name="aim-trust-option"]:checked')?.value), 'clean_reinstall_pinned');
                    assert.equal(
                      await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="trust_current"]')?.closest('.trust-option-card')?.classList.contains('is-discouraged'))),
                      true,
                    );
                  },
                },
                {
                  name: 'pinned_upstream_changed (unrecorded)',
                  code: 'AIM_TRUST_CONFIRM_REQUIRED',
                  trust: UNRECORDED_TRUST,
                  plan: buildTrustResolutionPlan({
                    trust: UNRECORDED_TRUST,
                    upstreamCheck: { status: 'pinned_upstream_changed', pinnedUpstreamChanged: true },
                    aimLatest: { version: '20260501' },
                    affectedDisks: affected,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="clean_reinstall_pinned"]'))), false);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="clean_reinstall_latest"]'))), true);
                  },
                },
                {
                  name: 'pinned_upstream_changed (drifted)',
                  code: 'AIM_TRUST_CONFIRM_REQUIRED',
                  trust: DRIFTED_TRUST,
                  plan: buildTrustResolutionPlan({
                    trust: DRIFTED_TRUST,
                    upstreamCheck: { status: 'pinned_upstream_changed', pinnedUpstreamChanged: true },
                    aimLatest: { version: '20260501' },
                    affectedDisks: affected,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="clean_reinstall_pinned"]'))), false);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="clean_reinstall_latest"]'))), true);
                  },
                },
                {
                  name: 'signature_invalid',
                  code: 'AIM_TRUST_CONFIRM_REQUIRED',
                  trust: { status: 'signature_invalid', installedVersion: PINNED_AIM_RELEASE.version, signatureErrors: ['bad aim_ll.exe'], changedFiles: [] },
                  plan: buildTrustResolutionPlan({
                    trust: { status: 'signature_invalid', installedVersion: PINNED_AIM_RELEASE.version, signatureErrors: ['bad aim_ll.exe'], changedFiles: [] },
                    aimLatest: { version: '20260501' },
                    affectedDisks: affected,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="trust_current"]'))), false);
                  },
                },
                {
                  name: 'pinned_unavailable (fresh install)',
                  code: 'AIM_PINNED_UNAVAILABLE',
                  trust: null,
                  plan: buildPinnedUnavailablePlan({
                    aimLatest: { version: '20260501' },
                    affectedDisks: [],
                    alreadyInstalled: false,
                    actionName: 'install',
                    pinnedVer: PINNED_AIM_RELEASE.version,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.match(await page.getText('#aim-trust-modal-title'), /Verified AIM Toolkit Unavailable/);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="install_latest"]'))), true);
                  },
                },
                {
                  name: 'pinned_unavailable (uninstall)',
                  code: 'AIM_PINNED_UNAVAILABLE',
                  trust: null,
                  plan: buildPinnedUnavailablePlan({
                    aimLatest: { version: '20260501' },
                    affectedDisks: affected,
                    alreadyInstalled: true,
                    actionName: 'uninstall',
                    pinnedVer: PINNED_AIM_RELEASE.version,
                    catalog: CANONICAL_CATALOG,
                  }),
                  assertFn: async () => {
                    assert.match(await page.getText('#aim-trust-modal-title'), /Verified AIM Toolkit Unavailable/);
                    assert.equal(await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="clean_uninstall"]'))), true);
                  },
                },
              ];

              for (const sc of scenarioPlans) {
                await page.evaluate(async (payload) => {
                  const G = window.__CRB_UI__?.crbUi;
                  if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                  G.openAimTrustModal(payload);
                }, { action: 'install', trust: sc.trust, resolutionPlan: sc.plan, code: sc.code });
                await page.waitForSelector('#aim-trust-modal', { visible: true });
                await sc.assertFn();
                await page.click('#btn-cancel-aim-trust');
                await page.waitForHidden('#aim-trust-modal', { message: `closed modal for ${sc.name}` });
              }
              await page.assertClean();
            }),
          );
        },
      },
      {
        name: 'banners, locked builds, settings update/driver guards & orphan vs two-click delete',
        fn: async () => {
          await withIsolatedFx(DRIFTED_TRUST, [otherMountedDisk], {}, async (_fx, fxBaseUrl) =>
            browser.withPage('crb-browser-ui-banners-locks', async (page) => {
              await page.goto(fxBaseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });

              await page.evaluate(async ({ pinnedVer, driveLetter }) => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 100,
                  config: {
                    ...G.ui.snapshot.config,
                    state: 'active',
                    ownershipMode: 'managed',
                    volume: { ...G.ui.snapshot.config.volume, driveLetter, sizeGB: 4 },
                    build: { ...G.ui.snapshot.config.build, lowSpaceWarnPct: 10 },
                  },
                  activeJob: null,
                  otherAimDisksCount: 1,
                  pluginUpdateAdvisory: { available: true, latestTag: 'v3.1.0', currentVersion: '3.0.0', schemaCompatible: true },
                  aclDrift: { drifted: true, driveLetter, issues: ['Users have read access'] },
                  prerequisites: {
                    ...G.ui.snapshot.prerequisites,
                    aimToolkit: {
                      ...G.ui.snapshot.prerequisites.aimToolkit,
                      installed: true,
                      installedVersion: '20260101',
                      pinnedVersion: pinnedVer,
                      updateAvailable: true,
                      updateTargetVersion: '20260501',
                      updateTargetPinned: false,
                    },
                  },
                  scan: {
                    ramRoot: `${driveLetter}:\\`,
                    driveRoot: `${driveLetter}:\\`,
                    mounted: true,
                    writable: true,
                    totalBytes: 4 * 1024 * 1024 * 1024,
                    freeBytes: 256 * 1024 * 1024,
                    usedBytes: 3840 * 1024 * 1024,
                    buildsBytes: 512 * 1024 * 1024,
                    cachesBytes: 256 * 1024 * 1024,
                    pluginsBytes: 0,
                    pioLibdepsBytes: 64 * 1024 * 1024,
                    compilerCacheBytes: 32 * 1024 * 1024,
                    tempBytes: 16 * 1024 * 1024,
                    otherBytes: 0,
                    orphanCount: 1,
                    builds: [
                      { projectKey: 'locked-repo/wt1', name: 'locked-repo', worktreeId: 'wt1', bytes: 256 * 1024 * 1024, locked: true, hasBuildLock: true, isOrphan: false, locks: [{ kind: 'build', pid: 4321 }] },
                      { projectKey: 'orphan-repo/wt2', name: 'orphan-repo', worktreeId: 'wt2', bytes: 128 * 1024 * 1024, locked: false, hasBuildLock: false, isOrphan: true, locks: [] },
                    ],
                    plugins: [],
                    ccacheStats: { hitRate: 80, cacheSizeMB: 64 },
                  },
                });
              }, { pinnedVer: PINNED_AIM_RELEASE.version, driveLetter: testDriveLetter });

              await page.waitForSelector('#view-active', { visible: true });
              await page.waitForSelector('#plugin-update-banner', { visible: true });
              assert.equal(await page.hasClass('#plugin-update-banner', 'is-compatible'), true);
              assert.equal(await page.isVisible('#low-space-warn'), true);
              assert.equal(await page.evaluate(() => Boolean(document.querySelector('#view-active #acl-drift-warn'))), false);
              assert.equal(await page.isVisible('#acl-drift-warn'), false);
              assert.equal(await page.isVisible('#settings-drift-dot'), true);
              assert.equal(await page.getAttr('#btn-settings', 'title'), 'Settings \u2014 RAMDisk permissions need repair');
              assert.equal(await page.isDisabled('#btn-clear-caches'), true);
              assert.equal(await page.isDisabled('#builds-list .item-row[data-project-key="locked-repo/wt1"] button[data-role="delete"]'), true);

              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  pluginUpdateAdvisory: { available: true, latestTag: 'v4.0.0', currentVersion: '3.0.0', schemaCompatible: false },
                });
              });
              assert.equal(await page.hasClass('#plugin-update-banner', 'is-incompatible-schema'), true);
              assert.equal(await page.getAttr('#plugin-update-banner', 'role'), 'alert');

              await page.click('#btn-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              assert.equal(await page.isVisible('#acl-drift-warn'), true);
              assert.equal(await page.isVisible('#btn-repair-acl'), true);
              assert.equal(await page.isDisabled('#btn-repair-acl'), false);
              await page.fill('#set-low-space', '15');
              assert.equal(await page.isDisabled('#btn-repair-acl'), true);
              assert.match(await page.getAttr('#btn-repair-acl', 'title'), /Apply or Reset unsaved settings/i);
              await page.click('#btn-settings-reset');
              await page.waitForHidden('#settings-sticky-footer');
              assert.equal(await page.isDisabled('#btn-repair-acl'), false);
              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  prerequisites: {
                    ...G.ui.snapshot.prerequisites,
                    elevatedExec: { ...G.ui.snapshot.prerequisites.elevatedExec, ready: false, status: 'sidecar_stopped' },
                  },
                });
              });
              assert.equal(await page.isDisabled('#btn-repair-acl'), true);
              assert.match(await page.getAttr('#btn-repair-acl', 'title'), /Elevated Execution is not ready/i);
              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  prerequisites: {
                    ...G.ui.snapshot.prerequisites,
                    elevatedExec: { ...G.ui.snapshot.prerequisites.elevatedExec, ready: true, status: 'ready' },
                  },
                });
              });
              assert.equal(await page.isDisabled('#btn-repair-acl'), false);
              await page.waitForSelector('#settings-aim-update-row', { visible: true });
              await page.waitForSelector('#set-update-unpinned-wrap', { visible: true });
              assert.equal(await page.isDisabled('#btn-settings-update-aim'), true);
              await page.setChecked('#set-update-confirm-unpinned', true);
              assert.equal(await page.isDisabled('#btn-settings-update-aim'), false);
              assert.equal(await page.isDisabled('#chk-uninstall-driver'), true);
              await page.waitForSelector('#uninstall-driver-guard-note', { visible: true });
              assert.match(await page.getText('#uninstall-driver-guard-note'), /1 other AIM virtual disk/);

              await page.click('#btn-settings-update-aim');
              await page.waitForSelector('#rebuild-modal', { visible: true });
              assert.equal(await page.isVisible('#rebuild-lock-blocker'), true);
              assert.equal(await page.isDisabled('#btn-confirm-rebuild'), true);
              await page.click('#btn-cancel-rebuild');
              await page.waitForHidden('#rebuild-modal');
              await page.click('#btn-settings-back');
              await page.waitForSelector('#view-active', { visible: true });

              // Unlock builds, verify active test lock blocks drive-letter move via hasActiveVolumeLock & #rebuild-lock-blocker
              await page.evaluate(async () => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 1,
                  scan: {
                    ...G.ui.snapshot.scan,
                    builds: G.ui.snapshot.scan.builds.map((b) => ({ ...b, locked: false, hasBuildLock: false, locks: [] })),
                    testsBytes: 32 * 1024 * 1024,
                    unlockedTestsBytes: 0,
                    hasUnresolvedTestLocks: false,
                    testLocks: [{ pid: 7788, project: 'esp-remote-serial', userKey: 'adam_1001', runDir: 'esp-run-1', unverified: false }],
                  },
                });
              });
              assert.equal(await page.isVisible('#status-badge'), false);
              await page.click('#btn-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              await page.selectOption('#set-drive', altDriveLetter);
              await page.click('#btn-settings-apply');
              await page.waitForSelector('#rebuild-modal', { visible: true });
              assert.equal(await page.isVisible('#rebuild-lock-blocker'), true);
              assert.match(await page.getText('#rebuild-lock-blocker'), /Blocked:\s*test run 'esp-remote-serial' holds an active lock \(PID 7788\)/);
              assert.equal(await page.isDisabled('#btn-confirm-rebuild'), true);
              await page.click('#btn-cancel-rebuild');
              await page.waitForHidden('#rebuild-modal');
              await page.click('#btn-settings-reset');
              await page.waitForHidden('#settings-sticky-footer');
              await page.click('#btn-settings-back');
              await page.waitForSelector('#view-active', { visible: true });

              // Non-orphan two-click arm (Escape disarm) vs orphan single-click Delete
              const nonOrphanDel = '#builds-list .item-row[data-orphan="false"] button[data-role="delete"]';
              const orphanDel = '#builds-list .item-row[data-orphan="true"] button[data-role="delete"]';
              await page.click(nonOrphanDel);
              await page.waitFor(
                (sel) => document.querySelector(sel)?.classList.contains('armed'),
                { args: [nonOrphanDel], message: 'non-orphan build Delete arms on first click' },
              );
              await page.press('Escape');
              await page.waitFor(
                (sel) => !document.querySelector(sel)?.classList.contains('armed'),
                { args: [nonOrphanDel], message: 'non-orphan build Delete disarms on Escape' },
              );

              page.allowHttpStatus('/api/action', 409);
              const beforeDeleteActions = page.networkRequests.filter((r) => new URL(r.url).pathname === '/api/action').length;
              await page.click(orphanDel);
              await waitUntil(
                () => {
                  const actionReqs = page.networkRequests.filter((r) => new URL(r.url).pathname === '/api/action');
                  return actionReqs.length > beforeDeleteActions && actionReqs.at(-1).status !== null;
                },
                { timeoutMs: 2000, pollMs: 50, message: 'orphan build Delete must fire /api/action immediately without arming' },
              );
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            }),
          );
        },
      },
      {
        name: 'unrecorded AIM trust -> trust_current retry dispatches -RefreshTrustedAimHashes',
        fn: async () => {
          await withIsolatedFx(UNRECORDED_TRUST, [], {}, async (fx2, fx2BaseUrl) =>
            browser.withPage('crb-browser-ui-trust-current', async (page) => {
              page.allowHttpStatus('/api/action', 409);
              await page.goto(fx2BaseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });
              await page.click('#btn-install');
              await page.waitForSelector('#aim-trust-modal', { visible: true });
              await page.click('input[name="aim-trust-option"][value="trust_current"]');
              await page.clickTwoClickArm('#btn-confirm-aim-trust');
              await waitUntil(() => fx2.elevRequests.length >= 1, {
                pollMs: 50,
                message: 'elevated request dispatched after trust_current confirm',
              });
              const refreshArgs = fx2.elevRequests[0].args || [];
              assert.ok(refreshArgs.some((a) => /^-RefreshTrustedAimHashes(?:=true)?$/i.test(a)), `Expected -RefreshTrustedAimHashes in ${refreshArgs.join(' ')}`);
              const digIdx = refreshArgs.indexOf('-ExpectedInstalledDigest');
              assert.ok(digIdx >= 0 && refreshArgs[digIdx + 1] === DIGEST_A, `Expected -ExpectedInstalledDigest ${DIGEST_A}`);
              await page.assertClean();
            }),
          );
        },
      },
      {
        name: 'disabled EE protocol_unsupported gating & directional banner',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub6-ee-proto');
          const runnerStub = path.join(elevDir, 'Invoke-ElevatedRunner.ps1');
          fs.writeFileSync(runnerStub, '# stub runner\n');
          fs.writeFileSync(
            path.join(elevDir, 'runtime.json'),
            JSON.stringify({ port: 45000, token: 'test-tok', pid: process.pid, protocolVersion: 1, version: '1.0.0' }),
          );
          const runnerEnvGuard = createEnvGuard(['ELEVATED_EXEC_RUNNER_PATH']);
          process.env.ELEVATED_EXEC_RUNNER_PATH = runnerStub;

          try {
            await withManager(
            dataDir,
            elevDir,
            {
              probeSystem: async () => adoptProbe,
              detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
            },
            browser,
            'crb-browser-ui-ee-proto',
            async (page, boot) => {
              await page.goto(boot.baseUrl);
              await page.waitForSelector('#view-dormant', { visible: true });
              assert.match(await page.getText('#prereq-elev-row'), /Update Required/);
              assert.equal(await page.isVisible('#prereq-remediation'), true);
              assert.match(await page.getText('#prereq-remediation'), /Zero-UAC adoption works without it/);
              assert.equal(await page.isDisabled('#btn-install'), true);
              assert.equal(await page.isDisabled('#btn-adopt-disk'), false);
              assert.equal(await page.isDisabled('#btn-toggle-create-new'), false);
              assert.equal(await page.isDisabled('#btn-refresh'), false);

              await page.evaluate(async (drv) => {
                const G = window.__CRB_UI__?.crbUi;
                if (!G) throw new Error('window.__CRB_UI__.crbUi not initialized');
                G.applySnapshot({
                  ...G.ui.snapshot,
                  seq: (G.ui.seq || 0) + 10,
                  config: {
                    ...G.ui.snapshot.config,
                    state: 'active',
                    ownershipMode: 'managed',
                    volume: { ...G.ui.snapshot.config.volume, driveLetter: drv, sizeGB: 4 },
                  },
                  scan: {
                    mounted: true,
                    totalBytes: 4e9,
                    usedBytes: 1e6,
                    freeBytes: 3.999e9,
                    buildsBytes: 1e5,
                    cachesBytes: 1e5,
                    compilerCacheBytes: 1e5,
                    pioLibdepsBytes: 0,
                    tempBytes: 0,
                    testsBytes: 0,
                    unlockedTestsBytes: 0,
                    hasUnresolvedTestLocks: false,
                    testLocks: [],
                    pluginsBytes: 0,
                    otherBytes: 0,
                    orphanCount: 0,
                    builds: [],
                    plugins: [],
                    tests: [],
                  },
                });
              }, testDriveLetter);

              await page.waitForSelector('#view-active', { visible: true });
              await page.waitForSelector('#elev-compat-banner', { visible: true });
              assert.equal(await page.isDisabled('#btn-clear-caches'), false);

              await page.click('#btn-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              assert.equal(await page.isDisabled('#btn-uninstall'), true);
              await page.fill('#set-low-space', '15');
              assert.equal(await page.isDisabled('#btn-settings-apply'), false);
              await page.fill('#set-size', '8');
              assert.equal(await page.isDisabled('#btn-settings-apply'), true);
              await page.click('#btn-settings-reset');
              await page.waitForHidden('#settings-sticky-footer');
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            },
          );
          } finally {
            runnerEnvGuard.restore();
          }
        },
      },
      {
        name: 'ACL drift gear dot, Settings repair clears dot & banner, and CIM-only warning',
        fn: async () => {
          const fxAcl = await createIsolatedFixture({ mountSubst: true, driveLetter: testDriveLetter });
          try {
            writeTestConfig(fxAcl.handle.dataDir, { state: 'active', ownershipMode: 'managed' }, testDriveLetter);
            let driftedState = true;
            let emitCimOnly = false;
            fxAcl.setProbeState(() => ({
              ...makeBaseProbe([{
                driveLetter: testDriveLetter,
                mounted: true,
                label: 'RAMBUILD',
                sizeGB: 4,
                dynamic: true,
                blockSizeExp: 17,
                steadyStateAcl: driftedState ? { compliant: false, reasons: ['Missing AD ACE on temp'] } : { compliant: true, reasons: [] },
                bootHook: emitCimOnly
                  ? { compliant: false, cimOnly: true, reasons: ['AIM registry persistence missing'] }
                  : { compliant: true, cimOnly: false, reasons: [] },
              }], { status: 'trusted', installedVersion: PINNED_AIM_RELEASE.version, manifestSha256: DIGEST_A }, PINNED_AIM_RELEASE.version),
              freeDriveLetters: [altDriveLetter],
              recommendedDriveLetter: testDriveLetter,
            }));
            fxAcl.setElevHandler(async () => {
              driftedState = emitCimOnly;
              return {
                httpStatus: 200,
                events: [
                  ...(emitCimOnly ? [{ event: 'stdout', data: { text: '[cached-ram-build] BOOT_HOOK_SKIPPED=CIM_ONLY\n' } }] : []),
                  { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${testDriveLetter}:\n` } },
                  { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
                ],
              };
            });

            const fxAclUrl = `http://127.0.0.1:${fxAcl.handle.webPort}/?token=${encodeURIComponent(fxAcl.uiToken)}`;
            await browser.withPage('crb-browser-ui-repair-acl', async (page) => {
              await page.goto(fxAclUrl);
              await page.waitForSelector('#view-active', { visible: true });
              assert.equal(await page.evaluate(() => Boolean(document.querySelector('#view-active #acl-drift-warn'))), false);
              assert.equal(await page.isVisible('#acl-drift-warn'), false);
              await page.waitForSelector('#settings-drift-dot', { visible: true });
              assert.equal(await page.getAttr('#btn-settings', 'title'), 'Settings \u2014 RAMDisk permissions need repair');

              await page.click('#btn-settings');
              await page.waitForSelector('#view-settings', { visible: true });
              await page.waitForSelector('#acl-drift-warn', { visible: true });
              assert.equal(await page.isVisible('#btn-repair-acl'), true);
              assert.equal(await page.isDisabled('#btn-repair-acl'), false);

              await page.click('#btn-repair-acl');
              await page.waitForHidden('#acl-drift-warn');
              await page.waitForHidden('#settings-drift-dot');
              assert.equal(await page.getAttr('#btn-settings', 'title'), 'Settings');

              // Re-introduce CIM-only drift and verify warning surfaces in dock job log
              emitCimOnly = true;
              driftedState = true;
              await page.click('#btn-refresh');
              await page.waitForSelector('#acl-drift-warn', { visible: true });
              await page.waitForSelector('#settings-drift-dot', { visible: true });

              await page.click('#btn-repair-acl');
              await page.waitForSelector('#dock-job-popover.is-complete', { visible: true });
              assert.match(await page.getText('#dock-job-log-output'), /AIM registry persistence is missing.*Remount or Rebuild/i);
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            });
          } finally {
            await fxAcl.cleanup();
          }
        },
      },
      {
        name: 'Wave 2: Pin/Unpin, Explorer links, Guide button & real Chromium [data-readonly="1"] click during #main-scroll.is-view-locked',
        fn: async () => {
          const openFolderCalls = [];
          const openGuideCalls = [];
          let releaseHold = null;
          const fxW2 = await createIsolatedFixture({
            mountSubst: true,
            driveLetter: testDriveLetter,
            openFolder: async (info) => { openFolderCalls.push(info); },
            openGuideExternal: async (info) => { openGuideCalls.push(info); },
            runPsProjectJunctionHelper: async (mode) => {
              if (mode === 'remove-project-junctions') {
                await new Promise((r) => { releaseHold = r; });
              }
            },
          });
          try {
            const ramRoot = `${testDriveLetter}:\\`;
            const { getCrbUserTestsDir } = await import('../sidecars/manager/config.mjs');
            const userTestsDir = getCrbUserTestsDir(ramRoot);
            const buildDir = path.join(ramRoot, 'builds', 'GuideRepo', 'wt1');
            const holdBuildDir = path.join(ramRoot, 'builds', 'HoldRepo', 'wt2');
            const orphanBuildDir = path.join(ramRoot, 'builds', 'OrphanRepo', 'old');
            const wtRamDir = path.join(ramRoot, 'worktrees', 'GuideRepo', 'wt1');
            const holdSrc = path.join(fxW2.workRoot, 'HoldSrc');
            const guideSrc = path.join(fxW2.workRoot, 'GuideSrc');
            const missingSrc = path.join(fxW2.workRoot, 'MissingOrphanSrc');
            const plugDir = path.join(ramRoot, 'plugins', 'demo-plugin');
            const failRunDir = path.join(userTestsDir, 'FailProj-20261231-010000-aa1122');
            fs.mkdirSync(buildDir, { recursive: true });
            fs.mkdirSync(holdBuildDir, { recursive: true });
            fs.mkdirSync(orphanBuildDir, { recursive: true });
            fs.mkdirSync(wtRamDir, { recursive: true });
            fs.mkdirSync(holdSrc, { recursive: true });
            fs.mkdirSync(guideSrc, { recursive: true });
            fs.mkdirSync(plugDir, { recursive: true });
            fs.mkdirSync(failRunDir, { recursive: true });
            fs.writeFileSync(path.join(wtRamDir, 'sample.c'), Buffer.alloc(16384));
            fs.writeFileSync(path.join(buildDir, 'Manual-Build-Guide.md'), '# Guide\n', 'utf8');
            fs.writeFileSync(path.join(buildDir, '.rambuild-meta.json'), JSON.stringify({ sourcePath: guideSrc, name: 'GuideRepo', worktreeId: 'wt1', stack: 'PlatformIO' }));
            fs.writeFileSync(path.join(holdBuildDir, '.rambuild-meta.json'), JSON.stringify({ sourcePath: holdSrc, name: 'HoldRepo', worktreeId: 'wt2', stack: 'CMake' }));
            fs.writeFileSync(path.join(orphanBuildDir, '.rambuild-meta.json'), JSON.stringify({ sourcePath: missingSrc, name: 'OrphanRepo', worktreeId: 'old', stack: 'Generic' }));
            fs.writeFileSync(path.join(plugDir, 'plugin.log'), 'ok', 'utf8');
            const origFailFinishedAt = new Date(Date.now() - 300_000).toISOString();
            fs.writeFileSync(
              path.join(failRunDir, '.crb-retained.json'),
              JSON.stringify({
                schemaVersion: 1,
                status: 'failed',
                project: 'FailProj',
                exitCode: 4,
                finishedAtUtc: origFailFinishedAt,
                expiresAtUtc: new Date(Date.now() + 300_000).toISOString(),
              })
            );
            fs.writeFileSync(path.join(userTestsDir, 'loose.tmp'), 'x', 'utf8');

            writeTestConfig(fxW2.handle.dataDir, { state: 'active', ownershipMode: 'managed' }, testDriveLetter);
            fxW2.setProbeState(() => ({
              ...makeBaseProbe([{
                driveLetter: testDriveLetter,
                mounted: true,
                label: 'RAMBUILD',
                sizeGB: 4,
                dynamic: true,
                blockSizeExp: 17,
              }], { status: 'trusted', installedVersion: PINNED_AIM_RELEASE.version, manifestSha256: DIGEST_A }, PINNED_AIM_RELEASE.version),
              freeDriveLetters: [altDriveLetter],
              recommendedDriveLetter: testDriveLetter,
            }));

            const fxW2Url = `http://127.0.0.1:${fxW2.handle.webPort}/?token=${encodeURIComponent(fxW2.uiToken)}`;
            await browser.withPage('crb-browser-ui-wave2-readonly-lock', async (page) => {
              await page.goto(fxW2Url);
              await page.waitForSelector('#view-active', { visible: true });
              await page.waitForSelector('#builds-list button[data-role="guide"][data-readonly="1"]', { visible: true });
              await page.waitForSelector('#tests-list button[data-role="pin"]', { visible: true });

              // Worktrees bar & legend visible, non-orphan builds have clickable project-source link while orphan stays plain span
              assert.equal(await page.isVisible('#seg-worktrees'), true, '#seg-worktrees must be visible when worktrees\\ is non-empty');
              assert.match(await page.getText('#usage-legend'), /Worktrees:/);
              assert.equal(
                await page.evaluate(() => Boolean(document.querySelector('#builds-list .item-row[data-project-key="OrphanRepo\\\\old"] [data-role="open-source"]'))),
                false,
                'Orphan build must not render clickable project-source link',
              );
              assert.equal(
                await page.evaluate(() => Boolean(document.querySelector('#builds-list .item-row[data-project-key="OrphanRepo\\\\old"] span.item-sub-path'))),
                true,
                'Orphan build must render plain .item-sub-path span',
              );

              // Loose file in tests-list must render plain span (no data-readonly button), dir renders button[data-readonly="1"]
              const testLinkCount = await page.evaluate(() => document.querySelectorAll('#tests-list button.item-name-link[data-readonly="1"]').length);
              assert.equal(testLinkCount, 1);

              // Before pinning: ~50% through initial 10-minute window
              const initialProgress = await page.evaluate(() => {
                const btn = document.querySelector('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"] button[data-role="pin"]');
                return Number(btn?.style.getPropertyValue('--pin-progress'));
              });
              assert.ok(
                initialProgress > 0.35 && initialProgress < 0.65,
                `Expected initial --pin-progress around 0.5, got ${initialProgress}`,
              );

              // Pin fail-run -> no #dock-job-popover, row badge shows 'Pinned', Delete stays enabled
              await page.click('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"] button[data-role="pin"]');
              await waitUntil(
                async () => {
                  const txt = await page.getText('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"]');
                  return txt.includes('Pinned');
                },
                { timeoutMs: 4000, pollMs: 50, message: 'pin-test-run must show Pinned on row' },
              );
              assert.equal(await page.isVisible('#dock-job-popover'), false);
              assert.equal(
                await page.isDisabled('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"] button[data-role="delete"]'),
                false,
                'Pinned row Delete button must remain enabled',
              );

              // Unpin back to Failed countdown -> restarts 10:00 timer AND resets --pin-progress to ~1.0 while keeping original finishedAt tooltip
              await page.click('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"] button[data-role="pin"]');
              await waitUntil(
                async () => {
                  const txt = await page.getText('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"]');
                  return txt.includes('Failed');
                },
                { timeoutMs: 4000, pollMs: 50, message: 'unpin-test-run must return row to Failed' },
              );
              const unpinnedState = await page.evaluate(() => {
                const row = document.querySelector('#tests-list .item-row[data-run-dir="FailProj-20261231-010000-aa1122"]');
                const btn = row?.querySelector('button[data-role="pin"]');
                const idle = btn?.querySelector('.test-pin-idle-label')?.textContent?.trim() || '';
                const progress = Number(btn?.style.getPropertyValue('--pin-progress'));
                const failedBadge = [...(row?.querySelectorAll('.summary-badge') || [])].find((b) => b.textContent?.trim() === 'Failed');
                return { idle, progress, failedTitle: failedBadge?.title || '' };
              });
              assert.match(unpinnedState.idle, /^(?:10:00|09:5\d)$/, `Expected unpinned countdown ~10:00, got ${unpinnedState.idle}`);
              assert.ok(
                unpinnedState.progress >= 0.98 && unpinnedState.progress <= 1,
                `Unpinned --pin-progress must reset to ~1.0 (not ~0.67), got ${unpinnedState.progress}`,
              );
              assert.ok(
                unpinnedState.failedTitle.includes(origFailFinishedAt),
                `Failed badge tooltip must preserve original finishedAt (${origFailFinishedAt}), got: ${unpinnedState.failedTitle}`,
              );

              // Two-click delete HoldRepo\wt2 so runPsProjectJunctionHelper('remove-project-junctions') holds #main-scroll.is-view-locked while #view-active stays visible
              await page.clickTwoClickArm('#builds-list .item-row[data-project-key="HoldRepo\\\\wt2"] button[data-role="delete"]');
              await waitUntil(
                async () => await page.hasClass('#main-scroll', 'is-view-locked'),
                { timeoutMs: 4000, pollMs: 50, message: '#main-scroll.is-view-locked must activate during delete-build' },
              );
              assert.equal(await page.isDisabled('#builds-list .item-row[data-project-key="GuideRepo\\\\wt1"] button[data-role="delete"]'), true);

              // Real Chromium mouse clicks on [data-readonly="1"] Guide & Explorer-link buttons while #main-scroll.is-view-locked is active!
              const beforeGuideCount = openGuideCalls.length;
              const beforeFolderCount = openFolderCalls.length;
              await page.click('#builds-list .item-row[data-project-key="GuideRepo\\\\wt1"] button[data-role="guide"][data-readonly="1"]');
              await waitUntil(
                () => openGuideCalls.length > beforeGuideCount,
                { timeoutMs: 3000, pollMs: 50, message: 'Real Chromium click on [data-readonly="1"] Guide button must succeed during .is-view-locked' },
              );
              await page.click('#builds-list .item-row[data-project-key="GuideRepo\\\\wt1"] button.item-name-link[data-readonly="1"]');
              await waitUntil(
                () => openFolderCalls.length > beforeFolderCount,
                { timeoutMs: 3000, pollMs: 50, message: 'Real Chromium click on [data-readonly="1"] Explorer link must succeed during .is-view-locked' },
              );
              assert.equal(openGuideCalls.at(-1).projectKey, 'GuideRepo\\wt1');
              assert.equal(openFolderCalls.at(-1).kind, 'build');

              const beforeSrcFolderCount = openFolderCalls.length;
              await page.click('#builds-list .item-row[data-project-key="GuideRepo\\\\wt1"] a.item-sub-link[data-role="open-source"][data-readonly="1"]');
              await waitUntil(
                () => openFolderCalls.length > beforeSrcFolderCount,
                { timeoutMs: 3000, pollMs: 50, message: 'Real Chromium click on [data-readonly="1"] project-source link must succeed during .is-view-locked' },
              );
              assert.equal(openFolderCalls.at(-1).kind, 'project-source');
              assert.equal(openFolderCalls.at(-1).targetDir, path.win32.resolve(guideSrc));
              assert.equal(await page.evaluate(() => window.location.hash), '', 'project-source link click must not mutate URL hash');

              releaseHold?.();
              await waitUntil(
                async () => (await page.hasClass('#main-scroll', 'is-view-locked')) === false,
                { timeoutMs: 5000, pollMs: 50, message: '#main-scroll.is-view-locked must clear after operation completes' },
              );
              await page.assertNoHorizontalOverflow();
              await page.assertClean();
            });
          } finally {
            releaseHold?.();
            await fxW2.cleanup();
          }
        },
      },
      {
        name: 'cold loading view: pending & inline error + Retry at 280px with zero horizontal overflow',
        fn: async () => {
          const { dataDir, elevDir } = makeSubtestDirs('sub-loading-280');
          let probeCalls = 0;
          let failCold = true;
          let unblockAttempt1 = null;
          const attempt1Gate = new Promise((resolve) => {
            unblockAttempt1 = resolve;
          });
          try {
            await withManager(
              dataDir,
              elevDir,
              {
                disableAutoScan: false,
                initialScanRetryDelayMs: 50,
                detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
                probeProvisionerMutex: async () => ({ held: false }),
                probeSystem: async () => {
                  probeCalls += 1;
                  if (probeCalls === 1) {
                    await attempt1Gate;
                  }
                  if (failCold) {
                    throw new Error('Simulated cold probe failure for 280px layout verification');
                  }
                  return adoptProbe;
                },
              },
              browser,
              'crb-browser-ui-loading-280',
              async (page, boot) => {
                await page.setViewport(280, 800);
                await page.goto(boot.baseUrl);
                await page.waitForSelector('#view-loading', { visible: true });
                await page.waitForSelector('#loading-spinner', { visible: true });
                assert.equal(await page.getText('#loading-message'), 'Scanning RAMDisk\u2026');
                assert.equal(await page.isVisible('#loading-error'), false);
                assert.equal(await page.isVisible('#btn-loading-retry'), false);
                assert.equal(await page.isDisabled('#btn-refresh'), true);
                await page.assertNoHorizontalOverflow();

                unblockAttempt1();
                await page.waitForSelector('#btn-loading-retry', { visible: true });
                await page.waitForSelector('#loading-error', { visible: true });
                assert.equal(await page.isVisible('#loading-spinner'), false);
                assert.equal(await page.getText('#loading-message'), 'Initial RAMDisk scan failed.');
                assert.match(await page.getText('#loading-error'), /Simulated cold probe failure/);
                assert.equal(await page.isDisabled('#btn-loading-retry'), false);
                assert.equal(await page.isDisabled('#btn-refresh'), false);
                await page.assertNoHorizontalOverflow();

                failCold = false;
                await page.click('#btn-loading-retry');
                await page.waitForSelector('#view-dormant', { visible: true });
                await page.assertNoHorizontalOverflow();
                await page.assertClean();
              },
            );
          } finally {
            unblockAttempt1?.();
          }
        },
      },
    ], { salt: 'crb-browser-ui' });
  } finally {
    await browser.close();
    fs.rmSync(tempRoot, { recursive: true, force: true });
    envGuard.restore();
  }
    },
  },
], { salt: 'crb-browser-ui-top' });
