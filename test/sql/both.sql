-- Search in the members that two lists share, against the exact answer.
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vectorlists CASCADE;
SELECT setseed(0.7);
CREATE TABLE b_rows (id int PRIMARY KEY, v vector(24));
INSERT INTO b_rows SELECT i, (SELECT array_agg(((i * 7 + j * 3) % 11) / 5.0 + random() + 0 * i) FROM generate_series(1, 24) j)::vector FROM generate_series(-3000, 9000) i;
CREATE TABLE b_lists (list int, row int, PRIMARY KEY (list, row));
INSERT INTO b_lists
    SELECT 1, i FROM generate_series(-3000, 9000) i WHERE i % 2 = 0 UNION ALL       -- half
    SELECT 2, i FROM generate_series(-3000, 9000) i WHERE i % 3 = 0 UNION ALL       -- a third
    SELECT 3, i FROM generate_series(-3000, 9000) i WHERE i % 97 = 0 UNION ALL      -- short
    SELECT 4, i FROM generate_series(-3000, 9000) i WHERE i % 2 <> 0 UNION ALL      -- shares nothing with 1
    SELECT 5, 42;
SELECT vectorlists.create_index('b', 'b_rows', 'id', 'v', 'b_lists', 'list', 'row', metric => 'l2');

-- how many of the exact ten each pair misses, over 12 questions; equally near rows count as equal
CREATE FUNCTION b_missed(x int, y int, budget int DEFAULT 100000) RETURNS bigint LANGUAGE sql AS $$
    SELECT sum(e.n - (SELECT count(*) FROM vectorlists.b_search_both(x, y, q.v, 10, budget, 2000) s WHERE s.distance <= e.far + 1e-6))::bigint
      FROM generate_series(1, 12) n
     CROSS JOIN LATERAL (SELECT r.v FROM b_rows r WHERE r.id = n * 700 - 1000) q
     CROSS JOIN LATERAL (SELECT count(*) AS n, max(d) AS far FROM (
         SELECT r.v <-> q.v AS d FROM b_rows r JOIN b_lists a ON a.row = r.id AND a.list = x JOIN b_lists b ON b.row = r.id AND b.list = y ORDER BY 1 LIMIT 10) t) e
$$;
CREATE FUNCTION b_wrong(x int, y int) RETURNS bigint LANGUAGE sql AS $$
    SELECT count(*) FROM generate_series(1, 12) n
     CROSS JOIN LATERAL (SELECT r.v FROM b_rows r WHERE r.id = n * 700 - 1000) q
     CROSS JOIN LATERAL vectorlists.b_search_both(x, y, q.v, 10) s
     WHERE NOT EXISTS (SELECT 1 FROM b_lists a WHERE a.list = x AND a.row = s.id) OR NOT EXISTS (SELECT 1 FROM b_lists b WHERE b.list = y AND b.row = s.id)
$$;
SELECT x, y, b_missed(x, y), b_wrong(x, y) FROM (VALUES (1, 2), (2, 1), (1, 3), (3, 2), (1, 4), (1, 5), (1, 1), (2, 99)) p(x, y);
SELECT count(*) FROM vectorlists.b_search_both(1, 4, (SELECT v FROM b_rows WHERE id = 1), 10);
SELECT count(*), count(DISTINCT id) FROM vectorlists.b_search_both(1, 2, (SELECT v FROM b_rows WHERE id = 1), 5000, 100000, 20000);
SELECT count(*) AS should_be FROM b_rows WHERE id % 6 = 0;
-- a small budget goes in rounds
SELECT b_missed(1, 2, 200) < 60 AS some_found;

-- changes to either list, waiting, folded and packed
DELETE FROM b_lists WHERE list = 1 AND row % 10 = 0;
DELETE FROM b_lists WHERE list = 2 AND row BETWEEN 100 AND 700;
INSERT INTO b_lists SELECT 2, i FROM generate_series(-3000, 9000) i WHERE i % 7 = 0 ON CONFLICT DO NOTHING;
INSERT INTO b_lists SELECT 3, i FROM generate_series(1, 90) i ON CONFLICT DO NOTHING;
UPDATE b_rows SET v = (SELECT v FROM b_rows WHERE id = 1) WHERE id IN (6, 14, 1000);
SELECT x, y, b_missed(x, y), b_wrong(x, y) FROM (VALUES (1, 2), (2, 3), (3, 1)) p(x, y);
SELECT count(*) > 0 AS maintained FROM vectorlists.maintain('b');
SELECT x, y, b_missed(x, y), b_wrong(x, y) FROM (VALUES (1, 2), (2, 3), (3, 1)) p(x, y);

-- a policy on the list table: only what this user may see
CREATE ROLE b_reader;
GRANT SELECT ON b_rows, b_lists TO b_reader;
SELECT vectorlists.grant_search('b', 'b_reader');
ALTER TABLE b_lists ENABLE ROW LEVEL SECURITY;
CREATE POLICY p ON b_lists TO b_reader USING (list <> 2);
SET ROLE b_reader;
SELECT count(*) FROM vectorlists.b_search_both(1, 3, (SELECT v FROM b_rows WHERE id = 1), 10);
SELECT count(*) FROM vectorlists.b_search_both(1, 2, (SELECT v FROM b_rows WHERE id = 1), 10);
RESET ROLE;
SELECT vectorlists.drop_index('b');
SELECT count(*) FROM pg_proc WHERE proname = 'b_search_both';
DROP TABLE b_rows, b_lists CASCADE;
DROP FUNCTION b_missed, b_wrong;
DROP OWNED BY b_reader;
DROP ROLE b_reader;

-- the same with bigint and uuid ids, negative ones among them, and halfvec
CREATE TABLE b_big (id bigint PRIMARY KEY, u uuid UNIQUE NOT NULL, v halfvec(24));
INSERT INTO b_big SELECT i * 3000000000, md5(i::text)::uuid, (SELECT array_agg(((i * 7 + j * 3) % 11) / 5.0 + random() + 0 * i) FROM generate_series(1, 24) j)::real[]::halfvec FROM generate_series(-2000, 6000) i;
CREATE TABLE b_big_lists (list int, id bigint, u uuid, PRIMARY KEY (list, id), UNIQUE (list, u));
INSERT INTO b_big_lists SELECT l, id, u FROM b_big, generate_series(1, 2) l WHERE CASE l WHEN 1 THEN id / 3000000000 % 2 = 0 ELSE id / 3000000000 % 5 < 2 END;
SELECT vectorlists.create_index('b8', 'b_big', 'id', 'v', 'b_big_lists', 'list', 'id');
SELECT vectorlists.create_index('bu', 'b_big', 'u', 'v', 'b_big_lists', 'list', 'u');
SELECT count(*) AS exact_ten, count(b8.id) AS bigint, count(bu.id) AS uuid
  FROM (SELECT v FROM b_big WHERE id = 1200000000000) q
 CROSS JOIN LATERAL (SELECT r.id, r.u FROM b_big r WHERE (SELECT count(*) FROM b_big_lists l WHERE l.id = r.id) = 2 ORDER BY r.v <=> q.v LIMIT 10) e
  LEFT JOIN LATERAL vectorlists.b8_search_both(1, 2, q.v, 10, 100000, 2000) b8 ON b8.id = e.id
  LEFT JOIN LATERAL vectorlists.bu_search_both(2, 1, q.v, 10, 100000, 2000) bu ON bu.id = e.u;
SELECT vectorlists.drop_index('b8'), vectorlists.drop_index('bu');
DROP TABLE b_big, b_big_lists;
