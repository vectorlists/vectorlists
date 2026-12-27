-- Grants, revokes, changed vectors, folding and packing as you go, and what happens when the tables change underneath.
SET client_min_messages = warning;
\set VERBOSITY terse
CREATE TABLE docs (id int PRIMARY KEY, topic int, emb vector(64));
INSERT INTO docs
SELECT i, i % 30,
       (SELECT array_agg((hashint4((i % 30) * 1000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::vector(64)
          FROM generate_series(1, 64) j)
  FROM generate_series(1, 3000) i;
CREATE INDEX ON docs (topic);
CREATE TABLE acl (who int NOT NULL, doc int NOT NULL REFERENCES docs ON DELETE CASCADE ON UPDATE CASCADE, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 12) w, generate_series(1, 3000) i WHERE (i * 7 + w * 13) % 12 < 1 + w % 5;
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('docs_topic', 'docs', 'id', 'emb', 'docs', 'topic');
CREATE VIEW state AS SELECT name, members, folded, waiting, vectorlists.check(name) AS wrong FROM vectorlists.info ORDER BY name;
CREATE FUNCTION changes(OUT acl text, OUT topic text) LANGUAGE sql AS $$
    SELECT (SELECT string_agg(k.key || ':' || c.id || c.op::text, ' ' ORDER BY k.key, c.id) FROM vectorlists.docs_acl_changes c JOIN vectorlists.docs_acl_keys k USING (list)),
           (SELECT string_agg(k.key || ':' || c.id || c.op::text, ' ' ORDER BY k.key, c.id) FROM vectorlists.docs_topic_changes c JOIN vectorlists.docs_topic_keys k USING (list)) $$;
CREATE FUNCTION near(who int, like_doc int, k int DEFAULT 3) RETURNS text LANGUAGE sql AS
$$ SELECT string_agg(id::text, ',' ORDER BY id) FROM vectorlists.docs_acl_search(who, (SELECT emb FROM docs WHERE id = like_doc), k) $$;
CREATE FUNCTION list(who int) RETURNS TABLE (packed int, added int, removed int, waiting bigint) LANGUAGE sql AS
$$ SELECT k.packed, k.added, octet_length(k.removed) / 4, (SELECT count(*) FROM vectorlists.docs_acl_changes c WHERE c.list = k.list) FROM vectorlists.docs_acl_keys k WHERE k.key = who $$;

-- Five new rows that are copies of row 1234, granted to user 7: found at once, before any packing.
INSERT INTO docs SELECT 3000 + i, 7, (SELECT emb FROM docs WHERE id = 1234) FROM generate_series(1, 5) i;
INSERT INTO acl SELECT 7, 3000 + i FROM generate_series(1, 5) i;
SELECT near(7, 1234, 5);
SELECT * FROM changes();

-- A revoke is obeyed by the next search.
DELETE FROM acl WHERE who = 7 AND doc IN (3001, 3002);
SELECT near(7, 1234);
SELECT * FROM changes();
SELECT * FROM state;

-- maintain() folds in what is waiting.
SELECT * FROM vectorlists.maintain();
SELECT near(7, 1234);
SELECT * FROM list(7);
SELECT * FROM state;

-- Revoking a folded member, granting it again, and once more after both were folded in.
DELETE FROM acl WHERE who = 7 AND doc = 3003;
SELECT near(7, 1234, 2);
SELECT count(*) AS folded FROM vectorlists.maintain('docs_acl');
SELECT near(7, 1234, 2), (SELECT removed FROM list(7)) AS removed;
INSERT INTO acl VALUES (7, 3003);
SELECT near(7, 1234);
SELECT count(*) AS folded FROM vectorlists.maintain('docs_acl');
SELECT near(7, 1234), (SELECT removed FROM list(7)) AS removed;
SELECT vectorlists.repack('docs_acl', 7) AS members_of_7;
SELECT near(7, 1234), l.* FROM list(7) l;
SELECT * FROM state;

-- Revoked members cannot crowd out the others: revoke the 30 nearest of a list and ask for 10.
CREATE TEMP TABLE nearest30 AS
SELECT d.id FROM docs d JOIN acl l ON l.doc = d.id WHERE l.who = 4 ORDER BY d.emb <=> (SELECT emb FROM docs WHERE id = 77), d.id LIMIT 30;
DELETE FROM acl WHERE who = 4 AND doc IN (SELECT id FROM nearest30);
SELECT count(*) AS rows_returned, count(*) FILTER (WHERE id IN (SELECT id FROM nearest30)) AS revoked_rows_returned
  FROM vectorlists.docs_acl_search(4, (SELECT emb FROM docs WHERE id = 77));

-- A changed vector: the row is found by its new vector at once, and after folding.
UPDATE docs SET emb = (SELECT emb FROM docs WHERE id = 99) WHERE id = 3004;
SELECT 3004 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 99), 3)) AS found_by_new_vector,
       3004 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 1234), 3)) AS found_by_old_vector;
SELECT count(*) AS indexes FROM vectorlists.maintain();
SELECT 3004 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 99), 3)) AS found_by_new_vector,
       3004 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 1234), 3)) AS found_by_old_vector;
SELECT c.grp = n.grp AND c.code = n.code AS code_is_new FROM vectorlists.docs_acl_codes c, vectorlists.docs_acl_codes n WHERE c.id = 3004 AND n.id = 99;

-- A row moves to another list (the lists are a column here), and out of all lists.
UPDATE docs SET topic = 3 WHERE id = 10;
SELECT 10 IN (SELECT id FROM vectorlists.docs_topic_search(3, (SELECT emb FROM docs WHERE id = 10), 1)) AS in_new_list,
       10 IN (SELECT id FROM vectorlists.docs_topic_search(10, (SELECT emb FROM docs WHERE id = 10), 5)) AS in_old_list;
UPDATE docs SET topic = NULL WHERE id = 11;
SELECT 11 IN (SELECT id FROM vectorlists.docs_topic_search(11, (SELECT emb FROM docs WHERE id = 11), 5)) AS in_a_list_after_null;
-- Two rows of the list table swap places in one statement.
CREATE TABLE seats (n int PRIMARY KEY, who int NOT NULL, doc int NOT NULL REFERENCES docs ON DELETE CASCADE ON UPDATE CASCADE, UNIQUE (who, doc) DEFERRABLE);
CREATE UNIQUE INDEX ON seats (who, doc); CREATE INDEX ON seats (doc);
INSERT INTO seats VALUES (1, 1, 20), (2, 2, 20), (3, 1, 21);
SELECT vectorlists.create_index('seats_who', 'docs', 'id', 'emb', 'seats', 'who', 'doc');
UPDATE seats SET who = 3 WHERE n = 1;
SELECT w, (SELECT array_agg(id ORDER BY id) FROM vectorlists.seats_who_search(w, (SELECT emb FROM docs WHERE id = 20))) AS docs FROM generate_series(1, 3) w;

-- A deleted row leaves every list; a changed id is followed; an id used again gets its new vector.
DELETE FROM docs WHERE id = 3005;
UPDATE docs SET id = 9000 WHERE id = 3004;
SELECT 9000 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 99), 3)) AS found_under_new_id;
INSERT INTO docs SELECT 3005, 7, emb FROM docs WHERE id = 99;
INSERT INTO acl VALUES (7, 3005);
SELECT count(*) AS indexes FROM vectorlists.maintain();
SELECT 3005 IN (SELECT id FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 99), 3)) AS found_by_new_vector;
SELECT c.code = n.code AS code_is_new FROM vectorlists.docs_acl_codes c, vectorlists.docs_acl_codes n WHERE c.id = 3005 AND n.id = 99;
SELECT * FROM state;

-- A large grant in one statement goes over fold_after, so the writer packs it itself.
INSERT INTO acl SELECT 41, i FROM generate_series(1, 2000) i;
SELECT * FROM list(41);
-- With upkeep by writers switched off, the same grant waits, searches still see it, and maintain() packs it.
SELECT vectorlists.set_option('docs_acl', 'auto_maintain', 'false');
INSERT INTO acl SELECT 42, i FROM generate_series(1, 2000) i;
SELECT * FROM list(42);
SELECT count(*) AS rows_found FROM vectorlists.docs_acl_search(42, (SELECT emb FROM docs WHERE id = 99));
SELECT * FROM vectorlists.maintain('docs_acl');
SELECT * FROM list(42);
SELECT vectorlists.set_option('docs_acl', 'auto_maintain', 'true');
-- Revokes: over fold_after they are folded in; over repack_share the list is packed anew.
DELETE FROM acl WHERE who = 41 AND doc <= 101;
SELECT * FROM list(41);
DELETE FROM acl WHERE who = 41 AND doc <= 900;
SELECT * FROM list(41);
-- Revoking a whole list empties it.
DELETE FROM acl WHERE who = 42;
SELECT l.*, (SELECT count(*) FROM vectorlists.docs_acl_lists WHERE key = (SELECT list FROM vectorlists.docs_acl_keys WHERE key = 42)) AS chunks FROM list(42) l;
SELECT count(*) AS rows_found FROM vectorlists.docs_acl_search(42, (SELECT emb FROM docs WHERE id = 99));

-- Many small grants: each fold adds blocks of 32 at the end of the list's own row, until the list is packed anew.
SELECT vectorlists.set_option('docs_acl', 'fold_after', '2');
SELECT vectorlists.set_option('docs_acl', 'repack_share', '0.5');
INSERT INTO acl SELECT 43, g FROM generate_series(201, 1200) g;
DO $$ BEGIN FOR i IN 1 .. 40 LOOP INSERT INTO acl SELECT 43, g FROM generate_series(i * 3 - 2, i * 3) g; END LOOP; END $$;
SELECT l.*, octet_length(k.added_ids) / 10 AS places, cardinality(vectorlists._unpack_int4(k.added_ids, 10)) AS taken FROM list(43) l, vectorlists.docs_acl_keys k WHERE k.key = 43;
SELECT (SELECT array_agg(id) FROM vectorlists.docs_acl_search(43, (SELECT emb FROM docs WHERE id = 50), 20, NULL, 5000, 0))
     = (SELECT array_agg(id) FROM (SELECT d.id FROM docs d JOIN acl l ON l.doc = d.id WHERE l.who = 43 ORDER BY d.emb <=> (SELECT emb FROM docs WHERE id = 50), d.id LIMIT 20) t) AS exact;
SELECT vectorlists.repack('docs_acl', 43) AS members;
SELECT * FROM list(43);
SELECT * FROM state;

-- Lists with an 8-bit copy are packed anew instead of folded.
SELECT vectorlists.set_option('docs_acl', 'copy_upto', '2000');
SELECT vectorlists.rebuild('docs_acl');
DELETE FROM acl WHERE who = 1 AND doc < 40;
INSERT INTO acl SELECT 1, i FROM generate_series(1, 60) i ON CONFLICT DO NOTHING;
SELECT k.copied, l.*, (SELECT sum(octet_length(c.ids) / 4) FROM vectorlists.docs_acl_copy c WHERE c.list = k.list) = l.packed AS copy_is_whole FROM list(1) l, vectorlists.docs_acl_keys k WHERE k.key = 1;
SELECT * FROM state;

-- Under a stricter isolation level writers leave upkeep to others.
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO acl SELECT 44, i FROM generate_series(1, 50) i;
SELECT * FROM list(44);
COMMIT;
SELECT count(*) AS rows_found FROM vectorlists.docs_acl_search(44, (SELECT emb FROM docs WHERE id = 9));

-- TRUNCATE empties the index.
TRUNCATE acl;
SELECT (SELECT count(*) FROM vectorlists.docs_acl_lists) AS chunks, (SELECT count(*) FROM vectorlists.docs_acl_search(7, (SELECT emb FROM docs WHERE id = 99))) AS rows_found;
INSERT INTO acl SELECT 1, i FROM generate_series(1, 50) i;
SELECT * FROM state;

-- An index made with sync => false does not follow changes, but no search returns a row that left the list.
SELECT vectorlists.drop_index('docs_acl');
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc', sync => false);
INSERT INTO acl VALUES (1, 51);
DELETE FROM acl WHERE who = 1 AND doc = 5;
SELECT vectorlists.check('docs_acl') AS wrong;
SELECT count(*) AS rows_found, bool_or(id = 5) AS revoked_row_found, bool_or(id = 51) AS new_row_found FROM vectorlists.docs_acl_search(1, (SELECT emb FROM docs WHERE id = 5), 100);
UPDATE docs SET emb = (SELECT emb FROM docs WHERE id = 99) WHERE id = 7;
SELECT vectorlists.repack('docs_acl', 1) AS members;
SELECT count(*) AS rows_found, bool_or(id = 51) AS new_row_found FROM vectorlists.docs_acl_search(1, (SELECT emb FROM docs WHERE id = 5), 100);
SELECT vectorlists.check('docs_acl') AS wrong, (SELECT a.code = b.code FROM vectorlists.docs_acl_codes a, vectorlists.docs_acl_codes b WHERE a.id = 7 AND b.id = 99) AS code_is_new;

-- Members whose row comes later (no foreign key from the list to the row)
CREATE TABLE early (who int, doc int, PRIMARY KEY (who, doc)); CREATE INDEX ON early (doc);
SELECT vectorlists.create_index('early_who', 'docs', 'id', 'emb', 'early', 'who', 'doc');
INSERT INTO early VALUES (1, 7000), (1, 20);
SELECT array_agg(id) AS found FROM vectorlists.early_who_search(1, (SELECT emb FROM docs WHERE id = 20));
SELECT count(*) AS indexes FROM vectorlists.maintain('early_who');
INSERT INTO docs SELECT 7000, 1, emb FROM docs WHERE id = 20;
SELECT array_agg(id ORDER BY id) AS found FROM vectorlists.early_who_search(1, (SELECT emb FROM docs WHERE id = 20));
SELECT vectorlists.check('early_who') AS wrong;

-- Everything in one transaction can be rolled back.
BEGIN;
INSERT INTO docs SELECT 9500, 5, emb FROM docs WHERE id = 5;
UPDATE docs SET topic = 6 WHERE id = 12;
ROLLBACK;
SELECT * FROM state;

SELECT vectorlists.drop_index(name) FROM vectorlists.indexes ORDER BY name;
SELECT count(*) AS triggers_left FROM pg_trigger WHERE tgname LIKE 'vectorlists%';
DROP VIEW state; DROP FUNCTION changes(), near(int, int, int), list(int); DROP TABLE seats, early, acl, docs;
