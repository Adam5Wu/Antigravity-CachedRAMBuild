import { DELAYED_PROGRESS_MS, ELEV_INSTALL_URL, formatBytesMB } from './state.js';

/*
 * Cached RAM Build Side Pane — View Rendering & Snapshot Application.
 */

const DEFAULT_TEST_RETAIN_MS = 600_000;

function formatCountdownMmSs(remainingMs) {
  const totalSec = Math.max(0, Math.ceil(remainingMs / 1000));
  const mins = Math.floor(totalSec / 60);
  const secs = totalSec % 60;
  return `${String(mins).padStart(2, '0')}:${String(secs).padStart(2, '0')}`;
}

function formatRamRootDisplay(cfg) {
  const dl = String(cfg?.volume?.driveLetter || '').trim().toUpperCase() || '?';
  const sub = String(cfg?.build?.rootSubfolder || '').trim().replace(/\//g, '\\').replace(/^\\+|\\+$/g, '');
  return {
    driveLetter: dl,
    subfolder: sub,
    hasSubfolder: sub.length > 0,
    ramRoot: sub ? `${dl}:\\${sub}\\` : `${dl}:\\`,
  };
}

function applyOwnershipBadge(el, cfg, { includePath = false } = {}) {
  if (!el) return;
  const isAdopted = cfg?.ownershipMode === 'adopted';
  const modeLabel = isAdopted ? 'Adopted' : 'Managed';
  const { driveLetter, hasSubfolder, ramRoot } = formatRamRootDisplay(cfg);
  el.className = `summary-badge ${isAdopted ? 'info' : 'live'}`;
  if (includePath) {
    el.classList.add('volume-identity-badge');
    el.textContent = `${modeLabel} (${ramRoot})`;
    el.title = hasSubfolder
      ? `CRB root: ${ramRoot} · usage covers full ${driveLetter}:\\ volume`
      : `${modeLabel} RAMDisk at ${ramRoot}`;
  } else {
    el.textContent = modeLabel;
    el.title = isAdopted ? 'Adopted RAMDisk (safe mode)' : 'Managed RAMDisk';
  }
  el.classList.remove('hidden');
}

export function createRenderController(state, dock, modals, settings) {
  const { doc, $, ui, env, win, now, apiPostJson, handleTwoClickConfirm } = state;
  const {
    isViewLocked,
    syncViewLockUi,
    clearPersistentDockError,
    failJobProgress,
    showCompactSuccessNotice,
    syncJobProgressView,
    runOperation,
  } = dock;
  const { setRebuildConfirmOpen, refreshRebuildModalLocks, syncRebuildConfirmButtonState } = modals;
  const { populateSettingsFromSnapshot } = settings;

  const setIntervalFn = env?.setInterval || globalThis.setInterval;
  const clearIntervalFn = env?.clearInterval || globalThis.clearInterval;
  let countdownEntries = [];
  let countdownIntervalId = null;

  function updateSingleCountdown(entry, nowMs) {
    const remainingMs = Math.max(0, entry.expiresAtMs - nowMs);
    const ratio = entry.totalMs > 0 ? Math.max(0, Math.min(1, remainingMs / entry.totalMs)) : 0;
    entry.idleSpan.textContent = formatCountdownMmSs(remainingMs);
    if (typeof entry.btn.style?.setProperty === 'function') {
      entry.btn.style.setProperty('--pin-progress', ratio.toFixed(4));
    }
  }

  function stopTestCountdownTicker() {
    if (countdownIntervalId !== null) {
      clearIntervalFn(countdownIntervalId);
      countdownIntervalId = null;
    }
  }

  function tickTestCountdowns() {
    if (
      !ui.paneVisible ||
      ui.settingsOpen ||
      ui.snapshot?.config?.state !== 'active' ||
      countdownEntries.length === 0
    ) {
      stopTestCountdownTicker();
      return;
    }
    const nowMs = now();
    for (const entry of countdownEntries) {
      updateSingleCountdown(entry, nowMs);
    }
  }

  function syncTestCountdownTicker() {
    const shouldRun = Boolean(
      ui.paneVisible &&
      !ui.settingsOpen &&
      ui.snapshot?.config?.state === 'active' &&
      countdownEntries.length > 0
    );
    if (!shouldRun) {
      stopTestCountdownTicker();
      return;
    }
    tickTestCountdowns();
    if (countdownIntervalId === null) {
      countdownIntervalId = setIntervalFn(tickTestCountdowns, 1000);
    }
  }

  async function openFolder(payload) {
    try {
      await apiPostJson('/api/open-folder', payload);
    } catch (err) {
      failJobProgress({
        title: 'Failed to Open Folder',
        message: err?.message || 'Unable to open folder in Windows Explorer.',
        persistent: false,
      });
    }
  }

  async function openBuildGuide(build) {
    if (!build?.projectKey) return;
    const isEmbeddedAgy = Boolean(
      win &&
      win.parent &&
      win.parent !== win &&
      typeof win?.sidecar?.ui?.toggleAuxPane === 'function'
    );
    try {
      if (isEmbeddedAgy) {
        const res = await apiPostJson('/api/build-guide', { projectKey: build.projectKey });
        if (res?.uri) {
          win.sidecar.ui.toggleAuxPane({ tabType: 'fileView', uri: res.uri });
        } else {
          failJobProgress({
            title: 'Failed to Open Build Guide',
            message: 'Manual Build Guide URI was not returned.',
            persistent: false,
          });
        }
        return;
      }
      const res = await apiPostJson('/api/build-guide', {
        projectKey: build.projectKey,
        revealInExplorer: true,
      });
      const buildLabel = build.worktreeId ? `${build.name} / ${build.worktreeId}` : (build.name || build.projectKey);
      showCompactSuccessNotice({
        title: 'Manual Build Guide',
        message: res?.title
          ? `Revealed ${res.title} (${buildLabel}) in Windows Explorer.`
          : `Revealed Manual-Build-Guide.md for ${buildLabel} in Windows Explorer.`,
      });
    } catch (err) {
      failJobProgress({
        title: 'Failed to Open Build Guide',
        message: err?.message || 'Unable to open Manual Build Guide.',
        persistent: false,
      });
    }
  }

  function makeExplorerNameEl(labelText, { canOpen, tooltip, actionHint = 'Open in Windows Explorer', payload } = {}) {
    if (canOpen) {
      const btn = doc.createElement('button');
      btn.type = 'button';
      btn.className = 'item-name item-name-link';
      btn.dataset.readonly = '1';
      btn.setAttribute('data-readonly', '1');
      btn.textContent = labelText;
      btn.title = tooltip ? `${tooltip}\n${actionHint}` : actionHint;
      btn.addEventListener('click', () => {
        openFolder(payload);
      });
      return btn;
    }
    const span = doc.createElement('span');
    span.className = 'item-name';
    span.textContent = labelText;
    if (tooltip) span.title = tooltip;
    return span;
  }

  function renderPrereqs(snap) {
    const elevRow = $('prereq-elev-row');
    const autoList = $('prereq-auto-list');
    const rem = $('prereq-remediation');
    const elev = snap.prerequisites?.elevatedExec || {};
    const aim = snap.prerequisites?.aimToolkit || {};
    const cc = snap.prerequisites?.ccache || {};
    const hasDetectedDisk = (snap.detectedAimDisks || []).length > 0;

    if (elevRow) {
      elevRow.innerHTML = '';
      const spanName = doc.createElement('span');
      spanName.textContent = 'Elevated Execution (elevated-exec)';
      const badge = doc.createElement('span');
      badge.className = `summary-badge ${elev.ready ? 'live' : 'warn'}`;
      badge.textContent =
        elev.status === 'ready'
          ? 'Ready'
          : elev.status === 'sidecar_stopped'
            ? 'Sidecar Stopped'
            : elev.status === 'runner_not_installed'
              ? 'Runner Missing'
              : elev.status === 'protocol_unsupported'
                ? 'Update Required'
                : 'Manual Setup Required';
      elevRow.append(spanName, badge);
    }

    if (rem) {
      rem.innerHTML = '';
      if (elev.ready) {
        rem.classList.add('hidden');
      } else {
        const makeLink = (label, url) => {
          const a = doc.createElement('a');
          a.className = 'inline-link';
          a.href = url;
          a.target = '_blank';
          a.rel = 'noopener noreferrer';
          a.textContent = label;
          return a;
        };
        const line = doc.createElement('div');
        if (elev.status === 'protocol_unsupported') {
          rem.className = hasDetectedDisk ? 'callout info' : 'callout warn';
          const detVer = elev.detectedProtocolVersion;
          const msg = elev.remediation || 'Elevated Execution IPC protocol version is unsupported.';
          if (hasDetectedDisk) {
            line.append('Zero-UAC adoption works without it. ', msg);
          } else {
            line.append(msg);
          }
          if (detVer === null || detVer === undefined || detVer < 2) {
            line.append(' ', makeLink('Update Elevated Execution \u2197', ELEV_INSTALL_URL));
          }
        } else if (hasDetectedDisk && (elev.status === 'not_installed' || elev.status === 'runner_not_installed')) {
          rem.className = 'callout info';
          line.append(
            'Zero-UAC adoption works without it. To create or manage a volume, ',
            makeLink(
              elev.status === 'runner_not_installed' ? 'install runner here \u2197' : 'install extension here \u2197',
              ELEV_INSTALL_URL
            ),
            '.'
          );
        } else if (elev.status === 'not_installed') {
          rem.className = 'callout warn';
          line.append('Required to create or manage a RAMDisk. ', makeLink('Install extension here \u2197', ELEV_INSTALL_URL));
        } else if (elev.status === 'runner_not_installed') {
          rem.className = 'callout warn';
          line.append('High-IL runner missing. ', makeLink('Install runner here \u2197', ELEV_INSTALL_URL));
        } else {
          rem.className = 'callout warn';
          line.textContent = 'Broker is stopped \u2014 open the Elevated Execution panel to start it.';
        }
        rem.appendChild(line);
        rem.classList.remove('hidden');
      }
    }

    if (autoList) {
      autoList.innerHTML = '';
      const targetVer = aim.updateTargetVersion;
      const targetPinned = Boolean(aim.updateTargetPinned);
      const autoRows = [
        {
          name: 'AIM Toolkit',
          text: aim.installed
            ? aim.updateAvailable
              ? `${aim.installedVersion} \u2192 ${targetVer}${targetPinned ? ' (verified)' : ''}`
              : `${aim.installedVersion || 'Installed'}`
            : 'will auto-install',
          cls: aim.installed ? 'live' : 'info',
          title: aim.installed
            ? aim.updateAvailable
              ? `Installed ${aim.installedVersion}, update target ${targetVer}${targetPinned ? ' (verified)' : ' (latest unverified)'}`
              : `Installed (${aim.installedVersion || 'detected'})`
            : 'Downloads and installs the verified release automatically from SourceForge',
        },
        {
          name: 'ccache',
          text: cc.installed ? `${cc.version || 'Installed'}` : 'will auto-install',
          cls: cc.installed ? 'live' : 'info',
          title: cc.installed
            ? `${cc.version || 'ready'} (${cc.source || 'detected'})${cc.path ? ` \u00b7 ${cc.path}` : ''}`
            : 'Installs automatically in user space (Scoop / portable zip)',
        },
      ];
      for (const r of autoRows) {
        const div = doc.createElement('div');
        div.className = 'prereq-row';
        const spanName = doc.createElement('span');
        spanName.textContent = r.name;
        const badge = doc.createElement('span');
        badge.className = `summary-badge ${r.cls}`;
        badge.textContent = r.text;
        badge.title = r.title;
        div.append(spanName, badge);
        autoList.appendChild(div);
      }
    }

    const updateRow = $('dormant-update-aim-row');
    if (aim.installed && aim.updateAvailable) {
      updateRow.classList.remove('hidden');
      const targetVer = aim.updateTargetVersion;
      const targetPinned = Boolean(aim.updateTargetPinned);
      $('dormant-update-aim-label').textContent = `Update AIM Toolkit (${aim.installedVersion} \u2192 ${targetVer}${targetPinned ? ' (verified)' : ''}, reboot may be required)`;
    } else {
      updateRow.classList.add('hidden');
      $('dormant-update-aim').checked = false;
    }
  }

  function renderPluginUpdateBanner(snap) {
    const banner = $('plugin-update-banner');
    if (!banner) return;
    const advisory = snap?.pluginUpdateAdvisory;
    if (!advisory || !advisory.available) {
      banner.classList.add('hidden', 'callout', 'info', 'plugin-update-banner');
      banner.classList.remove('warn', 'error', 'is-compatible', 'is-incompatible-schema');
      banner.setAttribute('role', 'status');
      banner.textContent = '';
      return;
    }
    const latestTag = String(advisory.latestTag || '').trim() || 'update';
    const rawCur = String(advisory.currentVersion || '').trim();
    const curVerText = rawCur ? (rawCur.startsWith('v') ? rawCur : `v${rawCur}`) : 'the current version';
    banner.classList.remove('hidden');
    banner.classList.add('callout', 'plugin-update-banner');
    if (advisory.schemaCompatible) {
      banner.classList.add('info', 'is-compatible');
      banner.classList.remove('warn', 'error', 'is-incompatible-schema');
      banner.setAttribute('role', 'status');
      banner.textContent = `Cached RAM Build ${latestTag} is available (you are on ${curVerText}). Verified AIM catalog updates continue to sync automatically.`;
    } else {
      banner.classList.add('warn', 'is-incompatible-schema');
      banner.classList.remove('info', 'error', 'is-compatible');
      banner.setAttribute('role', 'alert');
      banner.textContent = `Cached RAM Build ${latestTag} is available with a newer catalog format. Update the CRB plugin to resume verified AIM catalog updates.`;
    }
  }

  function populateDormantAimSourceOptions(snap) {
    const sel = $('inst-aim-source');
    if (!sel) return;
    const aim = snap?.prerequisites?.aimToolkit || {};
    const pinnedVer = aim.pinnedVersion || '';
    const pinnedLabel = pinnedVer ? `v${pinnedVer}` : 'release';
    const latestVer = aim.latestVersion || null;
    const pinnedMismatch = Boolean(aim.pinnedUpstreamMismatch);
    const hasUnpinnedLatest = Boolean((latestVer && latestVer !== pinnedVer) || pinnedMismatch);
    const prevVal = sel.value || 'pinned';

    const options = [
      {
        value: 'pinned',
        label: pinnedMismatch
          ? `Verified ${pinnedLabel} (changed on SourceForge)`
          : latestVer && pinnedVer && latestVer === pinnedVer
            ? `Verified ${pinnedLabel} (Recommended \u00b7 latest)`
            : `Verified ${pinnedLabel} (Recommended)`,
      },
    ];
    if (hasUnpinnedLatest) {
      const latestLabel = latestVer ? `v${latestVer}` : 'release';
      options.push({
        value: 'latest',
        label: pinnedMismatch
          ? `Latest ${latestLabel} (re-uploaded, unverified)`
          : `Latest ${latestLabel} (unverified)`,
      });
    }
    options.push({
      value: 'local',
      label: 'Local .zip or .cab file',
    });

    sel.innerHTML = '';
    for (const optDef of options) {
      const opt = doc.createElement('option');
      opt.value = optDef.value;
      opt.textContent = optDef.label;
      sel.appendChild(opt);
    }
    sel.value = options.some((o) => o.value === prevVal) ? prevVal : 'pinned';
  }

  function syncDormantAimSourceUi(snap = ui.snapshot) {
    const aimSource = $('inst-aim-source')?.value || 'pinned';
    const aim = snap?.prerequisites?.aimToolkit || {};
    const pinnedVer = aim.pinnedVersion || '';
    const latestVer = aim.latestVersion || null;
    const pinnedMismatch = Boolean(aim.pinnedUpstreamMismatch);
    $('inst-local-aim-wrap')?.classList.toggle('hidden', aimSource !== 'local');
    const warnEl = $('inst-aim-source-warning');
    if (warnEl) {
      if (aimSource === 'local') {
        warnEl.classList.remove('hidden');
        warnEl.textContent =
          'Local installers are not pre-verified. Official driver signatures are still checked before install.';
      } else if (aimSource === 'latest') {
        warnEl.classList.remove('hidden');
        warnEl.textContent = pinnedMismatch
          ? `SourceForge replaced ${latestVer ? `v${latestVer}` : 'the release'} with a different file. Official driver signatures are still checked before install.`
          : latestVer
            ? pinnedVer
              ? `v${latestVer} is newer than our verified v${pinnedVer} release. Official driver signatures are still checked before install.`
              : `v${latestVer} is not pre-verified. Official driver signatures are still checked before install.`
            : pinnedVer
              ? `Releases newer than v${pinnedVer} are not pre-verified. Official driver signatures are still checked before install.`
              : 'Latest release is not pre-verified. Official driver signatures are still checked before install.';
      } else if (pinnedMismatch) {
        warnEl.classList.remove('hidden');
        warnEl.textContent = pinnedVer
          ? `SourceForge changed the file for v${pinnedVer}. If a download is needed, Install will ask before using the updated release.`
          : 'SourceForge changed the file for the verified release. If a download is needed, Install will ask before using the updated release.';
      } else {
        warnEl.classList.add('hidden');
        warnEl.textContent = '';
      }
    }
  }

  function renderDormant(snap) {
    renderPrereqs(snap);
    const disks = snap.detectedAimDisks || [];
    const adoptCard = $('adopt-card');
    const installCard = $('install-form-card');

    if (disks.length > 0) {
      adoptCard.classList.remove('hidden');
      const selRow = $('adopt-disk-select-row');
      const sel = $('adopt-disk-select');
      const prevVal = sel.value;
      sel.innerHTML = '';
      for (const d of disks) {
        const opt = doc.createElement('option');
        opt.value = d.driveLetter;
        opt.textContent = `${d.driveLetter}:\\ — ${d.sizeGB} GB ${d.dynamic ? 'Dynamic' : 'Static'} (${d.label})`;
        sel.appendChild(opt);
      }
      if (prevVal && disks.some((d) => d.driveLetter === prevVal)) sel.value = prevVal;
      selRow.classList.toggle('hidden', disks.length <= 1);

      const selected = disks.find((d) => d.driveLetter === sel.value) || disks[0];
      $('adopt-disk-summary').textContent = `${selected.driveLetter}:\\ · ${selected.sizeGB} GB (${selected.dynamic ? 'Dynamic' : 'Static'}) · Label: ${selected.label} · Free: ${formatBytesMB(selected.freeBytes)}`;
      $('btn-adopt-disk').textContent = `Adopt ${selected.driveLetter}:\\`;
      const adoptSubEl = $('adopt-root-subfolder');
      if (!adoptSubEl.dataset.userEdited) {
        adoptSubEl.value = typeof selected.suggestedRootSubfolder === 'string' ? selected.suggestedRootSubfolder : '';
      }
      installCard.classList.toggle('hidden', !ui.forceCreateNewForm);
    } else {
      adoptCard.classList.add('hidden');
      installCard.classList.remove('hidden');
    }

    const driveSel = $('inst-drive');
    const prevDrive = driveSel.value;
    const sortedFreeLetters = [...(snap.freeDriveLetters || ['R'])].sort();
    driveSel.innerHTML = '';
    for (const ltr of sortedFreeLetters) {
      const opt = doc.createElement('option');
      opt.value = ltr;
      opt.textContent = `${ltr}:`;
      driveSel.appendChild(opt);
    }
    if (prevDrive && sortedFreeLetters.includes(prevDrive)) {
      driveSel.value = prevDrive;
    } else if (snap.recommendedDriveLetter) {
      driveSel.value = snap.recommendedDriveLetter;
    }

    if (!$('inst-size').dataset.userEdited) {
      $('inst-size').value = String(snap.recommendedSizeGB || 4);
    }

    const dynChecked = $('inst-dynamic').checked;
    const capNote = $('inst-static-cap-note');
    if (!dynChecked) {
      capNote.textContent = `Static allocation cap based on available virtual commit: max ${snap.maxStaticSizeGB} GB.`;
      capNote.classList.remove('hidden');
    } else {
      capNote.classList.add('hidden');
    }

    const defAvail = Boolean(snap.prerequisites?.defenderAvailable);
    $('inst-defender-wrap').classList.toggle('hidden', !defAvail);
    $('inst-defender-absent').classList.toggle('hidden', defAvail);
    if (!defAvail) {
      $('inst-defender-absent').textContent = 'Windows Defender is not installed on this system; exclusion step will be skipped.';
    }

    const cc = snap.prerequisites?.ccache || {};
    const ccChk = $('inst-ccache');
    const ccLabel = $('inst-ccache-label');
    const ccPathNote = $('inst-ccache-path-note');
    if (cc.installed) {
      ccChk.checked = true;
      ccChk.disabled = true;
      ccLabel.textContent = `Install ccache (already installed — ${cc.version || 'ready'}, ${cc.source})`;
      ccPathNote.textContent = cc.path || '';
      ccPathNote.classList.toggle('hidden', !cc.path);
      $('ccache-tradeoff-callout').classList.add('hidden');
    } else {
      ccChk.disabled = false;
      ccLabel.textContent = 'Install ccache (user-space via Scoop / portable zip)';
      ccPathNote.classList.add('hidden');
      $('ccache-tradeoff-callout').classList.toggle('hidden', ccChk.checked);
    }

    const elevReady = Boolean(snap.prerequisites?.elevatedExec?.ready);
    $('btn-install').disabled = !elevReady || Boolean(snap.activeJob);
    populateDormantAimSourceOptions(snap);
    syncDormantAimSourceUi(snap);
  }

  function renderActiveDashboard(snap) {
    const scan = snap.scan || {};
    const total = Math.max(1, Number(scan.totalBytes || 0));
    const buildsB = Number(scan.buildsBytes || 0);
    const cachesB = Number(scan.cachesBytes || 0);
    const worktreesB = Number(scan.worktreesBytes || 0);
    const pluginsB = Number(scan.pluginsBytes || 0);
    const testsB = Number(scan.testsBytes || 0);
    const otherB = Number(scan.otherBytes || 0);
    const freeB = Number(scan.freeBytes || 0);
    const testLocks = Array.isArray(scan.testLocks) ? scan.testLocks : [];

    applyOwnershipBadge($('volume-identity-badge'), snap.config, { includePath: true });

    $('usage-summary-text').textContent = `${formatBytesMB(scan.usedBytes)} / ${formatBytesMB(scan.totalBytes)}`;
    const pct = (b) => `${Math.max(0, Math.min(100, (b / total) * 100)).toFixed(2)}%`;

    $('seg-builds').style.width = pct(buildsB);
    $('seg-caches').style.width = pct(cachesB);
    const segWorktrees = $('seg-worktrees');
    if (segWorktrees) {
      segWorktrees.style.width = pct(worktreesB);
      segWorktrees.classList.toggle('hidden', worktreesB <= 0);
    }
    $('seg-plugins').style.width = pct(pluginsB);
    $('seg-plugins').classList.toggle('hidden', pluginsB <= 0);
    const segTests = $('seg-tests');
    if (segTests) {
      segTests.style.width = pct(testsB);
      segTests.classList.toggle('hidden', testsB <= 0);
    }
    $('seg-other').style.width = pct(otherB);
    $('seg-other').classList.toggle('hidden', otherB <= 0);

    const legend = $('usage-legend');
    legend.innerHTML = '';
    const legItems = [
      { cls: 'builds', label: `Cached Builds: ${formatBytesMB(buildsB)}`, show: true },
      { cls: 'caches', label: `Shared Caches: ${formatBytesMB(cachesB)}`, show: true },
      { cls: 'worktrees', label: `Worktrees: ${formatBytesMB(worktreesB)}`, show: worktreesB > 0 },
      { cls: 'plugins', label: `Plugin Data: ${formatBytesMB(pluginsB)}`, show: pluginsB > 0 },
      { cls: 'tests', label: `Test Runs: ${formatBytesMB(testsB)}`, show: testsB > 0 || testLocks.length > 0 },
      { cls: 'other', label: `Other / External: ${formatBytesMB(otherB)}`, show: otherB > 0 },
      { cls: 'free', label: `Free: ${formatBytesMB(freeB)}`, show: true },
    ];
    for (const item of legItems) {
      if (!item.show) continue;
      const span = doc.createElement('span');
      span.className = 'legend-item';
      const dot = doc.createElement('span');
      dot.className = `legend-dot ${item.cls}`;
      const txt = doc.createElement('span');
      txt.textContent = item.label;
      span.append(dot, txt);
      legend.appendChild(span);
    }

    const lowWarnPct = Number(snap.config?.build?.lowSpaceWarnPct ?? 10);
    const rawTotalBytes = Number(scan.totalBytes || 0);
    const freePct = rawTotalBytes > 0 ? (freeB / rawTotalBytes) * 100 : 100;
    const lowWarnEl = $('low-space-warn');
    if (scan.mounted && rawTotalBytes > 0 && Number.isFinite(lowWarnPct) && lowWarnPct > 0 && freePct < lowWarnPct) {
      lowWarnEl.textContent = `Low free space on RAMDisk: ${formatBytesMB(freeB)} remaining (${freePct.toFixed(1)}% free, threshold ${lowWarnPct}%).`;
      lowWarnEl.classList.remove('hidden');
    } else {
      lowWarnEl.classList.add('hidden');
    }

    const cs = scan.ccacheStats;
    const hitStr = cs && cs.hitRate != null ? `${cs.hitRate}%` : '—';
    const maxMb = snap.config?.build?.ccacheMaxSizeMB || 2048;
    const usedMb = cs ? cs.cacheSizeMB : 0;
    $('ccache-stats-line').textContent = `Cache: ${usedMb} MB / ${maxMb} MB · Hit rate: ${hitStr}`;

    const builds = scan.builds || [];
    const anyBuildLocked = builds.some((b) => b.locked);
    const compilerTempBytes = Number(scan.compilerCacheBytes || 0) + Number(scan.tempBytes || 0);
    const unlockedTestsB = Number(scan.unlockedTestsBytes || 0);
    $('btn-clear-caches').disabled = (compilerTempBytes === 0 && unlockedTestsB === 0) || anyBuildLocked;

    const orphanCount = Number(scan.orphanCount || 0);
    const pruneBtn = $('btn-prune-orphans');
    pruneBtn.classList.toggle('hidden', orphanCount === 0);
    pruneBtn.disabled = builds.some((b) => b.isOrphan && b.locked);
    pruneBtn.textContent = `Prune Orphans (${orphanCount})`;

    $('builds-count-badge').textContent = String(builds.length);
    const buildsList = $('builds-list');
    buildsList.innerHTML = '';
    $('builds-empty').classList.toggle('hidden', builds.length > 0);

    for (const b of builds) {
      const row = doc.createElement('div');
      row.className = 'item-row';
      if (b.projectKey) row.setAttribute('data-project-key', String(b.projectKey));
      row.setAttribute('data-orphan', b.isOrphan ? 'true' : 'false');

      const main = doc.createElement('div');
      main.className = 'item-main';
      const titleLine = doc.createElement('div');
      titleLine.className = 'item-title-line';

      const nameEl = makeExplorerNameEl(
        b.worktreeId ? `${b.name} / ${b.worktreeId}` : b.name,
        {
          canOpen: Boolean(b.projectKey),
          tooltip: b.ramBuildRoot || '',
          actionHint: 'Open cached build folder in Windows Explorer',
          payload: { kind: 'build', projectKey: b.projectKey },
        }
      );
      titleLine.appendChild(nameEl);

      const chip = doc.createElement('span');
      chip.className = 'stack-chip';
      chip.textContent = b.stack || 'Generic';
      titleLine.appendChild(chip);

      if (b.hasBuildLock) {
        const bLock = b.locks.find((l) => l.kind === 'build');
        const badge = doc.createElement('span');
        badge.className = 'summary-badge info';
        badge.textContent = 'Building…';
        badge.title = `PID ${bLock?.pid || ''}${bLock?.command ? ` · ${bLock.command}` : ''}`;
        titleLine.appendChild(badge);
      }
      if (b.hasShellLock) {
        const sLock = b.locks.find((l) => l.kind === 'shell');
        const badge = doc.createElement('span');
        badge.className = 'summary-badge warn';
        badge.textContent = 'Shell Open';
        badge.title = `PID ${sLock?.pid || ''}`;
        titleLine.appendChild(badge);
      }
      if (b.isOrphan) {
        const badge = doc.createElement('span');
        badge.className = 'summary-badge error';
        badge.textContent = 'Orphan';
        titleLine.appendChild(badge);
      }

      const sub = doc.createElement('div');
      sub.className = 'item-sub mono';
      const sizeSpan = doc.createElement('span');
      sizeSpan.className = 'item-sub-size';
      sizeSpan.textContent = formatBytesMB(b.bytes);
      sub.appendChild(sizeSpan);
      if (b.sourcePath) {
        const sepSpan = doc.createElement('span');
        sepSpan.className = 'item-sub-sep';
        sepSpan.textContent = ' · ';
        sub.appendChild(sepSpan);
        if (!b.isOrphan && b.projectKey) {
          const srcLink = doc.createElement('a');
          srcLink.href = '#';
          srcLink.className = 'item-sub-link';
          srcLink.dataset.role = 'open-source';
          srcLink.setAttribute('data-role', 'open-source');
          srcLink.dataset.readonly = '1';
          srcLink.setAttribute('data-readonly', '1');
          srcLink.textContent = b.sourcePath;
          srcLink.title = `${b.sourcePath}\nOpen project folder in Windows Explorer`;
          srcLink.addEventListener('click', (ev) => {
            ev?.preventDefault?.();
            openFolder({ kind: 'project-source', projectKey: b.projectKey });
          });
          sub.appendChild(srcLink);
        } else {
          const srcSpan = doc.createElement('span');
          srcSpan.className = 'item-sub-path';
          srcSpan.textContent = b.sourcePath;
          srcSpan.title = b.isOrphan ? `${b.sourcePath} (missing on disk)` : b.sourcePath;
          sub.appendChild(srcSpan);
        }
      } else if (b.ramBuildRoot) {
        sub.title = b.ramBuildRoot;
      }

      main.append(titleLine, sub);

      const actions = doc.createElement('div');
      actions.className = 'item-actions';
      if (b.hasManualGuide === true) {
        const guideBtn = doc.createElement('button');
        guideBtn.type = 'button';
        guideBtn.className = 'btn secondary compact-btn guide-btn';
        guideBtn.dataset.role = 'guide';
        guideBtn.setAttribute('data-role', 'guide');
        guideBtn.dataset.readonly = '1';
        guideBtn.setAttribute('data-readonly', '1');
        guideBtn.textContent = 'Guide';
        guideBtn.title = 'Open Manual Build Guide';
        guideBtn.addEventListener('click', () => {
          openBuildGuide(b);
        });
        actions.appendChild(guideBtn);
      }
      const delBtn = doc.createElement('button');
      delBtn.type = 'button';
      delBtn.className = b.isOrphan === true ? 'btn secondary compact-btn' : 'btn secondary compact-btn agy-confirm-btn';
      delBtn.dataset.role = 'delete';
      delBtn.setAttribute('data-role', 'delete');
      delBtn.dataset.baseDisabled = b.locked ? '1' : '0';
      delBtn.disabled = b.locked || isViewLocked();
      if (b.isOrphan === true) {
        delBtn.textContent = 'Delete';
        delBtn.title = 'Delete orphaned build directory';
      } else {
        delBtn.setAttribute('data-arm-tone', 'warning');
        delBtn.title = 'Delete cached build directory (click twice to confirm)';
        delBtn.innerHTML = '<span class="agy-confirm-progress"></span><span class="agy-confirm-label" data-idle-label="Delete" data-confirm-label="Confirm">Delete</span>';
      }
      delBtn.addEventListener('click', () => {
        const execDelete = () => {
          const buildLabel = b.worktreeId ? `${b.name} / ${b.worktreeId}` : b.name;
          runOperation(
            'delete-build',
            { projectKey: b.projectKey },
            {
              lockView: true,
              progressDelayMs: DELAYED_PROGRESS_MS,
              title: 'Deleting Build',
              initialMessage: `Requesting deletion of build directory for ${buildLabel}…`,
              completionMessage: `Deleted build for ${buildLabel}.`,
              errorTitle: 'Failed to Delete Build',
              successToast: `Deleted build for ${buildLabel}.`,
            }
          );
        };
        if (b.isOrphan === true) {
          if (delBtn.disabled || ui.actionBusy) return;
          execDelete();
          return;
        }
        handleTwoClickConfirm(delBtn, 'delete-build', b.projectKey, execDelete);
      });
      actions.appendChild(delBtn);

      row.append(main, actions);
      buildsList.appendChild(row);
    }

    const plugins = scan.plugins || [];
    const pluginsSection = $('plugins-section');
    pluginsSection.classList.toggle('hidden', plugins.length === 0);
    $('plugins-count-badge').textContent = String(plugins.length);
    const pluginsList = $('plugins-list');
    pluginsList.innerHTML = '';

    for (const p of plugins) {
      const row = doc.createElement('div');
      row.className = 'item-row';

      const main = doc.createElement('div');
      main.className = 'item-main';
      const titleLine = doc.createElement('div');
      titleLine.className = 'item-title-line';

      const nameEl = makeExplorerNameEl(p.pluginName, {
        canOpen: Boolean(p.pluginName),
        tooltip: p.path || p.pluginName || '',
        payload: { kind: 'plugin', pluginName: p.pluginName },
      });
      titleLine.appendChild(nameEl);

      if (p.locked) {
        const lk = p.locks[0];
        const badge = doc.createElement('span');
        badge.className = 'summary-badge info';
        badge.textContent = 'In Use';
        badge.title = `${p.pluginName}${lk?.reason ? ` · ${lk.reason}` : ''} (PID ${lk?.pid || ''})`;
        titleLine.appendChild(badge);
      }

      const sub = doc.createElement('div');
      sub.className = 'item-sub mono';
      sub.textContent = `${formatBytesMB(p.bytes)} · ${p.path}`;
      main.append(titleLine, sub);

      const actions = doc.createElement('div');
      actions.className = 'item-actions';
      const delBtn = doc.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'btn secondary compact-btn agy-confirm-btn';
      delBtn.setAttribute('data-arm-tone', 'warning');
      delBtn.dataset.role = 'delete';
      delBtn.setAttribute('data-role', 'delete');
      delBtn.dataset.baseDisabled = p.locked ? '1' : '0';
      delBtn.disabled = p.locked || isViewLocked();
      delBtn.title = 'Delete plugin RAMDisk data (click twice to confirm)';
      delBtn.innerHTML = '<span class="agy-confirm-progress"></span><span class="agy-confirm-label" data-idle-label="Delete" data-confirm-label="Confirm">Delete</span>';
      delBtn.addEventListener('click', () => {
        handleTwoClickConfirm(delBtn, 'delete-plugin', p.pluginName, () => {
          runOperation(
            'delete-plugin-data',
            { pluginName: p.pluginName },
            {
              lockView: true,
              progressDelayMs: DELAYED_PROGRESS_MS,
              title: 'Deleting Plugin Data',
              initialMessage: `Requesting deletion of plugin data for ${p.pluginName}…`,
              completionMessage: `Deleted plugin data for ${p.pluginName}.`,
              errorTitle: 'Failed to Delete Plugin Data',
              successToast: `Deleted plugin data for ${p.pluginName}.`,
            }
          );
        });
      });
      actions.appendChild(delBtn);

      row.append(main, actions);
      pluginsList.appendChild(row);
    }

    const tests = scan.tests || [];
    countdownEntries = [];
    const testsSection = $('tests-section');
    if (testsSection) {
      testsSection.classList.toggle('hidden', tests.length === 0);
      const testsCountBadge = $('tests-count-badge');
      if (testsCountBadge) testsCountBadge.textContent = String(tests.length);
      const testsList = $('tests-list');
      if (testsList) {
        testsList.innerHTML = '';
        for (const t of tests) {
          const isRunning = Boolean(t.running ?? (t.locked && !t.pinned));
          const isPinned = Boolean(!isRunning && t.pinned);

          const row = doc.createElement('div');
          row.className = 'item-row';
          if (t.runDir) row.setAttribute('data-run-dir', String(t.runDir));

          const main = doc.createElement('div');
          main.className = 'item-main';
          const titleLine = doc.createElement('div');
          titleLine.className = 'item-title-line';

          const nameEl = makeExplorerNameEl(t.project || t.runDir || 'test', {
            canOpen: Boolean(t.currentUser && t.runDir && t.path && t.isDirectory === true),
            tooltip: t.path || '',
            payload: { kind: 'test', runDir: t.runDir },
          });
          titleLine.appendChild(nameEl);

          if (isRunning) {
            const lk = (t.locks || []).find((l) => !l.pinned) || (t.locks || [])[0];
            const badge = doc.createElement('span');
            badge.className = 'summary-badge info';
            badge.textContent = 'Running…';
            const tipParts = [lk?.pid ? `PID ${lk.pid}` : '', lk?.startedAt ? `started ${lk.startedAt}` : ''].filter(Boolean);
            if (tipParts.length > 0) badge.title = tipParts.join(' · ');
            titleLine.appendChild(badge);
          } else if (isPinned) {
            const badge = doc.createElement('span');
            badge.className = 'summary-badge info is-pinned';
            badge.textContent = 'Pinned';
            if (t.pinnedAt) badge.title = `Pinned ${t.pinnedAt}`;
            titleLine.appendChild(badge);
          } else if (t.status === 'failed') {
            const badge = doc.createElement('span');
            badge.className = 'summary-badge warn';
            badge.textContent = 'Failed';
            const tipParts = [
              t.exitCode != null ? `exit ${t.exitCode}` : '',
              t.finishedAt ? `finished ${t.finishedAt}` : '',
            ].filter(Boolean);
            if (tipParts.length > 0) badge.title = tipParts.join(' · ');
            titleLine.appendChild(badge);
          } else if (!t.unverified) {
            const badge = doc.createElement('span');
            badge.className = 'summary-badge';
            badge.textContent = 'Cached';
            titleLine.appendChild(badge);
          }
          if (t.unverified) {
            const badge = doc.createElement('span');
            badge.className = 'summary-badge warn';
            badge.textContent = 'Unverified';
            titleLine.appendChild(badge);
          }

          const sub = doc.createElement('div');
          sub.className = 'item-sub mono';
          const sizeText = t.bytes === null || t.bytes === undefined ? 'Other user' : formatBytesMB(t.bytes);
          sub.textContent = t.runDir ? `${sizeText} · ${t.runDir}` : sizeText;
          if (t.path) sub.title = t.path;
          main.append(titleLine, sub);

          const actions = doc.createElement('div');
          actions.className = 'item-actions';

          if (t.currentUser && !isRunning && t.isDirectory === true && t.runDir) {
            const pinBtn = doc.createElement('button');
            pinBtn.type = 'button';
            pinBtn.dataset.role = 'pin';
            pinBtn.setAttribute('data-role', 'pin');
            pinBtn.dataset.runDir = String(t.runDir);
            pinBtn.setAttribute('data-run-dir', String(t.runDir));
            const pinBaseDisabled = Boolean(scan.hasUnresolvedTestLocks);
            pinBtn.dataset.baseDisabled = pinBaseDisabled ? '1' : '0';
            pinBtn.disabled = pinBaseDisabled || isViewLocked();

            const progSpan = doc.createElement('span');
            progSpan.className = 'test-pin-progress';
            const stackSpan = doc.createElement('span');
            stackSpan.className = 'test-pin-stack';
            const idleSpan = doc.createElement('span');
            idleSpan.className = 'test-pin-idle-label';
            const hoverSpan = doc.createElement('span');
            hoverSpan.className = 'test-pin-hover-label';

            if (isPinned) {
              pinBtn.className = 'btn secondary compact-btn test-pin-btn is-pinned';
              idleSpan.textContent = 'Pinned';
              hoverSpan.textContent = 'Unpin';
              pinBtn.title = 'Click to unpin (restores 10-minute auto-cleanup timer)';
            } else {
              const expiresAtMs = t.expiresAt ? Date.parse(t.expiresAt) : NaN;
              const retainStartedAtMs = t.retainStartedAt ? Date.parse(t.retainStartedAt) : NaN;
              const finishedAtMs = t.finishedAt ? Date.parse(t.finishedAt) : NaN;
              const windowStartMs = Number.isFinite(retainStartedAtMs) ? retainStartedAtMs : finishedAtMs;
              if (Number.isFinite(expiresAtMs)) {
                const totalMs =
                  Number.isFinite(windowStartMs) && expiresAtMs > windowStartMs
                    ? expiresAtMs - windowStartMs
                    : DEFAULT_TEST_RETAIN_MS;
                pinBtn.className = 'btn secondary compact-btn test-pin-btn is-countdown';
                pinBtn.dataset.expiresAt = String(t.expiresAt);
                pinBtn.setAttribute('data-expires-at', String(t.expiresAt));
                hoverSpan.textContent = 'Pin';
                pinBtn.title = 'Auto-cleans when countdown reaches 00:00 · Click to pin';
                const entry = { btn: pinBtn, idleSpan, expiresAtMs, totalMs };
                updateSingleCountdown(entry, now());
                countdownEntries.push(entry);
              } else {
                pinBtn.className = 'btn secondary compact-btn test-pin-btn';
                idleSpan.textContent = 'Pin';
                hoverSpan.textContent = 'Pin';
                pinBtn.title = 'Pin test run (exempt from auto-cleanup)';
              }
            }

            stackSpan.append(idleSpan, hoverSpan);
            pinBtn.append(progSpan, stackSpan);
            pinBtn.addEventListener('click', () => {
              if (!t.runDir || pinBtn.disabled || ui.actionBusy) return;
              if (isPinned) {
                runOperation(
                  'unpin-test-run',
                  { runDir: t.runDir },
                  {
                    lockView: false,
                    progressDelayMs: null,
                    title: 'Unpinning Test Run',
                    errorTitle: 'Failed to Unpin Test Run',
                    successToast: null,
                  }
                );
              } else {
                runOperation(
                  'pin-test-run',
                  { runDir: t.runDir },
                  {
                    lockView: false,
                    progressDelayMs: null,
                    title: 'Pinning Test Run',
                    errorTitle: 'Failed to Pin Test Run',
                    successToast: null,
                  }
                );
              }
            });
            actions.appendChild(pinBtn);
          }

          const delBtn = doc.createElement('button');
          delBtn.type = 'button';
          delBtn.className = 'btn secondary compact-btn agy-confirm-btn';
          delBtn.setAttribute('data-arm-tone', 'warning');
          delBtn.dataset.role = 'delete';
          delBtn.setAttribute('data-role', 'delete');
          const baseDisabled = Boolean(isRunning || !t.currentUser || scan.hasUnresolvedTestLocks || !t.runDir);
          delBtn.dataset.baseDisabled = baseDisabled ? '1' : '0';
          delBtn.disabled = baseDisabled || isViewLocked();
          delBtn.title = 'Delete cached test run (click twice to confirm)';
          delBtn.innerHTML = '<span class="agy-confirm-progress"></span><span class="agy-confirm-label" data-idle-label="Delete" data-confirm-label="Confirm">Delete</span>';
          delBtn.addEventListener('click', () => {
            if (!t.runDir) return;
            handleTwoClickConfirm(delBtn, 'delete-test-run', t.runDir, () => {
              runOperation(
                'delete-test-run',
                { runDir: t.runDir },
                {
                  lockView: true,
                  progressDelayMs: DELAYED_PROGRESS_MS,
                  title: 'Deleting Test Run',
                  initialMessage: `Requesting deletion of test run ${t.runDir}…`,
                  completionMessage: `Deleted test run ${t.runDir}.`,
                  errorTitle: 'Failed to Delete Test Run',
                  successToast: `Deleted test run ${t.runDir}.`,
                }
              );
            });
          });
          actions.appendChild(delBtn);

          row.append(main, actions);
          testsList.appendChild(row);
        }
      }
    }
  }

  function renderLoadingView() {
    const viewEl = $('view-loading');
    if (!viewEl) return;
    if (ui.snapshot !== null) {
      viewEl.classList.add('hidden');
      return;
    }

    $('view-dormant')?.classList.add('hidden');
    $('view-active')?.classList.add('hidden');
    $('view-unmounted')?.classList.add('hidden');
    $('view-reboot')?.classList.add('hidden');
    $('view-settings')?.classList.add('hidden');
    viewEl.classList.remove('hidden');

    const showError = Boolean(ui.initialScanFailed && !ui.initialScanRetryBusy);
    $('loading-spinner')?.classList.toggle('hidden', showError);

    const msgEl = $('loading-message');
    if (msgEl) {
      msgEl.textContent = showError ? 'Initial RAMDisk scan failed.' : 'Scanning RAMDisk\u2026';
    }

    const errEl = $('loading-error');
    if (errEl) {
      errEl.textContent = showError ? String(ui.initialScanError || 'Failed to probe system environment.') : '';
      errEl.classList.toggle('hidden', !showError);
    }

    const retryBtn = $('btn-loading-retry');
    if (retryBtn) {
      retryBtn.classList.toggle('hidden', !showError);
      retryBtn.disabled = !showError || Boolean(ui.initialScanRetryBusy);
    }
  }

  function applySnapshot(snap) {
    if (!snap) return;
    if (Number.isFinite(snap.seq) && snap.seq < ui.seq) return;
    const isNewSeq = Number.isFinite(snap.seq) && snap.seq > ui.seq;
    ui.snapshot = snap;
    ui.initialScanFailed = false;
    ui.initialScanError = null;
    ui.initialScanRetryBusy = false;
    $('view-loading')?.classList.add('hidden');
    if (isNewSeq) {
      ui.seq = snap.seq;
    }

    renderPluginUpdateBanner(snap);

    const cfg = snap.config;
    const elevCompatBanner = $('elev-compat-banner');
    if (elevCompatBanner) {
      const elev = snap.prerequisites?.elevatedExec || {};
      if (cfg.state !== 'dormant' && elev.status === 'protocol_unsupported') {
        elevCompatBanner.textContent =
          elev.remediation ||
          'Elevated Execution IPC protocol version is incompatible. Elevated operations are disabled.';
        elevCompatBanner.classList.remove('hidden');
      } else {
        elevCompatBanner.textContent = '';
        elevCompatBanner.classList.add('hidden');
      }
    }

    const statusBadge = $('status-badge');
    const ownerBadge = $('ownership-badge');
    statusBadge.className = 'summary-badge hidden';
    ownerBadge.className = 'summary-badge hidden';

    if (cfg.state === 'active') {
      statusBadge.textContent = '';
      ownerBadge.textContent = '';
    } else if (cfg.state === 'unmounted') {
      statusBadge.textContent = 'Unmounted';
      statusBadge.classList.add('warn');
      statusBadge.classList.remove('hidden');
    } else if (cfg.state === 'reboot_required') {
      statusBadge.textContent = 'Reboot Required';
      statusBadge.classList.add('warn');
      statusBadge.classList.remove('hidden');
    } else if (cfg.state === 'provisioning' || cfg.state === 'rebuilding') {
      statusBadge.textContent = cfg.state === 'rebuilding' ? 'Rebuilding…' : 'Provisioning…';
      statusBadge.classList.add('info');
      statusBadge.classList.remove('hidden');
      if (cfg.state === 'rebuilding' && cfg.ownershipMode) {
        applyOwnershipBadge(ownerBadge, cfg, { includePath: false });
      }
    } else {
      statusBadge.textContent = 'Dormant';
      statusBadge.classList.remove('hidden');
    }

    if (!ui.initialized) {
      ui.initialized = true;
      ui.lastSeenServerError = snap.lastError || null;
    } else if (!snap.lastError) {
      ui.lastSeenServerError = null;
    } else if (isNewSeq && snap.lastError !== ui.lastSeenServerError && !ui.activeOp) {
      ui.lastSeenServerError = snap.lastError;
      failJobProgress({
        title: ui.jobProgress?.status === 'running' ? (ui.jobProgress.title || 'Operation Failed') : 'Operation Failed',
        message: snap.lastError,
        persistent: false,
      });
    }

    syncJobProgressView(snap);

    if (cfg.state === 'dormant') {
      ui.settingsOpen = false;
      setRebuildConfirmOpen(false, { sync: false });
      clearPersistentDockError({ sync: false });
    }

    const showDriftDot = Boolean(snap?.aclDrift?.drifted);
    const settingsBtn = $('btn-settings');
    if (settingsBtn) {
      settingsBtn.classList.toggle('hidden', cfg.state === 'dormant');
      settingsBtn.setAttribute('aria-expanded', String(ui.settingsOpen));
      settingsBtn.title = showDriftDot ? 'Settings \u2014 RAMDisk permissions need repair' : 'Settings';
    }
    $('settings-drift-dot')?.classList.toggle('hidden', !showDriftDot);

    const isTransient = cfg.state === 'provisioning' || cfg.state === 'rebuilding';
    const showTransientFallback = isTransient && !snap.activeJob;
    const isKnownViewState =
      cfg.state === 'dormant' ||
      cfg.state === 'active' ||
      cfg.state === 'unmounted' ||
      cfg.state === 'reboot_required';
    const showUnmountedRecovery =
      !ui.settingsOpen && (cfg.state === 'unmounted' || showTransientFallback || (!isTransient && !isKnownViewState));

    $('view-dormant').classList.toggle('hidden', ui.settingsOpen || cfg.state !== 'dormant');
    $('view-active').classList.toggle('hidden', ui.settingsOpen || cfg.state !== 'active');
    $('view-unmounted').classList.toggle('hidden', !showUnmountedRecovery);
    $('view-reboot').classList.toggle('hidden', ui.settingsOpen || cfg.state !== 'reboot_required');
    $('view-settings').classList.toggle('hidden', !ui.settingsOpen);

    if (ui.settingsOpen) {
      stopTestCountdownTicker();
      applyOwnershipBadge($('settings-ownership-badge'), cfg, { includePath: false });
      populateSettingsFromSnapshot(snap, false);
      if (ui.rebuildConfirmOpen) {
        refreshRebuildModalLocks(snap);
        syncRebuildConfirmButtonState();
      }
    } else if (cfg.state === 'dormant') {
      stopTestCountdownTicker();
      renderDormant(snap);
    } else if (cfg.state === 'active') {
      renderActiveDashboard(snap);
      syncTestCountdownTicker();
    } else if (showUnmountedRecovery) {
      stopTestCountdownTicker();
      const isAdopted = cfg.ownershipMode === 'adopted';
      const unmountedBadge = $('unmounted-status-badge');
      if (unmountedBadge) {
        const { ramRoot, hasSubfolder, driveLetter } = formatRamRootDisplay(cfg);
        unmountedBadge.textContent = `Offline (${ramRoot})`;
        unmountedBadge.title = hasSubfolder
          ? `Configured CRB root: ${ramRoot} (${driveLetter}:\\ offline)`
          : `Configured drive ${ramRoot} is offline`;
      }
      $('unmounted-diag').textContent = showTransientFallback
        ? `RAMDisk state is '${cfg.state}' with no active job running. Click Recheck Volume, Open Settings, or Return to Dormant to recover.`
        : `Configured drive ${cfg.volume.driveLetter || '?'}:\\ is currently offline or missing.`;
      $('unmounted-managed-actions').classList.toggle('hidden', isAdopted);
      $('unmounted-adopted-actions').classList.toggle('hidden', !isAdopted);
    } else if (cfg.state === 'reboot_required') {
      stopTestCountdownTicker();
      const postReboot = cfg.pendingPostRebootMount || null;
      const diagEl = $('reboot-diag');
      if (diagEl) {
        if (postReboot) {
          diagEl.textContent = `Windows must reboot to activate the updated AIM Toolkit driver. After rebooting, click Finish Mount After Reboot to mount ${postReboot.driveLetter}:\\ (${postReboot.sizeGB} GB, ${postReboot.dynamic ? 'Dynamic' : 'Static'}).`;
        } else if (snap.scan?.mounted) {
          const driveLabel = cfg.volume?.driveLetter || (snap.scan?.driveRoot ? snap.scan.driveRoot[0] : '') || '?';
          diagEl.textContent = `Windows must reboot to activate the updated AIM Toolkit driver. ${driveLabel}:\\ remains mounted until reboot (RAMDisk contents will not survive the reboot). After rebooting, click Recheck to resume.`;
        } else {
          diagEl.textContent =
            'Windows must reboot before the AIM Toolkit phdskmnt driver can mount the configured RAMDisk volume. After rebooting, click Recheck to activate the dashboard.';
        }
      }
      $('btn-finish-post-reboot-mount')?.classList.toggle('hidden', !postReboot);
    } else {
      stopTestCountdownTicker();
    }

    syncViewLockUi();
  }

  return {
    syncDormantAimSourceUi,
    renderDormant,
    renderLoadingView,
    applySnapshot,
    syncTestCountdownTicker,
    stopTestCountdownTicker,
  };
}
