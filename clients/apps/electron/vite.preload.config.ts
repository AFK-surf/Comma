import { defineConfig } from "vite";
import { nativeCapabilityArtifacts } from "../../vite/native-capability-artifacts";

export default defineConfig({
  plugins: [nativeCapabilityArtifacts()],
  build: {
    rolldownOptions: {
      external: ["electron"],
    },
  },
});
