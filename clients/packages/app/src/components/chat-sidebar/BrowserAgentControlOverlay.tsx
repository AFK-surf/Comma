import { useEffect, useLayoutEffect, useRef, useState } from "react";
import {
  browserAgentControlConsolePrefix,
  commaClientSettingsSchema,
  defaultCommaClientSettings,
  type BrowserSidebarAgentControl,
  type CommaClientSettings,
} from "@comma/native-bridge";
import { uiClock } from "@comma/ui/clock";
import { RightSidebarBrowserControlToolbar } from "@comma/ui/components/right-sidebar";
import {
  CommaAppearanceProvider,
  CommaReducedMotionRootSync,
} from "../commaAppearance";
import {
  CommaClientSettingsI18nProvider,
  StaticCommaClientSettingsProvider,
} from "../commaClientSettings";

type BrowserAgentControlOverlayMessage =
  | { type: "ready" }
  | { height: number; type: "layout"; width: number }
  | {
      action: "take" | "return";
      generation: number;
      sessionId: string;
      type: "action";
    }
  | { generation: number; type: "exited" };

interface BrowserAgentControlStateDetail {
  agentControl?: BrowserSidebarAgentControl | null | undefined;
  animate?: boolean | undefined;
  clientSettings?: unknown;
  disabled?: boolean | undefined;
  exitGeneration?: number | undefined;
  maxWidth?: number | null | undefined;
  presented?: boolean | undefined;
  sessionId?: string | null | undefined;
  stateGeneration?: number | undefined;
}

const EXIT_FALLBACK_MS = 200;

function emit(message: BrowserAgentControlOverlayMessage) {
  console.info(`${browserAgentControlConsolePrefix}${JSON.stringify(message)}`);
}

function parseAgentControl(value: unknown): BrowserSidebarAgentControl | null {
  return value === "agent" || value === "human" ? value : null;
}

export function BrowserAgentControlOverlay() {
  const [agentControl, setAgentControl] = useState<BrowserSidebarAgentControl | null>(
    null
  );
  const [disabled, setDisabled] = useState(false);
  const [maxWidth, setMaxWidth] = useState<number | null>(null);
  const [presented, setPresented] = useState(false);
  const [animate, setAnimate] = useState(true);
  const [shown, setShown] = useState(false);
  const [exitGeneration, setExitGeneration] = useState<number | null>(null);
  const [clientSettings, setClientSettings] = useState<CommaClientSettings>(
    defaultCommaClientSettings
  );
  const containerRef = useRef<HTMLDivElement | null>(null);
  const motionRef = useRef<HTMLDivElement | null>(null);
  const lastLayoutRef = useRef<{ height: number; width: number } | null>(null);
  const sessionIdRef = useRef<string | null>(null);
  const stateGenerationRef = useRef<number | null>(null);

  useLayoutEffect(() => {
    document.documentElement.dataset.commaWindowRole = "browser-agent-control";
    document.body.dataset.commaWindowRole = "browser-agent-control";

    const handleState = (event: Event) => {
      if (!(event instanceof CustomEvent) || !event.detail) return;
      const detail = event.detail as BrowserAgentControlStateDetail;
      const nextAgentControl =
        "agentControl" in detail ? parseAgentControl(detail.agentControl) : undefined;
      if (nextAgentControl !== undefined) {
        setAgentControl(nextAgentControl);
      }
      if ("disabled" in detail) {
        setDisabled(Boolean(detail.disabled));
      }
      if ("maxWidth" in detail) {
        const nextMaxWidth = detail.maxWidth;
        setMaxWidth(
          typeof nextMaxWidth === "number" &&
            Number.isFinite(nextMaxWidth) &&
            nextMaxWidth > 0
            ? Math.floor(nextMaxWidth)
            : null
        );
      }
      if ("animate" in detail) {
        setAnimate(detail.animate !== false);
      }
      if ("sessionId" in detail) {
        sessionIdRef.current =
          typeof detail.sessionId === "string" && detail.sessionId.length > 0
            ? detail.sessionId
            : null;
      }
      if ("stateGeneration" in detail) {
        stateGenerationRef.current =
          typeof detail.stateGeneration === "number" &&
          Number.isInteger(detail.stateGeneration) &&
          detail.stateGeneration > 0
            ? detail.stateGeneration
            : null;
      }
      if ("presented" in detail) {
        setPresented(Boolean(detail.presented));
      } else if (nextAgentControl !== undefined) {
        setPresented(nextAgentControl !== null);
      }
      if (
        "exitGeneration" in detail &&
        typeof detail.exitGeneration === "number" &&
        Number.isInteger(detail.exitGeneration) &&
        detail.exitGeneration > 0
      ) {
        setExitGeneration(detail.exitGeneration);
      } else if (detail.presented === true || nextAgentControl === null) {
        setExitGeneration(null);
      }
      if (detail.clientSettings !== undefined) {
        const parsed = commaClientSettingsSchema.safeParse(detail.clientSettings);
        if (parsed.success) {
          setClientSettings((current) =>
            JSON.stringify(current) === JSON.stringify(parsed.data)
              ? current
              : parsed.data
          );
        }
      }
    };

    window.addEventListener("comma-browser-agent-control-state", handleState);
    emit({ type: "ready" });
    return () => {
      window.removeEventListener("comma-browser-agent-control-state", handleState);
    };
  }, []);

  // Commit the initial data-shown="false" frame before toggling to "true" so the
  // browser starts the enter CSS transition instead of coalescing both states.
  useLayoutEffect(() => {
    if (!agentControl || !presented) {
      setShown(false);
      return;
    }
    if (!animate) {
      setShown(true);
      return;
    }
    return uiClock.frame(() => {
      setShown(true);
    });
  }, [agentControl, animate, presented]);

  // Notify Main when an animated exit completes (transitionend/cancel or fallback).
  useEffect(() => {
    if (presented || !animate || exitGeneration === null || !agentControl) {
      return;
    }
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      cancelFallback();
      motion?.removeEventListener("transitionend", onTransitionDone);
      motion?.removeEventListener("transitioncancel", onTransitionDone);
      emit({ generation: exitGeneration, type: "exited" });
    };
    const onTransitionDone = (event: TransitionEvent) => {
      if (event.target === motion && event.propertyName === "opacity") {
        finish();
      }
    };
    const motion = motionRef.current;
    motion?.addEventListener("transitionend", onTransitionDone);
    motion?.addEventListener("transitioncancel", onTransitionDone);
    const cancelFallback = uiClock.after(EXIT_FALLBACK_MS, finish);
    return () => {
      settled = true;
      cancelFallback();
      motion?.removeEventListener("transitionend", onTransitionDone);
      motion?.removeEventListener("transitioncancel", onTransitionDone);
    };
  }, [agentControl, animate, exitGeneration, presented]);

  useLayoutEffect(() => {
    if (!agentControl) {
      lastLayoutRef.current = null;
      return;
    }
    const container = containerRef.current;
    if (!container) return;

    const report = () => {
      // Measure unscaled layout dimensions so data-shown="false" (scale: 0.96)
      // still reports the exact full pill bounds.
      const width = Math.ceil(container.offsetWidth);
      const height = Math.ceil(container.offsetHeight);
      if (width <= 0 || height <= 0) return;
      const previous = lastLayoutRef.current;
      if (previous && previous.width === width && previous.height === height) return;
      lastLayoutRef.current = { height, width };
      emit({ height, type: "layout", width });
    };

    report();
    if (typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(report);
    observer.observe(container);
    return () => observer.disconnect();
  }, [
    agentControl,
    maxWidth,
    clientSettings.localePreference,
    clientSettings.appearance.fontSize,
    clientSettings.appearance.fontFamily,
  ]);

  return (
    <StaticCommaClientSettingsProvider settings={clientSettings}>
      <CommaClientSettingsI18nProvider>
        <CommaReducedMotionRootSync>
          <CommaAppearanceProvider syncNativeAppearance={false}>
            <div
              className="comma-browser-agent-control-surface"
              ref={containerRef}
              style={maxWidth ? { maxWidth: `${maxWidth}px` } : undefined}
            >
              {agentControl ? (
                <div
                  aria-hidden={!shown || undefined}
                  className="comma-browser-agent-control-motion"
                  data-animate={animate ? "true" : "false"}
                  data-shown={shown ? "true" : "false"}
                  inert={!shown || undefined}
                  ref={motionRef}
                >
                  <RightSidebarBrowserControlToolbar
                    agentControl={agentControl}
                    disabled={disabled || !shown}
                    onReturnControl={() => {
                      const sessionId = sessionIdRef.current;
                      const generation = stateGenerationRef.current;
                      if (!sessionId || generation === null) return;
                      emit({
                        action: "return",
                        generation,
                        sessionId,
                        type: "action",
                      });
                    }}
                    onTakeControl={() => {
                      const sessionId = sessionIdRef.current;
                      const generation = stateGenerationRef.current;
                      if (!sessionId || generation === null) return;
                      emit({
                        action: "take",
                        generation,
                        sessionId,
                        type: "action",
                      });
                    }}
                    variant="floating"
                  />
                </div>
              ) : null}
            </div>
          </CommaAppearanceProvider>
        </CommaReducedMotionRootSync>
      </CommaClientSettingsI18nProvider>
    </StaticCommaClientSettingsProvider>
  );
}
