// A row's words are the client's: from its source, lane and state, in English or Simplified Chinese (the server sends
// only the title).
import { describe, expect, it } from "vitest";

import { ANCHOR_TYPES } from "../anchor-trigger";
import { proposalLabels } from "../labels";

describe("proposalLabels", () => {
  it.each([
    ["gmail", "Gmail"],
    ["outlook", "Outlook"],
  ] as const)(
    "names %s threads in both languages unless the task has a status",
    (source, name) => {
      const en = proposalLabels("en");
      const zh = proposalLabels("zh-CN");
      expect(en.subtitle(source, "T", undefined)).toBe(`Task from ${name} thread`);
      expect(en.subtitle(source, "R", undefined)).toBe(`PRD draft from ${name} thread`);
      expect(zh.subtitle(source, "T", undefined)).toBe(`来自 ${name} 邮件的任务`);
      expect(zh.subtitle(source, "R", undefined)).toBe(`根据 ${name} 邮件起草的 PRD`);
      expect(zh.subtitle(source, "T", "created")).toBe("任务已创建");
    }
  );

  it("says where each row came from, by lane, in either language", () => {
    const en = proposalLabels("en");
    const zh = proposalLabels("zh-CN");
    expect(en.subtitle("lark", "T", undefined)).toBe("Task from Lark discussion");
    expect(zh.subtitle("feishu", "T", undefined)).toBe("来自飞书讨论的任务");
    expect(en.subtitle("slack", "T", undefined)).toBe("Task from Slack thread");
    expect(en.subtitle("notion", "R", undefined)).toBe("PRD draft from Notion page");
    expect(zh.subtitle("github", "T", undefined)).toBe("来自 GitHub 的任务");
    expect(zh.subtitle("drive", "R", undefined)).toBe(
      "根据 Google 云端硬盘文件起草的 PRD"
    );
    for (const source of ANCHOR_TYPES)
      for (const lane of ["R", "T"] as const) {
        expect(en.subtitle(source, lane, undefined)).not.toBe("");
        // No English sentence in Chinese: only product names.
        expect(zh.subtitle(source, lane, undefined)).not.toMatch(
          /\b(from|draft|Task)\b/
        );
      }
  });

  it("says what an Apply is doing instead, whatever the source", () => {
    expect(proposalLabels("en").subtitle("linear", "T", "applying")).toBe(
      "Creating Task…"
    );
    expect(proposalLabels("zh").subtitle("linear", "T", "applying")).toBe(
      "正在创建任务…"
    );
    expect(proposalLabels("en").subtitle("slack", "R", "created")).toBe("Task created");
    expect(proposalLabels("zh").subtitle("slack", "R", "created")).toBe("任务已创建");
  });

  it("distinguishes PRD, image, and interactive demo subtitles for Lane R in both languages", () => {
    const en = proposalLabels("en");
    const zh = proposalLabels("zh-CN");
    expect(en.subtitle("slack", "R", undefined, "prd")).toBe(
      "PRD draft from Slack thread"
    );
    expect(en.subtitle("slack", "R", undefined, "image")).toBe(
      "Image draft from Slack thread"
    );
    expect(en.subtitle("slack", "R", undefined, "demo")).toBe(
      "Interactive demo from Slack thread"
    );
    expect(zh.subtitle("slack", "R", undefined, "prd")).toBe(
      "根据 Slack 讨论起草的 PRD"
    );
    expect(zh.subtitle("slack", "R", undefined, "image")).toBe(
      "根据 Slack 讨论生成的图片"
    );
    expect(zh.subtitle("slack", "R", undefined, "demo")).toBe(
      "根据 Slack 讨论生成的交互原型"
    );
    expect(en.subtitle("slack", "R", "applying", "image")).toBe("Creating Task…");
    expect(zh.subtitle("slack", "R", "created", "demo")).toBe("任务已创建");
  });
});
