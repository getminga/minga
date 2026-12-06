// Run with: cc -Wall -Wextra -Werror input_fence_test.c $(pkg-config --cflags --libs gtk4) -o input_fence_test && ./input_fence_test
#include "../cmd/minga-renderer-gtk/input_fence.c"

static void test_surface_unit_smooth_recovery(void) {
    InputFence *fence = g_new0(InputFence, 1);
    fence->touches = g_hash_table_new(g_direct_hash, g_direct_equal);
    fence->scrolls = g_hash_table_new_full(g_direct_hash, g_direct_equal, g_object_unref, NULL);
    // The classifier only uses device identity, not any device properties.
    GObject *first = g_object_new(G_TYPE_OBJECT, NULL);
    GObject *second = g_object_new(G_TYPE_OBJECT, NULL);
    GdkDevice *a = (GdkDevice *)first;
    GdkDevice *b = (GdkDevice *)second;

    g_assert_false(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, b, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    // B actually ended while waiting. A is still held across resume.
    g_assert_true(scroll_event(fence, b, GDK_SCROLL_SMOOTH, TRUE));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 0));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    // Independent wheel detents and a new B sequence are fresh acquisitions.
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    g_assert_false(scroll_event(fence, b, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, TRUE));
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));

    // A pause without any intervening delta must still retire the active phase.
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 0));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, b, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, TRUE));
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));

    free_fence(fence, NULL);
    g_object_unref(first);
    g_object_unref(second);
}

static void test_x11_wheel_unit_smooth_recovery(void) {
    InputFence *fence = g_new0(InputFence, 1);
    fence->touches = g_hash_table_new(g_direct_hash, g_direct_equal);
    fence->scrolls = g_hash_table_new_full(g_direct_hash, g_direct_equal, g_object_unref, NULL);
    fence->x11_scroll = TRUE;
    GObject *first = g_object_new(G_TYPE_OBJECT, NULL);
    GObject *second = g_object_new(G_TYPE_OBJECT, NULL);
    GObject *third = g_object_new(G_TYPE_OBJECT, NULL);
    GdkDevice *a = (GdkDevice *)first;
    GdkDevice *b = (GdkDevice *)second;
    GdkDevice *c = (GdkDevice *)third;

    // XI2 touchpad deltas have GDK_SCROLL_UNIT_WHEEL but direction SMOOTH.
    // No unit is consulted by the fence, unlike the discrete DOWN event.
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    // A zero-delta X11 baseline during the gap does not prove B's gesture ended.
    g_assert_true(scroll_event(fence, b, GDK_SCROLL_SMOOTH, TRUE));
    // The notice is warranted immediately at resume, before any further gesture.
    g_assert_true(minga_input_fence_set_waiting((uintptr_t)fence, 0));
    g_test_expect_message(NULL, G_LOG_LEVEL_MESSAGE, "*X11 cannot identify a fresh smooth-scroll sequence*");
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_test_assert_expected_messages();
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, TRUE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(scroll_event(fence, b, GDK_SCROLL_SMOOTH, FALSE));
    // Discrete wheel movement remains available and does not rearm smooth scroll.
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    // Only a different native device identity has no retired sequence.
    g_assert_false(scroll_event(fence, c, GDK_SCROLL_SMOOTH, FALSE));
    // A later recovery does not erase the connection-lifetime limitation.
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_true(minga_input_fence_set_waiting((uintptr_t)fence, 0));
    g_assert_true(scroll_event(fence, c, GDK_SCROLL_SMOOTH, FALSE));

    free_fence(fence, NULL);
    g_object_unref(first);
    g_object_unref(second);
    g_object_unref(third);
}

static void test_x11_discrete_only_recovery(void) {
    InputFence *fence = g_new0(InputFence, 1);
    fence->touches = g_hash_table_new(g_direct_hash, g_direct_equal);
    fence->scrolls = g_hash_table_new_full(g_direct_hash, g_direct_equal, g_object_unref, NULL);
    fence->x11_scroll = TRUE;
    GObject *device = g_object_new(G_TYPE_OBJECT, NULL);
    GdkDevice *a = (GdkDevice *)device;

    // X11 itself does not warrant a notice. Independent detents never acquire a smooth phase.
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 0));
    g_assert_false(scroll_event(fence, a, GDK_SCROLL_DOWN, FALSE));
    // A smooth stream first attempted during waiting does warrant the notice.
    g_assert_false(minga_input_fence_set_waiting((uintptr_t)fence, 1));
    g_assert_true(scroll_event(fence, a, GDK_SCROLL_SMOOTH, FALSE));
    g_assert_true(minga_input_fence_set_waiting((uintptr_t)fence, 0));

    free_fence(fence, NULL);
    g_object_unref(device);
}

int main(int argc, char **argv) {
    g_test_init(&argc, &argv, NULL);
    g_test_add_func("/input-fence/surface-unit-smooth-recovery", test_surface_unit_smooth_recovery);
    g_test_add_func("/input-fence/x11-wheel-unit-smooth-recovery", test_x11_wheel_unit_smooth_recovery);
    g_test_add_func("/input-fence/x11-discrete-only-recovery", test_x11_discrete_only_recovery);
    return g_test_run();
}
