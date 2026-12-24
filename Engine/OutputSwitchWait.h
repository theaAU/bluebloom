#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OutputSwitchWait : NSObject

- (void)beginWhileWanted:(BOOL (^)(void))wanted perform:(dispatch_block_t)perform NS_SWIFT_NAME(begin(whileWanted:perform:));
- (void)cancel;

@end

NS_ASSUME_NONNULL_END
