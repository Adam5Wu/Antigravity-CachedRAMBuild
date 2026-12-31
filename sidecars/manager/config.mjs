import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  isWindowsReservedName,
  sanitizeCrbUserKey,
  validateRootSubfolder as validateSharedRootSubfolder,
} from '../../shared/js/dataDir.mjs';
import {
  assertSafeAncestorChain,
  deleteDirectorySafe,
  ensureDirSync,
  queryCurrentUserSidSync,
  readJsonSafe,
  runPowerShellJson,
  splitRamRootChain,
  stripBom,
  writeAtomicUtf8,
  writeAtomicUtf8Async,
} from './fsSafe.mjs';

export const PLUGIN_NAME_RE = /^[A-Za-z0-9._-]+$/;
const PROJECT_KEY_SEG_RE = /^[A-Za-z0-9._-]+$/;
export const DRIVE_LETTER_RE = /^[A-Za-z]$/;
const LABEL_RE = /^[A-Za-z0-9 _-]{1,32}$/;
export const USER_SID_RE = /^S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*$/;
const SHA256_HEX_RE = /^[0-9a-fA-F]{64}$/;
export const VALID_AIM_SOURCES = new Set(['pinned', 'latest', 'local']);
export const VALID_MIGRATION_MODES = new Set(['', 'auto', 'in-ram', 'on-disk', 'wipe', 'none']);
export const VALID_AIM_TRUST_RESOLUTIONS = new Set([
  '',
  'trust_current',
  'clean_reinstall_pinned',
  'clean_reinstall_latest',
  'clean_uninstall',
]);
export const VALID_STATES = new Set(['dormant', 'provisioning', 'active', 'unmounted', 'rebuilding', 'reboot_required']);

export function badRequest(message) {
  const err = new Error(message);
  err.httpStatus = 400;
  return err;
}

export function conflictError(message) {
  const err = new Error(message);
  err.httpStatus = 409;
  return err;
}

function createSerialQueue() {
  let tail = Promise.resolve();
  return function enqueue(fn) {
    const next = tail.then(fn, fn);
    tail = next.catch(() => {});
    return next;
  };
}

export function createDefaultConfig() {
  return {
    schemaVersion: 1,
    state: 'dormant',
    ownershipMode: 'managed',
    pendingJob: null,
    pendingPostRebootMount: null,
    volume: {
      driveLetter: null,
      sizeGB: 4,
      dynamic: true,
      blockSizeExp: 17,
      fileSystem: 'NTFS',
      label: 'RAMBUILD',
      defenderExclusion: true,
      aimVersion: null,
    },
    build: {
      rootSubfolder: '',
      ccacheEnabled: true,
      ccacheMaxSizeMB: 2048,
      ccachePath: '',
      vmWarmupEnabled: true,
      vmWarmupMinMB: 512,
      vmWarmupTargetMB: 2048,
      lowSpaceWarnPct: 10,
      extraDefaultBuildDirs: [],
    },
  };
}

function sanitizeBoundedInt(val, min, max, fallback) {
  if (typeof val === 'boolean' || val === null || val === undefined || (typeof val === 'string' && !val.trim())) {
    return fallback;
  }
  const n = Number(val);
  if (!Number.isInteger(n) || n < min || n > max) return fallback;
  return n;
}

function sanitizeOptionalRootSubfolder(rawVal, fallback = '') {
  if (typeof rawVal !== 'string') return fallback;
  try {
    return validateSharedRootSubfolder(rawVal);
  } catch {
    return fallback;
  }
}

function normalizePendingPostRebootMount(raw, def) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const dl =
    typeof raw.driveLetter === 'string' && DRIVE_LETTER_RE.test(raw.driveLetter.trim())
      ? raw.driveLetter.trim().toUpperCase()
      : null;
  if (!dl || dl === 'C') return null;
  const prevDl =
    typeof raw.previousDriveLetter === 'string' && DRIVE_LETTER_RE.test(raw.previousDriveLetter.trim())
      ? raw.previousDriveLetter.trim().toUpperCase()
      : null;
  const previousRootSubfolder = sanitizeOptionalRootSubfolder(raw.previousRootSubfolder, '');
  const hasStoredRootSubfolder = raw.rootSubfolder !== undefined && raw.rootSubfolder !== null;
  const sizeGB = sanitizeBoundedInt(raw.sizeGB, 1, 128, def.volume.sizeGB);
  const blockSizeExp = sanitizeBoundedInt(raw.blockSizeExp, 12, 30, def.volume.blockSizeExp);
  return {
    driveLetter: dl,
    previousDriveLetter: prevDl && prevDl !== 'C' ? prevDl : null,
    previousRootSubfolder,
    ...(hasStoredRootSubfolder
      ? { rootSubfolder: sanitizeOptionalRootSubfolder(raw.rootSubfolder, '') }
      : {}),
    sizeGB,
    dynamic: raw.dynamic !== undefined ? Boolean(raw.dynamic) : def.volume.dynamic,
    blockSizeExp,
    label: typeof raw.label === 'string' && raw.label.trim() ? raw.label.trim() : def.volume.label,
    defenderExclusion:
      raw.defenderExclusion !== undefined ? Boolean(raw.defenderExclusion) : def.volume.defenderExclusion,
    createdAt: typeof raw.createdAt === 'string' && raw.createdAt.trim() ? raw.createdAt.trim() : new Date().toISOString(),
  };
}

export function normalizeConfig(raw) {
  const def = createDefaultConfig();
  if (!raw || typeof raw !== 'object') return def;
  const vol = raw.volume && typeof raw.volume === 'object' ? raw.volume : {};
  const bld = raw.build && typeof raw.build === 'object' ? raw.build : {};
  let pendingJob = null;
  if (raw.pendingJob && typeof raw.pendingJob === 'object') {
    pendingJob = {
      requestId: raw.pendingJob.requestId ?? null,
      action: raw.pendingJob.action ?? null,
      startedAt: raw.pendingJob.startedAt ?? null,
      targetDriveLetter: raw.pendingJob.targetDriveLetter ?? null,
    };
    if (typeof raw.pendingJob.scope === 'string' && raw.pendingJob.scope.trim()) {
      pendingJob.scope = raw.pendingJob.scope.trim();
    }
    if (raw.pendingJob.targetKey != null && String(raw.pendingJob.targetKey).trim()) {
      pendingJob.targetKey = String(raw.pendingJob.targetKey).trim();
    }
  }
  const driveLetter =
    typeof vol.driveLetter === 'string' && DRIVE_LETTER_RE.test(vol.driveLetter.trim())
      ? vol.driveLetter.trim().toUpperCase()
      : null;

  const rawState = typeof raw.state === 'string' ? raw.state.trim() : '';

  const vmWarmupTargetMB = sanitizeBoundedInt(bld.vmWarmupTargetMB, 256, 65536, def.build.vmWarmupTargetMB);
  let vmWarmupMinMB;
  if (bld.vmWarmupMinMB !== undefined) {
    vmWarmupMinMB = sanitizeBoundedInt(bld.vmWarmupMinMB, 256, 65536, def.build.vmWarmupMinMB);
  } else if (bld.vmWarmupTriggerMB !== undefined) {
    const legacyWarmup = sanitizeBoundedInt(bld.vmWarmupTriggerMB, 0, 65536, null);
    vmWarmupMinMB = legacyWarmup !== null ? Math.max(256, legacyWarmup) : def.build.vmWarmupMinMB;
  } else {
    vmWarmupMinMB = def.build.vmWarmupMinMB;
  }
  vmWarmupMinMB = Math.min(vmWarmupMinMB, vmWarmupTargetMB);

  return {
    schemaVersion: 1,
    state: VALID_STATES.has(rawState) ? rawState : def.state,
    ownershipMode:
      raw.ownershipMode === 'adopted' || raw.ownershipMode === 'managed'
        ? raw.ownershipMode
        : def.ownershipMode,
    pendingJob,
    pendingPostRebootMount: normalizePendingPostRebootMount(raw.pendingPostRebootMount, def),
    volume: {
      driveLetter,
      sizeGB: sanitizeBoundedInt(vol.sizeGB, 1, 128, def.volume.sizeGB),
      dynamic: vol.dynamic !== undefined ? Boolean(vol.dynamic) : def.volume.dynamic,
      blockSizeExp: sanitizeBoundedInt(vol.blockSizeExp, 12, 30, def.volume.blockSizeExp),
      fileSystem: typeof vol.fileSystem === 'string' && vol.fileSystem.trim() ? vol.fileSystem.trim() : 'NTFS',
      label: typeof vol.label === 'string' && vol.label.trim() ? vol.label.trim() : def.volume.label,
      defenderExclusion:
        vol.defenderExclusion !== undefined ? Boolean(vol.defenderExclusion) : def.volume.defenderExclusion,
      aimVersion: typeof vol.aimVersion === 'string' && vol.aimVersion.trim() ? vol.aimVersion.trim() : null,
    },
    build: {
      rootSubfolder: sanitizeOptionalRootSubfolder(bld.rootSubfolder, def.build.rootSubfolder),
      ccacheEnabled: bld.ccacheEnabled !== undefined ? Boolean(bld.ccacheEnabled) : def.build.ccacheEnabled,
      ccacheMaxSizeMB: sanitizeBoundedInt(bld.ccacheMaxSizeMB, 1, Number.MAX_SAFE_INTEGER, def.build.ccacheMaxSizeMB),
      ccachePath: typeof bld.ccachePath === 'string' ? bld.ccachePath : def.build.ccachePath,
      vmWarmupEnabled: bld.vmWarmupEnabled !== undefined ? Boolean(bld.vmWarmupEnabled) : def.build.vmWarmupEnabled,
      vmWarmupMinMB,
      vmWarmupTargetMB,
      lowSpaceWarnPct: sanitizeBoundedInt(bld.lowSpaceWarnPct, 5, 20, def.build.lowSpaceWarnPct),
      extraDefaultBuildDirs: Array.isArray(bld.extraDefaultBuildDirs)
        ? bld.extraDefaultBuildDirs.map((d) => String(d).trim()).filter(Boolean)
        : [],
    },
  };
}

function normalizeProjectsStore(raw) {
  const projects = {};
  if (raw && typeof raw === 'object' && raw.projects) {
    if (Array.isArray(raw.projects)) {
      for (const item of raw.projects) {
        if (item && typeof item === 'object' && typeof item.projectKey === 'string' && item.projectKey.trim()) {
          projects[item.projectKey.trim()] = item;
        }
      }
    } else if (typeof raw.projects === 'object') {
      for (const [k, v] of Object.entries(raw.projects)) {
        if (v && typeof v === 'object') {
          projects[k] = { ...v, projectKey: v.projectKey || k };
        }
      }
    }
  }
  return { schemaVersion: 1, projects };
}

export function validateIntRange(rawValue, fallback, { min = 0, max = Number.MAX_SAFE_INTEGER, name = 'value' } = {}) {
  if (rawValue === undefined) return fallback;
  const num =
    typeof rawValue === 'boolean' ||
    rawValue === null ||
    (typeof rawValue === 'string' && !rawValue.trim())
      ? NaN
      : Number(rawValue);
  if (!Number.isInteger(num) || num < min || num > max) {
    if (max === Number.MAX_SAFE_INTEGER) {
      throw badRequest(`${name} must be an integer >= ${min}.`);
    }
    throw badRequest(`${name} must be an integer between ${min} and ${max}.`);
  }
  return num;
}

export function validateBooleanStrict(rawValue, fallback, name = 'value') {
  if (rawValue === undefined) return fallback;
  if (typeof rawValue !== 'boolean') {
    throw badRequest(`${name} must be a boolean.`);
  }
  return rawValue;
}

export function validateAimSource(raw, fallback = 'pinned') {
  if (raw === undefined) return fallback;
  if (typeof raw !== 'string') {
    throw badRequest("aimSource must be 'pinned', 'latest', or 'local'.");
  }
  const s = raw.trim();
  if (!VALID_AIM_SOURCES.has(s)) {
    throw badRequest(`Invalid aimSource '${raw}'. Must be 'pinned', 'latest', or 'local'.`);
  }
  return s;
}

export function validateMigrationMode(raw, fallback = '') {
  if (raw === undefined || raw === null) return fallback;
  if (typeof raw !== 'string') {
    throw badRequest("migrationMode must be a string ('auto', 'in-ram', 'on-disk', 'wipe', or 'none').");
  }
  const s = raw.trim().toLowerCase();
  if (!VALID_MIGRATION_MODES.has(s)) {
    throw badRequest(`Invalid migrationMode '${raw}'.`);
  }
  return s;
}

export function validateTrustRefreshParams(rawPayload = {}) {
  if (rawPayload !== undefined && (rawPayload === null || typeof rawPayload !== 'object' || Array.isArray(rawPayload))) {
    throw badRequest('Invalid trust refresh payload.');
  }
  const refreshTrustedAimHashes = validateBooleanStrict(
    rawPayload?.refreshTrustedAimHashes,
    false,
    'refreshTrustedAimHashes'
  );
  const rawDigest = rawPayload?.expectedInstalledDigest;
  if (rawDigest !== undefined && rawDigest !== null && typeof rawDigest !== 'string') {
    throw badRequest('expectedInstalledDigest must be a 64-character hex SHA-256 string.');
  }
  const trimmedDigest = typeof rawDigest === 'string' ? rawDigest.trim() : '';
  if (refreshTrustedAimHashes) {
    if (!SHA256_HEX_RE.test(trimmedDigest)) {
      throw badRequest('refreshTrustedAimHashes: true requires a valid 64-character hex expectedInstalledDigest.');
    }
    return {
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: trimmedDigest.toUpperCase(),
    };
  }
  if (trimmedDigest !== '') {
    throw badRequest('expectedInstalledDigest cannot be provided when refreshTrustedAimHashes is false.');
  }
  return {
    refreshTrustedAimHashes: false,
    expectedInstalledDigest: '',
  };
}

export function validateTrustResolutionParams(rawPayload = {}) {
  const { refreshTrustedAimHashes, expectedInstalledDigest } = validateTrustRefreshParams(rawPayload);
  const rawRes = rawPayload?.aimTrustResolution;
  if (rawRes !== undefined && rawRes !== null && typeof rawRes !== 'string') {
    throw badRequest('aimTrustResolution must be a string.');
  }
  const aimTrustResolution = typeof rawRes === 'string' ? rawRes.trim() : '';
  if (!VALID_AIM_TRUST_RESOLUTIONS.has(aimTrustResolution)) {
    throw badRequest(`Invalid aimTrustResolution '${aimTrustResolution}'.`);
  }

  const confirmCleanReinstall = validateBooleanStrict(
    rawPayload?.confirmCleanReinstall,
    false,
    'confirmCleanReinstall'
  );
  const forceDismount = validateBooleanStrict(rawPayload?.forceDismount, false, 'forceDismount');
  const allowUnpinnedInstaller = validateBooleanStrict(
    rawPayload?.allowUnpinnedInstaller,
    false,
    'allowUnpinnedInstaller'
  );

  if (refreshTrustedAimHashes && aimTrustResolution && aimTrustResolution !== 'trust_current') {
    throw badRequest(`refreshTrustedAimHashes cannot be combined with aimTrustResolution '${aimTrustResolution}'.`);
  }

  const resolution = aimTrustResolution || (refreshTrustedAimHashes ? 'trust_current' : '');
  if (
    resolution === 'clean_reinstall_pinned' ||
    resolution === 'clean_reinstall_latest' ||
    resolution === 'clean_uninstall'
  ) {
    if (!confirmCleanReinstall) {
      throw badRequest(`aimTrustResolution '${resolution}' requires confirmCleanReinstall: true.`);
    }
    if (resolution === 'clean_reinstall_latest' && !allowUnpinnedInstaller) {
      throw badRequest("aimTrustResolution 'clean_reinstall_latest' requires allowUnpinnedInstaller: true.");
    }
  }

  return {
    resolution,
    refreshTrustedAimHashes,
    expectedInstalledDigest,
    confirmCleanReinstall,
    forceDismount,
    allowUnpinnedInstaller,
  };
}

export function validateDriveLetter(letter) {
  const s = String(letter || '').trim().toUpperCase();
  if (!DRIVE_LETTER_RE.test(s) || s === 'C') {
    throw badRequest(`Invalid RAMDisk drive letter '${letter}'. Must be a single letter other than C.`);
  }
  return s;
}

export function validateLabel(label) {
  if (typeof label !== 'string') {
    throw badRequest('Volume label must be 1-32 characters matching [A-Za-z0-9 _-].');
  }
  const s = label.trim();
  if (!LABEL_RE.test(s)) {
    throw badRequest('Volume label must be 1-32 characters matching [A-Za-z0-9 _-].');
  }
  return s;
}

export function validateRootSubfolder(rootSubfolder) {
  return validateSharedRootSubfolder(rootSubfolder);
}

export function validatePluginName(name) {
  const s = String(name || '').trim();
  if (!s || /^\.+$/.test(s) || !PLUGIN_NAME_RE.test(s)) {
    throw badRequest(`Invalid plugin name '${name}'. Must match ^[A-Za-z0-9._-]+$ and not be '.' or '..'.`);
  }
  return s;
}

export function validateProjectKey(rawKey) {
  const raw = String(rawKey || '').trim();
  if (!raw || raw.startsWith('\\') || raw.startsWith('/') || raw.endsWith('\\') || raw.endsWith('/') || raw.includes(':')) {
    throw badRequest('Invalid projectKey.');
  }
  const normalized = raw.replace(/\//g, '\\');
  const segs = normalized.split('\\');
  if (segs.length !== 2) {
    throw badRequest('Invalid projectKey.');
  }
  for (const seg of segs) {
    if (!seg || /^\.+$/.test(seg) || !PROJECT_KEY_SEG_RE.test(seg)) {
      throw badRequest('Invalid projectKey.');
    }
  }
  return `${segs[0]}\\${segs[1]}`;
}

export function validateCcachePath(rawValue, fallback = '') {
  if (rawValue === undefined) return fallback;
  if (typeof rawValue !== 'string') {
    throw badRequest('ccachePath must be a string.');
  }
  const trimmed = rawValue.trim();
  if (!trimmed) return '';
  if (/[\x00-\x1F&|;<>`"$']/.test(trimmed)) {
    throw badRequest('ccachePath contains unsafe or shell metacharacters.');
  }
  if (!path.win32.isAbsolute(trimmed)) {
    throw badRequest('ccachePath must be an absolute path.');
  }
  const baseName = path.win32.basename(trimmed);
  if (!/^ccache(?:\.exe)?$/i.test(baseName)) {
    throw badRequest('ccachePath must point to a ccache or ccache.exe executable.');
  }
  let st;
  try {
    st = fs.statSync(trimmed);
  } catch {
    throw badRequest(`ccachePath '${trimmed}' does not exist or is not accessible.`);
  }
  if (!st.isFile()) {
    throw badRequest(`ccachePath '${trimmed}' must be a regular executable file.`);
  }
  return trimmed;
}

export function validateExtraDefaultBuildDirs(rawValue, fallback = []) {
  if (rawValue === undefined) return Array.isArray(fallback) ? [...fallback] : [];
  if (!Array.isArray(rawValue)) {
    throw badRequest('extraDefaultBuildDirs must be an array of relative directory names.');
  }
  const out = [];
  const seen = new Set();
  for (const item of rawValue) {
    if (typeof item !== 'string') {
      throw badRequest('extraDefaultBuildDirs entries must be strings.');
    }
    const trimmed = item.trim();
    if (!trimmed) {
      throw badRequest('extraDefaultBuildDirs cannot contain empty entries.');
    }
    if (/\s/.test(trimmed) || /[\x00-\x1F<>:"|?*]/.test(trimmed)) {
      throw badRequest(`Invalid extraDefaultBuildDirs entry '${trimmed}': invalid characters or whitespace.`);
    }
    if (trimmed.startsWith('\\') || trimmed.startsWith('/') || /^[A-Za-z]:/.test(trimmed)) {
      throw badRequest(`Invalid extraDefaultBuildDirs entry '${trimmed}': must be a relative path.`);
    }
    const norm = trimmed.replace(/\//g, '\\').replace(/^\\+|\\+$/g, '');
    const segs = norm.split('\\');
    if (segs.length === 0) {
      throw badRequest(`Invalid extraDefaultBuildDirs entry '${trimmed}'.`);
    }
    for (const seg of segs) {
      if (!seg || /^\.+$/.test(seg) || seg.toLowerCase() === '.git' || seg.endsWith('.')) {
        throw badRequest(`Invalid extraDefaultBuildDirs entry '${trimmed}': unsafe segment '${seg}'.`);
      }
      if (isWindowsReservedName(seg)) {
        throw badRequest(`Invalid extraDefaultBuildDirs entry '${trimmed}': reserved device name '${seg}'.`);
      }
    }
    const key = norm.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      out.push(norm);
    }
  }
  return out;
}

export function validateApplySettings(rawPayload, cfg, sys) {
  if (rawPayload !== undefined && (rawPayload === null || typeof rawPayload !== 'object' || Array.isArray(rawPayload))) {
    throw badRequest('Invalid apply-settings payload.');
  }
  const nextVolRaw =
    rawPayload?.volume !== undefined
      ? rawPayload.volume && typeof rawPayload.volume === 'object' && !Array.isArray(rawPayload.volume)
        ? rawPayload.volume
        : (() => { throw badRequest('volume must be an object.'); })()
      : {};
  const nextBuildRaw =
    rawPayload?.build !== undefined
      ? rawPayload.build && typeof rawPayload.build === 'object' && !Array.isArray(rawPayload.build)
        ? rawPayload.build
        : (() => { throw badRequest('build must be an object.'); })()
      : {};

  const nextDrive = nextVolRaw.driveLetter !== undefined ? validateDriveLetter(nextVolRaw.driveLetter) : cfg.volume.driveLetter;
  const nextSizeGB = validateIntRange(nextVolRaw.sizeGB, cfg.volume.sizeGB, {
    min: 1,
    max: 128,
    name: 'RAMDisk sizeGB',
  });
  const nextDynamic = validateBooleanStrict(nextVolRaw.dynamic, cfg.volume.dynamic, 'volume.dynamic');
  const nextBlockExp = validateIntRange(nextVolRaw.blockSizeExp, cfg.volume.blockSizeExp, {
    min: 12,
    max: 30,
    name: 'blockSizeExp',
  });
  const nextLabel = nextVolRaw.label !== undefined ? validateLabel(nextVolRaw.label) : cfg.volume.label;
  const nextDefender = sys?.defenderAvailable
    ? validateBooleanStrict(nextVolRaw.defenderExclusion, cfg.volume.defenderExclusion, 'volume.defenderExclusion')
    : cfg.volume.defenderExclusion;

  const confirmRebuild = validateBooleanStrict(rawPayload?.confirmRebuild, false, 'confirmRebuild');
  const forceDismount = validateBooleanStrict(rawPayload?.forceDismount, false, 'forceDismount');
  const migrationMode = validateMigrationMode(rawPayload?.migrationMode, '');
  const preserveData =
    rawPayload?.preserveData === undefined
      ? null
      : validateBooleanStrict(rawPayload.preserveData, true, 'preserveData');
  const dismountOtherAimDisks = validateBooleanStrict(
    rawPayload?.dismountOtherAimDisks,
    false,
    'dismountOtherAimDisks'
  );

  const nextBuild = {
    rootSubfolder:
      nextBuildRaw.rootSubfolder !== undefined
        ? validateRootSubfolder(nextBuildRaw.rootSubfolder)
        : cfg.build.rootSubfolder,
    ccacheEnabled: validateBooleanStrict(nextBuildRaw.ccacheEnabled, cfg.build.ccacheEnabled, 'build.ccacheEnabled'),
    ccacheMaxSizeMB: validateIntRange(nextBuildRaw.ccacheMaxSizeMB, cfg.build.ccacheMaxSizeMB, {
      min: 1,
      name: 'ccacheMaxSizeMB',
    }),
    ccachePath: validateCcachePath(nextBuildRaw.ccachePath, cfg.build.ccachePath),
    vmWarmupEnabled: validateBooleanStrict(
      nextBuildRaw.vmWarmupEnabled,
      cfg.build.vmWarmupEnabled,
      'build.vmWarmupEnabled'
    ),
    vmWarmupMinMB: validateIntRange(nextBuildRaw.vmWarmupMinMB, cfg.build.vmWarmupMinMB, {
      min: 256,
      max: 65536,
      name: 'vmWarmupMinMB',
    }),
    vmWarmupTargetMB: validateIntRange(nextBuildRaw.vmWarmupTargetMB, cfg.build.vmWarmupTargetMB, {
      min: 256,
      max: 65536,
      name: 'vmWarmupTargetMB',
    }),
    lowSpaceWarnPct: validateIntRange(nextBuildRaw.lowSpaceWarnPct, cfg.build.lowSpaceWarnPct, {
      min: 5,
      max: 20,
      name: 'lowSpaceWarnPct',
    }),
    extraDefaultBuildDirs: validateExtraDefaultBuildDirs(
      nextBuildRaw.extraDefaultBuildDirs,
      cfg.build.extraDefaultBuildDirs
    ),
  };

  if (nextBuild.vmWarmupMinMB > nextBuild.vmWarmupTargetMB) {
    throw badRequest('vmWarmupMinMB cannot exceed vmWarmupTargetMB.');
  }

  return {
    nextDrive,
    nextSizeGB,
    nextDynamic,
    nextBlockExp,
    nextLabel,
    nextDefender,
    nextBuild,
    confirmRebuild,
    forceDismount,
    migrationMode,
    preserveData,
    dismountOtherAimDisks,
  };
}

export function computeSuggestedRootSubfolder(driveLetter, mounted) {
  if (!mounted || !driveLetter) return '';
  const root = `${driveLetter}:\\`;
  try {
    if (fs.existsSync(path.join(root, 'builds')) || fs.existsSync(path.join(root, 'cache'))) {
      return '';
    }
    const entries = fs
      .readdirSync(root)
      .filter((n) => !/^(System Volume Information|\$RECYCLE\.BIN)$/i.test(n));
    return entries.length > 0 ? 'rambuild' : '';
  } catch {
    return '';
  }
}

export function computeRamRoot(driveLetter, rootSubfolder = '') {
  const letter = validateDriveLetter(driveLetter);
  const sub = validateRootSubfolder(rootSubfolder);
  return sub ? `${letter}:\\${sub}` : `${letter}:\\`;
}

export function syncCcacheConf(ramRoot, maxSizeMB) {
  const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
  assertSafeAncestorChain(baseRoot, [...baseSegments, 'cache', 'ccache'], { allowMissing: true });
  const mb = Number.isFinite(Number(maxSizeMB)) && Number(maxSizeMB) > 0 ? Math.trunc(Number(maxSizeMB)) : 2048;
  const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
  ensureDirSync(ccacheDir);
  const confPath = path.join(ccacheDir, 'ccache.conf');
  const targetLine = `max_size = ${mb}Mi`;
  let nextText;
  if (fs.existsSync(confPath)) {
    const existingRaw = stripBom(fs.readFileSync(confPath, 'utf8'));
    const lines = existingRaw.split(/\r?\n/);
    const out = [];
    let replaced = false;
    for (const line of lines) {
      if (/^\s*max_size\s*=/.test(line)) {
        if (!replaced) {
          out.push(targetLine);
          replaced = true;
        }
      } else if (line !== '' || out.length > 0) {
        out.push(line);
      }
    }
    while (out.length > 0 && out[out.length - 1] === '') out.pop();
    if (!replaced) out.push(targetLine);
    nextText = out.join('\n') + '\n';
    if (existingRaw === nextText) return confPath;
  } else {
    nextText = targetLine + '\n';
  }
  writeAtomicUtf8(confPath, nextText);
  return confPath;
}

export function getCurrentCrbUserKey() {
  return sanitizeCrbUserKey(os.userInfo().username, queryCurrentUserSidSync());
}

export function getCrbUserTempDir(ramRoot) {
  return path.join(ramRoot, 'temp', getCurrentCrbUserKey());
}

export function getCrbUserTestsDir(ramRoot) {
  return path.join(ramRoot, 'tests', getCurrentCrbUserKey());
}

export function ensureRamRootLayout(ramRoot, ccacheMaxSizeMB = 2048) {
  const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
  assertSafeAncestorChain(baseRoot, baseSegments, { allowMissing: true });
  const userTempDir = getCrbUserTempDir(ramRoot);
  const userTestsDir = getCrbUserTestsDir(ramRoot);
  const sharedTempDir = path.join(ramRoot, 'temp');
  const sharedTestsDir = path.join(ramRoot, 'tests');
  const sharedTestLocksDir = path.join(sharedTestsDir, '.locks');
  const hardenedParentDirs = new Set([sharedTempDir, sharedTestsDir, sharedTestLocksDir]);
  const dirs = [
    ramRoot,
    path.join(ramRoot, 'builds'),
    path.join(ramRoot, 'cache'),
    path.join(ramRoot, 'cache', 'ccache'),
    path.join(ramRoot, 'cache', 'sccache'),
    path.join(ramRoot, 'cache', 'go-build'),
    path.join(ramRoot, 'cache', 'deps'),
    path.join(ramRoot, 'cache', 'deps', 'pio-libdeps'),
    path.join(ramRoot, 'plugins'),
    sharedTempDir,
    userTempDir,
    path.join(userTempDir, 'ccache'),
    sharedTestsDir,
    sharedTestLocksDir,
    userTestsDir,
  ];
  for (const d of dirs) {
    try {
      const st = fs.lstatSync(d);
      if (st.isSymbolicLink()) {
        try {
          fs.statSync(d);
          const err = new Error(`Refusing to traverse reparse point or symbolic link at '${d}'.`);
          err.httpStatus = 409;
          err.code = 'UNSAFE_REPARSE_POINT';
          throw err;
        } catch (statErr) {
          if (statErr?.code === 'ENOENT') {
            deleteDirectorySafe(d);
          } else {
            throw statErr;
          }
        }
      }
    } catch (lstatErr) {
      if (hardenedParentDirs.has(d) && (lstatErr?.code === 'EACCES' || lstatErr?.code === 'EPERM')) {
        continue;
      }
      if (lstatErr?.code !== 'ENOENT') throw lstatErr;
    }
    try {
      ensureDirSync(d);
    } catch (mkdirErr) {
      if (hardenedParentDirs.has(d) && (mkdirErr?.code === 'EACCES' || mkdirErr?.code === 'EPERM')) {
        continue;
      }
      throw mkdirErr;
    }
  }
  syncCcacheConf(ramRoot, ccacheMaxSizeMB);
}

export function createConfigStore({ dataDir, psDir, useInProcessMutexOnly = false, psWorker = null }) {
  const configPath = path.join(dataDir, 'config.json');
  const projectsPath = path.join(dataDir, 'projects.json');
  const withConfigQueue = createSerialQueue();
  const withProjectsQueue = createSerialQueue();

  function readConfigSync() {
    return normalizeConfig(readJsonSafe(configPath, null));
  }

  function readProjectsSync() {
    return normalizeProjectsStore(readJsonSafe(projectsPath, null));
  }

  async function writeConfigText(content) {
    if (!useInProcessMutexOnly) {
      if (psWorker && typeof psWorker.invoke === 'function') {
        await psWorker.invoke('config-rmw', { configPath, content }, { timeoutMs: 45000 });
        return;
      }
      await runPowerShellJson(
        'config-rmw.ps1',
        { configPath, content },
        { psDir, dataDir, timeoutMs: 45000 }
      );
      return;
    }
    await writeAtomicUtf8Async(configPath, content);
  }

  async function writeProjectsText(content) {
    if (!useInProcessMutexOnly) {
      if (psWorker && typeof psWorker.invoke === 'function') {
        await psWorker.invoke('projects-rmw', { projectsPath, mode: 'write', content }, { timeoutMs: 45000 });
        return;
      }
      await runPowerShellJson(
        'projects-rmw.ps1',
        { projectsPath, mode: 'write', content },
        { psDir, dataDir, timeoutMs: 45000 }
      );
      return;
    }
    await writeAtomicUtf8Async(projectsPath, content);
  }

  async function updateConfigAtomic(mutatorFn) {
    return withConfigQueue(async () => {
      const fresh = readConfigSync();
      const next = await mutatorFn(fresh);
      if (next === null || next === undefined) {
        return fresh;
      }
      const normalized = normalizeConfig(next);
      await writeConfigText(JSON.stringify(normalized, null, 2) + '\n');
      return normalized;
    });
  }

  async function updateProjectsAtomic(mutatorFn) {
    return withProjectsQueue(async () => {
      const fresh = readProjectsSync();
      const next = await mutatorFn(fresh);
      if (next === null || next === undefined) {
        return fresh;
      }
      const normalized = normalizeProjectsStore(next);
      await writeProjectsText(JSON.stringify(normalized, null, 2) + '\n');
      return normalized;
    });
  }

  async function removeProjectsKeysSafe(keysToDelete = [], { pruneMissingSources = false } = {}) {
    const uniqueKeys = [...new Set((keysToDelete || []).filter((k) => typeof k === 'string' && k.length > 0))];
    return withProjectsQueue(async () => {
      if (useInProcessMutexOnly) {
        const fresh = readProjectsSync();
        let changed = false;
        for (const k of uniqueKeys) {
          if (Object.prototype.hasOwnProperty.call(fresh.projects, k)) {
            delete fresh.projects[k];
            changed = true;
          }
        }
        if (pruneMissingSources) {
          for (const [k, v] of Object.entries(fresh.projects)) {
            if (!v?.sourcePath || !fs.existsSync(v.sourcePath)) {
              delete fresh.projects[k];
              changed = true;
            }
          }
        }
        if (changed || !fs.existsSync(projectsPath)) {
          await writeAtomicUtf8Async(projectsPath, JSON.stringify(fresh, null, 2) + '\n');
        }
        return fresh;
      }

      const rmwArgs = {
        projectsPath,
        mode: 'remove',
        removeKeys: uniqueKeys,
        pruneMissingSources: Boolean(pruneMissingSources),
      };
      if (psWorker && typeof psWorker.invoke === 'function') {
        await psWorker.invoke('projects-rmw', rmwArgs, { timeoutMs: 45000 });
      } else {
        await runPowerShellJson('projects-rmw.ps1', rmwArgs, { psDir, dataDir, timeoutMs: 45000 });
      }
      return readProjectsSync();
    });
  }

  return {
    configPath,
    projectsPath,
    readConfigSync,
    readProjectsSync,
    updateConfigAtomic,
    updateProjectsAtomic,
    removeProjectsKeysSafe,
  };
}
