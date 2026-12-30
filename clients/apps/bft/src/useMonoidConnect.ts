import { useCallback, useEffect, useRef, useState } from "react";
import { BftApiError, type BftSwarmStillfail } from "./api";
import { writeErrorMessage } from "./dialogs";
import { useApi } from "./resource";

export const MONOID_CONNECT_CHANNEL = "monoid.connectComma.v1";
export const DEFAULT_MONOID_ORIGIN = "https://app.monoid.build";

const POPUP_NAME = "monoid-connect";
const POPUP_FEATURES = "popup,width=520,height=760";
let nextPopupAttempt = 0;

// Bounded re-reads when Salix online/ready status lags ~200ms behind the popup's
// `connected` message: at most 3 reads spaced 1s apart, stopped immediately once
// ready or on unmount.
const POST_CONNECTED_MAX_READS = 3;
const POST_CONNECTED_INTERVAL_MS = 1_000;

// Bounded fallback re-reads while C3 linking is in flight (e.g. popup closed
// before `connected` arrived): 12 reads * 5s = 60s, only while tab is visible.
const LINKING_FALLBACK_MAX_READS = 12;
const LINKING_FALLBACK_INTERVAL_MS = 5_000;

// Bounded initial handshake timeout: 1 single-shot timer per admin tab while
// awaiting the popup's first valid `hello`; cleared immediately once `hello`
// arrives (so human login/selection is never truncated), or on cancel, close,
// unmount, or org/project switch.
export const HELLO_HANDSHAKE_TIMEOUT_MS = 12_000;

export type MonoidConnectPhase =
  | "idle"
  | "awaiting"
  | "linking"
  | "blocked"
  | "unavailable";

export type MonoidOfferTarget = {
  workspaceName: string;
  stationName: string;
};

type ActiveOfferRequest = {
  seq: number;
  org: string;
  projectId: string;
  popup: Window;
  requestId: string | undefined;
  deviceId: string | null;
};

export function resolveMonoidOrigin(override?: string): string {
  const envOrigin =
    typeof import.meta !== "undefined" &&
    import.meta.env &&
    typeof import.meta.env.VITE_MONOID_ORIGIN === "string"
      ? import.meta.env.VITE_MONOID_ORIGIN.trim()
      : "";
  const raw = (override ?? envOrigin) || DEFAULT_MONOID_ORIGIN;
  try {
    const parsed = new URL(raw);
    if (parsed.origin === "null") return DEFAULT_MONOID_ORIGIN;
    if (parsed.protocol === "https:") return parsed.origin;
    if (
      parsed.protocol === "http:" &&
      (parsed.hostname === "localhost" || parsed.hostname === "127.0.0.1")
    ) {
      return parsed.origin;
    }
    return DEFAULT_MONOID_ORIGIN;
  } catch {
    return DEFAULT_MONOID_ORIGIN;
  }
}

function extractRefusalCode(error: unknown): string {
  if (error instanceof BftApiError) {
    if (error.code) return error.code;
    if (error.status === 403) return "forbidden";
    if (error.status === 409) return "already_connected";
    if (error.status === 422) return "invalid_token_hash";
  }
  return "refused";
}

function isObjectRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function nonEmptyString(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed ? trimmed : null;
}

export interface UseMonoidConnectOptions {
  org: string;
  projectId: string | null;
  teamName: string;
  stillfailData: BftSwarmStillfail | null;
  canAct: boolean;
  onRefresh: () => void | Promise<unknown>;
  monoidOrigin?: string;
}

export interface UseMonoidConnectResult {
  phase: MonoidConnectPhase;
  offerTarget: MonoidOfferTarget | null;
  takingOver: boolean;
  takeoverError: string | null;
  justBecameRouter: boolean;
  startPopupConnect: () => boolean;
  focusPopup: () => void;
  cancelFlow: (opts?: { skipDelete?: boolean }) => void;
  markCommandFlowStarted: (deviceId?: string | null) => void;
  turnOnTakeover: (deviceId: string) => Promise<boolean>;
  clearBlocked: () => void;
}

export function useMonoidConnect({
  org,
  projectId,
  teamName,
  stillfailData,
  canAct,
  onRefresh,
  monoidOrigin,
}: UseMonoidConnectOptions): UseMonoidConnectResult {
  const api = useApi();
  const origin = resolveMonoidOrigin(monoidOrigin);

  const [phase, setPhase] = useState<MonoidConnectPhase>("idle");
  const [offerTarget, setOfferTarget] = useState<MonoidOfferTarget | null>(null);
  const [takingOver, setTakingOver] = useState(false);
  const [takeoverError, setTakeoverError] = useState<string | null>(null);
  const [justBecameRouter, setJustBecameRouter] = useState(false);
  const [postConnectedTick, setPostConnectedTick] = useState(0);
  const [linkingGen, setLinkingGen] = useState(0);

  const mountedRef = useRef(true);
  const popupRef = useRef<Window | null>(null);
  const attemptScopeRef = useRef<{ org: string; projectId: string | null } | null>(
    null
  );
  const helloReceivedRef = useRef(false);
  const helloTimeoutRef = useRef<number | null>(null);
  const offerSeqRef = useRef(0);
  const activeRequestRef = useRef<ActiveOfferRequest | null>(null);
  // Strictly tracks the device_id created by THIS browser session (popup attach
  // or command /line) so we never auto-enable takeover on an unrelated device.
  const ownedDeviceIdRef = useRef<string | null>(null);
  const attachedDeviceIdRef = useRef<string | null>(null);
  const expectedReplaceDeviceIdRef = useRef<string | null>(null);
  const autoTakeoverAttemptedRef = useRef<string | null>(null);
  const phaseRef = useRef<MonoidConnectPhase>(phase);
  const stillfailDataRef = useRef<BftSwarmStillfail | null>(stillfailData);
  const onRefreshRef = useRef(onRefresh);
  const teamNameRef = useRef(teamName);
  const projectIdRef = useRef(projectId);
  const orgRef = useRef(org);

  phaseRef.current = phase;
  stillfailDataRef.current = stillfailData;
  onRefreshRef.current = onRefresh;
  teamNameRef.current = teamName;
  projectIdRef.current = projectId;
  orgRef.current = org;

  const clearHelloTimeout = useCallback(() => {
    if (helloTimeoutRef.current !== null) {
      window.clearTimeout(helloTimeoutRef.current);
      helloTimeoutRef.current = null;
    }
  }, []);

  const scheduleHelloTimeout = useCallback(
    (win: Window) => {
      clearHelloTimeout();
      helloTimeoutRef.current = window.setTimeout(() => {
        helloTimeoutRef.current = null;
        if (
          !mountedRef.current ||
          helloReceivedRef.current ||
          phaseRef.current !== "awaiting" ||
          popupRef.current !== win
        ) {
          return;
        }
        // Do not silently close the window: it may be showing a regular Monoid page.
        // Drop all handshake handles so any late `hello`/`offer` is strictly ignored.
        popupRef.current = null;
        attemptScopeRef.current = null;
        activeRequestRef.current = null;
        ownedDeviceIdRef.current = null;
        expectedReplaceDeviceIdRef.current = null;
        offerSeqRef.current += 1;
        setOfferTarget(null);
        // If the popup was already closed without refocusing this tab, return to idle
        // quietly instead of falsely reporting unavailable.
        setPhase(win.closed ? "idle" : "unavailable");
      }, HELLO_HANDSHAKE_TIMEOUT_MS);
    },
    [clearHelloTimeout]
  );

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      clearHelloTimeout();
    };
  }, [clearHelloTimeout]);

  // Reset transient state when switching org/project.
  useEffect(() => {
    clearHelloTimeout();
    helloReceivedRef.current = false;
    popupRef.current = null;
    attemptScopeRef.current = null;
    offerSeqRef.current += 1;
    activeRequestRef.current = null;
    ownedDeviceIdRef.current = null;
    attachedDeviceIdRef.current = null;
    expectedReplaceDeviceIdRef.current = null;
    autoTakeoverAttemptedRef.current = null;
    setPhase("idle");
    setOfferTarget(null);
    setTakingOver(false);
    setTakeoverError(null);
    setJustBecameRouter(false);
    setPostConnectedTick(0);
    setLinkingGen(0);
  }, [org, projectId, clearHelloTimeout]);

  const startPopupConnect = useCallback((): boolean => {
    clearHelloTimeout();
    helloReceivedRef.current = false;
    const returnOrigin = encodeURIComponent(window.location.origin);
    const encodedTeam = encodeURIComponent(teamNameRef.current);
    const url = `${origin}/connect/comma?return=${returnOrigin}&name=${encodedTeam}`;
    const popupName = `${POPUP_NAME}_${++nextPopupAttempt}`;
    const win = window.open(url, popupName, POPUP_FEATURES);
    if (!win) {
      popupRef.current = null;
      attemptScopeRef.current = null;
      activeRequestRef.current = null;
      expectedReplaceDeviceIdRef.current = null;
      setOfferTarget(null);
      setPhase("blocked");
      return false;
    }
    const stations = stillfailDataRef.current?.stations ?? [];
    const only = stations.length === 1 ? (stations[0] ?? null) : null;
    expectedReplaceDeviceIdRef.current =
      only && only.shared !== true && !only.connected && only.connected_at === null
        ? only.id
        : null;
    popupRef.current = win;
    attemptScopeRef.current = {
      org: orgRef.current,
      projectId: projectIdRef.current,
    };
    offerSeqRef.current += 1;
    activeRequestRef.current = null;
    ownedDeviceIdRef.current = null;
    attachedDeviceIdRef.current = null;
    autoTakeoverAttemptedRef.current = null;
    setOfferTarget(null);
    setTakeoverError(null);
    setPostConnectedTick(0);
    setPhase("awaiting");
    scheduleHelloTimeout(win);
    return true;
  }, [origin, clearHelloTimeout, scheduleHelloTimeout]);

  const focusPopup = useCallback(() => {
    try {
      popupRef.current?.focus();
    } catch {
      // Cross-origin focus may be ignored by some browsers.
    }
  }, []);

  const cancelFlow = useCallback(
    (opts?: { skipDelete?: boolean }) => {
      clearHelloTimeout();
      helloReceivedRef.current = false;
      const win = popupRef.current;
      popupRef.current = null;
      attemptScopeRef.current = null;
      if (win) {
        try {
          win.close();
        } catch {
          // Ignore cross-origin close failures.
        }
      }
      const pendingDeviceId = attachedDeviceIdRef.current;
      offerSeqRef.current += 1;
      activeRequestRef.current = null;
      attachedDeviceIdRef.current = null;
      ownedDeviceIdRef.current = null;
      expectedReplaceDeviceIdRef.current = null;
      autoTakeoverAttemptedRef.current = null;
      setPhase("idle");
      setOfferTarget(null);
      setTakeoverError(null);
      setPostConnectedTick(0);

      const activeProject = projectIdRef.current;
      if (!opts?.skipDelete && pendingDeviceId && activeProject) {
        void api
          .removeStillfailStation(orgRef.current, activeProject, pendingDeviceId, {
            pendingOnly: true,
          })
          .catch(() => undefined)
          .finally(() => {
            if (mountedRef.current) void onRefreshRef.current();
          });
      }
    },
    [api, clearHelloTimeout]
  );

  const markCommandFlowStarted = useCallback((deviceId?: string | null) => {
    const normalized = nonEmptyString(deviceId);
    ownedDeviceIdRef.current = normalized;
    autoTakeoverAttemptedRef.current = null;
    setTakeoverError(null);
  }, []);

  const clearBlocked = useCallback(() => {
    setPhase((prev) => (prev === "blocked" || prev === "unavailable" ? "idle" : prev));
  }, []);

  const turnOnTakeover = useCallback(
    async (deviceId: string): Promise<boolean> => {
      const activeProject = projectIdRef.current;
      if (!activeProject) return false;
      setTakingOver(true);
      setTakeoverError(null);
      try {
        await api.setStillfailTakeover(orgRef.current, activeProject, {
          enabled: true,
          device_id: deviceId,
        });
        if (!mountedRef.current) return true;
        setTakingOver(false);
        await onRefreshRef.current();
        return true;
      } catch (error) {
        if (!mountedRef.current) return false;
        setTakingOver(false);
        setPhase("idle");
        setPostConnectedTick(0);
        setTakeoverError(writeErrorMessage(error) ?? "Couldn't switch the team over.");
        return false;
      }
    },
    [api]
  );

  // Strict postMessage handshake listener (origin + popup source verified).
  useEffect(() => {
    const returnToAwaitingAfterFailure = (popup: Window) => {
      if (!helloReceivedRef.current && popup.closed) {
        popupRef.current = null;
        attemptScopeRef.current = null;
        ownedDeviceIdRef.current = null;
        expectedReplaceDeviceIdRef.current = null;
        offerSeqRef.current += 1;
        setPhase("idle");
        return;
      }
      setPhase("awaiting");
      if (!helloReceivedRef.current && popupRef.current === popup) {
        scheduleHelloTimeout(popup);
      }
    };

    const onMessage = (event: MessageEvent) => {
      if (event.origin !== origin) return;
      const popup = popupRef.current;
      if (!popup || event.source !== popup) return;
      const scope = attemptScopeRef.current;
      if (
        !scope ||
        scope.org !== orgRef.current ||
        scope.projectId !== projectIdRef.current
      ) {
        return;
      }
      if (!isObjectRecord(event.data)) return;
      if (event.data.channel !== MONOID_CONNECT_CHANNEL) return;

      const msgType = event.data.type;
      if (msgType === "hello") {
        helloReceivedRef.current = true;
        clearHelloTimeout();
        popup.postMessage(
          {
            channel: MONOID_CONNECT_CHANNEL,
            type: "ready",
            team: teamNameRef.current,
          },
          origin
        );
        return;
      }

      if (msgType === "offer") {
        const tokenHash = nonEmptyString(event.data.token_hash);
        const requestId =
          typeof event.data.request_id === "string" && event.data.request_id.length > 0
            ? event.data.request_id
            : undefined;
        const wsObj = isObjectRecord(event.data.workspace)
          ? event.data.workspace
          : null;
        const stObj = isObjectRecord(event.data.station) ? event.data.station : null;
        const workspaceName = nonEmptyString(wsObj?.name) ?? "Monoid";
        const stationName = nonEmptyString(stObj?.name) ?? "Monoid";
        const activeProject = projectIdRef.current;
        const activeOrg = orgRef.current;

        if (!tokenHash || !activeProject) {
          popup.postMessage(
            {
              channel: MONOID_CONNECT_CHANNEL,
              type: "refused",
              code: !tokenHash ? "invalid_token_hash" : "refused",
              ...(requestId ? { request_id: requestId } : {}),
            },
            origin
          );
          return;
        }

        // Dedupe repeated offers carrying the same non-empty request_id.
        if (
          requestId &&
          activeRequestRef.current?.requestId === requestId &&
          activeRequestRef.current.popup === popup
        ) {
          return;
        }

        clearHelloTimeout();
        const seq = ++offerSeqRef.current;
        activeRequestRef.current = {
          seq,
          org: activeOrg,
          projectId: activeProject,
          popup,
          requestId,
          deviceId: null,
        };
        autoTakeoverAttemptedRef.current = null;
        setTakeoverError(null);
        setOfferTarget({ workspaceName, stationName });
        setPhase("linking");
        setLinkingGen((n) => n + 1);

        void api
          .stillfailAttach(
            activeOrg,
            activeProject,
            tokenHash,
            expectedReplaceDeviceIdRef.current
          )
          .then(
            (res) => {
              const isStillActive =
                mountedRef.current &&
                activeRequestRef.current?.seq === seq &&
                orgRef.current === activeOrg &&
                projectIdRef.current === activeProject;
              if (!isStillActive) {
                // Stale or cancelled attach succeeded late: clean up the orphan
                // pending registration only, never touch current UI state.
                void api
                  .removeStillfailStation(activeOrg, activeProject, res.device_id, {
                    pendingOnly: true,
                  })
                  .catch(() => undefined);
                return;
              }
              if (activeRequestRef.current) {
                activeRequestRef.current.deviceId = res.device_id;
              }
              attachedDeviceIdRef.current = res.device_id;
              ownedDeviceIdRef.current = res.device_id;
              expectedReplaceDeviceIdRef.current = res.device_id;
              if (popupRef.current === popup && !popup.closed) {
                popup.postMessage(
                  {
                    channel: MONOID_CONNECT_CHANNEL,
                    type: "registered",
                    server: res.server,
                    device_id: res.device_id,
                    ...(requestId ? { request_id: requestId } : {}),
                  },
                  origin
                );
              }
            },
            (error: unknown) => {
              const isStillActive =
                mountedRef.current &&
                activeRequestRef.current?.seq === seq &&
                orgRef.current === activeOrg &&
                projectIdRef.current === activeProject;
              if (!isStillActive) return;

              activeRequestRef.current = null;
              const code = extractRefusalCode(error);
              if (popupRef.current === popup && !popup.closed) {
                popup.postMessage(
                  {
                    channel: MONOID_CONNECT_CHANNEL,
                    type: "refused",
                    code,
                    ...(requestId ? { request_id: requestId } : {}),
                  },
                  origin
                );
              }
              setOfferTarget(null);
              returnToAwaitingAfterFailure(popup);
            }
          );
        return;
      }

      if (msgType === "connected") {
        if (!activeRequestRef.current && !attachedDeviceIdRef.current) return;
        const connectedDeviceId = nonEmptyString(event.data.device_id);
        // Ignore a late `connected` for a superseded device.
        if (
          connectedDeviceId &&
          attachedDeviceIdRef.current &&
          connectedDeviceId !== attachedDeviceIdRef.current
        ) {
          return;
        }
        if (connectedDeviceId && !attachedDeviceIdRef.current) {
          attachedDeviceIdRef.current = connectedDeviceId;
        }
        setPhase("linking");
        setPostConnectedTick((n) => n + 1);
        void onRefreshRef.current();
        return;
      }

      if (msgType === "failed") {
        if (!activeRequestRef.current && !attachedDeviceIdRef.current) return;
        const msgDeviceId = nonEmptyString(event.data.device_id);
        const activeProject = projectIdRef.current;
        // Isolate late failure of an older offer (e.g. `stale_offer` for dev_A)
        // when a newer offer (`dev_B`) is already attached OR still in flight:
        // clean up only dev_A with `pendingOnly: true` and leave dev_B untouched.
        const inFlightNewOffer =
          activeRequestRef.current !== null &&
          activeRequestRef.current.deviceId === null;
        if (
          msgDeviceId &&
          ((attachedDeviceIdRef.current &&
            msgDeviceId !== attachedDeviceIdRef.current) ||
            inFlightNewOffer)
        ) {
          if (activeProject) {
            void api
              .removeStillfailStation(orgRef.current, activeProject, msgDeviceId, {
                pendingOnly: true,
              })
              .catch(() => undefined);
          }
          return;
        }

        const failedDeviceId = msgDeviceId ?? attachedDeviceIdRef.current;
        activeRequestRef.current = null;
        attachedDeviceIdRef.current = null;
        ownedDeviceIdRef.current = null;
        expectedReplaceDeviceIdRef.current = null;
        setOfferTarget(null);
        setPostConnectedTick(0);
        returnToAwaitingAfterFailure(popup);
        if (failedDeviceId && activeProject) {
          void api
            .removeStillfailStation(orgRef.current, activeProject, failedDeviceId, {
              pendingOnly: true,
            })
            .catch(() => undefined)
            .finally(() => {
              if (mountedRef.current) void onRefreshRef.current();
            });
        }
        return;
      }

      if (msgType === "cancelled") {
        clearHelloTimeout();
        helloReceivedRef.current = false;
        popupRef.current = null;
        attemptScopeRef.current = null;
        offerSeqRef.current += 1;
        activeRequestRef.current = null;
        attachedDeviceIdRef.current = null;
        ownedDeviceIdRef.current = null;
        expectedReplaceDeviceIdRef.current = null;
        autoTakeoverAttemptedRef.current = null;
        setOfferTarget(null);
        setPhase("idle");
        setPostConnectedTick(0);
      }
    };

    window.addEventListener("message", onMessage);
    return () => window.removeEventListener("message", onMessage);
  }, [api, origin, clearHelloTimeout, scheduleHelloTimeout]);

  // Quietly return to C1 if popup was closed before `offer` arrived — no polling timer.
  useEffect(() => {
    if (phase !== "awaiting") return undefined;
    const checkClosed = () => {
      if (document.hidden) return;
      if (phaseRef.current === "awaiting" && popupRef.current?.closed) {
        clearHelloTimeout();
        helloReceivedRef.current = false;
        popupRef.current = null;
        attemptScopeRef.current = null;
        offerSeqRef.current += 1;
        activeRequestRef.current = null;
        ownedDeviceIdRef.current = null;
        expectedReplaceDeviceIdRef.current = null;
        setPhase("idle");
      }
    };
    window.addEventListener("focus", checkClosed);
    document.addEventListener("visibilitychange", checkClosed);
    return () => {
      window.removeEventListener("focus", checkClosed);
      document.removeEventListener("visibilitychange", checkClosed);
    };
  }, [phase, clearHelloTimeout]);

  // Bounded post-`connected` re-reads (max 3 * 1s) to absorb ~200ms Salix online lag.
  useEffect(() => {
    if (postConnectedTick === 0) return undefined;
    let remaining = POST_CONNECTED_MAX_READS;
    const timer = window.setInterval(() => {
      remaining -= 1;
      void onRefreshRef.current();
      if (remaining <= 0) {
        window.clearInterval(timer);
        if (mountedRef.current) {
          setPostConnectedTick(0);
        }
      }
    }, POST_CONNECTED_INTERVAL_MS);
    return () => window.clearInterval(timer);
  }, [postConnectedTick]);

  // Bounded fallback while C3 linking is in flight (max 12 * 5s = 60s, visible tab only).
  // Resets whenever `linkingGen` advances for a new offer.
  useEffect(() => {
    if (phase !== "linking") return undefined;
    let remaining = LINKING_FALLBACK_MAX_READS;
    const timer = window.setInterval(() => {
      if (document.hidden) return;
      remaining -= 1;
      void onRefreshRef.current();
      if (remaining <= 0) {
        window.clearInterval(timer);
        if (mountedRef.current && phaseRef.current === "linking") {
          activeRequestRef.current = null;
          ownedDeviceIdRef.current = null;
          setPhase("idle");
          setOfferTarget(null);
        }
      }
    }, LINKING_FALLBACK_INTERVAL_MS);
    return () => window.clearInterval(timer);
  }, [phase, linkingGen]);

  // Unified auto-takeover (popup + manual command paths) & router convergence.
  useEffect(() => {
    if (!stillfailData) return;
    const stations = stillfailData.stations;
    const only = stations.length === 1 ? (stations[0] ?? null) : null;
    const takeover = stillfailData.takeover;

    const isRouter = Boolean(
      only &&
      only.connected &&
      takeover?.enabled &&
      takeover.device_id === only.id &&
      takeover.ready
    );

    if (isRouter) {
      clearHelloTimeout();
      helloReceivedRef.current = false;
      if (
        phaseRef.current === "linking" ||
        (ownedDeviceIdRef.current !== null && ownedDeviceIdRef.current === only?.id)
      ) {
        setJustBecameRouter(true);
      }
      activeRequestRef.current = null;
      ownedDeviceIdRef.current = null;
      attachedDeviceIdRef.current = null;
      expectedReplaceDeviceIdRef.current = null;
      popupRef.current = null;
      attemptScopeRef.current = null;
      setPhase("idle");
      setOfferTarget(null);
      setTakingOver(false);
      setTakeoverError(null);
      setPostConnectedTick(0);
      return;
    }

    const ownedDeviceId = ownedDeviceIdRef.current;
    if (!ownedDeviceId || !canAct || !projectId) return;
    if (!only || !only.connected || only.shared === true) return;
    if (only.id !== ownedDeviceId) return;
    if (!takeover || takeover.enabled) return;

    // Station is connected and ready for takeover: auto-enable once per owned device_id.
    if (takeover.station_ready === true) {
      if (autoTakeoverAttemptedRef.current === only.id) return;
      autoTakeoverAttemptedRef.current = only.id;
      setPostConnectedTick(0);
      void turnOnTakeover(only.id);
      return;
    }

    // Connected but needs update (`station_ready === false`): drop out of C3 so C7 renders.
    if (takeover.station_ready === false && phaseRef.current === "linking") {
      setPhase("idle");
      setOfferTarget(null);
      setPostConnectedTick(0);
    }
  }, [stillfailData, canAct, projectId, turnOnTakeover, clearHelloTimeout]);

  return {
    phase,
    offerTarget,
    takingOver,
    takeoverError,
    justBecameRouter,
    startPopupConnect,
    focusPopup,
    cancelFlow,
    markCommandFlowStarted,
    turnOnTakeover,
    clearBlocked,
  };
}
