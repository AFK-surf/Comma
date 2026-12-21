import { formatDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Fragment, useState, type ReactNode } from "react";
import { MenuTrigger } from "react-aria-components";
import { uiClock } from "../../clock";
import { Button } from "../Button";
import {
  ArrowUpRightIcon,
  ChevronDownSmallIcon,
  CloudIcon,
  ExclamationTriangleIcon,
  LoadingCircleIcon,
} from "../icons";
import { Menu, MenuItem, MenuPopover } from "../menu";
import { ScrollArea } from "../scroll-area";
import { cx } from "../utils";
import { openableUrl, ProactiveDraftMarkdown } from "./ProactiveDraftMarkdown";
import {
  LocalCliRuntimeIcon,
  localCliRuntimeName,
  type LocalCliRuntime,
} from "./localCliRuntime";

/** A source the draft was written from, as the preview endpoint lists it. */
export interface ProactiveDraftSource {
  sourceId: string;
  /** The connector it came through: `slack`, `github`, `linear`, `notion`, `drive`, … */
  toolkit: string;
  label: string;
  url: string;
  /** `unread`: the source could not be read in full, and the draft says so. */
  readStatus: "verified" | "unread";
}

export type ProactiveDraftImageMime = "image/png" | "image/jpeg" | "image/webp";

export interface ProactiveDraftContentBase {
  title: string;
  bodyMarkdown: string;
  /** When the discussion was read for this version (ms since 1970). */
  snapshotAtMs: number;
  /** Read access was confirmed but the latest content could not be: this is a snapshot. */
  staleUnverified: boolean;
  /** The discussion moved on since this version; it is rewritten only when asked. */
  discussionUpdated: boolean;
  contributingSources: readonly ProactiveDraftSource[];
}

/** The draft as the preview shows it: what the person reads, never swapped while they read it. */
export type ProactiveDraftContent =
  | (ProactiveDraftContentBase & {
      artifactKind?: "prd" | undefined;
    })
  | (ProactiveDraftContentBase & {
      artifactKind: "image";
      artifactMime: ProactiveDraftImageMime;
      imageBase64: string;
    })
  | (ProactiveDraftContentBase & {
      artifactKind: "demo";
      artifactMime: "text/html";
      demoHtml: string;
    });

/** Where the Task runs: Comma's cloud sandbox, or a coding tool on this Mac after its own confirmation. */
export type ProactiveDraftTaskTarget =
  | { kind: "sandbox" }
  | { kind: "station"; runtime: LocalCliRuntime };

/** The draft action on its way: its own button turns, the others wait for it. */
export type ProactiveDraftAction = "convert" | "save" | "discard";

/** The tool and folder a Task on this Mac runs with, remembered from the last confirmation. */
export interface ProactiveDraftLocalChoice {
  runtime: LocalCliRuntime;
  targetDir: string;
}

export type ProactiveDraftPreviewState =
  | { status: "loading" }
  | {
      status: "open";
      draft: ProactiveDraftContent;
      busy?: ProactiveDraftAction | undefined;
      /** Why the last action did not go through, in one line above the actions. */
      actionError?: string | undefined;
    }
  /** Access to a source could not be checked just now (fail-closed, retryable). */
  | { status: "permission-unverifiable"; retrying?: boolean | undefined }
  /** Expired, discarded elsewhere, used, or no longer readable. */
  | { status: "unavailable" };

export interface ProactiveDraftPreviewProps {
  state: ProactiveDraftPreviewState;
  /** Coding tools turned on for this Mac (Settings › Devices › This Mac). */
  localRuntimes?: readonly LocalCliRuntime[];
  /**
   * The tool and folder remembered from the last confirmation, shown as where a Task runs
   * by default while its tool can run here. Whether it runs without asking is Main's call.
   */
  localChoice?: ProactiveDraftLocalChoice | undefined;
  /** Opens a source's address, called only when the person presses it. */
  onOpenSource: (url: string) => void;
  onConvertToTask: (target: ProactiveDraftTaskTarget) => void;
  onSaveLocal: () => void;
  /** Discards the draft; Main closes the window, and the draft's row offers the undo. */
  onDismiss: () => void;
  onRetry?: () => void;
  /** Asks again which tool and folder a Task on this Mac runs with (the confirmation). */
  onChangeLocalChoice?: () => void;
  /** Renders an interactive HTML demo inside the preview frame (injected by the host app). */
  renderDemo?: ((demoHtml: string, title: string) => ReactNode) | undefined;
  className?: string;
}

const spinner = <LoadingCircleIcon className="motion-safe:animate-spin" />;
/** A button whose action is on its way: it spins where its icon is and takes no press. */
const pending = { iconLeading: spinner, isPending: true } as const;

/**
 * The memory-only preview of a drafted PRD (REQ-R-02/03/04), as a plain document: its
 * title, one quiet line of where it came from, and the draft. Only when the discussion
 * moved on or its latest could not be confirmed does one light line above it say so.
 * Below: discard it (closing does too), choose where a Task runs, save it as `prd.md`,
 * or convert it. Nothing here reaches the network: a remote image is a line of words
 * and a source opens only when pressed.
 */
export function ProactiveDraftPreview({
  state,
  localRuntimes = [],
  localChoice,
  onOpenSource,
  onConvertToTask,
  onSaveLocal,
  onDismiss,
  onRetry,
  onChangeLocalChoice,
  renderDemo,
  className,
}: ProactiveDraftPreviewProps) {
  const m = useCommaMessages();
  const label =
    state.status === "open" && state.draft.artifactKind === "image"
      ? m.ui_proactive_draft_image_label()
      : state.status === "open" && state.draft.artifactKind === "demo"
        ? m.ui_proactive_draft_demo_label()
        : m.ui_proactive_draft_label();
  return (
    <section
      aria-label={label}
      className={cx("comma-draft-preview", className)}
      data-slot="proactive-draft-preview"
      data-state={state.status}
      {...(state.status === "open"
        ? { "data-artifact-kind": state.draft.artifactKind ?? "prd" }
        : {})}
    >
      {state.status === "open" ? (
        <OpenDraft
          state={state}
          localRuntimes={localRuntimes}
          localChoice={localChoice}
          onOpenSource={onOpenSource}
          onConvertToTask={onConvertToTask}
          onSaveLocal={onSaveLocal}
          onDismiss={onDismiss}
          {...(onChangeLocalChoice ? { onChangeLocalChoice } : {})}
          {...(renderDemo ? { renderDemo } : {})}
        />
      ) : state.status === "permission-unverifiable" ? (
        <Notice
          title={m.ui_proactive_draft_permission_title()}
          detail={m.ui_proactive_draft_permission_detail()}
          action={
            onRetry ? (
              <Button
                hierarchy="secondary-gray"
                size="medium"
                {...(state.retrying ? pending : {})}
                onPress={onRetry}
              >
                {m.ui_proactive_draft_retry()}
              </Button>
            ) : null
          }
        />
      ) : state.status === "unavailable" ? (
        <Notice
          title={m.ui_proactive_draft_unavailable_title()}
          detail={m.ui_proactive_draft_unavailable_detail()}
        />
      ) : (
        <Notice
          icon={<LoadingCircleIcon className="motion-safe:animate-spin" />}
          title={m.ui_proactive_draft_loading()}
          busy
        />
      )}
    </section>
  );
}

/** When the version was read: the time today, the date and time on another day. */
function snapshotTime(snapshotAtMs: number, locale: ReturnType<typeof useCommaLocale>) {
  const snapshot = new Date(snapshotAtMs);
  const now = new Date(uiClock.now());
  const today = snapshot.toDateString() === now.toDateString();
  return formatDate(snapshotAtMs, locale, {
    ...(today ? {} : { month: "short", day: "numeric" }),
    hour: "numeric",
    minute: "2-digit",
  });
}

function OpenDraft({
  state,
  localRuntimes,
  localChoice,
  onOpenSource,
  onConvertToTask,
  onSaveLocal,
  onDismiss,
  onChangeLocalChoice,
  renderDemo,
}: {
  state: Extract<ProactiveDraftPreviewState, { status: "open" }>;
  localRuntimes: readonly LocalCliRuntime[];
  localChoice: ProactiveDraftLocalChoice | undefined;
  onOpenSource: (url: string) => void;
  onConvertToTask: (target: ProactiveDraftTaskTarget) => void;
  onSaveLocal: () => void;
  onDismiss: () => void;
  onChangeLocalChoice?: () => void;
  renderDemo?: (demoHtml: string, title: string) => ReactNode;
}) {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const { draft, busy, actionError } = state;
  const waiting = busy !== undefined;
  // The remembered tool, while it is on, is where a Task runs unless another is picked.
  const remembered =
    localChoice && localRuntimes.includes(localChoice.runtime)
      ? localChoice
      : undefined;
  const [chosen, setChosen] = useState<ProactiveDraftTaskTarget>();
  const preferred: ProactiveDraftTaskTarget = remembered
    ? { kind: "station", runtime: remembered.runtime }
    : { kind: "sandbox" };
  // A tool turned off since it was chosen falls back to the default.
  const target: ProactiveDraftTaskTarget =
    chosen && !(chosen.kind === "station" && !localRuntimes.includes(chosen.runtime))
      ? chosen
      : preferred;
  const offered = Array.from(new Set(localRuntimes));
  // The action on its way turns in its own button, which keeps its look and takes no
  // second press; the others wait for it.
  const pressable = (action: ProactiveDraftAction) =>
    busy === action ? pending : { disabled: waiting };

  const hint = draft.discussionUpdated || draft.staleUnverified;

  return (
    <>
      {hint ? (
        <output className="comma-draft-preview__hint">
          <span className="comma-draft-preview__column comma-draft-preview__hint-row">
            <span className="comma-draft-preview__hint-text">
              <span className="comma-draft-preview__hint-title">
                {draft.discussionUpdated
                  ? m.ui_proactive_draft_hint_updated()
                  : m.ui_proactive_draft_stale_title()}
              </span>
              {draft.staleUnverified ? (
                <span className="comma-draft-preview__hint-detail">
                  {m.ui_proactive_draft_stale_detail({
                    time: snapshotTime(draft.snapshotAtMs, locale),
                  })}
                </span>
              ) : null}
            </span>
          </span>
        </output>
      ) : null}
      <ScrollArea
        className="comma-draft-preview__scroll"
        edgeEffect="mask"
        scrollbarVisibility="scroll"
      >
        <article className="comma-draft-preview__column comma-draft-preview__document">
          <h1 className="comma-draft-preview__title">{draft.title}</h1>
          {draft.contributingSources.length ? (
            <p
              className="comma-draft-preview__sources"
              aria-label={m.ui_proactive_draft_sources()}
            >
              {draft.contributingSources.map((source, index) => (
                <Fragment key={source.sourceId || source.url}>
                  {index > 0 ? (
                    <span
                      aria-hidden="true"
                      className="comma-draft-preview__source-gap"
                    >
                      ·
                    </span>
                  ) : null}
                  <SourceLink source={source} onOpenSource={onOpenSource} />
                </Fragment>
              ))}
            </p>
          ) : null}
          {draft.artifactKind === "image" || draft.artifactKind === "demo" ? (
            <figure className="comma-draft-preview__image-stage">
              <div className="comma-draft-preview__image-frame">
                {draft.artifactKind === "image" ? (
                  <img
                    src={`data:${draft.artifactMime};base64,${draft.imageBase64}`}
                    alt={draft.title}
                    className="comma-draft-preview__image"
                    draggable={false}
                  />
                ) : (
                  <div className="comma-draft-preview__demo-viewport">
                    {renderDemo?.(draft.demoHtml, draft.title)}
                  </div>
                )}
              </div>
              {draft.bodyMarkdown.trim() ? (
                <figcaption className="comma-draft-preview__caption">
                  <ProactiveDraftMarkdown
                    markdown={draft.bodyMarkdown}
                    title={draft.title}
                    onOpenSource={onOpenSource}
                  />
                </figcaption>
              ) : null}
            </figure>
          ) : (
            <ProactiveDraftMarkdown
              markdown={draft.bodyMarkdown}
              title={draft.title}
              onOpenSource={onOpenSource}
            />
          )}
        </article>
      </ScrollArea>
      <footer className="comma-draft-preview__actions">
        {actionError ? (
          <p
            className="comma-draft-preview__column comma-draft-preview__action-error"
            role="alert"
          >
            <span
              aria-hidden="true"
              className="comma-draft-preview__mark comma-icon-slot"
            >
              <ExclamationTriangleIcon />
            </span>
            {actionError}
          </p>
        ) : null}
        <div className="comma-draft-preview__column comma-draft-preview__action-grid">
          <span className="comma-draft-preview__discard-group">
            <Button
              hierarchy="tertiary-gray"
              size="medium"
              className="comma-draft-preview__discard"
              {...pressable("discard")}
              onPress={onDismiss}
            >
              {m.ui_proactive_draft_discard()}
            </Button>
            <span className="comma-draft-preview__closing">
              {m.ui_proactive_draft_closing()}
            </span>
          </span>
          {/* Where the Task runs, only when there is a choice: no tool on this Mac, only the cloud. */}
          {offered.length > 0 ? (
            <MenuTrigger>
              <Button
                hierarchy="tertiary-gray"
                size="medium"
                className="comma-draft-preview__target"
                aria-label={`${m.ui_proactive_draft_where()}: ${targetLabel(target, m)}`}
                iconTrailing={<ChevronDownSmallIcon />}
                disabled={waiting}
              >
                {targetLabel(target, m)}
              </Button>
              <MenuPopover placement="top end">
                {/* As wide as its longest row ("DeepSeek on this Mac", "Asks first"), never narrower than a menu. */}
                <Menu
                  className="w-fit min-w-60"
                  aria-label={m.ui_proactive_draft_where()}
                  onAction={(key) => {
                    if (key === "sandbox") setChosen({ kind: "sandbox" });
                    else if (key === "change") onChangeLocalChoice?.();
                    else if (key === "remembered" && remembered)
                      setChosen({ kind: "station", runtime: remembered.runtime });
                    else if (offered.includes(key as LocalCliRuntime))
                      setChosen({ kind: "station", runtime: key as LocalCliRuntime });
                  }}
                >
                  <MenuItem
                    id="sandbox"
                    icon={<CloudIcon />}
                    {...(remembered
                      ? {}
                      : { note: m.ui_proactive_draft_sandbox_note() })}
                    selected={target.kind === "sandbox"}
                    selectionIndicator="check"
                  >
                    {m.ui_proactive_draft_sandbox()}
                  </MenuItem>
                  {remembered ? (
                    <MenuItem
                      id="remembered"
                      icon={<LocalCliRuntimeIcon runtime={remembered.runtime} />}
                      note={folderName(remembered.targetDir)}
                      selected={target.kind === "station"}
                      selectionIndicator="check"
                    >
                      {localCliRuntimeName(remembered.runtime)}
                    </MenuItem>
                  ) : null}
                  {remembered && onChangeLocalChoice ? (
                    // Its words start where every other row's do: past the check's and a mark's place.
                    <MenuItem id="change" icon={<span />} selectionIndicator="check">
                      {m.ui_proactive_draft_change_local()}
                    </MenuItem>
                  ) : null}
                  {(remembered ? [] : offered).map((runtime) => (
                    <MenuItem
                      key={runtime}
                      id={runtime}
                      icon={<LocalCliRuntimeIcon runtime={runtime} />}
                      note={m.ui_proactive_draft_on_mac_note()}
                      selected={target.kind === "station" && target.runtime === runtime}
                      selectionIndicator="check"
                    >
                      {m.ui_proactive_draft_on_mac({
                        runtime: localCliRuntimeName(runtime),
                      })}
                    </MenuItem>
                  ))}
                </Menu>
              </MenuPopover>
            </MenuTrigger>
          ) : null}
          <Button
            hierarchy="secondary-gray"
            size="medium"
            className="comma-draft-preview__save"
            {...pressable("save")}
            onPress={onSaveLocal}
          >
            {m.ui_proactive_draft_save()}
          </Button>
          <Button
            hierarchy="primary"
            size="medium"
            className="comma-draft-preview__convert"
            {...pressable("convert")}
            onPress={() => onConvertToTask(target)}
          >
            {m.ui_proactive_draft_convert()}
          </Button>
        </div>
      </footer>
    </>
  );
}

function targetLabel(
  target: ProactiveDraftTaskTarget,
  m: ReturnType<typeof useCommaMessages>
): string {
  return target.kind === "sandbox"
    ? m.ui_proactive_draft_sandbox()
    : m.ui_proactive_draft_this_mac({ runtime: localCliRuntimeName(target.runtime) });
}

/** A folder under the home folder, as `~/…`. */
export function shortFolder(path: string): string {
  return path.replace(/^\/Users\/[^/]+(?=\/|$)/, "~");
}

/** A folder's own name, the part that tells folders apart in a short line. */
function folderName(path: string): string {
  return path.replace(/\/+$/, "").split("/").pop() || path;
}

/** A source as a quiet link: it opens where it lives when pressed, and says when it was not read in full. */
function SourceLink({
  source,
  onOpenSource,
}: {
  source: ProactiveDraftSource;
  onOpenSource: (url: string) => void;
}) {
  const m = useCommaMessages();
  const url = openableUrl(source.url);
  const unread = source.readStatus === "unread";
  const content = (
    <>
      <span className="comma-draft-preview__source-label">{source.label}</span>
      {unread ? (
        <span className="comma-draft-preview__source-note">
          {m.ui_proactive_draft_source_unread_note()}
        </span>
      ) : null}
      {url ? (
        <ArrowUpRightIcon
          aria-hidden="true"
          className="comma-draft-preview__source-arrow"
        />
      ) : null}
    </>
  );
  return url ? (
    <button
      type="button"
      className="comma-draft-preview__source"
      data-read={source.readStatus}
      title={url}
      aria-label={
        unread
          ? m.ui_proactive_draft_open_source_unread({ label: source.label })
          : m.ui_proactive_draft_open_source({ label: source.label })
      }
      onClick={() => onOpenSource(url)}
    >
      {content}
    </button>
  ) : (
    <span className="comma-draft-preview__source" data-read={source.readStatus}>
      {content}
    </span>
  );
}

/** The preview's whole body when there is no draft to read. */
function Notice({
  icon,
  title,
  detail,
  action,
  busy = false,
}: {
  icon?: ReactNode;
  title: string;
  detail?: string;
  action?: ReactNode;
  busy?: boolean;
}) {
  return (
    <output className="comma-draft-preview__notice" aria-busy={busy || undefined}>
      {icon ? (
        <span
          aria-hidden="true"
          className="comma-draft-preview__notice-icon comma-icon-slot"
        >
          {icon}
        </span>
      ) : null}
      <span className="comma-draft-preview__notice-title">{title}</span>
      {detail ? (
        <span className="comma-draft-preview__notice-detail">{detail}</span>
      ) : null}
      {action ? (
        <span className="comma-draft-preview__notice-action">{action}</span>
      ) : null}
    </output>
  );
}
