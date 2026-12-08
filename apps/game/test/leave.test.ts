// Leaving a game in progress (ADR 0131): the seat is given up for good (its token goes), the others play on,
// nothing waits on the leaver, they keep their points but can't win, and bots alone don't keep a room.
import { describe, expect, it } from "vitest";
import { tokenHash } from "../src/ids.js";
import { snapshot } from "../src/room.js";
import { engineHarness } from "./engine-harness.js";

type Harness = ReturnType<typeof engineHarness>;

/** A private game of three people, started: round 1 is running. */
async function threePlayers(env: Record<string, string> = {}) {
  const h = engineHarness({ MAX_ROUNDS: "3", ...env });
  const host = await h.engine.createPrivate("דני", "conn-a");
  const code = host.room.code;
  const guest = await h.engine.joinPrivate(code, "רותי", "conn-b");
  const third = await h.engine.joinPrivate(code, "נועה", "conn-c");
  await h.engine.start(code, host.player.id);
  await h.next(code); // round 1
  return { h, code, host, guest, third };
}

/** Runs `leave` once, inside the next sweep: after it read the room, before its write (another pod's leave). */
function leaveMidSweep(h: Harness, code: string, ...ids: string[]) {
  const answers = h.store.answers.bind(h.store);
  h.store.answers = async (...args: Parameters<typeof answers>) => {
    h.store.answers = answers;
    for (const id of ids) await h.engine.leave(code, id);
    return answers(...args);
  };
}

const leaves = async (h: Harness) =>
  (await h.metrics.registry.getSingleMetricAsString("game_leaves_total")).split("\n").filter((l) => !l.startsWith("#"));

describe("leaving a game in progress", () => {
  it("gives the seat up for good: out of the game, the token gone, the others play on", async () => {
    const { h, code, host, guest, third } = await threePlayers();
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "אוסטריה"); // the same answer: it would share the points
    await h.engine.answer(code, third.player.id, 1, "ארגנטינה");
    await h.engine.leave(code, guest.player.id);

    const room = await h.room(code);
    expect(room.players.find((p) => p.id === guest.player.id)).toMatchObject({ left: true, connected: false, conn: null });
    expect(await h.store.tokenHash(code, guest.player.id)).toBeNull();
    // Neither the token nor the seat brings them back.
    await expect(h.engine.resume(code, guest.player.id, guest.token, "conn-b2")).rejects.toMatchObject({ code: "bad_token" });
    await expect(h.engine.answer(code, guest.player.id, 1, "ארגנטינה")).rejects.toMatchObject({ code: "not_playing" });
    // Everyone else saw it.
    const pushed = h.events.filter((e) => e.event === "room:state").at(-1)!.payload;
    expect(pushed.players.find((p: { id: string }) => p.id === guest.player.id).left).toBe(true);

    // The round is scored without them: their answer no longer makes the host's a shared one.
    const results = await h.next(code);
    expect(results.lastResults!.answers.map((l) => l.playerId).sort()).toEqual([host.player.id, third.player.id].sort());
    expect(results.lastResults!.answers.find((l) => l.playerId === host.player.id)!.points).toBe(10);
    // And the game goes on with two.
    expect(await h.next(code)).toMatchObject({ phase: "round", round: 2 });
    expect(await leaves(h)).toEqual(['game_leaves_total{when="game"} 1']);
  });

  it("costs the leaver no strikes, and waits for nothing from them", async () => {
    const { h, code, host, guest, third } = await threePlayers({ MAX_STRIKES: "1" });
    await h.engine.leave(code, guest.player.id);
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, third.player.id, 1, "ארגנטינה");
    let room = await h.next(code); // results
    room = await h.next(code); // round 2
    expect(room).toMatchObject({ phase: "round", round: 2 });
    expect(room.players.find((p) => p.id === guest.player.id)).toMatchObject({ strikes: 0, eliminated: false, left: true });
  });

  it("keeps the leaver's points, but the win goes to those who stayed, ranked above them", async () => {
    const { h, code, host, guest, third } = await threePlayers({ MAX_ROUNDS: "2" });
    await h.engine.answer(code, guest.player.id, 1, "אוסטריה"); // 10: the round's only valid answer
    await h.next(code); // results
    await h.next(code); // round 2
    await h.engine.leave(code, guest.player.id);
    await h.engine.answer(code, host.player.id, 2, "אוסטריה"); // 10 - 1 strike, 5 for the third: below the leaver
    let room = await h.next(code);
    while (room.phase !== "ended") room = await h.next(code);

    expect(room.players.find((p) => p.id === guest.player.id)).toMatchObject({ score: 10, left: true });
    expect(room.winners).toEqual([host.player.id]);
    const end = h.events.find((e) => e.event === "game:end")!.payload;
    expect(end.winners).toEqual([host.player.id]);
    expect(end.standings.map((s: { id: string }) => s.id)).toEqual([host.player.id, third.player.id, guest.player.id]);
  });

  it("moves a private room's host role on to someone still in it, never to a bot", async () => {
    const { h, code, host, guest } = await threePlayers();
    await h.engine.leave(code, host.player.id);
    expect((await h.room(code)).hostId).toBe(guest.player.id);
    // The game goes on without its first host.
    await h.next(code);
    expect(await h.next(code)).toMatchObject({ phase: "round", round: 2 });
  });

  it("takes the leaver's answer out of the vote, and ends a vote left with nothing to vote on", async () => {
    const { h, code, host, guest, third } = await threePlayers();
    await h.engine.answer(code, guest.player.id, 1, "אטלנטיס"); // unknown: to the vote
    const voting = await h.next(code);
    expect(voting.phase).toBe("voting");
    const deadline = voting.deadline!;
    await h.engine.vote(code, host.player.id, 1, guest.player.id, true);

    await h.engine.leave(code, guest.player.id);
    const room = await h.room(code);
    expect(room.pending!.map((e) => e.playerId)).not.toContain(guest.player.id);
    expect(snapshot(room, h.now()).voting).toEqual([]);
    expect(room.deadline).toBeLessThan(deadline); // nothing left to vote on: it ends now
    await expect(h.engine.vote(code, third.player.id, 1, guest.player.id, true)).rejects.toMatchObject({ code: "not_found" });

    const results = await h.next(code);
    expect(results.phase).toBe("results");
    expect(results.lastResults!.answers.map((l) => l.playerId)).not.toContain(guest.player.id);
  });

  it("ends the vote now when the only one who could vote leaves, and keeps it while someone can", async () => {
    const { h, code, host, guest, third } = await threePlayers();
    await h.engine.answer(code, host.player.id, 1, "אטלנטיס");
    const voting = await h.next(code);
    await h.engine.leave(code, third.player.id);
    expect((await h.room(code)).deadline).toBe(voting.deadline); // the guest can still vote on it
    await h.engine.leave(code, guest.player.id);
    expect((await h.room(code)).deadline).toBeLessThanOrEqual(h.now()); // only its author is left
    const results = await h.next(code);
    expect(results.lastResults!.answers.find((l) => l.playerId === host.player.id)).toMatchObject({ final: "invalid" });
  });

  it("scores a round without a leave that landed while it was being scored", async () => {
    const { h, code, host, guest, third } = await threePlayers();
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "אוסטריה"); // shared with the host's, if it counted
    await h.engine.answer(code, third.player.id, 1, "ארגנטינה");
    leaveMidSweep(h, code, guest.player.id);
    const results = await h.next(code);
    expect(results.phase).toBe("results");
    expect(results.lastResults!.answers.map((l) => l.playerId).sort()).toEqual([host.player.id, third.player.id].sort());
    expect(results.lastResults!.answers.find((l) => l.playerId === host.player.id)!.points).toBe(10);
    expect(results.players.find((p) => p.id === guest.player.id)).toMatchObject({ left: true, score: 0 });
  });

  it("keeps a leaver's answer out of a vote that starts as they leave, and ends one nobody can vote in", async () => {
    const { h, code, host, guest, third } = await threePlayers();
    await h.engine.answer(code, host.player.id, 1, "אוסטריה");
    await h.engine.answer(code, guest.player.id, 1, "אטלנטיס"); // unknown: it would go to the vote
    await h.engine.answer(code, third.player.id, 1, "ארגנטינה");
    leaveMidSweep(h, code, guest.player.id);
    const voting = await h.next(code);
    expect(voting.pending!.map((e) => e.playerId)).not.toContain(guest.player.id);
    expect(snapshot(voting, h.now()).voting).toEqual([]);
    expect(voting.deadline).toBeLessThanOrEqual(h.now()); // nothing to vote on: the next sweep scores it
    const results = await h.next(code);
    expect(results.lastResults!.answers.map((l) => l.playerId)).not.toContain(guest.player.id);
  });

  it("counts votes cast by those who left; with none, an answer nobody here could check costs no strike", async () => {
    // A vote cast before the voter left still decides.
    const a = await threePlayers();
    await a.h.engine.answer(a.code, a.host.player.id, 1, "אטלנטיס");
    await a.h.next(a.code); // the vote
    await a.h.engine.vote(a.code, a.guest.player.id, 1, a.host.player.id, true);
    await a.h.engine.leave(a.code, a.guest.player.id);
    await a.h.engine.leave(a.code, a.third.player.id);
    let results = await a.h.next(a.code);
    expect(results.lastResults!.answers.find((l) => l.playerId === a.host.player.id)).toMatchObject({ final: "valid", strike: false });

    // The validator was down: the vote would have covered it, but everyone who could vote left.
    const h = engineHarness({ MAX_ROUNDS: "3" }, { validate: async () => ({ result: "unavailable", key: "" }) });
    const host = await h.engine.createPrivate("דני", "conn-a");
    const code = host.room.code;
    const guest = await h.engine.joinPrivate(code, "רותי", "conn-b");
    await h.engine.start(code, host.player.id);
    await h.next(code); // round 1
    await h.engine.answer(code, host.player.id, 1, "אטלנטיס");
    await h.next(code); // the vote
    await h.engine.leave(code, guest.player.id);
    results = await h.next(code);
    expect(results.lastResults!.answers.find((l) => l.playerId === host.player.id)).toMatchObject({ final: "invalid", strike: false });
    expect(results.players.find((p) => p.id === host.player.id)!.strikes).toBe(0);
  });

  it("does nothing when asked again: counted once", async () => {
    const { h, code, guest } = await threePlayers();
    await h.engine.leave(code, guest.player.id);
    const before = h.events.length;
    await h.engine.leave(code, guest.player.id);
    expect(h.events.length).toBe(before);
    expect(await leaves(h)).toEqual(['game_leaves_total{when="game"} 1']);
  });

  it("ends a game with bots, and deletes its room, when its last person leaves mid-round", async () => {
    const h = engineHarness({ MAX_ROUNDS: "5" });
    const me = await h.engine.joinQuickplay("דני", "conn-1");
    const code = me.room.code;
    await h.engine.addBots(code, me.player.id);
    await h.next(code); // round 1, the bots' answers in
    await h.engine.leave(code, me.player.id);

    expect(await h.store.getRoom(code)).toBeNull();
    expect(await h.store.tokenHash(code, me.player.id)).toBeNull();
    expect(await h.store.openQuickplayRoom()).toBeNull();
    // A sweep that comes for it finds nothing to play: no round for the bots alone.
    const before = h.events.length;
    await h.engine.advance(code);
    expect(h.events.length).toBe(before);
    expect(await leaves(h)).toEqual(['game_leaves_total{when="game"} 1']);
  });

  it("keeps a game with bots going while another person is still in it", async () => {
    const h = engineHarness({ MAX_ROUNDS: "5" });
    const a = await h.engine.joinQuickplay("דני", "conn-1");
    const code = a.room.code;
    const b = await h.engine.joinQuickplay("רותי", "conn-2");
    await h.engine.addBots(code, a.player.id);
    await h.next(code);
    await h.engine.leave(code, a.player.id);
    const room = await h.room(code);
    expect(room.players.filter((p) => p.bot)).toHaveLength(2);
    await h.next(code); // results
    expect(await h.next(code)).toMatchObject({ phase: "round", round: 2 });
    void b;
  });

  it("from the final ranking: the seat stays in it as it finished, only its token goes", async () => {
    const { h, code, host, guest, third } = await threePlayers({ MAX_ROUNDS: "1" });
    await h.engine.answer(code, guest.player.id, 1, "אוסטריה");
    let room = await h.next(code);
    while (room.phase !== "ended") room = await h.next(code);
    expect(room.winners).toEqual([guest.player.id]);

    await h.engine.leave(code, guest.player.id);
    room = await h.room(code);
    // Still in the others' final ranking, still the winner: leaving after the end isn't leaving the game.
    expect(room.players.find((p) => p.id === guest.player.id)).toMatchObject({ left: false, connected: false, score: 10 });
    expect(room.winners).toEqual([guest.player.id]);
    expect(await h.store.tokenHash(code, guest.player.id)).toBeNull();
    await expect(h.engine.resume(code, guest.player.id, guest.token, "conn-b2")).rejects.toMatchObject({ code: "bad_token" });
    // A seat given up can't move to a new game with the same players; the others still can.
    await expect(h.engine.rematch(code, guest.player.id, "conn-b2")).rejects.toMatchObject({ code: "not_in_room" });
    await h.engine.rematch(code, host.player.id, "conn-a2");
    // Asked again: nothing more. The room stays until it expires, for those still looking at it.
    await h.engine.leave(code, guest.player.id);
    expect(await leaves(h)).toEqual(['game_leaves_total{when="ended"} 1']);
    expect(await h.store.getRoom(code)).not.toBeNull();
    void third;
  });

  it("from the final ranking: a resume or a rematch racing the leave (another tab) can't take the seat back", async () => {
    const { h, code, guest } = await threePlayers({ MAX_ROUNDS: "1" });
    let room = await h.next(code);
    while (room.phase !== "ended") room = await h.next(code);
    await h.engine.leave(code, guest.player.id);
    // A resume that checked its token before the leave dropped it writes a new one after.
    const raw = "r".repeat(32);
    await h.store.setToken(code, guest.player.id, tokenHash(raw));
    await expect(h.engine.resume(code, guest.player.id, raw, "conn-b2")).rejects.toMatchObject({ code: "not_found" });
    await expect(h.engine.rematch(code, guest.player.id, "conn-b2")).rejects.toMatchObject({ code: "not_in_room" });
    expect((await h.room(code)).players.find((p) => p.id === guest.player.id)).toMatchObject({ connected: false, left: false });
  });

  it("before the game, as before: gone from the room, its token too", async () => {
    const h = engineHarness();
    const host = await h.engine.createPrivate("דני", "conn-a");
    const guest = await h.engine.joinPrivate(host.room.code, "רותי", "conn-b");
    await h.engine.leave(host.room.code, host.player.id);
    const room = await h.room(host.room.code);
    expect(room.players.map((p) => p.id)).toEqual([guest.player.id]);
    expect(room.hostId).toBe(guest.player.id);
    expect(await h.store.tokenHash(host.room.code, host.player.id)).toBeNull();
    expect(await leaves(h)).toEqual(['game_leaves_total{when="lobby"} 1']);
  });
});
