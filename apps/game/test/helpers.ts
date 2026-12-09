// Test helpers: game servers as in-process "pods" against one Redis, and Socket.IO clients.
import { io as connect, type Socket } from "socket.io-client";
import { describe } from "vitest";
import { createGameServer, type GameServer } from "../src/app.js";
import { loadConfig, type Config } from "../src/config.js";
import { createLogger } from "../src/log.js";
import type { ValidatorClient } from "../src/validator.js";

export const REDIS_URL = process.env.TEST_REDIS_URL ?? "";

const set = (v: string | undefined) => !!v && !["0", "false", "no"].includes(v.trim().toLowerCase());

/**
 * How to declare the Redis tests: describe when TEST_REDIS_URL is set. Without it, a run that needs them fails
 * here instead of skipping them: CI (GitHub Actions sets CI) or make game-integration (RAREBIT_REQUIRE_INTEGRATION=1),
 * so a renamed variable or target can't pass with no test run (ADR 0133). A local run without Docker skips them,
 * and says so.
 */
export function redisSuite() {
  if (REDIS_URL) return describe;
  if (set(process.env.CI) || set(process.env.RAREBIT_REQUIRE_INTEGRATION)) {
    throw new Error(
      "TEST_REDIS_URL isn't set, and this run needs the Redis tests (CI or RAREBIT_REQUIRE_INTEGRATION): run make game-integration",
    );
  }
  console.warn("\n*** SKIPPED: the game's Redis tests. TEST_REDIS_URL isn't set; make game-integration runs them (Docker). ***\n");
  return describe.skip;
}

export function testConfig(over: Record<string, string> = {}): Config {
  return loadConfig({
    REDIS_URL,
    VALIDATOR_URL: "http://127.0.0.1:1", // unused: the tests pass a fake validator
    ALLOWED_ORIGINS: "*",
    TRUSTED_PROXY_HOPS: "0", // the tests connect directly
    ROUND_SECONDS: "3",
    VOTE_SECONDS: "2",
    RESULTS_SECONDS: "1",
    MAX_ROUNDS: "2",
    QUICKPLAY_MIN_PLAYERS: "3",
    QUICKPLAY_COUNTDOWN_SECONDS: "1",
    DRAIN_DELAY_SECONDS: "1",
    LOG_LEVEL: "error",
    ...over,
  });
}

/** One category, one letter, and fixed verdicts. */
export const fakeValidator: ValidatorClient = {
  async categories() {
    return [{ id: "country", name: "ארץ", letters: ["א"] }];
  },
  async validate(_category, _letter, answer) {
    if (answer === "אוסטריה" || answer === "אסטריה") return { result: "valid", key: "אוסטריה" };
    if (answer === "ארגנטינה") return { result: "valid", key: "ארגנטינה" };
    if (answer === "אטלנטיס") return { result: "unknown", key: "אטלנטיס" };
    return { result: "invalid", key: answer };
  },
  async suggest(_category, _letter, answer) {
    // שרמוטה is blocked by the filter: a suggestion for it would mean the game didn't skip it.
    if (answer === "אוסטרליה" || answer === "אוסטרייה" || answer === "שרמוטה") return "אוסטריה";
    return null;
  },
  /** The bots' words (ADR 0127): the two valid ones. */
  async words(_category, _letter, count) {
    return ["אוסטריה", "ארגנטינה"].slice(0, count);
  },
};

export interface Pod {
  server: GameServer;
  port: number;
  name: string;
}

export async function startPod(name: string, config = testConfig(), rng?: () => number): Promise<Pod> {
  const server = createGameServer(config, createLogger("error", "test"), { validator: fakeValidator, podId: name, rng });
  const port = await server.start(0);
  return { server, port, name };
}

/** A connected client; `auth` is its handshake's (the canary's says { synthetic: true }, ADR 0140). */
export async function client(pod: Pod, auth?: Record<string, unknown>): Promise<Socket> {
  const socket = connect(`http://127.0.0.1:${pod.port}`, { transports: ["websocket"], reconnection: false, forceNew: true, ...(auth ? { auth } : {}) });
  await new Promise<void>((resolve, reject) => {
    socket.once("connect", () => resolve());
    socket.once("connect_error", (err) => {
      socket.disconnect();
      reject(err);
    });
  });
  return socket;
}

/** An acknowledgement: { ok: true, ...fields } or { ok: false, error }. */
export type Reply = { ok: boolean; error?: string; [key: string]: any };

export async function call(socket: Socket, event: string, payload: object = {}): Promise<Reply> {
  return (await socket.timeout(5000).emitWithAck(event, payload)) as Reply;
}

/** The next `event` on `socket` that matches `when`. */
export function next(socket: Socket, event: string, when: (p: any) => boolean = () => true, timeoutMs = 12_000): Promise<any> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      socket.off(event, listener);
      reject(new Error(`no ${event} within ${timeoutMs} ms`));
    }, timeoutMs);
    const listener = (payload: unknown) => {
      if (!when(payload)) return;
      clearTimeout(timer);
      socket.off(event, listener);
      resolve(payload);
    };
    socket.on(event, listener);
  });
}
