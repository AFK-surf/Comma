import { testEpoch } from "@comma/test-utils/test-clock";
import { describe, expect, it, vi } from "vitest";
import { createMemoryHomeLayout } from "../homeLayoutAdapter";
import type { HomeWidgetRecord } from "../homeLayoutModel";
import {
  askedWidget,
  askForWidget,
  askWidgetAgain,
  isHomeWidgetAssistantTurn,
  widgetAnswers,
  widgetAskLimit,
  type WidgetChat,
} from "../widgetRequest";

type Message = WidgetChat["messages"][number];
const said = (messageId: string, more: Partial<Message>): Message =>
  ({
    messageId,
    role: "assistant",
    text: "",
    createdAt: testEpoch,
    ...more,
  }) as Message;
const page = (uiRef: string, originTaskId?: string) => ({
  parts: [
    {
      kind: "dynamic-ui" as const,
      uiRef,
      contentId: uiRef,
      summary: "11°",
      version: 5,
      conversationId: "cnv",
      messageId: "m",
      attachmentIndex: 0,
      ...(originTaskId ? { originTaskId } : {}),
    },
  ],
});
const ask = (id: string, spaceId: string, request: string, at = testEpoch) =>
  askedWidget(id, spaceId, { text: "Rain", sent: "Rain?", at, request });
const asked = ask("w", "home", "request-w");
const question = said("q", {
  role: "user",
  text: "Rain?",
  clientRequestId: "request-w",
});
const answers = (
  messages: Message[],
  {
    now = testEpoch,
    pending = [] as WidgetChat["pending"],
    widgets = [asked] as readonly HomeWidgetRecord[],
  } = {}
) => widgetAnswers(widgets, { messages, pending, groupId: "g" }, now);

describe("a widget asked for", () => {
  it("takes the first page that answers its question, not another's", () => {
    expect(answers([question, said("a", page("other"))])).toEqual([]);
    expect(
      answers([question, said("a", { ...page("mine"), sourceMessageIds: ["q"] })])
    ).toMatchObject([
      { type: "widget.made", id: "w", askedBy: "q", ui: { part: { uiRef: "mine" } } },
    ]);
  });

  it("takes the page of a Task the answer opened", () => {
    const opened = said("a", {
      sourceMessageIds: ["q"],
      createdTasks: [{ conversationId: "task" }] as Message["createdTasks"],
    });
    expect(answers([question, opened, said("b", page("mine", "task"))])).toMatchObject([
      { type: "widget.made", ui: { part: { uiRef: "mine" } } },
    ]);
  });

  it("gives way to the widget Comma put on Home for the same question", () => {
    const pinned: HomeWidgetRecord = {
      id: "p",
      spaceId: "home",
      kind: "custom_ui",
      size: "large",
      askedBy: "q",
    };
    expect(answers([question], { widgets: [asked, pinned] })).toEqual([
      { type: "widget.taken", id: "w", by: "p" },
    ]);
  });

  it("fails when it could not be sent, or no page came in time", () => {
    const pending = [
      { clientRequestId: "request-w", status: "failed" },
    ] satisfies WidgetChat["pending"];
    expect(answers([], { pending })).toMatchObject([
      { type: "widget.failed", id: "w", request: "request-w" },
    ]);
    expect(answers([question], { now: testEpoch + widgetAskLimit - 1 })).toEqual([]);
    expect(answers([question], { now: testEpoch + widgetAskLimit })).toMatchObject([
      { type: "widget.failed", id: "w", request: "request-w" },
    ]);
  });

  it("fails immediately when the turn finishes idle with no active derived tasks", () => {
    const reply = said("a", {
      sourceMessageIds: ["q"],
      text: "Done without a widget.",
    });
    // Router is idle (not awaitingReply / locallyAwaitingReply / assistantDraft)
    // and no derived task is running -> immediate failure without waiting 15 minutes.
    expect(
      widgetAnswers(
        [asked],
        {
          messages: [question, reply],
          pending: [],
          groupId: "g",
          awaitingReply: false,
          locallyAwaitingReply: false,
          assistantDraft: undefined,
          activeTaskIds: new Set(),
        },
        testEpoch + 5_000
      )
    ).toMatchObject([{ type: "widget.failed", id: "w", request: "request-w" }]);

    // While a derived task from the turn is still running, keep waiting.
    const withTask = said("a2", {
      sourceMessageIds: ["q"],
      createdTasks: [{ conversationId: "task-1" }] as Message["createdTasks"],
    });
    expect(
      widgetAnswers(
        [asked],
        {
          messages: [question, withTask],
          pending: [],
          groupId: "g",
          awaitingReply: false,
          locallyAwaitingReply: false,
          assistantDraft: undefined,
          activeTaskIds: new Set(["task-1"]),
        },
        testEpoch + 5_000
      )
    ).toEqual([]);
  });

  it("passes target_widget_id in attachedTexts when sending a widget request", async () => {
    const layout = createMemoryHomeLayout();
    const send = vi.fn(() => Promise.resolve());
    askForWidget(
      layout,
      "hwg_target_1",
      "home",
      {
        text: "Weather",
        sent: "Weather?",
        request: "req_1",
        at: testEpoch,
      },
      send
    );
    expect(send).toHaveBeenCalledWith(
      "Weather?",
      expect.objectContaining({
        clientRequestId: "req_1",
        targetWidgetId: "hwg_target_1",
        attachedTexts: [
          expect.objectContaining({
            source: "home_widget",
            text: expect.stringContaining("hwg_target_1"),
          }),
        ],
      })
    );
  });

  it("goes to the Space it was asked for in, where two ask the same at once", () => {
    const home = ask("home-rain", "home", "request-home");
    const work = ask("work-rain", "work", "request-work", testEpoch + 2_000);
    const from = (messageId: string, request: string, at: number) =>
      said(messageId, {
        role: "user",
        text: "Rain?",
        clientRequestId: request,
        createdAt: at,
      });
    const chat = [
      from("q-home", "request-home", testEpoch + 40),
      from("q-work", "request-work", testEpoch + 2_040),
      said("a-work", { ...page("for-work"), sourceMessageIds: ["q-work"] }),
      said("a-home", { ...page("for-home"), sourceMessageIds: ["q-home"] }),
    ];
    for (const widgets of [
      [home, work],
      [work, home],
    ]) {
      const made = answers(chat, { widgets, now: testEpoch + 5_000 });
      expect(made).toHaveLength(2);
      expect(made).toContainEqual(
        expect.objectContaining({
          type: "widget.made",
          id: "home-rain",
          askedBy: "q-home",
          ui: expect.objectContaining({
            part: expect.objectContaining({ uiRef: "for-home" }),
          }),
        })
      );
      expect(made).toContainEqual(
        expect.objectContaining({
          type: "widget.made",
          id: "work-rain",
          askedBy: "q-work",
          ui: expect.objectContaining({
            part: expect.objectContaining({ uiRef: "for-work" }),
          }),
        })
      );
    }
  });

  it("is not given the page or the pin of the same words asked a minute before", () => {
    const answered = [question, said("a", { ...page("old"), sourceMessageIds: ["q"] })];
    const pinned: HomeWidgetRecord = {
      id: "p",
      spaceId: "home",
      kind: "custom_ui",
      size: "large",
      askedBy: "q",
    };
    const again = ask("again", "work", "request-again", testEpoch + 45_000);
    const now = testEpoch + 46_000;
    const widgets = [pinned, again];
    // Its own message is not in the chat yet; the one before it reads the same.
    expect(answers(answered, { widgets, now })).toEqual([]);
    // Nor does the failure of the one before it say anything of this one.
    expect(
      answers(answered, {
        widgets,
        now,
        pending: [{ clientRequestId: "request-w", status: "failed" }],
      })
    ).toEqual([]);
    const own = said("q2", {
      role: "user",
      text: "Rain?",
      clientRequestId: "request-again",
      createdAt: now,
    });
    expect(
      answers(
        [...answered, own, said("a2", { ...page("new"), sourceMessageIds: ["q2"] })],
        { widgets, now }
      )
    ).toMatchObject([
      {
        type: "widget.made",
        id: "again",
        askedBy: "q2",
        ui: { part: { uiRef: "new" } },
      },
    ]);
  });

  it("waits in Home's chat once it is asked for again from Home, not in the Task", () => {
    const layout = createMemoryHomeLayout();
    const inTask = askedWidget("w", "home", {
      ...asked.asked!,
      conversationId: "task",
      groupId: "group",
      failed: true,
    });
    layout.dispatch({ type: "widget.add", widget: inTask });
    askWidgetAgain(layout, "w", inTask.asked!, () => {});
    const [again] = layout.state().widgets;
    const q = said("q2", { role: "user", clientRequestId: again!.asked!.request });
    expect(
      answers([q, said("a", { ...page("mine"), sourceMessageIds: ["q2"] })], {
        widgets: [again!],
      })
    ).toMatchObject([{ type: "widget.made", id: "w" }]);
  });

  it("sends under the id it keeps, and says at once what could not be sent", async () => {
    const layout = createMemoryHomeLayout();
    const send = vi.fn<
      (text: string, options?: { clientRequestId: string }) => unknown
    >(() => Promise.reject(new Error("no chat yet")));
    const { asked: first } = asked;
    askForWidget(layout, "w", "home", first!, send);
    const held = () => layout.state().widgets[0]!.asked!;
    const told = new Promise<void>((done) => layout.subscribe(() => done()));
    expect(send).toHaveBeenCalledWith(
      "Rain?",
      expect.objectContaining({
        clientRequestId: "request-w",
        targetWidgetId: "w",
      })
    );
    expect(held().failed).toBeUndefined();
    await told;
    expect(held().failed).toBe(true);
    send.mockImplementation(() => Promise.resolve());
    askWidgetAgain(layout, "w", held(), send);
    // Asked again it is another message, which the first one's answer does not name.
    expect(held().request).not.toBe("request-w");
    expect(send).toHaveBeenLastCalledWith(
      "Rain?",
      expect.objectContaining({
        clientRequestId: held().request,
        targetWidgetId: "w",
      })
    );
    expect(held().failed).toBeUndefined();
  });

  it("isHomeWidgetAssistantTurn only matches turns preceded by a home_widget user attachment, not ordinary dynamic-ui turns", () => {
    const ordinaryDynamicUiMessages = [
      {
        role: "user",
        display: { texts: [{ source: "chat", text: "Show me a summary" }] },
      },
      {
        role: "assistant",
        parts: [{ kind: "dynamic-ui" }],
      },
    ];
    expect(isHomeWidgetAssistantTurn(ordinaryDynamicUiMessages, 1)).toBe(false);

    const homeWidgetMessages = [
      {
        role: "user",
        display: {
          texts: [{ source: "home_widget", text: "target_widget_id: hwg_1" }],
        },
      },
      {
        role: "assistant",
        parts: [{ kind: "dynamic-ui" }],
      },
    ];
    expect(isHomeWidgetAssistantTurn(homeWidgetMessages, 1)).toBe(true);
  });
});
