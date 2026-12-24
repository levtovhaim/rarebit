# 0195. Words players voted in are proposed for the lists, and a person merges them

- **Status:** accepted; supersedes ADR 0084 in part (what the promoter App may change) and ADR 0168 in part (what's kept of an answer that isn't on a list)
- **Date:** 2026-12-25
- **Deciders:** platform owner

## Context

- **A list never has every word.** A room accepts one that's missing by vote, and the next room has to vote on it again.
- **What was kept couldn't be listed.** The database held an accepted answer as the validator compares it: no spaces, no final letters. "תפוח אדמה" can't be read back from "תפוחאדמה".
- **A vote is weak evidence.** Every vote counts and there's no rule per network (ADR 0193), so one person with two tabs can have anything accepted. ADR 0193 asks whatever lasts and builds on accepted answers for a guard of its own.
- **An answer can be a person's name,** and the repository is public for good.

## Decision

**A word accepted in two separate games is proposed for its category's list, in a pull request that a person reads and merges.** Those are the two guards: two games, and a person for every word.

- **Ingest keeps an accepted answer as it was typed** (`typed`, migration 0006): 2 to 30 characters, Hebrew letters with single spaces, hyphens and geresh, that normalize to the stored key. Never in `famous` or `historical-figure`, the categories of real people, and nothing for any other verdict: the table's CHECK holds that against ingest too. It goes with its row, after 13 months at most. Ingest still can't read any row.
- **The schema goes first, and readiness holds the order.** An older ingest writes to the new table as before, since it names its columns. A newer one that meets the older table isn't ready and reads nothing from the stream, so the older pods go on until migrate has run.
- **A view says what's public,** `voted_words`: category, word, number of games. A game never repeats a category and letter and an answer's time is cut to the hour, so two different hours are two games; two games within one hour count as one, and wait for a third. Days that are over only, and nothing the category already has, under either of its keys. In `character`, no answer of several words of which one is a first name or a surname on our lists: it could be somebody's full name. The 500 newest at most.
- **The validator serves it** at `/voted-words.json`, exactly as it serves the counts (ADR 0192): the read-only role, the same cache, slots of its own, one more `Exact` path. **This path does publish what players typed,** within the limits above. ADR 0192's promise stays true of the counts: a word a player made up never shows there.
- **A scheduled job proposes them** ([`voted-words.yml`](../../.github/workflows/voted-words.yml), [`ci/propose-voted-words.sh`](../../ci/propose-voted-words.sh)): it refuses an answer that isn't exactly of that form, and leaves out words that main's lists have, words a person turned down, raw plants where the category refuses them (ADR 0194), and what the game's own filter blocks. A dessert goes to `food` too. The rest go on a list of their own in the category's file, "Voted in by players".
- **One pull request,** from the branch `words/voted`. The job adds to it and never forces a push, so a reviewer's edits stay. It never merges and never turns on auto-merge. A word is turned down by moving it to `data/voted-words-refused.json`.
- **The promoter App opens it,** because a pull request opened with a job's own token starts no CI. The job that runs code from npm (the filter) holds no key; the job with the App's token checks the files again, and runs only this repository's scripts.
- **`ci-ok`'s guard lets that branch add words, and nothing else** (`ci/promotion-guard.sh`, the base's copy, as in ADR 0084): words added to that list in a category file that exists, and to the refused file. A word taken away, a changed name or license, a new file, an image tag: refused. From every other branch the App may change image tags only, as before.
- **No alert.** A day with no new word is normal; a run that fails is red in GitHub.

## Alternatives considered

| Option | Why not |
|---|---|
| Accepted words join the lists by themselves | One person with two tabs could write the public word list |
| A stricter vote instead | It would bring back the limits that kept people in one room from voting (ADR 0193) |
| Counting players, not games | The stored rows say nothing of who answered, on purpose (ADR 0168) |
| A word from its key, by guessing the spaces and final letters | Wrong in public, for good |
| An issue with the words, for a person to add | Copying by hand what a check can write and test |
| A new GitHub App for this pull request | One more key to keep; the guard narrows the one there is |
| The server opens the pull request | A key that writes to the repository, on the machine that faces the internet (ADR 0192) |

## Consequences

- **Good:** the lists grow by what players really answer, and a word needs a vote only until its pull request is merged. Like any content change it gets checks and a preview, and reaches players with the next promotion.
- **Bad / risks:**
  - **What a player typed can become public** before a person reads it: at `/voted-words.json`, and in the pull request. Two games have to accept it, and it says nothing of who typed it, but somebody's name that rooms accept twice in another category, a full name as a first name or a city, would show. The privacy page says what's published, and that it stays in the repository for good.
  - A word that's turned down stays on the public path until its rows go, and in the repository's history for good.
  - One person can still get a word proposed, by playing two games with themselves. It costs the reviewer a line to read.
  - **It widens what the App's key can do.** Whoever holds it could already merge image pins without a person; now also words, from `words/voted`: wrong or offensive ones, which would reach players with the next promotion until a revert takes them out. Still no code, no workflow and no change to a deployment but its image pins.
  - The rule for a word's keys is written in SQL too, in the view. A test compares it with the library's on every word of the lists.
- **Follow-ups:** none.

## How we'll know it was right

The first pull request has words worth adding, and most of them are merged. Revisit if a reviewer turns most of them down, or when the words come faster than a person reads them.
