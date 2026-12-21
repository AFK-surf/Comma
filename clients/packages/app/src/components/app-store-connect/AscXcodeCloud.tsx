// Xcode Cloud: did the last build pass, why did it fail, run it again. The newest run stands first with its answer,
// its reasons when it failed and the step after; older runs open the same way below; a workflow starts a build on a
// branch or tag the person picks.
import { useCall } from "@comma/core-client";
import type {
  AscGitReference,
  AscXcodeCloud,
  AscXcodeCloudBuild,
  AscXcodeCloudRun,
} from "@comma/core/contract";
import { formatDate } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { Collapse, CollapseContent } from "@comma/ui/components/collapse";
import { Dialog } from "@comma/ui/components/dialog";
import { Dropdown } from "@comma/ui/components/dropdown";
import {
  BranchIcon,
  ChevronRightSmallIcon,
  CircleCheckFilledIcon,
  CircleMinusIcon,
  CircleXFilledIcon,
  CloudIcon,
  FileIcon,
  HistoryIcon,
  LoaderIcon,
  PlayIcon,
  ReloadIcon,
  TagLabelIcon,
} from "@comma/ui/components/icons";
import { TitleSwap } from "@comma/ui/components/title-swap";
import { toast } from "@comma/ui/components/toast";
import { cx } from "@comma/ui/components/utils";
import { useCallback, useContext, useEffect, useRef, useState } from "react";
import { openUrlInExternalBrowser } from "../chat/thread/inline/linkActions";
import {
  AscAgentButton,
  AscAppNameContext,
  AscCard,
  AscCenteredLoading,
  AscConfirmSubject,
  AscEmpty,
  AscRow,
  AscSection,
  AscSurface,
  AscTag,
  AscTags,
  AscTextAction,
  AscWell,
  ascAgentPrompt,
  ascPressRow,
} from "./AscKit";

type Run = AscXcodeCloudRun;
type Workflow = AscXcodeCloud["workflows"][number];
type Messages = ReturnType<typeof useCommaMessages>;

/** Where a run stands: waiting, running, or how it ended. */
type Phase = "pending" | "running" | "succeeded" | "failed" | "canceled" | "other";

const phaseOf = (run: Run): Phase => {
  if (run.execution_progress === "PENDING") return "pending";
  if (run.execution_progress === "RUNNING") return "running";
  switch (run.completion_status) {
    case "SUCCEEDED":
      return "succeeded";
    case "FAILED":
    case "ERRORED":
      return "failed";
    case "CANCELED":
    case "SKIPPED":
      return "canceled";
    default:
      return "other";
  }
};

const underWay = (run: Run) => {
  const phase = phaseOf(run);
  return phase === "pending" || phase === "running";
};

function phaseTitle(run: Run, m: Messages) {
  switch (phaseOf(run)) {
    case "pending":
      return m.asc_xc_phase_pending();
    case "running":
      return m.asc_xc_phase_running();
    case "succeeded":
      return m.asc_xc_phase_succeeded();
    case "failed":
      return run.completion_status === "ERRORED"
        ? m.asc_xc_phase_errored()
        : m.asc_xc_phase_failed();
    case "canceled":
      return run.completion_status === "SKIPPED"
        ? m.asc_xc_phase_skipped()
        : m.asc_xc_phase_canceled();
    default:
      return m.asc_xc_phase_other();
  }
}

/** A run's mark: a green tick when it passed, a red cross when it failed, a turning ring while it waits or runs. */
function PhaseMark({ run, large }: { run: Run; large?: boolean }) {
  const phase = phaseOf(run);
  const size = large ? "size-5" : "size-4";
  if (phase === "pending" || phase === "running")
    return (
      <LoaderIcon
        aria-hidden
        className={cx(size, "text-fg-quaternary motion-safe:animate-spin")}
      />
    );
  if (phase === "succeeded")
    return (
      <CircleCheckFilledIcon
        aria-hidden
        className={cx(size, "text-fg-success-primary")}
      />
    );
  if (phase === "failed")
    return (
      <CircleXFilledIcon aria-hidden className={cx(size, "text-fg-error-primary")} />
    );
  return <CircleMinusIcon aria-hidden className={cx(size, "text-fg-quaternary")} />;
}

/** How long a run took. */
function took(run: Run, m: Messages) {
  if (!run.started_date || !run.finished_date) return undefined;
  const minutes = Math.round(
    (Date.parse(run.finished_date) - Date.parse(run.started_date)) / 60_000
  );
  if (!Number.isFinite(minutes) || minutes < 0) return undefined;
  if (minutes < 1) return m.asc_xc_took_under_minute();
  if (minutes < 60) return m.asc_xc_took_minutes({ minutes });
  return m.asc_xc_took_hours({
    hours: Math.floor(minutes / 60),
    minutes: minutes % 60,
  });
}

/** What App Store Connect counted wrong in a run, worst first; nothing when it counted nothing. */
function countsOf(run: Run, m: Messages) {
  const counts = run.issue_counts ?? {};
  return [
    { count: counts.errors ?? 0, text: m.asc_xc_errors, error: true },
    { count: counts.testFailures ?? 0, text: m.asc_xc_test_failures, error: true },
    { count: counts.warnings ?? 0, text: m.asc_xc_warnings, error: false },
    {
      count: counts.analyzerWarnings ?? 0,
      text: m.asc_xc_analyzer_warnings,
      error: false,
    },
  ]
    .filter((issue) => issue.count > 0)
    .map((issue) => ({ error: issue.error, text: issue.text({ count: issue.count }) }));
}

function Counts({ run }: { run: Run }) {
  const messages = useCommaMessages();
  const counts = countsOf(run, messages);
  if (!counts.length) return null;
  return (
    <AscTags className="tabular-nums">
      {counts.map((count) => (
        <AscTag key={count.text} tone={count.error ? "error" : "neutral"}>
          {count.text}
        </AscTag>
      ))}
    </AscTags>
  );
}

/**
 * A run's workflow, branch or tag, number, time and length, each set apart by its own mark (the branch a tag in
 * code type, the time and length behind their icons), wrapping as the sidebar narrows.
 */
function RunFacts({
  run,
  withWorkflow,
  withDuration = true,
  dayOnly = false,
}: {
  run: Run;
  withWorkflow: boolean;
  /** Off where the row already shows how long it took at its end. */
  withDuration?: boolean;
  /** The day only, without the time, where a row is short of room. */
  dayOnly?: boolean;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const when = run.finished_date ?? run.started_date ?? run.created_date;
  const duration = took(run, messages);
  const RefIcon = run.git_reference_kind === "TAG" ? TagLabelIcon : BranchIcon;
  return (
    <span className="flex min-w-0 flex-wrap items-center gap-x-md gap-y-xs text-xs text-tertiary tabular-nums">
      {withWorkflow && run.workflow_name ? (
        <span className="font-medium text-secondary">{run.workflow_name}</span>
      ) : null}
      {run.git_reference ? (
        <AscTag className="max-w-48 font-normal">
          <RefIcon aria-hidden className="size-3 shrink-0 text-quaternary" />
          <span className="truncate font-mono">{run.git_reference}</span>
        </AscTag>
      ) : null}
      {run.number !== null ? (
        <span className="text-secondary">
          {messages.asc_xc_run({ number: run.number })}
        </span>
      ) : null}
      {when ? (
        <span>
          {formatDate(
            new Date(when),
            locale,
            dayOnly
              ? { month: "short", day: "numeric" }
              : { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" }
          )}
        </span>
      ) : null}
      {duration && withDuration ? (
        <span className="flex items-center gap-xxs">
          <HistoryIcon aria-hidden className="size-3 text-quaternary" />
          {duration}
        </span>
      ) : null}
    </span>
  );
}

/** The commit a run built: its message, and its short hash that opens it where the code lives. */
function Commit({ run }: { run: Run }) {
  const messages = useCommaMessages();
  const commit = run.source_commit;
  if (!commit?.message && !commit?.sha) return null;
  const sha = commit.sha?.slice(0, 7);
  return (
    <span className="flex min-w-0 items-center gap-sm text-xs">
      {commit.message ? (
        <span className="min-w-0 truncate text-secondary">
          {commit.message.split("\n")[0]}
        </span>
      ) : null}
      {sha ? (
        commit.html_url ? (
          <button
            aria-label={messages.asc_xc_open_commit({ sha })}
            className="comma-asc-tag shrink-0 rounded-xs px-xs font-mono text-tertiary outline-none hover:text-primary focus-visible:shadow-focus-gray"
            onClick={(event) => {
              event.stopPropagation();
              void openUrlInExternalBrowser(commit.html_url!);
            }}
            type="button"
          >
            {sha}
          </button>
        ) : (
          <span className="comma-asc-tag shrink-0 rounded-xs px-xs font-mono text-tertiary">
            {sha}
          </span>
        )
      ) : null}
      {commit.author ? (
        <span className="shrink-0 text-tertiary">{commit.author}</span>
      ) : null}
    </span>
  );
}

type Details =
  | { status: "loading" }
  | { status: "ready"; data: AscXcodeCloudBuild }
  | { status: "error" };

/**
 * Reads runs in detail when asked, once each while the view shows: a run that ended does not change, so opening it
 * again shows what was read.
 */
function useBuildDetails(workspace: string) {
  const call = useCall();
  const [details, setDetails] = useState<Record<string, Details>>({});
  const asked = useRef(new Set<string>());
  const read = useCallback(
    (build: string, again = false) => {
      if (asked.current.has(build) && !again) return;
      asked.current.add(build);
      setDetails((was) => ({ ...was, [build]: { status: "loading" } }));
      call("asc.xcodeCloud.build", { workspace, build }).then(
        (data) => setDetails((was) => ({ ...was, [build]: { status: "ready", data } })),
        () => setDetails((was) => ({ ...was, [build]: { status: "error" } }))
      );
    },
    [call, workspace]
  );
  return { details, read };
}

/** The first few things that broke, across the run's actions; the rest counted. */
const SHOWN_REASONS = 5;

/** `Comma/Voice/VoiceInput.swift` at line 57, as `VoiceInput.swift:57`. */
const place = (path: string | null, line: number | null) =>
  path ? `${path.split("/").at(-1)}${line ? `:${line}` : ""}` : null;

/** Why a run failed: its errors and failed tests, each with the action it broke in and where in the code. */
function Reasons({
  details,
  onRetry,
}: {
  details: Details | undefined;
  onRetry: () => void;
}) {
  const messages = useCommaMessages();
  if (!details || details.status === "loading")
    return (
      <AscCenteredLoading
        className="min-h-16"
        label={messages.asc_xc_reasons_loading()}
      />
    );
  if (details.status === "error")
    return (
      <AscWell className="flex min-h-16 flex-col items-center justify-center gap-xs p-md text-sm text-tertiary">
        <span>{messages.asc_xc_reasons_failed()}</span>
        <AscTextAction className="text-secondary" onPress={onRetry}>
          {messages.asc_retry()}
        </AscTextAction>
      </AscWell>
    );
  const reasons = details.data.actions.flatMap((action) => [
    ...action.issues
      .filter((issue) => issue.issue_type === "ERROR")
      .map((issue) => ({
        id: issue.id,
        action: action.name,
        title: issue.message ?? messages.asc_xc_unnamed(),
        detail: null as string | null,
        where: place(issue.file_path, issue.line_number),
      })),
    ...action.test_results
      .filter((test) => test.status === "FAILURE" || test.status === "MIXED")
      .map((test) => ({
        id: test.id,
        action: action.name,
        title: [test.class_name, test.name].filter(Boolean).join("."),
        detail: test.message,
        where: place(test.file_path, test.line_number),
      })),
  ]);
  if (!reasons.length)
    return (
      <p className="m-0 text-sm text-tertiary">{messages.asc_xc_reasons_none()}</p>
    );
  const more = reasons.length - SHOWN_REASONS;
  return (
    <div className="flex flex-col gap-sm">
      <ol className="comma-asc-well comma-asc-group m-0 flex list-none flex-col p-0 [--comma-asc-divider-inset:var(--spacing-md)]">
        {reasons.slice(0, SHOWN_REASONS).map((reason) => (
          <li key={reason.id} className="flex min-w-0 flex-col gap-xs px-md py-sm">
            <span className="text-sm text-primary [overflow-wrap:anywhere]">
              {reason.title}
            </span>
            {reason.detail ? (
              <span className="line-clamp-2 text-xs text-secondary [overflow-wrap:anywhere]">
                {reason.detail}
              </span>
            ) : null}
            <span className="flex min-w-0 flex-wrap items-center gap-x-md gap-y-xxs text-xs text-tertiary">
              {reason.action ? <span>{reason.action}</span> : null}
              {reason.where ? (
                <span className="flex min-w-0 items-center gap-xxs">
                  <FileIcon aria-hidden className="size-3 shrink-0 text-quaternary" />
                  <span className="truncate font-mono">{reason.where}</span>
                </span>
              ) : null}
            </span>
          </li>
        ))}
      </ol>
      {more > 0 ? (
        <span className="text-xs text-tertiary">
          {messages.asc_xc_reasons_more({ count: more })}
        </span>
      ) : null}
    </div>
  );
}

/** What can be done with a run: run it again once it ended; while it runs, where to stop it. */
function RunNext({
  run,
  busy,
  primary,
  onRerun,
}: {
  run: Run;
  busy: boolean;
  primary: boolean;
  onRerun: () => void;
}) {
  const messages = useCommaMessages();
  const appName = useContext(AscAppNameContext);
  if (underWay(run))
    return (
      <p className="m-0 text-xs text-tertiary">{messages.asc_xc_cancel_elsewhere()}</p>
    );
  if (run.id.startsWith("pending-")) return null;
  return (
    <div className="flex flex-wrap-reverse items-center gap-sm">
      <Button
        hierarchy={primary ? "primary-gray" : "secondary-gray"}
        iconLeading={<ReloadIcon />}
        isDisabled={busy}
        onPress={onRerun}
        size="medium"
      >
        {messages.asc_xc_rerun()}
      </Button>
      {phaseOf(run) === "failed" ? (
        <AscAgentButton
          prompt={ascAgentPrompt(messages, {
            app: appName,
            view: messages.asc_view_xcode_cloud(),
            issue: `${run.workflow_name ?? messages.asc_xc_unnamed()} #${run.number ?? ""}: ${phaseTitle(run, messages)}`,
          })}
          className="text-secondary"
        />
      ) : null}
    </div>
  );
}

type Ask =
  | { kind: "rerun"; run: Run; workflow: Workflow | undefined }
  | { kind: "start"; workflow: Workflow };

export function AscXcodeCloudView({
  data,
  workspace,
  acting,
}: {
  data: AscXcodeCloud;
  workspace: string;
  /** A change under way from this view (`asc.act`), from the view's read. */
  acting?: string | null | undefined;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const [open, setOpen] = useState<string | null>(null);
  const [ask, setAsk] = useState<Ask | null>(null);
  const [clean, setClean] = useState(false);
  const [ref, setRef] = useState("");
  const { details, read } = useBuildDetails(workspace);
  const busy = Boolean(acting);
  const runs = data.build_runs.toSorted(
    (a, b) => (b.number ?? Infinity) - (a.number ?? Infinity)
  );
  const latest = runs[0];
  const latestFailed = latest && phaseOf(latest) === "failed" ? latest.id : null;
  useEffect(() => {
    if (latestFailed) read(latestFailed);
  }, [latestFailed, read]);
  if (!data.configured)
    return (
      <AscEmpty
        body={messages.asc_xc_empty_body()}
        icon={<CloudIcon className="size-6" />}
        title={messages.asc_xc_empty_title()}
      />
    );
  const earlier = runs.slice(1, 9);
  const refs = (data.git_references ?? []).filter(
    (r): r is AscGitReference & { name: string } => Boolean(r.name)
  );
  const workflowOf = (run: Run) => data.workflows.find((w) => w.id === run.workflow_id);
  // A run the person just started takes the top, and the one before slides into the list; a read moves nothing.
  const moving = busy || Boolean(latest?.id.startsWith("pending-"));

  const askRerun = (run: Run) => {
    const workflow = workflowOf(run);
    setClean(workflow?.clean ?? false);
    setAsk({ kind: "rerun", run, workflow });
  };
  const askStart = (workflow: Workflow) => {
    setClean(workflow.clean ?? false);
    setRef(refs[0]?.id ?? "");
    setAsk({ kind: "start", workflow });
  };
  const confirm = () => {
    if (!ask) return;
    const body =
      ask.kind === "rerun"
        ? { action: "rerun", build_run_id: ask.run.id, clean }
        : {
            action: "start",
            workflow_id: ask.workflow.id,
            ...(ref ? { git_reference_id: ref } : {}),
            clean,
          };
    setAsk(null);
    void call("asc.act", { workspace, view: "xcode-cloud", op: "builds", body }).then(
      () => toast.success(messages.asc_xc_started()),
      () => toast.error(messages.asc_action_reverted())
    );
  };
  const toggle = (run: Run) => {
    const next = open === run.id ? null : run.id;
    setOpen(next);
    if (next && phaseOf(run) === "failed") read(run.id);
  };

  const dialogTitle =
    ask?.kind === "rerun"
      ? messages.asc_xc_rerun_title()
      : ask
        ? messages.asc_xc_start_title()
        : "";
  const dialogSubject =
    ask?.kind === "rerun"
      ? {
          label: messages.asc_subject_build(),
          value: `#${ask.run.number ?? ""}`,
          detail: ask.run.workflow_name ?? undefined,
        }
      : ask
        ? { label: messages.asc_subject_workflow(), value: ask.workflow.name ?? "" }
        : null;
  const dialogBody =
    ask?.kind === "rerun"
      ? ask.run.git_reference
        ? messages.asc_xc_rerun_desc_ref({
            workflow: ask.run.workflow_name ?? "",
            ref: ask.run.git_reference,
          })
        : messages.asc_xc_rerun_desc({ workflow: ask.run.workflow_name ?? "" })
      : messages.asc_xc_start_desc();

  return (
    <div className="flex flex-col gap-3xl">
      {latest ? (
        <AscSection title={messages.asc_xc_latest()}>
          <AscSurface className="flex flex-col gap-lg" hero>
            <div className="flex min-w-0 flex-col gap-sm">
              <div className="flex items-center gap-sm">
                <PhaseMark large run={latest} />
                <TitleSwap
                  aria-live="polite"
                  className="min-w-0 text-md font-semibold text-primary"
                  identity="latest"
                  text={phaseTitle(latest, messages)}
                />
              </div>
              <RunFacts run={latest} withWorkflow />
              <Commit run={latest} />
            </div>
            <Counts run={latest} />
            {latestFailed ? (
              <Reasons
                details={details[latestFailed]}
                onRetry={() => read(latestFailed, true)}
              />
            ) : null}
            <RunNext
              busy={busy}
              onRerun={() => askRerun(latest)}
              primary={phaseOf(latest) === "failed"}
              run={latest}
            />
          </AscSurface>
        </AscSection>
      ) : null}

      {earlier.length ? (
        <AscSection title={messages.asc_xc_earlier()}>
          <div className="comma-asc-card comma-asc-group flex flex-col overflow-hidden [--comma-asc-divider-inset:calc(var(--spacing-lg)*2+var(--spacing-xl))]">
            {earlier.map((run) => {
              const expanded = open === run.id;
              const failed = phaseOf(run) === "failed";
              // A run that passed says so by its tick and shows how long it took at its end; any other says how it
              // ended there instead. Both sit on the row's centre line, beside its chevron.
              const passed = phaseOf(run) === "succeeded";
              const duration = passed ? took(run, messages) : undefined;
              return (
                <Collapse
                  key={run.id}
                  className={cx(moving && "comma-asc-drop-in")}
                  open={expanded}
                >
                  <div>
                    <button
                      aria-expanded={expanded}
                      className={cx(ascPressRow, "items-center")}
                      data-run-row={run.id}
                      onClick={() => toggle(run)}
                      type="button"
                    >
                      <span className="flex shrink-0 items-center">
                        <PhaseMark run={run} />
                      </span>
                      <span className="flex min-w-0 flex-1 flex-col gap-xs">
                        <span className="truncate text-sm font-medium text-primary">
                          {run.workflow_name ?? messages.asc_xc_unnamed()}
                        </span>
                        <RunFacts
                          dayOnly
                          run={run}
                          withDuration={false}
                          withWorkflow={false}
                        />
                      </span>
                      <span className="flex shrink-0 items-center gap-sm">
                        {duration ? (
                          <span className="flex items-center gap-xxs text-xs text-tertiary tabular-nums">
                            <span className="sr-only">{phaseTitle(run, messages)}</span>
                            <HistoryIcon
                              aria-hidden
                              className="size-3 text-quaternary"
                            />
                            {duration}
                          </span>
                        ) : (
                          <span
                            className={cx(
                              "text-xs",
                              failed ? "text-utility-error-700" : "text-tertiary"
                            )}
                          >
                            {phaseTitle(run, messages)}
                          </span>
                        )}
                        <ChevronRightSmallIcon className="comma-asc-disclosure size-4 text-quaternary" />
                      </span>
                    </button>
                    <CollapseContent>
                      <div className="flex flex-col gap-md pb-lg pl-[calc(var(--spacing-lg)*2+var(--spacing-xl))] pr-lg">
                        <Commit run={run} />
                        <Counts run={run} />
                        {failed ? (
                          <Reasons
                            details={details[run.id]}
                            onRetry={() => read(run.id, true)}
                          />
                        ) : null}
                        <RunNext
                          busy={busy}
                          onRerun={() => askRerun(run)}
                          primary={false}
                          run={run}
                        />
                      </div>
                    </CollapseContent>
                  </div>
                </Collapse>
              );
            })}
          </div>
        </AscSection>
      ) : null}

      {data.workflows.length ? (
        <AscSection title={messages.asc_xc_workflows()}>
          {!runs.length ? (
            <p className="m-0 px-lg text-sm text-tertiary">
              {messages.asc_xc_no_runs()}
            </p>
          ) : null}
          <AscCard>
            {data.workflows.map((workflow) => (
              <AscRow
                key={workflow.id}
                subtitle={workflow.description || undefined}
                title={
                  <span className={workflow.is_enabled ? undefined : "text-tertiary"}>
                    {workflow.name ?? messages.asc_xc_unnamed()}
                  </span>
                }
                trailing={
                  workflow.is_enabled ? (
                    <Button
                      className="-my-xs"
                      hierarchy="secondary-gray"
                      iconLeading={<PlayIcon />}
                      isDisabled={busy}
                      onPress={() => askStart(workflow)}
                      size="small"
                    >
                      {messages.asc_xc_start()}
                    </Button>
                  ) : (
                    <AscTag>{messages.asc_xc_disabled()}</AscTag>
                  )
                }
              />
            ))}
          </AscCard>
        </AscSection>
      ) : null}

      {ask ? (
        <Dialog
          actions={[
            {
              label: messages.asc_cancel(),
              hierarchy: "secondary-gray",
              keycap: false,
              onPress: () => setAsk(null),
            },
            {
              label:
                ask.kind === "rerun"
                  ? messages.asc_xc_rerun()
                  : messages.asc_xc_start(),
              hierarchy: "primary-gray",
              keycap: false,
              disabled: ask.kind === "start" && refs.length > 0 && !ref,
              onPress: confirm,
            },
          ]}
          description={dialogBody}
          isOpen
          onOpenChange={(isOpen) => {
            if (!isOpen) setAsk(null);
          }}
          title={dialogTitle}
        >
          <div className="flex flex-col gap-lg">
            {dialogSubject ? <AscConfirmSubject {...dialogSubject} /> : null}
            {ask.kind === "start" && refs.length ? (
              <Dropdown
                items={refs.map((r) => ({
                  id: r.id,
                  label: r.name,
                  subtitle:
                    r.kind === "TAG" ? messages.asc_xc_tag() : messages.asc_xc_branch(),
                }))}
                label={messages.asc_xc_ref()}
                onChange={setRef}
                size="sm"
                value={ref}
              />
            ) : null}
            <Checkbox
              checked={clean}
              hint={messages.asc_xc_clean_hint()}
              label={messages.asc_xc_clean()}
              onChange={(event) => setClean(event.target.checked)}
              size="sm"
            />
          </div>
        </Dialog>
      ) : null}
    </div>
  );
}
