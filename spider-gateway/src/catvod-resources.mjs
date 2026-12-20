import { AsyncLocalStorage } from "node:async_hooks";

// Resource ownership tracking for in-process CatVod bundles (Arcane-style
// model, our own implementation): every timer/server/socket a bundle
// creates while running inside its AsyncLocalStorage context is recorded
// against that bundle, so switching interfaces can force-close the old
// bundle's resources instead of waiting for its stop() to clean up —
// the leftover timers/sockets are what made same-isolate switching leak.
const storage = new AsyncLocalStorage();
let installed = false;

export function createResourceContext(name, parent = null) {
  return {
    name,
    parent,
    timers: new Set(),
    servers: new Set(),
    sockets: new Set(),
    requests: new Set(),
    run(fn) { return storage.run(this, fn); }
  };
}

// Per-invoke child context: timers/sockets/requests a spider
// creates while handling one invoke are attributed here (ALS),
// so a timed-out/aborted invoke can be truly cancelled without
// killing the whole bundle session or other in-flight invokes.
export function createInvokeResourceContext(parent) {
  return createResourceContext(`${parent?.name || "bundle"}#invoke`, parent);
}

export function forceCloseInvokeResources(ctx) {
  if (!ctx) return { timers: 0, sockets: 0, requests: 0 };
  const counts = { timers: ctx.timers.size,
    sockets: ctx.sockets.size, requests: ctx.requests.size };
  for (const timer of ctx.timers) {
    try { timer.__catvodClear?.() ?? clearTimeout(timer); } catch {}
    try { clearInterval(timer); } catch {}
    try { clearImmediate(timer); } catch {}
  }
  ctx.timers.clear();
  for (const request of ctx.requests) {
    try { request.destroy?.(); } catch {}
  }
  ctx.requests.clear();
  for (const socket of ctx.sockets) {
    try { socket.destroy?.(); } catch {}
  }
  ctx.sockets.clear();
  // Servers belong to the bundle, never to one invoke.
  return counts;
}

function current() { return storage.getStore() || null; }

export function installResourceTracking() {
  if (installed) return;
  installed = true;
  const timers = globalThis;
  const original = {
    setTimeout: timers.setTimeout,
    setInterval: timers.setInterval,
    setImmediate: timers.setImmediate,
    clearTimeout: timers.clearTimeout,
    clearInterval: timers.clearInterval,
    clearImmediate: timers.clearImmediate
  };
  const wrap = (name, clearName) => (callback, delay, ...args) => {
    const ctx = current();
    if (!ctx || typeof callback !== "function") {
      return original[name](callback, delay, ...args);
    }
    const timer = original[name]((...cbArgs) => {
      if (name !== "setInterval") ctx.timers.delete(timer);
      // Bundle timer callbacks keep their ownership context (ALS
      // already propagates) and must not kill the gateway process.
      try {
        const result = callback(...cbArgs);
        if (result?.catch) result.catch(error =>
          console.error("CatVod bundle timer error:", error?.message || error));
      } catch (error) {
        console.error("CatVod bundle timer error:", error?.message || error);
      }
    }, delay, ...args);
    ctx.timers.add(timer);
    timer.__catvodClear = () => original[clearName](timer);
    return timer;
  };
  timers.setTimeout = wrap("setTimeout", "clearTimeout");
  timers.setInterval = wrap("setInterval", "clearInterval");
  timers.setImmediate = wrap("setImmediate", "clearImmediate");
  for (const name of ["clearTimeout", "clearInterval", "clearImmediate"]) {
    timers[name] = (timer) => {
      current()?.timers.delete(timer);
      return original[name](timer);
    };
  }
}

function trackServer(ctx, server) {
  if (!ctx || !server || typeof server.on !== "function") return server;
  ctx.servers.add(server);
  server.on("connection", (socket) => trackSocket(ctx, socket));
  server.once?.("close", () => ctx.servers.delete(server));
  return server;
}

function trackSocket(ctx, socket) {
  if (!ctx || !socket || typeof socket.on !== "function") return socket;
  ctx.sockets.add(socket);
  socket.once?.("close", () => ctx.sockets.delete(socket));
  // A bundle socket error must never become an uncaught exception
  // in the gateway process.
  socket.on?.("error", () => {});
  return socket;
}

function trackRequest(ctx, request) {
  if (!ctx || !request || typeof request.on !== "function") return request;
  ctx.requests.add(request);
  request.once?.("close", () => ctx.requests.delete(request));
  request.on?.("error", () => {});
  return request;
}

// Wrap net/http/https/timers modules handed to a bundle via require so
// resources it creates are attributed to its context. Gateway code uses
// its own imports and is never attributed.
export function wrapTrackedModule(name, moduleValue, ctx) {
  if (!ctx) return moduleValue;
  const bare = name.replace(/^node:/, "");
  if (!["net", "http", "https", "timers", "timers/promises"].includes(bare)) {
    return moduleValue;
  }
  return new Proxy(moduleValue, {
    get(object, property) {
      const value = object[property];
      if (typeof value !== "function") return value;
      if (property === "createServer") {
        return (...args) => trackServer(ctx, value(...args));
      }
      if (property === "connect" || property === "createConnection") {
        return (...args) => trackSocket(current() || ctx, value(...args));
      }
      if (property === "request" || property === "get") {
        return (...args) => trackRequest(current() || ctx, value(...args));
      }
      if (["setTimeout", "setInterval", "setImmediate"].includes(property)
          && bare.startsWith("timers")) {
        return (...args) => {
          const timer = value(...args);
          if (timer && typeof timer === "object") {
            (current() || ctx).timers.add(timer);
            timer.__catvodClear = () => { try { clearTimeout(timer); } catch {} };
          }
          return timer;
        };
      }
      // Never bind anything else: classes (http.ServerResponse,
      // net.Socket, https.Agent...) bound to the module object
      // break the `ServerResponse.call(this, req)` initialization
      // light-my-request (Fastify inject) relies on — the mock
      // response then has no header store and setHeader('foo')
      // throws "Cannot set properties of undefined" (kstore
      // bundle, 2026-12-17). Unbound references are identical to
      // the real module's.
      return value;
    }
  });
}

// Force-close everything the bundle owns. Called before stop() on
// switch: sockets/timers die immediately, stop() then only has to
// release in-memory state and gets a 1s race in the manager.
export function forceCloseResources(ctx) {
  if (!ctx) return { timers: 0, servers: 0, sockets: 0, requests: 0 };
  const counts = {
    timers: ctx.timers.size, servers: ctx.servers.size,
    sockets: ctx.sockets.size, requests: ctx.requests.size
  };
  for (const timer of ctx.timers) {
    try { timer.__catvodClear?.() ?? clearTimeout(timer); } catch {}
    try { clearInterval(timer); } catch {}
    try { clearImmediate(timer); } catch {}
  }
  ctx.timers.clear();
  for (const request of ctx.requests) {
    try { request.destroy?.(); } catch {}
  }
  ctx.requests.clear();
  for (const socket of ctx.sockets) {
    try { socket.destroy?.(); } catch {}
  }
  ctx.sockets.clear();
  for (const server of ctx.servers) {
    try { server.closeAllConnections?.(); } catch {}
    try { server.close?.(); } catch {}
  }
  ctx.servers.clear();
  return counts;
}
