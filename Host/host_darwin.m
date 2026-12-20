// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <ImageIO/ImageIO.h>
#include <stdatomic.h>

static SCContentFilter *filter;
static CGDirectDisplayID chosen;
void *grab(int *size, unsigned int requested, int detail, int limit) {
 @autoreleasepool {
  if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) return NULL;
  CGDirectDisplayID target=requested ? requested : CGMainDisplayID();
  if(chosen!=target){[filter release];filter=nil;chosen=target;}
  if (!filter) {
   dispatch_semaphore_t done=dispatch_semaphore_create(0);
   [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content,NSError *e){
    for(SCDisplay *d in content.displays) if(d.displayID==target) {
     filter=[[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
     break;
    }
    dispatch_semaphore_signal(done);
   }];
   dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);dispatch_release(done);
   if(!filter)return NULL;
  }
  CGRect rect=filter.contentRect;
  if(rect.size.width<1 || rect.size.height<1)return NULL;
  // ScreenCaptureKit reports points. Use backing pixels in detail mode,
  // without upscaling small displays or exceeding a bounded long edge.
  CGFloat scale=detail
      ? MIN(filter.pointPixelScale,2560/MAX(rect.size.width,rect.size.height))
      : MIN(1,1280/rect.size.width);
  SCStreamConfiguration *cfg=[[[SCStreamConfiguration alloc] init] autorelease];
  cfg.width=MAX(1,lround(rect.size.width*scale));
  cfg.height=MAX(1,lround(rect.size.height*scale));
  cfg.showsCursor=YES;
  __block CGImageRef img=NULL;
  dispatch_semaphore_t done=dispatch_semaphore_create(0);
  [SCScreenshotManager captureImageWithFilter:filter configuration:cfg completionHandler:^(CGImageRef result,NSError *e){
   if(result)img=CGImageRetain(result);
   dispatch_semaphore_signal(done);
  }];
  dispatch_semaphore_wait(done,DISPATCH_TIME_FOREVER);dispatch_release(done);
  if(!img){[filter release];filter=nil;return NULL;}
  NSMutableData *data=[NSMutableData data];
  CGImageDestinationRef dst=CGImageDestinationCreateWithData((CFMutableDataRef)data,CFSTR("public.jpeg"),1,NULL);
  if(!dst){CGImageRelease(img);return NULL;}
  CGImageDestinationAddImage(dst,img,(CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality:(detail ? @0.76 : @0.64)});
  BOOL ok=CGImageDestinationFinalize(dst);CFRelease(dst);CGImageRelease(img);
  if(!ok || data.length>(NSUInteger)limit)return NULL;
  *size=(int)data.length;void *p=malloc(*size);if(p)memcpy(p,data.bytes,*size);return p;
 }
}
// Route only to BlackHole 2ch. Never intentionally use the default speakers.
#include <os/lock.h>
#include <time.h>
#include "voice_buffer.h"

static AudioQueueRef queue;
static VoiceBuffer voice;
static os_unfair_lock voiceLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool stopping, failed;
static atomic_uint_fast64_t lastRender;
// -1 means the output callback has not consumed a network sample in this
// interval. Zero is real, silent input. Do not count underrun padding.
static atomic_int renderPeak;
int takeRenderPeak(void) { return atomic_exchange(&renderPeak, -1); }

// Core Audio clocks playback. Never allocate, wait for packets, or take a
// blocking lock on its callback thread. An empty slot plays silence and is
// reused so the very next packet can play after a gap.
static void refill(void *ctx, AudioQueueRef q, AudioQueueBufferRef b) {
    if (atomic_load(&stopping)) return;
    atomic_store(&lastRender, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    size_t bytes = 0;
    if (os_unfair_lock_trylock(&voiceLock)) {
        bytes = voiceRead(&voice, b->mAudioData);
        os_unfair_lock_unlock(&voiceLock);
    } else {
        memset(b->mAudioData, 0, voiceFrame);
    }
    b->mAudioDataByteSize = voiceFrame;
    int peak = -1;
    const int16_t *samples = b->mAudioData;
    for (size_t i = 0; i < bytes / 2; i++) {
        int level = abs((int)samples[i]);
        if (level > peak) peak = level;
    }
    if (atomic_load(&stopping)) return;
    if (AudioQueueEnqueueBuffer(q, b, 0, NULL)) {
        atomic_store(&failed, true);
        return;
    }
    int previous = atomic_load(&renderPeak);
    while (previous < peak && !atomic_compare_exchange_weak(&renderPeak, &previous, peak)) {}
}

void silence(void) {
    atomic_store(&stopping, true);
    if (queue) {
        AudioQueueStop(queue, true);
        AudioQueueDispose(queue, true);
        queue = NULL;
    }
    memset(&voice, 0, sizeof(voice));
}
static CFStringRef cableUID(void){
  AudioObjectPropertyAddress a={kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
  AudioDeviceID devices[128];UInt32 bytes=sizeof(devices);
  if(AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,0,NULL,&bytes,devices))return NULL;
  CFStringRef uid=NULL;
  for(int i=0;i<bytes/sizeof(AudioDeviceID);i++){
   CFStringRef name=NULL;UInt32 n=sizeof(name);a.mSelector=kAudioObjectPropertyName;
   if(AudioObjectGetPropertyData(devices[i],&a,0,NULL,&n,&name)||!name)continue;
   int match=CFEqual(name,CFSTR("BlackHole 2ch"));CFRelease(name);
   if(match){a.mSelector=kAudioDevicePropertyDeviceUID;AudioObjectGetPropertyData(devices[i],&a,0,NULL,&n,&uid);break;}
  }
  return uid;
}
int cableAvailableNative(void){
 CFStringRef uid=cableUID();
 if(!uid)return 0;
 CFRelease(uid);
 return 1;
}
static int startOutput(void) {
    CFStringRef uid = cableUID();
    if (!uid) return 0;
    AudioStreamBasicDescription fmt = {24000, kAudioFormatLinearPCM,
        kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, 2, 1, 2, 1, 16, 0};
    int bad = AudioQueueNewOutput(&fmt, refill, NULL, NULL, NULL, 0, &queue) ||
        AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &uid, sizeof(uid));
    CFRelease(uid);
    if (bad) return 0;
    atomic_store(&renderPeak, -1);
    atomic_store(&stopping, false);
    atomic_store(&failed, false);
    // Two silent buffers give incoming packets a short head start. Do not
    // prime from the network or restart the device on every packet.
    for (int i = 0; i < 2; i++) {
        AudioQueueBufferRef b;
        if (AudioQueueAllocateBuffer(queue, voiceFrame, &b)) return 0;
        memset(b->mAudioData, 0, voiceFrame);
        b->mAudioDataByteSize = voiceFrame;
        if (AudioQueueEnqueueBuffer(queue, b, 0, NULL)) return 0;
    }
    atomic_store(&lastRender, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    return AudioQueueStart(queue, NULL) == noErr;
}

int audio(void *data, int len) {
    if (!data || len <= 0 || len > voiceCapacity || len % 2) return 0;
    if (queue) {
        uint64_t last = atomic_load(&lastRender);
        if (atomic_load(&failed) || clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - last > 750000000ULL)
            silence();
    }
    if (!queue && !startOutput()) {
        silence();
        return 0;
    }
    os_unfair_lock_lock(&voiceLock);
    voiceWrite(&voice, data, (size_t)len);
    os_unfair_lock_unlock(&voiceLock);
    return 1;
}
