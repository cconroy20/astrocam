// Moravian Instruments' camera library (libgxccd) is loaded on first use (dlopen), not at launch, so the app starts
// where the library is missing or cannot load. MILibraryLoaded() tries the load; MILibraryError() says why it failed.
// MIEnumerateUSB() wraps gxccd_enumerate_usb, whose callback has no context pointer.
#include "gxccd.h"

int MILibraryLoaded(void);
const char *MILibraryError(void);
// Fills `ids` (up to `max`) with the camera IDs gxccd_enumerate_usb reports and returns how many there were.
int MIEnumerateUSB(int *ids, int max);
