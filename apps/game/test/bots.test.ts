// Quick play against bots (ADR 0127): bots fill the waiting room and the game starts now; their
// answers are decided at the round's start and stored with it; they never vote, never hold a token,
// never reach the answers stream, and nothing waits on them.
import { describe, expect, it } from "vitest";
import { BOT_NAMES, BOT_TABLE, botAnswers, botCount, newBots } from "../src/bots.js";
import { snapshot } from "../src/room.js";
import { engineHarness, privateRoom } from "./engine-harness.js";

async function soloWithBots(env: Record<string, string> = {}, over = {}) {
  const h = engineHarness(env, over);
  const me = await h.engine.joinQuickplay("דני", "conn-1");
  const code = me.room.code;
  await h.engine.addBots(code, me.player.id);
  return { h, code, me: me.player.id, token: me.token };
}

const counter = async (h: ReturnType<typeof engineHarness>, name: string) =>
  (await h.metrics.registry.getSingleMetricAsString(name)).split("\n").filter((l) => !l.startsWith("#"));

describe("bots", () => {
  it("fill a solo player's quick-play room with 3 bots and start the game now, out of matchmaking", async () => {
    const { h, code, me } = await soloWithBots();
    const room = await h.room(code);
    expect(room.players).toHaveLength(BOT_TABLE);
    const bots = room.players.filter((p) => p.bot);
    expect(bots).toHaveLength(3);
    for (const b of bots) {
      expect(BOT_NAMES).toContain(b.nickname);
      expect(b).toMatchObject({ connected: true, left: false, conn: null });
      // No resume token: a client can't take or resume a bot's seat.
      expect(await h.store.tokenHash(code, b.id)).toBeNull();
      await expect(h.engine.resume(code, b.id, "x".repeat(32), "conn-x")).rejects.toMatchObject({ code: "bad_token" });
    }
    expect(room).toMatchObject({ phase: "countdown", deadline: h.now() });
    expect(snapshot(room, h.now()).players.map((p) => p.bot)).toEqual([false, true, true, true]);
    expect(await h.store.openQuickplayRoom()).toBeNull();

    // The next quick-play player gets a room of their own.
    const other = await h.engine.joinQuickplay("רותי", "conn-2");
    expect(other.room.code).not.toBe(code);

    // Asking again does nothing.
    await h.engine.addBots(code, me);
    expect((await h.room(code)).players).toHaveLength(BOT_TABLE);

    const r1 = await h.next(code);
    expect(r1).toMatchObject({ phase: "round", round: 1 });
    expect(await counter(h, "game_bot_games_total")).toEqual(["game_bot_games_total 1"]);
  });

  it("fill only the free seats, with at least one bot, alongside the players already waiting", async () => {
    expect(botCount(1, 7)).toBe(3);
    expect(botCount(3, 5)).toBe(1);
    expect(botCount(6, 2)).toBe(1);
    expect(botCount(7, 1)).toBe(1);
    expect(botCount(1, 0)).toBe(0);
    const h = engineHarness();
    const a = await h.engine.joinQuickplay("דני", "conn-1");
    await h.engine.joinQuickplay("רותי", "conn-2");
    await h.engine.addBots(a.room.code, a.player.id);
    const room = await h.room(a.room.code);
    expect(room.players.map((p) => p.bot === true)).toEqual([false, false, true, true]);
  });

  it("are refused outside a waiting quick-play room", async () => {
    const h = engineHarness();
    const { code, host } = await privateRoom(h);
    await expect(h.engine.addBots(code, host.player.id)).rejects.toMatchObject({ code: "not_allowed" });
    await expect(h.engine.addBots(code, "not-a-player")).rejects.toMatchObject({ code: "not_in_room" });
    // A quick-play game that started with people only.
    const h2 = engineHarness();
    const first = await h2.engine.joinQuickplay("דני", "conn-1");
    await h2.engine.joinQuickplay("רותי", "conn-2");
    await h2.engine.joinQuickplay("יוסי", "conn-3");
    while ((await h2.room(first.room.code)).round === 0) await h2.next(first.room.code);
    await expect(h2.engine.addBots(first.room.code, first.player.id)).rejects.toMatchObject({ code: "already_started" });
  });

  it("do nothing when asked again after the game started (a resend, a second player's tap)", async () => {
    const { h, code, me } = await soloWithBots();
    const round = await h.next(code);
    await h.engine.addBots(code, me);
    expect(await h.room(code)).toEqual(round);
  });

  it("start again a room a pod from before bots put back in the lobby", async () => {
    const { h, code, me } = await soloWithBots();
    // An older pod moves a waiting quick-play room without enough people back to the lobby.
    await h.store.updateRoom(code, (r) => ({ ...r, phase: "lobby", deadline: null }));
    await h.engine.addBots(code, me);
    expect(await h.room(code)).toMatchObject({ phase: "countdown", deadline: h.now() });
    expect((await h.room(code)).players.filter((p) => p.bot)).toHaveLength(3);
  });

  it("answer with list words decided at the round's start, scored like anyone's, kept out of the stream", async () => {
    const { h, code, me } = await soloWithBots({ MAX_ROUNDS: "1" });
    const round = await h.next(code);
    // Stored with the round, never shown to clients.
    expect(round.botAnswers!.round).toBe(1);
    const planned = round.botAnswers!.answers;
    expect(Object.values(planned).sort()).toEqual(["אוסטריה", "ארגנטינה"]);
    expect(JSON.stringify(snapshot(round, h.now()))).not.toContain("אוסטריה");

    // The player gives the same answer as one bot: both get 5, shared.
    await h.engine.answer(code, me, 1, "אוסטריה");
    const results = await h.next(code);
    expect(results.phase).toBe("results");
    expect(results.botAnswers).toBeNull();
    const lines = results.lastResults!.answers;
    const byPlayer = new Map(lines.map((l) => [l.playerId, l]));
    expect(byPlayer.get(me)).toMatchObject({ answer: "אוסטריה", points: 5 });
    const sharer = Object.entries(planned).find(([, w]) => w === "אוסטריה")![0];
    expect(byPlayer.get(sharer)).toMatchObject({ points: 5, strike: false });
    const other = Object.entries(planned).find(([, w]) => w === "ארגנטינה")![0];
    expect(byPlayer.get(other)).toMatchObject({ points: 10 });
    // Two words for three bots: the third had none to give, and costs itself no strike.
    const idle = round.players.find((p) => p.bot && !(p.id in planned))!.id;
    expect(byPlayer.get(idle)).toMatchObject({ verdict: "empty", points: 0, strike: false });

    // Only the player's answer reaches the data pipeline; the bots' have counters of their own.
    expect(h.store.stream.map((e) => e.player)).toEqual([me]);
    expect(await counter(h, "game_answers_total")).toEqual(['game_answers_total{result="valid"} 1']);
    expect((await counter(h, "game_bot_answers_total")).sort()).toEqual([
      'game_bot_answers_total{result="empty"} 1',
      'game_bot_answers_total{result="valid"} 2',
    ]);
  });

  it("sit a round out, without a strike, when the validator gives no words, and the game goes on", async () => {
    const { h, code, me } = await soloWithBots({ MAX_ROUNDS: "1" }, { words: async () => [] });
    const round = await h.next(code);
    expect(round.botAnswers!.answers).toEqual({});
    await h.engine.answer(code, me, 1, "ארגנטינה");
    const results = await h.next(code);
    expect(results.lastResults!.answers.find((l) => l.playerId === me)).toMatchObject({ points: 10 });
    const bots = results.lastResults!.answers.filter((l) => l.playerId !== me);
    expect(bots.map((l) => [l.verdict, l.strike])).toEqual([["empty", false], ["empty", false], ["empty", false]]);
    expect(results.players.every((p) => p.strikes === 0)).toBe(true);
  });

  it("cost no one a strike when the validator is down and no one can vote", async () => {
    const { h, code, me } = await soloWithBots(
      {},
      { validate: async () => ({ result: "unavailable", key: "" }), words: async () => [] },
    );
    await h.next(code);
    await h.engine.answer(code, me, 1, "ארגנטינה");
    const results = await h.next(code);
    expect(h.names(code)).not.toContain("vote:start");
    expect(results.lastResults!.answers.find((l) => l.playerId === me)).toMatchObject({ verdict: "unknown", final: "invalid", strike: false });
    expect(results.players.every((p) => p.strikes === 0 && !p.eliminated)).toBe(true);
  });

  it("ask for no words while no person is connected (a closed tab)", async () => {
    let lookups = 0;
    const { h, code, me } = await soloWithBots({}, { words: async () => (lookups++, ["אוסטריה"]) });
    await h.store.updateRoom(code, (r) => ({ ...r, players: r.players.map((p) => (p.id === me ? { ...p, connected: false } : p)) }));
    const round = await h.next(code);
    expect(round.phase).toBe("round");
    expect(lookups).toBe(0);
    expect(round.botAnswers!.answers).toEqual({});
  });

  it("end a game with bots only, without another round (a room a pod from before bots kept)", async () => {
    const { h, code, me } = await soloWithBots();
    // An older pod marks the last person left instead of deleting the room.
    await h.store.updateRoom(code, (r) => ({ ...r, players: r.players.map((p) => (p.id === me ? { ...p, left: true } : p)) }));
    const room = await h.next(code);
    expect(room).toMatchObject({ phase: "ended", round: 0 });
  });

  it("use stored answers only for the round they were planned for (a round an older pod started)", async () => {
    const { h, code } = await soloWithBots({ MAX_ROUNDS: "1" });
    await h.next(code);
    // As if a pod without bots had started this round: the previous round's answers left in place.
    await h.store.updateRoom(code, (r) => ({ ...r, botAnswers: { round: 0, answers: r.botAnswers!.answers } }));
    const results = await h.next(code);
    const botLines = results.lastResults!.answers.filter((l) => results.players.find((p) => p.id === l.playerId)?.bot);
    expect(botLines.map((l) => [l.verdict, l.strike])).toEqual([["empty", false], ["empty", false], ["empty", false]]);
  });

  it("never vote, and no vote waits on them: a solo player's unknown answer is rejected at once", async () => {
    const { h, code, me } = await soloWithBots();
    await h.next(code);
    await h.engine.answer(code, me, 1, "אטלנטיס");
    const after = await h.next(code);
    expect(after.phase).toBe("results");
    expect(h.names(code)).not.toContain("vote:start");
    expect(after.lastResults!.answers.find((l) => l.playerId === me)).toMatchObject({ verdict: "unknown", final: "invalid", strike: true });
  });

  it("still let a second player vote on an unknown answer", async () => {
    const h = engineHarness();
    const a = await h.engine.joinQuickplay("דני", "conn-1");
    const b = await h.engine.joinQuickplay("רותי", "conn-2");
    const code = a.room.code;
    await h.engine.addBots(code, a.player.id);
    await h.next(code);
    await h.engine.answer(code, a.player.id, 1, "אטלנטיס");
    const voting = await h.next(code);
    expect(voting.phase).toBe("voting");
    await h.engine.vote(code, b.player.id, 1, a.player.id, true);
    const after = await h.next(code);
    expect(after.lastResults!.answers.find((l) => l.playerId === a.player.id)).toMatchObject({ final: "valid" });
  });

  it("end the game once no human is still in it", async () => {
    const { h, code, me } = await soloWithBots({ MAX_STRIKES: "1", MAX_ROUNDS: "5" });
    await h.next(code); // round 1: the player answers nothing and is out
    let room = await h.next(code); // results
    expect(room.players.find((p) => p.id === me)!.eliminated).toBe(true);
    room = await h.next(code); // the results' pause ends: no human left in the game
    expect(room.phase).toBe("ended");
    expect(room.round).toBe(1);
  });

  it("don't keep a room alive: the last human to leave ends it", async () => {
    const { h, code, me } = await soloWithBots();
    await h.next(code);
    await h.engine.leave(code, me);
    expect(await h.store.getRoom(code)).toBeNull();

    // Before the game too.
    const h2 = engineHarness();
    const solo = await h2.engine.joinQuickplay("דני", "conn-1");
    await h2.engine.addBots(solo.room.code, solo.player.id);
    await h2.engine.leave(solo.room.code, solo.player.id);
    expect(await h2.store.getRoom(solo.room.code)).toBeNull();
    expect(await h2.store.openQuickplayRoom()).toBeNull();
  });

  it("come along to a new game with the same players, which its host can start at once", async () => {
    const { h, code, me } = await soloWithBots({ MAX_ROUNDS: "1" });
    let room = await h.next(code);
    while (room.phase !== "ended") room = await h.next(code);
    const names = room.players.filter((p) => p.bot).map((p) => p.nickname);
    const seat = await h.engine.rematch(code, me, "conn-2");
    expect(seat.room).toMatchObject({ type: "private", hostId: seat.player.id });
    const bots = seat.room.players.filter((p) => p.bot);
    expect(bots.map((p) => p.nickname)).toEqual(names);
    expect(bots.every((b) => b.score === 0 && !room.players.some((p) => p.id === b.id))).toBe(true);
    await h.engine.start(seat.room.code, seat.player.id);
    const next = await h.next(seat.room.code);
    expect(next).toMatchObject({ phase: "round", round: 1 });
    // The new game's bots answer too (the harness's validator has two words for them).
    expect(Object.values(next.botAnswers!.answers).sort()).toEqual(["אוסטריה", "ארגנטינה"]);
  });

  it("get names no player in the room has, and different words in a round", () => {
    const rng = () => 0.5;
    const bots = newBots(3, ["בוטי", "Dani"], 0, rng);
    expect(bots.map((b) => b.nickname)).not.toContain("בוטי");
    expect(new Set(bots.map((b) => b.nickname)).size).toBe(3);
    const answers = botAnswers(bots, ["א", "ב", "ב", "ג", "ד"], () => 0);
    expect(new Set(Object.values(answers)).size).toBe(3);
    // A miss is rare, and possible.
    expect(Object.values(botAnswers(bots, ["א", "ב", "ג"], () => 0.99))).toEqual(["", "", ""]);
  });
});
