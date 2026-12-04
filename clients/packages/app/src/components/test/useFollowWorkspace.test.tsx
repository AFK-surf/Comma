import { flush } from "@comma/test-utils/fake-clock";
import { act, render } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it, vi } from "vitest";
import { useActiveWorkspaceId, useFollowWorkspace } from "../activeWorkspace";

const personal = {
  id: "ws_personal",
  groupId: "grp_p",
  name: "Personal",
  kind: "standard",
};
const team = { id: "ws_team", groupId: "grp_t", name: "Acme", kind: "team" };
const list = [personal, team];

function Follow({ workspaceId }: { workspaceId: string }) {
  useFollowWorkspace(workspaceId);
  return null;
}

/** Opens an address naming `workspaceId` while Personal is active; the selections it made. */
async function open(workspaceId: string) {
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspace"
        ? {
            status: "ready",
            // As the core resolves a preference: the account's workspace, else the active one.
            workspace: list.find((w) => w.id === topic.prefer) ?? personal,
            ...(topic.prefer ? {} : { selected: true }),
          }
        : undefined,
  });
  render(core.wrap(<Follow workspaceId={workspaceId} />));
  await flush();
  return core.sentTo("workspace.select");
}

function Rail() {
  useActiveWorkspaceId();
  return null;
}

/** A core whose active workspace a test switches, as another window would. */
function stateful(start: typeof personal) {
  let active = start;
  const core = createScriptedCore({
    values: (topic) =>
      topic.topic === "workspace"
        ? {
            status: "ready",
            workspace: list.find((w) => w.id === topic.prefer) ?? active,
            ...(topic.prefer ? {} : { selected: true }),
          }
        : undefined,
  });
  return {
    core,
    leave: vi.fn(),
    switchTo: (next: typeof personal) => {
      active = next;
    },
  };
}

describe("an address that names a workspace", () => {
  it("makes the account's other workspace the active one", async () => {
    expect(await open("ws_team")).toEqual([{ workspace: "ws_team" }]);
  });

  it("changes nothing for the active workspace or one the account does not have", async () => {
    expect(await open("ws_personal")).toEqual([]);
    expect(await open("ws_elsewhere")).toEqual([]);
  });

  it("leaves instead of selecting its workspace again when the app switches away from it", async () => {
    // The workspace the app works in, as another window, Quick Chat or a new team workspace changes it.
    let active = team;
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace"
          ? {
              status: "ready",
              workspace: list.find((w) => w.id === topic.prefer) ?? active,
              ...(topic.prefer ? {} : { selected: true }),
            }
          : undefined,
    });
    const leave = vi.fn();
    function Page() {
      useFollowWorkspace("ws_team", { onLeave: leave });
      return null;
    }
    render(core.wrap(<Page />));
    await flush();
    expect(core.sentTo("workspace.select")).toEqual([]);

    active = personal;
    act(() => core.changed("workspace"));
    await flush();
    expect(core.sentTo("workspace.select")).toEqual([]);
    expect(leave).toHaveBeenCalledOnce();
  });

  it("leaves after the switch from a second page it moved to without mounting again", async () => {
    const t = stateful(team);
    let shown = "entry-1";
    function Page({ visit }: { visit: string }) {
      useFollowWorkspace("ws_team", {
        onLeave: t.leave,
        shownVisit: () => shown,
        visit,
      });
      return null;
    }
    render(t.core.wrap(<Rail />));
    const view = render(t.core.wrap(<Page visit="entry-1" />));
    await flush();
    // Another conversation of the same workspace, in the same mounted page.
    shown = "entry-2";
    view.rerender(t.core.wrap(<Page visit="entry-2" />));
    await flush();
    // The switch remounts the route on the visit it shows.
    t.switchTo(personal);
    view.unmount();
    act(() => t.core.changed("workspace"));
    await flush();
    render(t.core.wrap(<Page visit="entry-2" />));
    await flush();
    expect(t.core.sentTo("workspace.select")).toEqual([]);
    expect(t.leave).toHaveBeenCalled();
  });

  it("follows its workspace again when the person comes back to it after leaving", async () => {
    const t = stateful(team);
    let shown = "entry-1";
    function Page() {
      useFollowWorkspace("ws_team", {
        onLeave: t.leave,
        shownVisit: () => shown,
        visit: "entry-1",
      });
      return null;
    }
    // The rail stays on screen throughout, showing the workspace the app works in.
    render(t.core.wrap(<Rail />));
    const view = render(t.core.wrap(<Page />));
    await flush();
    // Home, then a switch there, then Back to the Task.
    shown = "entry-2";
    view.unmount();
    t.switchTo(personal);
    act(() => t.core.changed("workspace"));
    await flush();
    shown = "entry-1";
    render(t.core.wrap(<Page />));
    await flush();
    expect(t.core.sentTo("workspace.select")).toEqual([{ workspace: "ws_team" }]);
    expect(t.leave).not.toHaveBeenCalled();
  });

  it("keeps leaving when its page mounts again on the same visit after the switch", async () => {
    let active = team;
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "workspace"
          ? {
              status: "ready",
              workspace: list.find((w) => w.id === topic.prefer) ?? active,
              ...(topic.prefer ? {} : { selected: true }),
            }
          : undefined,
    });
    const leave = vi.fn();
    function Page() {
      useFollowWorkspace("ws_team", { onLeave: leave, visit: "entry-1" });
      return null;
    }
    const first = render(core.wrap(<Page />));
    await flush();
    // The switch remounts the page (the window's chat session is per workspace).
    active = personal;
    first.unmount();
    render(core.wrap(<Page />));
    act(() => core.changed("workspace"));
    await flush();
    expect(core.sentTo("workspace.select")).toEqual([]);
    expect(leave).toHaveBeenCalled();
  });
});
