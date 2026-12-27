#!/usr/bin/env bash
# An index survives pg_dump and restore: same answers before and after, and it still follows changes.
# Uses the PG* environment variables for the connection; creates and drops two databases.
set -euo pipefail
A=vectorlists_dump_a; B=vectorlists_dump_b
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $A" -c "DROP DATABASE IF EXISTS $B" -c "CREATE DATABASE $A" -c "CREATE DATABASE $B"
psql -X -q -v ON_ERROR_STOP=1 -d $A <<'SQL'
SET client_min_messages = warning;
CREATE EXTENSION vector; CREATE EXTENSION vectorlists;
CREATE TABLE docs (id bigint PRIMARY KEY, topic text, emb halfvec(48));
INSERT INTO docs SELECT i, 'topic ' || i % 9,
       (SELECT array_agg((hashint4((i % 9) * 1000 + j) % 1000) / 1000.0 + (hashint4(i * 100 + j) % 1000) / 2500.0 ORDER BY j)::halfvec(48) FROM generate_series(1, 48) j)
  FROM generate_series(1, 2000) i;
CREATE INDEX ON docs (topic);
CREATE TABLE acl (who int NOT NULL, doc bigint NOT NULL REFERENCES docs, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 6) w, generate_series(1, 2000) i WHERE (i + w) % 4 = 0;
SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc', copy_upto => 5000);
SELECT vectorlists.create_index('docs_topic', 'docs', 'id', 'emb', 'docs', 'topic', metric => 'l2');
SELECT vectorlists.set_option('docs_acl', 'fold_after', '1000');
INSERT INTO acl VALUES (1, 1), (1, 2);          -- two members still waiting to be packed when the dump is taken
DELETE FROM acl WHERE who = 2 AND doc = 2;      -- and one packed entry out of date
SQL
ANSWERS="SELECT q, (SELECT array_agg(id) FROM vectorlists.docs_acl_search(1 + q % 6, (SELECT emb FROM docs WHERE id = q * 13))),
                (SELECT array_agg(id) FROM vectorlists.docs_topic_search('topic ' || q % 9, (SELECT emb FROM docs WHERE id = q * 13)))
           FROM generate_series(1, 100) q ORDER BY q"
psql -X -q -At -d $A -c "$ANSWERS" > $dir/before
psql -X -q -At -d $A -c "SELECT name, lists, members, folded, waiting, copy_upto, metric FROM vectorlists.info ORDER BY 1" > $dir/info_before
pg_dump -Fc -f $dir/dump $A
pg_restore -d $B --exit-on-error $dir/dump
psql -X -q -At -d $B -c "$ANSWERS" > $dir/after
psql -X -q -At -d $B -c "SELECT name, lists, members, folded, waiting, copy_upto, metric FROM vectorlists.info ORDER BY 1" > $dir/info_after
cmp $dir/before $dir/after && echo "  same answers to 200 questions after restore"
cmp $dir/info_before $dir/info_after && echo "  same index state after restore: $(tr '\n' ' ' < $dir/info_after)"
psql -X -q -At -v ON_ERROR_STOP=1 -d $B <<'SQL' > $dir/live
SELECT 'members a search could miss or wrongly return after restore: ' || vectorlists.check('docs_acl') + vectorlists.check('docs_topic');
INSERT INTO docs SELECT 5000, 'topic 3', emb FROM docs WHERE id = 13;
INSERT INTO acl VALUES (3, 5000);
SELECT 'a new grant is found after restore: ' || (5000 IN (SELECT id FROM vectorlists.docs_acl_search(3, (SELECT emb FROM docs WHERE id = 13), 3)));
SELECT 'a new row is found in its list after restore: ' || (5000 IN (SELECT id FROM vectorlists.docs_topic_search('topic 3', (SELECT emb FROM docs WHERE id = 13), 3)));
DELETE FROM acl WHERE who = 3 AND doc = 5000;
SELECT 'a revoke is obeyed after restore: ' || (5000 NOT IN (SELECT id FROM vectorlists.docs_acl_search(3, (SELECT emb FROM docs WHERE id = 13), 3)));
SELECT 'upkeep works after restore: ' || (count(*) = 2) FROM vectorlists.maintain();
SELECT 'rebuild() stores the new addresses: ' || (vectorlists.rebuild('docs_acl') IS NOT NULL AND vectorlists.moved('docs_acl') = 0);
SELECT 'members a search could miss or wrongly return at the end: ' || vectorlists.check('docs_acl') + vectorlists.check('docs_topic');
SQL
sed 's/^/  /' $dir/live
if grep -qvE ': (0|true)$' $dir/live; then echo FAILED; exit 1; fi
psql -X -q -d postgres -c "DROP DATABASE $A" -c "DROP DATABASE $B"
echo passed
