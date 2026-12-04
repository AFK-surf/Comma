import type { Meta, StoryObj } from "@storybook/react-vite";
import { useState } from "react";
import { StillfailProviderLogo } from "../provider-brand-logos";
import {
  DeviceSettings,
  type DeviceAccessLevel,
  type DeviceSettingsItem,
  type DeviceSettingsProps,
} from "./DeviceSettings";

const accessLevels = {
  off: { label: "Off", description: "Agents can't use this computer." },
  read: { label: "Read", description: "Agents can only read files." },
  full: { label: "Full", description: "Agents can change files and run commands." },
};

const labels = {
  title: "Devices",
  addLabel: "Add device",
  guidedLabel: "Ask Router",
  localLabel: "This device",
  loadingLabel: "Loading",
  emptyLabel: "No devices connected yet.",
  agentsLabel: "Coding agents",
  emptyAgentsLabel: "No coding agents found",
  accessLabel: "Access",
  deviceLabel: "Device details",
  connectionLabel: "Connection",
  moreOptionsLabel: "More options",
  attentionLabel: "Needs attention",
  manageLabel: "Manage",
  backLabel: "Devices",
  openLabel: (name: string) => `Open ${name}`,
  accessLevels,
  closeLabel: "Close",
  onGuided: () => undefined,
  onLoadMore: () => undefined,
} satisfies Partial<DeviceSettingsProps>;

const manage = [
  {
    id: "rename",
    label: "Rename device",
    description: "Change the name this workspace shows.",
    onAction: () => undefined,
  },
  {
    id: "remove",
    label: "Delete device",
    description: "Remove it from this workspace. Files on the computer stay.",
    destructive: true,
    onAction: () => undefined,
  },
];

const offline = (id: string, name: string): DeviceSettingsItem => ({
  id,
  name,
  connected: false,
  status: "Offline",
  detail: "macOS",
  metadata: [
    ["System", "macOS 15.5"],
    ["Chip", "Apple M2 Max"],
  ],
  manage,
  agents: [],
  access: { level: "full", disabled: true, onChange: () => undefined },
});

function Page({ open }: { open?: string }) {
  const [level, setLevel] = useState<DeviceAccessLevel>("full");
  const [openId, setOpenId] = useState(open);
  const local: DeviceSettingsItem = {
    id: "local",
    name: "Studio Mac",
    local: true,
    connected: true,
    status: "Online",
    detail: "This device · macOS",
    metadata: [
      ["Source", "Comma"],
      ["Chip", "Apple M2 Max"],
      ["Memory", "64 GB"],
      ["System", "macOS 15.5"],
      ["Device ID", "dev_7f3c2a"],
    ],
    manage: manage.slice(0, 1),
    runtimeCheck: {
      label: "Check again",
      pending: false,
      disabled: false,
      onCheck: () => undefined,
    },
    agents: [
      {
        id: "codex",
        provider: "codex",
        name: "Codex",
        status: "Available",
        ready: true,
        details: [["Version", "0.48.0"]],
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
    access: { level, disabled: false, onChange: setLevel },
  };
  const station: DeviceSettingsItem = {
    id: "station",
    name: "Work Linux",
    mark: <StillfailProviderLogo />,
    badge: "still.fail station",
    detail: "still.fail station",
    connected: true,
    status: "Online",
    manage: [
      {
        id: "disconnect",
        label: "Disconnect",
        destructive: true,
        onAction: () => undefined,
      },
    ],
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
    emptyAgentsLabel: null,
  };
  return (
    <div className="h-[900px] w-[760px] bg-primary">
      <DeviceSettings
        {...labels}
        devices={[local, station, offline("s1", "office-mini")]}
        cloud={{
          id: "cloud",
          name: "Cloud VM",
          cloud: true,
          connected: true,
          status: "Online",
          detail: "Cloud VM",
          agents: [],
          manage: manage.slice(0, 1),
        }}
        workloads={[
          {
            id: "w1",
            name: "Release checks",
            detail: "Shell · Studio Mac",
            status: "Ready",
            tone: "good",
            onOpen: () => undefined,
          },
        ]}
        openId={openId}
        onOpen={setOpenId}
      />
    </div>
  );
}

const meta = {
  title: "Settings/DeviceSettings",
  component: Page,
  parameters: { layout: "fullscreen" },
} satisfies Meta<typeof Page>;

export default meta;
type Story = StoryObj<typeof meta>;

export const List: Story = { args: {} };
export const DevicePage: Story = { args: { open: "local" } };
export const StillfailStation: Story = { args: { open: "station" } };
