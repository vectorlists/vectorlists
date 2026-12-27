-- Other id types, key types, vector types and metrics; lists kept as a column of the row table; long vectors.
SET client_min_messages = warning;
\set VERBOSITY terse

-- bigint ids, text keys, halfvec, Euclidean distance, one list per value of a column
CREATE TABLE items (id bigint PRIMARY KEY, shop text, emb halfvec(40));
INSERT INTO items
SELECT i * 5000000000 - 9000000000000000000, 'shop ' || (i % 7),
       (SELECT array_agg((hashint4((i % 7) * 1000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::halfvec(40)
          FROM generate_series(1, 40) j)
  FROM generate_series(1, 1400) i;
CREATE INDEX ON items (shop);
SELECT vectorlists.create_index('items_shop', 'items', 'id', 'emb', 'items', 'shop', metric => 'l2');
SELECT name, metric, dims, lists, members FROM vectorlists.info;
SELECT vectorlists.check('items_shop') AS wrong;
CREATE FUNCTION item(n int) RETURNS halfvec LANGUAGE sql STABLE AS $$ SELECT emb FROM items WHERE id = n * 5000000000 - 9000000000000000000 $$;
SELECT pg_typeof(id) AS id_type, count(*) AS n FROM vectorlists.items_shop_search('shop 3', item(10)) GROUP BY 1;
SELECT (SELECT array_agg(id) FROM vectorlists.items_shop_search(ARRAY['shop 3', 'shop 4'], item(10), 10, NULL, 1400, 0))
     = (SELECT array_agg(id) FROM (SELECT id FROM items WHERE shop IN ('shop 3', 'shop 4') ORDER BY emb <-> item(10), id LIMIT 10) s) AS exact_with_l2;
SELECT count(*) >= 9 AS at_least_9_of_10 FROM vectorlists.items_shop_search('shop 3', item(10)) s
 WHERE s.id IN (SELECT id FROM items WHERE shop = 'shop 3' ORDER BY emb <-> item(10), id LIMIT 10);

-- uuid ids, bigint keys, inner product, a table of pairs
CREATE TABLE notes (id uuid PRIMARY KEY, emb vector(70));
INSERT INTO notes
SELECT md5(i::text)::uuid,
       (SELECT array_agg((hashint4((i % 9) * 1000 + j) % 1000) / 1000.0 - 0.5 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::vector(70)
          FROM generate_series(1, 70) j)
  FROM generate_series(1, 900) i;
CREATE TABLE shares (team bigint, note uuid REFERENCES notes, PRIMARY KEY (team, note));
CREATE INDEX ON shares (note);
INSERT INTO shares SELECT 10000000000 + t, md5(i::text)::uuid FROM generate_series(1, 4) t, generate_series(1, 900) i WHERE (i + t) % 3 = 0;
SELECT vectorlists.create_index('notes_team', 'notes', 'id', 'emb', 'shares', 'team', 'note', 'ip');
SELECT vectorlists.check('notes_team') AS wrong;
CREATE FUNCTION note(n int) RETURNS vector LANGUAGE sql STABLE AS $$ SELECT emb FROM notes WHERE id = md5(n::text)::uuid $$;
SELECT pg_typeof(id) AS id_type, count(*) AS n FROM vectorlists.notes_team_search(10000000002, note(5)) GROUP BY 1;
SELECT (SELECT array_agg(id) FROM vectorlists.notes_team_search(10000000002, note(5), 10, NULL, 900))
     = (SELECT array_agg(id) FROM (SELECT n.id FROM notes n JOIN shares s ON s.note = n.id WHERE s.team = 10000000002
                                    ORDER BY n.emb <#> note(5), n.id LIMIT 10) s) AS exact_with_inner_product;
INSERT INTO notes SELECT md5('new')::uuid, note(5);
INSERT INTO shares VALUES (10000000002, md5('new')::uuid);
SELECT md5('new')::uuid IN (SELECT id FROM vectorlists.notes_team_search(10000000002, note(5), 2)) AS new_uuid_found;
SELECT lists_folded, lists_repacked FROM vectorlists.maintain('notes_team');
SELECT md5('new')::uuid IN (SELECT id FROM vectorlists.notes_team_search(10000000002, note(5), 2)) AS still_found, vectorlists.check('notes_team') AS wrong;

-- Inner product, rows of very different lengths: the search may stop early only when no remaining row can be better.
CREATE TABLE lengths (id int PRIMARY KEY, k int, emb vector(70));
INSERT INTO lengths
SELECT i, i % 2, (SELECT array_agg(((hashint4((i % 9) * 1000 + j) % 1000) / 1000.0 - 0.3 + (hashint4(i * 100 + j) % 1000) / 1000.0) * (0.2 + (i % 13) / 6.0) ORDER BY j)::vector(70)
                    FROM generate_series(1, 70) j)
  FROM generate_series(1, 4001) i;
CREATE INDEX ON lengths (k);
SELECT vectorlists.create_index('lengths_k', 'lengths', 'id', 'emb', 'lengths', 'k', metric => 'ip');
CREATE FUNCTION ip_found(margin float8) RETURNS numeric LANGUAGE sql AS $$
    SELECT round(avg(n), 3) FROM (SELECT emb FROM lengths WHERE id % 97 = 0) q,
    LATERAL (SELECT count(*) / 10.0 AS n FROM vectorlists.lengths_k_search(1, q.emb, 10, 1000000, 2001, margin) s
              WHERE s.id IN (SELECT id FROM lengths WHERE k = 1 ORDER BY emb <#> q.emb, id LIMIT 10)) t $$;
SELECT ip_found(0) AS all_ranked, ip_found(3) >= 0.99 AS found_with_early_stop;
SELECT vectorlists._force_cpu(0) AS plain;
SELECT ip_found(0) AS all_ranked, ip_found(3) >= 0.99 AS found_with_early_stop;
SELECT vectorlists._force_cpu(1) IS NOT NULL AS best_again;
SELECT vectorlists.set_option('lengths_k', 'copy_upto', '10000');
SELECT vectorlists.rebuild('lengths_k');
SELECT vectorlists.check('lengths_k') AS wrong, ip_found(3) >= 0.99 AS found_with_copy;
SELECT vectorlists.drop_index('lengths_k');

-- The length of a member's code: longer than the vector for few dimensions, unless told otherwise.
SELECT vectorlists.create_index('lengths_k', 'lengths', 'id', 'emb', 'lengths', 'k', metric => 'ip', code_bits => 100);
SELECT vectorlists.create_index('lengths_k', 'lengths', 'id', 'emb', 'lengths', 'k', metric => 'ip', code_bits => 70);
SELECT ip_found(3) >= 0.99 AS found_with_70_bits, (SELECT max(octet_length(code)) FROM vectorlists.lengths_k_codes) AS bytes;
SELECT vectorlists.drop_index('lengths_k');
SELECT vectorlists.create_index('lengths_k', 'lengths', 'id', 'emb', 'lengths', 'k', metric => 'ip', code_bits => 1024);
SELECT ip_found(3) >= 0.99 AS found_with_1024_bits, (SELECT max(octet_length(code)) FROM vectorlists.lengths_k_codes) AS bytes;
SELECT vectorlists.drop_index('lengths_k');

-- Vectors so long that 32 codes do not fit a page
CREATE TABLE pages (id int PRIMARY KEY, k date, emb halfvec(3000));
INSERT INTO pages
SELECT i, date '2020-01-01' + i % 2, (SELECT array_agg((hashint4(i % 5 * 7000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::halfvec(3000) FROM generate_series(1, 3000) j)
  FROM generate_series(1, 200) i;
CREATE INDEX ON pages (k);
SELECT vectorlists.create_index('pages_k', 'pages', 'id', 'emb', 'pages', 'k', copy_upto => 1000);
SELECT per_chunk, vectorlists.check(name) AS wrong FROM vectorlists.indexes WHERE name = 'pages_k';
SELECT (SELECT array_agg(id) FROM vectorlists.pages_k_search('2020-01-02'::date, (SELECT emb FROM pages WHERE id = 8)))
     = (SELECT array_agg(id) FROM (SELECT id FROM pages WHERE k = '2020-01-02' ORDER BY emb <=> (SELECT emb FROM pages WHERE id = 8), id LIMIT 10) s) AS exact_with_long_vectors;

-- A table without a declared dimension, and one without a key on the id, are refused.
CREATE TABLE loose (id int PRIMARY KEY, k int, emb vector);
SELECT vectorlists.create_index('loose_k', 'loose', 'id', 'emb', 'loose', 'k');
CREATE TABLE nokey (id int, k int, emb vector(3));
SELECT vectorlists.create_index('nokey_k', 'nokey', 'id', 'emb', 'nokey', 'k');

-- An empty table can be indexed and filled later. A row without a vector is in no answer until it gets one.
CREATE TABLE later (id int PRIMARY KEY, k int, emb vector(3));
CREATE INDEX ON later (k);
SELECT vectorlists.create_index('later_k', 'later', 'id', 'emb', 'later', 'k');
INSERT INTO later VALUES (0, 1, '[1,0,0]'), (2, 1, '[0,1,0]'), (3, 2, '[0,0,1]'), (4, 1, NULL);
SELECT array_agg(id) AS nearest FROM vectorlists.later_k_search(1, '[0.9,0.1,0]', 5);
UPDATE later SET emb = '[1,0.1,0]' WHERE id = 4;
SELECT array_agg(id) AS nearest FROM vectorlists.later_k_search(1, '[0.9,0.1,0]', 5);
SELECT lists_folded, lists_repacked FROM vectorlists.maintain('later_k');
SELECT array_agg(id) AS nearest, vectorlists.check('later_k') AS wrong FROM vectorlists.later_k_search(1, '[0.9,0.1,0]', 5);
UPDATE later SET emb = NULL WHERE id = 0;
SELECT array_agg(id) AS nearest, vectorlists.check('later_k') AS wrong FROM vectorlists.later_k_search(1, '[0.9,0.1,0]', 5);
-- A question or a row of length zero has no direction: the cosine is not a number, and nothing fails.
INSERT INTO later VALUES (5, 1, '[0,0,0]');
SELECT count(*) AS rows_found FROM vectorlists.later_k_search(1, '[0,0,0]', 5);
SELECT vectorlists.rebuild('later_k');
SELECT array_agg(id) AS nearest, vectorlists.check('later_k') AS wrong FROM vectorlists.later_k_search(1, '[0.9,0.1,0]', 2);

SELECT vectorlists.drop_index(name) FROM vectorlists.indexes ORDER BY name;
DROP FUNCTION item(int), note(int);
DROP TABLE shares, notes, items, pages, loose, nokey, later;
