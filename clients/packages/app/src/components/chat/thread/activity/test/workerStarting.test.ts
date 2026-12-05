import { describe, expect, it } from "vitest";
import { workerStarting } from "../workerStarting";

const brief = { role: "assistant", brief: true as const };
const reply = { role: "assistant" };

describe("a Task that reads as started before its Worker reports", () => {
  it("holds from the brief until the Worker's first message", () => {
    expect(
      workerStarting({ inProgress: true, messages: [brief], place: { kind: "salix" } })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, reply],
        place: { kind: "salix" },
      })
    ).toBe(false);
  });

  it("holds from a request the Router brought into the Task until the Worker answers", () => {
    const request = { role: "assistant", routerRequest: true as const };
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, reply, request],
        place: { kind: "salix" },
      })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, reply, request, reply],
        place: { kind: "salix" },
      })
    ).toBe(false);
  });

  it("ends with the Task", () => {
    expect(
      workerStarting({ inProgress: false, messages: [brief], place: undefined })
    ).toBe(false);
  });

  it("follows the sandbox: starting holds it, a sandbox that is down ends it", () => {
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, reply],
        place: { kind: "sandbox", state: "starting" },
      })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief],
        place: { kind: "sandbox", state: "failed" },
      })
    ).toBe(false);
  });

  it("keeps a live sandbox Task working across user follow-ups and mid-turn Worker updates", () => {
    const liveSandbox = { kind: "sandbox" as const, state: "ready" as const };
    const progress = { role: "assistant", continuesTurn: true as const };
    const plainRouterMessage = { role: "assistant", actorRole: "router" as const };
    const userFollowUp = { role: "user" };
    const settledReply = { role: "assistant" };
    const openQuestion = {
      role: "assistant",
      continuesTurn: true as const,
      parts: [
        {
          kind: "question" as const,
          messageId: "m1",
          prompt: "Pick one",
          choices: [{ id: "a", label: "Option A" }],
          multiSelect: false,
          allowOther: false,
          state: { status: "open" as const },
        },
      ],
    };

    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, progress],
        place: liveSandbox,
      })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply, plainRouterMessage],
        place: liveSandbox,
      })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply, userFollowUp],
        place: liveSandbox,
      })
    ).toBe(true);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply, { role: "user", delivery: "failed" }],
        place: liveSandbox,
      })
    ).toBe(false);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply],
        place: liveSandbox,
      })
    ).toBe(false);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, openQuestion],
        place: liveSandbox,
      })
    ).toBe(false);
    expect(
      workerStarting({
        inProgress: true,
        messages: [],
        place: liveSandbox,
      })
    ).toBe(false);
    // Collaborative Tasks wait for explicit mention/request rather than any user or plain Router line.
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply, userFollowUp],
        place: liveSandbox,
        together: true,
      })
    ).toBe(false);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief, settledReply, plainRouterMessage],
        place: liveSandbox,
        together: true,
      })
    ).toBe(false);
    expect(
      workerStarting({
        inProgress: true,
        messages: [brief],
        place: liveSandbox,
        together: true,
      })
    ).toBe(true);
  });
});
