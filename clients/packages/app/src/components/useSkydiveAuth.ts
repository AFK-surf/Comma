import { getNativeBridge, type SkydiveAuthState } from "@comma/native-bridge";
import { useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { useCallback, useEffect, useState } from "react";

/**
 * Skydive's ChatGPT sign-in on this computer (`skydive.*`), which Settings › Debug › Quick Control Computer shows
 * while Skydive is its engine. Main keeps the tokens; the page sees only the status and the account's email.
 */
export interface SkydiveAuth {
  /** The desktop app runs here; elsewhere nothing of Skydive shows. */
  available: boolean;
  state: SkydiveAuthState | undefined;
  pending: boolean;
  login(): Promise<void>;
  cancelLogin(): Promise<void>;
  importAuthFile(): Promise<void>;
  logout(): Promise<void>;
}

export function useSkydiveAuth({ enabled }: { enabled: boolean }): SkydiveAuth {
  const bridge = getNativeBridge();
  const onDesktop =
    bridge.platform === "electron" &&
    (bridge.os === "macos" || bridge.os === "windows");
  const watching = onDesktop && enabled;
  const messages = useCommaMessages();
  const [state, setState] = useState<SkydiveAuthState>();
  const [pending, setPending] = useState(false);

  // Replays, acknowledgements and events can arrive out of order; only newer states win.
  const accept = useCallback((next: SkydiveAuthState) => {
    setState((current) =>
      current && current.revision > next.revision ? current : next
    );
  }, []);

  useEffect(() => {
    if (!watching) return;
    return bridge.skydive.authState.subscribe(accept);
  }, [accept, watching, bridge]);

  const run = useCallback(
    async (call: () => Promise<SkydiveAuthState>) => {
      setPending(true);
      try {
        accept(await call());
      } catch {
        // The native gateway passes no reason for a thrown error.
        toast.error(messages.settings_debug_skydive_action_failed());
      } finally {
        setPending(false);
      }
    },
    [accept, messages]
  );

  return {
    available: onDesktop,
    state: watching ? state : undefined,
    pending,
    login: useCallback(() => run(() => bridge.skydive.login()), [bridge, run]),
    cancelLogin: useCallback(
      () => run(() => bridge.skydive.cancelLogin()),
      [bridge, run]
    ),
    importAuthFile: useCallback(
      () => run(() => bridge.skydive.importAuthFile()),
      [bridge, run]
    ),
    logout: useCallback(() => run(() => bridge.skydive.logout()), [bridge, run]),
  };
}
