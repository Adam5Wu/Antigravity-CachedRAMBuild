import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import {
  buildStoredZip,
  createIsolatedFixture,
} from './lib/sidecarFixture.mjs';
import { UNPINNED_AIM_WARNING_BANNER } from '../sidecars/manager/elevatedClient.mjs';

test('1. Install 400 guards, SourceForge/GitHub mock fetch (ZipSlip/HTML/SHA-256) & update-aim -UpdateOnly without driveLetter', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  const savedUserProfile = process.env.USERPROFILE;
  const savedPath = process.env.PATH;
  const fakeHome = path.join(fx.root, 'fakeHome');
  fs.mkdirSync(fakeHome, { recursive: true });
  process.env.USERPROFILE = fakeHome;
  process.env.PATH = (savedPath || '').split(';').filter((seg) => seg && !fs.existsSync(path.join(seg, 'ccache.exe'))).join(';');

  try {
    for (const badSub of ['bad space', 'builds', '../x', 'CON']) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, rootSubfolder: badSub });
      assert.equal(r.status, 400);
    }
    for (const badBlock of [17.5, 'abc', 99, null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, blockSizeExp: badBlock });
      assert.equal(r.status, 400);
    }
    for (const badSize of [0, -1, 1.5, 'abc', null]) {
      const r = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, sizeGB: badSize });
      assert.equal(r.status, 400);
    }
    assert.equal((await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, label: null })).status, 400);

    fx.setProbeState({
      aimToolkit: { installed: false, version: null, rebootPending: false },
      aimDisks: [],
      defenderAvailable: true,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    const sInit = await fx.apiPost('/api/state');
    assert.equal(sInit.json.state.prerequisites.ccache.installed, false);

    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const aimZipDl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260101/AIMtk.zip';
    const validAimZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-valid-cab') }]);
    const validAimSha = crypto.createHash('sha256').update(validAimZip).digest('hex');

    let aimMode = 'html';
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ release: { filename: '/20260101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }),
        };
      }
      if (url === aimZipDl) {
        if (aimMode === 'html') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('<!DOCTYPE html><html>wait</html>') };
        if (aimMode === 'badbytes') return { ok: true, status: 200, arrayBuffer: async () => Buffer.from('short') };
        if (aimMode === 'badsha') return { ok: true, status: 200, arrayBuffer: async () => Buffer.alloc(validAimZip.length, 0x41) };
        return { ok: true, status: 200, arrayBuffer: async () => validAimZip };
      }
      if (url.includes('api.github.com/repos/ccache/ccache/releases/latest')) {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        const ccSha = crypto.createHash('sha256').update(ccZip).digest('hex');
        return {
          ok: true,
          status: 200,
          json: async () => ({
            assets: [{ name: 'ccache-4.10-windows-x86_64.zip', browser_download_url: 'https://github.com/ccache.zip', digest: `sha256:${ccSha}` }],
          }),
        };
      }
      if (url === 'https://github.com/ccache.zip') {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        return { ok: true, status: 200, arrayBuffer: async () => ccZip };
      }
      return { ok: false, status: 404 };
    });

    const rHtml = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rHtml.status, 500);
    assert.match(rHtml.json.error, /HTML interstitial/i);

    aimMode = 'badbytes';
    const rBytes = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rBytes.status, 500);
    assert.match(rBytes.json.error, /size mismatch/i);

    aimMode = 'badsha';
    const rSha = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rSha.status, 500);
    assert.match(rSha.json.error, /SHA-256 mismatch/i);

    const evilZip = buildStoredZip([{ name: '../evil.txt', data: Buffer.from('x') }, { name: 'files.cab', data: Buffer.from('MSCF') }]);
    const evilSha = crypto.createHash('sha256').update(evilZip).digest('hex');
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) return { ok: true, status: 200, json: async () => ({ release: { filename: '/20260101/AIMtk.zip', sha256sum: evilSha, bytes: evilZip.length, url: aimZipDl } }) };
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => evilZip };
      return { ok: false, status: 404 };
    });
    const rZipSlip = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: false });
    assert.equal(rZipSlip.status, 500);
    assert.match(rZipSlip.json.error, /Unsafe ZIP entry/i);

    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) return { ok: true, status: 200, json: async () => ({ release: { filename: '/20260101/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }) };
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => validAimZip };
      if (url.includes('api.github.com/repos/ccache/ccache/releases/latest')) {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        const ccSha = crypto.createHash('sha256').update(ccZip).digest('hex');
        return {
          ok: true,
          status: 200,
          json: async () => ({
            assets: [{ name: 'ccache-4.10-windows-x86_64.zip', browser_download_url: 'https://github.com/ccache.zip', digest: `sha256:${ccSha}` }],
          }),
        };
      }
      if (url === 'https://github.com/ccache.zip') {
        const ccZip = buildStoredZip([{ name: 'ccache-4.10-windows-x86_64/ccache.exe', data: Buffer.from('MZ-dummy-ccache') }]);
        return { ok: true, status: 200, arrayBuffer: async () => ccZip };
      }
      return { ok: false, status: 404 };
    });

    const rOk = await fx.apiPost('/api/action', { action: 'install', driveLetter: fx.ramDrive, installCcache: true });
    assert.equal(rOk.status, 200);
    assert.equal(rOk.json.state.config.state, 'active');
    assert.ok(fs.existsSync(path.join(fx.handle.dataDir, 'bin', 'ccache.exe')));

    // update-aim works with no driveLetter when dormant and preserves ownership/dormant state
    const curCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    curCfg.ownershipMode = 'adopted';
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(curCfg, null, 2));

    fx.elevRequests.length = 0;
    const rUpd = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true });
    assert.equal(rUpd.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-UpdateOnly'));
    assert.equal(rUpd.json.state.config.ownershipMode, 'adopted');

    const dormantCfg = JSON.parse(fs.readFileSync(path.join(fx.handle.dataDir, 'config.json'), 'utf8'));
    dormantCfg.state = 'dormant';
    dormantCfg.ownershipMode = 'managed';
    dormantCfg.volume.driveLetter = null;
    fs.writeFileSync(path.join(fx.handle.dataDir, 'config.json'), JSON.stringify(dormantCfg, null, 2));
    fx.elevRequests.length = 0;
    const rUpdDormant = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true });
    assert.equal(rUpdDormant.status, 200);
    assert.equal(rUpdDormant.json.state.config.state, 'dormant');
    assert.equal(fx.elevRequests[0].args.includes('-DriveLetter'), false, 'update-aim without driveLetter must omit -DriveLetter');
  } finally {
    if (savedUserProfile === undefined) delete process.env.USERPROFILE;
    else process.env.USERPROFILE = savedUserProfile;
    if (savedPath === undefined) delete process.env.PATH;
    else process.env.PATH = savedPath;
    await fx.cleanup();
  }
});

test('2. allowUnpinnedAim forwarding, UNPINNED_AIM_WARNING_BANNER surfacing & finish-post-reboot-mount', async () => {
  const fx = await createIsolatedFixture({ mountSubst: true });
  try {
    const sfUrl = 'https://sourceforge.net/projects/aim-toolkit/best_release.json';
    const aimZipDl = 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip';
    const validAimZip = buildStoredZip([{ name: 'files.cab', data: Buffer.from('MSCF-valid-cab') }]);
    const validAimSha = crypto.createHash('sha256').update(validAimZip).digest('hex');
    fx.setFetchImpl(async (url) => {
      if (url === sfUrl) {
        return { ok: true, status: 200, json: async () => ({ release: { filename: '/20260420/AIMtk.zip', sha256sum: validAimSha, bytes: validAimZip.length, url: aimZipDl } }) };
      }
      if (url === aimZipDl) return { ok: true, status: 200, arrayBuffer: async () => validAimZip };
      return { ok: false, status: 404 };
    });

    // 2a. install with allowUnpinnedAim: true forwards -AllowUnpinnedAimVersion and surfaces banner
    fx.setProbeState({
      aimToolkit: { installed: true, version: '20260420', rebootPending: false },
      aimDisks: [],
      defenderAvailable: false,
      freeDriveLetters: [fx.ramDrive],
      recommendedDriveLetter: fx.ramDrive,
    });
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `${UNPINNED_AIM_WARNING_BANNER}\n` } },
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));

    const rInstUnp = await fx.apiPost('/api/action', {
      action: 'install',
      driveLetter: fx.ramDrive,
      installCcache: false,
      allowUnpinnedAim: true,
    });
    assert.equal(rInstUnp.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedAimVersion'), 'install allowUnpinnedAim must forward -AllowUnpinnedAimVersion');
    assert.ok(String(fx.elevRequests[0].reason || '').includes(UNPINNED_AIM_WARNING_BANNER), 'install allowUnpinnedAim must surface unpinned banner in elevation reason');

    // 2b. update-aim & rebuild also forward -AllowUnpinnedAimVersion when allowUnpinnedAim: true
    fx.elevRequests.length = 0;
    const rUpdUnp = await fx.apiPost('/api/action', { action: 'update-aim', updateAim: true, allowUnpinnedAim: true });
    assert.equal(rUpdUnp.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedAimVersion'), 'update-aim allowUnpinnedAim must forward -AllowUnpinnedAimVersion');

    fx.elevRequests.length = 0;
    const rRebUnp = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { label: 'UNPINNED' },
      confirmRebuild: true,
      allowUnpinnedAim: true,
    });
    assert.equal(rRebUnp.status, 200);
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedAimVersion'), 'rebuild allowUnpinnedAim must forward -AllowUnpinnedAimVersion');

    // 2c. Unpinned error banner surfaced on failure
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: '[cached-ram-build] STATUS=ERROR\n' } },
        { event: 'stderr', data: { text: 'Refusing unpinned unsigned AIM binaries\n' } },
        { event: 'done', data: { outcome: 'FAILED', exitCode: 1, message: 'Unpinned AIM rejected' } },
      ],
    }));
    const rRej = await fx.apiPost('/api/action', {
      action: 'apply-settings',
      volume: { label: 'FAILPIN' },
      confirmRebuild: true,
      allowUnpinnedAim: false,
    });
    assert.equal(rRej.status, 500);
    assert.match(rRej.json.error, /unpinned/i);
    assert.equal((await fx.apiPost('/api/state')).json.state.config.state, 'active');

    // 2d. finish-post-reboot-mount consumes pendingPostRebootMount & clears it on completion
    const cfgPath = path.join(fx.handle.dataDir, 'config.json');
    const cfgReboot = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    cfgReboot.state = 'reboot_required';
    cfgReboot.pendingPostRebootMount = {
      driveLetter: fx.ramDrive,
      sizeGB: 6,
      dynamic: true,
      blockSizeExp: 17,
      label: 'POSTREBOOT',
      defenderExclusion: false,
      allowUnpinnedAim: true,
      createdAt: new Date().toISOString(),
    };
    fs.writeFileSync(cfgPath, JSON.stringify(cfgReboot, null, 2));

    fx.elevRequests.length = 0;
    fx.setElevHandler(async () => ({
      httpStatus: 200,
      events: [
        { event: 'stdout', data: { text: `${UNPINNED_AIM_WARNING_BANNER}\n` } },
        { event: 'stdout', data: { text: `[cached-ram-build] STATUS=OK DRIVE=${fx.ramDrive}:\n` } },
        { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
      ],
    }));
    const rFinish = await fx.apiPost('/api/action', { action: 'finish-post-reboot-mount' });
    assert.equal(rFinish.status, 200, `finish-post-reboot-mount failed: ${JSON.stringify(rFinish.json)}`);
    assert.equal(rFinish.json.state.config.state, 'active');
    assert.equal(rFinish.json.state.config.volume.sizeGB, 6);
    assert.equal(rFinish.json.state.config.volume.label, 'POSTREBOOT');
    assert.equal(rFinish.json.state.config.pendingPostRebootMount, null, 'pendingPostRebootMount must clear after finish-post-reboot-mount');
    assert.ok(fx.elevRequests[0].args.includes('-AllowUnpinnedAimVersion'));
  } finally {
    await fx.cleanup();
  }
});
