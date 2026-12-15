// The Redis connection supervisor (ADR 0163) against fake connections: the command deadline, READONLY and a failed
// probe replacing all three connections, the backoff between replacements, the eviction-policy warning, and a
// shutdown that a hung connection can't hold. The real thing, against Redis: redis-failover.integration.test.ts.
import { EventEmitter } from "node:events";
import { stat } from "node:fs";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Logger } from "../src/log.js";
import { isReadOnly, REDIS_TIMING, RedisTimeoutError, superviseRedis, type ReconnectReason } from "../src/redis.js";
import type { Redis } from "../src/store.js";

const never = () => new Promise<never>(() => {});
const readOnly = () => Promise.reject(new Error("READONLY You can't write against a read only replica."));

class FakeClient extends EventEmitter {
  isReady = false;
  isOpen = false;
  connects = 0;
  destroys = 0;
  /** Whether connect() gets as far as ready (false: the TCP connection comes up and the handshake hangs). */
  handshakes = true;
  set: () => Promise<unknown> = async () => "OK";
  get: (key: string) => Promise<unknown> = async () => "value";
  publish: (channel: string, message: string) => Promise<number> = async () => 1;
  configGet: () => Promise<Record<string, string>> = async () => ({ "maxmemory-policy": "noeviction" });
  close: () => Promise<void> = async () => {
    this.isOpen = false;
    this.isReady = false;
  };
  subscriptions = new Map<string, (message: string) => void>();

  async connect() {
    this.connects++;
    this.isOpen = true;
    this.emit("connect");
    if (this.handshakes) {
      this.isReady = true;
      this.emit("ready");
    }
    return this;
  }
  destroy() {
    this.destroys++;
    this.isOpen = false;
    this.isReady = false;
    this.emit("end");
  }
  sendCommand(args: string[]) {
    return args[0] === "PUBLISH" ? this.publish(args[1]!, args[2]!) : Promise.resolve(null);
  }
  /** What Redis does with a subscription, or with its end: confirms it, or (a rejection, or no answer) doesn't. */
  confirms: (name: string) => Promise<void> = async () => {};
  // As node-redis: a subscription is kept only once Redis has confirmed it.
  async subscribe(channels: string | string[], listener: (message: string) => void) {
    const names = [channels].flat();
    await this.confirms(names[0]!);
    for (const name of names) this.subscriptions.set(name, listener);
  }
  pSubscribe = (pattern: string, listener: (message: string) => void) => this.subscribe(pattern, listener);
  async unsubscribe(name: string) {
    await this.confirms(name);
    this.subscriptions.delete(name);
  }
  pUnsubscribe = (pattern: string) => this.unsubscribe(pattern);
}

function setup(timing = REDIS_TIMING) {
  const command = new FakeClient();
  const sub = new FakeClient();
  const pub = new FakeClient();
  // The publisher reaches this pod's subscriber, as on one Redis.
  pub.publish = async (channel, message) => {
    const listener = sub.subscriptions.get(channel);
    if (!listener) return 0;
    queueMicrotask(() => listener(message));
    return 1;
  };
  const reasons: ReconnectReason[] = [];
  const errors: unknown[] = [];
  const warnings: [Record<string, unknown>, string][] = [];
  const infos: string[] = [];
  const log = {
    warn: (fields: Record<string, unknown>, msg: string) => void warnings.push([fields, msg]),
    info: (_fields: Record<string, unknown>, msg: string) => void infos.push(msg),
  } as unknown as Logger;
  const conns = superviseRedis(
    { command: command as unknown as Redis, sub: sub as unknown as Redis, pub: pub as unknown as Redis },
    { podId: "p", log, onReconnect: (r) => void reasons.push(r), onError: (e) => void errors.push(e) },
    timing,
  );
  return { command, sub, pub, conns, reasons, errors, warnings, infos, all: [command, sub, pub] };
}

/** Started: all three connected, the probe's channel subscribed. */
async function started(timing = REDIS_TIMING) {
  const s = setup(timing);
  const done = s.conns.start();
  await vi.advanceTimersByTimeAsync(50);
  await done;
  return s;
}

describe("the Redis connections", () => {
  beforeEach(() => {
    vi.useFakeTimers();
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  it("tells a write a replica refused from other errors", () => {
    expect(isReadOnly(new Error("READONLY You can't write against a read only replica. script: abc, on @user_script:1."))).toBe(true);
    expect(isReadOnly(new Error("ERR READONLY is not a command"))).toBe(false);
    expect(isReadOnly("READONLY")).toBe(false);
  });

  it("starts once all three are ready, and subscribes the probe's channel", async () => {
    const s = await started();
    expect(s.all.map((c) => c.connects)).toEqual([1, 1, 1]);
    expect([...s.sub.subscriptions.keys()]).toEqual(["rb:probe:p"]);
    expect(s.conns.isUp()).toBe(true);
    // A quiet probe: it writes and gets its message back, and replaces nothing.
    await vi.advanceTimersByTimeAsync(5000);
    expect(s.reasons).toEqual([]);
    await s.conns.close();
    expect(s.conns.isUp()).toBe(false);
  });

  it("fails a command that doesn't answer within the deadline, and probes the connections then", async () => {
    const s = await started();
    s.command.get = never;
    s.command.set = never; // the probe's write hangs too: the connection is dead
    const result = s.conns.command.get("k").then(
      () => "answered",
      (err: unknown) => err,
    );
    // The deadline, and the look after I/O that follows it (an immediate, which runs once the clock moves on).
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.commandTimeoutMs + 1);
    expect(await result).toBeInstanceOf(RedisTimeoutError);
    // One probe that times out could be a slow moment: nothing yet.
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.commandTimeoutMs);
    expect(s.reasons).toEqual([]);
    // The next one too: the three are replaced at once (they were ready: no node-redis loop to wait out).
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.probeIntervalMs + REDIS_TIMING.commandTimeoutMs + 100);
    expect(s.reasons).toEqual(["timeout"]);
    expect(s.all.map((c) => [c.destroys, c.connects])).toEqual([
      [1, 2],
      [1, 2],
      [1, 2],
    ]);
  });

  it("passes calls that answer in time, and values that aren't calls, through unchanged", async () => {
    const s = await started();
    expect(await s.conns.command.get("k")).toBe("value");
    expect(s.conns.command.isReady).toBe(true);
    s.command.get = async () => {
      throw new Error("WRONGTYPE Operation against a key holding the wrong kind of value");
    };
    await expect(s.conns.command.get("k")).rejects.toThrow("WRONGTYPE");
    expect(s.reasons).toEqual([]);
  });

  it("doesn't count a stall of the process between a command's call and its write", async () => {
    vi.useRealTimers(); // a real stall: the event loop held by a busy loop
    const s = setup({ ...REDIS_TIMING, commandTimeoutMs: 100, probeIntervalMs: 60_000 });
    await s.conns.start();
    // As node-redis: the command is written in an immediate its call schedules, and answered 5 ms later.
    s.command.get = () => new Promise((resolve) => setImmediate(() => setTimeout(() => resolve("value"), 5)));
    const reply = s.conns.command.get("k");
    const end = Date.now() + 300;
    while (Date.now() < end); // stalled for 3 deadlines before node-redis gets to write the command
    expect(await reply).toBe("value");
    expect(s.reasons).toEqual([]);
    await s.conns.close();
  });

  it("doesn't count a reply that arrived during a stall of the process and waits in the socket", async () => {
    vi.useRealTimers(); // a real stall, and a real reply from outside the event loop: a file system call, run in another thread
    const s = setup({ ...REDIS_TIMING, commandTimeoutMs: 100, probeIntervalMs: 60_000 });
    await s.conns.start();
    // As node-redis: written in an immediate its call schedules; the reply comes back as I/O.
    s.command.get = () => new Promise((resolve) => setImmediate(() => stat(".", () => resolve("value"))));
    const reply = s.conns.command.get("k");
    // Stalled right after the write (an immediate after the deadline's): the reply arrives meanwhile, the deadline
    // passes, and the timer runs before the poll phase reads the reply.
    setImmediate(() => {
      const end = Date.now() + 300;
      while (Date.now() < end);
    });
    expect(await reply).toBe("value");
    expect(s.reasons).toEqual([]);
    await s.conns.close();
  });

  it("gives each step of the probe its own deadline", async () => {
    const s = await started();
    const deliver = s.pub.publish;
    // Each step answers within the deadline, the three together don't.
    s.command.set = () => new Promise((resolve) => setTimeout(() => resolve("OK"), 700));
    s.pub.publish = (channel, message) => new Promise((resolve) => setTimeout(() => resolve(deliver(channel, message)), 700));
    await vi.advanceTimersByTimeAsync(10_000);
    expect(s.reasons).toEqual([]);
    expect(s.conns.isUp()).toBe(true);
  });

  it("replaces the three connections on a write a replica refused, once per set of connections", async () => {
    const s = await started();
    s.command.get = readOnly;
    const calls = [s.conns.command.get("a"), s.conns.command.get("b")].map((p) => p.catch((err: unknown) => err));
    expect(isReadOnly(await calls[0])).toBe(true);
    expect(isReadOnly(await calls[1])).toBe(true);
    await vi.advanceTimersByTimeAsync(0);
    expect(s.reasons).toEqual(["readonly"]);
    expect(s.all.map((c) => c.destroys)).toEqual([1, 1, 1]);
  });

  const waitsOf = (s: ReturnType<typeof setup>) =>
    s.warnings.filter(([, msg]) => msg === "replacing the redis connections").map(([fields]) => fields.wait_ms);

  it("waits longer between replacements while they keep happening, keeps connections that recovered meanwhile, and starts over after a calm minute", async () => {
    const s = await started();
    const deliver = s.pub.publish;
    s.pub.publish = async () => 0; // every probe's message reaches no subscriber of this pod
    await vi.advanceTimersByTimeAsync(70_000);
    // At once, then 1 s doubling up to 30 s: 8 replacements in 70 s, not one a second.
    expect(waitsOf(s)).toEqual([0, 1000, 2000, 4000, 8000, 16_000, 30_000, 30_000]);
    expect(s.reasons).toHaveLength(7); // the 8th is still waiting
    // Not ready while one waits; the sweep may go on, the command connection is fine.
    expect(s.conns.isUp()).toBe(false);
    expect(s.conns.commandUp()).toBe(true);
    // Fine again before the 8th's turn: it checks once more and keeps the connections.
    s.pub.publish = deliver;
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.retryMaxMs + REDIS_TIMING.calmMs + 2000);
    expect(s.reasons).toHaveLength(7);
    expect(s.infos).toEqual(["redis answers again: keeping the connections"]);
    expect(s.conns.isUp()).toBe(true);
    // A calm minute after the last replacement: the next one is at once again.
    s.pub.publish = async () => 0;
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.probeIntervalMs + 10);
    expect(waitsOf(s).at(-1)).toBe(0);
    expect(s.reasons).toHaveLength(8);
  });

  it("retries a refused write every 5 s at most, and stops the sweep meanwhile", async () => {
    const s = await started();
    s.command.set = readOnly; // every probe's write refused: the address still leads to a replica
    await vi.advanceTimersByTimeAsync(30_000);
    expect(waitsOf(s).slice(0, 6)).toEqual([0, 1000, 2000, 4000, 5000, 5000]);
    expect(Math.max(...waitsOf(s).map(Number))).toBe(REDIS_TIMING.readonlyRetryMaxMs);
    expect(s.conns.isUp()).toBe(false);
    expect(s.conns.commandUp()).toBe(false);
  });

  it("replaces the connections when the publisher's message reaches no subscriber of this pod", async () => {
    const s = await started();
    s.pub.publish = async () => 0; // the subscriber is on another server
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.probeIntervalMs + 10);
    expect(s.reasons).toEqual(["split"]);
  });

  it("replaces the connections when the subscriber stops getting messages", async () => {
    const s = await started();
    s.pub.publish = async () => 1; // taken, never delivered: the subscriber's connection hangs
    await vi.advanceTimersByTimeAsync(2 * (REDIS_TIMING.probeIntervalMs + REDIS_TIMING.commandTimeoutMs) + 100);
    expect(s.reasons).toEqual(["timeout"]);
  });

  it("replaces a connection that hangs in its handshake, and leaves node-redis's own reconnects alone", async () => {
    const s = await started();
    // A reconnect node-redis runs by itself (Redis refusing): not ready, no TCP connection. Left alone.
    s.sub.isReady = false;
    s.sub.emit("reconnecting");
    await vi.advanceTimersByTimeAsync(10_000);
    expect(s.reasons).toEqual([]);
    // Its TCP connection comes up, and the handshake never ends.
    s.sub.emit("connect");
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.handshakeTimeoutMs + REDIS_TIMING.probeIntervalMs);
    expect(s.reasons).toEqual(["timeout"]);
    // The two that were ready are opened again at once; the one inside node-redis's connect loop stays closed
    // until that loop has stopped, and is closed once more before it's opened again.
    expect([s.command.connects, s.pub.connects]).toEqual([2, 2]);
    expect(s.sub.isReady).toBe(false);
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.settleMs + 200);
    expect(s.sub.destroys).toBe(2);
    expect(s.sub.isReady).toBe(true); // reconnected
    expect(s.conns.isUp()).toBe(true);
  });

  it("subscribes the probe's channel again on new connections when the first try gets no answer", async () => {
    const s = setup();
    // The subscriber hangs right after its first handshake.
    s.sub.confirms = () => (s.sub.connects === 1 ? never() : Promise.resolve());
    const done = s.conns.start();
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.commandTimeoutMs + 200);
    await done;
    expect(s.reasons).toEqual(["timeout"]);
    expect(s.sub.connects).toBe(2);
    expect([...s.sub.subscriptions.keys()]).toEqual(["rb:probe:p"]);
  });

  /** The adapter's subscriptions, made as it makes them: their promises dropped. Says when subscribed() resolves. */
  function adapterSubscribes(s: Awaited<ReturnType<typeof started>>) {
    void s.conns.sub.pSubscribe("socket.io#/#*", () => {}, true);
    void s.conns.sub.subscribe(["request", "response"], () => {}, true);
    const state = { subscribed: false };
    void s.conns.subscribed().then(() => (state.subscribed = true));
    return state;
  }
  const all = ["rb:probe:p", "request", "response", "socket.io#/#*"];

  it("makes the adapter's subscriptions again when the connection drops before Redis confirms them", async () => {
    const s = await started();
    s.sub.confirms = async () => {
      throw new Error("Socket closed unexpectedly");
    };
    const state = adapterSubscribes(s);
    await vi.advanceTimersByTimeAsync(10);
    expect(s.errors.map(String)).toEqual(Array(2).fill("Error: Socket closed unexpectedly")); // reported, not unhandled
    // One of the two confirmed isn't enough.
    s.sub.confirms = async (name) => {
      if (name === "request") throw new Error("Socket closed unexpectedly");
    };
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.retryMinMs);
    expect(state.subscribed).toBe(false);
    s.sub.confirms = async () => {};
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.retryMinMs);
    expect(state.subscribed).toBe(true);
    expect([...s.sub.subscriptions.keys()].sort()).toEqual(all);
    expect(s.reasons).toEqual([]); // node-redis reconnects a connection that drops
  });

  it("makes the adapter's subscriptions again on new connections, replaced once, when Redis doesn't answer them", async () => {
    const s = await started();
    s.sub.confirms = () => (s.sub.connects === 1 ? never() : Promise.resolve());
    const state = adapterSubscribes(s);
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.commandTimeoutMs - 10);
    expect(state.subscribed).toBe(false);
    await vi.advanceTimersByTimeAsync(300);
    expect(state.subscribed).toBe(true);
    expect(s.reasons).toEqual(["timeout"]);
    expect([...s.sub.subscriptions.keys()].sort()).toEqual(all);
  });

  it("stops making the adapter's subscriptions when closed, and says it isn't subscribed", async () => {
    const s = await started();
    s.sub.confirms = async () => {
      throw new Error("Socket closed unexpectedly");
    };
    void s.conns.sub.pSubscribe("socket.io#/#*", () => {}, true);
    const result = s.conns.subscribed().catch((err: unknown) => err);
    await vi.advanceTimersByTimeAsync(10);
    await s.conns.close();
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.retryMinMs + 100);
    expect(String(await result)).toContain("closed before redis was ready");
  });

  it("isn't subscribed when Redis confirms only once it's closing", async () => {
    const s = await started();
    let confirm = () => {};
    s.sub.confirms = () => new Promise<void>((resolve) => (confirm = resolve));
    void s.conns.sub.pSubscribe("socket.io#/#*", () => {}, true);
    const result = s.conns.subscribed().catch((err: unknown) => err);
    s.sub.close = async () => confirm(); // a graceful close waits for the answers on their way
    await s.conns.close();
    await vi.advanceTimersByTimeAsync(0);
    expect(String(await result)).toContain("closed before redis was ready");
  });

  it("reports an unsubscribe that fails, and not once closed", async () => {
    const s = await started();
    s.sub.confirms = async () => {
      throw new Error("Socket closed unexpectedly");
    };
    void s.conns.sub.unsubscribe("request");
    void s.conns.sub.pUnsubscribe("socket.io#/#*");
    await vi.advanceTimersByTimeAsync(0);
    expect(s.errors).toHaveLength(2);
    let drop = (_: Error) => {};
    s.sub.confirms = () => new Promise<void>((_, reject) => (drop = reject));
    void s.conns.sub.unsubscribe("request");
    await s.conns.close();
    drop(new Error("Disconnects client"));
    await vi.advanceTimersByTimeAsync(0);
    expect(s.errors).toHaveLength(2); // the shutdown's own
  });

  it("warns once when Redis may evict keys, and when it can't tell", async () => {
    const s = setup();
    s.command.configGet = async () => ({ "maxmemory-policy": "allkeys-lru" });
    const done = s.conns.start();
    await vi.advanceTimersByTimeAsync(50);
    await done;
    expect(s.warnings).toEqual([[{ maxmemory_policy: "allkeys-lru" }, expect.stringContaining("must be noeviction")]]);
    s.command.emit("ready"); // a reconnect: the same finding isn't logged again
    await vi.advanceTimersByTimeAsync(0);
    expect(s.warnings).toHaveLength(1);
    s.command.configGet = async () => {
      throw new Error("ERR unknown command 'CONFIG'");
    };
    s.command.emit("ready");
    await vi.advanceTimersByTimeAsync(0);
    expect(s.warnings[1]?.[1]).toContain("couldn't read redis's maxmemory-policy");
    s.command.configGet = async () => ({ "maxmemory-policy": "noeviction" });
    s.command.emit("ready");
    await vi.advanceTimersByTimeAsync(0);
    expect(s.warnings).toHaveLength(2);
  });

  it("closes a connection that hangs at shutdown by dropping it", async () => {
    const s = await started();
    s.sub.close = never;
    const closed = s.conns.close();
    await vi.advanceTimersByTimeAsync(REDIS_TIMING.closeTimeoutMs);
    await closed;
    expect(s.sub.destroys).toBe(1);
    expect(s.sub.isOpen).toBe(false);
  });

  it("stops waiting for Redis when closed before it was ready", async () => {
    const s = setup();
    for (const c of s.all) c.handshakes = false;
    const done = s.conns.start().catch((err: unknown) => err);
    await vi.advanceTimersByTimeAsync(100);
    await s.conns.close();
    await vi.advanceTimersByTimeAsync(100);
    expect(String(await done)).toContain("closed before redis was ready");
  });
});
