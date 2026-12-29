import { cleanup, render } from "@comma/test-utils/render";
import type { ChatAssistantDraft, ChatMessage } from "@comma/core/chat";
import { afterEach, describe, expect, it, vi } from "vitest";
import { buildConversationLayout } from "../../layout/conversationLayout";
import { useReplyChainHighlight } from "../useReplyChainHighlight";
import { useThreadRelationships } from "../useThreadRelationships";
import type { RowRelationshipProps } from "../messageRelationships";

afterEach(() => {
  cleanup();
});

function Probe({
  messages,
  assistantDraft,
  onResult,
}: {
  messages: ChatMessage[];
  assistantDraft?: ChatAssistantDraft | undefined;
  onResult: (
    props: RowRelationshipProps,
    replies: ReadonlyMap<string, { targetId: string; presentation: "line" | "preview" }>
  ) => void;
}) {
  const canonicalLayout = buildConversationLayout(
    messages,
    assistantDraft,
    "conversation"
  );
  const replyChain = useReplyChainHighlight("test-scope");
  const { relationships, rowRelationshipProps } = useThreadRelationships({
    assistantDraft,
    canonicalLayout,
    conversationId: "conv-1",
    conversationKind: "user_chat",
    defaultAssistantActorRole: "router",
    draftTimestamped: false,
    follow: { stopFollowing: vi.fn() },
    history: {
      historyBoundaryMessageId: undefined,
      loadReplyTarget: vi.fn(async () => undefined),
      messages,
    },
    live: true,
    replyChain,
    revealTurn: vi.fn(),
    turnWindow: { visibleCanonicalTurns: canonicalLayout.turns },
  });
  const targetId = assistantDraft?.draftId ?? messages.at(-1)?.messageId;
  onResult(rowRelationshipProps(targetId), relationships.replies);
  return null;
}

describe("useThreadRelationships (R2 P1-B)", () => {
  it("keeps unthreaded multi-bubble streaming draft consecutive (6px) with zero quote preview flicker on commit", () => {
    const u1: ChatMessage = {
      messageId: "u1",
      role: "user",
      text: "run check",
      createdAt: 1_700_000_000_000,
      createdBy: "u-1",
      attachments: [],
      refs: [],
      delivery: "sent",
      source: "server",
    };
    const a1: ChatMessage = {
      messageId: "a1",
      role: "assistant",
      actorRole: "router",
      actorId: "ag-router",
      text: "first bubble",
      createdAt: 1_700_000_002_000,
      attachments: [],
      refs: [],
      delivery: "sent",
      source: "server",
    };
    const draft: ChatAssistantDraft = {
      conversationId: "conv-1",
      draftId: "draft-1",
      responseKey: "rk-1",
      sourceMessageIds: ["u1"],
      status: "streaming",
      text: "second bubble streaming...",
    };
    const a2: ChatMessage = {
      messageId: "a2",
      role: "assistant",
      actorRole: "router",
      actorId: "ag-router",
      text: "second bubble committed",
      createdAt: 1_700_000_005_000,
      attachments: [],
      refs: [],
      delivery: "sent",
      source: "server",
    };

    let streamingProps: RowRelationshipProps | undefined;
    const view = render(
      <Probe
        messages={[u1, a1]}
        assistantDraft={draft}
        onResult={(props) => {
          streamingProps = props;
        }}
      />
    );
    expect(streamingProps?.messageGap).toBe("consecutive");
    expect(streamingProps?.replyPreviewTargetId).toBeUndefined();

    let committedProps: RowRelationshipProps | undefined;
    view.rerender(
      <Probe
        messages={[u1, a1, a2]}
        assistantDraft={undefined}
        onResult={(props) => {
          committedProps = props;
        }}
      />
    );
    expect(committedProps?.messageGap).toBe("consecutive");
    expect(committedProps?.replyPreviewTargetId).toBeUndefined();
  });

  it("preserves streaming reply line for a direct reply to a user message before completion", () => {
    const u1: ChatMessage = {
      messageId: "user-1",
      role: "user",
      text: "Please explain how the reply should appear.",
      createdAt: 1_700_000_000_000,
      attachments: [],
      refs: [],
      delivery: "sent",
      source: "server",
    };
    const draft: ChatAssistantDraft = {
      conversationId: "conv-1",
      draftId: "draft-1",
      responseKey: "rk-direct",
      sourceMessageIds: ["user-1"],
      status: "streaming",
      text: "First words",
    };
    let replyEntry: { targetId: string; presentation: "line" | "preview" } | undefined;
    let streamingProps: RowRelationshipProps | undefined;
    render(
      <Probe
        messages={[u1]}
        assistantDraft={draft}
        onResult={(props, replies) => {
          streamingProps = props;
          replyEntry = replies.get("draft-1");
        }}
      />
    );
    expect(replyEntry).toEqual(
      expect.objectContaining({ targetId: "user-1", presentation: "line" })
    );
    expect(streamingProps?.messageGap).toBe("related");
  });
});
