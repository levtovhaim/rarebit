// The validator client under load and failure (ADR 0128): calls in flight capped per pod, a bounded
// queue, retries with Retry-After and jitter inside the call's budget, and a circuit breaker that
// fails calls at once while the validator keeps failing, so a round still ends on time.
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { afterEach, describe, expect, it } from "vitest";
import { createLogger } from "../src/log.js";
import { createMetrics, type Metrics } from "../src/metrics.js";
import { createBreaker, createValidatorClient, type ValidatorClientOptions } from "../src/validator.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

const log = createLogger("error", "test");
const newMetrics = () =>
  createMetrics({
    roomsActive: async () => ({ private: 0, public: 0 }),
    queueLength: async () => 0,
    playersConnected: () => 0,
    draining: () => false,
  });

/** "hang": no answer at all; "stall": the headers and part of the body, then nothing. */
type Reply = { status: number; body?: unknown; delayMs?: number; headers?: Record<string, string> } | "hang" | "stall";
type Replies = Reply | ((n: number, body: string) => Reply);

interface Fake {
  url: string;
  /** Requests received, with the time each arrived. */
  arrivals: number[];
  /** Each request's body, in the order they arrived. */
  bodies: string[];
  /** The most requests the fake was serving at once. */
  peak: () => number;
  /** Replaces the reply for the requests from now on. */
  reply: (r: Replies) => void;
}

const servers: Server[] = [];
afterEach(async () => {
  await Promise.all(servers.splice(0).map((s) => new Promise<void>((r) => (s.closeAllConnections(), s.close(() => r())))));
});

/** A fake validator: every request gets the current reply (or the reply for its number and body). */
async function fake(initial: Replies): Promise<Fake> {
  let reply = initial;
  const arrivals: number[] = [];
  const bodies: string[] = [];
  let open = 0;
  let peak = 0;
  const server = createServer((req, res) => {
    const n = arrivals.length;
    arrivals.push(performance.now());
    open++;
    peak = Math.max(peak, open);
    res.on("close", () => open--);
    const chunks: Buffer[] = [];
    req.on("data", (c: Buffer) => chunks.push(c));
    req.on("end", () => {
      bodies[n] = Buffer.concat(chunks).toString();
      const r = typeof reply === "function" ? reply(n, bodies[n]) : reply;
      if (r === "hang") return;
      if (r === "stall") {
        res.writeHead(200, { "content-type": "application/json" });
        res.write('{"result":');
        return;
      }
      setTimeout(() => {
        res.writeHead(r.status, { "content-type": "application/json", ...r.headers });
        res.end(JSON.stringify(r.body ?? {}));
      }, r.delayMs ?? 0);
    });
  });
  servers.push(server);
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return {
    url: `http://127.0.0.1:${(server.address() as AddressInfo).port}`,
    arrivals,
    bodies,
    peak: () => peak,
    reply: (r) => void (reply = r),
  };
}

const VALID: Reply = { status: 200, body: { result: "valid", key: "ישראל" } };
const UNAVAILABLE = { result: "unavailable", key: "" };
const SHED: Reply = { status: 503, body: { error: "busy" }, headers: { "retry-after": "1" } };

async function value(metrics: Metrics, name: keyof Metrics, labels: Record<string, string> = {}): Promise<number> {
  const metric = metrics[name] as { get(): Promise<{ values: { labels: Record<string, unknown>; value: number }[] }> };
  const values = (await metric.get()).values;
  return values.find((v) => Object.entries(labels).every(([k, x]) => v.labels[k] === x))?.value ?? 0;
}

function client(url: string, metrics: Metrics, opts: ValidatorClientOptions = {}) {
  return createValidatorClient(url, log, metrics, opts);
}

const check = (c: ReturnType<typeof client>, answer = "ישראל") => c.validate("country", "י", answer);

/** For each request body, when its second request (its first retry) arrived. */
function retryTimes(v: Fake, since: number): number[] {
  const first = new Set<string>();
  const out: number[] = [];
  v.bodies.forEach((body, i) => {
    if (first.has(body)) out.push(v.arrivals[i]! - since);
    else first.add(body);
  });
  return out;
}

/** A clock the test moves by hand, for the breaker's cool-down. */
function manual() {
  let t = 0;
  return { clock: () => t, advance: (ms: number) => void (t += ms) };
}

describe("the validator client's limits", () => {
  it("keeps at most VALIDATOR_MAX_IN_FLIGHT calls in flight and queues the rest", async () => {
    const v = await fake({ ...VALID, delayMs: 100 });
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 4, maxQueued: 100 });
    const results = await Promise.all(Array.from({ length: 20 }, () => check(c)));
    expect(results.every((r) => r.result === "valid")).toBe(true);
    expect(v.peak()).toBe(4); // 20 calls, never more than 4 at the validator
    expect(v.arrivals).toHaveLength(20);
    expect(await value(m, "validatorInFlight")).toBe(0);
    expect(await value(m, "validatorQueued")).toBe(0);
  });

  it("refuses at once past VALIDATOR_MAX_QUEUED: those answers go to the vote", async () => {
    const v = await fake({ ...VALID, delayMs: 300 });
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 2, maxQueued: 3 });
    const started = performance.now();
    const timed = Array.from({ length: 10 }, () => check(c).then((r) => ({ r, ms: performance.now() - started })));
    const results = await Promise.all(timed);
    const refused = results.filter((x) => x.r.result === "unavailable");
    expect(refused).toHaveLength(5); // 2 in flight + 3 queued got through
    expect(refused.every((x) => x.ms < 100)).toBe(true); // refused at once, not after a wait
    expect(v.arrivals).toHaveLength(5);
    expect(await value(m, "validatorRefusedTotal", { reason: "queue_full" })).toBe(5);
  });

  it("waits for a slot only within the call's budget", async () => {
    const v = await fake("hang");
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 1, maxQueued: 10, budgetMs: 600 });
    const started = performance.now();
    const [first, second] = await Promise.all([check(c), check(c)]);
    expect([first, second]).toEqual([UNAVAILABLE, UNAVAILABLE]);
    expect(performance.now() - started).toBeLessThan(900); // the budget, not 3.5 s per attempt
    expect(v.arrivals).toHaveLength(1); // the second never got a slot
    expect(await value(m, "validatorRefusedTotal", { reason: "queue_timeout" })).toBe(1);
    expect(await value(m, "validatorInFlight")).toBe(0);
    expect(await value(m, "validatorQueued")).toBe(0);
  });

  it("gives the slot back when the body stalls after the headers", async () => {
    const v = await fake("stall");
    const m = newMetrics();
    const c = client(v.url, m, { budgetMs: 600 });
    const started = performance.now();
    expect(await check(c)).toEqual(UNAVAILABLE);
    expect(performance.now() - started).toBeLessThan(900);
    expect(v.arrivals).toHaveLength(1); // a timed-out attempt isn't repeated
    expect(await value(m, "validatorInFlight")).toBe(0);
  });
});

describe("retries", () => {
  it("tries a shed request again after Retry-After plus jitter, within the budget", async () => {
    const v = await fake((n) => (n < 2 ? SHED : VALID));
    const m = newMetrics();
    const c = client(v.url, m, { budgetMs: 4000, random: () => 0.5 });
    const started = performance.now();
    expect(await check(c)).toEqual({ result: "valid", key: "ישראל" });
    const [a, b, d] = v.arrivals as [number, number, number];
    // 1 s from Retry-After, plus half of the jitter window, which is half of Retry-After: 1.25 s each.
    expect(b - a).toBeGreaterThanOrEqual(1240);
    expect(b - a).toBeLessThan(1450);
    expect(d - b).toBeGreaterThanOrEqual(1240);
    expect(d - b).toBeLessThan(1450);
    expect(performance.now() - started).toBeLessThan(4000);
    expect(await value(m, "validatorRetriesTotal", { reason: "status" })).toBe(2);
  });

  it("spreads retries with jitter, so clients refused together don't come back together", async () => {
    // Each client's first request gets a 503, its second an answer; each client sends its own answer.
    const seen = new Set<string>();
    const v = await fake((_n, body) => (seen.has(body) ? VALID : (seen.add(body), { status: 503 })));
    const clients = Array.from({ length: 20 }, () => client(v.url, newMetrics()));
    const started = performance.now();
    await Promise.all(clients.map((c, i) => check(c, `ישראל${i}`)));
    const retries = retryTimes(v, started);
    expect(retries).toHaveLength(20);
    // Without Retry-After, each pause is drawn from [0, 100 ms): the retries spread over that window.
    expect(Math.max(...retries) - Math.min(...retries)).toBeGreaterThan(30);
    expect(Math.max(...retries)).toBeLessThan(400);

    // Shed with Retry-After: 1, each pause is drawn from [1 s, 1.5 s).
    seen.clear();
    const shedding = await fake((_n, body) => (seen.has(body) ? VALID : (seen.add(body), SHED)));
    const again = Array.from({ length: 20 }, () => client(shedding.url, newMetrics()));
    const restarted = performance.now();
    await Promise.all(again.map((c, i) => check(c, `ישראל${i}`)));
    const later = retryTimes(shedding, restarted);
    expect(later).toHaveLength(20);
    expect(Math.min(...later)).toBeGreaterThanOrEqual(990);
    expect(Math.max(...later)).toBeLessThan(1700);
    expect(Math.max(...later) - Math.min(...later)).toBeGreaterThan(150);
  });

  it("gives up at once when Retry-After doesn't fit the budget", async () => {
    const v = await fake({ status: 503, headers: { "retry-after": "5" } });
    const c = client(v.url, newMetrics(), { budgetMs: 4000 });
    const started = performance.now();
    expect(await check(c)).toEqual(UNAVAILABLE);
    expect(performance.now() - started).toBeLessThan(300);
    expect(v.arrivals).toHaveLength(1);
  });

  it("repeats a slow 503 only when it was shed, not when the validator's database didn't answer", async () => {
    // Budget 2.5 s: a fair time is 2.25 s, and 400 ms are gone when the 503 comes back.
    const dbSlow = await fake({ status: 503, body: { error: "unavailable" }, delayMs: 400 });
    expect(await check(client(dbSlow.url, newMetrics(), { budgetMs: 2500, random: () => 0 }))).toEqual(UNAVAILABLE);
    expect(dbSlow.arrivals).toHaveLength(1);

    const shed = await fake((n) => (n === 0 ? { ...SHED, delayMs: 400 } : VALID));
    expect((await check(client(shed.url, newMetrics(), { budgetMs: 2500, random: () => 0 }))).result).toBe("valid");
    expect(shed.arrivals).toHaveLength(2);
  });

  it("repeats a connection error, but never a timed-out attempt", async () => {
    const v = await fake("hang");
    const m = newMetrics();
    const c = client(v.url, m, { budgetMs: 1000 });
    expect(await check(c)).toEqual(UNAVAILABLE);
    expect(v.arrivals).toHaveLength(1);
    expect(await value(m, "validatorInFlight")).toBe(0);
    // Nothing listens on port 1: a connection error, tried three times.
    const down = client("http://127.0.0.1:1", m, { budgetMs: 4000, random: () => 0 });
    expect(await check(down)).toEqual(UNAVAILABLE);
    expect(await value(m, "validatorRetriesTotal", { reason: "connection" })).toBe(2);
    expect(await value(m, "validatorInFlight")).toBe(0);
  });
});

describe("the circuit breaker", () => {
  it("opens after failed calls in a row, fails calls at once, and closes after one good probe", async () => {
    const v = await fake({ status: 500 });
    const m = newMetrics();
    const t = manual();
    const c = client(v.url, m, { breakerFailures: 3, breakerCooldownMs: 5000, clock: t.clock });
    for (let i = 0; i < 3; i++) expect(await check(c)).toEqual(UNAVAILABLE);
    expect(v.arrivals).toHaveLength(3);
    expect(await value(m, "validatorCircuitOpen")).toBe(1);
    expect(await value(m, "validatorCircuitOpenedTotal")).toBe(1);

    // Open: no request at all.
    expect(await check(c)).toEqual(UNAVAILABLE);
    expect(v.arrivals).toHaveLength(3);
    expect(await value(m, "validatorRefusedTotal", { reason: "circuit_open" })).toBe(1);

    // After the cool-down, one probe; the calls beside it still fail at once.
    v.reply({ ...VALID, delayMs: 200 });
    t.advance(5000);
    const [probe, beside] = await Promise.all([check(c), check(c)]);
    expect(probe.result).toBe("valid");
    expect(beside).toEqual(UNAVAILABLE);
    expect(v.arrivals).toHaveLength(4);
    expect(await value(m, "validatorCircuitOpen")).toBe(0);

    // Closed again: calls go through.
    expect((await check(c)).result).toBe("valid");
    expect(v.arrivals).toHaveLength(5);
  });

  it("opens again when the probe fails", async () => {
    const v = await fake({ status: 500 });
    const m = newMetrics();
    const t = manual();
    const c = client(v.url, m, { breakerFailures: 2, breakerCooldownMs: 1000, clock: t.clock });
    await check(c);
    await check(c);
    t.advance(1000);
    await check(c); // the probe: another 500
    expect(v.arrivals).toHaveLength(3);
    await check(c);
    expect(v.arrivals).toHaveLength(3); // open again, for another cool-down
    expect(await value(m, "validatorCircuitOpen")).toBe(1);
  });

  it("hands the probe to the next call when the probe never reached the validator", () => {
    const t = manual();
    const b = createBreaker(1, 1000, t.clock, newMetrics(), log);
    b.failure(b.allow()!);
    expect(b.allow()).toBeNull(); // open
    t.advance(1000);
    const probe = b.allow();
    expect(probe).toEqual({ probe: true });
    expect(b.allow()).toBeNull(); // one probe at a time
    b.abandon(probe!); // say it got no slot in time
    const next = b.allow();
    expect(next).toEqual({ probe: true });
    b.success(next!);
    expect(b.closed()).toBe(true);
  });

  it("stops the calls waiting in line once it opens", async () => {
    const v = await fake({ status: 500, delayMs: 200 });
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 1, maxQueued: 10, breakerFailures: 1 });
    const started = performance.now();
    const results = await Promise.all(Array.from({ length: 5 }, () => check(c)));
    expect(results.every((r) => r.result === "unavailable")).toBe(true);
    expect(performance.now() - started).toBeLessThan(400); // not 5 × 200 ms
    expect(v.arrivals).toHaveLength(1); // the 4 in line never reached the validator
    expect(await value(m, "validatorRefusedTotal", { reason: "circuit_open" })).toBe(4);
    expect(await value(m, "validatorQueued")).toBe(0);
  });

  it("doesn't count a timeout that this pod's queue caused", async () => {
    // One slot, budget 1 s (a fair attempt: 750 ms). The second call waits 500 ms for the slot.
    const v = await fake((n) => (n === 0 ? { ...VALID, delayMs: 500 } : "hang"));
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 1, maxQueued: 10, budgetMs: 1000, breakerFailures: 1 });
    const [first, second] = await Promise.all([check(c), check(c)]);
    expect(first.result).toBe("valid");
    expect(second).toEqual(UNAVAILABLE); // timed out after about 500 ms, short of a fair time
    expect(await value(m, "validatorCircuitOpen")).toBe(0);

    expect(await check(c)).toEqual(UNAVAILABLE); // alone: the whole second, and still no answer
    expect(await value(m, "validatorCircuitOpen")).toBe(1);
  });

  it("moves neither way on a 4xx: it's an answer, but says nothing about the database", async () => {
    const v = await fake((n) => (n === 1 ? { status: 400, body: { error: "bad_letter" } } : { status: 500 }));
    const m = newMetrics();
    const c = client(v.url, m, { breakerFailures: 2 });
    await check(c); // 500: one failure
    await check(c); // 400: no news
    expect(await value(m, "validatorCircuitOpen")).toBe(0);
    await check(c); // 500: the second failure in a row
    expect(await value(m, "validatorCircuitOpen")).toBe(1);

    const bad = await fake({ status: 400, body: { error: "bad_letter" } });
    const c2 = client(bad.url, newMetrics(), { breakerFailures: 2 });
    for (let i = 0; i < 5; i++) await check(c2);
    expect(bad.arrivals).toHaveLength(5);
  });

  it("never lets suggestions open it, and skips them while it's open", async () => {
    const v = await fake({ status: 503, body: { error: "busy" } });
    const m = newMetrics();
    const t = manual();
    const c = client(v.url, m, { breakerFailures: 2, clock: t.clock });
    for (let i = 0; i < 5; i++) expect(await c.suggest("country", "נ", "נורבגיה")).toBeNull();
    expect(await value(m, "validatorCircuitOpen")).toBe(0); // the validator caps suggestions on its own

    v.reply({ status: 500 });
    await check(c);
    await check(c);
    expect(await value(m, "validatorCircuitOpen")).toBe(1);
    const before = v.arrivals.length;
    expect(await c.suggest("country", "נ", "נורבגיה")).toBeNull();
    expect(v.arrivals).toHaveLength(before);
    expect(await value(m, "suggestionsTotal", { outcome: "skipped" })).toBe(1);
  });

  it("gives bots no words while it's open, without asking", async () => {
    const v = await fake({ status: 500 });
    const t = manual();
    const c = client(v.url, newMetrics(), { breakerFailures: 1, clock: t.clock });
    await check(c);
    expect(await c.words("country", "נ", 3)).toEqual([]);
    expect(v.arrivals).toHaveLength(1);
  });
});

describe("suggestions", () => {
  it("never wait for a slot: with none free, no lookup", async () => {
    const v = await fake({ ...VALID, delayMs: 300 });
    const m = newMetrics();
    const c = client(v.url, m, { maxInFlight: 1 });
    const answer = check(c); // takes the only slot
    const started = performance.now();
    expect(await c.suggest("country", "נ", "נורבגיה")).toBeNull();
    expect(performance.now() - started).toBeLessThan(50);
    await answer;
    expect(v.arrivals).toHaveLength(1);
    expect(await value(m, "suggestionsTotal", { outcome: "skipped" })).toBe(1);
    // A skipped suggestion isn't an answer turned away: the refused counter stays for those.
    expect(await value(m, "validatorRefusedTotal", { reason: "queue_full" })).toBe(0);
  });
});

describe("a round with a validator in trouble", () => {
  it("still ends on time: its answers go to the vote within the budget, then at once while the breaker is open", async () => {
    const v = await fake("hang");
    const m = newMetrics();
    const real = client(v.url, m, { budgetMs: 1000, breakerFailures: 2 });
    const h = engineHarness({ MAX_ROUNDS: "3" }, { validate: real.validate });
    const { code, host, guest } = await privateRoom(h);
    await h.engine.start(code, host.player.id);

    // Round 1: the validator never answers. The round's evaluation waits the budget, not more.
    expect((await h.next(code)).phase).toBe("round");
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "ארגנטינה");
    let started = performance.now();
    let room = await h.next(code);
    expect(performance.now() - started).toBeLessThan(1500);
    expect(room.phase).toBe("voting");
    expect(room.pending?.filter((p) => p.unchecked)).toHaveLength(2);
    expect(v.arrivals).toHaveLength(2);
    expect(await value(m, "validatorCircuitOpen")).toBe(1); // two timeouts in a row
    expect(await value(m, "validatorInFlight")).toBe(0);

    // Round 2: the breaker is open, so the answers go to the vote at once, without a request.
    await h.next(code); // the vote ends
    expect((await h.next(code)).phase).toBe("round"); // after the results
    await h.engine.answer(code, host.player.id, 2, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 2, "ארגנטינה");
    started = performance.now();
    room = await h.next(code);
    expect(performance.now() - started).toBeLessThan(100);
    expect(room.phase).toBe("voting");
    expect(v.arrivals).toHaveLength(2);
  });
});
