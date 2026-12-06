#include <gtk/gtk.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/x11/gdkx.h>
#endif
#include "input_fence.h"

// GdkEvent is a fundamental refcounted type, not a GObject. The generated Go signal marshaller cannot safely wrap it. Keep native acquisition on the GTK main context and let the widget own this capture controller and its state.
typedef struct {
    gboolean waiting;
    gboolean fenced;
    guint32 buttons;
    GHashTable *touches;
    gboolean touchpad;
    GHashTable *scrolls;
    gboolean x11_scroll;
    gboolean scroll_recovery_reported;
} InputFence;

static void free_fence(gpointer data, GClosure *closure) {
    (void)closure;
    InputFence *fence = data;
    g_hash_table_unref(fence->touches);
    g_hash_table_unref(fence->scrolls);
    g_free(fence);
}

static guint32 button_bit(guint button) {
    return button > 0 && button <= 32 ? (guint32)1 << (button - 1) : 0;
}

enum { SCROLL_ACTIVE = 1, SCROLL_RETIRED };

// GDK has no smooth-scroll begin event. Direction identifies independent
// detents; smooth deltas can be measured in either surface pixels or wheel units.
// On X11, XI_Motion has no physical scroll-end phase. GDK's zero-delta "stop"
// can be a valuator baseline reset (e.g. pointer entry), not a finger lift.
static gboolean scroll_event(InputFence *fence, GdkDevice *device, GdkScrollDirection direction, gboolean stop) {
    if (direction != GDK_SCROLL_SMOOTH) return fence->waiting;
    gpointer phase = g_hash_table_lookup(fence->scrolls, device);
    if (stop && !fence->x11_scroll) {
        g_hash_table_remove(fence->scrolls, device);
        return fence->waiting || phase == GINT_TO_POINTER(SCROLL_RETIRED);
    }
    if (fence->waiting || phase == GINT_TO_POINTER(SCROLL_RETIRED)) {
        if (phase != GINT_TO_POINTER(SCROLL_RETIRED))
            g_hash_table_replace(fence->scrolls, g_object_ref(device), GINT_TO_POINTER(SCROLL_RETIRED));
        if (!fence->waiting && !fence->scroll_recovery_reported && fence->x11_scroll) {
            fence->scroll_recovery_reported = TRUE;
            g_message("X11 cannot identify a fresh smooth-scroll sequence after Editor recovery. Use discrete wheel or keyboard scrolling, or release the gesture and reopen Minga.");
        }
        return TRUE;
    }
    if (!phase) g_hash_table_insert(fence->scrolls, g_object_ref(device), GINT_TO_POINTER(SCROLL_ACTIVE));
    return FALSE;
}

static gboolean input_event(GtkEventControllerLegacy *controller, GdkEvent *event, gpointer data) {
    (void)controller;
    InputFence *fence = data;
    GdkEventType type = gdk_event_get_event_type(event);
    switch (type) {
    case GDK_BUTTON_PRESS:
    case GDK_BUTTON_RELEASE: {
        if (!fence->fenced) return FALSE;
        if (fence->waiting) return TRUE;
        guint32 bit = button_bit(gdk_button_event_get_button(event));
        if (type == GDK_BUTTON_PRESS) {
            fence->buttons |= bit;
            return FALSE;
        }
        gboolean fresh = (fence->buttons & bit) != 0;
        fence->buttons &= ~bit;
        return !fresh;
    }
    case GDK_MOTION_NOTIFY: {
        if (fence->waiting) return TRUE;
        if (!fence->fenced) return FALSE;
        GdkModifierType mods = gdk_event_get_modifier_state(event);
        const GdkModifierType masks[] = {GDK_BUTTON1_MASK, GDK_BUTTON2_MASK, GDK_BUTTON3_MASK, GDK_BUTTON4_MASK, GDK_BUTTON5_MASK};
        for (guint i = 0; i < G_N_ELEMENTS(masks); i++) {
            if ((mods & masks[i]) && !(fence->buttons & (1u << i))) return TRUE;
        }
        return FALSE;
    }
    case GDK_TOUCH_BEGIN:
    case GDK_TOUCH_UPDATE:
    case GDK_TOUCH_END:
    case GDK_TOUCH_CANCEL: {
        if (!fence->fenced) return FALSE;
        if (fence->waiting) return TRUE;
        GdkEventSequence *sequence = gdk_event_get_event_sequence(event);
        if (type == GDK_TOUCH_BEGIN) {
            g_hash_table_add(fence->touches, sequence);
            return FALSE;
        }
        gboolean fresh = g_hash_table_contains(fence->touches, sequence);
        if (type == GDK_TOUCH_END || type == GDK_TOUCH_CANCEL) g_hash_table_remove(fence->touches, sequence);
        return !fresh;
    }
    case GDK_TOUCHPAD_SWIPE:
    case GDK_TOUCHPAD_PINCH:
    case GDK_TOUCHPAD_HOLD: {
        if (!fence->fenced) return FALSE;
        if (fence->waiting) return TRUE;
        GdkTouchpadGesturePhase phase = gdk_touchpad_event_get_gesture_phase(event);
        if (phase == GDK_TOUCHPAD_GESTURE_PHASE_BEGIN) fence->touchpad = TRUE;
        gboolean fresh = fence->touchpad;
        if (phase == GDK_TOUCHPAD_GESTURE_PHASE_END || phase == GDK_TOUCHPAD_GESTURE_PHASE_CANCEL) fence->touchpad = FALSE;
        return !fresh;
    }
    case GDK_SCROLL:
        return scroll_event(fence, gdk_event_get_device(event), gdk_scroll_event_get_direction(event),
                            gdk_scroll_event_is_stop(event));
    case GDK_DRAG_ENTER:
    case GDK_DRAG_LEAVE:
    case GDK_DRAG_MOTION:
    case GDK_DROP_START:
        return fence->waiting;
    default:
        return FALSE; // Key controller owns the hardware-key latch and IM binding.
    }
}

uintptr_t minga_input_fence_install(uintptr_t widget) {
    InputFence *fence = g_new0(InputFence, 1);
    fence->touches = g_hash_table_new(g_direct_hash, g_direct_equal);
    fence->scrolls = g_hash_table_new_full(g_direct_hash, g_direct_equal, g_object_unref, NULL);
#ifdef GDK_WINDOWING_X11
    fence->x11_scroll = GDK_IS_X11_DISPLAY(gtk_widget_get_display(GTK_WIDGET(widget)));
#endif
    GtkEventController *controller = gtk_event_controller_legacy_new();
    gtk_event_controller_set_propagation_phase(controller, GTK_PHASE_CAPTURE);
    g_signal_connect_data(controller, "event", G_CALLBACK(input_event), fence, free_fence, 0);
    gtk_widget_add_controller(GTK_WIDGET(widget), controller);
    return (uintptr_t)fence;
}

int minga_input_fence_set_waiting(uintptr_t value, int waiting) {
    InputFence *fence = (InputFence *)value;
    if (!fence) return 0;
    fence->waiting = waiting != 0;
    fence->fenced = TRUE;
    fence->buttons = 0;
    fence->touchpad = FALSE;
    g_hash_table_remove_all(fence->touches);
    if (fence->waiting) {
        GHashTableIter iter;
        g_hash_table_iter_init(&iter, fence->scrolls);
        while (g_hash_table_iter_next(&iter, NULL, NULL))
            g_hash_table_iter_replace(&iter, GINT_TO_POINTER(SCROLL_RETIRED));
    }
    // Report the acquisition limitation, not the backend alone. Only X11
    // retains retired smooth devices for the lifetime of this connection.
    if (!fence->waiting && fence->x11_scroll) {
        GHashTableIter iter;
        gpointer phase;
        g_hash_table_iter_init(&iter, fence->scrolls);
        while (g_hash_table_iter_next(&iter, NULL, &phase))
            if (phase == GINT_TO_POINTER(SCROLL_RETIRED)) return 1;
    }
    return 0;
}
