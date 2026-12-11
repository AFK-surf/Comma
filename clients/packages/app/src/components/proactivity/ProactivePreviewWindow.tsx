import { getNativeBridge, type CommaNativeBridge } from "@comma/native-bridge";
import { useState } from "react";
import {
  ProactivePreviewWindowApp,
  type ProactivePreviewBridge,
} from "./ProactivePreviewWindowApp";
import { nativeLocalRunBridge } from "./useLocalRun";

/** What the preview window asks Main for, over its own bridge (`proactivity.*`, the window's role). */
export function nativeProactivePreviewBridge(
  native: CommaNativeBridge = getNativeBridge()
): ProactivePreviewBridge {
  const proactivity = native.proactivity;
  return {
    ...nativeLocalRunBridge(native),
    activePreview: proactivity.activePreview,
    previewDraft: (input) => proactivity.previewDraft(input),
    saveDraftLocal: (input) => proactivity.saveDraftLocal(input),
    discardDraft: (input) => proactivity.discardDraft(input),
    applyProposal: (input) => proactivity.applyProposal(input),
    openExternalSource: (input) => proactivity.openExternalSource(input),
  };
}

/** The page of the preview window Main opens (`#/proactive-preview`): the window app over Main's bridge. */
export function ProactivePreviewWindow() {
  const [bridge] = useState(() => nativeProactivePreviewBridge());
  return <ProactivePreviewWindowApp bridge={bridge} />;
}
