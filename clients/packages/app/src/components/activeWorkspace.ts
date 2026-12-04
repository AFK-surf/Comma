import { useCall, useTopic } from "@comma/core-client";
import {
  getWorkspaceCapabilities,
  type ResolvedWorkspace,
  type WorkspaceCapability,
  type WorkspacesValue,
} from "@comma/core/contract";
import { useRouter, useRouterState } from "@tanstack/react-router";
import { useCallback, useEffect, useRef } from "react";
import { useOptionalCommaClientSettings } from "./commaClientSettings";

/**
 * The workspace the app works in, as the core keeps it for the signed-in
 * account (`workspace` with no preference): the one last selected while the
 * account has it, else its first. Undefined while the list is read.
 */
export function useActiveWorkspace(enabled = true): ResolvedWorkspace | undefined {
  return useTopic(enabled ? { topic: "workspace" } : null).value;
}

/** All workspaces the signed-in account belongs to, plus the active workspace id. */
export function useWorkspaces(enabled = true): WorkspacesValue | undefined {
  return useTopic(enabled ? { topic: "workspaces" } : null).value;
}

/** Whether the active workspace is an organization-managed team workspace. */
export function useIsTeamWorkspace(enabled = true): boolean {
  return useActiveWorkspace(enabled)?.workspace?.kind === "team";
}

/** Whether the resolved workspace grants the feature. Undefined while its scope loads. */
export function useWorkspaceCapabilityInScope(
  capability: WorkspaceCapability,
  scope: { workspaceId?: string | undefined; groupId?: string | undefined } = {}
): boolean | undefined {
  const list = useWorkspaces();
  const active = useActiveWorkspace();
  const { workspaceId, groupId } = scope;
  const listed =
    list?.status === "ready"
      ? ((workspaceId
          ? list.workspaces.find((w) => w.id === workspaceId)
          : undefined) ??
        (groupId ? list.workspaces.find((w) => w.groupId === groupId) : undefined))
      : undefined;
  if (listed) return getWorkspaceCapabilities(listed).has(capability);
  if (active?.status === "ready" || list?.status === "ready") {
    return getWorkspaceCapabilities(
      active?.status === "ready" ? (active.workspace ?? {}) : {}
    ).has(capability);
  }
  return undefined;
}

/**
 * Personal cloud meeting bot is gated behind the Debug feature flag (off by default).
 */
export function usePersonalMeetingBotEnabled(): boolean {
  return useOptionalCommaClientSettings()?.personalMeetingBotEnabled ?? false;
}

/**
 * People is always enabled in a team workspace (`kind === "team"`), or when the
 * user explicitly turned it on in client settings for personal workspaces.
 */
export function usePeopleEnabled(enabled = true): boolean {
  const settingEnabled = useOptionalCommaClientSettings()?.peopleEnabled ?? false;
  const orgPeople = getWorkspaceCapabilities(
    useActiveWorkspace(enabled)?.workspace
  ).has("orgPeople");
  return settingEnabled || orgPeople;
}

/**
 * Same as `usePeopleEnabled`, plus `loading: true` while the active workspace
 * has not finished resolving so `/people` does not bounce to `/` on cold load.
 */
export function usePeopleEnabledState(enabled = true): {
  enabled: boolean;
  loading: boolean;
} {
  const settingEnabled = useOptionalCommaClientSettings()?.peopleEnabled ?? false;
  const resolved = useActiveWorkspace(enabled);
  if (settingEnabled) return { enabled: true, loading: false };
  if (!resolved || resolved.status === "loading") {
    return { enabled: false, loading: true };
  }
  return {
    enabled: getWorkspaceCapabilities(resolved.workspace).has("orgPeople"),
    loading: false,
  };
}

/** The id of the workspace the app works in; undefined while the list is read. */
export function useActiveWorkspaceId(enabled = true): string | undefined {
  return useActiveWorkspace(enabled)?.workspace?.id;
}

/**
 * What a surface hands the core as its `prefer`: the workspace the app works
 * in, "" when the account has none, undefined while the list is read (the
 * surface waits rather than reading the first workspace's page first).
 */
export function useWorkspacePreference(enabled = true): string | undefined {
  const resolved = useActiveWorkspace(enabled);
  if (!resolved || resolved.status === "loading") return undefined;
  return resolved.workspace?.id ?? "";
}

/** Makes a workspace the one the app works in, on every window (`workspace.select`). */
export function useSelectWorkspace(): (workspaceId: string) => void {
  const call = useCall();
  return useCallback(
    (workspaceId: string) => {
      // A failed selection leaves the one before in place; nothing to tell the user.
      void call("workspace.select", { workspace: workspaceId }).catch(() => undefined);
    },
    [call]
  );
}

/**
 * The page shown now and the workspace the app has worked in on it: one page at a time. A page that mounts again on
 * the same visit (the window's chat session is per workspace, so a switch remounts the route) finds it; a visit left
 * for another forgets it, so coming back to the page (Back) follows its workspace again.
 */
let workedPage: { visit: string; workspaceId: string } | null = null;

/**
 * A surface opened at an address that names a workspace (a Task link, a notification, an app's link) works in that
 * workspace: when the account has it and it is not the active one, it becomes the active one, so the sidebar, Home and
 * Drive follow the content instead of staying in the one before. A workspace the account does not have changes
 * nothing.
 *
 * Once the app has worked in that workspace on this visit of the page (`visit`, its history entry; else while the
 * surface stays mounted), a switch to another one (from the account menu, another window, Quick Chat, a new team
 * workspace) is the person's: the surface does not select its workspace again but calls `onLeave`. `shownVisit` says
 * the visit the window shows now: a surface unmounted while its visit is still shown is mounting again, not left.
 */
export function useFollowWorkspace(
  workspaceId: string | undefined,
  {
    onLeave,
    shownVisit,
    visit,
  }: { onLeave?: () => void; shownVisit?: () => string; visit?: string } = {}
): void {
  const activeWorkspaceId = useActiveWorkspaceId();
  const mounted = useRef<string | undefined>(undefined);
  // Left once, the surface only waits to go: the visit it leaves for may show before it unmounts.
  const leaving = useRef(false);
  const worked =
    visit === undefined
      ? mounted.current
      : workedPage?.visit === visit
        ? workedPage.workspaceId
        : undefined;
  const elsewhere = Boolean(
    workspaceId && activeWorkspaceId && activeWorkspaceId !== workspaceId
  );
  const left = elsewhere && (leaving.current || worked === workspaceId);
  const needsSync = elsewhere && !left;
  const preferred = useTopic(
    needsSync && workspaceId ? { prefer: workspaceId, topic: "workspace" } : null
  ).value;
  const select = useSelectWorkspace();
  const leave = useRef(onLeave);
  leave.current = onLeave;
  useEffect(() => {
    if (workspaceId && activeWorkspaceId === workspaceId) {
      mounted.current = workspaceId;
      if (visit !== undefined) workedPage = { visit, workspaceId };
      return;
    }
    if (left) {
      if (!leaving.current) {
        leaving.current = true;
        leave.current?.();
      }
      return;
    }
    if (
      needsSync &&
      workspaceId &&
      preferred?.status === "ready" &&
      preferred.workspace?.id === workspaceId
    )
      select(workspaceId);
  }, [activeWorkspaceId, left, needsSync, preferred, select, visit, workspaceId]);
  const shown = useRef(shownVisit);
  shown.current = shownVisit;
  useEffect(
    () => () => {
      // Unmounted (or moved to another visit) while the window shows another page: the worked page was left.
      if (visit !== undefined && workedPage && shown.current?.() !== workedPage.visit)
        workedPage = null;
    },
    [visit]
  );
}

/**
 * `useFollowWorkspace` for a page whose address names its workspace: its visit is its history entry, and switched
 * away from that workspace it gives way to its section's list (`/inbox`, `/tasks`, `/apps`), which shows the
 * workspace the app works in now.
 */
export function useWorkspacePage(workspaceId: string | undefined): void {
  const router = useRouter();
  const visit = useRouterState({ select: visitOf });
  const shownVisit = useCallback(() => visitOf(router.state), [router]);
  const onLeave = useCallback(() => {
    const section = router.state.location.pathname.split("/")[1];
    void router.navigate({
      to: section ? `/${section}` : "/",
      search: {},
      replace: true,
    });
  }, [router]);
  useFollowWorkspace(workspaceId, { onLeave, shownVisit, visit });
}

/** A visit of a page: its history entry. */
function visitOf(state: {
  location: { href: string; state: { key?: string } };
}): string {
  return state.location.state.key ?? state.location.href;
}

const LEGACY_STORAGE_KEY = "comma.activeWorkspaceId";

/**
 * Before the core kept it, a window kept the selection in its own storage:
 * hands it to the core once and forgets it. Mounted once per signed-in window.
 */
export function LegacyActiveWorkspace(): null {
  useLegacyActiveWorkspace();
  return null;
}

function useLegacyActiveWorkspace(): void {
  const select = useSelectWorkspace();
  useEffect(() => {
    let legacy: string | null = null;
    try {
      legacy = globalThis.localStorage?.getItem(LEGACY_STORAGE_KEY) ?? null;
      globalThis.localStorage?.removeItem(LEGACY_STORAGE_KEY);
    } catch {
      return;
    }
    if (legacy) select(legacy);
  }, [select]);
}
