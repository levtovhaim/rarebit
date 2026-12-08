// Quick play against bots (ADR 0127): quickplay:bots fills the room and starts it, the bots answer every
// round with a list word and never vote, and they come along into a rematch.
import assert from "node:assert/strict";
import { test } from "node:test";
import { BOT_NAMES, BOT_TABLE, botCount } from "../lib/bots.mjs";
import { GRACE_MS, createEngine } from "../lib/game.mjs";
import { cleanNickname, isGameOver } from "../lib/rules.mjs";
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
/** The test words' only playable round is (animal, א): these are its words. */
const ALEF_ANIMALS = ["אריה", "ארנב", "אווז", "אלפקה", "אנקונדה"];

function setup(overrides = {}) {
  const clock = manualClock();
  const rec = recorder();
  const engine = createEngine({ categories, config: { ...config, ...overrides }, emit: rec.emit, now: clock.now, schedule: clock.schedule });
  return { clock, rec, engine };
}

/** `n` people in one quick-play room. */
function quickplay(t, n) {
  return Array.from({ length: n }, (_, i) => t.engine.joinQuickplay(`שחקן ${i + 1}`, `c${i}`));
}

const expectError = (fn, code) => assert.throws(fn, (err) => err.code === code, `expected ${code}`);
const bots = (state) => state.players.filter((p) => p.bot);
const people = (state) => state.players.filter((p) => !p.bot);

test("the bots' names are valid nicknames, all different, and how many come", () => {
  for (const name of BOT_NAMES) assert.equal(cleanNickname(name), name);
  assert.equal(new Set(BOT_NAMES).size, BOT_NAMES.length);
  assert.equal(BOT_TABLE, 4);
  assert.deepEqual(
    [1, 2, 3, 4, 7].map((present) => botCount(present, 8 - present)),
    [3, 2, 1, 1, 1],
  );
  assert.equal(botCount(8, 0), 0);
});

test("alone in quick play: three bots, round 1 at once, and the room leaves matchmaking", () => {
  const t = setup();
  const [me] = quickplay(t, 1);
  const code = me.room.code;
  t.rec.clear();
  t.engine.addBots(code, me.player.id);
  const s = t.engine.sync(code);
  assert.equal(s.phase, "countdown");
  assert.equal(s.deadline, s.serverNow, "round 1 starts right away");
  assert.equal(bots(s).length, 3);
  assert.deepEqual(people(s).map((p) => p.id), [me.player.id]);
  for (const b of bots(s)) {
    assert.ok(BOT_NAMES.includes(b.nickname), b.nickname);
    assert.equal(b.connected, true);
    assert.equal(b.left, false);
  }
  assert.equal(new Set(s.players.map((p) => p.nickname)).size, 4);
  assert.equal(t.rec.of("room:state").length, 1, "the room is told");

  // Asking again changes nothing; nobody joins this room any more.
  t.engine.addBots(code, me.player.id);
  assert.equal(t.engine.sync(code).players.length, 4);
  assert.notEqual(t.engine.joinQuickplay("נועה", "c9").room.code, code);
  // A bot has no seat to take: no token.
  expectError(() => t.engine.resume(code, bots(s)[0].id, "x".repeat(32), "c8"), "bad_token");

  t.clock.advance(GRACE_MS);
  assert.equal(t.engine.sync(code).phase, "round");
  assert.equal(t.rec.of("round:start").length, 1);
  t.engine.addBots(code, me.player.id); // still a no-op once the game runs
});

test("bots fill the room to four, at least one, never past the free seats", () => {
  for (const [people_, expected] of [
    [2, 2],
    [3, 1],
    [4, 1],
    [7, 1],
  ]) {
    const t = setup();
    const joined = quickplay(t, people_);
    t.engine.addBots(joined[0].room.code, joined.at(-1).player.id);
    const s = t.engine.sync(joined[0].room.code);
    assert.equal(bots(s).length, expected, `${people_} people`);
    assert.equal(s.phase, "countdown");
    assert.equal(s.deadline, s.serverNow);
  }
  const t = setup();
  const full = quickplay(t, 8); // no seat free
  expectError(() => t.engine.addBots(full[0].room.code, full[0].player.id), "not_allowed");
});

test("bots: the errors a client can get", () => {
  const t = setup();
  const [me] = quickplay(t, 1);
  expectError(() => t.engine.addBots(me.room.code, "00000000-0000-4000-8000-000000000000"), "not_in_room");
  expectError(() => t.engine.addBots("ZZZZZZ", me.player.id), "not_in_room");
  const host = t.engine.createPrivate("דנה", "c5");
  expectError(() => t.engine.addBots(host.room.code, host.player.id), "not_allowed");

  // A quick-play game that started without bots: three people, after the countdown.
  const u = setup();
  const three = quickplay(u, 3);
  u.clock.advance(15_000 + GRACE_MS);
  assert.equal(u.engine.sync(three[0].room.code).phase, "round");
  expectError(() => u.engine.addBots(three[0].room.code, three[0].player.id), "already_started");
});

test("the bots answer every round with a list word each; a lone person's unknown answer isn't voted on", () => {
  const t = setup();
  const [me] = quickplay(t, 1);
  const code = me.room.code;
  t.engine.addBots(code, me.player.id);
  t.clock.advance(GRACE_MS);
  t.engine.answer(code, me.player.id, 1, "אזזזה"); // no list word: unknown, and no other person to vote
  t.clock.advance(20_000 + GRACE_MS);
  assert.equal(t.rec.of("vote:start").length, 0, "no vote: no person could vote on it");
  const [r1] = t.rec.of("round:results");
  const mine = r1.answers.find((a) => a.playerId === me.player.id);
  assert.deepEqual([mine.verdict, mine.final, mine.points, mine.strike], ["unknown", "invalid", 0, true]);
  const theirs = r1.answers.filter((a) => a.playerId !== me.player.id);
  assert.equal(theirs.length, 3);
  for (const a of theirs) {
    assert.ok(ALEF_ANIMALS.includes(a.answer), a.answer);
    assert.deepEqual([a.verdict, a.final, a.points, a.strike], ["valid", "valid", 10, false]);
  }
  assert.equal(new Set(theirs.map((a) => a.answer)).size, 3, "a different word each");

  t.clock.advance(5_000 + GRACE_MS); // round 2: they answer again
  t.engine.answer(code, me.player.id, 2, "אריה");
  t.clock.advance(20_000 + GRACE_MS);
  const [, r2] = t.rec.of("round:results");
  assert.equal(r2.answers.filter((a) => a.verdict === "valid").length, 4);
  t.clock.advance(5_000 + GRACE_MS);
  const end = t.engine.sync(code);
  assert.equal(end.phase, "ended");
  assert.equal(bots(end).length, 3, "the bots are in the final ranking");
});

test("with two people, one's unknown answer goes to the vote, and only the other person votes", () => {
  const t = setup();
  const [a, b] = quickplay(t, 2);
  const code = a.room.code;
  t.engine.addBots(code, a.player.id);
  t.clock.advance(GRACE_MS);
  t.engine.answer(code, a.player.id, 1, "אזזזה");
  t.engine.answer(code, b.player.id, 1, "אריה");
  t.clock.advance(20_000 + GRACE_MS);
  const [vote] = t.rec.of("vote:start");
  assert.deepEqual(vote.items.map((i) => i.playerId), [a.player.id], "the bots' answers are list words: nothing to vote on");
  t.engine.vote(code, b.player.id, 1, a.player.id, true);
  t.clock.advance(5_000 + GRACE_MS);
  const [r] = t.rec.of("round:results");
  assert.deepEqual(r.answers.find((x) => x.playerId === a.player.id).final, "valid");
});

test("the game ends once no person is still in it", () => {
  assert.equal(isGameOver([{ bot: true }, { bot: true }, { bot: false, eliminated: true }], 1, 5), true);
  assert.equal(isGameOver([{ bot: true }, { bot: false }], 1, 5), false);
  assert.equal(isGameOver([{}, {}], 1, 5), false); // no bots: the old rule

  const t = setup({ maxStrikes: 1, maxRounds: 5 });
  const [me] = quickplay(t, 1);
  t.engine.addBots(me.room.code, me.player.id);
  t.clock.advance(GRACE_MS + 20_000 + GRACE_MS); // no answer: a strike, out
  t.clock.advance(5_000 + GRACE_MS);
  const s = t.engine.sync(me.room.code);
  assert.equal(s.phase, "ended");
  assert.equal(s.round, 1);
});

test("leaving: a bot room with no person left is gone; it never reopens to matchmaking", () => {
  const t = setup();
  const [a, b] = quickplay(t, 2);
  const code = a.room.code;
  t.engine.addBots(code, a.player.id);
  t.engine.leave(code, a.player.id); // before round 1: the seat is gone, the room isn't open again
  assert.notEqual(t.engine.joinQuickplay("נועה", "c9").room.code, code);
  t.engine.leave(code, b.player.id);
  assert.throws(() => t.engine.sync(code), (err) => err.code === "not_found");
});

test("a rematch from a game with bots brings the same bots (new ids), and its host starts at once", () => {
  const t = setup({ maxRounds: 1 });
  const [me] = quickplay(t, 1);
  const code = me.room.code;
  t.engine.addBots(code, me.player.id);
  for (let i = 0; i < 10 && t.engine.room(code).phase !== "ended"; i++) t.clock.advance(60_000);
  const before = bots(t.engine.sync(code));
  const next = t.engine.rematch(code, me.player.id, "c0b");
  assert.equal(next.room.type, "private");
  assert.equal(next.state.hostId, next.player.id);
  const after = bots(next.state);
  assert.deepEqual(after.map((b) => b.nickname).sort(), before.map((b) => b.nickname).sort());
  assert.equal(after.some((b) => before.some((x) => x.id === b.id)), false, "new ids");
  assert.ok(after.every((b) => b.score === 0 && b.strikes === 0));
  expectError(() => t.engine.addBots(next.room.code, next.player.id), "not_allowed"); // a private room
  t.engine.start(next.room.code, next.player.id);
  t.clock.advance(GRACE_MS);
  assert.equal(t.engine.sync(next.room.code).phase, "round");
});
