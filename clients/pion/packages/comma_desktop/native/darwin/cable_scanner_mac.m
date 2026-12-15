/* The Bluetooth LE scan of a phone passkey request on macOS: the caBLE adverts a phone sends after it scanned the QR
 * code, as the Electron addon hears them (clients/apps/electron/native/macos/CableScanner/src/cable_scanner.mm), here
 * in Objective-C for the Pion desktop (src/passkey_scanner_mac.pion, src/passkey_host.pion). Every CoreBluetooth
 * callback runs on one serial queue of its own, never the main thread or the render thread; `start` and `stop` wait
 * for that queue (it never waits on anything). What the scan hears goes into a queue the render thread drains
 * (`comma_cable_poll`) after the host is woken (Invar's `invar_hostapi_call_native_wake`, safe from any thread).
 *
 * Heard: Bluetooth's state (on, off, denied, unsupported, pending: unknown and resetting settle into one of the others)
 * and each advert of 20 bytes of service data under FFF9 (FIDO's) or FDE2 (Google's: iOS 16 sends it); nothing else.
 * Bounds: 64 adverts kept (a newer one lets the oldest go: a phone keeps advertising while it waits); one state kept,
 * the latest. A start or a stop lets go of everything not yet drained. The manager is made on the first start (making
 * it is what shows the macOS prompt) and kept for the next. */
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <pthread.h>
#import <stdint.h>
#import <string.h>

extern void invar_hostapi_call_native_wake(void);

/* (built without ARC, as the package's other Objective-C is; right with it too) */
#if __has_feature(objc_arc)
#define CABLE_RETAIN(x) (x)
#define CABLE_AUTORELEASE(x) (x)
#else
#define CABLE_RETAIN(x) [(x) retain]
#define CABLE_AUTORELEASE(x) [(x) autorelease]
#endif
/* (an object taken out of a property or a container about to let it go: kept until the call's pool drains) */
#define CABLE_TAKE(x) CABLE_AUTORELEASE(CABLE_RETAIN(x))

#define CABLE_ADVERT 20
#define CABLE_KEPT 64

/* (the states as `comma_cable_poll` says them) */
enum { CABLE_ON = 0, CABLE_OFF = 1, CABLE_DENIED = 2, CABLE_UNSUPPORTED = 3, CABLE_PENDING = 4 };

static pthread_mutex_t cable_lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t cable_adverts[CABLE_KEPT][CABLE_ADVERT];
static int cable_first = 0, cable_count = 0;
static int cable_state = -1;

/* (everything not yet drained let go; the queue's own work or a start/stop on it) */
static void cable_clear(void) {
  pthread_mutex_lock(&cable_lock);
  cable_first = 0;
  cable_count = 0;
  cable_state = -1;
  pthread_mutex_unlock(&cable_lock);
}

/* (the host woken only when the queue was empty: what it drains then takes the rest) */
static void cable_push_state(int state) {
  pthread_mutex_lock(&cable_lock);
  int was_empty = cable_count == 0 && cable_state < 0;
  cable_state = state;
  pthread_mutex_unlock(&cable_lock);
  if (was_empty) invar_hostapi_call_native_wake();
}

static void cable_push_advert(const uint8_t *bytes) {
  pthread_mutex_lock(&cable_lock);
  int was_empty = cable_count == 0 && cable_state < 0;
  if (cable_count == CABLE_KEPT) {
    cable_first = (cable_first + 1) % CABLE_KEPT;
    cable_count--;
  }
  memcpy(cable_adverts[(cable_first + cable_count) % CABLE_KEPT], bytes, CABLE_ADVERT);
  cable_count++;
  pthread_mutex_unlock(&cable_lock);
  if (was_empty) invar_hostapi_call_native_wake();
}

static int cable_state_code(CBManagerState state) {
  switch (state) {
    case CBManagerStatePoweredOn: return CABLE_ON;
    case CBManagerStatePoweredOff: return CABLE_OFF;
    case CBManagerStateUnauthorized: return CABLE_DENIED;
    case CBManagerStateUnsupported: return CABLE_UNSUPPORTED;
    default: return CABLE_PENDING;
  }
}

@interface CommaCableScan : NSObject <CBCentralManagerDelegate>
/* (each read and written only on `queue`) */
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) CBCentralManager *central;
@property(nonatomic) BOOL scanning;
@property(nonatomic, strong) NSArray<CBUUID *> *uuids;
@property(nonatomic, strong) NSDictionary *options;
#ifdef COMMA_CABLE_TEST
/* (tests: no manager is made, the radio is played by `comma_cable_test_*`) */
@property(nonatomic) BOOL noRadio;
#endif
@end

@implementation CommaCableScan
- (instancetype)init {
  if ((self = [super init])) {
    // (each callback in a pool of its own)
    _queue = dispatch_queue_create("surf.comma.cable-scanner", dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM));
    _uuids = CABLE_RETAIN((@[ [CBUUID UUIDWithString:@"FFF9"], [CBUUID UUIDWithString:@"FDE2"] ]));
    // (Chromium scans the same way: duplicates, because a phone keeps advertising while it waits)
    _options = CABLE_RETAIN((@{ CBCentralManagerScanOptionAllowDuplicatesKey: @YES }));
  }
  return self;
}

/* (no service filter: the UUID may be there only as a service-data key) */
- (void)state:(CBManagerState)state of:(CBCentralManager *)central {
  if (!self.scanning) return;
  cable_push_state(cable_state_code(state));
  if (central && state == CBManagerStatePoweredOn) [central scanForPeripheralsWithServices:nil options:self.options];
}

- (void)heard:(NSDictionary<NSString *, id> *)ad {
  if (!self.scanning) return;
  id serviceData = ad[CBAdvertisementDataServiceDataKey];
  if (![serviceData isKindOfClass:[NSDictionary class]]) return;
  for (CBUUID *uuid in self.uuids) {
    id value = ((NSDictionary *)serviceData)[uuid];
    if (![value isKindOfClass:[NSData class]] || [(NSData *)value length] != CABLE_ADVERT) continue;
    uint8_t bytes[CABLE_ADVERT];
    [(NSData *)value getBytes:bytes length:CABLE_ADVERT];
    cable_push_advert(bytes);
    return;
  }
}

- (void)start {
  [self stop];
  self.scanning = YES;
#ifdef COMMA_CABLE_TEST
  if (self.noRadio) return;
#endif
  // (the first state comes in centralManagerDidUpdateState, on the queue)
  if (!self.central) self.central = CABLE_AUTORELEASE([[CBCentralManager alloc] initWithDelegate:self queue:self.queue options:@{ CBCentralManagerOptionShowPowerAlertKey: @NO }]);
  else [self state:self.central.state of:self.central];
}

- (void)stop {
  self.scanning = NO;
  if (self.central && self.central.state == CBManagerStatePoweredOn) [self.central stopScan];
  cable_clear();
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
  [self state:central.state of:central];
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary<NSString *, id> *)ad RSSI:(NSNumber *)RSSI {
  (void)central; (void)peripheral; (void)RSSI;
  [self heard:ad];
}
@end

static CommaCableScan *cable_host(void) {
  static CommaCableScan *host;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ host = [[CommaCableScan alloc] init]; });
  return host;
}

int comma_cable_here(void) { return 1; }

/* Scans (again: a scan under way starts over), from what was drained on. */
void comma_cable_start(void) {
  CommaCableScan *host = cable_host();
  dispatch_sync(host.queue, ^{
    @autoreleasepool { [host start]; }
  });
}

/* The scan stopped, nothing more heard, what was not drained let go. Any thread but the scan's queue. */
void comma_cable_stop(void) {
  CommaCableScan *host = cable_host();
  dispatch_sync(host.queue, ^{
    @autoreleasepool { [host stop]; }
  });
}

/* What was heard first: 0 nothing; 1 an advert, its 20 bytes in `advert`; 2 a state in `state` (0 on, 1 off, 2 denied,
 * 3 unsupported, 4 pending). The state comes before the adverts heard with it. */
int comma_cable_poll(uint8_t *advert, int64_t *state) {
  int got = 0;
  pthread_mutex_lock(&cable_lock);
  if (cable_state >= 0) {
    *state = cable_state;
    cable_state = -1;
    got = 2;
  } else if (cable_count > 0) {
    memcpy(advert, cable_adverts[cable_first], CABLE_ADVERT);
    cable_first = (cable_first + 1) % CABLE_KEPT;
    cable_count--;
    got = 1;
  }
  pthread_mutex_unlock(&cable_lock);
  return got;
}

#ifdef COMMA_CABLE_TEST
/* (tests only, never in the app: the radio played without one) */
void comma_cable_test_no_radio(void) {
  CommaCableScan *host = cable_host();
  dispatch_sync(host.queue, ^{ host.noRadio = YES; });
}

void comma_cable_test_state(int state) {
  static const CBManagerState states[] = { CBManagerStatePoweredOn, CBManagerStatePoweredOff, CBManagerStateUnauthorized, CBManagerStateUnsupported, CBManagerStateUnknown };
  CommaCableScan *host = cable_host();
  CBManagerState s = states[state >= 0 && state <= 4 ? state : 4];
  dispatch_async(host.queue, ^{ [host state:s of:nil]; });
}

/* (an advert of `len` bytes of service data under `uuid`, as CoreBluetooth would give it; `raw` 1: the service data a
 * bare NSData, not a dictionary) */
void comma_cable_test_advert(const char *uuid, const uint8_t *bytes, int len, int raw) {
  CommaCableScan *host = cable_host();
  @autoreleasepool {
    NSData *data = [NSData dataWithBytes:bytes length:(NSUInteger)len];
    id service = raw ? (id)data : (id)@{ [CBUUID UUIDWithString:[NSString stringWithUTF8String:uuid]]: data };
    NSDictionary *ad = @{ CBAdvertisementDataServiceDataKey: service, CBAdvertisementDataLocalNameKey: @"phone" };
    dispatch_async(host.queue, ^{ [host heard:ad]; });
  }
}

/* (the scanner's own objects still alive after every pool drained: 2 UUIDs, 1 scan option) */
int comma_cable_test_kept(void) {
  CommaCableScan *host = cable_host();
  __block int n = 0;
  dispatch_sync(host.queue, ^{
    @autoreleasepool { n = (int)host.uuids.count * 10 + (int)host.options.count; }
  });
  return n;
}

/* (every callback given so far has run) */
void comma_cable_test_settle(void) {
  CommaCableScan *host = cable_host();
  dispatch_sync(host.queue, ^{});
}
#endif
