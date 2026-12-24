# 0192. How often each word was answered is saved in the repository, on a branch of its own

- **Status:** accepted; supersedes ADR 0189 in part (what a dead disk loses)
- **Date:** 2026-12-24
- **Deciders:** platform owner

## Context

- **The server has no backup storage** (ADR 0189): a dead disk loses every stored answer. What can't be made again is how often each word was answered, which the rarity job will score by ([#450](https://github.com/levtovhaim/rarebit/issues/450)).
- **It should cost nothing, and need nobody's computer to be on.** The repository is free, off the server, and already where the word lists are.
- **The repository is public, and git keeps everything.** What goes there is published for good.

## Decision

**A scheduled GitHub job saves counts, never answers.** Per month and category: how many valid answers matched each word of the lists.

- **What's counted** is a view, `recent_answer_counts`, in the validator's migrations: valid answers of the last three months, and only where the key is one an entry of that category has. A word a player made up never shows, a voted one included. No hash, no room, and no hour: only days that are over are counted, so comparing two answers tells the day a word was answered, not when in it.
- **The validator serves it** at `/answer-counts.json`, as its read-only role (ADR 0155), which reads the view and still can't read a stored row. Each pod asks Postgres once every 10 minutes at most (every 30 seconds while that fails), and has 16 slots for these requests, apart from the game's (ADR 0128).
- **That one path is public** on the server (and kind, to test it): an Ingress with an `Exact` path, and Traefik admitted by the validator's NetworkPolicy. `make deploy` fails on any other path. The API and `/metrics` stay inside the cluster.
- **The job pulls** ([`answer-counts.yml`](../../.github/workflows/answer-counts.yml), every three hours, since GitHub drops many scheduled runs): the server holds no GitHub credential, and GitHub holds none of the server's. It takes the file for what it is, input from the internet: anything but months, category ids, keys in the normalizer's alphabet and whole numbers is refused, and so is an eleventh database in one month.
- **It commits to the branch `answer-counts`,** which shares no history with main, like `previews` (ADR 0082): main takes changes by pull request only, and a commit a day would bury its history. One file per month and database, `<month>/<database>.json`. A count there never goes down, and a new database, which counts from zero, has a name of its own, so it never overwrites the old one's.
- **Only a run a person started makes the branch.** A scheduled run that doesn't find it fails: it was deleted, with the only copy of the older counts, and a new one would hide that.
- **Two things say when it stops:** a run that fails is red, and GitHub emails whoever last changed the schedule; and `AnswerCountsNotSaved`, a ticket, fires when nobody asked for the counts in three days, for the runs GitHub never starts (ADR 0118). Each run reads three months, so a gap that short loses nothing.
- **The privacy notice says it,** in the same change.

## Alternatives considered

| Option | Why not |
|---|---|
| The rows themselves in the repository | Published for good, past the 13 months the privacy notice promises, with a hash that a room's players could match |
| The counts on main | Every save would be a pull request, or a hole in the rule that main takes nothing else |
| The server pushes to GitHub | A key that writes to the repository, on the machine that faces the internet |
| The job reads the database over SSH | The server's key in GitHub: whoever takes a workflow takes the server |
| A copy on a person's computer | It works only while that computer is on (ADR 0189) |
| A backup storage | A second bill, and ADR 0189 stays: `secrets` still turns it on |

## Consequences

- **Good:** a dead disk now loses the last day or so of counts, not everything, for no cost and no new secret.
- **Bad / risks:**
  - The counts are public: anyone can see which words players find and, from the history, on which day. With few players a small count says that somebody answered that word that day, not who.
  - A pod that checks answers is now reachable from the internet, on one path that serves a cached file.
  - Whoever takes the server over can publish false counts, at most 10 files a month. A revert on the branch takes them out.
  - Someone who asks for the path every day would keep the alert quiet. A failing run would still be red.
  - A database restored from an older backup keeps its name, so a word's new answers don't show until they pass the count already saved.
  - Nothing loads the counts back yet: the rarity job (#450) decides how.
- **Follow-ups:** the rarity job reads saved months beside the database's.

## How we'll know it was right

A new commit on `answer-counts` the day after a game. Revisit when the job reads the counts back, or when the database holds more than words.
