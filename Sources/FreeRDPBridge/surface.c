#include "surface.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOSurface/IOSurface.h>

void* bridge_surface_create(int width, int height) {
    int bytesPerElement = 4;
    int32_t format = 'BGRA';
    CFNumberRef w = CFNumberCreate(NULL, kCFNumberIntType, &width);
    CFNumberRef h = CFNumberCreate(NULL, kCFNumberIntType, &height);
    CFNumberRef b = CFNumberCreate(NULL, kCFNumberIntType, &bytesPerElement);
    CFNumberRef f = CFNumberCreate(NULL, kCFNumberSInt32Type, &format);
    const void* keys[] = { kIOSurfaceWidth, kIOSurfaceHeight, kIOSurfaceBytesPerElement, kIOSurfacePixelFormat };
    const void* values[] = { w, h, b, f };
    CFDictionaryRef properties = CFDictionaryCreate(NULL, keys, values, 4, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    IOSurfaceRef surface = IOSurfaceCreate(properties);
    CFRelease(properties);
    CFRelease(w);
    CFRelease(h);
    CFRelease(b);
    CFRelease(f);
    if (!surface) return NULL;

    // Start opaque black rather than whatever the memory held.
    IOSurfaceLock(surface, 0, NULL);
    uint8_t* base = IOSurfaceGetBaseAddress(surface);
    size_t rowBytes = IOSurfaceGetBytesPerRow(surface);
    for (int y = 0; y < height; y++) {
        uint32_t* row = (uint32_t*)(base + (size_t)y * rowBytes);
        for (int x = 0; x < width; x++) row[x] = 0xFF000000u;
    }
    IOSurfaceUnlock(surface, 0, NULL);
    return surface;
}

void bridge_surface_release(void* surface) {
    if (surface) CFRelease((IOSurfaceRef)surface);
}

uint8_t* bridge_surface_lock(void* surface, size_t* bytesPerRow) {
    IOSurfaceRef ref = surface;
    IOSurfaceLock(ref, 0, NULL);
    *bytesPerRow = IOSurfaceGetBytesPerRow(ref);
    return IOSurfaceGetBaseAddress(ref);
}

void bridge_surface_unlock(void* surface) {
    IOSurfaceUnlock((IOSurfaceRef)surface, 0, NULL);
}
