/*
 * Regression test for pavucontrol channel-map changes on an existing device.
 *
 * The bug: MainWindow::updateSink()/updateSource() only called
 * DeviceWidget::setChannelMap() while creating a device widget.  When the
 * same device later reported a different channel map (for example an HDMI /
 * DisplayPort receiver switching format, or an ALSA device changing its
 * channel count), the widget kept the old map and DeviceWidget::setVolume()
 * asserted `v.channels == channelMap.channels`, aborting pavucontrol.
 * A same-count map change was worse: no crash, but stale channel labels and
 * indexing.
 *
 * This test drives the *production* update path: it builds a real MainWindow
 * from the production glade file and feeds two consecutive pa_sink_info /
 * pa_source_info packets for the same device index through the real
 * MainWindow::updateSink()/updateSource().  It then inspects the real
 * DeviceWidget/ChannelWidget state.
 *
 * Scenarios:
 *   shrink    - 8ch -> 2ch -> same-count changed 8ch map, with a volume write
 *               in flux when the map changes (stale timeout must be retired).
 *   samecount - 8ch map with the same channel *count* but changed positions.
 *   source    - the same shrink path on the source side.
 *   all       - every scenario above.
 *
 * Exit status is 0 only if every assertion holds.  A stock (unpatched) build
 * aborts in shrink/source (g_assert) and fails the label assertions in
 * samecount.
 */

#ifdef HAVE_CONFIG_H
#include <config.h>
#endif

#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>

#include "pavucontrol.h"
#include "mainwindow.h"
#include "sinkwidget.h"
#include "sourcewidget.h"
#include "channelwidget.h"

/* ------------------------------------------------------------------ */
/* Minimal providers for the symbols normally supplied by pavucontrol.cc.
 * The widgets only need a non-NULL pa_context; it is never connected, so
 * pa_context_get_server_protocol_version() returns 0 and no monitor
 * streams are created. */
static pa_context *g_context = NULL;

pa_context *get_context(void) {
    return g_context;
}

void show_error(const char *txt) {
    fprintf(stderr, "show_error(): %s\n", txt ? txt : "(null)");
}

/* Referenced by cardwidget.cc; normally provided by pavucontrol.cc, which is
 * not linked into this test.  Never called on the tested paths. */
#ifdef HAVE_PULSE_MESSAGING_API
std::string card_message_handler_path(const std::string &name) {
    return "/card/" + name;
}

std::string card_bluez_message_handler_path(const std::string &name) {
    return "/card/" + name + "/bluez";
}
#endif

/* ------------------------------------------------------------------ */
/* Interpose the production volume write call sites so the test can prove
 * that no write is issued for a stale channel map and that a fresh write
 * carries the new channel count.  Returning NULL makes the production
 * executeVolumeUpdate() take its error path and stop before touching
 * canberra / the UI. */
extern "C" {

int g_sink_volume_writes = 0;
int g_source_volume_writes = 0;
pa_cvolume g_last_sink_volume;
pa_cvolume g_last_source_volume;

pa_operation *__wrap_pa_context_set_sink_volume_by_index(pa_context *c, uint32_t idx,
                                                         const pa_cvolume *volume,
                                                         pa_context_success_cb_t cb,
                                                         void *userdata) {
    (void)c; (void)idx; (void)cb; (void)userdata;
    ++g_sink_volume_writes;
    if (volume)
        g_last_sink_volume = *volume;
    return NULL;
}

pa_operation *__wrap_pa_context_set_source_volume_by_index(pa_context *c, uint32_t idx,
                                                           const pa_cvolume *volume,
                                                           pa_context_success_cb_t cb,
                                                           void *userdata) {
    (void)c; (void)idx; (void)cb; (void)userdata;
    ++g_source_volume_writes;
    if (volume)
        g_last_source_volume = *volume;
    return NULL;
}

} /* extern "C" */

/* ------------------------------------------------------------------ */
#define CHECK(cond)                                                            \
    do {                                                                       \
        if (!(cond)) {                                                         \
            fprintf(stderr, "ASSERTION FAILED %s:%d: %s\n", __FILE__, __LINE__, \
                    #cond);                                                    \
            fflush(stderr);                                                    \
            std::abort();                                                      \
        }                                                                      \
    } while (0)

static const pa_channel_position_t kMap8A[8] = {
    PA_CHANNEL_POSITION_FRONT_LEFT, PA_CHANNEL_POSITION_FRONT_RIGHT,
    PA_CHANNEL_POSITION_REAR_LEFT,  PA_CHANNEL_POSITION_REAR_RIGHT,
    PA_CHANNEL_POSITION_FRONT_CENTER, PA_CHANNEL_POSITION_LFE,
    PA_CHANNEL_POSITION_SIDE_LEFT,  PA_CHANNEL_POSITION_SIDE_RIGHT,
};

/* Same channel count, different positions: front pair swapped. */
static const pa_channel_position_t kMap8B[8] = {
    PA_CHANNEL_POSITION_FRONT_RIGHT, PA_CHANNEL_POSITION_FRONT_LEFT,
    PA_CHANNEL_POSITION_REAR_LEFT,  PA_CHANNEL_POSITION_REAR_RIGHT,
    PA_CHANNEL_POSITION_FRONT_CENTER, PA_CHANNEL_POSITION_LFE,
    PA_CHANNEL_POSITION_SIDE_LEFT,  PA_CHANNEL_POSITION_SIDE_RIGHT,
};

static const pa_channel_position_t kMap2[2] = {
    PA_CHANNEL_POSITION_FRONT_LEFT, PA_CHANNEL_POSITION_FRONT_RIGHT,
};

static pa_channel_map make_map(const pa_channel_position_t *pos, int n) {
    pa_channel_map m;
    pa_channel_map_init(&m);
    m.channels = (uint8_t)n;
    for (int i = 0; i < n; i++)
        m.map[i] = pos[i];
    return m;
}

static pa_cvolume make_volume(int n, pa_volume_t base, pa_volume_t step) {
    pa_cvolume v;
    pa_cvolume_init(&v);
    v.channels = (uint8_t)n;
    for (int i = 0; i < n; i++)
        v.values[i] = base + (pa_volume_t)i * step;
    return v;
}

/* Pump the default GLib main context for `ms` milliseconds so that queued
 * 100 ms volume-promotion timeouts get a chance to fire. */
static void pump_main_loop(unsigned ms) {
    Glib::RefPtr<Glib::MainLoop> loop = Glib::MainLoop::create();
    sigc::connection c = Glib::signal_timeout().connect(
        [&loop]() { loop->quit(); return false; }, ms);
    loop->run();
    c.disconnect();
}

/* Verify the real widget state: channel count, control count, applied volume
 * values and channel labels.  `channelsVBox` also holds the peak progress
 * bar, hence n + 1 children. */
static void check_widget(DeviceWidget *w, int n,
                         const pa_channel_position_t *pos,
                         const pa_volume_t *vol) {
    CHECK(w->channelMap.channels == n);
    CHECK((int)w->volume.channels == n);

    int children = (int)w->channelsVBox->get_children().size();
    CHECK(children == n + 1);

    for (int i = 0; i < n; i++) {
        CHECK(w->channelWidgets[i] != NULL);
        CHECK(w->volume.values[i] == vol[i]);
        double shown = w->channelWidgets[i]->volumeScale->get_value();
        CHECK(std::fabs(shown - (double)vol[i]) < 1.0);
        const char *pretty = pa_channel_position_to_pretty_string(pos[i]);
        CHECK(!w->channelWidgets[i]->channelLabel->get_text().empty());
        CHECK(w->channelWidgets[i]->channelLabel->get_text().find(pretty) !=
              Glib::ustring::npos);
    }
    for (int i = n; i < (int)PA_CHANNELS_MAX; i++)
        CHECK(w->channelWidgets[i] == NULL);
}

static void fill_sink_info(pa_sink_info &info, pa_proplist *proplist,
                           const pa_channel_map &map, const pa_cvolume &vol) {
    memset(&info, 0, sizeof(info));
    info.index = 42;
    info.name = (char *)"test_sink";
    info.description = (char *)"Test Sink";
    info.proplist = proplist;
    info.flags = (pa_sink_flags_t)0;
    info.mute = 0;
    info.base_volume = PA_VOLUME_NORM;
    info.card = PA_INVALID_INDEX;
    info.monitor_source = PA_INVALID_INDEX;
    info.n_ports = 0;
    info.ports = NULL;
    info.active_port = NULL;
    info.channel_map = map;
    info.volume = vol;
}

static void fill_source_info(pa_source_info &info, pa_proplist *proplist,
                             const pa_channel_map &map, const pa_cvolume &vol) {
    memset(&info, 0, sizeof(info));
    info.index = 43;
    info.name = (char *)"test_source";
    info.description = (char *)"Test Source";
    info.proplist = proplist;
    info.flags = (pa_source_flags_t)0;
    info.mute = 0;
    info.base_volume = PA_VOLUME_NORM;
    info.card = PA_INVALID_INDEX;
    info.monitor_of_sink = PA_INVALID_INDEX;
    info.n_ports = 0;
    info.ports = NULL;
    info.active_port = NULL;
    info.channel_map = map;
    info.volume = vol;
}

/* ------------------------------------------------------------------ */
static void scenario_shrink_sink(MainWindow *mw) {
    fprintf(stderr, "[scenario] sink 8ch -> 2ch -> 8ch (+ same-count map change)\n");

    pa_channel_map map8a = make_map(kMap8A, 8);
    pa_channel_map map8b = make_map(kMap8B, 8);
    pa_channel_map map2 = make_map(kMap2, 2);
    pa_cvolume vol8a = make_volume(8, 30000, 1000);
    pa_cvolume vol2 = make_volume(2, 50000, 2000);
    pa_cvolume vol8b = make_volume(8, 60000, 2000);

    pa_sink_info info;
    pa_proplist *props = pa_proplist_new();
    fill_sink_info(info, props, map8a, vol8a);

    /* 1. Create the device with 8 channels. */
    CHECK(mw->updateSink(info) == true);
    SinkWidget *w = mw->sinkWidgets[42];
    CHECK(w != NULL);
    pa_volume_t v8a[8];
    for (int i = 0; i < 8; i++) v8a[i] = vol8a.values[i];
    check_widget(w, 8, kMap8A, v8a);

    /* 2. Same map again: must be a no-op, not a rebuild. */
    ChannelWidget *first0 = w->channelWidgets[0];
    ChannelWidget *first1 = w->channelWidgets[1];
    CHECK(mw->updateSink(info) == false);
    check_widget(w, 8, kMap8A, v8a);
    CHECK(w->channelWidgets[0] == first0);
    CHECK(w->channelWidgets[1] == first1);

    /* 3. A user volume change is in flux (100 ms promotion pending) when the
     *    device reports a 2-channel map.  The stale 8-channel write must be
     *    retired, and the incoming 2-channel volume applied. */
    w->updateChannelVolume(0, PA_VOLUME_NORM / 2);
    CHECK(!w->timeoutConnection.empty());
    int writes_before = g_sink_volume_writes;
    CHECK(writes_before == 0);

    info.channel_map = map2;
    info.volume = vol2;
    CHECK(mw->updateSink(info) == false);

    /* Device identity and device-level state preserved. */
    CHECK(mw->sinkWidgets[42] == w);
    CHECK(w->name == "test_sink");
    CHECK(w->timeoutConnection.empty());
    pa_volume_t v2[2] = { vol2.values[0], vol2.values[1] };
    check_widget(w, 2, kMap2, v2);

    /* Give any surviving stale timeout a chance to fire: no write may occur. */
    pump_main_loop(300);
    CHECK(g_sink_volume_writes == writes_before);

    /* 4. A fresh user volume change on the new map must still be written, and
     *    with the new (2) channel count. */
    w->updateChannelVolume(1, PA_VOLUME_NORM / 4);
    pump_main_loop(300);
    CHECK(g_sink_volume_writes == writes_before + 1);
    CHECK(g_last_sink_volume.channels == 2);

    /* 5. Back to 8 channels: the widgets must be rebuilt and the new volume
     *    applied. */
    info.channel_map = map8a;
    info.volume = vol8b;
    CHECK(mw->updateSink(info) == false);
    pa_volume_t v8b[8];
    for (int i = 0; i < 8; i++) v8b[i] = vol8b.values[i];
    check_widget(w, 8, kMap8A, v8b);
    CHECK(mw->sinkWidgets[42] == w);

    /* 6. Same channel count, changed positions. */
    info.channel_map = map8b;
    CHECK(mw->updateSink(info) == false);
    check_widget(w, 8, kMap8B, v8b);
    CHECK(w->channelMap.map[0] == PA_CHANNEL_POSITION_FRONT_RIGHT);
    CHECK(w->channelMap.map[1] == PA_CHANNEL_POSITION_FRONT_LEFT);

    pa_proplist_free(props);
    fprintf(stderr, "[scenario] sink shrink: PASS\n");
}

static void scenario_samecount_sink(MainWindow *mw) {
    fprintf(stderr, "[scenario] sink same-count changed map (positions only)\n");

    pa_channel_map map8a = make_map(kMap8A, 8);
    pa_channel_map map8b = make_map(kMap8B, 8);
    pa_cvolume vol8 = make_volume(8, 40000, 1500);

    pa_proplist *props = pa_proplist_new();
    pa_sink_info info;
    fill_sink_info(info, props, map8a, vol8);
    info.index = 44; /* distinct from the shrink scenario's device */

    CHECK(mw->updateSink(info) == true);
    SinkWidget *w = mw->sinkWidgets[44];
    pa_volume_t v8[8];
    for (int i = 0; i < 8; i++) v8[i] = vol8.values[i];
    check_widget(w, 8, kMap8A, v8);

    info.channel_map = map8b;
    CHECK(mw->updateSink(info) == false);
    check_widget(w, 8, kMap8B, v8);
    CHECK(w->channelMap.map[0] == PA_CHANNEL_POSITION_FRONT_RIGHT);
    CHECK(w->channelMap.map[1] == PA_CHANNEL_POSITION_FRONT_LEFT);
    /* Front-pair labels must have moved with the map. */
    CHECK(w->channelWidgets[0]->channelLabel->get_text().find(
              pa_channel_position_to_pretty_string(PA_CHANNEL_POSITION_FRONT_RIGHT)) !=
          Glib::ustring::npos);

    pa_proplist_free(props);
    fprintf(stderr, "[scenario] sink same-count: PASS\n");
}

static void scenario_shrink_source(MainWindow *mw) {
    fprintf(stderr, "[scenario] source 8ch -> 2ch -> 8ch (+ same-count map change)\n");

    pa_channel_map map8a = make_map(kMap8A, 8);
    pa_channel_map map8b = make_map(kMap8B, 8);
    pa_channel_map map2 = make_map(kMap2, 2);
    pa_cvolume vol8a = make_volume(8, 31000, 1000);
    pa_cvolume vol2 = make_volume(2, 51000, 2000);
    pa_cvolume vol8b = make_volume(8, 61000, 2000);

    pa_proplist *props = pa_proplist_new();
    pa_source_info info;
    fill_source_info(info, props, map8a, vol8a);

    mw->updateSource(info);
    SourceWidget *w = mw->sourceWidgets[43];
    CHECK(w != NULL);
    pa_volume_t v8a[8];
    for (int i = 0; i < 8; i++) v8a[i] = vol8a.values[i];
    check_widget(w, 8, kMap8A, v8a);

    ChannelWidget *first0 = w->channelWidgets[0];
    mw->updateSource(info);
    check_widget(w, 8, kMap8A, v8a);
    CHECK(w->channelWidgets[0] == first0);

    w->updateChannelVolume(0, PA_VOLUME_NORM / 2);
    CHECK(!w->timeoutConnection.empty());
    int writes_before = g_source_volume_writes;
    CHECK(writes_before == 0);

    info.channel_map = map2;
    info.volume = vol2;
    mw->updateSource(info);
    CHECK(mw->sourceWidgets[43] == w);
    CHECK(w->name == "test_source");
    CHECK(w->timeoutConnection.empty());
    pa_volume_t v2[2] = { vol2.values[0], vol2.values[1] };
    check_widget(w, 2, kMap2, v2);

    pump_main_loop(300);
    CHECK(g_source_volume_writes == writes_before);

    w->updateChannelVolume(1, PA_VOLUME_NORM / 4);
    pump_main_loop(300);
    CHECK(g_source_volume_writes == writes_before + 1);
    CHECK(g_last_source_volume.channels == 2);

    info.channel_map = map8a;
    info.volume = vol8b;
    mw->updateSource(info);
    pa_volume_t v8b[8];
    for (int i = 0; i < 8; i++) v8b[i] = vol8b.values[i];
    check_widget(w, 8, kMap8A, v8b);

    info.channel_map = map8b;
    mw->updateSource(info);
    check_widget(w, 8, kMap8B, v8b);
    CHECK(w->channelMap.map[0] == PA_CHANNEL_POSITION_FRONT_RIGHT);

    pa_proplist_free(props);
    fprintf(stderr, "[scenario] source shrink: PASS\n");
}

int main(int argc, char **argv) {
    std::string scenario = (argc > 1) ? argv[1] : "all";

    /* Gtk::Main initialises both GTK and the gtkmm wrapper tables; a plain
     * gtk_init() is not enough for Gtk::Builder.  A display is required (the
     * test is normally run under Xvfb). */
    Gtk::Main kit(argc, argv);

    /* A pa_context is required by the widget constructors.  It is never
     * connected, so no audio hardware or server is involved. */
    pa_mainloop *ml = pa_mainloop_new();
    CHECK(ml != NULL);
    pa_context *ctx = pa_context_new(pa_mainloop_get_api(ml), "pavucontrol-channelmap-test");
    CHECK(ctx != NULL);
    g_context = ctx;

    pa_cvolume_init(&g_last_sink_volume);
    pa_cvolume_init(&g_last_source_volume);

    MainWindow *mw = MainWindow::create(false);
    CHECK(mw != NULL);

    if (scenario == "shrink" || scenario == "all")
        scenario_shrink_sink(mw);
    if (scenario == "samecount" || scenario == "all")
        scenario_samecount_sink(mw);
    if (scenario == "source" || scenario == "all")
        scenario_shrink_source(mw);

    /* Drain the idle visibility callback and any timers the scenarios left. */
    pump_main_loop(50);

    mw->removeAllWidgets();
    delete mw;

    pa_context_unref(ctx);
    pa_mainloop_free(ml);

    fprintf(stderr, "RESULT: %s PASS\n", scenario.c_str());
    return 0;
}
