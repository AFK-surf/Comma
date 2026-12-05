import { describe, expect, it } from "vitest";
import { parseConversationEvent } from "../../src/chat/http";
import { commaConversationEventSchema } from "../../src/comma/api-schemas";

describe("parseConversationEvent", () => {
  it("parses valid message_draft_delta events identically to the Zod schema", () => {
    const payload = {
      type: "message_draft_delta",
      conversation_id: "cnv_1",
      draft_id: "dft_1",
      response_key: "resp_1",
      revision: 42,
      status: "streaming",
      text: "Hello",
      delta: "Hello",
      source_message_ids: ["msg_1"],
    };
    expect(parseConversationEvent(payload)).toEqual(
      commaConversationEventSchema.parse(payload)
    );
  });

  it("rejects out-of-range revision values identically to the Zod schema", () => {
    const unsafeRevision = {
      type: "message_draft_delta",
      conversation_id: "cnv_1",
      draft_id: "dft_1",
      revision: 9007199254740992,
      delta: "Hello",
    };
    expect(() => commaConversationEventSchema.parse(unsafeRevision)).toThrow();
    expect(() => parseConversationEvent(unsafeRevision)).toThrow();

    const negativeRevision = {
      ...unsafeRevision,
      revision: -1,
    };
    expect(() => commaConversationEventSchema.parse(negativeRevision)).toThrow();
    expect(() => parseConversationEvent(negativeRevision)).toThrow();
  });
});
