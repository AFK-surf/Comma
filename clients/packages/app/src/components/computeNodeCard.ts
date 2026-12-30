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
  errorReason?: string | undefined;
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
  if (state.status === "ready") {
    return {
      status: "ready",
      usedBytes: state.usedBytes ?? 0,
      action: {
        id: "clear_cache",
        label: m.compute_sandbox_clear_cache(),
        hierarchy: "secondary-gray",
      },
      secondaryAction: {
        id: "disable",
        label: m.compute_sandbox_disable(),
        hierarchy: "secondary-gray",
      },
    };
  }
  return {
    status: "error",
    errorReason: state.errorReason ?? m.compute_sandbox_start_failed(),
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
