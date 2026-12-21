// Build as a standalone C test on Linux.
#include <assert.h>
#include "skydive_speaker.h"
#include "skydive_native.h"

static int sd_frame_diff_pct(const uint8_t *a, const uint8_t *b, int w, int h) {
  sd_grid first, second;
  sd_sample_grid(&first,a,w*4,w,h);
  sd_sample_grid(&second,b,w*4,w,h);
  return sd_grid_diff(&first,&second);
}

static void keyboard_layouts(void) {
  const unsigned codes[] = {0,12,6,13,16};
  const char *layouts[] = {"aqzwy","qawzy","aqywz"};
  for (int i=0; i<3; ++i) {
    sd_layout map = {0};
    for (int j=0; j<5; ++j) sd_map_key(&map,layouts[i][j],codes[j],0);
    assert(map.keys['a'].code_plus_one == (i==1 ? 13 : 1));
    assert(map.keys['q'].code_plus_one == (i==1 ? 1 : 13));
    assert(map.keys[sd_key_char('Z')].code_plus_one == (i==1 ? 14 : i==2 ? 17 : 7));
    assert(map.keys['w'].code_plus_one == (i==1 ? 7 : 14));
    assert(map.keys['y'].code_plus_one == (i==2 ? 7 : 17));
    assert(!map.keys['-'].code_plus_one);
    sd_map_key(&map,';',41,1);
    assert(sd_auto_shift(map.keys[';'],';',0));
    sd_map_key(&map,';',43,0);
    assert(!map.keys[';'].shift && map.keys[';'].code_plus_one==44);
  }
  // German @ requires AltGr, + is unshifted, / and UK @ need Shift.
  assert(!sd_scan_key(0x651).code_plus_one);
  assert(!sd_auto_shift(sd_scan_key(0xbb),'+',0));
  assert(sd_auto_shift(sd_scan_key(0x137),'/',0));
  assert(sd_auto_shift(sd_scan_key(0x1de),'@',0));
  assert(sd_auto_shift(sd_scan_key(0x131),'1',0));
  assert(!sd_scan_key(-1).code_plus_one && !sd_scan_key(0x641).code_plus_one);
  assert(sd_scan_key(0xba).code_plus_one==0xbb);
  assert(sd_auto_shift(sd_scan_key(0x1ba),';',0));
  assert(!sd_auto_shift(sd_scan_key(0x1ba),';',1));
  assert(!sd_auto_shift(sd_scan_key(0x15a),'z',0));
}

static void windows_media(void) {
  assert(!sd_win_mic_denied(NULL) && !sd_win_mic_denied(L"") && !sd_win_mic_denied(L"Allow"));
  assert(!sd_win_mic_denied(L"Den") && !sd_win_mic_denied(L"DenyAll"));
  assert(sd_win_mic_denied(L"Deny") && sd_win_mic_denied(L"dEnY"));
  assert(sd_hw_rate(32,24,0)==500000 && sd_hw_rate(3840,2160,0)==3200000);
  assert(sd_hw_rate(1280,720,0)==3118694 && sd_hw_rate(1280,720,420000)==420000);
  int32_t idr=0;
  int64_t retry=0;
  int failures=0;
  const int64_t deadlines[]={5000100,20000100,80000100,INT64_MAX,INT64_MAX};
  for (size_t i=0; i<sizeof deadlines/sizeof *deadlines; ++i) {
    sd_hw_failure(&idr,&retry,&failures,100,0);
    assert(idr && retry==deadlines[i]);
    int count=failures;
    idr=0;
    sd_hw_failure(&idr,&retry,&failures,101,1);
    assert(idr && retry==deadlines[i] && failures==count);
  }
  sd_hw_submitted(&idr,&failures,1);
  assert(!idr && failures==0);
  sd_hw_failure(&idr,&retry,&failures,100,0);
  assert(retry==deadlines[0]);

  const uint8_t full[]={0,0,0,1,103,11,0,0,1,104,22,0,0,0,1,101,33};
  const uint8_t sei[]={0,0,1,6,42};
  uint8_t out[sizeof full+sizeof sei];
  for (size_t offset=0; offset<=11; offset+=offset ? 5 : 6) {
    size_t n=sd_annex_b(out,sizeof out,full+offset,sizeof full-offset,full,11,sei,sizeof sei,&idr);
    assert(idr && n==sizeof out && sd_first_slice(out,n)==16);
    assert(!memcmp(out,full,11) && !memcmp(out+11,sei,sizeof sei) && !memcmp(out+16,full+11,6));
  }
  uint8_t sps_only[]={0,0,0,1,103,11,0,0,0,1,101,33};
  assert(sd_annex_b(out,sizeof out,sps_only,sizeof sps_only,full,11,NULL,0,&idr)==sizeof full);
  assert(idr && !memcmp(out,full,sizeof full));
  assert(!sd_annex_b(out,sizeof out,full+11,6,NULL,0,NULL,0,&idr));
  assert(!sd_annex_b(out,sizeof out-1,full,sizeof full,NULL,0,sei,sizeof sei,&idr));
  assert(!sd_annex_b(out,sizeof out,full,11,NULL,0,NULL,0,&idr));
  const uint8_t delta[]={0,0,1,9,16,0,0,1,65,88};
  assert(sd_annex_b(out,sizeof out,delta,sizeof delta,full,11,sei,sizeof sei,&idr)==15);
  assert(!idr && !memcmp(out,delta,5) && !memcmp(out+5,sei,5) && !memcmp(out+10,delta+5,5));
}

static void test_monitor_overlap(void) {
  assert(sd_rects_intersect(-1920,0,0,1080,-50,50,50,100));
  assert(sd_rects_intersect(0,0,10,10,9,9,12,12));
  assert(!sd_rects_intersect(-1920,0,0,1080,0,0,1,1));
  assert(!sd_rects_intersect(0,0,10,10,1,10,3,11));
  assert(!sd_rects_intersect(1,1,1,2,0,0,3,3));
  assert(!sd_rects_intersect(0,0,3,3,1,2,2,2));
  assert(!sd_rects_intersect(0,0,3,3,2,1,1,2));
  assert(!sd_rects_intersect(1,2,2,1,0,0,3,3));
}

int main(void) {
  test_monitor_overlap();
  windows_media();
  keyboard_layouts();
  assert(sd_reopen_capture(SD_CAPTURE, 0, 0, 0, 20, 10));
  assert(!sd_reopen_capture(SD_CAPTURE, 1, 0, 0, 20, 10));
  assert(!sd_reopen_capture(SD_RENDER, 0, 0, 0, 20, 10));
  assert(sd_reopen_capture(SD_CAPTURE | SD_ENDPOINT, 0, 1, 0, 20, 10));
  assert(!sd_reopen_capture(SD_ENDPOINT, 1, 1, 1, 5, 10));
  assert(sd_reopen_capture(SD_ENDPOINT, 1, 1, 1, 20, 10));
  static SdSpeaker q;
  static int16_t in[SD_SAMPLES], out[SD_SAMPLES];
  for (int i = 0; i < SD_SAMPLES; ++i) in[i] = i+1;
  for (int i = 0; i < 3; ++i) {
    assert(sd_write(&q, in, SD_SAMPLES) == SD_SAMPLES);
    assert(sd_write(&q, in, 1) == -2);
    sd_render(&q, out, SD_SAMPLES);
    assert(!memcmp(in, out, sizeof in));
    sd_render(&q, out, 1);
    assert(!out[0]);
  }
  assert(sd_write(&q, in, 4) == 4);
  sd_flush(&q);
  assert(sd_write(&q, in+4, 1) == 1);
  sd_render(&q, out, 2);
  assert(out[0] == 5 && !out[1]);
  // Restart with a full ring before the first render callback of the new unit.
  assert(sd_write(&q, in, SD_SAMPLES) == SD_SAMPLES);
  sd_flush(&q);
  sd_clear(&q);
  assert(!atomic_load(&q.head) && !atomic_load(&q.tail) && !atomic_load(&q.flush));
  assert(sd_write(&q, in, 5760) == 5760);
  sd_render(&q, out, 5760);
  assert(!memcmp(in, out, 5760 * sizeof(*in)));
  const uint8_t au[] = {0,0,0,1,103,0,0,1,104,0,0,0,1,101};
  assert(sd_first_slice(au, sizeof au) == 9);
  assert(sd_first_slice(au + 9, sizeof au - 9) == 0);
  assert(sd_wheel_units(100, 120) == 120 && sd_wheel_units(-50, 120) == -60);
  assert(sd_wheel_units(.01, 120) == 12 && sd_wheel_units(-.01, 120) == -12);
  assert(sd_wheel_units(0, 120) == 0);
  static SdHits lines;
  for (int arrow = 0; arrow <= 1; ++arrow) {
    lines.count = 0;
    OverlayRect r = sd_line_geometry(90, 10, 10, 90, arrow ? 12 : 0).bounds;
    sd_hit_add(&lines, "line", r);
    assert(sd_hit_at(&lines, 50, 50, 0) && sd_hit_at(&lines, 10, 90, 0));
    assert(sd_hit_at(&lines, 90, 10, 0));
  }
  OverlayRect arrow = sd_line_geometry(0, 20, 100, 20, 12).bounds;
  assert(arrow.top <= 14 && arrow.bottom >= 26);
  assert(sd_ripple_coord(-.3) == 0 && sd_ripple_coord(1.1) == 1000000);
  assert(sd_ripple_coord(.25) == 250000);
  for (int up = 0; up <= 1; ++up) {
    int peak = 0;
    for (int i = 0; i < 5760; ++i) {
      int n = abs(sd_earcon_sample(i, up));
      if (n > peak) peak = n;
    }
    assert(peak > 3800 && peak <= 3932);
    assert(!sd_earcon_sample(-1, up) && !sd_earcon_sample(0, up));
    assert(!sd_earcon_sample(2879, up) && !sd_earcon_sample(2880, up));
    assert(!sd_earcon_sample(5759, up) && !sd_earcon_sample(5760, up));
  }
  int64_t previous=0;
  assert(!sd_escape_press(&previous,1));
  assert(!sd_escape_press(&previous,500002));
  assert(sd_escape_press(&previous,1000002));
  assert(!sd_escape_press(&previous,1000003));
  uint8_t rgba[4];
  sd_parse_color("red",rgba);
  assert(rgba[0]==239 && rgba[1]==68 && rgba[2]==68 && rgba[3]==255);
  sd_parse_color("#Aa00ff",rgba);
  assert(rgba[0]==170 && rgba[1]==0 && rgba[2]==255 && rgba[3]==255);
  sd_parse_color("#12345678",rgba);
  assert(rgba[0]==18 && rgba[1]==52 && rgba[2]==86 && rgba[3]==120);
  sd_parse_color("#1234zz",rgba);
  assert(rgba[0]==56 && rgba[1]==189 && rgba[2]==248 && rgba[3]==255);
  SdMotion single = {0};
  sd_target(&single,1,1,1);
  single.last_us = 1000;
  SdMotion twice = single;
  sd_step(&single,1000,1000,34000);
  sd_step(&twice,1000,1000,17500);
  sd_step(&twice,1000,1000,34000);
  assert(fabs(single.x-twice.x)<1e-10);
  SdMotion rings = {0};
  for (int i=0;i<4;++i) sd_ripple(&rings,i*.1,.5,1000+i*1000);
  for (int i=0;i<4;++i) assert(rings.ripple_end[i]==221000+i*1000);
  sd_step(&rings,1000,1000,221000);
  assert(!rings.ripple_end[0] && sd_animating(&rings));
  sd_step(&rings,1000,1000,224000);
  assert(!sd_animating(&rings));
  SdMotion m = {0};
  sd_target(&m, 1, 1, 1);
  for (int i = 0; i < 32 && m.moving; ++i) sd_step(&m, 4096, 2160, (i+1)*16667);
  assert(!m.moving && m.x == 1 && m.y == 1);
  uint8_t grid[32*24*4] = {0}, cursor[32*24*4] = {0};
  cursor[1] = 255;
  assert(sd_frame_diff_pct(grid, cursor, 32, 24) == 13);
  uint8_t black[16*16*4] = {0}, other[16*16*4];
  memset(other, 12, sizeof(other));
  assert(sd_frame_diff_pct(black, other, 16, 16) == 0);
  memset(other, 13, sizeof(other)/2);
  assert(sd_frame_diff_pct(black, other, 16, 16) == 5000);
  memset(other, 255, sizeof(other));
  assert(sd_frame_diff_pct(black, other, 16, 16) == 10000);
  const int64_t now = 7200000000LL, request = now - 30000;
  assert(capture_matches_request(request, request, 3, 2));
  assert(!capture_matches_request(request - 1, request, 3, 2));
  assert(!capture_matches_request(request + 1, request, 2, 2));
  assert(capture_sample_us(request, now, 1, now) == request);
  assert(capture_sample_us(request, now, 0, 5000) == request);
  assert(capture_sample_us(request, now, 1, now - 1) == 1);
  assert(capture_sample_us(request, now, 1, -1) == request);
  assert(capture_sample_us(request, now, 1, 1030000) == request - 1000000);
  assert(capture_sample_us(request, now, 1, 1030001) == request - 1000001);
  assert(capture_sample_us(request, now, 1, 5000) == now - 5000);
  assert(sd_present_age_us(1001, 1, 1000) == 1000000);
  assert(sd_present_age_us(1002, 1, 1000) == -1);
  assert(sd_present_age_us(INT64_MAX, 1, 10000000) == -1);
  assert(sd_present_age_us(INT64_MAX, 1, INT64_MAX) == -1);
  assert(sd_present_age_us(10, 11, 1000) == -1);
  assert(sd_present_age_us(10, 10, 0) == -1);
  assert(sd_wave_match(L"USB",L"USB",31) == 2);
  assert(!sd_wave_match(L"USB",L"USB Mic",31));
  assert(sd_wave_match(L"1234567890123456789012345678901", L"1234567890123456789012345678901 Mic",31) == 1);
  assert(mic_name_matches("麦克风 USB", "麦克风 USB"));
  assert(!mic_name_matches("麦克风 USB", "麦克风"));
  assert(!mic_name_matches("麦克风", "麦克风 USB"));
  assert(!mic_name_matches("", ""));
  OverlayRect cards[64] = {0}, next;
  assert(overlay_place(0, 0, 100, 40, 400, 144, 8, cards, 0, &cards[0]));
  assert(cards[0].left == 16 && cards[0].top == 16);
  assert(overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 1, &cards[1]));
  assert(cards[1].top == 64);
  assert(overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 2, &next));
  assert(next.left == 124 && next.top == 16);
  assert(overlay_place(16, 64, 100, 40, 400, 144, 8, cards + 1, 1, &next));
  assert(next.top == 16);
  OverlayRect right = {284, 16, 384, 128};
  assert(overlay_place(400, 16, 100, 40, 400, 144, 12, &right, 1, &next));
  assert(next.left == 172);
  assert(!overlay_place(16, 16, 100, 40, 132, 72, 8, cards, 1, &next));
  assert(!overlay_place(16, 16, 100, 40, 400, 144, 8, cards, 64, &next));
  assert(mic_ready_slot(0, 0) == -1);
  assert(mic_ready_slot(1, 1u << 3) == 3);
  assert(mic_ready_slot(3, (1u << 2) | (1u << 0)) == 0);
  assert(mic_ready_slot(1, (1u << 1) | (1u << 3)) == 1);
  return 0;
}
