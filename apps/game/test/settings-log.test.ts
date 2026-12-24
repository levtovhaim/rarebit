// The "settings" line the server logs once at startup (main.ts): the timings and limits it runs
// with, and never a URL or anything else that can carry a credential.
import { Writable } from "node:stream";
import { describe, expect, it } from "vitest";
import { LOGGED_SETTINGS, loadConfig, loggedSettings } from "../src/config.js";
import { createLogger } from "../src/log.js";

const secrets = {
  REDIS_URL: "rediss://default:redis-s3cret@redis.internal:6379",
  VALIDATOR_URL: "http://svc:validator-s3cret@validator:8080",
  ALLOWED_ORIGINS: "https://rarebit.example",
  TRUSTED_PROXY_HOPS: "1",
};

/** One log line, written the way main.ts writes it, parsed back. */
function settingsLine(env: Record<string, string>) {
  const lines: string[] = [];
  const out = new Writable({
    write(chunk, _enc, done) {
      lines.push(...String(chunk).split("\n").filter(Boolean));
      done();
    },
  });
  const log = createLogger("info", "test", out);
  log.info(loggedSettings(loadConfig(env)), "settings");
  expect(lines).toHaveLength(1);
  return { raw: lines[0]!, line: JSON.parse(lines[0]!) as Record<string, unknown> };
}

describe("the startup settings line", () => {
  it("holds the timing and limit settings the server runs with", () => {
    const { line } = settingsLine({ ...secrets, ROUND_SECONDS: "30", MAX_ROUNDS: "5", DRAIN_DELAY_SECONDS: "3" });
    expect(line).toMatchObject({
      msg: "settings",
      level: "info",
      service: "game",
      ROUND_SECONDS: 30,
      VOTE_SECONDS: 15,
      RESULTS_SECONDS: 5,
      MAX_ROUNDS: 5,
      MAX_STRIKES: 3,
      QUICKPLAY_MIN_PLAYERS: 3,
      QUICKPLAY_COUNTDOWN_SECONDS: 15,
      MAX_CONNECTIONS_PER_IP: 20,
      TRUSTED_PROXY_HOPS: 1,
      DRAIN_DELAY_SECONDS: 3,
      SHUTDOWN_TIMEOUT_SECONDS: 10,
    });
    for (const key of LOGGED_SETTINGS) expect(typeof line[key], key).toBe("number");
  });

  it("never holds a URL, a password or the allowed origins", () => {
    const { raw, line } = settingsLine(secrets);
    for (const key of ["REDIS_URL", "VALIDATOR_URL", "ALLOWED_ORIGINS", "allowedOrigins", "SOCKET_PATH", "GIT_SHA"]) {
      expect(line, key).not.toHaveProperty(key);
    }
    for (const text of ["s3cret", "redis", "validator:", "://", "rarebit.example"]) expect(raw).not.toContain(text);
  });

  it("logs only numbers, whatever is added to the list", () => {
    const values = Object.values(loggedSettings(loadConfig(secrets)));
    expect(values).toHaveLength(LOGGED_SETTINGS.length);
    for (const v of values) expect(Number.isFinite(v)).toBe(true);
  });
});
