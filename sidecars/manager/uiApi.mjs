import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { pathToFileURL } from 'node:url';
import { jsonError, registerClassicUiRoutes } from '../../shared/js/sidecarBootstrap.mjs';
import {
  computeRamRoot,
  getCurrentCrbUserKey,
  validateBooleanStrict,
  validatePluginName,
  validateProjectKey,
} from './config.mjs';
import {
  checkSafePathChain,
  readJsonSafe,
  runPowerShellJson,
  splitRamRootChain,
  validateTestRunDir,
} from './fsSafe.mjs';

const MAX_STREAM_WAIT_MS = 15000;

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
    readConfigSync,
    readProjectsSync = null,
    getCachedSystemProbe,
    buildCachedStateSnapshotSync,
    buildStateSnapshot,
    scheduleBackgroundRefresh,
    handleAction,
    probeMigration,
    browseAimInstaller = null,
    openFolder = null,
    openGuideExternal = null,
    isClosed = () => false,
    isBackgroundRefreshInFlight = () => false,
    isInitialScanFailed = () => false,
    getLastInitialScanError = () => null,
    runOrJoinColdScan = null,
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
      if (data?.cached === true) {
        if (getCachedSystemProbe()) {
          const snap = buildCachedStateSnapshotSync();
          scheduleBackgroundRefresh();
          return { ok: true, seq: getSeq(), cached: true, state: snap };
        }
        if (isBackgroundRefreshInFlight()) {
          return {
            ok: true,
            seq: getSeq(),
            cached: true,
            pending: true,
            initialScanFailed: false,
            error: null,
            state: null,
          };
        }
        if (isInitialScanFailed()) {
          return {
            ok: true,
            seq: getSeq(),
            cached: true,
            pending: false,
            initialScanFailed: true,
            error: getLastInitialScanError(),
            state: null,
          };
        }
        const snap =
          typeof runOrJoinColdScan === 'function'
            ? await runOrJoinColdScan({ allowNetwork: true })
            : await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        return { ok: true, seq: getSeq(), state: snap };
      }
      if (!getCachedSystemProbe()) {
        const snap =
          typeof runOrJoinColdScan === 'function'
            ? await runOrJoinColdScan({ allowNetwork: true })
            : await buildStateSnapshot({ refreshScan: true, refreshProbe: true });
        return { ok: true, seq: getSeq(), state: snap };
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

      async function buildStreamResponse(wokeChanged) {
        if (isClosed()) {
          return {
            ok: true,
            seq: getSeq(),
            changed: false,
            state: buildCachedStateSnapshotSync(),
          };
        }
        if (!getCachedSystemProbe()) {
          return {
            ok: true,
            seq: getSeq(),
            changed: Boolean(wokeChanged) || getSeq() > sinceSeq,
            pending: Boolean(isBackgroundRefreshInFlight()),
            initialScanFailed: Boolean(isInitialScanFailed()),
            error: getLastInitialScanError(),
            state: null,
          };
        }
        return {
          ok: true,
          seq: getSeq(),
          changed: Boolean(wokeChanged) || getSeq() > sinceSeq,
          state: await buildStateSnapshot({ refreshScan: false, refreshProbe: false, allowNetwork: false }),
        };
      }

      const unseededColdPending =
        sinceSeq <= 0 && getSeq() === 1 && !getCachedSystemProbe() && isBackgroundRefreshInFlight();
      if (isClosed() || waitMs === 0 || (getSeq() > sinceSeq && !unseededColdPending)) {
        return buildStreamResponse(false);
      }

      const changed = await new Promise((resolve) => {
        const waiter = { resolve, timer: null };
        waiter.timer = setTimeout(() => {
          streamWaiters.delete(waiter);
          resolve(false);
        }, waitMs);
        streamWaiters.add(waiter);
      });

      return buildStreamResponse(changed);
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
    '/api/open-folder',
    async (data) => {
      try {
        if (!data || typeof data !== 'object' || Array.isArray(data)) {
          return jsonError(Response, 'Invalid open-folder payload.', 400);
        }
        const cfg = readConfigSync();
        if (cfg?.state !== 'active' || !cfg?.volume?.driveLetter) {
          return jsonError(Response, 'No active RAMDisk configured.', 409);
        }
        const ramRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build?.rootSubfolder || '');
        const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);
        const kind = typeof data.kind === 'string' ? data.kind.trim() : '';

        let relSegs = null;
        let targetDir;
        if (kind === 'test') {
          const runDir = validateTestRunDir(data.runDir);
          const userKey = getCurrentCrbUserKey();
          relSegs = [...baseSegments, 'tests', userKey, runDir];
          targetDir = path.win32.join(ramRoot, 'tests', userKey, runDir);
        } else if (kind === 'build') {
          const projectKey = validateProjectKey(data.projectKey);
          const [seg1, seg2] = projectKey.split('\\');
          relSegs = [...baseSegments, 'builds', seg1, seg2];
          targetDir = path.win32.join(ramRoot, 'builds', seg1, seg2);
        } else if (kind === 'project-source') {
          const projectKey = validateProjectKey(data.projectKey);
          const [seg1, seg2] = projectKey.split('\\');
          const buildChain = checkSafePathChain(baseRoot, [...baseSegments, 'builds', seg1, seg2], {
            allowMissing: false,
          });
          if (!buildChain.ok) {
            const status = buildChain.reason === 'missing' ? 404 : 409;
            const msg =
              buildChain.reason === 'missing'
                ? `Build directory not found for '${projectKey}'.`
                : `Refusing to inspect unsafe build directory for '${projectKey}'.`;
            return jsonError(Response, msg, status);
          }

          const ramBuildRoot = path.win32.join(ramRoot, 'builds', seg1, seg2);
          const metaPath = path.win32.join(ramBuildRoot, '.rambuild-meta.json');
          let rawSource = '';
          try {
            const metaSt = fs.lstatSync(metaPath);
            if (!metaSt.isSymbolicLink() && metaSt.isFile()) {
              const meta = readJsonSafe(metaPath, null);
              if (meta && typeof meta.sourcePath === 'string') {
                rawSource = meta.sourcePath.trim();
              }
            }
          } catch {}
          if (!rawSource && typeof readProjectsSync === 'function') {
            const stored = readProjectsSync()?.projects?.[projectKey] || null;
            if (stored && typeof stored.sourcePath === 'string') {
              rawSource = stored.sourcePath.trim();
            }
          }

          if (!rawSource) {
            return jsonError(Response, `Project source folder not recorded for '${projectKey}'.`, 404);
          }
          if (/[\x00-\x1F]/.test(rawSource) || /^[/\\]{2}/.test(rawSource) || !/^[A-Za-z]:[\\/]/.test(rawSource)) {
            return jsonError(Response, `Refusing to open unsafe project folder: '${rawSource}'.`, 409);
          }

          const resolvedSource = path.win32.resolve(rawSource);
          if (/^[/\\]{2}/.test(resolvedSource) || !/^[A-Za-z]:\\/.test(resolvedSource)) {
            return jsonError(Response, `Refusing to open unsafe project folder: '${resolvedSource}'.`, 409);
          }

          let srcStat;
          try {
            srcStat = fs.statSync(resolvedSource);
          } catch (err) {
            const status = err?.code === 'ENOENT' ? 404 : 409;
            return jsonError(
              Response,
              err?.code === 'ENOENT'
                ? `Project folder not found: '${resolvedSource}'.`
                : err?.message || `Unable to inspect project folder: '${resolvedSource}'.`,
              status
            );
          }
          if (!srcStat.isDirectory()) {
            return jsonError(Response, `Refusing to open non-directory path: '${resolvedSource}'.`, 409);
          }

          let realSource;
          try {
            realSource = fs.realpathSync.native(resolvedSource);
          } catch (err) {
            return jsonError(Response, err?.message || `Unable to resolve project folder: '${resolvedSource}'.`, 409);
          }
          if (/^[/\\]{2}/.test(realSource) || !/^[A-Za-z]:\\/.test(realSource)) {
            return jsonError(Response, `Refusing to open non-local project folder target: '${resolvedSource}'.`, 409);
          }

          targetDir = resolvedSource;
        } else if (kind === 'plugin') {
          const pluginName = validatePluginName(data.pluginName);
          relSegs = [...baseSegments, 'plugins', pluginName];
          targetDir = path.win32.join(ramRoot, 'plugins', pluginName);
        } else {
          return jsonError(Response, "kind must be 'test', 'build', 'project-source', or 'plugin'.", 400);
        }

        if (relSegs) {
          const chainRes = checkSafePathChain(baseRoot, relSegs, { allowMissing: false });
          if (!chainRes.ok) {
            const status = chainRes.reason === 'missing' ? 404 : 409;
            const msg =
              chainRes.reason === 'missing'
                ? `Folder not found: '${targetDir}'.`
                : `Refusing to open unsafe path: '${targetDir}'.`;
            return jsonError(Response, msg, status);
          }

          let st;
          try {
            st = fs.lstatSync(targetDir);
          } catch (err) {
            return jsonError(Response, err?.message || `Folder not found: '${targetDir}'.`, err?.code === 'ENOENT' ? 404 : 409);
          }
          if (st.isSymbolicLink() || !st.isDirectory()) {
            return jsonError(Response, `Refusing to open non-directory or reparse point: '${targetDir}'.`, 409);
          }
        }

        if (typeof openFolder === 'function') {
          await openFolder({ kind, targetDir, payload: data });
        } else {
          const child = spawn('explorer.exe', [targetDir], {
            detached: true,
            stdio: 'ignore',
          });
          child.on('error', () => {});
          child.unref();
        }
        return { ok: true };
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return jsonError(Response, err?.message || 'Failed to open folder.', status, {
          code: err?.code ?? null,
        });
      }
    },
    'POST'
  );

  app.api(
    '/api/build-guide',
    async (data) => {
      try {
        if (!data || typeof data !== 'object' || Array.isArray(data)) {
          return jsonError(Response, 'Invalid build-guide payload.', 400);
        }
        const projectKey = validateProjectKey(data.projectKey);
        const revealInExplorer =
          data.revealInExplorer === undefined
            ? false
            : validateBooleanStrict(data.revealInExplorer, false, 'revealInExplorer');

        const cfg = readConfigSync();
        if (cfg?.state !== 'active' || !cfg?.volume?.driveLetter) {
          return jsonError(Response, 'No active RAMDisk configured.', 409);
        }
        const ramRoot = computeRamRoot(cfg.volume.driveLetter, cfg.build?.rootSubfolder || '');
        const [seg1, seg2] = projectKey.split('\\');
        const { baseRoot, baseSegments } = splitRamRootChain(ramRoot);

        const dirCheck = checkSafePathChain(baseRoot, [...baseSegments, 'builds', seg1, seg2], {
          allowMissing: false,
        });
        if (!dirCheck.ok) {
          const status = dirCheck.reason === 'missing' ? 404 : 409;
          return jsonError(
            Response,
            dirCheck.reason === 'missing'
              ? `Build directory not found for '${projectKey}'.`
              : `Refusing to access unsafe build directory for '${projectKey}'.`,
            status
          );
        }

        const guidePath = path.win32.join(ramRoot, 'builds', seg1, seg2, 'Manual-Build-Guide.md');
        let st;
        try {
          st = fs.lstatSync(guidePath);
        } catch (err) {
          if (err?.code === 'ENOENT') {
            return jsonError(Response, `Manual build guide not found for '${projectKey}'.`, 404);
          }
          return jsonError(Response, err?.message || 'Unable to inspect manual build guide.', 409);
        }
        if (st.isSymbolicLink() || !st.isFile()) {
          return jsonError(Response, `Refusing to access unsafe manual build guide at '${guidePath}'.`, 409);
        }

        const uri = pathToFileURL(guidePath).href;
        const title = `Manual Build Guide — ${seg1 === '_projects' ? seg2 : `${seg1} / ${seg2}`}`;

        if (revealInExplorer) {
          if (typeof openGuideExternal === 'function') {
            await openGuideExternal({ projectKey, guidePath, uri, title });
          } else {
            if (/[\s"]/.test(guidePath)) {
              return jsonError(
                Response,
                'Manual build guide path contains whitespace or quotes incompatible with Explorer selection.',
                409
              );
            }
            const child = spawn('explorer.exe', [`/select,${guidePath}`], {
              detached: true,
              stdio: 'ignore',
            });
            child.on('error', () => {});
            child.unref();
          }
        }

        return { ok: true, uri, title };
      } catch (err) {
        const status = Number.isInteger(err?.httpStatus) ? err.httpStatus : 500;
        return jsonError(Response, err?.message || 'Failed to resolve manual build guide.', status, {
          code: err?.code ?? null,
        });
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
