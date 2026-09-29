# pavucontrol (patched fork)

PulseAudio Volume Control 5.0 (GTKmm 3 / C++) with a fix for a stale
channel-map crash when a device reconfigures in place. This directory is the
authoritative source for the patch; everything under `build-user/` is generated
output and is never source.

Status: the full regression runner passes end-to-end (`OVERALL: PASS`: stock
5.0 baseline aborts in both expected ways, all patched scenarios pass), and an
independent review of the production C++ change is ACCEPTed. Coverage is
synthetic packets driven against the real production widgets — **no real audio
server, sound card, or HDMI/DisplayPort hardware has been exercised.** The
test itself is `tests/channelmap_regression.cc`, driven by
`tests/run-channelmap-regression.sh`.

## Provenance

- Upstream: pavucontrol 5.0 (freedesktop.org).
- Debian source package: `pavucontrol 5.0-2`.
- `pavucontrol_5.0.orig.tar.xz` (198320 bytes):
  `sha256 7aea10913916b98f369e20254398e12149a57c971d61018ba826430a0623c56b`
- `pavucontrol_5.0-2.debian.tar.xz`: `sha256 2addba9c4e205bdcf65a0e4b826606ec5dee2f0074b4a3f26aa4bf839123f7b7`
- The pristine 5.0 tree used as the regression baseline lives in the sandbox
  image at `/opt/upstream/pavucontrol-5.0` and must not be modified.

Our local changes comprise the production C++ fix under `src/` (described
below) plus the regression test, the sandbox build/tooling under `tests/` and
`tools/`, and this documentation. Upstream licensing and release files are
intact.

## Root cause

`MainWindow::updateSink()` / `updateSource()` called
`DeviceWidget::setChannelMap()` only when a device widget was *created*. When an
already-known device index later reported a different `pa_channel_map` (HDMI or
DisplayPort receiver switch, ALSA reformatting), the widget kept the old map.
`DeviceWidget::setVolume()` (`src/devicewidget.cc:100` in stock 5.0) then hit
`g_assert(v.channels == channelMap.channels)` and aborted. A same-count map
change did not abort but left stale channel labels and positions.

## Fix

Production C++ only; no assertion was removed or weakened.

- `src/mainwindow.cc` (sink ~571, source ~744): call
  `w->setChannelMap(info.channel_map, ...)` on the existing-device update path
  as well; it is a no-op when the map is unchanged.
- `src/devicewidget.cc` `setChannelMap()`: return early when
  `pa_channel_map_equal()` reports no change.
- On a real change: disconnect a pending `timeoutConnection` so a volume write
  prepared for the old channel count cannot escape; delete the stale
  `channelWidgets[i]` before rebuilding; track `baseVolume` so rebuilt channel
  widgets inherit the device base volume (`src/devicewidget.h`).

## Build (sandbox, no host install)

The build runs in the pinned image `xfce-pavucontrol-debug:5.0`
(`tools/Dockerfile`, Debian 12 slim base pinned by digest) with only this
component mounted, no network, no capabilities, 2 GiB / 2 CPUs, non-root user:

    pavucontrol/tools/build-user.sh [--prefix DIR]

`--prefix` (default `~/.local`) is the final runtime prefix compiled into the
binary: `GLADE_FILE=<prefix>/share/pavucontrol/pavucontrol.glade`. `LOCALEDIR`
is compiled as `/usr/share/locale` so the system translation catalogues are
used and none are staged. The script configures out-of-tree, builds with
`make -j2`, stages with `make install DESTDIR=`, and leaves only:

    pavucontrol/build-user/deploy/bin/pavucontrol
    pavucontrol/build-user/deploy/share/pavucontrol/pavucontrol.glade

It then self-checks the staged pair for real: the glade is compared
byte-for-byte with `src/pavucontrol.glade`, both compiled-in paths are
confirmed in the binary, `--version` is run under a private Xvfb (no host
display, no audio), and `ldd` must resolve every shared library. Nothing is
installed on the host.

## Regression test

`tests/run-channelmap-regression.sh` builds the pristine upstream 5.0 tree and
this tree, compiles `tests/channelmap_regression.cc` against the **production**
objects of each, and requires the baseline to fail in the exact expected way
(specific assertion text, not merely a non-zero exit) and all patched scenarios
to pass. Run it inside the same sandbox (the working tree must be mounted at
`/work`):

    docker run --rm --init --network none --cap-drop ALL \
      --security-opt no-new-privileges --memory 2g --cpus 2 --user 1000:1000 \
      -v "$PWD/pavucontrol:/work" -w /work xfce-pavucontrol-debug:5.0 \
      bash -lc 'mkdir -p /tmp/.X11-unix && bash /work/tests/run-channelmap-regression.sh'

Result is `OVERALL: PASS` only when the stock 5.0 baseline fails as expected
and every patched scenario passes; any other baseline status (timeout, missing
display, link error) is treated as a failure, not as reproduction.

Create `/tmp/.X11-unix` first and run the container with `--init` as shown.
The failure mode looks like a hang inside `xvfb-run` before any test output.
It was reproduced by a reviewer without the `mkdir`, so the exact cause is not
proved; treat the `mkdir` and `--init` as the practical workaround rather than
an explained property of the environment.

## What is and is not verified

Covered: consecutive `updateSink()`/`updateSource()` packets are driven through
real `MainWindow`/`SinkWidget`/`SourceWidget` objects built from the production
glade file, and real widget state is inspected (channel count, container
children, applied volumes, labels, device identity). `-Wl,--wrap=` around
`pa_context_set_sink/source_volume_by_index` proves the write path is exercised
and that no stale write escapes. Scenarios: sink shrink 8->2->8 with a
same-count map change and a stale pending write, positions-only same-count
change, source shrink, and the combined run.

Not covered: any real PulseAudio server, sound card, or HDMI/DisplayPort
device — the `pa_context` is never connected and packets are synthesized. There
is no claim of hardware correctness, and no claim of "no regressions" elsewhere
in the application. A normal desktop run of the built binary against a live
server is still a required manual step.

## Manual deployment and rollback (opt-in)

These steps are **not** automated and are not performed by the build script;
they are an opt-in user-level install. The packaged `/usr/bin/pavucontrol`
remains in place untouched, but it is the unfixed 5.0 build and has a confirmed
crash on the channel-map change described above — being the distro default is
not the same as being known-good here.

Install (user-level, no root):

    install -D -m 755 pavucontrol/build-user/deploy/bin/pavucontrol \
        ~/.local/bin/pavucontrol
    install -D -m 644 pavucontrol/build-user/deploy/share/pavucontrol/pavucontrol.glade \
        ~/.local/share/pavucontrol/pavucontrol.glade

The binary has `~/.local` compiled in, so it must be built with
`--prefix="$HOME/.local"` (the default) for this layout.

Launcher: override the existing menu entry rather than adding a second one.
Use the same basename as the Debian desktop file, so this user-level file wins
over the system one instead of duplicating it:

    cp /usr/share/applications/pavucontrol.desktop \
       ~/.local/share/applications/pavucontrol.desktop

then edit only the `Exec=` line in that copy to the absolute local binary path
(`Exec=/home/<user>/.local/bin/pavucontrol`), keeping whatever arguments the
original line had. Do not rely on `PATH`: the packaged binary also provides
`pavucontrol`, so a bare name picks whichever comes first in the search order.

Point the mixer at the same absolute path. On this host that is the XFCE panel
audio plugin's mixer command, set through the `xfce4-panel` channel:

    xfconf-query -c xfce4-panel -p /plugins/plugin-8/mixer-command \
      -s /home/<user>/.local/bin/pavucontrol

The `/plugins/plugin-8/...` property is specific to this machine's panel
layout — check the plugin id before applying it elsewhere. The
`~/.local/share/applications/pavucontrol.desktop` override path and the
absolute-`Exec` advice are generic.

Rollback:

    rm -f ~/.local/bin/pavucontrol
    rm -f ~/.local/share/pavucontrol/pavucontrol.glade
    rm -f ~/.local/share/applications/pavucontrol.desktop
    xfconf-query -c xfce4-panel -p /plugins/plugin-8/mixer-command \
      -s pavucontrol

Removing the two staged files and the desktop-file override fully undoes the
user-level install; `/usr/bin/pavucontrol` and the packaged
`/usr/share/applications/pavucontrol.desktop` were never modified.
