import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { readJsonSafe, stripBom, writeAtomicUtf8 } from './fsSafe.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

export const DEFAULT_PROVISIONER_INSTALL_DIR = 'C:\\Program Files\\CachedRamBuild';
export const EXPECTED_PROVISIONER_FILES = Object.freeze([
  'Elevated-AimProvisioner.ps1',
  'manifest-meta.json',
  'trusted-aim-releases.json',
  'lib/AimReadOnlyCommon.ps1',
  'lib/AimDiscovery.ps1',
  'lib/AimTrust.ps1',
  'lib/AimCommon.ps1',
  'lib/AimInstaller.ps1',
  'lib/AimVolume.ps1',
  'lib/AimSelfUpdate.ps1',
  'lib/SafeDelete.ps1',
]);
export const REQUIRED_AIM_INSTALLED_FILES = Object.freeze([
  'aim_ll.exe',
  'aim_cli.exe',
  'aimapi.dll',
  'config.exe',
  'ramdiskui.exe',
  'ramdyn.exe',
  'driver:phdskmnt.sys',
]);
export const GITHUB_REPO = 'Adam5Wu/Antigravity-CachedRAMBuild';
export const GITHUB_RELEASES_LATEST_URL = `https://github.com/${GITHUB_REPO}/releases/latest`;
export const TRUSTED_GITHUB_HOSTS = new Set([
  'github.com',
  'objects.githubusercontent.com',
  'release-assets.githubusercontent.com',
]);

const RELEASE_VERSION_RE = /^\d{8}$/;
const SHA256_HEX_RE = /^[0-9a-fA-F]{64}$/;
const PROD_TAG_RE = /^v\d+\.\d+\.\d+$/;
const TEST_ONLY_TAG_RE = /^v\d+\.\d+\.\d+(?:-rc\.\d+)?$/;
const SEMVER_RE = /^v?(\d+)\.(\d+)\.(\d+)(?:-rc\.(\d+))?$/;
const SOURCEFORGE_URL_RE = /^https:\/\/downloads\.sourceforge\.net\/[^\s]+$/;

const ADVISORY_TTL_MS = 10 * 60 * 1000;
const ADVISORY_RETRY_COOLDOWN_MS = 60 * 1000;
const MAX_CATALOG_BYTES = 256 * 1024;
const MAX_PROVISIONER_JSON_BYTES = 64 * 1024;
const MAX_SINGLE_PROVISIONER_FILE_BYTES = 200 * 1024;
const MAX_TOTAL_PROVISIONER_BYTES = 1024 * 1024;

export function parseSemver(version) {
  if (typeof version !== 'string') return null;
  const m = version.trim().match(SEMVER_RE);
  if (!m) return null;
  return {
    major: Number(m[1]),
    minor: Number(m[2]),
    patch: Number(m[3]),
    isPrerelease: Boolean(m[4]),
    rcNum: m[4] ? Number(m[4]) : 0,
  };
}

export function compareSemver(left, right) {
  const a = parseSemver(left);
  const b = parseSemver(right);
  if (!a) throw new Error(`Invalid semantic version '${left}'.`);
  if (!b) throw new Error(`Invalid semantic version '${right}'.`);
  for (const field of ['major', 'minor', 'patch']) {
    if (a[field] < b[field]) return -1;
    if (a[field] > b[field]) return 1;
  }
  if (a.isPrerelease && !b.isPrerelease) return -1;
  if (!a.isPrerelease && b.isPrerelease) return 1;
  if (a.isPrerelease && b.isPrerelease) {
    if (a.rcNum < b.rcNum) return -1;
    if (a.rcNum > b.rcNum) return 1;
  }
  return 0;
}

export function isValidReleaseTag(tag, { testOnlyTrustSource = false } = {}) {
  if (typeof tag !== 'string') return false;
  const trimmed = tag.trim();
  return testOnlyTrustSource ? TEST_ONLY_TAG_RE.test(trimmed) : PROD_TAG_RE.test(trimmed);
}

export function normalizeCatalog(rawCatalog) {
  if (!rawCatalog || typeof rawCatalog !== 'object' || Array.isArray(rawCatalog)) {
    throw new Error('Trusted AIM release catalog must be a JSON object.');
  }

  const schemaVersion = Number(rawCatalog.schemaVersion);
  if (!Number.isInteger(schemaVersion) || schemaVersion !== 1) {
    throw new Error(`Unsupported trusted-aim-releases.json schemaVersion '${rawCatalog.schemaVersion}': expected 1.`);
  }

  const catalogVersion = Number(rawCatalog.catalogVersion);
  if (!Number.isInteger(catalogVersion) || catalogVersion < 1) {
    throw new Error(`Invalid trusted-aim-releases.json catalogVersion '${rawCatalog.catalogVersion}'.`);
  }

  const defaultVersion = typeof rawCatalog.defaultVersion === 'string' ? rawCatalog.defaultVersion.trim() : '';
  if (!RELEASE_VERSION_RE.test(defaultVersion)) {
    throw new Error(`Invalid trusted-aim-releases.json defaultVersion '${rawCatalog.defaultVersion}'.`);
  }

  if (!rawCatalog.releases || typeof rawCatalog.releases !== 'object' || Array.isArray(rawCatalog.releases)) {
    throw new Error('trusted-aim-releases.json is missing releases map.');
  }

  const releases = {};
  for (const [rawKey, rel] of Object.entries(rawCatalog.releases)) {
    const verKey = String(rawKey).trim();
    if (!RELEASE_VERSION_RE.test(verKey)) {
      throw new Error(`Invalid release key '${rawKey}' in trusted-aim-releases.json.`);
    }
    if (!rel || typeof rel !== 'object' || Array.isArray(rel)) {
      throw new Error(`Release '${verKey}' in trusted-aim-releases.json must be an object.`);
    }
    const url = typeof rel.url === 'string' ? rel.url.trim() : '';
    if (!SOURCEFORGE_URL_RE.test(url)) {
      throw new Error(`Release '${verKey}' has invalid url '${rel.url}'.`);
    }
    const bytes = Number(rel.bytes);
    if (!Number.isInteger(bytes) || bytes <= 0) {
      throw new Error(`Release '${verKey}' has invalid bytes '${rel.bytes}'.`);
    }
    const rawSha = typeof rel.archiveSha256 === 'string' ? rel.archiveSha256.trim() : '';
    if (!SHA256_HEX_RE.test(rawSha)) {
      throw new Error(`Release '${verKey}' has invalid archiveSha256 '${rel.archiveSha256}'.`);
    }
    const archiveSha256 = rawSha.toLowerCase();

    if (!rel.installedFiles || typeof rel.installedFiles !== 'object' || Array.isArray(rel.installedFiles)) {
      throw new Error(`Release '${verKey}' is missing installedFiles map.`);
    }
    const installedFiles = {};
    for (const [fk, fv] of Object.entries(rel.installedFiles)) {
      const fKeyNorm = String(fk).trim().toLowerCase();
      const fValStr = typeof fv === 'string' ? fv.trim() : '';
      if (!fKeyNorm || !SHA256_HEX_RE.test(fValStr)) {
        throw new Error(`Release '${verKey}' has invalid installedFiles entry '${fk}'.`);
      }
      installedFiles[fKeyNorm] = fValStr.toUpperCase();
    }
    if (Object.keys(installedFiles).length === 0) {
      throw new Error(`Release '${verKey}' must have non-empty installedFiles.`);
    }
    for (const reqFile of REQUIRED_AIM_INSTALLED_FILES) {
      if (!Object.prototype.hasOwnProperty.call(installedFiles, reqFile)) {
        throw new Error(`Release '${verKey}' installedFiles is missing '${reqFile}'.`);
      }
    }

    releases[verKey] = {
      version: verKey,
      url,
      bytes,
      archiveSha256,
      installedFiles,
    };
  }

  if (!Object.prototype.hasOwnProperty.call(releases, defaultVersion)) {
    throw new Error(`trusted-aim-releases.json defaultVersion '${defaultVersion}' not found in releases.`);
  }

  return {
    schemaVersion: 1,
    catalogVersion,
    defaultVersion,
    releases,
  };
}

export function getDefaultTrustedRelease(catalog) {
  if (!catalog || !catalog.releases || !catalog.defaultVersion) return null;
  return catalog.releases[catalog.defaultVersion] || null;
}

export function findTrustedReleaseByArchiveSha256(catalog, sha256) {
  if (!catalog || !catalog.releases || typeof sha256 !== 'string') return null;
  const target = sha256.trim().toLowerCase();
  if (!SHA256_HEX_RE.test(target)) return null;
  const sortedVers = Object.keys(catalog.releases).sort((a, b) => (a > b ? -1 : a < b ? 1 : 0));
  for (const ver of sortedVers) {
    const rel = catalog.releases[ver];
    if (rel && rel.archiveSha256 === target) {
      return rel;
    }
  }
  return null;
}

function normalizeInstalledFilesMap(filesMap) {
  if (!filesMap || typeof filesMap !== 'object' || Array.isArray(filesMap)) return null;
  const norm = {};
  for (const [k, v] of Object.entries(filesMap)) {
    const key = String(k).trim().toLowerCase();
    const val = typeof v === 'string' ? v.trim().toUpperCase() : '';
    if (!key || !SHA256_HEX_RE.test(val)) return null;
    norm[key] = val;
  }
  return Object.keys(norm).length > 0 ? norm : null;
}

export function findTrustedReleaseByManifest(catalog, { files = null, manifestSha256 = '' } = {}) {
  if (!catalog || !catalog.releases) return null;
  const normActual = normalizeInstalledFilesMap(files);
  const expectedSha = typeof manifestSha256 === 'string' ? manifestSha256.trim().toUpperCase() : '';
  if (!normActual && !SHA256_HEX_RE.test(expectedSha)) return null;

  const sortedVers = Object.keys(catalog.releases).sort((a, b) => (a > b ? -1 : a < b ? 1 : 0));
  for (const ver of sortedVers) {
    const rel = catalog.releases[ver];
    if (!rel?.installedFiles) continue;
    if (normActual) {
      const relKeys = Object.keys(rel.installedFiles);
      const actKeys = Object.keys(normActual);
      if (relKeys.length !== actKeys.length) continue;
      let match = true;
      for (const rk of relKeys) {
        if (normActual[rk] !== rel.installedFiles[rk]) {
          match = false;
          break;
        }
      }
      if (match) return rel;
    } else if (SHA256_HEX_RE.test(expectedSha)) {
      const keys = Object.keys(rel.installedFiles).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
      const canonical = keys.map((k) => `${k}=${rel.installedFiles[k]}`).join('\n');
      const relSha = crypto.createHash('sha256').update(Buffer.from(canonical, 'utf8')).digest('hex').toUpperCase();
      if (relSha === expectedSha) return rel;
    }
  }
  return null;
}

export function mergeEffectiveCatalog(authoritativeCatalog, advisoryCatalog) {
  if (!authoritativeCatalog) {
    return advisoryCatalog && advisoryCatalog.schemaVersion === 1 ? advisoryCatalog : null;
  }
  if (
    advisoryCatalog &&
    advisoryCatalog.schemaVersion === 1 &&
    Number(advisoryCatalog.catalogVersion) > Number(authoritativeCatalog.catalogVersion)
  ) {
    return {
      schemaVersion: 1,
      catalogVersion: advisoryCatalog.catalogVersion,
      defaultVersion: advisoryCatalog.defaultVersion,
      releases: {
        ...authoritativeCatalog.releases,
        ...advisoryCatalog.releases,
      },
    };
  }
  return authoritativeCatalog;
}

export function computePluginUpdateAdvisory({
  currentVersion,
  advisoryLatestTag = null,
  advisorySchemaVersion = null,
} = {}) {
  const curSem = parseSemver(String(currentVersion || ''));
  const advSem = parseSemver(String(advisoryLatestTag || ''));
  const schemaCompatible =
    advisorySchemaVersion === null || advisorySchemaVersion === undefined
      ? true
      : Number(advisorySchemaVersion) === 1;

  if (!curSem || !advSem || advSem.major <= curSem.major) {
    return {
      available: false,
      latestTag: advSem ? String(advisoryLatestTag).trim() : null,
      currentVersion: String(currentVersion || ''),
      schemaCompatible,
    };
  }

  return {
    available: true,
    latestTag: String(advisoryLatestTag).trim(),
    currentVersion: String(currentVersion || ''),
    schemaCompatible,
  };
}

export function computeProvisionerSyncPlan({
  installedMeta = null,
  expectedProtocol = 1,
  sidecarVersion,
  advisoryLatestTag = null,
  advisoryCatalog = null,
  actionName = '',
  uninstallDriver = false,
  requiresCatalogSync = false,
  bestEffortCatalogSync = false,
} = {}) {
  const cleanSidecarVer = String(sidecarVersion || '').trim().replace(/^v/i, '');
  const sidecarTag = cleanSidecarVer ? `v${cleanSidecarVer}` : 'v3.0.0';

  if (!installedMeta) {
    return {
      mode: 'bootstrap',
      targetTag: sidecarTag,
      bestEffort: false,
      reason: 'missing_or_corrupt_install',
      protocolAlignment: false,
      requiresCatalogSync: Boolean(requiresCatalogSync),
      bestEffortCatalogSync: Boolean(bestEffortCatalogSync),
    };
  }

  if (String(actionName || '').trim().toLowerCase() === 'uninstall' && uninstallDriver === true) {
    return {
      mode: 'skip_teardown',
      targetTag: null,
      bestEffort: false,
      reason: 'uninstall_teardown',
      protocolAlignment: false,
      requiresCatalogSync: false,
      bestEffortCatalogSync: false,
    };
  }

  const instProto = Number(installedMeta.protocol);
  const expProto = Number(expectedProtocol);
  const protoMismatch = instProto !== expProto;
  const verBehind = compareSemver(installedMeta.version, cleanSidecarVer) < 0;

  if (protoMismatch || verBehind || Boolean(requiresCatalogSync)) {
    const needsTargetTag = protoMismatch || verBehind;
    const bestEffort = !needsTargetTag && Boolean(bestEffortCatalogSync);
    return {
      mode: 'self_update_required',
      targetTag: needsTargetTag ? sidecarTag : null,
      bestEffort,
      reason: protoMismatch
        ? 'protocol_mismatch'
        : verBehind
          ? 'version_behind'
          : 'catalog_sync_required',
      protocolAlignment: instProto > expProto,
      requiresCatalogSync: Boolean(requiresCatalogSync),
      bestEffortCatalogSync: Boolean(bestEffortCatalogSync),
    };
  }

  const advSem = parseSemver(String(advisoryLatestTag || ''));
  const instSem = parseSemver(String(installedMeta.version || ''));
  const advCatValid = advisoryCatalog && advisoryCatalog.schemaVersion === 1;
  const advCatVer = advCatValid ? Number(advisoryCatalog.catalogVersion || 0) : 0;
  const instCatVer = Number(installedMeta.catalogVersion || 0);

  if (advSem && instSem) {
    if (advSem.major === instSem.major) {
      if (compareSemver(advisoryLatestTag, installedMeta.releaseTag) > 0 || advCatVer > instCatVer) {
        return {
          mode: 'self_update_optional',
          targetTag: null,
          bestEffort: true,
          reason: 'same_major_advisory_update',
          protocolAlignment: false,
          requiresCatalogSync: false,
          bestEffortCatalogSync: false,
        };
      }
    } else if (advSem.major > instSem.major) {
      if (advCatValid && advCatVer > instCatVer) {
        return {
          mode: 'self_update_optional',
          targetTag: null,
          bestEffort: true,
          reason: 'cross_major_catalog_update',
          protocolAlignment: false,
          requiresCatalogSync: false,
          bestEffortCatalogSync: false,
        };
      }
    }
  }

  return {
    mode: 'up_to_date',
    targetTag: null,
    bestEffort: false,
    reason: 'up_to_date',
    protocolAlignment: false,
    requiresCatalogSync: false,
    bestEffortCatalogSync: false,
  };
}

function isPathHierarchyNonReparse(targetPath, { expectDirectory = true } = {}) {
  if (!targetPath || typeof targetPath !== 'string') return false;
  let fullPath;
  try {
    fullPath = path.resolve(targetPath);
  } catch {
    return false;
  }

  try {
    const leafStat = fs.lstatSync(fullPath);
    if (leafStat.isSymbolicLink()) return false;
    if (expectDirectory && !leafStat.isDirectory()) return false;
    if (!expectDirectory && !leafStat.isFile()) return false;
  } catch {
    return false;
  }

  const parsed = path.parse(fullPath);
  const rootNorm = parsed.root.replace(/[\\/]+$/, '').toLowerCase();
  let cur = path.dirname(fullPath);
  while (cur && cur.replace(/[\\/]+$/, '').toLowerCase() !== rootNorm) {
    try {
      const st = fs.lstatSync(cur);
      if (st.isSymbolicLink()) return false;
    } catch {
      return false;
    }
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  return true;
}

function readCatalogFileSafe(catalogPath) {
  try {
    if (!catalogPath || !isPathHierarchyNonReparse(catalogPath, { expectDirectory: false })) {
      return null;
    }
    const st = fs.lstatSync(catalogPath);
    if (st.size <= 0 || st.size > MAX_CATALOG_BYTES) return null;
    const raw = stripBom(fs.readFileSync(catalogPath, 'utf8'));
    if (!raw.trim()) return null;
    const parsed = JSON.parse(raw);
    return normalizeCatalog(parsed);
  } catch {
    return null;
  }
}

export function createProvisionerCatalog({
  dataDir = null,
  toolsDir = null,
  provisionerDir = null,
  installDir = null,
  testTrustSourceDir = null,
  testProvisionerInstallDir = null,
  fetchFn = globalThis.fetch,
  bumpSeq = null,
  isClosed = () => false,
  disableAdvisoryFetch = false,
  testOnlyTrustSource = false,
} = {}) {
  const effectiveInstallDir = testProvisionerInstallDir
    ? path.resolve(String(testProvisionerInstallDir))
    : installDir
      ? path.resolve(String(installDir))
      : DEFAULT_PROVISIONER_INSTALL_DIR;
  const resolvedToolsDir = toolsDir
    ? path.resolve(String(toolsDir))
    : path.resolve(__dirname, '..', '..', 'tools');
  const tier2Dir = path.join(resolvedToolsDir, 'lib-readonly');
  const tier3Dir = testTrustSourceDir
    ? path.resolve(String(testTrustSourceDir))
    : provisionerDir
      ? path.resolve(String(provisionerDir))
      : path.resolve(__dirname, '..', '..', 'provisioner');
  const isTestOnlyMode = Boolean(testOnlyTrustSource || testTrustSourceDir || testProvisionerInstallDir);
  const advisoryCachePath = dataDir ? path.join(path.resolve(String(dataDir)), 'advisory-catalog.json') : null;

  let cachedMetaSnapshot = null;
  let cachedAdvisory = null;
  let advisoryLoadedFromDisk = false;
  let advisoryPromise = null;
  let lastAdvisoryFailureAt = 0;

  function invalidateProvisionerMetaCache() {
    cachedMetaSnapshot = null;
  }

  function readInstalledProvisionerMeta() {
    if (!isPathHierarchyNonReparse(effectiveInstallDir, { expectDirectory: true })) {
      cachedMetaSnapshot = null;
      return null;
    }

    const libDir = path.join(effectiveInstallDir, 'lib');
    try {
      const libStat = fs.lstatSync(libDir);
      if (libStat.isSymbolicLink() || !libStat.isDirectory()) {
        cachedMetaSnapshot = null;
        return null;
      }
    } catch {
      cachedMetaSnapshot = null;
      return null;
    }

    // Verify exact directory structure & zero stray .ps1/.json files
    const allowedRelSet = new Set([...EXPECTED_PROVISIONER_FILES, 'provisioner.json']);
    const seenRelSet = new Set();

    try {
      const topEntries = fs.readdirSync(effectiveInstallDir, { withFileTypes: true });
      for (const ent of topEntries) {
        if (ent.isSymbolicLink()) {
          cachedMetaSnapshot = null;
          return null;
        }
        const full = path.join(effectiveInstallDir, ent.name);
        let st;
        try {
          st = fs.lstatSync(full);
          if (st.isSymbolicLink()) {
            cachedMetaSnapshot = null;
            return null;
          }
        } catch {
          cachedMetaSnapshot = null;
          return null;
        }
        if (st.isDirectory()) {
          if (ent.name.toLowerCase() !== 'lib') {
            cachedMetaSnapshot = null;
            return null;
          }
          continue;
        }
        if (!st.isFile()) {
          cachedMetaSnapshot = null;
          return null;
        }
        const rel = ent.name;
        const ext = path.extname(rel).toLowerCase();
        if ((ext === '.ps1' || ext === '.json') && !allowedRelSet.has(rel)) {
          cachedMetaSnapshot = null;
          return null;
        }
        seenRelSet.add(rel);
      }

      const libEntries = fs.readdirSync(libDir, { withFileTypes: true });
      for (const ent of libEntries) {
        if (ent.isSymbolicLink()) {
          cachedMetaSnapshot = null;
          return null;
        }
        const full = path.join(libDir, ent.name);
        let st;
        try {
          st = fs.lstatSync(full);
          if (st.isSymbolicLink() || !st.isFile()) {
            cachedMetaSnapshot = null;
            return null;
          }
        } catch {
          cachedMetaSnapshot = null;
          return null;
        }
        const rel = `lib/${ent.name}`;
        const ext = path.extname(rel).toLowerCase();
        if ((ext === '.ps1' || ext === '.json') && !allowedRelSet.has(rel)) {
          cachedMetaSnapshot = null;
          return null;
        }
        seenRelSet.add(rel);
      }
    } catch {
      cachedMetaSnapshot = null;
      return null;
    }

    if (!seenRelSet.has('provisioner.json')) {
      cachedMetaSnapshot = null;
      return null;
    }
    for (const reqFile of EXPECTED_PROVISIONER_FILES) {
      if (!seenRelSet.has(reqFile)) {
        cachedMetaSnapshot = null;
        return null;
      }
    }

    const provJsonPath = path.join(effectiveInstallDir, 'provisioner.json');
    let pj;
    try {
      const pjStat = fs.lstatSync(provJsonPath);
      if (pjStat.isSymbolicLink() || !pjStat.isFile() || pjStat.size <= 0 || pjStat.size > MAX_PROVISIONER_JSON_BYTES) {
        cachedMetaSnapshot = null;
        return null;
      }
      const raw = stripBom(fs.readFileSync(provJsonPath, 'utf8'));
      pj = JSON.parse(raw);
    } catch {
      cachedMetaSnapshot = null;
      return null;
    }

    if (!pj || typeof pj !== 'object' || Array.isArray(pj)) {
      cachedMetaSnapshot = null;
      return null;
    }
    const protocol = Number(pj.protocol);
    const catalogVersion = Number(pj.catalogVersion);
    const version = typeof pj.version === 'string' ? pj.version.trim() : '';
    const releaseTag = typeof pj.releaseTag === 'string' ? pj.releaseTag.trim() : '';
    if (
      !Number.isInteger(protocol) ||
      protocol < 1 ||
      !Number.isInteger(catalogVersion) ||
      catalogVersion < 1 ||
      !parseSemver(version) ||
      !isValidReleaseTag(releaseTag, { testOnlyTrustSource: isTestOnlyMode }) ||
      !pj.files ||
      typeof pj.files !== 'object' ||
      Array.isArray(pj.files)
    ) {
      cachedMetaSnapshot = null;
      return null;
    }

    const pjKeys = Object.keys(pj.files);
    if (pjKeys.length !== EXPECTED_PROVISIONER_FILES.length) {
      cachedMetaSnapshot = null;
      return null;
    }

    const normalizedFiles = {};
    let totalBytes = 0;
    for (const reqRel of EXPECTED_PROVISIONER_FILES) {
      const expectedHexRaw = pj.files[reqRel];
      if (typeof expectedHexRaw !== 'string' || !SHA256_HEX_RE.test(expectedHexRaw.trim())) {
        cachedMetaSnapshot = null;
        return null;
      }
      const expectedHex = expectedHexRaw.trim().toUpperCase();
      const diskPath = path.join(effectiveInstallDir, ...reqRel.split('/'));
      try {
        const st = fs.lstatSync(diskPath);
        if (st.isSymbolicLink() || !st.isFile() || st.size > MAX_SINGLE_PROVISIONER_FILE_BYTES) {
          cachedMetaSnapshot = null;
          return null;
        }
        totalBytes += st.size;
        if (totalBytes > MAX_TOTAL_PROVISIONER_BYTES) {
          cachedMetaSnapshot = null;
          return null;
        }
        const buf = fs.readFileSync(diskPath);
        const actualHex = crypto.createHash('sha256').update(buf).digest('hex').toUpperCase();
        if (actualHex !== expectedHex) {
          cachedMetaSnapshot = null;
          return null;
        }
        normalizedFiles[reqRel] = actualHex;
      } catch {
        cachedMetaSnapshot = null;
        return null;
      }
    }

    const meta = {
      installDir: effectiveInstallDir,
      protocol,
      version,
      releaseTag,
      catalogVersion,
      installedAtUtc: typeof pj.installedAtUtc === 'string' ? pj.installedAtUtc : '',
      files: normalizedFiles,
    };
    cachedMetaSnapshot = meta;
    return meta;
  }

  function resolveReadOnlyModulePaths() {
    const requiredMods = ['AimReadOnlyCommon.ps1', 'AimDiscovery.ps1', 'AimTrust.ps1'];

    // Tier 1: Installed dir (only when non-reparse, modules exist, and catalog has schemaVersion === 1)
    const tier1LibDir = path.join(effectiveInstallDir, 'lib');
    const tier1CatPath = path.join(effectiveInstallDir, 'trusted-aim-releases.json');
    if (
      isPathHierarchyNonReparse(effectiveInstallDir, { expectDirectory: true }) &&
      isPathHierarchyNonReparse(tier1LibDir, { expectDirectory: true }) &&
      requiredMods.every((m) => isPathHierarchyNonReparse(path.join(tier1LibDir, m), { expectDirectory: false })) &&
      readCatalogFileSafe(tier1CatPath)
    ) {
      return {
        tier: 1,
        installDir: effectiveInstallDir,
        readOnlyLibDir: tier1LibDir,
        authoritativeCatalogPath: tier1CatPath,
        aimReadOnlyCommonPath: path.join(tier1LibDir, 'AimReadOnlyCommon.ps1'),
        aimDiscoveryPath: path.join(tier1LibDir, 'AimDiscovery.ps1'),
        aimTrustPath: path.join(tier1LibDir, 'AimTrust.ps1'),
      };
    }

    // Tier 2: <pluginRoot>\tools\lib-readonly\
    const tier2CatPath = path.join(tier2Dir, 'trusted-aim-releases.json');
    if (
      isPathHierarchyNonReparse(tier2Dir, { expectDirectory: true }) &&
      requiredMods.every((m) => isPathHierarchyNonReparse(path.join(tier2Dir, m), { expectDirectory: false })) &&
      readCatalogFileSafe(tier2CatPath)
    ) {
      return {
        tier: 2,
        installDir: effectiveInstallDir,
        readOnlyLibDir: tier2Dir,
        authoritativeCatalogPath: tier2CatPath,
        aimReadOnlyCommonPath: path.join(tier2Dir, 'AimReadOnlyCommon.ps1'),
        aimDiscoveryPath: path.join(tier2Dir, 'AimDiscovery.ps1'),
        aimTrustPath: path.join(tier2Dir, 'AimTrust.ps1'),
      };
    }

    // Tier 3: <repoRoot>\provisioner\ (or testTrustSourceDir)
    const tier3LibDir = path.join(tier3Dir, 'lib');
    const tier3CatPath = path.join(tier3Dir, 'trusted-aim-releases.json');
    if (
      isPathHierarchyNonReparse(tier3LibDir, { expectDirectory: true }) &&
      requiredMods.every((m) => isPathHierarchyNonReparse(path.join(tier3LibDir, m), { expectDirectory: false })) &&
      readCatalogFileSafe(tier3CatPath)
    ) {
      return {
        tier: 3,
        installDir: effectiveInstallDir,
        readOnlyLibDir: tier3LibDir,
        authoritativeCatalogPath: tier3CatPath,
        aimReadOnlyCommonPath: path.join(tier3LibDir, 'AimReadOnlyCommon.ps1'),
        aimDiscoveryPath: path.join(tier3LibDir, 'AimDiscovery.ps1'),
        aimTrustPath: path.join(tier3LibDir, 'AimTrust.ps1'),
      };
    }

    return null;
  }

  function loadAuthoritativeCatalog() {
    const tier1Cat = readCatalogFileSafe(path.join(effectiveInstallDir, 'trusted-aim-releases.json'));
    if (tier1Cat) return tier1Cat;

    const tier2Cat = readCatalogFileSafe(path.join(tier2Dir, 'trusted-aim-releases.json'));
    if (tier2Cat) return tier2Cat;

    const tier3Cat = readCatalogFileSafe(path.join(tier3Dir, 'trusted-aim-releases.json'));
    if (tier3Cat) return tier3Cat;

    return null;
  }

  function loadPersistedAdvisoryIfNeeded() {
    if (cachedAdvisory) return cachedAdvisory;
    if (advisoryLoadedFromDisk) return null;
    advisoryLoadedFromDisk = true;
    if (!advisoryCachePath) return null;
    const raw = readJsonSafe(advisoryCachePath, null);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
    const checkedAt = Number(raw.checkedAt);
    if (!Number.isFinite(checkedAt) || checkedAt <= 0) return null;
    const latestTag =
      typeof raw.latestTag === 'string' && isValidReleaseTag(raw.latestTag, { testOnlyTrustSource: isTestOnlyMode })
        ? raw.latestTag.trim()
        : null;
    let schemaVersion =
      raw.schemaVersion !== null && raw.schemaVersion !== undefined && Number.isInteger(Number(raw.schemaVersion))
        ? Number(raw.schemaVersion)
        : null;
    let catalog = null;
    if (raw.catalog) {
      try {
        catalog = normalizeCatalog(raw.catalog);
        schemaVersion = 1;
      } catch {
        catalog = null;
      }
    }
    cachedAdvisory = { checkedAt, latestTag, schemaVersion, catalog };
    return cachedAdvisory;
  }

  function persistAdvisory(entry) {
    if (!advisoryCachePath) return;
    try {
      writeAtomicUtf8(advisoryCachePath, JSON.stringify(entry) + '\n');
    } catch {}
  }

  async function checkAdvisoryCatalog({ allowNetwork = true } = {}) {
    const existing = loadPersistedAdvisoryIfNeeded();
    if (existing && Date.now() - existing.checkedAt < ADVISORY_TTL_MS) {
      return existing;
    }

    if (!allowNetwork) {
      if (
        !disableAdvisoryFetch &&
        !isClosed() &&
        !advisoryPromise &&
        typeof fetchFn === 'function' &&
        (!lastAdvisoryFailureAt || Date.now() - lastAdvisoryFailureAt >= ADVISORY_RETRY_COOLDOWN_MS)
      ) {
        checkAdvisoryCatalog({ allowNetwork: true })
          .then((res) => {
            if (res && !isClosed() && typeof bumpSeq === 'function') {
              bumpSeq();
            }
          })
          .catch(() => {});
      }
      return existing;
    }

    if (disableAdvisoryFetch || typeof fetchFn !== 'function') {
      return existing;
    }
    if (advisoryPromise) return advisoryPromise;

    advisoryPromise = (async () => {
      try {
        const headInit = {
          method: 'HEAD',
          redirect: 'manual',
          headers: { 'User-Agent': 'CRB-Sidecar/3.0' },
        };
        if (typeof AbortSignal?.timeout === 'function') {
          headInit.signal = AbortSignal.timeout(3500);
        }
        const headResp = await fetchFn(GITHUB_RELEASES_LATEST_URL, headInit);

        let latestTag = null;
        if (headResp.status >= 300 && headResp.status < 400) {
          const rawLoc =
            typeof headResp.headers?.get === 'function'
              ? headResp.headers.get('location')
              : headResp.headers?.location || '';
          if (!rawLoc || !String(rawLoc).trim()) {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
          let locUrl;
          try {
            locUrl = new URL(String(rawLoc).trim(), GITHUB_RELEASES_LATEST_URL);
          } catch {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
          if (locUrl.protocol !== 'https:' || locUrl.hostname.toLowerCase() !== 'github.com') {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
          const locPath = locUrl.pathname.replace(/\/+$/, '');
          if (/\/releases$/i.test(locPath)) {
            latestTag = null;
          } else {
            const m = locPath.match(/\/releases\/tag\/([^/]+)$/i);
            if (!m) {
              lastAdvisoryFailureAt = Date.now();
              return cachedAdvisory;
            }
            const decodedTag = decodeURIComponent(m[1]).trim();
            if (!isValidReleaseTag(decodedTag, { testOnlyTrustSource: isTestOnlyMode })) {
              lastAdvisoryFailureAt = Date.now();
              return cachedAdvisory;
            }
            latestTag = decodedTag;
          }
        } else if (headResp.status === 404 || headResp.status === 410) {
          latestTag = null;
        } else if (headResp.ok && headResp.url) {
          const finalUrl = new URL(headResp.url);
          const finalPath = finalUrl.pathname.replace(/\/+$/, '');
          const m = finalPath.match(/\/releases\/tag\/([^/]+)$/i);
          if (m) {
            const decodedTag = decodeURIComponent(m[1]).trim();
            if (isValidReleaseTag(decodedTag, { testOnlyTrustSource: isTestOnlyMode })) {
              latestTag = decodedTag;
            }
          }
        } else {
          lastAdvisoryFailureAt = Date.now();
          return cachedAdvisory;
        }

        if (!latestTag) {
          const entry = { checkedAt: Date.now(), latestTag: null, schemaVersion: null, catalog: null };
          cachedAdvisory = entry;
          persistAdvisory(entry);
          return entry;
        }

        const catUrl = `https://github.com/${GITHUB_REPO}/releases/download/${encodeURIComponent(latestTag)}/trusted-aim-releases.json`;
        const catInit = {
          method: 'GET',
          redirect: 'follow',
          headers: { Accept: 'application/json', 'User-Agent': 'CRB-Sidecar/3.0' },
        };
        if (typeof AbortSignal?.timeout === 'function') {
          catInit.signal = AbortSignal.timeout(5000);
        }
        const catResp = await fetchFn(catUrl, catInit);
        if (!catResp.ok) {
          lastAdvisoryFailureAt = Date.now();
          return cachedAdvisory;
        }
        if (catResp.url) {
          const finalHost = new URL(catResp.url).hostname.toLowerCase();
          if (!TRUSTED_GITHUB_HOSTS.has(finalHost)) {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
        }

        let catText;
        if (typeof catResp.arrayBuffer === 'function') {
          const buf = Buffer.from(await catResp.arrayBuffer());
          if (buf.length > MAX_CATALOG_BYTES) {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
          catText = stripBom(buf.toString('utf8'));
        } else {
          catText = stripBom(String(await catResp.text()));
          if (Buffer.byteLength(catText, 'utf8') > MAX_CATALOG_BYTES) {
            lastAdvisoryFailureAt = Date.now();
            return cachedAdvisory;
          }
        }

        const rawCat = JSON.parse(catText);
        if (!rawCat || typeof rawCat !== 'object' || Array.isArray(rawCat)) {
          lastAdvisoryFailureAt = Date.now();
          return cachedAdvisory;
        }
        const rawSchema = Number(rawCat.schemaVersion);
        if (!Number.isInteger(rawSchema) || rawSchema !== 1) {
          const entry = {
            checkedAt: Date.now(),
            latestTag,
            schemaVersion: Number.isInteger(rawSchema) ? rawSchema : null,
            catalog: null,
          };
          cachedAdvisory = entry;
          persistAdvisory(entry);
          return entry;
        }

        const catalog = normalizeCatalog(rawCat);
        const entry = {
          checkedAt: Date.now(),
          latestTag,
          schemaVersion: 1,
          catalog,
        };
        cachedAdvisory = entry;
        persistAdvisory(entry);
        return entry;
      } catch {
        lastAdvisoryFailureAt = Date.now();
        return cachedAdvisory;
      } finally {
        advisoryPromise = null;
      }
    })();

    return advisoryPromise;
  }

  function getEffectiveCatalog() {
    const auth = loadAuthoritativeCatalog();
    const adv = loadPersistedAdvisoryIfNeeded();
    return mergeEffectiveCatalog(auth, adv?.catalog || null);
  }

  return {
    getInstallDir: () => effectiveInstallDir,
    getTier2Dir: () => tier2Dir,
    getTier3Dir: () => tier3Dir,
    getTestTrustSourceDir: () => (testTrustSourceDir ? path.resolve(String(testTrustSourceDir)) : null),
    isTestOnlyTrustSource: () => isTestOnlyMode,
    readInstalledProvisionerMeta,
    invalidateProvisionerMetaCache,
    getCachedInstalledProvisionerMeta: () => cachedMetaSnapshot,
    resolveReadOnlyModulePaths,
    loadAuthoritativeCatalog,
    checkAdvisoryCatalog,
    getCachedAdvisory: () => loadPersistedAdvisoryIfNeeded(),
    waitAdvisoryCheck: () => (advisoryPromise ? advisoryPromise.catch(() => {}) : Promise.resolve()),
    getEffectiveCatalog,
  };
}
