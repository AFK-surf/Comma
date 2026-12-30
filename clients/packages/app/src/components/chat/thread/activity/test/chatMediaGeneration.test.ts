import { testEpoch } from "@comma/test-utils/test-clock";
import type {
  ChatActivity,
  ChatMediaKind,
  ChatMessage,
  ChatParticipantStatus,
} from "@comma/core/chat";
import { describe, expect, it } from "vitest";
import {
  activeMediaGenerators,
  advanceMediaGeneration,
  CHAT_MEDIA_KINDS,
  createMediaGenerationState,
  endMediaLanding,
  isAwaitingMedia,
  UNNAMED_GENERATOR_KEY,
  type MediaGenerationState,
  type MediaGenerators,
} from "../chatMediaGeneration";

const files = {
  image: ["cat.png", "image/png"],
  video: ["cat.mp4", "video/mp4"],
  audio: ["cat.mp3", "audio/mpeg"],
} as const;

function message(
  messageId: string,
  kinds: readonly ChatMediaKind[] = [],
  more: Partial<ChatMessage> = {}
): ChatMessage {
  return {
    messageId,
    role: "assistant",
    text: "",
    createdAt: testEpoch,
    refs: [],
    attachments: kinds.map((kind, attachmentIndex) => ({
      attachmentIndex,
      blockType: kind === "image" ? "image" : "file",
      fileName: files[kind][0],
      mimeType: files[kind][1],
    })),
    ...more,
  } as unknown as ChatMessage;
}

const asked = (messageId: string, more: Partial<ChatMessage> = {}) =>
  message(messageId, [], { actorType: "user", role: "user", ...more });

/** One conversation, told one update after another; `request` stands before all it is told. */
function conversation(request: readonly ChatMessage[] = [asked("request")]) {
  const id = "conv";
  let state = createMediaGenerationState(id);
  return {
    get state() {
      return state;
    },
    tell(
      messages: readonly ChatMessage[],
      generators: MediaGenerators = {},
      busy = Object.keys(generators).length > 0,
      conversationKey = id,
      handingOff = false,
      handingOffKeys?: readonly string[]
    ): MediaGenerationState {
      state = advanceMediaGeneration(state, {
        conversationKey,
        generators,
        isTurnActive: () => busy,
        isHandingOff: () => handingOff,
        ...(handingOffKeys !== undefined
          ? { handingOffKeys: () => handingOffKeys }
          : {}),
        messages: request.length > 0 ? [...request, ...messages] : messages,
      });
      return state;
    },
    end(kind: ChatMediaKind, messageId: string) {
      state = endMediaLanding(state, kind, messageId);
    },
    get awaited() {
      return CHAT_MEDIA_KINDS.filter((kind) => isAwaitingMedia(state, kind));
    },
    get landings() {
      return [...state.landings];
    },
  };
}

const running = (toolName: string): ChatActivity => ({
  phase: "execution",
  status: "running",
  summaryClass: "public",
  toolName,
});

const participant = (
  participantId: string,
  toolName: string,
  more: Partial<ChatParticipantStatus> = {}
): ChatParticipantStatus => ({
  conversationId: "conv",
  participantId,
  state: "active",
  status: "is working...",
  toolName,
  updatedAt: 1,
  ...more,
});

const at = (ms: number) => ({ createdAt: testEpoch + ms });

const file = (fileName: string, mimeType?: string) => ({
  attachmentIndex: 0,
  blockType: "file",
  fileName,
  mimeType,
});

describe("activeMediaGenerators", () => {
  it.each([
    ["image.generate", "image"],
    ["video.generate", "video"],
    ["audio.generate", "audio"],
  ] as const)("hears %s from every source the chat has", (tool, kind) => {
    const unnamed = { [kind]: [UNNAMED_GENERATOR_KEY] };
    expect(activeMediaGenerators(running(tool), undefined, undefined)).toEqual(unnamed);
    expect(activeMediaGenerators(undefined, participant("a", tool), undefined)).toEqual(
      unnamed
    );
    expect(
      activeMediaGenerators(running(tool), participant("a", tool), [
        participant("a", tool),
        participant("b", tool),
      ])
    ).toEqual({ [kind]: ["a", "b"] });
  });

  it("hears two kinds made at once", () => {
    expect(
      activeMediaGenerators(undefined, undefined, [
        participant("a", "video.generate"),
        participant("b", "audio.generate"),
      ])
    ).toEqual({ audio: ["b"], video: ["a"] });
  });

  it("hears nothing from another tool, a stopped or failed turn, or a Loop's wake", () => {
    const none = {};
    const video = "video.generate";
    expect(
      activeMediaGenerators(running("audio.transcribe"), undefined, undefined)
    ).toEqual(none);
    for (const state of ["stopped", "error"] as const) {
      expect(
        activeMediaGenerators(running(video), participant("a", video, { state }), [])
      ).toEqual(none);
    }
    const loop = participant("a", video, { loopWake: true });
    expect(activeMediaGenerators(running(video), loop, [loop])).toEqual(none);
  });
});

describe.each(CHAT_MEDIA_KINDS)("one %s being made", (kind) => {
  const by = (...keys: string[]): MediaGenerators => ({ [kind]: keys });

  it("lands only what came after it started, and only once", () => {
    const chat = conversation();
    const old = message("old", [kind]);
    chat.tell([old]);
    expect(chat.awaited).toEqual([]);
    chat.tell([old], by("a"));
    expect(chat.awaited).toEqual([kind]);
    expect(chat.landings).toEqual([]);
    // It arrives while its tool still says it runs: never two cards at once.
    chat.tell([old, message("new", [kind])], by("a"));
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual([`${kind}:new`]);
    chat.end(kind, "new");
    chat.tell([old, message("new", [kind])], by("a"));
    chat.tell([old, message("new", [kind])]);
    expect(chat.landings).toEqual([]);
  });

  it("lands what comes in the same update as the end of the turn", () => {
    const chat = conversation();
    chat.tell([], by("a"));
    chat.tell([message("new", [kind])]);
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual([`${kind}:new`]);
  });

  it("waits between the tool's end and the message, and no longer than the turn", () => {
    const chat = conversation();
    chat.tell([], by("a"));
    chat.tell([message("text")], {}, true);
    expect(chat.awaited).toEqual([kind]);
    chat.tell([message("text")]);
    expect(chat.awaited).toEqual([]);
    // One that comes after the turn was over was not made here.
    chat.tell([message("text"), message("later", [kind])]);
    expect(chat.landings).toEqual([]);
  });

  it("ends when the person asks for something else, not when they add to the request", () => {
    const chat = conversation();
    chat.tell([asked("q1")], by("a"));
    chat.tell([asked("q1"), asked("q2")], by("a"));
    chat.tell([asked("q1"), asked("q2")], {}, true);
    expect(chat.awaited).toEqual([kind]);
    chat.tell([asked("q1"), asked("q2"), asked("q3")], {}, true);
    expect(chat.awaited).toEqual([]);
  });

  it("keeps awaiting during a delegated handoff even when the person sends a new message", () => {
    const chat = conversation();
    chat.tell([asked("q1")], by("task:t1"));
    chat.tell([asked("q1"), asked("q2")], {}, true, "conv", true, ["task:t1"]);
    expect(chat.awaited).toEqual([kind]);
    // Once the handoff expires, the new user message ends the run even while the Router is still active on q2.
    chat.tell([asked("q1"), asked("q2")], {}, true, "conv", false, []);
    expect(chat.awaited).toEqual([]);
  });

  it("drops a cancelled delegated task immediately even while the Router stays active on a newer turn", () => {
    const chat = conversation();
    chat.tell([asked("q1")], by("task:t1"));
    chat.tell([asked("q1"), asked("q2")], by("task:t1"), true, "conv", false, []);
    expect(chat.awaited).toEqual([kind]);
    // t1 is cancelled (not in active and not in handingOffKeys) while Router stays active on q2.
    chat.tell([asked("q1"), asked("q2")], {}, true, "conv", false, []);
    expect(chat.awaited).toEqual([]);
  });

  it("starts over in another conversation", () => {
    const chat = conversation();
    chat.tell([], by("a"));
    chat.tell([message("theirs", [kind])], {}, false, "other");
    expect(chat.state.conversationKey).toBe("other");
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual([]);
  });

  it("takes no history for something new: an older page, a late first page, a replaced tail", () => {
    const older = message("older", [kind], at(1));
    const tail = message("tail", [], at(50));
    const fresh = message("fresh", [kind], at(51));

    const paged = conversation([]);
    paged.tell([tail], by("a"));
    paged.tell([older, tail], by("a"));
    expect(paged.awaited).toEqual([kind]);
    paged.tell([older, tail, fresh], by("a"));
    expect(paged.landings).toEqual([`${kind}:fresh`]);

    const opened = conversation([]);
    opened.tell([], by("a"));
    opened.tell([older, asked("q", at(50))], by("a"));
    expect(opened.awaited).toEqual([kind]);
    expect(opened.landings).toEqual([]);
    opened.tell([older, asked("q", at(50)), fresh], by("a"));
    expect(opened.landings).toEqual([`${kind}:fresh`]);

    // Nobody asked in this one: all that loads was there before.
    const unasked = conversation([]);
    unasked.tell([], by("a"));
    unasked.tell([older, tail], by("a"));
    expect(unasked.awaited).toEqual([kind]);
    expect(unasked.landings).toEqual([]);
    unasked.tell([older, tail, fresh], by("a"));
    expect(unasked.landings).toEqual([`${kind}:fresh`]);

    const taken = conversation([]);
    taken.tell([older, asked("taken back", at(50))], by("a"));
    taken.tell([older], by("a"));
    expect(taken.landings).toEqual([]);
    taken.tell([older, fresh], by("a"));
    expect(taken.landings).toEqual([`${kind}:fresh`]);
  });

  it("knows this device's request again once the server has named and dated it", () => {
    const send = { clientRequestId: "send-1" };
    const chat = conversation([]);
    chat.tell([asked("pending", { ...send, ...at(50) })], by("a"));
    const sent = asked("server", { ...send, ...at(90) });
    chat.tell([sent], by("a"));
    chat.tell([sent], {}, true);
    expect(chat.awaited).toEqual([kind]);
    chat.tell([sent, message("fresh", [kind], at(95))], {}, true);
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual([`${kind}:fresh`]);
  });

  it("waits for each of several generators, whoever finishes first", () => {
    const chat = conversation();
    chat.tell([], by("a", "b"));
    // The first is gone before its message, which does not say whose it is.
    chat.tell([], by("b"));
    const first = message("first", [kind]);
    chat.tell([first], by("b"));
    expect(chat.awaited).toEqual([kind]);
    const second = message("second", [kind], { actorId: "b" });
    chat.tell([first, second]);
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual([`${kind}:first`, `${kind}:second`]);
  });

  it("counts every one that one message brings", () => {
    const chat = conversation();
    chat.tell([], by("a", "b"));
    chat.tell([message("both", [kind, kind])], by("a", "b"));
    expect(chat.awaited).toEqual([]);
  });

  it("knows a generator again when only another source names it", () => {
    const chat = conversation();
    chat.tell([], by(UNNAMED_GENERATOR_KEY));
    chat.tell([], by("a"));
    chat.tell([message("new", [kind])], by("a"));
    expect(chat.awaited).toEqual([]);
  });

  it("waits again when the same generator starts another", () => {
    const chat = conversation();
    const first = message("first", [kind]);
    chat.tell([], by("a"));
    chat.tell([first], by("a"));
    chat.tell([first], {}, true);
    chat.tell([first], by("a"));
    expect(chat.awaited).toEqual([kind]);
    chat.tell([first, message("second", [kind])]);
    expect(chat.landings).toEqual([`${kind}:first`, `${kind}:second`]);
  });

  it("waits for the next when it starts before the one before has come", () => {
    const chat = conversation();
    const first = message("first", [kind]);
    chat.tell([], by("a"));
    chat.tell([], {}, true);
    chat.tell([], by("a"));
    chat.tell([first], by("a"));
    expect(chat.awaited).toEqual([kind]);
    chat.tell([first, message("second", [kind])], by("a"));
    expect(chat.awaited).toEqual([]);
  });

  it("takes several in one message for the one before, not for the next too", () => {
    const chat = conversation();
    chat.tell([], by("a"));
    chat.tell([], {}, true);
    chat.tell([], by("a"));
    chat.tell([message("both", [kind, kind], { actorId: "a" })], by("a"));
    expect(chat.awaited).toEqual([kind]);
  });

  it("waits for one of two made in a row, and lands the other if it comes too", () => {
    const chat = conversation();
    chat.tell([], by("a"));
    chat.tell([], {}, true);
    chat.tell([], by("a"));
    chat.tell([], {}, true);
    // The generator may only have tried again: this can be the one there is.
    const first = message("first", [kind]);
    chat.tell([first], {}, true);
    expect(chat.awaited).toEqual([]);
    const second = message("second", [kind]);
    chat.tell([first, second], {}, true);
    expect(chat.landings).toEqual([`${kind}:first`, `${kind}:second`]);
    // Nothing is left to come: what comes now was not made here.
    chat.tell([first, second, message("third", [kind])], {}, true);
    expect(chat.landings).toEqual([`${kind}:first`, `${kind}:second`]);
  });
});

describe("several kinds at once", () => {
  it("follows each by itself", () => {
    const chat = conversation();
    chat.tell([], { audio: ["c"], image: ["a"], video: ["b"] });
    expect(chat.awaited).toEqual(["image", "video", "audio"]);
    const video = message("v", ["video"]);
    chat.tell([video], { audio: ["c"], image: ["a"] });
    expect(chat.awaited).toEqual(["image", "audio"]);
    chat.tell([video, message("rest", ["image", "audio"])]);
    expect(chat.awaited).toEqual([]);
    expect(chat.landings).toEqual(["video:v", "image:rest", "audio:rest"]);
  });

  it("knows a video or sound that comes as a file by its type or its name", () => {
    const chat = conversation();
    chat.tell([], { audio: ["a"], video: ["a"] });
    chat.tell([
      message("files", [], {
        attachments: [
          file("notes.pdf", "application/pdf"),
          file("clip.mov", "video/quicktime"),
          file("voice.wav"),
        ],
      } as Partial<ChatMessage>),
    ]);
    expect(chat.landings).toEqual(["video:files", "audio:files"]);
  });

  it("knows an image that comes as a file, and never takes source code for a video", () => {
    const chat = conversation();
    const code = message("code", [], {
      attachments: [file("main.ts", "video/mp2t")],
    } as Partial<ChatMessage>);
    chat.tell([], { image: ["a"], video: ["a"] });
    chat.tell([code], { image: ["a"], video: ["a"] });
    expect(chat.landings).toEqual([]);
    chat.tell([
      code,
      message("poster", [], {
        attachments: [file("poster.tiff", "image/tiff")],
      } as Partial<ChatMessage>),
      message("photo", [], {
        attachments: [file("photo.heic")],
      } as Partial<ChatMessage>),
    ]);
    expect(chat.landings).toEqual(["image:poster", "image:photo"]);
  });
});

describe("cost", () => {
  /** A long transcript that counts how many of its messages are read. */
  function longChat(length: number) {
    let reads = 0;
    const messages = Array.from({ length }, (_, index) =>
      index % 2 === 0 ? asked(`m${index}`) : message(`m${index}`, ["image"])
    );
    const counted = new Proxy(messages, {
      get(target, key, receiver) {
        if (typeof key === "string" && /^\d+$/.test(key)) reads += 1;
        return Reflect.get(target, key, receiver) as unknown;
      },
    });
    return {
      messages: counted,
      take() {
        const taken = reads;
        reads = 0;
        return taken;
      },
    };
  }

  it("reads no message of an idle chat and only the newest of a busy one", () => {
    const long = longChat(5_000);
    const chat = conversation([]);
    const idle = activeMediaGenerators(undefined, undefined, undefined);
    const before = chat.state;
    chat.tell(long.messages, idle);
    expect(chat.state).toBe(before);
    expect(long.take()).toBe(0);
    const making = { video: ["a"] };
    chat.tell(long.messages, making);
    long.take();
    const busy = chat.state;
    chat.tell(long.messages, making);
    expect(chat.state).toBe(busy);
    expect(long.take()).toBeLessThanOrEqual(4);
  });
});
