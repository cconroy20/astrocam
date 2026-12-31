// Stand-ins for ZWO's ASI SDK. Each function forwards to libASICamera2.dylib, which is opened with dlopen on the first
// call. ZWO builds the library for macOS 15; opening it lazily lets the app run on macOS 14, where the open may fail.
// If it does, every call reports an error and the camera count is zero.
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include "ASICamera2.h"
#include "ASILazy.h"

static void *lib;
static char err[512];
static pthread_once_t once = PTHREAD_ONCE_INIT;

static void load(void) {
    lib = dlopen("@rpath/libASICamera2.dylib", RTLD_NOW | RTLD_LOCAL);
    if (!lib) { const char *e = dlerror(); snprintf(err, sizeof err, "%s", e ? e : "unknown error"); }
}
int ASILibraryLoaded(void) { pthread_once(&once, load); return lib != NULL; }
const char *ASILibraryError(void) { pthread_once(&once, load); return err; }
static void *sym(const char *name) { return ASILibraryLoaded() ? dlsym(lib, name) : NULL; }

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

FN(int, ASIGetNumOfConnectedCameras, (void), (), 0)
FN(ASI_ERROR_CODE, ASIGetCameraProperty, (ASI_CAMERA_INFO *i, int n), (i, n), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetCameraPropertyByID, (int id, ASI_CAMERA_INFO *i), (id, i), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIOpenCamera, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIInitCamera, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASICloseCamera, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetNumOfControls, (int id, int *n), (id, n), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetControlCaps, (int id, int k, ASI_CONTROL_CAPS *c), (id, k, c), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetControlValue, (int id, ASI_CONTROL_TYPE t, long *v, ASI_BOOL *a), (id, t, v, a), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISetControlValue, (int id, ASI_CONTROL_TYPE t, long v, ASI_BOOL a), (id, t, v, a), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISetROIFormat, (int id, int w, int h, int bin, ASI_IMG_TYPE t), (id, w, h, bin, t), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISetStartPos, (int id, int x, int y), (id, x, y), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIStartVideoCapture, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIStopVideoCapture, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetVideoData, (int id, unsigned char *b, long n, int ms), (id, b, n, ms), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIStartExposure, (int id, ASI_BOOL dark), (id, dark), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIStopExposure, (int id), (id), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetExpStatus, (int id, ASI_EXPOSURE_STATUS *s), (id, s), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetDataAfterExp, (int id, unsigned char *b, long n), (id, b, n), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetGainOffset, (int id, int *a, int *b, int *c, int *d), (id, a, b, c, d), ASI_ERROR_GENERAL_ERROR)
FN(char *, ASIGetSDKVersion, (void), (), "")
FN(ASI_ERROR_CODE, ASIGetSerialNumber, (int id, ASI_SN *s), (id, s), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetDroppedFrames, (int id, int *n), (id, n), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetCameraSupportMode, (int id, ASI_SUPPORTED_MODE *m), (id, m), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetCameraMode, (int id, ASI_CAMERA_MODE *m), (id, m), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISetCameraMode, (int id, ASI_CAMERA_MODE m), (id, m), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISendSoftTrigger, (int id, ASI_BOOL start), (id, start), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASISetTriggerOutputIOConf, (int id, ASI_TRIG_OUTPUT_PIN pin, ASI_BOOL high, long delay, long duration), (id, pin, high, delay, duration), ASI_ERROR_GENERAL_ERROR)
FN(ASI_ERROR_CODE, ASIGetTriggerOutputIOConf, (int id, ASI_TRIG_OUTPUT_PIN pin, ASI_BOOL *high, long *delay, long *duration), (id, pin, high, delay, duration), ASI_ERROR_GENERAL_ERROR)
