#import <AVFoundation/AVFoundation.h>
#import "EqualizerDSP.h"
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT BOOL CMInstallAudioEffects(AVPlayerItem *item);
FOUNDATION_EXPORT BOOL CMInstallTrackAudioEffects(AVPlayerItem *item, CMPersistentTrackID trackID);
FOUNDATION_EXPORT void CMSetAudioEffects(BOOL enabled, const float *bands, float gainDB);
FOUNDATION_EXPORT int CMGetAudioEffectsStatus(void);
FOUNDATION_EXPORT uint64_t CMGetAudioEffectsFrames(void);
NS_ASSUME_NONNULL_END
