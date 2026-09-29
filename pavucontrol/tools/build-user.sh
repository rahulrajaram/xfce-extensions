#!/usr/bin/env bash
#
# build-user.sh - build, stage and self-check the patched pavucontrol.
#
# This script NEVER installs anything on the host.  It runs a clean,
# network-less build inside the pinned sandbox image and leaves a deployable
# subset under pavucontrol/build-user/deploy/:
#
#     build-user/deploy/bin/pavucontrol
#     build-user/deploy/share/pavucontrol/pavucontrol.glade
#
# The full `make install DESTDIR=` tree is left under build-user/stage/ and the
# logs (configure.log, make.log, install.log, version.log) under build-user/.
# Nothing outside build-user/ is written.
#
# Usage:
#     tools/build-user.sh [--prefix DIR]
#
# --prefix is the final runtime install prefix compiled into the binary; the
# default is "$HOME/.local".  It must be an absolute path without "..".
# LOCALEDIR is compiled as /usr/share/locale (system translation catalogues)
# and translations are deliberately not staged.  Note: this project's
# src/Makefile.in hardcodes `localedir = $(datadir)/locale`, so autoconf's
# --localedir option is accepted but ignored; the value is set as a make
# variable instead.
#
# Inside the container the source is fixed at /work (the mounted component)
# and the build root at /work/build-user.  Neither is configurable from the
# host, and the script refuses to clean anything else.
#
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

IMAGE=xfce-pavucontrol-debug:5.0
PREFIX="${HOME}/.local"
IN_CONTAINER=0

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix)
            [ "$#" -ge 2 ] || { echo "build-user.sh: --prefix requires an argument" >&2; exit 2; }
            PREFIX=$2; shift 2 ;;
        --in-container)   # internal: docker entrypoint only, not for host use
            IN_CONTAINER=1; shift ;;
        --help|-h) usage; exit 0 ;;
        *) echo "build-user.sh: unknown option: $1" >&2; exit 2 ;;
    esac
done

case "$PREFIX" in
    /*) ;;
    *) echo "build-user.sh: --prefix must be an absolute path (got '$PREFIX')" >&2; exit 2 ;;
esac
case "$PREFIX" in
    */../*|*/..|*//*) echo "build-user.sh: --prefix must not contain '..' or '//' (got '$PREFIX')" >&2; exit 2 ;;
esac
[ "$PREFIX" != "/" ] || { echo "build-user.sh: --prefix must not be /" >&2; exit 2; }

if [ "$IN_CONTAINER" -eq 0 ]; then
    command -v docker >/dev/null 2>&1 || { echo "build-user.sh: docker not found" >&2; exit 3; }
    if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
        echo "build-user.sh: image '$IMAGE' not found." >&2
        echo "               Build it once with: docker build -t $IMAGE '$SRC_ROOT/tools/'" >&2
        exit 3
    fi
    # Exactly the agreed confinement: no network, no capabilities, no
    # privilege escalation, 2 GiB / 2 CPUs, non-root user, and only the
    # component source mounted (at /work).
    exec docker run --rm \
        --init \
        --network none \
        --cap-drop ALL \
        --security-opt no-new-privileges \
        --memory 2g \
        --cpus 2 \
        --user 1000:1000 \
        -v "$SRC_ROOT:/work" \
        -w /work \
        "$IMAGE" \
        bash /work/tools/build-user.sh --in-container --prefix "$PREFIX"
fi

# ---------------------------------------------------------------------------
# Container body.  Paths are fixed here on purpose: this branch is only valid
# with the component mounted at /work, and it may only clean /work/build-user.
# ---------------------------------------------------------------------------
SRC=/work
BUILD_ROOT=/work/build-user
BUILD=$BUILD_ROOT/build
SRCCOPY=$BUILD_ROOT/src
STAGE=$BUILD_ROOT/stage
DEPLOY=$BUILD_ROOT/deploy
GLADE_REL=share/pavucontrol/pavucontrol.glade
LOCALEDIR=/usr/share/locale
STEP_TIMEOUT=180

step() { printf '\n==> %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

[ "$SRC_ROOT" = "$SRC" ] || die "--in-container is internal; the component must be mounted at $SRC (got $SRC_ROOT)"
[ -f "$SRC/configure.ac" ] || die "$SRC is not the pavucontrol source tree (no configure.ac)"
[ -d "$SRC/src" ] || die "$SRC/src is missing"
[ "$BUILD_ROOT" = "$SRC/build-user" ] || die "internal build root mismatch: $BUILD_ROOT"
[ "$BUILD_ROOT" = /work/build-user ] || die "refusing to clean unexpected build root: $BUILD_ROOT"
[ ! -L "$BUILD_ROOT" ] || die "refusing to clean symlinked build root: $BUILD_ROOT"

step "clean source copy (generated outputs excluded)"
rm -rf "$BUILD_ROOT"
mkdir -p "$SRCCOPY" "$BUILD"
tar -C "$SRC" \
    --exclude=./build-user \
    --exclude=./build-probe \
    --exclude=./build-channelmap-test \
    --exclude=./.pc \
    --exclude=./.git \
    --exclude='./*.log' \
    --exclude=./config.h \
    --exclude=./config.status \
    --exclude=./stamp-h1 \
    --exclude=./Makefile \
    --exclude=./src/Makefile \
    --exclude=./doc/Makefile \
    --exclude=./po/Makefile \
    --exclude='*.o' \
    --exclude=./src/pavucontrol \
    --exclude='*.gmo' \
    --exclude='*.mo' \
    --exclude=./.deps \
    --exclude='*/.deps' \
    --exclude=./po/.intltool-merge-cache \
    -cf - . | tar -C "$SRCCOPY" -xf -

step "configure (out-of-tree, prefix=$PREFIX)"
( cd "$BUILD" && timeout "$STEP_TIMEOUT" "$SRCCOPY/configure" --prefix="$PREFIX" ) \
    > "$BUILD_ROOT/configure.log" 2>&1 \
    || { tail -25 "$BUILD_ROOT/configure.log"; die "configure failed (see build-user/configure.log)"; }

step "make -j2 (localedir=$LOCALEDIR)"
( cd "$BUILD" && timeout "$STEP_TIMEOUT" make -j2 localedir="$LOCALEDIR" ) > "$BUILD_ROOT/make.log" 2>&1 \
    || { tail -40 "$BUILD_ROOT/make.log"; die "make failed (see build-user/make.log)"; }

step "make install DESTDIR=$STAGE"
( cd "$BUILD" && timeout "$STEP_TIMEOUT" make install DESTDIR="$STAGE" localedir="$LOCALEDIR" ) \
    > "$BUILD_ROOT/install.log" 2>&1 \
    || { tail -25 "$BUILD_ROOT/install.log"; die "make install failed (see build-user/install.log)"; }

step "stage deployable subset (binary + glade only)"
mkdir -p "$DEPLOY/bin" "$DEPLOY/$(dirname "$GLADE_REL")"
install -m 755 "$STAGE$PREFIX/bin/pavucontrol" "$DEPLOY/bin/pavucontrol"
install -m 644 "$STAGE$PREFIX/$GLADE_REL"      "$DEPLOY/$GLADE_REL"

step "self-check: staged files"
[ -x "$DEPLOY/bin/pavucontrol" ] || die "staged binary missing or not executable: $DEPLOY/bin/pavucontrol"
[ -f "$DEPLOY/$GLADE_REL" ] || die "staged glade missing: $DEPLOY/$GLADE_REL"
cmp -s "$DEPLOY/$GLADE_REL" "$SRC/src/pavucontrol.glade" \
    || die "staged glade differs from src/pavucontrol.glade"
echo "OK   staged glade is byte-identical to src/pavucontrol.glade"

step "self-check: compiled-in paths"
grep -aqF -- "$PREFIX/$GLADE_REL" "$DEPLOY/bin/pavucontrol" \
    || die "binary does not contain the final glade path $PREFIX/$GLADE_REL"
echo "OK   GLADE_FILE = $PREFIX/$GLADE_REL"
grep -aqF -- "$LOCALEDIR" "$DEPLOY/bin/pavucontrol" \
    || die "binary does not contain LOCALEDIR=$LOCALEDIR"
echo "OK   LOCALEDIR  = $LOCALEDIR"

step "self-check: --version under private Xvfb (no host display, no audio)"
mkdir -p /tmp/.X11-unix
if ! ver=$(NO_AT_BRIDGE=1 GDK_BACKEND=x11 timeout 120 \
        xvfb-run -a -s "-screen 0 1024x768x24" \
        "$DEPLOY/bin/pavucontrol" --version 2>"$BUILD_ROOT/version.log"); then
    tail -20 "$BUILD_ROOT/version.log" >&2
    die "--version exited non-zero (see build-user/version.log)"
fi
[ "$ver" = "pavucontrol 5.0" ] || die "--version check failed (got '${ver:-<empty>}')"
echo "OK   --version  = $ver"

step "self-check: ELF runtime dependencies"
ldd_out=$(ldd "$DEPLOY/bin/pavucontrol") || die "ldd failed"
case "$ldd_out" in
    *"not found"*)
        printf '%s\n' "$ldd_out" | grep 'not found'
        die "unresolved runtime library dependencies";;
esac
echo "OK   ELF runtime deps resolved"

step "artifacts"
( cd "$BUILD_ROOT" && find deploy -type f | sort )
echo
echo "deployable:"
echo "  $DEPLOY/bin/pavucontrol"
echo "  $DEPLOY/$GLADE_REL"
echo "sha256:"
sha256sum "$DEPLOY/bin/pavucontrol" "$DEPLOY/$GLADE_REL"
echo
echo "build-user.sh: OK (nothing installed on the host)"
