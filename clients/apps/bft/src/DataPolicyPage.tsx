import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { Toggle } from "@comma/ui/components/toggle";
import { createContext, useContext, useEffect, useState } from "react";
import {
  BftNotFoundError,
  type BftApi,
  type BftDataPolicy,
  type BftDataPolicyBlock,
  type BftDataPolicyChange,
  type BftDataPolicyConnect,
  type BftDataPolicyDepartment,
  type BftDataPolicyDepartmentRule,
  type BftDataPolicyPerson,
  type BftTaskHandoffPolicy,
} from "./api";
import { formatRelative } from "./format";
import { ConfirmDialog, writeErrorMessage } from "./dialogs";
import { messages } from "./messages";
import { NoSwarms, SwarmPicker, useSwarmChoice, type Swarm } from "./MeetingsPage";
import { useApi, useResource } from "./resource";
import {
  FormDialog,
  FormSection,
  SettingsPage,
  TextField,
  useWrite,
} from "./settingsForm";

const t = messages.dataPolicy;

type People = Record<string, Record<string, BftDataPolicyPerson>>;
// The name and email of every person the page shows, by connect and id.
const PeopleContext = createContext<People>({});

type DepartmentsByConnect = Record<string, Record<string, BftDataPolicyDepartment>>;
const DepartmentsContext = createContext<DepartmentsByConnect>({});

const isLarkConnect = (connect: BftDataPolicyConnect) =>
  connect.provider === "feishu" || connect.provider === "lark";

/** A person as the page shows them: name first, email beside it, else the id. */
function usePerson(connect: string, id: string) {
  const person = useContext(PeopleContext)[connect]?.[id];
  const main = person?.name ?? person?.email ?? id;
  const sub = person?.name ? person.email : null;
  return { main, sub, label: [main, sub].filter(Boolean).join(" · ") };
}

/** The names and emails of the people the page shows: one read per connect. */
function usePeople(org: string, project: string, policy: BftDataPolicy | null) {
  const api = useApi();
  const [described, setDescribed] = useState<People>({});

  useEffect(() => {
    if (!policy) return;
    let current = true;
    for (const connect of policy.connects) {
      const id = connect.connect_id;
      const ids = [
        ...new Set(
          [
            ...policy.memory_writers.writers,
            ...policy.supervisors,
            ...policy.inbound_whitelist.members,
            ...policy.lead_principals,
          ]
            .filter((w) => w.connect_id === id)
            .map((w) => w.id)
        ),
      ];
      if (ids.length === 0) continue;
      api.dataPolicyDescribe(org, project, id, ids.slice(0, 50)).then(
        (people) => {
          if (current)
            setDescribed((value) => ({ ...value, [id]: { ...value[id], ...people } }));
        },
        () => undefined
      );
    }
    return () => {
      current = false;
    };
  }, [api, org, project, policy]);

  return described;
}

/** Resolved department names/paths for connects referenced by saved department rules. */
function useDepartments(org: string, project: string, policy: BftDataPolicy | null) {
  const api = useApi();
  const [byConnect, setByConnect] = useState<DepartmentsByConnect>({});

  useEffect(() => {
    if (!policy) return;
    let current = true;
    const connectIds = [
      ...new Set(policy.inbound_whitelist.departments.map((rule) => rule.connect_id)),
    ];
    for (const connectId of connectIds) {
      api.dataPolicyDepartments(org, project, connectId).then(
        (result) => {
          if (!current) return;
          const map = Object.fromEntries(result.departments.map((d) => [d.id, d]));
          setByConnect((prev) => ({ ...prev, [connectId]: map }));
        },
        () => undefined
      );
    }
    return () => {
      current = false;
    };
  }, [api, org, project, policy]);

  return byConnect;
}

type Apply = (change: BftDataPolicyChange) => Promise<BftDataPolicy>;
type Open =
  | { kind: "memory_writer" }
  | { kind: "supervisor" }
  | { kind: "whitelist_person" }
  | { kind: "whitelist_department" };

export function DataPolicyPage({
  org,
  swarms,
}: {
  org: string;
  swarms: readonly Swarm[];
}) {
  const api = useApi();
  const [swarm, choose] = useSwarmChoice(org, swarms);
  const key = `data-policy:${org}:${swarm?.id ?? ""}`;
  const [resource, retry] = useResource(key, (signal) =>
    swarm ? api.dataPolicy(org, swarm.id, signal) : Promise.resolve(null)
  );
  // A write answers with the settings read again; they replace the page's
  // copy until the next read (a retry, or coming back to this swarm), which
  // is a new resource and always wins.
  const [written, setWritten] = useState<{
    base: typeof resource;
    data: BftDataPolicy;
  }>();
  const write = useWrite();
  const [open, setOpen] = useState<Open | null>(null);
  const shown =
    resource.state === "ready" && written?.base === resource
      ? { state: "ready" as const, data: written.data }
      : resource;
  const people = usePeople(
    org,
    swarm?.id ?? "",
    shown.state === "ready" ? shown.data : null
  );
  const departments = useDepartments(
    org,
    swarm?.id ?? "",
    shown.state === "ready" ? shown.data : null
  );

  const apply: Apply = (change) =>
    api.changeDataPolicy(org, swarm?.id ?? "", change).then((data) => {
      setWritten({ base: resource, data });
      return data;
    });
  const change = (next: BftDataPolicyChange) =>
    write.run(
      () => apply(next),
      () => undefined
    );

  return (
    <SettingsPage
      actions={
        <SwarmPicker
          onChange={(id) => {
            write.reset();
            choose(id);
          }}
          swarms={swarms}
          value={swarm?.id}
        />
      }
      description={t.description}
      onRetry={retry}
      resource={shown}
      title={t.title}
      wide
    >
      {(policy) => (
        <>
          <TaskHandoffPolicy key={org} org={org} />
          {policy === null ? (
            <NoSwarms body={t.noSwarms} />
          ) : (
            <PeopleContext.Provider value={people}>
              <DepartmentsContext.Provider value={departments}>
                {write.error ? (
                  <p className="bft-dialog-error" role="alert">
                    {write.error}
                  </p>
                ) : null}
                <InboundWhitelist
                  busy={write.busy}
                  onChange={change}
                  onOpen={setOpen}
                  policy={policy}
                />
                {policy.connects.some(isLarkConnect) ? (
                  <PendingRequests
                    key={`pending|${swarm?.id ?? ""}`}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                  />
                ) : null}
                {policy.connects.some(isLarkConnect) ? (
                  <RecentBlocks
                    key={swarm?.id ?? ""}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                  />
                ) : null}
                <MemoryWriters
                  busy={write.busy}
                  onChange={change}
                  onOpen={setOpen}
                  policy={policy}
                />
                <Supervisors
                  busy={write.busy}
                  onChange={change}
                  onOpen={setOpen}
                  policy={policy}
                />
                {policy.connects.length === 0 ? (
                  <p className="bft-quiet bft-quiet-inline">{t.noConnects}</p>
                ) : null}
                {open?.kind === "memory_writer" ? (
                  <PersonDialog
                    add={(entry) =>
                      apply({
                        kind: "memory_writers",
                        restricted: policy.memory_writers.restricted,
                        writers: [...policy.memory_writers.writers, entry],
                      })
                    }
                    body={t.addMemoryWriterBody}
                    onClose={() => setOpen(null)}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                    title={t.addMemoryWriter}
                  />
                ) : null}
                {open?.kind === "supervisor" ? (
                  <PersonDialog
                    add={(entry) =>
                      apply({
                        kind: "supervisors",
                        supervisors: [...policy.supervisors, entry],
                      })
                    }
                    body={t.addSupervisorBody}
                    onClose={() => setOpen(null)}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                    title={t.addSupervisor}
                  />
                ) : null}
                {open?.kind === "whitelist_person" ? (
                  <PersonDialog
                    add={(entry) =>
                      apply({
                        kind: "inbound_whitelist",
                        restricted: policy.inbound_whitelist.restricted,
                        deny_external: policy.inbound_whitelist.deny_external,
                        members: [
                          ...policy.inbound_whitelist.members.filter(
                            (item) =>
                              !(
                                item.connect_id === entry.connect_id &&
                                item.id === entry.id
                              )
                          ),
                          entry,
                        ],
                        departments: policy.inbound_whitelist.departments,
                      })
                    }
                    body={t.addWhitelistPersonBody}
                    connects={policy.connects.filter(isLarkConnect)}
                    onClose={() => setOpen(null)}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                    title={t.addWhitelistPerson}
                  />
                ) : null}
                {open?.kind === "whitelist_department" ? (
                  <DepartmentDialog
                    add={(rule) =>
                      apply({
                        kind: "inbound_whitelist",
                        restricted: policy.inbound_whitelist.restricted,
                        deny_external: policy.inbound_whitelist.deny_external,
                        members: policy.inbound_whitelist.members,
                        departments: [
                          ...policy.inbound_whitelist.departments.filter(
                            (item) =>
                              !(
                                item.connect_id === rule.connect_id &&
                                item.department_id === rule.department_id
                              )
                          ),
                          rule,
                        ],
                      })
                    }
                    connects={policy.connects.filter(isLarkConnect)}
                    onClose={() => setOpen(null)}
                    org={org}
                    policy={policy}
                    project={swarm?.id ?? ""}
                  />
                ) : null}
              </DepartmentsContext.Provider>
            </PeopleContext.Provider>
          )}
        </>
      )}
    </SettingsPage>
  );
}

function TaskHandoffPolicy({ org }: { org: string }) {
  const api = useApi();
  const [resource, retry] = useResource(`task-handoff:${org}`, (signal) =>
    api.taskHandoffPolicy(org, signal)
  );
  const [written, setWritten] = useState<{
    base: typeof resource;
    data: BftTaskHandoffPolicy;
  }>();
  const write = useWrite();
  if (resource.state !== "ready") {
    return resource.state === "error" ? (
      <FormSection title={t.personalHandoff}>
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {t.personalHandoffUnavailable}
        </p>
        <Button hierarchy="secondary-gray" onPress={retry} size="medium">
          {messages.states.retry}
        </Button>
      </FormSection>
    ) : null;
  }
  const policy = written?.base === resource ? written.data : resource.data;
  const change = (field: keyof BftTaskHandoffPolicy, checked: boolean) =>
    write.run(
      () => api.setTaskHandoffPolicy(org, { [field]: checked }),
      (data) => setWritten({ base: resource, data })
    );
  return (
    <FormSection title={t.personalHandoff}>
      <Toggle
        checked={policy.allow_cft_to_personal}
        disabled={write.busy}
        hint={t.toPersonalHint}
        label={t.toPersonal}
        onChange={(event) => change("allow_cft_to_personal", event.target.checked)}
        size="sm"
      />
      <Toggle
        checked={policy.allow_personal_to_cft}
        disabled={write.busy}
        hint={t.toSwarmHint}
        label={t.toSwarm}
        onChange={(event) => change("allow_personal_to_cft", event.target.checked)}
        size="sm"
      />
      {write.error ? (
        <p className="bft-dialog-error" role="alert">
          {write.error}
        </p>
      ) : null}
    </FormSection>
  );
}

const connectName = (policy: BftDataPolicy, id: string) => {
  const connect = policy.connects.find((item) => item.connect_id === id);
  return connect?.name || connect?.provider || id;
};

function WriterName({
  policy,
  writer,
}: {
  policy: BftDataPolicy;
  writer: { connect_id: string; id: string };
}) {
  const person = usePerson(writer.connect_id, writer.id);
  return (
    <span className="bft-setting-row-main">
      <span>{person.main}</span>
      <span className="bft-setting-row-sub">
        {[person.sub, connectName(policy, writer.connect_id)]
          .filter(Boolean)
          .join(" · ")}
      </span>
    </span>
  );
}

const relativeMs = (ms: number) =>
  ms > 0 ? formatRelative(new Date(ms).toISOString()) : undefined;

/** A pending request's grade: red high risk, orange needs a look, grey routine. */
type Level = "high" | "attention" | "normal";

/**
 * A grade as the console's tags show it: the warning tag for high risk
 * (as `ModelAccounts`' "reauthorization required"), a plain tag otherwise.
 */
function LevelTag({ level }: { level: Level }) {
  return (
    <span className={level === "high" ? "bft-tag bft-tag-warn" : "bft-tag"}>
      {t.levels[level]}
    </span>
  );
}

function DepartmentRow({
  policy,
  rule,
  disabled,
  onRemove,
}: {
  policy: BftDataPolicy;
  rule: BftDataPolicyDepartmentRule;
  disabled: boolean;
  onRemove: (() => void) | null;
}) {
  const dept = useContext(DepartmentsContext)[rule.connect_id]?.[rule.department_id];
  const label = dept?.path || dept?.name || rule.department_id;
  const scope = rule.include_children
    ? t.departmentWithChildren
    : t.departmentDirectOnly;
  // The last sync's outcome for this rule; none until a sync has run.
  const sync = policy.inbound_sync;
  const status = sync?.departments.find(
    (item) =>
      item.connect_id === rule.connect_id && item.department_id === rule.department_id
  );
  // A failed read has no count of its own; its one-line action says what to do.
  const synced = !status
    ? t.departmentNotSynced
    : status.status === "failed"
      ? null
      : t.departmentSynced(status.count, relativeMs(sync?.synced_at ?? 0));
  const warning =
    status?.status === "failed"
      ? t.departmentFailed
      : status?.status === "truncated"
        ? t.departmentTruncated
        : null;

  return (
    <li className="bft-setting-row">
      <span className="bft-setting-row-main">
        <span>{label}</span>
        {warning ? (
          <span className="bft-field-hint" data-warning>
            {warning}
          </span>
        ) : (
          <span className="bft-setting-row-sub">
            {[scope, connectName(policy, rule.connect_id), synced]
              .filter(Boolean)
              .join(" · ")}
          </span>
        )}
      </span>
      {onRemove ? (
        <button
          aria-label={t.removeDepartment(label)}
          className="bft-btn bft-btn-sm"
          disabled={disabled}
          onClick={onRemove}
          type="button"
        >
          {messages.common.remove}
        </button>
      ) : null}
    </li>
  );
}

function InboundWhitelist({
  policy,
  busy,
  onChange,
  onOpen,
}: {
  policy: BftDataPolicy;
  busy: boolean;
  onChange: (change: BftDataPolicyChange) => void;
  onOpen: (open: Open) => void;
}) {
  const { restricted, deny_external, locked, members, departments } =
    policy.inbound_whitelist;
  const larkConnects = policy.connects.filter(isLarkConnect);
  const canEdit = !locked && larkConnects.length > 0;
  // Turning a gate off lets more people in: it is confirmed first.
  const [turningOff, setTurningOff] = useState<"deny_external" | "restricted" | null>(
    null
  );
  const update = (
    patch: Partial<{
      restricted: boolean;
      deny_external: boolean;
      members: { connect_id: string; id: string }[];
      departments: BftDataPolicyDepartmentRule[];
    }>
  ) =>
    onChange({
      kind: "inbound_whitelist",
      restricted: patch.restricted ?? restricted,
      deny_external: patch.deny_external ?? deny_external,
      members: patch.members ?? members,
      departments: patch.departments ?? departments,
    });

  return (
    <FormSection
      action={
        canEdit ? (
          <div className="bft-inline-actions">
            <button
              className="bft-btn bft-btn-sm"
              disabled={busy}
              onClick={() => onOpen({ kind: "whitelist_department" })}
              type="button"
            >
              {t.addDepartment}
            </button>
            <button
              className="bft-btn bft-btn-sm"
              disabled={busy}
              onClick={() => onOpen({ kind: "whitelist_person" })}
              type="button"
            >
              {t.addWhitelistPerson}
            </button>
          </div>
        ) : null
      }
      description={t.inboundAccessHint}
      title={t.inboundAccess}
    >
      {locked ? <p className="bft-quiet bft-quiet-inline">{t.inboundLocked}</p> : null}
      <Toggle
        checked={deny_external}
        disabled={busy || locked}
        hint={t.inboundDenyExternalHint}
        label={t.inboundDenyExternal}
        onChange={(event) =>
          event.target.checked
            ? update({ deny_external: true })
            : setTurningOff("deny_external")
        }
        size="sm"
      />
      <Toggle
        checked={restricted}
        disabled={busy || locked}
        label={t.inboundRestricted}
        onChange={(event) =>
          event.target.checked
            ? update({ restricted: true })
            : setTurningOff("restricted")
        }
        size="sm"
      />
      {turningOff ? (
        <ConfirmDialog
          busy={busy}
          cancelLabel={t.keepProtectionOn}
          confirmLabel={t.turnOffConfirm}
          description={
            turningOff === "deny_external"
              ? t.turnOffDenyExternal
              : t.turnOffRestricted(deny_external)
          }
          destructive
          error={undefined}
          onClose={() => setTurningOff(null)}
          onConfirm={() => {
            update(
              turningOff === "deny_external"
                ? { deny_external: false }
                : { restricted: false }
            );
            setTurningOff(null);
          }}
          title={t.turnOffTitle(
            turningOff === "deny_external" ? t.inboundDenyExternal : t.inboundRestricted
          )}
        >
          <p className="bft-dialog-note">
            <LevelTag level="high" />
          </p>
        </ConfirmDialog>
      ) : null}
      {!locked && larkConnects.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.inboundNoLarkConnects}</p>
      ) : null}
      {policy.department_principals_count > 0 ? (
        <p className="bft-quiet bft-quiet-inline">
          {t.inboundSyncedMembers(policy.department_principals_count)}
        </p>
      ) : null}
      {policy.inbound_sync && policy.inbound_sync.unresolved > 0 ? (
        <p className="bft-field-hint" data-warning>
          {t.inboundUnresolved(policy.inbound_sync.unresolved)}
        </p>
      ) : null}
      {policy.inbound_sync?.truncated ? (
        <p className="bft-field-hint" data-warning>
          {t.inboundLeadsTruncated}
        </p>
      ) : null}
      {departments.length === 0 && members.length === 0 ? (
        restricted && !locked ? (
          <p className="bft-quiet bft-quiet-inline">{t.inboundEmpty}</p>
        ) : null
      ) : (
        <ul className="bft-list">
          {departments.map((rule) => (
            <DepartmentRow
              disabled={busy}
              key={`dept|${rule.connect_id}|${rule.department_id}`}
              onRemove={
                locked
                  ? null
                  : () =>
                      update({
                        departments: departments.filter((item) => item !== rule),
                      })
              }
              policy={policy}
              rule={rule}
            />
          ))}
          {members.map((member) => (
            <li
              className="bft-setting-row"
              key={`user|${member.connect_id}|${member.id}`}
            >
              <WriterName policy={policy} writer={member} />
              {locked ? null : (
                <button
                  aria-label={t.removeWhitelistPerson(member.id)}
                  className="bft-btn bft-btn-sm"
                  disabled={busy}
                  onClick={() =>
                    update({
                      members: members.filter((item) => item !== member),
                    })
                  }
                  type="button"
                >
                  {messages.common.remove}
                </button>
              )}
            </li>
          ))}
        </ul>
      )}
      {!locked && policy.lead_principals.length > 0 ? (
        <p className="bft-quiet bft-quiet-inline">
          {t.inboundLeadsAlways(policy.lead_principals.length)}
        </p>
      ) : null}
    </FormSection>
  );
}

const shownFirst = 5;

/**
 * A read-only list only org owners and admins may read (anyone else gets 404
 * and the section is hidden), with the names of the people on it that
 * `named` says the directory can name.
 */
function useOwnerList<T extends { connect_id: string; id: string }>(
  org: string,
  project: string,
  load: (signal: AbortSignal) => Promise<T[]>,
  named: (item: T) => boolean
) {
  const api = useApi();
  const [items, setItems] = useState<T[] | "hidden" | "error" | null>(null);
  const [people, setPeople] = useState<People>({});

  useEffect(() => {
    const abort = new AbortController();
    load(abort.signal).then(
      (result) => {
        if (abort.signal.aborted) return;
        setItems(result);
        const byConnect = new Map<string, Set<string>>();
        for (const item of result) {
          if (!item.id || !named(item)) continue;
          const ids = byConnect.get(item.connect_id) ?? new Set<string>();
          ids.add(item.id);
          byConnect.set(item.connect_id, ids);
        }
        for (const [connect, ids] of byConnect) {
          api.dataPolicyDescribe(org, project, connect, [...ids].slice(0, 20)).then(
            (described) => {
              if (!abort.signal.aborted)
                setPeople((value) => ({
                  ...value,
                  [connect]: { ...value[connect], ...described },
                }));
            },
            () => undefined
          );
        }
      },
      (failure: unknown) => {
        if (!abort.signal.aborted)
          setItems(failure instanceof BftNotFoundError ? "hidden" : "error");
      }
    );
    return () => abort.abort();
    // `load` and `named` are the caller's inline functions of these inputs.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [api, org, project]);

  return [items, people] as const;
}

function ShowAll({
  count,
  shown,
  onToggle,
}: {
  count: number;
  shown: boolean;
  onToggle: (shown: boolean) => void;
}) {
  return count > shownFirst ? (
    <button className="bft-link-button" onClick={() => onToggle(!shown)} type="button">
      {shown ? t.recentBlocksFewer : t.recentBlocksAll(count)}
    </button>
  ) : null;
}

const levelRank: Record<Level, number> = { high: 0, attention: 1, normal: 2 };

/**
 * The whitelist requests waiting for a lead, graded by the server when their
 * card went out, highest grade first. Read-only: leads decide on the card.
 */
function PendingRequests({
  org,
  project,
  policy,
}: {
  org: string;
  project: string;
  policy: BftDataPolicy;
}) {
  const api = useApi();
  const [requests, people] = useOwnerList(
    org,
    project,
    (signal) => api.dataPolicyPendingRequests(org, project, signal),
    () => true
  );
  const [showAll, setShowAll] = useState(false);
  if (requests === null || requests === "hidden") return null;
  const sorted =
    requests === "error"
      ? []
      : requests.toSorted(
          (a, b) =>
            levelRank[a.level] - levelRank[b.level] || b.created_at - a.created_at
        );

  return (
    <FormSection description={t.pendingRequestsHint} title={t.pendingRequests}>
      {requests === "error" ? (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {t.pendingRequestsUnavailable}
        </p>
      ) : sorted.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.pendingRequestsEmpty}</p>
      ) : (
        <>
          {/* One card per request, as the lead's Feishu/Lark card: the grade
              in the title, the reason first, then who, department and how.
              The console's own panel, key-value list and tags, in the
              overview's card grid. */}
          <div className="bft-metrics">
            {(showAll ? sorted : sorted.slice(0, shownFirst)).map((request) => {
              const person = people[request.connect_id]?.[request.id];
              const name =
                person?.name ??
                person?.email ??
                `${t.blockUnknownName} · ${request.id}`;
              return (
                <section
                  aria-label={t.pendingCardLabel(t.levels[request.level], name)}
                  className="bft-panel"
                  key={`${request.connect_id}|${request.id}`}
                >
                  <div className="bft-panel-header">
                    <h2>{t.pendingCardTitle}</h2>
                    <LevelTag level={request.level} />
                    <time className="bft-count">{relativeMs(request.created_at)}</time>
                  </div>
                  <div className="bft-panel-body">
                    <dl className="bft-kv">
                      <div>
                        <dt>{t.pendingWhy}</dt>
                        <dd
                          title={t.pendingReasons[request.reason] ?? t.pendingChecking}
                        >
                          {t.pendingReasons[request.reason] ?? t.pendingChecking}
                        </dd>
                      </div>
                      <div>
                        <dt>{t.pendingWho}</dt>
                        <dd title={name}>{name}</dd>
                      </div>
                      <div>
                        <dt>{t.pendingDepartment}</dt>
                        <dd>{request.department ?? "—"}</dd>
                      </div>
                      <div>
                        <dt>{t.pendingVia}</dt>
                        <dd>
                          {[
                            request.via === "p2p"
                              ? t.pendingViaP2p
                              : t.pendingViaMention,
                            policy.connects.filter(isLarkConnect).length > 1
                              ? connectName(policy, request.connect_id)
                              : null,
                          ]
                            .filter(Boolean)
                            .join(" · ")}
                        </dd>
                      </div>
                    </dl>
                  </div>
                </section>
              );
            })}
          </div>
          <ShowAll count={sorted.length} onToggle={setShowAll} shown={showAll} />
        </>
      )}
    </FormSection>
  );
}

/**
 * Who the Feishu/Lark inbound gate refused or only observed lately: read-only
 * metadata for org owners and admins. Anyone else's read is 404 and the
 * section is not shown. It offers no way to let anyone in.
 */
function RecentBlocks({
  org,
  project,
  policy,
}: {
  org: string;
  project: string;
  policy: BftDataPolicy;
}) {
  const api = useApi();
  const [blocks, people] = useOwnerList(
    org,
    project,
    (signal) => api.dataPolicyRecentBlocks(org, project, signal),
    // Another company's person names nobody in this app's directory.
    (block) => !block.external
  );

  const [showAll, setShowAll] = useState(false);
  if (blocks === null || blocks === "hidden") return null;
  // Newest first; the first few show until asked for all.
  const sorted = blocks === "error" ? [] : blocks.toSorted((a, b) => b.at - a.at);

  return (
    <FormSection description={t.recentBlocksHint} title={t.recentBlocks}>
      {blocks === "error" ? (
        <p className="bft-quiet bft-quiet-inline" role="alert">
          {t.recentBlocksUnavailable}
        </p>
      ) : blocks.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.recentBlocksEmpty}</p>
      ) : (
        <>
          <ul className="bft-list" aria-label={t.recentBlocks}>
            {(showAll ? sorted : sorted.slice(0, shownFirst)).map((block) => (
              <BlockRow
                block={block}
                key={`${block.connect_id}|${block.id}|${block.reason}`}
                person={people[block.connect_id]?.[block.id]}
                policy={policy}
              />
            ))}
          </ul>
          <ShowAll count={sorted.length} onToggle={setShowAll} shown={showAll} />
        </>
      )}
    </FormSection>
  );
}

/** Who and when on the first line; the rest in one quiet line. */
function BlockRow({
  block,
  person,
  policy,
}: {
  block: BftDataPolicyBlock;
  person: BftDataPolicyPerson | undefined;
  policy: BftDataPolicy;
}) {
  // A name when the directory has one; the bare id only when it has none.
  const name = person?.name ?? person?.email ?? null;
  const where =
    block.chat_type === "p2p"
      ? t.blockP2p
      : block.chat_type === "group"
        ? t.blockGroup
        : null;
  return (
    <li className="bft-setting-row">
      <span className="bft-setting-row-main">
        <span className="bft-row-title">
          <span className="bft-truncate">
            {name ?? `${t.blockUnknownName} · ${block.id || "—"}`}
          </span>
          <time className="bft-tag">{relativeMs(block.at)}</time>
        </span>
        <span className="bft-setting-row-sub bft-truncate">
          {[
            t.blockReasons[block.reason] ?? block.reason,
            block.external && block.reason !== "external_sender"
              ? t.blockExternal
              : null,
            policy.connects.filter(isLarkConnect).length > 1
              ? connectName(policy, block.connect_id)
              : null,
            where,
            block.count > 1 ? t.blockCount(block.count) : null,
            block.decision === "observe_only" ? t.blockObserved : null,
            t.blockNextSteps[block.reason],
          ]
            .filter(Boolean)
            .join(" · ")}
        </span>
      </span>
    </li>
  );
}

function MemoryWriters({
  policy,
  busy,
  onChange,
  onOpen,
}: {
  policy: BftDataPolicy;
  busy: boolean;
  onChange: (change: BftDataPolicyChange) => void;
  onOpen: (open: Open) => void;
}) {
  const { restricted, writers } = policy.memory_writers;

  return (
    <FormSection
      action={
        policy.connects.length > 0 ? (
          <button
            className="bft-btn bft-btn-sm"
            disabled={busy}
            onClick={() => onOpen({ kind: "memory_writer" })}
            type="button"
          >
            {t.addMemoryWriter}
          </button>
        ) : null
      }
      description={t.memoryWritersHint}
      title={t.memoryWriters}
    >
      <Toggle
        checked={restricted}
        disabled={busy}
        label={t.memoryRestricted}
        onChange={(event) =>
          onChange({
            kind: "memory_writers",
            restricted: event.target.checked,
            writers,
          })
        }
        size="sm"
      />
      {writers.length === 0 ? (
        restricted ? (
          <p className="bft-quiet bft-quiet-inline">{t.noMemoryWriters}</p>
        ) : null
      ) : (
        <ul className="bft-list">
          {writers.map((writer) => (
            <li className="bft-setting-row" key={`${writer.connect_id}|${writer.id}`}>
              <WriterName policy={policy} writer={writer} />
              <button
                aria-label={t.removeMemoryWriter(writer.id)}
                className="bft-btn bft-btn-sm"
                disabled={busy}
                onClick={() =>
                  onChange({
                    kind: "memory_writers",
                    restricted,
                    writers: writers.filter((item) => item !== writer),
                  })
                }
                type="button"
              >
                {messages.common.remove}
              </button>
            </li>
          ))}
        </ul>
      )}
    </FormSection>
  );
}

function Supervisors({
  policy,
  busy,
  onChange,
  onOpen,
}: {
  policy: BftDataPolicy;
  busy: boolean;
  onChange: (change: BftDataPolicyChange) => void;
  onOpen: (open: Open) => void;
}) {
  const { supervisors } = policy;

  return (
    <FormSection
      action={
        policy.connects.length > 0 ? (
          <button
            className="bft-btn bft-btn-sm"
            disabled={busy}
            onClick={() => onOpen({ kind: "supervisor" })}
            type="button"
          >
            {t.addSupervisor}
          </button>
        ) : null
      }
      description={t.supervisorsHint}
      title={t.supervisors}
    >
      {supervisors.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.noSupervisors}</p>
      ) : (
        <ul className="bft-list">
          {supervisors.map((supervisor) => (
            <li
              className="bft-setting-row"
              key={`${supervisor.connect_id}|${supervisor.id}`}
            >
              <WriterName policy={policy} writer={supervisor} />
              <button
                aria-label={t.removeSupervisor(supervisor.id)}
                className="bft-btn bft-btn-sm"
                disabled={busy}
                onClick={() =>
                  onChange({
                    kind: "supervisors",
                    supervisors: supervisors.filter((item) => item !== supervisor),
                  })
                }
                type="button"
              >
                {messages.common.remove}
              </button>
            </li>
          ))}
        </ul>
      )}
    </FormSection>
  );
}

/** Choose one person of one chat workspace and add them to a list. */
function PersonDialog({
  add,
  body,
  connects: connectChoices,
  title,
  policy,
  onClose,
  org,
  project,
}: {
  add: (entry: { connect_id: string; id: string }) => Promise<BftDataPolicy>;
  body: string;
  connects?: BftDataPolicyConnect[];
  title: string;
  policy: BftDataPolicy;
  onClose: () => void;
  org: string;
  project: string;
}) {
  const api = useApi();
  const write = useWrite();
  const choices = connectChoices ?? policy.connects;
  const [connect, setConnect] = useState(choices[0]?.connect_id ?? "");
  const [person, setPerson] = useState<BftDataPolicyPerson | null>(null);
  const [missing, setMissing] = useState(false);

  return (
    <FormDialog
      description={body}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() => {
        if (!person) return setMissing(true);
        write.run(() => add({ connect_id: connect, id: person.id }), onClose);
      }}
      submitLabel={title}
      title={title}
      write={write}
    >
      <Dropdown
        className="bft-form-field"
        disabled={write.busy}
        items={choices.map((item) => ({
          id: item.connect_id,
          label: connectName(policy, item.connect_id),
        }))}
        label={t.workspace}
        onChange={(next) => {
          // A different workspace has other people.
          setConnect(next);
          setPerson(null);
        }}
        size="sm"
        value={connect}
      />
      <PersonPicker
        disabled={write.busy || !connect}
        key={connect}
        onChange={(chosen) => {
          setPerson(chosen);
          if (chosen) setMissing(false);
        }}
        search={(query) => searchPeople(api, org, project, connect, query)}
        value={person}
      />
      {missing ? (
        <p className="bft-dialog-error" role="alert">
          {t.personRequired}
        </p>
      ) : null}
    </FormDialog>
  );
}

const searchPeople = (
  api: BftApi,
  org: string,
  project: string,
  connect: string,
  query: string
) => api.dataPolicyPeople(org, project, connect, query).then((people) => ({ people }));

const personLabel = (person: BftDataPolicyPerson) =>
  [person.name ?? person.id, person.email].filter(Boolean).join(" · ");

/** What a person search finds; `complete: false` when more people match. */
export interface PeopleFound {
  people: BftDataPolicyPerson[];
  complete?: boolean;
}

/**
 * Finds a person of one connect by name, email or user id. A pasted id or
 * email is looked up too, so the person shows by name before it is saved.
 */
export function PersonPicker({
  search: find,
  value,
  onChange,
  disabled,
}: {
  search: (query: string) => Promise<PeopleFound>;
  value: BftDataPolicyPerson | null;
  onChange: (person: BftDataPolicyPerson | null) => void;
  disabled: boolean;
}) {
  const [query, setQuery] = useState("");
  const [found, setFound] = useState<PeopleFound | null>(null);
  const [error, setError] = useState<string>();
  const [loading, setLoading] = useState(false);

  const search = () => {
    if (!query.trim()) return;
    setLoading(true);
    setError(undefined);
    find(query.trim()).then(
      (people) => {
        setLoading(false);
        setFound(people);
      },
      (failure: unknown) => {
        setLoading(false);
        setError(writeErrorMessage(failure) ?? undefined);
      }
    );
  };

  return (
    <div className="bft-form">
      <div className="bft-route-connect bft-route-connect-field">
        <TextField
          disabled={disabled || loading}
          label={t.personSearchLabel}
          onChange={setQuery}
          placeholder={t.personSearchPlaceholder}
          value={query}
        />
        <Button
          disabled={disabled || loading || !query.trim()}
          hierarchy="secondary-gray"
          onPress={search}
          size="medium"
        >
          {t.personSearch}
        </Button>
      </div>
      <p className="bft-form-section-note">{t.personSearchHint}</p>
      {error ? (
        <p className="bft-dialog-error" role="alert">
          {error}
        </p>
      ) : found === null ? null : found.people.length === 0 ? (
        <p className="bft-form-section-note">{t.personNoResults}</p>
      ) : (
        <Dropdown
          className="bft-form-field"
          disabled={disabled}
          {...(found.complete === false ? { hint: t.personMore } : {})}
          items={found.people.map((person) => ({
            id: person.id,
            label: person.name ?? person.email ?? person.id,
            ...(person.name && person.email ? { subtitle: person.email } : {}),
          }))}
          label={t.personChoose}
          onChange={(id) =>
            onChange(found.people.find((person) => person.id === id) ?? null)
          }
          placeholder={t.personChoosePlaceholder}
          size="sm"
          {...(value ? { value: value.id } : {})}
        />
      )}
      {value ? (
        <p className="bft-form-section-note">{t.personChosen(personLabel(value))}</p>
      ) : null}
    </div>
  );
}

/** Choose one Feishu or Lark department of a connect and add it to the inbound whitelist. */
function DepartmentDialog({
  add,
  connects,
  onClose,
  org,
  policy,
  project,
}: {
  add: (rule: BftDataPolicyDepartmentRule) => Promise<BftDataPolicy>;
  connects: BftDataPolicyConnect[];
  onClose: () => void;
  org: string;
  policy: BftDataPolicy;
  project: string;
}) {
  const api = useApi();
  const write = useWrite();
  const [connect, setConnect] = useState(connects[0]?.connect_id ?? "");
  const [filter, setFilter] = useState("");
  const [departmentId, setDepartmentId] = useState("");
  const [includeChildren, setIncludeChildren] = useState(true);
  const [missing, setMissing] = useState(false);
  const [loaded, setLoaded] = useState<{
    connect: string;
    departments: BftDataPolicyDepartment[];
    complete: boolean;
    error?: string | undefined;
  } | null>(null);

  useEffect(() => {
    if (!connect) return;
    let current = true;
    api.dataPolicyDepartments(org, project, connect).then(
      (result) => {
        if (current)
          setLoaded({
            connect,
            departments: result.departments,
            complete: result.complete,
          });
      },
      (failure: unknown) => {
        if (current)
          setLoaded({
            connect,
            departments: [],
            complete: true,
            error: writeErrorMessage(failure) ?? undefined,
          });
      }
    );
    return () => {
      current = false;
    };
  }, [api, org, project, connect]);

  const loading = Boolean(connect) && loaded?.connect !== connect;
  const needle = filter.trim().toLowerCase();
  const visible = (loaded?.connect === connect ? loaded.departments : []).filter(
    (dept) =>
      !needle ||
      dept.name.toLowerCase().includes(needle) ||
      dept.path.toLowerCase().includes(needle)
  );
  const selectedId = visible.some((dept) => dept.id === departmentId)
    ? departmentId
    : "";

  return (
    <FormDialog
      description={t.addDepartmentBody}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={() => {
        if (!selectedId) return setMissing(true);
        write.run(
          () =>
            add({
              connect_id: connect,
              department_id: selectedId,
              include_children: includeChildren,
            }),
          onClose
        );
      }}
      submitLabel={t.addDepartment}
      title={t.addDepartment}
      write={write}
    >
      <Dropdown
        className="bft-form-field"
        disabled={write.busy}
        items={connects.map((item) => ({
          id: item.connect_id,
          label: connectName(policy, item.connect_id),
        }))}
        label={t.workspace}
        onChange={(next) => {
          setConnect(next);
          setDepartmentId("");
          setFilter("");
        }}
        size="sm"
        value={connect}
      />
      {loading ? (
        <p className="bft-form-section-note">{t.departmentLoading}</p>
      ) : loaded?.error ? (
        <p className="bft-dialog-error" role="alert">
          {loaded.error}
        </p>
      ) : (
        <>
          <TextField
            disabled={write.busy}
            label={t.departmentFilterLabel}
            onChange={setFilter}
            placeholder={t.departmentFilterPlaceholder}
            value={filter}
          />
          {visible.length === 0 ? (
            <p className="bft-form-section-note">{t.departmentEmpty}</p>
          ) : (
            <Dropdown
              className="bft-form-field"
              disabled={write.busy}
              {...(loaded?.complete === false ? { hint: t.departmentIncomplete } : {})}
              items={visible.map((dept) => ({
                id: dept.id,
                label: dept.path || dept.name,
              }))}
              label={t.departmentChoose}
              onChange={(next) => {
                setDepartmentId(next);
                setMissing(false);
              }}
              placeholder={t.departmentChoosePlaceholder}
              size="sm"
              {...(selectedId ? { value: selectedId } : {})}
            />
          )}
          <Toggle
            checked={includeChildren}
            disabled={write.busy}
            label={t.departmentIncludeChildren}
            onChange={(event) => setIncludeChildren(event.target.checked)}
            size="sm"
          />
        </>
      )}
      {missing ? (
        <p className="bft-dialog-error" role="alert">
          {t.departmentRequired}
        </p>
      ) : null}
    </FormDialog>
  );
}
