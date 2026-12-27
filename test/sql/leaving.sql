-- Members near the question that left their list, or whose vector changed, must not take the place of those still in it.
-- Every search here keeps 100 candidates, and up to 600 entries nearer to the question are void. With so few, a list packed
-- a moment ago gives 0.89 (list 1) and 0.98 to 1.00 (list 2) of the exact ten, so the changes must not do worse than that.
SET client_min_messages = warning;
\set VERBOSITY terse

-- 6,000 rows in 10 topics; topic 7 is the one asked about. Numbers from a hash, the same on every version
CREATE FUNCTION l_vec(id int, topic int) RETURNS vector LANGUAGE sql IMMUTABLE AS $$
    SELECT array_agg((2 * cos(topic * 1.7 + d * d * 0.37 * topic) + h1 * cos(d * 0.9) + h2 * cos(d * 1.9) + h3 * cos(d * 2.7))::real ORDER BY d)::vector
      FROM generate_series(1, 64) d, (SELECT hashint4(id * 7 + 1) / 2147483648.0 AS h1, hashint4(id * 7 + 2) / 2147483648.0 AS h2, hashint4(id * 7 + 3) / 2147483648.0 AS h3) h $$;
CREATE TABLE l_docs (id int PRIMARY KEY, topic int NOT NULL, emb vector(64) NOT NULL);
INSERT INTO l_docs SELECT i, i % 10, l_vec(i, i % 10) FROM generate_series(1, 6000) i;
CREATE TABLE l_acl (list int, doc int REFERENCES l_docs, PRIMARY KEY (list, doc));
INSERT INTO l_acl SELECT 1, i FROM generate_series(1, 6000) i WHERE i % 10 <> 7;
INSERT INTO l_acl SELECT 2, i FROM generate_series(1, 6000) i WHERE i % 3 = 0;
CREATE INDEX ON l_acl (doc);
SELECT vectorlists.create_index('leaving', 'l_docs', 'id', 'emb', 'l_acl', 'list', 'doc', metric => 'l2');

-- the share of the exact ten that a search finds, over 20 questions about topic 7, with 100 candidates
CREATE TABLE l_asked AS SELECT i, l_vec(100000 + i, 7) AS v FROM generate_series(1, 20) i;
CREATE FUNCTION l_found(l int) RETURNS numeric LANGUAGE sql AS $$
    SELECT round(avg((SELECT count(*) FROM vectorlists.leaving_search(l, q.v, 10, 6000, 100) s WHERE s.distance <= e.tenth + 1e-6)) / 10, 2)
      FROM l_asked q CROSS JOIN LATERAL (SELECT max(t.d) AS tenth FROM (SELECT d.emb <-> q.v AS d FROM l_acl a JOIN l_docs d ON d.id = a.doc WHERE a.list = l ORDER BY 1 LIMIT 10) t) e $$;
CREATE FUNCTION l_state(l int) RETURNS text LANGUAGE sql AS $$
    SELECT format('packed %s, since %s, left %s, twice %s, waiting %s', k.packed, k.added, octet_length(k.removed) / 4, k.again, (SELECT count(*) FROM vectorlists.leaving_changes c WHERE c.list = k.list))
      FROM vectorlists.leaving_keys k WHERE k.key = l $$;
SELECT l_found(1) >= 0.85 AS before, l_state(1) AS state;

-- the 600 rows of topic 7 join, are packed, and leave again: first some of them, then all, then they are folded in
SELECT vectorlists.set_option('leaving', 'auto_maintain', 'false');
SELECT vectorlists.set_option('leaving', 'repack_share', '0.6');
INSERT INTO l_acl SELECT 1, i FROM generate_series(1, 6000) i WHERE i % 10 = 7;
SELECT vectorlists.repack('leaving', 1);
SELECT l_found(1) >= 0.85 AS joined, l_state(1) AS state;
DELETE FROM l_acl WHERE list = 1 AND doc IN (SELECT i FROM generate_series(1, 6000) i WHERE i % 10 = 7 ORDER BY i LIMIT 300);
SELECT l_found(1) >= 0.85 AS some_left, l_state(1) AS state;
DELETE FROM l_acl WHERE list = 1 AND doc IN (SELECT i FROM generate_series(1, 6000) i WHERE i % 10 = 7);
SELECT l_found(1) >= 0.85 AS all_left, l_state(1) AS state;
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(1) >= 0.85 AS folded, l_state(1) AS state;

-- they come back, which leaves two entries of each, and leave once more
INSERT INTO l_acl SELECT 1, i FROM generate_series(1, 6000) i WHERE i % 10 = 7;
SELECT l_found(1) >= 0.85 AS back, l_state(1) AS state;
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(1) >= 0.85 AS back_folded, l_state(1) AS state;
DELETE FROM l_acl WHERE list = 1 AND doc IN (SELECT i FROM generate_series(1, 6000) i WHERE i % 10 = 7);
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(1) >= 0.85 AS left_again, l_state(1) AS state;
SELECT vectorlists.check('leaving') AS wrong;

-- in list 2 the rows of topic 7 stay, but their vectors move to another topic: first waiting, then folded in, then once more
SELECT l_found(2) >= 0.95 AS before, l_state(2) AS state;
INSERT INTO l_acl SELECT 2, i FROM generate_series(1, 6000) i WHERE i % 10 = 7 ON CONFLICT DO NOTHING;
SELECT vectorlists.repack('leaving', 2);
UPDATE l_docs SET emb = l_vec(id, 23) WHERE topic = 7 AND id <= 3400;
SELECT l_found(2) >= 0.95 AS moved, l_state(2) AS state;
UPDATE l_docs SET emb = l_vec(id, 23) WHERE topic = 7 AND id > 3400;
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(2) >= 0.95 AS moved_folded, l_state(2) AS state;
UPDATE l_docs SET emb = l_vec(id, 7) WHERE topic = 7;
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(2) >= 0.95 AS returned, l_state(2) AS state;
UPDATE l_docs SET emb = l_vec(id, 31) WHERE topic = 7;
SELECT * FROM vectorlists.maintain('leaving');
SELECT l_found(2) >= 0.95 AS moved_again, l_state(2) AS state;
SELECT vectorlists.check('leaving') AS wrong;

-- both lists at once
CREATE FUNCTION l_found_both() RETURNS numeric LANGUAGE sql AS $$
    SELECT round(avg((SELECT count(*) FROM vectorlists.leaving_search_both(1, 2, q.v, 10, 6000, 100) s WHERE s.distance <= e.tenth + 1e-6)) / 10, 2)
      FROM l_asked q CROSS JOIN LATERAL (SELECT max(t.d) AS tenth FROM (SELECT d.emb <-> q.v AS d FROM l_acl a JOIN l_acl b ON b.doc = a.doc AND b.list = 2 JOIN l_docs d ON d.id = a.doc
                                                                         WHERE a.list = 1 ORDER BY 1 LIMIT 10) t) e $$;
SELECT l_found_both() >= 0.95 AS both_lists;
SELECT vectorlists.repack('leaving', 1), vectorlists.repack('leaving', 2);
SELECT l_found(1) >= 0.85 AS repacked, l_found(2) >= 0.95 AS repacked2, l_found_both() >= 0.95 AS both_lists, l_state(1) AS state, l_state(2) AS state2;
SELECT vectorlists.drop_index('leaving');
DROP TABLE l_acl, l_docs, l_asked;
DROP FUNCTION l_vec(int, int), l_found(int), l_found_both(), l_state(int);
