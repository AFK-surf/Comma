import { CoreClient } from "@comma/core-kernel/client";
import type { ChatViewValue } from "../../src/contract.ts";
import { TASK_TURN_FAILED } from "../../src/chat/model/turnFailure.ts";
import { readKeptPreparedConversation } from "../../src/chat/persist.ts";
import {
  FakeHost,
  inProcessOpener,
  signedIn,
  startTestCore,
} from "../../src/testing/index.ts";
import { chatMessageSchema } from "@comma/chat-contract";
import { describe, expect, it } from "vitest";

const base = "/v1/comma/groups/grp_1/conversations/cnv_1";
const events = `${base}/events`;
const groupEvents = "/v1/comma/groups/grp_1/conversations/events";
const view = {
  topic: "chatView" as const,
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
};

const rawWorker429Text =
  "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 429). Nothing more will happen on this Task until it receives a new message.";

const taskConversation = (messages: unknown[]) => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "agent_task",
  title: "Task",
  status: "failed",
  messages,
});

describe("persist cache invalidation for pre-fix worker_task_failure transcripts", () => {
  it("skips prewarm, drops stale ranges/messages, preserves draft & pending, and re-fetches full transcript", async () => {
    const host = new FakeHost();
    host.api
      .on(
        "GET",
        base,
        taskConversation([
          {
            message_id: "m1",
            seq: 1,
            kind: "message",
            actor_type: "agent",
            metadata: {
              worker_task_failure: true,
              worker_task_failure_detail: {
                reason: "rate_limit",
                http_status: 429,
                cause: "LLM provider returned HTTP 429",
              },
            },
            content: [{ type: "text", text: rawWorker429Text }],
            created_at: 1,
          },
        ])
      )
      .onStream(events)
      .onStream(groupEvents);

    const firstCore = startTestCore(host);
    firstCore.observeSession(signedIn());
    const firstClient = new CoreClient(inProcessOpener(firstCore, host, "win_main"), {
      schedule: () => undefined,
    });
    firstClient.subscribe(
      view,
      () => undefined,
      () => undefined
    );
    await host.time!.pass(1_500);

    // Rewrite persisted cache to simulate an older core: canonical: true, NO workerFailureParsed,
    // raw English assistant message without TASK_TURN_FAILED, stale ranges & etag, plus draft & pending.
    const account = firstCore.session.current()!;
    const keptDoc = structuredClone(
      account.doc<Record<string, unknown>>("chat:grp_1/cnv_1")!.value
    );
    keptDoc.canonical = true;
    delete keptDoc.workerFailureParsed;
    keptDoc.etag = '"pre-fix-worker-etag"';
    keptDoc.ranges = [[1, 1]];
    account.putDoc("chat:grp_1/cnv_1", keptDoc, 0);
    const existingMessages = account.items<Record<string, unknown>>(
      "chatMessages:grp_1/cnv_1"
    );
    expect(existingMessages?.length).toBeGreaterThanOrEqual(1);
    const staleMessage = structuredClone(existingMessages![0]!);
    delete staleMessage.messageType;
    delete staleMessage.turnFailed;
    staleMessage.text = rawWorker429Text;
    expect(chatMessageSchema.safeParse(staleMessage).success).toBe(true);
    account.putItems("chatMessages:grp_1/cnv_1", [staleMessage], (m) =>
      String(m.messageId)
    );
    account.putDoc("chatDraft:grp_1/cnv_1", "retry please", 0);
    account.putDoc(
      "chatPending:grp_1/cnv_1",
      [
        {
          clientRequestId: "req_pending_1",
          text: "queued follow-up",
          createdAt: 2,
          status: "failed",
          error: "Send failed",
        },
      ],
      0
    );

    // 1. Prewarm skips the stale worker failure cache.
    expect(
      readKeptPreparedConversation(
        account,
        { groupId: "grp_1", conversationId: "cnv_1" },
        24
      )
    ).toBeUndefined();

    // 2. Re-open on a fresh core while holding GET: draft and pending are preserved,
    //    stale serverMessages are dropped (not shown as raw English), and full GET is issued without after_seq.
    firstClient.close();
    firstCore.runner.shutdown();

    const release = host.api.hold("GET", base);
    const secondCore = startTestCore(host);
    secondCore.observeSession(signedIn());
    const secondClient = new CoreClient(inProcessOpener(secondCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let shown: ChatViewValue | undefined;
    secondClient.subscribe(
      view,
      (value) => (shown = value as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(50);

    expect(shown?.state?.draft).toBe("retry please");
    expect(shown?.state?.pending).toMatchObject([
      { clientRequestId: "req_pending_1", text: "queued follow-up" },
    ]);
    expect(shown?.state?.messages.some((m) => m.messageId === "m1")).toBe(false);

    // Release GET: verify full fetch (no after_seq) and structured TASK_TURN_FAILED parsing + workerFailureParsed: true.
    release();
    await host.time!.pass(1_500);

    const gets = host.api.seen("GET", base);
    const latestGet = gets[gets.length - 1]!;
    expect(latestGet.path).not.toContain("after_seq=");

    const parsed = shown?.state?.messages.find((m) => m.messageId === "m1");
    expect(parsed?.messageType).toBe(TASK_TURN_FAILED);
    expect(parsed?.turnFailed).toEqual({
      reason: "rate_limit",
      code: "worker_rate_limit",
      error: "HTTP 429",
    });

    const upgradedAccount = secondCore.session.current()!;
    expect(
      upgradedAccount.doc<{ workerFailureParsed?: true }>("chat:grp_1/cnv_1")?.value
        .workerFailureParsed
    ).toBe(true);

    // 3. Once workerFailureParsed: true is stamped, prewarm succeeds even if raw English text remained.
    const stampedDoc = structuredClone(
      upgradedAccount.doc<Record<string, unknown>>("chat:grp_1/cnv_1")!.value
    );
    stampedDoc.workerFailureParsed = true;
    upgradedAccount.putDoc("chat:grp_1/cnv_1", stampedDoc, 0);
    expect(
      readKeptPreparedConversation(
        upgradedAccount,
        { groupId: "grp_1", conversationId: "cnv_1" },
        24
      )
    ).toBeDefined();

    secondClient.close();
    secondCore.close();
  });

  it("does not invalidate normal conversations without raw worker failure text", async () => {
    const host = new FakeHost();
    host.api
      .on(
        "GET",
        base,
        taskConversation([
          {
            message_id: "m_ok",
            seq: 1,
            kind: "message",
            actor_type: "agent",
            content: [{ type: "text", text: "All done." }],
            created_at: 1,
          },
        ])
      )
      .onStream(events)
      .onStream(groupEvents);

    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
      schedule: () => undefined,
    });
    client.subscribe(
      view,
      () => undefined,
      () => undefined
    );
    await host.time!.pass(1_500);

    const account = core.session.current()!;
    const keptDoc = structuredClone(
      account.doc<Record<string, unknown>>("chat:grp_1/cnv_1")!.value
    );
    delete keptDoc.workerFailureParsed;
    account.putDoc("chat:grp_1/cnv_1", keptDoc, 0);

    const prepared = readKeptPreparedConversation(
      account,
      { groupId: "grp_1", conversationId: "cnv_1" },
      24
    );
    expect(prepared?.messages).toHaveLength(1);
    expect(prepared?.messages[0]?.text).toBe("All done.");

    client.close();
    core.close();
  });
});
