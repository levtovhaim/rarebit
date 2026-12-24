// Settings come only from environment variables, checked once at startup: a bad value stops the
// process with every problem listed, instead of failing on first use.
import { z } from "zod";

const int = (def: number, min: number, max: number) => z.coerce.number().int().min(min).max(max).default(def);

/** "*", or a comma-separated list of origins exactly as browsers send them (scheme://host[:port]). */
const origins = z
  .string({ error: 'required: "*" or a comma-separated list of origins' })
  .min(1, 'must be "*" or a comma-separated list of origins')
  .refine(
    (v) =>
      v.trim() === "*" ||
      v.split(",").every((o) => {
        const s = o.trim();
        try {
          return s !== "" && new URL(s).origin === s;
        } catch {
          return false;
        }
      }),
    'each entry must be an origin like https://example.com, with no path or trailing slash; or "*" alone',
  );

const schema = z.object({
  GAME_PORT: int(8080, 1, 65535),
  REDIS_URL: z.url({ protocol: /^rediss?$/, error: "must be a redis:// or rediss:// URL" }),
  VALIDATOR_URL: z.url({ protocol: /^https?$/, error: "must be an http:// or https:// URL" }),
  // The validator client's limits per pod (ADR 0128): calls in flight (and so connections), calls
  // waiting for a slot, and one answer's whole check. The budget's ceiling stays under the 15 s lease
  // a pod holds on a room while it evaluates it (app.ts), so no other pod takes the room over meanwhile.
  VALIDATOR_MAX_IN_FLIGHT: int(32, 1, 1000),
  VALIDATOR_MAX_QUEUED: int(256, 0, 10000),
  VALIDATOR_BUDGET_MS: int(4000, 500, 10000),
  SOCKET_PATH: z.string().regex(/^\/[A-Za-z0-9/._-]*$/, "must be a path like /socket.io").default("/socket.io"),
  // Which web origins may open a WebSocket. Required, so an unset value can't open it to any site.
  ALLOWED_ORIGINS: origins,
  ROUND_SECONDS: int(20, 3, 120),
  // At most: the vote ends as soon as everyone connected has voted (ADR 0193).
  VOTE_SECONDS: int(15, 2, 60),
  RESULTS_SECONDS: int(5, 1, 60),
  MAX_ROUNDS: int(10, 1, 30),
  MAX_STRIKES: int(3, 1, 10),
  QUICKPLAY_MIN_PLAYERS: int(3, 2, 8),
  QUICKPLAY_COUNTDOWN_SECONDS: int(15, 0, 120),
  ROOM_TTL_SECONDS: int(7200, 300, 86400),
  LOBBY_TTL_SECONDS: int(600, 60, 86400),
  MAX_CONNECTIONS_PER_IP: int(20, 1, 10000),
  // Per client address, across every pod, per window (ADR 0130): WebSockets opened, seats taken
  // (room:create, room:join, quickplay:join, room:rematch) and rooms opened (room:create). Sized for a
  // few dozen players behind one shared address (a school, a mobile carrier's NAT); an environment whose
  // test players all come from one address raises them.
  RATE_LIMIT_WINDOW_SECONDS: int(60, 1, 3600),
  RATE_LIMIT_CONNECTIONS: int(120, 1, 100000),
  RATE_LIMIT_JOINS: int(30, 1, 100000),
  RATE_LIMIT_ROOMS: int(10, 1, 100000),
  // Player reports (player:report, ADR 0134): each is a log line, the only place reports are kept, so a
  // flood of them would push the others out of the pod's log.
  RATE_LIMIT_REPORTS: int(10, 1, 100000),
  // How many proxies in front of the pod append to X-Forwarded-For (the ALB: 1). 0 = use the peer
  // address. Required: a wrong default behind a load balancer would count every player as the
  // load balancer's address, and the per-address cap would refuse them all past a few dozen.
  TRUSTED_PROXY_HOPS: z.coerce
    .number({ error: "required: how many proxies append to X-Forwarded-For (0 = none; behind the ALB, 1)" })
    .int()
    .min(0)
    .max(5),
  DRAIN_DELAY_SECONDS: int(15, 0, 60),
  SHUTDOWN_TIMEOUT_SECONDS: int(10, 1, 300),
  LOG_LEVEL: z.enum(["debug", "info", "warn", "error"]).default("info"),
  GIT_SHA: z.string().regex(/^[0-9a-f]{7}(-dirty)?$|^unknown$/).default("unknown"),
});

export type Config = z.infer<typeof schema> & {
  /** null when any origin is allowed ("*"). */
  allowedOrigins: string[] | null;
};

/** Thrown with a message that lists every invalid setting (never their values: URLs can hold passwords). */
export class ConfigError extends Error {}

export function loadConfig(env: Record<string, string | undefined>): Config {
  const parsed = schema.safeParse(
    Object.fromEntries(Object.entries(env).filter(([, v]) => v !== undefined && v !== "")),
  );
  if (!parsed.success) {
    const problems = parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`);
    throw new ConfigError(problems.join("; "));
  }
  const d = parsed.data;
  // A seat limit below the room limit would make the room limit unreachable: a room:create takes a seat too.
  if (d.RATE_LIMIT_ROOMS > d.RATE_LIMIT_JOINS) {
    throw new ConfigError("RATE_LIMIT_ROOMS: must not be more than RATE_LIMIT_JOINS (every room opened is a seat taken)");
  }
  const raw = d.ALLOWED_ORIGINS.trim();
  const allowedOrigins = raw === "*" ? null : raw.split(",").map((o) => o.trim());
  return { ...d, allowedOrigins };
}

/** Settings whose value is a number: timings, limits and counts. URLs and other strings aren't. */
type NumericSetting = { [K in keyof Config]: Config[K] extends number ? K : never }[keyof Config];

/**
 * The settings the server logs once at startup (msg "settings"), so a log shows what a pod runs with.
 * Only numbers, by the type: a URL can hold a password, so REDIS_URL, VALIDATOR_URL and every other
 * string setting stay out. Add a setting here to log it.
 */
export const LOGGED_SETTINGS = [
  "ROUND_SECONDS",
  "VOTE_SECONDS",
  "RESULTS_SECONDS",
  "MAX_ROUNDS",
  "MAX_STRIKES",
  "QUICKPLAY_MIN_PLAYERS",
  "QUICKPLAY_COUNTDOWN_SECONDS",
  "ROOM_TTL_SECONDS",
  "LOBBY_TTL_SECONDS",
  "MAX_CONNECTIONS_PER_IP",
  "TRUSTED_PROXY_HOPS",
  "RATE_LIMIT_WINDOW_SECONDS",
  "RATE_LIMIT_CONNECTIONS",
  "RATE_LIMIT_JOINS",
  "RATE_LIMIT_ROOMS",
  "RATE_LIMIT_REPORTS",
  "VALIDATOR_MAX_IN_FLIGHT",
  "VALIDATOR_MAX_QUEUED",
  "VALIDATOR_BUDGET_MS",
  "DRAIN_DELAY_SECONDS",
  "SHUTDOWN_TIMEOUT_SECONDS",
] as const satisfies readonly NumericSetting[];

export type LoggedSettings = Record<(typeof LOGGED_SETTINGS)[number], number>;

/** The fields of the startup "settings" log line. */
export function loggedSettings(config: Config): LoggedSettings {
  return Object.fromEntries(LOGGED_SETTINGS.map((k) => [k, config[k]])) as LoggedSettings;
}
