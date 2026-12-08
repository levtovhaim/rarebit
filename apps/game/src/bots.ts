// Bots (ADR 0127): server-made players that fill a quick-play room's empty seats, so one person can
// play a whole game alone. Scripted, no model. A round's bot answers are decided when the round
// starts and written into the room in the same compare-and-set step as the round itself, so
// whichever pod evaluates the round scores them, after any pod restart; no timer or process holds
// bot state. Bots have no resume token, never vote, and nothing waits on them.
import { playerId } from "./ids.js";
import type { Player } from "./rules.js";

/** Bots fill a quick-play room up to this many players: a solo player gets 3. */
export const BOT_TABLE = 4;
/** The chance a bot gives no answer in a round: a strike, like anyone's empty answer. */
export const BOT_MISS = 0.15;
/** Words asked of the validator per round: one per bot, plus spares. */
export const SPARE_WORDS = 2;

/** Playful names, each 2-16 characters as a nickname must be. Bots are always shown as bots ("בוט"). */
export const BOT_NAMES = [
  "בוטי",
  "רובוטל",
  "מילונית",
  "שועל המילים",
  "קפטן אלף",
  "פרופ' אות",
  "זריזה",
  "נמלת מילים",
  "צביקה הבוט",
  "בוטבוטון",
  "אלפונסו",
  "גברת תשבץ",
] as const;

export const isBot = (p: Pick<Player, "bot">): boolean => p.bot === true;

/** How many bots to add: up to BOT_TABLE players in all, at least one, never more than the free seats. */
export function botCount(present: number, free: number): number {
  return Math.min(free, Math.max(1, BOT_TABLE - present));
}

function shuffled<T>(items: readonly T[], rng: () => number): T[] {
  const out = [...items];
  for (let i = out.length - 1; i > 0; i--) {
    const j = Math.floor(rng() * (i + 1));
    [out[i], out[j]] = [out[j]!, out[i]!];
  }
  return out;
}

function bot(nickname: string, now: number): Player {
  return {
    id: playerId(),
    nickname,
    score: 0,
    strikes: 0,
    eliminated: false,
    left: false,
    connected: true,
    joinedAt: now,
    conn: null,
    bot: true,
  };
}

/** `count` bots with names no player in `taken` has (compared as nicknames are). */
export function newBots(count: number, taken: Iterable<string>, now: number, rng: () => number): Player[] {
  const used = new Set([...taken].map((n) => n.toLocaleLowerCase("he")));
  return shuffled(BOT_NAMES, rng)
    .filter((n) => !used.has(n.toLocaleLowerCase("he")))
    .slice(0, count)
    .map((n) => bot(n, now));
}

/** The same bots for a new game (a rematch, ADR 0123): same names, new ids, fresh scores. */
export function sameBots(bots: Player[], now: number): Player[] {
  return bots.filter(isBot).map((b) => bot(b.nickname, now));
}

/**
 * Each bot's answer for a round: a different list word each, or "" (a miss, BOT_MISS of the time: a
 * strike, as anyone's empty answer). A bot left without a word, because the validator gave fewer words
 * than bots or none (it was down), gets no entry: the round excuses it (no strike), since no one chose
 * that miss.
 */
export function botAnswers(bots: Player[], words: string[], rng: () => number): Record<string, string> {
  const pool = shuffled([...new Set(words)], rng);
  const out: Record<string, string> = {};
  for (const b of bots) {
    const miss = rng() >= 1 - BOT_MISS;
    const word = miss ? "" : pool.shift();
    if (word !== undefined) out[b.id] = word;
  }
  return out;
}
