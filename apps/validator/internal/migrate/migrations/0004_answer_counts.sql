-- What of the answers leaves the database (ADR 0192): how many times each word of our lists was answered, per
-- month. `validator serve` publishes it, and a scheduled job saves it in the repository, so it outlives the
-- server's disk.

-- This database's own name, made once: a new database starts counting from zero, and its counts go beside an
-- older one's instead of over them. A restored backup keeps the name, with the rows it counted.
CREATE TABLE database_id (
    id       uuid    PRIMARY KEY DEFAULT gen_random_uuid(),
    only_row boolean NOT NULL DEFAULT true UNIQUE CHECK (only_row)
);
INSERT INTO database_id DEFAULT VALUES;

-- The last three months (UTC), this one included: a later run catches up with what an earlier one missed, and
-- the partitions before them aren't read. Only days that are over: counts that moved during a game would tell
-- whoever compares two of them what was answered in between. Only valid answers, and only a key an entry of the
-- category has in one of the stored key sets (ADR 0152): what players typed themselves, a voted answer included,
-- never shows here, whatever a row says.
--
-- It lives in schema public, with the rest the reader role reads, and runs with its owner's rights: the reader
-- sees these counts and still can't read ingest.answers (ADRs 0155, 0168).
CREATE VIEW recent_answer_counts WITH (security_barrier = true) AS
SELECT to_char(a.answered_at AT TIME ZONE 'UTC', 'YYYY-MM') AS month,
       a.category,
       a.answer_key,
       count(*) AS answers
FROM ingest.answers a
WHERE a.verdict = 'valid'
  AND a.answered_at >= (date_trunc('month', now() AT TIME ZONE 'UTC') - interval '2 months') AT TIME ZONE 'UTC'
  AND a.answered_at < date_trunc('day', now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC'
  AND EXISTS (SELECT 1 FROM words w WHERE w.category_id = a.category AND w.norm_key = a.answer_key)
GROUP BY 1, 2, 3;
