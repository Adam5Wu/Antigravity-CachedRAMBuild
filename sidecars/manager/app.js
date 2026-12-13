/*
 * Cached RAM Build Auxiliary Side Pane Frontend.
 * Uses window.sidecar.fetch + preload.js theme tokens + cursor long-polling on POST /api/stream.
 */
(() => {
  const $ = (id) => document.getElementById(id);

  const CONFIRM_GUARD_MS = 250;
  const CONFIRM_TIMEOUT_MS = 1500;
  const ELEV_INSTALL_URL = 'https://github.com/Adam5Wu/Antigravity-ElevatedExecution#installation--registration';
  const ELEV_RUNNER_URL = 'https://github.com/Adam5Wu/Antigravity-ElevatedExecution#step-2--one-time-elevated-runner-bootstrap-administrator-powershell';

  const ui = {
    seq: 0,
    snapshot: null,
    pollAbort: null,
    pollRunning: false,
    pollGen: 0,
    paneVisible: true,
    settingsOpen: false,
    forceCreateNewForm: false,
    dirtyFields: new Set(),
    draftValues: new Map(),
    actionBusy: false,
    armedConfirm: null, // { el, role, key, armedAt, timerId }
    rebuildConfirmOpen: false,
    settingsApplying: false,
    settingsApplyingTitle: null,
    settingsError: null,
    suppressedGlobalError: null,
  };

  // ---------- Host Theme Synchronization ----------
  function syncThemeScheme() {
    const probe = document.createElement('span');
    probe.style.cssText = 'position:absolute;visibility:hidden;color:var(--background, #f7f7f8)';
    document.documentElement.appendChild(probe);
    const computed = getComputedStyle(probe).color;
    probe.remove();
    const nums = (computed.match(/[\d.]+/g) || []).map(Number);
    if (nums.length < 3) return;
    const scale = computed.startsWith('color(') ? 1 : 255;
    const [r, g, b] = nums.slice(0, 3).map((v) => v / scale);
    const lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    const theme = lum < 0.5 ? 'dark' : 'light';
    if (document.documentElement.dataset.theme !== theme) {
      document.documentElement.dataset.theme = theme;
    }
  }
  syncThemeScheme();
  new MutationObserver(syncThemeScheme).observe(document.documentElement, {
    attributes: true,
    attributeFilter: ['style'],
  });

  // ---------- Authenticated Sidecar API Helpers ----------
  function apiFetch(path, options = {}) {
    if (window.sidecar?.fetch) {
      return window.sidecar.fetch(path, options);
    }
    const headers = new Headers(options.headers || {});
    if (options.body && !headers.has('Content-Type')) {
      headers.set('Content-Type', 'application/json');
    }
    return fetch(path, { ...options, headers });
  }

  async function apiPostJson(path, payload = {}, signal = undefined) {
    const res = await apiFetch(path, {
      method: 'POST',
      body: JSON.stringify(payload),
      signal,
    });
    let data = null;
    try {
      data = await res.json();
    } catch {
      throw new Error(`HTTP ${res.status}`);
    }
    if (!res.ok) {
      throw new Error(data?.error || `HTTP ${res.status}`);
    }
    return data;
  }

  function showToast(msg, isError = false) {
    const banner = $('toast-banner');
    banner.textContent = msg;
    banner.classList.toggle('error', isError);
    banner.classList.remove('hidden');
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => {
      banner.classList.add('hidden');
    }, 3600);
  }

  function formatBytesMB(bytes) {
    const num = Number(bytes || 0);
    if (num >= 1024 * 1024 * 1024) {
      return `${(num / (1024 * 1024 * 1024)).toFixed(2)} GB`;
    }
    return `${(num / (1024 * 1024)).toFixed(1)} MB`;
  }

  function disarmConfirm() {
    if (!ui.armedConfirm) return;
    clearTimeout(ui.armedConfirm.timerId);
    if (ui.armedConfirm.el) {
      ui.armedConfirm.el.classList.remove('armed');
      const lbl = ui.armedConfirm.el.querySelector('.clear-audit-label');
      if (lbl && ui.armedConfirm.origLabel) {
        lbl.textContent = ui.armedConfirm.origLabel;
      }
    }
    ui.armedConfirm = null;
  }

  function handleTwoClickConfirm(btn, role, key, onConfirmed) {
    if (!btn || btn.disabled || ui.actionBusy) return;
    const isSame = ui.armedConfirm && ui.armedConfirm.role === role && ui.armedConfirm.key === key;
    if (!isSame) {
      disarmConfirm();
      const lbl = btn.querySelector('.clear-audit-label');
      const origLabel = lbl ? lbl.textContent : btn.textContent;
      if (lbl) {
        if (lbl.dataset && !lbl.dataset.idleLabel) lbl.dataset.idleLabel = origLabel;
        lbl.textContent = 'Confirm';
      }
      btn.classList.remove('armed');
      void btn.offsetWidth;
      btn.classList.add('armed');
      const timerId = setTimeout(() => {
        disarmConfirm();
      }, CONFIRM_TIMEOUT_MS);
      ui.armedConfirm = { el: btn, role, key, origLabel, armedAt: Date.now(), timerId };
      return;
    }

    if (Date.now() - ui.armedConfirm.armedAt < CONFIRM_GUARD_MS) {
      return;
    }
    disarmConfirm();
    onConfirmed();
  }

  async function runAction(action, payload = {}, { suppressErrorToast = false } = {}) {
    if (ui.actionBusy) return { ok: false, busy: true };
    ui.actionBusy = true;
    try {
      const res = await apiPostJson('/api/action', { action, ...payload });
      if (res?.state) applySnapshot(res.state);
      return res;
    } catch (err) {
      if (!suppressErrorToast) {
        showToast(err.message, true);
      }
      return { ok: false, error: err.message };
    } finally {
      ui.actionBusy = false;
    }
  }

  // ---------- Settings Dirty & 3-Tier Classification ----------
  const SETTINGS_INPUTS = [
    { path: 'volume.driveLetter', el: () => $('set-drive'), type: 'string' },
    { path: 'volume.sizeGB', el: () => $('set-size'), type: 'int' },
    { path: 'volume.blockSizeExp', el: () => $('set-block'), type: 'int' },
    { path: 'volume.label', el: () => $('set-label'), type: 'string' },
    { path: 'volume.dynamic', el: () => $('set-dynamic'), type: 'bool' },
    { path: 'volume.defenderExclusion', el: () => $('set-defender'), type: 'bool' },
    { path: 'build.rootSubfolder', el: () => $('set-subfolder'), type: 'string' },
    { path: 'build.ccacheEnabled', el: () => $('set-ccache-enabled'), type: 'bool' },
    { path: 'build.ccacheMaxSizeMB', el: () => $('set-ccache-max'), type: 'int' },
    { path: 'build.ccachePath', el: () => $('set-ccache-path'), type: 'string' },
    { path: 'build.vmWarmupEnabled', el: () => $('set-warmup-enabled'), type: 'bool' },
    { path: 'build.vmWarmupTriggerMB', el: () => $('set-warmup-trigger'), type: 'int' },
    { path: 'build.vmWarmupTargetMB', el: () => $('set-warmup-target'), type: 'int' },
    { path: 'build.lowSpaceWarnMB', el: () => $('set-low-space'), type: 'int' },
    { path: 'build.generateManualReadme', el: () => $('set-manual-readme'), type: 'bool' },
  ];

  function getByPath(obj, dotPath) {
    const [a, b] = dotPath.split('.');
    return obj?.[a]?.[b];
  }

  function parseOptionalIntInput(raw) {
    const s = String(raw ?? '').trim();
    return s === '' ? '' : Number(s);
  }

  function readInputValue(spec) {
    const el = spec.el();
    if (!el) return null;
    if (spec.type === 'bool') return Boolean(el.checked);
    if (spec.type === 'int') return parseOptionalIntInput(el.value);
    return String(el.value ?? '');
  }

  function writeInputValue(spec, val) {
    const el = spec.el();
    if (!el) return;
    if (spec.type === 'bool') el.checked = Boolean(val);
    else el.value = val == null ? '' : String(val);
  }

  function setSettingsError(msg) {
    ui.settingsError = msg ? String(msg) : null;
    const textEl = $('settings-error-text');
    if (textEl) textEl.textContent = ui.settingsError || '';
    const popover = $('settings-error-popover');
    if (popover) popover.classList.toggle('hidden', !ui.settingsError);
  }

  function setRebuildConfirmOpen(open) {
    ui.rebuildConfirmOpen = Boolean(open);
    $('rebuild-modal')?.classList.toggle('hidden', !ui.rebuildConfirmOpen);
    recomputeSettingsDirtyUi();
  }

  function syncSettingsGroupStates(locked = false) {
    const ccOn = Boolean($('set-ccache-enabled')?.checked);
    $('set-ccache-group')?.classList.toggle('is-group-disabled', !ccOn);
    if ($('set-ccache-max')) $('set-ccache-max').disabled = !ccOn || locked;
    if ($('set-ccache-path')) $('set-ccache-path').disabled = !ccOn || locked;

    const vmOn = Boolean($('set-warmup-enabled')?.checked);
    $('set-warmup-group')?.classList.toggle('is-group-disabled', !vmOn);
    if ($('set-warmup-trigger')) $('set-warmup-trigger').disabled = !vmOn || locked;
    if ($('set-warmup-target')) $('set-warmup-target').disabled = !vmOn || locked;
  }

  function recomputeSettingsDirtyUi() {
    const snap = ui.snapshot;
    if (!snap) {
      syncSettingsGroupStates(false);
      return;
    }
    const cfg = snap.config;
    const isAdopted = cfg.ownershipMode === 'adopted';
    const defenderAvail = Boolean(snap.prerequisites?.defenderAvailable);
    ui.dirtyFields.clear();

    let volumeDirty = false;
    let securityDirty = false;
    let buildDirty = false;

    for (const spec of SETTINGS_INPUTS) {
      if (spec.path === 'volume.defenderExclusion' && !defenderAvail) continue;
      const curVal = readInputValue(spec);
      const savedVal = getByPath(cfg, spec.path);
      const changed = curVal !== savedVal;
      const row = document.querySelector(`.field-row[data-field="${spec.path}"]`);
      if (row) row.classList.toggle('is-dirty', changed);
      if (changed) {
        ui.dirtyFields.add(spec.path);
        ui.draftValues.set(spec.path, curVal);
        if (spec.path === 'volume.defenderExclusion') securityDirty = true;
        else if (spec.path.startsWith('volume.')) volumeDirty = true;
        else buildDirty = true;
      } else {
        ui.draftValues.delete(spec.path);
      }
    }

    const count = ui.dirtyFields.size;
    const hasDirty = count > 0;
    const countBadge = $('settings-dirty-count');
    countBadge.textContent = `${count} changed`;
    countBadge.classList.toggle('hidden', !hasDirty);

    if (!volumeDirty && ui.rebuildConfirmOpen) {
      ui.rebuildConfirmOpen = false;
      $('rebuild-modal')?.classList.add('hidden');
    }
    if (!hasDirty && ui.settingsError) {
      setSettingsError(null);
    }

    const isSettingsLocked = Boolean(
      ui.rebuildConfirmOpen ||
      ui.settingsApplying ||
      snap.activeJob ||
      cfg.state === 'rebuilding' ||
      cfg.state === 'provisioning'
    );

    for (const spec of SETTINGS_INPUTS) {
      const el = spec.el();
      if (!el) continue;
      const baseDisabled =
        (isAdopted && spec.path.startsWith('volume.') && spec.path !== 'volume.defenderExclusion') ||
        (!defenderAvail && spec.path === 'volume.defenderExclusion');
      el.disabled = baseDisabled || isSettingsLocked;
    }
    syncSettingsGroupStates(isSettingsLocked);

    $('settings-volume-card')?.classList.toggle('is-card-locked', isSettingsLocked);
    $('set-security-card')?.classList.toggle('is-card-locked', isSettingsLocked || !defenderAvail);
    $('settings-build-card')?.classList.toggle('is-card-locked', isSettingsLocked);
    if ($('btn-take-over')) $('btn-take-over').disabled = isSettingsLocked;
    if ($('btn-settings-back')) $('btn-settings-back').disabled = isSettingsLocked;

    const hasSettingsJob = Boolean(
      snap.activeJob && (ui.settingsApplying || snap.activeJob.action === 'Rebuild')
    );
    const showDock = hasDirty || ui.settingsApplying || hasSettingsJob || Boolean(ui.settingsError);
    $('settings-floating-dock')?.classList.toggle('hidden', !showDock);

    const footerEl = $('settings-sticky-footer');
    if (footerEl) {
      footerEl.classList.toggle('is-dirty', hasDirty);
      footerEl.classList.toggle('is-rebuild', volumeDirty);
      footerEl.classList.toggle('is-locked', isSettingsLocked);
    }

    const maintenanceDisabled = hasDirty || isSettingsLocked;
    const maintenanceCard = $('settings-maintenance-card');
    if (maintenanceCard) {
      maintenanceCard.classList.toggle('is-card-disabled', maintenanceDisabled);
    }
    $('maintenance-dirty-note')?.classList.toggle('hidden', !maintenanceDisabled);

    if (
      maintenanceDisabled &&
      ui.armedConfirm &&
      (ui.armedConfirm.role === 'clear-pooled-deps' || ui.armedConfirm.role === 'uninstall')
    ) {
      disarmConfirm();
    }

    const hasBuildLocks = (snap.scan?.builds || []).some((b) => b.locked);
    const depsBaseDisabled = (snap.scan?.pioLibdepsBytes || 0) === 0 || hasBuildLocks;
    if ($('btn-clear-pooled-deps')) $('btn-clear-pooled-deps').disabled = maintenanceDisabled || depsBaseDisabled;
    if ($('btn-settings-update-aim')) $('btn-settings-update-aim').disabled = maintenanceDisabled;
    if ($('btn-uninstall')) $('btn-uninstall').disabled = maintenanceDisabled;
    const otherDisks = Number(snap.otherAimDisksCount || 0);
    if ($('chk-uninstall-driver')) {
      $('chk-uninstall-driver').disabled = maintenanceDisabled || otherDisks > 0;
    }

    $('btn-settings-reset').disabled = !hasDirty || isSettingsLocked;
    const applyBtn = $('btn-settings-apply');
    const applyLbl = $('btn-apply-label') || applyBtn;
    const applyShield = $('btn-apply-shield');
    applyBtn.disabled = !hasDirty || isSettingsLocked;
    applyBtn.classList.remove('warn', 'primary');
    if (volumeDirty) {
      applyLbl.textContent = ui.settingsApplying ? 'Rebuilding…' : 'Apply & Rebuild…';
      applyBtn.classList.add('warn');
      if (applyShield) applyShield.classList.remove('hidden');
    } else if (securityDirty) {
      applyLbl.textContent = ui.settingsApplying ? 'Applying…' : 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.remove('hidden');
    } else if (count > 0) {
      applyLbl.textContent = ui.settingsApplying ? 'Applying…' : 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.add('hidden');
    } else {
      applyLbl.textContent = 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.add('hidden');
    }
  }

  function formatBlockSizeOptionLabel(exp) {
    const bytes = 2 ** exp;
    if (bytes >= 1024 * 1024) return `${bytes / (1024 * 1024)} MiB [${exp}]`;
    if (bytes >= 1024) return `${bytes / 1024} KB [${exp}]`;
    return `${bytes} B [${exp}]`;
  }

  function formatBlockSizeShort(exp) {
    const n = Number(exp);
    if (!Number.isInteger(n) || n < 12 || n > 30) return String(exp ?? '?');
    const bytes = 2 ** n;
    if (bytes >= 1024 * 1024) return `${bytes / (1024 * 1024)} MiB`;
    if (bytes >= 1024) return `${bytes / 1024} KB`;
    return `${bytes} B`;
  }

  function populateSettingsFromSnapshot(snap, forceReset = false) {
    const cfg = snap.config;
    const isAdopted = cfg.ownershipMode === 'adopted';
    const defenderAvail = Boolean(snap.prerequisites?.defenderAvailable);

    // Populate drive letter dropdown with active + free letters
    const driveSelect = $('set-drive');
    const letters = new Set(snap.freeDriveLetters || []);
    if (cfg.volume.driveLetter) letters.add(cfg.volume.driveLetter);
    const sortedLetters = [...letters].sort();
    driveSelect.innerHTML = '';
    for (const ltr of sortedLetters) {
      const opt = document.createElement('option');
      opt.value = ltr;
      opt.textContent = `${ltr}:\\`;
      driveSelect.appendChild(opt);
    }

    // Ensure #set-block includes active blockSizeExp (12..30) so adopted disks don't trigger false dirty state
    const blockSelect = $('set-block');
    const blockExps = new Set([16, 17, 20]);
    const activeExp = Number(cfg.volume.blockSizeExp);
    if (Number.isInteger(activeExp) && activeExp >= 12 && activeExp <= 30) {
      blockExps.add(activeExp);
    }
    const sortedExps = [...blockExps].sort((a, b) => a - b);
    blockSelect.innerHTML = '';
    for (const exp of sortedExps) {
      const opt = document.createElement('option');
      opt.value = String(exp);
      opt.textContent = formatBlockSizeOptionLabel(exp);
      blockSelect.appendChild(opt);
    }

    for (const spec of SETTINGS_INPUTS) {
      if (!forceReset && ui.dirtyFields.has(spec.path)) {
        writeInputValue(spec, ui.draftValues.get(spec.path));
      } else {
        writeInputValue(spec, getByPath(cfg, spec.path));
      }
      const el = spec.el();
      if (el && spec.path.startsWith('volume.') && spec.path !== 'volume.defenderExclusion') {
        el.disabled = isAdopted;
      }
    }

    $('adopted-lock-banner').classList.toggle('hidden', !isAdopted);
    $('set-defender-wrap').classList.toggle('hidden', !defenderAvail);
    $('set-defender-absent').classList.toggle('hidden', defenderAvail);
    if (!defenderAvail) {
      $('set-defender-absent').textContent = 'Windows Defender (WinDefend / Add-MpPreference) is not installed on this host.';
    }

    // Pooled deps button
    const depsBtn = $('btn-clear-pooled-deps');
    const hasLocks = (snap.scan?.builds || []).some((b) => b.locked);
    depsBtn.disabled = (snap.scan?.pioLibdepsBytes || 0) === 0 || hasLocks;

    // Optional AIM Update row
    const aimPrereq = snap.prerequisites?.aimToolkit || {};
    const updateRow = $('settings-aim-update-row');
    if (aimPrereq.installed && aimPrereq.updateAvailable) {
      updateRow.classList.remove('hidden');
      $('settings-aim-update-note').textContent = `Installed ${aimPrereq.installedVersion} → Latest ${aimPrereq.latestVersion} (reboot may be required).`;
    } else {
      updateRow.classList.add('hidden');
    }

    // Uninstall / Disconnect section
    const otherDisks = Number(snap.otherAimDisksCount || 0);
    const uninstallLbl = $('btn-uninstall-label');
    const uninstallShield = $('btn-uninstall-shield');
    if (isAdopted) {
      $('uninstall-title').textContent = 'Disconnect & Return to Dormant';
      $('uninstall-desc').textContent = 'Detaches tracked project junctions safely (0 UAC, never unmounts or wipes the external RAMDisk).';
      if (uninstallLbl) {
        uninstallLbl.textContent = 'Disconnect';
        if (uninstallLbl.dataset) uninstallLbl.dataset.idleLabel = 'Disconnect';
      }
      if (uninstallShield) uninstallShield.classList.add('hidden');
      $('uninstall-driver-wrap').classList.add('hidden');
      $('uninstall-driver-guard-note').classList.add('hidden');
    } else {
      $('uninstall-title').textContent = 'Remove RAMDisk & Return to Dormant';
      $('uninstall-desc').textContent = 'Detaches tracked junctions first, then unmounts this managed RAMDisk via Elevated Execution.';
      if (uninstallLbl) {
        uninstallLbl.textContent = 'Remove';
        if (uninstallLbl.dataset) uninstallLbl.dataset.idleLabel = 'Remove';
      }
      if (uninstallShield) uninstallShield.classList.remove('hidden');
      $('uninstall-driver-wrap').classList.remove('hidden');
      const chkDriver = $('chk-uninstall-driver');
      const guardNote = $('uninstall-driver-guard-note');
      if (otherDisks > 0) {
        chkDriver.checked = false;
        chkDriver.disabled = true;
        guardNote.textContent = `Disabled: ${otherDisks} other AIM virtual disk(s) detected. Uninstalling the driver would destroy all AIM disks.`;
        guardNote.classList.remove('hidden');
      } else {
        chkDriver.disabled = false;
        guardNote.classList.add('hidden');
      }
    }

    recomputeSettingsDirtyUi();
  }

  // ---------- View Rendering ----------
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
      const autoRows = [
        {
          name: 'AIM Toolkit',
          text: aim.installed
            ? aim.updateAvailable
              ? `${aim.installedVersion} \u2192 ${aim.latestVersion}`
              : `${aim.installedVersion || 'Installed'}`
            : 'will auto-install',
          cls: aim.installed ? 'live' : 'info',
          title: aim.installed
            ? aim.updateAvailable
              ? `Installed ${aim.installedVersion}, latest ${aim.latestVersion}`
              : `Installed (${aim.installedVersion || 'detected'})`
            : 'Downloads and installs automatically from SourceForge',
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
      $('dormant-update-aim-label').textContent = `Update AIM Toolkit (${aim.installedVersion} → ${aim.latestVersion}, reboot may be required)`;
    } else {
      updateRow.classList.add('hidden');
      $('dormant-update-aim').checked = false;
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
  }

  function renderActiveDashboard(snap) {
    const scan = snap.scan || {};
    const total = Math.max(1, Number(scan.totalBytes || 0));
    const buildsB = Number(scan.buildsBytes || 0);
    const cachesB = Number(scan.cachesBytes || 0);
    const pluginsB = Number(scan.pluginsBytes || 0);
    const otherB = Number(scan.otherBytes || 0);
    const freeB = Number(scan.freeBytes || 0);

    $('usage-summary-text').textContent = `${formatBytesMB(scan.usedBytes)} / ${formatBytesMB(scan.totalBytes)}`;
    const pct = (b) => `${Math.max(0, Math.min(100, (b / total) * 100)).toFixed(2)}%`;

    $('seg-builds').style.width = pct(buildsB);
    $('seg-caches').style.width = pct(cachesB);
    $('seg-plugins').style.width = pct(pluginsB);
    $('seg-plugins').classList.toggle('hidden', pluginsB <= 0);
    $('seg-other').style.width = pct(otherB);
    $('seg-other').classList.toggle('hidden', otherB <= 0);

    const legend = $('usage-legend');
    legend.innerHTML = '';
    const legItems = [
      { cls: 'builds', label: `Active Builds: ${formatBytesMB(buildsB)}`, show: true },
      { cls: 'caches', label: `Shared Caches: ${formatBytesMB(cachesB)}`, show: true },
      { cls: 'plugins', label: `Plugin Data: ${formatBytesMB(pluginsB)}`, show: pluginsB > 0 },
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

    const cs = scan.ccacheStats;
    const hitStr = cs && cs.hitRate != null ? `${cs.hitRate}%` : '—';
    const maxMb = snap.config?.build?.ccacheMaxSizeMB || 2048;
    const usedMb = cs ? cs.cacheSizeMB : 0;
    $('ccache-stats-line').textContent = `Cache: ${usedMb} MB / ${maxMb} MB · Hit rate: ${hitStr}`;

    const builds = scan.builds || [];
    const anyBuildLocked = builds.some((b) => b.locked);
    const compilerTempBytes = Number(scan.compilerCacheBytes || 0) + Number(scan.tempBytes || 0);
    $('btn-clear-caches').disabled = compilerTempBytes === 0 || anyBuildLocked;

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
      delBtn.disabled = b.locked;
      delBtn.innerHTML = '<span class="clear-audit-progress"></span><span class="clear-audit-label" data-idle-label="Delete">Delete</span>';
      delBtn.addEventListener('click', () => {
        handleTwoClickConfirm(delBtn, 'delete-build', b.projectKey, () => {
          runAction('delete-build', { projectKey: b.projectKey });
        });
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
      delBtn.disabled = p.locked;
      delBtn.innerHTML = '<span class="clear-audit-progress"></span><span class="clear-audit-label" data-idle-label="Delete">Delete</span>';
      delBtn.addEventListener('click', () => {
        handleTwoClickConfirm(delBtn, 'delete-plugin', p.pluginName, () => {
          runAction('delete-plugin-data', { pluginName: p.pluginName });
        });
      });
      actions.appendChild(delBtn);

      row.append(main, actions);
      pluginsList.appendChild(row);
    }
  }

  function renderJobProgress({ card, titleEl, phaseEl, badgeEl, logEl }, job, defaultTitle = 'Running Job') {
    if (!card) return;
    if (!job) {
      card.classList.add('hidden');
      return;
    }
    card.classList.remove('hidden');
    if (titleEl) {
      const rawTitle = job.action && job.action !== 'job' ? job.action : defaultTitle;
      titleEl.textContent = rawTitle;
    }
    if (phaseEl) phaseEl.textContent = job.message || '';
    if (badgeEl) {
      if (job.elevatedState) {
        badgeEl.textContent = job.elevatedState;
        badgeEl.classList.remove('hidden');
      } else {
        badgeEl.classList.add('hidden');
      }
    }
    if (logEl) {
      const logs = job.logs || [];
      logEl.classList.toggle('hidden', logs.length === 0);
      logEl.textContent = logs.join('\n');
      logEl.scrollTop = logEl.scrollHeight;
    }
  }

  function syncJobProgressViews(snap) {
    const activeJob = snap?.activeJob || null;
    const useSettingsDockJob = Boolean(
      ui.settingsOpen &&
        ((activeJob && (ui.settingsApplying || activeJob.action === 'Rebuild')) ||
          (ui.settingsApplying && ui.settingsApplyingTitle === 'Rebuild'))
    );
    const dockJob = useSettingsDockJob
      ? activeJob || { action: 'Rebuild', message: 'Starting RAMDisk rebuild…', elevatedState: null, logs: [] }
      : null;

    renderJobProgress(
      {
        card: $('job-progress-card'),
        titleEl: $('job-title'),
        phaseEl: $('job-phase-text'),
        badgeEl: $('job-elev-badge'),
        logEl: $('job-log-output'),
      },
      useSettingsDockJob ? null : activeJob,
      'Running Job'
    );

    renderJobProgress(
      {
        card: $('settings-job-popover'),
        titleEl: $('settings-job-title'),
        phaseEl: $('settings-job-phase-text'),
        badgeEl: $('settings-job-elev-badge'),
        logEl: $('settings-job-log-output'),
      },
      dockJob,
      ui.settingsApplyingTitle || 'Applying Settings'
    );
  }

  function applySnapshot(snap) {
    if (!snap) return;
    ui.snapshot = snap;
    if (Number.isFinite(snap.seq) && snap.seq > ui.seq) {
      ui.seq = snap.seq;
    }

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
    } else {
      statusBadge.textContent = 'Dormant';
    }

    const errBanner = $('global-error-banner');
    if (!snap.lastError) {
      ui.suppressedGlobalError = null;
    }
    const suppressGlobalErr =
      ui.settingsApplying ||
      (Boolean(snap.lastError) && snap.lastError === ui.suppressedGlobalError);
    if (snap.lastError && !suppressGlobalErr) {
      errBanner.textContent = snap.lastError;
      errBanner.classList.remove('hidden');
    } else {
      errBanner.classList.add('hidden');
    }

    // Active job progress card (docked in Settings footer during Settings rebuild/apply)
    syncJobProgressViews(snap);

    $('btn-settings').classList.toggle('hidden', cfg.state === 'dormant');
    $('btn-settings').disabled = ui.settingsApplying;
    $('btn-settings').setAttribute('aria-expanded', String(ui.settingsOpen));

    if (cfg.state === 'dormant') {
      ui.settingsOpen = false;
    }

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
    }
  }

  // ---------- Long-Poll Cursor Loop ----------
  async function refreshState(signal = undefined, gen = ui.pollGen, { cached = false } = {}) {
    try {
      const res = await apiPostJson('/api/state', cached ? { cached: true } : {}, signal);
      if (gen !== ui.pollGen) return;
      if (res?.state) applySnapshot(res.state);
    } catch (err) {
      if (signal?.aborted || err?.name === 'AbortError' || gen !== ui.pollGen) return;
      showToast(`Failed to refresh state: ${err.message}`, true);
    }
  }

  function cancelPoll() {
    ui.pollGen++;
    if (ui.pollAbort) {
      ui.pollAbort.abort();
      ui.pollAbort = null;
    }
    ui.pollRunning = false;
  }

  async function startPollLoop() {
    if (ui.pollRunning || !ui.paneVisible) return;
    const gen = ++ui.pollGen;
    ui.pollRunning = true;

    const initAc = new AbortController();
    ui.pollAbort = initAc;
    try {
      await refreshState(initAc.signal, gen, { cached: true });
    } finally {
      if (ui.pollAbort === initAc) ui.pollAbort = null;
    }

    while (ui.pollRunning && ui.paneVisible && gen === ui.pollGen) {
      const ac = new AbortController();
      ui.pollAbort = ac;
      try {
        const res = await apiPostJson('/api/stream', { sinceSeq: ui.seq, waitMs: 12000 }, ac.signal);
        if (gen !== ui.pollGen) break;
        if (res?.state) applySnapshot(res.state);
      } catch {
        if (ac.signal.aborted || !ui.paneVisible || gen !== ui.pollGen) break;
        await new Promise((r) => setTimeout(r, 900));
      } finally {
        if (ui.pollAbort === ac) ui.pollAbort = null;
      }
    }

    if (gen === ui.pollGen) {
      ui.pollRunning = false;
    }
  }

  // ---------- Event Wiring ----------
  $('btn-refresh').addEventListener('click', () => runAction('refresh'));

  $('btn-settings').addEventListener('click', () => {
    if (ui.settingsApplying) return;
    ui.settingsOpen = !ui.settingsOpen;
    if (!ui.settingsOpen) {
      ui.rebuildConfirmOpen = false;
      $('rebuild-modal')?.classList.add('hidden');
      setSettingsError(null);
    }
    if (ui.snapshot) applySnapshot(ui.snapshot);
  });

  $('btn-settings-back').addEventListener('click', () => {
    if (ui.settingsApplying || ui.rebuildConfirmOpen) return;
    ui.settingsOpen = false;
    ui.rebuildConfirmOpen = false;
    $('rebuild-modal').classList.add('hidden');
    setSettingsError(null);
    if (ui.snapshot) applySnapshot(ui.snapshot);
  });

  $('adopt-disk-select').addEventListener('change', () => {
    if (ui.snapshot) renderDormant(ui.snapshot);
  });

  $('btn-toggle-create-new').addEventListener('click', () => {
    ui.forceCreateNewForm = !ui.forceCreateNewForm;
    if (ui.snapshot) renderDormant(ui.snapshot);
  });

  $('adopt-root-subfolder').addEventListener('input', () => {
    $('adopt-root-subfolder').dataset.userEdited = '1';
  });

  $('btn-adopt-disk').addEventListener('click', async () => {
    const driveLetter = $('adopt-disk-select').value || ui.snapshot?.detectedAimDisks?.[0]?.driveLetter;
    const rootSubfolder = $('adopt-root-subfolder').value.trim();
    const res = await runAction('adopt', { driveLetter, rootSubfolder });
    if (res?.ok) {
      delete $('adopt-root-subfolder').dataset.userEdited;
    }
  });

  $('inst-size').addEventListener('input', () => {
    $('inst-size').dataset.userEdited = '1';
  });

  $('inst-dynamic').addEventListener('change', () => {
    if (ui.snapshot) renderDormant(ui.snapshot);
  });

  $('inst-ccache').addEventListener('change', () => {
    if (!$('inst-ccache').disabled) {
      $('ccache-tradeoff-callout').classList.toggle('hidden', $('inst-ccache').checked);
    }
  });

  $('btn-install').addEventListener('click', () => {
    runAction('install', {
      driveLetter: $('inst-drive').value,
      sizeGB: Number($('inst-size').value),
      blockSizeExp: Number($('inst-block').value),
      label: $('inst-label').value.trim(),
      dynamic: $('inst-dynamic').checked,
      defenderExclusion: $('inst-defender').checked,
      rootSubfolder: $('inst-subfolder').value.trim(),
      ccacheMaxSizeMB: Number($('inst-ccache-size').value),
      installCcache: $('inst-ccache').checked && !$('inst-ccache').disabled,
      updateAim: $('dormant-update-aim').checked,
      localInstallerPath: $('inst-local-aim').value.trim(),
    });
  });

  $('btn-clear-caches').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-clear-caches'), 'clear-caches', 'global', () => {
      runAction('clear-caches');
    });
  });

  $('btn-prune-orphans').addEventListener('click', () => runAction('prune-orphans'));
  $('btn-remount').addEventListener('click', () => runAction('mount'));
  $('btn-recheck-unmounted').addEventListener('click', () => runAction('recheck'));
  $('btn-recheck-reboot').addEventListener('click', () => runAction('recheck'));
  $('btn-unmounted-settings').addEventListener('click', () => {
    ui.settingsOpen = true;
    if (ui.snapshot) applySnapshot(ui.snapshot);
  });
  $('btn-unmounted-dormant').addEventListener('click', async () => {
    const res = await runAction('return-to-dormant');
    if (res?.ok) delete $('adopt-root-subfolder').dataset.userEdited;
  });
  $('btn-disconnect-unmounted').addEventListener('click', async () => {
    const res = await runAction('disconnect');
    if (res?.ok) delete $('adopt-root-subfolder').dataset.userEdited;
  });
  $('btn-reboot-dormant').addEventListener('click', async () => {
    const res = await runAction('return-to-dormant');
    if (res?.ok) delete $('adopt-root-subfolder').dataset.userEdited;
  });

  $('btn-take-over').addEventListener('click', () => runAction('take-over'));

  for (const spec of SETTINGS_INPUTS) {
    const el = spec.el();
    if (!el) continue;
    const ev = el.tagName === 'SELECT' || el.type === 'checkbox' ? 'change' : 'input';
    el.addEventListener(ev, () => {
      if (ui.rebuildConfirmOpen) {
        ui.rebuildConfirmOpen = false;
        $('rebuild-modal')?.classList.add('hidden');
      }
      recomputeSettingsDirtyUi();
    });
  }

  $('btn-settings-reset').addEventListener('click', () => {
    if (ui.settingsApplying || ui.rebuildConfirmOpen) return;
    ui.dirtyFields.clear();
    ui.draftValues.clear();
    ui.rebuildConfirmOpen = false;
    $('rebuild-modal').classList.add('hidden');
    setSettingsError(null);
    if (ui.snapshot) populateSettingsFromSnapshot(ui.snapshot, true);
  });

  $('btn-dismiss-settings-error')?.addEventListener('click', () => {
    setSettingsError(null);
    recomputeSettingsDirtyUi();
  });

  function collectSettingsPayload() {
    return {
      volume: {
        driveLetter: $('set-drive').value,
        sizeGB: parseOptionalIntInput($('set-size').value),
        blockSizeExp: parseOptionalIntInput($('set-block').value),
        label: $('set-label').value.trim(),
        dynamic: $('set-dynamic').checked,
        defenderExclusion: $('set-defender').checked,
      },
      build: {
        rootSubfolder: $('set-subfolder').value.trim(),
        ccacheEnabled: $('set-ccache-enabled').checked,
        ccacheMaxSizeMB: parseOptionalIntInput($('set-ccache-max').value),
        ccachePath: $('set-ccache-path').value.trim(),
        vmWarmupEnabled: $('set-warmup-enabled').checked,
        vmWarmupTriggerMB: parseOptionalIntInput($('set-warmup-trigger').value),
        vmWarmupTargetMB: parseOptionalIntInput($('set-warmup-target').value),
        lowSpaceWarnMB: parseOptionalIntInput($('set-low-space').value),
        generateManualReadme: $('set-manual-readme').checked,
      },
    };
  }

  function renderRebuildDiff(oldVol, nextVol) {
    const diffEl = $('rebuild-diff-list');
    if (!diffEl) return;
    const oldDyn = oldVol.dynamic ? 'Dynamic' : 'Static';
    const nextDyn = nextVol.dynamic ? 'Dynamic' : 'Static';
    const parts = [
      {
        changed: nextVol.driveLetter !== oldVol.driveLetter,
        text:
          nextVol.driveLetter !== oldVol.driveLetter
            ? `${oldVol.driveLetter}:\\ \u2192 ${nextVol.driveLetter}:\\`
            : `${nextVol.driveLetter}:\\`,
      },
      {
        changed: nextVol.sizeGB !== oldVol.sizeGB,
        text:
          nextVol.sizeGB !== oldVol.sizeGB
            ? `${oldVol.sizeGB} GB \u2192 ${nextVol.sizeGB} GB`
            : `${nextVol.sizeGB} GB`,
      },
      {
        changed: Boolean(nextVol.dynamic) !== Boolean(oldVol.dynamic),
        text:
          Boolean(nextVol.dynamic) !== Boolean(oldVol.dynamic)
            ? `${oldDyn} \u2192 ${nextDyn}`
            : nextDyn,
      },
      {
        changed: nextVol.blockSizeExp !== oldVol.blockSizeExp,
        text:
          nextVol.blockSizeExp !== oldVol.blockSizeExp
            ? `Block ${formatBlockSizeShort(oldVol.blockSizeExp)} \u2192 ${formatBlockSizeShort(nextVol.blockSizeExp)}`
            : `Block ${formatBlockSizeShort(nextVol.blockSizeExp)}`,
      },
      {
        changed: nextVol.label !== oldVol.label,
        text:
          nextVol.label !== oldVol.label
            ? `Label '${oldVol.label}' \u2192 '${nextVol.label}'`
            : `Label '${nextVol.label}'`,
      },
    ];

    diffEl.innerHTML = '';
    diffEl.textContent = '';
    parts.forEach((item, idx) => {
      if (idx > 0) {
        const sep = document.createElement('span');
        sep.className = 'rebuild-diff-sep';
        sep.textContent = '\u00b7';
        diffEl.appendChild(sep);
      }
      const span = document.createElement('span');
      span.className = item.changed ? 'rebuild-diff-changed' : 'rebuild-diff-item';
      span.textContent = item.text;
      diffEl.appendChild(span);
    });
  }

  $('btn-settings-apply').addEventListener('click', async () => {
    if (!ui.snapshot || ui.settingsApplying || ui.rebuildConfirmOpen) return;
    setSettingsError(null);
    const volDirty = [...ui.dirtyFields].some(
      (f) => f.startsWith('volume.') && f !== 'volume.defenderExclusion'
    );
    if (volDirty) {
      const cfg = ui.snapshot.config;
      const scan = ui.snapshot.scan || {};
      const next = collectSettingsPayload();
      renderRebuildDiff(cfg.volume, next.volume);

      const buildCount = (scan.builds || []).length;
      $('rebuild-impact-text').textContent =
        `Wipes ${buildCount} build(s) (${formatBytesMB(scan.buildsBytes)}), caches (${formatBytesMB(scan.cachesBytes)}), and plugin data (${formatBytesMB(scan.pluginsBytes)}). Tracked junctions will be relinked automatically.`;

      const lockedBuild = (scan.builds || []).find((b) => b.locked);
      const lockedPlugin = (scan.plugins || []).find((p) => p.locked);
      const blockerEl = $('rebuild-lock-blocker');
      if (lockedBuild || lockedPlugin) {
        const msg = lockedPlugin
          ? `Blocked: plugin '${lockedPlugin.pluginName}' holds an active lock (PID ${lockedPlugin.locks[0].pid}).`
          : `Blocked: build '${lockedBuild.projectKey}' holds an active lock (PID ${lockedBuild.locks[0].pid}).`;
        blockerEl.textContent = msg;
        blockerEl.classList.remove('hidden');
        $('btn-confirm-rebuild').disabled = true;
      } else {
        blockerEl.classList.add('hidden');
        $('btn-confirm-rebuild').disabled = false;
      }
      setRebuildConfirmOpen(true);
      return;
    }

    ui.settingsApplying = true;
    ui.settingsApplyingTitle = 'Applying Settings';
    recomputeSettingsDirtyUi();
    syncJobProgressViews(ui.snapshot);
    if ($('btn-settings')) $('btn-settings').disabled = true;
    const res = await runAction('apply-settings', collectSettingsPayload(), { suppressErrorToast: true });
    ui.settingsApplying = false;
    ui.settingsApplyingTitle = null;
    if (res?.ok) {
      ui.dirtyFields.clear();
      ui.draftValues.clear();
      ui.suppressedGlobalError = null;
      setSettingsError(null);
      if (ui.snapshot) populateSettingsFromSnapshot(ui.snapshot, true);
      syncJobProgressViews(ui.snapshot);
      if ($('btn-settings')) $('btn-settings').disabled = false;
      showToast('Settings applied.');
    } else if (!res?.busy) {
      const errMsg = res?.error || 'Failed to apply settings.';
      ui.suppressedGlobalError = errMsg;
      setSettingsError(errMsg);
      if (ui.snapshot) applySnapshot(ui.snapshot);
      else {
        recomputeSettingsDirtyUi();
        syncJobProgressViews(ui.snapshot);
      }
    } else {
      recomputeSettingsDirtyUi();
      syncJobProgressViews(ui.snapshot);
      if ($('btn-settings')) $('btn-settings').disabled = false;
    }
  });

  $('btn-cancel-rebuild').addEventListener('click', () => {
    setRebuildConfirmOpen(false);
  });

  $('btn-confirm-rebuild').addEventListener('click', async () => {
    if (ui.settingsApplying) return;
    const payload = {
      ...collectSettingsPayload(),
      confirmRebuild: true,
      forceDismount: $('rebuild-force-dismount').checked,
    };
    ui.rebuildConfirmOpen = false;
    $('rebuild-modal').classList.add('hidden');
    ui.settingsApplying = true;
    ui.settingsApplyingTitle = 'Rebuild';
    setSettingsError(null);
    recomputeSettingsDirtyUi();
    syncJobProgressViews(ui.snapshot);
    if ($('btn-settings')) $('btn-settings').disabled = true;

    const res = await runAction('apply-settings', payload, { suppressErrorToast: true });
    ui.settingsApplying = false;
    ui.settingsApplyingTitle = null;
    if (res?.ok) {
      ui.dirtyFields.clear();
      ui.draftValues.clear();
      ui.suppressedGlobalError = null;
      setSettingsError(null);
      if (ui.snapshot) populateSettingsFromSnapshot(ui.snapshot, true);
      syncJobProgressViews(ui.snapshot);
      if ($('btn-settings')) $('btn-settings').disabled = false;
      showToast('RAMDisk rebuilt successfully.');
    } else if (!res?.busy) {
      const errMsg = res?.error || 'Failed to rebuild RAMDisk.';
      ui.suppressedGlobalError = errMsg;
      setSettingsError(errMsg);
      if (ui.snapshot) applySnapshot(ui.snapshot);
      else {
        recomputeSettingsDirtyUi();
        syncJobProgressViews(ui.snapshot);
      }
    } else {
      recomputeSettingsDirtyUi();
      syncJobProgressViews(ui.snapshot);
      if ($('btn-settings')) $('btn-settings').disabled = false;
    }
  });

  $('btn-clear-pooled-deps').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-clear-pooled-deps'), 'clear-pooled-deps', 'global', async () => {
      const res = await runAction('clear-pooled-deps');
      if (res?.ok) showToast('Cleared pooled PlatformIO dependencies.');
    });
  });

  $('btn-settings-update-aim').addEventListener('click', () => {
    runAction('update-aim', { updateAim: true });
  });

  $('btn-uninstall').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-uninstall'), 'uninstall', 'global', async () => {
      const uninstallDriver =
        !$('uninstall-driver-wrap').classList.contains('hidden') && $('chk-uninstall-driver').checked;
      const res = await runAction('uninstall', { uninstallDriver });
      if (res?.ok) {
        ui.settingsOpen = false;
        ui.dirtyFields.clear();
        ui.draftValues.clear();
        delete $('adopt-root-subfolder').dataset.userEdited;
        showToast('Returned to Dormant state.');
      }
    });
  });

  // ---------- Visibility & Lifecycle Management ----------
  function computePaneVisible() {
    if (document.visibilityState === 'hidden') return false;
    const docEl = document.documentElement;
    return docEl.clientWidth > 16 && docEl.clientHeight > 16;
  }

  function updatePaneVisibility() {
    const visible = computePaneVisible();
    if (visible === ui.paneVisible) return;
    ui.paneVisible = visible;
    if (!visible) {
      disarmConfirm();
      cancelPoll();
    } else {
      startPollLoop();
    }
  }

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      disarmConfirm();
      if (ui.rebuildConfirmOpen) {
        setRebuildConfirmOpen(false);
      }
    }
  });
  window.addEventListener('blur', disarmConfirm);
  window.addEventListener('pagehide', () => {
    disarmConfirm();
    cancelPoll();
  });
  document.addEventListener('visibilitychange', updatePaneVisibility);
  if (typeof ResizeObserver === 'function') {
    new ResizeObserver(updatePaneVisibility).observe(document.documentElement);
  }

  const initStateEl = $('crb-initial-state');
  if (initStateEl && initStateEl.textContent) {
    try {
      const initState = JSON.parse(initStateEl.textContent);
      if (initState && initState.config) {
        applySnapshot(initState);
      }
    } catch {}
  }

  ui.paneVisible = computePaneVisible();
  if (ui.paneVisible) {
    startPollLoop();
  }
})();
