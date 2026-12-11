# iOS Simulator screens

Booted iOS simulators use IDs `simulator:<udid>`; `GET /screens?devices=1` lists them and `POST /screens/<id>/view` requires the computer owner and Full access. Tests use a fake simctl, ps, and helper.

## Safety rules

1. Use CoreSimulator's simctl at `/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/simctl`, never `xcrun simctl` (it can run `xcodebuild -runFirstLaunch`, which prompts for an administrator password).
2. Only a person's `POST /screens/start` boots and only their `POST /screens/<id>/close` shuts down a simulator; the station shuts down nothing when it stops.
3. Never open Simulator.app or any window: `simctl boot` boots headless.
4. For a real-device check, create your own simulator and delete it afterwards; never touch another person's.

## The list

Only a Mac station with simctl and a running Computer Use helper lists available iOS devices (no watch, TV, or headset). Each booted device: `{id, kind: "simulator", title, name, model, instance, width, height, peek: true, capabilities}` with `input: touch`, `buttons` (`home`, `lock`, `volume`, `rotate`), `panels`, `chrome`, `poses` (iPhone Duo `closed`/`open`), `closable`, `logs`, `debug`. `simulators` lists shut-down devices; `POST /screens/start` `{simulator: <udid>}` boots one (422 if not listed or not shut down; access checked again just before boot).

## Which boot

`instance` hashes the UDID with its `launchd_sim` pid and start time. Views and closes must name it; another boot answers 409, so a stale tab cannot drive or close a later boot. A device without a readable boot is look-only and cannot be closed from here. Accepted race: a close by UDID can hit a reboot in the gap after the check.

## A view

One helper connection per view (`HelperView` in `src/screens/screen-pipe.ts`; `SimulatorStreamSession.swift`) via serve-sim (`vendor/serve-sim`): no capture permission or window needed. Only views on Control send input.

## Codecs

H.265 where the Mac encodes it in hardware, else H.264; previews get JPEG at most twice a second. A view asking for neither H.264 nor H.265 gets 415.

## Input

`sim-input.ts` maps checked input: left button to a finger (bottom 3% / top 2% are system gestures), wheel to a drag, keys to USB HID usages, ⌘⇧H / ⌃⌘⇧H / ⌘L / ⌘K to Home, switcher, lock, software keyboard, `{t: "device"}` for rotate and volume, `{t: "pose"}` for the Duo hinge, `{t: "button", page, usage, down}` for case buttons. Non-US text is pasted with ⌘V after `simctl privacy grant pasteboard` for that app, reset when the view ends; input waits for the paste banner (≤ 5 s). Previews and read-only members never reach the helper.

## Rotation

The helper tracks requested physical turns per boot; the picture and case follow them and fingers map back to framebuffer coordinates. CoreSimulator does not report physical direction, so a later Device Hub turn cannot replace it. A turned picture has no edge gestures.

## The device's case

`src/screens/sim-chrome.ts` reads Xcode's `/Library/Developer/DeviceKit/Chrome/<id>.devicechrome` on the Mac. These are Apple's files: pictures stay in the Mac's temporary files (`comma-device-chrome`), go only to those who may see the screen, and never enter this repository or an app. `GET /screens/<id>/chrome/<panel>/<turn>` returns base64 PNGs (404 for unknown panel). Without chrome the client draws a plain body.

## Foldables

Screen switches run `comma-duo-hid` (built from `vendor/serve-sim/Sources/SimDuoHID` by `package-computer-use-helper.sh`, signed with `duo-hid.entitlements`). It must carry `com.apple.security.cs.allow-dyld-environment-variables`, or `DYLD_ROOT_PATH` is stripped and no pose reaches the device. No intermediate hinge poses are exposed.

## App logs

`POST /screens/<id>/logs?mode=app|all[&app=<bundle id>]&instance=<instance>` (owner, not read-only, Full access) streams `state` frames `{logs}`, `{lines, dropped?}`, `{alive}`, `{ended}` while the request body is open. Ask Comma attaches at most the newest 100 kept lines as `app-logs.txt`. Bounds: 4 filters per device, 4 streams per station, 2000-character lines, 200 lines/s (bursts 400; crashes 10/s), 1000 lines kept, 2000 pending per reader.

## Debugging an app

`POST /screens/<id>/debug/<action>?instance=<instance>` (`src/screens/sim-debug.ts`):

| Action | What it does | Query |
| --- | --- | --- |
| `state` | `{recording, appearance}` | |
| `restart` | Ends and starts the newest running app a person installed. 404: none runs. | |
| `screenshot` | A PNG of the device, in its own pixels. | |
| `appearance` | Sets light or dark. | `value=light\|dark` |
| `record` | Starts `simctl io recordVideo`. | `panel=inner\|cover` on a foldable |
| `record-stop` | Ends it. The reply is the H.264 MP4. 404: nothing records. | |
| `install` | The request body is the file: `.ipa`, or `.zip` with a `.app` in it. The app is installed and started. | `name=<file name>` |

Only the owner with Full access and a view of this device in Control; the live boot, access, and Control are rechecked after an upload, and Watch or revocation prevents a pending install. Uploads ≤ 2 GiB (client sends ≤ 1 GiB), one per device; recordings stop at 10 minutes.

## A link in a message

`comma:screen/<device id>/simulator%3A<udid>` on its own line renders the simulator's card ([android-screen.md](android-screen.md)).

## Agents on a simulator

Workers lease a booted simulator through `env.screen` (`src/screens/simulator-agent.ts`) only where the device connection says `screen_device_tool: true` (else `screen_capability_missing`). It is gated by Full access, the Worker role, and the owner's `computer_use_start` consent card (capability `ios_simulator`), not by `android_control`.
- `status`; `start {target, instance?, lease_seconds?}` (60–3600 s, default 600, one lease per simulator); `observe` (PNG ≤ 24 MB); `tap`, `swipe`, `type`, `key` in screenshot pixels; `end`.
- A person in Control always wins (`screen_held_by_person`); a swipe rechecks its lease after each move. Views get `agent` and `agentPointer` in `state`.

Live check: `scripts/simulator-agent-live.sh` (creates and deletes its own simulator).
