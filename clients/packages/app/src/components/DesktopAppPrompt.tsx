import { useCommaMessages } from "@comma/i18n/react";
import { Dialog } from "@comma/ui/components/dialog";
import { getNativeBridge } from "@comma/native-bridge";
import { useSyncExternalStore } from "react";
import { openNativePlatformExternalUrl } from "../nativePlatformActions";

/**
 * The website's download page. It offers the reader's system first; on a Mac,
 * `start=mac` also makes it begin the macOS download as it opens
 * (website/src/main.ts).
 */
export function commaDesktopDownloadUrl(
  userAgent = globalThis.navigator?.userAgent ?? ""
) {
  return /Macintosh/.test(userAgent)
    ? "https://comma.surf/download?start=mac"
    : "https://comma.surf/download";
}

export type DesktopAppFeature =
  | "browser"
  | "compute-node"
  | "dock"
  | "keep-awake"
  | "launch-at-login"
  | "meeting"
  | "menu-bar"
  | "notifications"
  | "permissions"
  | "voice";

/** A browser has none of the desktop app's native capabilities. */
export function needsDesktopApp() {
  return getNativeBridge().platform !== "electron";
}

// The feature outlives the open flag so the closing dialog keeps its text.
let prompt: { feature: DesktopAppFeature; open: boolean } | undefined;
const listeners = new Set<() => void>();

function publish(next: typeof prompt) {
  prompt = next;
  for (const listener of listeners) listener();
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) prompt = undefined;
  };
}

const read = () => prompt;

/**
 * Tells a web user that a feature they tried needs the Comma desktop app.
 * One dialog per window; a second request replaces the first. The desktop
 * app never shows it, whichever caller asks.
 */
export function requestDesktopApp(feature: DesktopAppFeature) {
  if (!needsDesktopApp()) return;
  publish({ feature, open: true });
}

type Messages = ReturnType<typeof useCommaMessages>;

const featureLabels: Record<DesktopAppFeature, (m: Messages) => string> = {
  browser: (m) => m.desktop_app_feature_browser(),
  "compute-node": (m) => m.desktop_app_feature_compute_node(),
  dock: (m) => m.desktop_app_feature_dock(),
  "keep-awake": (m) => m.desktop_app_feature_keep_awake(),
  "launch-at-login": (m) => m.desktop_app_feature_launch_at_login(),
  meeting: (m) => m.desktop_app_feature_meeting(),
  "menu-bar": (m) => m.desktop_app_feature_menu_bar(),
  notifications: (m) => m.desktop_app_feature_notifications(),
  permissions: (m) => m.desktop_app_feature_permissions(),
  voice: (m) => m.desktop_app_feature_voice(),
};

/** Features only the macOS app has; the prompt names the Mac app for them. */
const macOnlyFeatures: ReadonlySet<DesktopAppFeature> = new Set([
  "compute-node",
  "dock",
  "keep-awake",
  "permissions",
]);

export function DesktopAppPromptHost() {
  const m = useCommaMessages();
  const current = useSyncExternalStore(subscribe, read, read);
  if (!current) return null;
  const close = () => publish({ ...current, open: false });

  return (
    <Dialog
      isOpen={current.open}
      onOpenChange={(open) => {
        if (!open) close();
      }}
      title={m.desktop_app_required_title()}
      description={(macOnlyFeatures.has(current.feature)
        ? m.desktop_app_required_description_mac
        : m.desktop_app_required_description)({
        feature: featureLabels[current.feature](m),
      })}
      actions={[
        { label: m.desktop_app_required_cancel(), hierarchy: "secondary-gray" },
        {
          label: m.desktop_app_required_download(),
          hierarchy: "primary",
          onPress: () => {
            close();
            void openNativePlatformExternalUrl(commaDesktopDownloadUrl());
          },
        },
      ]}
    />
  );
}
