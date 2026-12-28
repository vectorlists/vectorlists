# vectorlists

[![tests](https://github.com/vectorlists/vectorlists/actions/workflows/test.yml/badge.svg)](https://github.com/vectorlists/vectorlists/actions/workflows/test.yml) [![paper](https://zenodo.org/badge/DOI/10.5281/zenodo.25686149.svg)](https://doi.org/10.5281/zenodo.25686149)

Nearest-neighbour search **inside a list of rows**, for PostgreSQL and [pgvector](https://github.com/pgvector/pgvector).

"The ten documents most like this one, among those Ana may read." The list can be a permission table such as
`acl(user_id, doc_id)`, or a column of the table itself, such as `reviews.movie_id`. pgvector's own indexes cover the whole
table and drop the rows outside the list afterwards, which is slow, or returns too few rows, when the list is a small or an
unusual part of the table. vectorlists instead keeps, for every list, a compact copy of its members, and searches only that.

- Answers are ranked by the true distance, and the search sees your transaction's own state: a revoked document is gone from
  the next answer, a new one is in it.
- Row-level security is honoured.
- It runs inside PostgreSQL 14 to 18. There is nothing else to operate.

**Status:** 0.1.0, a research prototype, mostly written by an AI assistant. It is tested, but no person with PostgreSQL experience has reviewed it yet, and it
has no production history.

**Measurements:** the programs and raw results behind the [paper (doi.org/10.5281/zenodo.25686149)](https://doi.org/10.5281/zenodo.25686149) are in [`vectorlists-benchmark`](https://github.com/vectorlists/vectorlists-benchmark).

## Try it

```sql
CREATE EXTENSION vector;
CREATE EXTENSION vectorlists;

CREATE TABLE docs (id bigint PRIMARY KEY, body text, embedding vector(384));
CREATE TABLE acl  (user_id int, doc_id bigint REFERENCES docs, PRIMARY KEY (user_id, doc_id));
CREATE INDEX ON acl (doc_id);
-- ... fill both tables ...

SELECT vectorlists.create_index('docs_acl', 'docs', 'id', 'embedding', 'acl', 'user_id', 'doc_id');

SELECT d.id, d.body, s.distance
  FROM vectorlists.docs_acl_search(42, $1, 10) s JOIN docs d USING (id)      -- user 42, question $1, ten answers
 ORDER BY s.distance;
```

With the lists in a column of the table itself:

```sql
SELECT vectorlists.create_index('by_movie', 'reviews', 'id', 'embedding', 'reviews', 'movie_id');
SELECT * FROM vectorlists.by_movie_search(603, $1, 10);
```

Several lists at once: `vectorlists.docs_acl_search(ARRAY[42, 7], $1, 10)`. A row that is in more than one comes back once.

Rows that are in **both** of two lists: `vectorlists.docs_acl_search_both(42, 7, $1, 10)`. Both keys belong to the same index. For
"horror **and** from the 1990s", keep genres and decades as labels in one table of pairs, and index that table.

## Install

You need a C compiler, the PostgreSQL server headers (`postgresql-server-dev-NN`) and pgvector 0.7 or later.

```sh
make
sudo make install
make installcheck        # optional; needs a running server you can create databases on
```

Set `PG_CONFIG=/path/to/pg_config` if you have several versions. One build serves every processor of its kind: on x86-64 the
inner loops are compiled twice and the AVX2 version is chosen when it can run. Managed services that do not allow your own
C extensions cannot run it.

## How a search works

1. The rows of the table are divided once into groups of similar vectors (up to 16,384).
2. For every list, its members are stored in order of group: each member's id, the address of its row, and its vector
   rotated at random and reduced to one bit per dimension with two correction numbers (the RaBitQ estimate). Vectors of fewer
   than 384 dimensions are first filled up with zeros, so that they get a longer code (`code_bits`).
3. A search takes the groups nearest the question until they hold `budget` members of the list, estimates the distance of
   those members from the bits, and keeps the `pool` best.
4. It fetches their rows in the order of the smallest distance each could still have, computes the true distance, and stops
   as soon as no remaining candidate can get into the answer.

None of these steps is new. What they add up to is a search whose cost depends on the list and not on the table around it.

## The functions

| Function | What it does |
|---|---|
| `create_index(name, row_table, id_column, vector_column, list_table, key_column, ref_column, metric, sync, copy_upto, code_bits)` | Packs every list. `metric` is `cosine` (default), `l2` or `ip`. |
| `{name}_search(key, query, k, budget, pool, margin)` | The `k` nearest members of one list, or of several when `key` is an array. |
| `{name}_search_both(key1, key2, query, k, budget, pool, margin)` | The `k` nearest rows that are in both lists. Not made when the lists are a column of the row table itself. The caller needs `SELECT` on the list table. |
| `maintain(name)` | Folds in waiting changes and packs lists anew that need it. Call it from a scheduler. |
| `rebuild(name)`, `repack(name, key)` | Pack everything, or one list, anew. Searches go on; `rebuild` makes writers wait. |
| `info` (a view), `check(name)`, `moved(name)` | State of each index; entries that differ from the tables (should be 0); share of rows that moved since. |
| `set_option(name, option, value)` | `fold_after`, `repack_share`, `auto_maintain`, `copy_upto`; see the comments in the SQL file. |
| `grant_search(name, role)`, `limit_lists(name, condition)` | Let a role search; confine roles to some lists. |
| `drop_index(name)` | Removes the index, also when its table is gone. Call it for every index before `DROP EXTENSION`. |

**Accuracy against speed.** Raise `budget` (default 16,000 members, or 640 per answer) and `pool` (default 300, or 20 per
answer) for more accuracy. Lists shorter than the budget are always read whole. For the exact answer, let the budget cover the list,
make the pool twice as long as the list, and set `margin => 0`; that compares every member and is slow.

**`copy_upto`** also keeps the vectors of lists up to that length in 8 bits per dimension, so that a search reads fewer rows of
the table. It is off by default. With all rows in memory it made short lists slower (2,300 members of 384 dimensions: 0.5 ms
instead of 0.3 ms). It may help when the rows are on disk, which we have not measured.

**Vectors over 2 kB** (more than about 500 dimensions of `vector`, 1,000 of `halfvec`): keep them in their rows. Postgres otherwise
moves them to its side storage, and every exact comparison needs extra look-ups. pgvector's documentation advises the same.
It works up to 8 kB:

```sql
ALTER TABLE docs ALTER COLUMN embedding SET STORAGE PLAIN;
VACUUM FULL docs;                                  -- moves the vectors of rows already there; locks the table meanwhile
SELECT vectorlists.rebuild('docs_acl');            -- only if the index exists already
```

`create_index` reminds you when a table's vectors are stored outside its rows.

**`code_bits`** is the length of a member's code. By default it is the number of dimensions from 384 on, and four or more bits
per dimension below that, up to 512. A short code says little about a vector, so many rows have to be compared exactly. On a
million vectors of 200 dimensions, finding 99% of the right rows took 1.5 ms with 256 bits, 0.9 with 512 and 0.9 with 1,024, and
the index took 1.3, 1.7 and 4.9 GB.

## Keeping it up to date

With `sync => true` (the default) triggers record every insert, delete and update, in the same transaction. Until they are
folded in, changes wait in a small table that every search reads, so answers are never out of date. Writers fold in a list's
changes after every 100, and pack a list anew once a fifth of it (or 20,000 members) has changed. Packing a list of over
50,000 members is left to `maintain()` unless it is long overdue. For example, with [pg_cron](https://github.com/citusdata/pg_cron):

```sql
SELECT cron.schedule('* * * * *', 'SELECT vectorlists.maintain()');
```

Call `rebuild` when the table has grown several times over since the last one, after `VACUUM FULL` or `CLUSTER`, after
restoring a dump, and when `moved(name)` is above 0.1 or so. Until then searches stay correct but get slower.

## Security

- A search returns only members of the list it was asked for. The application still decides **which** list it asks for:
  never let a user choose the key.
- With row-level security on your tables, every answer is looked up again under the user's own rights. If a policy hides most
  of a list, fewer than `k` rows can come back.
- A role with `grant_search` can read the packed tables, which hold the ids of every list and rough, one-bit versions of the
  vectors. If that is too much, confine it: `vectorlists.limit_lists('docs_acl', 'key = current_user')`.
- Make the index as the owner of the tables. If somebody else makes it, the owner of the tables can put another object in a
  table's place and so act with that person's rights; `create_index` warns. Do not rename an indexed table or column.
- Whoever builds, packs or maintains an index must see every row. If a policy binds the owner too (`FORCE ROW LEVEL SECURITY`),
  these functions refuse. Do not turn that on for tables that are indexed already: vector changes would then miss the lists the policy hides.
- The search function in C accepts only the index's own tables and only a distance function written in C, so nobody can pass it a
  function that looks at rows a policy hides.
- `sync => true` needs a unique (key, row) pair in the list table. Without one, two sessions that each remove one of two
  equal rows could leave a revoked member in place, so the extension refuses.

## Limits

- **Space.** Every membership is stored: about 70 bytes at 384 dimensions, 85 below that, 120 at 768, 360 at 2,048, and twice that in lists of more than a
  tenth of the table. If documents are shared widely this adds up to much more than one index over the table.
- **Two lists at once** (`search_both`) reads members of both until it has met `budget` rows that are in both. When two long lists share few rows,
  it reads much of both, and takes longer. Its speed has not been compared with other systems yet.
- **Lists must be stored somewhere.** A filter that exists only in the query, such as `price < 20`, has no packed list.
- **Building** holds a sample of 16 rows per group in memory: about 400 MB at 384 dimensions for the largest number of groups.
  Writers wait until it is done.
- Ids can be `int`, `bigint` or `uuid`; keys any built-in type; vectors `vector(n)` or `halfvec(n)`. Partitioned tables, their
  partitions and tables with inheritance are not supported: a write through the parent would not reach the index.
- **Logical replication:** on a subscriber, the triggers do not run for replicated changes. Do not index a table there that receives them.
- **Other isolation levels.** `create_index` and `rebuild` need `READ COMMITTED`, PostgreSQL's default. Avoid changing vectors in
  `REPEATABLE READ` or `SERIALIZABLE` transactions: if another session grants the row after such a transaction has begun, the
  transaction cannot see that, and the new member can be missed until its list is packed anew (`repack`). Revoked rows never come back this way.
- **What stays behind.** The table of codes keeps an entry for a row that is in no list any more, until the next `rebuild`. A list that
  has become empty keeps its (empty) entry for good.
- **Deadlocks.** A vector update locks the row's memberships, and a statement that folds in changes locks those members, until the
  transaction ends. Two transactions that change many vectors and grants in different order can therefore block each other. PostgreSQL
  then aborts one, and it can be repeated; nothing gets lost.
- **Memory.** Each session that searches keeps about 4.5 bytes per page of the table: 5 MB for a table of 9 GB.
- With no foreign key from the list to the row, a member added at the same moment as its row, in another transaction, can be
  missed until the next `repack`. With the foreign key that cannot happen.
- With inner product and vectors of very different lengths the estimates are weaker.

## Other projects to look at

- **One filter column with one value per row**, such as a tenant: [pg_pinecone](https://github.com/pinecone-io/pg_pinecone) keeps the same kind of code in one shared index and filters during the scan. Its index is smaller, since it stores one code per row.
- **Any filter at all**: pgvector's own indexes with an iterative scan, or [VectorChord](https://github.com/supervc-stack/VectorChord).
- This extension is for lists that overlap and live in a table of their own. None of these has been timed against it except pgvector.

## Tests

`make installcheck` runs the regression tests, and a few in which two sessions wait for each other step by step. `test/concurrency.sh` lets writers, searchers and upkeep run against each other
and compares answers with an exact search in the same transaction. `test/collisions.sh` does the same on a tiny table where every
session is in another's way, and looks for lost changes. `test/dump_restore.sh` checks that an index survives
`pg_dump`. All four run on every push for PostgreSQL 14 to 18.

## Licence

[PostgreSQL License](LICENSE). The estimate follows RaBitQ (Gao and Long, SIGMOD 2024), and the second group kept for long
lists follows SOAR (Sun et al., NeurIPS 2023). The code is our own.
