// The game server process: config from the environment, one server, and the shutdown sequence on
// SIGTERM (a second signal ends the process at once).
import { createGameServer } from "./app.js";
import { ConfigError, loadConfig, loggedSettings, type Config } from "./config.js";
import { createLogger } from "./log.js";

let config: Config;
try {
  config = loadConfig(process.env);
} catch (err) {
  const log = createLogger("info", process.env.GIT_SHA ?? "unknown");
  log.error({ err: err instanceof ConfigError ? err.message : String(err) }, "invalid configuration");
  process.exit(1);
}

const log = createLogger(config.LOG_LEVEL, config.GIT_SHA);
// What this pod runs with, once: timings and limits, never a URL (loggedSettings in config.ts).
log.info(loggedSettings(config), "settings");
const server = createGameServer(config, log);

// A promise no code waited on: logged as a bug, and the server keeps serving the other rooms.
process.on("unhandledRejection", (err: unknown) => {
  log.error({ err: String(err) }, "unhandled rejection");
});

let stopping = false;
function shutdown(signal: string) {
  if (stopping) {
    log.warn({ signal }, "second signal: exiting now");
    process.exit(1);
  }
  stopping = true;
  // The drain delay, the 1 s for clients to hear server:draining, then SHUTDOWN_TIMEOUT for the rest.
  const hardStop = setTimeout(() => {
    log.error({ timeout: config.SHUTDOWN_TIMEOUT_SECONDS }, "shutdown timed out");
    process.exit(1);
  }, (config.DRAIN_DELAY_SECONDS + 1 + config.SHUTDOWN_TIMEOUT_SECONDS) * 1000);
  hardStop.unref();
  server.drain().then(
    () => process.exit(0),
    (err: unknown) => {
      log.error({ err: String(err) }, "shutdown failed");
      process.exit(1);
    },
  );
}
process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));

server.start(config.GAME_PORT).catch((err: unknown) => {
  log.error({ err: String(err) }, "start failed");
  process.exit(1);
});
