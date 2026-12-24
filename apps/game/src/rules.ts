// The game's rules as pure functions: scoring, strikes, the end of the game, winners, the vote,
// and which (category, letter) a round uses. No I/O, so every rule is unit tested directly.

/** The 22 letters a round can use (final forms never start a word). */
export const LETTERS = "אבגדהוזחטיכלמנסעפצקרשת";

export const MAX_PLAYERS = 8;
export const MIN_PRIVATE_PLAYERS = 2;
export const POINTS_UNIQUE = 10;
export const POINTS_SHARED = 5;
export const MAX_RARITY_BONUS = 5;

export interface Player {
  id: string;
  nickname: string;
  score: number;
  strikes: number;
  eliminated: boolean;
  left: boolean;
  connected: boolean;
  joinedAt: number;
  /** The socket id of the player's current connection, so a late disconnect from an old one is ignored. */
  conn: string | null;
  /** A bot the server plays (ADR 0127): no connection, no token, never votes. Absent for players. */
  bot?: boolean;
  /**
   * The seat was given up from the final ranking (ADR 0131): it stays in the ranking as it finished, but
   * can't be resumed or move to a rematch. Absent otherwise; never sent to clients.
   */
  gaveUp?: boolean;
}

/** What evaluation said about one player's answer. */
export type Verdict = "valid" | "invalid" | "unknown" | "empty" | "blocked";

export interface Evaluated {
  playerId: string;
  answer: string;
  verdict: Verdict;
  /** Why it's "invalid", when the players are told: a word of a category this one refuses (ADR 0194). */
  reason?: "refused";
  /** The validator's comparison key: answers with the same key count as the same answer. */
  key: string;
  /** For "unknown" answers, the room vote's outcome. */
  accepted?: boolean;
  /** And its count, when the room had a vote on it. */
  votes?: VoteCount;
  /**
   * Scores nothing but costs no strike: an answer nobody could judge (ADR 0127). That's a bot left
   * without a word (the lookup failed or the list ran short), or, in a game with bots and no one to
   * vote, an answer the validator couldn't check.
   */
  excused?: boolean;
}

export interface Scored extends Evaluated {
  final: "valid" | "invalid";
  points: number;
  strike: boolean;
}

export interface CategoryInfo {
  id: string;
  name: string;
  letters: string[];
}

export function isActive(p: Player): boolean {
  return !p.eliminated && !p.left;
}

/**
 * Valid and unique in the room: 10. Valid but shared (same key as another valid answer): 5. Plus a
 * rarity bonus of 0 to 5. Anything not valid scores nothing and is a strike, unless it's excused. An
 * unknown answer the room accepted counts as valid.
 */
export function scoreRound(evaluated: Evaluated[], rarityBonus: (key: string) => number = () => 0): Scored[] {
  const finals = evaluated.map((e) => ({
    ...e,
    final: (e.verdict === "valid" || (e.verdict === "unknown" && e.accepted === true) ? "valid" : "invalid") as
      | "valid"
      | "invalid",
  }));
  const sameKey = new Map<string, number>();
  for (const e of finals) {
    if (e.final === "valid") sameKey.set(e.key, (sameKey.get(e.key) ?? 0) + 1);
  }
  return finals.map((e) => {
    if (e.final === "invalid") return { ...e, points: 0, strike: e.excused !== true };
    const base = sameKey.get(e.key) === 1 ? POINTS_UNIQUE : POINTS_SHARED;
    const bonus = Math.max(0, Math.min(MAX_RARITY_BONUS, Math.round(rarityBonus(e.key))));
    return { ...e, points: base + bonus, strike: false };
  });
}

/** Adds the round's points and strikes. 3 strikes eliminates a player, who keeps their points. */
export function applyScores(players: Player[], scored: Scored[], maxStrikes: number): Player[] {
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
 * (ADR 0127) it also ends once no human is still in it: nobody is left to play for.
 */
export function isGameOver(players: Player[], round: number, maxRounds: number): boolean {
  const active = players.filter(isActive);
  if (round >= maxRounds || active.length <= 1) return true;
  return players.some((p) => p.bot === true) && !active.some((p) => p.bot !== true);
}

/**
 * The highest total wins, eliminated or not; then fewer strikes; still tied, they share the win. A player
 * who left during the game keeps their points but can't win (ADR 0131): only those who stayed to the end
 * can, while anyone did.
 */
export function winners(players: Player[]): string[] {
  const stayed = players.filter((p) => !p.left);
  const ranked = [...(stayed.length > 0 ? stayed : players)].sort((a, b) => b.score - a.score || a.strikes - b.strikes);
  const top = ranked[0];
  if (!top) return [];
  return ranked.filter((p) => p.score === top.score && p.strikes === top.strikes).map((p) => p.id);
}

/**
 * Standings for display: score, then fewer strikes, then nickname. Players who left during the game come
 * after everyone who stayed, in the same order among themselves (ADR 0131).
 */
export function standings(players: Player[]): Player[] {
  return [...players].sort(
    (a, b) =>
      Number(a.left) - Number(b.left) ||
      b.score - a.score ||
      a.strikes - b.strikes ||
      a.nickname.localeCompare(b.nickname, "he"),
  );
}

/** A round's votes: answer owner -> voter -> accept. */
export type Votes = ReadonlyMap<string, ReadonlyMap<string, boolean>>;

/** How the votes on one answer went: shown with the round's results (ADR 0193). */
export interface VoteCount {
  yes: number;
  no: number;
}

export function countVotes(cast: Iterable<boolean>): VoteCount {
  const count = { yes: 0, no: 0 };
  for (const accept of cast) count[accept ? "yes" : "no"]++;
  return count;
}

/** A majority of the votes cast accepts; no votes, or a tie, rejects. */
export function voteAccepted({ yes, no }: VoteCount): boolean {
  return yes > no;
}

/**
 * Whom the vote on the `open` answers (their owners' ids) still waits for (ADR 0193). Every person in the room,
 * eliminated or not, can vote on each one that isn't their own; bots never do, and nobody waits for a player who
 * left. "connected": at least one of those who haven't is here. "dropped": only people whose connection dropped are
 * missing, and they may be back in a moment. "nobody": everyone has voted, or nobody could.
 */
export function voteWaitsFor(players: Player[], open: string[], votes: Votes): "connected" | "dropped" | "nobody" {
  const missing = players.filter(
    (p) => p.bot !== true && !p.left && open.some((owner) => owner !== p.id && !votes.get(owner)?.has(p.id)),
  );
  if (missing.length === 0) return "nobody";
  return missing.some((p) => p.connected) ? "connected" : "dropped";
}

/**
 * Picks the next round: a random category first (so large categories don't dominate), then a
 * random letter of it that this game hasn't used with that category. `used` holds "category:letter"
 * pairs. When every pair is used, any pair goes again.
 */
export function pickRound(
  categories: CategoryInfo[],
  used: ReadonlySet<string>,
  rng: () => number = Math.random,
): { category: CategoryInfo; letter: string } | null {
  const playable = categories.filter((c) => c.letters.length > 0);
  if (playable.length === 0) return null;
  const fresh = playable
    .map((c) => ({ c, letters: c.letters.filter((l) => !used.has(`${c.id}:${l}`)) }))
    .filter((x) => x.letters.length > 0);
  const pool = fresh.length > 0 ? fresh : playable.map((c) => ({ c, letters: c.letters }));
  const choice = pool[Math.floor(rng() * pool.length)]!;
  const letter = choice.letters[Math.floor(rng() * choice.letters.length)]!;
  return { category: choice.c, letter };
}

/**
 * A nickname: 2 to 16 Hebrew or Latin letters, digits, spaces, hyphens, underscores or
 * apostrophes. Only the scripts the offensive-word filter reads: a Cyrillic or Greek look-alike
 * letter would pass it unseen.
 */
export function cleanNickname(raw: string): string | null {
  const nick = raw.normalize("NFC").trim().replace(/\s+/g, " ");
  const length = [...nick].length;
  if (length < 2 || length > 16) return null;
  if (!/^[א-תA-Za-z0-9 _'-]+$/.test(nick)) return null;
  return nick;
}

export const MAX_ANSWER_CHARS = 64;

/** An answer as stored: trimmed, at most MAX_ANSWER_CHARS characters, empty when blank. */
export function cleanAnswer(raw: string): string {
  return [...raw.normalize("NFC").trim().replace(/\s+/g, " ")].slice(0, MAX_ANSWER_CHARS).join("");
}
