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
- **A view says what's public,** `voted_words`: category, word, number of games. A game never repeats a category and letter and an answer's time is cut to the hour, so two different hours are two games; two games within one hour count as one, and wait for a third. Days that are over only, and nothing the category already has, under either of its keys. The 200 newest at most.
- **The view keeps full names back,** as far as our lists of names can tell. Words are divided by spaces and hyphens, and a name of several words on a list ("בן דוד") counts as one:
  - in `name`, `boy-name`, `girl-name` and `surname`: every answer of more than one word;
  - in `character`: an answer of several words with a listed first name or surname among them;
  - in every other category: an answer of several words in which one is a listed first name and a different one a listed surname. "כיסא דוד" is published, "דוד כהן" isn't.
- **The validator serves it** at `/voted-words.json`, exactly as it serves the counts (ADR 0192): the read-only role, the same cache, slots of its own, one more `Exact` path. **This path does publish what players typed,** within the limits above. ADR 0192's promise stays true of the counts: a word a player made up never shows there.
- **It stays fast as the answers grow,** in the 2.5 s the path gives Postgres. The words are sorted before the lists are looked at, so the view stops at the 200th that passes; an index holds the voted rows alone; and the validator's connections don't compile queries (Postgres's JIT), which took 0.7 s here. Measured on a PC: 5,200 voted words 0.06 s, 25,200 0.3 s; 300,000 other answers beside the 5,200, 0.06 s with the index and 0.08 s without.
- **A scheduled job proposes them** ([`voted-words.yml`](../../.github/workflows/voted-words.yml), [`ci/propose-voted-words.sh`](../../ci/propose-voted-words.sh)): it refuses an answer that isn't exactly of that form, and leaves out words that main's lists have, words a person turned down, raw plants where the category refuses them (ADR 0194), and what the game's own filter blocks. A dessert goes to `food` too. The rest go on a list of their own in the category's file, "Voted in by players".
- **One pull request,** from the branch `words/voted`, **of 40 new words at most.** The words of the most games come first, the rest wait, and the text says how many. A word whose letter is full in its category ([500 words](../../data/README.md#layout)) is left out and counted, so it doesn't hold up the others. The job adds to the branch and never forces a push, so a reviewer's edits stay; it stops before writing when the branch moved while it ran, or when someone turned auto-merge on. It never merges and never turns on auto-merge.
- **Two ways to turn a word down.** An ordinary wrong word moves to `data/voted-words-refused.json`, and no spelling of it is proposed again. A private name or abuse never goes there, since that file is on main for good: a person clears it in the database, then takes it off the branch ([runbook](../runbooks/validator.md#words-players-voted-in)).
- **The promoter App opens it,** because a pull request opened with a job's own token starts no CI. The job that runs code from npm (the filter) holds no key. The job with the App's token checks the files again, runs only this repository's scripts, and writes the pull request's text itself.
- **`ci-ok`'s guard lets that branch add words, and nothing else** (`ci/promotion-guard.sh`, the base's copy, as in ADR 0084): words added to that list in a category file that exists, and to the refused file. A word taken away, a changed name or license, a new file, a second JSON document, an image tag: refused. From every other branch the App may change image tags only, as before.
- **No alert.** A day with no new word is normal; a run that fails is red in GitHub.

## Alternatives considered

| Option | Why not |
|---|---|
| Accepted words join the lists by themselves | One person with two tabs could write the public word list |
| A stricter vote instead | It would bring back the limits that kept people in one room from voting (ADR 0193) |
| No answer of several words at all | The surest way to keep names out, but most animals, plants and dishes are more than one word |
| Counting players, not games | The stored rows say nothing of who answered, on purpose (ADR 0168) |
| A word from its key, by guessing the spaces and final letters | Wrong in public, for good |
| An issue with the words, for a person to add | Copying by hand what a check can write and test |
| A new GitHub App for this pull request | One more key to keep; the guard narrows the one there is |
| The server opens the pull request | A key that writes to the repository, on the machine that faces the internet (ADR 0192) |

## Consequences

- **Good:** the lists grow by what players really answer, and a word needs a vote only until its pull request is merged. Like any content change it gets checks and a preview, and reaches players with the next promotion.
- **Bad / risks:**
  - **What a player typed can become public** before a person reads it: at `/voted-words.json`, and in the pull request. Two games have to accept it, and it says nothing of who typed it. The rules for full names stop only names our lists know: of the 11,755 famous and historical names of several words on our own lists, the rule of most categories would stop 2,564, and the one of `character` 8,813. A name it misses, a first name or surname alone, or abuse the filter doesn't know can show until a person clears it. The privacy page says what's published, and that it stays in the repository for good.
  - **The rules for full names cost real words too** ([below](#what-the-rules-for-full-names-cost)): such a word never comes this way, and a person adds it by hand.
  - A word that's turned down stays on the public path until its rows go or a person clears it, and in the branch's commits on GitHub for good. One that was cleared comes back if players vote it in again.
  - One person can still get words proposed, by playing two games with themselves: 40 at a time, so an open pull request stays one a person can read. A flood does hold up everyone else's words until someone turns it down.
  - **It widens what the App's key can do.** Whoever holds it could already merge image pins without a person; now also words, from `words/voted`: wrong or offensive ones, which would reach players with the next promotion until a revert takes them out. Still no code, no workflow and no change to a deployment but its image pins.
  - The rule for a word's keys is written in SQL too, in the view. A test compares it with the library's on every word of the lists.
- **Follow-ups:** none.

### What the rules for full names cost

The words on the lists today that the view would withhold had players voted them in, on 2026-12-25:

| Category | Withheld | Of | Such as |
|---|---|---|---|
| `name`, `boy-name`, `girl-name` | 107, 99, 20 | 2,559, 1,912, 1,112 | בת שבע, אבו בכר |
| `surname` | 49 | 4,277 | בן דוד, בר לב |
| `character` | 60 | 240 | ג'יימס בונד, דונלד דאק |
| `city` | 62 | 2,062 | אור יהודה, נס ציונה |
| `animal` | 34 | 5,367 | אייל דוד |
| `plant` | 10 | 1,527 | גפן היין |
| `food` | 2 | 550 | עלי גפן |
| `movie` | 2 | 97 | הארי פוטר |
| `brand`, `company` | 1, 1 | 126, 141 | רמי לוי |
| `country`, `dessert`, `drink`, `object`, `occupation`, `series` | 0 | 1,174 | |

The parts are compared by the validator's key, not by its looser spelling key too: that would withhold 407 animals and 153 cities, and find only 1,743 more of the famous names.

## How we'll know it was right

The first pull request has words worth adding, and most of them are merged. Revisit if a reviewer turns most of them down, or when the words come faster than a person reads them.
