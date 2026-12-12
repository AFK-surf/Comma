import { useCommaMessages } from "@comma/i18n/react";
import { Suspense, use, useLayoutEffect, useRef, useState } from "react";
import { Button as AriaButton } from "react-aria-components";
import {
  aiInputShell,
  aiInputSmallCompactShell,
  aiInputTextarea,
  aiInputSendButton,
  aiInputControlSmallSize,
} from "./ai-input/styles";
import { ScrollArea } from "./scroll-area";
import { Button } from "./Button";
import { ArrowUpIcon, LockIcon, WindowAppIcon, XIcon } from "./icons";
import { brandMarks, isBrandKey, type BrandKey } from "./icons/brandMarks";
import { IMessageProviderLogo, resolveProviderBrandLogo } from "./provider-brand-logos";
import { LoadingIndicator } from "./LoadingIndicator";
import { cx } from "./utils";

type Target = {
  appName: string;
  summary: string;
  bundleId?: string | undefined;
  appIcon?: string | undefined;
};

const brands = new Map([
  ["com.tinyspeck.slackmacgap", "slack"],
  ["com.github.GitHubClient", "github"],
  ["com.linear", "linear"],
  ["notion.id", "notion"],
  ["com.electron.lark", "lark"],
  ["com.bytedance.macos.feishu", "feishu"],
  ["ru.keepcoder.Telegram", "telegram"],
  ["com.tencent.xinWeChat", "wechat"],
  ["org.whispersystems.signal-desktop", "signal"],
  ["com.apple.MobileSMS", "imessage"],
  ["com.apple.iChat", "imessage"],
  ["com.microsoft.Outlook", "outlook"],
  ["com.google.Chrome", "chrome"],
  ["com.apple.Safari", "safari"],
  ["org.mozilla.firefox", "firefox"],
  ["com.figma.Desktop", "figma"],
  ["com.hnc.Discord", "discord"],
]);

function BrandIcon({ name }: { name: BrandKey }) {
  const Mark = brandMarks[name];
  use(Mark.preload());
  return <Mark className="size-full" />;
}

function AppLogo({ appName, bundleId, appIcon, large }: Target & { large?: boolean }) {
  const key = brands.get(bundleId ?? "") ?? appName.trim().toLowerCase();
  const Logo =
    key === "imessage" ? IMessageProviderLogo : resolveProviderBrandLogo(key);
  const fallback = appIcon ? (
    <img src={appIcon} alt="" className="size-full" />
  ) : (
    <WindowAppIcon className="size-full" />
  );
  return (
    <span
      aria-hidden
      className={cx(
        "inline-flex shrink-0 items-center justify-center text-primary",
        large ? "size-5" : "size-4"
      )}
    >
      {Logo ? (
        <Logo className="size-full" />
      ) : isBrandKey(key) ? (
        <Suspense fallback={fallback}>
          <BrandIcon name={key} />
        </Suspense>
      ) : (
        fallback
      )}
    </span>
  );
}

function Badge(p: Target & { warning?: boolean }) {
  const { appName, summary, warning } = p;
  return (
    <span className="flex min-w-0 items-center gap-2 text-sm">
      <AppLogo {...p} />
      <span className="max-w-32 shrink-0 truncate text-secondary">{appName}</span>
      {warning && <LockIcon className="size-3.5 shrink-0 text-tertiary" />}
      <span
        className={cx(
          "truncate",
          warning ? "text-secondary" : "font-medium text-primary"
        )}
      >
        {summary}
      </span>
    </span>
  );
}

export function PointToAskOverlay(
  p: Target & {
    originX: number;
    originY: number;
    bounds?: { x: number; y: number; w: number; h: number } | undefined;
    protectedTarget: boolean;
    anchor?: { x: number; y: number } | undefined;
    onHover: (x: number, y: number) => void;
    onSelect: (x: number, y: number) => void;
    onCancel: () => void;
  }
) {
  const m = useCommaMessages();
  const b = p.bounds;
  const x = b ? b.x - p.originX : 0,
    y = b ? b.y - p.originY : 0;
  return (
    <button
      type="button"
      disabled={!!p.anchor}
      aria-hidden={!!p.anchor}
      aria-label={m.electron_tray_point_to_ask()}
      className={cx(
        "fixed inset-0 select-none border-0 bg-transparent p-0 text-left",
        p.anchor ? "pointer-events-none" : "cursor-crosshair"
      )}
      onClick={(e) => {
        if (e.button === 0 && e.detail && !p.protectedTarget)
          p.onSelect(e.screenX, e.screenY);
      }}
      onContextMenu={(e) => {
        e.preventDefault();
        p.onCancel();
      }}
      onMouseMove={(e) => p.onHover(e.screenX, e.screenY)}
    >
      {b && (
        <span
          className={`pointer-events-none fixed rounded-lg border-[1.5px] ${p.protectedTarget ? "border-(--color-fg-warning-secondary)/45 bg-(--color-fg-warning-secondary)/[0.04]" : "border-(--color-bg-brand-solid) bg-(--color-bg-brand-solid)/[0.06]"}`}
          style={{ left: x, top: y, width: b.w, height: b.h }}
        />
      )}
      <span
        className="pointer-events-none fixed flex w-max max-w-80 items-center rounded-full border border-primary bg-primary px-3 py-1.5 text-xs text-primary shadow-md"
        style={
          b
            ? {
                left: 0,
                transform: `translateX(clamp(8px, ${x}px, calc(100vw - 100% - 8px)))`,
                top: `clamp(8px, ${y < 40 ? y + b.h + 6 : y - 38}px, calc(100vh - 40px))`,
              }
            : { left: "50%", transform: "translateX(-50%)", top: 32 }
        }
      >
        {b ? (
          <Badge
            {...p}
            warning={p.protectedTarget}
            summary={
              p.protectedTarget
                ? m.point_to_ask_protected()
                : p.summary || m.point_to_ask_window()
            }
          />
        ) : (
          m.point_to_ask_hint()
        )}
      </span>
    </button>
  );
}

// Selecting a target moves keyboard input to the newly opened question field.
const focusQuestion = (input: HTMLInputElement | HTMLTextAreaElement | null) =>
  input?.focus();

export function PointToAskPanel(
  p: Target & {
    status: string;
    draftText: string;
    messages: readonly { id: string; role: "user" | "assistant"; text: string }[];
    onInteractive?: (value: boolean) => void;
    onSubmit: (text: string) => void;
    onRetry: () => void;
    onOpenMain: () => void;
    onClose: () => void;
  }
) {
  const m = useCommaMessages();
  const [input, setInput] = useState("");
  const transcript = useRef<HTMLDivElement>(null);
  const disabled = ["sending", "streaming", "mixed_pending"].includes(p.status);
  const canSend = !disabled && !!input.trim();
  const notice =
    p.status === "mixed_done"
      ? m.point_to_ask_mixed()
      : p.status === "missing_source"
        ? m.point_to_ask_missing()
        : "";

  useLayoutEffect(() => {
    const el = transcript.current;
    if (el) el.scrollTop = el.scrollHeight;
  }, [p.messages.length, p.draftText, p.status]);
  const compact = !p.messages.length && !notice && p.status !== "error";
  const field = {
    ref: focusQuestion,
    "aria-label": m.chat_selection_reply_placeholder(),
    placeholder: m.chat_selection_reply_placeholder(),
    disabled,
    value: input,
    onChange: (e: React.ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
      setInput(e.target.value),
  };
  const composer = (
    <form
      className={cx(
        aiInputShell,
        aiInputSmallCompactShell,
        "flex-row items-center gap-2",
        compact &&
          "pointer-events-auto relative max-w-[420px] rounded-4xl bg-main-panel-bg py-2 pr-2 pl-4 shadow-2xl dark:shadow-3xl"
      )}
      onPointerEnter={() => compact && p.onInteractive?.(true)}
      onPointerLeave={() => compact && p.onInteractive?.(false)}
      onSubmit={(e) => {
        e.preventDefault();
        if (canSend) {
          p.onSubmit(input.trim());
          setInput("");
        }
      }}
    >
      {compact && <AppLogo {...p} large />}
      {compact ? (
        <textarea
          {...field}
          rows={1}
          className={cx(
            aiInputTextarea,
            "field-sizing-content max-h-20 min-w-0 flex-1"
          )}
          onKeyDown={(e) => {
            if (e.key === "Enter" && !e.shiftKey && !e.nativeEvent.isComposing) {
              e.preventDefault();
              e.currentTarget.form?.requestSubmit();
            }
          }}
        />
      ) : (
        <input {...field} className={cx(aiInputTextarea, "h-9 min-w-0 flex-1 pl-3")} />
      )}
      <AriaButton
        type="submit"
        aria-label={m.common_send()}
        isDisabled={!canSend}
        className={cx(
          aiInputSendButton,
          aiInputControlSmallSize,
          canSend
            ? "bg-button-primary-bg text-ai-input-panel-icon-fg hover:bg-button-primary-bg-hover"
            : "bg-ai-input-panel-bg-disabled text-ai-input-panel-icon-disabled"
        )}
      >
        <ArrowUpIcon className="size-4" />
      </AriaButton>
    </form>
  );
  if (compact) return composer;
  return (
    <div className="flex w-full max-w-[420px] flex-col overflow-hidden rounded-2xl border border-primary bg-main-panel-bg text-primary shadow-2xl dark:shadow-3xl">
      <div className="flex h-11 shrink-0 items-center justify-between gap-2 border-b border-secondary px-4">
        <Badge {...p} summary={p.summary || m.point_to_ask_window()} />
        <Button
          iconOnly
          className="size-7"
          size="xs"
          hierarchy="tertiary-gray"
          aria-label={m.common_close()}
          iconLeading={<XIcon />}
          onPress={p.onClose}
        />
      </div>
      <div className="flex flex-col gap-3 px-4 py-3">
        {p.messages.length > 0 && (
          <ScrollArea
            ref={transcript}
            edgeEffect="mask"
            scrollbarRevealSource="interaction"
            viewportClassName="max-h-56"
            contentClassName="flex flex-col gap-3 whitespace-pre-wrap text-sm leading-5 text-primary [overflow-wrap:anywhere]"
          >
            {p.messages.map((v) => (
              <div
                key={v.id}
                className={
                  v.role === "user"
                    ? "max-w-full shrink-0 self-end rounded-2xl bg-secondary px-3.5 py-2 dark:bg-markdown-bg-message"
                    : "shrink-0"
                }
              >
                {v.text}
              </div>
            ))}
            {p.draftText && <div className="shrink-0">{p.draftText}</div>}
          </ScrollArea>
        )}
        {disabled && (
          <div className="flex shrink-0 items-center gap-2 text-xs text-tertiary">
            <LoadingIndicator label={m.chat_activity_thinking()} />
            {p.status === "mixed_pending"
              ? m.point_to_ask_pending()
              : m.chat_activity_thinking()}
          </div>
        )}
        {notice || p.status === "error" ? (
          <div className="flex items-start justify-between gap-3 rounded-xl bg-secondary px-3.5 py-2.5 text-sm leading-5 text-secondary dark:bg-tertiary">
            <span>{notice || m.chat_selection_reply_failed()}</span>
            <Button
              className="shrink-0"
              size="xs"
              hierarchy="link-color"
              onPress={notice ? p.onOpenMain : p.onRetry}
            >
              {notice ? m.point_to_ask_open() : m.common_retry()}
            </Button>
          </div>
        ) : (
          composer
        )}
      </div>
    </div>
  );
}
