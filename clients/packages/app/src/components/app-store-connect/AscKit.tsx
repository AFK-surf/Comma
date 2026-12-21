// The pieces every App Store Connect view is made of, on one grid and three surfaces (asc.css):
//
// - The canvas is one step under the sidebar's ground. Views stand on it as cards (`AscCard`, `AscSurface`): one step raised, with a
//   hairline edge, lit one step above the canvas in dark. Inside a card, what is set apart for reading or copying
//   sits in a well (`AscWell`): a flat fill one step down, with no edge. Nothing is boxed twice.
// - One content edge: a card's outer edge sits `--spacing-lg` in from the sidebar's sides, its text one more step in;
//   a section's title and footnote start where the card's text starts.
// - A list is a card of rows with a hairline between two rows, starting where their text starts. Rows are 44 px at
//   least; a row the reader presses fills edge to edge on hover. Its leading icon, its lines and its trailing parts (a
//   state, a count, a chevron) share one centre line; only a block of long text (a review, a failure's trace) sits on
//   its first line instead.
// - Facts that are not one sentence (the groups a build is in, a password that is set) are quiet tags
//   (`AscTag`), never words run together.
// - Colour is for state only: green done or live, amber needs the person, red failed; the rest is ink and grey. The
//   main action is ink (`primary-gray`), a destructive one red.
// - Every change asks first (`useAscConfirm`), shows at once, and goes back if App Store Connect refuses it.
// - What stands instead of a view's content (it is being read, nobody is signed in, the read failed) stands in the
//   middle of the place that content fills (`AscLoading`, `AscStateMessage`), never at its top.
import { useCall } from "@comma/core-client";
import type { AscApp, AscViewName } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { Badge, type BadgeColor } from "@comma/ui/components/Badge";
import { Button } from "@comma/ui/components/Button";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  CheckIcon,
  ChevronDownSmallIcon,
  CopyIcon,
  ExclamationTriangleIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { PageLoading } from "@comma/ui/components/PageLoading";
import { AppStoreConnectProviderLogo } from "@comma/ui/components/provider-brand-logos";
import { toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import { cx } from "@comma/ui/components/utils";
import {
  createContext,
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { nativePlatformClipboard } from "../../nativePlatformActions";
import { AscAppIcon } from "./AscAppIcon";
import { ascStateLabel, ascStateTone, type AscTone } from "./ascViews";

export function AscSection({
  title,
  action,
  footnote,
  children,
}: {
  title: ReactNode;
  action?: ReactNode;
  footnote?: ReactNode;
  children: ReactNode;
}) {
  return (
    <section className="flex flex-col gap-md">
      <div className="flex h-6 items-center justify-between gap-md px-lg">
        <h3 className="m-0 truncate text-sm font-semibold text-primary">{title}</h3>
        {action ? (
          <div className="-mr-sm flex shrink-0 items-center">{action}</div>
        ) : null}
      </div>
      {children}
      {footnote ? (
        <p className="m-0 text-pretty px-lg text-xs text-quaternary">{footnote}</p>
      ) : null}
    </section>
  );
}

/**
 * A list as one card: rows with a hairline between two of them, starting where their text starts, never above the
 * first or under the last.
 */
export function AscCard({
  children,
  className,
}: {
  children: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cx(
        "comma-asc-card comma-asc-group flex flex-col overflow-hidden",
        className
      )}
    >
      {children}
    </div>
  );
}

/**
 * A card that holds one thing (a link to share, a figure, a step), its content one step in from its edge. `hero`: the
 * one card a view leads with, a step higher than the rest.
 */
export function AscSurface({
  children,
  className,
  hero = false,
}: {
  children: ReactNode;
  className?: string;
  hero?: boolean;
}) {
  return (
    <div className={cx("comma-asc-card p-lg", hero && "comma-asc-hero", className)}>
      {children}
    </div>
  );
}

/** Set into what holds it, with no edge: a link to copy, a note to read, a value to check. */
export function AscWell({
  children,
  className,
}: {
  children: ReactNode;
  className?: string;
}) {
  return <div className={cx("comma-asc-well", className)}>{children}</div>;
}

/** A fact beside a name that is not part of a sentence (a group, a kind, "Password set"): a quiet tag. */
export function AscTag({
  children,
  tone = "neutral",
  className,
}: {
  children: ReactNode;
  /** `attention`: something the person has to add; `error`: something that failed. */
  tone?: "neutral" | "attention" | "error";
  className?: string;
}) {
  return (
    <span
      className={cx(
        "inline-flex h-5 min-w-0 max-w-full shrink-0 items-center gap-xs rounded-sm px-sm text-xs font-medium",
        tone === "attention"
          ? "bg-[color:var(--comma-badge-warning-bg)] text-utility-warning-700"
          : tone === "error"
            ? "bg-[color:var(--comma-badge-error-bg)] text-utility-error-700"
            : "comma-asc-tag text-secondary",
        className
      )}
    >
      {typeof children === "string" ? (
        <span className="truncate">{children}</span>
      ) : (
        children
      )}
    </span>
  );
}

/** Several tags in a row, wrapping when the sidebar is narrow. */
export function AscTags({
  children,
  className,
}: {
  children: ReactNode;
  className?: string;
}) {
  return (
    <span className={cx("flex min-w-0 flex-wrap items-center gap-xs", className)}>
      {children}
    </span>
  );
}

/** A row's trailing part, one first line tall. */
export function AscTrail({ children }: { children: ReactNode }) {
  return (
    <div className="flex h-5 shrink-0 items-center gap-sm text-sm text-secondary">
      {children}
    </div>
  );
}

/** A row of a list card: what it is, a line about it, and what it is in at its end. */
export function AscRow({
  title,
  subtitle,
  trailing,
  leading,
  className,
}: {
  title: ReactNode;
  subtitle?: ReactNode;
  trailing?: ReactNode;
  leading?: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cx("flex min-h-11 min-w-0 items-center gap-lg px-lg py-md", className)}
    >
      {leading ? <div className="flex shrink-0 items-center">{leading}</div> : null}
      <div className="flex min-w-0 flex-1 flex-col gap-xxs">
        <div className="min-w-0 truncate text-sm font-medium text-primary">{title}</div>
        {subtitle ? (
          <div className="min-w-0 text-xs text-tertiary">{subtitle}</div>
        ) : null}
      </div>
      {trailing ? <AscTrail>{trailing}</AscTrail> : null}
    </div>
  );
}

/** How a row of a list card that the reader presses looks: it fills edge to edge on hover, focus and press. */
export const ascPressRow =
  "comma-asc-pressable comma-asc-row-press flex w-full min-w-0 gap-lg px-lg py-md text-left outline-none [--comma-asc-press-scale:1]";

/** A label and its value on one line of a card, the value at the end in figures of one width. */
export function AscField({ label, value }: { label: ReactNode; value: ReactNode }) {
  return (
    <div className="flex min-h-11 min-w-0 items-center justify-between gap-lg px-lg py-md text-sm">
      <span className="shrink-0 text-tertiary">{label}</span>
      <span className="flex min-w-0 items-center justify-end truncate text-right text-primary tabular-nums">
        {value}
      </span>
    </div>
  );
}

// Colour only for state: green done or live, amber needs the person, red failed. What is under way stays grey: it
// asks nothing yet.
const toneColor: Record<AscTone, BadgeColor> = {
  success: "success",
  progress: "gray",
  attention: "warning",
  neutral: "gray",
};

/**
 * A state the server sent, in words, coloured by what it asks of the person: green done or live, amber needs the
 * person, grey under way or neither. Every view colours states this way.
 */
export function AscState({ state }: { state: string | null | undefined }) {
  const messages = useCommaMessages();
  return (
    <Badge color={toneColor[ascStateTone(state)]} size="sm">
      {ascStateLabel(state, messages)}
    </Badge>
  );
}

/** A note on the canvas (how to add more, why a list is short): a well, quiet text. */
export function AscNotice({ children }: { children: ReactNode }) {
  return (
    <div className="comma-asc-well rounded-xl px-lg py-md text-sm text-secondary">
      {children}
    </div>
  );
}

/**
 * Something the person has to do before the rest can go (a phone number Apple asks for), inside the card it holds
 * up: an amber wash, the sentence, and the action that settles it at its end, on the sentence's first line.
 */
export function AscAlert({
  children,
  action,
}: {
  children: ReactNode;
  action?: ReactNode;
}) {
  return (
    <div className="flex min-w-0 items-start gap-sm rounded-md bg-[color:var(--comma-badge-warning-bg)] px-md py-sm text-sm text-utility-warning-700">
      <span className="flex h-5 shrink-0 items-center">
        <ExclamationTriangleIcon aria-hidden className="size-4" />
      </span>
      <div className="min-w-0 flex-1 text-pretty">{children}</div>
      {action ? (
        <div className="-my-xxs flex shrink-0 items-center">{action}</div>
      ) : null}
    </div>
  );
}

/**
 * A quiet action in words, in the colour of what holds it (an alert, a section's title row): no fill until hovered,
 * so a card's one ink button stays its only loud thing.
 */
export function AscTextAction({
  children,
  onPress,
  label,
  className,
}: {
  children: ReactNode;
  onPress: () => void;
  /** Its accessible name, when the words it shows are shorter than what it does. */
  label?: string;
  className?: string;
}) {
  return (
    <AriaButton
      {...(label ? { "aria-label": label } : {})}
      className={cx(
        "comma-asc-pressable inline-flex h-6 shrink-0 items-center gap-xs rounded-sm px-sm text-xs font-medium outline-none",
        "hover:bg-[color:color-mix(in_oklab,currentColor_9%,transparent)] data-[pressed]:bg-[color:color-mix(in_oklab,currentColor_12%,transparent)]",
        "focus-visible:shadow-focus-gray",
        className
      )}
      onPress={onPress}
    >
      {children}
    </AriaButton>
  );
}

/**
 * Holds its children at their height and glides to a new one when what they show changes size (a note made
 * shorter), instead of jumping; the first height is taken as it is.
 */
export function AscAutoHeight({ children }: { children: ReactNode }) {
  const inner = useRef<HTMLDivElement | null>(null);
  const [height, setHeight] = useState<number | null>(null);
  const measured = useRef(false);
  useLayoutEffect(() => {
    const element = inner.current;
    if (!element) return;
    const measure = () => setHeight(element.getBoundingClientRect().height);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, []);
  useEffect(() => {
    if (height !== null) measured.current = true;
  }, [height]);
  return (
    <div
      className={cx("overflow-hidden", measured.current && "comma-asc-height")}
      style={height === null ? undefined : { height }}
    >
      <div ref={inner}>{children}</div>
    </div>
  );
}

export type AscConfirmRequest = {
  /** A fixed, short action ("Submit for review"): what it acts on goes in `subject`, never here. */
  title: string;
  description: string;
  /**
   * What the change acts on, for the person to check before they confirm: an app and version, a build, a review.
   * It stands at the top of the dialog's body, apart from the title, however long it is.
   */
  subject?: { label: string; value: string; detail?: string | undefined };
  confirmLabel: string;
  destructive?: boolean;
  /** A text the person writes first (a note, an email, a reply): its value goes into `body`. */
  input?: {
    label: string;
    field: string;
    initial?: string;
    multiline?: boolean;
    type?: "email" | "text";
    placeholder?: string;
  };
  /** One of a few choices (a tester group): its id goes into `body`, as a list when `list`. */
  choice?: {
    label: string;
    field: string;
    items: { id: string; label: string }[];
    initial: string;
    list?: boolean;
  };
  view: AscViewName;
  op: string;
  body: Record<string, unknown>;
  done: string;
};

/**
 * Every change made from a view asks first: the dialog says what will change, and only its confirm button sends it
 * (`asc.act`). The view shows the change at once; a refusal puts it back and says so.
 */
export function useAscConfirm(workspace: string) {
  const call = useCall();
  const messages = useCommaMessages();
  const [request, setRequest] = useState<AscConfirmRequest | null>(null);
  const [value, setValue] = useState("");
  const [choice, setChoice] = useState("");
  const close = () => setRequest(null);
  // What the person writes takes the keyboard as the dialog opens, once its own focus has settled on it.
  const fields = useRef<HTMLDivElement | null>(null);
  useEffect(() => {
    if (!request?.input) return;
    return uiClock.frame(() =>
      fields.current?.querySelector<HTMLElement>("textarea, input")?.focus()
    );
  }, [request]);
  const ready = !request?.input || value.trim().length > 0;
  const confirm = () => {
    if (!request || !ready) return;
    const sent = request;
    const body = {
      ...sent.body,
      ...(sent.input ? { [sent.input.field]: value.trim() } : {}),
      ...(sent.choice
        ? { [sent.choice.field]: sent.choice.list ? [choice] : choice }
        : {}),
    };
    close();
    call("asc.act", { workspace, view: sent.view, op: sent.op, body }).then(
      () => toast.success(sent.done),
      () => toast.error(messages.asc_action_reverted())
    );
  };
  const dialog = request ? (
    <Dialog
      isOpen
      onOpenChange={(open) => {
        if (!open) close();
      }}
      title={request.title}
      description={request.description}
      actions={[
        {
          label: messages.asc_cancel(),
          hierarchy: "secondary-gray",
          keycap: false,
          onPress: close,
        },
        {
          label: request.confirmLabel,
          hierarchy: request.destructive ? "destructive" : "primary-gray",
          keycap: false,
          disabled: !ready,
          onPress: confirm,
        },
      ]}
    >
      {request.subject ? <AscConfirmSubject {...request.subject} /> : null}
      {request.input || request.choice ? (
        <div className="flex flex-col gap-lg" ref={fields}>
          {request.choice ? (
            <Dropdown
              items={request.choice.items}
              label={request.choice.label}
              onChange={setChoice}
              size="sm"
              value={choice}
            />
          ) : null}
          {request.input?.multiline ? (
            <label className="flex flex-col gap-sm">
              <span className="text-sm font-medium text-secondary">
                {request.input.label}
              </span>
              <textarea
                className={cx(
                  "min-h-28 w-full resize-none rounded-md border border-primary bg-primary px-md py-sm",
                  "text-sm text-primary outline-none placeholder:text-placeholder",
                  "focus:border-brand focus:shadow-focus-brand-shadow-xs"
                )}
                onChange={(event) => setValue(event.target.value)}
                onFocus={(event) => {
                  // The text it holds is kept: the caret goes after it, to add to it.
                  const end = event.target.value.length;
                  event.target.setSelectionRange(end, end);
                }}
                onKeyDown={(event) => {
                  if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
                    event.preventDefault();
                    confirm();
                  }
                }}
                {...(request.input.placeholder
                  ? { placeholder: request.input.placeholder }
                  : {})}
                value={value}
              />
            </label>
          ) : request.input ? (
            <InputField
              className="w-full"
              label={request.input.label}
              onChange={(event) => setValue(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter" && !event.nativeEvent.isComposing) {
                  event.preventDefault();
                  confirm();
                }
              }}
              {...(request.input.placeholder
                ? { placeholder: request.input.placeholder }
                : {})}
              type={request.input.type ?? "text"}
              value={value}
            />
          ) : null}
        </div>
      ) : null}
    </Dialog>
  ) : null;
  const ask = (next: AscConfirmRequest) => {
    setValue(next.input?.initial ?? "");
    setChoice(next.choice?.initial ?? "");
    setRequest(next);
  };
  return { ask, dialog };
}

/**
 * What a change acts on, set apart for checking in a well: what it is, then the value at full size (a version, a
 * build, a reviewer) and what it belongs to or says (the app, a review's text) under it. The dialog's corner is
 * 12 px on 16 px of padding, so the well takes the smallest step that keeps the two curves from fighting.
 */
export function AscConfirmSubject({
  label,
  value,
  detail,
}: {
  label: string;
  value: string;
  detail?: string | undefined;
}) {
  return (
    <div
      className="comma-asc-well flex min-w-0 flex-col gap-xxs rounded-sm px-lg py-md"
      data-testid="asc-confirm-subject"
    >
      <span className="text-xs text-tertiary">{label}</span>
      <span className="min-w-0 break-words text-md font-semibold text-primary tabular-nums">
        {value}
      </span>
      {detail ? (
        <span className="line-clamp-4 min-w-0 whitespace-pre-line break-words text-sm text-secondary">
          {detail}
        </span>
      ) : null}
    </div>
  );
}

/**
 * Hands a piece of App Store Connect work to the agent: the text goes into the composer of the chat beside the
 * sidebar and waits there; nothing is sent until the person sends it. Undefined where no chat can take it (the
 * global browser), and then no "Ask agent" shows.
 */
export type AscHandOff = (text: string) => Promise<void>;
export const AscHandOffContext = createContext<AscHandOff | undefined>(undefined);

/** The name of the app a view shows, for what it hands to the agent. */
export const AscAppNameContext = createContext("");

/** Puts `text` in the chat's composer and says where it went; a failure says so instead. */
export function useAscHandOff() {
  const handOff = useContext(AscHandOffContext);
  const messages = useCommaMessages();
  if (!handOff) return undefined;
  return (text: string) =>
    handOff(text).then(
      () => toast.success(messages.asc_agent_drafted()),
      () => toast.error(messages.asc_agent_draft_failed())
    );
}

/** The instruction that hands one item to the agent: which app, which part of App Store Connect, and what is wrong. */
export function ascAgentPrompt(
  messages: ReturnType<typeof useCommaMessages>,
  { app, view, issue }: { app: string; view: string; issue: string }
): string {
  return messages.asc_agent_prompt({ app, view, issue });
}

/**
 * Hands what needs the person to Comma, the agent of the chat beside the sidebar: a quiet action in words, in the
 * colour of what holds it, never a button of its own on every row. Shown only where a chat can take it.
 */
export function AscAgentButton({
  prompt,
  label,
  all = false,
  text,
  className,
}: {
  prompt: string;
  /** What its accessible name says it hands over; its visible words stay short. */
  label?: string;
  /** It hands over everything that needs the person. */
  all?: boolean;
  /** Its visible words, where handing over means more than fixing (preparing what is missing). */
  text?: string;
  className?: string;
}) {
  const messages = useCommaMessages();
  const handOff = useAscHandOff();
  if (!handOff) return null;
  return (
    <AscTextAction
      {...(className ? { className } : {})}
      label={label ?? (all ? messages.asc_agent_all() : messages.asc_agent_action())}
      onPress={() => void handOff(prompt)}
    >
      {text ?? (all ? messages.asc_agent_action_all() : messages.asc_agent_action())}
    </AscTextAction>
  );
}

/**
 * How a line of the launch readiness reads at a glance, one first line tall: an amber tag when it needs the person,
 * a grey one while it is under way, nothing when it is fine.
 */
export function AscToneMark({ tone }: { tone: "attention" | "progress" | "neutral" }) {
  const messages = useCommaMessages();
  if (tone === "neutral") return null;
  return (
    <Badge color={tone === "attention" ? "warning" : "gray"} size="sm">
      {tone === "attention"
        ? messages.asc_readiness_attention()
        : messages.asc_readiness_progress()}
    </Badge>
  );
}

/** What keeps a view's place while it is first read: a spinner in the middle of the place it will fill. */
export function AscLoading({
  label,
  className,
}: {
  label: string;
  className?: string;
}) {
  return (
    <PageLoading
      data-asc-body=""
      {...(className ? { className } : {})}
      indicator="spinner"
      label={label}
    />
  );
}

/**
 * Something instead of the view (nothing to read, the plugin is off, the read failed): in the middle of the place
 * the view would fill, with what the person can do about it.
 */
export function AscStateMessage({
  title,
  body,
  action,
  mark,
  className,
}: {
  title: ReactNode;
  body?: ReactNode;
  action?: ReactNode;
  mark?: ReactNode;
  className?: string;
}) {
  return (
    <div
      className={cx(
        "flex min-h-0 flex-1 flex-col items-center justify-center gap-lg px-xl py-4xl text-center",
        className
      )}
      data-asc-body=""
    >
      {mark}
      <div className="flex max-w-[300px] flex-col gap-xs">
        <h3 className="m-0 text-md font-semibold text-primary">{title}</h3>
        {body ? <p className="m-0 text-pretty text-sm text-tertiary">{body}</p> : null}
      </div>
      {action ? (
        <div className="flex flex-wrap-reverse justify-center gap-md">{action}</div>
      ) : null}
    </div>
  );
}

/**
 * A view with nothing to show: what is missing and where it comes from, under a mark in a tile, in the middle of the
 * view. `attention` marks something the person has to fix (no vendor number) rather than something not there yet.
 */
export function AscEmpty({
  icon,
  title,
  body,
  action,
  tone = "neutral",
  className,
}: {
  icon: ReactNode;
  title: ReactNode;
  body?: ReactNode;
  action?: ReactNode;
  tone?: "neutral" | "attention";
  className?: string;
}) {
  return (
    <AscStateMessage
      action={action}
      body={body}
      {...(className ? { className } : {})}
      mark={
        <span
          className={cx(
            "flex size-12 items-center justify-center rounded-2xl [&_svg]:size-6",
            tone === "attention"
              ? "bg-[color:var(--comma-badge-warning-bg)] text-utility-warning-700"
              : "comma-asc-card text-tertiary"
          )}
        >
          {icon}
        </span>
      }
      title={title}
    />
  );
}

/** A part of a view still being read: its turning ring in the middle of the place it will fill, across and down. */
export function AscCenteredLoading({
  label,
  className,
}: {
  label: string;
  className?: string;
}) {
  return (
    <div className={cx("flex items-center justify-center text-tertiary", className)}>
      <LoadingIndicator label={label} />
    </div>
  );
}

/** Puts `value` on the clipboard; `copied` stays true for a moment after, for a tick or a "Copied" to show. */
export function useAscCopy(value: string) {
  const [copied, setCopied] = useState(false);
  const timer = useRef<CancelUiTimer | null>(null);
  useEffect(() => () => timer.current?.(), []);
  const copy = () => {
    void nativePlatformClipboard.writeText(value).then(() => {
      setCopied(true);
      timer.current?.();
      timer.current = uiClock.after(1600, () => setCopied(false));
    });
  };
  return { copied, copy };
}

/**
 * A value the reader copies (a product ID): the value itself is the button; its copy mark turns into a tick for a
 * moment once it is on the clipboard.
 */
export function AscCopyValue({ value, label }: { value: string; label: string }) {
  const messages = useCommaMessages();
  const { copied, copy } = useAscCopy(value);
  const tip = copied ? messages.asc_iap_copied() : label;
  return (
    <Tooltip content={tip}>
      <button
        aria-label={`${label}: ${value}`}
        className={cx(
          "comma-asc-pressable -mx-xs flex min-w-0 max-w-full items-center gap-xs rounded-sm px-xs text-left outline-none",
          "hover:bg-secondary focus-visible:bg-secondary focus-visible:shadow-focus-brand-shadow-xs"
        )}
        onClick={copy}
        type="button"
      >
        <span className="min-w-0 truncate font-mono text-xs text-tertiary">
          {value}
        </span>
        <span aria-live="polite" className="sr-only">
          {copied ? messages.asc_iap_copied() : ""}
        </span>
        <span aria-hidden className="comma-asc-swap size-3.5 shrink-0">
          <span className="flex text-quaternary" data-shown={!copied}>
            <CopyIcon className="size-3.5" />
          </span>
          <span className="flex text-fg-success-primary" data-shown={copied}>
            <CheckIcon className="size-3.5" />
          </span>
        </span>
      </button>
    </Tooltip>
  );
}

export type AscTaskTarget = { groupId: string; conversationId: string; title: string };

/**
 * The sign-in Task each workspace started from this window, so a second press shows that Task again instead of
 * starting another. Kept only while the window is open; the account's status says when the sign-in is done.
 */
const connectTasks = new Map<string, AscTaskTarget>();
const connectListeners = new Set<() => void>();
const subscribeConnectTasks = (listener: () => void) => {
  connectListeners.add(listener);
  return () => connectListeners.delete(listener);
};
const setConnectTask = (workspace: string, task: AscTaskTarget | undefined) => {
  if (task) connectTasks.set(workspace, task);
  else connectTasks.delete(workspace);
  for (const listener of connectListeners) listener();
};

/**
 * Nobody is signed in (or the sign-in expired): one press starts the sign-in in a Task and shows it, where the
 * person signs in in the browser the Task shows; nothing here asks for a key. Once a Task runs, the press shows it
 * again, and "I've signed in" reads the account again. A tab coming back to this reads it again by itself.
 */
/**
 * Starts signing in to App Store Connect: a task in a conversation the person follows, opened with `onOpenTask`.
 * While one is under way, `start` opens it again instead of starting another.
 */
export function useAscConnect(
  workspace: string,
  onOpenTask: (task: AscTaskTarget) => void
) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const [starting, setStarting] = useState(false);
  const task = useSyncExternalStore(subscribeConnectTasks, () =>
    connectTasks.get(workspace)
  );
  const start = () => {
    if (task) {
      onOpenTask(task);
      return;
    }
    setStarting(true);
    call("asc.connect", { workspace, locale })
      .then(
        (answer) => {
          if (answer.status !== "task_started") return;
          const started = {
            groupId: answer.groupId,
            conversationId: answer.conversationId,
            title: messages.asc_connect_task_title(),
          };
          setConnectTask(workspace, started);
          onOpenTask(started);
        },
        () => toast.error(messages.asc_connect_failed())
      )
      .finally(() => setStarting(false));
  };
  return { task, starting, start };
}

export function AscConnect({
  again,
  workspace,
  onOpenTask,
  compact = false,
}: {
  again: boolean;
  workspace: string;
  onOpenTask: (task: AscTaskTarget) => void;
  /** On the New Tab page: a card among the page's parts, not the whole tab. */
  compact?: boolean;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const { task, starting, start } = useAscConnect(workspace, onOpenTask);
  const [checking, setChecking] = useState(false);
  const check = () => {
    setChecking(true);
    call("asc.refresh", { workspace })
      .catch(() => undefined)
      .finally(() => setChecking(false));
  };
  const title = again ? messages.asc_reconnect_title() : messages.asc_connect_title();
  const body = task
    ? messages.asc_shell_connect_waiting()
    : again
      ? messages.asc_reconnect_body()
      : messages.asc_connect_body();
  const actions = (
    <>
      {task ? (
        <Button
          hierarchy="secondary-gray"
          isDisabled={checking}
          onPress={check}
          size="medium"
        >
          {messages.asc_shell_connect_done()}
        </Button>
      ) : null}
      <Button
        hierarchy="primary-gray"
        isDisabled={starting}
        onPress={start}
        size="medium"
      >
        {task ? messages.asc_shell_connect_open_task() : messages.asc_connect_action()}
      </Button>
    </>
  );
  if (compact)
    return (
      <AscSurface className="flex flex-col gap-lg">
        <div className="flex min-w-0 items-center gap-lg">
          <AscConnectMark size="sm" />
          <div className="flex min-w-0 flex-col gap-xxs">
            <h3 className="m-0 text-sm font-semibold text-primary">{title}</h3>
            <p className="m-0 text-pretty text-xs text-tertiary">{body}</p>
          </div>
        </div>
        <div className="flex flex-wrap-reverse gap-md pl-[calc(var(--spacing-4xl)+var(--spacing-lg))]">
          {actions}
        </div>
      </AscSurface>
    );
  return (
    <AscStateMessage
      action={actions}
      body={body}
      mark={<AscConnectMark size="lg" />}
      title={title}
    />
  );
}

/** App Store Connect's mark on a raised tile, as an app's icon sits on a shelf. */
function AscConnectMark({ size }: { size: "sm" | "lg" }) {
  return (
    <span
      aria-hidden
      className={cx(
        "comma-asc-card flex shrink-0 items-center justify-center",
        size === "lg" ? "size-14 rounded-2xl" : "size-8 rounded-lg"
      )}
    >
      <AppStoreConnectProviderLogo className={size === "lg" ? "size-8" : "size-4"} />
    </span>
  );
}

/**
 * The app a view or page is about, and where the person picks another: its icon and name, a menu of the account's
 * apps (by icon and name) when it has more than one. Before the account names an app, App Store Connect itself.
 */
export function AscAppSwitcher({
  app,
  apps,
  onSwitch,
  size,
}: {
  app: AscApp | undefined;
  apps: readonly AscApp[];
  onSwitch: (id: string) => Promise<void>;
  /** `header`: a tab's header, beside its actions; `page`: the New Tab page's App Store Connect title. */
  size: "header" | "page";
}) {
  const messages = useCommaMessages();
  // The app picked shows at once; a refusal puts the one before back.
  const [picked, setPicked] = useState<string | null>(null);
  const shown = (picked && apps.find((a) => a.id === picked)) || app;
  useEffect(() => {
    if (picked && app?.id === picked) setPicked(null);
  }, [app?.id, picked]);
  const label = (
    <>
      <AscAppIcon className="size-5" name={shown?.name} src={shown?.icon_url} />
      <span className="min-w-0 truncate text-sm font-medium text-primary">
        {shown?.name ?? messages.asc_title()}
      </span>
    </>
  );
  if (!shown || apps.length < 2)
    return <span className="flex h-7 min-w-0 items-center gap-sm">{label}</span>;
  return (
    <MenuTrigger>
      <AriaButton
        aria-label={`${messages.asc_switch_app()}: ${shown.name}`}
        className={cx(
          "comma-asc-pressable flex h-7 min-w-0 items-center gap-sm rounded-full py-xs pl-xs pr-sm outline-none",
          size === "header" ? "-ml-xs" : "-mr-sm",
          "hover:bg-tertiary data-[pressed]:bg-tertiary data-[pressed]:text-primary focus-visible:shadow-focus-gray [--comma-asc-press-scale:0.97]",
          "[&:hover_.comma-asc-switch-chevron]:text-secondary"
        )}
      >
        {label}
        <ChevronDownSmallIcon
          aria-hidden
          className="comma-asc-switch-chevron -ml-xxs size-4 shrink-0 text-quaternary transition-colors"
        />
      </AriaButton>
      <MenuPopover placement="bottom start">
        <Menu
          aria-label={messages.asc_switch_app()}
          disallowEmptySelection
          onAction={(key) => {
            const id = String(key);
            if (id === shown.id) return;
            setPicked(id);
            onSwitch(id).catch(() => {
              setPicked(null);
              toast.error(messages.asc_action_failed());
            });
          }}
          selectedKeys={[shown.id]}
          selectionMode="single"
        >
          {apps.map((a) => (
            <MenuItem
              icon={<AscAppIcon className="size-4" name={a.name} src={a.icon_url} />}
              id={a.id}
              key={a.id}
              selectionIndicator="check"
              textValue={a.name}
            >
              {a.name}
            </MenuItem>
          ))}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}
