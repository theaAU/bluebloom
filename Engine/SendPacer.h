#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef struct {
    // Live capture send pacing: frames that may still be encoded now, and when it was last refilled
    double budgetFrames;
    uint64_t lastTicks;
    BOOL limited;                   // the last pump stopped only because the pacing budget ran out while sound waited
} SendPacer;

void SendPacerReset(SendPacer *pacer, uint64_t now, size_t perCall, double framesPerPacket);
void SendPacerRefill(SendPacer *pacer, uint64_t now, double available, double baseline, double rate, size_t perCall,
                     double framesPerPacket);
BOOL SendPacerAllows(const SendPacer *pacer, size_t perCall, double framesPerPacket);
void SendPacerConsume(SendPacer *pacer, size_t perCall);
void SendPacerStopped(SendPacer *pacer, BOOL sourceReady);
double SendPacerSecondsUntilAllowed(const SendPacer *pacer, size_t perCall, double rate);
BOOL SendPacerWaitForSendBuffer(const SendPacer *pacer, int fd, BOOL morePending, size_t perCall, double framesPerPacket);

NS_ASSUME_NONNULL_END
