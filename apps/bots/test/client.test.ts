// A game server that misbehaves before the game starts: it opens the connection but never lets the bot in, closes
// it first, or sends an event the bot can't take. A long-running canary must fail such a game, never wait on it or
// crash (ADR 0140). The server speaks just enough WebSocket and Engine.IO for socket.io-client.
import { createHash } from "node:crypto";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import type { Duplex } from "node:stream";
import { afterEach, describe, expect, it } from "vitest";
import { BotClient } from "../src/client.js";
import { type GameDeps, guarded, playGame } from "../src/game.js";
import { silent } from "../src/log.js";
import { seededRng } from "../src/rng.js";
import { Stats } from "../src/stats.js";
import { scripted } from "../src/strategy.js";

/** A server text frame (servers don't mask). */
function frame(text: string): Buffer {
  const payload = Buffer.from(text);
  if (payload.length < 126) return Buffer.concat([Buffer.from([0x81, payload.length]), payload]);
  const head = Buffer.from([0x81, 126, 0, 0]);
  head.writeUInt16BE(payload.length, 2);
  return Buffer.concat([head, payload]);
}

/** The client's text frames (masked, under 64 KiB), as they arrive. */
function onText(sock: Duplex, cb: (text: string) => void): void {
  let buf = Buffer.alloc(0);
  sock.on("data", (d: Buffer) => {
    buf = Buffer.concat([buf, d]);
    for (;;) {
      if (buf.length < 2) return;
      let len = buf[1]! & 0x7f;
      let off = 2;
      if (len === 126) {
        if (buf.length < 4) return;
        len = buf.readUInt16BE(2);
        off = 4;
      }
      const masked = (buf[1]! & 0x80) !== 0;
      const end = off + (masked ? 4 : 0) + len;
      if (buf.length < end) return;
      const data = Buffer.from(buf.subarray(end - len, end));
      if (masked) for (let i = 0; i < data.length; i++) data[i] = data[i]! ^ buf[off + (i % 4)]!;
      const text = (buf[0]! & 0x0f) === 1;
      buf = buf.subarray(end);
      if (text) cb(data.toString());
    }
  });
}

type Behavior = "silent" | "closes" | "malformed";

const servers: Array<() => Promise<void>> = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((close) => close()));
});

/**
 * silent: opens the transport, never answers the Socket.IO connect (a handshake stuck on Redis). closes: the same,
 * then closes the connection 100 ms later. malformed: lets the bot in, then sends a room:state of null.
 */
async function fakeGame(behavior: Behavior): Promise<string> {
  const sockets = new Set<Duplex>();
  const server = createServer((_, res) => res.writeHead(404).end());
  server.on("upgrade", (req, sock: Duplex) => {
    sockets.add(sock);
    const accept = createHash("sha1")
      .update(`${String(req.headers["sec-websocket-key"])}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
      .digest("base64");
    sock.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    sock.write(frame(`0${JSON.stringify({ sid: "e1", upgrades: [], pingInterval: 25000, pingTimeout: 20000, maxPayload: 1e6 })}`));
    if (behavior === "closes") setTimeout(() => sock.destroy(), 100);
    onText(sock, (text) => {
      if (behavior !== "malformed" || !text.startsWith("40")) return;
      sock.write(frame(`40${JSON.stringify({ sid: "s1" })}`));
      sock.write(frame(`42${JSON.stringify(["room:state", null])}`));
    });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  servers.push(
    () =>
      new Promise<void>((resolve) => {
        for (const s of sockets) s.destroy();
        server.close(() => resolve());
      }),
  );
  return `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

const bot = (url: string, openTimeoutMs?: number) =>
  new BotClient({
    urls: [url],
    startAt: 0,
    socketPath: "/socket.io",
    origin: undefined,
    log: silent,
    stats: new Stats(),
    rng: seededRng(1),
    ackTimeoutMs: 1000,
    reconnectGiveUpMs: 1000,
    ...(openTimeoutMs ? { openTimeoutMs } : {}),
  });

const deps = (url: string): GameDeps => ({
  urls: [url],
  socketPath: "/socket.io",
  origin: undefined,
  words: new Map(),
  strategy: scripted(),
  log: silent,
  stats: new Stats(),
  rng: seededRng(1),
  ackTimeoutMs: 1000,
  reconnectGiveUpMs: 1000,
  synthetic: true,
});

describe("a bot's connection", () => {
  it("fails when the server never lets it in", async () => {
    const b = bot(await fakeGame("silent"), 300);
    const t0 = Date.now();
    await expect(b.connect()).rejects.toThrow("not connected within 300 ms");
    expect(Date.now() - t0).toBeLessThan(2000);
    b.close();
  });

  it("fails at once when the server closes it before letting it in", async () => {
    const b = bot(await fakeGame("closes")); // the default 10 s timeout is past the test's own
    await expect(b.connect()).rejects.toThrow("closed before connecting");
    b.close();
  });

  it("fails at once when the bot is closed while it connects", async () => {
    const b = bot(await fakeGame("silent"));
    const connecting = b.connect();
    setTimeout(() => b.close(), 100);
    await expect(connecting).rejects.toThrow("closed");
  });

  it("fails the bot, not the process, on an event it can't take", async () => {
    const b = bot(await fakeGame("malformed"));
    const fatal = new Promise<string>((resolve) => b.once("fatal", resolve));
    await b.connect();
    expect(await fatal).toMatch(/^room:state: /);
    b.close();
  });
});

describe("a game that can't start", () => {
  it("fails at its timeout when the server never lets the bots in", async () => {
    const t0 = Date.now();
    const r = await playGame(deps(await fakeGame("silent")), { mode: "private", players: 3, timeoutMs: 800, stallGraceMs: 30_000, urlOffset: 0 });
    expect(r).toMatchObject({ ok: false, aborted: false, failure: expect.stringContaining("not started within 800 ms") });
    expect(Date.now() - t0).toBeLessThan(2000);
  });

  it("ends at once, as aborted, when it's stopped while the bots connect", async () => {
    const stop = new AbortController();
    setTimeout(() => stop.abort(), 200);
    const t0 = Date.now();
    const r = await playGame(deps(await fakeGame("silent")), {
      mode: "private",
      players: 3,
      timeoutMs: 60_000,
      stallGraceMs: 30_000,
      urlOffset: 0,
      signal: stop.signal,
    });
    expect(r).toMatchObject({ ok: false, aborted: true, failure: "aborted" });
    expect(Date.now() - t0).toBeLessThan(1500);
  });
});

describe("guarded handlers", () => {
  it("turn a throw or a rejection into the game's failure, and leave the rest alone", async () => {
    const failures: string[] = [];
    const fail = (why: string) => failures.push(why);
    guarded("round:start", fail, () => {
      throw new Error("no category");
    })();
    guarded("vote:start", fail, async () => {
      throw new Error("no items");
    })();
    guarded("game:end", fail, (n: number) => n + 1)(1);
    await new Promise((r) => setImmediate(r));
    expect(failures).toEqual(["round:start: no category", "vote:start: no items"]);
  });
});
