import { parseClientMessage, type TopicSpecs } from "@comma/core-kernel";
import { CoreClient, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import {
  TOPICS,
  type ChatAppendedValue,
  type VoiceCallValue,
} from "../src/contract.ts";
import type { VoiceCallSocketEvent } from "../src/host.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const KEYS = "/v1/comma/workspaces/wsp_1/voice-api-keys";
const BASE = "/v1/comma/groups/grp_1/conversations/cnv_home";
const OTHER = "/v1/comma/groups/grp_1/conversations/cnv_other";
const EVENTS = `${BASE}/events`;
const OTHER_EVENTS = `${OTHER}/events`;
const CREATED_KEY = {
  key_id: "gak_1",
  name: "Desktop call",
  prefix: "salix_vk_abc",
  status: "active",
  key: "salix_vk_secret",
  sessions_url: "wss://salix.example/v1/agent-groups/grp_1/voice/sessions",
};
const VALID_FILE = (name: string, size = 10, id = "b1") => ({
  type: "file",
  file_name: name,
  mime_type: "application/pdf",
  size,
  blob_ref: { uuid: id, hash: `h_${id}`, size },
});

describe("Core voice call_id and Home CallFileDelivery projection", () => {
  it("validates call-delivery chatView subscribe schema and projects only verified Home single-attachment agent messages", async () => {
    const parsed = parseClientMessage(
      {
        id: 1,
        subscribe: {
          topic: "chatView",
          surface: "call-delivery",
          workspace: "wsp_1",
          group: "grp_1",
          conversation: "cnv_home",
        },
      },
      TOPICS as unknown as TopicSpecs
    );
    expect(parsed).toMatchObject({ kind: "subscribe" });

    const host = new FakeHost();
    let listener: ((e: VoiceCallSocketEvent) => void) | null = null;
    const emitSocket = (e: VoiceCallSocketEvent) => listener?.(e);
    host.voiceCall = {
      command: () => undefined,
      listen: (next) => {
        listener = next;
      },
    };
    let shown: unknown[] = [
      {
        message_id: "m0",
        kind: "message",
        actor_type: "user",
        content: [{ type: "text", text: "Hi" }],
        created_at: 1,
      },
    ];
    let otherShown: unknown[] = [
      {
        message_id: "o0",
        kind: "message",
        actor_type: "user",
        content: [{ type: "text", text: "Other" }],
        created_at: 1,
      },
    ];
    host.api
      .on("GET", "/v1/comma/workspaces", {
        data: [{ id: "wsp_1", group_id: "grp_1", name: "Main" }],
      })
      .on("POST", "/v1/comma/groups/grp_1/assistant-chat", {
        id: "cnv_home",
        group_id: "grp_1",
        kind: "user_chat",
        title: "Home",
        status: "open",
      })
      .on("POST", KEYS, () => json(201, CREATED_KEY))
      .on("DELETE", `${KEYS}/gak_1`, { deleted: true })
      .onStream(EVENTS)
      .onStream(OTHER_EVENTS)
      .on("GET", BASE, () =>
        json(200, {
          group_id: "grp_1",
          id: "cnv_home",
          kind: "user_chat",
          title: "Home",
          status: "open",
          messages: shown,
        })
      )
      .on("GET", OTHER, () =>
        json(200, {
          group_id: "grp_1",
          id: "cnv_other",
          kind: "user_chat",
          title: "Other",
          status: "open",
          messages: otherShown,
        })
      );
    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let call: VoiceCallValue | undefined;
    let appended: ChatAppendedValue[] = [];
    client.subscribe(
      { topic: "voiceCall" } as Topic,
      (v) => {
        call = v as VoiceCallValue;
      },
      () => undefined
    );
    client.subscribe(
      { topic: "workspaceChat", workspace: "wsp_1" } as Topic,
      () => undefined,
      () => undefined
    );
    client.subscribe(
      { topic: "chatAppended" } as Topic,
      (v) => {
        appended = (v as { appended: ChatAppendedValue[] }).appended;
      },
      () => undefined
    );
    const stopHomeView = client.subscribe(
      {
        topic: "chatView",
        surface: "call-delivery",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_home",
      } as Topic,
      () => undefined,
      () => undefined
    );
    await client.call("chat.retain", {
      workspaceId: "wsp_1",
      groupId: "grp_1",
      conversationId: "cnv_other",
      subscriberId: "main:grp_1/cnv_other",
      leaseId: "00000000-0000-4000-8000-000000000002",
    });
    const time = host.time!;
    await time.pass(1_500);
    const arrive = async (...msgs: unknown[]) => {
      shown = [...shown, ...msgs];
      host.api.open(EVENTS)!.named("snapshot", {
        type: "snapshot",
        conversation_id: "cnv_home",
        group_id: "grp_1",
        status: "open",
        messages: shown,
      });
      await time.pass(100);
    };
    await arrive();

    // 1. Idle (no active call): O(1) early exit — no callFileDeliveries.
    await arrive({
      message_id: "m_idle",
      kind: "message",
      actor_type: "agent",
      agent_id: "agt_1",
      content: [VALID_FILE("a.pdf", 10, "b0")],
      created_at: 2,
      metadata: { voice_call_id: "vc_1" },
    });
    expect(appended.flatMap((a) => a.callFileDeliveries ?? [])).toEqual([]);

    // 2. Start call and receive session.started(call_id).
    const start = client.call("voiceCall.start", { workspace: "wsp_1" });
    await time.pass(100);
    await start;
    emitSocket({ kind: "open" });
    emitSocket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_1",
        resume_token: "rt_1",
      }),
    });
    await time.pass(50);
    expect(call?.callId).toBe("vc_1");

    // Reconnecting preserves callId.
    emitSocket({ kind: "closed", code: 1006, reason: "" });
    await time.pass(50);
    expect(call?.phase).toBe("reconnecting");
    expect(call?.callId).toBe("vc_1");

    // 3. Non-Home user_chat with matching voice_call_id is rejected (SCB-2).
    otherShown = [
      ...otherShown,
      {
        message_id: "m_other_chat",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [VALID_FILE("other.pdf", 10, "bo")],
        created_at: 3,
        metadata: { voice_call_id: "vc_1" },
      },
    ];
    host.api.open(OTHER_EVENTS)!.named("snapshot", {
      type: "snapshot",
      conversation_id: "cnv_other",
      group_id: "grp_1",
      status: "open",
      messages: otherShown,
    });
    await time.pass(100);
    expect(appended.flatMap((a) => a.callFileDeliveries ?? [])).toEqual([]);

    // 4. Matching single-attachment agent message -> emits CallFileDelivery;
    // mismatch, user, 2-file, missing agent_id, missing blob_ref, and file+local_file -> all rejected (SCB-1).
    await arrive(
      {
        message_id: "m_mismatch",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [VALID_FILE("wrong.pdf", 10, "b1")],
        created_at: 3,
        metadata: { voice_call_id: "vc_other" },
      },
      {
        message_id: "m_user",
        kind: "message",
        actor_type: "user",
        content: [VALID_FILE("u.pdf", 10, "b2")],
        created_at: 4,
        metadata: { voice_call_id: "vc_1" },
      },
      {
        message_id: "m_two",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [VALID_FILE("1.pdf", 10, "b3"), VALID_FILE("2.pdf", 10, "b4")],
        created_at: 5,
        metadata: { voice_call_id: "vc_1" },
      },
      {
        message_id: "m_no_agent",
        kind: "message",
        actor_type: "agent",
        content: [VALID_FILE("no_agent.pdf", 10, "b6")],
        created_at: 6,
        metadata: { voice_call_id: "vc_1" },
      },
      {
        message_id: "m_no_blob",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [
          {
            type: "file",
            file_name: "no_blob.pdf",
            mime_type: "application/pdf",
            size: 10,
          },
        ],
        created_at: 7,
        metadata: { voice_call_id: "vc_1" },
      },
      {
        message_id: "m_local_mix",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [
          VALID_FILE("mix.pdf", 10, "b7"),
          { type: "local_file", file_name: "local.txt", local_path: "/tmp/a.txt" },
        ],
        created_at: 8,
        metadata: { voice_call_id: "vc_1" },
      },
      {
        message_id: "m_ok",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        content: [
          { type: "text", text: "Here is your report." },
          VALID_FILE("report.pdf", 42, "b5"),
        ],
        created_at: 9,
        metadata: { voice_call_id: "vc_1" },
      }
    );

    const deliveries = appended.flatMap((a) => a.callFileDeliveries ?? []);
    expect(deliveries).toEqual([
      {
        groupId: "grp_1",
        conversationId: "cnv_home",
        messageId: "m_ok",
        voiceCallId: "vc_1",
        attachmentIndex: 1,
        fileName: "report.pdf",
        mimeType: "application/pdf",
        sizeBytes: 42,
      },
    ]);

    // 5. Hang-up clears callId to null.
    await client.call("voiceCall.end", {});
    await time.pass(50);
    expect(call?.callId).toBeNull();
    stopHomeView();
  });

  it("delivers first call file present in cold-start Home initial snapshot without emitting notices (SCB-3)", async () => {
    const host = new FakeHost();
    let listener: ((e: VoiceCallSocketEvent) => void) | null = null;
    const emitSocket = (e: VoiceCallSocketEvent) => listener?.(e);
    host.voiceCall = {
      command: () => undefined,
      listen: (next) => {
        listener = next;
      },
    };
    host.api
      .on("GET", "/v1/comma/workspaces", {
        data: [{ id: "wsp_1", group_id: "grp_1", name: "Main" }],
      })
      .on("POST", "/v1/comma/groups/grp_1/assistant-chat", {
        id: "cnv_home",
        group_id: "grp_1",
        kind: "user_chat",
        title: "Home",
        status: "open",
      })
      .on("POST", KEYS, () => json(201, CREATED_KEY))
      .on("DELETE", `${KEYS}/gak_1`, { deleted: true })
      .onStream(EVENTS)
      .on("GET", BASE, () =>
        json(200, {
          group_id: "grp_1",
          id: "cnv_home",
          kind: "user_chat",
          title: "Home",
          status: "open",
          messages: [
            {
              message_id: "m_cold",
              kind: "message",
              actor_type: "agent",
              agent_id: "agt_1",
              content: [VALID_FILE("first.pdf", 21, "bc1")],
              created_at: 10,
              metadata: { voice_call_id: "vc_cold" },
            },
          ],
        })
      );
    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let appended: ChatAppendedValue[] = [];
    client.subscribe(
      { topic: "workspaceChat", workspace: "wsp_1" } as Topic,
      () => undefined,
      () => undefined
    );
    client.subscribe(
      { topic: "chatAppended" } as Topic,
      (v) => {
        appended = (v as { appended: ChatAppendedValue[] }).appended;
      },
      () => undefined
    );
    const time = host.time!;
    await time.pass(200);
    // Start & connect call BEFORE opening Home chat.
    const start = client.call("voiceCall.start", { workspace: "wsp_1" });
    await time.pass(100);
    await start;
    emitSocket({ kind: "open" });
    emitSocket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_cold",
        resume_token: "rt_c",
      }),
    });
    await time.pass(50);

    // Now open Home chat cold: initial snapshot already contains m_cold.
    const stopView = client.subscribe(
      {
        topic: "chatView",
        surface: "call-delivery",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_home",
      } as Topic,
      () => undefined,
      () => undefined
    );
    await time.pass(500);
    expect(appended.flatMap((a) => a.notices)).toEqual([]);
    expect(appended.flatMap((a) => a.callFileDeliveries ?? [])).toEqual([
      {
        groupId: "grp_1",
        conversationId: "cnv_home",
        messageId: "m_cold",
        voiceCallId: "vc_cold",
        attachmentIndex: 0,
        fileName: "first.pdf",
        mimeType: "application/pdf",
        sizeBytes: 21,
      },
    ]);
    stopView();
  });

  it("suppresses local notice for a muted Router thread reply without dropping active voice call file delivery", async () => {
    const host = new FakeHost();
    let listener: ((e: VoiceCallSocketEvent) => void) | null = null;
    const emitSocket = (e: VoiceCallSocketEvent) => listener?.(e);
    host.voiceCall = {
      command: () => undefined,
      listen: (next) => {
        listener = next;
      },
    };
    const initialMessages = [
      {
        message_id: "root_1",
        kind: "message",
        actor_type: "user",
        content: [{ type: "text", text: "Root question" }],
        created_at: 1,
        seq: 1,
      },
    ];
    host.api
      .on("GET", "/v1/comma/workspaces", {
        data: [{ id: "wsp_1", group_id: "grp_1", name: "Main" }],
      })
      .on("POST", "/v1/comma/groups/grp_1/assistant-chat", {
        id: "cnv_home",
        group_id: "grp_1",
        kind: "user_chat",
        title: "Home",
        status: "open",
      })
      .on("POST", KEYS, () => json(201, CREATED_KEY))
      .on("DELETE", `${KEYS}/gak_1`, { deleted: true })
      .onStream(EVENTS)
      .on("GET", BASE, () =>
        json(200, {
          group_id: "grp_1",
          id: "cnv_home",
          kind: "user_chat",
          title: "Home",
          status: "open",
          messages: initialMessages,
        })
      );

    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let appended: ChatAppendedValue[] = [];
    client.subscribe(
      { topic: "workspaceChat", workspace: "wsp_1" } as Topic,
      () => undefined,
      () => undefined
    );
    client.subscribe(
      { topic: "chatAppended" } as Topic,
      (v) => {
        appended = (v as { appended: ChatAppendedValue[] }).appended;
      },
      () => undefined
    );
    const stopView = client.subscribe(
      {
        topic: "chatView",
        surface: "call-delivery",
        workspace: "wsp_1",
        group: "grp_1",
        conversation: "cnv_home",
      } as Topic,
      () => undefined,
      () => undefined
    );

    const time = host.time!;
    await time.pass(1_500);
    host.api.open(EVENTS)!.named("snapshot", {
      type: "snapshot",
      conversation_id: "cnv_home",
      group_id: "grp_1",
      status: "open",
      messages: initialMessages,
    });
    await time.pass(100);

    const start = client.call("voiceCall.start", { workspace: "wsp_1" });
    await time.pass(100);
    await start;
    emitSocket({ kind: "open" });
    emitSocket({
      kind: "message",
      text: JSON.stringify({
        type: "session.started",
        call_id: "vc_muted",
        resume_token: "rt_muted",
      }),
    });
    await time.pass(50);

    // Emit muted Router thread reply containing text + voice call file attachment.
    host.api.open(EVENTS)!.named("message", {
      type: "message",
      conversation_id: "cnv_home",
      group_id: "grp_1",
      message: {
        message_id: "m_muted_call_file",
        kind: "message",
        actor_type: "agent",
        agent_id: "agt_1",
        thread_root_message_id: "root_1",
        content: [
          { type: "text", text: "Here is the muted thread report." },
          VALID_FILE("muted-report.pdf", 88, "bm1"),
        ],
        created_at: 20,
        seq: 2,
        metadata: { voice_call_id: "vc_muted" },
      },
      thread_summary: {
        root_message_id: "root_1",
        root_seq: 1,
        reply_count: 1,
        last_reply_seq: 2,
        last_reply_message_id: "m_muted_call_file",
        last_reply_at: 20,
        participants: [],
        has_pending_card: false,
        unread: true,
        muted: true,
        read_seq: 1,
      },
    });
    await time.pass(100);

    expect(appended.flatMap((a) => a.notices)).toEqual([]);
    expect(appended.flatMap((a) => a.callFileDeliveries ?? [])).toEqual([
      {
        groupId: "grp_1",
        conversationId: "cnv_home",
        messageId: "m_muted_call_file",
        voiceCallId: "vc_muted",
        attachmentIndex: 1,
        fileName: "muted-report.pdf",
        mimeType: "application/pdf",
        sizeBytes: 88,
      },
    ]);
    stopView();
  });
});
