import { useCommaMessages } from "@comma/i18n/react";
import { PROACTIVE_IMAGE_EXTENSIONS } from "@comma/native-bridge";
import {
  LocalCliConsentDialog,
  ProactiveDraftPreview,
  type LocalCliRuntime,
  type ProactiveDraftAction,
  type ProactiveDraftContent,
  type ProactiveDraftPreviewState,
  type ProactiveDraftTaskTarget,
} from "@comma/ui/components/proactivity";
import { useEffect, useMemo, useRef, useState } from "react";
import { PreviewMessage, PreviewNotice } from "../file-preview/FilePreviewChrome";
import {
  detectBlockedExternalResources,
  SandboxedHtmlFrame,
} from "../file-preview/HtmlFilePreview";
import {
  isStaleScopeError,
  localRunFailureLine,
  localRunFailureOf,
  useLocalRun,
  type LocalRun,
  type LocalRunBridge,
  type LocalRunFailure,
} from "./useLocalRun";

/** The draft Main holds for this window (`proactivity.activePreview`'s `preview`). */
export type ProactivePreviewDraft = ProactiveDraftContent & {
  draftId: string;
  draftRev: number;
  mailKey: string;
  intentEpoch: string;
};

/** `proactivity.activePreview`: the memory-only preview Main holds for this window. */
export interface ProactivePreviewWindowState {
  status: "none" | "loading" | "open" | "error";
  workspaceId?: string | undefined;
  /** The draft the state is about, loading and failed states too. */
  draftId?: string | undefined;
  draftRev?: number | undefined;
  preview?: ProactivePreviewDraft | undefined;
  errorCode?: string | undefined;
  retryable?: boolean | undefined;
}

type Ok = { ok: boolean; errorCode?: string | undefined };

/**
 * What this window asks Main for: the `proactivity.*` capabilities the preview window's
 * role may call (`proactivity.proposals`), with their inputs as the bridge takes them, and
 * the local run snapshot and commands every window shares (`LocalRunBridge`).
 * `nativeProactivePreviewBridge` adapts `getNativeBridge()` to it.
 */
export interface ProactivePreviewBridge extends LocalRunBridge {
  /**
   * Main's replay-last state for this window: subscribing hands over the current state, and a
   * live change wins over the answer to an older read. The window reads it no other way.
   */
  activePreview: {
    subscribe(listener: (state: ProactivePreviewWindowState) => void): () => void;
  };
  previewDraft(input: {
    workspaceId: string;
    draftId: string;
    draftRev?: number | undefined;
  }): Promise<Ok>;
  saveDraftLocal(input: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
    suggestedFileName: string;
    burnAfterSave: boolean;
  }): Promise<Ok & { savedPath?: string | undefined; canceled?: boolean | undefined }>;
  discardDraft(input: {
    workspaceId: string;
    draftId: string;
    draftRev: number;
  }): Promise<{
    ok: boolean;
  }>;
  /** Makes the Task in the cloud sandbox; a run on this Mac is Main's own step (`runOnThisMac`). */
  applyProposal(input: {
    workspaceId: string;
    mailKey: string;
    lane: "R";
    draftId: string;
    draftRev: number;
    intentEpoch: string;
    target: { kind: "sandbox" };
  }): Promise<Ok & { taskId?: string | undefined }>;
  openExternalSource(input: { url: string }): Promise<{ ok: boolean }>;
}

/**
 * Main refused a call for a workspace or Mac that is not the current one any more (the app
 * moved on since the window opened): said once, never asked or tried again.
 */
function outOfScope(errorCode: string | undefined) {
  return errorCode === "stale_workspace" || errorCode === "device_mismatch";
}

/** What is on its way: one of the draft's actions, or reading it again after a refusal. */
export type ProactivePreviewBusy = ProactiveDraftAction | "retry";

/** What the window draws for the state Main reports. */
export function previewViewState(
  state: ProactivePreviewWindowState,
  busy: ProactivePreviewBusy | undefined,
  actionError?: string
): ProactiveDraftPreviewState {
  if (state.status === "open" && state.preview)
    return {
      status: "open",
      draft: state.preview,
      busy: busy === "retry" ? undefined : busy,
      actionError,
    };
  if (state.status === "loading") return { status: "loading" };
  if (state.status === "error" && state.errorCode === "permission_unverifiable")
    return { status: "permission-unverifiable", retrying: busy === "retry" };
  return { status: "unavailable" };
}

/**
 * Which draft a state is about, and in which of its states. The window is reused from one
 * draft to the next, so everything it holds for one (an action on its way, a failure line)
 * starts afresh when this changes.
 */
export function previewIdentity(state: ProactivePreviewWindowState): string {
  const draftId = state.preview?.draftId ?? state.draftId ?? "";
  const draftRev = state.preview?.draftRev ?? state.draftRev ?? "";
  return `${state.workspaceId ?? ""}|${draftId}|${draftRev}|${state.status}`;
}

/**
 * The memory-only PRD preview window (`/proactive-preview`, role `proactive-preview-window`):
 * the draft Main holds, its actions, and where its Task runs: the cloud sandbox, or a coding
 * tool on this Mac as Main's local run snapshot has it, with the run sheet Main opens for
 * this draft. Every action goes to Main; this window keeps no draft of its own beyond what
 * it draws, and saves nothing.
 */
export function ProactivePreviewWindowApp({
  bridge,
}: {
  bridge: ProactivePreviewBridge;
}) {
  const [state, setState] = useState<ProactivePreviewWindowState>({
    status: "loading",
  });
  const run = useLocalRun(bridge);

  useEffect(() => {
    let active = true;
    // Only the subscription: a read of its own could answer after a newer change and take
    // the window back to the draft it left.
    const stop = bridge.activePreview.subscribe((next) => {
      if (active) setState(next);
    });
    return () => {
      active = false;
      stop();
    };
  }, [bridge]);

  return (
    <div className="flex h-screen flex-col bg-primary">
      {/* Main draws the window without a title bar (`hiddenInset`): this clear band holds its
          buttons and drags it, and the document starts below. */}
      <div
        aria-hidden="true"
        className="h-[calc(var(--spacing-4xl)+var(--spacing-sm))] flex-none [-webkit-app-region:drag]"
        data-slot="proactive-preview-window-bar"
      />
      <div className="flex min-h-0 flex-1 flex-col">
        <PreviewOfOneDraft
          key={previewIdentity(state)}
          bridge={bridge}
          state={state}
          run={run}
        />
      </div>
    </div>
  );
}

/**
 * One draft in the window, from its loading to its end. Each action names the draft this
 * render drew, never whatever the window shows by the time it answers, and once the
 * window moves on to another draft nothing begun here goes on.
 */
function PreviewOfOneDraft({
  bridge,
  state,
  run,
}: {
  bridge: ProactivePreviewBridge;
  state: ProactivePreviewWindowState;
  run: LocalRun;
}) {
  const m = useCommaMessages();
  const [busy, setBusy] = useState<ProactivePreviewBusy>();
  const [actionError, setActionError] = useState<string>();
  const [demoFailed, setDemoFailed] = useState(false);
  const [dialog, setDialog] = useState<{
    entry: string;
    runtime: LocalCliRuntime;
    targetDir: string;
    error?: LocalRunFailure | undefined;
  }>();
  const dialogSeq = useRef(0);
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  const workspaceId = state.workspaceId;
  const preview = state.status === "open" ? state.preview : undefined;
  const draft =
    workspaceId && preview
      ? {
          workspaceId,
          mailKey: preview.mailKey,
          lane: "R" as const,
          draftId: preview.draftId,
          draftRev: preview.draftRev,
          intentEpoch: preview.intentEpoch,
        }
      : undefined;
  const shownDraft = draft
    ? { draftId: draft.draftId, draftRev: draft.draftRev }
    : undefined;

  // This Mac's tools and the remembered one are read again for each draft opened here.
  const draftKey = shownDraft ? `${shownDraft.draftId}#${shownDraft.draftRev}` : "";
  const latest = useRef(run);
  latest.current = run;
  useEffect(() => {
    if (draftKey && run.entry) latest.current.refresh();
  }, [draftKey, run.entry]);

  // A run on this Mac only within the scope of this draft's workspace.
  const local = run.scope && run.scope.workspaceId === workspaceId ? run : undefined;
  const localRuntimes = local?.offered ?? [];
  // Where a Task runs by default: the remembered tool, while it can run here.
  const remembered =
    local?.choice && localRuntimes.includes(local.choice.runtime)
      ? local.choice
      : undefined;

  /** Why an action did not go through, as the line above the actions says it. */
  const failure = (kind: ProactivePreviewBusy, errorCode: string | undefined) => {
    if (outOfScope(errorCode)) return m.ui_proactive_draft_failed_scope();
    if (kind === "convert")
      return errorCode === "already_accepted"
        ? m.ui_proactive_draft_failed_accepted()
        : m.ui_proactive_draft_failed_convert();
    if (kind === "save")
      return preview?.artifactKind === "image"
        ? m.ui_proactive_draft_failed_save_image()
        : preview?.artifactKind === "demo"
          ? m.ui_proactive_draft_failed_save_demo()
          : m.ui_proactive_draft_failed_save();
    if (kind === "discard") return m.ui_proactive_draft_failed_discard();
    // Reading it again: the window still says why it cannot show the draft.
    return undefined;
  };

  /**
   * One action at a time, its own button turning; Main's state shows what it led to, and a
   * failure says so in one line. A save cancelled in the dialog is no failure.
   */
  const act = (
    kind: ProactivePreviewBusy,
    work: () => Promise<{
      ok: boolean;
      errorCode?: string | undefined;
      canceled?: boolean | undefined;
    }>
  ) => {
    if (busy !== undefined) return;
    setBusy(kind);
    setActionError(undefined);
    void Promise.resolve()
      .then(work)
      .then(
        (result) => {
          if (mounted.current && !result.ok && !result.canceled)
            setActionError(failure(kind, result.errorCode));
        },
        () => {
          if (mounted.current)
            setActionError(
              kind === "save"
                ? m.ui_proactive_draft_save_unconfirmed()
                : failure(kind, undefined)
            );
        }
      )
      .finally(() => {
        if (mounted.current) setBusy(undefined);
      });
  };

  const openDialog = (entry: string, runtime: LocalCliRuntime, targetDir: string) => {
    dialogSeq.current += 1;
    setDialog({ entry, runtime, targetDir });
  };
  const closeDialog = () => {
    dialogSeq.current += 1;
    setDialog(undefined);
  };

  const convert = (target: ProactiveDraftTaskTarget) => {
    if (!draft || !shownDraft) return;
    if (target.kind === "station") {
      if (!local) return;
      setActionError(undefined);
      // The remembered tool runs as shown, if this Mac still holds it; otherwise this window
      // opens its own confirmation dialog.
      if (remembered && remembered.runtime === target.runtime) {
        const from = local.entry;
        void local.runRemembered(shownDraft).then((answer) => {
          if (
            !mounted.current ||
            answer.ok ||
            answer.errorCode !== "confirmation_required" ||
            latest.current.entry !== from
          )
            return;
          const current = latest.current;
          const picked =
            current.choice && current.offered.includes(current.choice.runtime)
              ? current.choice.runtime
              : current.offered.includes(target.runtime)
                ? target.runtime
                : (current.offered[0] ?? target.runtime);
          openDialog(from, picked, current.choice?.targetDir ?? "");
        });
      } else {
        openDialog(local.entry, target.runtime, local.choice?.targetDir ?? "");
      }
      return;
    }
    act("convert", () =>
      bridge.applyProposal({ ...draft, target: { kind: "sandbox" } })
    );
  };

  const activeDialog =
    dialog && local && dialog.entry === local.entry ? dialog : undefined;

  // A draft that could not be read is read again by the ids its state names.
  const retryDraftId = state.draftId ?? state.preview?.draftId;
  const runPending =
    shownDraft !== undefined && local?.runPendingFor(shownDraft) === true;
  const runFailure = shownDraft ? local?.runFailureFor(shownDraft) : undefined;
  // Keep the sandboxed demo iframe mounted across lease_only=1 renewals that only refresh metadata.
  const demoDraftId = preview?.artifactKind === "demo" ? preview.draftId : undefined;
  const demoDraftRev = preview?.artifactKind === "demo" ? preview.draftRev : undefined;
  const demoHtml = preview?.artifactKind === "demo" ? preview.demoHtml : undefined;
  const demoPayload = useMemo(() => {
    if (
      demoDraftId === undefined ||
      demoDraftRev === undefined ||
      demoHtml === undefined
    )
      return undefined;
    const bytes = new TextEncoder().encode(demoHtml);
    return {
      key: `${demoDraftId}:${demoDraftRev}`,
      bytes,
      hasExternalResources: detectBlockedExternalResources(bytes),
    };
  }, [demoDraftId, demoDraftRev, demoHtml]);

  const view = previewViewState(
    state,
    busy ?? (runPending ? "convert" : undefined),
    actionError ?? (runFailure ? localRunFailureLine(m, runFailure) : undefined)
  );

  return (
    <>
      <ProactiveDraftPreview
        state={view}
        localRuntimes={localRuntimes}
        localChoice={remembered}
        renderDemo={
          demoPayload
            ? (_html, title) =>
                demoFailed ? (
                  <PreviewMessage alert>{m.file_preview_failed()}</PreviewMessage>
                ) : (
                  <SandboxedHtmlFrame
                    key={demoPayload.key}
                    bytes={demoPayload.bytes}
                    notice={
                      demoPayload.hasExternalResources ? (
                        <PreviewNotice testId="file-preview-html-offline-notice">
                          {m.file_preview_html_external_blocked()}
                        </PreviewNotice>
                      ) : undefined
                    }
                    onError={() => setDemoFailed(true)}
                    title={title || m.ui_proactive_draft_demo_label()}
                  />
                )
            : undefined
        }
        onOpenSource={(url) =>
          void bridge.openExternalSource({ url }).catch(() => undefined)
        }
        onConvertToTask={convert}
        {...(remembered && shownDraft && local
          ? {
              onChangeLocalChoice: () =>
                openDialog(local.entry, remembered.runtime, remembered.targetDir),
            }
          : {})}
        onSaveLocal={() => {
          if (!draft || !preview) return;
          const suggestedFileName =
            preview.artifactKind === "image"
              ? `draft${PROACTIVE_IMAGE_EXTENSIONS[preview.artifactMime]}`
              : preview.artifactKind === "demo"
                ? "demo.html"
                : "prd.md";
          act("save", () =>
            bridge.saveDraftLocal({
              workspaceId: draft.workspaceId,
              draftId: draft.draftId,
              draftRev: draft.draftRev,
              suggestedFileName,
              burnAfterSave: false,
            })
          );
        }}
        onDismiss={() => {
          if (!draft) return;
          act("discard", () =>
            bridge.discardDraft({
              workspaceId: draft.workspaceId,
              draftId: draft.draftId,
              draftRev: draft.draftRev,
            })
          );
        }}
        {...(state.retryable && workspaceId && retryDraftId
          ? {
              onRetry: () =>
                act("retry", () =>
                  bridge.previewDraft({
                    workspaceId,
                    draftId: retryDraftId,
                    ...(state.draftRev !== undefined
                      ? { draftRev: state.draftRev }
                      : {}),
                  })
                ),
            }
          : {})}
      />
      {activeDialog && local?.scope && shownDraft ? (
        <LocalCliConsentDialog
          isOpen
          purpose="launch"
          user={local.scope.userDisplay}
          workspaceName={local.scope.workspaceName}
          deviceName={local.scope.deviceName}
          runtimes={local.offered}
          runtime={activeDialog.runtime}
          accountSource={local.accountSources[activeDialog.runtime]}
          targetDir={activeDialog.targetDir}
          error={
            activeDialog.error ? localRunFailureLine(m, activeDialog.error) : undefined
          }
          onRuntimeChange={(next) =>
            setDialog((current) =>
              current && current.entry === local.entry
                ? { ...current, runtime: next, error: undefined }
                : current
            )
          }
          onChangeDirectory={() => {
            const seq = dialogSeq.current;
            const from = local.entry;
            void local.pickDirectory().then((targetDir) => {
              if (!targetDir || !mounted.current || dialogSeq.current !== seq) return;
              setDialog((current) =>
                current && current.entry === from
                  ? { ...current, targetDir, error: undefined }
                  : current
              );
            });
          }}
          onSubmit={async () => {
            const seq = dialogSeq.current;
            const from = local.entry;
            const answer = await local.runConfirmed(
              shownDraft,
              activeDialog.runtime,
              activeDialog.targetDir
            );
            if (!mounted.current || dialogSeq.current !== seq) return;
            if (answer.ok || isStaleScopeError(answer.errorCode)) {
              closeDialog();
              return;
            }
            setDialog((current) =>
              current && current.entry === from
                ? { ...current, error: localRunFailureOf(answer.errorCode) }
                : current
            );
          }}
          onCancel={closeDialog}
        />
      ) : null}
    </>
  );
}
