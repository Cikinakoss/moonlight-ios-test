@import CoreImage;
@import Metal;
@import UIKit;
#import "LatestFrameMetalPresenter.h"
#import "LatestFrameDecoder.h"
#include <stdatomic.h>
#include <stdbool.h>
#include <math.h>

@interface LatestFrameMetalPresenter () <CAMetalDisplayLinkDelegate>
@end

@implementation LatestFrameMetalPresenter {
    LatestFrameDecoder* _decoder;
    dispatch_queue_t _queue;
    CIContext* _context;
    id<MTLCommandQueue> _commandQueue;
    CAMetalDisplayLink* _link;
    CGColorSpaceRef _outputColorSpace;
    dispatch_block_t _firstFrame, _failure;
    atomic_bool _stopped, _busy, _shown, _failed;
    atomic_uint _submitBudgetUs;
    atomic_uint _busyUpdates, _missedDeadlines;
    NSLock* _statsLock;
    uint64_t _presented, _presentedAgeUs, _late, _dropped;
}

- (instancetype)initWithDecoder:(LatestFrameDecoder*)decoder queue:(dispatch_queue_t)queue
    contentLayer:(CALayer*)contentLayer frameRate:(NSInteger)frameRate screen:(UIScreen*)screen
    firstFrame:(dispatch_block_t)firstFrame failure:(dispatch_block_t)failure {
    self = [super init];
    if (!self) { return nil; }
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) { return nil; }
    _commandQueue = [device newCommandQueue];
    if (!_commandQueue) { return nil; }
    _context = [CIContext contextWithMTLDevice:device options:@{kCIContextCacheIntermediates: @NO}];
    if (!_context) { return nil; }
    _outputColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!_outputColorSpace) { return nil; }
    _decoder = decoder;
    _queue = queue;
    _firstFrame = [firstFrame copy];
    _failure = [failure copy];
    atomic_init(&_stopped, false);
    atomic_init(&_busy, false);
    atomic_init(&_shown, false);
    atomic_init(&_failed, false);
    atomic_init(&_submitBudgetUs, 6000);
    atomic_init(&_busyUpdates, 0);
    atomic_init(&_missedDeadlines, 0);
    _statsLock = [[NSLock alloc] init];

    _layer = [CAMetalLayer layer];
    _layer.device = device;
    _layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    _layer.colorspace = _outputColorSpace;
    _layer.framebufferOnly = NO; // Core Image renders directly into the drawable texture.
    _layer.backgroundColor = UIColor.blackColor.CGColor;
    _layer.bounds = contentLayer.bounds;
    _layer.position = contentLayer.position;
    _layer.contentsScale = screen.scale;
    _layer.drawableSize = CGSizeMake(round(contentLayer.bounds.size.width * screen.scale),
        round(contentLayer.bounds.size.height * screen.scale));
    if (_layer.drawableSize.width <= 0 || _layer.drawableSize.height <= 0) { return nil; }
    _link = [[CAMetalDisplayLink alloc] initWithMetalLayer:_layer];
    _link.delegate = self;
    NSInteger displayRate = MIN(frameRate, screen.maximumFramesPerSecond);
    _link.preferredFrameRateRange = CAFrameRateRangeMake(displayRate, displayRate, displayRate);
    _link.preferredFrameLatency = 1;
    return self;
}

- (void)dealloc {
    if (_outputColorSpace) { CGColorSpaceRelease(_outputColorSpace); }
}

- (void)start {
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stop {
    atomic_store(&_stopped, true);
    [_link invalidate];
    _link = nil;
    [_layer removeFromSuperlayer];
}

- (BOOL)hasFailed {
    return atomic_load(&_failed);
}

- (void)failWithReason:(NSString*)reason {
    if (atomic_load(&_stopped) || atomic_exchange(&_failed, true)) { return; }
    NSLog(@"Metal presentation failed, using AVFoundation: %@", reason);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&self->_stopped)) {
            [self stop];
            self->_failure();
        }
    });
}

- (void)metalDisplayLink:(CAMetalDisplayLink*)link needsUpdate:(CAMetalDisplayLinkUpdate*)update {
    id<CAMetalDrawable> drawable = update.drawable;
    if (!drawable || atomic_load(&_stopped) || self.failed) { return; }
    if (atomic_exchange(&_busy, true)) {
        atomic_fetch_add(&_busyUpdates, 1);
        return;
    }
    CFTimeInterval deadline = update.targetTimestamp;
    CFTimeInterval target = update.targetPresentationTimestamp;
    CFTimeInterval wait = MAX(0, deadline - CACurrentMediaTime() - atomic_load(&_submitBudgetUs) / 1000000.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), _queue, ^{
        if (atomic_load(&self->_stopped) || self.failed) {
            atomic_store(&self->_busy, false);
            return;
        }
        if (CACurrentMediaTime() >= deadline) {
            atomic_fetch_add(&self->_missedDeadlines, 1);
            unsigned int budget = atomic_load(&self->_submitBudgetUs);
            atomic_store(&self->_submitBudgetUs, MIN(10000u, budget + 1000));
            atomic_store(&self->_busy, false);
            return;
        }
        [self renderDrawable:drawable target:target];
    });
}

- (void)renderDrawable:(id<CAMetalDrawable>)drawable target:(CFTimeInterval)target {
    CFTimeInterval startedAt = CACurrentMediaTime();
    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    if (!commandBuffer) {
        atomic_store(&_busy, false);
        [self failWithReason:@"Unable to create a Metal command buffer"];
        return;
    }
    CFTimeInterval decodedAt = 0;
    uint64_t sequence = 0;
    uint64_t generation = 0;
    CVPixelBufferRef image = [_decoder copyPendingImageDecodedAt:&decodedAt sequence:&sequence generation:&generation];
    if (!image) {
        atomic_store(&_busy, false);
        return;
    }
    CIImage* source = [CIImage imageWithCVPixelBuffer:image];
    CGRect bounds = CGRectMake(0, 0, drawable.texture.width, drawable.texture.height);
    CGRect extent = source.extent;
    if (!source || CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) {
        CVPixelBufferRelease(image);
        atomic_store(&_busy, false);
        [self failWithReason:@"Unable to render the decoded image"];
        return;
    }
    CGAffineTransform normalize = CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y);
    CIImage* scaled = [[source imageByApplyingTransform:normalize] imageByApplyingTransform:
        CGAffineTransformMakeScale(bounds.size.width / extent.size.width, bounds.size.height / extent.size.height)];
    [_context render:scaled toMTLTexture:drawable.texture commandBuffer:commandBuffer
        bounds:bounds colorSpace:_outputColorSpace];
    if (atomic_load(&_stopped) || ![_decoder isPresentationGenerationCurrent:generation]) {
        CVPixelBufferRelease(image);
        atomic_store(&_busy, false);
        return;
    }

    [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        CFTimeInterval time = presented.presentedTime;
        [self->_statsLock lock];
        if (time <= 0) {
            self->_dropped++;
            [self->_statsLock unlock];
            return;
        }
        self->_presentedAgeUs += (uint64_t)(MAX(0, time - decodedAt) * 1000000);
        self->_presented++;
        if (time - target > 0.002) { self->_late++; }
        [self->_statsLock unlock];
        if (!atomic_exchange(&self->_shown, true)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!atomic_load(&self->_stopped)) { self->_firstFrame(); }
            });
        }
    }];
    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        CVPixelBufferRelease(image);
        if (completed.status == MTLCommandBufferStatusError) {
            [self failWithReason:completed.error.localizedDescription];
        }
        else {
            [self->_decoder consumePendingImageForSequence:sequence generation:generation];
        }
        atomic_store(&self->_busy, false);
    }];
    [commandBuffer commit];
    [drawable present];
    unsigned int costWithMargin = (unsigned int)MIN(10000, 2000 + (CACurrentMediaTime() - startedAt) * 1000000);
    unsigned int previousBudget = atomic_load(&_submitBudgetUs);
    atomic_store(&_submitBudgetUs, MAX(costWithMargin, previousBudget > 100 ? previousBudget - 100 : previousBudget));
}

- (NSString*)takeStatistics {
    [_statsLock lock];
    uint64_t count = _presented;
    uint64_t ageUs = _presentedAgeUs;
    uint64_t late = _late;
    uint64_t dropped = _dropped;
    _presented = _presentedAgeUs = _late = _dropped = 0;
    [_statsLock unlock];
    return [NSString stringWithFormat:@"Metal shown: %llu; late: %llu; dropped: %llu; decode → display: %.2f ms\nMetal busy: %u; missed deadlines: %u",
        (unsigned long long)count, (unsigned long long)late, (unsigned long long)dropped,
        count ? (double)ageUs / (1000 * count) : 0,
        atomic_exchange(&_busyUpdates, 0), atomic_exchange(&_missedDeadlines, 0)];
}

@end
