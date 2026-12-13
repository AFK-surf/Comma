import { Dropdown } from "@comma/ui/components/dropdown";
import { useState, type ReactNode } from "react";
import { formatRelative, humanize } from "./format";
import { messages } from "./messages";
import { MentorSelect } from "./MentorSelect";
import { larkTriagePaths, orgHref, projectHref } from "./navSpec";
import {
  defaultProbationDays,
  latestReport,
  operatorTemplates,
  parseProbationDays,
  personLabel,
  statusLabel,
  type OperatorBadgeData,
  type OperatorChange,
  type OperatorDoc,
  type OperatorMentor,
  type OperatorTemplate,
} from "./operatorModel";
import { useApi, useResource } from "./resource";
import { spaLinkClick } from "./router";
import { FormDialog, TextAreaField, TextField, useWrite } from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.operators;

const triageProviders = new Set(["feishu", "lark", "telegram"]);

const providerLabel = (value: string) =>
  messages.project.providers[value.toLowerCase()] ?? humanize(value);

type Editing = "charter" | "probation" | "graduate" | "mentor" | null;

/**
 * An AI colleague's badge on its Swarm's Overview: the head (state, the
 * lead's actions, and who looks after it: its lead, its mentor and its
 * technical mentor) and four quiet panels: role and red lines, the
 * first-month plan, chats and tools, and the work rhythm.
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
  const channels = data.channels;
  // The chat block, unless it could not be read now: then no hint or link.
  const chats = !left && channels.status === "ok" ? channels : null;
  const chatProviders = chats?.chat_providers ?? [];
  // Before Day 1, with no connect that can start it (a Telegram one cannot).
  const needsChat = chats !== null && !chats.day1_started && !chats.day1_ready;
  // After Day 1, with every chat connect gone or disabled.
  const chatsLost = chats !== null && chats.day1_started && chatProviders.length === 0;
  const onSlack = chatProviders.some((p) => p.toLowerCase() === "slack");
  // Group triage, with this Swarm picked: for a viewer who may open it, once
  // a Feishu, Lark or Telegram chat is connected, or a Slack one in an
  // organization on Slack group triage (its channels are picked there).
  const pickChatsHref =
    canTriage &&
    data.router_agent_id &&
    (chatProviders.some((provider) => triageProviders.has(provider.toLowerCase())) ||
      (onSlack && chats?.slack_group_triage === true))
      ? `${orgHref(org, larkTriagePaths.overview)}?agent=${encodeURIComponent(data.router_agent_id)}`
      : null;
  // What Slack does, only when the organization is known not to be on Slack
  // group triage yet; unread says nothing.
  const slackNotYet = onSlack && chats?.slack_group_triage === false;

  return (
    <div className="bft-operator">
      <section aria-label={t.badgeLabel} className="bft-panel bft-operator-head">
        <div className="bft-operator-head-row">
          <div className="bft-operator-head-main">
            <span className="bft-tag">{t.badgeLabel}</span>
            <span className="bft-status" data-tone={paused || left ? "warn" : "ok"}>
              {statusLabel(operator, left)}
            </span>
          </div>
          {admin && !left ? (
            <div className="bft-page-actions">
              {operator.probation_ends_at !== null ? (
                <button
                  className="bft-btn bft-btn-primary"
                  onClick={() => setEditing("graduate")}
                  type="button"
                >
                  {t.graduate}
                </button>
              ) : null}
              <button
                className="bft-btn"
                onClick={() => setEditing("probation")}
                type="button"
              >
                {t.adjustProbation}
              </button>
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
      </section>
      {needsChat || chatsLost ? (
        <output className="bft-notice">
          <span>
            {needsChat ? t.imNotice : t.chatsLostNotice}{" "}
            <a className="bft-link" href={href("/connections")} onClick={spaLinkClick}>
              {t.imNoticeLink}
            </a>
          </span>
        </output>
      ) : null}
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
            {data.router_agent_id ? (
              <a
                className="bft-link bft-panel-link"
                href={href(`/agents/${encodeURIComponent(data.router_agent_id)}`)}
                onClick={spaLinkClick}
              >
                {t.planOpen}
              </a>
            ) : null}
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
        <section aria-labelledby="bft-operator-access" className="bft-panel">
          <div className="bft-panel-header">
            <h2 id="bft-operator-access">{t.accessTitle}</h2>
            <a
              className="bft-link bft-panel-link"
              href={href("/connections")}
              onClick={spaLinkClick}
            >
              {t.manageConnections}
            </a>
            <a
              className="bft-link bft-panel-link"
              href={href("/plugins")}
              onClick={spaLinkClick}
            >
              {t.managePlugins}
            </a>
            {pickChatsHref ? (
              <a
                className="bft-link bft-panel-link"
                href={pickChatsHref}
                onClick={spaLinkClick}
              >
                {t.pickListenedChats}
              </a>
            ) : null}
          </div>
          {slackNotYet ? (
            <p className="bft-quiet bft-panel-body">{t.slackListening}</p>
          ) : null}
          <dl className="bft-kv bft-panel-body">
            <div>
              <dt>{t.accessChannels}</dt>
              <dd>
                {channels.status === "unavailable"
                  ? t.accessUnavailable
                  : channels.chat_providers.length === 0
                    ? t.accessNoChannels
                    : channels.chat_providers.map(providerLabel).join(", ")}
              </dd>
            </div>
            <div>
              <dt>{t.accessPlugins}</dt>
              <dd>
                {data.plugins.status === "unavailable"
                  ? t.accessUnavailable
                  : data.plugins.enabled.length === 0
                    ? t.accessNoPlugins
                    : data.plugins.enabled
                        .map((plugin) => plugin.name ?? plugin.plugin_id)
                        .join(", ")}
              </dd>
            </div>
          </dl>
        </section>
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
      ) : editing === "probation" ? (
        <ProbationDialog
          days={operator.probation_days}
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          project={project}
        />
      ) : editing === "graduate" ? (
        <ChangeDialog
          change={{ graduate: true }}
          description={t.graduateBody}
          onClose={() => setEditing(null)}
          onSaved={onChanged}
          org={org}
          project={project}
          submitLabel={t.graduate}
          title={t.graduateTitle}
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
      ) : null}
    </div>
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

/** A change with no fields of its own, such as confirming the colleague. */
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

function ProbationDialog({
  org,
  project,
  days,
  onClose,
  onSaved,
}: {
  org: string;
  project: string;
  days: number;
  onClose: () => void;
  onSaved: () => unknown;
}) {
  const [text, setText] = useState(String(days));
  const parsed = parseProbationDays(text);
  return (
    <ChangeDialog
      change={{ probation_days: parsed ?? 0 }}
      description={t.adjustProbationBody}
      invalid={parsed === null}
      onClose={onClose}
      onSaved={onSaved}
      org={org}
      project={project}
      title={t.adjustProbation}
    >
      <TextField
        error={parsed === null ? t.errors.probation : undefined}
        inputMode="numeric"
        label={t.daysLabel}
        onChange={setText}
        value={text}
      />
    </ChangeDialog>
  );
}

/**
 * Makes an existing Swarm an AI colleague: a role and its charter, with the
 * default probation. Its current lead stays its lead.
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
      change={{
        role_template: template,
        charter,
        probation_days: defaultProbationDays,
      }}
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
