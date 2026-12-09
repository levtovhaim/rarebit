// A fairness rule for quick-play votes (ADR 0144): in a public room, a vote cast from the address of the
// answer's author doesn't count, and voters who share an address count as one, the last vote from it.
// Private rooms count every vote, as before. The engine on its in-memory store; the Redis script is
// tested against Redis in game.integration.test.ts.
import { describe, expect, it } from "vitest";
import { addressHash } from "../src/ids.js";
import { engineHarness } from "./engine-harness.js";

const X = "203.0.113.1";
const Y = "203.0.113.2";
const Z = "198.51.100.7";
const W = "2001:db8:1:2::/64";

/**
 * A quick-play game of one player per address, all in one public room: the first answers an unknown word,
 * the others a valid one, and the room is at the vote on the first one's answer.
 */
async function atTheVote(addresses: string[]) {
  const h = engineHarness({ QUICKPLAY_MIN_PLAYERS: "3" });
  const seats: Awaited<ReturnType<typeof h.engine.joinQuickplay>>[] = [];
  for (const [i, address] of addresses.entries()) seats.push(await h.engine.joinQuickplay(`שחקן ${i + 1}`, `conn-${i}`, address));
  const code = seats[0]!.room.code;
  expect(new Set(seats.map((s) => s.room.code))).toEqual(new Set([code]));
  expect(await h.next(code)).toMatchObject({ phase: "round", round: 1 });
  await h.engine.answer(code, seats[0]!.player.id, 1, "אטלנטיס");
  for (const s of seats.slice(1)) await h.engine.answer(code, s.player.id, 1, "אוסטריה");
  expect(await h.next(code)).toMatchObject({ phase: "voting" });
  const author = seats[0]!.player.id;
  const vote = (i: number, accept: boolean) => h.engine.vote(code, seats[i]!.player.id, 1, author, accept);
  /** The author's line once the vote ends. */
  const outcome = async () => {
    const room = await h.next(code);
    return room.lastResults!.answers.find((a) => a.playerId === author)!;
  };
  const discounted = async () =>
    Object.fromEntries((await h.metrics.votesDiscountedTotal.get()).values.map((v) => [String(v.labels.reason), v.value]));
  return { h, code, seats, author, vote, outcome, discounted };
}

describe("quick-play votes by address (ADR 0144)", () => {
  it("doesn't count a vote cast from the author's address, though it's acknowledged", async () => {
    const g = await atTheVote([X, X, Y, Z]);
    await g.vote(1, true); // the author's address: acknowledged, not counted
    await g.vote(2, false);
    await g.vote(3, true);
    expect((await g.h.store.votes(g.code, 1)).get(g.author)).toHaveLength(2);
    // Counted: one no, one yes, a tie, so rejected. With the author's own address counted it would pass, 2 to 1.
    expect(await g.outcome()).toMatchObject({ verdict: "unknown", final: "invalid", points: 0 });
    expect(await g.discounted()).toEqual({ author_address: 1 });
  });

  it("counts the voters on one address once: the last vote from it", async () => {
    const g = await atTheVote([X, Y, Y, Z]);
    await g.vote(1, true);
    await g.vote(2, false); // the same address as the vote before: it replaces it
    await g.vote(3, true);
    expect([...((await g.h.store.votes(g.code, 1)).get(g.author) ?? [])].sort()).toEqual([false, true]);
    // A tie, so rejected. Each seat counted on its own would accept it, 2 to 1.
    expect(await g.outcome()).toMatchObject({ final: "invalid", points: 0 });
    expect(await g.discounted()).toEqual({ shared_address: 1 });
  });

  it("still lets a voter change their own vote, counted once", async () => {
    const g = await atTheVote([X, Y, Z]);
    await g.vote(1, false);
    await g.vote(1, true);
    await g.vote(2, true);
    expect((await g.h.store.votes(g.code, 1)).get(g.author)).toEqual([true, true]);
    expect(await g.outcome()).toMatchObject({ final: "valid", points: 10 });
    expect(await g.discounted()).toEqual({});
  });

  it("takes a seat's address from its latest connection", async () => {
    const g = await atTheVote([X, Y, Z]);
    // The second player comes back from the author's network: from now on their vote doesn't count.
    await g.h.engine.resume(g.code, g.seats[1]!.player.id, g.seats[1]!.token, "conn-1b", X);
    await g.vote(1, true);
    await g.vote(2, false);
    expect(await g.outcome()).toMatchObject({ final: "invalid" });
    expect(await g.discounted()).toEqual({ author_address: 1 });
  });

  it("groups an IPv6 /64 like one address, and nobody whose address couldn't be read", async () => {
    const g = await atTheVote([W, W, "invalid", "invalid", Z]);
    await g.vote(1, true); // the author's /64
    await g.vote(2, true);
    await g.vote(3, true); // "invalid" is no address: counted on its own
    await g.vote(4, false);
    expect((await g.h.store.votes(g.code, 1)).get(g.author)).toHaveLength(3);
    expect(await g.outcome()).toMatchObject({ final: "valid" });
    expect(await g.discounted()).toEqual({ author_address: 1 });
  });

  it("counts every vote in a private room, whatever the addresses", async () => {
    const h = engineHarness({ MAX_ROUNDS: "3" });
    const host = await h.engine.createPrivate("דני", "conn-a");
    const code = host.room.code;
    const guest = await h.engine.joinPrivate(code, "רותי", "conn-b");
    const third = await h.engine.joinPrivate(code, "נועה", "conn-c");
    // A resume passes the address, as the socket does: a private room keeps none.
    await h.engine.resume(code, guest.player.id, guest.token, "conn-b2", X);
    await h.engine.resume(code, host.player.id, host.token, "conn-a2", X);
    await h.engine.start(code, host.player.id);
    await h.next(code);
    await h.engine.answer(code, host.player.id, 1, "אטלנטיס");
    await h.next(code);
    await h.engine.vote(code, guest.player.id, 1, host.player.id, true);
    await h.engine.vote(code, third.player.id, 1, host.player.id, true);
    expect((await h.store.votes(code, 1)).get(host.player.id)).toEqual([true, true]);
    expect((await h.metrics.votesDiscountedTotal.get()).values).toEqual([]);
  });
});

describe("addressHash", () => {
  it("is a fixed-length hex hash that depends on the room's salt, and never holds the address", () => {
    const a = addressHash("salt-1", X);
    expect(a).toMatch(/^[0-9a-f]{32}$/);
    expect(addressHash("salt-1", X)).toBe(a);
    expect(addressHash("salt-2", X)).not.toBe(a);
    expect(addressHash("salt-1", Y)).not.toBe(a);
    expect(a).not.toContain("203");
  });
});
