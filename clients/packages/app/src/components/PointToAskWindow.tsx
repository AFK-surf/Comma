import { insertDictationText, type DictationCaretRange } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import {
  getNativeBridge,
  type PointToAskView,
  type PointToAskAction,
} from "@comma/native-bridge";
import type { AiInputCaretHandle } from "@comma/ui/components/ai-input";
import {
  PointToAskOverlay,
  PointToAskPanel,
} from "@comma/ui/components/PointToAskSurface";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import {
  DictationController,
  type DictationErrorKind,
} from "./chat/composer/dictationController";
import { openUrlInExternalBrowser } from "./chat/thread/inline/linkActions";
import { nativePlatformClipboard } from "../nativePlatformActions";

export function canStartPointToAskDictation(view: PointToAskView | null): boolean {
  if (!view || view.mode !== "panel" || view.bridgeOwned) return false;
  return !["sending", "streaming", "mixed_pending"].includes(view.status);
}

export function PointToAskWindow() {
  const m = useCommaMessages();
  const [view, setView] = useState<PointToAskView | null>(null);
  const [draftInput, setDraftInput] = useState("");
  const [voiceError, setVoiceError] = useState<string | undefined>();
  const draftInputRef = useRef(draftInput);
  const pendingCaretRef = useRef<number | null>(null);
  const root = useRef<HTMLDivElement>(null);
  const caretHandleRef = useRef<AiInputCaretHandle | null>(null);
  const bridge = getNativeBridge().pointToAsk;
  const selection = view?.selection ?? 0;
  const mode = view?.mode;
  const act = (command: PointToAskAction) => bridge.act({ selection, command });
  const errText = (k: DictationErrorKind) =>
    ({
      permission: m.chat_dictation_permission_title,
      "mic-failed": m.chat_dictation_mic_failed,
      unavailable: m.chat_dictation_unavailable,
      empty: m.chat_dictation_empty,
      interrupted: m.chat_dictation_interrupted,
      failed: m.chat_dictation_failed,
    })[k]();
  const dictationDeps = {
    beforeStart: () => {
      if (!canStartPointToAskDictation(view)) return false;
      setVoiceError(undefined);
      if (typeof navigator?.mediaDevices?.getUserMedia === "function") return true;
      setVoiceError(errText("unavailable"));
      return false;
    },
    fetchTicket: () => bridge.dictationTicket(),
    transcribeBatch: async (audio: Uint8Array) =>
      (await bridge.transcribeDictation({ audio })).transcript,
    onInsert: (text: string, caret?: DictationCaretRange) => {
      setVoiceError(undefined);
      const { nextDraft, caretOffset } = insertDictationText(
        draftInputRef.current,
        text,
        caret
      );
      draftInputRef.current = nextDraft;
      pendingCaretRef.current = caretOffset;
      setDraftInput(nextDraft);
    },
    onError: (kind: DictationErrorKind) => setVoiceError(errText(kind)),
    readCaret: () => caretHandleRef.current?.readSelection() ?? undefined,
  };
  const controllerRef = useRef<DictationController | null>(null);
  controllerRef.current ??= new DictationController(dictationDeps);
  const dictation = controllerRef.current;
  dictation.setDeps(dictationDeps);
  const voice = useSyncExternalStore(
    dictation.subscribe,
    dictation.getSnapshot,
    dictation.getSnapshot
  );
  const cancel = () => (dictation.cancel(), void act({ action: "cancel" }));
  const cancelRef = useRef(cancel);
  const voicePhaseRef = useRef(voice.phase);
  useLayoutEffect(() => {
    draftInputRef.current = draftInput;
    cancelRef.current = cancel;
    voicePhaseRef.current = voice.phase;
    if (pendingCaretRef.current !== null) {
      caretHandleRef.current?.placeCaret(pendingCaretRef.current);
      pendingCaretRef.current = null;
    }
  });
  useEffect(() => {
    dictation.cancel();
    setDraftInput("");
    setVoiceError(undefined);
  }, [dictation, selection]);
  useEffect(() => () => dictation.cancel(), [dictation]);
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key !== "Escape" || e.defaultPrevented || e.isComposing) return;
      e.preventDefault();
      if (voicePhaseRef.current !== "idle") dictation.cancel();
      else cancelRef.current();
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [dictation]);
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
          onHover={(x, y) => void act({ action: "hover", x, y })}
          onSelect={(x, y) => void act({ action: "select", x, y })}
          onSelectRegion={(r) => act({ action: "selectRegion", ...r })}
          onCancel={cancel}
        />
      )}
      {view.mode === "panel" && (
        <PointToAskPanel
          {...view}
          input={draftInput}
          onInputChange={(next) => {
            setDraftInput(next);
            if (voiceError) setVoiceError(undefined);
          }}
          caretHandleRef={caretHandleRef}
          clipboard={nativePlatformClipboard}
          onOpenLink={(url) => void openUrlInExternalBrowser(url)}
          voicePhase={voice.phase}
          voiceLevel={voice.voiceLevel}
          voicePending={voice.pending}
          voiceTranscript={voice.liveTranscript}
          voiceError={voiceError}
          onVoicePress={dictation.start}
          onVoiceCancel={dictation.cancel}
          onVoiceConfirm={() => void dictation.confirm()}
          onInteractive={(value) => void act({ action: "interactive", value })}
          onFillBack={(messageId) => void act({ action: "fillBack", messageId })}
          onSubmit={(text) => {
            dictation.cancel();
            setVoiceError(undefined);
            void act({ action: "submit", text });
          }}
          onRetry={() => void act({ action: "retry" })}
          onOpenMain={() => (dictation.cancel(), void act({ action: "openMain" }))}
          onClose={cancel}
        />
      )}
    </div>
  );
}
