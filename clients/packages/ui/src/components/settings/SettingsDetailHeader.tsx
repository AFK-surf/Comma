import { useId, useState, type ReactNode, type Ref } from "react";
import { Badge, type BadgeColor } from "../Badge";
import { Button } from "../Button";
import { Collapse, CollapseContent } from "../collapse";
import { LoadingIndicator } from "../LoadingIndicator";
import {
  ChevronDownIcon,
  ChevronLeftSmallIcon,
  CircleCheckIcon,
  ExclamationTriangleIcon,
} from "../icons";
import { cx } from "../utils";

/** How the subject of a page stands: a dot and a word, the way a settings row reports its state. */
export interface SettingsDetailStatus {
  label: string;
  tone: "good" | "warning" | "neutral";
  loading?: boolean;
}

const statusToneColor: Record<SettingsDetailStatus["tone"], BadgeColor> = {
  good: "success",
  warning: "warning",
  neutral: "gray",
};

/**
 * A state badge on its colour's wash: a 12px tick for a healthy/connected state,
 * a 12px spinner while loading, or words alone on the tone's wash.
 */
export const SettingsStatusBadge = ({
  status,
  className,
  dataSlot = "settings-status",
}: {
  status: { label: string; color: BadgeColor; loading?: boolean };
  className?: string;
  dataSlot?: string;
}) => (
  <Badge
    className={cx("shrink-0", className)}
    color={status.color}
    data-slot={dataSlot}
    size="sm"
    type="pill-color"
  >
    {status.loading ? (
      <LoadingIndicator iconClassName="size-3" label={status.label} />
    ) : status.color === "success" ? (
      <CircleCheckIcon aria-hidden className="size-3" />
    ) : null}
    {status.label}
  </Badge>
);

/**
 * A state reported in a settings list row or detail page header, rendered with
 * the shared status wash pill badge.
 */
export const SettingsStatusText = ({
  status,
  className,
}: {
  status: SettingsDetailStatus;
  className?: string;
}) => (
  <output
    className={cx("inline-flex shrink-0 items-center", className)}
    data-slot="settings-status-text"
    data-tone={status.tone}
  >
    <SettingsStatusBadge
      status={{
        label: status.label,
        color: statusToneColor[status.tone],
        ...(status.loading ? { loading: true } : {}),
      }}
    />
  </output>
);

/** A subject's mark on its own page: the list row's mark, one size up. */
export const settingsDetailIconClassName =
  "inline-flex size-5xl shrink-0 items-center justify-center rounded-lg border-[0.5px] border-primary bg-secondary text-fg-secondary [&_svg]:size-4 [&>span]:size-4";

/** A subject's mark in a list row: 32px, the same tile on every settings list. */
export const settingsListIconClassName =
  "inline-flex size-4xl shrink-0 items-center justify-center rounded-md border-[0.5px] border-primary bg-secondary text-fg-secondary [&_svg]:size-4";

export interface SettingsDetailHeaderProps {
  title: string;
  description?: ReactNode;
  /** The subject's mark, before its title: a media header, centred on the title and its line. */
  icon?: ReactNode;
  /** How the subject stands now, beside its title. A page with a banner says it there instead. */
  status?: SettingsDetailStatus | undefined;
  backLabel: string;
  onBack?: (() => void) | undefined;
  /** Actions on the subject as a whole, opposite its title. */
  titleAction?: ReactNode;
  /** The title takes focus when the page opens (a page of its own, not the detail stage). */
  headingRef?: Ref<HTMLHeadingElement>;
}

/**
 * The head of every second-level settings page: the way back, then the
 * subject's mark, name, state and what it is. Devices, its Shells and Model &
 * API's profiles share it, so a reader moving between them sees one page.
 */
export const SettingsDetailHeader = ({
  title,
  description,
  icon,
  status,
  backLabel,
  onBack,
  titleAction,
  headingRef,
}: SettingsDetailHeaderProps) => (
  <div className="flex flex-col gap-xl" data-slot="settings-detail-header">
    {onBack ? (
      // The chevron hangs into its own optical side bearing so the back
      // label starts on the same edge as the title beneath it.
      <div className="-ml-xs flex" data-slot="settings-detail-back">
        <Button
          hierarchy="link-gray"
          size="medium"
          iconLeading={<ChevronLeftSmallIcon />}
          onPress={onBack}
        >
          {backLabel}
        </Button>
      </div>
    ) : null}
    {/* With a mark it is a media header: the mark centres on the title and its
        line. Without one, an action opposite stays on the title's first line. */}
    {/* Where the name and an action cannot share a line (a long address at 390px), the action takes
        the next line rather than breaking the name mid-word. */}
    <div
      className={cx(
        "flex min-w-0 flex-wrap gap-lg",
        icon ? "items-center" : "items-start"
      )}
    >
      {icon ? (
        <span aria-hidden="true" className={settingsDetailIconClassName}>
          {icon}
        </span>
      ) : null}
      {/* A 20px name over an 18px line with 2px between fills the 40px mark exactly, so the
          mark, the words and an action opposite share one centre. The name is a step under a
          category page's title: this page is one level down. */}
      <div className="flex min-w-0 flex-1 basis-[14rem] flex-col gap-xxs">
        <div className="flex min-w-0 flex-wrap items-center gap-x-md gap-y-xxs">
          <h1
            ref={headingRef}
            {...(headingRef ? { tabIndex: -1 } : {})}
            className="m-0 min-w-0 text-balance text-md leading-5 font-medium text-primary outline-none [overflow-wrap:anywhere]"
          >
            {title}
          </h1>
          {status ? <SettingsStatusText status={status} /> : null}
        </div>
        {description ? (
          <p className="m-0 text-pretty text-xs text-tertiary">{description}</p>
        ) : null}
      </div>
      {titleAction ? (
        <div
          className="flex shrink-0 items-center gap-md"
          data-slot="settings-detail-title-action"
        >
          {titleAction}
        </div>
      ) : null}
    </div>
  </div>
);

/**
 * What needs the reader on a page before anything else (an expired sign-in, a
 * computer that cannot run Tasks yet): what is wrong, and the one action that
 * fixes it. The action is a quiet button: the warning is the colour.
 */
export const SettingsBanner = ({
  title,
  description,
  action,
  role = "status",
}: {
  title: string;
  description?: string | undefined;
  action?: ReactNode;
  /**
   * A banner says how its subject stands when the page opens (an expired sign-in, a computer that
   * cannot run Tasks), so it is a `status`. `alert` is for a failure the reader's last action caused.
   */
  role?: "alert" | "status";
}) => (
  <div
    role={role}
    data-slot="settings-banner"
    // The warning badge's own warm wash and hairline (Badge): a calm tint in either theme.
    className="flex items-start gap-lg rounded-2xl border-[0.5px] border-[color:var(--comma-badge-warning-border)] bg-[color:var(--comma-badge-warning-bg)] px-xl py-lg"
  >
    <ExclamationTriangleIcon
      aria-hidden="true"
      className="size-4 shrink-0 text-fg-warning-primary"
    />
    {/* On a narrow card the action moves under the words, at their edge rather than the mark's. */}
    <div className="flex min-w-0 flex-1 flex-wrap items-center gap-x-lg gap-y-md">
      <div className="flex min-w-0 flex-1 basis-48 flex-col gap-xxs">
        <p className="m-0 text-sm font-medium text-primary">{title}</p>
        {description ? (
          <p className="m-0 text-pretty text-xs text-secondary [overflow-wrap:anywhere]">
            {description}
          </p>
        ) : null}
      </div>
      {action ? <div className="flex shrink-0">{action}</div> : null}
    </div>
  </div>
);

/**
 * A card that keeps what few readers need (a computer's hardware, a Shell's
 * limits and diagnostics) behind one row. It opens in place, under its row.
 */
export const SettingsDisclosure = ({
  title,
  defaultOpen = false,
  children,
}: {
  title: string;
  defaultOpen?: boolean;
  children: ReactNode;
}) => {
  const [open, setOpen] = useState(defaultOpen);
  const contentId = useId();
  return (
    <section
      aria-label={title}
      className="flex w-full flex-col overflow-hidden rounded-2xl border-[0.5px] border-primary bg-main-panel-item-bg"
      data-slot="settings-disclosure"
      data-open={open}
    >
      <button
        type="button"
        aria-controls={contentId}
        aria-expanded={open}
        className="flex min-h-[calc(var(--spacing-4xl)+var(--spacing-lg))] w-full cursor-pointer items-center gap-md px-xl py-lg text-left text-sm text-primary outline-none transition-colors duration-[var(--motion-duration-state-change)] ease-out hover:bg-secondary focus-visible:ring-2 focus-visible:ring-brand focus-visible:ring-inset"
        onClick={() => setOpen((shown) => !shown)}
      >
        <span className="min-w-0 flex-1">{title}</span>
        <ChevronDownIcon
          aria-hidden="true"
          className={cx(
            "size-4 shrink-0 text-fg-quaternary transition-transform duration-[var(--motion-duration-disclosure-turn)] ease-out motion-reduce:transition-none",
            open && "rotate-180"
          )}
        />
      </button>
      <Collapse open={open}>
        <CollapseContent id={contentId} className="border-t-[0.5px] border-primary">
          {children}
        </CollapseContent>
      </Collapse>
    </section>
  );
};
