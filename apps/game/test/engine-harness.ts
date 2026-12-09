// The engine with its store in memory, a fixed validator, a clock the test moves, and every event it
// emits recorded: for unit tests of the game's flow without Redis or sockets (the Redis tests in
// game.integration.test.ts cover the same flows across pods).
import { Writable } from "node:stream";
import { createEngine, GRACE_MS } from "../src/engine.js";
import { loadConfig } from "../src/config.js";
import { createLogger } from "../src/log.js";
import { createMetrics, type Metrics } from "../src/metrics.js";
import type { ValidatorClient } from "../src/validator.js";
import { memoryStore } from "./memory-store.js";

/** One category, one letter: אוסטריה and ארגנטינה are valid, אטלנטיס unknown, anything else invalid. */
const validator: ValidatorClient = {
  async categories() {
    return [{ id: "country", name: "ארץ", letters: ["א"] }];
  },
  async validate(_category, _letter, answer) {
    if (answer === "אוסטריה" || answer === "ארגנטינה") return { result: "valid", key: answer };
    if (answer === "אטלנטיס") return { result: "unknown", key: answer };
    return { result: "invalid", key: answer };
  },
  async suggest() {
    return null;
  },
  /** The bots' words (ADR 0127): the two valid ones. */
  async words(_category, _letter, count) {
    return ["אוסטריה", "ארגנטינה"].slice(0, count);
  },
};

export interface Emitted {
  room: string;
  event: string;
  payload: any;
}

/**
 * `opts.logs`: info lines the engine logs, parsed, are pushed there (by default only errors are logged,
 * to stdout).
 */
export function engineHarness(
  env: Record<string, string> = {},
  over: Partial<ValidatorClient> = {},
  opts: { logs?: Record<string, unknown>[] } = {},
) {
  let t = 1_700_000_000_000;
  const now = () => t;
  const store = memoryStore(now);
  const events: Emitted[] = [];
  const config = loadConfig({
    REDIS_URL: "redis://127.0.0.1:6379",
    VALIDATOR_URL: "http://127.0.0.1:1",
    ALLOWED_ORIGINS: "*",
    TRUSTED_PROXY_HOPS: "0",
    ROUND_SECONDS: "10",
    VOTE_SECONDS: "5",
    RESULTS_SECONDS: "5",
    MAX_ROUNDS: "2",
    LOG_LEVEL: "error",
    ...env,
  });
  const newMetrics = () =>
    createMetrics({
      roomsActive: async () => ({ private: 0, public: 0 }),
      queueLength: async () => 0,
      playersConnected: () => 0,
      draining: () => false,
    });
  const newEngine = (metrics: Metrics) =>
    createEngine({
      store,
      validator: { ...validator, ...over },
      emit: (room, event, payload) => events.push({ room, event, payload }),
      config,
      metrics,
      log: opts.logs ? createLogger("info", "test", collect(opts.logs)) : createLogger("error", "test"),
      now,
      rng: () => 0,
    });
  const metrics = newMetrics();
  const engine = newEngine(metrics);

  return {
    engine,
    store,
    config,
    metrics,
    events,
    now,
    /**
     * Another game server (a second pod): the same store, clock and emitted events, with metrics of its
     * own, as each pod has. For races between pods.
     */
    pod() {
      const own = newMetrics();
      return { engine: newEngine(own), metrics: own };
    },
    /** Moves the clock forward by `ms`. */
    tick(ms: number) {
      t += ms;
    },
    /** The events emitted to `room`, by name, in order. */
    names: (room: string) => events.filter((e) => e.room === room).map((e) => e.event),
    /** Moves the clock past the room's deadline (and the sweeper's grace) and advances it, as a sweep would. */
    async next(code: string) {
      const room = await store.getRoom(code);
      if (!room || room.deadline === null) throw new Error(`room ${code} has no deadline (phase ${room?.phase})`);
      t = Math.max(t, room.deadline + GRACE_MS);
      await engine.advance(code);
      return (await store.getRoom(code))!;
    },
    async room(code: string) {
      return (await store.getRoom(code))!;
    },
  };
}

/** A private room with a host and a guest, both connected: `conn` ids are made up. */
export async function privateRoom(h: ReturnType<typeof engineHarness>) {
  const host = await h.engine.createPrivate("דני", "conn-host");
  const guest = await h.engine.joinPrivate(host.room.code, "רותי", "conn-guest");
  return { code: host.room.code, host, guest };
}

/** A log destination that parses each JSON line into `into`. */
function collect(into: Record<string, unknown>[]): Writable {
  return new Writable({
    write(chunk, _enc, done) {
      for (const line of String(chunk).split("\n").filter(Boolean)) into.push(JSON.parse(line) as Record<string, unknown>);
      done();
    },
  });
}
