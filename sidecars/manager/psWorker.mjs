import path from 'node:path';
import { spawn } from 'node:child_process';
import { StringDecoder } from 'node:string_decoder';
import { buildChildEnv, runPowerShellJson, stripBom } from './fsSafe.mjs';

const OP_TO_FALLBACK_SCRIPT = Object.freeze({
  'detect-env': 'detect-env.ps1',
  'config-rmw': 'config-rmw.ps1',
  'projects-rmw': 'projects-rmw.ps1',
  'query-locks': 'query-locks.ps1',
  'probe-provisioner-mutex': 'probe-provisioner-mutex.ps1',
});

const READ_ONLY_OPS = new Set(['detect-env', 'query-locks', 'probe-provisioner-mutex']);

function createAbortError(message = 'Operation aborted.') {
  return Object.assign(new Error(message), { name: 'AbortError' });
}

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
  let activeOp = null;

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

  async function ensureWorkerReady(signal = null) {
    if (stopped) {
      throw new Error('PS worker has been stopped.');
    }
    if (signal?.aborted) {
      throw createAbortError();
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
      if (signal?.aborted) {
        killAndDiscardWorker(w);
        reject(createAbortError());
        return;
      }
      let onAbort = null;
      const cleanup = () => {
        if (onAbort && signal) {
          signal.removeEventListener('abort', onAbort);
          onAbort = null;
        }
      };
      w.startupResolve = (val) => {
        cleanup();
        resolve(val);
      };
      w.startupReject = (err) => {
        cleanup();
        reject(err);
      };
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
      if (signal) {
        onAbort = () => {
          if (w.startupTimer) {
            clearTimeout(w.startupTimer);
            w.startupTimer = null;
          }
          const rej = w.startupReject;
          w.startupResolve = null;
          w.startupReject = null;
          killAndDiscardWorker(w);
          if (rej) {
            rej(createAbortError());
          } else {
            cleanup();
          }
        };
        signal.addEventListener('abort', onAbort, { once: true });
      }
    });

    return w;
  }

  function sendRequestToWorker(w, op, args, timeoutMs, signal = null) {
    return new Promise((resolve, reject) => {
      if (signal?.aborted) {
        reject(createAbortError());
        return;
      }
      if (stopped || w.disposed || w.exited || !w.ready) {
        const err = new Error('PS worker is not ready.');
        err.preDispatch = !w.ready;
        reject(err);
        return;
      }

      const id = ++nextReqId;
      const payload = JSON.stringify({ id, op, args: args ?? {} }) + '\n';
      let onAbort = null;
      const cleanup = () => {
        if (onAbort && signal) {
          signal.removeEventListener('abort', onAbort);
          onAbort = null;
        }
      };

      const timer = setTimeout(() => {
        if (w.inFlight?.id === id) {
          w.inFlight = null;
        }
        cleanup();
        killAndDiscardWorker(w);
        reject(new Error(`Worker operation '${op}' (id=${id}) timed out after ${timeoutMs}ms.`));
      }, timeoutMs);
      if (typeof timer.unref === 'function') {
        timer.unref();
      }

      w.inFlight = {
        id,
        op,
        resolve: (val) => {
          cleanup();
          resolve(val);
        },
        reject: (err) => {
          cleanup();
          reject(err);
        },
        timer,
      };

      if (signal) {
        onAbort = () => {
          if (w.inFlight?.id === id) {
            w.inFlight = null;
          }
          clearTimeout(timer);
          cleanup();
          killAndDiscardWorker(w);
          reject(createAbortError());
        };
        signal.addEventListener('abort', onAbort, { once: true });
      }

      try {
        w.child.stdin.write(payload, 'utf8');
      } catch (writeErr) {
        if (w.inFlight?.id === id) {
          w.inFlight = null;
        }
        clearTimeout(timer);
        cleanup();
        killAndDiscardWorker(w);
        reject(new Error(`Failed writing request to sidecar-worker.ps1: ${writeErr?.message || writeErr}`));
      }
    });
  }

  function invoke(op, args = {}, { timeoutMs = 25000, signal = null } = {}) {
    if (!Object.hasOwn(OP_TO_FALLBACK_SCRIPT, op)) {
      return Promise.reject(new Error(`Unknown PS worker op '${op}'.`));
    }
    if (signal?.aborted) {
      return Promise.reject(createAbortError());
    }
    const task = async () => {
      if (stopped) {
        throw new Error('PS worker has been stopped.');
      }
      if (signal?.aborted) {
        throw createAbortError();
      }
      activeOp = op;
      try {
        let w;
        try {
          w = await ensureWorkerReady(signal);
        } catch (startupErr) {
          if (startupErr?.preDispatch && !stopped && !signal?.aborted) {
            const scriptName = OP_TO_FALLBACK_SCRIPT[op];
            return runPowerShellJsonImpl(scriptName, args, { psDir, dataDir, timeoutMs, signal });
          }
          throw startupErr;
        }
        return await sendRequestToWorker(w, op, args, timeoutMs, signal);
      } finally {
        activeOp = null;
      }
    };

    const next = queueTail.then(task, task);
    queueTail = next.catch(() => {});
    return next;
  }

  function recycle() {
    const next = queueTail.then(() => {
      if (worker) killAndDiscardWorker(worker);
    });
    queueTail = next.catch(() => {});
    return next;
  }

  async function stop() {
    stopped = true;
    const current = worker;
    const isIdleOrReadOnly =
      (!activeOp && !current?.inFlight) || (activeOp !== null && READ_ONLY_OPS.has(activeOp));
    if (isIdleOrReadOnly) {
      if (current) {
        worker = null;
        killAndDiscardWorker(current);
        if (!current.exited) {
          let fastTimer = null;
          await Promise.race([
            current.exitPromise,
            new Promise((resolve) => {
              fastTimer = setTimeout(resolve, 200);
              if (typeof fastTimer.unref === 'function') fastTimer.unref();
            }),
          ]);
          if (fastTimer) clearTimeout(fastTimer);
        }
      }
      return;
    }

    await queueTail.catch(() => {});
    const remaining = worker;
    if (!remaining) return;
    worker = null;
    if (remaining.startupTimer) {
      clearTimeout(remaining.startupTimer);
      remaining.startupTimer = null;
    }
    if (!remaining.exited) {
      try {
        remaining.child.stdin?.end?.();
      } catch {}
      let graceTimer = null;
      await Promise.race([
        remaining.exitPromise,
        new Promise((resolve) => {
          graceTimer = setTimeout(resolve, stopGraceMs);
          if (typeof graceTimer.unref === 'function') graceTimer.unref();
        }),
      ]);
      if (graceTimer) clearTimeout(graceTimer);
      if (!remaining.exited) {
        killAndDiscardWorker(remaining);
        let killTimer = null;
        await Promise.race([
          remaining.exitPromise,
          new Promise((resolve) => {
            killTimer = setTimeout(resolve, 500);
            if (typeof killTimer.unref === 'function') killTimer.unref();
          }),
        ]);
        if (killTimer) clearTimeout(killTimer);
      }
    }
  }

  return {
    invoke,
    stop,
    recycle,
    isRunning: () => Boolean(worker && !worker.exited && !worker.disposed),
    getPid: () => (worker && !worker.exited && !worker.disposed ? worker.child?.pid ?? null : null),
  };
}
