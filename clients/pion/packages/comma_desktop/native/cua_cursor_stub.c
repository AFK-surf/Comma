#include <stdint.h>
void comma_cua_cursor_start(void) {}
void comma_cua_cursor_show(void) {}
void comma_cua_cursor_close(int32_t fly) { (void)fly; }
void comma_cua_cursor_shutdown(void) {}
int32_t comma_cua_active_app(char *out) { (void)out; return 0; }
