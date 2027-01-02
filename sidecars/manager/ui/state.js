import { apiFetch as sharedApiFetch, apiPostJson as sharedApiPostJson } from '../../../shared/ui/sidecarClient.js';
import { syncThemeScheme as sharedSyncThemeScheme } from '../../../shared/ui/themeSync.js';
import { createTwoClickButtonManager as sharedCreateTwoClickButtonManager } from '../../../shared/ui/twoClickArm.js';

/*
 * Cached RAM Build Side Pane — Shared State, API Helpers & Formatters.
 */

const CONFIRM_GUARD_MS = 250;
const CONFIRM_TIMEOUT_MS = 1500;
export const DOCK_JOB_AUTOCLOSE_MS = 5000;
export const COMPACT_SUCCESS_AUTOCLOSE_MS = 3600;
export const DELAYED_PROGRESS_MS = 200;
export const ELEV_INSTALL_URL = 'https://github.com/Adam5Wu/Antigravity-ElevatedExecution#quick-start--install';

const SETTINGS_FIELD_DEFS = [
  { path: 'volume.driveLetter', id: 'set-drive', type: 'string' },
  { path: 'volume.sizeGB', id: 'set-size', type: 'int' },
  { path: 'volume.blockSizeExp', id: 'set-block', type: 'int' },
  { path: 'volume.label', id: 'set-label', type: 'string' },
  { path: 'volume.dynamic', id: 'set-dynamic', type: 'bool' },
  { path: 'volume.defenderExclusion', id: 'set-defender', type: 'bool' },
  { path: 'build.rootSubfolder', id: 'set-subfolder', type: 'string' },
  { path: 'build.ccacheEnabled', id: 'set-ccache-enabled', type: 'bool' },
  { path: 'build.ccacheMaxSizeMB', id: 'set-ccache-max', type: 'int' },
  { path: 'build.ccachePath', id: 'set-ccache-path', type: 'string' },
  { path: 'build.vmWarmupEnabled', id: 'set-warmup-enabled', type: 'bool' },
  { path: 'build.vmWarmupMinMB', id: 'set-warmup-min', type: 'int' },
  { path: 'build.vmWarmupTargetMB', id: 'set-warmup-target', type: 'int' },
  { path: 'build.lowSpaceWarnPct', id: 'set-low-space', type: 'int' },
];

export function getByPath(obj, dotPath) {
  const [a, b] = dotPath.split('.');
  return obj?.[a]?.[b];
}

export function parseOptionalIntInput(raw) {
  const s = String(raw ?? '').trim();
  return s === '' ? '' : Number(s);
}

export function readInputValue(spec) {
  const el = spec.el();
  if (!el) return null;
  if (spec.type === 'bool') return Boolean(el.checked);
  if (spec.type === 'int') return parseOptionalIntInput(el.value);
  return String(el.value ?? '');
}

export function writeInputValue(spec, val) {
  const el = spec.el();
  if (!el) return;
  if (spec.type === 'bool') el.checked = Boolean(val);
  else el.value = val == null ? '' : String(val);
}

export function formatBytesMB(bytes) {
  const num = Number(bytes || 0);
  if (num >= 1024 * 1024 * 1024) {
    return `${(num / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }
  return `${(num / (1024 * 1024)).toFixed(1)} MB`;
}

export function formatBlockSizeOptionLabel(exp) {
  const bytes = 2 ** exp;
  if (bytes >= 1024 * 1024) return `${bytes / (1024 * 1024)} MiB [${exp}]`;
  if (bytes >= 1024) return `${bytes / 1024} KB [${exp}]`;
  return `${bytes} B [${exp}]`;
}

export function formatBlockSizeShort(exp) {
  const n = Number(exp);
  if (!Number.isInteger(n) || n < 12 || n > 30) return String(exp ?? '?');
  const bytes = 2 ** n;
  if (bytes >= 1024 * 1024) return `${bytes / (1024 * 1024)} MiB`;
  if (bytes >= 1024) return `${bytes / 1024} KB`;
  return `${bytes} B`;
}

export function createStateContext(env = globalThis, { createTwoClickButtonManager = sharedCreateTwoClickButtonManager } = {}) {
  const doc = env?.document;
  const $ = (id) => doc?.getElementById(id) ?? null;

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
    armedConfirm: null,
    rebuildConfirmOpen: false,
    rebuildModal: null,
    aimTrustModal: null,
    activeOp: null,
    jobProgress: null,
    jobPopoverHovered: false,
    jobPopoverFocused: false,
    lastRenderedJobLogText: null,
    lastSeenServerError: null,
    initialized: false,
    initialScanFailed: false,
    initialScanError: null,
    initialScanRetryBusy: false,
  };

  const SETTINGS_FIELDS = SETTINGS_FIELD_DEFS.map(({ path, id, type }) => ({
    path,
    el: () => $(id),
    type,
  }));

  const confirmManager = createTwoClickButtonManager({
    ttlMs: CONFIRM_TIMEOUT_MS,
    guardMs: CONFIRM_GUARD_MS,
    exclusive: true,
    now: typeof env?.now === 'function' ? env.now : () => (env?.Date ?? Date).now(),
    isBusy: () => ui.actionBusy,
    onArm(slotKey, ctx) {
      const p = ctx?.payload || {};
      ui.armedConfirm = {
        el: p.btn,
        role: p.role,
        key: p.key,
        slotKey,
        armedAt: ctx.armedAt,
      };
    },
    onExpire(slotKey) {
      if (ui.armedConfirm?.slotKey === slotKey) {
        ui.armedConfirm = null;
      }
    },
    onCancel(slotKey) {
      if (ui.armedConfirm?.slotKey === slotKey) {
        ui.armedConfirm = null;
      }
    },
    onConfirm(slotKey) {
      if (ui.armedConfirm?.slotKey === slotKey) {
        ui.armedConfirm = null;
      }
    },
  });

  function disarmConfirm() {
    if (!ui.armedConfirm) return;
    const slotKey = ui.armedConfirm.slotKey;
    ui.armedConfirm = null;
    if (slotKey) {
      confirmManager.disarm(slotKey, 'disarm');
    } else {
      confirmManager.disarmAll('disarm');
    }
  }

  function handleTwoClickConfirm(btn, role, key, onConfirmed) {
    if (!btn || btn.disabled || ui.actionBusy) return;
    const slotKey = `${role}\0${key}`;
    confirmManager.triggerButton(btn, slotKey, {
      armedLabel: 'Confirm',
      payload: { btn, role, key },
      onConfirm: () => {
        onConfirmed?.();
      },
    });
  }

  const now = typeof env?.now === 'function' ? env.now : () => (env?.Date ?? Date).now();
  const win = env?.window || env;

  return {
    doc,
    $,
    ui,
    env,
    win,
    now,
    SETTINGS_FIELDS,
    syncThemeScheme: () => sharedSyncThemeScheme(env),
    apiFetch: (path, options = {}) => sharedApiFetch(path, options, env),
    apiPostJson: (path, payload = {}, signal = undefined) => sharedApiPostJson(path, payload, signal, env),
    disarmConfirm,
    handleTwoClickConfirm,
    destroy: () => confirmManager.destroy(),
  };
}
