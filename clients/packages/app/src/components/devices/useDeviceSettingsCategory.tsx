import { useEffect, useRef, useState } from "react";
import {
  requestScreenOnHome,
  type PendingScreen,
} from "../remote-screen/pendingScreen";
import { hasScreenModels, latestRunningModel } from "../remote-screen/screenModels";
import {
  useScreenDevicesEnabled,
  useScreenListing,
} from "../remote-screen/useScreenListing";
import { useRouter } from "@tanstack/react-router";
import { spacedMessage } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import {
  localCliAccountLine,
  LocalCliRuntimeIcon,
  localCliRuntimeName,
  localCliRuntimes,
} from "@comma/ui/components/proactivity";
import {
  DeviceSettings,
  DeviceSettingsRow,
  DeviceSettingsSection,
  type DeviceSettingsItem,
  type SettingsCategoryDefinition,
} from "@comma/ui/components/settings";
import { SettingsControlView } from "@comma/ui/components/settings-panel";
import { Dialog } from "@comma/ui/components/dialog";
import { uiClock } from "@comma/ui/clock";
import {
  useCall,
  useTopic,
  type DeviceAccess,
  type ShownDevice,
} from "@comma/core-client";
import { useCommaConnectorScope } from "../useCommaConnectorScope";
import { useWorkspacePreference } from "../activeWorkspace";
import { useOptionalChatActionRegistry } from "../chat/ChatProvider";
import { resolveWorkspaceChat } from "../chat/useWorkspaceChat";
import { useOptionalRouterChatFloatingActions } from "../router-floating/RouterChatFloatingContext";
import { findActiveRouterComposerEditor } from "../router-floating/useSyncRouterCreatedTasks";
import { useCommaSettingsOverlay } from "../settingsOverlay";
import { AddComputerCommand } from "./AddComputerCommand";
import { AddDevice } from "./AddDevice";
import { AddComputerOptions } from "./AddComputerDialog";
import { prefillDeviceDraft } from "./routerDeviceDraft";
import { PluginBrandArtwork } from "../plugins/PluginBrandArtwork";

import { useComputeSettingsController } from "../useComputeSettingsController";
import { ComputeSettingsView } from "../ComputeSettingsView";
import { STATION_RUNTIME_NAMES } from "@comma/core/chat";
import { deviceShortId } from "./deviceShortId";
import { useSettingsSubpage } from "../settingsPageTrail";
import {
  localCliEnabled,
  type LocalCliRuntime,
  type LocalCliSettings,
} from "../proactivity/proactivitySettingsTypes";

/** Coding tools on this Mac, shown under Devices → This Mac. */
export function DeviceLocalCliSection({ localCli }: { localCli: LocalCliSettings }) {
  const m = useCommaMessages();
  const cliLocked = localCli.preferences === undefined;
  const listedTools: readonly LocalCliRuntime[] =
    localCli.preferences !== undefined
      ? localCli.preferences.map((each) => each.runtime)
      : localCliRuntimes;
  const cliError = (tool: LocalCliRuntime, index: number) =>
    localCli.failed === tool
      ? m.settings_proactivity_local_cli_save_failed()
      : index === 0 && localCli.failure === "load"
        ? m.settings_proactivity_local_cli_load_failed()
        : undefined;
  return (
    <DeviceSettingsSection title={m.settings_proactivity_local_cli()} labelled>
      <div className="compute-panel">
        {listedTools.map((tool, index) => {
          const error = cliError(tool, index);
          const wanted = localCli.wanted?.[tool];
          const preference = localCli.preferences?.find(
            (each) => each.runtime === tool
          );
          const unavailable = preference?.available === false;
          const checked = wanted ?? localCliEnabled(localCli.preferences, tool);
          const title = localCliRuntimeName(tool);
          const description = unavailable
            ? m.settings_proactivity_local_cli_unavailable()
            : localCliAccountLine(m, tool, preference?.accountSource);
          return (
            <DeviceSettingsRow
              key={tool}
              settingId={`proactivity.local-cli.${tool}`}
              title={title}
              description={description}
              icon={<LocalCliRuntimeIcon runtime={tool} />}
              action={
                <SettingsControlView
                  label={title}
                  control={{
                    type: "toggle",
                    checked,
                    disabled:
                      cliLocked || wanted !== undefined || (unavailable && !checked),
                    onChange: (event) => localCli.onChange(tool, event.target.checked),
                  }}
                />
              }
            >
              {error ? (
                <p className="text-xs text-error-primary" role="alert">
                  {error}
                </p>
              ) : null}
            </DeviceSettingsRow>
          );
        })}
      </div>
      <p className="compute-muted compute-note">
        {localCli.deviceName
          ? spacedMessage(m.settings_proactivity_local_cli_rule_device, {
              device: localCli.deviceName,
            })
          : m.settings_proactivity_local_cli_rule()}
      </p>
    </DeviceSettingsSection>
  );
}

export function useDeviceSettingsCategory(
  enabled: boolean,
  options?: {
    localCli?: LocalCliSettings | undefined;
    proactivitySupported?: boolean | undefined;
  }
): SettingsCategoryDefinition {
  const m = useCommaMessages();
  const locale = useCommaLocale();
  const router = useRouter({ warn: false });
  const registry = useOptionalChatActionRegistry();
  const overlay = useCommaSettingsOverlay();
  const routerFloating = useOptionalRouterChatFloatingActions();
  const screenViews = useScreenDevicesEnabled();
  const local = useCommaConnectorScope(enabled);
  const bridge = getNativeBridge();
  const workspaceId = useWorkspacePreference();
  // The core reads the computers (and this one, by its id) while the page shows them, every 15 s.
  const call = useCall();
  // Each time the page opens is a visit: the core checks stale Agent runtimes once per visit.
  const [visit, setVisit] = useState(0);
  useEffect(() => {
    if (enabled) setVisit((count) => count + 1);
  }, [enabled]);
  const { value: shown } = useTopic(
    enabled && visit > 0 && workspaceId !== undefined
      ? {
          topic: "devices",
          prefer: workspaceId,
          local: local.deviceId ?? "",
          visit: String(visit),
        }
      : null
  );
  const devices = shown?.devices ?? [];
  const cloud = shown?.cloud ?? null;
  const loading = enabled && (shown?.loading ?? true);
  const failed = shown?.failed ?? false;
  const checks = shown?.checks ?? {};
  const hasMore = shown?.hasMore ?? false;
  const shownWorkspace = shown?.workspace ?? workspaceId;
  // The devices list names the device that runs each workload.
  const compute = useComputeSettingsController(true, enabled, {
    names: new Map(devices.map((device) => [device.device_id, device.name])),
    localId: local.deviceId,
  });
  // How this device reaches each computer's station now, by the station's id.
  const { value: stationsShown } = useTopic(
    enabled && shownWorkspace !== undefined
      ? { topic: "stations", workspace: shownWorkspace }
      : null
  );
  const viaOf = new Map(
    [
      ...(stationsShown?.stations ?? []),
      ...(stationsShown?.ownComputers ?? []),
    ].flatMap((station) =>
      station.link.state === "online" && station.link.via
        ? [[station.id, station.link.via] as const]
        : []
    )
  );
  const [management, setManagement] = useState<{
    kind: "rename" | "remove";
    id: string;
    name: string;
    commaDevice: boolean;
    /** A still.fail station: removing it is the still.fail plugin's Disconnect. */
    stillfail: boolean;
  }>();
  const [deviceName, setDeviceName] = useState("");
  const [managementPending, setManagementPending] = useState(false);
  // Why the last rename or removal failed: the server's code when it names one, else just that it failed.
  const [managementError, setManagementError] = useState<string | false>(false);
  const [actionError, setActionError] = useState<string>();
  const [pending, setPending] = useState(false);
  const [accessPending, setAccessPending] = useState<readonly string[]>([]);
  const [accessError, setAccessError] = useState(false);
  const [settingUp, setSettingUp] = useState(false);
  /** The device whose page shows in place of the list. */
  const [openDevice, setOpenDevice] = useState<string>();
  const action = useRef<AbortController | undefined>(undefined);
  const recheck = (device: string) =>
    void call("devices.check", { device }).catch(() => undefined);

  useEffect(() => {
    if (!enabled) {
      setManagement(undefined);
      setManagementPending(false);
      setOpenDevice(undefined);
    }
  }, [enabled]);
  // Only a switch to another workspace resets what this page holds.
  const heldWorkspace = useRef(workspaceId);
  useEffect(() => {
    if (heldWorkspace.current === workspaceId) return;
    heldWorkspace.current = workspaceId;
    setOpenDevice(undefined);
    setManagement(undefined);
    setManagementPending(false);
    setManagementError(false);
    setAccessPending([]);
    setPending(false);
  }, [workspaceId]);
  // Coming back to the window reads the computers again.
  useEffect(() => {
    if (!enabled) return undefined;
    const refresh = () => {
      if (document.visibilityState === "visible")
        void call("devices.refresh", {}).catch(() => undefined);
    };
    window.addEventListener("focus", refresh);
    return () => window.removeEventListener("focus", refresh);
  }, [call, enabled]);
  useEffect(() => () => action.current?.abort(), [workspaceId, enabled]);

  const current = devices.find((device) => device.device_id === local.deviceId);
  // This computer's simulators and emulators, for its "View simulators": one read of its station every 5 s
  // (useScreenListing's, shared with any screen tab of it) while this page shows and the mesh is on.
  const localScreens = useScreenListing(
    shownWorkspace,
    current?.station_id && current.status === "connected"
      ? current.device_id
      : undefined,
    enabled && screenViews
  );
  /** A screen of this computer's in a tab beside Home's chat. */
  const showOnHome = (screen: PendingScreen) => {
    requestScreenOnHome(screen);
    overlay.closeSettings();
    void router?.navigate({ to: "/" });
  };
  const changeAccess = async (
    device: ShownDevice | undefined,
    isLocal: boolean,
    access: DeviceAccess
  ) => {
    setAccessError(false);
    // This computer while Comma does not list it connected: its Connector takes Read or Full from this app.
    if (isLocal && device?.status !== "connected") {
      if (access === "off") setAccessError(true);
      else await local.setScope(access === "full" ? "" : "local_file_read");
      return;
    }
    if (!shownWorkspace || !device) return;
    setAccessPending((previous) => [...previous, device.device_id]);
    try {
      await call("devices.setAccess", {
        workspace: shownWorkspace,
        device: device.device_id,
        access,
      });
    } catch {
      setAccessError(true);
    } finally {
      setAccessPending((previous) => previous.filter((id) => id !== device.device_id));
    }
  };

  const manageDevice = async () => {
    if (!shownWorkspace || !management || managementPending) return;
    setManagementPending(true);
    setManagementError(false);
    try {
      if (management.kind === "rename")
        await call("devices.rename", {
          workspace: shownWorkspace,
          device: management.id,
          name: deviceName.trim(),
        });
      else
        await call(management.commaDevice ? "deviceSetup.remove" : "devices.remove", {
          workspace: shownWorkspace,
          device: management.id,
        });
      if (management.kind === "remove") await call("devices.refresh", {});
      setManagement(undefined);
    } catch (reason) {
      const code = (reason as { code?: unknown } | null)?.code;
      setManagementError(typeof code === "string" ? code : "failed");
    } finally {
      setManagementPending(false);
    }
  };
  const openManagement = (kind: "rename" | "remove", device: ShownDevice) => {
    setManagement({
      kind,
      id: device.device_id,
      name: device.name,
      commaDevice: !!device.isCommaDevice,
      stillfail: !!device.isStillfailStation,
    });
    setDeviceName(device.name);
    setManagementError(false);
  };
  /**
   * A still.fail station as the still.fail plugin shows it: its mark, its connection, the models it runs Tasks with
   * (nothing when it reports none), and Disconnect, the same removal as the plugin's. It has no access value and
   * answers no coding-agent check, and it names itself each time it connects.
   */
  const stillfailCard = (device: ShownDevice): DeviceSettingsItem => ({
    id: device.device_id,
    name: device.name,
    mark: <PluginBrandArtwork brand="stillfail" name="Monoid" />,
    badge: m.settings_devices_stillfail_station(),
    detail: m.settings_devices_stillfail_station(),
    metadata: (
      [
        [m.settings_devices_device_id(), device.device_id],
        [
          m.settings_devices_disconnected_at(),
          device.status !== "connected" && device.disconnected_at
            ? new Date(device.disconnected_at * 1000).toLocaleString()
            : undefined,
        ],
      ] as const
    ).flatMap(([label, value]) => (value ? [[label, value] as [string, string]] : [])),
    local: false,
    connected: device.status === "connected",
    status:
      device.status === "connected"
        ? m.settings_devices_online()
        : m.settings_devices_disconnected(),
    agents: Object.entries(device.task_models ?? {})
      .filter(([, models]) => models.length > 0)
      .map(([provider, models]) => ({
        id: `models_${provider}`,
        provider,
        name:
          ({ codex: "Codex", claude: "Claude Code" } as Record<string, string>)[
            provider
          ] ?? provider,
        status: "",
        ready: true,
        models: models.join(", "),
      })),
    emptyAgentsLabel: null,
    manage: [
      {
        id: "disconnect",
        label: m.plugins_station_disconnect(),
        description: m.plugins_station_disconnect_description(),
        destructive: true,
        onAction: () => openManagement("remove", device),
      },
    ],
  });
  // The Cloud VM belongs to the workspace: it can be renamed, not deleted here.
  const card = (
    device: ShownDevice | undefined,
    isLocal: boolean,
    isCloud = false
  ): DeviceSettingsItem => {
    // The computer's one access value; a server from before says only whether it allows operations, and this
    // computer, before Comma lists it, has its Connector's scope.
    const access: DeviceAccess =
      device?.access ??
      (device
        ? device.allows_operations
          ? "full"
          : "read"
        : local.scope === ""
          ? "full"
          : "read");
    const permits = access === "full";
    const connected = isLocal ? local.available : device?.status === "connected";
    // What keeps it from Tasks, if anything.
    const tasksBlocker = (() => {
      const readiness = device?.tasks_readiness;
      if (!readiness || readiness === "offline" || readiness === "ready")
        return undefined;
      // A computer below Full says no Tasks capability, whatever station it runs.
      if (device?.access === "off" || device?.access === "read")
        return m.settings_devices_tasks_needs_access();
      if (readiness === "device_needs_station")
        return m.settings_devices_tasks_needs_station();
      if (readiness === "station_outdated") return m.settings_devices_tasks_outdated();
      return m.settings_devices_tasks_unavailable();
    })();
    const source = (
      {
        comma_dev: "Comma Dev",
        comma_staging: "Comma Staging",
        comma: "Comma",
        connector: "Station",
      } as Record<string, string>
    )[device?.system_info?.client_source ?? ""];
    const path = (() => {
      const via =
        !isLocal && device?.station_id ? viaOf.get(device.station_id) : undefined;
      if (via === "direct") return m.settings_devices_link_direct();
      if (via === "relay") return m.settings_devices_link_relay();
      if (via === "salix") return m.settings_devices_link_salix();
      return undefined;
    })();
    const agents = (device?.device_runtimes ?? [])
      .filter((runtime) => runtime.provider in STATION_RUNTIME_NAMES)
      .map((runtime) => {
        const expired = !runtime.fresh;
        // Installed is what this page says of an agent, as Monoid's station software does: an agent that
        // waits for a sign-in is installed all the same (its account is a profile in Model & API).
        const installed =
          runtime.status === "ready" || runtime.issue === "authentication_required";
        const ready = connected && permits && !failed && !expired && installed;
        function statusLabel() {
          // An offline computer says so once, beside its name; its agents do not each repeat it.
          if (!connected) return "";
          if (!permits || runtime.issue === "permission_required")
            return m.settings_devices_permission_required();
          if (failed) return m.settings_devices_runtime_unknown();
          if (ready) return m.settings_devices_agent_available();
          if (expired && installed) return m.settings_devices_agent_stale();
          if (runtime.status === "stale") return m.settings_devices_agent_stale();
          if (runtime.status === "unavailable")
            return m.settings_devices_agent_unavailable();
          return m.settings_devices_agent_found();
        }
        const name =
          STATION_RUNTIME_NAMES[
            runtime.provider as keyof typeof STATION_RUNTIME_NAMES
          ] ?? runtime.provider;
        return {
          id: runtime.device_runtime_id,
          provider: runtime.provider,
          name,
          status: statusLabel(),
          ready,
          ...(connected && runtime.message && !installed
            ? { note: runtime.message }
            : {}),
          // Only its version, in a line under its name.
          details: runtime.version
            ? [[m.settings_devices_version(), runtime.version] as const]
            : [],
        };
      });
    const connecting = !connected && !device && isLocal;
    const system = device
      ? ((
          { darwin: "macOS", linux: "Linux", windows: "Windows" } as Record<
            string,
            string
          >
        )[device.os ?? ""] ?? device.os)
      : undefined;
    const check = device ? checks[device.device_id] : undefined;
    // What the list row says needs the person: what keeps it from Tasks, or a failed check.
    const attention = !connected
      ? undefined
      : (tasksBlocker ??
        (check === "failed" ? m.settings_devices_check_failed() : undefined));
    return {
      id: device?.device_id ?? "local",
      name: device?.name ?? m.settings_this_device(),
      metadata: device
        ? (
            [
              [m.settings_devices_fact_source(), source],
              [
                m.settings_devices_fact_hostname(),
                device.system_info?.hostname !== device.name
                  ? device.system_info?.hostname
                  : undefined,
              ],
              [m.settings_devices_fact_chip(), device.system_info?.cpu_model],
              [
                m.settings_devices_fact_memory(),
                device.system_info?.memory_total
                  ? `${Math.round(device.system_info.memory_total / 1024 ** 3)} GB`
                  : undefined,
              ],
              [
                m.settings_devices_fact_system(),
                [
                  (
                    { darwin: "macOS", linux: "Linux", windows: "Windows" } as Record<
                      string,
                      string
                    >
                  )[device.os ?? ""] ?? device.os,
                  device.system_info?.os_version,
                ]
                  .filter(Boolean)
                  .join(" "),
              ],
              [m.settings_devices_device_id(), device.device_id],
              [
                m.settings_devices_disconnected_at(),
                !connected && device.disconnected_at
                  ? new Date(device.disconnected_at * 1000).toLocaleString()
                  : undefined,
              ],
            ] as const
          ).flatMap(([label, value]) =>
            value ? [[label, value] as [string, string]] : []
          )
        : undefined,
      local: isLocal,
      cloud: isCloud,
      commaDevice: !!device?.isCommaDevice,
      connected,
      // What it is, in words a person knows; how this app reaches it is one of its folded facts.
      detail: isCloud
        ? [m.compute_location_cloud(), system].filter(Boolean).join(" · ")
        : [isLocal ? m.settings_devices_local_label() : undefined, system]
            .filter(Boolean)
            .join(" · ") || undefined,
      ...(path ? { link: path } : {}),
      ...(attention ? { attention } : {}),
      ...(connected && tasksBlocker ? { notice: tasksBlocker } : {}),
      loading: connecting,
      status: connected
        ? m.settings_devices_online()
        : device && !isLocal
          ? m.settings_devices_disconnected()
          : m.settings_devices_connecting(),
      actions: [
        // The mesh on (useScreenDevicesEnabled): this person's computer's screen, in a tab beside Home's chat. Only where its station says
        // it serves the display (`screen_view`: a Mac's or Windows' station, not Linux's). When an older server leaves it out,
        // the core infers it from the platform (`screenSaid`), and the view may then fail. Not this device's own: it
        // would show itself inside itself (its simulators and phones are in the screen panel's menu).
        ...(!isLocal &&
        device?.station_id &&
        device.screen_view === true &&
        device.status === "connected" &&
        !isCloud &&
        shownWorkspace !== undefined &&
        screenViews
          ? [
              {
                id: "view-screen",
                label: m.remote_screen_view(),
                onAction: () =>
                  showOnHome({
                    workspaceId: shownWorkspace,
                    device: device.device_id,
                    apps: [],
                    target: "display",
                  }),
              },
            ]
          : []),
        // This device's own: its simulators and emulators, where its station has any. The one chosen last of those
        // running shows; where none runs, the tab offers its models to start.
        ...(isLocal &&
        device?.station_id &&
        device.status === "connected" &&
        shownWorkspace !== undefined &&
        screenViews &&
        hasScreenModels(localScreens)
          ? [
              {
                id: "view-simulators",
                label: m.remote_screen_view_simulators(),
                onAction: () => {
                  const running = latestRunningModel(
                    localScreens,
                    shownWorkspace,
                    device.device_id
                  );
                  showOnHome({
                    workspaceId: shownWorkspace,
                    device: device.device_id,
                    apps: [],
                    ...(running ? { screen: running } : { target: "models" as const }),
                  });
                },
              },
            ]
          : []),
      ],
      manage: device
        ? [
            {
              id: "rename",
              label: m.settings_devices_rename(),
              description: m.settings_devices_rename_description(),
              onAction: () => openManagement("rename", device),
            },
            // The Cloud VM belongs to the workspace, and this device stays while it runs Comma.
            ...(!isLocal && !isCloud
              ? [
                  {
                    id: "remove",
                    label: m.settings_devices_remove(),
                    description: m.settings_devices_remove_hint(),
                    destructive: true,
                    onAction: () => openManagement("remove", device),
                  },
                ]
              : []),
          ]
        : [],
      // Checks run by themselves each visit; Check again runs one now, and one running or failed says so.
      runtimeCheck:
        device && !device.isCommaDevice
          ? {
              label:
                check === "pending"
                  ? m.settings_devices_checking()
                  : m.settings_devices_check_again(),
              pending: check === "pending",
              disabled: !connected || !permits,
              error: check === "failed" ? m.settings_devices_check_failed() : undefined,
              onCheck: () => recheck(device.device_id),
            }
          : undefined,
      agents,
      access: {
        level: access,
        disabled:
          (device ? accessPending.includes(device.device_id) : false) ||
          local.pending ||
          managementPending ||
          (isLocal ? !local.available || local.pending : !connected),
        onChange: (level: DeviceAccess) => {
          void changeAccess(device, isLocal, level);
        },
      },
    };
  };
  const items = [
    ...(bridge.platform === "electron" ? [card(current, true)] : []),
    ...devices
      .filter(
        (device) =>
          bridge.platform !== "electron" || device.device_id !== local.deviceId
      )
      .map((device) =>
        device.isStillfailStation ? stillfailCard(device) : card(device, false)
      ),
  ].map((item, _, all) => {
    // Two devices of one name: each row adds a short form of its id, so the person can tell them apart,
    // also where what needs the person takes the line under its name.
    if (
      item.id === "local" ||
      all.filter((other) => other.name === item.name).length < 2
    )
      return item;
    const short = deviceShortId(item.id);
    return {
      ...item,
      detail: [item.detail, short].filter(Boolean).join(" · "),
      ...(item.attention ? { attention: `${short} · ${item.attention}` } : {}),
    };
  });

  const openRouter = async () => {
    if (!registry || !workspaceId) return;
    const controller = new AbortController();
    action.current?.abort();
    action.current = controller;
    const attempt = registry.beginAttempt();
    setPending(true);
    setActionError(undefined);
    try {
      await attempt.run(async (signal) => {
        const combined = AbortSignal.any([signal, controller.signal]);
        const resolved = await resolveWorkspaceChat({
          core: registry.core,
          workspaceId,
          exactWorkspace: true,
          locale,
          session: registry.productLease,
          signal: combined,
        });
        if (resolved.status !== "ready") throw new Error("Router unavailable");
        const lease = attempt.retain(
          resolved.workspaceId,
          resolved.groupId,
          resolved.conversation.id
        );
        await prefillDeviceDraft(
          lease.channel,
          m.settings_devices_router_prompt(),
          combined
        );
        combined.throwIfAborted();
        registry.rememberHomeConversationTarget(
          resolved.workspaceId,
          resolved.groupId,
          resolved.conversation.id,
          resolved.conversation
        );
        overlay.closeSettings();
        if (routerFloating?.enabled) {
          routerFloating.open({ focus: true });
        } else {
          await router?.navigate({ to: "/" });
        }
        uiClock.frame(() => {
          findActiveRouterComposerEditor()?.focus();
        });
      });
    } catch {
      if (!controller.signal.aborted)
        setActionError(m.settings_devices_router_failed());
    } finally {
      attempt.release();
      if (!controller.signal.aborted) setPending(false);
    }
  };

  // A device's page is a step back and forward go through.
  useSettingsSubpage(
    "devices",
    "devices.device",
    openDevice,
    openDevice,
    setOpenDevice
  );

  return {
    id: "devices",
    icon: "devices",
    label: m.settings_devices(),
    // Search still needs one indexable entry for the page; the page itself
    // renders through `content`.
    sections: [
      {
        id: "devices.list",
        title: m.settings_devices(),
        items: [{ id: "devices.list.page", title: m.settings_devices() }],
      },
    ],
    overlay: compute.nodeOverlay ?? compute.workloads.overlay,
    content: (
      <>
        <ComputeSettingsView
          controller={compute}
          renderHome={({ host, workloads, workloadsFooter }) => (
            <DeviceSettings
              title={m.settings_devices()}
              description={m.settings_devices_description()}
              deviceLabel={m.settings_devices_details()}
              connectionLabel={m.settings_devices_fact_connection()}
              manageLabel={m.settings_devices_manage()}
              backLabel={m.settings_devices()}
              openLabel={(name) => m.settings_devices_open({ name })}
              attentionLabel={m.settings_devices_needs_attention()}
              accessLevels={{
                off: {
                  label: m.settings_devices_access_off(),
                  description: m.settings_devices_access_off_description(),
                },
                read: {
                  label: m.settings_devices_access_read(),
                  description: m.settings_devices_access_read_description(),
                },
                full: {
                  label: m.settings_devices_access_full(),
                  description: m.settings_devices_access_full_description(),
                },
              }}
              closeLabel={m.common_close()}
              guidedLabel={m.settings_devices_router_help()}
              agentsLabel={m.settings_devices_agents_label()}
              emptyAgentsLabel={m.settings_devices_agents_empty()}
              emptyLabel={m.settings_devices_empty()}
              accessLabel={m.settings_devices_access()}
              addLabel={m.settings_devices_add()}
              addDisabled={!shownWorkspace}
              addContent={
                shownWorkspace ? (
                  <AddComputerCommand workspace={shownWorkspace} />
                ) : undefined
              }
              addDescription={m.settings_devices_install_description()}
              moreOptionsLabel={m.settings_devices_more_options()}
              addOptions={
                shownWorkspace
                  ? (close) => (
                      <AddComputerOptions
                        workspace={shownWorkspace}
                        onSetUp={() => {
                          close();
                          setSettingUp(true);
                        }}
                      />
                    )
                  : undefined
              }
              guidedDisabled={pending}
              localLabel={m.settings_devices_local_label()}
              loadingLabel={m.common_loading()}
              devices={items.map((item) => ({
                ...item,
                content: item.local ? (
                  <>
                    {local.legacyCliStationId ? (
                      <p className="compute-muted compute-note">
                        {m.settings_devices_legacy_cli_notice()}
                      </p>
                    ) : null}
                    {host}
                    {options?.proactivitySupported && options.localCli ? (
                      <DeviceLocalCliSection localCli={options.localCli} />
                    ) : null}
                  </>
                ) : undefined,
              }))}
              cloud={cloud ? card(cloud, false, true) : undefined}
              notice={
                local.legacyCliStationId
                  ? m.settings_devices_legacy_cli_notice()
                  : undefined
              }
              workloads={workloads}
              workloadsFooter={workloadsFooter}
              openId={openDevice}
              onOpen={setOpenDevice}
              loading={loading}
              hasMore={hasMore}
              {...(actionError
                ? { error: actionError }
                : failed
                  ? { error: m.settings_devices_unavailable() }
                  : local.error || accessError
                    ? { error: m.settings_devices_permission_failed() }
                    : {})}
              // Only where a Router can be asked: no dead button where none can.
              onGuided={
                registry && workspaceId
                  ? () => {
                      void openRouter();
                    }
                  : undefined
              }
              onLoadMore={() => {
                if (hasMore) void call("devices.more", {}).catch(() => undefined);
              }}
            />
          )}
        />
        {settingUp && shownWorkspace && (
          <AddDevice workspace={shownWorkspace} onClose={() => setSettingUp(false)} />
        )}
        {management && (
          <Dialog
            isOpen
            isDismissable={!managementPending}
            showCloseButton={!managementPending}
            title={
              management.kind === "rename"
                ? m.settings_devices_rename()
                : management.stillfail
                  ? m.plugins_station_disconnect_title({ name: management.name })
                  : m.settings_devices_remove()
            }
            description={
              management.kind === "remove"
                ? management.commaDevice
                  ? m.devices_remove_message({ name: management.name })
                  : management.stillfail
                    ? m.plugins_station_disconnect_description()
                    : m.settings_devices_remove_description({ name: management.name })
                : undefined
            }
            {...(management.kind === "rename"
              ? {
                  variant: "input" as const,
                  input: {
                    label: m.settings_devices_name(),
                    value: deviceName,
                    maxLength: 80,
                    autoFocus: true,
                    disabled: managementPending,
                    onChange: (event: React.ChangeEvent<HTMLInputElement>) =>
                      setDeviceName(event.target.value),
                  },
                }
              : {})}
            onOpenChange={(open) => {
              if (!open && !managementPending) setManagement(undefined);
            }}
            actions={[
              {
                label: m.settings_profile_cancel(),
                hierarchy: "secondary-gray",
                disabled: managementPending,
                onPress: () => setManagement(undefined),
              },
              {
                label:
                  management.kind === "rename"
                    ? m.settings_profile_save()
                    : management.stillfail
                      ? m.plugins_station_disconnect()
                      : m.settings_devices_remove(),
                hierarchy: management.kind === "rename" ? "primary" : "destructive",
                disabled:
                  managementPending ||
                  (management.kind === "rename" && !deviceName.trim()),
                onPress: () => {
                  void manageDevice();
                },
              },
            ]}
          >
            {managementError && (
              <p role="alert" className="text-sm text-error-primary">
                {managementError === "device_stop_unconfirmed"
                  ? m.settings_devices_remove_stop_unconfirmed()
                  : m.settings_devices_manage_failed()}
              </p>
            )}
          </Dialog>
        )}
      </>
    ),
  };
}
