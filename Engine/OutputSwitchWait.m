#import "OutputSwitchWait.h"
#import "BBLog.h"
#import "VirtualDeviceKeepAlive.h"
#import <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>

static const double kOtherProcessMarginSeconds = 0.1;
static const double kLongestWaitSeconds = 1;
static const double kSettledSeconds = 0.5;
static const double kDelayToleranceMs = 0.5;

static const AudioObjectPropertyAddress kDeviceDelay = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };

static BOOL Read(AudioObjectID object, AudioObjectPropertyAddress address, UInt32 size, void *value) {
    return AudioObjectGetPropertyData(object, &address, 0, NULL, &size, value) == noErr;
}

static AudioObjectPropertyAddress Global(AudioObjectPropertySelector selector) {
    return (AudioObjectPropertyAddress){ selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
}

static AudioObjectID DefaultOutput(void) {
    AudioObjectID device = kAudioObjectUnknown;
    Read(kAudioObjectSystemObject, Global(kAudioHardwarePropertyDefaultOutputDevice), sizeof(device), &device);
    return device;
}

static BOOL IsAlive(AudioObjectID device) {
    UInt32 alive = 0;
    return Read(device, Global(kAudioDevicePropertyDeviceIsAlive), sizeof(alive), &alive) && alive;
}

static BOOL ReadsDelay(AudioObjectID device, int milliseconds) {
    UInt32 frames = 0;
    Float64 rate = 0;
    return Read(device, kDeviceDelay, sizeof(frames), &frames) &&
           Read(device, Global(kAudioDevicePropertyNominalSampleRate), sizeof(rate), &rate) && rate > 0 &&
           fabs(frames * 1000 / rate - milliseconds) < kDelayToleranceMs;
}

@implementation OutputSwitchWait {
    BOOL (^_wanted)(void);
    dispatch_block_t _perform;
    AudioObjectID _device;
    AudioObjectID _previousOutput;
    AudioObjectPropertyListenerBlock _listener;
    dispatch_source_t _timer;
    uint64_t _beganTicks;
    uint64_t _matchedTicks;
}

- (void)beginWhileWanted:(BOOL (^)(void))wanted perform:(dispatch_block_t)perform {
    [self cancel];
    int asked = VirtualDeviceKeepAlive.askedOutputLatencyMs;
    AudioObjectID device = asked ? VirtualDeviceKeepAlive.device : kAudioObjectUnknown;
    BOOL settled = VirtualDeviceKeepAlive.secondsSinceAskedOutputLatencyChanged > kSettledSeconds;
    if (device == kAudioObjectUnknown || (settled && ReadsDelay(device, asked))) {
        perform();
        return;
    }
    _wanted = [wanted copy];
    _perform = [perform copy];
    _device = device;
    _previousOutput = DefaultOutput();
    _beganTicks = mach_absolute_time();
    _matchedTicks = 0;
    __weak typeof(self) weakSelf = self;
    AudioObjectPropertyListenerBlock listener = ^(UInt32 count, const AudioObjectPropertyAddress *addresses) { [weakSelf advance]; };
    if (AudioObjectAddPropertyListenerBlock(device, &kDeviceDelay, dispatch_get_main_queue(), listener) == noErr) _listener = listener;
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf advance]; });
    [self advance];
    dispatch_resume(_timer);
}

- (void)advance {
    if (!_timer) return;
    uint64_t now = mach_absolute_time();
    int asked = VirtualDeviceKeepAlive.askedOutputLatencyMs;
    if (!asked) {
        [self finishAt:now outcome:@"no longer requested"];
        return;
    }
    if (!ReadsDelay(_device, asked)) _matchedTicks = 0;
    else if (!_matchedTicks) _matchedTicks = now;
    uint64_t cap = _beganTicks + BBSecondsToTicks(kLongestWaitSeconds);
    uint64_t ready = _matchedTicks ? _matchedTicks + BBSecondsToTicks(kOtherProcessMarginSeconds) : cap;
    uint64_t due = MIN(ready, cap);
    if (now < due) {
        int64_t left = (int64_t)(BBTicksToSeconds(due - now) * NSEC_PER_SEC);
        dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, left), DISPATCH_TIME_FOREVER, NSEC_PER_MSEC);
        return;
    }
    NSString *result = now >= ready && _matchedTicks ? @"matched" : @"hit the cap";
    [self finishAt:now outcome:[NSString stringWithFormat:@"%d ms, %@", asked, result]];
}

- (void)finishAt:(uint64_t)now outcome:(NSString *)outcome {
    AudioObjectID output = DefaultOutput();
    BOOL outputChosen = output != _previousOutput && IsAlive(_previousOutput);
    BOOL (^wanted)(void) = _wanted;
    dispatch_block_t perform = _perform;
    double waitedMs = BBTicksToSeconds(now - _beganTicks) * 1000;
    [self cancel];
    if (outputChosen || !wanted()) return;
    BBLog(@"Sound output switch waited %.0f ms for the requested delay (%@)", waitedMs, outcome);
    perform();
}

- (void)cancel {
    if (_listener) AudioObjectRemovePropertyListenerBlock(_device, &kDeviceDelay, dispatch_get_main_queue(), _listener);
    _listener = nil;
    if (_timer) dispatch_source_cancel(_timer);
    _timer = nil;
    _wanted = nil;
    _perform = nil;
}

- (void)dealloc {
    [self cancel];
}

@end
