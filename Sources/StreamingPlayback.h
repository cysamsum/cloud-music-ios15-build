#import <Foundation/Foundation.h>
#import "STKDataSource.h"

NS_ASSUME_NONNULL_BEGIN
// A single growing-file cursor. Empty means wait; only validated completion is EOF.
@interface CMGrowingAudioSource : STKDataSource
@property(nonatomic,readonly) int64_t totalBytesRead;
- (instancetype)initWithFileURL:(NSURL *)url duration:(double)duration;
- (void)updateAvailable:(int64_t)bytes length:(int64_t)length complete:(BOOL)complete failed:(BOOL)failed;
@end

@interface CMStreamingPlayer : NSObject
@property(nonatomic,copy,nullable) void (^onState)(NSInteger state);
@property(nonatomic,copy,nullable) void (^onFinish)(BOOL naturalEnd, double position);
@property(nonatomic,copy,nullable) void (^onError)(NSInteger code);
@property(nonatomic,readonly) double position;
@property(nonatomic,readonly) double bufferedSeconds;
@property(nonatomic,readonly) NSInteger state; // 0 stopped, 1 buffering, 2 playing, 3 paused, 4 failed
- (void)playSource:(CMGrowingAudioSource *)source identifier:(NSString *)identifier;
- (void)pause;
- (void)resume;
- (void)seek:(double)position;
- (void)stop;
@end
NS_ASSUME_NONNULL_END
