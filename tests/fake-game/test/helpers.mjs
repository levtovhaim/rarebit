// Test helpers: a manual clock for the engine, a small category set on disk, and a minimal
// Socket.IO client over Node's built-in WebSocket (Engine.IO 4 framing), so the wire tests need
// no client library.
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

/** A clock that only moves when told to, running due timers in order. */
export function manualClock(start = 1_700_000_000_000) {
  let t = start;
  const timers = [];
  return {
    now: () => t,
    schedule(fn, ms) {
      const timer = { at: t + ms, fn, live: true };
      timers.push(timer);
      return () => {
        timer.live = false;
      };
    },
    advance(ms) {
      const end = t + ms;
      for (;;) {
        const due = timers.filter((x) => x.live && x.at <= end).sort((a, b) => a.at - b.at)[0];
        if (!due) break;
        t = due.at;
        due.live = false;
        due.fn();
      }
      t = end;
    },
    pending: () => timers.filter((x) => x.live).length,
  };
}

/**
 * A word-list directory with one playable category: "animal" has only א with 3+ words, so every
 * round is (animal, א). Also "thin", whose letters all have fewer than 3 words, and whose words
 * "animal" refuses (ADR 0194).
 */
export function wordsDir() {
  const dir = mkdtempSync(join(tmpdir(), "fake-game-words-"));
  const write = (id, name, words, more = {}) =>
    writeFileSync(join(dir, `${id}.json`), JSON.stringify({ id, name, kind: "regular", ...more, lists: [{ source: "test", license: "MIT", words }] }));
  write("animal", "חי", ["אריה", "ארנב", "אווז", "אלפקה", "אנקונדה", "בבון", "בונה"], { refuses: ["thin"] });
  write("thin", "דק", ["גמל", "גדי", "דב", "אורן", "אווז"]);
  return dir;
}

/** A built web UI stand-in: index.html and one hashed asset. */
export function webDir() {
  const dir = mkdtempSync(join(tmpdir(), "fake-game-web-"));
  writeFileSync(join(dir, "index.html"), "<!doctype html><title>t</title><script type=module src=./assets/index-Ab12.js></script>");
  mkdirSync(join(dir, "assets"));
  writeFileSync(join(dir, "assets", "index-Ab12.js"), "console.log(1)");
  writeFileSync(join(dir, "assets", "font-Cd34.woff2"), "w");
  writeFileSync(join(dir, "recover.js"), "void 0");
  writeFileSync(join(dir, "secret.txt"), "not served");
  return dir;
}

/** Collects emitted events, per room: emit(room, event, payload). */
export function recorder() {
  const events = [];
  return {
    emit: (room, event, payload) => events.push({ room, event, payload }),
    events,
    of: (event) => events.filter((e) => e.event === event).map((e) => e.payload),
    clear: () => events.splice(0),
  };
}

/** A Socket.IO client: emit(event, payload) resolves with the acknowledgement. */
export function connect(baseUrl, { path = "/socket.io" } = {}) {
  const ws = new WebSocket(`${baseUrl.replace(/^http/, "ws")}${path}/?EIO=4&transport=websocket`);
  const acks = new Map();
  const listeners = new Map();
  const received = [];
  let nextId = 0;
  let connected;
  const ready = new Promise((resolve, reject) => {
    connected = resolve;
    ws.addEventListener("error", () => reject(new Error("websocket error")));
  });
  const closed = new Promise((resolve) => ws.addEventListener("close", resolve));
  ws.addEventListener("message", ({ data }) => {
    const text = String(data);
    if (text.startsWith("0")) return ws.send("40"); // Engine.IO open: connect to the main namespace
    if (text === "2") return ws.send("3"); // ping
    if (text.startsWith("40")) return connected();
    if (text.startsWith("41")) return ws.close(); // the server disconnected this socket
    const m = /^4([23])(\d*)(.*)$/s.exec(text);
    if (!m) return;
    const [, kind, id, body] = m;
    const args = JSON.parse(body);
    if (kind === "3") {
      acks.get(Number(id))?.(args[0]);
      acks.delete(Number(id));
      return;
    }
    const [event, payload] = args;
    received.push({ event, payload });
    for (const fn of listeners.get(event) ?? []) fn(payload);
  });
  return {
    ready,
    closed,
    received,
    of: (event) => received.filter((e) => e.event === event).map((e) => e.payload),
    on(event, fn) {
      listeners.set(event, [...(listeners.get(event) ?? []), fn]);
    },
    /** The next `event` (or the next one `match` accepts). */
    next(event, match = () => true, timeoutMs = 5000) {
      return new Promise((resolve, reject) => {
        const t = setTimeout(() => reject(new Error(`no ${event} within ${timeoutMs} ms`)), timeoutMs);
        const fn = (p) => {
          if (!match(p)) return;
          clearTimeout(t);
          listeners.set(event, listeners.get(event).filter((x) => x !== fn));
          resolve(p);
        };
        this.on(event, fn);
      });
    },
    emit(event, payload) {
      const id = nextId++;
      return new Promise((resolve, reject) => {
        const t = setTimeout(() => reject(new Error(`no reply to ${event}`)), 5000);
        acks.set(id, (reply) => {
          clearTimeout(t);
          resolve(reply);
        });
        ws.send(`42${id}${JSON.stringify(payload === undefined ? [event] : [event, payload])}`);
      });
    },
    /** An event with no acknowledgement callback (the server ignores it). */
    send(event, payload) {
      ws.send(`42${JSON.stringify([event, payload])}`);
    },
    close() {
      ws.close();
      return closed;
    },
  };
}
