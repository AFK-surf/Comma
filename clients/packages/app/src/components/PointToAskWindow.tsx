import {
  getNativeBridge,
  type PointToAskView,
  type PointToAskAction,
} from "@comma/native-bridge";
import {
  PointToAskOverlay,
  PointToAskPanel,
} from "@comma/ui/components/PointToAskSurface";
import { useEffect, useLayoutEffect, useRef, useState } from "react";

export function PointToAskWindow() {
  const [view, setView] = useState<PointToAskView | null>(null);
  const root = useRef<HTMLDivElement>(null);
  const bridge = getNativeBridge().pointToAsk;
  const selection = view?.selection ?? 0;
  const act = (command: PointToAskAction) => void bridge.act({ selection, command });
  const cancel = () => act({ action: "cancel" });
  useEffect(() => {
    return bridge.onChanged((next) => {
      setView((prev) =>
        next?.bundleId &&
        prev?.selection === next.selection &&
        prev.bundleId === next.bundleId &&
        !next.appIcon
          ? { ...next, appIcon: prev.appIcon }
          : next
      );
    });
  }, [bridge]);
  useEffect(() => {
    if (!selection) void bridge.act({ selection: 0, command: { action: "ready" } });
  }, [bridge, selection]);
  const mode = view?.mode;
  useLayoutEffect(() => {
    if (!root.current || !mode) return;
    const el = root.current;
    const observer = new ResizeObserver(
      () =>
        void bridge.act({
          selection,
          command: {
            action: "paint",
            mode,
            height: mode === "panel" ? el.offsetHeight : window.innerHeight,
          },
        })
    );
    observer.observe(el);
    return () => observer.disconnect();
  }, [mode, bridge, selection]);
  if (!view) return null;
  const { anchor } = view;
  return (
    <div
      key={selection}
      ref={root}
      style={anchor && { left: anchor.x, top: anchor.y }}
      className={
        mode === "panel"
          ? `max-w-[612px] px-24 pt-16 pb-32 ${anchor ? "pointer-events-none fixed w-full" : ""}`
          : undefined
      }
    >
      {(view.mode === "picking" || anchor) && (
        <PointToAskOverlay
          {...view}
          onHover={(x, y) => act({ action: "hover", x, y })}
          onSelect={(x, y) => act({ action: "select", x, y })}
          onCancel={cancel}
        />
      )}
      {view.mode === "panel" && (
        <PointToAskPanel
          {...view}
          onInteractive={(value) => act({ action: "interactive", value })}
          onSubmit={(text) => act({ action: "submit", text })}
          onRetry={() => act({ action: "retry" })}
          onOpenMain={() => act({ action: "openMain" })}
          onClose={cancel}
        />
      )}
    </div>
  );
}
