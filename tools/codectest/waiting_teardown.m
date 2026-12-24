#import "A2DPSource.h"
#import "ClassicXPC.h"
#import "StreamController.h"
#import <objc/runtime.h>
#include <fcntl.h>
#include <mach/mach_time.h>

@interface A2DPSource (WaitingTeardownTest)
- (void)startRoundPagingAfter:(double)pageDelay;
- (void)restartRound:(NSString *)reason;
- (void)releaseLingeringLinkIfIdle:(uint64_t)now;
- (void)session:(ClassicSession *)session opened:(int)result cid:(uint16_t)cid mtu:(uint16_t)mtu fd:(int)fd;
- (void)avrcpOpened:(int)result mtu:(uint16_t)mtu fd:(int)fd;
- (void)handsfreeOpened:(int)result mtu:(uint16_t)mtu service:(uint16_t)service fd:(int)fd;
- (void)mediaOpened:(int)result cid:(uint16_t)cid mtu:(uint16_t)mtu fd:(int)fd;
@end

@interface Radio : NSObject
@property NSString *label;
@property BOOL openInFlight;
@property BOOL rfcommInFlight;
@property int64_t linkState;
@property int sent;
@property int invalidations;
@property (copy) void (^peerConnectedHandler)(NSUUID *);
@end

@implementation Radio
- (int64_t)linkStateForAddress:(NSString *)address { return self.linkState; }
- (void)connectDevice:(NSUUID *)device { self.sent++; }
- (void)cancelConnection:(NSUUID *)device { self.sent++; }
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm { self.sent++; }
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel { self.sent++; }
- (void)invalidate { self.invalidations++; }
@end

@interface Headset : NSObject
@property BOOL isConnected;
@property NSString *addressString;
@property NSString *name;
@end

@implementation Headset
@end

static int failures;

static void Check(BOOL ok, NSString *name) {
    printf("[%s] %s\n", ok ? "PASS" : "FAIL", name.UTF8String);
    if (!ok) failures++;
}

static void Drain(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
    if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, 2, false) != kCFRunLoopRunStopped) exit(2);
}

static A2DPSource *Waiting(Radio *radio, int *ends) {
    A2DPSource *source = [[A2DPSource alloc] initWithDevice:(id)[Headset new] mode:SourceModePlay rate:48000 file:nil seconds:0 systemAudio:NO];
    source.waitForLink = YES;
    source.terminationHandler = ^(int code) { (*ends)++; };
    [source setValue:[@[radio] mutableCopy] forKey:@"raceSessions"];
    [source setValue:[NSUUID UUID] forKey:@"uuid"];
    [source setValue:@"aa:bb:cc:dd:ee:01" forKey:@"address"];
    [source setValue:@YES forKey:@"wasConnected"];
    [source startRoundPagingAfter:-1];
    return source;
}

static void EndsAfter(NSString *name, BOOL keepsDelay, void (^use)(A2DPSource *source, Radio *radio)) {
    int ends = 0;
    int *count = &ends;
    Radio *radio = [Radio new];
    A2DPSource *source = Waiting(radio, count);
    if (use) use(source, radio);
    [source stopWithReason:@"connect requested" exitCode:SourceExitRetryNow];
    [source stopWithReason:@"again" exitCode:0];
    BOOL pending = ends == 0 && radio.invalidations == 0;
    Drain();
    BOOL ended = ends == 1 && radio.invalidations == 1;
    BOOL waited = ends == 0 && radio.invalidations == 0;
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.7, false);
    Check(pending && (keepsDelay ? waited : ended) && ends == 1 && radio.invalidations == 1,
          [NSString stringWithFormat:@"%@: %@, once", name, keepsDelay ? @"keeps the delay" : @"ends on the next turn"]);
}

static int Null(void) {
    return open("/dev/null", O_RDONLY);
}

static NSMutableArray<A2DPSource *> *started;

static void RecordStart(A2DPSource *self, SEL command) {
    [started addObject:self];
    [self setValue:[NSUUID UUID] forKey:@"uuid"];
    [self setValue:[@[[Radio new]] mutableCopy] forKey:@"raceSessions"];
    [self setValue:@YES forKey:@"wasConnected"];
}

static void ReplacedOnce(void) {
    Method start = class_getInstanceMethod(A2DPSource.class, @selector(start));
    IMP original = method_setImplementation(start, (IMP)RecordStart);
    started = [NSMutableArray array];
    StreamController *controller = [[StreamController alloc] initWithDevice:(id)[Headset new] virtualDevice:YES];
    [controller start];
    [controller connectNow];
    [controller connectNow];
    Drain();
    BOOL replaced = started.count == 2 && started[0].waitForLink && !started[1].waitForLink;
    [started[0] stopWithReason:@"late" exitCode:0];
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.7, false);
    Check(replaced && started.count == 2 && controller.isSessionActive, @"two presses replace the waiting session once and it leaves the new one alone");
    method_setImplementation(start, original);
}

int main(void) {
    @autoreleasepool {
        EndsAfter(@"nothing open", NO, nil);
        EndsAfter(@"signaling request in flight", YES, ^(A2DPSource *source, Radio *radio) { radio.openInFlight = YES; });
        for (NSString *key in @[@"mediaSession", @"avrcpSession", @"handsfreeSession"]) {
            EndsAfter([key stringByAppendingString:@" request in flight"], YES, ^(A2DPSource *source, Radio *radio) {
                Radio *other = [Radio new];
                other.openInFlight = other.rfcommInFlight = YES;
                [source setValue:other forKey:key];
            });
        }
        EndsAfter(@"late signaling channel closed", YES, ^(A2DPSource *source, Radio *radio) {
            [source setValue:@0 forKey:@"state"];
            [source session:(id)radio opened:0 cid:1 mtu:895 fd:Null()];
        });
        EndsAfter(@"AVRCP channel opened", YES, ^(A2DPSource *source, Radio *radio) { [source avrcpOpened:0 mtu:672 fd:Null()]; });
        EndsAfter(@"HFP channel opened", YES, ^(A2DPSource *source, Radio *radio) { [source handsfreeOpened:0 mtu:666 service:0 fd:Null()]; });
        EndsAfter(@"late media channel", YES, ^(A2DPSource *source, Radio *radio) { [source mediaOpened:0 cid:1 mtu:895 fd:Null()]; });
        EndsAfter(@"lingering link released", YES, ^(A2DPSource *source, Radio *radio) {
            source.releaseLingeringLink = YES;
            [source setValue:@1 forKey:@"lingerTicks"];
            [source releaseLingeringLinkIfIdle:mach_absolute_time()];
            if (radio.sent != 1) exit(2);
        });
        EndsAfter(@"connection requested", YES, ^(A2DPSource *source, Radio *radio) {
            [source setValue:@0 forKey:@"round"];
            [source startRoundPagingAfter:0];
            if (radio.sent != 1) exit(2);
        });
        ReplacedOnce();
    }
    return failures ? 1 : 0;
}
