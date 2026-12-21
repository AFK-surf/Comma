import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { Fragment, useRef, useState, type ReactNode } from "react";
import type {
  BftMeetingCalendarSource,
  BftMeetingConnect,
  BftMeetingRecord,
  BftMeetingSeries,
  BftMeetingStatus,
  BftMeetingsOverview,
} from "./api";
import { writeErrorMessage } from "./dialogs";
import { showFlash } from "./flash";
import { formatDateTime } from "./format";
import { messages } from "./messages";
import { meetingsPaths, orgHref, projectHref } from "./navSpec";
import { useApi, useResource, type Resource } from "./resource";
import { navigate, type MeetingsView } from "./router";
import {
  EditableData,
  FormActions,
  FormSection,
  SaveButton,
  SettingsPage,
  TextField,
  useWrite,
} from "./settingsForm";
import { Skeleton } from "./states";

const noChannel = "__none__";

const t = messages.meetings;

export interface Swarm {
  id: string;
  name: string;
}

// The choice made last per organization and address parameter: sidebar links
// carry no `?project=` (Meetings, Data policy) or `?agent=` (Slack triage).
const chosen = new Map<string, string>();

/**
 * The item in `?<param>=`, else the one chosen last, else the first. `missing`
 * is set when the address asked for an item that is not in `items`.
 */
export function useSwarmChoice<T extends { id: string }>(
  org: string,
  items: readonly T[],
  param = "project"
) {
  const key = `${param}:${org}`;
  const [requested] = useState(() =>
    new URLSearchParams(window.location.search).get(param)
  );
  const [id, setId] = useState(() => requested ?? chosen.get(key));
  const choose = (next: string) => {
    chosen.set(key, next);
    setId(next);
    const url = new URL(window.location.href);
    url.searchParams.set(param, next);
    window.history.replaceState(null, "", url);
  };
  const item = items.find((candidate) => candidate.id === id) ?? items[0];
  const missing =
    requested !== null &&
    id === requested &&
    items.length > 0 &&
    item?.id !== requested;
  return [item, choose, missing] as const;
}

export function SwarmPicker({
  swarms,
  value,
  onChange,
}: {
  swarms: readonly Swarm[];
  value: string | undefined;
  onChange: (id: string) => void;
}) {
  return swarms.length > 1 ? (
    <Dropdown
      ariaLabel={t.swarm}
      items={swarms.map((swarm) => ({ id: swarm.id, label: swarm.name }))}
      onChange={onChange}
      size="sm"
      width="content"
      {...(value ? { value } : {})}
    />
  ) : null;
}

/** A page with no Agent Swarm to show yet. */
export function NoSwarms({ body }: { body: string }) {
  return (
    <div className="bft-state">
      <h2>{t.noSwarmsTitle}</h2>
      <p>{body}</p>
    </div>
  );
}

const meta: Record<MeetingsView, [string, string]> = {
  upcoming: [t.upcomingTitle, t.upcomingDescription],
  past: [t.pastTitle, t.pastDescription],
  settings: [t.settingsTitle, t.settingsDescription],
};

export function MeetingsPage({
  org,
  view,
  swarms,
}: {
  org: string;
  view: MeetingsView;
  swarms: readonly Swarm[];
}) {
  const api = useApi();
  const [swarm, choose] = useSwarmChoice(org, swarms);
  const project = swarm?.id ?? "";
  const [cursors, setCursors] = useState<string[]>([]);
  const cursor = cursors[cursors.length - 1] ?? null;
  // Upcoming and Settings read the overview; Past reads one history page.
  const [resource, retry] = useResource<unknown>(
    `meetings:${view}:${org}:${project}:${cursor ?? ""}`,
    (signal) =>
      !swarm
        ? Promise.resolve(null)
        : view === "past"
          ? api.meetingHistory(org, project, cursor, signal)
          : api.meetings(org, project, signal)
  );
  const [title, baseDescription] = meta[view];
  const historyProvider =
    view === "past" && resource.state === "ready" && resource.data
      ? (resource.data as { provider?: string | null }).provider
      : null;
  const description =
    historyProvider === "feishu" || historyProvider === "lark"
      ? t.larkPastDescription
      : baseDescription;

  return (
    <SettingsPage
      actions={
        <>
          <SwarmPicker
            onChange={(id) => {
              setCursors([]);
              choose(id);
            }}
            swarms={swarms}
            value={swarm?.id}
          />
          {swarm && view !== "settings" ? (
            <button className="bft-btn" onClick={retry} type="button">
              {t.refresh}
            </button>
          ) : null}
        </>
      }
      description={description}
      onRetry={retry}
      resource={resource}
      title={title}
      wide
    >
      {(data) =>
        data === null ? (
          <NoSwarms body={t.noSwarmsBody} />
        ) : view === "past" ? (
          <History
            cursors={cursors}
            history={data as Parameters<typeof History>[0]["history"]}
            onPage={setCursors}
          />
        ) : view === "upcoming" ? (
          <Upcoming
            org={org}
            overview={data as BftMeetingsOverview}
            project={project}
          />
        ) : (
          // Newer settings (after cached ones) seed the form again until it
          // is edited; another Agent Swarm starts it over.
          <EditableData data={data as BftMeetingsOverview} key={project}>
            {(overview) => (
              <SettingsForm org={org} overview={overview} project={project} />
            )}
          </EditableData>
        )
      }
    </SettingsPage>
  );
}

const tones: Partial<Record<BftMeetingStatus, string>> = {
  ready: "ok",
  queued: "ok",
  failed: "warn",
  timed_out: "warn",
  not_sent: "warn",
};

function Upcoming({
  org,
  project,
  overview,
}: {
  org: string;
  project: string;
  overview: BftMeetingsOverview;
}) {
  const [open, setOpen] = useState<BftMeetingsOverview["events"][number] | null>(null);
  const { settings, events } = overview;
  // Members' calendars send each reminder by DM, not to the channel.
  const members = settings.calendar_scope === "members";
  const status = (event: { status: BftMeetingStatus }) =>
    (members && event.status === "ready"
      ? t.membersReady
      : t.statuses[event.status]) ?? ["", ""];

  return (
    <div className="bft-settings-grid">
      <FormSection
        action={<span className="bft-count">{events.length}</span>}
        description={t.localTime}
        title={t.next24}
      >
        {events.length === 0 ? (
          <div className="bft-quiet bft-quiet-inline">
            <p>{t.emptyTitle}</p>
            <p>{members ? t.membersEmptyBody : t.emptyBody}</p>
          </div>
        ) : (
          <ul className="bft-list">
            {events.map((event) => (
              <li key={event.meeting_plan_id}>
                <button
                  className="bft-plugin-row bft-meeting-row"
                  onClick={() => setOpen(event)}
                  type="button"
                >
                  <time>{formatDateTime(event.start_ms)}</time>
                  <span className="bft-setting-row-main">
                    <span className="bft-plugin-name">{event.title ?? t.untitled}</span>
                    <span className="bft-plugin-description">
                      {members && event.recipients.length ? (
                        <Recipients limit={2} recipients={event.recipients} />
                      ) : (
                        status(event)[1]
                      )}
                    </span>
                  </span>
                  <span className="bft-status" data-tone={tones[event.status]}>
                    {status(event)[0]}
                  </span>
                </button>
              </li>
            ))}
          </ul>
        )}
        {["degraded", "unavailable", "pending"].includes(
          overview.calendar_health ?? ""
        ) ? (
          <p className="bft-notice">{t.healthIncomplete}</p>
        ) : null}
        {overview.truncated ? (
          <p className="bft-notice">{members ? t.membersTruncated : t.truncated}</p>
        ) : null}
      </FormSection>
      <FormSection title={t.statusTitle}>
        <p className="bft-status" data-tone={settings.enabled ? "ok" : undefined}>
          {settings.enabled ? t.enabled : t.disabled}
        </p>
        {settings.enabled ? (
          <dl className="bft-kv">
            {/* Members' calendars use the channel only for join notices and minutes. */}
            {(settings.channel || settings.channel_id) &&
            (!members || settings.mode === "join") ? (
              <div>
                <dt>
                  {settings.provider === "feishu" || settings.provider === "lark"
                    ? t.chatLabel
                    : t.channel}
                </dt>
                <dd>
                  {settings.provider === "feishu" || settings.provider === "lark"
                    ? settings.channel || settings.channel_id || ""
                    : `#${(settings.channel || settings.channel_id || "").replace(/^#/, "")}`}
                </dd>
              </div>
            ) : null}
            <div>
              <dt>{t.calendars}</dt>
              <dd>
                {members
                  ? (settings.calendar_source === "feishu_lark"
                      ? t.larkMemberAccounts
                      : t.memberAccounts)(overview.member_calendars ?? 0)
                  : settings.calendar_selections
                      .map((calendar) => calendar.name ?? calendar.calendar_id)
                      .join(", ")}
              </dd>
            </div>
            <div>
              <dt>{t.lead}</dt>
              <dd>{t.minutesBefore(settings.preparation_lead_minutes ?? 10)}</dd>
            </div>
            {members ? null : (
              <div>
                <dt>{t.scope}</dt>
                <dd>{settings.series.length ? t.scopeSeries : t.scopeAll}</dd>
              </div>
            )}
          </dl>
        ) : (
          <p className="bft-quiet bft-quiet-inline">{t.notConfigured}</p>
        )}
        {overview.runtime_enabled ? null : (
          <p className="bft-notice">{t.runtimeDisabled}</p>
        )}
      </FormSection>
      {open ? (
        <ReportDialog
          description={status(open)[1]}
          onClose={() => setOpen(null)}
          org={org}
          plan={open.meeting_plan_id}
          project={project}
          recipients={members ? open.recipients : []}
          title={open.title ?? t.untitled}
        />
      ) : null}
    </div>
  );
}

type MeetingRecipient = BftMeetingsOverview["events"][number]["recipients"][number];

/**
 * Members' reminder recipients. One that Slack cannot find gets no DM and is
 * marked. With a limit, marked ones are listed first so the mark stays visible.
 */
function Recipients({
  recipients,
  limit,
}: {
  recipients: readonly MeetingRecipient[];
  limit?: number;
}) {
  const shown =
    limit === undefined
      ? recipients
      : recipients
          .toSorted((a, b) => Number(b.slack_unmatched) - Number(a.slack_unmatched))
          .slice(0, limit);
  return (
    <>
      {limit === undefined ? null : t.recipientsTo}
      {shown.map((recipient, index) => (
        <Fragment key={recipient.email}>
          {index ? t.recipientsSeparator : null}
          {recipient.email}
          {recipient.slack_unmatched ? (
            <>
              {" "}
              <span className="bft-recipient-unmatched">{t.notInSlack}</span>
            </>
          ) : null}
        </Fragment>
      ))}
      {limit !== undefined && recipients.length > limit
        ? ` +${recipients.length - limit}`
        : null}
    </>
  );
}

function ReportDialog({
  org,
  project,
  plan,
  title,
  description,
  recipients,
  onClose,
}: {
  org: string;
  project: string;
  plan: string;
  title: string;
  description: string;
  recipients: readonly MeetingRecipient[];
  onClose: () => void;
}) {
  const api = useApi();
  const [report] = useResource(`meeting-report:${project}:${plan}`, () =>
    api.meetingReport(org, project, plan)
  );
  return (
    <DetailDialog description={description} onClose={onClose} title={title}>
      {recipients.length ? (
        <>
          <h3 className="bft-field-label">{t.recipientsTitle}</h3>
          <p className="bft-report">
            <Recipients recipients={recipients} />
          </p>
        </>
      ) : null}
      <h3 className="bft-field-label">{t.sharedPreparation}</h3>
      {report.state === "loading" ? (
        <Skeleton height={14} />
      ) : report.state === "error" ? (
        <p className="bft-dialog-error">{t.reportFailed}</p>
      ) : report.data ? (
        <p className="bft-report">{report.data}</p>
      ) : (
        <p className="bft-dialog-note">{t.noReport}</p>
      )}
      <p className="bft-form-section-note">{t.teamOnly}</p>
    </DetailDialog>
  );
}

/** A read-only detail in the shared dialog, scrolling inside its body. */
export function DetailDialog({
  title,
  description,
  onClose,
  children,
}: {
  title: string;
  description: string;
  onClose: () => void;
  children: ReactNode;
}) {
  return (
    <Dialog
      actions={[{ label: t.close, hierarchy: "secondary-gray", onPress: onClose }]}
      className="bft-dialog-wide"
      description={description}
      isOpen
      onOpenChange={(isOpen) => {
        if (!isOpen) onClose();
      }}
      title={title}
    >
      <ScrollArea
        className="bft-dialog-body"
        edgeEffect="none"
        orientation="vertical"
        scrollbarVisibility="hover"
        viewportClassName="bft-dialog-scroll"
      >
        <div className="bft-form">{children}</div>
      </ScrollArea>
    </Dialog>
  );
}

function History({
  history,
  cursors,
  onPage,
}: {
  history: {
    channel: string | null;
    provider?: string | null;
    meetings: BftMeetingRecord[];
    next_cursor: string | null;
  };
  cursors: string[];
  onPage: (cursors: string[]) => void;
}) {
  const [open, setOpen] = useState<BftMeetingRecord | null>(null);
  const lark = history.provider === "feishu" || history.provider === "lark";
  const channelLabel = history.channel
    ? lark
      ? history.channel
      : `#${history.channel}`
    : null;
  const canvasLabel = lark ? t.larkCanvas : t.canvas;
  const recording = (record: BftMeetingRecord) =>
    t.recordings[record.recording_status ?? "none"] ?? t.recordings.none ?? ["", ""];
  const facts = (record: BftMeetingRecord) =>
    [
      t.recordStatuses[record.status ?? ""],
      recording(record)[0],
      record.canvas_url && canvasLabel,
    ]
      .filter(Boolean)
      .join(" · ");

  return (
    <FormSection
      description={
        history.channel
          ? lark
            ? t.larkHistoryChannel(history.channel)
            : t.historyChannel(history.channel)
          : undefined
      }
      title={channelLabel ?? t.pastTitle}
    >
      {history.meetings.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.historyEmpty}</p>
      ) : (
        <ul className="bft-list">
          {history.meetings.map((record) => (
            <li key={record.meeting_id}>
              <button
                className="bft-plugin-row bft-meeting-row"
                onClick={() => setOpen(record)}
                type="button"
              >
                <time>{formatDateTime(record.start_ms)}</time>
                <span className="bft-setting-row-main">
                  <span className="bft-plugin-name">{record.title ?? t.untitled}</span>
                  <span className="bft-plugin-description">{facts(record)}</span>
                </span>
              </button>
            </li>
          ))}
        </ul>
      )}
      {cursors.length > 0 || history.next_cursor ? (
        <div className="bft-form-actions">
          {cursors.length > 0 ? (
            <Button hierarchy="secondary-gray" onPress={() => onPage([])} size="medium">
              {t.firstPage}
            </Button>
          ) : null}
          {history.next_cursor ? (
            <Button
              hierarchy="secondary-gray"
              onPress={() => onPage([...cursors, history.next_cursor ?? ""])}
              size="medium"
            >
              {t.nextPage}
            </Button>
          ) : null}
        </div>
      ) : null}
      {open ? (
        <DetailDialog
          description={[
            channelLabel,
            t.recordStatuses[open.status ?? ""],
            formatDateTime(open.start_ms),
          ]
            .filter(Boolean)
            .join(" · ")}
          onClose={() => setOpen(null)}
          title={open.title ?? t.untitled}
        >
          <dl className="bft-plugin-facts">
            <dt>{t.recording}</dt>
            <dd>
              {open.recording_url ? (
                <a
                  className="bft-link"
                  href={open.recording_url}
                  rel="noopener noreferrer"
                  target="_blank"
                >
                  {lark ? t.larkOpenRecording : t.openRecording}
                </a>
              ) : (
                recording(open)[1]
              )}
            </dd>
            <dt>{canvasLabel}</dt>
            <dd>
              {open.canvas_url ? (
                <a
                  className="bft-link"
                  href={open.canvas_url}
                  rel="noopener noreferrer"
                  target="_blank"
                >
                  {lark ? t.larkOpenCanvas : t.openCanvas}
                </a>
              ) : lark ? (
                t.larkNoCanvas
              ) : (
                t.noCanvas
              )}
            </dd>
          </dl>
          <p className="bft-form-section-note">
            {lark ? t.larkLinkAccess : t.linkAccess}
          </p>
          {open.thread_url ? (
            <a
              className="bft-link"
              href={open.thread_url}
              rel="noopener noreferrer"
              target="_blank"
            >
              {lark ? t.larkOpenThread : t.openThread}
            </a>
          ) : null}
        </DetailDialog>
      ) : null}
    </FormSection>
  );
}

const calendarKey = (calendar: { account_id: string; calendar_id: string }) =>
  JSON.stringify([calendar.account_id, calendar.calendar_id]);
const seriesKey = (series: BftMeetingSeries) =>
  JSON.stringify([series.account_id, series.calendar_id, series.event_id]);
const botName = (bot: BftMeetingConnect) =>
  bot.app_name ?? bot.bot_username ?? t.botUnnamed;
const larkBot = (bot: BftMeetingConnect | undefined) =>
  bot?.provider === "feishu" || bot?.provider === "lark";
const botMeta = (bot: BftMeetingConnect) => {
  if (larkBot(bot)) return t.providerNames[bot.provider] ?? bot.provider;
  const workspace = bot.workspace_name ?? t.workspaceUnknown;
  return bot.app_name && bot.bot_username && bot.app_name !== bot.bot_username
    ? `@${bot.bot_username} · ${workspace}`
    : workspace;
};
const botStates = ["connected", "unconnected", "unavailable"];
// The picker keeps at most 500 channels in one interactive page.
const channelLimit = 500;

type MeetingCalendar = {
  account_id: string;
  calendar_id: string;
  name: string | null;
  account_name: string | null;
};

/**
 * Adds a Feishu/Lark team calendar the bot cannot read yet: found by name
 * among the organization's public calendars, or named by its ID. The bot's
 * app subscribes to it.
 */
function TeamCalendarFinder({
  org,
  project,
  connect,
  busy,
  onAdd,
}: {
  org: string;
  project: string;
  connect: string;
  busy: boolean;
  onAdd: (calendar: MeetingCalendar) => void;
}) {
  const api = useApi();
  const [query, setQuery] = useState("");
  const [id, setId] = useState("");
  const [found, setFound] = useState<Resource<MeetingCalendar[]>>();
  const [pending, setPending] = useState(false);
  const [notice, setNotice] = useState<{ error: boolean; text: string }>();

  const search = () => {
    if (!query.trim()) return;
    setFound({ state: "loading" });
    api.meetingCalendarSearch(org, project, connect, query.trim()).then(
      (result) => setFound({ state: "ready", data: result.calendars }),
      (error: unknown) => setFound({ state: "error", error: writeErrorMessage(error) })
    );
  };

  const subscribe = (calendarId: string) => {
    setPending(true);
    setNotice(undefined);
    api.subscribeMeetingCalendar(org, project, connect, calendarId).then(
      ({ calendar }) => {
        setPending(false);
        setId("");
        onAdd(calendar);
        setNotice({
          error: false,
          text: t.larkAdded(calendar.name ?? calendar.calendar_id),
        });
      },
      (error: unknown) => {
        setPending(false);
        // No message: the browser is already leaving for the login page.
        const text = writeErrorMessage(error);
        setNotice(text ? { error: true, text } : undefined);
      }
    );
  };

  const disabled = busy || pending || !connect;

  return (
    <div className="bft-checklist">
      <p className="bft-field-label">{t.larkFindCalendar}</p>
      <div className="bft-route-connect bft-route-connect-field">
        <TextField
          disabled={disabled}
          label={t.larkSearchLabel}
          onChange={setQuery}
          placeholder={t.larkSearchPlaceholder}
          value={query}
        />
        <Button
          disabled={disabled || !query.trim() || found?.state === "loading"}
          hierarchy="secondary-gray"
          onPress={search}
          size="medium"
        >
          {t.larkSearch}
        </Button>
      </div>
      {found?.state === "error" ? (
        <p className="bft-dialog-error" role="alert">
          {String(found.error ?? "")}
        </p>
      ) : found?.state === "ready" ? (
        found.data.length === 0 ? (
          <p className="bft-form-section-note">{t.larkNoResults}</p>
        ) : (
          found.data.map((calendar) => (
            <div className="bft-route-connect" key={calendar.calendar_id}>
              <span>{calendar.name ?? calendar.calendar_id}</span>
              <Button
                disabled={disabled}
                hierarchy="secondary-gray"
                onPress={() => subscribe(calendar.calendar_id)}
                size="medium"
              >
                {t.larkAdd}
              </Button>
            </div>
          ))
        )
      ) : null}
      <div className="bft-route-connect bft-route-connect-field">
        <TextField
          disabled={disabled}
          label={t.larkIdLabel}
          onChange={setId}
          placeholder={t.larkIdPlaceholder}
          value={id}
        />
        <Button
          disabled={disabled || !id.trim()}
          hierarchy="secondary-gray"
          onPress={() => subscribe(id.trim())}
          size="medium"
        >
          {t.larkAdd}
        </Button>
      </div>
      {notice ? (
        <p
          className={notice.error ? "bft-dialog-error" : "bft-form-section-note"}
          role={notice.error ? "alert" : "status"}
        >
          {notice.text}
        </p>
      ) : null}
    </div>
  );
}

function SettingsForm({
  org,
  project,
  overview,
}: {
  org: string;
  project: string;
  overview: BftMeetingsOverview;
}) {
  const api = useApi();
  const write = useWrite();
  const saved = overview.settings;
  const savedBot = overview.connects.find(
    (item) => item.connect_id === saved.connect_id
  );
  // Settings saved before the choice existed read the calendars of their
  // bot's own platform.
  const savedSource: BftMeetingCalendarSource =
    saved.calendar_source ?? (larkBot(savedBot) ? "feishu_lark" : "google");
  const [draft, setDraft] = useState(() => ({
    connect:
      saved.connect_id ??
      overview.connects.find((bot) => bot.state === "connected")?.connect_id ??
      "",
    source: saved.calendar_scope,
    calendarSource: savedSource,
    organizer: saved.delivery === "organizer",
    calendars: saved.calendar_selections.map(calendarKey),
    series: saved.series[0] ? seriesKey(saved.series[0]) : "",
    scope: saved.series.length ? "series" : "all",
    seriesCalendar: "",
    lead: String(saved.preparation_lead_minutes ?? 10),
    channel: saved.channel_id ?? "",
    research: saved.research_enabled !== false,
    writeback: saved.calendar_writeback === true,
    autojoin: saved.mode === "join",
    personal: Boolean(saved.connect_id) && saved.personal_preparation !== false,
    channelNotice: saved.channel_notice !== false,
  }));
  const set = (patch: Partial<typeof draft>) =>
    setDraft((value) => ({ ...value, ...patch }));
  const members = draft.source === "members";
  const [catalog, reload] = useResource(
    `meeting-catalog:${project}:${draft.connect}:${draft.source}:${draft.calendarSource}`,
    () =>
      draft.connect
        ? api.meetingCatalog(
            org,
            project,
            draft.connect,
            draft.source,
            draft.calendarSource
          )
        : Promise.resolve(null)
  );
  const [more, setMore] = useState<{
    channels: { id: string; name: string }[];
    next: string | null;
  }>();
  const [seriesPage, setSeriesPage] =
    useState<Resource<{ meetings: BftMeetingSeries[]; next_cursor: string | null }>>();
  const [invalid, setInvalid] = useState<string>();
  // Each load-more remembers the request it answers; a bot or calendar change
  // starts a new one, so a late page for the previous choice is dropped.
  const channelRequest = useRef(0);
  const seriesRequest = useRef(0);
  const [channelsLoading, setChannelsLoading] = useState(false);
  const ready = catalog.state === "ready" ? catalog.data : null;
  const bot = overview.connects.find((item) => item.connect_id === draft.connect);
  // A Feishu/Lark bot writes to people with its own app permissions; Slack's
  // DM scopes are a Slack question.
  const lark = larkBot(bot);
  // The bot's own Feishu/Lark calendars; a Slack bot always reads Google's.
  const larkCalendars = lark && draft.calendarSource === "feishu_lark";
  const scopesReady = lark || bot?.missing_scopes?.length === 0;
  const [added, setAdded] = useState<NonNullable<typeof ready>["calendars"]>([]);
  const calendars = [...(ready?.calendars ?? []), ...added].filter(
    (calendar, index, all) =>
      all.findIndex((c) => calendarKey(c) === calendarKey(calendar)) === index
  );
  const accounts = [
    ...new Set(calendars.map((calendar) => calendar.account_name ?? "")),
  ];
  const channels = [
    ...(saved.channel_id && saved.connect_id === draft.connect
      ? [{ id: saved.channel_id, name: saved.channel ?? saved.channel_id }]
      : []),
    ...(ready?.channels ?? []),
    ...(more?.channels ?? []),
  ].filter(
    (channel, index, all) => all.findIndex((c) => c.id === channel.id) === index
  );
  const nextChannels = more ? more.next : (ready?.next_cursor ?? null);
  const seriesOptions = [
    ...saved.series,
    ...(seriesPage?.state === "ready" ? seriesPage.data.meetings : []),
  ].filter(
    (item, index, all) =>
      all.findIndex((s) => seriesKey(s) === seriesKey(item)) === index
  );

  const changeBot = (connect: string) => {
    // A different bot needs its own permission check for attendee DMs.
    // The saved channel belongs to the saved bot only.
    const next = overview.connects.find((item) => item.connect_id === connect);
    setDraft((value) => {
      // Feishu/Lark calendars go with a Feishu/Lark bot only. Moving the
      // notices of Google calendars to another bot keeps the calendars.
      const calendarSource: BftMeetingCalendarSource = !larkBot(next)
        ? "google"
        : connect === saved.connect_id
          ? savedSource
          : value.calendarSource === "google" && saved.connect_id
            ? "google"
            : "feishu_lark";
      return {
        ...value,
        connect,
        personal: false,
        organizer: false,
        channel: connect === saved.connect_id ? (saved.channel_id ?? "") : "",
        calendarSource,
        ...(calendarSource === value.calendarSource
          ? {}
          : { calendars: [], series: "", scope: "all", seriesCalendar: "" }),
      };
    });
    setAdded([]);
    channelRequest.current += 1;
    seriesRequest.current += 1;
    setChannelsLoading(false);
    setMore(undefined);
    setSeriesPage(undefined);
  };

  const changeCalendarSource = (calendarSource: BftMeetingCalendarSource) => {
    if (calendarSource === draft.calendarSource) return;
    // Calendars of one source mean nothing to the other.
    set({
      calendarSource,
      calendars: [],
      series: "",
      scope: "all",
      seriesCalendar: "",
    });
    setAdded([]);
    seriesRequest.current += 1;
    setSeriesPage(undefined);
  };

  const changeScope = (source: typeof draft.source) =>
    // Members' calendars were always joined: switching to them starts with
    // joining on, as before.
    set(
      source === "members" && saved.calendar_scope !== "members"
        ? { source, autojoin: true }
        : { source }
    );

  const changeSeriesCalendar = (seriesCalendar: string) => {
    set({ seriesCalendar });
    if (seriesCalendar === draft.seriesCalendar) return;
    seriesRequest.current += 1;
    setSeriesPage(undefined);
  };

  const loadSeries = (cursor: string | null) => {
    const calendar = calendars.find(
      (item) => calendarKey(item) === draft.seriesCalendar
    );
    if (!calendar) {
      setSeriesPage({ state: "error", error: t.needCalendarFirst });
      return;
    }
    const previous =
      seriesPage?.state === "ready" && cursor ? seriesPage.data.meetings : [];
    const request = ++seriesRequest.current;
    setSeriesPage({ state: "loading" });
    api
      .meetingSeries(
        org,
        project,
        draft.connect,
        calendar,
        cursor,
        draft.calendarSource
      )
      .then(
        (page) => {
          if (request !== seriesRequest.current) return;
          setSeriesPage({
            state: "ready",
            data: { ...page, meetings: [...previous, ...page.meetings] },
          });
        },
        (error: unknown) => {
          if (request !== seriesRequest.current) return;
          setSeriesPage({ state: "error", error: writeErrorMessage(error) });
        }
      );
  };

  const loadChannels = () => {
    if (!nextChannels || channelsLoading) return;
    const request = ++channelRequest.current;
    setChannelsLoading(true);
    api.meetingChannels(org, project, draft.connect, nextChannels).then(
      (page) => {
        if (request !== channelRequest.current) return;
        setChannelsLoading(false);
        const known = [...(more?.channels ?? []), ...page.channels];
        const room = channelLimit - (ready?.channels.length ?? 0);
        setMore({
          channels: known.slice(0, room),
          next: known.length < room ? page.next_cursor : null,
        });
      },
      (error: unknown) => {
        if (request !== channelRequest.current) return;
        setChannelsLoading(false);
        setInvalid(writeErrorMessage(error));
      }
    );
  };

  const done = () => {
    const upcoming = orgHref(org, meetingsPaths.upcoming);
    showFlash({ kind: "info", text: t.savedNotice }, upcoming);
    navigate(`${upcoming}?project=${encodeURIComponent(project)}`);
  };

  const submit = () => {
    const delivery = draft.organizer ? ("organizer" as const) : ("channel" as const);
    if (lark && !members && !draft.channelNotice && !draft.personal && !draft.autojoin)
      return setInvalid(t.needDelivery);
    if (lark && !draft.channel) {
      if (members && draft.autojoin && !draft.organizer)
        return setInvalid(t.needChatMembers);
      if (!members && draft.autojoin && draft.channelNotice)
        return setInvalid(t.needChatJoin);
      if (!members && draft.autojoin && !draft.organizer)
        return setInvalid(t.needChatMembers);
      if (!members && !draft.autojoin && draft.channelNotice)
        return setInvalid(t.needChat);
    }
    // A Slack preparation without a team channel needs the same choices as
    // the server's CalendarConfiguration.team_channel_optional?/1.
    if (!lark && !draft.channel) {
      if (members && draft.autojoin && !draft.organizer)
        return setInvalid(t.needChannelMembers);
      if (!members && draft.autojoin && (draft.channelNotice || !draft.organizer))
        return setInvalid(t.needChannelJoin);
      if (!members && !draft.autojoin && (draft.channelNotice || !draft.personal))
        return setInvalid(t.needChannelPrepare);
    }
    if (members && !draft.autojoin && !draft.personal)
      return setInvalid(t.needMembersAction);
    if (members) {
      setInvalid(undefined);
      write.run(
        () =>
          api.saveMeetings(org, project, {
            enabled: true,
            connect_id: draft.connect,
            channel_id: draft.channel,
            calendar_scope: "members",
            calendar_source: draft.calendarSource,
            delivery,
            calendar_selections: [],
            preparation_lead_minutes: Number(draft.lead),
            research_enabled: draft.personal && draft.research,
            calendar_writeback: false,
            autojoin: draft.autojoin,
            personal_preparation: draft.personal,
            channel_notice: false,
            series: [],
          }),
        done
      );
      return;
    }
    const selections = calendars
      .filter((calendar) => draft.calendars.includes(calendarKey(calendar)))
      .map(({ account_id, calendar_id }) => ({ account_id, calendar_id }));
    const series = seriesOptions.filter((item) => seriesKey(item) === draft.series);
    if (selections.length === 0) return setInvalid(t.needCalendar);
    if (draft.scope === "series" && series.length === 0)
      return setInvalid(t.needSeries);
    setInvalid(undefined);
    write.run(
      () =>
        api.saveMeetings(org, project, {
          enabled: true,
          connect_id: draft.connect,
          channel_id: draft.channel,
          calendar_scope: "selected",
          calendar_source: draft.calendarSource,
          delivery,
          calendar_selections: selections,
          preparation_lead_minutes: Number(draft.lead),
          research_enabled: draft.research,
          calendar_writeback: !lark && draft.writeback && draft.channelNotice,
          autojoin: draft.autojoin,
          personal_preparation: draft.personal,
          channel_notice: draft.channelNotice,
          series: draft.scope === "series" ? series : [],
        }),
      done
    );
  };

  const connections = projectHref(org, project, "/connections");
  const busy = write.busy;

  return (
    <div className="bft-settings-grid">
      <div>
        <FormSection description={t.destinationHint} title={t.destinationTitle}>
          {overview.connects.length === 0 && !saved.connect_id ? (
            <p className="bft-quiet bft-quiet-inline">{t.noBotsAny}</p>
          ) : (
            <Dropdown
              ariaLabel={t.destinationTitle}
              className="bft-form-field"
              disabled={busy}
              items={[
                ...overview.connects
                  .toSorted(
                    (a, b) => botStates.indexOf(a.state) - botStates.indexOf(b.state)
                  )
                  .map((item) => ({
                    id: item.connect_id,
                    label: botName(item),
                    subtitle: `${botMeta(item)} · ${t.botPreparation[item.preparation] ?? ""}`,
                    group:
                      (larkBot(item) ? t.larkBotGroups : t.botGroups)[item.state] ??
                      item.state,
                  })),
                // A saved bot that is gone still shows what was chosen.
                ...(saved.connect_id && !savedBot
                  ? [
                      {
                        id: saved.connect_id,
                        label: t.botRemoved,
                        subtitle: saved.connect_id,
                      },
                    ]
                  : []),
              ]}
              onChange={changeBot}
              placeholder={t.selectDestination}
              size="sm"
              {...(draft.connect ? { value: draft.connect } : {})}
            />
          )}
        </FormSection>
        <FormSection title={t.calendarSource}>
          {lark ? (
            <Dropdown
              ariaLabel={t.calendarKind}
              className="bft-form-field"
              disabled={busy}
              items={[
                { id: "google", label: t.calendarKinds.google ?? "" },
                { id: "feishu_lark", label: t.calendarKinds.feishu_lark ?? "" },
              ]}
              onChange={(kind) =>
                changeCalendarSource(kind as BftMeetingCalendarSource)
              }
              size="sm"
              value={draft.calendarSource}
            />
          ) : null}
          <Dropdown
            ariaLabel={t.calendarSource}
            className="bft-form-field"
            disabled={busy}
            items={[
              { id: "selected", label: t.sourceSelected },
              { id: "members", label: t.sourceMembers },
            ]}
            onChange={(source) => changeScope(source as typeof draft.source)}
            size="sm"
            value={draft.source}
          />
          {members ? (
            <>
              <p className="bft-form-section-note">
                {larkCalendars ? t.larkMembersHint : t.membersHint}
              </p>
              {catalog.state === "error" ? (
                <p className="bft-dialog-error" role="alert">
                  {writeErrorMessage(catalog.error)}
                </p>
              ) : ready ? (
                <p className="bft-form-section-note">
                  {(larkCalendars ? t.larkMemberAccounts : t.memberAccounts)(
                    ready.member_accounts ?? 0
                  )}
                </p>
              ) : null}
              <a
                className="bft-link bft-setting-row-link"
                href={connections}
                rel="noopener noreferrer"
                target="_blank"
              >
                {larkCalendars ? t.larkConnectAccounts : t.connectCalendar}
              </a>
            </>
          ) : null}
        </FormSection>
        {members ? null : (
          <FormSection
            action={
              <button
                className="bft-btn bft-btn-sm"
                disabled={busy}
                onClick={reload}
                type="button"
              >
                {t.reload}
              </button>
            }
            description={larkCalendars ? t.larkCalendarsHint : t.calendarsHint}
            title={t.calendarsTitle}
          >
            {catalog.state === "loading" ? (
              <Skeleton height={14} />
            ) : catalog.state === "error" ? (
              <p className="bft-dialog-error" role="alert">
                {writeErrorMessage(catalog.error)}
              </p>
            ) : (
              accounts.map((account) => (
                <div className="bft-checklist" key={account}>
                  <p className="bft-field-label">
                    {larkCalendars
                      ? account === "app"
                        ? t.larkAppCalendars
                        : t.larkPersonCalendars(account)
                      : t.googleCalendar(account)}
                  </p>
                  {calendars
                    .filter((calendar) => (calendar.account_name ?? "") === account)
                    .map((calendar) => {
                      const key = calendarKey(calendar);
                      return (
                        <Checkbox
                          checked={draft.calendars.includes(key)}
                          disabled={busy}
                          key={key}
                          label={calendar.name ?? calendar.calendar_id}
                          onChange={(event) =>
                            set({
                              calendars: event.target.checked
                                ? [...draft.calendars, key]
                                : draft.calendars.filter((value) => value !== key),
                            })
                          }
                          size="sm"
                        />
                      );
                    })}
                </div>
              ))
            )}
            {larkCalendars ? (
              <TeamCalendarFinder
                busy={busy}
                connect={draft.connect}
                onAdd={(calendar) => {
                  setAdded((value) => [...value, calendar]);
                  const key = calendarKey(calendar);
                  setDraft((value) =>
                    value.calendars.includes(key)
                      ? value
                      : { ...value, calendars: [...value.calendars, key] }
                  );
                }}
                org={org}
                project={project}
              />
            ) : (
              <a
                className="bft-link bft-setting-row-link"
                href={connections}
                rel="noopener noreferrer"
                target="_blank"
              >
                {t.connectCalendar}
              </a>
            )}
          </FormSection>
        )}
        {members ? null : (
          <FormSection title={t.scopeLabel}>
            <Dropdown
              ariaLabel={t.scopeLabel}
              className="bft-form-field"
              disabled={busy}
              items={[
                { id: "all", label: t.scopeAll },
                { id: "series", label: t.scopeSeries },
              ]}
              onChange={(scope) => set({ scope })}
              size="sm"
              value={draft.scope}
            />
            {draft.scope === "series" ? (
              <>
                <div className="bft-route-connect bft-route-connect-field">
                  <Dropdown
                    className="bft-form-field"
                    disabled={busy}
                    items={calendars
                      .filter((calendar) =>
                        draft.calendars.includes(calendarKey(calendar))
                      )
                      .map((calendar) => ({
                        id: calendarKey(calendar),
                        label: calendar.name ?? calendar.calendar_id,
                      }))}
                    label={t.seriesCalendar}
                    onChange={changeSeriesCalendar}
                    placeholder={t.selectCalendar}
                    size="sm"
                    {...(draft.seriesCalendar ? { value: draft.seriesCalendar } : {})}
                  />
                  <Button
                    disabled={busy || seriesPage?.state === "loading"}
                    hierarchy="secondary-gray"
                    onPress={() => loadSeries(null)}
                    size="medium"
                  >
                    {t.browse}
                  </Button>
                </div>
                {seriesPage?.state === "error" ? (
                  <p className="bft-dialog-error" role="alert">
                    {String(seriesPage.error ?? "")}
                  </p>
                ) : null}
                <Dropdown
                  disabled={busy}
                  items={seriesOptions.map((item) => ({
                    id: seriesKey(item),
                    label: item.title ?? item.event_id,
                  }))}
                  label={t.seriesLabel}
                  onChange={(series) => set({ series })}
                  placeholder={t.selectSeries}
                  size="sm"
                  {...(draft.series ? { value: draft.series } : {})}
                />
                {seriesPage?.state === "ready" && seriesPage.data.next_cursor ? (
                  <button
                    className="bft-btn bft-btn-sm"
                    onClick={() => loadSeries(seriesPage.data.next_cursor)}
                    type="button"
                  >
                    {t.moreSeries}
                  </button>
                ) : null}
                <p className="bft-form-section-note">
                  {larkCalendars ? t.larkSeriesHint : t.seriesHint}
                </p>
              </>
            ) : null}
          </FormSection>
        )}
      </div>
      <div>
        {members && !draft.personal ? null : (
          <FormSection description={t.contentHint} title={t.contentTitle}>
            <Checkbox
              checked={draft.research}
              disabled={busy}
              label={t.research}
              onChange={(event) => set({ research: event.target.checked })}
              size="sm"
            />
          </FormSection>
        )}
        <FormSection
          description={lark ? t.larkDeliveryHint : t.deliveryHint}
          title={t.deliveryTitle}
        >
          {members && !draft.personal ? null : (
            <Dropdown
              className="bft-form-field"
              disabled={busy}
              items={[10, 15, 30, 60].map((minutes) => ({
                id: String(minutes),
                label: t.minutesBefore(minutes),
              }))}
              label={t.leadLabel}
              onChange={(lead) => set({ lead })}
              size="sm"
              value={draft.lead}
            />
          )}
          <Dropdown
            className="bft-form-field"
            disabled={busy}
            items={[
              // A chosen channel can be cleared again: a preparation without
              // the channel notice may have none.
              ...(draft.channel
                ? [{ id: noChannel, label: lark ? t.noChat : t.noChannel }]
                : []),
              ...channels.map((channel) => ({
                id: channel.id,
                label: lark ? channel.name : `#${channel.name.replace(/^#/, "")}`,
              })),
            ]}
            label={lark ? t.chatLabel : t.channelLabel}
            onChange={(channel) =>
              set({ channel: channel === noChannel ? "" : channel })
            }
            placeholder={lark ? t.selectChat : t.selectChannel}
            size="sm"
            {...(draft.channel ? { value: draft.channel } : {})}
          />
          {nextChannels ? (
            <button
              className="bft-btn bft-btn-sm"
              disabled={channelsLoading}
              onClick={loadChannels}
              type="button"
            >
              {lark ? t.moreChats : t.moreChannels}
            </button>
          ) : null}
          <Checkbox
            checked={draft.organizer}
            disabled={busy || (!scopesReady && !draft.organizer)}
            hint={
              lark
                ? t.larkDeliveryOrganizerHint
                : scopesReady
                  ? t.deliveryOrganizerHint
                  : bot?.missing_scopes
                    ? t.scopesMissing(bot.missing_scopes.join(", "))
                    : t.scopesUnknown
            }
            label={t.deliveryOrganizer}
            onChange={(event) => set({ organizer: event.target.checked })}
            size="sm"
          />
          {members ? (
            <Checkbox
              checked={draft.personal}
              disabled={busy || (!scopesReady && !draft.personal)}
              hint={
                lark
                  ? t.larkMembersPreparationHint
                  : scopesReady
                    ? t.membersPreparationHint
                    : bot?.missing_scopes
                      ? t.scopesMissing(bot.missing_scopes.join(", "))
                      : t.scopesUnknown
              }
              label={t.membersPreparation}
              onChange={(event) => set({ personal: event.target.checked })}
              size="sm"
            />
          ) : (
            <>
              <Checkbox
                checked={draft.channelNotice}
                disabled={busy}
                hint={lark ? t.larkChannelNoticeHint : t.channelNoticeHint}
                label={lark ? t.larkChannelNotice : t.channelNotice}
                onChange={(event) => set({ channelNotice: event.target.checked })}
                size="sm"
              />
              <Checkbox
                checked={draft.personal}
                disabled={busy || (!scopesReady && !draft.personal)}
                hint={
                  lark
                    ? larkCalendars
                      ? t.larkAttendeeDmsHint
                      : t.larkGoogleAttendeeDmsHint
                    : scopesReady
                      ? t.scopesReady
                      : bot?.missing_scopes
                        ? t.scopesMissing(bot.missing_scopes.join(", "))
                        : t.scopesUnknown
                }
                label={lark ? t.larkAttendeeDms : t.attendeeDms}
                onChange={(event) => set({ personal: event.target.checked })}
                size="sm"
              />
            </>
          )}
          {scopesReady ? null : (
            <a
              className="bft-link bft-setting-row-link"
              href={connections}
              rel="noopener noreferrer"
              target="_blank"
            >
              {t.manageSlack}
            </a>
          )}
        </FormSection>
        <FormSection title={t.moreTitle}>
          {members || lark ? null : (
            <Checkbox
              checked={draft.writeback && draft.channelNotice}
              disabled={busy || !draft.channelNotice}
              {...(draft.channelNotice ? {} : { hint: t.writebackNeedsNotice })}
              label={t.writeback}
              onChange={(event) => set({ writeback: event.target.checked })}
              size="sm"
            />
          )}
          <Checkbox
            checked={draft.autojoin}
            disabled={busy}
            hint={t.autojoinHint}
            label={t.autojoin}
            onChange={(event) => set({ autojoin: event.target.checked })}
            size="sm"
          />
        </FormSection>
        <FormActions write={invalid ? { ...write, error: invalid } : write}>
          {saved.enabled ? (
            <Button
              disabled={busy}
              hierarchy="secondary-gray"
              onPress={() =>
                write.run(
                  () => api.saveMeetings(org, project, { enabled: false }),
                  done
                )
              }
              size="medium"
            >
              {t.pause}
            </Button>
          ) : null}
          <SaveButton busy={busy} disabled={!ready} label={t.save} onPress={submit} />
        </FormActions>
        <p className="bft-form-section-note">{t.footnote}</p>
      </div>
    </div>
  );
}
