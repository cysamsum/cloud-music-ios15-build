#import "AudioEffects.h"
#import <MediaToolbox/MediaToolbox.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <math.h>

// No Objective-C messages, allocation, locks or network work in the process callback.
static _Atomic(float) globalBands[10], globalGain;
static atomic_bool globalEnabled;
static atomic_uint globalRevision=1, currentTap=0;
static atomic_int globalStatus=0;
static _Atomic(uint64_t) processedFrames=0;
typedef struct {
    AudioStreamBasicDescription format;
    CMEQState *dsp;
    unsigned revision, identifier;
    bool supported;
} TapState;
void CMSetAudioEffects(BOOL enabled,const float *bands,float gainDB) {
    atomic_store(&globalEnabled,enabled);
    for (int i=0;i<10;i++) atomic_store(&globalBands[i],bands[i]);
    atomic_store(&globalGain,gainDB);
    atomic_fetch_add(&globalRevision,1);
}
int CMGetAudioEffectsStatus(void) { return atomic_load(&globalStatus); }
uint64_t CMGetAudioEffectsFrames(void) { return atomic_load(&processedFrames); }
void *CMCreateStreamingEffects(double rate,unsigned channels) {
    TapState *s=calloc(1,sizeof(*s)); if (!s) return NULL;
    s->identifier=atomic_fetch_add(&currentTap,1)+1;
    s->dsp=CMEQCreate(rate,channels);
    atomic_store(&processedFrames,0); atomic_store(&globalStatus,s->dsp?1:-1);
    return s;
}
void CMDestroyStreamingEffects(void *state) {
    TapState *s=state; if (s) { CMEQDestroy(s->dsp); free(s); }
}
void CMProcessStreamingEffects(void *state,void *frames,unsigned count,unsigned channels,unsigned bytes) {
    TapState *s=state; if (!s || !s->dsp || !frames || (bytes!=2 && bytes!=4)) return;
    unsigned revision=atomic_load(&globalRevision);
    if (revision!=s->revision) {
        float values[10]; for (int i=0;i<10;i++) values[i]=atomic_load(&globalBands[i]);
        CMEQConfigure(s->dsp,atomic_load(&globalEnabled),values,atomic_load(&globalGain)); s->revision=revision;
    }
    if (!CMEQIsBypassed(s->dsp)) for (size_t i=0;i<(size_t)count*channels;i++) {
        float sample=bytes==2?((int16_t*)frames)[i]/32768.0f:((int32_t*)frames)[i]/2147483648.0;
        sample=CMEQSample(s->dsp,(unsigned)(i%channels),sample);
        if (bytes==2) ((int16_t*)frames)[i]=(int16_t)(fmaxf(-1,fminf(0.999969f,sample))*32768);
        else ((int32_t*)frames)[i]=(int32_t)(fmax(-1,fmin(0.999999999,(double)sample))*2147483648.0);
    }
    if (s->identifier==atomic_load(&currentTap)) atomic_fetch_add(&processedFrames,count);
}
static void tapInit(MTAudioProcessingTapRef tap, void *client, void **storage) { *storage=client; }
static void tapFinalize(MTAudioProcessingTapRef tap) {
    TapState *s=MTAudioProcessingTapGetStorage(tap);
    if (s) { CMEQDestroy(s->dsp); free(s); }
}
static void tapPrepare(MTAudioProcessingTapRef tap, CMItemCount maxFrames, const AudioStreamBasicDescription *f) {
    TapState *s=MTAudioProcessingTapGetStorage(tap);
    s->format=*f; CMEQDestroy(s->dsp); s->dsp=CMEQCreate(f->mSampleRate,f->mChannelsPerFrame); s->revision=0;
    bool isFloat=(f->mFormatFlags & kAudioFormatFlagIsFloat)!=0;
    bool isSigned=(f->mFormatFlags & kAudioFormatFlagIsSignedInteger)!=0;
    s->supported=s->dsp && f->mFormatID==kAudioFormatLinearPCM && !(f->mFormatFlags & kAudioFormatFlagIsBigEndian) &&
       ((isFloat && (f->mBitsPerChannel==32 || f->mBitsPerChannel==64)) || (isSigned && (f->mBitsPerChannel==16 || f->mBitsPerChannel==32)));
    if (s->identifier==atomic_load(&currentTap)) atomic_store(&globalStatus,s->supported?1:-1);
}
static void tapUnprepare(MTAudioProcessingTapRef tap) {
    TapState *s=MTAudioProcessingTapGetStorage(tap); CMEQDestroy(s->dsp); s->dsp=NULL;
}
static void tapProcess(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags flags,
                       AudioBufferList *list, CMItemCount *framesOut, MTAudioProcessingTapFlags *flagsOut) {
    OSStatus result=MTAudioProcessingTapGetSourceAudio(tap,requested,list,flagsOut,NULL,framesOut);
    if (result!=noErr) { *framesOut=0; return; }
    TapState *s=MTAudioProcessingTapGetStorage(tap);
    if (!s->supported || !s->dsp || *framesOut<=0) return;
    unsigned revision=atomic_load(&globalRevision);
    if (revision!=s->revision || ((flags|*flagsOut) & kMTAudioProcessingTapFlag_StartOfStream)) {
        float values[10]; for (int i=0;i<10;i++) values[i]=atomic_load(&globalBands[i]);
        CMEQConfigure(s->dsp,atomic_load(&globalEnabled),values,atomic_load(&globalGain)); s->revision=revision;
    }
    // Flat/disabled EQ with zero gain needs no per-sample conversion or filtering.
    if (CMEQIsBypassed(s->dsp)) {
        if (s->identifier==atomic_load(&currentTap)) atomic_fetch_add(&processedFrames,(uint64_t)*framesOut);
        return;
    }
    unsigned baseChannel=0, bytes=s->format.mBitsPerChannel/8;
    bool isFloat=(s->format.mFormatFlags & kAudioFormatFlagIsFloat)!=0;
    for (UInt32 b=0;b<list->mNumberBuffers;b++) {
        AudioBuffer *buffer=&list->mBuffers[b]; unsigned channels=buffer->mNumberChannels;
        if (!channels || !buffer->mData || baseChannel+channels>s->format.mChannelsPerFrame) return;
        size_t frames=MIN((size_t)*framesOut,buffer->mDataByteSize/(bytes*channels));
        for (size_t i=0;i<frames*channels;i++) {
            unsigned channel=baseChannel+(unsigned)(i%channels); float x;
            if (isFloat && bytes==4) x=((float*)buffer->mData)[i];
            else if (isFloat) x=(float)((double*)buffer->mData)[i];
            else if (bytes==2) x=((int16_t*)buffer->mData)[i]/32768.0f;
            else x=((int32_t*)buffer->mData)[i]/2147483648.0;
            x=CMEQSample(s->dsp,channel,x);
            if (isFloat && bytes==4) ((float*)buffer->mData)[i]=x;
            else if (isFloat) ((double*)buffer->mData)[i]=x;
            else if (bytes==2) ((int16_t*)buffer->mData)[i]=(int16_t)(fmaxf(-1,fminf(0.999969f,x))*32768);
            else ((int32_t*)buffer->mData)[i]=(int32_t)(fmax(-1,fmin(0.999999999,(double)x))*2147483648.0);
        }
        baseChannel+=channels;
    }
    if (s->identifier==atomic_load(&currentTap)) atomic_fetch_add(&processedFrames,(uint64_t)*framesOut);
}
static BOOL installTap(AVPlayerItem *item, CMPersistentTrackID trackID, BOOL mixed) {
    atomic_store(&globalStatus,0); atomic_store(&processedFrames,0);
    TapState *s=calloc(1,sizeof(*s)); if (!s) return NO;
    s->identifier=atomic_fetch_add(&currentTap,1)+1;
    MTAudioProcessingTapCallbacks callbacks={kMTAudioProcessingTapCallbacksVersion_0,s,tapInit,tapFinalize,tapPrepare,tapUnprepare,tapProcess};
    AudioStreamBasicDescription f={0};
    f.mSampleRate=48000; f.mFormatID=kAudioFormatLinearPCM; f.mFormatFlags=kAudioFormatFlagIsFloat|kAudioFormatFlagIsPacked|kAudioFormatFlagIsNonInterleaved;
    f.mBytesPerPacket=4; f.mFramesPerPacket=1; f.mBytesPerFrame=4; f.mChannelsPerFrame=2; f.mBitsPerChannel=32;
    CMAudioFormatDescriptionRef preferred=NULL;
    CMAudioFormatDescriptionCreate(kCFAllocatorDefault,&f,0,NULL,0,NULL,NULL,&preferred);
    MTAudioProcessingTapRef tap=NULL;
    OSStatus result=mixed ? MTAudioProcessingTapCreateWithPreferredFormat(kCFAllocatorDefault,&callbacks,kMTAudioProcessingTapCreationFlag_PostEffects,preferred,&tap) :
        MTAudioProcessingTapCreate(kCFAllocatorDefault,&callbacks,kMTAudioProcessingTapCreationFlag_PostEffects,&tap);
    if (preferred) CFRelease(preferred);
    if (result!=noErr || !tap) { free(s); atomic_store(&globalStatus,-1); return NO; }
    AVMutableAudioMixInputParameters *parameters=[AVMutableAudioMixInputParameters audioMixInputParameters];
    parameters.trackID=trackID;
    parameters.audioTapProcessor=tap;
    AVMutableAudioMix *mix=[AVMutableAudioMix audioMix]; mix.inputParameters=@[parameters]; item.audioMix=mix;
    CFRelease(tap);
    return item.audioMix.inputParameters.firstObject.audioTapProcessor != NULL;
}
BOOL CMInstallAudioEffects(AVPlayerItem *item) { return installTap(item,AVAudioMixInputParametersTrackMixID,YES); }
BOOL CMInstallTrackAudioEffects(AVPlayerItem *item,CMPersistentTrackID trackID) { return installTap(item,trackID,NO); }
