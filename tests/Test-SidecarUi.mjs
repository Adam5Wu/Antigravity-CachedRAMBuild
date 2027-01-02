import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import vm from 'node:vm';
import {
  REPO_ROOT,
  createIsolatedFixture,
  createAppJsHarness,
  parseHtmlDom,
} from './lib/sidecarFixture.mjs';
import { startManager } from '../sidecars/manager/main.mjs';
import { createConfigStore, getCrbUserTestsDir, getCurrentCrbUserKey } from '../sidecars/manager/config.mjs';
import { createScanner } from '../sidecars/manager/scanner.mjs';
import { computeJobLogLines } from '../sidecars/manager/ui/dock.js';
import { readSidecarVersion } from '../shared/js/sidecarBootstrap.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

const MANAGER_UI_SCRIPTS = [
  'ui/state.js',
  'ui/dock.js',
  'ui/modals.js',
  'ui/settings.js',
  'ui/render.js',
  'ui/events.js',
];
const EXPECTED_PANEL_VERSION = readSidecarVersion(path.join(REPO_ROOT, 'sidecars', 'manager'));
assert.match(EXPECTED_PANEL_VERSION, /^v\d+\.\d+\.\d+/);

registerOrderedTests(test, [
  {
    name: '5. Web UI DOM, unpinned controls, stale snap.seq drop, SSR hydration & fast cached /api/state',
    fn: async () => {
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
  for (const rel of MANAGER_UI_SCRIPTS) {
    const uiSrc = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', rel), 'utf8');
    assert.equal(/\b(showDockError|clearDockError|showToast)\b|dock-error-popover|toast-banner/.test(uiSrc), false, `Retired dock-error-popover / toast-banner references must be removed from ${rel}`);
  }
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
  assert.equal(dom.getById('btn-confirm-aim-trust').classes.has('agy-confirm-btn'), true, '#btn-confirm-aim-trust must use two-click .agy-confirm-btn');
  assert.equal(dom.getById('btn-confirm-aim-trust-label').classes.has('agy-confirm-label'), true, '#btn-confirm-aim-trust-label must use .agy-confirm-label');
  assert.equal(indexHtml.includes('<summary>Advanced</summary>'), true, 'Advanced details summary must not repeat AIM Toolkit Source');
  assert.equal(indexHtml.includes('Advanced (AIM Toolkit Source)'), false, 'Legacy redundant Advanced summary must be removed');
  assert.equal(dom.getById('aim-trust-modal-title').innerHtml().trim(), 'Verify AIM Toolkit');
  assert.equal(dom.getById('aim-trust-diff-heading').innerHtml().trim(), 'Changed Files');
  assert.equal(dom.getById('rebuild-modal').innerHtml().includes('aim_ll.exe -D'), false, '#rebuild-modal must not mention aim_ll.exe -D');
  assert.equal(dom.getById('aim-trust-modal').innerHtml().includes('aim_ll.exe -D'), false, '#aim-trust-modal must not mention aim_ll.exe -D');
  assert.equal(dom.getById('inst-local-aim').isDescendantOf(dom.getById('install-form-card')), true, '#inst-local-aim must stay inside Dormant #install-form-card');
  assert.equal(dom.getById('inst-local-aim').isDescendantOf(dom.getById('view-settings')), false, '#inst-local-aim must not be inside Settings');
  const checkFields = dom.findAll((n) => n.classes.has('field-row') && n.classes.has('check-field'));
  assert.equal(checkFields.length, 4);
  for (const cf of checkFields) {
    assert.equal(cf.innerHtml().includes('mod-pill'), false, `Checkbox field must not contain .mod-pill: ${cf.innerHtml()}`);
  }

  assert.equal(dom.getById('set-warmup-min')?.attrs?.min, '256');
  assert.equal(dom.getById('set-warmup-min')?.attrs?.max, '65536');
  assert.equal(dom.getById('set-warmup-target')?.attrs?.min, '256');
  assert.equal(dom.getById('set-warmup-target')?.attrs?.max, '65536');
  assert.equal(dom.getById('set-warmup-trigger'), null, 'Legacy #set-warmup-trigger must be replaced by #set-warmup-min');

  // 5b. app.js VM checks: dirty form, stale snap.seq drop, group-box toggle, rebuild modal & low-space warn
  const h = await createAppJsHarness();
  await h.getEl('btn-settings').dispatch('click');
  assert.equal(h.getEl('set-ccache-max').value, '2048');
  assert.equal(h.getEl('set-warmup-min').value, '512');
  assert.equal(h.getEl('set-warmup-target').value, '2048');

  h.getEl('set-warmup-enabled').checked = false;
  await h.getEl('set-warmup-enabled').dispatch('change');
  assert.equal(h.getEl('set-warmup-min').disabled, true);
  assert.equal(h.getEl('set-warmup-target').disabled, true);
  h.getEl('set-warmup-enabled').checked = true;
  await h.getEl('set-warmup-enabled').dispatch('change');
  assert.equal(h.getEl('set-warmup-min').disabled, false);
  h.getEl('set-warmup-min').value = '3072';
  await h.getEl('set-warmup-min').dispatch('input');
  assert.equal(h.fieldRows.get('build.vmWarmupMinMB').classList.contains('is-dirty'), true);
  await h.getEl('btn-settings-apply').dispatch('click');
  assert.equal(h.postedActions.at(-1).build.vmWarmupMinMB, 2048, 'collectSettingsPayload must clamp vmWarmupMinMB <= vmWarmupTargetMB');
  await h.getEl('btn-settings-reset').dispatch('click');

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

  // Dormant + lowSpaceWarnPct + blank numeric field check
  const hDorm = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 5 },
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
    config: { ...hDorm.getSnap().config, state: 'active', volume: { ...hDorm.getSnap().config.volume, driveLetter: 'R' }, build: { ...hDorm.getSnap().config.build, lowSpaceWarnPct: 10 } },
    scan: { mounted: true, totalBytes: 4e9, usedBytes: 3.7e9, freeBytes: 300e6, builds: [], plugins: [] },
  });
  assert.equal(hDorm.getEl('low-space-warn').classList.contains('hidden'), false);
  assert.match(hDorm.getEl('low-space-warn').textContent, /7\.5% free.*threshold 10%/);

  await hDorm.pushStream({
    ...hDorm.getSnap(),
    seq: 3,
    scan: { mounted: true, totalBytes: 4e9, usedBytes: 3e9, freeBytes: 1e9, builds: [], plugins: [] },
  });
  assert.equal(hDorm.getEl('low-space-warn').classList.contains('hidden'), true);

  await hDorm.pushStream({
    ...hDorm.getSnap(),
    seq: 4,
    scan: { mounted: true, totalBytes: 0, usedBytes: 0, freeBytes: 0, builds: [], plugins: [] },
  });
  assert.equal(hDorm.getEl('low-space-warn').classList.contains('hidden'), true, 'totalBytes=0 must keep #low-space-warn hidden');

  await hDorm.getEl('btn-settings').dispatch('click');
  hDorm.getEl('set-ccache-max').value = '';
  await hDorm.getEl('set-ccache-max').dispatch('input');
  await hDorm.getEl('btn-settings-apply').dispatch('click');
  assert.equal(hDorm.postedActions.at(-1).build.ccacheMaxSizeMB, '', 'Blank numeric field must send empty string, not 0');

  // 5c. Live sidecar SSR #crb-initial-state, #panel-version, Cache-Control: no-store, classic /app.js?v= bundle, 404 on raw /ui/*.js & /shared/ui/*.js routes, & fast /api/state { cached: true }
  const fxFast = await createIsolatedFixture({ mountSubst: false, driveLetter: 'Q', backgroundRefreshCooldownMs: 0 });
  try {
    const sWarm = await fxFast.apiPost('/api/state');
    const seqBefore = sWarm.json.seq;
    const pageResp = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/`, {
      headers: { 'x-sidecar-token': fxFast.uiToken },
    });
    assert.equal(pageResp.status, 200, 'GET / must return HTTP 200');
    assert.equal(pageResp.headers.get('cache-control'), 'no-store', 'GET / must set Cache-Control: no-store');
    const pageHtml = await pageResp.text();
    assert.equal(pageHtml.includes('<!--SIDECAR_VERSION-->'), false, 'GET / must replace <!--SIDECAR_VERSION--> placeholder');
    const ssrDom = parseHtmlDom(pageHtml);
    assert.equal(ssrDom.getById('panel-version')?.innerHtml().trim(), EXPECTED_PANEL_VERSION, 'GET / must inject manifest version into #panel-version');
    const ssrNode = ssrDom.getById('crb-initial-state');
    assert.ok(ssrNode, 'GET / must inject #crb-initial-state');
    assert.equal(JSON.parse(ssrNode.innerHtml()).config.state, 'dormant');

    assert.match(pageHtml, /<script\b[^>]*\bsrc="\/app\.js\?v=[^"'>\s]+"/i, 'GET / must stamp ?v= cache-buster on /app.js');
    assert.equal(/\btype=["']?module\b/i.test(pageHtml), false, 'GET / must not emit type="module"');
    const cssResp = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/styles.css`, {
      headers: { 'x-sidecar-token': fxFast.uiToken },
    });
    assert.equal(cssResp.status, 200, 'GET /styles.css must return HTTP 200');
    assert.equal(cssResp.headers.get('cache-control'), 'no-store', 'GET /styles.css must set Cache-Control: no-store');
    const appResp = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/app.js`, {
      headers: { 'x-sidecar-token': fxFast.uiToken },
    });
    assert.equal(appResp.status, 200, 'GET /app.js must return HTTP 200');
    assert.equal(appResp.headers.get('cache-control'), 'no-store', 'GET /app.js must set Cache-Control: no-store');
    const appBody = await appResp.text();
    assert.doesNotThrow(() => new vm.Script(appBody), 'GET /app.js must compile as classic JS via vm.Script');

    for (const scriptRel of MANAGER_UI_SCRIPTS) {
      const scriptResp = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/${scriptRel}`, {
        headers: { 'x-sidecar-token': fxFast.uiToken },
      });
      assert.equal(scriptResp.status, 404, `GET /${scriptRel} must return HTTP 404`);
    }
    for (const sharedFile of ['twoClickArm.js', 'sidecarClient.js', 'themeSync.js']) {
      const sharedResp = await fetch(`http://127.0.0.1:${fxFast.handle.webPort}/shared/ui/${sharedFile}`, {
        headers: { 'x-sidecar-token': fxFast.uiToken },
      });
      assert.equal(sharedResp.status, 404, `GET /shared/ui/${sharedFile} must return HTTP 404`);
    }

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
    },
  },

  {
    name: '7. UI harness: #inst-aim-source, conditional Update AIM & unified #aim-trust-modal (radio options, disks warning, force dismount, reactive 409)',
    fn: async () => {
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
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
  assert.equal(
    hDorm.getEl('aim-trust-disks-warning').children.some((c) => /Data migration is not offered for AIM Toolkit driver clean re-installs/i.test(c.textContent) && /not survive the reboot/i.test(c.textContent)),
    true,
    'clean_reinstall option must warn plainly that data migration is not offered and contents will not survive the reboot'
  );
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
  await hDorm.advanceTimers(270);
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
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
  await hSet.advanceTimers(270);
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
  await hSet.advanceTimers(270);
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
  await hSet.advanceTimers(270);
  await hSet.getEl('btn-confirm-aim-trust').dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  assert.equal(hSet.postedActions.at(-1).aimSource, 'latest');
  assert.equal(hSet.postedActions.at(-1).allowUnpinnedInstaller, true);
    },
  },

  {
    name: '8. Progress log UX: unnumbered messages, append-only auto-scroll log, no snap-back & hover-reset auto-close bar',
    fn: async () => {
  // 8a. Zero numeric index prefixes in progress messages across backend & frontend
  const progressSources = [
    ...MANAGER_UI_SCRIPTS.map((rel) => `sidecars/manager/${rel}`),
    'sidecars/manager/elevatedClient.mjs',
    'sidecars/manager/installer.mjs',
    'sidecars/manager/locks.mjs',
    'sidecars/manager/actions/index.mjs',
    'sidecars/manager/actions/helpers.mjs',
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
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
  assert.equal(logEl.textContent, 'Initiating RAMDisk installation…');
  assert.equal(logEl.scrollTop, logEl.scrollHeight);

  // Server sends accumulated logs after client initialMessage (must preserve both without duplicating)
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
    'Initiating RAMDisk installation…',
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
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
    },
  },

  {
    name: '9. Item 1 & Item 4 UI harness: 409 awaiting/cancel/retry continuity, failJobProgress, compact notices, Escape precedence & cleanup delayed progress',
    fn: async () => {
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
  const h1 = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
    'Initiating RAMDisk installation…',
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
  await h1.advanceTimers(270);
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
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
    'Initiating RAMDisk installation…',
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
  const hAct = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
    hAct.env.window.sidecar.fetch = async (p, opts = {}) => {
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
      targetBtn = hAct.getEl('builds-list').children[0].querySelector('[data-role="delete"]');
    } else if (opName === 'delete-plugin-data') {
      targetBtn = hAct.getEl('plugins-list').children[0].querySelector('[data-role="delete"]');
    } else if (opName === 'clear-caches') {
      targetBtn = hAct.getEl('btn-clear-caches');
    } else {
      targetBtn = hAct.getEl('btn-prune-orphans');
    }
    if (opName !== 'prune-orphans') {
      await targetBtn.dispatch('click');
      await hAct.advanceTimers(270);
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
    },
  },

  {
    name: '10. R1 UI harness: single-click delete for orphaned builds vs two-click confirmation for non-orphan builds',
    fn: async () => {
  const h = await createAppJsHarness({
    fakeTimers: true,
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
  const orphanDelBtn = rows[0].querySelector('[data-role="delete"]');

  // Single click on orphan build triggers delete-build immediately without .agy-confirm-btn / .armed
  assert.equal(orphanDelBtn.classList.contains('agy-confirm-btn'), false, 'Orphan delete button must omit .agy-confirm-btn');
  await orphanDelBtn.dispatch('click');
  assert.equal(orphanDelBtn.classList.contains('armed'), false, 'Orphan delete button must never enter .armed state');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(h.postedActions.length, 1);
  assert.deepEqual(h.postedActions[0], { action: 'delete-build', projectKey: 'OrphanRepo/wt-dead' });

  // Single click on non-orphan build arms two-click confirmation without posting
  const liveDelBtn = h.getEl('builds-list').children[1].querySelector('[data-role="delete"]');
  assert.equal(liveDelBtn.classList.contains('agy-confirm-btn'), true, 'Non-orphan delete button must use .agy-confirm-btn');
  await liveDelBtn.dispatch('click');
  assert.equal(liveDelBtn.classList.contains('armed'), true, 'Non-orphan delete button must arm first');
  assert.equal(h.postedActions.length, 1);

  await h.advanceTimers(270);
  await liveDelBtn.dispatch('click');
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(h.postedActions.length, 2);
  assert.deepEqual(h.postedActions[1], { action: 'delete-build', projectKey: 'LiveRepo/wt-live' });
    },
  },

  {
    name: '11. R3 & R4 UI harness: Tier 2 label/drive apply, 409 fallback & #rebuild-modal in-ram/on-disk/none modes',
    fn: async () => {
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
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
  assert.equal(h.getEl('rebuild-preserve-data-label').textContent, 'Preserve RAMDisk contents during migration');
  assert.equal(h.getEl('rebuild-migration-mode-wrap').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-mode-inram').checked, true);
  assert.equal(h.getEl('rebuild-mode-ondisk').checked, false);
  assert.match(h.getEl('rebuild-preserve-data-note').textContent, /Z:\\/);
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
  assert.equal(h.getEl('rebuild-migration-mode-wrap').classList.contains('hidden'), true);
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
  assert.equal(h.getEl('rebuild-preserve-data-label').textContent, 'Preserve RAMDisk contents during migration');
  assert.equal(h.getEl('rebuild-migration-mode-wrap').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-mode-inram').checked, true);
  assert.match(h.getEl('rebuild-preserve-data-note').textContent, /Z:\\/);
  assert.equal(h.getEl('rebuild-impact-text').textContent.includes('Active locks prevent direct drive-letter move.'), false);
  h.getEl('rebuild-force-dismount').checked = true;
  await h.getEl('rebuild-force-dismount').dispatch('change');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).migrationMode, 'in-ram');
  assert.equal(h.postedActions.at(-1).preserveData, true);
  assert.equal(h.postedActions.at(-1).forceDismount, true);
  assert.equal(h.postedActions.at(-1).confirmRebuild, true);
    },
  },

  {
    name: '12. R5 UI harness: Update AIM modal for 0 vs >0 other AIM disks & adopted direct submit',
    fn: async () => {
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
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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

  // 0 other AIM disks & rebootPending=false: #rebuild-other-disks-wrap hidden, data migration not offered, best-effort rebootless copy, confirm label 'Update AIM'
  await h.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
  assert.equal(h.getEl('rebuild-other-disks-wrap').classList.contains('hidden'), true);
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  assert.equal(h.getEl('rebuild-preserve-data').disabled, true, 'Driver upgrade must not offer data migration and must keep preserve checkbox disabled');
  assert.match(h.getEl('rebuild-preserve-data-label').textContent, /not offered for driver upgrade/i);
  assert.match(h.getEl('rebuild-preserve-data-note').textContent, /Data migration is not offered across AIM Toolkit driver upgrades/i);
  assert.match(h.getEl('rebuild-impact-text').textContent, /attempts to remount without a reboot \(best-effort\)/i);
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update AIM');
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).action, 'update-aim');
  assert.equal(h.postedActions.at(-1).migrationMode, 'none');
  assert.equal(h.postedActions.at(-1).preserveData, false);
  assert.equal(h.postedActions.at(-1).dismountOtherAimDisks, false);

  // >0 other AIM disks: lists T:\, unchecked -> 'Update In-Place (Reboot Required)' with reboot warning, toggle dismount -> 'Update AIM' (migration still not offered)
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
  assert.match(h.getEl('rebuild-impact-text').textContent, /reboot will be required/i);
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update In-Place (Reboot Required)');

  h.getEl('rebuild-dismount-other-disks').checked = true;
  await h.getEl('rebuild-dismount-other-disks').dispatch('change');
  assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update AIM');
  assert.equal(h.getEl('rebuild-preserve-data').disabled, true, 'Driver upgrade never offers data migration even when dismounting other disks');
  assert.equal(h.getEl('rebuild-preserve-data').checked, false);
  await h.getEl('btn-confirm-rebuild').dispatch('click');
  assert.equal(h.postedActions.at(-1).dismountOtherAimDisks, true);
  assert.equal(h.postedActions.at(-1).migrationMode, 'none');
  assert.equal(h.postedActions.at(-1).preserveData, false);

  // Adopted disk: submits update-aim directly without opening #rebuild-modal
  await h.pushStream({
    ...h.getSnap(),
    seq: 3,
    config: { ...h.getSnap().config, ownershipMode: 'adopted' },
  });
  await h.getEl('btn-settings-update-aim').dispatch('click');
  assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), true);
  assert.equal(h.postedActions.at(-1).action, 'update-aim');
    },
  },

  {
    name: '13. R6 DOM & UI harness: #btn-browse-local-aim scoped to #inst-local-aim, browseOpen/viewLocked disable, cancel & select',
    fn: async () => {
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
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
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
    },
  },

  {
    name: `14. ${EXPECTED_PANEL_VERSION} UI contract: zero hardcoded 20260420, empty pinnedVer guard, advisory AIM row, zero extra Settings buttons & #plugin-update-banner`,
    fn: async () => {
  // 14a. Static HTML & UI script source checks (index.html, ui/render.js, ui/settings.js)
  const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
  const renderJs = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'ui', 'render.js'), 'utf8');
  const settingsJs = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'ui', 'settings.js'), 'utf8');

  for (const [label, src] of [
    ['sidecars/manager/index.html', indexHtml],
    ['sidecars/manager/ui/render.js', renderJs],
    ['sidecars/manager/ui/settings.js', settingsJs],
  ]) {
    assert.equal(src.includes('20260420'), false, `${label} must not contain hardcoded literal '20260420'`);
  }

  const dom = parseHtmlDom(indexHtml);
  const mainEl = dom.getById('main-scroll');
  const dormantEl = dom.getById('view-dormant');
  const bannerDom = dom.getById('plugin-update-banner');
  assert.ok(mainEl && dormantEl && bannerDom, 'index.html must define #main-scroll, #view-dormant, and #plugin-update-banner');
  assert.equal(bannerDom.isDescendantOf(mainEl), true, '#plugin-update-banner must live inside #main-scroll');
  assert.equal(bannerDom.classes.has('hidden'), true, '#plugin-update-banner must be hidden by default');
  assert.equal(mainEl.children[0].id, 'elev-compat-banner', '#elev-compat-banner must be the first child inside #main-scroll');
  assert.equal(mainEl.children[1].id, 'plugin-update-banner', '#plugin-update-banner must appear right before #view-dormant inside #main-scroll');
  assert.equal(mainEl.children[2].id, 'view-dormant', '#view-dormant must immediately follow #plugin-update-banner inside #main-scroll');

  const aimSourceOpt0 = dom.getById('inst-aim-source').children.find((c) => c.tag === 'option' && c.attrs.value === 'pinned');
  assert.ok(aimSourceOpt0, '#inst-aim-source must define initial pinned option');
  assert.equal(aimSourceOpt0.innerHtml().includes('20260420'), false, 'Initial #inst-aim-source pinned option must not hardcode 20260420');

  const activeView = dom.getById('view-active');
  const settingsView = dom.getById('view-settings');
  const settingsButtons = dom.findAll((n) => n.tag === 'button' && n.isDescendantOf(settingsView)).map((b) => b.id);
  assert.deepEqual(
    settingsButtons,
    ['btn-settings-back', 'btn-repair-acl', 'btn-take-over', 'btn-clear-pooled-deps', 'btn-settings-update-aim', 'btn-uninstall'],
    '#view-settings must only contain expected buttons (including #btn-repair-acl)'
  );
  const aclWarnDom = dom.getById('acl-drift-warn');
  const aclWarnTextDom = dom.getById('acl-drift-warn-text');
  const repairBtnDom = dom.getById('btn-repair-acl');
  const settingsDriftDotDom = dom.getById('settings-drift-dot');
  assert.ok(aclWarnDom && aclWarnTextDom && repairBtnDom && settingsDriftDotDom);
  assert.equal(aclWarnDom.isDescendantOf(activeView), false, '#acl-drift-warn must not live inside #view-active');
  assert.equal(aclWarnDom.isDescendantOf(settingsView), true, '#acl-drift-warn must live inside #view-settings');
  assert.equal(aclWarnTextDom.isDescendantOf(aclWarnDom), true);
  assert.equal(repairBtnDom.isDescendantOf(aclWarnDom), true);
  assert.equal(settingsDriftDotDom.isDescendantOf(dom.getById('btn-settings')), true);
  assert.equal(settingsDriftDotDom.classes.has('hidden'), true);

  // 14b. Empty pinnedVersion guard in Dormant & Settings
  const hEmpty = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'dormant',
        ownershipMode: 'managed',
        volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: false, pinnedVersion: '', latestVersion: '20260701' },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      detectedAimDisks: [],
      freeDriveLetters: ['R'],
      recommendedDriveLetter: 'R',
      scan: { mounted: false, builds: [], plugins: [] },
    },
  });

  const pinnedOptText = hEmpty.getEl('inst-aim-source').children[0].textContent;
  assert.equal(/Verified\s+v\s/i.test(pinnedOptText), false, `Empty pinnedVer must never render "Verified v (Recommended)" (got: ${pinnedOptText})`);
  assert.equal(pinnedOptText.includes('20260420'), false, `Empty pinnedVer must not fall back to 20260420 (got: ${pinnedOptText})`);
  assert.match(pinnedOptText, /Verified.*Recommended/i);

  hEmpty.getEl('inst-aim-source').value = 'latest';
  await hEmpty.getEl('inst-aim-source').dispatch('change');
  const latestWarnText = hEmpty.getEl('inst-aim-source-warning').textContent;
  assert.equal(/verified\s+v\s/i.test(latestWarnText), false, `Latest warning must not render empty "verified v " (got: ${latestWarnText})`);
  assert.equal(latestWarnText.includes('20260420'), false, `Latest warning must not fall back to 20260420 (got: ${latestWarnText})`);

  // 14c. Advisory verified upgrade in existing Settings row & empty pinnedVersion in Settings unpinned callout
  const hAdv = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: {
          installed: true,
          installedVersion: '20260420',
          pinnedVersion: '20260701',
          latestVersion: '20260701',
          updateTargetVersion: '20260701',
          updateTargetPinned: true,
          updateRequiresCatalogSync: true,
          updateAvailable: true,
        },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      otherAimDisksCount: 0,
      freeDriveLetters: ['R'],
      scan: { totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
    },
  });

  await hAdv.getEl('btn-settings').dispatch('click');
  assert.equal(hAdv.getEl('settings-aim-update-row').classList.contains('hidden'), false);
  assert.equal(hAdv.getEl('set-update-unpinned-wrap').classList.contains('hidden'), true);
  assert.match(hAdv.getEl('settings-aim-update-note').textContent, /20260420.*20260701.*verified/i);

  // Unpinned Settings callout with empty pinnedVersion must not fall back to v20260420
  await hAdv.pushStream({
    ...hAdv.getSnap(),
    seq: 2,
    prerequisites: {
      ...hAdv.getSnap().prerequisites,
      aimToolkit: {
        installed: true,
        installedVersion: '20260420',
        pinnedVersion: '',
        latestVersion: '20260801',
        updateTargetVersion: '20260801',
        updateTargetPinned: false,
        updateAvailable: true,
      },
    },
  });
  assert.equal(hAdv.getEl('set-update-unpinned-wrap').classList.contains('hidden'), false);
  const unpinnedCallout = hAdv.getEl('set-update-unpinned-callout').textContent;
  assert.equal(unpinnedCallout.includes('v20260420'), false, `Settings unpinned callout must not hardcode v20260420 (got: ${unpinnedCallout})`);
  assert.match(unpinnedCallout, /v20260801/);

  // 14d. #plugin-update-banner rendering for compatible & incompatible-schema advisories
  const bannerEl = hAdv.getEl('plugin-update-banner');
  assert.equal(bannerEl.classList.contains('hidden'), true, '#plugin-update-banner must stay hidden without pluginUpdateAdvisory');

  await hAdv.pushStream({
    ...hAdv.getSnap(),
    seq: 3,
    pluginUpdateAdvisory: {
      available: true,
      latestTag: 'v4.0.0',
      currentVersion: '3.0.0',
      schemaCompatible: true,
    },
  });
  assert.equal(bannerEl.classList.contains('hidden'), false, '#plugin-update-banner must show when pluginUpdateAdvisory.available is true');
  assert.match(bannerEl.textContent, /v4\.0\.0/);
  assert.match(bannerEl.textContent, /v3\.0\.0/);
  assert.match(bannerEl.textContent, /catalog/i);
  assert.equal(bannerEl.classList.contains('warn'), false, 'Compatible-schema banner must not escalate to warn');
  assert.equal(bannerEl.classList.contains('error'), false, 'Compatible-schema banner must not escalate to error');

  await hAdv.pushStream({
    ...hAdv.getSnap(),
    seq: 4,
    pluginUpdateAdvisory: {
      available: true,
      latestTag: 'v5.0.0',
      currentVersion: '3.0.0',
      schemaCompatible: false,
    },
  });
  assert.equal(bannerEl.classList.contains('hidden'), false);
  assert.match(bannerEl.textContent, /v5\.0\.0/);
  assert.match(bannerEl.textContent, /newer catalog format/i);
  assert.equal(
    bannerEl.classList.contains('warn') || bannerEl.classList.contains('error'),
    true,
    'Incompatible-schema banner must use escalated warn/error styling'
  );

  await hAdv.pushStream({
    ...hAdv.getSnap(),
    seq: 5,
    pluginUpdateAdvisory: {
      available: false,
      latestTag: null,
      currentVersion: '3.0.0',
      schemaCompatible: true,
    },
  });
  assert.equal(bannerEl.classList.contains('hidden'), true, '#plugin-update-banner must hide when pluginUpdateAdvisory.available becomes false');

  // 14e. #settings-drift-dot, Settings #acl-drift-warn + #btn-repair-acl gating & CIM-only warning surfacing
  let nextRepairWarning = '';
  let nextRepairCimOnly = false;
  const hAcl = await createAppJsHarness({
    initialSnap: {
      seq: 1,
      config: {
        state: 'active',
        ownershipMode: 'managed',
        volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
      },
      prerequisites: {
        elevatedExec: { ready: true, status: 'ready' },
        aimToolkit: { installed: true, installedVersion: '20260420' },
        ccache: { installed: true },
        defenderAvailable: false,
      },
      freeDriveLetters: ['R'],
      scan: { mounted: true, totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], tests: [], orphanCount: 0 },
      aclDrift: { drifted: false, driveLetter: 'R', issues: [], cimOnly: false },
    },
    actionHandler: async (payload, snap) => {
      if (payload.action === 'repair-volume-acl') {
        const clearedSnap = {
          ...snap,
          seq: snap.seq + 1,
          activeJob: null,
          aclDrift: nextRepairCimOnly
            ? { drifted: true, driveLetter: 'R', issues: ['AIM registry persistence missing'], cimOnly: true }
            : { drifted: false, driveLetter: 'R', issues: [], cimOnly: false },
        };
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            state: clearedSnap,
            ...(nextRepairWarning ? { warning: nextRepairWarning } : {}),
          }),
        };
      }
      return null;
    },
  });

  const driftDotEl = hAcl.getEl('settings-drift-dot');
  const settingsBtnEl = hAcl.getEl('btn-settings');
  const aclEl = hAcl.getEl('acl-drift-warn');
  const aclTextEl = hAcl.getEl('acl-drift-warn-text');
  const repairBtnEl = hAcl.getEl('btn-repair-acl');

  // Front dashboard without drift: dot hidden, normal title, Settings view (hosting #acl-drift-warn) hidden
  assert.equal(hAcl.getEl('view-active').classList.contains('hidden'), false);
  assert.equal(hAcl.getEl('view-settings').classList.contains('hidden'), true);
  assert.equal(driftDotEl.classList.contains('hidden'), true, '#settings-drift-dot must stay hidden without ACL drift');
  assert.equal(settingsBtnEl.title, 'Settings');

  // Open Settings without drift -> #acl-drift-warn must stay hidden, then return to front dashboard
  await settingsBtnEl.dispatch('click');
  assert.equal(hAcl.getEl('view-settings').classList.contains('hidden'), false);
  assert.equal(aclEl.classList.contains('hidden'), true, '#acl-drift-warn must stay hidden without ACL drift');
  await hAcl.getEl('btn-settings-back').dispatch('click');
  assert.equal(hAcl.getEl('view-active').classList.contains('hidden'), false);
  assert.equal(hAcl.getEl('view-settings').classList.contains('hidden'), true);

  // Drift on active dashboard: gear dot + tooltip appear while front dashboard stays clean
  await hAcl.pushStream({
    ...hAcl.getSnap(),
    seq: 2,
    aclDrift: {
      drifted: true,
      driveLetter: 'R',
      issues: ['Missing Authenticated Users (AD) ACE on R:\\temp'],
      cimOnly: false,
    },
  });
  assert.equal(hAcl.getEl('view-active').classList.contains('hidden'), false);
  assert.equal(hAcl.getEl('view-settings').classList.contains('hidden'), true);
  assert.equal(driftDotEl.classList.contains('hidden'), false, '#settings-drift-dot must show when aclDrift.drifted is true');
  assert.equal(settingsBtnEl.title, 'Settings \u2014 RAMDisk permissions need repair');

  // Open Settings: reveals #acl-drift-warn + #btn-repair-acl (enabled when clean & elev ready)
  await settingsBtnEl.dispatch('click');
  assert.equal(hAcl.getEl('view-settings').classList.contains('hidden'), false);
  assert.equal(aclEl.classList.contains('hidden'), false, '#acl-drift-warn must show in Settings when aclDrift.drifted is true');
  assert.match(aclTextEl.textContent, /permissions or boot auto-initialization drift.*R:\\/i);
  assert.match(aclTextEl.textContent, /Missing Authenticated Users \(AD\) ACE on R:\\temp/);
  assert.equal(repairBtnEl.disabled, false);

  // Dirty settings disables #btn-repair-acl with explanatory tooltip; Reset re-enables
  hAcl.getEl('set-low-space').value = '15';
  await hAcl.getEl('set-low-space').dispatch('input');
  assert.equal(repairBtnEl.disabled, true);
  assert.match(repairBtnEl.title, /Apply or Reset unsaved settings/i);
  await hAcl.getEl('btn-settings-reset').dispatch('click');
  assert.equal(repairBtnEl.disabled, false);

  // Unavailable Elevated Execution disables #btn-repair-acl with explanatory tooltip
  await hAcl.pushStream({
    ...hAcl.getSnap(),
    seq: 3,
    prerequisites: {
      ...hAcl.getSnap().prerequisites,
      elevatedExec: { ready: false, status: 'not_installed' },
    },
  });
  assert.equal(repairBtnEl.disabled, true);
  assert.match(repairBtnEl.title, /Elevated Execution is not ready/i);

  await hAcl.pushStream({
    ...hAcl.getSnap(),
    seq: 4,
    prerequisites: {
      ...hAcl.getSnap().prerequisites,
      elevatedExec: { ready: true, status: 'ready' },
    },
  });
  assert.equal(repairBtnEl.disabled, false);

  // Clicking Repair clears both #settings-drift-dot and #acl-drift-warn
  await repairBtnEl.dispatch('click');
  assert.deepEqual(hAcl.postedActions.at(-1), { action: 'repair-volume-acl' });
  assert.equal(driftDotEl.classList.contains('hidden'), true, '#settings-drift-dot must hide once ACL drift clears');
  assert.equal(aclEl.classList.contains('hidden'), true, '#acl-drift-warn must hide once ACL drift clears');
  assert.equal(settingsBtnEl.title, 'Settings');

  // Repair returning CIM-only warning surfaces warning in #dock-job-log-output
  await hAcl.pushStream({
    ...hAcl.getSnap(),
    seq: 6,
    aclDrift: {
      drifted: true,
      driveLetter: 'R',
      issues: ['AIM registry persistence missing'],
      cimOnly: true,
    },
  });
  nextRepairCimOnly = true;
  nextRepairWarning =
    'Live permissions were repaired, but AIM registry persistence is missing. Run Remount or Rebuild to enable boot auto-initialization.';
  await repairBtnEl.dispatch('click');
  assert.match(hAcl.getEl('dock-job-log-output').textContent, /AIM registry persistence is missing.*Remount or Rebuild/i);
    },
  },

  {
    name: '15. tests/ facility UI & scanner: scanner.mjs testsBytes/unlockedTestsBytes/otherBytes, modals.js hasActiveVolumeLock & render.js #seg-tests/badge',
    fn: async (t) => {
      // 15a. HTML DOM checks for #seg-worktrees, #seg-tests, #volume-identity-badge, #unmounted-status-badge & #settings-ownership-badge (and removal of #test-locks-badge)
      const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
      const dom = parseHtmlDom(indexHtml);
      const segWorktreesDom = dom.getById('seg-worktrees');
      const segTestsDom = dom.getById('seg-tests');
      const volBadgeDom = dom.getById('volume-identity-badge');
      const unmountedBadgeDom = dom.getById('unmounted-status-badge');
      const settingsOwnerBadgeDom = dom.getById('settings-ownership-badge');
      assert.ok(segWorktreesDom && segWorktreesDom.classes.has('usage-seg') && segWorktreesDom.classes.has('worktrees') && segWorktreesDom.classes.has('hidden'));
      assert.ok(segTestsDom && segTestsDom.classes.has('usage-seg') && segTestsDom.classes.has('tests') && segTestsDom.classes.has('hidden'));
      assert.ok(volBadgeDom && volBadgeDom.classes.has('summary-badge') && volBadgeDom.classes.has('hidden'));
      assert.ok(unmountedBadgeDom && unmountedBadgeDom.classes.has('summary-badge') && unmountedBadgeDom.classes.has('warn'));
      assert.ok(settingsOwnerBadgeDom && settingsOwnerBadgeDom.classes.has('summary-badge') && settingsOwnerBadgeDom.classes.has('hidden'));
      assert.equal(dom.getById('test-locks-badge'), null, '#test-locks-badge must be removed');
      assert.equal(dom.getById('inst-subfolder')?.attrs?.placeholder, 'blank = drive root');

      // 15b. scanner.mjs unit check for testsBytes, unlockedTestsBytes, testLocks, hasUnresolvedTestLocks & otherBytes deduction
      const scanRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-scan-tests-'));
      try {
        const fakeDrive = 'Q';
        const ramBacking = path.join(scanRoot, 'ram');
        const dataDir = path.join(scanRoot, 'data');
        const psDir = path.join(scanRoot, 'ps');
        fs.mkdirSync(ramBacking, { recursive: true });
        fs.mkdirSync(dataDir, { recursive: true });
        fs.mkdirSync(psDir, { recursive: true });

        const userKey = getCurrentCrbUserKey();
        const userTestsDir = path.join(ramBacking, 'tests', userKey);
        const testLocksDir = path.join(ramBacking, 'tests', '.locks');
        fs.mkdirSync(path.join(userTestsDir, 'live-run'), { recursive: true });
        fs.mkdirSync(path.join(userTestsDir, 'dead-run'), { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });
        fs.writeFileSync(path.join(userTestsDir, 'live-run', 'a.bin'), Buffer.alloc(1024));
        fs.writeFileSync(path.join(userTestsDir, 'dead-run', 'b.bin'), Buffer.alloc(2048));
        const wtDemoDir = path.join(ramBacking, 'worktrees', 'DemoRepo', 'wt1');
        const extWtBuildTarget = path.join(scanRoot, 'extBuildTarget');
        fs.mkdirSync(wtDemoDir, { recursive: true });
        fs.mkdirSync(extWtBuildTarget, { recursive: true });
        fs.writeFileSync(path.join(wtDemoDir, 'src.bin'), Buffer.alloc(4096));
        fs.writeFileSync(path.join(extWtBuildTarget, 'big.bin'), Buffer.alloc(65536));
        fs.symlinkSync(path.resolve(extWtBuildTarget), path.join(wtDemoDir, '.pio'), 'junction');
        fs.writeFileSync(path.join(ramBacking, 'external.bin'), Buffer.alloc(4096));

        const syntheticFt = '133500000000000000';
        const liveLockFile = path.join(testLocksDir, `${process.pid}-${syntheticFt}-test-1234abcd.json`);
        fs.writeFileSync(
          liveLockFile,
          JSON.stringify({
            pid: process.pid,
            startFileTimeUtc: syntheticFt,
            kind: 'test',
            nonce: '1234abcd',
            project: 'ScanProj',
            userKey,
            runDir: 'live-run',
            startedAt: '2026-12-27T00:00:00.000Z',
          })
        );

        const cfgObj = {
          schemaVersion: 1,
          state: 'active',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fakeDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
        };
        fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify(cfgObj));

        const mapFakeDrive = (p) => {
          const s = String(p ?? '');
          if (/^q:[\\/]?$/i.test(s)) return ramBacking;
          if (/^q:[\\/]/i.test(s)) return path.join(ramBacking, s.slice(3));
          return null;
        };
        const origExists = fs.existsSync.bind(fs);
        const origLstat = fs.lstatSync.bind(fs);
        const origReaddir = fs.readdirSync.bind(fs);
        const origReadFile = fs.readFileSync.bind(fs);
        const origMkdir = fs.mkdirSync.bind(fs);
        const origRmdir = fs.rmdirSync.bind(fs);
        const origStatfs = fs.statfsSync.bind(fs);

        const mExists = t.mock.method(fs, 'existsSync', (p) => origExists(mapFakeDrive(p) ?? p));
        const mLstat = t.mock.method(fs, 'lstatSync', (p, opts) => origLstat(mapFakeDrive(p) ?? p, opts));
        const mReaddir = t.mock.method(fs, 'readdirSync', (p, opts) => origReaddir(mapFakeDrive(p) ?? p, opts));
        const mReadFile = t.mock.method(fs, 'readFileSync', (p, opts) => origReadFile(mapFakeDrive(p) ?? p, opts));
        const mMkdir = t.mock.method(fs, 'mkdirSync', (p, opts) => origMkdir(mapFakeDrive(p) ?? p, opts));
        const mRmdir = t.mock.method(fs, 'rmdirSync', (p, opts) => origRmdir(mapFakeDrive(p) ?? p, opts));
        const mStatfs = t.mock.method(fs, 'statfsSync', (p, opts) => {
          if (mapFakeDrive(p)) {
            return { bsize: 4096, blocks: 1000000, bavail: 500000, bfree: 500000 };
          }
          return origStatfs(p, opts);
        });

        try {
          assert.equal(getCrbUserTestsDir(`${fakeDrive}:\\`), `${fakeDrive}:\\tests\\${userKey}`);
          const configStore = createConfigStore({ dataDir, psDir, useInProcessMutexOnly: true });
          const scanner = createScanner({
            dataDir,
            psDir,
            binDir: path.join(scanRoot, 'bin'),
            configStore,
            probeSystem: async () => ({
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [{ driveLetter: fakeDrive, mounted: true }],
              defenderAvailable: false,
              freeDriveLetters: [],
            }),
            detectCcacheInfo: async () => ({ installed: false, path: null }),
            resolveProcessStartTimes: async (pids) => new Map(pids.map((p) => [p, p === process.pid ? syntheticFt : null])),
          });

          const { scan: scanClean } = await scanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false });
          assert.equal(scanClean.testsBytes, 3072);
          assert.equal(scanClean.unlockedTestsBytes, 2048);
          assert.equal(scanClean.worktreesBytes, 4096, 'worktreesBytes must count worktrees\\ without following build junctions');
          assert.equal(scanClean.hasUnresolvedTestLocks, false);
          assert.equal(scanClean.testLocks.length, 1);
          assert.equal(scanClean.testLocks[0].project, 'ScanProj');
          assert.equal(
            scanClean.otherBytes,
            Math.max(0, scanClean.usedBytes - scanClean.buildsBytes - scanClean.cachesBytes - scanClean.worktreesBytes - scanClean.pluginsBytes - 3072),
            'otherBytes must deduct testsBytes and worktreesBytes'
          );

          // skipBuildsScan preserves cached worktreesBytes
          const { scan: scanWarm } = await scanner.discoverAndScanRamDisk(
            configStore.readConfigSync(),
            { installed: false },
            { skipProbe: true, skipBuildsScan: true, skipCcacheStats: true }
          );
          assert.equal(scanWarm.worktreesBytes, 4096, 'skipBuildsScan warm cache must preserve worktreesBytes');

          // Adding unparseable junk .json sets hasUnresolvedTestLocks = true and unlockedTestsBytes = 0
          fs.writeFileSync(path.join(testLocksDir, 'bad-junk.json'), '{bad', 'utf8');
          const { scan: scanUnres } = await scanner.discoverAndScanRamDisk(configStore.readConfigSync(), { installed: false }, { skipProbe: true });
          assert.equal(scanUnres.hasUnresolvedTestLocks, true);
          assert.equal(scanUnres.testsBytes, 3072);
          assert.equal(scanUnres.unlockedTestsBytes, 0);
        } finally {
          mExists.mock.restore();
          mLstat.mock.restore();
          mReaddir.mock.restore();
          mReadFile.mock.restore();
          mMkdir.mock.restore();
          mRmdir.mock.restore();
          mStatfs.mock.restore();
        }
      } finally {
        fs.rmSync(scanRoot, { recursive: true, force: true });
      }

      // 15c. modals.js (hasActiveVolumeLock, refreshRebuildModalLocks) & ui/render.js (#seg-tests, Test Runs legend, #test-locks-badge, #btn-clear-caches)
      const h = await createAppJsHarness({
        initialSnap: {
          seq: 1,
          config: {
            state: 'active',
            ownershipMode: 'managed',
            volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
          },
          prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: true }, defenderAvailable: false },
          freeDriveLetters: ['R', 'S'],
          scan: {
            mounted: true,
            totalBytes: 4e9,
            usedBytes: 2e6,
            freeBytes: 3.998e9,
            buildsBytes: 0,
            cachesBytes: 0,
            compilerCacheBytes: 0,
            pioLibdepsBytes: 0,
            tempBytes: 0,
            testsBytes: 1048576,
            unlockedTestsBytes: 1048576,
            hasUnresolvedTestLocks: false,
            testLocks: [],
            pluginsBytes: 0,
            otherBytes: 0,
            orphanCount: 0,
            builds: [],
            plugins: [],
          },
        },
        migrationPlanHandler: async () => ({
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            plan: {
              userDataBytes: 0,
              hasUserData: false,
              neededMB: 0,
              directMoveNeededMB: 0,
              estimatedWriteMB: 0,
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
              onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 0, reason: '' },
            },
          }),
        }),
      });

      const G = h.crb;
      assert.equal(G.hasActiveVolumeLock({ builds: [], plugins: [], testLocks: [] }), false);
      assert.equal(G.hasActiveVolumeLock({ builds: [], plugins: [], testLocks: [{ pid: 4242, project: 'esp' }] }), true);

      // Unlocked testsBytes > 0 -> #seg-tests visible, Test Runs legend rendered, header badges hidden, #volume-identity-badge shown, #btn-clear-caches enabled
      assert.equal(h.getEl('seg-tests').classList.contains('hidden'), false);
      assert.equal(h.getEl('status-badge').classList.contains('hidden'), true);
      assert.equal(h.getEl('ownership-badge').classList.contains('hidden'), true);
      assert.equal(h.getEl('volume-identity-badge').classList.contains('hidden'), false);
      assert.equal(h.getEl('volume-identity-badge').textContent, 'Managed (R:\\)');
      assert.equal(h.getEl('volume-identity-badge').classList.contains('live'), true);
      assert.equal(h.getEl('usage-legend').children.some((item) => item.children?.[1]?.textContent?.startsWith('Test Runs: ')), true);
      assert.equal(h.getEl('btn-clear-caches').disabled, false);

      // Active test lock + 0 testsBytes + adopted custom rootSubfolder -> #seg-tests hidden, Test Runs legend still shown, #volume-identity-badge shows subfolder, #btn-clear-caches disabled
      await h.pushStream({
        ...h.getSnap(),
        seq: 2,
        config: {
          ...h.getSnap().config,
          ownershipMode: 'adopted',
          build: { ...(h.getSnap().config.build || {}), rootSubfolder: 'blah' },
        },
        scan: {
          ...h.getSnap().scan,
          testsBytes: 0,
          unlockedTestsBytes: 0,
          hasUnresolvedTestLocks: false,
          testLocks: [{ pid: 4242, project: 'esp-remote-serial', unverified: false }],
        },
      });
      assert.equal(h.getEl('seg-tests').classList.contains('hidden'), true);
      assert.equal(h.getEl('volume-identity-badge').textContent, 'Adopted (R:\\blah\\)');
      assert.equal(h.getEl('volume-identity-badge').classList.contains('info'), true);
      assert.match(h.getEl('volume-identity-badge').title, /full R:\\ volume/);
      assert.equal(h.getEl('usage-legend').children.some((item) => item.children?.[1]?.textContent === 'Test Runs: 0.0 MB'), true);
      assert.equal(h.getEl('btn-clear-caches').disabled, true);

      // Unmounted & Rebuilding & Dormant header/card badge rules
      await h.pushStream({
        ...h.getSnap(),
        seq: 2.2,
        config: {
          ...h.getSnap().config,
          state: 'unmounted',
          ownershipMode: 'adopted',
          build: { ...(h.getSnap().config.build || {}), rootSubfolder: 'blah' },
        },
      });
      assert.equal(h.getEl('status-badge').classList.contains('hidden'), false);
      assert.equal(h.getEl('status-badge').textContent, 'Unmounted');
      assert.equal(h.getEl('ownership-badge').classList.contains('hidden'), true);
      assert.equal(h.getEl('unmounted-status-badge').textContent, 'Offline (R:\\blah\\)');

      await h.pushStream({
        ...h.getSnap(),
        seq: 2.4,
        config: {
          ...h.getSnap().config,
          state: 'rebuilding',
          ownershipMode: 'managed',
          build: { ...(h.getSnap().config.build || {}), rootSubfolder: '' },
        },
      });
      assert.equal(h.getEl('status-badge').textContent, 'Rebuilding…');
      assert.equal(h.getEl('ownership-badge').classList.contains('hidden'), false);
      assert.equal(h.getEl('ownership-badge').textContent, 'Managed');

      // Restore active managed state for subsequent lock checks
      await h.pushStream({
        ...h.getSnap(),
        seq: 3,
        config: {
          ...h.getSnap().config,
          state: 'active',
          ownershipMode: 'managed',
          build: { ...(h.getSnap().config.build || {}), rootSubfolder: '' },
        },
        scan: {
          ...h.getSnap().scan,
          testsBytes: 2048,
          unlockedTestsBytes: 0,
          hasUnresolvedTestLocks: true,
          testLocks: [
            { pid: 4242, project: 'esp-remote-serial', unverified: false },
            { pid: 5353, project: 'zw-scanner', unverified: true },
          ],
        },
      });
      assert.equal(h.getEl('status-badge').classList.contains('hidden'), true);
      assert.equal(h.getEl('ownership-badge').classList.contains('hidden'), true);
      assert.equal(h.getEl('volume-identity-badge').textContent, 'Managed (R:\\)');
      assert.equal(h.getEl('btn-clear-caches').disabled, true, 'hasUnresolvedTestLocks must keep #btn-clear-caches disabled when compiler/temp bytes are 0');

      // Drive-letter change blocked by testLocks via hasActiveVolumeLock -> #rebuild-lock-blocker & #btn-confirm-rebuild disabled
      await h.getEl('btn-settings').dispatch('click');
      assert.equal(h.getEl('settings-ownership-badge').classList.contains('hidden'), false);
      assert.equal(h.getEl('settings-ownership-badge').textContent, 'Managed');
      h.getEl('set-drive').value = 'S';
      await h.getEl('set-drive').dispatch('change');
      await h.getEl('btn-settings-apply').dispatch('click');
      assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
      assert.equal(h.getEl('rebuild-lock-blocker').classList.contains('hidden'), false);
      assert.match(h.getEl('rebuild-lock-blocker').textContent, /Blocked:\s*test run 'esp-remote-serial' holds an active lock \(PID 4242\)/);
      assert.equal(h.getEl('btn-confirm-rebuild').disabled, true);

      // Clearing testLocks while rebuild modal is open clears blocker and re-enables #btn-confirm-rebuild
      await h.pushStream({
        ...h.getSnap(),
        seq: 4,
        scan: { ...h.getSnap().scan, testLocks: [], hasUnresolvedTestLocks: false },
      });
      assert.equal(h.getEl('rebuild-lock-blocker').classList.contains('hidden'), true);
      assert.equal(h.getEl('btn-confirm-rebuild').disabled, false);
    },
  },

  {
    name: '16. Items 1, 3A, 4, 5, 8, 9: #panel-version, Cached Builds/Tests, delete-test-run, radio staging, rebootPending/3-branch #reboot-diag & M:-Z:',
    fn: async () => {
      // 16a. DOM structural checks (Items 1, 3A, 4, 5, 8, 10)
      const indexHtml = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'index.html'), 'utf8');
      const dom = parseHtmlDom(indexHtml);
      const pv = dom.getById('panel-version');
      assert.ok(pv && pv.classes.has('title-version'), 'index.html must define #panel-version.title-version');
      assert.equal(pv.innerHtml().trim(), '<!--SIDECAR_VERSION-->');
      assert.equal(indexHtml.includes('Active Builds'), false, 'Legacy "Active Builds" heading must be renamed to "Cached Builds"');
      assert.equal(indexHtml.includes('Cached Builds'), true);
      assert.ok(dom.getById('tests-section') && dom.getById('tests-count-badge') && dom.getById('tests-list'));
      assert.equal(dom.getById('tests-section').classes.has('hidden'), true);
      assert.ok(dom.getById('rebuild-migration-mode-wrap'));
      assert.ok(dom.getById('rebuild-mode-inram') && dom.getById('rebuild-mode-ondisk'));
      assert.ok(dom.getById('rebuild-mode-inram-label') && dom.getById('rebuild-mode-ondisk-label'));
      assert.ok(dom.getById('elev-compat-banner'));
      assert.equal(dom.getById('elev-compat-banner').classes.has('hidden'), true);
      assert.equal(dom.getById('reboot-diag').innerHtml().includes('Recheck Now'), false, 'Static #reboot-diag must say Recheck, not Recheck Now');

      // 16b. Item 4 legend ("Cached Builds:"), Item 5 (#tests-section + delete-test-run), Item 9 (alphabetical M:-Z: without \)
      let currentPlan = {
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
        tempRamDriveLetter: 'Z',
        fitsInNewSize: true,
        inRamEligible: true,
        inRamReason: '',
        needsVmWarmup: false,
        directMoveEligible: true,
        onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
      };
      let nextUpdateAimRebootRequired = false;

      const h = await createAppJsHarness({
        fakeTimers: true,
        initialSnap: {
          seq: 1,
          config: {
            state: 'active',
            ownershipMode: 'managed',
            volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
          },
          prerequisites: {
            elevatedExec: { ready: true, status: 'ready', requiredProtocolVersion: 2, detectedProtocolVersion: 2 },
            aimToolkit: { installed: true, installedVersion: '20250101', pinnedVersion: '20260420', updateTargetVersion: '20260420', updateTargetPinned: true, updateAvailable: true, rebootPending: true },
            ccache: { installed: true },
            defenderAvailable: false,
          },
          detectedAimDisks: [{ driveLetter: 'R', mounted: true }],
          otherAimDisksCount: 0,
          freeDriveLetters: ['Z', 'M', 'R'],
          recommendedDriveLetter: 'R',
          scan: {
            mounted: true,
            totalBytes: 4e9,
            usedBytes: 2e6,
            freeBytes: 3.998e9,
            buildsBytes: 1048576,
            cachesBytes: 0,
            compilerCacheBytes: 0,
            pioLibdepsBytes: 0,
            tempBytes: 0,
            testsBytes: 512000,
            unlockedTestsBytes: 256000,
            hasUnresolvedTestLocks: false,
            testLocks: [{ pid: 4242, project: 'esp', userKey: 'u1', runDir: 'esp-run', unverified: false }],
            pluginsBytes: 0,
            otherBytes: 0,
            orphanCount: 0,
            builds: [],
            plugins: [],
            tests: [
              { runDir: 'esp-run', project: 'esp', path: 'R:\\tests\\u1\\esp-run', bytes: 256000, locked: true, currentUser: true, unverified: false, locks: [{ pid: 4242, unverified: false }] },
              { runDir: 'other-run', project: 'zw', path: null, bytes: null, locked: true, currentUser: false, unverified: true, locks: [{ pid: 5555, unverified: true }] },
              { runDir: 'cached-run', project: 'crb', path: 'R:\\tests\\u1\\cached-run', bytes: 256000, locked: false, currentUser: true, unverified: false, locks: [] },
            ],
          },
        },
        migrationPlanHandler: async () => ({ ok: true, status: 200, json: async () => ({ ok: true, plan: currentPlan }) }),
        actionHandler: async (payload) => {
          if (payload.action === 'update-aim') {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                ok: true,
                rebootRequired: nextUpdateAimRebootRequired,
                state: { ...h.getSnap(), seq: h.getSnap().seq + 1, activeJob: null },
              }),
            };
          }
          return null;
        },
      });

      assert.equal(h.getEl('usage-legend').children.some((item) => item.children?.[1]?.textContent?.startsWith('Cached Builds: ')), true);
      assert.equal(h.getEl('tests-section').classList.contains('hidden'), false);
      assert.equal(h.getEl('tests-count-badge').textContent, '3');
      const testRows = h.getEl('tests-list').children;
      assert.equal(testRows.length, 3);
      assert.equal(testRows[0].querySelector('[data-role="delete"]').disabled, true, 'Locked test run delete button must be disabled');
      assert.equal(testRows[1].querySelector('[data-role="delete"]').disabled, true, 'Cross-user/unverified test run delete button must be disabled');
      const collectText = (el) => {
        const parts = [];
        if (el?.textContent) parts.push(el.textContent);
        for (const c of el?.children || []) parts.push(collectText(c));
        return parts.join(' ');
      };
      assert.match(collectText(testRows[1]), /Other user|Unverified/i);
      const cachedDelBtn = testRows[2].querySelector('[data-role="delete"]');
      assert.equal(cachedDelBtn.disabled, false);

      // Two-click delete-test-run
      await cachedDelBtn.dispatch('click');
      assert.equal(cachedDelBtn.classList.contains('armed'), true);
      await h.advanceTimers(270);
      await cachedDelBtn.dispatch('click');
      await new Promise((r) => setTimeout(r, 15));
      assert.deepEqual(h.postedActions.at(-1), { action: 'delete-test-run', runDir: 'cached-run' });

      // hasUnresolvedTestLocks disables cached delete button; empty scan.tests hides #tests-section
      await h.pushStream({
        ...h.getSnap(),
        seq: 2,
        scan: { ...h.getSnap().scan, hasUnresolvedTestLocks: true },
      });
      assert.equal(h.getEl('tests-list').children[2].querySelector('[data-role="delete"]').disabled, true, 'hasUnresolvedTestLocks must disable cached test Delete');

      // Item 9: #set-drive & #inst-drive format M:-Z: alphabetically without trailing \
      await h.getEl('btn-settings').dispatch('click');
      const setDriveLabels = h.getEl('set-drive').children.map((o) => o.textContent);
      const setDriveVals = h.getEl('set-drive').children.map((o) => o.value);
      assert.deepEqual(setDriveLabels, ['M:', 'R:', 'Z:']);
      assert.deepEqual(setDriveVals, ['M', 'R', 'Z']);
      assert.equal(h.getEl('set-drive').value, 'R');

      // Item 3A: In-RAM vs On-Disk radio toggle switches note & emitted migrationMode
      h.getEl('set-size').value = '8';
      await h.getEl('set-size').dispatch('input');
      await h.getEl('btn-settings-apply').dispatch('click');
      assert.equal(h.getEl('rebuild-migration-mode-wrap').classList.contains('hidden'), false);
      assert.equal(h.getEl('rebuild-mode-inram').checked, true);
      assert.equal(h.getEl('rebuild-mode-ondisk').checked, false);

      h.getEl('rebuild-mode-inram').checked = false;
      h.getEl('rebuild-mode-ondisk').checked = true;
      await h.getEl('rebuild-mode-ondisk').dispatch('change');
      assert.match(h.getEl('rebuild-preserve-data-note').textContent, /On-Disk|C:/);
      assert.match(h.getEl('rebuild-impact-text').textContent, /C:/);
      await h.getEl('btn-confirm-rebuild').dispatch('click');
      assert.equal(h.postedActions.at(-1).migrationMode, 'on-disk');
      assert.equal(h.postedActions.at(-1).preserveData, true);

      // Single-eligible mode hides #rebuild-migration-mode-wrap; fitsInNewSize=false shows unified note
      currentPlan = { ...currentPlan, fitsInNewSize: false, inRamEligible: false, inRamReason: 'Insufficient headroom', onDisk: { ...currentPlan.onDisk, eligible: false, reason: 'Insufficient headroom' } };
      h.getEl('set-size').value = '8';
      await h.getEl('set-size').dispatch('input');
      await h.getEl('btn-settings-apply').dispatch('click');
      assert.equal(h.getEl('rebuild-migration-mode-wrap').classList.contains('hidden'), true);
      assert.equal(h.getEl('rebuild-preserve-data-note').textContent.includes('In-RAM:'), false, 'Unified fitsInNewSize=false note must not repeat In-RAM/On-Disk prefix');
      await h.getEl('btn-cancel-rebuild').dispatch('click');
      await h.getEl('btn-settings-reset').dispatch('click');

      // Item 8: rebootPending=true -> up-front reboot warning + (Reboot Required) label + post-op messages
      await h.getEl('btn-settings-update-aim').dispatch('click');
      assert.match(h.getEl('rebuild-impact-text').textContent, /reboot will be required/i);
      assert.match(h.getEl('btn-confirm-rebuild-label').textContent, /\(Reboot Required\)/);
      nextUpdateAimRebootRequired = true;
      await h.getEl('btn-confirm-rebuild').dispatch('click');
      assert.match(h.getEl('dock-job-log-output').textContent, /Windows reboot required/i);

      // rebootPending=false -> post-op rebootRequired=false shows no reboot required
      await h.pushStream({
        ...h.getSnap(),
        seq: 3,
        prerequisites: { ...h.getSnap().prerequisites, aimToolkit: { ...h.getSnap().prerequisites.aimToolkit, rebootPending: false } },
      });
      await h.getEl('btn-settings-update-aim').dispatch('click');
      assert.equal(h.getEl('btn-confirm-rebuild-label').textContent, 'Update AIM');
      nextUpdateAimRebootRequired = false;
      await h.getEl('btn-confirm-rebuild').dispatch('click');
      assert.match(h.getEl('dock-job-log-output').textContent, /no reboot required/i);

      // Empty scan.tests hides #tests-section, then Item 8: 3-branch #reboot-diag
      await h.getEl('btn-settings-back').dispatch('click');
      await h.pushStream({
        ...h.getSnap(),
        seq: 4,
        scan: { ...h.getSnap().scan, mounted: true, tests: [] },
      });
      assert.equal(h.getEl('tests-section').classList.contains('hidden'), true);

      await h.pushStream({
        ...h.getSnap(),
        seq: 5,
        config: {
          ...h.getSnap().config,
          state: 'reboot_required',
          pendingPostRebootMount: { driveLetter: 'R', sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        },
        scan: { ...h.getSnap().scan, mounted: false, tests: [] },
      });
      assert.match(h.getEl('reboot-diag').textContent, /Finish Mount After Reboot/);

      await h.pushStream({
        ...h.getSnap(),
        seq: 6,
        config: { ...h.getSnap().config, state: 'reboot_required', pendingPostRebootMount: null },
        scan: { ...h.getSnap().scan, mounted: true },
      });
      assert.match(h.getEl('reboot-diag').textContent, /remains mounted until reboot/i);

      await h.pushStream({
        ...h.getSnap(),
        seq: 7,
        config: { ...h.getSnap().config, state: 'reboot_required', pendingPostRebootMount: null },
        scan: { ...h.getSnap().scan, mounted: false },
      });
      assert.match(h.getEl('reboot-diag').textContent, /Recheck/);
    },
  },

  {
    name: '17. Item 10 UI harness: protocol_unsupported Dormant Update Required, #elev-compat-banner & selective button gating',
    fn: async () => {
      const h = await createAppJsHarness({
        initialSnap: {
          seq: 1,
          config: {
            state: 'dormant',
            ownershipMode: 'managed',
            volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
          },
          prerequisites: {
            elevatedExec: {
              ready: false,
              status: 'protocol_unsupported',
              detectedProtocolVersion: 1,
              requiredProtocolVersion: 2,
              detectedBrokerVersion: '1.0.0',
              remediation: 'Elevated Execution broker is running an older IPC protocol (v1; v2 required). Update the Elevated Execution plugin to v2.0.0+.',
            },
            aimToolkit: { installed: true, installedVersion: '20250101', pinnedVersion: '20260420', updateTargetVersion: '20260420', updateTargetPinned: true, updateAvailable: true },
            ccache: { installed: true },
            defenderAvailable: false,
          },
          detectedAimDisks: [{ driveLetter: 'R', mounted: true, sizeGB: 4, dynamic: true, label: 'RAMBUILD', freeBytes: 1e9, suggestedRootSubfolder: '' }],
          freeDriveLetters: ['Z', 'M', 'Q'],
          recommendedDriveLetter: 'Q',
          scan: { mounted: false, builds: [], plugins: [], tests: [] },
        },
      });

      const collectMockText = (node) => {
        if (typeof node === 'string') return node;
        if (!node) return '';
        const parts = [];
        if (node.textContent) parts.push(node.textContent);
        for (const c of node.children || []) parts.push(collectMockText(c));
        return parts.join('');
      };
      const hasUpdateElevLink = (remEl) =>
        (remEl.children || []).some((line) =>
          (line.children || []).some((c) => typeof c === 'object' && c?.tagName === 'A' && /Update Elevated Execution/.test(c.textContent || ''))
        );

      // Dormant: Update Required badge, Zero-UAC adoption works without it prefix, #btn-install & #dormant-update-aim disabled, adopt enabled, M:-Z: formatted
      assert.match(h.getEl('prereq-elev-row').children[1]?.textContent || '', /Update Required/);
      assert.match(collectMockText(h.getEl('prereq-remediation')), /Zero-UAC adoption works without it/);
      assert.equal(hasUpdateElevLink(h.getEl('prereq-remediation')), true);
      assert.equal(h.getEl('prereq-remediation').classList.contains('hidden'), false);
      assert.equal(h.getEl('btn-install').disabled, true);
      assert.equal(h.getEl('dormant-update-aim').disabled, true);
      assert.equal(h.getEl('dormant-update-aim').checked, false);
      assert.equal(h.getEl('btn-adopt-disk').disabled, false);
      assert.equal(h.getEl('btn-toggle-create-new').disabled, false);
      assert.equal(h.getEl('btn-refresh').disabled, false);
      assert.deepEqual(h.getEl('inst-drive').children.map((o) => o.textContent), ['M:', 'Q:', 'Z:']);

      // Dormant with protocolVersion 3 (newer EE): shows newer-EE remediation without 'Update Elevated Execution' link
      await h.pushStream({
        ...h.getSnap(),
        seq: 2,
        prerequisites: {
          ...h.getSnap().prerequisites,
          elevatedExec: {
            ready: false,
            status: 'protocol_unsupported',
            detectedProtocolVersion: 3,
            requiredProtocolVersion: 2,
            detectedBrokerVersion: '3.0.0',
            remediation: 'Elevated Execution broker uses a newer IPC protocol (v3; v2 supported). Update the Cached RAM Build plugin.',
          },
        },
      });
      assert.match(h.getEl('prereq-elev-row').children[1]?.textContent || '', /Update Required/);
      assert.match(collectMockText(h.getEl('prereq-remediation')), /newer IPC protocol \(v3; v2 supported\)/);
      assert.equal(hasUpdateElevLink(h.getEl('prereq-remediation')), false, 'Newer EE protocol v3 must not render Update Elevated Execution link');

      // Unmounted: #elev-compat-banner visible, #btn-remount disabled, non-elevated buttons enabled
      await h.pushStream({
        ...h.getSnap(),
        seq: 3,
        config: { ...h.getSnap().config, state: 'unmounted', ownershipMode: 'managed', volume: { ...h.getSnap().config.volume, driveLetter: 'R' } },
      });
      assert.equal(h.getEl('elev-compat-banner').classList.contains('hidden'), false);
      assert.equal(h.getEl('btn-remount').disabled, true);
      assert.equal(h.getEl('btn-unmounted-settings').disabled, false);
      assert.equal(h.getEl('btn-unmounted-dormant').disabled, false);

      // Reboot required: #btn-finish-post-reboot-mount disabled, #btn-recheck-reboot & #btn-reboot-dormant enabled
      await h.pushStream({
        ...h.getSnap(),
        seq: 4,
        config: { ...h.getSnap().config, state: 'reboot_required', pendingPostRebootMount: { driveLetter: 'R', sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' } },
      });
      assert.equal(h.getEl('elev-compat-banner').classList.contains('hidden'), false);
      assert.equal(h.getEl('btn-finish-post-reboot-mount').disabled, true);
      assert.equal(h.getEl('btn-recheck-reboot').disabled, false);
      assert.equal(h.getEl('btn-reboot-dormant').disabled, false);

      // Active managed + Settings: elevated actions disabled, non-elevated actions & non-elevated settings edits enabled, subfolderDirty/sizeDirty disables #btn-settings-apply
      await h.pushStream({
        ...h.getSnap(),
        seq: 5,
        config: { ...h.getSnap().config, state: 'active', ownershipMode: 'managed', pendingPostRebootMount: null },
        scan: {
          mounted: true,
          totalBytes: 4e9,
          usedBytes: 1e6,
          freeBytes: 3.999e9,
          buildsBytes: 1e5,
          cachesBytes: 2e5,
          compilerCacheBytes: 1e5,
          pioLibdepsBytes: 1e5,
          tempBytes: 0,
          testsBytes: 1e5,
          unlockedTestsBytes: 1e5,
          hasUnresolvedTestLocks: false,
          testLocks: [],
          pluginsBytes: 1e5,
          otherBytes: 0,
          orphanCount: 1,
          builds: [{ projectKey: 'Demo/wt', name: 'Demo', worktreeId: 'wt', bytes: 1e5, locked: false, isOrphan: false, locks: [] }],
          plugins: [{ pluginName: 'esp', bytes: 1e5, locked: false, locks: [] }],
          tests: [{ runDir: 'crb-run', project: 'crb', bytes: 1e5, locked: false, currentUser: true, locks: [] }],
        },
      });
      assert.equal(h.getEl('btn-clear-caches').disabled, false);
      assert.equal(h.getEl('btn-prune-orphans').disabled, false);
      assert.equal(h.getEl('builds-list').children[0].querySelector('[data-role="delete"]').disabled, false);
      assert.equal(h.getEl('plugins-list').children[0].querySelector('[data-role="delete"]').disabled, false);
      assert.equal(h.getEl('tests-list').children[0].querySelector('[data-role="delete"]').disabled, false);

      await h.getEl('btn-settings').dispatch('click');
      assert.equal(h.getEl('btn-settings-update-aim').disabled, true);
      assert.equal(h.getEl('set-update-confirm-unpinned').disabled, true);
      assert.equal(h.getEl('btn-uninstall').disabled, true);
      assert.equal(h.getEl('chk-uninstall-driver').disabled, true);
      assert.equal(h.getEl('btn-clear-pooled-deps').disabled, false);

      // Non-elevated edit keeps #btn-settings-apply enabled
      h.getEl('set-low-space').value = '15';
      await h.getEl('set-low-space').dispatch('input');
      assert.equal(h.getEl('btn-settings-apply').disabled, false);

      // Elevated edit (subfolderDirty or geometryDirty) disables #btn-settings-apply
      h.getEl('set-subfolder').value = 'sub1';
      await h.getEl('set-subfolder').dispatch('input');
      assert.equal(h.getEl('btn-settings-apply').disabled, true);

      h.getEl('set-subfolder').value = '';
      await h.getEl('set-subfolder').dispatch('input');
      assert.equal(h.getEl('btn-settings-apply').disabled, false);

      h.getEl('set-size').value = '8';
      await h.getEl('set-size').dispatch('input');
      assert.equal(h.getEl('btn-settings-apply').disabled, true);

      // Adopted mode: #btn-uninstall (Disconnect) & #btn-take-over remain enabled once clean
      await h.getEl('btn-settings-reset').dispatch('click');
      await h.pushStream({
        ...h.getSnap(),
        seq: 6,
        config: { ...h.getSnap().config, ownershipMode: 'adopted' },
      });
      assert.equal(h.getEl('btn-uninstall').disabled, false);
      assert.equal(h.getEl('btn-take-over').disabled, false);
    },
  },

  {
    name: '18. Wave 2 UI: computeJobLogLines deduplication, pin/unpin/countdown, #test-locks-badge & rebuild modal, Explorer links, Guide button & ticker teardown',
    fn: async () => {
      // 15a. Unit test for computeJobLogLines() exact-match deduplication
      assert.deepEqual(computeJobLogLines(null), []);
      assert.deepEqual(
        computeJobLogLines({
          priorLines: ['Line A', 'Line A', '  '],
          initialLine: 'Line B',
          serverLines: ['Line B', 'Line B', 'Line C'],
          extraLines: ['Line C', 'Line D'],
        }),
        ['Line A', 'Line B', 'Line C', 'Line D'],
        'computeJobLogLines must deduplicate exact matches at initialLine/serverLines[0] and consecutive duplicates'
      );
      assert.deepEqual(
        computeJobLogLines({
          initialLine: 'Initiating cache cleanup…',
          serverLines: ['Clearing compiler & temp caches…', 'Refreshing environment state…'],
        }),
        ['Initiating cache cleanup…', 'Clearing compiler & temp caches…', 'Refreshing environment state…']
      );

      // 15b. Cached Tests badges (Running…, Pinned, Failed, Cached, Unverified), Pin/Unpin lightweight updates, Explorer links, Guide button, ticker teardown
      const nowMs = 1_700_000_000_000;
      const expFuture = new Date(nowMs + 95_000).toISOString();
      const finPast = new Date(nowMs - 505_000).toISOString();
      const baseSnap = {
        seq: 1,
        config: {
          state: 'active',
          ownershipMode: 'managed',
          volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
        },
        prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: true }, defenderAvailable: false },
        freeDriveLetters: ['R', 'Q'],
        scan: {
          mounted: true,
          totalBytes: 4e9,
          usedBytes: 5e6,
          freeBytes: 3.995e9,
          buildsBytes: 2e6,
          cachesBytes: 1e6,
          worktreesBytes: 2097152,
          compilerCacheBytes: 5e5,
          pioLibdepsBytes: 0,
          tempBytes: 5e5,
          testsBytes: 1e6,
          unlockedTestsBytes: 5e5,
          pluginsBytes: 1e6,
          otherBytes: 0,
          orphanCount: 0,
          hasUnresolvedTestLocks: false,
          testLocks: [
            { pid: 4242, kind: 'test', project: 'RunApp', userKey: 'u1', runDir: 'run-dir', running: true, pinned: false },
            { pid: null, kind: 'pin', project: 'PinApp', userKey: 'u1', runDir: 'pin-dir', running: false, pinned: true, pinnedAt: finPast },
          ],
          builds: [
            { projectKey: 'RepoA\\wt1', name: 'RepoA', worktreeId: 'wt1', stack: 'PlatformIO', bytes: 1e6, sourcePath: 'R:\\worktrees\\RepoA\\wt1', ramBuildRoot: 'R:\\builds\\RepoA\\wt1', hasManualGuide: true, locked: false, isOrphan: false, locks: [] },
            { projectKey: 'RepoB\\wt1', name: 'RepoB', worktreeId: 'wt1', stack: 'CMake', bytes: 1e6, sourcePath: 'C:\\Projects\\RepoB\\wt1', ramBuildRoot: 'R:\\builds\\RepoB\\wt1', hasManualGuide: false, locked: false, isOrphan: true, locks: [] },
          ],
          plugins: [
            { pluginName: 'esp-remote-serial', bytes: 1e6, path: 'R:\\plugins\\esp-remote-serial', locked: false, locks: [] },
          ],
          tests: [
            { runDir: 'run-dir', project: 'RunApp', path: 'R:\\tests\\u1\\run-dir', bytes: 2e5, isDirectory: true, locked: true, running: true, pinned: false, status: 'running', currentUser: true, locks: [{ pid: 4242, pinned: false }] },
            { runDir: 'pin-dir', project: 'PinApp', path: 'R:\\tests\\u1\\pin-dir', bytes: 2e5, isDirectory: true, locked: true, running: false, pinned: true, pinnedAt: finPast, status: 'pinned', currentUser: true, locks: [{ kind: 'pin', pinned: true }] },
            { runDir: 'fail-dir', project: 'FailApp', path: 'R:\\tests\\u1\\fail-dir', bytes: 2e5, isDirectory: true, locked: false, running: false, pinned: false, status: 'failed', exitCode: 2, finishedAt: finPast, expiresAt: expFuture, currentUser: true, locks: [] },
            { runDir: 'loose.log', project: 'loose.log', path: 'R:\\tests\\u1\\loose.log', bytes: 1e4, isDirectory: false, locked: false, running: false, pinned: false, status: 'cached', expiresAt: null, currentUser: true, locks: [] },
          ],
        },
      };

      const h = await createAppJsHarness({
        fakeTimers: true,
        embeddedAgy: false,
        initialSnap: baseSnap,
        actionHandler: async (payload, snap) => {
          if (payload.action === 'pin-test-run') {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                ok: true,
                state: {
                  ...snap,
                  seq: snap.seq + 1,
                  scan: {
                    ...snap.scan,
                    tests: snap.scan.tests.map((t) =>
                      t.runDir === payload.runDir ? { ...t, locked: true, pinned: true, status: 'pinned', retainStartedAt: null, expiresAt: null } : t
                    ),
                  },
                },
              }),
            };
          }
          if (payload.action === 'unpin-test-run') {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                ok: true,
                state: {
                  ...snap,
                  seq: snap.seq + 1,
                  scan: {
                    ...snap.scan,
                    tests: snap.scan.tests.map((t) =>
                      t.runDir === payload.runDir
                        ? { ...t, locked: false, pinned: false, status: 'failed', retainStartedAt: new Date(nowMs).toISOString(), expiresAt: new Date(nowMs + 600_000).toISOString() }
                        : t
                    ),
                  },
                },
              }),
            };
          }
          return null;
        },
      });
      h.setNow(nowMs);
      h.crb.applySnapshot({ ...baseSnap, seq: 2 });

      const badgeText = (row) => {
        const titleLine = row.children[0].children[0];
        return titleLine.children
          .filter((c) => {
            const cls = typeof c.className === 'string' ? c.className.split(/\s+/) : [];
            return cls.includes('summary-badge') || c.classList?.contains?.('summary-badge');
          })
          .map((c) => c.textContent);
      };

      assert.equal(h.getEl('volume-identity-badge').textContent, 'Managed (R:\\)');
      const testRows = h.getEl('tests-list').children;
      assert.deepEqual(badgeText(testRows[0]), ['Running…']);
      assert.deepEqual(badgeText(testRows[1]), ['Pinned']);
      assert.deepEqual(badgeText(testRows[2]), ['Failed']);
      assert.deepEqual(badgeText(testRows[3]), ['Cached']);

      // Delete is disabled on Running…, enabled on Pinned & Failed & loose file
      assert.equal(testRows[0].querySelector('[data-role="delete"]').disabled, true);
      assert.equal(testRows[1].querySelector('[data-role="delete"]').disabled, false, 'Delete must be enabled on own Pinned row');
      assert.equal(testRows[2].querySelector('[data-role="delete"]').disabled, false);
      assert.equal(testRows[3].querySelector('[data-role="delete"]').disabled, false);

      // Pin button visibility: only current-user non-running directories
      assert.equal(testRows[0].querySelector('[data-role="pin"]'), null);
      assert.ok(testRows[1].querySelector('[data-role="pin"]'));
      const failPinBtn = testRows[2].querySelector('[data-role="pin"]');
      assert.ok(failPinBtn);
      assert.equal(testRows[3].querySelector('[data-role="pin"]'), null, 'Loose file must not render Pin button');
      assert.match(failPinBtn.children[1].children[0].textContent, /^01:3[45]$/);
      assert.ok(
        Math.abs(Number(failPinBtn.style['--pin-progress']) - 95 / 600) < 0.01,
        `Initial progress without retainStartedAt must fall back to finishedAt (~0.1583), got ${failPinBtn.style['--pin-progress']}`
      );

      // Click Pin -> lightweight (no #dock-job-popover, no view lock, updates row to Pinned)
      await failPinBtn.dispatch('click');
      await new Promise((r) => setTimeout(r, 15));
      assert.equal(h.postedActions.at(-1).action, 'pin-test-run');
      assert.equal(h.getEl('dock-job-popover').classList.contains('hidden'), true, 'Pin must not open dock-job-popover');
      assert.equal(h.getEl('main-scroll').classList.contains('is-view-locked'), false);
      assert.deepEqual(badgeText(h.getEl('tests-list').children[2]), ['Pinned']);

      // Click Unpin -> restores full 10:00 countdown and resets --pin-progress to 1.0 despite preserving original finishedAt
      await h.getEl('tests-list').children[2].querySelector('[data-role="pin"]').dispatch('click');
      await new Promise((r) => setTimeout(r, 15));
      assert.equal(h.postedActions.at(-1).action, 'unpin-test-run');
      assert.equal(h.getEl('dock-job-popover').classList.contains('hidden'), true);
      const unpinnedRow = h.getEl('tests-list').children[2];
      assert.deepEqual(badgeText(unpinnedRow), ['Failed']);
      const unpinnedPinBtn = unpinnedRow.querySelector('[data-role="pin"]');
      assert.equal(unpinnedPinBtn.children[1].children[0].textContent, '10:00');
      assert.equal(
        Number(unpinnedPinBtn.style['--pin-progress']),
        1,
        `Unpinned progress bar must reset to 1.0, got ${unpinnedPinBtn.style['--pin-progress']}`
      );
      const failedBadgeAfterUnpin = unpinnedRow.children[0].children[0].children.find((c) => c.textContent === 'Failed');
      assert.match(failedBadgeAfterUnpin?.title || '', new RegExp(finPast.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')));

      // Worktrees usage segment & legend visibility
      assert.equal(h.getEl('seg-worktrees').classList.contains('hidden'), false, '#seg-worktrees must be visible when worktreesBytes > 0');
      assert.equal(
        h.getEl('usage-legend').children.some((item) => item.children?.[1]?.textContent === 'Worktrees: 2.0 MB'),
        true,
        '#usage-legend must display Worktrees: 2.0 MB'
      );

      // Explorer links across all 3 sections + clickable project-source subtitle link (orphans stay plain span)
      const buildLink = h.getEl('builds-list').children[0].querySelector('[data-readonly="1"]');
      const sourceLinkA = h.getEl('builds-list').children[0].querySelector('[data-role="open-source"]');
      const sourceLinkB = h.getEl('builds-list').children[1].querySelector('[data-role="open-source"]');
      const pluginLink = h.getEl('plugins-list').children[0].querySelector('[data-readonly="1"]');
      const testDirLink = h.getEl('tests-list').children[0].querySelector('[data-readonly="1"]');
      const looseNameEl = h.getEl('tests-list').children[3].children[0].children[0].children[0];
      assert.equal(buildLink?.tagName, 'BUTTON');
      assert.match(buildLink?.title || '', /Open cached build folder in Windows Explorer/);
      assert.equal(sourceLinkA?.tagName, 'A');
      assert.equal(sourceLinkA?.getAttribute('data-readonly'), '1');
      assert.equal(sourceLinkA?.textContent, 'R:\\worktrees\\RepoA\\wt1');
      assert.match(sourceLinkA?.title || '', /Open project folder in Windows Explorer/);
      assert.equal(sourceLinkB, null, 'Orphan build must not render clickable project-source link');
      assert.equal(pluginLink?.tagName, 'BUTTON');
      assert.equal(testDirLink?.tagName, 'BUTTON');
      assert.equal(looseNameEl?.tagName, 'SPAN', 'Loose test file must render plain span, not Explorer button');
      await buildLink.dispatch('click');
      await sourceLinkA.dispatch('click');
      await pluginLink.dispatch('click');
      await testDirLink.dispatch('click');
      assert.deepEqual(h.openFolderRequests, [
        { kind: 'build', projectKey: 'RepoA\\wt1' },
        { kind: 'project-source', projectKey: 'RepoA\\wt1' },
        { kind: 'plugin', pluginName: 'esp-remote-serial' },
        { kind: 'test', runDir: 'run-dir' },
      ]);

      // Guide button visibility (hasManualGuide: true only) & standalone revealInExplorer: true
      const guideBtnA = h.getEl('builds-list').children[0].querySelector('[data-role="guide"]');
      const guideBtnB = h.getEl('builds-list').children[1].querySelector('[data-role="guide"]');
      assert.ok(guideBtnA, 'Build with hasManualGuide=true must render Guide button');
      assert.equal(guideBtnA.getAttribute('data-readonly'), '1');
      assert.equal(guideBtnB, null, 'Build with hasManualGuide=false must omit Guide button');
      await guideBtnA.dispatch('click');
      await new Promise((r) => setTimeout(r, 15));
      assert.deepEqual(h.buildGuideRequests.at(-1), { projectKey: 'RepoA\\wt1', revealInExplorer: true });
      assert.equal(h.toggleAuxPaneCalls.length, 0);

      // Embedded AGY calls toggleAuxPane({ tabType: 'fileView', uri })
      const hEmb = await createAppJsHarness({ embeddedAgy: true, initialSnap: baseSnap });
      const guideEmbBtn = hEmb.getEl('builds-list').children[0].querySelector('[data-role="guide"]');
      await guideEmbBtn.dispatch('click');
      await new Promise((r) => setTimeout(r, 15));
      assert.deepEqual(hEmb.buildGuideRequests.at(-1), { projectKey: 'RepoA\\wt1' });
      assert.equal(hEmb.toggleAuxPaneCalls.length, 1);
      assert.equal(hEmb.toggleAuxPaneCalls[0].tabType, 'fileView');
      assert.match(hEmb.toggleAuxPaneCalls[0].uri, /^file:\/\/\/R:\/builds\/RepoA\/wt1\/Manual-Build-Guide\.md$/);
      hEmb.destroy();

      // #rebuild-modal with pin-only & hasUnresolvedTestLocks states
      await h.pushStream({
        ...baseSnap,
        seq: 10,
        scan: {
          ...baseSnap.scan,
          testLocks: [{ pid: null, kind: 'pin', project: 'PinOnly', userKey: 'u1', runDir: 'pin-dir', pinned: true, running: false }],
        },
      });
      assert.equal(h.getEl('status-badge').classList.contains('hidden'), true);
      await h.getEl('btn-settings').dispatch('click');
      h.getEl('set-drive').value = 'Q';
      await h.getEl('set-drive').dispatch('change');
      await h.getEl('btn-settings-apply').dispatch('click');
      assert.equal(h.getEl('rebuild-modal').classList.contains('hidden'), false);
      assert.match(h.getEl('rebuild-lock-blocker').textContent, /pinned test run 'PinOnly'/i);
      assert.equal(h.getEl('rebuild-lock-blocker').textContent.includes('PID'), false);
      assert.equal(h.getEl('btn-confirm-rebuild').disabled, true);

      await h.pushStream({
        ...baseSnap,
        seq: 11,
        scan: { ...baseSnap.scan, testLocks: [], hasUnresolvedTestLocks: true },
      });
      assert.match(h.getEl('rebuild-lock-blocker').textContent, /unresolved test lock/i);
      assert.equal(h.getEl('btn-confirm-rebuild').disabled, true);
      await h.getEl('btn-cancel-rebuild').dispatch('click');
      await h.getEl('btn-settings-reset').dispatch('click');
      await h.getEl('btn-settings-back').dispatch('click');

      // Ticker teardown checks: active -> state !== 'active', hidden pane, pagehide, and destroy()
      assert.ok(h.getActiveIntervalCount() >= 1, 'Countdown ticker must be active when unpinned countdown exists');
      await h.pushStream({ ...baseSnap, seq: 12, config: { ...baseSnap.config, state: 'unmounted' } });
      assert.equal(h.getActiveIntervalCount(), 0, 'Ticker must stop when state !== active');

      await h.pushStream({ ...baseSnap, seq: 13 });
      assert.ok(h.getActiveIntervalCount() >= 1);
      h.env.document.visibilityState = 'hidden';
      await h.dispatchDocEvent('visibilitychange');
      assert.equal(h.getActiveIntervalCount(), 0, 'Ticker must stop when pane is hidden');
      h.env.document.visibilityState = 'visible';
      await h.dispatchDocEvent('visibilitychange');
      assert.ok(h.getActiveIntervalCount() >= 1);

      await h.dispatchWindowEvent('pagehide');
      assert.equal(h.getActiveIntervalCount(), 0, 'Ticker must stop on pagehide');

      const hDestroy = await createAppJsHarness({ fakeTimers: true, initialSnap: baseSnap });
      assert.ok(hDestroy.getActiveIntervalCount() >= 1);
      hDestroy.destroy();
      assert.equal(hDestroy.getActiveIntervalCount(), 0, 'Ticker must stop on destroy()');
      h.destroy();
    },
  },

  {
    name: '19. Wave 1C P0-1: cold #view-loading frame-0, ui.seq advancement, 1x auto-retry, manual Retry & zero-spin /api/stream',
    fn: async () => {
      // 19a. UI harness: frame-0 #view-loading, ui.seq advancement on state: null, single-attempt #btn-loading-retry & #btn-refresh
      let stateCalls = 0;
      let retryMode = 'fail';
      const dormantSnap5 = {
        seq: 5,
        config: {
          state: 'dormant',
          ownershipMode: 'managed',
          volume: { driveLetter: null, sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
          build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupMinMB: 512, vmWarmupTargetMB: 2048, lowSpaceWarnPct: 10 },
        },
        prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '20260420' }, ccache: { installed: false }, defenderAvailable: false },
        detectedAimDisks: [],
        freeDriveLetters: ['Q'],
        recommendedDriveLetter: 'Q',
        scan: { mounted: false, builds: [], plugins: [], tests: [] },
      };

      const hCold = await createAppJsHarness({
        initialSnap: null,
        stateHandler: async () => {
          stateCalls += 1;
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              seq: 1,
              cached: true,
              pending: true,
              initialScanFailed: false,
              error: null,
              state: null,
            }),
          };
        },
        actionHandler: async (payload) => {
          if (payload.action === 'refresh') {
            if (retryMode === 'fail') {
              return {
                ok: false,
                status: 500,
                json: async () => ({ ok: false, error: 'Still offline' }),
              };
            }
            return {
              ok: true,
              status: 200,
              json: async () => ({ ok: true, seq: 5, state: dormantSnap5 }),
            };
          }
          return null;
        },
      });
      try {
        assert.ok(stateCalls >= 1, 'init() must invoke /api/state { cached: true }');
        assert.equal(hCold.crb.ui.seq, 1, 'ui.seq must advance on state: null /api/state response');
        assert.equal(hCold.getEl('view-loading').classList.contains('hidden'), false, '#view-loading must show on cold frame-0');
        assert.equal(hCold.getEl('view-dormant').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('view-active').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('loading-spinner').classList.contains('hidden'), false);
        assert.equal(hCold.getEl('loading-message').textContent, 'Scanning RAMDisk\u2026');
        assert.equal(hCold.getEl('loading-error').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('btn-loading-retry').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('btn-refresh').disabled, true, '#btn-refresh must stay disabled while cold scan is pending');

        // Push cold failure stream payload (state: null, initialScanFailed: true)
        await hCold.pushStream(null, {
          ok: true,
          seq: 2,
          changed: true,
          pending: false,
          initialScanFailed: true,
          error: 'Probe timed out',
          state: null,
        });
        assert.equal(hCold.crb.ui.seq, 2, 'ui.seq must advance on state: null /api/stream payload');
        assert.equal(hCold.getEl('loading-spinner').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('loading-message').textContent, 'Initial RAMDisk scan failed.');
        assert.equal(hCold.getEl('loading-error').classList.contains('hidden'), false);
        assert.equal(hCold.getEl('loading-error').textContent, 'Probe timed out');
        assert.equal(hCold.getEl('btn-loading-retry').classList.contains('hidden'), false);
        assert.equal(hCold.getEl('btn-loading-retry').disabled, false);
        assert.equal(hCold.getEl('btn-refresh').disabled, false, '#btn-refresh must re-enable when initialScanFailed is true');

        // Single-attempt manual retry via #btn-loading-retry fails cleanly without popping #dock-job-popover
        await hCold.getEl('btn-loading-retry').dispatch('click');
        await new Promise((r) => setTimeout(r, 20));
        assert.equal(hCold.postedActions.length, 1);
        assert.equal(hCold.postedActions[0].action, 'refresh');
        assert.equal(hCold.getEl('dock-job-popover').classList.contains('hidden'), true, 'Cold retry failure must not open #dock-job-popover');
        assert.equal(hCold.getEl('loading-error').textContent, 'Still offline');
        assert.equal(hCold.getEl('btn-loading-retry').disabled, false);
        assert.equal(hCold.getEl('btn-refresh').disabled, false);

        // Manual retry via #btn-refresh while ui.snapshot === null succeeds and transitions to dormant
        retryMode = 'ok';
        await hCold.getEl('btn-refresh').dispatch('click');
        await new Promise((r) => setTimeout(r, 20));
        assert.equal(hCold.postedActions.length, 2);
        assert.equal(hCold.postedActions[1].action, 'refresh');
        assert.equal(hCold.crb.ui.seq, 5);
        assert.equal(hCold.getEl('view-loading').classList.contains('hidden'), true);
        assert.equal(hCold.getEl('view-dormant').classList.contains('hidden'), false);
        assert.equal(hCold.getEl('btn-refresh').disabled, false);
      } finally {
        hCold.destroy();
      }

      // 19b. Live manager: waitMs: 0 cold state: null without extra detect-env, zero-spin unseeded stream, 1x boot auto-retry & single-attempt manual Retry
      const coldRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-cold-boot-'));
      try {
        const appDataA = path.join(coldRoot, 'appA');
        const elevDataA = path.join(coldRoot, 'elevA');
        fs.mkdirSync(appDataA, { recursive: true });
        fs.mkdirSync(elevDataA, { recursive: true });

        let probeCallsA = 0;
        let releaseAttempt1 = null;
        const attempt1Started = new Promise((resolve) => {
          releaseAttempt1 = resolve;
        });
        let unblockAttempt1 = null;
        const attempt1Gate = new Promise((resolve) => {
          unblockAttempt1 = resolve;
        });
        let failModeA = true;

        const mgrA = await startManager({
          appDataDir: appDataA,
          elevatedDataDir: elevDataA,
          webPort: 0,
          uiToken: 'tok-cold-a',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: false,
          initialScanRetryDelayMs: 60,
          backgroundRefreshCooldownMs: 5000,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => ({ held: false }),
          probeSystem: async () => {
            probeCallsA += 1;
            if (probeCallsA === 1) {
              releaseAttempt1();
              await attempt1Gate;
            }
            if (failModeA) {
              throw new Error('cold probe boom');
            }
            return {
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [],
              defenderAvailable: false,
              freeDriveLetters: ['Q'],
              recommendedDriveLetter: 'Q',
            };
          },
        });
        try {
          await attempt1Started;
          const htmlRes = await fetch(`http://127.0.0.1:${mgrA.webPort}/`, {
            headers: { 'x-sidecar-token': 'tok-cold-a' },
          });
          const htmlTxt = await htmlRes.text();
          assert.equal(htmlTxt.includes('id="crb-initial-state"'), false, 'Cold GET / must omit #crb-initial-state');

          const cachedPending = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(cachedPending.pending, true);
          assert.equal(cachedPending.state, null);
          assert.equal(cachedPending.seq, 1);

          // waitMs: 0 cold /api/stream must return state: null immediately without spawning detect-env
          const streamZero = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/stream`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ sinceSeq: 0, waitMs: 0 }),
          }).then((r) => r.json());
          assert.equal(streamZero.pending, true);
          assert.equal(streamZero.state, null);
          assert.equal(probeCallsA, 1, 'waitMs: 0 cold /api/stream must not spawn extra detect-env');

          // Unseeded cold pending /api/stream (sinceSeq: 0, seq === 1) must wait instead of spinning
          const tWait0 = Date.now();
          const streamWait = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/stream`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ sinceSeq: 0, waitMs: 180 }),
          }).then((r) => r.json());
          const elapsedWait = Date.now() - tWait0;
          assert.ok(elapsedWait >= 140, `Expected unseeded cold /api/stream to wait ~180ms without spinning, took ${elapsedWait}ms`);
          assert.equal(streamWait.pending, true);
          assert.equal(streamWait.state, null);

          // Release attempt 1 -> fails, sleeps 60ms, runs 1x auto-retry (attempt 2), fails -> initialScanFailed: true
          unblockAttempt1();
          await mgrA.initialScanPromise;
          assert.equal(probeCallsA, 2, 'Boot auto-retry must execute exactly 1 initial + 1 retry attempt');

          const cachedFailed = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/state`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ cached: true }),
          }).then((r) => r.json());
          assert.equal(cachedFailed.pending, false);
          assert.equal(cachedFailed.initialScanFailed, true);
          assert.equal(cachedFailed.error, 'cold probe boom');
          assert.equal(cachedFailed.state, null);
          assert.equal(cachedFailed.seq, 2);

          // Single-attempt manual Retry that fails must only invoke 1 probe (no auto-retry) and return HTTP 500
          const failRetryResp = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/action`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ action: 'refresh' }),
          });
          assert.equal(failRetryResp.status, 500);
          assert.equal(probeCallsA, 3, 'Manual Retry must attempt exactly 1 probe without auto-retry');

          // Subsequent manual Retry succeeds
          failModeA = false;
          const okRetryResp = await fetch(`http://127.0.0.1:${mgrA.webPort}/api/action`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-a' },
            body: JSON.stringify({ action: 'refresh' }),
          });
          assert.equal(okRetryResp.status, 200);
          const okRetryJson = await okRetryResp.json();
          assert.equal(okRetryJson.state.config.state, 'dormant');
          assert.equal(probeCallsA, 4);
        } finally {
          unblockAttempt1?.();
          await mgrA.close();
        }

        // 19c. Mid-backoff cancellation: manual Retry wakes 5000ms retry sleep immediately
        const appDataB = path.join(coldRoot, 'appB');
        const elevDataB = path.join(coldRoot, 'elevB');
        fs.mkdirSync(appDataB, { recursive: true });
        fs.mkdirSync(elevDataB, { recursive: true });
        let probeCallsB = 0;
        const mgrB = await startManager({
          appDataDir: appDataB,
          elevatedDataDir: elevDataB,
          webPort: 0,
          uiToken: 'tok-cold-b',
          skipAclHardening: true,
          disableAdvisoryFetch: true,
          skipExplorerRefresh: true,
          useInProcessMutexOnly: true,
          registerSignalHandlers: false,
          disableAutoScan: false,
          initialScanRetryDelayMs: 5000,
          backgroundRefreshCooldownMs: 5000,
          detectCcacheInfo: async () => ({ installed: false, path: null, version: null, source: null }),
          probeProvisionerMutex: async () => ({ held: false }),
          probeSystem: async () => {
            probeCallsB += 1;
            if (probeCallsB === 1) {
              throw new Error('transient attempt 1');
            }
            return {
              aimToolkit: { installed: true, version: '20260420', rebootPending: false },
              aimDisks: [],
              defenderAvailable: false,
              freeDriveLetters: ['Q'],
              recommendedDriveLetter: 'Q',
            };
          },
        });
        try {
          for (let i = 0; i < 40 && probeCallsB < 1; i++) {
            await new Promise((r) => setTimeout(r, 20));
          }
          assert.equal(probeCallsB, 1);
          await new Promise((r) => setTimeout(r, 40));

          const tWake0 = Date.now();
          const wakeResp = await fetch(`http://127.0.0.1:${mgrB.webPort}/api/action`, {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'tok-cold-b' },
            body: JSON.stringify({ action: 'refresh' }),
          });
          const wakeElapsed = Date.now() - tWake0;
          assert.equal(wakeResp.status, 200);
          const wakeJson = await wakeResp.json();
          assert.equal(wakeJson.state.config.state, 'dormant');
          assert.equal(probeCallsB, 2, 'Manual Retry mid-backoff must join activeColdScanPromise and run Attempt 2 once');
          assert.ok(wakeElapsed < 2000, `Manual Retry must cancel 5000ms backoff immediately (took ${wakeElapsed}ms)`);
        } finally {
          await mgrB.close();
        }
      } finally {
        deleteDirectorySafe(coldRoot);
      }
    },
  },
], { salt: 'crb-sidecar-ui' });
