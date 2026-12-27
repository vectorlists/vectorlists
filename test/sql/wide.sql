-- Codes so long that 32 of them do not fit one page: a block goes on in further rows, and nothing leaves its page.
SET client_min_messages = warning;
\set VERBOSITY terse
CREATE FUNCTION w_vec(i int, d int) RETURNS real[] LANGUAGE sql IMMUTABLE AS $$
    SELECT array_agg((hashint4((i % 11) * 5000 + j) % 1000) / 1000.0 + (hashint4(i * 5000 + j) % 1000) / 900.0 ORDER BY j) FROM generate_series(1, d) j $$;

-- 2,100 dimensions, int ids, cosine: two rows per block
CREATE TABLE w_docs (id int PRIMARY KEY, emb vector(2100));
INSERT INTO w_docs SELECT i, w_vec(i, 2100)::vector(2100) FROM generate_series(1, 700) i;
CREATE TABLE w_acl (list int, doc int REFERENCES w_docs, PRIMARY KEY (list, doc));
CREATE INDEX ON w_acl (doc);
INSERT INTO w_acl SELECT l, i FROM generate_series(1, 3) l, generate_series(1, 700) i WHERE l = 1 OR (i + l) % l = 0;
INSERT INTO w_acl SELECT 4, i FROM generate_series(1, 5) i;
SELECT vectorlists.create_index('w', 'w_docs', 'id', 'emb', 'w_acl', 'list', 'doc');
SELECT vectorlists.check('w') AS wrong, vectorlists.moved('w') AS moved;
SELECT key AS list, count(*) FILTER (WHERE chunk >= 0) AS blocks, count(*) FILTER (WHERE chunk < 0) AS further_rows,
       sum(length(ids)) / 10 AS members, sum(length(codes)) = 32 * 273 * count(*) FILTER (WHERE chunk >= 0) AS codes_whole
  FROM vectorlists.w_lists GROUP BY 1 ORDER BY 1;
SELECT pg_relation_size(reltoastrelid) AS bytes_outside_the_rows FROM pg_class WHERE oid = 'vectorlists.w_lists'::regclass;

-- the exact ten, first with every candidate ranked, then with the default early stop; with few members read, most of them
CREATE FUNCTION w_found(l int, budget int, pool int, margin float8) RETURNS numeric LANGUAGE sql AS $$
    SELECT round(avg(n), 3) FROM (SELECT emb FROM w_docs WHERE id % 29 = 0) q,
    LATERAL (SELECT count(*) / least(10.0, (SELECT count(*) FROM w_acl WHERE list = l)) AS n FROM vectorlists.w_search(l, q.emb, 10, budget, pool, margin) s
              WHERE s.id IN (SELECT d.id FROM w_docs d JOIN w_acl a ON a.doc = d.id WHERE a.list = l ORDER BY d.emb <=> q.emb, d.id LIMIT 10)) t $$;
SELECT l AS list, w_found(l, 1000, 700, 0) AS all_ranked, w_found(l, 1000, 300, 3) >= 0.98 AS found_with_early_stop,
       w_found(l, 1000, 40, 0) >= 0.9 AS found_by_the_codes FROM generate_series(1, 4) l;
SELECT vectorlists._force_cpu(0) AS plain;
SELECT l AS list, w_found(l, 1000, 700, 0) AS all_ranked, w_found(l, 1000, 40, 0) >= 0.9 AS found_by_the_codes FROM generate_series(1, 4) l;
SELECT vectorlists._force_cpu(1) IS NOT NULL AS best_again;

-- rows in both of two lists
SELECT (SELECT array_agg(id) FROM vectorlists.w_search_both(2, 3, w_vec(12, 2100)::vector, 10, 1000, 700, 0))
     = (SELECT array_agg(id) FROM (SELECT d.id FROM w_docs d JOIN w_acl a ON a.doc = d.id AND a.list = 2 JOIN w_acl b ON b.doc = d.id AND b.list = 3
                                    ORDER BY d.emb <=> w_vec(12, 2100)::vector, d.id LIMIT 10) s) AS both_exact;

-- without their addresses, or with wrong ones, blocks and their further rows are found through the index
CREATE TABLE w_before AS SELECT l, i, array(SELECT id FROM vectorlists.w_search(l, w_vec(i, 2100)::vector, 10, 1000, 40, 0)) AS ids FROM generate_series(1, 4) l, generate_series(1, 700, 70) i;
BEGIN;
UPDATE vectorlists.w_keys SET addrs = '';
SELECT count(*) FILTER (WHERE ids <> array(SELECT id FROM vectorlists.w_search(l, w_vec(i, 2100)::vector, 10, 1000, 40, 0))) AS different FROM w_before;
ROLLBACK;
BEGIN;
UPDATE vectorlists.w_keys k SET addrs = substring(addrs FROM 7) || substring(addrs FROM 1 FOR 6);
SELECT count(*) FILTER (WHERE ids <> array(SELECT id FROM vectorlists.w_search(l, w_vec(i, 2100)::vector, 10, 1000, 40, 0))) AS different FROM w_before;
ROLLBACK;

-- changes, folding, packing anew
INSERT INTO w_docs SELECT i, w_vec(i, 2100)::vector(2100) FROM generate_series(701, 760) i;
INSERT INTO w_acl SELECT 4, i FROM generate_series(701, 760) i;
DELETE FROM w_acl WHERE list = 1 AND doc % 5 = 0;
SELECT w_found(1, 1000, 700, 0) AS list_1, w_found(4, 1000, 700, 0) AS list_4, vectorlists.check('w') AS wrong;
SELECT vectorlists.repack('w', 4) AS members, vectorlists.repack('w', 1) AS members_1;
SELECT w_found(1, 1000, 700, 0) AS list_1, w_found(4, 1000, 700, 0) AS list_4, vectorlists.check('w') AS wrong;

-- A few dimensions much larger than the others: the bound that stops the search holds only because codes are rotated.
CREATE TABLE w_skewed (id int PRIMARY KEY, k int, emb vector(600));
INSERT INTO w_skewed
SELECT i, 1, (SELECT array_agg((hashint4(i * 700 + j) % 1000) / 1000.0 * CASE WHEN j % 60 = 0 THEN 8 ELSE 0.5 END ORDER BY j)::vector(600) FROM generate_series(1, 600) j)
  FROM generate_series(1, 3000) i;
CREATE INDEX ON w_skewed (k);
SET client_min_messages = notice;
SELECT vectorlists.create_index('skewed', 'w_skewed', 'id', 'emb', 'w_skewed', 'k', metric => 'l2');
ALTER TABLE w_skewed ALTER emb SET STORAGE PLAIN;
VACUUM FULL w_skewed;
SELECT vectorlists.moved('skewed') > 0.9 AS rows_moved, pg_relation_size((SELECT reltoastrelid FROM pg_class WHERE relname = 'w_skewed')) AS vectors_outside;
SELECT vectorlists.rebuild('skewed');
SELECT vectorlists.moved('skewed') AS moved;
SET client_min_messages = warning;
SELECT avg(n) >= 0.99 AS found_with_early_stop
  FROM (SELECT emb FROM w_skewed WHERE id % 60 = 0) q,
  LATERAL (SELECT count(*) / 10.0 AS n FROM vectorlists.skewed_search(1, q.emb, 10, 3000, 1000, 3) s
            WHERE s.id IN (SELECT id FROM w_skewed ORDER BY emb <-> q.emb, id LIMIT 10)) t;
SELECT vectorlists.drop_index('skewed');

-- 4,000 dimensions, uuid ids, Euclidean distance: three rows per block
CREATE TABLE w_notes (id uuid PRIMARY KEY, k int, emb halfvec(4000));
INSERT INTO w_notes SELECT md5(i::text)::uuid, i % 2, w_vec(i, 4000)::halfvec(4000) FROM generate_series(1, 300) i;
CREATE INDEX ON w_notes (k);
SELECT vectorlists.create_index('w4', 'w_notes', 'id', 'emb', 'w_notes', 'k', metric => 'l2');
SELECT count(*) FILTER (WHERE chunk >= 0) AS blocks, count(*) FILTER (WHERE chunk < 0) AS further_rows FROM vectorlists.w4_lists;
SELECT vectorlists.check('w4') AS wrong,
       (SELECT bool_and((SELECT array_agg(id) FROM vectorlists.w4_search(1, q.emb, 10, 1000, 200, 0))
                      = (SELECT array_agg(id) FROM (SELECT id FROM w_notes WHERE k = 1 ORDER BY emb <-> q.emb, id LIMIT 10) s))
          FROM (SELECT emb FROM w_notes ORDER BY id LIMIT 20) q) AS exact;
SELECT vectorlists.drop_index('w4'), vectorlists.drop_index('w');
