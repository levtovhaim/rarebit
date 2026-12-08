// Answers for a round, read from the word lists the validator loads (data/categories/*.json), so a test
// answers whatever letter and category the game picked. Any listed word that starts with the round's
// letter is valid; plain one-word answers come first, then words with spaces, then the rest (a geresh,
// a hyphen), since some categories have letters with nothing but names like ג'ון לנון.
import { readFileSync, readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";

interface CategoryFile {
  id: string;
  name: string;
  lists: Array<{ words: string[] }>;
}

const dir = fileURLToPath(new URL("../../../data/categories/", import.meta.url));

/** Lower is better: a plain word, then Hebrew words with spaces, then anything else. */
function rank(word: string): number {
  if (/^[א-ת]{2,}$/.test(word)) return 0;
  if (/^[א-ת]+( [א-ת]+)+$/.test(word)) return 1;
  return 2;
}

/** Every category, by the name a round shows: its words, best first. */
const byName: Map<string, string[]> = new Map(
  readdirSync(dir)
    .filter((f) => f.endsWith(".json"))
    .map((f) => JSON.parse(readFileSync(dir + f, "utf8")) as CategoryFile)
    .map((c) => [c.name, [...new Set(c.lists.flatMap((l) => l.words))].sort((a, b) => rank(a) - rank(b))]),
);

function words(category: string): string[] {
  const list = byName.get(category);
  if (!list) throw new Error(`no category named ${category} in data/categories`);
  return list;
}

/** `n` different listed words for this category that start with the letter (repeated only if the list has fewer). */
export function validAnswers(category: string, letter: string, n: number): string[] {
  const found = words(category).filter((w) => w.startsWith(letter));
  if (found.length === 0) throw new Error(`no word for ${category} starting with ${letter} in data/categories`);
  return Array.from({ length: n }, (_, i) => found[i % found.length]!);
}

/**
 * An answer that starts with the round's letter and is no word of any list, nor one letter away from one
 * (the validator accepts one-edit typos from four letters on): the validator can't rule on it, so the room
 * votes on it. The fake game does the same (tests/fake-game/README.md).
 */
export function unknownAnswer(letter: string): string {
  return `${letter}קשקשבלבל`;
}

/**
 * A plain listed word for this category that starts with another letter: the validator rules it wrong
 * (wrong_letter) without a vote. Never ו or י, which spelling variants can double or drop.
 */
export function wrongLetterAnswer(category: string, letter: string): string {
  const word = words(category).find((w) => rank(w) === 0 && !w.startsWith(letter) && !/^[וי]/.test(w));
  if (!word) throw new Error(`no plain word for ${category} starting with another letter than ${letter}`);
  return word;
}
