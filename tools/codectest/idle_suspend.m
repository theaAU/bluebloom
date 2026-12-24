// Idle suspend decision (Engine/A2DPSource.m A2DPIdleStepFor, run by the 200 ms idle tick): with each "Pause Bluetooth when
// silent" choice the stream suspends only once it has been silent for longer than the chosen time (4 s by default, 30 s, 5 min),
// never with Never (0), and a suspended stream resumes on sound the same way whatever the choice.
// bazel test //tools/codectest:idle_suspend (or bazel run). Exit code is 0 when everything passes.

#import <Foundation/Foundation.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <unistd.h>

#import "A2DPProtocol.h"
#import "A2DPSource.h"
#import "AvrcpController.h"
#import "BBLog.h"
#import "HandsfreeGateway.h"
#import "SystemAudio.h"

static int gFailures;
static const NSInteger kMediaReady = 7;
static const NSInteger kStreaming = 8;

static void Check(BOOL ok, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
static void Check(BOOL ok, NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    printf("  [%s] %s\n", ok ? "PASS" : "FAIL", text.UTF8String);
    if (!ok) gFailures++;
}

static A2DPIdleStep Streaming(double quiet, double idleSuspend) {
    return A2DPIdleStepFor(YES, NO, quiet, 0, idleSuspend);
}

static void TestSuspendAfterChoice(void) {
    printf("suspend after the chosen silence\n");
    Check(A2DPDefaultIdleSuspendSeconds == 4, @"the default is 4 s (%g)", A2DPDefaultIdleSuspendSeconds);
    const double choices[] = { 4, 30, 300 };
    for (size_t i = 0; i < sizeof choices / sizeof choices[0]; i++) {
        double limit = choices[i];
        Check(Streaming(limit - 0.2, limit) == A2DPIdleStepNone && Streaming(0, limit) == A2DPIdleStepNone,
              @"%g s: still streaming after %g s of silence", limit, limit - 0.2);
        Check(Streaming(limit + 0.2, limit) == A2DPIdleStepSuspend, @"%g s: suspends after %g s of silence", limit, limit + 0.2);
    }
    Check(Streaming(4.2, 30) == A2DPIdleStepNone && Streaming(29.8, 300) == A2DPIdleStepNone,
          @"30 s waits past 4 s, 5 min waits past 30 s");
}

static void TestNever(void) {
    printf("never\n");
    const double quiet[] = { 4.2, 30.2, 300.2, 86400 };
    BOOL suspended = NO;
    for (size_t i = 0; i < sizeof quiet / sizeof quiet[0]; i++) suspended = suspended || Streaming(quiet[i], 0) != A2DPIdleStepNone;
    Check(!suspended, @"Never (0) keeps streaming through any silence, up to a day");
}

static void TestResume(void) {
    printf("resume on sound\n");
    const double choices[] = { 4, 30, 300, 0 };
    for (size_t i = 0; i < sizeof choices / sizeof choices[0]; i++) {
        double limit = choices[i];
        Check(A2DPIdleStepFor(NO, YES, 0.2, 1.2, limit) == A2DPIdleStepResume, @"%g s: a suspended stream resumes on sound", limit);
        Check(A2DPIdleStepFor(NO, YES, 0.2, 0.8, limit) == A2DPIdleStepNone, @"%g s: not within 1 s of the SUSPEND", limit);
        Check(A2DPIdleStepFor(NO, YES, 0.6, 10, limit) == A2DPIdleStepNone, @"%g s: not while it stays silent", limit);
        Check(A2DPIdleStepFor(NO, NO, 0.2, 10, limit) == A2DPIdleStepNone,
              @"%g s: not when the stream is not resumable", limit);
    }
}

@interface SystemAudioSource (IdleTest)
- (void)receiveChunk:(const float *)samples frames:(UInt32)frames rate:(double)rate;
@end

@interface A2DPSource (IdleTest)
- (void)idleTick;
- (void)keepAwakeAt:(uint64_t)now;
- (void)beginStreaming;
@end

@interface OfflineSession : A2DPSource
@property (nonatomic) SystemAudioSource *capture;
@property (nonatomic) int starts;
@end

@implementation OfflineSession
- (void)write:(NSData *)packet {
    const uint8_t *bytes = packet.bytes;
    if (!NSThread.isMainThread || packet.length != 3 || bytes[1] != kSigStart) {
        Check(NO, @"expected only a START on the main queue");
        return;
    }
    self.starts++;
    [self setValue:nil forKey:@"pendingReply"];
}
@end

static void SetSuspendedFor(OfflineSession *session, double seconds) {
    [session setValue:@(mach_absolute_time() - BBSecondsToTicks(seconds)) forKey:@"suspendedTicks"];
}

static void *CaptureField(SystemAudioSource *capture, const char *name) {
    Ivar field = class_getInstanceVariable(SystemAudioSource.class, name);
    if (!field) exit(2);
    return (uint8_t *)(__bridge void *)capture + ivar_getOffset(field);
}

static void AgeSound(SystemAudioSource *capture) {
    atomic_store((_Atomic uint64_t *)CaptureField(capture, "_lastSoundTicks"), mach_absolute_time() - BBSecondsToTicks(2));
}

static OfflineSession *SuspendedSession(BOOL remote, double seconds) {
    OfflineSession *session = [OfflineSession new];
    SystemAudioSource *capture = [SystemAudioSource new];
    AudioStreamBasicDescription format = { .mSampleRate = 48000 };
    [capture setValue:[NSValue valueWithBytes:&format objCType:@encode(AudioStreamBasicDescription)] forKey:@"format"];
    [capture setValue:@YES forKey:@"pollMode"];
    [capture setValue:@96000 forKey:@"capacity"];
    *(float **)CaptureField(capture, "_ring") = calloc(96000 * 2, sizeof(float));
    AgeSound(capture);
    session.capture = capture;
    session.useVirtualDevice = YES;
    [session setValue:capture forKey:@"systemAudio"];
    [session setValue:@(kMediaReady) forKey:@"state"];
    [session setValue:@YES forKey:remote ? @"remoteSuspended" : @"idleSuspended"];
    SetSuspendedFor(session, seconds);
    return session;
}

static void Fetch(OfflineSession *session, BOOL sound) {
    float samples[4800 * 2] = {0};
    if (sound) samples[4800 * 2 - 1] = 0.25f;
    [session.capture receiveChunk:samples frames:4800 rate:48000];
}

static void DrainMainQueue(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
    if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2, false) != kCFRunLoopRunStopped) exit(2);
}

static void TestTimerPhases(void) {
    const int suspendedMs[] = {20578, 5391, 5594, 6189, 2783};
    const int phases[] = {1, 50, 100, 150, 199};
    for (size_t i = 0; i < sizeof suspendedMs / sizeof suspendedMs[0]; i++) {
        int wait = 0;
        int starts = 0;
        for (size_t j = 0; j < sizeof phases / sizeof phases[0]; j++) {
            OfflineSession *session = SuspendedSession(NO, (suspendedMs[i] - 200) / 1000.0);
            [session idleTick];
            SetSuspendedFor(session, (suspendedMs[i] - 200 + phases[j]) / 1000.0);
            Fetch(session, YES);
            DrainMainQueue();
            if (!session.starts) wait += 200 - phases[j];
            SetSuspendedFor(session, suspendedMs[i] / 1000.0);
            [session idleTick];
            starts += session.starts;
        }
        Check(starts == 5 && wait == 0, @"simulation, %d ms suspended to timer: %d STARTs, %d ms total timer wait across five phases",
              suspendedMs[i], starts, wait);
    }
}

static void TestNotifications(void) {
    OfflineSession *session = SuspendedSession(NO, 3);
    SystemAudioSource *capture = session.capture;
    __block int events = 0;
    capture.suspendedSoundHandler = ^{ events++; };
    Fetch(session, YES);
    DrainMainQueue();
    Check(events == 0, @"streaming fetches skip sound notifications");
    capture.lowPower = YES;
    Fetch(session, NO);
    DrainMainQueue();
    Check(events == 0, @"a silent fetch after recent sound sends no notification");
    float frame[] = {0.25f, 0};
    [capture receiveChunk:frame frames:1 rate:48000];
    DrainMainQueue();
    Check(events == 1, @"one audible frame sends one notification");
    events = 0;
    for (int i = 0; i < 32; i++) Fetch(session, YES);
    DrainMainQueue();
    Check(events == 1, @"32 audible fetches of 4800 frames coalesce into one notification");
    events = 0;
    Fetch(session, YES);
    DrainMainQueue();
    Check(events == 1, @"sound still signals with a full ring");
    events = 0;
    Fetch(session, YES);
    capture.lowPower = NO;
    DrainMainQueue();
    Check(events == 0, @"leaving low power cancels outstanding notifications");
}

static void TestSoundEvents(void) {
    OfflineSession *session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [session idleTick];
    DrainMainQueue();
    Check(session.starts == 1, @"a timer racing queued sound sends just one START");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    float samples[4410 * 2] = {0};
    samples[2205 * 2] = 0.25f;
    [session.capture receiveChunk:samples frames:4410 rate:44100];
    DrainMainQueue();
    Check(session.starts == 1, @"sound converted from 44.1 to 48 kHz sends one START before the next tick");

    session = SuspendedSession(NO, 0.1);
    [session idleTick];
    Fetch(session, YES);
    DrainMainQueue();
    Check(!session.starts, @"sound within the one-second guard waits");
    SetSuspendedFor(session, 1.2);
    [session idleTick];
    Check(session.starts == 1, @"the timer still resumes recent sound after the guard");

    session = SuspendedSession(YES, 3);
    Fetch(session, YES);
    [session idleTick];
    Fetch(session, YES);
    DrainMainQueue();
    Check(!session.starts, @"continuous sound respects a remote suspension");
    AgeSound(session.capture);
    [session idleTick];
    Fetch(session, YES);
    Check(!session.starts, @"the fetch does not send START inline");
    DrainMainQueue();
    Check(session.starts == 1, @"new sound after observed silence resumes a remote suspension");
}

static void TestStaleEvents(void) {
    OfflineSession *session;
    for (NSString *flag in @[@"stopping", @"commandInFlight", @"pendingReconfigure", @"pendingStallRecovery", @"testFinished"]) {
        session = SuspendedSession(NO, 3);
        [session idleTick];
        Fetch(session, YES);
        [session setValue:@YES forKey:flag];
        DrainMainQueue();
        Check(!session.starts, @"queued sound respects %@", flag);
    }

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [session.capture stop];
    DrainMainQueue();
    Check(!session.starts, @"stopping capture cancels queued sound");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    AgeSound(session.capture);
    DrainMainQueue();
    Check(!session.starts, @"stale sound no longer qualifies at delivery");

    session = SuspendedSession(NO, 3);
    [session idleTick];
    Fetch(session, YES);
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"BBExpTestSuspendAfterSeconds": @1}];
    DrainMainQueue();
    Check(!session.starts, @"queued sound cannot preempt the test schedule");
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"BBExpTestSuspendAfterSeconds": @0}];
}

static const double kTickSeconds = 0.22;
enum { kRejected = 0xA, kStable = 0xC, kChanged = 0xD, kInterim = 0xF };
enum { kGetCapabilities = 0x10, kRegisterNotification = 0x31 };
static const uint8_t kVolumeEvents[] = { 0x03, 0x01, 0x0D };

@interface Headset : NSObject
@property (nonatomic) L2CAPSocket *socket;
@property (nonatomic) AvrcpController *avrcp;
@property (nonatomic) HandsfreeGateway *gateway;
@property (nonatomic) int peer;
@property (nonatomic) int handsfreePeer;
@end

@implementation Headset
- (instancetype)init {
    if ((self = [super init])) {
        int fds[2], handsfree[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) || socketpair(AF_UNIX, SOCK_STREAM, 0, handsfree)) exit(2);
        _peer = fds[1];
        _handsfreePeer = handsfree[1];
        _socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:672];
        _avrcp = [[AvrcpController alloc] initWithSocket:_socket];
        L2CAPSocket *handsfreeSocket = [[L2CAPSocket alloc] initWithFD:handsfree[0] outMTU:666];
        _gateway = [[HandsfreeGateway alloc] initWithSocket:handsfreeSocket];
        for (NSString *command in @[@"AT+CMER=3,0,0,1\r", @"AT+BIA=0,0,0,0,0,0,0\r"]) {
            handsfreeSocket.packetHandler([command dataUsingEncoding:NSASCIIStringEncoding]);
        }
        [Headset drain:_handsfreePeer];
    }
    return self;
}

+ (NSData *)drain:(int)fd {
    NSMutableData *data = [NSMutableData data];
    uint8_t buffer[4096];
    ssize_t count;
    while ((count = recv(fd, buffer, sizeof buffer, MSG_DONTWAIT)) > 0) [data appendBytes:buffer length:(NSUInteger)count];
    return data;
}

- (NSArray<NSData *> *)received {
    NSData *data = [Headset drain:_peer];
    const uint8_t *bytes = data.bytes;
    NSMutableArray<NSData *> *messages = [NSMutableArray array];
    for (NSUInteger at = 0; at + 13 <= data.length;) {
        NSUInteger length = 13 + (NSUInteger)(bytes[at + 11] << 8 | bytes[at + 12]);
        if (at + length > data.length) exit(2);
        [messages addObject:[data subdataWithRange:NSMakeRange(at, length)]];
        at += length;
    }
    return messages;
}

- (void)answer:(NSData *)message type:(uint8_t)type params:(const uint8_t *)params length:(uint8_t)length {
    NSMutableData *reply = [[message subdataWithRange:NSMakeRange(0, 13)] mutableCopy];
    uint8_t *bytes = reply.mutableBytes;
    bytes[0] |= 0x02;
    bytes[3] = type;
    bytes[11] = 0;
    bytes[12] = length;
    [reply appendBytes:params length:length];
    self.socket.packetHandler(reply);
}

- (void)dealloc {
    [_avrcp close];
    [_gateway close];
    close(_peer);
    close(_handsfreePeer);
}
@end

static uint8_t Label(NSData *message) { return ((const uint8_t *)message.bytes)[0] >> 4; }
static uint8_t PDU(NSData *message) { return ((const uint8_t *)message.bytes)[9]; }

static BOOL IsEventsQuery(NSData *message) {
    const uint8_t expected[] = { 0x11, 0x0E, 0x01, 0x48, 0x00, 0x00, 0x19, 0x58, 0x10, 0x00, 0x00, 0x01, 0x03 };
    const uint8_t *bytes = message.bytes;
    return message.length == 14 && (bytes[0] & 0x0F) == 0 && memcmp(bytes + 1, expected, sizeof expected) == 0;
}

static NSUInteger Waiting(Headset *headset) { return [[headset.avrcp valueForKey:@"pending"] count]; }

static OfflineSession *HeadsetSession(BOOL remote, Headset *headset) {
    OfflineSession *session = SuspendedSession(remote, 0);
    [session setValue:headset.avrcp forKey:@"avrcp"];
    [session setValue:headset.gateway forKey:@"gateway"];
    return session;
}

static uint64_t SuspendedTicks(OfflineSession *session) {
    return [[session valueForKey:@"suspendedTicks"] unsignedLongLongValue];
}

static NSUInteger RunFor(OfflineSession *session, Headset *headset, double from, double to) {
    uint64_t suspended = SuspendedTicks(session);
    for (double at = from; at < to; at += kTickSeconds) [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
    return headset.received.count;
}

static void TestKeepAwakeSchedule(void) {
    printf("keep a suspended headset awake, battery indicator turned off by AT+BIA\n");
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BBLogSetSink(^(NSString *line) { [lines addObject:line]; });
    for (int remote = 0; remote < 2; remote++) {
        Headset *headset = [Headset new];
        OfflineSession *session = HeadsetSession(remote, headset);
        uint64_t suspended = SuspendedTicks(session);
        for (int round = 0; round < 2; round++) {
            [lines removeAllObjects];
            int messages = 0;
            BOOL allQueries = YES;
            double last = 0, longest = 0;
            for (double at = 0; at < 960; at += kTickSeconds) {
                [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
                for (NSData *message in headset.received) {
                    messages++;
                    allQueries = allQueries && IsEventsQuery(message);
                    longest = MAX(longest, at - last);
                    last = at;
                    [headset answer:message type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
                }
            }
            longest = MAX(longest, 900 - last);
            Check(messages > 0 && messages <= 45 && allQueries && longest < 30 && last < 900,
                  @"suspended by %@, suspension %d: %d queries, longest gap %.1f s, last at %.1f s",
                  remote ? @"the headphones" : @"silence", round + 1, messages, longest, last);
            Check(lines.count == 2, @"one log line at the start and one at the end (%lu)", (unsigned long)lines.count);
            suspended += BBSecondsToTicks(1000);
            [session setValue:@(suspended) forKey:@"suspendedTicks"];
        }
        Check([Headset drain:headset.handsfreePeer].length == 0, @"nothing is sent over hands-free");
    }
    BBLogSetSink(nil);

    Headset *headset = [Headset new];
    OfflineSession *session = HeadsetSession(NO, headset);
    BOOL first = RunFor(session, headset, 0, 21) > 0;
    [session setValue:@(SuspendedTicks(session) + BBSecondsToTicks(35)) forKey:@"suspendedTicks"];
    BOOL early = RunFor(session, headset, 0, 19.5) > 0;
    Check(first && !early && RunFor(session, headset, 19.5, 21), @"a second suspension starts its own 20 s");
}

static void TestKeepAwakeStates(void) {
    Headset *headset = [Headset new];
    OfflineSession *session = HeadsetSession(NO, headset);
    SetSuspendedFor(session, 20.5);
    [session idleTick];
    Check(headset.received.count == 1, @"the idle check sends the query");

    for (NSString *flag in @[@"stopping", @"commandInFlight"]) {
        session = HeadsetSession(NO, headset);
        SetSuspendedFor(session, 20.5);
        [session setValue:@YES forKey:flag];
        [session idleTick];
        Check(headset.received.count == 0, @"nothing is sent with %@", flag);
    }

    session = HeadsetSession(NO, headset);
    [session setValue:@(kStreaming) forKey:@"state"];
    Check(!RunFor(session, headset, 0, 60), @"nothing is sent while streaming");
    [session setValue:@(kMediaReady) forKey:@"state"];
    [session setValue:@NO forKey:@"idleSuspended"];
    Check(!RunFor(session, headset, 0, 60), @"nothing is sent before the first START");
    [session setValue:@YES forKey:@"idleSuspended"];
    [session setValue:nil forKey:@"avrcp"];
    Check(!RunFor(session, headset, 0, 60), @"nothing is sent without an AVRCP channel");
    [session setValue:headset.avrcp forKey:@"avrcp"];
    Check(RunFor(session, headset, 60, 60.3) == 1, @"a channel opened during the suspension starts the queries");
}

static void TestKeepAwakeAnswers(void) {
    const struct { const char *name; uint8_t type; } answers[] = {
        { "unanswered", 0 }, { "rejected", kRejected }, { "interim", kInterim }, { "answered", kStable },
    };
    for (size_t i = 0; i < sizeof answers / sizeof answers[0]; i++) {
        Headset *headset = [Headset new];
        __block int volume = -1;
        headset.avrcp.volumeHandler = ^(int value) { volume = value; };
        [headset.avrcp start];
        [headset answer:headset.received.firstObject type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
        NSData *subscription = headset.received.firstObject;
        const uint8_t before[] = { 0x0D, 40 }, after[] = { 0x0D, 50 };
        [headset answer:subscription type:kInterim params:before length:sizeof before];

        OfflineSession *session = HeadsetSession(NO, headset);
        uint64_t suspended = SuspendedTicks(session);
        int queries = 0;
        NSUInteger waiting = 0;
        BOOL onlyQueries = YES, freshLabels = YES;
        NSData *previous = nil;
        for (double at = 0; at < 900; at += kTickSeconds) {
            [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
            for (NSData *message in headset.received) {
                queries++;
                onlyQueries = onlyQueries && IsEventsQuery(message);
                freshLabels = freshLabels && Label(message) != Label(subscription) && (!previous || Label(message) != Label(previous));
                uint8_t error = 0x01;
                if (answers[i].type == kStable) [headset answer:message type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
                else if (answers[i].type) [headset answer:message type:answers[i].type params:&error length:1];
                else if (previous) [headset answer:previous type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
                previous = message;
            }
            waiting = MAX(waiting, Waiting(headset));
        }
        Check(queries == 44 && onlyQueries && freshLabels && waiting <= 2,
              @"%s: %d queries and nothing else, no label in use taken, at most %lu replies waiting", answers[i].name, queries, (unsigned long)waiting);
        [headset answer:subscription type:kChanged params:after length:sizeof after];
        NSArray<NSData *> *renewed = headset.received;
        Check(headset.avrcp.absoluteVolumeSupported && volume == 50 && renewed.count == 1 && PDU(renewed.firstObject) == kRegisterNotification,
              @"%s: the volume subscription still delivers and renews once", answers[i].name);
    }
}

static void TestKeepAwakeDuringCapabilityRetry(void) {
    Headset *headset = [Headset new];
    [headset.avrcp start];
    (void)headset.received;
    OfflineSession *session = HeadsetSession(NO, headset);
    uint64_t suspended = SuspendedTicks(session);
    [session keepAwakeAt:suspended + BBSecondsToTicks(20.5)];
    NSData *query = headset.received.firstObject;
    if (query) [headset answer:query type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
    BOOL quiet = headset.received.count == 0 && !headset.avrcp.absoluteVolumeSupported;
    NSArray<NSData *> *retry = @[];
    uint64_t deadline = mach_absolute_time() + BBSecondsToTicks(8);
    while (retry.count == 0 && mach_absolute_time() < deadline) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
        retry = headset.received;
    }
    BOOL retried = retry.count == 1 && PDU(retry.firstObject) == kGetCapabilities;
    if (retried) [headset answer:retry.firstObject type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
    NSArray<NSData *> *registration = headset.received;
    Check(query && quiet && retried && registration.count == 1 && PDU(registration.firstObject) == kRegisterNotification,
          @"an unanswered capability query is still asked again and starts volume sync once");
}

static void TestKeepAwakeFailures(void) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BBLogSetSink(^(NSString *line) { [lines addObject:line]; });
    Headset *headset = [Headset new];
    OfflineSession *session = HeadsetSession(NO, headset);
    [session setValue:nil forKey:@"avrcp"];
    for (int round = 0; round < 2; round++) {
        [lines removeAllObjects];
        RunFor(session, headset, 0, 29);
        BOOL silent = lines.count == 0;
        RunFor(session, headset, 29, 960);
        Check(silent && lines.count == 1, @"no channel, suspension %d: %lu log line", round + 1, (unsigned long)lines.count);
        [session setValue:@(SuspendedTicks(session) + BBSecondsToTicks(1000)) forKey:@"suspendedTicks"];
    }

    [lines removeAllObjects];
    session = HeadsetSession(NO, headset);
    char filler[4096] = {0};
    for (size_t size = sizeof filler; size > 0;) {
        if ([headset.socket sendBytes:filler length:size] < 0) size /= 2;
    }
    uint64_t suspended = SuspendedTicks(session);
    for (double at = 0; at < 60; at += kTickSeconds) [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
    [Headset drain:headset.peer];
    BOOL alone = [[session valueForKey:@"state"] integerValue] == kMediaReady && ![[session valueForKey:@"stopping"] boolValue];
    Check(alone && lines.count == 1 && Waiting(headset) == 0, @"a full channel leaves the stream alone: %lu log line, no reply waiting",
          (unsigned long)lines.count);
    Check(RunFor(session, headset, 60, 60.3) == 1, @"the next check sends the query once the channel has room");

    [lines removeAllObjects];
    headset = [Headset new];
    [headset.avrcp start];
    [headset answer:headset.received.firstObject type:kStable params:kVolumeEvents length:sizeof kVolumeEvents];
    for (int volume = 0; volume < 15; volume++) [headset.avrcp setAbsoluteVolume:volume];
    (void)headset.received;
    session = HeadsetSession(NO, headset);
    BOOL full = Waiting(headset) == 16;
    Check(full && !RunFor(session, headset, 0, 60) && lines.count == 1, @"with all 16 labels waiting for replies none is taken over");
    BBLogSetSink(nil);
}

static NSData *Bytes(NSString *hex) {
    NSMutableData *data = [NSMutableData data];
    for (NSString *byte in [hex componentsSeparatedByString:@" "]) {
        uint8_t value = (uint8_t)strtoul(byte.UTF8String, NULL, 16);
        [data appendBytes:&value length:1];
    }
    return data;
}

static NSString *Exchange(Headset *headset, NSString *hex) {
    if (hex.length) headset.socket.packetHandler(Bytes(hex));
    NSData *answer = [Headset drain:headset.peer];
    return BBHex(answer.bytes, answer.length);
}

static void TestHeadsetRequests(void) {
    printf("AVRCP requests from the headset\n");
    const struct { NSString *name, *request, *answer; } cases[] = {
        { @"supported events, as logged", @"10 11 0E 01 48 00 00 19 58 10 00 00 01 03", @"12 11 0E 0C 48 00 00 19 58 10 00 00 04 03 02 01 02" },
        { @"playback status subscription, as logged", @"20 11 0E 03 48 00 00 19 58 31 00 00 05 01 00 00 00 00", @"22 11 0E 0F 48 00 00 19 58 31 00 00 02 01 02" },
        { @"company IDs", @"30 11 0E 01 48 00 00 19 58 10 00 00 01 02", @"32 11 0E 0C 48 00 00 19 58 10 00 00 05 02 01 00 19 58" },
        { @"track subscription", @"40 11 0E 03 48 00 00 19 58 31 00 00 05 02 00 00 00 00", @"42 11 0E 0F 48 00 00 19 58 31 00 00 09 02 00 00 00 00 00 00 00 00" },
        { @"playback status", @"50 11 0E 01 48 00 00 19 58 30 00 00 00", @"52 11 0E 0C 48 00 00 19 58 30 00 00 09 FF FF FF FF FF FF FF FF 02" },
        { @"unknown request", @"F0 11 0E 01 48 00 00 19 58 17 00 00 02 00 6A", @"F2 11 0E 0A 48 00 00 19 58 17 00 00 01 00" },
        { @"unknown capability", @"60 11 0E 01 48 00 00 19 58 10 00 00 01 07", @"62 11 0E 0A 48 00 00 19 58 10 00 00 01 01" },
        { @"capability missing", @"70 11 0E 01 48 00 00 19 58 10 00 00 00", @"72 11 0E 0A 48 00 00 19 58 10 00 00 01 01" },
        { @"unsupported event", @"80 11 0E 03 48 00 00 19 58 31 00 00 05 05 00 00 00 01", @"82 11 0E 0A 48 00 00 19 58 31 00 00 01 01" },
        { @"event missing", @"90 11 0E 03 48 00 00 19 58 31 00 00 00", @"92 11 0E 0A 48 00 00 19 58 31 00 00 01 01" },
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        NSString *answer = Exchange([Headset new], cases[i].request);
        Check([answer isEqualToString:cases[i].answer], @"%@: %@", cases[i].name, answer);

        Headset *headset = [Headset new];
        NSData *request = Bytes(cases[i].request);
        BOOL early = NO;
        for (NSUInteger at = 0; at < request.length; at++) {
            early = early || [Headset drain:headset.peer].length > 0;
            headset.socket.packetHandler([request subdataWithRange:NSMakeRange(at, 1)]);
        }
        Check(!early && [Exchange(headset, @"") isEqualToString:cases[i].answer], @"%@: arriving byte by byte, answered once complete", cases[i].name);
    }
}

static void TestPlaybackStatus(void) {
    printf("playback status told to the headset\n");
    NSString *subscribe = @"20 11 0E 03 48 00 00 19 58 31 00 00 05 01 00 00 00 00";
    NSString *subscribeAgain = @"30 11 0E 03 48 00 00 19 58 31 00 00 05 01 00 00 00 00";
    Headset *headset = [Headset new];
    OfflineSession *session = HeadsetSession(NO, headset);
    [session setValue:@NO forKey:@"idleSuspended"];
    [session setValue:@(kStreaming) forKey:@"state"];
    Fetch(session, YES);
    [session idleTick];
    NSString *answer = Exchange(headset, subscribe);
    Check([answer isEqualToString:@"22 11 0E 0F 48 00 00 19 58 31 00 00 02 01 01"], @"subscribing with sound streaming: playing (%@)", answer);
    [session idleTick];
    Check(Exchange(headset, @"").length == 0, @"nothing is sent while the status stays the same");
    AgeSound(session.capture);
    [session idleTick];
    answer = Exchange(headset, @"");
    Check([answer isEqualToString:@"22 11 0E 0D 48 00 00 19 58 31 00 00 02 01 02"], @"sound stops: paused, on the label of the subscription (%@)", answer);
    Fetch(session, YES);
    [session idleTick];
    Check(Exchange(headset, @"").length == 0, @"a subscription is used once");
    answer = Exchange(headset, subscribeAgain);
    Check([answer isEqualToString:@"32 11 0E 0F 48 00 00 19 58 31 00 00 02 01 01"], @"subscribing again tells the change in between (%@)", answer);

    [session setValue:@(kMediaReady) forKey:@"state"];
    [session setValue:@YES forKey:@"remoteSuspended"];
    SetSuspendedFor(session, 0.5);
    [session idleTick];
    Check(Exchange(headset, @"").length == 0, @"the headphones suspend while the Mac plays on: still playing");
    AgeSound(session.capture);
    [session idleTick];
    answer = Exchange(headset, @"");
    Check([answer isEqualToString:@"32 11 0E 0D 48 00 00 19 58 31 00 00 02 01 02"], @"the Mac stops during that suspension: paused (%@)", answer);

    Headset *silent = [Headset new];
    session = HeadsetSession(NO, silent);
    [session idleTick];
    answer = Exchange(silent, subscribe);
    Check([answer isEqualToString:@"22 11 0E 0F 48 00 00 19 58 31 00 00 02 01 02"], @"suspended by silence: paused (%@)", answer);
}

static void TestButtons(void) {
    for (int playing = 0; playing < 2; playing++) {
        Headset *headset = [Headset new];
        NSMutableArray<NSNumber *> *presses = [NSMutableArray array];
        headset.avrcp.operationHandler = ^(AvrcpOperation operation) { [presses addObject:@(operation)]; };
        headset.avrcp.playing = playing;
        for (NSString *button in @[@"44 00", @"C4 00", @"46 00", @"C6 00"]) {
            headset.socket.packetHandler(Bytes([@"10 11 0E 00 48 7C " stringByAppendingString:button]));
        }
        Check([presses isEqualToArray:@[@(AvrcpOperationPlay), @(AvrcpOperationPause)]],
              @"play stays play and pause stays pause while the headset is told %s", playing ? "playing" : "paused");
    }
}

@interface StillStreamer : NSObject
@end

@implementation StillStreamer
- (void)start {}
- (void)pause {}
@end

static void TestSettledStream(void) {
    printf("stutter counts once the stream has settled after START\n");
    const double afterStart[] = { 0.49, 0.72, 1.35, 1.45, 2.29 }, steady[] = { 2.57, 9.42, 20.32 };
    for (int remote = 0; remote < 2; remote++) {
        OfflineSession *session = SuspendedSession(remote, 1200);
        [session setValue:[StillStreamer new] forKey:@"streamer"];
        Check(!session.streamSettled, @"not while suspended");
        Fetch(session, YES);
        for (int start = 0; start < 2; start++) {
            [session beginStreaming];
            BOOL early = session.streamSettled, late = YES;
            for (size_t i = 0; i < sizeof afterStart / sizeof afterStart[0]; i++) {
                [session setValue:@(mach_absolute_time() - BBSecondsToTicks(afterStart[i])) forKey:@"streamingSinceTicks"];
                early = early || session.streamSettled;
            }
            for (size_t i = 0; i < sizeof steady / sizeof steady[0]; i++) {
                [session setValue:@(mach_absolute_time() - BBSecondsToTicks(steady[i])) forKey:@"streamingSinceTicks"];
                late = late && session.streamSettled;
            }
            Check(!early && late, @"START %d, suspended by %@: the logged wake-ups up to 2.29 s don't count, the logged stutter from 2.57 s does",
                  start + 1, remote ? @"the headphones" : @"silence");
            [session setValue:@(kMediaReady) forKey:@"state"];
            [session setValue:@YES forKey:@"idleSuspended"];
        }
    }
}

int main(void) {
    @autoreleasepool {
        TestSuspendAfterChoice();
        TestNever();
        TestResume();
        TestTimerPhases();
        TestNotifications();
        TestSoundEvents();
        TestStaleEvents();
        TestKeepAwakeSchedule();
        TestKeepAwakeStates();
        TestKeepAwakeAnswers();
        TestKeepAwakeDuringCapabilityRetry();
        TestKeepAwakeFailures();
        TestHeadsetRequests();
        TestPlaybackStatus();
        TestButtons();
        TestSettledStream();
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
    }
    return gFailures ? 1 : 0;
}
