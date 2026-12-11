# NotchKit

Local Swift package (linked by `../NotchHost`) that owns the notch window lifecycle, screen and hardware-notch detection, presentation state (`collapsed`, `active`, `notifying`, `expanded`), click behavior, compact layout centered on the physical notch, and expanded sizing. The host owns whether there is activity, when to notify, and the slot and content views.

## Public API (`Sources/NotchKit/`)

- `NotchController`: `start`, `update(scene:)` (before or after start), `open` (ignored without activity), `close`, `toggle`, `pulse`, `stop`; `automationIdentifier` is the window's `NSWindow.identifier`.
- `NotchScene` (`NotchScene.erased { ... }`, `NotchScene.hidden`); a new `notificationToken` plays the bounce once.
- `NotchExpandedSizing`: `.intrinsic`, `.clamped(min:max:)`, `.fixed` (use for `GeometryReader` or unconstrained scroll content).
- `NotchConfiguration`; `NotchKitView`/`NotchKitModel` render previews only.

## Integration rules

One long-lived `NotchController` per session; pass no business view models, only a thin adapter producing `NotchScene`; inject host environments before erasing views; use `notificationToken`, not animation calls; put notch window logic only in the package.
