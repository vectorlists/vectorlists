# Like revoke_during_update, but so many members are revoked that the same transaction folds them into the list, and no
# change row is left for the vector's update to meet. Second, the same with an update that began on an older snapshot.
setup
{
  CREATE TABLE docs (id int PRIMARY KEY, emb vector(8));
  INSERT INTO docs SELECT i, (SELECT array_agg((hashint4(i * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(8) FROM generate_series(1, 8) j) FROM generate_series(1, 400) i;
  CREATE TABLE acl (who int, doc int REFERENCES docs, PRIMARY KEY (who, doc));
  CREATE INDEX ON acl (doc);
  INSERT INTO acl SELECT w, i FROM generate_series(1, 2) w, generate_series(1, 400) i;
}
setup { SELECT vectorlists.create_index('t', 'docs', 'id', 'emb', 'acl', 'who', 'doc'); }
teardown { SELECT vectorlists.drop_index('t'); DROP TABLE acl, docs; }

session s1
step s1_begin  { BEGIN; }
step s1_revoke { DELETE FROM acl WHERE who = 1 AND doc <= 150; }
step s1_folded { SELECT count(*) AS left_to_fold FROM vectorlists.t_changes; }
step s1_commit { COMMIT; }

session s2
step s2_begin  { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) FROM acl; }
step s2_update { UPDATE docs SET emb = '[1,1,1,1,1,1,1,1]' WHERE id = 5; }
step s2_end    { COMMIT; }
step s2_look   { SELECT 5 IN (SELECT id FROM vectorlists.t_search(1, '[1,1,1,1,1,1,1,1]', 5)) AS list_1_still_returns_it, 5 IN (SELECT id FROM vectorlists.t_search(2, '[1,1,1,1,1,1,1,1]', 5)) AS list_2_returns_it, vectorlists.check('t') AS wrong; }

permutation s1_begin s1_revoke s1_folded s2_update s1_commit s2_look
permutation s2_begin s1_revoke s1_folded s2_update s2_end s2_look
