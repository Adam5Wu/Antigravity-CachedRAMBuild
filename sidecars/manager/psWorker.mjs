import path from 'node:path';
import { spawn } from 'node:child_process';
import { StringDecoder } from 'node:string_decoder';
import { buildChildEnv, runPowerShellJson, stripBom } from './fsSafe.mjs';

const OP_TO_FALLBACK_SCRIPT = Object.freeze({
  'config-rmw': 'config-rmw.ps1',
  'projects-rmw': 'projects-rmw.ps1',
  'query-locks': 'query-locks.ps1',
  'probe-provisioner-mutex': 'probe-provisioner-mutex.ps1',
});

export function createPsWorker({
  psDir,
  dataDir = null,
  spawnImpl = spawn,
  runPowerShellJsonImpl = runPowerShellJson,
  startupTimeoutMs = 15000,
  stopGraceMs = 1500,
} = {}) {
  const workerScriptPath = path.join(psDir, 'sidecar-worker.ps1');
  let queueTail = Promise.resolve();
  let stopped = false;
  let worker = null;
  let nextReqId = 0;

  function killAndDiscardWorker(targetWorker = worker) {
    if (!targetWorker) return;
    if (worker === targetWorker) {
      worker = null;
    }
    targetWorker.disposed = true;
    if (targetWorker.startupTimer) {
      clearTimeout(targetWorker.startupTimer);
      targetWorker.startupTimer = null;
    }
    if (targetWorker.inFlight?.timer) {
      clearTimeout(targetWorker.inFlight.timer);
      targetWorker.inFlight.timer = null;
    }
    const child = targetWorker.child;
    if (child && !targetWorker.exited) {
      try {
        child.stdin?.destroy?.();
      } catch {}
      try {
        child.kill();
      } catch {}
    }
  }

  async function ensureWorkerReady() {
    if (stopped) {
      throw new Error('PS worker has been stopped.');
    }
    if (worker && worker.ready && !worker.exited && !worker.disposed) {
      return worker;
    }
    if (worker) {
      killAndDiscardWorker(worker);
    }

    const args = [
      '-InputFormat',
      'None',
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      workerScriptPath,
    ];

    let child;
    try {
      child = spawnImpl('powershell.exe', args, {
        windowsHide: true,
        detached: false,
        stdio: ['pipe', 'pipe', 'pipe'],
        env: buildChildEnv(dataDir),
      });
    } catch (spawnErr) {
      const err = new Error(`Failed to spawn sidecar-worker.ps1: ${spawnErr?.message || spawnErr}`);
      err.preDispatch = true;
      throw err;
    }

    if (!child || !child.stdin || !child.stdout) {
      try {
        child?.kill?.();
      } catch {}
      const err = new Error('Spawned sidecar-worker.ps1 without stdio pipes.');
      err.preDispatch = true;
      throw err;
    }

    const w = {
      child,
      ready: false,
      exited: false,
      disposed: false,
      stdoutBuf: '',
      decoder: new StringDecoder('utf8'),
      stderrTail: '',
      inFlight: null,
      startupTimer: null,
      startupResolve: null,
      startupReject: null,
      exitPromise: null,
    };
    worker = w;

    w.exitPromise = new Promise((resolveExit) => {
      const failCurrent = (reasonMsg, { preDispatch = false } = {}) => {
        if (w.startupTimer) {
          clearTimeout(w.startupTimer);
          w.startupTimer = null;
        }
        if (w.startupReject) {
          const rej = w.startupReject;
          w.startupResolve = null;
          w.startupReject = null;
          const err = new Error(reasonMsg);
          err.preDispatch = preDispatch;
          rej(err);
        }
        if (w.inFlight) {
          const req = w.inFlight;
          w.inFlight = null;
          if (req.timer) clearTimeout(req.timer);
          req.reject(new Error(reasonMsg));
        }
      };

      const handleLine = (rawLine) => {
        if (w.disposed) return;
        const line = stripBom(rawLine).trim();
        if (!line) return;

        if (!w.ready) {
          let parsed;
          try {
            parsed = JSON.parse(line);
          } catch (parseErr) {
            const msg = `Invalid startup JSON from sidecar-worker.ps1: ${parseErr.message} (${line.slice(0, 200)})`;
            killAndDiscardWorker(w);
            failCurrent(msg, { preDispatch: true });
            return;
          }
          if (parsed && parsed.ready === true) {
            w.ready = true;
            if (w.startupTimer) {
              clearTimeout(w.startupTimer);
              w.startupTimer = null;
            }
            const res = w.startupResolve;
            w.startupResolve = null;
            w.startupReject = null;
            if (res) res(w);
          } else {
            const msg = `Unexpected startup message from sidecar-worker.ps1: ${line.slice(0, 200)}`;
            killAndDiscardWorker(w);
            failCurrent(msg, { preDispatch: true });
          }
          return;
        }

        const req = w.inFlight;
        if (!req) {
          // Unexpected unsolicited output while idle -> kill & discard to stay clean
          killAndDiscardWorker(w);
          return;
        }

        let msg;
        try {
          msg = JSON.parse(line);
        } catch (parseErr) {
          const errText = `Invalid NDJSON response from sidecar-worker.ps1: ${parseErr.message}`;
          killAndDiscardWorker(w);
          failCurrent(errText);
          return;
        }

        if (!msg || typeof msg !== 'object' || msg.id !== req.id) {
          const errText = `Mismatched worker response id (expected ${req.id}, got ${msg?.id}).`;
          killAndDiscardWorker(w);
          failCurrent(errText);
          return;
        }

        w.inFlight = null;
        if (req.timer) clearTimeout(req.timer);
        if (msg.ok === true) {
          req.resolve(msg.result);
        } else {
          req.reject(new Error(msg.error || `Worker operation '${req.op}' failed.`));
        }
      };

      const flushBuffer = (finalChunk = false) => {
        if (finalChunk) {
          w.stdoutBuf += w.decoder.end();
        }
        let idx;
        while ((idx = w.stdoutBuf.indexOf('\n')) !== -1) {
          const line = w.stdoutBuf.slice(0, idx).replace(/\r$/, '');
          w.stdoutBuf = w.stdoutBuf.slice(idx + 1);
          handleLine(line);
        }
        if (finalChunk && w.stdoutBuf.trim()) {
          const tail = w.stdoutBuf.replace(/\r$/, '');
          w.stdoutBuf = '';
          handleLine(tail);
        }
      };

      child.stdout.on('data', (chunk) => {
        if (w.disposed) return;
        w.stdoutBuf += typeof chunk === 'string' ? chunk : w.decoder.write(chunk);
        flushBuffer(false);
      });

      child.stdout.on('end', () => {
        if (!w.disposed) {
          flushBuffer(true);
        }
      });

      child.stderr?.on('data', (chunk) => {
        const str = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk ?? '');
        w.stderrTail = (w.stderrTail + str).slice(-2048);
      });

      child.stdin.on('error', () => {});

      child.on('error', (err) => {
        w.exited = true;
        if (worker === w) worker = null;
        const stderrInfo = w.stderrTail.trim() ? `\nstderr: ${w.stderrTail.trim()}` : '';
        failCurrent(`sidecar-worker.ps1 process error: ${err?.message || err}${stderrInfo}`, {
          preDispatch: !w.ready,
        });
        resolveExit();
      });

      child.on('exit', (code, signal) => {
        w.exited = true;
        if (worker === w) worker = null;
        const stderrInfo = w.stderrTail.trim() ? `\nstderr: ${w.stderrTail.trim()}` : '';
        failCurrent(
          `sidecar-worker.ps1 exited unexpectedly (code=${code ?? 'null'}, signal=${signal ?? 'null'})${stderrInfo}`,
          { preDispatch: !w.ready }
        );
        resolveExit();
      });
    });

    await new Promise((resolve, reject) => {
      w.startupResolve = resolve;
      w.startupReject = reject;
      w.startupTimer = setTimeout(() => {
        w.startupTimer = null;
        const stderrInfo = w.stderrTail.trim() ? `\nstderr: ${w.stderrTail.trim()}` : '';
        const msg = `sidecar-worker.ps1 startup timed out after ${startupTimeoutMs}ms${stderrInfo}`;
        killAndDiscardWorker(w);
        if (w.startupReject) {
          const rej = w.startupReject;
          w.startupResolve = null;
          w.startupReject = null;
          const err = new Error(msg);
          err.preDispatch = true;
          rej(err);
        }
      }, startupTimeoutMs);
      if (typeof w.startupTimer.unref === 'function') {
        w.startupTimer.unref();
      }
    });

    return w;
  }

  function sendRequestToWorker(w, op, args, timeoutMs) {
    return new Promise((resolve, reject) => {
      if (stopped || w.disposed || w.exited || !w.ready) {
        const err = new Error('PS worker is not ready.');
        err.preDispatch = !w.ready;
        reject(err);
        return;
      }

      const id = ++nextReqId;
      const payload = JSON.stringify({ id, op, args: args ?? {} }) + '\n';

      const timer = setTimeout(() => {
        if (w.inFlight?.id === id) {
          w.inFlight = null;
        }
        killAndDiscardWorker(w);
        reject(new Error(`Worker operation '${op}' (id=${id}) timed out after ${timeoutMs}ms.`));
      }, timeoutMs);
      if (typeof timer.unref === 'function') {
        timer.unref();
      }

      w.inFlight = { id, op, resolve, reject, timer };
      try {
        w.child.stdin.write(payload, 'utf8');
      } catch (writeErr) {
        if (w.inFlight?.id === id) {
          w.inFlight = null;
        }
        clearTimeout(timer);
        killAndDiscardWorker(w);
        reject(new Error(`Failed writing request to sidecar-worker.ps1: ${writeErr?.message || writeErr}`));
      }
    });
  }

  function invoke(op, args = {}, { timeoutMs = 25000 } = {}) {
    if (!Object.hasOwn(OP_TO_FALLBACK_SCRIPT, op)) {
      return Promise.reject(new Error(`Unknown PS worker op '${op}'.`));
    }
    const task = async () => {
      if (stopped) {
        throw new Error('PS worker has been stopped.');
      }
      let w;
      try {
        w = await ensureWorkerReady();
      } catch (startupErr) {
        if (startupErr?.preDispatch && !stopped) {
          const scriptName = OP_TO_FALLBACK_SCRIPT[op];
          return runPowerShellJsonImpl(scriptName, args, { psDir, dataDir, timeoutMs });
        }
        throw startupErr;
      }
      return sendRequestToWorker(w, op, args, timeoutMs);
    };

    const next = queueTail.then(task, task);
    queueTail = next.catch(() => {});
    return next;
  }

  async function stop() {
    stopped = true;
    await queueTail.catch(() => {});
    const current = worker;
    if (!current) return;
    worker = null;
    if (current.startupTimer) {
      clearTimeout(current.startupTimer);
      current.startupTimer = null;
    }
    if (!current.exited) {
      try {
        current.child.stdin?.end?.();
      } catch {}
      let graceTimer = null;
      await Promise.race([
        current.exitPromise,
        new Promise((resolve) => {
          graceTimer = setTimeout(resolve, stopGraceMs);
          if (typeof graceTimer.unref === 'function') graceTimer.unref();
        }),
      ]);
      if (graceTimer) clearTimeout(graceTimer);
      if (!current.exited) {
        killAndDiscardWorker(current);
        await Promise.race([
          current.exitPromise,
          new Promise((resolve) => setTimeout(resolve, 500)),
        ]);
      }
    }
  }

  return {
    invoke,
    stop,
    isRunning: () => Boolean(worker && !worker.exited && !worker.disposed),
    getPid: () => (worker && !worker.exited && !worker.disposed ? worker.child?.pid ?? null : null),
  };
}
