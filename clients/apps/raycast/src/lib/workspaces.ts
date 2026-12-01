// How Switch Workspace tells the account's Workspaces apart: the person's own first, then each organization's.
import type { ApiWorkspace } from "./api";

/** A team Workspace by its organization's name, any other by its own. */
export function workspaceTitle(
  workspace: Pick<ApiWorkspace, "kind" | "name" | "orgName">
) {
  return workspace.kind === "team"
    ? workspace.orgName || workspace.name
    : workspace.name;
}

/** The Workspaces in sections: "Personal" (every non-team one), then "Team" ones grouped by organization. */
export function workspaceSections(
  workspaces: readonly ApiWorkspace[]
): { title: string; workspaces: ApiWorkspace[] }[] {
  const sections = new Map<string, ApiWorkspace[]>();
  for (const workspace of workspaces) {
    const title =
      workspace.kind === "team"
        ? `Team · ${workspace.orgName || workspace.name}`
        : "Personal";
    sections.set(title, [...(sections.get(title) ?? []), workspace]);
  }
  return [...sections].map(([title, list]) => ({ title, workspaces: list }));
}
