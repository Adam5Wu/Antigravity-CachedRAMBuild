/*
 * Cached RAM Build Auxiliary Side Pane Frontend.
 * Uses window.sidecar.fetch + preload.js theme tokens + cursor long-polling on POST /api/stream.
 */
(() => {
  const $ = (id) => document.getElementById(id);

  const CONFIRM_GUARD_MS = 250;
  const CONFIRM_TIMEOUT_MS = 1500;
  const DOCK_JOB_AUTOCLOSE_MS = 5000;
  const COMPACT_SUCCESS_AUTOCLOSE_MS = 3600;
  const DELAYED_PROGRESS_MS = 200;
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
    browseOpen: false,
    migrationProbeBusy: false,
    armedConfirm: null, // { el, role, key, armedAt, timerId }
    rebuildConfirmOpen: false,
    rebuildModal: null, // { mode: 'rebuild'|'update-aim', migrationPlan, ... }
    aimTrustModal: null, // { action, payload, opOpts, trust, resolutionPlan, code, selectedOptionId, optionCards }
    activeOp: null, // { action, title, message, lockView, progressVisible, progressTimerId, isSettingsApply }
    jobProgress: null, // { status, title, elevatedState, priorLines, initialLine, serverLines, extraLines, outcome, compact, persistent, autoCloseMs, timerId }
    jobPopoverHovered: false,
    jobPopoverFocused: false,
    lastRenderedJobLogText: null,
    lastSeenServerError: null,
    initialized: false,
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
      const err = new Error(`HTTP ${res.status}`);
      err.httpStatus = res.status;
      throw err;
    }
    if (!res.ok) {
      const err = new Error(data?.error || `HTTP ${res.status}`);
      err.httpStatus = res.status;
      err.code = data?.code ?? null;
      err.trust = data?.trust ?? null;
      err.resolutionPlan = data?.resolutionPlan ?? null;
      err.migrationPlan = data?.migrationPlan ?? null;
      err.state = data?.state ?? null;
      throw err;
    }
    return data;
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

  // ---------- Shared View-Locking, Progress & Operation Facility ----------
  function isOperationLocked() {
    const snap = ui.snapshot;
    const cfg = snap?.config;
    return Boolean(
      (ui.activeOp && ui.activeOp.lockView) ||
      snap?.activeJob ||
      cfg?.state === 'rebuilding' ||
      cfg?.state === 'provisioning'
    );
  }

  function isViewLocked() {
    return Boolean(ui.rebuildConfirmOpen || ui.aimTrustModal || ui.migrationProbeBusy || isOperationLocked());
  }

  function renderTrustDiffList(containerEl, trust) {
    if (!containerEl) return;
    containerEl.innerHTML = '';
    containerEl.textContent = '';
    const changes = Array.isArray(trust?.changedFiles) ? trust.changedFiles : [];
    if (changes.length === 0) {
      const row = document.createElement('div');
      row.className = 'trust-diff-row';
      const nameEl = document.createElement('span');
      nameEl.className = 'trust-diff-name';
      const shortDigest = trust?.manifestSha256 ? String(trust.manifestSha256).slice(0, 12) : 'unknown';
      nameEl.textContent = `Checksum ${shortDigest}\u2026`;
      const kindEl = document.createElement('span');
      kindEl.className = `trust-diff-kind ${trust?.status === 'drifted' ? 'modified' : 'added'}`;
      kindEl.textContent = trust?.status || 'unrecorded';
      row.append(nameEl, kindEl);
      containerEl.appendChild(row);
      return;
    }
    for (const ch of changes) {
      const row = document.createElement('div');
      row.className = 'trust-diff-row';
      const nameEl = document.createElement('span');
      nameEl.className = 'trust-diff-name';
      nameEl.textContent = ch.name;
      const kindEl = document.createElement('span');
      const kind = ch.kind || 'modified';
      kindEl.className = `trust-diff-kind ${kind}`;
      kindEl.textContent = kind;
      if (ch.recordedSha256 || ch.actualSha256) {
        row.title = `${ch.recordedSha256 || 'none'} \u2192 ${ch.actualSha256 || 'none'}`;
      }
      row.append(nameEl, kindEl);
      containerEl.appendChild(row);
    }
  }

  function formatTrustSummaryText(trust) {
    if (trust?.status === 'unrecorded') {
      return `AIM Toolkit v${trust.installedVersion || '?'} is not trusted yet. Confirming will save checksums for your installed files.`;
    }
    return `Installed AIM Toolkit files changed (${trust?.recordedVersion || '?'} \u2192 ${trust?.installedVersion || '?'}). Confirming will update the saved checksums.`;
  }

  function getSelectedTrustOption() {
    const modal = ui.aimTrustModal;
    const opts = Array.isArray(modal?.resolutionPlan?.options) ? modal.resolutionPlan.options : [];
    if (opts.length === 0) return null;
    return opts.find((o) => o.id === modal.selectedOptionId) || opts[0];
  }

  function syncAimTrustModalSelection() {
    const modal = ui.aimTrustModal;
    if (!modal) return;
    const selected = getSelectedTrustOption();
    const cards = Array.isArray(modal.optionCards) ? modal.optionCards : [];
    for (const item of cards) {
      if (item?.radio) item.radio.checked = item.id === selected?.id;
      if (item?.card) item.card.classList.toggle('is-selected', item.id === selected?.id);
    }

    const plan = modal.resolutionPlan || {};
    const isDestructive = Boolean(selected?.destructive);
    const disksWrap = $('aim-trust-disks-warning');
    if (disksWrap) {
      if (isDestructive) {
        const disks = Array.isArray(plan.affectedDisks) ? plan.affectedDisks : [];
        disksWrap.innerHTML = '';
        disksWrap.textContent = '';
        disksWrap.className = 'callout warn';
        if (disks.length === 0) {
          disksWrap.textContent = 'No active RAMDisks will be affected.';
        } else {
          const titleLine = document.createElement('div');
          titleLine.textContent = `RAMDisks that will be wiped (${disks.length}):`;
          disksWrap.appendChild(titleLine);
          for (const d of disks) {
            const line = document.createElement('div');
            line.className = 'trust-disk-item';
            line.textContent = `\u2022 ${d.impactSummary || `${d.driveLetter}:\\ (${d.sizeGB} GB): all files will be lost.`}`;
            disksWrap.appendChild(line);
          }
        }
        disksWrap.classList.remove('hidden');
      } else {
        disksWrap.classList.add('hidden');
      }
    }

    const forceWrap = $('aim-trust-force-dismount-wrap');
    if (forceWrap) {
      forceWrap.classList.toggle('hidden', !(isDestructive && Boolean(plan.hasMountedDisks)));
    }
    if (!isDestructive && $('aim-trust-force-dismount')) {
      $('aim-trust-force-dismount').checked = false;
    }

    disarmConfirm();

    const btn = $('btn-confirm-aim-trust');
    const btnLbl = $('btn-confirm-aim-trust-label');
    const labelText = selected?.submitButtonLabel || 'Trust & Continue';
    if (btnLbl) {
      btnLbl.textContent = labelText;
      if (btnLbl.dataset) btnLbl.dataset.idleLabel = labelText;
    }
    if (btn) {
      const variant = selected?.buttonVariant || 'warn';
      btn.className = `btn ${variant} clear-audit-btn`;
      btn.disabled = isOperationLocked();
    }
  }

  function syncRebuildConfirmButtonState() {
    const btn = $('btn-confirm-rebuild');
    if (!btn) return;
    const blockerEl = $('rebuild-lock-blocker');
    const hasLockBlocker = Boolean(blockerEl && !blockerEl.classList.contains('hidden'));
    btn.disabled = isOperationLocked() || hasLockBlocker;
  }

  function openAimTrustModal({ action, payload = {}, opOpts = {}, trust = null, resolutionPlan = null, code = null }) {
    if (ui.jobProgress?.status === 'error') {
      clearJobProgress({ sync: false });
    }
    const plan = resolutionPlan || {
      scenario: trust?.status || 'unrecorded',
      severity: trust?.status === 'signature_invalid' ? 'error' : 'warn',
      headline: formatTrustSummaryText(trust),
      detail: '',
      defaultOption: 'trust_current',
      options: [
        {
          id: 'trust_current',
          label: 'Trust current installation',
          description: 'Saves checksums for your installed files.',
          submitButtonLabel: 'Trust & Continue',
          buttonVariant: 'warn',
          destructive: false,
          discouraged: false,
        },
      ],
      affectedDisks: [],
      hasMountedDisks: false,
      diffFiles: Array.isArray(trust?.changedFiles) ? trust.changedFiles : [],
    };
    const defaultOpt = plan.defaultOption || plan.options?.[0]?.id || 'trust_current';
    const optionCards = [];
    ui.aimTrustModal = {
      action,
      payload: { ...payload },
      opOpts: { ...opOpts },
      trust,
      resolutionPlan: plan,
      code,
      selectedOptionId: defaultOpt,
      optionCards,
    };

    const titleEl = $('aim-trust-modal-title');
    if (titleEl) {
      const heading =
        code === 'AIM_PINNED_UNAVAILABLE'
          ? 'Verified AIM Toolkit Unavailable'
          : 'Verify AIM Toolkit';
      titleEl.textContent = opOpts?.title ? `${heading} \u2014 ${opOpts.title}` : heading;
    }

    const summaryEl = $('aim-trust-summary');
    if (summaryEl) {
      summaryEl.className = `callout ${plan.severity === 'error' ? 'error' : 'warn'}`;
      summaryEl.textContent = plan.headline || formatTrustSummaryText(trust);
    }

    const detailEl = $('aim-trust-detail');
    if (detailEl) {
      if (plan.detail) {
        detailEl.textContent = plan.detail;
        detailEl.classList.remove('hidden');
      } else {
        detailEl.textContent = '';
        detailEl.classList.add('hidden');
      }
    }

    const diffList = $('aim-trust-diff-list');
    const diffHeading = $('aim-trust-diff-heading');
    const diffItems = Array.isArray(plan.diffFiles) ? plan.diffFiles : [];
    const showDiff = diffItems.length > 0 || (trust && trust.status === 'unrecorded' && code !== 'AIM_PINNED_UNAVAILABLE');
    if (diffHeading) diffHeading.classList.toggle('hidden', !showDiff);
    if (diffList) {
      diffList.classList.toggle('hidden', !showDiff);
      if (showDiff) {
        renderTrustDiffList(diffList, { ...(trust || {}), changedFiles: diffItems });
      }
    }

    const optionsEl = $('aim-trust-options');
    if (optionsEl) {
      optionsEl.innerHTML = '';
      optionsEl.textContent = '';
      const opts = Array.isArray(plan.options) ? plan.options : [];
      for (const opt of opts) {
        const card = document.createElement('label');
        card.className = `trust-option-card${opt.discouraged ? ' is-discouraged' : ''}${opt.id === defaultOpt ? ' is-selected' : ''}`;
        const radio = document.createElement('input');
        radio.type = 'radio';
        radio.name = 'aim-trust-option';
        radio.value = opt.id;
        radio.checked = opt.id === defaultOpt;
        radio.addEventListener('change', () => {
          if (!ui.aimTrustModal) return;
          ui.aimTrustModal.selectedOptionId = opt.id;
          syncAimTrustModalSelection();
        });
        const body = document.createElement('div');
        body.className = 'trust-option-body';
        const header = document.createElement('div');
        header.className = 'trust-option-header';
        header.textContent = opt.label || opt.id;
        body.appendChild(header);
        if (opt.description) {
          const desc = document.createElement('div');
          desc.className = 'trust-option-desc';
          desc.textContent = opt.description;
          body.appendChild(desc);
        }
        card.append(radio, body);
        optionsEl.appendChild(card);
        optionCards.push({ id: opt.id, card, radio });
      }
    }

    if ($('aim-trust-force-dismount')) $('aim-trust-force-dismount').checked = false;
    syncAimTrustModalSelection();
    syncViewLockUi();
  }

  function closeAimTrustModal({ cancelled = true, resumeLine = null } = {}) {
    if (!ui.aimTrustModal) return;
    disarmConfirm();
    ui.aimTrustModal = null;
    if ($('aim-trust-force-dismount')) $('aim-trust-force-dismount').checked = false;
    if (cancelled) {
      if (ui.jobProgress?.status === 'awaiting') {
        completeJobProgress({
          outcome: 'cancelled',
          completionLine: 'Operation cancelled.',
        });
      }
    } else if (ui.jobProgress?.status === 'awaiting') {
      const jp = ui.jobProgress;
      const snapshotLines = computeJobLogLines(jp);
      const resumeText = String(resumeLine ?? '').trim();
      if (resumeText && (snapshotLines.length === 0 || snapshotLines[snapshotLines.length - 1] !== resumeText)) {
        snapshotLines.push(resumeText);
      }
      jp.priorLines = snapshotLines;
      jp.initialLine = '';
      jp.serverLines = [];
      jp.extraLines = [];
      jp.status = 'running';
      jp.outcome = null;
      jp.elevatedState = null;
      renderJobProgressState();
    }
    syncViewLockUi();
  }

  function runTrustGatedOperation(action, payload = {}, opts = {}) {
    return runOperation(action, payload, opts);
  }

  function formatJobTitle(action, fallback = 'Running Operation') {
    const raw = String(action || '').trim();
    if (!raw || raw === 'job') return fallback;
    const norm = raw.toLowerCase().replace(/[^a-z0-9]/g, '');
    const map = {
      rebuild: 'Rebuild',
      unmount: 'Removing RAMDisk',
      uninstall: 'Removing RAMDisk',
      uninstallall: 'Removing RAMDisk & Driver',
      disconnect: 'Disconnecting RAMDisk',
      returntodormant: 'Returning to Dormant',
      updateaim: 'Updating AIM Toolkit',
      setdefenderexclusion: 'Updating Defender Exclusion',
      install: 'Installing RAMDisk',
      mount: 'Remounting RAMDisk',
      finishpostrebootmount: 'Mounting RAMDisk',
      applysettings: 'Applying Settings',
      setvolumelabel: 'Updating Volume Label',
      movedriveletter: 'Moving RAMDisk Drive Letter',
      moverootsubfolder: 'Moving Root Subfolder',
      deletebuild: 'Deleting Build',
      deleteplugindata: 'Deleting Plugin Data',
      clearcaches: 'Clearing Caches',
      clearpooleddeps: 'Clearing Pooled Dependencies',
      pruneorphans: 'Pruning Orphan Builds',
    };
    if (map[norm]) return map[norm];
    return raw;
  }

  function syncFloatingDock() {
    const showSettingsFooter = Boolean(ui.settingsOpen && ui.dirtyFields.size > 0);
    $('settings-sticky-footer')?.classList.toggle('hidden', !showSettingsFooter);

    const showRebuild = Boolean(ui.settingsOpen && ui.rebuildConfirmOpen);
    $('rebuild-modal')?.classList.toggle('hidden', !showRebuild);

    const showAimTrust = Boolean(ui.aimTrustModal);
    $('aim-trust-modal')?.classList.toggle('hidden', !showAimTrust);

    const jobPop = $('dock-job-popover');
    const showJob = Boolean(jobPop && !jobPop.classList.contains('hidden'));

    const showDock = showSettingsFooter || showRebuild || showAimTrust || showJob;
    $('floating-dock')?.classList.toggle('hidden', !showDock);
  }

  function syncViewLockUi() {
    const snap = ui.snapshot;
    const opLocked = isOperationLocked();
    const viewLocked = isViewLocked();

    $('main-scroll')?.classList.toggle('is-view-locked', viewLocked);
    if ($('btn-refresh')) $('btn-refresh').disabled = viewLocked;
    if ($('btn-settings')) $('btn-settings').disabled = opLocked;

    if (ui.armedConfirm && (opLocked || (viewLocked && ui.armedConfirm.role !== 'aim-trust-confirm'))) {
      disarmConfirm();
    }
    if (ui.aimTrustModal && $('btn-confirm-aim-trust')) {
      $('btn-confirm-aim-trust').disabled = opLocked;
    }

    // Dormant view controls
    const elevReady = Boolean(snap?.prerequisites?.elevatedExec?.ready);
    const ccInstalled = Boolean(snap?.prerequisites?.ccache?.installed);
    const dormantIds = [
      'adopt-disk-select',
      'adopt-root-subfolder',
      'btn-adopt-disk',
      'btn-toggle-create-new',
      'inst-drive',
      'inst-label',
      'inst-size',
      'inst-block',
      'inst-dynamic',
      'inst-defender',
      'inst-subfolder',
      'inst-ccache-size',
      'inst-aim-source',
      'inst-local-aim',
      'dormant-update-aim',
    ];
    for (const id of dormantIds) {
      const el = $(id);
      if (el) el.disabled = viewLocked;
    }
    if ($('btn-browse-local-aim')) $('btn-browse-local-aim').disabled = ui.browseOpen || viewLocked;
    if ($('inst-ccache')) $('inst-ccache').disabled = viewLocked || ccInstalled;
    if ($('btn-install')) $('btn-install').disabled = viewLocked || !elevReady;

    // Unmounted & Reboot view controls
    const simpleIds = [
      'btn-remount',
      'btn-unmounted-settings',
      'btn-unmounted-dormant',
      'btn-recheck-unmounted',
      'btn-disconnect-unmounted',
      'btn-finish-post-reboot-mount',
      'btn-recheck-reboot',
      'btn-reboot-dormant',
    ];
    for (const id of simpleIds) {
      const el = $(id);
      if (el) el.disabled = viewLocked;
    }

    // Active view controls
    const scan = snap?.scan || {};
    const builds = scan.builds || [];
    const anyBuildLocked = builds.some((b) => b.locked);
    const compilerTempBytes = Number(scan.compilerCacheBytes || 0) + Number(scan.tempBytes || 0);
    if ($('btn-clear-caches')) {
      $('btn-clear-caches').disabled = viewLocked || compilerTempBytes === 0 || anyBuildLocked;
    }
    if ($('btn-prune-orphans')) {
      $('btn-prune-orphans').disabled = viewLocked || builds.some((b) => b.isOrphan && b.locked);
    }
    if (typeof document.querySelectorAll === 'function') {
      for (const btn of document.querySelectorAll('#builds-list button, #plugins-list button')) {
        btn.disabled = viewLocked || btn.dataset.baseDisabled === '1';
      }
    }

    if (ui.settingsOpen) {
      recomputeSettingsDirtyUi();
    } else {
      syncFloatingDock();
    }
  }

  async function runOperation(action, payload = {}, opts = {}) {
    const {
      lockView = false,
      progressDelayMs = null,
      title = 'Running Operation',
      initialMessage = 'Working…',
      completionMessage = null,
      errorTitle = 'Operation Failed',
      persistentError = false,
      isSettingsApply = false,
      successToast = null,
      clearPriorError = true,
      onSuccessBeforeApply = null,
    } = opts;

    if (ui.actionBusy) return { ok: false, busy: true };
    if (clearPriorError && ui.jobProgress?.status === 'error') {
      clearJobProgress({ sync: false });
    }
    if (ui.jobProgress?.status === 'completed') {
      clearJobProgress({ sync: false });
    }

    ui.actionBusy = true;
    const op = {
      action,
      title,
      message: initialMessage,
      lockView: Boolean(lockView),
      progressVisible: progressDelayMs === 0,
      progressTimerId: null,
      isSettingsApply: Boolean(isSettingsApply),
    };
    ui.activeOp = op;

    if (typeof progressDelayMs === 'number' && progressDelayMs > 0) {
      op.progressTimerId = setTimeout(() => {
        if (ui.activeOp !== op) return;
        op.progressVisible = true;
        syncJobProgressView(ui.snapshot);
        syncFloatingDock();
      }, progressDelayMs);
    }

    syncJobProgressView(ui.snapshot);
    syncViewLockUi();

    let res;
    try {
      res = await apiPostJson('/api/action', { action, ...payload });
    } catch (err) {
      res = {
        ok: false,
        error: err.message,
        code: err.code ?? null,
        trust: err.trust ?? null,
        resolutionPlan: err.resolutionPlan ?? null,
        migrationPlan: err.migrationPlan ?? null,
        state: err.state ?? null,
        httpStatus: err.httpStatus ?? null,
      };
    } finally {
      if (op.progressTimerId) clearTimeout(op.progressTimerId);
      ui.activeOp = null;
      ui.actionBusy = false;
    }

    if (res?.ok) {
      const completionLine =
        typeof completionMessage === 'function'
          ? completionMessage(res)
          : completionMessage ||
            (res.rebootRequired
              ? 'Operation complete — reboot required to finish.'
              : 'Operation completed.');
      const keptPopover = completeJobProgress({
        outcome: res.rebootRequired ? 'reboot' : 'success',
        completionLine,
      });
      if (typeof onSuccessBeforeApply === 'function') {
        onSuccessBeforeApply(res);
      }
      if (res.state) {
        ui.lastSeenServerError = res.state.lastError || null;
        applySnapshot(res.state);
      } else {
        syncJobProgressView(ui.snapshot);
        syncViewLockUi();
      }
      if (successToast && !keptPopover) {
        showCompactSuccessNotice({ title: title || 'Done', message: successToast });
      }
      return res;
    }

    if (
      (res?.code === 'AIM_TRUST_CONFIRM_REQUIRED' && (res?.trust || res?.resolutionPlan)) ||
      (res?.code === 'AIM_PINNED_UNAVAILABLE' && res?.resolutionPlan)
    ) {
      const pauseLine =
        res?.code === 'AIM_PINNED_UNAVAILABLE'
          ? 'Verified AIM Toolkit unavailable — waiting for your selection.'
          : 'AIM Toolkit trust confirmation required — waiting for your choice.';
      pauseJobProgressForConfirmation({
        title,
        line: pauseLine,
      });
      if (ui.rebuildConfirmOpen) {
        ui.rebuildConfirmOpen = false;
        $('rebuild-modal')?.classList.add('hidden');
      }
      if (res?.state) {
        const nextSnap = res.trust
          ? {
              ...res.state,
              prerequisites: {
                ...(res.state.prerequisites || {}),
                aimToolkit: {
                  ...(res.state.prerequisites?.aimToolkit || {}),
                  trust: res.trust,
                },
              },
            }
          : res.state;
        ui.lastSeenServerError = nextSnap.lastError || null;
        applySnapshot(nextSnap);
      } else {
        if (ui.snapshot) {
          const nextSnap = { ...ui.snapshot, activeJob: null };
          if (res?.trust) {
            const prereqs = nextSnap.prerequisites || {};
            const aimToolkit = prereqs.aimToolkit || {};
            nextSnap.prerequisites = {
              ...prereqs,
              aimToolkit: {
                ...aimToolkit,
                trust: res.trust,
              },
            };
          }
          ui.snapshot = nextSnap;
        }
        syncJobProgressView(ui.snapshot);
      }
      openAimTrustModal({
        action,
        payload,
        opOpts: opts,
        trust: res.trust || null,
        resolutionPlan: res.resolutionPlan || null,
        code: res.code,
      });
      return res;
    }

    if (
      (res?.code === 'MIGRATION_CONFIRM_REQUIRED' || res?.code === 'VM_WARMUP_STALLED') &&
      isSettingsApply
    ) {
      pauseJobProgressForConfirmation({
        title,
        line: res?.error || 'Migration confirmation required — waiting for your choice.',
      });
      if (res?.state) {
        ui.lastSeenServerError = res.state.lastError || null;
        applySnapshot(res.state);
      } else {
        syncJobProgressView(ui.snapshot);
      }
      const fallbackPlan =
        res.code === 'VM_WARMUP_STALLED' && res.migrationPlan
          ? {
              ...res.migrationPlan,
              inRamEligible: false,
              inRamReason: res.migrationPlan.inRamReason || res?.error || 'VM dynamic memory warmup stalled.',
            }
          : res.migrationPlan || null;
      openRebuildModalForSettings({
        migrationPlan: fallbackPlan,
        fallbackNotice: res?.error || null,
      });
      return res;
    }

    const errMsg = res?.error || `${errorTitle}.`;
    failJobProgress({
      title: errorTitle,
      message: errMsg,
      persistent: persistentError,
    });
    ui.lastSeenServerError = res?.state?.lastError || errMsg;
    if (res?.state) {
      applySnapshot(res.state);
    } else {
      if (op.lockView && ui.snapshot?.activeJob && !/Another action\b.*in progress/i.test(errMsg)) {
        ui.snapshot = { ...ui.snapshot, activeJob: null };
      }
      syncJobProgressView(ui.snapshot);
      syncViewLockUi();
    }
    return res;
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

  function resumeJobProgressFromConfirmation(resumeLine = null) {
    if (ui.jobProgress?.status !== 'awaiting') return;
    const jp = ui.jobProgress;
    const snapshotLines = computeJobLogLines(jp);
    const resumeText = String(resumeLine ?? '').trim();
    if (resumeText && (snapshotLines.length === 0 || snapshotLines[snapshotLines.length - 1] !== resumeText)) {
      snapshotLines.push(resumeText);
    }
    jp.priorLines = snapshotLines;
    jp.initialLine = '';
    jp.serverLines = [];
    jp.extraLines = [];
    jp.status = 'running';
    jp.outcome = null;
    jp.elevatedState = null;
    renderJobProgressState();
  }

  function setRebuildConfirmOpen(open) {
    const nextOpen = Boolean(open);
    ui.rebuildConfirmOpen = nextOpen;
    if (!nextOpen) {
      ui.rebuildModal = null;
      $('rebuild-modal')?.classList.add('hidden');
      if (ui.jobProgress?.status === 'awaiting' && !ui.aimTrustModal) {
        completeJobProgress({
          outcome: 'cancelled',
          completionLine: 'Operation cancelled.',
        });
      }
    }
    syncViewLockUi();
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

    let labelDirty = false;
    let driveDirty = false;
    let geometryDirty = false;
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
        else if (spec.path === 'volume.label') labelDirty = true;
        else if (spec.path === 'volume.driveLetter') driveDirty = true;
        else if (spec.path.startsWith('volume.')) geometryDirty = true;
        else buildDirty = true;
      } else {
        ui.draftValues.delete(spec.path);
      }
    }

    const volumeDirty = labelDirty || driveDirty || geometryDirty;
    const count = ui.dirtyFields.size;
    const hasDirty = count > 0;
    const countBadge = $('settings-dirty-count');
    countBadge.textContent = `${count} changed`;
    countBadge.classList.toggle('hidden', !hasDirty);

    if (ui.rebuildConfirmOpen && ui.rebuildModal?.mode === 'rebuild' && !driveDirty && !geometryDirty) {
      ui.rebuildConfirmOpen = false;
      ui.rebuildModal = null;
      $('rebuild-modal')?.classList.add('hidden');
    }
    if (!hasDirty) {
      clearPersistentDockError({ sync: false });
    }

    const isSettingsLocked = isViewLocked();
    const isApplyingSettings = Boolean(ui.activeOp?.isSettingsApply);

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

    const footerEl = $('settings-sticky-footer');
    if (footerEl) {
      footerEl.classList.toggle('is-dirty', hasDirty);
      footerEl.classList.toggle('is-rebuild', geometryDirty);
      footerEl.classList.toggle('is-locked', isSettingsLocked);
    }

    const maintenanceDisabled = hasDirty || isSettingsLocked;
    const maintenanceDirtyOnly = hasDirty && !isSettingsLocked;
    const maintenanceCard = $('settings-maintenance-card');
    if (maintenanceCard) {
      maintenanceCard.classList.toggle('is-card-locked', isSettingsLocked);
      maintenanceCard.classList.toggle('is-card-disabled', maintenanceDirtyOnly);
    }
    $('maintenance-dirty-note')?.classList.toggle('hidden', !maintenanceDirtyOnly);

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
    const aimPrereq = snap.prerequisites?.aimToolkit || {};
    const updateNeedsConfirm = Boolean(aimPrereq.installed && aimPrereq.updateAvailable && !aimPrereq.updateTargetPinned);
    const updateConfirmed = !updateNeedsConfirm || Boolean($('set-update-confirm-unpinned')?.checked);
    if ($('set-update-confirm-unpinned')) $('set-update-confirm-unpinned').disabled = maintenanceDisabled;
    if ($('btn-settings-update-aim')) $('btn-settings-update-aim').disabled = maintenanceDisabled || !updateConfirmed;
    if ($('btn-uninstall')) $('btn-uninstall').disabled = maintenanceDisabled;
    if (ui.rebuildConfirmOpen) {
      refreshRebuildModalLocks(snap);
      syncRebuildConfirmButtonState();
    }
    const otherDisks = Number(snap.otherAimDisksCount || 0);
    if ($('chk-uninstall-driver')) {
      $('chk-uninstall-driver').disabled = maintenanceDisabled || otherDisks > 0;
    }

    $('btn-settings-reset').disabled = !hasDirty || isSettingsLocked;
    const applyBtn = $('btn-settings-apply');
    const applyLbl = $('btn-apply-label') || applyBtn;
    const applyShield = $('btn-apply-shield');
    const isProbingMigration = Boolean(ui.migrationProbeBusy);
    applyBtn.disabled = !hasDirty || isSettingsLocked;
    applyBtn.classList.remove('warn', 'primary');
    if (geometryDirty) {
      applyLbl.textContent = isProbingMigration ? 'Checking…' : isApplyingSettings ? 'Rebuilding…' : 'Apply & Rebuild…';
      applyBtn.classList.add('warn');
      if (applyShield) applyShield.classList.remove('hidden');
    } else if (driveDirty || labelDirty || securityDirty) {
      applyLbl.textContent = isProbingMigration ? 'Checking…' : isApplyingSettings ? 'Applying…' : 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.remove('hidden');
    } else if (count > 0) {
      applyLbl.textContent = isApplyingSettings ? 'Applying…' : 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.add('hidden');
    } else {
      applyLbl.textContent = 'Apply';
      applyBtn.classList.add('primary');
      if (applyShield) applyShield.classList.add('hidden');
    }

    syncFloatingDock();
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
    const updateUnpinnedWrap = $('set-update-unpinned-wrap');
    const updateUnpinnedChk = $('set-update-confirm-unpinned');
    const updateUnpinnedCallout = $('set-update-unpinned-callout');
    if (aimPrereq.installed && aimPrereq.updateAvailable) {
      updateRow.classList.remove('hidden');
      const targetVer = aimPrereq.updateTargetVersion;
      if (aimPrereq.updateTargetPinned) {
        $('settings-aim-update-note').textContent = `Update available: ${aimPrereq.installedVersion} \u2192 ${targetVer || '20260420'} (verified, reboot may be required).`;
        updateUnpinnedWrap?.classList.add('hidden');
        if (updateUnpinnedChk) updateUnpinnedChk.checked = false;
      } else {
        $('settings-aim-update-note').textContent = `Installed ${aimPrereq.installedVersion} \u2192 Latest ${targetVer} (reboot may be required).`;
        if (updateUnpinnedCallout) {
          updateUnpinnedCallout.textContent = `v${targetVer} is newer than our verified v20260420 release. Official driver signatures are still checked before install.`;
        }
        updateUnpinnedWrap?.classList.remove('hidden');
      }
    } else {
      updateRow.classList.add('hidden');
      updateUnpinnedWrap?.classList.add('hidden');
      if (updateUnpinnedChk) updateUnpinnedChk.checked = false;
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

  function populateDormantAimSourceOptions(snap) {
    const sel = $('inst-aim-source');
    if (!sel) return;
    const aim = snap?.prerequisites?.aimToolkit || {};
    const pinnedVer = aim.pinnedVersion || '20260420';
    const latestVer = aim.latestVersion || null;
    const pinnedMismatch = Boolean(aim.pinnedUpstreamMismatch);
    const hasUnpinnedLatest = Boolean((latestVer && latestVer !== pinnedVer) || pinnedMismatch);
    const prevVal = sel.value || 'pinned';

    const options = [
      {
        value: 'pinned',
        label: pinnedMismatch
          ? `Verified v${pinnedVer} (changed on SourceForge)`
          : latestVer === pinnedVer
            ? `Verified v${pinnedVer} (Recommended \u00b7 latest)`
            : `Verified v${pinnedVer} (Recommended)`,
      },
    ];
    if (hasUnpinnedLatest) {
      options.push({
        value: 'latest',
        label: pinnedMismatch
          ? `Latest v${latestVer} (re-uploaded, unverified)`
          : `Latest v${latestVer} (unverified)`,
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
    const pinnedVer = aim.pinnedVersion || '20260420';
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
          ? `SourceForge replaced v${latestVer} with a different file. Official driver signatures are still checked before install.`
          : latestVer
            ? `v${latestVer} is newer than our verified v${pinnedVer} release. Official driver signatures are still checked before install.`
            : `Releases newer than v${pinnedVer} are not pre-verified. Official driver signatures are still checked before install.`;
      } else if (pinnedMismatch) {
        warnEl.classList.remove('hidden');
        warnEl.textContent = `SourceForge changed the file for v${pinnedVer}. If a download is needed, Install will ask before using the updated release.`;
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

  function computeJobLogLines(jp) {
    if (!jp) return [];
    const lines = [];
    const pushUnique = (raw) => {
      const text = String(raw ?? '').trim();
      if (!text) return;
      if (lines.length === 0 || lines[lines.length - 1] !== text) {
        lines.push(text);
      }
    };
    for (const line of Array.isArray(jp.priorLines) ? jp.priorLines : []) pushUnique(line);
    const serverLines = Array.isArray(jp.serverLines) ? jp.serverLines : [];
    const firstServer = serverLines.length > 0 ? String(serverLines[0] ?? '').trim() : '';
    if (jp.initialLine && (!firstServer || firstServer !== String(jp.initialLine).trim())) {
      pushUnique(jp.initialLine);
    }
    for (const line of serverLines) pushUnique(line);
    for (const line of Array.isArray(jp.extraLines) ? jp.extraLines : []) pushUnique(line);
    return lines;
  }

  function clearJobProgressTimer() {
    if (ui.jobProgress?.timerId) {
      clearTimeout(ui.jobProgress.timerId);
      ui.jobProgress.timerId = null;
    }
  }

  function isJobAutoCloseHeld() {
    return Boolean(ui.jobPopoverHovered || ui.jobPopoverFocused);
  }

  function canJobAutoClose(jp) {
    return Boolean(
      jp &&
      (jp.status === 'completed' || (jp.status === 'error' && !jp.persistent)) &&
      (jp.autoCloseMs ?? DOCK_JOB_AUTOCLOSE_MS) > 0
    );
  }

  function clearJobProgress({ sync = true } = {}) {
    clearJobProgressTimer();
    ui.jobProgress = null;
    ui.jobPopoverHovered = false;
    ui.jobPopoverFocused = false;
    ui.lastRenderedJobLogText = null;
    const card = $('dock-job-popover');
    if (card) {
      card.classList.add('hidden');
      card.classList.remove(
        'is-complete',
        'is-reboot',
        'is-cancelled',
        'is-awaiting',
        'is-error',
        'is-compact',
        'is-autoclose-running',
        'is-autoclose-paused'
      );
      card.setAttribute('role', 'status');
      card.setAttribute('aria-live', 'polite');
    }
    $('dock-job-autoclose-track')?.classList.add('hidden');
    $('btn-dismiss-dock-job')?.classList.add('hidden');
    const badgeEl = $('dock-job-elev-badge');
    if (badgeEl) {
      badgeEl.textContent = '';
      badgeEl.className = 'summary-badge info hidden';
    }
    const logEl = $('dock-job-log-output');
    if (logEl) {
      logEl.textContent = '';
    }
    if (sync) syncFloatingDock();
  }

  function clearPersistentDockError({ sync = true } = {}) {
    if (ui.jobProgress?.status === 'error' && ui.jobProgress.persistent) {
      clearJobProgress({ sync });
    }
  }

  function startJobAutoCloseCountdown() {
    const jp = ui.jobProgress;
    if (!canJobAutoClose(jp)) return;
    const ms = jp.autoCloseMs ?? DOCK_JOB_AUTOCLOSE_MS;
    clearJobProgressTimer();
    const card = $('dock-job-popover');
    if (card) {
      if (typeof card.style?.setProperty === 'function') {
        card.style.setProperty('--crb-job-autoclose-ms', `${ms}ms`);
      }
      card.classList.remove('is-autoclose-running', 'is-autoclose-paused');
      if (isJobAutoCloseHeld()) {
        card.classList.add('is-autoclose-paused');
        return;
      }
      const bar = $('dock-job-autoclose-bar');
      if (bar) void bar.offsetWidth;
      card.classList.add('is-autoclose-running');
    } else if (isJobAutoCloseHeld()) {
      return;
    }
    jp.timerId = setTimeout(() => {
      if (ui.jobProgress === jp) {
        clearJobProgress();
      }
    }, ms);
  }

  function pauseAndResetJobAutoClose() {
    const jp = ui.jobProgress;
    if (!canJobAutoClose(jp)) return;
    clearJobProgressTimer();
    const card = $('dock-job-popover');
    if (card) {
      card.classList.remove('is-autoclose-running');
      card.classList.add('is-autoclose-paused');
    }
  }

  function renderJobProgressState() {
    const card = $('dock-job-popover');
    if (!card) return;
    const jp = ui.jobProgress;
    if (!jp) {
      card.classList.add('hidden');
      card.classList.remove(
        'is-complete',
        'is-reboot',
        'is-cancelled',
        'is-awaiting',
        'is-error',
        'is-compact',
        'is-autoclose-running',
        'is-autoclose-paused'
      );
      card.setAttribute('role', 'status');
      card.setAttribute('aria-live', 'polite');
      $('dock-job-autoclose-track')?.classList.add('hidden');
      $('btn-dismiss-dock-job')?.classList.add('hidden');
      return;
    }

    const isAwaiting = jp.status === 'awaiting';
    const isComplete = jp.status === 'completed';
    const isError = jp.status === 'error';
    const isReboot = isComplete && jp.outcome === 'reboot';
    const isCancelled = isComplete && jp.outcome === 'cancelled';
    const isCompact = Boolean(jp.compact);
    const showDismiss = isComplete || isError;
    const showTrack = canJobAutoClose(jp);

    card.classList.remove('hidden');
    card.classList.toggle('is-awaiting', isAwaiting);
    card.classList.toggle('is-complete', isComplete);
    card.classList.toggle('is-reboot', isReboot);
    card.classList.toggle('is-cancelled', isCancelled);
    card.classList.toggle('is-error', isError);
    card.classList.toggle('is-compact', isCompact);
    if (!showTrack) {
      card.classList.remove('is-autoclose-running', 'is-autoclose-paused');
    }
    card.setAttribute('role', isError ? 'alert' : 'status');
    card.setAttribute('aria-live', isError ? 'assertive' : 'polite');

    const titleEl = $('dock-job-title');
    if (titleEl) {
      titleEl.textContent = jp.title || 'Running Operation';
    }

    const badgeEl = $('dock-job-elev-badge');
    if (badgeEl) {
      if (isAwaiting) {
        badgeEl.textContent = 'Action Required';
        badgeEl.className = 'summary-badge warn';
        badgeEl.classList.remove('hidden');
      } else if (isError) {
        badgeEl.textContent = 'Failed';
        badgeEl.className = 'summary-badge error';
        badgeEl.classList.remove('hidden');
      } else if (isComplete) {
        badgeEl.textContent = isCancelled ? 'Cancelled' : isReboot ? 'Reboot Required' : 'Done';
        badgeEl.className = `summary-badge ${isCancelled ? '' : isReboot ? 'warn' : 'live'}`.trim();
        badgeEl.classList.remove('hidden');
      } else if (jp.elevatedState) {
        badgeEl.textContent = jp.elevatedState;
        badgeEl.className = 'summary-badge info';
        badgeEl.classList.remove('hidden');
      } else {
        badgeEl.classList.add('hidden');
      }
    }

    $('btn-dismiss-dock-job')?.classList.toggle('hidden', !showDismiss);
    $('dock-job-autoclose-track')?.classList.toggle('hidden', !showTrack);

    const logEl = $('dock-job-log-output');
    if (logEl) {
      const nextText = computeJobLogLines(jp).join('\n');
      if (nextText !== ui.lastRenderedJobLogText) {
        ui.lastRenderedJobLogText = nextText;
        logEl.textContent = nextText;
        logEl.scrollTop = logEl.scrollHeight;
        if (typeof requestAnimationFrame === 'function') {
          requestAnimationFrame(() => {
            if (ui.jobProgress === jp) {
              logEl.scrollTop = logEl.scrollHeight;
            }
          });
        }
      }
    }
  }

  function pauseJobProgressForConfirmation({ title = 'Running Operation', line = 'Waiting for user confirmation…' } = {}) {
    clearJobProgressTimer();
    const text = String(line ?? '').trim();
    if (!ui.jobProgress || ui.jobProgress.status === 'completed' || ui.jobProgress.status === 'error') {
      ui.jobProgress = {
        status: 'awaiting',
        title: title || 'Running Operation',
        elevatedState: null,
        priorLines: [],
        initialLine: '',
        serverLines: [],
        extraLines: text ? [text] : [],
        outcome: null,
        compact: false,
        persistent: false,
        autoCloseMs: DOCK_JOB_AUTOCLOSE_MS,
        timerId: null,
      };
    } else {
      ui.jobProgress.status = 'awaiting';
      if (title) ui.jobProgress.title = title;
      ui.jobProgress.elevatedState = null;
      ui.jobProgress.outcome = null;
      ui.jobProgress.compact = false;
      ui.jobProgress.persistent = false;
      if (text) {
        ui.jobProgress.extraLines = [...(Array.isArray(ui.jobProgress.extraLines) ? ui.jobProgress.extraLines : []), text];
      }
    }
    renderJobProgressState();
    syncFloatingDock();
  }

  function completeJobProgress({
    outcome = 'success',
    completionLine = 'Operation completed.',
    autoCloseMs = DOCK_JOB_AUTOCLOSE_MS,
  } = {}) {
    const jp = ui.jobProgress;
    if (!jp) return false;
    jp.status = 'completed';
    jp.outcome = outcome;
    jp.elevatedState = null;
    jp.persistent = false;
    jp.autoCloseMs = autoCloseMs;
    const text = String(completionLine ?? '').trim();
    if (text) {
      jp.extraLines = [...(Array.isArray(jp.extraLines) ? jp.extraLines : []), text];
    }
    renderJobProgressState();
    startJobAutoCloseCountdown();
    syncFloatingDock();
    return true;
  }

  function failJobProgress({
    title = 'Operation Failed',
    message,
    persistent = false,
    autoCloseMs = DOCK_JOB_AUTOCLOSE_MS,
  } = {}) {
    const text = message ? String(message).trim() : '';
    if (!text) {
      clearJobProgress();
      return;
    }
    clearJobProgressTimer();
    const jp = ui.jobProgress;
    if (jp && (jp.status === 'running' || jp.status === 'awaiting') && !jp.compact) {
      jp.status = 'error';
      jp.title = String(title || jp.title || 'Operation Failed');
      jp.elevatedState = null;
      jp.outcome = null;
      jp.persistent = Boolean(persistent);
      jp.autoCloseMs = autoCloseMs;
      jp.extraLines = [...(Array.isArray(jp.extraLines) ? jp.extraLines : []), text];
    } else {
      ui.jobProgress = {
        status: 'error',
        title: String(title || 'Operation Failed'),
        elevatedState: null,
        priorLines: [],
        initialLine: '',
        serverLines: [],
        extraLines: [text],
        outcome: null,
        compact: true,
        persistent: Boolean(persistent),
        autoCloseMs,
        timerId: null,
      };
    }
    renderJobProgressState();
    if (canJobAutoClose(ui.jobProgress)) {
      startJobAutoCloseCountdown();
    }
    syncFloatingDock();
  }

  function showCompactSuccessNotice({
    title = 'Done',
    message,
    autoCloseMs = COMPACT_SUCCESS_AUTOCLOSE_MS,
  } = {}) {
    const text = message ? String(message).trim() : '';
    if (!text) return;
    clearJobProgressTimer();
    ui.jobProgress = {
      status: 'completed',
      title: String(title || 'Done'),
      elevatedState: null,
      priorLines: [],
      initialLine: '',
      serverLines: [],
      extraLines: [text],
      outcome: 'success',
      compact: true,
      persistent: false,
      autoCloseMs,
      timerId: null,
    };
    renderJobProgressState();
    startJobAutoCloseCountdown();
    syncFloatingDock();
  }

  function syncJobProgressView(snap) {
    if (ui.jobProgress?.status === 'awaiting' || ui.jobProgress?._isMigrationProbe) {
      renderJobProgressState();
      return;
    }

    const serverJob = snap?.activeJob || null;
    if (serverJob) {
      const serverLines =
        Array.isArray(serverJob.logs) && serverJob.logs.length > 0
          ? [...serverJob.logs]
          : serverJob.message
            ? [String(serverJob.message)]
            : [];
      const title = formatJobTitle(serverJob.action, ui.activeOp?.title || 'Running Operation');
      if (!ui.jobProgress || ui.jobProgress.status === 'completed' || ui.jobProgress.status === 'error') {
        clearJobProgressTimer();
        ui.jobProgress = {
          status: 'running',
          title,
          elevatedState: serverJob.elevatedState || null,
          priorLines: [],
          initialLine: ui.activeOp?.message || '',
          serverLines,
          extraLines: [],
          outcome: null,
          compact: false,
          persistent: false,
          autoCloseMs: DOCK_JOB_AUTOCLOSE_MS,
          timerId: null,
        };
      } else {
        ui.jobProgress.status = 'running';
        ui.jobProgress.title = title;
        ui.jobProgress.elevatedState = serverJob.elevatedState || null;
        if (serverLines.length > 0) {
          ui.jobProgress.serverLines = serverLines;
        }
      }
      renderJobProgressState();
      return;
    }

    if (ui.activeOp?.progressVisible) {
      if (!ui.jobProgress || ui.jobProgress.status === 'completed' || ui.jobProgress.status === 'error') {
        clearJobProgressTimer();
        ui.jobProgress = {
          status: 'running',
          title: ui.activeOp.title || 'Running Operation',
          elevatedState: null,
          priorLines: [],
          initialLine: ui.activeOp.message || '',
          serverLines: [],
          extraLines: [],
          outcome: null,
          compact: false,
          persistent: false,
          autoCloseMs: DOCK_JOB_AUTOCLOSE_MS,
          timerId: null,
        };
      }
      renderJobProgressState();
      return;
    }

    if (ui.jobProgress?.status === 'running' && !ui.activeOp) {
      if (snap?.lastError) {
        failJobProgress({
          title: ui.jobProgress.title || 'Operation Failed',
          message: snap.lastError,
          persistent: false,
        });
        return;
      }
      completeJobProgress({
        outcome: snap?.config?.state === 'reboot_required' ? 'reboot' : 'success',
        completionLine:
          snap?.config?.state === 'reboot_required'
            ? 'Operation complete — reboot required to finish.'
            : 'Operation completed.',
      });
      return;
    }

    renderJobProgressState();
  }

  function applySnapshot(snap) {
    if (!snap) return;
    if (Number.isFinite(snap.seq) && snap.seq < ui.seq) return;
    const isNewSeq = Number.isFinite(snap.seq) && snap.seq > ui.seq;
    ui.snapshot = snap;
    if (isNewSeq) {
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
      ui.rebuildConfirmOpen = false;
      ui.rebuildModal = null;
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

  // ---------- Long-Poll Cursor Loop ----------
  async function refreshState(signal = undefined, gen = ui.pollGen, { cached = false } = {}) {
    try {
      const res = await apiPostJson('/api/state', cached ? { cached: true } : {}, signal);
      if (gen !== ui.pollGen) return;
      if (res?.state) applySnapshot(res.state);
    } catch (err) {
      if (signal?.aborted || err?.name === 'AbortError' || gen !== ui.pollGen) return;
      failJobProgress({ title: 'Failed to Refresh State', message: err.message, persistent: false });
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
  $('dock-job-popover')?.addEventListener('mouseenter', () => {
    ui.jobPopoverHovered = true;
    pauseAndResetJobAutoClose();
  });
  $('dock-job-popover')?.addEventListener('mouseleave', () => {
    ui.jobPopoverHovered = false;
    if (canJobAutoClose(ui.jobProgress) && !isJobAutoCloseHeld()) {
      startJobAutoCloseCountdown();
    }
  });
  $('dock-job-popover')?.addEventListener('focusin', () => {
    ui.jobPopoverFocused = true;
    pauseAndResetJobAutoClose();
  });
  $('dock-job-popover')?.addEventListener('focusout', (e) => {
    const card = $('dock-job-popover');
    if (card && e?.relatedTarget && typeof card.contains === 'function' && card.contains(e.relatedTarget)) {
      return;
    }
    ui.jobPopoverFocused = false;
    if (canJobAutoClose(ui.jobProgress) && !isJobAutoCloseHeld()) {
      startJobAutoCloseCountdown();
    }
  });
  $('btn-dismiss-dock-job')?.addEventListener('click', () => {
    clearJobProgress();
  });

  $('btn-refresh').addEventListener('click', () => {
    if (isViewLocked()) return;
    runOperation('refresh', {}, { errorTitle: 'Failed to Refresh' });
  });

  $('btn-settings').addEventListener('click', () => {
    if (isOperationLocked()) return;
    ui.settingsOpen = !ui.settingsOpen;
    if (!ui.settingsOpen) {
      ui.rebuildConfirmOpen = false;
      ui.rebuildModal = null;
      $('rebuild-modal')?.classList.add('hidden');
      clearPersistentDockError({ sync: false });
    }
    if (ui.snapshot) applySnapshot(ui.snapshot);
    else syncFloatingDock();
  });

  $('btn-settings-back').addEventListener('click', () => {
    if (isViewLocked()) return;
    ui.settingsOpen = false;
    ui.rebuildConfirmOpen = false;
    ui.rebuildModal = null;
    $('rebuild-modal')?.classList.add('hidden');
    clearPersistentDockError({ sync: false });
    if (ui.snapshot) applySnapshot(ui.snapshot);
    else syncFloatingDock();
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

  $('btn-adopt-disk').addEventListener('click', () => {
    const driveLetter = $('adopt-disk-select').value || ui.snapshot?.detectedAimDisks?.[0]?.driveLetter;
    const rootSubfolder = $('adopt-root-subfolder').value.trim();
    return runOperation(
      'adopt',
      { driveLetter, rootSubfolder },
      {
        errorTitle: 'Failed to Adopt RAMDisk',
        onSuccessBeforeApply: () => {
          delete $('adopt-root-subfolder').dataset.userEdited;
        },
      }
    );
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

  $('inst-aim-source')?.addEventListener('change', () => {
    syncDormantAimSourceUi();
  });

  $('btn-browse-local-aim')?.addEventListener('click', async () => {
    if (ui.browseOpen || isViewLocked()) return;
    ui.browseOpen = true;
    syncViewLockUi();
    try {
      const currentPath = $('inst-local-aim')?.value.trim() || '';
      const res = await apiPostJson('/api/browse-aim-installer', { currentPath });
      if (res && !res.cancelled && res.path && $('inst-local-aim')) {
        $('inst-local-aim').value = res.path;
        if (typeof Event === 'function' && typeof $('inst-local-aim').dispatchEvent === 'function') {
          $('inst-local-aim').dispatchEvent(new Event('input', { bubbles: true }));
        }
      }
    } catch (err) {
      failJobProgress({
        title: 'Browse Failed',
        message: err?.message || 'Failed to open file picker.',
        persistent: false,
      });
    } finally {
      ui.browseOpen = false;
      syncViewLockUi();
    }
  });

  $('btn-install').addEventListener('click', () => {
    if (isViewLocked()) return;
    const aimSource = $('inst-aim-source')?.value || 'pinned';
    const localInstallerPath = aimSource === 'local' ? ($('inst-local-aim')?.value.trim() || '') : '';
    if (aimSource === 'local' && !localInstallerPath) {
      failJobProgress({
        title: 'Failed to Install RAMDisk',
        message: 'Please provide a local .zip or .cab AIM Toolkit installer path.',
        persistent: false,
      });
      return;
    }
    const updateAim = Boolean($('dormant-update-aim')?.checked);
    const payload = {
      driveLetter: $('inst-drive').value,
      sizeGB: Number($('inst-size').value),
      blockSizeExp: Number($('inst-block').value),
      label: $('inst-label').value.trim(),
      dynamic: $('inst-dynamic').checked,
      defenderExclusion: $('inst-defender').checked,
      rootSubfolder: $('inst-subfolder').value.trim(),
      ccacheMaxSizeMB: Number($('inst-ccache-size').value),
      installCcache: $('inst-ccache').checked && !$('inst-ccache').disabled,
      updateAim,
      aimSource,
      allowUnpinnedInstaller: aimSource !== 'pinned',
    };
    if (aimSource === 'local') {
      payload.localInstallerPath = localInstallerPath;
    }
    const opOpts = {
      lockView: true,
      progressDelayMs: 0,
      title: 'Installing RAMDisk',
      initialMessage: 'Checking prerequisites…',
      completionMessage: (res) =>
        res?.rebootRequired
          ? 'AIM Toolkit installed — reboot required to mount RAMDisk.'
          : 'RAMDisk installed and mounted.',
      errorTitle: 'Failed to Install RAMDisk',
      persistentError: false,
    };
    const reusingExistingAim =
      Boolean(ui.snapshot?.prerequisites?.aimToolkit?.installed) &&
      !updateAim &&
      aimSource === 'pinned';
    if (reusingExistingAim) {
      return runTrustGatedOperation('install', payload, opOpts);
    }
    return runOperation('install', payload, opOpts);
  });

  $('btn-clear-caches').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-clear-caches'), 'clear-caches', 'global', () => {
      runOperation(
        'clear-caches',
        {},
        {
          lockView: true,
          progressDelayMs: DELAYED_PROGRESS_MS,
          title: 'Clearing Caches',
          initialMessage: 'Clearing compiler & temp caches…',
          completionMessage: 'Cleared compiler & temp caches.',
          errorTitle: 'Failed to Clear Caches',
          successToast: 'Cleared compiler & temp caches.',
        }
      );
    });
  });

  $('btn-prune-orphans').addEventListener('click', () =>
    runOperation(
      'prune-orphans',
      {},
      {
        lockView: true,
        progressDelayMs: DELAYED_PROGRESS_MS,
        title: 'Pruning Orphan Builds',
        initialMessage: 'Scanning orphaned build directories…',
        completionMessage: 'Pruned orphaned build directories.',
        errorTitle: 'Failed to Prune Orphans',
        successToast: 'Pruned orphaned build directories.',
      }
    )
  );
  $('btn-remount').addEventListener('click', () => {
    if (isViewLocked()) return;
    return runTrustGatedOperation(
      'mount',
      {},
      {
        lockView: true,
        progressDelayMs: 0,
        title: 'Remounting RAMDisk',
        initialMessage: 'Preparing RAMDisk remount…',
        completionMessage: (res) =>
          res?.rebootRequired ? 'Reboot required to finish remount.' : 'RAMDisk remounted.',
        errorTitle: 'Failed to Remount RAMDisk',
        persistentError: false,
      }
    );
  });
  $('btn-finish-post-reboot-mount')?.addEventListener('click', () => {
    if (isViewLocked()) return;
    return runTrustGatedOperation(
      'finish-post-reboot-mount',
      {},
      {
        lockView: true,
        progressDelayMs: 0,
        title: 'Mounting RAMDisk',
        initialMessage: 'Mounting RAMDisk after reboot…',
        completionMessage: (res) =>
          res?.rebootRequired ? 'Reboot required to finish mount.' : 'RAMDisk mounted.',
        errorTitle: 'Failed to Finish Post-Reboot Mount',
        persistentError: false,
      }
    );
  });
  $('btn-recheck-unmounted').addEventListener('click', () =>
    runOperation('recheck', {}, { errorTitle: 'Failed to Recheck RAMDisk' })
  );
  $('btn-recheck-reboot').addEventListener('click', () =>
    runOperation('recheck', {}, { errorTitle: 'Failed to Recheck RAMDisk' })
  );
  $('btn-unmounted-settings').addEventListener('click', () => {
    if (isViewLocked()) return;
    ui.settingsOpen = true;
    if (ui.snapshot) applySnapshot(ui.snapshot);
  });
  $('btn-unmounted-dormant').addEventListener('click', () => {
    if (isViewLocked()) return;
    return runOperation(
      'return-to-dormant',
      {},
      {
        lockView: true,
        progressDelayMs: DELAYED_PROGRESS_MS,
        title: 'Returning to Dormant',
        initialMessage: 'Detaching tracked project junctions…',
        completionMessage: 'Returned to Dormant state.',
        errorTitle: 'Failed to Return to Dormant',
        persistentError: false,
        onSuccessBeforeApply: () => {
          delete $('adopt-root-subfolder').dataset.userEdited;
        },
      }
    );
  });
  $('btn-disconnect-unmounted').addEventListener('click', () => {
    if (isViewLocked()) return;
    return runOperation(
      'disconnect',
      {},
      {
        lockView: true,
        progressDelayMs: DELAYED_PROGRESS_MS,
        title: 'Disconnecting RAMDisk',
        initialMessage: 'Detaching tracked project junctions…',
        completionMessage: 'RAMDisk disconnected. Returned to Dormant state.',
        errorTitle: 'Failed to Disconnect RAMDisk',
        persistentError: false,
        onSuccessBeforeApply: () => {
          delete $('adopt-root-subfolder').dataset.userEdited;
        },
      }
    );
  });
  $('btn-reboot-dormant').addEventListener('click', () => {
    if (isViewLocked()) return;
    return runOperation(
      'return-to-dormant',
      {},
      {
        lockView: true,
        progressDelayMs: DELAYED_PROGRESS_MS,
        title: 'Returning to Dormant',
        initialMessage: 'Detaching tracked project junctions…',
        completionMessage: 'Returned to Dormant state.',
        errorTitle: 'Failed to Return to Dormant',
        persistentError: false,
        onSuccessBeforeApply: () => {
          delete $('adopt-root-subfolder').dataset.userEdited;
        },
      }
    );
  });

  $('btn-take-over').addEventListener('click', () =>
    runOperation('take-over', {}, { errorTitle: 'Failed to Manage Volume' })
  );

  for (const spec of SETTINGS_INPUTS) {
    const el = spec.el();
    if (!el) continue;
    const ev = el.tagName === 'SELECT' || el.type === 'checkbox' ? 'change' : 'input';
    el.addEventListener(ev, () => {
      if (ui.rebuildConfirmOpen) {
        ui.rebuildConfirmOpen = false;
        ui.rebuildModal = null;
        $('rebuild-modal')?.classList.add('hidden');
        syncViewLockUi();
        return;
      }
      recomputeSettingsDirtyUi();
    });
  }

  $('btn-settings-reset').addEventListener('click', () => {
    if (isViewLocked()) return;
    ui.dirtyFields.clear();
    ui.draftValues.clear();
    ui.rebuildConfirmOpen = false;
    ui.rebuildModal = null;
    $('rebuild-modal')?.classList.add('hidden');
    clearPersistentDockError({ sync: false });
    if (ui.snapshot) populateSettingsFromSnapshot(ui.snapshot, true);
    else syncFloatingDock();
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

  function hasActiveVolumeLock(scan) {
    return Boolean(
      (scan?.builds || []).some((b) => b.locked) ||
      (scan?.plugins || []).some((p) => p.locked)
    );
  }

  function refreshRebuildModalLocks(snap = ui.snapshot) {
    const blockerEl = $('rebuild-lock-blocker');
    if (!blockerEl) return;
    const scan = snap?.scan || {};
    const lockedBuild = (scan.builds || []).find((b) => b.locked);
    const lockedPlugin = (scan.plugins || []).find((p) => p.locked);
    if (lockedBuild || lockedPlugin) {
      const msg = lockedPlugin
        ? `Blocked: plugin '${lockedPlugin.pluginName}' holds an active lock (PID ${lockedPlugin.locks?.[0]?.pid || ''}).`
        : `Blocked: build '${lockedBuild.projectKey}' holds an active lock (PID ${lockedBuild.locks?.[0]?.pid || ''}).`;
      blockerEl.textContent = msg;
      blockerEl.classList.remove('hidden');
    } else {
      blockerEl.textContent = '';
      blockerEl.classList.add('hidden');
    }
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

  function renderUpdateAimDiff(installedVersion, targetVersion, isPinnedTarget) {
    const diffEl = $('rebuild-diff-list');
    if (!diffEl) return;
    diffEl.innerHTML = '';
    diffEl.textContent = '';
    const span = document.createElement('span');
    span.className = 'rebuild-diff-changed';
    span.textContent = `AIM Toolkit v${installedVersion || '?'} \u2192 v${targetVersion || '?'}${isPinnedTarget ? ' (verified)' : ' (unverified)'}`;
    diffEl.appendChild(span);
  }

  function setRebuildConfirmButtonAppearance(variant, labelText) {
    const btn = $('btn-confirm-rebuild');
    const lbl = $('btn-confirm-rebuild-label');
    if (btn) {
      btn.className = `btn ${variant}`;
    }
    if (lbl) {
      lbl.textContent = labelText;
    } else if (btn) {
      const span = btn.querySelector?.('span');
      if (span) span.textContent = labelText;
    }
  }

  function formatStagingDriveLabel(onDisk, fallback = 'local disk') {
    const raw = String(onDisk?.stagingDrive || onDisk?.stagingBase || fallback).trim();
    if (!raw) return fallback;
    return raw.replace(/^([A-Za-z]:)[\\/]+$/, '$1');
  }

  function configurePreserveCheckboxForPlan(plan, { allowInRam = false, defaultCheckedIfInRam = false, resetChecked = true } = {}) {
    const wrap = $('rebuild-preserve-data-wrap');
    const chk = $('rebuild-preserve-data');
    const lbl = $('rebuild-preserve-data-label');
    const note = $('rebuild-preserve-data-note');
    if (!wrap || !chk) return;

    if (!plan) {
      wrap.classList.add('hidden');
      chk.checked = false;
      chk.disabled = true;
      if (note) {
        note.textContent = '';
        note.classList.add('hidden');
      }
      return;
    }

    wrap.classList.remove('hidden');
    const hasUserData = Boolean(plan.hasUserData);
    if (!hasUserData) {
      if (resetChecked) chk.checked = false;
      chk.disabled = true;
      if (lbl) lbl.textContent = 'Preserve RAMDisk data during migration';
      if (note) {
        note.textContent = 'No user data on volume (0 user files outside temp) — staging is unnecessary.';
        note.classList.remove('hidden');
      }
      return;
    }

    if (allowInRam && plan.inRamEligible) {
      if (resetChecked) chk.checked = Boolean(defaultCheckedIfInRam);
      chk.disabled = false;
      if (lbl) lbl.textContent = `Preserve RAMDisk data in memory (Temp Dynamic RAMDisk ${plan.tempRamDriveLetter || '?'}:\\)`;
      if (note) {
        note.textContent = `Stages ${formatBytesMB(plan.userDataBytes)} in RAM via ${plan.tempRamDriveLetter || '?'}:\\ (zero SSD wear)${plan.needsVmWarmup ? ' · warms up Hyper-V dynamic memory first' : ''}.`;
        note.classList.remove('hidden');
      }
      return;
    }

    const onDisk = plan.onDisk || {};
    if (onDisk.eligible) {
      if (resetChecked) chk.checked = false;
      chk.disabled = false;
      const driveText = formatStagingDriveLabel(onDisk);
      const estMb = onDisk.estimatedWriteMB ?? plan.estimatedWriteMB ?? 0;
      if (lbl) lbl.textContent = `Preserve RAMDisk data via Smart On-Disk Staging (${driveText})`;
      if (note) {
        const reasonSuffix = allowInRam && plan.inRamReason ? ` (In-RAM unavailable: ${plan.inRamReason})` : '';
        note.textContent = `Temporarily writes ~${estMb} MB to ${driveText}${reasonSuffix}.`;
        note.classList.remove('hidden');
      }
      return;
    }

    if (resetChecked) chk.checked = false;
    chk.disabled = true;
    if (lbl) lbl.textContent = 'Preserve RAMDisk data (staging unavailable)';
    if (note) {
      const reasons = [];
      if (allowInRam && plan.inRamReason) reasons.push(`In-RAM: ${plan.inRamReason}`);
      if (onDisk.reason) reasons.push(`On-Disk: ${onDisk.reason}`);
      note.textContent = reasons.join(' · ') || 'No staging location has sufficient free space.';
      note.classList.remove('hidden');
    }
  }

  function syncRebuildModalUi({ initDefaults = false, resetPreserveForDismountToggle = false } = {}) {
    const modal = ui.rebuildModal;
    const snap = ui.snapshot;
    if (!modal || !snap) return;

    const modalEl = $('rebuild-modal');
    const titleEl = $('rebuild-modal-title');
    const impactEl = $('rebuild-impact-text');
    const otherWrap = $('rebuild-other-disks-wrap');
    const otherNote = $('rebuild-other-disks-note');
    const otherChk = $('rebuild-dismount-other-disks');
    const otherLbl = $('rebuild-dismount-other-disks-label');
    const preserveWrap = $('rebuild-preserve-data-wrap');
    const preserveChk = $('rebuild-preserve-data');
    const preserveLbl = $('rebuild-preserve-data-label');
    const preserveNote = $('rebuild-preserve-data-note');
    const forceWrap = $('rebuild-force-dismount-wrap');
    const forceChk = $('rebuild-force-dismount');

    const scan = snap.scan || {};
    const buildCount = (scan.builds || []).length;
    const plan = modal.migrationPlan || null;

    if (initDefaults && forceChk) {
      forceChk.checked = false;
    }

    refreshRebuildModalLocks(snap);

    if (modal.mode === 'update-aim') {
      renderUpdateAimDiff(modal.installedVersion, modal.targetVersion, modal.isPinnedTarget);
      const hasOther = modal.otherCount > 0;
      const otherLetters = (modal.otherAimDisks || []).map((d) => `${String(d.driveLetter).toUpperCase()}:\\`).join(', ') || `${modal.otherCount} disk(s)`;
      const driveLabel = modal.activeDriveLetter ? `${modal.activeDriveLetter}:\\` : 'the active RAMDisk';

      if (hasOther) {
        otherWrap?.classList.remove('hidden');
        if (initDefaults && otherChk) otherChk.checked = false;
        if (otherLbl) {
          otherLbl.textContent = `Also dismount other AIM virtual disks (${otherLetters}) before upgrade (data on those disks will be lost)`;
        }
        const dismountOther = Boolean(otherChk?.checked);
        if (otherNote) {
          otherNote.className = 'callout warn';
          otherNote.classList.remove('hidden');
          otherNote.textContent = dismountOther
            ? `All other AIM virtual disks (${otherLetters}) will be dismounted and their data lost so the upgrade can complete with zero reboot.`
            : `Other AIM virtual disks (${otherLetters}) detected. Leaving this unchecked keeps them mounted and guarantees a reboot is required.`;
        }
      } else {
        otherWrap?.classList.add('hidden');
        if (otherChk) otherChk.checked = false;
        if (otherNote) otherNote.classList.add('hidden');
      }

      const dismountOther = Boolean(hasOther && otherChk?.checked);
      const willDismountManaged = !hasOther || dismountOther;

      if (!willDismountManaged) {
        if (forceWrap) forceWrap.classList.add('hidden');
        if (forceChk) forceChk.checked = false;
        if (preserveWrap) preserveWrap.classList.remove('hidden');
        if (preserveChk) {
          preserveChk.checked = false;
          preserveChk.disabled = true;
        }
        if (preserveLbl) preserveLbl.textContent = 'Preserve RAMDisk data via Smart On-Disk Staging';
        if (preserveNote) {
          preserveNote.textContent = `Skipped while other AIM virtual disks remain mounted (${driveLabel} stays live until reboot).`;
          preserveNote.classList.remove('hidden');
        }
        modalEl?.classList.remove('danger-card');
        modalEl?.classList.add('is-safe-migration');
        if (titleEl) titleEl.textContent = 'Update AIM Toolkit';
        if (impactEl) {
          impactEl.className = 'callout info';
          impactEl.textContent = `Runs AIM Toolkit upgrade in-place while keeping ${driveLabel} and ${otherLetters} mounted. A Windows reboot will be required to activate the updated driver.`;
        }
        setRebuildConfirmButtonAppearance('warn', 'Update In-Place (Reboot Required)');
      } else {
        if (forceWrap) forceWrap.classList.remove('hidden');
        configurePreserveCheckboxForPlan(plan, {
          allowInRam: false,
          defaultCheckedIfInRam: false,
          resetChecked: initDefaults || resetPreserveForDismountToggle,
        });
        const preserveChecked = Boolean(plan?.hasUserData && preserveChk && !preserveChk.disabled && preserveChk.checked);
        const hasDataLoss = Boolean((plan ? plan.hasUserData : true) && !preserveChecked);
        modalEl?.classList.toggle('danger-card', hasDataLoss);
        modalEl?.classList.toggle('is-safe-migration', !hasDataLoss);
        if (titleEl) titleEl.textContent = 'Update AIM Toolkit';
        if (impactEl) {
          if (preserveChecked) {
            const onDisk = plan?.onDisk || {};
            const driveText = formatStagingDriveLabel(onDisk);
            impactEl.className = 'callout info';
            impactEl.textContent = `Stages RAMDisk data to ${driveText}, dismounts ${driveLabel}, upgrades AIM Toolkit, remounts, restores data, and relinks tracked junctions (zero reboot).`;
          } else if (plan && !plan.hasUserData) {
            impactEl.className = 'callout info';
            impactEl.textContent = `Dismounts ${driveLabel}, upgrades AIM Toolkit, and remounts cleanly with zero reboot.`;
          } else {
            impactEl.className = 'callout warn';
            impactEl.textContent = `Dismounts ${driveLabel} (wiping ${buildCount} build(s) (${formatBytesMB(scan.buildsBytes)}), caches (${formatBytesMB(scan.cachesBytes)}), and plugin data (${formatBytesMB(scan.pluginsBytes)})), upgrades AIM Toolkit, remounts, and relinks tracked junctions (zero reboot).`;
          }
        }
        setRebuildConfirmButtonAppearance(hasDataLoss ? 'danger' : 'primary', 'Update AIM');
      }

      syncRebuildConfirmButtonState();
      return;
    }

    // Mode: 'rebuild' (geometry rebuild or drive-letter fallback)
    otherWrap?.classList.add('hidden');
    if (otherChk) otherChk.checked = false;
    if (forceWrap) forceWrap.classList.remove('hidden');

    const isMoveOnly = Boolean(modal.driveChanged && !modal.geometryChanged);
    renderRebuildDiff(snap.config.volume, modal.nextSettings.volume);
    configurePreserveCheckboxForPlan(plan, {
      allowInRam: true,
      defaultCheckedIfInRam: true,
      resetChecked: initDefaults,
    });

    const preserveChecked = Boolean(plan?.hasUserData && preserveChk && !preserveChk.disabled && preserveChk.checked);
    const hasDataLoss = Boolean((plan ? plan.hasUserData : true) && !preserveChecked);
    modalEl?.classList.toggle('danger-card', hasDataLoss);
    modalEl?.classList.toggle('is-safe-migration', !hasDataLoss);
    if (titleEl) {
      if (preserveChecked) {
        titleEl.textContent = isMoveOnly ? 'Confirm RAMDisk Drive Move' : 'Confirm RAMDisk Migration & Rebuild';
      } else if (plan && !plan.hasUserData) {
        titleEl.textContent = isMoveOnly ? 'Confirm RAMDisk Drive Move' : 'Confirm RAMDisk Rebuild';
      } else {
        titleEl.textContent = 'Confirm Destructive RAMDisk Rebuild';
      }
    }

    if (impactEl) {
      const noticePrefix = modal.fallbackNotice ? `${modal.fallbackNotice} ` : '';
      if (preserveChecked) {
        const stageLoc = plan.inRamEligible
          ? `Temp Dynamic RAMDisk ${plan.tempRamDriveLetter || '?'}:\\`
          : `${formatStagingDriveLabel(plan.onDisk, 'disk')} (~${plan.onDisk?.estimatedWriteMB ?? plan.estimatedWriteMB ?? 0} MB)`;
        impactEl.className = 'callout info';
        impactEl.textContent = `${noticePrefix}Stages ${buildCount} build(s) (${formatBytesMB(scan.buildsBytes)}), caches (${formatBytesMB(scan.cachesBytes)}), plugin data (${formatBytesMB(scan.pluginsBytes)}), and external files via ${stageLoc}, then restores and relinks tracked junctions automatically.`;
      } else if (plan && !plan.hasUserData) {
        impactEl.className = 'callout info';
        impactEl.textContent = `${noticePrefix}Volume has no user data to lose. Tracked junctions will be relinked automatically.`;
      } else {
        impactEl.className = 'callout warn';
        impactEl.textContent = `${noticePrefix}Wipes ${buildCount} build(s) (${formatBytesMB(scan.buildsBytes)}), caches (${formatBytesMB(scan.cachesBytes)}), and plugin data (${formatBytesMB(scan.pluginsBytes)}). Tracked junctions will be relinked automatically.`;
      }
    }

    const confirmLbl = preserveChecked
      ? (isMoveOnly ? 'Migrate & Move' : 'Migrate & Rebuild')
      : 'Rebuild';
    setRebuildConfirmButtonAppearance(hasDataLoss ? 'danger' : 'primary', confirmLbl);
    syncRebuildConfirmButtonState();
  }

  async function fetchMigrationPlan(
    body,
    { title = 'Checking Migration Options', message = 'Checking RAM headroom & staging storage…' } = {}
  ) {
    ui.migrationProbeBusy = true;
    clearJobProgressTimer();
    ui.jobProgress = {
      status: 'running',
      title,
      elevatedState: null,
      priorLines: [],
      initialLine: message,
      serverLines: [],
      extraLines: [],
      outcome: null,
      compact: true,
      persistent: false,
      autoCloseMs: DOCK_JOB_AUTOCLOSE_MS,
      timerId: null,
      _isMigrationProbe: true,
    };
    renderJobProgressState();
    syncViewLockUi();
    try {
      const res = await apiPostJson('/api/migration-plan', body);
      return res?.plan || null;
    } finally {
      ui.migrationProbeBusy = false;
      if (ui.jobProgress?._isMigrationProbe) {
        clearJobProgress({ sync: true });
      }
      syncViewLockUi();
    }
  }

  function openRebuildModalForSettings({ migrationPlan = null, fallbackNotice = null } = {}) {
    if (!ui.snapshot) return;
    const cfg = ui.snapshot.config;
    const nextSettings = collectSettingsPayload();
    const driveChanged = nextSettings.volume.driveLetter !== cfg.volume.driveLetter;
    const geometryChanged =
      nextSettings.volume.sizeGB !== cfg.volume.sizeGB ||
      nextSettings.volume.blockSizeExp !== cfg.volume.blockSizeExp ||
      Boolean(nextSettings.volume.dynamic) !== Boolean(cfg.volume.dynamic);
    const labelChanged = nextSettings.volume.label !== cfg.volume.label;

    ui.rebuildModal = {
      mode: 'rebuild',
      migrationPlan,
      nextSettings,
      driveChanged,
      geometryChanged,
      labelChanged,
      fallbackNotice,
    };
    syncRebuildModalUi({ initDefaults: true });
    setRebuildConfirmOpen(true);
  }

  function openRebuildModalForUpdateAim({ migrationPlan = null, isPinnedTarget = true } = {}) {
    if (!ui.snapshot) return;
    const cfg = ui.snapshot.config;
    const aimPrereq = ui.snapshot.prerequisites?.aimToolkit || {};
    const activeDriveUpper = (cfg.volume?.driveLetter || '').trim().toUpperCase();
    const otherAimDisks = (ui.snapshot.detectedAimDisks || []).filter(
      (d) => !activeDriveUpper || String(d.driveLetter || '').toUpperCase() !== activeDriveUpper
    );
    const otherCount = Math.max(otherAimDisks.length, Number(ui.snapshot.otherAimDisksCount || 0));

    ui.rebuildModal = {
      mode: 'update-aim',
      migrationPlan,
      isPinnedTarget: Boolean(isPinnedTarget),
      activeDriveLetter: activeDriveUpper,
      otherAimDisks,
      otherCount,
      installedVersion: aimPrereq.installedVersion || cfg.volume?.aimVersion || '?',
      targetVersion: aimPrereq.updateTargetVersion || (isPinnedTarget ? aimPrereq.pinnedVersion : aimPrereq.latestVersion) || '?',
    };
    syncRebuildModalUi({ initDefaults: true });
    setRebuildConfirmOpen(true);
  }

  $('rebuild-preserve-data')?.addEventListener('change', () => {
    if (ui.rebuildModal) {
      syncRebuildModalUi({ initDefaults: false });
    }
  });

  $('rebuild-dismount-other-disks')?.addEventListener('change', () => {
    if (ui.rebuildModal?.mode === 'update-aim') {
      syncRebuildModalUi({ initDefaults: false, resetPreserveForDismountToggle: true });
    }
  });

  $('btn-settings-apply').addEventListener('click', async () => {
    if (!ui.snapshot || isViewLocked()) return;
    clearPersistentDockError({ sync: false });
    const cfg = ui.snapshot.config;
    const labelChanged = ui.dirtyFields.has('volume.label');
    const driveChanged = ui.dirtyFields.has('volume.driveLetter');
    const geometryChanged =
      ui.dirtyFields.has('volume.sizeGB') ||
      ui.dirtyFields.has('volume.blockSizeExp') ||
      ui.dirtyFields.has('volume.dynamic');

    const next = collectSettingsPayload();

    if (geometryChanged) {
      let plan = null;
      try {
        plan = await fetchMigrationPlan({
          targetDriveLetter: next.volume.driveLetter,
          sizeGB: next.volume.sizeGB,
          dynamic: next.volume.dynamic,
          blockSizeExp: next.volume.blockSizeExp,
          isDriverUpgrade: false,
        });
      } catch (err) {
        failJobProgress({
          title: 'Failed to Probe Migration Plan',
          message: err?.message || 'Unable to evaluate migration options.',
          persistent: false,
        });
        return;
      }
      openRebuildModalForSettings({ migrationPlan: plan });
      return;
    }

    if (driveChanged && !geometryChanged) {
      const hasLocks = hasActiveVolumeLock(ui.snapshot.scan);
      if (hasLocks) {
        let plan = null;
        try {
          plan = await fetchMigrationPlan({
            targetDriveLetter: next.volume.driveLetter,
            sizeGB: next.volume.sizeGB,
            dynamic: next.volume.dynamic,
            blockSizeExp: next.volume.blockSizeExp,
            isDriverUpgrade: false,
          });
        } catch (err) {
          failJobProgress({
            title: 'Failed to Probe Migration Plan',
            message: err?.message || 'Unable to evaluate drive move options.',
            persistent: false,
          });
          return;
        }
        openRebuildModalForSettings({
          migrationPlan: plan,
          fallbackNotice: null,
        });
        return;
      }

      await runOperation('apply-settings', next, {
        lockView: true,
        progressDelayMs: 0,
        title: 'Moving RAMDisk Drive Letter',
        initialMessage: `Moving RAMDisk from ${cfg.volume.driveLetter}:\\ to ${next.volume.driveLetter}:\\…`,
        completionMessage: (okRes) =>
          okRes?.rebootRequired
            ? 'Reboot required to finish moving drive letter.'
            : `RAMDisk moved to ${next.volume.driveLetter}:\\.`,
        errorTitle: 'Failed to Move Drive Letter',
        persistentError: true,
        isSettingsApply: true,
        successToast: `RAMDisk moved to ${next.volume.driveLetter}:\\.`,
        onSuccessBeforeApply: (okRes) => {
          ui.dirtyFields.clear();
          ui.draftValues.clear();
          clearPersistentDockError({ sync: false });
          if (okRes?.rebootRequired) {
            ui.settingsOpen = false;
          }
        },
      });
      return;
    }

    if (labelChanged && !driveChanged && !geometryChanged) {
      await runOperation('apply-settings', next, {
        lockView: true,
        progressDelayMs: 0,
        title: 'Updating Volume Label',
        initialMessage: 'Updating volume label…',
        completionMessage: 'Volume label updated.',
        errorTitle: 'Failed to Apply Settings',
        persistentError: true,
        isSettingsApply: true,
        successToast: 'Volume label updated.',
        onSuccessBeforeApply: () => {
          ui.dirtyFields.clear();
          ui.draftValues.clear();
          clearPersistentDockError({ sync: false });
        },
      });
      return;
    }

    const secDirty = ui.dirtyFields.has('volume.defenderExclusion');
    const subfolderDirty = ui.dirtyFields.has('build.rootSubfolder');
    await runOperation('apply-settings', next, {
      lockView: true,
      progressDelayMs: secDirty ? 0 : DELAYED_PROGRESS_MS,
      title: secDirty ? 'Updating Defender Exclusion' : 'Applying Settings',
      initialMessage: secDirty
        ? 'Preparing Windows Defender exclusion update…'
        : subfolderDirty
          ? 'Moving RAMDisk root subfolder & relinking junctions…'
          : 'Applying settings…',
      completionMessage: secDirty ? 'Windows Defender exclusion updated.' : 'Settings applied.',
      errorTitle: 'Failed to Apply Settings',
      persistentError: true,
      isSettingsApply: true,
      successToast: 'Settings applied.',
      onSuccessBeforeApply: () => {
        ui.dirtyFields.clear();
        ui.draftValues.clear();
        clearPersistentDockError({ sync: false });
      },
    });
  });

  $('btn-cancel-rebuild').addEventListener('click', () => {
    setRebuildConfirmOpen(false);
  });

  $('btn-confirm-rebuild').addEventListener('click', async () => {
    if (isOperationLocked()) return;
    const modal = ui.rebuildModal || { mode: 'rebuild' };

    if (modal.mode === 'update-aim') {
      const dismountOther = Boolean(modal.otherCount > 0 && $('rebuild-dismount-other-disks')?.checked);
      const willDismountManaged = modal.otherCount === 0 || dismountOther;
      const preserveChk = $('rebuild-preserve-data');
      const preserveChecked = Boolean(
        willDismountManaged &&
        modal.migrationPlan?.hasUserData &&
        preserveChk &&
        !preserveChk.disabled &&
        preserveChk.checked
      );
      const migrationMode =
        willDismountManaged && preserveChecked && modal.migrationPlan?.onDisk?.eligible
          ? 'on-disk'
          : 'none';
      const payload = {
        updateAim: true,
        aimSource: modal.isPinnedTarget ? 'pinned' : 'latest',
        allowUnpinnedInstaller: !modal.isPinnedTarget,
        migrationMode,
        preserveData: preserveChecked,
        dismountOtherAimDisks: dismountOther,
        forceDismount: Boolean(willDismountManaged && $('rebuild-force-dismount')?.checked),
      };
      ui.rebuildConfirmOpen = false;
      ui.rebuildModal = null;
      $('rebuild-modal')?.classList.add('hidden');
      await runOperation('update-aim', payload, {
        lockView: true,
        progressDelayMs: 0,
        title: 'Updating AIM Toolkit',
        initialMessage: 'Checking prerequisites…',
        completionMessage: (okRes) =>
          okRes?.rebootRequired ? 'AIM Toolkit updated — reboot required.' : 'AIM Toolkit updated.',
        errorTitle: 'Failed to Update AIM Toolkit',
        persistentError: false,
        successToast: 'AIM Toolkit updated.',
        onSuccessBeforeApply: (okRes) => {
          if (okRes?.rebootRequired) {
            ui.settingsOpen = false;
          }
        },
      });
      return;
    }

    const plan = modal.migrationPlan || null;
    const preserveChk = $('rebuild-preserve-data');
    const preserveChecked = Boolean(
      plan?.hasUserData &&
      preserveChk &&
      !preserveChk.disabled &&
      preserveChk.checked
    );
    let migrationMode = 'none';
    if (preserveChecked) {
      if (plan.inRamEligible) migrationMode = 'in-ram';
      else if (plan.onDisk?.eligible) migrationMode = 'on-disk';
    }
    const payload = {
      ...collectSettingsPayload(),
      confirmRebuild: true,
      forceDismount: Boolean($('rebuild-force-dismount')?.checked),
      migrationMode,
      preserveData: preserveChecked,
    };
    const resumeLine = preserveChecked
      ? `Selected migration mode: ${migrationMode}.`
      : 'Selected: wipe & rebuild without staging.';
    ui.rebuildConfirmOpen = false;
    ui.rebuildModal = null;
    $('rebuild-modal')?.classList.add('hidden');
    resumeJobProgressFromConfirmation(resumeLine);

    await runOperation('apply-settings', payload, {
      lockView: true,
      progressDelayMs: 0,
      title: 'Rebuild',
      initialMessage: preserveChecked ? 'Starting RAMDisk migration & rebuild…' : 'Starting RAMDisk rebuild…',
      completionMessage: (okRes) =>
        okRes?.rebootRequired ? 'Reboot required to finish rebuild.' : 'RAMDisk rebuilt successfully.',
      errorTitle: 'Failed to Apply Settings',
      persistentError: true,
      isSettingsApply: true,
      successToast: 'RAMDisk rebuilt successfully.',
      onSuccessBeforeApply: (okRes) => {
        ui.dirtyFields.clear();
        ui.draftValues.clear();
        clearPersistentDockError({ sync: false });
        if (okRes?.rebootRequired) {
          ui.settingsOpen = false;
        }
      },
    });
  });

  $('btn-clear-pooled-deps').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-clear-pooled-deps'), 'clear-pooled-deps', 'global', async () => {
      await runOperation(
        'clear-pooled-deps',
        {},
        {
          lockView: true,
          progressDelayMs: DELAYED_PROGRESS_MS,
          title: 'Clearing Pooled Dependencies',
          initialMessage: 'Clearing pooled PlatformIO libraries & junctions…',
          completionMessage: 'Cleared pooled PlatformIO dependencies.',
          errorTitle: 'Failed to Clear Pooled Dependencies',
          persistentError: false,
          successToast: 'Cleared pooled PlatformIO dependencies.',
        }
      );
    });
  });

  $('set-update-confirm-unpinned')?.addEventListener('change', () => {
    recomputeSettingsDirtyUi();
  });

  $('btn-settings-update-aim').addEventListener('click', async () => {
    if (isViewLocked()) return;
    const aimPrereq = ui.snapshot?.prerequisites?.aimToolkit || {};
    const isPinnedTarget = Boolean(aimPrereq.updateTargetPinned);
    if (!isPinnedTarget && !$('set-update-confirm-unpinned')?.checked) {
      recomputeSettingsDirtyUi();
      return;
    }
    const cfg = ui.snapshot?.config;
    if (cfg?.state === 'active' && cfg?.ownershipMode === 'managed') {
      let plan = null;
      try {
        plan = await fetchMigrationPlan(
          { isDriverUpgrade: true },
          { title: 'Checking Upgrade Options', message: 'Checking staging storage & virtual disks…' }
        );
      } catch (err) {
        failJobProgress({
          title: 'Failed to Probe Migration Plan',
          message: err?.message || 'Unable to evaluate AIM Toolkit upgrade options.',
          persistent: false,
        });
        return;
      }
      openRebuildModalForUpdateAim({ migrationPlan: plan, isPinnedTarget });
      return;
    }
    await runOperation(
      'update-aim',
      {
        updateAim: true,
        aimSource: isPinnedTarget ? 'pinned' : 'latest',
        allowUnpinnedInstaller: !isPinnedTarget,
      },
      {
        lockView: true,
        progressDelayMs: 0,
        title: 'Updating AIM Toolkit',
        initialMessage: 'Checking prerequisites…',
        completionMessage: (okRes) =>
          okRes?.rebootRequired ? 'AIM Toolkit updated — reboot required.' : 'AIM Toolkit updated.',
        errorTitle: 'Failed to Update AIM Toolkit',
        persistentError: false,
        successToast: 'AIM Toolkit updated.',
        onSuccessBeforeApply: (okRes) => {
          if (okRes?.rebootRequired) {
            ui.settingsOpen = false;
          }
        },
      }
    );
  });

  $('btn-uninstall').addEventListener('click', () => {
    handleTwoClickConfirm($('btn-uninstall'), 'uninstall', 'global', async () => {
      const isAdopted = ui.snapshot?.config?.ownershipMode === 'adopted';
      const uninstallDriver =
        !isAdopted &&
        !$('uninstall-driver-wrap').classList.contains('hidden') &&
        $('chk-uninstall-driver').checked;
      const opOpts = {
        lockView: true,
        progressDelayMs: 0,
        title: isAdopted
          ? 'Disconnecting RAMDisk'
          : uninstallDriver
            ? 'Removing RAMDisk & Driver'
            : 'Removing RAMDisk',
        initialMessage: isAdopted
          ? 'Detaching tracked project junctions…'
          : uninstallDriver
            ? 'Preparing RAMDisk & AIM Toolkit removal…'
            : 'Preparing RAMDisk removal…',
        completionMessage: isAdopted
          ? 'RAMDisk disconnected. Returned to Dormant state.'
          : uninstallDriver
            ? 'RAMDisk and AIM Toolkit removed. Returned to Dormant state.'
            : 'RAMDisk removed. Returned to Dormant state.',
        errorTitle: isAdopted ? 'Failed to Disconnect RAMDisk' : 'Failed to Remove RAMDisk',
        persistentError: false,
        successToast: 'Returned to Dormant state.',
        onSuccessBeforeApply: () => {
          ui.settingsOpen = false;
          ui.dirtyFields.clear();
          ui.draftValues.clear();
          clearPersistentDockError({ sync: false });
          delete $('adopt-root-subfolder').dataset.userEdited;
        },
      };
      if (uninstallDriver) {
        await runTrustGatedOperation('uninstall', { uninstallDriver }, opOpts);
      } else {
        await runOperation('uninstall', { uninstallDriver }, opOpts);
      }
    });
  });

  $('btn-cancel-aim-trust')?.addEventListener('click', () => {
    closeAimTrustModal();
  });

  $('btn-confirm-aim-trust')?.addEventListener('click', () => {
    if (!ui.aimTrustModal || isOperationLocked()) return;
    const selectedOpt = getSelectedTrustOption();
    const optKey = selectedOpt?.id || 'default';
    handleTwoClickConfirm($('btn-confirm-aim-trust'), 'aim-trust-confirm', optKey, async () => {
      if (!ui.aimTrustModal || isOperationLocked()) return;
      const { action, payload, opOpts, trust } = ui.aimTrustModal;
      const selected = getSelectedTrustOption();
      const forceDismountChecked = Boolean($('aim-trust-force-dismount')?.checked);
      const resumeLine = selected?.label ? `Selected: ${selected.label}` : 'Resuming operation…';
      closeAimTrustModal({ cancelled: false, resumeLine });

      const nextPayload = { ...payload };
      if (selected?.id === 'clean_reinstall_pinned') {
        nextPayload.aimTrustResolution = 'clean_reinstall_pinned';
        nextPayload.confirmCleanReinstall = true;
        nextPayload.forceDismount = forceDismountChecked;
      } else if (selected?.id === 'clean_reinstall_latest') {
        nextPayload.aimTrustResolution = 'clean_reinstall_latest';
        nextPayload.confirmCleanReinstall = true;
        nextPayload.allowUnpinnedInstaller = true;
        nextPayload.forceDismount = forceDismountChecked;
      } else if (selected?.id === 'clean_uninstall') {
        nextPayload.aimTrustResolution = 'clean_uninstall';
        nextPayload.confirmCleanReinstall = true;
        if (selected.allowUnpinned) {
          nextPayload.allowUnpinnedInstaller = true;
        }
        nextPayload.forceDismount = forceDismountChecked;
      } else if (selected?.id === 'install_latest') {
        nextPayload.aimSource = 'latest';
        nextPayload.allowUnpinnedInstaller = true;
      } else {
        nextPayload.aimTrustResolution = 'trust_current';
        nextPayload.refreshTrustedAimHashes = true;
        nextPayload.expectedInstalledDigest = String(trust?.manifestSha256 || '').toUpperCase();
      }

      await runOperation(action, nextPayload, opOpts);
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
      if (ui.aimTrustModal) {
        closeAimTrustModal();
      } else if (ui.rebuildConfirmOpen) {
        setRebuildConfirmOpen(false);
      } else if (ui.jobProgress && (ui.jobProgress.status === 'completed' || ui.jobProgress.status === 'error')) {
        clearJobProgress();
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
