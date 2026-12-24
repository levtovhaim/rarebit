import assert from "node:assert/strict";
import { test } from "node:test";
import { applyScores, cleanAnswer, cleanNickname, countVotes, isGameOver, pickRound, scoreRound, seededRandom, standings, voteAccepted, winners } from "../lib/rules.mjs";

const player = (id, extra = {}) => ({ id, nickname: id, score: 0, strikes: 0, eliminated: false, left: false, connected: true, ...extra });

test("scoreRound: unique 10, shared 5, invalid a strike, an accepted unknown counts as valid", () => {
  const scored = scoreRound([
    { playerId: "a", answer: "כלב", verdict: "valid", key: "כלב" },
    { playerId: "b", answer: "כלב", verdict: "valid", key: "כלב" },
    { playerId: "c", answer: "כריש", verdict: "valid", key: "כריש" },
    { playerId: "d", answer: "כסא", verdict: "invalid", key: "כסא" },
    { playerId: "e", answer: "כלבלב", verdict: "unknown", key: "כלבלב", accepted: true },
    { playerId: "f", answer: "כוכו", verdict: "unknown", key: "כוכו", accepted: false },
    { playerId: "g", answer: "", verdict: "empty", key: "" },
  ]);
  assert.deepEqual(
    scored.map((s) => [s.playerId, s.final, s.points, s.strike]),
    [
      ["a", "valid", 5, false],
      ["b", "valid", 5, false],
      ["c", "valid", 10, false],
      ["d", "invalid", 0, true],
      ["e", "valid", 10, false],
      ["f", "invalid", 0, true],
      ["g", "invalid", 0, true],
    ],
  );
});

test("applyScores: strikes eliminate, points stay, players out of the game are untouched", () => {
  const players = [player("a", { strikes: 2 }), player("b"), player("c", { left: true })];
  const scored = [
    { playerId: "a", points: 0, strike: true },
    { playerId: "b", points: 10, strike: false },
    { playerId: "c", points: 10, strike: false },
  ];
  const after = applyScores(players, scored, 3);
  assert.deepEqual(after.map((p) => [p.id, p.score, p.strikes, p.eliminated]), [
    ["a", 0, 3, true],
    ["b", 10, 0, false],
    ["c", 0, 0, false],
  ]);
});

test("isGameOver, winners and standings", () => {
  assert.equal(isGameOver([player("a"), player("b")], 3, 3), true);
  assert.equal(isGameOver([player("a"), player("b", { eliminated: true })], 1, 3), true);
  assert.equal(isGameOver([player("a"), player("b")], 1, 3), false);
  assert.deepEqual(winners([player("a", { score: 20, strikes: 1 }), player("b", { score: 20 }), player("c", { score: 5 })]), ["b"]);
  assert.deepEqual(winners([player("a", { score: 20 }), player("b", { score: 20 })]).sort(), ["a", "b"]);
  assert.deepEqual(standings([player("ב", { score: 5 }), player("א", { score: 5 }), player("ג", { score: 9 })]).map((p) => p.id), ["ג", "א", "ב"]);
  // A player who left keeps their points, ranks after everyone who stayed and can't win (ADR 0131).
  assert.deepEqual(winners([player("a", { score: 40, left: true }), player("b", { score: 20 })]), ["b"]);
  assert.deepEqual(winners([player("a", { score: 40, left: true }), player("b", { score: 20, left: true })]), ["a"]);
  assert.deepEqual(standings([player("a", { score: 40, left: true }), player("b", { score: 5 }), player("c", { score: 9 })]).map((p) => p.id), ["c", "b", "a"]);
});

test("voteAccepted: a majority of the votes cast; a tie or no votes rejects", () => {
  assert.equal(voteAccepted(countVotes([true])), true);
  assert.equal(voteAccepted(countVotes([true, false])), false);
  assert.equal(voteAccepted(countVotes([])), false);
  assert.equal(voteAccepted(countVotes([true, true, false])), true);
  assert.deepEqual(countVotes([true, true, false]), { yes: 2, no: 1 });
});

test("cleanNickname and cleanAnswer", () => {
  assert.equal(cleanNickname("  דנה   כהן "), "דנה כהן");
  assert.equal(cleanNickname("a"), null);
  assert.equal(cleanNickname("Ivan_Иван"), null); // Cyrillic
  assert.equal(cleanNickname("x".repeat(17)), null);
  assert.equal(cleanAnswer("  תל   אביב "), "תל אביב");
  assert.equal([...cleanAnswer("א".repeat(100))].length, 64);
});

test("pickRound: the same seed gives the same rounds, without repeating a pair until all are used", () => {
  const categories = [
    { id: "x", letters: ["א", "ב"] },
    { id: "y", letters: ["ג"] },
    { id: "z", letters: [] },
  ];
  const play = (seed) => {
    const rng = seededRandom(seed);
    const used = new Set();
    return Array.from({ length: 4 }, () => {
      const { category, letter } = pickRound(categories, used, rng);
      used.add(`${category.id}:${letter}`);
      return `${category.id}:${letter}`;
    });
  };
  const a = play(1);
  assert.deepEqual(a, play(1));
  assert.equal(new Set(a.slice(0, 3)).size, 3); // three playable pairs, each once
  assert.ok(!a.some((p) => p.startsWith("z:")));
  assert.equal(pickRound([{ id: "z", letters: [] }], new Set(), Math.random), null);
});
