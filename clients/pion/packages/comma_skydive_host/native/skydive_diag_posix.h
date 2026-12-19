// One writer on the host loop. In particular, do not truncate a pre-existing
// link, device or another user's file at a shared temporary path.
#pragma once
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static void sd_diag_append(const char *path, const char *line) {
  static int started;
  int fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
  if (fd < 0) return;
  struct stat st;
  if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_nlink == 1 && st.st_uid == geteuid()) {
    if ((!started || st.st_size > 512 * 1024) && ftruncate(fd, 0)) {
      close(fd);
      return;
    }
    started = 1;
    dprintf(fd, "%lld %s\n", (long long)time(NULL), line);
  }
  close(fd);
}
