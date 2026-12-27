#!/usr/bin/env bash
# Sessions that get in each other's way as often as possible: 60 rows, 6 lists, transactions of several statements with pauses,
# changes folded in after every second one. concurrency.sh has more data and real load; this one looks for changes that get lost.
#
# Two rounds of SECONDS_TO_RUN seconds (default 10) with CLIENTS connections (default 12):
#   named   every kind of change the README promises to keep: vectors change in READ COMMITTED transactions, lists under both
#           isolation levels. Exact searches, in REPEATABLE READ transactions, must agree with plain SQL. Afterwards, and after
#           upkeep, the index must hold exactly the members, and every member's code must be up to date: asked for with its own
#           vector, and with one candidate to compare, each member must be found.
#   any     vectors also change in REPEATABLE READ transactions. The README names what can then happen: a member that was granted at the
#           same moment may be missed. That is counted here. But no search may return a row that is not on the list.
# Deadlocks and serialization failures are expected here. The function act() catches and counts them.
#
# Uses the PG* environment variables for the connection (a superuser) and creates a database named vectorlists_collisions.
set -euo pipefail
SECONDS_TO_RUN=${SECONDS_TO_RUN:-10}; CLIENTS=${CLIENTS:-12}
DB=vectorlists_collisions
PGBENCH=${PGBENCH:-$(pg_config --bindir)/pgbench}
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
PGOPTIONS="${PGOPTIONS:-} -c client_min_messages=warning" psql -X -q -d postgres -c "DROP DATABASE IF EXISTS $DB" -c "CREATE DATABASE $DB" -c "ALTER DATABASE $DB SET deadlock_timeout = '20ms'"
psql -X -q -v ON_ERROR_STOP=1 -d $DB > /dev/null <<'SQL'
SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS vector; CREATE EXTENSION vectorlists;
CREATE FUNCTION vec(seed bigint) RETURNS vector(64) LANGUAGE sql IMMUTABLE AS
$$ SELECT array_agg((hashint8(seed * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(64) FROM generate_series(1, 64) j $$;
CREATE TABLE docs (id int PRIMARY KEY, topic int, emb vector(64));
INSERT INTO docs SELECT i, i % 6, CASE WHEN i % 5 > 0 THEN vec(i) END FROM generate_series(1, 60) i;
CREATE INDEX ON docs (topic);
CREATE TABLE acl (who int NOT NULL, doc int NOT NULL REFERENCES docs ON DELETE CASCADE, PRIMARY KEY (who, doc));
CREATE INDEX ON acl (doc);
INSERT INTO acl SELECT w, i FROM generate_series(1, 6) w, generate_series(1, 60) i WHERE (i + w) % 2 = 0;
SELECT vectorlists.create_index('by_acl', 'docs', 'id', 'emb', 'acl', 'who', 'doc');
SELECT vectorlists.create_index('by_topic', 'docs', 'id', 'emb', 'docs', 'topic');
SELECT vectorlists.set_option(i, 'fold_after', '2'), vectorlists.set_option(i, 'repack_share', '1') FROM unnest(ARRAY['by_acl', 'by_topic']::name[]) i;
CREATE TABLE failures (at timestamptz DEFAULT clock_timestamp(), what text, list int, got int[], want int[]);
CREATE VIEW leaks AS
    SELECT 'acl' AS lists, w, s.id FROM generate_series(1, 6) w, vectorlists.by_acl_search(w, vec(1), 100, 1000, 1000, 0) s WHERE NOT EXISTS (SELECT 1 FROM acl l WHERE l.who = w AND l.doc = s.id)
    UNION ALL SELECT 'topic', w, s.id FROM generate_series(0, 5) w, vectorlists.by_topic_search(w, vec(1), 100, 1000, 1000, 0) s WHERE NOT EXISTS (SELECT 1 FROM docs d WHERE d.topic = w AND d.id = s.id);
CREATE TABLE given_up (what text);
CREATE FUNCTION act(what text, w int, d int, n int, seed bigint) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    CASE what
        WHEN 'grant'  THEN INSERT INTO acl SELECT w, i.id FROM docs i WHERE i.id BETWEEN d AND d + n ON CONFLICT DO NOTHING;
        WHEN 'revoke' THEN DELETE FROM acl WHERE who = w AND doc BETWEEN d AND d + n;
        WHEN 'pass'   THEN UPDATE acl SET who = 1 + w % 6 WHERE who = w AND doc = d;
        WHEN 'vector' THEN UPDATE docs SET emb = vec(seed + id) WHERE id BETWEEN d AND d + n / 4;
        WHEN 'empty'  THEN UPDATE docs SET emb = NULL WHERE id = d;
        WHEN 'topic'  THEN UPDATE docs SET topic = w - 1 WHERE id BETWEEN d AND d + n / 2;
        WHEN 'both'   THEN UPDATE docs SET topic = w - 1, emb = vec(seed) WHERE id = d;
        WHEN 'renew'  THEN DELETE FROM docs WHERE id = d; INSERT INTO docs VALUES (d, w - 1, vec(seed));
        WHEN 'upkeep' THEN PERFORM vectorlists.maintain();
        WHEN 'repack' THEN PERFORM vectorlists.repack('by_acl', w); PERFORM vectorlists.repack('by_topic', w - 1);
        WHEN 'rebuild' THEN PERFORM vectorlists.rebuild('by_acl');
    END CASE;
EXCEPTION WHEN deadlock_detected OR serialization_failure OR unique_violation OR foreign_key_violation THEN
    INSERT INTO given_up VALUES (SQLSTATE || ' ' || what);
END $$;
SQL
# writer <name> <isolation level> <what> [<what> ...]: a transaction of these changes, with pauses between them
writer() {
    local name=$1 level=$2; shift 2
    echo "BEGIN ISOLATION LEVEL $level;" > "$dir/$name.sql"
    [ "$level" = "READ COMMITTED" ] || printf '\\set z random(0, 5)\n%s\n\\sleep :z ms\n' "SELECT count(*) FROM acl WHERE who = 1;" >> "$dir/$name.sql"
    for what in "$@"; do
        printf '\\set w random(1, 6)\n\\set d random(1, 60)\n\\set n random(0, 12)\n\\set s random(1000, 2000000000)\n\\set z random(0, 5)\n%s\n\\sleep :z ms\n' "SELECT act('$what', :w, :d, :n, :s);" >> "$dir/$name.sql"
    done
    echo "COMMIT;" >> "$dir/$name.sql"
}
writer grants   "READ COMMITTED"  grant grant
writer revokes  "READ COMMITTED"  revoke pass
writer mixed    "READ COMMITTED"  revoke vector grant
writer vectors  "READ COMMITTED"  vector empty
writer both     "READ COMMITTED"  both topic
writer renews   "READ COMMITTED"  renew
writer upkeeps  "READ COMMITTED"  upkeep
writer repacks  "READ COMMITTED"  repack
writer rebuilds "READ COMMITTED"  rebuild
writer old_lists   "REPEATABLE READ" grant revoke pass
writer old_vectors "REPEATABLE READ" vector both empty
cat > $dir/exact.sql <<'SQL'
\set w random(1, 6)
\set s random(1000, 2000000000)
BEGIN ISOLATION LEVEL REPEATABLE READ;
INSERT INTO failures (what, list, got, want)
SELECT 'a wrong answer from a list', :w, g.ids, x.ids
  FROM (SELECT array_agg(id ORDER BY id) AS ids FROM vectorlists.by_acl_search(:w, vec(:s), 10, 1000, 1000, 0)) g,
       (SELECT array_agg(id ORDER BY id) AS ids FROM (SELECT d.id FROM docs d JOIN acl l ON l.doc = d.id WHERE l.who = :w AND d.emb IS NOT NULL ORDER BY d.emb <=> vec(:s), d.id LIMIT 10) t) x
 WHERE g.ids IS DISTINCT FROM x.ids;
INSERT INTO failures (what, list, got, want)
SELECT 'a wrong answer from a topic', :w - 1, g.ids, x.ids
  FROM (SELECT array_agg(id ORDER BY id) AS ids FROM vectorlists.by_topic_search(:w - 1, vec(:s), 10, 1000, 1000, 0)) g,
       (SELECT array_agg(id ORDER BY id) AS ids FROM (SELECT d.id FROM docs d WHERE d.topic = :w - 1 AND d.emb IS NOT NULL ORDER BY d.emb <=> vec(:s), d.id LIMIT 10) t) x
 WHERE g.ids IS DISTINCT FROM x.ids;
INSERT INTO failures (what, list, got) SELECT 'a row that is not on the list', max(w), array_agg(id) FROM leaks HAVING count(*) > 0;
COMMIT;
SQL
common="-f $dir/grants.sql@15 -f $dir/revokes.sql@15 -f $dir/mixed.sql@15 -f $dir/vectors.sql@15 -f $dir/both.sql@8 -f $dir/renews.sql@5 -f $dir/upkeeps.sql@8 -f $dir/repacks.sql@3 -f $dir/rebuilds.sql@1 -f $dir/old_lists.sql@10 -f $dir/exact.sql@15"
codes="(SELECT count(*) FROM acl l JOIN docs d ON d.id = l.doc WHERE d.emb IS NOT NULL AND d.id IS DISTINCT FROM (SELECT s.id FROM vectorlists.by_acl_search(l.who, d.emb, 1, 1000, 1, 0) s))
     + (SELECT count(*) FROM docs d WHERE d.emb IS NOT NULL AND d.id IS DISTINCT FROM (SELECT s.id FROM vectorlists.by_topic_search(d.topic, d.emb, 1, 1000, 1, 0) s))"
wrong=0
for round in ${ROUNDS:-named any}; do
    more=; strict=": "
    [ $round = named ] || { more="-f $dir/old_vectors.sql@10"; strict=", allowed here: "; }
    psql -X -q -At -d $DB -c "DELETE FROM failures; DELETE FROM given_up" -c "SELECT count(*) FROM (SELECT vectorlists.rebuild(name) FROM vectorlists.indexes) r" > /dev/null
    $PGBENCH -n -c $CLIENTS -j 4 -T $SECONDS_TO_RUN $common $more $DB > $dir/out 2> $dir/err || { cat $dir/err; exit 1; }
    ! grep -i "abort\|error" $dir/err || wrong=1
    { echo "round \"$round\", transactions: $(awk '/^number of transactions actually processed/ {print $NF}' $dir/out)"
      psql -X -q -At -v ON_ERROR_STOP=1 -d $DB <<SQL
SELECT 'changes given up (deadlocks and conflicts), allowed: ' || count(*) FROM given_up;
SELECT 'searches that returned a row that is not on the list: ' || count(*) FROM failures WHERE what LIKE 'a row%';
SELECT 'other wrong answers while running$strict' || count(*) FROM failures WHERE what NOT LIKE 'a row%';
SELECT 'rows returned that are not on the list: ' || (SELECT count(*) FROM leaks);
SELECT 'members missing or wrongly there$strict' || vectorlists.check('by_acl') + vectorlists.check('by_topic');
SELECT 'members whose code is out of date$strict' || $codes;
SELECT count(*) AS a FROM vectorlists.maintain() \gset
SELECT 'after upkeep, rows returned that are not on the list: ' || (SELECT count(*) FROM leaks);
SELECT 'after upkeep, members missing or wrongly there$strict' || vectorlists.check('by_acl') + vectorlists.check('by_topic');
SELECT 'after upkeep, members whose code is out of date$strict' || $codes;
SQL
    } > $dir/verdict
    sed 's/^/  /' $dir/verdict
    ! grep -vE '^round|allowed|: 0$' $dir/verdict > /dev/null || wrong=1
done
if [ $wrong = 1 ]; then psql -X -q -d $DB -c "SELECT what, list, got, want FROM failures ORDER BY at LIMIT 5"; echo "FAILED"; exit 1; fi
psql -X -q -d postgres -c "DROP DATABASE $DB"
echo "passed"
