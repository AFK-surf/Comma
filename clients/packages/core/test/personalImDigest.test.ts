import { describe, expect, it } from "vitest";
import {
  canonicalPersonalImSendJson,
  computePersonalImContentSha256,
} from "../src/personalImDigest.ts";

describe("personalImDigest", () => {
  it("matches Elixir Comma.PersonalIM.content_sha256/1 for Chinese, newline, and emoji", () => {
    const spec = {
      provider: "feishu",
      senderOpenId: "  ou_sender_1  ",
      targetType: "chat_id",
      targetId: "oc_chat_1",
      replyToMessageId: "   ",
      replyInThread: false,
      text: "你好，会议改到明天 10:00\n请确认 🚀",
      attributionApplied: true,
      attributionText: "经 Comma 发送",
    };

    expect(canonicalPersonalImSendJson(spec)).toBe(
      '{"provider":"feishu","sender_open_id":"ou_sender_1","target_type":"chat_id","target_id":"oc_chat_1","reply_to_message_id":null,"reply_in_thread":false,"text":"你好，会议改到明天 10:00\\n请确认 🚀","attribution_applied":true,"attribution_text":"经 Comma 发送"}'
    );
    expect(computePersonalImContentSha256(spec)).toBe(
      "1e5f57a10983ad2bc36cee27a03350b23c508a1af7d6e5b807cc26ead6acaad0"
    );
  });

  it("matches Elixir Comma.PersonalIM.content_sha256/1 for Lark reply with quotes and null optional fields", () => {
    const spec = {
      provider: "lark",
      senderOpenId: undefined,
      targetType: "open_id",
      targetId: "ou_peer_2",
      replyToMessageId: "om_msg_99",
      replyInThread: true,
      text: 'Draft / review "Q4" notes',
      attributionApplied: false,
      attributionText: "",
    };

    expect(canonicalPersonalImSendJson(spec)).toBe(
      '{"provider":"lark","sender_open_id":null,"target_type":"open_id","target_id":"ou_peer_2","reply_to_message_id":"om_msg_99","reply_in_thread":true,"text":"Draft / review \\"Q4\\" notes","attribution_applied":false,"attribution_text":null}'
    );
    expect(computePersonalImContentSha256(spec)).toBe(
      "3bebe8cf696acd2c8d9a67f88bde668ce416b937550e4a7216b1e1ef7acbfd83"
    );
  });

  it("preserves literal \\uXXXX text and matches Elixir Jason for tabs/quotes/backslashes", () => {
    const literalEscapeSpec = {
      provider: "feishu",
      senderOpenId: "ou_1",
      targetType: "chat_id",
      targetId: "oc_1",
      replyToMessageId: null,
      replyInThread: false,
      text: "use \\ucafe or \\u00e9",
      attributionApplied: false,
      attributionText: null,
    };

    expect(canonicalPersonalImSendJson(literalEscapeSpec)).toContain(
      '"text":"use \\\\ucafe or \\\\u00e9"'
    );
    expect(computePersonalImContentSha256(literalEscapeSpec)).toBe(
      "412c5b5e1a47e70f64f210652d5b1416272a7d622af53c9aa3ec9290486c2636"
    );

    const mixedSpec = {
      provider: "feishu",
      senderOpenId: "ou_1",
      targetType: "chat_id",
      targetId: "oc_1",
      replyToMessageId: null,
      replyInThread: false,
      text: 'line1\tcol2\r\n"quoted" \\ 汉字 🚀',
      attributionApplied: true,
      attributionText: "经 Comma 发送",
    };
    expect(computePersonalImContentSha256(mixedSpec)).toBe(
      "10606b5e5f1dca421c195dcea06ba40d50db346fa027e4b37a2e9ece0e244965"
    );
  });

  it("changes digest when any covered field changes", () => {
    const base = {
      provider: "feishu",
      senderOpenId: "ou_1",
      targetType: "chat_id",
      targetId: "oc_1",
      replyToMessageId: null,
      replyInThread: false,
      text: "Hello",
      attributionApplied: false,
      attributionText: null,
    };

    const baseHash = computePersonalImContentSha256(base);
    const diffTextHash = computePersonalImContentSha256({
      ...base,
      text: "Hello!",
    });
    const diffAttrHash = computePersonalImContentSha256({
      ...base,
      attributionApplied: true,
      attributionText: "Sent via Comma",
    });

    expect(diffTextHash).not.toBe(baseHash);
    expect(diffAttrHash).not.toBe(baseHash);
  });
});
