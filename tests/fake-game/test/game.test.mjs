import assert from "node:assert/strict";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { GRACE_MS, VOTE_RETURN_MS, createEngine, steadyNow } from "../lib/game.mjs";
import { loadCategories } from "../lib/words.mjs";
import { manualClock, recorder, wordsDir } from "./helpers.mjs";

const config = {
  roundSeconds: 20,
  voteSeconds: 5,
  resultsSeconds: 5,
  maxRounds: 2,
  maxStrikes: 3,
  seed: 1,
  quickplayMinPlayers: 3,
  quickplayCountdownSeconds: 15,
};
const categories = loadCategories(wordsDir());

function setup(overrides = {}) {
  const clock = manualClock();
  const rec = recorder();
  const engine = createEngine({ categories, config: { ...config, ...overrides }, emit: rec.emit, now: clock.now, schedule: clock.schedule });
  return { clock, rec, engine };
}

/** A private room with `n` players, started; the clock at round 1's start. */
function started(n = 2, overrides = {}) {
  const t = setup(overrides);
  const host = t.engine.createPrivate("דנה", "c0");
  const others = Array.from({ length: n - 1 }, (_, i) => t.engine.joinPrivate(host.room.code, `שחקן ${i + 1}`, `c${i + 1}`));
  t.engine.start(host.room.code, host.player.id);
  t.clock.advance(GRACE_MS);
  return { ...t, code: host.room.code, players: [host, ...others].map((j) => j.player.id), tokens: [host, ...others].map((j) => j.token) };
}

const expectError = (fn, code) => assert.throws(fn, (err) => err.code === code, `expected ${code}`);

test("a room: create, join, the snapshot's shape", () => {
  const { engine, rec } = setup();
  const host = engine.createPrivate("  דנה ", "c0");
  assert.match(host.room.code, /^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{6}$/);
  assert.equal(host.token.length, 32);
  const joined = engine.joinPrivate(host.room.code, "אבי", "c1");
  const s = joined.state;
  assert.deepEqual(Object.keys(s).sort(), [
    "category", "code", "deadline", "hostId", "lastResults", "letter", "maxRounds", "notice", "phase", "players", "rematch", "round", "serverNow", "type", "voting", "winners",
  ]);
  assert.deepEqual(Object.keys(s.players[0]).sort(), ["bot", "connected", "eliminated", "id", "left", "nickname", "score", "strikes"]);
  assert.equal(s.players[0].bot, false);
  assert.equal(s.phase, "lobby");
  assert.equal(s.hostId, host.player.id);
  assert.deepEqual(s.players.map((p) => p.nickname), ["דנה", "אבי"]);
  assert.equal(rec.of("room:state").length, 1); // the join was broadcast
});

test("joining: the errors a client can get", () => {
  const { engine } = setup();
  const host = engine.createPrivate("דנה", "c0");
  expectError(() => engine.createPrivate("x", "c9"), "bad_nickname");
  expectError(() => engine.joinPrivate("ZZZZZZ", "אבי", "c1"), "not_found");
  expectError(() => engine.joinPrivate(host.room.code, "דנה", "c1"), "nickname_taken");
  expectError(() => engine.start(host.room.code, host.player.id), "not_enough_players");
  const other = engine.joinPrivate(host.room.code, "אבי", "c1");
  expectError(() => engine.start(host.room.code, other.player.id), "not_host");
  for (let i = 2; i < 8; i++) engine.joinPrivate(host.room.code, `שחקן ${i}`, `c${i}`);
  expectError(() => engine.joinPrivate(host.room.code, "עוד", "c8"), "room_full");
  engine.start(host.room.code, host.player.id);
  expectError(() => engine.joinPrivate(host.room.code, "מאחר", "c9"), "already_started");
  expectError(() => engine.start(host.room.code, host.player.id), "already_started");
});

test("a whole game: rounds, deadlines, answers, results, the end", () => {
  const { engine, rec, clock, code, players } = started(3);
  const [a, b, c] = players;
  const [start] = rec.of("round:start");
  assert.deepEqual(Object.keys(start).sort(), ["category", "deadline", "letter", "round", "serverNow"]);
  assert.equal(start.round, 1);
  assert.equal(start.letter, "א"); // the only playable letter in the test words
  assert.deepEqual(start.category, { id: "animal", name: "חי" });
  assert.equal(start.deadline - start.serverNow, 20_000);

  engine.answer(code, a, 1, "ארנב");
  engine.answer(code, a, 1, "אריה"); // resent: the last one counts
  engine.answer(code, b, 1, "אַרְיֵה"); // the same key as a's
  engine.answer(code, c, 1, "בבון"); // wrong letter
  expectError(() => engine.answer(code, a, 2, "אריה"), "not_accepting");
  clock.advance(20_000);
  engine.answer(code, a, 1, "אריה"); // at the deadline itself: still in time
  clock.advance(1);
  expectError(() => engine.answer(code, a, 1, "אריה"), "too_late");
  clock.advance(GRACE_MS - 1);

  const [r1] = rec.of("round:results");
  assert.deepEqual(Object.keys(r1).sort(), ["answers", "category", "letter", "round", "serverNow", "standings"]);
  assert.deepEqual(r1.answers.map((x) => [x.answer, x.verdict, x.final, x.points, x.strike]), [
    ["אריה", "valid", "valid", 5, false],
    ["אַרְיֵה", "valid", "valid", 5, false],
    ["בבון", "invalid", "invalid", 0, true],
  ]);
  assert.deepEqual(Object.keys(r1.standings[0]).sort(), ["eliminated", "id", "left", "nickname", "score", "strikes"]);
  const s1 = engine.sync(code);
  assert.equal(s1.phase, "results");
  assert.deepEqual(s1.lastResults.answers, r1.answers);
  assert.equal(s1.deadline - s1.serverNow, 5_000);

  clock.advance(5_000 + GRACE_MS); // round 2
  assert.equal(rec.of("round:start").length, 2);
  engine.answer(code, a, 2, "אלפקה");
  clock.advance(20_000 + GRACE_MS); // b and c sent nothing: empty, strikes
  const [, r2] = rec.of("round:results");
  assert.deepEqual(r2.answers.map((x) => [x.verdict, x.points, x.strike]), [
    ["valid", 10, false],
    ["empty", 0, true],
    ["empty", 0, true],
  ]);
  // The last round's results get the same pause as the others, before the end.
  const final = engine.sync(code);
  assert.equal(final.phase, "results");
  assert.equal(final.lastResults.round, 2);
  assert.equal(final.winners, null);
  assert.equal(final.deadline - final.serverNow, 5_000);
  assert.equal(rec.of("game:end").length, 0);
  clock.advance(5_000 + GRACE_MS);
  assert.equal(rec.of("round:start").length, 2, "no round after the last one");
  const [end] = rec.of("game:end");
  assert.deepEqual(end.winners, [a]);
  assert.deepEqual(end.standings.map((s) => [s.score, s.strikes]), [[15, 0], [5, 1], [0, 2]]);
  const last = engine.sync(code);
  assert.equal(last.phase, "ended");
  assert.equal(last.deadline, null);
  assert.deepEqual(last.winners, [a]);
  assert.equal(last.lastResults.round, 2);
  // game:end, then the snapshot, as the real server sends them
  const order = rec.events.slice(-2).map((e) => e.event);
  assert.deepEqual(order, ["game:end", "room:state"]);
});

test("the vote: unknown answers, votes, a majority accepts, a tie rejects", () => {
  const { engine, rec, clock, code, players } = started(3);
  const [a, b, c] = players;
  engine.answer(code, a, 1, "אפרוחון"); // not listed
  engine.answer(code, b, 1, "אזזזה"); // not listed
  engine.answer(code, c, 1, "אריה");
  clock.advance(20_000 + GRACE_MS);
  const [vote] = rec.of("vote:start");
  assert.deepEqual(vote.items.map((i) => i.playerId), [a, b]);
  assert.equal(vote.deadline - vote.serverNow, 5_000);
  assert.deepEqual(engine.sync(code).voting.map((v) => v.answer), ["אפרוחון", "אזזזה"]);

  expectError(() => engine.vote(code, a, 1, a, true), "not_allowed"); // own answer
  expectError(() => engine.vote(code, a, 1, c, true), "not_found"); // c's answer is valid
  expectError(() => engine.vote(code, a, 2, b, true), "not_voting");
  engine.vote(code, b, 1, a, true);
  engine.vote(code, c, 1, a, true);
  engine.vote(code, a, 1, b, true);
  assert.equal(engine.sync(code).deadline, vote.deadline); // c hasn't voted on b's yet
  engine.vote(code, c, 1, b, false);
  assert.equal(engine.sync(code).deadline, clock.now()); // everyone has voted: it ends now (ADR 0193)
  clock.advance(GRACE_MS);
  const [r] = rec.of("round:results");
  assert.deepEqual(r.answers.map((x) => [x.verdict, x.final, x.points, x.votes]), [
    ["unknown", "valid", 10, { yes: 2, no: 0 }],
    ["unknown", "invalid", 0, { yes: 1, no: 1 }],
    ["valid", "valid", 10, undefined],
  ]);
  assert.equal(r.answers.filter((x) => "votes" in x).length, 2);
});

test("the vote's time: it lasts while someone connected hasn't voted, a changed vote counts once, and it's refused after", () => {
  const { engine, rec, clock, code, players } = started(3);
  const [a, b] = players;
  engine.answer(code, a, 1, "אפרוחון");
  clock.advance(20_000 + GRACE_MS);
  engine.vote(code, b, 1, a, false);
  engine.vote(code, b, 1, a, true); // changed: the last one counts, once
  clock.advance(5_001);
  expectError(() => engine.vote(code, b, 1, a, false), "too_late");
  assert.equal(rec.of("round:results").length, 0);
  clock.advance(GRACE_MS - 1);
  assert.deepEqual(rec.of("round:results")[0].answers[0].votes, { yes: 1, no: 0 });
});

test("the vote doesn't wait for a player who left, and gives one who dropped a moment to come back", () => {
  for (const [gone, wait] of [["leave", 0], ["disconnected", VOTE_RETURN_MS]]) {
    const t = started(4, { voteSeconds: 15 });
    const [a, b, c, d] = t.players;
    t.engine.answer(t.code, a, 1, "אפרוחון");
    t.clock.advance(20_000 + GRACE_MS);
    const { deadline } = t.engine.sync(t.code);
    t.engine[gone](t.code, d, "c3"); // before the others voted
    t.engine.vote(t.code, b, 1, a, true);
    assert.equal(t.engine.sync(t.code).deadline, deadline, gone);
    t.engine[gone](t.code, c, "c2"); // the last one it waited for
    assert.equal(t.engine.sync(t.code).deadline, t.clock.now() + wait, gone);
  }
  // Back in time, the vote has its whole time again, until they vote.
  const t = started(2, { voteSeconds: 15 });
  const [a, b] = t.players;
  t.engine.answer(t.code, a, 1, "אפרוחון");
  t.clock.advance(20_000 + GRACE_MS);
  const { deadline } = t.engine.sync(t.code);
  t.engine.disconnected(t.code, b, "c1");
  t.clock.advance(2_000);
  assert.equal(t.engine.resume(t.code, b, t.tokens[1], "c1b").state.deadline, deadline);
  t.engine.vote(t.code, b, 1, a, true);
  assert.equal(t.engine.sync(t.code).deadline, t.clock.now());
});

test("a word of a category this one refuses: no vote, a strike, and its line alone says why (ADR 0194)", () => {
  const { engine, rec, clock, code, players } = started(3);
  engine.answer(code, players[0], 1, "אורן"); // refused
  engine.answer(code, players[1], 1, "בבון"); // the wrong letter
  engine.answer(code, players[2], 1, "אריה");
  clock.advance(20_000 + GRACE_MS);
  assert.equal(rec.of("vote:start").length, 0);
  const [r] = rec.of("round:results");
  assert.deepEqual(r.answers.map((x) => [x.verdict, x.reason, x.points, x.strike]), [
    ["invalid", "refused", 0, true],
    ["invalid", undefined, 0, true],
    ["valid", undefined, 10, false],
  ]);
  assert.deepEqual(r.answers.map((x) => "reason" in x), [true, false, false]);
});

test("strikes eliminate, and the game ends when one player is left", () => {
  const { engine, rec, clock, code, players } = started(2, { maxStrikes: 1, maxRounds: 5 });
  engine.answer(code, players[0], 1, "אריה");
  clock.advance(20_000 + GRACE_MS);
  assert.equal(engine.sync(code).phase, "results"); // the round's results first
  clock.advance(5_000 + GRACE_MS);
  const [end] = rec.of("game:end");
  assert.deepEqual(end.winners, [players[0]]);
  assert.equal(end.standings[1].eliminated, true);
  assert.equal(engine.sync(code).round, 1);
});

test("an eliminated player can't answer", () => {
  const { engine, clock, code, players } = started(3, { maxStrikes: 1, maxRounds: 3 });
  engine.answer(code, players[0], 1, "אריה");
  engine.answer(code, players[1], 1, "ארנב");
  clock.advance(20_000 + GRACE_MS + 5_000 + GRACE_MS);
  expectError(() => engine.answer(code, players[2], 2, "אווז"), "not_playing");
});

test("resume: a new token every time, the old one stops working, the older connection is named", () => {
  const { engine, rec, code, players, tokens } = started(2);
  engine.disconnected(code, players[1], "c1");
  assert.equal(engine.sync(code).players[1].connected, false);
  rec.clear();
  const r = engine.resume(code, players[1], tokens[1], "c1b");
  assert.notEqual(r.token, tokens[1]);
  assert.equal(r.previousConn, null);
  assert.equal(r.state.players[1].connected, true);
  assert.equal(rec.of("room:state").length, 1);
  expectError(() => engine.resume(code, players[1], tokens[1], "c1c"), "bad_token");
  const again = engine.resume(code, players[1], r.token, "c1c"); // a second tab takes the seat
  assert.equal(again.previousConn, "c1b");
  engine.disconnected(code, players[1], "c1b"); // the old tab's late disconnect changes nothing
  assert.equal(engine.sync(code).players[1].connected, true);
  expectError(() => engine.resume("ZZZZZZ", players[1], again.token, "x"), "bad_token");
});

test("leave: before the game the seat is gone and the host moves on; in it, the player is out", () => {
  const { engine } = setup();
  const host = engine.createPrivate("דנה", "c0");
  const other = engine.joinPrivate(host.room.code, "אבי", "c1");
  engine.leave(host.room.code, host.player.id);
  let s = engine.sync(host.room.code);
  assert.deepEqual(s.players.map((p) => p.nickname), ["אבי"]);
  assert.equal(s.hostId, other.player.id);
  expectError(() => engine.resume(host.room.code, host.player.id, host.token, "c9"), "bad_token"); // its token went with it
  engine.leave(host.room.code, other.player.id);
  expectError(() => engine.sync(host.room.code), "not_found"); // empty: gone

  const t = started(3);
  t.engine.leave(t.code, t.players[2]);
  s = t.engine.sync(t.code);
  assert.equal(s.players[2].left, true);
  expectError(() => t.engine.answer(t.code, t.players[2], 1, "אריה"), "not_playing");
});

test("leave during the game (ADR 0131): the token goes, the points stay, ranked last and can't win; the host role moves on", () => {
  const { engine, rec, clock, code, players, tokens } = started(3);
  const [host, a, b] = players;
  engine.answer(code, host, 1, "אריה"); // 10, the round's only answer
  clock.advance(20_000 + GRACE_MS + 5_000 + GRACE_MS); // results, then round 2
  assert.equal(engine.sync(code).round, 2);
  engine.leave(code, host);
  const s = engine.sync(code);
  assert.equal(s.players[0].left, true);
  assert.equal(s.hostId, a);
  expectError(() => engine.resume(code, host, tokens[0], "c9"), "bad_token");
  engine.leave(code, host); // again: nothing
  engine.answer(code, a, 2, "ארנב");
  clock.advance(20_000 + GRACE_MS + 5_000 + GRACE_MS);
  const [end] = rec.of("game:end");
  assert.deepEqual(end.winners, [a]); // 10 each with the leaver, who can't win
  assert.deepEqual(end.standings.map((p) => [p.id, p.score, p.left]), [
    [a, 10, false],
    [b, 0, false],
    [host, 10, true],
  ]);
  assert.equal(end.standings.find((p) => p.id === host).strikes, 0); // no strike for the round they left
});

test("leave in the vote (ADR 0131): the leaver's answer leaves it, and a vote left with nothing to vote on ends now", () => {
  const { engine, rec, clock, code, players } = started(3);
  const [a, b, c] = players;
  engine.answer(code, a, 1, "אפרוחון"); // not listed: to the vote
  engine.answer(code, b, 1, "אריה");
  clock.advance(20_000 + GRACE_MS);
  assert.equal(engine.sync(code).phase, "voting");
  engine.leave(code, a);
  assert.deepEqual(engine.sync(code).voting, []);
  expectError(() => engine.vote(code, c, 1, a, true), "not_found");
  clock.advance(GRACE_MS); // not the vote's 5 s
  const [r] = rec.of("round:results");
  assert.deepEqual(r.answers.map((x) => x.playerId), [b, c]);
});

test("leave from the final ranking (ADR 0131): still in it as it finished, disconnected, without a token", () => {
  const { engine, code, players, tokens } = ended();
  const [host, guest] = players;
  const before = engine.sync(code).winners;
  engine.leave(code, guest);
  const s = engine.sync(code);
  assert.equal(s.players[1].left, false);
  assert.equal(s.players[1].connected, false);
  assert.deepEqual(s.winners, before);
  expectError(() => engine.resume(code, guest, tokens[1], "c9"), "bad_token");
  expectError(() => engine.rematch(code, guest, "c9"), "not_in_room");
  assert.equal(engine.rematch(code, host, "c0b").room.type, "private"); // the others still can
});

test("quick play: one open room, a countdown from the minimum, numbered nicknames", () => {
  const { engine, rec, clock } = setup();
  const a = engine.joinQuickplay("דנה", "c0");
  const b = engine.joinQuickplay("דנה", "c1");
  assert.equal(b.room.code, a.room.code);
  assert.equal(b.player.nickname, "דנה 2");
  assert.equal(engine.sync(a.room.code).phase, "lobby");
  engine.joinQuickplay("אבי", "c2");
  let s = engine.sync(a.room.code);
  assert.equal(s.phase, "countdown");
  assert.equal(s.deadline - s.serverNow, 15_000);
  engine.disconnected(a.room.code, a.player.id, "c0"); // too few connected: the countdown stops
  assert.equal(engine.sync(a.room.code).phase, "lobby");
  engine.resume(a.room.code, a.player.id, a.token, "c0b");
  clock.advance(15_000 + GRACE_MS);
  s = engine.sync(a.room.code);
  assert.equal(s.phase, "round");
  assert.equal(s.type, "public");
  assert.equal(s.hostId, null);
  assert.equal(rec.of("round:start").length, 1);
  const next = engine.joinQuickplay("נועה", "c3"); // the started room is closed: a new one opens
  assert.notEqual(next.room.code, a.room.code);
  expectError(() => engine.start(next.room.code, next.player.id), "not_allowed");
});

test("the seed: every room plays the same rounds; another seed, others", () => {
  const real = loadCategories(fileURLToPath(new URL("../../../data/categories", import.meta.url)));
  const play = (seed) => {
    const clock = manualClock();
    const rec = recorder();
    const e = createEngine({ categories: real, config: { ...config, maxRounds: 3, seed }, emit: rec.emit, now: clock.now, schedule: clock.schedule });
    const rooms = [e.createPrivate("דנה", "a"), e.createPrivate("דנה", "b")];
    for (const j of rooms) {
      e.joinPrivate(j.room.code, "אבי", `${j.player.id}-2`);
      e.start(j.room.code, j.player.id);
    }
    clock.advance(GRACE_MS + 3 * (20_000 + 5_000 + 2 * GRACE_MS));
    return rooms.map((j) =>
      rec.events.filter((ev) => ev.room === j.room.code && ev.event === "round:start").map((ev) => `${ev.payload.category.id}:${ev.payload.letter}`),
    );
  };
  const [x, y] = play(7);
  assert.equal(x.length, 3);
  assert.deepEqual(y, x);
  assert.deepEqual(play(7)[0], x);
  assert.notDeepEqual(play(8)[0], x);
});

test("close stops every timer", () => {
  const { engine, clock } = started(2);
  assert.ok(clock.pending() > 0);
  engine.close();
  assert.equal(clock.pending(), 0);
});

/** A started room played to its end: no answers, so every round's results come and go. */
function ended(overrides = {}) {
  const t = started(2, { maxRounds: 1, ...overrides });
  for (let i = 0; i < 10 && t.engine.room(t.code).phase !== "ended"; i++) t.clock.advance(60_000);
  assert.equal(t.engine.room(t.code).phase, "ended");
  return t;
}

test("a rematch: the first opens a private room and hosts it, the next joins it, the ended room shows who moved (ADR 0123)", () => {
  const { engine, code, players } = ended();
  const [host, guest] = players;
  expectError(() => engine.rematch("ZZZZZZ", host, "x"), "not_found");
  const first = engine.rematch(code, guest, "c1b");
  assert.equal(first.room.type, "private");
  assert.equal(first.room.phase, "lobby");
  assert.equal(first.room.hostId, first.player.id);
  assert.equal(first.player.nickname, "שחקן 1");
  assert.deepEqual(engine.snapshot(engine.room(code)).rematch, { players: [guest] });
  const old = engine.room(code).players.find((p) => p.id === guest);
  assert.equal(old.left, false);
  assert.equal(old.connected, false);

  const second = engine.rematch(code, host, "c0b");
  assert.equal(second.room.code, first.room.code);
  assert.deepEqual(engine.snapshot(engine.room(code)).rematch, { players: [guest, host] });
  assert.deepEqual(second.state.players.map((p) => p.nickname), ["שחקן 1", "דנה"]);

  // Asked again: the same seat, a new token.
  const again = engine.rematch(code, host, "c0c");
  assert.equal(again.player.id, second.player.id);
  assert.notEqual(again.token, second.token);
  assert.equal(engine.room(first.room.code).players.length, 2);
});

test("a rematch: refused before the end and to a player who left; too late once the new game started", () => {
  const t = started(2, { maxRounds: 1 });
  expectError(() => t.engine.rematch(t.code, t.players[0], "x"), "not_allowed");
  const { engine, code, players } = ended();
  const first = engine.rematch(code, players[0], "c0b");
  engine.joinPrivate(first.room.code, "נועה", "c9");
  engine.start(first.room.code, first.player.id);
  expectError(() => engine.rematch(code, players[1], "c1b"), "already_started");
  engine.leave(code, players[1]);
  expectError(() => engine.rematch(code, players[1], "c1c"), "not_in_room");
});

test("a rematch: another room when the first emptied, a number for a taken nickname", () => {
  const { engine, code, players } = ended();
  const first = engine.rematch(code, players[0], "c0b");
  engine.leave(first.room.code, first.player.id); // alone in its lobby: the room is gone
  const second = engine.rematch(code, players[1], "c1b");
  assert.notEqual(second.room.code, first.room.code);
  assert.deepEqual(engine.snapshot(engine.room(code)).rematch, { players: [players[1]] });

  engine.joinPrivate(second.room.code, "דנה", "c9"); // took the host's nickname by the code
  const third = engine.rematch(code, players[0], "c0c");
  assert.equal(third.room.code, second.room.code);
  assert.equal(third.player.nickname, "דנה 2");
});

test("a rematch: a player who moved, then left the new room's lobby, gets a new seat there when asking again", () => {
  const { engine, code, players } = ended();
  const first = engine.rematch(code, players[0], "c0b");
  const moved = engine.rematch(code, players[1], "c1b");
  engine.leave(first.room.code, moved.player.id); // before the game: gone from the room
  const again = engine.rematch(code, players[1], "c1c");
  assert.equal(again.room.code, first.room.code);
  assert.notEqual(again.player.id, moved.player.id);
  assert.deepEqual(engine.room(first.room.code).players.map((p) => p.id), [first.player.id, again.player.id]);
  assert.deepEqual(engine.room(code).rematch.moved, { [players[0]]: first.player.id, [players[1]]: again.player.id });
});

// The fake's default clock (steadyNow): a step of the machine's clock mid-round, like the one CI's Windows
// machines made in a job's first minute, doesn't end the round early (#360).
test("the default clock: a step of the machine's clock mid-round doesn't make an answer late", async (t) => {
  const play = (clock) => {
    const engine = createEngine({ categories, config: { ...config, roundSeconds: 5 }, emit: recorder().emit, ...clock });
    t.after(() => engine.close());
    const host = engine.createPrivate("דנה", "c0");
    const guest = engine.joinPrivate(host.room.code, "אבי", "c1");
    engine.start(host.room.code, host.player.id);
    return { engine, code: host.room.code, guest: guest.player.id };
  };
  const steady = play({}); // the server's default
  const wall = play({ now: () => Date.now() }); // the clock it had before, as a control
  // Round 1 starts GRACE_MS after the start, on the real timers.
  await new Promise((resolve) => setTimeout(resolve, GRACE_MS + 200));
  for (const g of [steady, wall]) assert.equal(g.engine.room(g.code).phase, "round");
  // The machine's clock steps 14.6 s forward, as in run 48237566951, with the 5-second round under way.
  const real = Date.now;
  t.mock.method(Date, "now", () => real() + 14_600);
  assert.equal(steady.engine.answer(steady.code, steady.guest, 1, "אבי"), "אבי");
  // The page's offset comes from serverNow: the same steady clock as the deadline, not the stepped one.
  const { serverNow } = steady.engine.snapshot(steady.engine.room(steady.code));
  assert.ok(Math.abs(serverNow - steadyNow()) < 1000 && Date.now() - serverNow > 10_000, `serverNow ${serverNow}`);
  expectError(() => wall.engine.answer(wall.code, wall.guest, 1, "אבי"), "too_late");
});
