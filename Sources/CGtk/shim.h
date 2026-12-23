#ifndef GC_GTK_SHIM_H
#define GC_GTK_SHIM_H

#include <gtk/gtk.h>
#include <gtk4-layer-shell/gtk4-layer-shell.h>
#include <glib-unix.h>
#include <sys/eventfd.h>

/* GTK's casting macros and G_CALLBACK don't import into Swift: these helpers connect signals to a
   Swift callback (a function pointer plus a retained context, released with the handler). */

typedef void (*gc_callback)(void *context);
typedef void (*gc_release)(void *context);

typedef struct { gc_callback call; gc_release release; void *context; } gc_closure;

static void gc_closure_free(gpointer data, GClosure *unused) {
    gc_closure *closure = data;
    closure->release(closure->context);
    g_free(closure);
}

static void gc_on_0(gpointer instance, gpointer data) { gc_closure *c = data; c->call(c->context); }
static void gc_on_1(gpointer instance, gpointer a, gpointer data) { gc_closure *c = data; c->call(c->context); }
static gboolean gc_on_bool(gpointer instance, gpointer data) { gc_closure *c = data; c->call(c->context); return TRUE; }
/* GtkGestureClick::released (gesture, n_press, x, y). */
static void gc_on_click(gpointer gesture, gint presses, gdouble x, gdouble y, gpointer data) { gc_closure *c = data; c->call(c->context); }

/* GtkGestureDrag::drag-begin/update/end and GtkEventControllerMotion::enter (instance, x, y). */
static void gc_on_point(gpointer instance, gdouble x, gdouble y, gpointer data) { gc_closure *c = data; c->call(c->context); }

/* arity 0: (instance), 1: (instance, one argument), 2: returns TRUE (close-request), 3: a click gesture,
   4: (instance, x, y). */
static inline gulong gc_connect(gpointer instance, const char *signal, int arity, gc_callback call, gc_release release, void *context) {
    gc_closure *closure = g_new0(gc_closure, 1);
    closure->call = call;
    closure->release = release;
    closure->context = context;
    GCallback handler = arity == 0 ? G_CALLBACK(gc_on_0) : arity == 1 ? G_CALLBACK(gc_on_1)
                      : arity == 2 ? G_CALLBACK(gc_on_bool) : arity == 3 ? G_CALLBACK(gc_on_click) : G_CALLBACK(gc_on_point);
    return g_signal_connect_data(instance, signal, handler, closure, gc_closure_free, 0);
}

/* libdispatch's hooks for running the main queue inside another event loop (CoreFoundation uses them). */
extern int _dispatch_get_main_queue_handle_4CF(void);
extern void _dispatch_main_queue_callback_4CF(void *message);

static gboolean gc_dispatch_ready(gint fd, GIOCondition condition, gpointer user) {
    eventfd_t value;
    eventfd_read(fd, &value);
    _dispatch_main_queue_callback_4CF(NULL);
    return G_SOURCE_CONTINUE;
}

/* Blocks queued on DispatchQueue.main run inside GLib's loop, on the main thread. */
static inline void gc_attach_main_queue(void) {
    g_unix_fd_add(_dispatch_get_main_queue_handle_4CF(), G_IO_IN, gc_dispatch_ready, NULL);
}

static inline void gc_load_css(const char *css) {
    GtkCssProvider *provider = gtk_css_provider_new();
    gtk_css_provider_load_from_string(provider, css);
    gtk_style_context_add_provider_for_display(gdk_display_get_default(), GTK_STYLE_PROVIDER(provider),
                                               GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
}

/* Debug: writes the window as it looks to a PNG (GALAXY_SNAPSHOT). */
static inline gboolean gc_save_png(GtkWidget *widget, const char *path) {
    GdkPaintable *paintable = gtk_widget_paintable_new(widget);
    int width = gtk_widget_get_width(widget), height = gtk_widget_get_height(widget);
    GtkSnapshot *snapshot = gtk_snapshot_new();
    gdk_paintable_snapshot(paintable, GDK_SNAPSHOT(snapshot), width, height);
    GskRenderNode *node = gtk_snapshot_free_to_node(snapshot);
    gboolean ok = FALSE;
    if (node) {
        GskRenderer *renderer = gtk_native_get_renderer(gtk_widget_get_native(widget));
        graphene_rect_t bounds = GRAPHENE_RECT_INIT(0, 0, width, height);
        GdkTexture *texture = gsk_renderer_render_texture(renderer, node, &bounds);
        ok = gdk_texture_save_to_png(texture, path);
        g_object_unref(texture);
        gsk_render_node_unref(node);
    }
    g_object_unref(paintable);
    return ok;
}

/* The desktop's light/dark preference (the settings portal, through GTK). */
static inline int gc_prefers_dark(void) {
#if GTK_CHECK_VERSION(4, 20, 0)
    GtkInterfaceColorScheme scheme = GTK_INTERFACE_COLOR_SCHEME_DEFAULT;
    g_object_get(gtk_settings_get_default(), "gtk-interface-color-scheme", &scheme, NULL);
    return scheme == GTK_INTERFACE_COLOR_SCHEME_DARK;
#else
    /* Before GTK 4.20 the portal's preference only shows through the theme's dark variant. */
    gboolean dark = FALSE;
    g_object_get(gtk_settings_get_default(), "gtk-application-prefer-dark-theme", &dark, NULL);
    return dark;
#endif
}

/* GtkDrawingArea's draw function as a Swift callback. */
typedef void (*gc_draw_cb)(void *context, cairo_t *cr, int width, int height);
typedef struct { gc_draw_cb draw; gc_release release; void *context; } gc_drawer;

static void gc_draw_trampoline(GtkDrawingArea *area, cairo_t *cr, int width, int height, gpointer data) {
    gc_drawer *drawer = data;
    drawer->draw(drawer->context, cr, width, height);
}

static void gc_drawer_free(gpointer data) {
    gc_drawer *drawer = data;
    drawer->release(drawer->context);
    g_free(drawer);
}

static inline void gc_set_draw(GtkWidget *area, gc_draw_cb draw, gc_release release, void *context) {
    gc_drawer *drawer = g_new0(gc_drawer, 1);
    drawer->draw = draw;
    drawer->release = release;
    drawer->context = context;
    gtk_drawing_area_set_draw_func(GTK_DRAWING_AREA(area), gc_draw_trampoline, drawer, gc_drawer_free);
}

static inline GtkAlertDialog *gc_alert_new(const char *title) { return gtk_alert_dialog_new("%s", title); }

/* Redraws `widget` at most 30 times a second while it is on screen, like the Mac's TimelineView
   (GTK stops ticking hidden widgets). `data` holds the last redraw's frame time. */
static gboolean gc_tick(GtkWidget *widget, GdkFrameClock *clock, gpointer data) {
    gint64 *last = data, now = gdk_frame_clock_get_frame_time(clock);
    if (now - *last >= 1000000 / 30 - 2000) { *last = now; gtk_widget_queue_draw(widget); }
    return G_SOURCE_CONTINUE;
}

static inline void gc_animate(GtkWidget *widget) { gtk_widget_add_tick_callback(widget, gc_tick, g_new0(gint64, 1), g_free); }

/* A widget painted by a Swift callback through GtkSnapshot: drawn by the GPU renderer, unlike a
   GtkDrawingArea's cairo surface, which is rasterized on the CPU and uploaded on every redraw. */
typedef void (*gc_snapshot_cb)(void *context, GtkSnapshot *snapshot, double width, double height);
typedef struct { GtkWidget parent; gc_snapshot_cb draw; gc_release release; void *context; } GcCanvas;
typedef struct { GtkWidgetClass parent; } GcCanvasClass;

/* Registered by hand: G_DEFINE_TYPE's static variables don't survive Swift's import of this header. */
static void gc_canvas_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    GcCanvas *canvas = (GcCanvas *)widget;
    if (canvas->draw) canvas->draw(canvas->context, snapshot, gtk_widget_get_width(widget), gtk_widget_get_height(widget));
}
static void gc_canvas_finalize(GObject *object) {
    GcCanvas *canvas = (GcCanvas *)object;
    if (canvas->release) canvas->release(canvas->context);
    G_OBJECT_CLASS(g_type_class_peek(GTK_TYPE_WIDGET))->finalize(object);
}
static void gc_canvas_class_init(gpointer klass, gpointer data) {
    GTK_WIDGET_CLASS(klass)->snapshot = gc_canvas_snapshot;
    G_OBJECT_CLASS(klass)->finalize = gc_canvas_finalize;
}
static inline GType gc_canvas_type(void) {
    GType type = g_type_from_name("GcCanvas");
    if (!type) type = g_type_register_static_simple(GTK_TYPE_WIDGET, g_intern_static_string("GcCanvas"), sizeof(GcCanvasClass),
                                                    gc_canvas_class_init, sizeof(GcCanvas), NULL, 0);
    return type;
}

static inline GtkWidget *gc_canvas_new(gc_snapshot_cb draw, gc_release release, void *context) {
    GcCanvas *canvas = g_object_new(gc_canvas_type(), NULL);
    canvas->draw = draw;
    canvas->release = release;
    canvas->context = context;
    return GTK_WIDGET(canvas);
}

#endif
