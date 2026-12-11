# A phone's adb, shared with a station's agents

A person lends their Android phone (Wireless debugging, Android 11+) to every agent of one station: the station listens on `127.0.0.1:<port>` and tunnels to the phone's own adbd over the phone's mesh link; adb's TLS runs end to end. Sharing it means agreeing that every agent on that station may use it.

## On the phone

Wireless debugging must be on (after `adb.grant` gives the app `WRITE_SECURE_SETTINGS`, the app can turn it on). Ports come from on-device DNS-SD (`_adb-tls-connect._tcp`, `_adb-tls-pairing._tcp`). Pairing is once per station (six digits into the `adb-pair` notification). A foreground service shows 停止; sharing ends after an hour, on stop, or when the app goes, and nothing is kept. The core (`client/core-ts/src/adb.ts`) offers `adb.share`, `adb.stop`, `adb.pair`, `adb.grant`; the web has no tunnels.

## On the wire

Over ALPN `comma-station/admin/1` (`station/src/mesh/serve.ts`):

1. **Offer**: a phone-opened stream `POST /admin/api/adb` with `adb: {op: "share", phone, device, android, package, adbd, pair}`; the station streams NDJSON `{serial, adb: connecting|connected|unpaired|unauthorized|off|missing|failed, message}`. The offer lasts while the stream does; a newer offer from the same person and device replaces it. Older stations answer 404.
2. **Asks**: `adb: {op: "pair", code}` or `{op: "grant"}`, only from the offering device.
3. **Tunnels**: station-opened streams `{"tunnel":"connect"|"pair"}` answered `{"ok":true}` or `{"error"}`, then raw bytes.

## On the station

`station/src/mesh/adb.ts` runs `adb connect`/`disconnect` with the machine's adb (else `missing`). Agents list phones with `adb_devices` (`station/src/tools/adb.ts`), which also gives the ask link `<cloud>/w/<workspace>/s/<station>/adb`; sharing starts only when the person taps 开始共享. A shared phone is not a station screen; owner-chosen phones on the computer's adb are ([android-screen.md](android-screen.md)).
