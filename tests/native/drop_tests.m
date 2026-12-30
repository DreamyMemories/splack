// Offline checks of src/native/drop_mac.m with a window that is never shown, private pasteboards and
// files only in the folder given as the first argument. Run with sh scripts/test-drop.sh.
#include "../../src/native/drop_mac.m"

static int g_failures, g_wakes;
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)mods; (void)a; (void)b;
    if (host == 7 && kind == 10) g_wakes++;
    return 1;
}
#define CHECK(ok) do { if (!(ok)) { g_failures++; printf("FAILED line %d: %s\n", __LINE__, #ok); } } while (0)

@interface UiMetalView : NSView
@end
@implementation UiMetalView
@end

@interface Drag : NSObject
@property(nonatomic, strong) NSPasteboard *draggingPasteboard;
@property(nonatomic) NSPoint draggingLocation;
@property(nonatomic) NSDragOperation draggingSourceOperationMask;
@end
@implementation Drag
@end

/// Another app that writes its files when the test says so.
@interface Receiver : NSObject
@property(nonatomic, strong) NSArray<NSString *> *fileNames;
@property(nonatomic, strong) NSURL *folder;
@property(nonatomic, copy) void (^reader)(NSURL *, NSError *);
@end
@implementation Receiver
- (void)receivePromisedFilesAtDestination:(NSURL *)folder options:(NSDictionary *)options operationQueue:(NSOperationQueue *)queue
                                   reader:(void (^)(NSURL *, NSError *))reader {
    (void)options; (void)queue;
    self.folder = folder;
    self.reader = reader;
}
- (void)write:(NSString *)name {
    NSURL *url = [self.folder URLByAppendingPathComponent:name];
    [NSData.data writeToURL:url atomically:NO];
    self.reader(url, nil);
}
@end

static Receiver *receiver(NSArray<NSString *> *names) {
    Receiver *made = [Receiver new];
    made.fileNames = names;
    return made;
}

static NSMutableArray<NSPasteboard *> *g_boards;

/// `y` is measured from the top, like a zone.
static Drag *drag(CGFloat x, CGFloat y) {
    Drag *info = [Drag new];
    info.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
    [g_boards addObject:info.draggingPasteboard];
    info.draggingLocation = NSMakePoint(x, 600 - y);
    info.draggingSourceOperationMask = NSDragOperationCopy;
    [info.draggingPasteboard clearContents];
    return info;
}

static Drag *file_drag(CGFloat x, CGFloat y) {
    Drag *info = drag(x, y);
    [info.draggingPasteboard writeObjects:@[[NSURL fileURLWithPath:@"/nowhere/a \"b\".txt"], [NSURL fileURLWithPath:@"/nowhere/c.png"]]];
    return info;
}

/// A thread beside two stacked panes.
static void offer(uint64_t top, uint64_t below, uint64_t thread) {
    splack_drop_window(800, 600);
    splack_drop_zone(top, 200, 10, 300, 285);
    splack_drop_zone(below, 200, 305, 300, 285);
    splack_drop_zone(thread, 500, 10, 290, 580);
}

static void settle(double seconds) { CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false); }

static NSArray *take_paths(void) {
    uint8_t bytes[4096];
    uint64_t n = splack_drop_take(bytes, sizeof bytes);
    return n ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:n] options:0 error:nil] : nil;
}

static BOOL exists(NSString *path) { struct stat info; return lstat(path.fileSystemRepresentation, &info) == 0; }

@interface NSView (DragRouting)
- (NSView *)_hitTest:(NSPoint *)point dragTypes:(NSSet *)types;
@end

static void check_zones(SplackDropView *view) {
    Drag *text = drag(300, 100);
    [text.draggingPasteboard setString:@"words" forType:NSPasteboardTypeString];
    [view draggingEntered:(id)text];
    CHECK(!splack_drop_over());
    Drag *link = drag(300, 100);
    [link.draggingPasteboard writeObjects:@[[NSURL URLWithString:@"https://example.org/a"]]];
    [view draggingEntered:(id)link];
    CHECK(!splack_drop_over());

    // Nothing is welcome until the app has said where.
    Drag *files = file_drag(300, 100);
    offer(1, 2, 3);
    g_wakes = 0;
    CHECK([view draggingEntered:(id)files] == NSDragOperationNone && splack_drop_over() && g_wakes == 1);
    CHECK([view draggingUpdated:(id)files] == NSDragOperationNone && ![view performDragOperation:(id)files]);
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    g_wakes = 0;
    CHECK([view draggingUpdated:(id)files] == NSDragOperationCopy && splack_drop_hover() == 1 && g_wakes == 1);
    CHECK([view draggingUpdated:(id)files] == NSDragOperationCopy && g_wakes == 1);  // no change, no wake
    // Height tells stacked panes apart. Gaps, edges and the sidebar belong to nobody.
    struct { double x, y; uint64_t token; } spots[] = {
        {200, 10, 1}, {499, 294, 1}, {300, 295, 0}, {300, 300, 0}, {300, 305, 2}, {300, 589, 2}, {300, 590, 0},
        {500, 300, 3}, {789, 11, 3}, {790, 300, 0}, {199, 100, 0}, {300, 9, 0}, {-5, 100, 0}, {300, 700, 0}};
    for (size_t i = 0; i < sizeof spots / sizeof *spots; i++) {
        files.draggingLocation = NSMakePoint(spots[i].x, 600 - spots[i].y);
        NSDragOperation shown = [view draggingUpdated:(id)files];
        CHECK(splack_drop_hover() == spots[i].token && shown == (spots[i].token ? NSDragOperationCopy : NSDragOperationNone));
    }
    [view draggingExited:(id)files];
    CHECK(!splack_drop_over() && !splack_drop_hover() && !g_zone_count && !splack_drop_landed());

    // The drop is stamped with the zone it was over, and keeps it.
    files = file_drag(300, 400);
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    [view draggingUpdated:(id)files];
    CHECK([view prepareForDragOperation:(id)files] && [view performDragOperation:(id)files]);
    [view draggingEnded:(id)files];
    offer(8, 9, 10);
    CHECK(splack_drop_landed() == 2 && splack_drop_landed() == 0 && splack_drop_next() == 2 && splack_drop_held(2) && !splack_drop_held(1));
    CHECK(splack_drop_kind() == kDropFiles && splack_drop_size() > 0);
    CHECK([take_paths() isEqual:(@[@"/nowhere/a \"b\".txt", @"/nowhere/c.png"])] && !splack_drop_next() && !splack_drop_held(2));

    // The composer was replaced between the last highlight and the drop.
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    [view draggingUpdated:(id)files];
    offer(1, 20, 3);
    CHECK(![view prepareForDragOperation:(id)files] && ![view performDragOperation:(id)files] && !splack_drop_next() && !splack_drop_landed());
    // Zones of another window size.
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    [view draggingUpdated:(id)files];
    [view setFrameSize:NSMakeSize(800, 500)];
    CHECK(![view performDragOperation:(id)files] && !splack_drop_next());
    [view setFrameSize:NSMakeSize(800, 600)];
    // The app covered its composers.
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    [view draggingUpdated:(id)files];
    splack_drop_window(800, 600);
    CHECK(![view performDragOperation:(id)files] && !splack_drop_next());
    files.draggingSourceOperationMask = NSDragOperationMove;
    [view draggingEntered:(id)files];
    offer(1, 2, 3);
    CHECK([view draggingUpdated:(id)files] == NSDragOperationNone && ![view performDragOperation:(id)files]);

    NSBitmapImageRep *dot = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:3 pixelsHigh:2 bitsPerSample:8
        samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    Drag *picture = drag(700, 40);
    [picture.draggingPasteboard setData:dot.TIFFRepresentation forType:NSPasteboardTypeTIFF];
    [view draggingEntered:(id)picture];
    offer(1, 2, 3);
    [view draggingUpdated:(id)picture];
    CHECK([view performDragOperation:(id)picture] && splack_drop_kind() == kDropPicture && splack_drop_next() == 3);
    uint8_t bytes[4096];
    CHECK(splack_drop_take(bytes, sizeof bytes) > 8 && memcmp(bytes, "\x89PNG", 4) == 0);
    (void)splack_drop_landed();

    NSMutableArray *many = [NSMutableArray array];
    for (int i = 0; i < 50; i++) [many addObject:[NSURL fileURLWithPath:[NSString stringWithFormat:@"/nowhere/%d", i]]];
    CHECK([[NSJSONSerialization JSONObjectWithData:paths_from(many) options:0 error:nil] count] == 11);
}

static void check_promises(SplackDropView *view) {
    Receiver *one = receiver(@[@"a.png", @"b.png"]), *two = receiver(@[]);
    CHECK(receive((id)@[one, two], 41));
    NSString *folder = one.folder.path;
    CHECK(is_private(folder) && [folder hasPrefix:own_folder()] && splack_drop_held(41) && !splack_drop_next());
    // Everything on screen changes while the other app is still writing.
    offer(50, 51, 52);
    [one write:@"a.png"];
    [two write:@"c.png"];
    settle(0.02);
    CHECK(!splack_drop_next() && splack_drop_held(41));
    [one write:@"b.png"];
    settle(0.02);
    CHECK(splack_drop_next() == 41 && splack_drop_kind() == kDropFiles);
    CHECK([[take_paths() valueForKey:@"lastPathComponent"] isEqual:(@[@"a.png", @"c.png", @"b.png"])] && !splack_drop_held(41));
    [one write:@"late.png"];
    settle(0.02);
    CHECK(!splack_drop_next() && exists(folder));  // the helper is still copying

    // One failure fails the drop once, for its own destination.
    one = receiver(@[@"a", @"b"]);
    CHECK(receive((id)@[one], 42));
    one.reader(nil, [NSError errorWithDomain:@"x" code:1 userInfo:nil]);
    [one write:@"b"];
    settle(0.05);
    CHECK(splack_drop_next() == 42 && splack_drop_kind() == kDropFailed && !splack_drop_size() && !splack_drop_take(NULL, 0) && !splack_drop_next());
    CHECK(!exists(one.folder.path));

    // An app that never answers gives its place back.
    g_promise_seconds = 0.03;
    one = receiver(@[@"a"]);
    CHECK(receive((id)@[one], 43));
    settle(0.1);
    CHECK(splack_drop_next() == 43 && splack_drop_kind() == kDropFailed);
    splack_drop_take(NULL, 0);
    g_promise_seconds = 600;

    // Promises count towards the four that may wait, so a delivery always has room.
    NSMutableArray<Receiver *> *open = [NSMutableArray array];
    for (uint64_t i = 0; i < 3; i++) { [open addObject:receiver(@[@"a"])]; CHECK(receive((id)@[open[i]], 60 + i)); }
    Drag *files = file_drag(300, 100);
    for (int i = 0; i < 2; i++) {
        [view draggingEntered:(id)files];
        offer(1, 2, 3);
        [view draggingUpdated:(id)files];
        CHECK([view performDragOperation:(id)files] == (i == 0));
    }
    // Deliveries come in the order they arrive, each under its own token. A short buffer copies nothing.
    [open[2] write:@"a"];
    settle(0.02);
    [open[0] write:@"a"];
    settle(0.02);
    uint8_t tiny[2];
    CHECK(splack_drop_next() == 1 && splack_drop_take(tiny, sizeof tiny) == 0);
    CHECK(splack_drop_next() == 62 && take_paths() && splack_drop_next() == 60 && take_paths() && !splack_drop_next() && splack_drop_held(61));

    // After quitting, a late answer is ignored.
    splack_drop_close();
    [open[1] write:@"a"];
    settle(0.02);
    CHECK(!splack_drop_next() && !splack_drop_held(61) && !exists(own_folder()) && !has_room());
}

static void check_sweep(NSString *base) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *root = promises_folder(), *outside = [base stringByAppendingPathComponent:@"outside"];
    [files createDirectoryAtPath:outside withIntermediateDirectories:YES attributes:nil error:nil];
    [NSData.data writeToFile:[outside stringByAppendingPathComponent:@"keep"] atomically:NO];
    // A link in place of the folder is neither followed nor used.
    [files removeItemAtPath:root error:nil];
    symlink(outside.fileSystemRepresentation, root.fileSystemRepresentation);
    [files createDirectoryAtPath:[outside stringByAppendingPathComponent:@"99999999-1-1"] withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @0700} error:nil];
    sweep_promises();
    CHECK(exists([outside stringByAppendingPathComponent:@"99999999-1-1"]) && !receive((id)@[receiver(@[])], 1) && !g_promises.count);
    unlink(root.fileSystemRepresentation);

    CHECK(make_private(root));
    NSString *mine = process_name(getpid());
    NSString *reused = [NSString stringWithFormat:@"%d-1-1", getpid()];  // our ID, in an earlier life
    NSArray *kept = @[mine, @"1-1-1", @"notes", @"99999999", @"99999999-1-1x", @"-5-1-1", @"0-1-1"];
    for (NSString *name in [kept arrayByAddingObjectsFromArray:@[reused, @"99999999-2-2"]])
        CHECK(make_private([root stringByAppendingPathComponent:name]));
    symlink(outside.fileSystemRepresentation, [root stringByAppendingPathComponent:@"99999999-3-3"].fileSystemRepresentation);
    symlink(outside.fileSystemRepresentation, [root stringByAppendingPathComponent:@"99999999-2-2/link"].fileSystemRepresentation);
    sweep_promises();
    // Process 1 belongs to somebody else and may not be readable. It is certainly running.
    NSMutableArray *left = [kept mutableCopy];
    if (process_name(1)) [left removeObject:@"1-1-1"];
    for (NSString *name in left) CHECK(exists([root stringByAppendingPathComponent:name]));
    CHECK(!exists([root stringByAppendingPathComponent:reused]) && !exists([root stringByAppendingPathComponent:@"99999999-2-2"]));
    CHECK(exists([root stringByAppendingPathComponent:@"99999999-3-3"]) && exists([outside stringByAppendingPathComponent:@"keep"]));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        NSString *base = [NSFileManager.defaultManager stringWithFileSystemRepresentation:argv[1] length:strlen(argv[1])];
        if (!base.isAbsolutePath) base = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:base];
        g_temp = base;
        g_boards = [NSMutableArray array];
        CHECK(splack_drop_attach(7, 10) == 0);  // no application, as in a headless preview
        [NSApplication sharedApplication];
        CHECK(splack_drop_attach(7, 10) == 0);  // no window
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 800, 600) styleMask:NSWindowStyleMaskTitled
                                                         backing:NSBackingStoreBuffered defer:YES];
        window.releasedWhenClosed = NO;
        NSView *root = window.contentView;
        NSView *back = [[NSView alloc] initWithFrame:root.bounds];
        UiMetalView *metal = [[UiMetalView alloc] initWithFrame:root.bounds];
        [root addSubview:back];
        [root addSubview:metal];
        CHECK(splack_drop_attach(0, 10) == 0);
        CHECK(splack_drop_attach(7, 10) == 1);
        // Blood counts views above its own, and the mouse must keep reaching it.
        CHECK(root.subviews.lastObject == metal && root.subviews.count == 3);
        SplackDropView *view = (SplackDropView *)root.subviews[1];
        CHECK([view isKindOfClass:SplackDropView.class]);
        CHECK([root hitTest:NSMakePoint(10, 10)] == metal);
        if ([root respondsToSelector:@selector(_hitTest:dragTypes:)]) {
            NSPoint point = NSMakePoint(10, 10);
            CHECK([root _hitTest:&point dragTypes:[NSSet setWithObject:NSPasteboardTypeFileURL]] == view);
        } else { printf("skipped: AppKit's drag routing cannot be asked directly\n"); }
        check_zones(view);
        check_promises(view);
        g_host = 7;
        check_sweep(base);
        for (NSPasteboard *board in g_boards) [board releaseGlobally];
    }
    printf(g_failures ? "%d failed\n" : "all tests passed\n", g_failures);
    return g_failures != 0;
}
