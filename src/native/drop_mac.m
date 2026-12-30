// Files and pictures dragged onto the window. Blood's Mac shell does not accept drags, so this adds a
// transparent view behind its Metal view: it never draws, is never hit by the mouse, and only answers
// AppKit's dragging calls. Everything runs on the main thread. See docs/ATTACHMENTS.md.
//
// Nothing is read until somebody lets go, and nothing is uploaded from here.
#import <AppKit/AppKit.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

enum { kDropFiles = 0, kDropPicture = 1 };
static const NSUInteger kDropsWaiting = 4;
static const NSUInteger kPictureBytes = 64u * 1024u * 1024u;  // the helper accepts no more
static const uint64_t kWakeEvent = 10;                         // ui.engine.EV_TICK

@interface SplackDrop : NSObject
@property(nonatomic) uint64_t kind;
@property(nonatomic) uint64_t x;
@property(nonatomic, strong) NSData *data;
@end
@implementation SplackDrop
@end

static NSMutableArray<SplackDrop *> *g_drops;
static uint64_t g_host;
static uint64_t g_wake = kWakeEvent;
static uint64_t g_hover;  // 0, or one more than the pointer's x

static void wake(void) { if (g_host) (void)blood_ui_post_event(g_host, g_wake, 0, 0, 0); }

static NSString *promise_root(void) {
    return [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"splack.drops-%d", getpid()]];
}

/// Folders of promised files left by a Splack that did not quit normally.
static void sweep_promises(void) {
    NSFileManager *files = NSFileManager.defaultManager;
    for (NSString *name in [files contentsOfDirectoryAtPath:NSTemporaryDirectory() error:nil]) {
        if (![name hasPrefix:@"splack.drops-"]) continue;
        pid_t owner = [name substringFromIndex:13].intValue;
        if (owner > 0 && owner != getpid() && kill(owner, 0) == 0) continue;
        [files removeItemAtPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name] error:nil];
    }
}

static void enqueue(uint64_t kind, uint64_t x, NSData *data) {
    if (!data.length || g_drops.count >= kDropsWaiting) { NSBeep(); return; }
    SplackDrop *drop = [SplackDrop new];
    drop.kind = kind;
    drop.x = x;
    drop.data = data;
    [g_drops addObject:drop];
    wake();
}

/// The same JSON list of paths as a paste.
static void enqueue_files(NSArray<NSURL *> *urls, uint64_t x) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *url in urls) if (url.isFileURL && url.path.length) [paths addObject:url.path];
    if (paths.count) enqueue(kDropFiles, x, [NSJSONSerialization dataWithJSONObject:paths options:NSJSONWritingWithoutEscapingSlashes error:nil]);
}

static NSData *png_from(NSPasteboard *board) {
    NSData *png = [board dataForType:NSPasteboardTypePNG];
    if (png) return png.length <= kPictureBytes ? png : nil;
    NSData *tiff = [board dataForType:NSPasteboardTypeTIFF];
    if (!tiff || tiff.length > kPictureBytes * 4) return nil;
    png = [[NSBitmapImageRep imageRepWithData:tiff] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    return png.length <= kPictureBytes ? png : nil;
}

@interface SplackDropView : NSView
@end

@implementation SplackDropView
- (NSView *)hitTest:(NSPoint)point { (void)point; return nil; }
- (BOOL)isOpaque { return NO; }
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)isAccessibilityElement { return NO; }

- (uint64_t)column:(id<NSDraggingInfo>)info {
    NSPoint point = [self convertPoint:info.draggingLocation fromView:nil];
    return point.x > 0 ? (uint64_t)point.x : 0;
}

- (BOOL)wants:(id<NSDraggingInfo>)info {
    if (!(info.draggingSourceOperationMask & NSDragOperationCopy)) return NO;
    NSPasteboard *board = info.draggingPasteboard;
    return [board canReadObjectForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]
        || [board canReadObjectForClasses:@[NSFilePromiseReceiver.class] options:nil]
        || [board availableTypeFromArray:@[NSPasteboardTypePNG, NSPasteboardTypeTIFF]] != nil;
}

- (void)hover:(uint64_t)value {
    if (g_hover == value) return;
    g_hover = value;
    wake();
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info { return [self draggingUpdated:info]; }
- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)info {
    BOOL wanted = [self wants:info];
    [self hover:wanted ? [self column:info] + 1 : 0];
    return wanted ? NSDragOperationCopy : NSDragOperationNone;
}
- (void)draggingExited:(id<NSDraggingInfo>)info { (void)info; [self hover:0]; }
- (void)draggingEnded:(id<NSDraggingInfo>)info { (void)info; [self hover:0]; }
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)info { return [self wants:info]; }

- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    uint64_t x = [self column:info];
    [self hover:0];
    NSPasteboard *board = info.draggingPasteboard;
    NSArray<NSURL *> *urls = [board readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count) { enqueue_files(urls, x); return YES; }
    // Photos, Mail and browsers write the file only once it has somewhere to go.
    NSArray<NSFilePromiseReceiver *> *promises = [board readObjectsForClasses:@[NSFilePromiseReceiver.class] options:nil];
    if (promises.count && promises.count <= 10) { [self receive:promises at:x]; return YES; }
    NSData *png = png_from(board);
    if (!png) { NSBeep(); return NO; }
    enqueue(kDropPicture, x, png);
    return YES;
}

- (void)receive:(NSArray<NSFilePromiseReceiver *> *)promises at:(uint64_t)x {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *path = [promise_root() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil]) { NSBeep(); return; }
    NSURL *folder = [NSURL fileURLWithPath:path isDirectory:YES];
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    dispatch_group_t group = dispatch_group_create();
    NSMutableArray<NSURL *> *done = [NSMutableArray array];
    for (NSFilePromiseReceiver *promise in promises) {
        __block NSUInteger left = MAX((NSUInteger)1, promise.fileNames.count ?: promise.fileTypes.count);
        dispatch_group_enter(group);
        [promise receivePromisedFilesAtDestination:folder options:@{} operationQueue:queue reader:^(NSURL *url, NSError *error) {
            if (!error) @synchronized (done) { [done addObject:url]; }
            if (left > 0 && --left == 0) dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        if (done.count) enqueue_files(done, x); else NSBeep();
        // The helper takes its own copy within 75 seconds or gives up.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [files removeItemAtPath:path error:nil];
        });
    });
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
    if (!g_drops) { g_drops = [NSMutableArray array]; sweep_promises(); }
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

uint64_t splack_drop_hover(void) { return g_hover; }
uint64_t splack_drop_size(void) { return g_drops.firstObject.data.length; }
uint64_t splack_drop_kind(void) { return g_drops.firstObject.kind; }
uint64_t splack_drop_x(void) { return g_drops.firstObject.x; }

/// Copies the oldest drop and forgets it.
uint64_t splack_drop_take(uint8_t *out, uint64_t size) {
    SplackDrop *drop = g_drops.firstObject;
    if (!drop) return 0;
    uint64_t n = drop.data.length;
    if (out && size >= n) memcpy(out, drop.data.bytes, (size_t)n); else n = 0;
    [g_drops removeObjectAtIndex:0];
    return n;
}

void splack_drop_close(void) {
    g_host = 0;
    [g_drops removeAllObjects];
    [NSFileManager.defaultManager removeItemAtPath:promise_root() error:nil];
}
