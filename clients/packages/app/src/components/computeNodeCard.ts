import type { ComputeNodeState, ComputeNodeStatus } from "@comma/native-bridge";
import type { useCommaMessages } from "@comma/i18n/react";

type Messages = ReturnType<typeof useCommaMessages>;

export type ComputeCardActionId = "enable" | "disable" | "clear_cache" | "retry";

export interface ComputeCardAction {
  id: ComputeCardActionId;
  label: string;
  hierarchy: "primary" | "secondary-gray";
}

export interface ComputeCard {
  status: ComputeNodeStatus;
  downloadPercent?: number | undefined;
  usedBytes?: number | undefined;
  errorMessage?: string | undefined;
  details?: {
    vm: string;
    process?: string | undefined;
    quota?: string | undefined;
    images?: string | undefined;
    diskUsage?: string | undefined;
    diskBreakdown?: string | undefined;
    hasCache: boolean;
    errorReason?: string | undefined;
  };
  action?: ComputeCardAction | undefined;
  secondaryAction?: ComputeCardAction | undefined;
}

export function formatSandboxBytes(bytes: number | undefined): string {
  if (!bytes || !Number.isFinite(bytes) || bytes <= 0) return "0 B";
  const kb = 1000;
  const mb = 1000 * 1000;
  const gb = 1000 * 1000 * 1000;
  if (bytes >= gb) {
    const rounded = Math.round((bytes / gb) * 10) / 10;
    return `${rounded} GB`;
  }
  if (bytes >= mb) {
    const rounded = Math.round((bytes / mb) * 10) / 10;
    return `${rounded} MB`;
  }
  if (bytes >= kb) {
    return `${Math.round(bytes / kb)} KB`;
  }
  return `${Math.round(bytes)} B`;
}

function sandboxErrorMessage(code: ComputeNodeState["errorCode"], m: Messages): string {
  switch (code) {
    case "download_failed":
      return m.compute_sandbox_download_failed();
    case "prepare_failed":
      return m.compute_sandbox_prepare_failed();
    case "stopped_unexpectedly":
      return m.compute_sandbox_stopped_unexpectedly();
    default:
      return m.compute_sandbox_start_failed();
  }
}

export function computeNodeCard(
  state: ComputeNodeState | null | undefined,
  m: Messages
): ComputeCard {
  if (!state || state.status === "disabled") {
    return {
      status: "disabled",
      action: {
        id: "enable",
        label: m.compute_sandbox_enable(),
        hierarchy: "primary",
      },
    };
  }
  if (state.status === "preparing") {
    return {
      status: "preparing",
      downloadPercent: Math.max(0, Math.min(100, state.downloadPercent ?? 0)),
    };
  }
  if (state.status === "migrating") {
    return {
      status: "migrating",
    };
  }
  const count = state.runningSandboxes ?? 0;
  const hasBreakdown =
    state.usedBytes !== undefined &&
    state.runtimeBytes !== undefined &&
    state.stateBytes !== undefined &&
    state.cacheBytes !== undefined;
  const details: NonNullable<ComputeCard["details"]> = {
    vm:
      count === 0
        ? m.compute_sandbox_vm_standby()
        : count === 1
          ? m.compute_sandbox_vm_single()
          : m.compute_sandbox_vm_running({ count: String(count) }),
    process: state.carrierPid
      ? m.compute_sandbox_carrier_pid({ pid: String(state.carrierPid) })
      : undefined,
    quota:
      state.cpus && state.memoryBytes
        ? m.compute_sandbox_quota_value({
            cpus: String(state.cpus),
            memory: String(state.memoryBytes / 1024 ** 3),
          })
        : undefined,
    images:
      state.cpus && state.cpus > 0 && state.imageCount !== undefined
        ? String(state.imageCount)
        : undefined,
    diskUsage:
      state.usedBytes !== undefined
        ? m.compute_sandbox_disk_usage({
            used: formatSandboxBytes(state.usedBytes),
          })
        : undefined,
    diskBreakdown: hasBreakdown
      ? m.compute_sandbox_disk_breakdown({
          runtime: formatSandboxBytes(state.runtimeBytes),
          state: formatSandboxBytes(state.stateBytes),
          cache: formatSandboxBytes(state.cacheBytes),
        })
      : undefined,
    hasCache: (state.cacheBytes ?? 0) > 0,
    errorReason: state.status === "error" ? state.errorReason : undefined,
  };
  if (state.status === "ready") {
    return {
      status: "ready",
      usedBytes: state.usedBytes ?? 0,
      details,
      action: {
        id: "disable",
        label: m.compute_sandbox_disable(),
        hierarchy: "secondary-gray",
      },
    };
  }
  return {
    status: "error",
    errorMessage: sandboxErrorMessage(state.errorCode, m),
    details,
    action: {
      id: "retry",
      label: m.compute_sandbox_retry(),
      hierarchy: "secondary-gray",
    },
    secondaryAction: {
      id: "disable",
      label: m.compute_sandbox_disable(),
      hierarchy: "secondary-gray",
    },
  };
}
