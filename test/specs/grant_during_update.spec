# A row's vector is being changed in a long transaction. Meanwhile another session grants the row to a list, and upkeep
# runs. Upkeep must not store the old vector's code for good: it leaves that change waiting.
setup
{
  CREATE TABLE docs (id int PRIMARY KEY, emb vector(8));
  INSERT INTO docs SELECT i, (SELECT array_agg((hashint4(i * 100 + j) % 1000) / 1000.0 ORDER BY j)::vector(8) FROM generate_series(1, 8) j) FROM generate_series(1, 50) i;
  CREATE TABLE acl (who int, doc int REFERENCES docs, PRIMARY KEY (who, doc));
  CREATE INDEX ON acl (doc);
  INSERT INTO acl SELECT 1, i FROM generate_series(1, 50) i WHERE i <> 5;
}
setup { SELECT vectorlists.create_index('t', 'docs', 'id', 'emb', 'acl', 'who', 'doc'); }
teardown { SELECT vectorlists.drop_index('t'); DROP TABLE acl, docs; }

session s1
step s1_begin  { BEGIN; }
step s1_update { UPDATE docs SET emb = '[-9,9,-9,9,-9,9,-9,9]' WHERE id = 5; }
step s1_commit { COMMIT; }

session s2
step s2_grant  { INSERT INTO acl VALUES (1, 5), (1, 5) ON CONFLICT DO NOTHING; }
step s2_keep   { SELECT count(*) FROM vectorlists.maintain('t'); }
step s2_wait   { SELECT waiting FROM vectorlists.info; }
step s2_look   { SELECT id, distance < 0.001 AS at_its_new_place FROM vectorlists.t_search(1, '[-9,9,-9,9,-9,9,-9,9]', 1, 16000, 1, 0); }

permutation s1_begin s1_update s2_grant s2_keep s2_wait s1_commit s2_look s2_keep s2_wait s2_look
