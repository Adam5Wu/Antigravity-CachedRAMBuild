import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  createEnvGuard,
  launchBrowser,
  resolveChromiumExecutable,
  shouldFailOnMissingBrowser,
} from '../../shared/test/headlessBrowser.mjs';
import {
  assertValidPngBuffer,
  capturePanelThemes,
  composeSideBySidePng,
  parseScreenshotArgs,
} from '../../shared/test/screenshotHarness.mjs';
import { readSidecarVersion } from '../../shared/js/sidecarBootstrap.mjs';
import { startManager } from '../../sidecars/manager/main.mjs';

const REPO_ROOT = path.resolve(import.meta.dirname, '..', '..');
const MOCK_DATA_PATH = path.join(import.meta.dirname, 'mock-data.json');
const EXPECTED_PANEL_VERSION = readSidecarVersion(path.join(REPO_ROOT, 'sidecars', 'manager'));
assert.match(EXPECTED_PANEL_VERSION, /^v\d+\.\d+\.\d+/);

async function main() {
  const args = parseScreenshotArgs(process.argv.slice(2));
  const browserExe = resolveChromiumExecutable();
  if (!browserExe) {
    if (shouldFailOnMissingBrowser()) {
      throw new Error('No Chromium/Chrome/Edge executable available in CI.');
    }
    console.log('[SKIP] No Chromium/Chrome/Edge executable found.');
    return;
  }

  const mockData = JSON.parse(fs.readFileSync(MOCK_DATA_PATH, 'utf8'));
  const themes = args.theme === 'both' ? ['dark', 'light'] : [args.theme];
  const outDir = args.outDir ? path.resolve(args.outDir) : path.join(REPO_ROOT, 'assets');

  const envGuard = createEnvGuard([
    'ELEVATED_EXEC_RUNNER_PATH',
    'CACHED_RAM_BUILD_DATA_DIR',
    'ANTIGRAVITY_LS_ADDRESS',
    'ANTIGRAVITY_CSRF_TOKEN',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
    'ANTIGRAVITY_APP_DATA_DIR',
    'ANTIGRAVITY_EXECUTABLE_DATA_DIR',
  ]);

  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-screenshots-'));
  const dataDir = path.join(tempRoot, 'data');
  const elevatedDataDir = path.join(tempRoot, 'elevated-data');
  const runnerStub = path.join(tempRoot, 'Invoke-ElevatedRunner.ps1');
  const uiToken = 'crb-screenshot-tok';

  let mgr = null;
  let browser = null;

  try {
    fs.mkdirSync(dataDir, { recursive: true });
    fs.mkdirSync(elevatedDataDir, { recursive: true });
    fs.writeFileSync(
      path.join(dataDir, 'config.json'),
      JSON.stringify(mockData.config, null, 2) + '\n',
      'utf8',
    );
    fs.writeFileSync(
      path.join(elevatedDataDir, 'runtime.json'),
      JSON.stringify({
        port: 49999,
        token: 'mock',
        pid: process.pid,
        protocolVersion: 2,
        version: '2.0.0',
      }) + '\n',
      'utf8',
    );
    fs.writeFileSync(runnerStub, '# stub runner for screenshot harness\n', 'utf8');

    process.env.ELEVATED_EXEC_RUNNER_PATH = runnerStub;
    process.env.CACHED_RAM_BUILD_DATA_DIR = dataDir;
    process.env.ANTIGRAVITY_LS_ADDRESS = '127.0.0.1:1';
    process.env.ANTIGRAVITY_CSRF_TOKEN = 'crb-screenshot-csrf';
    process.env.ANTIGRAVITY_SIDECAR_WEB_PORT = '0';
    process.env.ANTIGRAVITY_SIDECAR_UI_TOKEN = uiToken;

    mgr = await startManager({
      dataDir,
      elevatedDataDir,
      webPort: 0,
      uiToken,
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      disableTestExpirySweep: true,
      disableAdvisoryFetch: true,
      skipExplorerRefresh: true,
      fetchImpl: async () => ({
        ok: false,
        status: 404,
        json: async () => ({}),
        arrayBuffer: async () => new ArrayBuffer(0),
      }),
      probeSystem: async () => structuredClone(mockData.systemProbe),
      detectCcacheInfo: async () => structuredClone(mockData.ccacheInfo),
      scanRamDisk: async () => ({
        scan: structuredClone(mockData.scan),
        config: structuredClone(mockData.config),
      }),
      getCcacheStats: async () => structuredClone(mockData.scan.ccacheStats),
      probeProvisionerMutex: async () => ({ held: false }),
    });

    const baseUrl = `http://127.0.0.1:${mgr.webPort}/`;
    browser = await launchBrowser({
      executablePath: browserExe,
      viewport: { width: 440, height: 720 },
    });

    const FROZEN_NOW_MS = Date.parse('2026-12-30T10:16:00.000Z');
    const dashboardShots = await capturePanelThemes({
      browser,
      url: baseUrl,
      token: uiToken,
      width: 440,
      minHeight: 720,
      deviceScaleFactor: args.scale,
      fullPage: true,
      scrollContainerSelector: '#main-scroll',
      checkOnly: true,
      artifactName: 'crb-dashboard',
      themes,
      beforeGoto: async (page) => {
        await page.addInitScript(`(() => {
          const fixedNow = ${FROZEN_NOW_MS};
          Date.now = () => fixedNow;
        })();`);
      },
      setupPage: async (page) => {
        await page.waitForSelector('#view-active:not(.hidden)', { visible: true });
      },
      assertDom: async (page, theme) => {
        const info = await page.evaluate(() => {
          const panelVersion = document.getElementById('panel-version')?.textContent?.trim() || '';
          const buildsRows = document.querySelectorAll('#builds-list .item-row').length;
          const guideButtons = document.querySelectorAll('#builds-list [data-role="guide"]').length;
          const sourceLinks = document.querySelectorAll('#builds-list a.item-sub-link[data-role="open-source"][data-readonly="1"]').length;
          const worktreesSegVisible = !document.getElementById('seg-worktrees')?.classList.contains('hidden');
          const testsRows = document.querySelectorAll('#tests-list .item-row').length;
          const pluginsRows = document.querySelectorAll('#plugins-list .item-row').length;
          const elevHidden = Boolean(document.getElementById('elev-compat-banner')?.classList.contains('hidden'));
          const updateHidden = Boolean(document.getElementById('plugin-update-banner')?.classList.contains('hidden'));
          const aclWarnHidden = Boolean(document.getElementById('acl-drift-warn')?.classList.contains('hidden'));
          const legendText = document.getElementById('usage-legend')?.textContent || '';
          const buildsText = document.getElementById('builds-list')?.textContent || '';
          const countdownText =
            document.querySelector('#tests-list [data-role="pin"].is-countdown .test-pin-idle-label')?.textContent?.trim() || '';
          const pinnedBtnText =
            document.querySelector('#tests-list [data-role="pin"].is-pinned .test-pin-idle-label')?.textContent?.trim() || '';
          const statusBadgeHidden = Boolean(document.getElementById('status-badge')?.classList.contains('hidden'));
          const ownerBadgeHidden = Boolean(document.getElementById('ownership-badge')?.classList.contains('hidden'));
          const volumeIdentityText = document.getElementById('volume-identity-badge')?.textContent?.trim() || '';
          const overflow = document.documentElement.scrollWidth > window.innerWidth;
          return {
            panelVersion,
            buildsRows,
            guideButtons,
            sourceLinks,
            worktreesSegVisible,
            testsRows,
            pluginsRows,
            elevHidden,
            updateHidden,
            aclWarnHidden,
            legendText,
            buildsText,
            countdownText,
            pinnedBtnText,
            statusBadgeHidden,
            ownerBadgeHidden,
            volumeIdentityText,
            overflow,
          };
        });
        assert.equal(info.panelVersion, EXPECTED_PANEL_VERSION, `${theme}: unexpected #panel-version`);
        assert.equal(info.buildsRows, 4, `${theme}: expected 4 build rows`);
        assert.equal(info.guideButtons, 3, `${theme}: expected 3 Guide buttons on showcase builds`);
        assert.equal(info.sourceLinks, 3, `${theme}: expected 3 clickable project-source links on non-orphan showcase builds`);
        assert.equal(info.worktreesSegVisible, true, `${theme}: #seg-worktrees must be visible`);
        assert.equal(info.testsRows, 3, `${theme}: expected 3 test rows`);
        assert.equal(info.pluginsRows, 1, `${theme}: expected 1 plugin row`);
        assert.equal(info.elevHidden, true, `${theme}: #elev-compat-banner must be hidden`);
        assert.equal(info.updateHidden, true, `${theme}: #plugin-update-banner must be hidden`);
        assert.equal(info.aclWarnHidden, true, `${theme}: #acl-drift-warn must be hidden`);
        assert.ok(info.legendText.includes('Cached Builds'), `${theme}: legend missing Cached Builds`);
        assert.ok(info.legendText.includes('Worktrees'), `${theme}: legend missing Worktrees`);
        assert.ok(info.legendText.includes('Test Runs'), `${theme}: legend missing Test Runs`);
        assert.equal(info.countdownText, '05:42', `${theme}: expected deterministic 05:42 countdown`);
        assert.equal(info.pinnedBtnText, 'Pinned', `${theme}: expected Pinned button state`);
        assert.equal(info.statusBadgeHidden, true, `${theme}: #status-badge must be hidden on active dashboard`);
        assert.equal(info.ownerBadgeHidden, true, `${theme}: #ownership-badge must be hidden on active dashboard`);
        assert.equal(info.volumeIdentityText, 'Managed (R:\\)', `${theme}: expected volume identity badge`);
        for (const proj of ['firmware-app', 'sensor-lib', 'rust-cli', 'old-demo']) {
          assert.ok(info.buildsText.includes(proj), `${theme}: missing expected build ${proj}`);
        }
        assert.equal(info.overflow, false, `${theme}: dashboard horizontal overflow detected`);
      },
    });

    const settingsShots = await capturePanelThemes({
      browser,
      url: baseUrl,
      token: uiToken,
      width: 440,
      minHeight: 720,
      deviceScaleFactor: args.scale,
      fullPage: true,
      scrollContainerSelector: '#main-scroll',
      checkOnly: true,
      artifactName: 'crb-settings',
      themes,
      setupPage: async (page) => {
        await page.waitForSelector('#view-active:not(.hidden)', { visible: true });
        await page.click('#btn-settings');
        await page.waitForSelector('#view-settings:not(.hidden)', { visible: true });
      },
      assertDom: async (page, theme) => {
        const info = await page.evaluate(() => {
          const panelVersion = document.getElementById('panel-version')?.textContent?.trim() || '';
          const settingsVisible = !document.getElementById('view-settings')?.classList.contains('hidden');
          const lowSpaceLabel = document.querySelector('label[for="set-low-space"]')?.textContent || '';
          const warmupMinLabel = document.querySelector('label[for="set-warmup-min"]')?.textContent || '';
          const warmupMinVal = document.getElementById('set-warmup-min')?.value ?? '';
          const warmupTargetVal = document.getElementById('set-warmup-target')?.value ?? '';
          const aclWarnHidden = Boolean(document.getElementById('acl-drift-warn')?.classList.contains('hidden'));
          const elevHidden = Boolean(document.getElementById('elev-compat-banner')?.classList.contains('hidden'));
          const manualReadmeRemoved = document.getElementById('set-manual-readme') === null;
          const settingsOwnerText = document.getElementById('settings-ownership-badge')?.textContent?.trim() || '';
          const settingsOwnerHidden = Boolean(document.getElementById('settings-ownership-badge')?.classList.contains('hidden'));
          const overflow = document.documentElement.scrollWidth > window.innerWidth;
          return {
            panelVersion,
            settingsVisible,
            lowSpaceLabel,
            warmupMinLabel,
            warmupMinVal,
            warmupTargetVal,
            aclWarnHidden,
            elevHidden,
            manualReadmeRemoved,
            settingsOwnerText,
            settingsOwnerHidden,
            overflow,
          };
        });
        assert.equal(info.panelVersion, EXPECTED_PANEL_VERSION, `${theme}: unexpected #panel-version`);
        assert.equal(info.settingsVisible, true, `${theme}: settings view not visible`);
        assert.ok(info.lowSpaceLabel.includes('Min Free Headroom'), `${theme}: missing Min Free Headroom label`);
        assert.ok(info.warmupMinLabel.includes('Minimum (MB)'), `${theme}: missing Minimum (MB) label`);
        assert.equal(info.warmupMinVal, '512', `${theme}: unexpected #set-warmup-min value`);
        assert.equal(info.warmupTargetVal, '2048', `${theme}: unexpected #set-warmup-target value`);
        assert.equal(info.aclWarnHidden, true, `${theme}: #acl-drift-warn must be hidden`);
        assert.equal(info.elevHidden, true, `${theme}: #elev-compat-banner must be hidden`);
        assert.equal(info.manualReadmeRemoved, true, `${theme}: #set-manual-readme must be removed`);
        assert.equal(info.settingsOwnerHidden, false, `${theme}: #settings-ownership-badge must be visible in settings`);
        assert.equal(info.settingsOwnerText, 'Managed', `${theme}: expected Managed parity badge in settings`);
        assert.equal(info.overflow, false, `${theme}: settings horizontal overflow detected`);
      },
    });

    for (const theme of themes) {
      const leftBuf = theme === 'dark' ? dashboardShots.darkBuffer : dashboardShots.lightBuffer;
      const rightBuf = theme === 'dark' ? settingsShots.darkBuffer : settingsShots.lightBuffer;
      const outPath = path.join(outDir, `panel-${theme}.png`);
      const composed = await composeSideBySidePng({
        browser,
        leftPngBuffer: leftBuf,
        rightPngBuffer: rightBuf,
        gapPx: 24,
        padPx: 20,
        backgroundColor: theme === 'dark' ? '#18181b' : '#f4f5f7',
        outPath,
        checkOnly: args.checkOnly,
        artifactName: `crb-compose-${theme}`,
      });
      const dims = assertValidPngBuffer(composed, `panel-${theme}.png`);
      console.log(
        `[PASS] ${args.checkOnly ? 'Verified' : 'Wrote'} panel-${theme}.png (${dims.width}x${dims.height}px)`,
      );
    }
  } finally {
    await browser?.close().catch(() => {});
    await mgr?.close().catch(() => {});
    envGuard.restore();
    try {
      fs.rmSync(tempRoot, { recursive: true, force: true });
    } catch {}
  }
}

main().catch((err) => {
  console.error('[FAIL] capture-screenshots:', err?.stack || err?.message || err);
  process.exit(1);
});
