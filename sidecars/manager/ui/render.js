/*
 * Cached RAM Build Side Pane — View Rendering & Snapshot Application.
 * Classic strict-mode IIFE; shares symbols on globalThis.__crbUi.
 */
(() => {
  'use strict';

  const G = (globalThis.__crbUi = globalThis.__crbUi || {});
  const {
    $,
    ui,
    DELAYED_PROGRESS_MS,
    ELEV_INSTALL_URL,
    ELEV_RUNNER_URL,
    formatBytesMB,
    handleTwoClickConfirm,
    isViewLocked,
    syncViewLockUi,
    clearPersistentDockError,
    failJobProgress,
    syncJobProgressView,
    runOperation,
    setRebuildConfirmOpen,
    refreshRebuildModalLocks,
    syncRebuildConfirmButtonState,
    populateSettingsFromSnapshot,
  } = G;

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
      const spanName = document.createElement('span');
      spanName.textContent = 'Elevated Execution (elevated-exec)';
      const badge = document.createElement('span');
      badge.className = `summary-badge ${elev.ready ? 'live' : 'warn'}`;
      badge.textContent =
        elev.status === 'ready'
          ? 'Ready'
          : elev.status === 'sidecar_stopped'
            ? 'Sidecar Stopped'
            : elev.status === 'runner_not_installed'
              ? 'Runner Missing'
              : 'Manual Setup Required';
      elevRow.append(spanName, badge);
    }

    if (rem) {
      rem.innerHTML = '';
      rem.textContent = '';
      if (elev.ready) {
        rem.classList.add('hidden');
      } else {
        const makeLink = (label, url) => {
          const a = document.createElement('a');
          a.className = 'inline-link';
          a.href = url;
          a.target = '_blank';
          a.rel = 'noopener noreferrer';
          a.textContent = label;
          return a;
        };
        const line = document.createElement('div');
        if (hasDetectedDisk && (elev.status === 'not_installed' || elev.status === 'runner_not_installed')) {
          rem.className = 'callout info';
          line.append(
            'Zero-UAC adoption works without it. To create or manage a volume, ',
            makeLink(
              elev.status === 'runner_not_installed' ? 'install runner here \u2197' : 'install extension here \u2197',
              elev.status === 'runner_not_installed' ? ELEV_RUNNER_URL : ELEV_INSTALL_URL
            ),
            '.'
          );
        } else if (elev.status === 'not_installed') {
          rem.className = 'callout warn';
          line.append('Required to create or manage a RAMDisk. ', makeLink('Install extension here \u2197', ELEV_INSTALL_URL));
        } else if (elev.status === 'runner_not_installed') {
          rem.className = 'callout warn';
          line.append('High-IL runner missing. ', makeLink('Install runner here \u2197', ELEV_RUNNER_URL));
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
        const div = document.createElement('div');
        div.className = 'prereq-row';
        const spanName = document.createElement('span');
        spanName.textContent = r.name;
        const badge = document.createElement('span');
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
      const opt = document.createElement('option');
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
        const opt = document.createElement('option');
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

    // Install form reactive options
    const driveSel = $('inst-drive');
    const prevDrive = driveSel.value;
    driveSel.innerHTML = '';
    for (const ltr of snap.freeDriveLetters || ['R']) {
      const opt = document.createElement('option');
      opt.value = ltr;
      opt.textContent = `${ltr}:\\`;
      driveSel.appendChild(opt);
    }
    if (prevDrive && (snap.freeDriveLetters || []).includes(prevDrive)) {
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
    const pluginsB = Number(scan.pluginsBytes || 0);
    const testsB = Number(scan.testsBytes || 0);
    const otherB = Number(scan.otherBytes || 0);
    const freeB = Number(scan.freeBytes || 0);
    const testLocks = Array.isArray(scan.testLocks) ? scan.testLocks : [];

    $('usage-summary-text').textContent = `${formatBytesMB(scan.usedBytes)} / ${formatBytesMB(scan.totalBytes)}`;
    const pct = (b) => `${Math.max(0, Math.min(100, (b / total) * 100)).toFixed(2)}%`;

    $('seg-builds').style.width = pct(buildsB);
    $('seg-caches').style.width = pct(cachesB);
    $('seg-plugins').style.width = pct(pluginsB);
    $('seg-plugins').classList.toggle('hidden', pluginsB <= 0);
    const segTests = $('seg-tests');
    if (segTests) {
      segTests.style.width = pct(testsB);
      segTests.classList.toggle('hidden', testsB <= 0);
    }
    $('seg-other').style.width = pct(otherB);
    $('seg-other').classList.toggle('hidden', otherB <= 0);

    const testLocksBadge = $('test-locks-badge');
    if (testLocksBadge) {
      if (testLocks.length > 0) {
        testLocksBadge.textContent = testLocks.length === 1 ? '1 test run active' : `${testLocks.length} test runs active`;
        testLocksBadge.title = testLocks
          .map((tl) => `${tl.project || 'test'} (PID ${tl.pid || '?'})${tl.unverified ? ' [unverified]' : ''}`)
          .join('\n');
        testLocksBadge.classList.remove('hidden');
      } else {
        testLocksBadge.textContent = '';
        testLocksBadge.title = '';
        testLocksBadge.classList.add('hidden');
      }
    }

    const legend = $('usage-legend');
    legend.innerHTML = '';
    const legItems = [
      { cls: 'builds', label: `Active Builds: ${formatBytesMB(buildsB)}`, show: true },
      { cls: 'caches', label: `Shared Caches: ${formatBytesMB(cachesB)}`, show: true },
      { cls: 'plugins', label: `Plugin Data: ${formatBytesMB(pluginsB)}`, show: pluginsB > 0 },
      { cls: 'tests', label: `Test Runs: ${formatBytesMB(testsB)}`, show: testsB > 0 || testLocks.length > 0 },
      { cls: 'other', label: `Other / External: ${formatBytesMB(otherB)}`, show: otherB > 0 },
      { cls: 'free', label: `Free: ${formatBytesMB(freeB)}`, show: true },
    ];
    for (const item of legItems) {
      if (!item.show) continue;
      const span = document.createElement('span');
      span.className = 'legend-item';
      const dot = document.createElement('span');
      dot.className = `legend-dot ${item.cls}`;
      const txt = document.createElement('span');
      txt.textContent = item.label;
      span.append(dot, txt);
      legend.appendChild(span);
    }

    const lowWarnMB = Number(snap.config?.build?.lowSpaceWarnMB ?? 1024);
    const lowWarnEl = $('low-space-warn');
    if (scan.mounted && Number.isFinite(lowWarnMB) && lowWarnMB > 0 && freeB < lowWarnMB * 1024 * 1024) {
      lowWarnEl.textContent = `Low free space on RAMDisk: ${formatBytesMB(freeB)} remaining (threshold ${lowWarnMB} MB).`;
      lowWarnEl.classList.remove('hidden');
    } else {
      lowWarnEl.classList.add('hidden');
    }

    const aclWarnEl = $('acl-drift-warn');
    if (aclWarnEl) {
      const aclDrift = snap?.aclDrift;
      if (scan.mounted && aclDrift?.drifted) {
        const dl = aclDrift.driveLetter || snap?.config?.volume?.driveLetter || '?';
        const issueSummary = Array.isArray(aclDrift.issues) && aclDrift.issues.length > 0
          ? ` (${aclDrift.issues[0]})`
          : '';
        aclWarnEl.textContent = `RAMDisk ACL drift detected on ${dl}:\\${issueSummary}. Remount or Rebuild the RAMDisk to restore strict multi-user permissions.`;
        aclWarnEl.classList.remove('hidden');
      } else {
        aclWarnEl.textContent = '';
        aclWarnEl.classList.add('hidden');
      }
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

    // Active Builds list
    $('builds-count-badge').textContent = String(builds.length);
    const buildsList = $('builds-list');
    buildsList.innerHTML = '';
    $('builds-empty').classList.toggle('hidden', builds.length > 0);

    for (const b of builds) {
      const row = document.createElement('div');
      row.className = 'item-row';
      if (b.projectKey) row.setAttribute('data-project-key', String(b.projectKey));
      row.setAttribute('data-orphan', b.isOrphan ? 'true' : 'false');

      const main = document.createElement('div');
      main.className = 'item-main';
      const titleLine = document.createElement('div');
      titleLine.className = 'item-title-line';

      const nameEl = document.createElement('span');
      nameEl.className = 'item-name';
      nameEl.textContent = b.worktreeId ? `${b.name} / ${b.worktreeId}` : b.name;
      titleLine.appendChild(nameEl);

      const chip = document.createElement('span');
      chip.className = 'stack-chip';
      chip.textContent = b.stack || 'Generic';
      titleLine.appendChild(chip);

      if (b.hasBuildLock) {
        const bLock = b.locks.find((l) => l.kind === 'build');
        const badge = document.createElement('span');
        badge.className = 'summary-badge info';
        badge.textContent = 'Building…';
        badge.title = `PID ${bLock?.pid || ''}${bLock?.command ? ` · ${bLock.command}` : ''}`;
        titleLine.appendChild(badge);
      }
      if (b.hasShellLock) {
        const sLock = b.locks.find((l) => l.kind === 'shell');
        const badge = document.createElement('span');
        badge.className = 'summary-badge warn';
        badge.textContent = 'Shell Open';
        badge.title = `PID ${sLock?.pid || ''}`;
        titleLine.appendChild(badge);
      }
      if (b.isOrphan) {
        const badge = document.createElement('span');
        badge.className = 'summary-badge error';
        badge.textContent = 'Orphan';
        titleLine.appendChild(badge);
      }

      const sub = document.createElement('div');
      sub.className = 'item-sub mono';
      sub.textContent = `${formatBytesMB(b.bytes)}${b.sourcePath ? ` · ${b.sourcePath}` : ''}`;
      sub.title = b.sourcePath || b.ramBuildRoot;

      main.append(titleLine, sub);

      const actions = document.createElement('div');
      actions.className = 'item-actions';
      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'btn secondary compact-btn clear-audit-btn';
      delBtn.dataset.baseDisabled = b.locked ? '1' : '0';
      delBtn.disabled = b.locked || isViewLocked();
      delBtn.innerHTML = '<span class="clear-audit-progress"></span><span class="clear-audit-label" data-idle-label="Delete">Delete</span>';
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
              initialMessage: `Deleting build directory for ${buildLabel}…`,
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

    // Plugin Consumers (hidden when empty)
    const plugins = scan.plugins || [];
    const pluginsSection = $('plugins-section');
    pluginsSection.classList.toggle('hidden', plugins.length === 0);
    $('plugins-count-badge').textContent = String(plugins.length);
    const pluginsList = $('plugins-list');
    pluginsList.innerHTML = '';

    for (const p of plugins) {
      const row = document.createElement('div');
      row.className = 'item-row';

      const main = document.createElement('div');
      main.className = 'item-main';
      const titleLine = document.createElement('div');
      titleLine.className = 'item-title-line';

      const nameEl = document.createElement('span');
      nameEl.className = 'item-name';
      nameEl.textContent = p.pluginName;
      titleLine.appendChild(nameEl);

      if (p.locked) {
        const lk = p.locks[0];
        const badge = document.createElement('span');
        badge.className = 'summary-badge info';
        badge.textContent = 'In Use';
        badge.title = `${p.pluginName}${lk?.reason ? ` · ${lk.reason}` : ''} (PID ${lk?.pid || ''})`;
        titleLine.appendChild(badge);
      }

      const sub = document.createElement('div');
      sub.className = 'item-sub mono';
      sub.textContent = `${formatBytesMB(p.bytes)} · ${p.path}`;
      main.append(titleLine, sub);

      const actions = document.createElement('div');
      actions.className = 'item-actions';
      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'btn secondary compact-btn clear-audit-btn';
      delBtn.dataset.baseDisabled = p.locked ? '1' : '0';
      delBtn.disabled = p.locked || isViewLocked();
      delBtn.innerHTML = '<span class="clear-audit-progress"></span><span class="clear-audit-label" data-idle-label="Delete">Delete</span>';
      delBtn.addEventListener('click', () => {
        handleTwoClickConfirm(delBtn, 'delete-plugin', p.pluginName, () => {
          runOperation(
            'delete-plugin-data',
            { pluginName: p.pluginName },
            {
              lockView: true,
              progressDelayMs: DELAYED_PROGRESS_MS,
              title: 'Deleting Plugin Data',
              initialMessage: `Deleting plugin data for ${p.pluginName}…`,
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
  }

  function applySnapshot(snap) {
    if (!snap) return;
    if (Number.isFinite(snap.seq) && snap.seq < ui.seq) return;
    const isNewSeq = Number.isFinite(snap.seq) && snap.seq > ui.seq;
    ui.snapshot = snap;
    if (isNewSeq) {
      ui.seq = snap.seq;
    }

    renderPluginUpdateBanner(snap);

    const cfg = snap.config;
    const statusBadge = $('status-badge');
    const ownerBadge = $('ownership-badge');
    statusBadge.className = 'summary-badge';
    statusBadge.classList.remove('hidden');
    ownerBadge.className = 'summary-badge hidden';

    if (cfg.state === 'active') {
      statusBadge.textContent = `Active · ${cfg.volume.driveLetter}:\\`;
      statusBadge.classList.add('live');
      ownerBadge.textContent = cfg.ownershipMode === 'adopted' ? 'Adopted' : 'Managed';
      ownerBadge.classList.remove('hidden');
      ownerBadge.classList.add(cfg.ownershipMode === 'adopted' ? 'info' : 'live');
    } else if (cfg.state === 'unmounted') {
      statusBadge.textContent = `Unmounted · ${cfg.volume.driveLetter || '?'}:\\`;
      statusBadge.classList.add('warn');
    } else if (cfg.state === 'reboot_required') {
      statusBadge.textContent = 'Reboot Required';
      statusBadge.classList.add('warn');
    } else if (cfg.state === 'provisioning' || cfg.state === 'rebuilding') {
      statusBadge.textContent = cfg.state === 'rebuilding' ? 'Rebuilding…' : 'Provisioning…';
      statusBadge.classList.add('info');
      if (cfg.state === 'rebuilding' && cfg.ownershipMode) {
        ownerBadge.textContent = cfg.ownershipMode === 'adopted' ? 'Adopted' : 'Managed';
        ownerBadge.classList.remove('hidden');
        ownerBadge.classList.add(cfg.ownershipMode === 'adopted' ? 'info' : 'live');
      }
    } else {
      statusBadge.textContent = 'Dormant';
    }

    // Surface uninitiated/external server errors in the unified floating popover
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

    // Active job progress popover (unified in shared bottom floating dock)
    syncJobProgressView(snap);

    if (cfg.state === 'dormant') {
      ui.settingsOpen = false;
      setRebuildConfirmOpen(false, { sync: false });
      clearPersistentDockError({ sync: false });
    }

    $('btn-settings').classList.toggle('hidden', cfg.state === 'dormant');
    $('btn-settings').setAttribute('aria-expanded', String(ui.settingsOpen));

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
      populateSettingsFromSnapshot(snap, false);
      if (ui.rebuildConfirmOpen) {
        refreshRebuildModalLocks(snap);
        syncRebuildConfirmButtonState();
      }
    } else if (cfg.state === 'dormant') {
      renderDormant(snap);
    } else if (cfg.state === 'active') {
      renderActiveDashboard(snap);
    } else if (showUnmountedRecovery) {
      const isAdopted = cfg.ownershipMode === 'adopted';
      $('unmounted-diag').textContent = showTransientFallback
        ? `RAMDisk state is '${cfg.state}' with no active job running. Click Recheck Volume, Open Settings, or Return to Dormant to recover.`
        : `Configured drive ${cfg.volume.driveLetter || '?'}:\\ is currently offline or missing.`;
      $('unmounted-managed-actions').classList.toggle('hidden', isAdopted);
      $('unmounted-adopted-actions').classList.toggle('hidden', !isAdopted);
    } else if (cfg.state === 'reboot_required') {
      const postReboot = cfg.pendingPostRebootMount || null;
      const diagEl = $('reboot-diag');
      if (diagEl) {
        diagEl.textContent = postReboot
          ? `Windows must reboot to activate the updated AIM Toolkit driver. After rebooting, click Finish Mount After Reboot to mount ${postReboot.driveLetter}:\\ (${postReboot.sizeGB} GB, ${postReboot.dynamic ? 'Dynamic' : 'Static'}).`
          : 'Windows must reboot before the AIM Toolkit phdskmnt driver can mount the configured RAMDisk volume. After rebooting, click Recheck to activate the dashboard.';
      }
      $('btn-finish-post-reboot-mount')?.classList.toggle('hidden', !postReboot);
    }

    syncViewLockUi();
  }

  Object.assign(G, {
    renderPrereqs,
    renderPluginUpdateBanner,
    populateDormantAimSourceOptions,
    syncDormantAimSourceUi,
    renderDormant,
    renderActiveDashboard,
    applySnapshot,
  });
})();
