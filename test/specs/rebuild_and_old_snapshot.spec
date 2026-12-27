# A REPEATABLE READ transaction takes its snapshot, the index is rebuilt, and then the transaction revokes a member and
# grants another. Its triggers still see the lists' numbers from before: these must mean the same lists as after, also for a
# list that was empty when the index was rebuilt.
setup
{
  CREATE TABLE docs (id int PRIMARY KEY, emb vector(8));
  INSERT INTO docs SELECT i, (SELECT array_agg((hashint4(i * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(8) FROM generate_series(1, 8) j) FROM generate_series(1, 50) i;
  CREATE TABLE acl (who int, doc int REFERENCES docs, PRIMARY KEY (who, doc));
  CREATE INDEX ON acl (doc);
  INSERT INTO acl SELECT w, i FROM generate_series(1, 3) w, generate_series(1, 40) i;
}
setup { SELECT vectorlists.create_index('t', 'docs', 'id', 'emb', 'acl', 'who', 'doc'); }
teardown { SELECT vectorlists.drop_index('t'); DROP TABLE acl, docs; }

session s1
step s1_begin  { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM docs; }
step s1_change { DELETE FROM acl WHERE who = 2 AND doc = 5; INSERT INTO acl VALUES (2, 45); }
step s1_commit { COMMIT; }

step s1_empty  { INSERT INTO acl VALUES (3, 45); }

session s2
step s2_empty  { DELETE FROM acl WHERE who = 3; }
step s2_build  { SELECT vectorlists.rebuild('t'); }
step s2_look   { SELECT vectorlists.check('t') AS wrong, 5 IN (SELECT id FROM vectorlists.t_search(2, (SELECT emb FROM docs WHERE id = 5), 5)) AS returns_the_revoked, 45 IN (SELECT id FROM vectorlists.t_search(2, (SELECT emb FROM docs WHERE id = 45), 5)) AS returns_the_granted; }

step s2_look3  { SELECT vectorlists.check('t') AS wrong, (SELECT array_agg(id) FROM vectorlists.t_search(3, (SELECT emb FROM docs WHERE id = 45), 5)) AS list_3; }

permutation s1_begin s2_build s1_change s1_commit s2_look
permutation s2_empty s1_begin s2_build s1_empty s1_commit s2_look3
