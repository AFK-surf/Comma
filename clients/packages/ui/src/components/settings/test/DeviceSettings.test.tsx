import { useState } from "react";
import { describe, expect, it, vi } from "vitest";
import { render, screen, within } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import {
  DeviceSettings,
  type DeviceAccessLevel,
  type DeviceSettingsItem,
  type DeviceSettingsProps,
} from "../DeviceSettings";
import { hasModelIcon } from "../../model-icons/ModelIcon";

// Settings › Devices: a compact list, a row per device and Shell, each opening its own page, where everything it can
// do is.

const accessLevels = {
  off: { label: "Off", description: "No access" },
  read: { label: "Read", description: "Reads files" },
  full: { label: "Full", description: "Can execute" },
};

const item = (id: string, name: string): DeviceSettingsItem => ({
  id,
  name,
  connected: true,
  status: "Online",
  agents: [],
  metadata: [["Device ID", id]],
  access: { level: "read" as const, disabled: true, onChange: vi.fn() },
});

const labels = {
  title: "Devices",
  deviceLabel: "Device details",
  connectionLabel: "Connection",
  moreOptionsLabel: "More options",
  attentionLabel: "Needs attention",
  manageLabel: "Manage",
  backLabel: "Devices",
  openLabel: (name: string) => `Open ${name}`,
  accessLevels,
  closeLabel: "Done",
  guidedLabel: "Ask Comma",
  addLabel: "Add device",
  localLabel: "This device",
  loadingLabel: "Loading",
  emptyLabel: "No devices",
  agentsLabel: "Coding agents",
  emptyAgentsLabel: "No agents",
  accessLabel: "Access",
  onGuided: vi.fn(),
  onLoadMore: vi.fn(),
} satisfies Partial<DeviceSettingsProps>;

/** The list as a page holds it: the device whose page is open, or none. */
function Harness(props: Omit<DeviceSettingsProps, keyof typeof labels | "onOpen">) {
  const [openId, setOpenId] = useState<string>();
  return <DeviceSettings {...labels} {...props} openId={openId} onOpen={setOpenId} />;
}

describe("Device settings", () => {
  it("lists devices and Shells as compact rows: this one first, offline ones last, attention in place of status", async () => {
    const shell = vi.fn();
    render(
      <Harness
        devices={[
          { ...item("old", "Old MacBook"), connected: false, status: "Offline" },
          {
            ...item("local", "Studio Mac"),
            local: true,
            detail: "This device · macOS",
            attention: "Set Access to Full to run Tasks here",
          },
          { ...item("linux", "Work Linux"), detail: "Linux · Through a relay" },
        ]}
        cloud={{ ...item("cloud", "Cloud VM"), cloud: true, detail: "Cloud" }}
        workloads={[
          {
            id: "w1",
            name: "Release checks",
            detail: "Shell · Studio Mac",
            status: "Ready",
            tone: "good",
            onOpen: shell,
          },
        ]}
      />
    );
    const rows = screen.getAllByRole("button", { name: /^Open / });
    expect(rows.map((row) => row.getAttribute("aria-label"))).toEqual([
      "Open Studio Mac",
      "Open Work Linux",
      "Open Cloud VM",
      "Open Release checks",
      "Open Old MacBook",
    ]);
    expect(rows[0]).toHaveTextContent("Set Access to Full to run Tasks here");
    expect(rows[0]).not.toHaveTextContent("Online");
    expect(rows[1]).toHaveTextContent("Linux · Through a relay");
    expect(rows[3]).toHaveTextContent("Shell · Studio Mac");
    expect(rows[4]).toHaveTextContent("Offline");
    // Nothing on the list is a control of its own.
    expect(screen.queryByRole("combobox")).toBeNull();
    expect(screen.queryByRole("region", { name: "Coding agents" })).toBeNull();
    await userEvent.click(rows[3]!);
    expect(shell).toHaveBeenCalledOnce();
  });

  it("opens a device's page with its access, agents, check, actions and management, and goes back", async () => {
    const check = vi.fn();
    const rename = vi.fn();
    const view = vi.fn();
    function Page() {
      const [level, setLevel] = useState<DeviceAccessLevel>("read");
      return (
        <Harness
          devices={[
            {
              ...item("local", "Studio Mac"),
              local: true,
              detail: "This device · macOS",
              link: "Direct",
              notice: "Set Access to Full to run Tasks here",
              access: { level, disabled: false, onChange: setLevel },
              runtimeCheck: {
                label: "Check again",
                pending: false,
                disabled: false,
                error: "Could not check agents",
                onCheck: check,
              },
              actions: [{ id: "view", label: "View simulators", onAction: view }],
              manage: [{ id: "rename", label: "Rename device", onAction: rename }],
              content: <section aria-label="Sandbox host">Sandbox</section>,
              agents: [
                {
                  id: "codex",
                  provider: "codex",
                  name: "Codex",
                  status: "Available",
                  ready: true,
                  details: [["Version", "1.0"]],
                },
                // A second install of the same agent shows once, with the better state.
                {
                  id: "codex-other",
                  provider: "codex",
                  name: "Codex",
                  status: "Not ready",
                  ready: false,
                },
                {
                  id: "claude",
                  provider: "claude",
                  name: "Claude Code",
                  status: "Available",
                  ready: true,
                  details: [["Version", "2.1.3"]],
                },
              ],
            },
          ]}
        />
      );
    }
    render(<Page />);
    await userEvent.click(screen.getByRole("button", { name: "Open Studio Mac" }));
    expect(screen.getByRole("heading", { name: "Studio Mac" })).toHaveFocus();
    // Its state beside its name; what keeps it from Tasks first, as a banner.
    expect(
      screen.getByRole("heading", { name: "Studio Mac" }).parentElement
    ).toHaveTextContent("Online");
    // What keeps it from Tasks opens the page, as a standing banner.
    expect(
      screen
        .getByText("Set Access to Full to run Tasks here")
        .closest('[data-slot="settings-banner"]')
    ).toHaveAttribute("role", "status");
    // How this app reaches it is one of its folded facts, open on request.
    expect(screen.queryByText("Direct")).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Device details" }));
    expect(screen.getByText("Direct")).toBeVisible();
    const agents = within(screen.getByRole("region", { name: "Coding agents" }));
    expect(agents.getAllByText("Codex")).toHaveLength(1);
    expect(agents.getAllByText("Available")).toHaveLength(2);
    expect(agents.getByText("2.1.3")).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "Check again" }));
    expect(check).toHaveBeenCalledOnce();
    // Access is a dropdown of the three levels.
    const access = within(screen.getByRole("region", { name: "Access" }));
    await userEvent.click(access.getByRole("button", { name: /Studio Mac Access/ }));
    await userEvent.click(screen.getByRole("option", { name: /Full/ }));
    expect(access.getByText("Can execute")).toBeVisible();
    expect(screen.getByRole("region", { name: "Sandbox host" })).toBeVisible();
    await userEvent.click(screen.getByRole("button", { name: "View simulators" }));
    expect(view).toHaveBeenCalledOnce();
    await userEvent.click(
      within(screen.getByRole("region", { name: "Manage" })).getByRole("button", {
        name: "Rename device Studio Mac",
      })
    );
    expect(rename).toHaveBeenCalledOnce();
    await userEvent.click(screen.getByRole("button", { name: "Devices" }));
    expect(screen.getByRole("button", { name: "Open Studio Mac" })).toBeVisible();
  });

  it("hides Check again on healthy computers and shows non-interactive status while checking", async () => {
    render(
      <Harness
        devices={[
          {
            ...item("healthy", "Healthy Mac"),
            runtimeCheck: {
              label: "Check again",
              pending: false,
              disabled: false,
              onCheck: vi.fn(),
            },
          },
          {
            ...item("checking", "Checking Mac"),
            runtimeCheck: {
              label: "Checking…",
              pending: true,
              disabled: false,
              onCheck: vi.fn(),
            },
          },
        ]}
      />
    );
    await userEvent.click(screen.getByRole("button", { name: "Open Healthy Mac" }));
    expect(screen.queryByRole("button", { name: "Check again" })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Devices" }));
    await userEvent.click(screen.getByRole("button", { name: "Open Checking Mac" }));
    expect(screen.queryByRole("button", { name: "Checking…" })).toBeNull();
    expect(screen.getByText("Checking…")).toBeVisible();
  });

  it("shows a still.fail station's models with no access to set", async () => {
    render(
      <Harness
        devices={[
          {
            ...item("station", "Lab station"),
            access: undefined,
            badge: "still.fail station",
            detail: "still.fail station",
            emptyAgentsLabel: null,
            agents: [
              {
                id: "models_codex",
                provider: "codex",
                name: "Codex",
                status: "",
                ready: true,
                models: "gpt-5.5, gpt-5.4-mini",
              },
            ],
          },
        ]}
      />
    );
    await userEvent.click(screen.getByRole("button", { name: "Open Lab station" }));
    expect(screen.queryByRole("region", { name: "Access" })).toBeNull();
    expect(screen.getByText("gpt-5.5, gpt-5.4-mini")).toBeVisible();
    // Its badge and its line say the same: once.
    expect(screen.getByText("still.fail station")).toBeVisible();
  });

  it("renders dedicated brand marks for all 11 station runtimes", async () => {
    const providers = [
      ["codex", "Codex"],
      ["claude", "Claude Code"],
      ["agy", "Antigravity CLI"],
      ["grok", "Grok Build"],
      ["devin", "Devin"],
      ["hermes", "Hermes Agent"],
      ["kiro", "Kiro"],
      ["dsh", "DeepSeek Harness"],
      ["pi", "Pi"],
      ["cursor", "Cursor"],
      ["copilot", "GitHub Copilot"],
    ] as const;

    const { container } = render(
      <Harness
        devices={[
          {
            ...item("local", "Studio Mac"),
            local: true,
            agents: providers.map(([provider, name]) => ({
              id: provider,
              provider,
              name,
              status: "Available",
              ready: true,
            })),
          },
        ]}
      />
    );
    await userEvent.click(screen.getByRole("button", { name: "Open Studio Mac" }));
    const agentsRegion = within(container).getByRole("region", {
      name: "Coding agents",
    });
    const rows = [...agentsRegion.querySelectorAll(".comma-device__agent")];
    expect(rows).toHaveLength(11);
    for (const rowEl of rows) {
      expect(rowEl.querySelector("svg")).not.toBeNull();
    }
    for (const logo of ["cursor", "devin", "hermes", "kiro", "pi"]) {
      expect(container.querySelector(`[data-provider-logo="${logo}"]`)).not.toBeNull();
    }
    for (const vendor of [
      "openai",
      "anthropic",
      "google",
      "xai",
      "cognition",
      "devin",
      "hermes",
      "kiro",
      "deepseek",
      "pi",
      "cursor",
      "github-copilot",
    ]) {
      expect(hasModelIcon(vendor)).toBe(true);
    }
  });
});
