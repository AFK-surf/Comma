# Desktop screens

Mac stations expose app windows and the main display, Windows stations the main display, Linux stations the user's X11 desktop; the display source ID is `display`. Behavior is covered by `test/mesh-screens.test.ts`, `test/win-screen.test.ts`, `test/x11-desktop.test.ts`, `test/mesh-linux-screen.test.ts`, `test/screen-pace.test.ts`, `test/screen-timing.test.ts`, and `ComputerUseHost/Tests/CUTests`.

## The Mac's helper

`src/screens/helper.ts` talks to the Computer Use daemon's socket (`CUStream/ScreenView.swift` lists the messages). Frames are encoded only when the station asks (`screen-pace.ts`), H.265 where hardware allows, else H.264. Capture is sRGB (Display P3 with `gamut: "p3"`); timestamps include the time the Mac slept (`CUStream/HostClock.swift`).
Screen Recording takes effect only in a new process: the daemon restarts itself once (`code: "restart"`); if the grant is still missing the view is refused naming System Settings > Privacy & Security > Screen & System Audio Recording.

## Linux

Each view uses only the station user's own active graphical login (`loginctl`, local preferred), else the station's inherited environment; never another user's login or X11 credentials. `ffmpeg` (`x11grab`, ≤ 15 fps, ≤ 3840×2160) and `xdotool` come from `PATH`; when missing on Debian or Ubuntu, the first view extracts a private copy into `<data>/screen-tools/apt` without installing anything or running package scripts (views waiting over 8 s are refused with "preparing"). Wayland sessions are refused. No clipboard, audio, or resize; all monitors form one picture.

## Who may view it

Over the mesh only (`src/mesh/screens.ts`, `src/mesh/device-mesh.ts`): the computer's owner, while the computer's access is Full, with the client's Debug setting "computers over the mesh" on; a view drives only when it asks for control and its member may drive.
A coding sandbox (`SALIX_CONNECTOR_TASK_SCREEN`) shows its display only to the Task's owner, look-only, with no other mesh routes; Salix's grant lapses three minutes after it was last renewed (`STALE_MS`). `capabilities.screen_active` reports browser use on the display; `comma-display.service` (`Xvfb :99`) starts on demand.

## How a view runs

Windows uses `comma-desktop-screen` (`COMMA_STATION_DESKTOP_SCREEN`, else beside `main.js`; Windows 10 1903+), one process per view (`native/desktop-screen/src/main.rs` lists the messages). A process that ends by itself restarts at most three times a minute. A capture refusal ends the view with `endedCode: "screen_refused"` and the client shows a retry, never a reconnect loop.

## Input

Only `move`, `down`, `up`, `scroll`, `keydown`, `keyup` pass (`helperInput`). Keys go by scan code regardless of layout. SendInput cannot reach the sign-in screen, UAC's secure desktop, or elevated apps.

## The pointer

The video omits the pointer; `cursor` `{x, y, shape}` travels in the view's state.

## Which computers offer a view

`capabilities.screen_view` is true on a Mac with the Computer Use helper, on Windows with the program, on Linux, and on a coding sandbox with a display; Salix exposes it as the device's `screen_view` (false for old stations). Clients never offer the display of the computer they run on. Unreachable computers are retried by the client.

### A server that does not send the field

Owner-approved compatibility policy for old or self-hosted servers (`screenSaid` in `clients/packages/core/src/comma/schemas.ts`): an explicit boolean wins; otherwise `os` (else `system_info.os_type`) of `darwin` or unknown means true, anything else false. True means "may try", not a confirmed capability.

## Clipboard and sound

Wire kinds (`screen-wire.ts`): 4 clipboard out, 5 `audioConfig`, 6 audio, 21 clipboard in, 23 `sound`. Bounds: text ≤ 1 MB, PNG ≤ 8 MB, audio 48 kHz stereo in 20 ms packets (`pcm_s16le` or Opus).
- The clipboard flows only for a view that drives the screen now; frames while watching, of unlisted types, or past bounds are dropped, and a frame past 2 bytes + 8 MB ends the view. Only changes after the watch starts are sent.
- System audio only when the view asks; never in previews; never for a view of the app's own computer (it would loop). The microphone is never captured.
- Comma's own sound is excluded on macOS 14.2+ with "System Audio Recording Only" (Core Audio process tap; the helper asks via `TCCAccessRequest`) and on Windows build 20348+ with `COMMA_APP_PID` (process-tree loopback). Otherwise it is captured, and two computers viewing each other unmuted loop; each view reports this in an `{audio}` event.

## Frame timing

Off by default. On a Mac:

1. Quit the Comma app; run `launchctl setenv COMMA_STATION_SCREEN_TIMING 1`; open the app.
2. Open a view of the Mac's `display` or `app` from another computer (previews do not log).
3. `grep 'frame timing' "$HOME/Library/Application Support/@comma/station/station.log"` (`@comma-staging`, `@comma-dev` for other flavors).
4. Turn off with `launchctl unsetenv COMMA_STATION_SCREEN_TIMING` and reopen the app.

Lines (at most one per second, 120 frames each) list per-frame stage times (`src/mesh/screen-timing.ts`). Differences mix link, loop, and decoder waits; client times are on client clocks with no offset; display time and Windows/Linux encoder times are not recorded.

## Link statistics

Views (not previews) report `rtt` (ms) and `loss` (% over ~10 s on the chosen path) in `state` when they change.

## Picture quality (画质)

| 画质 | The bounds that the client asks | The bit rate's ceiling | A slow link |
| --- | --- | --- | --- |
| 自动 (no `quality`) | A computer: none, so the station uses 1920×1080. A device: its `side`. | Pixels × 16 a second (1080p: 33 Mbit/s), at most 60 Mbit/s | The Sizer asks 1280×720. |
| 流畅 (`smooth`) | 1280×720. A device: its long side at most 1280. | Pixels × 6 (1080p: 12.4 Mbit/s) | The Sizer asks 1280×720. |
| 高清 (`hd`) | 1920×1080. A device: its long side at most 1920. | Pixels × 16 | The Sizer asks 1280×720. |
| 原画 (`original`) | 7680×4320: the largest size that the source supports (see "Platforms") | Pixels × 16 | The Sizer does not make the picture smaller. The link gets fewer frames. |

Through Salix every choice is held to `SALIX_RATE` (8 Mbit/s): a request policy, not a wire cap or bandwidth guarantee; the relay's `@node_budget` is shared. The choice is kept per account on the device (`devices.chooseScreenQuality`) and changing it opens a new view. Old stations and clients ignore `quality`. Linux and Android cannot change size mid-view; Android's 原画 long side is at most 2560 at 8 Mbit/s.

## Build and release

`scripts/native.ts` part `desktop-screen` (win32-x64) is cross-built with cargo-zigbuild for `x86_64-pc-windows-gnu`; `scripts/bundle.sh win32-x64` puts it beside `main.js`.

## Transport limits

Six concurrent previews per station, two per mesh device; computer desktops have no JPEG preview.
