# 0194. A category can refuse another category's words: a raw plant is no food

- **Status:** accepted
- **Date:** 2026-12-24
- **Deciders:** platform owner

## Context

- **The game gets four categories:** food (מאכל), dessert (קינוח), drink (משקה) and fictional characters (דמות בדיונית).
- **A plant isn't a dish.** תפוח belongs in the plant category; as a food, players mean something made: עוגת תפוחים, אורז לבן, תפוח אדמה מוקרם.
- **A word no list has goes to the room's vote,** so תפוח as a food would be voted on in every room, and the answer would depend on the room.
- **A typo is forgiven** in answers of four letters or more, and plants sit close to dishes: 25 of the plant list's 1,527 words are one letter from a listed food (סלק and סלט, פלפל and פלאפל, קוקוס and קוסקוס), and the typo match would accept 18 of them as that food.
- **A dessert is a food too,** so a dessert missing from the food list would be right in one category and voted on in the other.

## Decision

**A category file may name the categories it refuses.** `food.json` and `dessert.json` hold `"refuses": ["plant"]`. An answer that is a word of a refused category is `invalid`, with the reason `refused` and no vote. The check, in order:

1. a word of the category itself: valid;
2. a spelling variant of one: valid;
3. **a word of a refused category, or a spelling variant of one: invalid, `refused`;**
4. one letter away from a word of the category: valid;
5. anything else: unknown, and the room votes.

- **After the category's own words,** so a word in both lists is a food: חרדל, קארי. **Before the typo match,** or the 18 plants above would pass. A test runs every plant through the real lists, and fails if the two steps swap.
- **The whole answer, never a part of it.** אורז is refused; אורז לבן is a listed dish, and אורז סגול goes to the vote.
- **A typo of a plant isn't refused:** it goes to the vote. Forgiving typos is for the player, not against them.
- **"Did you mean …?" offers nothing for a refused word:** it's a real word, not a slip.
- **The rule is data.** The validator's content load writes it to a column, `categories.refuses` (migration 0005), and fails on an id that isn't another category's file. `rarebit-cli check` applies the same order to the files, and the parity test plays the refused words against both.
- **The player sees why.** The reason goes from the validator through the game to the page as an optional field, `reason`, on that answer's results line only: "ירק או פרי לבד לא נחשב". It's still wrong, and still a strike.
- **`"within": "food"` in `dessert.json`** says every dessert must be in `food.json` too. The word-list check enforces it. The words are written in both files, so the validator, rarebit-cli, the bots and the browser tests each go on reading one plain list per category.
- **The plant list gets 27 plurals** people name plants by (תפוחים, עגבניות, עדשים), so they're right as plants and refused as foods.

**During a rollout** the migrate Job runs first, then the validator's pods are replaced:

| Moment | Old pods | New pods |
|---|---|---|
| Before the Job | serve as before | not ready: the schema is older than they need |
| Column added, lists not loaded yet | don't read the column | ready, on the lists already loaded: no food category yet, so nothing to refuse |
| Lists loaded | serve the new categories at once, without the refusal: a plant one letter from a dish passes as its typo, any other goes to the vote | the whole rule |

The new categories and what they refuse land in one transaction, so a new pod never serves food without the refusal. The old pods' gap lasts until they're replaced. The game and the page can roll out in any order: an old validator or game sends no reason, and an old page ignores one.

**A rollback** leaves the column, which older images neither read nor write. Its own migrate Job retires the four categories, since its image has no files for them.

## Alternatives considered

| Option | Why not |
|---|---|
| Let the room vote on plants | The same answer would be right in one room and wrong in the next |
| Refuse after the typo match | 18 plants would pass as dishes |
| Refuse before the category's own words | חרדל and קארי, which are both, would be wrong as foods |
| Refuse an answer that contains a plant | Most dishes name what they're made of |
| A list of refused words in each file | 1,527 plants copied twice, and out of step at the next change to the plant list |
| The rule in the validator's code | Which categories exclude each other is content, and rarebit-cli would need its own copy |
| Fold the desserts into food when the lists load | Every other reader of the files would have to do the same |

## Consequences

- **Good:** the same answer gets the same verdict in every room, with the reason on screen; another pair of categories needs one line in a file.
- **Bad / risks:**
  - Four plants pass as food because a dish has the same spelling without its vavs and yods: ברוש (בריוש), פיסטיה (פסטה), פיוטה (פטה), יפרוק (יפרק). Step 2 comes first, as those spellings of the dishes are right.
  - The plant list decides what a raw plant is, and it holds 1,527 words, most from Wikidata. A dish that shares its name with one is refused until someone adds it to `food.json`.
  - The text the player sees is about fruit and vegetables. A category that refuses anything else needs its own.
  - One more indexed query for every answer that isn't one of the category's own words, in every category.
- **Follow-ups:** none.

## How we'll know it was right

`validator_answers_total{detail="refused"}` counts the refusals. Few of them, against many votes on food answers, would mean players name plants the list doesn't have; a refused word that is really a dish belongs in `food.json`.
