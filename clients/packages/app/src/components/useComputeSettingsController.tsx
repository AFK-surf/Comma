import { useEffect, useRef } from "react";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { useActiveWorkspaceId } from "./activeWorkspace";
import { useComputeNode } from "./useComputeNode";
import { computeNodeCard, type ComputeCardActionId } from "./computeNodeCard";
import {
  useComputeWorkloadsSection,
  type ComputeWorkloadDevices,
} from "./useComputeWorkloadsSection";

export function useComputeSettingsController(
  hasCloud: boolean,
  visible: boolean,
  devices?: ComputeWorkloadDevices
) {
  const m = useCommaMessages();
  const node = useComputeNode();
  const workspaceId = useActiveWorkspaceId();
  const workloads = useComputeWorkloadsSection(
    hasCloud,
    visible && hasCloud,
    undefined,
    devices
  );
  const refreshWorkloads = workloads.refresh;
  const refreshRef = useRef(node.refresh);
  refreshRef.current = node.refresh;

  useEffect(() => {
    if (!visible || !hasCloud || !node.available || document.hidden) return;
    void refreshRef.current();
  }, [visible, node.available, hasCloud]);

  const state = node.state;
  const statusKey = state?.status;
  const previousStatus = useRef(statusKey);
  useEffect(() => {
    const changed = previousStatus.current !== statusKey;
    previousStatus.current = statusKey;
    if (changed && visible && hasCloud && !document.hidden) refreshWorkloads();
  }, [statusKey, visible, hasCloud, refreshWorkloads]);

  useEffect(() => {
    if (!visible || !hasCloud) return undefined;
    let lastFocusRefreshAt = 0;
    const onFocus = () => {
      if (document.visibilityState !== "visible") return;
      const now = uiClock.now();
      if (now - lastFocusRefreshAt < 2_000) return;
      lastFocusRefreshAt = now;
      if (node.available) void refreshRef.current();
      refreshWorkloads();
    };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [visible, hasCloud, node.available, refreshWorkloads]);

  const eligible = node.available && state?.eligible !== false;
  const card = computeNodeCard(state, m);

  const run = (action: ComputeCardActionId) => {
    if (action === "enable") {
      void node.configure({ desiredEnabled: true });
      return;
    }
    if (action === "disable") {
      void node.configure({ desiredEnabled: false });
      return;
    }
    if (action === "clear_cache") {
      void node.clearCache();
      return;
    }
    if (action === "retry") {
      void node.retry();
    }
  };

  return {
    node,
    state,
    card,
    eligible,
    busy: node.pending,
    workloads,
    workspaceId,
    run,
    canRun: () => !node.pending && !node.loading && eligible,
    nodeOverlay: undefined,
  };
}
