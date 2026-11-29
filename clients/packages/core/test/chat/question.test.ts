// An Agent's question card in a window's view (`chatView`): drawn from its `question` block, answered with one
// message in the person's words, and closed by whatever the person says next.
import { CoreClient } from "@comma/core-kernel/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { ChatQuestionPart } from "@comma/chat-contract";
import type { ChatAppendedValue, ChatViewValue } from "../../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../../src/testing/index.ts";

const base = "/v1/comma/groups/grp_1/conversations/cnv_1";
const files = "/v1/comma/groups/grp_1/files";
const file = (name: string) => ({
  name,
  size: 3,
  bytes: new Uint8Array([1, 2, 3]),
});

const events = `${base}/events`;
const view = {
  topic: "chatView",
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
};
const named = {
  workspace: "wsp_1",
  group: "grp_1",
  conversation: "cnv_1",
  surface: "win_main",
};

const asked = {
  message_id: "m1",
  seq: 1,
  kind: "message",
  actor_type: "agent",
  agent_id: "agt_1",
  created_at: 1,
  content: [
    { type: "text", text: "下周三两个会撞了。" },
    {
      type: "question",
      prompt: "这两个会怎么处理？",
      choices: [
        { id: "c1", label: "挪到周四", reply: "把同步会挪到周四。", recommended: true },
        { id: "c2", label: "两个都参加" },
      ],
      multi_select: false,
      allow_other: true,
    },
    {
      type: "text",
      text: "这两个会怎么处理？\n\n1. 挪到周四\n2. 两个都参加",
      fallback_for: "question",
    },
  ],
};

const answer = (seq: number, choiceIds: string[], text: string) => ({
  message_id: `m${seq}`,
  seq,
  kind: "message",
  actor_type: "user",
  created_at: seq,
  client_request_id: "question-answer:m1",
  reply_to_message_id: "m1",
  content: [
    { type: "text", text },
    { type: "question_answer", question_message_id: "m1", choice_ids: choiceIds },
  ],
});

const detail = (messages: unknown[]) => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "user_chat",
  title: "Thread",
  status: "open",
  messages,
});
const snapshot = (messages: unknown[]) => ({
  type: "snapshot",
  conversation_id: "cnv_1",
  group_id: "grp_1",
  status: "open",
  messages,
});

function setup() {
  const host = new FakeHost();
  host.api
    .onStream(events)
    .onStream("/v1/comma/groups/grp_1/conversations/events")
    .on("GET", base, detail([asked]));
  const core = startTestCore(host);
  core.observeSession(signedIn());
  const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
    schedule: () => undefined,
  });
  let value: ChatViewValue | undefined;
  client.subscribe(
    view,
    (v) => (value = v as ChatViewValue),
    () => undefined
  );
  const question = () => {
    const [shown, server] = [value!.state!.messages, value!.state!.serverMessages].map(
      (messages) =>
        messages
          .find((m) => m.messageId === "m1")!
          .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!
    );
    // The native clients draw rows from the server's messages: the card says the same there.
    expect(server!.state).toEqual(shown!.state);
    return shown!;
  };
  return {
    host,
    client,
    time: host.time!,
    state: () => value!.state!,
    question,
    stream: () => host.api.open(events)!,
  };
}

describe("an Agent's question card", () => {
  afterEach(() => vi.unstubAllGlobals());

  it("draws the card in place of its plain-text version, and answers it in the person's words", async () => {
    const t = setup();
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);

    const message = t.state().messages.find((m) => m.messageId === "m1")!;
    expect(message.parts!.map((part) => part.kind)).toEqual(["markdown", "question"]);
    expect(t.question()).toMatchObject({
      prompt: "这两个会怎么处理？",
      multiSelect: false,
      allowOther: true,
      state: { status: "open" },
    });

    t.host.api.on("POST", `${base}/messages`, () =>
      json(200, detail([asked, answer(2, ["c1"], "把同步会挪到周四。")]))
    );
    const release = t.host.api.hold("POST", `${base}/messages`);
    const answering = t.client.call("chatView.answerQuestion", {
      ...named,
      questionMessageId: "m1",
      choiceIds: ["c1"],
    });
    await t.time.pass(100);
    expect(t.question().state).toEqual({ status: "sending", choiceIds: ["c1"] });
    expect(t.host.api.seen("POST", `${base}/messages`)[0]!.body).toMatchObject({
      client_request_id: "question-answer:m1",
      reply_to_message_id: "m1",
      message: {
        content: [
          { type: "text", text: "把同步会挪到周四。" },
          { type: "question_answer", question_message_id: "m1", choice_ids: ["c1"] },
        ],
      },
    });

    release();
    await answering;
    await t.time.pass(100);
    expect(t.question().state).toEqual({ status: "answered", choiceIds: ["c1"] });
  });

  it("closes as answered in the chat as soon as the person writes there instead", async () => {
    const t = setup();
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);

    t.host.api.hold("POST", `${base}/messages`);
    void t.client.call("chatView.send", { ...named, text: "周四我也不行，改到下周一" });
    await t.time.pass(100);
    expect(t.question().state).toEqual({ status: "replied" });
  });

  it("lets the card's images go when the person writes in the chat instead", async () => {
    const t = setup();
    const path = `/uploads/${"p".repeat(22)}-photo.png`;
    t.host.api.on("POST", files, { name: "photo.png", path, size: 3 });
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);
    await t.client.call("chatView.attach", {
      ...named,
      questionMessageId: "m1",
      files: [{ name: "photo.png", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    await t.time.pass(100);
    expect(t.state().questionAttachments?.m1).toHaveLength(1);

    t.host.api.hold("POST", `${base}/messages`);
    void t.client.call("chatView.send", { ...named, text: "周四我也不行，改到下周一" });
    await t.time.pass(100);
    expect(t.question().state).toEqual({ status: "replied" });
    expect(t.state().questionAttachments).toBeUndefined();
  });

  it("shows the answer another device gave first when this device's answer is refused", async () => {
    const t = setup();
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);

    t.host.api.on("POST", `${base}/messages`, () => json(409, { error: "conflict" }));
    await t.client
      .call("chatView.answerQuestion", {
        ...named,
        questionMessageId: "m1",
        choiceIds: ["c1"],
      })
      .catch(() => undefined);
    await t.time.pass(100);
    expect(t.question().state.status).toBe("failed");

    t.stream().named("snapshot", snapshot([asked, answer(2, ["c2"], "两个都参加")]));
    await t.time.pass(100);
    expect(t.question().state).toEqual({ status: "answered", choiceIds: ["c2"] });
    expect(t.state().pending).toEqual([]);
  });

  it("answers several choices in the person's words without Intl.ListFormat, which Hermes lacks", async () => {
    // The Android and iOS apps run the core in Hermes, whose Intl has no ListFormat. (Intl's members are not
    // enumerable, so a spread copy would take away all of Intl, not ListFormat alone.)
    vi.stubGlobal("Intl", Object.create(Intl, { ListFormat: { value: undefined } }));
    const multi = {
      ...asked,
      content: asked.content.map((block) =>
        block.type === "question" ? { ...block, multi_select: true } : block
      ),
    };
    const t = setup();
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([multi]));
    await t.time.pass(100);

    t.host.api.hold("POST", `${base}/messages`);
    void t.client.call("chatView.answerQuestion", {
      ...named,
      questionMessageId: "m1",
      choiceIds: ["c1", "c2"],
      other: "周四下午更好",
    });
    await t.time.pass(100);
    expect(t.question().state).toEqual({
      status: "sending",
      choiceIds: ["c1", "c2"],
      other: "周四下午更好",
    });
    expect(t.host.api.seen("POST", `${base}/messages`)[0]!.body).toMatchObject({
      message: {
        content: [
          { type: "text", text: "挪到周四, 两个都参加\n\n周四下午更好" },
          {
            type: "question_answer",
            question_message_id: "m1",
            choice_ids: ["c1", "c2"],
            other: "周四下午更好",
          },
        ],
      },
    });
  });

  it("sends an answer that failed again with the images added to the card", async () => {
    const t = setup();
    const path = `/uploads/${"p".repeat(22)}-photo.png`;
    t.host.api.on("POST", files, { name: "photo.png", path, size: 3 });
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);

    await t.client.call("chatView.attach", {
      ...named,
      questionMessageId: "m1",
      files: [{ name: "photo.png", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
    });
    await t.time.pass(100);
    expect(t.state().questionAttachments?.m1).toMatchObject([
      { name: "photo.png", path, status: "uploaded" },
    ]);

    t.host.api.on("POST", `${base}/messages`, () =>
      json(503, { error: "unavailable" })
    );
    const answerWithImage = () =>
      t.client
        .call("chatView.answerQuestion", {
          ...named,
          questionMessageId: "m1",
          choiceIds: [],
          other: "",
        })
        .catch(() => undefined);
    await answerWithImage();
    await t.time.pass(100);
    expect(t.question().state.status).toBe("failed");
    // The card still holds the image, so its retry sends it.
    expect(t.state().questionAttachments?.m1).toMatchObject([
      { name: "photo.png", path },
    ]);

    t.host.api.on("POST", `${base}/messages`, () =>
      json(200, detail([asked, answer(2, [], `![photo.png](${path})`)]))
    );
    await answerWithImage();
    await t.time.pass(100);
    const sent = t.host.api.seen("POST", `${base}/messages`);
    expect(sent).toHaveLength(2);
    expect(JSON.stringify(sent[1]!.body)).toContain(path);
    expect(t.state().questionAttachments).toBeUndefined();
  });

  it.each(["uploaded", "failed"] as const)(
    "answers picks alone when the person left Other, without its %s image",
    async (status) => {
      const t = setup();
      const path = `/uploads/${"p".repeat(22)}-private.png`;
      t.host.api.on("POST", files, () =>
        status === "uploaded"
          ? json(200, { name: "private.png", path, size: 3 })
          : json(503, { error: "unavailable" })
      );
      await t.time.pass(1_500);
      t.stream().named("snapshot", snapshot([asked]));
      await t.time.pass(100);
      await t.client.call("chatView.attach", {
        ...named,
        questionMessageId: "m1",
        files: [{ name: "private.png", size: 3, bytes: new Uint8Array([1, 2, 3]) }],
      });
      await t.time.pass(100);
      expect(t.state().questionAttachments?.m1?.[0]?.status).toBe(status);

      t.host.api.on("POST", `${base}/messages`, () =>
        json(200, detail([asked, answer(2, ["c2"], "两个都参加")]))
      );
      // Every card leaves `other` out once the person picks a listed choice instead.
      await t.client.call("chatView.answerQuestion", {
        ...named,
        questionMessageId: "m1",
        choiceIds: ["c2"],
      });
      await t.time.pass(100);
      const sent = t.host.api.seen("POST", `${base}/messages`);
      expect(sent).toHaveLength(1);
      expect(JSON.stringify(sent[0]!.body)).not.toContain("private.png");
      expect(t.question().state).toEqual({ status: "answered", choiceIds: ["c2"] });
    }
  );

  it("keeps a card's images apart from the draft through attach, retry, removal and the answer", async () => {
    const t = setup();
    t.host.api.on("POST", files, () => json(503, { error: "unavailable" }));
    await t.time.pass(1_500);
    t.stream().named("snapshot", snapshot([asked]));
    await t.time.pass(100);
    await t.client.call("chatView.attach", { ...named, files: [file("draft.png")] });
    await t.client.call("chatView.attach", {
      ...named,
      questionMessageId: "m1",
      files: [file("card.png")],
    });
    await t.time.pass(100);
    const draft = t.state().draftAttachments[0]!;
    const card = t.state().questionAttachments!.m1![0]!;
    expect(draft.status).toBe("failed");
    expect(card.status).toBe("failed");
    t.host.api.on("POST", files, {
      name: "uploaded.png",
      path: `/uploads/${"p".repeat(22)}-uploaded.png`,
      size: 3,
    });
    await t.client.call("chatView.retryAttachment", {
      ...named,
      questionMessageId: "m1",
      attachmentId: card.id,
    });
    await t.time.pass(100);
    expect(t.state().questionAttachments!.m1![0]!.status).toBe("uploaded");
    expect(t.state().draftAttachments).toEqual([draft]);
    await t.client.call("chatView.removeAttachment", {
      ...named,
      questionMessageId: "m1",
      attachmentId: card.id,
    });
    await t.time.pass(100);
    expect(t.state().questionAttachments).toBeUndefined();
    expect(t.state().draftAttachments).toEqual([draft]);
    await t.client.call("chatView.retryAttachment", {
      ...named,
      attachmentId: draft.id,
    });
    await t.time.pass(100);
    expect(t.state().draftAttachments[0]!.status).toBe("uploaded");
    await t.client.call("chatView.attach", {
      ...named,
      questionMessageId: "m1",
      files: [file("card2.png")],
    });
    await t.time.pass(100);
    const heldDraft = t.state().draftAttachments;
    t.host.api.on("POST", `${base}/messages`, () =>
      json(200, detail([asked, answer(2, [], "image answer")]))
    );
    await t.client.call("chatView.answerQuestion", {
      ...named,
      questionMessageId: "m1",
      choiceIds: [],
      other: "",
    });
    await t.time.pass(100);
    expect(t.question().state.status).toBe("answered");
    expect(t.state().questionAttachments).toBeUndefined();
    expect(t.state().draftAttachments).toEqual(heldDraft);
    await t.client.call("chatView.removeAttachment", {
      ...named,
      attachmentId: draft.id,
    });
    await t.time.pass(100);
    expect(t.state().draftAttachments).toEqual([]);
  });

  it("sends a dismiss reply instead of 'you decide' when skip_behavior is dismiss", async () => {
    const dismissAsked = {
      ...asked,
      content: [
        { type: "text", text: "still.fail 卡片等待处理" },
        {
          type: "question",
          prompt: "需要改代码吗？",
          skip_behavior: "dismiss",
          choices: [
            { id: "c1", label: "顺便改掉" },
            { id: "c2", label: "不用改" },
          ],
          multi_select: false,
          allow_other: true,
        },
      ],
    };
    const host = new FakeHost();
    let postedBody: Record<string, unknown> | undefined;
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([dismissAsked]))
      .on("POST", `${base}/messages`, (req) => {
        postedBody = req.body as Record<string, unknown>;
        return json(
          200,
          detail([
            dismissAsked,
            {
              message_id: "m2",
              seq: 2,
              kind: "message",
              actor_type: "user",
              created_at: 2,
              reply_to_message_id: "m1",
              content: [
                { type: "text", text: "Dismissed." },
                {
                  type: "question_answer",
                  question_message_id: "m1",
                  choice_ids: [],
                  skipped: true,
                },
              ],
            },
          ])
        );
      });
    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
      schedule: () => undefined,
    });
    let value: ChatViewValue | undefined;
    client.subscribe(
      view,
      (v) => (value = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(1_500);
    host.api.open(events)!.named("snapshot", snapshot([dismissAsked]));
    await host.time!.pass(100);

    const card = value!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(card.skipBehavior).toBe("dismiss");

    await client.call("chatView.answerQuestion", {
      ...named,
      questionMessageId: "m1",
      choiceIds: [],
      skipped: true,
    });
    await host.time!.pass(100);

    const sentText = JSON.stringify(postedBody);
    expect(sentText).toContain("Dismissed.");
    expect(sentText).not.toContain("You decide");
  });

  it("folds a targeted card answered later without closing another open card", async () => {
    const q1 = {
      ...asked,
      message_id: "m1",
      seq: 1,
    };
    const q2 = {
      ...asked,
      message_id: "m2",
      seq: 2,
      created_at: 2,
    };
    const answerQ1 = {
      message_id: "m3",
      seq: 3,
      kind: "message",
      actor_type: "user",
      created_at: 3,
      reply_to_message_id: "m1",
      content: [
        { type: "text", text: "挪到周四" },
        {
          type: "question_answer",
          question_message_id: "m1",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    };
    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([q1, q2, answerQ1]));
    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
      schedule: () => undefined,
    });
    let value: ChatViewValue | undefined;
    client.subscribe(
      view,
      (v) => (value = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(1_500);
    host.api.open(events)!.named("snapshot", snapshot([q1, q2, answerQ1]));
    await host.time!.pass(100);

    const card1 = value!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    const card2 = value!
      .state!.messages.find((m) => m.messageId === "m2")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(card1.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    expect(card2.state).toEqual({ status: "open" });
  });

  it("keeps silent independent question answers on disk across restart without reopening the card", async () => {
    const independentCard = {
      ...asked,
      content: [
        asked.content[0],
        {
          ...(asked.content[1] as Record<string, unknown>),
          independent: true,
          skip_behavior: "dismiss",
        },
        asked.content[2],
      ],
    };
    const silentAnswer = {
      message_id: "m2",
      seq: 2,
      kind: "message",
      actor_type: "user",
      created_at: 2,
      client_request_id: "question-answer:m1",
      reply_to_message_id: "m1",
      content: [
        { type: "text", text: "挪到周四" },
        {
          type: "question_answer",
          question_message_id: "m1",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    };

    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([independentCard, silentAnswer]));

    const firstCore = startTestCore(host);
    firstCore.observeSession(signedIn());
    const firstClient = new CoreClient(inProcessOpener(firstCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let firstValue: ChatViewValue | undefined;
    firstClient.subscribe(
      view,
      (v) => (firstValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(1_500);

    const firstCard = firstValue!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(firstCard.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    expect(firstValue!.state!.messages.map((m) => m.messageId)).toEqual(["m1"]);
    expect(firstValue!.state!.serverMessages.map((m) => m.messageId)).toEqual(["m1"]);

    const account = firstCore.session.current()!;
    const keptItems = account.items<{ messageId: string }>("chatMessages:grp_1/cnv_1")!;
    expect(keptItems.map((m) => m.messageId)).toEqual(["m1", "m2"]);
    expect(
      account.doc<{ canonical?: boolean }>("chat:grp_1/cnv_1")?.value.canonical
    ).toBe(true);

    firstClient.close();
    firstCore.close();

    // Restart offline: the card must stay answered and the silent answer must stay hidden.
    host.api.on("GET", base, offline());
    const secondCore = startTestCore(host);
    secondCore.observeSession(signedIn());
    const secondClient = new CoreClient(inProcessOpener(secondCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let secondValue: ChatViewValue | undefined;
    secondClient.subscribe(
      view,
      (v) => (secondValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(100);

    const offlineCard = secondValue!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(offlineCard.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    expect(secondValue!.state!.messages.map((m) => m.messageId)).toEqual(["m1"]);
    expect(secondValue!.state!.serverMessages.map((m) => m.messageId)).toEqual(["m1"]);

    secondClient.close();
    secondCore.close();

    // Reconnecting with an incremental after_seq=2 response (no new messages) must keep the card answered.
    const seenResumedGets: string[] = [];
    host.api.on("GET", base, (req) => {
      seenResumedGets.push(req.path);
      return json(200, { ...detail([]), after_seq: 2 });
    });
    const thirdCore = startTestCore(host);
    thirdCore.observeSession(signedIn());
    const thirdClient = new CoreClient(inProcessOpener(thirdCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let thirdValue: ChatViewValue | undefined;
    thirdClient.subscribe(
      view,
      (v) => (thirdValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(200);
    expect(seenResumedGets.some((path) => path.includes("after_seq=2"))).toBe(true);
    const resumedCard = thirdValue!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(resumedCard.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    expect(thirdValue!.state!.messages.map((m) => m.messageId)).toEqual(["m1"]);
    thirdClient.close();
    thirdCore.close();
  });

  it("heals a pre-fix persisted cache that stripped silent question answers instead of reopening answered cards", async () => {
    const independentCard = {
      ...asked,
      content: [
        asked.content[0],
        {
          ...(asked.content[1] as Record<string, unknown>),
          independent: true,
          skip_behavior: "dismiss",
        },
        asked.content[2],
      ],
    };
    const silentAnswer = {
      message_id: "m2",
      seq: 2,
      kind: "message",
      actor_type: "user",
      created_at: 2,
      client_request_id: "question-answer:m1",
      reply_to_message_id: "m1",
      content: [
        { type: "text", text: "挪到周四" },
        {
          type: "question_answer",
          question_message_id: "m1",
          choice_ids: ["c1"],
          skipped: false,
        },
      ],
    };

    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([independentCard, silentAnswer]));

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

    // Simulate a pre-fix persisted cache on disk: no `canonical` flag, silent answer m2 missing,
    // stale etag present, `ranges` claiming [1, 2] was covered, plus a failed pending retry on m1.
    const account = firstCore.session.current()!;
    const keptDoc = structuredClone(
      account.doc<Record<string, unknown>>("chat:grp_1/cnv_1")!.value
    );
    delete keptDoc.canonical;
    keptDoc.etag = '"pre-fix-etag"';
    account.putDoc("chat:grp_1/cnv_1", keptDoc, 0);
    account.putDoc(
      "chatPending:grp_1/cnv_1",
      [
        {
          clientRequestId: "question-answer:m1",
          text: "5808 关了吧",
          createdAt: 3,
          status: "failed",
          error: "Send failed",
          replyToMessageId: "m1",
          questionAnswer: {
            questionMessageId: "m1",
            choiceIds: [],
            otherText: "5808 关了吧",
            skipped: false,
          },
        },
      ],
      0
    );
    const keptItems = account
      .items<{ messageId: string }>("chatMessages:grp_1/cnv_1")!
      .filter((m) => m.messageId !== "m2");
    account.putItems("chatMessages:grp_1/cnv_1", keptItems, (m) => m.messageId);
    firstClient.close();
    firstCore.runner.shutdown();

    // First launch offline past WRITE_MS: early flush must NOT wipe kept items or stamp canonical:true with stale etag.
    host.api.on("GET", base, offline());
    const offlineCore = startTestCore(host, { replays: false });
    offlineCore.observeSession(signedIn());
    const offlineClient = new CoreClient(
      inProcessOpener(offlineCore, host, "win_main"),
      {
        schedule: () => undefined,
      }
    );
    offlineClient.subscribe(
      view,
      () => undefined,
      () => undefined
    );
    await host.time!.pass(1_500);
    const offlineAccount = offlineCore.session.current()!;
    expect(
      offlineAccount.doc<{ canonical?: boolean }>("chat:grp_1/cnv_1")?.value.canonical
    ).toBeUndefined();
    expect(
      offlineAccount
        .items<{ messageId: string }>("chatMessages:grp_1/cnv_1")!
        .map((m) => m.messageId)
    ).toEqual(["m1"]);
    offlineClient.close();
    offlineCore.close();

    const seenGets: string[] = [];
    host.api.on("GET", base, (req) => {
      seenGets.push(req.path);
      return json(200, detail([independentCard, silentAnswer]));
    });

    // Online launch: must perform a full read (no after_seq), fold the card + failed pending,
    // clear stale etag, and NOT flood chatAppended with historical messages as new notifications.
    const secondCore = startTestCore(host, { replays: false });
    secondCore.observeSession(signedIn());
    const mainClient = new CoreClient(inProcessOpener(secondCore, host), {
      schedule: () => undefined,
    });
    const appendedBatches: ChatAppendedValue[][] = [];
    mainClient.subscribe(
      { topic: "chatAppended" },
      (v) => {
        const items = (v as { appended: ChatAppendedValue[] }).appended;
        if (items.length > 0) appendedBatches.push(items);
      },
      () => undefined
    );
    const secondClient = new CoreClient(inProcessOpener(secondCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let secondValue: ChatViewValue | undefined;
    secondClient.subscribe(
      view,
      (v) => (secondValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(1_500);

    expect(seenGets.length).toBeGreaterThan(0);
    expect(seenGets[0]).not.toContain("after_seq=");
    expect(appendedBatches).toEqual([]);
    expect(secondValue!.state!.pending).toEqual([]);
    const healedCard = secondValue!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(healedCard.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    const upgradedAccount = secondCore.session.current()!;
    const upgradedDoc = upgradedAccount.doc<{ canonical?: boolean; etag?: string }>(
      "chat:grp_1/cnv_1"
    )?.value;
    expect(upgradedDoc?.canonical).toBe(true);
    expect(upgradedDoc?.etag).toBeUndefined();
    expect(
      upgradedAccount
        .items<{ messageId: string }>("chatMessages:grp_1/cnv_1")!
        .map((m) => m.messageId)
    ).toEqual(["m1", "m2"]);
    mainClient.close();
    secondClient.close();
    secondCore.close();
  });

  it("reconciles a pending question-answer when sf-card-sync resolves the same card and does not resend on restart", async () => {
    const independentCard = {
      ...asked,
      content: [
        asked.content[0],
        {
          ...(asked.content[1] as Record<string, unknown>),
          independent: true,
          skip_behavior: "dismiss",
        },
        asked.content[2],
      ],
    };
    const sfSyncAnswer = {
      message_id: "m2",
      seq: 2,
      kind: "message",
      actor_type: "user",
      created_at: 2,
      client_request_id: "sf-card-sync:m1",
      reply_to_message_id: "m1",
      content: [
        {
          type: "question_answer",
          question_message_id: "m1",
          choice_ids: ["c2"],
          skipped: false,
        },
      ],
    };

    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([independentCard]));
    const releasePost = host.api.hold("POST", `${base}/messages`);
    host.api.on("POST", `${base}/messages`, offline());

    const firstCore = startTestCore(host);
    firstCore.observeSession(signedIn());
    const firstClient = new CoreClient(inProcessOpener(firstCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let firstValue: ChatViewValue | undefined;
    firstClient.subscribe(
      view,
      (v) => (firstValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(100);

    void firstClient
      .call("chatView.answerQuestion", {
        ...named,
        questionMessageId: "m1",
        choiceIds: ["c1"],
        skipped: false,
      })
      .catch(() => undefined);
    await host.time!.pass(20);
    expect(firstValue!.state!.pending).toHaveLength(1);
    expect(firstValue!.state!.pending[0]!.clientRequestId).toBe("question-answer:m1");

    // Card is resolved via still.fail (`sf-card-sync:m1`) while the local send is still in flight.
    host.api.open(events)!.named("snapshot", snapshot([independentCard, sfSyncAnswer]));
    await host.time!.pass(1_500);

    expect(firstValue!.state!.pending).toEqual([]);
    const foldedCard = firstValue!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(foldedCard.state).toEqual({ status: "answered", choiceIds: ["c2"] });

    firstClient.close();
    firstCore.close();
    releasePost();

    // Simulate a crash/background-#refresh window where the persisted pending doc still holds
    // status:"sending" for question-answer:m1 while chatMessages already contains sf-card-sync:m1.
    // Restarting must reconcile it in seed() and NOT resend POST /messages.
    const postsBeforeRestart = host.api.seen("POST", `${base}/messages`).length;
    host.api.on("GET", base, detail([independentCard, sfSyncAnswer]));
    const prepCore = startTestCore(host, { replays: false });
    prepCore.observeSession(signedIn());
    const prepAccount = prepCore.session.current()!;
    prepAccount.putDoc(
      "chatPending:grp_1/cnv_1",
      [
        {
          clientRequestId: "question-answer:m1",
          text: "挪到周四",
          createdAt: 3,
          status: "sending",
          replyToMessageId: "m1",
          questionAnswer: {
            questionMessageId: "m1",
            choiceIds: ["c1"],
            skipped: false,
          },
        },
      ],
      0
    );
    prepCore.runner.shutdown();

    const secondCore = startTestCore(host, { replays: false });
    secondCore.observeSession(signedIn());
    const secondClient = new CoreClient(inProcessOpener(secondCore, host, "win_main"), {
      schedule: () => undefined,
    });
    let secondValue: ChatViewValue | undefined;
    secondClient.subscribe(
      view,
      (v) => (secondValue = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(200);
    expect(host.api.seen("POST", `${base}/messages`).length).toBe(postsBeforeRestart);
    expect(secondValue!.state!.pending).toEqual([]);
    secondClient.close();
    secondCore.close();
  });

  it("drops cached ranges and etag on pre-fix caches even without a visible question card", async () => {
    const plainMsg = {
      message_id: "m10",
      seq: 10,
      kind: "message",
      actor_type: "agent",
      created_at: 10,
      content: [{ type: "text", text: "普通消息" }],
    };
    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([plainMsg]));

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

    const account = firstCore.session.current()!;
    const keptDoc = structuredClone(
      account.doc<Record<string, unknown>>("chat:grp_1/cnv_1")!.value
    );
    delete keptDoc.canonical;
    keptDoc.etag = '"old-plain-etag"';
    account.putDoc("chat:grp_1/cnv_1", keptDoc, 0);
    firstClient.close();
    firstCore.runner.shutdown();

    // A plain legacy transcript stays unupgraded through an offline flush, too.
    host.api.on("GET", base, offline());
    const offlineCore = startTestCore(host, { replays: false });
    offlineCore.observeSession(signedIn());
    const offlineClient = new CoreClient(
      inProcessOpener(offlineCore, host, "win_main"),
      { schedule: () => undefined }
    );
    offlineClient.subscribe(
      view,
      () => undefined,
      () => undefined
    );
    await host.time!.pass(1_500);
    const offlineAccount = offlineCore.session.current()!;
    expect(
      offlineAccount.doc<{ canonical?: boolean }>("chat:grp_1/cnv_1")?.value.canonical
    ).toBeUndefined();
    expect(
      offlineAccount
        .items<{ messageId: string }>("chatMessages:grp_1/cnv_1")!
        .map((m) => m.messageId)
    ).toEqual(["m10"]);
    offlineClient.close();
    offlineCore.close();

    const seenGets: string[] = [];
    host.api.on("GET", base, (req) => {
      seenGets.push(req.path);
      return json(200, detail([plainMsg]));
    });

    const secondCore = startTestCore(host, { replays: false });
    secondCore.observeSession(signedIn());
    const secondClient = new CoreClient(inProcessOpener(secondCore, host, "win_main"), {
      schedule: () => undefined,
    });
    secondClient.subscribe(
      view,
      () => undefined,
      () => undefined
    );
    await host.time!.pass(1_500);

    expect(seenGets.length).toBeGreaterThan(0);
    expect(seenGets[0]).not.toContain("after_seq=");
    const upgradedDoc = secondCore.session
      .current()!
      .doc<{ canonical?: boolean; etag?: string }>("chat:grp_1/cnv_1")?.value;
    expect(upgradedDoc?.canonical).toBe(true);
    expect(upgradedDoc?.etag).toBeUndefined();
    secondClient.close();
    secondCore.close();
  });

  it("restarts the stream and folds a question card when answering fails with 409 conflict", async () => {
    const host = new FakeHost();
    host.api
      .onStream(events)
      .onStream("/v1/comma/groups/grp_1/conversations/events")
      .on("GET", base, detail([asked]))
      .on("POST", `${base}/messages`, () => json(409, { error: "conflict" }));

    const core = startTestCore(host);
    core.observeSession(signedIn());
    const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
      schedule: () => undefined,
    });
    let value: ChatViewValue | undefined;
    client.subscribe(
      view,
      (v) => (value = v as ChatViewValue),
      () => undefined
    );
    await host.time!.pass(100);
    const streamBeforeConflict = host.api.open(events)!;
    streamBeforeConflict.named("snapshot", snapshot([asked]));
    await host.time!.pass(100);

    await expect(
      client.call("chatView.answerQuestion", {
        ...named,
        questionMessageId: "m1",
        choiceIds: ["c2"],
        skipped: false,
      })
    ).rejects.toThrow();

    await host.time!.pass(100);
    const streamAfterConflict = host.api.open(events);
    expect(streamAfterConflict).toBeDefined();
    expect(streamAfterConflict).not.toBe(streamBeforeConflict);
    streamAfterConflict!.named(
      "snapshot",
      snapshot([asked, answer(2, ["c1"], "把同步会挪到周四。")])
    );
    await host.time!.pass(100);

    expect(value!.state!.pending).toEqual([]);
    const card = value!
      .state!.messages.find((m) => m.messageId === "m1")!
      .parts!.find((part): part is ChatQuestionPart => part.kind === "question")!;
    expect(card.state).toEqual({ status: "answered", choiceIds: ["c1"] });
    client.close();
    core.close();
  });
});
