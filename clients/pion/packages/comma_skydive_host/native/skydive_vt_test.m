// Standalone macOS test. Exercise the loader without a live RTC connection.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <assert.h>
#include "skydive_native.h"
#define SD_VERIFY_VT
static CMTime expected_pts;
#include "skydive_vt.h"
#include "skydive_rtc_loader.c"

int64_t sd_mono_us(void) { return (int64_t)(NSProcessInfo.processInfo.systemUptime * 1000000); }
int32_t sd_os_voice_processed(void) { return 0; }
static int reject_frame, busy, software, submitted;
static const uint8_t stamp[] = {0,0,0,1,6,42};
static int32_t accept_frame(void *h, const uint8_t *data, size_t n) {
  size_t at = sd_first_slice(data, n);
  assert(at < n && at >= sizeof stamp && !memcmp(data + at - sizeof stamp, stamp, sizeof stamp));
  if (access_unit_idr) assert(at > sizeof stamp);
  submitted++;
  return reject_frame ? -1 : busy ? -3 : 0;
}
static int32_t fallback(void *h,const uint8_t *data,size_t n,uint32_t w,uint32_t height,
                        const uint8_t *sei,size_t size) {
  software++;
  return 0;
}

static int compare_time(const void *a, const void *b) {
  int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
  return (x > y) - (x < y);
}

static void benchmark(void) {
  enum { w=1280, h=720, frames=60 };
  static uint8_t packed[w*h*4];
  CVPixelBufferRef source = NULL;
  NSDictionary *attrs = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
  assert(!CVPixelBufferCreate(NULL,w,h,kCVPixelFormatType_32BGRA,
                              (__bridge CFDictionaryRef)attrs,&source));
  assert(CVPixelBufferGetIOSurface(source));
  assert(!CVPixelBufferLockBaseAddress(source,0));
  size_t stride = CVPixelBufferGetBytesPerRow(source);
  uint8_t *base = CVPixelBufferGetBaseAddress(source);
  for (int y=0; y<h; ++y) for (int x=0; x<w; ++x) {
    uint8_t *p = base+y*stride+x*4;
    p[0]=x; p[1]=y; p[2]=x+y; p[3]=255;
  }
  CVPixelBufferUnlockBaseAddress(source,0);
  assert(!sd_os_hw_encode_pixel_buffer(source,w-1,h,0,0,0));
  sd_grid sampled, copied;
  assert(read_frame(source,&sampled,NULL));
  assert(read_frame(source,NULL,packed));
  sd_sample_grid(&copied,packed,4*w,w,h);
  assert(!memcmp(&sampled,&copied,sizeof copied));
  int64_t times[2][frames], sums[2]={0};
  for (int i=0; i<frames+4; ++i) for (int j=0; j<2; ++j) {
    int direct = (i+j)%2;
    expected_pts = CMTimeMake(2000000+(2*i+j)*100000,1000000);
    int64_t start = sd_mono_us();
    if (direct) {
      assert(read_frame(source,&sampled,NULL));
      assert(sd_os_hw_encode_pixel_buffer(source,w,h,i==0,0,expected_pts.value));
    } else {
      assert(read_frame(source,NULL,packed));
      sd_sample_grid(&sampled,packed,4*w,w,h);
      assert(sd_os_hw_encode_h264(packed,w,h,i==0,0,expected_pts.value));
    }
    int64_t elapsed = sd_mono_us()-start;
    assert(!memcmp(&sampled,&copied,sizeof copied));
    if (i>=4) {
      times[direct][i-4]=elapsed;
      sums[direct]+=elapsed;
    }
    assert(sd_rtc_push_video_bgra(packed,packed,sizeof packed,w,h,stamp,sizeof stamp)==0);
  }
  for (int i=0; i<2; ++i) {
    qsort(times[i],frames,sizeof(int64_t),compare_time);
    printf("%s 1280x720 n=60 mean=%.4fms p95=%.4fms\n",i?"direct":"copy",
           sums[i]/60000.,times[i][56]/1000.);
  }
  expected_pts = CMTimeAdd(expected_pts,CMTimeMake(100000,1000000));
  assert(sd_os_hw_encode_pixel_buffer(source,w,h,1,0,expected_pts.value));
  reject_frame = 1;
  borrowed_frame = CVPixelBufferRetain(source);
  memset(packed,0,sizeof packed);
  assert(!sd_os_materialize_bgra(packed,w,h,1));
  assert(sd_rtc_push_video_bgra(packed,packed,sizeof packed,w,h,stamp,sizeof stamp)==0);
  assert(!vt && !access_unit && request_idr);
  assert(software==2 && packed[4]==1 && packed[4*w+1]==1);
  finish_frame();
  CVPixelBufferRelease(source);
  close_hw_enc();
}
#include "skydive_mac_exclude.h"

static void test_companion_windows(void) {
  assert(sd_is_companion_qcc_window(5,3,3,1,"Quick Control Computer",NULL,NULL));
  assert(!sd_is_companion_qcc_window(5,3,3,1,"Comma",NULL,NULL));
  assert(!sd_is_companion_qcc_window(5,3,3,1,NULL,NULL,NULL));
  assert(sd_is_companion_qcc_window(5,3,6,3,NULL,"surf.comma.QuickChatHost",NULL));
  assert(sd_is_companion_qcc_window(5,3,6,3,NULL,NULL,"QuickChatHost"));
  assert(sd_is_companion_qcc_window(5,3,6,3,NULL,NULL,"Comma Quick Chat"));
  assert(!sd_is_companion_qcc_window(5,3,6,4,NULL,NULL,"QuickChatHost"));
  assert(!sd_is_companion_qcc_window(5,3,5,3,NULL,NULL,"QuickChatHost"));
  assert(!sd_is_companion_qcc_window(5,3,6,3,NULL,"surf.comma","Comma"));
  assert(!sd_is_companion_qcc_window(5,1,6,1,NULL,NULL,"QuickChatHost"));
  assert(!sd_is_companion_qcc_window(5,0,0,0,"Quick Control Computer",NULL,NULL));
}

static void test_companion_snapshots(void) {
  assert(!companion_sig_from_ids([NSMutableArray array]));
  uint64_t one = companion_sig_from_ids([NSMutableArray arrayWithObject:@17]);
  uint64_t both = companion_sig_from_ids([NSMutableArray arrayWithObjects:@17,@23,nil]);
  assert(one && both && one != both);
  assert(both == companion_sig_from_ids([NSMutableArray arrayWithObjects:@23,@17,nil]));
  unsigned retries = 0;
  assert(companion_needs_retry(one,0,&retries));
  assert(!companion_needs_retry(one,one,&retries) && !retries);
  assert(companion_needs_retry(both,one,&retries));
  assert(!companion_needs_retry(0,both,&retries) && !retries);
  for (unsigned i = 1; i < 5; ++i)
    assert(companion_needs_retry(both,one,&retries) && retries == i);
  assert(!companion_needs_retry(both,one,&retries) && !retries);
  assert(companion_needs_retry(both,0,&retries));
  assert(!companion_needs_retry(0,0,&retries) && !retries);
}

int main(void) {
  @autoreleasepool { test_companion_snapshots(); }
  test_companion_windows();
  @autoreleasepool {
    static uint8_t pixels[320*192*4];
    h264=accept_frame;
    g_push_video=fallback;
    request_idr=1;
    for (int i=0;i<3;i++) {
      memset(pixels,i*60,sizeof pixels);
      busy=i==1;
      expected_pts = CMTimeMake(1234567+i*100000,1000000);
      assert(sd_os_hw_encode_h264(pixels,320,192,request_idr,i ? 800000+i*200000 : 0,expected_pts.value));
      CFStringRef keys[] = {kVTCompressionPropertyKey_ColorPrimaries, kVTCompressionPropertyKey_TransferFunction,
                            kVTCompressionPropertyKey_YCbCrMatrix};
      CFStringRef expected[] = {kCVImageBufferColorPrimaries_ITU_R_709_2,
                                kCVImageBufferTransferFunction_ITU_R_709_2,
                                kCVImageBufferYCbCrMatrix_ITU_R_709_2};
      for (int k=0; k<3; ++k) {
        CFTypeRef value = NULL;
        assert(!VTSessionCopyProperty(vt,keys[k],NULL,&value));
        assert(value && CFEqual(value,expected[k]));
        CFRelease(value);
      }
      CFTypeRef interval = NULL;
      assert(!VTSessionCopyProperty(vt,kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,NULL,&interval));
      assert(interval && CFEqual(interval,(__bridge CFNumberRef)@6));
      CFRelease(interval);
      VTCompressionSessionRef encoder=vt;
      const UInt8 *p=CFDataGetBytePtr(access_unit);
      long size=CFDataGetLength(access_unit);
      unsigned mask=0;
      for (long j=0;j+4<size;j++)
        if (!memcmp(p+j,prefix,4)) mask |= 1u<<(p[j+4]&31);
      printf("VT frame %d: %ld bytes, NAL mask %x\n",i,size,mask);
      if (i!=1) assert((mask&0x1a0)==0x1a0);
      int rc=sd_rtc_push_video_bgra(pixels,pixels,sizeof pixels,320,192,stamp,sizeof stamp);
      assert(rc==(busy ? -3 : 0) && software==0 && vt==encoder);
      assert(!access_unit && request_idr==busy);
    }
    assert(sd_rtc_push_video_bgra(pixels,pixels,sizeof pixels,320,192,stamp,sizeof stamp)==0);
    assert(submitted==3 && software==1);
    close_hw_enc();
    benchmark();
  }
  return 0;
}
