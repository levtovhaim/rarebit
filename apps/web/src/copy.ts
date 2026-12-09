// The player-facing text, from the page's locale (src/locale.ts): T, the strings by id, and the two pieces
// with a little logic, an error code's message and a verdict's mark and word. The screens import from here.
import { locale } from "./locale";
import type { ResultLine } from "./protocol";
import { verdictKey, type VerdictKey } from "./verdict";

export const T = locale.strings;

/** What each error code the game sends means to a player, and what to do about it. */
export const ERRORS: Readonly<Record<string, string>> = locale.errors;

export function errorText(code: string | undefined): string {
  // The locale's own codes only: a code such as "constructor" isn't a message.
  if (code && Object.prototype.hasOwnProperty.call(ERRORS, code)) return ERRORS[code]!;
  return locale.errors.unavailable;
}

/** The mark beside a verdict's word, the same in every language. */
const MARKS: Record<VerdictKey, string> = {
  valid: "✓",
  invalid: "✗",
  acceptedByVote: "✓",
  rejectedByVote: "✗",
  empty: "–",
  blocked: "⊘",
};

/** A result line's verdict as a mark and a word: never by color alone. */
export function verdictText(line: Pick<ResultLine, "verdict" | "final">): { mark: string; word: string } {
  const key = verdictKey(line);
  return { mark: MARKS[key], word: locale.verdicts[key] };
}
