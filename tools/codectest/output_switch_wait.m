#import "BBLog.h"
#import "OutputSwitchWait.h"
#import "StreamController.h"
#import "VirtualDeviceKeepAlive.h"
#import "VirtualDeviceProtocol.h"
#import <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#import <objc/runtime.h>

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "line %d: %s\n", __LINE__, #condition); exit(1); } } while (0)

enum { kPlugIn = 77, kVirtual = 88, kSpeakers = 10, kDisplay = 11 };

static BOOL supported = YES, denied, published = YES, speakersAlive = YES;
static int processDelayMs = kBBDefaultOutputLatencyMs;
static AudioObjectID defaultOutput = kSpeakers;
static NSMutableArray<AudioObjectPropertyListenerBlock> *listeners;
static unsigned registrations, switches;
static uint64_t switchedAt;
static NSMutableArray<NSString *> *waitLines, *dropLines;

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                     UInt32 size, const void *qualifier, UInt32 *bytes, void *data) {
    switch (address->mSelector) {
        case kAudioHardwarePropertyTranslateBundleIDToPlugIn:
            *(AudioObjectID *)data = kPlugIn;
            return noErr;
        case kAudioHardwarePropertyTranslateUIDToDevice:
            CHECK(CFEqual(*(CFStringRef *)qualifier, CFSTR(kBBDeviceUID)));
            *(AudioObjectID *)data = published ? kVirtual : kAudioObjectUnknown;
            return noErr;
        case kAudioHardwarePropertyDefaultOutputDevice:
            *(AudioObjectID *)data = defaultOutput;
            return noErr;
        case kAudioDevicePropertyDeviceIsAlive:
            CHECK(object == kSpeakers);
            if (!speakersAlive) return kAudioHardwareBadObjectError;
            *(UInt32 *)data = 1;
            return noErr;
        case kAudioDevicePropertyNominalSampleRate:
            CHECK(object == kVirtual);
            *(Float64 *)data = 48000;
            return noErr;
        case kAudioDevicePropertyLatency:
            CHECK(object == kVirtual && address->mScope == kAudioObjectPropertyScopeOutput);
            *(UInt32 *)data = (UInt32)(processDelayMs * 48);
            return noErr;
    }
    CHECK(!"unexpected property");
    return kAudioHardwareUnknownPropertyError;
}

Boolean AudioObjectHasProperty(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    CHECK(object == kPlugIn && address->mSelector == kBBPropertyOutputLatencyMs);
    return supported;
}

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                     UInt32 size, const void *qualifier, UInt32 bytes, const void *data) {
    CHECK(object == kPlugIn && address->mSelector == kBBPropertyOutputLatencyMs);
    return denied ? kAudioHardwareUnspecifiedError : noErr;
}

OSStatus AudioObjectAddPropertyListenerBlock(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                              dispatch_queue_t queue, AudioObjectPropertyListenerBlock listener) {
    CHECK(object == kVirtual && address->mSelector == kAudioDevicePropertyLatency);
    CHECK(address->mScope == kAudioObjectPropertyScopeOutput && queue == dispatch_get_main_queue());
    [listeners addObject:listener];
    registrations++;
    CHECK(listeners.count == 1);
    return noErr;
}

OSStatus AudioObjectRemovePropertyListenerBlock(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                                 dispatch_queue_t queue, AudioObjectPropertyListenerBlock listener) {
    CHECK(object == kVirtual && [listeners containsObject:listener]);
    [listeners removeObject:listener];
    return noErr;
}

static void Run(double seconds) {
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(seconds);
    while (mach_absolute_time() < end) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
}

static BOOL RunUntilSwitched(void) {
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(10);
    while (!switches && mach_absolute_time() < end) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    return switches == 1;
}

static uint64_t Notice(int milliseconds) {
    uint64_t now = mach_absolute_time();
    processDelayMs = milliseconds;
    for (AudioObjectPropertyListenerBlock listener in [listeners copy]) {
        AudioObjectPropertyAddress address = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
        listener(1, &address);
    }
    return now;
}

static void Request(int milliseconds) {
    [VirtualDeviceKeepAlive requestOutputLatencyMs:milliseconds];
}

static uint64_t Begin(OutputSwitchWait *wait, BOOL (^wanted)(void)) {
    switches = registrations = 0;
    [waitLines removeAllObjects];
    [dropLines removeAllObjects];
    uint64_t now = mach_absolute_time();
    [wait beginWhileWanted:wanted perform:^{
        switches++;
        switchedAt = mach_absolute_time();
    }];
    return now;
}

static BOOL (^const Always)(void) = ^BOOL { return YES; };

static void CheckFinishedOnce(void) {
    CHECK(listeners.count == 0 && registrations == 1);
    Notice(processDelayMs);
    Run(0.15);
    CHECK(switches == 1);
}

static void CheckImmediate(OutputSwitchWait *wait) {
    Begin(wait, Always);
    CHECK(switches == 1 && registrations == 0 && waitLines.count == 0);
}

static void CheckNever(void) {
    CHECK(listeners.count == 0);
    Run(1.2);
    CHECK(switches == 0 && listeners.count == 0);
}

static void WaitForNotice(OutputSwitchWait *wait, int from, int request, int to) {
    processDelayMs = from;
    Request(request);
    Begin(wait, Always);
    Run(0.15);
    CHECK(switches == 0);
    uint64_t noticed = Notice(to);
    CHECK(switches == 0);
    CHECK(RunUntilSwitched());
    CHECK(BBTicksToSeconds(switchedAt - noticed) >= 0.1);
    CHECK(waitLines.count == 1 && [waitLines[0] containsString:@"matched"]);
    CheckFinishedOnce();
}

typedef NS_ENUM(NSInteger, Link) { kDown, kAttempting, kConnected };

static BOOL Report(OutputSwitchPress *press, Link link) {
    return [press linkReportedConnected:link == kConnected attempting:link == kAttempting];
}

static void Press(OutputSwitchPress *press, Link link, BOOL (^wanted)(void)) {
    switches = registrations = 0;
    [waitLines removeAllObjects];
    [dropLines removeAllObjects];
    __weak OutputSwitchPress *weakPress = press;
    [press pressWhileConnected:link == kConnected attempting:link == kAttempting wanted:wanted perform:^{
        CHECK(!weakPress.waiting);
        switches++;
        switchedAt = mach_absolute_time();
    }];
}

static OutputSwitchPress *PressDuring(OutputSwitchWait *wait, Link link) {
    OutputSwitchPress *press = [[OutputSwitchPress alloc] initWithWait:wait];
    Report(press, link);
    Press(press, link, Always);
    return press;
}

static void SettleAt(int milliseconds) {
    processDelayMs = milliseconds;
    Request(milliseconds);
    Run(0.6);
}

static void CheckPressSwitchesAtOnce(OutputSwitchWait *wait) {
    for (NSNumber *link in @[@(kDown), @(kConnected)]) {
        OutputSwitchPress *press = PressDuring(wait, link.integerValue);
        CHECK(switches == 1 && registrations == 0 && !press.waiting);
        Report(press, kAttempting);
        CHECK(!Report(press, kConnected));
        CHECK(switches == 1);
    }
}

static void CheckPressWaitsForConnection(OutputSwitchWait *wait) {
    OutputSwitchPress *press = PressDuring(wait, kAttempting);
    CHECK(press.waiting && switches == 0 && registrations == 0);
    CHECK(Report(press, kConnected));
    CHECK(switches == 1 && registrations == 0 && !press.waiting);

    press = PressDuring(wait, kAttempting);
    Press(press, kAttempting, Always);
    Report(press, kAttempting);
    Request(117);
    CHECK(Report(press, kConnected));
    CHECK(press.waiting && switches == 0 && listeners.count == 1);
    CHECK(!Report(press, kConnected));
    Press(press, kConnected, Always);
    CHECK(registrations == 0);
    registrations = 1;
    Notice(117);
    CHECK(RunUntilSwitched());
    CheckFinishedOnce();
    CHECK(!press.waiting);
}

static void CheckPressForgotten(OutputSwitchWait *wait) {
    OutputSwitchPress *press = PressDuring(wait, kAttempting);
    Report(press, kDown);
    CHECK(!press.waiting);
    Report(press, kAttempting);
    CHECK(!Report(press, kConnected) && switches == 0);

    press = [[OutputSwitchPress alloc] initWithWait:wait];
    __block unsigned changes = 0;
    press.waitingChanged = ^{ changes++; };
    Press(press, kAttempting, Always);
    CHECK(press.waiting && changes == 1);
    [press forget];
    CHECK(!press.waiting && changes == 2);
    CHECK(!Report(press, kConnected) && switches == 0);

    Request(117);
    press = PressDuring(wait, kConnected);
    CHECK(press.waiting && listeners.count == 1);
    [press forget];
    CHECK(!press.waiting);
    CheckNever();
    SettleAt(87);
}

static void CheckPressYieldsToChosenOutput(OutputSwitchWait *wait) {
    OutputSwitchPress *press = PressDuring(wait, kAttempting);
    defaultOutput = kDisplay;
    CHECK(!Report(press, kConnected));
    CHECK(!press.waiting && switches == 0 && dropLines.count == 1);
    defaultOutput = kSpeakers;

    press = PressDuring(wait, kAttempting);
    defaultOutput = kDisplay;
    speakersAlive = NO;
    CHECK(Report(press, kConnected));
    CHECK(switches == 1 && dropLines.count == 0);
    defaultOutput = kSpeakers;
    speakersAlive = YES;

    Request(117);
    press = PressDuring(wait, kConnected);
    CHECK(press.waiting && listeners.count == 1);
    defaultOutput = kDisplay;
    Notice(117);
    Run(0.3);
    CHECK(!press.waiting && dropLines.count == 1);
    CheckNever();
    defaultOutput = kSpeakers;
}

static void CheckPressTakesOverAutomaticWait(OutputSwitchWait *wait) {
    __block unsigned automatic = 0;
    processDelayMs = 87;
    Request(117);
    [wait beginWhileWanted:Always perform:^{ automatic++; }];
    OutputSwitchPress *press = PressDuring(wait, kConnected);
    CHECK(press.waiting);
    Notice(117);
    CHECK(RunUntilSwitched());
    CheckFinishedOnce();
    CHECK(automatic == 0);
}

static void CheckPressOutlastsReconnect(OutputSwitchWait *wait) {
    __block BOOL sessionActive = NO;
    processDelayMs = 87;
    Request(117);
    OutputSwitchPress *press = [[OutputSwitchPress alloc] initWithWait:wait];
    Report(press, kConnected);
    Press(press, kConnected, ^BOOL { return sessionActive; });
    CHECK(press.waiting && registrations == 0);
    sessionActive = YES;
    Report(press, kAttempting);
    CHECK(Report(press, kConnected) && listeners.count == 1);
    sessionActive = NO;
    Notice(117);
    Run(0.3);
    CHECK(press.waiting && switches == 0 && listeners.count == 0);
    sessionActive = YES;
    Report(press, kAttempting);
    processDelayMs = 87;
    CHECK(Report(press, kConnected) && listeners.count == 1);
    Report(press, kAttempting);
    CHECK(press.waiting && listeners.count == 0);
    SettleAt(117);
    CHECK(Report(press, kConnected));
    CHECK(switches == 1 && !press.waiting);
}

static void CheckPressCarriedToNewHeadphones(OutputSwitchWait *wait, Link old, BOOL automatic) {
    SettleAt(87);
    OutputSwitchPress *press = PressDuring(wait, kAttempting);
    [press forget];
    __block BOOL sessionActive = NO;
    Report(press, old);
    switches = registrations = 0;
    [press pressWhileConnected:old == kConnected attempting:YES wanted:^BOOL { return sessionActive; } perform:^{
        switches++;
        switchedAt = mach_absolute_time();
    }];
    CHECK(press.waiting && switches == 0 && registrations == 0);
    Report(press, kAttempting);
    Report(press, kAttempting);
    CHECK(press.waiting && switches == 0);
    sessionActive = YES;
    Request(117);
    __block unsigned automaticSwitches = 0;
    BOOL taken = Report(press, kConnected);
    if (automatic && !taken) [wait beginWhileWanted:Always perform:^{ automaticSwitches++; }];
    CHECK(taken && press.waiting && switches == 0);
    uint64_t noticed = Notice(117);
    CHECK(RunUntilSwitched());
    CHECK(BBTicksToSeconds(switchedAt - noticed) >= 0.1);
    CheckFinishedOnce();
    CHECK(!press.waiting && automaticSwitches == 0);
}

static NSMutableArray<A2DPSource *> *startedSessions;

static void RecordStart(A2DPSource *session, SEL _cmd) {
    [startedSessions addObject:session];
}

static void CheckAttemptingBeforeFirstReport(void) {
    startedSessions = [NSMutableArray array];
    Method start = class_getInstanceMethod(A2DPSource.class, @selector(start));
    IMP original = method_setImplementation(start, (IMP)RecordStart);
    StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[NSObject new] virtualDevice:YES];
    [controller start];
    CHECK(startedSessions.count == 1);
    startedSessions[0].statusHandler(LinkStatusStandby, 0, -1);
    CHECK(!controller.attempting);
    [controller connectNow];
    CHECK(controller.attempting);
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(5);
    while (startedSessions.count < 2 && mach_absolute_time() < end) Run(0.05);
    CHECK(startedSessions.count == 2 && !startedSessions[1].waitForLink);
    CHECK(controller.attempting);
    __block BOOL stopped = NO;
    [controller stopWithCompletion:^{ stopped = YES; }];
    end = mach_absolute_time() + BBSecondsToTicks(5);
    while (!stopped && mach_absolute_time() < end) Run(0.05);
    CHECK(stopped && !controller.attempting);
    method_setImplementation(start, original);
}

@interface StreamController (Session)
- (void)session:(NSUInteger)generation reported:(LinkStatus)status rate:(double)rate battery:(int)battery;
@end

static void CheckAttempting(void) {
    StreamController *controller = [[StreamController alloc] initWithDevice:(IOBluetoothDevice *)[NSObject new] virtualDevice:YES];
    CHECK(!controller.attempting);
    [controller setValue:[NSObject new] forKey:@"_session"];
    for (NSNumber *status in @[@(LinkStatusConnecting), @(LinkStatusWaitingHeadset), @(LinkStatusWaitingHeadset)]) {
        [controller session:0 reported:status.integerValue rate:0 battery:-1];
        CHECK(controller.attempting);
    }
    [controller setValue:@(LinkStatusWaitingHeadset) forKey:@"_outcome"];
    [controller session:0 reported:LinkStatusStandby rate:0 battery:-1];
    CHECK(controller.status == LinkStatusWaitingHeadset && !controller.attempting);
    [controller setValue:@YES forKey:@"_connectRequested"];
    CHECK(controller.attempting);
    [controller setValue:@NO forKey:@"_connectRequested"];
    for (NSNumber *status in @[@(LinkStatusStreaming), @(LinkStatusIdle)]) {
        [controller session:0 reported:status.integerValue rate:0 battery:-1];
        CHECK(!controller.attempting);
    }
    [controller session:0 reported:LinkStatusConnecting rate:0 battery:-1];
    [controller setValue:nil forKey:@"_session"];
    CHECK(!controller.attempting);
}

int main(void) {
    @autoreleasepool {
        listeners = [NSMutableArray array];
        waitLines = [NSMutableArray array];
        dropLines = [NSMutableArray array];
        BBLogSetSink(^(NSString *line) {
            if ([line containsString:@"switch waited"]) [waitLines addObject:line];
            if ([line containsString:@"switch dropped"]) [dropLines addObject:line];
        });
        OutputSwitchWait *wait = [OutputSwitchWait new];

        CheckImmediate(wait);
        WaitForNotice(wait, 250, 87, 87);
        WaitForNotice(wait, 87, kBBReleaseOutputLatency, 250);

        Request(87);
        processDelayMs = 87;
        uint64_t began = Begin(wait, Always);
        CHECK(switches == 0 && RunUntilSwitched());
        CHECK(BBTicksToSeconds(switchedAt - began) >= 0.1);
        CheckFinishedOnce();

        Request(117);
        processDelayMs = 117;
        Run(0.3);
        Begin(wait, Always);
        CHECK(switches == 0 && RunUntilSwitched());
        CheckFinishedOnce();

        Request(87);
        processDelayMs = 87;
        Run(0.6);
        Request(87);
        CheckImmediate(wait);

        Request(117);
        began = Begin(wait, Always);
        CHECK(RunUntilSwitched());
        CHECK(BBTicksToSeconds(switchedAt - began) >= 1);
        CHECK(waitLines.count == 1 && [waitLines[0] containsString:@"cap"]);
        CheckFinishedOnce();

        Begin(wait, Always);
        AudioObjectPropertyListenerBlock late = listeners.firstObject;
        CHECK(late);
        [wait cancel];
        processDelayMs = 117;
        AudioObjectPropertyAddress address = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
        late(1, &address);
        CheckNever();

        processDelayMs = 87;
        __block BOOL linkUp = YES;
        Begin(wait, ^BOOL { return linkUp; });
        linkUp = NO;
        Notice(117);
        Run(0.3);
        CheckNever();
        CHECK(dropLines.count == 0);

        processDelayMs = 87;
        Begin(wait, Always);
        defaultOutput = kDisplay;
        Notice(117);
        Run(0.3);
        CheckNever();
        CHECK(waitLines.count == 0 && dropLines.count == 1);
        defaultOutput = kSpeakers;

        processDelayMs = 87;
        Begin(wait, Always);
        defaultOutput = kDisplay;
        speakersAlive = NO;
        Notice(117);
        CHECK(RunUntilSwitched());
        CheckFinishedOnce();
        CHECK(dropLines.count == 0);
        defaultOutput = kSpeakers;
        speakersAlive = YES;

        processDelayMs = 87;
        Begin(wait, Always);
        Begin(wait, Always);
        Notice(117);
        CHECK(RunUntilSwitched());
        CheckFinishedOnce();

        @autoreleasepool {
            OutputSwitchWait *dropped = [OutputSwitchWait new];
            processDelayMs = 87;
            Begin(dropped, Always);
            CHECK(listeners.count == 1);
        }
        CheckNever();

        SettleAt(87);
        CheckPressSwitchesAtOnce(wait);
        CheckPressWaitsForConnection(wait);
        SettleAt(87);
        CheckPressForgotten(wait);
        CheckPressYieldsToChosenOutput(wait);
        CheckPressTakesOverAutomaticWait(wait);
        CheckPressOutlastsReconnect(wait);
        for (NSNumber *old in @[@(kDown), @(kConnected)]) {
            CheckPressCarriedToNewHeadphones(wait, old.integerValue, YES);
            CheckPressCarriedToNewHeadphones(wait, old.integerValue, NO);
        }
        CheckAttempting();
        CheckAttemptingBeforeFirstReport();

        published = NO;
        CheckImmediate(wait);
        published = YES;
        denied = YES;
        Request(220);
        CheckImmediate(wait);
        denied = NO;
        supported = NO;
        Request(87);
        CheckImmediate(wait);
        printf("output switch wait checks passed\n");
    }
    return 0;
}
