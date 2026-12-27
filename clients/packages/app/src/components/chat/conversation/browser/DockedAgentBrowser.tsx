import { useCall } from "@comma/core-client";
import type { ChatSidebarAgentBrowserPage } from "../../../chat-sidebar/ChatSidebarContext";
import { AgentBrowserPanel } from "./AgentBrowserPanel";
import { markAgentBrowserClosed, setAgentBrowserPlace } from "./agentBrowserPlace";

/** An agent's browser as a Chat Sidebar tab; Pop out floats it over its chat again, in place of the tab. */
export function DockedAgentBrowser({
  page,
  onClose,
}: {
  page: ChatSidebarAgentBrowserPage;
  /** Closes the tab. */
  onClose: () => void;
}) {
  const call = useCall();
  return (
    <AgentBrowserPanel
      key={page.id}
      id={`agent-browser-${page.id}`}
      workspaceId={page.workspaceId}
      binding={page.binding}
      place="docked"
      onRefresh={() => {
        if (!page.participantId) return;
        void call("sessionBrowser.refresh", {
          workspace: page.workspaceId,
          conversation: page.conversationId,
          participant: page.participantId,
        }).catch(() => {});
      }}
      onClosed={() => {
        markAgentBrowserClosed(page.id, page.binding.updated_at);
        setAgentBrowserPlace(page.id, "closed");
        onClose();
      }}
      onPlace={(place) => {
        setAgentBrowserPlace(page.id, place);
        onClose();
      }}
    />
  );
}
