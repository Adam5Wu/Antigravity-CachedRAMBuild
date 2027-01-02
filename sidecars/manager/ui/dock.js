import { DOCK_JOB_AUTOCLOSE_MS, COMPACT_SUCCESS_AUTOCLOSE_MS } from './state.js';

/*
 * Cached RAM Build Side Pane — Floating Dock, View Locking, Job Popover & Operation Runner.
 */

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
    install: 'Installing RAMDisk',
    mount: 'Remounting RAMDisk',
    finishpostrebootmount: 'Mounting RAMDisk',
    applysettings: 'Applying Settings',
    movedriveletter: 'Moving RAMDisk Drive Letter',
    moverootsubfolder: 'Moving Root Subfolder',
    initvolumeacl: 'Repairing RAMDisk Permissions',
    repairvolumeacl: 'Repairing RAMDisk Permissions',
    deletebuild: 'Deleting Build',
    deleteplugindata: 'Deleting Plugin Data',
    deletetestrun: 'Deleting Test Run',
    clearcaches: 'Clearing Caches',
    clearpooleddeps: 'Clearing Pooled Dependencies',
    pruneorphans: 'Pruning Orphan Builds',
  };
  if (map[norm]) return map[norm];
  return raw;
}

export function computeJobLogLines(jp) {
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

export function createDockController(state, env = globalThis) {
  const { doc, $, ui, apiPostJson, disarmConfirm } = state;
  const setTimer = env?.setTimeout || setTimeout;
  const clearTimer = env?.clearTimeout || clearTimeout;
  const raf = env?.requestAnimationFrame;

  const callbacks = {
    recomputeSettingsDirtyUi: null,
    applySnapshot: null,
    setRebuildConfirmOpen: null,
    openAimTrustModal: null,
    openRebuildModalForSettings: null,
  };

  function bindCallbacks(next = {}) {
    Object.assign(callbacks, next);
  }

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
    if ($('btn-refresh')) {
      $('btn-refresh').disabled = viewLocked || (ui.snapshot === null && (!ui.initialScanFailed || ui.initialScanRetryBusy));
    }
    if ($('btn-settings')) $('btn-settings').disabled = opLocked;

    const elevReady = Boolean(snap?.prerequisites?.elevatedExec?.ready);
    const ccInstalled = Boolean(snap?.prerequisites?.ccache?.installed);

    if (ui.armedConfirm && (opLocked || (viewLocked && ui.armedConfirm.role !== 'aim-trust-confirm'))) {
      disarmConfirm();
    }
    if (ui.aimTrustModal && $('btn-confirm-aim-trust')) {
      $('btn-confirm-aim-trust').disabled = opLocked || !elevReady;
    }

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
    ];
    for (const id of dormantIds) {
      const el = $(id);
      if (el) el.disabled = viewLocked;
    }
    const dormUpdateEl = $('dormant-update-aim');
    if (dormUpdateEl) {
      dormUpdateEl.disabled = viewLocked || !elevReady;
      if (!elevReady) dormUpdateEl.checked = false;
    }
    if ($('btn-browse-local-aim')) $('btn-browse-local-aim').disabled = ui.browseOpen || viewLocked;
    if ($('inst-ccache')) $('inst-ccache').disabled = viewLocked || ccInstalled;
    if ($('btn-install')) $('btn-install').disabled = viewLocked || !elevReady;

    const nonElevatedIds = [
      'btn-unmounted-settings',
      'btn-unmounted-dormant',
      'btn-recheck-unmounted',
      'btn-disconnect-unmounted',
      'btn-recheck-reboot',
      'btn-reboot-dormant',
    ];
    for (const id of nonElevatedIds) {
      const el = $(id);
      if (el) el.disabled = viewLocked;
    }
    const elevatedOnlyIds = [
      'btn-remount',
      'btn-finish-post-reboot-mount',
    ];
    for (const id of elevatedOnlyIds) {
      const el = $(id);
      if (el) el.disabled = viewLocked || !elevReady;
    }

    const scan = snap?.scan || {};
    const builds = scan.builds || [];
    const anyBuildLocked = builds.some((b) => b.locked);
    const compilerTempBytes = Number(scan.compilerCacheBytes || 0) + Number(scan.tempBytes || 0);
    const unlockedTestsB = Number(scan.unlockedTestsBytes || 0);
    if ($('btn-clear-caches')) {
      $('btn-clear-caches').disabled = viewLocked || (compilerTempBytes === 0 && unlockedTestsB === 0) || anyBuildLocked;
    }
    if ($('btn-prune-orphans')) {
      $('btn-prune-orphans').disabled = viewLocked || builds.some((b) => b.isOrphan && b.locked);
    }
    if (typeof doc?.querySelectorAll === 'function') {
      for (const btn of doc.querySelectorAll(
        '#builds-list button:not([data-readonly="1"]), #plugins-list button:not([data-readonly="1"]), #tests-list button:not([data-readonly="1"])'
      )) {
        btn.disabled = viewLocked || btn.dataset.baseDisabled === '1';
      }
    }

    if (ui.settingsOpen) {
      callbacks.recomputeSettingsDirtyUi?.();
    } else {
      syncFloatingDock();
    }
  }

  function clearJobProgressTimer() {
    if (ui.jobProgress?.timerId) {
      clearTimer(ui.jobProgress.timerId);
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
    jp.timerId = setTimer(() => {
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
        if (typeof raf === 'function') {
          raf(() => {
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
      op.progressTimerId = setTimer(() => {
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
        trust: err.data?.trust ?? null,
        resolutionPlan: err.data?.resolutionPlan ?? null,
        migrationPlan: err.data?.migrationPlan ?? null,
        state: err.data?.state ?? null,
        httpStatus: err.httpStatus ?? null,
      };
    } finally {
      if (op.progressTimerId) clearTimer(op.progressTimerId);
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
        callbacks.applySnapshot?.(res.state);
      } else {
        syncJobProgressView(ui.snapshot);
        syncViewLockUi();
      }
      const toastMsg = typeof successToast === 'function' ? successToast(res) : successToast;
      if (toastMsg && !keptPopover) {
        showCompactSuccessNotice({ title: title || 'Done', message: toastMsg });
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
        callbacks.setRebuildConfirmOpen?.(false, { cancelAwaiting: false, sync: false });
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
        callbacks.applySnapshot?.(nextSnap);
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
      callbacks.openAimTrustModal?.({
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
        callbacks.applySnapshot?.(res.state);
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
      callbacks.openRebuildModalForSettings?.({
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
      callbacks.applySnapshot?.(res.state);
    } else {
      if (op.lockView && ui.snapshot?.activeJob && !/Another action\b.*in progress/i.test(errMsg)) {
        ui.snapshot = { ...ui.snapshot, activeJob: null };
      }
      syncJobProgressView(ui.snapshot);
      syncViewLockUi();
    }
    return res;
  }

  return {
    bindCallbacks,
    isOperationLocked,
    isViewLocked,
    syncFloatingDock,
    syncViewLockUi,
    clearJobProgressTimer,
    isJobAutoCloseHeld,
    canJobAutoClose,
    clearJobProgress,
    clearPersistentDockError,
    startJobAutoCloseCountdown,
    pauseAndResetJobAutoClose,
    renderJobProgressState,
    pauseJobProgressForConfirmation,
    resumeJobProgressFromConfirmation,
    completeJobProgress,
    failJobProgress,
    showCompactSuccessNotice,
    syncJobProgressView,
    runOperation,
  };
}
