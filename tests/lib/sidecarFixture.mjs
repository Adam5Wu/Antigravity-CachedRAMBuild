import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { startManager, deleteDirectorySafe } from '../../sidecars/manager/main.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
export const REPO_ROOT = path.resolve(__dirname, '..', '..');

export function getFreeDriveLetters(excludeLetters = []) {
  const excl = new Set(excludeLetters.map((s) => String(s).toUpperCase()));
  const psScript = `
    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) { if ($d.Name -match '^([A-Za-z]):') { [void]$used.Add($Matches[1].ToUpperInvariant()) } }
    try {
      $b = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [System.Win32.RegistryView]::Registry64)
      $k = $b.OpenSubKey('SOFTWARE\\AIM-tk', $false)
      if ($k) {
        foreach ($vn in @($k.GetValueNames())) {
          if ($vn -match '^([A-Za-z])_WantedDrive$') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
          elseif ($vn -eq 'WantedDrive') {
            $c = 0; if ([int]::TryParse([string]$k.GetValue($vn,''),[ref]$c) -and $c -ge 65 -and $c -le 90) { [void]$used.Add(([char]$c).ToString().ToUpperInvariant()) }
          }
        }
        $k.Close()
      }
      $b.Close()
    } catch {}
    foreach ($l in @('Q','P','O','N','M','Z','Y','X','W','V','U','T','S','R')) {
      if (-not $used.Contains($l)) { Write-Output $l }
    }
  `;
  const lines = execFileSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', psScript], {
    encoding: 'utf8',
    windowsHide: true,
  })
    .trim()
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter((s) => /^[A-Z]$/.test(s) && !excl.has(s));
  if (lines.length === 0) {
    throw new Error('Failed to find free drive letter');
  }
  return lines;
}

export function getFreeDriveLetter(excludeLetters = []) {
  return getFreeDriveLetters(excludeLetters)[0];
}

export function buildStoredZip(files) {
  const localParts = [];
  const cdParts = [];
  let offset = 0;

  for (const { name, data } of files) {
    const nameBuf = Buffer.from(name, 'utf8');
    const dataBuf = Buffer.isBuffer(data) ? data : Buffer.from(data, 'utf8');
    const lfh = Buffer.alloc(30);
    lfh.writeUInt32LE(0x04034b50, 0);
    lfh.writeUInt16LE(20, 4);
    lfh.writeUInt16LE(0, 6);
    lfh.writeUInt16LE(0, 8);
    lfh.writeUInt16LE(0, 10);
    lfh.writeUInt16LE(0, 12);
    lfh.writeUInt32LE(0, 14);
    lfh.writeUInt32LE(dataBuf.length, 18);
    lfh.writeUInt32LE(dataBuf.length, 22);
    lfh.writeUInt16LE(nameBuf.length, 26);
    lfh.writeUInt16LE(0, 28);
    localParts.push(lfh, nameBuf, dataBuf);

    const cdfh = Buffer.alloc(46);
    cdfh.writeUInt32LE(0x02014b50, 0);
    cdfh.writeUInt16LE(20, 4);
    cdfh.writeUInt16LE(20, 6);
    cdfh.writeUInt16LE(0, 8);
    cdfh.writeUInt16LE(0, 10);
    cdfh.writeUInt16LE(0, 12);
    cdfh.writeUInt16LE(0, 14);
    cdfh.writeUInt32LE(0, 16);
    cdfh.writeUInt32LE(dataBuf.length, 20);
    cdfh.writeUInt32LE(dataBuf.length, 24);
    cdfh.writeUInt16LE(nameBuf.length, 28);
    cdfh.writeUInt16LE(0, 30);
    cdfh.writeUInt16LE(0, 32);
    cdfh.writeUInt16LE(0, 34);
    cdfh.writeUInt16LE(0, 36);
    cdfh.writeUInt32LE(0, 38);
    cdfh.writeUInt32LE(offset, 42);
    cdParts.push(cdfh, nameBuf);

    offset += 30 + nameBuf.length + dataBuf.length;
  }

  const cdBuf = Buffer.concat(cdParts);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(files.length, 8);
  eocd.writeUInt16LE(files.length, 10);
  eocd.writeUInt32LE(cdBuf.length, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, cdBuf, eocd]);
}

export function getProcessStartFileTimeUtc(pid) {
  return execFileSync(
    'powershell.exe',
    [
      '-NoProfile',
      '-Command',
      `(Get-Process -Id ${pid}).StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)`,
    ],
    { encoding: 'utf8', windowsHide: true }
  ).trim();
}

const SUBST_ALLOC_LOCK_PATH = path.join(os.tmpdir(), 'crb_test_subst_alloc.lock');

export async function withSubstAllocationLock(fn, { timeoutMs = 30000, staleMs = 60000 } = {}) {
  const deadline = Date.now() + timeoutMs;
  let acquired = false;
  while (Date.now() < deadline) {
    try {
      const fd = fs.openSync(SUBST_ALLOC_LOCK_PATH, 'wx');
      try {
        fs.writeFileSync(fd, `${process.pid}:${Date.now()}`, 'utf8');
      } finally {
        fs.closeSync(fd);
      }
      acquired = true;
      break;
    } catch (err) {
      if (err?.code !== 'EEXIST') throw err;
      try {
        const st = fs.statSync(SUBST_ALLOC_LOCK_PATH);
        if (Date.now() - st.mtimeMs > staleMs) {
          fs.rmSync(SUBST_ALLOC_LOCK_PATH, { force: true });
          continue;
        }
      } catch {}
      await new Promise((r) => setTimeout(r, 25));
    }
  }
  if (!acquired) {
    throw new Error(`Timed out after ${timeoutMs}ms waiting for subst allocation lock`);
  }
  try {
    return await fn();
  } finally {
    try { fs.rmSync(SUBST_ALLOC_LOCK_PATH, { force: true }); } catch {}
  }
}

export function createSubst(driveLetter, backingDir) {
  execFileSync('subst', [`${driveLetter}:`, backingDir], { windowsHide: true });
}

export function removeSubst(driveLetter) {
  try {
    execFileSync('subst', [`${driveLetter}:`, '/d'], { windowsHide: true });
  } catch {}
}

export async function createIsolatedFixture(opts = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'crb-sidecar-test-'));
  const appDataDir = path.join(root, 'appData');
  const elevatedDataDir = path.join(root, 'elevData');
  const workRoot = path.join(root, 'work');
  const ramBacking = path.join(root, 'ramBacking');
  fs.mkdirSync(appDataDir, { recursive: true });
  fs.mkdirSync(elevatedDataDir, { recursive: true });
  fs.mkdirSync(workRoot, { recursive: true });
  fs.mkdirSync(ramBacking, { recursive: true });

  let ramDrive = opts.driveLetter || null;
  let substActive = false;
  if (opts.mountSubst !== false) {
    await withSubstAllocationLock(async () => {
      const candidates = opts.driveLetter ? [opts.driveLetter] : getFreeDriveLetters(opts.excludeLetters || []);
      let lastSubstErr = null;
      for (const cand of candidates) {
        try {
          createSubst(cand, ramBacking);
          ramDrive = cand;
          substActive = true;
          break;
        } catch (err) {
          lastSubstErr = err;
        }
      }
      if (!substActive) {
        throw lastSubstErr || new Error('Failed to map subst drive on any free candidate letter');
      }
    });
  } else if (!ramDrive) {
    ramDrive = await withSubstAllocationLock(async () => getFreeDriveLetter(opts.excludeLetters || []));
  }

  const runnerPath = path.join(root, 'Invoke-ElevatedRunner.ps1');
  fs.writeFileSync(runnerPath, '# dummy runner\n');
  const savedRunnerEnv = process.env.ELEVATED_EXEC_RUNNER_PATH;
  process.env.ELEVATED_EXEC_RUNNER_PATH = runnerPath;

  const elevRequests = [];
  let elevHandler = async () => ({
    httpStatus: 200,
    events: [
      { event: 'state', data: { state: 'AWAITING_CLICK1' } },
      { event: 'state', data: { state: 'RUNNING' } },
      { event: 'stdout', data: { text: '[cached-ram-build] STATUS=OK\n' } },
      { event: 'done', data: { outcome: 'COMPLETED', exitCode: 0, message: 'OK' } },
    ],
  });

  const mockElevServer = http.createServer((req, res) => {
    if (req.url === '/ipc/requests' && req.method === 'POST') {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', async () => {
        const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        elevRequests.push(body);
        const plan = await elevHandler(body);
        if (plan.httpStatus && plan.httpStatus !== 200) {
          res.writeHead(plan.httpStatus, { 'Content-Type': 'application/json; charset=utf-8' });
          res.end(JSON.stringify(plan.json || { ok: false, outcome: 'ERROR', exitCode: 1204, message: 'Mock error' }));
          return;
        }
        res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
        for (const ev of plan.events || []) {
          res.write(`event: ${ev.event}\n`);
          res.write(`data: ${JSON.stringify(ev.data)}\n\n`);
        }
        res.end();
      });
      return;
    }
    res.writeHead(404);
    res.end();
  });

  await new Promise((resolve) => mockElevServer.listen(0, '127.0.0.1', resolve));
  const elevPort = mockElevServer.address().port;
  const elevToken = opts.elevToken || 'elev-tok';
  fs.writeFileSync(
    path.join(elevatedDataDir, 'runtime.json'),
    JSON.stringify({ port: elevPort, token: elevToken, pid: process.pid })
  );

  let probeState = opts.probeState || {
    aimToolkit: { installed: true, version: '20250101', rebootPending: false },
    aimDisks: [],
    defenderAvailable: true,
    freeDriveLetters: [ramDrive],
    recommendedDriveLetter: ramDrive,
    recommendedSizeGB: 4,
    maxStaticSizeGB: 8,
    totalVisibleMemoryGB: 16,
  };

  let fetchImpl = opts.fetchImpl || (async () => ({ ok: false, status: 404, json: async () => ({}), arrayBuffer: async () => new ArrayBuffer(0) }));

  const explorerRefreshes = [];
  const uiToken = 'test-ui-tok';
  const handle = await startManager({
    appDataDir,
    elevatedDataDir,
    webPort: 0,
    uiToken,
    skipAclHardening: true,
    useInProcessMutexOnly: opts.useInProcessMutexOnly !== undefined ? opts.useInProcessMutexOnly : true,
    registerSignalHandlers: false,
    disableAutoScan: true,
    userSid: opts.userSid !== undefined ? opts.userSid : 'S-1-5-21-1000-2000-3000',
    refreshExplorerVolume: async (info) => { explorerRefreshes.push(info); },
    probeSystem: async () => (typeof probeState === 'function' ? probeState() : probeState),
    fetchImpl: (url, init) => {
      if (String(url).startsWith('http://127.0.0.1:')) {
        return globalThis.fetch(url, init);
      }
      return fetchImpl(url, init);
    },
    resolveProcessStartTimes: opts.resolveProcessStartTimes,
    probeProvisionerMutex: opts.probeProvisionerMutex,
    inspectAimCab: opts.inspectAimCab,
    probeMigration: opts.probeMigration,
    warmupVmMemory: opts.warmupVmMemory,
    browseAimInstaller: opts.browseAimInstaller,
  });

  const apiPost = (reqPath, body = {}) =>
    new Promise((resolve, reject) => {
      const payload = JSON.stringify(body);
      const req = http.request(
        {
          hostname: '127.0.0.1',
          port: handle.webPort,
          path: reqPath,
          method: 'POST',
          agent: false,
          headers: {
            'Content-Type': 'application/json',
            'Content-Length': Buffer.byteLength(payload, 'utf8'),
            'x-sidecar-token': uiToken,
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => {
            const text = Buffer.concat(chunks).toString('utf8');
            let json = null;
            try { json = JSON.parse(text); } catch {}
            resolve({
              status: res.statusCode,
              ok: res.statusCode >= 200 && res.statusCode < 300,
              json,
              text,
            });
          });
        }
      );
      req.on('error', reject);
      req.end(payload);
    });

  const ipcNotify = async (eventObj, bearer = handle.ipcBearerToken) => {
    const headers = { 'Content-Type': 'application/json' };
    if (bearer !== null) headers.Authorization = `Bearer ${bearer}`;
    const resp = await fetch(`http://127.0.0.1:${handle.ipcPort}/ipc/notify`, {
      method: 'POST',
      headers,
      body: JSON.stringify(eventObj),
    });
    const json = await resp.json().catch(() => null);
    return { status: resp.status, json };
  };

  const cleanup = async () => {
    await handle.close();
    await new Promise((resolve) => mockElevServer.close(resolve));
    if (substActive) {
      removeSubst(ramDrive);
      substActive = false;
    }
    if (savedRunnerEnv === undefined) delete process.env.ELEVATED_EXEC_RUNNER_PATH;
    else process.env.ELEVATED_EXEC_RUNNER_PATH = savedRunnerEnv;
    deleteDirectorySafe(root);
  };

  return {
    root,
    appDataDir,
    elevatedDataDir,
    workRoot,
    ramBacking,
    ramDrive,
    handle,
    uiToken,
    elevRequests,
    explorerRefreshes,
    setElevHandler: (fn) => { elevHandler = fn; },
    setProbeState: (s) => { probeState = s; },
    setFetchImpl: (fn) => { fetchImpl = fn; },
    setSubstMounted: (mounted) => {
      if (mounted && !substActive) { createSubst(ramDrive, ramBacking); substActive = true; }
      if (!mounted && substActive) { removeSubst(ramDrive); substActive = false; }
    },
    apiPost,
    ipcNotify,
    cleanup,
  };
}

export function parseHtmlDom(html) {
  const voidTags = new Set(['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr']);
  const root = { tag: 'root', id: '', attrs: {}, classes: new Set(), children: [], parent: null, innerStart: 0, innerEnd: html.length };
  const byId = new Map();
  const all = [];
  const stack = [root];

  const tagRe = /<!--[\s\S]*?-->|<\/?([a-zA-Z][a-zA-Z0-9-]*)([^>]*?)\s*(\/?)>/g;
  let m;
  while ((m = tagRe.exec(html)) !== null) {
    if (m[0].startsWith('<!--')) continue;
    const isClosing = m[0].startsWith('</');
    const tag = m[1].toLowerCase();
    if (isClosing) {
      for (let i = stack.length - 1; i >= 1; i--) {
        if (stack[i].tag === tag) {
          stack[i].innerEnd = m.index;
          stack.length = i;
          break;
        }
      }
      continue;
    }
    const attrs = {};
    const attrRe = /([a-zA-Z0-9_:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
    let am;
    while ((am = attrRe.exec(m[2])) !== null) {
      attrs[am[1].toLowerCase()] = am[2] !== undefined ? am[2] : (am[3] !== undefined ? am[3] : (am[4] !== undefined ? am[4] : ''));
    }
    const classes = new Set(String(attrs.class || '').split(/\s+/).filter(Boolean));
    const parent = stack[stack.length - 1];
    const node = {
      tag,
      id: attrs.id || '',
      attrs,
      classes,
      children: [],
      parent,
      innerStart: m.index + m[0].length,
      innerEnd: m.index + m[0].length,
      innerHtml() { return html.slice(this.innerStart, this.innerEnd); },
      isDescendantOf(ancestor) {
        let cur = this.parent;
        while (cur) { if (cur === ancestor) return true; cur = cur.parent; }
        return false;
      },
    };
    parent.children.push(node);
    all.push(node);
    if (node.id) byId.set(node.id, node);
    const selfClosing = m[3] === '/' || voidTags.has(tag);
    if (!selfClosing) stack.push(node);
  }

  return {
    root,
    byId,
    all,
    getById(id) { return byId.get(id) || null; },
    findAll(pred) { return all.filter(pred); },
  };
}

export async function createAppJsHarness({ initialSnap, actionHandler, migrationPlanHandler, browseHandler, fakeTimers = false } = {}) {
  const appJsCode = fs.readFileSync(path.join(REPO_ROOT, 'sidecars', 'manager', 'app.js'), 'utf8');
  const elements = new Map();
  const fieldRows = new Map();
  const makeClassList = () => {
    const s = new Set();
    return {
      add: (...c) => c.forEach((x) => s.add(x)),
      remove: (...c) => c.forEach((x) => s.delete(x)),
      toggle: (x, f) => (f === undefined ? (s.has(x) ? s.delete(x) : s.add(x)) : f ? s.add(x) : s.delete(x)),
      contains: (x) => s.has(x),
    };
  };
  const makeEl = (id = '', tagName = 'DIV') => {
    const listeners = new Map();
    const children = [];
    const attrs = {};
    let _innerHtml = '';
    const el = {
      id,
      tagName,
      type: tagName === 'INPUT' ? 'text' : '',
      value: '',
      checked: false,
      disabled: false,
      textContent: '',
      scrollTop: 0,
      scrollHeight: 120,
      offsetWidth: 300,
      get innerHTML() { return _innerHtml; },
      set innerHTML(v) { _innerHtml = String(v ?? ''); if (_innerHtml === '') children.length = 0; },
      style: { setProperty(k, v) { this[k] = v; } },
      dataset: {},
      attrs,
      children,
      classList: makeClassList(),
      setAttribute: (k, v) => { attrs[String(k).toLowerCase()] = String(v); },
      getAttribute: (k) => {
        const key = String(k).toLowerCase();
        return Object.prototype.hasOwnProperty.call(attrs, key) ? attrs[key] : null;
      },
      hasAttribute: (k) => Object.prototype.hasOwnProperty.call(attrs, String(k).toLowerCase()),
      removeAttribute: (k) => { delete attrs[String(k).toLowerCase()]; },
      appendChild: (c) => { children.push(c); return c; },
      append: (...c) => children.push(...c),
      remove: () => {},
      contains: (other) => other === el || children.includes(other),
      querySelector: (sel) => (sel === '.clear-audit-label' ? el._lbl || null : null),
      addEventListener: (t, fn) => {
        if (!listeners.has(t)) listeners.set(t, []);
        listeners.get(t).push(fn);
      },
      dispatch: async (t, ev = {}) => {
        for (const fn of listeners.get(t) || []) await fn({ preventDefault: () => {}, ...ev });
      },
      dispatchEvent: async (ev = {}) => {
        const t = ev?.type;
        if (!t) return true;
        for (const fn of listeners.get(t) || []) await fn(ev);
        return true;
      },
    };
    return el;
  };
  const checkboxIds = new Set([
    'set-dynamic', 'set-defender', 'set-ccache-enabled', 'set-warmup-enabled', 'set-manual-readme',
    'inst-dynamic', 'inst-defender', 'inst-ccache', 'dormant-update-aim',
    'chk-uninstall-driver', 'rebuild-force-dismount', 'rebuild-dismount-other-disks', 'rebuild-preserve-data',
    'set-update-confirm-unpinned', 'aim-trust-force-dismount',
  ]);
  const getEl = (id) => {
    if (!elements.has(id)) {
      const tag = id.startsWith('set-drive') || id.startsWith('set-block') || id.startsWith('inst-drive') || id.startsWith('inst-block') || id.startsWith('adopt-disk-select') || id === 'inst-aim-source' ? 'SELECT' : 'INPUT';
      const el = makeEl(id, tag);
      if (checkboxIds.has(id)) el.type = 'checkbox';
      if (id === 'inst-aim-source') el.value = 'pinned';
      elements.set(id, el);
      if (id === 'btn-confirm-aim-trust') el._lbl = getEl('btn-confirm-aim-trust-label');
    }
    return elements.get(id);
  };
  for (const f of [
    'volume.driveLetter', 'volume.sizeGB', 'volume.blockSizeExp', 'volume.label', 'volume.dynamic', 'volume.defenderExclusion',
    'build.rootSubfolder', 'build.ccacheEnabled', 'build.ccacheMaxSizeMB', 'build.ccachePath',
    'build.vmWarmupEnabled', 'build.vmWarmupTriggerMB', 'build.vmWarmupTargetMB', 'build.lowSpaceWarnMB', 'build.generateManualReadme',
  ]) {
    fieldRows.set(f, makeEl(`row-${f}`));
  }

  let snapObj = initialSnap || {
    seq: 1,
    config: {
      state: 'active',
      ownershipMode: 'managed',
      volume: { driveLetter: 'R', sizeGB: 4, blockSizeExp: 17, label: 'RAMBUILD', dynamic: true, defenderExclusion: false },
      build: { rootSubfolder: '', ccacheEnabled: true, ccacheMaxSizeMB: 2048, ccachePath: '', vmWarmupEnabled: false, vmWarmupTriggerMB: 1024, vmWarmupTargetMB: 2048, lowSpaceWarnMB: 512, generateManualReadme: true },
    },
    prerequisites: { elevatedExec: { ready: true, status: 'ready' }, aimToolkit: { installed: true, installedVersion: '1' }, ccache: { installed: true }, defenderAvailable: true },
    freeDriveLetters: ['R'],
    scan: { totalBytes: 1000, usedBytes: 100, freeBytes: 900, buildsBytes: 0, cachesBytes: 100, compilerCacheBytes: 100, pioLibdepsBytes: 0, tempBytes: 0, pluginsBytes: 0, otherBytes: 0, builds: [], plugins: [], orphanCount: 0 },
  };
  const postedActions = [];
  let streamResolver = null;
  const docListeners = new Map();
  const docEl = { dataset: {}, style: {}, clientWidth: 800, clientHeight: 600, appendChild: () => {} };
  const docObj = {
    documentElement: docEl,
    visibilityState: 'visible',
    getElementById: getEl,
    createElement: (tag) => makeEl('', tag.toUpperCase()),
    querySelector: (sel) => {
      const m = sel.match(/\.field-row\[data-field="([^"]+)"\]/);
      return m ? fieldRows.get(m[1]) || null : null;
    },
    querySelectorAll: (sel) => {
      if (sel === '#builds-list button, #plugins-list button') {
        const btns = [];
        for (const listId of ['builds-list', 'plugins-list']) {
          const listEl = getEl(listId);
          for (const row of listEl.children || []) {
            const act = row.children?.[1];
            for (const b of act?.children || []) {
              if (b.tagName === 'BUTTON') btns.push(b);
            }
          }
        }
        return btns;
      }
      return [];
    },
    addEventListener: (t, fn) => {
      if (!docListeners.has(t)) docListeners.set(t, []);
      docListeners.get(t).push(fn);
    },
  };

  let fakeNow = 0;
  let nextTimerId = 1;
  const scheduledTimers = new Map();
  const timerSetTimeout = fakeTimers
    ? (fn, ms = 0) => {
        const id = nextTimerId++;
        scheduledTimers.set(id, { id, fn, at: fakeNow + Math.max(0, Number(ms) || 0) });
        return id;
      }
    : setTimeout;
  const timerClearTimeout = fakeTimers
    ? (id) => {
        scheduledTimers.delete(id);
      }
    : clearTimeout;
  const advanceTimers = async (ms) => {
    if (!fakeTimers) {
      await new Promise((r) => setTimeout(r, ms));
      return;
    }
    const target = fakeNow + Math.max(0, Number(ms) || 0);
    while (true) {
      let earliest = null;
      for (const t of scheduledTimers.values()) {
        if (t.at <= target && (!earliest || t.at < earliest.at || (t.at === earliest.at && t.id < earliest.id))) {
          earliest = t;
        }
      }
      if (!earliest) break;
      fakeNow = earliest.at;
      scheduledTimers.delete(earliest.id);
      await earliest.fn();
    }
    fakeNow = target;
  };

  const ctx = vm.createContext({
    console,
    setTimeout: timerSetTimeout,
    clearTimeout: timerClearTimeout,
    Date,
    Map,
    Set,
    Array,
    Number,
    String,
    Boolean,
    Math,
    JSON,
    Error,
    Headers,
    AbortController,
    ResizeObserver: class { observe() {} },
    MutationObserver: class { observe() {} },
    getComputedStyle: () => ({ color: 'rgb(255, 255, 255)' }),
    document: docObj,
    window: {
      addEventListener: () => {},
      sidecar: {
        fetch: async (p, opts = {}) => {
          if (p === '/api/state') return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
          if (p === '/api/stream') return new Promise((resolve) => { streamResolver = resolve; });
          if (p === '/api/migration-plan') {
            const payload = opts?.body ? JSON.parse(opts.body) : {};
            if (migrationPlanHandler) {
              const custom = await migrationPlanHandler(payload, snapObj);
              if (custom) return custom;
            }
            return {
              ok: true,
              status: 200,
              json: async () => ({
                ok: true,
                plan: {
                  userDataBytes: 0,
                  hasUserData: false,
                  neededMB: 0,
                  directMoveNeededMB: 0,
                  estimatedWriteMB: 0,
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
                  onDisk: { eligible: true, stagingBase: 'C:\\staging', stagingDrive: 'C:\\', freeBytes: 1e11, estimatedWriteMB: 0, reason: '' },
                },
              }),
            };
          }
          if (p === '/api/browse-aim-installer') {
            const payload = opts?.body ? JSON.parse(opts.body) : {};
            if (browseHandler) {
              const custom = await browseHandler(payload, snapObj);
              if (custom) return custom;
            }
            return { ok: true, status: 200, json: async () => ({ ok: true, cancelled: true, path: null }) };
          }
          if (p === '/api/action') {
            const payload = opts?.body ? JSON.parse(opts.body) : {};
            postedActions.push(payload);
            if (actionHandler) {
              const custom = await actionHandler(payload, snapObj);
              if (custom) return custom;
            }
            return { ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) };
          }
          return { ok: true, status: 200, json: async () => ({ ok: true }) };
        },
      },
    },
  });
  ctx.globalThis = ctx;
  vm.runInContext(appJsCode, ctx);
  await new Promise((r) => setTimeout(r, 20));

  return {
    ctx,
    elements,
    fieldRows,
    getEl,
    postedActions,
    advanceTimers,
    getSnap: () => snapObj,
    setSnap: (next) => { snapObj = next; },
    pushStream: async (nextSnap) => {
      if (nextSnap !== undefined) snapObj = nextSnap;
      if (streamResolver) {
        const resFn = streamResolver;
        streamResolver = null;
        resFn({ ok: true, status: 200, json: async () => ({ ok: true, state: snapObj }) });
        await new Promise((r) => setTimeout(r, 20));
      }
    },
    dispatchDocKey: async (key) => {
      for (const fn of docListeners.get('keydown') || []) {
        await fn({ key, preventDefault: () => {} });
      }
    },
  };
}
