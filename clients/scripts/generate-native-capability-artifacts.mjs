#!/usr/bin/env node
import { ensureNativeCapabilityArtifacts } from "./native-capability-artifacts.mjs";

const wrote = await ensureNativeCapabilityArtifacts();
console.log(
  wrote.length > 0
    ? wrote.map((file) => `Wrote ${file}`).join("\n")
    : "Native capability artifacts are current."
);
