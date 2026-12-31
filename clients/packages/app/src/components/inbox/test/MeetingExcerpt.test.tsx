import { TaskFeedEntryRow } from "@comma/ui/components/task-feed";
import { expect, it } from "vitest";
import { renderWithLocale } from "../../../test/renderWithLocale";
import { inboxTaskSubtitle } from "../InboxGroup";

it("translates the latest agent text and leaves cloud dispatches alone", () => {
  expect(
    inboxTaskSubtitle(" Meeting detected. Waiting for recording. ", "done", "zh-CN")
  ).toBe("检测到会议，等待开始录音。");
  expect(inboxTaskSubtitle("Sending Robin to join the meeting…", "done", "zh-CN")).toBe(
    "Sending Robin to join the meeting…"
  );
});

it("keeps worker instructions out of a feed entry as the language changes", () => {
  const { container, switchLocale } = renderWithLocale(
    <TaskFeedEntryRow
      entry={{
        id: "meeting",
        groupId: "group",
        conversationId: "meeting",
        clusterKey: "key",
        triggerKind: "brief",
        triggerText: " Process this saved meeting recording in THIS Task.",
        taskTitle: "Demo",
        taskStatus: "done",
        statusBucket: "done",
        taskUpdatedAt: 1,
        isLoop: false,
        occurredAt: 1,
        milestones: [],
        milestoneCount: 0,
        media: [],
        files: [],
      }}
    />
  );
  expect(container).toHaveTextContent("Meeting recording saved.");
  switchLocale("zh-CN");
  expect(container).toHaveTextContent("会议录音已保存。");
  expect(container).not.toHaveTextContent("Process this saved");
});
