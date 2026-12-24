// The room's vote on an unknown answer (ADR 0193): every vote counts, a voter's once; it ends as soon as everyone
// has voted, a moment later when only people who dropped are missing, or when its time is up; and the results say how
// many voted each way. The engine on its in-memory store; the Redis script and several pods are tested against Redis
// in game.integration.test.ts.
import { describe, expect, it } from "vitest";
import { GRACE_MS, VOTE_RETURN_MS } from "../src/engine.js";
import { snapshot } from "../src/room.js";
import { countVotes, voteWaitsFor, type Player } from "../src/rules.js";
import { readVotes } from "../src/store.js";
import { engineHarness } from "./engine-harness.js";

type Harness = ReturnType<typeof engineHarness>;
type Seat = Awaited<ReturnType<Harness["engine"]["createPrivate"]>>;

const VOTE_MS = 15_000;

/**
 * A game of `count` people whose room is at round 1's vote: the first `authors` of them answered an unknown word,
 * the others a valid one. Round 1's vote has its whole time in front of it.
 */
async function atTheVote(count: number, { authors = 1, quickplay = false, env = {} as Record<string, string> } = {}) {
  const h = engineHarness({ VOTE_SECONDS: "15", MAX_ROUNDS: "3", QUICKPLAY_MIN_PLAYERS: String(Math.min(count, 8)), ...env });
  const seats: Seat[] = [];
  for (let i = 0; i < count; i++) {
    if (quickplay) seats.push(await h.engine.joinQuickplay(`שחקן ${i + 1}`, `conn-${i}`));
    else if (i === 0) seats.push(await h.engine.createPrivate("שחקן 1", "conn-0"));
    else seats.push(await h.engine.joinPrivate(seats[0]!.room.code, `שחקן ${i + 1}`, `conn-${i}`));
  }
  const code = seats[0]!.room.code;
  const ids = seats.map((s) => s.player.id);
  if (!quickplay) await h.engine.start(code, ids[0]!);
  expect(await h.next(code)).toMatchObject({ phase: "round", round: 1 });
  await toTheVote(h, code, ids, 1, authors);
  const vote = (voter: number, accept: boolean, owner = 0) => h.engine.vote(code, ids[voter]!, 1, ids[owner]!, accept);
  /** Milliseconds the vote still has. */
  const left = async () => {
    const room = await h.room(code);
    expect(room.phase).toBe("voting");
    return room.deadline! - h.now();
  };
  /** The round's result lines, by seat, once the vote ends. */
  const lines = async () => {
    const results = await h.next(code);
    expect(results.phase).toBe("results");
    return ids.map((id) => results.lastResults!.answers.find((a) => a.playerId === id)!);
  };
  return { h, code, seats, ids, vote, left, lines };
}

/** Answers the running round and closes it: the first `authors` with an unknown word, so the room votes. */
async function toTheVote(h: Harness, code: string, ids: string[], round: number, authors = 1) {
  for (const [i, id] of ids.entries()) await h.engine.answer(code, id, round, i < authors ? "אטלנטיס" : "אוסטריה");
  const room = await h.next(code);
  expect(room).toMatchObject({ phase: "voting", round });
  expect(room.deadline! - h.now()).toBe(VOTE_MS);
}

describe("counting the vote", () => {
  it.each([{ quickplay: true }, { quickplay: false }])("counts every vote, whoever casts it (quick play: $quickplay)", async ({ quickplay }) => {
    const g = await atTheVote(4, { quickplay });
    for (const voter of [1, 2, 3]) await g.vote(voter, true);
    expect([...(await g.h.store.votes(g.code, 1)).get(g.ids[0]!)!]).toEqual([1, 2, 3].map((i) => [g.ids[i], true]));
    expect((await g.lines())[0]).toMatchObject({ verdict: "unknown", final: "valid", points: 10, votes: { yes: 3, no: 0 } });
  });

  it("counts a changed vote once, as it was last", async () => {
    const g = await atTheVote(4);
    await g.vote(1, false);
    await g.vote(1, true);
    await g.vote(2, true);
    await g.vote(3, false);
    expect((await g.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 2, no: 1 } });
  });

  it.each([
    { name: "a tie", votes: [true, false], count: { yes: 1, no: 1 } },
    { name: "more against", votes: [false, false], count: { yes: 0, no: 2 } },
    { name: "nobody voting", votes: [], count: { yes: 0, no: 0 } },
  ])("rejects an answer on $name, with a strike", async ({ votes, count }) => {
    const g = await atTheVote(3);
    for (const [i, accept] of votes.entries()) await g.vote(i + 1, accept);
    expect((await g.lines())[0]).toMatchObject({ final: "invalid", points: 0, strike: true, votes: count });
  });

  it("shows the count to the players, on the voted answers only, and keeps it out of the answers stream", async () => {
    const g = await atTheVote(3);
    await g.vote(1, true);
    const lines = await g.lines();
    expect(lines.map((l) => l.votes)).toEqual([{ yes: 1, no: 0 }, undefined, undefined]);
    const sent = g.h.events.find((e) => e.event === "round:results")!.payload as { answers: { playerId: string; votes?: object }[] };
    const seen = snapshot(await g.h.room(g.code), g.h.now()).lastResults!;
    for (const answers of [sent.answers, seen.answers]) {
      expect(answers.map((a) => a.votes)).toEqual([{ yes: 1, no: 0 }, undefined, undefined]);
      expect(answers.filter((a) => "votes" in a)).toHaveLength(1);
    }
    expect(g.h.store.stream).toHaveLength(3);
    expect(g.h.store.stream.every((e) => !("votes" in e))).toBe(true);
    expect(g.h.store.stream[0]!.verdict).toBe("accepted");
  });

  it("reads a vote as an older pod wrote it, and a voter once", () => {
    const votes = readVotes([
      ["a:b:5f1c", "1"], // "<owner>:<voter>:<address hash>", from before ADR 0193
      ["a:c", "0"],
      ["b:c", "1"],
      ["a:b", "0"], // the same voter again
    ]);
    expect([...votes].map(([owner, cast]) => [owner, [...cast]])).toEqual([
      ["a", [["b", false], ["c", false]]],
      ["b", [["c", true]]],
    ]);
    expect(countVotes(votes.get("a")!.values())).toEqual({ yes: 0, no: 2 });
  });
});

describe("ending the vote early", () => {
  it("ends once everyone who can vote has, and tells the room", async () => {
    const g = await atTheVote(3);
    g.h.tick(4_000);
    await g.vote(1, true);
    expect(await g.left()).toBe(VOTE_MS - 4_000); // the third player hasn't voted
    const before = g.h.events.length;
    await g.vote(2, true);
    expect(await g.left()).toBe(0);
    expect(g.h.events.slice(before)).toEqual([
      expect.objectContaining({ event: "room:state", payload: expect.objectContaining({ phase: "voting", deadline: g.h.now() }) }),
    ]);
    // The sweeper takes it from there, as at any deadline.
    g.h.tick(GRACE_MS);
    await g.h.engine.advance(g.code);
    expect((await g.h.room(g.code)).phase).toBe("results");
  });

  it("waits for a vote on every answer, and for no author on their own", async () => {
    const g = await atTheVote(3, { authors: 2 }); // the first two players' answers are both open
    await g.vote(2, true, 0);
    await g.vote(2, true, 1);
    await g.vote(0, true, 1);
    expect(await g.left()).toBe(VOTE_MS); // the second player hasn't voted on the first one's
    await g.vote(1, false, 0);
    expect(await g.left()).toBe(0);
    expect((await g.lines()).map((l) => l.votes)).toEqual([{ yes: 1, no: 1 }, { yes: 2, no: 0 }, undefined]);
  });

  it("waits for a player who is out of the game: they vote too", async () => {
    const g = await atTheVote(3);
    await g.h.store.updateRoom(g.code, (r) => ({ ...r, players: r.players.map((p) => (p.id === g.ids[2] ? { ...p, eliminated: true } : p)) }));
    await g.vote(1, true);
    expect(await g.left()).toBe(VOTE_MS);
    await g.vote(2, true);
    expect(await g.left()).toBe(0);
  });

  it("doesn't wait for bots", async () => {
    const h = engineHarness({ VOTE_SECONDS: "15" });
    const a = await h.engine.joinQuickplay("דני", "conn-1");
    const b = await h.engine.joinQuickplay("רותי", "conn-2");
    const code = a.room.code;
    await h.engine.addBots(code, a.player.id);
    await h.next(code);
    await h.engine.answer(code, a.player.id, 1, "אטלנטיס");
    expect((await h.next(code)).phase).toBe("voting");
    await h.engine.vote(code, b.player.id, 1, a.player.id, true);
    expect((await h.room(code)).deadline).toBe(h.now());
  });

  it("waits only a moment for a player who dropped: before the last vote, or as the last one it waited for", async () => {
    const before = await atTheVote(4);
    await before.h.engine.disconnected(before.code, before.ids[3]!, "conn-3");
    await before.vote(1, true);
    expect(await before.left()).toBe(VOTE_MS); // the third player is here, and hasn't voted
    await before.vote(2, true);
    expect(await before.left()).toBe(VOTE_RETURN_MS);

    const after = await atTheVote(4);
    await after.vote(1, true);
    await after.vote(2, true);
    expect(await after.left()).toBe(VOTE_MS);
    await after.h.engine.disconnected(after.code, after.ids[3]!, "conn-3");
    expect(await after.left()).toBe(VOTE_RETURN_MS);
    expect((await after.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 2, no: 0 } });
  });

  it("never gives a player who dropped more than the vote's own time", async () => {
    const g = await atTheVote(3);
    g.h.tick(VOTE_MS - 2_000);
    await g.vote(1, true);
    await g.h.engine.disconnected(g.code, g.ids[2]!, "conn-2");
    expect(await g.left()).toBe(2_000);
  });

  it("survives everyone's page reloading at once, after one early vote: they come back and vote (a rollout)", async () => {
    const g = await atTheVote(4);
    g.h.tick(2_000);
    await g.vote(1, false);
    await g.h.engine.disconnected(g.code, g.ids[2]!, "conn-2");
    expect(await g.left()).toBe(VOTE_MS - 2_000); // the fourth player is still here
    await g.h.engine.disconnected(g.code, g.ids[3]!, "conn-3");
    expect(await g.left()).toBe(VOTE_RETURN_MS);
    g.h.tick(2_000);
    const back = await g.h.engine.resume(g.code, g.ids[2]!, g.seats[2]!.token, "conn-2b");
    expect(back.room.deadline! - g.h.now()).toBe(VOTE_MS - 4_000); // the whole time again, and their page gets it
    expect(await g.left()).toBe(VOTE_MS - 4_000);
    await g.h.engine.resume(g.code, g.ids[3]!, g.seats[3]!.token, "conn-3b");
    await g.vote(2, true);
    expect(await g.left()).toBe(VOTE_MS - 4_000);
    await g.vote(3, true);
    expect(await g.left()).toBe(0);
    expect((await g.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 2, no: 1 } });
  });

  it("doesn't give the time back for a player who had voted, while only others who dropped are missing", async () => {
    const g = await atTheVote(4);
    for (const i of [1, 2]) await g.vote(i, true);
    for (const i of [2, 3]) await g.h.engine.disconnected(g.code, g.ids[i]!, `conn-${i}`);
    expect(await g.left()).toBe(VOTE_RETURN_MS);
    g.h.tick(1_000);
    await g.h.engine.resume(g.code, g.ids[2]!, g.seats[2]!.token, "conn-2b");
    expect(await g.left()).toBe(VOTE_RETURN_MS - 1_000);
  });

  it("opens with only that moment when nobody who could vote is connected, every round", async () => {
    const h = engineHarness({ VOTE_SECONDS: "15", MAX_ROUNDS: "3" });
    const a = await h.engine.createPrivate("דני", "conn-1");
    const b = await h.engine.joinPrivate(a.room.code, "רותי", "conn-2");
    const code = a.room.code;
    await h.engine.start(code, a.player.id);
    await h.next(code);
    await h.engine.disconnected(code, b.player.id, "conn-2"); // closed the tab, without leaving
    for (const round of [1, 2]) {
      await h.engine.answer(code, a.player.id, round, "אטלנטיס");
      const room = await h.next(code);
      expect(room).toMatchObject({ phase: "voting", round });
      expect(room.deadline! - h.now()).toBe(VOTE_RETURN_MS);
      const start = h.events.filter((e) => e.event === "vote:start").at(-1)!.payload as { deadline: number };
      expect(start.deadline).toBe(room.deadline);
      expect((await h.next(code)).phase).toBe("results");
      expect((await h.next(code)).phase).toBe("round");
    }
  });

  it("ignores the end of an earlier vote that an older pod left in the room", async () => {
    const g = await atTheVote(3);
    // An older pod's vote sets no end of its own, so the room still carries round 0's.
    await g.h.store.updateRoom(g.code, (r) => ({ ...r, voteEnds: g.h.now() - 60_000 }));
    await g.vote(1, true);
    expect(await g.left()).toBe(VOTE_MS);
    await g.h.engine.disconnected(g.code, g.ids[2]!, "conn-2");
    await g.h.engine.resume(g.code, g.ids[2]!, g.seats[2]!.token, "conn-2b");
    expect(await g.left()).toBe(VOTE_RETURN_MS);
  });

  it("doesn't wait for a player who left, and counts the vote of one who voted first", async () => {
    const g = await atTheVote(4);
    await g.vote(1, true);
    await g.h.engine.leave(g.code, g.ids[1]!);
    await g.vote(2, true);
    expect(await g.left()).toBe(VOTE_MS);
    await g.h.engine.leave(g.code, g.ids[3]!);
    expect(await g.left()).toBe(0);
    expect((await g.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 2, no: 0 } });
  });

  it("waits a moment for the only one who could vote, and gives them the vote's time once they're back", async () => {
    const g = await atTheVote(2);
    await g.h.engine.disconnected(g.code, g.ids[1]!, "conn-1");
    expect(await g.left()).toBe(VOTE_RETURN_MS);
    g.h.tick(3_000);
    await g.h.engine.resume(g.code, g.ids[1]!, g.seats[1]!.token, "conn-1b");
    expect(await g.left()).toBe(VOTE_MS - 3_000);
    await g.vote(1, true);
    expect(await g.left()).toBe(0);
    expect((await g.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 1, no: 0 } });
  });

  it("keeps the vote, and lets it run its time, when the check itself fails", async () => {
    const g = await atTheVote(2);
    const votes = g.h.store.votes;
    g.h.store.votes = async () => {
      throw new Error("redis is away");
    };
    await g.vote(1, true); // acknowledged: it's stored
    g.h.store.votes = votes;
    expect(await g.left()).toBe(VOTE_MS);
    expect((await g.lines())[0]).toMatchObject({ final: "valid", votes: { yes: 1, no: 0 } });
  });

  /** Runs `meanwhile` once, between a vote's own write and the end of its check: what another pod did then. */
  function during(h: Harness, meanwhile: () => Promise<unknown>) {
    const votes = h.store.votes;
    h.store.votes = async (...args: Parameters<typeof votes>) => {
      h.store.votes = votes;
      const read = await votes(...args);
      await meanwhile();
      return read;
    };
  }

  it("ends when the last two votes land at once on two pods", async () => {
    const g = await atTheVote(3);
    const other = g.h.pod();
    // This pod's check read the votes before the other pod's vote was in, so only the other pod's sees both.
    during(g.h, () => other.engine.vote(g.code, g.ids[2]!, 1, g.ids[0]!, true));
    await g.vote(1, true);
    expect(await g.left()).toBe(0);
    expect((await g.lines())[0]).toMatchObject({ votes: { yes: 2, no: 0 } });
  });

  it("leaves the next round's vote alone when a check comes late", async () => {
    const g = await atTheVote(2);
    during(g.h, async () => {
      await g.h.next(g.code); // round 1's results
      await g.h.next(g.code); // round 2
      await toTheVote(g.h, g.code, g.ids, 2);
    });
    await g.vote(1, true); // round 1's vote is done, but its check finishes in round 2's
    expect(await g.h.room(g.code)).toMatchObject({ phase: "voting", round: 2 });
    expect(await g.left()).toBe(VOTE_MS);
    // A vote sent for a round that's over is refused.
    await expect(g.vote(1, true)).rejects.toMatchObject({ code: "not_voting" });
  });
});

describe("voteWaitsFor", () => {
  const person = (id: string, over: Partial<Player> = {}): Player => ({
    id,
    nickname: id,
    score: 0,
    strikes: 0,
    eliminated: false,
    left: false,
    connected: true,
    joinedAt: 0,
    conn: id,
    ...over,
  });
  const cast = (...pairs: string[]) => readVotes(pairs.map((p) => [p, "1"]));

  it.each([
    { name: "nobody voted", players: [person("a"), person("b")], open: ["a"], votes: cast(), want: "connected" },
    { name: "the only voter did", players: [person("a"), person("b")], open: ["a"], votes: cast("a:b"), want: "nobody" },
    { name: "one of two voters did", players: [person("a"), person("b"), person("c")], open: ["a"], votes: cast("a:b"), want: "connected" },
    { name: "one of two answers has its votes", players: [person("a"), person("b")], open: ["a", "b"], votes: cast("a:b"), want: "connected" },
    { name: "each voted on the other's", players: [person("a"), person("b")], open: ["a", "b"], votes: cast("a:b", "b:a"), want: "nobody" },
    { name: "a bot is in the room", players: [person("a"), person("b"), person("x", { bot: true })], open: ["a"], votes: cast("a:b"), want: "nobody" },
    { name: "someone who can't vote left", players: [person("a"), person("b"), person("c", { left: true })], open: ["a"], votes: cast("a:b"), want: "nobody" },
    { name: "someone dropped", players: [person("a"), person("b"), person("c", { connected: false })], open: ["a"], votes: cast("a:b"), want: "dropped" },
    { name: "someone dropped after voting", players: [person("a"), person("b", { connected: false })], open: ["a"], votes: cast("a:b"), want: "nobody" },
    {
      name: "someone dropped, and someone here hasn't voted",
      players: [person("a"), person("b"), person("c", { connected: false })],
      open: ["a"],
      votes: cast(),
      want: "connected",
    },
    { name: "every voter dropped before voting", players: [person("a"), person("b", { connected: false })], open: ["a"], votes: cast(), want: "dropped" },
    {
      name: "one answer waits for a dropped player's vote",
      players: [person("a"), person("b", { connected: false })],
      open: ["a", "b"],
      votes: cast("b:a"),
      want: "dropped",
    },
    { name: "the author of the only open answer dropped", players: [person("a", { connected: false }), person("b")], open: ["a"], votes: cast("a:b"), want: "nobody" },
    { name: "nobody in the room can vote", players: [person("a"), person("b", { left: true })], open: ["a"], votes: cast(), want: "nobody" },
    { name: "nothing is open", players: [person("a"), person("b")], open: [], votes: cast(), want: "nobody" },
  ])("$name: $want", ({ players, open, votes, want }) => {
    expect(voteWaitsFor(players, open, votes)).toBe(want);
  });
});
