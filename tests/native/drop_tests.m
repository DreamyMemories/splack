// Offline checks of src/native/drop_mac.m with a window that is never shown and private pasteboards.
// The clipboard is not read or changed. Run with sh scripts/test-drop.sh.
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

static Drag *drag(CGFloat x) {
    Drag *info = [Drag new];
    info.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
    info.draggingLocation = NSMakePoint(x, 40);
    info.draggingSourceOperationMask = NSDragOperationCopy;
    [info.draggingPasteboard clearContents];
    return info;
}

@interface NSView (DragRouting)
- (NSView *)_hitTest:(NSPoint *)point dragTypes:(NSSet *)types;
@end

int main(void) {
    @autoreleasepool {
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

        Drag *text = drag(5);
        [text.draggingPasteboard setString:@"words" forType:NSPasteboardTypeString];
        CHECK([view draggingEntered:(id)text] == NSDragOperationNone && splack_drop_hover() == 0);
        Drag *link = drag(5);
        [link.draggingPasteboard writeObjects:@[[NSURL URLWithString:@"https://example.org/a"]]];
        CHECK([view draggingEntered:(id)link] == NSDragOperationNone);

        Drag *two = drag(120.5);
        [two.draggingPasteboard writeObjects:@[[NSURL fileURLWithPath:@"/tmp/a \"b\".txt"], [NSURL fileURLWithPath:@"/tmp/ü.png"]]];
        g_wakes = 0;
        CHECK([view draggingEntered:(id)two] == NSDragOperationCopy && splack_drop_hover() == 121 && g_wakes == 1);
        CHECK([view draggingUpdated:(id)two] == NSDragOperationCopy && g_wakes == 1);  // no change, no wake
        [view draggingExited:(id)two];
        CHECK(splack_drop_hover() == 0 && splack_drop_size() == 0);
        CHECK([view prepareForDragOperation:(id)two] && [view performDragOperation:(id)two]);
        CHECK(splack_drop_size() > 0 && splack_drop_kind() == 0 && splack_drop_x() == 120);
        uint8_t bytes[4096];
        uint64_t n = splack_drop_take(bytes, sizeof bytes);
        NSArray *paths = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:bytes length:n] options:0 error:nil];
        CHECK(paths.count == 2 && [paths[0] isEqual:@"/tmp/a \"b\".txt"] && [[paths[1] lastPathComponent] hasSuffix:@".png"]);
        CHECK(splack_drop_size() == 0 && splack_drop_take(bytes, sizeof bytes) == 0);
        two.draggingSourceOperationMask = NSDragOperationMove;
        CHECK([view draggingEntered:(id)two] == NSDragOperationNone);

        NSBitmapImageRep *dot = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:3 pixelsHigh:2 bitsPerSample:8
            samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
        Drag *picture = drag(700);
        [picture.draggingPasteboard setData:dot.TIFFRepresentation forType:NSPasteboardTypeTIFF];
        CHECK([view performDragOperation:(id)picture] && splack_drop_kind() == 1 && splack_drop_x() == 700);
        n = splack_drop_take(bytes, sizeof bytes);
        CHECK(n > 8 && memcmp(bytes, "\x89PNG", 4) == 0);

        // A full queue refuses more, and a short buffer drops the entry instead of overrunning.
        for (int i = 0; i < 6; i++) enqueue_files(@[[NSURL fileURLWithPath:@"/tmp/a"]], (uint64_t)i);
        CHECK(g_drops.count == 4 && splack_drop_take(bytes, 2) == 0 && g_drops.count == 3 && splack_drop_x() == 1);

        NSString *stale = [NSTemporaryDirectory() stringByAppendingPathComponent:@"splack.drops-999999"];
        [NSFileManager.defaultManager createDirectoryAtPath:stale withIntermediateDirectories:YES attributes:nil error:nil];
        [NSFileManager.defaultManager createDirectoryAtPath:promise_root() withIntermediateDirectories:YES attributes:nil error:nil];
        sweep_promises();
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:stale]);
        splack_drop_close();
        CHECK(splack_drop_size() == 0 && ![NSFileManager.defaultManager fileExistsAtPath:promise_root()]);
        for (Drag *each in @[text, link, two, picture]) [each.draggingPasteboard releaseGlobally];
    }
    printf(g_failures ? "%d failed\n" : "all tests passed\n", g_failures);
    return g_failures != 0;
}
