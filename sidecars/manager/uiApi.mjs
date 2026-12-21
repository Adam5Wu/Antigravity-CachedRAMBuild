import fs from 'node:fs';
import path from 'node:path';
import { runPowerShellJson } from './fsSafe.mjs';

export const MAX_STREAM_WAIT_MS = 15000;

function computeSafeInitialDir(rawCurrentPath) {
  if (rawCurrentPath === undefined || rawCurrentPath === null) return '';
  const trimmed = rawCurrentPath.trim();
  if (!trimmed || /^[/\\]{2}/.test(trimmed) || !/^[A-Za-z]:[\\/]/.test(trimmed)) {
    return '';
  }
  try {
    const st = fs.statSync(trimmed);
    if (st.isDirectory()) return trimmed;
    const parent = path.win32.dirname(trimmed);
    if (parent && /^[A-Za-z]:[\\/]/.test(parent) && fs.existsSync(parent)) {
      return parent;
    }
  } catch {
    try {
      const parent = path.win32.dirname(trimmed);
      if (parent && /^[A-Za-z]:[\\/]/.test(parent) && fs.existsSync(parent)) {
        return parent;
      }
    } catch {}
  }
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
    browseAimInstallerOpt = null,
  }
) {
  let browseInFlight = false;
  function getAssetVersion(filename) {
    try {
      return Math.trunc(fs.statSync(path.join(webRoot, filename)).mtimeMs).toString(36);
    } catch {
      return bootAssetVersion;
    }
  }

  app.page('/', () => {
    const html = fs.readFileSync(path.join(webRoot, 'index.html'), 'utf8');
    const initialSnap = buildCachedStateSnapshotSync();
    const initialStateTag = initialSnap
      ? `<script id="crb-initial-state" type="application/json">${JSON.stringify(initialSnap)
          .replace(/</g, '\\u003c')
          .replace(/\u2028/g, '\\u2028')
          .replace(/\u2029/g, '\\u2029')}</script>\n  `
      : '';
    const rendered = html
      .replace('href="/styles.css"', `href="/styles.css?v=${getAssetVersion('styles.css')}"`)
      .replace('src="/app.js"', `src="/app.js?v=${getAssetVersion('app.js')}"`)
      .replace('<script src="/app.js', `${initialStateTag}<script src="/app.js`);
    return new Response(rendered, {
      contentType: 'text/html; charset=utf-8',
      headers: { 'Cache-Control': 'no-store' },
    });
  });

  app.api(
    '/styles.css',
    () =>
      new Response(fs.readFileSync(path.join(webRoot, 'styles.css'), 'utf8'), {
        contentType: 'text/css; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

  app.api(
    '/app.js',
    () =>
      new Response(fs.readFileSync(path.join(webRoot, 'app.js'), 'utf8'), {
        contentType: 'application/javascript; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

  app.api(
    '/assets/logo.svg',
    () =>
      new Response(fs.readFileSync(logoPath, 'utf8'), {
        contentType: 'image/svg+xml; charset=utf-8',
        headers: { 'Cache-Control': 'no-store' },
      }),
    'GET'
  );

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
          return new Response(JSON.stringify({ ok: false, error: 'Invalid migration-plan payload.' }), {
            status: 400,
            contentType: 'application/json; charset=utf-8',
          });
        }
        const plan = await probeMigration(data || {});
        return { ok: true, plan };
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return new Response(
          JSON.stringify({
            ok: false,
            error: err?.message || 'Failed to compute migration plan.',
            code: err?.code ?? null,
          }),
          {
            status,
            contentType: 'application/json; charset=utf-8',
          }
        );
      }
    },
    'POST'
  );

  app.api(
    '/api/browse-aim-installer',
    async (data) => {
      if (browseInFlight) {
        return new Response(
          JSON.stringify({ ok: false, error: 'A file picker dialog is already open.' }),
          {
            status: 409,
            contentType: 'application/json; charset=utf-8',
          }
        );
      }
      if (data !== undefined && data !== null && (typeof data !== 'object' || Array.isArray(data))) {
        return new Response(JSON.stringify({ ok: false, error: 'Invalid browse payload.' }), {
          status: 400,
          contentType: 'application/json; charset=utf-8',
        });
      }
      const rawCurrent = data?.currentPath;
      if (
        rawCurrent !== undefined &&
        rawCurrent !== null &&
        (typeof rawCurrent !== 'string' || /[\x00-\x1F]/.test(rawCurrent))
      ) {
        return new Response(JSON.stringify({ ok: false, error: 'currentPath must be a valid string without control characters.' }), {
          status: 400,
          contentType: 'application/json; charset=utf-8',
        });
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
          typeof browseAimInstallerOpt === 'function'
            ? await browseAimInstallerOpt(pickerArgs)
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
        return new Response(
          JSON.stringify({
            ok: false,
            error: err?.message || 'File picker failed.',
          }),
          {
            status,
            contentType: 'application/json; charset=utf-8',
          }
        );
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
        return new Response(
          JSON.stringify({
            ok: false,
            error: err?.message || 'Action failed',
            code: err?.code ?? null,
            trust: err?.trust ?? null,
            resolutionPlan: err?.resolutionPlan ?? null,
            migrationPlan: err?.migrationPlan ?? null,
            exitCode: err?.exitCode ?? null,
            outcome: err?.outcome ?? null,
            ...(state ? { state } : {}),
          }),
          {
            status,
            contentType: 'application/json; charset=utf-8',
          }
        );
      }
    },
    'POST'
  );
}
