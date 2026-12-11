import type { Plugin } from "vite";
import { ensureNativeCapabilityArtifacts } from "../scripts/native-capability-artifacts.mjs";

/**
 * Makes the native capability artifacts (../scripts/native-capability-artifacts.mjs)
 * before Vite resolves any module, so a build or test run never needs them tracked.
 */
export function nativeCapabilityArtifacts(): Plugin {
  return {
    name: "comma-native-capability-artifacts",
    enforce: "pre",
    async config() {
      await ensureNativeCapabilityArtifacts();
    },
  };
}
