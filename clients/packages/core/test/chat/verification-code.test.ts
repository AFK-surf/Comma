// The verification code of an Agent's message in a window's view (`chatView`), and the receipt that a person used a
// proactive message (`chat.recordProactiveInteraction`).
import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it, vi } from "vitest";
import type { ChatVerificationCodePart } from "@comma/chat-contract";
import type { ChatViewValue } from "../../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../../src/testing/index.ts";

const base = "/v1/comma/groups/grp_1/conversations/cnv_1";
const proactive = {
  proactive_owner: "usr_1",
  mail_source: "gmail",
  proactive_pool: "code",
};

const message = (
  seq: number,
  text: string,
  verificationCode?: unknown,
  extra: Record<string, unknown> = {}
) => ({
  message_id: `m${seq}`,
  seq,
  kind: "message",
  actor_type: "agent",
  agent_id: "agt_1",
  created_at: seq,
  content: [
    {
      type: "text",
      text,
      ...(verificationCode ? { verification_code: verificationCode } : {}),
    },
  ],
  ...extra,
});

const home = (messages: unknown[]) => ({
  group_id: "grp_1",
  id: "cnv_1",
  kind: "user_chat",
  title: "Home",
  status: "open",
  messages,
});

/** A window on Home: with the server's `messages`, or offline without. */
async function open(messages: unknown[] | undefined, host = new FakeHost()) {
  host.api
    .onStream(`${base}/events`)
    .onStream("/v1/comma/groups/grp_1/conversations/events")
    .on("GET", base, messages ? home(messages) : offline());
  const core = startTestCore(host);
  core.observeSession(signedIn());
  const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
    schedule: () => undefined,
  });
  let value: ChatViewValue | undefined;
  client.subscribe(
    {
      topic: "chatView",
      workspace: "wsp_1",
      group: "grp_1",
      conversation: "cnv_1",
      surface: "win_main",
    },
    (v) => (value = v as ChatViewValue),
    () => undefined
  );
  await host.time!.pass(100);
  const shown = (id: string) =>
    value!.state!.messages.find((item) => item.messageId === id)!;
  const codes = (id: string) =>
    (shown(id).parts ?? []).filter(
      (part): part is ChatVerificationCodePart => part.kind === "verification-code"
    );
  return { client, codes, host, shown };
}

describe("an Agent's verification code", () => {
  it("is a part of its own in the sentence, in each place outside a link", async () => {
    const text =
      "Acme Cloud 验证码：482-910，再说一遍 482910。[原邮件](https://mail.example.com/482910)";
    const { shown } = await open([
      message(1, text, { code: "482910", service: "Acme Cloud" }),
    ]);
    const part = {
      kind: "verification-code",
      code: "482910",
      messageId: "m1",
      service: "Acme Cloud",
    };
    expect(shown("m1").parts).toEqual([
      { kind: "markdown", text: "Acme Cloud 验证码：" },
      { ...part, matchedText: "482-910" },
      { kind: "markdown", text: "，再说一遍 " },
      { ...part, matchedText: "482910" },
      { kind: "markdown", text: "。[原邮件](https://mail.example.com/482910)" },
    ]);
    expect(shown("m1").text).toBe(text);
  });

  it("stays, however old it is", async () => {
    const { codes } = await open([
      message(1, "Code 482910", { code: "482910", expires_at: 5 }),
      message(2, "Code 771204", { code: "771204" }),
    ]);
    expect(["m1", "m2"].map((id) => codes(id)[0]?.code)).toEqual(["482910", "771204"]);
  });

  it("leaves the text whole when the block is not a code the text shows, or a person sent it", async () => {
    const code = { code: "482910" };
    const { codes, shown } = await open([
      message(1, "Your code is 1482910.", code),
      message(2, "验证码：已过期。", { expired: true, expires_at: 5 }),
      message(3, "Your code is 482910."),
      message(4, "My code is 482910.", code, { actor_type: "user", user_id: "usr_1" }),
    ]);
    for (const id of ["m1", "m2", "m3", "m4"]) expect(codes(id)).toEqual([]);
    expect(shown("m1").parts).toEqual([
      { kind: "markdown", text: "Your code is 1482910." },
    ]);
  });

  it("steps back when a later message brings a code of the same service", async () => {
    const { codes } = await open([
      message(1, "Code 111111", {
        code: "111111",
        service: "Acme Cloud",
      }),
      message(2, "Code 222222", {
        code: "222222",
        service: "Birch Bank",
      }),
      message(3, "Code 333333", {
        code: "333333",
        service: " acme  cloud",
      }),
      message(4, "Code 444444", { code: "444444" }),
      message(5, "Code 555555", { code: "555555" }),
    ]);
    expect(
      ["m1", "m2", "m3", "m4", "m5"].map((id) => codes(id)[0]!.superseded === true)
    ).toEqual([true, false, false, false, false]);
  });

  it("stays in the text for a client that has no drawing for it", async () => {
    vi.resetModules();
    const codes = await import("../../src/chat/model/verificationCodes.ts");
    const block = { code: "482910" };
    expect(codes.verificationCodeParts("Code 482910", block, "m1")).toHaveLength(2);
    codes.keepVerificationCodesInText();
    expect(codes.verificationCodeParts("Code 482910", block, "m1")).toBeUndefined();
  });
});

describe("a notification of a message with a code", () => {
  it.each([
    ["Acme Cloud 验证码：482910", "Acme Cloud", "Acme Cloud 验证码"],
    ["验证码：482910", undefined, "收到一条验证码"],
    ["Your code is 482910", "Acme Cloud", "Acme Cloud verification code"],
    ["Your code is 482910", undefined, "Verification code received"],
  ])("does not say it, from the start: %s", async (text, service, preview) => {
    const { shown } = await open([message(1, text, { code: "482910", service })]);
    expect(shown("m1").notice?.preview).toBe(preview);
  });

  it("does not say one the message does not point out", async () => {
    const { shown } = await open([
      message(1, "Codes 482910 or 771204", undefined, { metadata: proactive }),
    ]);
    expect(shown("m1").notice?.preview).toBe("Verification code received");
  });
});

describe("a receipt for a proactive message", () => {
  it("is offered only for an Agent's proactive mail or brief", async () => {
    const code = { code: "482910" };
    const { shown } = await open([
      message(1, "Code 482910", code, { metadata: proactive }),
      message(2, "Code 482910", code, {
        metadata: { proactive_owner: "usr_1", mail_source: "gmail" },
      }),
      message(3, "Two mails", undefined, {
        metadata: { proactive_owner: "usr_1", mail_source: "gmail" },
      }),
      message(4, "Good morning", undefined, {
        metadata: { proactive_owner: "usr_1", proactive_morning_brief: true },
      }),
      message(5, "Hello", undefined, { metadata: { proactive_owner: "usr_1" } }),
      message(6, "Hello", undefined, { metadata: { mail_source: "gmail" } }),
      message(7, "Hello", undefined, {
        actor_type: "user",
        user_id: "usr_1",
        metadata: proactive,
      }),
    ]);
    expect(
      [1, 2, 3, 4, 5, 6, 7].map((seq) => shown(`m${seq}`).proactiveReceiptEligible)
    ).toEqual(["code", "code", "link", "link", undefined, undefined, undefined]);
  });

  it("says only the action, once, and a refusal reaches no one", async () => {
    const { client, host } = await open([
      message(1, "Code 482910", { code: "482910" }),
    ]);
    const path = `${base}/messages/m1/interactions`;
    host.api.on("POST", path, () => json(500, { error: { code: "failed" } }));
    const named = { groupId: "grp_1", conversationId: "cnv_1", messageId: "m1" };
    const answer = client.call("chat.recordProactiveInteraction", {
      ...named,
      action: "copied",
    });
    await host.time!.pass(60_000);
    await expect(answer).resolves.toBeNull();
    const sent = host.api.requests.filter((request) => request.path === path);
    expect(sent).toHaveLength(1);
    expect(sent[0]!.body).toEqual({ action: "copied" });
  });
});
