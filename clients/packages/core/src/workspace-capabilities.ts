import type { WorkspaceKind } from "./contract.ts";

const personalCapabilities = [
  "personalBilling",
  "personalLlmAccounts",
  "localComputers",
  "voice",
  "personalChannels",
  "publicShares",
  "personalRecommendations",
  "autoRecoverWorkspace",
] as const;

const standardCapabilities = [
  ...personalCapabilities,
  "cftSwarmRequests",
  "inheritLocationSharing",
  "localDrive",
  "preferredRecoveryWorkspace",
  "personalMeetingBot",
  "planSignIn",
] as const;

const legacyStandardGrants = new Set(
  standardCapabilities.filter((capability) => capability !== "cftSwarmRequests")
);

const teamCapabilities = [
  "localComputers",
  "cftSwarmRequests",
  "orgSettings",
  "orgPeople",
  "orgPlugins",
  "isolatedBrowser",
  "personalRecommendations",
] as const;

export type WorkspaceCapability =
  | (typeof standardCapabilities)[number]
  | (typeof teamCapabilities)[number];

const grants: Record<WorkspaceKind, ReadonlySet<WorkspaceCapability>> = {
  standard: new Set(standardCapabilities),
  guest: new Set(personalCapabilities),
  team: new Set(teamCapabilities),
};
const noGrants: ReadonlySet<WorkspaceCapability> = new Set();

/** Workspace features for this client. The API still authorizes each operation. */
export function getWorkspaceCapabilities(
  workspace: { kind?: string | null | undefined } | null | undefined
): ReadonlySet<WorkspaceCapability> {
  if (!workspace) return noGrants;
  const { kind } = workspace;
  if (kind == null) return legacyStandardGrants; // Older servers omit kind on personal workspaces.
  switch (kind) {
    case "standard":
    case "guest":
    case "team":
      return grants[kind];
    default:
      return noGrants;
  }
}
