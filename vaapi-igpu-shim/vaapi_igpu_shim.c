/*
 * vaapi_igpu_shim - Redirect Qt6 Multimedia FFmpeg VA-API decode in KDE
 * plasmashell (e.g. live video wallpapers) away from the first DRM render node
 * (often the headless BC-160 at /dev/dri/renderD128) to a chosen display GPU
 * via PLASMA_VAAPI_DEVICE (e.g. /dev/dri/by-path/pci-0000:08:00.0-render).
 *
 * Strictly scoped to process name "plasmashell" and av_hwdevice_ctx_create()
 * when type == AV_HWDEVICE_TYPE_VAAPI and device == NULL.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define AV_HWDEVICE_TYPE_VAAPI 3

typedef int (*av_hwdevice_ctx_create_fn)(void **device_ctx, int type,
                                        const char *device, void *opts,
                                        int flags);

extern char *program_invocation_short_name;

static av_hwdevice_ctx_create_fn resolve_real_fn(void) {
    av_hwdevice_ctx_create_fn fn = NULL;

    /* Qt plugins load libavutil via dlopen(RTLD_LOCAL), so RTLD_NEXT alone misses it. */
    const char *libs[] = { "libavutil.so.61", "libavutil.so.60", "libavutil.so.59", "libavutil.so" };
    const char *vers[] = { "LIBAVUTIL_61",    "LIBAVUTIL_60",    "LIBAVUTIL_59",    NULL };

    for (size_t i = 0; i < sizeof(libs) / sizeof(libs[0]) && !fn; i++) {
        void *h = dlopen(libs[i], RTLD_LAZY | RTLD_NOLOAD);
        if (!h) {
            continue;
        }
        if (vers[i]) {
            fn = (av_hwdevice_ctx_create_fn)dlvsym(h, "av_hwdevice_ctx_create", vers[i]);
        }
        if (!fn) {
            fn = (av_hwdevice_ctx_create_fn)dlsym(h, "av_hwdevice_ctx_create");
        }
    }
    if (!fn) {
        fn = (av_hwdevice_ctx_create_fn)dlsym(RTLD_NEXT, "av_hwdevice_ctx_create");
    }
    return fn;
}

int av_hwdevice_ctx_create(void **device_ctx, int type, const char *device,
                           void *opts, int flags) {
    static av_hwdevice_ctx_create_fn real_fn = NULL;
    if (!real_fn) {
        real_fn = resolve_real_fn();
        if (!real_fn) {
            return -1;
        }
    }

    char resolved[PATH_MAX];
    if (type == AV_HWDEVICE_TYPE_VAAPI && device == NULL &&
        program_invocation_short_name &&
        strcmp(program_invocation_short_name, "plasmashell") == 0) {
        const char *env_dev = getenv("PLASMA_VAAPI_DEVICE");
        if (env_dev && env_dev[0] &&
            realpath(env_dev, resolved) != NULL &&
            access(resolved, R_OK | W_OK) == 0) {
            device = resolved;
        }
    }

    return real_fn(device_ctx, type, device, opts, flags);
}
