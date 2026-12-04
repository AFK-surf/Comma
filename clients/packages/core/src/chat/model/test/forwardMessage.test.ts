import { describe, expect, it } from "vitest";
import { forwardPreview, forwardedText } from "../forwardMessage";

const agent = {
  actorType: "agent" as const,
  role: "assistant" as const,
  delivery: "sent" as const,
  attachments: [] as never[],
  text: "",
};

describe("what a send into a Task together carries", () => {
  it("keeps the words and drops what leads back to the source", () => {
    expect(
      forwardedText(
        [
          "Launch plan is ready, see [the brief](comma://task/abc) and /workspace/notes/plan.md.",
          "",
          "```comma:card",
          '{"kind":"task"}',
          "```",
          "",
          "Attached files in your workspace:",
          "- plan.pdf (workspace file: /uploads/plan.pdf)",
        ].join("\n")
      )
    ).toBe("Launch plan is ready, see the brief and plan.md.");
  });

  it("cuts a path or Comma link that follows Chinese text with no space", () => {
    expect(forwardedText("文件在/drive/reports/q3.pdf，请看")).toBe(
      "文件在q3.pdf，请看"
    );
    expect(forwardedText("见comma://task/abc 详情")).toBe("见 详情");
  });

  it("an Agent's message carries its servable files; a person's carries none", () => {
    const files = [
      { blockType: "file" as const, attachmentIndex: 1, fileName: "plan.pdf" },
      { blockType: "image" as const, attachmentIndex: 2, fileName: "chart.png" },
      // Descriptive only: the server cannot serve it.
      { blockType: "file" as const, fileName: "local.txt" },
    ];
    expect(forwardPreview({ ...agent, text: "Done.", attachments: files })).toEqual({
      text: "Done.",
      files: [
        { index: 1, name: "plan.pdf", kind: "file" },
        { index: 2, name: "chart.png", kind: "image" },
      ],
    });
    expect(
      forwardPreview({
        ...agent,
        actorType: "user",
        role: "user",
        text: "Please review",
        attachments: files,
      })
    ).toEqual({ text: "Please review", files: [] });
  });

  it("nothing to send: a system line, a message not sent yet, one with nothing that arrives", () => {
    expect(
      forwardPreview({ ...agent, actorType: "system", text: "Joined" })
    ).toBeNull();
    expect(forwardPreview({ ...agent, delivery: "sending", text: "Hi" })).toBeNull();
    expect(forwardPreview({ ...agent, delivery: "failed", text: "Hi" })).toBeNull();
    expect(forwardPreview({ ...agent, text: "```comma:card\n{}\n```" })).toBeNull();
  });
});
