#pragma once
#include <stdint.h>

uintptr_t minga_input_fence_install(uintptr_t widget);
void minga_input_fence_set_waiting(uintptr_t fence, int waiting);
