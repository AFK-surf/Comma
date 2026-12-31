import { messages as liveMessages } from "@comma/i18n";
import type {
  VoiceCallDelegation,
  VoiceCallTranscript,
  VoiceCallValue,
} from "@comma/core/contract";
import { useCall, useTopic } from "@comma/core-client";
import {
  getWorkspaceCapabilities,
  workspaceFundedLabel,
  type WorkspacesValue,
} from "@comma/core/contract";
import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import { uiClock } from "@comma/ui/clock";
import { meetingWaveformLevel } from "@comma/ui/components/meeting-recorder/waveformLevel";
import { isReducedMotionEnabled, motionDuration, motionEasing } from "@comma/ui/tokens";
import { LeftRailItemControl } from "@comma/ui/components/left-rail";
import {
  CallFilledIcon,
  CallIcon,
  ChevronRightSmallIcon,
  ChevronsCollapseVerticalIcon,
  ChevronsExpandVerticalIcon,
  CircleCheckIcon,
  CircleXIcon,
  LoaderIcon,
  MicrophoneIcon,
  MicrophoneOffFilledIcon,
  TextIcon,
  VolumeFullIcon,
} from "@comma/ui/components/icons";
import { CommaMark } from "@comma/ui/components/login/BrandMarks";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import {
  registerToastObstructionTarget,
  toast,
  toastObstructionRightProperty,
} from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import {
  type CSSProperties,
  memo,
  type ReactNode,
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
} from "react";
import { createPortal } from "react-dom";
import { Button as AriaButton } from "react-aria-components";
import { useActiveWorkspaceId, useWorkspaces } from "../activeWorkspace";
import { openUsageBillingSettings } from "../billing/outOfCredits";
import { useProductInboxGroupId } from "../../product-inbox/react";
import { useRouterDisplayName } from "../router-identity/RouterIdentityProvider";
import { openTaskTarget } from "../tasks/openTaskTarget";
import { CallAudio, type CallAudioStats } from "./callAudio";
import { captionText } from "./captionText";
import {
  callSession,
  useCallAudio,
  useCallDevices,
  useCallReveals,
} from "./callSession";
import "./desktopCall.css";

// The desktop's call to the Router: a phone item in the left rail, and while a call is up, a surface that floats over
// the route area from its top right, whatever page shows (the rail's item then brings it forward). Compact, it is a
// row with the Router, what it is doing and for how long, and expand, mute and hang up, with the work it runs below;
// expanded, a panel with the work and its Tasks, the live captions and the call's devices. The core runs
// the call (voice-call.ts); Main holds its socket; this window plays and records its audio (callAudio.ts).

type Messages = ReturnType<typeof useCommaMessages>;
type ActiveCall = VoiceCallValue & { phase: "calling" | "connected" | "reconnecting" };

/** Whether this app can call the Router: the desktop (the web has no call socket). */
export function useDesktopCallEnabled(): boolean {
  return getNativeBridge().platform === "electron";
}

/** The call, while a non-text-only voice call is dialled or up; null otherwise. */
export function useDesktopCall(): ActiveCall | null {
  const enabled = useDesktopCallEnabled();
  const { value } = useTopic(enabled ? { topic: "voiceCall" } : null);
  return value && value.phase !== "idle" && !value.textOnly
    ? (value as ActiveCall)
    : null;
}

/**
 * The rail's call item: none where this app cannot call or the active workspace's calls are not ready; otherwise it
 * starts a call to the Router, and while one is up, brings its surface forward (expanded).
 */
export function SidebarCallItem() {
  const m = useCommaMessages();
  const enabled = useDesktopCallEnabled();
  const call = useCall();
  const workspaceId = useActiveWorkspaceId(enabled);
  const iconRef = useRef<HTMLSpanElement>(null);
  const { value: voiceCall } = useTopic(enabled ? { topic: "voiceCall" } : null);
  const callable = workspaceTakesCalls(useWorkspaces(enabled), workspaceId);
  const { value: voice } = useTopic(
    enabled && workspaceId && callable ? { topic: "voice", prefer: workspaceId } : null
  );
  // The call goes over the voice API, not a phone line: an older server without its own readiness has only the line's.
  const integration = voice?.integration;
  const ready = (integration?.call_readiness ?? integration?.readiness)?.ready === true;
  if (!enabled || !voiceCall?.available) return null;
  const active = voiceCall.phase !== "idle" && !voiceCall.textOnly;
  // A team workspace has no calls (product decision, zanwei.guo, 2026-12-01): no item to start one; a call started
  // elsewhere keeps its item to bring it forward.
  if (!active && (!workspaceId || !callable || !ready)) return null;
  const label = active ? m.voice_call_show() : m.voice_call_start();
  return (
    <Tooltip content={label} delay={0} placement="right" triggerRef={iconRef}>
      <LeftRailItemControl
        item={{
          className: cx("comma-sidebar-link", active && "comma-sidebar-call-active"),
          icon: active ? (
            <CallFilledIcon className="comma-sidebar-icon" />
          ) : (
            <CallIcon className="comma-sidebar-icon" />
          ),
          iconRef,
          id: "call",
          label,
          onPress: () => {
            if (active) {
              callSession.reveal();
              return;
            }
            if (!workspaceId) return;
            void call("voiceCall.start", { workspace: workspaceId }).catch(() =>
              toast.error(() => m.voice_call_failed())
            );
          },
        }}
      />
    </Tooltip>
  );
}

/** The surface floats from the route area's top right. */
const CORNER = { top: 12, right: 16 };

/** Where the surface may be, in the window's coordinates. */
interface CallArea {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

/**
 * The part of the window the surface may use. A native browser view paints over the whole DOM, so the surface stays in
 * the route area (`containment`), which the browser sidebar is beside, as the meeting recorder does; without one, in
 * the window less what native views claim at its right edge (as toasts read it, on `float`).
 */
function callArea(
  containment: HTMLElement | null,
  float: HTMLElement | null
): CallArea | null {
  if (containment) {
    const { left, top, right, bottom } = containment.getBoundingClientRect();
    if (right > left && bottom > top) return { left, top, right, bottom };
  }
  if (!float) return null;
  const view = float.ownerDocument.documentElement;
  const claimed = Number.parseFloat(
    float.style.getPropertyValue(toastObstructionRightProperty)
  );
  return {
    left: 0,
    top: 0,
    right: view.clientWidth - (Number.isFinite(claimed) ? claimed : 0),
    bottom: view.clientHeight,
  };
}

/**
 * The call's surface over the route area, whatever page shows, outside every page's clipping, so it stays while the
 * person opens the Task the call works on and can be dragged anywhere in that area.
 */
function CallFloat({ containment }: { containment: HTMLElement | null }) {
  const voiceCall = useDesktopCall();
  const corner = CORNER;
  const [float, setFloat] = useState<HTMLDivElement | null>(null);
  if (!voiceCall) return null;
  return createPortal(
    <div
      ref={setFloat}
      className="comma-call-float"
      style={{ top: corner.top, right: corner.right }}
    >
      <CallSurface corner={corner} containment={containment} float={float} />
    </div>,
    document.body
  );
}

function CallSurface({
  corner,
  containment,
  float,
}: {
  corner: { top: number; right: number };
  containment: HTMLElement | null;
  float: HTMLElement | null;
}) {
  const m = useCommaMessages();
  const routerName = useRouterDisplayName();
  const voiceCall = useDesktopCall();
  const [expanded, setExpanded] = useState(false);
  // The rail's call item, pressed while the call is up, brings the surface forward: expanded, with focus.
  const reveals = useCallReveals();
  const revealed = useRef(reveals);
  const [captions, setCaptions] = useState(true);
  const surface = useRef<HTMLElement>(null);
  const area = useCallback(() => callArea(containment, float), [containment, float]);
  const drag = useCardDrag(surface, area);
  const openTask = useOpenCallTask(voiceCall?.workspace ?? null);
  useCallLevels(surface);
  useEffect(() => {
    if (reveals === revealed.current) return;
    revealed.current = reveals;
    setExpanded(true);
    surface.current?.focus({ preventScroll: true });
  }, [reveals]);
  // A larger panel, or one that moved to another corner, stays inside its area too.
  const reclamp = drag.reclamp;
  useLayoutEffect(() => reclamp(), [expanded, corner.top, corner.right, reclamp]);
  // So does one whose area narrows: the window resizes, the browser sidebar opens or widens, the panel grows.
  useLayoutEffect(() => {
    const unregister = float ? registerToastObstructionTarget(float) : undefined;
    const observer =
      typeof ResizeObserver === "undefined"
        ? undefined
        : new ResizeObserver(() => reclamp());
    if (surface.current) observer?.observe(surface.current);
    if (containment) observer?.observe(containment);
    // A native view's claim on the right edge reaches `float` as a style property.
    const claims =
      float && typeof MutationObserver !== "undefined"
        ? new MutationObserver(() => reclamp())
        : undefined;
    if (float) claims?.observe(float, { attributes: true, attributeFilter: ["style"] });
    window.addEventListener("resize", reclamp);
    reclamp();
    return () => {
      window.removeEventListener("resize", reclamp);
      observer?.disconnect();
      claims?.disconnect();
      unregister?.();
    };
  }, [containment, float, reclamp]);
  if (!voiceCall) return null;
  const name = voiceCall.agentName ?? routerName;
  const open = openTask
    ? (taskId: string) => {
        setExpanded(false);
        openTask(taskId);
      }
    : null;
  const work = currentWork(voiceCall.delegations);
  return (
    <section
      ref={surface}
      className="comma-call"
      data-expanded={expanded || undefined}
      data-phase={voiceCall.phase}
      data-state={callStateOf(voiceCall)}
      data-testid="voice-call-card"
      aria-label={name}
      tabIndex={-1}
      style={drag.style}
      {...drag.handlers}
    >
      <div aria-hidden className="comma-recorder-surface" />
      <div className="comma-call-row">
        <CallMark />
        <CallCopy call={voiceCall} name={name} />
        <div className="comma-call-actions">
          <CallTimer call={voiceCall} />
          {expanded ? (
            <CallIconButton
              label={m.voice_call_collapse()}
              onPress={() => setExpanded(false)}
              testId="voice-call-collapse"
            >
              <ChevronsCollapseVerticalIcon aria-hidden className="size-4" />
            </CallIconButton>
          ) : (
            <CallIconButton
              label={m.voice_call_expand()}
              onPress={() => setExpanded(true)}
              testId="voice-call-expand"
            >
              <ChevronsExpandVerticalIcon aria-hidden className="size-4" />
            </CallIconButton>
          )}
          <MuteButton call={voiceCall} />
          <HangUpButton />
        </div>
      </div>
      <Fold open={!expanded && work !== null}>
        {work ? <WorkRow compact delegation={work} m={m} onOpenTask={open} /> : null}
      </Fold>
      <Fold open={expanded}>
        <CallPanel
          call={voiceCall}
          captions={captions}
          name={name}
          onCaptions={() => setCaptions((shown) => !shown)}
          onOpenTask={open}
        />
      </Fold>
    </section>
  );
}

/** Whether calls can start in `workspace`: the account has it and it is not a team workspace. */
export function workspaceTakesCalls(
  value: WorkspacesValue | undefined,
  workspace: string | undefined
): boolean {
  if (!workspace || value?.status !== "ready") return false;
  const found = value.workspaces.find((w) => w.id === workspace);
  return getWorkspaceCapabilities(found).has("voice");
}

/**
 * The name and payer of `workspace` (`Acme · Company funded`, `Personal`) while the account has several workspaces;
 * undefined with one.
 */
function useCallWorkspaceLabel(
  workspace: string | null | undefined
): string | undefined {
  const m = useCommaMessages();
  const workspaces = useWorkspaces();
  return callWorkspaceLabel(
    workspaces,
    workspace,
    m.workspace_personal_label(),
    m.workspace_company_funded()
  );
}

export function callWorkspaceLabel(
  value: WorkspacesValue | undefined,
  workspace: string | null | undefined,
  personal: string,
  funded: string
): string | undefined {
  if (
    !workspace ||
    value?.status !== "ready" ||
    value.workspaces.length + (value.lost ? 1 : 0) < 2
  )
    return undefined;
  const found = value.workspaces.find((w) => w.id === workspace);
  return found ? workspaceFundedLabel(found, personal, funded) : undefined;
}

/**
 * What opens and closes below the call's row: it grows from nothing and shrinks back (its rows from 0fr to 1fr), and
 * stays mounted, inert, while it closes.
 */
function Fold({ open, children }: { open: boolean; children: ReactNode }) {
  const [shown, setShown] = useState(open);
  useEffect(() => {
    if (open) {
      setShown(true);
      return undefined;
    }
    return uiClock.after(motionDuration.dialogEnter, () => setShown(false));
  }, [open]);
  if (!open && !shown) return null;
  return (
    <div
      className="comma-call-fold"
      data-open={open || undefined}
      inert={!open}
      aria-hidden={open ? undefined : true}
    >
      <div className="comma-call-fold-body">{children}</div>
    </div>
  );
}

/** The expanded panel: the work and its Tasks, the captions, and the call's devices. */
function CallPanel({
  call,
  captions,
  name,
  onCaptions,
  onOpenTask,
}: {
  call: ActiveCall;
  captions: boolean;
  name: string;
  onCaptions: () => void;
  onOpenTask: ((taskId: string) => void) | null;
}) {
  const m = useCommaMessages();
  const work = call.delegations.toReversed();
  return (
    <div className="comma-call-panel">
      {/* Work that starts while the panel is open grows in, as the panel did. */}
      <Fold open={work.length > 0}>
        {work.length > 0 ? (
          <ul className="comma-call-work-list" aria-label={m.voice_call_work()}>
            {work.map((delegation) => (
              <li key={delegation.id}>
                <WorkRow delegation={delegation} m={m} onOpenTask={onOpenTask} />
              </li>
            ))}
          </ul>
        ) : null}
      </Fold>
      {captions ? <Captions name={name} transcripts={call.transcripts} /> : null}
      <div className="comma-call-tools">
        <DeviceMenu kind="microphone" />
        {CallAudio.canChooseSpeaker() ? <DeviceMenu kind="speaker" /> : null}
        <CallIconButton
          label={captions ? m.voice_call_captions_hide() : m.voice_call_captions_show()}
          pressed={captions}
          onPress={onCaptions}
          testId="voice-call-captions"
        >
          <TextIcon aria-hidden className="size-4" />
        </CallIconButton>
      </div>
    </div>
  );
}

/**
 * The Comma mark on its disc over two filled ripples in the mark's colour, as on the phones (`CallRipples` in
 * CallVisuals.swift): they swell with the Router's voice while it speaks and with the caller's while it listens; the
 * inner one follows the voice closely, the outer one is larger and slower, so loud syllables spread outward. Silence
 * leaves only the mark; while the call waits on the line or the Router, they breathe slowly. CSS draws every state from
 * `data-state` on the surface and the levels on it (`--call-agent-level`, `--call-user-level`), and keeps them inside
 * the row (they change how they draw, not the layout).
 */
function CallMark() {
  return (
    <div aria-hidden className="comma-call-mark" data-testid="voice-call-mark">
      <span className="comma-call-ripple" data-ripple="outer" />
      <span className="comma-call-ripple" data-ripple="inner" />
      <span className="comma-call-mark-disc">
        <CommaMark viewBox="3.75 4.44 40.56 40.56" />
      </span>
    </div>
  );
}

/** The recorder's copy: who, and what the call does; a state that waits on the Router shines. */
function CallCopy({ call, name }: { call: ActiveCall; name: string }) {
  const m = useCommaMessages();
  const label = statusLabel(call, m);
  // With several workspaces the surface names the call's own (`call.workspace`) and who pays, not the one the app
  // switches to.
  const workspace = useCallWorkspaceLabel(call.workspace);
  const waiting =
    call.phase !== "connected" ||
    call.callState === "thinking" ||
    call.callState === "working";
  return (
    <div className="comma-recorder-copy">
      <p className="comma-recorder-title comma-call-title">{name}</p>
      {label || workspace ? (
        <p className="comma-recorder-subtitle comma-call-subtitle">
          {workspace ? (
            <span className="comma-call-workspace" data-testid="voice-call-workspace">
              {workspace}
            </span>
          ) : null}
          {workspace && label ? (
            <span aria-hidden className="comma-call-subtitle-dot">
              ·
            </span>
          ) : null}
          {label ? (
            <span
              className={
                waiting ? "comma-call-status comma-shiny-text" : "comma-call-status"
              }
              data-testid="voice-call-status"
            >
              {label}
            </span>
          ) : null}
        </p>
      ) : null}
    </div>
  );
}

/** The recorder's timer: the time talked, once someone answered. */
function CallTimer({ call }: { call: ActiveCall }) {
  const elapsed = useElapsed(call.phase === "calling" ? null : call.connectedAt);
  if (elapsed === null) return null;
  return (
    <span className="comma-recorder-timer comma-call-timer" role="timer">
      {formatElapsed(elapsed)}
    </span>
  );
}

function statusLabel(call: ActiveCall, m: Messages): string | null {
  if (call.phase === "calling") return m.voice_call_calling();
  if (call.phase === "reconnecting") return m.voice_call_reconnecting();
  switch (call.callState) {
    case "listening":
      return m.voice_call_listening();
    case "speaking":
      return m.voice_call_speaking();
    case "thinking":
      return m.voice_call_thinking();
    case "working":
      return m.voice_call_working();
    default:
      return null;
  }
}

function callStateOf(call: ActiveCall): string {
  if (call.phase !== "connected") return call.phase;
  return call.callState ?? "connected";
}

/** The delegation the bar shows: the newest still running. */
function currentWork(
  delegations: readonly VoiceCallDelegation[]
): VoiceCallDelegation | null {
  return (
    delegations.findLast((d) => d.status === "started" || d.status === "progress") ??
    null
  );
}

/** A Task row: its state as an icon, its title, what it does now, and a way into it. */
function WorkRow({
  compact = false,
  delegation,
  m,
  onOpenTask,
}: {
  compact?: boolean;
  delegation: VoiceCallDelegation;
  m: Messages;
  onOpenTask: ((taskId: string) => void) | null;
}) {
  const title =
    delegation.taskTitle ?? delegation.summary ?? m.voice_call_work_untitled();
  const detail =
    !compact && delegation.taskTitle && delegation.summary ? delegation.summary : null;
  const running = delegation.status === "started" || delegation.status === "progress";
  // The button's name is "Open task …"; its state is read as its description.
  const statusId = useId();
  const content = (
    <>
      <span className="comma-call-work-icon" data-status={delegation.status}>
        {running ? (
          <LoaderIcon aria-hidden className="comma-task-status-spin size-4" />
        ) : delegation.status === "done" ? (
          <CircleCheckIcon aria-hidden className="size-4" />
        ) : (
          <CircleXIcon aria-hidden className="size-4" />
        )}
      </span>
      <span className="comma-call-work-text">
        <span className="comma-call-work-title">{title}</span>
        {detail ? <span className="comma-call-work-detail">{detail}</span> : null}
        <span className="sr-only" id={statusId}>
          {workStatusLabel(delegation, m)}
        </span>
      </span>
    </>
  );
  const taskId = delegation.taskId;
  if (taskId && onOpenTask)
    return (
      <AriaButton
        aria-label={m.voice_call_open_task({ title })}
        aria-describedby={statusId}
        className="comma-call-work"
        data-compact={compact || undefined}
        data-testid={compact ? "voice-call-now" : "voice-call-work"}
        onPress={() => onOpenTask(taskId)}
      >
        {content}
        <ChevronRightSmallIcon aria-hidden className="comma-call-work-chevron size-4" />
      </AriaButton>
    );
  return (
    <div
      className="comma-call-work"
      data-compact={compact || undefined}
      data-testid={compact ? "voice-call-now" : "voice-call-work"}
    >
      {content}
    </div>
  );
}

function workStatusLabel(delegation: VoiceCallDelegation, m: Messages): string {
  switch (delegation.status) {
    case "started":
      return m.voice_call_work_started();
    case "progress":
      return m.voice_call_work_progress();
    case "done":
      return m.voice_call_work_done();
    case "failed":
      return m.voice_call_work_failed();
  }
}

/**
 * The live captions, newest last, fading out at the top: they follow new words unless the person scrolled back. The
 * turn being spoken is lit and earlier ones recede; the person's words sit in a bubble on the right, Comma's plain on
 * the left; new words fade in as they come, and the lines glide up to make room for them instead of jumping a line at
 * a time.
 */
function Captions({
  name,
  transcripts,
}: {
  name: string;
  transcripts: readonly VoiceCallTranscript[];
}) {
  const m = useCommaMessages();
  const scroller = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const pinned = useRef(true);
  const height = useRef<number | null>(null);
  const glide = useRef<Animation | null>(null);
  // Turns already there when the captions open show at once; only words said after it arrive.
  const [shown] = useState(() => new Set(transcripts.map((turn) => turn.id)));
  const last = transcripts.at(-1);
  useLayoutEffect(() => {
    const element = scroller.current;
    const inner = content.current;
    if (!element || !inner) return;
    const previous = height.current;
    height.current = inner.offsetHeight;
    if (!pinned.current) return;
    element.scrollTop = restingScrollTop(element, inner);
    // The content sits on the captions' foot: what it grew by, its lines moved up at once. They start where they were
    // and glide there, from wherever an earlier glide had them.
    const grew = previous === null ? 0 : height.current - previous;
    if (grew <= 0 || isReducedMotionEnabled() || typeof inner.animate !== "function")
      return;
    const from = glideOffset(inner) + grew;
    glide.current?.cancel();
    glide.current = inner.animate(
      [{ transform: `translateY(${from}px)` }, { transform: "translateY(0)" }],
      { duration: motionDuration.dialogEnter, easing: motionEasing.lightSweep }
    );
  }, [last?.id, last?.text]);
  useEffect(() => () => glide.current?.cancel(), []);
  return (
    <section
      className="comma-call-captions"
      aria-label={m.voice_call_captions()}
      data-testid="voice-call-captions-list"
    >
      <div
        ref={scroller}
        className="comma-call-captions-scroll"
        onScroll={(event) => {
          const element = event.currentTarget;
          const inner = content.current;
          pinned.current =
            (inner
              ? restingScrollTop(element, inner)
              : element.scrollHeight - element.clientHeight) -
              element.scrollTop <
            24;
        }}
      >
        <div ref={content} className="comma-call-captions-content">
          {transcripts.length === 0 ? (
            <p className="comma-call-captions-empty">
              {m.voice_call_captions_empty({ name })}
            </p>
          ) : (
            transcripts.map((turn) => (
              <CaptionTurn
                key={turn.id}
                arrives={!shown.has(turn.id)}
                current={turn === last}
                name={turn.role === "caller" ? m.voice_call_you() : name}
                turn={turn}
              />
            ))
          )}
        </div>
      </div>
    </section>
  );
}

/**
 * The captions' scroll at their foot, as if no glide ran: a glide's offset widens what can be scrolled, and following
 * it would cancel the glide or read as the person scrolling back.
 */
function restingScrollTop(scroller: HTMLElement, content: HTMLElement): number {
  const foot = Number.parseFloat(getComputedStyle(scroller).paddingBottom) || 0;
  return Math.max(
    0,
    content.offsetTop + content.offsetHeight + foot - scroller.clientHeight
  );
}

/** How far a running glide has the captions' lines from where they rest, in pixels. */
function glideOffset(element: HTMLElement): number {
  const transform = getComputedStyle(element).transform;
  if (!transform || transform === "none" || typeof DOMMatrixReadOnly === "undefined")
    return 0;
  return new DOMMatrixReadOnly(transform).m42;
}

/** One speaker's turn: who, then their words, each new stretch of them in its own span that surfaces as it comes. */
const CaptionTurn = memo(function CaptionTurn({
  arrives,
  current,
  name,
  turn,
}: {
  arrives: boolean;
  current: boolean;
  name: string;
  turn: VoiceCallTranscript;
}) {
  const segments = useCaptionSegments(captionText(turn.text), arrives);
  return (
    <div
      className="comma-call-turn"
      data-arrives={arrives || undefined}
      data-current={current || undefined}
      data-role={turn.role}
    >
      {/* The person's bubble says who it is; their name stays for screen readers. */}
      <div
        className={
          turn.role === "caller" ? "comma-call-turn-who sr-only" : "comma-call-turn-who"
        }
      >
        {name}
      </div>
      <p className="comma-call-turn-text" data-final={turn.final || undefined}>
        {segments.map((segment) =>
          segment.arrives ? (
            <span
              key={segment.key}
              className="comma-call-words"
              data-arrives
              style={
                {
                  "--words-delay": `${segment.delay}ms`,
                  "--words-stagger": `${segment.stagger}ms`,
                } as CSSProperties
              }
            >
              {captionUnits(segment.text).map((unit, index) => (
                <span key={index} style={{ "--unit": index } as CSSProperties}>
                  {unit}
                </span>
              ))}
            </span>
          ) : (
            <span key={segment.key} className="comma-call-words">
              {segment.text}
            </span>
          )
        )}
      </p>
    </div>
  );
});

interface CaptionSegment {
  key: number;
  text: string;
  arrives: boolean;
  /** When its first unit starts to surface, after what came before it (ms), and how far apart its units do. */
  delay: number;
  stagger: number;
}

/** What surfaces at a time: a Latin word or number whole (its letters keep their shaping), any other character alone. */
function captionUnits(text: string): string[] {
  return text.match(/[A-Za-z0-9]+|./gsu) ?? [];
}

/**
 * The words are written out a unit at a time, each after the last one written, at the pace they come: a stretch's units
 * spread over the time since the one before arrived (a stagger at first), so the writing runs on between stretches
 * instead of in bursts. Words that come faster than that are not queued behind it for long: past a short backlog, they
 * start at once and surface three times as fast, so the captions keep up with the voice.
 */
function pace(writing: number, arrived: number | null, now: number, units: number) {
  const step = motionDuration.revealStagger;
  const behind = Math.max(0, writing - now);
  const backlog = behind > motionDuration.replyThreadEnter;
  const delay = backlog ? 0 : behind;
  const spread =
    arrived === null || units === 0
      ? step
      : clamp((now - arrived) / units, step / 2, step * 2);
  const stagger = backlog ? step / 3 : spread;
  return { delay, stagger, writing: now + delay + units * stagger };
}

/**
 * A turn's words as the spans they came in: what it already showed keeps its spans, and what is new (after the longest
 * part the two share, as a fragment that was not final is replaced) is a new span. `arrives` false (the turn was there
 * when the captions opened), or words that share nothing with what showed, show at once as one span. Spans never
 * merge: Chromium shapes each on its own, so joining two can move a line break the person already read.
 */
function useCaptionSegments(text: string, arrives: boolean): readonly CaptionSegment[] {
  const state = useRef<{
    text: string;
    segments: CaptionSegment[];
    next: number;
    writing: number;
    arrived: number | null;
  } | null>(null);
  const previous = state.current;
  if (previous?.text === text) return previous.segments;
  let next = previous?.next ?? 0;
  let writing = previous?.writing ?? 0;
  let arrived = previous?.arrived ?? null;
  const now = uiClock.now();
  const fresh = (words: string): CaptionSegment => {
    const paced = pace(writing, arrived, now, captionUnits(words).length);
    writing = paced.writing;
    arrived = now;
    return {
      key: next++,
      text: words,
      arrives: true,
      delay: paced.delay,
      stagger: paced.stagger,
    };
  };
  let shared = 0;
  if (previous)
    while (shared < text.length && text[shared] === previous.text[shared]) shared += 1;
  let segments: CaptionSegment[];
  if (!previous || shared === 0) {
    segments = [
      arrives && !previous
        ? fresh(text)
        : { key: next++, text, arrives: false, delay: 0, stagger: 0 },
    ];
  } else {
    segments = [];
    let start = 0;
    for (const segment of previous.segments) {
      if (start >= shared) break;
      const kept = segment.text.slice(0, shared - start);
      segments.push(kept === segment.text ? segment : { ...segment, text: kept });
      start += segment.text.length;
    }
    if (shared < text.length) segments.push(fresh(text.slice(shared)));
  }
  state.current = { text, segments, next, writing, arrived };
  return segments;
}

/** A microphone or speaker picker: the devices this computer has, the chosen one checked. */
function DeviceMenu({ kind }: { kind: "microphone" | "speaker" }) {
  const m = useCommaMessages();
  const chosen = useCallDevices()[kind];
  const [devices, setDevices] = useState<MediaDeviceInfo[]>([]);
  const label =
    kind === "microphone" ? m.voice_call_microphone() : m.voice_call_speaker();
  const list = useCallback(() => {
    void navigator.mediaDevices
      ?.enumerateDevices()
      .then((all) =>
        setDevices(
          all.filter(
            (d) =>
              d.kind === (kind === "microphone" ? "audioinput" : "audiooutput") &&
              d.deviceId !== "default" &&
              d.deviceId !== ""
          )
        )
      )
      .catch(() => setDevices([]));
  }, [kind]);
  const items = [
    { id: "default", label: m.voice_call_device_default() },
    ...devices.map((device, index) => ({
      id: device.deviceId,
      label: device.label || m.voice_call_device_unnamed({ number: String(index + 1) }),
    })),
  ];
  return (
    <MenuTrigger onOpenChange={(open) => open && list()}>
      <CallIconButton label={label} testId={`voice-call-${kind}`}>
        {kind === "microphone" ? (
          <MicrophoneIcon aria-hidden className="size-4" />
        ) : (
          <VolumeFullIcon aria-hidden className="size-4" />
        )}
      </CallIconButton>
      <MenuPopover
        placement="top start"
        className="comma-recorder-menu rounded-xl shadow-xs"
      >
        <Menu
          aria-label={label}
          onAction={(key) =>
            callSession.choose(kind, key === "default" ? null : String(key))
          }
          selectedKeys={[chosen ?? "default"]}
          selectionMode="single"
        >
          {items.map((item) => (
            <MenuItem id={item.id} key={item.id} selectionIndicator="check">
              {item.label}
            </MenuItem>
          ))}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}

/** The call's square controls (the recorder's size and corner): ghost, mute, and hang up. */
function CallIconButton({
  children,
  label,
  onPress,
  pressed,
  testId,
}: {
  children: ReactNode;
  label: string;
  onPress?: () => void;
  pressed?: boolean;
  testId: string;
}) {
  return (
    <AriaButton
      aria-label={label}
      {...(pressed === undefined ? {} : { "aria-pressed": pressed })}
      className="comma-call-control"
      data-kind="ghost"
      data-testid={testId}
      {...(onPress ? { onPress } : {})}
    >
      {children}
    </AriaButton>
  );
}

function MuteButton({ call }: { call: ActiveCall }) {
  const m = useCommaMessages();
  const callApi = useCall();
  const muted = call.muted;
  return (
    <AriaButton
      aria-label={muted ? m.voice_call_unmute() : m.voice_call_mute()}
      aria-pressed={muted}
      className="comma-call-control"
      data-kind="mute"
      data-testid="voice-call-mute"
      onPress={() => void callApi("voiceCall.setMuted", { muted: !muted })}
    >
      {/* The phones' mute key: the crossed microphone, lit while muted. */}
      <MicrophoneOffFilledIcon aria-hidden className="size-4" />
    </AriaButton>
  );
}

function HangUpButton() {
  const m = useCommaMessages();
  const callApi = useCall();
  return (
    <AriaButton
      aria-label={m.voice_call_end()}
      className="comma-call-control"
      data-kind="hang-up"
      data-testid="voice-call-end"
      onPress={() => void callApi("voiceCall.end", { textOnly: false })}
    >
      <CallFilledIcon aria-hidden className="comma-call-hang-up-icon size-4" />
    </AriaButton>
  );
}

/** Opens a Task the call's work runs as, in the call's workspace, without ending the call; null while it cannot. */
function useOpenCallTask(workspace: string | null): ((taskId: string) => void) | null {
  const navigate = useNavigate();
  const groupId = useProductInboxGroupId(workspace ?? undefined);
  if (!workspace || !groupId) return null;
  return (taskId) =>
    void navigate(
      openTaskTarget({ conversationId: taskId, groupId, workspaceId: workspace })
    );
}

/**
 * Both voices' levels drive the avatar's rings through CSS variables on the surface, set as they come (about 25 a
 * second) without rendering: `--call-agent-level` and `--call-user-level`, 0..1.
 */
function useCallLevels(surface: { current: HTMLElement | null }) {
  const audio = useCallAudio();
  useEffect(() => {
    if (!audio) return undefined;
    return audio.onLevels((levels) => {
      const element = surface.current;
      if (!element) return;
      // Quiet speech lifts, as on the recorder's waveform.
      element.style.setProperty(
        "--call-agent-level",
        meetingWaveformLevel(levels.agent).toFixed(3)
      );
      element.style.setProperty(
        "--call-user-level",
        meetingWaveformLevel(levels.user).toFixed(3)
      );
    });
  }, [audio, surface]);
}

const clamp = (value: number, min: number, max: number) =>
  Math.min(Math.max(value, min), Math.max(min, max));

/**
 * The surface follows the pointer from anywhere but its buttons, and stays inside the window, also when it grows.
 * Each call's surface starts at the top right (a new surface is a new call).
 */
function useCardDrag(
  surface: { current: HTMLElement | null },
  area: () => CallArea | null
) {
  const [offset, setOffset] = useState({ x: 0, y: 0 });
  const current = useRef(offset);
  current.current = offset;
  const grab = useRef<{
    pointer: number;
    startX: number;
    startY: number;
    from: { x: number; y: number };
    min: { x: number; y: number };
    max: { x: number; y: number };
  } | null>(null);
  /** Where the surface may go: its area, around where it would be without the offset. */
  const bounds = useCallback(
    (element: HTMLElement, from: { x: number; y: number }) => {
      const card = element.getBoundingClientRect();
      const view = element.ownerDocument.documentElement;
      const within = area() ?? {
        left: 0,
        top: 0,
        right: view.clientWidth,
        bottom: view.clientHeight,
      };
      const left = card.left - from.x;
      const top = card.top - from.y;
      return {
        min: { x: within.left - left, y: within.top - top },
        max: {
          x: within.right - card.width - left,
          y: within.bottom - card.height - top,
        },
      };
    },
    [area]
  );
  const reclamp = useCallback(() => {
    const element = surface.current;
    if (!element) return;
    const from = current.current;
    const { min, max } = bounds(element, from);
    const next = {
      x: clamp(from.x, min.x, max.x),
      y: clamp(from.y, min.y, max.y),
    };
    if (next.x !== from.x || next.y !== from.y) setOffset(next);
  }, [bounds, surface]);
  return {
    reclamp,
    style: { transform: `translate(${offset.x}px, ${offset.y}px)` },
    handlers: {
      onPointerDown: (event: ReactPointerEvent<HTMLElement>) => {
        const target = event.target as Element;
        if (
          event.button !== 0 ||
          target.closest("button, [role='button'], .comma-call-captions-scroll")
        )
          return;
        grab.current = {
          pointer: event.pointerId,
          startX: event.clientX,
          startY: event.clientY,
          from: offset,
          ...bounds(event.currentTarget, offset),
        };
        // The surface keeps the pointer even when it moves faster than the surface.
        event.currentTarget.setPointerCapture?.(event.pointerId);
      },
      onPointerMove: (event: ReactPointerEvent<HTMLElement>) => {
        const held = grab.current;
        if (!held || held.pointer !== event.pointerId) return;
        setOffset({
          x: clamp(held.from.x + event.clientX - held.startX, held.min.x, held.max.x),
          y: clamp(held.from.y + event.clientY - held.startY, held.min.y, held.max.y),
        });
      },
      onPointerUp: (event: ReactPointerEvent<HTMLElement>) => {
        if (grab.current?.pointer === event.pointerId) grab.current = null;
      },
      onPointerCancel: () => {
        grab.current = null;
      },
    },
  };
}

/** Seconds since `since` (epoch ms), counted each second; null without a start. */
export function useElapsed(since: number | null): number | null {
  const [now, setNow] = useState(() => uiClock.now());
  useEffect(() => {
    if (since === null) return undefined;
    setNow(uiClock.now());
    return uiClock.every(1_000, () => setNow(uiClock.now()));
  }, [since]);
  return since === null ? null : Math.max(0, Math.floor((now - since) / 1_000));
}

const pad = (n: number) => String(n).padStart(2, "0");

export function formatElapsed(seconds: number): string {
  const minutes = Math.floor(seconds / 60);
  return minutes >= 60
    ? `${Math.floor(minutes / 60)}:${pad(minutes % 60)}:${pad(seconds % 60)}`
    : `${pad(minutes)}:${pad(seconds % 60)}`;
}

/** How often the window's audio measures reach the core (which sends them to Salix every 10 s). */
const STATS_EVERY_MS = 5_000;

/**
 * The call's speaker and microphone in this window, and its surface: audio on from Main's start to its stop, muted as
 * the call says, with the devices chosen for calls. Mounted once per main window, so the call keeps its audio and its
 * controls whatever page is shown.
 */
export function DesktopCallAudio({
  containment = null,
}: {
  /** The route area: native browser views beside it paint over the DOM, so the call's surface stays in it. */
  containment?: HTMLElement | null;
} = {}) {
  const enabled = useDesktopCallEnabled();
  const { value: voiceCall } = useTopic(enabled ? { topic: "voiceCall" } : null);
  const call =
    voiceCall && voiceCall.phase !== "idle" && !voiceCall.textOnly ? voiceCall : null;
  const callApi = useCall();
  const coreCall = useRef(callApi);
  coreCall.current = callApi;
  const stopAudioRef = useRef<() => void>(() => undefined);
  const seenEndId = useRef<number | null>(null);
  const muted = call?.muted ?? false;
  const audio = useCallAudio();

  useEffect(() => {
    const lastEnd = voiceCall?.lastEnd;
    if (!enabled || !lastEnd || seenEndId.current === lastEnd.id) return;
    seenEndId.current = lastEnd.id;
    void callApi("voiceCall.dismissEnd", { id: lastEnd.id }).catch(() => undefined);
    if (lastEnd.reason === "billing_unavailable") {
      const title = () =>
        lastEnd.phase === "connected"
          ? liveMessages.voice_call_ended_insufficient_credits()
          : liveMessages.voice_call_insufficient_credits();
      toast.error(title, {
        actions: [
          {
            label: () => liveMessages.chat_add_credits(),
            onPress: () => {
              toast.dismiss("voice-call-billing");
              openUsageBillingSettings("out_of_credits");
            },
          },
        ],
        id: "voice-call-billing",
      });
      return;
    }
    if (lastEnd.reason === "connection_lost")
      toast.error(() => liveMessages.voice_call_connection_lost());
    else if (lastEnd.phase === "calling")
      toast.error(() => liveMessages.voice_call_failed());
  }, [callApi, enabled, voiceCall?.lastEnd]);

  useEffect(() => {
    if (!enabled) return undefined;
    const bridge = getNativeBridge();
    if (bridge.platform !== "electron") return undefined;
    let current: CallAudio | null = null;
    const stop = () => {
      current?.stop();
      current = null;
      callSession.setAudio(null);
    };
    stopAudioRef.current = stop;
    const unsubscribe = bridge.voiceCall.onAudio((event) => {
      switch (event.kind) {
        case "start": {
          stop();
          let reported = 0;
          const next = new CallAudio({
            microphone: (pcm) =>
              void bridge.voiceCall.microphone(pcm).catch(() => undefined),
            played: (name) =>
              void bridge.voiceCall.played({ name }).catch(() => undefined),
            deviceGone: (kind) => callSession.forget(kind),
            stats: (stats: CallAudioStats) => {
              const now = uiClock.now();
              if (now - reported < STATS_EVERY_MS) return;
              reported = now;
              void coreCall
                .current("voiceCall.reportAudio", stats)
                .catch(() => undefined);
            },
          });
          current = next;
          callSession.setAudio(next);
          void next.start(callSession.devices()).catch(() => {
            // No microphone (refused or missing): the call cannot be heard, so it ends (never a text-only QCC call).
            if (current === next)
              void coreCall
                .current("voiceCall.end", { textOnly: false })
                .catch(() => undefined);
          });
          return;
        }
        case "audio":
          current?.play(event.pcm);
          return;
        case "mark":
          current?.mark(event.name);
          return;
        case "clear":
          current?.clear();
          return;
        case "stop":
          stop();
          return;
      }
    });
    return () => {
      stopAudioRef.current = () => undefined;
      unsubscribe();
      stop();
      // The window is gone: with no surface and no audio left, the voice call itself ends (never a text-only QCC call).
      void coreCall
        .current("voiceCall.end", { textOnly: false })
        .catch(() => undefined);
    };
  }, [enabled]);

  useEffect(() => {
    if (!call) stopAudioRef.current();
  }, [call]);

  useEffect(() => {
    audio?.setMuted(muted);
  }, [audio, muted]);

  return enabled ? <CallFloat containment={containment} /> : null;
}
