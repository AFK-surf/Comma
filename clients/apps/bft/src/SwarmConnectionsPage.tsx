import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Dropdown } from "@comma/ui/components/dropdown";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { SearchIcon } from "@comma/ui/components/icons";
import { Toggle } from "@comma/ui/components/toggle";
import { Dialog } from "@comma/ui/components/dialog";
import { QRCodeSVG } from "qrcode.react";
import { useCallback, useEffect, useId, useRef, useState, type ReactNode } from "react";
import { memberScopes, qqMenuScopes, type BftQqMenuItem } from "./api";
import type {
  BftApi,
  BftGrantDays,
  BftMemberGrant,
  BftMemberProvider,
  BftMemberScope,
  BftRunChecks,
  BftSignalClaim,
  BftSlackCredentials,
  BftSlackInbound,
  BftSlackManifest,
  BftSwarmConnections,
  BftTailnetSection,
} from "./api";
import { useConnectionConfirm } from "./connectionConfirm";
import { CodeBlock, CopyButton, DialogError, writeErrorMessage } from "./dialogs";
import { showFlash } from "./flash";
import { PersonPicker } from "./DataPolicyPage";
import { formatDateTime, formatInteger, formatRelative, humanize } from "./format";
import type { CoverageConnection } from "./groupCoverageApi";
import { messages } from "./messages";
import { orgHref, projectHref } from "./navSpec";
import { useApi, useLastReady, type Resource } from "./resource";
import { navigate, spaLinkClick, useSearch } from "./router";
import {
  FieldError,
  FormDialog,
  FormSection,
  SecretField,
  SettingsPage,
  TextField,
  useConfirm,
  useWrite,
} from "./settingsForm";
import { StaleNotice } from "./states";
import { RowMenu, type RowAction } from "./SwarmDevicesPage";
import { oauthFailed } from "./SwarmPluginsPage";

const t = messages.swarmConnections;

type Data = BftSwarmConnections;
type Feishu = NonNullable<Data["messaging"]["feishu"]>;
type Slack = NonNullable<Data["messaging"]["slack"]>;
type Lark = NonNullable<Data["messaging"]["lark"]>;
type Qq = NonNullable<Data["messaging"]["qq"]>;
type Telegram = NonNullable<Data["messaging"]["telegram"]>;
type Wecom = NonNullable<Data["messaging"]["wecom"]>;
type Tone = "ok" | "warn" | "error" | "neutral";

/** The messaging sections a `?provider=` address scrolls to. */
export const messagingProviders = [
  "feishu",
  "lark",
  "slack",
  "qq",
  "telegram",
  "wecom",
  "signal",
] as const;

/** The section a `?provider=` deep link names, if it is one of this page's. */
export function providerSection(search: string) {
  const provider = new URLSearchParams(search).get("provider");
  return (messagingProviders as readonly string[]).includes(provider ?? "")
    ? provider
    : null;
}

const routeTones: Record<Feishu["route"]["status"], Tone> = {
  ready: "ok",
  disabled: "error",
  missing_router: "warn",
  not_connected: "neutral",
  unknown: "warn",
};

// Reasons a check is still settling rather than waiting on a person.
const pendingReasons = new Set([
  "calendar_initial_sync_pending",
  "calendar_enrollment_retrying",
  "calendar_source_maintenance_retrying",
]);

type Gate = BftRunChecks["checks"]["gates"][number];

/** A check's status word: a retrying calendar check is pending, not manual. */
export function gateStatus(gate: Pick<Gate, "status" | "reason_class">) {
  if (gate.status === "needs_manual" && pendingReasons.has(gate.reason_class ?? ""))
    return "pending";
  return ["ok", "needs_manual", "fail", "skipped"].includes(gate.status)
    ? gate.status
    : "skipped";
}

const gateTones: Record<string, Tone> = {
  ok: "ok",
  pending: "warn",
  needs_manual: "warn",
  fail: "error",
  skipped: "neutral",
};

/** An evidence value as text: lists of words joined, anything else as JSON. */
export function evidenceText(value: unknown): string {
  if (typeof value === "string") return value;
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  if (Array.isArray(value) && value.every((item) => typeof item === "string"))
    return value.join(", ");
  return JSON.stringify(value);
}

const evidenceRows = (evidence: Record<string, unknown>) =>
  Object.entries(evidence).filter(
    ([, value]) =>
      value !== null &&
      value !== "" &&
      !(Array.isArray(value) && value.length === 0) &&
      !(
        typeof value === "object" &&
        !Array.isArray(value) &&
        Object.keys(value).length === 0
      )
  );

const providerLabel = (provider: string) => t.providers[provider] ?? humanize(provider);
const toolkitLabel = (toolkit: string) =>
  t.toolkits[toolkit]?.label ?? humanize(toolkit);

function Status({ tone, children }: { tone: Tone; children: ReactNode }) {
  return (
    <span className="bft-status" data-tone={tone}>
      <span className="bft-truncate">{children}</span>
    </span>
  );
}

interface Writes {
  org: string;
  project: string;
  manage: boolean;
  orgAdmin: boolean;
  coverage: Data["group_coverage"];
  /**
   * Says `notice` in the section the write was made in and reads the page
   * again; settles when that read ends. A failed read keeps the last data and
   * says it may be out of date.
   */
  notify: (notice: string, section?: string) => Promise<void>;
  fail: (error: unknown, section?: string) => void;
}

/** `writes` whose notices and refusals show in the section `section`. */
const inSection = (writes: Writes, section: string): Writes => ({
  ...writes,
  notify: (notice) => writes.notify(notice, section),
  fail: (error) => writes.fail(error, section),
});

/**
 * An Agent Swarm's connections: where people reach it (Feishu, Lark, Slack, QQ, Telegram,
 * WeCom and Signal), the third-party accounts its agents act with (managed OAuth
 * and Composio), and the organization's Tailscale network its agents reach.
 * Swarm admins connect and change them; everyone else reads.
 * `?provider=feishu|lark|slack|qq|telegram|wecom|signal` opens the page at that messaging section.
 */
export function SwarmConnectionsPage({
  org,
  project,
  first,
  onRetry,
  onReread,
}: {
  org: string;
  project: string;
  first: Resource<Data>;
  onRetry: () => void;
  /** Reads the page again; settles when that read has ended. */
  onReread: () => Promise<void>;
}) {
  const { data, resource, stale } = useLastReady(first);
  const path = projectHref(org, project, "/connections");
  // A write's notice shows in its section at once; the page is read again,
  // and a dialog that made the write stays open until that read ends.
  const notify = useCallback(
    (notice: string, section?: string) => {
      showFlash({ kind: "info", text: notice, ...(section ? { section } : {}) }, path);
      return onReread();
    },
    [path, onReread]
  );
  // A refused write is said in its section, and the page is read again.
  const fail = useCallback(
    (error: unknown, section?: string) => {
      const text = writeErrorMessage(error);
      if (text)
        showFlash({ kind: "error", text, ...(section ? { section } : {}) }, path);
      onRetry();
    },
    [path, onRetry]
  );

  // The provider sends the browser back here; a failure says so once.
  useEffect(() => {
    if (!oauthFailed(window.location.search)) return;
    showFlash({ kind: "error", text: t.oauthFailed }, path);
    navigate(path, { replace: true });
  }, [path]);

  // A deep link to a messaging section scrolls there once the page is read,
  // once per address, as soon as the section is on the page.
  const search = useSearch();
  const scrolledFor = useRef<string>(undefined);
  useEffect(() => {
    if (!data || scrolledFor.current === search) return;
    const section = providerSection(search);
    const target = section ? document.getElementById(section) : null;
    if (!target) return;
    scrolledFor.current = search;
    target.scrollIntoView({ block: "start" });
  }, [data, search]);

  return (
    <SettingsPage
      description={
        data
          ? data.project.operator
            ? t.operatorDescription(data.project.name)
            : t.description(data.project.name)
          : undefined
      }
      onRetry={onRetry}
      resource={resource}
      title={t.title}
      wide
    >
      {(page) => {
        const writes: Writes = {
          org,
          project,
          manage: page.project.role === "admin",
          orgAdmin: page.org_admin,
          coverage: page.group_coverage,
          notify,
          fail,
        };
        return (
          <>
            {stale ? <StaleNotice onRetry={onRetry} /> : null}
            {page.project.operator ? (
              <OperatorConnections
                onReread={onReread}
                onRetry={onRetry}
                page={page}
                writes={writes}
              />
            ) : (
              <SwarmConnections
                onReread={onReread}
                onRetry={onRetry}
                page={page}
                writes={writes}
              />
            )}
          </>
        );
      }}
    </SettingsPage>
  );
}

interface PageProps {
  page: Data;
  writes: Writes;
  onRetry: () => void;
  onReread: () => Promise<void>;
}

/** An ordinary Swarm's connections: every channel, its accounts and its network. */
function SwarmConnections({ page, writes, onRetry, onReread }: PageProps) {
  return (
    <div className="bft-settings-grid">
      <Group note={t.messagingNote} title={t.messagingTitle}>
        {page.messaging.status === "ok" ? (
          <>
            {page.messaging.feishu ? (
              <FeishuSection
                feishu={page.messaging.feishu}
                swarm={page.project.name}
                writes={inSection(writes, "feishu")}
              />
            ) : null}
            {page.messaging.lark ? (
              <LarkSection
                lark={page.messaging.lark}
                writes={inSection(writes, "lark")}
              />
            ) : null}
            {page.messaging.slack ? (
              <SlackSection
                slack={page.messaging.slack}
                writes={inSection(writes, "slack")}
              />
            ) : null}
          </>
        ) : (
          <SectionState onRetry={onRetry} status={page.messaging.status} />
        )}
        <OtherChannels page={page} writes={writes} />
      </Group>
      <Group note={t.accountsNote} title={t.accountsTitle}>
        <AccountTools onRetry={onRetry} page={page} writes={writes} />
      </Group>
      <Group note={t.networkNote} title={t.networkTitle}>
        <TailnetSection
          onReread={onReread}
          onRetry={onRetry}
          tailnet={page.tailnet}
          writes={inSection(writes, "tailnet")}
        />
      </Group>
    </div>
  );
}

/** The channels that are not an AI coworker's own: QQ, Telegram, WeCom and Signal. */
function OtherChannels({
  page,
  writes,
  aside = false,
}: Pick<PageProps, "page" | "writes"> & {
  /** On an AI coworker's page: they are not its chats, and take no new connect. */
  aside?: boolean;
}) {
  const messaging = page.messaging.status === "ok" ? page.messaging : null;
  return (
    <>
      {messaging?.qq ? (
        <QqSection aside={aside} qq={messaging.qq} writes={inSection(writes, "qq")} />
      ) : null}
      {messaging?.telegram ? (
        <TelegramSection
          aside={aside}
          telegram={messaging.telegram}
          writes={inSection(writes, "telegram")}
        />
      ) : null}
      {messaging?.wecom ? (
        <WecomSection
          aside={aside}
          wecom={messaging.wecom}
          writes={inSection(writes, "wecom")}
        />
      ) : null}
      <SignalSection
        aside={aside}
        signal={page.signal}
        writes={inSection(writes, "signal")}
      />
    </>
  );
}

/** The accounts the agents act with: managed OAuth and Composio. */
function AccountTools({
  page,
  writes,
  onRetry,
  coworker,
}: Omit<PageProps, "onReread"> & { coworker?: string }) {
  return (
    <>
      <AccountsSection
        accounts={page.accounts}
        coworker={coworker}
        onRetry={onRetry}
        writes={inSection(writes, "accounts")}
      />
      <ComposioSection
        composio={page.composio}
        coworker={coworker}
        writes={inSection(writes, "composio")}
      />
    </>
  );
}

/** The connects that are not disabled. */
const enabledConnects = <T extends { disabled: boolean }>(connects: T[] | undefined) =>
  (connects ?? []).filter((connect) => !connect.disabled);

/** A Feishu or Lark connect that is on and whose messages reach the Swarm. */
const routed = (provider: Feishu | Lark | null | undefined) =>
  enabledConnects(provider?.connects).length > 0 && provider?.route.status === "ready";

/** An AI coworker's own chat platforms, in the order the page offers them. */
const operatorProviders = ["slack", "feishu", "lark"] as const;
type OperatorProvider = (typeof operatorProviders)[number];

/**
 * Sets a mark when the admin opens an install in another tab; the page is
 * read once when the admin comes back to this tab (focus or visibility),
 * with no timer.
 */
function useReadOnReturn(onReread: () => Promise<void>) {
  const away = useRef(false);
  useEffect(() => {
    const back = () => {
      if (document.visibilityState === "hidden" || !away.current) return;
      away.current = false;
      void onReread();
    };
    window.addEventListener("focus", back);
    document.addEventListener("visibilitychange", back);
    return () => {
      window.removeEventListener("focus", back);
      document.removeEventListener("visibilitychange", back);
    };
  }, [onReread]);
  return useCallback(() => {
    away.current = true;
  }, []);
}

/**
 * An AI coworker's connections. The steps to start working with it come
 * first: connect one chat (Slack, Feishu or Lark), Day 1, then add it to
 * groups. Under them, its chats: the ones in use in full, the others as one
 * row each to connect. Its accounts and network sit beside; the channels that
 * are not its own fold away and open when one is in use or linked to.
 */
function OperatorConnections({ page, writes, onRetry, onReread }: PageProps) {
  const messaging = page.messaging.status === "ok" ? page.messaging : null;
  const armReturn = useReadOnReturn(onReread);
  const linked = providerSection(useSearch());
  const [opened, setOpened] = useState<OperatorProvider[]>([]);
  const inUse = (provider: OperatorProvider) =>
    (messaging?.[provider]?.connects.length ?? 0) > 0 ||
    linked === provider ||
    opened.includes(provider);
  const shown = operatorProviders.filter((provider) => messaging?.[provider]);
  const full = shown.filter(inUse);
  const chatReady =
    enabledConnects(messaging?.slack?.connects).some((connect) => connect.installed) ||
    routed(messaging?.feishu) ||
    routed(messaging?.lark);
  const choices = shown.filter((provider) => !inUse(provider));
  const name = page.project.name;

  const otherInUse =
    ["qq", "telegram", "wecom", "signal"].includes(linked ?? "") ||
    [messaging?.qq, messaging?.telegram, messaging?.wecom].some(
      (provider) => (provider?.connects.length ?? 0) > 0
    ) ||
    page.signal.bindings.length > 0;
  // The person's own toggle stands across reads; a channel coming into use opens it.
  const [otherOpen, setOtherOpen] = useState(otherInUse);
  useEffect(() => {
    if (otherInUse) setOtherOpen(true);
  }, [otherInUse]);

  return (
    <>
      <OperatorSteps name={name} onInstall={armReturn} page={page} writes={writes} />
      <div className="bft-settings-grid">
        <Group
          note={
            page.project.operator_paused
              ? t.operatorChatsPausedNote(name)
              : chatReady
                ? t.operatorChatsNote(name)
                : t.operatorChatsPendingNote(name)
          }
          title={t.operatorChatsTitle}
        >
          {messaging ? (
            <>
              {full.map((provider) =>
                provider === "feishu" && messaging.feishu ? (
                  <FeishuSection
                    feishu={messaging.feishu}
                    key={provider}
                    paused={page.project.operator_paused}
                    plain
                    swarm={name}
                    writes={inSection(writes, "feishu")}
                  />
                ) : provider === "lark" && messaging.lark ? (
                  <LarkSection
                    key={provider}
                    lark={messaging.lark}
                    paused={page.project.operator_paused}
                    plain
                    writes={inSection(writes, "lark")}
                  />
                ) : provider === "slack" && messaging.slack ? (
                  <SlackSection
                    key={provider}
                    onInstall={armReturn}
                    paused={page.project.operator_paused}
                    plain
                    slack={messaging.slack}
                    writes={inSection(writes, "slack")}
                  />
                ) : null
              )}
              {choices.length > 0 ? (
                <ChannelChoices
                  first={full.length === 0}
                  paused={page.project.operator_paused}
                  messaging={messaging}
                  onOpen={(provider) => setOpened((list) => [...list, provider])}
                  providers={choices}
                  writes={writes}
                />
              ) : null}
            </>
          ) : (
            <SectionState onRetry={onRetry} status={page.messaging.status} />
          )}
          <details
            className="bft-disclosure bft-more-channels"
            onToggle={(event) => setOtherOpen(event.currentTarget.open)}
            open={otherOpen}
          >
            <summary>{t.moreChannels}</summary>
            <p className="bft-form-section-note bft-other-channels-note">
              {t.otherChannelsNote(name)}
            </p>
            <OtherChannels aside page={page} writes={writes} />
          </details>
        </Group>
        <div className="bft-connections-column">
          <Group note={t.operatorAccountsNote(name)} title={t.operatorAccountsTitle}>
            <AccountTools
              coworker={name}
              onRetry={onRetry}
              page={page}
              writes={writes}
            />
          </Group>
          <Group note={t.operatorNetworkNote(name)} title={t.networkTitle}>
            <TailnetSection
              coworker={name}
              onReread={onReread}
              onRetry={onRetry}
              tailnet={page.tailnet}
              writes={inSection(writes, "tailnet")}
            />
          </Group>
        </div>
      </div>
    </>
  );
}

type StepState = "done" | "now" | "later" | "paused";

/** One step of starting work with an AI coworker. */
function Step({
  index,
  title,
  state,
  status,
  children,
}: {
  index: number;
  title: string;
  state: StepState;
  status: ReactNode;
  children: ReactNode;
}) {
  return (
    <li className="bft-operator-step" data-state={state}>
      <p className="bft-operator-step-title">
        <span className="bft-operator-step-index">{index}</span>
        {title}
      </p>
      {status}
      <div className="bft-operator-step-body">{children}</div>
    </li>
  );
}

/**
 * The three steps to start working with an AI coworker, each with what is
 * done and what is next: connect one chat, Day 1 (it starts by itself once a
 * chat is ready, and stays started), and adding it to groups. Paused, the
 * last two say only that it is paused. A member reads them with no actions.
 */
function OperatorSteps({
  page,
  name,
  writes,
  onInstall,
}: {
  page: Data;
  name: string;
  writes: Writes;
  onInstall: () => void;
}) {
  const messaging = page.messaging.status === "ok" ? page.messaging : null;
  const { manage, org, project } = writes;
  const all = messaging?.slack?.connects ?? [];
  const namesakes = slackNamesakes(all);
  const label = (connect: Slack["connects"][number]) =>
    slackName(all, connect.connect_id, namesakes);
  const slack = enabledConnects(all);
  const installed = slack.filter((connect) => connect.installed);
  const awaiting = slack.filter((connect) => !connect.installed && connect.install_url);
  const larkLike = [
    ...(routed(messaging?.feishu) ? [t.feishuTitle] : []),
    ...(routed(messaging?.lark) ? [t.larkTitle] : []),
  ];
  const ready = [
    ...installed.map((connect) => `${t.slackTitle} · ${label(connect)}`),
    ...larkLike,
  ];
  // A Feishu or Lark app that is on, but whose messages are not known to arrive.
  const notRouted = (["feishu", "lark"] as const).find(
    (provider) =>
      enabledConnects(messaging?.[provider]?.connects).length > 0 &&
      !routed(messaging?.[provider])
  );
  const notRoutedTitle = notRouted === "lark" ? t.larkTitle : t.feishuTitle;
  const unsure = notRouted ? messaging?.[notRouted]?.route.status === "unknown" : false;
  const chatReady = ready.length > 0;
  const greeted = page.project.operator_greeted;
  const paused = page.project.operator_paused;
  const autoJoin = installed.filter((connect) => connect.auto_join_public_channels);
  const badge = (
    <a className="bft-link" href={projectHref(org, project)} onClick={spaLinkClick}>
      {t.operatorBadgeLink}
    </a>
  );

  const chatStatus: [Tone, string] = !messaging
    ? [
        "neutral",
        page.messaging.status === "preparing" ? t.stepChatPreparing : t.stepChatUnread,
      ]
    : chatReady
      ? ["ok", t.stepChatDone]
      : awaiting.length > 0
        ? ["warn", t.stepChatAwaiting]
        : notRouted
          ? ["warn", unsure ? t.stepChatUnsure : t.stepChatStuck]
          : ["neutral", t.stepChatNone];

  return (
    <section aria-labelledby="bft-operator-steps" className="bft-operator-start">
      <h2 id="bft-operator-steps">{t.operatorStepsTitle(name)}</h2>
      <ol className="bft-operator-steps">
        <Step
          index={1}
          state={chatReady ? "done" : "now"}
          status={<Status tone={chatStatus[0]}>{chatStatus[1]}</Status>}
          title={t.stepChat}
        >
          {!messaging ? (
            <p>
              {page.messaging.status === "preparing"
                ? t.stepChatPreparingBody
                : t.stepChatUnreadBody}
            </p>
          ) : null}
          {chatReady ? <p>{ready.join(t.listSeparator)}</p> : null}
          {awaiting.length > 0 ? (
            <>
              <p>
                {manage
                  ? t.stepChatAwaitingBody(awaiting.map(label).join(t.listSeparator))
                  : t.stepChatAwaitingMember(awaiting.map(label).join(t.listSeparator))}
              </p>
              {manage
                ? awaiting.map((connect) => (
                    <a
                      className={
                        chatReady
                          ? "bft-btn bft-btn-sm"
                          : "bft-btn bft-btn-sm bft-btn-primary"
                      }
                      href={connect.install_url ?? undefined}
                      key={connect.connect_id}
                      onClick={onInstall}
                      rel="noopener noreferrer"
                      target="_blank"
                    >
                      {awaiting.length > 1
                        ? t.authorizeAppInSlack(label(connect))
                        : t.authorizeInSlack}
                    </a>
                  ))
                : null}
            </>
          ) : null}
          {messaging && !chatReady && awaiting.length === 0 ? (
            <p>
              {notRouted
                ? manage
                  ? unsure
                    ? t.stepChatUnsureBody(notRoutedTitle)
                    : t.stepChatStuckBody(notRoutedTitle)
                  : t.stepChatNotRoutedMember(notRoutedTitle)
                : manage
                  ? t.stepChatNoneBody
                  : t.stepChatNoneMember}
            </p>
          ) : null}
        </Step>
        {paused ? (
          <li className="bft-operator-step bft-operator-step-wide" data-state="paused">
            <p className="bft-operator-step-title">{t.stepPausedTitle}</p>
            <Status tone="warn">{t.stepPaused}</Status>
            <div className="bft-operator-step-body">
              <p>{manage ? t.stepPausedBody(name) : t.stepPausedMember(name)}</p>
              {manage ? (
                <a
                  className="bft-link"
                  href={projectHref(org, project)}
                  onClick={spaLinkClick}
                >
                  {t.stepPausedLink}
                </a>
              ) : null}
            </div>
          </li>
        ) : (
          <>
            <Step
              index={2}
              state={greeted ? "done" : chatReady ? "now" : "later"}
              status={
                <Status tone={greeted ? "ok" : "neutral"}>
                  {greeted
                    ? t.stepDay1Started
                    : chatReady
                      ? t.stepDay1Starting
                      : t.stepWaitsForChat}
                </Status>
              }
              title={t.stepDay1}
            >
              {greeted || chatReady ? (
                <>
                  <p>
                    {installed.length > 0
                      ? t.stepDay1SlackBody(name)
                      : t.stepDay1Body(name)}
                  </p>
                  {badge}
                </>
              ) : (
                <p>{t.stepDay1Later(name)}</p>
              )}
            </Step>
            <Step
              index={3}
              state={chatReady ? "now" : "later"}
              status={
                <Status tone="neutral">
                  {chatReady ? t.stepGroupsNow : t.stepWaitsForChat}
                </Status>
              }
              title={t.stepGroups}
            >
              {chatReady ? (
                <>
                  {installed.map((connect) =>
                    connect.bot_username ? (
                      <p key={connect.connect_id}>
                        {t.stepGroupsSlack}{" "}
                        <code className="bft-operator-command">
                          /invite @{connect.bot_username}
                        </code>
                      </p>
                    ) : (
                      <p key={connect.connect_id}>
                        {t.stepGroupsSlackApp(connect.app_name ?? label(connect))}
                      </p>
                    )
                  )}
                  {larkLike.length > 0 ? (
                    <p>{t.stepGroupsLark(larkLike.join(t.listSeparator))}</p>
                  ) : null}
                  {installed.length > 0 ? (
                    <p className="bft-operator-step-aside">
                      {autoJoin.length > 0
                        ? t.stepGroupsAutoJoin(
                            autoJoin.map(label).join(t.listSeparator),
                            manage
                          )
                        : t.stepGroupsNoAutoJoin}
                    </p>
                  ) : null}
                </>
              ) : (
                <p>{t.stepGroupsLater(name)}</p>
              )}
            </Step>
          </>
        )}
      </ol>
    </section>
  );
}

/**
 * An AI coworker's chat platforms not connected yet, one row each: what it
 * is, and the one action that connects it. "Other ways" opens the platform's
 * whole section for the less common ways.
 */
function ChannelChoices({
  providers,
  messaging,
  writes,
  first,
  paused,
  onOpen,
}: {
  providers: OperatorProvider[];
  messaging: Data["messaging"];
  writes: Writes;
  /** No chat platform is in use yet. */
  first: boolean;
  /** The AI coworker is paused: connecting does not start chat now. */
  paused: boolean;
  onOpen: (provider: OperatorProvider) => void;
}) {
  const [dialog, setDialog] = useState<OperatorProvider>();
  const close = () => setDialog(undefined);
  const titles = { slack: t.slackTitle, feishu: t.feishuTitle, lark: t.larkTitle };
  return (
    <section aria-labelledby="bft-channel-choices" className="bft-channel-choices">
      <h3 className="bft-field-label" id="bft-channel-choices">
        {first ? t.choicesFirst : t.choicesMore}
      </h3>
      <ul className="bft-list">
        {providers.map((provider) => (
          <li
            className="bft-setting-row bft-channel-choice"
            id={provider}
            key={provider}
          >
            <span className="bft-setting-row-main">
              <span className="bft-channel-choice-name">{titles[provider]}</span>
              <span className="bft-setting-row-sub">
                {(paused ? t.choicePausedNotes : t.choiceNotes)[provider]}
              </span>
            </span>
            {writes.manage ? (
              <span className="bft-actions">
                {provider === "slack" ? null : (
                  <Button
                    hierarchy="tertiary-gray"
                    onPress={() => onOpen(provider)}
                    size="xs"
                  >
                    {t.otherWays}
                  </Button>
                )}
                <Button
                  hierarchy="secondary-gray"
                  onPress={() => setDialog(provider)}
                  size="xs"
                >
                  {provider === "slack" ? t.addSlack : t.scanToConnect}
                </Button>
              </span>
            ) : (
              <Status tone="neutral">{t.notConnected}</Status>
            )}
          </li>
        ))}
      </ul>
      {dialog === "slack" && messaging.slack ? (
        <SlackDialog
          onClose={close}
          onCreated={(notice) => writes.notify(notice, "slack").then(close)}
          slack={messaging.slack}
          writes={inSection(writes, "slack")}
        />
      ) : dialog === "feishu" || dialog === "lark" ? (
        <ScanDialog
          onClose={close}
          onConnected={(notice) => {
            close();
            void writes.notify(notice, dialog);
          }}
          platform={dialog}
          writes={inSection(writes, dialog)}
        />
      ) : null}
    </section>
  );
}

/** A connect's name, with its id when another connect of `connects` has the same name. */
function sameNamed<T extends { connect_id: string }>(
  connects: T[],
  name: (connect: T) => string,
  connect: T
) {
  const label = name(connect);
  const twins = connects.filter((item) => name(item) === label).length;
  return twins > 1 && label !== connect.connect_id
    ? `${label} · ${connect.connect_id}`
    : label;
}

/** What a Feishu or Lark route that is not ready means, and what an admin can do. */
function RouteNext({
  status,
  manage,
}: {
  status: Feishu["route"]["status"];
  manage: boolean;
}) {
  return (
    <>
      {t.plainRouteNext[status]} {manage ? t.plainRouteAdmin[status] : t.routeAskAdmin}
    </>
  );
}

/** A connect's group coverage for an AI coworker's admin, only once it has been read. */
function PlainCoverage({
  connect,
  writes,
}: {
  connect: { connect_id: string; disabled: boolean };
  writes: Writes;
}) {
  const coverage = writes.coverage?.[connect.connect_id];
  if (!writes.manage || connect.disabled || !coverage) return null;
  return <ConnectionCoverage coverage={coverage} />;
}

/** A titled column of sections. */
function ConnectionCoverage({
  coverage,
}: {
  coverage: CoverageConnection | undefined;
}) {
  const words = messages.groupCoverage;

  return (
    <span className="bft-setting-row-sub bft-connection-coverage">
      {coverage ? (
        <>
          <span>{words.sync[coverage.state]}</span>
          <span>
            {coverage.state === "synced"
              ? words.connectionCount(formatInteger(coverage.count))
              : coverage.state === "observed_only"
                ? words.groupCount(formatInteger(coverage.count))
                : words.observedCount(formatInteger(coverage.count))}
          </span>
          {coverage.provider === "wecom" ? <span>{words.activeWindow}</span> : null}
        </>
      ) : (
        words.unavailable
      )}
    </span>
  );
}

function Group({
  title,
  note,
  children,
}: {
  title: string;
  note: string;
  children: ReactNode;
}) {
  const id = useId();
  return (
    <section aria-labelledby={id} className="bft-connections-group">
      <div className="bft-connections-group-head">
        <h2 id={id}>{title}</h2>
        <p>{note}</p>
      </div>
      {children}
    </section>
  );
}

/** A runtime section that could not be read, said quietly with a retry. */
function SectionState({
  status,
  onRetry,
}: {
  status: "preparing" | "unavailable" | "ok";
  onRetry: () => void;
}) {
  return (
    <output className="bft-quiet-row bft-connections-state">
      <p className="bft-quiet bft-quiet-inline">
        {status === "preparing" ? t.preparing : t.unavailable}
      </p>
      <button className="bft-btn bft-btn-sm" onClick={onRetry} type="button">
        {messages.states.retry}
      </button>
    </output>
  );
}

const flags = (pairs: [string, boolean][]) =>
  pairs.map(([name, on]) => t.flag(name, on)).join(" · ");

const relative = (iso: string | null) => (iso && formatRelative(iso)) || null;

// ---- Feishu ----

/**
 * A Feishu, Lark, Slack, QQ, Telegram or WeCom connect's writes: `extra`
 * first, then turn it on or off, or delete it after confirming. `name` says
 * which connect (its id by default).
 */
function ConnectMenu({
  connect,
  writes,
  onAsk,
  name,
  extra = [],
}: {
  connect: { connect_id: string; disabled: boolean };
  writes: Writes;
  onAsk: ReturnType<typeof useConfirm>["ask"];
  name?: string;
  extra?: RowAction[];
}) {
  const api = useApi();
  const { org, project } = writes;
  const id = connect.connect_id;
  return (
    <RowMenu
      items={[
        ...extra,
        {
          id: connect.disabled ? "enable" : "disable",
          label: connect.disabled ? t.enable : t.disable,
          onAction: () =>
            void api
              .setImConnectEnabled(org, project, id, connect.disabled)
              .then(({ notice }) => writes.notify(notice), writes.fail),
        },
        {
          id: "delete",
          label: t.delete,
          destructive: true,
          onAction: () =>
            onAsk({
              title: t.deleteTitle,
              description: t.deleteBody(name ?? id),
              confirmLabel: t.delete,
              action: () =>
                api
                  .deleteImConnect(org, project, id)
                  .then(({ notice }) => writes.notify(notice)),
            }),
        },
      ]}
      name={name ?? id}
    />
  );
}

/**
 * The Swarm's Feishu apps. `plain` (an AI coworker) names each app, says the
 * route in plain words with no route details, and keeps the request URL,
 * secrets and members under "More settings".
 */
function FeishuSection({
  feishu,
  swarm,
  writes,
  plain = false,
  paused = false,
}: {
  feishu: Feishu;
  swarm: string;
  writes: Writes;
  plain?: boolean;
  /** The AI coworker is paused: it does not reply here now. */
  paused?: boolean;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const checks = useWrite();
  // A result belongs to the page read it ran on; any later read clears it.
  const [ran, setRan] = useState<{ from: Feishu; checks: BftRunChecks }>();
  const result = ran?.from === feishu ? ran.checks : undefined;
  const [scanning, setScanning] = useState(false);
  const [updating, setUpdating] = useState<string>();
  const { org, project, manage } = writes;
  const route = feishu.route;

  return (
    <FormSection
      action={
        <span className="bft-actions">
          <Status tone={routeTones[route.status]}>
            {(plain ? t.plainRoutes : t.routeStatuses)[route.status]}
          </Status>
          {manage ? (
            <Button
              hierarchy={plain ? "secondary-gray" : "primary"}
              onPress={() => setScanning(true)}
              size="xs"
            >
              {t.scanFeishu}
            </Button>
          ) : null}
        </span>
      }
      description={
        plain
          ? paused
            ? t.plainPausedNote
            : routed(feishu)
              ? t.plainFeishuNote
              : t.plainFeishuPending
          : t.feishuNote
      }
      id="feishu"
      level={3}
      title={t.feishuTitle}
    >
      {feishu.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.feishuEmpty}</p>
      ) : (
        <ul aria-label={t.feishuConnects} className="bft-list bft-connects">
          {feishu.connects.map((connect) => {
            const details = (
              <>
                {connect.webhook_url ? (
                  <div className="bft-connect-url">
                    <span className="bft-field-label">{t.webhookUrl}</span>
                    <span className="bft-mono bft-truncate" title={connect.webhook_url}>
                      {connect.webhook_url}
                    </span>
                    <CopyButton
                      label={messages.common.copyLabel(t.webhookUrl)}
                      text={connect.webhook_url}
                    />
                  </div>
                ) : null}
                <span className="bft-setting-row-sub">
                  {connect.events === "socket"
                    ? t.feishuSocket
                    : flags([
                        [t.secret, connect.app_secret_configured],
                        [t.verification, connect.verification_token_configured],
                        [t.encryption, connect.encrypt_key_configured],
                      ])}
                </span>
              </>
            );
            if (plain) {
              const named = (item: Feishu["connects"][number]) =>
                feishu.apps.find((orgApp) => orgApp.app_id === item.app_id)?.name ??
                item.app_id ??
                item.connect_id;
              const app = named(connect);
              const appName = sameNamed(feishu.connects, named, connect);
              return (
                <li className="bft-connect" key={connect.connect_id}>
                  <div className="bft-connect-head">
                    <span className="bft-connect-main">
                      <span className="bft-connect-title">
                        <span className="bft-truncate">{app}</span>
                        <Status tone={connect.disabled ? "error" : "ok"}>
                          {connect.disabled
                            ? t.disabledState
                            : (t.connectStatuses[connect.status] ??
                              humanize(connect.status))}
                        </Status>
                      </span>
                      <PlainCoverage connect={connect} writes={writes} />
                    </span>
                    {manage ? (
                      <ConnectMenu
                        connect={connect}
                        name={appName}
                        onAsk={confirm.ask}
                        writes={writes}
                      />
                    ) : null}
                  </div>
                  <MissingScopes
                    connect={connect}
                    manage={manage}
                    onUpdate={() => setUpdating(connect.connect_id)}
                  />
                  <details className="bft-disclosure bft-connect-more">
                    <summary>{t.moreSettings}</summary>
                    {details}
                    <ConnectMembers
                      connect={connect}
                      provider="feishu"
                      writes={writes}
                    />
                  </details>
                </li>
              );
            }
            return (
              <li className="bft-connect" key={connect.connect_id}>
                <div className="bft-connect-head">
                  <span className="bft-connect-main">
                    <span className="bft-mono bft-truncate">{connect.connect_id}</span>
                    <span className="bft-setting-row-sub">
                      {[
                        connect.disabled
                          ? t.disabledState
                          : (t.connectStatuses[connect.status] ??
                            humanize(connect.status)),
                        relative(connect.updated_at)
                          ? t.updated(relative(connect.updated_at) ?? "")
                          : null,
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                    {writes.manage && !connect.disabled ? (
                      <ConnectionCoverage
                        coverage={writes.coverage?.[connect.connect_id]}
                      />
                    ) : null}
                  </span>
                  {manage ? (
                    <ConnectMenu
                      connect={connect}
                      onAsk={confirm.ask}
                      writes={writes}
                    />
                  ) : null}
                </div>
                {details}
                <MissingScopes
                  connect={connect}
                  manage={manage}
                  onUpdate={() => setUpdating(connect.connect_id)}
                />
                <ConnectMembers connect={connect} provider="feishu" writes={writes} />
              </li>
            );
          })}
        </ul>
      )}
      {plain ? (
        route.status === "ready" || feishu.connects.length === 0 ? null : (
          <p className="bft-form-section-note">
            <RouteNext manage={manage} status={route.status} />
          </p>
        )
      ) : (
        <details className="bft-disclosure">
          <summary>{t.routeDetails}</summary>
          <p className="bft-form-section-note">{t.routeExplain}</p>
          <dl className="bft-kv">
            <div>
              <dt>{t.routeSwarm}</dt>
              <dd>{swarm}</dd>
            </div>
            <div>
              <dt>{t.routeRouter}</dt>
              <dd>{route.router ?? t.noRouter}</dd>
            </div>
            <div>
              <dt>{t.routeConnect}</dt>
              <dd className="bft-mono">{route.connect_id ?? t.notCreated}</dd>
            </div>
          </dl>
          <p className="bft-form-section-note">{t.routeNext[route.status]}</p>
        </details>
      )}
      {manage && feishu.connects.length > 0 ? (
        <div className="bft-connect-checks">
          <Button
            hierarchy="secondary-gray"
            isDisabled={checks.busy}
            onPress={() =>
              checks.run(
                () => api.runFeishuChecks(org, project),
                (value) => setRan({ from: feishu, checks: value })
              )
            }
            size="xs"
          >
            {checks.busy ? t.running : t.runChecks}
          </Button>
        </div>
      ) : null}
      {checks.error ? (
        <p className="bft-dialog-error" role="alert">
          {checks.error}
        </p>
      ) : null}
      {result ? <Checks result={result} title={t.checksTitle} /> : null}
      {manage ? <FeishuConnectForm feishu={feishu} writes={writes} /> : null}
      {scanning ? (
        <ScanDialog
          onClose={() => setScanning(false)}
          onConnected={(notice) => {
            setScanning(false);
            writes.notify(notice);
          }}
          platform="feishu"
          writes={writes}
        />
      ) : null}
      {updating ? (
        <ScanDialog
          connectId={updating}
          onClose={() => setUpdating(undefined)}
          onConnected={(notice) => {
            setUpdating(undefined);
            writes.notify(notice);
          }}
          platform="feishu"
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

function FeishuConnectForm({ feishu, writes }: { feishu: Feishu; writes: Writes }) {
  const api = useApi();
  const write = useWrite();
  const [appId, setAppId] = useState(feishu.apps[0]?.app_id);
  const [name, setName] = useState("");
  const [scope, setScope] = useState<BftMemberScope>("organization");
  const chosen = feishu.apps.find((app) => app.app_id === appId) ?? feishu.apps[0];

  if (feishu.apps.length === 0) {
    return (
      <div className="bft-quiet-row bft-quiet-row-flush">
        <p className="bft-quiet bft-quiet-inline">
          {t.noFeishuApp} {writes.orgAdmin ? null : t.askOrgAdmin}
        </p>
        {writes.orgAdmin ? (
          <a
            className="bft-btn bft-btn-sm"
            href={orgHref(writes.org, "/settings/integrations#feishu")}
            onClick={spaLinkClick}
          >
            {t.setUpFeishuApp}
          </a>
        ) : null}
      </div>
    );
  }

  return (
    <div className="bft-connect-form">
      <h4 className="bft-field-label">{t.connectFeishu}</h4>
      <div className="bft-connect-fields">
        <Dropdown
          className="bft-form-field"
          disabled={write.busy}
          items={feishu.apps.map((app) => ({ id: app.app_id, label: app.name }))}
          label={t.feishuApp}
          onChange={setAppId}
          size="sm"
          {...(chosen ? { value: chosen.app_id } : {})}
        />
        <TextField
          disabled={write.busy}
          hint={t.connectNameHint}
          label={t.connectName}
          onChange={setName}
          placeholder={chosen?.name ?? ""}
          value={name}
        />
        <MemberScopeField
          disabled={write.busy}
          onChange={setScope}
          provider="feishu"
          value={scope}
        />
      </div>
      <div className="bft-form-actions">
        {write.error ? (
          <p className="bft-dialog-error" role="alert">
            {write.error}
          </p>
        ) : (
          <p className="bft-form-section-note">{t.feishuLimit}</p>
        )}
        <Button
          hierarchy="primary"
          isDisabled={!chosen || write.busy}
          onPress={() => {
            if (!chosen) return;
            write.run(
              () =>
                api.createFeishuConnect(writes.org, writes.project, {
                  app_id: chosen.app_id,
                  app_name: name.trim(),
                  member_scope: scope,
                }),
              ({ notice }) => {
                setName("");
                setScope("organization");
                return writes.notify(notice);
              }
            );
          }}
          size="sm"
        >
          {write.busy ? messages.common.working : t.connect}
        </Button>
      </div>
    </div>
  );
}

// ---- Lark ----

/**
 * The swarm's Lark apps. An app is connected with its own credentials; the
 * request URL shown on the connect is then saved in the Lark Developer
 * Console. A Feishu connect, above, takes an app of the organization instead.
 */
function LarkSection({
  lark,
  writes,
  plain = false,
  paused = false,
}: {
  lark: Lark;
  writes: Writes;
  /** An AI coworker's: the route in plain words, the rest under "More settings". */
  plain?: boolean;
  /** The AI coworker is paused: it does not reply here now. */
  paused?: boolean;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const [adding, setAdding] = useState(false);
  const [scanning, setScanning] = useState(false);
  const [updating, setUpdating] = useState<string>();
  const [checking, setChecking] = useState<string>();
  // A result belongs to the page read it ran on; any later read clears it.
  const [ran, setRan] = useState<{ from: Lark; app: string; checks: BftRunChecks }>();
  const result = ran?.from === lark ? ran : undefined;
  const [checkError, setCheckError] = useState<string>();
  const { org, project, manage } = writes;

  const runChecks = (connectId: string, app: string) => {
    setChecking(connectId);
    setCheckError(undefined);
    api.runLarkChecks(org, project, connectId).then(
      (checks) => {
        setChecking(undefined);
        setRan({ from: lark, app, checks });
      },
      (error: unknown) => {
        setChecking(undefined);
        setCheckError(writeErrorMessage(error));
      }
    );
  };

  return (
    <FormSection
      action={
        plain ? (
          <span className="bft-actions">
            <Status tone={routeTones[lark.route.status]}>
              {t.plainRoutes[lark.route.status]}
            </Status>
            {manage ? (
              <>
                <Button
                  hierarchy="tertiary-gray"
                  onPress={() => setAdding(true)}
                  size="xs"
                >
                  {t.addLarkByHand}
                </Button>
                <Button
                  hierarchy="secondary-gray"
                  onPress={() => setScanning(true)}
                  size="xs"
                >
                  {t.scanLark}
                </Button>
              </>
            ) : null}
          </span>
        ) : manage ? (
          <span className="bft-actions">
            <Button
              hierarchy="secondary-gray"
              onPress={() => setAdding(true)}
              size="xs"
            >
              {t.addLarkByHand}
            </Button>
            <Button hierarchy="primary" onPress={() => setScanning(true)} size="xs">
              {t.scanLark}
            </Button>
          </span>
        ) : (
          <Status tone={routeTones[lark.route.status]}>
            {t.routeStatuses[lark.route.status]}
          </Status>
        )
      }
      description={
        plain
          ? paused
            ? t.plainPausedNote
            : routed(lark)
              ? t.plainLarkNote
              : t.plainLarkPending
          : t.larkNote
      }
      id="lark"
      level={3}
      title={t.larkTitle}
    >
      {lark.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.larkEmpty}</p>
      ) : (
        <ul aria-label={t.larkConnects} className="bft-list bft-connects">
          {lark.connects.map((connect) => {
            const app = connect.app_name ?? connect.app_id ?? connect.connect_id;
            const appName = sameNamed(
              lark.connects,
              (item) => item.app_name ?? item.app_id ?? item.connect_id,
              connect
            );
            const details = (
              <>
                {connect.webhook_url ? (
                  <div className="bft-connect-url">
                    <span className="bft-field-label">{t.larkRequestUrl}</span>
                    <span className="bft-mono bft-truncate" title={connect.webhook_url}>
                      {connect.webhook_url}
                    </span>
                    <CopyButton
                      label={messages.common.copyLabel(t.larkRequestUrl)}
                      text={connect.webhook_url}
                    />
                  </div>
                ) : null}
                <span className="bft-setting-row-sub">
                  {connect.events === "socket"
                    ? t.larkSocket
                    : flags([
                        [t.larkAppSecret, connect.app_secret_configured],
                        [
                          t.larkVerificationToken,
                          connect.verification_token_configured,
                        ],
                        [t.larkEncryptKey, connect.encrypt_key_configured],
                      ])}
                </span>
              </>
            );
            if (plain)
              return (
                <li className="bft-connect" key={connect.connect_id}>
                  <div className="bft-connect-head">
                    <span className="bft-connect-main">
                      <span className="bft-connect-title">
                        <span className="bft-truncate">{app}</span>
                        <Status tone={connect.disabled ? "error" : "ok"}>
                          {connect.disabled
                            ? t.disabledState
                            : (t.connectStatuses[connect.status] ??
                              humanize(connect.status))}
                        </Status>
                      </span>
                      <PlainCoverage connect={connect} writes={writes} />
                    </span>
                    {manage ? (
                      <ConnectMenu
                        connect={connect}
                        extra={[
                          {
                            id: "checks",
                            label: t.runChecks,
                            disabled: checking !== undefined,
                            onAction: () => runChecks(connect.connect_id, app),
                          },
                        ]}
                        name={appName}
                        onAsk={confirm.ask}
                        writes={writes}
                      />
                    ) : null}
                  </div>
                  <MissingScopes
                    connect={connect}
                    manage={manage}
                    onUpdate={() => setUpdating(connect.connect_id)}
                  />
                  <details className="bft-disclosure bft-connect-more">
                    <summary>{t.moreSettings}</summary>
                    {connect.app_id ? (
                      <span className="bft-setting-row-sub">
                        {t.larkAppIdValue(connect.app_id)}
                      </span>
                    ) : null}
                    {details}
                    <ConnectMembers connect={connect} provider="lark" writes={writes} />
                  </details>
                </li>
              );
            return (
              <li className="bft-connect" key={connect.connect_id}>
                <div className="bft-connect-head">
                  <span className="bft-connect-main">
                    <span className="bft-connect-title">
                      <span className="bft-truncate">{app}</span>
                      <Status tone={connect.disabled ? "error" : "ok"}>
                        {connect.disabled
                          ? t.disabledState
                          : (t.connectStatuses[connect.status] ??
                            humanize(connect.status))}
                      </Status>
                    </span>
                    <span className="bft-setting-row-sub bft-truncate">
                      {[
                        connect.app_id ? t.larkAppIdValue(connect.app_id) : null,
                        relative(connect.updated_at)
                          ? t.updated(relative(connect.updated_at) ?? "")
                          : null,
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                    {writes.manage && !connect.disabled ? (
                      <ConnectionCoverage
                        coverage={writes.coverage?.[connect.connect_id]}
                      />
                    ) : null}
                  </span>
                  {manage ? (
                    <Button
                      aria-label={t.larkRunChecksFor(app)}
                      hierarchy="tertiary-gray"
                      isDisabled={checking !== undefined}
                      onPress={() => runChecks(connect.connect_id, app)}
                      size="xs"
                    >
                      {checking === connect.connect_id ? t.running : t.runChecks}
                    </Button>
                  ) : null}
                  {manage ? (
                    <ConnectMenu
                      connect={connect}
                      onAsk={confirm.ask}
                      writes={writes}
                    />
                  ) : null}
                </div>
                {details}
                <MissingScopes
                  connect={connect}
                  manage={manage}
                  onUpdate={() => setUpdating(connect.connect_id)}
                />
                <ConnectMembers connect={connect} provider="lark" writes={writes} />
              </li>
            );
          })}
        </ul>
      )}
      {checkError ? (
        <p className="bft-dialog-error" role="alert">
          {checkError}
        </p>
      ) : null}
      {result ? (
        <Checks result={result.checks} title={t.larkChecksFor(result.app)} />
      ) : null}
      {plain && lark.connects.length > 0 && lark.route.status !== "ready" ? (
        <p className="bft-form-section-note">
          <RouteNext manage={manage} status={lark.route.status} />
        </p>
      ) : null}
      {lark.connects.some((connect) => connect.events === "webhook") ? (
        <>
          <p className="bft-form-section-note">{t.larkRequestUrlHint}</p>
          <p className="bft-form-section-note">{t.larkPublishHint}</p>
        </>
      ) : null}
      {lark.scope_json && (manage || !plain) ? (
        <div className="bft-form-field">
          <h4 className="bft-field-label">{t.larkScopes}</h4>
          <ul className="bft-list bft-setting-rows">
            <li className="bft-setting-row">
              <span className="bft-setting-row-main">
                <span className="bft-truncate">{t.larkScopesPreset}</span>
                <span className="bft-setting-row-sub">{t.larkScopesHint}</span>
              </span>
              <CopyButton
                label={`${t.larkCopyScopes}: ${t.larkScopesPreset}`}
                text={lark.scope_json}
              >
                {t.larkCopyScopes}
              </CopyButton>
            </li>
          </ul>
        </div>
      ) : null}
      {scanning ? (
        <ScanDialog
          onClose={() => setScanning(false)}
          onConnected={(notice) => {
            setScanning(false);
            writes.notify(notice);
          }}
          platform="lark"
          writes={writes}
        />
      ) : null}
      {updating ? (
        <ScanDialog
          connectId={updating}
          onClose={() => setUpdating(undefined)}
          onConnected={(notice) => {
            setUpdating(undefined);
            writes.notify(notice);
          }}
          platform="lark"
          writes={writes}
        />
      ) : null}
      {adding ? (
        <LarkDialog
          onClose={() => setAdding(false)}
          onCreated={(notice) => writes.notify(notice).then(() => setAdding(false))}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

/**
 * The permissions Lark or Feishu refused a connect's app for. An app made by a
 * scan has nobody in the Developer Console: a new scan updates it.
 */
function MissingScopes({
  connect,
  manage,
  onUpdate,
}: {
  connect: { missing_scopes: string[]; events: "webhook" | "socket" };
  manage: boolean;
  onUpdate: () => void;
}) {
  if (connect.missing_scopes.length === 0) return null;
  const scopes = connect.missing_scopes.join(", ");
  const scanned = connect.events === "socket";
  return (
    <div className="bft-connect-url" role="alert">
      <span className="bft-setting-row-sub">
        {scanned ? t.missingScopesScanned(scopes) : t.missingScopesByHand(scopes)}
      </span>
      {manage && scanned ? (
        <Button hierarchy="secondary-gray" onPress={onUpdate} size="xs">
          {t.scanToUpdate}
        </Button>
      ) : null}
    </div>
  );
}

type Scan =
  | { state: "starting" }
  | { state: "waiting"; url: string; registration: string; intervalMs: number }
  | { state: "ended"; message: string };

/** The words and calls of a scan on each platform. */
const scanPlatforms = {
  lark: {
    title: t.larkScanTitle,
    note: t.larkScanNote,
    updateTitle: t.larkUpdateTitle,
    updateNote: t.larkUpdateNote,
    open: t.larkScanOpen,
    waiting: t.larkScanWaiting,
    denied: t.larkScanDenied,
    failed: t.larkScanFailed,
    begin: (api: BftApi, org: string, project: string, connectId?: string) =>
      api.beginLarkRegistration(org, project, connectId),
    poll: (
      api: BftApi,
      org: string,
      project: string,
      registration: string,
      memberScope?: BftMemberScope
    ) => api.pollLarkRegistration(org, project, registration, memberScope),
  },
  feishu: {
    title: t.feishuScanTitle,
    note: t.feishuScanNote,
    updateTitle: t.feishuUpdateTitle,
    updateNote: t.feishuUpdateNote,
    open: t.feishuScanOpen,
    waiting: t.feishuScanWaiting,
    denied: t.feishuScanDenied,
    failed: t.feishuScanFailed,
    begin: (api: BftApi, org: string, project: string, connectId?: string) =>
      api.beginFeishuRegistration(org, project, connectId),
    poll: (
      api: BftApi,
      org: string,
      project: string,
      registration: string,
      memberScope?: BftMemberScope
    ) => api.pollFeishuRegistration(org, project, registration, memberScope),
  },
};

/**
 * Makes a Lark or Feishu app by a scan: shows the link as a QR code and asks
 * the server every interval whether the person confirmed in the app. The app
 * is connected on the server when they did. With `connectId` the scan updates
 * that connect's app to the permissions a connect needs now.
 */
function ScanDialog({
  platform,
  connectId,
  writes,
  onClose,
  onConnected,
}: {
  platform: keyof typeof scanPlatforms;
  connectId?: string;
  writes: Writes;
  onClose: () => void;
  onConnected: (notice: string) => void;
}) {
  const api = useApi();
  const words = scanPlatforms[platform];
  const [scan, setScan] = useState<Scan>({ state: "starting" });
  const [attempt, setAttempt] = useState(0);
  // A new app's connect gets the scope chosen when the scan is confirmed; each
  // ask sends the current choice, so changing it keeps the same code.
  const [scope, setScope] = useState<BftMemberScope>("organization");
  const latest = useRef({ onConnected, scope });
  latest.current = { onConnected, scope };

  useEffect(() => {
    let live = true;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const end = (message: string) => {
      if (live) setScan({ state: "ended", message });
    };
    const ask = (registration: string, url: string, intervalMs: number) => {
      timer = setTimeout(() => {
        words
          .poll(
            api,
            writes.org,
            writes.project,
            registration,
            connectId ? undefined : latest.current.scope
          )
          .then(
            (answer) => {
              if (!live) return;
              if (answer.state === "connected") {
                latest.current.onConnected(answer.notice ?? "");
              } else if (answer.state === "pending" && answer.registration) {
                const next = answer.slow_down ? intervalMs + 5_000 : intervalMs;
                setScan({
                  state: "waiting",
                  url,
                  registration: answer.registration,
                  intervalMs: next,
                });
                ask(answer.registration, url, next);
              } else if (answer.state === "denied") end(words.denied);
              else if (answer.state === "failed") end(words.failed(answer.error ?? ""));
              else end(t.larkScanExpired);
            },
            (error: unknown) => end(writeErrorMessage(error) ?? t.larkScanExpired)
          );
      }, intervalMs);
    };
    words.begin(api, writes.org, writes.project, connectId).then(
      (begun) => {
        if (!live) return;
        const intervalMs = begun.interval_s * 1_000;
        setScan({
          state: "waiting",
          url: begun.url,
          registration: begun.registration,
          intervalMs,
        });
        ask(begun.registration, begun.url, intervalMs);
      },
      (error: unknown) => end(writeErrorMessage(error) ?? t.larkScanExpired)
    );
    return () => {
      live = false;
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [api, attempt, connectId, words, writes.org, writes.project]);

  return (
    <Dialog
      actions={[
        ...(scan.state === "ended"
          ? [
              {
                label: t.larkScanAgain,
                hierarchy: "secondary-gray" as const,
                onPress: () => {
                  setScan({ state: "starting" });
                  setAttempt((value) => value + 1);
                },
              },
            ]
          : []),
        {
          label: messages.common.cancel,
          hierarchy: "secondary-gray" as const,
          onPress: onClose,
        },
      ]}
      description={connectId ? words.updateNote : words.note}
      isDismissable
      isOpen
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
      title={connectId ? words.updateTitle : words.title}
    >
      <div className="bft-form bft-lark-scan">
        {connectId ? null : (
          <MemberScopeField
            disabled={false}
            onChange={setScope}
            provider={platform}
            value={scope}
          />
        )}
        {scan.state === "waiting" ? (
          <>
            <figure
              aria-label={connectId ? words.updateTitle : words.title}
              className="bft-lark-scan-code"
            >
              <QRCodeSVG aria-hidden marginSize={2} size={208} value={scan.url} />
            </figure>
            <a className="bft-link" href={scan.url} rel="noreferrer" target="_blank">
              {words.open}
            </a>
            <output className="bft-quiet">{words.waiting}</output>
          </>
        ) : scan.state === "ended" ? (
          <DialogError message={scan.message} />
        ) : (
          <output className="bft-quiet">{messages.states.loading}</output>
        )}
      </div>
    </Dialog>
  );
}

const emptyLarkDraft = {
  app_id: "",
  app_secret: "",
  verification_token: "",
  encrypt_key: "",
};

/** What a Lark draft still lacks, by field; the server applies the same rule. */
function larkDraftErrors(draft: typeof emptyLarkDraft) {
  const errors: Partial<Record<keyof typeof emptyLarkDraft, string>> = {};
  if (!draft.app_id) errors.app_id = t.larkAppIdRequired;
  if (!draft.app_secret) errors.app_secret = t.larkAppSecretRequired;
  if (!draft.verification_token && !draft.encrypt_key)
    errors.verification_token = t.larkEventKeyRequired;
  return errors;
}

function LarkDialog({
  writes,
  onClose,
  onCreated,
}: {
  writes: Writes;
  onClose: () => void;
  onCreated: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [draft, setDraft] = useState(emptyLarkDraft);
  const [scope, setScope] = useState<BftMemberScope>("organization");
  // What the last submit found missing; a refused write's field errors otherwise.
  const [missing, setMissing] = useState<ReturnType<typeof larkDraftErrors>>({});
  const errors = { ...write.fields, ...missing };
  const change = (patch: Partial<typeof emptyLarkDraft>) => {
    setDraft((value) => ({ ...value, ...patch }));
    setMissing({});
  };

  return (
    <FormDialog
      description={t.larkDialogNote}
      onClose={onClose}
      onSubmit={() => {
        const connect = {
          app_id: draft.app_id.trim(),
          app_secret: draft.app_secret.trim(),
          verification_token: draft.verification_token.trim(),
          encrypt_key: draft.encrypt_key.trim(),
        };
        const lacks = larkDraftErrors(connect);
        setMissing(lacks);
        if (Object.keys(lacks).length > 0) return;
        write.run(
          () =>
            api.createLarkConnect(writes.org, writes.project, {
              ...connect,
              member_scope: scope,
            }),
          ({ notice }) => onCreated(notice)
        );
      }}
      submitLabel={t.connect}
      title={t.addLark}
      write={write}
    >
      <TextField
        error={errors.app_id}
        label={t.larkAppId}
        onChange={(app_id) => change({ app_id })}
        value={draft.app_id}
      />
      <SecretField
        configured={false}
        error={errors.app_secret}
        label={t.larkAppSecret}
        onChange={(app_secret) => change({ app_secret })}
        value={draft.app_secret}
      />
      <p className="bft-form-section-note">{t.larkEventKeyNote}</p>
      <SecretField
        configured={false}
        error={errors.verification_token}
        label={t.larkVerificationToken}
        onChange={(verification_token) => change({ verification_token })}
        value={draft.verification_token}
      />
      <SecretField
        configured={false}
        error={errors.encrypt_key}
        label={t.larkEncryptKey}
        onChange={(encrypt_key) => change({ encrypt_key })}
        value={draft.encrypt_key}
      />
      <MemberScopeField
        disabled={write.busy}
        onChange={setScope}
        provider="lark"
        value={scope}
      />
    </FormDialog>
  );
}

// ---- Slack ----

const slackLabel = (connect: Slack["connects"][number]) =>
  connect.app_name ?? connect.workspace ?? connect.connect_id;

/** How many of `connects` carry each name; namesakes also show their ids. */
function slackNamesakes(connects: Slack["connects"]) {
  const counts = new Map<string, number>();
  for (const connect of connects)
    counts.set(slackLabel(connect), (counts.get(slackLabel(connect)) ?? 0) + 1);
  return counts;
}

/** A Slack connect's name on an AI coworker's page: with its id beside a namesake. */
function slackName(
  connects: Slack["connects"],
  connectId: string,
  namesakes: Map<string, number>
) {
  const connect = connects.find((item) => item.connect_id === connectId);
  if (!connect) return connectId;
  const label = slackLabel(connect);
  return (namesakes.get(label) ?? 0) > 1 && label !== connectId
    ? `${label} · ${connectId}`
    : label;
}

/**
 * A Swarm's Slack apps, each named by its app (its id too beside a namesake).
 * `plain` (an AI coworker) keeps each app to its name, state, workspace and
 * channels, with the rest under "More settings"; `onInstall` runs when an
 * admin opens the install of an app not installed yet.
 */
function SlackSection({
  slack,
  writes,
  plain = false,
  paused = false,
  onInstall,
}: {
  slack: Slack;
  writes: Writes;
  plain?: boolean;
  /** The AI coworker is paused: it does not reply here now. */
  paused?: boolean;
  onInstall?: () => void;
}) {
  const api = useApi();
  const namesakes = slackNamesakes(slack.connects);
  const confirm = useConfirm();
  const [adding, setAdding] = useState(false);
  const [checking, setChecking] = useState<string>();
  // A result belongs to the page read it ran on, so disabling or deleting
  // the connect, or any later read, clears it.
  const [ran, setRan] = useState<{
    from: Slack;
    connectId: string;
    checks: BftRunChecks;
  }>();
  const result = ran?.from === slack ? ran : undefined;
  const [checkError, setCheckError] = useState<string>();
  const { org, project, manage } = writes;

  const runChecks = (connectId: string) => {
    setChecking(connectId);
    setCheckError(undefined);
    api.runSlackChecks(org, project, connectId).then(
      (checks) => {
        setChecking(undefined);
        setRan({ from: slack, connectId, checks });
      },
      (error: unknown) => {
        setChecking(undefined);
        setCheckError(writeErrorMessage(error));
      }
    );
  };

  return (
    <FormSection
      action={
        manage ? (
          <Button
            hierarchy={plain ? "secondary-gray" : "primary"}
            onPress={() => setAdding(true)}
            size="xs"
          >
            {t.addSlack}
          </Button>
        ) : undefined
      }
      description={
        plain
          ? paused
            ? t.plainPausedNote
            : enabledConnects(slack.connects).some((connect) => connect.installed)
              ? t.plainSlackNote
              : t.plainSlackPending
          : t.slackNote
      }
      id="slack"
      level={3}
      title={t.slackTitle}
    >
      {slack.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.slackEmpty}</p>
      ) : (
        <ul aria-label={t.slackConnects} className="bft-list bft-connects">
          {slack.connects.map((connect) => {
            const namesake = (namesakes.get(slackLabel(connect)) ?? 0) > 1;
            const installUrl = connect.install_url;
            if (plain)
              return (
                <li className="bft-connect" key={connect.connect_id}>
                  <div className="bft-connect-head">
                    <span className="bft-connect-main">
                      <span className="bft-connect-title">
                        <span className="bft-truncate">{slackLabel(connect)}</span>
                        <Status
                          tone={
                            connect.disabled
                              ? "error"
                              : connect.installed
                                ? "ok"
                                : "warn"
                          }
                        >
                          {connect.disabled
                            ? t.disabledState
                            : connect.installed
                              ? t.installed
                              : t.awaitingAuthorize}
                        </Status>
                      </span>
                      <span className="bft-setting-row-sub bft-truncate">
                        {[
                          namesake ? connect.connect_id : null,
                          connect.app_name ? connect.workspace : null,
                        ]
                          .filter(Boolean)
                          .join(" · ")}
                      </span>
                      <PlainCoverage connect={connect} writes={writes} />
                    </span>
                    {manage && installUrl && !connect.installed && !connect.disabled ? (
                      <a
                        className="bft-link bft-setting-row-link"
                        href={installUrl}
                        onClick={onInstall}
                        rel="noopener noreferrer"
                        target="_blank"
                      >
                        {t.authorizeInSlack}
                      </a>
                    ) : null}
                    {manage ? (
                      <ConnectMenu
                        connect={connect}
                        extra={[
                          {
                            id: "checks",
                            label: t.runChecks,
                            disabled: checking !== undefined,
                            onAction: () => runChecks(connect.connect_id),
                          },
                          ...(installUrl && connect.installed && !connect.disabled
                            ? [
                                {
                                  id: "reinstall",
                                  label: t.reinstallInSlack,
                                  onAction: () => {
                                    onInstall?.();
                                    window.open(installUrl, "_blank", "noopener");
                                  },
                                },
                              ]
                            : []),
                        ]}
                        name={slackName(slack.connects, connect.connect_id, namesakes)}
                        onAsk={confirm.ask}
                        writes={writes}
                      />
                    ) : null}
                  </div>
                  <SlackAutoJoin connect={connect} writes={writes} />
                  <details className="bft-disclosure bft-connect-more">
                    <summary>{t.moreSettings}</summary>
                    <span className="bft-setting-row-sub">
                      {[
                        namesake ? null : connect.connect_id,
                        connect.inbound_agent
                          ? t.inboundTo(connect.inbound_agent)
                          : null,
                        flags([
                          [t.clientSecret, connect.client_secret_configured],
                          [t.signingSecret, connect.signing_secret_configured],
                        ]),
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                    <ConnectMembers
                      connect={connect}
                      provider="slack"
                      writes={writes}
                    />
                  </details>
                </li>
              );
            return (
              <li className="bft-connect" key={connect.connect_id}>
                <div className="bft-connect-head">
                  <span className="bft-connect-main">
                    <span className="bft-connect-title">
                      <span
                        className={
                          connect.app_name || connect.workspace
                            ? "bft-truncate"
                            : "bft-mono bft-truncate"
                        }
                      >
                        {slackLabel(connect)}
                      </span>
                      <Status
                        tone={
                          connect.disabled ? "error" : connect.installed ? "ok" : "warn"
                        }
                      >
                        {connect.disabled
                          ? t.disabledState
                          : connect.installed
                            ? t.installed
                            : t.awaitingInstall}
                      </Status>
                    </span>
                    <span className="bft-setting-row-sub bft-truncate">
                      {[
                        slackLabel(connect) !== connect.connect_id && namesake
                          ? connect.connect_id
                          : null,
                        connect.app_name ? connect.workspace : null,
                        connect.inbound_agent
                          ? t.inboundTo(connect.inbound_agent)
                          : null,
                        relative(connect.updated_at)
                          ? t.updated(relative(connect.updated_at) ?? "")
                          : null,
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                    {writes.manage && !connect.disabled ? (
                      <ConnectionCoverage
                        coverage={writes.coverage?.[connect.connect_id]}
                      />
                    ) : null}
                  </span>
                  {connect.install_url ? (
                    <a
                      className="bft-link bft-setting-row-link"
                      href={connect.install_url}
                      rel="noopener noreferrer"
                      target="_blank"
                    >
                      {t.openInstall}
                    </a>
                  ) : null}
                  {manage ? (
                    <Button
                      aria-label={t.runChecksFor(connect.connect_id)}
                      hierarchy="tertiary-gray"
                      isDisabled={checking !== undefined}
                      onPress={() => runChecks(connect.connect_id)}
                      size="xs"
                    >
                      {checking === connect.connect_id ? t.running : t.runChecks}
                    </Button>
                  ) : null}
                  {manage ? (
                    <ConnectMenu
                      connect={connect}
                      onAsk={confirm.ask}
                      writes={writes}
                    />
                  ) : null}
                </div>
                <span className="bft-setting-row-sub">
                  {flags([
                    [t.clientSecret, connect.client_secret_configured],
                    [t.signingSecret, connect.signing_secret_configured],
                  ])}
                </span>
                <SlackAutoJoin connect={connect} writes={writes} />
                <ConnectMembers connect={connect} provider="slack" writes={writes} />
              </li>
            );
          })}
        </ul>
      )}
      {checkError ? (
        <p className="bft-dialog-error" role="alert">
          {checkError}
        </p>
      ) : null}
      {result ? (
        <Checks
          result={result.checks}
          title={t.checksFor(
            plain
              ? slackName(slack.connects, result.connectId, namesakes)
              : result.connectId
          )}
        />
      ) : null}
      {adding ? (
        <SlackDialog
          onClose={() => setAdding(false)}
          onCreated={(notice) => writes.notify(notice).then(() => setAdding(false))}
          slack={slack}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

/**
 * Whether a Slack app joins each new public channel by itself. Turned off,
 * the app joins a channel only when someone invites it.
 */
function SlackAutoJoin({
  connect,
  writes,
}: {
  connect: Slack["connects"][number];
  writes: Writes;
}) {
  const api = useApi();
  const [busy, setBusy] = useState(false);
  const { org, project } = writes;
  return (
    <Toggle
      checked={connect.auto_join_public_channels}
      disabled={!writes.manage || busy}
      hint={t.slackAutoJoinHint}
      label={t.slackAutoJoin}
      onChange={(event) => {
        setBusy(true);
        void api
          .setSlackAutoJoin(org, project, connect.connect_id, event.target.checked)
          .then(({ notice }) => writes.notify(notice), writes.fail)
          .finally(() => setBusy(false));
      }}
      size="sm"
    />
  );
}

// ---- Members ----

const memberScopeItems = memberScopes.map((id) => ({
  id,
  label: t.memberScopes[id],
}));
// A Slack workspace's people, or a Feishu or Lark tenant's.
const memberPlace = (provider: BftMemberProvider) =>
  provider === "slack" ? "workspace" : "tenant";

/** The Members choice of a new connection; its people are added after it connects. */
function MemberScopeField({
  provider,
  value,
  onChange,
  disabled,
}: {
  provider: BftMemberProvider;
  value: BftMemberScope;
  onChange: (scope: BftMemberScope) => void;
  disabled: boolean;
}) {
  return (
    <Dropdown
      className="bft-form-field"
      disabled={disabled}
      hint={
        value === "external"
          ? t.memberScopeNewExternal
          : t.memberScopeHints[memberPlace(provider)].organization
      }
      items={memberScopeItems}
      label={t.members}
      onChange={(id) => onChange(id as BftMemberScope)}
      size="sm"
      value={value}
    />
  );
}

/**
 * Whether a connect's people are the organization's, who may have the agents
 * use the swarm's computers, or external, who may chat but use the computers
 * only when an admin adds them here. A change saves at once.
 */
function ConnectMembers({
  provider,
  connect,
  writes,
}: {
  provider: BftMemberProvider;
  connect: {
    connect_id: string;
    member_scope: BftMemberScope;
    member_grants: BftMemberGrant[];
  };
  writes: Writes;
}) {
  const api = useApi();
  const [busy, setBusy] = useState(false);
  const [adding, setAdding] = useState(false);
  const { org, project, manage } = writes;
  const id = connect.connect_id;
  const save = (write: () => Promise<{ notice: string }>) => {
    setBusy(true);
    void write()
      .then(({ notice }) => writes.notify(notice), writes.fail)
      .finally(() => setBusy(false));
  };

  return (
    <div className="bft-connect-members">
      <div className="bft-connect-members-scope">
        <span className="bft-field-label">{t.members}</span>
        <Dropdown
          ariaLabel={t.members}
          disabled={!manage || busy}
          items={memberScopeItems}
          onChange={(scope) => {
            if (scope !== connect.member_scope)
              save(() =>
                api.setMemberScope(org, project, provider, id, scope as BftMemberScope)
              );
          }}
          size="xs"
          value={connect.member_scope}
          width="content"
        />
      </div>
      <span className="bft-setting-row-sub">
        {t.memberScopeHints[memberPlace(provider)][connect.member_scope]}
      </span>
      {connect.member_scope === "external" ? (
        <div className="bft-connect-grants">
          <div className="bft-connect-grants-head">
            <h4 className="bft-field-label">{t.memberGrants}</h4>
            {manage ? (
              <Button
                hierarchy="secondary-gray"
                isDisabled={busy}
                onPress={() => setAdding(true)}
                size="xs"
              >
                {t.addMemberGrant}
              </Button>
            ) : null}
          </div>
          {connect.member_grants.length === 0 ? (
            <p className="bft-quiet bft-quiet-inline">{t.memberGrantsNone}</p>
          ) : (
            <ul aria-label={t.memberGrants} className="bft-list">
              {connect.member_grants.map((grant) => {
                const main = grant.name ?? grant.email ?? grant.subject;
                return (
                  <li className="bft-setting-row" key={grant.subject}>
                    <span className="bft-setting-row-main">
                      <span className="bft-truncate">{main}</span>
                      {grant.name && grant.email ? (
                        <span className="bft-setting-row-sub bft-truncate">
                          {grant.email}
                        </span>
                      ) : null}
                    </span>
                    <span className="bft-setting-row-sub bft-connect-grant-expiry">
                      {grant.expires_at === null
                        ? t.noExpiry
                        : t.expiresOn(formatDateTime(grant.expires_at))}
                    </span>
                    {manage ? (
                      <button
                        aria-label={t.removeGrant(main)}
                        className="bft-btn bft-btn-sm"
                        disabled={busy}
                        onClick={() =>
                          save(() =>
                            api.revokeMemberAccess(
                              org,
                              project,
                              provider,
                              id,
                              grant.subject
                            )
                          )
                        }
                        type="button"
                      >
                        {messages.common.remove}
                      </button>
                    ) : null}
                  </li>
                );
              })}
            </ul>
          )}
        </div>
      ) : null}
      {adding ? (
        <GrantDialog
          connectId={id}
          onClose={() => setAdding(false)}
          provider={provider}
          writes={writes}
        />
      ) : null}
    </div>
  );
}

const grantDays = ["none", "1", "7", "30"] as const;

/** Adds one person of an external connect, found by name, email or a pasted id. */
function GrantDialog({
  provider,
  connectId,
  writes,
  onClose,
}: {
  provider: BftMemberProvider;
  connectId: string;
  writes: Writes;
  onClose: () => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [person, setPerson] = useState<{
    id: string;
    name: string | null;
    email: string | null;
  } | null>(null);
  const [days, setDays] = useState<(typeof grantDays)[number]>("none");
  const [missing, setMissing] = useState(false);
  const { org, project } = writes;

  return (
    <FormDialog
      description={t.addMemberGrantNote}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() => {
        if (!person) return setMissing(true);
        write.run(
          () =>
            api.grantMemberAccess(org, project, provider, connectId, {
              subject: person.id,
              expires_in_days: (days === "none" ? null : Number(days)) as BftGrantDays,
            }),
          ({ notice }) => writes.notify(notice).then(onClose)
        );
      }}
      submitLabel={t.addMemberGrant}
      title={t.addMemberGrant}
      write={write}
    >
      <PersonPicker
        disabled={write.busy}
        onChange={(chosen) => {
          setPerson(chosen);
          if (chosen) setMissing(false);
        }}
        search={(query) =>
          api
            .connectPeople(org, project, provider, connectId, query)
            .then(({ people, complete }) => ({
              people: people.map(({ subject, name, email }) => ({
                id: subject,
                name,
                email,
              })),
              complete,
            }))
        }
        value={person}
      />
      {missing ? (
        <p className="bft-dialog-error" role="alert">
          {messages.dataPolicy.personRequired}
        </p>
      ) : null}
      <Dropdown
        className="bft-form-field"
        disabled={write.busy}
        items={grantDays.map((id) => ({ id, label: t.grantExpiries[id] ?? id }))}
        label={t.grantExpiry}
        onChange={(id) => setDays(id as (typeof grantDays)[number])}
        size="sm"
        value={days}
      />
    </FormDialog>
  );
}

// ---- QQ ----

/**
 * The swarm's QQ bots. A bot is connected with its AppID and AppSecret; the
 * callback address shown on the connect is then saved in the QQ bot console.
 */
function QqSection({
  qq,
  writes,
  aside = false,
}: {
  qq: Qq;
  writes: Writes;
  /** On an AI coworker's page: not its chat, only its existing connects to manage. */
  aside?: boolean;
}) {
  const confirm = useConfirm();
  const [adding, setAdding] = useState(false);
  const [menuOf, setMenuOf] = useState<Qq["connects"][number] | null>(null);
  const { manage } = writes;

  return (
    <FormSection
      action={
        aside ? undefined : manage ? (
          <Button hierarchy="primary" onPress={() => setAdding(true)} size="xs">
            {t.addQq}
          </Button>
        ) : (
          <Status tone={routeTones[qq.route.status]}>
            {t.routeStatuses[qq.route.status]}
          </Status>
        )
      }
      description={aside ? t.otherChannelNote : t.qqNote}
      id="qq"
      level={3}
      title={t.qqTitle}
    >
      {qq.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.qqEmpty}</p>
      ) : (
        <ul aria-label={t.qqConnects} className="bft-list bft-connects">
          {qq.connects.map((connect) => (
            <li className="bft-connect" key={connect.connect_id}>
              <div className="bft-connect-head">
                <span className="bft-connect-main">
                  <span className="bft-connect-title">
                    <span className="bft-truncate">
                      {connect.bot_name ?? connect.app_id ?? connect.connect_id}
                    </span>
                    <Status tone={connect.disabled ? "error" : "ok"}>
                      {connect.disabled
                        ? t.disabledState
                        : (t.connectStatuses[connect.status] ??
                          humanize(connect.status))}
                    </Status>
                  </span>
                  <span className="bft-setting-row-sub bft-truncate">
                    {[
                      connect.app_id ? t.qqAppIdValue(connect.app_id) : null,
                      relative(connect.updated_at)
                        ? t.updated(relative(connect.updated_at) ?? "")
                        : null,
                    ]
                      .filter(Boolean)
                      .join(" · ")}
                  </span>
                  {writes.manage && !connect.disabled && !aside ? (
                    <ConnectionCoverage
                      coverage={writes.coverage?.[connect.connect_id]}
                    />
                  ) : null}
                  {aside ? <PlainCoverage connect={connect} writes={writes} /> : null}
                </span>
                {manage ? (
                  <ConnectMenu connect={connect} onAsk={confirm.ask} writes={writes} />
                ) : null}
              </div>
              {connect.webhook_url ? (
                <div className="bft-connect-url">
                  <span className="bft-field-label">{t.qqCallbackUrl}</span>
                  <span className="bft-mono bft-truncate" title={connect.webhook_url}>
                    {connect.webhook_url}
                  </span>
                  <CopyButton
                    label={messages.common.copyLabel(t.qqCallbackUrl)}
                    text={connect.webhook_url}
                  />
                </div>
              ) : null}
              <div className="bft-connect-url">
                <span className="bft-field-label">{t.qqMenu}</span>
                <span className="bft-mono bft-truncate">
                  {[
                    "status",
                    "compact",
                    "help",
                    ...connect.command_menu.map((item) => item.name),
                  ]
                    .map((name) => `/${name}`)
                    .join(" ")}
                </span>
                {manage ? (
                  <Button
                    hierarchy="tertiary-gray"
                    onPress={() => setMenuOf(connect)}
                    size="xs"
                  >
                    {t.qqMenuEdit}
                  </Button>
                ) : null}
              </div>
              {qqMenuWarning(connect.command_menu_sync) ? (
                <span className="bft-setting-row-sub">
                  {qqMenuWarning(connect.command_menu_sync)}
                </span>
              ) : null}
              <span className="bft-setting-row-sub">
                {flags([[t.qqAppSecret, connect.app_secret_configured]])}
              </span>
            </li>
          ))}
        </ul>
      )}
      {qq.connects.length > 0 && !aside ? (
        <>
          <p className="bft-form-section-note">{t.qqCallbackHint}</p>
          <p className="bft-form-section-note">{t.qqRecordHint}</p>
        </>
      ) : null}
      {adding ? (
        <QqDialog
          onClose={() => setAdding(false)}
          onCreated={(notice) => writes.notify(notice).then(() => setAdding(false))}
          writes={writes}
        />
      ) : null}
      {menuOf ? (
        <QqMenuDialog
          connect={menuOf}
          onClose={() => setMenuOf(null)}
          onSaved={(notice) => writes.notify(notice).then(() => setMenuOf(null))}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

/** What stops QQ from showing the menu, if anything. */
function qqMenuWarning(sync: Record<string, string>) {
  const outcomes = Object.values(sync);
  if (outcomes.includes("owner_panel")) return t.qqMenuOwnerPanel;
  if (outcomes.includes("failed")) return t.qqMenuFailed;
  return null;
}

const emptyQqMenuItem: BftQqMenuItem = {
  name: "",
  description: "",
  prompt: "",
  scope: "all",
  admin_only: false,
};

/**
 * The shortcuts of a QQ bot's command menu. The control commands are fixed;
 * saving replaces the shortcuts and sends the menu to QQ.
 */
function QqMenuDialog({
  connect,
  writes,
  onClose,
  onSaved,
}: {
  connect: Qq["connects"][number];
  writes: Writes;
  onClose: () => void;
  onSaved: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [items, setItems] = useState<BftQqMenuItem[]>(connect.command_menu);
  const change = (index: number, patch: Partial<BftQqMenuItem>) =>
    setItems((current) =>
      current.map((item, at) => (at === index ? { ...item, ...patch } : item))
    );

  return (
    <FormDialog
      description={t.qqMenuNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.updateQqMenu(
              writes.org,
              writes.project,
              connect.connect_id,
              items.map((item) => ({
                ...item,
                name: item.name.trim(),
                description: item.description.trim(),
                prompt: item.prompt.trim(),
              }))
            ),
          ({ notice }) => onSaved(notice)
        )
      }
      title={t.qqMenu}
      wide
      write={write}
    >
      <p className="bft-form-section-note">{t.qqMenuFixed}</p>
      {items.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.qqMenuEmpty}</p>
      ) : null}
      {items.map((item, index) => (
        // The position is the identity: a shortcut has no id until it is saved.
        // oxlint-disable-next-line react/no-array-index-key
        <fieldset
          aria-label={t.qqMenuItem(index + 1)}
          className="bft-form-group"
          key={index}
        >
          <TextField
            hint={t.qqMenuNameHint}
            label={t.qqMenuName}
            onChange={(name) => change(index, { name })}
            value={item.name}
          />
          <TextField
            hint={t.qqMenuDescriptionHint}
            label={t.qqMenuDescription}
            onChange={(description) => change(index, { description })}
            value={item.description}
          />
          <TextField
            hint={t.qqMenuPromptHint}
            label={t.qqMenuPrompt}
            onChange={(prompt) => change(index, { prompt })}
            value={item.prompt}
          />
          <Dropdown
            className="bft-form-field"
            items={qqMenuScopes.map((scope) => ({
              id: scope,
              label: t.qqMenuScopes[scope] ?? scope,
            }))}
            label={t.qqMenuScope}
            onChange={(scope) =>
              change(index, {
                scope: qqMenuScopes.find((known) => known === scope) ?? "all",
              })
            }
            size="sm"
            value={item.scope}
          />
          {item.scope === "private" ? null : (
            <Checkbox
              checked={item.admin_only}
              label={t.qqMenuAdminOnly}
              onChange={(event) => change(index, { admin_only: event.target.checked })}
              size="sm"
            />
          )}
          <Button
            hierarchy="tertiary-gray"
            onPress={() =>
              setItems((current) => current.filter((_, at) => at !== index))
            }
            size="xs"
          >
            {t.qqMenuRemove}
          </Button>
        </fieldset>
      ))}
      <Button
        hierarchy="secondary-gray"
        onPress={() => setItems((current) => [...current, emptyQqMenuItem])}
        size="xs"
      >
        {t.qqMenuAdd}
      </Button>
    </FormDialog>
  );
}

function QqDialog({
  writes,
  onClose,
  onCreated,
}: {
  writes: Writes;
  onClose: () => void;
  onCreated: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [draft, setDraft] = useState({ app_id: "", app_secret: "" });

  return (
    <FormDialog
      description={t.qqDialogNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.createQqConnect(writes.org, writes.project, {
              app_id: draft.app_id.trim(),
              app_secret: draft.app_secret.trim(),
            }),
          ({ notice }) => onCreated(notice)
        )
      }
      submitLabel={t.connect}
      title={t.addQq}
      write={write}
    >
      <TextField
        error={write.fields.app_id}
        label={t.qqAppId}
        onChange={(app_id) => setDraft((value) => ({ ...value, app_id }))}
        value={draft.app_id}
      />
      <SecretField
        configured={false}
        error={write.fields.app_secret}
        label={t.qqAppSecret}
        onChange={(app_secret) => setDraft((value) => ({ ...value, app_secret }))}
        value={draft.app_secret}
      />
    </FormDialog>
  );
}

// ---- WeCom ----

/**
 * The swarm's WeCom AI bots. A bot is connected with its Bot ID and Secret;
 * Comma holds its long connection, so nothing goes back into WeCom.
 */
function WecomSection({
  wecom,
  writes,
  aside = false,
}: {
  wecom: Wecom;
  writes: Writes;
  /** On an AI coworker's page: not its chat, only its existing connects to manage. */
  aside?: boolean;
}) {
  const confirm = useConfirm();
  const [adding, setAdding] = useState(false);
  const { manage } = writes;

  return (
    <FormSection
      action={
        aside ? undefined : manage ? (
          <Button hierarchy="primary" onPress={() => setAdding(true)} size="xs">
            {t.addWecom}
          </Button>
        ) : (
          <Status tone={routeTones[wecom.route.status]}>
            {t.routeStatuses[wecom.route.status]}
          </Status>
        )
      }
      description={aside ? t.otherChannelNote : t.wecomNote}
      id="wecom"
      level={3}
      title={t.wecomTitle}
    >
      {wecom.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.wecomEmpty}</p>
      ) : (
        <ul aria-label={t.wecomConnects} className="bft-list bft-connects">
          {wecom.connects.map((connect) => (
            <li className="bft-connect" key={connect.connect_id}>
              <div className="bft-connect-head">
                <span className="bft-connect-main">
                  <span className="bft-connect-title">
                    <span className="bft-truncate">
                      {connect.bot_id ?? connect.connect_id}
                    </span>
                    <Status
                      tone={connect.disabled ? "error" : connect.online ? "ok" : "warn"}
                    >
                      {connect.disabled
                        ? t.disabledState
                        : connect.online
                          ? t.wecomOnline
                          : t.wecomOffline}
                    </Status>
                  </span>
                  <span className="bft-setting-row-sub bft-truncate">
                    {[
                      relative(connect.updated_at)
                        ? t.updated(relative(connect.updated_at) ?? "")
                        : null,
                      flags([[t.wecomSecret, connect.secret_configured]]),
                    ]
                      .filter(Boolean)
                      .join(" · ")}
                  </span>
                  {writes.manage && !connect.disabled && !aside ? (
                    <ConnectionCoverage
                      coverage={writes.coverage?.[connect.connect_id]}
                    />
                  ) : null}
                  {aside ? <PlainCoverage connect={connect} writes={writes} /> : null}
                </span>
                {manage ? (
                  <ConnectMenu connect={connect} onAsk={confirm.ask} writes={writes} />
                ) : null}
              </div>
            </li>
          ))}
        </ul>
      )}
      {wecom.connects.length > 0 && !aside ? (
        <p className="bft-form-section-note">{t.wecomSetupHint}</p>
      ) : null}
      {adding ? (
        <WecomDialog
          onClose={() => setAdding(false)}
          onCreated={(notice) => writes.notify(notice).then(() => setAdding(false))}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

/** Connects a WeCom AI bot with its Bot ID and Secret. */
function WecomDialog({
  writes,
  onClose,
  onCreated,
}: {
  writes: Writes;
  onClose: () => void;
  onCreated: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [draft, setDraft] = useState({ bot_id: "", secret: "" });

  return (
    <FormDialog
      description={t.wecomDialogNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.createWecomConnect(writes.org, writes.project, {
              bot_id: draft.bot_id.trim(),
              secret: draft.secret.trim(),
            }),
          ({ notice }) => onCreated(notice)
        )
      }
      submitLabel={t.connect}
      title={t.addWecom}
      write={write}
    >
      <TextField
        error={write.fields.app_id}
        label={t.wecomBotId}
        onChange={(bot_id) => setDraft((value) => ({ ...value, bot_id }))}
        value={draft.bot_id}
      />
      <SecretField
        configured={false}
        error={write.fields.app_secret}
        label={t.wecomSecret}
        onChange={(secret) => setDraft((value) => ({ ...value, secret }))}
        value={draft.secret}
      />
    </FormDialog>
  );
}

// ---- Telegram ----

/**
 * The swarm's Telegram bots. A bot is connected with its BotFather token and
 * serves no chat until it is allowed here: anyone can write to a bot or add it
 * to a group, and those chats wait in this list without reaching the agent.
 */
function TelegramSection({
  telegram,
  writes,
  aside = false,
}: {
  telegram: Telegram;
  writes: Writes;
  /** On an AI coworker's page: not its chat, only its existing connects to manage. */
  aside?: boolean;
}) {
  const [adding, setAdding] = useState(false);
  const confirm = useConfirm();
  const { manage } = writes;

  return (
    <FormSection
      action={
        aside ? undefined : manage ? (
          <Button hierarchy="primary" onPress={() => setAdding(true)} size="xs">
            {t.addTelegram}
          </Button>
        ) : (
          <Status tone={routeTones[telegram.route.status]}>
            {t.routeStatuses[telegram.route.status]}
          </Status>
        )
      }
      description={aside ? t.otherChannelNote : t.telegramNote}
      id="telegram"
      level={3}
      title={t.telegramTitle}
    >
      {telegram.connects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.telegramEmpty}</p>
      ) : (
        <ul aria-label={t.telegramConnects} className="bft-list bft-connects">
          {telegram.connects.map((connect) => (
            <li className="bft-connect" key={connect.connect_id}>
              <div className="bft-connect-head">
                <span className="bft-connect-main">
                  <span className="bft-connect-title">
                    <span className="bft-truncate">
                      {connect.bot_name ?? connect.connect_id}
                    </span>
                    <Status tone={connect.disabled ? "error" : "ok"}>
                      {connect.disabled
                        ? t.disabledState
                        : (t.connectStatuses[connect.status] ??
                          humanize(connect.status))}
                    </Status>
                  </span>
                  <span className="bft-setting-row-sub bft-truncate">
                    {relative(connect.updated_at)
                      ? t.updated(relative(connect.updated_at) ?? "")
                      : null}
                  </span>
                  {writes.manage && !connect.disabled && !aside ? (
                    <ConnectionCoverage
                      coverage={writes.coverage?.[connect.connect_id]}
                    />
                  ) : null}
                  {aside ? <PlainCoverage connect={connect} writes={writes} /> : null}
                </span>
                {manage ? (
                  <ConnectMenu connect={connect} onAsk={confirm.ask} writes={writes} />
                ) : null}
              </div>
              <TelegramChats connect={connect} manage={manage} writes={writes} />
              {connect.reads_all_group_messages ? (
                <span className="bft-setting-row-sub">
                  {t.telegramReadsAllMessages}
                </span>
              ) : null}
            </li>
          ))}
        </ul>
      )}
      {telegram.connects.length > 0 && !aside ? (
        <p className="bft-form-section-note">{t.telegramSetupHint}</p>
      ) : null}
      {adding ? (
        <TelegramDialog
          onClose={() => setAdding(false)}
          onCreated={(notice) => writes.notify(notice).then(() => setAdding(false))}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

type TelegramChatFilter = "blocked" | "allowed" | "all";

/**
 * The chats a bot has been added to, each allowed or not; a change saves at
 * once. A bot can sit in hundreds of groups, so the list is filtered (groups
 * not yet allowed first), searched by words of a title or id, and scrolls in a
 * box of its own. A group changed under a filter stays listed until the filter
 * or search changes, so a click never makes its row jump away.
 */
function TelegramChats({
  connect,
  manage,
  writes,
}: {
  connect: Telegram["connects"][number];
  manage: boolean;
  writes: Writes;
}) {
  const api = useApi();
  const write = useWrite();
  const [filter, setFilter] = useState<TelegramChatFilter>(() =>
    connect.chats.some((chat) => !chat.allowed) ? "blocked" : "all"
  );
  const [query, setQuery] = useState("");
  const [changed, setChanged] = useState<ReadonlySet<string>>(new Set());

  const save = (allowedIds: string[]) =>
    write.run(
      () =>
        api.updateTelegramChats(
          writes.org,
          writes.project,
          connect.connect_id,
          allowedIds
        ),
      ({ notice }) => writes.notify(notice)
    );

  if (connect.chats.length === 0)
    return <span className="bft-setting-row-sub">{t.telegramNoChats}</span>;

  const allowedCount = connect.chats.filter((chat) => chat.allowed).length;
  // Each word of the search must appear in the group's title or id, in any order.
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  const shown = connect.chats.filter(
    (chat) =>
      (filter === "all" ||
        chat.allowed === (filter === "allowed") ||
        changed.has(chat.id)) &&
      words.every((word) =>
        `${chat.title ?? ""} ${chat.id}`.toLowerCase().includes(word)
      )
  );
  const shownAllowed = shown.filter((chat) => chat.allowed).length;

  const setAllowed = (ids: Set<string>, allowed: boolean) => {
    setChanged(new Set([...changed, ...ids]));
    save(
      connect.chats
        .filter((chat) => (ids.has(chat.id) ? allowed : chat.allowed))
        .map((chat) => chat.id)
    );
  };

  return (
    <fieldset className="bft-connect-chats">
      <legend className="bft-field-label">
        {t.telegramChats}
        <span className="bft-connect-chats-count">
          {t.telegramChatsCount(allowedCount, connect.chats.length)}
        </span>
      </legend>
      <div className="bft-connect-chats-tools">
        <label className="bft-filter">
          <SearchIcon className="bft-filter-icon" />
          <input
            aria-label={t.telegramChatsSearch}
            onChange={(event) => {
              setQuery(event.target.value);
              setChanged(new Set());
            }}
            placeholder={t.telegramChatsSearch}
            type="search"
            value={query}
          />
        </label>
        <Dropdown
          items={(["blocked", "allowed", "all"] as const).map((id) => ({
            id,
            label: t.telegramChatsFilters[id],
          }))}
          ariaLabel={t.telegramChatsFilter}
          onChange={(id) => {
            setFilter(id as TelegramChatFilter);
            setChanged(new Set());
          }}
          size="xs"
          value={filter}
          width="content"
        />
      </div>
      <div className="bft-connect-chats-list">
        {shown.length === 0 ? (
          <span className="bft-setting-row-sub">{t.telegramChatsNone}</span>
        ) : (
          <>
            <div className="bft-connect-chats-all">
              <Checkbox
                checked={shownAllowed === shown.length}
                disabled={!manage || write.busy}
                indeterminate={shownAllowed > 0 && shownAllowed < shown.length}
                label={t.telegramChatsSelectShown(shown.length)}
                onChange={(event) =>
                  setAllowed(
                    new Set(shown.map((chat) => chat.id)),
                    event.target.checked
                  )
                }
                size="sm"
              />
            </div>
            <ScrollArea
              className="bft-connect-chats-scroll"
              edgeEffect="none"
              orientation="vertical"
              scrollbarVisibility="hover"
            >
              {shown.map((chat) => (
                <div className="bft-connect-chat" key={chat.id}>
                  <Checkbox
                    checked={chat.allowed}
                    disabled={!manage || write.busy}
                    label={chat.title ?? chat.id}
                    onChange={(event) =>
                      setAllowed(new Set([chat.id]), event.target.checked)
                    }
                    size="sm"
                  />
                  <span className="bft-connect-chat-id">{chat.id}</span>
                </div>
              ))}
            </ScrollArea>
          </>
        )}
      </div>
      <DialogError message={write.error} />
    </fieldset>
  );
}

function TelegramDialog({
  writes,
  onClose,
  onCreated,
}: {
  writes: Writes;
  onClose: () => void;
  onCreated: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [token, setToken] = useState("");

  return (
    <FormDialog
      description={t.telegramDialogNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.createTelegramConnect(writes.org, writes.project, {
              bot_token: token.trim(),
            }),
          ({ notice }) => onCreated(notice)
        )
      }
      submitLabel={t.connect}
      title={t.addTelegram}
      write={write}
    >
      <SecretField
        configured={false}
        error={write.fields.bot_token}
        label={t.telegramToken}
        onChange={setToken}
        value={token}
      />
    </FormDialog>
  );
}

/**
 * Where the Slack form delivers at first: the swarm's Router. Without a known
 * Router no choice is made, and the server delivers to the Router.
 */
function initialInbound(
  slack: Pick<Slack, "inbound_agents" | "default_inbound_agent_id">
) {
  const router = slack.default_inbound_agent_id;
  if (router && slack.inbound_agents.some((agent) => agent.id === router))
    return router;
  return slack.inbound_agents[0]?.id ?? null;
}

// Dropdown ids for "each new thread becomes a Task" and "the swarm's default
// Task model" (key ""); neither can collide with an agent id or a model key.
const inboundTasks = "__tasks";
const defaultTaskModel = "__default";

/** Step one creates the Slack app from its manifest; step two pastes its credentials. */
function SlackDialog({
  slack,
  writes,
  onClose,
  onCreated,
}: {
  slack: Slack;
  writes: Writes;
  onClose: () => void;
  onCreated: (notice: string) => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [draft, setDraft] = useState<BftSlackCredentials>({
    app_name: slack.app_name,
    app_id: "",
    client_id: "",
    client_secret: "",
    signing_secret: "",
  });
  // A Router's id, `inboundTasks`, or null for the swarm's Router.
  const [inbound, setInbound] = useState(() => initialInbound(slack));
  const [modelKey, setModelKey] = useState("");
  const [scope, setScope] = useState<BftMemberScope>("organization");
  const manifest = useManifest(writes.org, writes.project, draft.app_name, slack);
  const set = (patch: Partial<BftSlackCredentials>) =>
    setDraft((value) => ({ ...value, ...patch }));
  const target: BftSlackInbound =
    inbound === inboundTasks
      ? {
          inbound_tasks: {
            model:
              slack.task_models.find((row) => row.key === modelKey)?.choice ?? null,
          },
        }
      : { inbound_agent_id: inbound };

  return (
    <FormDialog
      description={t.slackDialogNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.createSlackConnect(writes.org, writes.project, {
              ...draft,
              app_name: draft.app_name.trim(),
              app_id: draft.app_id.trim(),
              client_id: draft.client_id.trim(),
              ...target,
              member_scope: scope,
            }),
          ({ notice }) => onCreated(notice)
        )
      }
      submitLabel={t.connect}
      title={t.addSlack}
      wide
      write={write}
    >
      <h3 className="bft-field-label">{t.stepCreate}</h3>
      <p className="bft-form-section-note">{t.stepCreateNote}</p>
      {manifest ? (
        <>
          {manifest.create_url ? (
            <div>
              <a
                className="bft-btn bft-btn-sm"
                href={manifest.create_url}
                rel="noopener noreferrer"
                target="_blank"
              >
                {t.createOnSlack}
              </a>
            </div>
          ) : null}
          <details className="bft-disclosure">
            <summary>{t.manifestDetails}</summary>
            <div className="bft-command">
              <div className="bft-command-head">
                <span className="bft-command-label">{t.manifestLabel}</span>
                <CopyButton
                  label={messages.common.copyLabel(t.manifestLabel)}
                  text={manifest.json}
                />
              </div>
              <ScrollArea
                className="bft-manifest"
                edgeEffect="none"
                orientation="vertical"
                scrollbarVisibility="hover"
                viewportClassName="bft-manifest-scroll"
              >
                <CodeBlock label={t.manifestLabel} text={manifest.json} />
              </ScrollArea>
            </div>
            <dl className="bft-kv bft-kv-wrap">
              {(
                [
                  [t.redirectUrl, manifest.redirect_url],
                  [t.eventsUrl, manifest.events_url],
                  [t.interactionsUrl, manifest.interactions_url],
                ] as const
              ).map(([label, url]) =>
                url ? (
                  <div key={label}>
                    <dt>{label}</dt>
                    <dd className="bft-mono">{url}</dd>
                  </div>
                ) : null
              )}
            </dl>
          </details>
        </>
      ) : (
        <p className="bft-quiet bft-quiet-inline">{t.manifestUnavailable}</p>
      )}
      <h3 className="bft-field-label">{t.stepCredentials}</h3>
      <div className="bft-connect-fields">
        <TextField
          error={write.fields.app_name}
          label={t.appName}
          onChange={(app_name) => set({ app_name })}
          placeholder="Comma"
          value={draft.app_name}
        />
        <TextField
          error={write.fields.app_id}
          label={t.appId}
          onChange={(app_id) => set({ app_id })}
          placeholder="A0123456789"
          value={draft.app_id}
        />
        <TextField
          error={write.fields.client_id}
          label={t.clientId}
          onChange={(client_id) => set({ client_id })}
          value={draft.client_id}
        />
        <SecretField
          configured={false}
          error={write.fields.client_secret}
          label={t.clientSecret}
          onChange={(client_secret) => set({ client_secret })}
          value={draft.client_secret}
        />
        <SecretField
          configured={false}
          error={write.fields.signing_secret}
          label={t.signingSecret}
          onChange={(signing_secret) => set({ signing_secret })}
          value={draft.signing_secret}
        />
        <div className="bft-form-field">
          <Dropdown
            className="bft-form-field"
            destructive={Boolean(write.fields.inbound_agent_id)}
            items={[
              ...slack.inbound_agents.map((agent) => ({
                id: agent.id,
                label: agent.label,
              })),
              { id: inboundTasks, label: t.inboundTasks, subtitle: t.inboundTasksHint },
            ]}
            label={t.inboundTarget}
            onChange={setInbound}
            size="sm"
            {...(inbound ? { value: inbound } : {})}
          />
          <FieldError message={write.fields.inbound_agent_id} />
        </div>
        {inbound === inboundTasks ? (
          <div className="bft-form-field">
            <Dropdown
              className="bft-form-field"
              destructive={Boolean(write.fields.inbound_tasks)}
              items={slack.task_models.map((row) => ({
                id: row.key === "" ? defaultTaskModel : row.key,
                label: row.label,
              }))}
              label={t.taskModel}
              onChange={(id) => setModelKey(id === defaultTaskModel ? "" : id)}
              size="sm"
              value={modelKey === "" ? defaultTaskModel : modelKey}
            />
            <FieldError message={write.fields.inbound_tasks} />
          </div>
        ) : null}
        <MemberScopeField
          disabled={write.busy}
          onChange={setScope}
          provider="slack"
          value={scope}
        />
      </div>
    </FormDialog>
  );
}

/**
 * The manifest for the typed app name, read again 400 ms after typing stops;
 * the page's own manifest is the one for the default name.
 */
function useManifest(org: string, project: string, appName: string, slack: Slack) {
  const api = useApi();
  const [manifest, setManifest] = useState<{ name: string; value: BftSlackManifest }>({
    name: slack.app_name,
    value: slack.manifest,
  });
  useEffect(() => {
    if (appName === manifest.name) return undefined;
    const controller = new AbortController();
    const timer = window.setTimeout(() => {
      api.slackManifest(org, project, appName, controller.signal).then(
        (value) => setManifest({ name: appName, value }),
        () => undefined
      );
    }, 400);
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [api, org, project, appName, manifest.name]);
  return manifest.value;
}

// ---- Run checks ----

/** One Run checks result; it was also recorded for the Health page. */
function Checks({ result, title }: { result: BftRunChecks; title: string }) {
  const ran = relative(result.checks.ran_at);
  return (
    <section aria-label={title} className="bft-checks">
      <p className="bft-field-label">
        {title}
        {ran ? <span className="bft-muted"> · {ran}</span> : null}
      </p>
      {result.warning ? (
        <p className="bft-dialog-error" role="alert">
          {result.warning}
        </p>
      ) : null}
      <ul className="bft-list">
        {result.checks.gates.map((gate) => {
          const status = gateStatus(gate);
          const evidence = evidenceRows(gate.evidence);
          return (
            <li className="bft-check" key={gate.gate_id}>
              <div className="bft-check-head">
                <Status tone={gateTones[status] ?? "neutral"}>{gate.label}</Status>
                <span className="bft-setting-row-sub">{t.checkStatuses[status]}</span>
              </div>
              {gate.reason_class ? (
                <span className="bft-setting-row-sub">
                  {t.reason(gate.reason_class.replace(/[_-]+/g, " "))}
                </span>
              ) : null}
              {gate.next_action ? (
                <span className="bft-check-text">{gate.next_action}</span>
              ) : null}
              {evidence.length > 0 ? (
                <details className="bft-disclosure">
                  <summary>{t.evidence}</summary>
                  <dl className="bft-kv bft-kv-wrap">
                    {evidence.map(([key, value]) => (
                      <div key={key}>
                        <dt>{key.replace(/[_-]+/g, " ")}</dt>
                        <dd className="bft-mono">{evidenceText(value)}</dd>
                      </div>
                    ))}
                  </dl>
                </details>
              ) : null}
            </li>
          );
        })}
      </ul>
    </section>
  );
}

// ---- Signal ----

function SignalSection({
  signal,
  writes,
  aside = false,
}: {
  signal: Data["signal"];
  writes: Writes;
  /** On an AI coworker's page: not its chat, only its existing chats to manage. */
  aside?: boolean;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const write = useWrite();
  const [claim, setClaim] = useState<BftSignalClaim>();
  const { org, project, manage } = writes;
  const number = signal.number;

  return (
    <FormSection
      action={
        manage && number && !aside ? (
          <Button
            hierarchy="primary"
            isDisabled={write.busy}
            onPress={() =>
              write.run(() => api.createSignalClaim(org, project), setClaim)
            }
            size="xs"
          >
            {write.busy ? messages.common.working : t.newCode}
          </Button>
        ) : undefined
      }
      description={
        aside
          ? t.otherChannelNote
          : signal.status === "ok"
            ? t.signalNote(number ?? t.signalNumberFallback)
            : undefined
      }
      id="signal"
      level={3}
      title={t.signalTitle}
    >
      {writes.manage && number && !aside ? (
        <ConnectionCoverage
          coverage={Object.values(writes.coverage ?? {}).find(
            ({ provider }) => provider === "signal"
          )}
        />
      ) : null}
      {signal.status !== "ok" ? (
        <p className="bft-quiet bft-quiet-inline">{t.signalUnavailable}</p>
      ) : (
        <>
          {write.error ? (
            <p className="bft-dialog-error" role="alert">
              {write.error}
            </p>
          ) : null}
          {claim ? (
            <div className="bft-notice bft-signal-code">
              <p>{t.codeNote(claim.number)}</p>
              <div className="bft-command bft-signal-command">
                <div className="bft-command-head">
                  <span className="bft-command-label">{t.codeLabel}</span>
                  <CopyButton
                    label={messages.common.copyLabel(t.codeLabel)}
                    text={claim.command}
                  />
                </div>
                <CodeBlock label={t.codeLabel} text={claim.command} />
              </div>
              <Button
                hierarchy="secondary-gray"
                onPress={() => setClaim(undefined)}
                size="xs"
              >
                {t.done}
              </Button>
            </div>
          ) : null}
          {signal.bindings.length === 0 ? (
            <p className="bft-quiet bft-quiet-inline">{t.signalEmpty}</p>
          ) : (
            <ul aria-label={t.signalChats} className="bft-list bft-setting-rows">
              {signal.bindings.map((binding) => {
                const name =
                  binding.display_name ??
                  (binding.kind === "group" ? t.signalGroup : t.person);
                return (
                  <li className="bft-setting-row" key={binding.binding_id}>
                    <span className="bft-setting-row-main">
                      <span className="bft-truncate">{name}</span>
                      <span className="bft-setting-row-sub bft-mono">
                        {binding.number ?? ""}
                      </span>
                    </span>
                    {manage ? (
                      <Button
                        aria-label={t.disconnectFor(name)}
                        hierarchy="tertiary-gray"
                        onPress={() =>
                          confirm.ask({
                            title: t.disconnectChatTitle,
                            description: t.disconnectChatBody(name),
                            confirmLabel: t.disconnect,
                            action: () =>
                              api
                                .removeSignalBinding(org, project, binding.binding_id)
                                .then(({ notice }) => writes.notify(notice)),
                          })
                        }
                        size="xs"
                      >
                        {t.disconnect}
                      </Button>
                    ) : null}
                  </li>
                );
              })}
            </ul>
          )}
          {signal.bindings_truncated ? (
            <p className="bft-form-section-note">
              {t.bindingsTruncated(signal.bindings.length)}
            </p>
          ) : null}
        </>
      )}
      {confirm.dialog}
    </FormSection>
  );
}

// ---- Tailscale ----

const tailnetTones: Record<string, Tone> = {
  running: "ok",
  idle: "ok",
  starting: "warn",
  needs_login: "warn",
  needs_approval: "warn",
  error: "error",
  disabled: "neutral",
};

/** Tags as typed in one field: comma- or space-separated. */
export function tailnetTags(text: string) {
  return text
    .split(/[\s,]+/)
    .map((tag) => tag.trim())
    .filter(Boolean);
}

function TailnetSection({
  tailnet,
  writes,
  onRetry,
  onReread,
  coworker,
}: {
  tailnet: BftTailnetSection;
  writes: Writes;
  onRetry: () => void;
  onReread: () => Promise<void>;
  /** An AI coworker's name: the note speaks of it, and connecting is not the page's main action. */
  coworker?: string | undefined;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const [editing, setEditing] = useState(false);
  const { org, project, manage } = writes;
  const waiting = ["needs_login", "needs_approval", "starting"].includes(tailnet.state);
  const owner =
    tailnet.login_name ??
    (tailnet.node_tags.length > 0 ? tailnet.node_tags.join(", ") : null);

  return (
    <FormSection
      action={
        manage && tailnet.status === "ok" ? (
          <span className="bft-inline-actions">
            {waiting ? (
              <Button hierarchy="secondary-gray" onPress={onRetry} size="xs">
                {t.tailnetCheckAgain}
              </Button>
            ) : null}
            <Button
              hierarchy={tailnet.enabled || coworker ? "secondary-gray" : "primary"}
              onPress={() => setEditing(true)}
              size="xs"
            >
              {tailnet.enabled ? t.tailnetSettings : t.tailnetConnect}
            </Button>
            {tailnet.enabled ? (
              <Button
                hierarchy="tertiary-gray"
                onPress={() =>
                  confirm.ask({
                    title: t.tailnetDisconnectTitle,
                    description: t.tailnetDisconnectBody,
                    confirmLabel: t.disconnect,
                    action: () =>
                      api
                        .disconnectTailnet(org, project)
                        .then(({ notice }) =>
                          writes.notify(notice ?? t.tailnetDisconnected)
                        ),
                  })
                }
                size="xs"
              >
                {t.disconnect}
              </Button>
            ) : null}
          </span>
        ) : undefined
      }
      description={coworker ? t.plainTailnetNote(coworker) : t.tailnetNote}
      id="tailnet"
      level={3}
      title={t.tailnetTitle}
    >
      {tailnet.status !== "ok" ? (
        <p className="bft-quiet bft-quiet-inline">{t.tailnetUnavailable}</p>
      ) : (
        <>
          <Status tone={tailnetTones[tailnet.state] ?? "neutral"}>
            {t.tailnetStates[tailnet.state] ?? humanize(tailnet.state)}
          </Status>
          {tailnet.error?.message ? (
            <p className="bft-dialog-error" role="alert">
              {tailnet.error.message}
            </p>
          ) : null}
          {tailnet.state === "needs_login" ? (
            tailnet.login_url ? (
              <div className="bft-notice">
                <p>{t.tailnetLoginNote}</p>
                <div className="bft-command">
                  <div className="bft-command-head">
                    <span className="bft-command-label">{t.tailnetLoginLabel}</span>
                    <CopyButton
                      label={messages.common.copyLabel(t.tailnetLoginLabel)}
                      text={tailnet.login_url}
                    />
                  </div>
                  <CodeBlock label={t.tailnetLoginLabel} text={tailnet.login_url} />
                </div>
                <div>
                  <a
                    className="bft-btn bft-btn-sm"
                    href={tailnet.login_url}
                    rel="noopener noreferrer"
                    target="_blank"
                  >
                    {t.tailnetOpenLogin}
                  </a>
                </div>
              </div>
            ) : (
              <p className="bft-quiet bft-quiet-inline">{t.tailnetAskAdmin}</p>
            )
          ) : null}
          {tailnet.tailnet || tailnet.node_name ? (
            <dl className="bft-kv bft-kv-wrap">
              {(
                [
                  [t.tailnetName, tailnet.tailnet],
                  [t.tailnetNode, tailnet.node_name],
                  [t.tailnetOwner, owner],
                  [t.tailnetAddresses, tailnet.addresses.join(", ") || null],
                  [
                    t.tailnetKeyExpiry,
                    tailnet.key_expiry
                      ? formatRelative(tailnet.key_expiry)
                      : t.tailnetNever,
                  ],
                ] as const
              ).map(([label, value]) =>
                value ? (
                  <div key={label}>
                    <dt>{label}</dt>
                    <dd className="bft-mono">{value}</dd>
                  </div>
                ) : null
              )}
            </dl>
          ) : null}
        </>
      )}
      {editing ? (
        <TailnetDialog
          onClose={() => setEditing(false)}
          onSaved={() => onReread().then(() => setEditing(false))}
          tailnet={tailnet}
          writes={writes}
        />
      ) : null}
      {confirm.dialog}
    </FormSection>
  );
}

function TailnetDialog({
  tailnet,
  writes,
  onClose,
  onSaved,
}: {
  tailnet: BftTailnetSection;
  writes: Writes;
  onClose: () => void;
  onSaved: () => Promise<void>;
}) {
  const api = useApi();
  const write = useWrite();
  const [tags, setTags] = useState(
    (tailnet.enabled ? tailnet.settings.tags : ["tag:comma-agent"]).join(", ")
  );
  const [expected, setExpected] = useState(tailnet.settings.expected_tailnet ?? "");
  const [acceptRoutes, setAcceptRoutes] = useState(tailnet.settings.accept_routes);

  return (
    <FormDialog
      description={t.tailnetDialogNote}
      onClose={onClose}
      onSubmit={() =>
        write.run(
          () =>
            api.connectTailnet(writes.org, writes.project, {
              tags: tailnetTags(tags),
              accept_routes: acceptRoutes,
              expected_tailnet: expected.trim() || null,
            }),
          onSaved
        )
      }
      {...(tailnet.enabled ? {} : { submitLabel: t.tailnetConnect })}
      title={t.tailnetDialogTitle}
      write={write}
    >
      <TextField
        error={write.fields.tags}
        hint={t.tailnetTagsHint}
        label={t.tailnetTags}
        onChange={setTags}
        value={tags}
      />
      <TextField
        error={write.fields.expected_tailnet}
        hint={t.tailnetExpectedHint}
        label={t.tailnetExpected}
        onChange={setExpected}
        placeholder="example.com"
        value={expected}
      />
      <Checkbox
        checked={acceptRoutes}
        label={t.tailnetAcceptRoutes}
        onChange={(event) => setAcceptRoutes(event.target.checked)}
        size="sm"
      />
    </FormDialog>
  );
}

// ---- Accounts ----

function AccountsSection({
  accounts,
  writes,
  onRetry,
  coworker,
}: {
  accounts: Data["accounts"];
  writes: Writes;
  onRetry: () => void;
  /** An AI coworker's name: the notes speak of it. */
  coworker?: string | undefined;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const connection = useConnectionConfirm(writes.notify);
  const { org, project, manage } = writes;

  if (accounts.status !== "ok") {
    return (
      <FormSection id="accounts" level={3} title={t.accountsListTitle}>
        <SectionState onRetry={onRetry} status={accounts.status} />
      </FormSection>
    );
  }

  const setEnabled = (bindingId: string, enabled: boolean) =>
    api
      .setAccountEnabled(org, project, bindingId, enabled)
      .then(({ notice }) => writes.notify(notice), writes.fail);

  return (
    <>
      <FormSection id="accounts" level={3} title={t.accountsListTitle}>
        {accounts.connections.length === 0 ? (
          <p className="bft-quiet bft-quiet-inline">{t.accountsEmpty}</p>
        ) : (
          <ul aria-label={t.accountsListTitle} className="bft-list bft-setting-rows">
            {accounts.connections.map((account) => {
              const name = [providerLabel(account.provider), account.alias]
                .filter(Boolean)
                .join(" · ");
              return (
                <li className="bft-setting-row" key={account.binding_id}>
                  <span className="bft-setting-row-main">
                    <span className="bft-truncate">{name}</span>
                    <span className="bft-setting-row-sub bft-truncate">
                      {[
                        account.account,
                        account.scopes.join(", "),
                        account.fields.join(", "),
                      ]
                        .filter(Boolean)
                        .join(" · ")}
                    </span>
                  </span>
                  <Status
                    tone={
                      !account.enabled
                        ? "neutral"
                        : account.status === "active"
                          ? "ok"
                          : "warn"
                    }
                  >
                    {account.enabled
                      ? (t.accountStatuses[account.status] ?? humanize(account.status))
                      : t.disabledState}
                  </Status>
                  {manage ? (
                    <RowMenu
                      items={[
                        account.enabled
                          ? {
                              id: "disable",
                              label: t.disable,
                              onAction: () =>
                                void setEnabled(account.binding_id, false),
                            }
                          : {
                              id: "enable",
                              label: t.enable,
                              onAction: () => void setEnabled(account.binding_id, true),
                            },
                        {
                          id: "disconnect",
                          label: t.disconnect,
                          destructive: true,
                          onAction: () =>
                            confirm.ask({
                              title: t.disconnectAccountTitle,
                              description: t.disconnectAccountBody(name),
                              confirmLabel: t.disconnect,
                              action: () =>
                                api
                                  .disconnectAccount(org, project, account.binding_id)
                                  .then(({ notice }) => writes.notify(notice)),
                            }),
                        },
                      ]}
                      name={name}
                    />
                  ) : null}
                </li>
              );
            })}
          </ul>
        )}
        {confirm.dialog}
      </FormSection>
      <FormSection
        description={coworker ? t.plainPlatformsNote(coworker) : t.platformsNote}
        id="platforms"
        level={3}
        title={t.platformsTitle}
      >
        {accounts.providers.length === 0 ? (
          <p className="bft-quiet bft-quiet-inline">{t.noPlatforms}</p>
        ) : null}
        <ul aria-label={t.platformsTitle} className="bft-list bft-setting-rows">
          {accounts.providers.map((platform) => {
            const label = providerLabel(platform.provider);
            return (
              <li className="bft-setting-row" key={platform.provider}>
                <span className="bft-setting-row-main">
                  <span className="bft-truncate">{label}</span>
                </span>
                <Status tone={platform.ready ? "ok" : "warn"}>
                  {platform.ready ? t.ready : t.setupRequired}
                </Status>
                {!manage ? null : platform.ready ? (
                  <Button
                    aria-label={t.connectFor(label)}
                    hierarchy="tertiary-gray"
                    onPress={() =>
                      connection.ask({
                        label,
                        kind: "managed_oauth",
                        action: "connect",
                        dependentMcps: [],
                        credentialConnected: false,
                        input: { label: t.labelOptional, placeholder: label },
                        run: (alias) =>
                          api.connectAccount(org, project, {
                            provider: platform.provider,
                            alias,
                          }),
                      })
                    }
                    size="xs"
                  >
                    {t.connect}
                  </Button>
                ) : writes.orgAdmin ? (
                  <a
                    aria-label={t.configureFor(label)}
                    className="bft-link bft-setting-row-link"
                    href={orgHref(org, "/settings/integrations#oauth")}
                    onClick={spaLinkClick}
                  >
                    {t.configureInOrg}
                  </a>
                ) : null}
              </li>
            );
          })}
          {/* A key the person types on Salix's form; the whole swarm uses it by its name. */}
          <li className="bft-setting-row">
            <span className="bft-setting-row-main">
              <span className="bft-truncate">{t.secretTitle}</span>
              <span className="bft-setting-row-sub bft-truncate">{t.secretNote}</span>
            </span>
            {manage ? (
              <Button
                aria-label={t.addSecretLabel}
                hierarchy="tertiary-gray"
                onPress={() =>
                  connection.ask({
                    label: t.addSecretLabel,
                    kind: "secret",
                    action: "connect",
                    dependentMcps: [],
                    credentialConnected: false,
                    input: {
                      label: t.secretName,
                      placeholder: t.secretNamePlaceholder,
                      hint: t.secretNameHint,
                      required: true,
                      // Saving under a listed name replaces that key.
                      note: (name) =>
                        accounts.connections.some(
                          (account) =>
                            account.provider === "secret" && account.alias === name
                        )
                          ? t.secretNameExists(name)
                          : undefined,
                    },
                    fields: true,
                    run: (alias, fields) =>
                      api.connectAccount(org, project, {
                        provider: "secret",
                        alias,
                        ...(fields.length > 0 ? { fields } : {}),
                      }),
                  })
                }
                size="xs"
              >
                {t.addSecret}
              </Button>
            ) : null}
          </li>
        </ul>
        {!manage ? (
          <p className="bft-form-section-note">{t.adminsOnly}</p>
        ) : !writes.orgAdmin &&
          accounts.providers.some((platform) => !platform.ready) ? (
          <p className="bft-form-section-note">{t.orgAdminRequired}</p>
        ) : null}
        {connection.dialog}
      </FormSection>
    </>
  );
}

function ComposioSection({
  composio,
  writes,
  coworker,
}: {
  composio: Data["composio"];
  writes: Writes;
  /** An AI coworker's name: the note speaks of it. */
  coworker?: string | undefined;
}) {
  const api = useApi();
  const confirm = useConfirm();
  const connection = useConnectionConfirm(writes.notify);
  const { org, project, manage } = writes;

  return (
    <FormSection
      description={coworker ? t.plainComposioNote(coworker) : t.composioNote}
      id="composio"
      level={3}
      title={t.composioTitle}
    >
      {composio.status === "unavailable" ? (
        <p className="bft-quiet bft-quiet-inline">{t.composioUnavailable}</p>
      ) : null}
      <ul aria-label={t.composioTitle} className="bft-list bft-setting-rows">
        {composio.toolkits.map(({ toolkit, account_id: accountId }) => {
          const label = toolkitLabel(toolkit);
          return (
            <li className="bft-setting-row" key={toolkit}>
              <span className="bft-setting-row-main">
                <span className="bft-truncate">{label}</span>
                <span className="bft-setting-row-sub bft-truncate">
                  {t.toolkits[toolkit]?.description ?? ""}
                </span>
              </span>
              {accountId ? <Status tone="ok">{t.connected}</Status> : null}
              {!manage ? (
                accountId || !composio.configured ? null : (
                  <span className="bft-muted bft-setting-row-sub">
                    {t.askSwarmAdmin}
                  </span>
                )
              ) : accountId ? (
                <Button
                  aria-label={t.composioDisconnectFor(label)}
                  hierarchy="tertiary-gray"
                  onPress={() =>
                    confirm.ask({
                      title: t.disconnectAccountTitle,
                      description: t.disconnectAccountBody(label),
                      confirmLabel: t.disconnect,
                      action: () =>
                        api
                          .disconnectComposio(org, project, accountId)
                          .then(({ notice }) => writes.notify(notice)),
                    })
                  }
                  size="xs"
                >
                  {t.disconnect}
                </Button>
              ) : (
                <Button
                  aria-label={t.composioConnectFor(label)}
                  hierarchy="tertiary-gray"
                  isDisabled={!composio.configured}
                  onPress={() =>
                    connection.ask({
                      label,
                      kind: "composio",
                      action: "connect",
                      dependentMcps: [],
                      credentialConnected: false,
                      run: () => api.connectComposio(org, project, toolkit),
                    })
                  }
                  size="xs"
                >
                  {t.connect}
                </Button>
              )}
            </li>
          );
        })}
      </ul>
      {composio.configured ? null : (
        <div className="bft-quiet-row bft-quiet-row-flush">
          <p className="bft-quiet bft-quiet-inline">
            {t.composioNotConfigured} {writes.orgAdmin ? null : t.composioAskOrgAdmin}
          </p>
          {writes.orgAdmin ? (
            <a
              className="bft-link bft-setting-row-link"
              href={orgHref(org, "/settings/integrations#composio")}
              onClick={spaLinkClick}
            >
              {t.configureInOrg}
            </a>
          ) : null}
        </div>
      )}
      {connection.dialog}
      {confirm.dialog}
    </FormSection>
  );
}
