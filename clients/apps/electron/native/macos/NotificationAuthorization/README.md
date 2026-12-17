# Notification Authorization

macOS-only Node-API addon giving Electron Main `UNUserNotificationCenter` status, request, and badge, `CLLocationManager` authorization, and the system audio recording grant. It must run inside Comma's own process: macOS tracks authorization per bundle, so a spawned helper reports only its own.

```ts
const addon = loadNotificationAuthorizationAddon({
  isPackaged: app.isPackaged,
  logger,
});
await addon.authorizationStatus(); // "notDetermined" | "denied" | "authorized" | "provisional" | "unavailable"
await addon.requestAuthorization(); // the status after the user's answer
await addon.setBadgeCount(3); // "shown" | "cleared" | "unavailable"
await addon.locationAuthorizationStatus();
await addon.requestLocationAuthorization(); // + "restricted" | "servicesOff"
await addon.systemAudioAuthorizationStatus(); // "notDetermined" | "denied" | "authorized" | "unavailable"
```

- Request notification authorization before the first banner (`message-notifications-platform.ts`): while `notDetermined` the first banner races the prompt and macOS refuses it.
- Check location authorization before Share location turns on or a location card shares (`system-permission-authorization.ts`): without the grant, Chromium position reads only time out. The prompt needs `NSLocationWhenInUseUsageDescription` (packaged app and `scripts/dev-electron-bundle.ts` carry it); `denied`, `restricted`, or `servicesOff` open System Settings instead.
- Read the system audio grant when a recording starts (`modules/audio-capture`): the tap gives no error without "System Audio Recording Only", Screen Recording does not give it, and the tap's frames also carry the microphone, so silence cannot show a missing grant.
- A request returning `notDetermined` means the OS declined to ask (from-source `Electron.app` or an unsigned package sharing a bundle id); such builds cannot post notifications.
- Badges use UserNotifications, so they respect the "Badge application icon" switch. Settings treats only `denied` as turned off.

Build: `pnpm build:native` or `pnpm build:native:notification-authorization` → `dist/native/macos/comma-notification-authorization.node` (packaged outside ASAR).
