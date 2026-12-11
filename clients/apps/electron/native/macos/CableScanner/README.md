# caBLE Scanner

macOS-only Node-API addon for phone-passkey sign-in: it only listens for the phone's Bluetooth LE advert (proof of proximity plus tunnel routing ID), never connects, and holds no keys; Main decrypts adverts with its own QR key and ignores others (`src/main/modules/browser-sidebar/hybrid`).

It scans like Chromium (no service filter, duplicates allowed) and reports 20-byte service data under `FFF9` (FIDO) or `FDE2` (Google, iOS 16), plus Bluetooth state `on`, `off`, `denied`, `unsupported`, `pending`. The first scan creates `CBCentralManager` and shows the Bluetooth prompt (`NSBluetoothAlwaysUsageDescription` in `forge.config.ts`); `authorization()` reads without asking.

```ts
const addon = loadCableScannerAddon({ isPackaged: app.isPackaged, logger });
addon.scan({ advert: (data) => {}, state: (state) => {} }, signal); // concurrent scans share one; stops when the last signal aborts
```

Build: `pnpm build:native` or `pnpm build:native:cable-scanner` → `dist/native/macos/comma-cable-scanner.node` (outside ASAR).
