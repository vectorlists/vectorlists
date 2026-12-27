EXTENSION = vectorlists
EXTVERSION = 0.1.0
MODULE_big = vectorlists
OBJS = src/vectorlists.o
DATA = sql/vectorlists--$(EXTVERSION).sql

# One build serves every 64-bit processor: on x86-64 the inner loops are compiled twice (plain, and with
# AVX2) and chosen when the library is loaded. No -march flag is needed or wanted.
PG_CFLAGS = -O3 -ffp-contract=off

REGRESS = basics types maintenance security both wide leaving guard
REGRESS_OPTS = --inputdir=test --outputdir=test/out --load-extension=vector
# Sessions that wait for each other, step by step (test/specs)
ISOLATION = revoke_during_update folded_revoke_during_update grant_during_update first_vector_during_grant rebuild_and_old_snapshot
ISOLATION_OPTS = --inputdir=test --outputdir=test/out_steps --load-extension=vector --load-extension=vectorlists

PG_CONFIG ?= pg_config
PGXS := $(shell $(PG_CONFIG) --pgxs)
include $(PGXS)
