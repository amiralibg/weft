// Window ids on screen (WindowListShim.h).

#include "WindowListShim.h"

int weft_on_screen_windows(uint32_t *out, int capacity) {
    CFArrayRef list = CGWindowListCreate(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID
    );
    if (list == NULL) return -1;
    CFIndex count = CFArrayGetCount(list);
    for (CFIndex i = 0; i < count && i < capacity; i++) {
        out[i] = (uint32_t)(uintptr_t)CFArrayGetValueAtIndex(list, i);
    }
    CFRelease(list);
    return (int)count;
}
