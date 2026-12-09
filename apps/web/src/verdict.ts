// Which word a result line's verdict takes: the verdict itself, or, for an answer the vote decided, how the
// vote went. The words are in the locale (src/locales), the marks beside them in src/copy.ts.
import type { ResultLine } from "./protocol";

export type VerdictKey = "valid" | "invalid" | "acceptedByVote" | "rejectedByVote" | "empty" | "blocked";

export function verdictKey(line: Pick<ResultLine, "verdict" | "final">): VerdictKey {
  if (line.verdict === "unknown") return line.final === "valid" ? "acceptedByVote" : "rejectedByVote";
  return line.verdict;
}
