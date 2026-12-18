import { describe, expect, it } from "vitest";
import { ascOptimistic } from "../src/app-store-connect.ts";
import type { AscAppClips, AscXcodeCloud } from "../src/contract.ts";

const xcode: AscXcodeCloud = {
  configured: true,
  workflows: [
    { id: "wf-pr", name: "Pull Requests", is_enabled: true },
    { id: "wf-release", name: "Release", is_enabled: true },
  ],
  git_references: [
    { id: "ref-main", name: "main", kind: "BRANCH" },
    { id: "ref-v1", name: "v1.0", kind: "TAG" },
  ],
  build_runs: [
    {
      id: "run-412",
      number: 412,
      execution_progress: "COMPLETE",
      completion_status: "FAILED",
      workflow_id: "wf-pr",
      workflow_name: "Pull Requests",
      git_reference: "feature/voice",
      git_reference_kind: "BRANCH",
      source_commit: {
        sha: "9f3c2a1",
        message: "Stream voice",
        author: "Mia",
        html_url: null,
      },
    },
  ],
};

describe("a change made from Xcode Cloud shows before App Store Connect answers", () => {
  it("runs a build again: its workflow, branch and commit wait at the top", () => {
    const next = ascOptimistic(
      "xcode-cloud",
      "builds",
      {
        action: "rerun",
        build_run_id: "run-412",
      },
      xcode
    ) as AscXcodeCloud;
    expect(next.build_runs.map((run) => run.id)).toEqual([
      "pending-run-412",
      "run-412",
    ]);
    expect(next.build_runs[0]).toMatchObject({
      execution_progress: "PENDING",
      number: null,
      workflow_name: "Pull Requests",
      git_reference: "feature/voice",
      source_commit: { sha: "9f3c2a1" },
    });
  });

  it("starts a workflow on the tag the person picked", () => {
    const next = ascOptimistic(
      "xcode-cloud",
      "builds",
      {
        action: "start",
        workflow_id: "wf-release",
        git_reference_id: "ref-v1",
      },
      xcode
    ) as AscXcodeCloud;
    expect(next.build_runs[0]).toMatchObject({
      execution_progress: "PENDING",
      workflow_name: "Release",
      git_reference: "v1.0",
      git_reference_kind: "TAG",
    });
  });
});

describe("a change of the App Clip card shows at once", () => {
  it("takes the new subtitle of one language and the button of the card", () => {
    const clips: AscAppClips = {
      app_clips: [
        {
          id: "clip-1",
          bundle_id: "surf.comma.ios.Clip",
          default_experiences: [
            {
              id: "exp-1",
              action: "OPEN",
              localizations: [
                { id: "loc-en", locale: "en-US", subtitle: "Start a Task" },
                { id: "loc-zh", locale: "zh-Hans", subtitle: "开始一个任务" },
              ],
            },
          ],
        },
      ],
    };
    const next = ascOptimistic(
      "app-clips",
      "",
      {
        experience_id: "exp-1",
        localization_id: "loc-en",
        subtitle: "Start a Task in one tap",
        clip_action: "VIEW",
      },
      clips
    ) as AscAppClips;
    const experience = next.app_clips[0]!.default_experiences[0]!;
    expect(experience.action).toBe("VIEW");
    expect(experience.localizations.map((l) => l.subtitle)).toEqual([
      "Start a Task in one tap",
      "开始一个任务",
    ]);
  });
});
