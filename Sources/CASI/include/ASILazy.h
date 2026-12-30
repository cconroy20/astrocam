// ZWO's library is loaded on first use (dlopen), not at launch, so the app still starts where it cannot load
// (it is built for macOS 15). ASILibraryLoaded() tries the load; ASILibraryError() says why it failed.
int ASILibraryLoaded(void);
const char *ASILibraryError(void);
