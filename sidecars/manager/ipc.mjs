import http from 'node:http';
import crypto from 'node:crypto';

export const MAX_IPC_BODY_BYTES = 256 * 1024;
export const IPC_COALESCE_DEBOUNCE_MS = 150;
export const VALID_IPC_EVENTS = new Set([
  'build-start',
  'build-end',
  'shell-start',
  'shell-end',
  'plugin-lock-change',
  'test-lock-change',
  'projects-change',
]);

export function createIpcServer({ bumpSeq, onNotifyBurst, isClosed }) {
  const ipcBearerToken = crypto.randomBytes(32).toString('hex');
  const expectedBearer = Buffer.from(`Bearer ${ipcBearerToken}`, 'utf8');

  const pendingEvents = new Set();
  let debounceTimer = null;
  let burstInFlight = null;

  function scheduleCoalescedRefresh(eventName) {
    pendingEvents.add(eventName);
    if (debounceTimer) {
      clearTimeout(debounceTimer);
      debounceTimer = null;
    }
    if (isClosed()) return;
    debounceTimer = setTimeout(() => {
      debounceTimer = null;
      if (isClosed()) return;
      const eventsSnapshot = [...pendingEvents];
      pendingEvents.clear();
      const run = Promise.resolve()
        .then(() => onNotifyBurst(eventsSnapshot))
        .catch(() => {})
        .finally(() => {
          if (burstInFlight === run) {
            burstInFlight = null;
          }
        });
      burstInFlight = run;
    }, IPC_COALESCE_DEBOUNCE_MS);
    if (typeof debounceTimer.unref === 'function') {
      debounceTimer.unref();
    }
  }

  const server = http.createServer((req, res) => {
    const reqUrl = new URL(req.url || '/', 'http://127.0.0.1');
    if (reqUrl.pathname !== '/ipc/notify') {
      res.writeHead(404, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'not_found' }));
      return;
    }
    if (req.method !== 'POST') {
      res.writeHead(405, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'method_not_allowed' }));
      return;
    }

    const authHeader = Buffer.from(String(req.headers.authorization || ''), 'utf8');
    if (authHeader.length !== expectedBearer.length || !crypto.timingSafeEqual(authHeader, expectedBearer)) {
      res.writeHead(401, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: false, error: 'unauthorized' }));
      return;
    }

    const chunks = [];
    let total = 0;
    let aborted = false;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > MAX_IPC_BODY_BYTES) {
        aborted = true;
        res.writeHead(413, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'payload_too_large' }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (aborted) return;
      let parsed = null;
      try {
        parsed = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
      } catch {
        res.writeHead(400, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: 'invalid_json' }));
        return;
      }
      const eventName = typeof parsed?.event === 'string' ? parsed.event.trim() : '';
      if (!VALID_IPC_EVENTS.has(eventName)) {
        res.writeHead(400, { 'Content-Type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ ok: false, error: `invalid_event: ${eventName}` }));
        return;
      }

      const seq = bumpSeq();
      scheduleCoalescedRefresh(eventName);

      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, seq }));
    });
  });

  async function listen() {
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', () => {
        server.removeListener('error', reject);
        resolve();
      });
    });
    return server.address().port;
  }

  async function close() {
    if (debounceTimer) {
      clearTimeout(debounceTimer);
      debounceTimer = null;
    }
    pendingEvents.clear();
    if (burstInFlight) {
      await burstInFlight.catch(() => {});
    }
    try { server.closeIdleConnections?.(); } catch {}
    await new Promise((resolve) => {
      try {
        server.close(() => resolve());
        server.closeAllConnections?.();
      } catch {
        resolve();
      }
    });
  }

  return {
    server,
    ipcBearerToken,
    listen,
    close,
  };
}
