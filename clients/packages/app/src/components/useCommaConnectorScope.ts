import {
  getNativeBridge,
  type ConnectorRuntimeScopeSnapshot,
  type ConnectorScope,
  type ConnectorScopeState,
} from "@comma/native-bridge";
import { useCallback, useEffect, useRef, useState } from "react";
import { useActiveWorkspace } from "./activeWorkspace";

export function CommaConnectorRuntimeOwner() {
  useCommaConnectorScope(true);
  return null;
}

interface ScopedConnectorSnapshot {
  workspaceId: string;
  state: ConnectorScopeState | null;
  legacyCliStationId: string | undefined;
  ready: boolean;
  error: string | undefined;
}

/**
 * Read-only subscription to Main's Connector runtime snapshot (`connectorRuntime.state.subscribe`)
 * without triggering `connectorRuntime.scope` (so callers like the New Task dialog observe the local
 * `deviceId` and `legacyCliStationId` without spawning or evicting workspace Connector instances).
 */
export function useCommaConnectorState(
  enabled: boolean,
  workspaceId: string | undefined
) {
  const bridge = getNativeBridge();
  const nativeAvailable = bridge.platform === "electron";
  const [scoped, setScoped] = useState<ScopedConnectorSnapshot | null>(null);
  const revisionRef = useRef(-1);
  const subscriptionRef = useRef(0);

  useEffect(() => {
    const subscription = ++subscriptionRef.current;
    revisionRef.current = -1;
    if (!enabled || !nativeAvailable || !workspaceId) {
      setScoped(null);
      return undefined;
    }

    let cancelled = false;
    const accept = (snapshot: ConnectorRuntimeScopeSnapshot) => {
      if (cancelled || subscriptionRef.current !== subscription) return;
      if (snapshot.revision < revisionRef.current) return;
      revisionRef.current = snapshot.revision;
      const next =
        snapshot.scopes.find((candidate) => candidate.workspaceId === workspaceId) ??
        null;
      setScoped({
        workspaceId,
        state: next,
        legacyCliStationId: snapshot.legacyCliStationId,
        ready: true,
        error: undefined,
      });
    };
    const unsubscribe = bridge.connectorRuntime.state.subscribe(accept);
    return () => {
      cancelled = true;
      subscriptionRef.current = Math.max(subscriptionRef.current, subscription + 1);
      unsubscribe();
    };
  }, [bridge, enabled, nativeAvailable, workspaceId]);

  const current =
    enabled && nativeAvailable && workspaceId && scoped?.workspaceId === workspaceId
      ? scoped
      : null;

  return {
    available: nativeAvailable && current?.state?.available === true,
    ready: !enabled || !nativeAvailable || !workspaceId || current?.ready === true,
    scope: current?.state?.scope,
    deviceId: current?.state?.deviceId,
    legacyCliStationId: current?.legacyCliStationId,
    workspaceId,
  };
}

/**
 * Subscribes to Main's bounded replay-last Connector scope projection. The
 * authenticated owner keeps the selected workspace's Connector alive. Main
 * publishes child startup, acknowledgement, exit and replacement transitions;
 * the renderer never schedules periodic reads or invents a desired scope.
 * Before asking Main to start a child, one bounded Workspace-list read
 * validates the persisted selection. A deleted/stale localStorage id must
 * never become an immortal Connector retry target.
 */
export function useCommaConnectorScope(
  enabled: boolean,
  explicitWorkspaceId?: string | undefined
) {
  const bridge = getNativeBridge();
  const nativeAvailable = bridge.platform === "electron";
  const [scoped, setScoped] = useState<ScopedConnectorSnapshot | null>(null);
  const [pending, setPending] = useState(false);
  const [workspaceError, setWorkspaceError] = useState<string>();
  const mutationRef = useRef(0);
  const revisionRef = useRef(-1);
  const subscriptionRef = useRef(0);

  // A direct Settings entry deliberately does not bootstrap or select a
  // Workspace: the Connector runs only for one the user selected. The core
  // answers the account's workspace for it (the first one when it is gone).
  const resolved = useActiveWorkspace(
    enabled && nativeAvailable && !explicitWorkspaceId
  );
  const selected = resolved?.selected === true;
  const workspaceId =
    explicitWorkspaceId || (selected ? resolved?.workspace?.id : undefined);
  const failed = !explicitWorkspaceId && selected && resolved?.status === "error";
  const missing =
    !explicitWorkspaceId &&
    selected &&
    resolved?.status === "ready" &&
    !resolved.workspace;

  useEffect(() => {
    const subscription = ++subscriptionRef.current;
    mutationRef.current += 1;
    revisionRef.current = -1;
    setPending(false);
    setWorkspaceError(undefined);
    if (!enabled || !nativeAvailable || !workspaceId) {
      setScoped(null);
      return undefined;
    }

    let cancelled = false;
    const accept = (snapshot: ConnectorRuntimeScopeSnapshot) => {
      if (cancelled || subscriptionRef.current !== subscription) return;
      // The generated state bridge suppresses an overtaken initial replay;
      // this high-water mark also rejects any delayed older live snapshot.
      if (snapshot.revision < revisionRef.current) return;
      revisionRef.current = snapshot.revision;
      const next =
        snapshot.scopes.find((candidate) => candidate.workspaceId === workspaceId) ??
        null;
      setScoped({
        workspaceId,
        state: next,
        legacyCliStationId: snapshot.legacyCliStationId,
        ready: true,
        error: undefined,
      });
    };
    const unsubscribe = bridge.connectorRuntime.state.subscribe(accept);

    // One bounded request ensures the exact active workspace child exists.
    // Its owner publishes the resulting acknowledgement through state above.
    void bridge.connectorRuntime.scope({ workspaceId }).catch((reason: unknown) => {
      if (!cancelled && subscriptionRef.current === subscription) {
        const message = reason instanceof Error ? reason.message : String(reason);
        setScoped((prev) =>
          prev?.workspaceId === workspaceId
            ? { ...prev, ready: true, error: message }
            : {
                workspaceId,
                state: null,
                legacyCliStationId: undefined,
                ready: true,
                error: message,
              }
        );
      }
    });

    return () => {
      cancelled = true;
      subscriptionRef.current = Math.max(subscriptionRef.current, subscription + 1);
      mutationRef.current += 1;
      unsubscribe();
    };
  }, [bridge, enabled, nativeAvailable, workspaceId]);

  // After the effect above, which starts each Workspace with no error.
  useEffect(() => {
    if (failed) setWorkspaceError("The account's Workspaces could not be read.");
    else if (missing)
      setWorkspaceError("No active Workspace is available for station permissions.");
    else setWorkspaceError(undefined);
  }, [failed, missing]);

  const setScope = useCallback(
    async (scope: ConnectorScope) => {
      if (!enabled || !nativeAvailable || !workspaceId) return;
      const operation = ++mutationRef.current;
      setPending(true);
      setScoped((prev) =>
        prev?.workspaceId === workspaceId ? { ...prev, error: undefined } : prev
      );
      try {
        // The command acknowledgement is not renderer state. The runtime owner
        // publishes the accepted scope through connectorRuntime.state.
        const result = await bridge.connectorRuntime.setScope({ scope, workspaceId });
        if (!result.available || result.scope !== scope)
          throw new Error("Station permission change was not acknowledged.");
      } catch (reason) {
        if (mutationRef.current === operation) {
          const message = reason instanceof Error ? reason.message : String(reason);
          setScoped((prev) =>
            prev?.workspaceId === workspaceId
              ? { ...prev, error: message }
              : {
                  workspaceId,
                  state: null,
                  legacyCliStationId: undefined,
                  ready: true,
                  error: message,
                }
          );
        }
      } finally {
        if (mutationRef.current === operation) setPending(false);
      }
    },
    [bridge, enabled, nativeAvailable, workspaceId]
  );

  const current =
    enabled && nativeAvailable && workspaceId && scoped?.workspaceId === workspaceId
      ? scoped
      : null;
  const error = workspaceError ?? current?.error;

  return {
    available: nativeAvailable && current?.state?.available === true,
    ready:
      !enabled ||
      !nativeAvailable ||
      !workspaceId ||
      current?.ready === true ||
      error !== undefined,
    error,
    pending,
    scope: current?.state?.scope,
    deviceId: current?.state?.deviceId,
    legacyCliStationId: current?.legacyCliStationId,
    setScope,
    workspaceId,
  };
}
