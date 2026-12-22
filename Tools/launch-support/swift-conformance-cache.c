/*
 * Keeps Swift's prebuilt conformance tables in use when Barc runs its own WebKit.
 *
 * Loading a WebKit that replaces the one in the dyld shared cache makes dyld
 * report the cache as overridden. The Swift runtime then gives up on the
 * cache's prebuilt tables and answers every new "is this type P?" by scanning
 * all loaded images, hundreds of times during a launch. That was half of the
 * main thread's launch work.
 *
 * The tables stay valid here: dyld skips entries whose image is not loaded, and
 * the runtime still scans images outside the cache, Barc's WebKit included.
 * Only the Swift runtime gets the tailored answer. The Objective-C runtime must
 * keep hearing the truth, because its prebuilt method caches do depend on
 * nothing being overridden.
 *
 * A library of its own because dyld resolves every symbol an interposing
 * library imports before it runs anything. Inside WebKit that cost each of
 * Barc's processes about 16 ms; here it is three symbols, in Barc alone.
 */
#include <mach-o/dyld.h>
#include <stdbool.h>
#include <string.h>

extern bool dyld_shared_cache_some_image_overridden(void);
extern const char* dyld_image_path_containing_address(const void*);

static bool some_image_overridden(void)
{
    const char* caller = dyld_image_path_containing_address(__builtin_return_address(0));
    if (caller && !strcmp(caller, "/usr/lib/swift/libswiftCore.dylib"))
        return false;
    return dyld_shared_cache_some_image_overridden();
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void* replacement;
    const void* original;
} interpose = {
    (const void*)&some_image_overridden,
    (const void*)&dyld_shared_cache_some_image_overridden
};
