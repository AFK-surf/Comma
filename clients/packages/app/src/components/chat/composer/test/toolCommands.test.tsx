import { initializeCommaI18n, messages } from "@comma/i18n";
import { expect, it } from "vitest";
import { bubbleCommand, toolCommands } from "../toolCommands";

it("localizes command chips without changing the slash commands", () => {
  try {
    initializeCommaI18n(["zh-CN"]);
    expect(toolCommands.map((tool) => [tool.skillId, tool.label(messages)])).toEqual([
      ["computer-use", "操控电脑"],
      ["browser-use", "操控浏览器"],
      ["new-task", "新建任务"],
      ["mini-app-builder", "新建应用"],
    ]);
    expect(bubbleCommand("new-widget")?.label(messages)).toBe("新建小组件");
  } finally {
    initializeCommaI18n(["en"]);
  }
  expect(bubbleCommand("new-task")?.label(messages)).toBe("New task");
});
