// The capture worker owns the encoder. The pump borrows its output under the
// same lifetime as cap.pixels, then adds the timestamp SEI before submission.
static VTCompressionSessionRef vt;
static int vt_w, vt_h;
static int64_t retry_hw;
static int hw_failures;
static CFMutableDataRef access_unit;
static BOOL access_unit_idr;
static int32_t request_idr;
static uint32_t target_rate, vt_bitrate;
static const uint8_t prefix[] = {0,0,0,1};

static void discard_access_unit(void) {
  if (!access_unit) return;
  CFRelease(access_unit);
  access_unit = NULL;
  // Any picture encoded but not delivered breaks the reference chain.
  request_idr = 1;
}

static void close_hw_enc(void) {
  if (vt) {
    VTCompressionSessionInvalidate(vt);
    CFRelease(vt);
    vt = NULL;
  }
  discard_access_unit();
}

static void vt_output(void *ctx, void *frame, OSStatus status, VTEncodeInfoFlags flags,
                      CMSampleBufferRef sample) {
  if (status || !sample || (flags & kVTEncodeInfo_FrameDropped)) return;
#ifdef SD_VERIFY_VT
  assert(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sample), expected_pts) == 0);
#endif
  CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
  if (!fmt || !block) return;
  size_t count = 0, size = CMBlockBufferGetDataLength(block);
  int length = 0;
  if (!size || size > 8000000 || CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        fmt, 0, NULL, NULL, &count, &length) || length != 4) return;
  CFMutableDataRef out = CFDataCreateMutable(NULL, 0);
  if (!out) return;
  BOOL idr = NO;
  for (size_t pos = 0; pos < size;) {
    uint32_t be;
    if (CMBlockBufferCopyDataBytes(block, pos, 4, &be)) goto bad;
    size_t n = CFSwapInt32BigToHost(be);
    pos += 4;
    uint8_t type;
    if (!n || n > size-pos || CMBlockBufferCopyDataBytes(block, pos, 1, &type)) goto bad;
    if ((type & 31) == 5) {
      idr = YES;
      for (size_t i = 0; i < count; i++) {
        const uint8_t *data;
        size_t len;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt,i,&data,&len,NULL,NULL)) goto bad;
        CFDataAppendBytes(out, prefix, 4);
        CFDataAppendBytes(out, data, len);
      }
      count = 0;
    }
    CFDataAppendBytes(out, prefix, 4);
    CFIndex at = CFDataGetLength(out);
    CFDataIncreaseLength(out, n);
    if (CMBlockBufferCopyDataBytes(block,pos,n,CFDataGetMutableBytePtr(out)+at)) goto bad;
    pos += n;
  }
  discard_access_unit();
  access_unit_idr = idr;
  access_unit = out;
  return;
bad:
  CFRelease(out);
}

static BOOL prepare_vt(int w, int h, int *force_idr, uint32_t bitrate_bps, int64_t capture_us) {
  static int64_t last_capture;
  static double expected;
  discard_access_unit();
  if (sd_mono_us() < retry_hw) return NO;
  if (vt && (w != vt_w || h != vt_h)) close_hw_enc();
  if (!vt) {
    NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder:@YES};
    NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),
                             (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    if (VTCompressionSessionCreate(NULL,w,h,kCMVideoCodecType_H264,(__bridge CFDictionaryRef)spec,
          (__bridge CFDictionaryRef)attrs,NULL,vt_output,NULL,&vt)) return NO;
    vt_w = w; vt_h = h; vt_bitrate = 0; last_capture = 0; expected = 0;
    if (VTSessionSetProperty(vt,kVTCompressionPropertyKey_ProfileLevel,kVTProfileLevel_H264_Baseline_AutoLevel) ||
        VTSessionSetProperty(vt,kVTCompressionPropertyKey_RealTime,kCFBooleanTrue) ||
        VTSessionSetProperty(vt,kVTCompressionPropertyKey_AllowFrameReordering,kCFBooleanFalse)) return NO;
    if (VTSessionSetProperty(vt,kVTCompressionPropertyKey_ColorPrimaries,kCVImageBufferColorPrimaries_ITU_R_709_2) ||
        VTSessionSetProperty(vt,kVTCompressionPropertyKey_TransferFunction,kCVImageBufferTransferFunction_ITU_R_709_2) ||
        VTSessionSetProperty(vt,kVTCompressionPropertyKey_YCbCrMatrix,kCVImageBufferYCbCrMatrix_ITU_R_709_2)) return NO;
    VTSessionSetProperty(vt,kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,(__bridge CFNumberRef)@6);
    *force_idr = 1;
  }
  uint32_t rate = sd_hw_rate(w,h,bitrate_bps);
  double fps = last_capture && capture_us - last_capture >= 1500000 ? 0.5 : 10.0;
  last_capture = capture_us;
  if (fps != expected &&
      !VTSessionSetProperty(vt,kVTCompressionPropertyKey_ExpectedFrameRate,(__bridge CFNumberRef)@(fps)))
    expected = fps;
  if (rate != vt_bitrate) {
    NSArray *limits = @[@(rate / 4), @1];
    VTSessionSetProperty(vt,kVTCompressionPropertyKey_DataRateLimits,(__bridge CFArrayRef)limits);
    if (!VTSessionSetProperty(vt,kVTCompressionPropertyKey_AverageBitRate,(__bridge CFNumberRef)@(rate)))
      vt_bitrate = rate;
  }
  return YES;
}

static BOOL encode_vt(CVPixelBufferRef pixels, int force_idr, int64_t capture_us) {
  NSDictionary *options = force_idr ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame:@YES} : nil;
  OSStatus rc = VTCompressionSessionEncodeFrame(vt,pixels,CMTimeMake(capture_us,1000000),
                    kCMTimeInvalid,(__bridge CFDictionaryRef)options,NULL,NULL);
  return !rc && !VTCompressionSessionCompleteFrames(vt,kCMTimeInvalid) && access_unit;
}

static BOOL matches_vt(CVPixelBufferRef pixels, int w, int h) {
  return pixels && CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA &&
    CVPixelBufferGetWidth(pixels) == (size_t)w && CVPixelBufferGetHeight(pixels) == (size_t)h;
}

static BOOL sd_os_hw_encode_pixel_buffer(CVPixelBufferRef pixels, int w, int h, int force_idr, uint32_t bitrate_bps, int64_t capture_us) {
  return matches_vt(pixels,w,h) && prepare_vt(w,h,&force_idr,bitrate_bps,capture_us) &&
    encode_vt(pixels,force_idr,capture_us);
}

static BOOL sd_os_hw_encode_h264(uint8_t *bgra, int w, int h, int force_idr, uint32_t bitrate_bps, int64_t capture_us) {
  if (!prepare_vt(w,h,&force_idr,bitrate_bps,capture_us)) return NO;
  CVPixelBufferRef pixels = NULL;
  CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(vt);
  if (!pool || CVPixelBufferPoolCreatePixelBuffer(NULL,pool,&pixels)) return NO;
  if (CVPixelBufferLockBaseAddress(pixels,0)) { CVPixelBufferRelease(pixels); return NO; }
  uint8_t *dst = CVPixelBufferGetBaseAddress(pixels);
  size_t stride = CVPixelBufferGetBytesPerRow(pixels);
  size_t row = (size_t)w * 4;
  if (!dst || stride < row) {
    CVPixelBufferUnlockBaseAddress(pixels,0);
    CVPixelBufferRelease(pixels);
    return NO;
  }
  for (int y=0; y<h; y++) memcpy(dst+(size_t)y*stride,bgra+(size_t)y*row,row);
  CVPixelBufferUnlockBaseAddress(pixels,0);
  BOOL ok = encode_vt(pixels,force_idr,capture_us);
  CVPixelBufferRelease(pixels);
  return ok;
}

// Borrow the source until finish. A rejected H.264 submission may still
// need the same frame in packed BGRA for OpenH264.
static CVPixelBufferRef borrowed_frame;
static BOOL read_frame(CVPixelBufferRef pixels, sd_grid *grid, uint8_t *dst) {
  if (CVPixelBufferLockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly)) return NO;
  const uint8_t *src = CVPixelBufferGetBaseAddress(pixels);
  size_t stride = CVPixelBufferGetBytesPerRow(pixels);
  size_t w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels);
  BOOL ok = src && stride >= 4*w;
  if (ok && grid) sd_sample_grid(grid,src,stride,(int)w,(int)h);
  if (ok && dst) for (size_t y=0; y<h; y++) memcpy(dst+y*w*4,src+y*stride,w*4);
  CVPixelBufferUnlockBaseAddress(pixels,kCVPixelBufferLock_ReadOnly);
  return ok;
}

int32_t sd_os_materialize_bgra(uint8_t *dst, int w, int h, int len) {
  if (!borrowed_frame) return 1;
  return matches_vt(borrowed_frame,w,h) && (int64_t)w*h*4 <= len &&
    read_frame(borrowed_frame,NULL,dst);
}

static void finish_frame(void) {
  if (borrowed_frame) CVPixelBufferRelease(borrowed_frame);
  borrowed_frame = NULL;
  discard_access_unit();
}

int32_t sd_os_submit_h264(void *session, const uint8_t *sei, int32_t len,
                         int32_t (*push)(void *,const uint8_t *,size_t)) {
  CFMutableDataRef au = access_unit;
  access_unit = NULL;
  if (!au) return -1;
  if (sei && len > 0) {
    size_t at = sd_first_slice(CFDataGetBytePtr(au), CFDataGetLength(au));
    CFDataReplaceBytes(au, CFRangeMake((CFIndex)at, 0), sei, len);
  }
  int rc = push(session,CFDataGetBytePtr(au),CFDataGetLength(au));
  CFRelease(au);
  if (!rc) sd_hw_submitted(&request_idr,&hw_failures,access_unit_idr);
  if (rc) {
    sd_hw_failure(&request_idr,&retry_hw,&hw_failures,sd_mono_us(),rc == -3);
    if (rc != -3) close_hw_enc();
  }
  return rc;
}
