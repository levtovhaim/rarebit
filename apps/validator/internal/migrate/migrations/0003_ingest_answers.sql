-- The answers the data pipeline keeps (ADR 0168): the ingest service reads the game's stream rb:answers and
-- writes one row per scored answer of a person here, for the rarity job. Anonymous by design: no player, no
-- room, no address, and the time only to the hour. `validator migrate` owns this schema as it owns the word
-- lists; ingest connects as its own role, which may insert rows and call maintain_partitions, nothing else
-- (grant_writer below, run by migrate on every run).

CREATE SCHEMA ingest;

-- One row per answer, partitioned by month (UTC) so retention drops a whole month at once.
CREATE TABLE ingest.answers (
    -- When the round's result was written, to the hour (UTC): enough for windows of days and for
    -- retention, too coarse to single out one game.
    answered_at timestamptz NOT NULL,
    -- sha256 of the stream entry's answer_id (<room>:<round>:<player>, ADR 0148): makes a row
    -- once-only (a redelivered entry is the same row) without keeping the room or the player.
    answer_hash bytea       NOT NULL,
    category    text        NOT NULL,
    letter      text        NOT NULL,
    -- The validator's comparison key, as the game scored the answer with (for a valid answer, the
    -- matched entry's): spelling variants and typos of one word share it. '' when the entry has none
    -- (the validator was down, the answer was blocked or empty, or a game pod older than ADR 0169).
    answer_key  text        NOT NULL,
    verdict     text        NOT NULL,
    PRIMARY KEY (answered_at, answer_hash),
    CHECK (extract(epoch FROM answered_at) % 3600 = 0),
    CHECK (octet_length(answer_hash) = 32),
    CHECK (category ~ '^[a-z][a-z0-9_-]{0,63}$'), -- a category id, as categories (id) has it
    CHECK (char_length(letter) = 1),
    CHECK (octet_length(answer_key) <= 256),
    CHECK (verdict IN ('valid', 'invalid', 'accepted', 'rejected', 'empty', 'blocked'))
) PARTITION BY RANGE (answered_at);

-- Keeps the monthly partitions: creates the previous month's through the one two months ahead, and drops
-- every month older than the 12 before this one. Idempotent; returns the range every row may fall in
-- (all its months exist) and what it changed. SECURITY DEFINER: it runs as this schema's owner, so the
-- writer role, which may call it, never holds the right to create or drop a table itself. Its inputs are
-- the clock and the catalog only, and every name it builds is quoted.
CREATE FUNCTION ingest.maintain_partitions(
    OUT window_from timestamptz, OUT window_to timestamptz, OUT created integer, OUT dropped integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
SET TimeZone = 'UTC'
SET lock_timeout = '5s'
AS $$
DECLARE
    this_month constant timestamptz := date_trunc('month', now());
    keep_from  constant timestamptz := this_month - interval '12 months';
    m    timestamptz;
    part text;
BEGIN
    -- One run at a time ("rarebit" + 2; migrate's lock is + 1): two pods, or a pod and migrate, never
    -- create the same partition at once.
    PERFORM pg_advisory_xact_lock(8241994572833059842);
    created := 0;
    dropped := 0;
    window_from := this_month - interval '1 month';
    window_to := this_month + interval '3 months';
    m := window_from;
    WHILE m < window_to LOOP
        part := 'answers_' || to_char(m, '"y"YYYY"m"MM');
        IF to_regclass('ingest.' || part) IS NULL THEN
            EXECUTE format('CREATE TABLE ingest.%I PARTITION OF ingest.answers FOR VALUES FROM (%L) TO (%L)',
                           part, m, m + interval '1 month');
            created := created + 1;
        END IF;
        m := m + interval '1 month';
    END LOOP;
    FOR part IN
        SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhrelid
        WHERE i.inhparent = 'ingest.answers'::regclass
          AND c.relname ~ '^answers_y[0-9]{4}m[0-9]{2}$'
          AND to_timestamp(substr(c.relname, 10, 4) || substr(c.relname, 15, 2), 'YYYYMM') < keep_from
        ORDER BY c.relname
    LOOP
        EXECUTE format('DROP TABLE ingest.%I', part);
        dropped := dropped + 1;
    END LOOP;
END
$$;

-- Leaves writer with exactly what ingest uses: USAGE on the schema, INSERT on ingest.answers (rows reach
-- the partitions through it; ON CONFLICT DO NOTHING needs no more) and EXECUTE on maintain_partitions. It
-- takes back everything else first, so a grant made by hand doesn't outlive the next migrate, then checks
-- the result through Postgres itself, and fails, naming the problem, when the role could still do more: an
-- attribute besides LOGIN, a membership in any role (SET ROLE works even without INHERIT), or any other
-- privilege on this schema's tables. Run by `validator migrate` as the owner, on every run (ADR 0168).
CREATE FUNCTION ingest.grant_writer(writer name) RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r   pg_roles%ROWTYPE;
    rel regclass;
BEGIN
    SELECT * INTO r FROM pg_roles WHERE rolname = writer;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'the writer role % doesn''t exist', quote_ident(writer);
    END IF;
    IF writer = current_user THEN
        RAISE EXCEPTION 'the writer role % is the role migrate connects as: ingest needs a role of its own', quote_ident(writer);
    END IF;
    EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA ingest FROM %I', writer);
    EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ingest FROM %I', writer);
    EXECUTE format('REVOKE ALL ON SCHEMA ingest FROM %I', writer);
    EXECUTE format('GRANT USAGE ON SCHEMA ingest TO %I', writer);
    EXECUTE format('GRANT INSERT ON TABLE ingest.answers TO %I', writer);
    EXECUTE format('GRANT EXECUTE ON FUNCTION ingest.maintain_partitions() TO %I', writer);

    IF r.rolsuper OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication OR r.rolbypassrls THEN
        RAISE EXCEPTION 'the writer role % has an attribute besides LOGIN, which no grant here can take back', quote_ident(writer);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_auth_members WHERE member = r.oid) THEN
        RAISE EXCEPTION 'the writer role % is a member of a role: it could act as that role', quote_ident(writer);
    END IF;
    IF NOT has_table_privilege(writer, 'ingest.answers', 'INSERT') THEN
        RAISE EXCEPTION 'the writer role % can''t insert into ingest.answers', quote_ident(writer);
    END IF;
    FOR rel IN
        SELECT c.oid::regclass FROM pg_class c
        WHERE c.relnamespace = 'ingest'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
        ORDER BY c.relname
    LOOP
        IF has_table_privilege(writer, rel, 'SELECT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, MAINTAIN')
           OR has_any_column_privilege(writer, rel, 'SELECT, UPDATE, REFERENCES')
           OR (rel <> 'ingest.answers'::regclass AND has_table_privilege(writer, rel, 'INSERT')) THEN
            RAISE EXCEPTION 'the writer role % can do more than insert into ingest.answers: it has a privilege on %', quote_ident(writer), rel;
        END IF;
    END LOOP;
    IF has_schema_privilege(writer, 'ingest', 'CREATE') OR has_schema_privilege(writer, 'public', 'CREATE') THEN
        RAISE EXCEPTION 'the writer role % can create objects in schema ingest or public', quote_ident(writer);
    END IF;
END
$$;

-- Functions are executable by everyone by default: only the owner calls grant_writer, and only the writer
-- role (once granted) maintain_partitions.
REVOKE ALL ON FUNCTION ingest.maintain_partitions() FROM PUBLIC;
REVOKE ALL ON FUNCTION ingest.grant_writer(name) FROM PUBLIC;
