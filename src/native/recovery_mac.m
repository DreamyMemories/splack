// Waking from sleep and changes of the network path, for the app to collect. Everything runs on the
// main thread: NSWorkspace posts there, and the path monitor uses the main queue. Nothing here decides
// what a change means, and no address or network name is ever read.
#import <AppKit/AppKit.h>
#import <Network/Network.h>
#include <stdint.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

// A path is kPath, plus kUsable, plus the kind and the index of the interface macOS prefers.
enum { kNone = 0, kWake = 1, kSleep = 2, kUsable = 1, kPath = 16 };
enum { kEvents = 32 };

static uint64_t g_host;
static uint64_t g_tick;
static uint64_t g_events[kEvents];
static NSUInteger g_first, g_count;
static uint64_t g_path;     // the last one queued
static uint64_t g_session;  // a report that was already on its way when its monitor stopped is ignored
static nw_path_monitor_t g_monitor;
static NSMutableArray *g_observers;

static void push(uint64_t event) {
    if (!g_host) return;
    // The newest state matters most.
    if (g_count == kEvents) { g_first = (g_first + 1) % kEvents; g_count--; }
    g_events[(g_first + g_count++) % kEvents] = event;
    (void)blood_ui_post_event(g_host, g_tick, 0, 0, 0);
}

static uint64_t describe(nw_path_t path) {
    nw_path_status_t status = nw_path_get_status(path);
    // `satisfiable` means that a connection would bring the path up, as with a VPN on demand.
    __block uint64_t event = kPath | (status == nw_path_status_satisfied || status == nw_path_status_satisfiable ? kUsable : 0);
    nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
        event |= ((uint64_t)nw_interface_get_type(interface) & 0xff) << 8;
        event |= (uint64_t)nw_interface_get_index(interface) << 32;
        return false;
    });
    return event;
}

static void observe(NSNotificationName name, uint64_t event) {
    [g_observers addObject:[NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:name object:nil queue:nil
                                                                                usingBlock:^(NSNotification *note) { (void)note; push(event); }]];
}

void splack_recovery_stop(void) {
    g_session++;
    g_host = 0;
    g_first = g_count = 0;
    g_path = 0;
    for (id observer in g_observers) [NSWorkspace.sharedWorkspace.notificationCenter removeObserver:observer];
    g_observers = nil;
    if (g_monitor) nw_path_monitor_cancel(g_monitor);
    g_monitor = nil;
}

/// Returns 0 if nothing will be reported. The app then only has its clocks.
uint64_t splack_recovery_start(uint64_t host, uint64_t tick_kind) {
    if (!NSThread.isMainThread || !host) return 0;
    splack_recovery_stop();
    g_host = host;
    g_tick = tick_kind;
    g_observers = [NSMutableArray array];
    observe(NSWorkspaceDidWakeNotification, kWake);
    observe(NSWorkspaceWillSleepNotification, kSleep);
    g_monitor = nw_path_monitor_create();
    if (!g_monitor) return 1;
    uint64_t session = g_session;
    nw_path_monitor_set_queue(g_monitor, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(g_monitor, ^(nw_path_t path) {
        if (session != g_session) return;
        // Most updates are about details that don't matter here. They need not wake the window.
        uint64_t event = describe(path);
        if (event == g_path) return;
        g_path = event;
        push(event);
    });
    nw_path_monitor_start(g_monitor);
    return 1;
}

/// The oldest event, which is then forgotten, or 0.
uint64_t splack_recovery_next(void) {
    if (!g_count) return kNone;
    uint64_t event = g_events[g_first];
    g_first = (g_first + 1) % kEvents;
    g_count--;
    return event;
}
