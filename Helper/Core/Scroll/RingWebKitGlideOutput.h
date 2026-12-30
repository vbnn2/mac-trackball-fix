//
// --------------------------------------------------------------------------
// RingWebKitGlideOutput.h
// Posts ring output as gestures and glides that WebKit draws itself.
// --------------------------------------------------------------------------
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface RingWebKitGlideOutput : NSObject

/// The queue owns all state. It must be the serial queue the ring output arrives on.
- (instancetype)initWithQueue:(dispatch_queue_t)queue NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Must be called on the queue. The glide closes by itself once the output stops. The sequence is that of the ring
/// report the output comes from.
- (void)send_UnsafeWithDx:(int64_t)dx dy:(int64_t)dy senderID:(uint64_t)senderID sequence:(uint64_t)sequence;

/// Closes an open gesture or glide after the work already on the queue.
- (void)finish;

@end

NS_ASSUME_NONNULL_END
