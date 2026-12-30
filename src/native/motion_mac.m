#import <AppKit/AppKit.h>

// Read on the main thread. The window host doesn't yet supply this preference.
int32_t splack_reduce_motion(void) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion;
}
