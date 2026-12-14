import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, type MockInstance, vi } from "vitest";
import { type BftApi, BftApiError, createBftApi } from "../src/api";
import { messages } from "../src/messages";
import { OperatorBadge, OperatorBadgeView } from "../src/OperatorBadge";
import { operatorSchema, type OperatorBadgeData } from "../src/operatorModel";
import { ApiContext, ResourceCache, ResourceCacheContext } from "../src/resource";

afterEach(cleanup);

const t = messages.operators;

type Listening = OperatorBadgeData["listening"];

const badge = (
  overrides: Partial<OperatorBadgeData["operator"]> = {},
  providers: string[] = [],
  listening: Partial<Listening> = {}
) =>
  operatorSchema.parse({
    operator: {
      role_template: "customer_support",
      charter: "Answer tickets. Never promise refunds.",
      day1_started: false,
      status: "active",
      ...overrides,
    },
    lead: { id: "usr_lin", name: "Lin Wu", email: "lin@example.com" },
    router_agent_id: "agent_1",
    plan: { status: "pending" },
    report: {
      status: "ready",
      content:
        "## 2026-12-11\n1) Answered 12 tickets\n\n## 2026-12-04\n1) Answered 9 tickets",
    },
    channels: {
      status: "ok",
      chat_providers: providers,
      day1_ready: providers.some((p) => ["slack", "feishu", "lark"].includes(p)),
      day1_started: false,
    },
    listening: { status: "ok", chats: [], listening_count: 0, total: 0, ...listening },
    plugins: { status: "ok", enabled: [{ plugin_id: "plg1_1", name: "Linear" }] },
    schedules: {
      status: "ok",
      items: [
        {
          kind: "beat",
          id: "sch1_1",
          paused: false,
          cron: "0 9 * * 1-5",
          next_fire_at: null,
        },
        {
          kind: "digest",
          id: "sch1_2",
          paused: false,
          cron: "0 20 * * 1-5",
          next_fire_at: null,
        },
      ],
    },
  });

const lin = { id: "usr_lin", name: "Lin Wu", email: "lin@example.com" };
const zhou = { id: "usr_zhou", name: "Zhou Yu", email: "zhou@example.com" };

/** The badge with a mentor block, as a server with mentors sends it. */
const mentored = (
  person: typeof zhou | null,
  status: string,
  overrides: Partial<OperatorBadgeData["operator"]> = {}
) =>
  operatorSchema.parse({
    ...badge(overrides),
    mentor: {
      person,
      workspace:
        status === "ready" || status === "offline"
          ? {
              status,
              name: "Acme Eng",
              station_name: "build-mac-01",
              connected: status === "ready",
            }
          : { status, name: null, station_name: null, connected: false },
    },
  });

const save = () => screen.getByRole("button", { name: messages.settings.save });
const primary = (name: string) => screen.getByRole("link", { name });

/** A colleague at work with `count` playbooks listed of `total`. */
const withPlaybooks = (count: number, total = count) =>
  operatorSchema.parse({
    ...badge(),
    brain: {
      status: "ok",
      memory: { status: "pending", revision: null },
      people: { status: "pending", revision: null },
      skills: {
        status: "ok",
        total,
        items: Array.from({ length: count }, (_, index) =>
          index === 0
            ? { skill_id: "refunds", name: "Refunds", description: "When asked" }
            : {
                skill_id: `p-${index + 1}`,
                name: `Playbook ${index + 1}`,
                description: "",
              }
        ),
      },
    },
  });

const memoryBadge = (content: string, revision: string) =>
  operatorSchema.parse({
    ...badge(),
    brain: {
      status: "ok",
      memory: { status: "ready", content, revision },
      people: { status: "pending", revision: null },
      skills: { status: "ok", items: [] },
    },
  });

/**
 * The real badge in a page cache that holds an earlier read (A): it shows
 * at once while the fresh read waits for `answer`. Opens the memory editor.
 */
async function openCachedMemory() {
  const cache = new ResourceCache();
  const api = createBftApi();
  const update = vi
    .spyOn(api, "updateOperatorDoc")
    .mockResolvedValue({ status: "ready", content: "", revision: "rev-x" });
  vi.spyOn(api, "swarmTasks").mockResolvedValue({
    project: { id: "prj_1", name: "Support", role: "admin" },
    status: "ok",
    tasks: [],
    next_cursor: null,
  } as never);
  cache.set("operator:acme:prj_1", memoryBadge("- A", "rev-a"));
  let answer: ((data: OperatorBadgeData) => void) | undefined;
  vi.spyOn(api, "operator").mockImplementation(
    () => new Promise((resolve) => (answer = resolve))
  );
  render(
    <ResourceCacheContext value={cache}>
      <ApiContext value={api}>
        <OperatorBadge admin org="acme" project="prj_1" />
      </ApiContext>
    </ResourceCacheContext>
  );
  const user = userEvent.setup();
  await user.click(
    await screen.findByRole("button", { name: t.docOpenLabel(t.handoverMemory) })
  );
  const field = await screen.findByRole("textbox", { name: t.docLabel });
  return { field, answer: (data: OperatorBadgeData) => answer?.(data), update, user };
}

let saveDoc: MockInstance<BftApi["updateOperatorDoc"]>;
let saveSkill: MockInstance<BftApi["updateSkill"]>;

function setup(
  data: OperatorBadgeData,
  admin = true,
  canTriage = false,
  cache: ResourceCache | null = null
) {
  const api = createBftApi();
  const update = vi.spyOn(api, "updateOperator").mockResolvedValue(data);
  const pause = vi.spyOn(api, "pauseOperator").mockResolvedValue({ paused: true });
  saveDoc = vi
    .spyOn(api, "updateOperatorDoc")
    .mockResolvedValue({ status: "ready", content: "", revision: "rev-2" });
  saveSkill = vi.spyOn(api, "updateSkill").mockResolvedValue({ notice: "Saved." });
  vi.spyOn(api, "swarmSkill").mockResolvedValue({
    skill: {
      id: "refunds",
      location: "/.runtime/skills/refunds/SKILL.md",
      name: "Refunds",
      description: "When asked",
      source: "custom",
      activation: "regular",
      deletable: true,
      delete_reason: null,
      content:
        "---\nname: Refunds\ndescription: When asked\nactivation: regular\n---\n\nCheck the order first.\n",
      revision: "skill-rev-1",
    },
  });
  const hireOptions = vi.spyOn(api, "operatorHireOptions").mockResolvedValue({
    can_create: true,
    can_assign_department: false,
    members: [lin, zhou, { id: "usr_he", name: "He Jia", email: "he@example.com" }],
    members_complete: true,
    departments: [],
    plugins: [],
    plugins_status: "ok",
    recommended_plugins: {},
    handover_sources: [],
    defaults: { timezone: "UTC", work_beat_cron: "0 9 * * 1-5" },
  });
  vi.spyOn(api, "swarmTasks").mockResolvedValue({
    project: { id: "prj_1", name: "Support", role: "admin" },
    status: "ok",
    tasks: [
      {
        id: "cnv_1",
        title: "Refund question from Acme",
        status: "active",
        kind: "task",
        scheduled: false,
        updated_at: "2026-12-10T09:00:00Z",
        personal_comma_source: null,
        href: "/orgs/acme/projects/prj_1/tasks/cnv_1",
      },
    ],
    next_cursor: null,
  } as never);
  const onChanged = vi.fn();
  render(
    <ResourceCacheContext value={cache}>
      <ApiContext value={api}>
        <OperatorBadgeView
          admin={admin}
          canTriage={canTriage}
          data={data}
          onChanged={onChanged}
          org="acme"
          project="prj_1"
        />
      </ApiContext>
    </ResourceCacheContext>
  );
  return { api, update, pause, hireOptions, onChanged, user: userEvent.setup() };
}

describe("OperatorBadgeView", () => {
  it("shows it waiting for Day 1, the lead, the four blocks and the missing chat step", () => {
    setup(badge());
    expect(screen.getByText(t.status.waiting)).toBeInTheDocument();
    expect(screen.getByText(/Lin Wu · lin@example.com/)).toBeInTheDocument();
    for (const title of [t.profileTitle, t.planTitle, t.toolsTitle, t.rhythmTitle]) {
      expect(screen.getByRole("heading", { name: title })).toBeInTheDocument();
    }
    expect(screen.getByText(t.planPending)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: t.chatsConnect })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/connections"
    );
    expect(screen.getByText(t.chatsDay1Waiting)).toBeInTheDocument();
    expect(screen.getByText(t.scheduleKinds.digest)).toBeInTheDocument();
  });

  it("is at work once Day 1 started, and its lead's one action there is pausing it", async () => {
    const { pause, onChanged, user } = setup(badge({ day1_started: true }, ["slack"]));
    expect(screen.getByText(t.status.working)).toBeInTheDocument();
    expect(
      screen.queryByRole("link", { name: t.chatsConnect })
    ).not.toBeInTheDocument();
    const head = within(screen.getByRole("region", { name: t.badgeLabel }));
    expect(head.getAllByRole("button").map((button) => button.textContent)).toEqual([
      t.pause,
    ]);

    await user.click(screen.getByRole("button", { name: t.pause }));
    await waitFor(() => expect(pause).toHaveBeenCalledWith("acme", "prj_1", true));
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
  });

  it("says when its Feishu or Lark app cannot hear group messages", () => {
    setup(
      operatorSchema.parse({
        ...badge({}, ["feishu"]),
        channels: {
          status: "ok",
          chat_providers: ["feishu"],
          day1_ready: true,
          missing_group_messages: true,
        },
      })
    );
    expect(
      screen.getByText(t.groupMessagesNotice, { exact: false })
    ).toBeInTheDocument();
  });

  it("shows a paused colleague as paused, with resuming as its lead's action", async () => {
    const { pause, user } = setup(badge({ status: "paused", day1_started: true }));
    expect(screen.getByText(t.status.paused)).toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: t.resume }));
    await waitFor(() => expect(pause).toHaveBeenCalledWith("acme", "prj_1", false));
  });

  it("shows a working colleague without lead actions to a member", () => {
    setup(badge({ day1_started: true }), false);
    expect(screen.getByText(t.status.working)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: t.pause })).not.toBeInTheDocument();
  });

  it("shows the latest weekly report and the recent tasks in the activity panel", async () => {
    setup(badge());
    expect(screen.getByText(t.rhythmTitle)).toBeInTheDocument();
    expect(screen.getByText(/Answered 12 tickets/)).toBeInTheDocument();
    expect(screen.queryByText(/Answered 9 tickets/)).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: t.recentAll })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/tasks"
    );
    expect(
      await screen.findByRole("link", { name: "Refund question from Acme" })
    ).toHaveAttribute("href", "/orgs/acme/projects/prj_1/tasks/cnv_1");
  });

  it("shows a colleague who left with its handover and no actions", () => {
    setup(
      operatorSchema.parse({
        ...badge({ day1_started: true }),
        handover: {
          status: "ok",
          memory: {
            status: "ready",
            content: "- Refunds over 500 need the lead's yes.",
          },
          people: { status: "pending" },
          skills: {
            status: "ok",
            items: [
              {
                skill_id: "refund-triage",
                name: "Refund triage",
                description: "How this team handles refunds",
              },
            ],
          },
        },
      })
    );
    expect(screen.getByText(t.status.left)).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: t.handoverTitle })).toBeInTheDocument();
    expect(screen.getByText(/Refunds over 500/)).toBeInTheDocument();
    expect(screen.getByText(t.handoverEmpty)).toBeInTheDocument();
    expect(screen.getByText("Refund triage")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: t.pause })).not.toBeInTheDocument();
    expect(screen.queryByLabelText(t.workLabel)).not.toBeInTheDocument();
  });

  it("tells a member who may not read the handover so, with nothing of it", () => {
    setup(
      operatorSchema.parse({
        ...badge({ day1_started: true }),
        handover: { status: "forbidden" },
      }),
      false
    );
    expect(screen.getByText(t.status.left)).toBeInTheDocument();
    expect(screen.getByText(t.handoverForbidden)).toBeInTheDocument();
    expect(screen.queryByText(t.handoverMemory)).not.toBeInTheDocument();
  });

  it("never shows a source of an older server as connected, and does not count one that is off", () => {
    setup(
      operatorSchema.parse({
        ...badge(),
        plugins: {
          status: "ok",
          enabled: [
            { plugin_id: "linear", name: "Linear" },
            { plugin_id: "notion", name: "Notion" },
          ],
          // An older server: no `state`.
          recommended: [
            {
              plugin_id: "hubspot",
              name: "HubSpot",
              description: "CRM",
              enabled: false,
            },
            { plugin_id: "linear", name: "Linear", description: null, enabled: true },
          ],
        },
      })
    );
    const tools = screen.getByRole("region", { name: t.toolsTitle });
    expect(within(tools).getByText(t.toolsHint)).toBeInTheDocument();
    expect(within(tools).queryByText(t.toolOn)).toBeNull();
    expect(within(tools).getByText(t.toolEnabled)).toBeInTheDocument();
    expect(within(tools).getByText(t.toolOff)).toBeInTheDocument();
    expect(within(tools).getByRole("link", { name: t.toolEnable })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/plugins/hubspot"
    );
    expect(within(tools).getByText(/Notion/)).toBeInTheDocument();
  });

  it("counts an enabled source whose account is not connected as missing, and never shows Composio ones as connected", () => {
    setup(
      operatorSchema.parse({
        ...badge(),
        plugins: {
          status: "ok",
          enabled: [
            { plugin_id: "stripe", name: "Stripe" },
            { plugin_id: "hubspot", name: "HubSpot" },
          ],
          recommended: [
            {
              plugin_id: "stripe",
              name: "Stripe",
              enabled: true,
              state: "needs_setup",
            },
            { plugin_id: "hubspot", name: "HubSpot", enabled: true, state: "external" },
          ],
        },
      })
    );
    const tools = screen.getByRole("region", { name: t.toolsTitle });
    expect(within(tools).getByText(t.toolsMissing(1))).toBeInTheDocument();
    expect(within(tools).queryByText(t.toolOn)).toBeNull();
    expect(within(tools).getByText(t.toolNeedsSetup)).toBeInTheDocument();
    expect(within(tools).getByRole("link", { name: t.toolConnect })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/plugins/stripe"
    );
    expect(within(tools).getByText(t.toolExternal)).toBeInTheDocument();
    expect(within(tools).getByRole("link", { name: t.toolManage })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/plugins/hubspot"
    );
  });

  it("shows a member the sources without a way to connect them", () => {
    setup(
      operatorSchema.parse({
        ...badge(),
        plugins: {
          status: "ok",
          enabled: [],
          recommended: [{ plugin_id: "stripe", name: "Stripe", enabled: false }],
        },
      }),
      false
    );
    const tools = screen.getByRole("region", { name: t.toolsTitle });
    expect(within(tools).getByText(t.toolOff)).toBeInTheDocument();
    expect(within(tools).queryByRole("link", { name: t.toolConnect })).toBeNull();
  });

  it("shows an admin what it remembers and saves a correction over the version opened", async () => {
    const data = operatorSchema.parse({
      ...badge(),
      brain: {
        status: "ok",
        memory: {
          status: "ready",
          content:
            "# Corrections\n\n- 2026-12-08 Never post in groups unasked.\n- 2026-12-09 Refunds over 500 go to Lin.",
          revision: "rev-1",
        },
        people: { status: "pending", revision: null },
        skills: {
          status: "ok",
          items: [
            {
              skill_id: "refunds",
              name: "Refunds",
              description: "When a customer asks",
            },
          ],
        },
      },
    });
    const { onChanged, user } = setup(data);
    const brain = screen.getByRole("region", { name: t.brainTitle });
    expect(within(brain).getByText(t.docCount(2))).toBeInTheDocument();
    expect(
      within(brain).getByText(t.docLatest("2026-12-09 Refunds over 500 go to Lin."))
    ).toBeInTheDocument();
    expect(within(brain).getByText(t.peopleEmptyNote)).toBeInTheDocument();
    expect(within(brain).getByRole("button", { name: "Refunds" })).toBeInTheDocument();

    await user.click(
      within(brain).getByRole("button", { name: t.docOpenLabel(t.handoverMemory) })
    );
    const field = await screen.findByRole("textbox", { name: t.docLabel });
    await user.type(field, "\n- 2026-12-14 VIP customers go to Lin first.");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() => expect(saveDoc).toHaveBeenCalledTimes(1));
    expect(saveDoc.mock.calls[0]?.slice(2)).toEqual([
      "memory",
      expect.stringContaining("VIP customers go to Lin first."),
      "rev-1",
    ]);
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
  });

  it("says when what it remembers changed since the editor opened, and reads it anew once closed", async () => {
    const { onChanged, user } = setup(
      operatorSchema.parse({
        ...badge(),
        brain: {
          status: "ok",
          memory: { status: "ready", content: "- one", revision: "rev-1" },
          people: { status: "pending", revision: null },
          skills: { status: "ok", items: [] },
        },
      })
    );
    saveDoc.mockRejectedValueOnce(
      new BftApiError(409, "It changed since you opened it.", "operator_doc_changed")
    );
    await user.click(
      screen.getByRole("button", { name: t.docOpenLabel(t.handoverMemory) })
    );
    await user.type(await screen.findByRole("textbox", { name: t.docLabel }), " two");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    expect(
      await screen.findByText("It changed since you opened it.")
    ).toBeInTheDocument();
    expect(onChanged).not.toHaveBeenCalled();
    await user.click(screen.getByRole("button", { name: messages.common.cancel }));
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1));
  });

  it("tells a member who may not see what it remembers so", () => {
    setup(operatorSchema.parse({ ...badge(), brain: { status: "forbidden" } }), false);
    expect(screen.getByText(t.brainForbidden)).toBeInTheDocument();
    expect(screen.queryByText(t.handoverMemory)).not.toBeInTheDocument();
  });

  it("changes a playbook in place from its steps", async () => {
    const { user } = setup(
      operatorSchema.parse({
        ...badge(),
        brain: {
          status: "ok",
          memory: { status: "pending", revision: null },
          people: { status: "pending", revision: null },
          skills: {
            status: "ok",
            items: [
              { skill_id: "refunds", name: "Refunds", description: "When asked" },
            ],
          },
        },
      })
    );
    await user.click(screen.getByRole("button", { name: "Refunds" }));
    const steps = await screen.findByRole("textbox", {
      name: new RegExp(`^${t.playbookSteps}`),
    });
    expect(steps).toHaveValue("Check the order first.");
    await user.clear(steps);
    await user.type(steps, "Check the order, then ask Lin.");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() =>
      expect(saveSkill).toHaveBeenCalledWith("acme", "prj_1", "refunds", {
        name: "Refunds",
        description: "When asked",
        instructions: "Check the order, then ask Lin.",
        base_revision: "skill-rev-1",
      })
    );
  });

  it("opens a playbook again with what was just saved, not an earlier read", async () => {
    const data = operatorSchema.parse({
      ...badge(),
      brain: {
        status: "ok",
        memory: { status: "pending", revision: null },
        people: { status: "pending", revision: null },
        skills: {
          status: "ok",
          items: [{ skill_id: "refunds", name: "Refunds", description: "When asked" }],
        },
      },
    });
    const { api, user } = setup(data, true, false, new ResourceCache());
    const steps = () =>
      screen.findByRole("textbox", { name: new RegExp(`^${t.playbookSteps}`) });

    await user.click(screen.getByRole("button", { name: "Refunds" }));
    await user.clear(await steps());
    await user.type(await steps(), "Check the order, then ask Lin.");
    // What the server holds once the change is saved.
    vi.mocked(api.swarmSkill).mockResolvedValue({
      skill: {
        id: "refunds",
        location: "/.runtime/skills/refunds/SKILL.md",
        name: "Refunds",
        description: "When asked",
        source: "custom",
        activation: "regular",
        deletable: true,
        delete_reason: null,
        content:
          "---\nname: Refunds\ndescription: When asked\n---\n\nCheck the order, then ask Lin.\n",
      },
    });
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() => expect(saveSkill).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());

    await user.click(screen.getByRole("button", { name: "Refunds" }));
    expect(await steps()).toHaveValue("Check the order, then ask Lin.");
  });

  it("keeps a playbook's draft when it changed meanwhile, reads it anew once closed, and asks for steps", async () => {
    const { onChanged, user } = setup(withPlaybooks(1));
    await user.click(screen.getByRole("button", { name: "Refunds" }));
    const steps = await screen.findByRole("textbox", {
      name: new RegExp(`^${t.playbookSteps}`),
    });
    await user.clear(steps);
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    expect(await screen.findByText(t.playbookStepsRequired)).toBeInTheDocument();
    expect(saveSkill).not.toHaveBeenCalled();

    saveSkill.mockRejectedValueOnce(
      new BftApiError(409, "It changed since you opened it.", "skill_changed")
    );
    await user.type(steps, "Mine.");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    expect(
      await screen.findByText("It changed since you opened it.")
    ).toBeInTheDocument();
    expect(steps).toHaveValue("Mine.");
    expect(onChanged).not.toHaveBeenCalled();
    await user.click(screen.getByRole("button", { name: messages.common.cancel }));
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1));
  });

  it("opens every playbook from the badge, the fifth and later ones included", async () => {
    const { user } = setup(withPlaybooks(6, 60));
    const brain = screen.getByRole("region", { name: t.brainTitle });
    expect(within(brain).getByText(t.playbookCount(60))).toBeInTheDocument();
    expect(within(brain).queryByRole("button", { name: "Playbook 6" })).toBeNull();
    expect(within(brain).queryByRole("link")).toBeNull();

    await user.click(
      within(brain).getByRole("button", { name: t.playbooksShowLatest(6) })
    );
    expect(within(brain).getByText(t.playbooksListed(6))).toBeInTheDocument();
    await user.click(within(brain).getByRole("button", { name: "Playbook 6" }));
    expect(
      await screen.findByRole("textbox", { name: new RegExp(`^${t.playbookSteps}`) })
    ).toBeInTheDocument();
  });

  it("does not save a memory draft opened from a cached read over the newer version", async () => {
    const { field, answer, update } = await openCachedMemory();
    expect(field).toHaveValue("- A");

    // Not typed yet: the newer version replaces the text and nothing is to save.
    await act(async () => answer(memoryBadge("- B", "rev-b")));
    expect(field).toHaveValue("- B");
    expect(screen.getByRole("button", { name: messages.settings.save })).toBeDisabled();
    expect(update).not.toHaveBeenCalled();
  });

  it("saves a memory draft over the version it was typed on, not one read after", async () => {
    const { field, answer, update, user } = await openCachedMemory();
    await user.type(field, "\n- mine");
    await act(async () => answer(memoryBadge("- B", "rev-b")));
    expect(field).toHaveValue("- A\n- mine");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() => expect(update).toHaveBeenCalledTimes(1));
    expect(update.mock.calls[0]?.slice(2)).toEqual(["memory", "- A\n- mine", "rev-a"]);
  });

  it("does not save over a memory read cut short, even one that names a version", async () => {
    const { field, answer, update } = await openCachedMemory();
    const cut = operatorSchema.parse({
      ...memoryBadge("- B (start of a long file)", "rev-b-whole"),
      brain: {
        status: "ok",
        memory: {
          status: "ready",
          content: "- B (start of a long file)",
          truncated: true,
          revision: "rev-b-whole",
        },
        people: { status: "pending", revision: null },
        skills: { status: "ok", items: [] },
      },
    });
    await act(async () => answer(cut));
    expect(field).toBeDisabled();
    expect(
      within(screen.getByRole("dialog")).getByText(t.docTooLong)
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: messages.settings.save })).toBeDisabled();
    expect(update).not.toHaveBeenCalled();
  });

  it("says it lists only the latest playbooks before they are shown", async () => {
    const { user } = setup(withPlaybooks(6, 60));
    const brain = screen.getByRole("region", { name: t.brainTitle });
    expect(
      within(brain).queryByRole("button", { name: t.playbooksShowAll(6) })
    ).toBeNull();
    await user.click(
      within(brain).getByRole("button", { name: t.playbooksShowLatest(6) })
    );
    expect(
      within(brain).getByRole("button", { name: "Playbook 6" })
    ).toBeInTheDocument();
  });

  it("reads a probation from a server of an earlier release as at work", () => {
    setup(badge({ status: "probation", day1_started: true }));
    expect(screen.getByText(t.status.working)).toBeInTheDocument();
    cleanup();

    setup(badge({ status: "probation", day1_started: false }));
    expect(screen.getByText(t.status.waiting)).toBeInTheDocument();
  });

  it("shows a state it does not know as unknown, not as at work", () => {
    setup(badge({ status: "retired" as never, day1_started: true }));
    expect(screen.getByText(t.status.unknown)).toBeInTheDocument();
    expect(screen.queryByText(t.status.working)).not.toBeInTheDocument();
  });

  it("links to group triage for Slack, Feishu, Lark or Telegram", () => {
    const link = () => screen.queryByRole("link", { name: t.listeningChoose });

    for (const provider of ["feishu", "slack", "lark", "telegram"]) {
      setup(badge({}, [provider]), true, true);
      expect(link()).toHaveAttribute("href", "/orgs/acme/triage?agent=agent_1");
      cleanup();
    }

    // The viewer may not open group triage: it says who chooses them.
    setup(badge({}, ["lark"]), true, false);
    expect(link()).not.toBeInTheDocument();
    expect(screen.getByText(t.listeningNoneMember)).toBeInTheDocument();
    cleanup();

    // No chat is connected yet.
    setup(badge({}, []), true, true);
    expect(link()).not.toBeInTheDocument();
    expect(screen.getByText(t.listeningNeedsChatNote)).toBeInTheDocument();
  });

  it("makes the missing step the primary action, and none once nothing is missing", () => {
    // No chat app yet: connecting one is the step.
    setup(badge({}, []), true, true);
    expect(primary(t.chatsConnect)).toHaveClass("bft-btn-primary");
    cleanup();

    // Slack connected, no group chat chosen: choosing them is the step.
    setup(badge({}, ["slack"]), true, true);
    expect(primary(t.listeningChoose)).toHaveClass("bft-btn-primary");
    cleanup();

    // Listening in a chat: nothing missing, no step to press.
    setup(
      badge({}, ["slack"], {
        chats: [{ provider: "slack", name: "support", listening: true }],
        listening_count: 1,
        total: 1,
      }),
      true,
      true
    );
    expect(
      screen.queryByRole("link", { name: t.chatsConnect })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole("link", { name: t.listeningChoose })
    ).not.toBeInTheDocument();
  });

  it("names the group chats it listens in, and those added with listening off", () => {
    setup(
      badge({ day1_started: true }, ["slack", "feishu"], {
        chats: [
          { provider: "slack", name: "support", listening: true },
          { provider: "feishu", name: "客服群", listening: true },
          { provider: "slack", name: null, listening: false },
        ],
        listening_count: 4,
        total: 5,
      }),
      true,
      true
    );
    const work = within(screen.getByLabelText(t.workLabel));
    expect(work.getByText("#support, 客服群")).toBeInTheDocument();
    expect(work.getByText(t.listeningMore(2))).toBeInTheDocument();
    expect(work.getByText(t.listeningOff(1), { exact: false })).toBeInTheDocument();
    expect(work.getByText(t.listeningNote, { exact: false })).toBeInTheDocument();
    expect(work.getByRole("link", { name: t.listeningChange })).toHaveAttribute(
      "href",
      "/orgs/acme/triage?agent=agent_1"
    );
    expect(work.getByText("Slack, Feishu")).toBeInTheDocument();
    expect(work.getByText(t.askSlack)).toBeInTheDocument();
    cleanup();

    // Paused: the chats stay named, and it says that it does not listen now.
    setup(
      badge({ status: "paused", day1_started: true }, ["lark"], {
        chats: [{ provider: "lark", name: "Ops", listening: true }],
        listening_count: 1,
        total: 1,
      })
    );
    expect(screen.getByText("Ops")).toBeInTheDocument();
    expect(screen.getByText(t.listeningPaused)).toBeInTheDocument();
    expect(screen.getByText(t.askOther)).toBeInTheDocument();
  });

  it("says what its chats need from what they are, and nothing when they cannot be read", () => {
    const withChats = (
      channels: Record<string, unknown>,
      listening: Partial<Listening> = {}
    ) =>
      operatorSchema.parse({
        ...badge(),
        channels,
        listening: {
          status: "ok",
          chats: [],
          listening_count: 0,
          total: 0,
          ...listening,
        },
      });
    const connect = () => screen.queryByRole("link", { name: t.chatsConnect });
    const choose = () => screen.queryByRole("link", { name: t.listeningChoose });

    // Not started, and only Telegram: Day 1 still needs Slack, Feishu or Lark.
    setup(
      withChats({ status: "ok", chat_providers: ["telegram"], day1_ready: false }),
      true,
      true
    );
    expect(screen.getByText("Telegram")).toBeInTheDocument();
    expect(screen.getByText(t.chatsDay1Waiting)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: t.imNoticeLink })).toBeInTheDocument();
    expect(choose()).toBeInTheDocument();
    cleanup();

    // A Lark chat connected and Day 1 about to start.
    setup(withChats({ status: "ok", chat_providers: ["lark"], day1_ready: true }));
    expect(connect()).not.toBeInTheDocument();
    expect(screen.getByText("Lark")).toBeInTheDocument();
    expect(screen.getByText(t.chatsDay1Starting)).toBeInTheDocument();
    cleanup();

    // Day 1 started and every chat is gone: connect again, not "start Day 1".
    setup(withChats({ status: "ok", chat_providers: [], day1_started: true }));
    expect(connect()).toBeInTheDocument();
    expect(screen.getByText(t.chatsLostNote)).toBeInTheDocument();
    expect(screen.queryByText(t.chatsDay1Waiting)).not.toBeInTheDocument();
    cleanup();

    // A member sees the state, with no action.
    setup(withChats({ status: "ok", chat_providers: [], day1_started: true }), false);
    expect(connect()).not.toBeInTheDocument();
    expect(screen.getByText(t.chatsLost)).toBeInTheDocument();
    cleanup();

    // Chats could not be read now: no action, and not "no chats".
    setup(withChats({ status: "unavailable" }), true, true);
    expect(connect()).not.toBeInTheDocument();
    expect(choose()).not.toBeInTheDocument();
    expect(screen.queryByText(t.chatsNone)).not.toBeInTheDocument();
    expect(screen.getAllByText(t.readUnavailable).length).toBe(3);
    expect(screen.getAllByText(t.workspaceUnavailableNote).length).toBe(3);
    expect(screen.queryByText(t.askNeedsChatNote)).not.toBeInTheDocument();
    expect(screen.queryByText(t.listeningNeedsChatNote)).not.toBeInTheDocument();
    cleanup();

    // Its group chats could not be read now: not "none", and no step.
    setup(
      withChats(
        { status: "ok", chat_providers: ["slack"], day1_started: true },
        { status: "unavailable" }
      ),
      true,
      true
    );
    expect(choose()).not.toBeInTheDocument();
    expect(screen.queryByText(t.listeningNone)).not.toBeInTheDocument();
    expect(screen.getByText(t.readUnavailable)).toBeInTheDocument();
  });
  it("shows who looks after it: the lead, the mentor and a connected technical mentor", () => {
    const { hireOptions } = setup(mentored(zhou, "ready"));
    expect(screen.getByLabelText(t.peopleLabel)).toBeInTheDocument();
    expect(screen.getByText("Lin Wu · lin@example.com")).toBeInTheDocument();
    expect(screen.getByText(t.leadRole)).toBeInTheDocument();
    expect(screen.getByText("Zhou Yu · zhou@example.com")).toBeInTheDocument();
    expect(screen.getByText(t.mentorRole)).toBeInTheDocument();
    expect(screen.getByText("Acme Eng · build-mac-01")).toBeInTheDocument();
    expect(screen.getByText(t.workspaceOnline)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: t.workspaceManage })).toHaveAttribute(
      "href",
      "/orgs/acme/projects/prj_1/stillfail"
    );
    // Reading the badge does not load the organization's members.
    expect(hireOptions).not.toHaveBeenCalled();
  });

  it("reads no workspace as a quiet option, and one it cannot read apart from it", () => {
    setup(mentored(null, "none"));
    expect(screen.getByText(t.mentorNone)).toBeInTheDocument();
    expect(screen.getByText(t.workspaceNone)).toBeInTheDocument();
    expect(screen.getByText(t.workspaceNoneNote)).toBeInTheDocument();
    expect(screen.getByRole("link", { name: t.workspaceSetUp })).toBeInTheDocument();
    expect(screen.queryByText(t.workspaceOnline)).not.toBeInTheDocument();
    expect(screen.queryByText(t.workspaceOffline)).not.toBeInTheDocument();
    cleanup();

    setup(mentored(null, "unavailable"));
    expect(screen.getByText(t.workspaceUnavailable)).toBeInTheDocument();
    expect(screen.queryByText(t.workspaceNone)).not.toBeInTheDocument();
    expect(
      screen.queryByRole("link", { name: t.workspaceSetUp })
    ).not.toBeInTheDocument();
    cleanup();

    setup(mentored(zhou, "offline"));
    expect(screen.getByText("Acme Eng · build-mac-01")).toBeInTheDocument();
    expect(screen.getByText(t.workspaceOffline)).toBeInTheDocument();
    expect(screen.getByText(t.workspaceOfflineNote)).toBeInTheDocument();
  });

  it("lets an admin choose a mentor from the members, loaded on open, without the lead", async () => {
    const { update, hireOptions, onChanged, user } = setup(mentored(null, "none"));
    await user.click(screen.getByRole("button", { name: t.mentorSetLabel }));
    expect(hireOptions).toHaveBeenCalledTimes(1);
    const dialog = await screen.findByRole("dialog", { name: t.mentorDialogTitle });
    // Nothing changed yet.
    expect(save()).toBeDisabled();
    await user.click(await screen.findByRole("button", { name: t.mentorLabel }));
    expect(
      screen.queryByRole("button", { name: /lin@example.com/ })
    ).not.toBeInTheDocument();
    await user.click(screen.getByRole("button", { name: /zhou@example.com/ }));
    expect(dialog).toHaveTextContent("Zhou Yu · zhou@example.com");
    await user.click(save());
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("acme", "prj_1", {
        mentor_user_id: "usr_zhou",
      })
    );
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
  });

  it("lets an admin of a paused colleague change or clear the mentor", async () => {
    const { update, user } = setup(mentored(zhou, "ready", { status: "paused" }));
    await user.click(screen.getByRole("button", { name: t.mentorChangeLabel }));
    await screen.findByRole("dialog", { name: t.mentorDialogTitle });
    await user.click(await screen.findByRole("button", { name: t.mentorLabel }));
    await user.click(screen.getByRole("button", { name: t.mentorNoneOption }));
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("acme", "prj_1", { mentor_user_id: null })
    );
  });

  it("says when the picked mentor was refused", async () => {
    const { update, user } = setup(mentored(null, "none"));
    update.mockRejectedValue(
      new BftApiError(422, "Check the highlighted field.", "invalid_operator", {
        mentor_user_id: "is invalid",
      })
    );
    await user.click(screen.getByRole("button", { name: t.mentorSetLabel }));
    await user.click(await screen.findByRole("button", { name: t.mentorLabel }));
    await user.click(screen.getByRole("button", { name: /he@example.com/ }));
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    expect(await screen.findByText(t.errors.mentor)).toBeInTheDocument();
    expect(
      screen.getByRole("dialog", { name: t.mentorDialogTitle })
    ).toBeInTheDocument();
  });

  it("shows the mentor read-only to a member and for a colleague who left", () => {
    const { hireOptions } = setup(mentored(zhou, "ready"), false);
    expect(screen.getByText("Zhou Yu · zhou@example.com")).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: t.mentorChangeLabel })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole("link", { name: t.workspaceManage })
    ).not.toBeInTheDocument();
    expect(hireOptions).not.toHaveBeenCalled();
    cleanup();

    setup(
      operatorSchema.parse({
        ...mentored(null, "none"),
        handover: { status: "forbidden" },
      })
    );
    expect(screen.getByText(t.mentorNone)).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: t.mentorSetLabel })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole("link", { name: t.workspaceSetUp })
    ).not.toBeInTheDocument();
  });

  it("shows only the lead for a server that predates mentors, and reads an unknown workspace state as unreadable", () => {
    expect(badge().mentor).toBeUndefined();
    setup(badge());
    expect(screen.getByText("Lin Wu · lin@example.com")).toBeInTheDocument();
    expect(screen.queryByText(t.mentorLabel)).not.toBeInTheDocument();
    expect(screen.queryByText(t.workspaceLabel)).not.toBeInTheDocument();

    const odd = operatorSchema.parse({
      ...badge(),
      mentor: { person: null, workspace: { status: "sleeping" } },
    });
    expect(odd.mentor?.workspace.status).toBe("unavailable");
  });
});

// The whole badge as a node of the earlier release answers it during a
// rollout: a `probation` status, the probation fields and the one-shot
// probation review among its schedules.
const earlierReleaseBadge = (status: string, day1Started: boolean) => ({
  operator: {
    role_template: "customer_support",
    charter: "Answer tickets. Never promise refunds.",
    probation_days: 7,
    probation_ends_at: "2026-12-17T09:00:00Z",
    probation_days_left: 3,
    day1_started: day1Started,
    status,
  },
  lead: lin,
  router_agent_id: "agent_1",
  plan: { status: "pending" },
  report: { status: "pending" },
  channels: {
    status: "ok",
    chat_providers: ["feishu"],
    day1_ready: true,
    day1_started: day1Started,
    missing_group_messages: false,
  },
  listening: { status: "ok", chats: [], listening_count: 0, total: 0 },
  plugins: { status: "ok", enabled: [] },
  schedules: {
    status: "ok",
    items: ["beat", "digest", "probation", "day1", "day1_report"].map((kind, n) => ({
      kind,
      id: `sch1_${n}`,
      paused: status === "paused",
      cron: null,
      timezone: "UTC",
      run_at: null,
      next_fire_at: null,
      last_run: null,
    })),
  },
});

const json = (data: unknown) =>
  new Response(JSON.stringify({ ok: true, data }), {
    headers: { "content-type": "application/json" },
  });

describe("OperatorBadge during a rollout", () => {
  for (const [status, day1Started, label, toggle, paused] of [
    ["probation", true, t.status.working, t.pause, true],
    ["probation", false, t.status.waiting, t.pause, true],
    ["paused", true, t.status.paused, t.resume, false],
  ] as const) {
    it(`reads an earlier node's ${status} badge (Day 1 ${day1Started ? "started" : "not yet"}) and lets the lead ${toggle}`, async () => {
      const project = `prj_${status}_${day1Started}`;
      const api = createBftApi({
        csrfToken: () => "token",
        fetch: async (input) => {
          const path = String(input);
          if (path.endsWith("/operator"))
            return json({ operator: earlierReleaseBadge(status, day1Started) });
          if (path.endsWith("/operator/pause")) return json({ paused });
          return json({
            project: { id: project, name: "Support", role: "admin" },
            status: "ok",
            tasks: [],
            next_cursor: null,
          });
        },
      });
      const pause = vi.spyOn(api, "pauseOperator");
      render(
        <ApiContext value={api}>
          <OperatorBadge admin org="acme" project={project} />
        </ApiContext>
      );

      const head = await screen.findByRole("region", { name: t.badgeLabel });
      expect(within(head).getByText(label)).toBeInTheDocument();
      expect(screen.queryByRole("alert")).not.toBeInTheDocument();
      expect(screen.getByText(t.scheduleKinds.beat)).toBeInTheDocument();
      expect(screen.getByText(t.scheduleKinds.day1_report)).toBeInTheDocument();
      expect(screen.getAllByRole("listitem")).toHaveLength(4);

      await userEvent.setup().click(screen.getByRole("button", { name: toggle }));
      await waitFor(() => expect(pause).toHaveBeenCalledWith("acme", project, paused));
    });
  }
});
