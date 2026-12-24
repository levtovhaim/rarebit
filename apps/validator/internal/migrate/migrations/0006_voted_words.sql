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

-- The view below reads these rows alone, a small part of all the answers: this keeps it as fast when those grow.
-- Every partition gets it, those maintain_partitions makes later too.
CREATE INDEX answers_voted ON ingest.answers (category, answer_key) WHERE typed IS NOT NULL;

-- What of it leaves the database: `validator serve` publishes it at /voted-words.json, and the job reads it there.
--   - Only what rooms accepted in two different hours or more. A game never asks for the same category and letter
--     twice, so two hours are two games; two games within one hour count as one.
--   - Only days that are over (UTC), as the counts (0004).
--   - Never a category whose words are real people's names, and nowhere what can be the full name of a person who
--     plays. Some spelling of it with a space or a hyphen is enough to withhold it:
--       - in the categories of first names and surnames, always;
--       - in character, when one of its words is a first name or a surname on the lists;
--       - in every other one, when one of its words is a first name on the lists and another a surname on them.
--     All of it but its first word, or but its last, counts as a word too: a surname can be two (סימן טוב).
--   - Never a word the category has already: its key, or its spelling key, in one of the stored key sets (ADR 0152).
--     The spelling key is hebrew-normalize's (the key with its doubled vav and yod made one, and those between its
--     first and last letter dropped), written here in SQL; a test holds it to the library's on every word of the lists.
--   - At most 200, the ones voted in last: a new word is never hidden behind old ones.
-- The word is the spelling used most, and the first of those in byte order when two were used as often.
--
-- OFFSET 0 changes no result, only how Postgres gets there. The words are sorted before the lists are looked at, so it
-- stops at the 200th that passes, however many players voted in. And it makes no join of the two looks at the
-- category's list: it expects a word or two here, and would read all of words again for each of them; this way each is
-- one look in an index.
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
    ORDER BY last_at DESC, games DESC, a.category, a.answer_key
    OFFSET 0
) v
CROSS JOIN LATERAL (SELECT regexp_replace(regexp_replace(v.answer_key, 'ו+', 'ו', 'g'), 'י+', 'י', 'g') AS single) s
WHERE char_length(v.answer_key) >= 2
  AND NOT EXISTS (SELECT 1 FROM words w WHERE w.category_id = v.category AND w.norm_key = v.answer_key OFFSET 0)
  AND NOT EXISTS (
    SELECT 1 FROM words w
    WHERE w.category_id = v.category
      AND w.spelling_key = CASE
            WHEN char_length(v.answer_key) < 3 THEN NULL
            WHEN char_length(s.single) <= 2 THEN s.single
            ELSE left(s.single, 1) || translate(substr(s.single, 2, char_length(s.single) - 2), 'וי', '') || right(s.single, 1)
          END
    OFFSET 0)
  AND NOT EXISTS (
    SELECT 1
    FROM unnest(v.spellings) AS typed
    CROSS JOIN LATERAL regexp_split_to_array(translate(typed, 'ךםןףץ''׳', 'כמנפצ'), '[ -]') AS part
    WHERE cardinality(part) > 1
      AND (v.category IN ('name', 'boy-name', 'girl-name', 'surname') OR EXISTS (
        WITH run AS MATERIALIZED ( -- its words i to j, as one key
          SELECT i, j,
                 EXISTS (SELECT 1 FROM words w
                         WHERE w.category_id IN ('name', 'boy-name', 'girl-name') AND w.norm_key = k) AS first_name,
                 EXISTS (SELECT 1 FROM words w WHERE w.category_id = 'surname' AND w.norm_key = k) AS surname
          FROM generate_series(1, cardinality(part)) AS i
          CROSS JOIN LATERAL generate_series(i, cardinality(part)) AS j
          CROSS JOIN LATERAL array_to_string(part[i:j], '') AS k
          WHERE i = j OR (i = 2 AND j = cardinality(part)) OR (i = 1 AND j = cardinality(part) - 1))
        SELECT 1 FROM run a CROSS JOIN run b
        WHERE (v.category = 'character' AND (a.first_name OR a.surname))
           OR (a.first_name AND b.surname AND (a.j < b.i OR b.j < a.i)))))
ORDER BY v.last_at DESC, v.games DESC, v.category, v.answer_key
LIMIT 200;
