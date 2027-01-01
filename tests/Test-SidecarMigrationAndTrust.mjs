import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import {
  REPO_ROOT,
  getFreeDriveLetters,
  withSubstAllocationLock,
  allocateSubstDrive,
  removeSubst,
  buildStoredZip,
  createIsolatedFixture,
  readJunctionTarget,
  seedProjectJunctionFixture,
  nodeProjectJunctionHelper,
  seedSyntheticProvisionerInstall,
} from './lib/sidecarFixture.mjs';
import {
  TRUST_REFRESH_WARNING_BANNER,
  CLEAN_REINSTALL_WARNING_BANNER,
  CLEAN_UNINSTALL_WARNING_BANNER,
  encodeProvisionerWireArgs,
  buildRoutineTrampoline,
} from '../sidecars/manager/elevatedClient.mjs';
import {
  createProvisionerCatalog,
  normalizeCatalog,
  getDefaultTrustedRelease,
  computePluginUpdateAdvisory,
  computeProvisionerSyncPlan,
} from '../sidecars/manager/provisionerCatalog.mjs';
import { buildAffectedDisksSummary, buildTrustResolutionPlan } from '../sidecars/manager/actions/trustPreflight.mjs';
import { normalizeConfig } from '../sidecars/manager/config.mjs';
import { registerOrderedTests } from '../shared/test/orderGuard.mjs';

const CANONICAL_CATALOG = normalizeCatalog(
  JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'provisioner', 'trusted-aim-releases.json'), 'utf8'))
);
const PINNED_AIM_RELEASE = getDefaultTrustedRelease(CANONICAL_CATALOG);

registerOrderedTests(test, [
  {
    name: '9. preflightInstalledAimTrust: AIM_TRUST_CONFIRM_REQUIRED (409), refresh escalation, stale digest, signature_invalid & signed-only ops',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: false });
      try {
        const digestA = 'A'.repeat(64);
        const digestB = 'B'.repeat(64);
        const driftedTrust = {
          status: 'drifted',
          installedVersion: '20260420',
          recordedVersion: '20260420',
          recordedAtUtc: '2026-12-16T00:00:00Z',
          trustSource: 'pinned-install',
          manifestSha256: digestA,
          recordedManifestSha256: digestB,
          signatureErrors: [],
          changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: digestB, actualSha256: digestA }],
        };
        const unrecordedTrust = {
          status: 'unrecorded',
          installedVersion: '20260420',
          recordedVersion: null,
          recordedAtUtc: null,
          trustSource: null,
          manifestSha256: digestA,
          recordedManifestSha256: null,
          signatureErrors: [],
          changedFiles: [],
        };
        const sigInvalidTrust = {
          status: 'signature_invalid',
          installedVersion: '20260420',
          recordedVersion: '20260420',
          recordedAtUtc: '2026-12-16T00:00:00Z',
          trustSource: 'pinned-install',
          manifestSha256: digestA,
          recordedManifestSha256: digestA,
          signatureErrors: ["Authenticode signature invalid for 'aim_ll.exe' (Status=NotSigned)."],
          changedFiles: [],
        };

        // 9a. Install reusing already-installed AIM: unrecorded -> 409 AIM_TRUST_CONFIRM_REQUIRED; matching refresh -> 200
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: unrecordedTrust },
          aimDisks: [],
          defenderAvailable: true,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });
        const rInst409 = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
        assert.equal(rInst409.status, 409);
        assert.equal(rInst409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.equal(rInst409.json.trust.status, 'unrecorded');
        assert.equal(fx.elevRequests.length, 0);

        // Stale/mismatched digest rejected with 409 AIM_TRUST_CONFIRM_REQUIRED
        const rInstStale = await fx.apiPost('/api/action', {
          action: 'install',
          driveLetter: fx.ramDrive,
          installCcache: false,
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestB,
        });
        assert.equal(rInstStale.status, 409);
        assert.equal(rInstStale.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.equal(fx.elevRequests.length, 0);

        const rInstOk = await fx.apiPost('/api/action', {
          action: 'install',
          driveLetter: fx.ramDrive,
          installCcache: false,
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestA.toLowerCase(),
        });
        assert.equal(rInstOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes=true'));
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-ExpectedInstalledDigest') + 1], digestA);
        assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

        // 9b. Mount & finish-post-reboot-mount under drifted trust
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: driftedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: true,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const cfgMount = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgMount.state = 'unmounted';
        cfgMount.ownershipMode = 'managed';
        fs.writeFileSync(cfgPath, JSON.stringify(cfgMount, null, 2));

        fx.elevRequests.length = 0;
        const rMount409 = await fx.apiPost('/api/action', { action: 'mount' });
        assert.equal(rMount409.status, 409);
        assert.equal(rMount409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.equal(rMount409.json.trust.changedFiles[0].name, 'ramdyn.exe');
        assert.equal(fx.elevRequests.length, 0);

        const rMountOk = await fx.apiPost('/api/action', {
          action: 'mount',
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestA,
        });
        assert.equal(rMountOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes=true'));
        assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));
        assert.match(String(fx.elevRequests[0].reason || ''), /ramdyn\.exe \(modified\)/);

        const cfgPost = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgPost.state = 'reboot_required';
        cfgPost.pendingPostRebootMount = {
          driveLetter: fx.ramDrive,
          sizeGB: 4,
          dynamic: true,
          blockSizeExp: 17,
          label: 'RAMBUILD',
          defenderExclusion: false,
          createdAt: new Date().toISOString(),
        };
        fs.writeFileSync(cfgPath, JSON.stringify(cfgPost, null, 2));

        fx.elevRequests.length = 0;
        const rFprm409 = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
        assert.equal(rFprm409.status, 409);
        assert.equal(rFprm409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        const rFprmOk = await fx.apiPost('/api/action', {
          action: 'finish-post-reboot-mount',
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestA,
        });
        assert.equal(rFprmOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes=true'));

        // 9c. apply-settings Rebuild under drifted trust, vs Defender exclusion (signed-only) succeeding under drifted trust!
        fx.elevRequests.length = 0;
        const rDefOk = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
        assert.equal(rDefOk.status, 200, 'Signed-only SetDefenderExclusion must succeed under unsigned drift');
        assert.equal(fx.elevRequests[0].args.some((a) => /^-RefreshTrustedAimHashes(?:=|$)/.test(a)), false);

        fx.elevRequests.length = 0;
        const rReb409 = await fx.apiPost('/api/action', { action: 'apply-settings', volume: { sizeGB: 8, label: 'DRIFTED' }, confirmRebuild: true });
        assert.equal(rReb409.status, 409);
        assert.equal(rReb409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.equal(fx.elevRequests.length, 0);

        const rRebOk = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8, label: 'DRIFTED' },
          confirmRebuild: true,
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestA,
        });
        assert.equal(rRebOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes=true'));
        assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

        // 9d. uninstallDriver: true requires trust confirmation under drift; signature_invalid is hard 409 (no bypass); uninstallDriver: false succeeds under drift!
        fx.elevRequests.length = 0;
        const rUniDrv409 = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: true });
        assert.equal(rUniDrv409.status, 409);
        assert.equal(rUniDrv409.json.code, 'AIM_TRUST_CONFIRM_REQUIRED');
        assert.equal(fx.elevRequests.length, 0);

        const rUniDrvOk = await fx.apiPost('/api/action', {
          action: 'uninstall',
          uninstallDriver: true,
          refreshTrustedAimHashes: true,
          expectedInstalledDigest: digestA,
        });
        assert.equal(rUniDrvOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-RefreshTrustedAimHashes=true'));
        assert.ok(String(fx.elevRequests[0].reason || '').includes(TRUST_REFRESH_WARNING_BANNER));

        // Restore active state and test signature_invalid hard 409 vs uninstallDriver: false under unsigned drift
        const cfgAct = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgAct.state = 'active';
        cfgAct.ownershipMode = 'managed';
        cfgAct.volume.driveLetter = fx.ramDrive;
        fs.writeFileSync(cfgPath, JSON.stringify(cfgAct, null, 2));

        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: sigInvalidTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: true,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        fx.elevRequests.length = 0;
        for (const reqBody of [
          { action: 'mount', refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
          { action: 'apply-settings', volume: { sizeGB: 8, label: 'SIGBAD' }, confirmRebuild: true, refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
          { action: 'uninstall', uninstallDriver: true, refreshTrustedAimHashes: true, expectedInstalledDigest: digestA },
        ]) {
          const rSig = await fx.apiPost('/api/action', reqBody);
          assert.equal(rSig.status, 409, `signature_invalid must hard-fail 409 for ${reqBody.action}`);
          assert.equal(rSig.json.code, null, 'signature_invalid must NOT offer AIM_TRUST_CONFIRM_REQUIRED bypass');
          assert.match(rSig.json.error, /Authenticode/i);
        }
        assert.equal(fx.elevRequests.length, 0);

        // uninstallDriver: false (Unmount) succeeds under unsigned drift
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: driftedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: true,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });
        const rUnmountOk = await fx.apiPost('/api/action', { action: 'uninstall', uninstallDriver: false });
        assert.equal(rUnmountOk.status, 200);
        assert.equal(fx.elevRequests[0].args.some((a) => /^-RefreshTrustedAimHashes(?:=|$)/.test(a)), false);
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '10. Clean re-install resolution plans, affectedDisks accuracy & -CleanReinstall forwarding across actions',
    fn: async () => {
      // 10a. buildAffectedDisksSummary distinguishes managed, persistent external, and ephemeral cim-only disks
      const disks = buildAffectedDisksSummary(
        {
          aimDisks: [
            { driveLetter: 'R', mounted: true, sizeGB: 4, label: 'RAMBUILD', registrySource: 'prefixed', totalBytes: 4e9, freeBytes: 3e9 },
            { driveLetter: 'S', mounted: true, sizeGB: 2, label: 'EXTPERS', registrySource: 'prefixed', totalBytes: 2e9, freeBytes: 1e9 },
            { driveLetter: 'T', mounted: true, sizeGB: 1, label: 'EXTEPH', registrySource: 'cim-only', totalBytes: 1e9, freeBytes: 5e8 },
          ],
        },
        { volume: { driveLetter: 'R' } },
        { usedBytes: 1e9 },
        'mount'
      );
      assert.match(disks[0].impactSummary, /builds, caches, and plugin data will be cleared, then remounted/i);
      assert.match(disks[1].impactSummary, /saved in registry.*drive remounts empty/i);
      assert.match(disks[2].impactSummary, /temporary.*files and drive letter will be lost.*no saved registry setting/i);

      // 10b. buildTrustResolutionPlan decision tree
      const planPinMismatch = buildTrustResolutionPlan({
        trust: { status: 'unrecorded', installedVersion: '20260420', changedFiles: [{ name: 'ramdyn.exe', kind: 'modified' }] },
        upstreamCheck: { status: 'pinned_unchanged', pinnedUpstreamChanged: false },
        aimLatest: { version: '20260501' },
        affectedDisks: disks,
        actionName: 'mount',
        catalog: CANONICAL_CATALOG,
      });
      assert.equal(planPinMismatch.scenario, 'pinned_mismatch_upstream_unchanged');
      assert.equal(planPinMismatch.severity, 'error');
      assert.equal(planPinMismatch.defaultOption, 'clean_reinstall_pinned');
      assert.deepEqual(planPinMismatch.options.map((o) => o.id), ['clean_reinstall_pinned', 'clean_reinstall_latest', 'trust_current']);
      assert.equal(planPinMismatch.options[2].discouraged, true);

      const planPinUpChangedUnrec = buildTrustResolutionPlan({
        trust: { status: 'unrecorded', installedVersion: '20260420', changedFiles: [] },
        upstreamCheck: { status: 'pinned_upstream_changed', pinnedUpstreamChanged: true },
        aimLatest: { version: '20260501' },
        affectedDisks: [],
        actionName: 'install',
        catalog: CANONICAL_CATALOG,
      });
      assert.equal(planPinUpChangedUnrec.scenario, 'pinned_upstream_changed');
      assert.equal(planPinUpChangedUnrec.defaultOption, 'trust_current');
      assert.deepEqual(planPinUpChangedUnrec.options.map((o) => o.id), ['trust_current', 'clean_reinstall_latest']);

      const planOtherMatched = buildTrustResolutionPlan({
        trust: { status: 'unrecorded', installedVersion: '20251022', changedFiles: [] },
        upstreamCheck: { status: 'matched', matched: true },
        aimLatest: { version: '20260420' },
        affectedDisks: [],
        actionName: 'mount',
        catalog: CANONICAL_CATALOG,
      });
      assert.equal(planOtherMatched.scenario, 'other_version_upstream_matched');
      assert.equal(planOtherMatched.severity, 'warn');
      assert.equal(planOtherMatched.defaultOption, 'trust_current');
      assert.match(planOtherMatched.headline, /matches the official SourceForge release/i);

      const planOtherMismatch = buildTrustResolutionPlan({
        trust: { status: 'unrecorded', installedVersion: '20251022', changedFiles: [] },
        upstreamCheck: { status: 'mismatched', matched: false, changedFiles: [{ name: 'config.exe', kind: 'modified' }] },
        aimLatest: { version: '20260420' },
        affectedDisks: [],
        actionName: 'mount',
        catalog: CANONICAL_CATALOG,
      });
      assert.equal(planOtherMismatch.scenario, 'other_version_upstream_mismatched');
      assert.equal(planOtherMismatch.severity, 'error');
      assert.equal(planOtherMismatch.defaultOption, 'clean_reinstall_pinned');

      const planSigBad = buildTrustResolutionPlan({
        trust: { status: 'signature_invalid', installedVersion: '20260420', signatureErrors: ['bad sig'] },
        aimLatest: { version: '20260501' },
        affectedDisks: disks,
        actionName: 'mount',
        catalog: CANONICAL_CATALOG,
      });
      assert.equal(planSigBad.scenario, 'signature_invalid');
      assert.equal(planSigBad.options.some((o) => o.id === 'trust_current'), false);
      assert.equal(planSigBad.defaultOption, 'clean_reinstall_pinned');

      // 10c. End-to-end -CleanReinstall forwarding + REBOOT_REQUIRED persistence + clean_uninstall
      const fx = await createIsolatedFixture({ mountSubst: false });
      try {
        const pinnedBytes = Buffer.alloc(PINNED_AIM_RELEASE.bytes, 0);
        const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
        const latestUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
        const cryptoMod = await import('node:crypto');
        const latestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest') }]);
        const latestSha = cryptoMod.createHash('sha256').update(latestZip).digest('hex');

        fx.setFetchImpl(async (url) => {
          if (url === sfUrl) {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl },
              }),
            };
          }
          if (url === latestUrl) {
            return { ok: true, status: 200, arrayBuffer: async () => latestZip };
          }
          return { ok: false, status: 404 };
        });

        const sigInvalidTrust = {
          status: 'signature_invalid',
          installedVersion: '20260420',
          manifestSha256: 'A'.repeat(64),
          signatureErrors: ['bad aim_ll.exe'],
          changedFiles: [],
        };
        const pinnedUnrecVerified = {
          status: 'verified',
          installedVersion: '20260420',
          trustSource: 'pinned-unrecorded',
          pinnedMatch: true,
          needsHklmSeed: true,
          manifestSha256: 'C'.repeat(64),
          signatureErrors: [],
          changedFiles: [],
        };

        // Verified pinned-unrecorded passes silently without 409 or -RefreshTrustedAimHashes
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: pinnedUnrecVerified },
          aimDisks: [],
          defenderAvailable: false,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });
        const rAutoSeedPass = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
        assert.equal(rAutoSeedPass.status, 200, 'Exact pinned unrecorded match must proceed with zero 409 modal');
        assert.equal(fx.elevRequests[0].args.some((a) => /^-RefreshTrustedAimHashes(?:=|$)/.test(a)), false);
        assert.equal(fx.elevRequests[0].args.some((a) => /^-CleanReinstall(?:=|$)/.test(a)), false);
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'install with defenderAvailable:false must pass -SetDefenderExclusion 0');

        // Clean re-install latest on Mount forwards -CleanReinstall, -AllowUnpinnedInstaller, banner, and persists pendingPostRebootMount on REBOOT_REQUIRED
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const cfgObj = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgObj.state = 'unmounted';
        cfgObj.ownershipMode = 'managed';
        cfgObj.volume.driveLetter = fx.ramDrive;
        fs.writeFileSync(cfgPath, JSON.stringify(cfgObj, null, 2));

        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: sigInvalidTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, label: 'RAMBUILD', registrySource: 'prefixed' }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });

        fx.elevRequests.length = 0;
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
          ],
        }));

        const rMountClean = await fx.apiPost('/api/action', {
          action: 'mount',
          aimTrustResolution: 'clean_reinstall_latest',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: true,
          forceDismount: true,
        });
        assert.equal(rMountClean.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall=true'));
        assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
        assert.ok(fx.elevRequests[0].args.includes('-ForceDismount=true'));
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'mount with defenderAvailable:false must pass -SetDefenderExclusion 0');
        assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_REINSTALL_WARNING_BANNER));
        assert.equal(rMountClean.json.state.config.state, 'reboot_required');
        assert.ok(rMountClean.json.state.config.pendingPostRebootMount, 'CleanReinstall REBOOT_REQUIRED on Mount must persist pendingPostRebootMount');
        assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'downloads', 'AIMtk.zip')), false);

        // Clean re-install latest on Rebuild
        const cfgReb = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        cfgReb.state = 'active';
        cfgReb.pendingPostRebootMount = null;
        fs.writeFileSync(cfgPath, JSON.stringify(cfgReb, null, 2));

        fx.elevRequests.length = 0;
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));
        const rRebClean = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8, label: 'CLEANREB' },
          confirmRebuild: true,
          aimTrustResolution: 'clean_reinstall_latest',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rRebClean.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall=true'));
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '0', 'rebuild with defenderAvailable:false must pass -SetDefenderExclusion 0');
        assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_REINSTALL_WARNING_BANNER));
        assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'downloads', 'AIMtk.zip')), false);

        // mount with clean_reinstall_latest and allowUnpinnedInstaller: false -> HTTP 400 (while managed disk exists)
        const rCleanReinstNoUnpin = await fx.apiPost('/api/action', {
          action: 'mount',
          aimTrustResolution: 'clean_reinstall_latest',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: false,
        });
        assert.equal(rCleanReinstNoUnpin.status, 400);
        assert.match(rCleanReinstNoUnpin.json.error, /allowUnpinnedInstaller/i);

        // Clean uninstall forwards -CleanReinstall & CLEAN_UNINSTALL_WARNING_BANNER (and handles AIM_PINNED_UNAVAILABLE -> unpinned latest)
        fx.setFetchImpl(async (url) => {
          if (url === sfUrl) {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl },
              }),
            };
          }
          if (url === latestUrl) {
            return { ok: true, status: 200, arrayBuffer: async () => latestZip };
          }
          if (url === PINNED_AIM_RELEASE.url) {
            return { ok: false, status: 404 };
          }
          return { ok: false, status: 404 };
        });
        fx.elevRequests.length = 0;
        const rCleanUninst409 = await fx.apiPost('/api/action', {
          action: 'uninstall',
          uninstallDriver: true,
          aimTrustResolution: 'clean_uninstall',
          confirmCleanReinstall: true,
        });
        assert.equal(rCleanUninst409.status, 409);
        assert.equal(rCleanUninst409.json.code, 'AIM_PINNED_UNAVAILABLE');
        assert.equal(rCleanUninst409.json.resolutionPlan?.defaultOption, 'clean_uninstall');
        assert.equal(rCleanUninst409.json.resolutionPlan?.options?.[0]?.allowUnpinned, true);
        assert.equal(fx.elevRequests.length, 0);

        // Retry clean_uninstall with allowUnpinnedInstaller: true -> downloads latest and forwards -CleanReinstall -AllowUnpinnedInstaller
        fx.elevRequests.length = 0;
        const rCleanUninstLatest = await fx.apiPost('/api/action', {
          action: 'uninstall',
          uninstallDriver: true,
          aimTrustResolution: 'clean_uninstall',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rCleanUninstLatest.status, 200, `clean_uninstall latest failed: ${JSON.stringify(rCleanUninstLatest.json)}`);
        assert.ok(fx.elevRequests[0].args.includes('-CleanReinstall=true'));
        assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
        assert.ok(String(fx.elevRequests[0].reason || '').includes(CLEAN_UNINSTALL_WARNING_BANNER));

        // update-aim pinned 404 -> 409 AIM_PINNED_UNAVAILABLE with defaultOption: 'install_latest' and clean lastError; retry latest -> 200
        fx.elevRequests.length = 0;
        const rUpdPin404 = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'pinned',
        });
        assert.equal(rUpdPin404.status, 409);
        assert.equal(rUpdPin404.json.code, 'AIM_PINNED_UNAVAILABLE');
        assert.equal(rUpdPin404.json.resolutionPlan?.defaultOption, 'install_latest');
        const stAfter409 = await fx.apiPost('/api/state', { cached: true });
        assert.equal(stAfter409.json.state.lastError || null, null, '409 AIM_PINNED_UNAVAILABLE must not pollute lastError');

        const rUpdLatestOk = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'latest',
          allowUnpinnedInstaller: true,
        });
        assert.equal(rUpdLatestOk.status, 200);
        assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
        assert.ok(pinnedBytes.length === PINNED_AIM_RELEASE.bytes);
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '15. R5 update-aim on active managed (0 vs >0 other AIM disks, Q4 skip OnDisk staging, REBOOT_REQUIRED) & adopted',
    fn: async () => {
      let probeMigrationCalls = 0;
      const fx = await createIsolatedFixture({
        mountSubst: true,
        runPsProjectJunctionHelper: nodeProjectJunctionHelper,
        inspectAimCab: async () => ({ version: '20260420' }),
        probeMigration: async () => {
          probeMigrationCalls += 1;
          return {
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
            tempRamDriveLetter: null,
            fitsInNewSize: true,
            inRamEligible: false,
            inRamReason: 'Driver upgrade',
            needsVmWarmup: false,
            directMoveEligible: false,
            onDisk: { eligible: true, stagingBase: 'C:\\R5Stage', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
          };
        },
      });

      try {
        const localPkg = path.join(fx.root, 'aim_r5.zip');
        fs.writeFileSync(localPkg, buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-r5') }]));

        const projDir = path.join(fx.workRoot, 'R5Proj');
        fs.mkdirSync(projDir, { recursive: true });
        fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
        seedProjectJunctionFixture({
          projDir,
          ramDrive: fx.ramDrive,
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: false,
        });

        fs.writeFileSync(
          path.join(fx.handle.dataDir, 'config.json'),
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fx.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD', aimVersion: '20250101' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );

        // 15a. update-aim rejects migrationMode: 'on-disk' / preserveData: true with 400; 0 other AIM disks -> Rebuild -MigrationMode None -> active
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20250101', rebootPending: false },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [],
        });
        fx.elevRequests.length = 0;
        probeMigrationCalls = 0;
        const rZeroOtherBadMode = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
          migrationMode: 'on-disk',
          preserveData: true,
        });
        assert.equal(rZeroOtherBadMode.status, 400, '15a: update-aim must reject migrationMode=on-disk / preserveData=true with 400');
        assert.equal(fx.elevRequests.length, 0);

        const rZeroOther = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rZeroOther.status, 200);
        assert.equal(rZeroOther.json.rebootRequired, false);
        assert.equal(rZeroOther.json.state.config.state, 'active');
        assert.equal(probeMigrationCalls, 0, 'Q4 driver upgrade must not invoke probeMigration for OnDisk staging');
        const zArgs = fx.elevRequests[0].args;
        assert.equal(zArgs[zArgs.indexOf('-Action') + 1], 'Rebuild');
        assert.equal(zArgs[zArgs.indexOf('-MigrationMode') + 1], 'None');
        assert.equal(zArgs.includes('-StagingDir'), false);
        assert.equal(zArgs.some((a) => /^-DismountOtherAimDisks(?:=|$)/.test(a)), false);

        // 15b. update-aim rejects preserveData: true with 400; 0 other AIM disks + REBOOT_REQUIRED -> state: 'reboot_required' + pendingPostRebootMount
        const rRebUpdBadPreserve = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
          preserveData: true,
        });
        assert.equal(rRebUpdBadPreserve.status, 400, '15b: update-aim must reject preserveData=true with 400');

        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
          ],
        }));
        const rRebUpd = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rRebUpd.status, 200);
        assert.equal(rRebUpd.json.rebootRequired, true);
        assert.equal(rRebUpd.json.state.config.state, 'reboot_required');
        assert.equal(rRebUpd.json.state.config.pendingPostRebootMount.driveLetter, fx.ramDrive);

        // Restore active & test > 0 other AIM disks
        const cfgRest = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
        cfgRest.state = 'active';
        cfgRest.pendingPostRebootMount = null;
        fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));

        const otherDrive = ['T', 'S', 'U', 'V', 'W', 'Y', 'Z'].find((d) => d !== fx.ramDrive);
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20250101', rebootPending: false },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }, { driveLetter: otherDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [],
        });

        // 15c. > 0 other AIM disks with dismountOtherAimDisks: false -> Install -UpdateOnly (in-place)
        fx.elevRequests.length = 0;
        const rMultiKeep = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
          dismountOtherAimDisks: false,
        });
        assert.equal(rMultiKeep.status, 200);
        assert.equal(fx.elevRequests[0].args[1], 'Install');
        assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly=true'));
        assert.equal(rMultiKeep.json.state.config.state, 'reboot_required');
        assert.equal(rMultiKeep.json.state.config.pendingPostRebootMount, null);

        // 15d. > 0 other AIM disks with dismountOtherAimDisks: true -> Rebuild -DismountOtherAimDisks
        cfgRest.state = 'active';
        fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));
        fx.elevRequests.length = 0;
        const rMultiDismount = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
          dismountOtherAimDisks: true,
        });
        assert.equal(rMultiDismount.status, 200);
        const mdArgs = fx.elevRequests[0].args;
        assert.equal(mdArgs[mdArgs.indexOf('-Action') + 1], 'Rebuild');
        assert.ok(mdArgs.includes('-DismountOtherAimDisks=true'));
        assert.equal(mdArgs[mdArgs.indexOf('-MigrationMode') + 1], 'None', 'Q4 driver upgrade must skip OnDisk staging even with dismountOtherAimDisks: true');
        assert.equal(mdArgs.includes('-StagingDir'), false);
        assert.equal(rMultiDismount.json.state.config.state, 'active');

        // 15e. Adopted disk -> always Install -UpdateOnly (never dismounts)
        cfgRest.ownershipMode = 'adopted';
        cfgRest.state = 'active';
        fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
        fx.elevRequests.length = 0;
        const rAdopted = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'local',
          localInstallerPath: localPkg,
          allowUnpinnedInstaller: true,
          dismountOtherAimDisks: true,
        });
        assert.equal(rAdopted.status, 200);
        assert.equal(fx.elevRequests[0].args[1], 'Install');
        assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly=true'));

        // 15f. Active-managed update-aim with pinned 404 -> 409 AIM_PINNED_UNAVAILABLE (install_latest) -> retry latest & clean_reinstall_latest (no infinite loop)
        cfgRest.ownershipMode = 'managed';
        cfgRest.state = 'active';
        cfgRest.pendingPostRebootMount = null;
        fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgRest));
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20250101', rebootPending: false },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [],
        });

        const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
        const latestUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
        const cryptoMod = await import('node:crypto');
        const latestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-latest-r5') }]);
        const latestSha = cryptoMod.createHash('sha256').update(latestZip).digest('hex');

        fx.setFetchImpl(async (url) => {
          if (url === sfUrl) {
            return {
              ok: true,
              status: 200,
              json: async () => ({
                release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl },
              }),
            };
          }
          if (url === latestUrl) {
            return { ok: true, status: 200, arrayBuffer: async () => latestZip };
          }
          return { ok: false, status: 404 };
        });

        fx.elevRequests.length = 0;
        const rPin404 = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'pinned',
        });
        assert.equal(rPin404.status, 409);
        assert.equal(rPin404.json.code, 'AIM_PINNED_UNAVAILABLE');
        assert.equal(rPin404.json.resolutionPlan?.defaultOption, 'install_latest');
        assert.equal(fx.elevRequests.length, 0);

        const rRetryLatest = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimSource: 'latest',
          allowUnpinnedInstaller: true,
        });
        assert.equal(rRetryLatest.status, 200);
        assert.equal(fx.elevRequests.length, 1);
        assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedInstaller=true'));
        assert.equal(fx.elevRequests[0].args.some((a) => /^-CleanReinstall(?:=|$)/.test(a)), false);

        const rRetryCleanLatest = await fx.apiPost('/api/action', {
          action: 'update-aim',
          updateAim: true,
          aimTrustResolution: 'clean_reinstall_latest',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rRetryCleanLatest.status, 200);
        assert.equal(fx.elevRequests.length, 2);
        assert.ok(fx.elevRequests[1].args.includes('-CleanReinstall=true'));
        assert.ok(fx.elevRequests[1].args.includes('-AllowUnpinnedInstaller=true'));
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '16. v3.0.0 Provisioner Sync Plan (5 modes), Tier 2 fallback, pluginUpdateAdvisory, @p wire splat, clean_uninstall auth-only & clean_reinstall_pinned sync',
    fn: async () => {
      // 16a. computeProvisionerSyncPlan across all 5 modes
      const baseInstalled = { protocol: 1, version: '3.0.0', releaseTag: 'v3.0.0', catalogVersion: 1 };

      // bootstrap (including adopted-disk uninstallDriver teardown precedence)
      const pBoot = computeProvisionerSyncPlan({
        installedMeta: null,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        actionName: 'uninstall',
        uninstallDriver: true,
      });
      assert.equal(pBoot.mode, 'bootstrap');
      assert.equal(pBoot.targetTag, 'v3.0.0');

      // skip_teardown when installed
      const pSkip = computeProvisionerSyncPlan({
        installedMeta: baseInstalled,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        actionName: 'uninstall',
        uninstallDriver: true,
      });
      assert.equal(pSkip.mode, 'skip_teardown');

      // self_update_required: protocol mismatch (installed.protocol > expectedProtocol -> protocolAlignment)
      const pProtoAlign = computeProvisionerSyncPlan({
        installedMeta: { protocol: 2, version: '4.0.0', releaseTag: 'v4.0.0', catalogVersion: 2 },
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        actionName: 'install',
      });
      assert.equal(pProtoAlign.mode, 'self_update_required');
      assert.equal(pProtoAlign.protocolAlignment, true);
      assert.equal(pProtoAlign.targetTag, 'v3.0.0');
      assert.equal(pProtoAlign.bestEffort, false);

      // self_update_required: simultaneous installed < sidecar + requiresCatalogSync
      const pSimul = computeProvisionerSyncPlan({
        installedMeta: { protocol: 1, version: '3.0.0', releaseTag: 'v3.0.0', catalogVersion: 1 },
        expectedProtocol: 1,
        sidecarVersion: '3.1.0',
        requiresCatalogSync: true,
        actionName: 'install',
      });
      assert.equal(pSimul.mode, 'self_update_required');
      assert.equal(pSimul.targetTag, 'v3.1.0');
      assert.equal(pSimul.bestEffort, false);

      // self_update_required: requiresCatalogSync only (version current) -> targetTag: null
      const pCatOnly = computeProvisionerSyncPlan({
        installedMeta: baseInstalled,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        requiresCatalogSync: true,
        actionName: 'mount',
      });
      assert.equal(pCatOnly.mode, 'self_update_required');
      assert.equal(pCatOnly.targetTag, null);
      assert.equal(pCatOnly.bestEffort, false);

      // self_update_optional: same-major newer tag & cross-major catalog-only non-loop rule
      const pOptSameMajor = computeProvisionerSyncPlan({
        installedMeta: baseInstalled,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        advisoryLatestTag: 'v3.0.1',
        advisoryCatalog: { schemaVersion: 1, catalogVersion: 1 },
      });
      assert.equal(pOptSameMajor.mode, 'self_update_optional');
      assert.equal(pOptSameMajor.bestEffort, true);

      const pOptCrossNewerCat = computeProvisionerSyncPlan({
        installedMeta: baseInstalled,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        advisoryLatestTag: 'v4.0.0',
        advisoryCatalog: { schemaVersion: 1, catalogVersion: 2 },
      });
      assert.equal(pOptCrossNewerCat.mode, 'self_update_optional');

      const pNoLoopCrossEqualCat = computeProvisionerSyncPlan({
        installedMeta: { ...baseInstalled, catalogVersion: 2 },
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        advisoryLatestTag: 'v4.0.0',
        advisoryCatalog: { schemaVersion: 1, catalogVersion: 2 },
      });
      assert.equal(pNoLoopCrossEqualCat.mode, 'up_to_date', 'Cross-major with equal catalogVersion must not loop');

      const pNoLoopIncompatSchema = computeProvisionerSyncPlan({
        installedMeta: baseInstalled,
        expectedProtocol: 1,
        sidecarVersion: '3.0.0',
        advisoryLatestTag: 'v5.0.0',
        advisoryCatalog: null,
      });
      assert.equal(pNoLoopIncompatSchema.mode, 'up_to_date');

      // 16b. pluginUpdateAdvisory
      assert.equal(computePluginUpdateAdvisory({ currentVersion: '3.0.0', advisoryLatestTag: 'v3.2.0', advisorySchemaVersion: 1 }).available, false);
      assert.deepEqual(
        computePluginUpdateAdvisory({ currentVersion: '3.0.0', advisoryLatestTag: 'v4.0.0', advisorySchemaVersion: 1 }),
        { available: true, latestTag: 'v4.0.0', currentVersion: '3.0.0', schemaCompatible: true }
      );
      assert.deepEqual(
        computePluginUpdateAdvisory({ currentVersion: '3.0.0', advisoryLatestTag: 'v5.0.0', advisorySchemaVersion: 2 }),
        { available: true, latestTag: 'v5.0.0', currentVersion: '3.0.0', schemaCompatible: false }
      );

      // 16c. Tier 2 fallback when Tier 1 catalog schemaVersion is unsupported
      const osMod = await import('node:os');
      const tierTmp = fs.mkdtempSync(path.join(osMod.default.tmpdir(), 'crb-tier2-'));
      try {
        const t1Dir = path.join(tierTmp, 'tier1');
        const t2ToolsDir = path.join(tierTmp, 'tools');
        const t2RoDir = path.join(t2ToolsDir, 'lib-readonly');
        fs.mkdirSync(t2RoDir, { recursive: true });
        for (const f of ['AimReadOnlyCommon.ps1', 'AimDiscovery.ps1', 'AimTrust.ps1', 'trusted-aim-releases.json']) {
          const src = f === 'trusted-aim-releases.json' ? path.join(REPO_ROOT, 'provisioner', f) : path.join(REPO_ROOT, 'provisioner', 'lib', f);
          fs.copyFileSync(src, path.join(t2RoDir, f));
        }
        seedSyntheticProvisionerInstall(t1Dir, {
          protocol: 2,
          version: '4.0.0',
          releaseTag: 'v4.0.0',
          catalogVersion: 5,
          catalogOverride: { schemaVersion: 2, catalogVersion: 5, defaultVersion: '20260420', releases: {} },
        });

        const catTier2 = createProvisionerCatalog({
          dataDir: path.join(tierTmp, 'data'),
          installDir: t1Dir,
          toolsDir: t2ToolsDir,
          provisionerDir: path.join(tierTmp, 'missing-prov'),
          disableAdvisoryFetch: true,
        });
        const instMeta = catTier2.readInstalledProvisionerMeta();
        assert.equal(instMeta?.protocol, 2);
        const authCat = catTier2.loadAuthoritativeCatalog();
        assert.equal(authCat?.schemaVersion, 1, 'loadAuthoritativeCatalog must fall back to Tier 2 when Tier 1 schemaVersion is unsupported');
        assert.equal(catTier2.resolveReadOnlyModulePaths()?.tier, 2);
        const planAfterRollback = computeProvisionerSyncPlan({
          installedMeta: instMeta,
          expectedProtocol: 1,
          sidecarVersion: '3.0.0',
        });
        assert.equal(planAfterRollback.mode, 'self_update_required');
        assert.equal(planAfterRollback.protocolAlignment, true);
      } finally {
        fs.rmSync(tierTmp, { recursive: true, force: true });
      }

      // 16d. encodeProvisionerWireArgs (-Switch=true, omitted false switches, /^-.*:/ rejection) & real PS 5.1 @p splat with leading-'-' value
      assert.throws(() => encodeProvisionerWireArgs(['-Action', 'ApplyInPlaceSettings', '-Label', '-Foo:Bar']), /colon-prefixed/i);
      const wire = encodeProvisionerWireArgs(['-Action', 'ApplyInPlaceSettings', '-DriveLetter', 'R', '-Label', '-Action', '-ForceDismount']);
      assert.deepEqual(wire, ['-Action', 'ApplyInPlaceSettings', '-DriveLetter', 'R', '-Label', '-Action', '-ForceDismount=true']);
      assert.equal(wire.some((t) => t.startsWith('-UninstallDriver')), false, 'Absent switches must be omitted');

      const splatTmp = fs.mkdtempSync(path.join(osMod.default.tmpdir(), 'crb-ps-splat-'));
      try {
        const fakeInst = path.join(splatTmp, 'prov');
        fs.mkdirSync(fakeInst, { recursive: true });
        fs.writeFileSync(
          path.join(fakeInst, 'Elevated-AimProvisioner.ps1'),
          [
            'param([string]$Action, [string]$DriveLetter, [string]$Label, [switch]$ForceDismount, [switch]$UninstallDriver)',
            '[ordered]@{ Action=$Action; DriveLetter=$DriveLetter; Label=$Label; ForceDismount=[bool]$ForceDismount; HasUninstallDriver=$PSBoundParameters.ContainsKey("UninstallDriver") } | ConvertTo-Json -Compress',
          ].join('\r\n'),
          'utf8'
        );
        const trampPath = path.join(splatTmp, 'trampoline.ps1');
        const trampCode = buildRoutineTrampoline({
          installDir: fakeInst,
          syncPlan: { mode: 'up_to_date' },
          expectedProtocol: 1,
        });
        fs.writeFileSync(trampPath, '\uFEFF' + trampCode, 'utf8');
        const splatRes = JSON.parse(
          execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', trampPath, ...wire], {
            encoding: 'utf8',
            windowsHide: true,
          }).trim()
        );
        assert.equal(splatRes.Action, 'ApplyInPlaceSettings');
        assert.equal(splatRes.DriveLetter, 'R');
        assert.equal(splatRes.Label, '-Action', '@p splat must preserve leading-dash value "-Action" without treating it as a switch');
        assert.equal(splatRes.ForceDismount, true);
        assert.equal(splatRes.HasUninstallDriver, false, 'Omitted switch must preserve $PSBoundParameters.ContainsKey false');
      } finally {
        fs.rmSync(splatTmp, { recursive: true, force: true });
      }

      // 16e. clean_uninstall uses authoritativeCatalog only, whereas clean_reinstall_pinned on mount triggers requiresCatalogSync for advisory-only release
      const cryptoMod = await import('node:crypto');
      const advZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-adv-20260701') }]);
      const advSha = cryptoMod.createHash('sha256').update(advZip).digest('hex');
      const advUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260701/AIMtk.zip';
      const authRel20260420 = CANONICAL_CATALOG.releases['20260420'];
      const advCatalog = {
        schemaVersion: 1,
        catalogVersion: 2,
        defaultVersion: '20260701',
        releases: {
          '20260420': authRel20260420,
          '20260701': {
            url: advUrl,
            bytes: advZip.length,
            archiveSha256: advSha,
            installedFiles: authRel20260420.installedFiles,
          },
        },
      };

      const fxSync = await createIsolatedFixture({ mountSubst: false });
      try {
        fs.writeFileSync(
          path.join(fxSync.handle.dataDir, 'advisory-catalog.json'),
          JSON.stringify({ checkedAt: Date.now(), latestTag: 'v3.1.0', schemaVersion: 1, catalog: advCatalog })
        );

        const fetchedUrls = [];
        fxSync.setFetchImpl(async (url) => {
          fetchedUrls.push(url);
          if (url === advUrl) return { ok: true, status: 200, arrayBuffer: async () => advZip };
          return { ok: false, status: 404 };
        });

        // clean_uninstall uses authoritativeCatalog (20260420), NOT advisory default (20260701)
        const cfgPath = path.join(fxSync.handle.dataDir, 'config.json');
        fs.writeFileSync(
          cfgPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'active',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fxSync.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        fxSync.setProbeState({
          aimToolkit: {
            installed: true,
            version: '20260420',
            rebootPending: false,
            trust: { status: 'signature_invalid', installedVersion: '20260420', signatureErrors: ['bad'], changedFiles: [] },
          },
          aimDisks: [{ driveLetter: fxSync.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [],
          recommendedDriveLetter: fxSync.ramDrive,
        });
        const rCleanUninst = await fxSync.apiPost('/api/action', {
          action: 'uninstall',
          uninstallDriver: true,
          aimTrustResolution: 'clean_uninstall',
          confirmCleanReinstall: true,
        });
        assert.equal(rCleanUninst.status, 409);
        assert.equal(rCleanUninst.json.code, 'AIM_PINNED_UNAVAILABLE');
        assert.ok(fetchedUrls.includes(authRel20260420.url), 'clean_uninstall must fetch from authoritativeCatalog');
        assert.equal(fetchedUrls.includes(advUrl), false, 'clean_uninstall must NOT fetch advisory-only defaultVersion');

        // clean_reinstall_pinned on mount acquires advisory default (20260701) and triggers mandatory SelfUpdate in trampoline
        fs.writeFileSync(
          cfgPath,
          JSON.stringify({
            schemaVersion: 1,
            state: 'unmounted',
            ownershipMode: 'managed',
            pendingJob: null,
            volume: { driveLetter: fxSync.ramDrive, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' },
            build: { rootSubfolder: '', ccacheEnabled: false, ccacheMaxSizeMB: 1024 },
          })
        );
        fxSync.elevRequests.length = 0;
        const rMountPin = await fxSync.apiPost('/api/action', {
          action: 'mount',
          aimTrustResolution: 'clean_reinstall_pinned',
          confirmCleanReinstall: true,
        });
        assert.equal(rMountPin.status, 200);
        assert.match(fxSync.elevRequests[0].script, /-Action SelfUpdate -MaxProtocol 1/);
        assert.equal(fxSync.elevRequests[0].script.includes('-BestEffort'), false, 'Mandatory catalog sync must omit -BestEffort');
        assert.match(fxSync.elevRequests[0].reason, /\[Mandatory Provisioner\/Catalog Sync\]/);
      } finally {
        await fxSync.cleanup();
      }
    },
  },

  {
    name: '12. R2 & R4 PowerShell helpers: Test-PfroHasAimRebootTrigger *.old PFRO filter, probe-migration.ps1 & warmup-vm-memory.ps1',
    fn: async () => {
      const fx = await createIsolatedFixture({ mountSubst: true });
      try {
        const psDir = path.join(REPO_ROOT, 'sidecars', 'manager', 'ps');
        const toolsDir = path.join(REPO_ROOT, 'tools');
        const psPrimitivesPath = path.join(REPO_ROOT, 'shared', 'ps', 'PsPrimitives.ps1');
        const aimRoCommonPath = path.join(REPO_ROOT, 'provisioner', 'lib', 'AimReadOnlyCommon.ps1');
        const aimDiscoveryPath = path.join(REPO_ROOT, 'provisioner', 'lib', 'AimDiscovery.ps1');

        // 12a+12b+12c. Combined single cold-PS session: Test-PfroHasAimRebootTrigger + 3x probe-migration.ps1 + warmup-vm-memory.ps1
        const pfroCases = [
          ['*1\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.old', ''],
          ['\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.old', '\\??\\C:\\Program Files\\AIM Toolkit\\RamDyn.exe'],
          ['\\??\\C:\\Program Files\\AIM Toolkit\\aim_ll.exe', ''],
          ['\\??\\C:\\Windows\\System32\\drivers\\phdskmnt.sys', ''],
        ];

        const ramRoot = `${fx.ramDrive}:\\`;
        fs.mkdirSync(path.join(ramRoot, 'rambuild', 'builds'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'rambuild', 'cache'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'rambuild', 'plugins'), { recursive: true });
        fs.mkdirSync(path.join(ramRoot, 'rambuild', 'temp'), { recursive: true });
        fs.writeFileSync(path.join(ramRoot, 'rambuild', 'temp', 'scratch.tmp'), Buffer.alloc(2048));
        fs.mkdirSync(path.join(ramRoot, 'rambuild', 'tests', 'user_1001', 'run-1'), { recursive: true });
        fs.writeFileSync(path.join(ramRoot, 'rambuild', 'tests', 'junk.tmp'), Buffer.alloc(4096));
        fs.writeFileSync(path.join(ramRoot, 'rambuild', 'tests', 'user_1001', 'run-1', 'artifact.tmp'), Buffer.alloc(4096));

        const probeScript = path.join(psDir, 'probe-migration.ps1');
        const warmupScript = path.join(psDir, 'warmup-vm-memory.ps1');
        const b64Arg = (obj) => Buffer.from(JSON.stringify(obj), 'utf8').toString('base64');
        const baseProbeArgs = {
          currentDriveLetter: fx.ramDrive,
          targetDriveLetter: fx.ramDrive,
          sizeGB: 4,
          dynamic: true,
          blockSizeExp: 17,
          rootSubfolder: 'rambuild',
          tempRelPath: 'rambuild\\temp',
          isDriverUpgrade: false,
          maxStaticSizeGB: 8,
        };
        const artifactPath = path.join(ramRoot, 'rambuild', 'builds', 'artifact.bin');
        const combinedCmd = `
          . '${psPrimitivesPath.replace(/'/g, "''")}'
          . '${aimRoCommonPath.replace(/'/g, "''")}'
          . '${aimDiscoveryPath.replace(/'/g, "''")}'
          $cases = '${JSON.stringify(pfroCases).replace(/'/g, "''")}' | ConvertFrom-Json
          $pfroResults = @(foreach ($case in $cases) {
            [bool](Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @($case))
          })
          $probe = '${probeScript.replace(/'/g, "''")}'
          $env:CRB_PS_ARGS_B64 = '${b64Arg(baseProbeArgs)}'
          $r1 = (& $probe) | ConvertFrom-Json
          [System.IO.File]::WriteAllBytes('${artifactPath.replace(/'/g, "''")}', (New-Object byte[] 4096))
          $r2 = (& $probe) | ConvertFrom-Json
          $env:CRB_PS_ARGS_B64 = '${b64Arg({ ...baseProbeArgs, isDriverUpgrade: true })}'
          $r3 = (& $probe) | ConvertFrom-Json
          $env:CRB_PS_ARGS_B64 = '${b64Arg({ ...baseProbeArgs, dynamic: false, sizeGB: 4, maxStaticSizeGB: 2, minFreePct: 20 })}'
          $r4 = (& $probe) | ConvertFrom-Json
          $warmup = '${warmupScript.replace(/'/g, "''")}'
          $env:CRB_PS_ARGS_B64 = '${b64Arg({ toolsDir, neededMB: 0 })}'
          $wRes = (& $warmup) | ConvertFrom-Json
          [ordered]@{ pfro = $pfroResults; plans = @($r1, $r2, $r3, $r4); warmup = $wRes } | ConvertTo-Json -Depth 6 -Compress
        `;
        const combinedEnv = { ...process.env, CACHED_RAM_BUILD_DATA_DIR: fx.handle.dataDir };
        delete combinedEnv.ANTIGRAVITY_EXECUTABLE_DATA_DIR;
        const {
          pfro: pfroResults,
          plans: [planEmpty, planWithData, planUpgrade, planStaticTooBig],
          warmup: warmupRes,
        } = JSON.parse(
          execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', combinedCmd], {
            encoding: 'utf8',
            env: combinedEnv,
            windowsHide: true,
          }).trim()
        );
        assert.deepEqual(pfroResults, [false, true, true, true]);
        assert.equal(planEmpty.hasUserData, false, 'Empty skeleton dirs + temp files must yield hasUserData: false');
        assert.equal(planEmpty.userDataBytes, 0);
        assert.equal(planEmpty.neededMB, 0);
        assert.equal(planEmpty.inRamEligible, true);
        assert.ok(/^[A-Z]$/.test(planEmpty.tempRamDriveLetter || ''), 'Expected spare tempRamDriveLetter');
        assert.equal(planEmpty.onDisk.eligible, true, `Expected persistent on-disk staging eligible: ${JSON.stringify(planEmpty.onDisk)}`);
        assert.notEqual(
          String(planEmpty.onDisk.stagingDrive || '').toUpperCase(),
          `${fx.ramDrive}:`,
          'Staging drive must never select the RAMDisk drive'
        );

        assert.equal(planWithData.hasUserData, true);
        assert.equal(planWithData.userDataBytes, 4096);
        assert.equal(planWithData.neededMB, 513);
        assert.equal(planWithData.minFreePct, 10);
        assert.equal(planWithData.fitsStaticCap, true);
        assert.equal(planWithData.fitsTargetHeadroom, true);
        assert.equal(planWithData.fitsInNewSize, true);

        assert.equal(planUpgrade.inRamEligible, false, 'Driver upgrade must disallow TempRamDisk');
        assert.equal(planUpgrade.onDisk.eligible, false, 'Driver upgrade must disallow On-Disk staging');
        assert.equal(planUpgrade.inRamReason, 'Data migration is not offered for AIM Toolkit driver upgrades.');

        assert.equal(planStaticTooBig.minFreePct, 20);
        assert.equal(planStaticTooBig.fitsStaticCap, false);
        assert.equal(planStaticTooBig.fitsInNewSize, false);
        assert.equal(planStaticTooBig.inRamEligible, false, 'Unified fitsInNewSize=false must block In-RAM migration');
        assert.equal(planStaticTooBig.onDisk.eligible, false, 'Unified fitsInNewSize=false must block On-Disk migration');

        assert.equal(warmupRes.ok, true);
        assert.equal(typeof warmupRes.finalFreeCommitMB, 'number');
        assert.equal(warmupRes.hotAddedMB, 0);
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '13. R3 Tier 2 SetVolumeLabel & direct 1-copy MoveDriveLetter (warmup stall, MIGRATION_CONFIRM_REQUIRED, REBOOT_REQUIRED & subfolder)',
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

      let mockPlan = {
        userDataBytes: 1024,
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
        inRamEligible: true,
        inRamReason: '',
        needsVmWarmup: false,
        directMoveEligible: true,
        onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
      };
      let mockWarmup = { ok: true, finalFreeCommitMB: 8192, hotAddedMB: 0, reason: '' };
      let warmupCalls = 0;

      const fx = await createIsolatedFixture({
        mountSubst: true,
        runPsProjectJunctionHelper: nodeProjectJunctionHelper,
        probeMigration: async () => mockPlan,
        warmupVmMemory: async () => {
          warmupCalls++;
          return mockWarmup;
        },
      });

      let newDrive = null;
      let newSubst = false;
      try {
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' }],
          defenderAvailable: true,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });

        const projDir = path.join(fx.workRoot, 'R3MoveProj');
        fs.mkdirSync(projDir, { recursive: true });
        fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
        const projKey = seedProjectJunctionFixture({
          projDir,
          ramDrive: fx.ramDrive,
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: false,
        });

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

        // 13a. Combined ApplyInPlaceSettings (SetVolumeLabel + SetDefenderExclusion) in 1 UAC prompt
        fx.elevRequests.length = 0;
        fx.explorerRefreshes.length = 0;
        const rLbl = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { label: 'TIER2_LBL', defenderExclusion: true },
        });
        assert.equal(rLbl.status, 200);
        assert.equal(rLbl.json.tier, 'in-place');
        assert.equal(rLbl.json.state.config.volume.label, 'TIER2_LBL');
        assert.equal(rLbl.json.state.config.volume.defenderExclusion, true);
        assert.equal(fx.elevRequests.length, 1, 'Expected single combined ApplyInPlaceSettings UAC call');
        assert.equal(fx.elevRequests[0].args[1], 'ApplyInPlaceSettings');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-Label') + 1], 'TIER2_LBL');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-SetDefenderExclusion') + 1], '1');
        assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: fx.ramDrive, oldDriveLetter: null }]);

        // 13b. MoveDriveLetter: MIGRATION_CONFIRM_REQUIRED (409) when headroom insufficient BEFORE UAC
        newDrive = await withSubstAllocationLock(async () => getFreeDriveLetters([fx.ramDrive])[0]);
        fx.elevRequests.length = 0;
        mockPlan = { ...mockPlan, potentialHeadroomMB: 256, directMoveNeededMB: 513, neededMB: 513 };
        const rLowHeadroom = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: newDrive },
        });
        assert.equal(rLowHeadroom.status, 409);
        assert.equal(rLowHeadroom.json.code, 'MIGRATION_CONFIRM_REQUIRED');
        assert.ok(rLowHeadroom.json.migrationPlan);
        assert.equal(fx.elevRequests.length, 0, 'Insufficient headroom must abort before UAC');

        // 13c. MoveDriveLetter: VM_WARMUP_STALLED (409) when Hyper-V warmup stalls BEFORE UAC
        mockPlan = {
          ...mockPlan,
          vmDynamicMemoryEnabled: true,
          freeCommitMB: 200,
          potentialHeadroomMB: 4096,
          neededMB: 1024,
          directMoveNeededMB: 1024,
        };
        mockWarmup = { ok: false, finalFreeCommitMB: 400, hotAddedMB: 200, reason: 'Host ballooning stalled' };
        warmupCalls = 0;
        const rStall = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: newDrive },
        });
        assert.equal(rStall.status, 409);
        assert.equal(rStall.json.code, 'VM_WARMUP_STALLED');
        assert.equal(rStall.json.migrationPlan.freeCommitMB, 400);
        assert.equal(warmupCalls, 1);
        assert.equal(fx.elevRequests.length, 0, 'VM warmup stall must abort before UAC');
        assert.equal(rStall.json.state.config.state, 'active');

        // 13d. MoveDriveLetter: REBOOT_REQUIRED persists previousDriveLetter
        mockPlan = { ...mockPlan, vmDynamicMemoryEnabled: false, freeCommitMB: 8192, potentialHeadroomMB: 8192 };
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
          ],
        }));
        const rMoveReb = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: newDrive },
        });
        assert.equal(rMoveReb.status, 200);
        assert.equal(rMoveReb.json.rebootRequired, true);
        assert.equal(rMoveReb.json.state.config.state, 'reboot_required');
        assert.equal(rMoveReb.json.state.config.pendingPostRebootMount.previousDriveLetter, fx.ramDrive);

        // 13e. MoveDriveLetter direct 1-copy success + subfolderChanged + junction relink
        const cfgActive = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
        cfgActive.state = 'active';
        cfgActive.pendingPostRebootMount = null;
        cfgActive.volume.driveLetter = fx.ramDrive;
        fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(cfgActive));

        const newBacking = path.join(fx.root, 'r3NewBacking');
        fs.mkdirSync(newBacking, { recursive: true });
        fx.elevRequests.length = 0;
        fx.explorerRefreshes.length = 0;
        fx.setElevHandler(async () => {
          fs.cpSync(path.join(`${fx.ramDrive}:\\`, 'builds'), path.join(newBacking, 'subnew', 'builds'), { recursive: true });
          await allocateSubstDrive(newBacking, { driveLetter: newDrive });
          newSubst = true;
          return {
            httpStatus: 200,
            events: [
              { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${newDrive}: OLD_DRIVE=${fx.ramDrive}:\n` } },
              { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
            ],
          };
        });
        const rMoveOk = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: newDrive },
          build: { rootSubfolder: 'subnew' },
        });
        assert.equal(rMoveOk.status, 200);
        assert.equal(rMoveOk.json.tier, 'in-place');
        assert.equal(fx.elevRequests[0].args[1], 'MoveDriveLetter');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-TempRelPath') + 1], 'temp');
        assert.equal(fx.elevRequests[0].args[fx.elevRequests[0].args.indexOf('-NewTempRelPath') + 1], 'subnew\\temp');
        assert.equal(rMoveOk.json.state.config.volume.driveLetter, newDrive);
        assert.equal(rMoveOk.json.state.config.build.rootSubfolder, 'subnew');
        assert.deepEqual(fx.explorerRefreshes, [{ driveLetter: newDrive, oldDriveLetter: fx.ramDrive }]);

        const relinked = readJunctionTarget(path.join(projDir, '.pio'));
        assert.equal(relinked.toLowerCase(), path.join(`${newDrive}:\\`, 'subnew', 'builds', projKey, '.pio').toLowerCase());

        // 13f. Drive-letter move with confirmRebuild=true, migrationMode='in-ram', preserveData=true, forceDismount=true
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));

        mockPlan = { ...mockPlan, directMoveEligible: true, inRamEligible: true, vmDynamicMemoryEnabled: false, freeCommitMB: 8192, potentialHeadroomMB: 8192 };
        fx.elevRequests.length = 0;
        const rMoveInRamDirect = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: fx.ramDrive },
          confirmRebuild: true,
          migrationMode: 'in-ram',
          preserveData: true,
          forceDismount: true,
        });
        assert.equal(rMoveInRamDirect.status, 200);
        assert.equal(fx.elevRequests[0].args[1], 'MoveDriveLetter');
        assert.ok(fx.elevRequests[0].args.includes('-ForceDismount=true'));

        mockPlan = { ...mockPlan, directMoveEligible: false, inRamEligible: true };
        fx.elevRequests.length = 0;
        const rMoveInRamFallback = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { driveLetter: newDrive },
          confirmRebuild: true,
          migrationMode: 'in-ram',
          preserveData: true,
          forceDismount: true,
        });
        assert.equal(rMoveInRamFallback.status, 200);
        const fbArgs = fx.elevRequests[0].args;
        assert.equal(fbArgs[fbArgs.indexOf('-Action') + 1], 'Rebuild');
        assert.equal(fbArgs[fbArgs.indexOf('-MigrationMode') + 1], 'TempRamDisk');
        assert.ok(fbArgs.includes('-ForceDismount=true'));
      } finally {
        if (newSubst && newDrive) removeSubst(newDrive);
        await fx.cleanup();
      }
    },
  },

  {
    name: '14. R4 POST /api/migration-plan non-blocking & Rebuild migrationMode + VM warmup',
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

      const mockPlan = {
        userDataBytes: 2048,
        hasUserData: true,
        neededMB: 1024,
        directMoveNeededMB: 1024,
        estimatedWriteMB: 1,
        freeCommitMB: 500,
        totalPhysMB: 4096,
        vmDynamicMemoryEnabled: true,
        maxMemoryMB: 8192,
        potentialHeadroomMB: 4000,
        tempRamDriveLetter: 'Z',
        fitsInNewSize: true,
        inRamEligible: true,
        inRamReason: '',
        needsVmWarmup: true,
        directMoveEligible: true,
        onDisk: { eligible: true, stagingBase: 'C:\\AuthStage', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
      };
      let mockWarmup = { ok: true, finalFreeCommitMB: 1500, hotAddedMB: 1000, reason: '' };
      let releaseSlowAction;
      let enteredSlowAction;
      const slowActionGate = new Promise((r) => { releaseSlowAction = r; });
      const enteredSlowActionP = new Promise((r) => { enteredSlowAction = r; });

      const fx = await createIsolatedFixture({
        mountSubst: true,
        probeMigration: async () => mockPlan,
        warmupVmMemory: async () => mockWarmup,
      });

      try {
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true, sizeGB: 4, dynamic: true, blockSizeExp: 17, label: 'RAMBUILD' }],
          defenderAvailable: true,
          freeDriveLetters: [],
          recommendedDriveLetter: fx.ramDrive,
        });

        // /api/migration-plan succeeds without mutating config.json and does not block on actionInFlight
        const rPlan1 = await fx.apiPost('/api/migration-plan', { sizeGB: 8, dynamic: true, minFreePct: 15 });
        assert.equal(rPlan1.status, 200);
        assert.equal(rPlan1.json.plan.tempRamDriveLetter, 'Z');
        assert.equal(fs.existsSync(path.join(fx.handle.dataDir, 'config.json')), false, '/api/migration-plan must not create config.json');
        assert.equal((await fx.apiPost('/api/migration-plan', { sizeGB: 0 })).status, 400);
        assert.equal((await fx.apiPost('/api/migration-plan', { targetDriveLetter: 'C' })).status, 400);
        for (const badMinPct of [4, 21, 10.5, 'bad']) {
          assert.equal((await fx.apiPost('/api/migration-plan', { sizeGB: 8, minFreePct: badMinPct })).status, 400, `Expected 400 for minFreePct=${JSON.stringify(badMinPct)}`);
        }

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

        fx.setElevHandler(async () => {
          enteredSlowAction();
          await slowActionGate;
          return {
            httpStatus: 200,
            events: [
              { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
              { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
            ],
          };
        });
        const slowDefP = fx.apiPost('/api/action', { action: 'apply-settings', volume: { defenderExclusion: true } });
        await enteredSlowActionP;
        const rPlanDuringAction = await fx.apiPost('/api/migration-plan', { sizeGB: 8 });
        assert.equal(rPlanDuringAction.status, 200, '/api/migration-plan must not block on actionInFlight');
        releaseSlowAction();
        await slowDefP;

        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));

        // Warmup stall on Rebuild aborts with 409 VM_WARMUP_STALLED before UAC
        fx.elevRequests.length = 0;
        mockWarmup = { ok: false, finalFreeCommitMB: 700, hotAddedMB: 200, reason: 'Balloon stalled' };
        const rStallReb = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8 },
          confirmRebuild: true,
          migrationMode: 'in-ram',
          preserveData: true,
        });
        assert.equal(rStallReb.status, 409);
        assert.equal(rStallReb.json.code, 'VM_WARMUP_STALLED');
        assert.equal(fx.elevRequests.length, 0);

        // Warmup succeeds -> TempRamDisk passed to Rebuild
        mockWarmup = { ok: true, finalFreeCommitMB: 1500, hotAddedMB: 1000, reason: '' };
        const rInRamOk = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8 },
          confirmRebuild: true,
          migrationMode: 'in-ram',
          preserveData: true,
        });
        assert.equal(rInRamOk.status, 200);
        const args1 = fx.elevRequests.at(-1).args;
        assert.equal(args1[args1.indexOf('-MigrationMode') + 1], 'TempRamDisk');

        // On-disk staging passes -MigrationMode OnDisk -StagingDir
        const rOnDiskOk = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 10 },
          confirmRebuild: true,
          migrationMode: 'on-disk',
          preserveData: true,
        });
        assert.equal(rOnDiskOk.status, 200);
        const args2 = fx.elevRequests.at(-1).args;
        assert.equal(args2[args2.indexOf('-MigrationMode') + 1], 'OnDisk');
        assert.equal(args2[args2.indexOf('-StagingDir') + 1], 'C:\\AuthStage');

        // Unified fitsInNewSize === false blocks BOTH In-RAM and On-Disk migration before UAC
        mockPlan.fitsInNewSize = false;
        mockPlan.fitsTargetHeadroom = false;
        mockPlan.inRamEligible = false;
        mockPlan.inRamReason = 'Target volume headroom insufficient';
        mockPlan.onDisk = { ...mockPlan.onDisk, eligible: false, reason: 'Target volume headroom insufficient' };
        const elevCountBeforeFit = fx.elevRequests.length;
        for (const mode of ['in-ram', 'on-disk', 'auto']) {
          const rNoFit = await fx.apiPost('/api/action', {
            action: 'apply-settings',
            volume: { sizeGB: 1 },
            confirmRebuild: true,
            migrationMode: mode,
            preserveData: true,
          });
          assert.equal(rNoFit.status, 409, `fitsInNewSize=false must return 409 MIGRATION_CONFIRM_REQUIRED for migrationMode=${mode}`);
          assert.equal(rNoFit.json.code, 'MIGRATION_CONFIRM_REQUIRED');
        }
        assert.equal(fx.elevRequests.length, elevCountBeforeFit, 'fitsInNewSize=false must abort before UAC');
      } finally {
        await fx.cleanup();
      }
    },
  },

  {
    name: '17. Wave 2 & 3: previousRootSubfolder post-reboot relink, -TempRelPath forwarding & CleanReinstall Q4 staging skip',
    fn: async () => {
      // 17a. config.mjs normalizePendingPostRebootMount preserves & validates previousRootSubfolder and rootSubfolder
      const normValid = normalizeConfig({
        state: 'reboot_required',
        pendingPostRebootMount: {
          driveLetter: 'r',
          previousDriveLetter: 'r',
          previousRootSubfolder: 'work/old_sub',
          rootSubfolder: 'work/new_sub',
          sizeGB: 4,
          dynamic: true,
          blockSizeExp: 17,
          label: 'RAMBUILD',
        },
      });
      assert.equal(normValid.pendingPostRebootMount.previousRootSubfolder, 'work\\old_sub');
      assert.equal(normValid.pendingPostRebootMount.rootSubfolder, 'work\\new_sub');

      const normInvalid = normalizeConfig({
        state: 'reboot_required',
        pendingPostRebootMount: {
          driveLetter: 'r',
          previousRootSubfolder: '../escape',
          rootSubfolder: 'builds',
          sizeGB: 4,
          dynamic: true,
          blockSizeExp: 17,
          label: 'RAMBUILD',
        },
      });
      assert.equal(normInvalid.pendingPostRebootMount.previousRootSubfolder, '');
      assert.equal(normInvalid.pendingPostRebootMount.rootSubfolder, '');

      // 17b. Install forwards -TempRelPath, same-drive Rebuild REBOOT_REQUIRED persists previousRootSubfolder,
      //      finish-post-reboot-mount forwards -TempRelPath & relinks same-drive subfolder change, and CleanReinstall skips OnDisk staging
      let probeCalls = 0;
      const fx = await createIsolatedFixture({
        mountSubst: true,
        runPsProjectJunctionHelper: nodeProjectJunctionHelper,
        probeMigration: async () => {
          probeCalls += 1;
          return {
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
            tempRamDriveLetter: null,
            fitsInNewSize: true,
            inRamEligible: false,
            inRamReason: 'Simulated',
            needsVmWarmup: false,
            directMoveEligible: true,
            onDisk: { eligible: true, stagingBase: 'C:\\Stage', stagingDrive: 'C:', freeBytes: 1e11, estimatedWriteMB: 1, reason: '' },
          };
        },
      });
      try {
        const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
        const latestUrl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip';
        const cryptoMod = await import('node:crypto');
        const latestZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-q4') }]);
        const latestSha = cryptoMod.createHash('sha256').update(latestZip).digest('hex');
        fx.setFetchImpl(async (url) => {
          if (url === sfUrl) {
            return {
              ok: true,
              status: 200,
              json: async () => ({ release: { filename: '/20260501/AIMtk.zip', sha256sum: latestSha, bytes: latestZip.length, url: latestUrl } }),
            };
          }
          if (url === latestUrl) {
            return { ok: true, status: 200, arrayBuffer: async () => latestZip };
          }
          return { ok: false, status: 404 };
        });

        const verifiedTrust = {
          status: 'verified',
          installedVersion: '20260420',
          recordedVersion: '20260420',
          manifestSha256: 'A'.repeat(64),
          recordedManifestSha256: 'A'.repeat(64),
          signatureErrors: [],
          changedFiles: [],
        };
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });

        // Install with multi-segment rootSubfolder forwards -TempRelPath
        fx.elevRequests.length = 0;
        const rInst = await fx.apiPost('/api/action', {
          action: 'install',
          driveLetter: fx.ramDrive,
          rootSubfolder: 'work/old_sub',
          installCcache: false,
        });
        assert.equal(rInst.status, 200);
        const instArgs = fx.elevRequests[0].args;
        assert.equal(instArgs[instArgs.indexOf('-TempRelPath') + 1], 'work\\old_sub\\temp');

        // Seed tracked project under R:\work\old_sub
        const projDir = path.join(fx.workRoot, 'SubfolderRebootProj');
        fs.mkdirSync(projDir, { recursive: true });
        fs.writeFileSync(path.join(projDir, 'platformio.ini'), '[env:esp01]\n');
        const projKey = seedProjectJunctionFixture({
          projDir,
          ramDrive: fx.ramDrive,
          rootSubfolder: 'work\\old_sub',
          appDataDir: fx.appDataDir,
          dirs: ['.pio'],
          stack: 'PlatformIO',
          isGit: false,
        });

        // CleanReinstall volume Rebuild skips OnDisk staging (Q4) AND persists previousRootSubfolder on REBOOT_REQUIRED
        const driftedTrust = {
          status: 'drifted',
          installedVersion: '20260420',
          recordedVersion: '20260420',
          manifestSha256: 'B'.repeat(64),
          recordedManifestSha256: 'A'.repeat(64),
          signatureErrors: [],
          changedFiles: [{ name: 'ramdyn.exe', kind: 'modified', recordedSha256: 'A'.repeat(64), actualSha256: 'B'.repeat(64) }],
        };
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: driftedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });
        fx.elevRequests.length = 0;
        probeCalls = 0;
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: '[cached-ram-build] STATUS=REBOOT_REQUIRED\n' } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'REBOOT' } },
          ],
        }));
        const rRebBoot = await fx.apiPost('/api/action', {
          action: 'apply-settings',
          volume: { sizeGB: 8 },
          build: { rootSubfolder: 'work/new_sub' },
          confirmRebuild: true,
          migrationMode: 'on-disk',
          preserveData: true,
          aimTrustResolution: 'clean_reinstall_latest',
          confirmCleanReinstall: true,
          allowUnpinnedInstaller: true,
        });
        assert.equal(rRebBoot.status, 200);
        assert.equal(probeCalls, 0, 'Q4 CleanReinstall rebuild must skip probeMigration / OnDisk staging');
        const rebArgs = fx.elevRequests[0].args;
        assert.equal(rebArgs[rebArgs.indexOf('-MigrationMode') + 1], 'None');
        assert.equal(rebArgs.includes('-StagingDir'), false);
        assert.equal(rebArgs[rebArgs.indexOf('-TempRelPath') + 1], 'work\\old_sub\\temp');
        assert.equal(rebArgs[rebArgs.indexOf('-NewTempRelPath') + 1], 'work\\new_sub\\temp');

        const savedCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
        assert.equal(savedCfg.state, 'reboot_required');
        assert.equal(savedCfg.pendingPostRebootMount.driveLetter, fx.ramDrive);
        assert.equal(savedCfg.pendingPostRebootMount.previousDriveLetter, fx.ramDrive);
        assert.equal(savedCfg.pendingPostRebootMount.previousRootSubfolder, 'work\\old_sub');
        assert.equal(savedCfg.pendingPostRebootMount.rootSubfolder, 'work\\new_sub');

        // Reload via fresh configStore to verify config.mjs load/save preservation
        const cfgPath = path.join(fx.handle.dataDir, 'config.json');
        const reloadedCfg = normalizeConfig(JSON.parse(fs.readFileSync(cfgPath, 'utf8')));
        assert.equal(reloadedCfg.pendingPostRebootMount.previousRootSubfolder, 'work\\old_sub');
        assert.equal(reloadedCfg.pendingPostRebootMount.rootSubfolder, 'work\\new_sub');

        // finish-post-reboot-mount on SAME drive forwards -TempRelPath and relinks old_sub -> new_sub
        fx.setProbeState({
          aimToolkit: { installed: true, version: '20260420', rebootPending: false, trust: verifiedTrust },
          aimDisks: [{ driveLetter: fx.ramDrive, mounted: true }],
          defenderAvailable: false,
          freeDriveLetters: [fx.ramDrive],
          recommendedDriveLetter: fx.ramDrive,
        });
        fx.elevRequests.length = 0;
        fx.setElevHandler(async () => ({
          httpStatus: 200,
          events: [
            { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
            { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
          ],
        }));
        const rFinish = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
        assert.equal(rFinish.status, 200, `finish-post-reboot-mount failed: ${JSON.stringify(rFinish.json)}`);
        const mountArgs = fx.elevRequests[0].args;
        assert.equal(mountArgs[mountArgs.indexOf('-Action') + 1], 'Mount');
        assert.equal(mountArgs[mountArgs.indexOf('-TempRelPath') + 1], 'work\\new_sub\\temp');
        assert.equal(rFinish.json.state.config.state, 'active');
        assert.equal(rFinish.json.state.config.build.rootSubfolder, 'work\\new_sub');
        assert.equal(rFinish.json.state.config.pendingPostRebootMount, null);

        const relinked = readJunctionTarget(path.join(projDir, '.pio'));
        assert.equal(
          relinked.toLowerCase(),
          path.join(`${fx.ramDrive}:\\`, 'work', 'new_sub', 'builds', projKey, '.pio').toLowerCase(),
          'finish-post-reboot-mount must relink same-drive junctions when previousRootSubfolder !== nextRootSubfolder'
        );
      } finally {
        await fx.cleanup();
      }
    },
  },
], { salt: 'crb-sidecar-migration-trust' });
