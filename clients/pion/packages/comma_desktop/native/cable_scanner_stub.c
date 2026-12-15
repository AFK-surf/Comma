/* No caBLE advert scan off macOS (as Electron's addon is macOS only): native/darwin/cable_scanner_mac.m's C ABI, the
 * scanner never here, nothing ever heard. */
#include <stdint.h>

int comma_cable_here(void) { return 0; }
void comma_cable_start(void) {}
void comma_cable_stop(void) {}
int comma_cable_poll(uint8_t *advert, int64_t *state) { (void)advert; (void)state; return 0; }
