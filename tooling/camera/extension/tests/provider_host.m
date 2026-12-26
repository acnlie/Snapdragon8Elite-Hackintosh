// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (c) 2026 Leo Zhang.
// Exercise the actual CMIO metadata/setter, Spectra TFE 980 NV12 (420f) validation/copy, device policy,
// lifecycle, and pattern timer without opening camera hardware.
#ifdef PIANO_CAMERA_HOST_HEAP
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

// The CI host may deny IOSurface's IOKit service. Exercise the same provider and CoreVideo operations with local buffers.
static CVReturn heapPoolCreate(CFAllocatorRef a, CFDictionaryRef options, CFDictionaryRef attributes, CVPixelBufferPoolRef *pool)
{
  NSMutableDictionary *local = [(__bridge NSDictionary *)attributes mutableCopy];
  [local removeObjectForKey:(id)kCVPixelBufferIOSurfacePropertiesKey];
  [local removeObjectForKey:(id)kCVPixelBufferMetalCompatibilityKey];
  return CVPixelBufferPoolCreate(a, options, (__bridge CFDictionaryRef)local, pool);
}
#define CVPixelBufferPoolCreate heapPoolCreate
#endif
#define main pianoCameraProviderMain
#include "../PianoCameraExtension.m"
#undef main
#include <assert.h>
#include <unistd.h>

static NSDictionary *testPixelAttributes(void)
{
#ifdef PIANO_CAMERA_HOST_HEAP
  return nil;
#else
  return @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
#endif
}

@interface OutputProbe : PianoStreamSource
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *observations;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *flags;
@property(nonatomic) uint64_t publishingSequence;
@end
@implementation OutputProbe
- (void)publish:(CVPixelBufferRef)pb ticks:(uint64_t)ticks sequence:(uint64_t)sequence drops:(uint64_t)drops
{
  self.publishingSequence = sequence;
  [super publish:pb ticks:ticks sequence:sequence drops:drops];
}
- (void)deliverSample:(CMSampleBufferRef)sample discontinuity:(CMIOExtensionStreamDiscontinuityFlags)flags hostTime:(uint64_t)ns
{
  CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sample);
  assert(!CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly));
  const size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
  const OSType subtype = CVPixelBufferGetPixelFormatType(pb);
  if (subtype == kCVPixelFormatType_32BGRA) {
    const uint8_t *bytes = CVPixelBufferGetBaseAddress(pb);
    const size_t stride = CVPixelBufferGetBytesPerRow(pb);
    for (size_t y = 0; y < h; ++y)
      for (size_t x = 0; x < w; ++x) assert(bytes[y * stride + x * 4 + 3] == 255);
  } else if (subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
    assert(CVPixelBufferGetPlaneCount(pb) == 2);
    assert(CVPixelBufferGetWidthOfPlane(pb, 0) == w && CVPixelBufferGetHeightOfPlane(pb, 0) == h);
    assert(CVPixelBufferGetWidthOfPlane(pb, 1) == w / 2 && CVPixelBufferGetHeightOfPlane(pb, 1) == h / 2);
  } else {
    assert(subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    assert(CVPixelBufferGetPlaneCount(pb) == 2);
    assert(CVPixelBufferGetWidthOfPlane(pb, 0) == w && CVPixelBufferGetHeightOfPlane(pb, 0) == h);
    assert(CVPixelBufferGetWidthOfPlane(pb, 1) == w / 2 && CVPixelBufferGetHeightOfPlane(pb, 1) == h / 2);
    for (unsigned plane = 0; plane < 2; ++plane) {
      const uint8_t *bytes = CVPixelBufferGetBaseAddressOfPlane(pb, plane);
      const size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane);
      for (size_t y = 0; y < (h >> plane); ++y) for (size_t x = 0; x < w; ++x)
        assert(bytes[y * stride + x] >= 16 && bytes[y * stride + x] <= (plane ? 240 : 235));
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
  @synchronized (self) {
    [self.flags addObject:@(flags)];
    [self.observations addObject:@{@"width": @(w), @"height": @(h), @"ns": @(ns), @"sequence": @(self.publishingSequence),
                                  @"subtype": @(subtype),
                                  @"duration": timeDictionary(CMSampleBufferGetDuration(sample))}];
  }
  [super deliverSample:sample discontinuity:flags hostTime:ns];
}
@end

@implementation PianoStreamSource (HostTest)
- (void)hostTick:(uint64_t)now
{
  dispatch_sync(_outputQueue, ^{ [self tickAtSourceTime:now]; });
}
- (void)hostSetRawBuffer:(const void *)buffer size:(size_t)size lastSequence:(uint64_t)seq
{
  _raw = (mach_vm_address_t)(uintptr_t)buffer;
  _rawSize = size;
  _lastReadSequence = seq;
}
@end

@interface SyntheticSource : OutputProbe
@property(nonatomic) uint64_t now;
- (void)feed:(uint64_t)sequence drops:(uint64_t)drops;
@end
@implementation SyntheticSource
- (BOOL)openLiveAndReturnError:(NSError **)outError { return YES; }
- (void)readLive {}
- (void)tick {} // The test drives the output queue explicitly.
- (void)publish:(CVPixelBufferRef)pb ticks:(uint64_t)ticks sequence:(uint64_t)sequence drops:(uint64_t)drops
{
  [super publish:pb ticks:CMClockConvertHostTimeToSystemUnits(CMTimeMake(self.now, NSEC_PER_SEC))
         sequence:sequence drops:drops];
}
- (IOReturn)stopLive:(PianoCameraLiveStatus *)state
{
  state->state = kPianoCameraStopped;
  state->cleanOff = 1;
  return kIOReturnSuccess;
}
- (void)feed:(uint64_t)sequence drops:(uint64_t)drops
{
  CVPixelBufferRef pb = NULL;
  assert(!CVPixelBufferCreate(kCFAllocatorDefault, kPianoPixWidth, kPianoPixHeight,
                             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                             (__bridge CFDictionaryRef)testPixelAttributes(), &pb));
  assert(!CVPixelBufferLockBaseAddress(pb, 0));
  uint8_t *yPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  const size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  for (unsigned y = 0; y < kPianoPixHeight; ++y)
    memset(yPlane + (size_t)y * yStride, (int)(sequence & 0xff), kPianoPixWidth);
  uint8_t *uvPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  const size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  for (unsigned y = 0; y < kPianoPixHeight / 2; ++y)
    memset(uvPlane + (size_t)y * uvStride, 128, kPianoPixWidth);
  CVPixelBufferUnlockBaseAddress(pb, 0);
  [self acceptSource:pb sequence:sequence drops:drops sourceNs:self.now];
  CVPixelBufferRelease(pb);
}
@end

// A client that keeps the last HOLD delivered buffers, as VideoToolbox's software H.264 encoder keeps ~15 inputs before its first
// output.
@interface HoldingProbe : OutputProbe
@property(nonatomic) NSUInteger hold;
@property(nonatomic, strong) NSMutableArray *held;
@end
@implementation HoldingProbe
- (void)deliverSample:(CMSampleBufferRef)sample discontinuity:(CMIOExtensionStreamDiscontinuityFlags)flags hostTime:(uint64_t)ns
{
  [super deliverSample:sample discontinuity:flags hostTime:ns];
  @synchronized (self) {
    [self.held addObject:(__bridge id)CMSampleBufferGetImageBuffer(sample)];
    while (self.held.count > self.hold) [self.held removeObjectAtIndex:0];
  }
}
@end

static BOOL set(PianoStreamSource *source, NSNumber *index, CMTime duration, CMTime max)
{
  CMIOExtensionStreamProperties *p = [CMIOExtensionStreamProperties streamPropertiesWithDictionary:@{}];
  p.activeFormatIndex = index;
  if (CMTIME_IS_VALID(duration)) p.frameDuration = timeDictionary(duration);
  if (CMTIME_IS_VALID(max)) p.maxFrameDuration = timeDictionary(max);
  NSError *error = nil;
  BOOL result = [source setStreamProperties:p error:&error];
  assert(result || error.code == EINVAL);
  return result;
}

static void state(PianoStreamSource *source, unsigned index, int fps, int maximumFps)
{
  CMIOExtensionStreamProperties *p = [source streamPropertiesForProperties:source.availableProperties error:NULL];
  assert(p.activeFormatIndex.unsignedIntValue == index);
  assert(!CMTimeCompare(CMTimeMakeFromDictionary((__bridge CFDictionaryRef)p.frameDuration), CMTimeMake(1, fps)));
  assert(!CMTimeCompare(CMTimeMakeFromDictionary((__bridge CFDictionaryRef)p.maxFrameDuration), CMTimeMake(1, maximumFps)));
}

static void metadata(void)
{
  // Real sensors advertise Spectra TFE 980 NV12 (420f): 1080p, 720p, VGA at 15..30 fps.
  const uint32_t realSensors[] = {kPianoCameraFront, kPianoCameraRear};
  const uint32_t expectedW[] = {1920, 1280, 640}, expectedH[] = {1080, 720, 480};
  for (unsigned i = 0; i < 2; ++i) {
    PianoStreamSource *source = [[PianoStreamSource alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:realSensors[i]];
    assert(source && source.formats.count == 3);
    for (unsigned j = 0; j < 3; ++j) {
      CMIOExtensionStreamFormat *f = source.formats[j];
      CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f.formatDescription);
      assert((uint32_t)d.width == expectedW[j] && (uint32_t)d.height == expectedH[j]);
      assert(CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
      assert(!CMTimeCompare(f.minFrameDuration, CMTimeMake(1, 30)));
      assert(!CMTimeCompare(f.maxFrameDuration, CMTimeMake(1, 15)));
      assert(!f.validFrameDurations.count);
      CFStringRef matrix = CMFormatDescriptionGetExtension(f.formatDescription, kCMFormatDescriptionExtension_YCbCrMatrix);
      assert(matrix && CFEqual(matrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4));
    }
    state(source, 0, 30, 30);
    assert(!set(source, @3, kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, @(-1), kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, @0.5, kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, @(NAN), kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, @(INFINITY), kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, @(UINT64_MAX), kCMTimeInvalid, kCMTimeInvalid));
    assert(!set(source, nil, CMTimeMake(1, 31), kCMTimeInvalid));
    assert(!set(source, nil, CMTimeMake(1, 14), kCMTimeInvalid));
    assert(!set(source, nil, kCMTimePositiveInfinity, kCMTimeInvalid));
    assert(!set(source, nil, CMTimeMake(1, 15), CMTimeMake(1, 30)));
    // Thermal downshift and upshift across formats.
    assert(set(source, @1, CMTimeMake(1, 15), kCMTimeInvalid));
    state(source, 1, 15, 15);
    assert(set(source, @2, kCMTimeInvalid, CMTimeMake(1, 30)));
    state(source, 2, 30, 30);
    assert(set(source, nil, kCMTimeInvalid, CMTimeMake(1, 15)));
    state(source, 2, 30, 15);
    assert(set(source, nil, CMTimeMake(1, 24), kCMTimeInvalid));
    state(source, 2, 24, 15);
    assert(set(source, @0, CMTimeMake(1, 30), CMTimeMake(1, 30)));
    state(source, 0, 30, 30);
  }

  // Pattern sensor (sensor == 0): 720p (420v), 1080p (420v), native (1280x720 32BGRA @15), VGA (420v).
  PianoStreamSource *pattern = [[PianoStreamSource alloc] initWithWidth:1280 height:720 sensor:0];
  assert(pattern && pattern.formats.count == 4);
  const struct { uint32_t w, h; OSType type; int maxFps; } patFmt[4] = {
    {1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 30},
    {1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 30},
    {1280, 720, kCVPixelFormatType_32BGRA, 15},
    {640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 30},
  };
  for (unsigned j = 0; j < 4; ++j) {
    CMIOExtensionStreamFormat *f = pattern.formats[j];
    CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(f.formatDescription);
    assert((uint32_t)d.width == patFmt[j].w && (uint32_t)d.height == patFmt[j].h);
    assert(CMFormatDescriptionGetMediaSubType(f.formatDescription) == patFmt[j].type);
    assert(!CMTimeCompare(f.minFrameDuration, CMTimeMake(1, patFmt[j].maxFps)));
    assert(!CMTimeCompare(f.maxFrameDuration, CMTimeMake(1, 15)));
  }
  state(pattern, 0, 30, 30);
  assert(!set(pattern, @2, CMTimeMake(1, 30), kCMTimeInvalid));
  assert(set(pattern, @2, kCMTimeInvalid, kCMTimeInvalid));
  state(pattern, 2, 15, 15);
  assert(!set(pattern, @4, kCMTimeInvalid, kCMTimeInvalid));
  assert(set(pattern, @3, CMTimeMake(1, 30), CMTimeMake(1, 30)));
  state(pattern, 3, 30, 30);
}

static void devicePolicy(void)
{
  PianoDeviceSource *front = [[PianoDeviceSource alloc] initWithName:PIANO_FRONT_NAME identifier:PIANO_FRONT_ID
      sensor:kPianoCameraFront width:kPianoPixWidth height:kPianoPixHeight
      transportType:(uint32_t)'bltn' canBeDefaultInput:YES];
  PianoDeviceSource *rear = [[PianoDeviceSource alloc] initWithName:PIANO_REAR_NAME identifier:PIANO_REAR_ID
      sensor:kPianoCameraRear width:kPianoPixWidth height:kPianoPixHeight
      transportType:(uint32_t)'othr' canBeDefaultInput:NO];
  PianoDeviceSource *pattern = [[PianoDeviceSource alloc] initWithName:PIANO_PATTERN_NAME identifier:PIANO_PATTERN_ID
      sensor:0 width:1280 height:720 transportType:(uint32_t)'othr' canBeDefaultInput:NO];
  assert(front && rear && pattern);

  NSSet<CMIOExtensionProperty> *props = front.availableProperties;
  CMIOExtensionDeviceProperties *fp = [front devicePropertiesForProperties:props error:NULL];
  CMIOExtensionDeviceProperties *rp = [rear devicePropertiesForProperties:props error:NULL];
  CMIOExtensionDeviceProperties *pp = [pattern devicePropertiesForProperties:props error:NULL];
  assert(fp.transportType.unsignedIntValue == (uint32_t)'bltn');
  assert(rp.transportType.unsignedIntValue == (uint32_t)'othr');
  assert(pp.transportType.unsignedIntValue == (uint32_t)'othr');
  assert([fp.model isEqualToString:@"Xiaomi Pad 8 Pro"]);
  assert([rp.model isEqualToString:@"Xiaomi Pad 8 Pro"]);
  assert([[fp.propertiesDictionary objectForKey:CMIOExtensionPropertyDeviceCanBeDefaultInputDevice].value boolValue] == YES);
  assert([[rp.propertiesDictionary objectForKey:CMIOExtensionPropertyDeviceCanBeDefaultInputDevice].value boolValue] == NO);
  assert([[pp.propertiesDictionary objectForKey:CMIOExtensionPropertyDeviceCanBeDefaultInputDevice].value boolValue] == NO);
}

static void invalidFrames(void)
{
  assert(![[PianoStreamSource alloc] initWithWidth:0 height:720 sensor:0]);
  assert(![[PianoStreamSource alloc] initWithWidth:1280 height:-1 sensor:0]);
  assert(![[PianoStreamSource alloc] initWithWidth:INT32_MAX height:INT32_MAX sensor:0]);
  assert(![[PianoStreamSource alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:3]);

  // Real sensors fail closed when Spectra pixel path is disabled (no legacy SW 4x4 fallback).
  gPix = NO;
  assert(![[PianoStreamSource alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:kPianoCameraFront]);
  assert(![[PianoStreamSource alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:kPianoCameraRear]);
  assert([[PianoStreamSource alloc] initWithWidth:1280 height:720 sensor:0] != nil);
  gPix = YES;

  const uint32_t stride = 1920, bytes = stride * 1080u * 3u / 2u;
  const PianoCameraLiveFrame front = {
    .version = kPianoCameraLiveVersion, .sensor = kPianoCameraFront, .slot = kPianoCameraSlots - 1,
    .width = kPianoPixWidth, .height = kPianoPixHeight, .stride = stride, .bayer = kPianoCameraNV12,
    .black = 0, .bytes = bytes, .sequence = 1, .sofTicks = 1,
  };
  const uint64_t end = (uint64_t)front.slot * kPianoCameraSlotBytes + front.bytes;
  assert(validPixFrame(&front, kPianoCameraFront, end, 0));
  assert(!validPixFrame(NULL, kPianoCameraFront, end, 0));
  assert(!validPixFrame(&front, kPianoCameraRear, end, 0));
  assert(!validPixFrame(&front, kPianoCameraFront, end - 1, 0));
  assert(!validPixFrame(&front, kPianoCameraFront, end, 1));
  PianoCameraLiveFrame bad = front;
  bad.bayer = kPianoCameraBGGR;
  assert(!validPixFrame(&bad, kPianoCameraFront, end, 0));
  bad = front; bad.width = 1280; bad.height = 720; bad.stride = 1280; bad.bytes = 1280 * 720 * 3 / 2;
  assert(!validPixFrame(&bad, kPianoCameraFront, UINT64_MAX, 0));
  bad = front; bad.slot = kPianoCameraSlots;
  assert(!validPixFrame(&bad, kPianoCameraFront, UINT64_MAX, 0));
  bad = front; bad.sofTicks = 0;
  assert(!validPixFrame(&bad, kPianoCameraFront, end, 0));
  bad = front; bad.stride = 1920; bad.bytes = bytes - 1;
  assert(!validPixFrame(&bad, kPianoCameraFront, end, 0));
}

static void copyNv12Check(void)
{
  const uint32_t stride = 2048, w = kPianoPixWidth, h = kPianoPixHeight;
  const uint32_t bytes = stride * h * 3u / 2u;
  uint8_t *ring = malloc(bytes);
  assert(ring);
  for (uint32_t y = 0; y < h; ++y)
    for (uint32_t x = 0; x < stride; ++x) ring[(size_t)y * stride + x] = (uint8_t)((x + y * 3) & 0xff);
  uint8_t *uvSrc = ring + (size_t)stride * h;
  for (uint32_t y = 0; y < h / 2; ++y)
    for (uint32_t x = 0; x < stride; ++x) uvSrc[(size_t)y * stride + x] = (uint8_t)((x * 5 + y) & 0xff);

  PianoStreamSource *source = [[PianoStreamSource alloc] initWithWidth:w height:h sensor:kPianoCameraRear];
  assert(source);
  [source hostSetRawBuffer:ring size:bytes lastSequence:0];

  PianoCameraLiveFrame frame = {
    .version = kPianoCameraLiveVersion, .sensor = kPianoCameraRear, .slot = 0,
    .width = w, .height = h, .stride = stride, .bayer = kPianoCameraNV12,
    .black = 0, .bytes = bytes, .sequence = 1, .sofTicks = 42,
  };
  CVPixelBufferRef pb = NULL;
  assert(!CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                              (__bridge CFDictionaryRef)testPixelAttributes(), &pb));
  assert([source copyNv12:&frame pixel:pb]);
  assert(!CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly));
  const uint8_t *dy = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
  const size_t dys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
  const uint8_t *duv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
  const size_t duvs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  for (uint32_t y = 0; y < h; ++y)
    assert(memcmp(dy + (size_t)y * dys, ring + (size_t)y * stride, w) == 0);
  for (uint32_t y = 0; y < h / 2; ++y)
    assert(memcmp(duv + (size_t)y * duvs, uvSrc + (size_t)y * stride, w) == 0);
  CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);

  // Reject wrong pixel subtype (video range instead of full range) or non-NV12 frame.
  PianoCameraLiveFrame rawFrame = frame;
  rawFrame.bayer = kPianoCameraGRBG;
  assert(![source copyNv12:&rawFrame pixel:pb]);
  CVPixelBufferRef wrong = NULL;
  assert(!CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              (__bridge CFDictionaryRef)testPixelAttributes(), &wrong));
  assert(![source copyNv12:&frame pixel:wrong]);
  CVPixelBufferRelease(wrong);
  CVPixelBufferRelease(pb);
  [source hostSetRawBuffer:NULL size:0 lastSequence:0];
  free(ring);
}

@interface LifecycleProbe : PianoStreamSource
@property(nonatomic, strong) dispatch_semaphore_t opening, allowOpen, stopReading;
@property(nonatomic) BOOL failOpen, reportUnclean, readFinished;
@property(nonatomic) unsigned opens, stops, closes;
@end

@implementation LifecycleProbe
- (BOOL)openLiveAndReturnError:(NSError **)outError
{
  ++self.opens;
  self.readFinished = NO;
  if (self.opening) {
    dispatch_semaphore_signal(self.opening);
    assert(!dispatch_semaphore_wait(self.allowOpen, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
  }
  return self.failOpen ? ioResult(kIOReturnNoMemory, outError) : YES;
}
- (void)readLive
{
  assert(!dispatch_semaphore_wait(self.stopReading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
  self.readFinished = YES;
}
- (IOReturn)stopLive:(PianoCameraLiveStatus *)state
{
  ++self.stops;
  state->state = kPianoCameraStopped;
  state->cleanOff = !self.reportUnclean;
  dispatch_semaphore_signal(self.stopReading);
  return kIOReturnSuccess;
}
- (void)closeLive
{
  assert(self.readFinished);
  ++self.closes;
}
@end

static void lifecycle(void)
{
  LifecycleProbe *source = [[LifecycleProbe alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:kPianoCameraFront];
  source.failOpen = YES;
  NSError *error = nil;
  assert(![source startStreamAndReturnError:&error] && error.code == kPianoAVErrorOutOfMemory);
  assert([source stopStreamAndReturnError:NULL] && source.stops == 0);
  source.failOpen = NO;
  source.stopReading = dispatch_semaphore_create(0);
  source.opening = dispatch_semaphore_create(0);
  source.allowOpen = dispatch_semaphore_create(0);
  dispatch_semaphore_t stopping = dispatch_semaphore_create(0), stopped = dispatch_semaphore_create(0);
  dispatch_group_t group = dispatch_group_create();
  dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
  dispatch_group_async(group, queue, ^{ assert([source startStreamAndReturnError:NULL]); });
  assert(!dispatch_semaphore_wait(source.opening, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
  dispatch_group_async(group, queue, ^{
    dispatch_semaphore_signal(stopping);
    assert([source stopStreamAndReturnError:NULL]);
    dispatch_semaphore_signal(stopped);
  });
  assert(!dispatch_semaphore_wait(stopping, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)));
  assert(dispatch_semaphore_wait(stopped, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)));
  dispatch_semaphore_signal(source.allowOpen);
  assert(!dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
  assert(source.opens == 2 && source.stops == 1 && source.closes == 1);

  source.opening = nil;
  for (unsigned round = 0; round < 3; ++round) {
    source.reportUnclean = round == 0;
    assert([source startStreamAndReturnError:NULL] && [source startStreamAndReturnError:NULL]);
    if (round == 0) assert(![source stopStreamAndReturnError:&error] && error.code == kIOReturnIOError);
    else assert([source stopStreamAndReturnError:NULL]);
    assert([source stopStreamAndReturnError:NULL]);
    assert(source.opens == round + 3 && source.stops == round + 2 && source.closes == round + 2);
  }
}

static void boundedPools(void)
{
  CVPixelBufferPoolRef pools[2] = {NULL, NULL};
  CVPixelBufferRef held[8] = {NULL};
  assert(!makePool(kPianoPixWidth, kPianoPixHeight, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, &pools[0]));
  assert(!makePool(640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, &pools[1]));
  for (unsigned i = 0; i < 8; ++i) { held[i] = borrowPixel(pools[i / 4], 4); assert(held[i]); }
  assert(!borrowPixel(pools[0], 4) && !borrowPixel(pools[1], 4));
  CVPixelBufferRelease(held[0]);
  held[0] = borrowPixel(pools[0], 4);
  assert(held[0]);
  for (unsigned i = 0; i < 8; ++i) CVPixelBufferRelease(held[i]);
  CVPixelBufferPoolRelease(pools[0]); CVPixelBufferPoolRelease(pools[1]);
}

static uint64_t monotonicMs(void)
{
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL;
}

static NSUInteger countMatchingWidth(OutputProbe *source, size_t width)
{
  NSUInteger matched = 0;
  @synchronized (source) {
    for (NSDictionary *frame in source.observations)
      if ([frame[@"width"] unsignedIntegerValue] == width) ++matched;
  }
  return matched;
}

static BOOL waitForCount(OutputProbe *source, NSUInteger target, size_t widthFilter, uint64_t timeoutMs)
{
  const uint64_t deadline = monotonicMs() + timeoutMs;
  for (;;) {
    NSUInteger n = widthFilter ? countMatchingWidth(source, widthFilter) : 0;
    if (!widthFilter) {
      @synchronized (source) { n = source.observations.count; }
    }
    if (n >= target) return YES;
    if (monotonicMs() >= deadline) return NO;
    usleep(10000);
  }
}

static void checkTimeline(OutputProbe *source)
{
  assert(source.flags.count == source.observations.count);
  uint64_t previous = 0;
  NSUInteger width = 0;
  CMTime duration = kCMTimeInvalid;
  for (NSUInteger i = 0; i < source.observations.count; ++i) {
    NSDictionary *frame = source.observations[i];
    const uint64_t now = [frame[@"ns"] unsignedLongLongValue];
    const NSUInteger nextWidth = [frame[@"width"] unsignedIntegerValue];
    const CMTime nextDuration = CMTimeMakeFromDictionary((__bridge CFDictionaryRef)frame[@"duration"]);
    const uint64_t interval = (uint64_t)llround(CMTimeGetSeconds(nextDuration) * NSEC_PER_SEC);
    assert(now > previous);
    const BOOL discontinuity = previous && (width != nextWidth || CMTimeCompare(duration, nextDuration) != 0 ||
                                            now - previous > PIANO_OUTPUT_MAX_SOURCE_AGE_NS + interval);
    assert(source.flags[i].unsignedIntValue == (discontinuity ? CMIOExtensionStreamDiscontinuityFlagSampleDropped :
                                                               CMIOExtensionStreamDiscontinuityFlagNone));
    previous = now;
    width = nextWidth;
    duration = nextDuration;
  }
}

static void timer(void)
{
  OutputProbe *source = [[OutputProbe alloc] initWithWidth:1280 height:720 sensor:0];
  source.observations = [NSMutableArray array];
  source.flags = [NSMutableArray array];
  for (unsigned round = 0; round < 3; ++round) {
    const int firstFps = round == 0 ? 15 : 30;
    // Pattern indices: @0=720p(420v), @1=1080p(420v), @2=native 1280x720(32BGRA@15), @3=VGA(420v).
    assert(set(source, @3, CMTimeMake(1, firstFps), CMTimeMake(1, firstFps)));
    const uint64_t startMs = monotonicMs();
    assert([source startStreamAndReturnError:NULL]);
    assert(waitForCount(source, 6, 640, 2500));
    NSUInteger firstCount = 0;
    @synchronized (source) { firstCount = source.observations.count; }
    const uint64_t elapsedMs = monotonicMs() - startMs;
    assert(firstCount >= 6 && firstCount <= elapsedMs * firstFps / 1000 + 3);
    assert(set(source, @2, kCMTimeInvalid, kCMTimeInvalid));
    assert(waitForCount(source, 3, 1280, 2500));
    const NSUInteger compatBeforeResume = countMatchingWidth(source, 640);
    assert(set(source, @3, CMTimeMake(1, 24), CMTimeMake(1, 24)));
    assert(waitForCount(source, compatBeforeResume + 3, 640, 2500));
    assert([source stopStreamAndReturnError:NULL]);
    checkTimeline(source);
    unsigned compat = 0, native = 0;
    for (NSDictionary *frame in source.observations) {
      const BOOL isCompat = [frame[@"width"] unsignedIntValue] == 640;
      const int fps = isCompat ? (native ? 24 : firstFps) : 15;
      assert(CMTimeCompare(CMTimeMakeFromDictionary((__bridge CFDictionaryRef)frame[@"duration"]), CMTimeMake(1, fps)) == 0);
      if (isCompat) { ++compat; assert([frame[@"height"] unsignedIntValue] == 480); }
      else { ++native; assert([frame[@"width"] unsignedIntValue] == 1280 && [frame[@"height"] unsignedIntValue] == 720); }
    }
    assert(compat >= 9 && native >= 3);
    [source.observations removeAllObjects];
    [source.flags removeAllObjects];
  }
}

static void encoderHold(void)
{
  // Pattern indices @3 (VGA 420v @30fps) and @2 (1280x720 BGRA @15fps).
  const unsigned indices[2] = {3, 2};
  for (unsigned k = 0; k < 2; ++k) {
    const unsigned index = indices[k];
    HoldingProbe *source = [[HoldingProbe alloc] initWithWidth:1280 height:720 sensor:0];
    source.observations = [NSMutableArray array];
    source.flags = [NSMutableArray array];
    source.held = [NSMutableArray array];
    source.hold = 18;
    const int fps = k == 0 ? 30 : 15;
    assert(set(source, @(index), CMTimeMake(1, fps), CMTimeMake(1, fps)));
    assert([source startStreamAndReturnError:NULL]);
    assert(waitForCount(source, 26, 0, k == 0 ? 4000 : 6000));
    assert([source stopStreamAndReturnError:NULL]);
    NSUInteger sent = source.observations.count;
    printf("encoder hold index=%u: %lu frames delivered while the client held the last 18\n", index, (unsigned long)sent);
    assert(sent >= 26);
    checkTimeline(source);
    [source.held removeAllObjects];
  }
}

static void poolMemory(void)
{
  const struct { int w, h; OSType type; const char *what; } pools[] = {
    {640, 480, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, "640x480 420f (VGA)"},
    {1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, "1280x720 420f (720p)"},
    {1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, "1920x1080 420f (1080p Spectra native)"},
  };
  for (unsigned p = 0; p < 3; ++p) {
    CVPixelBufferPoolRef pool = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferWidthKey: @(pools[p].w), (id)kCVPixelBufferHeightKey: @(pools[p].h),
                            (id)kCVPixelBufferPixelFormatTypeKey: @(pools[p].type), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    assert(!CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attrs, &pool));
    CVPixelBufferRef held[kPianoDeliveryBuffers];
    size_t bytes = 0;
    for (unsigned i = 0; i < kPianoDeliveryBuffers; ++i) {
      held[i] = borrowPixel(pool, kPianoDeliveryBuffers);
      assert(held[i]);
#ifdef PIANO_CAMERA_HOST_HEAP
      bytes += CVPixelBufferGetDataSize(held[i]);
#else
      bytes += IOSurfaceGetAllocSize(CVPixelBufferGetIOSurface(held[i]));
#endif
    }
    assert(!borrowPixel(pool, kPianoDeliveryBuffers));
    printf("pool bound %s: %u buffers, %.1f MB at most\n", pools[p].what, (unsigned)kPianoDeliveryBuffers, bytes / 1048576.0);
    for (unsigned i = 0; i < kPianoDeliveryBuffers; ++i) CVPixelBufferRelease(held[i]);
    CVPixelBufferPoolRelease(pool);
  }
}

static void repeatedAndStalled(void)
{
  SyntheticSource *source = [[SyntheticSource alloc] initWithWidth:kPianoPixWidth height:kPianoPixHeight sensor:kPianoCameraFront];
  source.observations = [NSMutableArray array];
  source.flags = [NSMutableArray array];
  // Active format @0 is 1080p 420f at 30 fps (source-driven).
  assert(set(source, @0, CMTimeMake(1, 30), CMTimeMake(1, 30)));
  assert([source startStreamAndReturnError:NULL]);
  const uint64_t interval = NSEC_PER_SEC / 30;
  source.now = NSEC_PER_SEC;
  [source hostTick:source.now];
  assert(source.observations.count == 0);
  uint64_t lastSourceTime = 0;
  for (unsigned sequence = 1; sequence <= 3; ++sequence) {
    source.now += interval;
    lastSourceTime = source.now;
    [source feed:sequence drops:sequence * 3]; // source-driven: publishes immediately
    source.now += interval;
    [source hostTick:source.now];               // repeats latest source frame
  }
  assert(source.observations.count == 6 && source.flags.count == 6);
  for (unsigned i = 0; i < 6; ++i) {
    assert([source.observations[i][@"sequence"] unsignedIntValue] == 1 + i / 2);
    assert([source.observations[i][@"subtype"] unsignedIntValue] == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
    assert(source.flags[i].unsignedIntValue == CMIOExtensionStreamDiscontinuityFlagNone);
  }
  source.now = lastSourceTime + PIANO_OUTPUT_MAX_SOURCE_AGE_NS;
  [source hostTick:source.now];
  assert(source.observations.count == 7 && source.flags[6].unsignedIntValue == CMIOExtensionStreamDiscontinuityFlagNone);
  ++source.now;
  [source hostTick:source.now];
  assert(source.observations.count == 7);
  source.now += interval;
  [source feed:4 drops:12];
  assert(source.observations.count == 8 && [source.observations[7][@"sequence"] unsignedIntValue] == 4);
  assert(source.flags[7].unsignedIntValue == CMIOExtensionStreamDiscontinuityFlagSampleDropped);
  source.now += interval;
  [source hostTick:source.now];
  assert(source.observations.count == 9 && source.flags[8].unsignedIntValue == CMIOExtensionStreamDiscontinuityFlagNone);
  assert([source stopStreamAndReturnError:NULL]);
  [source hostTick:source.now + interval];
  assert(source.observations.count == 9);
}

int main(void)
{
  @autoreleasepool {
    gLog = os_log_create("com.unixnu.PianoCamera", "host-tests");
    metadata();
    devicePolicy();
    invalidFrames();
    copyNv12Check();
    lifecycle();
    boundedPools();
    timer();
    repeatedAndStalled();
    encoderHold();
    poolMemory();
    puts("camera provider Spectra NV12/metadata/device-policy/copyNv12/cancellation/repeats/stall/pool-bounds/encoder-hold PASS");
  }
  return 0;
}
