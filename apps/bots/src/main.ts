// The bots command: bots <synthetic|load|observe|canary> --url <url> [options] (config.ts has them all).
// SIGTERM or SIGINT: no new games, running ones finish (a synthetic run and a canary abort theirs at once); a
// second signal aborts the running games too.
import { CanaryMetrics, canaryServer, runCanary } from "./canary.js";
import { ConfigError, USAGE, loadConfig } from "./config.js";
import type { GameDeps } from "./game.js";
import { createLogger } from "./log.js";
import { seededRng } from "./rng.js";
import { run } from "./run.js";
import { Stats } from "./stats.js";
import { strategyByName } from "./strategy.js";
import { loadWords } from "./words.js";

const version = process.env.GIT_SHA || "unknown";

let config;
try {
  config = loadConfig(process.argv.slice(2), process.env);
} catch (err) {
  const message = err instanceof ConfigError ? err.message : String(err);
  createLogger("info", { version }).error("invalid options", { err: message });
  process.stderr.write(USAGE + "\n");
  process.exit(2);
}

const log = createLogger(config.logLevel, { version, mode: config.mode });
let words;
try {
  words = loadWords(config.wordsDir);
} catch (err) {
  log.error("can't read the word lists", { err: String(err), dir: config.wordsDir });
  process.exit(2);
}

const seed = config.seed ?? Math.floor(Math.random() * 2 ** 31);
const stop = new AbortController();
const abort = new AbortController();
for (const signal of ["SIGTERM", "SIGINT"] as const) {
  process.on(signal, () => {
    if (!stop.signal.aborted) {
      log.info("stopping: no new games", { signal });
      stop.abort();
    } else {
      log.warn("second signal: aborting the running games", { signal });
      abort.abort();
    }
  });
}

const deps: GameDeps = {
  urls: config.urls,
  socketPath: config.socketPath,
  origin: config.origin,
  words,
  strategy: strategyByName(config.strategy),
  log,
  stats: new Stats(),
  rng: seededRng(seed),
  ackTimeoutMs: config.ackTimeoutMs,
  reconnectGiveUpMs: config.reconnectGiveUpS * 1000,
};

if (config.mode === "canary") {
  // Its verdict is its metrics (ADR 0140): it serves them until stopped, then exits 0. /readyz turns 503 at the first
  // signal; the game in progress is cut short, and nothing is left to wait for.
  const metrics = new CanaryMetrics(Date.now() / 1000);
  const server = canaryServer(metrics, { version, draining: () => stop.signal.aborted });
  try {
    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(config.port, () => resolve());
    });
  } catch (err) {
    log.error("can't serve the canary's endpoints", { err: String(err), port: config.port });
    process.exit(1);
  }
  log.info("starting", { urls: config.urls.length, players: config.players, interval_s: config.intervalS, port: config.port, strategy: config.strategy, seed });
  await runCanary(config, deps, stop.signal, metrics, log);
  server.close();
  server.closeAllConnections(); // Prometheus's keep-alive connection would hold close() open
  log.info("stopped");
  process.stdout.write("", () => process.exit(0));
} else {
  log.info("starting", { urls: config.urls.length, players: config.players, rooms: config.rooms, strategy: config.strategy, seed });
  const summary = await run(config, deps, { stop: stop.signal, abort: abort.signal }, log);
  // The verdict is logged even with --quiet, and a passed one keeps its "info" level.
  const verdict = config.quiet ? createLogger("info", { version, mode: config.mode }) : log;
  (summary.passed ? verdict.info : verdict.error)("summary", { ...summary });
  // Exit once the lines are written out: writes to a pipe can be asynchronous.
  process.stdout.write("", () => process.exit(summary.passed ? 0 : 1));
}
