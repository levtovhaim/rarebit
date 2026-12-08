// Bots (ADR 0127), as apps/game/src/bots.ts has them: server-made players that fill a quick-play room's
// free seats, so one person can play a whole game now. They have no connection and no resume token, never
// vote, and answer each round with a word of the round's list. Unlike the real ones, they never miss a
// round: the real game's bots answer nothing now and then (a strike, like anyone's empty answer).
import { randomInt, randomUUID } from "node:crypto";

/** Bots fill a quick-play room up to this many players: a solo player gets 3. */
export const BOT_TABLE = 4;

/** The real game's names: each one a valid nickname (2-16 characters). */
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
];

/** How many bots to add: up to BOT_TABLE players in all, at least one, never more than the free seats. */
export function botCount(present, free) {
  return Math.min(free, Math.max(1, BOT_TABLE - present));
}

function shuffled(items) {
  const out = [...items];
  for (let i = out.length - 1; i > 0; i--) {
    const j = randomInt(i + 1);
    [out[i], out[j]] = [out[j], out[i]];
  }
  return out;
}

/** A bot: always connected, never left, no connection of its own. */
export function newBot(nickname) {
  return { id: randomUUID(), nickname, score: 0, strikes: 0, eliminated: false, left: false, connected: true, conn: null, bot: true };
}

/** `count` bots with names no one in `taken` has (compared as nicknames are). */
export function newBots(count, taken) {
  const used = new Set([...taken].map((n) => n.toLocaleLowerCase("he")));
  return shuffled(BOT_NAMES)
    .filter((n) => !used.has(n.toLocaleLowerCase("he")))
    .slice(0, count)
    .map(newBot);
}

/** Each bot's answer for a round: a different word of `words` each; "" for a bot left without one. */
export function botAnswers(bots, words) {
  const pool = shuffled([...new Set(words)]);
  return new Map(bots.map((b) => [b.id, pool.shift() ?? ""]));
}
