import {
  insertDictationText,
  mergeDictationSegments,
  resampleTo16kPcm16,
  type DictationCaretRange,
} from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import type { AiInputCaretHandle } from "@comma/ui/components/ai-input";
import { toast } from "@comma/ui/components/toast";
import { useCallback, useEffect, useId, useRef, useSyncExternalStore } from "react";
import { useCall } from "@comma/core-client";
import { needsDesktopApp, requestDesktopApp } from "../../DesktopAppPrompt";
import { useDesktopCall } from "../../voice/DesktopCall";
import { DictationController, type DictationErrorKind } from "./dictationController";

export { insertDictationText, mergeDictationSegments, resampleTo16kPcm16 };
export type CaretRange = DictationCaretRange;

export function useComposerDictation({
  caretHandleRef,
  enabled,
  onInsert,
}: {
  caretHandleRef: React.RefObject<AiInputCaretHandle | null>;
  enabled: boolean;
  onInsert: (text: string, caret?: CaretRange) => void;
}) {
  const call = useCall();
  const messages = useCommaMessages();
  const inVoiceCall = useDesktopCall() !== null;
  const toastId = `chat-dictation-${useId()}`;

  const showPermissionToast = useCallback(() => {
    const bridge = getNativeBridge();
    toast.error(() => messages.chat_dictation_permission_title(), {
      actions: [
        {
          label: () => messages.chat_voice_capture_open_settings(),
          onPress: () => {
            void bridge.appPreferences
              .requestMicrophoneAuthorization()
              .catch(() => undefined);
          },
        },
      ],
      description: () => messages.chat_dictation_permission_detail(),
      id: toastId,
      testId: "chat-dictation-permission",
    });
  }, [messages, toastId]);

  const handleError = useCallback(
    (kind: DictationErrorKind) => {
      switch (kind) {
        case "permission":
          showPermissionToast();
          return;
        case "mic-failed":
          toast.error(messages.chat_dictation_mic_failed(), {
            id: toastId,
            testId: "chat-dictation-error",
          });
          return;
        case "unavailable":
          toast.error(messages.chat_dictation_unavailable(), {
            id: toastId,
            testId: "chat-dictation-error",
          });
          return;
        case "empty":
          toast.error(messages.chat_dictation_empty(), {
            id: toastId,
            testId: "chat-dictation-empty",
          });
          return;
        case "interrupted":
          toast.error(messages.chat_dictation_interrupted(), {
            id: toastId,
            testId: "chat-dictation-interrupted",
          });
          return;
        case "failed":
          toast.error(messages.chat_dictation_failed(), {
            id: toastId,
            testId: "chat-dictation-error",
          });
      }
    },
    [messages, showPermissionToast, toastId]
  );

  const beforeStart = useCallback(() => {
    if (!enabled) return false;
    if (needsDesktopApp()) {
      requestDesktopApp("voice");
      return false;
    }
    if (inVoiceCall) {
      toast.error(messages.chat_dictation_in_call(), {
        id: toastId,
        testId: "chat-dictation-in-call",
      });
      return false;
    }
    if (
      typeof navigator === "undefined" ||
      typeof navigator.mediaDevices?.getUserMedia !== "function"
    ) {
      handleError("unavailable");
      return false;
    }
    return true;
  }, [enabled, handleError, inVoiceCall, messages, toastId]);

  const fetchTicket = useCallback(() => call("quickChat.dictationTicket", {}), [call]);

  const transcribeBatch = useCallback(
    async (audio: Uint8Array) => {
      const result = await call("recordings.transcribe", {
        audio,
        purpose: "dictation",
      });
      return result.transcript;
    },
    [call]
  );

  const readCaret = useCallback(
    () => caretHandleRef.current?.readSelection() ?? undefined,
    [caretHandleRef]
  );

  const controllerRef = useRef<DictationController | null>(null);
  if (!controllerRef.current) {
    controllerRef.current = new DictationController({
      beforeStart,
      fetchTicket,
      onError: handleError,
      onInsert,
      readCaret,
      transcribeBatch,
    });
  }
  const controller = controllerRef.current;
  controller.setDeps({
    beforeStart,
    fetchTicket,
    onError: handleError,
    onInsert,
    readCaret,
    transcribeBatch,
  });

  const snapshot = useSyncExternalStore(
    controller.subscribe,
    controller.getSnapshot,
    controller.getSnapshot
  );

  useEffect(() => () => controller.cancel(), [controller]);

  return {
    cancel: controller.cancel,
    confirm: controller.confirm,
    liveTranscript: snapshot.liveTranscript,
    pending: snapshot.pending,
    phase: snapshot.phase,
    start: controller.start,
    voiceLevel: snapshot.voiceLevel,
  };
}
