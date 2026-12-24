// Game ↔ Redis, with several game servers as pods against one Redis (make game-integration starts
// a throwaway Redis and sets TEST_REDIS_URL). Without it, a CI run fails and a local one skips (redisSuite).
import { get as httpGet } from "node:http";
import { createClient } from "redis";
import { io as connect, type Socket } from "socket.io-client";
import { afterEach, beforeEach, expect, it } from "vitest";
import { createStore, type Redis } from "../src/store.js";
import { call, client, next, REDIS_URL, redisSuite, startPod, testConfig, type Pod, type Reply } from "./helpers.js";

// Tests in a file run one after another, which these need: they share one Redis.
const run = redisSuite();
const sleep = (ms: number) => new Promise((r) => setTimeout(r, Math.max(0, ms)));

/** Waits for `check` to hold, for up to 3 s. */
async function until(check: () => Promise<boolean>): Promise<void> {
  for (let i = 0; i < 30; i++) {
    if (await check()) return;
    await sleep(100);
  }
  throw new Error("condition not met within 3 s");
}

run("the game against Redis", { timeout: 60_000 }, () => {
  const redis = createClient({ url: REDIS_URL, RESP: 2 });
  let pods: Pod[] = [];
  let sockets: Socket[] = [];

  beforeEach(async () => {
    if (!redis.isOpen) await redis.connect();
    await redis.flushDb();
  });

  afterEach(async () => {
    for (const s of sockets) s.disconnect();
    await Promise.allSettled(pods.map((p) => p.server.close()));
    pods = [];
    sockets = [];
  });

  async function pod(name: string, config = testConfig(), rng?: () => number) {
    const p = await startPod(name, config, rng);
    pods.push(p);
    return p;
  }

  async function player(p: Pod, auth?: Record<string, unknown>) {
    const s = await client(p, auth);
    sockets.push(s);
    return s;
  }

  /** A private room: the host on one pod, the guest on another. */
  async function privateRoom(hostPod: Pod, guestPod: Pod) {
    const host = await player(hostPod);
    const guest = await player(guestPod);
    const created = await call(host, "room:create", { nickname: "דני" });
    expect(created).toMatchObject({ ok: true, state: { phase: "lobby" } });
    const joined = await call(guest, "room:join", { roomCode: created.roomCode, nickname: "רותי" });
    expect(joined.ok).toBe(true);
    return { host, guest, created, joined };
  }

  it("plays a whole private game with the players on two pods", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const { host, guest, created, joined } = await privateRoom(a, b);

    // Round 1: both pods' players get it, whichever pod's sweeper started it.
    const starts = [next(host, "round:start"), next(guest, "round:start")];
    expect((await call(guest, "game:start")).error).toBe("not_host");
    expect((await call(host, "game:start")).ok).toBe(true);
    const [r1, r1guest] = await Promise.all(starts);
    expect(r1).toMatchObject({ round: 1, letter: "א", category: { id: "country", name: "ארץ" } });
    expect(r1guest.round).toBe(1);
    expect(r1.deadline - r1.serverNow).toBeGreaterThan(2000);

    // The same answer in two spellings shares the points.
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);
    expect((await call(guest, "answer:submit", { round: 1, answer: "אסטריה" })).ok).toBe(true);
    const res1 = await next(guest, "round:results");
    const points = (r: any) => Object.fromEntries(r.answers.map((x: any) => [x.playerId, x.points]));
    expect(points(res1)).toEqual({ [created.playerId]: 5, [joined.playerId]: 5 });
    expect((await call(host, "answer:submit", { round: 1, answer: "late" })).error).toBe("not_accepting");

    // Round 2: a unique answer, and no answer (a strike). Then the game ends.
    const r2 = await next(host, "round:start");
    expect(r2.round).toBe(2);
    await call(host, "answer:submit", { round: 2, answer: "ארגנטינה" });
    // The last round's results get their own pause (ADR 0121), on both pods, before the end.
    const lastResults = next(guest, "room:state", (s) => s.phase === "results" && s.round === 2);
    const ended = next(guest, "game:end");
    const res2 = await next(host, "round:results");
    expect(points(res2)).toEqual({ [created.playerId]: 10, [joined.playerId]: 0 });
    expect(await lastResults).toMatchObject({ lastResults: { round: 2 }, winners: null });
    const end = await ended;
    expect(end.winners).toEqual([created.playerId]);
    expect(end.standings.map((s: any) => [s.score, s.strikes])).toEqual([
      [15, 0],
      [5, 1],
    ]);

    // Every scored answer went to the stream for the data pipeline, with its id, its fields in order (ADR 0148).
    const entries = (await redis.xRange("rb:answers", "-", "+")) ?? [];
    expect(entries).toHaveLength(4);
    expect(entries[0]?.message).toMatchObject({ room: created.roomCode, round: "1", category: "country", letter: "א" });
    expect(Object.keys(entries[0]!.message)).toEqual(["answer_id", "room", "room_type", "round", "category", "letter", "player", "answer", "verdict", "points", "at", "key"]);
    expect(entries.map((e) => e.message.answer_id).sort()).toEqual(
      [1, 2].flatMap((round) => [created.playerId, joined.playerId].map((id) => `${created.roomCode}:${round}:${id}`)).sort(),
    );
  });

  // ADR 0148: a round's answer events are written by the script that writes its result, so with a write that
  // lands and with no other; a stream that refuses them doesn't hold the round up.
  it("writes answer events only with a room write that lands, and writes the room when the stream refuses them", async () => {
    const a = await pod("a");
    const { created } = await privateRoom(a, a);
    const code = created.roomCode;
    const errors: string[] = [];
    const store = createStore(redis as unknown as Redis, { roomTtlSeconds: 60, lobbyTtlSeconds: 60, onError: (err) => errors.push(String(err)) });
    const entry = (tag: string) => ({ answer_id: `${code}:9:${tag}`, room: code, answer: "אוסטריה" });

    // Two writers change the same room at once, each with its entry: one write lands, and only its entry is there.
    const writes = await Promise.all(
      ["one", "two"].map((tag, i) => store.updateRoom(code, (r) => (r.startRetries === 0 ? { ...r, startRetries: i + 1 } : null), () => [entry(tag)])),
    );
    const landed = writes.findIndex((w) => w !== null);
    expect(writes.filter((w) => w !== null)).toHaveLength(1);
    expect(JSON.parse((await redis.get(`rb:room:${code}`))!).startRetries).toBe(landed + 1);
    expect(((await redis.xRange("rb:answers", "-", "+")) ?? []).map((e) => e.message)).toEqual([entry(["one", "two"][landed]!)]);
    expect(errors).toEqual([]);

    // A stream key that isn't a stream: the room is written all the same, and the refusal is reported.
    await redis.set("rb:answers", "not a stream");
    const written = await store.updateRoom(code, (r) => ({ ...r, startRetries: 7 }), () => [entry("three")]);
    expect(written?.startRetries).toBe(7);
    expect(JSON.parse((await redis.get(`rb:room:${code}`))!).startRetries).toBe(7);
    expect(errors).toHaveLength(1);
    expect(errors[0]).toContain("WRONGTYPE");
  });

  // ADR 0163: a claim whose reply never came may have taken the lease anyway. Giving it back returns the room's real
  // deadline, and touches nothing when the lease is another pod's.
  it("gives back a lease the pod holds after a claim without a reply, and leaves another pod's alone", async () => {
    const store = createStore(redis as unknown as Redis, { roomTtlSeconds: 60, lobbyTtlSeconds: 60, onError: () => {} });
    await redis.set("rb:room:LEASE1", JSON.stringify({ code: "LEASE1", deadline: 1000 }));
    await redis.zAdd("rb:deadlines", { score: 1000, value: "LEASE1" });
    expect(await store.claim("LEASE1", "a", 15_000, 2000)).toBe(true);
    expect(await redis.zScore("rb:deadlines", "LEASE1")).toBe(17_000);

    await store.unclaim("LEASE1", "b");
    expect(await redis.get("rb:lease:LEASE1")).toBe("a");
    expect(await redis.zScore("rb:deadlines", "LEASE1")).toBe(17_000);

    await store.unclaim("LEASE1", "a");
    expect(await redis.get("rb:lease:LEASE1")).toBeNull();
    expect(await redis.zScore("rb:deadlines", "LEASE1")).toBe(1000);

    // A room that's gone meanwhile leaves the deadline set.
    expect(await store.claim("LEASE1", "a", 15_000, 2000)).toBe(true);
    await redis.del("rb:room:LEASE1");
    await store.unclaim("LEASE1", "a");
    expect(await redis.zScore("rb:deadlines", "LEASE1")).toBeNull();
  });

  // ADR 0140: the canary's connections say { synthetic: true } in the handshake. Their game is played like any other,
  // across pods, and kept out of the answers stream, the players' counters and the active rooms.
  it("plays the synthetic canary's game like any other, and keeps it out of the players' figures", async () => {
    const [a, b] = [await pod("a", testConfig({ MAX_ROUNDS: "1" })), await pod("b", testConfig({ MAX_ROUNDS: "1" }))];
    const [host, guest] = [await player(a, { synthetic: true }), await player(b, { synthetic: true })];
    expect(await call(host, "quickplay:join", { nickname: "דני" })).toMatchObject({ ok: false, error: "not_allowed" });
    const created = await call(host, "room:create", { nickname: "דני" });
    expect(created.ok).toBe(true);
    expect((await call(guest, "room:join", { roomCode: created.roomCode, nickname: "רותי" })).ok).toBe(true);
    const start = next(host, "round:start");
    expect((await call(host, "game:start")).ok).toBe(true);
    await start;
    const ended = next(guest, "game:end", () => true, 20_000);
    expect((await call(host, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);
    expect((await call(guest, "answer:submit", { round: 1, answer: "ארגנטינה" })).ok).toBe(true);
    const results = await next(guest, "round:results");
    expect(results.answers.map((l: any) => l.points).sort()).toEqual([10, 10]);
    expect((await ended).winners).toHaveLength(2);

    expect(JSON.parse((await redis.get(`rb:room:${created.roomCode}`))!)).toMatchObject({ synthetic: true });
    expect(await redis.xLen("rb:answers")).toBe(0);
    expect(await redis.zCard("rb:rooms:private")).toBe(0);
    const metrics = (await Promise.all([a, b].map(async (p) => (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text()))).join("\n");
    const total = (name: string) =>
      metrics.split("\n").filter((l) => l.startsWith(name + " ") || l.startsWith(name + "{")).reduce((n, l) => n + Number(l.split(" ").at(-1)), 0);
    expect(total("game_synthetic_rooms_total")).toBe(1);
    expect(total("game_synthetic_rounds_total")).toBe(1);
    expect(total("game_rounds_total")).toBe(0);
    expect(total("game_answers_total")).toBe(0);
    expect(total("game_answer_ack_seconds_count")).toBe(0);
  });

  it("moves the players to a new game together when they ask at once from two pods (ADR 0123)", async () => {
    const [a, b] = [await pod("a", testConfig({ MAX_ROUNDS: "1" })), await pod("b", testConfig({ MAX_ROUNDS: "1" }))];
    const { host, guest, created, joined } = await privateRoom(a, b);
    const ended = next(guest, "room:state", (s) => s.phase === "ended", 15_000);
    await call(host, "game:start");
    await ended;

    const [h, g] = await Promise.all([call(host, "room:rematch"), call(guest, "room:rematch")]);
    expect(h).toMatchObject({ ok: true, state: { phase: "lobby", type: "private" } });
    expect(g.ok).toBe(true);
    expect(g.roomCode).toBe(h.roomCode);
    expect(h.roomCode).not.toBe(created.roomCode);
    // One new room, with both of them, hosted by whoever asked first; the ended room records the move.
    const room = JSON.parse((await redis.get(`rb:room:${h.roomCode}`))!);
    expect(room.players.map((p: any) => p.id).sort()).toEqual([h.playerId, g.playerId].sort());
    expect([h.playerId, g.playerId]).toContain(room.hostId);
    const old = JSON.parse((await redis.get(`rb:room:${created.roomCode}`))!);
    expect(old.rematch.code).toBe(h.roomCode);
    expect(Object.keys(old.rematch.moved).sort()).toEqual([created.playerId, joined.playerId].sort());
    const rooms = await redis.keys("rb:room:??????");
    expect(rooms.sort()).toEqual([`rb:room:${created.roomCode}`, `rb:room:${h.roomCode}`].sort());

    // Each socket is now in the new room: the host's start reaches both, on both pods.
    const hostSocket = room.hostId === h.playerId ? host : guest;
    const started = Promise.all([next(host, "round:start"), next(guest, "round:start")]);
    expect((await call(hostSocket, "game:start")).ok).toBe(true);
    const [r1, r2] = await started;
    expect(r1.round).toBe(1);
    expect(r2.round).toBe(1);
    // Asking again from the new room isn't a rematch: its game hasn't ended.
    expect((await call(host, "room:rematch")).error).toBe("not_allowed");
  });

  it("keeps the game going when the pod that was running it shuts down", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const { host, guest, created, joined } = await privateRoom(a, a);
    const started = next(host, "round:start");
    await call(host, "game:start");
    await started;
    // The answer is acknowledged as the game stored it (ADR 0122).
    expect(await call(host, "answer:submit", { round: 1, answer: "  אוסטריה " })).toEqual({ ok: true, answer: "אוסטריה" });

    // Pod a dies with both players on it; they reconnect to pod b and resume from Redis.
    const dropped = new Promise((resolve) => (host.connected ? host.once("disconnect", resolve) : resolve(null)));
    await a.server.close();
    pods = pods.filter((p) => p !== a);
    await dropped;
    const host2 = await player(b);
    const guest2 = await player(b);
    const resumed = await call(host2, "room:resume", { roomCode: created.roomCode, playerId: created.playerId, token: created.token });
    // Pod b hands back the answer locked in on pod a, so the reloaded screen shows it again.
    expect(resumed).toMatchObject({ ok: true, state: { phase: "round", round: 1 }, myAnswer: { round: 1, answer: "אוסטריה" } });
    expect((await call(guest2, "room:resume", { roomCode: created.roomCode, playerId: joined.playerId, token: "x".repeat(32) })).error).toBe("bad_token");
    const guestBack = await call(guest2, "room:resume", { roomCode: created.roomCode, playerId: joined.playerId, token: joined.token });
    expect(guestBack).toMatchObject({ ok: true, myAnswer: null }); // the guest hadn't answered
    expect(await call(host2, "room:sync")).toMatchObject({ ok: true, myAnswer: { round: 1, answer: "אוסטריה" } });

    // Pod b's sweeper finishes the round the dead pod started, with the answer sent before it died.
    const results = await next(guest2, "round:results");
    expect(results.round).toBe(1);
    expect(results.answers.find((x: any) => x.playerId === created.playerId).points).toBe(10);
    void guest;
  });

  it("finishes a game with bots when the pod that started its round dies mid-round (ADR 0127)", async () => {
    // No bot misses (rng 0), so the bots' answers are known: the two list words and one empty.
    const a = await pod("a", testConfig(), () => 0);
    const me = await player(a);
    const joined = await call(me, "quickplay:join", { nickname: "דני" });
    expect(joined.ok).toBe(true);
    const started = next(me, "round:start");
    const filled = next(me, "room:state", (s) => s.players.length === 4);
    expect(await call(me, "quickplay:bots")).toEqual({ ok: true });
    const state = await filled;
    const bots = state.players.filter((p: any) => p.bot).map((p: any) => p.id);
    expect(bots).toHaveLength(3);
    expect(state.players.find((p: any) => p.id === joined.playerId).bot).toBe(false);
    expect((await started).round).toBe(1); // started by pod a, the only pod: it decided the bots' answers
    // A bot's seat can't be taken over.
    expect((await call(await player(a), "room:resume", { roomCode: joined.roomCode, playerId: bots[0], token: "x".repeat(32) })).error).toBe("bad_token");
    expect(await call(me, "answer:submit", { round: 1, answer: "ארגנטינה" })).toMatchObject({ ok: true });

    // Pod b comes up, then pod a dies mid-round; the player resumes on b.
    const b = await pod("b");
    const dropped = new Promise((resolve) => (me.connected ? me.once("disconnect", resolve) : resolve(null)));
    await a.server.close();
    pods = pods.filter((p) => p !== a);
    await dropped;
    const back = await player(b);
    const resumed = await call(back, "room:resume", { roomCode: joined.roomCode, playerId: joined.playerId, token: joined.token });
    expect(resumed).toMatchObject({ ok: true, state: { phase: "round", round: 1 } });

    // Pod b's sweeper evaluates the round with the answers pod a planned for the bots.
    const results = await next(back, "round:results");
    const lines = new Map(results.answers.map((l: any) => [l.playerId, l]));
    expect(lines.get(joined.playerId)).toMatchObject({ answer: "ארגנטינה", points: 5 }); // a bot said it too
    const botLines = bots.map((id: string) => lines.get(id));
    expect(botLines.map((l: any) => l.answer).sort()).toEqual(["", "אוסטריה", "ארגנטינה"]);
    expect(botLines.filter((l: any) => l.verdict === "valid")).toHaveLength(2);

    // And plays on to the end without pod a.
    const end = await next(back, "game:end", () => true, 20_000);
    expect(end.standings).toHaveLength(4);
    // Only the player's answers reached the answers stream.
    const entries = (await redis.xRange("rb:answers", "-", "+")) ?? [];
    expect(entries.length).toBeGreaterThan(0);
    expect(entries.every((e) => e.message.player === joined.playerId)).toBe(true);
  });

  it("plays on without a player who left on another pod, scored by the other pod's sweeper (ADR 0131)", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const { host, guest, created, joined } = await privateRoom(a, b);
    const third = await player(a);
    const thirdJoined = await call(third, "room:join", { roomCode: created.roomCode, nickname: "נועה" });
    expect(thirdJoined.ok).toBe(true);
    const started = next(host, "round:start");
    await call(host, "game:start");
    await started;
    await call(host, "answer:submit", { round: 1, answer: "אוסטריה" });
    await call(guest, "answer:submit", { round: 1, answer: "אוסטריה" }); // would share the host's points
    await call(third, "answer:submit", { round: 1, answer: "ארגנטינה" });

    // The guest leaves on pod b; pod a's players see it, and the seat's token is gone from Redis.
    const seen = next(host, "room:state", (s) => s.players.some((p: any) => p.id === joined.playerId && p.left));
    expect(await call(guest, "room:leave")).toEqual({ ok: true });
    await seen;
    expect(Number(await redis.hExists(`rb:room:${created.roomCode}:t`, joined.playerId))).toBe(0);
    const metrics = await (await fetch(`http://127.0.0.1:${b.port}/metrics`)).text();
    expect(metrics).toContain('game_leaves_total{when="game"} 1');
    const again = await player(a);
    expect((await call(again, "room:resume", { roomCode: created.roomCode, playerId: joined.playerId, token: joined.token })).error).toBe("bad_token");

    // Pod b goes away: only pod a's sweeper is left to score the round, without the guest.
    await b.server.close();
    pods = pods.filter((p) => p !== b);
    const results = await next(host, "round:results");
    expect(results.answers.map((l: any) => l.playerId).sort()).toEqual([created.playerId, thirdJoined.playerId].sort());
    expect(results.answers.find((l: any) => l.playerId === created.playerId).points).toBe(10);

    // Round 2 and the end: the guest ranks last, tagged as left, and can't win.
    await next(host, "round:start");
    await call(host, "answer:submit", { round: 2, answer: "ארגנטינה" });
    const end = await next(host, "game:end", () => true, 15_000);
    expect(end.winners).toEqual([created.playerId]);
    expect(end.standings.map((s: any) => [s.id, s.left])).toEqual([
      [created.playerId, false],
      [thirdJoined.playerId, false],
      [joined.playerId, true],
    ]);
  });

  it("ends a game with bots, and removes its room, when its last player leaves (ADR 0131)", async () => {
    const a = await pod("a", testConfig(), () => 0);
    const me = await player(a);
    const joined = await call(me, "quickplay:join", { nickname: "דני" });
    const started = next(me, "round:start");
    expect(await call(me, "quickplay:bots")).toEqual({ ok: true });
    await started;
    expect(await call(me, "room:leave")).toEqual({ ok: true });
    expect(await redis.exists(`rb:room:${joined.roomCode}`)).toBe(0);
    expect(await redis.exists(`rb:room:${joined.roomCode}:t`)).toBe(0);
    expect(await redis.zScore("rb:deadlines", joined.roomCode)).toBeNull();
    // A new player isn't matched into it.
    const other = await player(a);
    const fresh = await call(other, "quickplay:join", { nickname: "רותי" });
    expect(fresh.roomCode).not.toBe(joined.roomCode);
  });

  it("sends an unknown answer to the room vote", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const { host, guest, created, joined } = await privateRoom(a, b);
    const started = next(host, "round:start");
    await call(host, "game:start");
    await started;
    await call(host, "answer:submit", { round: 1, answer: "אטלנטיס" });
    await call(guest, "answer:submit", { round: 1, answer: "אוסטריה" });

    const vote = await next(guest, "vote:start");
    expect(vote.items).toEqual([{ playerId: created.playerId, nickname: "דני", answer: "אטלנטיס" }]);
    expect((await call(host, "vote:cast", { round: 1, playerId: created.playerId, accept: true })).error).toBe("not_allowed");
    expect((await call(guest, "vote:cast", { round: 1, playerId: created.playerId, accept: true })).ok).toBe(true);

    const results = await next(host, "round:results");
    const line = (id: string) => results.answers.find((x: any) => x.playerId === id);
    expect(line(created.playerId)).toMatchObject({ verdict: "unknown", final: "valid", points: 10, votes: { yes: 1, no: 0 } });
    expect(line(joined.playerId)).toMatchObject({ verdict: "valid", points: 10 });
    expect(line(joined.playerId)).not.toHaveProperty("votes");
  });

  /** A socket on `p` whose address, behind one trusted proxy, is `address`. */
  async function behindProxy(p: Pod, address: string) {
    const s = connect(`http://127.0.0.1:${p.port}`, { transports: ["websocket"], reconnection: false, forceNew: true, extraHeaders: { "x-forwarded-for": address } });
    sockets.push(s);
    await new Promise<void>((resolve, reject) => {
      s.once("connect", () => resolve());
      s.once("connect_error", reject);
    });
    return s;
  }

  /**
   * A quick-play game of five on two pods, all behind one address (one home's network), at the vote on the first
   * one's answer. The vote has 20 seconds, more than next() waits: results within that wait mean it ended early.
   */
  async function voteOnOneNetwork() {
    const config = testConfig({ TRUSTED_PROXY_HOPS: "1", QUICKPLAY_MIN_PLAYERS: "5", VOTE_SECONDS: "20" });
    const [a, b] = [await pod("a", config), await pod("b", config)];
    const seats: Socket[] = [];
    for (const p of [a, b, a, b, a]) seats.push(await behindProxy(p, "203.0.113.1"));
    const started = Promise.all(seats.map((s) => next(s, "round:start")));
    const joined: Reply[] = [];
    for (const [i, s] of seats.entries()) joined.push(await call(s, "quickplay:join", { nickname: ["דני", "רותי", "נועה", "גיל", "טל"][i]! }));
    const code: string = joined[0]!.roomCode;
    expect(joined.every((j) => j.ok && j.roomCode === code), JSON.stringify(joined)).toBe(true);
    await started;

    const ids: string[] = joined.map((j) => j.playerId);
    const voting = next(seats[1]!, "vote:start");
    expect((await call(seats[0]!, "answer:submit", { round: 1, answer: "אטלנטיס" })).ok).toBe(true);
    for (const s of seats.slice(1)) expect((await call(s, "answer:submit", { round: 1, answer: "אוסטריה" })).ok).toBe(true);
    expect((await voting).items).toEqual([expect.objectContaining({ playerId: ids[0] })]);
    const results = next(seats[0]!, "round:results").then((r) => r.answers.find((x: any) => x.playerId === ids[0]));
    results.catch(() => {}); // awaited later: a timeout is reported there
    const vote = (i: number, accept: boolean) => call(seats[i]!, "vote:cast", { round: 1, playerId: ids[0], accept });
    return { code, ids, tokens: joined.map((j) => j.token as string), seats, vote, results, votesKey: `rb:room:${code}:v:1` };
  }

  it("counts every quick-play vote, all from one address, and ends when the last two land at once on two pods", async () => {
    const g = await voteOnOneNetwork();
    expect(await g.vote(1, true)).toEqual({ ok: true });
    expect(await g.vote(2, false)).toEqual({ ok: true });
    expect(await Promise.all([g.vote(3, true), g.vote(4, true)])).toEqual([{ ok: true }, { ok: true }]);
    expect(await redis.hGetAll(g.votesKey)).toEqual({
      [`${g.ids[0]}:${g.ids[1]}`]: "1",
      [`${g.ids[0]}:${g.ids[2]}`]: "0",
      [`${g.ids[0]}:${g.ids[3]}`]: "1",
      [`${g.ids[0]}:${g.ids[4]}`]: "1",
    });
    expect(await g.results).toMatchObject({ verdict: "unknown", final: "valid", votes: { yes: 3, no: 1 } });

    // Nothing the room keeps holds an address, or a hash of one.
    const keys = await redis.keys(`rb:room:${g.code}*`);
    expect(keys.map((k) => k.replace(`rb:room:${g.code}`, "")).sort()).toEqual(["", ":a:1", ":t", ":v:1"]);
    for (const key of keys) {
      const value = key === `rb:room:${g.code}` ? await redis.get(key) : JSON.stringify(await redis.hGetAll(key));
      expect(`${key} ${value}`).not.toContain("203.0.113");
    }
  });

  it("counts votes an older pod wrote during a rollout, and a vote changed on a new one once", async () => {
    const g = await voteOnOneNetwork();
    // "<owner>:<voter>:<address hash>", as a pod from before ADR 0193 writes them in quick play.
    const old = (i: number) => `${g.ids[0]}:${g.ids[i]}:0123456789abcdef0123456789abcdef`;
    await redis.hSet(g.votesKey, { [old(1)]: "0", [old(2)]: "1" });
    expect(await g.vote(1, true)).toEqual({ ok: true }); // changes the vote the older pod took
    expect(await redis.hGetAll(g.votesKey)).toEqual({ [`${g.ids[0]}:${g.ids[1]}`]: "1", [old(2)]: "1" });
    expect(await g.vote(3, false)).toEqual({ ok: true });
    expect(await g.vote(4, true)).toEqual({ ok: true }); // the last one: the older pod's vote is one of the four
    expect(await g.results).toMatchObject({ final: "valid", votes: { yes: 3, no: 1 } });
  });

  it("ends the vote a moment after the last player it waits for drops", async () => {
    const g = await voteOnOneNetwork();
    for (const i of [1, 2, 3]) expect(await g.vote(i, true)).toEqual({ ok: true });
    g.seats[4]!.disconnect();
    expect(await g.results).toMatchObject({ final: "valid", votes: { yes: 3, no: 0 } });
  });

  it("lets a player who dropped come back in time and vote", async () => {
    const g = await voteOnOneNetwork();
    for (const i of [1, 2, 3]) expect(await g.vote(i, i === 1)).toEqual({ ok: true });
    const soon = next(g.seats[0]!, "room:state", (s) => s.phase === "voting" && s.deadline - s.serverNow <= 5_000);
    g.seats[4]!.disconnect();
    await soon;
    const back = await behindProxy(pods[0]!, "203.0.113.1");
    const resumed = await call(back, "room:resume", { roomCode: g.code, playerId: g.ids[4], token: g.tokens[4] });
    expect(resumed.ok).toBe(true);
    expect(resumed.state.deadline - resumed.state.serverNow).toBeGreaterThan(5_000); // the vote's own time again
    expect(await call(back, "vote:cast", { round: 1, playerId: g.ids[0], accept: true })).toEqual({ ok: true });
    expect(await g.results).toMatchObject({ votes: { yes: 2, no: 2 }, final: "invalid" }); // a tie
  });

  /** Collects a player's "did you mean" offers. */
  function offers(s: Socket): any[] {
    const got: any[] = [];
    s.on("answer:suggest", (p) => got.push(p));
    return got;
  }

  /** Sends an answer, and waits for its lookup (which runs after the acknowledgement) to finish. */
  async function submit(s: Socket, answer: string, round = 1) {
    expect(await call(s, "answer:submit", { round, answer })).toEqual({ ok: true, answer });
    await sleep(150);
  }

  it("offers a list word as its own event after the acknowledgement, once a round", async () => {
    const config = testConfig({ ROUND_SECONDS: "8" });
    const [a, b] = [await pod("a", config), await pod("b", config)];
    const { host, guest, created } = await privateRoom(a, b);
    const third = await player(a);
    expect((await call(third, "room:join", { roomCode: created.roomCode, nickname: "יוסי" })).ok).toBe(true);
    const [hostOffers, guestOffers, thirdOffers] = [offers(host), offers(guest), offers(third)];
    const started = next(host, "round:start");
    await call(host, "game:start");
    await started;

    await Promise.all([
      (async () => {
        // A blocked answer gets no lookup, even though the fake validator would suggest something.
        await submit(host, "שרמוטה");
        // A typo the fake validator has a suggestion for.
        await submit(host, "אוסטרליה");
        // One offer a round: the next typo gets none. Taking it is sending the suggested word.
        await submit(host, "אוסטרייה");
        await submit(host, "אוסטריה");
      })(),
      (async () => {
        // At most three lookups a round: after three answers with nothing to suggest, a typo gets none.
        for (const answer of ["ארגנטינה", "אבגדה", "אבגדו", "אוסטרליה"]) await submit(guest, answer);
      })(),
      (async () => {
        // An answer under four letters isn't looked up, so it doesn't count: the third lookup still offers.
        for (const answer of ["אבג", "ארגנטינה", "אבגדה", "אוסטרליה"]) await submit(third, answer);
      })(),
    ]);

    expect(hostOffers).toEqual([{ round: 1, answer: "אוסטרליה", suggestion: "אוסטריה" }]);
    expect(guestOffers).toEqual([]);
    expect(thirdOffers).toEqual([{ round: 1, answer: "אוסטרליה", suggestion: "אוסטריה" }]);
    const results = await next(host, "round:results");
    expect(results.answers.find((x: any) => x.playerId === created.playerId)).toMatchObject({ answer: "אוסטריה", verdict: "valid" });
  });

  it("offers nothing in the round's last second", async () => {
    const a = await pod("a", testConfig({ ROUND_SECONDS: "60" }));
    const { host, created } = await startedRoom(a);
    const hostOffers = offers(host);
    // The answer still counts; the offer would come too late to act on.
    expect(await answerNearDeadline(created.roomCode, host, "אוסטרליה")).toEqual({ ok: true, answer: "אוסטרליה" });
    // The lookup ran and found the deadline too near: the pod counted it. One more round trip on the
    // same connection then brings anything the pod sent before it.
    await until(async () => (await lookupsDone(a)) === 1);
    await call(host, "room:sync");
    expect(hostOffers).toEqual([]);
  });

  it("matches three quick-play players across pods and starts after the countdown", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const players = [await player(a), await player(b), await player(a)];
    const codes: string[] = [];
    for (const [i, s] of players.entries()) {
      const reply = await call(s, "quickplay:join", { nickname: "דני" });
      expect(reply.ok).toBe(true);
      codes.push(reply.roomCode);
      if (i === 1) expect(reply.state.players.map((p: any) => p.nickname)).toEqual(["דני", "דני 2"]);
    }
    expect(new Set(codes).size).toBe(1);
    const rounds = await Promise.all(players.map((s) => next(s, "round:start")));
    expect(rounds.every((r) => r.round === 1)).toBe(true);

    // The room has started: the next player gets a new one.
    const late = await call(await player(b), "quickplay:join", { nickname: "רותי" });
    expect(late.ok).toBe(true);
    expect(late.roomCode).not.toBe(codes[0]);
  });

  // ADR 0149: a connection with no seat is told to move as the drain starts; every connection still here is
  // served meanwhile (a seat taken during the drain is in Redis like any other); seated players move at the end.
  it("drains: readiness fails, connections without a seat move at once, the rest are served until they move", async () => {
    const a = await pod("a", testConfig({ DRAIN_DELAY_SECONDS: "2" }));
    const host = await player(a);
    const created = await call(host, "room:create", { nickname: "דני" });
    const leaver = await player(a);
    expect((await call(leaver, "room:join", { roomCode: created.roomCode, nickname: "משה" })).ok).toBe(true);
    const guest = await player(a); // in the lobby screen, about to join
    const idle = await player(a); // on the home screen
    const heard = new Map<Socket, number>();
    for (const s of [host, leaver, guest, idle]) s.on("server:draining", () => heard.set(s, Date.now()));

    const started = Date.now();
    const draining = a.server.drain();
    expect((await fetch(`http://127.0.0.1:${a.port}/readyz`)).status).toBe(503);
    await until(async () => heard.has(guest) && heard.has(idle));
    expect(heard.get(idle)! - started).toBeLessThan(1000);
    expect(heard.has(host) || heard.has(leaver)).toBe(false);

    // A join that reaches this pod now is served, not refused with `draining`: the seat is in Redis.
    expect(await call(guest, "room:join", { roomCode: created.roomCode, nickname: "רותי" })).toMatchObject({ ok: true });
    // One who gives up their seat holds none any more: told to move too, after the reply to the leave.
    // Both frames can arrive in one read and be handled in one tick, so the order is taken in the callbacks
    // themselves (an `await` on the reply would run after the event's listener).
    const order: string[] = [];
    leaver.once("server:draining", () => order.push("draining"));
    const left = await new Promise<{ ok?: boolean }>((resolve) =>
      leaver.emit("room:leave", {}, (reply: { ok?: boolean }) => {
        order.push("reply");
        resolve(reply);
      }),
    );
    expect(left.ok).toBe(true);
    await until(async () => order.length === 2);
    expect(order).toEqual(["reply", "draining"]);

    // Players holding a seat hear it at the end of the drain delay, and resume on another pod.
    expect(heard.has(host)).toBe(false);
    await until(async () => heard.has(host));
    expect(heard.get(host)! - started).toBeGreaterThanOrEqual(1900);
    await draining;
    pods = [];
  });

  it("accepts WebSockets only from the allowed origins", async () => {
    const a = await pod("a", testConfig({ ALLOWED_ORIGINS: "https://rarebit.example" }));
    const open = (origin: string) =>
      new Promise<boolean>((resolve) => {
        const s = connect(`http://127.0.0.1:${a.port}`, { transports: ["websocket"], reconnection: false, forceNew: true, extraHeaders: { origin } });
        sockets.push(s);
        s.once("connect", () => resolve(true));
        s.once("connect_error", () => resolve(false));
      });
    expect(await open("https://evil.example")).toBe(false);
    expect(await open("https://rarebit.example")).toBe(true);
    expect(await refused(a)).toEqual({ origin: 1 });
  });

  /** game_connections_refused_total by reason, from the pod's /metrics. */
  async function refused(p: Pod): Promise<Record<string, number>> {
    const text = await (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text();
    const counts: Record<string, number> = {};
    for (const m of text.matchAll(/^game_connections_refused_total\{reason="([a-z_]+)"\} (\d+)$/gm)) counts[m[1]!] = Number(m[2]);
    return counts;
  }

  // Behind the ALB every connection comes from a load balancer address; the player's is in
  // X-Forwarded-For. With the hops right, the per-address cap applies to players, not to the ALB.
  it.each([
    { hops: "1", second: true, counts: {} },
    { hops: "0", second: false, counts: { per_ip: 1 } },
  ])("counts players by X-Forwarded-For with TRUSTED_PROXY_HOPS=$hops", async ({ hops, second, counts }) => {
    const a = await pod("a", testConfig({ TRUSTED_PROXY_HOPS: hops, MAX_CONNECTIONS_PER_IP: "1" }));
    const open = (player: string) =>
      new Promise<boolean>((resolve) => {
        const s = connect(`http://127.0.0.1:${a.port}`, {
          transports: ["websocket"],
          reconnection: false,
          forceNew: true,
          extraHeaders: { "x-forwarded-for": player },
        });
        sockets.push(s);
        s.once("connect", () => resolve(true));
        s.once("connect_error", () => resolve(false));
      });
    expect(await open("203.0.113.1")).toBe(true);
    expect(await open("203.0.113.2")).toBe(second);
    expect(await refused(a)).toEqual(counts);
  });

  /** A private room on one pod, started; resolves with round 1's round:start. */
  async function startedRoom(p: Pod) {
    const room = await privateRoom(p, p);
    const started = next(room.host, "round:start");
    expect((await call(room.host, "game:start")).ok).toBe(true);
    return { ...room, r1: await started };
  }

  // Deadlines are on Redis's clock (ADR 0021), which this process's clock can differ from. The tests
  // about them don't sleep until one: they move it, by Redis's clock, and hold the round open until
  // they let it end (endRoundNow). Start such a round long (ROUND_SECONDS 60): the sweeper's entry for
  // it stays at that first deadline, so nothing ends the round on its own while the test runs.

  /** Redis's clock, in ms. */
  async function redisNow(): Promise<number> {
    const [seconds, micros] = (await redis.sendCommand(["TIME"])) as string[];
    return Number(seconds) * 1000 + Math.floor(Number(micros) / 1000);
  }

  /** Sets the running round's deadline in the room as stored, as the game would: only if the room didn't change meanwhile. */
  async function moveDeadline(code: string, deadline: number): Promise<void> {
    const key = `rb:room:${code}`;
    await until(async () => {
      const raw = await redis.get(key);
      expect(raw).not.toBeNull();
      const moved = await redis.eval("if redis.call('GET', KEYS[1]) ~= ARGV[1] then return 0 end redis.call('SET', KEYS[1], ARGV[2], 'KEEPTTL') return 1", {
        keys: [key],
        arguments: [raw!, JSON.stringify({ ...JSON.parse(raw!), deadline })],
      });
      return moved === 1;
    });
  }

  /**
   * Sends an answer with half a second of the round left, by Redis's clock. A machine that stalls
   * for longer than that gets too_late: then it tries again, with a new half second.
   */
  async function answerNearDeadline(code: string, s: Socket, answer: string): Promise<Reply> {
    for (let tries = 1; ; tries++) {
      await moveDeadline(code, (await redisNow()) + 500);
      const reply = await call(s, "answer:submit", { round: 1, answer });
      if (reply.error !== "too_late" || tries === 5) return reply;
    }
  }

  /** Lets the sweeper end the round: its entry due now, by Redis's clock. */
  async function endRoundNow(code: string): Promise<void> {
    expect(await redis.sendCommand(["ZADD", "rb:deadlines", "XX", "CH", String((await redisNow()) - 1), code])).toBe(1);
  }

  /** "Did you mean …?" lookups the pod finished (each one counted when it ends, whatever it found). */
  async function lookupsDone(p: Pod): Promise<number> {
    const metrics = await (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text();
    return Number(metrics.match(/^game_answer_suggest_seconds_count(?:\{[^}]*\})? (\d+)$/m)?.[1] ?? 0);
  }

  it("isn't stopped by leftover deadline entries, and removes them", async () => {
    // More than one sweep's batch (20) of entries whose rooms are gone, all due long ago.
    const orphans = Array.from({ length: 25 }, (_, i) => ({ score: 1000 + i, value: `GONE${String(i).padStart(2, "0")}` }));
    await redis.zAdd("rb:deadlines", orphans);
    const a = await pod("a");
    const { r1 } = await startedRoom(a);
    expect(r1.round).toBe(1);
    expect(await redis.zScore("rb:deadlines", "GONE00")).toBeNull();
    await until(async () => (await redis.zCard("rb:deadlines")) === 1); // only the running room's
  });

  it("finishes the round when Redis drops every connection mid-game", async () => {
    const a = await pod("a");
    const { host, guest } = await startedRoom(a);
    await call(host, "answer:submit", { round: 1, answer: "אוסטריה" });
    await redis.sendCommand(["CLIENT", "KILL", "TYPE", "normal", "SKIPME", "yes"]);
    await redis.sendCommand(["CLIENT", "KILL", "TYPE", "pubsub", "SKIPME", "yes"]);
    const results = await next(guest, "round:results");
    expect(results.answers.find((x: any) => x.verdict === "valid")?.points).toBe(10);
    expect((await fetch(`http://127.0.0.1:${a.port}/readyz`)).status).toBe(200);
  });

  it("survives failed broadcasts while its publishing connection reconnects", async () => {
    const a = await pod("a");
    const { host } = await privateRoom(a, a);
    const pubId = (await redis.sendCommand(["CLIENT", "LIST"]))
      .toString()
      .split("\n")
      .find((line) => line.includes("name=rarebit-game:a:pub"))
      ?.match(/^id=(\d+)/)?.[1];
    expect(pubId).toBeDefined();
    // Redis refuses new connections (as during a failover), so the killed one can't come back yet.
    const maxClients = (await redis.configGet("maxclients")).maxclients ?? "10000";
    await redis.configSet("maxclients", "1");
    try {
      await redis.sendCommand(["CLIENT", "KILL", "ID", pubId!]);
      // Broadcasts now go out while the publishing connection is down; this pod's players still get them.
      const started = next(host, "round:start");
      expect((await call(host, "game:start")).ok).toBe(true);
      await started;
      expect((await fetch(`http://127.0.0.1:${a.port}/readyz`)).status).toBe(503);
    } finally {
      await redis.configSet("maxclients", maxClients);
    }
    await until(async () => (await fetch(`http://127.0.0.1:${a.port}/readyz`)).status === 200);
    const metrics = await (await fetch(`http://127.0.0.1:${a.port}/metrics`)).text();
    expect(metrics).toMatch(/game_redis_errors_total [1-9]/);
  });

  it("takes an answer until the deadline, by Redis's clock, and not after", async () => {
    const a = await pod("a", testConfig({ ROUND_SECONDS: "60" }));
    const { host, guest, created } = await startedRoom(a);
    const code = created.roomCode;
    expect(await answerNearDeadline(code, host, "אוסטריה")).toEqual({ ok: true, answer: "אוסטריה" });
    // The deadline just passed, by Redis's clock; the round isn't over yet (the sweeper's grace).
    await moveDeadline(code, (await redisNow()) - 1);
    expect((await call(guest, "answer:submit", { round: 1, answer: "ארגנטינה" })).error).toBe("too_late");
    const ended = next(host, "round:results");
    await endRoundNow(code);
    const results = await ended;
    expect(results.answers.find((x: any) => x.playerId === created.playerId).points).toBe(10);
    expect(results.answers.find((x: any) => x.playerId !== created.playerId).verdict).toBe("empty");
  });

  it("never shows a blocked answer's text", async () => {
    const a = await pod("a");
    const { host, guest, created } = await startedRoom(a);
    await call(host, "answer:submit", { round: 1, answer: "fuck" });
    await call(guest, "answer:submit", { round: 1, answer: "אוסטריה" });
    const results = await next(guest, "round:results");
    expect(results.answers.find((x: any) => x.playerId === created.playerId)).toMatchObject({ answer: "", verdict: "blocked", points: 0 });
    const state = (await call(guest, "room:sync")).state;
    expect(JSON.stringify(state)).not.toContain("fuck");
    const stream = await redis.xRange("rb:answers", "-", "+");
    expect(JSON.stringify(stream)).not.toContain("fuck");
    const metrics = await (await fetch(`http://127.0.0.1:${a.port}/metrics`)).text();
    expect(metrics).toContain('game_filter_blocked_total{field="answer"} 1');
  });

  it("gives a socket one seat: joining another room leaves the first", async () => {
    const a = await pod("a");
    const { host, guest, joined } = await privateRoom(a, a);
    const left = next(host, "room:state", (s) => s.players.length === 1);
    expect((await call(guest, "room:create", { nickname: "רותי" })).ok).toBe(true);
    const state = await left;
    expect(state.players.map((p: any) => p.id)).not.toContain(joined.playerId);
  });

  it("gives a new token on resume, and closes the connection that held the seat", async () => {
    const [a, b] = [await pod("a"), await pod("b")];
    const { host, created } = await privateRoom(a, a);
    const closed = new Promise((resolve) => host.once("disconnect", resolve));
    const tab = await player(b);
    const resumed = await call(tab, "room:resume", { roomCode: created.roomCode, playerId: created.playerId, token: created.token });
    expect(resumed.ok).toBe(true);
    expect(resumed.token).not.toBe(created.token);
    await closed; // the old socket, on the other pod
    const again = await player(b);
    expect((await call(again, "room:resume", { roomCode: created.roomCode, playerId: created.playerId, token: created.token })).error).toBe("bad_token");
    expect((await call(again, "room:resume", { roomCode: created.roomCode, playerId: created.playerId, token: resumed.token })).ok).toBe(true);
  });

  it("closes a socket that keeps guessing room codes", async () => {
    const a = await pod("a");
    const s = await player(a);
    const closed = new Promise((resolve) => s.once("disconnect", resolve));
    for (let i = 0; i < 5; i++) expect((await call(s, "room:join", { roomCode: "ABCDEF", nickname: "דני" })).error).toBe("not_found");
    await closed;
  });

  it("limits the connections from one address", async () => {
    const a = await pod("a", testConfig({ MAX_CONNECTIONS_PER_IP: "2" }));
    const first = await player(a);
    await player(a);
    await expect(player(a)).rejects.toThrow("too_many_connections");
    first.disconnect();
    // The pod frees the address's slot once it sees the disconnect.
    await until(async () => (await player(a).catch(() => null))?.connected === true);
  });

  /** game_address_limited_total by limit, from the pod's /metrics. */
  async function limited(p: Pod): Promise<Record<string, number>> {
    const text = await (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text();
    const counts: Record<string, number> = {};
    for (const m of text.matchAll(/^game_address_limited_total\{limit="([a-z_]+)"\} (\d+)$/gm)) counts[m[1]!] = Number(m[2]);
    return counts;
  }

  // The limit tests keep a window long enough that a slow machine can't end it in the middle of a test, and
  // end it on cue with endLimitWindows: a window that ran out by the clock mid-test let a try through (#307).
  const LIMIT_WINDOW_SECONDS = 60;

  /**
   * Ends every limit window now, the way the window's end does it: each `rb:limit:*` key must carry an expiry no
   * longer than the window (so it would end on its own), then gets 1 ms of it left, and the test waits until Redis
   * has dropped the key.
   */
  async function endLimitWindows() {
    const keys = await redis.keys("rb:limit:*");
    expect(keys.length).toBeGreaterThan(0);
    for (const key of keys) {
      const ttl = await redis.pTTL(key);
      expect(ttl).toBeGreaterThan(0);
      expect(ttl).toBeLessThanOrEqual(LIMIT_WINDOW_SECONDS * 1000);
      await redis.pExpire(key, 1);
    }
    await until(async () => (await redis.exists(keys)) === 0);
  }

  // ADR 0130: the counts are in Redis, so a client that moves between pods meets the same limit.
  it("limits the rooms and seats one address takes across pods, and admits it again after the window", async () => {
    const limits = { RATE_LIMIT_WINDOW_SECONDS: String(LIMIT_WINDOW_SECONDS), RATE_LIMIT_JOINS: "4", RATE_LIMIT_ROOMS: "2" };
    const [a, b] = [await pod("a", testConfig(limits)), await pod("b", testConfig(limits))];
    const [onA, onB] = [await player(a), await player(b)];

    // Rooms: two, one on each pod; the third is refused on either pod, with the window's remaining time.
    expect((await call(onA, "room:create", { nickname: "דני" })).ok).toBe(true);
    expect((await call(onB, "room:create", { nickname: "רותי" })).ok).toBe(true);
    for (const s of [onA, onB]) {
      const refused = await call(s, "room:create", { nickname: "גיל" });
      expect(refused).toMatchObject({ ok: false, error: "too_many_rooms" });
      expect(refused.retryAfterSeconds).toBeGreaterThanOrEqual(1);
      expect(refused.retryAfterSeconds).toBeLessThanOrEqual(LIMIT_WINDOW_SECONDS);
    }
    // Seats: those 2 rooms and 2 refused tries made 4 tries, all 4 seats: quick play is refused too.
    expect(await call(onB, "quickplay:join", { nickname: "נועה" })).toMatchObject({ ok: false, error: "too_many_joins" });
    expect(await limited(a)).toEqual({ rooms: 1 });
    expect(await limited(b)).toEqual({ rooms: 1, joins: 1 });

    // A new window: the same address is admitted again, on either pod.
    await endLimitWindows();
    expect((await call(onB, "room:create", { nickname: "גיל" })).ok).toBe(true);
    expect((await call(onA, "quickplay:join", { nickname: "נועה" })).ok).toBe(true);
  });

  /** game_player_reports_total from the pod's /metrics. */
  async function reports(p: Pod): Promise<number> {
    const text = await (await fetch(`http://127.0.0.1:${p.port}/metrics`)).text();
    return Number(/^game_player_reports_total (\d+)$/m.exec(text)?.[1] ?? "0");
  }

  // ADR 0134: a report passes the game's checks once per reporter, reported player and room, on any pod and
  // connection, and every try counts against the address's report limit in Redis.
  it("logs a report once per pair across pods and reconnects, and limits an address's report tries", async () => {
    const limits = { RATE_LIMIT_WINDOW_SECONDS: String(LIMIT_WINDOW_SECONDS), RATE_LIMIT_REPORTS: "5" };
    const [a, b] = [await pod("a", testConfig(limits)), await pod("b", testConfig(limits))];
    const { host, guest, created, joined } = await privateRoom(a, b);
    const stranger = await player(a);
    expect((await call(stranger, "player:report", { playerId: created.playerId })).error).toBe("not_in_room"); // try 1
    expect(await call(guest, "player:report", { playerId: created.playerId })).toEqual({ ok: true }); // try 2
    expect(await reports(b)).toBe(1);

    // The guest comes back on the other pod and reports the host again: acknowledged, not logged or counted again.
    const closed = new Promise((resolve) => guest.once("disconnect", resolve));
    const back = await player(a);
    expect((await call(back, "room:resume", { roomCode: created.roomCode, playerId: joined.playerId, token: joined.token })).ok).toBe(true);
    await closed; // the old connection, on pod b
    expect(await call(back, "player:report", { playerId: created.playerId })).toEqual({ ok: true }); // try 3
    expect(await reports(a)).toBe(0);
    expect((await call(back, "player:report", { playerId: joined.playerId })).error).toBe("not_allowed"); // try 4: self

    // The other way round is another report.
    expect(await call(host, "player:report", { playerId: joined.playerId })).toEqual({ ok: true }); // try 5
    expect(await reports(a)).toBe(1);
    const reported = `rb:room:${created.roomCode}:r`;
    expect((await redis.hKeys(reported)).sort()).toEqual([`${created.playerId}:${joined.playerId}`, `${joined.playerId}:${created.playerId}`].sort());
    expect(await redis.pTTL(reported)).toBeGreaterThan(0);

    // A sixth try from the address is refused on either pod, before any other check, with the window's remaining time.
    for (const s of [host, await player(b)]) {
      const refused = await call(s, "player:report", { playerId: joined.playerId });
      expect(refused).toMatchObject({ ok: false, error: "too_many_reports" });
      expect(refused.retryAfterSeconds).toBeGreaterThanOrEqual(1);
      expect(refused.retryAfterSeconds).toBeLessThanOrEqual(LIMIT_WINDOW_SECONDS);
    }
    expect(await limited(a)).toEqual({ reports: 1 });
    expect(await limited(b)).toEqual({ reports: 1 });
  });

  it("counts each address on its own (by X-Forwarded-For behind a proxy)", async () => {
    const a = await pod("a", testConfig({ TRUSTED_PROXY_HOPS: "1", RATE_LIMIT_JOINS: "1", RATE_LIMIT_ROOMS: "1" }));
    const from = async (address: string) => {
      const s = connect(`http://127.0.0.1:${a.port}`, { transports: ["websocket"], reconnection: false, forceNew: true, extraHeaders: { "x-forwarded-for": address } });
      sockets.push(s);
      await new Promise<void>((resolve, reject) => {
        s.once("connect", () => resolve());
        s.once("connect_error", reject);
      });
      return s;
    };
    const first = await from("203.0.113.1");
    expect((await call(first, "room:create", { nickname: "דני" })).ok).toBe(true);
    expect((await call(first, "room:create", { nickname: "דני" })).error).toBe("too_many_joins");
    // Another address, the same pod, the same moment: its own count.
    expect((await call(await from("203.0.113.2"), "room:create", { nickname: "רותי" })).ok).toBe(true);
    // An IPv6 client is counted by its /64: another address in it shares the count.
    expect((await call(await from("2001:db8:1:2::10"), "room:create", { nickname: "גיל" })).ok).toBe(true);
    expect((await call(await from("2001:db8:1:2::99"), "room:create", { nickname: "נועה" })).error).toBe("too_many_joins");
    expect(await redis.keys("rb:limit:*")).toEqual(expect.arrayContaining(["rb:limit:rooms:203.0.113.1", "rb:limit:joins:2001:db8:1:2::/64"]));
    // Each key expires with its window.
    for (const key of await redis.keys("rb:limit:*")) {
      const ttl = await redis.pTTL(key);
      expect(ttl).toBeGreaterThan(0);
      expect(ttl).toBeLessThanOrEqual(60_000);
    }
  });

  it("refuses connections from one address past its limit across pods, and admits it again after the window", async () => {
    const limits = { RATE_LIMIT_WINDOW_SECONDS: String(LIMIT_WINDOW_SECONDS), RATE_LIMIT_CONNECTIONS: "3", MAX_CONNECTIONS_PER_IP: "3" };
    const [a, b] = [await pod("a", testConfig(limits)), await pod("b", testConfig(limits))];
    await player(a);
    await player(b);
    await player(a);
    await expect(player(b)).rejects.toThrow("too_many_attempts");
    await expect(player(a)).rejects.toThrow("too_many_attempts");
    expect(await refused(a)).toEqual({ rate_limited: 1 });
    expect(await refused(b)).toEqual({ rate_limited: 1 });
    expect(await limited(b)).toEqual({ connections: 1 });

    // A refused handshake gives its place under MAX_CONNECTIONS_PER_IP back: pod a holds 2 sockets of 3, so
    // in the next window one more connects there, and a fourth is the per-pod cap's.
    await endLimitWindows();
    expect((await player(a)).connected).toBe(true);
    await expect(player(a)).rejects.toThrow("too_many_connections");
  });

  // Each try must cost a new WebSocket: a refused handshake closes its connection, and a connection gets one
  // handshake. Otherwise a client could leave the namespace and send the handshake again on the same
  // WebSocket, as often as it likes, and each one would be a Redis call. A raw WebSocket (Node's own), since
  // socket.io-client closes its connection itself after any refusal: here only the server can close it.
  it("closes a refused connection, and refuses a second handshake on the same WebSocket", async () => {
    const a = await pod("a", testConfig({ RATE_LIMIT_CONNECTIONS: "1" }));
    const raw = () => {
      const ws = new WebSocket(`ws://127.0.0.1:${a.port}/socket.io/?EIO=4&transport=websocket`);
      const got: string[] = [];
      let wake = () => {};
      ws.addEventListener("message", (e) => {
        got.push(String(e.data));
        wake();
      });
      const closed = new Promise<void>((resolve) => ws.addEventListener("close", () => resolve()));
      /** The next message that starts with `prefix` (Engine.IO's packet type, then Socket.IO's). */
      const next = async (prefix: string): Promise<string> => {
        for (;;) {
          const i = got.findIndex((m) => m.startsWith(prefix));
          if (i >= 0) return got.splice(i, 1)[0]!;
          await new Promise<void>((resolve) => (wake = resolve));
        }
      };
      /** "closed" if the server closes it within 2 s. */
      const closes = () => Promise.race([closed.then(() => "closed"), sleep(2000).then(() => "open")]);
      return { ws, next, closes };
    };

    const c = raw();
    await c.next("0"); // Engine.IO's open
    c.ws.send("40"); // Socket.IO's handshake for "/"
    expect(await c.next("40")).toMatch(/^40\{"sid"/);
    c.ws.send("41"); // leave "/" ...
    // (Socket.IO removes the namespace's socket on its next tick: a handshake before that is an invalid state,
    // and it closes the connection itself. A client that waits a moment gets to the middleware.)
    await sleep(100);
    c.ws.send("40"); // ... and send the handshake again, on the same WebSocket
    expect(await c.next("44")).toContain("too_many_attempts");
    expect(await c.closes()).toBe("closed");
    expect(await refused(a)).toEqual({ rate_limited: 1 });
    expect(await limited(a)).toEqual({}); // refused before Redis was asked

    const d = raw(); // a new WebSocket, past the address's one connection a window
    await d.next("0");
    d.ws.send("40");
    expect(await d.next("44")).toContain("too_many_attempts");
    expect(await d.closes()).toBe("closed");
    expect(await refused(a)).toEqual({ rate_limited: 2 });
    expect(await limited(a)).toEqual({ connections: 1 });
  });

  // #56: only the Socket.IO path is public (the Ingress routes nothing else to the game, deploy/test/render.sh
  // checks it); whatever comes in under it never reaches /metrics, /readyz, /healthz or /version.
  it("never answers a runtime endpoint under the Socket.IO path", async () => {
    const a = await pod("a");
    const get = (path: string) =>
      new Promise<{ status: number; body: string }>((resolve, reject) => {
        // node:http, not fetch: fetch would resolve "/socket.io/../metrics" to "/metrics" before sending it.
        const req = httpGet({ host: "127.0.0.1", port: a.port, path }, (res) => {
          let body = "";
          res.setEncoding("utf8");
          res.on("data", (c: string) => (body += c));
          res.on("end", () => resolve({ status: res.statusCode ?? 0, body }));
        });
        req.on("error", reject);
      });
    for (const endpoint of ["metrics", "readyz", "healthz", "version"]) {
      for (const path of [`/socket.io/${endpoint}`, `/socket.io/../${endpoint}`, `/socket.io/%2e%2e/${endpoint}`, `/socket.io/?x=/${endpoint}`]) {
        const res = await get(path);
        expect({ path, status: res.status }).toEqual({ path, status: 400 });
        expect(res.body).not.toMatch(/game_|nodejs_|"status"|"version"/);
      }
    }
    // The same endpoints at their own paths, which only the kubelet and Prometheus reach.
    expect((await get("/metrics")).body).toContain("game_players_connected");
    expect((await get("/healthz")).status).toBe(200);
  });

  it("expires a lobby sooner than a game", async () => {
    const a = await pod("a", testConfig({ LOBBY_TTL_SECONDS: "60" }));
    const { host, created } = await privateRoom(a, a);
    const key = `rb:room:${created.roomCode}`;
    const lobby = await redis.pTTL(key);
    expect(lobby).toBeGreaterThan(0);
    expect(lobby).toBeLessThanOrEqual(60_000);
    expect(await redis.pTTL(`${key}:t`)).toBeGreaterThan(0);
    const started = next(host, "round:start");
    await call(host, "game:start");
    await started;
    expect(await redis.pTTL(key)).toBeGreaterThan(60_000);
  });

  it("refuses offensive nicknames and exposes the game metrics", async () => {
    const a = await pod("a");
    const s = await player(a);
    expect((await call(s, "room:create", { nickname: "fuck you" })).error).toBe("nickname_blocked");
    expect((await call(s, "room:create", { nickname: "x" })).error).toBe("bad_nickname");
    expect((await call(s, "room:join", { roomCode: "not-a-code", nickname: "דני" })).error).toBe("bad_request");
    await call(s, "room:create", { nickname: "דני" });

    const health = await fetch(`http://127.0.0.1:${a.port}/healthz`);
    expect(health.status).toBe(200);
    expect((await fetch(`http://127.0.0.1:${a.port}/readyz`)).status).toBe(200);
    expect(await (await fetch(`http://127.0.0.1:${a.port}/version`)).json()).toMatchObject({ version: "unknown" });
    const metrics = await (await fetch(`http://127.0.0.1:${a.port}/metrics`)).text();
    for (const line of [
      'game_filter_blocked_total{field="nickname"} 1',
      'game_rooms_active{type="private"} 1',
      // Read from Redis at scrape time: a lobby has no deadline, so nothing is overdue.
      "game_rooms_overdue 0",
      "game_advance_lag_seconds_count 0",
      'game_rooms_created_total{type="private"} 1',
      // The throwaway Redis has no cap (0); its used memory is never 0.
      "game_redis_memory_max_bytes 0",
      "game_players_connected 1",
      "game_draining 0",
      "game_matchmaking_queue_length 0",
      "nodejs_eventloop_lag_seconds",
    ]) {
      expect(metrics).toContain(line);
    }
    expect(Number(/^game_redis_memory_used_bytes (\d+)$/m.exec(metrics)?.[1])).toBeGreaterThan(0);
  });
});
