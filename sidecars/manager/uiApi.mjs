import fs from 'node:fs';
import path from 'node:path';
import { jsonError, registerClassicUiRoutes } from '../../shared/js/sidecarBootstrap.mjs';
import { runPowerShellJson } from './fsSafe.mjs';

export const MAX_STREAM_WAIT_MS = 15000;

function computeSafeInitialDir(rawCurrentPath) {
  if (rawCurrentPath === undefined || rawCurrentPath === null) return '';
  const trimmed = rawCurrentPath.trim();
  if (!trimmed || /^[/\\]{2}/.test(trimmed) || !/^[A-Za-z]:[\\/]/.test(trimmed)) {
    return '';
  }
  try {
    if (fs.statSync(trimmed).isDirectory()) return trimmed;
  } catch {}
  try {
    const parent = path.win32.dirname(trimmed);
    if (parent && /^[A-Za-z]:[\\/]/.test(parent) && fs.existsSync(parent)) {
      return parent;
    }
  } catch {}
  return '';
}

export function registerUiApi(
  app,
  Response,
  {
    webRoot,
    logoPath,
    bootAssetVersion,
    psDir,
    dataDir,
    getSeq,
    streamWaiters,
    getCachedSystemProbe,
    buildCachedStateSnapshotSync,
    buildStateSnapshot,
    scheduleBackgroundRefresh,
    handleAction,
    probeMigration,
    browseAimInstaller = null,
  }
) {
  let browseInFlight = false;

  registerClassicUiRoutes(app, {
    webRoot,
    ResponseCtor: Response,
    exposeGlobal: '__CRB_UI__',
    logoPath,
    bootAssetVersion,
    transformIndexHtml(rendered) {
      const initialSnap = buildCachedStateSnapshotSync();
      if (!initialSnap) return rendered;
      const initialStateTag = `<script id="crb-initial-state" type="application/json">${JSON.stringify(initialSnap)
        .replace(/</g, '\\u003c')
        .replace(/\u2028/g, '\\u2028')
        .replace(/\u2029/g, '\\u2029')}</script>\n  `;
      const appTag = '<script src="/app.js';
      return rendered.replace(appTag, () => `${initialStateTag}${appTag}`);
    },
  });

  app.api(
    '/api/state',
    async (data) => {
      if (data?.cached === true && getCachedSystemProbe()) {
        const snap = buildCachedStateSnapshotSync();
        scheduleBackgroundRefresh();
        return { ok: true, seq: getSeq(), cached: true, state: snap };
      }
      const snap = await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
      return { ok: true, seq: getSeq(), state: snap };
    },
    'POST'
  );

  app.api(
    '/api/stream',
    async (data) => {
      const sinceSeq = Number(data?.sinceSeq ?? 0);
      const rawWait = Number(data?.waitMs ?? 12000);
      const waitMs = Number.isFinite(rawWait) ? Math.min(Math.max(0, rawWait), MAX_STREAM_WAIT_MS) : 12000;

      if (getSeq() > sinceSeq || waitMs === 0) {
        return {
          ok: true,
          seq: getSeq(),
          changed: getSeq() > sinceSeq,
          state: await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork: false }),
        };
      }

      const changed = await new Promise((resolve) => {
        const waiter = { resolve, timer: null };
        waiter.timer = setTimeout(() => {
          streamWaiters.delete(waiter);
          resolve(false);
        }, waitMs);
        streamWaiters.add(waiter);
      });

      return {
        ok: true,
        seq: getSeq(),
        changed: Boolean(changed) || getSeq() > sinceSeq,
        state: await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork: false }),
      };
    },
    'POST'
  );

  app.api(
    '/api/migration-plan',
    async (data) => {
      try {
        if (data !== undefined && data !== null && (typeof data !== 'object' || Array.isArray(data))) {
          return jsonError(Response, 'Invalid migration-plan payload.', 400);
        }
        const plan = await probeMigration(data || {});
        return { ok: true, plan };
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return jsonError(Response, err?.message || 'Failed to compute migration plan.', status, {
          code: err?.code ?? null,
        });
      }
    },
    'POST'
  );

  app.api(
    '/api/browse-aim-installer',
    async (data) => {
      if (browseInFlight) {
        return jsonError(Response, 'A file picker dialog is already open.', 409);
      }
      if (data !== undefined && data !== null && (typeof data !== 'object' || Array.isArray(data))) {
        return jsonError(Response, 'Invalid browse payload.', 400);
      }
      const rawCurrent = data?.currentPath;
      if (
        rawCurrent !== undefined &&
        rawCurrent !== null &&
        (typeof rawCurrent !== 'string' || /[\x00-\x1F]/.test(rawCurrent))
      ) {
        return jsonError(Response, 'currentPath must be a valid string without control characters.', 400);
      }

      const initialDir = computeSafeInitialDir(rawCurrent);
      const pickerArgs = {
        title: 'Select AIM Toolkit Package',
        filter: 'AIM Toolkit Package (*.zip;*.cab)|*.zip;*.cab|All files (*.*)|*.*',
        initialDir,
      };

      browseInFlight = true;
      try {
        const res =
          typeof browseAimInstaller === 'function'
            ? await browseAimInstaller(pickerArgs)
            : await runPowerShellJson('browse-file.ps1', pickerArgs, {
                psDir,
                dataDir,
                timeoutMs: 300000,
                sta: true,
              });
        const cancelled = Boolean(res?.cancelled) || !res?.path;
        return {
          ok: true,
          cancelled,
          path: cancelled ? null : String(res.path),
        };
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return jsonError(Response, err?.message || 'File picker failed.', status, {
          code: err?.code ?? null,
        });
      } finally {
        browseInFlight = false;
      }
    },
    'POST'
  );

  app.api(
    '/api/action',
    async (data) => {
      try {
        return await handleAction(data || {});
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        const state = buildCachedStateSnapshotSync();
        return jsonError(Response, err?.message || 'Action failed', status, {
          code: err?.code ?? null,
          extra: {
            trust: err?.trust ?? null,
            resolutionPlan: err?.resolutionPlan ?? null,
            migrationPlan: err?.migrationPlan ?? null,
            exitCode: err?.exitCode ?? null,
            outcome: err?.outcome ?? null,
            ...(state ? { state } : {}),
          },
        });
      }
    },
    'POST'
  );
}
