// The offensive-word filter for nicknames and answers (ADR 0128). A blocked nickname is refused at
// join; a blocked answer is scored as invalid (a strike), like any other answer that isn't a word.
// The terms are data (blocklist.json), reviewed like any other content; this file only matches.
//
// A text is compared in up to three forms (normalize.ts), each as letter runs: a term matches
// where the text has the same letters in the same order and each letter repeated at least as
// often as in the term. A letter typed three times still matches; a word with only one of a
// term's doubled letters doesn't.
import { z } from "zod";
import list from "./blocklist.json" with { type: "json" };
import { fold, form, words, type Form } from "./normalize.js";

export type FilterField = "nickname" | "answer";

/**
 * How a term matches, from the widest to the narrowest:
 * - `anywhere`: inside any text, across spaces and punctuation, in nicknames and answers;
 * - `inNickname`: a whole word, or a word with Hebrew prefix letters (ה, ו, ב, כ, ל, מ, ש) in
 *   nicknames and answers, and inside any word of a nickname;
 * - `word`: a whole word, or a word with Hebrew prefix letters, in nicknames and answers;
 * - `nicknameWord`: a whole word, in nicknames only (everyday words that are real answers).
 * A whole word is also the whole text run together ("a b c"). `allow` lists words that hold a
 * term but aren't offensive: a match inside one of them doesn't count, a whole word always does.
 */
const Blocklist = z.strictObject({
  source: z.string().min(1),
  license: z.enum(["MIT", "CC0-1.0"]),
  anywhere: z.array(z.string()),
  inNickname: z.array(z.string()),
  word: z.array(z.string()),
  nicknameWord: z.array(z.string()),
  allow: z.array(z.string()),
});
type Kind = "anywhere" | "inNickname" | "word" | "nicknameWord";
const KINDS: readonly Kind[] = ["anywhere", "inNickname", "word", "nicknameWord"];

/** Prefix letters a Hebrew word takes: up to three of them (וכשה...). */
const PREFIX = /^[הובכלמש]{1,3}$/;
/** A form other than `plain` reads a Hebrew term only when it keeps this many distinct letter runs: shorter ones meet everyday words. */
const MIN_RUNS_OUTSIDE_PLAIN = 4;

interface Runs {
  /** Each run's letter, in order. */
  key: string;
  /** How many times each run repeats its letter. */
  counts: number[];
}

function runs(s: string): Runs {
  let key = "";
  const counts: number[] = [];
  for (const ch of s) {
    if (key.endsWith(ch)) counts[counts.length - 1]! += 1;
    else {
      key += ch;
      counts.push(1);
    }
  }
  return { key, counts };
}

/** Whether `term` sits in `text` at run `i`, each run at least as long. */
function at(text: Runs, term: Runs, i: number): boolean {
  return text.key.startsWith(term.key, i) && term.counts.every((n, j) => (text.counts[i + j] ?? 0) >= n);
}

function starts(text: Runs, term: Runs): number[] {
  const out: number[] = [];
  for (let i = text.key.indexOf(term.key); i !== -1; i = text.key.indexOf(term.key, i + 1)) {
    if (at(text, term, i)) out.push(i);
  }
  return out;
}

interface Term {
  runs: Runs;
  kind: Kind;
  hebrew: boolean;
}

interface Compiled {
  kind: Form;
  terms: Term[];
  allow: Runs[];
}

const letters = (text: string, kind: Form) => words(form(fold(text), kind), kind !== "layout").compact;

function compile(): Compiled[] {
  const data = Blocklist.parse(list);
  const plain = KINDS.flatMap((kind) =>
    data[kind].map((text) => {
      const compact = letters(text, "plain");
      if (compact.length < 2) throw new Error(`blocklist.json: "${text}" (${kind}) has fewer than 2 letters`);
      return { text, kind, compact, hebrew: /[א-ת]/.test(compact) };
    }),
  );
  const allowIn = (kind: Form) => data.allow.map((text) => runs(letters(text, kind === "layout" ? "plain" : kind)));
  return [
    { kind: "plain", terms: plain.map((t) => ({ runs: runs(t.compact), kind: t.kind, hebrew: t.hebrew })), allow: allowIn("plain") },
    {
      kind: "skeleton",
      terms: plain
        .filter((t) => t.hebrew)
        .map((t) => ({ runs: runs(letters(t.text, "skeleton")), kind: t.kind, hebrew: true, plain: t.compact }))
        .filter((t) => t.runs.key.length >= MIN_RUNS_OUTSIDE_PLAIN && t.runs.key !== runs(t.plain).key),
      allow: allowIn("skeleton"),
    },
    {
      // Latin keys typed for Hebrew letters: the text is read as Hebrew, the terms as written.
      kind: "layout",
      terms: plain
        .filter((t) => t.hebrew && runs(t.compact).key.length >= MIN_RUNS_OUTSIDE_PLAIN)
        .map((t) => ({ runs: runs(t.compact), kind: t.kind, hebrew: true })),
      allow: allowIn("layout"),
    },
  ];
}

const FORMS = compile();

/** The text's words in one form, with the allowed words' spans found once per word. */
class Reading {
  private readonly excusing = new Map<Runs, [number, number][]>();
  readonly compact: Runs;
  readonly tokens: Runs[];

  constructor(
    formed: string,
    latin: boolean,
    private readonly allow: Runs[],
  ) {
    const w = words(formed, latin);
    this.compact = runs(w.compact);
    this.tokens = w.tokens.map(runs);
  }

  get empty(): boolean {
    return this.compact.key === "";
  }

  /** A match of `term` at run `i` of `text` that no allowed word around it excuses. */
  private counts(text: Runs, term: Runs, i: number): boolean {
    let spans = this.excusing.get(text);
    if (!spans) {
      spans = this.allow.flatMap((a) => starts(text, a).map((s): [number, number] => [s, s + a.key.length]));
      this.excusing.set(text, spans);
    }
    const end = i + term.key.length;
    return !spans.some(([s, e]) => s <= i && end <= e);
  }

  whole(term: Runs): boolean {
    const same = (t: Runs) => t.key === term.key && at(t, term, 0);
    return same(this.compact) || this.tokens.some(same);
  }

  /** A word that is Hebrew prefix letters and then the term. */
  prefixed(term: Runs): boolean {
    return this.tokens.some((t) => {
      const i = t.key.length - term.key.length;
      return PREFIX.test(t.key.slice(0, Math.max(i, 0))) && at(t, term, i) && this.counts(t, term, i);
    });
  }

  insideCompact(term: Runs): boolean {
    return starts(this.compact, term).some((i) => this.counts(this.compact, term, i));
  }

  insideWord(term: Runs): boolean {
    return this.tokens.some((t) => starts(t, term).some((i) => this.counts(t, term, i)));
  }
}

/**
 * Whether a reading holds a term. Only the plain form reads `anywhere` terms across spaces: in
 * the other forms two innocent words run together meet them too often (without vav and yod,
 * "כיסא" and the next word's first letters can spell a two-word term).
 */
function blockedIn(r: Reading, terms: Term[], field: FilterField, acrossWords: boolean): boolean {
  return terms.some((t) => {
    if (t.kind === "nicknameWord") return field === "nickname" && r.whole(t.runs);
    if (r.whole(t.runs)) return true;
    if (t.kind === "anywhere") return acrossWords ? r.insideCompact(t.runs) : r.insideWord(t.runs);
    if (t.hebrew && r.prefixed(t.runs)) return true;
    return t.kind === "inNickname" && field === "nickname" && r.insideWord(t.runs);
  });
}

export function isBlocked(text: string, field: FilterField): boolean {
  const folded = fold(text);
  const latinLetters = /[a-z]/.test(folded);
  return FORMS.some((f) => {
    if (f.kind === "layout" && !latinLetters) return false;
    const r = new Reading(form(folded, f.kind), f.kind !== "layout", f.allow);
    return !r.empty && blockedIn(r, f.terms, field, f.kind === "plain");
  });
}
