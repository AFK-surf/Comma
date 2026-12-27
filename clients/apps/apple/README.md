# Native Apple apps

Xcode 27.1, Swift 6, XcodeGen 2.44.1. Contracts: [Client contracts](../../../docs/clients.md#native-apple-clients), [credentials](../../../docs/identity-security.md#native-apple-credentials), [session recovery](../../../docs/identity-security.md#saved-native-sessions).

```sh
pnpm install --filter '@comma/core...'
pnpm --filter @comma/i18n compile
xcodegen generate --spec clients/apps/apple/project.yml   # also fetches Hermes into Vendor/hermes
xcodebuild -project clients/apps/apple/Comma.xcodeproj -scheme Comma \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
swift test --package-path clients/packages/apple-core    # Watch client
```

Run CommaTests (Comma scheme, iPhone simulator) and WatchCallTests (CommaWatch scheme). UI suites: `ChatImagePreviewTests`, `ChatVideoPlaybackTests`, `ChatImageUITests`, `ShareCardTests`, `MessageTextSelectionUITests`, `MiniAppRuntimeTests`, `MiniAppsManagementTests`, `MiniAppLinkTests`, `PhonePersonalMeetingsTests`, `PhoneMigrationTests`, `PhoneDesktopFeatureCoreTests`, `PhoneMigrationScreenshotTests`, `ReviewPromptTests`, `PerformanceRecordTests`.

## Signing and backends

Debug and Release use `surf.comma.ios` against staging; development signing uses the APNs sandbox, TestFlight and App Store APNs production (one bundle ID cannot combine both). Override `COMMA_PHONE_BUNDLE_ID`, `COMMA_API_BASE_URL`, `COMMA_APP_NAME`, `COMMA_PUSH_ENVIRONMENT` (`production` for distribution) for another flavor.
TestFlight and development builds hide a backend switch (tap Settings > Version or the login Comma mark seven times): only `salix.comma.surf` and `salix-staging.comma.surf`; switching removes this device's push registration, ends Live Activities, and closes. App Store builds ignore it. Each backend keeps its own session and stores; the Watch follows the iPhone.
Google sign-in: `comma.google_auth.ios_client_id` for the signed bundle, reversed client ID callback with `/oauthredirect`, no client secret.

## Share extension

Sends links, text, ≤ 4 photos and ≤ 4 files (10 MB each, 25 MB total; message ≤ 12,000 UTF-8 bytes) to the Router chat as `message_type: quick_chat`. It runs no client core and only reads the session from `SessionCustody`'s Keychain record (service `surf.comma.ios.credentials`), never writing or revoking it. The `group.$(COMMA_PHONE_BUNDLE_ID)` App Group snapshot holds backend, account, Workspace, and Router chat, no credential, cleared at sign-out.

## Device screens

Settings › My devices views a station's simulators and devices over the mesh ([mesh README](../../packages/mesh/README.md)); the station authorizes capture and control, and the view ends in the background. Debug: `-DeviceScreenPreview <posture id>` (or `plain`). Screen-capture touch dots: launch Debug with `--show-touches` in the Simulator.

## Chat media

Video uses Core range reads (≤ 1 MiB per request, 3 per chat); sources without ranges keep the 10 MB whole-file limit. Decodes cap at 640 / 2,048 px with 24 / 48 MiB caches; reads stop after 30 s. Share as Image refuses selections over 600 visible characters and needs only add-only Photos access (`NSPhotoLibraryAddUsageDescription`).

## Dynamic UI

The transcript shows a declarative widget as a picture that one hidden runtime draws (`DynamicUIPictures`): one card at a time, 64 MB in memory, 1,200 pt tall at most. A widget with its own script shows its summary. A tap opens the widget in its sheet with its own runtime.

## Mini Apps

Requires iOS 18.4 (WebKit delegate that refuses file pickers). Nonpersistent WKWebView, sandboxed opaque-origin iframe; CSP blocks network, forms, and nested frames; navigation, popups, pickers, capture, and motion are denied. The bridge lives only in the main frame's named content world and binds to the host-opened Core session; app messages cannot select a session, method, grant, or confirmation. Links and Task proposals need native confirmation; draft text never sends. The member approves cloud access before the bundle runs (not a complete App Store data-consent claim). One container at a time; 10 s startup; 8 concurrent calls; 48 KiB chunks; 2,000 files / 25 MiB. Link tokens never reach the frame.
Universal Links: entitlements associate `app.comma.surf` and `app-staging.comma.surf`; the web Worker serves `/.well-known/apple-app-site-association` (no redirect or auth) naming `D9AAN3VJK8.surf.comma.ios` for `/a/*` only. Before release:

1. Deploy the merged web Worker through the mainline release flow.
2. Enable Associated Domains on the phone App ID. Regenerate its profile and update `IOS_APP_PROFILE_B64`.
3. Confirm the signed application identifier matches the AASA entry (update AASA for a custom bundle or prefix).
4. On a physical device verify cold and warm opens, sign-in continuation, revoked links, and the web fallback.

## Quick Control Computer

Off by default: Settings › Advanced › Debug turns it on (`comma.debug.quick-control-computer`, the desktop's `quickControlComputerEnabled`). Off, the call page has no Computer button and the Quick Control Computer shortcut refuses.
When enabled, a long press on Call or the `QuickControlComputerIntent` shortcut starts or opens a call. Shortcuts, Siri, Spotlight and the Action Button use this shortcut. After startup, the shortcut waits up to eight seconds for the session and Workspace.
The phone refuses a call that is ending or belongs to another account or Workspace. It also refuses a request if the account or Workspace changes while the call starts. The phone opens the first online computer's screen from the first complete device list for the call's Workspace. If no computer is online or the Workspace changes, the voice call continues without a screen.
The command bar accepts text only for an online computer in the current Workspace of a confirmed Router call. Other calls keep their audio.
The call asks for `call.mode` `cua` only while a screen is open on a named computer, and `voice` otherwise. The session says the last mode again after each `session.started` (resumes included) and, at most twice per change, when Salix reports another mode. Commands are never sent again.
Typed requests go as `call.command` to the open computer with a `client_request_id` ([messaging-voice](../../../docs/messaging-voice.md#websocket-voice-api)); words the server would refuse (over 4,096 bytes, or a frame over 16 KiB) stay unsent. One request waits at a time. It counts as taken when Salix names its id on a delegation, and its work then shows in the stage's task bar with Stop. Not sent, or not taken in 15 s, its words come back to the field; a timed-out one may still run, so the bar says to check the Tasks first, and a late take removes the unedited words. Switching or losing the computer, or closing the screen, drops the request.
After a successful stop, the phone sends `call.task_cancelled` for each active typed command of that Task. On resume, it sends unconfirmed stops again before new commands. Each terminal delegation update clears the corresponding stop.
Turning the setting off during a call closes the screen and returns the call to `voice`; the call continues.
Minimized, the call's bubble shows the open screen live, with the call's duration and its first Task. The screen streams only while the app is active. While another account is signed in, the screen stops and shows nothing of the computer, and the bubble shows only the call.

## Watch voice calls

The Watch uses HTTPS voice (iOS keeps WebSocket) and never CallKit (mainland China App Store). `comma://call` holds no credentials. Logs (`surf.comma.watch`) carry no media, key, or transcript.

### HTTPS voice transport

Served by `salix_web` on its normal listener; deploy the server before the Watch client. The GKE backend timeout covers the 4-hour call maximum.

- `POST /v1/agent-groups/:group_id/voice/http` streams `application/x-comma-voice` frames: 1-byte type, 4-byte big-endian length, payload ≤ 16 KiB. Types: 1 JSON, 2 audio, 3 `{handle, node}`, 4 `{code, reason}`, 5 heartbeat every 15 s.
- `POST .../voice/http/:handle` takes ≤ 32 KiB of type 1/2 frames with the original voice key, `X-Voice-Node`, and zero-based `X-Voice-Sequence`; wrong scope 404, duplicate/out-of-order/concurrent 409, unavailable owner 503. It forwards only to the named node and never creates a replacement call.
- `DELETE .../voice/http/:handle` ends the carrier and never waits for the upload lock.
- Clients send ~100 ms batches, one upload at a time, ≤ 32 KiB queued (4 KiB for controls); end after a 5 s upload timeout or 45 s without downlink. Calls do not resume after node loss. Billing carrier stays `websocket`.

Tests: `VoiceSocketTest`, optional `voice_swift_http`. Before a release, on a physical Watch against the deployed endpoint: duplex audio and interruption, a call over one minute, iPhone locked and wrist down, then mute, unmute, end, and a new call that releases the Group.

## TestFlight

GitHub Actions > iOS TestFlight from `main`; `source_ref` must be `main` or a tag on `main`; backend `production` (default) or `staging` (API URL only; APNs production either way). `version_bump`: `none`, `patch`, `minor`, `major` over the highest TestFlight, pending, or project version; build numbers always increase and are shared by phone, Watch, and Live Activity. After a bump, update `project.yml` and regenerate.

The `ios-testflight` environment uses the AFK-surf organization standard for GitHub Actions secrets and variables.

### Organization secrets

| Secret                          | Value                                                    |
| ------------------------------- | -------------------------------------------------------- |
| `IOS_DISTRIBUTION_P12_B64`      | Base64 distribution certificate and private key (`.p12`) |
| `IOS_DISTRIBUTION_P12_PASSWORD` | Password for the `.p12` file                             |
| `ASC_PRIVATE_KEY_B64`           | Base64 App Store Connect API private key (`.p8`)         |

### Organization variables

| Variable           | Value                                                       |
| ------------------ | ----------------------------------------------------------- |
| `IOS_SIGNING_SHA1` | Optional SHA-1 fingerprint for the distribution certificate |
| `ASC_KEY_ID`       | App Store Connect API key ID                                |
| `ASC_ISSUER_ID`    | App Store Connect API issuer ID                             |

### `ios-testflight` environment secrets

Set each secret to the single-line Base64 value of its `.mobileprovision` file.
The app and share profiles need `group.surf.comma.ios`.

| Secret                          | Profile         |
| ------------------------------- | --------------- |
| `IOS_APP_PROFILE_B64`           | iOS app         |
| `IOS_ACTIVITY_PROFILE_B64`      | Live Activity   |
| `IOS_SHARE_PROFILE_B64`         | Share extension |
| `IOS_WATCH_PROFILE_B64`         | Watch app       |
| `IOS_WATCH_WIDGETS_PROFILE_B64` | Watch widgets   |

### `ios-testflight` environment variables

| Variable               | Default            |
| ---------------------- | ------------------ |
| `IOS_TEAM_ID`          | `D9AAN3VJK8`       |
| `IOS_ASC_APP_ID`       | `6817786267`       |
| `IOS_TESTFLIGHT_GROUP` | `Internal Testers` |

Runners use self-hosted Tartelet, Xcode 27.1, XcodeGen 2.44.1, and ASC 2.6.0.
Re-run keeps version, build, and source. An immutable upload marker precedes upload; a retry after it reconciles Apple's build and never assumes a timeout means rejection (20-minute waits). A number conflict stops before the marker; use a new run or `resume_build_id` (with `version_bump: none`). Publication only adds builds to the internal group. One release per App ID at a time.

## App Store listing

`AppStore/metadata` (`asc metadata` layout): `app-info/<locale>.json` (name, subtitle), `version/<version>/<locale>.json` (keywords, promotional text, description). Name, subtitle, keywords, and description change only with a new version.

```sh
asc metadata validate --dir clients/apps/apple/AppStore/metadata
asc metadata push --app 6817786267 --version 1.0.3 --dir clients/apps/apple/AppStore/metadata --dry-run
```

## In-app purchases

StoreKit 2 (`iOS/Billing/StoreKitPurchases.swift`; [Store purchases](../../../docs/architecture/DOMAIN_CONCEPTS.md#store-purchases)): product id = Comma plan key (e.g. `comma_value_v1`); all subscriptions in one group, one level per tier. The server records each transaction before the app finishes it. Web subscriptions stay on the web. `Configuration/Comma.storekit` transactions are local only; test the full path on staging with a sandbox account.

## iPhone account and Task management

These screens use the desktop core calls and topics; limits live in the core. Rules the phone adds: plugin notices from another Workspace are ignored; account or Workspace changes retire pages so late results never act; archive, restore, Done, and Cancelled send `updated_at` as `expected_updated_at`; merge confirmation names the reviewed PR number and head; full API keys stay on their creation page and copies expire from the pasteboard after two minutes; generated widgets get only a bound MessagePort and cannot select a Core method. The rating prompt follows a third accepted result, foreground only, at most every 120 days.

## Performance recording

Development and TestFlight builds only (Settings › Diagnostics › Performance recording; off by default, no timers while off). Logs stay on the device in `Documents/perf/perf-YYYYMMDD[-N].log` (5 MiB × 3) and are exported only by Share recording. `-CommaPerfProbe` or `COMMA_PERF_PROBE=1` writes summaries to the system log (`surf.comma.ios` / `perf`).
