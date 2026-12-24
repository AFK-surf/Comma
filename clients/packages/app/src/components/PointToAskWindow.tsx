import { insertDictationText, type DictationCaretRange } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import {
  getNativeBridge,
  pointToAskCloseMs,
  type PointToAskView,
  type PointToAskAction,
} from "@comma/native-bridge";
import type { AiInputCaretHandle } from "@comma/ui/components/ai-input";
import {
  PointToAskOverlay,
  PointToAskPanel,
} from "@comma/ui/components/PointToAskSurface";
import {
  useCallback,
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
  const [leaving, setLeaving] = useState(false);
  const labelRef = useRef<HTMLSpanElement>(null);
  const [draftInput, setDraftInput] = useState("");
  const [voiceError, setVoiceError] = useState<string | undefined>();
  const draftInputRef = useRef(draftInput);
  const pendingCaretRef = useRef<number | null>(null);
  const caretHandleRef = useRef<AiInputCaretHandle | null>(null);
  const viewRef = useRef(view);
  const bridge = getNativeBridge().pointToAsk;
  const selection = view?.selection ?? 0;
  const mode = view?.mode;
  // A session opened meanwhile is not this one's to take away.
  const left = useCallback(() => {
    setView((now) => (now?.selection === selection ? null : now));
    setLeaving(false);
  }, [selection]);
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
    viewRef.current = view;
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
      // A closed panel goes back to its label first. Main keeps the window up for that.
      const leaves = !next && viewRef.current?.mode === "panel";
      setLeaving(leaves);
      if (leaves) return dictation.cancel();
      setView((prev) =>
        next?.bundleId &&
        prev?.selection === next.selection &&
        prev.bundleId === next.bundleId &&
        !next.appIcon
          ? { ...next, appIcon: prev.appIcon }
          : next
      );
    });
  }, [bridge, dictation]);
  useEffect(() => {
    if (!leaving) return;
    // A window hidden early plays no more frames, so the panel would still be there at the next pick.
    const onHidden = () => void (document.hidden && left());
    onHidden();
    document.addEventListener("visibilitychange", onHidden);
    return () => document.removeEventListener("visibilitychange", onHidden);
  }, [leaving, left]);
  useEffect(() => {
    if (!selection) void bridge.act({ selection: 0, command: { action: "ready" } });
  }, [bridge, selection]);
  useLayoutEffect(() => {
    if (mode) void bridge.act({ selection, command: { action: "paint" } });
  }, [mode, bridge, selection]);
  if (!view) return null;
  const { anchor } = view;
  return (
    <div
      key={selection}
      style={
        anchor && {
          left: anchor.x,
          top: anchor.top,
          height: anchor.bottom - anchor.top,
        }
      }
      className={
        anchor &&
        [
          "pointer-events-none fixed flex w-full max-w-[420px]",
          anchor.up ? "flex-col-reverse" : "flex-col",
        ].join(" ")
      }
    >
      {(view.mode === "picking" || anchor) && (
        <PointToAskOverlay
          {...view}
          labelRef={labelRef}
          leaving={leaving}
          asked={view.messages.length > 0}
          onHover={(x, y) => void act({ action: "hover", x, y })}
          onSelect={(x, y) => void act({ action: "select", x, y })}
          onSelectRegion={(r) => act({ action: "selectRegion", ...r })}
          onCancel={cancel}
        />
      )}
      {/* The room between the limit and the panel. A panel that needs more pushes into it. */}
      {anchor && (
        <div
          style={{
            flex: `0 1 ${anchor.up ? anchor.bottom - anchor.y : anchor.y - anchor.top}px`,
          }}
        />
      )}
      {view.mode === "panel" && (
        <PointToAskPanel
          {...view}
          labelRef={labelRef}
          leaving={leaving}
          closeMs={pointToAskCloseMs}
          onLeft={left}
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
