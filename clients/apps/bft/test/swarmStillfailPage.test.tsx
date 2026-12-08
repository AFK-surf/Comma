import { cleanup, render, screen, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { createBftApi, swarmStillfailSchema, type BftSwarmStillfail } from "../src/api";
import { ApiContext } from "../src/resource";
import { SwarmStillfailPage } from "../src/SwarmStillfailPage";

const baseData: BftSwarmStillfail = swarmStillfailSchema.parse({
  project: { id: "prj_1", name: "Support Desk", role: "admin" },
  days: 30,
  stations: [
    {
      id: "dev_1",
      name: "Hypershell · Tokyo",
      workspace_id: "ws_1",
      connected: true,
      connected_at: Date.UTC(2026, 10, 20, 6, 0),
    },
    {
      id: "dev_2",
      name: "Design · Office Mac",
      workspace_id: "ws_2",
      connected: false,
      connected_at: Date.UTC(2026, 10, 19, 6, 0),
    },
  ],
  tasks: [
    {
      id: "st_1:c-login",
      station_id: "st_1",
      device_id: "dev_1",
      title: "Authorize GitHub CLI",
      url: "https://still.fail/c/c-login",
      status: "needs_review",
      attention: "need",
      note: "Approve gh auth login",
      card_kind: "login",
      waits_for: ["lin@example.com"],
      created_by: "lin@example.com",
      last_activity_at: Date.UTC(2026, 10, 25, 2, 0),
    },
    {
      id: "st_2:c-failed",
      station_id: "st_2",
      device_id: "dev_2",
      title: "Export dark-mode tokens",
      url: "https://still.fail/c/c-failed",
      status: "in_progress",
      attention: "failed",
      note: "429 rate limit",
      card_kind: null,
      waits_for: ["wu@example.com"],
      created_by: "wu@example.com",
      last_activity_at: Date.UTC(2026, 10, 25, 1, 0),
    },
    {
      id: "st_1:c-running",
      station_id: "st_1",
      device_id: "dev_1",
      title: "Profile index latency",
      url: "https://still.fail/c/c-running",
      status: "running",
      attention: null,
      note: null,
      card_kind: null,
      waits_for: [],
      created_by: "maya@example.com",
      last_activity_at: Date.UTC(2026, 10, 25, 2, 30),
    },
    {
      id: "st_1:c-legacy-review",
      station_id: "st_1",
      device_id: "dev_1",
      title: "Legacy station review",
      url: "https://still.fail/c/c-legacy-review",
      status: "needs_review",
      attention: null,
      note: null,
      card_kind: null,
      waits_for: [],
      created_by: "legacy@example.com",
      last_activity_at: Date.UTC(2026, 10, 25, 2, 15),
    },
  ],
  usage: [
    {
      key: "lin@example.com",
      calls: 40,
      input: 1000,
      cache_read: 0,
      cache_write: 0,
      output: 200,
      cost: 1.5,
    },
  ],
});

// A swarm connects one Monoid workspace; `baseData` keeps two from before.
const oneStation: BftSwarmStillfail = {
  ...baseData,
  stations: [baseData.stations[0]!],
};
const takeoverOff = {
  enabled: false,
  device_id: null,
  ready: false,
  station_ready: true,
};
// A station whose line was made and that has not connected yet.
const pending = {
  id: "dev_new",
  name: null,
  workspace_id: null,
  connected: false,
  connected_at: null,
};

function renderPage(data: BftSwarmStillfail, api = createBftApi()) {
  const onRetry = vi.fn();
  render(
    <ApiContext value={api}>
      <SwarmStillfailPage
        first={{ state: "ready", data }}
        onRetry={onRetry}
        org="acme"
        project="prj_1"
      />
    </ApiContext>
  );
  return { api, onRetry, user: userEvent.setup() };
}

describe("SwarmStillfailPage", () => {
  it("defaults tasks to an empty array when parsing responses from older backends", () => {
    const parsed = swarmStillfailSchema.parse({
      project: baseData.project,
      days: 30,
      stations: baseData.stations,
      usage: baseData.usage,
    });
    expect(parsed.tasks).toEqual([]);
  });

  it("classifies legacy needs_review as waiting for reply, and queries backend by device_id", async () => {
    const api = createBftApi();
    const dev2Task = {
      id: "st_2:c-dev2-extra",
      station_id: "st_2",
      device_id: "dev_2",
      title: "Design workspace backlog task",
      url: "https://still.fail/c/c-dev2-extra",
      status: "needs_review",
      attention: "need",
      note: "Fetched via device_id query",
      card_kind: null,
      waits_for: ["wu@example.com", "maya@example.com"],
      created_by: "wu@example.com",
      last_activity_at: Date.UTC(2026, 10, 25, 2, 40),
    };
    const fetchStillfail = vi.spyOn(api, "swarmStillfail").mockResolvedValue({
      ...baseData,
      tasks: [dev2Task],
    });

    const { user } = renderPage(baseData, api);

    const tasksRegion = within(screen.getByRole("region", { name: "Tasks" }));
    const loginLink = tasksRegion.getByRole("link", { name: "Authorize GitHub CLI" });
    expect(loginLink).toHaveAttribute("href", "https://still.fail/c/c-login");
    expect(loginLink).toHaveAttribute("target", "_blank");
    expect(loginLink).toHaveAttribute("rel", "noopener noreferrer");
    expect(tasksRegion.getByText("Approve gh auth login")).toBeVisible();
    expect(tasksRegion.getByText("Authorization needed")).toBeVisible();
    expect(tasksRegion.getByText("Failed")).toBeVisible();
    expect(tasksRegion.getByText("Running")).toBeVisible();
    expect(tasksRegion.getByText("Waiting for reply")).toBeVisible();
    expect(tasksRegion.getByText("maya@example.com")).toBeVisible();

    // Filter to Design · Office Mac: queries backend with device_id=dev_2.
    await user.click(tasksRegion.getByRole("button", { name: /Tasks workspace$/ }));
    await user.click(screen.getByRole("option", { name: "Design · Office Mac" }));

    expect(fetchStillfail).toHaveBeenCalledWith(
      "acme",
      "prj_1",
      expect.any(AbortSignal),
      "dev_2"
    );
    expect(
      await tasksRegion.findByRole("link", { name: "Design workspace backlog task" })
    ).toBeVisible();
    expect(
      tasksRegion.queryByRole("link", { name: "Authorize GitHub CLI" })
    ).toBeNull();
  });

  it("shows a quiet empty state when there are no tasks", () => {
    renderPage({
      ...baseData,
      stations: [baseData.stations[0]!],
      tasks: [],
    });

    const tasksRegion = within(screen.getByRole("region", { name: "Tasks" }));
    expect(
      tasksRegion.getByText("No recent Monoid tasks need attention.")
    ).toBeVisible();
    expect(tasksRegion.queryByRole("button", { name: /Tasks workspace$/ })).toBeNull();
  });

  it("labels usage cost as a list-price estimate and says when unpriced calls are left out", () => {
    const priced = baseData.usage[0]!;
    renderPage({
      ...baseData,
      usage: [priced, { ...priced, key: "bob@example.com", calls: 3, cost: null }],
    });
    const usage = within(screen.getByRole("region", { name: /Usage by person/ }));
    expect(usage.getByRole("columnheader", { name: "Est. cost" })).toBeVisible();
    expect(
      usage.getByText(
        "Estimated at public API list prices. Subscription accounts are not charged by the platform."
      )
    ).toBeVisible();
    expect(usage.getByRole("row", { name: /bob@example\.com/ })).toHaveTextContent(
      "Unpriced"
    );
    expect(
      usage.getByText(
        "Includes calls to unpriced models. The estimate leaves them out."
      )
    ).toBeVisible();
  });

  it("says nothing of unpriced calls when every model has a price", () => {
    renderPage(baseData);
    const usage = within(screen.getByRole("region", { name: /Usage by person/ }));
    expect(usage.queryByText(/unpriced models/)).toBeNull();
  });

  it("connects Monoid from one card and shows the line to paste there", async () => {
    const api = createBftApi();
    const line = vi
      .spyOn(api, "stillfailLine")
      .mockResolvedValue({ line: "comma https://comma.example salix_conn_1" });
    const { onRetry, user } = renderPage(
      { ...baseData, stations: [], tasks: [], usage: [], takeover: takeoverOff },
      api
    );

    const card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(
      card.getByText(
        "Connect a Monoid workspace to run this Agent Swarm on your own model subscriptions."
      )
    ).toBeVisible();
    // Nothing to read before it connects: no table, no switch, no tasks or usage.
    expect(screen.queryByRole("table")).toBeNull();
    expect(screen.queryByRole("switch")).toBeNull();
    expect(screen.queryByRole("region", { name: "Tasks" })).toBeNull();

    await user.click(card.getByRole("button", { name: "Connect Monoid" }));
    expect(line).toHaveBeenCalledWith("acme", "prj_1");
    expect(
      await card.findByText("comma https://comma.example salix_conn_1")
    ).toBeVisible();
    expect(onRetry).toHaveBeenCalled();
  });

  it("waits for the new station, and makes a new line or cancels it", async () => {
    const api = createBftApi();
    const remove = vi
      .spyOn(api, "removeStillfailStation")
      .mockResolvedValue({ notice: "Removed." });
    const line = vi
      .spyOn(api, "stillfailLine")
      .mockResolvedValue({ line: "comma https://comma.example salix_conn_2" });
    const { user } = renderPage(
      { ...oneStation, stations: [pending], takeover: takeoverOff },
      api
    );

    const card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(card.getByRole("status")).toHaveTextContent(
      "Waiting for Monoid to connect…"
    );
    // The line was made before this page was opened: it is not shown again.
    await user.click(card.getByRole("button", { name: "New line" }));
    expect(remove).toHaveBeenCalledWith("acme", "prj_1", "dev_new");
    expect(line).toHaveBeenCalled();
    expect(
      await card.findByText("comma https://comma.example salix_conn_2")
    ).toBeVisible();

    await user.click(card.getByRole("button", { name: "Cancel" }));
    expect(remove).toHaveBeenCalledTimes(2);
  });

  it("hands the Router to the connected Monoid from the card", async () => {
    const api = createBftApi();
    const setTakeover = vi.spyOn(api, "setStillfailTakeover").mockResolvedValue({
      notice: "Monoid now runs this Agent Swarm as its Router.",
      takeover: { enabled: true, device_id: "dev_1", ready: true },
    });
    const { user } = renderPage({ ...oneStation, takeover: takeoverOff }, api);

    // One Monoid: no station table and no second line to make.
    expect(screen.queryByRole("region", { name: "Stations" })).toBeNull();
    const card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(card.getByText("Hypershell · Tokyo")).toBeVisible();
    expect(card.getByText("Online")).toBeVisible();
    expect(card.queryByRole("button", { name: "Connect Monoid" })).toBeNull();

    await user.click(card.getByRole("switch", { name: "Use Monoid as the Router" }));
    const dialog = within(screen.getByRole("dialog"));
    expect(dialog.getByText(/New messages go to Hypershell · Tokyo/)).toBeVisible();
    await user.click(dialog.getByRole("button", { name: "Turn on" }));
    expect(setTakeover).toHaveBeenCalledWith("acme", "prj_1", {
      enabled: true,
      device_id: "dev_1",
    });
  });

  it("shows the Router in the card's badge and switch, and turns it off", async () => {
    const api = createBftApi();
    const setTakeover = vi
      .spyOn(api, "setStillfailTakeover")
      .mockResolvedValue({ notice: "Off.", takeover: takeoverOff });
    const { user } = renderPage(
      {
        ...oneStation,
        takeover: { ...takeoverOff, enabled: true, device_id: "dev_1", ready: true },
      },
      api
    );

    const card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(card.getByText("Running as Router")).toBeVisible();
    const toggle = card.getByRole("switch", { name: "Use Monoid as the Router" });
    expect(toggle).toBeChecked();
    await user.click(toggle);
    await user.click(
      within(screen.getByRole("dialog")).getByRole("button", { name: "Turn off" })
    );
    expect(setTakeover).toHaveBeenCalledWith("acme", "prj_1", { enabled: false });
  });

  it("says why the switch is off limits for an offline or outdated Monoid", () => {
    const offline = { ...baseData.stations[0]!, connected: false };
    renderPage({ ...oneStation, stations: [offline], takeover: takeoverOff });
    let card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(card.getByText("Offline")).toBeVisible();
    expect(
      card.getByText("Monoid is offline. Reconnect it to turn this on.")
    ).toBeVisible();
    expect(
      card.getByRole("switch", { name: "Use Monoid as the Router" })
    ).toBeDisabled();
    cleanup();

    renderPage({ ...oneStation, takeover: { ...takeoverOff, station_ready: false } });
    card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(card.getByText("Update needed")).toBeVisible();
    expect(card.getByText("Update Monoid to use it as the Router.")).toBeVisible();
    expect(
      card.getByRole("switch", { name: "Use Monoid as the Router" })
    ).toBeDisabled();
  });

  it("lists stations only for a swarm that connected several before", () => {
    renderPage({ ...baseData, takeover: takeoverOff });

    const stations = within(screen.getByRole("region", { name: "Stations" }));
    expect(stations.getByText(/has 2 Monoid stations from before/)).toBeVisible();
    expect(stations.getAllByRole("row")).toHaveLength(3);
    expect(stations.getByRole("button", { name: "Remove all" })).toBeVisible();
    expect(screen.queryByRole("switch")).toBeNull();
  });

  it("is read-only for members", () => {
    renderPage({
      ...oneStation,
      project: { ...baseData.project, role: "member" },
      takeover: { ...takeoverOff, enabled: true, device_id: "dev_1", ready: true },
    });
    const card = within(screen.getByRole("region", { name: "Monoid" }));
    expect(
      card.getByRole("switch", { name: "Use Monoid as the Router" })
    ).toBeDisabled();
    expect(card.queryByRole("button", { name: "Disconnect" })).toBeNull();
  });
});
