import { Button } from "@comma/ui/components/Button";
import { Dropdown } from "@comma/ui/components/dropdown";
import { Toggle } from "@comma/ui/components/toggle";
import { createContext, useContext, useEffect, useState } from "react";
import type {
  BftApi,
  BftDataPolicy,
  BftDataPolicyChange,
  BftDataPolicyPerson,
  BftTaskHandoffPolicy,
} from "./api";
import { writeErrorMessage } from "./dialogs";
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
          [...policy.memory_writers.writers, ...policy.supervisors]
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

type Apply = (change: BftDataPolicyChange) => Promise<BftDataPolicy>;
type Open = { kind: "memory_writer" } | { kind: "supervisor" };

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
              {write.error ? (
                <p className="bft-dialog-error" role="alert">
                  {write.error}
                </p>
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
        <Button hierarchy="secondary-gray" onPress={retry} size="sm">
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
  title,
  policy,
  onClose,
  org,
  project,
}: {
  add: (entry: { connect_id: string; id: string }) => Promise<BftDataPolicy>;
  body: string;
  title: string;
  policy: BftDataPolicy;
  onClose: () => void;
  org: string;
  project: string;
}) {
  const api = useApi();
  const write = useWrite();
  const [connect, setConnect] = useState(policy.connects[0]?.connect_id ?? "");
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
        items={policy.connects.map((item) => ({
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
          size="sm"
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
