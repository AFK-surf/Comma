import type { ChatMessage } from "@comma/core/chat";
import { act, render } from "@testing-library/react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  findActiveRouterComposerEditor,
  useSyncRouterCreatedTasks,
} from "../useSyncRouterCreatedTasks";

const callMock = vi.fn().mockResolvedValue(undefined);

vi.mock("@comma/core-client", () => ({
  useCall: () => callMock,
}));

function makeAssistantTaskMessage(
  messageId: string,
  taskConversationIds: readonly string[]
): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId,
    parts: taskConversationIds.map((conversationId) => ({
      kind: "inline-task" as const,
      task: { conversationId, title: conversationId, unavailable: false },
    })),
    refs: [],
    role: "assistant",
    source: "server",
    status: "completed",
    text: "",
  };
}

function SyncProbe(props: Parameters<typeof useSyncRouterCreatedTasks>[0]) {
  useSyncRouterCreatedTasks(props);
  return null;
}

describe("findActiveRouterComposerEditor", () => {
  beforeEach(() => {
    document.body.innerHTML = "";
  });

  it("prefers the open floating Router composer over an earlier paused kept-alive Home composer", () => {
    document.body.innerHTML = `
      <div data-comma-surface-paused="true">
        <div class="comma-chat-composer-frame">
          <div id="home-editor" contenteditable="true"></div>
        </div>
      </div>
      <section data-testid="floating-router-window" data-open="true">
        <div class="comma-chat-composer-frame">
          <div id="floating-editor" contenteditable="true"></div>
        </div>
      </section>
    `;

    expect(findActiveRouterComposerEditor()?.id).toBe("floating-editor");
  });

  it("selects the active Home composer when the floating Router is closed", () => {
    document.body.innerHTML = `
      <div data-comma-surface-paused="false">
        <div class="comma-chat-composer-frame">
          <div id="home-editor" contenteditable="true"></div>
        </div>
      </div>
      <section data-testid="floating-router-window" data-open="false">
        <div class="comma-chat-composer-frame">
          <div id="floating-editor" contenteditable="true"></div>
        </div>
      </section>
    `;

    expect(findActiveRouterComposerEditor()?.id).toBe("home-editor");
  });

  it("returns null when Home is paused and the floating Router is closed", () => {
    document.body.innerHTML = `
      <div data-comma-surface-paused="true">
        <div class="comma-chat-composer-frame">
          <div id="home-editor" contenteditable="true"></div>
        </div>
      </div>
    `;

    expect(findActiveRouterComposerEditor()).toBeNull();
  });
});

describe("useSyncRouterCreatedTasks", () => {
  beforeEach(() => {
    callMock.mockClear();
  });

  it("hydrates existing task refs silently and refreshes only newly created task refs", () => {
    const existing = makeAssistantTaskMessage("msg-1", ["task-existing"]);
    const created = makeAssistantTaskMessage("msg-2", ["task-new"]);

    const view = render(
      <SyncProbe
        conversationId="conv-home"
        messages={[existing]}
        status="ready"
        workspaceId="ws-1"
      />
    );

    expect(callMock).not.toHaveBeenCalled();

    act(() => {
      view.rerender(
        <SyncProbe
          conversationId="conv-home"
          messages={[existing, created]}
          status="ready"
          workspaceId="ws-1"
        />
      );
    });

    expect(callMock).toHaveBeenCalledTimes(1);
    expect(callMock).toHaveBeenCalledWith("tasks.refresh", {
      conversations: ["task-new"],
      workspace: "ws-1",
    });
  });
});
