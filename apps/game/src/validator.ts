// The validator's HTTP API (apps/validator/README.md): one answer per POST /v1/validate, the
// "did you mean …?" entry from POST /v1/suggest, a few list words for the bots from POST /v1/words,
// and the playable categories from GET /v1/categories, cached.
//
// Every call from this pod shares one limit (ADR 0128): at most maxInFlight calls in flight, up to
// maxQueued more waiting for a slot, each within its own time budget; connection errors and 502, 503
// and 504 are tried again after Retry-After plus jitter while the budget lasts; and a circuit breaker
// fails calls at once while the validator keeps failing, so a round's answers go straight to the
// room's vote instead of waiting on it.
import type { Logger } from "./log.js";
import type { Metrics } from "./metrics.js";
import type { CategoryInfo } from "./rules.js";

export type Check =
  /** reason: why an invalid answer is one, when the players are told (ADR 0194); absent otherwise. */
  | { result: "valid" | "invalid" | "unknown"; key: string; reason?: "refused" }
  /** The validator failed or didn't answer within the budget, or this pod didn't ask it (full, or the breaker open): the room votes on it. */
  | { result: "unavailable"; key: string };

export interface ValidatorClient {
  validate(category: string, letter: string, answer: string): Promise<Check>;
  /** The word-list entry closest to an answer that matched nothing, or null (ADR 0050). Never throws. */
  suggest(category: string, letter: string, answer: string): Promise<string | null>;
  categories(): Promise<CategoryInfo[]>;
  /** Up to `count` random list words for a category and letter, for the bots (ADR 0127); [] on any failure. Never throws. */
  words(category: string, letter: string, count: number): Promise<string[]>;
}

/** The per-pod limits (config.ts: VALIDATOR_MAX_IN_FLIGHT, VALIDATOR_MAX_QUEUED, VALIDATOR_BUDGET_MS). */
export interface ValidatorLimits {
  /** Calls in flight from this pod, at most; also the most connections it opens to the validator. */
  maxInFlight: number;
  /** Calls waiting for a free slot, at most; past it a call is refused at once. 0: none wait. */
  maxQueued: number;
  /** One answer's check, all of it: the wait for a slot, every attempt and the pauses between them. */
  budgetMs: number;
}

export const DEFAULT_LIMITS: ValidatorLimits = { maxInFlight: 32, maxQueued: 256, budgetMs: 4000 };

export interface ValidatorClientOptions extends Partial<ValidatorLimits> {
  /** The categories cache's clock (the tests move it by hand). */
  now?: () => number;
  /** The clock of budgets and the breaker: monotonic. */
  clock?: () => number;
  /** For the jitter: [0, 1). */
  random?: () => number;
  /** Failed calls in a row that open the breaker. */
  breakerFailures?: number;
  /** How long the breaker stays open before one call may try the validator again. */
  breakerCooldownMs?: number;
}

/** The validator's own limit on a request (apps/validator: requestTimeout): by then it answers, 503 at worst. */
const VALIDATOR_TIMEOUT_MS = 3000;
/** One attempt, at most: the validator's limit, and time for its answer to come back. */
const ATTEMPT_TIMEOUT_MS = VALIDATOR_TIMEOUT_MS + 500;
/** Attempts per answer's check, while its budget lasts. */
const VALIDATE_ATTEMPTS = 3;
/** A player waits on the answer's acknowledgement for this, at most: a suggestion is a bonus. */
const SUGGEST_TIMEOUT_MS = 1000;
/** A round's start waits on the bots' words for this, at most; past it the bots answer nothing that round. */
const WORDS_BUDGET_MS = 1500;
const WORDS_ATTEMPTS = 2;
/** A round's start waits on the categories for this, at most; past it the room tries again later. */
const CATEGORIES_BUDGET_MS = 4000;
const CATEGORIES_ATTEMPTS = 2;
/** Jitter: a pause drawn from [0, min(cap, base × 2^(attempt-1))), or from [0, Retry-After / 2) when that's longer. */
const BACKOFF_BASE_MS = 100;
const BACKOFF_CAP_MS = 1000;
/** An attempt with less of the budget left than this isn't sent: it couldn't get an answer back. */
const MIN_ATTEMPT_MS = 250;
const BREAKER_FAILURES = 5;
const BREAKER_COOLDOWN_MS = 5000;
const CATEGORIES_TTL_MS = 60_000;
/** After a failed fetch with nothing cached, callers get the failure without a new request for this long. */
const CATEGORIES_RETRY_MS = 5_000;
/** Answers that say "come back": tried again. Any other status is the validator's answer. */
const RETRYABLE = new Set([502, 503, 504]);

const UNAVAILABLE: Check = { result: "unavailable", key: "" };

type Refusal = "queue_full" | "queue_timeout" | "circuit_open";
type Failure = Refusal | "timeout" | "connection" | "status" | "unreadable";
type Outcome<T> = { ok: true; value: T } | { ok: false; why: Failure; status?: number; err?: unknown };

const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
const isTimeout = (err: unknown) => err instanceof Error && err.name === "TimeoutError";

/** Seconds from a Retry-After header, in ms; 0 without one or for a date (the validator sends seconds). */
function retryAfterMs(header: string | null): number {
  if (header === null || !/^\d{1,4}$/.test(header.trim())) return 0;
  return Number(header.trim()) * 1000;
}

/**
 * The pod's slots: a call takes one before it sends and gives it back when its response is read. A
 * freed slot goes straight to the first call waiting, so the queue is first come, first served.
 */
function createLimiter(maxInFlight: number, maxQueued: number, metrics: Metrics) {
  let inFlight = 0;
  const waiting: { grant: () => void }[] = [];
  const show = () => {
    metrics.validatorInFlight.set(inFlight);
    metrics.validatorQueued.set(waiting.length);
  };
  return {
    /** A slot now, or none: for calls that never wait. */
    tryAcquire(): boolean {
      if (inFlight >= maxInFlight) return false;
      inFlight++;
      show();
      return true;
    },
    /** A slot within waitMs, or why not. */
    acquire(waitMs: number): Promise<"ok" | "queue_full" | "queue_timeout"> {
      if (inFlight < maxInFlight) {
        inFlight++;
        show();
        return Promise.resolve("ok");
      }
      if (waitMs <= 0) return Promise.resolve("queue_timeout");
      if (waiting.length >= maxQueued) return Promise.resolve("queue_full");
      return new Promise((resolve) => {
        const entry = {
          grant: () => {
            clearTimeout(timer);
            resolve("ok");
          },
        };
        const timer = setTimeout(() => {
          const at = waiting.indexOf(entry);
          if (at >= 0) waiting.splice(at, 1);
          show();
          resolve("queue_timeout");
        }, waitMs);
        waiting.push(entry);
        show();
      });
    },
    release(): void {
      const next = waiting.shift();
      if (next) next.grant(); // the slot passes on: in flight stays the same
      else inFlight--;
      show();
    },
  };
}

type Ticket = { probe: boolean };

/**
 * Closed: calls go to the validator. After `failures` failed calls in a row it opens: calls fail at
 * once, for `cooldownMs`. Then it's half-open: one call (the probe) goes; its success closes it, its
 * failure opens it again. A failed call is one that ended with no answer from the validator: a timeout
 * after a fair time to answer, a connection error, a 5xx or an unreadable body, after its retries. A
 * 4xx moves it neither way: a bad letter says nothing about the validator's database. Exported for its
 * tests.
 */
export function createBreaker(failures: number, cooldownMs: number, clock: () => number, metrics: Metrics, log: Logger) {
  let state: "closed" | "open" | "half_open" = "closed";
  let failed = 0;
  let openedAt = 0;
  let probing = false;
  const open = () => {
    openedAt = clock();
    if (state === "closed") {
      metrics.validatorCircuitOpenedTotal.inc();
      log.warn({ failures: failed, cooldown_ms: cooldownMs }, "the validator keeps failing: answers go to the vote without asking it");
    }
    state = "open";
    metrics.validatorCircuitOpen.set(1);
  };
  metrics.validatorCircuitOpen.set(0);
  return {
    /** A ticket to call the validator now, or null: the breaker is open, or half-open with its probe out. */
    allow(): Ticket | null {
      if (state === "open" && clock() - openedAt >= cooldownMs) state = "half_open";
      if (state === "closed") return { probe: false };
      if (state === "half_open" && !probing) {
        probing = true;
        return { probe: true };
      }
      return null;
    },
    closed: () => state === "closed",
    success(t: Ticket): void {
      if (t.probe) probing = false;
      failed = 0;
      if (state !== "closed") {
        log.info("the validator answers again: answers are checked again");
        state = "closed";
        metrics.validatorCircuitOpen.set(0);
      }
    },
    failure(t: Ticket): void {
      if (t.probe) probing = false;
      if (state === "half_open") return open();
      if (state === "open") return; // a call sent before it opened
      if (++failed >= failures) open();
    },
    /** No news either way: no slot in time, a 4xx, or a timeout this pod's queue caused. */
    abandon(t: Ticket): void {
      if (t.probe) probing = false;
    },
  };
}

export function createValidatorClient(
  baseUrl: string,
  log: Logger,
  metrics: Metrics,
  opts: ValidatorClientOptions = {},
): ValidatorClient {
  const base = baseUrl.replace(/\/+$/, "");
  const limits: ValidatorLimits = {
    maxInFlight: opts.maxInFlight ?? DEFAULT_LIMITS.maxInFlight,
    maxQueued: opts.maxQueued ?? DEFAULT_LIMITS.maxQueued,
    budgetMs: opts.budgetMs ?? DEFAULT_LIMITS.budgetMs,
  };
  const now = opts.now ?? Date.now;
  const clock = opts.clock ?? (() => performance.now());
  const random = opts.random ?? Math.random;
  const limiter = createLimiter(limits.maxInFlight, limits.maxQueued, metrics);
  const breaker = createBreaker(opts.breakerFailures ?? BREAKER_FAILURES, opts.breakerCooldownMs ?? BREAKER_COOLDOWN_MS, clock, metrics, log);
  let cached: { at: number; list: CategoryInfo[] } | null = null;
  let failedAt = -Infinity;
  let lastError: unknown = null;
  let fetching: Promise<CategoryInfo[]> | null = null;

  // Answers, words and categories; a suggestion that isn't sent counts in suggestionsTotal{skipped} only.
  for (const reason of ["queue_full", "queue_timeout", "circuit_open"]) metrics.validatorRefusedTotal.inc({ reason }, 0);
  for (const reason of ["connection", "status"]) metrics.validatorRetriesTotal.inc({ reason }, 0);

  function refused<T>(why: Refusal): Outcome<T> {
    metrics.validatorRefusedTotal.inc({ reason: why });
    return { ok: false, why };
  }

  /**
   * One call: a ticket from the breaker, a slot, and attempts until an answer, a failure that isn't
   * worth repeating, or the end of the budget. Every call here is read-only, so a repeat is safe. A
   * timed-out attempt isn't repeated: the validator is slow, and another request would add to it.
   */
  async function call<T>(c: {
    path: string;
    body?: unknown;
    budgetMs: number;
    attempts: number;
    read: (res: Response) => Promise<T>;
  }): Promise<Outcome<T>> {
    const deadline = clock() + c.budgetMs;
    // A fair time for the validator to answer: its own limit, or the whole budget when that's shorter.
    // A shorter attempt that times out ran out of time in this pod's queue, not at the validator, so it
    // doesn't count against it; and a 5xx without Retry-After (its database didn't answer) is repeated
    // only with this much of the budget left.
    const fairMs = Math.min(VALIDATOR_TIMEOUT_MS, c.budgetMs - MIN_ATTEMPT_MS);
    const ticket = breaker.allow();
    if (!ticket) return refused("circuit_open");
    // A call that began before the breaker opened stops at its next step: only the probe goes on.
    const stopped = () => !ticket.probe && !breaker.closed();
    for (let attempt = 1; ; attempt++) {
      const grant = stopped() ? "circuit_open" : await limiter.acquire(deadline - clock() - MIN_ATTEMPT_MS);
      // The breaker may have opened during the wait, and a late timer may leave too little to try.
      const refusal: Refusal | null =
        grant !== "ok" ? grant : stopped() ? "circuit_open" : deadline - clock() < MIN_ATTEMPT_MS ? "queue_timeout" : null;
      if (refusal) {
        if (grant === "ok") limiter.release();
        breaker.abandon(ticket);
        return refused(refusal);
      }
      let retry: { why: "connection" | "status"; status?: number; err?: unknown; afterMs: number; needMs: number } | undefined;
      try {
        // Outside the fetch's catch: a bad timeout must fail loudly, not pass for a connection error.
        // AbortSignal.timeout takes whole milliseconds only.
        const attemptMs = Math.max(1, Math.floor(Math.min(ATTEMPT_TIMEOUT_MS, deadline - clock())));
        const signal = AbortSignal.timeout(attemptMs);
        const timedOut = (err: unknown): Outcome<T> => {
          if (attemptMs >= fairMs) breaker.failure(ticket);
          else breaker.abandon(ticket);
          return { ok: false, why: "timeout", err };
        };
        let res: Response | undefined;
        try {
          res = await fetch(`${base}${c.path}`, {
            method: c.body === undefined ? "GET" : "POST",
            headers: c.body === undefined ? undefined : { "content-type": "application/json" },
            body: c.body === undefined ? undefined : JSON.stringify(c.body),
            signal,
          });
        } catch (err) {
          if (isTimeout(err)) return timedOut(err);
          retry = { why: "connection", err, afterMs: 0, needMs: MIN_ATTEMPT_MS };
        }
        if (res) {
          if (res.ok) {
            try {
              const value = await c.read(res);
              breaker.success(ticket);
              return { ok: true, value };
            } catch (err) {
              if (isTimeout(err)) return timedOut(err);
              // A body cut off or not JSON (a proxy's error page): no answer from the validator.
              breaker.failure(ticket);
              return { ok: false, why: "unreadable", err };
            }
          }
          await res.body?.cancel().catch(() => {});
          if (!RETRYABLE.has(res.status)) {
            // A 4xx is the validator's answer (a bad letter, a missing endpoint); a 500 is a fault.
            if (res.status >= 500) breaker.failure(ticket);
            else breaker.abandon(ticket);
            return { ok: false, why: "status", status: res.status };
          }
          // With Retry-After, the validator shed the request before any work (ADR 0128): worth a try
          // after the pause. Without, its database didn't answer in time: only with a fair time left.
          const shed = res.headers.has("retry-after");
          retry = {
            why: "status",
            status: res.status,
            afterMs: retryAfterMs(res.headers.get("retry-after")),
            needMs: shed ? MIN_ATTEMPT_MS : fairMs,
          };
        }
      } finally {
        limiter.release();
      }
      // Every path above returns but a connection error or a 502/503/504.
      const { why, status, err, afterMs, needMs } = retry!;
      // Retry-After when the validator gives one (it sheds load with 503 and Retry-After: 1), plus
      // jitter over half of it at least, so pods that were refused together don't come back together.
      const window = Math.max(afterMs / 2, Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** (attempt - 1)));
      const pause = afterMs + random() * window;
      if (attempt >= c.attempts || clock() + pause + needMs > deadline) {
        breaker.failure(ticket);
        return { ok: false, why, status, err };
      }
      metrics.validatorRetriesTotal.inc({ reason: why });
      await sleep(pause);
    }
  }

  /** A failure the validator caused is logged; a refusal here only counts (one warning when the breaker opens). */
  function report(out: { why: Failure; status?: number; err?: unknown }, what: string, category: string): void {
    if (out.why === "queue_full" || out.why === "queue_timeout" || out.why === "circuit_open") return;
    log.warn({ why: out.why, status: out.status, err: out.err === undefined ? undefined : String(out.err), category }, what);
  }

  async function fetchCategories(): Promise<CategoryInfo[]> {
    const out = await call({
      path: "/v1/categories",
      budgetMs: CATEGORIES_BUDGET_MS,
      attempts: CATEGORIES_ATTEMPTS,
      read: async (res) => ((await res.json()) as { categories?: CategoryInfo[] }).categories ?? [],
    });
    if (!out.ok) throw new Error(out.status ? `status ${out.status}` : `${out.why}${out.err ? `: ${String(out.err)}` : ""}`);
    const list = out.value.map((c) => ({ id: c.id, name: c.name, letters: c.letters ?? [] }));
    // An empty list means a broken content load, not "no game": keep the last good one.
    if (list.length === 0) throw new Error("the validator returned no categories");
    return list;
  }

  return {
    async validate(category, letter, answer) {
      const end = metrics.validationSeconds.startTimer();
      try {
        const out = await call({
          path: "/v1/validate",
          body: { category, letter, answer },
          budgetMs: limits.budgetMs,
          attempts: VALIDATE_ATTEMPTS,
          read: async (res) => (await res.json()) as { result?: string; reason?: string; key?: string },
        });
        if (!out.ok) {
          report(out, "no verdict from the validator: the room votes on the answer", category);
          return UNAVAILABLE;
        }
        const { result, reason, key } = out.value;
        if (result === "invalid" && reason === "refused") return { result, key: key ?? "", reason };
        if (result === "valid" || result === "invalid" || result === "unknown") return { result, key: key ?? "" };
        return UNAVAILABLE;
      } finally {
        end();
      }
    },

    // A bonus (ADR 0050): only with a slot free right now and the breaker closed, one attempt, and its
    // outcome never moves the breaker (the validator caps suggestions on its own and refuses past it).
    async suggest(category, letter, answer) {
      if (!breaker.closed() || !limiter.tryAcquire()) {
        metrics.suggestionsTotal.inc({ outcome: "skipped" });
        return null;
      }
      try {
        const res = await fetch(`${base}/v1/suggest`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ category, letter, answer }),
          signal: AbortSignal.timeout(SUGGEST_TIMEOUT_MS),
        });
        if (!res.ok) {
          // A validator older than the endpoint answers 404 or 405: no suggestions, same game.
          await res.body?.cancel().catch(() => {});
          metrics.suggestionsTotal.inc({ outcome: "failed" });
          return null;
        }
        const out = (await res.json()) as { suggestion?: unknown };
        const word = typeof out.suggestion === "string" && out.suggestion !== "" ? out.suggestion : null;
        metrics.suggestionsTotal.inc({ outcome: word ? "suggested" : "none" });
        return word;
      } catch (err) {
        metrics.suggestionsTotal.inc({ outcome: "failed" });
        log.warn({ err: String(err), category }, "no suggestion: the validator didn't answer");
        return null;
      } finally {
        limiter.release();
      }
    },

    // The round is about to start, and bots that miss a round only take an excused one.
    async words(category, letter, count) {
      const out = await call({
        path: "/v1/words",
        body: { category, letter, count },
        budgetMs: WORDS_BUDGET_MS,
        attempts: WORDS_ATTEMPTS,
        read: async (res) => ((await res.json()) as { words?: unknown }).words,
      });
      if (!out.ok) {
        // A validator older than the endpoint answers 404 or 405: the bots answer nothing.
        metrics.botWordLookupsTotal.inc({ outcome: "failed" });
        report(out, "no words for the bots", category);
        return [];
      }
      const words = Array.isArray(out.value)
        ? out.value.filter((w): w is string => typeof w === "string" && w !== "").slice(0, count)
        : [];
      metrics.botWordLookupsTotal.inc({ outcome: "ok" });
      return words;
    },

    async categories() {
      const t = now();
      if (cached && t - cached.at < CATEGORIES_TTL_MS) return cached.list;
      if (!cached && t - failedAt < CATEGORIES_RETRY_MS) throw lastError;
      // One request at a time: every room starting a round at once shares it.
      fetching ??= fetchCategories()
        .then((list) => {
          cached = { at: now(), list };
          return list;
        })
        .finally(() => {
          fetching = null;
        });
      try {
        return await fetching;
      } catch (err) {
        // A stale list beats no game: categories change only with a content load.
        if (cached) {
          log.warn({ err: String(err) }, "categories unavailable, using the cached list");
          return cached.list;
        }
        failedAt = now();
        lastError = err;
        throw err;
      }
    },
  };
}
