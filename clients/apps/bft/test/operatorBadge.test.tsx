import { cleanup, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi } from "../src/api";
import { messages } from "../src/messages";
import { OperatorBadgeView } from "../src/OperatorBadge";
import { operatorSchema, type OperatorBadgeData } from "../src/operatorModel";
import { ApiContext } from "../src/resource";

afterEach(cleanup);

const t = messages.operators;

const badge = (
  overrides: Partial<OperatorBadgeData["operator"]> = {},
  providers: string[] = []
) =>
  operatorSchema.parse({
    operator: {
      role_template: "customer_support",
      charter: "Answer tickets. Never promise refunds.",
      probation_days: 7,
      probation_ends_at: "2026-12-17T09:00:00Z",
      probation_days_left: 3,
      status: "probation",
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
          cron: "0 17 * * 5",
          next_fire_at: null,
        },
      ],
    },
  });

const notice = (text: string) => screen.queryByText(text, { exact: false });

function setup(data: OperatorBadgeData, admin = true, canTriage = false) {
  const api = createBftApi();
  const update = vi.spyOn(api, "updateOperator").mockResolvedValue(data);
  const pause = vi.spyOn(api, "pauseOperator").mockResolvedValue({ paused: true });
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
  );
  return { update, pause, onChanged, user: userEvent.setup() };
}

describe("OperatorBadgeView", () => {
  it("shows the probation, the lead, the four blocks and the missing chat step", () => {
    setup(badge());
    expect(screen.getByText(t.status.probation(3))).toBeInTheDocument();
    expect(screen.getByText(/Lin Wu · lin@example.com/)).toBeInTheDocument();
    for (const title of [t.profileTitle, t.planTitle, t.accessTitle, t.rhythmTitle]) {
      expect(screen.getByRole("heading", { name: title })).toBeInTheDocument();
    }
    expect(screen.getByText(t.planPending)).toBeInTheDocument();
    expect(screen.getByText(t.imNotice, { exact: false })).toBeInTheDocument();
    expect(screen.getByText(t.scheduleKinds.digest)).toBeInTheDocument();
  });

  it("confirms the colleague through the lead's action", async () => {
    const { update, onChanged, user } = setup(badge());
    await user.click(screen.getByRole("button", { name: t.graduate }));
    const confirm = await screen.findAllByRole("button", { name: t.graduate });
    await user.click(confirm[confirm.length - 1]!);
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("acme", "prj_1", { graduate: true })
    );
    await waitFor(() => expect(onChanged).toHaveBeenCalled());
  });

  it("adjusts the probation length and pauses work", async () => {
    const { update, pause, user } = setup(badge({}, ["slack"]));
    expect(screen.queryByText(t.imNotice, { exact: false })).not.toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: t.adjustProbation }));
    const days = await screen.findByRole("textbox", { name: t.daysLabel });
    await user.clear(days);
    await user.type(days, "14");
    await user.click(screen.getByRole("button", { name: messages.settings.save }));
    await waitFor(() =>
      expect(update).toHaveBeenCalledWith("acme", "prj_1", { probation_days: 14 })
    );
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());

    await user.click(screen.getByRole("button", { name: t.pause }));
    await waitFor(() => expect(pause).toHaveBeenCalledWith("acme", "prj_1", true));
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

  it("lets the lead confirm a paused colleague still on probation", () => {
    setup(badge({ status: "paused" }));
    expect(screen.getByText(t.status.paused)).toBeInTheDocument();
    expect(screen.getByRole("button", { name: t.graduate })).toBeInTheDocument();
    expect(screen.getByRole("button", { name: t.resume })).toBeInTheDocument();
  });

  it("shows a confirmed colleague without lead actions to a member", () => {
    setup(
      badge({ status: "active", probation_ends_at: null, probation_days_left: null }),
      false
    );
    expect(screen.getByText(t.status.active)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: t.graduate })).not.toBeInTheDocument();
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
        ...badge({
          status: "active",
          probation_ends_at: null,
          probation_days_left: null,
        }),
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
    expect(screen.queryByText(t.imNotice, { exact: false })).not.toBeInTheDocument();
  });

  it("tells a member who may not read the handover so, with nothing of it", () => {
    setup(
      operatorSchema.parse({
        ...badge({
          status: "active",
          probation_ends_at: null,
          probation_days_left: null,
        }),
        handover: { status: "forbidden" },
      }),
      false
    );
    expect(screen.getByText(t.status.left)).toBeInTheDocument();
    expect(screen.getByText(t.handoverForbidden)).toBeInTheDocument();
    expect(screen.queryByText(t.handoverMemory)).not.toBeInTheDocument();
  });

  it("shows a state it does not know as unknown, not as confirmed", () => {
    setup(badge({ status: "retired" as never }));
    expect(screen.getByText(t.status.unknown)).toBeInTheDocument();
    expect(screen.queryByText(t.status.active)).not.toBeInTheDocument();
  });

  it("links to group triage for Feishu, Lark or Telegram, and for Slack once its organization is on it", () => {
    const link = () => screen.queryByRole("link", { name: t.pickListenedChats });
    const slackNote = () => screen.queryByText(t.slackListening);
    const chats = (providers: string[], slack: boolean | null) =>
      operatorSchema.parse({
        ...badge(),
        channels: {
          status: "ok",
          chat_providers: providers,
          day1_ready: true,
          day1_started: true,
          slack_group_triage: slack,
        },
      });

    setup(badge({}, ["feishu"]), true, true);
    expect(link()).toHaveAttribute("href", "/orgs/acme/lark-triage?agent=agent_1");
    expect(slackNote()).not.toBeInTheDocument();
    cleanup();

    // Only Slack, in an organization on Slack group triage: picked there.
    setup(chats(["slack"], true), true, true);
    expect(link()).toHaveAttribute("href", "/orgs/acme/lark-triage?agent=agent_1");
    expect(slackNote()).not.toBeInTheDocument();
    cleanup();

    // Only Slack, in an organization not on it yet: what Slack does.
    setup(chats(["slack"], false), true, true);
    expect(link()).not.toBeInTheDocument();
    expect(slackNote()).toBeInTheDocument();
    cleanup();

    // Not read (or an older server): neither.
    setup(chats(["slack"], null), true, true);
    expect(link()).not.toBeInTheDocument();
    expect(slackNote()).not.toBeInTheDocument();
    cleanup();

    setup(chats(["slack", "lark"], true), true, true);
    expect(link()).toBeInTheDocument();
    expect(slackNote()).not.toBeInTheDocument();
    cleanup();

    setup(chats(["slack", "lark"], false), true, true);
    expect(link()).toBeInTheDocument();
    expect(slackNote()).toBeInTheDocument();
    cleanup();

    // The viewer may not open group triage.
    setup(badge({}, ["lark"]), true, false);
    expect(link()).not.toBeInTheDocument();
    cleanup();

    // No chat is connected yet.
    setup(badge({}, []), true, true);
    expect(link()).not.toBeInTheDocument();
    expect(slackNote()).not.toBeInTheDocument();
  });

  it("says what its chats need from what they are, and nothing when they cannot be read", () => {
    const withChats = (channels: Record<string, unknown>) =>
      operatorSchema.parse({ ...badge(), channels });
    const link = () => screen.queryByRole("link", { name: t.pickListenedChats });

    // Not started, and only Telegram: Day 1 still needs Slack, Feishu or Lark.
    setup(
      withChats({ status: "ok", chat_providers: ["telegram"], day1_ready: false }),
      true,
      true
    );
    expect(notice(t.imNotice)).toBeInTheDocument();
    expect(screen.getByText("Telegram")).toBeInTheDocument();
    expect(link()).toBeInTheDocument();
    cleanup();

    // A Lark chat connected and Day 1 about to start: nothing to ask.
    setup(withChats({ status: "ok", chat_providers: ["lark"], day1_ready: true }));
    expect(notice(t.imNotice)).not.toBeInTheDocument();
    expect(notice(t.chatsLostNotice)).not.toBeInTheDocument();
    expect(screen.getByText("Lark")).toBeInTheDocument();
    cleanup();

    // Day 1 started and every chat is gone: connect again, not "start Day 1".
    setup(withChats({ status: "ok", chat_providers: [], day1_started: true }));
    expect(notice(t.chatsLostNotice)).toBeInTheDocument();
    expect(notice(t.imNotice)).not.toBeInTheDocument();
    expect(screen.getByText(t.accessNoChannels)).toBeInTheDocument();
    cleanup();

    // Day 1 started and a chat still connected.
    setup(
      withChats({
        status: "ok",
        chat_providers: ["slack"],
        day1_started: true,
        slack_group_triage: false,
      })
    );
    expect(notice(t.chatsLostNotice)).not.toBeInTheDocument();
    expect(screen.getByText(t.slackListening)).toBeInTheDocument();
    cleanup();

    // Could not be read now: no hint, link or note, and not "no chats".
    setup(withChats({ status: "unavailable" }), true, true);
    expect(notice(t.imNotice)).not.toBeInTheDocument();
    expect(notice(t.chatsLostNotice)).not.toBeInTheDocument();
    expect(link()).not.toBeInTheDocument();
    expect(screen.queryByText(t.slackListening)).not.toBeInTheDocument();
    expect(screen.queryByText(t.accessNoChannels)).not.toBeInTheDocument();
    expect(screen.getAllByText(t.accessUnavailable).length).toBeGreaterThan(0);
  });

  it("counts the probation from Day 1, and its days left or end only once Day 1 started", () => {
    setup(badge({ day1_started: false, probation_days: 14, probation_days_left: 13 }));
    expect(screen.getByText(t.status.probationFromDay1(14))).toBeInTheDocument();
    expect(screen.queryByText(t.status.probation(13))).not.toBeInTheDocument();
    cleanup();

    // Its provisional end passed before any chat was connected: not "over".
    setup(badge({ day1_started: false, probation_days: 7, probation_days_left: 0 }));
    expect(screen.getByText(t.status.probationFromDay1(7))).toBeInTheDocument();
    expect(screen.queryByText(t.status.probationDue)).not.toBeInTheDocument();
    cleanup();

    setup(badge({ day1_started: true, probation_days: 14, probation_days_left: 13 }));
    expect(screen.getByText(t.status.probation(13))).toBeInTheDocument();
    expect(screen.queryByText(t.status.probationFromDay1(14))).not.toBeInTheDocument();
  });
});
