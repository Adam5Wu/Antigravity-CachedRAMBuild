import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { StringDecoder } from 'node:string_decoder';
import { queryCurrentUserSid, readJsonSafe, runPowerShellJson, stripBom } from './fsSafe.mjs';
import { DRIVE_LETTER_RE, USER_SID_RE } from './config.mjs';
import { isPidAliveBasic } from './locks.mjs';

export const DEFAULT_RUNNER_PATH = 'C:\\Program Files\\AgentElevation\\Invoke-ElevatedRunner.ps1';
export const UNPINNED_INSTALLER_WARNING_BANNER =
  '[WARNING: UNPINNED AIM INSTALLER — installing non-pinned AIM Toolkit archive (unsigned config.exe / RamDiskUI.exe / RamDyn.exe)]';
export const TRUST_REFRESH_WARNING_BANNER =
  '[WARNING: REFRESH TRUSTED AIM HASHES — recording modified or unrecorded on-disk AIM binaries into HKLM]';
export const CLEAN_REINSTALL_WARNING_BANNER =
  '[WARNING: CLEAN RE-INSTALL AIM TOOLKIT — dismounting all AIM RAMDisks, purging C:\\Program Files\\AIM Toolkit, and reinstalling]';
export const CLEAN_UNINSTALL_WARNING_BANNER =
  '[WARNING: VERIFIED CLEAN UNINSTALL AIM TOOLKIT — dismounting AIM RAMDisks and purging C:\\Program Files\\AIM Toolkit via staged verified binaries]';

export function toPublicElevatedExecPrereq(internal) {
  return {
    status: internal?.status || 'not_installed',
    ready: Boolean(internal?.ready),
    runnerPath: internal?.runnerPath || DEFAULT_RUNNER_PATH,
    runnerExists: Boolean(internal?.runnerExists),
    remediation: internal?.remediation || '',
  };
}

export function buildElevatedReason(baseReason, opts = {}) {
  const o = opts && typeof opts === 'object' ? opts : {};
  const lines = [];
  if (o.cleanReinstall) {
    lines.push(CLEAN_REINSTALL_WARNING_BANNER);
    if (Array.isArray(o.affectedDiskLetters) && o.affectedDiskLetters.length > 0) {
      lines.push(`Affected RAMDisks (files wiped): ${o.affectedDiskLetters.map((d) => `${d}:`).join(', ')}`);
    }
  } else if (o.cleanUninstall) {
    lines.push(CLEAN_UNINSTALL_WARNING_BANNER);
    if (Array.isArray(o.affectedDiskLetters) && o.affectedDiskLetters.length > 0) {
      lines.push(`Affected RAMDisks (files wiped): ${o.affectedDiskLetters.map((d) => `${d}:`).join(', ')}`);
    }
  }
  if (o.allowUnpinnedInstaller) {
    lines.push(UNPINNED_INSTALLER_WARNING_BANNER);
    if (o.installerSha256) {
      lines.push(`Archive SHA-256: ${String(o.installerSha256).slice(0, 16)}…`);
    }
  }
  if (o.refreshTrustedAimHashes) {
    lines.push(TRUST_REFRESH_WARNING_BANNER);
    if (o.expectedInstalledDigest) {
      lines.push(`Manifest SHA-256: ${String(o.expectedInstalledDigest).slice(0, 16)}…`);
    }
    if (Array.isArray(o.changedSummary) && o.changedSummary.length > 0) {
      lines.push(`Changed binaries: ${o.changedSummary.join(', ')}`);
    }
  }
  lines.push(baseReason);
  return lines.join('\n');
}

export function formatElevatedFailure(res) {
  const ec = Number(res?.exitCode);
  if (ec === 1223) return 'Elevation was denied by user (1223).';
  if (ec === 1201) return 'Elevation request was cancelled (1201).';
  if (ec === 1207) return 'Elevated process was terminated (1207).';
  if (ec === 1460) return 'Click-1 approval timed out (1460).';
  if (ec === 1202) return 'Interactive session unavailable (1202). Unlock WinSta0\\Default and retry.';
  if (ec === 1203) return 'Elevated Execution sidecar broker is unavailable (1203).';
  if (ec === 1204) return 'Elevated Execution High-IL runner is not installed (1204).';
  if (ec === 1205 || ec === 1206) return `Integrity or argument validation failed (${ec}): ${res?.message || ''}`.trim();
  return res?.message || `Provisioner failed with outcome '${res?.outcome || 'ERROR'}' (exit ${ec}).`;
}

export function assertElevatedOk(elevRes, { onError } = {}) {
  if (!elevRes?.ok) {
    const err = new Error(formatElevatedFailure(elevRes));
    err.httpStatus = elevRes?.exitCode === 1223 ? 409 : 500;
    err.exitCode = elevRes?.exitCode;
    err.outcome = elevRes?.outcome;
    if (typeof onError === 'function') {
      onError(err.message);
    }
    throw err;
  }
}

export function createElevatedClient({
  dataDir,
  elevatedDataDir,
  toolsDir,
  psDir,
  fetchFn,
  configStore,
  scanner,
  getActiveUiJob,
  setJobProgress,
  clearActiveUiJob,
  bumpSeq,
  isClosed,
  userSidOpt,
  refreshExplorerVolumeOpt,
  skipExplorerRefresh = false,
  probeProvisionerMutexOpt = null,
}) {
  let reconcileTimer = null;
  let cachedUserSid = null;

  function detectElevatedExecPrereq() {
    const runnerPath = process.env.ELEVATED_EXEC_RUNNER_PATH || DEFAULT_RUNNER_PATH;
    const elevRtPath = path.join(elevatedDataDir, 'runtime.json');
    const runnerExists = fs.existsSync(runnerPath);
    const rt = readJsonSafe(elevRtPath, null);
    const rtPid = Number(rt?.pid || 0);
    const rtPort = Number(rt?.port || 0);
    const rtToken = typeof rt?.token === 'string' ? rt.token.trim() : '';
    const brokerAlive = rtPort >= 1 && rtPort <= 65535 && rtToken.length > 0 && isPidAliveBasic(rtPid);

    let status = 'not_installed';
    let remediation =
      'Install and enable Antigravity-ElevatedExecution (elevated-exec), then run its installer to set up Invoke-ElevatedRunner.ps1.';
    if (brokerAlive && runnerExists) {
      status = 'ready';
      remediation = '';
    } else if (!runnerExists && brokerAlive) {
      status = 'runner_not_installed';
      remediation = `High-IL runner '${runnerPath}' is missing. Open the Elevated Execution side panel and install the runner.`;
    } else if (runnerExists && !brokerAlive) {
      status = 'sidecar_stopped';
      remediation = 'Elevated Execution sidecar broker is not running. Open the Elevated Execution side panel to start it.';
    }

    return {
      status,
      ready: status === 'ready',
      port: brokerAlive ? rtPort : null,
      token: brokerAlive ? rtToken : null,
      runnerPath,
      runnerExists,
      remediation,
    };
  }

  function getPublicElevatedExecPrereq() {
    return toPublicElevatedExecPrereq(detectElevatedExecPrereq());
  }

  async function invokeElevatedProvisioner(reason, psArgs) {
    const elev = detectElevatedExecPrereq();
    if (!elev.ready) {
      const err = new Error(elev.remediation || 'Elevated Execution is not ready.');
      err.code = elev.status === 'runner_not_installed' ? 1204 : 1203;
      throw err;
    }

    const provPath = path.join(toolsDir, 'Elevated-AimProvisioner.ps1');
    if (!fs.existsSync(provPath)) {
      throw new Error(`High-IL provisioner script not found: ${provPath}`);
    }
    const scriptText = stripBom(fs.readFileSync(provPath, 'utf8'));
    const scriptSha256 = crypto.createHash('sha256').update(Buffer.from(scriptText, 'utf8')).digest('hex');

    let canonicalPath = provPath;
    try {
      canonicalPath = fs.realpathSync(provPath);
    } catch {}

    const url = `http://127.0.0.1:${elev.port}/ipc/requests`;
    const body = {
      mode: 'ScriptFile',
      reason,
      script: scriptText,
      args: psArgs,
      workDir: dataDir,
      encoding: 'auto',
      normalWindow: false,
      targetMeta: {
        originalPath: provPath,
        canonicalPath,
        extension: '.ps1',
        subsystem: 'PS1',
        publisher: 'ScriptFile',
        scriptSha256,
      },
      sourceMeta: {
        conversationId: '',
        stepIndex: 0,
        toolCallId: '',
      },
    };

    const resp = await fetchFn(url, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${elev.token}`,
        'Content-Type': 'application/json; charset=utf-8',
        Accept: 'text/event-stream',
      },
      body: JSON.stringify(body),
    });

    if (!resp.ok) {
      let errJson = null;
      try {
        errJson = await resp.json();
      } catch {}
      const msg = errJson?.message || errJson?.error || `elevated-exec returned HTTP ${resp.status}`;
      const e = new Error(msg);
      e.httpStatus = resp.status;
      e.outcome = errJson?.outcome || null;
      e.exitCode = errJson?.exitCode ?? null;
      throw e;
    }

    const stdoutLines = [];
    const stderrLines = [];
    let finalOutcome = null;
    let currentEvent = 'message';
    let dataLines = [];
    const decoder = new StringDecoder('utf8');
    let lineBuf = '';

    const processLine = (rawLine) => {
      const line = rawLine.replace(/\r$/, '');
      if (line === '') {
        if (dataLines.length > 0) {
          const payloadStr = dataLines.join('\n');
          dataLines = [];
          let payload = null;
          try {
            payload = JSON.parse(payloadStr);
          } catch {
            payload = { text: payloadStr };
          }
          if (currentEvent === 'pending' || currentEvent === 'state') {
            const st = payload?.state || 'RUNNING';
            const runningMsgMap = {
              Unmount: 'Removing RAMDisk (High IL)…',
              UninstallAll: 'Removing RAMDisk & AIM Toolkit driver (High IL)…',
              UpdateAim: 'Updating AIM Toolkit (High IL)…',
              SetDefenderExclusion: 'Updating Windows Defender exclusion (High IL)…',
              SetVolumeLabel: 'Updating volume label (High IL)…',
              MoveDriveLetter: 'Moving RAMDisk drive letter (High IL)…',
              Rebuild: 'Rebuilding RAMDisk (High IL)…',
              Mount: 'Remounting RAMDisk (High IL)…',
              FinishPostRebootMount: 'Mounting RAMDisk after reboot (High IL)…',
            };
            const curJob = getActiveUiJob();
            const runningMsg = runningMsgMap[curJob?.action] || 'Provisioning RAMDisk (High IL)…';
            const msg =
              st === 'AWAITING_CLICK1'
                ? 'Awaiting Click-1 Approval in Elevated Execution…'
                : st === 'AWAITING_UAC'
                  ? 'Awaiting Windows UAC prompt…'
                  : st === 'RUNNING'
                    ? runningMsg
                    : `Queued (${st})…`;
            setJobProgress({ elevatedState: st, phase: st.toLowerCase(), message: msg });
          } else if (currentEvent === 'stdout' && payload?.text != null) {
            const txt = String(payload.text);
            for (const l of txt.split(/\r?\n/)) {
              if (l) {
                stdoutLines.push(l);
                setJobProgress({ logLine: l });
              }
            }
          } else if (currentEvent === 'stderr' && payload?.text != null) {
            const txt = String(payload.text);
            for (const l of txt.split(/\r?\n/)) {
              if (l) {
                stderrLines.push(l);
                setJobProgress({ logLine: `[stderr] ${l}` });
              }
            }
          } else if (currentEvent === 'outcome' || (currentEvent === 'done' && !finalOutcome)) {
            finalOutcome = payload;
          }
        }
        currentEvent = 'message';
        return;
      }
      if (line.startsWith(':')) return;
      if (line.startsWith('event:')) {
        currentEvent = line.slice(6).trim();
      } else if (line.startsWith('data:')) {
        dataLines.push(line.slice(5).trimStart());
      }
    };

    if (resp.body && typeof resp.body.getReader === 'function') {
      const reader = resp.body.getReader();
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        lineBuf += decoder.write(Buffer.from(value));
        const parts = lineBuf.split('\n');
        lineBuf = parts.pop() || '';
        for (const p of parts) processLine(p);
      }
      lineBuf += decoder.end();
      if (lineBuf) {
        for (const p of lineBuf.split('\n')) processLine(p);
      }
      processLine('');
    } else {
      const fullText = await resp.text();
      for (const p of fullText.split('\n')) processLine(p);
      processLine('');
    }

    const rebootRequired = stdoutLines.some((l) => l.includes('[cached-ram-build] STATUS=REBOOT_REQUIRED'));
    const exitCode = finalOutcome?.exitCode ?? 0;
    const outcome = finalOutcome?.outcome || (exitCode === 0 ? 'COMPLETED' : 'FAILED');
    return {
      ok: outcome === 'COMPLETED' && exitCode === 0,
      outcome,
      exitCode,
      message: finalOutcome?.message || '',
      rebootRequired,
      stdoutLines,
      stderrLines,
    };
  }

  async function refreshWindowsExplorerVolumeCache(newDriveLetter, oldDriveLetter = null) {
    const newLtr =
      typeof newDriveLetter === 'string' && DRIVE_LETTER_RE.test(newDriveLetter.trim())
        ? newDriveLetter.trim().toUpperCase()
        : '';
    const oldLtr =
      typeof oldDriveLetter === 'string' && DRIVE_LETTER_RE.test(oldDriveLetter.trim())
        ? oldDriveLetter.trim().toUpperCase()
        : '';
    if (typeof refreshExplorerVolumeOpt === 'function') {
      try {
        await refreshExplorerVolumeOpt({ driveLetter: newLtr || null, oldDriveLetter: oldLtr || null });
      } catch {}
      return;
    }
    if (skipExplorerRefresh || process.platform !== 'win32' || (!newLtr && !oldLtr)) {
      return;
    }
    try {
      await runPowerShellJson(
        'refresh-explorer.ps1',
        { newDriveLetter: newLtr, oldDriveLetter: oldLtr },
        { psDir, dataDir, timeoutMs: 12000 }
      );
    } catch {}
  }

  async function resolveCurrentUserSid() {
    if (userSidOpt !== undefined && userSidOpt !== null) {
      const cand = String(userSidOpt).trim();
      return USER_SID_RE.test(cand) ? cand : '';
    }
    if (cachedUserSid) return cachedUserSid;
    if (process.platform !== 'win32') {
      cachedUserSid = 'S-1-5-21-0-0-0-1000';
      return cachedUserSid;
    }
    const sid = await queryCurrentUserSid({ timeoutMs: 2000, strict: true });
    if (sid) cachedUserSid = sid;
    return sid;
  }

  async function probeProvisionerMutexState() {
    if (typeof probeProvisionerMutexOpt === 'function') {
      try {
        const res = await probeProvisionerMutexOpt();
        return { held: Boolean(res && typeof res === 'object' ? res.held : res), error: false };
      } catch (err) {
        console.warn('[elevatedClient] provisioner mutex mock probe failed:', err?.message || err);
        return { held: false, error: true };
      }
    }
    if (process.platform !== 'win32') return { held: false, error: false };
    try {
      const res = await runPowerShellJson('probe-provisioner-mutex.ps1', {}, { psDir, dataDir, timeoutMs: 25000 });
      return { held: Boolean(res?.held), error: false };
    } catch (err) {
      console.warn('[elevatedClient] provisioner mutex probe failed:', err?.message || err);
      return { held: false, error: true };
    }
  }

  async function finalizeReconciledPendingJob() {
    const sys = await scanner.detectSystemEnvironment().catch(() => null);
    await configStore.updateConfigAtomic((fresh) => {
      if (!fresh.pendingJob) return null;
      const driveLetter =
        fresh.pendingJob.targetDriveLetter || fresh.volume.driveLetter || fresh.pendingPostRebootMount?.driveLetter;
      const matchingDisk = driveLetter
        ? (sys?.aimDisks || []).find((d) => String(d.driveLetter).toUpperCase() === driveLetter.toUpperCase())
        : null;

      let nextState;
      let nextDrive = fresh.volume.driveLetter;
      let nextPostReboot = fresh.pendingPostRebootMount;

      if (matchingDisk?.mounted) {
        nextState = 'active';
        nextDrive = driveLetter.toUpperCase();
        nextPostReboot = null;
      } else if (sys?.aimToolkit?.rebootPending || fresh.pendingPostRebootMount) {
        nextState = 'reboot_required';
      } else if (fresh.volume.driveLetter && fresh.state !== 'dormant') {
        nextState = 'unmounted';
      } else {
        nextState = 'dormant';
      }

      return {
        ...fresh,
        state: nextState,
        pendingJob: null,
        pendingPostRebootMount: nextPostReboot,
        volume: {
          ...fresh.volume,
          driveLetter: nextDrive,
        },
      };
    });

    clearActiveUiJob();
    bumpSeq();
  }

  function scheduleReconcilePoll() {
    if (isClosed() || reconcileTimer) return;
    reconcileTimer = setTimeout(async () => {
      reconcileTimer = null;
      if (isClosed()) return;
      const cfg = configStore.readConfigSync();
      if (!cfg.pendingJob) {
        clearActiveUiJob();
        bumpSeq();
        return;
      }
      const probe = await probeProvisionerMutexState();
      if (isClosed()) return;
      if (probe.held || probe.error) {
        scheduleReconcilePoll();
        return;
      }
      await finalizeReconciledPendingJob().catch(() => {});
    }, 400);
    if (typeof reconcileTimer.unref === 'function') {
      reconcileTimer.unref();
    }
  }

  async function reconcilePendingJobOnStartup() {
    const cfg = configStore.readConfigSync();
    if (!cfg.pendingJob) return;

    const probe = await probeProvisionerMutexState();
    if (probe.held || probe.error) {
      setJobProgress({
        action: cfg.pendingJob.action || 'job',
        phase: 'resuming',
        message: probe.held
          ? 'Resuming monitoring of active elevated operation…'
          : 'Waiting to confirm elevated operation state…',
      });
      scheduleReconcilePoll();
      return;
    }

    await finalizeReconciledPendingJob();
  }

  function stopReconcilePoll() {
    if (reconcileTimer) {
      clearTimeout(reconcileTimer);
      reconcileTimer = null;
    }
  }

  return {
    detectElevatedExecPrereq,
    getPublicElevatedExecPrereq,
    invokeElevatedProvisioner,
    refreshWindowsExplorerVolumeCache,
    resolveCurrentUserSid,
    reconcilePendingJobOnStartup,
    stopReconcilePoll,
  };
}
