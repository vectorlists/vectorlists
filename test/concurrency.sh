#!/usr/bin/env bash
# Writers, searchers and upkeep at the same time, for SECONDS_TO_RUN seconds (default 20) with CLIENTS connections (default 8).
#
# While grants, revokes and vector changes go on, searchers check every answer two ways:
#   exact   in a REPEATABLE READ transaction, a search that keeps every member as a candidate must return exactly the
#           ten nearest members of the list as that transaction sees it: nothing lost, nothing extra
#   leaks   in the default READ COMMITTED mode, a search must return no row that is outside the list
# Afterwards no member may be missing from the index, after packing every list anew the packed lists must equal the lists, and
# every stored code must be the code of its row's vector.
#
# Uses the PG* environment variables for the connection and creates a database named vectorlists_concurrency.
set -euo pipefail
SECONDS_TO_RUN=${SECONDS_TO_RUN:-20}; CLIENTS=${CLIENTS:-8}
DB=vectorlists_concurrency
PGBENCH=${PGBENCH:-$(pg_config --bindir)/pgbench}
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB"
psql -X -q -v ON_ERROR_STOP=1 -d $DB <<'SQL'
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vector; CREATE EXTENSION vectorlists;
CREATE FUNCTION vec(seed bigint) RETURNS vector(64) LANGUAGE sql IMMUTABLE AS
$$ SELECT array_agg((hashint8(seed % 30 * 1000 + j) % 1000) / 1000.0 + (hashint8(seed * 100 + j) % 1000) / 2500.0 ORDER BY j)::vector(64) FROM generate_series(1, 64) j $$;
CREATE TABLE docs (id int PRIMARY KEY, topic int, emb vector(64));
INSERT INTO docs SELECT i, i % 25, vec(i) FROM generate_series(1, 20000) i;
CREATE INDEX ON docs (topic);
CREATE TABLE acl (who int NOT NULL, doc int NOT NULL REFERENCES docs, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 40) w, generate_series(1, 20000) i WHERE (i * 7 + w * 13) % 40 < 1 + w % 7;
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc', copy_upto => 1000);
SELECT vectorlists.create_index('docs_topic', 'docs', 'id', 'emb', 'docs', 'topic');
SELECT vectorlists.set_option('docs_acl', 'fold_after', '20'), vectorlists.set_option('docs_topic', 'fold_after', '20');
SELECT vectorlists.set_option('docs_acl', 'repack_share', '0.05'), vectorlists.set_option('docs_topic', 'repack_share', '0.1');
CREATE TABLE failures (at timestamptz DEFAULT now(), what text, who int, question int, got int[], want int[]);
SQL

cat > $dir/grant.sql <<'SQL'
\set who random(1, 40)
\set doc random(1, 20000)
INSERT INTO acl SELECT :who, d FROM generate_series(:doc, :doc + 7) d WHERE d <= 20000 ON CONFLICT DO NOTHING;
SQL
cat > $dir/revoke.sql <<'SQL'
\set who random(1, 40)
\set doc random(1, 20000)
DELETE FROM acl WHERE who = :who AND doc BETWEEN :doc AND :doc + 7;
SQL
cat > $dir/vector.sql <<'SQL'
\set doc random(1, 20000)
\set seed random(100000, 2000000000)
UPDATE docs SET emb = vec(:seed) WHERE id = :doc;
SQL
cat > $dir/move.sql <<'SQL'
\set doc random(1, 20000)
\set topic random(0, 24)
UPDATE docs SET topic = :topic WHERE id = :doc;
SQL
cat > $dir/exact.sql <<'SQL'
\set who random(1, 40)
\set q random(1, 20000)
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO failures (what, who, question, got, want)
SELECT 'acl, exact', :who, :q, g.ids, w.ids
  FROM (SELECT array_agg(id ORDER BY id) AS ids FROM vectorlists.docs_acl_search(:who, (SELECT emb FROM docs WHERE id = :q), 10, 1000000, 1000000, 0)) g,
       (SELECT array_agg(id ORDER BY id) AS ids FROM (SELECT d.id FROM docs d JOIN acl l ON l.doc = d.id WHERE l.who = :who
                                                       ORDER BY d.emb <=> (SELECT emb FROM docs WHERE id = :q), d.id LIMIT 10) t) w
 WHERE g.ids IS DISTINCT FROM w.ids;
INSERT INTO failures (what, who, question, got, want)
SELECT 'topic, exact', :who % 25, :q, g.ids, w.ids
  FROM (SELECT array_agg(id ORDER BY id) AS ids FROM vectorlists.docs_topic_search(ARRAY[:who % 25, (:who + 1) % 25], (SELECT emb FROM docs WHERE id = :q), 10, 1000000, 1000000, 0)) g,
       (SELECT array_agg(id ORDER BY id) AS ids FROM (SELECT d.id FROM docs d WHERE d.topic IN (:who % 25, (:who + 1) % 25)
                                                       ORDER BY d.emb <=> (SELECT emb FROM docs WHERE id = :q), d.id LIMIT 10) t) w
 WHERE g.ids IS DISTINCT FROM w.ids;
COMMIT;
SQL
cat > $dir/leak.sql <<'SQL'
\set who random(1, 40)
\set q random(1, 20000)
INSERT INTO failures (what, who, question, got)
SELECT 'acl, leak', :who, :q, array_agg(s.id)
  FROM vectorlists.docs_acl_search(:who, (SELECT emb FROM docs WHERE id = :q)) s
 WHERE NOT EXISTS (SELECT 1 FROM acl l WHERE l.who = :who AND l.doc = s.id)
HAVING count(*) > 0;
SQL
cat > $dir/upkeep.sql <<'SQL'
\set who random(1, 40)
SELECT vectorlists.maintain();
SELECT vectorlists.repack('docs_acl', :who);
SQL

# pgbench 15 and later counts failed transactions and goes on; pgbench 14 stops at the first one and exits with an error
count_failures="--max-tries=1 --failures-detailed"
[ "$($PGBENCH --version | grep -oE '[0-9]+' | head -1)" -ge 15 ] || count_failures=
$PGBENCH -n -c $CLIENTS -j 4 -T $SECONDS_TO_RUN $count_failures \
    -f $dir/grant.sql@20 -f $dir/revoke.sql@15 -f $dir/vector.sql@10 -f $dir/move.sql@10 -f $dir/exact.sql@25 -f $dir/leak.sql@15 -f $dir/upkeep.sql@5 $DB \
    > $dir/pgbench.out 2> $dir/pgbench.err || { cat $dir/pgbench.err; exit 1; }
[ -n "$count_failures" ] || echo 'number of failed transactions: 0 (none)' >> $dir/pgbench.out
awk '/^number of transactions actually processed/ {print "  transactions: " $NF}
     /^number of failed transactions/ {print "  failed transactions (deadlocks and other errors): " $(NF-1)}' $dir/pgbench.out
grep -v "^pgbench: \(client\|error\)" $dir/pgbench.err | head -5 || true

psql -X -q -At -v ON_ERROR_STOP=1 -d $DB <<'SQL' > $dir/verdict
SELECT 'wrong answers while running: ' || count(*) FROM failures;
SELECT 'members a search could miss or wrongly return, before upkeep: ' || vectorlists.check('docs_acl') + vectorlists.check('docs_topic');
SELECT 'changes waiting before upkeep: ' || (SELECT count(*) FROM vectorlists.docs_acl_changes) + (SELECT count(*) FROM vectorlists.docs_topic_changes);
SELECT count(*) AS a FROM vectorlists.maintain() \gset
SELECT 'changes waiting after maintain(): ' || (SELECT count(*) FROM vectorlists.docs_acl_changes) + (SELECT count(*) FROM vectorlists.docs_topic_changes);
SELECT 'members a search could miss or wrongly return, after maintain(): ' || vectorlists.check('docs_acl') + vectorlists.check('docs_topic');
SELECT count(vectorlists.repack('docs_acl', key)) AS a FROM vectorlists.docs_acl_keys \gset
SELECT count(vectorlists.repack('docs_topic', key)) AS b FROM vectorlists.docs_topic_keys \gset
CREATE VIEW held AS SELECT 'acl' AS i, k.key, unnest(vectorlists._unpack_int4(l.ids, 10)) AS id FROM vectorlists.docs_acl_lists l JOIN vectorlists.docs_acl_keys k ON k.list = l.key
          UNION ALL SELECT 'topic', k.key, unnest(vectorlists._unpack_int4(l.ids, 10)) FROM vectorlists.docs_topic_lists l JOIN vectorlists.docs_topic_keys k ON k.list = l.key;
CREATE VIEW members AS SELECT 'acl' AS i, who AS key, doc AS id FROM acl UNION ALL SELECT 'topic', topic, id FROM docs;
SELECT 'packed lists differ from the lists after packing them anew: ' || (SELECT count(*) FROM ((TABLE held EXCEPT ALL TABLE members) UNION ALL (TABLE members EXCEPT ALL TABLE held)) d);
SELECT 'members counted wrongly: ' || (SELECT count(*) FROM vectorlists.docs_acl_keys k WHERE k.packed <> (SELECT count(*) FROM acl WHERE who = k.key));
SELECT 'codes that do not belong to their vector: ' || (SELECT count(*) FROM vectorlists.docs_acl_codes c JOIN docs d USING (id) JOIN vectorlists.indexes i ON i.name = 'docs_acl'
                                                         CROSS JOIN LATERAL vectorlists._code('docs_acl', i.version, d.emb::real[]) n WHERE c.code IS NOT NULL AND c.code <> n.code);
SQL
sed 's/^/  /' $dir/verdict
if grep -qvE ': 0$|changes waiting before' $dir/verdict || ! grep -q "^number of failed transactions: 0 " $dir/pgbench.out; then
    psql -X -q -d $DB -c "SELECT what, who, question, got, want FROM failures ORDER BY at LIMIT 5"
    echo "FAILED"; exit 1
fi
psql -X -q -d postgres -c "DROP DATABASE $DB"
echo "passed"
