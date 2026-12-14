/* No Bluetooth setup of a Comma device off macOS (as Electron's addon is macOS only): native/darwin/bluetooth_mac.m's
 * C ABI, every call refused, nothing ever answered. */
#include <stddef.h>
#include <stdint.h>

int comma_ble_here(void) { return 0; }
int comma_ble_request(int id, const char *op, const char *json) { (void)id; (void)op; (void)json; return -1; }
char *comma_ble_poll(int64_t *id, int64_t *ok, int64_t *len) { (void)id; (void)ok; (void)len; return NULL; }
void comma_ble_free(char *p) { (void)p; }
void comma_ble_close(void) {}
