#pragma once
#include <stdint.h>

uintptr_t minga_input_fence_install(uintptr_t widget);
// Returns nonzero on resume if an X11 smooth-scroll device remains retired.
int minga_input_fence_set_waiting(uintptr_t fence, int waiting);
