import {
  getNativeBridge,
  type ComputeNodeConfigureInput,
  type ComputeNodeState,
} from "@comma/native-bridge";
import { useCommaMessages } from "@comma/i18n/react";
import { useCallback, useEffect, useRef, useState } from "react";

export function useComputeNode() {
  const m = useCommaMessages();
  const bridge = getNativeBridge();
  const available = Boolean(bridge?.computeNode && bridge.platform !== "web");
  const [state, setState] = useState<ComputeNodeState | null>(null);
  const [loading, setLoading] = useState(available);
  const [pending, setPending] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const active = useRef(true);
  const latestRevision = useRef(0);
  const pendingRef = useRef(false);
  const pendingCount = useRef(0);
  const mRef = useRef(m);
  mRef.current = m;

  const apply = useCallback((next: ComputeNodeState) => {
    if (!active.current) return;
    if (next.revision < latestRevision.current) return;
    latestRevision.current = next.revision;
    setState(next);
  }, []);

  useEffect(() => {
    active.current = true;
    return () => {
      active.current = false;
    };
  }, []);

  useEffect(() => {
    if (!available || !bridge) {
      setLoading(false);
      return;
    }
    return bridge.computeNode.state.subscribe((next) => {
      if (!active.current) return;
      apply(next);
      setLoading(false);
      setError(null);
    });
  }, [available, bridge, apply]);

  useEffect(() => {
    if (!available || !bridge) {
      setLoading(false);
      return;
    }
    let cancelled = false;
    setLoading(true);
    void bridge.computeNode.state
      .get()
      .then((next) => {
        if (cancelled || !active.current) return;
        apply(next);
        setLoading(false);
        setError(null);
      })
      .catch(() => {
        if (cancelled || !active.current) return;
        setError(mRef.current.compute_action_failed());
        setLoading(false);
      });
    return () => {
      cancelled = true;
    };
  }, [available, bridge, apply]);

  const run = useCallback(
    async (action: () => Promise<ComputeNodeState | void>) => {
      if (!available || !bridge || pendingRef.current) return;
      pendingCount.current += 1;
      pendingRef.current = true;
      setPending(true);
      setError(null);
      try {
        const next = await action();
        if (next) apply(next);
      } catch {
        if (active.current) setError(mRef.current.compute_action_failed());
      } finally {
        pendingCount.current -= 1;
        if (pendingCount.current === 0) {
          pendingRef.current = false;
          if (active.current) setPending(false);
        }
      }
    },
    [available, bridge, apply]
  );

  const configure = useCallback(
    (input: ComputeNodeConfigureInput) =>
      run(() => bridge!.computeNode.configure(input)),
    [bridge, run]
  );
  const refresh = useCallback(
    () => run(() => bridge!.computeNode.refresh()),
    [bridge, run]
  );
  const openLogs = useCallback(
    () => run(() => bridge!.computeNode.openLogs()),
    [bridge, run]
  );
  const clearCache = useCallback(
    () => run(() => bridge!.computeNode.clearCache()),
    [bridge, run]
  );
  const retry = useCallback(
    () => run(() => bridge!.computeNode.retry()),
    [bridge, run]
  );

  return {
    available,
    state,
    loading,
    pending,
    error,
    configure,
    refresh,
    openLogs,
    clearCache,
    retry,
  };
}
