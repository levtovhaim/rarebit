# 0142. Open-data words grow by popularity under a per-letter cap, from QLever where the query service can't answer

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

Supersedes [0137](0137-open-data-words-come-from-a-script-and-a-reviewed-exclusion-list.md) in part: its script ran every query on the Wikidata Query Service and kept labels of at most 3 words. Now each category names its endpoint and its word limit, and the script orders and caps what it keeps. The rest of 0137 stands: a last list of words no other list has, a reviewed exclusion file, and a category joins only with its first reviewed list.

## Context

The word lists should grow about tenfold (Refs #295), and four things shaped how:
- **The query service can't answer the big queries.** For two days the Wikidata Query Service (WDQS) answered with 429, "1 req / min" during an outage, and the walks up the taxon tree that animals and plants need time out there anyway (0137). [QLever](https://qlever.dev/wikidata) serves the same Wikidata data over SPARQL and answers those walks in seconds. It limits clients too, with short waits.
- **The typo search reads 500 words per letter.** The validator compares an unknown answer with the first `VALIDATOR_FUZZY_CANDIDATES` words of its category and starting letter (#291). The animal query alone returns 7,068 labels: a category over 500 under one letter loses typo matching for the words past it.
- **Not every label is a known name.** Most labels are real Hebrew names, but many are rare: species named for Hebrew Wikipedia, minor towns, extinct taxa. When a letter can't take them all, the list should keep the ones players know.
- **Some labels are spellings the validator already matches.** hebrew-normalize matches spellings that only add or drop vav and yod, so a second spelling takes a letter's room for nothing.

## Decision

- **Each category names its endpoint:** WDQS (country) or QLever (city, animal, plant). `--endpoint` runs every query on one of them. The list's `url` is the endpoint that answered; its `source` stays `Wikidata` and its license `CC0-1.0`, whichever endpoint served the data.
- **Queries return each item's sitelink count** (its number of Wikipedia articles), and words go in most-linked first: the best-known names win when a letter fills up.
- **At most 300 words per category and starting letter** (`LETTER_CAP`), hand-written words included: 60% of the typo search's 500, which leaves room for hand additions and words from played games. A test fails if the cap passes 80% of the validator's number.
- **A spelling variant of a kept word is dropped:** the script computes hebrew-normalize's spelling key, and a word whose key matches a hand-written word or a better-linked new word doesn't go in.
- **Each category has its own word limit** (3 by default), for titles and names that run longer.
- **Animals and plants** are species, subspecies and genera under the kingdom (`P171+`), each with a Hebrew article; an extinct taxon only with 40 or more sitelinks (the dinosaurs players name).
- **Review stays the gate.** Every new word is read before the PR. The exclusion file now also drops scientific names in Hebrew letters, extinct human species, groups in the plural and labels that are a common word for something else. Each dropped word lets the next one into a full letter, so the review repeats until no unread word comes in.

## Alternatives considered

| Option | Why not |
|---|---|
| WDQS only: wait out the outage | Two days of 429, and the taxon walks time out there even when it answers |
| A Wikidata dump | Tens of gigabytes downloaded and parsed for a few thousand labels per category |
| Cap by alphabet: the first 500 words of each letter | Keeps rare words that sort early and drops well-known ones that sort late |
| Raise `VALIDATOR_FUZZY_CANDIDATES` | A validator change and deploy, and every unknown answer compares with more words; a category that needs it can still be split |
| No cap: rely on review to cut | Review decides whether a word is an answer, not how many fit; the cap keeps every letter inside the typo search |

## Consequences

- **Good:**
  - animals and plants join, with the queries 0137 couldn't run;
  - no letter grows past the typo search, so a typo of any listed word still matches;
  - when a letter fills up, the better-known names are the ones in, and a refresh keeps that order.
- **Bad / risks:**
  - QLever is a university service with no promise of uptime, and its index trails Wikidata by days. A refresh can wait or move to WDQS with `--endpoint`, and a failed query writes nothing;
  - sitelinks measure fame across all Wikipedias, not in Israel: a name Israelis know but other wikis don't may be left out of a full letter, and the hand lists still carry those;
  - many kept names are real but rare (Hebrew zoological names for species few people know). They are valid answers, but they also widen the typo search's window;
  - review is longer: about 8,300 new words for city, animals and plants.
- **Follow-ups:** the next batches (names, people, titles, companies, brands, occupations, objects), each with its own query and review.

## How we'll know it was right

No letter of any category goes over 300 after a refresh, refreshes stay additions-only PRs, and answers the validator calls unknown (the answers stream) shrink in the categories that got a Wikidata list.
