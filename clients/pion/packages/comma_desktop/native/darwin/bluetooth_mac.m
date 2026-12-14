/* The Bluetooth setup of a Comma device on macOS: CoreBluetooth as the Electron addon has it
 * (clients/apps/apple/Shared/Bluetooth/DeviceBluetooth.swift, its C ABI `comma_ble_request`), here in Objective-C for
 * the Pion desktop (src/device_setup_host.pion). One foreground setup: a peripheral's identifier lasts only for the
 * scan session. Every call and every CoreBluetooth callback runs on one serial queue of its own, never the main thread
 * or the render thread. A call is answered once, later, into a queue the render thread drains (`comma_ble_poll`) after
 * the host is woken (Invar's `invar_hostapi_call_native_wake`, safe from any thread).
 *
 * Calls (JSON in, JSON out, each with its setup's `session`): `start`, `next` (one event; one reader at a time),
 * `stopScan`, `connect`, `read`, `notify`, `write` (one JSON value of at most 512 bytes, written with response),
 * `disconnect`, `close`. Events: `state` (on, off, denied, unsupported, pending), `found`, `lost`, `value`.
 * Bounds: 64 calls unanswered, 50 peripherals a scan, 100 events kept (a newer find replaces the oldest). */
#import <CoreBluetooth/CoreBluetooth.h>
#import <Foundation/Foundation.h>
#import <pthread.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

extern void invar_hostapi_call_native_wake(void);

/* (built without ARC, as the package's other Objective-C is; right with it too) */
#if __has_feature(objc_arc)
#define BLE_RETAIN(x) (x)
#define BLE_AUTORELEASE(x) (x)
#else
#define BLE_RETAIN(x) [(x) retain]
#define BLE_AUTORELEASE(x) [(x) autorelease]
#endif
/* (an object taken out of a property or a container about to let it go: kept until the call's pool drains) */
#define BLE_TAKE(x) BLE_AUTORELEASE(BLE_RETAIN(x))

#define BLE_SERVICE @"f2d20001-eb8e-4a64-9ec7-ab0cbb8107c8"
#define BLE_MAX_WAITING 64

typedef struct BleAnswer {
  int32_t id;
  int32_t ok;
  char *text;
  int64_t len;
  struct BleAnswer *next;
} BleAnswer;

static pthread_mutex_t ble_lock = PTHREAD_MUTEX_INITIALIZER;
static BleAnswer *ble_head = NULL, *ble_tail = NULL;
static int32_t ble_waiting = 0;

static void ble_push(int32_t id, NSString *text, int ok) {
  const char *u = text ? [text UTF8String] : "null";
  size_t n = strlen(u);
  BleAnswer *a = calloc(1, sizeof(BleAnswer));
  char *copy = malloc(n + 1);
  if (!a || !copy) {
    /* (no memory for the answer: its call is let go, never counted as waiting for good) */
    free(a); free(copy);
    pthread_mutex_lock(&ble_lock);
    if (ble_waiting > 0) ble_waiting--;
    pthread_mutex_unlock(&ble_lock);
    return;
  }
  memcpy(copy, u, n + 1);
  a->id = id; a->ok = ok; a->text = copy; a->len = (int64_t)n;
  pthread_mutex_lock(&ble_lock);
  if (ble_tail) ble_tail->next = a; else ble_head = a;
  ble_tail = a;
  if (ble_waiting > 0) ble_waiting--;
  pthread_mutex_unlock(&ble_lock);
  invar_hostapi_call_native_wake();
}

static void ble_reply(NSNumber *rid, id value, NSString *error) {
  if (!rid) return;
  if (error) { ble_push(rid.intValue, error, 0); return; }
  NSData *data = [NSJSONSerialization dataWithJSONObject:(value ?: [NSNull null]) options:NSJSONWritingFragmentsAllowed error:nil];
  NSString *json = data ? BLE_AUTORELEASE([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]) : nil;
  ble_push(rid.intValue, json ?: @"null", 1);
}

@interface CommaDeviceBluetooth : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) CBCentralManager *central;
@property(nonatomic, copy) NSString *session;
@property(nonatomic) BOOL scanning;
@property(nonatomic, strong) NSMutableDictionary<NSString *, CBPeripheral *> *found;
@property(nonatomic, strong) CBPeripheral *peripheral;
@property(nonatomic, strong) NSMutableDictionary<NSString *, CBCharacteristic *> *characteristics;
@property(nonatomic, strong) NSNumber *connectReply;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *pending;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *events;
@property(nonatomic, strong) NSNumber *nextReply;
@property(nonatomic, strong) CBUUID *service;
@end

@implementation CommaDeviceBluetooth
- (instancetype)init {
  if ((self = [super init])) {
    // (each call and callback in a pool of its own)
    _queue = dispatch_queue_create("surf.comma.device-bluetooth", dispatch_queue_attr_make_with_autorelease_frequency(DISPATCH_QUEUE_SERIAL, DISPATCH_AUTORELEASE_FREQUENCY_WORK_ITEM));
    _session = @"";
    _found = [[NSMutableDictionary alloc] init];
    _characteristics = [[NSMutableDictionary alloc] init];
    _pending = [[NSMutableDictionary alloc] init];
    _events = [[NSMutableArray alloc] init];
    _service = BLE_RETAIN([CBUUID UUIDWithString:BLE_SERVICE]);
  }
  return self;
}

- (void)perform:(NSString *)op input:(NSDictionary *)input reply:(NSNumber *)rid {
  NSString *requested = [input[@"session"] isKindOfClass:[NSString class]] ? input[@"session"] : @"";
  if ([op isEqualToString:@"start"]) {
    [self close];
    self.session = requested;
    self.scanning = YES;
    if (!self.central) self.central = BLE_AUTORELEASE([[CBCentralManager alloc] initWithDelegate:self queue:self.queue]);
    else [self centralManagerDidUpdateState:self.central];
    ble_reply(rid, nil, nil);
    return;
  }
  if (self.session.length == 0 || ![self.session isEqualToString:requested]) { ble_reply(rid, nil, @"Setup session ended"); return; }
  if ([op isEqualToString:@"next"]) {
    if (self.nextReply) { ble_reply(rid, nil, @"Event reader is busy"); return; }
    if (self.events.count == 0) { self.nextReply = rid; return; }
    NSDictionary *first = BLE_TAKE(self.events.firstObject);
    [self.events removeObjectAtIndex:0];
    ble_reply(rid, first, nil);
  } else if ([op isEqualToString:@"stopScan"]) {
    self.scanning = NO;
    [self.central stopScan];
    ble_reply(rid, nil, nil);
  } else if ([op isEqualToString:@"connect"]) {
    NSString *pid = [input[@"peripheral"] isKindOfClass:[NSString class]] ? input[@"peripheral"] : nil;
    CBPeripheral *selected = pid ? self.found[pid] : nil;
    if (self.connectReply || self.peripheral || !selected || self.central.state != CBManagerStatePoweredOn) { ble_reply(rid, nil, @"Device is unavailable"); return; }
    self.peripheral = selected;
    selected.delegate = self;
    self.connectReply = rid;
    [self.central connectPeripheral:selected options:nil];
  } else if ([op isEqualToString:@"read"] || [op isEqualToString:@"notify"] || [op isEqualToString:@"write"]) {
    NSString *uuid = [input[@"characteristic"] isKindOfClass:[NSString class]] ? [input[@"characteristic"] lowercaseString] : nil;
    CBCharacteristic *ch = uuid ? self.characteristics[uuid] : nil;
    if (!self.peripheral || self.peripheral.state != CBPeripheralStateConnected || !ch) { ble_reply(rid, nil, @"Device is disconnected"); return; }
    NSString *key = [NSString stringWithFormat:@"%@:%@", op, uuid];
    if (self.pending[key]) { ble_reply(rid, nil, @"Bluetooth operation is busy"); return; }
    if ([op isEqualToString:@"write"]) {
      NSString *value = [input[@"value"] isKindOfClass:[NSString class]] ? input[@"value"] : nil;
      if (!value) { ble_reply(rid, nil, @"Missing write value"); return; }
      NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
      // (CoreBluetooth makes a prepared write when it needs one: the JSON is never split into writes of its own)
      if (bytes.length > 512 || bytes.length > [self.peripheral maximumWriteValueLengthForType:CBCharacteristicWriteWithResponse]) { ble_reply(rid, nil, @"Write exceeds Bluetooth limit"); return; }
      self.pending[key] = rid;
      [self.peripheral writeValue:bytes forCharacteristic:ch type:CBCharacteristicWriteWithResponse];
    } else if ([op isEqualToString:@"read"]) {
      self.pending[key] = rid;
      [self.peripheral readValueForCharacteristic:ch];
    } else {
      self.pending[key] = rid;
      [self.peripheral setNotifyValue:YES forCharacteristic:ch];
    }
  } else if ([op isEqualToString:@"disconnect"] || [op isEqualToString:@"close"]) {
    [self close];
    ble_reply(rid, nil, nil);
  } else {
    ble_reply(rid, nil, @"Unknown Bluetooth operation");
  }
}

- (void)close {
  self.scanning = NO;
  [self.central stopScan];
  if (self.peripheral) { self.peripheral.delegate = nil; [self.central cancelPeripheralConnection:self.peripheral]; }
  self.peripheral = nil;
  [self.found removeAllObjects];
  [self.characteristics removeAllObjects];
  NSArray<NSNumber *> *waiting = self.pending.allValues;
  [self.pending removeAllObjects];
  NSNumber *connect = BLE_TAKE(self.connectReply); self.connectReply = nil;
  NSNumber *next = BLE_TAKE(self.nextReply); self.nextReply = nil;
  [self.events removeAllObjects];
  self.session = @"";
  ble_reply(connect, nil, @"Device is disconnected");
  for (NSNumber *r in waiting) ble_reply(r, nil, @"Device is disconnected");
  ble_reply(next, nil, @"Setup session ended");
}

- (void)emit:(NSDictionary *)event {
  if (self.session.length == 0) return;
  if (self.nextReply) { NSNumber *r = BLE_TAKE(self.nextReply); self.nextReply = nil; ble_reply(r, event, nil); return; }
  if ([event[@"type"] isEqual:@"found"]) {
    NSString *pid = event[@"peripheral"];
    NSIndexSet *same = [self.events indexesOfObjectsPassingTest:^BOOL(NSDictionary *e, NSUInteger i, BOOL *stop) { (void)i; (void)stop; return [e[@"peripheral"] isEqual:pid]; }];
    [self.events removeObjectsAtIndexes:same];
  }
  if (self.events.count >= 100) {
    NSUInteger first = [self.events indexOfObjectPassingTest:^BOOL(NSDictionary *e, NSUInteger i, BOOL *stop) { (void)i; (void)stop; return [e[@"type"] isEqual:@"found"]; }];
    if (first != NSNotFound) [self.events removeObjectAtIndex:first];
    else { [self close]; return; }
  }
  [self.events addObject:event];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
  NSString *state;
  switch (central.state) {
    case CBManagerStatePoweredOn: state = @"on"; break;
    case CBManagerStatePoweredOff: state = @"off"; break;
    case CBManagerStateUnauthorized: state = @"denied"; break;
    case CBManagerStateUnsupported: state = @"unsupported"; break;
    default: state = @"pending"; break;
  }
  [self emit:@{ @"type": @"state", @"state": state }];
  if (self.scanning && central.state == CBManagerStatePoweredOn)
    [central scanForPeripheralsWithServices:@[ self.service ] options:@{ CBCentralManagerScanOptionAllowDuplicatesKey: @YES }];
  if (central.state != CBManagerStatePoweredOn && self.peripheral) [self emit:@{ @"type": @"lost" }];
}

- (void)centralManager:(CBCentralManager *)central didDiscoverPeripheral:(CBPeripheral *)peripheral advertisementData:(NSDictionary<NSString *, id> *)ad RSSI:(NSNumber *)RSSI {
  if (!self.scanning) return;
  NSString *pid = peripheral.identifier.UUIDString;
  if (!self.found[pid] && self.found.count >= 50) return;
  self.found[pid] = peripheral;
  NSData *maker = [ad[CBAdvertisementDataManufacturerDataKey] isKindOfClass:[NSData class]] ? ad[CBAdvertisementDataManufacturerDataKey] : [NSData data];
  NSMutableArray<NSNumber *> *bytes = [NSMutableArray arrayWithCapacity:maker.length];
  const uint8_t *b = maker.bytes;
  for (NSUInteger i = 0; i < maker.length; i++) [bytes addObject:@(b[i])];
  NSString *name = [ad[CBAdvertisementDataLocalNameKey] isKindOfClass:[NSString class]] ? ad[CBAdvertisementDataLocalNameKey] : @"";
  [self emit:@{ @"type": @"found", @"peripheral": pid, @"name": name, @"manufacturer": bytes, @"rssi": @(RSSI.intValue) }];
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
  if (peripheral != self.peripheral) return;
  [peripheral discoverServices:@[ self.service ]];
}

- (void)centralManager:(CBCentralManager *)central didFailToConnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSNumber *r = BLE_TAKE(self.connectReply); self.connectReply = nil;
  ble_reply(r, nil, @"Bluetooth connection failed");
  [self emit:@{ @"type": @"lost" }];
}

- (void)centralManager:(CBCentralManager *)central didDisconnectPeripheral:(CBPeripheral *)peripheral error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSArray<NSNumber *> *waiting = self.pending.allValues;
  [self.pending removeAllObjects];
  NSNumber *r = BLE_TAKE(self.connectReply); self.connectReply = nil;
  ble_reply(r, nil, @"Device is disconnected");
  for (NSNumber *w in waiting) ble_reply(w, nil, @"Device is disconnected");
  [self emit:@{ @"type": @"lost" }];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
  if (peripheral != self.peripheral) return;
  CBService *found = nil;
  for (CBService *s in peripheral.services) if ([s.UUID isEqual:self.service]) found = s;
  if (error || !found) { NSNumber *r = BLE_TAKE(self.connectReply); self.connectReply = nil; ble_reply(r, nil, @"Setup service is unavailable"); return; }
  [peripheral discoverCharacteristics:nil forService:found];
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverCharacteristicsForService:(CBService *)service error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSNumber *r = BLE_TAKE(self.connectReply); self.connectReply = nil;
  if (error) { ble_reply(r, nil, @"Setup characteristics are unavailable"); return; }
  for (CBCharacteristic *c in service.characteristics) self.characteristics[c.UUID.UUIDString.lowercaseString] = c;
  for (int i = 2; i <= 6; i++) {
    if (!self.characteristics[[NSString stringWithFormat:@"f2d2000%d-eb8e-4a64-9ec7-ab0cbb8107c8", i]]) { ble_reply(r, nil, @"Setup characteristics are unavailable"); return; }
  }
  ble_reply(r, nil, nil);
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSString *uuid = characteristic.UUID.UUIDString.lowercaseString;
  NSString *value = characteristic.value ? BLE_AUTORELEASE([[NSString alloc] initWithData:characteristic.value encoding:NSUTF8StringEncoding]) : nil;
  NSString *key = [@"read:" stringByAppendingString:uuid];
  NSNumber *r = BLE_TAKE(self.pending[key]);
  if (r) {
    [self.pending removeObjectForKey:key];
    if (!error && value) ble_reply(r, value, nil); else ble_reply(r, nil, @"Bluetooth read failed");
  } else if (!error && value) {
    [self emit:@{ @"type": @"value", @"characteristic": uuid, @"value": value }];
  }
}

- (void)peripheral:(CBPeripheral *)peripheral didWriteValueForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSString *key = [@"write:" stringByAppendingString:characteristic.UUID.UUIDString.lowercaseString];
  NSNumber *r = BLE_TAKE(self.pending[key]);
  if (!r) return;
  [self.pending removeObjectForKey:key];
  ble_reply(r, nil, error ? @"Bluetooth write rejected" : nil);
}

- (void)peripheral:(CBPeripheral *)peripheral didUpdateNotificationStateForCharacteristic:(CBCharacteristic *)characteristic error:(NSError *)error {
  if (peripheral != self.peripheral) return;
  NSString *key = [@"notify:" stringByAppendingString:characteristic.UUID.UUIDString.lowercaseString];
  NSNumber *r = BLE_TAKE(self.pending[key]);
  if (!r) return;
  [self.pending removeObjectForKey:key];
  ble_reply(r, nil, (!error && characteristic.isNotifying) ? nil : @"Bluetooth notifications unavailable");
}
@end

static CommaDeviceBluetooth *ble_host(void) {
  static CommaDeviceBluetooth *host;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ host = [[CommaDeviceBluetooth alloc] init]; });
  return host;
}

int comma_ble_here(void) { return 1; }

/* 0: accepted, answered later through `comma_ble_poll`; -1: refused now (too many unanswered, no op). */
int comma_ble_request(int call, const char *op, const char *json) {
  if (!op || !json) return -1;
  pthread_mutex_lock(&ble_lock);
  if (ble_waiting >= BLE_MAX_WAITING) { pthread_mutex_unlock(&ble_lock); return -1; }
  ble_waiting++;
  pthread_mutex_unlock(&ble_lock);
  NSString *operation = [NSString stringWithUTF8String:op];
  NSData *data = [NSData dataWithBytes:json length:strlen(json)];
  NSNumber *rid = @(call);
  CommaDeviceBluetooth *host = ble_host();
  dispatch_async(host.queue, ^{
    @autoreleasepool {
      id input = operation ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
      if (![input isKindOfClass:[NSDictionary class]]) { ble_reply(rid, nil, @"Invalid Bluetooth input"); return; }
      [host perform:operation input:input reply:rid];
    }
  });
  return 0;
}

/* The oldest answer (its call's id, 1 a value or 0 an error, its bytes), NULL when none waits; free it with
 * `comma_ble_free`. */
char *comma_ble_poll(int64_t *id, int64_t *ok, int64_t *len) {
  pthread_mutex_lock(&ble_lock);
  BleAnswer *a = ble_head;
  if (a) { ble_head = a->next; if (!ble_head) ble_tail = NULL; }
  pthread_mutex_unlock(&ble_lock);
  if (!a) return NULL;
  char *text = a->text;
  *id = a->id; *ok = a->ok; *len = a->len;
  free(a);
  return text;
}

void comma_ble_free(char *p) { free(p); }

/* The app ends or signs out: the scan stopped, the link dropped, every call waiting answered. */
void comma_ble_close(void) {
  CommaDeviceBluetooth *host = ble_host();
  dispatch_async(host.queue, ^{ [host close]; });
}

#ifdef COMMA_BLE_TEST
/* (tests only, never in the app: an event of a session as CoreBluetooth would give it, without the radio) */
void comma_ble_test_emit(const char *session, const char *json) {
  CommaDeviceBluetooth *host = ble_host();
  NSString *s = [NSString stringWithUTF8String:session];
  NSData *data = [NSData dataWithBytes:json length:strlen(json)];
  dispatch_sync(host.queue, ^{
    @autoreleasepool {
      host.session = s;
      id event = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
      if ([event isKindOfClass:[NSDictionary class]]) [host emit:event];
    }
  });
}
#endif
