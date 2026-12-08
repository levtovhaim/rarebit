# 0137. Open-data words come from a script and a reviewed exclusion list, as a last list of words no other list has

- **Status:** accepted
- **Date:** 2026-12-08
- **Deciders:** platform owner

Supersedes [0012](0012-word-lists-as-json-per-category.md) in part: its follow-up said the open-data script "drops its words from the other lists". This ADR keeps the other lists as they are instead.

## Context

The word lists were written by hand (2,908 words in 16 categories), and the game needs many more: a rare valid answer is worth more, but only if the validator knows it. Wikidata is CC0 and names most places, and its Query Service (WDQS) answers SPARQL over HTTP. Three things shaped how its words get in:
- **Its labels aren't all answers.** A query for places in Israel with a population also returns districts, blocs, neighborhoods and topics ("מחוז הצפון", "גוש דן", "נווה צדק", "יהדות תימן"). A filter on the item's type that would drop them (`wdt:P31/wdt:P279*`) times out on WDQS, and so does a walk up the taxon tree for animals and plants.
- **The service limits clients.** It answered a handful of queries, then returned 429 with `Retry-After: 300` for the next ones.
- **The hand lists are reviewed spellings.** Moving their words into an open-data list would change their source on every refresh and lose them if a Wikidata label changes.

## Decision

- **A committed script writes the list:** `data/tools/wikidata_seed.py` runs each category's queries and replaces that category's list whose `source` is `Wikidata`, with `license` `CC0-1.0`, `url`, `query` and `retrieved`.
- **It only adds:** the Wikidata list holds the words no other list of the category has, and it goes last in the file. The hand-written lists are never changed by the script, and `check_data.py --fix` (first list wins) keeps them first.
- **A word must pass the script's rules:**
  - a clean label (`words.clean`, with `: , . ! ? ;` read as spaces);
  - at most 3 words;
  - for most queries, an item with an article in Hebrew Wikipedia: a name Hebrew readers know, which keeps out most transliterated labels.
- **Review decides the rest:** `data/tools/wikidata_exclude.json` lists the words a review rejected, per category, grouped by reason. The script drops them on every run, so a refresh never brings them back.
- **A category joins when its output is reviewed:** the script holds queries only for categories whose results someone has read; a new category comes with its first list and its exclusions in one PR. The first are country and city.
- **It is gentle with the service:** one query at a time, 20 s apart; on 429 or 503 it waits as `Retry-After` asks (at most 300 s) and stops after 4 tries; any other error stops it. A category's file is written only after all its queries answered. The User-Agent names a generic client, with no contact details.

## Alternatives considered

| Option | Why not |
|---|---|
| The script drops its words from the hand lists (0012's follow-up) | The hand lists' words would change source on every refresh and disappear when a Wikidata label changes; the diff of each refresh would also rewrite reviewed lists |
| Filter in SPARQL only (types, subclasses) | The subclass walks that would do it time out on WDQS; and some wrong labels have the right type anyway |
| Hand-copy reviewed words into the hand lists, no script | The source and the query are lost, and nothing can refresh the list |
| A Wikidata dump | Tens of gigabytes to download and parse for a few thousand labels; worth it only for the categories WDQS can't answer (animals, plants) |

## Consequences

- **Good:**
  - every new word says where it came from and how;
  - a PR's diff is additions only, so review reads only the new words;
  - a refresh is one command, and the exclusions keep a review's decisions.
- **Bad / risks:**
  - review is manual: about 2,000 city candidates were read for the first city list, and a wrong place name can slip through (a word in the list that isn't a place is a valid answer that shouldn't be);
  - a Wikidata label can be a rare spelling that isn't how players write the name; the hand lists still hold the common spellings;
  - the game's word filter must block no list word; a blocked one goes into the exclusion file.
- **Follow-ups:**
  - the first city list: its queries and exclusions are reviewed, but on 2026-12-08 the service answered every try with 429 (one request a minute during an outage), so the script stopped without writing it;
  - animals and plants (queries that don't walk the taxon tree, or a dump);
  - occupations, after a narrower query: their labels are full of fields, groups and titles;
  - the creative categories (names, people, titles), with their own review.

## How we'll know it was right

Refreshes stay small, reviewable PRs with no change to the hand lists, the exclusion file grows slowly, and players' answers that the validator called unknown (the answers stream) shrink in the categories that got a Wikidata list.
