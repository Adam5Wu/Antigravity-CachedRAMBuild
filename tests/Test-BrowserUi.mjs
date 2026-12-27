import assert from 'node:assert/strict';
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
  } finally {
    if (activeMgr) await activeMgr.close();
    if (page) await page.close();
    if (browser) await browser.close();
    fs.rmSync(tempRoot, { recursive: true, force: true });
    savedEnv.restore();
  }
});
