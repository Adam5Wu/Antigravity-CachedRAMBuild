import { DOCK_JOB_AUTOCLOSE_MS, formatBytesMB, formatBlockSizeShort } from './state.js';

/*
 * Cached RAM Build Side Pane — Trust Resolution & Rebuild/Migration Modals.
 */

function formatTrustSummaryText(trust) {
  if (trust?.status === 'unrecorded') {
    return `AIM Toolkit v${trust.installedVersion || '?'} is not trusted yet. Confirming will save checksums for your installed files.`;
  }
  return `Installed AIM Toolkit files changed (${trust?.recordedVersion || '?'} \u2192 ${trust?.installedVersion || '?'}). Confirming will update the saved checksums.`;
}

export function hasActiveVolumeLock(scan) {
  return Boolean(
    (scan?.builds || []).some((b) => b.locked) ||
    (scan?.plugins || []).some((p) => p.locked) ||
    (scan?.testLocks?.length > 0) ||
    Boolean(scan?.hasUnresolvedTestLocks)
  );
}

function formatStagingDriveLabel(onDisk, fallback = 'local disk') {
  const raw = String(onDisk?.stagingDrive || onDisk?.stagingBase || fallback).trim();
  if (!raw) return fallback;
  return raw.replace(/^([A-Za-z]:)[\\/]+$/, '$1');
}

export function createModalsController(state, dock) {
  const { doc, $, ui, apiPostJson, disarmConfirm } = state;
  const {
    isOperationLocked,
    syncViewLockUi,
    clearJobProgressTimer,
    clearJobProgress,
    renderJobProgressState,
    resumeJobProgressFromConfirmation,
    completeJobProgress,
    failJobProgress,
  } = dock;

  const callbacks = {
    collectSettingsPayload: null,
  };

  function bindCallbacks(next = {}) {
    Object.assign(callbacks, next);
  }

  function renderTrustDiffList(containerEl, trust) {
    if (!containerEl) return;
    containerEl.innerHTML = '';
    const changes = Array.isArray(trust?.changedFiles) ? trust.changedFiles : [];
    if (changes.length === 0) {
      const row = doc.createElement('div');
      row.className = 'trust-diff-row';
      const nameEl = doc.createElement('span');
      nameEl.className = 'trust-diff-name';
      const shortDigest = trust?.manifestSha256 ? String(trust.manifestSha256).slice(0, 12) : 'unknown';
      nameEl.textContent = `Checksum ${shortDigest}\u2026`;
      const kindEl = doc.createElement('span');
      kindEl.className = `trust-diff-kind ${trust?.status === 'drifted' ? 'modified' : 'added'}`;
      kindEl.textContent = trust?.status || 'unrecorded';
      row.append(nameEl, kindEl);
      containerEl.appendChild(row);
      return;
    }
    for (const ch of changes) {
      const row = doc.createElement('div');
      row.className = 'trust-diff-row';
      const nameEl = doc.createElement('span');
      nameEl.className = 'trust-diff-name';
      nameEl.textContent = ch.name;
      const kindEl = doc.createElement('span');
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
    const isCleanReinstall = String(selected?.id || '').startsWith('clean_reinstall');
    const disksWrap = $('aim-trust-disks-warning');
    if (disksWrap) {
      if (isDestructive) {
        const disks = Array.isArray(plan.affectedDisks) ? plan.affectedDisks : [];
        disksWrap.innerHTML = '';
        disksWrap.className = 'callout warn';
        if (disks.length === 0) {
          disksWrap.textContent = 'No active RAMDisks will be affected.';
        } else {
          const titleLine = doc.createElement('div');
          titleLine.textContent = `RAMDisks that will be wiped (${disks.length}):`;
          disksWrap.appendChild(titleLine);
          for (const d of disks) {
            const line = doc.createElement('div');
            line.className = 'trust-disk-item';
            line.textContent = `\u2022 ${d.impactSummary || `${d.driveLetter}:\\ (${d.sizeGB} GB): all files will be lost.`}`;
            disksWrap.appendChild(line);
          }
          if (isCleanReinstall) {
            const warnLine = doc.createElement('div');
            warnLine.className = 'trust-disk-item';
            warnLine.textContent =
              'Data migration is not offered for AIM Toolkit driver clean re-installs. If a Windows reboot is required to complete the driver change, RAMDisk contents will not survive the reboot.';
            disksWrap.appendChild(warnLine);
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
    const elevReady = Boolean(ui.snapshot?.prerequisites?.elevatedExec?.ready);
    if (btn) {
      const variant = selected?.buttonVariant || 'warn';
      btn.className = `btn ${variant} agy-confirm-btn`;
      if (variant === 'danger') {
        btn.removeAttribute('data-arm-tone');
      } else {
        btn.setAttribute('data-arm-tone', 'warning');
      }
      btn.disabled = isOperationLocked() || !elevReady;
    }
  }

  function syncRebuildConfirmButtonState() {
    const btn = $('btn-confirm-rebuild');
    if (!btn) return;
    const blockerEl = $('rebuild-lock-blocker');
    const hasLockBlocker = Boolean(blockerEl && !blockerEl.classList.contains('hidden'));
    const elevReady = Boolean(ui.snapshot?.prerequisites?.elevatedExec?.ready);
    const needsElev = ui.rebuildModal?.mode === 'rebuild' || ui.rebuildModal?.mode === 'update-aim';
    btn.disabled = isOperationLocked() || hasLockBlocker || (needsElev && !elevReady);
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
      const opts = Array.isArray(plan.options) ? plan.options : [];
      for (const opt of opts) {
        const card = doc.createElement('label');
        card.className = `trust-option-card${opt.discouraged ? ' is-discouraged' : ''}${opt.id === defaultOpt ? ' is-selected' : ''}`;
        const radio = doc.createElement('input');
        radio.type = 'radio';
        radio.name = 'aim-trust-option';
        radio.value = opt.id;
        radio.checked = opt.id === defaultOpt;
        radio.addEventListener('change', () => {
          if (!ui.aimTrustModal) return;
          ui.aimTrustModal.selectedOptionId = opt.id;
          syncAimTrustModalSelection();
        });
        const body = doc.createElement('div');
        body.className = 'trust-option-body';
        const header = doc.createElement('div');
        header.className = 'trust-option-header';
        header.textContent = opt.label || opt.id;
        body.appendChild(header);
        if (opt.description) {
          const desc = doc.createElement('div');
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
      resumeJobProgressFromConfirmation(resumeLine);
    }
    syncViewLockUi();
  }

  function setRebuildConfirmOpen(open, { cancelAwaiting = true, sync = true } = {}) {
    const wasOpen = Boolean(ui.rebuildConfirmOpen);
    const nextOpen = Boolean(open);
    ui.rebuildConfirmOpen = nextOpen;
    if (!nextOpen) {
      ui.rebuildModal = null;
      $('rebuild-modal')?.classList.add('hidden');
      if (wasOpen && cancelAwaiting && ui.jobProgress?.status === 'awaiting' && !ui.aimTrustModal) {
        completeJobProgress({
          outcome: 'cancelled',
          completionLine: 'Operation cancelled.',
        });
      }
    }
    if (sync) {
      syncViewLockUi();
    }
  }

  function refreshRebuildModalLocks(snap = ui.snapshot) {
    const blockerEl = $('rebuild-lock-blocker');
    if (!blockerEl) return;
    const scan = snap?.scan || {};
    const lockedBuild = (scan.builds || []).find((b) => b.locked);
    const lockedPlugin = (scan.plugins || []).find((p) => p.locked);
    const lockedTest = (scan.testLocks || [])[0] || null;
    const hasUnresolved = Boolean(scan.hasUnresolvedTestLocks);
    if (lockedBuild || lockedPlugin || lockedTest || hasUnresolved) {
      let msg;
      if (lockedPlugin) {
        msg = `Blocked: plugin '${lockedPlugin.pluginName}' holds an active lock (PID ${lockedPlugin.locks?.[0]?.pid || ''}).`;
      } else if (lockedBuild) {
        msg = `Blocked: build '${lockedBuild.projectKey}' holds an active lock (PID ${lockedBuild.locks?.[0]?.pid || ''}).`;
      } else if (lockedTest) {
        if (lockedTest.pinned) {
          msg = `Blocked: pinned test run '${lockedTest.project || lockedTest.runDir || 'test'}' is holding a lock (unpin or delete first).`;
        } else {
          msg = `Blocked: test run '${lockedTest.project || 'test'}' holds an active lock (PID ${lockedTest.pid || ''}).`;
        }
      } else {
        msg = 'Blocked: unresolved test lock file(s) exist in tests\\.locks.';
      }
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
    parts.forEach((item, idx) => {
      if (idx > 0) {
        const sep = doc.createElement('span');
        sep.className = 'rebuild-diff-sep';
        sep.textContent = '\u00b7';
        diffEl.appendChild(sep);
      }
      const span = doc.createElement('span');
      span.className = item.changed ? 'rebuild-diff-changed' : 'rebuild-diff-item';
      span.textContent = item.text;
      diffEl.appendChild(span);
    });
  }

  function renderUpdateAimDiff(installedVersion, targetVersion, isPinnedTarget) {
    const diffEl = $('rebuild-diff-list');
    if (!diffEl) return;
    diffEl.innerHTML = '';
    const span = doc.createElement('span');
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

  function configurePreserveCheckboxForPlan(plan, { allowInRam = false, defaultCheckedIfInRam = false, resetChecked = true } = {}) {
    const wrap = $('rebuild-preserve-data-wrap');
    const chk = $('rebuild-preserve-data');
    const lbl = $('rebuild-preserve-data-label');
    const note = $('rebuild-preserve-data-note');
    const modeWrap = $('rebuild-migration-mode-wrap');
    const inRamRadio = $('rebuild-mode-inram');
    const onDiskRadio = $('rebuild-mode-ondisk');
    const inRamLbl = $('rebuild-mode-inram-label');
    const onDiskLbl = $('rebuild-mode-ondisk-label');
    if (!wrap || !chk) return;

    if (!plan) {
      wrap.classList.add('hidden');
      modeWrap?.classList.add('hidden');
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
      modeWrap?.classList.add('hidden');
      if (resetChecked) chk.checked = false;
      chk.disabled = true;
      if (lbl) lbl.textContent = 'Preserve RAMDisk contents during migration';
      if (note) {
        note.textContent = 'No user data on volume (0 user files outside temp) — staging is unnecessary.';
        note.classList.remove('hidden');
      }
      return;
    }

    const inRamOk = Boolean(allowInRam && plan.inRamEligible);
    const onDisk = plan.onDisk || {};
    const onDiskOk = Boolean(onDisk.eligible);

    if (inRamOk && onDiskOk) {
      if (resetChecked) {
        chk.checked = Boolean(defaultCheckedIfInRam);
        if (ui.rebuildModal) ui.rebuildModal.selectedMigrationMode = 'in-ram';
      }
      chk.disabled = false;
      if (lbl) lbl.textContent = 'Preserve RAMDisk contents during migration';

      const selectedMode = ui.rebuildModal?.selectedMigrationMode === 'on-disk' ? 'on-disk' : 'in-ram';
      if (ui.rebuildModal && !ui.rebuildModal.selectedMigrationMode) {
        ui.rebuildModal.selectedMigrationMode = selectedMode;
      }
      if (inRamRadio) inRamRadio.checked = selectedMode === 'in-ram';
      if (onDiskRadio) onDiskRadio.checked = selectedMode === 'on-disk';

      const driveText = formatStagingDriveLabel(onDisk);
      const estMb = onDisk.estimatedWriteMB ?? plan.estimatedWriteMB ?? 0;
      if (inRamLbl) {
        inRamLbl.textContent = `In-RAM: Temp Dynamic RAMDisk ${plan.tempRamDriveLetter || '?'}:\\ (Recommended)`;
      }
      if (onDiskLbl) {
        onDiskLbl.textContent = `On-Disk Staging: ${driveText} (~${estMb} MB)`;
      }
      modeWrap?.classList.toggle('hidden', !chk.checked);

      if (note) {
        if (selectedMode === 'on-disk') {
          note.textContent = `Temporarily writes ~${estMb} MB to ${driveText} while the volume is rebuilt.`;
        } else {
          note.textContent = `Stages ${formatBytesMB(plan.userDataBytes)} in RAM via ${plan.tempRamDriveLetter || '?'}:\\ (zero disk wear)${plan.needsVmWarmup ? ' · warms up Hyper-V dynamic memory first' : ''}.`;
        }
        note.classList.remove('hidden');
      }
      return;
    }

    modeWrap?.classList.add('hidden');

    if (inRamOk) {
      if (resetChecked) {
        chk.checked = Boolean(defaultCheckedIfInRam);
        if (ui.rebuildModal) ui.rebuildModal.selectedMigrationMode = 'in-ram';
      }
      chk.disabled = false;
      if (lbl) lbl.textContent = `Preserve RAMDisk data in memory (Temp Dynamic RAMDisk ${plan.tempRamDriveLetter || '?'}:\\)`;
      if (note) {
        note.textContent = `Stages ${formatBytesMB(plan.userDataBytes)} in RAM via ${plan.tempRamDriveLetter || '?'}:\\ (zero disk wear)${plan.needsVmWarmup ? ' · warms up Hyper-V dynamic memory first' : ''}.`;
        note.classList.remove('hidden');
      }
      return;
    }

    if (onDiskOk) {
      if (resetChecked) {
        chk.checked = false;
        if (ui.rebuildModal) ui.rebuildModal.selectedMigrationMode = 'on-disk';
      }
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
      if (plan.fitsInNewSize === false) {
        note.textContent =
          plan.inRamReason ||
          onDisk.reason ||
          'Target volume does not meet size or free-headroom requirements.';
      } else {
        const reasons = [];
        if (allowInRam && plan.inRamReason) reasons.push(`In-RAM: ${plan.inRamReason}`);
        if (onDisk.reason) reasons.push(`On-Disk: ${onDisk.reason}`);
        note.textContent = reasons.join(' · ') || 'No staging location has sufficient free space.';
      }
      note.classList.remove('hidden');
    }
  }

  function syncRebuildModalUi({ initDefaults = false } = {}) {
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
      $('rebuild-migration-mode-wrap')?.classList.add('hidden');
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
            ? `All other AIM virtual disks (${otherLetters}) will be dismounted and their data lost so the upgrade can attempt to complete without a reboot (best-effort).${modal.rebootPending ? ' Windows already has a pending AIM driver reboot, so a reboot will still be required.' : ''}`
            : `Other AIM virtual disks (${otherLetters}) detected. Leaving this unchecked keeps them mounted and guarantees a reboot is required.`;
        }
      } else {
        otherWrap?.classList.add('hidden');
        if (otherChk) otherChk.checked = false;
        if (otherNote) otherNote.classList.add('hidden');
      }

      const dismountOther = Boolean(hasOther && otherChk?.checked);
      const willDismountManaged = !hasOther || dismountOther;
      const rebootGuaranteed = Boolean(modal.rebootPending || (hasOther && !dismountOther));
      const rebootReasons = [];
      if (modal.rebootPending) rebootReasons.push('Windows already has a pending AIM driver reboot');
      if (hasOther && !dismountOther) rebootReasons.push(`other AIM virtual disks (${otherLetters}) remain mounted`);

      if (!willDismountManaged) {
        if (forceWrap) forceWrap.classList.add('hidden');
        if (forceChk) forceChk.checked = false;
        if (preserveWrap) preserveWrap.classList.remove('hidden');
        if (preserveChk) {
          preserveChk.checked = false;
          preserveChk.disabled = true;
        }
        if (preserveLbl) preserveLbl.textContent = 'Preserve RAMDisk data (not offered for driver upgrades)';
        if (preserveNote) {
          preserveNote.textContent = 'Data migration is not offered across AIM Toolkit driver upgrades.';
          preserveNote.classList.remove('hidden');
        }
        modalEl?.classList.remove('danger-card');
        modalEl?.classList.add('is-safe-migration');
        if (titleEl) titleEl.textContent = 'Update AIM Toolkit';
        if (impactEl) {
          impactEl.className = 'callout warn';
          impactEl.textContent = `Runs AIM Toolkit upgrade in-place while keeping ${driveLabel} and ${otherLetters} mounted. A Windows reboot will be required to activate the updated driver (${rebootReasons.join('; ')}). RAMDisk contents on ${driveLabel} will not survive the reboot.`;
        }
        setRebuildConfirmButtonAppearance('warn', 'Update In-Place (Reboot Required)');
      } else {
        if (forceWrap) forceWrap.classList.remove('hidden');
        if (plan && !plan.hasUserData) {
          configurePreserveCheckboxForPlan(plan, {
            allowInRam: false,
            defaultCheckedIfInRam: false,
            resetChecked: true,
          });
          modalEl?.classList.remove('danger-card');
          modalEl?.classList.add('is-safe-migration');
          if (titleEl) titleEl.textContent = 'Update AIM Toolkit';
          if (impactEl) {
            if (rebootGuaranteed) {
              impactEl.className = 'callout warn';
              impactEl.textContent = `Dismounts ${driveLabel}, upgrades AIM Toolkit, and prepares configuration. A Windows reboot will be required to activate the updated driver (${rebootReasons.join('; ')}). RAMDisk contents will not survive the reboot.`;
            } else {
              impactEl.className = 'callout info';
              impactEl.textContent = `Dismounts ${driveLabel}, upgrades AIM Toolkit, and attempts to remount without a reboot (best-effort). Note: if Windows requires a reboot to complete the driver upgrade, RAMDisk contents will not survive the reboot.`;
            }
          }
          setRebuildConfirmButtonAppearance(
            rebootGuaranteed ? 'warn' : 'primary',
            rebootGuaranteed ? 'Update AIM (Reboot Required)' : 'Update AIM'
          );
        } else {
          if (preserveWrap) preserveWrap.classList.remove('hidden');
          if (preserveChk) {
            preserveChk.checked = false;
            preserveChk.disabled = true;
          }
          if (preserveLbl) preserveLbl.textContent = 'Preserve RAMDisk data (not offered for driver upgrades)';
          if (preserveNote) {
            preserveNote.textContent = 'Data migration is not offered across AIM Toolkit driver upgrades.';
            preserveNote.classList.remove('hidden');
          }
          modalEl?.classList.add('danger-card');
          modalEl?.classList.remove('is-safe-migration');
          if (titleEl) titleEl.textContent = 'Update AIM Toolkit';
          if (impactEl) {
            impactEl.className = 'callout warn';
            const wipeSummary = `Dismounts ${driveLabel} (wiping ${buildCount} build(s) (${formatBytesMB(scan.buildsBytes)}), caches (${formatBytesMB(scan.cachesBytes)}), and plugin data (${formatBytesMB(scan.pluginsBytes)})), upgrades AIM Toolkit, and relinks tracked junctions.`;
            impactEl.textContent = rebootGuaranteed
              ? `${wipeSummary} A Windows reboot will be required to activate the updated driver (${rebootReasons.join('; ')}). RAMDisk contents will not survive the reboot.`
              : `${wipeSummary} Attempts to remount without a reboot (best-effort); if Windows requires a reboot to complete the driver upgrade, RAMDisk contents will not survive the reboot.`;
          }
          setRebuildConfirmButtonAppearance(
            'danger',
            rebootGuaranteed ? 'Update AIM (Reboot Required)' : 'Update AIM'
          );
        }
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
        const bothEligible = Boolean(plan.inRamEligible && plan.onDisk?.eligible);
        const useOnDisk = bothEligible
          ? modal.selectedMigrationMode === 'on-disk'
          : !plan.inRamEligible && Boolean(plan.onDisk?.eligible);
        const stageLoc = !useOnDisk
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

  async function fetchMigrationPlanWithFallback(
    body,
    {
      title,
      message,
      errorTitle = 'Failed to Probe Migration Plan',
      fallbackErrorMessage = 'Unable to evaluate migration options.',
    } = {}
  ) {
    try {
      const plan = await fetchMigrationPlan(body, { title, message });
      return { ok: true, plan };
    } catch (err) {
      failJobProgress({
        title: errorTitle,
        message: err?.message || fallbackErrorMessage,
        persistent: false,
      });
      return { ok: false, plan: null };
    }
  }

  function openRebuildModalForSettings({ migrationPlan = null, fallbackNotice = null } = {}) {
    if (!ui.snapshot) return;
    const cfg = ui.snapshot.config;
    const nextSettings = callbacks.collectSettingsPayload();
    const driveChanged = nextSettings.volume.driveLetter !== cfg.volume.driveLetter;
    const geometryChanged =
      nextSettings.volume.sizeGB !== cfg.volume.sizeGB ||
      nextSettings.volume.blockSizeExp !== cfg.volume.blockSizeExp ||
      Boolean(nextSettings.volume.dynamic) !== Boolean(cfg.volume.dynamic);
    const labelChanged = nextSettings.volume.label !== cfg.volume.label;

    ui.rebuildModal = {
      mode: 'rebuild',
      migrationPlan,
      selectedMigrationMode: 'in-ram',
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
      rebootPending: Boolean(aimPrereq.rebootPending),
      activeDriveLetter: activeDriveUpper,
      otherAimDisks,
      otherCount,
      installedVersion: aimPrereq.installedVersion || cfg.volume?.aimVersion || '?',
      targetVersion: aimPrereq.updateTargetVersion || (isPinnedTarget ? aimPrereq.pinnedVersion : aimPrereq.latestVersion) || '?',
    };
    syncRebuildModalUi({ initDefaults: true });
    setRebuildConfirmOpen(true);
  }

  return {
    bindCallbacks,
    getSelectedTrustOption,
    openAimTrustModal,
    closeAimTrustModal,
    setRebuildConfirmOpen,
    hasActiveVolumeLock,
    refreshRebuildModalLocks,
    syncRebuildConfirmButtonState,
    syncRebuildModalUi,
    fetchMigrationPlanWithFallback,
    openRebuildModalForSettings,
    openRebuildModalForUpdateAim,
  };
}
