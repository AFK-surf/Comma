import type { AgentOAuthRequest } from "@comma/core-client";
import { renderHook, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { useAgentRequests } from "../useAgentRequests";

const request = (
  id: string,
  sourceMessageId: string | null,
  status: "pending" | "approved"
) =>
  ({
    createdAt: 1,
    expiresAt: 2_000_000_000_000,
    id,
    oauth: {
      alias: "github",
      authorizationUrl: "https://github.com/login/oauth/authorize?state=s",
      provider: "github",
      reason: "Reads the repository.",
      scopes: ["repo"],
    },
    outcome: null,
    sourceMessageId,
    status,
    type: "oauth_authorization",
  }) as AgentOAuthRequest;

/** The Router chat with thread replies folded: a thread's root, then a later turn of the chat's own. */
const chat = [
  { messageId: "root", role: "user", threadSummary: { replyCount: 2 } },
  { messageId: "ask", role: "user" },
  { messageId: "answer", role: "assistant" },
];

function requestsOf(threadsFolded: boolean) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "agentRequests"
        ? {
            requests: [
              // Raised in the thread by its root: the thread's first reply owns it, not the chat's later answer.
              request("cap_root", "root", "approved"),
              // Raised by a reply in the thread, still waiting on the person.
              request("cap_reply", "thread_reply", "pending"),
              // The chat's own turn.
              request("cap_chat", "ask", "approved"),
            ],
          }
        : undefined,
  });
  return renderHook(
    () =>
      useAgentRequests({
        conversationId: "cnv_router",
        groupId: "grp_1",
        live: true,
        messages: chat,
        threadsFolded,
      }),
    { wrapper: ({ children }) => core.wrap(children) }
  );
}

describe("the Router chat's request cards while threads are folded", () => {
  it("shows only the chat's own turns' requests, none of a thread's", async () => {
    const { result } = requestsOf(true);
    await waitFor(() => expect(result.current.cards).toBeDefined());
    expect(
      [...result.current.cards!.byReply].map(([id, items]) => [
        id,
        items.map((r) => r.id),
      ])
    ).toEqual([["answer", ["cap_chat"]]]);
    expect(result.current.tails).toEqual([]);
    expect(result.current.allRequests.map((r) => r.id)).toEqual([
      "cap_root",
      "cap_reply",
      "cap_chat",
    ]);
  });

  it("still exposes allRequests when every request belongs to a folded thread", async () => {
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "agentRequests"
          ? { requests: [request("cap_reply", "thread_reply", "pending")] }
          : undefined,
    });
    const { result } = renderHook(
      () =>
        useAgentRequests({
          conversationId: "cnv_router",
          groupId: "grp_1",
          live: true,
          messages: chat,
          threadsFolded: true,
        }),
      { wrapper: ({ children }) => core.wrap(children) }
    );
    await waitFor(() => expect(result.current.allRequests).toHaveLength(1));
    expect(result.current.cards).toBeUndefined();
    expect(result.current.requests).toEqual([]);
    expect(result.current.tails).toEqual([]);
    expect(result.current.allRequests.map((r) => r.id)).toEqual(["cap_reply"]);
  });
});
