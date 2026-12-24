#import "SendPacer.h"
#import "BBLog.h"
#include <poll.h>

// Live capture send pacing (token bucket, in frames). Core Audio may hand over 50-85 ms of sound at once (IO buffers of
// 2400/4096/4800 frames); encoding and writing it as fast as the socket takes it pours it into the headphones within a few
// ms, eats their 40-75 ms jitter buffer and shows up as "buffer full". Instead encode at most a little faster than real
// time while the queue holds no more than one chunk (kPaceRate, also absorbs clock drift), a little faster again while it
// holds more (kPaceCatchUpRate), and let at most kPaceBurstPackets packets' worth out back to back.
// Catch-up is capped at 1.15x on purpose. Headphone DACs play at 1.0x from a jitter buffer of about 170 ms (Sony
// WH-1000XM4): a backlog sent at 2x after congestion (AirDrop ending, adaptive bitrate stepping down) overflows that buffer
// and the headphone DSP audibly time-compresses it. It also congests a throttled link again: with AirDrop the link carries
// about 610 kbps, and LDAC stepped down to 492 kbps sent at 2x needs 984 kbps (330 kbps needs 660). At 1.15x the stepped-down
// tier still fits (492 * 1.15 = 566 kbps), and a backlog drains at 0.15 s per second
static const double kPaceRate = 1.05;
static const double kPaceCatchUpRate = 1.15;
static const double kPaceBurstPackets = 1.25;
// Longest stretch between two pumps credited to the budget. Only up to one burst (PaceMaxBurst) of it counts when the last
// pump stopped for any reason but the budget (the source was short of sound, the socket was busy): idle time never adds up to
// a burst. When the last pump stopped only because the budget ran out while sound waited, all of it counts: the thread asked to
// run again within a few ms and got the CPU late (macOS Game Mode, 2026-12-20: wakeups about 25 ms apart, and with aptX
// Adaptive Low latency the 12.5 ms burst cap held streaming to about half real time while the capture queue threw the rest
// away). That sound is what the headphones are missing, so it goes out at once, at most this much of it
static const double kPaceMaxStepSeconds = 0.05;
// When a packet waits for the one-packet send buffer while the pacing budget still owes sound, the pump waits this long for
// the buffer to empty instead of going back to sleep: a thread that gets the CPU late would otherwise send one packet per
// wakeup. Not while a block is going on (the link stopped taking packets): then the pump returns at once
static const int kSendWaitMilliseconds = 3;

// Largest pacing budget (frames): a little over one packet, and never less than one encode call. Before the encoder's first
// packet its packet size is unknown, so one encode call stands in for it
static double PaceMaxBurst(size_t perCall, double framesPerPacket) {
    double packet = framesPerPacket > 0 ? framesPerPacket : (double)perCall;
    return MAX(packet * kPaceBurstPackets, (double)perCall);
}

// Stream (re)start or new encoder: the first packet may go out at once, pacing starts from it
void SendPacerReset(SendPacer *pacer, uint64_t now, size_t perCall, double framesPerPacket) {
    pacer->lastTicks = now;
    pacer->budgetFrames = PaceMaxBurst(perCall, framesPerPacket);
    pacer->limited = NO;
}

void SendPacerRefill(SendPacer *pacer, uint64_t now, double available, double baseline, double rate, size_t perCall,
                     double framesPerPacket) {
    double dt = now > pacer->lastTicks ? MIN(BBTicksToSeconds(now - pacer->lastTicks), kPaceMaxStepSeconds) : 0;
    pacer->lastTicks = now;
    double factor = available <= baseline ? kPaceRate : kPaceCatchUpRate;
    double credit = dt * rate * factor;
    // Capped at one burst also while the source is short of data or the socket is blocked: idle time never adds up to a burst.
    // Time lost while sound waited for a late wakeup is credited in full (kPaceMaxStepSeconds)
    double burst = PaceMaxBurst(perCall, framesPerPacket);
    double cap = pacer->limited ? MAX(burst, credit) : burst;
    pacer->budgetFrames = MIN(pacer->budgetFrames + credit, cap);
    pacer->limited = NO;
}

// Until the encoder has put out its first packet its packet size is unknown: let it run to that packet unpaced (at most one
// packet's worth of frames)
BOOL SendPacerAllows(const SendPacer *pacer, size_t perCall, double framesPerPacket) {
    return framesPerPacket <= 0 || pacer->budgetFrames >= (double)perCall;
}

void SendPacerConsume(SendPacer *pacer, size_t perCall) {
    pacer->budgetFrames = MAX(0, pacer->budgetFrames - (double)perCall);
}

void SendPacerStopped(SendPacer *pacer, BOOL sourceReady) {
    pacer->limited = sourceReady;
}

double SendPacerSecondsUntilAllowed(const SendPacer *pacer, size_t perCall, double rate) {
    double missing = (double)perCall - pacer->budgetFrames;
    if (missing <= 0) return 0;
    // Refilled at no less than kPaceRate: at the wake-up the budget is there
    return missing / (rate * kPaceRate);
}

// A packet waiting and the send buffer still busy: when the pacing budget owes more sound than that packet, wait for the
// buffer to empty (at most kSendWaitMilliseconds). YES when it emptied. The caller holds a lock, so it only calls this for
// live capture with no block going on
BOOL SendPacerWaitForSendBuffer(const SendPacer *pacer, int fd, BOOL morePending, size_t perCall, double framesPerPacket) {
    if (!(morePending || SendPacerAllows(pacer, perCall, framesPerPacket))) return NO;
    struct pollfd p = { .fd = fd, .events = POLLOUT };
    return poll(&p, 1, kSendWaitMilliseconds) > 0 && (p.revents & POLLOUT);
}
