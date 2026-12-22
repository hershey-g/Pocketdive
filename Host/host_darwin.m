// SPDX-License-Identifier: GPL-3.0-only
#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#import <ImageIO/ImageIO.h>
#include <stdatomic.h>

typedef struct {
    CGDirectDisplayID id;
    CGSize bounds;
    SCContentFilter *filter;
} DisplayCapture;

static void clearCapture(DisplayCapture *capture) {
    [capture->filter release];
    *capture = (DisplayCapture){0};
}

static BOOL prepareCapture(DisplayCapture *capture, CGDirectDisplayID target, bool bounded) {
    CGSize bounds = bounded ? CGDisplayBounds(target).size : CGSizeZero;
    if (capture->filter && capture->id == target && CGSizeEqualToSize(capture->bounds, bounds)) return YES;

    clearCapture(capture);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES
        completionHandler:^(SCShareableContent *content, NSError *error) {
            for (SCDisplay *display in content.displays) {
                if (display.displayID != target || display.width <= 0 || display.height <= 0) continue;
                capture->id = target;
                capture->bounds = bounds;
                capture->filter = [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
                break;
            }
            dispatch_semaphore_signal(done);
        }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    return capture->filter != nil;
}

static CGImageRef copyScreenshot(DisplayCapture *capture, bool detail, bool bounded) {
    CGRect rect = capture->filter.contentRect;
    if (rect.size.width < 1 || rect.size.height < 1) return NULL;
    // Detail mode uses backing pixels up to a bounded long edge.
    CGFloat scale = detail
        ? MIN(capture->filter.pointPixelScale, 2560 / MAX(rect.size.width, rect.size.height))
        : MIN(1, 1280 / rect.size.width);
    // A private frame stays within 2160 high, including when it combines displays.
    if (bounded) scale = MIN(scale, 2160 / rect.size.height);
    SCStreamConfiguration *config = [[[SCStreamConfiguration alloc] init] autorelease];
    config.width = MAX(1, lround(rect.size.width * scale));
    config.height = MAX(1, lround(rect.size.height * scale));
    config.showsCursor = YES;
    __block CGImageRef image = NULL;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:capture->filter configuration:config
        completionHandler:^(CGImageRef result, NSError *error) {
            if (result) image = CGImageRetain(result);
            dispatch_semaphore_signal(done);
        }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    dispatch_release(done);
    if (!image) clearCapture(capture);
    return image;
}

static void *encodeJPEG(CGImageRef image, int *size, NSNumber *quality, NSUInteger byteLimit) {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData(
        (CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
    if (!destination) return NULL;
    CGImageDestinationAddImage(destination, image,
        (CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality:quality});
    BOOL encoded = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    if (!encoded || data.length > byteLimit) return NULL;

    void *buffer = malloc(data.length);
    if (buffer) {
        memcpy(buffer, data.bytes, data.length);
        *size = (int)data.length;
    }
    return buffer;
}

void *grab(int *size, unsigned int requested, int detail, int limit) {
    static DisplayCapture capture;
    @autoreleasepool {
        if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) return NULL;
        CGDirectDisplayID target = requested ? requested : CGMainDisplayID();
        if (!prepareCapture(&capture, target, false)) return NULL;
        CGImageRef image = copyScreenshot(&capture, detail, false);
        if (!image) return NULL;

        void *jpeg = encodeJPEG(image, size, detail ? @0.76 : @0.64, (NSUInteger)limit);
        CGImageRelease(image);
        return jpeg;
    }
}

static CGDirectDisplayID secondaryDisplay(CGDirectDisplayID main) {
    uint32_t count = 0;
    if (CGGetActiveDisplayList(0, NULL, &count) != kCGErrorSuccess || count < 2) return kCGNullDirectDisplay;
    CGDirectDisplayID *displays = calloc(count, sizeof(*displays));
    if (!displays) return kCGNullDirectDisplay;

    CGDirectDisplayID secondary = kCGNullDirectDisplay;
    if (CGGetActiveDisplayList(count, displays, &count) == kCGErrorSuccess) {
        for (uint32_t i = 0; i < count; i++) {
            if (displays[i] != main && CGDisplayMirrorsDisplay(displays[i]) == kCGNullDirectDisplay) {
                secondary = displays[i];
                break;
            }
        }
    }
    free(displays);
    return secondary;
}

static CGImageRef copyDisplayPair(CGImageRef primary, CGImageRef secondary, size_t gap) {
    size_t primaryWidth = CGImageGetWidth(primary);
    size_t primaryHeight = CGImageGetHeight(primary);
    size_t secondaryWidth = CGImageGetWidth(secondary);
    size_t secondaryHeight = CGImageGetHeight(secondary);
    size_t width = primaryWidth + gap + secondaryWidth;
    size_t height = MAX(primaryHeight, secondaryHeight);
    if (width > 12000000 / height) return NULL;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!colorSpace) return NULL;
    CGContextRef canvas = CGBitmapContextCreate(NULL, width, height, 8, 0, colorSpace,
        (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGColorSpaceRelease(colorSpace);
    if (!canvas) return NULL;

    CGContextSetRGBFillColor(canvas, 0, 0, 0, 1);
    CGContextFillRect(canvas, CGRectMake(0, 0, width, height));
    CGContextDrawImage(canvas, CGRectMake(0, (height - primaryHeight) / 2, primaryWidth, primaryHeight), primary);
    CGContextDrawImage(canvas, CGRectMake(primaryWidth + gap, (height - secondaryHeight) / 2,
        secondaryWidth, secondaryHeight), secondary);

    CGImageRef image = CGBitmapContextCreateImage(canvas);
    CGContextRelease(canvas);
    return image;
}

static void *encodePrivateJPEG(CGImageRef image, int *size, bool detail) {
    const NSUInteger byteLimit = 8 * 1024 * 1024;
    if (CGImageGetWidth(image) > 12000000 / CGImageGetHeight(image)) return NULL;
    void *jpeg = encodeJPEG(image, size, detail ? @0.76 : @0.64, byteLimit);
    if (!jpeg) jpeg = encodeJPEG(image, size, @0.45, byteLimit);
    return jpeg;
}

// Mode values are shared with displayMode in main.go.
enum { PrivateMain, PrivateSecond, PrivatePair };
int activePairhopDisplay(unsigned int id) { return id != kCGNullDirectDisplay && CGDisplayIsActive(id); }
unsigned int legacyPairhopSecondDisplay(void) { return secondaryDisplay(CGMainDisplayID()); }
void *grabPrivate(int *size, int *displayCount, int mode, bool detail, bool allowSecond,
                  unsigned int exactSecond, unsigned int *actualDisplay) {
    static DisplayCapture primaryCapture, secondaryCapture;
    @autoreleasepool {
        *displayCount = 1;
        *actualDisplay = kCGNullDirectDisplay;
        if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) return NULL;
        CGDirectDisplayID main = CGMainDisplayID();
        CGDirectDisplayID secondary = kCGNullDirectDisplay;
        if (exactSecond != kCGNullDirectDisplay) {
            if (exactSecond != main && CGDisplayIsActive(exactSecond) && !CGDisplayIsInMirrorSet(exactSecond))
                secondary = exactSecond;
        } else if (allowSecond) {
            secondary = secondaryDisplay(main);
        }
        if (!secondary) clearCapture(&secondaryCapture);
        bool secondReady = secondary && prepareCapture(&secondaryCapture, secondary, true);
        *displayCount = secondReady ? 2 : 1;
        CGImageRef secondaryImage = secondReady && mode != PrivateMain
            ? copyScreenshot(&secondaryCapture, detail, true) : NULL;
        if (mode != PrivateMain && !secondaryImage) *displayCount = 1;
        if (mode == PrivateSecond && secondaryImage) {
            void *jpeg = encodePrivateJPEG(secondaryImage, size, detail);
            CGImageRelease(secondaryImage);
            secondaryImage = NULL;
            if (jpeg) {
                *actualDisplay = secondary;
                return jpeg;
            }
            *displayCount = 1;
        }

        CGImageRef primaryImage = prepareCapture(&primaryCapture, main, true)
            ? copyScreenshot(&primaryCapture, detail, true) : NULL;
        if (!primaryImage) {
            if (secondaryImage) CGImageRelease(secondaryImage);
            return NULL;
        }
        void *jpeg = NULL;
        if (secondaryImage) {
            CGImageRef pair = copyDisplayPair(primaryImage, secondaryImage, detail ? 32 : 16);
            CGImageRelease(secondaryImage);
            if (pair) {
                jpeg = encodePrivateJPEG(pair, size, detail);
                CGImageRelease(pair);
            }
            if (!jpeg) *displayCount = 1;
        }
        if (!jpeg) jpeg = encodePrivateJPEG(primaryImage, size, detail);
        CGImageRelease(primaryImage);
        if (jpeg && mode == PrivateMain) *actualDisplay = main;
        return jpeg;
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
