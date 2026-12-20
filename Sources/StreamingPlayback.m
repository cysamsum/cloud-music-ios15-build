#import "StreamingPlayback.h"
#import "STKAudioPlayer.h"
#import "AudioEffects.h"
#include <fcntl.h>
#include <unistd.h>

@implementation CMGrowingAudioSource {
    NSLock *_lock;
    NSString *_path;
    int _fd;
    int64_t _available, _length, _position, _totalBytesRead;
    BOOL _complete, _failed, _ioFailed, _signalledEnd;
    NSTimer *_timer;
}
- (instancetype)initWithFileURL:(NSURL *)url duration:(double)duration {
    if ((self=[super init])) { _path=url.path; _fd=-1; _lock=[NSLock new]; self.durationHint=duration; }
    return self;
}
- (void)dealloc { if (_fd>=0) close(_fd); }
- (void)updateAvailable:(int64_t)bytes length:(int64_t)length complete:(BOOL)complete failed:(BOOL)failed {
    [_lock lock]; _available=bytes; _length=length>0?length:0; _complete=complete; _failed=failed; [_lock unlock];
}
- (SInt64)length { [_lock lock]; int64_t value=_length; [_lock unlock]; return value; }
- (SInt64)position { [_lock lock]; int64_t value=_position; [_lock unlock]; return value; }
- (int64_t)totalBytesRead { [_lock lock]; int64_t value=_totalBytesRead; [_lock unlock]; return value; }
- (BOOL)supportsSeek { return self.length>0; }
- (BOOL)hasBytesAvailable { [_lock lock]; BOOL value=_position<_available; [_lock unlock]; return value; }
- (AudioFileTypeID)audioFileTypeHint {
    // Test fixtures may be WAV; production Subsonic requests MP3.
    int fd=open(_path.fileSystemRepresentation,O_RDONLY); unsigned char header[12]={0};
    if (fd>=0) { pread(fd,header,sizeof(header),0); close(fd); }
    return memcmp(header,"RIFF",4)==0 ? kAudioFileWAVEType : kAudioFileMP3Type;
}
- (BOOL)registerForEvents:(NSRunLoop *)runLoop {
    [self unregisterForEvents];
    if (_fd<0) _fd=open(_path.fileSystemRepresentation,O_RDONLY);
    __weak CMGrowingAudioSource *weakSelf=self;
    _timer=[NSTimer timerWithTimeInterval:0.025 repeats:YES block:^(NSTimer *timer) { [weakSelf pump]; }];
    [runLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    return YES;
}
- (void)unregisterForEvents { [_timer invalidate]; _timer=nil; }
- (void)close { [self unregisterForEvents]; if (_fd>=0) { close(_fd); _fd=-1; } }
- (void)seekToOffset:(SInt64)offset { [_lock lock]; _position=MAX(0,offset); [_lock unlock]; _signalledEnd=NO; }
- (int)readIntoBuffer:(UInt8 *)buffer withSize:(int)size {
    [_lock lock]; int64_t count=MIN((int64_t)size,MAX(0,_available-_position)); [_lock unlock];
    if (count==0) return 0;
    if (_fd<0) _fd=open(_path.fileSystemRepresentation,O_RDONLY);
    ssize_t read=_fd>=0?pread(_fd,buffer,(size_t)count,_position):-1;
    if (read>0) { [_lock lock]; _position+=read; _totalBytesRead+=read; [_lock unlock]; }
    else if (read<0) { [_lock lock]; _ioFailed=YES; [_lock unlock]; }
    return (int)read;
}
- (void)pump {
    [_lock lock]; BOOL available=_position<_available, complete=_complete, failed=_failed, ioFailed=_ioFailed; [_lock unlock];
    if (ioFailed) { if (!_signalledEnd) { _signalledEnd=YES; [self.delegate dataSourceErrorOccured:self]; } return; }
    if (available) { [self.delegate dataSourceDataAvailable:self]; return; }
    if (_signalledEnd) return;
    if (complete) { _signalledEnd=YES; [self.delegate dataSourceEof:self]; }
    // A failed WAN transfer is drained and treated as a premature end by MusicPlayer.
    // This preserves the decoded tail instead of flushing it on a parser error.
    else if (failed) { _signalledEnd=YES; [self.delegate dataSourceEof:self]; }
}
@end

@interface CMStreamingPlayer () <STKAudioPlayerDelegate>
@end
@implementation CMStreamingPlayer {
    STKAudioPlayer *_player;
    void *_effects;
    NSString *_identifier;
}
- (instancetype)init {
    if ((self=[super init])) {
        STKAudioPlayerOptions options={0}; options.flushQueueOnSeek=YES;
        options.bufferSizeInSeconds=20; options.secondsRequiredToStartPlaying=1;
        options.secondsRequiredToStartPlayingAfterBufferUnderun=8;
        _player=[[STKAudioPlayer alloc] initWithOptions:options]; _player.delegate=self;
        AudioStreamBasicDescription format=[STKAudioPlayer canonicalAudioStreamBasicDescription];
        _effects=CMCreateStreamingEffects(format.mSampleRate,format.mChannelsPerFrame);
        void *effects=_effects;
        [_player appendFrameFilterWithName:@"CloudMusicEQ" block:^(UInt32 channels,UInt32 bytesPerFrame,UInt32 frames,void *data) {
            CMProcessStreamingEffects(effects,data,frames,channels,bytesPerFrame/channels);
        }];
    }
    return self;
}
- (void)dealloc { _player.delegate=nil; [_player dispose]; CMDestroyStreamingEffects(_effects); }
- (double)position { return _player.progress; }
- (double)bufferedSeconds { return _player.bufferedSeconds; }
- (NSInteger)state {
    STKAudioPlayerState state=_player.state;
    if (state==STKAudioPlayerStatePlaying) return 2;
    if (state==STKAudioPlayerStateBuffering || state==STKAudioPlayerStateRunning) return 1;
    if (state==STKAudioPlayerStatePaused) return 3;
    if (state==STKAudioPlayerStateError) return 4;
    return 0;
}
- (void)playSource:(CMGrowingAudioSource *)source identifier:(NSString *)identifier { _identifier=identifier; [_player playDataSource:source withQueueItemID:identifier]; }
- (void)pause { [_player pause]; }
- (void)resume { [_player resume]; }
- (void)seek:(double)position { [_player seekToTime:position]; }
- (void)stop { _identifier=nil; [_player stop]; }
- (void)audioPlayer:(STKAudioPlayer *)player didStartPlayingQueueItemId:(NSObject *)identifier {}
- (void)audioPlayer:(STKAudioPlayer *)player didFinishBufferingSourceWithQueueItemId:(NSObject *)identifier {}
- (void)audioPlayer:(STKAudioPlayer *)player stateChanged:(STKAudioPlayerState)state previousState:(STKAudioPlayerState)previous {
    if (self.onState) self.onState(self.state);
}
- (void)audioPlayer:(STKAudioPlayer *)player didFinishPlayingQueueItemId:(NSObject *)identifier withReason:(STKAudioPlayerStopReason)reason andProgress:(double)position andDuration:(double)duration {
    if ([_identifier isEqual:identifier] && self.onFinish) self.onFinish(reason==STKAudioPlayerStopReasonEof,position);
}
- (void)audioPlayer:(STKAudioPlayer *)player unexpectedError:(STKAudioPlayerErrorCode)code { if (self.onError) self.onError(code); }
@end
