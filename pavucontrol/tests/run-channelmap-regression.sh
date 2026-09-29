#!/usr/bin/env bash
#
# Build and run the channel-map regression test for pavucontrol.
#
# Runs inside the xfce-pavucontrol-debug:5.0 container, with the patched source
# tree mounted at /work and the pristine 5.0 source at
# /opt/upstream/pavucontrol-5.0.  Those locations are fixed and validated
# below so a stray environment variable cannot redirect the recursive delete
# this script performs.
#
# It builds two variants of the *production* C++ objects:
#   baseline - pristine pavucontrol 5.0 (/opt/upstream), which must abort
#   patched  - /work with the channel-map fix applied, which must pass
#
# then compiles tests/channelmap_regression.cc against each variant and runs
# the scenarios under a per-scenario timeout.  Exit status is 0 only when the
# baseline aborts with the exact expected assertion evidence (not merely any
# nonzero status) and all patched scenarios pass.

set -u
set -o pipefail

WORK=/work
BASE_SRC=/opt/upstream/pavucontrol-5.0
OUT=/work/build-channelmap-test
TEST_SRC=$WORK/tests/channelmap_regression.cc

# Per-scenario wall-clock bound.  The whole run is additionally bounded by the
# caller; a timeout is a failure, never a silent skip.
SCENARIO_TIMEOUT=${SCENARIO_TIMEOUT:-60}

# No core files inside the sandbox: the original application core is preserved
# on the host, and the aborts here are needed only as log evidence.
ulimit -c 0 2>/dev/null || true

fail=0
note() { printf '\n===== %s =====\n' "$*"; }
die() { printf 'FATAL: %s\n' "$*" >&2; exit 3; }
tail_log() { if [ -f "$1" ]; then tail -n 15 "$1"; fi; }
log_has() { grep -qE "$2" "$1"; }

# --------------------------------------------------------------------------
# Fixed locations, checked before anything is built or removed.
note "environment check"
[ "$WORK" = "/work" ] || die "WORK must be /work, got '$WORK'"
[ "$OUT" = "/work/build-channelmap-test" ] ||
    die "OUT must be /work/build-channelmap-test, got '$OUT'"
[ -f "$WORK/configure" ] ||
    die "$WORK is not the pavucontrol source tree (no configure)"
[ -f "$WORK/LICENSE" ] || die "$WORK is missing the release LICENSE input"
[ -f "$TEST_SRC" ] || die "missing regression test $TEST_SRC"
[ -f "$BASE_SRC/configure" ] ||
    die "pristine upstream tree $BASE_SRC is missing configure"
[ -f "$BASE_SRC/src/mainwindow.cc" ] ||
    die "pristine upstream tree $BASE_SRC is missing production sources"

# Guard the recursive clean: fixed literal path, no environment indirection,
# and never the source root itself.
case "$OUT" in
    /work/build-channelmap-test) ;;
    *) die "refusing to clean unexpected OUT=$OUT" ;;
esac
[ "$OUT" != "$WORK" ] || die "refusing to clean the source root"

rm -rf -- "$OUT"
mkdir -p "$OUT/logs" "$OUT/home/.config"
# Xvfb needs a writable socket directory when running as a non-root uid;
# without it a standalone xvfb-run hangs before the test ever starts.
mkdir -p /tmp/.X11-unix

export XDG_CONFIG_HOME=$OUT/home/.config
export NO_AT_BRIDGE=1
export GDK_BACKEND=x11
export LANG=C

# Extract the flags the autotools build uses for the pavucontrol target.
load_flags() {
    local srcdir=$1
    GUILIBS_CFLAGS=$(sed -n 's/^GUILIBS_CFLAGS = //p' "$srcdir/src/Makefile")
    GUILIBS_LIBS=$(sed -n 's/^GUILIBS_LIBS = //p' "$srcdir/src/Makefile")
    PULSE_CFLAGS=$(sed -n 's/^PULSE_CFLAGS = //p' "$srcdir/src/Makefile")
    PULSE_LIBS=$(sed -n 's/^PULSE_LIBS = //p' "$srcdir/src/Makefile")
}

# Build the production objects with GLADE_FILE pointing at the source-tree
# glade file (the app's installed path does not exist inside the sandbox).
build_variant() {
    local name=$1 srcdir=$2
    local log=$OUT/logs/$name-build.log
    local gf="$srcdir/src/pavucontrol.glade"

    note "build $name ($srcdir)"
    ( cd "$srcdir" && ./configure --disable-nls ) >>"$log" 2>&1 || {
        echo "configure failed for $name (see $log)"; return 1; }
    load_flags "$srcdir"
    # Point the compiled-in GLADE_FILE at the source tree; the installed path
    # does not exist in the sandbox.  Overriding gladedir lets the project's
    # own Makefile handle the quoting.
    ( cd "$srcdir" && make clean ) >>"$log" 2>&1
    ( cd "$srcdir" && make -j2 gladedir="$srcdir/src" ) >>"$log" 2>&1 || {
        echo "make failed for $name (see $log)"; tail_log "$log"; return 1; }
    echo "build $name: OK"
    return 0
}

compile_test() {
    local name=$1 srcdir=$2
    local log=$OUT/logs/$name-test-build.log
    local gf="$srcdir/src/pavucontrol.glade"
    load_flags "$srcdir"

    note "compile test against $name"
    g++ -g -O2 -Wall -DHAVE_CONFIG_H -I"$srcdir" -I"$srcdir/src" \
        $GUILIBS_CFLAGS $PULSE_CFLAGS -DGLADE_FILE="\"$gf\"" \
        -c "$TEST_SRC" -o "$OUT/$name-test.o" >>"$log" 2>&1 || {
        echo "test compile failed ($log)"; tail_log "$log"; return 1; }

    local objs
    objs=$(ls "$srcdir"/src/pavucontrol-*.o | grep -vE 'pavuapplication|pavucontrol-pavucontrol\.o')
    g++ -g -o "$OUT/$name-test" "$OUT/$name-test.o" $objs \
        -Wl,--wrap=pa_context_set_sink_volume_by_index \
        -Wl,--wrap=pa_context_set_source_volume_by_index \
        $GUILIBS_LIBS $PULSE_LIBS >>"$log" 2>&1 || {
        echo "test link failed ($log)"; tail_log "$log"; return 1; }
    echo "compile test $name: OK"
    return 0
}

# Run one scenario under a hard wall-clock bound; echoes the exit status.
# timeout(124) and any other abnormal status are reported as-is and fail the
# verdict below.
run_scenario() {
    local name=$1 scenario=$2
    local log=$OUT/logs/$name-$scenario-run.log
    timeout --signal=TERM --kill-after=5s "$SCENARIO_TIMEOUT" \
        xvfb-run -a -s "-screen 0 1024x768x24" "$OUT/$name-test" "$scenario" \
        >"$log" 2>&1
    local rc=$?
    printf '%-9s %-10s exit=%s\n' "$name" "$scenario" "$rc"
    return $rc
}

note "prepare pristine baseline source"
rm -rf -- "$OUT/baseline-src"
cp -r "$BASE_SRC" "$OUT/baseline-src" || { echo "baseline copy failed"; exit 3; }

note "prepare patched source copy"
# Copy only release inputs; skip the generated build trees and logs so they
# cannot be re-copied recursively or confuse the fresh build.
mkdir -p "$OUT/patched-src"
tar -C "$WORK" \
    --exclude=./build-channelmap-test \
    --exclude=./build-user \
    --exclude=./build.log \
    --exclude=./build-patched.log \
    --exclude=./configure.log \
    --exclude=./config.log \
    --exclude=./regression-final.log \
    -cf - . | tar -C "$OUT/patched-src" -xf - || {
    echo "patched copy failed"; exit 3; }

build_variant baseline "$OUT/baseline-src" || fail=1
build_variant patched  "$OUT/patched-src"  || fail=1

if [ "$fail" -ne 0 ]; then
    echo "BUILD FAILURE"
    exit 3
fi

compile_test baseline "$OUT/baseline-src" || fail=1
compile_test patched  "$OUT/patched-src"  || fail=1

if [ "$fail" -ne 0 ]; then
    echo "TEST BUILD FAILURE"
    exit 3
fi

note "scenario results"
run_scenario baseline shrink;    base_shrink=$?
run_scenario baseline samecount; base_same=$?
run_scenario patched  shrink;    pat_shrink=$?
run_scenario patched  samecount; pat_same=$?
run_scenario patched  source;    pat_source=$?
run_scenario patched  all;       pat_all=$?

base_shrink_log=$OUT/logs/baseline-shrink-run.log
base_same_log=$OUT/logs/baseline-samecount-run.log

printf '\n===== verdict =====\n'

# Baseline must abort for the right reason at the right place.  Any other
# nonzero status (timeout 124, unavailable display, link/init error) is not
# evidence that the regression was reproduced.
if [ "$base_shrink" -ne 134 ]; then
    echo "FAIL: baseline shrink exit=$base_shrink (require 134/SIGABRT)"
    tail_log "$base_shrink_log"; fail=1
elif ! log_has "$base_shrink_log" \
        'devicewidget\.cc:[0-9]+:.*assertion failed: \(v\.channels == channelMap\.channels\)'; then
    echo "FAIL: baseline shrink did not hit the production channel-count assertion"
    tail_log "$base_shrink_log"; fail=1
elif ! log_has "$base_shrink_log" 'Bail out!'; then
    echo "FAIL: baseline shrink missing glib 'Bail out!' after the assertion"
    tail_log "$base_shrink_log"; fail=1
else
    echo "OK:   baseline shrink aborts (exit 134) on devicewidget.cc v.channels == channelMap.channels"
fi

# The same-count path aborts in the harness, not in production: the stale
# channel label assertion.  Require the specific file/line/expression.
if [ "$base_same" -ne 134 ]; then
    echo "FAIL: baseline same-count exit=$base_same (require 134/SIGABRT)"
    tail_log "$base_same_log"; fail=1
elif ! log_has "$base_same_log" \
        'ASSERTION FAILED .*channelmap_regression\.cc:[0-9]+:.*channelLabel->get_text\(\)\.find\(pretty\)'; then
    echo "FAIL: baseline same-count did not hit the stale-label assertion"
    tail_log "$base_same_log"; fail=1
else
    echo "OK:   baseline same-count aborts (exit 134) on channelmap_regression.cc:189 stale label"
fi

for pair in "shrink:$pat_shrink" "samecount:$pat_same" "source:$pat_source" "all:$pat_all"; do
    s=${pair%%:*}; rc=${pair#*:}
    if [ "$rc" -eq 0 ]; then
        echo "OK:   patched $s passes"
    else
        echo "FAIL: patched $s failed (exit $rc)"
        tail_log "$OUT/logs/patched-$s-run.log"
        fail=1
    fi
done

# Prove the write-interposition was actually exercised.
if ! log_has "$OUT/logs/patched-all-run.log" 'RESULT: all PASS'; then
    echo "FAIL: patched all scenario did not report 'RESULT: all PASS'"; fail=1
fi
if log_has "$OUT/logs/patched-shrink-run.log" 'show_error'; then
    echo "OK:   fresh volume write reached the production write path (interposed)"
else
    echo "FAIL: write interposition was not exercised"; fail=1
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "OVERALL: PASS"
else
    echo "OVERALL: FAIL"
fi
echo "logs: $OUT/logs"
exit $fail
