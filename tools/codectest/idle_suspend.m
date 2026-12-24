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

@interface Handsfree : NSObject
@property (nonatomic) L2CAPSocket *socket;
@property (nonatomic) HandsfreeGateway *gateway;
@property (nonatomic) int peer;
@end

@implementation Handsfree
- (instancetype)init {
    if ((self = [super init])) {
        int fds[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds)) exit(2);
        _peer = fds[1];
        _socket = [[L2CAPSocket alloc] initWithFD:fds[0] outMTU:666];
        _gateway = [[HandsfreeGateway alloc] initWithSocket:_socket];
    }
    return self;
}

- (NSString *)received {
    char buffer[4096];
    NSMutableString *text = [NSMutableString string];
    ssize_t count;
    while ((count = recv(_peer, buffer, sizeof buffer, MSG_DONTWAIT)) > 0) {
        [text appendString:[[NSString alloc] initWithBytes:buffer length:(NSUInteger)count encoding:NSASCIIStringEncoding]];
    }
    return text;
}

- (NSString *)ask:(NSString *)command {
    self.socket.packetHandler([[command stringByAppendingString:@"\r"] dataUsingEncoding:NSASCIIStringEncoding]);
    return [self received];
}

- (void)dealloc {
    [_gateway close];
    close(_peer);
}
@end

static Handsfree *ConnectedHandsfree(void) {
    Handsfree *handsfree = [Handsfree new];
    [handsfree ask:@"AT+CMER=3,0,0,1"];
    return handsfree;
}

static OfflineSession *HandsfreeSession(BOOL remote, Handsfree *handsfree) {
    OfflineSession *session = SuspendedSession(remote, 0);
    [session setValue:handsfree.gateway forKey:@"gateway"];
    return session;
}

static uint64_t SuspendedTicks(OfflineSession *session) {
    return [[session valueForKey:@"suspendedTicks"] unsignedLongLongValue];
}

static NSString *RunFor(OfflineSession *session, Handsfree *handsfree, double from, double to) {
    uint64_t suspended = SuspendedTicks(session);
    for (double at = from; at < to; at += kTickSeconds) [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
    return [handsfree received];
}

static void TestKeepAwakeSchedule(void) {
    printf("keep a suspended headset awake\n");
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BBLogSetSink(^(NSString *line) { [lines addObject:line]; });
    for (int remote = 0; remote < 2; remote++) {
        Handsfree *handsfree = ConnectedHandsfree();
        OfflineSession *session = HandsfreeSession(remote, handsfree);
        uint64_t suspended = SuspendedTicks(session);
        for (int round = 0; round < 2; round++) {
            [lines removeAllObjects];
            int messages = 0;
            double last = 0, longest = 0;
            for (double at = 0; at < 960; at += kTickSeconds) {
                [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
                if ([handsfree received].length) {
                    messages++;
                    longest = MAX(longest, at - last);
                    last = at;
                }
            }
            longest = MAX(longest, 900 - last);
            Check(messages > 0 && messages <= 45 && longest < 30 && last < 900,
                  @"suspended by %@, suspension %d: %d messages, longest gap %.1f s, last at %.1f s",
                  remote ? @"the headphones" : @"silence", round + 1, messages, longest, last);
            Check(lines.count == 2, @"one log line at the start and one at the end (%lu)", (unsigned long)lines.count);
            suspended += BBSecondsToTicks(1000);
            [session setValue:@(suspended) forKey:@"suspendedTicks"];
        }
    }
    BBLogSetSink(nil);

    Handsfree *handsfree = ConnectedHandsfree();
    OfflineSession *session = HandsfreeSession(NO, handsfree);
    BOOL first = RunFor(session, handsfree, 0, 21).length > 0;
    [session setValue:@(SuspendedTicks(session) + BBSecondsToTicks(35)) forKey:@"suspendedTicks"];
    BOOL early = RunFor(session, handsfree, 0, 19.5).length > 0;
    Check(first && !early && RunFor(session, handsfree, 19.5, 21).length, @"a second suspension starts its own 20 s");
}

static void TestKeepAwakeStates(void) {
    Handsfree *handsfree = ConnectedHandsfree();
    OfflineSession *session = HandsfreeSession(NO, handsfree);
    SetSuspendedFor(session, 20.5);
    [session idleTick];
    Check([handsfree received].length, @"the idle check sends the message");

    for (NSString *flag in @[@"stopping", @"commandInFlight"]) {
        session = HandsfreeSession(NO, handsfree);
        SetSuspendedFor(session, 20.5);
        [session setValue:@YES forKey:flag];
        [session idleTick];
        Check(![handsfree received].length, @"nothing is sent with %@", flag);
    }

    session = HandsfreeSession(NO, handsfree);
    [session setValue:@(kStreaming) forKey:@"state"];
    Check(!RunFor(session, handsfree, 0, 60).length, @"nothing is sent while streaming");
    [session setValue:@(kMediaReady) forKey:@"state"];
    [session setValue:@NO forKey:@"idleSuspended"];
    Check(!RunFor(session, handsfree, 0, 60).length, @"nothing is sent before the first START");
    [session setValue:@YES forKey:@"idleSuspended"];
    [session setValue:nil forKey:@"gateway"];
    Check(!RunFor(session, handsfree, 0, 60).length, @"nothing is sent without a hands-free channel");

    handsfree = [Handsfree new];
    session = HandsfreeSession(NO, handsfree);
    Check(!RunFor(session, handsfree, 0, 60).length, @"nothing is sent before the hands-free handshake");
    [handsfree ask:@"AT+CMER=3,0,0,1"];
    Check(RunFor(session, handsfree, 60, 60.3).length, @"a handshake during the suspension starts the messages");
}

static void TestKeepAwakeIndicators(void) {
    Handsfree *handsfree = ConnectedHandsfree();
    OfflineSession *session = HandsfreeSession(NO, handsfree);
    NSArray<NSString *> *names = [[handsfree ask:@"AT+CIND=?"] componentsSeparatedByString:@"(\""];
    NSUInteger battery = 0;
    for (NSUInteger i = 1; i < names.count; i++) {
        if ([names[i] hasPrefix:@"battchg"]) battery = i;
    }
    NSString *answer = [[handsfree ask:@"AT+CIND?"] componentsSeparatedByString:@"+CIND: "].lastObject;
    NSArray<NSString *> *values = [[answer componentsSeparatedByString:@"\r"].firstObject componentsSeparatedByString:@","];
    if (battery == 0 || values.count < battery) exit(2);
    NSString *expected = [NSString stringWithFormat:@"\r\n+CIEV: %lu,%@\r\n", (unsigned long)battery, values[battery - 1]];
    Check([RunFor(session, handsfree, 0, 21) isEqualToString:expected], @"the message repeats the battery value of the AT+CIND? answer");

    const struct { const char *command; BOOL sends; } steps[] = {
        { "AT+BIA=1,1,1,1,1,1,0", NO }, { "AT+BIA=1,1,1,1,1,1", NO }, { "AT+BIA=,,,,,,", NO }, { "AT+BIA=0,0,0,0,0,0,1", YES },
        { "AT+CMER=3,0,0,0", NO }, { "AT+CMER=3,0,0,1", YES }, { "AT+CMER=0", NO },
    };
    for (size_t i = 0; i < sizeof steps / sizeof steps[0]; i++) {
        NSString *reply = [handsfree ask:@(steps[i].command)];
        session = HandsfreeSession(NO, handsfree);
        BOOL sent = RunFor(session, handsfree, 0, 60).length > 0;
        Check([reply isEqualToString:@"\r\nOK\r\n"] && sent == steps[i].sends, @"%s: messages %@", steps[i].command, sent ? @"on" : @"off");
    }
}

static void TestKeepAwakeFailedSend(void) {
    Handsfree *handsfree = ConnectedHandsfree();
    OfflineSession *session = HandsfreeSession(NO, handsfree);
    char filler[4096] = {0};
    for (size_t size = sizeof filler; size > 0;) {
        if ([handsfree.socket sendBytes:filler length:size] < 0) size /= 2;
    }
    uint64_t suspended = SuspendedTicks(session);
    for (double at = 0; at < 22; at += kTickSeconds) [session keepAwakeAt:suspended + BBSecondsToTicks(at)];
    BOOL refused = ![[handsfree received] containsString:@"+CIEV"];
    BOOL suspendedStill = [[session valueForKey:@"state"] intValue] == kMediaReady && ![[session valueForKey:@"stopping"] boolValue];
    [session keepAwakeAt:suspended + BBSecondsToTicks(22.2)];
    Check(refused && suspendedStill && [[handsfree received] containsString:@"+CIEV"],
          @"a full channel leaves the stream alone and the next check sends the message");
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
        TestKeepAwakeIndicators();
        TestKeepAwakeFailedSend();
        printf("%s: %d failure%s\n", gFailures ? "FAILED" : "ALL PASSED", gFailures, gFailures == 1 ? "" : "s");
    }
    return gFailures ? 1 : 0;
}
