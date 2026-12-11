# Android screens

Android emulator and owner-selected phone screens use the station mesh. See the [Simulator routes](simulator-screen.md#the-list). Tests use a fake adb at an absolute path.

## Safety rules

A person's real phone can be on adb at any time: a restart of the default adb server once connected a phone over wireless debugging, and a test then sent input to it because it was first in the list. Obey these rules in all code and tests:

1. Do not use the first device in a list. Use one exact serial.
2. Do not call `adb` for a device without `-s <serial>`. `adbOf` is the only path to a device. `track-devices` and
   `kill-server` talk to the server only. `connect <host>:<port>` and `disconnect <host>:<port>` name the address that
   the owner typed (`wirelessAddress`: never this machine). These are the only calls without a serial.
3. Do not use the adb server of a person. `serverPort` is a required argument, and `AndroidScreens` refuses 5037.
   `stationAdbPort` gives each data directory its own port, and `stopServer` stops that server when the station stops.
4. Do not let adb connect to a phone by itself, or look for one. `adbEnv` always sets `ADB_MDNS=0` and
   `ADB_MDNS_AUTO_CONNECT=0`. A malformed mDNS packet on the network also aborts an adb server that has mDNS on.
5. Do not inherit a setting that selects another server or device. `adbEnv` removes `ADB_SERVER_SOCKET`,
   `ANDROID_ADB_SERVER_ADDRESS`, `ADB_SERVER_PORT`, `ADBHOST`, `ADB_LOCAL_TRANSPORT_MAX_PORT` and `ANDROID_SERIAL`.
6. Do not trust the name `emulator-<port>`. adb gives that name to any adbd on a local port or at `ADBHOST`.
7. In tests, use a fake adb at an absolute path. Do not boot an emulator. Do not call the adb on `PATH`.
8. Do not ask a phone anything before its owner chose it. Before that, the list shows only what the server says of it
   (`track-devices -l`: serial, state, model, transport).

## Which devices are sources

`shownDevice` decides from the serial; a refused device gets no adb call, not even `getprop`. An `emulator-<port>` must also report `ro.kernel.qemu` or `ro.boot.qemu` = 1 after boot.

| Serial | Source |
| --- | --- |
| `emulator-<port>` that says it runs on qemu | Yes, as `android:emulator-<port>` |
| A phone whose exact adb serial the owner chose (`phones`) | Yes, as `android:<ro.serialno>` |
| Any other phone (USB or `<host>:<port>`) | No. It is only listed under `phones` |
| `adb-<serial>._adb-tls-connect._tcp` (adb found it on the network) | Never, also when it is in `phones` |
| `127.0.0.1:<port>` (a phone lent through `mesh/adb.ts`) | Never, also when it is in `phones` |

## Phones

Choices live in config.json `screens.phones` `{usb, chosen: {<adb serial>: {agents}}}`; nothing is chosen and USB is off at first. USB on restarts the station's own server without `ADB_USB=0` (it then contends with Android Studio's adb for USB phones). Wi-Fi: the owner types the Wireless debugging address and the station runs `adb connect` on its own server; the phone must already trust this machine's adb key (the station never pairs).
`GET /screens?devices=1` adds `phones: {usb, list}`; `POST /screens/phones` takes `{usb}`, `{serial, shown, agents}`, `{connect}`, or `{disconnect}` (Full access only). A phone screen is `android:<ro.serialno>`, never `closable`; previews do not turn its screen on.

## The list

Each device: `{id, kind: "android", title, width, height, peek: true, capabilities}` with `input`, `buttons`, `panels` (from `dumpsys display`), `poses`, `closable` (SIGTERM to the emulator process, never `emu kill`; never on the station's own initiative). `avds` lists startable AVDs; `POST /screens/start` `{avd}` starts one headless on the station's adb server (it outlives the station). Only one who may drive starts or closes a device.

## Which device

`instance` hashes the AVD name, kernel `boot_id`, and the emulator pid; views, closes, and put-backs must name it (409 otherwise), and the station rereads it before each. A close also rechecks the pid's start time (≥ 5 s difference: 409). Accepted race: views and input still use the serial after the check, so a port reused within that gap can receive a wrong rotation, pose, or key. Starts run one at a time and stop an emulator that has not bound its port in 30 s.

## A view

scrcpy server pushed to `/data/local/tmp/stillfail-scrcpy-<id>.jar` (removed after start) over the view's own `adb forward`; protocol pinned to the file's version. H.264 only (other viewers refused before anything runs); packets over 32 MiB end the view; `fps` ≤ 120. Rate by long side: 2 Mbit/s at 480, 3 at 720, 5 at 1080, 7 at 1440, 8 above; long side ≤ 2560. Previews: 2 fps, 300 kbit/s, two per client, six per station. `open` fails with `ScreenRefused` (never hangs) when `scrcpy-server` is absent, adb is silent for 15 s, the program exits before listening or sends nothing for 15 s, or the view closes while opening.

## Text

Printable ASCII ≤ 300 bytes is typed (`INJECT_TEXT`); other text replaces the device clipboard and pastes. `deviceInput` takes 1–4096 UTF-16 units.

## Rotation

`rotate` runs `wm user-rotation` (scrcpy's own rotate does nothing on Android 16), with `wm fixed-to-user-rotation enabled` on foldables. The station records the original values and puts them back (`cmd device_state state reset`) a minute after the last driving view ends, on close, and at station stop, only on the boot it turned.

## Fold

`cmd device_state print-states` yields `closed`, `open`, and `book` poses; `{t: "pose", name}` runs `cmd device_state state <id>`.

## scrcpy-server

Not in Git: `scripts/native.ts` part `scrcpy-server` downloads unmodified `scrcpy-server-v5.0.1` and verifies its pinned SHA-256 (a mismatch fails the build; this file runs on devices). `scripts/bundle.sh` places it as `station/scrcpy-server` with `station/scrcpy-server.LICENSE` (Apache-2.0, `vendor/scrcpy/LICENSE`). A checkout runs `node scripts/native.ts run scrcpy-server -- <command>` (sets `STILLFAIL_SCRCPY_SERVER`). Change `SCRCPY` in `scripts/native.ts` and `SERVER_VERSION` in `src/screens/android.ts` together after reading scrcpy's protocol changes.

## App logs

Same route as a simulator's ([App logs](simulator-screen.md#app-logs)); `logcat -v threadtime -T 1` pinned to the serial.

## Debugging an app

Emulators only (a phone's contents are a person's own), same routes and authority as a simulator (`src/screens/android-debug.ts`): `restart` (only third-party packages), `screenshot`, `record` (`screenrecord --time-limit 180`, SIGINT only to its own recorded PID), `install` (`adb install -r -t`, not started), `appearance` (API 29+).

## A link in a message

`comma:screen/<device id>/<screen id>` (`display`, `android:<serial>`, `simulator:<udid>`, percent-encoded) on its own line renders a card (`ScreenLink.tsx`) with Settings › Debug on. A display has no preview because viewing wakes it. Titles never use raw ids or serials.

## Agents on a device

`env.android` device mode (`src/screens/android-agent.ts`), only where the connection says `android_device_tool: true` and `android: {protocol_version: 3, mode: "device"}`, the tenant's `android_control` names `device`, the `android-control` plugin is on, and the caller is a Worker.
- `status` (emulators and phones chosen with `agents`), `start {target, instance?, lease_seconds?}` (60–3600 s, default 600, one lease per device, else `android_leased`), `observe`, `tap`, `swipe`, `type` (printable ASCII), `key` (no power key), `launch {package}`, `end`.
- Every action rechecks the lease, deadline, device identity, and the owner's permission after each adb answer (`android_lease_expired`, `android_phone_not_offered`, `android_target_replaced`).

A phone has more rules:

1. Only when its owner turned `agents` on for it.
2. The first lease per Conversation needs the owner's `computer_use_start` approval (capability `android_phone`); Salix grants `consent` only from an approved request of that Conversation, device, and phone, and drops an Agent's own `consent` argument (`android_consent_required`). Outside a Comma Conversation phones are refused.
3. During a lease the phone shows touches and a notification; `end` answers only after both are put back, and station stop waits for every put-back.
4. Turning `agents` off or hiding the phone ends its lease before the change is answered.
5. A locked (or unknown) phone takes only `key wakeup`; agents never type a PIN.
6. While a person drives the device, agent input is refused (`android_held_by_person`).

Phones shared through the mesh ADB tunnel stay out of the screen panel.
