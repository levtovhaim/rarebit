-- The words players voted in, as they typed them (ADR 0195). A word that isn't on the lists goes to the room's vote;
-- one that rooms accepted in two separate games is proposed for its category's list, by a scheduled job that opens a
-- pull request a person reads (.github/workflows/voted-words.yml).

-- The answer as typed, for those answers alone: accepted by the room's vote, in Hebrew letters with single spaces,
-- hyphens and geresh between them, 2 to 30 characters. answer_key has the same letters with no spaces and no final
-- forms, which nobody writes in a list: this adds how the word is written, and the check holds it to that key. NULL
-- for every other answer, and for all of a category whose words are the names of real people.
--
-- ingest from before this migration names its columns, so it goes on writing rows, with NULL here. ingest from after
-- it reads no answer until the column is there (its /readyz says so), and the pods before it go on.
ALTER TABLE ingest.answers ADD COLUMN typed text
    CONSTRAINT answers_typed_only_what_players_voted_in CHECK (
        typed IS NULL OR (
            verdict = 'accepted'
            AND category NOT IN ('famous', 'historical-figure')
            AND char_length(typed) BETWEEN 2 AND 30
            AND typed ~ '^[א-ת]+([''׳][א-ת]+)*[''׳]?([ -][א-ת]+([''׳][א-ת]+)*[''׳]?)*$'
            AND translate(typed, 'ךםןףץ ''׳-', 'כמנפצ') = answer_key));

-- What of it leaves the database: `validator serve` publishes it at /voted-words.json, and the job reads it there.
--   - Only what rooms accepted in two different hours or more. A game never asks for the same category and letter
--     twice, so two hours are two games; two games within one hour count as one.
--   - Only days that are over (UTC), as the counts (0004).
--   - Never a category whose words are real people's names; in character, never an answer of two words or more of
--     which one is a first name or a surname on the lists, since it can be the full name of a person who plays.
--   - Never a word the category has already: its key, or its spelling key, in one of the stored key sets (ADR 0152).
--     The spelling key is hebrew-normalize's (the key with its doubled vav and yod made one, and those between its
--     first and last letter dropped), written here in SQL; a test holds it to the library's on every word of the lists.
--   - At most 500, the ones voted in last: a new word is never hidden behind old ones.
-- The word is the spelling used most, and the first of those in byte order when two were used as often.
--
-- As recent_answer_counts, it lives in schema public and runs with its owner's rights: the reader role sees these
-- words and still can't read ingest.answers (ADRs 0155, 0168).
CREATE VIEW voted_words WITH (security_barrier = true) AS
SELECT v.category, v.word, v.games
FROM (
    SELECT a.category,
           a.answer_key,
           mode() WITHIN GROUP (ORDER BY a.typed COLLATE "C") AS word,
           array_agg(DISTINCT a.typed) AS spellings,
           count(DISTINCT a.answered_at) AS games,
           max(a.answered_at) AS last_at
    FROM ingest.answers a
    JOIN categories c ON c.id = a.category AND c.retired_at IS NULL
    WHERE a.verdict = 'accepted'
      AND a.typed IS NOT NULL
      AND a.category NOT IN ('famous', 'historical-figure')
      AND a.answered_at < date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
    GROUP BY a.category, a.answer_key
    HAVING count(DISTINCT a.answered_at) >= 2
) v
CROSS JOIN LATERAL (SELECT regexp_replace(regexp_replace(v.answer_key, 'ו+', 'ו', 'g'), 'י+', 'י', 'g') AS single) s
WHERE char_length(v.answer_key) >= 2
  AND NOT EXISTS (SELECT 1 FROM words w WHERE w.category_id = v.category AND w.norm_key = v.answer_key)
  AND NOT EXISTS (
    SELECT 1 FROM words w
    WHERE w.category_id = v.category
      AND w.spelling_key = CASE
            WHEN char_length(v.answer_key) < 3 THEN NULL
            WHEN char_length(s.single) <= 2 THEN s.single
            ELSE left(s.single, 1) || translate(substr(s.single, 2, char_length(s.single) - 2), 'וי', '') || right(s.single, 1)
          END)
  AND NOT (v.category = 'character' AND EXISTS (
    SELECT 1
    FROM unnest(v.spellings) AS typed
    CROSS JOIN LATERAL regexp_split_to_table(typed, '[ -]') AS part
    JOIN words w ON w.category_id IN ('name', 'boy-name', 'girl-name', 'surname')
                AND w.norm_key = translate(part, 'ךםןףץ''׳', 'כמנפצ')
    WHERE typed ~ '[ -]'))
ORDER BY v.last_at DESC, v.games DESC, v.category, v.answer_key
LIMIT 500;
