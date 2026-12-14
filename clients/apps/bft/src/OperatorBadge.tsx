import { Dropdown } from "@comma/ui/components/dropdown";
import { useContext, useState, type ReactNode } from "react";
import { formatRelative, humanize } from "./format";
import { messages } from "./messages";
import { MentorSelect } from "./MentorSelect";
import { orgHref, projectHref, triagePaths } from "./navSpec";
import {
  docSummary,
  latestReport,
  operatorState,
  operatorTemplates,
  personLabel,
  type OperatorBadgeData,
  type OperatorChange,
  type OperatorDoc,
  type OperatorDocName,
  type OperatorMentor,
  type OperatorSkills,
  type OperatorTemplate,
  skillBody,
} from "./operatorModel";
import { ResourceCacheContext, useApi, useResource } from "./resource";
import { spaLinkClick } from "./router";
import {
  FieldError,
  FormDialog,
  TextAreaField,
  TextField,
  useConfirm,
  useWrite,
} from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.operators;

const triageProviders = new Set(["feishu", "lark", "telegram", "slack"]);

const providerLabel = (value: string) =>
  messages.project.providers[value.toLowerCase()] ?? humanize(value);

type Editing =
  | "charter"
  | "mentor"
  | { doc: OperatorDocName }
  | { playbook: Playbook | null }
  | null;

type Playbook = OperatorSkills["items"][number];

/**
 * An AI colleague's badge on its Swarm's Overview: the head (state, the
 * lead's actions, who looks after it: its lead, its mentor and its technical
 * mentor, and where it works: its chat apps, the group chats it listens in
 * and how to ask it directly) and quiet panels: role and red lines, the
 * first-month plan, what it remembers (for its admins), company tools with
 * where its role's data lives, and the work rhythm.
 */
export function OperatorBadge({
  org,
  project,
  admin,
  canTriage = false,
}: {
  org: string;
  project: string;
  /** A Swarm admin sees the actions. */
  admin: boolean;
  /** The viewer may open group triage (the org's `triage` capability). */
  canTriage?: boolean;
}) {
  const api = useApi();
  const [badge, retry, , reload] = useResource(`operator:${org}:${project}`, (signal) =>
    api.operator(org, project, signal)
  );
  if (badge.state === "error") {
    return (
      <section className="bft-panel">
        <ErrorState onRetry={retry} />
      </section>
    );
  }
  if (badge.state === "loading") {
    return (
      <section className="bft-panel">
        <div className="bft-rows-skeleton">
          <Skeleton height={14} />
          <Skeleton height={14} width="60%" />
        </div>
      </section>
    );
  }
  return (
    <OperatorBadgeView
      admin={admin}
      canTriage={canTriage}
      data={badge.data}
      onChanged={reload}
      org={org}
      project={project}
    />
  );
}

export function OperatorBadgeView({
  org,
  project,
  admin,
  canTriage = false,
  data,
  onChanged,
}: {
  org: string;
  project: string;
  admin: boolean;
  canTriage?: boolean;
  data: OperatorBadgeData;
  onChanged: () => unknown;
}) {
  const api = useApi();
  const pauseWrite = useWrite();
  const [editing, setEditing] = useState<Editing>(null);
  const href = (path = "") => projectHref(org, project, path);
  const { operator } = data;
  const paused = operator.status === "paused";
  // A colleague who left: nothing to change, its handover to read.
  const left = data.handover !== undefined;
  const state = operatorState(operator, left);
  const channels = data.channels;
  // The chat block, unless it could not be read now: then no hint or link.
  const chats = !left && channels.status === "ok" ? channels : null;
  const chatProviders = chats?.chat_providers ?? [];
  // Before Day 1, with no connect that can start it (a Telegram one cannot).
  const needsChat = chats !== null && !chats.day1_started && !chats.day1_ready;
  // After Day 1, with every chat connect gone or disabled.
  const chatsLost = chats !== null && chats.day1_started && chatProviders.length === 0;
  const triageChat = chatProviders.some((provider) =>
    triageProviders.has(provider.toLowerCase())
  );
  // Group triage, with this Swarm picked: for a viewer who may open it, once
  // any Slack, Feishu, Lark or Telegram chat is connected.
  const pickChatsHref =
    canTriage && data.router_agent_id && triageChat
      ? `${orgHref(org, triagePaths.overview)}?agent=${encodeURIComponent(data.router_agent_id)}`
      : null;
  // The one step that gets it working, shown as the page's primary action:
  // connect a chat app, then choose the group chats it listens in.
  const nextStep: "connect" | "listen" | null =
    chats === null
      ? null
      : (needsChat && chatProviders.length === 0) || chatsLost
        ? admin
          ? "connect"
          : null
        : pickChatsHref &&
            data.listening.status === "ok" &&
            data.listening.listening_count === 0
          ? "listen"
          : null;

  return (
    <div className="bft-operator">
      <section aria-label={t.badgeLabel} className="bft-panel bft-operator-head">
        <div className="bft-operator-head-row">
          <div className="bft-operator-head-main">
            <span className="bft-tag">{t.badgeLabel}</span>
            <span
              className="bft-status"
              data-tone={state === "working" ? "ok" : "warn"}
            >
              {t.status[state]}
            </span>
          </div>
          {admin && !left ? (
            <div className="bft-page-actions">
              <button
                className="bft-btn"
                disabled={pauseWrite.busy}
                title={paused ? undefined : t.pauseHint}
                onClick={() =>
                  pauseWrite.run(
                    () => api.pauseOperator(org, project, !paused),
                    onChanged
                  )
                }
                type="button"
              >
                {paused ? t.resume : t.pause}
              </button>
            </div>
          ) : null}
          {pauseWrite.error ? (
            <p className="bft-dialog-error" role="alert">
              {pauseWrite.error}
            </p>
          ) : null}
        </div>
        <OperatorPeople
          canEdit={admin && !left}
          lead={data.lead}
          mentor={data.mentor}
          onEditMentor={() => setEditing("mentor")}
          stillfailHref={href("/stillfail")}
        />
        {left ? null : (
          <OperatorWork
            admin={admin}
            channels={channels}
            connectionsHref={href("/connections")}
            listening={data.listening}
            nextStep={nextStep}
            paused={paused}
            pickChatsHref={pickChatsHref}
            triageChat={triageChat}
          />
        )}
      </section>
      {chats?.missing_group_messages ? (
        <output className="bft-notice">
          <span>
            {t.groupMessagesNotice}{" "}
            <a className="bft-link" href={href("/connections")} onClick={spaLinkClick}>
              {t.imNoticeLink}
            </a>
          </span>
        </output>
      ) : null}
      <div className="bft-operator-grid">
        <section aria-labelledby="bft-operator-profile" className="bft-panel">
          <div className="bft-panel-header">
            <h2 id="bft-operator-profile">{t.profileTitle}</h2>
            {admin && !left ? (
              <button
                className="bft-link bft-panel-link"
                onClick={() => setEditing("charter")}
                type="button"
              >
                {t.editCharter}
              </button>
            ) : null}
          </div>
          <div className="bft-panel-body">
            <p className="bft-muted">{t.templates[operator.role_template].title}</p>
            <p className="bft-operator-text">{operator.charter}</p>
          </div>
        </section>
        <section aria-labelledby="bft-operator-plan" className="bft-panel">
          <div className="bft-panel-header">
            <h2 id="bft-operator-plan">{t.planTitle}</h2>
            <span className="bft-panel-links">
              {admin && !left && editable(data.plan) ? (
                <button
                  className="bft-link bft-panel-link"
                  onClick={() => setEditing({ doc: "plan" })}
                  type="button"
                >
                  {t.planEdit}
                </button>
              ) : null}
              {data.router_agent_id ? (
                <a
                  className="bft-link bft-panel-link"
                  href={href(`/agents/${encodeURIComponent(data.router_agent_id)}`)}
                  onClick={spaLinkClick}
                >
                  {t.planOpen}
                </a>
              ) : null}
            </span>
          </div>
          <div className="bft-panel-body">
            {data.plan.status === "ready" ? (
              <>
                <p className="bft-operator-text">{data.plan.content}</p>
                {data.plan.truncated ? (
                  <p className="bft-quiet">{t.planTruncated}</p>
                ) : null}
              </>
            ) : (
              <p className="bft-quiet bft-quiet-inline">
                {data.plan.status === "pending" ? t.planPending : t.planUnavailable}
              </p>
            )}
          </div>
        </section>
        {!left && data.brain ? (
          <BrainPanel
            brain={data.brain}
            canEdit={admin}
            onEditDoc={(doc) => setEditing({ doc })}
            onPlaybook={(playbook) => setEditing({ playbook })}
          />
        ) : null}
        <OperatorTools admin={admin && !left} href={href} plugins={data.plugins} />
        <section aria-labelledby="bft-operator-rhythm" className="bft-panel">
          <div className="bft-panel-header">
            <h2 id="bft-operator-rhythm">{t.rhythmTitle}</h2>
          </div>
          <div className="bft-panel-body">
            <h3 className="bft-field-label">{t.reportTitle}</h3>
            {data.report.status === "ready" ? (
              <ReportText
                content={data.report.content ?? ""}
                truncated={data.report.truncated ?? false}
              />
            ) : (
              <p className="bft-quiet bft-quiet-inline">
                {data.report.status === "pending"
                  ? t.reportPending
                  : t.reportUnavailable}
              </p>
            )}
          </div>
          <RecentTasks org={org} project={project} />
          <div className="bft-panel-body bft-operator-schedules">
            <h3 className="bft-field-label">{t.scheduleTitle}</h3>
            {data.schedules.status === "unavailable" ? (
              <p className="bft-quiet bft-quiet-inline">{t.rhythmUnavailable}</p>
            ) : data.schedules.items.length === 0 ? (
              <p className="bft-quiet bft-quiet-inline">
                {left ? t.rhythmLeft : t.rhythmEmpty}
              </p>
            ) : (
              <ul className="bft-list">
                {data.schedules.items.map((item) => (
                  <li className="bft-setting-row" key={item.id}>
                    <span className="bft-setting-row-main">
                      <span className="bft-truncate">{t.scheduleKinds[item.kind]}</span>
                      <span className="bft-setting-row-sub">
                        {item.paused
                          ? t.pausedSchedule
                          : nextRun(item.next_fire_at ?? item.run_at ?? null)}
                      </span>
                    </span>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </section>
        {data.handover ? <HandoverPanel handover={data.handover} /> : null}
      </div>
      {editing === "charter" ? (
        <CharterDialog
          charter={operator.charter}
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          project={project}
        />
      ) : editing === "mentor" ? (
        <MentorDialog
          current={data.mentor?.person ?? null}
          leadId={data.lead?.id ?? null}
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          project={project}
        />
      ) : editing !== null && "doc" in editing ? (
        <DocDialog
          doc={editing.doc}
          initial={
            editing.doc === "plan"
              ? data.plan
              : (data.brain?.[editing.doc] ?? { status: "unavailable" })
          }
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          project={project}
        />
      ) : editing !== null && "playbook" in editing ? (
        <PlaybookDialog
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          playbook={editing.playbook}
          project={project}
        />
      ) : null}
    </div>
  );
}

/**
 * A document an admin may correct: read whole and naming the version it is
 * (a revision; for one not written yet, none or its starting text's).
 */
const editable = (doc: OperatorDoc | undefined): boolean =>
  doc !== undefined &&
  !doc.truncated &&
  ((doc.status === "ready" &&
    typeof doc.revision === "string" &&
    doc.revision !== "") ||
    (doc.status === "pending" && doc.revision !== undefined));

const docTitle = (doc: OperatorDocName) =>
  doc === "plan"
    ? t.planEditTitle
    : doc === "memory"
      ? t.handoverMemory
      : t.handoverPeople;

const docBody = (doc: OperatorDocName) =>
  doc === "plan"
    ? t.planEditBody
    : doc === "memory"
      ? t.memoryEditBody
      : t.peopleEditBody;

/**
 * The company tools: where its role's real data lives, each connected or
 * not (an admin goes to that plugin's page to connect it), then the other
 * tools it has on. A read that failed says so, never "none".
 */
function OperatorTools({
  plugins,
  admin,
  href,
}: {
  plugins: OperatorBadgeData["plugins"];
  admin: boolean;
  href: (path?: string) => string;
}) {
  const recommended = plugins.status === "ok" ? plugins.recommended : [];
  const ids = new Set(recommended.map((plugin) => plugin.plugin_id));
  const others = plugins.enabled.filter((plugin) => !ids.has(plugin.plugin_id));
  const missing = recommended.filter(
    (plugin) => sourceState(plugin) === "needs_setup"
  ).length;
  return (
    <section aria-labelledby="bft-operator-tools" className="bft-panel">
      <div className="bft-panel-header">
        <h2 id="bft-operator-tools">{t.toolsTitle}</h2>
        <a
          className="bft-link bft-panel-link"
          href={href("/plugins")}
          onClick={spaLinkClick}
        >
          {t.managePlugins}
        </a>
      </div>
      <div className="bft-panel-body bft-operator-tools-body">
        {plugins.status === "unavailable" ? (
          <p className="bft-quiet bft-quiet-inline">{t.accessUnavailable}</p>
        ) : recommended.length === 0 ? (
          plugins.enabled.length === 0 ? (
            <p className="bft-quiet bft-quiet-inline">{t.accessNoPlugins}</p>
          ) : (
            <p className="bft-operator-text">
              {plugins.enabled
                .map((plugin) => plugin.name ?? plugin.plugin_id)
                .join(", ")}
            </p>
          )
        ) : (
          <>
            <h3 className="bft-field-label">{t.toolsRecommendedTitle}</h3>
            <p className="bft-quiet bft-quiet-inline">
              {missing > 0 ? t.toolsMissing(missing) : t.toolsHint}
            </p>
            <ul className="bft-list bft-operator-tools">
              {recommended.map((plugin) => (
                <SourceRow
                  admin={admin}
                  href={href(`/plugins/${encodeURIComponent(plugin.plugin_id)}`)}
                  key={plugin.plugin_id}
                  plugin={plugin}
                />
              ))}
            </ul>
            {others.length > 0 ? (
              <p className="bft-quiet bft-quiet-inline">
                {t.toolsAlso}
                {t.sentenceGap}
                {others
                  .map((plugin) => plugin.name ?? plugin.plugin_id)
                  .join(t.listSeparator)}
              </p>
            ) : null}
          </>
        )}
      </div>
    </section>
  );
}

type Source = OperatorBadgeData["plugins"]["recommended"][number];

/**
 * An older server says only whether it is enabled: that is no proof of a
 * connected account, so it shows as enabled, never as connected.
 */
const sourceState = (plugin: Source) =>
  plugin.state ?? (plugin.enabled ? "enabled" : "off");

/**
 * One data source: connected (a green dot), enabled but its account still
 * to connect, kept by Composio (enabled, checked on its plugin page), or
 * off. An admin goes to its plugin page for anything but connected.
 */
function SourceRow({
  plugin,
  admin,
  href,
}: {
  plugin: Source;
  admin: boolean;
  href: string;
}) {
  const state = sourceState(plugin);
  const note =
    state === "needs_setup"
      ? t.toolNeedsSetup
      : state === "external"
        ? t.toolExternal
        : state === "enabled"
          ? t.toolEnabled
          : state === "off"
            ? t.toolOff
            : null;
  return (
    <li className="bft-setting-row">
      <span className="bft-setting-row-main">
        <span className="bft-truncate" title={plugin.description ?? undefined}>
          {plugin.name ?? plugin.plugin_id}
        </span>
        {note ? <span className="bft-setting-row-sub">{note}</span> : null}
      </span>
      {state === "connected" ? (
        <span className="bft-status" data-tone="ok">
          {t.toolOn}
        </span>
      ) : admin ? (
        <a className="bft-btn bft-btn-sm" href={href} onClick={spaLinkClick}>
          {state === "needs_setup"
            ? t.toolConnect
            : state === "off"
              ? t.toolEnable
              : t.toolManage}
        </a>
      ) : null}
    </li>
  );
}

/**
 * What a colleague at work remembers, for its admins, in three hairline
 * columns: its corrections and team habits, who owns what, and its
 * playbooks. Each says how much it holds and its newest entry; the text
 * opens in a dialog, never on the page.
 */
function BrainPanel({
  brain,
  canEdit,
  onEditDoc,
  onPlaybook,
}: {
  brain: NonNullable<OperatorBadgeData["brain"]>;
  canEdit: boolean;
  onEditDoc: (doc: "memory" | "people") => void;
  onPlaybook: (playbook: Playbook | null) => void;
}) {
  return (
    <section
      aria-labelledby="bft-operator-brain"
      className="bft-panel bft-operator-brain"
    >
      <div className="bft-panel-header">
        <h2 id="bft-operator-brain">{t.brainTitle}</h2>
      </div>
      {brain.status === "forbidden" ? (
        <p className="bft-quiet bft-panel-body">{t.brainForbidden}</p>
      ) : (
        <>
          <p className="bft-quiet bft-operator-brain-intro">{t.brainBody}</p>
          <dl className="bft-operator-people bft-operator-brain-cols">
            <BrainDoc
              canEdit={canEdit}
              doc={brain.memory}
              emptyNote={t.memoryEmptyNote}
              label={t.handoverMemory}
              onOpen={() => onEditDoc("memory")}
            />
            <BrainDoc
              canEdit={canEdit}
              doc={brain.people}
              emptyNote={t.peopleEmptyNote}
              label={t.handoverPeople}
              onOpen={() => onEditDoc("people")}
            />
            <Playbooks
              canEdit={canEdit}
              onPlaybook={onPlaybook}
              skills={brain.skills}
            />
          </dl>
        </>
      )}
    </section>
  );
}

function BrainDoc({
  label,
  doc,
  emptyNote,
  canEdit,
  onOpen,
}: {
  label: string;
  doc: OperatorDoc | undefined;
  emptyNote: string;
  canEdit: boolean;
  onOpen: () => void;
}) {
  const read = doc !== undefined && doc.status !== "unavailable";
  const summary = docSummary(doc?.status === "ready" ? doc.content : undefined);
  const action =
    canEdit && editable(doc) ? (
      <button
        aria-label={t.docOpenLabel(label)}
        className="bft-link bft-operator-person-action"
        onClick={onOpen}
        type="button"
      >
        {t.docOpen}
      </button>
    ) : null;
  return (
    <HeadColumn
      action={action}
      empty={!read || summary.count === 0}
      label={label}
      note={
        !read ? (
          t.workspaceUnavailableNote
        ) : doc.truncated ? (
          t.docTooLong
        ) : summary.latest ? (
          <span className="bft-operator-brain-latest">
            {t.docLatest(summary.latest)}
          </span>
        ) : (
          emptyNote
        )
      }
      value={
        <span className="bft-truncate">
          {!read
            ? t.readUnavailable
            : summary.count === 0
              ? t.docEmpty
              : t.docCount(summary.count)}
        </span>
      }
    />
  );
}

function Playbooks({
  skills,
  canEdit,
  onPlaybook,
}: {
  skills: OperatorSkills | undefined;
  canEdit: boolean;
  onPlaybook: (playbook: Playbook | null) => void;
}) {
  const [expanded, setExpanded] = useState(false);
  const read = skills?.status === "ok";
  const items = read ? skills.items : [];
  const total = read ? Math.max(skills.total ?? items.length, items.length) : 0;
  const shown = expanded ? items : items.slice(0, playbookLimit);
  return (
    <HeadColumn
      action={
        canEdit && read ? (
          <button
            aria-label={t.playbookAddLabel}
            className="bft-link bft-operator-person-action"
            onClick={() => onPlaybook(null)}
            type="button"
          >
            {t.playbookAdd}
          </button>
        ) : null
      }
      empty={!read || items.length === 0}
      label={t.playbooksLabel}
      note={
        !read ? (
          t.workspaceUnavailableNote
        ) : items.length === 0 ? (
          t.playbooksEmptyNote
        ) : (
          <ul className="bft-operator-playbooks">
            {shown.map((playbook) => (
              <li key={playbook.skill_id}>
                {canEdit ? (
                  <button
                    className="bft-link bft-truncate"
                    onClick={() => onPlaybook(playbook)}
                    title={playbook.description || undefined}
                    type="button"
                  >
                    {playbook.name}
                  </button>
                ) : (
                  <span className="bft-truncate">{playbook.name}</span>
                )}
              </li>
            ))}
            {items.length > playbookLimit ? (
              <li>
                <button
                  aria-expanded={expanded}
                  className="bft-link"
                  onClick={() => setExpanded(!expanded)}
                  type="button"
                >
                  {expanded
                    ? t.playbooksShowLess
                    : total > items.length
                      ? t.playbooksShowLatest(items.length)
                      : t.playbooksShowAll(items.length)}
                </button>
              </li>
            ) : null}
            {expanded && total > items.length ? (
              <li className="bft-quiet">{t.playbooksListed(items.length)}</li>
            ) : null}
          </ul>
        )
      }
      value={
        <span className="bft-truncate">
          {!read
            ? t.readUnavailable
            : total === 0
              ? t.docEmpty
              : t.playbookCount(total)}
        </span>
      }
    />
  );
}

const playbookLimit = 4;

/**
 * Keeps what an editor opened: a newer version of `latest` replaces it only
 * while nothing was typed (`edited` false), so a change is always made from,
 * and names the version of, the text the person saw.
 */
function useOpened<T>(latest: T, edited: boolean): T {
  const [opened, setOpened] = useState(latest);
  if (!edited && latest !== opened) setOpened(latest);
  return edited ? opened : latest;
}

/**
 * Corrects one of its documents: the whole text, saved over the version it
 * opened from. A version that changed meanwhile is refused and says so; the
 * draft stays to copy, and closing reads the badge again.
 */
function DocDialog({
  org,
  project,
  doc,
  initial,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  doc: OperatorDocName;
  initial: OperatorDoc;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const api = useApi();
  const write = useWrite();
  const [draft, setDraft] = useState<string | null>(null);
  const opened = useOpened(initial, draft !== null);
  const start = opened.content ?? "";
  const text = draft ?? start;
  // A version cut short, or one that could not be read, is no base to save
  // from: the rest of the file would be lost.
  const locked = !editable(opened);
  return (
    <FormDialog
      description={docBody(doc)}
      onClose={() => {
        if (write.busy) return;
        onClose();
        // Changed since it opened: the badge reads the newer version, so the
        // next edit starts from it.
        if (write.code === "operator_doc_changed") void onSaved();
      }}
      onSubmit={() =>
        write.run(
          () => api.updateOperatorDoc(org, project, doc, text, opened.revision ?? null),
          () => {
            onClose();
            return onSaved();
          }
        )
      }
      submitDisabled={locked || text === start}
      title={docTitle(doc)}
      wide
      write={write}
    >
      {locked ? (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {opened.truncated ? t.docTooLong : t.readUnavailable}
        </p>
      ) : null}
      <TextAreaField
        disabled={write.busy || locked}
        label={t.docLabel}
        onChange={setDraft}
        rows={14}
        value={text}
      />
    </FormDialog>
  );
}

/** A new playbook, or one to change or delete once its steps are read. */
function PlaybookDialog({
  org,
  project,
  playbook,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  playbook: Playbook | null;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  if (playbook === null) {
    return (
      <PlaybookForm
        latest={newPlaybook}
        onClose={onClose}
        onSaved={onSaved}
        org={org}
        project={project}
      />
    );
  }
  return (
    <ExistingPlaybook
      onClose={onClose}
      onSaved={onSaved}
      org={org}
      playbook={playbook}
      project={project}
    />
  );
}

function ExistingPlaybook({
  org,
  project,
  playbook,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  playbook: Playbook;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const api = useApi();
  const cache = useContext(ResourceCacheContext);
  const key = `operator-playbook:${org}:${project}:${playbook.skill_id}`;
  const [detail, retry] = useResource(key, (signal) =>
    api.swarmSkill(org, project, playbook.skill_id, signal)
  );
  if (detail.state === "ready") {
    // A cached read shows first; the form keeps what it opened once edited
    // (`useOpened`). A write drops the cached read, so the next open reads
    // anew.
    return (
      <PlaybookForm
        id={playbook.skill_id}
        latest={detail.data.skill}
        onClose={onClose}
        onSaved={() => {
          cache?.delete(key);
          return onSaved();
        }}
        org={org}
        project={project}
      />
    );
  }
  return (
    <FormDialog
      description={t.playbookBody}
      onClose={onClose}
      onSubmit={() => undefined}
      submitDisabled
      title={t.playbookEditTitle}
      wide
      write={{
        busy: false,
        error: undefined,
        code: undefined,
        fields: {},
        saved: false,
      }}
    >
      {detail.state === "error" ? (
        <ErrorState onRetry={retry} />
      ) : (
        <Skeleton height={160} />
      )}
    </FormDialog>
  );
}

type PlaybookSource = {
  name: string;
  description: string | null;
  content: string;
  revision?: string | undefined;
};

const newPlaybook: PlaybookSource = { name: "", description: "", content: "" };

type PlaybookFields = { name: string; description: string; steps: string };

const playbookFields = (source: PlaybookSource): PlaybookFields => ({
  name: source.name,
  description: source.description ?? "",
  steps: source.content ? skillBody(source.content) : "",
});

function PlaybookForm({
  org,
  project,
  id,
  latest,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  /** The playbook changed; none for a new one. */
  id?: string;
  /** The playbook as last read; `newPlaybook` for a new one. */
  latest: PlaybookSource;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const api = useApi();
  const write = useWrite();
  const confirm = useConfirm();
  const [draft, setDraft] = useState<PlaybookFields | null>(null);
  const opened = useOpened(latest, draft !== null);
  const initial = playbookFields(opened);
  const form = draft ?? initial;
  const set = (change: Partial<PlaybookFields>) => setDraft({ ...form, ...change });
  const [missing, setMissing] = useState<"name" | "steps" | null>(null);
  const done = () => {
    onClose();
    return onSaved();
  };
  const changed =
    form.name !== initial.name ||
    form.description !== initial.description ||
    form.steps !== initial.steps;
  return (
    <>
      <FormDialog
        description={t.playbookBody}
        onClose={() => {
          if (write.busy) return;
          onClose();
          // Changed since it opened: read it anew for the next edit.
          if (write.code === "skill_changed") void onSaved();
        }}
        onSubmit={() => {
          const blank = !form.name.trim()
            ? "name"
            : !form.steps.trim()
              ? "steps"
              : null;
          setMissing(blank);
          if (blank) return;
          const text = {
            name: form.name.trim(),
            description: form.description.trim(),
            instructions: form.steps.trim(),
          };
          write.run(
            () =>
              id
                ? api.updateSkill(org, project, id, {
                    ...text,
                    base_revision: opened.revision ?? "",
                  })
                : api.createSkill(org, project, { ...text, activation: "regular" }),
            done
          );
        }}
        submitDisabled={!changed}
        title={id ? t.playbookEditTitle : t.playbookNewTitle}
        wide
        write={write}
      >
        <TextField
          disabled={write.busy}
          error={missing === "name" ? t.playbookNameRequired : write.fields.name}
          label={t.playbookName}
          onChange={(name) => set({ name })}
          value={form.name}
        />
        <TextField
          disabled={write.busy}
          hint={t.playbookWhenHint}
          label={t.playbookWhen}
          onChange={(description) => set({ description })}
          value={form.description}
        />
        <TextAreaField
          disabled={write.busy}
          hint={t.playbookStepsHint}
          label={t.playbookSteps}
          onChange={(steps) => set({ steps })}
          rows={10}
          value={form.steps}
        />
        <FieldError
          message={
            missing === "steps" ? t.playbookStepsRequired : write.fields.instructions
          }
        />
        {id ? (
          <button
            className="bft-link bft-link-danger bft-operator-playbook-delete"
            disabled={write.busy}
            onClick={() =>
              confirm.ask({
                title: t.playbookDeleteTitle,
                description: t.playbookDeleteBody,
                confirmLabel: t.playbookDelete,
                action: () => api.deleteSkill(org, project, id).then(done),
              })
            }
            type="button"
          >
            {t.playbookDelete}
          </button>
        ) : null}
      </FormDialog>
      {confirm.dialog}
    </>
  );
}

/**
 * Who looks after the colleague, one column each: the lead (manages), the
 * optional colleague mentor (teaches, no approvals) and the Swarm's Monoid
 * workspace (answers technical questions). No workspace is the usual case
 * and reads as a quiet option, never as a problem.
 */
function OperatorPeople({
  lead,
  mentor,
  canEdit,
  stillfailHref,
  onEditMentor,
}: {
  lead: OperatorBadgeData["lead"];
  mentor: OperatorMentor | undefined;
  canEdit: boolean;
  stillfailHref: string;
  onEditMentor: () => void;
}) {
  return (
    <dl aria-label={t.peopleLabel} className="bft-operator-people">
      <div className="bft-operator-person">
        <dt>{t.leadLabel}</dt>
        <dd
          className="bft-operator-person-value"
          {...(lead ? { title: personLabel(lead) } : { "data-empty": "" })}
        >
          <span className="bft-truncate">
            {lead ? personLabel(lead) : t.leadMissing}
          </span>
        </dd>
        <dd className="bft-operator-person-note">{t.leadRole}</dd>
      </div>
      {mentor ? (
        <>
          <div className="bft-operator-person">
            <dt>
              {t.mentorLabel}
              {canEdit ? (
                <button
                  aria-label={mentor.person ? t.mentorChangeLabel : t.mentorSetLabel}
                  className="bft-link bft-operator-person-action"
                  onClick={onEditMentor}
                  type="button"
                >
                  {mentor.person ? t.mentorChange : t.mentorSet}
                </button>
              ) : null}
            </dt>
            <dd
              className="bft-operator-person-value"
              {...(mentor.person
                ? { title: personLabel(mentor.person) }
                : { "data-empty": "" })}
            >
              <span className="bft-truncate">
                {mentor.person ? personLabel(mentor.person) : t.mentorNone}
              </span>
            </dd>
            <dd className="bft-operator-person-note">{t.mentorRole}</dd>
          </div>
          <WorkspaceMentor
            canEdit={canEdit}
            href={stillfailHref}
            workspace={mentor.workspace}
          />
        </>
      ) : null}
    </dl>
  );
}

function WorkspaceMentor({
  workspace,
  canEdit,
  href,
}: {
  workspace: OperatorMentor["workspace"];
  canEdit: boolean;
  href: string;
}) {
  const { status } = workspace;
  const paired = status === "ready" || status === "offline";
  const name = paired
    ? [workspace.name, workspace.station_name].filter(Boolean).join(" · ") ||
      t.workspaceUnnamed
    : status === "none"
      ? t.workspaceNone
      : t.workspaceUnavailable;
  const note =
    status === "ready"
      ? t.workspaceReadyNote
      : status === "offline"
        ? t.workspaceOfflineNote
        : status === "none"
          ? t.workspaceNoneNote
          : t.workspaceUnavailableNote;
  return (
    <div className="bft-operator-person">
      <dt>
        {t.workspaceLabel}
        {canEdit && status !== "unavailable" ? (
          <a
            className="bft-link bft-operator-person-action"
            href={href}
            onClick={spaLinkClick}
          >
            {status === "none" ? t.workspaceSetUp : t.workspaceManage}
          </a>
        ) : null}
      </dt>
      <dd
        className="bft-operator-person-value"
        {...(paired ? { title: name } : { "data-empty": "" })}
      >
        <span className="bft-truncate">{name}</span>
        {paired ? (
          <span className="bft-status" data-tone={status === "ready" ? "ok" : "warn"}>
            {status === "ready" ? t.workspaceOnline : t.workspaceOffline}
          </span>
        ) : null}
      </dd>
      <dd className="bft-operator-person-note">{note}</dd>
    </div>
  );
}

/** One column of the head's hairline rows: a label, a value and a note. */
function HeadColumn({
  label,
  action,
  value,
  title,
  empty = false,
  note,
}: {
  label: string;
  action?: ReactNode;
  value: ReactNode;
  title?: string | undefined;
  empty?: boolean;
  note: ReactNode;
}) {
  return (
    <div className="bft-operator-person">
      <dt>
        {label}
        {action}
      </dt>
      <dd
        className="bft-operator-person-value"
        {...(empty ? { "data-empty": "" } : title ? { title } : {})}
      >
        {value}
      </dd>
      <dd className="bft-operator-person-note">{note}</dd>
    </div>
  );
}

const chatName = (chat: OperatorBadgeData["listening"]["chats"][number]) => {
  if (!chat.name) return t.unnamedChat;
  return chat.provider === "slack" && !chat.name.startsWith("#")
    ? `#${chat.name}`
    : chat.name;
};

/**
 * Where it works, under who looks after it, one column each: its chat apps
 * (and Day 1, which the first one starts), the group chats it listens in, and
 * how to ask it directly. The step still missing carries the page's primary
 * action. A part that could not be read says so, never "none".
 */
function OperatorWork({
  admin,
  channels,
  listening,
  triageChat,
  paused,
  nextStep,
  connectionsHref,
  pickChatsHref,
}: {
  admin: boolean;
  channels: OperatorBadgeData["channels"];
  listening: OperatorBadgeData["listening"];
  triageChat: boolean;
  paused: boolean;
  nextStep: "connect" | "listen" | null;
  connectionsHref: string;
  pickChatsHref: string | null;
}) {
  const read = channels.status === "ok";
  const providers = read ? channels.chat_providers : [];
  const lost = read && channels.day1_started && providers.length === 0;
  const chatsNote = !read
    ? t.workspaceUnavailableNote
    : lost
      ? t.chatsLostNote
      : channels.day1_started
        ? t.chatsDay1Started
        : channels.day1_ready
          ? t.chatsDay1Starting
          : t.chatsDay1Waiting;
  const primary = (step: "connect" | "listen") =>
    nextStep === step ? "bft-btn bft-btn-sm bft-btn-primary" : "bft-btn bft-btn-sm";

  const listened = listening.chats.filter((chat) => chat.listening);
  const names = listened.map(chatName).join(t.listSeparator);
  const providerNames = providers.map(providerLabel).join(t.listSeparator);
  const more = listening.listening_count - listened.length;
  const off = listening.total - listening.listening_count;

  return (
    <dl aria-label={t.workLabel} className="bft-operator-people bft-operator-work">
      <HeadColumn
        action={
          admin && read && providers.length > 0 ? (
            <a
              className="bft-link bft-operator-person-action"
              href={connectionsHref}
              onClick={spaLinkClick}
            >
              {channels.day1_started || channels.day1_ready
                ? t.chatsManage
                : t.imNoticeLink}
            </a>
          ) : null
        }
        empty={providers.length === 0}
        label={t.chatsLabel}
        note={chatsNote}
        title={providerNames}
        value={
          !read ? (
            <span className="bft-truncate">{t.readUnavailable}</span>
          ) : providers.length > 0 ? (
            <span className="bft-truncate">{providerNames}</span>
          ) : admin ? (
            <a
              className={primary("connect")}
              href={connectionsHref}
              onClick={spaLinkClick}
            >
              {t.chatsConnect}
            </a>
          ) : (
            <span className="bft-truncate">{lost ? t.chatsLost : t.chatsNone}</span>
          )
        }
      />
      <HeadColumn
        action={
          pickChatsHref &&
          listening.status === "ok" &&
          listening.listening_count > 0 ? (
            <a
              className="bft-link bft-operator-person-action"
              href={pickChatsHref}
              onClick={spaLinkClick}
            >
              {t.listeningChange}
            </a>
          ) : null
        }
        empty={
          !read || !triageChat || listening.status !== "ok" || listened.length === 0
        }
        label={t.listeningLabel}
        note={
          !read ? (
            t.workspaceUnavailableNote
          ) : !triageChat ? (
            t.listeningNeedsChatNote
          ) : listening.status !== "ok" ? (
            t.workspaceUnavailableNote
          ) : listening.listening_count === 0 ? (
            <>
              {pickChatsHref ? t.listeningNoneNote : t.listeningNoneMember}
              {off > 0 ? `${t.sentenceGap}${t.listeningOff(off)}` : null}
            </>
          ) : (
            <>
              {paused ? t.listeningPaused : t.listeningNote}
              {off > 0 ? `${t.sentenceGap}${t.listeningOff(off)}` : null}
            </>
          )
        }
        title={names}
        value={
          !read ? (
            <span className="bft-truncate">{t.readUnavailable}</span>
          ) : !triageChat ? (
            <span className="bft-truncate">{t.listeningNeedsChat}</span>
          ) : listening.status !== "ok" ? (
            <span className="bft-truncate">{t.readUnavailable}</span>
          ) : listening.listening_count === 0 ? (
            pickChatsHref ? (
              <a
                className={primary("listen")}
                href={pickChatsHref}
                onClick={spaLinkClick}
              >
                {t.listeningChoose}
              </a>
            ) : (
              <span className="bft-truncate">{t.listeningNone}</span>
            )
          ) : (
            <>
              <span className="bft-truncate">{names}</span>
              {more > 0 ? (
                <span className="bft-operator-person-count">
                  {t.listeningMore(more)}
                </span>
              ) : null}
              {paused ? (
                <span className="bft-status" data-tone="warn">
                  {t.pausedSchedule}
                </span>
              ) : null}
            </>
          )
        }
      />
      <HeadColumn
        empty={providers.length === 0}
        label={t.askLabel}
        note={
          !read
            ? t.workspaceUnavailableNote
            : providers.length === 0
              ? t.askNeedsChatNote
              : providers.some((provider) => provider.toLowerCase() === "slack")
                ? t.askSlack
                : t.askOther
        }
        value={
          <span className="bft-truncate">
            {!read
              ? t.readUnavailable
              : providers.length === 0
                ? t.listeningNeedsChat
                : t.askValue}
          </span>
        }
      />
    </dl>
  );
}

/** Sets, changes or clears the colleague mentor; the members load on open. */
function MentorDialog({
  org,
  project,
  current,
  leadId,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  current: OperatorMentor["person"];
  leadId: string | null;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const api = useApi();
  const write = useWrite();
  const [options, retry] = useResource(`operator-hire-options:${org}`, (signal) =>
    api.operatorHireOptions(org, signal)
  );
  const [picked, setPicked] = useState(current?.id ?? "");
  return (
    <FormDialog
      description={t.mentorDialogBody}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() =>
        write.run(
          () => api.updateOperator(org, project, { mentor_user_id: picked || null }),
          () => {
            onClose();
            return onSaved();
          }
        )
      }
      submitDisabled={options.state !== "ready" || picked === (current?.id ?? "")}
      title={t.mentorDialogTitle}
      write={write}
    >
      {options.state === "ready" ? (
        <>
          <MentorSelect
            current={current}
            disabled={write.busy}
            error={write.fields.mentor_user_id ? t.errors.mentor : undefined}
            label={t.mentorLabel}
            leadId={leadId}
            members={options.data.members}
            onChange={setPicked}
            value={picked}
          />
          {options.data.members_complete ? null : (
            <p className="bft-quiet bft-quiet-inline">{t.leadListPartial}</p>
          )}
        </>
      ) : options.state === "error" ? (
        <ErrorState onRetry={retry} />
      ) : (
        <Skeleton height={36} />
      )}
    </FormDialog>
  );
}

/** What a colleague who left learned: its memory and its skills. */
function HandoverPanel({
  handover,
}: {
  handover: NonNullable<OperatorBadgeData["handover"]>;
}) {
  return (
    <section aria-labelledby="bft-operator-handover" className="bft-panel">
      <div className="bft-panel-header">
        <h2 id="bft-operator-handover">{t.handoverTitle}</h2>
      </div>
      {handover.status === "forbidden" ? (
        <p className="bft-quiet bft-panel-body">{t.handoverForbidden}</p>
      ) : (
        <div className="bft-panel-body">
          <p className="bft-muted">{t.handoverBody}</p>
          <h3 className="bft-field-label">{t.handoverMemory}</h3>
          <HandoverDoc doc={handover.memory} />
          <h3 className="bft-field-label">{t.handoverPeople}</h3>
          <HandoverDoc doc={handover.people} />
          <h3 className="bft-field-label">{t.handoverSkills}</h3>
          {!handover.skills || handover.skills.status === "unavailable" ? (
            <p className="bft-quiet bft-quiet-inline">{t.handoverUnavailable}</p>
          ) : handover.skills.items.length === 0 ? (
            <p className="bft-quiet bft-quiet-inline">{t.handoverNoSkills}</p>
          ) : (
            <ul className="bft-list">
              {handover.skills.items.map((skill) => (
                <li className="bft-setting-row" key={skill.skill_id}>
                  <span className="bft-setting-row-main">
                    <span className="bft-truncate">{skill.name}</span>
                    {skill.description ? (
                      <span className="bft-setting-row-sub">{skill.description}</span>
                    ) : null}
                  </span>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}
    </section>
  );
}

function HandoverDoc({ doc }: { doc: OperatorDoc | undefined }) {
  if (doc?.status === "ready") {
    return (
      <>
        <p className="bft-operator-text">{doc.content}</p>
        {doc.truncated ? <p className="bft-quiet">{t.planTruncated}</p> : null}
      </>
    );
  }
  return (
    <p className="bft-quiet bft-quiet-inline">
      {doc?.status === "pending" ? t.handoverEmpty : t.handoverUnavailable}
    </p>
  );
}

/** The newest weekly report only: older ones follow it in the file. */
function ReportText({ content, truncated }: { content: string; truncated: boolean }) {
  const report = latestReport(content);
  return (
    <>
      <p className="bft-operator-text">{report.text}</p>
      {report.whole && truncated ? (
        <p className="bft-quiet">{t.planTruncated}</p>
      ) : null}
    </>
  );
}

const recentLimit = 5;

/** The newest tasks of the Swarm, from the Tasks list (its rules and links). */
function RecentTasks({ org, project }: { org: string; project: string }) {
  const api = useApi();
  const [tasks, retry] = useResource(`operator-tasks:${org}:${project}`, (signal) =>
    api.swarmTasks(org, project, null, signal)
  );
  return (
    <div className="bft-panel-body">
      <h3 className="bft-field-label">{t.recentTitle}</h3>
      {tasks.state === "loading" ? (
        <Skeleton height={14} width="60%" />
      ) : tasks.state === "error" || tasks.data.status === "unavailable" ? (
        <p className="bft-quiet bft-quiet-inline">
          {t.recentUnavailable}{" "}
          {tasks.state === "error" ? (
            <button className="bft-link" onClick={retry} type="button">
              {messages.states.retry}
            </button>
          ) : null}
        </p>
      ) : tasks.data.tasks.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.recentEmpty}</p>
      ) : (
        <ul className="bft-list">
          {tasks.data.tasks.slice(0, recentLimit).map((task) => (
            <li className="bft-setting-row" key={task.id}>
              <span className="bft-setting-row-main">
                <a
                  className="bft-link bft-truncate"
                  href={task.href}
                  onClick={spaLinkClick}
                >
                  {task.title ?? t.untitledTask}
                </a>
                <span className="bft-setting-row-sub">
                  {task.updated_at ? (formatRelative(task.updated_at) ?? "") : ""}
                </span>
              </span>
            </li>
          ))}
        </ul>
      )}
      <a
        className="bft-link"
        href={projectHref(org, project, "/tasks")}
        onClick={spaLinkClick}
      >
        {t.recentAll}
      </a>
    </div>
  );
}

function nextRun(ms: number | null): string {
  if (ms === null) return "—";
  return t.nextRun(formatRelative(new Date(ms).toISOString()) ?? "—");
}

/** A dialog that saves one change to the colleague's profile. */
function ChangeDialog({
  org,
  project,
  change,
  title,
  description,
  submitLabel,
  onClose,
  onSaved,
  children,
  invalid = false,
}: {
  org: string;
  project: string;
  change: OperatorChange;
  title: string;
  description: string;
  submitLabel?: string;
  onClose: () => void;
  onSaved: () => unknown;
  children?: ReactNode;
  invalid?: boolean;
}) {
  const api = useApi();
  const write = useWrite();
  return (
    <FormDialog
      description={description}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() =>
        write.run(
          () => api.updateOperator(org, project, change),
          () => {
            onClose();
            return onSaved();
          }
        )
      }
      submitDisabled={invalid}
      title={title}
      write={write}
      {...(submitLabel ? { submitLabel } : {})}
    >
      {children}
    </FormDialog>
  );
}

function CharterDialog({
  org,
  project,
  charter,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  charter: string;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const [text, setText] = useState(charter);
  return (
    <ChangeDialog
      change={{ charter: text }}
      description={t.editCharterBody}
      invalid={!text.trim()}
      onClose={onClose}
      onSaved={onSaved}
      org={org}
      project={project}
      title={t.editCharterTitle}
    >
      <TextAreaField label={t.charterLabel} onChange={setText} rows={8} value={text} />
    </ChangeDialog>
  );
}

/**
 * Makes an existing Swarm an AI colleague: a role and its charter. Its
 * current lead stays its lead.
 */
export function EnableOperatorDialog({
  org,
  project,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const [template, setTemplate] = useState<OperatorTemplate>("customer_support");
  const [charter, setCharter] = useState(t.templates.customer_support.charter);
  return (
    <ChangeDialog
      change={{ role_template: template, charter }}
      description={t.enableBody}
      invalid={!charter.trim()}
      onClose={onClose}
      onSaved={onSaved}
      org={org}
      project={project}
      submitLabel={t.enableConfirm}
      title={t.enableTitle}
    >
      <Dropdown
        className="bft-form-field"
        items={operatorTemplates.map((id) => ({ id, label: t.templates[id].title }))}
        label={t.templateLabel}
        onChange={(next) => {
          const picked = operatorTemplates.find((id) => id === next);
          if (!picked) return;
          setTemplate(picked);
          setCharter(t.templates[picked].charter);
        }}
        size="sm"
        value={template}
      />
      <TextAreaField
        label={t.charterLabel}
        onChange={setCharter}
        rows={6}
        value={charter}
      />
    </ChangeDialog>
  );
}
