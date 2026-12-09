// The bots against the real game server: two game processes (apps/game/dist) on one Redis, and a
// fake validator. `make bots-integration` starts a throwaway Redis and sets TEST_REDIS_URL;
// without it a CI run fails and a local one skips (redisSuite). They cover the drills the bots exist for: a pod killed
// mid-round, a pod drained, and every pod gone (the run must fail, not hang).
import { spawn } from "node:child_process";
import { createServer, type AddressInfo } from "node:net";
import { fileURLToPath } from "node:url";
import { afterAll, afterEach, beforeAll, expect, it } from "vitest";
import type { GameDeps } from "../src/game.js";
import { playGame } from "../src/game.js";
import { silent } from "../src/log.js";
import { seededRng } from "../src/rng.js";
import { run, type Controls } from "../src/run.js";
import { Stats } from "../src/stats.js";
import { scripted, type Strategy } from "../src/strategy.js";
import { loadWords, wordsFor } from "../src/words.js";
import { ORIGIN, REDIS_URL, WORDS_DIR, redisSuite, startFakeValidator, startGamePod, stopGamePod, type GamePod } from "./harness.js";
import { loadConfig } from "../src/config.js";

const maybe = redisSuite();
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const freePort = () =>
  new Promise<number>((resolve) => {
    const s = createServer();
    s.listen(0, "127.0.0.1", () => {
      const { port } = s.address() as AddressInfo;
      s.close(() => resolve(port));
    });
  });
/** A metric's samples added up, over every label set. */
const total = (text: string, name: string) =>
  text
    .split("\n")
    .filter((l) => l.startsWith(name + " ") || l.startsWith(name + "{"))
    .reduce((n, l) => n + Number(l.split(" ").at(-1)), 0);
const words = loadWords(WORDS_DIR);
const BOTS_MAIN = fileURLToPath(new URL("../dist/main.js", import.meta.url));
// Starting a game server loads its modules; from a Windows drive under WSL that alone takes ~10 s.
const HOOK_TIMEOUT_MS = 60_000;

/** One made-up answer per round (bot 1's, so the room votes on it), real words from the others, every vote yes. */
const voting: Strategy = {
  name: "voting",
  nickname: (i) => `בוט ${i + 1}`,
  answer: (ctx) =>
    ctx.me.index === 0
      ? { text: `${ctx.letter}זזזזז`, afterMs: 100 }
      : { text: wordsFor(ctx.words, ctx.category.id, ctx.letter)[ctx.me.index] ?? `${ctx.letter}ק`, afterMs: 200 },
  vote: () => true,
};

maybe("the bots against the game server", { timeout: 180_000 }, () => {
  let validator: Awaited<ReturnType<typeof startFakeValidator>>;
  const pods: Record<"a" | "b", GamePod | null> = { a: null, b: null };
  let env: Record<string, string>;

  const pod = async (name: "a" | "b") => (pods[name] ??= await startGamePod(name, env));
  const kill = async (name: "a" | "b", signal: NodeJS.Signals = "SIGKILL") => {
    const p = pods[name];
    pods[name] = null;
    return p ? stopGamePod(p, signal) : null;
  };
  const deps = (urls: string[], over: Partial<GameDeps> = {}): GameDeps => ({
    urls,
    socketPath: "/socket.io",
    origin: ORIGIN,
    words,
    strategy: scripted(),
    log: silent,
    stats: new Stats(),
    rng: seededRng(1234),
    ackTimeoutMs: 3000,
    reconnectGiveUpMs: 20_000,
    ...over,
  });
  const spec = { mode: "private" as const, players: 3, timeoutMs: 60_000, stallGraceMs: 25_000, urlOffset: 0 };
  const controls = (): Controls => ({ stop: new AbortController().signal, abort: new AbortController().signal });
  /** Resolves once some bot has had an answer acknowledged: a round is running. */
  const roundRunning = async (stats: Stats) => {
    for (let i = 0; i < 200; i++) {
      if ((stats.summary().latency_ms["answer:submit"]?.n ?? 0) > 0) return;
      await sleep(50);
    }
    throw new Error("no round started");
  };

  beforeAll(async () => {
    validator = await startFakeValidator();
    env = {
      REDIS_URL,
      VALIDATOR_URL: validator.url,
      ALLOWED_ORIGINS: ORIGIN,
      TRUSTED_PROXY_HOPS: "0", // the bots connect to the servers directly
      ROUND_SECONDS: "3",
      VOTE_SECONDS: "2",
      RESULTS_SECONDS: "1",
      MAX_ROUNDS: "2",
      QUICKPLAY_MIN_PLAYERS: "3",
      QUICKPLAY_COUNTDOWN_SECONDS: "1",
      DRAIN_DELAY_SECONDS: "1",
      SHUTDOWN_TIMEOUT_SECONDS: "5",
      MAX_CONNECTIONS_PER_IP: "500",
      // Every bot connects from this machine (ADR 0130): the per-address limits raised past the tests' load.
      RATE_LIMIT_CONNECTIONS: "10000",
      RATE_LIMIT_JOINS: "10000",
      RATE_LIMIT_ROOMS: "10000",
      LOG_LEVEL: "warn",
    };
    await Promise.all([pod("a"), pod("b")]);
  }, HOOK_TIMEOUT_MS);

  afterEach(async () => {
    await Promise.all([pod("a"), pod("b")]); // a test that killed a pod gets it back for the next
  }, HOOK_TIMEOUT_MS);

  afterAll(async () => {
    await Promise.all([kill("a"), kill("b")]);
    await validator?.close();
  }, HOOK_TIMEOUT_MS);

  it("plays a whole private game, with a vote, and the scores add up", async () => {
    const d = deps([(await pod("a")).url], { strategy: voting });
    const report = await playGame(d, spec);
    expect(report, JSON.stringify(report)).toMatchObject({ ok: true, rounds: 2, checks: { ended: true, winners_agree: true, scores: "ok" } });
    expect(report.unexpected_errors).toEqual([]);
    expect(d.stats.summary().latency_ms["vote:cast"]?.n).toBeGreaterThanOrEqual(4); // two voters, two rounds
    expect(report.winners).toHaveLength(3); // everyone scored 10 each round
  });

  it("plays a quick-play game: the bots meet in one public room", async () => {
    const report = await playGame(deps([(await pod("a")).url, (await pod("b")).url]), { ...spec, mode: "quickplay" });
    expect(report, JSON.stringify(report)).toMatchObject({ ok: true, rounds: 2 });
    expect(report.room).toMatch(/^[A-Z0-9]{6}$/);
  });

  it("runs several games at once, each room's bots spread over both pods", async () => {
    const d = deps([(await pod("a")).url, (await pod("b")).url]);
    const config = loadConfig(["load", "--url", "http://x", "--rooms", "4", "--games", "1", "--ramp", "50", "--timeout", "120"], {});
    const summary = await run(config, d, controls(), silent);
    expect(summary, JSON.stringify(summary)).toMatchObject({ games: 4, ok: 4, failed: 0, passed: true, reconnects: 0 });
    expect(summary.players_by_reconnects).toEqual({ "0": 4 * config.players }); // every player, none moved
    expect(summary.latency_ms["answer:submit"]?.n).toBeGreaterThan(0);
    expect(summary.latency_ms["room:create"]?.n).toBe(4);
  });

  it("finishes every game when a pod is killed mid-round", async () => {
    const d = deps([(await pod("a")).url, (await pod("b")).url]);
    const config = loadConfig(["load", "--url", "http://x", "--rooms", "3", "--games", "1", "--ramp", "0", "--timeout", "120"], {});
    const running = run(config, d, controls(), silent);
    await roundRunning(d.stats);
    await kill("a", "SIGKILL");
    const summary = await running;
    expect(summary, JSON.stringify(summary)).toMatchObject({ games: 3, ok: 3, failed: 0, passed: true });
    expect(summary.resumes).toBeGreaterThan(0);
  });

  it("finishes every game when a pod drains", async () => {
    const d = deps([(await pod("a")).url, (await pod("b")).url]);
    const config = loadConfig(["load", "--url", "http://x", "--rooms", "2", "--games", "1", "--ramp", "0", "--timeout", "120"], {});
    const running = run(config, d, controls(), silent);
    await roundRunning(d.stats);
    const exit = kill("a", "SIGTERM");
    const summary = await running;
    expect(await exit).toBe(0);
    expect(summary, JSON.stringify(summary)).toMatchObject({ games: 2, ok: 2, passed: true });
    expect(summary.counts.draining_notices).toBeGreaterThan(0);
    // Each player counted once, by their own reconnects; those on the drained pod moved, and together they make
    // up every reconnect of the run.
    const byReconnects = Object.entries(summary.players_by_reconnects).map(([k, n]) => [Number(k), n] as const);
    expect(byReconnects.reduce((sum, [, n]) => sum + n, 0)).toBe(2 * config.players);
    expect(byReconnects.some(([k, n]) => k >= 1 && n > 0), JSON.stringify(summary.players_by_reconnects)).toBe(true);
    expect(byReconnects.reduce((sum, [k, n]) => sum + k * n, 0)).toBe(summary.reconnects);
  });

  it("fails, and doesn't hang, when every pod is gone", async () => {
    const d = deps([(await pod("a")).url, (await pod("b")).url], { reconnectGiveUpMs: 3000 });
    const started = Date.now();
    const game = playGame(d, spec);
    await roundRunning(d.stats);
    await Promise.all([kill("a"), kill("b")]);
    const report = await game;
    expect(report.ok).toBe(false);
    expect(report.failure).toMatch(/couldn't reconnect/);
    expect(Date.now() - started).toBeLessThan(30_000);
  });

  it("fails at once, with the connect error, from an origin the game doesn't allow", async () => {
    const report = await playGame(deps([(await pod("a")).url], { origin: "https://elsewhere.test" }), spec);
    expect(report.ok).toBe(false);
    expect(report.failure).toBe("websocket error");
    expect(report.duration_ms).toBeLessThan(5000);
  });

  it("works as a command: synthetic exits 0 with a summary line; bad options exit 2", async () => {
    const cli = (args: string[]) =>
      new Promise<{ code: number | null; out: string }>((resolve) => {
        const p = spawn(process.execPath, [BOTS_MAIN, ...args], { stdio: ["ignore", "pipe", "pipe"] });
        let out = "";
        p.stdout.on("data", (d: Buffer) => (out += d));
        p.stderr.on("data", (d: Buffer) => (out += d));
        p.on("exit", (code) => resolve({ code, out }));
      });
    const ok = await cli(["synthetic", "--url", (await pod("b")).url, "--origin", ORIGIN, "--seed", "7"]);
    expect(ok.code, ok.out).toBe(0);
    const lines = ok.out.trim().split("\n").map((l) => JSON.parse(l) as Record<string, unknown>);
    expect(lines.at(-1)).toMatchObject({ msg: "summary", passed: true, games: 1, ok: 1 });
    expect(lines.find((l) => l.msg === "game")).toMatchObject({ ok: true, rounds: 2 });
    const bad = await cli(["synthetic", "--players", "12"]);
    expect(bad.code).toBe(2);
    expect(bad.out).toContain("invalid options");
    expect(bad.out).toContain("--url: required");
  });

  // ADR 0140: the canary as the cluster runs it. Its game passes and its /metrics say so; the game servers count it
  // apart from the players' (no rounds, answers or acknowledgements in their figures); SIGTERM stops it with exit 0.
  it("works as a canary: plays a marked game, serves its metrics, and stops on SIGTERM", async () => {
    const both = async () => (await Promise.all([pod("a"), pod("b")].map(async (p) => (await fetch(`${(await p).url}/metrics`)).text()))).join("\n");
    const before = await both();
    const port = await freePort();
    // --interval 3600: one game, then a wait the stop cuts short.
    const args = ["canary", "--url", (await pod("b")).url, "--origin", ORIGIN, "--interval", "3600", "--port", String(port), "--seed", "7"];
    const p = spawn(process.execPath, [BOTS_MAIN, ...args], { stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d: Buffer) => (out += d));
    p.stderr.on("data", (d: Buffer) => (out += d));
    const exited = new Promise<number | null>((resolve) => p.on("exit", (code) => resolve(code)));
    try {
      const get = (path: string) => fetch(`http://127.0.0.1:${port}${path}`);
      let metrics = "";
      for (let i = 0; i < 600 && !metrics.includes('canary_games_total{result="ok"} 1\n'); i++) {
        await sleep(100);
        metrics = await get("/metrics").then((r) => r.text(), () => "");
      }
      expect(metrics, out).toContain('canary_games_total{result="ok"} 1\n');
      expect(metrics).toContain('canary_games_total{result="failed"} 0\n');
      expect(metrics).toContain("canary_consecutive_failures 0\n");
      expect(metrics).toContain("canary_game_duration_seconds_count 1\n");
      expect((await get("/readyz")).status).toBe(200);

      const after = await both();
      expect(total(after, "game_synthetic_rooms_total") - total(before, "game_synthetic_rooms_total")).toBe(1);
      expect(total(after, "game_synthetic_rounds_total") - total(before, "game_synthetic_rounds_total")).toBe(2);
      for (const name of ["game_rounds_total", "game_answers_total", "game_rooms_created_total", "game_answer_ack_seconds_count"]) {
        expect({ name, delta: total(after, name) - total(before, name) }).toEqual({ name, delta: 0 });
      }
    } finally {
      p.kill("SIGTERM");
    }
    const code = await Promise.race([exited, sleep(10_000).then(() => "still running")]);
    expect(code, out).toBe(0);
    const lines = out.trim().split("\n").map((l) => JSON.parse(l) as Record<string, unknown>);
    expect(lines.find((l) => l.msg === "game")).toMatchObject({ ok: true, rounds: 2 });
    expect(lines.at(-1)).toMatchObject({ msg: "stopped" });
  });
});
