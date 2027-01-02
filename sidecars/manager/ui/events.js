import { DELAYED_PROGRESS_MS } from './state.js';

/*
 * Cached RAM Build Side Pane — Long-Poll Loop, Event Wiring, Lifecycle & Boot Hydration.
 */

export function createEventsController({ state, dock, modals, settings, render }, env = globalThis) {
  const { doc, $, ui, SETTINGS_FIELDS, apiPostJson, disarmConfirm, handleTwoClickConfirm } = state;
  const {
    isOperationLocked,
    isViewLocked,
    syncFloatingDock,
    syncViewLockUi,
    isJobAutoCloseHeld,
    canJobAutoClose,
    clearJobProgress,
    clearPersistentDockError,
    clearJobProgressTimer,
    startJobAutoCloseCountdown,
    pauseAndResetJobAutoClose,
    resumeJobProgressFromConfirmation,
    failJobProgress,
    runOperation,
  } = dock;
  const {
    getSelectedTrustOption,
    closeAimTrustModal,
    setRebuildConfirmOpen,
    hasActiveVolumeLock,
    syncRebuildModalUi,
    fetchMigrationPlanWithFallback,
    openRebuildModalForSettings,
    openRebuildModalForUpdateAim,
  } = modals;
  const {
    clearSettingsDirtyState,
    recomputeSettingsDirtyUi,
    populateSettingsFromSnapshot,
    collectSettingsPayload,
  } = settings;
  const {
    syncDormantAimSourceUi,
    renderDormant,
    renderLoadingView,
    applySnapshot,
    syncTestCountdownTicker,
    stopTestCountdownTicker,
  } = render;

  const win = env?.window || env;
  const setTimer = env?.setTimeout || setTimeout;
  const AbortCtrl = env?.AbortController || AbortController;
  const EventCtor = env?.Event || (typeof Event === 'function' ? Event : null);
  const ResizeObs = env?.ResizeObserver;

  let resizeObserver = null;
  let bound = false;

  async function refreshState(signal = undefined, gen = ui.pollGen, { cached = false } = {}) {
    try {
      const res = await apiPostJson('/api/state', cached ? { cached: true } : {}, signal);
      if (gen !== ui.pollGen) return;
      if (Number.isFinite(res?.seq) && res.seq > ui.seq) {
        ui.seq = res.seq;
      }
      if (res?.state) {
        applySnapshot(res.state);
      } else if (ui.snapshot === null && !ui.initialScanRetryBusy) {
        ui.initialScanFailed = Boolean(res?.initialScanFailed);
        ui.initialScanError = res?.error || null;
        renderLoadingView();
        syncViewLockUi();
      }
    } catch (err) {
      if (signal?.aborted || err?.name === 'AbortError' || gen !== ui.pollGen) return;
      if (ui.snapshot === null) {
        if (!ui.initialScanRetryBusy) {
          ui.initialScanFailed = true;
          ui.initialScanError = err?.message || 'Failed to probe system environment.';
          renderLoadingView();
          syncViewLockUi();
        }
        return;
      }
      failJobProgress({ title: 'Failed to Refresh State', message: err.message, persistent: false });
    }
  }

  async function retryInitialScan() {
    if (ui.snapshot !== null || ui.initialScanRetryBusy || isViewLocked()) return;
    ui.initialScanRetryBusy = true;
    ui.initialScanFailed = false;
    ui.initialScanError = null;
    renderLoadingView();
    syncViewLockUi();
    try {
      const res = await apiPostJson('/api/action', { action: 'refresh' });
      if (Number.isFinite(res?.seq) && res.seq > ui.seq) {
        ui.seq = res.seq;
      }
      if (res?.state) {
        applySnapshot(res.state);
        if (ui.snapshot === null) {
          ui.initialScanRetryBusy = false;
          renderLoadingView();
          syncViewLockUi();
        }
      } else {
        ui.initialScanRetryBusy = false;
        ui.initialScanFailed = true;
        ui.initialScanError = res?.error || 'Failed to probe system environment.';
        renderLoadingView();
        syncViewLockUi();
      }
    } catch (err) {
      ui.initialScanRetryBusy = false;
      ui.initialScanFailed = true;
      ui.initialScanError = err?.message || 'Failed to probe system environment.';
      renderLoadingView();
      syncViewLockUi();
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

    const initAc = new AbortCtrl();
    ui.pollAbort = initAc;
    try {
      await refreshState(initAc.signal, gen, { cached: true });
    } finally {
      if (ui.pollAbort === initAc) ui.pollAbort = null;
    }

    while (ui.pollRunning && ui.paneVisible && gen === ui.pollGen) {
      const ac = new AbortCtrl();
      ui.pollAbort = ac;
      try {
        const res = await apiPostJson('/api/stream', { sinceSeq: ui.seq, waitMs: 12000 }, ac.signal);
        if (gen !== ui.pollGen) break;
        if (Number.isFinite(res?.seq) && res.seq > ui.seq) {
          ui.seq = res.seq;
        }
        if (res?.state) {
          applySnapshot(res.state);
        } else if (ui.snapshot === null && !ui.initialScanRetryBusy) {
          ui.initialScanFailed = Boolean(res?.initialScanFailed);
          ui.initialScanError = res?.error || null;
          renderLoadingView();
          syncViewLockUi();
        }
      } catch {
        if (ac.signal.aborted || !ui.paneVisible || gen !== ui.pollGen) break;
        await new Promise((r) => setTimer(r, 900));
      } finally {
        if (ui.pollAbort === ac) ui.pollAbort = null;
      }
    }

    if (gen === ui.pollGen) {
      ui.pollRunning = false;
    }
  }

  function bindReturnToDormantButton(btnId, { action, title, completionMessage, errorTitle }) {
    $(btnId)?.addEventListener('click', () => {
      if (isViewLocked()) return;
      return runOperation(
        action,
        {},
        {
          lockView: true,
          progressDelayMs: DELAYED_PROGRESS_MS,
          title,
          initialMessage: 'Requesting junction detach & return to dormant state…',
          completionMessage,
          errorTitle,
          persistentError: false,
          onSuccessBeforeApply: () => {
            if ($('adopt-root-subfolder')?.dataset) {
              delete $('adopt-root-subfolder').dataset.userEdited;
            }
          },
        }
      );
    });
  }

  function runUpdateAimOperation(payload) {
    return runOperation('update-aim', payload, {
      lockView: true,
      progressDelayMs: 0,
      title: 'Updating AIM Toolkit',
      initialMessage: 'Initiating AIM Toolkit update…',
      completionMessage: (okRes) =>
        okRes?.rebootRequired
          ? 'AIM Toolkit updated — Windows reboot required to activate the updated driver.'
          : 'AIM Toolkit updated — no reboot required.',
      errorTitle: 'Failed to Update AIM Toolkit',
      persistentError: false,
      successToast: (okRes) =>
        okRes?.rebootRequired
          ? 'AIM Toolkit updated — Windows reboot required to activate the updated driver.'
          : 'AIM Toolkit updated — no reboot required.',
      onSuccessBeforeApply: (okRes) => {
        if (okRes?.rebootRequired) {
          ui.settingsOpen = false;
        }
      },
    });
  }

  function computePaneVisible() {
    if (doc?.visibilityState === 'hidden') return false;
    const docEl = doc?.documentElement;
    if (!docEl) return true;
    return docEl.clientWidth > 16 && docEl.clientHeight > 16;
  }

  function updatePaneVisibility() {
    const visible = computePaneVisible();
    if (visible === ui.paneVisible) return;
    ui.paneVisible = visible;
    if (!visible) {
      disarmConfirm();
      cancelPoll();
      stopTestCountdownTicker();
    } else {
      syncTestCountdownTicker();
      startPollLoop();
    }
  }

  function onDocKeydown(e) {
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
  }

  function onWinPagehide() {
    disarmConfirm();
    cancelPoll();
    stopTestCountdownTicker();
  }

  function bindEvents() {
    if (bound) return;
    bound = true;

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

    $('btn-refresh')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      if (ui.snapshot === null) {
        retryInitialScan();
        return;
      }
      runOperation('refresh', {}, { errorTitle: 'Failed to Refresh' });
    });

    $('btn-loading-retry')?.addEventListener('click', () => {
      retryInitialScan();
    });

    $('btn-settings')?.addEventListener('click', () => {
      if (isOperationLocked()) return;
      ui.settingsOpen = !ui.settingsOpen;
      if (!ui.settingsOpen) {
        setRebuildConfirmOpen(false, { sync: false });
        clearPersistentDockError({ sync: false });
      }
      if (ui.snapshot) applySnapshot(ui.snapshot);
      else syncFloatingDock();
    });

    $('btn-settings-back')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      ui.settingsOpen = false;
      setRebuildConfirmOpen(false, { sync: false });
      clearPersistentDockError({ sync: false });
      if (ui.snapshot) applySnapshot(ui.snapshot);
      else syncFloatingDock();
    });

    $('btn-repair-acl')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      return runOperation(
        'repair-volume-acl',
        {},
        {
          lockView: true,
          progressDelayMs: 0,
          title: 'Repairing RAMDisk Permissions',
          initialMessage: 'Requesting RAMDisk permission repair\u2026',
          completionMessage: (okRes) => okRes?.warning || 'RAMDisk permissions and boot auto-initialization repaired.',
          errorTitle: 'Failed to Repair RAMDisk Permissions',
          persistentError: false,
          successToast: (okRes) => okRes?.warning || 'RAMDisk permissions repaired.',
        }
      );
    });

    $('adopt-disk-select')?.addEventListener('change', () => {
      if (ui.snapshot) renderDormant(ui.snapshot);
    });

    $('btn-toggle-create-new')?.addEventListener('click', () => {
      ui.forceCreateNewForm = !ui.forceCreateNewForm;
      if (ui.snapshot) renderDormant(ui.snapshot);
    });

    $('adopt-root-subfolder')?.addEventListener('input', () => {
      $('adopt-root-subfolder').dataset.userEdited = '1';
    });

    $('btn-adopt-disk')?.addEventListener('click', () => {
      const driveLetter = $('adopt-disk-select').value || ui.snapshot?.detectedAimDisks?.[0]?.driveLetter;
      const rootSubfolder = $('adopt-root-subfolder').value.trim();
      return runOperation(
        'adopt',
        { driveLetter, rootSubfolder },
        {
          errorTitle: 'Failed to Adopt RAMDisk',
          onSuccessBeforeApply: () => {
            if ($('adopt-root-subfolder')?.dataset) {
              delete $('adopt-root-subfolder').dataset.userEdited;
            }
          },
        }
      );
    });

    $('inst-size')?.addEventListener('input', () => {
      $('inst-size').dataset.userEdited = '1';
    });

    $('inst-dynamic')?.addEventListener('change', () => {
      if (ui.snapshot) renderDormant(ui.snapshot);
    });

    $('inst-ccache')?.addEventListener('change', () => {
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
          if (typeof EventCtor === 'function' && typeof $('inst-local-aim').dispatchEvent === 'function') {
            $('inst-local-aim').dispatchEvent(new EventCtor('input', { bubbles: true }));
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

    $('btn-install')?.addEventListener('click', () => {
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
      return runOperation('install', payload, {
        lockView: true,
        progressDelayMs: 0,
        title: 'Installing RAMDisk',
        initialMessage: 'Initiating RAMDisk installation…',
        completionMessage: (res) =>
          res?.rebootRequired
            ? 'AIM Toolkit installed — reboot required to mount RAMDisk.'
            : 'RAMDisk installed and mounted.',
        errorTitle: 'Failed to Install RAMDisk',
        persistentError: false,
      });
    });

    $('btn-clear-caches')?.addEventListener('click', () => {
      handleTwoClickConfirm($('btn-clear-caches'), 'clear-caches', 'global', () => {
        runOperation(
          'clear-caches',
          {},
          {
            lockView: true,
            progressDelayMs: DELAYED_PROGRESS_MS,
            title: 'Clearing Caches',
            initialMessage: 'Requesting cache cleanup…',
            completionMessage: 'Cleared compiler & temp caches.',
            errorTitle: 'Failed to Clear Caches',
            successToast: 'Cleared compiler & temp caches.',
          }
        );
      });
    });

    $('btn-prune-orphans')?.addEventListener('click', () =>
      runOperation(
        'prune-orphans',
        {},
        {
          lockView: true,
          progressDelayMs: DELAYED_PROGRESS_MS,
          title: 'Pruning Orphan Builds',
          initialMessage: 'Requesting orphan build cleanup…',
          completionMessage: 'Pruned orphaned build directories.',
          errorTitle: 'Failed to Prune Orphans',
          successToast: 'Pruned orphaned build directories.',
        }
      )
    );

    $('btn-remount')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      return runOperation(
        'mount',
        {},
        {
          lockView: true,
          progressDelayMs: 0,
          title: 'Remounting RAMDisk',
          initialMessage: 'Initiating RAMDisk remount…',
          completionMessage: (res) =>
            res?.rebootRequired ? 'Reboot required to finish remount.' : 'RAMDisk remounted.',
          errorTitle: 'Failed to Remount RAMDisk',
          persistentError: false,
        }
      );
    });

    $('btn-finish-post-reboot-mount')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      return runOperation(
        'finish-post-reboot-mount',
        {},
        {
          lockView: true,
          progressDelayMs: 0,
          title: 'Mounting RAMDisk',
          initialMessage: 'Initiating post-reboot RAMDisk mount…',
          completionMessage: (res) =>
            res?.rebootRequired ? 'Reboot required to finish mount.' : 'RAMDisk mounted.',
          errorTitle: 'Failed to Finish Post-Reboot Mount',
          persistentError: false,
        }
      );
    });

    $('btn-recheck-unmounted')?.addEventListener('click', () =>
      runOperation('recheck', {}, { errorTitle: 'Failed to Recheck RAMDisk' })
    );
    $('btn-recheck-reboot')?.addEventListener('click', () =>
      runOperation('recheck', {}, { errorTitle: 'Failed to Recheck RAMDisk' })
    );

    $('btn-unmounted-settings')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      ui.settingsOpen = true;
      if (ui.snapshot) applySnapshot(ui.snapshot);
    });

    bindReturnToDormantButton('btn-unmounted-dormant', {
      action: 'return-to-dormant',
      title: 'Returning to Dormant',
      completionMessage: 'Returned to Dormant state.',
      errorTitle: 'Failed to Return to Dormant',
    });
    bindReturnToDormantButton('btn-disconnect-unmounted', {
      action: 'disconnect',
      title: 'Disconnecting RAMDisk',
      completionMessage: 'RAMDisk disconnected. Returned to Dormant state.',
      errorTitle: 'Failed to Disconnect RAMDisk',
    });
    bindReturnToDormantButton('btn-reboot-dormant', {
      action: 'return-to-dormant',
      title: 'Returning to Dormant',
      completionMessage: 'Returned to Dormant state.',
      errorTitle: 'Failed to Return to Dormant',
    });

    $('btn-take-over')?.addEventListener('click', () =>
      runOperation('take-over', {}, { errorTitle: 'Failed to Manage Volume' })
    );

    for (const spec of SETTINGS_FIELDS) {
      const el = spec.el();
      if (!el) continue;
      const ev = el.tagName === 'SELECT' || el.type === 'checkbox' ? 'change' : 'input';
      el.addEventListener(ev, () => {
        if (ui.rebuildConfirmOpen) {
          setRebuildConfirmOpen(false);
          return;
        }
        recomputeSettingsDirtyUi();
      });
    }

    $('btn-settings-reset')?.addEventListener('click', () => {
      if (isViewLocked()) return;
      clearSettingsDirtyState();
      setRebuildConfirmOpen(false, { sync: false });
      if (ui.snapshot) populateSettingsFromSnapshot(ui.snapshot, true);
      else syncFloatingDock();
    });

    $('rebuild-preserve-data')?.addEventListener('change', () => {
      if (ui.rebuildModal) {
        syncRebuildModalUi({ initDefaults: false });
      }
    });

    $('rebuild-mode-inram')?.addEventListener('change', () => {
      if (ui.rebuildModal) {
        ui.rebuildModal.selectedMigrationMode = 'in-ram';
        syncRebuildModalUi({ initDefaults: false });
      }
    });

    $('rebuild-mode-ondisk')?.addEventListener('change', () => {
      if (ui.rebuildModal) {
        ui.rebuildModal.selectedMigrationMode = 'on-disk';
        syncRebuildModalUi({ initDefaults: false });
      }
    });

    $('rebuild-dismount-other-disks')?.addEventListener('change', () => {
      if (ui.rebuildModal?.mode === 'update-aim') {
        syncRebuildModalUi({ initDefaults: false });
      }
    });

    $('btn-settings-apply')?.addEventListener('click', async () => {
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
        const probe = await fetchMigrationPlanWithFallback(
          {
            targetDriveLetter: next.volume.driveLetter,
            sizeGB: next.volume.sizeGB,
            dynamic: next.volume.dynamic,
            blockSizeExp: next.volume.blockSizeExp,
            minFreePct: next.build.lowSpaceWarnPct,
            isDriverUpgrade: false,
          },
          { fallbackErrorMessage: 'Unable to evaluate migration options.' }
        );
        if (!probe.ok) return;
        openRebuildModalForSettings({ migrationPlan: probe.plan });
        return;
      }

      if (driveChanged && !geometryChanged) {
        if (hasActiveVolumeLock(ui.snapshot.scan)) {
          const probe = await fetchMigrationPlanWithFallback(
            {
              targetDriveLetter: next.volume.driveLetter,
              sizeGB: next.volume.sizeGB,
              dynamic: next.volume.dynamic,
              blockSizeExp: next.volume.blockSizeExp,
              minFreePct: next.build.lowSpaceWarnPct,
              isDriverUpgrade: false,
            },
            { fallbackErrorMessage: 'Unable to evaluate drive move options.' }
          );
          if (!probe.ok) return;
          openRebuildModalForSettings({
            migrationPlan: probe.plan,
            fallbackNotice: null,
          });
          return;
        }

        await runOperation('apply-settings', next, {
          lockView: true,
          progressDelayMs: 0,
          title: 'Moving RAMDisk Drive Letter',
          initialMessage: `Requesting drive letter move from ${cfg.volume.driveLetter}:\\ to ${next.volume.driveLetter}:\\…`,
          completionMessage: (okRes) =>
            okRes?.rebootRequired
              ? 'Reboot required to finish moving drive letter.'
              : `RAMDisk moved to ${next.volume.driveLetter}:\\.`,
          errorTitle: 'Failed to Move Drive Letter',
          persistentError: true,
          isSettingsApply: true,
          successToast: `RAMDisk moved to ${next.volume.driveLetter}:\\.`,
          onSuccessBeforeApply: (okRes) => {
            clearSettingsDirtyState();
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
          initialMessage: 'Requesting volume label update…',
          completionMessage: 'Volume label updated.',
          errorTitle: 'Failed to Apply Settings',
          persistentError: true,
          isSettingsApply: true,
          successToast: 'Volume label updated.',
          onSuccessBeforeApply: clearSettingsDirtyState,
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
          ? 'Requesting Windows Defender exclusion update…'
          : subfolderDirty
            ? 'Requesting root subfolder move & junction relink…'
            : 'Requesting settings update…',
        completionMessage: secDirty ? 'Windows Defender exclusion updated.' : 'Settings applied.',
        errorTitle: 'Failed to Apply Settings',
        persistentError: true,
        isSettingsApply: true,
        successToast: 'Settings applied.',
        onSuccessBeforeApply: clearSettingsDirtyState,
      });
    });

    $('btn-cancel-rebuild')?.addEventListener('click', () => {
      setRebuildConfirmOpen(false);
    });

    $('btn-confirm-rebuild')?.addEventListener('click', async () => {
      if (isOperationLocked()) return;
      const modal = ui.rebuildModal || { mode: 'rebuild' };

      if (modal.mode === 'update-aim') {
        const dismountOther = Boolean(modal.otherCount > 0 && $('rebuild-dismount-other-disks')?.checked);
        const willDismountManaged = modal.otherCount === 0 || dismountOther;
        const payload = {
          updateAim: true,
          aimSource: modal.isPinnedTarget ? 'pinned' : 'latest',
          allowUnpinnedInstaller: !modal.isPinnedTarget,
          migrationMode: 'none',
          preserveData: false,
          dismountOtherAimDisks: dismountOther,
          forceDismount: Boolean(willDismountManaged && $('rebuild-force-dismount')?.checked),
        };
        setRebuildConfirmOpen(false, { cancelAwaiting: false, sync: false });
        await runUpdateAimOperation(payload);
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
        if (plan.inRamEligible && plan.onDisk?.eligible) {
          migrationMode = modal.selectedMigrationMode === 'on-disk' ? 'on-disk' : 'in-ram';
        } else if (plan.inRamEligible) {
          migrationMode = 'in-ram';
        } else if (plan.onDisk?.eligible) {
          migrationMode = 'on-disk';
        }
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
      setRebuildConfirmOpen(false, { cancelAwaiting: false, sync: false });
      resumeJobProgressFromConfirmation(resumeLine);

      await runOperation('apply-settings', payload, {
        lockView: true,
        progressDelayMs: 0,
        title: 'Rebuild',
        initialMessage: preserveChecked ? 'Initiating RAMDisk migration & rebuild…' : 'Initiating RAMDisk rebuild…',
        completionMessage: (okRes) =>
          okRes?.rebootRequired ? 'Reboot required to finish rebuild.' : 'RAMDisk rebuilt successfully.',
        errorTitle: 'Failed to Apply Settings',
        persistentError: true,
        isSettingsApply: true,
        successToast: 'RAMDisk rebuilt successfully.',
        onSuccessBeforeApply: (okRes) => {
          clearSettingsDirtyState();
          if (okRes?.rebootRequired) {
            ui.settingsOpen = false;
          }
        },
      });
    });

    $('btn-clear-pooled-deps')?.addEventListener('click', () => {
      handleTwoClickConfirm($('btn-clear-pooled-deps'), 'clear-pooled-deps', 'global', async () => {
        await runOperation(
          'clear-pooled-deps',
          {},
          {
            lockView: true,
            progressDelayMs: DELAYED_PROGRESS_MS,
            title: 'Clearing Pooled Dependencies',
            initialMessage: 'Requesting pooled dependency cleanup…',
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

    $('btn-settings-update-aim')?.addEventListener('click', async () => {
      if (isViewLocked()) return;
      const aimPrereq = ui.snapshot?.prerequisites?.aimToolkit || {};
      const isPinnedTarget = Boolean(aimPrereq.updateTargetPinned);
      if (!isPinnedTarget && !$('set-update-confirm-unpinned')?.checked) {
        recomputeSettingsDirtyUi();
        return;
      }
      const cfg = ui.snapshot?.config;
      if (cfg?.state === 'active' && cfg?.ownershipMode === 'managed') {
        const probe = await fetchMigrationPlanWithFallback(
          { isDriverUpgrade: true },
          {
            title: 'Checking Upgrade Options',
            message: 'Checking virtual disks & upgrade options…',
            fallbackErrorMessage: 'Unable to evaluate AIM Toolkit upgrade options.',
          }
        );
        if (!probe.ok) return;
        openRebuildModalForUpdateAim({ migrationPlan: probe.plan, isPinnedTarget });
        return;
      }
      await runUpdateAimOperation({
        updateAim: true,
        aimSource: isPinnedTarget ? 'pinned' : 'latest',
        allowUnpinnedInstaller: !isPinnedTarget,
      });
    });

    $('btn-uninstall')?.addEventListener('click', () => {
      handleTwoClickConfirm($('btn-uninstall'), 'uninstall', 'global', async () => {
        const isAdopted = ui.snapshot?.config?.ownershipMode === 'adopted';
        const uninstallDriver =
          !isAdopted &&
          !$('uninstall-driver-wrap').classList.contains('hidden') &&
          $('chk-uninstall-driver').checked;
        await runOperation('uninstall', { uninstallDriver }, {
          lockView: true,
          progressDelayMs: 0,
          title: isAdopted
            ? 'Disconnecting RAMDisk'
            : uninstallDriver
              ? 'Removing RAMDisk & Driver'
              : 'Removing RAMDisk',
          initialMessage: isAdopted
            ? 'Initiating RAMDisk disconnect…'
            : uninstallDriver
              ? 'Initiating RAMDisk & AIM Toolkit removal…'
              : 'Initiating RAMDisk removal…',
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
            clearSettingsDirtyState();
            if ($('adopt-root-subfolder')?.dataset) {
              delete $('adopt-root-subfolder').dataset.userEdited;
            }
          },
        });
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

    doc?.addEventListener('keydown', onDocKeydown);
    win?.addEventListener('blur', disarmConfirm);
    win?.addEventListener('pagehide', onWinPagehide);
    doc?.addEventListener('visibilitychange', updatePaneVisibility);
    if (typeof ResizeObs === 'function' && doc?.documentElement) {
      resizeObserver = new ResizeObs(updatePaneVisibility);
      resizeObserver.observe(doc.documentElement);
    }
  }

  function init() {
    bindEvents();

    const initStateEl = $('crb-initial-state');
    if (initStateEl && initStateEl.textContent) {
      try {
        const initState = JSON.parse(initStateEl.textContent);
        if (initState && initState.config) {
          applySnapshot(initState);
        }
      } catch {}
    }

    if (!ui.snapshot) {
      renderLoadingView();
      syncViewLockUi();
    }

    ui.paneVisible = computePaneVisible();
    if (ui.paneVisible) {
      startPollLoop();
    }
  }

  function destroy() {
    disarmConfirm();
    cancelPoll();
    stopTestCountdownTicker();
    clearJobProgressTimer();
    resizeObserver?.disconnect?.();
    resizeObserver = null;
    doc?.removeEventListener?.('keydown', onDocKeydown);
    win?.removeEventListener?.('blur', disarmConfirm);
    win?.removeEventListener?.('pagehide', onWinPagehide);
    doc?.removeEventListener?.('visibilitychange', updatePaneVisibility);
    bound = false;
  }

  return {
    init,
    destroy,
    refreshState,
    cancelPoll,
    startPollLoop,
    computePaneVisible,
    updatePaneVisibility,
  };
}
