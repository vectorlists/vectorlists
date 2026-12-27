# A row without a vector gets its first one in a long transaction. Meanwhile another session grants the row, and a third
# does the upkeep: it must leave the grant waiting, and must not wait itself. Second, the same with a row that has a vector but
# was in no list yet, so that the index has no code for it.
setup
{
  CREATE TABLE docs (id int PRIMARY KEY, emb vector(8));
  INSERT INTO docs SELECT i, (SELECT array_agg((hashint4(i * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(8) FROM generate_series(1, 8) j) FROM generate_series(1, 50) i;
  INSERT INTO docs VALUES (60, NULL);
  CREATE TABLE acl (who int, doc int REFERENCES docs, PRIMARY KEY (who, doc));
  CREATE INDEX ON acl (doc);
  INSERT INTO acl SELECT 1, i FROM generate_series(1, 50) i;
}
setup { SELECT vectorlists.create_index('t', 'docs', 'id', 'emb', 'acl', 'who', 'doc'); INSERT INTO docs VALUES (61, '[1,2,3,4,5,6,7,8]'); }
teardown { SELECT vectorlists.drop_index('t'); DROP TABLE acl, docs; }

session s1
step s1_begin  { BEGIN; }
step s1_first  { UPDATE docs SET emb = '[-9,9,-9,9,-9,9,-9,9]' WHERE id = 60; }
step s1_new    { UPDATE docs SET emb = '[-9,9,-9,9,-9,9,-9,9]' WHERE id = 61; }
step s1_commit { COMMIT; }

session s2
step s2_grant  { INSERT INTO acl VALUES (1, 60), (1, 61); }

session s3
step s3_keep   { SELECT count(*) FROM vectorlists.maintain('t'); }
step s3_look   { SELECT (SELECT array_agg(id ORDER BY id) FROM vectorlists.t_search(1, '[-9,9,-9,9,-9,9,-9,9]', 2, 16000, 2, 0)) AS nearest_two, vectorlists.check('t') AS wrong, (SELECT waiting FROM vectorlists.info) AS waiting; }

permutation s1_begin s1_first s2_grant s3_keep s1_commit s3_look s3_keep s3_look
permutation s1_begin s1_new s2_grant s3_keep s1_commit s3_look s3_keep s3_look
