#pragma once
#import <Foundation/Foundation.h>
#include <sys/types.h>
#include <string.h>

static inline int sd_is_companion_qcc_window(pid_t my_pid, pid_t my_ppid, pid_t owner_pid,
    pid_t owner_ppid, const char *title, const char *bundle, const char *name) {
  if (my_ppid <= 1) return 0;
  if (owner_pid == my_ppid) return title && !strcmp(title,"Quick Control Computer");
  return owner_pid != my_pid && owner_ppid == my_ppid &&
      ((bundle && !strcmp(bundle,"surf.comma.QuickChatHost")) ||
       (name && (!strcmp(name,"QuickChatHost") || !strcmp(name,"Comma Quick Chat"))));
}

// WindowServer and ScreenCaptureKit can publish the same change on different
// ticks. On the fifth mismatch use the available snapshot to keep frames moving.
static inline BOOL companion_needs_retry(uint64_t wanted, uint64_t observed, unsigned *retries) {
  if (wanted && wanted != observed && ++*retries < 5) return YES;
  *retries = 0;
  return NO;
}

static inline uint64_t companion_sig_from_ids(NSMutableArray<NSNumber *> *ids) {
  [ids sortUsingSelector:@selector(compare:)];
  uint64_t sig = ids.count ? UINT64_C(14695981039346656037) : 0;
  for (NSNumber *number in ids) {
    uint32_t value = number.unsignedIntValue;
    for (int i = 0; i < 4; i++, value >>= 8)
      sig = (sig ^ (value & 255)) * UINT64_C(1099511628211);
  }
  return sig;
}
