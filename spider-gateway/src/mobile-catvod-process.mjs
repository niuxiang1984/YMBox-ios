import { EventEmitter } from 'node:events';
import path from 'node:path';
import { PassThrough, Writable } from 'node:stream';
import { Worker } from 'node:worker_threads';

// The manager owns the same bounded request protocol on both platforms. iOS
// cannot spawn a process, so each untrusted bundle gets a disposable V8 worker.
export function createMobileCatVodProcess({ bundlePath, runtimeDir, runnerPath, maxLineBytes, disableListen }) {
  const result = new EventEmitter();
  const control = new PassThrough();
  // 参考 ReelFlow 跑法（用户 2026-12-16）：bundle
  // 原样在 Node 里跑，不开 --permission 权限模型。
  // 权限模型是 douer/smdl 真机 fs 受限的根源，
  // 放行祖先链也堵不完。iOS app 沙盒本身就是
  // 边界，worker 仍隔离崩溃面。
  const permissions = [];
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
    resourceLimits: { maxOldGenerationSizeMb: 512, stackSizeMb: 16 },
    name: 'tvbox-catvod'
  });
  let closed = false;
  let stderrTail = '';
  result.exitCode = null;
  result.signalCode = null;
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
    result.exitCode = code;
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
  result.kill = () => worker.terminate();
  return result;
}
