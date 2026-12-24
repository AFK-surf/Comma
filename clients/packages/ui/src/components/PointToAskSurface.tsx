import { useCommaMessages } from "@comma/i18n/react";
import { Suspense, use, useEffect, useLayoutEffect, useRef, useState } from "react";
import { uiClock, type CancelUiTimer } from "../clock";
import { AiActivity } from "./ai-activity";
import {
  AiInput,
  type AiInputCaretHandle,
  type AiInputClipboard,
  type AiInputVoicePhase,
} from "./ai-input";
import { CommaLogoAnimation } from "./comma-mascot";
import { MarkdownStream } from "./markdown-stream";
import { ScrollArea } from "./scroll-area";
import { Button, CloseButton } from "./Button";
import { Tooltip } from "./tooltip";
import {
  ArrowUpRightIcon,
  ArrowsRepeatIcon,
  BubbleAlertIcon,
  CheckIcon,
  CopyIcon,
  LockIcon,
  WindowAppIcon,
} from "./icons";
import { brandMarks, isBrandKey, type BrandKey } from "./icons/brandMarks";
import {
  IMessageProviderLogo,
  normalizeProviderBrandName,
  resolveProviderBrandLogo,
} from "./provider-brand-logos";
import {
  snapshotComposer,
  startAnswerMorph,
  startCloseMorph,
  startExpandMorph,
  startGrow,
  startPickMorph,
  type CancelMotion,
  type ComposerSnapshot,
} from "./pointToAskMotion";
import { isReducedMotionEnabled } from "../tokens";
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
  ["com.apple.Notes", "notes"],
  ["com.apple.mail", "mail"],
  ["com.microsoft.VSCode", "vscode"],
]);

const monochromeProviders = new Set(["blender", "github", "notion", "x"]);

export function resolvePointToAskAppKey(
  bundleId: string | undefined,
  appName: string
): string {
  const mapped = brands.get(bundleId ?? "");
  if (mapped) return mapped;
  if (bundleId?.startsWith("com.larksuite.")) return "lark";
  return appName.trim().toLowerCase();
}

function BrandIcon({ name }: { name: BrandKey }) {
  const Mark = brandMarks[name];
  use(Mark.preload());
  return <Mark className="size-full" />;
}

function AppLogo({ appName, bundleId, appIcon, large }: Target & { large?: boolean }) {
  const key = resolvePointToAskAppKey(bundleId, appName);
  const ColorLogo =
    key === "imessage"
      ? IMessageProviderLogo
      : monochromeProviders.has(normalizeProviderBrandName(key) ?? "")
        ? undefined
        : resolveProviderBrandLogo(key);
  const fallback = <WindowAppIcon className="size-full" />;
  return (
    <span
      data-point-to-ask-logo
      aria-hidden
      className={cx(
        "inline-flex shrink-0 items-center justify-center text-primary",
        large ? "size-5" : "size-4"
      )}
    >
      {ColorLogo ? (
        <ColorLogo className="size-full" />
      ) : appIcon ? (
        <img src={appIcon} alt="" className="size-full object-contain" />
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

const FLOATING_SHADOW =
  "shadow-[0_12px_32px_-4px_rgba(16,24,40,0.16),0_4px_12px_-2px_rgba(16,24,40,0.10),0_1px_3px_0_rgba(16,24,40,0.08)] dark:shadow-[0_18px_40px_-4px_rgba(0,0,0,0.56),0_6px_16px_-2px_rgba(0,0,0,0.40),0_1px_3px_0_rgba(0,0,0,0.32)]";

type RegionNotice = "no_screen_recording" | "occluded" | "protected" | "capture_failed";

function Badge(p: Target & { warning?: boolean; icon?: "lock" | "alert" }) {
  const { appName, summary, warning, icon } = p;
  const detail = summary.trim();
  const showSummary = warning || (detail.length > 0 && detail !== appName.trim());
  return (
    <span data-point-to-ask-badge className="flex min-w-0 items-center gap-2 text-sm">
      {(!warning || appName) && <AppLogo {...p} />}
      {appName && (
        <span
          data-point-to-ask-text
          className="max-w-32 shrink-0 truncate text-secondary"
        >
          {appName}
        </span>
      )}
      {warning &&
        (icon === "alert" ? (
          <BubbleAlertIcon className="size-3.5 shrink-0 text-(--color-fg-warning-secondary)" />
        ) : (
          <LockIcon className="size-3.5 shrink-0 text-tertiary" />
        ))}
      {showSummary && (
        <span
          data-point-to-ask-text
          className={cx(
            "truncate",
            warning ? "text-secondary" : "font-medium text-primary"
          )}
        >
          {summary}
        </span>
      )}
    </span>
  );
}

const DRAG_CORNERS = [
  "-top-1 -left-1",
  "-top-1 -right-1",
  "-bottom-1 -left-1",
  "-bottom-1 -right-1",
];
type DragRect = { x: number; y: number; w: number; h: number };
const toRect = (sx: number, sy: number, ex: number, ey: number): DragRect => ({
  x: Math.min(sx, ex),
  y: Math.min(sy, ey),
  w: Math.abs(ex - sx),
  h: Math.abs(ey - sy),
});

export function PointToAskOverlay(
  p: Target & {
    originX: number;
    originY: number;
    bounds?: DragRect | undefined;
    protectedTarget: boolean;
    regionNotice?: RegionNotice | undefined;
    anchor?: { x: number; y: number } | undefined;
    /** The label: the panel opens from it and closes to it, and stands in for it meanwhile. */
    labelRef?: React.RefObject<HTMLSpanElement | null> | undefined;
    leaving?: boolean | undefined;
    /** A question was sent: the target needs no more marking. */
    asked?: boolean | undefined;
    onHover: (x: number, y: number) => void;
    onSelect: (x: number, y: number) => void;
    onSelectRegion?: (region: DragRect) => void | Promise<void>;
    onCancel: () => void;
  }
) {
  const m = useCommaMessages();
  const [dragBox, setDragBox] = useState<DragRect | undefined>();
  const stopDrag = useRef<(() => void) | undefined>(undefined);
  const dragGen = useRef(0);
  const committing = useRef(false);
  const propsRef = useRef(p);
  useLayoutEffect(() => {
    propsRef.current = p;
  });
  const resetDrag = () => {
    ++dragGen.current;
    committing.current = false;
    setDragBox(undefined);
  };
  useEffect(
    () => () => {
      ++dragGen.current;
      committing.current = false;
      stopDrag.current?.();
    },
    []
  );
  const startDrag = (sx: number, sy: number) => {
    ++dragGen.current;
    committing.current = false;
    stopDrag.current?.();
    let active = false;
    const unbind = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
      window.removeEventListener("blur", stop);
      stopDrag.current = undefined;
    };
    const stop = () => {
      unbind();
      resetDrag();
    };
    const onMove = (e: MouseEvent) => {
      active ||= Math.hypot(e.screenX - sx, e.screenY - sy) >= 6;
      if (active) setDragBox(toRect(sx, sy, e.screenX, e.screenY));
    };
    const onUp = (e: MouseEvent) => {
      if (e.button !== 0) return;
      unbind();
      const cur = propsRef.current;
      if (cur.anchor) return setDragBox(undefined);
      if (!active && Math.hypot(e.screenX - sx, e.screenY - sy) < 6) {
        setDragBox(undefined);
        if (!cur.protectedTarget) cur.onSelect(e.screenX, e.screenY);
        return;
      }
      const r = toRect(sx, sy, e.screenX, e.screenY);
      if (r.w >= 12 && r.h >= 12) {
        const pending = cur.onSelectRegion?.(r);
        if (pending && typeof pending.then === "function") {
          setDragBox(r);
          committing.current = true;
          const gen = ++dragGen.current;
          void Promise.resolve(pending)
            .catch(() => {})
            .finally(() => {
              if (dragGen.current === gen) resetDrag();
            });
        } else {
          setDragBox(undefined);
        }
      } else {
        setDragBox(undefined);
        cur.onHover(e.screenX, e.screenY);
      }
    };
    stopDrag.current = stop;
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
    window.addEventListener("blur", stop);
  };
  const showDrag = !p.anchor && Boolean(dragBox);
  const regionNoticeText =
    p.regionNotice === "no_screen_recording"
      ? m.point_to_ask_region_no_screen_recording()
      : p.regionNotice === "occluded"
        ? m.point_to_ask_region_occluded()
        : p.regionNotice === "protected"
          ? m.point_to_ask_protected()
          : p.regionNotice === "capture_failed"
            ? m.point_to_ask_region_capture_failed()
            : undefined;
  const showRegionNotice = !showDrag && !p.anchor && Boolean(regionNoticeText);
  const b = p.anchor ? p.bounds : (dragBox ?? p.bounds);
  const x = b ? b.x - p.originX : 0,
    y = b ? b.y - p.originY : 0;
  const boxClass = showDrag
    ? "rounded-sm border-dashed border-(--color-bg-brand-solid) bg-(--color-bg-brand-solid)/[0.08]"
    : p.protectedTarget
      ? "rounded-lg border-(--color-fg-warning-secondary)/45 bg-(--color-fg-warning-secondary)/[0.04]"
      : "rounded-lg border-(--color-bg-brand-solid) bg-(--color-bg-brand-solid)/[0.06]";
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
      onMouseDown={(e) => {
        const blocked =
          p.anchor || committing.current || (p.protectedTarget && p.bounds);
        if (e.button === 0 && !blocked) startDrag(e.screenX, e.screenY);
      }}
      onContextMenu={(e) => {
        e.preventDefault();
        if (stopDrag.current)
          return (stopDrag.current(), p.onHover(e.screenX, e.screenY));
        if (committing.current) resetDrag();
        if (!p.anchor) p.onCancel();
      }}
      onMouseMove={(e) => {
        if (!stopDrag.current && !committing.current && !p.anchor)
          p.onHover(e.screenX, e.screenY);
      }}
    >
      {b && (
        <span
          className={cx(
            "pointer-events-none fixed border-[1.5px]",
            boxClass,
            (p.leaving || p.asked) &&
              "opacity-0 transition-opacity duration-(--motion-duration-feedback-in) motion-reduce:transition-none",
            p.leaving && !p.asked && "delay-100"
          )}
          style={{ left: x, top: y, width: b.w, height: b.h }}
        >
          {showDrag &&
            DRAG_CORNERS.map((pos) => (
              <span
                key={pos}
                className={`absolute size-1.5 rounded-full bg-(--color-bg-brand-solid) ${pos}`}
              />
            ))}
        </span>
      )}
      <span
        ref={p.labelRef}
        className={cx(
          p.anchor && p.labelRef && "invisible",
          "pointer-events-none fixed flex w-max items-center rounded-full border border-primary bg-primary px-3 py-1.5 text-xs text-primary shadow-md",
          showRegionNotice ? "max-w-[448px]" : "max-w-80"
        )}
        style={
          b && !showRegionNotice
            ? {
                left: 0,
                transform: `translateX(clamp(8px, ${x}px, calc(100vw - 100% - 8px)))`,
                top: `clamp(8px, ${y < 40 ? y + b.h + 6 : y - 38}px, calc(100vh - 40px))`,
              }
            : { left: "50%", transform: "translateX(-50%)", top: 56 }
        }
      >
        {showRegionNotice && regionNoticeText ? (
          <Badge
            {...p}
            appName=""
            warning
            icon={p.regionNotice === "protected" ? "lock" : "alert"}
            summary={regionNoticeText}
          />
        ) : b ? (
          <Badge
            {...p}
            warning={!showDrag && p.protectedTarget}
            summary={
              showDrag && dragBox
                ? `${Math.round(dragBox.w)} × ${Math.round(dragBox.h)}`
                : p.protectedTarget
                  ? m.point_to_ask_protected()
                  : p.summary || m.point_to_ask_window()
            }
          />
        ) : p.protectedTarget ? (
          <Badge {...p} warning summary={m.point_to_ask_protected()} />
        ) : (
          m.point_to_ask_hint()
        )}
      </span>
    </button>
  );
}

const openMarkdownLink = (e: React.MouseEvent, onOpenLink?: (url: string) => void) => {
  const href =
    onOpenLink && !e.defaultPrevented && e.target instanceof Element
      ? e.target.closest<HTMLAnchorElement>("a[href]")?.href
      : undefined;
  const u = href ? URL.parse(href) : null;
  if (u && ["http:", "https:", "mailto:"].includes(u.protocol)) {
    e.preventDefault();
    onOpenLink?.(u.toString());
  }
};

type PointToAskEditableTarget = {
  mode: "replace" | "insert";
};

type PointToAskFillBackError =
  | "locked"
  | "no_accessibility"
  | "protected_target"
  | "app_not_found"
  | "app_not_frontmost"
  | "window_changed"
  | "target_not_editable"
  | "clipboard_sensitive"
  | "clipboard_too_large"
  | "clipboard_changed"
  | "write_failed"
  | "paste_failed";

type PointToAskFillBackState = {
  messageId: string;
  status: "filling" | "filled" | "failed";
  error?: PointToAskFillBackError | undefined;
};

function fillBackErrorMessage(
  m: ReturnType<typeof useCommaMessages>,
  error: PointToAskFillBackError | undefined
): string {
  switch (error) {
    case "window_changed":
    case "app_not_frontmost":
    case "app_not_found":
      return m.point_to_ask_fill_failed_window();
    case "target_not_editable":
    case "protected_target":
      return m.point_to_ask_fill_failed_not_editable();
    case "clipboard_sensitive":
    case "clipboard_too_large":
    case "clipboard_changed":
      return m.point_to_ask_fill_failed_clipboard();
    case "no_accessibility":
      return m.point_to_ask_fill_failed_accessibility();
    default:
      return m.point_to_ask_fill_failed();
  }
}

function AssistantBubbleActions(p: {
  appName: string;
  text: string;
  editableTarget?: PointToAskEditableTarget | undefined;
  fillBackDisabled: boolean;
  fillBackState?: PointToAskFillBackState | undefined;
  clipboard?: AiInputClipboard | undefined;
  onFillBack?: (() => void) | undefined;
}) {
  const m = useCommaMessages();
  const [copied, setCopied] = useState(false);
  const copiedTimerRef = useRef<CancelUiTimer | undefined>(undefined);
  useEffect(
    () => () => {
      copiedTimerRef.current?.();
      copiedTimerRef.current = undefined;
    },
    []
  );

  const showFillBack = Boolean(p.editableTarget && p.onFillBack);
  const mode = p.editableTarget?.mode ?? "insert";
  const isFilling = p.fillBackState?.status === "filling";
  const isFilled = p.fillBackState?.status === "filled";
  const isFailed = p.fillBackState?.status === "failed";
  const targetApp = p.appName.trim();
  const idleLabel =
    mode === "replace"
      ? m.point_to_ask_replace_selection()
      : targetApp
        ? m.point_to_ask_fill_back_app({ appName: targetApp })
        : m.point_to_ask_fill_back();
  const filledLabel =
    mode === "replace" ? m.point_to_ask_replaced() : m.point_to_ask_inserted();

  const handleCopy = async () => {
    try {
      if (p.clipboard?.writeText) {
        await p.clipboard.writeText(p.text);
      } else if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(p.text);
      } else {
        return;
      }
      setCopied(true);
      copiedTimerRef.current?.();
      copiedTimerRef.current = uiClock.after(800, () => {
        setCopied(false);
        copiedTimerRef.current = undefined;
      });
    } catch {
      // Clipboard write failed; leave button unchanged.
    }
  };

  return (
    <div
      className="mt-1.5 flex flex-col items-start gap-1"
      data-testid="point-to-ask-bubble-actions"
    >
      <div className="flex items-center gap-1.5">
        {showFillBack &&
          (isFilled ? (
            <span
              className="inline-flex h-7 items-center gap-1 px-1 text-xs font-medium text-tertiary"
              data-testid="point-to-ask-fill-back-done"
            >
              <CheckIcon
                aria-hidden="true"
                className="size-3.5 text-fg-success-primary"
              />
              <span>{filledLabel}</span>
            </span>
          ) : (
            <Button
              size="small"
              hierarchy="secondary-gray"
              className="h-7! rounded-full! px-2.5! text-xs! [&_.comma-icon-slot]:size-3.5"
              isDisabled={p.fillBackDisabled || isFilling}
              iconLeading={
                mode === "replace" ? <ArrowsRepeatIcon /> : <ArrowUpRightIcon />
              }
              onPress={() => p.onFillBack?.()}
            >
              {isFilling ? m.point_to_ask_filling() : idleLabel}
            </Button>
          ))}
        <Tooltip
          content={copied ? m.chat_copied() : m.common_copy()}
          placement="bottom"
        >
          <Button
            iconOnly
            size="small"
            hierarchy="tertiary-gray"
            className="size-7! rounded-full! p-0! text-tertiary hover:text-primary [&_.comma-icon-slot]:size-3.5"
            aria-label={copied ? m.chat_copied() : m.common_copy()}
            iconLeading={
              <span
                aria-hidden="true"
                className="t-icon-swap size-3.5"
                data-state={copied ? "b" : "a"}
                data-swap-blur="none"
              >
                <span className="t-icon inline-flex size-3.5" data-icon="a">
                  <CopyIcon className="size-3.5" />
                </span>
                <span className="t-icon inline-flex size-3.5" data-icon="b">
                  <CheckIcon className="size-3.5 text-fg-success-primary" />
                </span>
              </span>
            }
            onPress={() => void handleCopy()}
          />
        </Tooltip>
      </div>
      {showFillBack && isFailed && (
        <output className="text-xs leading-4 text-error-primary">
          {fillBackErrorMessage(m, p.fillBackState?.error)}
        </output>
      )}
    </div>
  );
}

function AssistantMarkdownBubble(p: {
  id: string;
  text: string;
  final: boolean;
  clipboard?: AiInputClipboard | undefined;
  appName?: string | undefined;
  editableTarget?: PointToAskEditableTarget | undefined;
  fillBackState?: PointToAskFillBackState | undefined;
  fillBackDisabled?: boolean | undefined;
  onFillBack?: (() => void) | undefined;
}) {
  return (
    <div
      data-bubble-tail="left"
      className="mb-[7px] max-w-full shrink-0 self-start [&_.markdown-stream-bubble]:w-fit [&_.markdown-stream-bubble]:min-w-[50px] [&_.markdown-stream-bubble]:max-w-full [&_.markdown-stream-bubble]:rounded-[20px] [&_.markdown-stream-bubble:not([data-kind=table])]:bg-markdown-bg-message [&_.markdown-stream-bubble]:px-[13px] [&_.markdown-stream-bubble]:py-2.5 [&_.markdown-stream-bubble]:text-primary"
    >
      <MarkdownStream
        animation="reveal"
        blockPresentation="bubbles"
        className="text-sm leading-5"
        content={p.text}
        final={p.final}
        showCursor={false}
        smoothStreaming={false}
        streamId={p.id}
        {...(p.clipboard ? { clipboard: p.clipboard } : {})}
      />
      {p.final && (
        <AssistantBubbleActions
          appName={p.appName ?? ""}
          text={p.text}
          editableTarget={p.editableTarget}
          fillBackDisabled={Boolean(p.fillBackDisabled)}
          fillBackState={p.fillBackState}
          clipboard={p.clipboard}
          onFillBack={p.onFillBack}
        />
      )}
    </div>
  );
}

export function PointToAskPanel(
  p: Target & {
    status: string;
    draftText: string;
    activitySummary?: string | undefined;
    editableTarget?: PointToAskEditableTarget | undefined;
    fillBack?: PointToAskFillBackState | undefined;
    messages: readonly { id: string; role: "user" | "assistant"; text: string }[];
    input?: string | undefined;
    onInputChange?: ((value: string) => void) | undefined;
    caretHandleRef?: React.RefObject<AiInputCaretHandle | null> | undefined;
    clipboard?: AiInputClipboard | undefined;
    onOpenLink?: ((url: string) => void) | undefined;
    voicePhase?: AiInputVoicePhase | undefined;
    voiceLevel?: number | undefined;
    voicePending?: boolean | undefined;
    voiceTranscript?: string | undefined;
    voiceError?: string | undefined;
    onVoicePress?: (() => void | boolean | Promise<unknown>) | undefined;
    onVoiceCancel?: (() => void) | undefined;
    onVoiceConfirm?: (() => void) | undefined;
    onInteractive?: (value: boolean) => void;
    /** The overlay's label, for the composer to open from and the panel to close to. */
    labelRef?: React.RefObject<HTMLElement | null> | undefined;
    /** Closed: the panel goes back to the label, then calls `onLeft`. */
    leaving?: boolean | undefined;
    closeMs?: number | undefined;
    onLeft?: (() => void) | undefined;
    onFillBack?: ((messageId: string) => void) | undefined;
    onSubmit: (text: string) => void;
    onRetry: () => void;
    onOpenMain: () => void;
    onClose: () => void;
  }
) {
  const m = useCommaMessages();
  const [localInput, setLocalInput] = useState("");
  const input = p.input ?? localInput;
  const setInput = (next: string) => {
    if (p.input === undefined) setLocalInput(next);
    p.onInputChange?.(next);
  };
  const transcript = useRef<HTMLDivElement>(null);
  const composerRef = useRef<HTMLDivElement>(null);
  const anchorRef = useRef<HTMLDivElement>(null);
  const cardRef = useRef<HTMLDivElement>(null);
  const disabled = ["sending", "streaming", "mixed_pending"].includes(p.status);
  const voiceBusy = p.voicePhase === "recording" || p.voicePhase === "transcribing";
  const notice =
    p.status === "mixed_done"
      ? m.point_to_ask_mixed()
      : p.status === "missing_source"
        ? m.point_to_ask_missing()
        : "";
  const compact = !p.messages.length && !notice && p.status !== "error";
  const thinkingLabel =
    p.status === "mixed_pending"
      ? m.point_to_ask_pending()
      : p.activitySummary || m.chat_activity_thinking();
  const showThinking = disabled && !p.draftText;

  const onInteractiveRef = useRef(p.onInteractive);
  const pointerInsideRef = useRef(false);
  const releaseRef = useRef<(() => void) | undefined>(undefined);
  const prevHoldsRef = useRef(false);
  const prevCompactRef = useRef(compact);
  const composerFromRef = useRef<ComposerSnapshot | null>(null);
  const cancelMorphRef = useRef<CancelMotion | null>(null);
  const cancelGrowRef = useRef<CancelMotion | null>(null);
  const cancelAnswerRef = useRef<CancelMotion | null>(null);
  const thinkingWidthRef = useRef(0);
  const shellOf = () =>
    composerRef.current?.querySelector<HTMLElement>('[data-testid="ai-input-shell"]') ??
    null;
  const onLeftRef = useRef(p.onLeft);
  useLayoutEffect(() => {
    onInteractiveRef.current = p.onInteractive;
    onLeftRef.current = p.onLeft;
  });
  const { labelRef, leaving, closeMs = 0 } = p;
  const openedRef = useRef(false);
  useLayoutEffect(() => {
    // Only the pick opens from the label.
    if (openedRef.current) return;
    openedRef.current = true;
    const label = labelRef?.current,
      shell = shellOf();
    if (!compact || !label || !shell || isReducedMotionEnabled()) return;
    cancelMorphRef.current = startPickMorph(label, shell, composerRef.current, () => {
      if (shell.isConnected) composerFromRef.current = snapshotComposer(shell);
    });
  }, [compact, labelRef]);
  useLayoutEffect(() => {
    const shell = compact ? shellOf() : null;
    if (shell) composerFromRef.current = snapshotComposer(shell);
  });
  useLayoutEffect(() => {
    const wasCompact = prevCompactRef.current;
    prevCompactRef.current = compact;
    if (compact && wasCompact) return;
    cancelMorphRef.current?.();
    cancelMorphRef.current = null;
    if (compact || p.draftText || p.messages.length > 1) return;
    if (!wasCompact || isReducedMotionEnabled()) return;
    if (!anchorRef.current || !cardRef.current || !composerFromRef.current) return;
    cancelMorphRef.current = startExpandMorph(
      anchorRef.current,
      cardRef.current,
      composerRef.current,
      transcript.current,
      composerFromRef.current
    );
  }, [compact, p.draftText, p.messages.length]);
  useLayoutEffect(() => {
    if (!leaving) return;
    const label = labelRef?.current,
      surface = compact ? shellOf() : cardRef.current,
      place = compact ? composerRef.current : anchorRef.current;
    // Closed in the middle of a turn, it goes back from where it is.
    const shown = surface?.getBoundingClientRect();
    cancelMorphRef.current?.();
    cancelGrowRef.current?.();
    const left = () => onLeftRef.current?.();
    cancelMorphRef.current =
      label && surface && shown && closeMs && !isReducedMotionEnabled()
        ? startCloseMorph(label, surface, place, shown, closeMs, left)
        : null;
    if (!cancelMorphRef.current) left();
  }, [leaving, compact, labelRef, closeMs]);
  // Before the next session is drawn: nothing of this one may end in it.
  useLayoutEffect(
    () => () => {
      cancelMorphRef.current?.();
      cancelGrowRef.current?.();
      cancelAnswerRef.current?.();
      releaseRef.current?.();
    },
    []
  );
  // The answer grows the card: the observer runs before the frame that would show the jump is painted.
  useLayoutEffect(() => {
    const viewport = transcript.current,
      content = viewport?.querySelector(".comma-chat-thread");
    if (compact || !viewport || !content) return;
    let height = viewport.getBoundingClientRect().height;
    const observer = new ResizeObserver(() => {
      const shown = cancelGrowRef.current
        ? viewport.getBoundingClientRect().height
        : height;
      cancelGrowRef.current?.();
      cancelGrowRef.current = null;
      height = viewport.getBoundingClientRect().height;
      const scrolls = viewport.scrollHeight > viewport.clientHeight + 1;
      if (Math.abs(height - shown) < 1 || scrolls || isReducedMotionEnabled()) return;
      const cancel = startGrow(viewport, shown, height, () => {
        if (cancelGrowRef.current === cancel) cancelGrowRef.current = null;
      });
      cancelGrowRef.current = cancel;
    });
    observer.observe(content);
    return () => observer.disconnect();
  }, [compact]);
  useLayoutEffect(() => {
    if (showThinking) {
      thinkingWidthRef.current =
        cardRef.current?.querySelector<HTMLElement>(".comma-chat-thinking-bubble")
          ?.offsetWidth ?? 0;
      return;
    }
    const width = thinkingWidthRef.current;
    thinkingWidthRef.current = 0;
    // A follow-up may end without an answer. The bubble on show is then an old one.
    const answered = p.draftText || p.messages.at(-1)?.role === "assistant";
    if (!width || !answered || isReducedMotionEnabled()) return;
    const bubbles = cardRef.current?.querySelectorAll<HTMLElement>(
      ".markdown-stream-bubble[data-last-slot]"
    );
    const bubble = bubbles?.[bubbles.length - 1];
    cancelAnswerRef.current?.();
    cancelAnswerRef.current = bubble ? startAnswerMorph(bubble, width) : null;
  });
  // The window covers the screen: it takes clicks only over the panel, and while the composer records.
  const holds = compact && voiceBusy;
  useEffect(() => {
    const held = prevHoldsRef.current;
    prevHoldsRef.current = holds;
    if (holds) onInteractiveRef.current?.(true);
    else if (held && !pointerInsideRef.current) onInteractiveRef.current?.(false);
  }, [holds]);
  const pointer = {
    onPointerEnter: () => {
      releaseRef.current?.();
      pointerInsideRef.current = true;
      p.onInteractive?.(true);
    },
    onPointerLeave: (e: React.PointerEvent) => {
      pointerInsideRef.current = false;
      const leave = () => {
        releaseRef.current?.();
        if (!prevHoldsRef.current) onInteractiveRef.current?.(false);
      };
      if (!e.buttons) return leave();
      // Text dragged past the edge stays the panel's until the button is up.
      window.addEventListener("pointerup", leave);
      window.addEventListener("pointercancel", leave);
      releaseRef.current = () => {
        window.removeEventListener("pointerup", leave);
        window.removeEventListener("pointercancel", leave);
        releaseRef.current = undefined;
      };
    },
  };
  useLayoutEffect(() => {
    if (!disabled) composerRef.current?.querySelector<HTMLElement>("textarea")?.focus();
  }, [compact, disabled]);
  useLayoutEffect(() => {
    if (transcript.current)
      transcript.current.scrollTop = transcript.current.scrollHeight;
  }, [p.messages.length, p.draftText, p.activitySummary, p.status]);

  const aiInputVoiceProps = Object.fromEntries(
    Object.entries({
      caretHandleRef: p.caretHandleRef,
      clipboard: p.clipboard,
      voicePhase: p.voicePhase,
      voiceLevel: p.voiceLevel,
      voicePending: p.voicePending,
      voiceTranscript: p.voiceTranscript,
      onVoicePress: p.onVoicePress,
      onVoiceCancel: p.onVoiceCancel,
      onVoiceConfirm: p.onVoiceConfirm,
    }).filter(([, v]) => v !== undefined)
  );
  const composer = (
    <div
      ref={composerRef}
      className={cx(
        compact
          ? "pointer-events-auto flex w-full max-w-[420px] shrink-0 flex-col gap-1.5"
          : "shrink-0 px-4"
      )}
      {...(compact && pointer)}
    >
      <AiInput
        size="small"
        aria-label={m.chat_selection_reply_placeholder()}
        placeholder={m.chat_selection_reply_placeholder()}
        disabled={disabled}
        showAttachButton={false}
        showVoiceButton={Boolean(p.onVoicePress)}
        sendLabel={m.common_send()}
        value={input}
        onValueChange={setInput}
        onSubmit={(text) => {
          const trimmed = text.trim();
          if (!trimmed || disabled) return;
          // A field still growing has moved since the last render.
          const shell = compact ? shellOf() : null;
          if (shell) composerFromRef.current = snapshotComposer(shell);
          p.onSubmit(trimmed);
          setInput("");
        }}
        {...(compact && {
          toolbarLeading: (
            <span className="flex size-[30px] shrink-0 items-center justify-center">
              <AppLogo {...p} large />
            </span>
          ),
          className: `max-w-[420px] bg-main-panel-bg ${FLOATING_SHADOW}`,
        })}
        {...aiInputVoiceProps}
      />
      {p.voiceError && (
        <div
          role="alert"
          className={cx(
            "text-xs text-error-primary",
            compact
              ? "rounded-xl border border-primary bg-main-panel-bg px-3 py-1.5 shadow-md"
              : "px-1 pt-0.5"
          )}
        >
          {p.voiceError}
        </div>
      )}
    </div>
  );
  if (compact) return composer;
  return (
    <div
      ref={anchorRef}
      className="relative w-full max-w-[420px] shrink-0"
      {...pointer}
    >
      <div
        ref={cardRef}
        data-testid="point-to-ask-card"
        className={cx(
          "pointer-events-auto flex w-full flex-col overflow-hidden rounded-2xl border border-primary bg-main-panel-bg text-primary",
          FLOATING_SHADOW
        )}
      >
        <div className="flex w-full flex-col">
          <div
            data-point-to-ask-header
            className="flex h-11 shrink-0 items-center justify-between gap-2 border-b border-secondary px-4"
          >
            <Badge {...p} summary={p.summary || m.point_to_ask_window()} />
            <CloseButton aria-label={m.common_close()} onPress={p.onClose} size="lg" />
          </div>
          <div data-point-to-ask-body className="flex flex-col gap-3 py-3">
            {(p.messages.length > 0 || p.draftText || showThinking) && (
              <ScrollArea
                ref={transcript}
                edgeEffect="none"
                scrollbarRevealSource="interaction"
                viewportClassName="max-h-64"
                contentClassName="comma-chat-thread min-h-0! justify-start! px-4! py-1! flex flex-col gap-3 text-sm leading-5 text-primary"
                onClick={(e) => openMarkdownLink(e, p.onOpenLink)}
              >
                {p.messages.map((v) =>
                  v.role === "user" ? (
                    <div
                      key={v.id}
                      data-bubble-tail="right"
                      className="mb-[7px] max-w-full shrink-0 self-end"
                    >
                      <div className="comma-chat-user-bubble min-w-[50px] max-w-full rounded-[20px] bg-brand-solid px-[13px] py-2.5 text-sm leading-5 text-white whitespace-pre-wrap [overflow-wrap:anywhere]">
                        {v.text}
                      </div>
                    </div>
                  ) : (
                    <AssistantMarkdownBubble
                      key={v.id}
                      id={v.id}
                      text={v.text}
                      final
                      clipboard={p.clipboard}
                      appName={p.appName}
                      editableTarget={p.editableTarget}
                      fillBackState={
                        p.fillBack?.messageId === v.id ? p.fillBack : undefined
                      }
                      fillBackDisabled={disabled || p.fillBack?.status === "filling"}
                      onFillBack={p.onFillBack ? () => p.onFillBack?.(v.id) : undefined}
                    />
                  )
                )}
                {p.draftText && (
                  <AssistantMarkdownBubble
                    id={`draft-${p.messages.length}`}
                    text={p.draftText}
                    final={false}
                    clipboard={p.clipboard}
                  />
                )}
                {showThinking && (
                  <div
                    className="comma-chat-activity-slot mb-[7px] shrink-0 self-start"
                    data-active="true"
                    data-state="active"
                  >
                    <div className="comma-chat-activity-row">
                      <div className="comma-chat-thinking-bubble flex h-10 w-fit max-w-full items-center gap-sm rounded-[20px] bg-markdown-bg-message px-[13px] py-2.5">
                        <span
                          className="comma-chat-thinking-logo block size-4 shrink-0 overflow-hidden"
                          aria-hidden
                        >
                          <CommaLogoAnimation size={16} paused={false} />
                        </span>
                        <AiActivity
                          activityKey={thinkingLabel}
                          className="comma-chat-activity-line"
                          events={[]}
                          shimmer
                          status="running"
                          summary={thinkingLabel}
                        />
                      </div>
                    </div>
                  </div>
                )}
              </ScrollArea>
            )}
            {notice || p.status === "error" ? (
              <div className="mx-4 flex items-start justify-between gap-3 rounded-xl bg-secondary px-3.5 py-2.5 text-sm leading-5 text-secondary dark:bg-tertiary">
                <span>{notice || m.chat_selection_reply_failed()}</span>
                <Button
                  className="shrink-0"
                  size="small"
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
      </div>
    </div>
  );
}
