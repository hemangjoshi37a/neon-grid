/* Smooth wheel scrolling for GTK 3 programs that jump from notch to notch (Nemo, GNOME Terminal).
 *
 * Loaded with GTK_MODULES, only into the programs named below. Every notch of a mouse wheel is handed
 * on as a run of small steps, one for each picture on the screen, so lists and terminals glide.
 * Touchpads, Ctrl+wheel (zoom), Shift and Alt+wheel and widgets that want whole notches stay as they are.
 *
 * cc -O2 -shared -fPIC -o neon-scroll.so neon-scroll.c $(pkg-config --cflags --libs gtk+-3.0)
 */
#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#include <X11/Xlibint.h>
#undef min
#undef max
#include <math.h>
#include <string.h>

#define PULL 21.0           /* 1/s: how quickly the rest of the way is covered */
#define LEAST 1.5           /* notches/s: slowest movement */
#define MAX_REST 24.0       /* notches that may be waiting */

static GtkWidget *over;     /* what is being scrolled (weak pointer) */
static GtkWidget *clock_of; /* whose frame clock ticks (weak pointer) */
static guint tick;
static GdkEvent *last;
static double rest_x, rest_y, fast_x, fast_y;      /* notches to go, notches/s */
static gint64 before;

static void forget(void) {
    if (tick && clock_of) gtk_widget_remove_tick_callback(clock_of, tick);
    tick = 0;
    if (over) g_object_remove_weak_pointer(G_OBJECT(over), (gpointer *)&over);
    if (clock_of) g_object_remove_weak_pointer(G_OBJECT(clock_of), (gpointer *)&clock_of);
    over = clock_of = NULL;
    if (last) gdk_event_free(last);
    last = NULL;
    rest_x = rest_y = fast_x = fast_y = 0;
}

static void hand_on(double dx, double dy) {
    GdkEvent *e = gdk_event_copy(last);
    e->scroll.direction = GDK_SCROLL_SMOOTH;
    e->scroll.delta_x = dx;
    e->scroll.delta_y = dy;
    gtk_main_do_event(e);
    gdk_event_free(e);
}

/* One picture's share of the way: a spring without overshoot. The speed never jumps, also when the next notch
 * comes while the last one is still gliding, so turning the wheel steadily gives a steady movement. */
static double part(double *rest, double *fast, double dt) {
    if (!*rest) { *fast = 0; return 0; }
    double e = exp(-PULL * dt);
    /* p = -rest: p(t) = (p + (v + w p) t) e^-wt */
    double p = -*rest, q = *fast + PULL * p, to = (p + q * dt) * e, v = (q - PULL * (p + q * dt)) * e, d = to - p;
    /* never slower than about a pixel a picture at the end: the last bit would move on some pictures only */
    if (fabs(*rest) < 0.2 && fabs(d) < LEAST * dt) d = copysign(LEAST * dt, *rest);
    if (fabs(d) >= fabs(*rest) || fabs(*rest) < 0.004) { d = *rest; *rest = *fast = 0; return d; }
    *rest -= d;
    *fast = v;
    return d;
}

/* seconds between two pictures on the screen this window is on */
static double picture(GtkWidget *top) {
    GdkWindow *w = gtk_widget_get_window(top);
    if (!w) return 1 / 60.0;
    int left, up;
    gdk_window_get_position(w, &left, &up);
    GdkMonitor *m = gdk_display_get_monitor_at_point(gdk_window_get_display(w),
        left + gdk_window_get_width(w) / 2, up + gdk_window_get_height(w) / 2);
    int mhz = m ? gdk_monitor_get_refresh_rate(m) : 0;
    return mhz >= 30000 && mhz <= 500000 ? 1000.0 / mhz : 1 / 60.0;
}

static gboolean step(GtkWidget *w, GdkFrameClock *fc, gpointer data) {
    (void)data;
    if (!over || !last || !gtk_widget_get_mapped(over)) { tick = 0; forget(); return G_SOURCE_REMOVE; }
    (void)fc;
    /* GTK's own frame time runs in the steps of the wrong rate (see unpack below): big and tiny steps in turn.
     * Counted instead: how many pictures the screen has shown since the last step, normally one. */
    gint64 now = g_get_monotonic_time();
    double per = picture(w), dt = per;
    if (before) dt = per * fmax(1, floor((now - before) / 1e6 / per + 0.5));
    before = now;
    if (dt > 0.05) dt = 0.05;
    double dx = part(&rest_x, &fast_x, dt), dy = part(&rest_y, &fast_y, dt);
    gboolean end = !rest_x && !rest_y;
    hand_on(dx, dy);
    if (end || !over) { tick = 0; forget(); return G_SOURCE_REMOVE; }
    return G_SOURCE_CONTINUE;
}

static void on_event(GdkEvent *e, gpointer data) {
    (void)data;
    if (e->type == GDK_SCROLL) {
        GdkDevice *dev = gdk_event_get_source_device(e);
        GdkInputSource src = dev ? gdk_device_get_source(dev) : GDK_SOURCE_MOUSE;
        GtkWidget *w = gtk_get_event_widget(e);
        GdkModifierType held = e->scroll.state & (GDK_CONTROL_MASK | GDK_SHIFT_MASK | GDK_MOD1_MASK | GDK_SUPER_MASK);
        double dx = 0, dy = 0;
        gboolean wheel = TRUE;
        switch (e->scroll.direction) {
        case GDK_SCROLL_UP: dy = -1; break;
        case GDK_SCROLL_DOWN: dy = 1; break;
        case GDK_SCROLL_LEFT: dx = -1; break;
        case GDK_SCROLL_RIGHT: dx = 1; break;
        default: dx = e->scroll.delta_x; dy = e->scroll.delta_y; wheel = dx != 0 || dy != 0;
        }
        if (w && wheel && !held && src == GDK_SOURCE_MOUSE && e->scroll.window &&
            (gdk_window_get_events(e->scroll.window) & GDK_SMOOTH_SCROLL_MASK)) {
            GtkWidget *top = gtk_widget_get_toplevel(w);
            if (GTK_IS_WINDOW(top)) {
                if (over != w || clock_of != top) {
                    forget();
                    over = w;
                    clock_of = top;
                    g_object_add_weak_pointer(G_OBJECT(over), (gpointer *)&over);
                    g_object_add_weak_pointer(G_OBJECT(clock_of), (gpointer *)&clock_of);
                }
                if (dy * rest_y < 0) rest_y = fast_y = 0;             /* turned round */
                if (dx * rest_x < 0) rest_x = fast_x = 0;
                rest_x = CLAMP(rest_x + dx, -MAX_REST, MAX_REST);
                rest_y = CLAMP(rest_y + dy, -MAX_REST, MAX_REST);
                if (last) gdk_event_free(last);
                last = gdk_event_copy(e);
                if (!tick) {
                    before = 0;
                    tick = gtk_widget_add_tick_callback(top, step, NULL, NULL);
                }
                return;
            }
        }
    } else if (tick && (e->type == GDK_BUTTON_PRESS || e->type == GDK_KEY_PRESS)) {
        forget();                                            /* a click or a key stops the glide */
    }
    gtk_main_do_event(e);
}

/* Cinnamon draws as fast as the fastest screen, but tells every program the rate of one screen only. With a
 * 144 Hz and a 75 Hz screen, windows on the fast one were drawn 75 times a second: uneven, so it looked
 * jerky. GTK reads that message before any filter of ours, so it is corrected where Xlib unpacks it;
 * which screen each window is on is noted by the filter (no calls to the X server, both run often). */
typedef Bool (*Unpack)(Display *, XEvent *, xEvent *);
static Unpack unpack_before;
static Atom timings_atom;
static struct { Window w; long us; } rate[16];
static int rate_next;

static Bool unpack(Display *x, XEvent *ev, xEvent *wire) {
    Bool ok = unpack_before ? unpack_before(x, ev, wire) : False;
    if (ok && ev->xclient.message_type == timings_atom && ev->xclient.format == 32)
        for (int i = 0; i < 16; i++)
            if (rate[i].w == ev->xclient.window && rate[i].us) { ev->xclient.data.l[3] = rate[i].us; break; }
    return ok;
}

static GdkFilterReturn note_rate(GdkXEvent *x, GdkEvent *e, gpointer data) {
    (void)e; (void)data;
    XEvent *ev = x;
    if (ev->type != ClientMessage || ev->xclient.message_type != timings_atom) return GDK_FILTER_CONTINUE;
    GdkDisplay *d = gdk_x11_lookup_xdisplay(ev->xclient.display);
    GdkWindow *w = d ? gdk_x11_window_lookup_for_display(d, ev->xclient.window) : NULL;
    if (!w) return GDK_FILTER_CONTINUE;
    int left, top, i;
    gdk_window_get_position(w, &left, &top);
    GdkMonitor *m = gdk_display_get_monitor_at_point(d, left + gdk_window_get_width(w) / 2, top + gdk_window_get_height(w) / 2);
    int mhz = m ? gdk_monitor_get_refresh_rate(m) : 0;
    for (i = 0; i < 16 && rate[i].w != ev->xclient.window; i++);
    if (i == 16) { i = rate_next; rate_next = (rate_next + 1) % 16; rate[i].us = 0; rate[i].w = ev->xclient.window; }
    rate[i].us = mhz >= 30000 && mhz <= 500000 ? 1000000000L / mhz : 0;
    return GDK_FILTER_CONTINUE;
}

static gboolean start(gpointer data) {
    (void)data;
    GdkDisplay *d = gdk_display_get_default();
    if (d && GDK_IS_X11_DISPLAY(d) && !unpack_before) {
        timings_atom = gdk_x11_get_xatom_by_name_for_display(d, "_NET_WM_FRAME_TIMINGS");
        unpack_before = XESetWireToEvent(gdk_x11_display_get_xdisplay(d), ClientMessage, unpack);
        gdk_window_add_filter(NULL, note_rate, NULL);
    }
    gdk_event_handler_set(on_event, NULL, NULL);
    return G_SOURCE_REMOVE;
}

G_MODULE_EXPORT void gtk_module_init(gint *argc, gchar ***argv) {
    (void)argc; (void)argv;
    const char *name = g_get_prgname();
    char *list = g_strdup(g_getenv("NEON_SCROLL_KEEP"));
    /* programs started from here get the environment they would have had */
    if (list) {
        if (*list) g_setenv("GTK_MODULES", list, TRUE); else g_unsetenv("GTK_MODULES");
        g_unsetenv("NEON_SCROLL_KEEP");
    }
    g_free(list);
    if (!name || gtk_get_major_version() != 3) return;
    char *safe = g_build_filename(g_get_user_config_dir(), "neon-grid", "safe-mode", NULL);
    gboolean off = g_file_test(safe, G_FILE_TEST_EXISTS);
    g_free(safe);
    if (off) return;
    if (strcmp(name, "nemo") && strcmp(name, "org.Nemo") && !strstr(name, "gnome-terminal")) return;
    g_idle_add_full(G_PRIORITY_HIGH, start, NULL, NULL);
}

/* the module stays loaded */
G_MODULE_EXPORT const gchar *g_module_check_init(GModule *m) { g_module_make_resident(m); return NULL; }
