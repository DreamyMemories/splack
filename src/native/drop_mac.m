// Files and pictures dragged onto the window. Blood's Mac shell does not accept drags, so this adds a
// transparent view behind its Metal view: it never draws, is never hit by the mouse, and only answers
// AppKit's dragging calls. Everything runs on the main thread.
//
// While a drag is over the window, the app describes the composers it has just drawn as zones, each
// with an opaque token. A drop is stamped with the token under the pointer when the button is
// released, and keeps it until its files arrive. Nothing here knows what a token stands for, and
// nothing is read before the drop or uploaded from here.
#import <AppKit/AppKit.h>
#include <errno.h>
#include <libproc.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

enum { kDropFiles = 0, kDropPicture = 1, kDropFailed = 2 };
enum { kZones = 16 };                                          // six panes, each with a thread
static const NSUInteger kDropsWaiting = 4;                     // promises included
static const NSUInteger kFiles = 10;                           // in one message
static const NSUInteger kPictureBytes = 64u * 1024u * 1024u;   // the helper accepts no more
static const int64_t kCopySeconds = 300;                       // for the helper to take its copy
static double g_promise_seconds = 600;                         // for another app to write its files

typedef struct { uint64_t token; double x, y, w, h; } Zone;

@interface SplackDrop : NSObject
@property(nonatomic) uint64_t kind;
@property(nonatomic) uint64_t token;
@property(nonatomic, strong) NSData *data;
@end
@implementation SplackDrop
@end

/// Files another app has yet to write. The token is the destination at the time of the drop.
@interface SplackPromise : NSObject
@property(nonatomic) uint64_t token;
@property(nonatomic) NSUInteger left;
@property(nonatomic, strong) NSString *folder;
@property(nonatomic, strong) NSOperationQueue *queue;
@property(nonatomic, strong) NSMutableArray<NSURL *> *urls;
@end
@implementation SplackPromise
@end

static NSMutableArray<SplackDrop *> *g_drops;
static NSMutableArray<SplackPromise *> *g_promises;
static uint64_t g_host;
static uint64_t g_wake;
static BOOL g_over;        // something acceptable is over the window
static uint64_t g_hover;   // the token under the pointer at AppKit's last update
static uint64_t g_landed;  // the token of the last accepted drop, until the app asks
static Zone g_zones[kZones];
static NSUInteger g_zone_count;
static double g_width, g_height;  // the window the zones were drawn for
static NSString *g_temp;          // replaced in tests

static void wake(void) { if (g_host) (void)blood_ui_post_event(g_host, g_wake, 0, 0, 0); }

// ---- the folder for promised files

static NSString *promises_folder(void) {
    return [g_temp ?: NSTemporaryDirectory() stringByAppendingPathComponent:@"splack.drops"];
}

/// The start time tells a process from a later one with the same ID.
static NSString *process_name(pid_t process) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, sizeof info) != (int)sizeof info) return nil;
    return [NSString stringWithFormat:@"%d-%llu-%llu", process, info.pbi_start_tvsec, info.pbi_start_tvusec];
}

static NSString *own_folder(void) {
    NSString *name = process_name(getpid());
    return name ? [promises_folder() stringByAppendingPathComponent:name] : nil;
}

/// A real folder of this user. A link, or something of another user in its place, is refused.
static BOOL is_private(NSString *path) {
    struct stat info;
    return lstat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == getuid() && !(info.st_mode & 077);
}

static BOOL make_private(NSString *path) {
    return (mkdir(path.fileSystemRepresentation, 0700) == 0 || errno == EEXIST) && is_private(path);
}

/// Folders left by a Splack that did not quit normally. Only names this file writes are touched, and
/// only once their process is certainly gone.
static void sweep_promises(void) {
    NSString *root = promises_folder();
    if (!is_private(root)) return;
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *name in [files contentsOfDirectoryAtPath:root error:nil]) {
        if ([name rangeOfString:@"^[1-9][0-9]{0,8}-[0-9]+-[0-9]+$" options:NSRegularExpressionSearch].location == NSNotFound) continue;
        pid_t owner = name.intValue;
        NSString *running = process_name(owner);
        if (running ? [running isEqualToString:name] : (kill(owner, 0) == 0 || errno != ESRCH)) continue;
        NSString *path = [root stringByAppendingPathComponent:name];
        if (is_private(path)) [files removeItemAtPath:path error:nil];
    }
}

// ---- what the app collects

static BOOL has_room(void) { return g_host && g_drops.count + g_promises.count < kDropsWaiting; }

static void enqueue(uint64_t kind, uint64_t token, NSData *data) {
    SplackDrop *drop = [SplackDrop new];
    drop.kind = kind;
    drop.token = token;
    drop.data = data;
    [g_drops addObject:drop];
    wake();
}

/// The same JSON list of paths as a paste. One too many is enough for the app to explain the limit.
static NSData *paths_from(NSArray<NSURL *> *urls) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *url in urls) {
        if (paths.count > kFiles) break;
        if (url.isFileURL && url.path.length) [paths addObject:url.path];
    }
    return paths.count ? [NSJSONSerialization dataWithJSONObject:paths options:NSJSONWritingWithoutEscapingSlashes error:nil] : nil;
}

static NSData *png_from(NSPasteboard *board) {
    NSData *png = [board dataForType:NSPasteboardTypePNG];
    if (png) return png.length <= kPictureBytes ? png : nil;
    NSData *tiff = [board dataForType:NSPasteboardTypeTIFF];
    if (!tiff || tiff.length > kPictureBytes * 4) return nil;
    png = [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return png.length <= kPictureBytes ? png : nil;
}

/// All or nothing. A promise that was finished or given up before is ignored.
static void finish(SplackPromise *promise, BOOL ok) {
    if (![g_promises containsObject:promise]) return;
    [g_promises removeObject:promise];
    NSString *folder = promise.folder;
    NSData *paths = ok ? paths_from(promise.urls) : nil;
    enqueue(paths ? kDropFiles : kDropFailed, promise.token, paths);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (paths ? kCopySeconds : 0) * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
    });
}

static BOOL receive(NSArray<NSFilePromiseReceiver *> *receivers, uint64_t token) {
    NSString *own = own_folder();
    if (!own || !make_private(promises_folder()) || !make_private(own)) return NO;
    SplackPromise *promise = [SplackPromise new];
    promise.token = token;
    promise.folder = [own stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    promise.urls = [NSMutableArray array];
    promise.queue = [NSOperationQueue new];
    promise.queue.maxConcurrentOperationCount = 1;
    if (!make_private(promise.folder)) return NO;
    [g_promises addObject:promise];
    NSURL *folder = [NSURL fileURLWithPath:promise.folder isDirectory:YES];
    NSUInteger expected = 0;
    for (NSFilePromiseReceiver *receiver in receivers) {
        [receiver receivePromisedFilesAtDestination:folder options:@{} operationQueue:promise.queue reader:^(NSURL *url, NSError *error) {
            // Counted on the main thread, so none can arrive before `left` is set below.
            dispatch_async(dispatch_get_main_queue(), ^{
                if (error || !url) { finish(promise, NO); return; }
                [promise.urls addObject:url];
                if (promise.left > 0 && --promise.left == 0) finish(promise, YES);
            });
        }];
        // The names are known only after asking.
        expected += MAX((NSUInteger)1, receiver.fileNames.count);
    }
    promise.left = expected;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(g_promise_seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ finish(promise, NO); });
    return YES;
}

// ---- the view

@interface SplackDropView : NSView
@end

@implementation SplackDropView
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }
- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)isAccessibilityElement { return NO; }

/// The zone under the pointer, or 0. Zones drawn for another window size count for nothing.
- (uint64_t)token:(id<NSDraggingInfo>)info {
    NSSize size = self.bounds.size;
    if (!g_over || fabs(size.width - g_width) > 1 || fabs(size.height - g_height) > 1) return 0;
    NSPoint point = [self convertPoint:info.draggingLocation fromView:nil];
    double x = point.x, y = size.height - point.y;  // zones start at the top
    for (NSUInteger i = 0; i < g_zone_count; i++) {
        Zone zone = g_zones[i];
        if (x >= zone.x && x < zone.x + zone.w && y >= zone.y && y < zone.y + zone.h) return zone.token;
    }
    return 0;
}

- (BOOL)wants:(NSPasteboard *)board {
    return [board canReadObjectForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]
        || [board canReadObjectForClasses:@[NSFilePromiseReceiver.class] options:nil]
        || [board availableTypeFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF]] != nil;
}

- (void)leave {
    BOOL changed = g_over || g_hover;
    g_over = NO;
    g_hover = 0;
    g_zone_count = 0;
    if (changed) wake();
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    [self leave];
    if (!g_host || ![self wants:info.draggingPasteboard]) return NSDragOperationNone;
    // The app answers with zones, and AppKit keeps asking while the pointer rests.
    g_over = YES;
    wake();
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    uint64_t token = info.draggingSourceOperationMask & NSDragOperationCopy ? [self token:info] : 0;
    if (token != g_hover) { g_hover = token; wake(); }
    return token ? NSDragOperationCopy : NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>)info { (void)info; [self leave]; }
- (void)draggingEnded:(id<NSDraggingInfo>)info { (void)info; [self leave]; }

/// Only where the pointer was last shown to be welcome. If the composer there has changed since, the
/// drag slides back instead of landing in its replacement.
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)info {
    uint64_t token = [self token:info];
    return token && token == g_hover && has_room();
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    BOOL ready = [self prepareForDragOperation:info];
    uint64_t token = g_hover;
    [self leave];
    if (!ready || ![self accept:info.draggingPasteboard token:token]) return NO;
    g_landed = token;
    wake();
    return YES;
}

- (BOOL)accept:(NSPasteboard *)board token:(uint64_t)token {
    NSData *paths = paths_from([board readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]);
    if (paths) { enqueue(kDropFiles, token, paths); return YES; }
    // Photos, Mail and browsers write the file only once it has somewhere to go.
    NSArray<NSFilePromiseReceiver *> *receivers = [board readObjectsForClasses:@[NSFilePromiseReceiver.class] options:nil];
    if (receivers.count) return receivers.count <= kFiles && receive(receivers, token);
    NSData *png = png_from(board);
    if (!png.length) return NO;
    enqueue(kDropPicture, token, png);
    return YES;
}
@end

static NSView *metal_view(void) {
    for (NSWindow *window in NSApp.windows)
        for (NSView *view in window.contentView.subviews)
            if ([NSStringFromClass(view.class) isEqualToString:@"UiMetalView"]) return view;
    return nil;
}

/// Returns 0 without a window, as in a headless preview.
uint64_t splack_drop_attach(uint64_t host, uint64_t wake_kind) {
    if (!NSThread.isMainThread || !host || !NSApp) return 0;
    NSView *metal = metal_view();
    if (!metal) return 0;
    if (!g_drops) { g_drops = [NSMutableArray array]; g_promises = [NSMutableArray array]; }
    sweep_promises();
    g_host = host;
    g_wake = wake_kind;
    SplackDropView *view = [[SplackDropView alloc] initWithFrame:metal.superview.bounds];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSMutableArray<NSPasteboardType> *types = [@[NSPasteboardTypeFileURL, NSPasteboardTypePNG, NSPasteboardTypeTIFF] mutableCopy];
    [types addObjectsFromArray:NSFilePromiseReceiver.readableDraggedTypes];
    [view registerForDraggedTypes:types];
    // Below, because Blood treats any view above its own as an embedded control and changes how it
    // composites. AppKit skips views that accept no drags, so this one still receives them.
    [metal.superview addSubview:view positioned:NSWindowBelow relativeTo:metal];
    return 1;
}

/// Whether zones are wanted. They are forgotten when the drag ends or leaves.
uint64_t splack_drop_over(void) { return g_over; }

/// Replace the zones: the window's size first, then each zone from its top left corner.
void splack_drop_window(uint64_t w, uint64_t h) { g_zone_count = 0; g_width = (double)w; g_height = (double)h; }
void splack_drop_zone(uint64_t token, uint64_t x, uint64_t y, uint64_t w, uint64_t h) {
    if (!g_over || !token || g_zone_count >= kZones) return;
    g_zones[g_zone_count++] = (Zone){token, (double)x, (double)y, (double)w, (double)h};
}

uint64_t splack_drop_hover(void) { return g_hover; }
uint64_t splack_drop_landed(void) { uint64_t token = g_landed; g_landed = 0; return token; }

/// Whether a drop still has something to deliver for this token.
uint64_t splack_drop_held(uint64_t token) {
    for (SplackDrop *drop in g_drops) if (drop.token == token) return 1;
    for (SplackPromise *promise in g_promises) if (promise.token == token) return 1;
    return 0;
}

/// The oldest delivery: its token, or 0 if there is none, then its kind and size.
uint64_t splack_drop_next(void) { return g_drops.firstObject.token; }
uint64_t splack_drop_kind(void) { return g_drops.firstObject.kind; }
uint64_t splack_drop_size(void) { return g_drops.firstObject.data.length; }

/// Copies the oldest delivery and forgets it.
uint64_t splack_drop_take(uint8_t *out, uint64_t size) {
    SplackDrop *drop = g_drops.firstObject;
    if (!drop) return 0;
    uint64_t n = drop.data.length;
    if (n && out && size >= n) memcpy(out, drop.data.bytes, (size_t)n); else n = 0;
    [g_drops removeObjectAtIndex:0];
    return n;
}

void splack_drop_close(void) {
    g_host = 0;
    g_over = NO;
    g_hover = g_landed = 0;
    g_zone_count = 0;
    [g_drops removeAllObjects];
    [g_promises removeAllObjects];
    NSString *own = own_folder();
    if (own && is_private(promises_folder()) && is_private(own)) [NSFileManager.defaultManager removeItemAtPath:own error:nil];
}
