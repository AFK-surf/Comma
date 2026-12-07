import { useEffect, useRef, useState } from "react";
import {
  getNativeBridge,
  type LocalStationAccounts,
  type LocalStationRuntimeAccounts,
} from "@comma/native-bridge";

/** Station runtimes that support a local model server on this computer. */
export const LOCAL_MODEL_RUNTIMES = ["codex", "claude"] as const;
export type LocalModelRuntime = (typeof LOCAL_MODEL_RUNTIMES)[number];

/**
 * Local model servers configured on this computer's station for `workspace` (Ollama, LM Studio,
 * CLIProxyAPI, LiteLLM), read and updated over the desktop app's `localStation` native bridge.
 * Reads once on entry and on window focus; no polling.
 */
export function useLocalModelServers(workspace: string | undefined) {
  const bridge = getNativeBridge();
  const [view, setView] = useState<LocalStationAccounts>();
  const [pending, setPending] = useState(false);
  /** True when the last attempt to read the local station failed. */
  const [readFailed, setReadFailed] = useState(false);
  const revision = useRef({ value: 0 });
  const writing = useRef(false);
  const read = useRef<() => Promise<void>>(async () => undefined);

  useEffect(() => {
    setView(undefined);
    setReadFailed(false);
    if (!workspace) return undefined;
    const requests = revision.current;
    const refresh = async () => {
      if (writing.current) return;
      const at = ++revision.current.value;
      try {
        const value = await bridge.localStation.accounts();
        if (at !== revision.current.value) return;
        setView(value);
        setReadFailed(false);
      } catch {
        if (at === revision.current.value) setReadFailed(true);
      }
    };
    read.current = refresh;
    void refresh();
    window.addEventListener("focus", refresh);
    return () => {
      requests.value++;
      read.current = async () => undefined;
      window.removeEventListener("focus", refresh);
    };
  }, [bridge, workspace]);

  /** Runs one mutation; after a failed or uncertain write, reads the station's actual state. */
  const write = async (
    mutate: () => Promise<LocalStationAccounts>
  ): Promise<LocalStationAccounts | undefined> => {
    if (!workspace || writing.current) return undefined;
    writing.current = true;
    const at = ++revision.current.value;
    setPending(true);
    setReadFailed(false);
    try {
      const value = await mutate();
      if (at === revision.current.value) setView(value);
      return value;
    } catch {
      try {
        const value = await bridge.localStation.accounts();
        if (at === revision.current.value) {
          setView(value);
          setReadFailed(false);
        }
      } catch {
        if (at === revision.current.value) setReadFailed(true);
      }
      return undefined;
    } finally {
      writing.current = false;
      if (at === revision.current.value) setPending(false);
    }
  };

  const accounts: LocalStationAccounts["workspaces"][number]["runtimes"] | undefined =
    view?.workspaces.find((entry) => entry.workspaceId === workspace)?.runtimes;

  const setEndpoint = async (
    runtime: LocalModelRuntime,
    endpoint: string,
    key: string
  ): Promise<LocalStationRuntimeAccounts | undefined> => {
    const updated = await write(() =>
      bridge.localStation.setAccountSource({
        workspaceId: workspace!,
        runtime,
        source: "endpoint",
        endpoint,
        ...(key ? { key } : {}),
      })
    );
    return updated?.workspaces.find((entry) => entry.workspaceId === workspace)
      ?.runtimes[runtime];
  };

  const disable = async (runtime: LocalModelRuntime): Promise<boolean> => {
    const updated = await write(() =>
      bridge.localStation.setAccountSource({
        workspaceId: workspace!,
        runtime,
        source: "none",
      })
    );
    return updated !== undefined;
  };

  return {
    accounts,
    /** The station answered, but it does not know this workspace yet. */
    missing: view !== undefined && accounts === undefined,
    pending,
    readFailed,
    setEndpoint,
    disable,
    retry: () => void read.current(),
  };
}
