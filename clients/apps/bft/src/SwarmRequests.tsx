import { Dropdown } from "@comma/ui/components/dropdown";
import { useCallback, useEffect, useRef, useState } from "react";
import {
  BftApiError,
  swarmRequestStatuses,
  type BftSwarmRequest,
  type BftSwarmRequestApproval,
  type BftSwarmRequestStatus,
} from "./api";
import { ConfirmDialog, writeErrorMessage } from "./dialogs";
import { formatRelative } from "./format";
import { messages } from "./messages";
import { projectHref } from "./navSpec";
import { useApi } from "./resource";
import { spaLinkClick } from "./router";
import {
  FormDialog,
  TextAreaField,
  TextField,
  useWrite,
  type WriteState,
} from "./settingsForm";
import { ErrorState, Skeleton } from "./states";

const t = messages.swarms;

/**
 * What to say about a failed request write: this client's own line for each
 * code of the request API, never the code itself; the server's message or a
 * generic line for anything else.
 */
export function requestErrorMessage(error: unknown): string | undefined {
  if (error instanceof BftApiError && error.code) {
    const known = t.requestErrors[error.code];
    if (known) return known;
  }
  return writeErrorMessage(error);
}

/** A write's error line in the request vocabulary. */
const requestError = (write: WriteState) =>
  write.code ? (t.requestErrors[write.code] ?? write.error) : write.error;

interface RequestList {
  requests: BftSwarmRequest[] | undefined;
  cursor: string | null;
  loading: boolean;
  failed: boolean;
}

/** Pages of requests with `status` (all when undefined); a new filter starts over. */
function useSwarmRequests(org: string, status: BftSwarmRequestStatus | undefined) {
  const api = useApi();
  const [list, setList] = useState<RequestList>({
    requests: undefined,
    cursor: null,
    loading: true,
    failed: false,
  });
  const controller = useRef<AbortController | null>(null);

  const fetchPage = useCallback(
    (after: string | null) => {
      const abort = new AbortController();
      controller.current?.abort();
      controller.current = abort;
      setList((previous) => ({ ...previous, loading: true, failed: false }));
      api.swarmRequests(org, { status, cursor: after }, abort.signal).then(
        (page) => {
          if (abort.signal.aborted) return;
          setList((previous) => {
            const known = after ? (previous.requests ?? []) : [];
            const seen = new Set(known.map((request) => request.id));
            return {
              requests: [
                ...known,
                ...page.requests.filter((request) => !seen.has(request.id)),
              ],
              cursor: page.next_cursor,
              loading: false,
              failed: false,
            };
          });
        },
        () => {
          if (abort.signal.aborted) return;
          setList((previous) => ({ ...previous, loading: false, failed: true }));
        }
      );
    },
    [api, org, status]
  );

  useEffect(() => {
    setList((previous) => ({ ...previous, requests: undefined, cursor: null }));
    fetchPage(null);
    return () => controller.current?.abort();
  }, [fetchPage]);

  /** A request as a write answered it, in place. */
  const replace = useCallback(
    (request: BftSwarmRequest) =>
      setList((previous) => ({
        ...previous,
        requests: previous.requests?.map((row) =>
          row.id === request.id ? request : row
        ),
      })),
    []
  );

  return { ...list, fetchPage, replace };
}

const personName = (person: BftSwarmRequest["requester"]) =>
  person ? (person.name ?? person.email ?? t.unknownPerson) : t.unknownPerson;

function Person({ person }: { person: BftSwarmRequest["requester"] }) {
  const main = personName(person);
  const sub = person?.name && person.email ? person.email : null;
  return (
    <>
      <span className="bft-cell-main" title={main}>
        {main}
      </span>
      {sub ? (
        <span className="bft-cell-sub" title={sub}>
          {sub}
        </span>
      ) : null}
    </>
  );
}

function RequestName({ request }: { request: BftSwarmRequest }) {
  return (
    <>
      <span className="bft-cell-main" title={request.name}>
        {request.name}
      </span>
      {request.reason ? (
        <span className="bft-cell-sub" title={request.reason}>
          {request.reason}
        </span>
      ) : null}
    </>
  );
}

const statusTone = (status: BftSwarmRequestStatus) =>
  status === "approved" ? "ok" : status === "pending" ? "warn" : undefined;

/** The status, and under it the owner's note on a decided request. */
function RequestStatus({ request }: { request: BftSwarmRequest }) {
  return (
    <>
      <span className="bft-status" data-tone={statusTone(request.status)}>
        {t.requestStatuses[request.status]}
      </span>
      {request.decision_note ? (
        <span className="bft-cell-sub bft-request-note">
          {t.decisionNote(request.decision_note)}
        </span>
      ) : null}
    </>
  );
}

function Requested({ at }: { at: string | null }) {
  return <span title={at ?? undefined}>{at ? (formatRelative(at) ?? "—") : "—"}</span>;
}

function OpenSwarm({ org, project }: { org: string; project: string }) {
  return (
    <a className="bft-link" href={projectHref(org, project)} onClick={spaLinkClick}>
      {t.openSwarm}
    </a>
  );
}

function ListState({
  list,
  empty,
}: {
  list: ReturnType<typeof useSwarmRequests>;
  empty: string;
}) {
  if (!list.requests) {
    return list.failed ? (
      <ErrorState onRetry={() => list.fetchPage(null)} />
    ) : (
      <div className="bft-rows-skeleton">
        {Array.from({ length: 2 }, (_, index) => (
          <Skeleton height={14} key={index} />
        ))}
      </div>
    );
  }
  return list.requests.length === 0 ? <p className="bft-quiet">{empty}</p> : null;
}

function MoreRows({ list }: { list: ReturnType<typeof useSwarmRequests> }) {
  if (list.failed && list.requests) {
    return (
      <div className="bft-quiet-row" role="alert">
        <p className="bft-quiet bft-quiet-inline">{t.requestsLoadFailed}</p>
        <button
          className="bft-btn bft-btn-sm"
          onClick={() => list.fetchPage(list.cursor)}
          type="button"
        >
          {messages.states.retry}
        </button>
      </div>
    );
  }
  return list.cursor ? (
    <div className="bft-quiet-row">
      <button
        className="bft-btn bft-btn-sm"
        disabled={list.loading}
        onClick={() => list.fetchPage(list.cursor)}
        type="button"
      >
        {t.requestsMore}
      </button>
    </div>
  ) : null;
}

const allStatuses = "all";

/**
 * An owner's queue of the organization's Agent Swarm requests: pending ones
 * first by default, each approved or rejected in place.
 */
export function SwarmRequestsQueue({
  org,
  onApproved,
}: {
  org: string;
  /** A Swarm was created: the list of Swarms reads again. */
  onApproved: () => void;
}) {
  const [filter, setFilter] = useState<string>("pending");
  const status = swarmRequestStatuses.find((candidate) => candidate === filter);
  const list = useSwarmRequests(org, status);
  const [approving, setApproving] = useState<BftSwarmRequest | null>(null);
  const [rejecting, setRejecting] = useState<BftSwarmRequest | null>(null);
  const [approved, setApproved] = useState<BftSwarmRequestApproval | null>(null);
  const pending = list.requests?.filter((request) => request.status === "pending");

  // A decision another owner made meanwhile: the list reads again.
  const settle = (error: unknown) => {
    if (
      error instanceof BftApiError &&
      (error.code === "request_not_pending" || error.code === "not_found")
    ) {
      list.fetchPage(null);
    }
  };

  return (
    <section
      aria-labelledby="bft-swarm-requests-title"
      className="bft-panel bft-panel-table bft-requests-panel"
    >
      <div className="bft-panel-header">
        <h2 id="bft-swarm-requests-title">{t.requestsTitle}</h2>
        {status === "pending" && pending && pending.length > 0 ? (
          <span className="bft-count">{pending.length}</span>
        ) : null}
        <Dropdown
          ariaLabel={t.requestsFilter}
          className="bft-requests-filter"
          items={[
            ...swarmRequestStatuses.map((id) => ({ id, label: t.requestStatuses[id] })),
            { id: allStatuses, label: t.requestsAll },
          ]}
          onChange={setFilter}
          size="sm"
          value={filter}
          width="content"
          contentAlign="end"
        />
      </div>
      {approved ? (
        <output className="bft-quiet-row bft-requests-notice">
          <p className="bft-quiet bft-quiet-inline">
            {t.approved(approved.project.name)}
          </p>
          <OpenSwarm org={org} project={approved.project.id} />
        </output>
      ) : null}
      {list.requests && list.requests.length > 0 ? (
        <div className="bft-panel-scroll bft-requests-scroll">
          <table className="bft-table bft-requests">
            <thead>
              <tr>
                <th scope="col">{t.columnRequest}</th>
                <th className="bft-col-person" scope="col">
                  {t.columnRequester}
                </th>
                <th className="bft-col-person bft-col-lead" scope="col">
                  {t.columnLead}
                </th>
                <th className="bft-col-refreshed" scope="col">
                  {t.columnRequested}
                </th>
                <th className="bft-col-request-status" scope="col">
                  {t.columnStatus}
                </th>
                <th className="bft-col-request-actions" scope="col">
                  <span className="bft-sr-only">{t.columnDecision}</span>
                </th>
              </tr>
            </thead>
            <tbody>
              {list.requests.map((request) => (
                <tr key={request.id}>
                  <td>
                    <RequestName request={request} />
                  </td>
                  <td className="bft-col-person">
                    <Person person={request.requester} />
                  </td>
                  <td className="bft-col-person bft-col-lead">
                    <Person person={request.lead} />
                  </td>
                  <td className="bft-col-refreshed">
                    <Requested at={request.created_at} />
                  </td>
                  <td className="bft-col-request-status">
                    <RequestStatus request={request} />
                  </td>
                  <td className="bft-col-request-actions">
                    {request.status === "pending" ? (
                      <span className="bft-row-actions">
                        <button
                          aria-label={t.rejectFor(request.name)}
                          className="bft-btn bft-btn-sm"
                          onClick={() => setRejecting(request)}
                          type="button"
                        >
                          {t.reject}
                        </button>
                        <button
                          aria-label={t.approveFor(request.name)}
                          className="bft-btn bft-btn-sm"
                          onClick={() => setApproving(request)}
                          type="button"
                        >
                          {t.approve}
                        </button>
                      </span>
                    ) : request.status === "approved" && request.created_project_id ? (
                      <OpenSwarm org={org} project={request.created_project_id} />
                    ) : null}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
          <MoreRows list={list} />
        </div>
      ) : (
        <ListState
          empty={status === "pending" ? t.requestsPendingEmpty : t.requestsEmpty}
          list={list}
        />
      )}
      {approving ? (
        <ApproveDialog
          onClose={() => setApproving(null)}
          onDone={(approval) => {
            setApproving(null);
            setApproved(approval);
            list.fetchPage(null);
            onApproved();
          }}
          onFailed={settle}
          org={org}
          request={approving}
        />
      ) : null}
      {rejecting ? (
        <RejectDialog
          onClose={() => setRejecting(null)}
          onDone={(request) => {
            setRejecting(null);
            if (status === "pending") list.fetchPage(null);
            else list.replace(request);
          }}
          onFailed={settle}
          org={org}
          request={rejecting}
        />
      ) : null}
    </section>
  );
}

function ApproveDialog({
  org,
  request,
  onDone,
  onFailed,
  onClose,
}: {
  org: string;
  request: BftSwarmRequest;
  onDone: (approval: BftSwarmRequestApproval) => void;
  onFailed: (error: unknown) => void;
  onClose: () => void;
}) {
  const api = useApi();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string>();
  const approve = () => {
    setBusy(true);
    setError(undefined);
    api.approveSwarmRequest(org, request.id).then(onDone, (caught: unknown) => {
      setBusy(false);
      setError(requestErrorMessage(caught));
      onFailed(caught);
    });
  };
  return (
    <ConfirmDialog
      busy={busy}
      confirmLabel={t.approveConfirm}
      description={t.approveBody(request.name, personName(request.lead))}
      error={error}
      onClose={() => {
        if (!busy) onClose();
      }}
      onConfirm={approve}
      title={t.approveTitle(request.name)}
    />
  );
}

function RejectDialog({
  org,
  request,
  onDone,
  onFailed,
  onClose,
}: {
  org: string;
  request: BftSwarmRequest;
  onDone: (request: BftSwarmRequest) => void;
  onFailed: (error: unknown) => void;
  onClose: () => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [note, setNote] = useState("");
  const submit = () =>
    write.run(
      () =>
        api
          .rejectSwarmRequest(org, request.id, note.trim() || undefined)
          .catch((caught: unknown) => {
            onFailed(caught);
            throw caught;
          }),
      onDone
    );
  return (
    <FormDialog
      description={t.rejectBody(request.name)}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={submit}
      submitLabel={t.reject}
      title={t.rejectTitle}
      write={{ ...write, error: requestError(write) }}
    >
      <TextAreaField
        disabled={write.busy}
        label={t.rejectNoteLabel}
        onChange={setNote}
        rows={3}
        value={note}
      />
    </FormDialog>
  );
}

/**
 * The caller's own Agent Swarm requests, newest first, each pending one
 * cancellable. Shown once there is any; `refresh` changes after a new one.
 */
export function MySwarmRequests({ org, refresh }: { org: string; refresh: number }) {
  const api = useApi();
  const list = useSwarmRequests(org, undefined);
  const [cancelling, setCancelling] = useState<BftSwarmRequest | null>(null);
  const write = useWrite();
  const { fetchPage } = list;
  const first = useRef(true);

  useEffect(() => {
    if (first.current) {
      first.current = false;
      return;
    }
    fetchPage(null);
  }, [refresh, fetchPage]);

  if (!list.requests || list.requests.length === 0) {
    return list.failed && !list.requests ? (
      <section className="bft-panel bft-requests-panel">
        <div className="bft-panel-header">
          <h2>{t.myRequestsTitle}</h2>
        </div>
        <ListState empty={t.requestsEmpty} list={list} />
      </section>
    ) : null;
  }

  return (
    <section
      aria-labelledby="bft-my-requests-title"
      className="bft-panel bft-panel-table bft-requests-panel"
    >
      <div className="bft-panel-header">
        <h2 id="bft-my-requests-title">{t.myRequestsTitle}</h2>
      </div>
      <div className="bft-panel-scroll bft-requests-scroll">
        <table className="bft-table bft-requests">
          <thead>
            <tr>
              <th scope="col">{t.columnRequest}</th>
              <th className="bft-col-refreshed" scope="col">
                {t.columnRequested}
              </th>
              <th
                className="bft-col-request-status bft-col-request-status-wide"
                scope="col"
              >
                {t.columnStatus}
              </th>
              <th className="bft-col-request-actions" scope="col">
                <span className="bft-sr-only">{t.columnDecision}</span>
              </th>
            </tr>
          </thead>
          <tbody>
            {list.requests.map((request) => (
              <tr key={request.id}>
                <td>
                  <RequestName request={request} />
                </td>
                <td className="bft-col-refreshed">
                  <Requested at={request.created_at} />
                </td>
                <td className="bft-col-request-status bft-col-request-status-wide">
                  <RequestStatus request={request} />
                </td>
                <td className="bft-col-request-actions">
                  {request.status === "pending" ? (
                    <span className="bft-row-actions">
                      <button
                        aria-label={t.cancelRequestFor(request.name)}
                        className="bft-btn bft-btn-sm"
                        onClick={() => {
                          write.reset();
                          setCancelling(request);
                        }}
                        type="button"
                      >
                        {t.cancelRequest}
                      </button>
                    </span>
                  ) : request.status === "approved" && request.created_project_id ? (
                    <OpenSwarm org={org} project={request.created_project_id} />
                  ) : null}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
        <MoreRows list={list} />
      </div>
      {cancelling ? (
        <ConfirmDialog
          busy={write.busy}
          cancelLabel={t.keepRequest}
          confirmLabel={t.cancelRequest}
          description={t.cancelRequestBody(cancelling.name)}
          destructive
          error={requestError(write)}
          onClose={() => {
            if (!write.busy) setCancelling(null);
          }}
          onConfirm={() =>
            write.run(
              () =>
                api.cancelSwarmRequest(org, cancelling.id).catch((caught: unknown) => {
                  if (
                    caught instanceof BftApiError &&
                    caught.code === "request_not_pending"
                  ) {
                    fetchPage(null);
                  }
                  throw caught;
                }),
              (request) => {
                setCancelling(null);
                list.replace(request);
              }
            )
          }
          title={t.cancelRequestTitle(cancelling.name)}
        />
      ) : null}
    </section>
  );
}

/** Ask an owner for a new Agent Swarm: its name and, optionally, why. */
export function RequestSwarmDialog({
  org,
  onClose,
  onSent,
}: {
  org: string;
  onClose: () => void;
  onSent: (request: BftSwarmRequest) => void;
}) {
  const api = useApi();
  const write = useWrite();
  const [name, setName] = useState("");
  const [reason, setReason] = useState("");
  const [nameMissing, setNameMissing] = useState(false);

  const submit = () => {
    if (!name.trim()) {
      setNameMissing(true);
      return;
    }
    setNameMissing(false);
    write.run(
      () =>
        api.requestSwarm(org, {
          name: name.trim(),
          ...(reason.trim() ? { reason: reason.trim() } : {}),
        }),
      onSent
    );
  };

  return (
    <FormDialog
      description={t.requestBody}
      onClose={() => {
        if (!write.busy) onClose();
      }}
      onSubmit={submit}
      submitLabel={t.requestConfirm}
      title={t.requestTitle}
      write={{
        ...write,
        error:
          write.fields.name || write.fields.reason ? undefined : requestError(write),
      }}
    >
      <TextField
        disabled={write.busy}
        error={nameMissing ? t.nameRequired : write.fields.name}
        label={t.nameLabel}
        onChange={setName}
        placeholder={t.namePlaceholder}
        value={name}
      />
      <TextAreaField
        disabled={write.busy}
        hint={write.fields.reason ?? t.requestReasonHint}
        label={t.requestReasonLabel}
        onChange={setReason}
        rows={3}
        value={reason}
      />
    </FormDialog>
  );
}
