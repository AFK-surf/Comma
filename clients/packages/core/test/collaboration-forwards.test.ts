import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { CollaborationForwardTarget } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const personal = { id: "ws_me", group_id: "g_me", name: "Me", kind: "standard" };
const acme = {
  id: "ws_acme",
  group_id: "g_acme",
  name: "Acme",
  kind: "team",
  org_id: "org_a",
};
const globex = {
  id: "ws_globex",
  group_id: "g_globex",
  name: "Globex",
  kind: "team",
  org_id: "org_g",
};

const membership = (id: string, status: string, invitedAt: number) => ({
  id: `inv_${id}`,
  status,
  title: `Joined ${id}`,
  task: { id, group_id: `g_host_${id}`, workspace_id: "ws_host" },
  host: { id: "u_host", name: "Host", email: null, avatar_id: "rev_host" },
  members: [
    { person: { id: "u_member", name: "Member", email: null }, status: "active" },
    { person: { id: "u_left", name: "Left", email: null }, status: "left" },
  ],
  member_count: 2,
  invited_at: invitedAt,
});

const hostedTask = (
  id: string,
  status: string,
  updatedAt: number,
  together?: string[]
) => ({
  id,
  group_id: `g_own_${id}`,
  title: `Hosted ${id}`,
  status,
  kind: "agent_task",
  updated_at: updatedAt,
  ...(together ? { together, together_count: together.length + 1 } : {}),
});

type Targets = { targets: CollaborationForwardTarget[] };

function setup(workspaces: object[]) {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: workspaces });
  host.api.on("GET", "/v1/comma/collaborations", (request) => {
    const ws = new URL(request.path, "http://x").searchParams.get("workspace_id");
    return json(200, {
      data:
        ws === "ws_acme"
          ? [
              membership("t_joined", "active", 1_700_000_100),
              membership("t_invite", "invited", 1_700_000_900),
            ]
          : ws === "ws_globex"
            ? [membership("t_globex", "active", 1_700_000_050)]
            : [],
    });
  });
  host.api.on("GET", "/v1/comma/groups/g_acme/conversations", {
    data: [
      hostedTask("t_hosted", "running", 1_700_000_500, ["u2", "u3"]),
      hostedTask("t_solo", "running", 1_700_000_800),
      hostedTask("t_done", "cancelled", 1_700_000_700, ["u2"]),
    ],
  });
  host.api.on("GET", "/v1/comma/groups/g_globex/conversations", { data: [] });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  return { client, api: host.api, time: host.time! };
}

describe("Sending a message into a Task together", () => {
  it("lists the open Tasks together of the source's Team Workspace, the latest first", async () => {
    const t = setup([personal, acme, globex]);
    await t.time.pass(100);
    const { targets } = (await t.client.call("collaborations.forwardTargets", {
      workspace: "ws_acme",
    })) as Targets;
    // A Task it hosts with people, and one it joined: not an invite, not a Task alone, not a closed one.
    expect(targets).toEqual([
      {
        groupId: "g_own_t_hosted",
        taskId: "t_hosted",
        workspaceId: "ws_acme",
        title: "Hosted t_hosted",
        memberCount: 3,
        people: [
          { id: "u2", name: null, avatar: null },
          { id: "u3", name: null, avatar: null },
        ],
        hosted: true,
        activeAt: 1_700_000_500_000,
      },
      {
        groupId: "g_host_t_joined",
        taskId: "t_joined",
        workspaceId: "ws_acme",
        title: "Joined t_joined",
        memberCount: 3,
        // Its host first, then who is in it; one who left is not.
        people: [
          {
            id: "u_host",
            name: "Host",
            avatar: {
              source: "collaboration-avatar",
              group: "g_host_t_joined",
              task: "t_joined",
              user: "u_host",
              revision: "rev_host",
            },
          },
          { id: "u_member", name: "Member", avatar: null },
        ],
        hosted: false,
        activeAt: 1_700_000_100_000,
      },
    ]);
    // A Team Workspace's message goes only to its own organization's Tasks.
    expect(t.api.seen("GET", "/v1/comma/groups/g_globex/conversations")).toHaveLength(
      0
    );
  });

  it("from the person's own Workspace, lists each of their Team Workspaces' Tasks; a guest's has none", async () => {
    const guest = { id: "ws_guest", group_id: "g_guest", name: "Guest", kind: "guest" };
    const t = setup([personal, acme, globex, guest]);
    await t.time.pass(100);
    const mine = (await t.client.call("collaborations.forwardTargets", {
      workspace: "ws_me",
    })) as Targets;
    expect(mine.targets.map((target) => [target.taskId, target.workspaceId])).toEqual([
      ["t_hosted", "ws_acme"],
      ["t_joined", "ws_acme"],
      ["t_globex", "ws_globex"],
    ]);
    const before = t.api.seen("GET", "/v1/comma/collaborations").length;
    const fromGuest = (await t.client.call("collaborations.forwardTargets", {
      workspace: "ws_guest",
    })) as Targets;
    expect(fromGuest.targets).toEqual([]);
    expect(t.api.seen("GET", "/v1/comma/collaborations")).toHaveLength(before);
  });

  it("sends the message once per key, with its note and the files chosen", async () => {
    const t = setup([personal, acme]);
    await t.time.pass(100);
    const path = "/v1/comma/collaborations/g_host_t_joined/t_joined/forwards";
    t.api.on("POST", path, json(202, { id: "t_joined", group_id: "g_host_t_joined" }));
    const base = {
      group: "g_host_t_joined",
      task: "t_joined",
      sourceGroup: "g_me",
      sourceConversation: "cnv_home",
      sourceMessage: "msg_1",
      key: "fwd_1",
    };
    await t.client.call("collaborations.forward", {
      ...base,
      note: "  For the launch  ",
    });
    await t.client.call("collaborations.forward", { ...base, attachments: [] });
    await t.client.call("collaborations.forward", { ...base, attachments: [2, 0] });
    expect(t.api.seen("POST", path).map((request) => request.body)).toEqual([
      {
        source_group_id: "g_me",
        source_conversation_id: "cnv_home",
        source_message_id: "msg_1",
        client_request_id: "fwd_1",
        note: "For the launch",
      },
      {
        source_group_id: "g_me",
        source_conversation_id: "cnv_home",
        source_message_id: "msg_1",
        client_request_id: "fwd_1",
        include_attachments: false,
      },
      {
        source_group_id: "g_me",
        source_conversation_id: "cnv_home",
        source_message_id: "msg_1",
        client_request_id: "fwd_1",
        attachment_ids: [2, 0],
      },
    ]);
  });

  it("a refusal keeps the server's code; a bare 413 says the files are too large", async () => {
    const t = setup([personal, acme]);
    await t.time.pass(100);
    const params = {
      group: "g_host_t_joined",
      task: "t_joined",
      sourceGroup: "g_me",
      sourceConversation: "cnv_home",
      sourceMessage: "msg_1",
      key: "fwd_2",
    };
    const path = "/v1/comma/collaborations/g_host_t_joined/t_joined/forwards";
    t.api.on("POST", path, json(409, { error: "task_closed" }));
    await expect(t.client.call("collaborations.forward", params)).rejects.toMatchObject(
      {
        code: "task_closed",
        status: 409,
      }
    );
    t.api.on("POST", path, json(403, { error: "forbidden" }));
    await expect(t.client.call("collaborations.forward", params)).rejects.toMatchObject(
      {
        code: "forbidden",
        status: 403,
      }
    );
    t.api.on("POST", path, json(413, {}));
    await expect(t.client.call("collaborations.forward", params)).rejects.toMatchObject(
      {
        code: "file_too_large",
        status: 413,
      }
    );
  });

  it("refuses a note or file list over the server's bounds without a request", async () => {
    const t = setup([personal, acme]);
    await t.time.pass(100);
    const params = {
      group: "g",
      task: "t",
      sourceGroup: "g_me",
      sourceConversation: "c",
      sourceMessage: "m",
      key: "k",
    };
    await expect(
      t.client.call("collaborations.forward", { ...params, note: "x".repeat(2_001) })
    ).rejects.toMatchObject({ code: "invalid_params" });
    await expect(
      t.client.call("collaborations.forward", {
        ...params,
        attachments: Array.from({ length: 21 }, (_, i) => i),
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
    expect(t.api.seen("POST", "/v1/comma/collaborations/g/t/forwards")).toHaveLength(0);
  });
});
