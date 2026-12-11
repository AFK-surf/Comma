// An e2e's local run (`COMMA_ELECTRON_E2E_LOCAL_RUN`, e2e-hooks.ts: an unpackaged test launch only, never in a
// release): the real `LocalRunDomain` and its `proactivity.localRun` snapshot, over a scripted scope and an in-memory
// station, so a test drives the real windows. A run records its confirmation and starts nothing.
import {
  localCliChoiceSchema,
  localCliPreferenceSchema,
  proactiveLocalRunStateSchema,
  type LocalCliRuntime,
  type ProactiveDraftPreviewState,
  type ProactiveLocalRunState,
} from "@comma/native-bridge";
import { appendFile } from "node:fs/promises";
import { z } from "zod";

import type { MainClock } from "../clock";
import {
  LocalRunDomain,
  type LocalCliStationPort,
  type LocalCliStationPreference,
  type LocalRunLaunch,
} from "./local-run";
import {
  unavailableProactiveProposalsProvider,
  type ProactiveProposalsProvider,
} from "./tr-orchestrator";

/** What the test scripts: the scope, the station's switches and remembered choice, and what the folder chooser picks. */
export const e2eLocalRunSchema = z
  .object({
    // Main numbers its entry (`scopeEpoch`) itself.
    scope: proactiveLocalRunStateSchema.shape.scope.unwrap().omit({ scopeEpoch: true }),
    /** The station's switches; a missing `updatedAtMs` is the time Main starts. */
    preferences: z
      .array(
        localCliPreferenceSchema.extend({
          updatedAtMs: z.number().int().nonnegative().optional(),
        })
      )
      .max(16),
    choice: localCliChoiceSchema.nullable(),
    /** The folder chooser's answer; null or absent: cancelled. */
    directory: z.string().min(1).max(4_096).nullable().optional(),
    /** A file the test reads: each launch adds one JSON line (draft, device, runtime, folder). */
    launchesFile: z.string().min(1).max(4_096).optional(),
  })
  .strict();
export type E2eLocalRun = z.infer<typeof e2eLocalRunSchema>;

/** The in-memory station an e2e's local run talks to, with what it recorded. */
function scriptedStation(script: E2eLocalRun, startedAtMs: number) {
  const preferences = new Map<LocalCliRuntime, LocalCliStationPreference>(
    script.preferences.map((preference) => [
      preference.runtime,
      {
        runtime: preference.runtime,
        enabled: preference.enabled,
        available: preference.available,
        account_source: preference.accountSource ?? null,
        updated_at_ms: preference.updatedAtMs ?? startedAtMs,
      },
    ])
  );
  let choice = script.choice
    ? { runtime: script.choice.runtime, target_dir: script.choice.targetDir }
    : null;
  const confirmations: unknown[] = [];
  // The station's own rules: a choice holds while its switch is on; a run without a dialog needs that same one.
  const held = () =>
    choice && preferences.get(choice.runtime)?.enabled ? choice : null;
  // Every grant or revoke moves the revision; a grant made against another one is refused.
  let revision = 0;
  const state = () => ({
    preferences: [...preferences.values()],
    choice: held(),
    revision,
  });
  const grantable = (named: number | undefined) => {
    if (named !== revision)
      throw Object.assign(new Error("stale_write"), {
        code: "stale_write",
        state: state(),
      });
  };
  const station: LocalCliStationPort = {
    state: async () => state(),
    setPreference: async (input) => {
      if (input.enabled) grantable(input.revision);
      revision++;
      preferences.set(input.runtime, {
        runtime: input.runtime,
        enabled: input.enabled,
        available: preferences.get(input.runtime)?.available ?? true,
        account_source: preferences.get(input.runtime)?.account_source ?? null,
        updated_at_ms: 1,
      });
      return state();
    },
    recordConfirmation: async (input) => {
      const now = held();
      if (
        input.remembered &&
        (now?.runtime !== input.binding.runtime ||
          now.target_dir !== input.binding.target_dir)
      )
        throw Object.assign(new Error("confirmation_required"), {
          code: "confirmation_required",
          state: state(),
        });
      confirmations.push(input);
      return state();
    },
    setChoice: async (input) => {
      grantable(input.revision);
      revision++;
      choice = { runtime: input.runtime, target_dir: input.target_dir };
      return state();
    },
    clearChoice: async () => {
      revision++;
      choice = null;
      return state();
    },
  };
  return { station, confirmations };
}

export function createE2eLocalRun({
  script,
  clock,
  preview,
  publish,
  appendLine = (path, line) => appendFile(path, line, "utf8"),
}: {
  script: E2eLocalRun;
  clock: MainClock;
  /** The e2e's draft preview, if any: the draft a run is for. */
  preview: ProactiveDraftPreviewState | undefined;
  publish: (state: ProactiveLocalRunState) => void;
  /** Appends to `launchesFile` (the file system; a unit test gives its own). */
  appendLine?: (path: string, line: string) => Promise<void>;
}) {
  const { station, confirmations } = scriptedStation(script, clock.now());
  const launches: LocalRunLaunch[] = [];
  const draft =
    preview?.status === "open" && preview.workspaceId && preview.preview
      ? {
          workspaceId: preview.workspaceId,
          draftId: preview.preview.draftId,
          draftRev: preview.preview.draftRev,
          mailKey: preview.preview.mailKey,
          intentEpoch: preview.preview.intentEpoch,
        }
      : undefined;
  const domain = new LocalRunDomain({
    clock,
    station,
    scope: () => script.scope,
    previewDraft: () => draft,
    // Recorded only: an e2e starts no CLI and makes no Task.
    launch: async (launch) => {
      launches.push(launch);
      if (script.launchesFile)
        await appendLine(
          script.launchesFile,
          `${JSON.stringify({
            draftId: launch.draft.draftId,
            draftRev: launch.draft.draftRev,
            deviceId: launch.deviceId,
            runtime: launch.runtime,
            targetDir: launch.targetDir,
          })}\n`
        );
      return { ok: true };
    },
    publish,
    chooseDirectory: async () => script.directory ?? null,
    newActionGeneration: () => `lcg_${"e2".repeat(16)}`,
  });
  domain.scopeChanged();
  return { domain, confirmations, launches };
}

/** Lanes T and R as an e2e runs them: its draft preview (if any) and its local run, nothing else. */
export function e2eLocalRunProvider(
  domain: LocalRunDomain,
  preview: ProactiveDraftPreviewState | undefined
): ProactiveProposalsProvider {
  return {
    ...unavailableProactiveProposalsProvider,
    ...(preview ? { activePreview: async () => preview } : {}),
    refreshLocalRun: (input) => domain.refreshLocalRun(input),
    setLocalCliPreference: (input) => domain.setLocalCliPreference(input),
    pickTargetDirectory: (input) => domain.pickTargetDirectory(input),
    saveLocalCliChoice: (input) => domain.saveLocalCliChoice(input),
    clearLocalCliChoice: (input) => domain.clearLocalCliChoice(input),
    runOnThisMac: (input) => domain.runOnThisMac(input),
    localRun: async () => domain.state(),
  };
}
