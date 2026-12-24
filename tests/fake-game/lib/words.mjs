// The word lists and the verdict on an answer, read straight from data/categories/*.json.
//
// This is a simplification of the validator (apps/validator, native/hebrew-normalize): an answer
// is valid when its comparison key equals the key of a listed word for the category. The
// validator also accepts spelling variants (ktiv male: שולחן = שלחן) and one-edit typos from four
// letters on, so an answer it accepts can be "unknown" here and go to the room vote. Tests that
// depend on those matches belong to the real stack only.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

/** The 22 letters a round can use (final forms never start a word). */
export const LETTERS = "אבגדהוזחטיכלמנסעפצקרשת";

/** A letter needs this many entries in a category before rounds use it (the validator's MinLetterWords). */
export const MIN_LETTER_WORDS = 3;

/** "Did you mean …?" is offered only for answers this long (in key letters), as the validator does. */
const MIN_SUGGEST_LETTERS = 4;
const MAX_SUGGEST_EDITS = 2;

const FINALS = { ך: "כ", ם: "מ", ן: "נ", ף: "פ", ץ: "צ" };

/**
 * The comparison key, close to native/hebrew-normalize's: niqqud, cantillation and other
 * combining marks removed; final letters as regular ones; Latin letters lowercase without
 * diacritics; spaces, punctuation and anything else dropped. NFC and NFD input give the same key.
 */
export function normalize(text) {
  return text
    .normalize("NFD")
    .replace(/\p{M}/gu, "")
    .normalize("NFC")
    .toLowerCase()
    .replace(/[ךםןףץ]/g, (f) => FINALS[f])
    .replace(/[^א-תa-z0-9]/g, "");
}

/**
 * Loads every category file in `dir`, sorted by id: { id, name, kind, letters, entries, keys, refused }.
 * `letters` are the round letters with at least MIN_LETTER_WORDS entries, like the validator's
 * GET /v1/categories. `refused` holds the keys of the categories the file's `refuses` names (ADR 0194).
 */
export function loadCategories(dir) {
  const files = readdirSync(dir).filter((f) => f.endsWith(".json")).sort();
  const categories = [];
  for (const file of files) {
    const data = JSON.parse(readFileSync(join(dir, file), "utf8"));
    if (typeof data.id !== "string" || typeof data.name !== "string" || !Array.isArray(data.lists)) {
      throw new Error(`${file}: not a category file (id, name and lists are required)`);
    }
    const keys = new Map(); // key -> the first listed word with it
    for (const list of data.lists) {
      for (const word of list.words ?? []) {
        const key = normalize(String(word));
        if (key && !keys.has(key)) keys.set(key, String(word));
      }
    }
    const perLetter = new Map();
    for (const key of keys.keys()) perLetter.set(key[0], (perLetter.get(key[0]) ?? 0) + 1);
    const letters = [...LETTERS].filter((l) => (perLetter.get(l) ?? 0) >= MIN_LETTER_WORDS);
    // Entries in alphabetical order of the word: ties in suggestions go to the first, as in the validator.
    const entries = [...keys].map(([key, word]) => ({ word, key })).sort((a, b) => (a.word < b.word ? -1 : a.word > b.word ? 1 : 0));
    categories.push({ id: data.id, name: data.name, kind: data.kind ?? "regular", letters, entries, keys, refuses: data.refuses ?? [] });
  }
  for (const category of categories) {
    category.refused = new Set(category.refuses.flatMap((id) => {
      const other = categories.find((c) => c.id === id);
      if (!other) throw new Error(`${category.id}.json: refuses "${id}", which isn't another category`);
      return [...other.keys.keys()];
    }));
  }
  return categories.sort((a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
}

/**
 * The verdict on a non-empty answer: "valid" (listed), "invalid" (no letters left, the wrong first
 * letter, or listed in a category this one refuses, with `reason: "refused"`) or "unknown" (not
 * listed: the room votes on it). `key` groups identical answers.
 */
export function validate(category, letter, answer) {
  const key = normalize(answer);
  if (key === "" || key[0] !== letter) return { verdict: "invalid", key };
  if (category.keys.has(key)) return { verdict: "valid", key };
  if (category.refused.has(key)) return { verdict: "invalid", reason: "refused", key };
  return { verdict: "unknown", key };
}

/**
 * "Did you mean …?" for an answer that matched nothing: the closest listed word with the same
 * first letter, at most one edit away for a four-letter key and two from five letters on; null
 * when none is that close. The validator's rule (ADR 0050), on this file's simpler matching.
 */
export function suggest(category, letter, answer) {
  const { verdict, key } = validate(category, letter, answer);
  if (verdict !== "unknown") return null;
  const length = [...key].length;
  if (length < MIN_SUGGEST_LETTERS) return null;
  const limit = length === MIN_SUGGEST_LETTERS ? 1 : MAX_SUGGEST_EDITS;
  const target = [...key];
  let best = null;
  let bestEdits = limit + 1;
  for (const entry of category.entries) {
    if (entry.key[0] !== letter) continue;
    const candidate = [...entry.key];
    if (Math.abs(candidate.length - length) > limit) continue;
    const d = edits(target, candidate);
    if (d < bestEdits) {
      best = entry.word;
      bestEdits = d;
    }
  }
  return best;
}

/** Optimal string alignment distance: insert, delete, replace, or swap two neighbours, one each. */
export function edits(a, b) {
  let before = new Array(b.length + 1).fill(0);
  let prev = Array.from({ length: b.length + 1 }, (_, j) => j);
  let cur = new Array(b.length + 1).fill(0);
  for (let i = 1; i <= a.length; i++) {
    cur[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const cost = a[i - 1] === b[j - 1] ? 0 : 1;
      cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
      if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) cur[j] = Math.min(cur[j], before[j - 2] + 1);
    }
    [before, prev, cur] = [prev, cur, before];
  }
  return prev[b.length];
}
