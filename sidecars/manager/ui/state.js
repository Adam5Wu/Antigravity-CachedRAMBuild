import { TwoClickArmController } from '/shared/ui/twoClickArm.js';

/*
 * Cached RAM Build Side Pane — Shared State, API Helpers & Formatters.
 * ES module; shares symbols on globalThis.__crbUi.
 */
(() => {
  'use strict';

  const G = (globalThis.__crbUi = globalThis.__crbUi || {});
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

  const SETTINGS_FIELDS = [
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

  function restoreConfirmButtonVisual(btn, origLabel) {
    if (!btn) return;
    btn.classList.remove('armed');
    const lbl = btn.querySelector('.clear-audit-label');
    if (lbl && origLabel) {
      lbl.textContent = origLabel;
    }
  }

  const confirmArm = new TwoClickArmController({
    ttlMs: CONFIRM_TIMEOUT_MS,
    guardMs: CONFIRM_GUARD_MS,
    onArm(slotKey, ctx) {
      const p = ctx?.payload || {};
      const btn = p.btn;
      if (!btn) return;
      const lbl = btn.querySelector('.clear-audit-label');
      if (lbl) {
        if (lbl.dataset && !lbl.dataset.idleLabel) lbl.dataset.idleLabel = p.origLabel;
        lbl.textContent = 'Confirm';
      }
      btn.classList.remove('armed');
      void btn.offsetWidth;
      btn.classList.add('armed');
      ui.armedConfirm = {
        el: btn,
        role: p.role,
        key: p.key,
        slotKey,
        origLabel: p.origLabel,
        armedAt: ctx.armedAt,
      };
    },
    onExpire(_slotKey, ctx) {
      const p = ctx?.payload || {};
      restoreConfirmButtonVisual(p.btn, p.origLabel);
      if (ui.armedConfirm?.slotKey === _slotKey) {
        ui.armedConfirm = null;
      }
    },
    onCancel(_slotKey, ctx) {
      const p = ctx?.payload || {};
      restoreConfirmButtonVisual(p.btn, p.origLabel);
      if (ui.armedConfirm?.slotKey === _slotKey) {
        ui.armedConfirm = null;
      }
    },
    onConfirm(_slotKey, ctx) {
      const p = ctx?.payload || {};
      restoreConfirmButtonVisual(p.btn, p.origLabel);
      if (ui.armedConfirm?.slotKey === _slotKey) {
        ui.armedConfirm = null;
      }
      p.onConfirmed?.();
    },
  });

  function disarmConfirm() {
    if (!ui.armedConfirm) return;
    const slotKey = ui.armedConfirm.slotKey;
    if (slotKey) {
      confirmArm.cancel(slotKey, 'disarm');
    }
    if (ui.armedConfirm) {
      restoreConfirmButtonVisual(ui.armedConfirm.el, ui.armedConfirm.origLabel);
      ui.armedConfirm = null;
    }
  }

  function handleTwoClickConfirm(btn, role, key, onConfirmed) {
    if (!btn || btn.disabled || ui.actionBusy) return;
    const slotKey = `${role}\0${key}`;
    if (ui.armedConfirm && ui.armedConfirm.slotKey !== slotKey) {
      disarmConfirm();
    }
    const lbl = btn.querySelector('.clear-audit-label');
    const origLabel =
      ui.armedConfirm && ui.armedConfirm.slotKey === slotKey
        ? ui.armedConfirm.origLabel
        : lbl
          ? lbl.textContent
          : btn.textContent;
    confirmArm.trigger(slotKey, {
      payload: { btn, role, key, origLabel, onConfirmed },
    });
  }

  Object.assign(G, {
    $,
    CONFIRM_GUARD_MS,
    CONFIRM_TIMEOUT_MS,
    DOCK_JOB_AUTOCLOSE_MS,
    COMPACT_SUCCESS_AUTOCLOSE_MS,
    DELAYED_PROGRESS_MS,
    ELEV_INSTALL_URL,
    ELEV_RUNNER_URL,
    ui,
    SETTINGS_FIELDS,
    SETTINGS_INPUTS: SETTINGS_FIELDS,
    getByPath,
    parseOptionalIntInput,
    readInputValue,
    writeInputValue,
    syncThemeScheme,
    apiFetch,
    apiPostJson,
    formatBytesMB,
    formatBlockSizeOptionLabel,
    formatBlockSizeShort,
    disarmConfirm,
    handleTwoClickConfirm,
  });
})();
