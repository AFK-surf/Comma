# Comma in Pion (`clients/pion`)

Comma's client rewritten in Pion on Invar (AFK-surf/invar). A Pion workspace of its own (`pion.toml`): the pnpm
workspace does not scan it, and the Electron, Web and mobile clients do not depend on it. `clients/AGENTS.md` and the
root `AGENTS.md` also apply.

## Packages

Rules only here, under 16 KB: every rules file a session touches is handed to its agent. What a package or file does is
said in its own sources' head comments; read them there. Never add a per-file inventory, a feature list or progress
to this file.

- `comma_tokens`, `comma_icons`, `comma_i18n`: design tokens, icons and logos, message catalogs. Their `*_made.pion` files are generated from `clients/shared/tokens`, `clients/shared/i18n`, and the icon/logo sources in `clients/packages/ui` (see Rules and Commands).
- `comma_workspace`: a workspace's kind and grants (`workspace-capabilities.ts`), the only place a kind's string is
  read; the core, the bridge and the pages ask it (`scripts/check-i18n-usage.mjs` holds it so).
- `comma_ui`: the component library: Comma's look over Invar's headless controls, view tree and motion.
- `comma_liquid`: the Liquid Glass kit for surfaces standing on a system backdrop (`comma_ui::backdrop_liquid`), the only package outside `comma_mobile` that depends on `lg`.
- `comma_app_state`: the app's state without IO. `AppModel` (signals) changes only through `AppModel::dispatch(AppAction)`, which returns the `Effect`s the host carries out; a capability the host lacks (`MoreFeed::Abilities`) is said, never waited on. Fixture data is made up (`lin@example.com`).
- `comma_app`: the pages, command palette, Chat Sidebar and cards over `comma_ui` and `AppModel`; `app_root` is the whole app. Web views (PDF, Mini Apps, security check, the sidebar's browser) are the host's, mounted in their slots.
- `comma_ui_shots`: offscreen pictures named as the React parity baselines are.
- `comma_protocol`, `comma_core`, `comma_store`, `comma_tls`, `comma_net`: the wire protocol, the headless sans-IO core, the cache, TLS and the native host. A Mini App's identity is the session's, never the frame's.
- `comma_bridge`: what the desktop, browser and phone apps share without IO: keeps `AppModel` in step with `comma_core`. The bridge syncs before a frame when the model's `rev` changes, never inside the dispatch that made it. Each app gives what differs through `BridgePorts`.
- `comma_desktop`: the desktop app. The render thread runs Invar's window and the core; one worker thread runs `comma_net::NetHost`; only `Send` values cross (`HostCall`, `NetEvent`), and a bearer never does. The OS integration goes through Invar's `hostapi` only. One stand-in until the pinned host answers it itself: `native/ime_level_mac.m` gives the host's view the input method's `-windowLevel`, and goes with the pin that does. Optional helpers are found where they are, never pretended. On Windows the net worker starts once the window is up, so a second launch handing over never opens the vault or the cache. It needs Invar's native host: build it on its own, never in the pure packages' test run.
- `comma_update_helper`: `invar-updater.exe`, which puts an inheriting Windows build in place; package-win.ps1 packs it beside the program.
- `comma_web`: the app in the browser on Invar's Web host (no DOM widgets). Sessions use HttpOnly cookies and any in-memory bearer stays in `VaultBook`; zero session credentials or device private keys (e.g. `stations.endpointKey`) are ever written to browser storage. Non-credential preferences and per-account UI caches persist in IndexedDB (`comma-web-store-v1`) under an explicit key allowlist (`comma_web/src/store.pion` + `web/store-bridge.mjs`). Standalone `/c/<token>` external email guest sessions keep their scoped guest token only in browser `sessionStorage` (`comma:collab-guest:v1:*`), use `credentials: "omit"` + `referrerPolicy: "no-referrer"`, and never touch account `VaultBook` or cookies.
- `comma_phone`: what both phone apps say and pick with no look of their own (the demo, Home's rows, words). It depends on no component library.
- `comma_mobile`: the iOS app, laid out as the native iOS app; no IO and no native host in the package (`app/` is the entry). Secrets are kept in the Keychain.
- `comma_android`: the Android app, on AFK-surf/invar-ui's `mobile_*` components; no IO and no native host in the package (`app/` is the entry). Secrets are kept in a file sealed with an Android Keystore key.
- `comma_mesh`: this device's endpoint on the mesh, and `comma/mesh/1` on it, on the Pion iroh of `pion-packages`. Its end-to-end tests run against a station on the Rust iroh (`clients/packages/mesh/native/examples`).
- `comma_host`: what the native apps share around the core: the net worker, the Mini App host (bundle served from memory under a strict CSP, calls only through comma_core's broker), the file picker and the desktop's window book.

## Rules

- No design number is typed by hand. A token comes from `comma_tokens`. A Tailwind step is `tw(n)` (`src/tw.pion`). A
  component's arbitrary value (`px-[14px]`, `rounded-[5px]`) is written where it is used, with the class it comes from
  in a comment. If a value is missing from Comma's tokens, add it in `clients/shared/tokens` first, then regenerate. The macOS menu bar chat panel (`tray_chat.pion`) keeps what was measured on its reference recording, each number with its source in a comment.
- Never edit a `*_made.pion` file. Change the source and run the generator. CI runs every generator with `--check`.
- A component takes its look from the React component of the same name in `clients/packages/ui` (its `styles.ts`, its
  classes, `styles.css`). Read the source; do not estimate from screenshots.
- Behavior (role, keys, focus, press) comes from Invar's `headless` package; a part adds only Comma's look.
- What floats (tooltip, menu, dropdown, popup, dialog, toast) is made in the root's `Layer` (`layer_node`). Make the
  layer before the parts that use it.
- Settings second-level detail views and forms MUST use `SettingsSubpage` / `AppModel` subpages (1:1 with Electron's
  `SettingsCategoryDetail`), never a modal dialog stacked over Settings; reserve `dialog_node` for two-button
  confirmations, single-field renames, or surfaces that are `<Dialog>` in Electron. Any dialog whose close path clears
  backing state MUST latch its displayed snapshot so its 150 ms exit fade never flashes empty or reset UI.
- Something that enters or leaves by its size keeps its opacity on its scale (`seen_at`, `clients/AGENTS.md`), but for the macOS menu bar chat panel (`tray_chat.pion`), whose opacity is its scale.
- In the macOS menu bar chat panel (`tray_chat.pion`) a message's card (`Part::Card`, but a Mac app's item) and its
  task card (`Part::TaskCard`) are each one row that hands the message to the main window's Home (rows `sm` apart,
  with none of a card's margins); a generated UI already taken by Home renders nothing in the panel either, and a
  Home-widget reply thumbnail card clicked in the panel opens that widget in the main window. The panel's list follows
  neither the main window's find nor `AppModel::more.step_reveal`: the task dock's Answer shows a message the panel's
  list holds, there and once, and hands any other to the main window.
- Invar's `ui::run` moves the window only for a cause: what a `show` makes or lets go outside `view::transition` is
  there or gone at once, its `leave` and its way down a column skipped. A person's act is that cause: through the
  model (`AppModel::act`, told as one once `comma_app::follow_device_prefs` sets `set_act_within`), or a view's own
  signal set in a handler through `comma_ui::cause`. The Tester (`Tester::tree`) moves only for one too, so the tests
  see what the app does. Containers move as `comma_ui`'s `presence.pion` and the phone's `motion.pion` say (the React
  and iOS sources' tokens and springs); a floating surface shows its ground before its words (`ground_share`,
  `words_share`) or fades as one group (`group_alpha`, as Settings' and New task's cards do), never words over words.
- Comma's surfaces are solid on the desktop and in the browser (`comma_ui`, `comma_app`, as the React components):
  never glass there, but for the Windows tray menu (`tray_menu.pion`) and macOS menu bar chat panel (`tray_chat.pion`),
  which stand on the system's backdrop where the host gives it and are solid where not. On the menu bar chat
  panel's backdrop the controls that float (its composer, avatar, name, and call button) go through
  `comma_ui::backdrop_glass_capsule`: where the host supports system glass pieces (`ui::system_glass_here()`,
  macOS 26+), each mounts a native `NSGlassEffectView` piece with no custom edge or shadow (the piece punches a
  destination-out hole that erases canvas content painted before it, so content meant to remain visible cannot show
  through from underneath); otherwise they use Invar's Liquid Glass (`lg`, never two overlapping: the avatar, whose
  foot the name lies over, stays a film there). Its content (the replies' bubbles, the rows that stand in cards'
  places) stays a film that lets the backdrop through (`chat_on_glass`, `glass_film_tile`, `glass_film_ground`); the
  user's own bubble stays solid there, under its white words. Unfolded, the chat that scrolls up under the avatar, name
  and call button goes soft there through `comma_ui::backdrop_scroll_edge` (Invar's scroll edge with no veil: a frost,
  the one glass that lies under those).
  The iOS app (`comma_mobile`) follows the native one: what floats over its content
  (the tab bar and the router's circle, Home's status switcher and task header's capsule, the composer, the bars'
  round buttons and capsules, the tab bar's menu and pull menus) is Liquid Glass, as `.commaGlass`
  (`Shared/Design/CommaGlass.swift`) is, built directly from Invar's native `lg` components
  (`lg::liquid_bottom_tabs_node`, `lg::liquid_segmented_node`, `lg::liquid_icon_button_node`,
  `lg::liquid_bar_pill_group_node`, `lg::liquid_pill_group_node`, `lg::liquid_panel_shell_node`, and
  `lg::liquid_scroll_edge_node`); its content (pages, rows, cards, bubbles) stays solid. Never call
  `paint::Glass::liquid`, `lg::liquid_capsule_decorate`, or `ui::NativeView::system_glass` directly
  (`comma_ui/src/backdrop_glass.pion` alone calls `ui::NativeView::system_glass`; `comma_liquid` alone calls
  `lg::liquid_capsule_decorate` outside `comma_mobile`, provided by apps standing on a system backdrop through
  `comma_ui::backdrop_liquid`; `comma_ui` and every package `comma_android` depends on never take `lg`), and never
  put `lg` glass in `lg` glass.
- The Android app (`comma_android`) is solid: no `lg`, directly or through another package. Its pages lay out only
  public `mobile_ui` components (no padding, ground, radius or color of their own) and take every size from
  `mobile_tokens`; its icons are Invar's by name, and only a brand's mark is Comma's own (`brand.pion`).
  What `mobile_ui` lacks is added there first. Its `mobile_audit` tests hold every page.
- Pure packages (`comma_tokens`, `comma_icons`, `comma_i18n`, `comma_workspace`, `comma_ui`, `comma_liquid`, `comma_app_state`, `comma_app`) depend only
  on Invar's pure packages, each other and `comma_protocol`, so `pionc test packages/<p>` runs on Linux without a GPU. Only `comma_ui_shots` depends on `host` and `film`. `pionc test .`
  runs the workspace's `default-members` (the packages without native code or a GPU); never `pionc test --workspace`.

## Commands

```sh
node clients/pion/scripts/gen-tokens.mjs [--check]
node clients/pion/scripts/gen-i18n.mjs [--check]
clients/pion/scripts/fetch-central.sh <dir>        # Central Icons, @shikijs/themes and TypeScript, install scripts not run
node clients/pion/scripts/gen-icons.mjs --central <dir> [--check]
node clients/pion/scripts/gen-brand-logos.mjs --central <dir> [--check]
node clients/pion/scripts/gen-code-theme.mjs --central <dir> [--check]
node clients/pion/scripts/gen-file-type-icons.mjs [--check]
node clients/pion/scripts/gen-app-icon.mjs [--check]
clients/pion/scripts/check-generated.sh <dir>      # every generator's --check and the messages' use, as CI runs them
pionc check --json clients/pion/packages/<p>
pionc test --json clients/pion/packages/<p>
PIONC=<pionc2> clients/pion/scripts/shots.sh [dir]  # light and dark PNGs, macOS Metal or Linux EGL
pionc run clients/pion/packages/comma_net/e2e      # the core and the native host over loopback sockets
PIONC=<pionc2> clients/pion/packages/comma_mesh/e2e/run.sh  # the desktop's mesh to a loopback station
PIONC=<pionc2> clients/pion/packages/comma_net/mesh_e2e/run.sh  # the core and native host to an own computer's loopback station
PIONC=<pionc2> clients/pion/packages/comma_net/live_e2e/run.sh [--controls]  # the same against a real Comma server from CI's image, on Docker or Podman; by hand or nightly, never in the merge queue
PIONC=<pionc2> clients/pion/packages/comma_desktop/scripts/package.sh <dir> [--identity inherit]   # release build, .app/.dmg/.tar.gz, sizes
node clients/pion/packages/comma_desktop/scripts/velopack-bridge.mjs --app <app> --version <v> --out <dir>  # an inheriting build as the Electron app's next Velopack release (drills; the workflow's identity inherit): never notarized
DOTNET_ROOT=<.NET> VPK=<vpk 1.2.0> bash clients/pion/packages/comma_desktop/scripts/velopack-bridge-matrix.sh  # macOS: the bridge with the real vpk, every way; rerun after changing it
python3 clients/pion/packages/comma_desktop/scripts/stub_api.py   # prints PORT <n>; then:
<dir>/comma_desktop --smoke-test http://127.0.0.1:<n>  # the whole app chain, no window; JSON, exit 0 if it held
<dir>/comma_desktop --probe https://salix-staging.comma.surf  # one unauthenticated HTTPS exchange
PIONC=<pionc2> clients/pion/packages/comma_web/scripts/build-web.sh <dir> [--channel staging|prod|dev] [--serve <port>] [--no-compress-report]  # wasm32 site, sizes (wrangler.staging.jsonc + PION_SPA=1 deployed via comma-pion-web-staging.yml)
PIONC=<pionc2> PION_SRC=<pion src> clients/pion/packages/comma_mobile/scripts/build-mobile.sh <dir> [--shots]  # iOS builds, sizes, simulator shots
PIONC=<pionc2> PION_SRC=<pion src> clients/pion/packages/comma_android/scripts/build-android-apk.sh <dir> [demo|staging|prod]  # debug-signed APK
```

Invar-ui is pinned the same way, at a commit whose own Invar pin is the one here: raise both together.

Every package is a member of the workspace (`pion.toml`) and takes each dependency from its `[workspace.dependencies]`
(`{ workspace = true }`), never a `git` source of its own. The Invar pin is one `rev` there: change all of its lines
together; the workflows read it from there. The Pion compiler is one
`PION_SHA` in `comma-pion-ci.yml`, `comma-pion-windows.yml`, `comma-pion-macos.yml`, `comma-pion-desktop-staging.yml` and `comma-pion-web-staging.yml`.
`comma-pion-ci.yml` checks both.
