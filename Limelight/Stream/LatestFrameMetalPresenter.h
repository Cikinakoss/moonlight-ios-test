#import <QuartzCore/QuartzCore.h>

@class LatestFrameDecoder;
@class UIScreen;

API_AVAILABLE(ios(17.0))
@interface LatestFrameMetalPresenter : NSObject
@property (nonatomic, readonly) CAMetalLayer* layer;
@property (nonatomic, readonly, getter=hasFailed) BOOL failed;
- (instancetype)initWithDecoder:(LatestFrameDecoder*)decoder queue:(dispatch_queue_t)queue
    contentLayer:(CALayer*)contentLayer frameRate:(NSInteger)frameRate screen:(UIScreen*)screen
    firstFrame:(dispatch_block_t)firstFrame failure:(dispatch_block_t)failure;
- (void)start;
- (void)stop;
- (NSString*)takeStatistics;
@end
