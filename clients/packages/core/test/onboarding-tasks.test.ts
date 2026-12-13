import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { OnboardingTasksValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const tasksPath = "/v1/comma/workspaces/ws_1/onboarding/tasks";
const reportPath = "/v1/comma/workspaces/ws_1/onboarding/computer-context";

function setup(host = new FakeHost()) {
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const stops: (() => void)[] = [];
  const watch = (topic: Topic) => {
    const k = topicKey(topic);
    stops.push(
      client.subscribe(
        topic,
        (v) => values.set(k, v),
        () => undefined
      )
    );
    return () => values.get(k) as OnboardingTasksValue | null | undefined;
  };
  const closeAll = async () => {
    for (const stop of stops.splice(0)) stop();
    await host.time!.pass(10);
  };
  core.observeSession(signedIn());
  return { host, core, client, time: host.time!, api: host.api, watch, closeAll };
}

describe("onboardingTasks topic and desktop computer context reporting", () => {
  it("loads starter tasks and refreshes when desktop reports computer context", async () => {
    const t = setup();
    let reported = false;
    t.api.on("GET", tasksPath, () =>
      json(
        200,
        reported
          ? {
              source: "computer",
              device_name: "Alex Mac",
              observed_at: 1795627000,
              tasks: [
                {
                  id: "repo:my-saas-app",
                  title: "Review open PRs & issues in my-saas-app",
                  reason: "Recently active on Alex Mac",
                  prompt: "Check open pull requests in my-saas-app.",
                  brand: "github",
                  required_plugins: [
                    { id: "github", name: "GitHub", brand: "github", installed: false },
                  ],
                },
              ],
            }
          : {
              source: "starter",
              device_name: null,
              observed_at: null,
              tasks: [
                {
                  id: "starter:news",
                  title: "Brief me on today’s top tech news",
                  reason: null,
                  prompt: "Brief me on tech news.",
                  brand: "comma",
                  required_plugins: [],
                },
              ],
            }
      )
    );
    t.api.on("PUT", reportPath, () => {
      reported = true;
      return json(200, { ok: true, observed_at: 1795627000 });
    });

    const shown = t.watch({
      topic: "onboardingTasks",
      workspace: "ws_1",
      locale: "en-US",
    });
    await t.time.pass(100);
    expect(shown()).toEqual({
      source: "starter",
      deviceName: null,
      observedAt: null,
      tasks: [
        {
          id: "starter:news",
          title: "Brief me on today’s top tech news",
          reason: null,
          prompt: "Brief me on tech news.",
          brand: "comma",
          requiredPlugins: [],
        },
      ],
    });

    const res = await t.client.call("onboarding.reportComputerContext", {
      workspace: "ws_1",
      deviceName: "Alex Mac",
      platform: "macos",
      installedApps: ["slack"],
      activeRepos: [
        {
          name: "my-saas-app",
          branch: "feat/billing",
          remoteHost: "github.com",
          updatedAt: 1795626900,
        },
      ],
      recentDocs: [],
    });
    expect(res).toEqual({ ok: true, observedAt: 1795627000 });

    await t.time.pass(100);
    expect(shown()?.source).toBe("computer");
    expect(shown()?.deviceName).toBe("Alex Mac");
    expect(shown()?.tasks[0]?.id).toBe("repo:my-saas-app");
    expect(shown()?.tasks[0]?.requiredPlugins).toEqual([
      { id: "github", name: "GitHub", brand: "github", installed: false },
    ]);

    await t.closeAll();
  });
});
