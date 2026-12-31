// Offline checks for the notification bridge. The fake center records calls, and previews only
// record the file they would play. Files go to the folder given as the first argument.
#include "../../src/notify/bridge.m"

static int g_wakes;
uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)mods, (void)a, (void)b;
    g_wakes += host == 7 && kind == UI_TICK;
    return 1;
}

#define CHECK(ok) do { if (!(ok)) { fprintf(stderr, "notify_tests.m:%d: %s\n", __LINE__, #ok); exit(1); } } while (0)

@interface FakeSettings : NSObject
@property UNAuthorizationStatus authorizationStatus;
@property UNNotificationSetting soundSetting;
@property UNAlertStyle alertStyle;
@end
@implementation FakeSettings
@end

@interface FakeCenter : NSObject
@property(weak) id<UNUserNotificationCenterDelegate> delegate;
@property FakeSettings *settings;
@property NSSet<UNNotificationCategory *> *categories;
@property NSMutableArray<UNNotificationRequest *> *added;
@property NSMutableArray<NSString *> *removed;
@property NSArray *delivered;
@property NSError *error;
@property int asked, cleared;
@end
@implementation FakeCenter
- (void)setNotificationCategories:(NSSet<UNNotificationCategory *> *)categories { self.categories = categories; }
- (void)removeAllDeliveredNotifications { self.cleared++; }
- (void)removeAllPendingNotificationRequests {}
- (void)removePendingNotificationRequestsWithIdentifiers:(__unused NSArray *)names {}
- (void)removeDeliveredNotificationsWithIdentifiers:(NSArray *)names { [self.removed addObjectsFromArray:names]; }
- (void)getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings *))done { done((UNNotificationSettings *)self.settings); }
- (void)getDeliveredNotificationsWithCompletionHandler:(void (^)(NSArray<UNNotification *> *))done { done(self.delivered); }
- (void)requestAuthorizationWithOptions:(__unused UNAuthorizationOptions)options completionHandler:(void (^)(BOOL, NSError *))done {
    self.asked++;
    done(self.error == nil, self.error);
}
- (void)addNotificationRequest:(UNNotificationRequest *)request withCompletionHandler:(void (^)(NSError *))done {
    [self.added addObject:request];
    done(self.error);
}
@end

/// Stands in for UNNotificationResponse, which can't be created. It is its own notification.
@interface FakeResponse : NSObject
@property UNNotificationRequest *request;
@property NSString *actionIdentifier;
@end
@implementation FakeResponse
- (id)notification { return self; }
@end
@interface FakeReply : FakeResponse
@property NSString *userText;
@end
@implementation FakeReply
@end

static uint32_t kind, value;
static uint64_t ident;
static NSString *next_event(void) {
    kind = value = 0;
    ident = 0;
    int64_t n = splack_notify_next(&kind, &ident, &value);
    if (n < 0) return nil;
    NSMutableData *text = [NSMutableData dataWithLength:(NSUInteger)n];
    CHECK(splack_notify_text(text.mutableBytes, text.length) == (uint64_t)n);
    CHECK(splack_notify_text(text.mutableBytes, text.length) == 0);
    return [[NSString alloc] initWithData:text encoding:NSUTF8StringEncoding];
}

#define TEXT(s) (const uint8_t *)(s), strlen(s)

static void respond(FakeCenter *center, NSString *name, NSString *action, NSString *text) {
    FakeResponse *response = text == nil ? [FakeResponse new] : [FakeReply new];
    if (text != nil) ((FakeReply *)response).userText = text;
    response.request = [UNNotificationRequest requestWithIdentifier:name content:[UNNotificationContent new] trigger:nil];
    response.actionIdentifier = action;
    __block int done = 0;
    [center.delegate userNotificationCenter:(UNUserNotificationCenter *)center
             didReceiveNotificationResponse:(UNNotificationResponse *)response withCompletionHandler:^{ done++; }];
    CHECK(done == 1);
}

static NSString *write_audio(NSString *path, double seconds, unsigned channels) {
    @autoreleasepool {
        AVAudioFormat *format = channels <= 2 ? [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000 channels:channels]
            : [[AVAudioFormat alloc] initStandardFormatWithSampleRate:8000 channelLayout:[AVAudioChannelLayout layoutWithLayoutTag:kAudioChannelLayoutTag_Quadraphonic]];
        // A tagged layout has no trailing channel descriptions.
        const AudioChannelLayout *layout = format.channelLayout.layout;
        size_t bytes = layout == NULL ? 0 : offsetof(AudioChannelLayout, mChannelDescriptions)
            + layout->mNumberChannelDescriptions * sizeof(AudioChannelDescription);
        AVAudioFile *file = [[AVAudioFile alloc] initForWriting:[NSURL fileURLWithPath:path]
            settings:@{ AVFormatIDKey : @(kAudioFormatLinearPCM), AVSampleRateKey : @8000, AVNumberOfChannelsKey : @(channels),
                AVLinearPCMBitDepthKey : @16, AVLinearPCMIsFloatKey : @NO,
                AVChannelLayoutKey : [NSData dataWithBytes:layout length:bytes] }
            error:nil];
        AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:(AVAudioFrameCount)(8000 * seconds)];
        buffer.frameLength = buffer.frameCapacity;
        for (AVAudioFrameCount i = 0; i < buffer.frameLength; i++) buffer.floatChannelData[0][i] = (float)(0.25 * sin(i * 0.3));
        CHECK(file != nil && [file writeFromBuffer:buffer error:nil]);
    }
    return path;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(argc == 2);
        NSFileManager *files = NSFileManager.defaultManager;
        NSString *root = [@(argv[1]) stringByAppendingPathComponent:@"notify-home"];
        CHECK([files createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil]);
        g_test_home = root;
        g_test_resources = root;

        // Without an app bundle nothing works and nothing crashes.
        CHECK(splack_notify_attach() == 0);
        splack_notify_status();
        splack_notify_request();
        CHECK(splack_notify_post(1, 1, TEXT("a"), TEXT(""), TEXT("b"), TEXT(""), 0) == 0 && next_event() == nil);

        FakeCenter *center = [FakeCenter new];
        center.settings = [FakeSettings new];
        center.settings.soundSetting = UNNotificationSettingEnabled;
        center.settings.alertStyle = UNAlertStyleBanner;
        center.added = [NSMutableArray array];
        center.removed = [NSMutableArray array];
        g_test_center = center;

        // Reading the setting while disabled does not opt in or disturb delivered banners.
        splack_notify_status();
        CHECK(next_event() != nil && kind == EVENT_STATUS && value == ACCESS_ASK);
        CHECK(center.delegate == nil && center.asked == 0 && center.cleared == 0);

        // Attaching clears leftovers and offers replies, without asking for permission.
        CHECK(splack_notify_attach() == 1 && splack_notify_attach() == 1);
        CHECK(center.delegate != nil && center.cleared == 1 && center.asked == 0);
        UNNotificationCategory *category = center.categories.anyObject;
        CHECK(category.actions.count == 1 && [category.actions[0] isKindOfClass:UNTextInputNotificationAction.class]);
        CHECK(category.actions[0].options == UNNotificationActionOptionAuthenticationRequired);
        splack_notify_window(7);
        splack_notify_status();
        splack_notify_status();
        CHECK(next_event() != nil && kind == EVENT_STATUS && value == ACCESS_ASK && next_event() == nil);
        CHECK(center.asked == 0 && g_wakes == 2);

        // Only an explicit request asks. A refusal without a prompt is told apart.
        center.error = [NSError errorWithDomain:UNErrorDomain code:UNErrorCodeNotificationsNotAllowed userInfo:nil];
        splack_notify_request();
        CHECK(next_event() != nil && value == ACCESS_REFUSED && center.asked == 1);
        center.error = nil;
        center.settings.authorizationStatus = UNAuthorizationStatusAuthorized;
        splack_notify_request();
        CHECK(next_event() != nil && value == ACCESS_ALLOWED);
        center.settings.soundSetting = UNNotificationSettingDisabled;
        center.settings.alertStyle = UNAlertStyleNone;
        splack_notify_status();
        CHECK(next_event() != nil && value == (ACCESS_ALLOWED | ACCESS_SILENT | ACCESS_HIDDEN));
        center.settings.authorizationStatus = UNAuthorizationStatusDenied;
        splack_notify_status();
        CHECK(next_event() != nil && value == ACCESS_DENIED);

        // A notification holds only what it shows. The conversation stays in the app's memory.
        CHECK(splack_notify_post(5, 3, TEXT("Maya Chen"), TEXT("#builds"), TEXT("100% “ready” 🎉"), TEXT(""), 1) == 1);
        UNNotificationRequest *request = center.added.lastObject;
        CHECK([request.content.title isEqualToString:@"Maya Chen"] && [request.content.subtitle isEqualToString:@"#builds"]);
        CHECK([request.content.body isEqualToString:@"100% “ready” 🎉"] && request.trigger == nil && request.content.sound == nil);
        CHECK(request.content.userInfo.count == 0 && [request.content.categoryIdentifier isEqualToString:kCategory]);
        CHECK(request.content.interruptionLevel == UNNotificationInterruptionLevelActive);
        CHECK([request.content.threadIdentifier isEqualToString:notify_name(3)]);
        NSString *name = request.identifier;
        splack_notify_post(6, 6, TEXT("Reply not sent"), TEXT(""), TEXT("x"), TEXT("drop"), 0);
        request = center.added.lastObject;
        CHECK(request.content.categoryIdentifier.length == 0);
        CHECK([request.content.sound isEqual:UNNotificationSound.defaultSound]);
        // Clicking a delivery report brings the app forward without opening a chat or replacing
        // the message that says where to find the unsent reply.
        respond(center, request.identifier, UNNotificationDefaultActionIdentifier, nil);
        CHECK(next_event() == nil);

        // Clicks, replies and dismissals.
        respond(center, name, UNNotificationDefaultActionIdentifier, nil);
        CHECK([next_event() isEqualToString:@""] && kind == EVENT_OPEN && ident == 5);
        respond(center, name, kReply, @"  see you at 11 👋\n");
        CHECK([next_event() isEqualToString:@"see you at 11 👋"] && kind == EVENT_REPLY && ident == 5);
        respond(center, name, kReply, @" \n");
        respond(center, name, UNNotificationDismissActionIdentifier, nil);
        CHECK(next_event() == nil);
        // Too long to send, but still the user's to copy.
        NSString *essay = [@"" stringByPaddingToLength:REPLY_BYTES + 1 withString:@"a" startingAtIndex:0];
        respond(center, name, kReply, essay);
        CHECK([next_event() isEqualToString:essay] && kind == EVENT_LONG_REPLY && ident == 5);
        respond(center, name, kReply, [@"" stringByPaddingToLength:RECOVERY_BYTES + 1 withString:@"a" startingAtIndex:0]);
        CHECK([next_event() isEqualToString:@""] && kind == EVENT_LONG_REPLY && ident == 5);
        // One from an earlier run can't name a conversation of this one.
        respond(center, @"00000000-0000-0000-0000-000000000000.5", kReply, @"hello");
        CHECK([next_event() isEqualToString:@""] && kind == EVENT_STALE_REPLY && ident == 0);
        respond(center, @"00000000-0000-0000-0000-000000000000.5", UNNotificationDefaultActionIdentifier, nil);
        CHECK(next_event() == nil);
        // A malformed or partial identifier must never resolve to this run's notification 5.
        for (NSString *suffix in @[ @"5.extra", @"05", @" 5", @"+5", @"-1", @"18446744073709551616" ]) {
            NSString *invalid = [NSString stringWithFormat:@"%@.%@", g_session, suffix];
            respond(center, invalid, kReply, @"unmatched");
            CHECK([next_event() isEqualToString:@""] && kind == EVENT_STALE_REPLY && ident == 0);
            respond(center, invalid, UNNotificationDefaultActionIdentifier, nil);
            CHECK(next_event() == nil);
        }
        // Status changes never push out what the user did.
        for (int i = 0; i < 300; i++) { respond(center, name, UNNotificationDefaultActionIdentifier, nil); splack_notify_status(); }
        int clicks = 0;
        while (next_event() != nil) clicks += kind == EVENT_OPEN;
        CHECK(clicks == 300);

        splack_notify_remove(5);
        CHECK([center.removed isEqualToArray:@[ name ]]);
        center.error = [NSError errorWithDomain:UNErrorDomain code:UNErrorCodeNotificationsNotAllowed userInfo:nil];
        splack_notify_post(8, 8, TEXT("a"), TEXT(""), TEXT("b"), TEXT(""), 0);
        splack_notify_post(9, 9, TEXT("c"), TEXT(""), TEXT("d"), TEXT(""), 1);
        CHECK(next_event() != nil && kind == EVENT_FAILED && ident == 8);
        CHECK(next_event() != nil && kind == EVENT_FAILED && ident == 9);

        // The local test can exercise Reply, but can never forward text or refer to an account.
        CHECK(splack_notify_post(0, 0, TEXT("Test notification"), TEXT(""), TEXT("Test"), TEXT(""), 1) == 1);
        CHECK(next_event() != nil && kind == EVENT_TEST && value == TEST_FAILED);
        request = center.added.lastObject;
        CHECK([request.identifier isEqualToString:kTest] && [request.content.categoryIdentifier isEqualToString:kCategory]);
        CHECK(request.content.userInfo.count == 0);
        center.error = nil;
        FakeResponse *item = [FakeResponse new];
        item.request = center.added.firstObject;
        center.delivered = @[item];
        notify_check_test(notify_center());
        CHECK(next_event() != nil && kind == EVENT_TEST && value == TEST_ACCEPTED);
        item.request = request;
        notify_check_test(notify_center());
        CHECK(next_event() != nil && kind == EVENT_TEST && value == TEST_DELIVERED);
        respond(center, kTest, kReply, @"test reply, must be discarded");
        CHECK([next_event() isEqualToString:@""] && kind == EVENT_TEST && value == TEST_REPLIED);
        respond(center, kTest, UNNotificationDefaultActionIdentifier, nil);
        CHECK([next_event() isEqualToString:@""] && kind == EVENT_TEST && value == TEST_OPENED && next_event() == nil);

        // Sounds: the bundled one, a Mac sound copied where macOS looks, and nothing outside those.
        CHECK(splack_notify_preview(TEXT("drop")) == SOUND_MISSING);
        write_audio([root stringByAppendingPathComponent:@"BloodDrop.wav"], 0.2, 1);
        CHECK(splack_notify_preview(TEXT("drop")) == SOUND_OK && [g_test_played hasSuffix:@"BloodDrop.wav"]);
        CHECK([notify_sound(@"drop") isEqual:[UNNotificationSound soundNamed:@"BloodDrop.wav"]]);
        CHECK(splack_notify_preview(TEXT("system:Glass")) == SOUND_OK && [g_test_played isEqualToString:@"/System/Library/Sounds/Glass.aiff"]);
        CHECK(![files fileExistsAtPath:notify_sounds()]);
        CHECK([notify_sound(@"system:Glass") isEqual:[UNNotificationSound soundNamed:@"Splack-Glass.aiff"]]);
        CHECK([files fileExistsAtPath:[notify_sounds() stringByAppendingPathComponent:@"Splack-Glass.aiff"]]);
        for (NSString *bad in @[ @"system:../../../etc/hosts", @"custom:../x.caf", @"custom:Other.caf", @"custom:Splack-0000000g.caf", @"/etc/hosts", @"system:" ])
            CHECK(notify_sound_path(bad) == nil && splack_notify_preview(TEXT(bad.UTF8String)) == SOUND_MISSING);

        // Imports become short PCM copies. The original stays, and failures leave nothing behind.
        uint8_t out[64];
        NSString *stereo = write_audio([root stringByAppendingPathComponent:@"My ding.wav"], 1.5, 2);
        int64_t n = splack_notify_import(TEXT(stereo.fileSystemRepresentation), out, sizeof out);
        CHECK(n == 19);
        NSString *copy = [[NSString alloc] initWithBytes:out length:19 encoding:NSUTF8StringEncoding];
        CHECK(notify_own_file(copy) && [files fileExistsAtPath:stereo]);
        AVAudioFile *made = [[AVAudioFile alloc] initForReading:[NSURL fileURLWithPath:[notify_sounds() stringByAppendingPathComponent:copy]] error:nil];
        CHECK(made.length == 12000 && made.fileFormat.channelCount == 2);
        CHECK([made.fileFormat.settings[AVLinearPCMBitDepthKey] intValue] == 16 && [made.fileFormat.settings[AVFormatIDKey] unsignedIntValue] == kAudioFormatLinearPCM);
        NSString *custom = [@"custom:" stringByAppendingString:copy];
        CHECK(splack_notify_preview(TEXT(custom.UTF8String)) == SOUND_OK && [notify_sound(custom) isEqual:[UNNotificationSound soundNamed:copy]]);
        NSUInteger before = [files contentsOfDirectoryAtPath:notify_sounds() error:nil].count;
        NSString *slow = write_audio([root stringByAppendingPathComponent:@"long.wav"], 31, 1);
        CHECK(splack_notify_import(TEXT(slow.fileSystemRepresentation), out, sizeof out) == SOUND_LONG);
        NSString *quad = write_audio([root stringByAppendingPathComponent:@"quad.caf"], 0.5, 4);
        CHECK(splack_notify_import(TEXT(quad.fileSystemRepresentation), out, sizeof out) == SOUND_UNREADABLE);
        NSString *junk = [root stringByAppendingPathComponent:@"junk.mp3"];
        [@"not audio" writeToFile:junk atomically:YES encoding:NSUTF8StringEncoding error:nil];
        CHECK(splack_notify_import(TEXT(junk.fileSystemRepresentation), out, sizeof out) == SOUND_UNREADABLE);
        CHECK([files contentsOfDirectoryAtPath:notify_sounds() error:nil].count == before);
        splack_notify_forget(TEXT("Splack-Glass.aiff"));
        splack_notify_forget(TEXT("../../My ding.wav"));
        CHECK([files contentsOfDirectoryAtPath:notify_sounds() error:nil].count == before && [files fileExistsAtPath:stereo]);
        splack_notify_forget(out, 0);
        splack_notify_forget(TEXT(copy.UTF8String));
        CHECK([files contentsOfDirectoryAtPath:notify_sounds() error:nil].count == before - 1);

        // No text of a reply or notification is written anywhere.
        NSData *secret = [@"see you" dataUsingEncoding:NSUTF8StringEncoding];
        for (NSString *file in [files enumeratorAtPath:root]) {
            NSData *data = [files contentsAtPath:[root stringByAppendingPathComponent:file]];
            CHECK(data == nil || [data rangeOfData:secret options:0 range:NSMakeRange(0, data.length)].location == NSNotFound);
        }
        splack_notify_clear();
        CHECK(center.cleared == 2);
        puts("notification bridge fixtures passed");
    }
    return 0;
}
