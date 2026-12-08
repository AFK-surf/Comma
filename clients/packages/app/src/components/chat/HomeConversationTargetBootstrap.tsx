import { useRouterState } from "@tanstack/react-router";
import { useLayoutEffect } from "react";
import { useActiveWorkspace } from "../activeWorkspace";
import {
  isHomePath,
  isSettingsPath,
  showsProductRouteOutlet,
} from "../productShellPaths";
import { useChatRegistry, useHomeConversationTarget } from "./ChatProvider";
import { useWorkspaceChat } from "./useWorkspaceChat";

// The persistent floating Router launcher and its unread/replying status owner
// are route-independent, so the Home conversation target must resolve on cold
// starts across every product route — including signed-in Home, which renders
// the Decision Desk while the Router chat stays collapsed until opened — and
// follow Personal <-> Team workspace switches even while Router stays closed.
// It stands down:
// - when embedded Home owns resolution (guest sessions),
// - on an explicit `/?workspace=...` Home deep link (FloatingRouterChatHost
//   resolves that exact workspace directly without a spurious default read),
// - under the full-window Settings overlay (direct Settings entry must not
//   bootstrap a Workspace), and
// - while the remembered target already matches the active workspace.
export function HomeConversationTargetBootstrap({
  standDownOnHome = false,
}: {
  standDownOnHome?: boolean;
} = {}) {
  const target = useHomeConversationTarget();
  const shouldBootstrap = useRouterState({
    select: (state) => {
      if (isSettingsPath(state.location.pathname)) return false;
      if (standDownOnHome) return showsProductRouteOutlet(state.location.pathname);
      if (isHomePath(state.location.pathname)) {
        const search = state.location.search as { workspace?: unknown };
        if (typeof search.workspace === "string" && search.workspace.length > 0) {
          return false;
        }
      }
      return true;
    },
  });
  // Only observe active workspace changes once a target is remembered so cold
  // start does not add an extra early subscription, while Personal <-> Team
  // switches immediately re-resolve the collapsed Router's status target.
  const activeWorkspace = useActiveWorkspace(Boolean(target) && shouldBootstrap);
  const activeWorkspaceId =
    activeWorkspace?.status === "ready" ? activeWorkspace.workspace?.id : undefined;
  const targetMatchesActive =
    Boolean(target) &&
    (!activeWorkspaceId || target!.workspaceId === activeWorkspaceId);

  if (targetMatchesActive || !shouldBootstrap) return null;
  return <ResolveHomeConversationTarget />;
}

function ResolveHomeConversationTarget() {
  const registry = useChatRegistry();
  // Background resolution must not rescope the visible route: activating the
  // resolved default Workspace would rip a multi-Workspace user's selected
  // Workspace out from under /tasks and every other active-Workspace
  // subscriber. Only the identifiers are remembered here.
  const { state } = useWorkspaceChat({ activateWorkspace: false });

  useLayoutEffect(() => {
    if (state.status !== "ready") return;
    registry.rememberHomeConversationTarget(
      state.workspaceId,
      state.groupId,
      state.conversation.id,
      state.conversation
    );
  }, [registry, state]);

  return null;
}
