import type { useCommaMessages } from "@comma/i18n/react";
import {
  getNativeBridge,
  type CommaNativeBridge,
  type ProactiveLocalRunState,
} from "@comma/native-bridge";
import type {
  LocalCliAccountSource,
  LocalCliRuntime,
} from "@comma/ui/components/proactivity";
import { useEffect, useState } from "react";
import type { LocalCliChoice, LocalCliPreference } from "./proactivitySettingsTypes";

export type LocalRunAnswer = { ok: boolean; errorCode?: string | undefined };
export type PickDirectoryAnswer =
  | { ok: true; targetDir: string }
  | { ok: false; errorCode?: string | undefined };

export interface LocalRunOrigin {
  workspaceId: string;
  deviceId: string;
  userId: string;
  scopeEpoch: number;
}

export interface LocalRunBridge {
  localRun: {
    subscribe(listener: (state: ProactiveLocalRunState) => void): () => void;
  };
  refreshLocalRun(input: LocalRunOrigin): Promise<LocalRunAnswer>;
  setLocalCliPreference(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number;
    }
  ): Promise<LocalRunAnswer>;
  pickTargetDirectory(input: LocalRunOrigin): Promise<PickDirectoryAnswer>;
  saveLocalCliChoice(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      targetDir: string;
      revision: number;
    }
  ): Promise<LocalRunAnswer>;
  clearLocalCliChoice(input: LocalRunOrigin): Promise<LocalRunAnswer>;
  runOnThisMac(
    input: LocalRunOrigin & {
      draftId: string;
      draftRev: number;
      runtime: LocalCliRuntime;
      targetDir: string;
      mode: "remembered" | "confirmed";
      revision?: number;
    }
  ): Promise<LocalRunAnswer>;
}

export interface LocalRunDraft {
  draftId: string;
  draftRev: number;
}

export type LocalRunFailure = "unconfirmed" | "submitted";

export function localRunFailureOf(errorCode: string | undefined): LocalRunFailure {
  return errorCode === "already_accepted" ? "submitted" : "unconfirmed";
}

export function localRunFailureLine(
  m: ReturnType<typeof useCommaMessages>,
  failure: LocalRunFailure
): string {
  return failure === "submitted"
    ? m.ui_proactive_draft_failed_accepted()
    : m.ui_local_cli_consent_unconfirmed();
}

export function isStaleScopeError(errorCode: string | undefined): boolean {
  return errorCode === "stale_workspace" || errorCode === "device_mismatch";
}

interface Notes {
  scope: string;
  wanted: Partial<Record<LocalCliRuntime, boolean>>;
  failedSwitch?: LocalCliRuntime | undefined;
  forgetFailed?: boolean | undefined;
  runPending?: LocalRunDraft | undefined;
  runFailed?: { draft: LocalRunDraft; failure: LocalRunFailure } | undefined;
}

const sameDraft = (a: LocalRunDraft | undefined, b: LocalRunDraft) =>
  a?.draftId === b.draftId && a.draftRev === b.draftRev;

const ignoredFailure = (errorCode: string | undefined) =>
  isStaleScopeError(errorCode) || errorCode === "confirmation_required";

const entryKey = (scope: ProactiveLocalRunState["scope"] | undefined) =>
  scope
    ? `${scope.userId}|${scope.workspaceId}|${scope.deviceId}#${scope.scopeEpoch}`
    : "";

export interface LocalRun {
  scope: NonNullable<ProactiveLocalRunState["scope"]> | null | undefined;
  entry: string;
  status: ProactiveLocalRunState["status"];
  preferences: readonly LocalCliPreference[] | undefined;
  choice: LocalCliChoice | null | undefined;
  revision: number | undefined;
  offered: readonly LocalCliRuntime[];
  accountSources: Partial<Record<LocalCliRuntime, LocalCliAccountSource>>;
  wanted: Partial<Record<LocalCliRuntime, boolean>>;
  failedSwitch: LocalCliRuntime | undefined;
  forgetFailed: boolean;
  runPendingFor(draft: LocalRunDraft): boolean;
  runFailureFor(draft: LocalRunDraft): LocalRunFailure | undefined;
  refresh(): void;
  setSwitch(runtime: LocalCliRuntime, enabled: boolean): void;
  forget(): void;
  pickDirectory(): Promise<string | undefined>;
  saveChoice(runtime: LocalCliRuntime, targetDir: string): Promise<LocalRunAnswer>;
  runRemembered(draft: LocalRunDraft): Promise<LocalRunAnswer>;
  runConfirmed(
    draft: LocalRunDraft,
    runtime: LocalCliRuntime,
    targetDir: string
  ): Promise<LocalRunAnswer>;
}

/**
 * Thin React bridge to Main's `proactivity.localRun` snapshot and stateless commands (REQ-GOV-05).
 * Dialogs live in each window's own React state; Main holds no sheet state.
 */
export function useLocalRun(bridge: LocalRunBridge): LocalRun {
  const [state, setState] = useState<ProactiveLocalRunState | undefined>(undefined);
  const [notes, setNotes] = useState<Notes>({ scope: "", wanted: {} });

  useEffect(() => bridge.localRun.subscribe(setState), [bridge]);

  const scope = state ? state.scope : undefined;
  const here = entryKey(scope);
  const ready = Boolean(scope) && state?.status === "ready";
  const preferences = ready ? (state?.preferences ?? []) : undefined;
  const choice = ready ? (state?.choice ?? null) : undefined;
  const revision = ready ? state?.revision : undefined;
  const offered = Array.from(
    new Set(
      (preferences ?? [])
        .filter((preference) => preference.enabled && preference.available !== false)
        .map((preference) => preference.runtime)
    )
  );
  const accountSources: Partial<Record<LocalCliRuntime, LocalCliAccountSource>> = {};
  for (const preference of preferences ?? [])
    if (preference.accountSource)
      accountSources[preference.runtime] = preference.accountSource;

  const shown: Notes =
    notes.scope === here && here ? notes : { scope: here, wanted: {} };
  const origin: LocalRunOrigin | undefined = scope
    ? {
        workspaceId: scope.workspaceId,
        deviceId: scope.deviceId,
        userId: scope.userId,
        scopeEpoch: scope.scopeEpoch,
      }
    : undefined;

  const note = (from: string, change: (current: Notes) => Notes) =>
    setNotes((current) =>
      change(current.scope === from ? current : { scope: from, wanted: {} })
    );
  const settleNote = (from: string, change: (current: Notes) => Notes) =>
    setNotes((current) => (current.scope === from ? change(current) : current));

  return {
    scope,
    entry: here,
    status: scope ? state?.status : undefined,
    preferences,
    choice,
    revision,
    offered,
    accountSources,
    wanted: shown.wanted,
    failedSwitch: shown.failedSwitch,
    forgetFailed: shown.forgetFailed === true,
    runPendingFor: (draft) => sameDraft(shown.runPending, draft),
    runFailureFor: (draft) =>
      sameDraft(shown.runFailed?.draft, draft) ? shown.runFailed?.failure : undefined,
    refresh: () => {
      if (origin) void bridge.refreshLocalRun(origin).catch(() => undefined);
    },
    setSwitch: (runtime, enabled) => {
      const grantRevision = enabled ? revision : undefined;
      if (!origin || (enabled && grantRevision === undefined)) return;
      const from = here;
      note(from, (current) => ({
        ...current,
        wanted: { ...current.wanted, [runtime]: enabled },
        failedSwitch: undefined,
      }));
      const settle = (failed: boolean) =>
        settleNote(from, (current) => {
          const { [runtime]: _settled, ...wanted } = current.wanted;
          return { ...current, wanted, ...(failed ? { failedSwitch: runtime } : {}) };
        });
      void bridge
        .setLocalCliPreference({
          ...origin,
          runtime,
          enabled,
          ...(grantRevision === undefined ? {} : { revision: grantRevision }),
        })
        .then(
          (answer) => settle(!answer.ok && !ignoredFailure(answer.errorCode)),
          () => settle(true)
        );
    },
    forget: () => {
      if (!origin) return;
      const from = here;
      note(from, (current) => ({ ...current, forgetFailed: false }));
      const failed = () =>
        settleNote(from, (current) => ({ ...current, forgetFailed: true }));
      void bridge.clearLocalCliChoice(origin).then((answer) => {
        if (!answer.ok && !ignoredFailure(answer.errorCode)) failed();
      }, failed);
    },
    pickDirectory: async () => {
      if (!origin) return undefined;
      try {
        const answer = await bridge.pickTargetDirectory(origin);
        return answer.ok ? answer.targetDir : undefined;
      } catch {
        return undefined;
      }
    },
    saveChoice: async (runtime, targetDir) => {
      if (!origin || revision === undefined)
        return { ok: false, errorCode: "unavailable" };
      try {
        return await bridge.saveLocalCliChoice({
          ...origin,
          runtime,
          targetDir,
          revision,
        });
      } catch {
        return { ok: false };
      }
    },
    runRemembered: async (draft) => {
      if (!origin || !choice || !offered.includes(choice.runtime))
        return { ok: false, errorCode: "confirmation_required" };
      const from = here;
      if (sameDraft(shown.runPending, draft)) return { ok: false };
      note(from, (current) => ({
        ...current,
        runPending: draft,
        runFailed: undefined,
      }));
      const settle = (failure: LocalRunFailure | undefined) =>
        settleNote(from, (current) => ({
          ...current,
          runPending: undefined,
          ...(failure ? { runFailed: { draft, failure } } : {}),
        }));
      try {
        const answer = await bridge.runOnThisMac({
          ...origin,
          ...draft,
          runtime: choice.runtime,
          targetDir: choice.targetDir,
          mode: "remembered",
        });
        settle(
          answer.ok || ignoredFailure(answer.errorCode)
            ? undefined
            : localRunFailureOf(answer.errorCode)
        );
        return answer;
      } catch {
        settle("unconfirmed");
        return { ok: false };
      }
    },
    runConfirmed: async (draft, runtime, targetDir) => {
      if (!origin || revision === undefined)
        return { ok: false, errorCode: "unavailable" };
      try {
        return await bridge.runOnThisMac({
          ...origin,
          ...draft,
          runtime,
          targetDir,
          mode: "confirmed",
          revision,
        });
      } catch {
        return { ok: false };
      }
    },
  };
}

/** A window's local run bridge over its own native bridge (`proactivity.*`). */
export function nativeLocalRunBridge(
  native: CommaNativeBridge = getNativeBridge()
): LocalRunBridge {
  const proactivity = native.proactivity;
  return {
    localRun: proactivity.localRun,
    refreshLocalRun: (input) => proactivity.refreshLocalRun(input),
    setLocalCliPreference: (input) => proactivity.setLocalCliPreference(input),
    pickTargetDirectory: (input) => proactivity.pickTargetDirectory(input),
    saveLocalCliChoice: (input) => proactivity.saveLocalCliChoice(input),
    clearLocalCliChoice: (input) => proactivity.clearLocalCliChoice(input),
    runOnThisMac: (input) => proactivity.runOnThisMac(input),
  };
}
