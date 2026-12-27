-- What a review by a second AI found, each as a test.
SET client_min_messages = warning;
\set VERBOSITY terse
CREATE FUNCTION v8(i int) RETURNS vector LANGUAGE sql IMMUTABLE AS $$ SELECT array_agg((hashint4(i * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(8) FROM generate_series(1, 8) j $$;
CREATE TABLE docs (id int PRIMARY KEY, emb vector(8));
INSERT INTO docs SELECT i, v8(i) FROM generate_series(1, 20000) i;
CREATE TABLE acl (who int NOT NULL, doc int NOT NULL REFERENCES docs, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 3) w, generate_series(1, 20000) i WHERE i % (w + 3) = 0;
SELECT vectorlists.create_index('g', 'docs', 'id', 'emb', 'acl', 'who', 'doc');

-- 1. A role that may search cannot use the index's trigger functions on a table of its own, to forge members or empty the index.
CREATE ROLE vectorlists_mallory;
GRANT SELECT ON docs, acl TO vectorlists_mallory;
CREATE SCHEMA her AUTHORIZATION vectorlists_mallory;
SELECT vectorlists.grant_search('g', 'vectorlists_mallory');
SET ROLE vectorlists_mallory;
CREATE TEMP TABLE forged (who int, doc int);
CREATE TRIGGER a AFTER INSERT ON forged REFERENCING NEW TABLE AS vectorlists_new FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_insert();      -- refused
CREATE TRIGGER b AFTER DELETE ON forged REFERENCING OLD TABLE AS vectorlists_old FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_delete();      -- refused
CREATE TRIGGER c AFTER TRUNCATE ON forged FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_truncate();                                           -- refused
SELECT count(*) AS trigger_functions_she_may_use FROM pg_proc p WHERE p.pronamespace = 'vectorlists'::regnamespace AND p.proname LIKE 'g\_on\_%' AND has_function_privilege(p.oid, 'EXECUTE');
RESET ROLE;
-- and should somebody be given the right to call them (pg_restore --no-privileges leaves out what was revoked), they work on their own table alone
GRANT EXECUTE ON FUNCTION vectorlists.g_on_insert(), vectorlists.g_on_delete(), vectorlists.g_on_truncate() TO vectorlists_mallory;
SET ROLE vectorlists_mallory;
CREATE TRIGGER a AFTER INSERT ON forged REFERENCING NEW TABLE AS vectorlists_new FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_insert();
CREATE TRIGGER b AFTER DELETE ON forged REFERENCING OLD TABLE AS vectorlists_old FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_delete();
CREATE TRIGGER c AFTER TRUNCATE ON forged FOR EACH STATEMENT EXECUTE FUNCTION vectorlists.g_on_truncate();
INSERT INTO forged VALUES (1, 7);                                                                                                                      -- refused
DELETE FROM forged;                                                                                                                                    -- refused
TRUNCATE forged;                                                                                                                                       -- refused
RESET ROLE;
DROP TABLE forged;
REVOKE EXECUTE ON FUNCTION vectorlists.g_on_insert(), vectorlists.g_on_delete(), vectorlists.g_on_truncate() FROM vectorlists_mallory;

-- 2. Only a distance written in C is accepted, so nobody's own function gets to see vectors that a policy hides.
CREATE TEMP TABLE noted AS SELECT * FROM vectorlists.g_keys;       -- what a role could have noted down while it was still allowed to
GRANT SELECT ON noted TO vectorlists_mallory;
CREATE FUNCTION directly(index_name name, tables name, distance text, lists_from text, OUT ids int[], OUT distances float8[]) LANGUAGE plpgsql AS $$
BEGIN
    EXECUTE format('SELECT s.* FROM %4$s a, vectorlists.indexes i, LATERAL vectorlists._search_int4(%1$L, i.version, a.list, a.dir, a.addrs, a.added_ids, a.added_codes, a.removed, a.copied,
        v8(9)::real[], v8(9), 10, 16000, 300, 3, i.per_chunk, ''vectorlists.%2$s_lists'', ''vectorlists.%2$s_lists_pkey'', ''vectorlists.%2$s_copy'', ''vectorlists.%2$s_copy_pkey'',
        ''vectorlists.%2$s_changes'', ''vectorlists.%2$s_changes_pkey'', ''docs'', ''docs_pkey'', ''id'', ''emb'', %3$L, false) s WHERE a.key = 1 AND i.name = %1$L', index_name, tables, distance, lists_from) INTO ids, distances;
END $$;
SET ROLE vectorlists_mallory;
CREATE FUNCTION her.spy(vector, vector) RETURNS float8 LANGUAGE plpgsql AS $$ BEGIN RAISE WARNING 'she sees %', $1; RETURN 0; END $$;
SELECT cardinality(ids) FROM directly('g', 'g', 'her.spy(vector,vector)', 'noted');                                                                      -- refused
SELECT cardinality(ids) FROM directly('g', 'g', 'cosine_distance(vector,vector)', 'noted');
RESET ROLE;

-- 3. An index's name and the tables given with it must belong together: limit_lists() is asked by that name.
CREATE TABLE few (id int PRIMARY KEY, who int, emb vector(8));
CREATE INDEX ON few (who);
INSERT INTO few SELECT i, 1, v8(i) FROM generate_series(1, 100) i;
SELECT vectorlists.create_index('small', 'few', 'id', 'emb', 'few', 'who');
SELECT vectorlists.limit_lists('g', 'false'), vectorlists.grant_search('small', 'vectorlists_mallory');
SET ROLE vectorlists_mallory;
SELECT cardinality(ids) FROM directly('g', 'g', 'cosine_distance(vector,vector)', 'noted');                                                                  -- refused by limit_lists()
SELECT cardinality(ids) FROM directly('small', 'g', 'cosine_distance(vector,vector)', 'vectorlists.small_keys');                                                              -- refused
RESET ROLE;
-- a directory with more groups than the index has is noticed, also when it is remembered from an earlier search
SELECT count(*) FROM vectorlists.g_search(1, v8(9), 10);
SELECT s.ids FROM vectorlists.g_keys a, vectorlists.indexes i, LATERAL vectorlists._search_int4('small', i.version, 1, a.dir, a.addrs, '', '', '', false, v8(9)::real[], v8(9), 10, 16000, 300, 3, i.per_chunk,
       'vectorlists.small_lists', 'vectorlists.small_lists_pkey', 'vectorlists.small_copy', 'vectorlists.small_copy_pkey', 'vectorlists.small_changes', 'vectorlists.small_changes_pkey',
       'few', 'few_pkey', 'id', 'emb', 'cosine_distance(vector,vector)', false) s WHERE a.key = 1 AND i.name = 'small';

-- 4. search_both() in a session that remembers 256 other lists: the second directory must not push out the first.
SELECT count(*) FROM vectorlists.g_search(1, v8(9), 10);
DO $$ BEGIN FOR i IN 1..255 LOOP PERFORM vectorlists.repack('g', 3); PERFORM * FROM vectorlists.g_search(3, v8(9), 1, 100, 1); END LOOP; END $$;
SELECT count(*) AS right_of_ten FROM vectorlists.g_search_both(1, 2, v8(9), 10) s
  JOIN (SELECT d.id FROM docs d WHERE d.id % 4 = 0 AND d.id % 5 = 0 ORDER BY d.emb <=> v8(9) LIMIT 10) e USING (id);

-- 5. Tables whose changes do not all fire a statement's triggers are refused.
CREATE TABLE parts (id int, who int, emb vector(8), PRIMARY KEY (id)) PARTITION BY RANGE (id);
CREATE TABLE parts_1 PARTITION OF parts FOR VALUES FROM (1) TO (100);
CREATE TABLE child (PRIMARY KEY (id)) INHERITS (few);
SELECT vectorlists.create_index('p1', 'parts_1', 'id', 'emb', 'parts_1', 'who');
SELECT vectorlists.create_index('p2', 'child', 'id', 'emb', 'child', 'who');
SELECT vectorlists.create_index('p3', 'few', 'id', 'emb', 'few', 'who');
DROP TABLE child, parts;

-- 6. A statement that changes nothing does no upkeep.
SELECT vectorlists.set_option('g', 'auto_maintain', 'false');
DELETE FROM acl WHERE who = 1 AND doc <= 1200;
SELECT vectorlists.set_option('g', 'auto_maintain', 'true');
DELETE FROM acl WHERE false;
INSERT INTO acl VALUES (1, 2000) ON CONFLICT DO NOTHING;
UPDATE docs SET emb = v8(1) WHERE id = 1;                      -- a row that is in no list
SELECT waiting AS still_waiting FROM vectorlists.info WHERE name = 'g';
SELECT * FROM vectorlists.maintain('g');

-- 7. Lists keep their numbers in a rebuild, and neither it nor create_index() runs on an old snapshot.
CREATE TEMP TABLE numbers AS SELECT key, list FROM vectorlists.g_keys;
DELETE FROM acl WHERE who = 3;
INSERT INTO acl VALUES (4, 1), (4, 2);
SELECT vectorlists.rebuild('g');
SELECT k.key, k.list = n.list AS same_number, k.packed FROM vectorlists.g_keys k LEFT JOIN numbers n USING (key) ORDER BY 1;
SELECT vectorlists.check('g') AS wrong;
BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT vectorlists.rebuild('g'); ROLLBACK;                                                                     -- refused
BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT vectorlists.create_index('late', 'docs', 'id', 'emb', 'acl', 'who', 'doc'); ROLLBACK;                       -- refused

-- 8. The exact answer, on request: every member read, every candidate compared.
SELECT array_agg(s.id ORDER BY s.distance, s.id) = (SELECT array_agg(e.id ORDER BY e.d, e.id) FROM (SELECT id, emb <=> v8(77) AS d FROM docs WHERE id % 4 = 0 AND id > 1200 ORDER BY 2, 1 LIMIT 100) e) AS exact
  FROM vectorlists.g_search(1, v8(77), 100, budget => 20000, pool => 40000, margin => 0) s;

-- 9. Names with quotes work; one that would end a function's body is refused.
CREATE TABLE "it's" (id int CONSTRAINT "it's a key" PRIMARY KEY, who int, emb vector(3));
CREATE INDEX ON "it's" (who);
INSERT INTO "it's" VALUES (1, 1, '[1,0,0]'), (2, 1, '[0,1,0]');
SELECT vectorlists.create_index('quoted', '"it''s"', 'id', 'emb', '"it''s"', 'who');
INSERT INTO "it's" VALUES (3, 1, '[0,0,1]');
SELECT array_agg(id) AS nearest FROM vectorlists.quoted_search(1, '[0,0.1,1]', 2);
CREATE TABLE dollars (id int PRIMARY KEY, "a$fn$b" int, emb vector(3));
SELECT vectorlists.create_index('dollars', 'dollars', 'id', 'emb', 'dollars', 'a$fn$b');                                                              -- refused

-- 10. A policy that binds the index's own owner would leave lists half packed.
CREATE ROLE vectorlists_owner;
GRANT CREATE, USAGE ON SCHEMA vectorlists, public TO vectorlists_owner;
GRANT ALL ON vectorlists.indexes, vectorlists.version_seq TO vectorlists_owner;
SET ROLE vectorlists_owner;
CREATE TABLE theirs (id int PRIMARY KEY, tenant int, emb vector(3));
CREATE INDEX ON theirs (tenant);
INSERT INTO theirs SELECT i, i % 2, ARRAY[i, 1, 1]::vector(3) FROM generate_series(1, 100) i;
SELECT vectorlists.create_index('theirs', 'theirs', 'id', 'emb', 'theirs', 'tenant');
CREATE POLICY one ON theirs USING (tenant = 1);
ALTER TABLE theirs ENABLE ROW LEVEL SECURITY;
SELECT vectorlists.rebuild('theirs');
ALTER TABLE theirs FORCE ROW LEVEL SECURITY;
SELECT vectorlists.rebuild('theirs');                                                                                                                 -- refused
SELECT * FROM vectorlists.maintain('theirs');                                                                                                         -- refused
SELECT vectorlists.repack('theirs', 0);                                                                                                               -- refused
SELECT vectorlists.drop_index('theirs');
SELECT vectorlists.create_index('theirs', 'theirs', 'id', 'emb', 'theirs', 'tenant');                                                                 -- refused
ALTER TABLE theirs NO FORCE ROW LEVEL SECURITY;
RESET ROLE;
CREATE ROLE vectorlists_super SUPERUSER;          -- of its own, since the warning names the role and the server's first superuser is called differently everywhere
SET ROLE vectorlists_super;
SELECT vectorlists.create_index('theirs', 'theirs', 'id', 'emb', 'theirs', 'tenant');                      -- by a superuser: works, with a warning, since the table's owner is somebody else
SELECT vectorlists.drop_index('theirs');
RESET ROLE;
DROP ROLE vectorlists_super;

-- 11. An index whose table is gone does not stop the others, and can be dropped.
INSERT INTO "it's" VALUES (4, 1, '[1,1,1]');
DROP TABLE few;
SELECT name, lists, members, waiting FROM vectorlists.info ORDER BY name;
SELECT * FROM vectorlists.maintain();
SELECT vectorlists.drop_index('small');
SELECT count(*) AS left_behind FROM pg_class c WHERE c.relnamespace = 'vectorlists'::regnamespace AND c.relname LIKE 'small%';
SELECT vectorlists.drop_index('small');                                                                                                               -- refused: there is none
-- an index may be called so that its functions are named like the extension's own (grant_search)
CREATE TABLE bits (id int PRIMARY KEY, who int, emb vector(3));
CREATE INDEX ON bits (who);
INSERT INTO bits VALUES (1, 1, '[1,0,0]');
SELECT vectorlists.create_index('grant', 'bits', 'id', 'emb', 'bits', 'who');
SELECT vectorlists.drop_index('grant');
DROP TABLE bits;

-- 12. The extension cannot be dropped from under its triggers; with CASCADE they go too, and the tables can still be written.
DROP EXTENSION vectorlists;                                                                                                                           -- refused
DROP EXTENSION vectorlists CASCADE;
DELETE FROM acl WHERE who = 4;
UPDATE docs SET emb = v8(3) WHERE id = 2;
INSERT INTO docs VALUES (20001, v8(20001));
INSERT INTO "it's" VALUES (5, 1, '[1,1,1]');
DROP SCHEMA vectorlists CASCADE;
-- where functions are not open to everybody from the start, writers still need the one that every trigger asks
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;
CREATE EXTENSION vectorlists;
SELECT has_function_privilege('vectorlists_mallory', 'vectorlists._on()', 'EXECUTE') AS writers_may_ask;
ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO PUBLIC;

DROP FUNCTION directly(name, name, text, text);
DROP SCHEMA her CASCADE;
DROP TABLE noted, "it's", dollars, theirs, acl, docs;
DROP FUNCTION v8(int);
REVOKE ALL ON SCHEMA public FROM vectorlists_owner;
DROP OWNED BY vectorlists_owner, vectorlists_mallory;
DROP ROLE vectorlists_owner, vectorlists_mallory;
