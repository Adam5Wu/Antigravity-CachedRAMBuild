import {
  getByPath,
  parseOptionalIntInput,
  readInputValue,
  writeInputValue,
  formatBlockSizeOptionLabel,
} from './state.js';

/*
 * Cached RAM Build Side Pane — Settings Dirty Tracking, 3-Tier Classification & Payload Collection.
 */

export function createSettingsController(state, dock, modals) {
  const { doc, $, ui, SETTINGS_FIELDS, disarmConfirm } = state;
  const { isViewLocked, syncFloatingDock, clearPersistentDockError } = dock;
  const { setRebuildConfirmOpen, refreshRebuildModalLocks, syncRebuildConfirmButtonState } = modals;

  function clearSettingsDirtyState() {
    ui.dirtyFields.clear();
    ui.draftValues.clear();
    clearPersistentDockError({ sync: false });
  }

  function syncSettingsGroupStates(locked = false) {
    const ccOn = Boolean($('set-ccache-enabled')?.checked);
    $('set-ccache-group')?.classList.toggle('is-group-disabled', !ccOn);
    if ($('set-ccache-max')) $('set-ccache-max').disabled = !ccOn || locked;
    if ($('set-ccache-path')) $('set-ccache-path').disabled = !ccOn || locked;

    const vmOn = Boolean($('set-warmup-enabled')?.checked);
    $('set-warmup-group')?.classList.toggle('is-group-disabled', !vmOn);
    if ($('set-warmup-min')) $('set-warmup-min').disabled = !vmOn || locked;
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
    let subfolderDirty = false;

    for (const spec of SETTINGS_FIELDS) {
      if (spec.path === 'volume.defenderExclusion' && !defenderAvail) continue;
      const curVal = readInputValue(spec);
      const savedVal = getByPath(cfg, spec.path);
      const changed = curVal !== savedVal;
      const row = doc?.querySelector(`.field-row[data-field="${spec.path}"]`);
      if (row) row.classList.toggle('is-dirty', changed);
      if (changed) {
        ui.dirtyFields.add(spec.path);
        ui.draftValues.set(spec.path, curVal);
        if (spec.path === 'volume.defenderExclusion') securityDirty = true;
        else if (spec.path === 'volume.label') labelDirty = true;
        else if (spec.path === 'volume.driveLetter') driveDirty = true;
        else if (spec.path === 'build.rootSubfolder') subfolderDirty = true;
        else if (spec.path.startsWith('volume.')) geometryDirty = true;
      } else {
        ui.draftValues.delete(spec.path);
      }
    }

    const count = ui.dirtyFields.size;
    const hasDirty = count > 0;
    const countBadge = $('settings-dirty-count');
    countBadge.textContent = `${count} changed`;
    countBadge.classList.toggle('hidden', !hasDirty);

    if (ui.rebuildConfirmOpen && ui.rebuildModal?.mode === 'rebuild' && !driveDirty && !geometryDirty) {
      setRebuildConfirmOpen(false, { sync: false });
    }
    if (!hasDirty) {
      clearPersistentDockError({ sync: false });
    }

    const isSettingsLocked = isViewLocked();
    const isApplyingSettings = Boolean(ui.activeOp?.isSettingsApply);

    for (const spec of SETTINGS_FIELDS) {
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

    const elevReady = Boolean(snap.prerequisites?.elevatedExec?.ready);
    const repairBtn = $('btn-repair-acl');
    if (repairBtn) {
      repairBtn.disabled = isSettingsLocked || !elevReady || hasDirty;
      if (isSettingsLocked) {
        repairBtn.title = 'Wait for the current operation to finish.';
      } else if (!elevReady) {
        repairBtn.title = 'Elevated Execution is not ready.';
      } else if (hasDirty) {
        repairBtn.title = 'Apply or Reset unsaved settings changes first.';
      } else {
        repairBtn.title = 'Repair RAMDisk permissions and boot auto-initialization.';
      }
    }
    const hasBuildLocks = (snap.scan?.builds || []).some((b) => b.locked);
    const depsBaseDisabled = (snap.scan?.pioLibdepsBytes || 0) === 0 || hasBuildLocks;
    if ($('btn-clear-pooled-deps')) $('btn-clear-pooled-deps').disabled = maintenanceDisabled || depsBaseDisabled;
    const aimPrereq = snap.prerequisites?.aimToolkit || {};
    const updateNeedsConfirm = Boolean(aimPrereq.installed && aimPrereq.updateAvailable && !aimPrereq.updateTargetPinned);
    const updateConfirmed = !updateNeedsConfirm || Boolean($('set-update-confirm-unpinned')?.checked);
    if ($('set-update-confirm-unpinned')) $('set-update-confirm-unpinned').disabled = maintenanceDisabled || !elevReady;
    if ($('btn-settings-update-aim')) $('btn-settings-update-aim').disabled = maintenanceDisabled || !elevReady || !updateConfirmed;
    if ($('btn-uninstall')) $('btn-uninstall').disabled = maintenanceDisabled || (!isAdopted && !elevReady);
    if (ui.rebuildConfirmOpen) {
      refreshRebuildModalLocks(snap);
      syncRebuildConfirmButtonState();
    }
    const otherDisks = Number(snap.otherAimDisksCount || 0);
    if ($('chk-uninstall-driver')) {
      $('chk-uninstall-driver').disabled = maintenanceDisabled || otherDisks > 0 || (!isAdopted && !elevReady);
    }

    $('btn-settings-reset').disabled = !hasDirty || isSettingsLocked;
    const applyBtn = $('btn-settings-apply');
    const applyLbl = $('btn-apply-label') || applyBtn;
    const applyShield = $('btn-apply-shield');
    const isProbingMigration = Boolean(ui.migrationProbeBusy);
    const requiresElevation = geometryDirty || driveDirty || labelDirty || securityDirty || subfolderDirty;
    applyBtn.disabled = !hasDirty || isSettingsLocked || (requiresElevation && !elevReady);
    applyBtn.classList.remove('warn', 'primary');
    if (geometryDirty) {
      applyLbl.textContent = isProbingMigration ? 'Checking…' : isApplyingSettings ? 'Rebuilding…' : 'Apply & Rebuild…';
      applyBtn.classList.add('warn');
      if (applyShield) applyShield.classList.remove('hidden');
    } else if (driveDirty || labelDirty || securityDirty || subfolderDirty) {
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

  function populateSettingsFromSnapshot(snap, forceReset = false) {
    const cfg = snap.config;
    const isAdopted = cfg.ownershipMode === 'adopted';
    const defenderAvail = Boolean(snap.prerequisites?.defenderAvailable);

    const driveSelect = $('set-drive');
    const letters = new Set(snap.freeDriveLetters || []);
    if (cfg.volume.driveLetter) letters.add(cfg.volume.driveLetter);
    const sortedLetters = [...letters].sort();
    driveSelect.innerHTML = '';
    for (const ltr of sortedLetters) {
      const opt = doc.createElement('option');
      opt.value = ltr;
      opt.textContent = `${ltr}:`;
      driveSelect.appendChild(opt);
    }

    const blockSelect = $('set-block');
    const blockExps = new Set([16, 17, 20]);
    const activeExp = Number(cfg.volume.blockSizeExp);
    if (Number.isInteger(activeExp) && activeExp >= 12 && activeExp <= 30) {
      blockExps.add(activeExp);
    }
    const sortedExps = [...blockExps].sort((a, b) => a - b);
    blockSelect.innerHTML = '';
    for (const exp of sortedExps) {
      const opt = doc.createElement('option');
      opt.value = String(exp);
      opt.textContent = formatBlockSizeOptionLabel(exp);
      blockSelect.appendChild(opt);
    }

    for (const spec of SETTINGS_FIELDS) {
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
    const aclDrift = snap?.aclDrift;
    const aclWarnEl = $('acl-drift-warn');
    const aclWarnTextEl = $('acl-drift-warn-text');
    if (aclWarnEl) {
      if (aclDrift?.drifted) {
        const dl = aclDrift.driveLetter || cfg?.volume?.driveLetter || '?';
        const issueSummary =
          Array.isArray(aclDrift.issues) && aclDrift.issues.length > 0
            ? ` (${aclDrift.issues[0]}${aclDrift.issues.length > 1 ? `; +${aclDrift.issues.length - 1} more` : ''})`
            : '';
        const warnText = `RAMDisk permissions or boot auto-initialization drift detected on ${dl}:\\${issueSummary}.`;
        if (aclWarnTextEl) aclWarnTextEl.textContent = warnText;
        aclWarnEl.classList.remove('hidden');
      } else {
        if (aclWarnTextEl) aclWarnTextEl.textContent = '';
        aclWarnEl.classList.add('hidden');
      }
    }
    $('set-defender-wrap').classList.toggle('hidden', !defenderAvail);
    $('set-defender-absent').classList.toggle('hidden', defenderAvail);
    if (!defenderAvail) {
      $('set-defender-absent').textContent = 'Windows Defender (WinDefend / Add-MpPreference) is not installed on this host.';
    }

    const depsBtn = $('btn-clear-pooled-deps');
    const hasLocks = (snap.scan?.builds || []).some((b) => b.locked);
    depsBtn.disabled = (snap.scan?.pioLibdepsBytes || 0) === 0 || hasLocks;

    const aimPrereq = snap.prerequisites?.aimToolkit || {};
    const updateRow = $('settings-aim-update-row');
    const updateUnpinnedWrap = $('set-update-unpinned-wrap');
    const updateUnpinnedChk = $('set-update-confirm-unpinned');
    const updateUnpinnedCallout = $('set-update-unpinned-callout');
    if (aimPrereq.installed && aimPrereq.updateAvailable) {
      updateRow.classList.remove('hidden');
      const pinnedVer = aimPrereq.pinnedVersion || '';
      const targetVer = aimPrereq.updateTargetVersion || (aimPrereq.updateTargetPinned ? pinnedVer : '') || '';
      if (aimPrereq.updateTargetPinned) {
        const displayTarget = targetVer || pinnedVer;
        $('settings-aim-update-note').textContent = displayTarget
          ? `Update available: ${aimPrereq.installedVersion} \u2192 ${displayTarget} (verified, reboot may be required).`
          : `Update available from ${aimPrereq.installedVersion} (verified, reboot may be required).`;
        updateUnpinnedWrap?.classList.add('hidden');
        if (updateUnpinnedChk) updateUnpinnedChk.checked = false;
      } else {
        $('settings-aim-update-note').textContent = targetVer
          ? `Installed ${aimPrereq.installedVersion} \u2192 Latest ${targetVer} (reboot may be required).`
          : `Installed ${aimPrereq.installedVersion} \u2192 Latest release (reboot may be required).`;
        if (updateUnpinnedCallout) {
          if (targetVer && pinnedVer) {
            updateUnpinnedCallout.textContent = `v${targetVer} is newer than our verified v${pinnedVer} release. Official driver signatures are still checked before install.`;
          } else if (targetVer) {
            updateUnpinnedCallout.textContent = `v${targetVer} is not in our verified catalog. Official driver signatures are still checked before install.`;
          } else if (pinnedVer) {
            updateUnpinnedCallout.textContent = `Latest release is newer than our verified v${pinnedVer} release. Official driver signatures are still checked before install.`;
          } else {
            updateUnpinnedCallout.textContent = 'Latest release is not in our verified catalog. Official driver signatures are still checked before install.';
          }
        }
        updateUnpinnedWrap?.classList.remove('hidden');
      }
    } else {
      updateRow.classList.add('hidden');
      updateUnpinnedWrap?.classList.add('hidden');
      if (updateUnpinnedChk) updateUnpinnedChk.checked = false;
    }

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

  function collectSettingsPayload() {
    let vmWarmupMinMB = parseOptionalIntInput($('set-warmup-min').value);
    const vmWarmupTargetMB = parseOptionalIntInput($('set-warmup-target').value);
    if (
      Number.isInteger(vmWarmupMinMB) &&
      Number.isInteger(vmWarmupTargetMB) &&
      vmWarmupMinMB >= 256 &&
      vmWarmupTargetMB >= 256 &&
      vmWarmupMinMB > vmWarmupTargetMB
    ) {
      vmWarmupMinMB = vmWarmupTargetMB;
      $('set-warmup-min').value = String(vmWarmupTargetMB);
    }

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
        vmWarmupMinMB,
        vmWarmupTargetMB,
        lowSpaceWarnPct: parseOptionalIntInput($('set-low-space').value),
        generateManualReadme: $('set-manual-readme').checked,
      },
    };
  }

  return {
    clearSettingsDirtyState,
    syncSettingsGroupStates,
    recomputeSettingsDirtyUi,
    populateSettingsFromSnapshot,
    collectSettingsPayload,
  };
}
