// The game's three Redis connections (commands, and the Socket.IO adapter's subscriber and publisher), and what
// keeps them on a Redis that answers and takes writes (ADR 0163). node-redis reconnects a connection that breaks,
// but not one that stays open and goes wrong:
// - after a failover, a connection to the old primary stays open once it's a replica: Redis refuses its writes
//   (READONLY ...), serves its reads from that replica, and takes its publishes for that server's subscribers only;
// - a connection that hangs (packets dropped on the way, or a frozen Redis) keeps every command written to it
//   waiting for good: node-redis's command timeout stops at the moment a command is written, and its ping timer
//   at the first ping that doesn't come back (both measured, ADR 0163).
// So each command gets a deadline, a probe checks the three connections every second, and a refused write or a
// failed probe replaces all three at once: the same client objects, closed and opened again, so the store, the
// rate limits and the adapter (its rooms, its subscriptions) keep the ones they hold.
import type { Logger } from "./log.js";
import type { Redis } from "./store.js";

/** node-redis's own limits for the game's connections (app.ts): a TCP connection, and the wait between its retries. */
export const REDIS_CONNECT_TIMEOUT_MS = 2000;
export const REDIS_RECONNECT_MAX_MS = 2000;
/** node-redis's wait before its reconnect number `retries` (from 0): 200 ms more each time, up to REDIS_RECONNECT_MAX_MS. */
export const redisReconnectDelay = (retries: number) => Math.min(200 * (retries + 1), REDIS_RECONNECT_MAX_MS);

export interface RedisTiming {
  /** A command still unanswered after this fails with RedisTimeoutError (its reply, if one comes, is dropped). */
  commandTimeoutMs: number;
  /** The probe's period: a write on the command connection, and a message from the publisher to the subscriber. */
  probeIntervalMs: number;
  /** Probes in a row that time out before the connections are replaced (one slow moment isn't a hung connection). */
  probeTimeoutsToReplace: number;
  /** A connection whose TCP connection is up but that isn't ready this long after (its handshake hangs) is replaced. */
  handshakeTimeoutMs: number;
  /** Replacing the connections again within calmMs of the last time waits retryMinMs, doubling up to retryMaxMs... */
  retryMinMs: number;
  retryMaxMs: number;
  /** ...or up to this, after a refused write: a replica answers at once, and the address may move to the new primary any moment. */
  readonlyRetryMaxMs: number;
  calmMs: number;
  /**
   * How long a connection node-redis was still connecting is left closed before it's opened again: longer than its
   * TCP connection timeout and its wait between retries, so that connect loop has seen it closed and stopped.
   */
  settleMs: number;
  /** How long a connection may take to close gracefully at shutdown before it's dropped. */
  closeTimeoutMs: number;
}

/** The values and their reasons: ADR 0163. */
export const REDIS_TIMING: RedisTiming = {
  commandTimeoutMs: 1000,
  probeIntervalMs: 1000,
  probeTimeoutsToReplace: 2,
  handshakeTimeoutMs: 3000,
  retryMinMs: 1000,
  retryMaxMs: 30_000,
  readonlyRetryMaxMs: 5000,
  calmMs: 60_000,
  settleMs: Math.max(REDIS_CONNECT_TIMEOUT_MS, REDIS_RECONNECT_MAX_MS) + 500,
  closeTimeoutMs: 1000,
};

/** Why the connections were replaced: the label of game_redis_reconnects_total. */
export type ReconnectReason = "readonly" | "split" | "timeout";

/** A Redis command or probe step that didn't answer in time. */
export class RedisTimeoutError extends Error {
  constructor(ms: number) {
    super(`redis didn't answer within ${ms} ms`);
    this.name = "RedisTimeoutError";
  }
}

/** The publisher's message reached no subscriber of this pod: the two connections are on different servers. */
class SplitError extends Error {}

/** A write refused by a read-only replica, by itself or from inside a script. */
export function isReadOnly(err: unknown): boolean {
  return err instanceof Error && err.message.startsWith("READONLY");
}

export interface RedisDeps {
  podId: string;
  log: Logger;
  /** Each time the connections are replaced. */
  onReconnect: (reason: ReconnectReason) => void;
  /** Errors nobody else reports (a probe that failed for another reason, a reconnect that failed). */
  onError: (err: unknown) => void;
}

export interface RedisConnections {
  /** The command connection, guarded: each call fails after commandTimeoutMs, and a READONLY reply replaces the connections. */
  command: Redis;
  /** The adapter's connections: their failures show in the probe. The adapter's subscriptions on `sub`: see subscribed(). */
  sub: Redis;
  pub: Redis;
  /** Connects the three (retrying until Redis answers) and starts the probe. Resolves once all three are ready. */
  start(): Promise<void>;
  /**
   * Resolves once Redis has confirmed every subscription made on `sub` so far: call it after creating the adapter, and
   * call the pod ready only then. Before that, another pod's broadcast doesn't reach this one.
   */
  subscribed(): Promise<void>;
  /** All three connections ready, and none about to be replaced. */
  isUp(): boolean;
  /** The command connection ready, and not about to be replaced for a refused write or a timeout (what the sweep needs). */
  commandUp(): boolean;
  /** Stops the probe and closes the three: gracefully, or dropped after closeTimeoutMs. */
  close(): Promise<void>;
}

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

/**
 * `p`, or RedisTimeoutError once `ms` pass first. A late outcome of `p` is dropped, never unhandled. Only time in
 * which Redis could have answered counts, so a stall of the process itself (a garbage collection, a busy moment)
 * doesn't fail a command Redis answers in time:
 * - node-redis writes a command in an immediate it schedules when the command is called. The deadline starts in an
 *   immediate scheduled after the call, so after that write: a stall between the call and the write doesn't count.
 * - Timers run before I/O, so after a stall the timer can run before a reply already waiting in the socket is read.
 *   The timeout looks once more after I/O (setImmediate) before it counts.
 * Call it right after the call that issued the command, with nothing awaited in between.
 */
function within<T>(ms: number, p: Promise<T>, onTimeout?: () => void): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    let timer: NodeJS.Timeout | undefined;
    const written = setImmediate(() => {
      timer = setTimeout(() => {
        setImmediate(() => {
          if (settled) return;
          settled = true;
          reject(new RedisTimeoutError(ms));
          onTimeout?.();
        });
      }, ms);
    });
    const done = () => {
      settled = true;
      clearImmediate(written);
      clearTimeout(timer);
    };
    p.then(
      (value) => {
        if (settled) return;
        done();
        resolve(value);
      },
      (err: unknown) => {
        if (settled) return;
        done();
        reject(err);
      },
    );
  });
}

type Verdict = "ok" | "skip" | "handshake" | ReconnectReason;

export function superviseRedis(raw: { command: Redis; sub: Redis; pub: Redis }, deps: RedisDeps, timing: RedisTiming = REDIS_TIMING): RedisConnections {
  const clients = [raw.command, raw.sub, raw.pub];
  const channel = `rb:probe:${deps.podId}`;
  let started = false;
  let closed = false;
  let listening = false; // the subscriber holds the probe's channel (from the end of start())
  // Bumped each time the connections are replaced: a failure seen on an earlier set doesn't replace the new one.
  let generation = 0;
  let probeTimer: NodeJS.Timeout | undefined;
  let pending: { reason: ReconnectReason; timer: NodeJS.Timeout } | undefined; // a replacement waiting its turn
  let replacing = false; // a replacement closing and reopening the connections
  let lastReplacedAt = -Infinity;
  let wait = 0;
  let probing = false;
  let probeSeq = 0;
  let timeouts = 0; // probes in a row that timed out, on this set of connections
  let echo: { seq: string; resolve: () => void } | undefined;
  let evictionNote = "";

  /** Errors after close() are the shutdown's own (commands it failed, a reconnect it cut short): not reported. */
  const report = (err: unknown) => {
    if (!closed) deps.onError(err);
  };

  // When each connection's TCP connection came up and it isn't ready yet (its handshake is running).
  const handshakeSince = new Map<Redis, number>();
  for (const c of clients) {
    c.on("connect", () => handshakeSince.set(c, Date.now()));
    c.on("ready", () => handshakeSince.delete(c));
    c.on("reconnecting", () => handshakeSince.delete(c));
    c.on("end", () => handshakeSince.delete(c));
  }
  raw.command.on("ready", () => void checkEvictionPolicy());

  // The subscriber as the adapter uses it. The adapter drops the promise of each subscription, and node-redis keeps a
  // subscription (and makes it again at a reconnect) only once Redis has confirmed it. So one whose connection dropped
  // before that was an unhandled rejection, and lost: the pod was ready, and never heard another pod again. Here each
  // is made again until Redis confirms it.
  const own = {
    subscribe: raw.sub.subscribe.bind(raw.sub),
    pSubscribe: raw.sub.pSubscribe.bind(raw.sub),
    unsubscribe: raw.sub.unsubscribe.bind(raw.sub),
    pUnsubscribe: raw.sub.pUnsubscribe.bind(raw.sub),
  };
  const subscriptions: Promise<void>[] = [];
  const kept = (subscribe: () => Promise<void>): Promise<void> => {
    const confirmed = untilConfirmed(subscribe);
    confirmed.catch(() => {}); // rejects only once closed, and subscribed() says so
    subscriptions.push(confirmed);
    return confirmed;
  };
  Object.assign(raw.sub, {
    subscribe: (...args: Parameters<Redis["subscribe"]>) => kept(() => own.subscribe(...args)),
    pSubscribe: (...args: Parameters<Redis["pSubscribe"]>) => kept(() => own.pSubscribe(...args)),
    // Only as the pod stops (the adapter's close), and their promises are dropped too. The connection closes next.
    unsubscribe: (...args: Parameters<Redis["unsubscribe"]>) => own.unsubscribe(...args).catch(report),
    pUnsubscribe: (...args: Parameters<Redis["pUnsubscribe"]>) => own.pUnsubscribe(...args).catch(report),
  });

  /**
   * Replaces the three connections: at once the first time, then (while it keeps happening, within calmMs) after
   * retryMinMs doubling up to retryMaxMs (readonlyRetryMaxMs after a refused write), so a Redis address that still
   * leads to a replica, or a Redis that hangs, costs one reconnect per interval, never a loop. Readiness fails from
   * here until the new connections are ready; liveness doesn't, so nothing restarts.
   */
  function replace(reason: ReconnectReason, seenIn = generation): void {
    if (!started || closed || pending || replacing || seenIn !== generation) return;
    const max = reason === "readonly" ? timing.readonlyRetryMaxMs : timing.retryMaxMs;
    wait = Date.now() - lastReplacedAt > timing.calmMs ? 0 : Math.min(Math.max(wait * 2, timing.retryMinMs), max);
    deps.log.warn({ reason, wait_ms: wait }, "replacing the redis connections");
    const timer = setTimeout(() => {
      pending = undefined;
      void run(reason, wait > 0);
    }, wait);
    pending = { reason, timer };
  }

  async function run(reason: ReconnectReason, waited: boolean): Promise<void> {
    if (closed) return;
    replacing = true;
    try {
      // The connections may have come back during the wait (a hung Redis that answers again, handshakes that
      // finished): one more check, and they stay if it passes. A refused write always moves them.
      if (waited && reason !== "readonly" && (await check().catch(() => "error")) === "ok") {
        timeouts = 0;
        deps.log.info({ reason }, "redis answers again: keeping the connections");
        return;
      }
      if (closed) return;
      lastReplacedAt = Date.now();
      generation++;
      timeouts = 0;
      deps.onReconnect(reason);
      await Promise.all(clients.map((c) => reopen(c, generation)));
    } finally {
      replacing = false;
    }
  }

  /**
   * Closes one connection and opens it again, through the address again (the Service, after a failover the new
   * primary); node-redis resubscribes the adapter's channels and the probe's. A connection that wasn't ready may be
   * inside node-redis's own connect loop, which checks whether the client is open only after each wait: opened again
   * at once, that loop would carry on beside the new one, two sockets feeding one client. So it stays closed for
   * settleMs, longer than any of that loop's waits, and is closed once more (a socket the loop got meanwhile) first.
   */
  async function reopen(c: Redis, gen: number): Promise<void> {
    const looping = !c.isReady;
    c.destroy(); // fails the commands still waiting on it at once
    if (looping) {
      await sleep(timing.settleMs);
      if (closed || gen !== generation) return;
      c.destroy();
      await sleep(100); // that socket's close reaches the old loop before a new socket exists
      if (closed || gen !== generation) return;
    }
    handshakeSince.delete(c);
    c.connect().catch(report); // retries with node-redis's backoff while Redis refuses it
  }

  // The guard on the command connection: every call that returns a promise gets the deadline and the READONLY check.
  // One wrapper per method, made at its first use.
  const guarded = new WeakMap<(...a: unknown[]) => unknown, (...a: unknown[]) => unknown>();
  const command = new Proxy(raw.command, {
    get(target, prop) {
      const value: unknown = Reflect.get(target, prop, target);
      if (typeof value !== "function") return value;
      const method = value as (...a: unknown[]) => unknown;
      let wrapper = guarded.get(method);
      if (!wrapper) {
        wrapper = (...args: unknown[]) => {
          const result: unknown = method.apply(target, args);
          if (!(result instanceof Promise)) return result;
          const seenIn = generation;
          return within(timing.commandTimeoutMs, result, () => void probe()).catch((err: unknown) => {
            if (isReadOnly(err)) replace("readonly", seenIn);
            throw err;
          });
        };
        guarded.set(method, wrapper);
      }
      return wrapper;
    },
  });

  /**
   * One check of the three connections: a write on the command connection (refused by a replica), then a message
   * from the publisher that this pod's subscriber must get back (no subscriber there: the two are on different
   * servers). Each step within commandTimeoutMs of its own (one deadline over the three would count a stall of the
   * process against all three round trips). Also finds connections stuck in their handshake. Other errors throw.
   */
  async function check(): Promise<Verdict> {
    const now = Date.now();
    if ([...handshakeSince.values()].some((since) => now - since > timing.handshakeTimeoutMs)) return "handshake";
    // A connection that isn't ready is reconnecting by itself (or Redis refuses it): node-redis's own retry.
    if (!listening || !clients.every((c) => c.isReady)) return "skip";
    const seq = String(++probeSeq);
    const echoed = new Promise<void>((resolve) => {
      echo = { seq, resolve };
    });
    try {
      const ms = timing.commandTimeoutMs;
      await within(ms, raw.command.set(`rb:ready:${deps.podId}`, "1", { expiration: { type: "PX", value: 5000 } }));
      const receivers = await within(ms, raw.pub.sendCommand(["PUBLISH", channel, seq]));
      if (Number(receivers) === 0) throw new SplitError();
      await within(ms, echoed);
      return "ok";
    } catch (err) {
      if (isReadOnly(err)) return "readonly";
      if (err instanceof SplitError) return "split";
      if (err instanceof RedisTimeoutError) return "timeout";
      throw err;
    } finally {
      echo = undefined;
    }
  }

  async function probe(): Promise<void> {
    if (!started || closed || probing || pending || replacing) return;
    probing = true;
    const seenIn = generation;
    try {
      const verdict = await check();
      if (seenIn !== generation || verdict === "skip") return;
      if (verdict === "ok") {
        timeouts = 0;
        return;
      }
      if (verdict === "timeout" && ++timeouts < timing.probeTimeoutsToReplace) return;
      replace(verdict === "handshake" ? "timeout" : verdict, seenIn);
    } catch (err) {
      if (seenIn === generation) report(err); // a connection that dropped meanwhile: node-redis reconnects it
    } finally {
      probing = false;
    }
  }

  function loop(): void {
    probeTimer = setTimeout(async () => {
      await probe();
      if (!closed) loop();
    }, timing.probeIntervalMs);
  }

  /**
   * An evicted room key ends its game (ADR 0019), so Redis must refuse writes when full instead: maxmemory-policy
   * noeviction. Checked at each connection, a warning and not a failure: a managed Redis may refuse CONFIG GET.
   */
  async function checkEvictionPolicy(): Promise<void> {
    let note: string;
    let fields: Record<string, unknown>;
    try {
      const reply = await within(timing.commandTimeoutMs, raw.command.configGet("maxmemory-policy"));
      const policy = String(reply["maxmemory-policy"] ?? "");
      if (policy === "noeviction") {
        evictionNote = "";
        return;
      }
      note = "redis may evict keys when full, ending games: its maxmemory-policy must be noeviction";
      fields = { maxmemory_policy: policy };
    } catch (err) {
      if (closed) return;
      note = "couldn't read redis's maxmemory-policy (CONFIG GET may be disabled): it must be noeviction";
      fields = { err: String(err) };
    }
    if (note === evictionNote) return; // said once, not at every reconnect
    evictionNote = note;
    deps.log.warn(fields, note);
  }

  const allReady = () => clients.every((c) => c.isReady);

  /**
   * Makes a subscription, again until Redis has confirmed it (on new connections if it timed out): from then on
   * node-redis makes it again by itself at each reconnect. Rejects only once closed.
   */
  async function untilConfirmed(subscribe: () => Promise<void>): Promise<void> {
    for (;;) {
      while (!closed && (!allReady() || pending || replacing)) await sleep(50);
      if (closed) throw new Error("closed before redis was ready");
      try {
        await within(timing.commandTimeoutMs, subscribe());
        if (!closed) return; // a close lets a subscription on its way finish: not a start any more
      } catch (err) {
        if (closed) continue;
        report(err);
        if (err instanceof RedisTimeoutError) replace("timeout");
        else await sleep(timing.retryMinMs);
      }
    }
  }

  return {
    command,
    sub: raw.sub,
    pub: raw.pub,

    async start() {
      started = true;
      for (const c of clients) c.connect().catch(report);
      loop(); // from the start, so a handshake that hangs now is retried too
      const onEcho = (message: string) => {
        if (echo?.seq === message) echo.resolve();
      };
      await untilConfirmed(() => own.subscribe(channel, onEcho)); // the probe's channel
      listening = true;
    },

    async subscribed() {
      await Promise.all(subscriptions);
    },

    isUp: () => started && !closed && !pending && !replacing && allReady(),

    commandUp: () => started && !closed && !replacing && raw.command.isReady && (!pending || pending.reason === "split"),

    async close() {
      closed = true;
      clearTimeout(probeTimer);
      if (pending) clearTimeout(pending.timer);
      pending = undefined;
      await Promise.allSettled(
        clients.map(async (c) => {
          if (c.isOpen) await Promise.race([c.close().catch(() => {}), sleep(timing.closeTimeoutMs)]);
          c.destroy(); // a connection that hangs never closes gracefully
        }),
      );
    },
  };
}
