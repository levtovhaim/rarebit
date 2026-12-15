// The game through a Redis failover and a hung connection (ADR 0163). make game-integration starts a primary and a
// replica on one Docker network, with a password, and sets TEST_REDIS_PRIMARY_URL / _HOST and TEST_REDIS_REPLICA_URL /
// _HOST (the URLs from here, the hosts for REPLICAOF inside the network). The pods reach Redis through a TCP proxy
// (test/tcp-proxy.ts): the failover's address switch, a path that goes dead without a reset, and a connection that
// drops at a chosen command. The event-loop stall test's pod doesn't: the proxy shares the stalled event loop.
import { stat } from "node:fs";
import { createClient } from "redis";
import type { Socket } from "socket.io-client";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { call, client, next, startPod, testConfig, type Pod, type Reply } from "./helpers.js";
import { startProxy, type Target, type TcpProxy } from "./tcp-proxy.js";

const env = {
  primaryUrl: process.env.TEST_REDIS_PRIMARY_URL ?? "",
  primaryHost: process.env.TEST_REDIS_PRIMARY_HOST ?? "",
  replicaUrl: process.env.TEST_REDIS_REPLICA_URL ?? "",
  replicaHost: process.env.TEST_REDIS_REPLICA_HOST ?? "",
};
const set = (v: string | undefined) => !!v && !["0", "false", "no"].includes(v.trim().toLowerCase());

/** As redisSuite (helpers.ts, ADR 0133): fails in CI or under make game-integration without its Redis pair, skips elsewhere. */
function pairSuite() {
  if (Object.values(env).every(Boolean)) return describe;
  if (set(process.env.CI) || set(process.env.RAREBIT_REQUIRE_INTEGRATION)) {
    throw new Error("TEST_REDIS_PRIMARY_URL/_HOST and TEST_REDIS_REPLICA_URL/_HOST aren't all set: run make game-integration");
  }
  console.warn("\n*** SKIPPED: the game's Redis failover tests. make game-integration runs them (Docker). ***\n");
  return describe.skip;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const hostPort = (url: string): Target => {
  const u = new URL(url);
  return { host: u.hostname, port: Number(u.port) };
};

/** Waits for `check` to hold, for up to `ms`. */
async function until(check: () => Promise<boolean>, ms = 5000): Promise<void> {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (await check()) return;
    await sleep(100);
  }
  throw new Error(`condition not met within ${ms} ms`);
}

/** A counter's value on a pod's /metrics, 0 when it has no sample yet. */
async function metric(p: Pod, name: string, labels = ""): Promise<number> {
  const text = await (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text();
  const line = text.split("\n").find((l) => l.startsWith(`${name}${labels ? `{${labels}}` : ""} `));
  return Number(line?.split(" ")[1] ?? 0);
}

const ready = async (p: Pod) => (await fetch(`http://127.0.0.1:${p.port}/readyz`)).status === 200;

pairSuite()("the game through a Redis failover", { timeout: 90_000 }, () => {
  const primary = createClient({ url: env.primaryUrl, RESP: 2 });
  const replica = createClient({ url: env.replicaUrl, RESP: 2 });
  let proxy: TcpProxy;
  let pods: Pod[] = [];
  let sockets: Socket[] = [];

  /** The game's connections each Redis holds, by name (rarebit-game:<pod>, ...:sub, ...:pub). */
  async function gameClients(redis: typeof primary): Promise<string[]> {
    const list = String(await redis.sendCommand(["CLIENT", "LIST"]));
    return [...list.matchAll(/ name=(rarebit-game:\S+)/g)].map((m) => m[1]!).sort();
  }

  async function replicaLinked(): Promise<boolean> {
    return (await replica.info("replication")).includes("master_link_status:up");
  }

  beforeEach(async () => {
    for (const r of [primary, replica]) {
      if (!r.isOpen) await r.connect();
      await r.sendCommand(["REPLICAOF", "NO", "ONE"]);
    }
    await primary.flushAll();
    await replica.sendCommand(["REPLICAOF", env.primaryHost, "6379"]);
    await until(replicaLinked, 10_000);
    proxy = await startProxy(hostPort(env.primaryUrl));
  });

  afterEach(async () => {
    for (const s of sockets) s.disconnect();
    await Promise.allSettled(pods.map((p) => p.server.close()));
    pods = [];
    sockets = [];
    await proxy.close();
    // Both back to primaries with nothing in them, whatever the test left.
    for (const r of [primary, replica]) await r.sendCommand(["REPLICAOF", "NO", "ONE"]);
    await Promise.all([primary.flushAll(), replica.flushAll()]);
  });

  /** A pod whose Redis is the proxy: REDIS_URL keeps the pair's password. */
  async function pod(name: string, over: Record<string, string> = {}) {
    const url = new URL(env.primaryUrl);
    url.host = `127.0.0.1:${proxy.port}`;
    const p = await startPod(name, testConfig({ REDIS_URL: url.toString(), ...over }));
    pods.push(p);
    return p;
  }

  async function player(p: Pod) {
    const s = await client(p);
    sockets.push(s);
    return s;
  }

  /** A private game: the host on one pod, the guest on the other, round 1 running. */
  async function startedGame(hostPod: Pod, guestPod: Pod) {
    const host = await player(hostPod);
    const guest = await player(guestPod);
    const created = await call(host, "room:create", { nickname: "דני" });
    expect(created.ok).toBe(true);
    const joined = await call(guest, "room:join", { roomCode: created.roomCode, nickname: "רותי" });
    expect(joined.ok).toBe(true);
    const starts = [next(host, "round:start"), next(guest, "round:start")];
    expect((await call(host, "game:start")).ok).toBe(true);
    await Promise.all(starts);
    return { host, guest, created, joined };
  }

  /** What a client does on `unavailable`: sends it again, a few times. */
  async function submitUntilTaken(socket: Socket, answer: string): Promise<Reply> {
    let reply: Reply = { ok: false };
    for (let i = 0; i < 10 && !reply.ok; i++) {
      reply = await call(socket, "answer:submit", { round: 1, answer });
      if (!reply.ok && reply.error !== "unavailable") break;
      if (!reply.ok) await sleep(300);
    }
    return reply;
  }

  /** The rest of the game: round 1's results with both answers scored, round 2, and the end, on both pods. */
  async function finishes(host: Socket, guest: Socket, hostId: string, guestId: string, endWithinMs = 20_000) {
    const results = await next(guest, "round:results");
    const points = Object.fromEntries(results.answers.map((a: any) => [a.playerId, a.points]));
    expect(points).toEqual({ [hostId]: 10, [guestId]: 10 });
    const ended = [next(host, "game:end", () => true, endWithinMs), next(guest, "game:end", () => true, endWithinMs)];
    await next(host, "round:start", (r) => r.round === 2);
    const [end] = await Promise.all(ended);
    expect(end.standings).toHaveLength(2);
  }

  it("finishes a game when Redis fails over to its replica mid-round", async () => {
    const [a, b] = [await pod("a", { ROUND_SECONDS: "8" }), await pod("b", { ROUND_SECONDS: "8" })];
    const { host, guest, created, joined } = await startedGame(a, b);
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);
    // The replica has everything so far (a real failover may lose the last writes: async replication).
    expect(Number(await primary.sendCommand(["WAIT", "1", "2000"]))).toBe(1);
    expect(await gameClients(primary)).toHaveLength(6);

    // The failover, as a manager (Sentinel, or a person) does it: promote the replica, point the address at it,
    // make the old primary a replica of it. The game's connections to the old one stay open: Redis keeps them.
    await replica.sendCommand(["REPLICAOF", "NO", "ONE"]);
    proxy.setTarget(hostPort(env.replicaUrl));
    await primary.sendCommand(["REPLICAOF", env.replicaHost, "6379"]);

    // The guest's answer during the switch: refused at most briefly, then taken by the new primary.
    expect(await submitUntilTaken(guest, "ארגנטינה")).toMatchObject({ ok: true });
    await finishes(host, guest, created.playerId, joined.playerId);

    // Both pods moved all three connections to the new primary, after a write was refused.
    for (const p of [a, b]) {
      expect(await metric(p, "game_redis_reconnects_total", 'reason="readonly"')).toBeGreaterThanOrEqual(1);
      expect(await ready(p)).toBe(true);
    }
    expect(await gameClients(primary)).toEqual([]);
    expect(await gameClients(replica)).toEqual(["a", "a:pub", "a:sub", "b", "b:pub", "b:sub"].map((n) => `rarebit-game:${n}`));
  });

  it("replaces a connection that hangs, and answers events within the command timeout meanwhile", async () => {
    const [a, b] = [await pod("a", { ROUND_SECONDS: "8" }), await pod("b", { ROUND_SECONDS: "8" })];
    const { host, guest, created, joined } = await startedGame(a, b);
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);

    // Every open connection to Redis goes dead without an error: no reply, no reset.
    const hungAt = Date.now();
    proxy.blackhole();
    const reply = await call(guest, "answer:submit", { round: 1, answer: "ארגנטינה" });
    const repliedAfter = Date.now() - hungAt;
    // Not held until the client gives up (5 s here, 6 s in the browser): unavailable once a Redis call reaches the
    // 1 s command timeout, or taken if the pod had already reconnected.
    expect(repliedAfter).toBeLessThan(3000);
    expect(reply.ok || reply.error === "unavailable").toBe(true);

    // Two probes in a row time out (each within its period plus the timeout), and the connections are replaced.
    await until(async () => (await metric(b, "game_redis_reconnects_total", 'reason="timeout"')) >= 1, 6000);
    const detectedAfter = Date.now() - hungAt;
    expect(detectedAfter).toBeLessThan(5000);
    console.log(`hung connection: event answered after ${repliedAfter} ms, connections replaced after ${detectedAfter} ms`);

    if (!reply.ok) expect(await submitUntilTaken(guest, "ארגנטינה")).toMatchObject({ ok: true });
    await finishes(host, guest, created.playerId, joined.playerId);
    for (const p of [a, b]) expect(await ready(p)).toBe(true);
  });

  it("goes on once Redis answers again after hanging for a while, new connections included", async () => {
    const [a, b] = [await pod("a", { ROUND_SECONDS: "14" }), await pod("b", { ROUND_SECONDS: "14" })];
    const { host, guest, created, joined } = await startedGame(a, b);
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);

    // 5 s in which every connection, the new ones too, takes the TCP connection and never answers: the new
    // connections hang in their handshake and are replaced again, at the backoff's pace.
    const hungAt = Date.now();
    proxy.blackhole(5000);
    await sleep(5000);
    expect(await ready(a)).toBe(false);
    await until(async () => (await ready(a)) && (await ready(b)), 15_000);
    console.log(`Redis hung for 5 s, new connections too: both pods ready again after ${Date.now() - hungAt} ms`);
    for (const p of [a, b]) expect(await metric(p, "game_redis_reconnects_total", 'reason="timeout"')).toBeGreaterThanOrEqual(2);
    expect(await submitUntilTaken(guest, "ארגנטינה")).toMatchObject({ ok: true });
    await finishes(host, guest, created.playerId, joined.playerId);
  });

  it("comes back with one connection of each after Redis froze and thawed, and delivers each broadcast once", async () => {
    const [a, b] = [await pod("a", { ROUND_SECONDS: "20" }), await pod("b", { ROUND_SECONDS: "20" })];
    const { host, guest, created, joined } = await startedGame(a, b);
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);
    const starts = { host: 0, guest: 0 };
    host.on("round:start", (r: any) => void (r.round === 2 && starts.host++));
    guest.on("round:start", (r: any) => void (r.round === 2 && starts.guest++));

    // Redis answers no client for 10 s, handshakes included (a frozen Redis: the connections stay open), then runs
    // everything it held at once. The pods replace their connections, and the new ones hang in their handshake
    // long enough to be replaced again while node-redis is still connecting them.
    await primary.sendCommand(["CLIENT", "PAUSE", "10000", "ALL"]);
    await sleep(10_000);
    await until(async () => (await ready(a)) && (await ready(b)), 20_000);
    for (const p of [a, b]) expect(await metric(p, "game_redis_reconnects_total", 'reason="timeout"')).toBeGreaterThanOrEqual(2);
    // Whatever was still connecting when it thawed has had its chance to finish.
    await sleep(3000);
    expect(await gameClients(primary)).toEqual(["a", "a:pub", "a:sub", "b", "b:pub", "b:sub"].map((n) => `rarebit-game:${n}`));
    // And no connection without a name (one a stray connect loop opened): every client but this test's own and the
    // replica's link.
    const ownId = String(await primary.sendCommand(["CLIENT", "ID"]));
    const lines = async (type: string) => String(await primary.sendCommand(["CLIENT", "LIST", "TYPE", type])).trim().split("\n");
    const others = [...(await lines("normal")), ...(await lines("pubsub"))].filter((l) => l && !l.startsWith(`id=${ownId} `));
    expect(others.filter((l) => !l.includes(" name=rarebit-game:"))).toEqual([]);

    expect(await submitUntilTaken(guest, "ארגנטינה")).toMatchObject({ ok: true });
    await finishes(host, guest, created.playerId, joined.playerId, 40_000); // rounds of 20 s
    expect(starts).toEqual({ host: 1, guest: 1 });
  });

  it("fails no command and keeps its connections through event-loop stalls longer than the command timeout", async () => {
    // Straight to Redis, not through the proxy: the proxy runs in this process and would stall with the pod, adding
    // two loop turns (each 1.2 s here) to every round trip. In a cluster that path is the kernel's.
    const a = await pod("a", { REDIS_URL: env.primaryUrl });
    await sleep(1500); // a few probes first
    const errors = await metric(a, "game_redis_errors_total");
    // The process busy for 1.2 s at a time, nine times, in each phase of the event loop in turn: a timer, an I/O
    // callback (a file system reply) and an immediate. A stall in a timer delays the commands' writes; one in an I/O
    // callback or an immediate comes after them, so their deadlines pass while the replies wait in the socket.
    const busy = () => {
      const end = Date.now() + 1200;
      while (Date.now() < end);
    };
    const phases: ((f: () => void) => void)[] = [(f) => setTimeout(f, 0), (f) => stat(".", () => f()), (f) => setImmediate(f)];
    for (let i = 0; i < 9; i++) {
      await new Promise<void>((resolve) =>
        phases[i % phases.length]!(() => {
          busy();
          resolve();
        }),
      );
    }
    await sleep(2500);
    expect(await metric(a, "game_redis_errors_total")).toBe(errors); // not one command timed out
    expect(await metric(a, "game_redis_reconnects_total", 'reason="timeout"')).toBe(0);
    expect(await ready(a)).toBe(true);
  });

  it("hears the other pods though its connection dropped before Redis confirmed the adapter's subscriptions", async () => {
    const dropped = proxy.cutAt("psubscribe"); // the adapter's, sent together: its pattern, then its three channels
    let started = false;
    const starting = pod("b").then((p) => ((started = true), p));
    await dropped;
    expect(started).toBe(false); // nor ready before they're confirmed
    const b = await starting;
    const a = await pod("a");
    // The broadcasts: the guest joins on pod a, which tells the room; the host is on pod b.
    const host = await player(b);
    const created = await call(host, "room:create", { nickname: "דני" });
    const joined = next(host, "room:state", (room) => room.players.length === 2);
    expect((await call(await player(a), "room:join", { roomCode: created.roomCode, nickname: "רותי" })).ok).toBe(true);
    await joined;
    // The requests between pods: the host's seat resumes on pod a, which has pod b close its old connection.
    const closed = new Promise((resolve) => host.once("disconnect", resolve));
    const resumed = await call(await player(a), "room:resume", {
      roomCode: created.roomCode,
      playerId: created.playerId,
      token: created.token,
    });
    expect(resumed.ok).toBe(true);
    await closed;
    expect(await metric(b, "game_redis_errors_total")).toBeGreaterThanOrEqual(1); // the drop, reported
  });

  it("replaces the connections when the publisher and the subscriber reach different servers", async () => {
    const a = await pod("a");
    // Two primaries for a moment (no replication), and the address now leads to the second: only the subscriber
    // reconnects there (its connection killed), the command and publishing connections stay on the first.
    await replica.sendCommand(["REPLICAOF", "NO", "ONE"]);
    proxy.setTarget(hostPort(env.replicaUrl));
    await primary.sendCommand(["CLIENT", "KILL", "TYPE", "pubsub"]);
    await until(async () => (await metric(a, "game_redis_reconnects_total", 'reason="split"')) >= 1);
    await until(async () => (await gameClients(replica)).length === 3);
    expect(await gameClients(primary)).toEqual([]);
  });
});
