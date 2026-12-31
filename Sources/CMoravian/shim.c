// Stand-ins for Moravian Instruments' gxccd library. Each function forwards to libgxccd.dylib, which is opened with
// dlopen on the first call. If the library is missing or fails to load, every call reports an error (-1, NULL or
// nothing) and the camera count is zero. The file mirrors Sources/CASI/shim.c.
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include "MoravianLazy.h"

static void *lib;
static char err[512];
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void load(void) {
    lib = dlopen("@rpath/libgxccd.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lib) { const char *e = dlerror(); snprintf(err, sizeof err, "%s", e ? e : "unknown error"); }
}
int MILibraryLoaded(void) { pthread_once(&once, load); return lib != NULL; }
const char *MILibraryError(void) { pthread_once(&once, load); return err; }
static void *sym(const char *name) { return MILibraryLoaded() ? dlsym(lib, name) : NULL; }

// The cached pointer is read and written atomically (the load itself is pthread_once), so tabs on different threads
// may call at once; a failed lookup is not cached, and the call reports the FAIL value.
// FN(return type, name, parameter list, argument list, value when the library is missing)
#define FN(R, NAME, PARAMS, ARGS, FAIL) \
    R NAME PARAMS { \
        static void *cached; \
        void *p = __atomic_load_n(&cached, __ATOMIC_ACQUIRE); \
        if (!p) { p = sym(#NAME); if (p) __atomic_store_n(&cached, p, __ATOMIC_RELEASE); } \
        R (*f) PARAMS = (R (*) PARAMS)p; \
        return f ? f ARGS : (FAIL); }
// The same for a function that returns nothing.
#define FNV(NAME, PARAMS, ARGS) \
    void NAME PARAMS { \
        static void *cached; \
        void *p = __atomic_load_n(&cached, __ATOMIC_ACQUIRE); \
        if (!p) { p = sym(#NAME); if (p) __atomic_store_n(&cached, p, __ATOMIC_RELEASE); } \
        void (*f) PARAMS = (void (*) PARAMS)p; \
        if (f) f ARGS; }

FNV(gxccd_configure, (const char *ini_path), (ini_path))
FNV(gxccd_enumerate_usb, (enum_callback_t callback), (callback))
FN(camera_t *, gxccd_initialize_usb, (int camera_id), (camera_id), NULL)
FNV(gxccd_release, (camera_t *camera), (camera))
FN(int, gxccd_get_boolean_parameter, (camera_t *c, int index, bool *value), (c, index, value), -1)
FN(int, gxccd_get_integer_parameter, (camera_t *c, int index, int *value), (c, index, value), -1)
FN(int, gxccd_get_string_parameter, (camera_t *c, int index, char *buf, size_t size), (c, index, buf, size), -1)
FN(int, gxccd_get_value, (camera_t *c, int index, float *value), (c, index, value), -1)
FN(int, gxccd_set_temperature, (camera_t *c, float temp), (c, temp), -1)
FN(int, gxccd_set_temperature_ramp, (camera_t *c, float ramp), (c, ramp), -1)
FN(int, gxccd_set_binning, (camera_t *c, int x, int y), (c, x, y), -1)
FN(int, gxccd_set_preflash, (camera_t *c, double t, int n), (c, t, n), -1)
FN(int, gxccd_start_exposure, (camera_t *c, double t, bool shutter, int x, int y, int w, int h), (c, t, shutter, x, y, w, h), -1)
FN(int, gxccd_start_exposure_trigger, (camera_t *c, double t, bool shutter, int x, int y, int w, int h), (c, t, shutter, x, y, w, h), -1)
FN(int, gxccd_abort_exposure, (camera_t *c, bool download), (c, download), -1)
FN(int, gxccd_image_ready, (camera_t *c, bool *ready), (c, ready), -1)
FN(int, gxccd_read_image, (camera_t *c, void *buf, size_t size), (c, buf, size), -1)
FN(int, gxccd_open_shutter, (camera_t *c), (c), -1)
FN(int, gxccd_close_shutter, (camera_t *c), (c), -1)
FN(int, gxccd_enumerate_read_modes, (camera_t *c, int index, char *buf, size_t size), (c, index, buf, size), -1)
FN(int, gxccd_set_read_mode, (camera_t *c, int mode), (c, mode), -1)
FN(int, gxccd_set_gain, (camera_t *c, uint16_t gain), (c, gain), -1)
FN(int, gxccd_convert_gain, (camera_t *c, uint16_t gain, double *db, double *times), (c, gain, db, times), -1)
FN(int, gxccd_enumerate_filters, (camera_t *c, int index, char *buf, size_t size, uint32_t *color, int *offset), (c, index, buf, size, color, offset), -1)
FN(int, gxccd_set_filter, (camera_t *c, int index), (c, index), -1)
FN(int, gxccd_reinit_filter_wheel, (camera_t *c, int *num), (c, num), -1)
FN(int, gxccd_set_fan, (camera_t *c, uint8_t speed), (c, speed), -1)
FN(int, gxccd_set_window_heating, (camera_t *c, uint8_t heating), (c, heating), -1)
FN(int, gxccd_get_image_time_stamp, (camera_t *c, int *year, int *month, int *day, int *hour, int *minute, double *second),
   (c, year, month, day, hour, minute, second), -1)
FN(int, gxccd_get_gps_data2, (camera_t *c, double *lat, double *lon, double *msl, double *geoid, int *year, int *month, int *day,
                              int *hour, int *minute, double *second, unsigned int *sats, bool *fix),
   (c, lat, lon, msl, geoid, year, month, day, hour, minute, second, sats, fix), -1)
FNV(gxccd_get_last_error, (camera_t *c, char *buf, size_t size), (c, buf, size))

// gxccd_enumerate_usb passes each ID to a callback that carries no context, so the IDs go through a static array.
// The caller holds the driver lock; the mutex makes sure two scans never share the array.
static int collected[64], collectedCount;
static pthread_mutex_t enumLock = PTHREAD_MUTEX_INITIALIZER;
static void collect(int id) { if (collectedCount < 64) collected[collectedCount++] = id; }
int MIEnumerateUSB(int *ids, int max) {
    if (!MILibraryLoaded()) return 0;
    pthread_mutex_lock(&enumLock);
    collectedCount = 0;
    gxccd_enumerate_usb(collect);
    int n = collectedCount < max ? collectedCount : max;
    for (int i = 0; i < n; i++) ids[i] = collected[i];
    pthread_mutex_unlock(&enumLock);
    return n;
}
