#include <stdlib.h>
int comma_point_is_screen_locked(void) { return 1; }
void comma_point_begin_session(void) {}
void comma_point_drop_preview(void) {}
void comma_point_end_session(void) {}
int comma_point_revoked(void) { return 1; }
void comma_point_generation(int gen) { (void)gen; }
int comma_point_cursor(double *x, double *y) { *x = *y = 0; return 0; }
char *comma_point_read(int gen, double x, double y, int mode, int pid, unsigned int wid,
                       double bx, double by, double bw, double bh, long long *len) {
  *len = 0; return NULL;
}
void comma_point_free(void *p) { free(p); }
