# 0128. The word filter matches normalized letter runs from a reviewed list, read three ways, with an allowlist

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

## Context

- **The game filters nicknames and answers** (`apps/game/src/filter/`): a blocked nickname is refused at join, a blocked answer is a strike and its text is never shown to other players. Every player in a room sees the nicknames; unknown answers are shown to the room for its vote.
- **It was a short list of exact strings**, compared after niqqud, final letters, case, punctuation and digit swaps were removed. A review (#293) showed what got through: a letter repeated, a look-alike letter swap, a listed word joined to another word. Any list of exact strings has endless variants, and every substring rule added to catch them also catches innocent words.
- **The validator already normalizes Hebrew** (`native/hebrew-normalize`, ADRs 0008, 0009): presentation forms, ligatures, points, final letters, full and defective spelling. The game is TypeScript and links no native code.
- **This is a filter, not moderation.** Reporting a player, muting and the host renaming a nickname are a separate piece of work (#294). The filter only has to make the obvious spellings fail, without blocking real words.

## Decision

**The terms are data, a reviewed JSON file; the code normalizes the text, reads it up to three ways, and matches terms as letter runs, with an allowlist for innocent words that contain a term.**

- **The list:** `apps/game/src/filter/blocklist.json`, with its `source` and `license` like `data/` (MIT or CC0 only). Each term is in one of four kinds:
  - `anywhere`: inside any text, across spaces and punctuation (distinctive terms);
  - `inNickname`: a whole word, or a word with Hebrew prefix letters (up to three of ה ו ב כ ל מ ש), in nicknames and answers; also inside any word of a nickname;
  - `word`: a whole word, or a word with prefix letters, in nicknames and answers (terms that hide inside many innocent words);
  - `nicknameWord`: a whole word in nicknames only (everyday words that are also real answers).

  `allow` lists innocent words that hold a term: a match inside one of them doesn't count, but a whole word on its own always does. The server validates the file when it loads (zod) and refuses to start on a bad one.
- **Normalization**, in TypeScript, following `native/hebrew-normalize` for Hebrew:
  1. NFC, then compatibility decomposition: presentation forms, wide and full-width letters, accents;
  2. the Yiddish ligatures spelled out;
  3. marks (niqqud, cantillation, accents) and format characters (zero-width, bidi marks, soft hyphen) dropped;
  4. lowercase, final letters as regular ones;
  5. digits and symbols written for Latin letters (0→o, 1→i, @→a, $→s, ...), v for u, ph for f.
- **Three readings** of the text:
  - `plain`, as normalized;
  - `skeleton`, without vav and yod, so full and defective spellings meet. Only Hebrew terms that keep at least 4 letter runs this way take part: shorter ones meet everyday words;
  - `layout`, Latin keys read as the Hebrew letters a standard Israeli keyboard types (SI 1452). Only for a text with Latin letters, and Hebrew terms of at least 4 letter runs, for the same reason.

  Only `plain` reads across spaces: in the other two, two innocent words run together meet a term too often.
- **Words**, read three ways: split at any non-letter; joined across punctuation (dots, dashes, underscores, apostrophes); runs of single letters together ("a b c" → "abc"). The whole text run together counts as a word too.
- **Letter runs:** a term matches where the text has the same letters in the same order, each repeated at least as often as in the term. Extra repeats don't hide a term, and a word with only one of a term's doubled letters isn't that term.

## Alternatives

- **A moderation library or service:** a dependency and a cost per call, weak Hebrew support, and players' text sent to a third party. A service also needs the trust layer (#294) more than a list does.
- **An open, permissively licensed list:** the widely used one (LDNOOBW) has no Hebrew, and its CC-BY-4.0 isn't one of the licenses `data/` allows. Its English list is mostly sexual vocabulary, which as substrings blocks innocent words. The list stays curated by hand and short: 65 terms (40 before), 27 allowed words.
- **Fuzzy matching (edit distance):** most Hebrew words are short, and one letter off one term is another everyday word.
- **Hebrew sound-alike folds** (כ/ק, ט/ת, א/ע) **and c/ck/q for k:** they merge different words (קושי, "difficulty", with a term; Fukushima with an English one), and an allowlist in a folded form would then excuse the term itself.

## Consequences

- **Measured on the same 135-case table** (`apps/game/test/filter-cases.ts`): the old filter blocked 50 of 77 evasions and let 57 of 58 innocent texts through; this one blocks 77 and lets 58 through.
- **No word in the word lists is blocked as an answer** (all 2,908, a test); as a nickname, one is, as before: a nickname-only word.
- **Still a list.** A new spelling or a new word needs a pull request: the filter narrows evasion, it doesn't end it. Each new `inNickname` or `anywhere` term can block innocent words, so its pull request adds a passing case and, if needed, an allowed word.
- **Known gaps:** a whole-word term split by spaces inside a longer nickname ("ab cd ef" where "cd ef" is a term); a term written with one of its doubled letters dropped; sound-alike Hebrew letters; any script other than Hebrew and Latin (nicknames allow only those two, answers are checked by the validator).
- **The engine's grouping key for unknown answers** (`filterCompact`) is unchanged, so scoring is unchanged.
- **Cost:** 35 µs a call on average over the test table, about 0.2 ms for a 61-character answer with Latin words (all three readings), measured under vitest on a laptop. Answers are at most 64 characters and nicknames 16, and each is checked a few times at most (at submit for a "did you mean", at the round's end), so a full room's round costs a few milliseconds.
