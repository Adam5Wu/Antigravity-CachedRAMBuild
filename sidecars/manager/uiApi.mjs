import fs from 'node:fs';
import path from 'node:path';

export const MAX_STREAM_WAIT_MS = 15000;

export function registerUiApi(
  app,
  Response,
  {
    webRoot,
    logoPath,
    bootAssetVersion,
    getSeq,
    streamWaiters,
    getCachedSystemProbe,
    buildCachedStateSnapshotSync,
    buildStateSnapshot,
    scheduleBackgroundRefresh,
    handleAction,
  }
) {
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
