import {
  attachTextsToMessage,
  decodeUserMessage,
  forwardedText,
} from "@comma/core/chat";
import { describe, expect, it } from "vitest";
import {
  deterministicHomeWidgetId,
  emptyHomeLayout,
} from "../../../../../home/spaces/homeLayoutModel";
import { resolveStandingHomeWidgets } from "../../../../../home/spaces/useStandingHomeWidget";
import {
  parseHomeWidgetReplyAttachedText,
  widgetPreviewKind,
  widgetReplyAttachedText,
  widgetTargetAttachedText,
} from "../../../../../home/spaces/widgetRequest";
import type { TaskViewModel } from "../../../../../tasks/useWorkspaceTasks";

describe("widgetReplyAttachedText & parseHomeWidgetReplyAttachedText", () => {
  it("round-trips structured widget reply metadata cleanly through wire encoding and decoding", () => {
    const attached = widgetReplyAttachedText({
      id: "hwg_11111111-1111-4111-8111-111111111111",
      title: "Prices\nWeekly",
      kind: "custom_ui",
      subtitle: "Launch\tSpace",
    });
    const wire = attachTextsToMessage("Add humidity", [attached]);
    const decoded = decodeUserMessage(wire);

    expect(decoded.body).toBe("Add humidity");
    expect(decoded.texts).toHaveLength(1);
    const parsed = parseHomeWidgetReplyAttachedText(decoded.texts![0]!);
    expect(parsed).toEqual({
      widgetId: "hwg_11111111-1111-4111-8111-111111111111",
      title: "Prices Weekly",
      kind: "custom_ui",
      subtitle: "Launch Space",
    });

    const largeAttached = widgetReplyAttachedText({
      id: "hwg_33333333-3333-4333-8333-333333333333",
      title: "Meetings",
      kind: "meetings",
      subtitle: "Home",
      size: "large",
    });
    const largeDecoded = decodeUserMessage(
      attachTextsToMessage("Move earlier", [largeAttached])
    );
    expect(parseHomeWidgetReplyAttachedText(largeDecoded.texts![0]!)).toEqual({
      widgetId: "hwg_33333333-3333-4333-8333-333333333333",
      title: "Meetings",
      kind: "meetings",
      subtitle: "Home",
      size: "large",
    });
  });

  it("ignores non-reply home_widget targets (New widget / Refresh) and non-home_widget sources", () => {
    expect(
      parseHomeWidgetReplyAttachedText(
        widgetTargetAttachedText("hwg_22222222-2222-4222-8222-222222222222")
      )
    ).toBeUndefined();
    expect(
      parseHomeWidgetReplyAttachedText({
        source: "Linear",
        text: "target_widget_id: hwg_22222222-2222-4222-8222-222222222222\nwidget_action: reply",
      })
    ).toBeUndefined();
  });

  it("maps widget kinds consistently with Pion", () => {
    expect(widgetPreviewKind({ kind: "builtin", builtin: "meetings" })).toBe(
      "meetings"
    );
    expect(widgetPreviewKind({ kind: "builtin", builtin: "collabs" })).toBe("collabs");
    expect(widgetPreviewKind({ kind: "loop_ui" })).toBe("loop");
    expect(widgetPreviewKind({ kind: "schedule_ui" })).toBe("loop");
    expect(widgetPreviewKind({ kind: "custom_ui" })).toBe("custom_ui");
  });

  it("strips Attached text from home_widget blocks in forwardedText", () => {
    const wire = attachTextsToMessage("Add hourly humidity", [
      widgetReplyAttachedText({
        id: "hwg_11111111-1111-4111-8111-111111111111",
        title: "Tokyo, JP",
        kind: "custom_ui",
        subtitle: "Home",
      }),
    ]);
    expect(forwardedText(wire)).toBe("Add hourly humidity");
  });
});

describe("resolveStandingHomeWidgets", () => {
  it("resolves auto-placed builtins and running Loops not written to state.widgets", () => {
    const ws = "workspace-a";
    const state = { ...emptyHomeLayout, workspaceId: ws };
    const loopTask = {
      conversationId: "conv_loop_1",
      groupId: "grp_1",
      id: "task_loop_1",
      loop: { cadence: { every: "1h" }, state: "active" },
      statusBucket: "loops",
      title: "Live Weather Loop",
      together: [],
      updatedAt: 100,
      workspaceId: ws,
    } as unknown as TaskViewModel;
    const collabLoopTask = {
      conversationId: "conv_loop_collab",
      groupId: "grp_1",
      id: "task_loop_collab",
      loop: { cadence: { every: "1h" }, state: "active" },
      statusBucket: "loops",
      title: "Shared Loop",
      together: [{ id: "u2", name: "Alex" }],
      updatedAt: 101,
      workspaceId: ws,
    } as unknown as TaskViewModel;

    const { tasksByConversationId, widgetsById } = resolveStandingHomeWidgets(state, [
      loopTask,
      collabLoopTask,
    ]);
    const meetingsId = deterministicHomeWidgetId(ws, "builtin", "meetings");
    const collabsId = deterministicHomeWidgetId(ws, "builtin", "collabs");
    const loopWidgetId = deterministicHomeWidgetId(ws, "loop", "conv_loop_1");
    const collabWidgetId = deterministicHomeWidgetId(ws, "loop", "conv_loop_collab");

    expect(widgetsById.get(meetingsId)?.builtin).toBe("meetings");
    expect(widgetsById.get(collabsId)?.builtin).toBe("collabs");
    expect(widgetsById.get(loopWidgetId)?.loopId).toBe("conv_loop_1");
    expect(widgetsById.get(collabWidgetId)).toBeUndefined();
    expect(tasksByConversationId.get("conv_loop_1")?.title).toBe("Live Weather Loop");
  });

  it("omits ended Loops with no custom UI so previews fall back to snapshot", () => {
    const ws = "workspace-a";
    const state = { ...emptyHomeLayout, workspaceId: ws };
    const { widgetsById } = resolveStandingHomeWidgets(state, []);
    const loopWidgetId = deterministicHomeWidgetId(ws, "loop", "conv_loop_gone");
    expect(widgetsById.get(loopWidgetId)).toBeUndefined();
  });
});

import {
  normalizeLegacyNewWidgetText,
  widgetCreateAttachedText,
} from "../../../../../home/spaces/widgetRequest";

describe("New widget metadata & legacy bubble normalization", () => {
  it("encodes target Space routing metadata in hidden home_widget attached text", () => {
    const attached = widgetCreateAttachedText({
      id: "hwg_11111111-1111-4111-8111-111111111111",
      spaceId: "hsp_comma",
      spaceName: "Comma",
    });
    expect(attached.source).toBe("home_widget");
    expect(attached.text).toContain(
      "target_widget_id: hwg_11111111-1111-4111-8111-111111111111"
    );
    expect(attached.text).toContain("widget_action: create");
    expect(attached.text).toContain("target_space_id: hsp_comma");
    expect(attached.text).toContain("target_space_name: Comma");
  });

  it("normalizes legacy English and Chinese New widget prefixes to /new-widget command tag", () => {
    expect(
      normalizeLegacyNewWidgetText("New widget for Comma: 盯一下 cue 仓库的 pr")
    ).toBe("/new-widget 盯一下 cue 仓库的 pr");
    expect(
      normalizeLegacyNewWidgetText("New widget for Comma 盯一下 cue 仓库的 pr", true)
    ).toBe("/new-widget 盯一下 cue 仓库的 pr");
    expect(
      normalizeLegacyNewWidgetText("新建小组件，放在「首页」：盯一下 cue 仓库的 pr")
    ).toBe("/new-widget 盯一下 cue 仓库的 pr");
    expect(normalizeLegacyNewWidgetText("Plain message without prefix")).toBe(
      "Plain message without prefix"
    );
  });
});
