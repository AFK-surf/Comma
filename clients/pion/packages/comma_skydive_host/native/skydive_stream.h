// All frame publication and stream identity changes use g_sck_lock. Retaining
// only one surface leaves room for the compositor to recycle its other slots.
static CVPixelBufferRef latest_surface;
static int64_t g_sck_received_mono_us;
static uint64_t stream_epoch;
static int64_t filter_since;
static int64_t stream_started, stream_retry;
static SCStream *stream API_AVAILABLE(macos(12.3));

API_AVAILABLE(macos(12.3))
@interface SDStreamOutput : NSObject <SCStreamOutput, SCStreamDelegate>
@end
static dispatch_queue_t output_queue;
static SDStreamOutput *sink API_AVAILABLE(macos(12.3));

static void stop_stream(void) {
  if (@available(macOS 12.3, *)) {
    SCStream *old = stream;
    stream = nil;
    if (old) {
      dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [old stopCaptureWithCompletionHandler:nil];
      });
#if !__has_feature(objc_arc)
      [old release];
#endif
    }
  }
}

static void stream_error(SCStream *sender) API_AVAILABLE(macos(12.3)) {
  os_unfair_lock_lock(&g_sck_lock);
  if (sender == stream) {
    stop_stream();
    stream_retry = sd_mono_us() + 5000000;
  }
  os_unfair_lock_unlock(&g_sck_lock);
}

@implementation SDStreamOutput
- (void)stream:(SCStream *)sender didStopWithError:(NSError *)error {
  stream_error(sender);
}
- (void)stream:(SCStream *)sender didOutputSampleBuffer:(CMSampleBufferRef)sample
        ofType:(SCStreamOutputType)type {
  int64_t received = sd_mono_us();
  if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
  CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sample);
  if (!pixels) return;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, false);
  if (attachments && CFArrayGetCount(attachments)) {
    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(attachments, 0);
    if ([info[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
  }
  CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
  CMTime age = CMTimeConvertScale(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts),
                                  1000000, kCMTimeRoundingMethod_Default);
  if (!CMTIME_IS_NUMERIC(pts) || CMTimeCompare(pts,kCMTimeZero) <= 0 ||
      !CMTIME_IS_NUMERIC(age) || age.value < -5000 || age.value >= received) return;
  int64_t mono = capture_sample_us(received, received, 1, age.value);
  os_unfair_lock_lock(&g_sck_lock);
  if (sender == stream && stream_epoch == g_overlay_epoch && mono >= filter_since &&
      g_filter_epoch == g_overlay_epoch && received > g_sck_received_mono_us) {
    clear_frame(NO);
    latest_surface = CVPixelBufferRetain(pixels);
    g_sck_received_mono_us = received;
    g_sck_requested_us = received;
    g_sck_latest_mono_us = mono;
    g_sck_latest_wall_ms = sd_now_ms() - (received - mono) / 1000;
    ++g_sck_latest_seq;
  }
  os_unfair_lock_unlock(&g_sck_lock);
}
@end

static BOOL receive_stream(SCContentFilter *filter, SCStreamConfiguration *config,
                           uint64_t epoch) API_AVAILABLE(macos(12.3)) {
  os_unfair_lock_lock(&g_sck_lock);
  if (epoch != g_overlay_epoch || sd_mono_us() < stream_retry) {
    os_unfair_lock_unlock(&g_sck_lock);
    return NO;
  }
  if (!sink) sink = [[SDStreamOutput alloc] init];
  if (!output_queue) output_queue = dispatch_queue_create("surf.cue.skydive.sck", DISPATCH_QUEUE_SERIAL);
  SCStream *next = [[SCStream alloc] initWithFilter:filter configuration:config delegate:sink];
  if (![next addStreamOutput:sink type:SCStreamOutputTypeScreen
      sampleHandlerQueue:output_queue error:NULL]) {
#if !__has_feature(objc_arc)
    [next release];
#endif
    stream_retry = sd_mono_us() + 5000000;
    os_unfair_lock_unlock(&g_sck_lock);
    return NO;
  }
  stream = next;
  stream_epoch = epoch;
  filter_since = 0;
  stream_started = sd_mono_us();
  [next startCaptureWithCompletionHandler:^(NSError *error) {
    if (error) stream_error(next);
  }];
  g_sck_inflight = NO;
  os_unfair_lock_unlock(&g_sck_lock);
  return YES;
}
