// The shared image the remote screen is drawn into. Kept apart from bridge.c because Apple's
// CoreFoundation headers and FreeRDP's Windows-compatibility headers define the same names.
#ifndef ERGORDP_SURFACE_H
#define ERGORDP_SURFACE_H

#include <stddef.h>
#include <stdint.h>

/// Creates an opaque black BGRA IOSurface. Returns an IOSurfaceRef, or NULL.
void* bridge_surface_create(int width, int height);
void bridge_surface_release(void* surface);
/// Locks the surface for writing and returns its pixels.
uint8_t* bridge_surface_lock(void* surface, size_t* bytesPerRow);
void bridge_surface_unlock(void* surface);

#endif
