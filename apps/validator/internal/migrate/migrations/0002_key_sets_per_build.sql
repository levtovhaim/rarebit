-- Word-list keys per normalizer build (ADR 0152). An entry's keys depend on the build of
-- native/hebrew-normalize that computed them: its version and the Unicode version of its tables.
-- `validator migrate` writes the key set of its own build and keeps the sets of the last few
-- builds, which older or newer pods of a rollout still read; `serve` reads only its own build's.
--
-- word_lists and words carry the build's key version (content.Build.Key in Go:
-- "<normalizer>+unicode-<unicode>"). The default '' is what an image from before this migration
-- writes after a rollback (it doesn't know the column): a set no newer image reads, which the
-- next migrate of a newer image removes.

-- One row per key set stored in word_lists and words, with the content load that wrote it.
CREATE TABLE key_sets (
    key_version     text   PRIMARY KEY CHECK (key_version <> ''),
    content_load_id bigint NOT NULL REFERENCES content_loads (id)
);

ALTER TABLE word_lists ADD COLUMN key_version text NOT NULL DEFAULT '';
ALTER TABLE words ADD COLUMN key_version text NOT NULL DEFAULT '';

-- The lists already there were all written by the latest load, with its build.
INSERT INTO key_sets (key_version, content_load_id)
SELECT normalizer_version || '+unicode-' || unicode_version, id
FROM content_loads ORDER BY id DESC LIMIT 1;
UPDATE word_lists SET key_version = (SELECT key_version FROM key_sets);
UPDATE words SET key_version = (SELECT key_version FROM key_sets);

ALTER TABLE word_lists DROP CONSTRAINT word_lists_category_id_position_key,
    ADD UNIQUE (category_id, key_version, position);
ALTER TABLE words DROP CONSTRAINT words_pkey,
    ADD PRIMARY KEY (category_id, key_version, word);

DROP INDEX words_by_key, words_by_spelling_key, words_by_length;
CREATE INDEX words_by_key ON words (category_id, key_version, norm_key);
CREATE INDEX words_by_spelling_key ON words (category_id, key_version, spelling_key) WHERE spelling_key IS NOT NULL;
CREATE INDEX words_by_length ON words (category_id, key_version, first_letter, key_letters);
CREATE INDEX word_lists_by_key_version ON word_lists (key_version);
