-- vectorlists 0.1.0
\echo Use "CREATE EXTENSION vectorlists" to load this file. \quit

-- ---------------------------------------------------------------------------------------------
-- The C part (src/vectorlists.c). Names that start with _ are not for users.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION cpu() RETURNS text
AS 'MODULE_PATHNAME', 'vectorlists_cpu' LANGUAGE C STABLE PARALLEL SAFE;

CREATE FUNCTION _force_cpu(level int) RETURNS boolean
AS 'MODULE_PATHNAME', 'vectorlists_force_cpu' LANGUAGE C STRICT;

-- _train(vector ORDER BY anything, groups, metric): the centres of the groups, from a sample of the table
CREATE FUNCTION _train_step(internal, real[], int, int) RETURNS internal
AS 'MODULE_PATHNAME', 'vectorlists_train_step' LANGUAGE C;
CREATE FUNCTION _train_final(internal) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_train_final' LANGUAGE C;
CREATE AGGREGATE _train(real[], int, int) (SFUNC = _train_step, STYPE = internal, FINALFUNC = _train_final);

-- _move(centres, _sums(centres, vector)): every centre moved to the mean of the rows nearest to it
CREATE FUNCTION _sums_step(internal, bytea, real[]) RETURNS internal
AS 'MODULE_PATHNAME', 'vectorlists_sums_step' LANGUAGE C IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION _sums_add(internal, internal) RETURNS internal
AS 'MODULE_PATHNAME', 'vectorlists_sums_add' LANGUAGE C IMMUTABLE PARALLEL SAFE;
CREATE FUNCTION _sums_out(internal) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_sums_out' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION _sums_in(bytea, internal) RETURNS internal
AS 'MODULE_PATHNAME', 'vectorlists_sums_in' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE AGGREGATE _sums(bytea, real[]) (SFUNC = _sums_step, STYPE = internal, FINALFUNC = _sums_out, COMBINEFUNC = _sums_add,
                                       SERIALFUNC = _sums_out, DESERIALFUNC = _sums_in, PARALLEL = SAFE);
CREATE FUNCTION _move(centres bytea, sums bytea) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_move' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION _group_codes(centres bytea) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_group_codes' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- _code: a row's group, its second group, and its code;  _encode8: its vector in 8 bits per dimension
CREATE FUNCTION _code(index_name name, version bigint, vec real[], OUT grp int, OUT grp2 int, OUT code bytea)
AS 'MODULE_PATHNAME', 'vectorlists_code' LANGUAGE C STABLE STRICT PARALLEL SAFE;
CREATE FUNCTION _encode8(vec real[], metric int) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_encode8' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- _pack(code ORDER BY place): codes in blocks of 32
CREATE FUNCTION _pack_step(internal, bytea) RETURNS internal
AS 'MODULE_PATHNAME', 'vectorlists_pack_step' LANGUAGE C;
CREATE FUNCTION _pack_final(internal) RETURNS bytea
AS 'MODULE_PATHNAME', 'vectorlists_pack_final' LANGUAGE C;
CREATE AGGREGATE _pack(bytea) (SFUNC = _pack_step, STYPE = internal, FINALFUNC = _pack_final);

-- _unpack_*(entries, bytes per entry): the ids at the start of each entry
CREATE FUNCTION _unpack_int4(ids bytea, entry int) RETURNS int4[]
AS 'MODULE_PATHNAME', 'vectorlists_unpack4' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION _unpack_int8(ids bytea, entry int) RETURNS int8[]
AS 'MODULE_PATHNAME', 'vectorlists_unpack8' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION _unpack_uuid(ids bytea, entry int) RETURNS uuid[]
AS 'MODULE_PATHNAME', 'vectorlists_unpack16' LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- _search_*: one search of one list. Six declarations of one C function: three id types, two vector types.
DO $$
DECLARE i text; v text;
BEGIN
    FOREACH i IN ARRAY ARRAY['int4', 'int8', 'uuid'] LOOP
        FOREACH v IN ARRAY ARRAY['vector', 'halfvec'] LOOP
            EXECUTE format($f$
CREATE FUNCTION vectorlists._search_%1$s(
    index_name name, version bigint, list int,
    dir bytea, addrs bytea, added_ids bytea, added_codes bytea, removed bytea, copied boolean,
    question real[], query %2$s, k int, budget int, pool int, margin float8, per int,
    lists regclass, lists_index regclass, copy regclass, copy_index regclass, changes regclass, changes_index regclass,
    row_table regclass, id_index regclass, id_column name, vector_column name, distance regprocedure, again boolean,
    OUT ids %1$s[], OUT distances float8[])
AS 'MODULE_PATHNAME', 'vectorlists_search' LANGUAGE C STABLE STRICT$f$, i, v);
            EXECUTE format($f$
CREATE FUNCTION vectorlists._search_both_%1$s(
    index_name name, version bigint, list int,
    dir bytea, addrs bytea, added_ids bytea, added_codes bytea, removed bytea, copied boolean,
    question real[], query %2$s, k int, budget int, pool int, margin float8, per int,
    lists regclass, lists_index regclass, copy regclass, copy_index regclass, changes regclass, changes_index regclass,
    row_table regclass, id_index regclass, id_column name, vector_column name, distance regprocedure,
    list2 int, dir2 bytea, addrs2 bytea, copied2 boolean, changed %1$s[],
    OUT ids %1$s[], OUT distances float8[])
AS 'MODULE_PATHNAME', 'vectorlists_search' LANGUAGE C STABLE STRICT$f$, i, v);
        END LOOP;
    END LOOP;
END $$;

-- ---------------------------------------------------------------------------------------------
-- The catalog: one row per index
-- ---------------------------------------------------------------------------------------------

CREATE SEQUENCE version_seq;                  -- a number is never used twice, so what a session remembers never goes stale
SELECT pg_catalog.pg_extension_config_dump('version_seq', '');

CREATE TABLE indexes (
    name          name PRIMARY KEY,
    version       bigint NOT NULL DEFAULT nextval('vectorlists.version_seq'),
    row_table     regclass NOT NULL,          -- the table that holds the vectors
    id_column     name NOT NULL,
    vector_column name NOT NULL,
    list_table    regclass NOT NULL,          -- the table that says which rows each key holds; may be row_table itself
    key_column    name NOT NULL,
    ref_column    name NOT NULL,              -- the column of list_table that holds a row's id
    metric        text NOT NULL CHECK (metric IN ('cosine', 'l2', 'ip')),
    dims          int NOT NULL,
    code_bits     int NOT NULL,               -- length of a member's code: dims, or a power of two above it
    per_chunk     int NOT NULL,               -- members per chunk: a multiple of 32
    groups        int NOT NULL,               -- groups the table's rows are divided into
    twice_from    int NOT NULL,               -- lists with at least this many members store each member under two groups
    copy_upto     int NOT NULL DEFAULT 0,     -- lists with at most this many members also keep their vectors in 8 bits
    fold_after    int NOT NULL DEFAULT 100,   -- pack a list's changes once more than this many are waiting
    repack_share  real NOT NULL DEFAULT 0.2,  -- pack a list anew once its changes since then exceed this share of it
    auto_maintain boolean NOT NULL DEFAULT true,
    synced        boolean NOT NULL,           -- triggers keep the index up to date; if not, every search checks its answers
    created       timestamptz NOT NULL DEFAULT now(),
    centres       bytea,                      -- the groups, for assigning rows to them
    group_codes   bytea                       -- the part of them that a search needs
);
ALTER TABLE indexes ALTER centres SET STORAGE EXTERNAL, ALTER group_codes SET STORAGE EXTERNAL;
SELECT pg_catalog.pg_extension_config_dump('indexes', '');

/*
 * The tables of one index:
 *   {name}_keys     one row per key: the list's number, and all of it that a search reads first
 *                     version  the version of the index's groups that dir refers to
                     packed   members packed (each counted once)
 *                     dir      per group, its number and the list's members in it, in the order they are stored
 *                     addrs    the address of each of the list's chunks
 *                     added    members packed since, with added_ids and added_codes: scanned whole by every search
 *                     removed  ids that left the list since it was packed
 *                     again    some members were packed twice since: they came back, or their vector changed. Only the newest copy counts
 *                     copied   the list is in {name}_copy too
 *   {name}_lists    the chunks: members in order of group, id and row address and code of each. Where 32 codes do not fit one
 *                   page, rows with negative numbers hold the rest of them
 *   {name}_copy     short lists' vectors in 8 bits per dimension (option copy_upto)
 *   {name}_changes  what changed and is not packed yet: '+' a new member, '~' one that may be packed already, with another vector,
 *                   '-' a member that left
 *   {name}_codes    each row's groups and code, so that packing a list again does not have to work them out. A code is
 *                   emptied when the row's vector changes; stamp counts how often, so that a code worked out from the old
 *                   vector at the same moment is not stored
 */

-- ---------------------------------------------------------------------------------------------
-- Names and SQL fragments of one index, for the templates below
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION _qualified(rel regclass) RETURNS text LANGUAGE sql STABLE AS
$$ SELECT format('%I.%I', n.nspname, c.relname) FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = rel $$;

CREATE FUNCTION _facts(index_name name) RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    x vectorlists.indexes;
    idt oid; idw int; idn int2; keyt text; vtype text; vschema text; id_index regclass;
    same boolean; kind text; rows_ text; list_ text; dist text; entry8 int;
BEGIN
    SELECT i.name, i.version, i.row_table, i.id_column, i.vector_column, i.list_table, i.key_column, i.ref_column, i.metric, i.dims, i.code_bits, i.per_chunk, i.synced, i.copy_upto, i.twice_from
      INTO x.name, x.version, x.row_table, x.id_column, x.vector_column, x.list_table, x.key_column, x.ref_column, x.metric, x.dims, x.code_bits, x.per_chunk, x.synced, x.copy_upto, x.twice_from
      FROM vectorlists.indexes i WHERE i.name = index_name;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'vectorlists: there is no index named %', index_name;
    END IF;
    SELECT a.atttypid, a.attnum INTO idt, idn FROM pg_attribute a WHERE a.attrelid = x.row_table AND a.attname = x.id_column AND NOT a.attisdropped;
    SELECT format_type(a.atttypid, a.atttypmod) INTO keyt FROM pg_attribute a
     WHERE a.attrelid = x.list_table AND a.attname = x.key_column AND NOT a.attisdropped;
    SELECT t.typname, quote_ident(n.nspname) INTO vtype, vschema
      FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid JOIN pg_namespace n ON n.oid = t.typnamespace
     WHERE a.attrelid = x.row_table AND a.attname = x.vector_column AND NOT a.attisdropped;
    SELECT i.indexrelid INTO id_index FROM pg_index i
     WHERE i.indrelid = x.row_table AND i.indisunique AND i.indisvalid AND i.indpred IS NULL AND i.indnkeyatts = 1 AND i.indkey[0] = idn
     ORDER BY i.indisprimary DESC, i.indexrelid LIMIT 1;
    IF idt IS NULL OR keyt IS NULL OR vtype IS NULL OR id_index IS NULL THEN
        RAISE EXCEPTION 'vectorlists: a column of index %, or the unique index on its id column, no longer exists', index_name;
    END IF;
    kind := CASE idt WHEN 'int4'::regtype THEN 'int4' WHEN 'int8'::regtype THEN 'int8' ELSE 'uuid' END;
    idw := CASE kind WHEN 'int4' THEN 4 WHEN 'int8' THEN 8 ELSE 16 END;
    dist := CASE x.metric WHEN 'cosine' THEN 'cosine_distance' WHEN 'l2' THEN 'l2_distance' ELSE vtype || '_negative_inner_product' END;
    same := x.row_table = x.list_table;
    rows_ := vectorlists._qualified(x.row_table);
    list_ := vectorlists._qualified(x.list_table);
    entry8 := (12 + x.dims + 3) / 4 * 4 + idw;
    -- The templates below put these names into SQL, quoted. Two things would still take them apart: a {word}, and the end of a function's body.
    IF concat_ws(' ', rows_, list_, vectorlists._qualified(id_index), vschema, x.id_column, x.vector_column, x.key_column, x.ref_column) ~ '[{}]|\$fn\$' THEN
        RAISE EXCEPTION 'vectorlists: names of tables, indexes and columns with {, } or $fn$ are not supported';
    END IF;
    RETURN jsonb_build_object(
        'name', x.name::text, 'version', x.version::text,
        'rows', rows_, 'list', list_, 'rows_oid', quote_literal(rows_) || '::regclass', 'list_oid', quote_literal(list_) || '::regclass', 'id_index_oid', quote_literal(vectorlists._qualified(id_index)) || '::regclass',
        'id', quote_ident(x.id_column), 'vec', quote_ident(x.vector_column),
        'id_name', quote_literal(x.id_column), 'vec_name', quote_literal(x.vector_column),
        'key', quote_ident(x.key_column), 'ref', quote_ident(x.ref_column),
        'id_type', kind, 'key_type', keyt, 'vec_type', vschema || '.' || quote_ident(vtype), 'vschema', vschema,
        'metric_code', CASE x.metric WHEN 'l2' THEN '0' WHEN 'cosine' THEN '1' ELSE '2' END,
        'train_code', CASE x.metric WHEN 'l2' THEN 0 WHEN 'cosine' THEN 1 ELSE 2 END + CASE WHEN x.code_bits = x.dims THEN 0 ELSE 256 * x.code_bits END,
        'distance_oid', quote_literal(format('%s.%I(%s.%I,%s.%I)', vschema, dist, vschema, vtype, vschema, vtype)) || '::regprocedure', 'distance_fn', format('%s.%I', vschema, dist),
        'send', CASE kind WHEN 'uuid' THEN 'uuid_send' ELSE kind || 'send' END, 'unpack', 'vectorlists._unpack_' || kind,
        'entry', (idw + 6)::text, 'id_bytes', idw::text, 'per', x.per_chunk::text, 'per8', greatest(1, 7900 / entry8)::text,
        -- codes of over about 1,860 bits: 32 of them are longer than a page. How much fits beside the ids, and how many more rows it takes
        'room', (8100 - 32 * (idw + 6))::text, 'extra', greatest(0, ceil((32 * (idw + 6 + (x.code_bits + 7) / 8 + 10) - 8100) / 8100.0))::text,
        'same', same::text, 'copy_upto', x.copy_upto::text, 'twice_from', x.twice_from::text,
        'keys', 'vectorlists.' || quote_ident(x.name || '_keys'),
        'lists', 'vectorlists.' || quote_ident(x.name || '_lists'),
        'copy', 'vectorlists.' || quote_ident(x.name || '_copy'),
        'changes', 'vectorlists.' || quote_ident(x.name || '_changes'),
        'codes', 'vectorlists.' || quote_ident(x.name || '_codes'),
        -- may this user's search answer from the packed lists alone? Not when a row-level-security policy hides rows from them
        'direct', CASE WHEN x.synced THEN format('NOT (row_security_active(%L::regclass) OR row_security_active(%L::regclass))', rows_, list_) ELSE 'false' END,
        -- "row d is a member of key $1", asked of the list itself
        'member', CASE WHEN same THEN format('d.%I = $1', x.key_column)
                       ELSE format('EXISTS (SELECT 1 FROM %s m WHERE m.%I = $1 AND m.%I = d.%I)', list_, x.key_column, x.ref_column, x.id_column) END,
        -- every member of every key: FROM {source} WHERE {source_ok}
        'source', CASE WHEN same THEN rows_ || ' d' ELSE format('%s l JOIN %s d ON d.%I = l.%I', list_, rows_, x.id_column, x.ref_column) END,
        'source_key', CASE WHEN same THEN format('d.%I', x.key_column) ELSE format('l.%I', x.key_column) END,
        'source_id', format('d.%I', x.id_column));
END $$;

-- Replace every {word} of a template by the fact of that name.
CREATE FUNCTION _fill(template text, facts jsonb) RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE k text; v text;
BEGIN
    FOR k, v IN SELECT * FROM jsonb_each_text(facts) LOOP
        template := replace(template, '{' || k || '}', v);
    END LOOP;
    RETURN template;
END $$;

-- ---------------------------------------------------------------------------------------------
-- The search functions made for each index
-- ---------------------------------------------------------------------------------------------

/*
 * {name}_search(key, query, k): the k members of the key's list nearest the query. A plain SQL function, so PostgreSQL
 * puts its body into the query that calls it.
 *   budget  scan at least this many members, nearest groups first (default 16,000, or 640 k if that is more)
 *   pool    keep this many estimates for the exact ranking (default 300, or 20 k if that is more)
 *   margin  how many standard deviations an estimate may be wrong before a candidate is given up (0: rank the whole pool)
 * First branch: the answer as C returns it. Second branch: when a row-level-security policy applies to this user, or no
 * triggers keep the index up to date, more candidates are taken and each is looked up in the tables under the user's rights.
 */
CREATE FUNCTION _create_functions(index_name name) RETURNS void LANGUAGE plpgsql SET client_min_messages = warning SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    f jsonb := vectorlists._facts(index_name);
    call text := $c$vectorlists._search_{id_type}('{name}', l.version, l.list, l.dir, l.addrs, l.added_ids, l.added_codes, l.removed, l.copied,
               $2::real[], $2, _K_, coalesce($4, greatest(16000, 640 * _K_)), coalesce($5, greatest(300, 20 * _K_)), $6, {per},
               '{lists}'::regclass, '{lists}_pkey'::regclass, '{copy}'::regclass, '{copy}_pkey'::regclass,
               '{changes}'::regclass, '{changes}_pkey'::regclass, {rows_oid}, {id_index_oid},
               {id_name}, {vec_name}, {distance_oid}, l.again) s$c$;
    -- both lists' changes since they were packed: the ids that left either one, and those that came and are now in both
    call_both text := $c$vectorlists._search_both_{id_type}('{name}', l.version, l.list, l.dir, l.addrs, ''::bytea, ''::bytea,
               l.removed || o.removed || coalesce((SELECT string_agg({send}(c.id), ''::bytea) FROM {changes} c WHERE c.list IN (l.list, o.list) AND c.op = '-'), ''::bytea),
               l.copied, $3::real[], $3, _K_, coalesce($5, greatest(16000, 640 * _K_)), coalesce($6, greatest(300, 20 * _K_)), $7, {per},
               '{lists}'::regclass, '{lists}_pkey'::regclass, '{copy}'::regclass, '{copy}_pkey'::regclass,
               '{changes}'::regclass, '{changes}_pkey'::regclass, {rows_oid}, {id_index_oid},
               {id_name}, {vec_name}, {distance_oid}, o.list, o.dir, o.addrs, o.copied,
               ARRAY(SELECT e.id FROM (SELECT unnest({unpack}(l.added_ids, {entry})) UNION SELECT unnest({unpack}(o.added_ids, {entry}))
                                       UNION SELECT c.id FROM {changes} c WHERE c.list IN (l.list, o.list) AND c.op <> '-') e(id)
                      WHERE EXISTS (SELECT 1 FROM {list} x WHERE x.{key} = $1 AND x.{ref} = e.id)
                        AND EXISTS (SELECT 1 FROM {list} x WHERE x.{key} = $2 AND x.{ref} = e.id))) s$c$;
BEGIN
    f := f || jsonb_build_object('call', vectorlists._fill(replace(call, '_K_', '$3'), f),
                                 'call_more', vectorlists._fill(replace(call, '_K_', 'least(100000, 4 * $3 + 100)'), f));
    EXECUTE vectorlists._fill($t$
CREATE OR REPLACE FUNCTION vectorlists.{name}_search(key {key_type}, query {vec_type}, k int DEFAULT 10,
                                          budget int DEFAULT NULL, pool int DEFAULT NULL, margin float8 DEFAULT 3)
RETURNS TABLE (id {id_type}, distance float8) LANGUAGE sql STABLE AS $fn$
    SELECT u.i, u.d
      FROM {keys} l
     CROSS JOIN LATERAL {call}
     CROSS JOIN LATERAL unnest(s.ids, s.distances) AS u(i, d)
     WHERE l.key = $1 AND {direct}
    UNION ALL
    (SELECT d.{id}, {distance_fn}(d.{vec}, $2)
       FROM {keys} l
      CROSS JOIN LATERAL {call_more}
      CROSS JOIN LATERAL unnest(s.ids) AS u(i)
       JOIN {rows} d ON d.{id} = u.i
      WHERE l.key = $1 AND NOT ({direct}) AND {member}
      ORDER BY 2 LIMIT $3)
$fn$;

-- several lists at once: a row that is in more than one of them is returned once
CREATE OR REPLACE FUNCTION vectorlists.{name}_search(keys {key_type}[], query {vec_type}, k int DEFAULT 10,
                                          budget int DEFAULT NULL, pool int DEFAULT NULL, margin float8 DEFAULT 3)
RETURNS TABLE (id {id_type}, distance float8) LANGUAGE sql STABLE AS $fn$
    SELECT m.id, m.distance
      FROM (SELECT DISTINCT ON (s.id) s.id, s.distance
              FROM unnest($1) q(key) CROSS JOIN LATERAL vectorlists.{name}_search(q.key, $2, $3, $4, $5, $6) s
             ORDER BY s.id, s.distance) m
     ORDER BY m.distance LIMIT $3
$fn$;$t$, f);
    IF (f->>'same')::boolean THEN
        RETURN;                               -- a row has one key only, so no two lists share a row
    END IF;
    f := f || jsonb_build_object('both', vectorlists._fill(replace(call_both, '_K_', '$4'), f),
                                 'both_more', vectorlists._fill(replace(call_both, '_K_', 'least(100000, 4 * $4 + 100)'), f),
                                 'member2', replace(f->>'member', '$1', '$2'));
    EXECUTE vectorlists._fill($t$
-- the members that are in both lists. This user must be allowed to read {list}
CREATE OR REPLACE FUNCTION vectorlists.{name}_search_both(key1 {key_type}, key2 {key_type}, query {vec_type}, k int DEFAULT 10,
                                          budget int DEFAULT NULL, pool int DEFAULT NULL, margin float8 DEFAULT 3)
RETURNS TABLE (id {id_type}, distance float8) LANGUAGE sql STABLE AS $fn$
    SELECT u.i, u.d
      FROM {keys} l CROSS JOIN {keys} o
     CROSS JOIN LATERAL {both}
     CROSS JOIN LATERAL unnest(s.ids, s.distances) AS u(i, d)
     WHERE l.key = $1 AND o.key = $2 AND {direct}
    UNION ALL
    (SELECT d.{id}, {distance_fn}(d.{vec}, $3)
       FROM {keys} l CROSS JOIN {keys} o
      CROSS JOIN LATERAL {both_more}
      CROSS JOIN LATERAL unnest(s.ids) AS u(i)
       JOIN {rows} d ON d.{id} = u.i
      WHERE l.key = $1 AND o.key = $2 AND NOT ({direct}) AND {member} AND {member2}
      ORDER BY 2 LIMIT $4)
$fn$;$t$, f);
END $$;

-- ---------------------------------------------------------------------------------------------
-- Packing
-- ---------------------------------------------------------------------------------------------

/*
 * Pack one list from the tables, or every list when lst is NULL. One statement, so one moment in time: chunks, directory
 * and addresses describe the same members. The caller has removed the old chunks. Lists of at least twice_from members
 * hold each member under both of its groups.
 */
CREATE FUNCTION _pack_lists(index_name name, lst int) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name);
BEGIN
    f := f || jsonb_build_object('only', CASE WHEN lst IS NULL THEN '' ELSE 'AND k.list = $1' END, 'chunk_rows', vectorlists._fill(
        $t$SELECT s.list, (s.pos / {per})::int, string_agg({send}(s.id) || tidsend(s.at), ''::bytea ORDER BY s.pos), vectorlists._pack(s.code ORDER BY s.pos)
                   FROM s GROUP BY s.list, s.pos / {per}$t$, f));
    -- codes that do not fit one page beside their ids: the chunk's own row has the first part, rows with negative numbers the others
    f := f || jsonb_build_object('chunk_rows', CASE WHEN f->>'extra' = '0' THEN f->>'chunk_rows' || ' ORDER BY 1, 2' ELSE vectorlists._fill(
        $t$SELECT c.list, CASE WHEN p.n = 0 THEN c.chunk ELSE - (c.chunk * {extra} + p.n) END, CASE WHEN p.n = 0 THEN c.ids ELSE ''::bytea END,
                        CASE WHEN p.n = 0 THEN substring(c.codes FROM 1 FOR {room}) ELSE substring(c.codes FROM {room} + (p.n - 1) * 8100 + 1 FOR 8100) END
                   FROM ({chunk_rows}) c(list, chunk, ids, codes) CROSS JOIN generate_series(0, {extra}) p(n) ORDER BY p.n > 0, 1, c.chunk, p.n$t$, f) END);
    EXECUTE vectorlists._fill($t$
        WITH s AS MATERIALIZED (
                 SELECT m.list, g.grp, m.id, m.at, m.code, m.n, row_number() OVER (PARTITION BY m.list ORDER BY g.grp, m.id) - 1 AS pos
                   FROM (SELECT k.list, {source_id} AS id, d.ctid AS at, c.grp, c.grp2, c.code, count(*) OVER (PARTITION BY k.list) AS n
                           FROM {source} JOIN {keys} k ON k.key = {source_key} JOIN {codes} c ON c.id = {source_id}
                          WHERE d.{vec} IS NOT NULL AND c.code IS NOT NULL {only}) m
                  CROSS JOIN LATERAL unnest(CASE WHEN m.n >= {twice_from} AND m.grp2 <> m.grp THEN ARRAY[m.grp, m.grp2] ELSE ARRAY[m.grp] END) g(grp)),
             chunks AS (
                 INSERT INTO {lists} (key, chunk, ids, codes)
                 {chunk_rows}
                 RETURNING key AS list, chunk, ctid AS at),
             addrs AS (SELECT c.list, string_agg(tidsend(c.at), ''::bytea ORDER BY c.chunk < 0, abs(c.chunk)) AS addrs FROM chunks c GROUP BY c.list),
             dirs AS (SELECT g.list, max(g.n) AS n, string_agg(int4send(g.grp) || int4send(g.members::int), ''::bytea ORDER BY g.grp) AS dir
                        FROM (SELECT s.list, s.grp, count(*) AS members, max(s.n) AS n FROM s GROUP BY s.list, s.grp) g GROUP BY g.list)
        UPDATE {keys} k SET packed = d.n, dir = d.dir, addrs = a.addrs FROM dirs d JOIN addrs a ON a.list = d.list WHERE k.list = d.list$t$, f) USING lst;
    IF (f->>'copy_upto')::int > 0 THEN
        EXECUTE vectorlists._fill($t$
            INSERT INTO {copy} (list, part, ids, v)
            SELECT s.list, (s.pos / {per8})::int, string_agg({send}(s.id), ''::bytea ORDER BY s.pos),
                   string_agg(vectorlists._encode8(s.v, {metric_code}), ''::bytea ORDER BY s.pos)
              FROM (SELECT k.list, {source_id} AS id, d.{vec}::real[] AS v, row_number() OVER (PARTITION BY k.list ORDER BY {source_id}) - 1 AS pos
                      FROM {source} JOIN {keys} k ON k.key = {source_key}
                     WHERE d.{vec} IS NOT NULL AND k.packed BETWEEN 1 AND {copy_upto} {only}) s
             GROUP BY s.list, s.pos / {per8} ORDER BY 1, 2$t$, f) USING lst;
        EXECUTE vectorlists._fill('UPDATE {keys} k SET copied = true WHERE k.packed BETWEEN 1 AND {copy_upto} {only}', f) USING lst;
    END IF;
END $$;

-- Work out the codes that are missing: of these rows, or of all members of a list.
CREATE FUNCTION _fill_codes(index_name name, lst int, ids text[]) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name);
BEGIN
    f := f || jsonb_build_object('who', CASE WHEN lst IS NULL THEN 'SELECT u.id::{id_type} AS id FROM unnest($1) u(id)'
        ELSE 'SELECT {source_id} AS id FROM {source} JOIN {keys} k ON k.key = {source_key} WHERE k.list = $2' END);
    f := f || jsonb_build_object('who', vectorlists._fill(f->>'who', f));
    EXECUTE vectorlists._fill($t$
        WITH missing AS MATERIALIZED (SELECT DISTINCT w.id FROM ({who}) w WHERE NOT EXISTS (SELECT 1 FROM {codes} c WHERE c.id = w.id))
        INSERT INTO {codes} (id, stamp, grp, grp2, code)
        SELECT d.{id}, 0, c.grp, c.grp2, c.code
          FROM missing m JOIN {rows} d ON d.{id} = m.id CROSS JOIN LATERAL vectorlists._code('{name}', {version}, d.{vec}::real[]) c
         WHERE d.{vec} IS NOT NULL ORDER BY 1
        ON CONFLICT (id) DO NOTHING$t$, f) USING ids, lst;
    EXECUTE vectorlists._fill($t$
        WITH emptied AS MATERIALIZED (SELECT DISTINCT w.id, c.stamp FROM ({who}) w JOIN {codes} c ON c.id = w.id WHERE c.code IS NULL),
             filled AS MATERIALIZED (
                 SELECT e.id, e.stamp, c.grp, c.grp2, c.code
                   FROM emptied e JOIN {rows} d ON d.{id} = e.id CROSS JOIN LATERAL vectorlists._code('{name}', {version}, d.{vec}::real[]) c
                  WHERE d.{vec} IS NOT NULL)
        UPDATE {codes} x SET grp = n.grp, grp2 = n.grp2, code = n.code FROM filled n WHERE x.id = n.id AND x.stamp = n.stamp$t$, f) USING ids, lst;
END $$;

-- ---------------------------------------------------------------------------------------------
-- Keeping an index up to date
--
--   {name}_changes holds one row per (list, id) that changed since the list was last packed:
--       '+'  a new member: every search fetches it and ranks it exactly
--       '~'  the same for one that may be packed already: its vector changed, or it left and came back
--       '-'  a member that left: no search returns it
--   Once more than fold_after of them wait in one list, they are folded into the list's own row: codes that every search
--   scans, and ids that it skips. Once those are many, the list is packed anew.
--
--   Both take the changes first and read the tables afterwards, in a later statement. A writer that commits in between
--   leaves its change where it is, so nothing is lost; at worst a member is known twice, which a search notices.
--   One session at a time does this for an index. A writer that finds another at it leaves its changes waiting.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION _lock(index_name name, wait boolean) RETURNS boolean LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF wait THEN
        PERFORM pg_advisory_xact_lock(hashtext('vectorlists'), hashtext(index_name::text));
        RETURN true;
    END IF;
    RETURN pg_try_advisory_xact_lock(hashtext('vectorlists'), hashtext(index_name::text));
END $$;

-- Take a list's waiting changes. Those a writer holds at this moment are left (SKIP LOCKED), so upkeep never waits. So are new
-- members whose vector is just being changed: we could only read the old one. That shows in its code, which is then locked, or, if it has
-- none yet that we can see, in the row itself. What we lock stays locked until our transaction ends: a change of the vector that comes
-- later waits for that, and then sees the member.
CREATE FUNCTION _take_changes(index_name name, lst int, OUT plus text[], OUT minus text[], OUT again boolean) LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    EXECUTE vectorlists._fill($t$
        WITH joined AS MATERIALIZED (SELECT w.id, EXISTS (SELECT 1 FROM {codes} x WHERE x.id = w.id) AS coded, EXISTS (SELECT 1 FROM {rows} d WHERE d.{id} = w.id) AS there
                                       FROM {changes} w WHERE w.list = $1 AND w.op <> '-'),
             by_code AS MATERIALIZED (SELECT x.id FROM {codes} x WHERE x.id IN (SELECT j.id FROM joined j WHERE j.coded) ORDER BY x.id FOR SHARE SKIP LOCKED),
             by_row AS MATERIALIZED (SELECT d.{id} AS id FROM {rows} d WHERE d.{id} IN (SELECT j.id FROM joined j WHERE j.there AND NOT j.coded) ORDER BY d.{id} FOR SHARE SKIP LOCKED),
             ready AS MATERIALIZED (SELECT b.id FROM by_code b UNION ALL SELECT b.id FROM by_row b UNION ALL SELECT j.id FROM joined j WHERE NOT j.there AND NOT j.coded),
             free AS (SELECT w.ctid FROM {changes} w WHERE w.list = $1 AND (w.op = '-' OR w.id IN (SELECT r.id FROM ready r)) FOR UPDATE SKIP LOCKED),
             taken AS (DELETE FROM {changes} c USING free l WHERE c.ctid = l.ctid RETURNING c.id, c.op)
        SELECT coalesce(array_agg(t.id::text) FILTER (WHERE t.op <> '-'), '{}'), coalesce(array_agg(t.id::text) FILTER (WHERE t.op = '-'), '{}'),
               coalesce(bool_or(t.op = '~'), false) FROM taken t$t$,
        vectorlists._facts(index_name)) INTO plus, minus, again USING lst;
END $$;

-- Fold a list's waiting changes into its row. The caller holds the index's lock.
CREATE FUNCTION _fold(index_name name, lst int) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name); t record;
BEGIN
    SELECT * INTO t FROM vectorlists._take_changes(index_name, lst);
    PERFORM vectorlists._fill_codes(index_name, NULL, t.plus);
    -- whole blocks of 32 are added at the end; the empty places of the last one have address (0,0), which no row can have
    EXECUTE vectorlists._fill($t$
        UPDATE {keys} k
           SET added = k.added + n.members, added_ids = k.added_ids || n.ids, added_codes = k.added_codes || n.codes,
               again = k.again OR $4 OR EXISTS (SELECT 1 FROM unnest({unpack}(k.removed, {id_bytes})) u(id) WHERE u.id = ANY ($2::{id_type}[])),
               removed = coalesce((SELECT string_agg({send}(r.id), ''::bytea ORDER BY r.id)
                                     FROM (SELECT u.id FROM unnest({unpack}(k.removed, {id_bytes})) u(id) UNION SELECT u.id FROM unnest($3::{id_type}[]) u(id)
                                           EXCEPT SELECT u.id FROM unnest($2::{id_type}[]) u(id)) r), ''::bytea)
          FROM (SELECT count(*)::int AS members,
                       coalesce(string_agg({send}(d.{id}) || tidsend(d.ctid), ''::bytea ORDER BY d.{id}), ''::bytea)
                       || decode(repeat('00', ((32 - count(*) % 32) % 32 * {entry})::int), 'hex') AS ids,
                       coalesce(vectorlists._pack(c.code ORDER BY d.{id}), ''::bytea) AS codes
                  FROM {rows} d JOIN {codes} c ON c.id = d.{id}
                 WHERE d.{id} = ANY ($2::{id_type}[]) AND d.{vec} IS NOT NULL AND c.code IS NOT NULL) n
         WHERE k.list = $1$t$, f) USING lst, t.plus, t.minus, t.again;
END $$;

-- Pack a list anew. The caller holds the index's lock. Returns its number of members.
CREATE FUNCTION _repack(index_name name, lst int) RETURNS bigint LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name); members bigint; is_synced boolean;
BEGIN
    SELECT i.synced INTO is_synced FROM vectorlists.indexes i WHERE i.name = index_name;
    PERFORM vectorlists._take_changes(index_name, lst);
    IF NOT is_synced THEN            -- nobody told us which vectors changed, so work out every code again
        EXECUTE vectorlists._fill($t$UPDATE {codes} c SET code = NULL, stamp = c.stamp + 1
            FROM (SELECT {source_id} AS id FROM {source} JOIN {keys} k ON k.key = {source_key} WHERE k.list = $1) m WHERE c.id = m.id$t$, f) USING lst;
    END IF;
    PERFORM vectorlists._fill_codes(index_name, lst, NULL);
    EXECUTE vectorlists._fill('DELETE FROM {lists} l WHERE l.key = $1', f) USING lst;
    EXECUTE vectorlists._fill('DELETE FROM {copy} l WHERE l.list = $1', f) USING lst;
    EXECUTE vectorlists._fill($t$UPDATE {keys} k SET packed = 0, dir = '', addrs = '', added = 0, added_ids = '', added_codes = '', removed = '', again = false, copied = false
        WHERE k.list = $1$t$, f) USING lst;
    PERFORM vectorlists._pack_lists(index_name, lst);
    EXECUTE vectorlists._fill('SELECT k.packed FROM {keys} k WHERE k.list = $1', f) INTO members USING lst;
    RETURN members;
END $$;

/*
 * Fold or pack the lists that are due, among these (or all, when lists is NULL). `more` false: called by a writer's statement,
 * which leaves packing a long list to maintain(), unless that is four times overdue.
 */
CREATE FUNCTION _upkeep(index_name name, lists int[], more boolean, OUT folded int, OUT repacked int) LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE x record; r record; least_waiting int;
BEGIN
    folded := 0;
    repacked := 0;
    IF NOT more AND lists IS NULL THEN       -- the writer's statement touched no list
        RETURN;
    END IF;
    SELECT i.auto_maintain, i.fold_after, i.repack_share, i.row_table, i.list_table INTO x FROM vectorlists.indexes i WHERE i.name = index_name;
    -- Under a stricter isolation level, upkeep could make the writer's own transaction fail. Under a policy it would not see every member.
    IF NOT more AND (NOT x.auto_maintain OR current_setting('transaction_isolation') <> 'read committed' OR row_security_active(x.row_table) OR row_security_active(x.list_table)) THEN
        RETURN;
    END IF;
    least_waiting := CASE WHEN more THEN 0 ELSE x.fold_after END;
    FOR r IN EXECUTE vectorlists._fill($t$
        SELECT c.list, c.waiting, k.packed, k.copied, c.waiting + k.added + octet_length(k.removed) / {id_bytes} AS changed,
               greatest($2, least(20000, $3 * k.packed)) AS allowed
          FROM (SELECT k.list, (SELECT count(*) FROM {changes} c WHERE c.list = k.list) AS waiting FROM {keys} k WHERE $1 IS NULL OR k.list = ANY ($1)) c
          JOIN {keys} k ON k.list = c.list
         WHERE c.waiting > $4 OR ($1 IS NULL AND k.added + octet_length(k.removed) / {id_bytes} > least(20000, $3 * k.packed))
         ORDER BY c.list$t$, vectorlists._facts(index_name)) USING lists, x.fold_after, x.repack_share, least_waiting
    LOOP
        IF folded + repacked = 0 AND NOT vectorlists._lock(index_name, false) THEN
            RETURN;                  -- another session is at it
        END IF;
        IF (r.changed > r.allowed AND (more OR r.packed <= 50000 OR r.changed > 4 * r.allowed)) OR r.copied THEN
            PERFORM vectorlists._repack(index_name, r.list);
            repacked := repacked + 1;
        ELSE
            PERFORM vectorlists._fold(index_name, r.list);
            folded := folded + 1;
        END IF;
    END LOOP;
END $$;

-- Always true. Every trigger asks it, so that PostgreSQL knows they need the extension: DROP EXTENSION then refuses, or takes them along
-- with CASCADE, and never leaves triggers behind that fail. The planner replaces the call by its result.
CREATE FUNCTION _on() RETURNS boolean LANGUAGE sql IMMUTABLE PARALLEL SAFE AS 'SELECT true';
GRANT EXECUTE ON FUNCTION _on() TO PUBLIC;             -- also where default privileges say otherwise: writers need nothing else

/*
 * The triggers of one index. They write change rows, give new keys a list number, empty the codes of changed vectors, and
 * then call _upkeep. The functions run with the rights of the index's owner: a writer needs none on the index's tables.
 */
CREATE FUNCTION _create_triggers(index_name name) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    f jsonb := vectorlists._facts(index_name);
    x record;
    same boolean := (f->>'same')::boolean;
    has_fk boolean;
BEGIN
    SELECT i.row_table, i.list_table, i.id_column, i.ref_column INTO x FROM vectorlists.indexes i WHERE i.name = index_name;
    -- With a foreign key from the list to the row, a member's row exists before the member. Without, it may come later.
    has_fk := EXISTS (SELECT 1 FROM pg_constraint c
                       WHERE c.contype = 'f' AND c.conrelid = x.list_table AND c.confrelid = x.row_table AND c.convalidated
                         AND c.conkey = ARRAY[(SELECT a.attnum FROM pg_attribute a WHERE a.attrelid = x.list_table AND a.attname = x.ref_column)]
                         AND c.confkey = ARRAY[(SELECT a.attnum FROM pg_attribute a WHERE a.attrelid = x.row_table AND a.attname = x.id_column)]);

    EXECUTE vectorlists._fill($t$
CREATE FUNCTION vectorlists.{name}_on_insert() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE touched int[];
BEGIN
    {own_list}
    INSERT INTO {keys} (key, version)
    SELECT DISTINCT n.{key}, i.version FROM vectorlists_new n CROSS JOIN vectorlists.indexes i
     WHERE i.name = '{name}' AND n.{key} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM {keys} k WHERE k.key = n.{key}) ORDER BY 1
    ON CONFLICT (key) DO NOTHING;
    INSERT INTO {changes} AS c (list, id, op)
    SELECT DISTINCT k.list, n.{ref}, '+'::"char" FROM vectorlists_new n JOIN {keys} k ON k.key = n.{key} WHERE n.{ref} IS NOT NULL ORDER BY 1, 2
    ON CONFLICT (list, id) DO UPDATE SET op = CASE c.op WHEN '+' THEN '+' ELSE '~' END::"char";
    SELECT array_agg(DISTINCT k.list) INTO touched FROM vectorlists_new n JOIN {keys} k ON k.key = n.{key};
    PERFORM vectorlists._upkeep('{name}', touched, false);
    RETURN NULL;
END $fn$;

CREATE FUNCTION vectorlists.{name}_on_delete() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE touched int[];
BEGIN
    {own_list}
    INSERT INTO {changes} AS c (list, id, op)
    SELECT DISTINCT k.list, o.{ref}, '-'::"char" FROM vectorlists_old o JOIN {keys} k ON k.key = o.{key} WHERE o.{ref} IS NOT NULL ORDER BY 1, 2
    ON CONFLICT (list, id) DO UPDATE SET op = '-';
    SELECT array_agg(DISTINCT k.list) INTO touched FROM vectorlists_old o JOIN {keys} k ON k.key = o.{key};
    PERFORM vectorlists._upkeep('{name}', touched, false);
    RETURN NULL;
END $fn$;

-- a row of the list table changed its key, or the row it points to: it leaves one list and joins another
CREATE FUNCTION vectorlists.{name}_on_move() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE touched int[];
BEGIN
    {own_list}
    INSERT INTO {keys} (key, version)
    SELECT NEW.{key}, i.version FROM vectorlists.indexes i
     WHERE i.name = '{name}' AND NEW.{key} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM {keys} k WHERE k.key = NEW.{key})
    ON CONFLICT (key) DO NOTHING;
    -- the leaving row may be back already: another row of the same statement can have taken its place
    INSERT INTO {changes} AS c (list, id, op)
    SELECT k.list, OLD.{ref}, '-'::"char" FROM {keys} k
     WHERE k.key = OLD.{key} AND OLD.{ref} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM {list} l WHERE l.{key} = OLD.{key} AND l.{ref} = OLD.{ref})
    ON CONFLICT (list, id) DO UPDATE SET op = '-';
    INSERT INTO {changes} AS c (list, id, op)
    SELECT k.list, NEW.{ref}, '+'::"char" FROM {keys} k WHERE k.key = NEW.{key} AND NEW.{ref} IS NOT NULL
    ON CONFLICT (list, id) DO UPDATE SET op = CASE c.op WHEN '+' THEN '+' ELSE '~' END::"char";
    SELECT array_agg(k.list) INTO touched FROM {keys} k WHERE k.key IN (OLD.{key}, NEW.{key});
    PERFORM vectorlists._upkeep('{name}', touched, false);
    RETURN NULL;
END $fn$;

CREATE FUNCTION vectorlists.{name}_on_truncate() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
    {own_list}
    TRUNCATE {keys}, {lists}, {copy}, {changes};
    RETURN NULL;
END $fn$;

-- a changed vector: its code is out of date, and every list that holds the row has a change. The memberships are locked, so that one
-- that is just being revoked is waited for and then left out: otherwise its change would come after the revoke's, and bring it back.
CREATE FUNCTION vectorlists.{name}_on_vector() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
DECLARE touched int[];
BEGIN
    {own_rows}
    INSERT INTO {codes} AS c (id, stamp) VALUES (NEW.{id}, 1) ON CONFLICT (id) DO UPDATE SET stamp = c.stamp + 1, code = NULL;
    WITH m AS MATERIALIZED (SELECT l.{key} AS key FROM {list} l WHERE l.{ref} = NEW.{id} ORDER BY l.{key} FOR SHARE), w AS (
        INSERT INTO {changes} AS c (list, id, op)
        SELECT DISTINCT k.list, NEW.{id}, '~'::"char" FROM m JOIN {keys} k ON k.key = m.key ORDER BY 1
        ON CONFLICT (list, id) DO UPDATE SET op = '~' RETURNING c.list)
    SELECT array_agg(w.list) INTO touched FROM w;
    PERFORM vectorlists._upkeep('{name}', touched, false);
    RETURN NULL;
END $fn$;

-- new rows: an id that was used before may have an old code
CREATE FUNCTION vectorlists.{name}_on_row() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $fn$
BEGIN
    {own_rows}
    UPDATE {codes} c SET stamp = c.stamp + 1, code = NULL FROM vectorlists_new n WHERE c.id = n.{id};
    {and_members}
    RETURN NULL;
END $fn$;

CREATE TRIGGER vectorlists_{name}_a_row AFTER INSERT ON {rows} REFERENCING NEW TABLE AS vectorlists_new
    FOR EACH STATEMENT WHEN (vectorlists._on()) EXECUTE FUNCTION vectorlists.{name}_on_row();
CREATE TRIGGER vectorlists_{name}_insert AFTER INSERT ON {list} REFERENCING NEW TABLE AS vectorlists_new
    FOR EACH STATEMENT WHEN (vectorlists._on()) EXECUTE FUNCTION vectorlists.{name}_on_insert();
CREATE TRIGGER vectorlists_{name}_delete AFTER DELETE ON {list} REFERENCING OLD TABLE AS vectorlists_old
    FOR EACH STATEMENT WHEN (vectorlists._on()) EXECUTE FUNCTION vectorlists.{name}_on_delete();
CREATE TRIGGER vectorlists_{name}_a_vector AFTER UPDATE ON {rows} FOR EACH ROW
    WHEN (vectorlists._on() AND ((OLD.{vec} IS NULL) <> (NEW.{vec} IS NULL) OR OLD.{vec} OPERATOR({vschema}.<>) NEW.{vec} OR OLD.{id} <> NEW.{id}))
    EXECUTE FUNCTION vectorlists.{name}_on_vector();
CREATE TRIGGER vectorlists_{name}_move AFTER UPDATE ON {list} FOR EACH ROW
    WHEN (vectorlists._on() AND (OLD.{key} IS DISTINCT FROM NEW.{key} OR OLD.{ref} IS DISTINCT FROM NEW.{ref}))
    EXECUTE FUNCTION vectorlists.{name}_on_move();
CREATE TRIGGER vectorlists_{name}_truncate AFTER TRUNCATE ON {list}
    FOR EACH STATEMENT WHEN (vectorlists._on()) EXECUTE FUNCTION vectorlists.{name}_on_truncate();
$t$, f || jsonb_build_object('and_members', CASE WHEN same OR has_fk THEN '' ELSE vectorlists._fill($m$
    WITH m AS MATERIALIZED (SELECT l.{key} AS key, l.{ref} AS id FROM {list} l WHERE l.{ref} IN (SELECT n.{id} FROM vectorlists_new n) ORDER BY 1, 2 FOR SHARE)
    INSERT INTO {changes} AS c (list, id, op)
    SELECT DISTINCT k.list, m.id, '~'::"char" FROM m JOIN {keys} k ON k.key = m.key ORDER BY 1, 2
    ON CONFLICT (list, id) DO UPDATE SET op = '~';$m$, f) END,
        'own_list', vectorlists._fill($m$IF TG_RELID <> {list_oid} THEN RAISE EXCEPTION 'vectorlists: this function serves only the triggers of index {name}'; END IF;$m$, f),
        'own_rows', vectorlists._fill($m$IF TG_RELID <> {rows_oid} THEN RAISE EXCEPTION 'vectorlists: this function serves only the triggers of index {name}'; END IF;$m$, f)));
    -- Only the triggers made here may call them: with one on a table of their own, others could forge members. The functions check it too.
    EXECUTE vectorlists._fill('REVOKE ALL ON FUNCTION vectorlists.{name}_on_insert(), vectorlists.{name}_on_delete(), vectorlists.{name}_on_move(),
        vectorlists.{name}_on_truncate(), vectorlists.{name}_on_vector(), vectorlists.{name}_on_row() FROM PUBLIC', f);
END $$;

-- ---------------------------------------------------------------------------------------------
-- What users call
-- ---------------------------------------------------------------------------------------------

/*
 * Divide the rows into groups, code every row and pack every list. The caller holds locks that keep writers out, and has
 * given the index a new version. Searches meanwhile go on with what they saw when they began.
 */
CREATE FUNCTION _build(index_name name) RETURNS void LANGUAGE plpgsql SET client_min_messages = warning SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    f jsonb := vectorlists._facts(index_name);
    x record; mem text := current_setting('work_mem'); rows_ bigint; g int; c bytea; sums bytea;
BEGIN
    SELECT i.dims, i.groups, i.twice_from INTO x FROM vectorlists.indexes i WHERE i.name = index_name;
    PERFORM set_config('work_mem', current_setting('maintenance_work_mem'), true);

    -- Groups of 64 rows on average, 16,384 at most: first from a sample of 16 rows per group (held in memory while it runs),
    -- then moved four times to the mean of their rows, each time over another 64 rows per group (not held in memory)
    EXECUTE vectorlists._fill('SELECT count({vec}) FROM {rows}', f) INTO rows_;
    g := least(16384, greatest(1, rows_ / 64));
    EXECUTE vectorlists._fill(format('SELECT vectorlists._train(d.{vec}::real[], %s, {train_code}) FROM {rows} d TABLESAMPLE BERNOULLI (%s) REPEATABLE (1) WHERE d.{vec} IS NOT NULL',
                                     g, least(100, round(1600.0 * greatest(g, 64) / greatest(rows_, 1), 4))), f) INTO c;
    IF c IS NULL THEN                -- no rows yet: one group around nothing
        c := (SELECT vectorlists._train(array_fill(0::real, ARRAY[x.dims]), 1, (f->>'train_code')::int));
        IF rows_ = 0 THEN
            RAISE WARNING 'vectorlists: % has no vectors yet; call vectorlists.rebuild(%) once it is filled, or searches in long lists stay slow', f->>'rows', quote_literal(index_name);
        END IF;
    END IF;
    IF g > 64 THEN
        FOR round IN 1..4 LOOP
            EXECUTE vectorlists._fill(format('SELECT vectorlists._sums($1, d.{vec}::real[]) FROM {rows} d %s WHERE d.{vec} IS NOT NULL',
                                             CASE WHEN rows_ > 65 * g THEN format('TABLESAMPLE BERNOULLI (%s) REPEATABLE (%s)', round(6400.0 * g / rows_, 4), round + 1) END), f)
               INTO sums USING c;
            c := vectorlists._move(c, sums);
        END LOOP;
    END IF;
    UPDATE vectorlists.indexes i
       SET centres = c, group_codes = vectorlists._group_codes(c), groups = g, twice_from = greatest(20000, rows_ / 10)
     WHERE i.name = index_name;
    f := vectorlists._facts(index_name);

    EXECUTE vectorlists._fill($t$
        DROP TABLE IF EXISTS {codes};
        CREATE TABLE {codes} AS SELECT d.{id} AS id, 0 AS stamp, c.grp, c.grp2, c.code
          FROM {rows} d CROSS JOIN LATERAL vectorlists._code('{name}', {version}, d.{vec}::real[]) c WHERE d.{vec} IS NOT NULL;
        ALTER TABLE {codes} ADD PRIMARY KEY (id), ALTER stamp SET NOT NULL;
        ALTER TABLE {codes} ALTER code SET STORAGE PLAIN;
        ANALYZE {codes};
        DELETE FROM {changes};
        DELETE FROM {lists};
        DELETE FROM {copy};
        -- A list keeps its number, also an empty one: a transaction with an older snapshot still writes its changes under it
        UPDATE {keys} SET version = {version}, packed = 0, dir = '', addrs = '', added = 0, added_ids = '', added_codes = '', removed = '', again = false, copied = false;
        INSERT INTO {keys} (key, version) SELECT DISTINCT {source_key}, {version} FROM {source}
         WHERE {source_key} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM {keys} k WHERE k.key = {source_key}) ORDER BY 1;
        ANALYZE {keys};
    $t$, f);
    PERFORM vectorlists._pack_lists(index_name, NULL);
    EXECUTE vectorlists._fill('ANALYZE {keys}; ANALYZE {lists}; ANALYZE {copy}; ANALYZE {changes}', f);
    PERFORM set_config('work_mem', mem, true);
END $$;

-- Packing reads the tables as the current user, in several statements that must each see what is committed by then.
CREATE FUNCTION _may_pack(row_table regclass, list_table regclass, whole boolean) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF row_security_active(row_table) OR row_security_active(list_table) THEN
        RAISE EXCEPTION 'vectorlists: a row-level-security policy on % or % applies to %, who would pack only a part of the lists', row_table, list_table, current_user
              USING HINT = 'Let a role do this that the policies do not bind: the tables'' owner without FORCE ROW LEVEL SECURITY, or one with BYPASSRLS.';
    END IF;
    IF whole AND current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'vectorlists: this must run in a READ COMMITTED transaction, or it could miss changes that it waited for';
    END IF;
END $$;

/*
 * create_index: pack the lists of a table.
 *
 *   index_name     a name for the index: lower-case letters, digits and underscores
 *   row_table      the table with the vectors;  id_column  its integer, bigint or uuid key;  vector_column  a vector(n) or halfvec(n)
 *   list_table     the table that says which rows each key holds. It can be a table of pairs, such as acl(user_id, doc_id),
 *                  or the row table itself, such as reviews(id, movie_id, embedding) with one list per movie
 *   key_column     the column of list_table that names a list;  ref_column  the column that names a row (not needed
 *                  when list_table is row_table)
 *   metric         'cosine', 'l2' or 'ip': the distance the searches will use
 *   sync           true: triggers keep the index up to date from now on. false: every search checks its answers against
 *                  the tables, and new members are found after rebuild() or repack()
 *   copy_upto      lists of at most this many members also keep their vectors in 8 bits per dimension. Searches in them
 *                  are faster, for about one more byte per dimension and member
 *   code_bits      length of a member's code. NULL: one bit per dimension from 384 dimensions on; below that four or more
 *                  per dimension, up to 512, since a short code leaves many rows to be compared exactly. Otherwise the number of dimensions,
 *                  or a power of two above it, up to 4096
 */
CREATE FUNCTION create_index(index_name name, row_table regclass, id_column name, vector_column name,
                             list_table regclass, key_column name, ref_column name DEFAULT NULL,
                             metric text DEFAULT 'cosine', sync boolean DEFAULT true, copy_upto int DEFAULT 0, code_bits int DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    same boolean := row_table = list_table;
    idt oid; idn int2; reft oid; refn int2; keyt oid; keyn int2; vtype text; dims int; entry int; per int; f jsonb; t regclass;
BEGIN
    IF index_name !~ '^[a-z][a-z0-9_]{0,39}$' THEN
        RAISE EXCEPTION 'vectorlists: an index name is 1 to 40 lower-case letters, digits and underscores, and starts with a letter';
    END IF;
    IF EXISTS (SELECT 1 FROM vectorlists.indexes i WHERE i.name = index_name) THEN
        RAISE EXCEPTION 'vectorlists: there is already an index named %', index_name;
    END IF;
    IF metric NOT IN ('cosine', 'l2', 'ip') THEN
        RAISE EXCEPTION 'vectorlists: metric must be cosine, l2 or ip, not %', metric;
    END IF;
    IF copy_upto NOT BETWEEN 0 AND 1000000 THEN
        RAISE EXCEPTION 'vectorlists: copy_upto must be between 0 and 1000000';
    END IF;
    FOREACH t IN ARRAY ARRAY[row_table, list_table] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_am a ON a.oid = c.relam WHERE c.oid = t AND c.relkind = 'r' AND a.amname = 'heap' AND c.relpersistence <> 't')
           OR EXISTS (SELECT 1 FROM pg_inherits h WHERE h.inhrelid = t OR h.inhparent = t) THEN       -- a write through the parent does not fire a child's triggers
            RAISE EXCEPTION 'vectorlists: % is not an ordinary table (views, partitions, inheritance, foreign and temporary tables are not supported)', t;
        END IF;
    END LOOP;
    PERFORM vectorlists._may_pack(row_table, list_table, true);
    IF EXISTS (SELECT 1 FROM pg_class c JOIN pg_roles o ON o.oid = c.relowner WHERE c.oid IN (row_table, list_table) AND o.rolname <> current_user AND NOT o.rolsuper) THEN
        RAISE WARNING 'vectorlists: % or % belongs to another role; its owner can put something else in its place and so act with the rights of %', row_table, list_table, current_user
              USING HINT = 'Better make the index as the owner of the tables.';
    END IF;
    ref_column := coalesce(ref_column, CASE WHEN same THEN id_column END);
    IF ref_column IS NULL THEN
        RAISE EXCEPTION 'vectorlists: ref_column is needed when the lists are in another table than the rows';
    END IF;
    IF same AND ref_column <> id_column THEN
        RAISE EXCEPTION 'vectorlists: when the lists are a column of the row table, ref_column must be its id column';
    END IF;

    SELECT a.atttypid, a.attnum INTO idt, idn FROM pg_attribute a
     WHERE a.attrelid = row_table AND a.attname = id_column AND a.attnum > 0 AND NOT a.attisdropped;
    IF idt IS NULL THEN
        RAISE EXCEPTION 'vectorlists: % has no column %', row_table, id_column;
    END IF;
    IF idt NOT IN ('int4'::regtype, 'int8'::regtype, 'uuid'::regtype) THEN
        RAISE EXCEPTION 'vectorlists: the id column must be integer, bigint or uuid, not %', format_type(idt, NULL);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = row_table AND i.indisunique AND i.indisvalid AND i.indpred IS NULL
                      AND i.indnkeyatts = 1 AND i.indkey[0] = idn) THEN
        RAISE EXCEPTION 'vectorlists: %.% needs a primary key or unique index of its own', row_table, id_column;
    END IF;

    SELECT y.typname, a.atttypmod INTO vtype, dims FROM pg_attribute a JOIN pg_type y ON y.oid = a.atttypid
     WHERE a.attrelid = row_table AND a.attname = vector_column AND a.attnum > 0 AND NOT a.attisdropped;
    IF vtype IS NULL THEN
        RAISE EXCEPTION 'vectorlists: % has no column %', row_table, vector_column;
    END IF;
    IF vtype NOT IN ('vector', 'halfvec') THEN
        RAISE EXCEPTION 'vectorlists: the vector column must be of pgvector''s type vector or halfvec, not %', vtype;
    END IF;
    IF dims IS NULL OR dims < 1 THEN
        RAISE EXCEPTION 'vectorlists: declare the number of dimensions of %.%, for example vector(384)', row_table, vector_column;
    END IF;
    code_bits := coalesce(code_bits, CASE WHEN dims >= 384 THEN dims ELSE least(512, 8 << greatest(0, ceil(log(2, dims / 2.0))::int)) END);
    IF code_bits <> dims AND (code_bits < greatest(8, dims) OR code_bits > 4096 OR code_bits & (code_bits - 1) <> 0) THEN
        RAISE EXCEPTION 'vectorlists: code_bits must be the number of dimensions, %, or a power of two above it, up to 4096', dims;
    END IF;
    IF (dims * CASE vtype WHEN 'halfvec' THEN 2 ELSE 4 END) BETWEEN 2000 AND 8000
       AND (SELECT a.attstorage <> 'p' FROM pg_attribute a WHERE a.attrelid = row_table AND a.attname = vector_column AND a.attnum > 0) THEN
        RAISE NOTICE 'vectorlists: vectors of this size are stored outside the rows of %, which makes searches slower', row_table
              USING HINT = format('ALTER TABLE %s ALTER COLUMN %I SET STORAGE PLAIN, then VACUUM FULL, before this index is made.', row_table, vector_column);
    END IF;

    SELECT a.atttypid, a.attnum INTO keyt, keyn FROM pg_attribute a
     WHERE a.attrelid = list_table AND a.attname = key_column AND a.attnum > 0 AND NOT a.attisdropped;
    SELECT a.atttypid, a.attnum INTO reft, refn FROM pg_attribute a
     WHERE a.attrelid = list_table AND a.attname = ref_column AND a.attnum > 0 AND NOT a.attisdropped;
    IF keyt IS NULL OR reft IS NULL THEN
        RAISE EXCEPTION 'vectorlists: % has no column % or no column %', list_table, key_column, ref_column;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_type y JOIN pg_namespace n ON n.oid = y.typnamespace
                    WHERE y.oid = keyt AND n.nspname = 'pg_catalog' AND y.typtype = 'b' AND y.typcategory <> 'A') THEN
        RAISE EXCEPTION 'vectorlists: the key column must be of a built-in type such as integer, bigint, text or uuid, not %', format_type(keyt, NULL);
    END IF;
    IF reft <> idt THEN
        RAISE EXCEPTION 'vectorlists: %.% is % but %.% is %', list_table, ref_column, format_type(reft, NULL), row_table, id_column, format_type(idt, NULL);
    END IF;
    -- If a pair could be there twice, two sessions deleting one each would both leave the member in the list.
    IF sync AND NOT same AND NOT EXISTS (
           SELECT 1 FROM pg_index i WHERE i.indrelid = list_table AND i.indisunique AND i.indisvalid AND i.indpred IS NULL AND i.indexprs IS NULL
              AND i.indnkeyatts <= 2 AND i.indkey[0] IN (keyn, refn) AND (i.indnkeyatts = 1 OR i.indkey[1] IN (keyn, refn))) THEN
        RAISE EXCEPTION 'vectorlists: % needs a primary key or unique index on (%, %) to be kept up to date by triggers', list_table, key_column, ref_column
              USING HINT = 'Create one, or pass sync => false: then every search checks its answers against the table.';
    END IF;

    -- One chunk is one table row that fills one 8 kB page. If not even 32 members fit, their codes go on in further rows (see _pack_lists).
    entry := CASE idt WHEN 'int4'::regtype THEN 4 WHEN 'int8'::regtype THEN 8 ELSE 16 END + 6;
    per := 32 * greatest(1, 8100 / (entry + (code_bits + 7) / 8 + 10) / 32);

    -- Writers wait while the lists are packed; readers do not.
    EXECUTE format('LOCK TABLE %s, %s IN SHARE ROW EXCLUSIVE MODE', vectorlists._qualified(row_table), vectorlists._qualified(list_table));
    INSERT INTO vectorlists.indexes (name, row_table, id_column, vector_column, list_table, key_column, ref_column, metric, dims, code_bits, per_chunk, groups, twice_from, copy_upto, synced)
    VALUES (index_name, row_table, id_column, vector_column, list_table, key_column, ref_column, metric, dims, code_bits, per, 1, 20000, copy_upto, sync);
    f := vectorlists._facts(index_name);
    EXECUTE vectorlists._fill($t$
        CREATE TABLE {keys} (key {key_type} PRIMARY KEY, list int NOT NULL GENERATED ALWAYS AS IDENTITY UNIQUE, version bigint NOT NULL, packed int NOT NULL DEFAULT 0,
                             dir bytea NOT NULL DEFAULT '', addrs bytea NOT NULL DEFAULT '', added int NOT NULL DEFAULT 0, added_ids bytea NOT NULL DEFAULT '',
                             added_codes bytea NOT NULL DEFAULT '', removed bytea NOT NULL DEFAULT '', again boolean NOT NULL DEFAULT false, copied boolean NOT NULL DEFAULT false);
        ALTER TABLE {keys} ALTER dir SET STORAGE EXTERNAL, ALTER addrs SET STORAGE EXTERNAL, ALTER added_ids SET STORAGE EXTERNAL,
                           ALTER added_codes SET STORAGE EXTERNAL, ALTER removed SET STORAGE EXTERNAL;
        CREATE TABLE {lists} (key int NOT NULL, chunk int NOT NULL, ids bytea NOT NULL, codes bytea NOT NULL, PRIMARY KEY (key, chunk));
        ALTER TABLE {lists} ALTER ids SET STORAGE PLAIN, ALTER codes SET STORAGE PLAIN;
        CREATE TABLE {copy} (list int NOT NULL, part int NOT NULL, ids bytea NOT NULL, v bytea NOT NULL, PRIMARY KEY (list, part));
        ALTER TABLE {copy} ALTER ids SET STORAGE PLAIN, ALTER v SET STORAGE EXTERNAL;
        CREATE TABLE {changes} (list int NOT NULL, id {id_type} NOT NULL, op "char" NOT NULL, PRIMARY KEY (list, id));
    $t$, f);
    PERFORM vectorlists._build(index_name);
    PERFORM vectorlists._create_functions(index_name);
    IF sync THEN
        PERFORM vectorlists._create_triggers(index_name);
    END IF;

    -- What works without, but slowly
    IF NOT same AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = list_table AND i.indisvalid AND i.indpred IS NULL AND i.indkey[0] = keyn) THEN
        RAISE WARNING 'vectorlists: % has no index that starts with %; packing one list anew will read the whole table', list_table, key_column;
    END IF;
    IF sync AND NOT same AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = list_table AND i.indisvalid AND i.indpred IS NULL AND i.indkey[0] = refn) THEN
        RAISE WARNING 'vectorlists: % has no index that starts with %; a changed vector will read the whole table to find its lists', list_table, ref_column;
    END IF;
    IF same AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = row_table AND i.indisvalid AND i.indpred IS NULL AND i.indkey[0] = keyn) THEN
        RAISE WARNING 'vectorlists: % has no index that starts with %; packing one list anew will read the whole table', row_table, key_column;
    END IF;
END $$;

-- drop_index works from the name alone, so that it also removes an index whose table or column is gone.
CREATE FUNCTION drop_index(index_name name) RETURNS void LANGUAGE plpgsql SET client_min_messages = warning SET search_path = pg_catalog, pg_temp AS $$
DECLARE p record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM vectorlists.indexes i WHERE i.name = index_name) THEN
        RAISE EXCEPTION 'vectorlists: there is no index named %', index_name;
    END IF;
    FOR p IN SELECT f.oid::regprocedure AS name, f.prorettype = 'trigger'::regtype AS fires FROM pg_proc f
              WHERE f.pronamespace = 'vectorlists'::regnamespace
                AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.classid = 'pg_proc'::regclass AND d.objid = f.oid AND d.deptype = 'e')      -- not the extension's own
                AND f.proname IN (SELECT index_name || e FROM unnest(ARRAY['_on_insert', '_on_delete', '_on_move', '_on_truncate', '_on_vector', '_on_row', '_search', '_search_both']) e)
              ORDER BY f.prorettype = 'trigger'::regtype DESC, f.pronargs, f.oid::regprocedure::text DESC LOOP
        EXECUTE format('DROP FUNCTION %s %s', p.name, CASE WHEN p.fires THEN 'CASCADE' ELSE '' END);        -- CASCADE: its trigger
    END LOOP;
    EXECUTE format('DROP TABLE IF EXISTS vectorlists.%I, vectorlists.%I, vectorlists.%I, vectorlists.%I, vectorlists.%I',
                   index_name || '_keys', index_name || '_lists', index_name || '_copy', index_name || '_changes', index_name || '_codes');
    DELETE FROM vectorlists.indexes i WHERE i.name = index_name;
END $$;

-- rebuild: new groups, new codes, and every list packed anew. Searches go on; writers wait.
CREATE FUNCTION rebuild(index_name name) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name);
BEGIN
    PERFORM vectorlists._may_pack(i.row_table, i.list_table, true) FROM vectorlists.indexes i WHERE i.name = index_name;
    PERFORM vectorlists._lock(index_name, true);
    EXECUTE vectorlists._fill('LOCK TABLE {rows}, {list} IN SHARE ROW EXCLUSIVE MODE', f);
    UPDATE vectorlists.indexes i SET version = nextval('vectorlists.version_seq') WHERE i.name = index_name;
    PERFORM vectorlists._build(index_name);
    PERFORM vectorlists._create_functions(index_name);
END $$;

-- repack: pack the list of one key anew. Returns its number of members, or NULL if the index does not know the key.
CREATE FUNCTION repack(index_name name, key anyelement) RETURNS bigint LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb := vectorlists._facts(index_name); lst int;
BEGIN
    PERFORM vectorlists._may_pack(i.row_table, i.list_table, false) FROM vectorlists.indexes i WHERE i.name = index_name;
    PERFORM vectorlists._lock(index_name, true);
    EXECUTE vectorlists._fill($t$INSERT INTO {keys} (key, version)
        SELECT DISTINCT {source_key}, {version} FROM {source} WHERE {source_key} = $1::{key_type} ON CONFLICT (key) DO NOTHING$t$, f) USING key::text;
    EXECUTE vectorlists._fill('SELECT k.list FROM {keys} k WHERE k.key = $1::{key_type}', f) INTO lst USING key::text;
    RETURN CASE WHEN lst IS NOT NULL THEN vectorlists._repack(index_name, lst) END;
END $$;

/*
 * maintain: bring one index, or all of them, up to date: every waiting change is folded in, and lists with many changes are
 * packed anew. It never waits for a writer or for another maintain(). With auto_maintain on, writers do most of this as
 * they go; call maintain() from a scheduler now and then for the rest.
 */
CREATE FUNCTION maintain(index_name name DEFAULT NULL)
RETURNS TABLE (index name, lists_folded int, lists_repacked int) LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
#variable_conflict use_variable
DECLARE n name;
BEGIN
    IF index_name IS NOT NULL THEN
        PERFORM vectorlists._facts(index_name);     -- complains if there is no such index
    END IF;
    FOR n IN SELECT i.name FROM vectorlists.indexes i WHERE index_name IS NULL OR i.name = index_name ORDER BY i.name LOOP
        index := n;
        IF index_name IS NULL THEN                      -- one broken index must not keep the others from their upkeep
            BEGIN
                PERFORM vectorlists._facts(n);
                PERFORM vectorlists._may_pack(i.row_table, i.list_table, false) FROM vectorlists.indexes i WHERE i.name = n;
            EXCEPTION WHEN raise_exception THEN
                RAISE WARNING 'skipped index %: %', n, SQLERRM;
                CONTINUE;
            END;
        ELSE
            PERFORM vectorlists._may_pack(i.row_table, i.list_table, false) FROM vectorlists.indexes i WHERE i.name = n;
        END IF;
        SELECT u.folded, u.repacked INTO lists_folded, lists_repacked FROM vectorlists._upkeep(n, NULL, true) u;
        RETURN NEXT;
    END LOOP;
END $$;

/*
 * set_option: change a setting of an index.
 *   fold_after     fold a list's changes in once more than this many are waiting (default 100)
 *   repack_share   pack a list anew once its changes exceed this share of it, or 20,000 (default 0.2)
 *   auto_maintain  true: writers do both as they go; false: only maintain() does
 *   copy_upto      lists of at most this many members keep an 8-bit copy of their vectors; takes effect when a list is
 *                  packed anew, or for all of them with rebuild()
 */
CREATE FUNCTION set_option(index_name name, option text, value text) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    PERFORM vectorlists._facts(index_name);
    CASE option
        WHEN 'fold_after' THEN UPDATE vectorlists.indexes i SET fold_after = value::int WHERE i.name = index_name;
        WHEN 'repack_share' THEN UPDATE vectorlists.indexes i SET repack_share = value::real WHERE i.name = index_name;
        WHEN 'auto_maintain' THEN UPDATE vectorlists.indexes i SET auto_maintain = value::boolean WHERE i.name = index_name;
        WHEN 'copy_upto' THEN UPDATE vectorlists.indexes i SET copy_upto = value::int WHERE i.name = index_name;
        ELSE RAISE EXCEPTION 'vectorlists: unknown option %; known are fold_after, repack_share, auto_maintain, copy_upto', option;
    END CASE;
END $$;

/*
 * check: compare an index with the tables. Counts the members that a search could not find, and the entries that it could
 * wrongly return. Anything but 0 is a bug, or an index made with sync => false (whose searches check what they return).
 */
CREATE FUNCTION "check"(index_name name) RETURNS bigint LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE wrong bigint;
BEGIN
    EXECUTE vectorlists._fill($t$
        WITH held AS MATERIALIZED (
                 (SELECT l.key AS list, unnest({unpack}(l.ids, {entry})) AS id FROM {lists} l
                  UNION SELECT k.list, unnest({unpack}(k.added_ids, {entry})) FROM {keys} k
                  EXCEPT SELECT k.list, unnest({unpack}(k.removed, {id_bytes})) FROM {keys} k
                  EXCEPT SELECT c.list, c.id FROM {changes} c WHERE c.op = '-')
                 UNION SELECT c.list, c.id FROM {changes} c WHERE c.op <> '-'),
             members AS MATERIALIZED (
                 SELECT k.list, {source_id} AS id FROM {source} JOIN {keys} k ON k.key = {source_key} WHERE d.{vec} IS NOT NULL),
             unknown AS (SELECT count(*) AS n FROM {source} WHERE {source_key} IS NOT NULL AND d.{vec} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM {keys} k WHERE k.key = {source_key}))
        SELECT (SELECT u.n FROM unknown u)
             + (SELECT count(*) FROM (SELECT * FROM members EXCEPT SELECT * FROM held) a)
             + (SELECT count(*) FROM (SELECT h.list, h.id FROM held h JOIN {rows} d ON d.{id} = h.id WHERE d.{vec} IS NOT NULL EXCEPT SELECT * FROM members) b)$t$,
        vectorlists._facts(index_name)) INTO wrong;
    RETURN wrong;
END $$;

/*
 * moved: the share of members whose row is no longer at the address the index stored (from a sample of 1,000 chunks). Updates
 * move rows, and VACUUM FULL, CLUSTER and a restored dump move all of them. Searches stay right, but find such a row through
 * the id's index, which is slower. rebuild() stores the new addresses.
 */
CREATE FUNCTION moved(index_name name) RETURNS real LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE share real;
BEGIN
    EXECUTE vectorlists._fill($t$
        SELECT avg((substring(l.ids FROM ((u.n - 1) * {entry} + {id_bytes} + 1)::int FOR 6) <> tidsend(d.ctid))::int)
          FROM (SELECT l.ids FROM {lists} l WHERE l.chunk >= 0 ORDER BY random() LIMIT 1000) l
         CROSS JOIN LATERAL unnest({unpack}(l.ids, {entry})) WITH ORDINALITY u(id, n) JOIN {rows} d ON d.{id} = u.id$t$, vectorlists._facts(index_name)) INTO share;
    RETURN share;
END $$;

/*
 * grant_search: let a role search an index. The role also needs SELECT on the row table and the list table. It can then read
 * the index's own tables too, which hold every list's ids and rough codes of the vectors: see limit_lists().
 *
 * limit_lists: put row-level-security policies on the index's own tables, so that a role other than their owner reads and
 * searches only the lists whose key meets the condition, for example limit_lists('docs', 'key = current_user').
 */
CREATE FUNCTION limit_lists(index_name name, condition text) RETURNS void LANGUAGE plpgsql SET client_min_messages = warning SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    EXECUTE vectorlists._fill($t$
        DROP POLICY IF EXISTS vectorlists_own ON {keys}; DROP POLICY IF EXISTS vectorlists_own ON {lists};
        DROP POLICY IF EXISTS vectorlists_own ON {copy}; DROP POLICY IF EXISTS vectorlists_own ON {changes};
        CREATE POLICY vectorlists_own ON {lists} FOR SELECT USING (key IN (SELECT k.list FROM {keys} k));
        CREATE POLICY vectorlists_own ON {copy} FOR SELECT USING (list IN (SELECT k.list FROM {keys} k));
        CREATE POLICY vectorlists_own ON {changes} FOR SELECT USING (list IN (SELECT k.list FROM {keys} k));
        ALTER TABLE {keys} ENABLE ROW LEVEL SECURITY; ALTER TABLE {lists} ENABLE ROW LEVEL SECURITY;
        ALTER TABLE {copy} ENABLE ROW LEVEL SECURITY; ALTER TABLE {changes} ENABLE ROW LEVEL SECURITY;$t$, vectorlists._facts(index_name));
    EXECUTE vectorlists._fill('CREATE POLICY vectorlists_own ON {keys} FOR SELECT USING (', vectorlists._facts(index_name)) || condition || ')';
END $$;

CREATE FUNCTION grant_search(index_name name, role name) RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    EXECUTE format('GRANT USAGE ON SCHEMA vectorlists TO %I', role);
    EXECUTE format('GRANT SELECT ON vectorlists.indexes TO %I', role);
    EXECUTE vectorlists._fill(format('GRANT SELECT ON {keys}, {lists}, {copy}, {changes} TO %I', role), vectorlists._facts(index_name));
END $$;

-- info: one line per index
CREATE FUNCTION _stats(index_name name, OUT lists bigint, OUT members bigint, OUT folded bigint, OUT waiting bigint, OUT bytes bigint)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE f jsonb;
BEGIN
    BEGIN
        f := vectorlists._facts(index_name);
    EXCEPTION WHEN raise_exception THEN      -- its table or a column is gone: no numbers
        RETURN;
    END;
    EXECUTE vectorlists._fill($t$
        SELECT count(*), coalesce(sum(k.packed), 0), coalesce(sum(k.added + octet_length(k.removed) / {id_bytes}), 0), (SELECT count(*) FROM {changes}),
               pg_total_relation_size('{keys}') + pg_total_relation_size('{lists}') + pg_total_relation_size('{copy}')
               + pg_total_relation_size('{changes}') + pg_total_relation_size('{codes}') FROM {keys} k$t$, f)
      INTO lists, members, folded, waiting, bytes;
END $$;

CREATE VIEW info AS
SELECT i.name, i.row_table, i.list_table, i.key_column, i.metric, i.dims, i.code_bits, i.groups, i.synced, i.auto_maintain, i.copy_upto,
       s.lists, s.members, s.folded, s.waiting, pg_catalog.pg_size_pretty(s.bytes) AS size
  FROM vectorlists.indexes i, LATERAL vectorlists._stats(i.name) s;
