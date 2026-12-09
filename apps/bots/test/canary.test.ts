// The canary (ADR 0140): its metrics, its endpoints and its loop, with the game played by a stand-in. The real game
// server is in bots.integration.test.ts.
import type { AddressInfo } from "node:net";
import { describe, expect, it } from "vitest";
import { CanaryMetrics, canaryServer, runCanary } from "../src/canary.js";
import { ConfigError, loadConfig } from "../src/config.js";
import type { GameDeps, GameReport, GameSpec } from "../src/game.js";
import { silent } from "../src/log.js";
import { seededRng } from "../src/rng.js";
import { Stats } from "../src/stats.js";
import { scripted } from "../src/strategy.js";

const report = (over: Partial<GameReport> = {}): GameReport => ({
  ok: true,
  aborted: false,
  mode: "private",
  room: "ABCDE",
  players: 3,
  rounds: 10,
  duration_ms: 250_000,
  winners: ["p1"],
  failure: null,
  checks: { ended: true, winners_agree: true, scores: "ok" },
  reconnects: 0,
  reconnects_by_bot: [0, 0, 0],
  resumes: 0,
  unexpected_errors: [],
  ...over,
});

/** The value of one sample line, by its name and labels as written. */
const sample = (text: string, series: string) => {
  const line = text.split("\n").find((l) => l.startsWith(series + " "));
  return line === undefined ? undefined : Number(line.slice(series.length + 1));
};

describe("canary metrics", () => {
  it("start with no games, and the canary's start as its last success and last game", () => {
    const text = new CanaryMetrics(1000).text();
    expect(sample(text, 'canary_games_total{result="ok"}')).toBe(0);
    expect(sample(text, 'canary_games_total{result="failed"}')).toBe(0);
    expect(sample(text, "canary_consecutive_failures")).toBe(0);
    expect(sample(text, "canary_last_success_timestamp_seconds")).toBe(1000);
    expect(sample(text, "canary_last_game_timestamp_seconds")).toBe(1000);
    expect(sample(text, "canary_game_duration_seconds_count")).toBe(0);
    expect(sample(text, 'canary_round_duration_seconds_bucket{le="+Inf"}')).toBe(0);
    // Every series has its HELP and TYPE, and the text ends with a newline (the exposition format).
    for (const name of ["canary_games_total", "canary_consecutive_failures", "canary_last_success_timestamp_seconds", "canary_last_game_timestamp_seconds"]) {
      expect(text).toContain(`# HELP ${name} `);
      expect(text).toMatch(new RegExp(`# TYPE ${name} (counter|gauge)`));
    }
    expect(text).toContain("# TYPE canary_game_duration_seconds histogram");
    expect(text.endsWith("\n")).toBe(true);
  });

  it("count failures in a row until a game finishes correctly, which resets them and is the last success", () => {
    const m = new CanaryMetrics(1000);
    m.record(report({ ok: false, failure: "stalled" }), 1300);
    m.record(report({ ok: false, failure: "stalled" }), 1600);
    let text = m.text();
    expect(sample(text, 'canary_games_total{result="failed"}')).toBe(2);
    expect(sample(text, "canary_consecutive_failures")).toBe(2);
    expect(sample(text, "canary_last_success_timestamp_seconds")).toBe(1000);
    expect(sample(text, "canary_last_game_timestamp_seconds")).toBe(1600);
    expect(sample(text, "canary_game_duration_seconds_count")).toBe(0); // failed games aren't timed

    m.record(report(), 1900);
    text = m.text();
    expect(sample(text, 'canary_games_total{result="ok"}')).toBe(1);
    expect(sample(text, "canary_consecutive_failures")).toBe(0);
    expect(sample(text, "canary_last_success_timestamp_seconds")).toBe(1900);
  });

  it("time a game and its rounds in their buckets", () => {
    const m = new CanaryMetrics(0);
    m.record(report({ duration_ms: 250_000, rounds: 10 }), 300);
    const text = m.text();
    expect(sample(text, 'canary_game_duration_seconds_bucket{le="240"}')).toBe(0);
    expect(sample(text, 'canary_game_duration_seconds_bucket{le="300"}')).toBe(1);
    expect(sample(text, 'canary_game_duration_seconds_bucket{le="+Inf"}')).toBe(1);
    expect(sample(text, "canary_game_duration_seconds_sum")).toBe(250);
    expect(sample(text, 'canary_round_duration_seconds_bucket{le="20"}')).toBe(0);
    expect(sample(text, 'canary_round_duration_seconds_bucket{le="25"}')).toBe(1);
    expect(sample(text, "canary_round_duration_seconds_sum")).toBe(25);
  });

  it("don't count a game a stop cut short: it has no verdict", () => {
    const m = new CanaryMetrics(1000);
    m.record(report({ ok: false, aborted: true, failure: "aborted" }), 1200);
    expect(m.text()).toBe(new CanaryMetrics(1000).text());
  });
});

describe("canary endpoints", () => {
  async function serve(draining: () => boolean) {
    const m = new CanaryMetrics(1000);
    const server = canaryServer(m, { version: "abc1234", draining });
    await new Promise<void>((r) => server.listen(0, "127.0.0.1", () => r()));
    const base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
    return { server, get: (path: string, init?: RequestInit) => fetch(base + path, init) };
  }

  it("answer /healthz, /readyz, /metrics and /version, and nothing else", async () => {
    const { server, get } = await serve(() => false);
    try {
      expect((await get("/healthz")).status).toBe(200);
      expect(await (await get("/readyz")).json()).toEqual({ status: "ready" });
      const metrics = await get("/metrics");
      expect(metrics.headers.get("content-type")).toContain("text/plain; version=0.0.4");
      expect(await metrics.text()).toContain('canary_games_total{result="ok"} 0');
      expect(await (await get("/version")).json()).toMatchObject({ version: "abc1234" });
      expect((await get("/nope")).status).toBe(404);
      expect((await get("/healthz", { method: "POST" })).status).toBe(405);
    } finally {
      server.close();
    }
  });

  it("turn /readyz to 503 once stopping, and keep serving /metrics", async () => {
    const { server, get } = await serve(() => true);
    try {
      expect((await get("/readyz")).status).toBe(503);
      expect((await get("/healthz")).status).toBe(200);
      expect((await get("/metrics")).status).toBe(200);
    } finally {
      server.close();
    }
  });
});

describe("the canary's loop", () => {
  const deps: GameDeps = {
    urls: ["http://game:8080"],
    socketPath: "/socket.io",
    origin: "https://example.com",
    words: new Map(),
    strategy: scripted(),
    log: silent,
    stats: new Stats(),
    rng: seededRng(1),
    ackTimeoutMs: 5000,
    reconnectGiveUpMs: 30_000,
  };
  const config = { players: 3, timeoutS: 900, stallGraceS: 30, intervalS: 0 };

  it("plays marked private games one after another, each with its own stats, and counts what it saw", async () => {
    const stop = new AbortController();
    const seen: Array<{ d: GameDeps; spec: GameSpec }> = [];
    const outcomes: Array<() => GameReport> = [
      () => report(),
      () => report({ ok: false, failure: "no end" }),
      () => {
        throw new Error("boom");
      },
      () => {
        stop.abort();
        return report({ ok: false, aborted: true, failure: "aborted" });
      },
    ];
    const metrics = new CanaryMetrics(0);
    let t = 100;
    await runCanary(config, deps, stop.signal, metrics, silent, {
      now: () => (t += 1000),
      play: async (d, spec) => {
        seen.push({ d, spec });
        return outcomes[seen.length - 1]!();
      },
    });

    expect(seen).toHaveLength(4);
    for (const { d, spec } of seen) {
      expect(d.synthetic).toBe(true);
      expect(spec).toMatchObject({ mode: "private", players: 3, timeoutMs: 900_000, stallGraceMs: 30_000, signal: stop.signal });
      expect(d.stats).not.toBe(deps.stats);
    }
    expect(new Set(seen.map((s) => s.d.stats)).size).toBe(4);
    const text = metrics.text();
    expect(sample(text, 'canary_games_total{result="ok"}')).toBe(1);
    // A game that throws is a failure: a canary that stopped counting would look healthy.
    expect(sample(text, 'canary_games_total{result="failed"}')).toBe(2);
    expect(sample(text, "canary_consecutive_failures")).toBe(2);
    expect(sample(text, "canary_last_success_timestamp_seconds")).toBe(1.1);
  });

  it("starts no game once stopped", async () => {
    const stop = new AbortController();
    stop.abort();
    let played = 0;
    await runCanary(config, deps, stop.signal, new CanaryMetrics(0), silent, {
      play: async () => {
        played++;
        return report();
      },
    });
    expect(played).toBe(0);
  });

  it("waits the interval between games, and a stop cuts the wait short", async () => {
    const stop = new AbortController();
    const started = Date.now();
    let played = 0;
    await runCanary({ ...config, intervalS: 3600 }, deps, stop.signal, new CanaryMetrics(0), silent, {
      play: async () => {
        played++;
        setTimeout(() => stop.abort(), 50);
        return report();
      },
    });
    expect(played).toBe(1);
    expect(Date.now() - started).toBeLessThan(2000);
  });
});

describe("canary options", () => {
  it("default to a game a minute apart, served on port 8080", () => {
    const c = loadConfig(["canary", "--url", "http://game:8080"], {});
    expect(c).toMatchObject({ mode: "canary", intervalS: 60, port: 8080 });
  });

  it("are read from the environment, as the chart sets them", () => {
    const c = loadConfig(["canary"], { BOTS_URL: "http://game:8080", BOTS_INTERVAL: "120", BOTS_PORT: "9090", BOTS_ORIGIN: "https://example.com" });
    expect(c).toMatchObject({ intervalS: 120, port: 9090, origin: "https://example.com" });
  });

  it.each([
    [["--interval", "4"], "--interval"],
    [["--interval", "3601"], "--interval"],
    [["--port", "0"], "--port"],
    [["--game-mode", "quickplay"], "--game-mode quickplay"],
  ])("refuse %j", (args, message) => {
    expect(() => loadConfig(["canary", "--url", "http://game:8080", ...args], {})).toThrow(ConfigError);
    expect(() => loadConfig(["canary", "--url", "http://game:8080", ...args], {})).toThrow(message);
  });
});
