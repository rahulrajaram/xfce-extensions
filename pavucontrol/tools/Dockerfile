# Reproducible build/debug sandbox for the patched pavucontrol fork.
#
# The base image is pinned by digest (debian:12-slim) so the toolchain and
# library versions used to build and to reproduce the failure never drift.
# The pre-built image already on this machine is tagged:
#
#     xfce-pavucontrol-debug:5.0
#
# and does NOT need to be rebuilt for normal use.  Rebuild only when the
# Debian source or the pinned base digest must change:
#
#     docker build -t xfce-pavucontrol-debug:5.0 pavucontrol/tools/
#
# The image contains a pristine upstream unpack of /opt/upstream/pavucontrol-5.0
# (from `apt-get source pavucontrol=5.0-2`).  That tree is the baseline used by
# the regression harness to demonstrate that stock 5.0 still fails; it must
# remain untouched.  The working source is expected to be bind-mounted at
# /work, so this image intentionally does not contain the local fork.

FROM debian:12-slim@sha256:3783cc01769c7b2b1b83a5c5ad96c815348e28ed7da68e2e3687004faa906251

ENV DEBIAN_FRONTEND=noninteractive

RUN printf '%s\n' 'deb-src [signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] http://deb.debian.org/debian bookworm main' > /etc/apt/sources.list.d/pavucontrol-source.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
    build-essential pkg-config binutils \
    autoconf automake libtool gettext intltool \
    libgtkmm-3.0-dev libpulse-dev libcanberra-gtk3-dev libjson-glib-dev \
    xvfb xauth dbus-x11 pulseaudio gdb \
 && mkdir -p /opt/upstream \
 && cd /opt/upstream && apt-get source pavucontrol=5.0-2 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --uid 1000 --create-home tester

USER tester
WORKDIR /work
ENV HOME=/home/tester
