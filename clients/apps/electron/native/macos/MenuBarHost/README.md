# Comma Menu-Bar Host

`CommaMenuBarHost.app` shows the Comma menu-bar item and menu on its own idle main thread, so menu tracking never waits for Electron Main. It holds no credential, session, workspace, or chat data. It keeps the bundle id `<app bundle id>.side-chat` (`menuBarHostBundleId` in `scripts/native-paths.ts`) because macOS keys the item's place and setting by it.

```sh
pnpm --dir clients --filter @comma/electron build:native            # or build:native:menu-bar
pnpm --dir clients exec vitest run apps/electron/test/native-build.test.ts -t "menu-bar helper"
```

## Runtime contract

Main (`NativeStatusMenuService`) starts it with only `LANG`, `LC_ALL`, `LC_CTYPE`, `PATH`; generated newline-delimited frames on stdin (`CommaStatusMenuHostFrame`) and stdout (`CommaStatusMenuClientFrame`), diagnostics on stderr. Main sends `status-menu.show`/`hide`; the helper answers `status-menu.ready`, `select` (row id), `result`, and `protocol-error`. It exits when stdin closes; Main kills it after 2 s, and never shows two items at once.

## Menu-bar item

Main owns the menu and runs every row (including Quit); the helper only reports choices plus `openId`/`closeId`. If the helper is lost, Main draws the menu with Electron's Tray until the item is toggled. No row has an AppKit key equivalent. Open-menu updates change rows in place only when id, kind, and width fit; other changes wait for close so nothing moves under the pointer. Packaged discovery is fixed below `Resources/native/macos`.
