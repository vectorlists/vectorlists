-- Who can read what: a search can never return a row outside the lists it was asked for, a writer needs no rights on the
-- packed tables, and row-level security can bind a database role to its own list.
SET client_min_messages = warning;
\set VERBOSITY terse
CREATE TABLE docs (id int PRIMARY KEY, emb vector(64));
INSERT INTO docs
SELECT i, (SELECT array_agg((hashint4((i % 30) * 1000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::vector(64)
             FROM generate_series(1, 64) j)
  FROM generate_series(1, 2000) i;
CREATE TABLE acl (who name NOT NULL, doc int NOT NULL REFERENCES docs ON DELETE CASCADE, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT 'vectorlists_alice', i FROM generate_series(1, 2000) i WHERE i % 3 = 0;
INSERT INTO acl SELECT 'vectorlists_bob', i FROM generate_series(1, 2000) i WHERE i % 5 = 0;
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc');

-- 1. No leak: over 200 questions for each user, no row outside the user's list comes back: while changes wait, once they
--    are folded in, and once the lists are packed anew.
CREATE VIEW leaks AS
SELECT u.who, count(*) AS rows_returned, count(*) FILTER (WHERE NOT EXISTS (SELECT 1 FROM acl l WHERE l.who = u.who AND l.doc = s.id)) AS leaked
  FROM (VALUES ('vectorlists_alice'::name), ('vectorlists_bob')) u(who), generate_series(1, 200) q,
       LATERAL vectorlists.docs_acl_search(u.who, (SELECT emb FROM docs WHERE id = 1 + (q * 97) % 2000)) s
 GROUP BY u.who ORDER BY u.who;
SELECT vectorlists.set_option('docs_acl', 'auto_maintain', 'false');
SELECT vectorlists.set_option('docs_acl', 'repack_share', '10');
DELETE FROM acl WHERE who = 'vectorlists_alice' AND doc % 2 = 0;
INSERT INTO acl SELECT 'vectorlists_bob', i FROM generate_series(1, 2000) i WHERE i % 5 = 1;
SELECT * FROM leaks;
SELECT * FROM vectorlists.maintain('docs_acl');
SELECT * FROM leaks;
SELECT vectorlists.set_option('docs_acl', 'repack_share', '0.2');
SELECT * FROM vectorlists.maintain('docs_acl');
SELECT * FROM leaks;
SELECT vectorlists.set_option('docs_acl', 'auto_maintain', 'true');

-- 2. A role that may write the list but has no rights on the packed tables: its grants and revokes still reach the index.
CREATE ROLE vectorlists_writer;
GRANT SELECT, INSERT, DELETE ON acl TO vectorlists_writer;
GRANT SELECT ON docs TO vectorlists_writer;
SET ROLE vectorlists_writer;
INSERT INTO acl VALUES ('vectorlists_alice', 2);
DELETE FROM acl WHERE who = 'vectorlists_alice' AND doc = 3;
SELECT count(*) FROM vectorlists.docs_acl_lists;                            -- refused: no rights on the packed tables
RESET ROLE;
SELECT string_agg(id::text || op::text, ' ' ORDER BY id) AS changes FROM vectorlists.docs_acl_changes;
SELECT vectorlists.check('docs_acl') AS wrong;

-- 3. Row-level security: each database role reads only its own rows of the list, and only its own packed list.
CREATE ROLE vectorlists_alice; CREATE ROLE vectorlists_bob;
SELECT vectorlists.grant_search('docs_acl', 'vectorlists_alice'), vectorlists.grant_search('docs_acl', 'vectorlists_bob');
SET ROLE vectorlists_alice;
SELECT count(*) FROM vectorlists.docs_acl_search('vectorlists_alice', array_fill(1, ARRAY[64])::vector);   -- refused: she may not read the rows
RESET ROLE;
GRANT SELECT ON docs, acl TO vectorlists_alice, vectorlists_bob;
ALTER TABLE acl ENABLE ROW LEVEL SECURITY;
CREATE POLICY own ON acl FOR SELECT USING (who = current_user);
CREATE POLICY writers ON acl TO vectorlists_writer USING (true) WITH CHECK (true);
ALTER TABLE docs ENABLE ROW LEVEL SECURITY;
CREATE POLICY readable ON docs FOR SELECT USING (EXISTS (SELECT 1 FROM acl l WHERE l.doc = docs.id));

CREATE TEMP TABLE args AS SELECT k.*, (SELECT emb FROM docs WHERE id = 9) AS q FROM vectorlists.docs_acl_keys k WHERE k.key = 'vectorlists_bob';
GRANT SELECT ON args TO vectorlists_alice;
CREATE FUNCTION directly(OUT ids int[], OUT distances float8[]) LANGUAGE sql AS $$
    SELECT s.* FROM args a, LATERAL vectorlists._search_int4('docs_acl', a.version, a.list, a.dir, a.addrs, a.added_ids, a.added_codes, a.removed, a.copied, a.q::real[], a.q,
        10, 16000, 300, 3, 96, 'vectorlists.docs_acl_lists', 'vectorlists.docs_acl_lists_pkey', 'vectorlists.docs_acl_copy', 'vectorlists.docs_acl_copy_pkey',
        'vectorlists.docs_acl_changes', 'vectorlists.docs_acl_changes_pkey', 'docs', 'docs_pkey', 'id', 'emb', 'cosine_distance(vector,vector)', false) s $$;
SET ROLE vectorlists_alice;
SELECT count(*) AS own_rows, bool_and(s.distance = (d.emb <=> (SELECT emb FROM docs WHERE id = 9))) AS true_distances
  FROM vectorlists.docs_acl_search(current_user, (SELECT emb FROM docs WHERE id = 9)) s JOIN docs d USING (id);
SELECT count(*) AS rows_from_bobs_list FROM vectorlists.docs_acl_search('vectorlists_bob'::name, (SELECT emb FROM docs WHERE id = 9));
-- Calling the C function herself, she gets ids (which she may read in the packed tables) but no distances to hidden rows.
SELECT cardinality(ids) AS ids, distances = array_fill(0::float8, ARRAY[10]) AS no_distances FROM directly();
RESET ROLE;
-- limit_lists() closes the packed tables too.
SELECT vectorlists.limit_lists('docs_acl', 'key = current_user');
SET ROLE vectorlists_alice;
SELECT count(DISTINCT key) AS lists_she_can_read FROM vectorlists.docs_acl_lists;
SELECT * FROM directly();                                                   -- refused
SELECT count(*) AS own_rows FROM vectorlists.docs_acl_search(current_user, (SELECT emb FROM docs WHERE id = 9));
SELECT count(*) AS rows_from_bobs_list FROM vectorlists.docs_acl_search('vectorlists_bob'::name, (SELECT emb FROM docs WHERE id = 9));
SELECT count(*) AS rows_asking_for_both, count(*) FILTER (WHERE id % 3 <> 0 AND id <> 2) AS not_her_own
  FROM vectorlists.docs_acl_search(ARRAY['vectorlists_bob'::name, 'vectorlists_alice'], (SELECT emb FROM docs WHERE id = 9), 50);
INSERT INTO acl VALUES ('vectorlists_alice', 5);                            -- refused: she may not grant
SELECT vectorlists.drop_index('docs_acl');                                  -- refused
SELECT vectorlists.set_option('docs_acl', 'fold_after', '1');               -- refused
RESET ROLE;
-- Writers still reach the index with row-level security on.
SET ROLE vectorlists_writer;
INSERT INTO acl VALUES ('vectorlists_alice', 4);
RESET ROLE;
SELECT vectorlists.check('docs_acl') AS wrong;
SET ROLE vectorlists_alice;
SELECT 4 IN (SELECT id FROM vectorlists.docs_acl_search(current_user, (SELECT emb FROM docs WHERE id = 4), 3)) AS sees_new_grant;
RESET ROLE;
-- The tables' owner is not bound by the policies and still gets the short path.
SELECT count(*) AS rows_from_bobs_list FROM vectorlists.docs_acl_search('vectorlists_bob'::name, (SELECT emb FROM docs WHERE id = 9));

-- 4. Names are data, never SQL.
CREATE TABLE "odd ""table""; DROP TABLE docs; --" ("the id" int PRIMARY KEY, "k; DROP TABLE docs" text, "v'" vector(3));
INSERT INTO "odd ""table""; DROP TABLE docs; --" VALUES (1, 'a''; DROP TABLE docs; --', '[1,0,0]'), (2, 'a''; DROP TABLE docs; --', '[0,1,0]');
SELECT vectorlists.create_index('odd', '"odd ""table""; DROP TABLE docs; --"', 'the id', 'v''', '"odd ""table""; DROP TABLE docs; --"', 'k; DROP TABLE docs');
SELECT array_agg(id) AS nearest FROM vectorlists.odd_search('a''; DROP TABLE docs; --', '[0,1,0.1]', 2);
SELECT vectorlists.repack('odd', 'a''; DROP TABLE docs; --'::text) AS members;
SELECT count(*) AS docs_still_there FROM docs;
SELECT vectorlists.create_index('x; drop table docs', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
CREATE TABLE "br{ace}" (id int PRIMARY KEY, k int, emb vector(3));
SELECT vectorlists.create_index('brace', '"br{ace}"', 'id', 'emb', '"br{ace}"', 'k');

-- 5. The C function trusts none of its arguments.
SELECT vectorlists._search_int4('docs_acl', a.version, a.list, '\x01', a.addrs, a.added_ids, a.added_codes, a.removed, a.copied, a.q::real[], a.q, 10, 16000, 300, 3, 96,
        'vectorlists.docs_acl_lists', 'vectorlists.docs_acl_lists_pkey', 'vectorlists.docs_acl_copy', 'vectorlists.docs_acl_copy_pkey', 'vectorlists.docs_acl_changes', 'vectorlists.docs_acl_changes_pkey', 'docs', 'docs_pkey', 'id', 'emb', 'cosine_distance(vector,vector)', false) FROM args a;
SELECT vectorlists._search_int4('docs_acl', a.version, a.list, a.dir, a.addrs, a.added_ids, a.added_codes, a.removed, a.copied, a.q::real[], a.q, 10, 16000, 300, 3, 96,
        'vectorlists.docs_acl_lists', 'docs_pkey', 'vectorlists.docs_acl_copy', 'vectorlists.docs_acl_copy_pkey', 'vectorlists.docs_acl_changes', 'vectorlists.docs_acl_changes_pkey', 'docs', 'docs_pkey', 'id', 'emb', 'cosine_distance(vector,vector)', false) FROM args a;
SELECT vectorlists._search_int4('docs_acl', a.version, a.list, a.dir, a.addrs, a.added_ids, a.added_codes, a.removed, a.copied, a.q::real[], a.q, 10, 16000, 300, 3, 96,
        'vectorlists.docs_acl_lists', 'vectorlists.docs_acl_lists_pkey', 'vectorlists.docs_acl_copy', 'vectorlists.docs_acl_copy_pkey', 'vectorlists.docs_acl_changes', 'vectorlists.docs_acl_changes_pkey', 'docs', 'docs_pkey', 'id', 'emb', 'int4pl(int,int)', false) FROM args a;
SELECT cardinality((vectorlists._search_int4('docs_acl', a.version, a.list, a.dir, '\x000000000001ffffffffffffffffffff', a.added_ids, a.added_codes, a.removed, a.copied, a.q::real[], a.q, 10, 16000, 300, 3, 96,
        'vectorlists.docs_acl_lists', 'vectorlists.docs_acl_lists_pkey', 'vectorlists.docs_acl_copy', 'vectorlists.docs_acl_copy_pkey', 'vectorlists.docs_acl_changes', 'vectorlists.docs_acl_changes_pkey', 'docs', 'docs_pkey', 'id', 'emb', 'cosine_distance(vector,vector)', false)).ids) AS wrong_addresses_are_noticed FROM args a;

SELECT vectorlists.rebuild('docs_acl') AS rebuilt_though_a_view_uses_it;
DROP FUNCTION directly(); DROP VIEW leaks;
SELECT vectorlists.drop_index(name) FROM vectorlists.indexes ORDER BY name;
DROP TABLE args, "br{ace}", "odd ""table""; DROP TABLE docs; --", acl, docs;
DROP OWNED BY vectorlists_alice, vectorlists_bob, vectorlists_writer;
DROP ROLE vectorlists_alice, vectorlists_bob, vectorlists_writer;
