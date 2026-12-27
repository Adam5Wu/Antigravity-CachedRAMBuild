import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import {
  launchBrowser,
  resolveChromiumExecutable,
  runWithFailureArtifacts,
  shouldFailOnMissingBrowser,
} from '../shared/test/headlessBrowser.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import {
  buildPinnedUnavailablePlan,
  buildTrustResolutionPlan,
} from '../sidecars/manager/actions/trustPreflight.mjs';
import {
  getDefaultTrustedRelease,
  normalizeCatalog,
} from '../sidecars/manager/provisionerCatalog.mjs';
import { buildStoredZip, createIsolatedFixture } from './lib/sidecarFixture.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..');
const CANONICAL_CATALOG = normalizeCatalog(
  JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8')),
);
const PINNED_AIM_RELEASE = getDefaultTrustedRelease(CANONICAL_CATALOG);

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

function createSavedEnv() {
  const keys = [
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
    'CACHED_RAM_BUILD_DATA_DIR',
  ];
  const saved = Object.fromEntries(keys.map((k) => [k, process.env[k]]));
  return {
    restore() {
      for (const [k, v] of Object.entries(saved)) {
        if (v === undefined) delete process.env[k];
        else process.env[k] = v;
      }
    },
  };
}

function makeFakeDriveFixture(tempRoot) {
  const fakeDrive = path.join(tempRoot, 'ram');
  const buildsDir = path.join(fakeDrive, 'builds', 'demo-repo', 'wt1');
  const cacheDir = path.join(fakeDrive, 'cache');
  const pluginsDir = path.join(fakeDrive, 'plugins', 'serial-monitor');
  const tempDir = path.join(fakeDrive, 'temp');
  fs.mkdirSync(buildsDir, { recursive: true });
  fs.mkdirSync(cacheDir, { recursive: true });
  fs.mkdirSync(pluginsDir, { recursive: true });
  fs.mkdirSync(tempDir, { recursive: true });
  fs.writeFileSync(path.join(buildsDir, 'artifact.bin'), 'x'.repeat(2048));
  fs.writeFileSync(path.join(cacheDir, 'entry.o'), 'y'.repeat(1024));
  fs.writeFileSync(path.join(pluginsDir, 'stream.log'), 'z'.repeat(512));
  return fakeDrive;
}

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

test('BrowserUi: full Cached RAM Build side-pane workflows in Headless Chromium', async (t) => {
  const browserExe = resolveChromiumExecutable();
  if (!browserExe) {
    if (shouldFailOnMissingBrowser()) {
      assert.fail('No Chromium/Chrome/Edge executable available in CI.');
    }
    t.skip('No local Chromium/Chrome/Edge executable available.');
    return;
  }

  const savedEnv = createSavedEnv();
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-browser-ui-'));
  const dataDir = path.join(tempRoot, 'crb-data');
  const elevDir = path.join(tempRoot, 'elev-data');
  fs.mkdirSync(dataDir, { recursive: true });
  fs.mkdirSync(elevDir, { recursive: true });
  process.env.CACHED_RAM_BUILD_DATA_DIR = dataDir;

  // Pick a real drive letter (not used by filesystem; we test Dormant -> Adopt UI with injected probe + config seeding)
  const fakeLetter = 'Q';
  let probeState = {
    aimToolkit: {
      installed: true,
      version: '2026.01',
      rebootPending: false,
      trust: { status: 'trusted', installedVersion: '2026.01', manifestSha256: 'ab'.repeat(32) },
    },
    aimDisks: [
      {
        driveLetter: fakeLetter,
        mounted: true,
        label: 'RAMBUILD',
        sizeGB: 4,
        dynamic: true,
        blockSizeExp: 17,
        fileSystem: 'NTFS',
        registrySource: 'prefixed',
        totalBytes: 4 * 1024 * 1024 * 1024,
        freeBytes: 3 * 1024 * 1024 * 1024,
      },
    ],
    defenderAvailable: true,
    freeDriveLetters: ['R', 'S', 'T'],
    recommendedDriveLetter: 'R',
    recommendedSizeGB: 4,
    maxStaticSizeGB: 8,
    totalVisibleMemoryGB: 16,
  };

  let browser;
  let page;
  let activeMgr = null;

  try {
    browser = await launchBrowser({ executablePath: browserExe, viewport: { width: 420, height: 800 } });
    page = await browser.newPage();

    // --- Phase A: Dormant + Adopt Card + Create New Form + Theme + POST-only Auth ---
    const bootA = await createAndBootManager({
      dataDir,
      elevatedDataDir: elevDir,
      probeSystem: async () => probeState,
      detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
    });
    activeMgr = bootA.mgr;

    await runWithFailureArtifacts(page, 'crb-browser-ui-dormant', async () => {
      await page.goto(bootA.baseUrl);
      await page.waitForSelector('#view-dormant', { visible: true });
      await page.waitForSelector('#adopt-card', { visible: true });
      await page.assertNoHorizontalOverflow();

      // Theme sync dark/light
      await page.dispatchHostMessage({
        type: 'theme-change',
        payload: { cssVariables: { '--background': '#1e1e1e', '--foreground': '#e6e6e6' } },
      });
      await page.waitFor(() => document.documentElement.dataset.theme === 'dark', { message: 'dark theme sync' });
      await page.dispatchHostMessage({
        type: 'theme-change',
        payload: { cssVariables: { '--background': '#f7f7f8', '--foreground': '#222222' } },
      });
      await page.waitFor(() => document.documentElement.dataset.theme === 'light', { message: 'light theme sync' });

      // POST-only tokenized /api/*
      const apiReqs = page.networkRequests.filter((r) => new URL(r.url).pathname.startsWith('/api/'));
      assert.ok(apiReqs.length >= 1, 'Expected initial /api/state request');
      assert.ok(apiReqs.every((r) => r.method === 'POST'), 'All /api/* requests must be POST');
      assert.ok(
        apiReqs.every((r) => {
          const hdrs = Object.fromEntries(
            Object.entries(r.requestHeaders || {}).map(([k, v]) => [k.toLowerCase(), v]),
          );
          return hdrs['x-sidecar-token'] === bootA.token;
        }),
        'All /api/* requests must carry X-Sidecar-Token',
      );

      // Toggle Create New form and exercise form conditional callouts
      await page.click('#btn-toggle-create-new');
      await page.waitForSelector('#install-form-card', { visible: true });
      await page.setChecked('#inst-ccache', false);
      await page.waitForSelector('#ccache-tradeoff-callout', { visible: true });
      await page.setChecked('#inst-ccache', true);
      await page.setChecked('#inst-dynamic', false);
      await page.waitForSelector('#inst-static-cap-note', { visible: true });
      await page.setChecked('#inst-dynamic', true);

      // Expand Advanced -> switch AIM Toolkit Source to local
      await page.click('.advanced-details summary');
      await page.selectOption('#inst-aim-source', 'local');
      await page.waitForSelector('#inst-local-aim-wrap', { visible: true });
      await page.waitForSelector('#inst-aim-source-warning', { visible: true });
      await page.selectOption('#inst-aim-source', 'pinned');
      await page.assertNoHorizontalOverflow();
      await page.assertClean();
    });

    await page.goto('about:blank');
    page.resetDiagnostics();
    await activeMgr.close();
    activeMgr = null;

    // --- Phase B: Active Dashboard (adopted), Settings dirty tracking, Reset & Apply, Rebuild Modal, Maintenance ---
    // Pick an unused drive letter (never touch live R:\)
    const testDriveLetter = 'Z';
    const fakeDriveRoot = makeFakeDriveFixture(tempRoot);
    fs.writeFileSync(
      path.join(dataDir, 'config.json'),
      JSON.stringify(
        {
          schemaVersion: 1,
          state: 'unmounted',
          ownershipMode: 'managed',
          pendingJob: null,
          pendingPostRebootMount: null,
          volume: {
            driveLetter: testDriveLetter,
            sizeGB: 4,
            dynamic: true,
            blockSizeExp: 17,
            fileSystem: 'NTFS',
            label: 'RAMBUILD',
            defenderExclusion: true,
            aimVersion: '2026.01',
          },
          build: {
            rootSubfolder: '',
            ccacheEnabled: true,
            ccacheMaxSizeMB: 2048,
            ccachePath: '',
            vmWarmupEnabled: true,
            vmWarmupTriggerMB: 1024,
            vmWarmupTargetMB: 2048,
            lowSpaceWarnMB: 1024,
            generateManualReadme: true,
            extraDefaultBuildDirs: [],
          },
        },
        null,
        2,
      ),
      'utf8',
    );
    assert.ok(fs.existsSync(fakeDriveRoot));

    // Unmounted (Managed) view when drive R: is not mounted
    probeState = { ...probeState, aimDisks: [] };
    const bootB = await createAndBootManager({
      dataDir,
      elevatedDataDir: elevDir,
      probeSystem: async () => probeState,
      detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
      probeMigration: async () => ({
        inRamEligible: false,
        onDiskAvailable: true,
        recommendedMode: 'on-disk',
        warnings: ['Requires migration'],
      }),
    });
    activeMgr = bootB.mgr;

    await runWithFailureArtifacts(page, 'crb-browser-ui-unmounted-settings', async () => {
      await page.goto(bootB.baseUrl);
      await page.waitForSelector('#view-unmounted', { visible: true });
      await page.waitForSelector('#unmounted-managed-actions', { visible: true });
      await page.assertNoHorizontalOverflow();

      // Open Settings from Unmounted view
      await page.click('#btn-unmounted-settings');
      await page.waitForSelector('#view-settings', { visible: true });

      // Dirty tracking: edit low space + disable warmup -> sticky footer + Modified pills
      await page.fill('#set-low-space', '512');
      await page.setChecked('#set-warmup-enabled', false);
      await page.waitForSelector('#settings-dirty-count', { visible: true });
      assert.match(await page.getText('#settings-dirty-count'), /2 changed/);
      await page.waitForSelector('#settings-sticky-footer', { visible: true });
      assert.equal(await page.hasClass('.field-row[data-field="build.lowSpaceWarnMB"]', 'is-dirty'), true);

      // Reset clears dirty state cleanly
      await page.click('#btn-settings-reset');
      await page.waitFor(
        () => document.getElementById('settings-sticky-footer')?.classList.contains('hidden'),
        { message: 'sticky footer hides after Reset' },
      );
      assert.equal(await page.getValue('#set-low-space'), '1024');

      // Re-edit soft setting and Apply -> persists and shows dock job popover
      await page.fill('#set-low-space', '768');
      await page.click('#btn-settings-apply');
      await page.waitFor(
        () => document.getElementById('settings-sticky-footer')?.classList.contains('hidden'),
        { message: 'sticky footer hides after Apply' },
      );

      // Test geometry change opens Rebuild Confirmation modal in #floating-dock
      await page.fill('#set-size', '6');
      await page.click('#btn-settings-apply');
      await page.waitForSelector('#rebuild-modal', { visible: true });
      assert.equal(await page.isVisible('#floating-dock'), true);
      await page.click('#btn-cancel-rebuild');
      await page.waitFor(
        () => document.getElementById('rebuild-modal')?.classList.contains('hidden'),
        { message: 'rebuild modal closed on Cancel' },
      );
      await page.click('#btn-settings-reset');
      await page.waitFor(
        () => document.getElementById('settings-sticky-footer')?.classList.contains('hidden'),
        { message: 'sticky footer hidden before maintenance check' },
      );

      await page.assertNoHorizontalOverflow();
      await page.assertClean();
    });

    await page.goto('about:blank');
    page.resetDiagnostics();
    await activeMgr.close();
    activeMgr = null;

    // --- Phase C: Reboot Required view ---
    const cfgReboot = JSON.parse(fs.readFileSync(path.join(dataDir, 'config.json'), 'utf8'));
    cfgReboot.state = 'reboot_required';
    cfgReboot.pendingPostRebootMount = {
      driveLetter: testDriveLetter,
      previousDriveLetter: null,
      sizeGB: 4,
      dynamic: true,
      blockSizeExp: 17,
      label: 'RAMBUILD',
      defenderExclusion: true,
      createdAt: new Date().toISOString(),
    };
    fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify(cfgReboot, null, 2), 'utf8');

    const bootC = await createAndBootManager({
      dataDir,
      elevatedDataDir: elevDir,
      probeSystem: async () => ({ ...probeState, aimToolkit: { ...probeState.aimToolkit, rebootPending: false } }),
      detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
    });
    activeMgr = bootC.mgr;

    await runWithFailureArtifacts(page, 'crb-browser-ui-reboot', async () => {
      await page.goto(bootC.baseUrl);
      await page.waitForSelector('#view-reboot', { visible: true });
      await page.waitForSelector('#btn-finish-post-reboot-mount', { visible: true });
      await page.assertNoHorizontalOverflow();
      await page.assertClean();
    });

    await page.goto('about:blank');
    page.resetDiagnostics();
    await activeMgr.close();
    activeMgr = null;

    // --- Phase D: Active Dashboard + Dock Job Popover hover pause & dismiss + AIM Trust Modal via UI state check ---
    // Drive the real page's active/dock/trust views cleanly against the live sidecar snapshot
    const cfgActive = JSON.parse(fs.readFileSync(path.join(dataDir, 'config.json'), 'utf8'));
    cfgActive.state = 'unmounted';
    cfgActive.ownershipMode = 'adopted';
    cfgActive.pendingPostRebootMount = null;
    fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify(cfgActive, null, 2), 'utf8');

    const bootD = await createAndBootManager({
      dataDir,
      elevatedDataDir: elevDir,
      probeSystem: async () => probeState,
      detectCcacheInfo: async () => ({ installed: true, path: 'C:\\tools\\ccache.exe', version: '4.10', source: 'scoop' }),
    });
    activeMgr = bootD.mgr;

    await runWithFailureArtifacts(page, 'crb-browser-ui-active-dock', async () => {
      await page.goto(bootD.baseUrl);
      await page.waitForSelector('#view-unmounted', { visible: true });
      await page.waitForSelector('#unmounted-adopted-actions', { visible: true });

      // Apply a realistic active snapshot through the real client UI pipeline (globalThis.__crbUi.applySnapshot)
      await page.evaluate(() => {
        const G = globalThis.__crbUi;
        G.applySnapshot({
          seq: (G.ui.seq || 0) + 10,
          config: {
            ...G.ui.snapshot.config,
            state: 'active',
            ownershipMode: 'adopted',
          },
          activeJob: null,
          prerequisites: G.ui.snapshot.prerequisites,
          detectedAimDisks: [],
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
            pioLibdepsBytes: 64 * 1024 * 1024,
            compilerCacheBytes: 32 * 1024 * 1024,
            tempBytes: 16 * 1024 * 1024,
            otherBytes: 128 * 1024 * 1024,
            aclDrift: true,
            aclDriftDetail: 'R:\\temp allows non-owner read',
            orphanCount: 1,
            builds: [
              { projectKey: 'demo-repo/wt1', label: 'demo-repo/wt1', sizeBytes: 512 * 1024 * 1024, active: true, locked: false, liveWorktree: true },
            ],
            plugins: [
              { name: 'serial-monitor', sizeBytes: 128 * 1024 * 1024, locked: false },
            ],
            ccacheStats: { hits: 10, misses: 2, sizeBytes: 64 * 1024 * 1024, maxBytes: 2048 * 1024 * 1024 },
          },
        });
      });

      await page.waitForSelector('#view-active', { visible: true });
      assert.equal(await page.isVisible('#plugins-section'), true);
      assert.equal(await page.isVisible('#btn-prune-orphans'), true);
      assert.equal(await page.getText('#builds-count-badge'), '1');
      assert.equal(await page.getText('#plugins-count-badge'), '1');
      await page.assertNoHorizontalOverflow();

      // Open Settings in Adopted mode -> verify lock banner + Maintenance Two-Click Arm Clear Deps
      await page.click('#btn-settings');
      await page.waitForSelector('#view-settings', { visible: true });
      await page.waitForSelector('#adopted-lock-banner', { visible: true });
      await page.click('#btn-clear-pooled-deps');
      await page.waitFor(
        () => document.getElementById('btn-clear-pooled-deps')?.classList.contains('armed'),
        { message: 'clear pooled deps button armed' },
      );
      await page.press('Escape');
      await page.waitFor(
        () => !document.getElementById('btn-clear-pooled-deps')?.classList.contains('armed'),
        { message: 'clear pooled deps disarmed on Escape' },
      );
      await page.click('#btn-settings-back');
      await page.waitForSelector('#view-active', { visible: true });

      // Two-Click Arm Clear Caches (arm + Escape cancel)
      await page.click('#btn-clear-caches');
      await page.waitFor(
        () => document.getElementById('btn-clear-caches')?.classList.contains('armed'),
        { message: 'clear caches button armed' },
      );
      await page.press('Escape');
      await page.waitFor(
        () => !document.getElementById('btn-clear-caches')?.classList.contains('armed'),
        { message: 'clear caches disarmed' },
      );

      // AIM Trust Modal: radio option selection + Two-Click Arm confirm button
      await page.evaluate(() => {
        globalThis.__crbUi.openAimTrustModal({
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
      await page.waitFor(
        () => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'),
        { message: 'AIM trust confirm button armed' },
      );
      await page.click('#btn-cancel-aim-trust');
      await page.waitFor(
        () => document.getElementById('aim-trust-modal')?.classList.contains('hidden'),
        { message: 'AIM trust modal closed' },
      );

      // Dock job popover hover pauses auto-close, dismiss closes it
      await page.evaluate(() => {
        globalThis.__crbUi.showCompactSuccessNotice({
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
      await page.waitFor(
        () => document.getElementById('dock-job-popover')?.classList.contains('hidden'),
        { message: 'dock job popover dismissed' },
      );

      await page.assertClean();
    });

    // --- Phase E: AIM Trust 409 Round-Trip, Scenarios, Upstream Mismatch, Update Gates, Banners & Locks ---
    await page.goto('about:blank');
    page.resetDiagnostics();
    await activeMgr.close();
    activeMgr = null;
    delete process.env.CACHED_RAM_BUILD_DATA_DIR;

    const digestA = 'A'.repeat(64);
    const digestB = 'B'.repeat(64);
    const sfBestUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const latestZipUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
    const latestZipBuf = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest') }]);
    const latestZipSha = crypto.createHash('sha256').update(latestZipBuf).digest('hex');

    const driftedTrust = {
      status: 'drifted',
      installedVersion: PINNED_AIM_RELEASE.version,
      recordedVersion: PINNED_AIM_RELEASE.version,
      recordedAtUtc: '2026-12-16T00:00:00Z',
      trustSource: 'pinned-install',
      manifestSha256: digestA,
      recordedManifestSha256: digestB,
      signatureErrors: [],
      changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
    };
    const unrecordedTrust = {
      status: 'unrecorded',
      installedVersion: PINNED_AIM_RELEASE.version,
      recordedVersion: null,
      recordedAtUtc: null,
      trustSource: null,
      manifestSha256: digestA,
      recordedManifestSha256: null,
      signatureErrors: [],
      changedFiles: [],
    };
    const mountedOtherDisk = {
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

    const fx = await createIsolatedFixture({
      mountSubst: false,
      driveLetter: 'Z',
      browseAimInstaller: async () => ({ cancelled: false, path: 'C:\\Temp\\AIM-local.zip' }),
    });
    try {
      fx.setFetchImpl(async (url) => {
        if (url === sfBestUrl) {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              release: {
                filename: '/20260501/AIMtk.zip',
                sha256sum: latestZipSha,
                bytes: latestZipBuf.length,
                url: latestZipUrl,
              },
            }),
          };
        }
        if (url === latestZipUrl) {
          return { ok: true, status: 200, arrayBuffer: async () => latestZipBuf };
        }
        return { ok: false, status: 404 };
      });
      fx.setProbeState({
        aimToolkit: {
          installed: true,
          version: PINNED_AIM_RELEASE.version,
          rebootPending: false,
          trust: driftedTrust,
        },
        aimDisks: [mountedOtherDisk],
        defenderAvailable: true,
        freeDriveLetters: ['Z', 'S'],
        recommendedDriveLetter: 'Z',
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
        totalVisibleMemoryGB: 16,
      });

      const fxBaseUrl = `http://127.0.0.1:${fx.handle.webPort}/?token=${encodeURIComponent(fx.uiToken)}`;
      await runWithFailureArtifacts(page, 'crb-browser-ui-aim-cases', async () => {
        await page.goto(fxBaseUrl);
        await page.waitForSelector('#view-dormant', { visible: true });

        // High 3: Dormant upstream-replaced (pinnedUpstreamMismatch), unverified latest, update row & local browse
        await page.click('#btn-toggle-create-new');
        await page.waitForSelector('#install-form-card', { visible: true });
        await page.click('.advanced-details summary');
        await page.evaluate((pinnedVer) => {
          const G = globalThis.__crbUi;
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
        assert.match(
          await page.getText('#inst-aim-source-warning'),
          new RegExp(`SourceForge changed the file for v${PINNED_AIM_RELEASE.version}`),
        );
        await page.selectOption('#inst-aim-source', 'latest');
        assert.match(
          await page.getText('#inst-aim-source-warning'),
          new RegExp(`SourceForge replaced v${PINNED_AIM_RELEASE.version} with a different file`),
        );
        await page.selectOption('#inst-aim-source', 'local');
        await page.waitForSelector('#inst-local-aim-wrap', { visible: true });
        await page.click('#btn-browse-local-aim');
        await page.waitFor(
          () => document.getElementById('inst-local-aim')?.value === 'C:\\Temp\\AIM-local.zip',
          { message: 'local AIM browse populated path' },
        );
        await page.selectOption('#inst-aim-source', 'pinned');
        await page.assertClean();

        // High 1a: Live HTTP 409 (drifted trust) -> awaiting popover -> Cancel path
        await page.click('#btn-install');
        await page.waitForSelector('#aim-trust-modal', { visible: true });
        assert.ok(
          page.networkRequests.some((r) => new URL(r.url).pathname === '/api/action' && r.status === 409),
          'Expected HTTP 409 AIM_TRUST_CONFIRM_REQUIRED',
        );
        page.resetDiagnostics();
        assert.equal(await page.hasClass('#dock-job-popover', 'is-awaiting'), true);
        assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
        assert.match(await page.getText('#aim-trust-diff-list'), /ramdyn\.exe/);
        assert.match(await page.getText('#aim-trust-diff-list'), /modified/);
        assert.equal(
          await page.evaluate(() => {
            const r = document.querySelector('input[name="aim-trust-option"][value="trust_current"]');
            return Boolean(r?.closest('.trust-option-card')?.classList.contains('is-discouraged'));
          }),
          true,
          'trust_current option should be discouraged on drifted pinned mismatch',
        );
        assert.equal(
          await page.evaluate(
            () => document.querySelector('input[name="aim-trust-option"]:checked')?.value,
          ),
          'clean_reinstall_latest',
        );
        assert.match(await page.getText('#aim-trust-summary'), /also changed on SourceForge/);
        assert.equal(await page.isVisible('#aim-trust-disks-warning'), true);
        assert.match(await page.getText('#aim-trust-disks-warning'), /Q:\\/);
        assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), true);

        await page.click('#btn-cancel-aim-trust');
        await page.waitFor(
          () => document.getElementById('aim-trust-modal')?.classList.contains('hidden'),
          { message: 'AIM trust modal closed on Cancel' },
        );
        await page.waitFor(
          () => document.getElementById('dock-job-popover')?.classList.contains('is-cancelled'),
          { message: 'dock job popover shows cancelled after AIM trust cancel' },
        );
        assert.equal(fx.elevRequests.length, 0);

        // Dismiss the "Operation cancelled." dock popover so #btn-install is unobstructed
        await page.click('#btn-dismiss-dock-job');
        await page.waitFor(
          () => document.getElementById('dock-job-popover')?.classList.contains('hidden'),
          { message: 'cancelled dock popover dismissed' },
        );

        // High 1b: Re-trigger 409 -> arm confirm -> switch radio disarms & hides warnings -> clean_reinstall_latest + force dismount -> retry
        await page.click('#btn-install');
        await page.waitForSelector('#aim-trust-modal', { visible: true });
        page.resetDiagnostics();

        await page.click('#btn-confirm-aim-trust');
        await page.waitFor(
          () => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'),
          { message: 'confirm armed before radio switch' },
        );
        await page.click('input[name="aim-trust-option"][value="trust_current"]');
        await page.waitFor(
          () => !document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'),
          { message: 'switching radio disarms confirm button' },
        );
        assert.equal(await page.getText('#btn-confirm-aim-trust-label'), 'Trust Anyway');
        assert.equal(await page.isVisible('#aim-trust-disks-warning'), false);
        assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), false);

        await page.click('input[name="aim-trust-option"][value="clean_reinstall_latest"]');
        assert.equal(await page.isVisible('#aim-trust-disks-warning'), true);
        assert.equal(await page.isVisible('#aim-trust-force-dismount-wrap'), true);
        await page.setChecked('#aim-trust-force-dismount', true);

        await page.click('#btn-confirm-aim-trust');
        await page.waitFor(
          () => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'),
          { message: 'clean_reinstall_latest confirm armed' },
        );
        await sleep(300); // pass 250ms TwoClickArmController guard
        await page.click('#btn-confirm-aim-trust');
        await page.waitFor(
          () => document.getElementById('aim-trust-modal')?.classList.contains('hidden'),
          { message: 'modal closed on clean_reinstall_latest confirm' },
        );
        for (let i = 0; i < 160 && fx.elevRequests.length < 1; i += 1) {
          await sleep(50);
        }
        assert.ok(fx.elevRequests.length >= 1, 'elevated request dispatched after clean_reinstall_latest confirm');
        const cleanArgs = fx.elevRequests[0].args || [];
        assert.ok(cleanArgs.some((a) => /^-CleanReinstall(?:=true)?$/i.test(a)), `Expected -CleanReinstall in ${cleanArgs.join(' ')}`);
        assert.ok(cleanArgs.some((a) => /^-ForceDismount(?:=true)?$/i.test(a)), `Expected -ForceDismount in ${cleanArgs.join(' ')}`);
        assert.ok(cleanArgs.some((a) => /^-AllowUnpinnedInstaller(?:=true)?$/i.test(a)), `Expected -AllowUnpinnedInstaller in ${cleanArgs.join(' ')}`);
        await page.assertClean();

        // High 2: Remaining trustPreflight.mjs scenarios using real plan builders
        const affected = [{ driveLetter: 'Q', label: 'OTHER', sizeGB: 2, mounted: true, impactSummary: 'Q:\\ (2 GB): wiped.' }];
        const scenarioPlans = [
          {
            name: 'pinned_mismatch_upstream_unchanged',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: driftedTrust,
            plan: buildTrustResolutionPlan({
              trust: driftedTrust,
              upstreamCheck: { status: 'pinned_unchanged', pinnedUpstreamChanged: false },
              aimLatest: { version: '20260501' },
              affectedDisks: affected,
              catalog: CANONICAL_CATALOG,
            }),
            assertFn: async () => {
              assert.equal(await page.hasClass('#aim-trust-summary', 'error'), true);
              assert.equal(
                await page.evaluate(() => document.querySelector('input[name="aim-trust-option"]:checked')?.value),
                'clean_reinstall_pinned',
              );
              assert.equal(
                await page.evaluate(() => Boolean(document.querySelector('input[name="aim-trust-option"][value="trust_current"]')?.closest('.trust-option-card')?.classList.contains('is-discouraged'))),
                true,
              );
            },
          },
          {
            name: 'pinned_upstream_changed (unrecorded)',
            code: 'AIM_TRUST_CONFIRM_REQUIRED',
            trust: unrecordedTrust,
            plan: buildTrustResolutionPlan({
              trust: unrecordedTrust,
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
            trust: driftedTrust,
            plan: buildTrustResolutionPlan({
              trust: driftedTrust,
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
          await page.evaluate((payload) => {
            globalThis.__crbUi.openAimTrustModal(payload);
          }, { action: 'install', trust: sc.trust, resolutionPlan: sc.plan, code: sc.code });
          await page.waitForSelector('#aim-trust-modal', { visible: true });
          await sc.assertFn();
          await page.click('#btn-cancel-aim-trust');
          await page.waitFor(
            () => document.getElementById('aim-trust-modal')?.classList.contains('hidden'),
            { message: `closed modal for ${sc.name}` },
          );
        }

        // High 4 & Medium 1 & Medium 2: Active Managed banners, unpinned update gate, uninstall guard, locks & delete semantics
        await page.evaluate((pinnedVer) => {
          const G = globalThis.__crbUi;
          G.applySnapshot({
            ...G.ui.snapshot,
            seq: (G.ui.seq || 0) + 100,
            config: {
              ...G.ui.snapshot.config,
              state: 'active',
              ownershipMode: 'managed',
              volume: { ...G.ui.snapshot.config.volume, driveLetter: 'Z', sizeGB: 4 },
              build: { ...G.ui.snapshot.config.build, lowSpaceWarnMB: 1024 },
            },
            activeJob: null,
            otherAimDisksCount: 1,
            pluginUpdateAdvisory: {
              available: true,
              latestTag: 'v3.1.0',
              currentVersion: '3.0.0',
              schemaCompatible: true,
            },
            aclDrift: {
              drifted: true,
              driveLetter: 'Z',
              issues: ['Users have read access'],
            },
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
              ramRoot: 'Z:\\',
              driveRoot: 'Z:\\',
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
                {
                  projectKey: 'locked-repo/wt1',
                  name: 'locked-repo',
                  worktreeId: 'wt1',
                  bytes: 256 * 1024 * 1024,
                  locked: true,
                  hasBuildLock: true,
                  isOrphan: false,
                  locks: [{ kind: 'build', pid: 4321 }],
                },
                {
                  projectKey: 'orphan-repo/wt2',
                  name: 'orphan-repo',
                  worktreeId: 'wt2',
                  bytes: 128 * 1024 * 1024,
                  locked: false,
                  hasBuildLock: false,
                  isOrphan: true,
                  locks: [],
                },
              ],
              plugins: [],
              ccacheStats: { hitRate: 80, cacheSizeMB: 64 },
            },
          });
        }, PINNED_AIM_RELEASE.version);

        await page.waitForSelector('#view-active', { visible: true });
        await page.waitForSelector('#plugin-update-banner', { visible: true });
        assert.equal(await page.hasClass('#plugin-update-banner', 'is-compatible'), true);
        assert.equal(await page.isVisible('#low-space-warn'), true);
        assert.equal(await page.isVisible('#acl-drift-warn'), true);
        assert.equal(await page.evaluate(() => document.getElementById('btn-clear-caches')?.disabled), true);
        assert.equal(
          await page.evaluate(() => document.querySelectorAll('#builds-list .item-row button')[0]?.disabled),
          true,
        );

        // Incompatible catalog schema banner
        await page.evaluate(() => {
          const G = globalThis.__crbUi;
          G.applySnapshot({
            ...G.ui.snapshot,
            seq: (G.ui.seq || 0) + 1,
            pluginUpdateAdvisory: {
              available: true,
              latestTag: 'v4.0.0',
              currentVersion: '3.0.0',
              schemaCompatible: false,
            },
          });
        });
        assert.equal(await page.hasClass('#plugin-update-banner', 'is-incompatible-schema'), true);
        assert.equal(
          await page.evaluate(() => document.getElementById('plugin-update-banner')?.getAttribute('role')),
          'alert',
        );

        // Settings: unpinned update checkbox gate + driver uninstall guard + rebuild lock blocker
        await page.click('#btn-settings');
        await page.waitForSelector('#view-settings', { visible: true });
        await page.waitForSelector('#settings-aim-update-row', { visible: true });
        await page.waitForSelector('#set-update-unpinned-wrap', { visible: true });
        assert.equal(await page.evaluate(() => document.getElementById('btn-settings-update-aim')?.disabled), true);
        await page.setChecked('#set-update-confirm-unpinned', true);
        assert.equal(await page.evaluate(() => document.getElementById('btn-settings-update-aim')?.disabled), false);
        assert.equal(await page.evaluate(() => document.getElementById('chk-uninstall-driver')?.disabled), true);
        await page.waitForSelector('#uninstall-driver-guard-note', { visible: true });
        assert.match(await page.getText('#uninstall-driver-guard-note'), /1 other AIM virtual disk/);

        await page.click('#btn-settings-update-aim');
        await page.waitForSelector('#rebuild-modal', { visible: true });
        assert.equal(await page.isVisible('#rebuild-lock-blocker'), true);
        assert.equal(await page.evaluate(() => document.getElementById('btn-confirm-rebuild')?.disabled), true);
        await page.click('#btn-cancel-rebuild');
        await page.waitFor(
          () => document.getElementById('rebuild-modal')?.classList.contains('hidden'),
          { message: 'rebuild modal closed on Cancel' },
        );
        await page.click('#btn-settings-back');
        await page.waitForSelector('#view-active', { visible: true });

        // Unlocked active builds: non-orphan two-click arm vs orphan single-click delete
        await page.evaluate(() => {
          const G = globalThis.__crbUi;
          G.applySnapshot({
            ...G.ui.snapshot,
            seq: (G.ui.seq || 0) + 1,
            scan: {
              ...G.ui.snapshot.scan,
              builds: G.ui.snapshot.scan.builds.map((b) => ({
                ...b,
                locked: false,
                hasBuildLock: false,
                locks: [],
              })),
            },
          });
        });
        await page.click('#builds-list .item-row:nth-child(1) button');
        await page.waitFor(
          () => document.querySelector('#builds-list .item-row:nth-child(1) button')?.classList.contains('armed'),
          { message: 'non-orphan build Delete arms on first click' },
        );
        await page.press('Escape');
        await page.waitFor(
          () => !document.querySelector('#builds-list .item-row:nth-child(1) button')?.classList.contains('armed'),
          { message: 'non-orphan build Delete disarms on Escape' },
        );
        const beforeDeleteActions = page.networkRequests.filter((r) => new URL(r.url).pathname === '/api/action').length;
        await page.click('#builds-list .item-row:nth-child(2) button');
        let firedDelete = false;
        for (let i = 0; i < 40; i += 1) {
          const afterCount = page.networkRequests.filter((r) => new URL(r.url).pathname === '/api/action').length;
          if (afterCount > beforeDeleteActions) {
            firedDelete = true;
            break;
          }
          await sleep(50);
        }
        assert.equal(firedDelete, true, 'orphan build Delete must fire /api/action immediately without arming');
        page.resetDiagnostics();
        await page.assertNoHorizontalOverflow();
      });
    } finally {
      await page.goto('about:blank');
      page.resetDiagnostics();
      await fx.cleanup();
    }

    // High 1c: Separate fresh fixture for unrecorded trust -> trust_current -> -RefreshTrustedAimHashes + -ExpectedInstalledDigest
    const fx2 = await createIsolatedFixture({ mountSubst: false, driveLetter: 'Z' });
    try {
      fx2.setProbeState({
        aimToolkit: {
          installed: true,
          version: PINNED_AIM_RELEASE.version,
          rebootPending: false,
          trust: unrecordedTrust,
        },
        aimDisks: [],
        defenderAvailable: true,
        freeDriveLetters: ['Z'],
        recommendedDriveLetter: 'Z',
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
        totalVisibleMemoryGB: 16,
      });
      await runWithFailureArtifacts(page, 'crb-browser-ui-trust-current', async () => {
        await page.goto(`http://127.0.0.1:${fx2.handle.webPort}/?token=${encodeURIComponent(fx2.uiToken)}`);
        await page.waitForSelector('#view-dormant', { visible: true });
        await page.click('#btn-install');
        await page.waitForSelector('#aim-trust-modal', { visible: true });
        page.resetDiagnostics();
        await page.click('input[name="aim-trust-option"][value="trust_current"]');
        await page.click('#btn-confirm-aim-trust');
        await page.waitFor(
          () => document.getElementById('btn-confirm-aim-trust')?.classList.contains('armed'),
          { message: 'trust_current confirm armed' },
        );
        await sleep(300);
        await page.click('#btn-confirm-aim-trust');
        for (let i = 0; i < 160 && fx2.elevRequests.length < 1; i += 1) {
          await sleep(50);
        }
        assert.ok(fx2.elevRequests.length >= 1, 'elevated request dispatched after trust_current confirm');
        const refreshArgs = fx2.elevRequests[0].args || [];
        assert.ok(refreshArgs.some((a) => /^-RefreshTrustedAimHashes(?:=true)?$/i.test(a)), `Expected -RefreshTrustedAimHashes in ${refreshArgs.join(' ')}`);
        const digIdx = refreshArgs.indexOf('-ExpectedInstalledDigest');
        assert.ok(digIdx >= 0 && refreshArgs[digIdx + 1] === digestA, `Expected -ExpectedInstalledDigest ${digestA}`);
        await page.assertClean();
      });
    } finally {
      await page.goto('about:blank');
      page.resetDiagnostics();
      await fx2.cleanup();
    }
  } finally {
    if (activeMgr) await activeMgr.close();
    if (page) await page.close();
    if (browser) await browser.close();
    fs.rmSync(tempRoot, { recursive: true, force: true });
    savedEnv.restore();
  }
});
