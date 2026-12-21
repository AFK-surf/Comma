import { writeFile } from "node:fs/promises";
import { join } from "node:path";
import { buildRecorder } from "./build-recorder.ts";
import { ensureChatRuntimeFixtureBuilt } from "./build-chat-runtime.ts";

const dir = process.env.COMMA_RECORDER_FIXTURE_DIR!;
await Promise.all([buildRecorder(dir), ensureChatRuntimeFixtureBuilt()]);
await writeFile(join(dir, ".done"), "");
