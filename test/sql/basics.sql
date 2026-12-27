-- Searches over lists kept in a table of pairs: answers, distances, options, and what is refused.
SET client_min_messages = warning;
\set VERBOSITY terse
SET extra_float_digits = 0;
CREATE EXTENSION vectorlists;

-- 3,000 rows in 64 dimensions around 30 centres, without random(): the same on every machine.
CREATE TABLE docs (id int PRIMARY KEY, topic int NOT NULL, emb vector(64) NOT NULL);
INSERT INTO docs
SELECT i, i % 30,
       (SELECT array_agg((hashint4((i % 30) * 1000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::vector(64)
          FROM generate_series(1, 64) j)
  FROM generate_series(1, 3000) i;
CREATE TABLE acl (who int NOT NULL, doc int NOT NULL REFERENCES docs ON DELETE CASCADE, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 12) w, generate_series(1, 3000) i WHERE (i * 7 + w * 13) % 12 < 1 + w % 5;

SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
SELECT name, metric, dims, groups, lists, members, folded, waiting FROM vectorlists.info;
SELECT vectorlists.check('docs_acl') AS wrong, vectorlists.moved('docs_acl') AS moved;

-- Keeping every member gives the exact answer; the defaults give nearly all of it. (These rows sit in 30 tight groups of
-- near-ties, which is hard for 1-bit codes.)
CREATE TEMP TABLE asked AS
SELECT i AS qid, 1 + i % 12 AS who, (SELECT emb FROM docs WHERE id = 1 + (i * 97) % 3000) AS v FROM generate_series(1, 100) i;
CREATE TEMP TABLE truth AS
SELECT a.qid, t.id FROM asked a, LATERAL (SELECT d.id FROM docs d JOIN acl l ON l.doc = d.id WHERE l.who = a.who ORDER BY d.emb <=> a.v, d.id LIMIT 10) t;
CREATE FUNCTION found(budget int, pool int, margin float8) RETURNS bigint LANGUAGE sql AS
$$ SELECT count(*) FROM asked a CROSS JOIN LATERAL vectorlists.docs_acl_search(a.who, a.v, 10, budget, pool, margin) s JOIN truth t ON t.qid = a.qid AND t.id = s.id $$;
SELECT count(*) AS rows_wanted, found(NULL, 3000, 0) AS keeping_all, found(NULL, 3000, 3) >= 980 AS bound_loses_little, found(NULL, NULL, 3) >= 970 AS defaults_find_most FROM truth;

-- A small budget reads only the groups nearest the question.
SELECT found(100, 3000, 0) BETWEEN 500 AND 999 AS part_of_the_list_is_read;

-- Distances come back in order, and are the true distances.
SELECT bool_and(s.distance = (d.emb <=> a.v)::float8) AS true_distances, count(*) AS n,
       (SELECT array_agg(x.id) = array_agg(x.id ORDER BY x.distance, x.id) FROM vectorlists.docs_acl_search(3, (SELECT v FROM asked WHERE qid = 2)) x) AS in_order
  FROM asked a CROSS JOIN LATERAL vectorlists.docs_acl_search(a.who, a.v, 5) s JOIN docs d ON d.id = s.id
 WHERE a.qid <= 10;

-- Several lists at once: a row in two of them comes back once.
SELECT count(*) AS n, count(DISTINCT id) AS different FROM vectorlists.docs_acl_search(ARRAY[1, 2, 3, 4], (SELECT v FROM asked WHERE qid = 7), 50);
SELECT (SELECT array_agg(id) FROM vectorlists.docs_acl_search(ARRAY[1, 2, 3], (SELECT v FROM asked WHERE qid = 7), 10, NULL, 3000, 0))
     = (SELECT array_agg(t.id) FROM (SELECT d.id FROM docs d WHERE EXISTS (SELECT 1 FROM acl l WHERE l.doc = d.id AND l.who IN (1, 2, 3))
                                      ORDER BY d.emb <=> (SELECT v FROM asked WHERE qid = 7), d.id LIMIT 10) t) AS exact_over_three_lists;
-- A key with no list, no key, and no keys at all.
SELECT count(*) AS n FROM vectorlists.docs_acl_search(999, (SELECT v FROM asked WHERE qid = 7));
SELECT count(*) AS n FROM vectorlists.docs_acl_search(NULL::int, (SELECT v FROM asked WHERE qid = 7));
SELECT count(*) AS n FROM vectorlists.docs_acl_search('{}'::int[], (SELECT v FROM asked WHERE qid = 7));
-- Asking for more rows than the list has gives the whole list.
SELECT count(*) = (SELECT count(*) FROM acl WHERE who = 5) AS whole_list FROM vectorlists.docs_acl_search(5, (SELECT v FROM asked WHERE qid = 7), 100000);

-- One build carries several versions of the inner loops and picks one for the processor. Each one this machine can run gives
-- the same answers as the plainest.
CREATE FUNCTION answers() RETURNS text LANGUAGE sql AS
$$ SELECT md5(string_agg(s.ids, ' ' ORDER BY a.qid)) FROM asked a, LATERAL (SELECT string_agg(id::text, ',') AS ids FROM vectorlists.docs_acl_search(a.who, a.v, 10, 500, 60)) s $$;
SELECT vectorlists._force_cpu(0) AS plain;
CREATE TEMP TABLE plain AS SELECT answers() AS a;
SELECT lvl, NOT ok OR same AS same_as_plain
  FROM (SELECT lvl, vectorlists._force_cpu(lvl) AS ok FROM generate_series(1, 3) lvl OFFSET 0) l, LATERAL (SELECT answers() = p.a AND lvl > 0 AS same FROM plain p) t ORDER BY lvl;

-- Long lists hold each member under two groups. A member still comes back once, and answers stay exact when all is kept.
UPDATE vectorlists.indexes SET twice_from = 1000 WHERE name = 'docs_acl';
SELECT vectorlists.repack('docs_acl', 4) AS members;
SELECT count(*) > (SELECT packed FROM vectorlists.docs_acl_keys WHERE key = 4) AS stored_twice
  FROM vectorlists.docs_acl_lists l, unnest(vectorlists._unpack_int4(l.ids, 10)) WHERE l.key = (SELECT list FROM vectorlists.docs_acl_keys WHERE key = 4);
SELECT found(NULL, 6000, 0) AS keeping_all, vectorlists.check('docs_acl') AS wrong;
SELECT count(*) AS n, count(DISTINCT id) AS different FROM vectorlists.docs_acl_search(4, (SELECT v FROM asked WHERE qid = 7), 200);

-- Short lists can keep an 8-bit copy of their vectors: fewer rows are fetched, and the answers are as good.
SELECT vectorlists.set_option('docs_acl', 'copy_upto', '800');
SELECT vectorlists.rebuild('docs_acl');
SELECT bool_and(copied = (packed <= 800)) AS short_lists_copied, count(*) FILTER (WHERE copied) AS how_many FROM vectorlists.docs_acl_keys;
SELECT found(NULL, 3000, 0) AS keeping_all, found(NULL, NULL, 3) >= 970 AS defaults_find_most;

-- Rows that moved, by an update or because the table was rewritten, are still found.
UPDATE docs SET topic = topic + 1 WHERE id % 2 = 0;
VACUUM FULL docs;
VACUUM FULL vectorlists.docs_acl_lists;
SELECT vectorlists.moved('docs_acl') > 0 AS some_moved, found(NULL, 3000, 0) AS keeping_all;
SELECT vectorlists.rebuild('docs_acl');
SELECT vectorlists.moved('docs_acl') AS moved, found(NULL, 3000, 0) AS keeping_all;

-- Refused.
SELECT * FROM vectorlists.docs_acl_search(1, (SELECT v FROM asked WHERE qid = 7), 0);
SELECT * FROM vectorlists.docs_acl_search(1, (SELECT v FROM asked WHERE qid = 7), 10, 100, 0);
SELECT * FROM vectorlists.docs_acl_search(1, '[1,2,3]');
SELECT vectorlists.set_option('docs_acl', 'no_such_option', '1');
SELECT vectorlists.set_option('nothing', 'fold_after', '1');
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('Bad Name', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('x', 'docs', 'id', 'emb', 'acl', 'who');
SELECT vectorlists.create_index('x', 'docs', 'id', 'topic', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('x', 'docs', 'topic', 'emb', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('x', 'docs', 'id', 'emb', 'acl', 'who', 'doc', 'manhattan');
SELECT vectorlists.drop_index('nothing');
-- A list table where a pair could be there twice cannot be followed by triggers.
CREATE TABLE loose (who int, doc int);
SELECT vectorlists.create_index('x', 'docs', 'id', 'emb', 'loose', 'who', 'doc');
CREATE VIEW docs_view AS SELECT * FROM docs;
SELECT vectorlists.create_index('x', 'docs_view', 'id', 'emb', 'acl', 'who', 'doc');

SELECT vectorlists.drop_index('docs_acl');
SELECT count(*) AS indexes_left FROM vectorlists.indexes;
SELECT count(*) AS tables_left FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'vectorlists' AND c.relname LIKE 'docs_acl%';
SELECT count(*) AS functions_left FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'vectorlists' AND p.proname LIKE 'docs_acl%';
SELECT count(*) AS triggers_left FROM pg_trigger WHERE tgname LIKE 'vectorlists%';
DROP FUNCTION found(int, int, float8), answers();
DROP VIEW docs_view; DROP TABLE loose, acl, docs;
