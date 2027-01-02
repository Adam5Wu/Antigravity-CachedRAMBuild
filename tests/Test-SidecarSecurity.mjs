import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import {
  REPO_ROOT,
  getFreeDriveLetters,
  withSubstAllocationLock,
  buildStoredZip,
  createIsolatedFixture,
  seedSyntheticProvisionerInstall,
} from './lib/sidecarFixture.mjs';
import {
  startManager,
  ensureDirSync,
  parseCliArgs,
  resolveTestTrustSourceConfig,
} from '../sidecars/manager/main.mjs';
import { deleteDirectorySafeSync as deleteDirectorySafe } from '../shared/js/fsSafeDelete.mjs';
import {
  normalizeConfig,
  validateAimSource,
  validateCcachePath,
  validateExtraDefaultBuildDirs,
  validatePluginName,
  validateProjectKey,
  validateRootSubfolder,
  validateApplySettings,
  validateTrustRefreshParams,
  validateTrustResolutionParams,
} from '../sidecars/manager/config.mjs';
import {
  hardenDataDirAcls,
  resolveCrbDataDir,
  sanitizeCrbUserKey,
} from '../shared/js/dataDir.mjs';
import { getCrbUserTestsDir, getCurrentCrbUserKey } from '../sidecars/manager/config.mjs';
import { extractLockMetadataFromFile, scanLocks } from '../sidecars/manager/locks.mjs';
import { createActionDispatcher } from '../sidecars/manager/actions/index.mjs';
import {
  ELEVATED_EXIT_CODES,
  KNOWN_PROVISIONER_SWITCHES,
  TEST_ONLY_TRUST_SOURCE_BANNER,
  assertElevatedOk,
  encodeProvisionerWireArgs,
  toPublicElevatedExecPrereq,
  buildSyncBannerLines,
  buildRoutineTrampoline,
  buildBootstrapTrampoline,
  formatElevatedFailure,
} from '../sidecars/manager/elevatedClient.mjs';
import { ELEVATED_EXIT_CODES as SHARED_ELEVATED_EXIT_CODES } from '../shared/js/elevatedClient.mjs';
import {
  createProvisionerCatalog,
  isValidReleaseTag,
  normalizeCatalog,
} from '../sidecars/manager/provisionerCatalog.mjs';
import {
  isSubPath,
  readJsonSafe,
  readRetainedMetaSafe,
  validateTestRunDir,
  writeAtomicUtf8,
  runPowerShellJson,
} from '../sidecars/manager/fsSafe.mjs';
import { createEnvGuard } from '../shared/test/headlessBrowser.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

function getFixedTempRoot() {
  const fixed = (process.env.AGY_TEST_FIXED_TEMP_DIR || '').trim();
  const base = fixed || os.tmpdir();
  fs.mkdirSync(base, { recursive: true });
  return base;
}

registerOrderedTests(test, [
  {
    name: '1. ensureDirSync Windows drive-root & junction guards',
    fn: async () => {
  ensureDirSync('C:\\');
  ensureDirSync('C:/');

  await withSubstAllocationLock(async () => {
    const freeDrives = getFreeDriveLetters();
    const freeDrive = freeDrives[freeDrives.length - 1];
    assert.throws(() => ensureDirSync(`${freeDrive}:\\`), { code: 'ENOENT' });
    assert.throws(() => ensureDirSync(`${freeDrive}:\\sub`), { code: 'ENOENT' });
  });

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-ensuredir-'));
  try {
    const regFile = path.join(tmpRoot, 'file.txt');
    fs.writeFileSync(regFile, 'hello');
    assert.throws(() => ensureDirSync(regFile), { code: 'EEXIST' });
    assert.throws(() => ensureDirSync(path.join(regFile, 'sub')), { code: 'ENOTDIR' });

    const realTarget = path.join(tmpRoot, 'targetDir');
    fs.mkdirSync(realTarget, { recursive: true });
    const validJunction = path.join(tmpRoot, 'validJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJunction, realTarget], { windowsHide: true });
    ensureDirSync(validJunction);

    const missingTarget = path.join(tmpRoot, 'missingTarget');
    fs.mkdirSync(missingTarget, { recursive: true });
    const danglingJunction = path.join(tmpRoot, 'danglingJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', danglingJunction, missingTarget], { windowsHide: true });
    fs.rmdirSync(missingTarget);
    assert.throws(() => ensureDirSync(danglingJunction), { code: 'ENOENT' });

    const nestedDir = path.join(tmpRoot, 'nested', 'dir');
    ensureDirSync(nestedDir);
    assert.equal(fs.statSync(nestedDir).isDirectory(), true);
  } finally {
    deleteDirectorySafe(tmpRoot);
  }
    },
  },

  {
    name: '2. deleteDirectorySafe unit tests: Windows NTFS junctions, dangling junctions, read-only files & root guards',
    fn: () => {
  assert.equal(deleteDirectorySafe(null), false);
  assert.equal(deleteDirectorySafe(undefined), false);
  assert.throws(() => deleteDirectorySafe(''), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('   '), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('C:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:/'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\R:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\.\\R:\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('//?/R:/'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\server\\share\\'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:\\sub\\..'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\R:\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('R:.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\server\\share\\.'), /Refusing to delete/);
  assert.throws(() => deleteDirectorySafe('\\\\?\\UNC\\server\\share\\.'), /Refusing to delete/);

  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-del-safe-'));
  try {
    assert.equal(deleteDirectorySafe(path.join(tmpRoot, 'does-not-exist')), false);

    const targetDir = path.join(tmpRoot, 'targetDir');
    fs.mkdirSync(path.join(targetDir, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(targetDir, 'keep.txt'), 'keep-1');
    fs.writeFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'keep-2');

    const validJ = path.join(tmpRoot, 'validJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJ, targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe(validJ), true);
    assert.throws(() => fs.lstatSync(validJ), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');
    assert.equal(fs.readFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'utf8'), 'keep-2');

    const validJExt = path.join(tmpRoot, 'validJExt');
    execFileSync('cmd', ['/c', 'mklink', '/J', validJExt, targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe('\\\\?\\' + validJExt), true);
    assert.throws(() => fs.lstatSync(validJExt), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');

    const validSubdirExt = path.join(tmpRoot, 'validSubdirExt');
    fs.mkdirSync(path.join(validSubdirExt, 'inner'), { recursive: true });
    fs.writeFileSync(path.join(validSubdirExt, 'inner', 'f.txt'), 'ok');
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(validSubdirExt, 'jInner'), targetDir], { windowsHide: true });
    assert.equal(deleteDirectorySafe('\\\\?\\' + validSubdirExt), true);
    assert.throws(() => fs.lstatSync(validSubdirExt), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');

    const missingDir = path.join(tmpRoot, 'missingTarget');
    fs.mkdirSync(missingDir, { recursive: true });
    const danglingJ = path.join(tmpRoot, 'danglingJ');
    execFileSync('cmd', ['/c', 'mklink', '/J', danglingJ, missingDir], { windowsHide: true });
    fs.rmdirSync(missingDir);
    assert.equal(deleteDirectorySafe(danglingJ), true);
    assert.throws(() => fs.lstatSync(danglingJ), { code: 'ENOENT' });

    const tree = path.join(tmpRoot, 'tree');
    fs.mkdirSync(path.join(tree, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(tree, 'sub', 'a.txt'), 'regular');
    const roFile = path.join(tree, 'sub', 'ro.txt');
    fs.writeFileSync(roFile, 'readonly');
    fs.chmodSync(roFile, 0o444);

    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(tree, 'jValid'), targetDir], { windowsHide: true });
    const missingNested = path.join(tmpRoot, 'missingNested');
    fs.mkdirSync(missingNested, { recursive: true });
    execFileSync('cmd', ['/c', 'mklink', '/J', path.join(tree, 'sub', 'jDang'), missingNested], { windowsHide: true });
    fs.rmdirSync(missingNested);

    assert.equal(deleteDirectorySafe(tree), true);
    assert.throws(() => fs.lstatSync(tree), { code: 'ENOENT' });
    assert.equal(fs.readFileSync(path.join(targetDir, 'keep.txt'), 'utf8'), 'keep-1');
    assert.equal(fs.readFileSync(path.join(targetDir, 'sub', 'keep2.txt'), 'utf8'), 'keep-2');
  } finally {
    deleteDirectorySafe(tmpRoot);
  }
    },
  },

  {
    name: '3. Config validation: ccacheMaxSizeMB, strict booleans, ccachePath, extraDefaultBuildDirs, pluginName & projectKey',
    fn: async () => {
  const fx = await createIsolatedFixture({ mountSubst: false });
  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', freeBytes: 1e9 }],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });

    for (const badMax of [-5, 0, 'abc', 1.5, null, false, '']) {
      const rInstBad = await fx.apiPost('/api/action', {
        action: 'install',
        driveLetter: fx.ramDrive,
        ccacheMaxSizeMB: badMax,
        installCcache: false,
      });
      assert.equal(rInstBad.status, 400, `install must reject ccacheMaxSizeMB=${JSON.stringify(badMax)}`);
      const rAdoptBad = await fx.apiPost('/api/action', {
        action: 'adopt',
        driveLetter: fx.ramDrive,
        ccacheMaxSizeMB: badMax,
      });
      assert.equal(rAdoptBad.status, 400, `adopt must reject ccacheMaxSizeMB=${JSON.stringify(badMax)}`);
    }
    assert.equal(fx.elevRequests.length, 0);

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: {
          rootSubfolder: '',
          ccacheEnabled: true,
          ccacheMaxSizeMB: 2048,
          vmWarmupMinMB: 512,
          vmWarmupTargetMB: 2048,
          lowSpaceWarnPct: 10,
        },
      })
    );
    for (const badMax of ['', null, false, 0, -50, 1.5, 'abc']) {
      const r = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheMaxSizeMB: badMax } });
      assert.equal(r.status, 400);
    }
    for (const field of ['vmWarmupMinMB', 'vmWarmupTargetMB']) {
      for (const badWarmup of ['', null, false, -1, 0, 255, 65537, 1.5, 'abc']) {
        const r = await fx.apiPost('/api/action', { action: 'apply-settings', build: { [field]: badWarmup } });
        assert.equal(r.status, 400, `Expected 400 for invalid ${field}=${JSON.stringify(badWarmup)}`);
      }
    }
    for (const badPct of ['', null, false, 0, -1, 4, 21, 10.5, 'abc']) {
      const r = await fx.apiPost('/api/action', { action: 'apply-settings', build: { lowSpaceWarnPct: badPct } });
      assert.equal(r.status, 400, `Expected 400 for out-of-range/invalid lowSpaceWarnPct=${JSON.stringify(badPct)}`);
    }

    // Strict boolean rejection (string 'false' / 'true' / 1 must be 400)
    for (const badBool of ['false', 'true', 1, 0, null]) {
      assert.throws(() => validateApplySettings({ volume: { dynamic: badBool } }, normalizeConfig({})), { httpStatus: 400 });
      const rBool = await fx.apiPost('/api/action', { action: 'apply-settings', build: { ccacheEnabled: badBool } });
      assert.equal(rBool.status, 400, `Expected 400 for non-boolean ccacheEnabled=${JSON.stringify(badBool)}`);
    }

    // 256..65536 is valid for warmup fields (vmWarmupMinMB <= vmWarmupTargetMB); 5..20 valid for lowSpaceWarnPct
    const rSetMinOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { lowSpaceWarnPct: 5, vmWarmupMinMB: 256, vmWarmupTargetMB: 256 },
    });
    assert.equal(rSetMinOk.status, 200);
    assert.equal(rSetMinOk.json.state.config.build.lowSpaceWarnPct, 5);
    assert.equal(rSetMinOk.json.state.config.build.vmWarmupMinMB, 256);
    assert.equal(rSetMinOk.json.state.config.build.vmWarmupTargetMB, 256);
    const rMinGtTarget = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { vmWarmupMinMB: 1024, vmWarmupTargetMB: 512 },
    });
    assert.equal(rMinGtTarget.status, 400, 'Expected 400 when vmWarmupMinMB > vmWarmupTargetMB');
    const rSetMaxPctOk = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { lowSpaceWarnPct: 20 },
    });
    assert.equal(rSetMaxPctOk.status, 200);
    assert.equal(rSetMaxPctOk.json.state.config.build.lowSpaceWarnPct, 20);

    // normalizeConfig fallbacks (vmWarmupTriggerMB retired per CRB-10)
    const norm = normalizeConfig({
      schemaVersion: 1,
      state: 'dormant',
      ownershipMode: 'managed',
      volume: { driveLetter: null },
      build: { ccacheMaxSizeMB: -9, lowSpaceWarnPct: 4, vmWarmupMinMB: false, vmWarmupTargetMB: 1.5 },
    });
    assert.equal(norm.build.ccacheMaxSizeMB, 2048);
    assert.equal(norm.build.lowSpaceWarnPct, 10);
    assert.equal(norm.build.vmWarmupMinMB, 512);
    assert.equal(norm.build.vmWarmupTargetMB, 2048);
    assert.equal('vmWarmupTriggerMB' in norm.build, false);
    assert.equal(normalizeConfig({ build: { vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048 } }).build.vmWarmupMinMB, 512);
    assert.equal(normalizeConfig({ build: { vmWarmupMinMB: 768, vmWarmupTargetMB: 512 } }).build.vmWarmupMinMB, 512);
    assert.equal(normalizeConfig({ build: { lowSpaceWarnPct: 21 } }).build.lowSpaceWarnPct, 10);
    assert.equal(normalizeConfig({ build: { lowSpaceWarnMB: 512 } }).build.lowSpaceWarnPct, 10);
    assert.equal(normalizeConfig({ build: { lowSpaceWarnPct: 12 } }).build.lowSpaceWarnPct, 12);

    // validateCcachePath guards
    assert.equal(validateCcachePath(''), '');
    const fakeCcacheExe = path.join(fx.root, 'ccache.exe');
    fs.writeFileSync(fakeCcacheExe, 'stub');
    assert.equal(validateCcachePath(fakeCcacheExe), fakeCcacheExe);
    for (const badCc of ['ccache.exe', 'relative\\ccache.exe', 'C:\\Tools\\ccache.cmd', 'C:\\Tools\\a"b\\ccache.exe', '..\\ccache.exe', path.join(fx.root, 'missing-ccache.exe')]) {
      assert.throws(() => validateCcachePath(badCc), { httpStatus: 400 }, `Expected 400 for ccachePath='${badCc}'`);
    }

    // validateExtraDefaultBuildDirs guards
    assert.deepEqual(validateExtraDefaultBuildDirs(['.cache/sub', 'out']), ['.cache\\sub', 'out']);
    for (const badDirs of [['C:\\abs'], ['../escape'], ['a/../../b'], ['bad|dir'], [123], 'not-array']) {
      assert.throws(() => validateExtraDefaultBuildDirs(badDirs), { httpStatus: 400 });
    }

    // validatePluginName & validateProjectKey guards
    assert.equal(validatePluginName('serial-monitor'), 'serial-monitor');
    for (const badPlug of ['.', '..', '...', 'a/b', 'a\\b', '../x', 'a b', '']) {
      assert.throws(() => validatePluginName(badPlug), { httpStatus: 400 }, `Expected 400 for pluginName='${badPlug}'`);
    }
    assert.equal(validateProjectKey('Repo\\feat-1'), 'Repo\\feat-1');
    for (const badKey of ['.', '..', 'Repo\\..', 'Repo\\...', '\\leading', 'C:\\abs', 'Repo\\sub\\extra', '']) {
      assert.throws(() => validateProjectKey(badKey), { httpStatus: 400 }, `Expected 400 for projectKey='${badKey}'`);
    }
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '4. Elevated token stripping, Entra/empty SID & fsSafe helpers',
    fn: async () => {
  // Token/port stripping in public elevatedExec prerequisite
  const stripped = toPublicElevatedExecPrereq({
    ready: true,
    status: 'ready',
    port: 49999,
    token: 'super-secret-token',
    pid: 1234,
    runnerExists: true,
    sidecarRunning: true,
  });
  assert.equal(stripped.ready, true);
  assert.equal(stripped.status, 'ready');
  assert.equal(stripped.runnerExists, true);
  assert.equal('token' in stripped, false, 'Public prereq must never expose elevated-exec token');
  assert.equal('port' in stripped, false, 'Public prereq must never expose elevated-exec port');
  assert.equal('pid' in stripped, false, 'Public prereq must never expose elevated-exec pid');

  // fsSafe atomic write, isSubPath & readJsonSafe
  const tmpSafe = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-fssafe-'));
  try {
    const targetFile = path.join(tmpSafe, 'sub', 'cfg.json');
    writeAtomicUtf8(targetFile, '{"ok":true}\n');
    assert.deepEqual(readJsonSafe(targetFile, null), { ok: true });
    assert.deepEqual(readJsonSafe(path.join(tmpSafe, 'missing.json'), { fallback: 1 }), { fallback: 1 });
    assert.equal(isSubPath(tmpSafe, path.join(tmpSafe, 'sub')), true);
    assert.equal(isSubPath(path.join(tmpSafe, 'sub'), tmpSafe), false);
  } finally {
    deleteDirectorySafe(tmpSafe);
  }

  // Entra ID S-1-12-1-... SID acceptance + fail-fast empty SID before UAC elevation
  const fxEntra = await createIsolatedFixture({ mountSubst: false });
  try {
    const entraSid = 'S-1-12-1-123456789-987654321-111111111-222222222';
    const mgrEntra = await startManager({
      appDataDir: fxEntra.appDataDir,
      elevatedDataDir: fxEntra.elevatedDataDir,
      provisionerInstallDir: fxEntra.provisionerInstallDir,
      sidecarDir: fxEntra.root,
      argv: [],
      disableAdvisoryFetch: true,
      fetchImpl: (url, init) =>
        String(url).startsWith('http://127.0.0.1:')
          ? globalThis.fetch(url, init)
          : Promise.resolve({ ok: false, status: 404 }),
      webPort: 0,
      uiToken: 'entra-tok',
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      skipExplorerRefresh: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      userSid: entraSid,
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20260420', rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: [fxEntra.ramDrive],
        recommendedDriveLetter: fxEntra.ramDrive,
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
      }),
    });
    try {
      const resp = await fetch(`http://127.0.0.1:${mgrEntra.webPort}/api/action`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'entra-tok' },
        body: JSON.stringify({ action: 'install', driveLetter: fxEntra.ramDrive, installCcache: false }),
      });
      assert.equal(resp.status, 200);
      assert.equal(fxEntra.elevRequests.length, 1);
      const sidIdx = fxEntra.elevRequests[0].args.indexOf('-UserSid');
      assert.ok(sidIdx >= 0);
      assert.equal(fxEntra.elevRequests[0].args[sidIdx + 1], entraSid);
    } finally {
      await mgrEntra.close();
    }

    fxEntra.elevRequests.length = 0;
    const mgrEmpty = await startManager({
      appDataDir: path.join(fxEntra.root, 'emptySidAppData'),
      elevatedDataDir: fxEntra.elevatedDataDir,
      provisionerInstallDir: fxEntra.provisionerInstallDir,
      sidecarDir: fxEntra.root,
      argv: [],
      disableAdvisoryFetch: true,
      fetchImpl: (url, init) =>
        String(url).startsWith('http://127.0.0.1:')
          ? globalThis.fetch(url, init)
          : Promise.resolve({ ok: false, status: 404 }),
      webPort: 0,
      uiToken: 'empty-tok',
      skipAclHardening: true,
      useInProcessMutexOnly: true,
      registerSignalHandlers: false,
      disableAutoScan: true,
      userSid: '',
      probeSystem: async () => ({
        aimToolkit: { installed: true, version: '20260420', rebootPending: false },
        aimDisks: [],
        defenderAvailable: false,
        freeDriveLetters: [fxEntra.ramDrive],
        recommendedDriveLetter: fxEntra.ramDrive,
        recommendedSizeGB: 4,
        maxStaticSizeGB: 8,
      }),
    });
    try {
      const postEmpty = async (payload) => {
        const r = await fetch(`http://127.0.0.1:${mgrEmpty.webPort}/api/action`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'empty-tok' },
          body: JSON.stringify(payload),
        });
        return { status: r.status, json: await r.json().catch(() => null) };
      };
      const rInst = await postEmpty({ action: 'install', driveLetter: fxEntra.ramDrive, installCcache: false });
      assert.equal(rInst.status, 500);
      assert.match(rInst.json.error, /SID/i);

      fs.writeFileSync(
        path.join(mgrEmpty.dataDir, 'config.json'),
        JSON.stringify({
          schemaVersion: 1,
          state: 'unmounted',
          ownershipMode: 'managed',
          pendingJob: null,
          volume: { driveLetter: fxEntra.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
          build: { rootSubfolder: '', ccacheMaxSizeMB: 2048 },
        })
      );
      const rMount = await postEmpty({ action: 'mount' });
      assert.equal(rMount.status, 500);
      assert.match(rMount.json.error, /SID/i);

      const rRebuild = await postEmpty({ action: 'apply-settings', volume: { sizeGB: 8, label: 'NEWLBL' }, confirmRebuild: true });
      assert.equal(rRebuild.status, 500);
      assert.match(rRebuild.json.error, /SID/i);
      assert.equal(fxEntra.elevRequests.length, 0, 'Empty SID must fail fast before any elevated-exec UAC call');
    } finally {
      await mgrEmpty.close();
    }
  } finally {
    await fxEntra.cleanup();
  }
    },
  },

  {
    name: '5. Live HTTP secret isolation, UNC/relative path 400 guards & CRB_PS_ARGS_B64 Unicode round-trip',
    fn: async () => {
  const secretToken = 'SUP3R-S3CR3T-BR0K3R-T0K3N-998877';
  const fx = await createIsolatedFixture({ elevToken: secretToken, mountSubst: false });
  try {
    const elevRt = JSON.parse(fs.readFileSync(path.join(fx.elevatedDataDir, 'runtime.json'), 'utf8'));
    const secretPort = String(elevRt.port);

    // Warm cached probe so GET / injects #crb-initial-state
    const rState = await fx.apiPost('/api/state');
    assert.equal(rState.status, 200);
    assert.equal(rState.json.state.prerequisites.elevatedExec.ready, true);

    const htmlRes = await fetch(`http://127.0.0.1:${fx.handle.webPort}/`, {
      headers: { 'x-sidecar-token': fx.uiToken },
    });
    assert.equal(htmlRes.status, 200);
    const htmlText = await htmlRes.text();
    const rStream = await fx.apiPost('/api/stream', { sinceSeq: 0, waitMs: 0 });
    const rRefresh = await fx.apiPost('/api/action', { action: 'refresh' });

    for (const [label, bodyText] of [
      ['GET /', htmlText],
      ['POST /api/state', rState.text],
      ['POST /api/stream', rStream.text],
      ['POST /api/action refresh', rRefresh.text],
    ]) {
      assert.equal(bodyText.includes(secretToken), false, `${label} must not leak elevated broker token`);
      assert.equal(bodyText.includes(secretPort), false, `${label} must not leak elevated broker port (${secretPort})`);
    }

    // Reject UNC localInstallerPath & relative ccachePath via /api/action
    const rUnc = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      localInstallerPath: '//server/share/aim.zip',
      installCcache: false,
    });
    assert.equal(rUnc.status, 400, `Expected 400 for UNC localInstallerPath, got ${rUnc.status}`);

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 1024 },
      })
    );
    const rRelCc = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      build: { ccachePath: '..\\..\\ccache.exe' },
    });
    assert.equal(rRelCc.status, 400, `Expected 400 for relative ccachePath, got ${rRelCc.status}`);

    // CRB_PS_ARGS_B64 Unicode round-trip with U+2019 typographic apostrophe ("Adam’s Repo")
    const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
    const toolsDir = path.join(REPO_ROOT, 'tools');
    const unicodeTarget = path.join(fx.root, 'unicode_cfg.json');
    const expectedPayload = JSON.stringify({ note: 'Adam\u2019s Repo' }, null, 2) + '\n';
    await runPowerShellJson(
      'config-rmw.ps1',
      { toolsDir, configPath: unicodeTarget, content: expectedPayload },
      { psDir, dataDir: fx.handle.dataDir, timeoutMs: 25000 }
    );
    const actualWritten = fs.readFileSync(unicodeTarget, 'utf8');
    assert.equal(actualWritten, expectedPayload, 'CRB_PS_ARGS_B64 must preserve U+2019 typographic apostrophe verbatim');
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '6. config/security validators: validateAimSource, validateTrustRefreshParams, allowUnpinnedInstaller & UNC ordering',
    fn: async () => {
  // 6a. validateAimSource
  assert.equal(validateAimSource(undefined), 'pinned');
  assert.equal(validateAimSource(undefined, 'local'), 'local');
  assert.equal(validateAimSource('pinned'), 'pinned');
  assert.equal(validateAimSource('latest'), 'latest');
  assert.equal(validateAimSource('local'), 'local');
  for (const badSrc of [null, 123, '', 'custom', 'PINNED']) {
    assert.throws(() => validateAimSource(badSrc), { httpStatus: 400 }, `Expected 400 for aimSource=${JSON.stringify(badSrc)}`);
  }

  // 6b. validateTrustRefreshParams
  assert.deepEqual(validateTrustRefreshParams({}), { refreshTrustedAimHashes: false, expectedInstalledDigest: '' });
  const lower64 = 'a1b2c3d4'.repeat(8);
  assert.deepEqual(
    validateTrustRefreshParams({ refreshTrustedAimHashes: true, expectedInstalledDigest: ` ${lower64} ` }),
    { refreshTrustedAimHashes: true, expectedInstalledDigest: lower64.toUpperCase() }
  );
  for (const badBool of ['true', 1, 0, null]) {
    assert.throws(() => validateTrustRefreshParams({ refreshTrustedAimHashes: badBool }), { httpStatus: 400 });
  }
  for (const badDig of [undefined, null, '', 'abc', 'g'.repeat(64), 'a'.repeat(63), 123]) {
    assert.throws(
      () => validateTrustRefreshParams({ refreshTrustedAimHashes: true, expectedInstalledDigest: badDig }),
      { httpStatus: 400 },
      `Expected 400 for refresh=true with digest=${JSON.stringify(badDig)}`
    );
  }
  assert.throws(
    () => validateTrustRefreshParams({ refreshTrustedAimHashes: false, expectedInstalledDigest: lower64 }),
    { httpStatus: 400 }
  );

  // 6b-2. validateTrustResolutionParams
  assert.equal(validateTrustResolutionParams({}).resolution, '');
  assert.equal(validateTrustResolutionParams({ aimTrustResolution: 'clean_reinstall_pinned', confirmCleanReinstall: true }).resolution, 'clean_reinstall_pinned');
  assert.equal(
    validateTrustResolutionParams({
      aimTrustResolution: 'clean_reinstall_latest',
      confirmCleanReinstall: true,
      allowUnpinnedInstaller: true,
    }).resolution,
    'clean_reinstall_latest'
  );
  assert.throws(() => validateTrustResolutionParams({ aimTrustResolution: 'bad_res' }), { httpStatus: 400 });
  assert.throws(() => validateTrustResolutionParams({ aimTrustResolution: 'clean_reinstall_pinned', confirmCleanReinstall: false }), { httpStatus: 400 });
  assert.throws(() => validateTrustResolutionParams({ aimTrustResolution: 'clean_reinstall_latest', confirmCleanReinstall: true, allowUnpinnedInstaller: false }), { httpStatus: 400 });
  assert.throws(() => validateTrustResolutionParams({ aimTrustResolution: 'clean_uninstall', confirmCleanReinstall: 'true' }), { httpStatus: 400 });
  assert.throws(
    () => validateTrustResolutionParams({
      aimTrustResolution: 'clean_reinstall_pinned',
      confirmCleanReinstall: true,
      refreshTrustedAimHashes: true,
      expectedInstalledDigest: lower64,
    }),
    { httpStatus: 400 }
  );

  // 6c. normalizeConfig drops legacy pendingPostRebootMount.allowUnpinnedAim
  const norm = normalizeConfig({
    state: 'reboot_required',
    pendingPostRebootMount: {
      driveLetter: 'r',
      sizeGB: 4,
      dynamic: true,
      blockSizeExp: 17,
      label: 'RAMBUILD',
      defenderExclusion: false,
      allowUnpinnedAim: true,
    },
  });
  assert.equal('allowUnpinnedAim' in norm.pendingPostRebootMount, false);

  // 6d. HTTP /api/action install security guards: UNC ahead of aimSource/allowUnpinnedInstaller, strict booleans, aimSource conflicts
  const fx = await createIsolatedFixture({ mountSubst: false });
  try {
    fx.setProbeState({
      aimToolkit: {
        installed: true,
        version: '20260420',
        rebootPending: false,
        trust: {
          status: 'signature_invalid',
          installedVersion: '20260420',
          manifestSha256: 'A'.repeat(64),
          signatureErrors: ['Tampered aim_ll.exe'],
          changedFiles: [],
        },
      },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });

    // UNC rejection runs ahead of aimSource conflicts and allowUnpinnedInstaller type checks
    const rUncFirst = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      aimSource: 'pinned',
      localInstallerPath: '\\\\server\\share\\AIMtk.zip',
      allowUnpinnedInstaller: 'true',
      installCcache: false,
    });
    assert.equal(rUncFirst.status, 400);
    assert.match(rUncFirst.json.error, /UNC/i);

    for (const badAllow of ['true', 'false', 1, 0, null]) {
      const rBadAllow = await fx.apiPost('/api/action', {
        action: 'install',
        driveLetter: fx.ramDrive,
        allowUnpinnedInstaller: badAllow,
        installCcache: false,
      });
      assert.equal(rBadAllow.status, 400);
    }

    const rPinWithLocal = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      aimSource: 'pinned',
      localInstallerPath: 'C:\\Temp\\AIMtk.zip',
      installCcache: false,
    });
    assert.equal(rPinWithLocal.status, 400);

    const rLocalEmpty = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      aimSource: 'local',
      localInstallerPath: '   ',
      installCcache: false,
    });
    assert.equal(rLocalEmpty.status, 400);

    // install reusing existing AIM fails closed (409) when signature_invalid and offers Clean Re-install only (never trust_current)
    const rSigBad = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
    });
    assert.equal(rSigBad.status, 409);
    assert.match(rSigBad.json.error, /Authenticode/i);
    assert.equal(rSigBad.json.resolutionPlan?.scenario, 'signature_invalid');
    assert.equal(rSigBad.json.resolutionPlan.options.some((o) => o.id === 'trust_current'), false);
    assert.equal(rSigBad.json.resolutionPlan.options.some((o) => o.id === 'clean_reinstall_pinned'), true);
    assert.equal(fx.elevRequests.length, 0);
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '7. R4 & R6 security guards: server-side stagingDir authority, migrationMode validation, browse-aim-installer 400/UNC & Unicode CRB_PS_ARGS_B64',
    fn: async () => {
  const verifiedTrust = {
    status: 'verified',
    installedVersion: '20260420',
    recordedVersion: '20260420',
    manifestSha256: 'A'.repeat(64),
    recordedManifestSha256: 'A'.repeat(64),
    signatureErrors: [],
    changedFiles: [],
  };

  let lastBrowseArgs = null;
  const serverStagingDir = 'C:\\ServerAuthoritative\\staging';
  const fx = await createIsolatedFixture({
    mountSubst: true,
    inspectAimCab: async () => ({ version: '20260420' }),
    probeMigration: async () => ({
      userDataBytes: 4096,
      hasUserData: true,
      neededMB: 513,
      directMoveNeededMB: 513,
      estimatedWriteMB: 1,
      freeCommitMB: 8192,
      totalPhysMB: 8192,
      vmDynamicMemoryEnabled: false,
      maxMemoryMB: 0,
      potentialHeadroomMB: 8192,
      tempRamDriveLetter: 'Z',
      fitsInNewSize: true,
      inRamEligible: false,
      inRamReason: 'Simulated low commit for in-ram',
      needsVmWarmup: false,
      directMoveEligible: true,
      onDisk: {
        eligible: true,
        stagingBase: serverStagingDir,
        stagingDrive: 'C:\\',
        freeBytes: 50 * 1024 * 1024 * 1024,
        estimatedWriteMB: 1,
        reason: '',
      },
    }),
    browseAimInstaller: async (pickerArgs) => {
      lastBrowseArgs = pickerArgs;
      return { ok: true, cancelled: false, path: 'C:\\Temp\\Adam\u2019s \u6d4b\u8bd5\\AIMtk.zip' };
    },
  });

  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' }],
      defenderAvailable: false,
      freeDriveLetters: [],
      recommendedDriveLetter: fx.ramDrive,
    });

    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
      })
    );

    // 7a. Server-side stagingDir authority: client-supplied stagingDir is ignored in apply-settings
    const evilStagingDir = '\\\\evil-server\\share\\drop';
    const rReb = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { sizeGB: 8 },
      confirmRebuild: true,
      migrationMode: 'on-disk',
      preserveData: true,
      stagingDir: evilStagingDir,
    });
    assert.equal(rReb.status, 200);
    const rebuildArgs = fx.elevRequests.at(-1).args;
    const stageIdx = rebuildArgs.indexOf('-StagingDir');
    assert.ok(stageIdx >= 0, 'Expected -StagingDir in Rebuild args');
    assert.equal(rebuildArgs[stageIdx + 1], serverStagingDir, 'Server must ignore client-supplied stagingDir');
    assert.equal(rebuildArgs.includes(evilStagingDir), false);

    // Server-side stagingDir authority on update-aim + rejection of migrationMode / preserveData
    const rUpdInRam = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      migrationMode: 'in-ram',
    });
    assert.equal(rUpdInRam.status, 400);

    const localPkg = path.join(fx.root, 'local_aim.zip');
    fs.writeFileSync(localPkg, buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-sec') }]));
    const rUpdOnDiskReject = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      migrationMode: 'on-disk',
      preserveData: true,
      stagingDir: evilStagingDir,
    });
    assert.equal(rUpdOnDiskReject.status, 400, 'update-aim must reject migrationMode: on-disk / preserveData: true with HTTP 400');

    const rUpdNoneOk = await fx.apiPost('/api/action', {
      action: 'update-aim',
      updateAim: true,
      aimSource: 'local',
      localInstallerPath: localPkg,
      allowUnpinnedInstaller: true,
      migrationMode: 'none',
      preserveData: false,
      stagingDir: evilStagingDir,
    });
    assert.equal(rUpdNoneOk.status, 200);
    const updArgs = fx.elevRequests.at(-1).args;
    const updModeIdx = updArgs.indexOf('-MigrationMode');
    assert.ok(updModeIdx >= 0);
    assert.equal(updArgs[updModeIdx + 1], 'None', 'Q4: driver upgrade must skip OnDisk staging (-MigrationMode None)');
    assert.equal(updArgs.includes('-StagingDir'), false, 'Q4: driver upgrade must not pass -StagingDir');
    assert.equal(updArgs.includes(evilStagingDir), false);

    // Invalid migrationMode / boolean guards
    assert.equal(
      (await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 6 }, confirmRebuild: true, migrationMode: 'bogus' })).status,
      400
    );
    assert.equal(
      (await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 6 }, confirmRebuild: true, preserveData: 'true' })).status,
      400
    );
    assert.equal(
      (await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 6 }, confirmRebuild: true, dismountOtherAimDisks: 'false' })).status,
      400
    );

    // 7b. POST /api/browse-aim-installer validation: non-string, control chars -> 400; UNC stripped -> initialDir ''
    for (const badBody of [{ currentPath: 123 }, { currentPath: true }, { currentPath: 'C:\\Temp\\bad\x00.zip' }, { currentPath: 'C:\\Temp\\bad\n.zip' }, { currentPath: 'C:\\Temp\\bad\r.zip' }]) {
      const rBad = await fx.apiPost('/api/browse-aim-installer', badBody);
      assert.equal(rBad.status, 400, `Expected 400 for browse payload ${JSON.stringify(badBody)}`);
    }

    lastBrowseArgs = null;
    const rUncBrowse = await fx.apiPost('/api/browse-aim-installer', { currentPath: '\\\\fileserver\\share\\AIMtk.zip' });
    assert.equal(rUncBrowse.status, 200);
    assert.equal(lastBrowseArgs?.initialDir, '', 'UNC currentPath must be stripped to empty initialDir');
    assert.equal(rUncBrowse.json.path, 'C:\\Temp\\Adam\u2019s \u6d4b\u8bd5\\AIMtk.zip');

    const localSubDir = path.join(fx.root, 'local\u2019s \u6d4b\u8bd5');
    fs.mkdirSync(localSubDir, { recursive: true });
    const localFileInSub = path.join(localSubDir, 'pkg.zip');
    fs.writeFileSync(localFileInSub, 'zip');
    lastBrowseArgs = null;
    const rLocalBrowse = await fx.apiPost('/api/browse-aim-installer', { currentPath: localFileInSub });
    assert.equal(rLocalBrowse.status, 200);
    assert.equal(lastBrowseArgs?.initialDir, localSubDir, 'Valid local file currentPath must resolve to parent directory');

    // 7c. ps/browse-file.ps1 UNC initialDir guard & UTF-8 CRB_PS_ARGS_B64 Unicode round-trip
    const browsePsPath = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps', 'browse-file.ps1');
    const browsePsText = fs.readFileSync(browsePsPath, 'utf8').replace(/^\uFEFF/, '');
    assert.match(browsePsText, /\[Console\]::OutputEncoding\s*=\s*\[System\.Text\.UTF8Encoding\]::new\(\$false\)/);
    assert.match(browsePsText, /TopMost\s*=\s*\$true/);
    assert.match(browsePsText, /CheckFileExists\s*=\s*\$true/);
    assert.match(browsePsText, /DereferenceLinks\s*=\s*\$true/);
    assert.match(browsePsText, /Multiselect\s*=\s*\$false/);

    // Execute the exact arg-parsing & UNC-filtering preamble from browse-file.ps1 (before WinForms UI) with CRB_PS_ARGS_B64
    const preambleEnd = browsePsText.indexOf('Add-Type -AssemblyName System.Windows.Forms');
    assert.ok(preambleEnd > 0, 'Expected WinForms Add-Type marker in browse-file.ps1');
    const psCommonPath = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps', '_ps-common.ps1');
    const psCommonSingleQuoted = `'${psCommonPath.replace(/'/g, "''")}'`;
    const preambleSlice = browsePsText
      .slice(0, preambleEnd)
      .replace(/^#Requires[^\r\n]*\r?\n/i, '')
      .replace(/^\s*\.\s+[^\r\n]*_ps-common\.ps1[^\r\n]*$/gim, `. ${psCommonSingleQuoted}`);
    const preambleFnBody = `${preambleSlice}\n[ordered]@{ title=$title; filter=$filter; resolvedInitialDir=$resolvedInitialDir }`;
    const b64Payload = (obj) => Buffer.from(JSON.stringify(obj), 'utf8').toString('base64');

    const batchedBrowseCmd = `
      [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
      function Invoke-BrowsePreamble([string]$b64) {
        $env:CRB_PS_ARGS_B64 = $b64
        ${preambleFnBody}
      }
      @((Invoke-BrowsePreamble $env:CRB_TEST_BROWSE_1), (Invoke-BrowsePreamble $env:CRB_TEST_BROWSE_2)) | ConvertTo-Json -Compress
    `;
    const [uncParsed, unicodeParsed] = JSON.parse(
      execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', batchedBrowseCmd], {
        encoding: 'utf8',
        env: {
          ...process.env,
          CRB_TEST_BROWSE_1: b64Payload({ title: 'Pick \u2019 \u6d4b\u8bd5', initialDir: '\\\\unc-host\\share\\dir' }),
          CRB_TEST_BROWSE_2: b64Payload({ title: 'Select', initialDir: localSubDir }),
        },
        windowsHide: true,
      }).trim()
    );
    assert.equal(uncParsed.title, 'Pick \u2019 \u6d4b\u8bd5');
    assert.equal(uncParsed.resolvedInitialDir.startsWith('\\\\'), false, 'browse-file.ps1 must never resolve initialDir to a UNC path');
    assert.equal(unicodeParsed.resolvedInitialDir, localSubDir, 'browse-file.ps1 must preserve UTF-8/Unicode local initialDir via CRB_PS_ARGS_B64');
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '8. v3.0.0 Trust Model: ScriptText/targetMeta null, Click-1 banners, parseCliArgs/test-trust-source.json, URL/tag rejection & readInstalledProvisionerMeta integrity',
    fn: async () => {
  // 8a. Broker wire contract (mode: ScriptText, targetMeta: null), Click-1 banners & -TestOnlyTrustSource isolation
  const fx = await createIsolatedFixture({
    mountSubst: false,
    installedProvisioner: false,
    testTrustSourceDir: path.join(REPO_ROOT, 'provisioner'),
    testProvisionerInstallDir: 'C:\\Temp\\TestOnlyProv',
    testOnlyTrustSource: true,
  });
  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const r = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
    });
    assert.equal(r.status, 200);
    assert.equal(fx.elevRequests.length, 1);
    const req = fx.elevRequests[0];
    assert.equal(req.mode, 'ScriptText');
    assert.equal(req.targetMeta, null);
    assert.ok(req.reason.startsWith(TEST_ONLY_TRUST_SOURCE_BANNER));
    assert.match(req.reason, /\[Provisioner Sync: bootstrap -> v/);
    assert.match(req.script, /-Action InstallSelf -InstallDir 'C:\\Temp\\TestOnlyProv' -TestOnlyTrustSource/);
    assert.match(req.script, /-TestOnlyTrustSource @p/);
  } finally {
    await fx.cleanup();
  }

  assert.deepEqual(
    buildSyncBannerLines({ mode: 'self_update_required', protocolAlignment: true }, { version: '4.0.0' }, { sidecarVersion: '3.0.0' }),
    ['[Provisioner Protocol Alignment: v4.0.0 -> v3.0.0]']
  );
  assert.deepEqual(
    buildSyncBannerLines({ mode: 'self_update_required', protocolAlignment: false }, { version: '3.0.0' }, { sidecarVersion: '3.0.0' }),
    ['[Mandatory Provisioner/Catalog Sync]']
  );
  assert.deepEqual(
    buildSyncBannerLines({ mode: 'self_update_optional' }, { version: '3.0.0' }, { sidecarVersion: '3.0.0' }),
    ['[Provisioner Sync: v3.0.0 -> latest]']
  );
  const prodBootScript = buildBootstrapTrampoline({
    installDir: 'C:\\Program Files\\CachedRamBuild',
    sidecarVersion: '3.0.0',
    expectedProtocol: 1,
  });
  assert.ok(prodBootScript.split('\n').length <= 160, 'Production bootstrap trampoline must remain compact & human-auditable');
  assert.match(prodBootScript, /-ReleaseTag \$tag/);
  assert.equal(KNOWN_PROVISIONER_SWITCHES.has('RegisterBootHook'), true, 'KNOWN_PROVISIONER_SWITCHES must include RegisterBootHook');
  assert.deepEqual(
    encodeProvisionerWireArgs(['-Action', 'InitVolumeAcl', '-DriveLetter', 'R', '-RegisterBootHook']),
    ['-Action', 'InitVolumeAcl', '-DriveLetter', 'R', '-RegisterBootHook=true']
  );
  const routineScript = buildRoutineTrampoline({
    installDir: 'C:\\Program Files\\CachedRamBuild',
    syncPlan: { mode: 'self_update_optional', bestEffort: true, targetTag: null },
    expectedProtocol: 1,
  });
  assert.ok(routineScript.split('\n').length <= 15, 'Routine trampoline must remain compact');

  // 8b. parseCliArgs(argv) & test-trust-source.json fallback (never process.env)
  const envGuard = createEnvGuard(['CRB_TEST_TRUST_SOURCE_DIR', 'CRB_TEST_PROVISIONER_INSTALL_DIR']);
  const tmpSec = fs.mkdtempSync(path.join(getFixedTempRoot(), 'crb-sec-v3-'));
  try {
    process.env.CRB_TEST_TRUST_SOURCE_DIR = 'C:\\Evil\\EnvTrust';
    process.env.CRB_TEST_PROVISIONER_INSTALL_DIR = 'C:\\Evil\\EnvInst';

    assert.deepEqual(parseCliArgs([]), { testTrustSourceDir: null, testProvisionerInstallDir: null });
    assert.deepEqual(
      parseCliArgs(['--test-trust-source-dir', 'C:\\Repo\\provisioner', '--test-provisioner-install-dir=C:\\Local\\TestProv']),
      { testTrustSourceDir: 'C:\\Repo\\provisioner', testProvisionerInstallDir: 'C:\\Local\\TestProv' }
    );

    const fbSidecarDir = path.join(tmpSec, 'sidecarDir');
    fs.mkdirSync(fbSidecarDir, { recursive: true });
    assert.deepEqual(
      resolveTestTrustSourceConfig([], { sidecarDir: fbSidecarDir }),
      { testTrustSourceDir: null, testProvisionerInstallDir: null },
      'process.env CRB_TEST_* must be ignored'
    );

    fs.writeFileSync(
      path.join(fbSidecarDir, 'test-trust-source.json'),
      JSON.stringify({ testTrustSourceDir: 'C:\\Fallback\\prov', testProvisionerInstallDir: 'C:\\Fallback\\inst' })
    );
    assert.deepEqual(
      resolveTestTrustSourceConfig([], { sidecarDir: fbSidecarDir }),
      { testTrustSourceDir: 'C:\\Fallback\\prov', testProvisionerInstallDir: 'C:\\Fallback\\inst' }
    );
    assert.deepEqual(
      resolveTestTrustSourceConfig(['--test-trust-source-dir', 'C:\\Cli\\prov'], { sidecarDir: fbSidecarDir }),
      { testTrustSourceDir: 'C:\\Cli\\prov', testProvisionerInstallDir: null },
      'CLI args must take precedence over test-trust-source.json fallback'
    );

    // 8c. Reject arbitrary URLs, invalid release tags & untrusted advisory redirects
    assert.equal(isValidReleaseTag('v3.0.0'), true);
    assert.equal(isValidReleaseTag('v10.12.3'), true);
    assert.equal(isValidReleaseTag('v3.0.0-rc.1'), false, 'Pre-release tags must be rejected outside -TestOnlyTrustSource');
    assert.equal(isValidReleaseTag('v3.0.0-rc.1', { testOnlyTrustSource: true }), true);
    for (const badTag of ['3.0.0', 'v3.0', 'v3.0.0-alpha', 'v3.0.0+build', '../v3.0.0']) {
      assert.equal(isValidReleaseTag(badTag, { testOnlyTrustSource: true }), false);
    }

    const baseCat = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8'));
    for (const badUrl of [
      'http://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip',
      'https://evil.example/project/aim-toolkit/20260420/AIMtk.zip',
      'file:///C:/Temp/AIMtk.zip',
    ]) {
      const badCat = structuredClone(baseCat);
      badCat.releases['20260420'].url = badUrl;
      assert.throws(() => normalizeCatalog(badCat), /invalid url/i);
    }

    // checkAdvisoryCatalog: 302 -> .../releases returns latestTag: null; untrusted host / HTTP downgrade / bad tag rejected
    let advMockMode = 'no_releases';
    const advTestCat = createProvisionerCatalog({
      dataDir: path.join(tmpSec, 'advData'),
      installDir: path.join(tmpSec, 'missingInst'),
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: false,
      fetchFn: async () => {
        if (advMockMode === 'no_releases') {
          return { status: 302, headers: new Headers({ location: 'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases' }) };
        }
        if (advMockMode === 'evil_host') {
          return { status: 302, headers: new Headers({ location: 'https://evil.example/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0' }) };
        }
        if (advMockMode === 'http_downgrade') {
          return { status: 302, headers: new Headers({ location: 'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0' }) };
        }
        return { status: 302, headers: new Headers({ location: 'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0-alpha' }) };
      },
    });
    const rNoRel = await advTestCat.checkAdvisoryCatalog({ allowNetwork: true });
    assert.equal(rNoRel.latestTag, null);

    // Clear disk cache and test rejection modes
    for (const mode of ['evil_host', 'http_downgrade', 'bad_tag']) {
      fs.rmSync(path.join(tmpSec, 'advData', 'advisory-catalog.json'), { force: true });
      advMockMode = mode;
      const catReject = createProvisionerCatalog({
        dataDir: path.join(tmpSec, `advData_${mode}`),
        installDir: path.join(tmpSec, 'missingInst'),
        provisionerDir: path.join(REPO_ROOT, 'provisioner'),
        disableAdvisoryFetch: false,
        fetchFn: async () => {
          if (mode === 'evil_host') return { status: 302, headers: new Headers({ location: 'https://evil.example/releases/tag/v3.1.0' }) };
          if (mode === 'http_downgrade') return { status: 302, headers: new Headers({ location: 'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0' }) };
          return { status: 302, headers: new Headers({ location: 'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/tag/v3.1.0-alpha' }) };
        },
      });
      const resReject = await catReject.checkAdvisoryCatalog({ allowNetwork: true });
      assert.equal(resReject, null, `checkAdvisoryCatalog must reject ${mode}`);
    }

    // 8d. readInstalledProvisionerMeta() corruption, stray-file & junction reparse checks
    const metaRoot = path.join(tmpSec, 'metaInst');
    seedSyntheticProvisionerInstall(metaRoot);
    const metaCat = createProvisionerCatalog({
      dataDir: path.join(tmpSec, 'metaData'),
      installDir: metaRoot,
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: true,
    });
    assert.equal(metaCat.readInstalledProvisionerMeta()?.version, '3.0.0');

    // Stray .ps1 in lib/ -> null
    const strayFile = path.join(metaRoot, 'lib', 'EvilExtra.ps1');
    fs.writeFileSync(strayFile, '# stray');
    metaCat.invalidateProvisionerMetaCache();
    assert.equal(metaCat.readInstalledProvisionerMeta(), null, 'Stray .ps1 in lib/ must invalidate installed meta');
    fs.rmSync(strayFile, { force: true });

    // Tampered file hash -> null
    const targetPs1 = path.join(metaRoot, 'Elevated-AimProvisioner.ps1');
    const origBytes = fs.readFileSync(targetPs1);
    fs.writeFileSync(targetPs1, Buffer.concat([origBytes, Buffer.from('\n# tampered')]));
    metaCat.invalidateProvisionerMetaCache();
    assert.equal(metaCat.readInstalledProvisionerMeta(), null, 'Tampered script hash must invalidate installed meta');
    fs.writeFileSync(targetPs1, origBytes);
    assert.equal(metaCat.readInstalledProvisionerMeta()?.version, '3.0.0');

    // Junction reparse point on installDir -> null
    const juncInst = path.join(tmpSec, 'metaInstJunction');
    execFileSync('cmd', ['/c', 'mklink', '/J', juncInst, metaRoot], { windowsHide: true });
    const juncCat = createProvisionerCatalog({
      dataDir: path.join(tmpSec, 'metaDataJ'),
      installDir: juncInst,
      provisionerDir: path.join(REPO_ROOT, 'provisioner'),
      disableAdvisoryFetch: true,
    });
    assert.equal(juncCat.readInstalledProvisionerMeta(), null, 'Reparse point installDir must return null');
    try { fs.rmdirSync(juncInst); } catch {}

    // 8e. Test-CrbAdminDir [int64] bitmask regression against GenericRead (0x80000000 / icacls (GR)) & GenericWrite ((GW))
    const fnStart = prodBootScript.indexOf('function Test-CrbAdminDir');
    const fnEnd = prodBootScript.indexOf('$stageBase = $env:TEMP');
    assert.ok(fnStart >= 0 && fnEnd > fnStart, 'Expected Test-CrbAdminDir in buildBootstrapTrampoline');
    const testCrbAdminDirFn = prodBootScript.slice(fnStart, fnEnd);

    const grDir = path.join(tmpSec, 'acl_gr');
    const gwDir = path.join(tmpSec, 'acl_gw');
    fs.mkdirSync(grDir, { recursive: true });
    fs.mkdirSync(gwDir, { recursive: true });
    execFileSync('icacls', [grDir, '/grant', '*S-1-5-32-545:(OI)(CI)(IO)(GR)'], { windowsHide: true });
    execFileSync('icacls', [gwDir, '/grant', '*S-1-5-32-545:(OI)(CI)(IO)(GW)'], { windowsHide: true });

    const aceCheckMatch = testCrbAdminDirFn.match(/if\s*\((\$r\.AccessControlType\s*-eq\s*'Allow'[\s\S]*?)\)\s*\{\s*return\s+\$false\s*\}/);
    assert.ok(aceCheckMatch, 'Expected ACE bitmask condition inside Test-CrbAdminDir');
    const aceMaskMatch = testCrbAdminDirFn.match(/\$mask\s*=\s*([^\r\n;]+)/);
    assert.ok(aceMaskMatch, 'Expected $mask definition inside Test-CrbAdminDir');

    const psAclScript = `
      $ErrorActionPreference = 'Stop'
      ${testCrbAdminDirFn}
      $grDir = '${grDir.replace(/'/g, "''")}'
      $gwDir = '${gwDir.replace(/'/g, "''")}'
      $grRes = Test-CrbAdminDir $grDir
      $gwRes = Test-CrbAdminDir $gwDir
      $adm = @('S-1-5-32-544', 'S-1-5-18')
      $mask = ${aceMaskMatch[1]}
      $grAcl = [System.IO.Directory]::GetAccessControl($grDir, [System.Security.AccessControl.AccessControlSections]::Access)
      $grUsersAce = @($grAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })[0]
      $grIsWriteBlocked = $false
      foreach ($r in @($grUsersAce)) { if (${aceCheckMatch[1]}) { $grIsWriteBlocked = $true } }
      $gwAcl = [System.IO.Directory]::GetAccessControl($gwDir, [System.Security.AccessControl.AccessControlSections]::Access)
      $gwUsersAce = @($gwAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })[0]
      $gwIsWriteBlocked = $false
      foreach ($r in @($gwUsersAce)) { if (${aceCheckMatch[1]}) { $gwIsWriteBlocked = $true } }
      [ordered]@{
        grResType = ($grRes -is [bool])
        gwRes = [bool]$gwRes
        grSignedNeg = ([int]$grUsersAce.FileSystemRights -lt 0)
        grIsWriteBlocked = $grIsWriteBlocked
        gwIsWriteBlocked = $gwIsWriteBlocked
      } | ConvertTo-Json -Compress
    `;
    const aclOut = JSON.parse(
      execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psAclScript], {
        encoding: 'utf8',
        windowsHide: true,
      }).trim()
    );
    assert.equal(aclOut.grResType, true, 'Test-CrbAdminDir must evaluate to boolean without UInt32 overflow on GenericRead (0x80000000)');
    assert.equal(aclOut.gwRes, false, 'Test-CrbAdminDir must return false on GenericWrite');
    assert.equal(aclOut.grSignedNeg, true, 'icacls (GR) must produce 0x80000000 sign-bit ACE');
    assert.equal(aclOut.grIsWriteBlocked, false, 'GenericRead (0x80000000) must NOT match write ACE mask');
    assert.equal(aclOut.gwIsWriteBlocked, true, 'GenericWrite (0x40000000) MUST match write ACE mask');

    // 8f. buildBootstrapTrampoline $pd (Traverse,ReadAttributes for Users) vs $stageBase (SYSTEM + Administrators only)
    const pdStart = prodBootScript.indexOf('$pd = Join-Path');
    const stageAclStart = prodBootScript.indexOf('if (-not [System.IO.Directory]::Exists($stageBase))');
    const stageDirStart = prodBootScript.indexOf('$stageDir = Join-Path $stageBase');
    assert.ok(pdStart >= 0 && stageAclStart > pdStart && stageDirStart > stageAclStart, 'Expected $pd and $stageBase ACL blocks in buildBootstrapTrampoline');
    const pdBlock = prodBootScript.slice(pdStart, stageAclStart);
    const stageBlock = prodBootScript.slice(stageAclStart, stageDirStart);
    assert.match(pdBlock, /S-1-5-32-545.*Traverse,ReadAttributes.*'None'.*'None'.*'Allow'/);
    assert.equal(stageBlock.includes('S-1-5-32-545'), false, '$stageBase must strictly exclude S-1-5-32-545 (SYSTEM + Administrators only)');

    const pdCheckDir = path.join(tmpSec, 'pd_acl_check');
    const stageCheckDir = path.join(pdCheckDir, 'stage');
    fs.mkdirSync(stageCheckDir, { recursive: true });
    const pdBlockSafe = pdBlock
      .replace(/\$pd\s*=\s*[^\r\n]+/, `$pd = '${pdCheckDir.replace(/'/g, "''")}'`)
      .replace(/\$stageBase\s*=\s*[^\r\n]+/, `$stageBase = '${stageCheckDir.replace(/'/g, "''")}'`)
      .replace(/\$pdSec\.SetOwner\([^)]+\);\s*/g, '')
      .replace(/\[System\.IO\.Directory\]::SetAccessControl\(\$pd,\s*\$pdSec\)/g, '');
    const stageBlockSafe = stageBlock
      .replace(/\$s\.SetOwner\([^)]+\);\s*/g, '')
      .replace(/\[System\.IO\.Directory\]::SetAccessControl\(\$stageBase,\s*\$s\)/g, '')
      .replace(/^\}\s*$/m, '');
    const pdStageInspectScript = `
      $ErrorActionPreference = 'Stop'
      $inh = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
      ${pdBlockSafe}
      ${stageBlockSafe}
      $pdRules = @($pdSec.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Sort-Object { $_.IdentityReference.Value })
      $stageRules = @($s.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Sort-Object { $_.IdentityReference.Value })
      [ordered]@{
        pdProtected = [bool]$pdSec.AreAccessRulesProtected
        pdRules = @($pdRules | ForEach-Object { [ordered]@{ sid = $_.IdentityReference.Value; rights = [string]$_.FileSystemRights; rightsInt = [int64][int]$_.FileSystemRights; inh = [string]$_.InheritanceFlags } })
        stageProtected = [bool]$s.AreAccessRulesProtected
        stageSids = @($stageRules | ForEach-Object { $_.IdentityReference.Value })
        stageRights = @($stageRules | ForEach-Object { [string]$_.FileSystemRights })
      } | ConvertTo-Json -Depth 4 -Compress
    `;
    const pdStageOut = JSON.parse(
      execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', pdStageInspectScript], {
        encoding: 'utf8',
        windowsHide: true,
      }).trim()
    );
    assert.equal(pdStageOut.pdProtected, true, '$pd ACL must be protected');
    assert.deepEqual(
      pdStageOut.pdRules.map((r) => r.sid),
      ['S-1-5-18', 'S-1-5-32-544', 'S-1-5-32-545']
    );
    const usersRule = pdStageOut.pdRules.find((r) => r.sid === 'S-1-5-32-545');
    assert.equal(usersRule.inh, 'None', '$pd Users ACE must be non-inheritable');
    assert.equal((BigInt(usersRule.rightsInt) & 0x1n) === 0n, true, '$pd Users ACE must NOT grant ListDirectory (0x1)');
    assert.equal((BigInt(usersRule.rightsInt) & 0x20000n) === 0n, true, '$pd Users ACE must NOT grant ReadPermissions (0x20000)');
    assert.equal((BigInt(usersRule.rightsInt) & 0xA0n) === 0xA0n, true, '$pd Users ACE must grant Traverse (0x20) + ReadAttributes (0x80)');
    assert.equal(pdStageOut.stageProtected, true, '$stageBase ACL must be protected');
    assert.deepEqual(pdStageOut.stageSids, ['S-1-5-18', 'S-1-5-32-544']);
    assert.deepEqual(pdStageOut.stageRights, ['FullControl', 'FullControl']);
  } finally {
    envGuard.restore();
    deleteDirectorySafe(tmpSec);
  }
    },
  },

  {
    name: '10. POST-only JSON API (zero JSON GET routes, 401/405 guards), CRB dataDir isolation, sanitizeCrbUserKey parity & provider contract schemas',
    fn: async () => {
  const uiApiSrc = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'uiApi.mjs'), 'utf8');
  const getApiMatches = [...uiApiSrc.matchAll(/app\.api\(\s*['"]([^'"]+)['"][\s\S]*?['"]GET['"]\s*\)/g)].map((m) => m[1]);
  assert.deepEqual(
    getApiMatches.filter((p) => p.startsWith('/api/')),
    [],
    `Expected zero JSON data GET routes under /api/, found: ${getApiMatches.join(', ')}`
  );

  // resolveCrbDataDir NEVER reads ANTIGRAVITY_EXECUTABLE_DATA_DIR
  const isolatedDataDir = resolveCrbDataDir({
    env: {
      ANTIGRAVITY_APP_DATA_DIR: 'C:\\Temp\\MockAppData',
      ANTIGRAVITY_EXECUTABLE_DATA_DIR: 'C:\\Temp\\WrongExecutableDataDir',
    },
  });
  assert.equal(
    isolatedDataDir,
    path.resolve('C:\\Temp\\MockAppData\\sidecar_data\\cached-ram-build\\manager\\data'),
    'resolveCrbDataDir must ignore ANTIGRAVITY_EXECUTABLE_DATA_DIR'
  );

  // sanitizeCrbUserKey matches PowerShell Get-AgyTestSanitizedUserKey across special characters, domains & reserved device names
  assert.equal(sanitizeCrbUserKey('Alice.Smith', 'S-1-5-21-1-2-3-1001'), 'alice.smith_1001');
  assert.equal(sanitizeCrbUserKey('DOMAIN\\alice', 'S-1-5-21-1-2-3-500'), 'domain_alice_500');
  assert.equal(sanitizeCrbUserKey('con', 'S-1-5-21-1-2-3-1002'), 'u_con_1002');
  assert.equal(sanitizeCrbUserKey('nul.txt', 'S-1-5-21-1-2-3-1001'), 'u_nul.txt_1001');
  assert.equal(sanitizeCrbUserKey('  ..  ', ''), 'user_0');

  // validateRootSubfolder matches Resolve-AgySafeRootSubfolder across reserved names & leading/trailing slashes
  assert.equal(validateRootSubfolder(''), '');
  assert.equal(validateRootSubfolder('my/sub_dir'), 'my\\sub_dir');
  for (const badSub of [
    'builds', 'CACHE', 'Temp', 'plugins', 'tests', 'TESTS', 'Tests\\sub', 'builds\\sub',
    '\\leading', '/leading', 'trailing\\', 'trailing/', '\\\\unc\\share',
    'a\\\\b', 'C:\\sub', 'with space', '.', '..', 'sub\\..\\x', 'a.', 'con', 'nul.txt', 'sub\\LPT1',
  ]) {
    assert.throws(() => validateRootSubfolder(badSub), { httpStatus: 400 }, `validateRootSubfolder must reject '${badSub}'`);
  }

  const fx = await createIsolatedFixture({ mountSubst: false });
  try {
    // 10a. Unauthenticated POSTs reject (401/405) & GET on JSON routes rejects with 405
    for (const ep of ['/api/state', '/api/stream', '/api/action', '/api/open-folder', '/api/build-guide']) {
      const rGet = await fetch(`http://127.0.0.1:${fx.handle.webPort}${ep}`, {
        method: 'GET',
        headers: { 'x-antigravity-token': 'ui-tok-test' },
      });
      assert.equal(rGet.status, 405, `GET ${ep} must be rejected with 405`);

      const rUnauth = await fetch(`http://127.0.0.1:${fx.handle.webPort}${ep}`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: '{}',
      });
      assert.equal(rUnauth.status, 401, `Unauthenticated POST ${ep} must return 401`);
    }

    // 10b. Provider contract schema check: runtime.json & config.json conform to CONSUMER_CONTRACT
    const rt = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'runtime.json'), 'utf8'));
    assert.equal(Number.isInteger(rt.port) && rt.port > 0 && rt.port <= 65535, true);
    assert.equal(typeof rt.token === 'string' && rt.token.length >= 16, true);
    assert.equal(rt.pid, process.pid);
    assert.equal(typeof rt.startedAt === 'string' && !Number.isNaN(Date.parse(rt.startedAt)), true);

    await fx.apiPost('/api/action', { action: 'apply-settings', build: { lowSpaceWarnPct: 15 } });
    const cfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    assert.equal(cfg.schemaVersion, 1);
    assert.equal(['dormant', 'provisioning', 'active', 'unmounted', 'rebuilding', 'reboot_required'].includes(cfg.state), true);
    assert.equal(['managed', 'adopted'].includes(cfg.ownershipMode), true);
    assert.equal(typeof cfg.volume, 'object');
    assert.equal(typeof cfg.build, 'object');
    assert.equal(cfg.build.lowSpaceWarnPct, 15);
    assert.equal(Array.isArray(cfg.build.extraDefaultBuildDirs), true);
    for (const reservedSub of ['tests', 'TESTS', 'Tests\\nested']) {
      const rSub = await fx.apiPost('/api/action', { action: 'apply-settings', build: { rootSubfolder: reservedSub } });
      assert.equal(rSub.status, 400, `apply-settings must reject reserved rootSubfolder '${reservedSub}'`);
    }
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '11. Wave 1/2 security: fail-closed hardenDataDirAcls pre-bind, ELEVATED_EXIT_CODES/v2 IPC & parent-junction/ccache guards',
    fn: async (t) => {
  // 11a. hardenDataDirAcls() fails closed via execFileImpl DI and rejects BEFORE ipc.listen() binds a TCP port
  const tmpSec = fs.mkdtempSync(path.join(getFixedTempRoot(), 'crb-acl-prebind-'));
  try {
    const unitDataDir = path.join(tmpSec, 'unit-data');
    fs.mkdirSync(unitDataDir, { recursive: true });

    let icaclsInvoked = false;
    await assert.rejects(
      () =>
        hardenDataDirAcls(unitDataDir, {
          execFileImpl: (exe, _args, _opts, cb) => {
            if (exe === 'icacls.exe') icaclsInvoked = true;
            cb(new Error('whoami access denied'), '', 'Access is denied.');
          },
        }),
      /whoami\.exe failed/
    );
    assert.equal(icaclsInvoked, false, 'icacls.exe must not run if whoami.exe fails');

    await assert.rejects(
      () =>
        hardenDataDirAcls(unitDataDir, {
          execFileImpl: (exe, _args, _opts, cb) => {
            if (exe === 'icacls.exe') icaclsInvoked = true;
            cb(null, '"USER","NOT-A-SID"\r\n', '');
          },
        }),
      /valid Windows user SID/
    );
    assert.equal(icaclsInvoked, false);

    await assert.rejects(
      () =>
        hardenDataDirAcls(unitDataDir, {
          execFileImpl: (exe, _args, _opts, cb) => {
            if (exe === 'whoami.exe') {
              cb(null, '"CORP\\alice","S-1-5-21-1-2-3-1001"\r\n', '');
              return;
            }
            cb(new Error('icacls exit 5'), '', 'Access denied');
          },
        }),
      /icacls\.exe ACL hardening failed/
    );

    let capturedIcaclsArgs = null;
    await hardenDataDirAcls(unitDataDir, {
      execFileImpl: (exe, args, _opts, cb) => {
        if (exe === 'whoami.exe') {
          cb(null, '"CORP\\alice","S-1-5-21-1-2-3-1001"\r\n', '');
          return;
        }
        capturedIcaclsArgs = args;
        cb(null, 'processed 1 files', '');
      },
    });
    assert.deepEqual(capturedIcaclsArgs, [
      unitDataDir,
      '/inheritance:r',
      '/grant:r',
      '*S-1-5-18:(OI)(CI)F',
      '*S-1-5-32-544:(OI)(CI)F',
      '*S-1-5-21-1-2-3-1001:(OI)(CI)F',
    ]);

    // Integration: startManager() with skipAclHardening: false rejects BEFORE net.Server.listen() or writing runtime.json
    const origListen = net.Server.prototype.listen;
    let listenCalls = 0;
    const listenMock = t.mock.method(net.Server.prototype, 'listen', function (...args) {
      listenCalls += 1;
      return origListen.apply(this, args);
    });
    try {
      for (const failMode of ['whoami', 'icacls']) {
        const failAppData = path.join(tmpSec, `fail-${failMode}`);
        const expectedDataDir = path.join(failAppData, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        await assert.rejects(
          () =>
            startManager({
              appDataDir: failAppData,
              elevatedDataDir: path.join(tmpSec, 'elev'),
              skipAclHardening: false,
              disableAdvisoryFetch: true,
              disableAutoScan: true,
              registerSignalHandlers: false,
              useInProcessMutexOnly: true,
              webPort: 0,
              uiToken: 'acl-fail-tok',
              execFileImpl: (exe, _args, _opts, cb) => {
                if (failMode === 'whoami' && exe === 'whoami.exe') {
                  cb(new Error('whoami failure'), '', 'whoami failed');
                  return;
                }
                if (exe === 'whoami.exe') {
                  cb(null, '"HOST\\user","S-1-5-21-10-20-30-1001"\r\n', '');
                  return;
                }
                cb(new Error('icacls failure'), '', 'icacls failed');
              },
            }),
          failMode === 'whoami' ? /whoami\.exe failed/ : /icacls\.exe ACL hardening failed/
        );
        assert.equal(listenCalls, 0, `${failMode} ACL failure must reject BEFORE any TCP server listen()`);
        assert.equal(fs.existsSync(path.join(expectedDataDir, 'runtime.json')), false, 'runtime.json must not be written when ACL hardening fails');
      }
    } finally {
      listenMock.mock.restore();
    }
  } finally {
    deleteDirectorySafe(tmpSec);
  }

  // 11b. ELEVATED_EXIT_CODES & protocolVersion: 2 alignment
  assert.deepEqual(ELEVATED_EXIT_CODES, SHARED_ELEVATED_EXIT_CODES);
  assert.deepEqual(ELEVATED_EXIT_CODES, {
    0: 'OK',
    1201: 'CANCELLED',
    1202: 'SESSION_NOT_INTERACTIVE',
    1203: 'SIDECAR_UNAVAILABLE',
    1204: 'RUNNER_UNAVAILABLE',
    1205: 'SHA256_MISMATCH',
    1206: 'INVALID_ARGS',
    1207: 'KILLED',
    1223: 'UAC_CANCELLED',
    1460: 'TIMEOUT_CLICK1',
  });
  assert.match(formatElevatedFailure({ exitCode: 1202 }), /Interactive session unavailable \(1202\)/);
  assert.match(formatElevatedFailure({ exitCode: 1204 }), /High-IL runner is not installed \(1204\)/);
  assert.match(formatElevatedFailure({ exitCode: 1206, message: 'bad args' }), /Integrity or argument validation failed \(1206\): bad args/);
  assert.match(formatElevatedFailure({ exitCode: 1223 }), /Elevation was denied by user \(1223\)/);
  assert.throws(
    () => assertElevatedOk({ ok: false, exitCode: 1223, outcome: 'DENIED_UAC' }),
    (err) => err.httpStatus === 409 && err.exitCode === 1223
  );

  // 11c. protocolVersion: 2 wire check, scanner/cleanup parent-junction guards & ccache -C fallback
  let fakeCcacheStubPath = '';
  const fx = await createIsolatedFixture({
    mountSubst: true,
    detectCcacheInfo: async () => ({ installed: true, path: fakeCcacheStubPath, version: '4.10', source: 'config' }),
  });
  fakeCcacheStubPath = path.join(fx.root, 'fail-ccache.exe');
  fs.writeFileSync(fakeCcacheStubPath, 'not-a-valid-pe');
  try {
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const rInst = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rInst.status, 200);
    assert.equal(fx.elevRequests[0].protocolVersion, 2, 'elevatedClient must send IPC protocolVersion: 2');

    const ramRoot = `${fx.ramDrive}:\\`;
    const userKey = sanitizeCrbUserKey(os.userInfo().username, 'S-1-5-21-1000-2000-3000');
    const victimTests = path.join(fx.workRoot, 'victimTests');
    const victimTemp = path.join(fx.workRoot, 'victimTemp');
    const extTarget = path.join(fx.workRoot, 'extCcacheTarget');
    fs.mkdirSync(path.join(victimTests, userKey, 'old-run'), { recursive: true });
    fs.mkdirSync(path.join(victimTemp, userKey), { recursive: true });
    fs.mkdirSync(extTarget, { recursive: true });
    const oldTestFile = path.join(victimTests, userKey, 'old-run', 'keep.txt');
    const oldTempFile = path.join(victimTemp, userKey, 'keep-temp.txt');
    const extCcacheFile = path.join(extTarget, 'keep-ext.txt');
    fs.writeFileSync(oldTestFile, 'victim-test-data');
    fs.writeFileSync(oldTempFile, 'victim-temp-data');
    fs.writeFileSync(extCcacheFile, 'victim-ccache-ext');
    const pastTime = new Date(Date.now() - 60000);
    fs.utimesSync(oldTestFile, pastTime, pastTime);
    fs.utimesSync(path.join(victimTests, userKey, 'old-run'), pastTime, pastTime);

    deleteDirectorySafe(path.join(ramRoot, 'tests'));
    deleteDirectorySafe(path.join(ramRoot, 'temp'));
    fs.symlinkSync(path.resolve(victimTests), path.join(ramRoot, 'tests'), 'junction');
    fs.symlinkSync(path.resolve(victimTemp), path.join(ramRoot, 'temp'), 'junction');

    const ccacheDir = path.join(ramRoot, 'cache', 'ccache');
    fs.mkdirSync(path.join(ccacheDir, 'sub'), { recursive: true });
    fs.writeFileSync(path.join(ccacheDir, 'ccache.conf'), 'max_size = 2048Mi\n');
    fs.writeFileSync(path.join(ccacheDir, 'sub', 'obj.o'), 'cached-obj');
    fs.symlinkSync(path.resolve(extTarget), path.join(ccacheDir, 'extJ'), 'junction');

    const stScan = await fx.apiPost('/api/state');
    assert.equal(stScan.status, 200);
    assert.equal(stScan.json.state.scan.testsBytes, 0, 'scanner must refuse junctioned <ramRoot>\\tests');
    assert.equal(stScan.json.state.scan.unlockedTestsBytes, 0);
    assert.equal(stScan.json.state.scan.tempBytes, 0, 'scanner must refuse junctioned <ramRoot>\\temp');

    const rClear = await fx.apiPost('/api/action', { action: 'clear-caches' });
    assert.equal(rClear.status, 200);
    assert.equal(fs.readFileSync(oldTestFile, 'utf8'), 'victim-test-data', 'cleanup must never traverse junctioned <ramRoot>\\tests');
    assert.equal(fs.readFileSync(oldTempFile, 'utf8'), 'victim-temp-data', 'cleanup must never traverse junctioned <ramRoot>\\temp');
    assert.equal(fs.existsSync(path.join(ccacheDir, 'ccache.conf')), true, 'ccache -C fallback must preserve ccache.conf');
    assert.equal(fs.existsSync(path.join(ccacheDir, 'sub', 'obj.o')), false, 'ccache -C fallback must clear cached objects');
    assert.equal(fs.readFileSync(extCcacheFile, 'utf8'), 'victim-ccache-ext', 'ccache -C fallback must unlink junction without deleting target');
  } finally {
    await fx.cleanup();
  }
    },
  },

  {
    name: '12. Item 10 EE protocol_unsupported (v1, v3, invalid, zero token leak, fail-fast) & Item 5 delete-test-run 400 guards',
    fn: async () => {
  const secretToken = 'SUP3R-S3CR3T-EE-PR0T0-T0K3N-12345';
  const fx = await createIsolatedFixture({ elevToken: secretToken, mountSubst: false });
  try {
    const rtPath = path.join(fx.elevatedDataDir, 'runtime.json');
    const baseRt = JSON.parse(fs.readFileSync(rtPath, 'utf8'));
    const secretPort = String(baseRt.port);

    // toPublicElevatedExecPrereq preserves protocol fields and strips token/port/pid
    const strippedProto = toPublicElevatedExecPrereq({
      ready: false,
      status: 'protocol_unsupported',
      port: baseRt.port,
      token: secretToken,
      pid: process.pid,
      runnerExists: true,
      sidecarRunning: true,
      detectedProtocolVersion: 1,
      requiredProtocolVersion: 2,
      detectedBrokerVersion: '1.0.0',
      remediation: 'Update Elevated Execution',
    });
    assert.equal(strippedProto.status, 'protocol_unsupported');
    assert.equal(strippedProto.ready, false);
    assert.equal(strippedProto.detectedProtocolVersion, 1);
    assert.equal(strippedProto.requiredProtocolVersion, 2);
    assert.equal(strippedProto.detectedBrokerVersion, '1.0.0');
    assert.equal('token' in strippedProto, false);
    assert.equal('port' in strippedProto, false);
    assert.equal('pid' in strippedProto, false);

    // Check v1 (explicit & omitted), v3 (newer), and invalid protocolVersion in runtime.json
    const cases = [
      { label: 'v1', patch: { protocolVersion: 1, version: '1.0.0' }, expectedDetected: 1, re: /older IPC protocol.*Update.*Elevated Execution/i },
      { label: 'omitted', omitProto: true, expectedDetected: 1, re: /older IPC protocol.*Update.*Elevated Execution/i },
      { label: 'v3', patch: { protocolVersion: 3, version: '3.0.0' }, expectedDetected: 3, re: /newer IPC protocol.*Update/i },
      { label: 'invalid-str', patch: { protocolVersion: 'bad' }, expectedDetected: null, re: /invalid|unrecognized|restart/i },
      { label: 'invalid-zero', patch: { protocolVersion: 0 }, expectedDetected: null, re: /invalid|unrecognized|restart/i },
    ];

    for (const c of cases) {
      const nextRt = { ...baseRt, ...(c.patch || {}) };
      if (c.omitProto) delete nextRt.protocolVersion;
      fs.writeFileSync(rtPath, JSON.stringify(nextRt));

      const rState = await fx.apiPost('/api/state');
      assert.equal(rState.status, 200);
      const ee = rState.json.state.prerequisites.elevatedExec;
      assert.equal(ee.status, 'protocol_unsupported', `${c.label}: expected status=protocol_unsupported`);
      assert.equal(ee.ready, false, `${c.label}: expected ready=false`);
      assert.equal(ee.detectedProtocolVersion, c.expectedDetected, `${c.label}: detectedProtocolVersion mismatch`);
      assert.equal(ee.requiredProtocolVersion, 2, `${c.label}: requiredProtocolVersion must be 2`);
      assert.match(ee.remediation || '', c.re, `${c.label}: directional remediation mismatch`);

      // Zero token/port leak across GET /, POST /api/state, POST /api/stream
      const htmlText = await fetch(`http://127.0.0.1:${fx.handle.webPort}/`, {
        headers: { 'x-sidecar-token': fx.uiToken },
      }).then((r) => r.text());
      const rStream = await fx.apiPost('/api/stream', { sinceSeq: 0, waitMs: 0 });
      for (const [epLabel, bodyText] of [
        [`${c.label} GET /`, htmlText],
        [`${c.label} POST /api/state`, rState.text],
        [`${c.label} POST /api/stream`, rStream.text],
      ]) {
        assert.equal(bodyText.includes(secretToken), false, `${epLabel} must not leak elevated broker token`);
        assert.equal(bodyText.includes(secretPort), false, `${epLabel} must not leak elevated broker port`);
      }

      // Elevated action fails fast before contacting mock EE server
      fx.elevRequests.length = 0;
      const rFailFast = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
      assert.ok(rFailFast.status >= 400, `${c.label}: elevated install must fail when protocol_unsupported`);
      assert.equal(fx.elevRequests.length, 0, `${c.label}: fail-fast must not send HTTP request to EE broker`);
    }

    // delete-test-run invalid runDir 400 guards
    fs.writeFileSync(
      path.join(fx.handle.dataDir, 'config.json'),
      JSON.stringify({
        schemaVersion: 1,
        state: 'active',
        ownershipMode: 'managed',
        pendingJob: null,
        volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
        build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024, lowSpaceWarnPct: 10 },
      })
    );
    for (const badRunDir of [undefined, null, '', '.', '..', 'a/b', 'a\\b', 'C:foo', 'run\x00bad', 123]) {
      const rBad = await fx.apiPost('/api/action', { action: 'delete-test-run', ...(badRunDir === undefined ? {} : { runDir: badRunDir }) });
      assert.equal(rBad.status, 400, `delete-test-run must reject runDir=${JSON.stringify(badRunDir)} with 400, got ${rBad.status}`);
    }
  } finally {
    await fx.cleanup();
  }
    },
  },
  {
    name: '11. normalizeConfig & normalizePendingPostRebootMount reject invalid state, sizeGB, blockSizeExp & rootSubfolder',
    fn: () => {
  for (const badState of ['', 'bogus', 'ACTIVE', null, 123, {}]) {
    const cfg = normalizeConfig({ state: badState });
    assert.equal(cfg.state, 'dormant', `Invalid state=${JSON.stringify(badState)} must fall back to dormant`);
  }
    assert.equal(normalizeConfig({ state: ' active ' }).state, 'active');
  for (const badSize of [0, -1, 129, 1.5, '', '   ', true, false, null, 'abc', Number.NaN, Infinity]) {
    const cfg = normalizeConfig({
      volume: { sizeGB: badSize },
      pendingPostRebootMount: { driveLetter: 'R', sizeGB: badSize },
    });
    assert.equal(cfg.volume.sizeGB, 4, `volume.sizeGB=${JSON.stringify(badSize)} must fall back to 4`);
    assert.equal(cfg.pendingPostRebootMount.sizeGB, 4, `pendingPostRebootMount.sizeGB=${JSON.stringify(badSize)} must fall back to 4`);
  }
  const okSize = normalizeConfig({
    volume: { sizeGB: 16 },
    pendingPostRebootMount: { driveLetter: 'R', sizeGB: 32 },
  });
  assert.equal(okSize.volume.sizeGB, 16);
  assert.equal(okSize.pendingPostRebootMount.sizeGB, 32);

  for (const badBlock of [11, 31, 17.5, '', '  ', true, false, null, 'xyz', -17]) {
    const cfg = normalizeConfig({
      volume: { blockSizeExp: badBlock },
      pendingPostRebootMount: { driveLetter: 'R', blockSizeExp: badBlock },
    });
    assert.equal(cfg.volume.blockSizeExp, 17, `volume.blockSizeExp=${JSON.stringify(badBlock)} must fall back to 17`);
    assert.equal(cfg.pendingPostRebootMount.blockSizeExp, 17, `pendingPostRebootMount.blockSizeExp=${JSON.stringify(badBlock)} must fall back to 17`);
  }
  const okBlock = normalizeConfig({
    volume: { blockSizeExp: 20 },
    pendingPostRebootMount: { driveLetter: 'R', blockSizeExp: 14 },
  });
  assert.equal(okBlock.volume.blockSizeExp, 20);
  assert.equal(okBlock.pendingPostRebootMount.blockSizeExp, 14);

  for (const badSub of ['../evil', 'bad space', 'builds', 'cache/sub', 'C:\\foo', 'CON', 123, true]) {
    const cfg = normalizeConfig({
      build: { rootSubfolder: badSub },
      pendingPostRebootMount: {
        driveLetter: 'R',
        rootSubfolder: badSub,
        previousRootSubfolder: badSub,
      },
    });
    assert.equal(cfg.build.rootSubfolder, '', `build.rootSubfolder=${JSON.stringify(badSub)} must fall back to ''`);
    assert.equal(cfg.pendingPostRebootMount.rootSubfolder, '', `pendingPostRebootMount.rootSubfolder=${JSON.stringify(badSub)} must fall back to ''`);
    assert.equal(cfg.pendingPostRebootMount.previousRootSubfolder, '', `pendingPostRebootMount.previousRootSubfolder=${JSON.stringify(badSub)} must fall back to ''`);
  }
  const okSub = normalizeConfig({
    build: { rootSubfolder: 'work/crb' },
    pendingPostRebootMount: { driveLetter: 'R', rootSubfolder: 'next/crb', previousRootSubfolder: 'prev/crb' },
  });
  assert.equal(okSub.build.rootSubfolder, 'work\\crb');
  assert.equal(okSub.pendingPostRebootMount.rootSubfolder, 'next\\crb');
  assert.equal(okSub.pendingPostRebootMount.previousRootSubfolder, 'prev\\crb');
    },
  },

  {
    name: '13. Wave 2 security: /api/open-folder & /api/build-guide containment, pin lock spoofing, symlinked .crb-retained.json & dual-root fail-closed volume ops',
    fn: async () => {
      const openFolderCalls = [];
      const openGuideCalls = [];
      const fx = await createIsolatedFixture({
        mountSubst: true,
        openFolder: async (info) => { openFolderCalls.push(info); },
        openGuideExternal: async (info) => { openGuideCalls.push(info); },
      });
      try {
        const ramRoot = `${fx.ramDrive}:\\`;
        const userKey = getCurrentCrbUserKey();
        const userTestsDir = getCrbUserTestsDir(ramRoot);
        const testLocksDir = path.join(ramRoot, 'tests', '.locks');
        fs.mkdirSync(userTestsDir, { recursive: true });
        fs.mkdirSync(testLocksDir, { recursive: true });

        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', defenderExclusion: false },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );

        // 13a. validateTestRunDir + /api/open-folder path traversal, reserved names, reparse & missing dir checks
        for (const badRun of ['', ' ', '.', '..', '../evil', 'a/b', 'a\\b', 'C:foo', 'CON', 'nul.txt', 'LPT1', 'bad.']) {
          assert.throws(() => validateTestRunDir(badRun), { httpStatus: 400 }, `validateTestRunDir must reject '${badRun}'`);
          const rBadTest = await fx.apiPost('/api/open-folder', { kind: 'test', runDir: badRun });
          assert.equal(rBadTest.status, 400, `/api/open-folder must reject runDir='${badRun}' with 400`);
        }
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'unknown' })).status, 400);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'build', projectKey: '../evil' })).status, 400);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'plugin', pluginName: '../evil' })).status, 400);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'test', runDir: 'missing-run' })).status, 404);

        const looseFile = path.join(userTestsDir, 'loose-file.log');
        fs.writeFileSync(looseFile, 'not a dir');
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'test', runDir: 'loose-file.log' })).status, 409);

        const extDir = path.join(fx.workRoot, 'extOpenTarget');
        fs.mkdirSync(extDir, { recursive: true });
        fs.symlinkSync(path.resolve(extDir), path.join(userTestsDir, 'junc-run'), 'junction');
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'test', runDir: 'junc-run' })).status, 409);

        const validTestDir = path.join(userTestsDir, 'valid-run-dir');
        const validBuildDir = path.join(ramRoot, 'builds', 'RepoA', 'wt1');
        const validPluginDir = path.join(ramRoot, 'plugins', 'esp-remote-serial');
        for (const d of [validTestDir, validBuildDir, validPluginDir]) {
          fs.mkdirSync(d, { recursive: true });
        }
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'test', runDir: 'valid-run-dir' })).status, 200);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'build', projectKey: 'RepoA\\wt1' })).status, 200);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'plugin', pluginName: 'esp-remote-serial' })).status, 200);
        assert.equal(openFolderCalls.length, 3);
        assert.equal(openFolderCalls[0].targetDir, validTestDir);
        assert.equal(openFolderCalls[1].targetDir, validBuildDir);
        assert.equal(openFolderCalls[2].targetDir, validPluginDir);

        // 13a-2. /api/open-folder kind=project-source server-side sourcePath resolution & guards
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: '../evil' })).status, 400);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'Missing\\wt1' })).status, 404);
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' })).status, 404);

        const realSrcDir = path.join(fx.workRoot, 'RepoASrc');
        const juncSrcDir = path.join(fx.workRoot, 'RepoASrcJunction');
        fs.mkdirSync(realSrcDir, { recursive: true });
        fs.symlinkSync(path.resolve(realSrcDir), juncSrcDir, 'junction');
        const metaPath = path.join(validBuildDir, '.rambuild-meta.json');
        fs.writeFileSync(metaPath, JSON.stringify({ sourcePath: realSrcDir }), 'utf8');
        const rSrcOk = await fx.apiPost('/api/open-folder', {
          kind: 'project-source',
          projectKey: 'RepoA\\wt1',
          sourcePath: 'C:\\Windows\\System32',
        });
        assert.equal(rSrcOk.status, 200);
        assert.equal(openFolderCalls.at(-1).targetDir, path.win32.resolve(realSrcDir), 'Server must ignore client-supplied sourcePath');

        // Directory junction sourcePath (e.g. workspace junction -> RAMDisk worktree) is allowed when real target is local
        fs.writeFileSync(metaPath, JSON.stringify({ sourcePath: juncSrcDir }), 'utf8');
        const rJuncSrcOk = await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' });
        assert.equal(rJuncSrcOk.status, 200);
        assert.equal(openFolderCalls.at(-1).targetDir, path.win32.resolve(juncSrcDir));

        // Reject missing/orphaned sourcePath (404), regular file sourcePath (409), UNC / control-char / relative sourcePath (409)
        fs.writeFileSync(metaPath, JSON.stringify({ sourcePath: path.join(fx.workRoot, 'DoesNotExistDir') }), 'utf8');
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' })).status, 404);
        const regSrcFile = path.join(fx.workRoot, 'not-a-dir.txt');
        fs.writeFileSync(regSrcFile, 'file', 'utf8');
        fs.writeFileSync(metaPath, JSON.stringify({ sourcePath: regSrcFile }), 'utf8');
        assert.equal((await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' })).status, 409);
        for (const badSrc of ['\\\\evil\\share\\proj', '//evil/share/proj', 'relative\\proj', 'C:\\Temp\\bad\x00dir']) {
          fs.writeFileSync(metaPath, JSON.stringify({ sourcePath: badSrc }), 'utf8');
          assert.equal(
            (await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' })).status,
            409,
            `project-source must reject unsafe sourcePath '${badSrc}' with 409`
          );
        }

        // Fallback to projects.json when .rambuild-meta.json is absent (or symlinked)
        fs.rmSync(metaPath, { force: true });
        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'projects.json'),
          JSON.stringify({ schemaVersion: 1, projects: { 'RepoA\\wt1': { sourcePath: realSrcDir } } }),
          'utf8'
        );
        const rStoreFallback = await fx.apiPost('/api/open-folder', { kind: 'project-source', projectKey: 'RepoA\\wt1' });
        assert.equal(rStoreFallback.status, 200);
        assert.equal(openFolderCalls.at(-1).targetDir, path.win32.resolve(realSrcDir));

        // 13b. /api/build-guide containment, missing guide (404), non-symlink guide check & revealInExplorer
        assert.equal((await fx.apiPost('/api/build-guide', { projectKey: '../bad' })).status, 400);
        assert.equal((await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1', revealInExplorer: 'yes' })).status, 400);
        assert.equal((await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1' })).status, 404);

        const extGuide = path.join(fx.workRoot, 'ext-guide.md');
        fs.writeFileSync(extGuide, '# Secret\n');
        const guidePath = path.join(validBuildDir, 'Manual-Build-Guide.md');
        let symlinkCreated = false;
        try {
          fs.symlinkSync(extGuide, guidePath, 'file');
          symlinkCreated = true;
        } catch {}
        if (symlinkCreated) {
          const rSymGuide = await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1' });
          assert.equal(rSymGuide.status, 409, '/api/build-guide must reject symlinked Manual-Build-Guide.md');
          fs.rmSync(guidePath, { force: true });
        }

        // Also reject directory at Manual-Build-Guide.md
        fs.mkdirSync(guidePath, { recursive: true });
        assert.equal((await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1' })).status, 409);
        fs.rmSync(guidePath, { recursive: true, force: true });

        fs.writeFileSync(guidePath, '# Manual Build Guide\n', 'utf8');
        const rGuideOk = await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1' });
        assert.equal(rGuideOk.status, 200);
        assert.match(rGuideOk.json.uri, /^file:\/\/\/.*\/builds\/RepoA\/wt1\/Manual-Build-Guide\.md$/i);
        assert.equal(openGuideCalls.length, 0);

        const rGuideReveal = await fx.apiPost('/api/build-guide', { projectKey: 'RepoA\\wt1', revealInExplorer: true });
        assert.equal(rGuideReveal.status, 200);
        assert.equal(openGuideCalls.length, 1);
        assert.equal(openGuideCalls[0].guidePath, guidePath);

        // 13c. Symlinked .crb-retained.json rejection via readRetainedMetaSafe
        const retainedRunDir = path.join(userTestsDir, 'retained-sym-check');
        fs.mkdirSync(retainedRunDir, { recursive: true });
        const fakeMetaTarget = path.join(fx.workRoot, 'fake-retained.json');
        fs.writeFileSync(
          fakeMetaTarget,
          JSON.stringify({
            schemaVersion: 1,
            status: 'failed',
            project: 'SymTest',
            exitCode: 1,
            finishedAtUtc: new Date().toISOString(),
            expiresAtUtc: new Date(Date.now() + 600000).toISOString(),
          })
        );
        let metaSymCreated = false;
        try {
          fs.symlinkSync(fakeMetaTarget, path.join(retainedRunDir, '.crb-retained.json'), 'file');
          metaSymCreated = true;
        } catch {}
        if (metaSymCreated) {
          assert.equal(readRetainedMetaSafe(retainedRunDir), null, 'readRetainedMetaSafe must reject symlinked .crb-retained.json');
        }

        // 13d. Pin lock scope, hash8, userKey & runDir spoofing
        const buildLocksDir = path.join(validBuildDir, '.build-locks');
        fs.mkdirSync(buildLocksDir, { recursive: true });
        const buildScopePin = path.join(buildLocksDir, `pin-${userKey}-00000000.json`);
        fs.writeFileSync(buildScopePin, JSON.stringify({ kind: 'pin', userKey, runDir: 'valid-run-dir' }));
        const metaBuildScope = extractLockMetadataFromFile(buildScopePin, path.basename(buildScopePin), { scope: 'build' });
        assert.equal(metaBuildScope.parseable, false, 'pin-*.json outside scope=test must never parse as pin lock');
        fs.rmSync(buildScopePin, { force: true });

        const cryptoMod = await import('node:crypto');
        const realHash8 = cryptoMod.createHash('sha256').update('valid-run-dir', 'utf8').digest('hex').slice(0, 8);
        for (const [fn, body] of [
          [`pin-${userKey}-00000000.json`, JSON.stringify({ kind: 'pin', userKey, runDir: 'valid-run-dir' })],
          [`pin-${userKey}-${realHash8}.json`, JSON.stringify({ kind: 'pin', userKey: 'other_user', runDir: 'valid-run-dir' })],
          [`pin-${userKey}-${realHash8}.json`, JSON.stringify({ kind: 'pin', userKey, runDir: '../escape' })],
          [`pin-${userKey}-${realHash8}.json`, JSON.stringify({ kind: 'pin', userKey, runDir: 'CON' })],
          ['pin-badname.json', JSON.stringify({ kind: 'pin', userKey, runDir: 'valid-run-dir' })],
        ]) {
          const p = path.join(testLocksDir, fn);
          fs.writeFileSync(p, body, 'utf8');
          const scanBadPin = await scanLocks(ramRoot, { scope: 'tests', resolveProcessStartTimes: async () => new Map() });
          assert.equal(scanBadPin.hasUnresolvedTestLocks, true, `Spoofed/corrupt pin ${fn} must set hasUnresolvedTestLocks=true`);
          assert.equal(scanBadPin.testLocks.length, 0);
          fs.rmSync(p, { force: true });
        }

        // 13e. Corrupt pin in tests/.locks fails closed (409) on BOTH primary ramRoot AND secondaryRamRoot in withPendingJob
        const corruptPin = path.join(testLocksDir, `pin-${userKey}-deadbeef.json`);
        fs.writeFileSync(corruptPin, '{corrupt', 'utf8');
        const rPrimFailClosed = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
        assert.equal(rPrimFailClosed.status, 409, 'Corrupt pin on primary ramRoot must fail closed (409) on volume-scoped op');
        assert.match(rPrimFailClosed.json.error, /unresolved test locks/i);
        fs.rmSync(corruptPin, { force: true });

        const secRoot = path.join(fx.workRoot, 'secondaryRamRoot');
        const secLocksDir = path.join(secRoot, 'tests', '.locks');
        fs.mkdirSync(secLocksDir, { recursive: true });
        fs.writeFileSync(path.join(secLocksDir, `pin-${userKey}-deadbeef.json`), '{corrupt', 'utf8');
        const unitDispatcher = createActionDispatcher({
          dataDir: fx.handle.dataDir,
          toolsDir: path.join(REPO_ROOT, 'tools'),
          psDir: path.join(REPO_ROOT, 'sidecars', 'manager', 'ps'),
          configStore: {
            readConfigSync: () => JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8')),
            readProjectsSync: () => ({ schemaVersion: 1, projects: {} }),
            updateConfigAtomic: async (fn) => fn(JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'))),
          },
          buildStateSnapshot: async () => ({}),
          setJobProgress: () => {},
          bumpSeq: () => 1,
          setLastErrorBanner: () => {},
          clearActiveUiJob: () => false,
          resolveProcessStartTimes: async () => new Map(),
        });
        await assert.rejects(
          () =>
            unitDispatcher.withPendingJob(
              {
                action: 'MoveDriveLetter',
                scope: 'volume',
                ramRoot,
                secondaryRamRoot: secRoot,
              },
              async () => ({ ok: true })
            ),
          (err) => err?.httpStatus === 409 && /unresolved test locks/i.test(err.message)
        );
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '14. P3a cached SID reuse: queryCurrentUserSidSync & queryCurrentUserSid reuse getCachedUserSid() under strict: true without spawning whoami.exe and reject non-domain SIDs',
    fn: () => {
      const tmpSidRoot = fs.mkdtempSync(path.join(getFixedTempRoot(), 'crb-sid-cache-'));
      try {
        const aclDirA = path.join(tmpSidRoot, 'acl-a');
        const aclDirB = path.join(tmpSidRoot, 'acl-b');
        const aclDirC = path.join(tmpSidRoot, 'acl-c');
        fs.mkdirSync(aclDirA, { recursive: true });
        fs.mkdirSync(aclDirB, { recursive: true });
        fs.mkdirSync(aclDirC, { recursive: true });

        const runIsolatedChild = (scriptBody, extraArgs = []) => {
          const out = execFileSync(
            process.execPath,
            ['--input-type=module', '-e', scriptBody, REPO_ROOT, ...extraArgs],
            { encoding: 'utf8', windowsHide: true }
          );
          return JSON.parse(String(out || '').trim());
        };

        // 14a. Sync first after real hardenDataDirAcls() -> zero whoami.exe spawns for both sync and async strict queries
        const resSyncFirst = runIsolatedChild(
          `
          import assert from 'node:assert/strict';
          import path from 'node:path';
          import { pathToFileURL } from 'node:url';
          import { createRequire, syncBuiltinESMExports } from 'node:module';

          const [repoRoot, aclDir] = process.argv.slice(1);
          const req = createRequire(import.meta.url);
          const cp = req('node:child_process');
          const origExecFile = cp.execFile;
          const origExecFileSync = cp.execFileSync;
          let whoamiCalls = 0;

          cp.execFile = function (exe, args, opts, cb) {
            if (String(exe).toLowerCase() === 'whoami.exe') whoamiCalls += 1;
            return origExecFile.call(this, exe, args, opts, cb);
          };
          cp.execFileSync = function (exe, args, opts) {
            if (String(exe).toLowerCase() === 'whoami.exe') whoamiCalls += 1;
            return origExecFileSync.call(this, exe, args, opts);
          };
          syncBuiltinESMExports();

          const { hardenDataDirAcls, getCachedUserSid } = await import(pathToFileURL(path.join(repoRoot, 'shared', 'js', 'dataDir.mjs')).href);
          const { queryCurrentUserSidSync, queryCurrentUserSid } = await import(pathToFileURL(path.join(repoRoot, 'sidecars', 'manager', 'fsSafe.mjs')).href);

          assert.equal(getCachedUserSid(), '');
          await hardenDataDirAcls(aclDir);
          const cached = getCachedUserSid();
          assert.match(cached, /^S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*$/);
          const callsAfterHarden = whoamiCalls;

          whoamiCalls = 0;
          const syncSid = queryCurrentUserSidSync({ strict: true });
          const syncWhoamiCalls = whoamiCalls;
          const asyncSid = await queryCurrentUserSid({ strict: true });
          const asyncWhoamiCalls = whoamiCalls;

          assert.equal(syncSid, cached);
          assert.equal(asyncSid, cached);
          process.stdout.write(JSON.stringify({ cached, callsAfterHarden, syncWhoamiCalls, asyncWhoamiCalls }));
          `,
          [aclDirA]
        );
        assert.equal(resSyncFirst.callsAfterHarden, 1);
        assert.equal(resSyncFirst.syncWhoamiCalls, 0);
        assert.equal(resSyncFirst.asyncWhoamiCalls, 0);

        // 14b. Async first after real hardenDataDirAcls() -> zero whoami.exe spawns for both async and sync strict queries
        const resAsyncFirst = runIsolatedChild(
          `
          import assert from 'node:assert/strict';
          import path from 'node:path';
          import { pathToFileURL } from 'node:url';
          import { createRequire, syncBuiltinESMExports } from 'node:module';

          const [repoRoot, aclDir] = process.argv.slice(1);
          const req = createRequire(import.meta.url);
          const cp = req('node:child_process');
          const origExecFile = cp.execFile;
          const origExecFileSync = cp.execFileSync;
          let whoamiCalls = 0;

          cp.execFile = function (exe, args, opts, cb) {
            if (String(exe).toLowerCase() === 'whoami.exe') whoamiCalls += 1;
            return origExecFile.call(this, exe, args, opts, cb);
          };
          cp.execFileSync = function (exe, args, opts) {
            if (String(exe).toLowerCase() === 'whoami.exe') whoamiCalls += 1;
            return origExecFileSync.call(this, exe, args, opts);
          };
          syncBuiltinESMExports();

          const { hardenDataDirAcls, getCachedUserSid } = await import(pathToFileURL(path.join(repoRoot, 'shared', 'js', 'dataDir.mjs')).href);
          const { queryCurrentUserSidSync, queryCurrentUserSid } = await import(pathToFileURL(path.join(repoRoot, 'sidecars', 'manager', 'fsSafe.mjs')).href);

          await hardenDataDirAcls(aclDir);
          const cached = getCachedUserSid();
          assert.match(cached, /^S-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*$/);

          whoamiCalls = 0;
          const asyncSid = await queryCurrentUserSid({ strict: true });
          const asyncWhoamiCalls = whoamiCalls;
          const syncSid = queryCurrentUserSidSync({ strict: true });
          const syncWhoamiCalls = whoamiCalls;

          assert.equal(asyncSid, cached);
          assert.equal(syncSid, cached);
          process.stdout.write(JSON.stringify({ asyncWhoamiCalls, syncWhoamiCalls }));
          `,
          [aclDirB]
        );
        assert.equal(resAsyncFirst.asyncWhoamiCalls, 0);
        assert.equal(resAsyncFirst.syncWhoamiCalls, 0);

        // 14c. Reject invalid/non-domain SIDs under strict: true and fall back cleanly to whoami.exe
        const resStrictFilter = runIsolatedChild(
          `
          import assert from 'node:assert/strict';
          import path from 'node:path';
          import { pathToFileURL } from 'node:url';
          import { createRequire, syncBuiltinESMExports } from 'node:module';

          const [repoRoot, aclDir] = process.argv.slice(1);
          const req = createRequire(import.meta.url);
          const cp = req('node:child_process');
          let currentWhoamiCsv = '"NT AUTHORITY\\\\SYSTEM","S-1-5-18"\\r\\n';
          let whoamiCalls = 0;

          cp.execFile = function (exe, _args, _opts, cb) {
            if (String(exe).toLowerCase() === 'whoami.exe') {
              whoamiCalls += 1;
              cb(null, currentWhoamiCsv, '');
              return {};
            }
            if (String(exe).toLowerCase() === 'icacls.exe') {
              cb(null, 'processed 1 files', '');
              return {};
            }
            throw new Error('Unexpected execFile: ' + exe);
          };
          cp.execFileSync = function (exe) {
            if (String(exe).toLowerCase() === 'whoami.exe') {
              whoamiCalls += 1;
              return currentWhoamiCsv;
            }
            throw new Error('Unexpected execFileSync: ' + exe);
          };
          syncBuiltinESMExports();

          const { hardenDataDirAcls, getCachedUserSid } = await import(pathToFileURL(path.join(repoRoot, 'shared', 'js', 'dataDir.mjs')).href);
          const { queryCurrentUserSidSync, queryCurrentUserSid } = await import(pathToFileURL(path.join(repoRoot, 'sidecars', 'manager', 'fsSafe.mjs')).href);

          // Populate getCachedUserSid() with non-domain S-1-5-18
          await hardenDataDirAcls(aclDir);
          assert.equal(getCachedUserSid(), 'S-1-5-18');
          assert.equal(whoamiCalls, 1);

          // Loose mode reuses S-1-5-18 from getCachedUserSid() without spawning whoami.exe
          assert.equal(queryCurrentUserSidSync({ strict: false }), 'S-1-5-18');
          assert.equal(await queryCurrentUserSid({ strict: false }), 'S-1-5-18');
          assert.equal(whoamiCalls, 1);

          // Strict mode rejects cached S-1-5-18, falls back to whoami.exe, and returns '' while whoami returns non-domain/invalid SIDs
          assert.equal(queryCurrentUserSidSync({ strict: true }), '');
          assert.equal(whoamiCalls, 2);
          assert.equal(await queryCurrentUserSid({ strict: true }), '');
          assert.equal(whoamiCalls, 3);

          currentWhoamiCsv = '"USER","NOT-A-SID"\\r\\n';
          assert.equal(queryCurrentUserSidSync({ strict: true }), '');
          assert.equal(await queryCurrentUserSid({ strict: true }), '');
          assert.equal(whoamiCalls, 5);

          // Valid Entra SID (S-1-12-1-...) falls back to whoami.exe once, updates cache, and is reused without spawning
          currentWhoamiCsv = '"AzureAD\\\\alice","S-1-12-1-100-200-300-1001"\\r\\n';
          assert.equal(queryCurrentUserSidSync({ strict: true }), 'S-1-12-1-100-200-300-1001');
          assert.equal(whoamiCalls, 6);
          assert.equal(await queryCurrentUserSid({ strict: true }), 'S-1-12-1-100-200-300-1001');
          assert.equal(whoamiCalls, 6);

          process.stdout.write(JSON.stringify({ ok: true, whoamiCalls }));
          `,
          [aclDirC]
        );
        assert.equal(resStrictFilter.ok, true);
        assert.equal(resStrictFilter.whoamiCalls, 6);
      } finally {
        deleteDirectorySafe(tmpSidRoot);
      }
    },
  },

  {
    name: '15. P3b parallel loadSidecarSdk() + hardenDataDirAcls() keeps ipc.listen() strictly 0 calls when hardenDataDirAcls() rejects',
    fn: async (t) => {
      const tmpP3b = fs.mkdtempSync(path.join(getFixedTempRoot(), 'crb-p3b-acl-'));
      const origListen = net.Server.prototype.listen;
      let listenCalls = 0;
      const listenMock = t.mock.method(net.Server.prototype, 'listen', function (...args) {
        listenCalls += 1;
        return origListen.apply(this, args);
      });
      try {
        // 15a. Delayed hardenDataDirAcls rejection (after loadSidecarSdk finishes) -> 0 listen() calls & no runtime.json
        const appDataDelay = path.join(tmpP3b, 'delay-reject');
        const dataDirDelay = path.join(appDataDelay, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        let aclStarted = false;
        let listenCallsDuringAcl = -1;
        await assert.rejects(
          () =>
            startManager({
              appDataDir: appDataDelay,
              elevatedDataDir: path.join(tmpP3b, 'elev'),
              skipAclHardening: false,
              disableAdvisoryFetch: true,
              disableAutoScan: true,
              registerSignalHandlers: false,
              useInProcessMutexOnly: true,
              webPort: 0,
              uiToken: 'p3b-delay-tok',
              hardenDataDirAcls: async () => {
                aclStarted = true;
                await new Promise((r) => setTimeout(r, 40));
                listenCallsDuringAcl = listenCalls;
                throw new Error('simulated delayed hardenDataDirAcls failure');
              },
            }),
          /simulated delayed hardenDataDirAcls failure/
        );
        assert.equal(aclStarted, true);
        assert.equal(listenCallsDuringAcl, 0, 'ipc.listen() must not run while hardenDataDirAcls() is pending');
        assert.equal(listenCalls, 0, 'ipc.listen() must remain strictly 0 calls when hardenDataDirAcls() rejects');
        assert.equal(fs.existsSync(path.join(dataDirDelay, 'runtime.json')), false);

        // 15b. Real hardenDataDirAcls path with async icacls rejection -> 0 listen() calls & no runtime.json
        const appDataAsync = path.join(tmpP3b, 'async-icacls-reject');
        const dataDirAsync = path.join(appDataAsync, 'sidecar_data', 'cached-ram-build', 'manager', 'data');
        await assert.rejects(
          () =>
            startManager({
              appDataDir: appDataAsync,
              elevatedDataDir: path.join(tmpP3b, 'elev'),
              skipAclHardening: false,
              disableAdvisoryFetch: true,
              disableAutoScan: true,
              registerSignalHandlers: false,
              useInProcessMutexOnly: true,
              webPort: 0,
              uiToken: 'p3b-async-tok',
              execFileImpl: (exe, _args, _opts, cb) => {
                setTimeout(() => {
                  if (exe === 'whoami.exe') {
                    cb(null, '"HOST\\user","S-1-5-21-10-20-30-1001"\r\n', '');
                    return;
                  }
                  cb(new Error('async icacls denied'), '', 'Access is denied.');
                }, 25);
              },
            }),
          /icacls\.exe ACL hardening failed/
        );
        assert.equal(listenCalls, 0, 'ipc.listen() must remain strictly 0 calls on async icacls failure');
        assert.equal(fs.existsSync(path.join(dataDirAsync, 'runtime.json')), false);

        // 15c. Happy path ordering: ipc.listen() runs strictly AFTER hardenDataDirAcls() resolves
        const appDataOk = path.join(tmpP3b, 'ok-order');
        let aclSettled = false;
        let listenSawAclPending = false;
        listenMock.mock.restore();
        const orderListenMock = t.mock.method(net.Server.prototype, 'listen', function (...args) {
          listenCalls += 1;
          if (!aclSettled) listenSawAclPending = true;
          return origListen.apply(this, args);
        });
        let mgrOk = null;
        try {
          mgrOk = await startManager({
            appDataDir: appDataOk,
            elevatedDataDir: path.join(tmpP3b, 'elev'),
            skipAclHardening: false,
            disableAdvisoryFetch: true,
            disableAutoScan: true,
            registerSignalHandlers: false,
            useInProcessMutexOnly: true,
            webPort: 0,
            uiToken: 'p3b-ok-tok',
            hardenDataDirAcls: async () => {
              await new Promise((r) => setTimeout(r, 30));
              aclSettled = true;
            },
          });
          assert.equal(aclSettled, true);
          assert.equal(listenSawAclPending, false, 'ipc.listen() must not be called until hardenDataDirAcls() settles');
          assert.ok(listenCalls >= 2);
        } finally {
          await mgrOk?.close?.();
          orderListenMock.mock.restore();
        }
      } finally {
        listenMock.mock.restore();
        deleteDirectorySafe(tmpP3b);
      }
    },
  },
], { salt: 'crb-sidecar-security' });
