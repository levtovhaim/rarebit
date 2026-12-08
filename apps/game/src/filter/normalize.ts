// The forms the offensive-word filter compares (ADR 0128). The Hebrew rules follow
// native/hebrew-normalize: compatibility decomposition turns presentation forms and wide letters
// into plain letters, the Yiddish ligatures are spelled out, points and cantillation go, and
// final letters compare as regular ones. On top of that, for a filter: zero-width and other
// format characters go, digits, symbols and Cyrillic or Greek letters written for Latin letters
// become those letters, and a text can also be read as Hebrew typed on the Latin keys of a
// Hebrew keyboard.

const FINALS: Record<string, string> = { "ך": "כ", "ם": "מ", "ן": "נ", "ף": "פ", "ץ": "צ" };
/** The Yiddish ligatures have no Unicode decomposition (native/hebrew-normalize spells them out too). */
const LIGATURES: Record<string, string> = { "װ": "וו", "ױ": "וי", "ײ": "יי" };
/** Digits and symbols written for Latin letters, and v written for u. */
const LOOKALIKES: Record<string, string> = {
  "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "6": "g", "7": "t", "8": "b", "9": "g",
  "@": "a", "$": "s", "!": "i", "|": "l", "v": "u",
};
/**
 * Cyrillic and Greek letters drawn like Latin ones. Compatibility decomposition leaves them as
 * they are, so they are mapped before lowercasing, where the two cases can look different (Η, η).
 */
const CONFUSABLES: Record<string, string> = {
  "А": "a", "а": "a", "В": "b", "в": "b", "Е": "e", "е": "e", "Һ": "h", "һ": "h", "Н": "h", "н": "h",
  "І": "i", "і": "i", "Ӏ": "l", "ӏ": "l", "Ј": "j", "ј": "j", "К": "k", "к": "k", "М": "m", "м": "m",
  "О": "o", "о": "o", "Р": "p", "р": "p", "Ԛ": "q", "ԛ": "q", "С": "c", "с": "c", "Ѕ": "s", "ѕ": "s",
  "Т": "t", "т": "t", "У": "y", "у": "y", "Ү": "y", "ү": "y", "Ԝ": "w", "ԝ": "w", "Х": "x", "х": "x",
  "ԁ": "d",
  "Α": "a", "α": "a", "Β": "b", "β": "b", "Ε": "e", "ε": "e", "Ζ": "z", "Η": "h", "η": "n", "Ι": "i",
  "ι": "i", "Κ": "k", "κ": "k", "Μ": "m", "μ": "u", "Ν": "n", "ν": "v", "Ο": "o", "ο": "o", "Ρ": "p",
  "ρ": "p", "Τ": "t", "τ": "t", "Υ": "y", "υ": "u", "Χ": "x", "χ": "x", "ω": "w", "Ϲ": "c", "ϲ": "c",
};
const SCRIPTS = /[Ͱ-ϿЀ-ԯ]/g;
/** What the keys of a US keyboard type in the standard Israeli layout (SI 1452). */
const LAYOUT: Record<string, string> = {
  a: "ש", b: "נ", c: "ב", d: "ג", e: "ק", f: "כ", g: "ע", h: "י", i: "ן", j: "ח", k: "ל", l: "ך", m: "צ",
  n: "מ", o: "ם", p: "פ", q: "/", r: "ר", s: "ד", t: "א", u: "ו", v: "ה", w: "'", x: "ס", y: "ט", z: "ז",
  ",": "ת", ".": "ץ", ";": "ף",
};
/** Marks (niqqud, cantillation, accents after decomposition) and format characters (zero-width, bidi). */
const MARKS = /[\p{M}\p{Cf}]/gu;
const LETTER = /^[a-zא-ת]$/;
const SPACE = /^\s$/u;

/** Every form starts here: NFC, then compatibility decomposition, no marks, Latin look-alikes, lowercase. */
export function fold(text: string): string {
  return text
    .normalize("NFC")
    .normalize("NFKD")
    .replace(/[װ-ײ]/g, (c) => LIGATURES[c] ?? c)
    .replace(MARKS, "")
    .replace(SCRIPTS, (c) => CONFUSABLES[c] ?? c)
    .toLowerCase()
    .replace(MARKS, "");
}

/**
 * The ways a folded text is read:
 * - `plain`: as written, with the look-alikes mapped;
 * - `skeleton`: `plain` without vav and yod, so full and defective spellings meet;
 * - `layout`: its Latin keys read as the Hebrew letters they type.
 */
export type Form = "plain" | "skeleton" | "layout";

/** A folded text in one form: letters, " " between words, "." for any other character. */
export function form(folded: string, kind: Form): string {
  let out = "";
  for (const c of folded) {
    let ch = kind === "layout" ? (LAYOUT[c] ?? c) : (LOOKALIKES[c] ?? c);
    ch = FINALS[ch] ?? ch;
    if (kind === "skeleton" && (ch === "ו" || ch === "י")) continue;
    out += LETTER.test(ch) ? ch : SPACE.test(ch) ? " " : ".";
  }
  return out;
}

export interface Words {
  /** The words, read three ways: split at any non-letter; joined across punctuation; single letters run together. */
  tokens: string[];
  /** All the letters run together. */
  compact: string;
}

/** The words of a text in one form. `latin` folds ph to f, which only the Latin-letter forms read. */
export function words(formed: string, latin: boolean): Words {
  const swap = (w: string) => (latin ? w.replaceAll("ph", "f") : w);
  const pieces = formed.split(/[ .]+/).filter(Boolean);
  const joined = formed.replaceAll(".", "").split(" ").filter(Boolean);
  const tokens = new Set([...pieces, ...joined, ...singlesRunTogether(pieces)].map(swap));
  return { tokens: [...tokens], compact: swap(pieces.join("")) };
}

/** "f u c k" → "fuck": runs of two or more one-letter words. */
function singlesRunTogether(pieces: string[]): string[] {
  const out: string[] = [];
  let run = "";
  for (const p of pieces) {
    if (p.length === 1) {
      run += p;
      continue;
    }
    if (run.length > 1) out.push(run);
    run = "";
  }
  if (run.length > 1) out.push(run);
  return out;
}

const KEY_NIQQUD = /[֑-ֽֿ-ׇ]/g; // points and cantillation
const KEY_LOOKALIKES: Record<string, string> = { "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "@": "a", "$": "s" };

/**
 * All the letters of a text run together: Hebrew without niqqud or final letters, lowercase a-z,
 * a few digit look-alikes. The engine groups unknown answers by it, so changing it changes
 * scoring: the filter has its own forms above.
 */
export function filterCompact(text: string): string {
  return text
    .normalize("NFKD")
    .replace(KEY_NIQQUD, "")
    .replace(/\p{M}/gu, "")
    .toLowerCase()
    .replace(/[ךםןףץ]/g, (c) => FINALS[c] ?? c)
    .replace(/[013457@$]/g, (c) => KEY_LOOKALIKES[c] ?? c)
    .split(/[^a-zא-ת]+/)
    .filter(Boolean)
    .join("");
}
