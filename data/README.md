# data

Game content as files in git: the categories and their word lists. Content changes only by pull request. [`validator migrate`](../apps/validator/README.md#validator-migrate) loads these files into Postgres, and it's the only writer of content into the database.

The offensive-word filter's list is the game's own, not loaded into Postgres: [`apps/game/src/filter/blocklist.json`](../apps/game/src/filter/blocklist.json), with a `source` and `license` like the lists here ([ADR 0129](../docs/adr/0129-the-word-filter-matches-normalized-letter-runs.md)). The game's tests check that it blocks no word listed here.

## Layout

One file per category in `categories/`, named by its id:

```json
{
  "id": "animal",
  "name": "חי",
  "kind": "regular",
  "lists": [
    { "source": "Rarebit contributors", "license": "MIT", "words": ["אריה", "..."] }
  ]
}
```

- `kind` is `regular` (ארץ, עיר, חי, צומח, שם, מקצוע, מאכל, קינוח, משקה) or `creative`.
- Two optional fields name other categories by id ([ADR 0194](../docs/adr/0194-a-category-can-refuse-anothers-words.md)):
  - `refuses`, a list: categories whose words are wrong here, with no vote. `food` and `dessert` refuse `plant`, so אורז and תפוח are no food; the whole answer counts, never a part of it, so אורז לבן and עוגת תפוחים are judged as any other answer. The category's own words come first: חרדל is in both lists, and it's a food. A plant one letter from a listed dish (סלק, סלט) is refused too, not read as a typo of it.
  - `within`, one id: the category that must hold every word of this one. Every `dessert` is a `food`, so a new dessert goes into both files.
- **Each list carries its own `source` and `license`**, so every word's provenance is clear.
  - A list from open data adds `url`, `query` (how it was produced) and `retrieved` (a date).
  - Allowed licenses: `CC0-1.0` and `MIT`. Adding another is a decision for review.
- Words are stored clean:
  - Hebrew letters, single spaces, hyphens, and geresh/gershayim (`' " ׳ ״`);
  - no niqqud;
  - 2–30 letters.
- Each list is sorted, and a word appears once per category, across all its lists.
- A category holds at most as many words under one starting letter (a final form counts as its regular letter) as the validator's typo search reads: the default of `VALIDATOR_FUZZY_CANDIDATES` in [its config](../apps/validator/internal/config/config.go), 500 today (`--coverage` below shows the counts). Past it, the search compares only the first words alphabetically, and a typo of a later word would come back unknown. The check reads the number from the validator's config and fails when a letter goes over it. Then split the category into narrower ones, or raise the default (a validator change and deploy; rarebit-cli's `kFuzzyCandidates` mirrors it).

### Which spellings to list

[hebrew-normalize](../native/hebrew-normalize/README.md) matches answers, so some variants never need listing:
- niqqud, final letters, spaces and punctuation;
- full vs defective spelling that only adds or drops vav and yod (שולחן / שלחן, שווייץ / שוויץ);
- a one-letter typo in words of 4+ letters.

Spellings that differ in other letters do need their own entry, e.g. שבדיה / שוודיה (ב vs וו).

**Names and titles** (people, surnames, brands, companies, movies, series) are listed as players write them. The round's letter is the first letter of the answer, so:
- list the full name, and also the surname alone when that's how people say it (דוד בן גוריון, בן גוריון);
- list a foreign title by its Hebrew title in Israel (מלך האריות), or by the original name when that's what people say (פרוזן).

**Plants** are listed in the singular and, for the ones people name in the plural (תפוחים, עדשים), in the plural too: neither is a food, and a form that isn't listed goes to the vote there. A mushroom isn't a plant, so פטריות goes to the vote as a food.

Different words can share a spelling key, e.g. שירה / שרה, תומר / תמר, אורז / ארז. Keep both. The validator checks exact matches first, and within one category both are valid answers anyway.

## Sources

| Source | License | How it gets here |
|---|---|---|
| Rarebit contributors | MIT (this repository) | Written by hand: common everyday words and spellings |
| Voted in by players | MIT (this repository) | Accepted by vote in two games or more, proposed by [`tools/voted_words.py`](tools/voted_words.py) and read by a person ([below](#words-from-played-games), [ADR 0195](../docs/adr/0195-words-players-voted-in-are-proposed-for-the-lists.md)) |
| Wikidata | CC0-1.0 | [`tools/wikidata_seed.py`](tools/wikidata_seed.py), for country, city, animal, plant, given names (שם, boys' and girls' names), surnames, famous people (מפורסם, living) and historical figures (no longer living), from the Wikidata Query Service or [QLever](https://qlever.dev/wikidata) over the same data ([ADR 0137](../docs/adr/0137-open-data-words-come-from-a-script-and-a-reviewed-exclusion-list.md), [ADR 0142](../docs/adr/0142-open-data-words-grow-by-popularity-under-a-per-letter-cap.md)) |

The Wikidata list is the last list in its file and holds only the words no other list has; the script never changes the hand-written lists. Labels that aren't answers (districts, neighborhoods, topics, long official names, scientific names in Hebrew letters, groups in the plural, words that mean something else, a surname in a names list or a given name in the surnames, people known mainly for a crime, a title before a name) go into [`tools/wikidata_exclude.json`](tools/wikidata_exclude.json), by reason, so a refresh drops them again. To refresh, or to add a category (its queries in the script, then read every new word before the PR):

```bash
python data/tools/wikidata_seed.py                          # every category the script has queries for
python data/tools/wikidata_seed.py city                     # one category
python data/tools/wikidata_seed.py --endpoint qlever city   # every query on one endpoint
```

Each category names its endpoint: the Wikidata Query Service, or QLever for queries that walk the taxon tree or are too big for the query service (ADR 0142). The script runs one query at a time, 20 s apart, and backs off when a service answers 429 or 503. It keeps the best-known labels first (by their number of Wikipedia articles), drops a spelling that only adds or drops vav and yod from a word already kept, and stops a starting letter at 300 words, hand-written ones included, well inside the validator's typo search. A word you exclude lets the next one into a full letter, so after excluding, run it again and read what came in.

## Change the content

1. Edit the right list.
2. Run `python data/tools/check_data.py --fix`, which sorts the lists and drops duplicates (the first list wins), then `make check`. The `word-lists` hook runs the same check, and `word-lists-tests` runs its tests (`python -m unittest discover -s data/tools -p "test_*.py"`).
3. Open a PR. The word counts per starting letter are worth a look in review:

```bash
python data/tools/check_data.py --coverage
```

The validator's `GET /v1/categories` leaves out a letter that has fewer than 3 words in a category, so rounds never use it. Some gaps are real: few country names start with ז, ח, כ or ע.

### Words from played games

Answers that a room accepted by vote are a good source of missing words, but a vote isn't a check: friends accept jokes and reject real answers, and one person can decide a vote alone.

**A scheduled job brings them** ([`voted-words.yml`](../.github/workflows/voted-words.yml), [ADR 0195](../docs/adr/0195-words-players-voted-in-are-proposed-for-the-lists.md)): a word accepted in two separate games goes into one pull request, "data: add words the players voted in", on a list of its own in the category's file, "Voted in by players". Words that are listed already, that were turned down, that the category refuses, or that the game's filter blocks are left out. It holds 40 new words at most, and the rest wait their turn. It's merged by hand only. Judge each word on its own: is it really in that category, is this how players write it, and is it nobody's private name?

**A private person's name, or abuse,** goes in no file: [the runbook](../docs/runbooks/validator.md#a-private-name-or-abuse) has steps of its own for it, and the first is in the database.

**To turn any other word down,** take it off that list and add it to `voted-words-refused.json`, category by category:

```json
{ "city": ["עיר הקסמים"] }
```

Any spelling the validator takes for the same word is turned down with it, and `check_data.py` fails when one of them is also on the category's lists. No word comes this way for מפורסם and the historical figures: those answers are people's names, so they aren't kept as typed. Nor does a first name or a surname of more than one word, or what looks like a full name in another category (ADR 0195): add those by hand.

**To add such a word by hand,** first check that no entry matches it already (`rarebit-cli check <category> <letter> <answer>` exits 1 for an unknown answer, or a refused one, and 0 if a list word already matches it, exactly or as a spelling variant or typo). Historical figures are people who have died; living ones go under מפורסם.
