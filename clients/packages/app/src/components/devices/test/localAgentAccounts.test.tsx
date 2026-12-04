import type { DevicesValue } from "@comma/core/contract";
import { flush } from "@comma/test-utils/fake-clock";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { fireEvent, render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { afterEach, beforeEach, expect, it } from "vitest";
import { WebSettings } from "../../../test/settingsHarness";

// Settings › Devices keeps each computer's own facts: its connection, access and the coding agents its station
// reports, read-only: whether each is installed and its version. Which account an agent runs on is a profile in
// Model & API (tested in test/ModelSettings.test.tsx).

const workspaceId = "wsp_local";

beforeEach(() => {
  localStorage.setItem("comma.activeWorkspaceId", workspaceId);
});

afterEach(() => {
  localStorage.clear();
});

async function devices(shown: DevicesValue["devices"] = []) {
  installNativeBridgeMock({ platform: "web" });
  const value: DevicesValue = {
    workspace: workspaceId,
    devices: shown,
    cloud: null,
    hasMore: false,
    loading: false,
    failed: false,
    checks: {},
  };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "devices" ? value : undefined),
  });
  render(<WebSettings core={core} />);
  await flush();
  const nav = document.querySelector<HTMLElement>('[data-slot="settings-page"] nav')!;
  fireEvent.click(
    [...nav.querySelectorAll("button")].find(
      (button) => button.textContent?.trim() === "Devices"
    )!
  );
  await flush();
}

const computer = (access: "off" | "read" | "full", tasks_readiness: string) =>
  ({
    device_id: `dev_${access}`,
    name: `computer-${access}`,
    status: "connected",
    access,
    tasks_readiness,
    device_runtimes: [],
  }) as unknown as DevicesValue["devices"][number];

/** A connected Mac whose station reports Codex signed in and Claude Code installed but signed out. */
const mac = {
  device_id: "dev_mac",
  name: "Studio Mac",
  station_id: "stn_mac",
  status: "connected",
  access: "full",
  tasks_readiness: "ready",
  device_runtimes: [
    {
      provider: "codex",
      device_runtime_id: "rt_codex",
      status: "ready",
      fresh: true,
      version: "0.48.0",
      auth: { status: "authenticated", mode: "chatgpt" },
    },
    {
      provider: "claude",
      device_runtime_id: "rt_claude",
      status: "unavailable",
      issue: "authentication_required",
      fresh: true,
      version: "2.1.3",
    },
  ],
} as unknown as DevicesValue["devices"][number];

const agentRow = (card: HTMLElement, name: string) => {
  const rows = [
    ...within(card)
      .getByRole("region", { name: "Coding agents" })
      .querySelectorAll<HTMLElement>(".comma-device__agent"),
  ].filter(
    (element) =>
      element.querySelector(".comma-device__agent-name")?.textContent === name
  );
  expect(rows).toHaveLength(1);
  return rows[0]!;
};

it("asks for Full, not a station, when a computer's access keeps it from Tasks", async () => {
  await devices([
    computer("off", "device_needs_station"),
    computer("read", "device_needs_station"),
    computer("full", "device_needs_station"),
  ]);
  expect(screen.getAllByText("Set Access to Full to run Tasks here")).toHaveLength(2);
  expect(screen.getAllByText("Install the station to run Tasks here")).toHaveLength(1);
});

it("shows each installed agent with its version only, signed in or not", async () => {
  await devices([mac]);
  // Nothing on the list asks for a sign-in, and nothing under the title points elsewhere.
  expect(screen.getByRole("button", { name: "Open Studio Mac" })).not.toHaveTextContent(
    "Claude Code"
  );
  expect(document.querySelector(".comma-devices__header")).not.toHaveTextContent(
    "Model & API"
  );
  fireEvent.click(screen.getByRole("button", { name: "Open Studio Mac" }));
  await flush();
  const card = document.querySelector<HTMLElement>('[data-compute-screen="device"]')!;
  for (const name of ["Codex", "Claude Code"]) {
    const row = agentRow(card, name);
    expect(row.querySelector(".comma-device__agent-status")).toHaveAttribute(
      "data-ready",
      "true"
    );
    expect(row.querySelector(".comma-device__agent-status")).toHaveTextContent(
      "Installed"
    );
  }
  expect(agentRow(card, "Codex")).toHaveTextContent("0.48.0");
  expect(agentRow(card, "Claude Code")).toHaveTextContent("2.1.3");
  expect(card).not.toHaveTextContent(
    /ChatGPT|Signed in|Not signed in|Sign in required/
  );
  expect(within(card).queryByRole("button", { name: "Open Model & API" })).toBeNull();
});

it("tells two devices of one name apart on the list", async () => {
  await devices([
    { ...mac, device_id: "dev_a1b2", station_id: "stn_a" },
    { ...mac, device_id: "dev_c3d4", station_id: "stn_c" },
  ] as DevicesValue["devices"]);
  const rows = screen.getAllByRole("button", { name: "Open Studio Mac" });
  expect(rows).toHaveLength(2);
  expect(rows[0]).toHaveTextContent("ID a1b2");
  expect(rows[1]).toHaveTextContent("ID c3d4");
});
