#!/usr/bin/env bash
#
# mayhem/build.sh — build cronie's three file-input fuzz targets and its test suite.
#
# Targets are cronie's own CLIs, each reading one untrusted file:
#   anacron -T -S . -t <file>     anacrontab parser (anacron/readtab.c)
#   crontab -T <file>             crontab syntax checker (src/entry.c, src/env.c)
#   cronnext -c -l -t <T> <file>  crontab loader + next-run search (src/user.c, src/cronnext.c)
#
# Two out-of-tree autotools builds from the same generated `configure`:
#   mayhem/build-fuzz  ASan+UBSan (halting) + SanCov + DWARF 3 — the fuzz targets
#   mayhem/build-test  the project's normal flags — what mayhem/test.sh runs (`make check` + KATs)
# Both are configured with sysconfdir=$SRC/mayhem/etc (a committed cron.allow, so `crontab -T` runs as a
# non-root user) and SPOOL_DIR=/tmp (crontab checks that the spool dir exists before -T).
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Generate configure / Makefile.in (all gitignored upstream). Idempotent and offline.
[ -x configure ] && [ -f Makefile.in ] || ./autogen.sh

CONF=(--sysconfdir="$SRC/mayhem/etc" --localstatedir=/tmp SPOOL_DIR=/tmp --without-pam --without-selinux)

# 1) Sanitized fuzz build. -fsanitize=fuzzer-no-link (unconditional) gives the project SanCov edges.
FUZZ="$SRC/mayhem/build-fuzz"
mkdir -p "$FUZZ"
FUZZ_CFLAGS="$SANITIZER_FLAGS -fsanitize=fuzzer-no-link $DEBUG_FLAGS"
"$CC" $FUZZ_CFLAGS -c "$SRC/mayhem/lsan_off.c" -o "$FUZZ/lsan_off.o"
if [ ! -f "$FUZZ/config.status" ]; then
  (cd "$FUZZ" && "$SRC/configure" "${CONF[@]}" CC="$CC" CFLAGS="$FUZZ_CFLAGS" \
      LDFLAGS="$FUZZ_CFLAGS" LIBS="$FUZZ/lsan_off.o")
fi
# -fno-sanitize=pointer-overflow on ONE object, anacron/readtab.o: glibc's obstack_finish() macro
# aligns via `(char *) 0 + offset` (__PTR_ALIGN with a NULL base), which halting UBSan reports on
# EVERY anacrontab line (anacron/readtab.c read_tab_line). readtab.c is the only project file that
# uses <obstack.h>, so it alone is compiled with the check off (on its own compile line, not an
# ignorelist: ccache doesn't hash ignorelist files). Every other object, incl. all of crontab and
# cronnext, keeps pointer-overflow halting. The object is built first (after its generated header),
# so the plain `make` below finds it up to date and only links it. Appended only when sanitizers
# are on, so an empty SANITIZER_FLAGS still builds clean.
if [ -n "$SANITIZER_FLAGS" ]; then
  make -C "$FUZZ" anacron-paths.h
  make -C "$FUZZ" anacron/readtab.o CFLAGS="$FUZZ_CFLAGS -fno-sanitize=pointer-overflow"
fi
make -C "$FUZZ" -j"$MAYHEM_JOBS"
for b in anacron/anacron src/crontab src/cronnext; do
  [ -x "$FUZZ/$b" ] || { echo "missing fuzz target $FUZZ/$b" >&2; exit 1; }
done

# 2) Test/oracle build with the project's normal flags (plus optional COVERAGE_FLAGS).
TEST="$SRC/mayhem/build-test"
mkdir -p "$TEST"
if [ ! -f "$TEST/config.status" ]; then
  (cd "$TEST" && env -u CFLAGS -u LDFLAGS "$SRC/configure" "${CONF[@]}" CC="$CC" \
      CFLAGS="-g -O2 $COVERAGE_FLAGS" LDFLAGS="$COVERAGE_FLAGS")
fi
make -C "$TEST" -j"$MAYHEM_JOBS"
