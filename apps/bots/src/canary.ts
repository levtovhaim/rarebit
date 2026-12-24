// The canary (ADR 0140): one synthetic game after another, against the game's in-cluster Service, until stopped. Each
// game's verdict is the synthetic run's (game.ts); what Prometheus reads is the running total, from /metrics, and the
// alerts in deploy/platform/alerts/canary.yaml fire on it. Its bots mark their connections synthetic, so the game
// keeps their rooms out of the players' figures and of rarity.
//
// The metrics are written by hand in Prometheus's text format: a few counters, gauges and two histograms don't need
// a client library (the bots image has no metrics library, and gets none for this).
import { createServer, type Server } from "node:http";
import type { Config } from "./config.js";
import { playGame, type GameDeps, type GameReport } from "./game.js";
import type { Logger } from "./log.js";
import { fork } from "./rng.js";
import { Stats } from "./stats.js";

/**
 * A whole game takes about MAX_ROUNDS × (ROUND_SECONDS + RESULTS_SECONDS), 10 × 25 s by default. A vote adds little:
 * the bots vote at once, and it ends once they all have (ADR 0193); one bot that doesn't costs VOTE_SECONDS (15).
 */
export const GAME_BUCKETS = [60, 120, 180, 240, 300, 360, 480, 600, 900];
/** A round: ROUND_SECONDS (20) and a results pause (5), a vote (at most 15) when an answer is unknown. */
export const ROUND_BUCKETS = [5, 10, 15, 20, 25, 30, 35, 40, 50, 60, 90, 120];

class Histogram {
  private readonly counts: number[];
  private sum = 0;
  private count = 0;

  constructor(private readonly buckets: number[]) {
    this.counts = buckets.map(() => 0);
  }

  observe(v: number): void {
    this.buckets.forEach((le, i) => {
      if (v <= le) this.counts[i]!++;
    });
    this.sum += v;
    this.count++;
  }

  lines(name: string): string[] {
    return [
      ...this.buckets.map((le, i) => `${name}_bucket{le="${le}"} ${this.counts[i]}`),
      `${name}_bucket{le="+Inf"} ${this.count}`,
      `${name}_sum ${round(this.sum)}`,
      `${name}_count ${this.count}`,
    ];
  }
}

const round = (v: number) => Math.round(v * 1000) / 1000;

/** What the canary has seen since it started. Times are epoch seconds. */
export class CanaryMetrics {
  private ok = 0;
  private failed = 0;
  private consecutiveFailures = 0;
  private lastSuccess: number;
  private lastGame: number;
  private readonly gameSeconds = new Histogram(GAME_BUCKETS);
  private readonly roundSeconds = new Histogram(ROUND_BUCKETS);

  /**
   * Before its first game, the canary's start stands in for its last success and its last game: a canary that has
   * just started hasn't failed yet, and CanaryNoSuccess counts from its start, not from 1970.
   */
  constructor(startedAt: number) {
    this.lastSuccess = startedAt;
    this.lastGame = startedAt;
  }

  /** A game that was cut short by a stop (aborted) has no verdict: it isn't counted. */
  record(r: GameReport, endedAt: number): void {
    if (r.aborted) return;
    this.lastGame = endedAt;
    if (!r.ok) {
      this.failed++;
      this.consecutiveFailures++;
      return;
    }
    this.ok++;
    this.consecutiveFailures = 0;
    this.lastSuccess = endedAt;
    this.gameSeconds.observe(r.duration_ms / 1000);
    if (r.rounds > 0) this.roundSeconds.observe(r.duration_ms / 1000 / r.rounds);
  }

  text(): string {
    return [
      "# HELP canary_games_total Games the canary played to a verdict, by result: ok (it finished correctly) or failed.",
      "# TYPE canary_games_total counter",
      `canary_games_total{result="ok"} ${this.ok}`,
      `canary_games_total{result="failed"} ${this.failed}`,
      "# HELP canary_consecutive_failures Failed games in a row, since the last game that finished correctly.",
      "# TYPE canary_consecutive_failures gauge",
      `canary_consecutive_failures ${this.consecutiveFailures}`,
      "# HELP canary_last_success_timestamp_seconds When the last game that finished correctly ended (the canary's start, before its first).",
      "# TYPE canary_last_success_timestamp_seconds gauge",
      `canary_last_success_timestamp_seconds ${round(this.lastSuccess)}`,
      "# HELP canary_last_game_timestamp_seconds When the last game ended, whatever its verdict (the canary's start, before its first).",
      "# TYPE canary_last_game_timestamp_seconds gauge",
      `canary_last_game_timestamp_seconds ${round(this.lastGame)}`,
      "# HELP canary_game_duration_seconds Games that finished correctly: from connecting to the last bot seeing the end.",
      "# TYPE canary_game_duration_seconds histogram",
      ...this.gameSeconds.lines("canary_game_duration_seconds"),
      "# HELP canary_round_duration_seconds Games that finished correctly: their duration over their rounds, the time a round took.",
      "# TYPE canary_round_duration_seconds histogram",
      ...this.roundSeconds.lines("canary_round_duration_seconds"),
      "",
    ].join("\n");
  }
}

/** The runtime endpoints (CLAUDE.md, rule 7). /readyz turns 503 once the canary is stopping. */
export function canaryServer(metrics: CanaryMetrics, opts: { version: string; draining: () => boolean }): Server {
  return createServer((req, res) => {
    const send = (code: number, body: unknown, type = "application/json") => {
      res.writeHead(code, { "content-type": type });
      res.end(type === "application/json" ? JSON.stringify(body) : String(body));
    };
    if (req.method !== "GET") return send(405, { error: "method_not_allowed" });
    switch (req.url) {
      case "/healthz":
        return send(200, { status: "ok" });
      case "/readyz":
        return opts.draining() ? send(503, { status: "draining" }) : send(200, { status: "ready" });
      case "/metrics":
        return send(200, metrics.text(), "text/plain; version=0.0.4; charset=utf-8");
      case "/version":
        return send(200, { version: opts.version, node: process.version });
      default:
        return send(404, { error: "not_found" });
    }
  });
}

/** The pause between games, cut short by the stop. Its listener goes with it: the stop signal lives for days. */
const sleep = (ms: number, signal: AbortSignal) =>
  new Promise<void>((resolve) => {
    if (signal.aborted) return resolve();
    const done = () => {
      clearTimeout(t);
      signal.removeEventListener("abort", done);
      resolve();
    };
    const t = setTimeout(done, ms);
    signal.addEventListener("abort", done, { once: true });
  });

/**
 * Games until `stop` aborts: the game in progress is then cut short (aborted, not counted), and it returns. Each
 * game gets its own Stats, so a canary that runs for days holds one game's samples at most. A game that throws
 * (a bug, never the game server's answer) counts as failed: a canary that stopped counting would look healthy.
 */
export async function runCanary(
  config: Pick<Config, "players" | "timeoutS" | "stallGraceS" | "intervalS">,
  deps: GameDeps,
  stop: AbortSignal,
  metrics: CanaryMetrics,
  log: Logger,
  opts: { now?: () => number; play?: typeof playGame } = {},
): Promise<void> {
  const { now = Date.now, play = playGame } = opts;
  for (let n = 1; !stop.aborted; n++) {
    let report: GameReport;
    try {
      report = await play(
        { ...deps, stats: new Stats(), rng: fork(deps.rng), synthetic: true },
        {
          mode: "private",
          players: config.players,
          timeoutMs: config.timeoutS * 1000,
          stallGraceMs: config.stallGraceS * 1000,
          urlOffset: n * config.players,
          signal: stop,
        },
      );
    } catch (err) {
      report = thrown(err, config.players);
    }
    metrics.record(report, now() / 1000);
    const line = { game: n, ok: report.ok, aborted: report.aborted, room: report.room, rounds: report.rounds, duration_ms: report.duration_ms, failure: report.failure, unexpected_errors: report.unexpected_errors };
    if (report.ok || report.aborted) log.info("game", line);
    else log.warn("game", line);
    await sleep(config.intervalS * 1000, stop);
  }
}

function thrown(err: unknown, players: number): GameReport {
  return {
    ok: false,
    aborted: false,
    mode: "private",
    room: null,
    players,
    rounds: 0,
    duration_ms: 0,
    winners: null,
    failure: `the canary's game threw: ${err instanceof Error ? err.message : String(err)}`,
    checks: { ended: false, winners_agree: null, scores: "skipped" },
    reconnects: 0,
    reconnects_by_bot: [],
    resumes: 0,
    unexpected_errors: [],
  };
}
