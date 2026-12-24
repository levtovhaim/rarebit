#!/usr/bin/env node
// A stand-in for the game server, for browser tests on hosts that can't run the real stack
// (Windows and macOS CI runners: no Linux containers, so no Redis, Postgres or validator). It
// serves the built web UI and the game's Socket.IO protocol on one port, from memory, with the
// word lists in data/categories. README.md says what it covers and what it doesn't.
//
//   node tests/fake-game/server.mjs --port 8081 --web apps/web/dist
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { createFakeGame } from "./lib/server.mjs";
import { loadCategories } from "./lib/words.mjs";

const here = dirname(fileURLToPath(import.meta.url));

const usage = `usage: node server.mjs [options]
  --port <n>                         port, 0 for any free one (8081)
  --host <addr>                      address to listen on (127.0.0.1)
  --web <dir>                        the built web UI to serve (apps/web/dist); without it, the game only
  --words <dir>                      the category files (data/categories in this repo)
  --socket-path <path>               the Socket.IO path (/socket.io)
  --allowed-origins <list>           origins allowed to connect, comma-separated, or * (*)
  --round-seconds <n>                3-120 (20)
  --vote-seconds <n>                 2-60 (15), at most: the vote ends once everyone has voted
  --results-seconds <n>              1-60 (5)
  --rounds <n>                       rounds in a game, 1-30 (10)
  --max-strikes <n>                  1-10 (3)
  --seed <n>                         rounds' categories and letters; every room plays the same ones (1)
  --quickplay-min-players <n>        2-8 (3)
  --quickplay-countdown-seconds <n>  0-120 (15)`;

const ints = {
  port: [8081, 0, 65535],
  "round-seconds": [20, 3, 120],
  "vote-seconds": [15, 2, 60],
  "results-seconds": [5, 1, 60],
  rounds: [10, 1, 30],
  "max-strikes": [3, 1, 10],
  seed: [1, 0, 2 ** 32 - 1],
  "quickplay-min-players": [3, 2, 8],
  "quickplay-countdown-seconds": [15, 0, 120],
};

function fail(message) {
  process.stderr.write(`${message}\n${usage}\n`);
  process.exit(2);
}

let args;
try {
  args = parseArgs({
    options: {
      ...Object.fromEntries(Object.keys(ints).map((k) => [k, { type: "string" }])),
      host: { type: "string", default: "127.0.0.1" },
      web: { type: "string" },
      words: { type: "string", default: join(here, "..", "..", "data", "categories") },
      "socket-path": { type: "string", default: "/socket.io" },
      "allowed-origins": { type: "string", default: "*" },
      help: { type: "boolean" },
    },
    strict: true,
    allowPositionals: false,
  }).values;
} catch (err) {
  fail(err.message);
}
if (args.help) {
  process.stdout.write(`${usage}\n`);
  process.exit(0);
}

const n = {};
for (const [name, [fallback, min, max]] of Object.entries(ints)) {
  const raw = args[name];
  const value = raw === undefined ? fallback : /^\d+$/.test(raw) ? Number(raw) : NaN;
  if (!Number.isInteger(value) || value < min || value > max) fail(`--${name}: an integer from ${min} to ${max}`);
  n[name] = value;
}
const socketPath = args["socket-path"];
if (!/^\/[A-Za-z0-9_.~/-]*$/.test(socketPath)) fail("--socket-path: a path that starts with /");
const allowedOrigins = args["allowed-origins"] === "*" ? null : args["allowed-origins"].split(",").map((s) => s.trim()).filter(Boolean);

const log = (level, fields) => process.stdout.write(`${JSON.stringify({ time: new Date().toISOString(), level, service: "fake-game", ...fields })}\n`);

let categories;
try {
  categories = loadCategories(resolve(args.words));
} catch (err) {
  fail(`--words: ${err.message}`);
}

let app;
try {
  app = createFakeGame({
    categories,
    web: args.web ? resolve(args.web) : null,
    socketPath,
    allowedOrigins,
    log,
    game: {
      roundSeconds: n["round-seconds"],
      voteSeconds: n["vote-seconds"],
      resultsSeconds: n["results-seconds"],
      maxRounds: n.rounds,
      maxStrikes: n["max-strikes"],
      seed: n.seed,
      quickplayMinPlayers: n["quickplay-min-players"],
      quickplayCountdownSeconds: n["quickplay-countdown-seconds"],
    },
  });
} catch (err) {
  fail(err.message);
}

const port = await app.start(n.port, args.host).catch((err) => {
  log("error", { msg: "couldn't listen", err: String(err) });
  process.exit(1);
});
log("info", { msg: "listening", url: `http://${args.host.includes(":") ? `[${args.host}]` : args.host}:${port}`, port, socket_path: socketPath, web: args.web ?? null, categories: categories.length, seed: n.seed });

// A clean stop on SIGTERM or SIGINT (Ctrl+C); a second one exits at once.
let stopping = false;
function stop(signal) {
  if (stopping) process.exit(1);
  stopping = true;
  log("info", { msg: "stopping", signal });
  const force = setTimeout(() => process.exit(1), 5000);
  force.unref();
  app.close().then(() => {
    log("info", { msg: "stopped" });
    process.exit(0);
  });
}
process.on("SIGTERM", () => stop("SIGTERM"));
process.on("SIGINT", () => stop("SIGINT"));
