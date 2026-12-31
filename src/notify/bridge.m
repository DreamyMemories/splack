// macOS notifications for Splack. `bridge.blood` declares these functions.
//
// Every function runs on the main thread. Callbacks from UserNotifications can arrive on any
// thread, so they only add to a locked queue and wake the window; Blood reads it with
// `splack_notify_next`. Nothing here asks for permission except `splack_notify_request`.
//
// A notification carries no user info. Its identifier is a random value for this run of the app
// plus a number, and only the app's memory knows which conversation the number stands for.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <UserNotifications/UserNotifications.h>
#include <os/lock.h>
#include <stdatomic.h>

extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

// Shared with `bridge.blood`.
enum { EVENT_STATUS = 1, EVENT_OPEN = 2, EVENT_REPLY = 3, EVENT_STALE_REPLY = 4, EVENT_LONG_REPLY = 5, EVENT_FAILED = 6, EVENT_TEST = 7 };
enum { TEST_FAILED, TEST_ACCEPTED, TEST_DELIVERED, TEST_OPENED, TEST_REPLIED };
enum { ACCESS_ASK = 1, ACCESS_DENIED = 2, ACCESS_ALLOWED = 3, ACCESS_REFUSED = 4, ACCESS_SILENT = 16, ACCESS_HIDDEN = 32 };
enum { SOUND_OK = 0, SOUND_MISSING = -1, SOUND_LONG = -2, SOUND_UNREADABLE = -3, SOUND_WRITE = -4 };
enum { UI_TICK = 1, REPLY_BYTES = 32000, RECOVERY_BYTES = 262144 };

static NSString *const kCategory = @"splack.message";
static NSString *const kReply = @"splack.reply";
static NSString *const kTest = @"splack.test";
static const double kLongestSound = 30.0;

@interface SplackNotifyEvent : NSObject
@property(nonatomic) uint32_t kind;
@property(nonatomic) uint32_t value;
@property(nonatomic) uint64_t ident;
@property(nonatomic, copy) NSData *text;
@end
@implementation SplackNotifyEvent
@end

static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<SplackNotifyEvent *> *g_events;
static _Atomic uint64_t g_host;
static NSString *g_session;
static NSData *g_text;

#ifdef SPLACK_NOTIFY_TESTS
static id g_test_center;
static NSString *g_test_home;
static NSString *g_test_resources;
static NSString *g_test_played;
#endif

static UNUserNotificationCenter *notify_center(void) {
#ifdef SPLACK_NOTIFY_TESTS
    return (UNUserNotificationCenter *)g_test_center;
#else
    // Outside an app bundle, currentNotificationCenter raises an exception.
    NSBundle *bundle = NSBundle.mainBundle;
    if (bundle.bundleIdentifier.length == 0 || ![bundle.bundleURL.pathExtension isEqualToString:@"app"]) return nil;
    return UNUserNotificationCenter.currentNotificationCenter;
#endif
}

static NSString *notify_string(const uint8_t *bytes, uint64_t len) {
    if (bytes == NULL || len == 0) return @"";
    return [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding] ?: @"";
}

static void notify_push(uint32_t kind, uint64_t ident, uint32_t value, NSString *text) {
    SplackNotifyEvent *event = [SplackNotifyEvent new];
    event.kind = kind;
    event.ident = ident;
    event.value = value;
    event.text = [text dataUsingEncoding:NSUTF8StringEncoding];
    os_unfair_lock_lock(&g_lock);
    if (g_events == nil) g_events = [NSMutableArray array];
    // Only the last permission status matters. Each failure belongs to a separate notification.
    if (kind == EVENT_STATUS) {
        NSIndexSet *old = [g_events indexesOfObjectsPassingTest:^BOOL(SplackNotifyEvent *e, __unused NSUInteger i, __unused BOOL *stop) {
            return e.kind == kind;
        }];
        [g_events removeObjectsAtIndexes:old];
    }
    [g_events addObject:event];
    os_unfair_lock_unlock(&g_lock);
    uint64_t host = atomic_load(&g_host);
    if (host != 0) (void)blood_ui_post_event(host, UI_TICK, 0, 0, 0);
}

static NSString *notify_name(uint64_t ident) {
    return [NSString stringWithFormat:@"%@.%llu", g_session, ident];
}

/// The number in an identifier made by this run of the app, or 0.
static uint64_t notify_ident(NSString *name) {
    NSString *prefix = [g_session stringByAppendingString:@"."];
    if (prefix == nil || ![name hasPrefix:prefix]) return 0;
    // strtoull also accepts signs, whitespace and a numeric prefix of a longer string.
    // A callback may only address the exact identifier that was posted.
    NSString *number = [name substringFromIndex:prefix.length];
    uint64_t ident = strtoull(number.UTF8String ?: "", NULL, 10);
    return ident != 0 && [name isEqualToString:notify_name(ident)] ? ident : 0;
}

// ---- Clicks and replies ----

static void notify_show_window(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSWindow *window in NSApp.windows) {
            if (window.miniaturized) [window deminiaturize:nil];
        }
        [NSApp activate];
    });
}

static void notify_respond(NSString *name, NSString *action, NSString *text) {
    // A test has no account or conversation, even after a relaunch. Discard the text here.
    if ([name isEqualToString:kTest]) {
        if ([action isEqualToString:UNNotificationDefaultActionIdentifier]) {
            notify_show_window();
            notify_push(EVENT_TEST, 0, TEST_OPENED, nil);
        } else if ([action isEqualToString:kReply]) {
            notify_push(EVENT_TEST, 0, TEST_REPLIED, nil);
        }
        return;
    }
    uint64_t ident = notify_ident(name);
    if ([action isEqualToString:UNNotificationDefaultActionIdentifier]) {
        notify_show_window();
        if (ident != 0) notify_push(EVENT_OPEN, ident, 0, nil);
    } else if ([action isEqualToString:kReply]) {
        NSString *body = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (body.length == 0) return;
        if (ident == 0) notify_push(EVENT_STALE_REPLY, 0, 0, nil);
        else if ([body lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > RECOVERY_BYTES) notify_push(EVENT_LONG_REPLY, ident, 0, nil);
        else if ([body lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > REPLY_BYTES) notify_push(EVENT_LONG_REPLY, ident, 0, body);
        else notify_push(EVENT_REPLY, ident, 0, body);
    }
}

@interface SplackNotifyDelegate : NSObject <UNUserNotificationCenterDelegate>
@end
@implementation SplackNotifyDelegate
- (void)userNotificationCenter:(__unused UNUserNotificationCenter *)center
       willPresentNotification:(__unused UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))done {
    // Splack never posts one for the conversation on screen. macOS still applies Focus here.
    done(UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList | UNNotificationPresentationOptionSound);
}

- (void)userNotificationCenter:(__unused UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))done {
    NSString *text = [response respondsToSelector:@selector(userText)] ? ((UNTextInputNotificationResponse *)response).userText : nil;
    notify_respond(response.notification.request.identifier, response.actionIdentifier, text);
    done();
}
@end

static SplackNotifyDelegate *g_delegate;

/// Receive clicks and replies. Call before the window opens: macOS hands over the response that
/// launched the app as soon as the app finishes launching. This never asks for permission.
int32_t splack_notify_attach(void) {
    @autoreleasepool {
        UNUserNotificationCenter *center = notify_center();
        if (center == nil) return 0;
        if (g_delegate != nil) return 1;
        g_session = NSUUID.UUID.UUIDString;
        g_delegate = [SplackNotifyDelegate new];
        center.delegate = g_delegate;
        // Replying needs an unlocked Mac. The app stays in the background.
        UNTextInputNotificationAction *reply = [UNTextInputNotificationAction
            actionWithIdentifier:kReply title:@"Reply" options:UNNotificationActionOptionAuthenticationRequired
            textInputButtonTitle:@"Send" textInputPlaceholder:@"Message"];
        [center setNotificationCategories:[NSSet setWithObject:[UNNotificationCategory
            categoryWithIdentifier:kCategory actions:@[ reply ] intentIdentifiers:@[] options:UNNotificationCategoryOptionNone]]];
        // Notifications left by a run that ended abruptly no longer lead anywhere.
        [center removeAllDeliveredNotifications];
        return 1;
    }
}

void splack_notify_window(uint64_t host) { atomic_store(&g_host, host); }

int32_t splack_notify_active(void) { return NSApp.active && NSApp.keyWindow != nil; }

/// Take back everything that is showing or waiting.
void splack_notify_clear(void) {
    @autoreleasepool {
        if (g_delegate == nil) return;
        UNUserNotificationCenter *center = notify_center();
        [center removeAllPendingNotificationRequests];
        [center removeAllDeliveredNotifications];
    }
}

// ---- Permission ----

static uint32_t notify_access(UNNotificationSettings *settings) {
    uint32_t value = ACCESS_ASK;
    if (settings.authorizationStatus == UNAuthorizationStatusDenied) value = ACCESS_DENIED;
    else if (settings.authorizationStatus != UNAuthorizationStatusNotDetermined) value = ACCESS_ALLOWED;
    if (value == ACCESS_ALLOWED && settings.soundSetting == UNNotificationSettingDisabled) value |= ACCESS_SILENT;
    if (value == ACCESS_ALLOWED || value == (ACCESS_ALLOWED | ACCESS_SILENT)) {
        if (settings.alertStyle == UNAlertStyleNone) value |= ACCESS_HIDDEN;
    }
    return value;
}

/// Read the permission without asking for it.
void splack_notify_status(void) {
    @autoreleasepool {
        // Settings can read access before the user opts in, without attaching or asking.
        [notify_center() getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
            notify_push(EVENT_STATUS, 0, notify_access(settings), nil);
        }];
    }
}

/// The only call that can show the system's permission prompt.
void splack_notify_request(void) {
    @autoreleasepool {
        if (g_delegate == nil) return;
        UNUserNotificationCenter *center = notify_center();
        UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge;
        [center requestAuthorizationWithOptions:options completionHandler:^(__unused BOOL granted, NSError *error) {
            [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
                uint32_t value = notify_access(settings);
                // macOS can refuse without asking, such as for a copy it doesn't trust.
                if (error != nil && value == ACCESS_ASK) value = ACCESS_REFUSED;
                notify_push(EVENT_STATUS, 0, value, nil);
            }];
        }];
    }
}

int32_t splack_notify_settings(void) {
    @autoreleasepool {
        NSString *page = [@"x-apple.systempreferences:com.apple.Notifications-Settings.extension?id="
            stringByAppendingString:NSBundle.mainBundle.bundleIdentifier ?: @""];
        return [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:page]];
    }
}

// ---- Sounds ----
//
// A sound is "drop", "system:Glass" or "custom:Splack-1A2B3C4D.caf". macOS looks for notification
// sounds in the app's resources and ~/Library/Sounds, so others are copied there when used.

static NSString *notify_sounds(void) {
#ifdef SPLACK_NOTIFY_TESTS
    return [g_test_home stringByAppendingPathComponent:@"Library/Sounds"];
#else
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Sounds"];
#endif
}

static bool notify_letters(NSString *text, NSString *allowed) {
    NSCharacterSet *other = [NSCharacterSet characterSetWithCharactersInString:allowed].invertedSet;
    return text.length > 0 && text.length <= 32 && [text rangeOfCharacterFromSet:other].location == NSNotFound;
}

/// Whether Splack made this file name. Nothing else in ~/Library/Sounds is read or deleted.
static bool notify_own_file(NSString *name) {
    return name.length == 19 && [name hasPrefix:@"Splack-"] && [name hasSuffix:@".caf"] &&
        notify_letters([name substringWithRange:NSMakeRange(7, 8)], @"0123456789ABCDEF");
}

/// The file to play for a sound, or nil when it is gone.
static NSString *notify_sound_path(NSString *sound) {
    NSString *path = nil;
    if ([sound isEqualToString:@"drop"]) {
#ifdef SPLACK_NOTIFY_TESTS
        path = [g_test_resources stringByAppendingPathComponent:@"BloodDrop.wav"];
#else
        path = [NSBundle.mainBundle pathForResource:@"BloodDrop" ofType:@"wav"];
#endif
    } else if ([sound hasPrefix:@"system:"]) {
        NSString *name = [sound substringFromIndex:7];
        if (notify_letters(name, @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
            path = [NSString stringWithFormat:@"/System/Library/Sounds/%@.aiff", name];
    } else if ([sound hasPrefix:@"custom:"]) {
        NSString *name = [sound substringFromIndex:7];
        if (notify_own_file(name)) path = [notify_sounds() stringByAppendingPathComponent:name];
    }
    return path != nil && [NSFileManager.defaultManager fileExistsAtPath:path] ? path : nil;
}

static UNNotificationSound *notify_sound(NSString *sound) {
    if (sound.length == 0) return nil;
    NSString *path = notify_sound_path(sound);
    // A missing file still makes the Mac's own notification sound.
    if (path == nil) return UNNotificationSound.defaultSound;
    NSString *name = path.lastPathComponent;
    if ([sound hasPrefix:@"system:"]) {
        name = [@"Splack-" stringByAppendingString:name];
        NSString *copy = [notify_sounds() stringByAppendingPathComponent:name];
        NSFileManager *files = NSFileManager.defaultManager;
        if (![files fileExistsAtPath:copy]) {
            [files createDirectoryAtPath:notify_sounds() withIntermediateDirectories:YES attributes:nil error:nil];
            if (![files copyItemAtPath:path toPath:copy error:nil]) return UNNotificationSound.defaultSound;
        }
    }
    return [UNNotificationSound soundNamed:name];
}

/// Play a sound because the user asked to hear it.
int32_t splack_notify_preview(const uint8_t *sound, uint64_t len) {
    @autoreleasepool {
        NSString *path = notify_sound_path(notify_string(sound, len));
        if (path == nil) return SOUND_MISSING;
#ifdef SPLACK_NOTIFY_TESTS
        g_test_played = path;
        return SOUND_OK;
#else
        static NSSound *playing;
        [playing stop];
        playing = [[NSSound alloc] initWithContentsOfFile:path byReference:YES];
        return [playing play] ? SOUND_OK : SOUND_UNREADABLE;
#endif
    }
}

/// Copy the audio as 16-bit PCM, which every notification can play.
static int32_t notify_convert(NSURL *from, NSURL *to) {
    @autoreleasepool {
        AVAudioFile *input = [[AVAudioFile alloc] initForReading:from error:nil];
        AVAudioFormat *format = input.processingFormat;
        if (input == nil || input.length <= 0 || format.sampleRate <= 0 || format.channelCount > 2) return SOUND_UNREADABLE;
        if ((double)input.length / format.sampleRate >= kLongestSound) return SOUND_LONG;
        NSDictionary *settings = @{
            AVFormatIDKey : @(kAudioFormatLinearPCM), AVSampleRateKey : @(format.sampleRate),
            AVNumberOfChannelsKey : @(format.channelCount), AVLinearPCMBitDepthKey : @16,
            AVLinearPCMIsFloatKey : @NO, AVLinearPCMIsBigEndianKey : @NO
        };
        AVAudioFile *output = [[AVAudioFile alloc] initForWriting:to settings:settings commonFormat:format.commonFormat
                                                      interleaved:format.interleaved error:nil];
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:32768];
        if (output == nil || buffer == nil) return SOUND_WRITE;
        while (input.framePosition < input.length) {
            if (![input readIntoBuffer:buffer error:nil]) return SOUND_UNREADABLE;
            if (buffer.frameLength == 0) break;
            if (![output writeFromBuffer:buffer error:nil]) return SOUND_WRITE;
        }
        return output.length > 0 ? SOUND_OK : SOUND_UNREADABLE;
    }
}

/// Copy a chosen sound into ~/Library/Sounds. Returns the length of its new file name, which goes
/// into `out`, or why it can't be used. The original stays where it is.
int64_t splack_notify_import(const uint8_t *path, uint64_t len, uint8_t *out, uint64_t cap) {
    @autoreleasepool {
        NSString *source = notify_string(path, len);
        if (source.length == 0) return SOUND_UNREADABLE;
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *folder = notify_sounds();
        if (![files createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil]) return SOUND_WRITE;
        NSString *name = [NSString stringWithFormat:@"Splack-%08X.caf", arc4random()];
        NSData *bytes = [name dataUsingEncoding:NSUTF8StringEncoding];
        NSString *target = [folder stringByAppendingPathComponent:name];
        if (bytes.length > cap || [files fileExistsAtPath:target]) return SOUND_WRITE;
        int32_t result = notify_convert([NSURL fileURLWithPath:source], [NSURL fileURLWithPath:target]);
        if (result != SOUND_OK) {
            [files removeItemAtPath:target error:nil];
            return result;
        }
        memcpy(out, bytes.bytes, bytes.length);
        return (int64_t)bytes.length;
    }
}

/// Delete a copy that `splack_notify_import` made.
void splack_notify_forget(const uint8_t *file, uint64_t len) {
    @autoreleasepool {
        NSString *name = notify_string(file, len);
        if (notify_own_file(name)) [NSFileManager.defaultManager removeItemAtPath:[notify_sounds() stringByAppendingPathComponent:name] error:nil];
    }
}

// ---- Delivery ----

static void notify_check_test(UNUserNotificationCenter *center) {
    [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *all) {
        for (UNNotification *item in all) {
            if ([item.request.identifier isEqualToString:kTest]) {
                notify_push(EVENT_TEST, 0, TEST_DELIVERED, nil);
                return;
            }
        }
        notify_push(EVENT_TEST, 0, TEST_ACCEPTED, nil);
    }];
}

/// `group` stacks one conversation's notifications together. An empty `sound` is silent.
int32_t splack_notify_post(uint64_t ident, uint64_t group, const uint8_t *title, uint64_t title_len,
                           const uint8_t *subtitle, uint64_t subtitle_len, const uint8_t *body, uint64_t body_len,
                           const uint8_t *sound, uint64_t sound_len, uint32_t reply) {
    @autoreleasepool {
        if (g_delegate == nil) return 0;
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = notify_string(title, title_len);
        content.subtitle = notify_string(subtitle, subtitle_len);
        content.body = notify_string(body, body_len);
        content.sound = notify_sound(notify_string(sound, sound_len));
        content.threadIdentifier = notify_name(group);
        // The default level, so Focus and scheduled summaries hold it back like any other app's.
        content.interruptionLevel = UNNotificationInterruptionLevelActive;
        if (reply != 0) content.categoryIdentifier = kCategory;
        // A delivery report has no chat to open. A click just brings the app forward.
        NSString *name = ident == 0 ? kTest : (reply ? notify_name(ident) : NSUUID.UUID.UUIDString);
        UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:name content:content trigger:nil];
        UNUserNotificationCenter *center = notify_center();
        [center addNotificationRequest:request withCompletionHandler:^(NSError *error) {
            if (ident != 0) {
                if (error != nil) notify_push(EVENT_FAILED, ident, 0, nil);
            } else if (error != nil) {
                notify_push(EVENT_TEST, 0, TEST_FAILED, nil);
            } else {
                // Acceptance alone does not mean the test is already in Notification Center.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                    notify_check_test(notify_center());
                });
            }
        }];
        return 1;
    }
}

void splack_notify_remove(uint64_t ident) {
    @autoreleasepool {
        if (g_delegate == nil) return;
        NSArray *names = @[ notify_name(ident) ];
        UNUserNotificationCenter *center = notify_center();
        [center removePendingNotificationRequestsWithIdentifiers:names];
        [center removeDeliveredNotificationsWithIdentifiers:names];
    }
}

// ---- Events ----

/// Take the oldest event. Returns the length of its text, for `splack_notify_text`, or -1.
int64_t splack_notify_next(uint32_t *kind, uint64_t *ident, uint32_t *value) {
    os_unfair_lock_lock(&g_lock);
    SplackNotifyEvent *event = g_events.firstObject;
    if (event != nil) [g_events removeObjectAtIndex:0];
    os_unfair_lock_unlock(&g_lock);
    if (event == nil) return -1;
    *kind = event.kind;
    *ident = event.ident;
    *value = event.value;
    g_text = event.text;
    return (int64_t)g_text.length;
}

/// Copy the last event's text once, then let go of it.
uint64_t splack_notify_text(uint8_t *out, uint64_t cap) {
    NSData *text = g_text;
    g_text = nil;
    if (text == nil || text.length > cap) return 0;
    memcpy(out, text.bytes, text.length);
    return text.length;
}
