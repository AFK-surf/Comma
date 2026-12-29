#include <stdlib.h>
int comma_point_is_screen_locked(void) { return 1; }
int comma_point_request_permissions(void) { return 0; }
void comma_point_begin_session(void) {}
void comma_point_bind_screen(int kind, int wid, double x, double y, double w, double h) {
  (void)kind; (void)wid; (void)x; (void)y; (void)w; (void)h;
}
void comma_point_prepare_region(int gen, double x, double y, double w, double h) {
  (void)gen; (void)x; (void)y; (void)w; (void)h;
}
void comma_point_drop_preview(void) {}
void comma_point_end_session(void) {}
int comma_point_revoked(void) { return 1; }
void comma_point_generation(int gen) { (void)gen; }
int comma_point_cursor(double *x, double *y) { *x = *y = 0; return 0; }
char *comma_point_read(int gen, double x, double y, int mode, int pid, unsigned int wid,
                       double bx, double by, double bw, double bh, long long *len) {
  (void)gen; (void)x; (void)y; (void)mode; (void)pid; (void)wid;
  (void)bx; (void)by; (void)bw; (void)bh;
  *len = 0; return NULL;
}
char *comma_point_read_region(int gen, unsigned int expected, double rx, double ry, double rw, double rh, long long *len) {
  (void)expected; (void)gen; (void)rx; (void)ry; (void)rw; (void)rh;
  *len = 0; return NULL;
}
char *comma_point_fill_back(int gen, int pid, unsigned int wid,
                            double bx, double by, double bw, double bh,
                            const char *text, long long text_len, long long *len) {
  (void)gen; (void)pid; (void)wid; (void)bx; (void)by; (void)bw; (void)bh;
  (void)text; (void)text_len;
  *len = 0; return NULL;
}
char *comma_point_app_icon(const char *bundle_id, long long *len) {
  (void)bundle_id;
  *len = 0; return NULL;
}
void comma_point_free(void *p) { free(p); }
void comma_point_release_key(void) {}

int comma_app_window_frame(double *out) { (void)out; return 0; }
int comma_point_display(double x, double y, double *out) { (void)x; (void)y; (void)out; return 0; }
