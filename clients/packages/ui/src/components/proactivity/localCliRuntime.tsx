import { spacedMessage } from "@comma/i18n";
import type { useCommaMessages } from "@comma/i18n/react";
import { ConsoleSimpleIcon } from "../icons";
import { ModelIcon } from "../model-icons/ModelIcon";

/**
 * A coding tool a Task can run with on the person's own Mac (REQ-GOV-05), by the identifier
 * this Mac's station gives it (`claude`, `codex`, `cursor`, `dsh`, `agy`, or any future one).
 */
export type LocalCliRuntime = string;

/** Known tools in their default order; the station's own list is authoritative at runtime. */
export const localCliRuntimes: readonly LocalCliRuntime[] = [
  "claude",
  "codex",
  "cursor",
  "dsh",
  "agy",
];

/** Product names for known tools: the same in every language. */
const runtimeNames: Record<string, string> = {
  claude: "Claude Code",
  codex: "Codex",
  cursor: "Cursor",
  dsh: "DeepSeek",
  agy: "Antigravity",
};

/** The mark each known tool draws: its vendor's, from the model icons. */
const runtimeBrands: Record<string, string> = {
  claude: "claude",
  codex: "codex",
  cursor: "cursor",
  dsh: "deepseek",
  agy: "google",
};

export function localCliRuntimeName(runtime: LocalCliRuntime): string {
  if (Object.hasOwn(runtimeNames, runtime)) return runtimeNames[runtime]!;
  return runtime.length > 0 ? runtime[0]!.toUpperCase() + runtime.slice(1) : runtime;
}

/** The tool's own mark, at the size of an interface glyph; unknown tools get a neutral terminal mark. */
export function LocalCliRuntimeIcon({ runtime }: { runtime: LocalCliRuntime }) {
  if (Object.hasOwn(runtimeBrands, runtime)) {
    return <ModelIcon brand={runtimeBrands[runtime]!} />;
  }
  return (
    <ConsoleSimpleIcon className="size-4 shrink-0 text-tertiary" aria-hidden="true" />
  );
}

/**
 * Whose account a tool's run on this Mac uses, as the Mac's station reports it: a profile
 * the workspace lent it (`workspace`), the person's own sign-in of the tool (`local_cli`),
 * a model server set up on this Mac (`local_model`), or one of several (`mixed`).
 */
export type LocalCliAccountSource = "workspace" | "local_cli" | "local_model" | "mixed";

/**
 * One line on whose account and quota a run uses. Only the person's own sign-in is called
 * theirs; a model server, several sources, or a station that does not say get a line that
 * claims neither.
 */
export function localCliAccountLine(
  m: ReturnType<typeof useCommaMessages>,
  runtime: LocalCliRuntime,
  source: LocalCliAccountSource | undefined
): string {
  const name = localCliRuntimeName(runtime);
  if (source === "local_cli") return m.ui_local_cli_account_own({ runtime: name });
  if (source === "workspace") return m.ui_local_cli_account_workspace();
  return m.ui_local_cli_account_set_up({ runtime: name });
}

/**
 * The sheet's one quiet line: who the run is as, in which workspace, and whose account and
 * quota it uses (REQ-GOV-05). The tool and the folder are the sheet's own controls.
 */
export function localCliNote(
  m: ReturnType<typeof useCommaMessages>,
  {
    user,
    workspace,
    runtime,
    source,
  }: {
    user: string;
    workspace: string;
    runtime: LocalCliRuntime;
    source: LocalCliAccountSource | undefined;
  }
): string {
  // A person's name and a workspace's can be in either script: Chinese spaces them from
  // its own words only where Han meets Latin.
  const name = localCliRuntimeName(runtime);
  if (source === "local_cli")
    return spacedMessage(m.ui_local_cli_note_own, { user, workspace, runtime: name });
  if (source === "workspace")
    return spacedMessage(m.ui_local_cli_note_workspace, { user, workspace });
  return spacedMessage(m.ui_local_cli_note_set_up, { user, workspace, runtime: name });
}
