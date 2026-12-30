import { describe, expect, it } from "vitest";
import {
  agentScheduleFormSchema,
  orgSchedulesSchema,
  swarmSchedulesSchema,
} from "../src/api";
import {
  choiceFromForm,
  choiceProblem,
  filterSchedules,
  formFromChoice,
  groupSchedules,
  mergeOrgPages,
  noScheduleFilters,
  scheduleCreators,
  schedulePlaces,
  summarizeSchedules,
} from "../src/scheduleModel";

const { schedules } = swarmSchedulesSchema.parse({
  project: { id: "p", name: "P", role: "admin" },
  status: "ok",
  truncated: false,
  schedules: [
    {
      id: "a",
      recurrence: "Once",
      href: "/a",
      source: "chat",
      kind: "personal",
      status: "paused",
      creator: { name: "Lin Wei", email: "lin@example.com", kind: "chat" },
    },
    {
      id: "b",
      recurrence: "Every hour",
      href: "/b",
      source: "dashboard",
      kind: "enterprise",
      status: "archived",
      creator: null,
    },
    {
      id: "c",
      recurrence: "Every day",
      href: "/c",
      source: "chat",
      kind: "enterprise",
      status: "active",
      creator: { name: null, email: null, kind: "comma" },
    },
  ],
});

describe("schedule filters", () => {
  it("narrows by type, source, creator and status together", () => {
    const ids = (filters: Partial<typeof noScheduleFilters>) =>
      filterSchedules(schedules, { ...noScheduleFilters, ...filters }).map((s) => s.id);

    expect(ids({})).toEqual(["a", "b", "c"]);
    expect(ids({ kind: "personal" })).toEqual(["a"]);
    expect(ids({ source: "chat", kind: "enterprise" })).toEqual(["c"]);
    expect(ids({ creator: "lin@example.com" })).toEqual(["a"]);
    // A schedule paused with its archived agent is paused too.
    expect(ids({ status: "paused" })).toEqual(["a", "b"]);
  });

  it("keeps a private row out of source and status filters", () => {
    const [masked] = swarmSchedulesSchema.parse({
      project: { id: "p", name: "P", role: "user" },
      status: "ok",
      schedules: [{ id: "x", kind: "personal", private: true, creator: null }],
    }).schedules;
    if (!masked) throw new Error("no row");
    const keep = (filters: Partial<typeof noScheduleFilters>) =>
      filterSchedules([masked], { ...noScheduleFilters, ...filters }).length;
    expect(keep({ kind: "personal" })).toBe(1);
    expect(keep({ source: "dashboard" })).toBe(0);
    expect(keep({ status: "active" })).toBe(0);
  });

  it("groups repeating, then one-off running rows, then stopped ones, private last", () => {
    // A Loop not started yet is about to run, not stopped.
    const [masked, reminder, pending] = swarmSchedulesSchema.parse({
      project: { id: "p", name: "P", role: "user" },
      status: "ok",
      schedules: [
        { id: "x", kind: "personal", private: true, creator: null },
        { id: "d", recurrence: "Once", href: "/d", once: true, status: "active" },
        {
          id: "e",
          type: "loop",
          recurrence: "On events",
          href: "/e",
          status: "pending",
        },
      ],
    }).schedules;
    if (!masked || !reminder || !pending) throw new Error("no row");
    expect(
      groupSchedules([masked, reminder, pending, ...schedules]).map((group) => [
        group.id,
        group.rows.map((row) => row.id),
      ])
    ).toEqual([
      ["recurring", ["e", "c"]],
      ["once", ["d"]],
      ["stopped", ["a", "b"]],
      ["private", ["x"]],
    ]);
  });

  it("lists each creator once, by name and email, an unnamed one by kind", () => {
    expect(scheduleCreators(schedules, (kind) => `a ${kind} user`)).toEqual([
      { id: "lin@example.com", label: "Lin Wei (lin@example.com)" },
      { id: "unnamed:comma", label: "a comma user" },
    ]);
  });
});

const form = (overrides: object) =>
  agentScheduleFormSchema.parse({ timezone: "Asia/Shanghai", ...overrides });

describe("schedule time choices", () => {
  it("reads a saved cron of a known shape as its preset and writes it back", () => {
    for (const cron of ["30 9 * * *", "0 18 * * 1-5", "15 8 * * 3"]) {
      const choice = choiceFromForm(form({ mode: "cron", cron }));
      expect(choice.preset).not.toBe("cron");
      expect(formFromChoice(choice)).toMatchObject({
        mode: "cron",
        cron,
        timezone: "Asia/Shanghai",
      });
    }
    expect(choiceFromForm(form({ mode: "cron", cron: "*/5 * * * *" })).preset).toBe(
      "cron"
    );
  });

  it("keeps a one-off time and its time zone", () => {
    const choice = choiceFromForm(form({ mode: "once", run_at: "2026-12-05 09:30" }));
    expect(choice).toMatchObject({ preset: "once", date_time: "2026-12-05T09:30" });
    expect(formFromChoice(choice)).toMatchObject({
      mode: "once",
      run_at: "2026-12-05 09:30",
      timezone: "Asia/Shanghai",
    });
  });

  it("never turns a cleared or broken time into midnight", () => {
    const daily = choiceFromForm(form({ mode: "cron", cron: "30 9 * * *" }));
    for (const time of ["", "25:00", "9", "09:60"]) {
      const choice = { ...daily, time };
      expect(formFromChoice(choice).cron).toBe("");
      expect(choiceProblem(choice)).toBe("time");
    }
    expect(choiceProblem({ ...daily, preset: "once", date_time: "" })).toBe(
      "date_time"
    );
    expect(choiceProblem({ ...daily, preset: "interval", interval_value: "0" })).toBe(
      "interval"
    );
    expect(choiceProblem(daily)).toBeNull();
  });
});

const place = (created_in: unknown, deliver_to: unknown) =>
  schedulePlaces(
    swarmSchedulesSchema.parse({
      project: { id: "p", name: "P", role: "admin" },
      status: "ok",
      schedules: [
        {
          id: "x",
          recurrence: "",
          href: "/x",
          target: "agent",
          created_in,
          deliver_to,
        },
      ],
    }).schedules[0]!
  );

describe("where a schedule was asked for and where it posts", () => {
  it("tells a private chat apart from the group it posts to", () => {
    expect(
      place(
        { provider: "feishu", private: true },
        { provider: "feishu", private: false }
      )
    ).toBe("Posts to Feishu group · Asked in Feishu private chat");
  });

  it("names the chats for who manages the row", () => {
    expect(
      place(
        { provider: "feishu", private: true, name: "Lin Wei" },
        { provider: "feishu", private: false, name: "运营群" }
      )
    ).toBe("Posts to Feishu “运营群” · Asked in Feishu private chat with Lin Wei");
  });

  it("says not recorded when no recipient was stated, never the chat it was asked in", () => {
    expect(place({ provider: "feishu", private: true }, null)).toBe(
      "Posts to not recorded · Asked in Feishu private chat"
    );
  });
});

const row = (id: string, project: string, next_run_at: string | null) => ({
  id,
  project,
  recurrence: "",
  href: `/${id}`,
  next_run_at,
});

const page = (data: Record<string, unknown>) =>
  orgSchedulesSchema.parse({ schedules: [], swarms: [], ...data });

describe("organization Schedules pages", () => {
  it("reaches a Swarm's 201st schedule and the 51st Swarm, in run order", () => {
    const first = page({
      schedules: [row("s1", "acme", "2031-01-01T09:00:00Z")],
      swarms: [{ id: "acme", name: "Acme" }],
      more: [{ id: "acme", name: "Acme", cursor: "200" }],
      next_swarm_cursor: "50",
    });
    const acmeMore = page({
      schedules: [row("s201", "acme", "2031-01-01T08:00:00Z")],
      swarms: [{ id: "acme", name: "Acme" }],
      page_of: "acme",
    });
    const nextSwarms = page({
      schedules: [row("z1", "zulu", "2031-01-02T09:00:00Z")],
      swarms: [{ id: "zulu", name: "Zulu" }],
    });

    // A Swarm's own page clears its "more" and keeps the Swarms cursor.
    const afterAcme = mergeOrgPages([first, acmeMore]);
    expect(afterAcme.schedules.map((s) => s.id)).toEqual(["s201", "s1"]);
    expect(afterAcme.more).toEqual([]);
    expect(afterAcme.next_swarm_cursor).toBe("50");

    const all = mergeOrgPages([first, acmeMore, nextSwarms]);
    expect(all.schedules.map((s) => s.id)).toEqual(["s201", "s1", "z1"]);
    expect(all.swarms.map((s) => s.name)).toEqual(["Acme", "Zulu"]);
    expect(all.next_swarm_cursor).toBeNull();
  });
});

describe("schedule summary, attention filter and search", () => {
  it("counts active, paused, attention and loops without leaking private rows", () => {
    const sample = swarmSchedulesSchema.parse({
      project: { id: "p", name: "P", role: "admin" },
      status: "ok",
      schedules: [
        {
          id: "s-ok",
          recurrence: "Every hour",
          href: "/a",
          prompt: "Hourly ops report",
          status: "active",
          next_run_at: "2031-01-01T10:00:00Z",
        },
        {
          id: "s-fail",
          recurrence: "Every day",
          href: "/b",
          prompt: "Daily billing digest",
          status: "active",
          last_outcome: "failed",
          duplicate: true,
          next_run_at: "2031-01-01T09:00:00Z",
        },
        {
          id: "l-paused",
          type: "loop",
          recurrence: "Every 30 min",
          href: "/c",
          prompt: "Refund queue watch",
          status: "paused",
        },
        {
          id: "s-priv",
          recurrence: "",
          href: "/d",
          private: true,
          kind: "personal",
          creator: { name: "Sam Ortiz", email: null, kind: "chat" },
        },
      ],
    }).schedules;

    const summary = summarizeSchedules(sample);
    expect(summary).toEqual({
      total: 4,
      active: 2,
      paused: 1,
      attention: 1,
      failed: 1,
      duplicate: 1,
      loops: 1,
      privateCount: 1,
      nextRunAt: "2031-01-01T09:00:00Z",
    });

    expect(
      filterSchedules(sample, { ...noScheduleFilters, status: "attention" }).map(
        (item) => item.id
      )
    ).toEqual(["s-fail"]);

    expect(
      filterSchedules(sample, { ...noScheduleFilters, query: "billing" }).map(
        (item) => item.id
      )
    ).toEqual(["s-fail"]);

    // Private rows match visible creator name only.
    expect(
      filterSchedules(sample, { ...noScheduleFilters, query: "sam ortiz" }).map(
        (item) => item.id
      )
    ).toEqual(["s-priv"]);
  });

  it("deduplicates overlapping rows when merging org pages", () => {
    const first = page({
      schedules: [row("s1", "acme", "2031-01-01T09:00:00Z")],
      swarms: [{ id: "acme", name: "Acme" }],
      more: [{ id: "acme", name: "Acme", cursor: "200" }],
    });
    const second = page({
      schedules: [
        row("s1", "acme", "2031-01-01T09:00:00Z"),
        row("s2", "acme", "2031-01-01T09:00:00Z"),
      ],
      swarms: [{ id: "acme", name: "Acme" }],
      page_of: "acme",
    });
    const merged = mergeOrgPages([first, second]);
    expect(merged.schedules.map((s) => s.id)).toEqual(["s1", "s2"]);
  });

  it("replaces missing_presets for swarms covered by a later page", () => {
    const first = page({
      schedules: [row("s1", "acme", "2031-01-01T09:00:00Z")],
      swarms: [
        { id: "acme", name: "Acme" },
        { id: "beta", name: "Beta" },
      ],
      more: [{ id: "acme", name: "Acme", cursor: "200" }],
      missing_presets: [
        {
          key: "2h",
          name: "Proactive reflection",
          recurrence: "Every 2 hours",
          project: "acme",
          swarm_name: "Acme",
        },
        {
          key: "2h",
          name: "Proactive reflection",
          recurrence: "Every 2 hours",
          project: "beta",
          swarm_name: "Beta",
        },
      ],
    });
    // Later page for acme reports no missing_presets (e.g., restored or loops_unavailable).
    const acmeLater = page({
      schedules: [row("s2", "acme", "2031-01-01T09:00:00Z")],
      swarms: [{ id: "acme", name: "Acme" }],
      page_of: "acme",
      missing_presets: [],
    });

    const merged = mergeOrgPages([first, acmeLater]);
    expect(merged.missing_presets.map((p) => p.project)).toEqual(["beta"]);
  });
});
