import { EventEmitter } from 'node:events';
import path from 'node:path';
import { PassThrough, Writable } from 'node:stream';
import { Worker } from 'node:worker_threads';

// The manager owns the same bounded request protocol on both platforms. iOS
// cannot spawn a process, so each untrusted bundle gets a disposable V8 worker.
export function createMobileCatVodProcess({ bundlePath, runtimeDir, runnerPath, maxLineBytes, disableListen }) {
  const result = new EventEmitter();
  const control = new PassThrough();
  // 大包启动读 app 容器内多级目录（douer/smdl
  // 真机 allow-fs-read 受限，用户 2026-12-16）。
  // 放行 runtime/bundle 祖先链到容器根，仍不出
  // app 沙盒。
  const ancestors = (p, levels) => {
    const out = [];
    let cur = p;
    for (let i = 0; i < levels; i += 1) {
      cur = path.dirname(cur);
      if (cur === '/' || out.includes(cur)) break;
      out.push(cur);
    }
    return out;
  };
  const permissions = [
    '--permission',
    `--allow-fs-read=${path.dirname(runnerPath)}`,
    `--allow-fs-read=${bundlePath}`,
    ...ancestors(bundlePath, 5)
      .map((d) => `--allow-fs-read=${d}`),
    ...ancestors(runtimeDir, 5)
      .flatMap((d) => [`--allow-fs-read=${d}`,
                       `--allow-fs-write=${d}`]),
    `--allow-fs-read=${runtimeDir}`,
    '--allow-fs-read=/tmp',
    '--allow-fs-read=/private/tmp',
    `--allow-fs-write=${runtimeDir}`,
    '--allow-fs-write=/tmp',
    '--allow-fs-write=/private/tmp'
  ];
  // Workers do not inherit the parent's permission model. Explicitly start
  // them with their own file allowlist and no addons, subprocesses or workers.
  if (process.allowedNodeEnvironmentFlags.has('--allow-net')) permissions.push('--allow-net');
  const worker = new Worker(new URL('./mobile-catvod-worker.mjs', import.meta.url), {
    workerData: { bundlePath, runtimeDir, maxLineBytes, disableListen: disableListen === true },
    execArgv: permissions,
    env: { NODE_ENV: 'development', UNDICI_NO_WASM_SIMD: '1' },
    // stdout/stderr 管道在 iOS NodeMobile 上偶发
    // EBADF worker 初始化失败（smdl 真机
    // 2026-12-16）；不管道，日志走 parentPort
    // 协议外丢弃。
    argv: [], stdout: false, stderr: false,
    // 大包（9-10MB CatPaw）求值+Fastify 启动在
    // 160MB 堆下真机 abort 整 app（本地 Node 无此
    // 限额跑通，用户 2026-12-15 douer 接口闪退）。
    resourceLimits: { maxOldGenerationSizeMb: 384, stackSizeMb: 8 },
    name: 'tvbox-catvod'
  });
  let closed = false;
  let stderrTail = '';
  worker.stdout?.resume();
  worker.stderr?.on('data', chunk => {
    stderrTail = (stderrTail + chunk.toString('utf8')).slice(-2048);
  });
  result.stderrTail = () => stderrTail.trim().split('\n').filter(Boolean).slice(-3).join(' | ');
  worker.on('message', line => {
    if (typeof line !== 'string' || Buffer.byteLength(line) > maxLineBytes) {
      result.emit('error', new Error('CatVod response exceeds the size limit'));
      void worker.terminate();
      return;
    }
    control.write(line);
  });
  worker.once('error', error => result.emit('error', error));
  worker.once('exit', code => {
    closed = true;
    control.end();
    result.emit('exit', code);
    result.emit('close', code);
  });
  result.stdin = new Writable({
    write(chunk, encoding, callback) {
      if (closed) return callback(new Error('CatVod worker is closed'));
      worker.postMessage({ line: chunk.toString('utf8') });
      callback();
    },
    final(callback) { worker.postMessage({ close: true }); callback(); }
  });
  result.stdio = [result.stdin, null, null, control];
  result.kill = () => { void worker.terminate(); };
  return result;
}
