import type { CommaOperatingSystem } from "@comma/native-bridge";
import { app, BrowserWindow, Notification } from "electron";

import { realMainClock, type MainClock } from "./clock";
import type {
  MessageNotificationShowInput,
  MessageNotificationsPlatform,
} from "./modules/message-notifications";

// Native banners can outlive their JavaScript call site. Electron requires the
// wrapper to remain reachable for its events to keep firing, while this bound
// prevents unacknowledged banners from retaining memory indefinitely.
export const MAX_RETAINED_MESSAGE_NOTIFICATIONS = 64;

// Clicking a macOS banner activates Comma (firing `browser-window-focus` and
// `dismissAll`) before UNUserNotificationCenter delivers the click callback
// over XPC. Closing the Electron wrapper synchronously clears its native
// request and delegate so the click is dropped; deferring close lets the click
// arrive while still clearing unclicked banners from Notification Center.
export const DISMISS_ON_FOCUS_DELAY_MS = 1_000;

// Packaged into the bundle's Resources (forge.config.ts), where macOS looks the
// banner sound up by name. The OS plays it, so the "Play sound for
// notification" switch in System Settings applies.
export const MESSAGE_NOTIFICATION_SOUND = "notification.wav";
export const REQUEST_NOTIFICATION_SOUND = "request.wav";

export function createElectronMessageNotificationsPlatform({
  activateApp,
  authorize,
  clock = realMainClock,
  dismissDelayMs = DISMISS_ON_FOCUS_DELAY_MS,
  isAuthorized,
  log,
  openMainWindow,
  os = "macos",
  setBadgeCount,
}: {
  activateApp: () => void;
  /** Resolves once the OS has decided whether it will take Comma's banners. */
  authorize: () => Promise<boolean>;
  clock?: MainClock | undefined;
  /** Grace window before closing delivered banners on `dismissAll`, so a click that focused the app lands first. */
  dismissDelayMs?: number | undefined;
  /**
   * Checks whether the OS already granted notifications without prompting.
   * Restoring previous-launch banners runs only when this returns true, because
   * Electron's macOS presenter prompts on first initialization.
   */
  isAuthorized?: (() => Promise<boolean>) | undefined;
  log: { warn: (message: string) => void };
  openMainWindow: (
    route?: string,
    options?: { navigateExisting?: boolean | undefined }
  ) => Promise<void>;
  /** Running desktop OS; `id`/`groupId` tagging and `Notification.getHistory()` are macOS-only. */
  os?: CommaOperatingSystem | undefined;
  /** Shows the count on the app icon under the OS badge switch; zero clears it. */
  setBadgeCount: (count: number) => void;
}): MessageNotificationsPlatform {
  const liveNotifications = new Set<Notification>();
  const pendingDismiss = new Set<Notification>();
  const restoredNotifications = new Set<Notification>();
  let cancelPendingDismiss: (() => void) | undefined;
  const closeNotification = (notification: Notification) => {
    const isRestored = restoredNotifications.delete(notification);
    notification.close();
    // Electron's CocoaNotification::Dismiss() intentionally skips removing
    // restored banners from Notification Center; remove them explicitly once
    // the grace window elapses.
    if (isRestored && notification.id && typeof Notification.remove === "function") {
      Notification.remove(notification.id);
    }
  };
  const closePendingDismiss = () => {
    cancelPendingDismiss = undefined;
    // Only banners live at the time of `dismissAll` are closed; ones clicked
    // or closed since then were already removed from both sets.
    for (const notification of pendingDismiss) {
      pendingDismiss.delete(notification);
      if (liveNotifications.has(notification)) closeNotification(notification);
    }
  };
  const scheduleDismiss = (notifications: Iterable<Notification>) => {
    let added = false;
    for (const notification of notifications) {
      pendingDismiss.add(notification);
      added = true;
    }
    if (!added) return;
    cancelPendingDismiss?.();
    cancelPendingDismiss = clock.setTimer(dismissDelayMs, closePendingDismiss);
  };
  const openForClick = (
    route: string | undefined,
    onOpened: (() => void) | undefined,
    options?: { navigateExisting?: boolean | undefined }
  ) => {
    void openMainWindow(route, options).then(
      () => {
        onOpened?.();
      },
      (error: unknown) => {
        log.warn(
          `Notification click could not open the main window: ${
            error instanceof Error ? error.message : String(error)
          }`
        );
      }
    );
  };
  // The OS answers a decided request from its record without prompting, so
  // only the in-flight request and a grant are worth keeping. A refusal is
  // asked again on the next banner, which is how a switch flipped later in
  // System Settings takes effect without a restart.
  let authorization: Promise<boolean> | undefined;
  const ensureAuthorized = () => {
    authorization ??= authorize().then((granted) => {
      if (!granted) authorization = undefined;
      return granted;
    });
    return authorization;
  };

  // A dismissal covers every banner in flight when it happened, including one
  // still waiting for authorization: it is a generation, not a sweep of what
  // has been delivered so far.
  let dismissals = 0;

  return {
    dismissAll: () => {
      dismissals += 1;
      scheduleDismiss(liveNotifications);
    },
    isAppFocused: () => BrowserWindow.getFocusedWindow() !== null,
    isSupported: () => Notification.isSupported(),
    onAppFocused: (listener) => {
      app.on("browser-window-focus", listener);
      return () => {
        app.off("browser-window-focus", listener);
      };
    },
    restoreDelivered: async (onClick) => {
      if (
        os !== "macos" ||
        !Notification.isSupported() ||
        typeof Notification.getHistory !== "function"
      ) {
        return;
      }
      if (isAuthorized && !(await isAuthorized())) return;

      let history: Notification[];
      try {
        history = await Notification.getHistory();
      } catch (error) {
        log.warn(
          `Notification history could not be restored: ${
            error instanceof Error ? error.message : String(error)
          }`
        );
        return;
      }
      if (history.length === 0) return;

      const liveIds = new Set<string>();
      for (const live of liveNotifications) {
        if (live.id) liveIds.add(live.id);
      }

      const newlyRestored: Notification[] = [];
      for (const notification of history) {
        if (notification.id && liveIds.has(notification.id)) continue;
        const meta = {
          groupId: notification.groupId ?? "",
          id: notification.id ?? "",
        };
        const action = onClick(meta);
        const release = () => {
          liveNotifications.delete(notification);
          pendingDismiss.delete(notification);
          restoredNotifications.delete(notification);
        };
        notification.once("close", release);
        notification.on("click", () => {
          release();
          activateApp();
          openForClick(action.route, action.onOpened, {
            navigateExisting: action.navigateExisting,
          });
        });
        if (action.onReply) {
          const onReply = action.onReply;
          notification.on("reply", (_event, reply) => {
            closeNotification(notification);
            onReply(reply);
          });
        }
        liveNotifications.add(notification);
        restoredNotifications.add(notification);
        newlyRestored.push(notification);
        while (liveNotifications.size > MAX_RETAINED_MESSAGE_NOTIFICATIONS) {
          const oldest = liveNotifications.values().next().value;
          if (!oldest) break;
          liveNotifications.delete(oldest);
          pendingDismiss.delete(oldest);
          closeNotification(oldest);
        }
      }

      if (
        newlyRestored.length > 0 &&
        (dismissals > 0 || BrowserWindow.getFocusedWindow() !== null)
      ) {
        scheduleDismiss(newlyRestored.filter((n) => liveNotifications.has(n)));
      }
    },
    setBadgeCount,
    show: async (input: MessageNotificationShowInput) => {
      const dismissalsBefore = dismissals;
      if (!(await ensureAuthorized())) return false;
      // The user came back while the OS was still deciding: this banner is
      // as stale as the ones the dismissal closed.
      if (dismissals !== dismissalsBefore) return false;

      // Only macOS restores delivered notifications by `id`/`groupId`; Windows
      // enforces a 64 UTF-16 char limit on both and throws in the constructor.
      const tagForMac = os === "macos";
      let notification: Notification;
      try {
        notification = new Notification({
          body: input.body,
          ...(tagForMac && input.groupId ? { groupId: input.groupId } : {}),
          ...(tagForMac && input.id ? { id: input.id } : {}),
          ...(input.onReply
            ? {
                hasReply: true,
                replyPlaceholder: input.replyPlaceholder ?? "",
              }
            : {}),
          silent: !input.playSound,
          sound: input.sound ?? MESSAGE_NOTIFICATION_SOUND,
          title: input.title,
        });
      } catch (error) {
        log.warn(
          `Notification could not be created: ${
            error instanceof Error ? error.message : String(error)
          }`
        );
        return false;
      }
      const release = () => {
        liveNotifications.delete(notification);
        pendingDismiss.delete(notification);
      };
      return new Promise<boolean>((resolve) => {
        // Electron settles every banner with exactly one of these once the
        // OS answers; a close before any show is a dismissal below.
        notification.once("show", () => resolve(true));
        notification.once("close", () => {
          release();
          resolve(false);
        });
        notification.once("failed", (_event, error) => {
          log.warn(`Notification refused by the OS: ${error}`);
          release();
          resolve(false);
        });
        notification.on("click", () => {
          release();
          activateApp();
          // Boot a recreated window directly on the target route; an existing
          // window receives the IPC event in place without reloading.
          openForClick(input.route, input.onClick);
        });
        if (input.onReply) {
          const onReply = input.onReply;
          notification.on("reply", (_event, reply) => {
            // Answered from the banner: the OS would keep it listed otherwise.
            notification.close();
            onReply(reply);
          });
        }
        liveNotifications.add(notification);
        try {
          notification.show();
        } catch (error) {
          log.warn(
            `Notification could not be shown: ${
              error instanceof Error ? error.message : String(error)
            }`
          );
          release();
          resolve(false);
          return;
        }
        if (liveNotifications.size > MAX_RETAINED_MESSAGE_NOTIFICATIONS) {
          const oldest = liveNotifications.values().next().value;
          if (oldest) {
            liveNotifications.delete(oldest);
            pendingDismiss.delete(oldest);
            closeNotification(oldest);
          }
        }
      });
    },
  };
}
