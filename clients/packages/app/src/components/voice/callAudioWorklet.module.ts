// The call's AudioWorklet module (callAudio.ts loads it by URL): its processors, registered in the worklet's scope.
import {
  type CallAudioWorkletScope,
  defineCallAudioProcessors,
} from "./callAudioWorklet";

defineCallAudioProcessors(globalThis as unknown as CallAudioWorkletScope);
