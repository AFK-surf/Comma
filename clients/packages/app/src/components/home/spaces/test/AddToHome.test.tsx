import { renderWithLocale } from "../../../../test/renderWithLocale";
import { visibleReplyThreadMessages } from "../../../chat/thread/replies/ReplyThreadOverlay";
import { buildConversationLayout } from "../../../chat/thread/layout/conversationLayout";
import { messageRelationships } from "../../../chat/thread/replies/messageRelationships";
import type { ChatMessage } from "@comma/core/chat";
import type { HomeWidgetRecord } from "../homeLayoutModel";
import { elementKey, trustedInlineTag } from "@comma/core/markdown";
import { messageMarkdownElements } from "../../../chat/thread/inline/MessageInlineElements";
import {
  buildHomeWidgetAwaitingContext,
  isDynamicUiHiddenInChat,
  isHiddenWidgetOnlyAssistantMessage,
} from "../AddToHome";
import {
  CoreProvider,
  type CoreClient,
  type HomeLayoutValue,
  type HomeSpace,
  type HomeWidget,
} from "@comma/core-client";
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, fireEvent, render, screen } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import { Toaster } from "@comma/ui/components/toast";
import { beforeEach, expect, it, vi } from "vitest";
import { CommaAuthContext, type CommaAuthContextValue } from "../../../auth-context";
import { HomeSpacesScope } from "../../../homeSpacesFlag";
import { AddToHome, HomeDynamicUiSlot } from "../AddToHome";
import type { HomeLayoutAdapter } from "../homeLayoutAdapter";
import {
  deterministicHomeWidgetId,
  homeDefaultSpaceId,
  homeSpaceWidgetLimit,
  readyHomeWidgets,
  resolveHomeWidgets,
} from "../homeLayoutModel";
import {
  isRealUiRef,
  projectHomeLayoutValue,
  useReaderHomeLayout,
} from "../useReaderHomeLayout";

beforeEach(() => localStorage.clear());

const space = (id: string, more: Partial<HomeSpace> = {}): HomeSpace => ({
  id,
  workspace_id: "ws",
  name: id,
  icon: "home",
  theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
  sort_order: 0,
  is_default: false,
  revision: 1,
  created_at: testEpoch,
  updated_at: testEpoch,
  ...more,
});
const first = space("sp_first", { is_default: true, name: "Home" });
const work = space("sp_work", { name: "Work", sort_order: 1 });
const trip = space("sp_trip", { name: "Trip", sort_order: 2 });

function show(
  spaces: HomeSpace[],
  activeSpaceId: string,
  enabled = true,
  widgets: HomeWidget[] = []
) {
  const call = vi.fn((_name: string, _params: unknown) => new Promise(() => {}));
  const value: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces,
    widgets,
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId,
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn((_topic: unknown, next: (value: unknown) => void) => {
    next(value);
    return () => {};
  });
  const client = { call, subscribe } as unknown as CoreClient;
  let layout: HomeLayoutAdapter | undefined;
  const Home = () => {
    layout = useReaderHomeLayout("ws", "u").layout;
    return null;
  };
  const { switchLocale: setLocale } = renderWithLocale(
    <HomeSpacesScope enabled={enabled}>
      <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
        <CoreProvider client={client}>
          <Home />
          <AddToHome
            groupId="g"
            part={{
              kind: "dynamic-ui",
              uiRef: "ui-rates",
              contentId: "c",
              title: "Rates",
              summary: "1.08",
              version: 5,
              conversationId: "cnv",
              messageId: "m",
              attachmentIndex: 0,
            }}
            workspaceId="ws"
          />
          <Toaster />
        </CoreProvider>
      </CommaAuthContext>
    </HomeSpacesScope>
  );
  const add = async () => {
    await act(async () =>
      fireEvent.click(screen.getByRole("button", { name: /^Add to / }))
    );
    return call.mock.calls.find(([name]) => name === "homeLayout.pinWidget")?.[1];
  };
  return { setLocale, add, call, layout: layout!, subscribe };
}

it("goes to the Space the reader is in, and asks nothing where there is one", async () => {
  const { add, setLocale } = show([first], "sp_first");
  expect(screen.queryByTestId("home-widget-space")).toBeNull();
  expect(await add()).toMatchObject({ spaceId: "sp_first", uiRef: "ui-rates" });
  const undo = await screen.findByRole("button", { name: "Undo" });
  setLocale("zh-CN");
  expect(screen.getByText("已把“Rates”放到“主页”")).toBeVisible();
  expect(screen.getByRole("button", { name: "撤销" })).toBe(undo);
  setLocale("en");
  expect(screen.getByText("Added Rates to Home")).toBeVisible();
  expect(screen.getByRole("button", { name: "Undo" })).toBe(undo);
});

it("starts at the Space the reader is in, and goes to the one they choose", async () => {
  const { add } = show([first, work, trip], "sp_work");
  expect(screen.getByRole("button", { name: "Add to Work" })).toBeTruthy();
  const choice = screen.getByTestId("home-widget-space");
  await act(async () => fireEvent.click(choice));
  await act(async () =>
    fireEvent.click(screen.getByRole("menuitemradio", { name: "Trip" }))
  );
  expect(screen.getByRole("button", { name: "Add to Trip" })).toBeTruthy();
  expect(await add()).toMatchObject({ spaceId: "sp_trip" });
});

const addButton = () => screen.queryByRole("button", { name: /Add to Home/ });

it("does not hide Add to Home while another widget is still being made", async () => {
  const call = vi.fn((_name: string, _params: unknown) => new Promise(() => {}));
  const value: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces: [first, work],
    widgets: [
      {
        id: "hwg_making",
        workspace_id: "ws",
        space_id: "sp_work",
        kind: "custom_ui",
        size: "large",
        sort_order: 0,
        col: 0,
        title: "Making",
        phase: "working",
        placement_owner: "user",
        view_rev: 1,
        state_json: {},
        records: [],
        revision: 1,
        created_at: testEpoch,
        updated_at: testEpoch,
      },
    ],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "sp_first",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
    next(value);
    return () => {};
  });
  const client = { call, subscribe } as unknown as CoreClient;
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="en">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <AddToHome
              groupId="g"
              part={{
                kind: "dynamic-ui",
                uiRef: "ui-rates",
                contentId: "c",
                title: "Rates",
                summary: "1.08",
                version: 5,
                conversationId: "cnv",
                messageId: "m",
                attachmentIndex: 0,
              }}
              workspaceId="ws"
            />
            <Toaster />
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  // Another widget in phase "working" must not globally hide Add to Home for this card.
  expect(addButton()).not.toBeNull();
});

it("says that a Space is full, and not that the page was added", async () => {
  const filledWidgets: HomeWidget[] = Array.from(
    { length: homeSpaceWidgetLimit },
    (_, index) => ({
      id: `hwg_page_${index}`,
      workspace_id: "ws",
      space_id: "sp_first",
      kind: "custom_ui",
      size: "large",
      sort_order: index,
      col: 0,
      title: `Page ${index}`,
      phase: "pinned",
      placement_owner: "user",
      view_rev: 1,
      state_json: {},
      records: [],
      revision: 1,
      created_at: testEpoch,
      updated_at: testEpoch,
    })
  );
  show([first], "sp_first", true, filledWidgets);
  await act(async () => fireEvent.click(addButton()!));
  expect(await screen.findByText(/is full/)).toBeInTheDocument();
  expect(screen.queryByText(/^Added/)).toBeNull();
  expect(addButton()).not.toBeNull();
});

it("uses parameterized zh-CN label and forwards loaded uiPayload on pinWidget", async () => {
  const payload = { version: 5, view: { type: "surface", title: "Rates" } };
  const call = vi.fn((_name: string, _params: unknown) =>
    Promise.resolve({ id: "hwg_new" })
  );
  const zhWork = space("sp_work", { name: "工作", sort_order: 1 });
  const layoutVal: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces: [first, zhWork],
    widgets: [],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "sp_work",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn(
    (topic: { topic?: string }, next: (value: unknown) => void) => {
      if (topic?.topic === "dynamicUi") {
        next({ status: "ready", ui: payload });
      } else {
        next(layoutVal);
      }
      return () => {};
    }
  );
  const client = { call, subscribe } as unknown as CoreClient;
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <AddToHome
              groupId="g"
              part={{
                kind: "dynamic-ui",
                uiRef: "ui-rates",
                contentId: "c",
                title: "Rates",
                summary: "1.08",
                version: 5,
                conversationId: "cnv",
                messageId: "m",
                attachmentIndex: 0,
              }}
              workspaceId="ws"
            />
            <Toaster />
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  const btn = screen.getByRole("button", { name: "放到工作" });
  expect(btn).toBeTruthy();
  await act(async () => fireEvent.click(btn));
  const pinCall = call.mock.calls.find(
    ([name]) => name === "homeLayout.pinWidget"
  )?.[1];
  expect(pinCall).toMatchObject({ spaceId: "sp_work", uiPayload: payload });
});

const mkWidget = (id: string, sortOrder: number, col = 0): HomeWidget => ({
  id,
  workspace_id: "ws",
  space_id: "sp_first",
  kind: "custom_ui",
  size: "small",
  sort_order: sortOrder,
  col,
  title: id,
  phase: "pinned",
  placement_owner: "user",
  view_rev: 1,
  state_json: {},
  records: [],
  revision: 1,
  created_at: testEpoch,
  updated_at: testEpoch,
});

it("re-reads latest widgets after await pinWidget on top-insert so concurrent changes are preserved", async () => {
  let resolvePin: ((v: unknown) => void) | undefined;
  const call = vi.fn((name: string, _params: unknown) => {
    if (name === "homeLayout.pinWidget") {
      return new Promise((resolve) => {
        resolvePin = resolve;
      });
    }
    return Promise.resolve([]);
  });
  let pushLayout: ((v: HomeLayoutValue) => void) | undefined;
  const initial: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces: [first],
    widgets: [mkWidget("hwg_old", 0)],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "sp_first",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn(
    (topic: { topic?: string }, next: (value: unknown) => void) => {
      if (topic?.topic === "homeLayout") {
        pushLayout = next;
        next(initial);
      }
      return () => {};
    }
  );
  const client = { call, subscribe } as unknown as CoreClient;
  let layout: HomeLayoutAdapter | undefined;
  const Home = () => {
    layout = useReaderHomeLayout("ws", "u").layout;
    return null;
  };
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="en">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <Home />
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  const topId = "hwg_00000000-0000-4000-8000-000000000001";
  act(() => {
    layout!.dispatch({
      type: "widget.add",
      widget: {
        id: topId,
        spaceId: "home",
        kind: "custom_ui",
        size: "large",
        title: "Top",
      },
    });
  });
  // Concurrently before pinWidget resolves: hwg_old is deleted and hwg_arrived is added.
  act(() => {
    pushLayout!({
      ...initial,
      revision: 2,
      widgets: [mkWidget("hwg_arrived", 0)],
    });
  });
  await act(async () => {
    resolvePin!({ id: topId });
    await Promise.resolve();
  });
  const reorder = call.mock.calls.find(
    ([name]) => name === "homeLayout.reorderWidgets"
  )?.[1] as { items: Array<{ id: string; sortOrder: number }> } | undefined;
  expect(reorder?.items.map((i) => i.id)).toEqual([topId, "hwg_arrived"]);
});

it("hides full Dynamic UI and receipt pill in chat when already pinned on Home", async () => {
  const call = vi.fn((_name: string, _params: unknown) => Promise.resolve({}));
  const pinnedWidget: HomeWidget = {
    ...mkWidget("hwg_00000000-0000-4000-8000-000000000011", 0),
    space_id: "sp_work",
    title: "Rates",
    ui_ref: "ui-rates",
    ui_payload: { type: "card" },
  };
  const value: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces: [first, work],
    widgets: [pinnedWidget],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "sp_first",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
    next(value);
    return () => {};
  });
  const client = { call, subscribe } as unknown as CoreClient;
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="en">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <HomeDynamicUiSlot
              groupId="g"
              live
              part={{
                kind: "dynamic-ui",
                uiRef: "ui-rates",
                contentId: "c",
                title: "Rates",
                summary: "1.08",
                version: 5,
                conversationId: "cnv",
                messageId: "m",
                attachmentIndex: 0,
              }}
              workspaceId="ws"
            >
              <div data-testid="full-card">Full card</div>
            </HomeDynamicUiSlot>
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  expect(screen.queryByTestId("full-card")).toBeNull();
  expect(screen.queryByRole("button")).toBeNull();
});

it("materializes auto-discovered builtin and loop widgets with valid hwg_<uuid> IDs and loopId", async () => {
  const call = vi.fn((_name: string, _params: unknown) => Promise.resolve({}));
  const value: HomeLayoutValue = {
    workspace: "ws",
    loaded: true,
    spaces: [first],
    widgets: [],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "sp_first",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
    next(value);
    return () => {};
  });
  const client = { call, subscribe } as unknown as CoreClient;
  let layout: HomeLayoutAdapter | undefined;
  const Home = () => {
    layout = useReaderHomeLayout("ws", "u").layout;
    return null;
  };
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="en">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <Home />
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  await act(async () => {
    layout!.dispatch({
      type: "widget.add",
      widget: {
        id: "loop-task-42",
        spaceId: "home",
        kind: "loop_ui",
        loopId: "cnv_42",
        boundLoopId: "loop_42",
        size: "large",
        title: "Daily Digest",
      },
    });
    await Promise.resolve();
  });
  const pinCall = call.mock.calls.find(
    ([name]) => name === "homeLayout.pinWidget"
  )?.[1] as { id?: string; loopId?: string; sourceConversationId?: string } | undefined;
  expect(pinCall?.id).toMatch(
    /^hwg_[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
  );
  expect(pinCall?.loopId).toBe("loop_42");
  expect(pinCall?.sourceConversationId).toBe("cnv_42");

  // P0-1: auto-discovered loop card with boundLoopId === undefined must NOT send
  // task conversation id (cnv_42) as backend loopId so backend can backfill it.
  call.mockClear();
  await act(async () => {
    layout!.dispatch({
      type: "widget.add",
      widget: {
        id: "loop-task-42",
        spaceId: "home",
        kind: "loop_ui",
        loopId: "cnv_42",
        boundLoopId: undefined,
        size: "large",
        title: "Auto-discovered Digest",
      },
    });
    await Promise.resolve();
  });
  const autoPinCall = call.mock.calls.find(
    ([name]) => name === "homeLayout.pinWidget"
  )?.[1] as { id?: string; loopId?: string; sourceConversationId?: string } | undefined;
  expect(autoPinCall?.loopId).toBeUndefined();
  expect(autoPinCall?.sourceConversationId).toBe("cnv_42");
});

it("deterministicHomeWidgetId matches backend SHA-256 UUID v5 and dismissedLoopConversationIds prevents ghost loop resurrection", () => {
  expect(deterministicHomeWidgetId("ws_123", "builtin", "meetings")).toBe(
    "hwg_ea1674e8-a87f-593e-ac53-d40af116327e"
  );
  expect(deterministicHomeWidgetId("ws_123", "loop", "task_42")).toBe(
    "hwg_c2afd8f2-7ae5-54ad-88f7-5d4180f80bc8"
  );

  // Loop-bound custom_ui populates loopId orthogonally so resolveHomeWidgets does not spawn a duplicate loop_card.
  const projected = projectHomeLayoutValue({
    workspace: "ws_123",
    loaded: true,
    spaces: [
      {
        id: "hsp_home",
        workspace_id: "ws_123",
        name: "Home",
        icon: "home",
        theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
        sort_order: 0,
        is_default: true,
        revision: 1,
        created_at: 1,
        updated_at: 1,
      },
    ],
    widgets: [
      {
        id: "hwg_00000000-0000-4000-8000-000000000077",
        workspace_id: "ws_123",
        space_id: "hsp_home",
        kind: "custom_ui",
        size: "large",
        sort_order: 0,
        col: 0,
        title: "Digest UI",
        phase: "pinned",
        placement_owner: "user",
        ui_ref: "ui_77",
        ui_payload: { type: "card" },
        view_rev: 1,
        loop_id: "loop_42",
        source_conversation_id: "task_42",
        state_json: {},
        records: [],
        revision: 1,
        created_at: 1,
        updated_at: 1,
      },
    ],
    dismissedBuiltinTypes: ["meetings", "collabs"],
    dismissedLoopConversationIds: ["task_gone"],
    activeSpaceId: "hsp_home",
    revision: 1,
    failure: null,
  });

  expect(projected.state.widgets[0]?.loopId).toBe("task_42");
  expect(projected.state.widgets[0]?.boundLoopId).toBe("loop_42");
  const resolved = resolveHomeWidgets(projected.state, [
    { id: "task_42", scheduled: false },
    { id: "task_gone", scheduled: false },
    { id: "task_new", scheduled: true },
  ]);
  const homeWidgets = resolved.get(homeDefaultSpaceId) ?? [];
  expect(homeWidgets.map((w) => w.id)).toEqual([
    "hwg_00000000-0000-4000-8000-000000000077",
    deterministicHomeWidgetId("ws_123", "loop", "task_new"),
  ]);
});

it("useReaderHomeLayout unifies loop_ui widget removal to homeLayout.removeWidget (DELETE)", async () => {
  const call = vi.fn((_name: string, _params: unknown) => Promise.resolve({}));
  const value: HomeLayoutValue = {
    workspace: "ws_1",
    loaded: true,
    spaces: [
      {
        id: "hsp_home",
        workspace_id: "ws_1",
        name: "Home",
        icon: "home",
        theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
        sort_order: 0,
        is_default: true,
        revision: 1,
        created_at: 1,
        updated_at: 1,
      },
    ],
    widgets: [
      {
        id: "hwg_00000000-0000-4000-8000-000000000088",
        workspace_id: "ws_1",
        space_id: "hsp_home",
        kind: "loop_ui",
        size: "small",
        sort_order: 0,
        col: 0,
        title: "Daily Digest",
        phase: "pinned",
        placement_owner: "user",
        view_rev: 1,
        loop_id: "loop_88",
        source_conversation_id: "cnv_88",
        state_json: {},
        records: [],
        revision: 1,
        created_at: 1,
        updated_at: 1,
      },
    ],
    dismissedBuiltinTypes: [],
    dismissedLoopConversationIds: [],
    activeSpaceId: "hsp_home",
    revision: 1,
    failure: null,
  };
  const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
    next(value);
    return () => {};
  });
  const client = {
    call,
    subscribe,
    state: () => ({ connected: true }),
    onState: () => () => {},
  } as unknown as CoreClient;

  let layout: ReturnType<typeof useReaderHomeLayout>["layout"] | undefined;
  function Home() {
    layout = useReaderHomeLayout("ws_1", "u").layout;
    return null;
  }
  render(
    <HomeSpacesScope enabled>
      <CommaI18nProvider locale="en">
        <CommaAuthContext value={{ userId: "u" } as CommaAuthContextValue}>
          <CoreProvider client={client}>
            <Home />
          </CoreProvider>
        </CommaAuthContext>
      </CommaI18nProvider>
    </HomeSpacesScope>
  );
  await act(async () => {
    layout!.dispatch({
      type: "widget.remove",
      id: "hwg_00000000-0000-4000-8000-000000000088",
      at: 1000,
    });
    await Promise.resolve();
  });
  expect(
    call.mock.calls.some(
      ([name, params]) =>
        name === "homeLayout.removeWidget" &&
        (params as { workspace?: string; widgetId?: string })?.workspace === "ws_1" &&
        (params as { workspace?: string; widgetId?: string })?.widgetId ===
          "hwg_00000000-0000-4000-8000-000000000088"
    )
  ).toBe(true);
  expect(call.mock.calls.some(([name]) => name === "homeLayout.updateWidget")).toBe(
    false
  );
});

it("readyHomeWidgets deduplicates placed builtins and loop-bound custom_ui widgets across workspace", () => {
  const placed = [
    {
      id: "hwg_00000000-0000-4000-8000-000000000010",
      spaceId: "hsp_home",
      kind: "builtin" as const,
      builtin: "meetings" as const,
      size: "small" as const,
      title: "Meetings",
    },
    {
      id: "hwg_00000000-0000-4000-8000-000000000011",
      spaceId: "hsp_work",
      kind: "custom_ui" as const,
      loopId: "task_42",
      boundLoopId: "loop_42",
      size: "large" as const,
      title: "Digest UI",
    },
  ];
  const ready = readyHomeWidgets(
    placed,
    "hsp_home",
    [
      { id: "task_42", scheduled: false },
      { id: "task_99", scheduled: true },
    ],
    "ws_123"
  );
  // Placed builtin ("meetings") and placed loop-bound custom_ui ("task_42") are excluded;
  // unplaced builtin ("collabs") and unplaced loop ("task_99") remain with deterministic ws_123 IDs.
  expect(ready.map((w) => w.builtin ?? w.loopId)).toEqual(["collabs", "task_99"]);
  expect(ready[0]?.id).toBe(deterministicHomeWidgetId("ws_123", "builtin", "collabs"));
  expect(ready[1]?.id).toBe(deterministicHomeWidgetId("ws_123", "loop", "task_99"));
});

const findReq = (reqId: string) => (reqId === "req-42" ? "u-msg-42" : undefined);

it("hides dynamic-ui parts pinned by uiRef or contentId, or replying to a making widget", () => {
  const pinnedWidget = {
    id: "hwg_1",
    spaceId: "space_1",
    kind: "custom_ui" as const,
    size: "large" as const,
    title: "Standup",
    ui: {
      groupId: "g-1",
      part: {
        conversationId: "c-home",
        summary: "",
        version: 1,
        kind: "dynamic-ui" as const,
        attachmentIndex: 0,
        contentId: "c-standup",
        messageId: "m-pinned",
        uiRef: "ui-ref-1",
      },
    },
  };
  const makingWidget = {
    id: "hwg_2",
    spaceId: "space_1",
    kind: "custom_ui" as const,
    size: "large" as const,
    title: "Fares",
    asked: { at: 100, request: "req-42", sent: "fares", text: "fares" },
  };
  const byContentId = {
    kind: "dynamic-ui" as const,
    attachmentIndex: 0,
    contentId: "c-standup",
    conversationId: "c-home",
    messageId: "m-other",
    summary: "",
    uiRef: "ui-ref-other",
    version: 1,
  };
  expect(isDynamicUiHiddenInChat(byContentId, [pinnedWidget])).toBe(true);

  const awaitingPart = {
    kind: "dynamic-ui" as const,
    attachmentIndex: 0,
    contentId: "c-fares",
    conversationId: "c-home",
    messageId: "m-reply-42",
    summary: "",
    uiRef: "ui-ref-fares",
    version: 1,
  };
  const replyMsg = {
    messageId: "m-reply-42",
    replyToMessageId: "u-msg-42",
  };
  expect(isDynamicUiHiddenInChat(awaitingPart, [makingWidget], replyMsg, findReq)).toBe(
    true
  );
  expect(
    isDynamicUiHiddenInChat(
      awaitingPart,
      [makingWidget],
      { messageId: "m-unrelated", replyToMessageId: "u-other" },
      findReq
    )
  ).toBe(false);
});

it("strips hidden dynamic-ui trustedInlineTag nodes so widget-only messages compile to empty nodes", () => {
  const msg = {
    attachments: [],
    messageId: "m-1",
    role: "assistant",
    parts: [
      {
        kind: "dynamic-ui",
        attachmentIndex: 0,
        contentId: "c-standup",
        messageId: "m-1",
      },
    ],
    markdown: [["p", [[trustedInlineTag, { key: elementKey(0) }]]]],
  } as unknown as ChatMessage;
  const compiled = messageMarkdownElements(msg, {
    groupId: "g-1",
    hiddenDynamicUiIndices: new Set([0]),
    live: true,
    workspaceId: "ws-1",
  });
  expect(compiled?.nodes).toEqual([]);
  expect(compiled?.inlineElements.size).toBe(0);
});

function makeHomeChatMessage(
  overrides: Partial<ChatMessage> &
    Pick<ChatMessage, "createdAt" | "messageId" | "role">
): ChatMessage {
  return {
    attachments: [],
    delivery: "sent",
    refs: [],
    source: "server",
    text: "",
    ...overrides,
  };
}

it("does not cross-hide an unpinned sibling dynamic-ui widget in the same message", () => {
  const pinnedPart = {
    attachmentIndex: 0,
    contentId: "cid-1",
    conversationId: "c-home",
    kind: "dynamic-ui" as const,
    messageId: "m-multi",
    summary: "",
    title: "First",
    uiRef: "ui-1",
    version: 1,
  };
  const siblingPart = {
    attachmentIndex: 1,
    contentId: "cid-2",
    conversationId: "c-home",
    kind: "dynamic-ui" as const,
    messageId: "m-multi",
    summary: "",
    title: "Second",
    uiRef: "ui-2",
    version: 1,
  };
  const pinnedWidget: HomeWidgetRecord = {
    id: "hwg-1",
    kind: "custom_ui",
    size: "small",
    spaceId: "home",
    title: "First",
    ui: { part: pinnedPart, groupId: "g-1" },
  };
  const multiMsg = makeHomeChatMessage({
    createdAt: 1_700_000_000_000,
    messageId: "m-multi",
    parts: [pinnedPart, siblingPart],
    role: "assistant",
  });
  expect(isDynamicUiHiddenInChat(pinnedPart, [pinnedWidget], multiMsg)).toBe(true);
  expect(isDynamicUiHiddenInChat(siblingPart, [pinnedWidget], multiMsg)).toBe(false);
  expect(isHiddenWidgetOnlyAssistantMessage(multiMsg, [pinnedWidget])).toBe(false);
});

it("hides delegated subtask dynamic-ui parts matching buildHomeWidgetAwaitingContext", () => {
  const userReq = makeHomeChatMessage({
    clientRequestId: "req-sub",
    createdAt: 1_700_000_000_000,
    messageId: "m-user-req",
    role: "user",
    text: "build widget",
  });
  const spawnMsg = makeHomeChatMessage({
    createdAt: 1_700_000_005_000,
    createdTasks: [{ conversationId: "task-sub-1", title: "Subtask" }],
    messageId: "m-spawn",
    replyToMessageId: "m-user-req",
    role: "assistant",
    text: "Starting task",
  });
  const delegatedPart = {
    attachmentIndex: 0,
    contentId: "cid-sub",
    conversationId: "c-home",
    kind: "dynamic-ui" as const,
    messageId: "m-delegated",
    originTaskId: "task-sub-1",
    summary: "",
    title: "Delegated",
    uiRef: "ui-sub",
    version: 1,
  };
  const delegatedMsg = makeHomeChatMessage({
    createdAt: 1_700_000_010_000,
    messageId: "m-delegated",
    parts: [delegatedPart],
    role: "assistant",
  });
  const awaitingWidget: HomeWidgetRecord = {
    asked: { at: 100, request: "req-sub", sent: "build widget", text: "build widget" },
    id: "hwg-sub",
    kind: "custom_ui",
    size: "small",
    spaceId: "home",
    title: "Delegated",
  };
  const msgs = [userReq, spawnMsg, delegatedMsg];
  const ctx = buildHomeWidgetAwaitingContext([awaitingWidget], msgs);
  expect(ctx?.delegatedTaskIds?.has("task-sub-1")).toBe(true);
  expect(
    isDynamicUiHiddenInChat(
      delegatedPart,
      [awaitingWidget],
      delegatedMsg,
      undefined,
      ctx
    )
  ).toBe(true);
  expect(isHiddenWidgetOnlyAssistantMessage(delegatedMsg, [awaitingWidget], ctx)).toBe(
    true
  );
});

it("enforces strict whitelist on isHiddenWidgetOnlyAssistantMessage and preserves layout/grouping when filtered at source", () => {
  const pinnedPart = {
    attachmentIndex: 0,
    contentId: "cid-only",
    conversationId: "c-home",
    kind: "dynamic-ui" as const,
    messageId: "m-only",
    summary: "",
    title: "Only",
    uiRef: "ui-only",
    version: 1,
  };
  const pinnedWidget: HomeWidgetRecord = {
    id: "hwg-only",
    kind: "custom_ui",
    size: "small",
    spaceId: "home",
    title: "Only",
    ui: { part: pinnedPart, groupId: "g-1" },
  };
  const baseHidden = makeHomeChatMessage({
    createdAt: 1_700_000_900_000,
    messageId: "m-only",
    parts: [pinnedPart],
    role: "assistant",
  });
  expect(isHiddenWidgetOnlyAssistantMessage(baseHidden, [pinnedWidget])).toBe(true);
  expect(
    isHiddenWidgetOnlyAssistantMessage(
      { ...baseHidden, createdTasks: [{ conversationId: "t-1", title: "Task" }] },
      [pinnedWidget]
    )
  ).toBe(false);
  expect(
    isHiddenWidgetOnlyAssistantMessage(
      {
        ...baseHidden,
        display: { body: "", files: [], quotes: [], texts: [{ text: "note" }] },
      },
      [pinnedWidget]
    )
  ).toBe(false);
  expect(
    isHiddenWidgetOnlyAssistantMessage(baseHidden, [pinnedWidget], {
      anchoredMessageIds: new Set(["m-only"]),
    })
  ).toBe(false);

  // Source-level filtering before buildConversationLayout & messageRelationships:
  // two consecutive assistant messages separated by a pure-hidden-widget message (with a >5m gap)
  // leave no orphan timestamp and stay in one continuous assistant group.
  const u0 = makeHomeChatMessage({
    createdAt: 1_700_000_000_000,
    messageId: "m-u0",
    role: "user",
    text: "Question",
  });
  const a1 = makeHomeChatMessage({
    actorId: "comma-router",
    actorType: "agent",
    createdAt: 1_700_000_030_000,
    messageId: "m-a1",
    replyToMessageId: "m-u0",
    role: "assistant",
    text: "First reply",
    threadRootMessageId: "m-u0",
  });
  const a2 = makeHomeChatMessage({
    actorId: "comma-router",
    actorType: "agent",
    createdAt: 1_700_000_090_000,
    messageId: "m-a2",
    replyToMessageId: "m-u0",
    role: "assistant",
    text: "Second reply",
    threadRootMessageId: "m-u0",
  });
  const raw = [u0, a1, baseHidden, a2];
  const visible = raw.filter(
    (msg) => !isHiddenWidgetOnlyAssistantMessage(msg, [pinnedWidget])
  );
  const layout = buildConversationLayout(visible, undefined, "conversation");
  const timestamps = new Set(
    layout.turns
      .flatMap((turn) => turn.entries)
      .filter((entry) => entry.timestamp !== undefined && entry.message !== undefined)
      .map((entry) => entry.message!.messageId)
  );
  expect(timestamps.has("m-only")).toBe(false);
  expect(timestamps.has("m-a2")).toBe(false);
  const rels = messageRelationships(visible, timestamps);
  expect(rels.positions.get("m-a1")).toEqual({
    avatarMessageId: "m-a2",
    first: true,
    last: false,
  });
  expect(rels.positions.get("m-a2")).toEqual({
    avatarMessageId: "m-a2",
    first: false,
    last: true,
  });
});

const uiPart = (
  uiRef: string,
  messageId: string
): Extract<
  ChatMessage["parts"] extends (infer U)[] | undefined ? U : never,
  { kind: "dynamic-ui" }
> => ({
  attachmentIndex: 0,
  contentId: uiRef,
  conversationId: "task-1",
  kind: "dynamic-ui",
  messageId,
  summary: "",
  title: uiRef,
  uiRef,
  version: 1,
});

const mReqWorking: ChatMessage = {
  attachments: [],
  clientRequestId: "req-working",
  createdAt: 1000,
  delivery: "sent",
  messageId: "m-req-working",
  refs: [],
  role: "user",
  source: "server",
  text: "build weather widget",
};

it("does not hide unrelated dynamic-ui in a Task or match failed/needs widget requests", () => {
  const workingWidget: HomeWidgetRecord = {
    asked: {
      at: 100,
      conversationId: "task-1",
      request: "req-working",
      sent: "build weather widget",
      text: "build weather widget",
    },
    id: "w-working",
    kind: "custom_ui",
    size: "small",
    spaceId: "sp-1",
    title: "Weather",
  };
  const failedWidget: HomeWidgetRecord = {
    asked: {
      at: 100,
      conversationId: "task-1",
      failed: true,
      request: "req-failed",
      sent: "build failed widget",
      text: "build failed widget",
    },
    id: "w-failed",
    kind: "custom_ui",
    size: "small",
    spaceId: "sp-1",
    title: "Failed",
  };
  const needsWidget: HomeWidgetRecord = {
    id: "w-legacy",
    asked: {
      request: "req-legacy",
      at: 100,
      conversationId: "task-1",
      sent: "build needs widget",
      text: "build needs widget",
    },
    kind: "custom_ui",
    size: "small",
    spaceId: "sp-1",
    title: "Needs",
  };

  const mReqFailed: ChatMessage = {
    attachments: [],
    clientRequestId: "req-failed",
    createdAt: 1100,
    delivery: "sent",
    messageId: "m-req-failed",
    refs: [],
    role: "user",
    source: "server",
    text: "build failed widget",
  };
  const mUnrelatedUser: ChatMessage = {
    attachments: [],
    createdAt: 1300,
    delivery: "sent",
    messageId: "m-unrelated-user",
    refs: [],
    role: "user",
    source: "server",
    text: "show normal chart",
  };
  const mUnrelatedAssistant: ChatMessage = {
    attachments: [],
    createdAt: 1400,
    delivery: "sent",
    messageId: "m-unrelated-assistant",
    parts: [uiPart("ui-unrelated", "m-unrelated-assistant")],
    refs: [],
    replyToMessageId: "m-unrelated-user",
    role: "assistant",
    source: "server",
    text: "",
  };
  const mFailedAnswer: ChatMessage = {
    attachments: [],
    createdAt: 1500,
    delivery: "sent",
    messageId: "m-failed-answer",
    parts: [uiPart("ui-failed", "m-failed-answer")],
    refs: [],
    replyToMessageId: "m-req-failed",
    role: "assistant",
    source: "server",
    text: "",
  };
  const mNeedsAnswer: ChatMessage = {
    attachments: [],
    createdAt: 1600,
    delivery: "sent",
    messageId: "m-needs-answer",
    parts: [uiPart("ui-needs", "m-needs-answer")],
    refs: [],
    role: "assistant",
    source: "server",
    text: "",
  };
  const mWorkingAnswer: ChatMessage = {
    attachments: [],
    createdAt: 1700,
    delivery: "sent",
    messageId: "m-working-answer",
    parts: [uiPart("ui-working", "m-working-answer")],
    refs: [],
    replyToMessageId: "m-req-working",
    role: "assistant",
    source: "server",
    text: "",
  };

  const messages = [
    mReqWorking,
    mReqFailed,
    mUnrelatedUser,
    mUnrelatedAssistant,
    mFailedAnswer,
    mNeedsAnswer,
    mWorkingAnswer,
  ];
  const widgets = [workingWidget, failedWidget, needsWidget];

  const awaiting = buildHomeWidgetAwaitingContext(widgets, messages, "task-1");
  expect(awaiting?.requestIds?.has("m-req-working")).toBe(true);
  expect(awaiting?.requestIds?.has("m-req-failed")).toBe(false);

  // Only failed/needs widgets produce no awaiting context at all.
  expect(
    buildHomeWidgetAwaitingContext([failedWidget, needsWidget], messages, "task-1")
  ).toBeUndefined();

  // Unrelated dynamic-ui later in the same Task must NOT be hidden.
  expect(
    isHiddenWidgetOnlyAssistantMessage(mUnrelatedAssistant, widgets, awaiting)
  ).toBe(false);
  // Failed / needs widget replies must NOT be hidden.
  expect(isHiddenWidgetOnlyAssistantMessage(mFailedAnswer, widgets, awaiting)).toBe(
    false
  );
  expect(isHiddenWidgetOnlyAssistantMessage(mNeedsAnswer, widgets, awaiting)).toBe(
    false
  );
  // Active working widget reply IS hidden.
  expect(isHiddenWidgetOnlyAssistantMessage(mWorkingAnswer, widgets, awaiting)).toBe(
    true
  );
});

it("visibleReplyThreadMessages keeps follow-ups chained through a hidden widget-only reply without ghost rows", () => {
  const mRoot: ChatMessage = {
    attachments: [],
    createdAt: 1000,
    delivery: "sent",
    messageId: "m-root",
    refs: [],
    role: "user",
    source: "server",
    text: "Start thread",
  };
  const mWidget: ChatMessage = {
    attachments: [],
    createdAt: 1100,
    delivery: "sent",
    messageId: "m-widget",
    parts: [
      {
        attachmentIndex: 0,
        contentId: "ui-pinned-1",
        conversationId: "home",
        kind: "dynamic-ui",
        messageId: "m-widget",
        summary: "",
        title: "Pinned",
        uiRef: "ui-pinned-1",
        version: 1,
      },
    ],
    refs: [],
    replyToMessageId: "m-root",
    role: "assistant",
    source: "server",
    text: "",
    threadRootMessageId: "m-root",
  };
  const mFollow: ChatMessage = {
    attachments: [],
    createdAt: 1200,
    delivery: "sending",
    messageId: "m-follow",
    refs: [],
    replyToMessageId: "m-widget",
    role: "user",
    source: "pending",
    text: "Follow up on hidden widget",
  };
  const mReply: ChatMessage = {
    attachments: [],
    createdAt: 1300,
    delivery: "sent",
    messageId: "m-reply",
    refs: [],
    replyToMessageId: "m-follow",
    role: "assistant",
    source: "server",
    text: "Sure, updated it.",
    threadRootMessageId: "m-root",
  };

  const visible = visibleReplyThreadMessages(
    [mRoot, mWidget, mFollow, mReply],
    "m-root",
    new Set(["m-widget"])
  );
  expect(visible.map((m) => m.messageId)).toEqual(["m-root", "m-follow", "m-reply"]);
});

it("isRealUiRef passes non-UUID uiRefs like ui-rates and blocks synthetic hwg_ fallback IDs", () => {
  expect(isRealUiRef("ui-rates")).toBe(true);
  expect(isRealUiRef("ui-rates", "hwg_00000000-0000-0000-0000-000000000001")).toBe(
    true
  );
  expect(isRealUiRef("550e8400-e29b-41d4-a716-446655440000")).toBe(true);
  expect(isRealUiRef("hwg_00000000-0000-0000-0000-000000000001")).toBe(false);
  expect(isRealUiRef("hwg_monoid_seed")).toBe(false);
  expect(isRealUiRef("same-id", "same-id")).toBe(false);
  expect(isRealUiRef("")).toBe(false);
  expect(isRealUiRef(undefined)).toBe(false);
});
