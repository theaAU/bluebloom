#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OutputSwitchWait : NSObject

- (void)beginWhileWanted:(BOOL (^)(void))wanted perform:(dispatch_block_t)perform NS_SWIFT_NAME(begin(whileWanted:perform:));
- (void)cancel;

@end

@interface OutputSwitchPress : NSObject

@property (nonatomic, readonly, getter=isWaiting) BOOL waiting;
@property (nonatomic, copy, nullable) dispatch_block_t waitingChanged;

- (instancetype)initWithWait:(OutputSwitchWait *)wait NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (void)pressWhileConnected:(BOOL)connected attempting:(BOOL)attempting wanted:(BOOL (^)(void))wanted perform:(dispatch_block_t)perform
    NS_SWIFT_NAME(press(connected:attempting:wanted:perform:));
- (BOOL)linkReportedConnected:(BOOL)connected attempting:(BOOL)attempting NS_SWIFT_NAME(linkReported(connected:attempting:));
- (void)forget;

@end

NS_ASSUME_NONNULL_END
