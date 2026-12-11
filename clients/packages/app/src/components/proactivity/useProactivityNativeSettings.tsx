import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import {
  LocalCliConsentDialog,
  type LocalCliRuntime,
} from "@comma/ui/components/proactivity";
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import type { LocalCliSettings, ReadyDraft } from "./proactivitySettingsTypes";
import {
  isStaleScopeError,
  nativeLocalRunBridge,
  useLocalRun,
  type LocalRunBridge,
} from "./useLocalRun";

export interface ProactivityNativeSettings {
  localCli?: LocalCliSettings;
  readyDrafts?: readonly ReadyDraft[];
  onOpenDraft?: (draftId: string) => void;
  /** The local choose dialog, when open, to mount beside the page. */
  choiceDialog: ReactNode;
}

interface DraftsPage {
  key: number;
  workspaceId: string;
  drafts: readonly ReadyDraft[];
}

interface ChooseDialogState {
  entry: string;
  runtime: LocalCliRuntime;
  targetDir: string;
  error?: boolean | undefined;
}

/**
 * Settings › Proactive suggestions over Main's bridge: this Mac's coding tool switches and
 * remembered choice (`useLocalRun`), drafts still in memory for the active workspace, and
 * a pure React local confirmation dialog for choosing tool and folder.
 */
export function useProactivityNativeSettings({
  enabled,
  workspaceId,
  localRunBridge,
}: {
  enabled: boolean;
  workspaceId: string | undefined;
  /** Tests give their own; the app uses this window's native bridge. */
  localRunBridge?: LocalRunBridge;
}): ProactivityNativeSettings {
  const m = useCommaMessages();
  const [bridge] = useState(() => localRunBridge ?? nativeLocalRunBridge());
  const run = useLocalRun(bridge);
  const latest = useRef(run);
  latest.current = run;

  const [dialog, setDialog] = useState<ChooseDialogState>();
  const dialogSeq = useRef(0);
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  // Opening the page reads this Mac's switches and choice again, for the scope Main is in.
  useEffect(() => {
    if (enabled && run.entry) latest.current.refresh();
  }, [enabled, run.entry]);

  // Leaving the page closes the local choose dialog.
  useEffect(() => {
    if (!enabled) {
      dialogSeq.current += 1;
      setDialog(undefined);
    }
  }, [enabled]);

  const [stored, setStored] = useState<DraftsPage>();
  const opened = useRef(0);
  const page =
    enabled && workspaceId && stored?.workspaceId === workspaceId ? stored : undefined;
  const change = useCallback(
    (key: number, next: (page: DraftsPage) => DraftsPage) =>
      setStored((current) => (current?.key === key ? next(current) : current)),
    []
  );
  useEffect(() => {
    if (!enabled || !workspaceId) {
      setStored(undefined);
      return;
    }
    opened.current += 1;
    const key = opened.current;
    setStored({ key, workspaceId, drafts: [] });
    void getNativeBridge()
      .proactivity.listDrafts({ workspaceId })
      .then(
        (result) => {
          if (!result.ok) return;
          const drafts = result.drafts.map(
            ({ draftId, draftRev, title, expiresAtMs }) => ({
              draftId,
              draftRev,
              title,
              expiresAtMs,
            })
          );
          change(key, (current) =>
            current.workspaceId === workspaceId ? { ...current, drafts } : current
          );
        },
        () => undefined
      );
  }, [change, enabled, workspaceId]);

  if (!enabled) return { choiceDialog: null };

  const scope = run.scope?.workspaceId === workspaceId ? run.scope : undefined;
  const openChoose = (runtime?: LocalCliRuntime) => {
    if (!scope) return;
    const picked =
      runtime ??
      (run.choice && run.offered.includes(run.choice.runtime)
        ? run.choice.runtime
        : run.offered[0]);
    if (!picked) return;
    dialogSeq.current += 1;
    setDialog({
      entry: run.entry,
      runtime: picked,
      targetDir: run.choice?.targetDir ?? "",
    });
  };
  const closeChoose = () => {
    dialogSeq.current += 1;
    setDialog(undefined);
  };
  const activeDialog =
    dialog && scope && dialog.entry === run.entry ? dialog : undefined;

  return {
    ...(scope
      ? {
          localCli: {
            deviceName: scope.deviceName,
            preferences: run.preferences,
            ...(run.status === "failed" ? { failure: "load" as const } : {}),
            wanted: run.wanted,
            failed: run.failedSwitch,
            onChange: run.setSwitch,
            choice: run.choice,
            onChooseTool: (runtime) => openChoose(runtime),
            onChangeChoice: () => openChoose(),
            onClearChoice: run.forget,
            forgetFailed: run.forgetFailed,
          },
        }
      : {}),
    ...(page
      ? {
          readyDrafts: page.drafts,
          onOpenDraft: (draftId: string) => {
            const rev = page.drafts.find((d) => d.draftId === draftId)?.draftRev;
            void getNativeBridge()
              .proactivity.previewDraft({
                workspaceId: page.workspaceId,
                draftId,
                ...(rev !== undefined ? { draftRev: rev } : {}),
              })
              .catch(() => undefined);
          },
        }
      : {}),
    choiceDialog:
      activeDialog && scope ? (
        <LocalCliConsentDialog
          isOpen
          purpose="choose"
          user={scope.userDisplay}
          workspaceName={scope.workspaceName}
          deviceName={scope.deviceName}
          runtimes={run.offered}
          runtime={activeDialog.runtime}
          accountSource={run.accountSources[activeDialog.runtime]}
          targetDir={activeDialog.targetDir}
          error={
            activeDialog.error
              ? m.settings_proactivity_local_cli_save_failed()
              : undefined
          }
          onRuntimeChange={(next) =>
            setDialog((current) =>
              current && current.entry === run.entry
                ? { ...current, runtime: next, error: undefined }
                : current
            )
          }
          onChangeDirectory={() => {
            const seq = dialogSeq.current;
            const from = run.entry;
            void run.pickDirectory().then((targetDir) => {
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
            const from = run.entry;
            const answer = await run.saveChoice(
              activeDialog.runtime,
              activeDialog.targetDir
            );
            if (!mounted.current || dialogSeq.current !== seq) return;
            if (answer.ok || isStaleScopeError(answer.errorCode)) {
              closeChoose();
              return;
            }
            setDialog((current) =>
              current && current.entry === from ? { ...current, error: true } : current
            );
          }}
          onCancel={closeChoose}
        />
      ) : null,
  };
}
