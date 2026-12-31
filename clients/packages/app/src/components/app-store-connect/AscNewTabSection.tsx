// The App Store Connect overview tab, while the workspace has the plugin: the default app's launch readiness.
// Its title names the app every view opens on and switches it. Signed in, one card says where the app stands (what
// needs the person, as a queue that opens each view, or that it is ready) and hands what needs the person to Comma
// in one place; then every view in the order of the work (build and test, store listing, App Review, growth) as one
// card per stage, each row with its line from the server.
// Not signed in (or the sign-in expired), it offers the sign-in and nothing that would only lead to it.
import { useCall, useTopic } from "@comma/core-client";
import type { AscSummaryItem, AscViewName } from "@comma/core/contract";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { CircleCheckIcon, ChevronRightSmallIcon } from "@comma/ui/components/icons";
import { cx } from "@comma/ui/components/utils";
import { useEffect } from "react";
import {
  AscAgentButton,
  AscAppSwitcher,
  AscCard,
  AscConnect,
  AscLoading,
  AscStateMessage,
  AscToneMark,
  ascAgentPrompt,
  ascPressRow,
  type AscTaskTarget,
} from "./AscKit";
import { ascPhases, ascViewEntry, type AscViewEntry } from "./ascViews";
import { useAscPreload } from "./AscAppIcon";

const PLUGIN = "app-store-connect";

/**
 * The workspace whose App Store Connect plugin a page offers: `workspace` (empty: the one plugins default to; `null`
 * skips subscribing while the surface is closed) once its catalog says the plugin is installed there.
 */
export function useAscWorkspace(workspace: string | null): string | undefined {
  const { value: plugins } = useTopic(
    workspace === null ? null : { topic: "plugins", workspace, prefer: "" }
  );
  return plugins?.status === "ready" && plugins.installed.includes(PLUGIN)
    ? plugins.workspace
    : undefined;
}

export function AscNewTabSection({
  installedIn,
  onOpen,
  onOpenPlugins,
  onOpenTask,
}: {
  /** The workspace with the plugin (`useAscWorkspace`). */
  installedIn: string;
  onOpen: (view: AscViewName, workspace: string) => void;
  /** Opens Plugins so the person can turn App Store Connect back on when disabled. */
  onOpenPlugins?: (() => void) | undefined;
  /** Shows the Task the sign-in runs in. */
  onOpenTask: (task: AscTaskTarget) => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const { value: plugins } = useTopic({
    topic: "plugins",
    workspace: installedIn,
    prefer: "",
  });
  const catalogReady =
    plugins?.status === "ready" &&
    (!installedIn || !plugins.workspace || plugins.workspace === installedIn);
  const installed = catalogReady && plugins.installed.includes(PLUGIN);
  const uninstalled = catalogReady && !plugins.installed.includes(PLUGIN);
  const loadFailedFromCatalog = plugins?.status === "error";
  const canSubscribeAsc = installed;
  const { value: status } = useTopic(
    canSubscribeAsc ? { topic: "ascStatus", workspace: installedIn } : null,
    { lingerMs: 0 }
  );
  const ready = canSubscribeAsc && status?.status === "ready" ? status.data : undefined;
  const disabled =
    uninstalled ||
    (ready !== undefined && !ready.plugin_enabled) ||
    (canSubscribeAsc &&
      status?.status === "error" &&
      status.problem === "plugin_disabled");
  const signIn =
    disabled || !installed
      ? null
      : ready
        ? ready.needs_reauthorization
          ? "again"
          : !ready.connected
            ? "first"
            : null
        : status?.status === "error"
          ? status.problem === "reauthorization_required"
            ? "again"
            : status.problem === "not_connected"
              ? "first"
              : null
          : null;
  const loadFailed =
    !disabled && !signIn && (loadFailedFromCatalog || status?.status === "error");
  const loading =
    !disabled &&
    !signIn &&
    !loadFailed &&
    (!installed || !status || status.status === "loading");
  const apps = !disabled && ready?.connected ? ready.apps : [];
  const app = apps.find((a) => a.id === ready?.default_app_id) ?? apps[0];
  const { value: summary } = useTopic(
    canSubscribeAsc && !disabled && app && !signIn
      ? { topic: "ascSummary", workspace: installedIn, locale }
      : null,
    { lingerMs: 0 }
  );
  useAscPreload(app?.icon_url);
  // An overview tab opened after a sign-in elsewhere reads the account again rather than offer the sign-in twice.
  useEffect(() => {
    if (signIn)
      void call("asc.refresh", { workspace: installedIn }).catch(() => undefined);
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- once per page opened.
  }, []);

  const lines =
    summary?.status === "ready"
      ? new Map(summary.data.items.map((item) => [item.view, item]))
      : undefined;
  // While the summary is first read its lines keep their place; a summary that could not be read leaves each view
  // its own description.
  const lineState =
    summary?.status === "error" ? "missing" : lines ? "ready" : "reading";
  const open = (view: AscViewName) => onOpen(view, installedIn);

  return (
    <section
      aria-label={messages.asc_title()}
      className="comma-asc-new-tab flex flex-col gap-3xl"
      data-testid="asc-new-tab"
    >
      <header className="flex h-7 items-center justify-between gap-md pl-lg">
        <h2 className="m-0 truncate text-md font-semibold text-primary">
          {messages.asc_title()}
        </h2>
        {app ? (
          <AscAppSwitcher
            app={app}
            apps={apps}
            onSwitch={(id) =>
              call("asc.defaultApp.set", { workspace: installedIn, app: id }).then(
                () => undefined
              )
            }
            size="page"
          />
        ) : null}
      </header>

      {disabled ? (
        <AscCard>
          <AscStateMessage
            action={
              onOpenPlugins ? (
                <Button
                  hierarchy="secondary-gray"
                  onPress={onOpenPlugins}
                  size="medium"
                >
                  {messages.asc_shell_open_plugins()}
                </Button>
              ) : undefined
            }
            body={messages.asc_disabled()}
            title={messages.asc_shell_disabled_title()}
          />
        </AscCard>
      ) : signIn ? (
        <AscConnect
          again={signIn === "again"}
          compact
          onOpenTask={onOpenTask}
          workspace={installedIn}
        />
      ) : loadFailed ? (
        <AscCard>
          <AscStateMessage
            action={
              <Button
                hierarchy="secondary-gray"
                onPress={() =>
                  void (
                    loadFailedFromCatalog
                      ? call("plugins.refresh", { workspace: installedIn })
                      : call("asc.refresh", { workspace: installedIn })
                  ).catch(() => undefined)
                }
                size="medium"
              >
                {messages.asc_retry()}
              </Button>
            }
            body={messages.asc_shell_load_failed_body()}
            title={messages.asc_shell_load_failed_title()}
          />
        </AscCard>
      ) : loading ? (
        <AscLoading label={messages.asc_refreshing()} />
      ) : (
        <>
          <AscReadiness
            app={app?.name ?? ""}
            items={summary?.status === "ready" ? summary.data.items : undefined}
            missing={summary?.status === "error"}
            onOpen={open}
          />
          {ascPhases.map((phase) => (
            <section
              aria-label={phase.title(messages)}
              className="flex flex-col gap-md"
              data-slot="asc-phase"
              key={phase.id}
            >
              <h3 className="m-0 flex h-6 items-center px-lg text-sm font-semibold text-primary">
                {phase.title(messages)}
              </h3>
              <AscCard className="[--comma-asc-divider-inset:calc(var(--spacing-lg)*2+var(--spacing-3xl))]">
                {phase.views.map((view) => (
                  <AscViewRow
                    entry={ascViewEntry(view)}
                    key={view}
                    line={lines?.get(view)}
                    lineState={lineState}
                    onOpen={open}
                  />
                ))}
              </AscCard>
            </section>
          ))}
        </>
      )}
    </section>
  );
}

/**
 * Where the app stands, in one card: how many lines need the person (or are under way, or that it is ready) and how
 * many of all are on track; then what needs the person as a queue, each line its view, its problem, and a press
 * that opens it. The one place that hands everything that needs the person to Comma. Its lines take their place as
 * the summary arrives, with no motion; until then they hold their room.
 */
function AscReadiness({
  app,
  items,
  missing,
  onOpen,
}: {
  app: string;
  items: readonly AscSummaryItem[] | undefined;
  /** The summary could not be read: the card is left out rather than guess. */
  missing: boolean;
  onOpen: (view: AscViewName) => void;
}) {
  const messages = useCommaMessages();
  if (missing) return null;
  const order = ascPhases.flatMap((phase) => phase.views);
  const rank = (view: AscViewName) => order.indexOf(view);
  const attention = (items ?? [])
    .filter((item) => item.tone === "attention")
    .toSorted((a, b) => rank(a.view) - rank(b.view));
  const progress = (items ?? [])
    .filter((item) => item.tone === "progress")
    .toSorted((a, b) => rank(a.view) - rank(b.view));
  const queue = attention.length ? attention : progress;
  const total = items?.length ?? 0;
  const clear = total - attention.length - progress.length;
  const title = !items
    ? null
    : attention.length
      ? messages.asc_hero_attention({ count: attention.length })
      : progress.length
        ? messages.asc_hero_progress({ count: progress.length })
        : messages.asc_hero_ready();
  const prompt =
    attention.length === 1
      ? ascAgentPrompt(messages, {
          app,
          view: ascViewEntry(attention[0]!.view).title(messages),
          issue: attention[0]!.text,
        })
      : messages.asc_agent_prompt_all({
          app,
          issues: attention
            .map((item) => `${ascViewEntry(item.view).title(messages)}: ${item.text}`)
            .join(messages.asc_agent_list_separator()),
        });
  return (
    <section
      aria-busy={!items}
      aria-label={messages.asc_readiness_title()}
      className="comma-asc-card comma-asc-hero comma-asc-group flex flex-col overflow-hidden"
      data-testid="asc-readiness"
    >
      <div className="flex min-w-0 items-center gap-md px-lg py-lg">
        {items && !queue.length ? (
          <span className="flex h-5 shrink-0 items-center text-fg-success-primary">
            <CircleCheckIcon aria-hidden className="size-4" />
          </span>
        ) : null}
        <div className="flex min-w-0 flex-1 flex-col gap-xxs">
          {title ? (
            <h3 className="m-0 truncate text-md font-semibold text-primary">{title}</h3>
          ) : (
            <span aria-hidden className="flex h-5 items-center">
              <span className="comma-asc-tag block h-3 w-36 rounded-xs" />
            </span>
          )}
          {items ? (
            <span className="text-xs text-tertiary tabular-nums">
              {messages.asc_hero_ratio({ ready: clear, total })}
            </span>
          ) : (
            <span aria-hidden className="flex h-[18px] items-center">
              <span className="comma-asc-tag block h-2.5 w-20 rounded-xs" />
            </span>
          )}
        </div>
        {attention.length ? (
          <AscAgentButton
            all={attention.length > 1}
            className="-mr-sm text-secondary"
            prompt={prompt}
          />
        ) : null}
      </div>
      {queue.map((item) => {
        const entry = ascViewEntry(item.view);
        const name = entry.title(messages);
        return (
          <button
            aria-label={`${name}: ${item.text}`}
            className={cx(ascPressRow, "group/queue items-center")}
            data-tone={item.tone}
            data-view={item.view}
            key={item.view}
            onClick={() => onOpen(item.view)}
            type="button"
          >
            <span
              aria-hidden
              className={cx(
                "size-1.5 shrink-0 rounded-full",
                item.tone === "attention" ? "bg-fg-warning-primary" : "bg-fg-quinary"
              )}
            />
            <span className="flex min-w-0 flex-1 items-baseline gap-sm">
              <span className="shrink-0 text-sm font-medium text-primary">{name}</span>
              <span className="min-w-0 truncate text-sm text-tertiary">
                {item.text}
              </span>
            </span>
            <ChevronRightSmallIcon
              aria-hidden
              className="size-4 shrink-0 text-quaternary"
            />
          </button>
        );
      })}
    </section>
  );
}

/**
 * One view as a row of its stage's card: its icon (in a quiet tile, or the app's own icon), its name and its line
 * from the server, and at its end a tag when it needs the person or is under way, then the chevron that says it
 * opens; all on one centre line. Pressing it opens the view. Every row is the same height, whatever it says.
 */
function AscViewRow({
  entry,
  line,
  lineState,
  onOpen,
}: {
  entry: AscViewEntry;
  line: AscSummaryItem | undefined;
  lineState: "reading" | "ready" | "missing";
  onOpen: (view: AscViewName) => void;
}) {
  const messages = useCommaMessages();
  const title = entry.title(messages);
  const tone = line?.tone ?? "neutral";
  return (
    <button
      aria-label={line ? `${title}: ${line.text}` : title}
      className={cx(ascPressRow, "items-center")}
      data-tone={tone}
      data-view={entry.view}
      onClick={() => onOpen(entry.view)}
      type="button"
    >
      {entry.logo ? (
        // The app's own icon, at the size and corner of the other rows' icon tiles, with a hairline so its edge holds
        // on either ground; never a tile around it.
        <span className="relative flex size-7 shrink-0 overflow-hidden rounded-md">
          <img
            alt=""
            className="size-full object-cover"
            draggable={false}
            src={entry.logo}
          />
          <span
            aria-hidden
            className="absolute inset-0 rounded-md shadow-[inset_0_0_0_0.5px_var(--comma-asc-card-edge)]"
          />
        </span>
      ) : (
        <span className="comma-asc-tag flex size-7 shrink-0 items-center justify-center rounded-md text-secondary">
          <entry.Icon className="size-4" />
        </span>
      )}
      <span className="flex min-w-0 flex-1 flex-col gap-xxs">
        <span className="truncate text-sm font-medium text-primary">{title}</span>
        {lineState === "reading" ? (
          <span aria-hidden className="flex h-[18px] items-center">
            <span className="comma-asc-tag block h-2.5 w-28 rounded-xs" />
          </span>
        ) : (
          <span
            className={cx(
              "min-w-0 truncate text-xs tabular-nums",
              tone === "attention" ? "text-secondary" : "text-tertiary"
            )}
          >
            {line?.text ?? entry.summary(messages)}
          </span>
        )}
      </span>
      <span className="flex shrink-0 items-center gap-xs">
        <AscToneMark tone={tone} />
        <ChevronRightSmallIcon
          aria-hidden
          className="size-4 shrink-0 text-quaternary"
        />
      </span>
    </button>
  );
}
