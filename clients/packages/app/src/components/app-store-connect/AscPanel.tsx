// One App Store Connect view as a sidebar tab: the app it is about, what it read, or what keeps it from reading
// (the plugin is off, nobody signed in, the sign-in expired, the read failed). Whatever is not the view itself
// (reading, signing in, a failure) stands in the middle of the tab.
import { useCall, useTopic } from "@comma/core-client";
import type { AscProblem, AscStatus, AscViewName } from "@comma/core/contract";
import { formatDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { ReloadIcon } from "@comma/ui/components/icons";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { uiClock, type CancelUiTimer } from "@comma/ui/clock";
import { RightSidebarToolbarButton } from "@comma/ui/components/right-sidebar";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { cx } from "@comma/ui/components/utils";
import { useNavigate } from "@tanstack/react-router";
import { useEffect, useRef, useState } from "react";
import { useAscPreload } from "./AscAppIcon";
import {
  AscAppSwitcher,
  AscConnect,
  AscLoading,
  AscAppNameContext,
  AscStateMessage,
  type AscTaskTarget,
  useAscConnect,
} from "./AscKit";
import { AscAsoView } from "./AscAso";
import {
  AscAppClipsView,
  AscAppInfoView,
  AscIapView,
  AscXcodeCloudView,
} from "./AscLists";
import { AscReviewView } from "./AscReview";
import { AscSalesView } from "./AscSales";
import { AscTestFlightView } from "./AscTestFlight";
import { ascViewEntry } from "./ascViews";

export type { AscTaskTarget } from "./AscKit";

/**
 * A read under way, held on screen at least long enough to be seen: a refresh that answers at once still turns its
 * arrow once instead of flashing it.
 */
function useShownReading(reading: boolean) {
  const [shown, setShown] = useState(false);
  const since = useRef(0);
  const timer = useRef<CancelUiTimer | null>(null);
  useEffect(() => () => timer.current?.(), []);
  useEffect(() => {
    if (reading) {
      timer.current?.();
      if (!shown) since.current = uiClock.now();
      setShown(true);
      return;
    }
    if (!shown) return;
    const left = 600 - (uiClock.now() - since.current);
    timer.current?.();
    if (left <= 0) setShown(false);
    else timer.current = uiClock.after(left, () => setShown(false));
  }, [reading, shown]);
  return shown;
}

export function AscPanel({
  active,
  view,
  workspace,
  onOpenTask,
}: {
  active: boolean;
  view: AscViewName;
  workspace: string;
  /** Shows the Task the sign-in runs in, beside the view. */
  onOpenTask: (task: AscTaskTarget) => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const navigate = useNavigate();
  const [country, setCountry] = useState("us");
  // It rises in once, when it opens (asc.css).
  const [entering, setEntering] = useState(true);
  const { value: plugins } = useTopic(
    active ? { topic: "plugins", workspace, prefer: "" } : null
  );
  const catalogReady =
    plugins?.status === "ready" &&
    (!workspace || !plugins.workspace || plugins.workspace === workspace);
  const installed = catalogReady && plugins.installed.includes("app-store-connect");
  const uninstalled = catalogReady && !plugins.installed.includes("app-store-connect");
  const loadFailedFromCatalog = plugins?.status === "error";
  const canSubscribeAsc = active && installed;
  const { value: status } = useTopic(
    canSubscribeAsc ? { topic: "ascStatus", workspace } : null,
    { lingerMs: 0 }
  );
  const { value } = useTopic(
    canSubscribeAsc
      ? {
          topic: "ascView",
          workspace,
          view,
          app: "",
          country: view === "aso" ? country : "",
        }
      : null,
    { lingerMs: 0 }
  );
  const entry = ascViewEntry(view);
  const ready = installed && status?.status === "ready" ? status.data : undefined;
  const apps = ready?.connected ? ready.apps : [];
  const appId = ready?.default_app_id ?? apps[0]?.id;
  const app = apps.find((a) => a.id === appId);
  const refresh = () =>
    void call("asc.refresh", {
      workspace,
      view,
      ...(view === "aso" ? { country } : {}),
    }).catch(() => undefined);
  const problem: AscProblem | null =
    uninstalled || (ready !== undefined && !ready.plugin_enabled)
      ? "plugin_disabled"
      : value?.status === "error"
        ? value.problem
        : null;
  useAscPreload(app?.icon_url);
  const reading = useShownReading(Boolean(value?.reading && value.data));
  // Coming back to a tab that could not read (the person went to sign in, or the read failed) reads it again.
  const wasActive = useRef(active);
  useEffect(() => {
    const back = active && !wasActive.current;
    wasActive.current = active;
    if (back && canSubscribeAsc && problem && problem !== "plugin_disabled") refresh();
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- only a return to the tab reads again.
  }, [active]);

  const signIn = problem === "not_connected" || problem === "reauthorization_required";
  /** The view shows what it read (a later refresh that failed keeps it, and says so in the header). */
  const showsData =
    Boolean(value?.data) &&
    !signIn &&
    problem !== "plugin_disabled" &&
    !loadFailedFromCatalog;
  const staleAfterFailure = showsData && problem === "load_failed";
  const meta =
    !showsData || !value?.readAt
      ? null
      : reading
        ? messages.asc_refreshing()
        : staleAfterFailure
          ? messages.asc_shell_update_failed()
          : messages.asc_updated({
              time: formatDate(value.readAt, locale, {
                hour: "numeric",
                minute: "2-digit",
              }),
            });

  return (
    <div
      className={cx(
        "comma-stillfail-panel comma-asc-panel",
        entering && "comma-asc-enter"
      )}
      data-testid="asc-panel"
      data-view={view}
      onAnimationEnd={(event) => {
        if (event.target === event.currentTarget) setEntering(false);
      }}
    >
      <header className="comma-stillfail-header">
        <div className="comma-stillfail-header-main">
          <AscAppSwitcher
            app={app}
            apps={apps}
            onSwitch={(id) =>
              call("asc.defaultApp.set", { workspace, app: id }).then(() => undefined)
            }
            size="header"
          />
        </div>
        <div className="comma-stillfail-header-actions">
          {meta ? (
            <TitleSwap
              aria-live="polite"
              className={cx(
                "whitespace-nowrap text-xs tabular-nums",
                staleAfterFailure && !reading
                  ? "text-warning-primary"
                  : "text-quaternary"
              )}
              text={meta}
            />
          ) : null}
          {showsData ? (
            <RightSidebarToolbarButton
              aria-busy={reading}
              aria-label={messages.asc_refresh()}
              disabled={reading}
              onClick={refresh}
              title={messages.asc_refresh()}
            >
              <ReloadIcon
                className={reading ? "size-4 motion-safe:animate-spin" : "size-4"}
              />
            </RightSidebarToolbarButton>
          ) : null}
        </div>
      </header>
      {showsData && value?.data ? (
        <ScrollArea className="min-h-0 flex-1">
          <div
            aria-label={entry.title(messages)}
            className="mx-auto flex w-full max-w-[640px] flex-col gap-2xl px-lg pb-4xl pt-xl"
            data-asc-body=""
          >
            <AscAppNameContext.Provider value={app?.name ?? ""}>
              <AscViewBody
                country={country}
                onCountryChange={setCountry}
                status={ready}
                onOpenTask={onOpenTask}
                value={value}
                workspace={workspace}
              />
            </AscAppNameContext.Provider>
          </div>
        </ScrollArea>
      ) : problem === "plugin_disabled" ? (
        <AscStateMessage
          action={
            <Button
              hierarchy="secondary-gray"
              onPress={() => void navigate({ to: "/plugins" })}
              size="medium"
            >
              {messages.asc_shell_open_plugins()}
            </Button>
          }
          body={messages.asc_disabled()}
          title={messages.asc_shell_disabled_title()}
        />
      ) : loadFailedFromCatalog ? (
        <AscStateMessage
          action={
            <Button
              hierarchy="secondary-gray"
              onPress={() =>
                void call("plugins.refresh", { workspace }).catch(() => undefined)
              }
              size="medium"
            >
              {messages.asc_retry()}
            </Button>
          }
          body={messages.asc_shell_load_failed_body()}
          title={messages.asc_shell_load_failed_title()}
        />
      ) : !value || value.status === "loading" || value.reading ? (
        <AscLoading label={entry.title(messages)} />
      ) : signIn ? (
        <AscConnect
          again={problem === "reauthorization_required"}
          onOpenTask={onOpenTask}
          workspace={workspace}
        />
      ) : (
        <AscStateMessage
          action={
            <Button hierarchy="secondary-gray" onPress={refresh} size="medium">
              {messages.asc_retry()}
            </Button>
          }
          body={messages.asc_shell_load_failed_body()}
          title={messages.asc_shell_load_failed_title()}
        />
      )}
    </div>
  );
}

function AscViewBody({
  value,
  status,
  workspace,
  country,
  onCountryChange,
  onOpenTask,
}: {
  value: NonNullable<ReturnType<typeof useTopic<"ascView">>["value"]>;
  status: AscStatus | undefined;
  workspace: string;
  country: string;
  onCountryChange: (country: string) => void;
  onOpenTask: (task: AscTaskTarget) => void;
}) {
  const connect = useAscConnect(workspace, onOpenTask);
  if (!value.data) return null;
  return value.view === "testflight" ? (
    <AscTestFlightView
      acting={value.acting}
      data={value.data}
      status={status}
      workspace={workspace}
    />
  ) : value.view === "aso" ? (
    <AscAsoView
      country={country}
      data={value.data}
      onCountryChange={onCountryChange}
      workspace={workspace}
    />
  ) : value.view === "app-review" ? (
    <AscReviewView data={value.data} workspace={workspace} />
  ) : value.view === "sales-reports" ? (
    <AscSalesView data={value.data} onReconnect={connect.start} />
  ) : value.view === "xcode-cloud" ? (
    <AscXcodeCloudView acting={value.acting} data={value.data} workspace={workspace} />
  ) : value.view === "app-info" ? (
    <AscAppInfoView data={value.data} />
  ) : value.view === "iap" ? (
    <AscIapView data={value.data} />
  ) : (
    <AscAppClipsView data={value.data} status={status} workspace={workspace} />
  );
}
