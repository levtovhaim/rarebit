// The game's rules, as apps/game/src/rules.ts has them: nicknames, answers, scoring, strikes, the
// end of the game, winners, the vote and the choice of each round. Kept in step by hand; the
// shared browser suite and `npm test` here catch a drift in what players see.

export const MAX_PLAYERS = 8;
export const MIN_PRIVATE_PLAYERS = 2;
export const POINTS_UNIQUE = 10;
export const POINTS_SHARED = 5;
export const MAX_ANSWER_CHARS = 64;

export function isActive(p) {
  return !p.eliminated && !p.left;
}

/** 2 to 16 Hebrew or Latin letters, digits, spaces, hyphens, underscores or apostrophes; null otherwise. */
export function cleanNickname(raw) {
  const nick = raw.normalize("NFC").trim().replace(/\s+/g, " ");
  const length = [...nick].length;
  if (length < 2 || length > 16) return null;
  if (!/^[א-תA-Za-z0-9 _'-]+$/.test(nick)) return null;
  return nick;
}

/** An answer as stored: trimmed, at most MAX_ANSWER_CHARS characters, empty when blank. */
export function cleanAnswer(raw) {
  return [...raw.normalize("NFC").trim().replace(/\s+/g, " ")].slice(0, MAX_ANSWER_CHARS).join("");
}

/**
 * Valid and unique in the room: 10. Valid and shared (same key as another valid answer): 5. No
 * rarity bonus here (the real game adds 0 until its rarity table exists). Anything not valid
 * scores nothing and is a strike; an unknown answer the room accepted counts as valid.
 */
export function scoreRound(evaluated) {
  const finals = evaluated.map((e) => ({
    ...e,
    final: e.verdict === "valid" || (e.verdict === "unknown" && e.accepted === true) ? "valid" : "invalid",
  }));
  const sameKey = new Map();
  for (const e of finals) if (e.final === "valid") sameKey.set(e.key, (sameKey.get(e.key) ?? 0) + 1);
  return finals.map((e) => {
    if (e.final === "invalid") return { ...e, points: 0, strike: true };
    return { ...e, points: sameKey.get(e.key) === 1 ? POINTS_UNIQUE : POINTS_SHARED, strike: false };
  });
}

/** Adds the round's points and strikes; `maxStrikes` strikes eliminates a player, who keeps their points. */
export function applyScores(players, scored, maxStrikes) {
  const byPlayer = new Map(scored.map((s) => [s.playerId, s]));
  return players.map((p) => {
    const s = byPlayer.get(p.id);
    if (!s || !isActive(p)) return p;
    const strikes = p.strikes + (s.strike ? 1 : 0);
    return { ...p, score: p.score + s.points, strikes, eliminated: strikes >= maxStrikes };
  });
}

/**
 * The game ends after the last round, or when at most one player is still in it. In a game with bots
 * (ADR 0127) it also ends once no person is still in it.
 */
export function isGameOver(players, round, maxRounds) {
  const active = players.filter(isActive);
  if (round >= maxRounds || active.length <= 1) return true;
  return players.some((p) => p.bot === true) && !active.some((p) => p.bot !== true);
}

/**
 * The highest total wins, eliminated or not; then fewer strikes; still tied, they share the win. A player
 * who left during the game keeps their points but can't win (ADR 0131), while anyone stayed.
 */
export function winners(players) {
  const stayed = players.filter((p) => !p.left);
  const ranked = [...(stayed.length > 0 ? stayed : players)].sort((a, b) => b.score - a.score || a.strikes - b.strikes);
  const top = ranked[0];
  if (!top) return [];
  return ranked.filter((p) => p.score === top.score && p.strikes === top.strikes).map((p) => p.id);
}

/** Standings for display: those who stayed, then those who left (ADR 0131); each by score, fewer strikes, nickname. */
export function standings(players) {
  return [...players].sort(
    (a, b) => Number(a.left) - Number(b.left) || b.score - a.score || a.strikes - b.strikes || a.nickname.localeCompare(b.nickname, "he"),
  );
}

/** How the votes on one answer went, as the round's results show it (ADR 0193). */
export function countVotes(cast) {
  const count = { yes: 0, no: 0 };
  for (const accept of cast) count[accept ? "yes" : "no"]++;
  return count;
}

/** A majority of the votes cast accepts; no votes, or a tie, rejects. */
export function voteAccepted({ yes, no }) {
  return yes > no;
}

/**
 * Whether the vote on the `open` answers (their owners' ids) can end before its time (ADR 0193): every person who
 * is connected and still in the room has voted on each one that isn't their own, and no answer that someone in
 * the room could vote on is still without a vote.
 */
export function everyoneVoted(players, open, votes) {
  const people = players.filter((p) => p.bot !== true && !p.left);
  return open.every((owner) => {
    const voters = people.filter((p) => p.id !== owner);
    if (voters.length === 0) return true;
    const cast = votes.get(owner);
    return cast !== undefined && cast.size > 0 && voters.every((p) => !p.connected || cast.has(p.id));
  });
}

/**
 * The next round: a random category, then a random letter of it this game hasn't played with it
 * (`used` holds "category:letter" pairs); when every pair is used, any pair goes again.
 */
export function pickRound(categories, used, rng) {
  const playable = categories.filter((c) => c.letters.length > 0);
  if (playable.length === 0) return null;
  const fresh = playable.map((c) => ({ c, letters: c.letters.filter((l) => !used.has(`${c.id}:${l}`)) })).filter((x) => x.letters.length > 0);
  const pool = fresh.length > 0 ? fresh : playable.map((c) => ({ c, letters: c.letters }));
  const choice = pool[Math.floor(rng() * pool.length)];
  const letter = choice.letters[Math.floor(rng() * choice.letters.length)];
  return { category: choice.c, letter };
}

/** A small seeded generator (mulberry32): the same seed gives the same rounds. */
export function seededRandom(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
