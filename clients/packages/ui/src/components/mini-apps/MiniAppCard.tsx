import { useCommaMessages } from "@comma/i18n/react";
import { SquareGridCircleIcon } from "../icons";
import { cx } from "../utils";

export type MiniAppCardProps = {
  name: string;
  coverUrl?: string | null | undefined;
  /** The deployed Version this card shows. */
  version: number;
  /** The message's summary. */
  summary: string;
};

/**
 * A Task message's app card where the app cannot run (a Task's report): the launch cover a live thread shows
 * (`MiniAppChrome` `cover`), with its Version screenshot or an empty phone screen, then its name, Version and summary.
 */
export function MiniAppCard({ name, version, summary, coverUrl }: MiniAppCardProps) {
  const messages = useCommaMessages();
  return (
    <div
      className="flex w-full min-w-0 flex-col overflow-hidden rounded-2xl bg-primary shadow-xs ring-1 ring-primary"
      data-testid="mini-app-card"
    >
      {coverUrl ? (
        <img
          src={coverUrl}
          alt={name}
          className="h-60 w-full object-contain bg-tertiary"
        />
      ) : (
        <div
          aria-hidden
          className="flex h-30 justify-center overflow-hidden bg-tertiary pt-xl"
        >
          <span className="flex w-1/2 justify-center rounded-t-2xl bg-primary pt-3xl shadow-sm ring-1 ring-primary">
            <SquareGridCircleIcon className="size-6 text-fg-quaternary" />
          </span>
        </div>
      )}
      <div className="flex min-w-0 flex-col gap-xxs border-t-[0.5px] border-primary px-lg py-md">
        <span className="flex min-w-0 items-baseline gap-xs">
          <span className="truncate text-sm font-medium text-primary">{name}</span>
          <span className="shrink-0 text-xs text-tertiary">
            {messages.mini_app_cover_version({ version: String(version) })}
          </span>
        </span>
        <p className="m-0 text-sm text-secondary">{summary}</p>
      </div>
    </div>
  );
}

export type MiniAppBuildingCardProps = {
  name: string;
  /** Live worker step or status text; defaults to `mini_app_building_status`. */
  status?: string | undefined;
  className?: string | undefined;
};

/**
 * Dedicated placeholder card shown alongside a Comma App build Task while its
 * first version is being built. Matches `MiniAppChrome` (`variant="cover"`)
 * geometry: 384px wide, 240px stage with a 234px phone silhouette, and a 64px
 * footer with the app icon tile, title, and live building status.
 */
export function MiniAppBuildingCard({
  name,
  status,
  className,
}: MiniAppBuildingCardProps) {
  const messages = useCommaMessages();
  const detail = status || messages.mini_app_building_status();
  return (
    <div
      className={cx(
        "group/mini-app-building flex w-full max-w-[384px] min-w-0 flex-col overflow-hidden rounded-2xl bg-primary shadow-xs ring-1 ring-primary",
        className
      )}
      data-testid="mini-app-building-card"
    >
      <div
        aria-hidden
        className="flex h-60 justify-center overflow-hidden bg-tertiary pt-xl transition-colors group-hover/mini-app-building:bg-quaternary"
      >
        <div className="comma-mini-app-building-phone relative flex h-full w-[234px] shrink-0 flex-col gap-md overflow-hidden rounded-t-2xl bg-primary px-lg pt-lg shadow-sm ring-1 ring-primary">
          <div className="flex items-center justify-between">
            <span className="h-2 w-12 rounded-full bg-tertiary" />
            <span className="size-4 rounded-full bg-tertiary" />
          </div>
          <div className="flex flex-col items-center gap-sm pt-xl pb-md">
            <span className="flex size-10 items-center justify-center rounded-xl bg-tertiary">
              <SquareGridCircleIcon className="size-5 text-fg-quaternary" />
            </span>
            <span className="h-2.5 w-24 rounded-full bg-tertiary" />
            <span className="h-2 w-16 rounded-full bg-secondary" />
          </div>
          <div className="flex flex-col gap-sm">
            <span className="h-10 w-full rounded-xl bg-secondary" />
            <div className="flex gap-sm">
              <span className="h-8 flex-1 rounded-lg bg-secondary" />
              <span className="h-8 flex-1 rounded-lg bg-secondary" />
            </div>
          </div>
          <span aria-hidden className="comma-mini-app-building-sheen" />
        </div>
      </div>
      <div className="flex h-16 min-w-0 shrink-0 items-center gap-md border-t-[0.5px] border-primary px-lg">
        <span
          aria-hidden
          className="flex size-10 shrink-0 items-center justify-center rounded-xl bg-tertiary"
        >
          <SquareGridCircleIcon className="size-4 text-fg-quaternary" />
        </span>
        <span className="flex min-w-0 flex-1 flex-col">
          <span className="truncate text-sm font-medium text-primary">{name}</span>
          <span className="truncate text-xs text-tertiary">{detail}</span>
        </span>
      </div>
    </div>
  );
}
