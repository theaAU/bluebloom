#import "BBLog.h"
#import "OutputSwitchWait.h"
#import "VirtualDeviceKeepAlive.h"
#import "VirtualDeviceProtocol.h"
#import <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "line %d: %s\n", __LINE__, #condition); exit(1); } } while (0)

enum { kPlugIn = 77, kVirtual = 88, kSpeakers = 10, kDisplay = 11 };

static BOOL supported = YES, denied, published = YES, speakersAlive = YES;
static int processDelayMs = kBBDefaultOutputLatencyMs;
static AudioObjectID defaultOutput = kSpeakers;
static NSMutableArray<AudioObjectPropertyListenerBlock> *listeners;
static unsigned registrations, switches;
static uint64_t switchedAt;
static NSMutableArray<NSString *> *waitLines;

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

int main(void) {
    @autoreleasepool {
        listeners = [NSMutableArray array];
        waitLines = [NSMutableArray array];
        BBLogSetSink(^(NSString *line) {
            if ([line containsString:@"switch waited"]) [waitLines addObject:line];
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

        processDelayMs = 87;
        Begin(wait, Always);
        defaultOutput = kDisplay;
        Notice(117);
        Run(0.3);
        CheckNever();
        defaultOutput = kSpeakers;

        processDelayMs = 87;
        Begin(wait, Always);
        defaultOutput = kDisplay;
        speakersAlive = NO;
        Notice(117);
        CHECK(RunUntilSwitched());
        CheckFinishedOnce();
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
