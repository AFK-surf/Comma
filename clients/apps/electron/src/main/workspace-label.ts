import {
  workspaceLabel,
  type WorkspaceSummary,
  type WorkspacesValue,
} from "@comma/core/contract";
import { messages, type CommaLocale } from "@comma/i18n";

/**
 * The name Main's own surfaces (the Notch, AirDrop, Quick Chat) show for `workspace`, so a person with several tells
 * where a thing goes or comes from. Undefined while the account has one workspace (nothing to tell apart) or the
 * list does not name it. The team workspace the app worked in, gone from the list, keeps its name.
 */
export function mainWorkspaceLabel(
  value: WorkspacesValue | undefined,
  workspace: string | undefined,
  locale: CommaLocale
): string | undefined {
  const found = workspaceIn(value, workspace);
  if (!found || value!.workspaces.length + (value!.lost ? 1 : 0) < 2) return undefined;
  return workspaceLabel(found, messages.workspace_personal_label({}, { locale }));
}

/** `workspace` as the list (or its lost team workspace) names it. */
export function workspaceIn(
  value: WorkspacesValue | undefined,
  workspace: string | undefined
): WorkspaceSummary | undefined {
  if (!workspace || value?.status !== "ready") return undefined;
  return (
    value.workspaces.find((w) => w.id === workspace) ??
    (value.lost?.id === workspace ? value.lost : undefined)
  );
}

/** `text` under the name of its workspace, when there is one to show. */
export function labeled(label: string | undefined, text: string, locale: CommaLocale) {
  return label
    ? messages.workspace_labeled({ text, workspace: label }, { locale })
    : text;
}
