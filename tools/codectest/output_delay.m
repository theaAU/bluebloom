#import "A2DPSource.h"
#import "A2DPProtocol.h"
#import "BBLog.h"
#import "VirtualDeviceProtocol.h"
#import <CoreWLAN/CoreWLAN.h>
#import <objc/runtime.h>
#include <mach/mach_time.h>

#define CHECK(condition) do { if (!(condition)) { fprintf(stderr, "line %d: %s\n", __LINE__, #condition); exit(1); } } while (0)

static BOOL legacy;
static BOOL denyNext;
static unsigned lookups;
static NSMutableArray<NSNumber *> *writes;
static CodecConfiguration *ll, *hq;

OSStatus AudioObjectGetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                     UInt32 size, const void *qualifier, UInt32 *bytes, void *data) {
    CHECK(object == kAudioObjectSystemObject && address->mSelector == kAudioHardwarePropertyTranslateBundleIDToPlugIn);
    CHECK(size == sizeof(CFStringRef) && CFEqual(*(CFStringRef *)qualifier, CFSTR(kBBPlugInBundleID)));
    CHECK(*bytes == sizeof(AudioObjectID));
    *(AudioObjectID *)data = 77;
    lookups++;
    return noErr;
}

Boolean AudioObjectHasProperty(AudioObjectID object, const AudioObjectPropertyAddress *address) {
    CHECK(object == 77 && address->mSelector == kBBPropertyOutputLatencyMs);
    return !legacy;
}

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                     UInt32 size, const void *qualifier, UInt32 bytes, const void *data) {
    CHECK(!legacy && object == 77 && address->mSelector == kBBPropertyOutputLatencyMs);
    CHECK(address->mScope == kAudioObjectPropertyScopeGlobal && address->mElement == kAudioObjectPropertyElementMain);
    CHECK(!size && !qualifier && bytes == sizeof(CFNumberRef));
    CFNumberRef value = *(CFNumberRef *)data;
    CHECK(CFGetTypeID(value) == CFNumberGetTypeID());
    [writes addObject:(__bridge NSNumber *)value];
    if (denyNext) {
        denyNext = NO;
        return kAudioHardwareUnspecifiedError;
    }
    return noErr;
}

@interface Device : NSObject
@property NSDictionary *attributes;
@end

@implementation Device
- (id)getServiceRecordForUUID:(id)uuid { return self; }
- (id)getAttributeDataElement:(BluetoothSDPServiceAttributeID)attribute {
    return self.attributes[@(attribute)];
}
@end

@interface Attribute : NSObject
@property NSNumber *getNumberValue;
@end

@implementation Attribute
@end

static Device *Identity(unsigned source, unsigned vendor, unsigned product) {
    Device *device = [Device new];
    Attribute *s = [Attribute new], *v = [Attribute new], *p = [Attribute new];
    s.getNumberValue = @(source);
    v.getNumberValue = @(vendor);
    p.getNumberValue = @(product);
    device.attributes = @{@0x0205:s, @0x0201:v, @0x0202:p};
    return device;
}

@interface Endpoint : NSObject
@property A2DPCodec *codec;
@property BOOL delayReporting;
@property uint8_t seid;
@end

@implementation Endpoint
@end

@interface Streamer : NSObject
@property BOOL reject;
@end

@implementation Streamer
- (void)start {}
- (void)pause {}
- (void)logTotals {}
- (BOOL)applyConfiguration:(id)configuration { return !self.reject; }
- (BOOL)replaceEncoderWith:(id)factory { return NO; }
@end

enum { kAdaptiveSeid = 1, kSBCSeid = 2, kSignalReady = 4 };

@interface Capture : NSObject
@property double deviceSampleRate;
@property double sampleRate;
@property pid_t deviceExclusiveOwner;
@end

@implementation Capture
- (void)stop {}
@end

@interface A2DPSource (Playback)
- (void)discover;
- (void)sendConfiguration:(CodecConfiguration *)configuration endpoint:(id)endpoint;
- (void)beginStreaming;
- (void)handleCommand:(uint8_t)signal label:(uint8_t)label payload:(const uint8_t *)payload length:(size_t)length;
- (BOOL)swapEncoderFor:(CodecConfiguration *)configuration reason:(NSString *)reason;
- (void)suspendStreamWithReason:(NSString *)reason;
- (void)stopWithReason:(NSString *)reason exitCode:(int)exitCode;
@end

@interface Session : A2DPSource
@property uint8_t label;
@property BOOL reporting;
@property uint8_t rejectedSeid;
@property unsigned configurations;
@end

@implementation Session
- (BOOL)refreshBLEHIDCoexistence { return NO; }
- (void)sendCommand:(uint8_t)signal payload:(const uint8_t *)payload length:(size_t)length
              reply:(void (^)(uint8_t, const uint8_t *, size_t))reply {
    if (signal == kSigDiscover) {
        uint8_t endpoints[] = { kAdaptiveSeid << 2, kMediaAudio << 4 | kSepSink << 3, kSBCSeid << 2, kMediaAudio << 4 | kSepSink << 3 };
        reply(kMsgAccept, endpoints, sizeof(endpoints));
        return;
    }
    if (signal == kSigGetAllCapabilities) {
        CodecID codec = payload[0] >> 2 == kAdaptiveSeid ? @"aptx-adaptive" : CodecIDSBC;
        NSData *element = [A2DPCodec codecWithID:codec].fullCapabilityElement;
        uint8_t head[] = { kCatMediaTransport, 0, kCatMediaCodec, (uint8_t)element.length };
        NSMutableData *capabilities = [NSMutableData dataWithBytes:head length:sizeof(head)];
        [capabilities appendData:element];
        uint8_t delay[] = { kCatDelayReporting, 0 };
        if (self.reporting) [capabilities appendBytes:delay length:sizeof(delay)];
        reply(kMsgAccept, capabilities.bytes, capabilities.length);
        return;
    }
    CHECK(signal == kSigSetConfiguration || signal == kSigSuspend);
    if (signal == kSigSetConfiguration) {
        self.configurations++;
        if (payload[0] >> 2 == self.rejectedSeid) {
            uint8_t rejection[] = { kCatMediaCodec, 0x29 };
            reply(kMsgReject, rejection, sizeof(rejection));
            return;
        }
    }
    reply(kMsgAccept, NULL, 0);
}
- (void)openWhenQuiet:(NSUInteger)polls {}
- (void)write:(NSData *)packet {
    CHECK(packet.length == 2 && ((const uint8_t *)packet.bytes)[1] == kSigDelayReport);
}
- (void)report:(unsigned)tenths {
    uint8_t payload[] = { 4, tenths >> 8, tenths };
    [self handleCommand:kSigDelayReport label:self.label++ % 16 payload:payload length:3];
}
@end

static Session *Configure(Device *device, CodecConfiguration *configuration, BOOL virtual, BOOL reporting) {
    lookups = 0;
    writes = [NSMutableArray array];
    Session *session = [[Session alloc] initWithDevice:(id)device mode:SourceModePlay rate:48000 file:nil seconds:0 systemAudio:NO];
    session.useVirtualDevice = virtual;
    session.terminationHandler = ^(int code) {};
    Endpoint *endpoint = [Endpoint new];
    endpoint.seid = 7;
    endpoint.codec = [A2DPCodec codecWithID:configuration.codec];
    endpoint.delayReporting = reporting;
    [session sendConfiguration:configuration endpoint:endpoint];
    [session setValue:[Streamer new] forKey:@"streamer"];
    return session;
}

static void Known(Device *device) {
    Session *session = Configure(device, ll, YES, YES);
    [session report:2000];
    CHECK(session.headsetDelayMs == 200);
    __block BOOL routed = NO;
    session.statusHandler = ^(LinkStatus status, double rate, int battery) {
        if (status == LinkStatusStreaming && !routed) {
            CHECK([writes isEqual:@[@87]]);
            routed = YES;
        }
    };
    [session beginStreaming];
    CHECK(routed);
    [session report:2000];
    [session report:2000];
    [session report:800];
    [session suspendStreamWithReason:@"pause"];
    [session report:2000];
    [session beginStreaming];
    for (int i = 0; i < 1000; i++) [session report:i % 2 ? 804 : 800];
    CHECK(lookups == 1 && writes.count == 1);
    Streamer *streamer = [session valueForKey:@"streamer"];
    streamer.reject = YES;
    CHECK(![session swapEncoderFor:hq reason:@"rejected"] && writes.count == 1);
    streamer.reject = NO;
    CHECK([session swapEncoderFor:hq reason:@"switch"]);
    CHECK(session.headsetDelayMs == 0 && writes.lastObject.intValue == 220);
    [session report:800];
    [session report:800];
    [session report:2000];
    [session suspendStreamWithReason:@"pause"];
    CHECK([session swapEncoderFor:ll reason:@"switch paused"]);
    [session beginStreaming];
    CHECK(!session.ending);
    [session stopWithReason:@"done" exitCode:0];
    CHECK(session.ending);
    CHECK(([writes isEqual:@[@87, @220, @87, @0]]));
    printf("Px7: %s\n", writes.description.UTF8String);
}

static void Reported(Device *device) {
    Session *session = Configure(device, ll, YES, YES);
    [session report:2000];
    [session beginStreaming];
    [session report:2000];
    [session report:0];
    [session report:65535];
    [session report:65535];
    [session report:1100];
    session.label--;
    [session report:1100];
    uint8_t wrong[] = { 8, 4, 76 };
    [session handleCommand:kSigDelayReport label:8 payload:wrong length:3];
    [session handleCommand:kSigDelayReport label:9 payload:wrong length:2];
    CHECK(writes.count == 0);
    [session report:1101];
    CHECK([writes isEqual:@[@117]]);
    [session report:2000];
    [session report:2000];
    [session suspendStreamWithReason:@"pause"];
    [session beginStreaming];
    CHECK(writes.count == 1);
    CHECK([session swapEncoderFor:hq reason:@"new profile"]);
    CHECK(session.headsetDelayMs == 0 && writes.count == 2 && writes.lastObject.intValue == 0);
    [session report:1100];
    [session report:1100];
    [session report:1500];
    CHECK(writes.count == 2);
    [session report:1500];
    [session stopWithReason:@"done" exitCode:0];
    CHECK(([writes isEqual:@[@117, @0, @170, @0]]));
    session = Configure(device, hq, YES, YES);
    [session beginStreaming];
    [session report:1500];
    [session suspendStreamWithReason:@"pause"];
    [session beginStreaming];
    [session report:1500];
    CHECK(lookups == 0);
    [session stopWithReason:@"done" exitCode:0];
}

static void Calibrated(Device *device) {
    Session *session = Configure(device, hq, YES, YES);
    CHECK([writes isEqual:@[@220]]);
    [session beginStreaming];
    [session report:800];
    [session report:800];
    [session report:2100];
    CHECK(writes.count == 1);
    [session report:2100];
    [session suspendStreamWithReason:@"pause"];
    [session beginStreaming];
    [session report:2000];
    [session report:2000];
    CHECK(([writes isEqual:@[@220, @230]]));
    [session stopWithReason:@"done" exitCode:0];
}

static void PreviousProfile(BOOL denied) {
    Session *session = Configure([Device new], ll, YES, YES);
    [session beginStreaming];
    [session report:1100];
    if (denied) {
        denyNext = YES;
        [session report:1100];
        CHECK([writes isEqual:@[@117]]);
    }
    CHECK([session swapEncoderFor:hq reason:@"profile change during playback"]);
    NSUInteger before = writes.count;
    [session report:1100];
    [session report:1100];
    CHECK(writes.count == before);
    [session report:1500];
    [session report:1500];
    CHECK(writes.count == before + 1 && writes.lastObject.intValue == 170);
    [session stopWithReason:@"done" exitCode:0];
}

static Session *DeniedSwitch(Device *device) {
    Session *session = Configure(device, ll, YES, YES);
    [session beginStreaming];
    denyNext = YES;
    CHECK([session swapEncoderFor:hq reason:@"host refusal"]);
    CHECK(!denyNext && ([writes isEqual:@[@87, @220]]));
    return session;
}

static void FailedRequests(Device *device, CodecConfiguration *unsupported) {
    denyNext = YES;
    Session *session = Configure(device, ll, YES, YES);
    [session beginStreaming];
    [session stopWithReason:@"no claim" exitCode:0];
    CHECK(!denyNext && [writes isEqual:@[@87]]);

    session = DeniedSwitch(device);
    CHECK([session swapEncoderFor:ll reason:@"back to LL"]);
    CHECK(([writes isEqual:@[@87, @220, @87]]));
    denyNext = YES;
    [session stopWithReason:@"done" exitCode:0];
    CHECK(!denyNext && writes.count == 4 && writes.lastObject.intValue == 0);

    session = DeniedSwitch(device);
    [session stopWithReason:@"stop after refusal" exitCode:0];
    CHECK(([writes isEqual:@[@87, @220, @0]]));

    Endpoint *endpoint = [Endpoint new];
    endpoint.seid = 8;
    endpoint.codec = [A2DPCodec codecWithID:unsupported.codec];
    endpoint.delayReporting = YES;
    for (int refuseRelease = 0; refuseRelease <= 1; refuseRelease++) {
        session = DeniedSwitch(device);
        denyNext = refuseRelease;
        [session sendConfiguration:unsupported endpoint:endpoint];
        CHECK(!denyNext && ([writes isEqual:@[@87, @220, @0]]));
        [session beginStreaming];
        CHECK(writes.count == 3);
        [session stopWithReason:@"stop after SBC" exitCode:0];
        CHECK(writes.count == 3 + refuseRelease && writes.lastObject.intValue == 0);
    }
}

static void Fallback(Device *known, CodecConfiguration *configuration, BOOL virtual, BOOL negotiated) {
    Session *session = Configure(known, configuration, virtual, negotiated);
    [session beginStreaming];
    [session report:800];
    [session report:800];
    [session stopWithReason:@"done" exitCode:0];
    CHECK(writes.count == 0 && (legacy ? lookups > 0 : lookups == 0));
}

static CodecOptions *Preset(NSInteger preset) {
    CodecOptions *options = [CodecOptions new];
    options.preferredCodec = @"aptx-adaptive";
    options.presets = @{options.preferredCodec:@(preset)};
    return options;
}

static Session *Link(Device *device, BOOL virtual, BOOL reporting) {
    lookups = 0;
    writes = [NSMutableArray array];
    Session *session = [[Session alloc] initWithDevice:(id)device mode:SourceModePlay rate:48000 file:nil seconds:0 systemAudio:NO];
    session.useVirtualDevice = virtual;
    session.reporting = reporting;
    session.options = Preset(1);
    session.terminationHandler = ^(int code) {};
    [session setValue:[Streamer new] forKey:@"streamer"];
    [session setValue:@(kSignalReady) forKey:@"state"];
    [session setValue:@(mach_absolute_time() - BBSecondsToTicks(1.6)) forKey:@"linkTicks"];
    return session;
}

static void PassIdle(Session *session) {
    CHECK(session.configurations == 0);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.4, false);
}

static void EndWith(Session *session, NSArray<NSNumber *> *expected) {
    [session beginStreaming];
    CHECK([writes isEqual:expected]);
    [session stopWithReason:@"done" exitCode:0];
    CHECK([writes isEqual:(expected.lastObject.intValue ? [expected arrayByAddingObject:@0] : expected)]);
}

static void EarlyGuessHolds(Device *known) {
    Session *session = Link(known, YES, YES);
    [session discover];
    CHECK([writes isEqual:@[@87]]);
    CHECK(session.headsetDelayMs == 0 && !session.configuration && !session.fallbackCodec);
    PassIdle(session);
    CHECK(session.configurations == 1);
    [session beginStreaming];
    [session report:900];
    [session report:900];
    CHECK(([writes isEqual:@[@87, @97]]));
    [session stopWithReason:@"done" exitCode:0];
    CHECK(([writes isEqual:@[@87, @97, @0]]));

    session = Link(known, YES, YES);
    denyNext = YES;
    [session discover];
    CHECK(!denyNext && [writes isEqual:@[@87]]);
    PassIdle(session);
    EndWith(session, @[@87, @87]);
}

static void EarlyGuessCorrected(Device *known) {
    Session *session = Link(known, YES, YES);
    [session discover];
    [session updateOptions:Preset(0)];
    CHECK([writes isEqual:@[@87]]);
    PassIdle(session);
    EndWith(session, @[@87, @220]);

    session = Link(known, YES, YES);
    session.rejectedSeid = kAdaptiveSeid;
    CodecOptions *options = Preset(1);
    options.priority = @[CodecIDSBC];
    session.options = options;
    [session discover];
    CHECK([writes isEqual:@[@87]]);
    PassIdle(session);
    CHECK(session.configurations == 2 && [session.fallbackCodec isEqual:@"aptx-adaptive"]);
    EndWith(session, @[@87, @0]);
}

static void EarlyClaimReleased(Device *known) {
    for (NSNumber *code in @[@0, @5, @(SourceExitHandedToSystem)]) {
        Session *session = Link(known, YES, YES);
        [session discover];
        CHECK([writes isEqual:@[@87]]);
        [session stopWithReason:@"stopped while idling" exitCode:code.intValue];
        CHECK(([writes isEqual:@[@87, @0]]));
        PassIdle(session);
        CHECK(session.configurations == 0 && writes.count == 2);
    }
}

static void NoEarlyClaim(Device *device, BOOL virtual, BOOL reporting) {
    Session *session = Link(device, virtual, reporting);
    [session discover];
    CHECK(writes.count == 0 && lookups == 0);
    PassIdle(session);
    CHECK(session.configurations == 1);
    EndWith(session, @[]);
}

static void EarlyRequestWaitsForDeviceRate(Device *known) {
    Session *session = Link(known, YES, YES);
    session.desiredSampleRate = 48000;
    Capture *capture = [Capture new];
    capture.deviceSampleRate = capture.sampleRate = 44100;
    [session setValue:capture forKey:@"systemAudio"];
    [session discover];
    CHECK(writes.count == 0);
    capture.deviceSampleRate = capture.sampleRate = 48000;
    PassIdle(session);
    CHECK(session.configurations == 1 && [writes isEqual:@[@87]]);
    [session stopWithReason:@"done" exitCode:0];
    CHECK(([writes isEqual:@[@87, @0]]));
}

static void NoIdleRequestsOnce(Device *known) {
    Session *session = Link(known, YES, YES);
    [session setValue:@0 forKey:@"linkTicks"];
    [session discover];
    CHECK(session.configurations == 1);
    EndWith(session, @[@87]);
}

static id NoWiFi(id self, SEL cmd) { return nil; }

int main(void) {
    @autoreleasepool {
        BBLogSetSink(^(NSString *line) {});
        Method wifi = class_getClassMethod(CWWiFiClient.class, @selector(sharedWiFiClient));
        IMP original = method_setImplementation(wifi, (IMP)NoWiFi);
        A2DPCodec *adaptive = [A2DPCodec codecWithID:@"aptx-adaptive"];
        CodecOptions *options = [CodecOptions new];
        options.preferredCodec = adaptive.identifier;
        hq = [adaptive configurationForCapability:adaptive.fullCapabilityElement sampleRate:48000 options:options];
        options.presets = @{adaptive.identifier:@1};
        ll = [adaptive configurationForCapability:adaptive.fullCapabilityElement sampleRate:48000 options:options];
        Device *known = Identity(1, 0x19B5, 0x0030);
        EarlyGuessHolds(known);
        EarlyGuessCorrected(known);
        EarlyClaimReleased(known);
        NoEarlyClaim([Device new], YES, YES);
        NoEarlyClaim(known, NO, YES);
        NoEarlyClaim(known, YES, NO);
        EarlyRequestWaitsForDeviceRate(known);
        NoIdleRequestsOnce(known);
        Known(known);
        Calibrated(known);
        PreviousProfile(YES);
        PreviousProfile(NO);
        Reported(Identity(2, 0x19B5, 0x0030));
        Reported(Identity(1, 0x19B5, 0x0031));
        Reported(Identity(1, 0x119B5, 0x0030));
        Reported([Device new]);
        Fallback(known, ll, NO, YES);
        Fallback(known, ll, YES, NO);
        A2DPCodec *sbc = [A2DPCodec codecWithID:CodecIDSBC];
        CodecConfiguration *unsupported = [sbc configurationForCapability:sbc.fullCapabilityElement sampleRate:48000 options:options];
        FailedRequests(known, unsupported);
        Fallback(known, unsupported, YES, YES);
        NSMutableData *r2 = [adaptive.fullCapabilityElement mutableCopy];
        ((uint8_t *)r2.mutableBytes)[8] = 0xD1;
        ((uint8_t *)r2.mutableBytes)[17] = 1;
        Session *unmeasured = Configure(known, [adaptive configurationForCapability:r2 sampleRate:48000 options:options], YES, YES);
        [unmeasured beginStreaming];
        [unmeasured report:800];
        CHECK(lookups == 0);
        [unmeasured stopWithReason:@"done" exitCode:0];
        Fallback(known, [adaptive configurationForCapability:r2 sampleRate:96000 options:options], YES, YES);
        legacy = YES;
        Fallback(known, ll, YES, YES);
        method_setImplementation(wifi, original);
        printf("output delay checks passed\n");
    }
    return 0;
}
