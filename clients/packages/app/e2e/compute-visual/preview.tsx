import { createRoot } from "react-dom/client";
import { CommaI18nProvider } from "@comma/i18n/react";
import {
  getNativeBridge,
  type ComputeNodeState,
  type HostMaintenanceState,
  type LocalStationAccounts,
  type LocalStationRuntimeAccounts,
} from "@comma/native-bridge";
import { SettingsPage, createSettingsRegistry } from "@comma/ui/components/settings";
import { useDeviceSettingsCategory } from "../../src/components/devices/useDeviceSettingsCategory";
import {
  createRouter,
  createRootRoute,
  createMemoryHistory,
  RouterProvider,
} from "@tanstack/react-router";
import { CoreClient, CoreProvider } from "@comma/core-client";
import type { ComputeWorkload as CommaComputeWorkload } from "@comma/core/contract";
import "@comma/ui/styles.css";
import "../../src/styles.css";

// Browser-only fixture. Production entry points do not import it or set this bridge.
const params = new URLSearchParams(location.search);
if (params.get("theme") === "dark") {
  document.documentElement.classList.add("dark");
  document.documentElement.dataset.theme = "Dark mode";
}
const scene = params.get("scene") ?? "ready";
const workspace = "workspace-visual";
const listeners = new Set<(state: ComputeNodeState) => void>();
let state: ComputeNodeState = {
  status: "ready",
  desiredEnabled: true,
  confirmationId: "visual-session",
  bindingWorkspaceId: workspace,
  bindingRegistrationId: "visual-host",
  bindingRevision: 1,
  revision: 1,
  eligibility: { eligible: true },
  observationFresh: true,
  observedAt: "2026-10-05T13:00:00Z",
  observed: {
    connector: "ready",
    host: "ready",
    readability: "readable",
    salix: "ready",
  },
  facets: {
    admission: "accepting",
    connection: "connected",
    installationHealth: "healthy",
    runtimeReadiness: "ready",
    workActivity: "idle",
  },
};
if (scene === "new")
  state = {
    ...state,
    status: "not_set",
    desiredEnabled: false,
    bindingWorkspaceId: undefined,
    bindingRegistrationId: undefined,
    facets: { ...state.facets, connection: "disconnected" },
  };
if (scene === "paused-error")
  state = {
    ...state,
    status: "action_required",
    desiredEnabled: true,
    problem: "continuation_paused",
    primaryAction: "continue",
    currentRequest: { requestId: "setup-visual", kind: "configure" },
    observationFresh: true,
    facets: {
      ...state.facets,
      admission: "closed",
      connection: "disconnected",
      runtimeReadiness: "unavailable",
    },
  };
if (scene === "offline")
  state = {
    ...state,
    status: "action_required",
    problem: "connection_failed",
    primaryAction: "check_status",
    observationFresh: false,
    facets: { ...state.facets, connection: "disconnected" },
  };
if (scene === "lost-intent")
  state = {
    ...state,
    status: "action_required",
    bindingWorkspaceId: undefined,
    bindingRegistrationId: undefined,
    problem: "authorization_attention",
    primaryAction: "recover",
    observationFresh: false,
  };
if (scene === "setup")
  state = {
    ...state,
    status: "processing",
    observationFresh: false,
    currentRequest: { requestId: "setup-visual", kind: "configure" },
    operation: {
      requestId: "setup-visual",
      kind: "configure",
      outcome: "pending",
    },
    facets: { ...state.facets, connection: "connecting" },
  };
// The person uninstalled Agent VMM (preserving or clearing data). Main keeps the node's saved setup.
if (scene === "host-uninstalled" || scene === "maintenance-data-cleared")
  state = {
    ...state,
    status: "action_required",
    problem: "host_uninstalled",
    primaryAction: "update_host",
    currentRequest: { requestId: "setup-visual", kind: "configure" },
    observed: { ...state.observed, connector: "absent", host: "absent" },
    facets: {
      ...state.facets,
      admission: "closed",
      connection: "disconnected",
      installationHealth: "absent",
      runtimeReadiness: "unavailable",
    },
  };
let host: HostMaintenanceState = {
  installation: "installed",
  installedReleaseId: "agent-vmm-installed",
  selectedReleaseId: "agent-vmm-selected",
  updateAvailable: true,
};
if (scene === "maintenance-failed")
  host = {
    ...host,
    operation: {
      requestId: "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa",
      action: "reinstall",
      dataPolicy: "preserve",
      phase: "installing",
      outcome: "failed",
      problem: "Download interrupted. Local files have been kept.",
    },
  };
if (scene === "maintenance-refused")
  host = {
    ...host,
    operation: {
      requestId: "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa",
      action: "reinstall",
      dataPolicy: "preserve",
      phase: "failed",
      outcome: "failed",
      failedPhase: "preparing",
      failureCode: "target_older_than_data",
    },
  };
if (scene === "maintenance-data-cleared")
  host = {
    installation: "not_installed",
    selectedReleaseId: "agent-vmm-selected",
    updateAvailable: false,
    operation: {
      requestId: "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa",
      action: "uninstall",
      dataPolicy: "reset",
      phase: "completed",
      outcome: "succeeded",
    },
  };
if (scene === "host-uninstalled")
  host = {
    installation: "not_installed",
    selectedReleaseId: "agent-vmm-selected",
    updateAvailable: false,
    operation: {
      requestId: "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa",
      action: "uninstall",
      dataPolicy: "preserve",
      phase: "completed",
      outcome: "succeeded",
    },
  };
if (scene === "maintenance-active")
  host = {
    ...host,
    operation: {
      requestId: "bbbbbbbb-bbbb-4bbb-abbb-bbbbbbbbbbbb",
      action: "reinstall",
      dataPolicy: "preserve",
      phase: "installing",
      outcome: "pending",
    },
  };
const publish = () => {
  state = { ...state, revision: state.revision + 1 };
  listeners.forEach((fn) => fn(state));
  return state;
};
// This Mac's agents (the station's local admin interface): Codex on this Mac's login; Claude Code chose it but is
// not signed in, and signs in once the person comes back from the browser.
const localLogin = (loggedIn: boolean) => ({
  installed: true,
  loggedIn,
  email: loggedIn ? "dev@example.com" : null,
  usable: loggedIn,
  signIn: null,
});
const runtimes: Record<"codex" | "claude", LocalStationRuntimeAccounts> = {
  codex: {
    source: "local",
    chosen: true,
    workspaceAvailable: true,
    workspaceAccounts: [{ name: "Team Codex" }],
    local: localLogin(true),
    endpoint: null,
  },
  claude: {
    source: "local",
    chosen: true,
    workspaceAvailable: false,
    workspaceAccounts: [],
    local: localLogin(false),
    endpoint: null,
  },
};
const localAccounts = (): LocalStationAccounts => ({
  workspaces: [
    { workspaceId: workspace, name: "Visual", runtimes: structuredClone(runtimes) },
  ],
});
const bridge = getNativeBridge();
Object.defineProperty(globalThis, "commaNative", {
  value: {
    ...bridge,
    platform: scene === "browser" ? "web" : "electron",
    localStation: {
      ...bridge.localStation,
      accounts: async () => {
        if (runtimes.claude.local?.signIn?.state === "running")
          runtimes.claude.local = localLogin(true);
        return localAccounts();
      },
      setAccountSource: async ({
        runtime,
        source,
        endpoint,
      }: {
        runtime: "codex" | "claude";
        source: "none" | "local" | "endpoint" | "workspace";
        endpoint?: string;
      }) => {
        runtimes[runtime] = {
          ...runtimes[runtime],
          source,
          chosen: true,
          local: source === "local" ? localLogin(runtime === "codex") : null,
          // A model server on this Mac: the station lists its models.
          ...(endpoint
            ? {
                endpoint: {
                  address: endpoint,
                  keyed: false,
                  state: "ok",
                  detail: "3 models",
                  models: ["qwen3:8b", "gemma3:12b", "gpt-oss:20b"],
                },
              }
            : {}),
        };
        return localAccounts();
      },
      signIn: async ({ runtime }: { runtime: "codex" | "claude" }) => {
        runtimes[runtime].local = {
          ...localLogin(false),
          signIn: { state: "running", url: null, error: null },
        };
        return localAccounts();
      },
      stopSignIn: async ({ runtime }: { runtime: "codex" | "claude" }) => {
        runtimes[runtime].local = localLogin(false);
        return localAccounts();
      },
    },
    connectorRuntime: {
      ...bridge.connectorRuntime,
      scope: async () => ({
        workspaceId: workspace,
        available: true,
        scope: "",
        deviceId: "device-visual",
      }),
      state: {
        get: async () => ({
          revision: 1,
          scopes: [
            {
              workspaceId: workspace,
              available: true,
              scope: "",
              deviceId: "device-visual",
            },
          ],
        }),
        snapshot: () => undefined,
        subscribe: (listener: (s: unknown) => void) => {
          listener({
            revision: 1,
            scopes: [
              {
                workspaceId: workspace,
                available: true,
                scope: "",
                deviceId: "device-visual",
              },
            ],
          });
          return () => {};
        },
      },
    },
    computeNode: {
      ...bridge.computeNode,
      state: {
        get: async () => state,
        snapshot: () => state,
        subscribe: (listener: (s: ComputeNodeState) => void) => {
          listeners.add(listener);
          listener(state);
          return () => listeners.delete(listener);
        },
      },
      refresh: async () => {
        document.documentElement.dataset.refreshCount = String(
          Number(document.documentElement.dataset.refreshCount || 0) + 1
        );
        return state;
      },
      configure: async () => {
        document.documentElement.dataset.configureCount = String(
          Number(document.documentElement.dataset.configureCount || 0) + 1
        );
        state = {
          ...state,
          status: "processing",
          currentRequest: { requestId: "enable-visual", kind: "configure" },
          operation: {
            requestId: "enable-visual",
            kind: "configure",
            outcome: "pending",
          },
        };
        return publish();
      },
      drain: async () => {
        state = { ...state, status: "stopped", desiredEnabled: false };
        return publish();
      },
      recoveryCandidates: async () => ({
        confirmationId: "visual-session",
        candidates: ["Studio Mac", "Travel Mac"].map((machine, index) => ({
          key: `visual-host-${index}`,
          label: machine,
          machine,
          workspaceId: workspace,
          endpoint: "https://salix.example.test",
        })),
      }),
      hostMaintenanceState: async () => host,
      maintainHost: async (input: {
        action: "update" | "reinstall" | "uninstall";
        dataPolicy: "preserve" | "reset";
      }) => {
        host = {
          ...host,
          operation: {
            ...input,
            requestId: crypto.randomUUID(),
            phase: "installing",
            outcome: "pending",
          },
        };
        return host;
      },
      resumeHostMaintenance: async () => host,
      localOverview: async () =>
        scene === "host-uninstalled"
          ? {
              // Main reads nothing without a Host but still knows its own unfinished deletion.
              availability: "unavailable" as const,
              environments: [],
              disposal: {
                outcome: "unknown" as const,
                requestId: "00000000-0000-4000-8000-000000000099",
              },
            }
          : {
              availability: "available",
              ...(scene === "local-delete-unknown"
                ? {
                    disposal: {
                      outcome: "unknown",
                      requestId: "00000000-0000-4000-8000-000000000099",
                    },
                  }
                : {}),
              collectedAt: "2026-10-05T13:00:00Z",
              disk: {
                usedBytes: "9019431321",
                capacityBytes: "68719476736",
                importReservationBytes: "0",
                ...(scene === "disk-unknown"
                  ? {}
                  : {
                      imageRuntimeBytes: "6442450944",
                      buildCacheBytes: "2575931801",
                      privateBytes: "1048576",
                      otherBytes: "0",
                      breakdownSampledAt:
                        scene === "disk-stale"
                          ? "2026-10-05T12:59:00Z"
                          : "2026-10-05T13:00:00Z",
                    }),
              },
              environments: [
                {
                  key: "local-visual",
                  label: "local001",
                  origin: "local",
                  state: "observed_active",
                  privateDiskBytes: "65536",
                  sampledAt: "2026-10-05T13:00:00Z",
                  canReadWorkloads: false,
                  canOperate: false,
                  canDisposeLocal: true,
                },
                {
                  key: "local-other",
                  label: "remote02",
                  disposalScope: { key: "local-other", label: "other123" },
                  origin: "remote",
                  state: "unknown",
                  privateDiskBytes: "983040",
                  sampledAt: "2026-10-05T13:00:00Z",
                  canReadWorkloads: false,
                  canOperate: false,
                  canDisposeLocal: true,
                },
              ],
            },
      localWorkloads: async () => ({
        workloads: [{ label: "Default Shell", state: "ready" }],
      }),
    },
  },
});
const policy = {
  image: "shell.default",
  command: ["sh"],
  egress_mode: "deny_all",
  resources: { pid_max: 512, writable_quota_bytes: 2147483648 },
};
let deletionUncertain = true;
const observationPaused = scene === "observation-paused";
let rows: CommaComputeWorkload[] = [
  {
    id: "workload-default",
    name:
      scene === "long-names"
        ? "A very long Shell name 工作负载名称需要完整可读 with useful identifying details"
        : "Default Shell",
    environment_id: "environment-visual",
    kind: ["maintenance-active", "observation-paused", "long-names"].includes(scene)
      ? "external_worker"
      : "shell",
    observed_state: "ready",
    desired_state: "ready",
    phase:
      scene === "preparing" ||
      scene === "missing-policy" ||
      scene === "observation-paused"
        ? "starting"
        : [
              "shell-failed",
              "recovery",
              "readonly",
              "delete-refused",
              "unknown-location",
            ].includes(scene)
          ? "action_required"
          : scene === "offline"
            ? "waiting_connection"
            : "ready",
    revision: 1,
    generation: 1,
    location: {
      provider: "agent_vmm",
      ...(scene === "unknown-location" ? {} : { device_id: "device-visual" }),
    },
    actions: {
      rename: scene !== "readonly",
      delete: scene !== "readonly",
      retry: scene === "shell-failed",
    },
    runtime_policy:
      scene === "missing-policy"
        ? undefined
        : scene === "preparing"
          ? { ...policy, egress_mode: "public_internet" }
          : policy,
  },
  {
    id: "workload-service",
    name: "Weekly report",
    environment_id: "environment-visual",
    kind: "service",
    observed_state: "ready",
    phase: scene === "recovery" ? "action_required" : "ready",
    revision: 1,
    generation: 1,
    location: {
      provider: "agent_vmm",
      ...(scene === "unknown-location" ? {} : { device_id: "device-visual" }),
    },
    actions: { rename: false, delete: false },
    uses: [{ kind: "service", id: "service-report", label: "Weekly report service" }],
    runtime_policy: policy,
  },
];
if (scene === "cloud-retired")
  rows[0] = {
    ...rows[0]!,
    deletion: {
      phase: "waiting_connection",
      request_id: "retired-original",
    },
  };
if (scene === "deletion-offline")
  rows[0] = {
    ...rows[0]!,
    phase: "waiting_connection",
    desired_state: "draining",
    deletion: {
      phase: "cleaning",
      request_id: "original-delete",
      error: "original_device_offline",
    },
    actions: { rename: true, delete: false, retry: false },
  };
// Without a Host its connector is gone: the server reports this device's Workloads as waiting for the connection.
if (scene === "host-uninstalled")
  rows = rows.map((row) => ({ ...row, phase: "waiting_connection" }));
if (["new", "setup"].includes(scene)) rows = [];
const projection = () => ({
  workspace_name: "Default workspace",
  can_manage: scene !== "readonly",
  environments: [
    {
      id: "environment-visual",
      desired_state: state.desiredEnabled ? "ready" : "stopped",
      observed_state: "ready",
      can_create: !["new", "offline", "readonly", "host-uninstalled"].includes(scene),
      create_unavailable_reason:
        scene === "new" ? "node_not_enabled" : "node_unavailable",
    },
  ],
  workloads: rows.filter(
    (row) => row.phase !== "cloud_retired" && row.phase !== "deleted"
  ),
});
// What the core would answer: Compute from `rows`, and its calls change them.
const workloadCalls: Record<
  string,
  (p: Record<string, unknown>) => CommaComputeWorkload
> = {
  "compute.retry": (p) => {
    document.documentElement.dataset.retryRequest = JSON.stringify(p);
    rows = rows.map((row) =>
      row.id === p.id
        ? {
            ...row,
            phase: "ready",
            revision: row.revision! + 1,
            actions: {
              rename: row.actions?.rename ?? false,
              delete: row.actions?.delete ?? false,
              retry: false,
            },
          }
        : row
    );
    return rows.find((row) => row.id === p.id)!;
  },
  "compute.workload": (p) => {
    // The detail was opened while listed. Its next owner observation retires it.
    if (scene === "cloud-retired")
      rows = rows.map((row) =>
        row.id === p.id
          ? {
              ...row,
              phase: "cloud_retired",
              desired_state: "stopped",
              revision: row.revision! + 1,
              deletion: { phase: "cloud_retired", request_id: "retired-original" },
              actions: { rename: true, delete: false, retry: false },
            }
          : row
      );
    return rows.find((row) => row.id === p.id)!;
  },
  "compute.create": (p) => {
    const row = {
      ...rows[0],
      id: "created-shell",
      name: p.name,
      environment_id: "environment-visual",
      kind: "shell",
      observed_state: "pending",
      phase: "starting",
      revision: 1,
      generation: 1,
    } as CommaComputeWorkload;
    rows.push(row);
    return row;
  },
  "compute.rename": (p) => {
    rows = rows.map((row) =>
      row.id === p.id
        ? { ...row, name: String(p.name), revision: row.revision! + 1 }
        : row
    );
    return rows.find((row) => row.id === p.id)!;
  },
  "compute.delete": (p) => {
    deletionUncertain = false;
    rows = rows.map((row) =>
      row.id === p.id
        ? {
            ...row,
            deletion: {
              phase: "waiting_connection",
              request_id: String(p.request ?? "delete-visual"),
            },
            actions: { rename: true, delete: false, retry: false },
            revision: row.revision! + 1,
          }
        : row
    );
    return rows.find((row) => row.id === p.id)!;
  },
};
const computeSubscribers = new Set<number>();
let deliver: ((data: unknown) => void) | undefined;
const sendCompute = () => {
  for (const id of computeSubscribers)
    deliver?.({
      id,
      value: {
        workspace,
        projection: scene === "paused-error" ? null : projection(),
        error: scene === "paused-error",
        observationPaused,
        creation: null,
        accepted: null,
        deletion:
          deletionUncertain &&
          ["delete-unknown", "delete-query-only", "delete-owner-unreadable"].includes(
            scene
          )
            ? {
                workloadId: rows[0]!.id,
                requestId: "delete-original",
                ...(scene === "delete-query-only"
                  ? {}
                  : { generation: rows[0]!.generation }),
                uncertain: true,
                canContinue: scene === "delete-unknown",
                workload: rows[0],
              }
            : null,
      },
    });
};
const core = new CoreClient(
  (onMessage) => {
    deliver = (data) => queueMicrotask(() => onMessage(structuredClone(data)));
    return {
      post(raw) {
        const message = raw as {
          id: number;
          call?: string;
          params?: Record<string, unknown>;
          subscribe?: { topic: string };
          unsubscribe?: boolean;
        };
        if (message.subscribe?.topic === "compute") {
          computeSubscribers.add(message.id);
          sendCompute();
        } else if (message.subscribe?.topic === "workspace") {
          deliver?.({
            id: message.id,
            // The workspace the user selected: its Connector runs.
            value: {
              status: "ready",
              workspace: {
                id: workspace,
                groupId: "group-visual",
                name: "Default workspace",
              },
              selected: true,
            },
          });
        } else if (message.subscribe?.topic === "devices") {
          deliver?.({
            id: message.id,
            value: {
              workspace,
              loading: false,
              failed: scene === "paused-error",
              hasMore: false,
              checks: {},
              cloud: null,
              devices:
                scene === "paused-error"
                  ? []
                  : [
                      {
                        device_id: "device-visual",
                        name: "Studio Mac",
                        status: "connected",
                        allows_operations: true,
                        os: "darwin",
                        system_info: {
                          cpu_model: "Apple M5 Max",
                          memory_total: 137438953472,
                          client_source: "comma_staging",
                        },
                        device_runtimes: [
                          {
                            device_runtime_id: "codex-visual",
                            provider: "codex",
                            status: "ready",
                            fresh: true,
                            version: "1.0",
                            auth: { mode: "chatgpt" },
                          },
                        ],
                      },
                    ],
            },
          });
        } else if (message.unsubscribe) computeSubscribers.delete(message.id);
        else if (message.call) {
          if (scene === "delete-refused" && message.call === "compute.delete") {
            deliver?.({
              id: message.id,
              error: {
                code: "shared_allocation",
                message: "This workload shares an allocation.",
              },
            });
            return;
          }
          const run = workloadCalls[message.call];
          const ok = run ? run(message.params ?? {}) : null;
          deliver?.({ id: message.id, ok });
          sendCompute();
        }
      },
      close() {
        deliver = undefined;
      },
    };
  },
  { schedule: () => undefined }
);
function Preview() {
  const category = useDeviceSettingsCategory(true);
  return (
    <SettingsPage
      activeCategoryId="devices"
      registry={createSettingsRegistry({
        groups: [{ id: "settings", label: "Settings", categories: [category] }],
      })}
      searchAriaLabel="Search"
      searchPlaceholder="Search settings"
    />
  );
}
const router = createRouter({
  routeTree: createRootRoute({ component: Preview }),
  history: createMemoryHistory({ initialEntries: ["/"] }),
});
createRoot(document.getElementById("root")!).render(
  <CommaI18nProvider locale={params.get("locale") === "en" ? "en" : "zh-CN"}>
    <CoreProvider client={core}>
      <div style={{ height: "100vh", maxWidth: 1100, margin: "auto" }}>
        <RouterProvider router={router} />
      </div>
    </CoreProvider>
  </CommaI18nProvider>
);
