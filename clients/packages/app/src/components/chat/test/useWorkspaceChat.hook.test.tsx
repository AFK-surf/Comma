import { renderHook, waitFor } from "@comma/test-utils/render";
import type { WorkspaceChatValue } from "@comma/core/contract";
import type { ReactNode } from "react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { testProductLease } from "../../../test/productInboxProjectionHarness";
import { ChatProvider } from "../ChatProvider";
import { useWorkspaceChat } from "../useWorkspaceChat";

/** The hook on a core whose `workspaceChat` is `value`. */
function render(value: WorkspaceChatValue) {
  installNativeBridgeMock();
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "workspace") {
        return { status: "ready", selected: false, workspace: null };
      }
      return topic.topic === "workspaceChat" ? value : undefined;
    },
  });
  return renderHook(() => useWorkspaceChat({}), {
    wrapper: ({ children }: { children: ReactNode }) =>
      core.wrap(
        <ChatProvider productLease={testProductLease}>{children}</ChatProvider>
      ),
  });
}

describe("useWorkspaceChat", () => {
  it("says a failed resolution failed in its own words, and shows a chat found before through it", async () => {
    const failed = render({ status: "error", chat: null, kept: false });
    await waitFor(() =>
      expect(failed.result.current.state).toEqual({
        message: "Chat is temporarily unavailable",
        status: "error",
      })
    );

    const kept = render({
      status: "error",
      chat: { workspaceId: "wsp_1", groupId: "grp_1", conversationId: "cnv_1" },
      kept: true,
    });
    await waitFor(() =>
      expect(kept.result.current.state).toMatchObject({
        status: "ready",
        workspaceId: "wsp_1",
        groupId: "grp_1",
        conversation: { id: "cnv_1", group_id: "grp_1" },
      })
    );
  });

  it("says the workspace is still being made while the core waits for it", async () => {
    const { result } = render({
      status: "provisioning",
      chat: null,
      kept: false,
      provisioning: {
        workspaceId: "wsp_reserved",
        groupId: "grp_reserved",
        retryAfterSeconds: 3,
      },
    });
    await waitFor(() =>
      expect(result.current.state).toEqual({
        groupId: "grp_reserved",
        retryAfterSeconds: 3,
        status: "provisioning",
        workspaceId: "wsp_reserved",
      })
    );
  });

  it("keeps the user-selected team workspace on Home instead of resetting to personal", async () => {
    installNativeBridgeMock();
    const calls: Array<{ name: string; params: unknown }> = [];
    const subscribedTopics: Array<Record<string, unknown>> = [];
    const core = createScriptedCore({
      values: (topic) => {
        subscribedTopics.push(topic as Record<string, unknown>);
        if (topic.topic === "workspace") {
          return {
            status: "ready",
            selected: true,
            workspace: {
              id: "ws_team_acme",
              groupId: "grp_team_acme",
              name: "Acme Robotics",
              kind: "team",
              orgId: "org_acme",
              orgName: "Acme Robotics",
            },
          };
        }
        if (topic.topic === "workspaceChat") {
          // Core resolves the unscoped Home `workspaceChat` topic against the active team workspace.
          return {
            status: "ready",
            kept: false,
            chat: {
              workspaceId: "ws_team_acme",
              groupId: "grp_team_acme",
              conversationId: "cnv_team",
            },
          };
        }
        return undefined;
      },
      calls: (name, params) => {
        calls.push({ name, params });
        return null;
      },
    });
    const { result } = renderHook(() => useWorkspaceChat({}), {
      wrapper: ({ children }: { children: ReactNode }) =>
        core.wrap(
          <ChatProvider productLease={testProductLease}>{children}</ChatProvider>
        ),
    });
    await waitFor(() =>
      expect(result.current.state).toMatchObject({
        status: "ready",
        workspaceId: "ws_team_acme",
        groupId: "grp_team_acme",
      })
    );
    expect(
      subscribedTopics.some(
        (t) => t.topic === "workspaceChat" && t.workspace === undefined
      )
    ).toBe(true);
    expect(
      calls.some(
        (c) =>
          c.name === "workspace.select" &&
          (c.params as { workspace?: string })?.workspace === "ws_personal"
      )
    ).toBe(false);
  });

  it("does not call workspace.select while the workspace list is still loading or errored", async () => {
    for (const status of ["loading", "error"] as const) {
      installNativeBridgeMock();
      const calls: Array<{ name: string; params: unknown }> = [];
      const core = createScriptedCore({
        values: (topic) => {
          if (topic.topic === "workspace") {
            return { status, selected: false, workspace: null };
          }
          if (topic.topic === "workspaceChat") {
            return {
              status: "ready",
              kept: false,
              chat: {
                workspaceId: "ws_bootstrapped",
                groupId: "grp_bootstrapped",
                conversationId: "cnv_bootstrapped",
              },
            };
          }
          return undefined;
        },
        calls: (name, params) => {
          calls.push({ name, params });
          return null;
        },
      });
      const { result, unmount } = renderHook(() => useWorkspaceChat({}), {
        wrapper: ({ children }: { children: ReactNode }) =>
          core.wrap(
            <ChatProvider productLease={testProductLease}>{children}</ChatProvider>
          ),
      });
      await waitFor(() =>
        expect(result.current.state).toMatchObject({
          status: "ready",
          workspaceId: "ws_bootstrapped",
          groupId: "grp_bootstrapped",
        })
      );
      expect(calls.some((c) => c.name === "workspace.select")).toBe(false);

      // Once the workspace list finishes loading with the bootstrapped workspace, Home activates it.
      core.emit("workspace", {
        status: "ready",
        selected: false,
        workspace: {
          id: "ws_bootstrapped",
          groupId: "grp_bootstrapped",
          name: "Personal",
        },
      });
      await waitFor(() =>
        expect(calls).toContainEqual({
          name: "workspace.select",
          params: { workspace: "ws_bootstrapped" },
        })
      );
      unmount();
    }
  });
});
