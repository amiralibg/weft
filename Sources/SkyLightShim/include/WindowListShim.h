// WindowListShim — window ids from the public window list, without the rest.
//
// `CGWindowListCopyWindowInfo` builds a dictionary of a dozen boxed values for
// every window. Most callers want to know only which windows are on screen,
// and weft asks on every focus change, desktop switch and placement.
// `CGWindowListCreate` answers exactly that in well under half the time; it is
// public, but Swift marks it unavailable because its array holds raw integers
// rather than objects.

#pragma once

#include <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

/// Ids of the windows on screen, front to back, desktop elements left out.
/// Writes at most `capacity` and returns how many there are — ask again with
/// more room when that is larger. -1 when the list could not be read.
int weft_on_screen_windows(uint32_t *out, int capacity);
