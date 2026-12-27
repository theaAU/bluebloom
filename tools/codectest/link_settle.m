#import "A2DPSource.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "ClassicXPC.h"
#import "VirtualDeviceProtocol.h"
#import <CoreWLAN/CoreWLAN.h>
#import <objc/runtime.h>
#include <mach-o/dyld.h>
#include <mach/mach_time.h>
#include <spawn.h>
#include <sys/socket.h>
#include <sys/wait.h>

enum { kPlugIn = 77, kCallInput = 78, kMusicOutput = 79, kAdaptiveSeid = 1, kSBCSeid = 2, kSecondSBCSeid = 3 };
static const double kFullWait = 1.8;
static const double kFullWaitMargin = 0.1;

static BOOL callInput;
static _Atomic BOOL silencePlaying;
static OSStatus silenceStart;
static NSMutableArray<NSNumber *> *delays;
static NSMutableArray<NSString *> *paths;
static int failures;

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                    UInt32 size, const void *qualifier, UInt32 *bytes, void *data) {
    if (object == kMusicOutput && address->mSelector == kAudioDevicePropertyDeviceIsRunning) {
        *(UInt32 *)data = silencePlaying;
        return noErr;
    }
    AudioObjectID found = kAudioObjectUnknown;
    if (address->mSelector == kAudioHardwarePropertyTranslateBundleIDToPlugIn) found = kPlugIn;
    else if (address->mSelector != kAudioHardwarePropertyTranslateUIDToDevice) return kAudioHardwareUnknownPropertyError;
    else if (callInput && CFEqual(*(CFStringRef *)qualifier, CFSTR("AA-BB-CC-DD-EE-01:input"))) found = kCallInput;
    *(AudioObjectID *)data = found;
    return noErr;
}

Boolean AudioObjectHasProperty(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    return object == kPlugIn && address->mSelector == kBBPropertyOutputLatencyMs;
}

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                    UInt32 size, const void *qualifier, UInt32 bytes, const void *data) {
    [delays addObject:(__bridge NSNumber *)*(CFNumberRef *)data];
    return noErr;
}

OSStatus AudioDeviceCreateIOProcID(AudioObjectID device, AudioDeviceIOProc proc, void *client, AudioDeviceIOProcID *procID) {
    *procID = proc;
    return device == kMusicOutput ? noErr : kAudioHardwareBadDeviceError;
}

OSStatus AudioDeviceStart(AudioObjectID device, AudioDeviceIOProcID procID) {
    silencePlaying = silenceStart == noErr;
    return silenceStart;
}

OSStatus AudioDeviceStop(AudioObjectID device, AudioDeviceIOProcID procID) {
    silencePlaying = NO;
    return noErr;
}

OSStatus AudioDeviceDestroyIOProcID(AudioObjectID device, AudioDeviceIOProcID procID) { return noErr; }

@interface A2DPSource (LinkSettleTest)
- (void)startRoundPagingAfter:(double)pageDelay;
- (void)raceTick;
- (void)handlePeerConnected:(NSUUID *)device;
- (void)waitForSystemConnection:(NSUInteger)generation;
- (void)sampleRateChanged:(double)rate;
@end

@interface Session : A2DPSource
@end

@implementation Session
- (BOOL)refreshBLEHIDCoexistence { return NO; }
- (BOOL)replaceCaptureSourceAtRate:(double)rate {
    [self setValue:nil forKey:@"systemAudio"];
    return YES;
}
@end

@interface Capture : NSObject
@property (weak) Session *source;
@property double deviceRate;
@property double sampleRate;
@property pid_t deviceExclusiveOwner;
@end

@implementation Capture
- (double)deviceSampleRate { return self.deviceRate; }
- (void)stop {}
- (BOOL)setDeviceSampleRate:(double)rate {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        self.deviceRate = rate;
        [self.source sampleRateChanged:rate];
    });
    return YES;
}
@end

@interface Attribute : NSObject
@property NSNumber *getNumberValue;
@end

@implementation Attribute
@end

@interface Headset : NSObject
@property BOOL isConnected;
@property NSString *addressString;
@property NSString *name;
@end

@implementation Headset
- (id)getServiceRecordForUUID:(id)uuid { return self; }
- (id)getAttributeDataElement:(BluetoothSDPServiceAttributeID)attribute {
    Attribute *value = [Attribute new];
    value.getNumberValue = @{@0x0205:@1, @0x0201:@0x19B5, @0x0202:@0x0030}[@(attribute)];
    return value;
}
@end

@interface Guard : NSObject
@property BOOL systemHasHeadphonesDevice;
@property BOOL systemHasHeadphonesMusicOutput;
@end

@implementation Guard
- (AudioObjectID)musicOutputDevice { return self.systemHasHeadphonesMusicOutput ? kMusicOutput : kAudioObjectUnknown; }
- (void)stop {}
@end

@interface Streamer : NSObject
@end

@implementation Streamer
- (void)start {}
- (void)pause {}
- (void)logTotals {}
@end

@interface Radio : NSObject
@property NSString *label;
@property BOOL ready;
@property int64_t linkState;
@property int pages;
@property (copy) ChannelOpenHandler opening;
@property (copy) RFCOMMOpenHandler openingRFCOMM;
@property (copy) dispatch_block_t cancelled;
@property (copy) dispatch_block_t requested;
@property (copy) void (^peerConnectedHandler)(NSUUID *);
@end

@implementation Radio
- (BOOL)openInFlight { return self.opening != nil; }
- (BOOL)rfcommInFlight { return self.openingRFCOMM != nil; }
- (int64_t)linkStateForAddress:(NSString *)address { return self.linkState; }
- (void)connectDevice:(NSUUID *)device { self.pages++; }
- (void)cancelConnection:(NSUUID *)device { if (self.cancelled) self.cancelled(); }
- (void)openChannel:(NSUUID *)device psm:(uint16_t)psm handler:(ChannelOpenHandler)handler {
    self.opening = handler;
    if (self.requested) dispatch_async(dispatch_get_main_queue(), self.requested);
}
- (void)openRFCOMM:(NSUUID *)device channel:(uint8_t)channel handler:(RFCOMMOpenHandler)handler { self.openingRFCOMM = handler; }
- (void)closeChannel:(NSUUID *)device psm:(uint16_t)psm {}
- (void)closeRFCOMM:(NSUUID *)device channel:(uint8_t)channel {}
- (void)invalidate {}
- (void)answer:(int)result fd:(int)fd {
    ChannelOpenHandler handler = self.opening;
    self.opening = nil;
    handler(result, 1, 895, fd);
}
- (void)answerRFCOMM:(int)result fd:(int)fd {
    RFCOMMOpenHandler handler = self.openingRFCOMM;
    self.openingRFCOMM = nil;
    handler(result, 666, 0, fd);
}
@end

static void Spin(double seconds) {
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

static BOOL Until(double limit, BOOL (^done)(void)) {
    uint64_t end = mach_absolute_time() + BBSecondsToTicks(limit);
    while (!done() && mach_absolute_time() < end) Spin(0.005);
    return done();
}

static void Check(BOOL ok, NSString *name) {
    printf("[%s] %s\n", ok ? "PASS" : "FAIL", name.UTF8String);
    if (!ok) failures++;
}

static void Need(BOOL ok, const char *step) {
    if (ok) return;
    printf("[FAIL] could not reach: %s\n", step);
    exit(1);
}

@interface Connect : NSObject
@property Session *source;
@property Radio *radio;
@property Radio *avrcp;
@property Radio *hfp;
@property Radio *media;
@property Guard *guard;
@property NSUUID *uuid;
@property L2CAPSocket *signalPeer;
@property L2CAPSocket *avrcpPeer;
@property L2CAPSocket *hfpPeer;
@property NSData *heldReply;
@property BOOL holdCapabilities;
@property BOOL staysPublished;
@property uint8_t refusedSignal;
@property NSData *refusal;
@property int mediaRefusals;
@property BOOL mediaUnanswered;
@property int secondSBC;
@property int hfpFeatures;
@property NSMutableDictionary<NSNumber *, NSMutableArray<NSNumber *> *> *sent;
@end

@implementation Connect

static int Pair(L2CAPSocket *__strong *peer) {
    int fds[2];
    Need(socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0, "socketpair");
    *peer = [[L2CAPSocket alloc] initWithFD:fds[1] outMTU:895];
    return fds[0];
}

static Radio *Ready(NSString *label) {
    Radio *radio = [Radio new];
    radio.label = label;
    radio.ready = YES;
    return radio;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    delays = [NSMutableArray array];
    paths = [NSMutableArray array];
    callInput = YES;
    _sent = [NSMutableDictionary dictionary];
    _uuid = [NSUUID UUID];
    _hfpFeatures = 959;
    _guard = [Guard new];
    _radio = Ready(@"race");
    _avrcp = Ready(@"avrcp");
    _hfp = Ready(@"hfp");
    _media = Ready(@"media");
    __weak Connect *weakSelf = self;
    _media.requested = ^{ [weakSelf mediaRequested]; };
    _radio.cancelled = ^{
        callInput = NO;
        weakSelf.guard.systemHasHeadphonesMusicOutput = NO;
        weakSelf.guard.systemHasHeadphonesDevice = weakSelf.staysPublished;
    };
    _source = [[Session alloc] initWithDevice:(id)[Headset new] mode:SourceModePlay rate:48000 file:nil seconds:0 systemAudio:NO];
    _source.useVirtualDevice = YES;
    _source.terminationHandler = ^(int code) {};
    CodecOptions *options = [CodecOptions new];
    options.preferredCodec = @"aptx-adaptive";
    options.presets = @{options.preferredCodec:@1};
    options.priority = @[CodecIDSBC];
    _source.options = options;
    NSDictionary *fields = @{@"raceSessions":[@[_radio] mutableCopy], @"avrcpSession":_avrcp, @"handsfreeSession":_hfp, @"mediaSession":_media,
                             @"audioGuard":_guard, @"uuid":_uuid, @"address":@"aa:bb:cc:dd:ee:01", @"handsfreeChannel":@12,
                             @"handsfreeRefusals":[NSMutableDictionary dictionary], @"streamer":[Streamer new]};
    for (NSString *key in fields) [_source setValue:fields[key] forKey:key];
    return self;
}

- (void)mediaRequested {
    if (_mediaUnanswered) return;
    if (_mediaRefusals > 0) {
        _mediaRefusals--;
        [_media answer:454 fd:-1];
        return;
    }
    L2CAPSocket *peer = nil;
    int fd = Pair(&peer);
    objc_setAssociatedObject(self, @selector(mediaRequested), peer, OBJC_ASSOCIATION_RETAIN);
    [_media answer:0 fd:fd];
}

- (double)sinceGrab {
    return BBTicksToSeconds(mach_absolute_time() - [[_source valueForKey:@"linkTicks"] unsignedLongLongValue]);
}

- (NSUInteger)count:(uint8_t)signal { return _sent[@(signal)].count; }
- (double)time:(uint8_t)signal at:(NSUInteger)index { return _sent[@(signal)].count > index ? _sent[@(signal)][index].doubleValue : -1; }

- (void)command:(NSData *)packet {
    const uint8_t *bytes = packet.bytes;
    uint8_t signal = bytes[1] & 0x3F;
    if (!_sent[@(signal)]) _sent[@(signal)] = [NSMutableArray array];
    [_sent[@(signal)] addObject:@([self sinceGrab])];
    NSMutableData *body = [NSMutableData data];
    uint8_t type = kMsgAccept;
    if (signal == kSigDiscover) {
        for (uint8_t seid = kAdaptiveSeid; seid <= kSBCSeid + _secondSBC; seid++) {
            uint8_t endpoint[] = { seid << 2, kMediaAudio << 4 | kSepSink << 3 };
            [body appendBytes:endpoint length:sizeof(endpoint)];
        }
    } else if (signal == kSigGetAllCapabilities) {
        NSData *element = [A2DPCodec codecWithID:bytes[2] >> 2 == kAdaptiveSeid ? @"aptx-adaptive" : CodecIDSBC].fullCapabilityElement;
        uint8_t head[] = { kCatMediaTransport, 0, kCatMediaCodec, (uint8_t)element.length };
        uint8_t delay[] = { kCatDelayReporting, 0 };
        [body appendBytes:head length:sizeof(head)];
        [body appendData:element];
        [body appendBytes:delay length:sizeof(delay)];
    } else if (signal == _refusedSignal) {
        _refusedSignal = 0;
        type = kMsgReject;
        [body appendData:_refusal];
    }
    uint8_t head[] = { (uint8_t)((bytes[0] & 0xF0) | type), signal };
    NSMutableData *reply = [NSMutableData dataWithBytes:head length:sizeof(head)];
    [reply appendData:body];
    if (_holdCapabilities && signal == kSigGetAllCapabilities && bytes[2] >> 2 == kSBCSeid + _secondSBC) {
        _heldReply = reply;
        return;
    }
    [_signalPeer send:reply];
}

- (void)beginManual {
    [_source startRoundPagingAfter:0];
    _radio.linkState = 2;
    [_source handlePeerConnected:_uuid];
    Need(Until(1, ^BOOL { return [[self.source valueForKey:@"systemLinkTicks"] unsignedLongLongValue] != 0; }), "link up");
    [_source handlePeerConnected:_uuid];
    [_source handlePeerConnected:_uuid];
}

- (void)takeOver {
    [self beginManual];
    _guard.systemHasHeadphonesDevice = _guard.systemHasHeadphonesMusicOutput = YES;
    [self awaitTakeover];
}

- (void)takeOverAfterHeadphonesConnect {
    _source.waitForLink = YES;
    [_source startRoundPagingAfter:-1];
    [_source raceTick];
    _radio.linkState = 2;
    [_source handlePeerConnected:_uuid];
    Need(Until(1, ^BOOL { return [[self.source valueForKey:@"systemLinkTicks"] unsignedLongLongValue] != 0; }), "link up");
    _guard.systemHasHeadphonesDevice = _guard.systemHasHeadphonesMusicOutput = YES;
    [self awaitTakeover];
}

- (void)awaitTakeover {
    Need(Until(3, ^BOOL { return [[self.source valueForKey:@"inPlace"] boolValue]; }), "taken over in place");
}

- (void)grabSignal {
    [_source raceTick];
    Need(_radio.openInFlight, "signaling request");
    L2CAPSocket *peer = nil;
    int fd = Pair(&peer);
    _signalPeer = peer;
    __weak Connect *weakSelf = self;
    peer.packetHandler = ^(NSData *packet) { [weakSelf command:packet]; };
    [_radio answer:0 fd:fd];
}

- (void)leave:(double)seconds {
    [_source setValue:@(mach_absolute_time() - BBSecondsToTicks(kFullWait - seconds)) forKey:@"linkTicks"];
}

- (void)openAVRCP {
    [_source raceTick];
    Need(_avrcp.openInFlight, "AVRCP request");
    L2CAPSocket *peer = nil;
    int fd = Pair(&peer);
    _avrcpPeer = peer;
    [_avrcp answer:0 fd:fd];
}

- (void)answerAVRCP:(uint8_t)event {
    uint8_t answer[] = { 0x02, 0x11, 0x0E, 0x0C, 0x48, 0x00, 0x00, 0x19, 0x58, 0x10, 0x00, 0x00, 0x03, 0x03, 0x01, event };
    [_avrcpPeer send:[NSData dataWithBytes:answer length:sizeof(answer)]];
}

- (void)openHFP {
    [_source raceTick];
    Need(_hfp.rfcommInFlight, "HFP request");
    L2CAPSocket *peer = nil;
    int fd = Pair(&peer);
    _hfpPeer = peer;
    [_hfp answerRFCOMM:0 fd:fd];
    [self at:[NSString stringWithFormat:@"+BRSF=%d", _hfpFeatures]];
}

- (void)send:(NSString *)command {
    [_hfpPeer send:[[NSString stringWithFormat:@"AT%@\r", command] dataUsingEncoding:NSASCIIStringEncoding]];
}

- (void)at:(NSString *)command {
    [self send:command];
    Spin(0.02);
}

- (void)finishHFP {
    for (NSString *command in @[@"+CMER=3,0,0,1", @"+BIND=1,2", @"+BIND=?"]) [self at:command];
    [self send:@"+BIND?"];
}

- (void)capture:(double)rate {
    Capture *capture = [Capture new];
    capture.source = _source;
    capture.deviceRate = rate;
    capture.sampleRate = rate;
    _source.desiredSampleRate = 48000;
    [_source setValue:capture forKey:@"systemAudio"];
}

- (void)settle {
    Need(Until(1, ^BOOL { return [[self.source valueForKey:@"remoteCodecs"] count] > 0; }), "capabilities read");
    Spin(0.03);
}

- (void)releaseCapabilities {
    Need(Until(1, ^BOOL { return self.heldReply != nil; }), "last capability question");
    [_signalPeer send:_heldReply];
    [self settle];
}

- (void)allButHandshake:(double)seconds {
    _holdCapabilities = YES;
    [self grabSignal];
    [self leave:seconds];
    [self openAVRCP];
    [self openHFP];
    [self answerAVRCP:0x0D];
    [self releaseCapabilities];
}

- (BOOL)streams {
    return Until(4, ^BOOL { return [[self.source valueForKey:@"streamedOnce"] boolValue]; });
}

- (void)end {
    [_source stopWithReason:@"done" exitCode:0];
    Spin(0.02);
}
@end

static NSString *Path(void) {
    return paths.count == 1 ? paths[0] : [NSString stringWithFormat:@"%lu paths: %@", (unsigned long)paths.count, paths];
}

static BOOL RightAfterFullWait(double seconds) {
    return seconds >= kFullWait && seconds < kFullWait + kFullWaitMargin;
}

static void ExpectFull(Connect *connect, NSString *name, NSString *missing) {
    BOOL streams = [connect streams];
    double configured = [connect time:kSigSetConfiguration at:0];
    Check(streams && [connect count:kSigSetConfiguration] == 1 && RightAfterFullWait(configured) && [Path() containsString:@"full wait"] && [Path() containsString:missing],
          [NSString stringWithFormat:@"%@: configured once at %.2f s (%@)", name, configured, Path()]);
    [connect end];
}

static void ExpectEarly(Connect *connect, NSString *name) {
    BOOL streams = [connect streams];
    double configured = [connect time:kSigSetConfiguration at:0];
    Spin(kFullWait - [connect sinceGrab] + 0.1);
    Check(streams && [connect count:kSigSetConfiguration] == 1 && configured < kFullWait && [Path() containsString:@"early"],
          [NSString stringWithFormat:@"%@: configured once at %.2f s (%@)", name, configured, Path()]);
}

static void LoggedConnect(void) {
    Connect *connect = [Connect new];
    [connect takeOver];
    [connect allButHandshake:1.1];
    BOOL waiting = [connect count:kSigSetConfiguration] == 0 && [delays isEqual:@[@87]];
    for (NSString *command in @[@"+CMER=3,0,0,1", @"+BIND=1,2", @"+BIND=?"]) [connect at:command];
    waiting = waiting && [connect count:kSigSetConfiguration] == 0;
    Check(waiting, @"nothing is configured while the HF indicators are still being exchanged");
    [connect at:@"+BIND?"];
    ExpectEarly(connect, @"2026-12-24 15:41 with its three device-connected events");
    Check(waiting && [delays isEqual:@[@87]], @"the expected delay is requested once, when capabilities are read");
    [connect end];
}

static void WithoutIndicators(void) {
    Connect *connect = [Connect new];
    connect.hfpFeatures = 959 & ~256;
    [connect takeOver];
    [connect allButHandshake:0.8];
    [connect at:@"+CMER=3,0,0,1"];
    ExpectEarly(connect, @"headset without HF indicators, AT+CMER last");
    [connect end];
}

static void LastEvents(void) {
    Connect *connect = [Connect new];
    [connect takeOver];
    connect.holdCapabilities = YES;
    [connect grabSignal];
    [connect leave:0.8];
    [connect openAVRCP];
    [connect openHFP];
    [connect finishHFP];
    [connect answerAVRCP:0x0D];
    Spin(0.03);
    BOOL held = [connect count:kSigSetConfiguration] == 0;
    [connect releaseCapabilities];
    ExpectEarly(connect, @"capabilities last");
    Check(held && [delays isEqual:@[@87]], @"and the delay request still goes out");
    [connect end];

    connect = [Connect new];
    [connect takeOver];
    [connect grabSignal];
    [connect leave:0.8];
    [connect openAVRCP];
    [connect openHFP];
    [connect finishHFP];
    [connect settle];
    held = [connect count:kSigSetConfiguration] == 0;
    [connect answerAVRCP:0x0D];
    ExpectEarly(connect, @"AVRCP answer last");
    Check(held, @"and nothing was configured before it");
    [connect end];
}

static void Missing(NSString *name, NSString *missing, void (^before)(Connect *), void (^after)(Connect *)) {
    Connect *connect = [Connect new];
    if ([missing isEqual:@"sample rate"]) [connect capture:44100];
    if (before) before(connect);
    else [connect takeOver];
    [connect allButHandshake:0.4];
    if (after) after(connect);
    [connect finishHFP];
    ExpectFull(connect, name, missing);
}

static void MissingConditions(void) {
    Missing(@"no music output", @"music output", ^(Connect *connect) {
        [connect beginManual];
        connect.guard.systemHasHeadphonesDevice = YES;
        [connect.source setValue:@(mach_absolute_time() - BBSecondsToTicks(9)) forKey:@"systemLinkTicks"];
        [connect awaitTakeover];
    }, nil);
    Missing(@"macOS already had the audio", @"settle", ^(Connect *connect) {
        connect.radio.linkState = 2;
        connect.guard.systemHasHeadphonesDevice = connect.guard.systemHasHeadphonesMusicOutput = YES;
        [connect.source startRoundPagingAfter:0];
        [connect awaitTakeover];
    }, nil);
    Missing(@"sample rate change needed, AVRCP lost", @"sample rate", nil, ^(Connect *connect) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [connect.avrcpPeer close]; });
    });
    Missing(@"no call device", @"call device", ^(Connect *connect) {
        callInput = NO;
        [connect takeOver];
    }, nil);
    Missing(@"macOS's devices stay for the whole 0.8 s", @"not seen to go", ^(Connect *connect) {
        connect.staysPublished = YES;
        [connect takeOver];
        connect.guard.systemHasHeadphonesDevice = NO;
    }, nil);
    Missing(@"first signaling request refused", @"signaling request", ^(Connect *connect) {
        [connect takeOver];
        [connect.source raceTick];
        [connect.radio answer:454 fd:-1];
    }, nil);
    Missing(@"signaling request in flight", @"in flight", nil, ^(Connect *connect) {
        Radio *other = Ready(@"other");
        other.opening = ^(int result, uint16_t cid, uint16_t mtu, int fd) {};
        [[connect.source valueForKey:@"raceSessions"] addObject:other];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ other.opening = nil; });
    });
    Missing(@"link not up", @"link state", nil, ^(Connect *connect) { connect.radio.linkState = 1; });
    Missing(@"macOS has a device again", @"audio device again", nil, ^(Connect *connect) { connect.guard.systemHasHeadphonesDevice = YES; });
}

static void HeadphonesConnectByThemselves(void) {
    Connect *connect = [Connect new];
    [connect takeOverAfterHeadphonesConnect];
    [connect allButHandshake:0.4];
    BOOL waiting = [connect count:kSigSetConfiguration] == 0;
    [connect finishHFP];
    ExpectEarly(connect, @"headphones that connected by themselves, taken over in place");
    Check(waiting, @"and nothing was configured before the HFP handshake finished");
    [connect end];
}

static void MissingChannels(void) {
    for (NSString *step in @[@"AVRCP refused", @"AVRCP unanswered", @"no absolute volume", @"HFP refused", @"HFP handshake unfinished", @"HFP without AT+BIND?"]) {
        Connect *connect = [Connect new];
        [connect takeOver];
        [connect grabSignal];
        [connect leave:0.4];
        BOOL refusedAVRCP = [step isEqual:@"AVRCP refused"], refusedHFP = [step isEqual:@"HFP refused"];
        if (refusedAVRCP) {
            [connect.source raceTick];
            [connect.avrcp answer:454 fd:-1];
        } else {
            [connect openAVRCP];
            if ([step isEqual:@"no absolute volume"]) [connect answerAVRCP:0x01];
            else if (![step isEqual:@"AVRCP unanswered"]) [connect answerAVRCP:0x0D];
        }
        if (refusedHFP) {
            if (!connect.hfp.rfcommInFlight) [connect.source raceTick];
            [connect.hfp answerRFCOMM:913 fd:-1];
        } else {
            if (connect.hfp.rfcommInFlight) [connect.hfp answerRFCOMM:913 fd:-1];
            [connect.avrcp setReady:NO];
            [connect openHFP];
            if ([step isEqual:@"HFP without AT+BIND?"]) {
                for (NSString *command in @[@"+CMER=3,0,0,1", @"+BIND=1,2", @"+BIND=?"]) [connect at:command];
            } else if (![step isEqual:@"HFP handshake unfinished"]) {
                [connect finishHFP];
            }
        }
        ExpectFull(connect, step, [step hasPrefix:@"HFP"] ? @"HFP" : @"AVRCP");
    }
}

static void LostChannels(void) {
    for (NSString *channel in @[@"AVRCP", @"HFP"]) {
        Connect *connect = [Connect new];
        [connect takeOver];
        [connect allButHandshake:0.5];
        BOOL avrcp = [channel isEqual:@"AVRCP"];
        [avrcp ? connect.avrcpPeer : connect.hfpPeer close];
        Spin(0.03);
        if (avrcp) {
            [connect openAVRCP];
            [connect answerAVRCP:0x0D];
        } else {
            [connect openHFP];
        }
        [connect finishHFP];
        ExpectFull(connect, [channel stringByAppendingString:@" lost and grabbed again"], @"was lost");
    }
}

static void OtherLinks(void) {
    Connect *connect = [Connect new];
    connect.source.waitForLink = connect.source.skipPassiveWarmup = YES;
    [connect.source startRoundPagingAfter:-1];
    [connect.source raceTick];
    connect.radio.linkState = 2;
    [connect.radio answer:454 fd:-1];
    [connect allButHandshake:0.4];
    [connect finishHFP];
    ExpectFull(connect, @"headset-started connect after a failed takeover", @"not taken over");

    connect = [Connect new];
    connect.radio.linkState = 1;
    [connect.source setValue:@1 forKey:@"round"];
    [connect.source startRoundPagingAfter:0];
    connect.radio.linkState = 2;
    [connect.source handlePeerConnected:connect.uuid];
    [connect allButHandshake:0.4];
    [connect finishHFP];
    ExpectFull(connect, @"fresh link in a second round", @"not taken over");
}

static void TimerMeetsEvent(void) {
    Connect *connect = [Connect new];
    [connect takeOver];
    [connect allButHandshake:0.3];
    [connect finishHFP];
    usleep(500000);
    BOOL streams = [connect streams];
    Spin(0.2);
    Check(streams && [connect count:kSigSetConfiguration] == 1 && paths.count == 1, @"timer and last event due together: configured once");
    [connect end];
}

static void StoppedWhileWaiting(void) {
    for (NSNumber *code in @[@0, @(SourceExitRetryNow), @(SourceExitHandedToSystem)]) {
        Connect *connect = [Connect new];
        [connect takeOver];
        [connect allButHandshake:0.3];
        [connect finishHFP];
        [connect.source stopWithReason:@"stopped" exitCode:code.intValue];
        Spin(0.5);
        Check([connect count:kSigSetConfiguration] == 0 && paths.count == 0, [NSString stringWithFormat:@"stopped with code %@ while waiting: nothing configured", code]);
    }
}

static void StaysOff(NSString *name) {
    Connect *connect = [Connect new];
    [connect takeOver];
    [connect allButHandshake:0.4];
    [connect finishHFP];
    ExpectFull(connect, name, @"since the app started");
}

static void PreferSecondSBC(Connect *connect) {
    connect.secondSBC = 1;
    CodecOptions *options = [CodecOptions new];
    options.preferredCodec = CodecIDSBC;
    connect.source.options = options;
}

typedef struct {
    const char *name;
    uint8_t signal, retried;
    BOOL secondSBC;
    int mediaRefusals;
    uint8_t refusal[2];
    uint8_t length;
} Refusal;

static const Refusal kRefusals[] = {
    { "configuration refused, endpoint busy", kSigSetConfiguration, kSigSetConfiguration, NO, 0, { kCatMediaCodec, kErrBadState }, 2 },
    { "configuration refused, second endpoint", kSigSetConfiguration, kSigSetConfiguration, YES, 0, { kCatMediaCodec, kErrBadState }, 2 },
    { "configuration refused, next codec", kSigSetConfiguration, kSigSetConfiguration, NO, 0, { kCatMediaCodec, 0x29 }, 2 },
    { "OPEN refused, sent again", kSigOpen, kSigOpen, NO, 0, { kErrBadState }, 1 },
    { "OPEN refused, second endpoint", kSigOpen, kSigSetConfiguration, YES, 0, { kErrBadAcpSeid }, 1 },
    { "START refused, second endpoint", kSigStart, kSigSetConfiguration, YES, 0, { 0, kErrBadAcpSeid }, 2 },
    { "media channel refused", kSigOpen, kSigSetConfiguration, NO, 1, { 0 }, 0 },
};
enum { kRefusalCount = sizeof(kRefusals) / sizeof(kRefusals[0]) };

static void Refused(Refusal refusal) {
    Connect *connect = [Connect new];
    if (refusal.secondSBC) PreferSecondSBC(connect);
    if (refusal.length) {
        connect.refusedSignal = refusal.signal;
        connect.refusal = [NSData dataWithBytes:refusal.refusal length:refusal.length];
    }
    connect.mediaRefusals = refusal.mediaRefusals;
    [connect takeOver];
    [connect allButHandshake:1.1];
    [connect finishHFP];
    BOOL streams = [connect streams];
    double first = [connect time:refusal.signal at:0], second = [connect time:refusal.retried at:1];
    Check(streams && first > 0 && first < kFullWait && RightAfterFullWait(second) && [connect count:refusal.retried] == 2,
          [NSString stringWithFormat:@"%s at %.2f s: tried again once, at %.2f s", refusal.name, first, second]);
    [connect end];
    StaysOff(@"the connect after that refusal");
}

static void InOwnProcess(int index) {
    char path[4096];
    uint32_t size = sizeof(path);
    Need(_NSGetExecutablePath(path, &size) == 0, "own path");
    char argument[8];
    snprintf(argument, sizeof(argument), "%d", index);
    char *arguments[] = { path, argument, NULL };
    pid_t child;
    int status = 1;
    fflush(stdout);
    Need(posix_spawn(&child, path, NULL, NULL, arguments, NULL) == 0 && waitpid(child, &status, 0) == child, "own process");
    if (status) failures++;
}

static Capture *moved;

static BOOL Unprepared(id self, SEL command, NSString **error) {
    moved.deviceRate = 44100;
    return NO;
}

static void CodecFallsBackToAnotherRate(void) {
    Class codec = [[A2DPCodec codecWithID:@"aptx-adaptive"] class];
    Method method = class_getInstanceMethod(codec, @selector(prepareWithError:));
    if (!class_addMethod(codec, @selector(prepareWithError:), (IMP)Unprepared, method_getTypeEncoding(method))) {
        method_setImplementation(method, (IMP)Unprepared);
    }
    Connect *connect = [Connect new];
    [connect capture:48000];
    moved = [connect.source valueForKey:@"systemAudio"];
    [connect takeOver];
    [connect allButHandshake:0.8];
    [connect finishHFP];
    BOOL streams = [connect streams];
    double configured = [connect time:kSigSetConfiguration at:0];
    Check(streams && [Path() containsString:@"early"] && RightAfterFullWait(configured) && [connect count:kSigSetConfiguration] == 1,
          [NSString stringWithFormat:@"encoder missing and the next codec changes the rate: configured once at %.2f s", configured]);
    [connect end];
}

static void EndedBeforeStart(void) {
    Connect *connect = [Connect new];
    connect.mediaUnanswered = YES;
    [connect takeOver];
    [connect allButHandshake:1.1];
    [connect finishHFP];
    Need(Until(1, ^BOOL { return [connect count:kSigSetConfiguration] == 1; }), "early configuration");
    [connect.signalPeer close];
    Spin(0.03);
    BOOL ended = connect.source.ending && ![[connect.source valueForKey:@"streamedOnce"] boolValue];
    Check(ended, @"signaling lost after an early configuration ends the session");
    StaysOff(@"connect 1 after that");
    StaysOff(@"connect 2 after that");
}

static void TakenOverByDefault(void) {
    Connect *connect = [Connect new];
    dispatch_block_t macOSLeaves = connect.radio.cancelled;
    __block int cancels = 0;
    __block BOOL playing = NO;
    connect.radio.cancelled = ^{
        cancels++;
        playing = silencePlaying;
        macOSLeaves();
    };
    [connect takeOver];
    Check(cancels == 1 && playing && connect.source.takeover.warmup == ACLWarmupSucceeded && Until(1, ^BOOL { return !silencePlaying; }),
          [NSString stringWithFormat:@"by default macOS is forced off once, while silence plays, and the silence stops after (%@)", SourceTakeoverDescription(connect.source.takeover)]);
    [connect end];

    connect = [Connect new];
    silenceStart = kAudioHardwareNotRunningError;
    [connect takeOver];
    silenceStart = noErr;
    Check(connect.source.takeover.warmup == ACLWarmupFailed && !silencePlaying, @"silence that cannot start: taken over in place without it");
    [connect end];

    connect = [Connect new];
    __weak Connect *weakConnect = connect;
    macOSLeaves = connect.radio.cancelled;
    connect.radio.cancelled = ^{
        macOSLeaves();
        weakConnect.radio.linkState = 0;
    };
    [connect beginManual];
    connect.guard.systemHasHeadphonesDevice = connect.guard.systemHasHeadphonesMusicOutput = YES;
    int pages = connect.radio.pages;
    BOOL again = Until(4, ^BOOL { return connect.radio.pages > pages; });
    Check(again && connect.radio.pages == pages + 1 && connect.source.takeover.warmup == ACLWarmupFailed && !silencePlaying && !connect.source.ending,
          @"link lost during the takeover: silence stopped, headphones asked for again once");
    [connect end];
}

static id NoWiFi(id self, SEL command) { return nil; }

int main(int argc, char **argv) {
    @autoreleasepool {
        BBLogSetSink(^(NSString *line) {
            if ([line containsString:@"Configuring early"] || [line containsString:@"Configuring after the full wait"]) {
                [paths addObject:[line substringFromIndex:[line rangeOfString:@"Configuring"].location]];
            }
        });
        method_setImplementation(class_getClassMethod(CWWiFiClient.class, @selector(sharedWiFiClient)), (IMP)NoWiFi);
        if (argc > 1) {
            int index = atoi(argv[1]);
            if (index < kRefusalCount) Refused(kRefusals[index]);
            else CodecFallsBackToAnotherRate();
            return failures ? 1 : 0;
        }
        TakenOverByDefault();
        LoggedConnect();
        WithoutIndicators();
        LastEvents();
        MissingConditions();
        HeadphonesConnectByThemselves();
        MissingChannels();
        LostChannels();
        OtherLinks();
        TimerMeetsEvent();
        StoppedWhileWaiting();
        for (int i = 0; i <= kRefusalCount; i++) InOwnProcess(i);
        EndedBeforeStart();
    }
    return failures ? 1 : 0;
}
