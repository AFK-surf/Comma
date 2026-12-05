# Comma in Pion (`clients/pion`)

Comma's client rewritten in Pion on Invar (AFK-surf/invar). A Pion workspace of its own (`pion.toml`): the pnpm
workspace does not scan it, and the Electron, Web and mobile clients do not depend on it. `clients/AGENTS.md` and the
root `AGENTS.md` also apply.

## Packages

- `packages/comma_tokens`: Comma's design tokens. `src/tokens_made.pion` is generated (`scripts/gen-tokens.mjs`) from
  `clients/packages/ui/src/tokens` and the component constants of `clients/packages/ui/src/styles.css`. `src/theme.pion`
  holds the OKLCH theme math (`colors_for(dark, Theme)`), the same math as `scripts/oklch.mjs`.
- `packages/comma_icons`: the Central Icons glyphs the clients import and the product mark. `src/icons_made.pion` is
  generated (`scripts/gen-icons.mjs`).
- `packages/comma_i18n`: the message catalogs. `src/messages_made.pion` is generated (`scripts/gen-i18n.mjs`) from
  `clients/packages/i18n/messages`; `src/i18n.pion` is the lookup, interpolation and plural API.
- `packages/comma_ui`: the component library: Comma's look over Invar's headless controls, view tree and motion.
- `packages/comma_app_state`: the app's state without IO: routes, the shell's geometry and Home's folds, the rail fold
  spring, keyboard shortcuts, the resize settle, sign-in and Theme Studio state, the Inbox, the command palette, the
  Chat Sidebar, the cards in a chat, Drive, Plugins, Mini Apps and People (`src/surfaces.pion`), Settings' categories
  and People's host data, this device's preferences and the commands for the host (`src/settings_state.pion`:
  `SettingsFeed`, `SettingsCmd` through `Effect::Settings`; the default Home view lands after sign-in, now or as the
  preferences come: `AppModel::landing`; Notifications gate `NotifyReview` and `NotifyRouter`:
  `AppModel::notices_allowed`), and the fixture data
  (made-up `lin@example.com` in "Smoke Workspace"). `AppModel` (signals) changes only through
  `AppModel::dispatch(AppAction)`, which returns the `Effect`s the host carries out and adds one to `AppModel::rev`;
  `AppModel::act` hands them to the sink `AppModel::on_effect` sets.
- `packages/comma_app`: the pages (Login, Home, Chat, Tasks, Inbox, Drive, Plugins, Apps, People, Settings with all
  17 categories: `src/settings.pion`, `src/settings_pages.pion`), the
  command palette, the Chat Sidebar and the chat's cards over `comma_ui` and `AppModel`; `app_root` is the whole app. A
  PDF, a running Mini App and the security check's page are web views the host mounts in their slots
  (`src/web.pion`: `set_web_views`; no host, the slot's placeholder); the Chat Sidebar's browser tab is the host's web
  view too (`set_browser_view`). An image and an Office document (`.docx`, `.xlsx`, `.pptx`, read with pion-packages'
  `zip` as `ooxml_zip` and `xml`: `src/office_preview.pion`) are drawn by the app from the bytes the host reads
  (`set_file_reader`). What the surfaces do beyond showing (Drive's filter and transfers, the composer's attachments
  and voice, Home's decisions, the recent tasks, notices) is comma_app_state's `src/desk.pion` (`AppAction::Surface`,
  `Effect::Surface`); `src/samples.pion` makes the demo's and the pictures' made-up files. The floating layer is made in the window's root
  itself (`own_layer`, passed to `login_page` and `app_frame`): `over_all` lifts only a child of the root.
  Appearance's Font size and Reduce motion apply to the whole window as they change (`follow_device_prefs`: Invar's
  `ui::set_font_scale` and `ui::set_motion_chosen`; comma_ui's motion ends at once while motion is reduced).
  `src/highlight.pion` is the native code highlighter; `src/code_theme_made.pion` is generated
  (`scripts/gen-code-theme.mjs`) from Shiki's vitesse themes.
- `packages/comma_ui_shots`: offscreen pictures of the gallery, the shell specimen and the app's pages, named as the
  React parity baselines are (`scripts/shots.sh`; `COMMA_SHOTS_ONLY=<prefixes>` draws some of them).
- `packages/comma_protocol`, `comma_core`, `comma_store`, `comma_tls`, `comma_net`: the wire protocol, the headless core
  (sans-IO), the cache, TLS and the native host. Mini Apps (`comma_protocol` and `comma_core` `src/miniapps.pion`,
  `clients/packages/core/src/miniapps.ts`): the Workspace's apps and their settings, link and grants, bundles (ustar,
  read with pion-packages' `tar`, kept by digest) and the broker an opened app calls through, its identity the
  session's, never the frame's. Each has its own `pion.toml`; they are not workspace members.
- `packages/comma_desktop`: the desktop app. The render thread runs Invar's window and `comma_core::Core`; one worker
  thread runs `comma_net::NetHost`. Only `Send` values cross (`HostCall`, `NetEvent`); a bearer never does. The pages
  are comma_app's, kept in step with the core by comma_bridge. `src/shell.pion` is the app in the operating system, through Invar's `hostapi` only: `comma://`
  links (the bundle's CFBundleURLTypes, the installer's `HKCU\Software\Classes\comma`, the .desktop MimeType;
  comma_app_state `parse_app_link`), the menu bar's or tray's icon, the global shortcut (`Alt+,`, ⌥, on the Mac, as
  the Electron app's), notifications for tasks that
  newly need review and for the Router's replies while the window is not in front (each only as this device's
  Notifications settings allow), launch at login, updates (`--update-feed`, Invar's `updater`), and the web views: the
  security check's page, a PDF previewed in Drive (the bytes the core read) and a running Mini App (comma_host's Mini
  App host, "Open in window" a window of the run's own; `COMMA_DEMO_APP=<id>|list` with `--demo` runs one at once).
  `src/browser_host.pion` is the surfaces' side: the system's file picker (comma_host's), saving a Drive file to
  Downloads, voice (none in this build: said in a notice), and the Chat Sidebar's browser (a sandboxed frame in a web
  view of the app's).
  On Windows the program is an app (`assets/mbui.env`: `MBUI_APP_ID`) whose window run is its single run
  (`MBUI_SINGLE_INSTANCE=gui`: `--probe` and `--smoke-test` run beside it); its net worker starts once the window is
  up, so a second launch handing over never opens the vault or the cache.
  `src/os.pion` says the system the build is for. Its package carries Inter, Geist Mono and the app icon
  (`scripts/package.sh`). It needs Invar's native host: build it on its own, never in the pure packages' test run.
- `packages/comma_bridge`: what the desktop, browser and phone apps share, with no IO and no platform: the bridge that keeps
  comma_app's `AppModel` in step with `comma_core` (the model changes only through its actions; what a person does
  becomes `CoreCmd`s): the session and sign-in, the tasks and the open chat with its cards (question cards, generated
  UI, an Agent's requests), Home's Router chat, the Inbox and its marks, Drive (a Markdown or code file previewed is
  read), Plugins (an install's sign-in page opened), Settings' areas and People (`src/workspace_extra.pion`: a category
  shown reads its area through comma_core's `CoreCmd::Extra`; the demo answers them), the phone's push token (`set_push_device`: registered for the
  session, ended before a sign-out), a new Task (the New task panel's `chat.startTask`), a PDF previewed in Drive read
  for the host's document view and an image or an Office document for the preview's drawing (`Bridge::document`); the
  surfaces' effects (`src/surfaces.pion`: attachments sent to the workspace's files through the core's
  `UploadGroupFile`, a save handed to the host (`Bridge::on_save`), Drive uploads refused (the hosted Drive takes no
  file from a client), Home's Refresh, a task's link, a Task archived (`SettingsCmd::ArchiveTask`, comma_core's
  `ExtraCmd::Archive`), the workspaces), Mini Apps (`src/miniapps.pion`: Apps listed, the app the model runs opened as a core
  session with its bundle, a link run through its token, a frame's calls and their answers, the grant or confirm asked
  on the page through comma_app's `AppsHost`); the window (`render_app`, `install_keys`, `follow_model`: a
  change of the model's `rev` asks for a frame and the bridge syncs before it, never inside the dispatch that made
  it); and the demo
  (`DemoApp`: the core on `FakeHost` with a scripted API, made-up data). Each app gives what differs through
  `BridgePorts` (its core and signals, how a command reaches the core, opening a link, the platform, the window's
  buttons) and `Bridge::on_shell` (the desktop shell's effects). Outside the workspace (it depends on `comma_core`);
  `pionc test packages/comma_bridge` runs on Linux without a GPU.
- `packages/comma_web`: the app in the browser: comma_app's pages over `comma_core` on Invar's Web host (wasm32 +
  WebGL2, `host_web`, no DOM widgets). Without `?api=` it runs comma_bridge's demo. With `?api=<origin>` it runs on that
  API through `src/net.pion`, the browser's network host on Invar's `hostapi` streaming HTTP (`fetch`, SSE as a
  streamed body): the bearer stays in the page's memory in comma_core's `VaultBook`, nothing goes to the browser's
  storage (a reload signs out), Google sign-in answers `unsupported`, and the API must allow the page's origin (CORS).
  `scripts/build-web.sh` makes the static site with Invar's `invar web build` and Comma's faces.
- `packages/comma_mobile`: the phone app (iOS and Android, one code), laid out as the native iOS app
  (`clients/apps/apple/iOS`): the floating Liquid Glass tab bar with the router's circle, Home with its status
  switcher, the router chat, a Task's sheet and its menu, the Inbox and its filters, Apps with a Mini App's run sheet
  (`src/apps.pion`), grouped Settings, the composer's attachments and microphone, and the model's notices as toasts
  (`src/overlay.pion`: toasts and bar buttons' pull-down menus), over `comma_app_state`'s model kept in
  step with `comma_core` by comma_bridge (`src/live.pion`: `mobile_app`; where the phone is, `MobileNav`, becomes the
  model's route). `src/ios.pion` holds the iOS app's design values, each named after its Swift source. No IO and no
  native host (outside the workspace, as comma_bridge is): `pionc test packages/comma_mobile` runs it on Linux over
  comma_bridge's demo. `app/` is the entry on Invar's native host: the demo, or live (`COMMA_MOBILE_ENV`) through
  comma_host's net worker, the push token Invar's host gives registered through the bridge, a Mini App in the system's
  web view and the composer's picker through comma_host (the desktop's own); built by
  `scripts/build-mobile.sh` (macOS: iOS Simulator `.app`, iOS device binary, Android `.so`). iOS links comma_net,
  comma_tls and comma_store natively (`[link.ios]`: the Keychain, Network.framework TLS from `native/tls_apple.c`,
  the system SQLite). Android links them with the system's SSLEngine through JNI (`native/tls_android.c`: the
  Java VM from Invar's Android host), an append-only file for the cache (`native/kv_android.c`) and the session file
  sealed with AES-256-GCM under a key of the Android Keystore (comma_net `native/secret_android.c`, checked on a desktop
  JDK by `native/test/secret_android_jdk.sh`); the session file and the cache are in the app's files directory, beside
  the cache directory `comma_store::temp_dir` says.
- `packages/comma_host`: what the native apps share around the core: the render thread's side (`NetApp`), the net
  worker (`run_net`: comma_net's host with the device's vault and cache), the Mini App host (`src/miniapp_host.pion`:
  the app's bundle served from memory in the system's web view under a strict CSP, `window.comma` put first in its
  `index.html`, its calls to comma_core's broker through `mbuiHost.post` and their answers by script; a window of its
  own on the desktop only) and the system's file picker (`src/picker.pion`). The desktop app and the phone app run it.

## Rules

- No design number is typed by hand. A token comes from `comma_tokens`. A Tailwind step is `tw(n)` (`src/tw.pion`). A
  component's arbitrary value (`px-[14px]`, `rounded-[5px]`) is written where it is used, with the class it comes from
  in a comment. If a value is missing from Comma's tokens, add it in `clients/packages/ui` first, then regenerate.
- Never edit a `*_made.pion` file. Change the source and run the generator. CI runs every generator with `--check`.
- A component takes its look from the React component of the same name in `clients/packages/ui` (its `styles.ts`, its
  classes, `styles.css`). Read the source; do not estimate from screenshots.
- Behavior (role, keys, focus, press) comes from Invar's `headless` package; a part adds only Comma's look.
- What floats (tooltip, menu, dropdown, popup, dialog, toast) is made in the root's `Layer` (`layer_node`). Make the
  layer before the parts that use it.
- Something that enters or leaves by its size keeps its opacity on its scale (`seen_at`, `clients/AGENTS.md`).
- Invar's `ui::run` moves the window only for a cause: what a `show` makes or lets go outside `view::transition` is
  there or gone at once, its `leave` and its way down a column skipped. A person's act is that cause: through the
  model (`AppModel::act`, told as one once `comma_app::follow_device_prefs` sets `set_act_within`), or a view's own
  signal set in a handler through `comma_ui::cause`. The Tester (`Tester::tree`) moves only for one too, so the tests
  see what the app does. Containers move as `comma_ui`'s `presence.pion` and the phone's `motion.pion` say (the React
  and iOS sources' tokens and springs); a floating surface shows its ground before its words (`ground_share`,
  `words_share`), never words over words.
- Comma's surfaces are solid on the desktop and in the browser (`comma_ui`, `comma_app`, as the React components):
  never glass there. The phone app (`comma_mobile`, iOS and Android) follows the iOS app: what floats over its content
  (the tab bar and the router's circle, Home's status switcher and task header's capsule, the composer, the bars'
  round buttons and capsules, the tab bar's menu and pull menus) is Liquid Glass, as `.commaGlass`
  (`Shared/Design/CommaGlass.swift`) is, built directly from Invar's native `lg` components
  (`lg::liquid_bottom_tabs_node`, `lg::liquid_segmented_node`, `lg::liquid_icon_button_node`,
  `lg::liquid_bar_pill_group_node`, `lg::liquid_pill_group_node`, `lg::liquid_panel_shell_node`, and
  `lg::liquid_scroll_edge_node`); its content (pages, rows, cards, bubbles) stays solid. Never call
  `paint::Glass::liquid` or `lg::liquid_capsule_decorate` directly, and never put glass in glass.
- Pure packages (`comma_tokens`, `comma_icons`, `comma_i18n`, `comma_ui`, `comma_app_state`, `comma_app`) depend only
  on Invar's pure packages, so `pionc test packages/<p>` runs on Linux without a GPU. Only `comma_ui_shots` depends on `host` and `film`. Test the
  packages one by one; never run a workspace-wide `pionc test .`.

## Commands

```sh
node clients/pion/scripts/gen-tokens.mjs [--check]
node clients/pion/scripts/gen-i18n.mjs [--check]
clients/pion/scripts/fetch-central.sh <dir>        # Central Icons and @shikijs/themes, install scripts not run
node clients/pion/scripts/gen-icons.mjs --central <dir> [--check]
node clients/pion/scripts/gen-code-theme.mjs --central <dir> [--check]
pionc check --json clients/pion/packages/<p>
pionc test --json clients/pion/packages/<p>
PIONC=<pionc2> clients/pion/scripts/shots.sh [dir]  # light and dark PNGs, macOS Metal or Linux EGL
pionc run clients/pion/packages/comma_net/e2e      # the core and the native host over loopback sockets
PIONC=<pionc2> clients/pion/packages/comma_desktop/scripts/package.sh <dir>   # release build, .app/.dmg/.tar.gz, sizes
python3 clients/pion/packages/comma_desktop/scripts/stub_api.py   # prints PORT <n>; then:
<dir>/comma_desktop --smoke-test http://127.0.0.1:<n>  # the whole app chain, no window; JSON, exit 0 if it held
<dir>/comma_desktop --probe https://salix-staging.comma.surf  # one unauthenticated HTTPS exchange
PIONC=<pionc2> clients/pion/packages/comma_web/scripts/build-web.sh <dir> [--serve <port>]  # wasm32 site, sizes
PIONC=<pionc2> PION_SRC=<pion src> clients/pion/packages/comma_mobile/scripts/build-mobile.sh <dir> [--shots]  # phone builds, sizes, simulator shots
```

The Invar pin is one `rev` in `pion.toml`. Change all of its lines together, with the same `rev` in the `pion.toml` of the
packages outside the workspace (`comma_core`, `comma_bridge`, `comma_host`, `comma_desktop`, `comma_web`, `comma_mobile` and
its `app`) and the `INVAR_REV` of `comma-pion-windows.yml` and `comma-pion-desktop-staging.yml`. The Pion compiler is one
`PION_SHA` in `comma-pion-ci.yml`, `comma-pion-windows.yml` and `comma-pion-desktop-staging.yml`. `comma-pion-ci.yml` checks
both.
