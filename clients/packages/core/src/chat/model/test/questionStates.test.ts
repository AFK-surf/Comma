import type { ChatMessage, ChatQuestionPart } from "@comma/chat-contract";
import { describe, expect, it } from "vitest";
import { questionPartValue } from "../inlineElementContract";
import { createQuestionStates, preferDecider } from "../questionStates";

function questionMessage(
  id: string,
  opts: { independent?: boolean; choices?: number } = {}
): ChatMessage {
  const count = opts.choices ?? 2;
  const choices = Array.from({ length: count }, (_, idx) => ({
    id: `c${idx + 1}`,
    label: `Choice ${idx + 1}`,
  }));
  const part: ChatQuestionPart = {
    kind: "question",
    messageId: id,
    prompt: `Prompt ${id}`,
    choices,
    multiSelect: false,
    allowOther: true,
    ...(opts.independent
      ? { independent: true, skipBehavior: "dismiss" as const }
      : {}),
    state: { status: "open" },
  };
  return {
    messageId: id,
    role: "assistant",
    text: "",
    createdAt: 1,
    attachments: [],
    delivery: "sent",
    refs: [],
    source: "server",
    parts: [part],
  };
}

function assistantText(
  id: string,
  text: string,
  opts: { clientRequestId?: string } = {}
): ChatMessage {
  return {
    messageId: id,
    role: "assistant",
    text,
    createdAt: 2,
    attachments: [],
    delivery: "sent",
    refs: [],
    source: "server",
    ...(opts.clientRequestId ? { clientRequestId: opts.clientRequestId } : {}),
  };
}

function userText(
  id: string,
  text: string,
  opts: { replyToMessageId?: string } = {}
): ChatMessage {
  return {
    messageId: id,
    role: "user",
    text,
    createdAt: 2,
    attachments: [],
    delivery: "sent",
    refs: [],
    source: "server",
    ...(opts.replyToMessageId ? { replyToMessageId: opts.replyToMessageId } : {}),
  };
}

function userAnswer(
  id: string,
  questionMessageId: string,
  opts: {
    choiceIds?: string[];
    skipped?: boolean;
    delivery?: "sending" | "failed";
    error?: string;
    text?: string;
    clientRequestId?: string;
  } = {}
): ChatMessage {
  const text = opts.text ?? (opts.skipped ? "Dismissed" : "Choice 1");
  return {
    messageId: id,
    role: "user",
    text,
    createdAt: 3,
    attachments: [],
    delivery: opts.delivery ?? "sent",
    refs: [],
    source: opts.delivery ? "pending" : "server",
    replyToMessageId: questionMessageId,
    ...(opts.clientRequestId ? { clientRequestId: opts.clientRequestId } : {}),
    ...(opts.error ? { error: opts.error } : {}),
    parts: [
      ...(text ? [{ kind: "markdown" as const, text }] : []),
      {
        kind: "question-answer",
        questionMessageId,
        choiceIds: opts.choiceIds ?? (opts.skipped ? [] : ["c1"]),
        skipped: opts.skipped ?? false,
      },
    ],
  };
}

function stateOf(messages: ChatMessage[], id: string) {
  const msg = messages.find((m) => m.messageId === id);
  const part = msg?.parts?.find((p): p is ChatQuestionPart => p.kind === "question");
  return part?.state;
}

describe("questionStates", () => {
  it("keeps concurrent independent cards open across newer cards and plain user messages", () => {
    const qs = createQuestionStates();
    const transcript = qs.inTranscript([
      questionMessage("q_pinshot", { independent: true }),
      questionMessage("q_photon", { independent: true }),
      userAnswer("a_photon", "q_photon", { choiceIds: ["c1"] }),
      userText("u_chat", "What is on my calendar tomorrow?"),
    ]);

    expect(stateOf(transcript, "q_pinshot")).toEqual({ status: "open" });
    expect(stateOf(transcript, "q_photon")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
  });

  it("keeps independent cards transparent to ordinary conversation questions", () => {
    const qs = createQuestionStates();

    // Before user replies: background independent card must not mark earlier Router question replaced.
    const beforeReply = qs.inTranscript([
      questionMessage("q_router"),
      questionMessage("q_station", { independent: true }),
    ]);
    expect(stateOf(beforeReply, "q_router")).toEqual({ status: "open" });
    expect(stateOf(beforeReply, "q_station")).toEqual({ status: "open" });

    // After user sends plain chat: Router question becomes replied, independent card stays open.
    const afterReply = qs.inTranscript([
      questionMessage("q_router"),
      questionMessage("q_station", { independent: true }),
      userText("u_reply", "Sounds good, go ahead"),
    ]);
    expect(stateOf(afterReply, "q_router")).toEqual({ status: "replied" });
    expect(stateOf(afterReply, "q_station")).toEqual({ status: "open" });
  });

  it("preserves sending, failed, and skipped states for independent cards", () => {
    const qs = createQuestionStates();
    const transcript = qs.inTranscript([
      questionMessage("q_sending", { independent: true }),
      questionMessage("q_failed", { independent: true }),
      questionMessage("q_skipped", { independent: true }),
      userAnswer("a_sending", "q_sending", { delivery: "sending", choiceIds: ["c1"] }),
      userAnswer("a_failed", "q_failed", {
        delivery: "failed",
        choiceIds: ["c2"],
        error: "offline",
      }),
      userAnswer("a_skipped", "q_skipped", { skipped: true }),
    ]);

    expect(stateOf(transcript, "q_sending")).toEqual({
      status: "sending",
      choiceIds: ["c1"],
    });
    expect(stateOf(transcript, "q_failed")).toEqual({
      status: "failed",
      choiceIds: ["c2"],
      error: "offline",
    });
    expect(stateOf(transcript, "q_skipped")).toEqual({ status: "skipped" });
    // Independent card answers fold in-place without leaving standalone user bubbles,
    // while failed sends remain visible alongside the failed card state.
    expect(transcript.map((m) => m.messageId)).toEqual([
      "q_sending",
      "q_failed",
      "q_skipped",
      "a_failed",
    ]);
  });

  it("omits still.fail card-sync folds from visible rows and stops unrelated assistant alerts from closing older cards", () => {
    const qs = createQuestionStates();
    const raw = [
      questionMessage("q_monoid", { independent: true }),
      questionMessage("q_jiachen"),
      userAnswer("a_monoid_sync", "q_monoid", {
        choiceIds: ["c1"],
        text: "提 PR 到 still.fail",
        clientRequestId: "sf-card-sync:q_monoid",
      }),
      assistantText("m_google_alert", "Google security alert"),
      userText("u_google_reply", "不用，这是我自己"),
    ];

    const transcript = qs.inTranscript(raw);
    const server = qs.inServerMessages(raw, transcript);

    expect(stateOf(transcript, "q_monoid")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(stateOf(transcript, "q_jiachen")).toEqual({ status: "open" });
    expect(transcript.map((m) => m.messageId)).toEqual([
      "q_monoid",
      "q_jiachen",
      "m_google_alert",
      "u_google_reply",
    ]);
    expect(server.map((m) => m.messageId)).toEqual([
      "q_monoid",
      "q_jiachen",
      "m_google_alert",
      "u_google_reply",
    ]);
    expect(stateOf(server, "q_monoid")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(stateOf(server, "q_jiachen")).toEqual({ status: "open" });
  });

  it("keeps background station notices transparent and still closes an earlier card on direct reply", () => {
    const qs = createQuestionStates();

    const afterStationNotice = qs.inTranscript([
      questionMessage("q_router"),
      assistantText("m_station_done", "Done notice", {
        clientRequestId: "station-task:abc",
      }),
      userText("u_reply", "Go ahead"),
    ]);
    expect(stateOf(afterStationNotice, "q_router")).toEqual({ status: "replied" });

    const withDirectReply = qs.inTranscript([
      questionMessage("q_jiachen"),
      assistantText("m_google_alert", "Google security alert"),
      userText("u_direct", "Go ahead with App Store rename", {
        replyToMessageId: "q_jiachen",
      }),
    ]);
    expect(stateOf(withDirectReply, "q_jiachen")).toEqual({ status: "replied" });
  });

  it("omits off-page sf-card-sync and textless question-answer folds even without a question card on the page", () => {
    const qs = createQuestionStates();
    const raw = [
      assistantText("m_google_alert", "Google security alert"),
      userAnswer("a_legacy_sync", "q_offpage_1", {
        choiceIds: ["c1"],
        text: "提 PR 到 still.fail",
        clientRequestId: "sf-card-sync:q_offpage_1",
      }),
      userAnswer("a_textless_sync", "q_offpage_2", {
        choiceIds: ["c1"],
        text: "",
      }),
      userText("u_chat", "Hello"),
    ];

    expect(qs.inTranscript(raw).map((m) => m.messageId)).toEqual([
      "m_google_alert",
      "u_chat",
    ]);
  });

  it("decodes single-choice and independent question blocks", () => {
    const part = questionPartValue(
      {
        type: "question",
        prompt: "Proceed with release?",
        choices: [{ id: "c1", label: "Proceed", recommended: true }],
        skip_behavior: "dismiss",
        independent: true,
      },
      "msg_1"
    );
    expect(part).toMatchObject({
      kind: "question",
      messageId: "msg_1",
      choices: [{ id: "c1", label: "Proceed", recommended: true }],
      skipBehavior: "dismiss",
      independent: true,
      state: { status: "open" },
    });
  });

  it("resolves folded cards via externalDeciders without leaking them into output or closing unrelated cards", () => {
    const qs = createQuestionStates();
    const raw = [
      questionMessage("q_answered"),
      questionMessage("q_independent", { independent: true }),
      questionMessage("q_open"),
    ];
    const externalDeciders = [
      userAnswer("a_folded", "q_answered", { choiceIds: ["c1"], text: "Proceed" }),
      userAnswer("a_indep", "q_independent", {
        choiceIds: ["c2"],
        text: "",
        clientRequestId: "sf-card-sync:q_independent",
      }),
    ];

    const out = qs.inTranscript(raw, externalDeciders);
    expect(out.map((m) => m.messageId)).toEqual([
      "q_answered",
      "q_independent",
      "q_open",
    ]);
    expect(stateOf(out, "q_answered")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(stateOf(out, "q_independent")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });
    expect(stateOf(out, "q_open")).toEqual({ status: "open" });

    // Stable cache hit when both inputs keep reference identity
    expect(qs.inTranscript(raw, externalDeciders)).toBe(out);
  });

  it("prefers committed external deciders over failed or sending pending deciders", () => {
    const qs = createQuestionStates();
    const raw = [questionMessage("q_1")];
    const failedPending = {
      ...userAnswer("pending:req_1", "q_1", { choiceIds: ["c1"], text: "A" }),
      delivery: "failed" as const,
      error: "network error",
    };
    const sendingPending = {
      ...userAnswer("pending:req_2", "q_1", { choiceIds: ["c2"], text: "B" }),
      delivery: "sending" as const,
    };
    const committed = userAnswer("m_committed", "q_1", {
      choiceIds: ["c1"],
      text: "A",
    });

    expect(stateOf(qs.inTranscript(raw, [failedPending]), "q_1")).toEqual({
      status: "failed",
      choiceIds: ["c1"],
      error: "network error",
    });
    expect(
      stateOf(qs.inTranscript(raw, [failedPending, sendingPending]), "q_1")
    ).toEqual({
      status: "sending",
      choiceIds: ["c2"],
    });
    expect(
      stateOf(qs.inTranscript(raw, [committed, failedPending, sendingPending]), "q_1")
    ).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
  });

  it("always prefers an explicit question-answer over an earlier ordinary direct reply (including independent cards)", () => {
    const qs = createQuestionStates();
    const indep = questionMessage("q_indep", { independent: true });
    const normal = questionMessage("q_normal");
    const directEarlier = {
      ...userText("r2", "Just a comment", { replyToMessageId: "q_indep" }),
      seq: 2,
    };
    const explicitLater = {
      ...userAnswer("a3", "q_indep", { choiceIds: ["c1"], text: "Confirm" }),
      seq: 3,
    };
    const explicitEarlier = {
      ...userAnswer("a4", "q_normal", { choiceIds: ["c2"], text: "Pick B" }),
      seq: 4,
    };
    const directLater = {
      ...userText("r5", "Follow up", { replyToMessageId: "q_normal" }),
      seq: 5,
    };

    expect(preferDecider(directEarlier, explicitLater)).toBe(explicitLater);
    expect(preferDecider(explicitLater, directEarlier)).toBe(explicitLater);
    expect(preferDecider(explicitEarlier, directLater)).toBe(explicitEarlier);
    expect(preferDecider(directLater, explicitEarlier)).toBe(explicitEarlier);

    const resolved = qs.inTranscript(
      [indep, normal],
      [
        preferDecider(directEarlier, explicitLater),
        preferDecider(explicitEarlier, directLater),
      ]
    );
    expect(stateOf(resolved, "q_indep")).toEqual({
      status: "answered",
      choiceIds: ["c1"],
    });
    expect(stateOf(resolved, "q_normal")).toEqual({
      status: "answered",
      choiceIds: ["c2"],
    });
  });

  it("omits dismiss-skipped and action=close answers from transcript while keeping decide skips visible", () => {
    const dismissQuestion: ChatMessage = {
      messageId: "q_dismiss",
      role: "assistant",
      text: "需要我怎么跟进？",
      attachments: [],
      delivery: "sent",
      refs: [],
      source: "server",
      parts: [
        {
          kind: "question",
          messageId: "q_dismiss",
          prompt: "需要我怎么跟进？",
          skipBehavior: "dismiss",
          multiSelect: false,
          allowOther: true,
          choices: [
            { id: "act", label: "跟进" },
            { id: "dismiss", label: "先不用", action: "close" },
          ],
          state: { status: "open" },
        },
      ],
    };
    const closeQuestion: ChatMessage = {
      messageId: "q_close",
      role: "assistant",
      text: "这件事归你跟进吗？",
      attachments: [],
      delivery: "sent",
      refs: [],
      source: "server",
      parts: [
        {
          kind: "question",
          messageId: "q_close",
          prompt: "这件事归你跟进吗？",
          skipBehavior: "dismiss",
          multiSelect: false,
          allowOther: true,
          choices: [
            { id: "act", label: "是的" },
            { id: "not_mine", label: "不是我的", action: "close" },
          ],
          state: { status: "open" },
        },
      ],
    };
    const decideQuestion = questionMessage("q_decide");

    const states = createQuestionStates();
    const transcript = states.inTranscript([
      dismissQuestion,
      {
        messageId: "a_dismiss",
        role: "user",
        text: "已忽略。",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
        replyToMessageId: "q_dismiss",
        parts: [
          {
            kind: "question-answer",
            questionMessageId: "q_dismiss",
            choiceIds: [],
            skipped: true,
          },
        ],
      },
      closeQuestion,
      {
        messageId: "a_close",
        role: "user",
        text: "不是我的",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
        replyToMessageId: "q_close",
        parts: [
          {
            kind: "question-answer",
            questionMessageId: "q_close",
            choiceIds: ["not_mine"],
            skipped: false,
          },
        ],
      },
      decideQuestion,
      {
        messageId: "a_decide",
        role: "user",
        text: "跳过这个问题，你来决定。",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
        replyToMessageId: "q_decide",
        parts: [
          {
            kind: "question-answer",
            questionMessageId: "q_decide",
            choiceIds: [],
            skipped: true,
          },
        ],
      },
    ]);

    expect(transcript.map((m) => m.messageId)).toEqual([
      "q_dismiss",
      "q_close",
      "q_decide",
      "a_decide",
    ]);
    expect(stateOf(transcript, "q_dismiss")).toEqual({ status: "skipped" });
    expect(stateOf(transcript, "q_close")).toEqual({
      status: "answered",
      choiceIds: ["not_mine"],
    });
    expect(stateOf(transcript, "q_decide")).toEqual({ status: "skipped" });

    // Off-page question whose answer was marked silentQuestionAnswer by the server stays omitted
    const offPage = states.inTranscript([
      {
        messageId: "a_offpage_dismiss",
        role: "user",
        text: "已忽略。",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
        silentQuestionAnswer: true,
        parts: [
          {
            kind: "question-answer",
            questionMessageId: "q_older_page",
            choiceIds: [],
            skipped: true,
          },
        ],
      },
    ]);
    expect(offPage).toEqual([]);
  });
});
