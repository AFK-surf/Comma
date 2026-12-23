// Runs the phone apps' bundle in Hermes's command-line runtime, the release the apps carry, with the app's side of
// the bridge faked (mobile-check-native.js): the core must start there, as each app starts it, and say that nobody is
// signed in. The bundle must also stay within MAX_BUNDLE_BYTES: what the phones load before the core can start.
//
//   node scripts/mobile-check.ts
import { execFile } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { bundle, hermesTools } from "./mobile-bundle.ts";

const here = dirname(fileURLToPath(import.meta.url));
const execFileAsync = promisify(execFile);
/**
 * The bundle's size now (1.75 MB on 2026-11-14), with a little room: a change that needs more raises it, saying why.
 * Raised from 1_750_000 when `main` had 251 bytes of it left and a Markdown rule of 300 bytes no longer fitted.
 * It also takes a foldable device's postures (screen-postures.ts), which the phones send through the core.
 * Raised from 1_780_000 for collaborative Tasks and People (`collaborations.*`, `taskRequests.people`), which the
 * phones' People tab reads through the core.
 * Raised from 1_800_000 to 1_830_000 for the shared `taskFeed` topic, calls, and milestone activity projection
 * (`task-feed.ts`).
 * Raised from 1_830_000 to 1_860_000 for team workspace contracts (`team-workspaces.ts`), pending invitations and
 * same-org colleagues topics, and multi-workspace domain isolation.
 * Raised from 1_860_000 to 1_870_000 for IM guest Magic Link claim preview and redemption (`im-guest.ts`).
 * Raised from 1_870_000 to 1_880_000 for the Team Workspace settings topics and calls (`team-admin.ts`): the org
 * overview, its member page, and the org profile, model policy, leave and member writes.
 * Raised to 1_890_000 for Team Workspace organization MCP topics and admin calls on top of the existing core.
 * Raised to 1_900_000 for the personal cloud meeting bot (`personal-meetings.ts`): its settings and meetings topic,
 * its join, leave and settings calls, and the desktop recorder's double-recording check, which the core owns.
 * Raised to 1_910_000 for resumable multipart meeting recording uploads in `meeting/tasks.ts` (part checkpointing,
 * expired-session recovery, and legacy finalize fallback).
 * Raised to 1_920_000 for the desktop's call to the Router (`voice-call.ts`): resuming a dropped call
 * (`session.resume`), `client.metrics`, and the call's state, delegations and captions, which the core owns.
 * Raised to 1_930_000 for local recording pending-sync projection and discard calls on `meetingRecorder`
 * (`pendingSyncs`, `meetingRecorder.discardPendingSync`, and personal cloud bot failure-state tracking).
 * Raised to 1_940_000 for `ChatSuggestions` live conversation snapshot observation, busy hiding,
 * `deferred` in-place retry, and conditional `known_target_message_id` revalidation (`chat-suggestions.ts`,
 * `api-schemas.ts`), which added ~5 KB on top of `main`'s 4.5 KB remaining headroom.
 * Raised to 1_950_000 for Team Task repository snapshots (`repo-snapshots.ts`), team collaboration message
 * forwarding (`collaboration-forwards.ts`, `forwardMessage.ts`), and colleague reachability/blocking
 * (`task-requests.ts`).
 * Raised to 1_960_000 for recommendation snapshot `origins` sidecar schema and expansion in
 * `@comma/recommendation-contract` (`recommendationOriginSchema`), which pushed the bundle to 1,950,546 bytes.
 * Raised to 1_970_000 for streaming agent reply pipeline optimizations (`chat/http.ts`, `markdown/parse.ts`,
 * `markdown/syntax.ts`, `channelStateChange.ts`), team/personal workspace alignment (`collaborations.ts`), and
 * `collaboration-forwards.ts` member forwarding, which pushed the bundle to 1,960,143 bytes.
 * Raised to 1_980_000 for per-account SQLite stale-while-revalidate persistence and write invalidation across 13 core
 * modules (`account-sessions`, `compute`, `devices`, `drive`, `miniapps`, `models`, `recommendations`, `router-keys`,
 * `tailnet`, `task-shares`, `tasks-archive`, `voice`, and `proactive`), which pushed the bundle to 1,976,040 bytes.
 * Raised to 1_990_000 for Team Workspace local recording isolation and start-time workspace rebind in
 * `meeting/tasks.ts` / `meeting/recorder.ts` plus local archive i18n copy, which pushed the bundle to ~1,982 KB.
 * Raised to 2_000_000 for localized meeting archive failure states, reactive locale refresh on `pendingSyncs`,
 * and legacy `group_id` workspace lookup in `meeting/tasks.ts` / `meeting/errors.ts` (~1,990 KB).
 * Raised to 2_015_000 for Team Workspace Organization Drive upload/delete, cursor pagination, and
 * failed-upload retry byte budgeting in `drive/index.ts` / `drive/transfers.ts` (~2,002 KB).
 * Raised to 2_025_000 for immediate leave/decline eviction and mutation-epoch stale-GET fencing
 * in `collaborations.ts`, which pushed the bundle to 2,015,274 bytes.
 * Raised to 2_035_000 for `drive.downloadBatch` folder-preserving batch downloads and Store-mode
 * ZIP archiving in `drive/transfers.ts` / `drive/zip.ts`, which pushed the bundle to 2,027,236 bytes.
 * Raised to 2_050_000 for personal IM send confirmation digest (`personalImDigest.ts`), request decoding,
 * and settings/audit core calls (`personal-im.ts`), which added ~5.1 KB (2,040,073 bytes).
 * Raised to 2_065_000 for Quick CUA `text_only` `session.start` framing and `textOnly` `lastEnd` suppression
 * in `voice-call.ts` (after recent main voice additions), which pushed the bundle to 2,050,519 bytes.
 * Raised to 2_085_000 for the App Store Connect core module (`app-store-connect.ts`: its status, view, summary and
 * screenshot topics and its calls), which pushed the bundle to 2,075,820 bytes.
 * Raised to 2_135_000 for the shared Router Chat Thread engine (`router-threads.ts`), `ConversationChannel`
 * `scope=main/all` and SSE `event: message` hot path, `api-schemas.ts` / `@comma/chat-contract` thread contracts,
 * and `showThreadRepliesInMain` setting, which pushed the bundle to 2,123,454 bytes.
 * Raised to 2_145_000 for exact task reread ordering merge in tasks.ts (#8660) on top of recent main additions, which pushed the bundle to 2,135,281 bytes.
 */
const MAX_BUNDLE_BYTES = 2_145_000;
const dir = mkdtempSync(join(tmpdir(), "comma-mobile-check-"));
try {
  const script = join(dir, "core.js");
  await bundle(script);
  const bytes = statSync(script).size;
  if (bytes > MAX_BUNDLE_BYTES)
    throw new Error(
      `the phones' core bundle is ${bytes} bytes, above MAX_BUNDLE_BYTES (${MAX_BUNDLE_BYTES}): load less at start, or raise it saying why`
    );
  // Both platforms run at once, each from its own file, and both settle before the finally removes their files.
  // Each report prints in this order once both have ended, Hermes's stderr first, so one platform's failure cannot
  // hide the other's.
  const platforms = ["android", "ios"];
  const settled = await Promise.allSettled(
    platforms.map(async (platform) => {
      const whole = join(dir, `check-${platform}.js`);
      writeFileSync(
        whole,
        [
          `var checkPlatform = ${JSON.stringify(platform)};`,
          readFileSync(join(here, "mobile-check-native.js"), "utf8"),
          readFileSync(script, "utf8"),
          readFileSync(join(here, "mobile-check-run.js"), "utf8"),
        ].join("\n;\n")
      );
      try {
        const { stdout, stderr } = await execFileAsync(
          hermesTools().hermes,
          ["-w", "-block-scoping", "-Xmicrotask-queue", whole],
          { encoding: "utf8", maxBuffer: 16 * 1024 * 1024 }
        );
        return { out: stdout, stderr, error: undefined };
      } catch (error) {
        const { stdout, stderr } = error as { stdout?: string; stderr?: string };
        return { out: stdout ?? "", stderr: stderr ?? "", error };
      }
    })
  );
  const errors: unknown[] = [];
  for (const [i, result] of settled.entries()) {
    const platform = platforms[i];
    if (result.status === "rejected") {
      errors.push(result.reason);
      continue;
    }
    const { out, stderr, error } = result.value;
    process.stderr.write(stderr);
    if (error !== undefined) {
      process.stderr.write(out);
      errors.push(error);
      continue;
    }
    const said = out
      .split("\n")
      .filter((line) => line.startsWith("SAID "))
      .map(
        (line) =>
          JSON.parse(line.slice(5)) as { id: number; value?: { phase?: string } }
      );
    const phases = said.filter((m) => m.id === 1).map((m) => m.value?.phase);
    if (out.includes("FATAL ") || phases.at(-1) !== "signed_out") {
      process.stderr.write(out);
      errors.push(
        new Error(
          `the core did not reach signed_out in Hermes as ${platform} starts it (it said: ${phases.join(", ")})`
        )
      );
      continue;
    }
    process.stdout.write(
      `the core started in Hermes as ${platform} starts it: session ${phases.join(" → ")}\n`
    );
  }
  for (const error of errors.slice(1)) process.stderr.write(`${String(error)}\n`);
  if (errors.length > 0) throw errors[0];
} finally {
  rmSync(dir, { recursive: true, force: true });
}
