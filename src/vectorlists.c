/*
 * vectorlists: nearest-neighbour search inside stored lists of rows, for PostgreSQL with pgvector.
 *
 * A list is the set of rows that share a key: the documents a user may read, the reviews of one movie. Each list is stored
 * packed, as ordinary table rows ("chunks") of up to one page. The members of a list are sorted by group: the nearest of K
 * centres (k-means over the table). A chunk holds, for each member, its id with the address of its row, and its code, in
 * blocks of 32 members:
 *
 *     codes  one bit per dimension of z = the member's vector minus the table's mean vector, rotated at random: 1 where z is
 *            positive.
 *            Stored by byte: the first 32 bytes of a block are byte 0 of the 32 members' codes, the next 32 bytes
 *            byte 1, and so on. Bit 0x80 of byte j is dimension 8j, bit 0x01 dimension 8j + 7.
 *            Vectors of few dimensions get a longer code: z is filled up with zeros to a power of two before the rotation.
 *     A, B   two float4 per member: |z|^2 and |z|^2 / |z|_1. For inner product A serves the error bound only: the
 *            estimate leaves it out
 *     P      one uint16 per member: the number of 1 bits in its code
 *
 * Numbers inside codes are little-endian; ids, addresses and directories are big-endian, as int4send and tidsend write them.
 *
 * A search takes the groups nearest the question until they hold enough of the list's members, estimates the distance of
 * each member of those groups from its code, keeps the best estimates, and then fetches those rows and ranks them by
 * pgvector's own distance, nearest estimate first, until no remaining estimate can beat the k-th row found.
 *
 * What is borrowed, and from where (written from the papers; no code was taken from another implementation):
 *   - the 1-bit code, its distance estimate and its error bound, and the longer code by filling up with zeros before the
 *     random rotation: RaBitQ, Gao and Long, SIGMOD 2024. How to rotate vectors whose length is no power of two: the
 *     documentation of its authors' library
 *   - the memory layout and the byte shuffle that scan 32 codes at once: "fast scan", Andre, Kermarrec and Le Scouarnec,
 *     VLDB 2015
 *   - the choice of the group for a member's second copy: SOAR, Sun et al., NeurIPS 2023
 */
#include "postgres.h"

#include <float.h>
#include <math.h>

#include "access/detoast.h"
#include "access/genam.h"
#include "access/heapam.h"
#include "access/htup_details.h"
#include "access/relscan.h"
#include "access/stratnum.h"
#include "access/table.h"
#include "access/tableam.h"
#include "access/xact.h"
#include "catalog/pg_am.h"
#include "catalog/pg_language.h"
#include "catalog/namespace.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "executor/spi.h"
#include "executor/tuptable.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "port/pg_bswap.h"
#include "storage/buf_internals.h"
#include "storage/bufmgr.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/float.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/regproc.h"
#include "utils/rel.h"
#include "utils/rls.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"
#include "utils/uuid.h"
#if PG_VERSION_NUM >= 160000
#include "varatt.h"
#endif

#if defined(__x86_64__) && (defined(__GNUC__) || defined(__clang__))
#include <immintrin.h>
#define HAVE_X86 1
#endif

PG_MODULE_MAGIC;

#define METRIC_L2		0
#define METRIC_COSINE	1
#define METRIC_IP		2

#define BLOCK			32
#define MAX_DIMS		16000
#define MAX_KEEP		10000000
#define MAX_MEMBERS		1000000000
#define GROUPS_MAGIC	0x504c4732	/* "PLG2" */
#define CODES_MAGIC		0x504c4332	/* "PLC2" */

/* ---------------------------------------------------------------------------------------------------------------
 * Numbers
 * --------------------------------------------------------------------------------------------------------------- */

/* ---------------------------------------------------------------------------------------------------------------
 * Little-endian numbers
 * --------------------------------------------------------------------------------------------------------------- */
static inline float4
get_f4(const unsigned char *p)
{
	uint32		x;
	float4		f;

	memcpy(&x, p, 4);
#ifdef WORDS_BIGENDIAN
	x = pg_bswap32(x);
#endif
	memcpy(&f, &x, 4);
	return f;
}

static inline void
put_f4(unsigned char *p, float4 f)
{
	uint32		x;

	memcpy(&x, &f, 4);
#ifdef WORDS_BIGENDIAN
	x = pg_bswap32(x);
#endif
	memcpy(p, &x, 4);
}

static inline uint32
get_u32(const unsigned char *p)
{
	uint32		x;

	memcpy(&x, p, 4);
#ifdef WORDS_BIGENDIAN
	x = pg_bswap32(x);
#endif
	return x;
}

static inline void
put_u32(unsigned char *p, uint32 x)
{
#ifdef WORDS_BIGENDIAN
	x = pg_bswap32(x);
#endif
	memcpy(p, &x, 4);
}

static inline uint16
get_u16(const unsigned char *p)
{
	return (uint16) (p[0] | (p[1] << 8));
}

/* big-endian, as int4send writes it */
static inline uint32
get_be32(const unsigned char *p)
{
	uint32		x;

	memcpy(&x, p, 4);
	return pg_ntoh32(x);
}

/* ---------------------------------------------------------------------------------------------------------------
 * Arguments
 * --------------------------------------------------------------------------------------------------------------- */

/* ---------------------------------------------------------------------------------------------------------------
 * Arguments
 * --------------------------------------------------------------------------------------------------------------- */
static const float4 *
real_array(ArrayType *a, int *dims, const char *what)
{
	if (ARR_NDIM(a) != 1 || ARR_ELEMTYPE(a) != FLOAT4OID || ARR_HASNULL(a))
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("vectorlists: %s must be a one-dimensional real[] without nulls", what)));
	*dims = ARR_DIMS(a)[0];
	if (*dims < 1 || *dims > MAX_DIMS)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("vectorlists: %s has %d dimensions, allowed are 1 to %d", what, *dims, MAX_DIMS)));
	return (const float4 *) ARR_DATA_PTR(a);
}

static void
check_metric(int metric)
{
	if (metric != METRIC_L2 && metric != METRIC_COSINE && metric != METRIC_IP)
		ereport(ERROR,
				(errcode(ERRCODE_INVALID_PARAMETER_VALUE),
				 errmsg("vectorlists: unknown metric %d", metric)));
}

/* 1 / |v| for the cosine metric (1 for a zero vector), and 1 for the other metrics */
static double
scale_for(const float4 *v, int d, int metric)
{
	double		s = 0;
	int			i;

	if (metric != METRIC_COSINE)
		return 1;
	for (i = 0; i < d; i++)
		s += (double) v[i] * v[i];
	return s > 0 ? 1 / sqrt(s) : 1;
}

/* ---------------------------------------------------------------------------------------------------------------
 * Codes
 * --------------------------------------------------------------------------------------------------------------- */

#define MAX_BITS		4096	/* the longest lengthened code */
/* Is this a length a code of d dimensions can have? 0: as many bits as dimensions; else a power of two. */
#define BITS_OK(bits, d) ((bits) == 0 || ((bits) >= (d) && (bits) >= 8 && (bits) <= MAX_BITS && ((bits) & ((bits) - 1)) == 0))
#define CODE_DIMS(bits, d) ((bits) ? (bits) : (d))
#define CODE_BYTES(bits, d) ((CODE_DIMS(bits, d) + 7) / 8)

/* Sums and differences: the Walsh-Hadamard transform of m numbers, a power of two, without its scale 1 / sqrt(m). */
static void
hadamard(float *x, int m)
{
	int			h, i, j;

	for (i = 0; i + 4 <= m; i += 4)		/* the first two steps in one, then ever longer runs */
	{
		float		a = x[i] + x[i + 1], b = x[i] - x[i + 1], c = x[i + 2] + x[i + 3], e = x[i + 2] - x[i + 3];

		x[i] = a + c;
		x[i + 1] = b + e;
		x[i + 2] = a - c;
		x[i + 3] = b - e;
	}
	for (h = m >= 4 ? 4 : 1; h < m; h *= 2)
		for (i = 0; i < m; i += 2 * h)
		{
			float	   *restrict a = x + i, *restrict b = x + i + h;

			for (j = 0; j < h; j++)
			{
				float		u = a[j], v = b[j];

				a[j] = u + v;
				b[j] = u - v;
			}
		}
}

/*
 * z, d numbers, filled up with zeros to m numbers and rotated into out. Always the same rotation; it keeps lengths and inner
 * products. The error bound of the codes needs it: without one, a few large dimensions make the estimates much worse than the
 * bound says.
 *   m a power of two: three times random signs and a Hadamard transform.
 *   Any other m: four times random signs, a Hadamard transform of the first or (every other time) the last p numbers, p the
 *   largest power of two below m, and sums and differences of the two halves of all numbers.
 */
static void
rotate(const float *z, int d, int m, float *out)
{
	uint64		seed = 0, bits = 0;
	int			round, rounds, i, p = 1, half = m / 2;
	float		unit;

	while (2 * p <= m)
		p *= 2;
	rounds = p == m ? 3 : 4;
	memcpy(out, z, sizeof(float) * d);
	memset(out + d, 0, sizeof(float) * (m - d));
	unit = (float) (1 / sqrt((double) p));
	for (round = 0; round < rounds; round++)
	{
		float	   *part = out + (round % 2 ? m - p : 0);

		for (i = 0; i < m; i++)
		{
			if (i % 64 == 0)		/* 64 signs at a time, from splitmix64 */
			{
				bits = (seed += UINT64CONST(0x9E3779B97F4A7C15));
				bits = (bits ^ (bits >> 30)) * UINT64CONST(0xBF58476D1CE4E5B9);
				bits = (bits ^ (bits >> 27)) * UINT64CONST(0x94D049BB133111EB);
				bits ^= bits >> 31;
			}
			if ((bits >> (i % 64)) & 1)
				out[i] = -out[i];
		}
		hadamard(part, p);
		for (i = 0; i < p; i++)
			part[i] *= unit;
		if (p < m)
			for (i = 0; i < half; i++)
			{
				float		u = out[i], v = out[i + half];

				out[i] = (u + v) * (float) M_SQRT1_2;
				out[i + half] = (u - v) * (float) M_SQRT1_2;
			}
	}
}

/*
 * One member: its code (CODE_BYTES), then A, B and P, into out[]: w + 10 bytes.
 */
static void
code_member(const float *v, double scale, const float *centre, int d, int bits, unsigned char *out)
{
	int			w = CODE_BYTES(bits, d), i, pc = 0;
	double		n1 = 0, n2 = 0;
	float		from_centre[MAX_DIMS], rotated[Max(MAX_DIMS, MAX_BITS)];

	memset(out, 0, w + 10);
	from_centre[0] = 0;
	for (i = 0; i < d; i++)
		from_centre[i] = (float) (v[i] * scale - centre[i]);
	rotate(from_centre, d, CODE_DIMS(bits, d), rotated);
	for (i = 0; i < CODE_DIMS(bits, d); i++)
	{
		double		z = rotated[i];

		n1 += fabs(z);
		n2 += z * z;
		if (z > 0)
		{
			out[i / 8] |= 0x80 >> (i % 8);
			pc++;
		}
	}
	put_f4(out + w, (float4) n2);
	put_f4(out + w + 4, n1 > 0 ? (float4) (n2 / n1) : 0);
	out[w + 8] = pc & 0xff;
	out[w + 9] = pc >> 8;
}

/* Put a coded member at place m of a zeroed block; e NULL: an empty place, whose estimate is never small. */
static void
put_member(unsigned char *blk, int m, int w, const unsigned char *e)
{
	int			j;

	if (e == NULL)
	{
		put_f4(blk + BLOCK * w + 4 * m, FLT_MAX);
		return;
	}
	for (j = 0; j < w; j++)
		blk[j * BLOCK + m] = e[j];
	memcpy(blk + BLOCK * w + 4 * m, e + w, 4);
	memcpy(blk + BLOCK * w + 4 * BLOCK + 4 * m, e + w + 4, 4);
	memcpy(blk + BLOCK * w + 8 * BLOCK + 2 * m, e + w + 8, 2);
}

/* pack(code bytea ORDER BY ...) returns bytea: members in blocks of 32, the last block padded */
typedef struct PackState
{
	StringInfoData buf;
	int			w;				/* bytes of one code */
	int			n;
} PackState;

PG_FUNCTION_INFO_V1(vectorlists_pack_step);
Datum
vectorlists_pack_step(PG_FUNCTION_ARGS)
{
	MemoryContext agg, old;
	PackState  *s;
	bytea	   *e;

	if (!AggCheckCallContext(fcinfo, &agg))
		elog(ERROR, "vectorlists: pack_step called outside an aggregate");
	if (PG_ARGISNULL(1))
		PG_RETURN_POINTER(PG_ARGISNULL(0) ? NULL : PG_GETARG_POINTER(0));
	e = PG_GETARG_BYTEA_PP(1);
	if (VARSIZE_ANY_EXHDR(e) < 11)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: pack() takes codes made by _code()")));
	if (PG_ARGISNULL(0))
	{
		old = MemoryContextSwitchTo(agg);
		s = (PackState *) palloc0(sizeof(PackState));
		initStringInfo(&s->buf);
		s->w = VARSIZE_ANY_EXHDR(e) - 10;
		MemoryContextSwitchTo(old);
	}
	else
		s = (PackState *) PG_GETARG_POINTER(0);
	if (VARSIZE_ANY_EXHDR(e) != s->w + 10)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: members of one chunk must have codes of one length")));
	old = MemoryContextSwitchTo(agg);
	appendBinaryStringInfo(&s->buf, VARDATA_ANY(e), s->w + 10);
	MemoryContextSwitchTo(old);
	s->n++;
	PG_RETURN_POINTER(s);
}

PG_FUNCTION_INFO_V1(vectorlists_pack_final);
Datum
vectorlists_pack_final(PG_FUNCTION_ARGS)
{
	PackState  *s;
	int			w, nb, i;
	Size		bb, len;
	bytea	   *out;

	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	s = (PackState *) PG_GETARG_POINTER(0);
	w = s->w;
	nb = (s->n + BLOCK - 1) / BLOCK;
	bb = (Size) BLOCK * (w + 10);
	len = (Size) nb * bb;
	out = (bytea *) palloc0(VARHDRSZ + len);
	SET_VARSIZE(out, VARHDRSZ + len);
	for (i = 0; i < nb * BLOCK; i++)
		put_member((unsigned char *) VARDATA(out) + (i / BLOCK) * bb, i % BLOCK, w,
				   i < s->n ? (const unsigned char *) s->buf.data + (Size) i * (w + 10) : NULL);
	PG_RETURN_BYTEA_P(out);
}

/* ---------------------------------------------------------------------------------------------------------------
 * The scan
 * --------------------------------------------------------------------------------------------------------------- */

/* A pool of members with the smallest estimates so far. */
typedef struct TopState
{
	int			r;				/* members to keep */
	int			n;				/* members held */
	int			cap;			/* room for this many; grows up to 2 r */
	int			idw;			/* bytes per entry: id and address */
	int			w;				/* bytes per code */
	float4		c1, c2, c3;
	unsigned char *lut;			/* w * 32 bytes, 32-byte aligned */
	float4	   *est;
	char	   *ids;
	int			d;				/* > 0: also keep each member's error scale, sqrt(B^2 d - A) */
	float4	   *sc;
	float4		xn2;
	int			metric;
	bool		no_a;			/* inner product: the estimate is -2 <z, q>, without A */
	bool		full;			/* the pool has been cut to the r best once: thr is valid */
	float4		thr;			/* when full: only estimates below this can still be among the r best */
	/* A search in two lists at once: see scan_pair() */
	struct Pair *pair;
	const bool *match;			/* per member of the codes being scanned: is it in the other list too? NULL: all count */
	const unsigned char *match_ids; /* the id of the member match[0] stands for */
	unsigned char *copy_to;		/* set: do not scan, copy the ids of the marked blocks here */
	const int64 *slot;			/* per block of the list: its place in copy_to */
	const struct IdSet *skip;	/* members that must not take a place in the pool: see passed_over(). NULL: none */
	const unsigned char *tail;	/* the ids packed since the list was: the newest copy of a member is the one that counts */
} TopState;

static bool passed_over(const TopState *s, const unsigned char *id);

/* Below this estimate a member may still be among the r best. */
#define POOL_THR(s) ((s)->full ? (s)->thr : FLT_MAX)

/* The longest code the AVX2 loop takes: its counters are 16 bits wide (4,368 dimensions). */
#define AVX2_BYTES 546

typedef void (*scan_fn) (TopState *s, int n, const unsigned char *ip, const unsigned char *blocks);

static scan_fn scan_chunk;

static inline void
copy_id(char *dst, const char *src, int idw)
{
	/* sizes known to the compiler: these run once per member kept */
	if (idw == 10)
		memcpy(dst, src, 10);
	else if (idw == 14)
		memcpy(dst, src, 14);
	else
		memcpy(dst, src, idw);
}

/* The k-th smallest (from 0) of n numbers, which are reordered: quickselect, Hoare partition, median-of-three pivot. */
static float4
kth_smallest(float4 *v, int n, int k)
{
	int			lo = 0, hi = n - 1;

#define SWAPF(i, j) do { float4 t_ = v[i]; v[i] = v[j]; v[j] = t_; } while (0)
	while (lo < hi)
	{
		int			mid = lo + (hi - lo) / 2, a, b;
		float4		p;

		if (v[mid] < v[lo]) SWAPF(mid, lo);
		if (v[hi] < v[lo]) SWAPF(hi, lo);
		if (v[hi] < v[mid]) SWAPF(hi, mid);
		p = v[mid];
		a = lo;
		b = hi;
		while (a <= b)
		{
			while (v[a] < p) a++;
			while (v[b] > p) b--;
			if (a <= b)
			{
				SWAPF(a, b);
				a++;
				b--;
			}
		}
		if (k <= b)
			hi = b;
		else if (k >= a)
			lo = a;
		else
			break;
	}
#undef SWAPF
	return v[k];
}

/*
 * Cut the pool to its r smallest estimates and set the threshold to the largest of them. The r-th smallest is found on a
 * copy of the numbers alone; then one pass moves the entries that stay to the front (among equals at the threshold, the
 * first ones).
 */
static void
pool_cut(TopState *s)
{
	int			i, j = 0, ties;
	float4		t;
	float4	   *v;

	if (s->n <= s->r)
		return;
	v = (float4 *) palloc(sizeof(float4) * s->n);
	memcpy(v, s->est, sizeof(float4) * s->n);
	t = kth_smallest(v, s->n, s->r - 1);
	pfree(v);
	for (i = 0, ties = s->r; i < s->n; i++)
		ties -= s->est[i] < t;
	for (i = 0; i < s->n; i++)
	{
		if (!(s->est[i] < t || (s->est[i] == t && ties-- > 0)))
			continue;			/* not-a-number is dropped too, so at most r stay */
		if (i != j)
		{
			s->est[j] = s->est[i];
			if (s->sc)
				s->sc[j] = s->sc[i];
			copy_id(s->ids + (Size) j * s->idw, s->ids + (Size) i * s->idw, s->idw);
		}
		j++;
	}
	s->n = j;
	s->thr = t;
	s->full = true;
}

/* Put a member with its estimate into the pool if it may be among the r smallest so far. */
static void
keep(TopState *s, const unsigned char *id, float4 e, const unsigned char *blk, int m)
{
	float4		sc = 0;
	int			lim = Max(2 * s->r, 64);

	if (e >= POOL_THR(s) || (s->match && !s->match[(id - s->match_ids) / s->idw]) || (s->skip && passed_over(s, id)))
		return;
	if (s->d > 0)
	{
		float4		a = get_f4(blk + BLOCK * s->w + 4 * m), b = get_f4(blk + BLOCK * s->w + 4 * BLOCK + 4 * m);
		float4		v = b * b * (float4) s->d - a;

		sc = v > 0 ? sqrtf(v) : 0;
	}
	if (s->n == lim)
		pool_cut(s);
	if (s->n == s->cap)
	{
		s->cap = Min(lim, s->cap * 2);
		s->est = (float4 *) repalloc_huge(s->est, sizeof(float4) * (Size) s->cap);
		s->ids = (char *) repalloc_huge(s->ids, (Size) s->idw * s->cap);
		if (s->sc)
			s->sc = (float4 *) repalloc_huge(s->sc, sizeof(float4) * (Size) s->cap);
	}
	s->est[s->n] = e;
	if (s->sc)
		s->sc[s->n] = sc;
	copy_id(s->ids + (Size) s->n * s->idw, (const char *) id, s->idw);
	s->n++;
}

/* The estimate of member m of a block, from its dot = sum of u over its set bits. Same order of operations everywhere. */
static inline float4
estimate(const TopState *s, const unsigned char *blk, int m, int dot)
{
	float4		a = get_f4(blk + BLOCK * s->w + 4 * m);
	float4		b = get_f4(blk + BLOCK * s->w + 4 * BLOCK + 4 * m);
	float4		p = (float4) get_u16(blk + BLOCK * s->w + 8 * BLOCK + 2 * m);
	float4		t = s->c1 - s->c2 * p;

	if (s->no_a && a < FLT_MAX)	/* FLT_MAX marks an empty place, which stays last */
		a = 0;
	t = t - s->c3 * (float4) dot;
	return a + b * t;
}

static void
scan_plain(TopState *s, int n, const unsigned char *ip, const unsigned char *blocks)
{
	const int	w = s->w;
	const Size	bb = (Size) BLOCK * (w + 10);
	int			b, m, j;

	for (b = 0; b * BLOCK < n; b++)
	{
		const unsigned char *blk = blocks + b * bb;
		int			cnt = Min(BLOCK, n - b * BLOCK);

		for (m = 0; m < cnt; m++)
		{
			int			dot = 0;
			float4		e;

			for (j = 0; j < w; j++)
			{
				unsigned char v = blk[j * BLOCK + m];

				dot += s->lut[j * 32 + (v >> 4)] + s->lut[j * 32 + 16 + (v & 15)];
			}
			e = estimate(s, blk, m, dot);
			if (e < POOL_THR(s))
				keep(s, ip + (Size) (b * BLOCK + m) * s->idw, e, blk, m);
		}
	}
}

#ifdef HAVE_X86
/*
 * 32 members at once: each code byte of the 32 members is one 32-byte load, its two half bytes pick from the question's
 * two tables with a byte shuffle, and the sums go into 16-bit counters (even members and odd members apart). Then the
 * estimates of 8 members at a time, and only those below the threshold are kept. Codes of up to 4,368 dimensions fit
 * the 16-bit counters; longer ones use scan_plain.
 */
__attribute__((target("avx2")))
static void
scan_avx2(TopState *s, int n, const unsigned char *ip, const unsigned char *blocks)
{
	const int	w = s->w;
	const Size	bb = (Size) BLOCK * (w + 10);
	const __m256i low = _mm256_set1_epi8(15), byte = _mm256_set1_epi16(0xff);
	const __m256 c1 = _mm256_set1_ps(s->c1), c2 = _mm256_set1_ps(s->c2), c3 = _mm256_set1_ps(s->c3);
	const __m256 a_from = _mm256_set1_ps(s->no_a ? FLT_MAX : -FLT_MAX); /* A counts from here on: see estimate() */
	int			b, j, g;

	for (b = 0; b * BLOCK < n; b++)
	{
		const unsigned char *blk = blocks + b * bb;
		__m256i		even = _mm256_setzero_si256(), odd = _mm256_setzero_si256(), lo16, hi16;
		__m128i		part[4];

		for (j = 0; j < w; j++)
		{
			__m256i		x = _mm256_loadu_si256((const __m256i *) (blk + j * BLOCK));
			__m256i		th = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *) (s->lut + j * 32)));
			__m256i		tl = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *) (s->lut + j * 32 + 16)));
			__m256i		sum = _mm256_add_epi8(_mm256_shuffle_epi8(th, _mm256_and_si256(_mm256_srli_epi16(x, 4), low)),
											  _mm256_shuffle_epi8(tl, _mm256_and_si256(x, low)));

			even = _mm256_add_epi16(even, _mm256_and_si256(sum, byte));
			odd = _mm256_add_epi16(odd, _mm256_srli_epi16(sum, 8));
		}
		/* back into member order: members 0-7, 8-15, 16-23, 24-31 */
		lo16 = _mm256_unpacklo_epi16(even, odd);
		hi16 = _mm256_unpackhi_epi16(even, odd);
		part[0] = _mm256_castsi256_si128(lo16);
		part[1] = _mm256_castsi256_si128(hi16);
		part[2] = _mm256_extracti128_si256(lo16, 1);
		part[3] = _mm256_extracti128_si256(hi16, 1);
		for (g = 0; g < 4; g++)
		{
			int			base = b * BLOCK + g * 8, mask;
			__m256		dot, a, bv, p, t, e;
			float4		es[8];

			if (base >= n)
				break;
			dot = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(part[g]));
			a = _mm256_loadu_ps((const float *) (blk + BLOCK * w + 32 * g));
			a = _mm256_and_ps(a, _mm256_cmp_ps(a, a_from, _CMP_GE_OQ));
			bv = _mm256_loadu_ps((const float *) (blk + BLOCK * w + 4 * BLOCK + 32 * g));
			p = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(_mm_loadu_si128((const __m128i *) (blk + BLOCK * w + 8 * BLOCK + 16 * g))));
			t = _mm256_sub_ps(c1, _mm256_mul_ps(c2, p));
			t = _mm256_sub_ps(t, _mm256_mul_ps(c3, dot));
			e = _mm256_add_ps(a, _mm256_mul_ps(bv, t));
			mask = s->full ? _mm256_movemask_ps(_mm256_cmp_ps(e, _mm256_set1_ps(s->thr), _CMP_LT_OQ)) : 0xff;
			if (n - base < 8)
				mask &= (1 << (n - base)) - 1;
			if (!mask)
				continue;
			_mm256_storeu_ps(es, e);
			while (mask)
			{
				int			k = __builtin_ctz(mask);

				mask &= mask - 1;
				if (es[k] < POOL_THR(s))
					keep(s, ip + (Size) (base + k) * s->idw, es[k], blk, 8 * g + k);
			}
		}
	}
}

__attribute__((target("avx2")))
static void
estimate_all_avx2(const TopState *s, int n, const unsigned char *blocks, float4 *out)
{
	const int	w = s->w;
	const Size	bb = (Size) BLOCK * (w + 10);
	const __m256i low = _mm256_set1_epi8(15), byte = _mm256_set1_epi16(0xff);
	const __m256 c1 = _mm256_set1_ps(s->c1), c2 = _mm256_set1_ps(s->c2), c3 = _mm256_set1_ps(s->c3);
	int			b, j, g;

	for (b = 0; b * BLOCK < n; b++)
	{
		const unsigned char *blk = blocks + b * bb;
		__m256i		even = _mm256_setzero_si256(), odd = _mm256_setzero_si256(), lo16, hi16;
		__m128i		part[4];

		for (j = 0; j < w; j++)
		{
			__m256i		x = _mm256_loadu_si256((const __m256i *) (blk + j * BLOCK));
			__m256i		th = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *) (s->lut + j * 32)));
			__m256i		tl = _mm256_broadcastsi128_si256(_mm_loadu_si128((const __m128i *) (s->lut + j * 32 + 16)));
			__m256i		sum = _mm256_add_epi8(_mm256_shuffle_epi8(th, _mm256_and_si256(_mm256_srli_epi16(x, 4), low)),
											  _mm256_shuffle_epi8(tl, _mm256_and_si256(x, low)));

			even = _mm256_add_epi16(even, _mm256_and_si256(sum, byte));
			odd = _mm256_add_epi16(odd, _mm256_srli_epi16(sum, 8));
		}
		lo16 = _mm256_unpacklo_epi16(even, odd);
		hi16 = _mm256_unpackhi_epi16(even, odd);
		part[0] = _mm256_castsi256_si128(lo16);
		part[1] = _mm256_castsi256_si128(hi16);
		part[2] = _mm256_extracti128_si256(lo16, 1);
		part[3] = _mm256_extracti128_si256(hi16, 1);
		for (g = 0; g < 4; g++)
		{
			__m256		dot = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(part[g]));
			__m256		a = _mm256_loadu_ps((const float *) (blk + BLOCK * w + 32 * g));
			__m256		bv = _mm256_loadu_ps((const float *) (blk + BLOCK * w + 4 * BLOCK + 32 * g));
			__m256		p = _mm256_cvtepi32_ps(_mm256_cvtepu16_epi32(_mm_loadu_si128((const __m128i *) (blk + BLOCK * w + 8 * BLOCK + 16 * g))));
			__m256		t = _mm256_sub_ps(c1, _mm256_mul_ps(c2, p));
			float4		es[8];
			int			k;

			t = _mm256_sub_ps(t, _mm256_mul_ps(c3, dot));
			_mm256_storeu_ps(es, _mm256_add_ps(a, _mm256_mul_ps(bv, t)));
			for (k = 0; k < 8 && b * BLOCK + g * 8 + k < n; k++)
				out[b * BLOCK + g * 8 + k] = es[k];
		}
	}
}

#endif

void		_PG_init(void);

static scan_fn
best_scan(void)
{
#ifdef HAVE_X86
	__builtin_cpu_init();
	if (__builtin_cpu_supports("avx2"))
		return scan_avx2;
#endif
	return scan_plain;
}

void
_PG_init(void)
{
	scan_chunk = best_scan();
}

/* _force_cpu(level int) returns boolean: 0 the plain loop, 1 the best this processor has. For tests. */
PG_FUNCTION_INFO_V1(vectorlists_force_cpu);
Datum
vectorlists_force_cpu(PG_FUNCTION_ARGS)
{
	scan_chunk = PG_GETARG_INT32(0) <= 0 ? scan_plain : best_scan();
	PG_RETURN_BOOL(true);
}

/* cpu() returns text: which inner loop this server uses */
PG_FUNCTION_INFO_V1(vectorlists_cpu);
Datum
vectorlists_cpu(PG_FUNCTION_ARGS)
{
#ifdef HAVE_X86
	if (scan_chunk == scan_avx2)
		PG_RETURN_TEXT_P(cstring_to_text("x86-64 with AVX2"));
#endif
	PG_RETURN_TEXT_P(cstring_to_text("generic"));
}

/* Check one chunk; returns its number of members. */
static int
chunk_members(bytea *ids, bytea *blocks, int idw, int w)
{
	Size		n = VARSIZE_ANY_EXHDR(ids) / idw;

	if (VARSIZE_ANY_EXHDR(ids) != n * idw || VARSIZE_ANY_EXHDR(blocks) != (n + BLOCK - 1) / BLOCK * BLOCK * (Size) (w + 10))
		ereport(ERROR,
				(errcode(ERRCODE_DATA_CORRUPTED),
				 errmsg("vectorlists: a chunk's ids and codes do not match"),
				 errdetail("%zu bytes of %d-byte ids, %zu bytes of codes of %d bytes.", VARSIZE_ANY_EXHDR(ids), idw, VARSIZE_ANY_EXHDR(blocks), w)));
	return (int) n;
}

/*
 * Every member's estimate, in order, into out[]: the scan without the heap, for ranking group centres.
 */
static void
estimate_all(const TopState *s, int n, const unsigned char *blocks, float4 *out)
{
	const int	w = s->w;
	const Size	bb = (Size) BLOCK * (w + 10);
	int			b, m, j;

#ifdef HAVE_X86
	if (scan_chunk == scan_avx2 && w <= AVX2_BYTES)
	{
		estimate_all_avx2(s, n, blocks, out);
		return;
	}
#endif
	for (b = 0; b * BLOCK < n; b++)
	{
		const unsigned char *blk = blocks + b * bb;

		for (m = 0; m < BLOCK && b * BLOCK + m < n; m++)
		{
			int			dot = 0;

			for (j = 0; j < w; j++)
			{
				unsigned char v = blk[j * BLOCK + m];

				dot += s->lut[j * 32 + (v >> 4)] + s->lut[j * 32 + 16 + (v & 15)];
			}
			out[b * BLOCK + m] = estimate(s, blk, m, dot);
		}
	}
}

static ArrayType *
id_array(Datum *el, int n, int idw)
{
	if (idw == 4)
		return construct_array(el, n, INT4OID, 4, true, TYPALIGN_INT);
	if (idw == 8)
		return construct_array(el, n, INT8OID, 8, FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);
	return construct_array(el, n, UUIDOID, UUID_LEN, false, TYPALIGN_CHAR);
}

/* ---------------------------------------------------------------------------------------------------------------
 * Dot products
 * --------------------------------------------------------------------------------------------------------------- */

typedef float (*dot_fn) (const float *a, const float *b, int d);

static float
dot_plain(const float *a, const float *b, int d)
{
	float		s0 = 0, s1 = 0, s2 = 0, s3 = 0;
	int			i;

	for (i = 0; i + 4 <= d; i += 4)
	{
		s0 += a[i] * b[i];
		s1 += a[i + 1] * b[i + 1];
		s2 += a[i + 2] * b[i + 2];
		s3 += a[i + 3] * b[i + 3];
	}
	for (; i < d; i++)
		s0 += a[i] * b[i];
	return (s0 + s1) + (s2 + s3);
}

#ifdef HAVE_X86
__attribute__((target("avx2,fma")))
static float
dot_avx2(const float *a, const float *b, int d)
{
	__m256		s0 = _mm256_setzero_ps(), s1 = _mm256_setzero_ps();
	float		t[8], r = 0;
	int			i;

	for (i = 0; i + 16 <= d; i += 16)
	{
		s0 = _mm256_fmadd_ps(_mm256_loadu_ps(a + i), _mm256_loadu_ps(b + i), s0);
		s1 = _mm256_fmadd_ps(_mm256_loadu_ps(a + i + 8), _mm256_loadu_ps(b + i + 8), s1);
	}
	_mm256_storeu_ps(t, _mm256_add_ps(s0, s1));
	for (; i < d; i++)
		r += a[i] * b[i];
	return r + ((t[0] + t[1]) + (t[2] + t[3])) + ((t[4] + t[5]) + (t[6] + t[7]));
}

#endif

static dot_fn
best_dot(void)
{
#ifdef HAVE_X86
	__builtin_cpu_init();
	if (__builtin_cpu_supports("avx2") && __builtin_cpu_supports("fma"))
		return dot_avx2;
#endif
	return dot_plain;
}

/* ---------------------------------------------------------------------------------------------------------------
 * Groups: k-means over a sample of the table
 * --------------------------------------------------------------------------------------------------------------- */

/*
 * What a table's groups consist of, as stored in the catalog (little-endian):
 *   centres      magic, k, d, s, metric + 256 * bits (see BITS_OK); s + 1 offsets; k * d floats, the centres sorted by super group; s * d floats, the
 *                super groups' centres; d floats, the mean vector. Read when rows are assigned to groups.
 *   group_codes  magic, k, d, metric + 256 * bits; d floats, the mean vector; d floats, the mean of the centres; the centres' 1-bit
 *                codes in blocks of 32. All that a search needs: about 60 bytes per group at 384 dimensions.
 */
typedef struct Groups
{
	int			k, d, s, metric, bits;
	uint32	   *off;			/* s + 1: the first centre of each super group */
	float	   *c;				/* k * d */
	float	   *sc;				/* s * d */
	float	   *half2;			/* l2 only: |c|^2 / 2 per centre, then per super group */
	float	   *mean;			/* d */
} Groups;

typedef struct GroupCodes
{
	int			k, d, metric, bits, w;
	float	   *mean;			/* d: the table's mean vector, which the members' codes are taken around */
	float	   *cmean;			/* d: the mean of the centres, which the centres' codes are taken around */
	unsigned char *blocks;
} GroupCodes;

#define SUPER_PROBES 8			/* super groups looked into for a row's nearest centre */
#define TRAIN_PROBES 4			/* the same while the centres still move */

/* The score of centre c for a vector x: larger is nearer. */
static inline float
score(dot_fn dot, const float *c, const float *x, int d, const float *half2)
{
	return dot(c, x, d) - (half2 ? *half2 : 0);
}

static void
normalize(float *v, int d)
{
	double		s = 0;
	int			i;

	for (i = 0; i < d; i++)
		s += (double) v[i] * v[i];
	if (s > 0)
		for (i = 0; i < d; i++)
			v[i] = (float) (v[i] / sqrt(s));
}

static uint64 rng_state;

static uint64
rng(void)
{
	rng_state ^= rng_state << 13;
	rng_state ^= rng_state >> 7;
	rng_state ^= rng_state << 17;
	return rng_state;
}

static void *
alloc_big(Size n)
{
	return palloc_extended(Max(n, 1), MCXT_ALLOC_HUGE);
}

/* New centres: the mean of the points assigned to each (unit length unless l2). An empty group restarts at a random point. */
static void
move_centres(const float *x, int n, int d, int k, int metric, const int *a, float *c)
{
	int		   *cnt = (int *) palloc0(sizeof(int) * k);
	double	   *sum = (double *) alloc_big(sizeof(double) * (Size) k * d);
	int			i, j, g;

	memset(sum, 0, sizeof(double) * (Size) k * d);
	for (i = 0; i < n; i++)
	{
		double	   *t = sum + (Size) a[i] * d;
		const float *p = x + (Size) i * d;

		cnt[a[i]]++;
		for (j = 0; j < d; j++)
			t[j] += p[j];
	}
	for (g = 0; g < k; g++)
	{
		if (cnt[g] == 0)
		{
			memcpy(c + (Size) g * d, x + (Size) (rng() % (uint64) n) * d, sizeof(float) * d);
			continue;
		}
		for (j = 0; j < d; j++)
			c[(Size) g * d + j] = (float) (sum[(Size) g * d + j] / cnt[g]);
		if (metric != METRIC_L2)
			normalize(c + (Size) g * d, d);
	}
	pfree(cnt);
	pfree(sum);
}

/* Plain k-means: n points of d dimensions into k <= n centres; a[] becomes the group of each point. */
static void
kmeans(const float *x, int n, int d, int k, int iters, int metric, float *c, int *a)
{
	dot_fn		dot = best_dot();
	float	   *half2 = metric == METRIC_L2 ? (float *) palloc(sizeof(float) * k) : NULL;
	int		   *perm = (int *) alloc_big(sizeof(int) * (Size) n);
	int			it, i, g;

	for (i = 0; i < n; i++)
		perm[i] = i;
	for (i = 0; i < k; i++)		/* start from k distinct points */
	{
		int			r = i + (int) (rng() % (uint64) (n - i)), t = perm[i];

		perm[i] = perm[r];
		perm[r] = t;
		memcpy(c + (Size) i * d, x + (Size) perm[i] * d, sizeof(float) * d);
	}
	pfree(perm);
	for (it = 0; it <= iters; it++)
	{
		if (half2)
			for (g = 0; g < k; g++)
				half2[g] = dot(c + (Size) g * d, c + (Size) g * d, d) / 2;
		for (i = 0; i < n; i++)
		{
			float		best = -FLT_MAX;

			a[i] = 0;
			for (g = 0; g < k; g++)
			{
				float		v = score(dot, c + (Size) g * d, x + (Size) i * d, d, half2 ? half2 + g : NULL);

				if (v > best)
				{
					best = v;
					a[i] = g;
				}
			}
			if (i % 64 == 0)
				CHECK_FOR_INTERRUPTS();
		}
		if (it < iters)
			move_centres(x, n, d, k, metric, a, c);
	}
	if (half2)
		pfree(half2);
}

/* The best super groups for x, best first. */
static int
nearest_supers(const Groups *g, dot_fn dot, const float *x, int want, int *out)
{
	float		v[16];
	int			n = 0, i, j;

	want = Min(Min(want, 16), g->s);
	for (i = 0; i < g->s; i++)
	{
		float		t = score(dot, g->sc + (Size) i * g->d, x, g->d, g->half2 ? g->half2 + g->k + i : NULL);

		if (n == want && !(t > v[n - 1]))
			continue;
		if (n < want)
			n++;
		for (j = n - 1; j > 0 && t > v[j - 1]; j--)
		{
			v[j] = v[j - 1];
			out[j] = out[j - 1];
		}
		v[j] = t;
		out[j] = i;
	}
	return n;
}

static int
nearest_centre(const Groups *g, dot_fn dot, const float *x)
{
	int			sup[TRAIN_PROBES], n = nearest_supers(g, dot, x, TRAIN_PROBES, sup), t, i, best = 0;
	float		bv = -FLT_MAX;

	for (t = 0; t < n; t++)
		for (i = (int) g->off[sup[t]]; i < (int) g->off[sup[t] + 1]; i++)
		{
			float		v = score(dot, g->c + (Size) i * g->d, x, g->d, g->half2 ? g->half2 + i : NULL);

			if (v > bv)
			{
				bv = v;
				best = i;
			}
		}
	return best;
}

static void
set_half2(Groups *g)
{
	dot_fn		dot = best_dot();
	int			i;

	if (g->half2 == NULL)
		return;
	for (i = 0; i < g->k; i++)
		g->half2[i] = dot(g->c + (Size) i * g->d, g->c + (Size) i * g->d, g->d) / 2;
	for (i = 0; i < g->s; i++)
		g->half2[g->k + i] = dot(g->sc + (Size) i * g->d, g->sc + (Size) i * g->d, g->d) / 2;
}

/* Group the centres themselves into super groups, and store them in that order. */
static void
make_supers(Groups *g)
{
	int		   *a = (int *) palloc(sizeof(int) * g->k), *fill = (int *) palloc0(sizeof(int) * (g->s + 1));
	float	   *old = (float *) alloc_big(sizeof(float) * (Size) g->k * g->d);
	int			i;

	kmeans(g->c, g->k, g->d, g->s, 20, g->metric, g->sc, a);
	memset(g->off, 0, sizeof(uint32) * (g->s + 1));
	for (i = 0; i < g->k; i++)
		g->off[a[i] + 1]++;
	for (i = 0; i < g->s; i++)
		g->off[i + 1] += g->off[i];
	for (i = 0; i < g->s; i++)
		fill[i] = (int) g->off[i];
	memcpy(old, g->c, sizeof(float) * (Size) g->k * g->d);
	for (i = 0; i < g->k; i++)
		memcpy(g->c + (Size) fill[a[i]]++ * g->d, old + (Size) i * g->d, sizeof(float) * g->d);
	pfree(old);
	pfree(a);
	pfree(fill);
	set_half2(g);
}

/*
 * k centres for n points. Comparing every point with every centre would take hours at 16,384 centres, so: split the points
 * into about sqrt(k) parts, run k-means inside each part with its share of the centres, then let points move across the
 * borders once, comparing each point with the centres of the nearest super groups only. More such rounds follow outside, over
 * many more rows (sums and move below).
 */
static Groups *
train(const float *x, int n, int d, int k, int metric)
{
	Groups	   *g = (Groups *) palloc0(sizeof(Groups));
	dot_fn		dot = best_dot();
	int			ns = Max(1, (int) floor(sqrt((double) k) + 0.5)), i, s, done = 0;
	int		   *a = (int *) alloc_big(sizeof(int) * (Size) n);

	g->k = k;
	g->d = d;
	g->s = ns;
	g->metric = metric;
	g->off = (uint32 *) palloc0(sizeof(uint32) * (ns + 1));
	g->c = (float *) alloc_big(sizeof(float) * (Size) k * d);
	g->sc = (float *) alloc_big(sizeof(float) * (Size) ns * d);
	g->half2 = metric == METRIC_L2 ? (float *) palloc(sizeof(float) * (k + ns)) : NULL;
	if (k <= 64)
	{
		kmeans(x, n, d, k, 20, metric, g->c, a);
		make_supers(g);
		return g;
	}

	/* The parts: k-means on the first points of the sample, which are in random order, then every point to its part. */
	{
		int			few = Min(n, ns * 64);
		int		   *cnt = (int *) palloc0(sizeof(int) * (ns + 1)), *order = (int *) alloc_big(sizeof(int) * (Size) n), *fill = (int *) palloc(sizeof(int) * ns);
		Groups		part = *g;

		kmeans(x, few, d, ns, 10, metric, g->sc, a);
		part.k = 0;
		if (metric == METRIC_L2)
		{
			part.half2 = (float *) palloc(sizeof(float) * ns);
			for (s = 0; s < ns; s++)
				part.half2[s] = dot(g->sc + (Size) s * d, g->sc + (Size) s * d, d) / 2;
		}
		for (i = 0; i < n; i++)
		{
			nearest_supers(&part, dot, x + (Size) i * d, 1, &a[i]);
			cnt[a[i] + 1]++;
			if (i % 1024 == 0)
				CHECK_FOR_INTERRUPTS();
		}
		for (s = 0; s < ns; s++)
			cnt[s + 1] += cnt[s];
		memcpy(fill, cnt, sizeof(int) * ns);
		for (i = 0; i < n; i++)
			order[fill[a[i]]++] = i;
		for (s = 0; s < ns; s++)
		{
			int			m = cnt[s + 1] - cnt[s];
			/* centres up to and including this part: in proportion to its points, so the shares add up to k */
			int			upto = (int) ((int64) k * cnt[s + 1] / n), ks = Min(upto - done, m);
			float	   *y;
			int		   *b;

			if (ks <= 0)
				continue;
			y = (float *) alloc_big(sizeof(float) * (Size) m * d);
			b = (int *) alloc_big(sizeof(int) * (Size) m);
			for (i = 0; i < m; i++)
				memcpy(y + (Size) i * d, x + (Size) order[cnt[s] + i] * d, sizeof(float) * d);
			kmeans(y, m, d, ks, 8, metric, g->c + (Size) done * d, b);
			done += ks;
			pfree(y);
			pfree(b);
		}
		for (; done < k; done++)	/* parts with fewer points than their share: random points instead */
			memcpy(g->c + (Size) done * d, x + (Size) (rng() % (uint64) n) * d, sizeof(float) * d);
		pfree(cnt);
		pfree(order);
		pfree(fill);
	}
	make_supers(g);
	for (i = 0; i < n; i++)
	{
		a[i] = nearest_centre(g, dot, x + (Size) i * d);
		if (i % 256 == 0)
			CHECK_FOR_INTERRUPTS();
	}
	move_centres(x, n, d, k, metric, a, g->c);
	make_supers(g);
	pfree(a);
	return g;
}

/* train(vector real[], k int, metric int, + 256 * bits): an aggregate over a sample of the table, in random order; returns centres */
typedef struct TrainState
{
	float	   *x;
	Size		n, cap;
	int			d, k, metric, bits;
	double	   *sum;			/* of the vectors (of the unit vectors for cosine) */
} TrainState;

PG_FUNCTION_INFO_V1(vectorlists_train_step);
Datum
vectorlists_train_step(PG_FUNCTION_ARGS)
{
	MemoryContext agg, old;
	TrainState *s;
	int			d, i;
	const float4 *v;
	float	   *t;

	if (!AggCheckCallContext(fcinfo, &agg))
		elog(ERROR, "vectorlists: train_step called outside an aggregate");
	if (PG_ARGISNULL(1))
		PG_RETURN_POINTER(PG_ARGISNULL(0) ? NULL : PG_GETARG_POINTER(0));
	v = real_array(PG_GETARG_ARRAYTYPE_P(1), &d, "the vector");
	if (PG_ARGISNULL(0))
	{
		s = (TrainState *) MemoryContextAllocZero(agg, sizeof(TrainState));
		s->d = d;
		s->k = PG_GETARG_INT32(2);
		s->metric = PG_GETARG_INT32(3) & 255;
		s->bits = PG_GETARG_INT32(3) >> 8;
		check_metric(s->metric);
		if (!BITS_OK(s->bits, d))
			ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: a code of %d dimensions cannot have %d bits", d, s->bits)));
		if (s->k < 1 || s->k > 1000000)
			ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: the number of groups must be between 1 and 1000000")));
		s->cap = 1024;
		s->x = (float *) MemoryContextAllocHuge(agg, sizeof(float) * s->cap * d);
		s->sum = (double *) MemoryContextAllocZero(agg, sizeof(double) * d);
	}
	else
		s = (TrainState *) PG_GETARG_POINTER(0);
	if (d != s->d)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: vectors of %d and %d dimensions in one table", s->d, d)));
	if (s->n == s->cap)
	{
		old = MemoryContextSwitchTo(agg);
		s->cap *= 2;
		s->x = (float *) repalloc_huge(s->x, sizeof(float) * s->cap * d);
		MemoryContextSwitchTo(old);
	}
	t = s->x + s->n * d;
	memcpy(t, v, sizeof(float) * d);
	if (s->metric == METRIC_COSINE)
		normalize(t, d);
	for (i = 0; i < d; i++)
		s->sum[i] += t[i];
	if (s->metric == METRIC_IP)
		normalize(t, d);		/* the groups go by direction, the mean by the vectors as they are */
	s->n++;
	PG_RETURN_POINTER(s);
}

/* The groups as stored in the catalog. */
static bytea *
groups_out(const Groups *g, const float *mean)
{
	Size		i, len = 20 + 4 * ((Size) g->s + 1 + ((Size) g->k + g->s + 1) * g->d);
	bytea	   *out = (bytea *) alloc_big(VARHDRSZ + len);
	unsigned char *p = (unsigned char *) VARDATA(out);

	SET_VARSIZE(out, VARHDRSZ + len);
	put_u32(p, GROUPS_MAGIC);
	put_u32(p + 4, g->k);
	put_u32(p + 8, g->d);
	put_u32(p + 12, g->s);
	put_u32(p + 16, g->metric | g->bits << 8);
	p += 20;
	for (i = 0; i <= (Size) g->s; i++, p += 4)
		put_u32(p, g->off[i]);
	for (i = 0; i < (Size) g->k * g->d; i++, p += 4)
		put_f4(p, g->c[i]);
	for (i = 0; i < (Size) g->s * g->d; i++, p += 4)
		put_f4(p, g->sc[i]);
	for (i = 0; i < (Size) g->d; i++, p += 4)
		put_f4(p, mean[i]);
	return out;
}

PG_FUNCTION_INFO_V1(vectorlists_train_final);
Datum
vectorlists_train_final(PG_FUNCTION_ARGS)
{
	TrainState *s;
	Groups	   *g;
	float	   *mean;
	int			i;

	if (PG_ARGISNULL(0))
		PG_RETURN_NULL();
	s = (TrainState *) PG_GETARG_POINTER(0);
	if (s->n > INT_MAX / 2)
		ereport(ERROR, (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED), errmsg("vectorlists: the sample is too large")));
	rng_state = UINT64CONST(88172645463325252);		/* the same sample gives the same groups */
	g = train(s->x, (int) s->n, s->d, (int) Min((Size) s->k, s->n), s->metric);
	g->bits = s->bits;
	mean = (float *) palloc(sizeof(float) * s->d);
	for (i = 0; i < s->d; i++)
		mean[i] = (float) (s->sum[i] / s->n);
	PG_RETURN_BYTEA_P(groups_out(g, mean));
}

static Groups *
parse_groups(const unsigned char *p, Size len, MemoryContext cxt)
{
	Groups	   *g = (Groups *) MemoryContextAllocZero(cxt, sizeof(Groups));
	Size		i, n;

	if (len < 20 || get_u32(p) != GROUPS_MAGIC)
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
	g->k = get_u32(p + 4);
	g->d = get_u32(p + 8);
	g->s = get_u32(p + 12);
	g->metric = get_u32(p + 16) & 255;
	g->bits = get_u32(p + 16) >> 8;
	if (g->k < 1 || g->d < 1 || g->d > MAX_DIMS || g->s < 1 || g->s > g->k || !BITS_OK(g->bits, g->d) ||
		len != 20 + 4 * ((Size) g->s + 1 + ((Size) g->k + g->s + 1) * g->d))
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
	p += 20;
	g->off = (uint32 *) MemoryContextAlloc(cxt, 4 * (Size) (g->s + 1));
	for (i = 0; i <= (Size) g->s; i++, p += 4)
		if ((g->off[i] = get_u32(p)) > (uint32) g->k)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
	n = ((Size) g->k + g->s + 1) * g->d;
	g->c = (float *) MemoryContextAllocHuge(cxt, sizeof(float) * n);
	for (i = 0; i < n; i++, p += 4)
		g->c[i] = get_f4(p);
	g->sc = g->c + (Size) g->k * g->d;
	g->mean = g->sc + (Size) g->s * g->d;
	if (g->metric == METRIC_L2)
		g->half2 = (float *) MemoryContextAlloc(cxt, sizeof(float) * (Size) (g->k + g->s));
	set_half2(g);
	return g;
}

/*
 * sums(centres bytea, vector real[]): an aggregate that adds up, for every centre, the rows nearest to it. move(centres, sums)
 * then puts each centre at the mean of its rows. No rows are kept, so a round can go over many more of them than train()
 * can hold in memory; and the aggregate can run in parallel workers.
 */
typedef struct SumsState
{
	Groups	   *g;				/* NULL in a state that came from a worker */
	int			k, d;
	float	   *sum;			/* k * d */
	double	   *n;				/* k */
	float	   *unit;			/* d: work space */
} SumsState;

static SumsState *
sums_state(MemoryContext agg, int k, int d)
{
	SumsState *s = (SumsState *) MemoryContextAllocZero(agg, sizeof(SumsState));

	s->k = k;
	s->d = d;
	s->sum = (float *) MemoryContextAllocHuge(agg, sizeof(float) * (Size) k * d);
	memset(s->sum, 0, sizeof(float) * (Size) k * d);
	s->n = (double *) MemoryContextAllocZero(agg, sizeof(double) * k);
	s->unit = (float *) MemoryContextAlloc(agg, sizeof(float) * d);
	return s;
}

PG_FUNCTION_INFO_V1(vectorlists_sums_step);
Datum
vectorlists_sums_step(PG_FUNCTION_ARGS)
{
	MemoryContext agg;
	SumsState *s;
	const float4 *v;
	float	   *t;
	int			d, i, c;

	if (!AggCheckCallContext(fcinfo, &agg))
		elog(ERROR, "vectorlists: sums_step called outside an aggregate");
	if (PG_ARGISNULL(1) || PG_ARGISNULL(2))
	{
		if (PG_ARGISNULL(0))
			PG_RETURN_NULL();
		PG_RETURN_POINTER(PG_GETARG_POINTER(0));
	}
	if (PG_ARGISNULL(0))
	{
		bytea	   *b = PG_GETARG_BYTEA_PP(1);
		Groups	   *g = parse_groups((const unsigned char *) VARDATA_ANY(b), VARSIZE_ANY_EXHDR(b), agg);

		s = sums_state(agg, g->k, g->d);
		s->g = g;
	}
	else
		s = (SumsState *) PG_GETARG_POINTER(0);
	v = real_array(PG_GETARG_ARRAYTYPE_P(2), &d, "the vector");
	if (d != s->d)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: vectors of %d and %d dimensions in one table", s->d, d)));
	memcpy(s->unit, v, sizeof(float) * d);
	if (s->g->metric != METRIC_L2)
		normalize(s->unit, d);
	c = nearest_centre(s->g, best_dot(), s->unit);
	t = s->sum + (Size) c * d;
	for (i = 0; i < d; i++)
		t[i] += s->unit[i];
	s->n[c] += 1;
	PG_RETURN_POINTER(s);
}

PG_FUNCTION_INFO_V1(vectorlists_sums_add);
Datum
vectorlists_sums_add(PG_FUNCTION_ARGS)
{
	MemoryContext agg;
	SumsState *a, *b;
	Size		i;

	if (!AggCheckCallContext(fcinfo, &agg))
		elog(ERROR, "vectorlists: sums_add called outside an aggregate");
	if (PG_ARGISNULL(1))
	{
		if (PG_ARGISNULL(0))
			PG_RETURN_NULL();
		PG_RETURN_POINTER(PG_GETARG_POINTER(0));
	}
	b = (SumsState *) PG_GETARG_POINTER(1);
	a = PG_ARGISNULL(0) ? sums_state(agg, b->k, b->d) : (SumsState *) PG_GETARG_POINTER(0);
	if (a->k != b->k || a->d != b->d)
		elog(ERROR, "vectorlists: states of different sizes");
	for (i = 0; i < (Size) a->k * a->d; i++)
		a->sum[i] += b->sum[i];
	for (i = 0; i < (Size) a->k; i++)
		a->n[i] += b->n[i];
	PG_RETURN_POINTER(a);
}

/* Between processes of one server: plain memory, no byte order to mind. */
PG_FUNCTION_INFO_V1(vectorlists_sums_out);
Datum
vectorlists_sums_out(PG_FUNCTION_ARGS)
{
	SumsState *s;
	Size		ns, nn;
	bytea	   *out;

	if (!AggCheckCallContext(fcinfo, NULL))
		elog(ERROR, "vectorlists: sums_out called outside an aggregate");
	s = (SumsState *) PG_GETARG_POINTER(0);
	ns = sizeof(float) * (Size) s->k * s->d;
	nn = sizeof(double) * (Size) s->k;
	out = (bytea *) alloc_big(VARHDRSZ + 8 + ns + nn);
	SET_VARSIZE(out, VARHDRSZ + 8 + ns + nn);
	memcpy(VARDATA(out), &s->k, 4);
	memcpy(VARDATA(out) + 4, &s->d, 4);
	memcpy(VARDATA(out) + 8, s->sum, ns);
	memcpy(VARDATA(out) + 8 + ns, s->n, nn);
	PG_RETURN_BYTEA_P(out);
}

PG_FUNCTION_INFO_V1(vectorlists_sums_in);
Datum
vectorlists_sums_in(PG_FUNCTION_ARGS)
{
	MemoryContext agg;
	bytea	   *b;
	SumsState *s;
	int			k, d;
	Size		len, ns;

	if (!AggCheckCallContext(fcinfo, &agg))
		elog(ERROR, "vectorlists: sums_in called outside an aggregate");
	b = PG_GETARG_BYTEA_PP(0);
	len = VARSIZE_ANY_EXHDR(b);
	if (len < 8)
		elog(ERROR, "vectorlists: a damaged state");
	memcpy(&k, VARDATA_ANY(b), 4);
	memcpy(&d, VARDATA_ANY(b) + 4, 4);
	if (k < 1 || k > 1000000 || d < 1 || d > MAX_DIMS || len != 8 + (Size) k * (sizeof(float) * d + sizeof(double)))
		elog(ERROR, "vectorlists: a damaged state");
	ns = sizeof(float) * (Size) k * d;
	s = sums_state(agg, k, d);
	memcpy(s->sum, VARDATA_ANY(b) + 8, ns);
	memcpy(s->n, VARDATA_ANY(b) + 8 + ns, sizeof(double) * k);
	PG_RETURN_POINTER(s);
}

/* move(centres bytea, sums bytea) returns bytea: the new centres. A group no row came to keeps its centre. */
PG_FUNCTION_INFO_V1(vectorlists_move);
Datum
vectorlists_move(PG_FUNCTION_ARGS)
{
	bytea	   *b = PG_GETARG_BYTEA_PP(0), *sums = PG_GETARG_BYTEA_PP(1);
	Groups	   *g = parse_groups((const unsigned char *) VARDATA_ANY(b), VARSIZE_ANY_EXHDR(b), CurrentMemoryContext);
	int			k, d, c, i;
	Size		len = VARSIZE_ANY_EXHDR(sums);

	if (len >= 8)
	{
		memcpy(&k, VARDATA_ANY(sums), 4);
		memcpy(&d, VARDATA_ANY(sums) + 4, 4);
	}
	if (len < 8 || k != g->k || d != g->d || len != 8 + (Size) k * (sizeof(float) * d + sizeof(double)))
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: these sums belong to other groups")));
	for (c = 0; c < k; c++)
	{
		float	   *to = g->c + (Size) c * d;
		double		n;

		memcpy(&n, VARDATA_ANY(sums) + 8 + sizeof(float) * (Size) k * d + sizeof(double) * c, sizeof(double));
		if (!(n > 0))
			continue;
		memcpy(to, VARDATA_ANY(sums) + 8 + sizeof(float) * (Size) c * d, sizeof(float) * d);
		for (i = 0; i < d; i++)
			to[i] = (float) (to[i] / n);
		if (g->metric != METRIC_L2)
			normalize(to, d);
	}
	rng_state = UINT64CONST(88172645463325252);
	set_half2(g);
	make_supers(g);
	PG_RETURN_BYTEA_P(groups_out(g, g->mean));
}

/* group_codes(centres bytea) returns bytea: the part a search needs */
PG_FUNCTION_INFO_V1(vectorlists_group_codes);
Datum
vectorlists_group_codes(PG_FUNCTION_ARGS)
{
	bytea	   *b = PG_GETARG_BYTEA_PP(0), *out;
	Groups	   *g = parse_groups((const unsigned char *) VARDATA_ANY(b), VARSIZE_ANY_EXHDR(b), CurrentMemoryContext);
	int			d = g->d, w = CODE_BYTES(g->bits, d), i, k;
	Size		bb = (Size) BLOCK * (w + 10), nb = (g->k + BLOCK - 1) / BLOCK, len = 16 + 8 * (Size) d + nb * bb;
	float	   *cm = (float *) palloc0(sizeof(float) * d);
	unsigned char *p, *e = (unsigned char *) palloc(w + 10);

	for (k = 0; k < g->k; k++)
		for (i = 0; i < d; i++)
			cm[i] += g->c[(Size) k * d + i] / g->k;
	out = (bytea *) palloc0(VARHDRSZ + len);
	SET_VARSIZE(out, VARHDRSZ + len);
	p = (unsigned char *) VARDATA(out);
	put_u32(p, CODES_MAGIC);
	put_u32(p + 4, g->k);
	put_u32(p + 8, d);
	put_u32(p + 12, g->metric | g->bits << 8);
	p += 16;
	for (i = 0; i < d; i++)
	{
		put_f4(p + 4 * i, g->mean[i]);
		put_f4(p + 4 * (d + i), cm[i]);
	}
	p += 8 * (Size) d;
	for (k = 0; k < (int) nb * BLOCK; k++)
	{
		if (k < g->k)
			code_member(g->c + (Size) k * d, 1, cm, d, g->bits, e);
		put_member(p + (Size) (k / BLOCK) * bb, k % BLOCK, w, k < g->k ? e : NULL);
	}
	PG_RETURN_BYTEA_P(out);
}

/*
 * Each backend keeps the groups of a few indexes. A version number is never used twice, so an entry never goes stale.
 * Searching sessions hold group_codes only (1 MB for 16,384 groups at 384 dimensions).
 */
#define CACHED 8
typedef struct Cached
{
	NameData	name;
	int64		version;
	MemoryContext cxt;
	void	   *what;
} Cached;

static Cached cached_groups[CACHED], cached_codes[CACHED];

static void *
get_cached(Cached *cache, int *next, const char *column, Name name, int64 version)
{
	Oid			types[2] = {NAMEOID, INT8OID};
	Datum		vals[2], d;
	bool		isnull;
	bytea	   *b;
	const unsigned char *p;
	Size		len;
	MemoryContext cxt;
	void	   *what;
	char		sql[128];
	int			i;

	for (i = 0; i < CACHED; i++)
		if (cache[i].what && cache[i].version == version && strcmp(NameStr(cache[i].name), NameStr(*name)) == 0)
			return cache[i].what;
	vals[0] = NameGetDatum(name);
	vals[1] = Int64GetDatum(version);
	snprintf(sql, sizeof(sql), "SELECT %s FROM vectorlists.indexes WHERE name OPERATOR(pg_catalog.=) $1 AND version OPERATOR(pg_catalog.=) $2", column);
	SPI_connect();
	if (SPI_execute_with_args(sql, 2, types, vals, NULL, true, 1) != SPI_OK_SELECT || SPI_processed != 1)
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT),
						errmsg("vectorlists: index %s was dropped or rebuilt meanwhile", NameStr(*name))));
	d = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull);
	if (isnull)
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_OBJECT), errmsg("vectorlists: index %s has no groups", NameStr(*name))));
	b = DatumGetByteaPP(d);
	p = (const unsigned char *) VARDATA_ANY(b);
	len = VARSIZE_ANY_EXHDR(b);
	cxt = AllocSetContextCreate(CurrentMemoryContext, "vectorlists groups", ALLOCSET_DEFAULT_SIZES);
	if (cache == cached_groups)
		what = parse_groups(p, len, cxt);
	else
	{
		GroupCodes *g = (GroupCodes *) MemoryContextAllocZero(cxt, sizeof(GroupCodes));
		Size		j, nb;

		if (len < 16 || get_u32(p) != CODES_MAGIC)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
		g->k = get_u32(p + 4);
		g->d = get_u32(p + 8);
		g->metric = get_u32(p + 12) & 255;
		g->bits = get_u32(p + 12) >> 8;
		if (g->d < 1 || g->d > MAX_DIMS || !BITS_OK(g->bits, g->d))
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
		g->w = CODE_BYTES(g->bits, g->d);
		nb = (Size) BLOCK * (g->w + 10) * ((g->k + BLOCK - 1) / BLOCK);
		if (g->k < 1 || len != 16 + 8 * (Size) g->d + nb)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: the groups of this index are damaged")));
		p += 16;
		g->mean = (float *) MemoryContextAlloc(cxt, sizeof(float) * 2 * g->d);
		g->cmean = g->mean + g->d;
		for (j = 0; j < 2 * (Size) g->d; j++, p += 4)
			g->mean[j] = get_f4(p);
		g->blocks = (unsigned char *) MemoryContextAllocHuge(cxt, nb);
		memcpy(g->blocks, p, nb);
		what = g;
	}
	MemoryContextSetParent(cxt, TopMemoryContext);	/* only now: an error above leaves nothing behind */
	SPI_finish();
	i = *next;
	*next = (i + 1) % CACHED;
	if (cache[i].what)
		MemoryContextDelete(cache[i].cxt);
	namestrcpy(&cache[i].name, NameStr(*name));
	cache[i].version = version;
	cache[i].cxt = cxt;
	cache[i].what = what;
	return what;
}

static Groups *
get_groups(Name name, int64 version)
{
	static int	next;

	return (Groups *) get_cached(cached_groups, &next, "centres", name, version);
}

static GroupCodes *
get_group_codes(Name name, int64 version)
{
	static int	next;

	return (GroupCodes *) get_cached(cached_codes, &next, "group_codes", name, version);
}

/*
 * code(index name, version bigint, vector real[], OUT grp int, OUT grp2 int, OUT code bytea)
 *
 * What an index keeps of one row: its nearest group; a second group for lists that store their members twice, chosen
 * among the 32 nearest others so that the row's error from it points another way than its error from the first (least
 * |x - c|^2 + <x - c1, x - c>^2 / |x - c1|^2, SOAR with lambda 1); and its code.
 */
#define SECOND_AMONG 32
PG_FUNCTION_INFO_V1(vectorlists_code);
Datum
vectorlists_code(PG_FUNCTION_ARGS)
{
	Groups	   *g = get_groups(PG_GETARG_NAME(0), PG_GETARG_INT64(1));
	dot_fn		dot = best_dot();
	int			d, w, sup[SUPER_PROBES], ns, t, i, j, n = 0, c1 = 0, c2 = 0, near[SECOND_AMONG + 1];
	float		nv[SECOND_AMONG + 1], *x;
	const float4 *v = real_array(PG_GETARG_ARRAYTYPE_P(2), &d, "the vector");
	double		scale, best = DBL_MAX, r1 = 0;
	bytea	   *code;
	TupleDesc	td;
	Datum		vals[3];
	bool		nulls[3] = {false, false, false};

	if (d != g->d)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: the vector has %d dimensions and the index %d", d, g->d)));
	scale = scale_for(v, d, g->metric);
	x = (float *) palloc(sizeof(float) * d);
	for (i = 0; i < d; i++)
		x[i] = (float) (v[i] * scale);
	if (g->metric == METRIC_IP)
		normalize(x, d);
	ns = nearest_supers(g, dot, x, SUPER_PROBES, sup);
	for (t = 0; t < ns; t++)
		for (i = (int) g->off[sup[t]]; i < (int) g->off[sup[t] + 1]; i++)
		{
			float		e = score(dot, g->c + (Size) i * d, x, d, g->half2 ? g->half2 + i : NULL);

			if (n == SECOND_AMONG + 1 && !(e > nv[n - 1]))
				continue;
			if (n < SECOND_AMONG + 1)
				n++;
			for (j = n - 1; j > 0 && e > nv[j - 1]; j--)
			{
				nv[j] = nv[j - 1];
				near[j] = near[j - 1];
			}
			nv[j] = e;
			near[j] = i;
		}
	if (n > 0)
		c1 = c2 = near[0];
	for (i = 0; i < d; i++)
	{
		double		e = x[i] - g->c[(Size) c1 * d + i];

		r1 += e * e;
	}
	for (t = 1; t < n; t++)
	{
		const float *a = g->c + (Size) c1 * d, *b = g->c + (Size) near[t] * d;
		double		r2 = 0, r12 = 0, cost;

		for (i = 0; i < d; i++)
		{
			double		e = x[i] - b[i];

			r2 += e * e;
			r12 += e * (x[i] - a[i]);
		}
		cost = r2 + r12 * r12 / Max(r1, 1e-9);
		if (cost < best)
		{
			best = cost;
			c2 = near[t];
		}
	}
	w = CODE_BYTES(g->bits, d);
	code = (bytea *) palloc0(VARHDRSZ + w + 10);
	SET_VARSIZE(code, VARHDRSZ + w + 10);
	code_member(v, scale, g->mean, d, g->bits, (unsigned char *) VARDATA(code));
	if (get_call_result_type(fcinfo, NULL, &td) != TYPEFUNC_COMPOSITE)
		elog(ERROR, "vectorlists: code must return a record");
	vals[0] = Int32GetDatum(c1);
	vals[1] = Int32GetDatum(c2);
	vals[2] = PointerGetDatum(code);
	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(BlessTupleDesc(td), vals, nulls)));
}

/* ---------------------------------------------------------------------------------------------------------------
 * The search
 * --------------------------------------------------------------------------------------------------------------- */

#define TID_BYTES 6

/* An id of any supported type: integers in a (sign bit flipped, so that order is unsigned order), a uuid in a and b. */
typedef struct IdKey
{
	uint64		a, b;
} IdKey;

static inline uint64
get_be64(const unsigned char *p)
{
	uint64		x;

	memcpy(&x, p, 8);
	return pg_ntoh64(x);
}

#define SIGN64 UINT64CONST(0x8000000000000000)

static inline IdKey
id_stored(const unsigned char *p, int idw)
{
	IdKey		k;

	k.b = 0;
	if (idw == 4)
		k.a = (uint64) (int64) (int32) get_be32(p) ^ SIGN64;
	else if (idw == 8)
		k.a = get_be64(p) ^ SIGN64;
	else
	{
		k.a = get_be64(p);
		k.b = get_be64(p + 8);
	}
	return k;
}

static inline IdKey
id_of_datum(Datum d, int idw)
{
	IdKey		k;

	k.b = 0;
	if (idw == 4)
		k.a = (uint64) (int64) DatumGetInt32(d) ^ SIGN64;
	else if (idw == 8)
		k.a = (uint64) DatumGetInt64(d) ^ SIGN64;
	else
		k = id_stored(DatumGetUUIDP(d)->data, 16);
	return k;
}

static Datum
id_to_datum(IdKey k, int idw)
{
	if (idw == 4)
		return Int32GetDatum((int32) (int64) (k.a ^ SIGN64));
	if (idw == 8)
		return Int64GetDatum((int64) (k.a ^ SIGN64));
	else
	{
		pg_uuid_t  *u = (pg_uuid_t *) palloc(sizeof(pg_uuid_t));
		uint64		x = pg_hton64(k.a), y = pg_hton64(k.b);

		memcpy(u->data, &x, 8);
		memcpy(u->data + 8, &y, 8);
		return UUIDPGetDatum(u);
	}
}

#define ID_SAME(x, y) ((x).a == (y).a && (x).b == (y).b)

/* A set of ids, with a number for each: open addressing, never more than half full. */
typedef struct IdSet
{
	IdKey	   *key;
	int		   *val;			/* -1: free */
	uint32		mask;
} IdSet;

static void
set_init(IdSet *t, Size n)
{
	Size		size = 64;

	while (size < 2 * (n + 1))
		size <<= 1;
	t->key = (IdKey *) alloc_big(sizeof(IdKey) * size);
	t->val = (int *) alloc_big(sizeof(int) * size);
	memset(t->val, -1, sizeof(int) * size);
	t->mask = (uint32) (size - 1);
}

/* The place of k: either where it is, or the free place where it would go. */
static inline uint32
set_find(const IdSet *t, IdKey k)
{
	uint32		h = (uint32) (((k.a ^ (k.b * UINT64CONST(0xff51afd7ed558ccd))) * UINT64CONST(0x9e3779b97f4a7c15)) >> 32) & t->mask;

	while (t->val[h] >= 0 && !ID_SAME(t->key[h], k))
		h = (h + 1) & t->mask;
	return h;
}

/* Adds k; returns false if it was there already. */
static inline bool
set_add(IdSet *t, IdKey k, int v)
{
	uint32		h = set_find(t, k);

	if (t->val[h] >= 0)
		return false;
	t->key[h] = k;
	t->val[h] = v;
	return true;
}

/*
 * Is this stored entry void? In s->skip an id has the value 0 when none of its entries counts: the member left the list, or
 * has a change waiting and is ranked exactly anyway. Else the value is 1 + the place in s->tail of the only entry that counts:
 * the member was packed again since, and what was packed before may be the code of an old vector.
 * Such entries must be refused here. Skipped later, they would push valid members out of the pool: a question near rows that
 * have just left the list would then find nothing.
 */
static bool
passed_over(const TopState *s, const unsigned char *id)
{
	int			v = s->skip->val[set_find(s->skip, id_stored(id, s->idw - TID_BYTES))];

	return v == 0 || (v > 0 && id != s->tail + (Size) (v - 1) * s->idw);
}

typedef struct Hit
{
	double		dist;
	IdKey		id;
} Hit;

#define HIT_CMP(x, y) ((x)->dist != (y)->dist ? ((x)->dist < (y)->dist ? -1 : 1) : \
	(x)->id.a != (y)->id.a ? ((x)->id.a < (y)->id.a ? -1 : 1) : (x)->id.b < (y)->id.b ? -1 : (x)->id.b > (y)->id.b)
#define ST_SORT sort_hits
#define ST_ELEMENT_TYPE Hit
#define ST_COMPARE(a, b) HIT_CMP(a, b)
#define ST_SCOPE static
#define ST_DEFINE
#include "lib/sort_template.h"

/* The k smallest of the numbers added, the largest of them on top (a heap). */
typedef struct Best
{
	float8	   *v;
	int			n, k;
} Best;

static inline void
best_add(Best *b, float8 x)
{
	int			j, c;

	if (b->n < b->k)
	{
		for (j = b->n++; j > 0 && b->v[(j - 1) / 2] < x; j = (j - 1) / 2)
			b->v[j] = b->v[(j - 1) / 2];
		b->v[j] = x;
	}
	else if (x < b->v[0])
	{
		for (j = 0; (c = 2 * j + 1) < b->n; j = c)
		{
			if (c + 1 < b->n && b->v[c + 1] > b->v[c])
				c++;
			if (b->v[c] <= x)
				break;
			b->v[j] = b->v[c];
		}
		b->v[j] = x;
	}
}

#if PG_VERSION_NUM >= 180000
#define BEGIN_SCAN(rel, idx, nkeys) index_beginscan(rel, idx, GetActiveSnapshot(), NULL, nkeys, 0)
#else
#define BEGIN_SCAN(rel, idx, nkeys) index_beginscan(rel, idx, GetActiveSnapshot(), nkeys, 0)
#endif

/*
 * Open a table and one of its indexes for reading. The caller names both by oid, so nothing is taken for granted: the
 * user must be allowed to read the table, it must be an ordinary heap, and the index a valid btree on it whose first
 * columns have the expected types.
 */
static void
open_pair(Oid rel_oid, Oid idx_oid, Oid type1, Oid type2, Relation *rel, Relation *idx)
{
	AclResult	acl = pg_class_aclcheck(rel_oid, GetUserId(), ACL_SELECT);
	TupleDesc	td;

	if (acl != ACLCHECK_OK)
		aclcheck_error(acl, OBJECT_TABLE, get_rel_name(rel_oid));
	*rel = table_open(rel_oid, AccessShareLock);
	*idx = index_open(idx_oid, AccessShareLock);
	td = RelationGetDescr(*idx);
	if ((*rel)->rd_rel->relkind != RELKIND_RELATION || (*rel)->rd_rel->relam != HEAP_TABLE_AM_OID ||
		(*idx)->rd_index->indrelid != rel_oid || !(*idx)->rd_index->indisvalid || (*idx)->rd_rel->relam != BTREE_AM_OID ||
		!heap_attisnull((*idx)->rd_indextuple, Anum_pg_index_indpred, NULL) ||
		TupleDescAttr(td, 0)->atttypid != type1 ||
		(type2 != InvalidOid && (td->natts < 2 || TupleDescAttr(td, 1)->atttypid != type2)))
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						errmsg("vectorlists: \"%s\" and \"%s\" are not a table and an index a search can use",
							   RelationGetRelationName(*rel), RelationGetRelationName(*idx))));
}

/*
 * A policy on one of the index's own tables (see limit_lists()) confines this user to some lists. This code reads the tables
 * without going through policies, so it asks once, under the user's rights, whether the user may see the list at all.
 */
static void
check_list_visible(Relation rel, Name index, int32 list, bool *checked)
{
	char		sql[256];
	uint64		n;

	if (*checked || check_enable_rls(RelationGetRelid(rel), InvalidOid, false) != RLS_ENABLED)
		return;
	*checked = true;
	snprintf(sql, sizeof(sql), "SELECT 1 FROM vectorlists.%s k WHERE k.list OPERATOR(pg_catalog.=) %d",
			 quote_identifier(psprintf("%s_keys", NameStr(*index))), list);
	SPI_connect();
	if (SPI_execute(sql, true, 1) != SPI_OK_SELECT)
		elog(ERROR, "vectorlists: could not check the list");
	n = SPI_processed;
	SPI_finish();
	if (n == 0)
		ereport(ERROR, (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE), errmsg("vectorlists: permission denied for list %d of index %s", list, NameStr(*index))));
}

/*
 * Is this table the index's own, by its name? The policy check above asks {index}_keys, so with another index's tables it
 * would ask about the wrong lists.
 */
static void
need_own(Relation rel, Name index, const char *suffix)
{
	size_t		n = strlen(NameStr(*index));
	const char *name = RelationGetRelationName(rel);

	if (strncmp(name, NameStr(*index), n) != 0 || strcmp(name + n, suffix) != 0 ||
		RelationGetNamespace(rel) != get_namespace_oid("vectorlists", false))
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
						errmsg("vectorlists: \"%s\" is not a table of index %s", name, NameStr(*index))));
}

static AttrNumber
need_column(Relation rel, const char *name, Oid type)
{
	AttrNumber	a = get_attnum(RelationGetRelid(rel), name);

	if (a <= 0 || (type != InvalidOid && TupleDescAttr(RelationGetDescr(rel), a - 1)->atttypid != type))
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_COLUMN),
						errmsg("vectorlists: table \"%s\" has no column \"%s\" of the expected type", RelationGetRelationName(rel), name)));
	return a;
}

/* The question's tables for codes taken around `mean`: x - mean, rotated as the codes are and rounded to 16 levels, summed per half byte of a code. */
static void
question_tables(const float *x0, const float *mean, int d, int bits, TopState *s)
{
	int			w = CODE_BYTES(bits, d), i, j, k, v;
	float	   *y = (float *) palloc(sizeof(float) * d), *x = (float *) palloc(sizeof(float) * CODE_DIMS(bits, d));
	unsigned char *u = (unsigned char *) palloc0(w * 8);
	float		lo, hi, step;
	double		sum = 0, n2 = 0;

	for (i = 0; i < d; i++)
	{
		y[i] = mean ? x0[i] - mean[i] : x0[i];
		n2 += (double) y[i] * y[i];
	}
	rotate(y, d, CODE_DIMS(bits, d), x);
	pfree(y);
	d = CODE_DIMS(bits, d);
	lo = hi = x[0];
	for (i = 1; i < d; i++)
	{
		if (x[i] < lo) lo = x[i];
		if (x[i] > hi) hi = x[i];
	}
	step = hi > lo ? (hi - lo) / 15 : 1;
	for (i = 0; i < d; i++)
	{
		int			r = (int) ((x[i] - lo) / step + 0.5f);

		u[i] = r < 0 ? 0 : r > 15 ? 15 : r;
		sum += lo + (double) step * u[i];
	}
	/* aligned to 32 bytes by hand: palloc_aligned came with PostgreSQL 16 */
	s->lut = (unsigned char *) TYPEALIGN(32, palloc0((Size) w * 32 + 32));
	for (j = 0; j < w; j++)
		for (v = 0; v < 16; v++)
			for (k = 0; k < 4; k++)
				if (v & (8 >> k))
				{
					s->lut[j * 32 + v] += u[8 * j + k];			/* high half byte: dimensions 8j .. 8j + 3 */
					s->lut[j * 32 + 16 + v] += u[8 * j + 4 + k];	/* low half byte: dimensions 8j + 4 .. 8j + 7 */
				}
	/* estimate = A - 2 B <sign(z), q>, with <sign(z), q> = 2 (lo P + step dot) - sum */
	s->w = w;
	s->c1 = (float4) (2 * sum);
	s->c2 = 4 * lo;
	s->c3 = 4 * step;
	s->xn2 = (float4) n2;
	pfree(x);
	pfree(u);
}

/*
 * order[] = 0 .. n-1 sorted by v, equal values in their old order. A radix sort by 11 bits at a time: a float's bits,
 * with the sign handled, sort like whole numbers.
 */
static void
order_by(const float4 *v, int n, int *order)
{
	uint64	   *a = (uint64 *) alloc_big(sizeof(uint64) * ((Size) n + 1)), *b = (uint64 *) alloc_big(sizeof(uint64) * ((Size) n + 1)), *t;
	uint32		count[3][2048];
	int			i, p;

	memset(count, 0, sizeof(count));
	for (i = 0; i < n; i++)
	{
		uint32		u;

		memcpy(&u, &v[i], 4);
		u ^= (uint32) (-(int32) (u >> 31)) | 0x80000000u;
		a[i] = ((uint64) u << 32) | (uint32) i;
		count[0][u & 2047]++;
		count[1][(u >> 11) & 2047]++;
		count[2][u >> 22]++;
	}
	for (p = 0; p < 3; p++)
	{
		uint32		sum = 0;

		for (i = 0; i < 2048; i++)
		{
			uint32		c = count[p][i];

			count[p][i] = sum;
			sum += c;
		}
		for (i = 0; i < n; i++)
			b[count[p][(a[i] >> (32 + 11 * p)) & 2047]++] = a[i];
		t = a;
		a = b;
		b = t;
	}
	for (i = 0; i < n; i++)
		order[i] = (int) (uint32) a[i];
	pfree(a);
	pfree(b);
}

/* ---- What a backend remembers of the lists it searched ---- */

/*
 * A list's directory: per group, its number and how many members the list has in it, in storage order. And the address
 * of each of the list's chunks. Both are stored out of line when long; a stored value never changes under its toast id,
 * so that identifies it, and the list's next search does not have to read it again.
 */
typedef struct Dir
{
	Oid			toastrel, valueid;
	int32		size;
	int			m;				/* groups */
	int			top;			/* the largest group's number + 1 */
	int		   *grp;
	int64	   *start;			/* m + 1: members before each group */
} Dir;

typedef struct Addrs
{
	Oid			toastrel, valueid;
	int32		size;
	int			n;
	uint32	   *blk;
	uint16	   *off;
} Addrs;

#define KEPT_LISTS 256
static Dir	dirs[KEPT_LISTS];
static Addrs addrs[KEPT_LISTS];
static int	dirs_next, addrs_next;
static MemoryContext list_cxt;

static MemoryContext
lists_context(void)
{
	if (list_cxt == NULL)
		list_cxt = AllocSetContextCreate(TopMemoryContext, "vectorlists lists", ALLOCSET_DEFAULT_SIZES);
	return list_cxt;
}

static void
parse_dir(bytea *b, int k, Dir *d, MemoryContext cxt)
{
	const unsigned char *p = (const unsigned char *) VARDATA_ANY(b);
	int			i, m = (int) (VARSIZE_ANY_EXHDR(b) / 8), *grp;
	int64	   *start;

	if (VARSIZE_ANY_EXHDR(b) % 8 != 0)
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a list's directory is damaged")));
	for (i = 0; i < m; i++)
		if (get_be32(p + 8 * i) >= (uint32) k || get_be32(p + 8 * i + 4) > MAX_MEMBERS)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a list's directory is damaged")));
	grp = (int *) MemoryContextAlloc(cxt, sizeof(int) * (m + 1));
	start = (int64 *) MemoryContextAlloc(cxt, sizeof(int64) * (m + 1));
	start[0] = 0;
	d->top = 0;
	for (i = 0; i < m; i++)
	{
		grp[i] = (int) get_be32(p + 8 * i);
		d->top = Max(d->top, grp[i] + 1);
		start[i + 1] = start[i] + get_be32(p + 8 * i + 4);
	}
	d->m = m;
	d->grp = grp;
	d->start = start;
}

static void
parse_addrs(bytea *b, Addrs *a, MemoryContext cxt)
{
	const unsigned char *p = (const unsigned char *) VARDATA_ANY(b);
	int			i, n = (int) (VARSIZE_ANY_EXHDR(b) / TID_BYTES);

	a->blk = (uint32 *) MemoryContextAlloc(cxt, sizeof(uint32) * (n + 1));
	a->off = (uint16 *) MemoryContextAlloc(cxt, sizeof(uint16) * (n + 1));
	a->n = n;
	for (i = 0; i < n; i++)
	{
		a->blk[i] = get_be32(p + TID_BYTES * i);
		a->off[i] = (uint16) ((p[TID_BYTES * i + 4] << 8) | p[TID_BYTES * i + 5]);
	}
}

/* `held`: the directory the caller is still using, which must not make room for this one. */
static Dir *
get_dir(Datum raw, int k, const Dir *held)
{
	struct varlena *v = (struct varlena *) DatumGetPointer(raw);
	Dir		   *d;

	if (VARATT_IS_EXTERNAL_ONDISK(v))
	{
		varatt_external ext;
		int			i;

		VARATT_EXTERNAL_GET_POINTER(ext, v);
		for (i = 0; i < KEPT_LISTS; i++)
			if (dirs[i].grp && dirs[i].valueid == ext.va_valueid && dirs[i].toastrel == ext.va_toastrelid && dirs[i].size == ext.va_rawsize)
			{
				if (dirs[i].top > k)	/* checked when it was read, but perhaps for an index with more groups */
					ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a list's directory is damaged")));
				return &dirs[i];
			}
		if (&dirs[dirs_next] == held)
			dirs_next = (dirs_next + 1) % KEPT_LISTS;
		d = &dirs[dirs_next];
		dirs_next = (dirs_next + 1) % KEPT_LISTS;
		if (d->grp)
		{
			pfree(d->grp);
			pfree(d->start);
			d->grp = NULL;
		}
		parse_dir(DatumGetByteaPP(raw), k, d, lists_context());
		d->toastrel = ext.va_toastrelid;
		d->valueid = ext.va_valueid;
		d->size = ext.va_rawsize;
		return d;
	}
	d = (Dir *) palloc0(sizeof(Dir));
	parse_dir(DatumGetByteaPP(raw), k, d, CurrentMemoryContext);
	return d;
}

static Addrs *
get_addrs(Datum raw, const Addrs *held)
{
	struct varlena *v = (struct varlena *) DatumGetPointer(raw);
	Addrs	   *a;

	if (VARATT_IS_EXTERNAL_ONDISK(v))
	{
		varatt_external ext;
		int			i;

		VARATT_EXTERNAL_GET_POINTER(ext, v);
		for (i = 0; i < KEPT_LISTS; i++)
			if (addrs[i].blk && addrs[i].valueid == ext.va_valueid && addrs[i].toastrel == ext.va_toastrelid && addrs[i].size == ext.va_rawsize)
				return &addrs[i];
		if (&addrs[addrs_next] == held)
			addrs_next = (addrs_next + 1) % KEPT_LISTS;
		a = &addrs[addrs_next];
		addrs_next = (addrs_next + 1) % KEPT_LISTS;
		if (a->blk)
		{
			pfree(a->blk);
			pfree(a->off);
			a->blk = NULL;
		}
		parse_addrs(DatumGetByteaPP(raw), a, lists_context());
		a->toastrel = ext.va_toastrelid;
		a->valueid = ext.va_valueid;
		a->size = ext.va_rawsize;
		return a;
	}
	a = (Addrs *) palloc0(sizeof(Addrs));
	parse_addrs(DatumGetByteaPP(raw), a, CurrentMemoryContext);
	return a;
}

/* The buffer each page of a table was found in last time: a hint, checked when used, that saves the buffer table lookup. */
typedef struct PageHints
{
	Oid			relid;
	Oid			file;
	BlockNumber n;
	Buffer	   *buf;
} PageHints;

#define HINTED 16
static PageHints hinted[HINTED];

#if PG_VERSION_NUM >= 160000
#define REL_FILE(rel) ((rel)->rd_locator.relNumber)
#define REL_LOCATOR(rel) ((rel)->rd_locator)
#else
#define REL_FILE(rel) ((rel)->rd_node.relNode)
#define REL_LOCATOR(rel) ((rel)->rd_node)
#endif

/* One place per page of rel and one spare at the end, which stays empty: hints[Min(block, nblocks)] is always safe. */
static Buffer *
page_hints(Relation rel, BlockNumber nblocks)
{
	static int	next;
	PageHints  *h;
	BlockNumber b;
	int			i;

	for (i = 0; i < HINTED; i++)
		if (hinted[i].buf && hinted[i].relid == RelationGetRelid(rel))
			break;
	if (i < HINTED && hinted[i].file == REL_FILE(rel) && hinted[i].n > nblocks)
		return hinted[i].buf;
	if (i == HINTED)
	{
		i = next;
		next = (next + 1) % HINTED;
	}
	h = &hinted[i];
	if (h->buf)
		pfree(h->buf);
	h->buf = NULL;
	h->n = nblocks + nblocks / 8 + 64;
	h->buf = (Buffer *) MemoryContextAllocHuge(lists_context(), sizeof(Buffer) * (Size) h->n);
	h->relid = RelationGetRelid(rel);
	h->file = REL_FILE(rel);
	for (b = 0; b < h->n; b++)
		h->buf[b] = InvalidBuffer;
	return h->buf;
}

/* ---- Reading rows by address ---- */

/*
 * Rows are read a batch at a time: pin the batch, read it, release it. A pin is an atomic operation, and the processor
 * finishes the loads before it first; with a pin between two reads, every row waits for the one before it. Postgres
 * tracks 8 pins of a session cheaply, so a batch stays below that.
 */
#define BATCH 6
#define AHEAD 3					/* rows whose data is requested ahead within a batch */

static inline Buffer
pin_page(Relation rel, BlockNumber blk, Buffer *hint)
{
	if (BufferIsValid(*hint) && !RelationUsesLocalBuffers(rel) && ReadRecentBuffer(REL_LOCATOR(rel), MAIN_FORKNUM, blk, *hint))
		return *hint;
	*hint = ReadBuffer(rel, blk);
	return *hint;
}

/*
 * Ask the processor for memory that will be read soon. Nothing here is trusted: the hint may name a buffer that holds
 * another page by now, so what is read from it only decides which addresses inside that buffer are requested.
 */
static inline void
peek_page(Buffer b, OffsetNumber off)
{
#if defined(__GNUC__) || defined(__clang__)
	if (b > 0 && b <= NBuffers && off >= FirstOffsetNumber && off <= MaxHeapTuplesPerPage)
	{
		const char *pg = (const char *) BufferGetBlock(b);

		__builtin_prefetch(GetBufferDescriptor(b - 1), 1);
		__builtin_prefetch(pg);
		__builtin_prefetch(pg + SizeOfPageHeaderData + (off - 1) * sizeof(ItemIdData));
	}
#endif
}

static inline void
peek_row(Buffer b, OffsetNumber off)
{
#if defined(__GNUC__) || defined(__clang__)
	if (b > 0 && b <= NBuffers && off >= FirstOffsetNumber && off <= MaxHeapTuplesPerPage)
	{
		const char *pg = (const char *) BufferGetBlock(b);
		ItemIdData	lp = *(const volatile ItemIdData *) (pg + SizeOfPageHeaderData + (off - 1) * sizeof(ItemIdData));
		uint32		o = lp.lp_off, e = Min(o + lp.lp_len, BLCKSZ);

		for (; o < e; o += 64)
			__builtin_prefetch(pg + o);
	}
#endif
}

/*
 * The version of the row at tid that the snapshot sees, on a page the caller has pinned (following a HOT chain on that
 * page). It is read in place: its data stays valid while the pin is held.
 */
static inline bool
fetch_in_buffer(Relation rel, Buffer buf, ItemPointer tid, Snapshot snap, HeapTuple tup)
{
	bool		found;
#if defined(__x86_64__)
	Page		pg = BufferGetPage(buf);
	OffsetNumber off = ItemPointerGetOffsetNumber(tid);

	/*
	 * Without the page lock when the row's own header proves it visible: its insertion is marked committed and is older
	 * than every transaction the snapshot could still see as running, and nothing has deleted or updated it. The pin alone
	 * keeps the row where it is (moving rows on a page needs a cleanup lock). What may happen meanwhile is harmless: a
	 * delete starting now is not visible to our snapshot, so the row counts either way. If the place is being reused for a
	 * new row, PostgreSQL sets the line pointer, copies the row and then moves pd_upper, in this order: a row that begins below
	 * pd_upper may not be there yet, and what is read there would be left-over bytes. So pd_upper is read before the row. This
	 * needs a processor that keeps the order of writes, as x86 does; others always take the locked path below. Serializable
	 * transactions must leave a trace of what they read, and snapshots on a standby are of another kind: they take it too.
	 */
	if (off <= PageGetMaxOffsetNumber(pg) && snap->snapshot_type == SNAPSHOT_MVCC && !snap->takenDuringRecovery && !IsolationIsSerializable())
	{
		ItemIdData	lp = *(const volatile ItemIdData *) PageGetItemId(pg, off);

		LocationIndex upper = *(const volatile LocationIndex *) &((PageHeader) pg)->pd_upper;

		pg_read_barrier();
		if (ItemIdIsNormal(&lp) && lp.lp_len >= SizeofHeapTupleHeader && lp.lp_off + lp.lp_len <= BLCKSZ && lp.lp_off >= upper)
		{
			HeapTupleHeader th = (HeapTupleHeader) ((char *) pg + lp.lp_off);
			uint16		mask = *(const volatile uint16 *) &th->t_infomask;

			if ((mask & HEAP_XMIN_COMMITTED) && (mask & HEAP_XMAX_INVALID) &&
				((mask & HEAP_XMIN_FROZEN) == HEAP_XMIN_FROZEN || TransactionIdPrecedes(HeapTupleHeaderGetRawXmin(th), snap->xmin)))
			{
				tup->t_len = lp.lp_len;
				tup->t_self = *tid;
				tup->t_tableOid = RelationGetRelid(rel);
				tup->t_data = th;
				return true;
			}
		}
	}
#endif

	LockBuffer(buf, BUFFER_LOCK_SHARE);
	found = heap_hot_search_buffer(tid, rel, buf, snap, tup, NULL, true);
	LockBuffer(buf, BUFFER_LOCK_UNLOCK);
	return found;
}

/* ---- Which blocks of a list to scan ---- */

/* Take group i of the list: mark the 32-member blocks that hold its members. */
static inline void
take_group(const Dir *d, int i, int per, bool *take, int64 *have)
{
	int64		a = d->start[i], b = d->start[i + 1], block;

	if (b <= a)
		return;
	*have += b - a;
	/* per is a multiple of 32, so blocks are numbered straight through the list's chunks */
	for (block = a / BLOCK; block <= (b - 1) / BLOCK; block++)
		take[block] = true;
}

/*
 * Mark the blocks to scan: the groups nearest the question, by the estimate from their centres' codes, until they hold
 * `budget` of the list's members. Only the set matters, so a histogram of the estimates (members counted per bin) finds
 * the bin where the budget is met; the groups below it are all taken, and only that bin's groups are sorted.
 */
static void
choose_blocks(const GroupCodes *g, const Dir *d, const float *x, int64 budget, int per, bool *take, int64 nblocks)
{
#define NBINS 1024
	TopState	s;
	int64		cnt[NBINS], total = d->start[d->m], have = 0, cum = 0;
	float4	   *est, *ge, lo = FLT_MAX, hi = -FLT_MAX, sc;
	int			i, t, nb = 0;
	Hit		   *edge;

	if (total <= budget)
	{
		memset(take, true, nblocks);
		return;
	}
	memset(&s, 0, sizeof(s));
	question_tables(x, g->cmean, g->d, g->bits, &s);
	est = (float4 *) palloc(sizeof(float4) * TYPEALIGN(BLOCK, g->k));
	estimate_all(&s, g->k, g->blocks, est);
	ge = (float4 *) palloc(sizeof(float4) * (d->m + 1));
	edge = (Hit *) palloc(sizeof(Hit) * (d->m + 1));
	for (i = 0; i < d->m; i++)
	{
		ge[i] = est[d->grp[i]];
		if (ge[i] < lo) lo = ge[i];
		if (ge[i] > hi) hi = ge[i];
	}
	sc = hi > lo ? (NBINS - 1) / (hi - lo) : 0;
	memset(cnt, 0, sizeof(cnt));
#define BIN(e) Min(Max((int) (((e) - lo) * sc), 0), NBINS - 1)
	for (i = 0; i < d->m; i++)
		cnt[BIN(ge[i])] += d->start[i + 1] - d->start[i];
	for (t = 0; t < NBINS - 1 && cum + cnt[t] < budget; t++)
		cum += cnt[t];
	for (i = 0; i < d->m; i++)
	{
		int			bin = BIN(ge[i]);

		if (bin < t)
			take_group(d, i, per, take, &have);
		else if (bin == t)
		{
			edge[nb].dist = ge[i];
			edge[nb].id.a = i;
			edge[nb].id.b = 0;
			nb++;
		}
	}
	sort_hits(edge, nb);
	for (i = 0; i < nb && have < budget; i++)
		take_group(d, (int) edge[i].id.a, per, take, &have);
#undef BIN
#undef NBINS
}

static inline void
scan_run(TopState *s, int n, const unsigned char *ids, const unsigned char *blocks)
{
	if (n <= 0)
		return;
#ifdef HAVE_X86
	if (s->w > AVX2_BYTES)
	{
		scan_plain(s, n, ids, blocks);
		return;
	}
#endif
	scan_chunk(s, n, ids, blocks);
}

/* ---- Two lists at once ---- */

/*
 * The members that are in both of two lists. The lists share their groups, and within a group the members stand in the
 * order of their ids, so the two halves of a group are merged like two sorted files. (A row that a long list holds under a
 * second group too is met at least in its own group.)
 */
typedef struct Pair
{
	const Dir  *a, *b;			/* a is the list that is scanned; of b only the ids are read */
	int		   *mate;			/* per group of a: its place in b's directory; -1: not in this round */
	int64	   *slot;			/* per block of b: its place in ids */
	unsigned char *ids;			/* the ids of b's blocks of this round */
	bool	   *match;			/* room for the flags of one chunk */
	int			idw;			/* bytes of an id alone */
	int64		met;			/* members found in both lists so far */
} Pair;

static inline bool
id_before(IdKey x, IdKey y)
{
	return x.a < y.a || (x.a == y.a && x.b < y.b);
}

/* Flag which of the members lo..hi-1 of a run (their ids at `ids`) are also among b's members ys..ye-1. */
static void
merge_ids(Pair *p, const unsigned char *ids, int stride, int lo, int hi, int64 ys, int64 ye)
{
	/* the blocks of one group were copied one after the other */
	const unsigned char *bp = p->ids + (p->slot[ys / BLOCK] * BLOCK + ys % BLOCK) * stride;
	int64		n = ye - ys, y = 0, end = n, mid;
	IdKey		ka, kb;

	if (lo >= hi || n <= 0)
		return;
	ka = id_stored(ids + (Size) lo * stride, p->idw);
	while (y < end)				/* the run may start in the middle of the group */
	{
		mid = (y + end) / 2;
		if (id_before(id_stored(bp + mid * stride, p->idw), ka))
			y = mid + 1;
		else
			end = mid;
	}
	if (y >= n)
		return;
	kb = id_stored(bp + y * stride, p->idw);
	for (;;)
	{
		if (id_before(ka, kb))
		{
			if (++lo >= hi)
				return;
			ka = id_stored(ids + (Size) lo * stride, p->idw);
			continue;
		}
		if (!id_before(kb, ka))
		{
			p->match[lo] = true;
			p->met++;
		}
		if (++y >= n)
			return;
		kb = id_stored(bp + y * stride, p->idw);
	}
}

/* Scan n members of list a, the first of them at place pos of the list: only those that are in list b count. */
static void
scan_pair(TopState *s, int64 pos, int n, const unsigned char *ids, const unsigned char *blocks)
{
	Pair	   *p = s->pair;
	int			i = 0, end = p->a->m, mid, j, j2, nb = (n + BLOCK - 1) / BLOCK;
	Size		bb = (Size) BLOCK * (s->w + 10);

	memset(p->match, 0, TYPEALIGN(BLOCK, n));
	while (i < end)				/* the first group that ends after pos */
	{
		mid = (i + end) / 2;
		if (p->a->start[mid + 1] <= pos)
			i = mid + 1;
		else
			end = mid;
	}
	for (; i < p->a->m && p->a->start[i] < pos + n; i++)
		if (p->mate[i] >= 0)
			merge_ids(p, ids, s->idw, (int) (Max(p->a->start[i], pos) - pos), (int) (Min(p->a->start[i + 1], pos + n) - pos),
					  p->b->start[p->mate[i]], p->b->start[p->mate[i] + 1]);
#define ANY_MATCH(j) (memchr(p->match + (j) * BLOCK, 1, BLOCK) != NULL)
	for (j = 0; j < nb; j = j2 + 1)
	{
		for (j2 = j; j2 < nb && ANY_MATCH(j2); j2++)
			;
		if (j2 == j)
			continue;
		s->match = p->match + j * BLOCK;
		s->match_ids = ids + (Size) j * BLOCK * s->idw;
		scan_run(s, Min(n, j2 * BLOCK) - j * BLOCK, s->match_ids, blocks + j * bb);
	}
	s->match = NULL;
#undef ANY_MATCH
}

/* Scan the marked blocks of chunk c: each run of marked blocks is one call. take points at the chunk's first block. */
static void
scan_marked(TopState *s, Datum di, Datum dc, const bool *take, int bpc, int c)
{
	bytea	   *ids = DatumGetByteaPP(di), *codes = DatumGetByteaPP(dc);
	int			n = chunk_members(ids, codes, s->idw, s->w), j = 0, j2;
	const unsigned char *ip = (const unsigned char *) VARDATA_ANY(ids), *cp = (const unsigned char *) VARDATA_ANY(codes);
	Size		bb = (Size) BLOCK * (s->w + 10);

	while (j < bpc && j * BLOCK < n)
	{
		int			m;

		if (!take[j])
		{
			j++;
			continue;
		}
		for (j2 = j; j2 < bpc && take[j2]; j2++)
			;
		m = Min(n, j2 * BLOCK) - j * BLOCK;
		if (s->copy_to)
			memcpy(s->copy_to + s->slot[(int64) c * bpc + j] * BLOCK * s->idw, ip + (Size) j * BLOCK * s->idw, (Size) m * s->idw);
		else if (s->pair)
			scan_pair(s, ((int64) c * bpc + j) * BLOCK, m, ip + (Size) j * BLOCK * s->idw, cp + j * bb);
		else
			scan_run(s, m, ip + (Size) j * BLOCK * s->idw, cp + j * bb);
		j = j2;
	}
}

/*
 * Codes of more than about 1,860 bits: 32 of them do not fit one page beside their ids. Such a chunk's row holds the ids and as
 * much of the codes as fits, and further rows hold the rest, numbered -(c * extra + 1), -(c * extra + 2) ... for chunk c.
 * Their addresses follow those of all chunks. _facts() in the SQL file cuts them by the same numbers.
 */
#define PAGE_ROOM 8100

static inline int
extra_parts(int idw, int w)
{
	int			rest = BLOCK * (idw + w + 10) - PAGE_ROOM;

	return rest <= 0 ? 0 : (rest + PAGE_ROOM - 1) / PAGE_ROOM;
}

/* Append a row's codes to `whole`. */
static void
add_codes(bytea *whole, Size room, Datum part)
{
	bytea	   *p = DatumGetByteaPP(part);
	Size		have = VARSIZE(whole) - VARHDRSZ, n = VARSIZE_ANY_EXHDR(p);

	if (have + n > room)
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a chunk's codes are too long")));
	memcpy(VARDATA(whole) + have, VARDATA_ANY(p), n);
	SET_VARSIZE(whole, VARHDRSZ + have + n);
}

/* What scan_list needs to read a list's rows */
typedef struct Rows
{
	Relation	heap, index;
	Snapshot	snap;
	TupleDesc	td;
	AttrNumber	a_key, a_chunk, a_ids, a_codes;
	BlockNumber nblocks;
	Buffer	   *hints;
	bool		direct;			/* are the addresses known? */
	IndexScanDesc scan;			/* the way without them */
	TupleTableSlot *slot;
} Rows;

/* Is this the row of that number of that list? Its address may have been given to another one since. */
static inline bool
is_row(const Rows *r, HeapTuple tup, int32 list, int32 number)
{
	bool		n1, n2;
	Datum		k = heap_getattr(tup, r->a_key, r->td, &n1), ch = heap_getattr(tup, r->a_chunk, r->td, &n2);

	return !n1 && !n2 && DatumGetInt32(k) == list && DatumGetInt32(ch) == number;
}

/* Find a row through the index on (key, chunk). */
static bool
find_row(Rows *r, int32 list, int32 number)
{
	ScanKeyData sk[2];

	if (r->scan == NULL)
	{
		r->scan = BEGIN_SCAN(r->heap, r->index, 2);
		r->slot = table_slot_create(r->heap, NULL);
	}
	ScanKeyInit(&sk[0], 1, BTEqualStrategyNumber, F_INT4EQ, Int32GetDatum(list));
	ScanKeyInit(&sk[1], 2, BTEqualStrategyNumber, F_INT4EQ, Int32GetDatum(number));
	index_rescan(r->scan, sk, 2, NULL, 0);
	return index_getnext_slot(r->scan, ForwardScanDirection, r->slot);
}

/* The codes of chunk c in one piece: the part in its own row, then the others. */
static Datum
join_codes(Rows *r, int32 list, const Addrs *ad, int nchunks, int c, int extra, Datum first, bytea *whole, Size room)
{
	int			p;

	SET_VARSIZE(whole, VARHDRSZ);
	add_codes(whole, room, first);
	for (p = 0; p < extra; p++)
	{
		int			i = nchunks + c * extra + p;
		int32		number = -(c * extra + p + 1);
		bool		ok = false, null;

		if (r->direct && ad->blk[i] < r->nblocks && ad->off[i] >= FirstOffsetNumber)
		{
			Buffer		b = pin_page(r->heap, ad->blk[i], &r->hints[ad->blk[i]]);
			HeapTupleData tup;
			ItemPointerData tid;

			ItemPointerSet(&tid, ad->blk[i], ad->off[i]);
			if (fetch_in_buffer(r->heap, b, &tid, r->snap, &tup) && is_row(r, &tup, list, number))
			{
				Datum		d = heap_getattr(&tup, r->a_codes, r->td, &null);

				ok = !null;
				if (ok)
					add_codes(whole, room, d);
			}
			ReleaseBuffer(b);
		}
		if (!ok && find_row(r, list, number))
		{
			Datum		d = slot_getattr(r->slot, r->a_codes, &null);

			if (!null)
				add_codes(whole, room, d);
		}
	}
	return PointerGetDatum(whole);	/* chunk_members() checks that all of it was there */
}

/*
 * Scan the marked blocks of a list. Each chunk is read at its stored address, and checked to be the right one; if it is
 * not there (the table was restored from a dump, or rewritten), it is found through the index on (key, chunk).
 */
static void
scan_list(TopState *s, Relation heap, Relation index, int32 list, const Addrs *ad, const bool *take, int nchunks, int bpc)
{
	BlockNumber nblocks = RelationGetNumberOfBlocks(heap);
	Buffer	   *hints = page_hints(heap, nblocks), buf[BATCH];
	int		   *todo = (int *) palloc(sizeof(int) * (nchunks + 1)), nt = 0, t, i, j, nb, extra = extra_parts(s->idw, s->w);
	Size		room = (Size) BLOCK * (s->w + 10);
	bytea	   *whole = extra ? (bytea *) palloc(VARHDRSZ + room) : NULL;
	bool		direct = ad->n == (int64) nchunks * (1 + extra);
	Rows		r;

	memset(&r, 0, sizeof(r));
	r.heap = heap;
	r.index = index;
	r.snap = GetActiveSnapshot();
	r.td = RelationGetDescr(heap);
	r.a_key = need_column(heap, "key", INT4OID);
	r.a_chunk = need_column(heap, "chunk", INT4OID);
	r.a_ids = need_column(heap, "ids", BYTEAOID);
	r.a_codes = need_column(heap, "codes", BYTEAOID);
	r.nblocks = nblocks;
	r.hints = hints;
	r.direct = direct;
	for (i = 0; i < nchunks; i++)
	{
		for (j = 0; j < bpc && !take[(Size) i * bpc + j]; j++)
			;
		if (j < bpc)
			todo[nt++] = i;
	}
#define CHUNK_HINT(t) (hints[Min(ad->blk[todo[t]], nblocks)])
#define EXTRA_AT(t) (nchunks + todo[t] * extra)		/* the first of a chunk's further rows */
#define EXTRA_HINT(t) (hints[Min(ad->blk[EXTRA_AT(t)], nblocks)])
	for (t = 0; direct && t < BATCH && t < nt; t++)
	{
		peek_page(CHUNK_HINT(t), ad->off[todo[t]]);
		if (extra)
			peek_page(EXTRA_HINT(t), ad->off[EXTRA_AT(t)]);
	}
	for (t = 0; t < nt; t += nb)
	{
		nb = Min(BATCH, nt - t);
		for (i = 0; i < nb; i++)
		{
			int			c = todo[t + i];

			buf[i] = direct && ad->blk[c] < nblocks && ad->off[c] >= FirstOffsetNumber ? pin_page(heap, ad->blk[c], &hints[ad->blk[c]]) : InvalidBuffer;
		}
		if (direct)
		{
			peek_row(buf[0], ad->off[todo[t]]);
			if (extra)
				peek_row(EXTRA_HINT(t), ad->off[EXTRA_AT(t)]);
			for (i = t + nb; i < t + 2 * BATCH && i < nt; i++)
			{
				peek_page(CHUNK_HINT(i), ad->off[todo[i]]);
				if (extra)
					peek_page(EXTRA_HINT(i), ad->off[EXTRA_AT(i)]);
			}
		}
		for (i = 0; i < nb; i++)
		{
			int			c = todo[t + i];
			const bool *tk = take + (Size) c * bpc;
			bool		ok = false, n3, n4;

			if (direct && i + 1 < nb)
			{
				peek_row(buf[i + 1], ad->off[todo[t + i + 1]]);
				if (extra)
					peek_row(EXTRA_HINT(t + i + 1), ad->off[EXTRA_AT(t + i + 1)]);
			}
			if (BufferIsValid(buf[i]))
			{
				HeapTupleData tup;
				ItemPointerData tid;

				ItemPointerSet(&tid, ad->blk[c], ad->off[c]);
				if (fetch_in_buffer(heap, buf[i], &tid, r.snap, &tup) && is_row(&r, &tup, list, c))
				{
					Datum		di = heap_getattr(&tup, r.a_ids, r.td, &n3), dc = heap_getattr(&tup, r.a_codes, r.td, &n4);

					ok = true;
					if (!n3 && !n4)
						scan_marked(s, di, extra ? join_codes(&r, list, ad, nchunks, c, extra, dc, whole, room) : dc, tk, bpc, c);
				}
			}
			if (!ok && find_row(&r, list, c))
			{
				Datum		di = slot_getattr(r.slot, r.a_ids, &n3), dc = slot_getattr(r.slot, r.a_codes, &n4);

				if (!n3 && !n4)
				{
					if (extra)		/* reading the further rows moves the slot on */
					{
						di = PointerGetDatum(DatumGetByteaPCopy(di));
						dc = join_codes(&r, list, ad, nchunks, c, extra, dc, whole, room);
					}
					scan_marked(s, di, dc, tk, bpc, c);
				}
			}
		}
		for (i = 0; i < nb; i++)
			if (BufferIsValid(buf[i]))
				ReleaseBuffer(buf[i]);
		CHECK_FOR_INTERRUPTS();
	}
#undef CHUNK_HINT
#undef EXTRA_AT
#undef EXTRA_HINT
	if (r.scan)
	{
		index_endscan(r.scan);
		ExecDropSingleTupleTableSlot(r.slot);
	}
	pfree(todo);
}

/*
 * Search in the members that lists a and b share: the groups nearest the question first, until `budget` shared members
 * have been met. How many a group holds is not known before it is read, so this goes in rounds: the first takes groups
 * that could hold that many, the next ones go by the share met so far.
 */
static void
scan_both(TopState *s, const GroupCodes *g, const float *x, int64 budget, int per, int idw, Relation lists, Relation index,
		  int32 la, const Dir *a, const Addrs *aa, int32 lb, const Dir *b, const Addrs *ab)
{
	int			bpc = per / BLOCK, nca = (int) ((a->start[a->m] + per - 1) / per), ncb = (int) ((b->start[b->m] + per - 1) / per);
	Size		nba = (Size) nca * bpc, nbb = (Size) ncb * bpc, blk;
	int			n = 0, i, j, next = 0, *ga, *gb, *order;
	float4	   *est, *e;
	bool	   *ta, *tb;
	int64		seen = 0;
	TopState	t, copy;
	Pair		p;

	if (nca == 0 || ncb == 0)
		return;
	ga = (int *) palloc(sizeof(int) * (a->m + 1));
	gb = (int *) palloc(sizeof(int) * (a->m + 1));
	for (i = j = 0; i < a->m && j < b->m;)
	{
		if (a->grp[i] < b->grp[j])
			i++;
		else if (a->grp[i] > b->grp[j])
			j++;
		else
		{
			ga[n] = i++;
			gb[n++] = j++;
		}
	}
	memset(&t, 0, sizeof(t));
	question_tables(x, g->cmean, g->d, g->bits, &t);
	est = (float4 *) palloc(sizeof(float4) * TYPEALIGN(BLOCK, g->k));
	estimate_all(&t, g->k, g->blocks, est);
	e = (float4 *) palloc(sizeof(float4) * (n + 1));
	order = (int *) palloc(sizeof(int) * (n + 1));
	for (i = 0; i < n; i++)
		e[i] = est[a->grp[ga[i]]];
	order_by(e, n, order);

	memset(&p, 0, sizeof(p));
	p.a = a;
	p.b = b;
	p.idw = idw;
	p.mate = (int *) palloc(sizeof(int) * (a->m + 1));
	p.slot = (int64 *) alloc_big(sizeof(int64) * (nbb + 1));
	p.match = (bool *) palloc(per);
	ta = (bool *) alloc_big(nba);
	tb = (bool *) alloc_big(nbb);
	memset(&copy, 0, sizeof(copy));
	copy.idw = s->idw;
	copy.w = s->w;
	copy.slot = p.slot;
	s->pair = &p;
	while (next < n && p.met < budget)
	{
		double		need = seen == 0 ? (double) budget : p.met == 0 ? 8.0 * seen : 1.2 * (budget - p.met) * seen / p.met;
		int64		have = 0, unused = 0, nslot = 0;

		memset(ta, 0, nba);
		memset(tb, 0, nbb);
		for (i = 0; i < a->m; i++)
			p.mate[i] = -1;
		for (; next < n && have < need; next++)
		{
			int			c = order[next], i1 = ga[c], j1 = gb[c];

			take_group(a, i1, per, ta, &unused);
			take_group(b, j1, per, tb, &unused);
			p.mate[i1] = j1;
			have += Min(a->start[i1 + 1] - a->start[i1], b->start[j1 + 1] - b->start[j1]);
		}
		seen += have;
		for (blk = 0; blk < nbb; blk++)
			p.slot[blk] = tb[blk] ? nslot++ : -1;
		if (nslot == 0)
			break;
		p.ids = (unsigned char *) alloc_big((Size) nslot * BLOCK * s->idw);
		copy.copy_to = p.ids;
		scan_list(&copy, lists, index, lb, ab, tb, ncb, bpc);
		scan_list(s, lists, index, la, aa, ta, nca, bpc);
		pfree(p.ids);
	}
	s->pair = NULL;
}

/* ---- The 8-bit copy of short lists ---- */

/*
 * Optional: all members of a list with their vectors in 8 bits per dimension, in parts of about a page. Per member: scale,
 * error |x - x~| and |x|^2 (float4 each), then d signed bytes, x~ = scale * byte, padded to 4 bytes. For the cosine, x is
 * made unit length first.
 */
#define COPY_HEAD 12
#define COPY_ENTRY(d) TYPEALIGN(4, COPY_HEAD + (d))

/* encode8(vector real[], metric int) returns bytea: one member of the 8-bit copy */
PG_FUNCTION_INFO_V1(vectorlists_encode8);
Datum
vectorlists_encode8(PG_FUNCTION_ARGS)
{
	int			d, i;
	const float4 *v = real_array(PG_GETARG_ARRAYTYPE_P(0), &d, "the vector");
	int			metric = PG_GETARG_INT32(1);
	double		scale = scale_for(v, d, metric), top = 0, err = 0, n2 = 0;
	float4		step;
	Size		len = VARHDRSZ + COPY_ENTRY(d);
	bytea	   *out = (bytea *) palloc0(len);
	unsigned char *p = (unsigned char *) VARDATA(out);

	check_metric(metric);
	SET_VARSIZE(out, len);
	for (i = 0; i < d; i++)
		top = Max(top, fabs(v[i] * scale));
	step = top > 0 ? (float4) (top / 127) : 1;
	for (i = 0; i < d; i++)
	{
		double		x = v[i] * scale, r = rint(x / step);
		signed char b = (signed char) Min(Max(r, -127), 127);

		p[COPY_HEAD + i] = (unsigned char) b;
		err += (x - (double) step * b) * (x - (double) step * b);
		n2 += x * x;
	}
	put_f4(p, step);
	put_f4(p + 4, (float4) sqrt(err));
	put_f4(p + 8, (float4) n2);
	PG_RETURN_BYTEA_P(out);
}

static float
dot_f_i8_plain(const float *q, const signed char *v, int d)
{
	float		s = 0;
	int			i;

	for (i = 0; i < d; i++)
		s += q[i] * v[i];
	return s;
}

#ifdef HAVE_X86
__attribute__((target("avx2,fma")))
static float
dot_f_i8_avx2(const float *q, const signed char *v, int d)
{
	__m256		a0 = _mm256_setzero_ps(), a1 = _mm256_setzero_ps();
	__m128		h;
	int			i = 0;
	float		s;

	for (; i + 16 <= d; i += 16)
	{
		__m128i		b = _mm_loadu_si128((const __m128i *) (v + i));

		a0 = _mm256_fmadd_ps(_mm256_loadu_ps(q + i), _mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(b)), a0);
		a1 = _mm256_fmadd_ps(_mm256_loadu_ps(q + i + 8), _mm256_cvtepi32_ps(_mm256_cvtepi8_epi32(_mm_srli_si128(b, 8))), a1);
	}
	a0 = _mm256_add_ps(a0, a1);
	h = _mm_add_ps(_mm256_castps256_ps128(a0), _mm256_extractf128_ps(a0, 1));
	h = _mm_add_ps(h, _mm_movehl_ps(h, h));
	h = _mm_add_ss(h, _mm_shuffle_ps(h, h, 1));
	s = _mm_cvtss_f32(h);
	for (; i < d; i++)
		s += q[i] * v[i];
	return s;
}
#endif

/*
 * Estimate each candidate again from its 8-bit vector, reading the list's copy in one pass, so that the exact ranking
 * fetches few rows. The 8-bit estimate is off by <q, x - x~>; its margin is `margin` standard deviations, |q| |x - x~| /
 * sqrt(d) each (errors of rounding, independent of the question), written into sc so that unit * sc is that margin.
 * Members added since packing are not in the copy and keep their first estimate.
 */
static void
refine(TopState *s, Relation rel, Relation index, int32 list, const float *q, int d, int idw, double margin, double unit, double shift)
{
	AttrNumber	a_ids = need_column(rel, "ids", BYTEAOID), a_v = need_column(rel, "v", BYTEAOID);
	float		(*dot8) (const float *, const signed char *, int) = dot_f_i8_plain;
	Size		ent = COPY_ENTRY(d);
	double		qn2 = 0, sd;
	IdSet		set;
	ScanKeyData sk;
	TupleTableSlot *slot = table_slot_create(rel, NULL);
	IndexScanDesc scan = BEGIN_SCAN(rel, index, 1);
	int			i;

#ifdef HAVE_X86
	if (scan_chunk == scan_avx2 && __builtin_cpu_supports("fma"))
		dot8 = dot_f_i8_avx2;
#endif
	for (i = 0; i < d; i++)
		qn2 += (double) q[i] * q[i];
	sd = sqrt(qn2) / sqrt((double) d);	/* one standard deviation per unit of |x - x~| */
	set_init(&set, s->n);
	for (i = 0; i < s->n; i++)
		set_add(&set, id_stored((const unsigned char *) s->ids + (Size) i * s->idw, idw), i);
	ScanKeyInit(&sk, 1, BTEqualStrategyNumber, F_INT4EQ, Int32GetDatum(list));
	index_rescan(scan, &sk, 1, NULL, 0);
	while (index_getnext_slot(scan, ForwardScanDirection, slot))
	{
		bool		n1, n2;
		Datum		di = slot_getattr(slot, a_ids, &n1), dv = slot_getattr(slot, a_v, &n2);
		bytea	   *ids, *vs;
		int			n, j;

		if (n1 || n2)
			continue;
		ids = DatumGetByteaPP(di);
		vs = DatumGetByteaPP(dv);
		n = (int) (VARSIZE_ANY_EXHDR(ids) / idw);
		if (VARSIZE_ANY_EXHDR(vs) != (Size) n * ent)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a part of a list's 8-bit copy is damaged")));
		for (j = 0; j < n; j++)
		{
			uint32		h = set_find(&set, id_stored((const unsigned char *) VARDATA_ANY(ids) + (Size) j * idw, idw));
			const unsigned char *e = (const unsigned char *) VARDATA_ANY(vs) + (Size) j * ent;
			double		dot;
			int			m = set.val[h];

			if (m < 0)
				continue;		/* not a candidate */
			dot = (double) get_f4(e) * dot8(q, (const signed char *) (e + COPY_HEAD), d);
			s->est[m] = (float4) ((s->metric == METRIC_COSINE ? 2 * (1 - dot) : s->metric == METRIC_IP ? -2 * dot : qn2 + get_f4(e + 8) - 2 * dot) + shift);
			s->sc[m] = (float4) (2 * margin * sd * get_f4(e + 4) / unit);
		}
	}
	index_endscan(scan);
	ExecDropSingleTupleTableSlot(slot);
}

/* ---- The whole search ---- */

/*
 * Is fn a distance function: written in C, two arguments of type vec, float8 result, and may the user call it? It gets to
 * see vectors before any policy has been asked, so it must not be something a user can write: only superusers add C functions.
 */
static void
check_distance(Oid fn, Oid vec)
{
	HeapTuple	t = SearchSysCache1(PROCOID, ObjectIdGetDatum(fn));
	Form_pg_proc p;
	bool		ok;

	if (!HeapTupleIsValid(t))
		ereport(ERROR, (errcode(ERRCODE_UNDEFINED_FUNCTION), errmsg("vectorlists: no function with oid %u", fn)));
	p = (Form_pg_proc) GETSTRUCT(t);
	ok = p->pronargs == 2 && p->proargtypes.values[0] == vec && p->proargtypes.values[1] == vec && p->prorettype == FLOAT8OID &&
		!p->proretset && p->prokind == PROKIND_FUNCTION && p->prolang == ClanguageId;
	ReleaseSysCache(t);
	if (!ok)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: %s is not a distance between two such vectors", format_procedure(fn))));
#if PG_VERSION_NUM >= 160000
	if (object_aclcheck(ProcedureRelationId, fn, GetUserId(), ACL_EXECUTE) != ACLCHECK_OK)
#else
	if (pg_proc_aclcheck(fn, GetUserId(), ACL_EXECUTE) != ACLCHECK_OK)
#endif
		aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_FUNCTION, get_func_name(fn));
}

/*
 * _search(index name, version bigint, list int,                         the index and the list's number
 *         dir bytea, addrs bytea, added_ids bytea, added_codes bytea, removed bytea, copied boolean,   the list, as stored
 *         question real[], query vector or halfvec,                     the question twice: as numbers, and as pgvector has it
 *         k int, budget int, pool int, margin float8, per int,          answers; members to scan; estimates to keep; error margin
 *         lists regclass, lists_index regclass, copy regclass, copy_index regclass, changes regclass, changes_index regclass,
 *         row_table regclass, id_index regclass, id_column name, vector_column name, distance regprocedure,
 *         again boolean,                                                some members are packed twice, and only the newest copy counts
 *         OUT ids, OUT distances float8[])
 *
 * One search of one list, for the function that create_index() makes for each index. Returns the k nearest members,
 * nearest first. It sees exactly what the statement's snapshot sees: the packed list, the packed additions and the list
 * of removals (columns of the list's own row), and the changes not packed yet.
 */
PG_FUNCTION_INFO_V1(vectorlists_search);
Datum
vectorlists_search(PG_FUNCTION_ARGS)
{
	GroupCodes *g = get_group_codes(PG_GETARG_NAME(0), PG_GETARG_INT64(1));
	bool		both = PG_NARGS() > 28;	/* the members that are in a second list too */
	bool		again = !both && PG_GETARG_BOOL(27);
	int32		list = PG_GETARG_INT32(2), list2 = both ? PG_GETARG_INT32(27) : 0;
	Dir		   *dir = get_dir(PG_GETARG_DATUM(3), g->k, NULL), *dir2 = NULL;
	bool		copied = PG_GETARG_BOOL(8);
	Datum		qv = PG_GETARG_DATUM(10);
	int			k = PG_GETARG_INT32(11), pool = PG_GETARG_INT32(13), per = PG_GETARG_INT32(15);
	int64		budget = PG_GETARG_INT32(12);
	float8		margin = PG_GETARG_FLOAT8(14);
	Oid			fn = PG_GETARG_OID(26), idt, vect;
	Snapshot	snap = GetActiveSnapshot();
	Relation	lists, lists_index, changes, changes_index, rows, id_index;
	IndexScanDesc id_scan = NULL;
	TupleTableSlot *slot = NULL;
	FmgrInfo	dist_fn;
	TupleDesc	td, td_rows;
	AttrNumber	a_id, a_v;
	RegProcedure id_eq;
	BlockNumber nblocks;
	Buffer	   *hints;
	TopState	s;
	Best		best;
	IdSet		seen, gone;
	Hit		   *res;
	float	   *q;
	const float4 *q0;
	double		scale, unit = 0, shift;
	float4	   *lb;
	int		   *order;
	int			d, idw, stride, bpc, nchunks, i, next = 0, nres = 0, nout, nadd = 0, nadd_cap = 0, ntail = 0;
	IdKey	   *add = NULL;
	bytea	   *tail = PG_GETARG_BYTEA_PP(5), *rem = PG_GETARG_BYTEA_PP(7);
	bool		use_bound, done = false, hide, visible = false;
	Datum		vals[2], *oi, *od;
	bool		nulls[2] = {false, false};

	if (k < 1 || k > 100000)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: k must be between 1 and 100000")));
	if (pool < 1 || pool > MAX_KEEP || budget < 1 || per < BLOCK || per % BLOCK != 0 || !(margin >= 0))
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: budget and pool must be positive and margin not negative")));
	pool = Max(pool, k);

	/* The question, as the vectors were coded: unit length for cosine */
	q0 = real_array(PG_GETARG_ARRAYTYPE_P(9), &d, "the question");
	if (d != g->d)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: the question has %d dimensions and the index %d", d, g->d)));
	scale = scale_for(q0, d, g->metric);
	q = (float *) palloc(sizeof(float) * d);
	for (i = 0; i < d; i++)
		q[i] = (float) (q0[i] * scale);

	/* The rows table: its id column gives the width of the stored ids */
	idt = get_atttype(PG_GETARG_OID(22), get_attnum(PG_GETARG_OID(22), NameStr(*PG_GETARG_NAME(24))));
	idw = idt == INT4OID ? 4 : idt == INT8OID ? 8 : idt == UUIDOID ? 16 : 0;
	if (idw == 0)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: the id column must be integer, bigint or uuid")));
	id_eq = idw == 4 ? F_INT4EQ : idw == 8 ? F_INT8EQ : F_UUID_EQ;
	stride = idw + TID_BYTES;
	open_pair(PG_GETARG_OID(22), PG_GETARG_OID(23), idt, InvalidOid, &rows, &id_index);
	a_id = need_column(rows, NameStr(*PG_GETARG_NAME(24)), idt);
	a_v = need_column(rows, NameStr(*PG_GETARG_NAME(25)), InvalidOid);
	td_rows = RelationGetDescr(rows);
	vect = TupleDescAttr(td_rows, a_v - 1)->atttypid;
	if (get_fn_expr_argtype(fcinfo->flinfo, 10) != vect)
		ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("vectorlists: the question is not of the vector column's type")));
	if (id_index->rd_index->indkey.values[0] != a_id || !id_index->rd_index->indisunique || id_index->rd_index->indnkeyatts != 1)
		ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("vectorlists: \"%s\" is not a unique index on the id column", RelationGetRelationName(id_index))));
	check_distance(fn, vect);
	fmgr_info(fn, &dist_fn);
	/*
	 * When a policy hides rows from this user, the caller looks the ids up in the table and measures again. The distances to
	 * hidden rows stay here: enough of them would tell the vector.
	 */
	hide = check_enable_rls(RelationGetRelid(rows), InvalidOid, true) == RLS_ENABLED;
	if (get_call_result_type(fcinfo, NULL, &td) != TYPEFUNC_COMPOSITE || get_element_type(TupleDescAttr(td, 0)->atttypid) != idt)
		ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("vectorlists: the result does not hold the id column's type")));

	/* Scan: the packed list, then the members packed since */
	memset(&s, 0, sizeof(s));
	question_tables(q, g->metric == METRIC_IP ? NULL : g->mean, d, g->bits, &s);
	s.r = pool;
	s.idw = stride;
	s.metric = g->metric;
	s.cap = Min(pool, 1024);
	s.est = (float4 *) palloc(sizeof(float4) * s.cap);
	s.ids = (char *) palloc((Size) stride * s.cap);
	/* From twice pgvector's distance (its square for l2) to the units of the estimate: - |x|^2, or for inner product + 2 <mean, q> */
	shift = -(double) s.xn2;
	if (g->metric == METRIC_IP)
	{
		s.no_a = true;
		for (i = 0, shift = 0; i < d; i++)
			shift += 2 * (double) g->mean[i] * q[i];
	}
	use_bound = margin > 0 && d > 1;
	if (use_bound)
	{
		s.d = CODE_DIMS(g->bits, d);
		s.sc = (float4 *) palloc(sizeof(float4) * s.cap);
		unit = margin * 2 * sqrt((double) s.xn2) / sqrt((double) s.d - 1);
	}
	bpc = per / BLOCK;
	if ((dir->start[dir->m] + per - 1) / per > INT_MAX / 64)
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a list's directory is damaged")));
	nchunks = (int) ((dir->start[dir->m] + per - 1) / per);
	/* The changes not packed yet: 'a member was added or its vector changed' and 'a member was removed' */
	open_pair(PG_GETARG_OID(20), PG_GETARG_OID(21), INT4OID, idt, &changes, &changes_index);
	need_own(changes, PG_GETARG_NAME(0), "_changes");
	check_list_visible(changes, PG_GETARG_NAME(0), list, &visible);
	{
		AttrNumber	c_id = need_column(changes, "id", idt), c_op = need_column(changes, "op", CHAROID);
		IndexScanDesc scan = BEGIN_SCAN(changes, changes_index, 1);
		TupleTableSlot *cs = table_slot_create(changes, NULL);
		ScanKeyData sk;
		IdKey	   *del = NULL;
		int			ndel = 0, del_cap = 0, nrem = (int) (VARSIZE_ANY_EXHDR(rem) / idw);

		if (both)				/* the caller has worked out what the changes of both lists come to */
		{
			ArrayType  *ex = PG_GETARG_ARRAYTYPE_P(31);
			Datum	   *e;
			bool	   *en;
			int			ne;

			deconstruct_array(ex, idt, idw == 16 ? UUID_LEN : idw, idw == 4 || (idw == 8 && FLOAT8PASSBYVAL),
							  idw == 4 ? TYPALIGN_INT : idw == 8 ? TYPALIGN_DOUBLE : TYPALIGN_CHAR, &e, &en, &ne);
			add = (IdKey *) alloc_big(sizeof(IdKey) * ((Size) ne + 1));
			for (i = 0; i < ne; i++)
				if (!en[i])
					add[nadd++] = id_of_datum(e[i], idw);
		}
		ScanKeyInit(&sk, 1, BTEqualStrategyNumber, F_INT4EQ, Int32GetDatum(list));
		index_rescan(scan, &sk, 1, NULL, 0);
		while (!both && index_getnext_slot(scan, ForwardScanDirection, cs))
		{
			bool		n1, n2, del_op;
			Datum		id = slot_getattr(cs, c_id, &n1), op = slot_getattr(cs, c_op, &n2);
			IdKey	  **to;
			int		   *n, *cap;

			if (n1 || n2)
				continue;
			del_op = DatumGetChar(op) == '-';
			to = del_op ? &del : &add;
			n = del_op ? &ndel : &nadd;
			cap = del_op ? &del_cap : &nadd_cap;
			if (*n == *cap)
			{
				*cap = Max(64, 2 * *cap);
				*to = *to ? (IdKey *) repalloc_huge(*to, sizeof(IdKey) * (Size) *cap) : (IdKey *) alloc_big(sizeof(IdKey) * (Size) *cap);
			}
			(*to)[(*n)++] = id_of_datum(id, idw);
		}
		index_endscan(scan);
		ExecDropSingleTupleTableSlot(cs);
		/* What must not take a place in the pool: members that left, members to be ranked exactly, and outdated copies */
		if (again)
			ntail = (int) (VARSIZE_ANY_EXHDR(tail) / stride);
		if (nrem + ndel + nadd + ntail > 0)
		{
			set_init(&gone, (Size) nrem + ndel + nadd + ntail);
			for (i = 0; i < nrem; i++)
				set_add(&gone, id_stored((const unsigned char *) VARDATA_ANY(rem) + (Size) i * idw, idw), 0);
			for (i = 0; i < ndel; i++)
				set_add(&gone, del[i], 0);
			for (i = 0; i < nadd; i++)
				set_add(&gone, add[i], 0);
			s.tail = (const unsigned char *) VARDATA_ANY(tail);
			for (i = ntail - 1; i >= 0; i--)		/* the newest copy first: set_add() leaves an id that is there as it is */
			{
				const unsigned char *p = s.tail + (Size) i * stride;

				if (p[idw + 4] != 0 || p[idw + 5] != 0)		/* not an empty place */
					set_add(&gone, id_stored(p, idw), i + 1);
			}
			s.skip = &gone;
		}
	}
	index_close(changes_index, NoLock);
	table_close(changes, NoLock);

	if (both)
	{
		Addrs	   *ad = get_addrs(PG_GETARG_DATUM(4), NULL), *ad2 = get_addrs(PG_GETARG_DATUM(29), ad);
		bool		visible2 = false;

		dir2 = get_dir(PG_GETARG_DATUM(28), g->k, dir);
		if ((dir2->start[dir2->m] + per - 1) / per > INT_MAX / 64)
			ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: a list's directory is damaged")));
		open_pair(PG_GETARG_OID(16), PG_GETARG_OID(17), INT4OID, INT4OID, &lists, &lists_index);
		need_own(lists, PG_GETARG_NAME(0), "_lists");
		check_list_visible(lists, PG_GETARG_NAME(0), list, &visible);
		check_list_visible(lists, PG_GETARG_NAME(0), list2, &visible2);
		if (dir2->start[dir2->m] < dir->start[dir->m])	/* scan the codes of the shorter list */
		{
			scan_both(&s, g, q, budget, per, idw, lists, lists_index, list2, dir2, ad2, list, dir, ad);
			list = list2;
			copied = PG_GETARG_BOOL(30);
		}
		else
			scan_both(&s, g, q, budget, per, idw, lists, lists_index, list, dir, ad, list2, dir2, ad2);
		index_close(lists_index, NoLock);
		table_close(lists, NoLock);
	}
	else if (nchunks > 0)
	{
		Size		nmark = (Size) nchunks * bpc;
		bool	   *take = (bool *) palloc_extended(nmark, MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

		choose_blocks(g, dir, q, budget, per, take, nmark);
		open_pair(PG_GETARG_OID(16), PG_GETARG_OID(17), INT4OID, INT4OID, &lists, &lists_index);
		need_own(lists, PG_GETARG_NAME(0), "_lists");
		check_list_visible(lists, PG_GETARG_NAME(0), list, &visible);
		scan_list(&s, lists, lists_index, list, get_addrs(PG_GETARG_DATUM(4), NULL), take, nchunks, bpc);
		index_close(lists_index, NoLock);
		table_close(lists, NoLock);
	}
	{
		bytea	   *codes = PG_GETARG_BYTEA_PP(6);

		if (!both && VARSIZE_ANY_EXHDR(tail) > 0)
			scan_run(&s, chunk_members(tail, codes, stride, s.w), (const unsigned char *) VARDATA_ANY(tail), (const unsigned char *) VARDATA_ANY(codes));
	}
	pool_cut(&s);

	/* Short lists with an 8-bit copy: better estimates for the candidates */
	if (copied && use_bound && unit > 0 && s.n > 0)
	{
		Relation	copy, copy_index;

		open_pair(PG_GETARG_OID(18), PG_GETARG_OID(19), INT4OID, INT4OID, &copy, &copy_index);
		need_own(copy, PG_GETARG_NAME(0), "_copy");
		check_list_visible(copy, PG_GETARG_NAME(0), list, &visible);
		refine(&s, copy, copy_index, list, q, d, idw, margin, unit, shift);
		index_close(copy_index, NoLock);
		table_close(copy, NoLock);
	}

	/*
	 * Order: by the lower bound, estimate - margin * error scale (the 1-bit estimate's error, from RaBitQ:
	 * 2 |x| sqrt(B^2 d - A) / sqrt(d - 1) per standard deviation), else by the estimate.
	 */
	order = (int *) alloc_big(sizeof(int) * ((Size) s.n + 1));
	lb = (float4 *) alloc_big(sizeof(float4) * ((Size) s.n + 1));
	for (i = 0; i < s.n; i++)
		lb[i] = use_bound ? (float4) (s.est[i] - unit * s.sc[i]) : s.est[i];
	order_by(lb, s.n, order);

	/* The exact ranking */
	nblocks = RelationGetNumberOfBlocks(rows);
	hints = page_hints(rows, nblocks);
	res = (Hit *) alloc_big(sizeof(Hit) * ((Size) s.n + nadd + 1));
	best.v = (float8 *) palloc(sizeof(float8) * (k + 1));
	best.n = 0;
	best.k = k;
	set_init(&seen, (Size) s.n + nadd);

/*
 * The exact distance goes into the k best in the units of the estimate: |v - q|^2 - |x|^2, for cosine 2 * distance - |x|^2,
 * for inner product 2 * distance + 2 <mean, q>.
 * A cosine that is not a number (a vector of length zero) ranks last, as in ORDER BY.
 */
#define FOUND(key, dd) do { \
		double dd_ = (dd); \
		if (isnan(dd_)) \
			dd_ = get_float8_infinity(); \
		res[nres].id = (key); \
		res[nres++].dist = dd_; \
		if (use_bound) \
			best_add(&best, (s.metric == METRIC_L2 ? dd_ * dd_ : 2 * dd_) + shift); \
	} while (0)

/* the row with this id, through the index: for rows whose address is not known or no longer right */
#define FETCH_BY_ID(key, ok) do { \
		ScanKeyData sk_; \
		if (id_scan == NULL) \
		{ \
			id_scan = BEGIN_SCAN(rows, id_index, 1); \
			slot = table_slot_create(rows, NULL); \
		} \
		ScanKeyInit(&sk_, 1, BTEqualStrategyNumber, id_eq, id_to_datum(key, idw)); \
		index_rescan(id_scan, &sk_, 1, NULL, 0); \
		(ok) = index_getnext_slot(id_scan, ForwardScanDirection, slot); \
	} while (0)

	for (i = 0; i < nadd; i++)
	{
		bool		ok, isnull;
		Datum		v;

		set_add(&seen, add[i], 1);
		FETCH_BY_ID(add[i], ok);
		if (!ok)
			continue;
		v = slot_getattr(slot, a_v, &isnull);
		if (!isnull)
			FOUND(add[i], DatumGetFloat8(FunctionCall2Coll(&dist_fn, InvalidOid, v, qv)));
		if (i % 64 == 0)
			CHECK_FOR_INTERRUPTS();
	}

#define CAND(i) ((const unsigned char *) s.ids + (Size) (i) * stride)
#define CAND_BLK(i) get_be32(CAND(i) + idw)
#define CAND_OFF(i) ((OffsetNumber) ((CAND(i)[idw + 4] << 8) | CAND(i)[idw + 5]))
	for (i = 0; i < BATCH && i < s.n; i++)
		peek_page(hints[Min(CAND_BLK(order[i]), nblocks)], CAND_OFF(order[i]));
	while (!done && next < s.n)
	{
		int			m[BATCH], nb = 0;
		IdKey		id[BATCH];
		Buffer		buf[BATCH];
		OffsetNumber off[BATCH];

		/* choose: candidates come nearest first, so the first one that cannot reach the k best ends the search */
		while (nb < BATCH && next < s.n)
		{
			int			c = order[next];

			if (use_bound && best.n == k && lb[c] > best.v[0])
			{
				done = true;
				break;
			}
			next++;
			id[nb] = id_stored(CAND(c), idw);
			if (!set_add(&seen, id[nb], 1))		/* a member stored under two groups is met twice */
				continue;
			m[nb++] = c;
		}
		for (i = 0; i < nb; i++)
		{
			BlockNumber blk = CAND_BLK(m[i]);

			off[i] = CAND_OFF(m[i]);
			buf[i] = blk < nblocks && off[i] >= FirstOffsetNumber ? pin_page(rows, blk, &hints[blk]) : InvalidBuffer;
		}
		for (i = 0; i < AHEAD && i < nb; i++)
			peek_row(buf[i], off[i]);
		for (i = next; i < next + BATCH && i < s.n; i++)
			peek_page(hints[Min(CAND_BLK(order[i]), nblocks)], CAND_OFF(order[i]));
		for (i = 0; i < nb; i++)
		{
			bool		ok = false, isnull;
			Datum		v;

			if (use_bound && best.n == k && lb[m[i]] > best.v[0])
			{
				done = true;
				break;
			}
			if (i + AHEAD < nb)
				peek_row(buf[i + AHEAD], off[i + AHEAD]);
			if (BufferIsValid(buf[i]))
			{
				HeapTupleData tup;
				ItemPointerData tid;

				ItemPointerSet(&tid, CAND_BLK(m[i]), off[i]);
				if (fetch_in_buffer(rows, buf[i], &tid, snap, &tup))
				{
					Datum		rid = heap_getattr(&tup, a_id, td_rows, &isnull);

					if (!isnull)
					{
						IdKey		rk = id_of_datum(rid, idw);

						ok = ID_SAME(rk, id[i]);
					}
					if (ok)
					{
						v = heap_getattr(&tup, a_v, td_rows, &isnull);
						if (!isnull)
							FOUND(id[i], DatumGetFloat8(FunctionCall2Coll(&dist_fn, InvalidOid, v, qv)));
					}
				}
			}
			if (!ok)			/* updated or moved since it was packed, or deleted */
			{
				FETCH_BY_ID(id[i], ok);
				if (ok)
				{
					v = slot_getattr(slot, a_v, &isnull);
					if (!isnull)
						FOUND(id[i], DatumGetFloat8(FunctionCall2Coll(&dist_fn, InvalidOid, v, qv)));
				}
			}
		}
		for (i = 0; i < nb; i++)
			if (BufferIsValid(buf[i]))
				ReleaseBuffer(buf[i]);
		CHECK_FOR_INTERRUPTS();
	}
	if (id_scan)
	{
		index_endscan(id_scan);
		ExecDropSingleTupleTableSlot(slot);
	}
	index_close(id_index, NoLock);
	table_close(rows, NoLock);

	sort_hits(res, nres);
	nout = Min(nres, k);
	oi = (Datum *) palloc(sizeof(Datum) * (nout + 1));
	od = (Datum *) palloc(sizeof(Datum) * (nout + 1));
	for (i = 0; i < nout; i++)
	{
		oi[i] = id_to_datum(res[i].id, idw);
		od[i] = Float8GetDatum(hide ? 0 : isinf(res[i].dist) && s.metric == METRIC_COSINE ? get_float8_nan() : res[i].dist);
	}
	vals[0] = PointerGetDatum(id_array(oi, nout, idw));
	vals[1] = PointerGetDatum(construct_array(od, nout, FLOAT8OID, 8, FLOAT8PASSBYVAL, TYPALIGN_DOUBLE));
	PG_RETURN_DATUM(HeapTupleGetDatum(heap_form_tuple(BlessTupleDesc(td), vals, nulls)));
#undef FOUND
#undef FETCH_BY_ID
#undef CAND
#undef CAND_BLK
#undef CAND_OFF
}

/*
 * unpack(ids bytea, bytes per entry int): the ids at the start of each entry, for upkeep and for checks. Where a row address
 * follows the id, the address (0,0) marks an empty place.
 */
static Datum
unpack(FunctionCallInfo fcinfo, int idw)
{
	bytea	   *ids = PG_GETARG_BYTEA_PP(0);
	int			stride = PG_GETARG_INT32(1);
	Size		n, i, m = 0;
	const unsigned char *p = (const unsigned char *) VARDATA_ANY(ids);
	Datum	   *el;

	if (stride < idw || VARSIZE_ANY_EXHDR(ids) % stride != 0)
		ereport(ERROR, (errcode(ERRCODE_DATA_CORRUPTED), errmsg("vectorlists: %zu bytes do not hold whole entries of %d bytes", (Size) VARSIZE_ANY_EXHDR(ids), stride)));
	n = VARSIZE_ANY_EXHDR(ids) / stride;
	el = (Datum *) alloc_big(sizeof(Datum) * (n + 1));
	for (i = 0; i < n; i++, p += stride)
		if (stride < idw + TID_BYTES || p[idw + 4] != 0 || p[idw + 5] != 0)
			el[m++] = id_to_datum(id_stored(p, idw), idw);
	PG_RETURN_ARRAYTYPE_P(id_array(el, (int) m, idw));
}

PG_FUNCTION_INFO_V1(vectorlists_unpack4);
Datum
vectorlists_unpack4(PG_FUNCTION_ARGS)
{
	return unpack(fcinfo, 4);
}

PG_FUNCTION_INFO_V1(vectorlists_unpack8);
Datum
vectorlists_unpack8(PG_FUNCTION_ARGS)
{
	return unpack(fcinfo, 8);
}

PG_FUNCTION_INFO_V1(vectorlists_unpack16);
Datum
vectorlists_unpack16(PG_FUNCTION_ARGS)
{
	return unpack(fcinfo, 16);
}
