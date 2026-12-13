import {
  DiscordBrandIcon,
  FileTextIcon,
  GlobeIcon,
  InboxIcon,
  MacbookAirIcon,
  PhoneDynamicIslandIcon,
  Smartwatch2Icon,
  WindowAppIcon,
} from "@comma/ui/components/icons";
import {
  brandMarks,
  isBrandKey,
  type BrandKey,
} from "@comma/ui/components/icons/brandMarks";
import { resolvePointToAskAppKey } from "@comma/ui/components/PointToAskSurface";
import type { ChatMessage } from "@comma/core/chat";
import { getNativeBridge } from "@comma/native-bridge";
import {
  IMessageProviderMark,
  normalizeProviderBrandName,
  resolveProviderBrandLogo,
  type ProviderBrandLogoProps,
} from "@comma/ui/components/provider-brand-logos";
import {
  Suspense,
  use,
  useEffect,
  useState,
  type ComponentType,
  type CSSProperties,
} from "react";
import signalActivityLogo from "./assets/signal-activity.svg";
import telegramActivityLogo from "./assets/telegram-activity.svg";
import wechatActivityLogo from "./assets/wechat-activity.svg";
import "./messagePlatformBadge.css";

// Same round marks the activity line uses, so both sides of the thread match.
function activityLogo(src: string): ComponentType<ProviderBrandLogoProps> {
  return function ActivityLogo({ className }: ProviderBrandLogoProps) {
    return <img src={src} alt="" aria-hidden className={className} />;
  };
}

const platforms: Record<
  string,
  {
    name: string;
    color: string;
    foreground?: string;
    Logo?: ComponentType<ProviderBrandLogoProps>;
  }
> = {
  wechat: {
    name: "WeChat",
    color: "#9df29f",
    foreground: "#082d07",
    Logo: activityLogo(wechatActivityLogo),
  },
  telegram: {
    name: "Telegram",
    color: "#b8eaf7",
    foreground: "#082b3a",
    Logo: activityLogo(telegramActivityLogo),
  },
  signal: { name: "Signal", color: "#3b6de3", Logo: activityLogo(signalActivityLogo) },
  slack: { name: "Slack", color: "#611f69" },
  feishu: { name: "Feishu", color: "#2c61e8" },
  lark: { name: "Lark", color: "#2c61e8" },
  // Messages green differs by theme, so the value lives in the stylesheet.
  imessage: {
    name: "iMessage",
    color: "var(--comma-chat-imessage-bubble)",
    Logo: IMessageProviderMark,
  },
  discord: { name: "Discord", color: "#5865f2" },
};

const screenAppFallbackIcons: Record<string, typeof GlobeIcon> = {
  notes: FileTextIcon,
  mail: InboxIcon,
};
const monochromeProviderBrands = new Set(["blender", "github", "notion", "x"]);
const BUNDLE_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const ICON_CLASS = "comma-chat-platform-badge-icon";
type AppIconFn = (input: { bundleId: string }) => Promise<string | null>;
const nativeIconCaches = new WeakMap<AppIconFn, Map<string, string | null>>();

const own = <T,>(record: Record<string, T>, key: string | undefined) =>
  key && Object.hasOwn(record, key) ? record[key] : undefined;

function useNativeScreenAppIcon(bundleId: string | undefined): string | null {
  const fn = getNativeBridge().pointToAsk?.appIcon;
  const id = bundleId && BUNDLE_ID_RE.test(bundleId) ? bundleId : undefined;
  let cache = fn ? nativeIconCaches.get(fn) : undefined;
  if (fn && !cache) nativeIconCaches.set(fn, (cache = new Map()));
  const [loaded, setLoaded] = useState<{ id: string; url: string | null } | null>(null);
  useEffect(() => {
    if (!fn || !id || !cache || cache.has(id)) return;
    let active = true;
    void fn({ bundleId: id })
      .then((r) => (r?.startsWith("data:image/png;base64,") ? r : null))
      .catch(() => null)
      .then((url) => {
        if (!cache.has(id) && cache.size >= 128) {
          cache.delete(cache.keys().next().value!);
        }
        cache.set(id, url);
        if (active) setLoaded({ id, url });
      });
    return () => {
      active = false;
    };
  }, [cache, fn, id]);
  if (!id) return null;
  if (cache?.has(id)) return cache.get(id) ?? null;
  return loaded && loaded.id === id ? loaded.url : null;
}

function ScreenAppBrandIcon({ name }: { name: BrandKey }) {
  const Mark = brandMarks[name];
  use(Mark.preload());
  return <Mark aria-hidden className={ICON_CLASS} />;
}

// Comma's own apps. They name where the user typed, not an external chat
// platform, so they mark the message but keep the default bubble.
const clientSources: Record<
  Exclude<NonNullable<ChatMessage["clientSource"]>, "raycast">,
  { name: string; Logo: typeof GlobeIcon }
> = {
  iphone: { name: "iPhone", Logo: PhoneDynamicIslandIcon },
  watch: { name: "Apple Watch", Logo: Smartwatch2Icon },
  android: { name: "Android", Logo: PhoneDynamicIslandIcon },
  mac: { name: "Mac", Logo: MacbookAirIcon },
  windows: { name: "Windows", Logo: MacbookAirIcon },
  linux: { name: "Linux", Logo: MacbookAirIcon },
  web: { name: "Web", Logo: GlobeIcon },
};

/** The Comma app this window is, named as a message's `clientSource` names it. */
function thisClientSource(): ChatMessage["clientSource"] {
  const bridge = getNativeBridge();
  if (bridge.platform !== "electron") return "web";
  return bridge.os === "macos"
    ? "mac"
    : bridge.os === "windows"
      ? "windows"
      : bridge.os === "linux"
        ? "linux"
        : undefined;
}

/** The app a person's message was sent from, when it is not this one. */
export function otherClientSource(
  source: ChatMessage["clientSource"]
): ChatMessage["clientSource"] {
  return source && source !== "raycast" && source !== thisClientSource()
    ? source
    : undefined;
}

/** What a person's message takes its bubble colour from: its chat platform. */
export function messageBubblePlatform(
  message: Pick<ChatMessage, "platformSource" | "screenApp">
): string | undefined {
  if (message.platformSource || !message.screenApp) return message.platformSource;
  const key = resolvePointToAskAppKey(
    message.screenApp.bundleId,
    message.screenApp.name
  );
  return Object.hasOwn(platforms, key) ? key : undefined;
}

export function getMessagePlatformBubbleStyle(
  platform: string | undefined
): CSSProperties | undefined {
  const presentation = own(platforms, platform);
  if (!presentation) return undefined;
  return {
    "--comma-chat-user-bubble-background": presentation.color,
    ...(presentation.foreground
      ? { "--comma-chat-user-bubble-foreground": presentation.foreground }
      : {}),
  } as CSSProperties;
}

export function MessagePlatformBadge({
  platform,
  screenApp,
}: {
  platform?: string | undefined;
  screenApp?: ChatMessage["screenApp"] | undefined;
}) {
  const screenKey =
    !platform && screenApp
      ? resolvePointToAskAppKey(screenApp.bundleId, screenApp.name)
      : undefined;
  const resolvedPlatform =
    platform ??
    (screenKey && Object.hasOwn(platforms, screenKey) ? screenKey : undefined);
  const nativeIcon = useNativeScreenAppIcon(
    resolvedPlatform ? undefined : screenApp?.bundleId
  );
  if (!resolvedPlatform && (!screenApp || !screenKey)) return null;

  const presentation = own(platforms, resolvedPlatform);
  const client = own(clientSources, resolvedPlatform);
  const providerLogo = resolveProviderBrandLogo(resolvedPlatform ?? screenKey);
  const isMono =
    !resolvedPlatform &&
    Boolean(providerLogo) &&
    monochromeProviderBrands.has(normalizeProviderBrandName(screenKey) ?? "");
  const name = resolvedPlatform
    ? (presentation?.name ?? client?.name ?? resolvedPlatform)
    : screenApp!.name;
  const ColorLogo = resolvedPlatform
    ? (presentation?.Logo ??
      client?.Logo ??
      providerLogo ??
      (resolvedPlatform === "discord" ? DiscordBrandIcon : GlobeIcon))
    : isMono
      ? undefined
      : providerLogo;
  const Fallback =
    (isMono && providerLogo) ||
    (!resolvedPlatform && own(screenAppFallbackIcons, screenKey)) ||
    WindowAppIcon;

  return (
    <span
      className="comma-chat-platform-badge"
      data-platform={resolvedPlatform}
      data-screen-app={resolvedPlatform ? undefined : screenApp?.bundleId}
      data-client-source={
        (resolvedPlatform ? Boolean(client) : !nativeIcon && !ColorLogo)
          ? ""
          : undefined
      }
      title={name}
      style={
        {
          "--comma-chat-platform-color":
            presentation?.color ?? "var(--color-text-tertiary)",
        } as CSSProperties
      }
    >
      <span className="app-sr-only">{name}</span>
      {!resolvedPlatform && nativeIcon ? (
        <img src={nativeIcon} alt="" aria-hidden className={ICON_CLASS} />
      ) : ColorLogo ? (
        <ColorLogo aria-hidden className={ICON_CLASS} />
      ) : !isMono && screenKey && isBrandKey(screenKey) ? (
        <Suspense fallback={<Fallback aria-hidden className={ICON_CLASS} />}>
          <ScreenAppBrandIcon name={screenKey} />
        </Suspense>
      ) : (
        <Fallback aria-hidden className={ICON_CLASS} />
      )}
    </span>
  );
}
