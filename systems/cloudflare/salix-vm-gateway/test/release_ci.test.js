import { describe, expect, test, vi } from "vitest";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import {
  checkImageReleasePage,
  containerApplicationDigest,
  containerApplicationId,
  optionalContainerApplicationId,
  businessContainerInstances,
  probeImageContainer,
  connectorImageVersionFromHealthz,
  findVersionIdByTag,
  findUploadedVersionId,
  inferWorkerReleaseKind,
  imageReleasePlan,
  sameSandboxRuntimeSources,
  fetchContainerPages,
  flattenContainerInstances,
  resolveActiveVersionId,
  resolveReleaseFacts,
  requireInactiveContainerInstances,
  runningContainerOwners,
  workloadsForApplication,
  salixReleaseRequest,
  signedGatewayHeaders,
  validateHealthzPayload,
} from "../scripts/release-ci.mjs";
import { signRequest } from "../src/auth";
import { ContainerControl } from "../src/control";

// Exercise the release client with the real durable command protocol. The
// provider stops the first Container once, as an image rollout does.
function imageProbeRollout(blocked) {
  let saved, running = false, statuses = 0;
  const starts = [];
  const control = new ContainerControl({
    read: () => saved,
    write: (state) => { saved = structuredClone(state); },
    sync: async () => {},
  });
  const request = async (_base, _secret, method, path, body) => {
    const url = new URL(path, "https://gateway.test");
    const action = url.pathname.split("/").pop();
    const permit = JSON.parse(url.searchParams.get("salix_control"));
    try {
      if (action === "control") {
        if (method === "POST") await control[body.action](body.control);
        const observed = structuredClone(control.observe());
        if (method === "GET" && blocked === "changed-owner") observed.owner_id = "another-release";
        if (method === "GET" && blocked === "other-receipt") observed.last_terminal.claim_id = "another-start";
        return Response.json({ running, control: observed });
      }
      if (action === "ensure") {
        await control.run(permit, "ensure", async () => {
          starts.push({ permit, station: body.station });
          running = true;
        }, () => ({}));
        if (starts.length === 1 && blocked === "pending") {
          saved = { ...saved, pending: { ...permit, action: "ensure" } };
        }
        return Response.json({ status: "running" });
      }
      if (action === "status") {
        statuses++;
        if (starts.length === 1 && statuses === 2 || blocked === "never-converges" && statuses % 3 === 0) {
          running = false;
          if (blocked === "sealed") await control.seal(permit);
        }
        return Response.json({ status: running ? "running" : "stopped" });
      }
      await control.run(permit, action, async () => { if (action === "destroy") running = false; }, () => ({}), { sealed: true });
      return Response.json({ ok: true });
    } catch (error) {
      return Response.json({ error: { code: error.code || "gateway_error" } }, { status: error.status || 500 });
    }
  };
  return { request, starts, state: () => control.observe() };
}

describe("release CI helpers", () => {
  // About 40 git commands in a temporary repository: past vitest's 5 s default on a busy runner.
  test("Worker-only changes reuse the Container image while Connector changes require release", () => {
    const root = mkdtempSync(join(tmpdir(), "comma-image-inputs-"));
    const git = (...args) => execFileSync("git", args, { cwd: root, encoding: "utf8" }).trim();
    const write = (path, value) => {
      const target = join(root, path);
      mkdirSync(dirname(target), { recursive: true });
      writeFileSync(target, value);
    };
    const commit = (message) => {
      git("add", ".");
      git("commit", "-qm", message);
      return git("rev-parse", "HEAD");
    };
    try {
      git("init", "-q");
      git("config", "user.email", "release-test@example.invalid");
      git("config", "user.name", "Release Test");
      write(".github/workflows/salix-vm-gateway-image.yml", "image job\n");
      write("systems/station/src/main.ts", "station\n");
      const published = commit("published image");
      write("docs/release.md", "operator note\n");
      write("systems/station/test/connector.test.ts", "test\n");
      const docs = commit("docs and tests");
      expect(sameSandboxRuntimeSources(published, docs, root)).toBe(true);
      let previous = docs;
      for (const path of [
        "systems/runtime-images/runtime-dependencies.lock.json",
        "systems/cloudflare/salix-vm-gateway/scripts/install-harnesses.mjs",
        "systems/cloudflare/salix-vm-gateway/scripts/build-connector.sh",
        "systems/runtime-images/station/silk2wav",
        "systems/runtime-images/station/npm-tar/index.js",
        "systems/runtime-images/station/file-tools-packages",
        "systems/runtime-images/station/file-tools-requirements.txt",
      ]) {
        write(path, "changed harness material\n");
        const revision = commit("update harness material");
        const sameSources = sameSandboxRuntimeSources(previous, revision, root);
        expect(imageReleasePlan({ comma_source_revision: revision }, revision, {}, "release-1", sameSources)).toBe("publish");
        expect(inferWorkerReleaseKind({ commits: [{ modified: [path] }] })).toBe("sandbox_image");
        previous = revision;
      }
      // The station in the image, and the toolchain its Linux parts are built with.
      for (const path of ["systems/station/src/main.ts", ".github/actions/station-zig/action.yml"]) {
        write(path, "changed station material\n");
        const revision = commit("update station material");
        expect(sameSandboxRuntimeSources(previous, revision, root)).toBe(false);
        previous = revision;
      }
      write("systems/cloudflare/salix-vm-gateway/src/index.ts", "export const worker = true;\n");
      write("systems/cloudflare/salix-vm-gateway/package.json", "{}\n");
      const worker = commit("Worker-only change");
      expect(sameSandboxRuntimeSources(previous, worker, root)).toBe(true);
      write("systems/station/src/main.ts", "station\n// runtime change\n");
      const runtime = commit("runtime change");
      expect(sameSandboxRuntimeSources(published, runtime, root)).toBe(false);
      write(".github/workflows/salix-vm-gateway-image.yml", "changed image job\n");
      const job = commit("image job change");
      expect(sameSandboxRuntimeSources(runtime, job, root)).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }, 30_000);

  test("a same-run deploying fence resumes even after its image fact was recorded", () => {
    const current = {
      comma_source_revision: "a".repeat(40),
      last_sandbox_image_revision: "a".repeat(40),
    };
    const revision = current.last_sandbox_image_revision;
    expect(imageReleasePlan(current, revision, null, "release-1", true)).toBe("skip");
    const nextRevision = "c".repeat(40);
    expect(imageReleasePlan({ ...current, comma_source_revision: nextRevision },
      nextRevision, null, "release-1", true)).toBe("skip");
    expect(imageReleasePlan({ ...current, comma_source_revision: nextRevision },
      nextRevision, null, "release-1", false)).toBe("publish");
    expect(imageReleasePlan({ ...current, comma_source_revision: nextRevision },
      nextRevision, { enabled: true, maintenance_id: "release-1", phase: "deploying" },
      "release-1", true)).toBe("resume");
    expect(() => imageReleasePlan({ ...current, comma_source_revision: "c".repeat(40) },
      revision, null, "release-1", true)).toThrow("no longer serving");
    expect(() => imageReleasePlan({ ...current, comma_source_revision: null },
      revision, null, "release-1", true)).toThrow("did not report");
    expect(imageReleasePlan(current, revision, {
      enabled: true, maintenance_id: "release-1", phase: "deploying",
    }, "release-1", true)).toBe("resume");
    expect(imageReleasePlan(current, revision, {
      enabled: true, maintenance_id: "release-1", phase: "prepared",
    }, "release-1", true)).toBe("publish");
    expect(() => imageReleasePlan(current, revision, {
      enabled: true, maintenance_id: "release-2", phase: "deploying",
    }, "release-1", true)).toThrow("Another VM maintenance fence");
    expect(imageReleasePlan(current, revision, {
      enabled: true, maintenance_id: "release-2", phase: "deploying",
      reason: "sandbox_image_release",
    }, "release-1", true)).toBe("takeover");
    expect(imageReleasePlan(current, revision, {
      enabled: true, maintenance_id: "release-2", phase: "prepared",
      reason: "sandbox_image_release",
    }, "release-1", true)).toBe("takeover-prepared");
    expect(() => imageReleasePlan({ ...current, comma_source_revision: "c".repeat(40) },
      revision, { enabled: true, maintenance_id: "release-1", phase: "deploying" },
      "release-1", true)).toThrow("no longer serving");
  });

  test("Container inventory consumes every cursor and retains inactive instance rows", async () => {
    const requested = [];
    const pages = await fetchContainerPages("/id/instances", async (path, token) => {
      requested.push([path, token]);
      return token ? {
        result: { instances: [], durable_objects: [{ id: "stopped-do" }] },
        result_info: { next_page_token: null },
      } : {
        result: { instances: [{ id: "running", current_placement: { status: { container_status: "running" } } }], durable_objects: [] },
        result_info: { next_page_token: "next" },
      };
    });
    expect(requested).toEqual([["/id/instances", ""], ["/id/instances", "next"]]);
    expect(() => requireInactiveContainerInstances(flattenContainerInstances(pages))).toThrow("1 active or unknown Container instances remain");
    expect(() => requireInactiveContainerInstances(flattenContainerInstances([{
      instances: [], durable_objects: [{ id: "old-do" }, { id: "stopped-do" }],
    }]))).not.toThrow();
    expect(() => requireInactiveContainerInstances([
      { id: "unknown-do", kind: "durable_object", state: "starting" },
    ])).toThrow("1 active or unknown Container instances remain");
    await expect(fetchContainerPages("", async () => ({
      result: [], result_info: { next_page_token: "repeat" },
    }))).rejects.toThrow("cursor did not advance");
  });

  test("running instance maps to exactly one Group owner before archive", () => {
    const inventory = flattenContainerInstances([{
      instances: [{ id: "deployment-1", current_placement: { status: { container_status: "running" } } }],
      durable_objects: [{ id: "do-1", name: "salix-owned", deployment_id: "deployment-1" }],
    }]);
    const owner = { group_id: "group-one", provider: "cloudflare", resource_name: "salix-owned" };
    expect(runningContainerOwners(inventory, [owner])).toEqual([owner]);
    expect(() => runningContainerOwners(inventory, [])).toThrow("no Group Workload owner");
    expect(() => runningContainerOwners(inventory.filter((record) => record.kind === "instance"), [owner]))
      .toThrow("no exact Durable Object owner");
  });

  test("release drain waits only for Containers associated with business Workloads", () => {
    const businessName = "image-probe-sandbox-image-123-staging-cf-standard-2";
    const unrelated = ["image-probe-sandbox-image-36680743976-staging-cf-standard-2", "manual-test", "unknown-container"];
    const inventory = flattenContainerInstances([{
      instances: [businessName, ...unrelated].map((id) => ({
        id, current_placement: { status: { container_status: "running" } },
      })),
      durable_objects: [businessName, ...unrelated].map((name) => ({ name, deployment_id: name })),
    }]);
    const owner = { provider: "cloudflare", group_id: "business", resource_name: businessName };
    const business = businessContainerInstances(inventory, [owner]);
    expect(runningContainerOwners(business, [owner])).toEqual([owner]);
    expect(() => requireInactiveContainerInstances(business, [owner])).toThrow("active or unknown");
    expect(businessContainerInstances(inventory, [{ ...owner, provider: "sprites" }])).toEqual(business);
    const orphanOnly = businessContainerInstances(inventory, []);
    expect(runningContainerOwners(orphanOnly, [])).toEqual([]);
    expect(() => requireInactiveContainerInstances(orphanOnly)).not.toThrow();
  });

  test("business Containers still need a recorded archive and an exact instance owner", () => {
    const owner = { provider: "cloudflare", group_id: "business", resource_name: "salix-business" };
    const stopped = flattenContainerInstances([{
      instances: [{ id: "business", current_placement: { status: { container_status: "stopped" } } },
        { id: "orphan", current_placement: { status: { container_status: "running" } } }],
      durable_objects: [{ name: owner.resource_name, deployment_id: "business" }],
    }]);
    const business = businessContainerInstances(stopped, [owner]);
    expect(() => requireInactiveContainerInstances(business, [owner])).toThrow("active or unknown");
    expect(() => requireInactiveContainerInstances(business, [{ ...owner, archive_recorded: true }])).not.toThrow();
    const ambiguous = flattenContainerInstances([{
      instances: [{ id: "shared", current_placement: { status: { container_status: "running" } } }],
      durable_objects: [{ name: owner.resource_name, deployment_id: "shared" },
        { name: "manual-test", deployment_id: "shared" }],
    }]);
    expect(() => runningContainerOwners(businessContainerInstances(ambiguous, [owner]), [owner]))
      .toThrow("no exact Durable Object owner");
    const unknown = flattenContainerInstances([{
      instances: [], durable_objects: [{ name: owner.resource_name, deployment_id: "missing" }],
    }]);
    expect(() => requireInactiveContainerInstances(businessContainerInstances(unknown, [owner]), [owner]))
      .toThrow("active or unknown");
  });

  test("the release drain command ignores an unassociated running Container", () => {
    const root = mkdtempSync(join(tmpdir(), "comma-business-drain-"));
    const preload = join(root, "provider.mjs");
    writeFileSync(preload, `
      globalThis.fetch = async (input, options = {}) => {
        const url = new URL(input);
        console.log(JSON.stringify({ path: url.pathname, method: options.method || "GET" }));
        let payload;
        if (url.pathname.endsWith("/image-release/status")) {
          payload = { maintenance: { enabled: true, reason: "sandbox_image_release",
            phase: "prepared", maintenance_id: "sandbox-image-123-staging" } };
        } else if (url.pathname.endsWith("/image-release/workloads")) {
          payload = { data: [], next_cursor: null };
        } else if (url.pathname.endsWith("/applications/app-staging/instances")) {
          payload = { success: true, result_info: { next_page_token: null }, result: {
            instances: [{ id: "unrelated", current_placement: { status: { container_status: "running" } } }],
            durable_objects: [{ name: "manual-test-with-no-business", deployment_id: "unrelated" }],
          } };
        } else {
          throw new Error("Unexpected provider request: " + url.pathname);
        }
        return Response.json(payload);
      };
    `);
    try {
      const output = execFileSync(process.execPath, ["--import", preload,
        new URL("../scripts/release-ci.mjs", import.meta.url).pathname,
        "image-release-drain", "--maintenance-id", "sandbox-image-123-staging",
        "--application-id", "app-staging", "--profile-key", "cf-standard-2",
        "--deadline-ms", String(Date.now() + 75 * 60_000)], {
        encoding: "utf8",
        env: { ...process.env, CLOUDFLARE_ACCOUNT_ID: "test-account", CLOUDFLARE_API_TOKEN: "test-token",
          SALIX_VM_GATEWAY_BASE_URL: "https://gateway.test", SALIX_VM_GATEWAY_SECRET: "test-secret",
          SALIX_CONFIG_JSON: JSON.stringify({ web: { api_base_url: "https://salix.test", api_token: "test-token" } }) },
      });
      const requests = output.split("\n").filter((line) => line.startsWith("{")).map((line) => JSON.parse(line));
      expect(requests).toEqual([
        { path: "/v1/admin/vm/image-release/workloads", method: "GET" },
        { path: "/client/v4/accounts/test-account/containers/dash/applications/app-staging/instances", method: "GET" },
      ]);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test.each(["recovered", "unsettled", "timeout"])(
    "the release drain recovers a stopped waking Container: %s", (outcome) => {
      const root = mkdtempSync(join(tmpdir(), "comma-waking-drain-"));
      const preload = join(root, "provider.mjs");
      const provider = (outcome) => {
        let now = 1_000, recovering = false;
        Date.now = () => now;
        globalThis.setTimeout = (callback, delay) => {
          now += delay;
          return queueMicrotask(callback);
        };
        const owner = { provider: "cloudflare", group_id: "group-waking",
          resource_name: "salix-waking", profile_key: "cf-standard-1",
          status: "waking", gateway_attempt_count: 1, archive_recorded: false };
        globalThis.fetch = async (input, options = {}) => {
          const url = new URL(input);
          console.log(JSON.stringify({ path: url.pathname, method: options.method || "GET",
            ...(options.body ? { body: JSON.parse(options.body) } : {}) }));
          if (url.pathname.endsWith("/image-release/workloads")) {
            const done = recovering && outcome !== "timeout";
            const current = done ? { ...owner, status: "archived", archive_recorded: true,
              gateway_attempt_count: outcome === "unsettled" ? 1 : 0 } : owner;
            return Response.json({ data: [current,
              { ...owner, group_id: "other-profile", profile_key: "cf-standard-2",
                resource_name: "salix-other" }], next_cursor: null });
          }
          if (url.pathname.endsWith("/applications/app-staging/instances")) {
            return Response.json({ success: true, result_info: { next_page_token: null }, result: {
              instances: [{ id: "stopped", current_placement: { status: { container_status: "stopped" } } }],
              durable_objects: [{ name: owner.resource_name, deployment_id: "stopped" }],
            } });
          }
          if (url.pathname.endsWith("/image-release/archive") && options.method === "POST") {
            recovering = true;
            return Response.json({ status: "started" });
          }
          throw new Error("Unexpected request: " + url.pathname);
        };
      };
      writeFileSync(preload, "(" + provider.toString() + ")(" + JSON.stringify(outcome) + ");");
      try {
        const result = spawnSync(process.execPath, ["--import", preload,
          new URL("../scripts/release-ci.mjs", import.meta.url).pathname,
          "image-release-drain", "--maintenance-id", "sandbox-image-123-staging",
          "--application-id", "app-staging", "--profile-key", "cf-standard-1",
          "--deadline-ms", "61000"], {
          encoding: "utf8",
          env: { ...process.env, CLOUDFLARE_ACCOUNT_ID: "test-account", CLOUDFLARE_API_TOKEN: "test-token",
            SALIX_VM_GATEWAY_BASE_URL: "https://gateway.test",
            SALIX_CONFIG_JSON: JSON.stringify({ web: { api_base_url: "https://salix.test", api_token: "test-token" } }) },
        });
        expect(result.error).toBeUndefined();
        const requests = result.stdout.split("\n").filter((line) => line.startsWith("{")).map(JSON.parse);
        const recoveries = requests.filter((request) => request.method === "POST");
        expect(recoveries).toEqual(Array(outcome === "timeout" ? 2 : 1).fill({
          path: "/v1/admin/vm/image-release/archive", method: "POST",
          body: { maintenance_id: "sandbox-image-123-staging", group_id: "group-waking",
            resource_name: "salix-waking", profile_key: "cf-standard-1" },
        }));
        expect(result.status, result.stderr).toBe(outcome === "recovered" ? 0 : 1);
        if (outcome === "unsettled") expect(result.stderr).toContain("has an unsettled Gateway start");
        if (outcome === "timeout") expect(result.stderr).toContain("did not settle within 75 minutes");
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
  );

  test("a probe that keeps running disables keepAlive and does not wait for cleanup", async () => {
    vi.useFakeTimers();
    const calls = [];
    const warning = vi.spyOn(console, "warn").mockImplementation(() => {});
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      const probe = probeImageContainer({
        baseUrl: "https://gateway.test", secret: "test-secret", profileKey: "cf-standard-2",
        maintenanceId: "sandbox-image-123-staging", sourceRevision: "a".repeat(40),
      }, async (...args) => {
        calls.push(args);
        const path = new URL(args[3], args[0]).pathname;
        if (path.endsWith("/keepalive")) throw new Error("request timeout");
        if (path.endsWith("/destroy")) return { ok: false, status: 500 };
        return { ok: true, json: async () => ({ status: "running" }) };
      });
      await vi.advanceTimersByTimeAsync(60_000);
      await probe;
      const action = (call) => new URL(call[3], call[0]).pathname.split("/").pop();
      const actions = calls.map(action);
      expect(actions.slice(0, 2)).toEqual(["control", "ensure"]);
      expect(actions.slice(-3)).toEqual(["control", "keepalive", "destroy"]);
      expect(actions.slice(2, -3).every((a) => a === "status")).toBe(true);
      expect(calls[1][4].station).toMatchObject({ server: expect.stringMatching(/^wss:/), credential: expect.any(String) });
      expect(calls.at(-3)[4].action).toBe("seal");
      expect(calls.at(-2)[4]).toEqual({ keep_alive: false });
      expect(calls.every((call) => JSON.parse(new URL(call[3], call[0]).searchParams.get("salix_control")).owner_id === "sandbox-image-123-staging")).toBe(true);
      const failedRequest = vi.fn(async (...call) => action(call) === "ensure"
        ? { ok: false, status: 401 } : { ok: true });
      await expect(probeImageContainer({
        baseUrl: "https://gateway.test", secret: "test-secret", profileKey: "cf-standard-2",
        maintenanceId: "sandbox-image-456-staging", sourceRevision: "a".repeat(40),
      }, failedRequest)).rejects.toThrow("Fresh Sandbox ensure returned HTTP 401");
      expect(failedRequest.mock.calls.map(action))
        .toEqual(["control", "ensure", "control", "control", "keepalive", "destroy"]);
    } finally {
      warning.mockRestore();
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test.each([false, true])("seal timeout preserves the image probe result (startup failure: %s)", async (startupFails) => {
    vi.useFakeTimers();
    const warning = vi.spyOn(console, "warn").mockImplementation(() => {});
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const provider = imageProbeRollout();
    const startupError = new Error("provider startup failed");
    const calls = [];
    try {
      const result = probeImageContainer({ baseUrl: "https://gateway.test", secret: "test-secret",
        profileKey: "cf-standard-2", maintenanceId: "release-seal-timeout", sourceRevision: "new-revision" },
        async (...args) => {
          const action = new URL(args[3], args[0]).pathname.split("/").pop();
          calls.push(action === "control" ? `${args[2]}:${args[4]?.action || "observe"}` : action);
          if (args[4]?.action === "seal") throw new Error("request timeout");
          if (startupFails && action === "ensure") throw startupError;
          return provider.request(...args);
        }).then(() => null, (error) => error);
      await vi.advanceTimersByTimeAsync(60_000);
      expect(await result).toBe(startupFails ? startupError : null);
      expect(calls.at(-1)).toBe("POST:seal");
      expect(calls).not.toContain("keepalive");
      expect(calls).not.toContain("destroy");
      expect(warning).toHaveBeenCalledWith(expect.stringContaining("seal failed: request timeout"));
    } finally {
      warning.mockRestore();
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test.each(["cf-standard-1", "cf-standard-2"])("image probe restarts a settled Container after rollout in %s", async (profileKey) => {
    vi.useFakeTimers();
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const provider = imageProbeRollout();
    try {
      const result = probeImageContainer({ baseUrl: "https://gateway.test", secret: "test-secret",
        profileKey, maintenanceId: "release-rollout", sourceRevision: "new-revision" }, provider.request)
        .then(() => null, (error) => error);
      await vi.advanceTimersByTimeAsync(15 * 60_000);
      expect(await result).toBeNull();
      expect(provider.starts).toHaveLength(2);
      expect(provider.starts[1].permit.claim_id).not.toBe(provider.starts[0].permit.claim_id);
      expect(provider.state()).toMatchObject({ sealed: true, pending: null, last_terminal: { action: "destroy" } });
    } finally {
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test.each(["pending", "sealed", "changed-owner", "other-receipt"])("image probe does not restart a stopped Container with %s control", async (blocked) => {
    vi.useFakeTimers();
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const warning = vi.spyOn(console, "warn").mockImplementation(() => {});
    const provider = imageProbeRollout(blocked);
    try {
      const result = probeImageContainer({ baseUrl: "https://gateway.test", secret: "test-secret",
        profileKey: "cf-standard-2", maintenanceId: "release-rollout", sourceRevision: "new-revision" }, provider.request)
        .then(() => null, (error) => error);
      await vi.advanceTimersByTimeAsync(15 * 60_000);
      expect((await result).message).toBe("Fresh Sandbox did not keep running");
      expect(provider.starts).toHaveLength(1);
    } finally {
      warning.mockRestore();
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test("repeated rollout stops do not renew the image probe deadline", async () => {
    vi.useFakeTimers();
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const provider = imageProbeRollout("never-converges");
    const startedAt = Date.now();
    try {
      const result = probeImageContainer({ baseUrl: "https://gateway.test", secret: "test-secret",
        profileKey: "cf-standard-2", maintenanceId: "release-rollout", sourceRevision: "new-revision" }, provider.request)
        .then(() => null, (error) => error);
      await vi.advanceTimersByTimeAsync(15 * 60_000);
      expect((await result).message).toBe("Fresh Sandbox did not keep running");
      expect(Date.now() - startedAt).toBe(15 * 60_000);
      expect(provider.starts.length).toBeGreaterThan(1);
      expect(provider.starts.length).toBeLessThanOrEqual(180);
    } finally {
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test("malformed successful status preserves the original failure and cleanup", async () => {
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const calls = [];
    try {
      await expect(probeImageContainer({ baseUrl: "https://gateway.test", secret: "test-secret",
        profileKey: "cf-standard-2", maintenanceId: "malformed-status", sourceRevision: "revision" },
        async (_url, _secret, method, path) => {
          const action = new URL(path, "https://gateway.test").pathname.split("/").pop();
          calls.push(`${method}:${action}`);
          return action === "status" ? new Response("invalid JSON") : Response.json({ ok: true });
        })).rejects.toBeInstanceOf(SyntaxError);
      expect(calls).toEqual(["POST:control", "POST:ensure", "GET:status", "GET:control", "POST:control", "POST:keepalive", "POST:destroy"]);
    } finally {
      reported.mockRestore();
    }
  });

  test("failed probe retains its last status and exact control evidence before cleanup", async () => {
    vi.useFakeTimers();
    const reported = vi.spyOn(console, "error").mockImplementation(() => {});
    const calls = [];
    const secret = "must-not-appear-in-probe-evidence";
    try {
      const result = probeImageContainer({ baseUrl: "https://gateway.test", secret,
        profileKey: "cf-standard-2", maintenanceId: "release-evidence", sourceRevision: "new-revision" },
        async (_url, _secret, method, path) => {
          const action = new URL(path, "https://gateway.test").pathname.split("/").pop();
          calls.push(`${method}:${action}`);
          if (action === "ensure") return Response.json({ error: { code: "gateway_error", message: secret } }, { status: 500 });
          if (action === "status") return Response.json({ status: "stopped", token: secret });
          if (action === "control" && method === "GET") return Response.json({ running: false,
            secret, control: { pending: { action: "ensure", claim_id: "exact-start", secret },
              last_terminal: { action: "ensure", outcome: "completed" } } });
          return Response.json({ ok: true });
        }).then(() => null, (error) => error);
      await vi.advanceTimersByTimeAsync(15 * 60_000);
      expect((await result).message).toBe("Fresh Sandbox did not keep running");
      expect(reported).toHaveBeenCalledTimes(1);
      const output = reported.mock.calls[0][0];
      expect(output).not.toContain(secret);
      const evidence = JSON.parse(output.slice(output.indexOf("{")));
      expect(evidence.ensure).toEqual({ http_status: 500, code: "gateway_error" });
      expect(evidence.status).toEqual({ http_status: 200, status: "stopped" });
      expect(evidence.control).toMatchObject({ running: false, pending: { action: "ensure", claim_id: "exact-start" } });
      expect(calls.slice(-4)).toEqual(["GET:control", "POST:control", "POST:keepalive", "POST:destroy"]);
      expect(calls.filter((call) => call === "POST:ensure")).toHaveLength(1);
    } finally {
      reported.mockRestore();
      vi.useRealTimers();
    }
  });

  test("release drain requires an owner for every running instance", () => {
    const inventory = flattenContainerInstances([{
      instances: ["old", "other", "business"].map((id) => ({
        id, current_placement: { status: { container_status: "running" } },
      })),
      durable_objects: [
        { name: "image-probe-sandbox-image-123-staging", deployment_id: "old" },
        { name: "image-probe-sandbox-image-456-stable", deployment_id: "other" },
        { name: "salix-business", deployment_id: "business" },
      ],
    }]);
    expect(() => runningContainerOwners(inventory, [])).toThrow("no Group Workload owner");
    expect(workloadsForApplication(inventory, [
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-business", gateway_base_url: "https://other" },
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-pending", gateway_base_url: "https://staging" },
      { provider: "cloudflare", profile_key: "cf-standard-1", resource_name: "salix-business", gateway_base_url: "https://staging" },
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-other-environment", gateway_base_url: "https://other" },
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-unresolved" },
    ], "https://staging/", "cf-standard-2")).toEqual([
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-business", gateway_base_url: "https://other" },
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-pending", gateway_base_url: "https://staging" },
      { provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-unresolved" },
    ]);
  });
  test("infers worker release kind from dispatch input and changed files", () => {
    expect(
      inferWorkerReleaseKind({
        inputs: { worker_release_kind: "breaking_protocol" },
      }),
    ).toBe("breaking_protocol");
    expect(
      inferWorkerReleaseKind({
        commits: [
          { modified: ["systems/cloudflare/salix-vm-gateway/Dockerfile"] },
        ],
      }),
    ).toBe("sandbox_image");
    expect(
      inferWorkerReleaseKind({
        commits: [
          { modified: ["systems/cloudflare/salix-vm-gateway/src/app.ts"] },
        ],
      }),
    ).toBe("gateway_only");
  });

  test("resolves stable release metadata from GitHub facts", () => {
    expect(
      resolveReleaseFacts({
        event: {},
        sha: "1234567890abcdef",
        target: "staging",
        runId: "42",
        runAttempt: "3",
      }),
    ).toEqual({
      gateway_build_id: "1234567890ab",
      connector_image_version: "station-1234567890ab",
      tag: "ci-staging-42-3",
      worker_release_kind: "gateway_only",
      publish_mode: "candidate_worker",
    });

    expect(
      resolveReleaseFacts({
        event: {
          commits: [{ modified: ["systems/cloudflare/salix-vm-gateway/Dockerfile"] }],
        },
        sha: "1234567890abcdef",
        target: "staging",
        runId: "42",
        runAttempt: "3",
      }).publish_mode,
    ).toBe("check_only");

    expect(() =>
      resolveReleaseFacts({
        event: { inputs: { worker_release_kind: "sandbox_image" } },
        sha: "1234567890abcdef",
        target: "staging",
        runId: "42",
        runAttempt: "3",
        ref: "refs/heads/main",
      }),
    ).toThrow("Container release is blocked");

    expect(() =>
      resolveReleaseFacts({
        event: { inputs: { worker_release_kind: "sandbox_image" } },
        sha: "1234567890abcdef",
        target: "staging",
        runId: "42",
        runAttempt: "3",
        ref: "refs/heads/darksky/feature",
      }),
    ).toThrow("requires refs/heads/main");
  });

  test("finds active and uploaded versions from nested Wrangler payloads", () => {
    expect(
      resolveActiveVersionId({
        latest: {
          versions: [
            { versionId: "candidate", percentage: "0%" },
            { version_id: "active", percentage: "100%" },
          ],
        },
      }),
    ).toBe("active");

    expect(
      findVersionIdByTag(
        {
          result: {
            versions: [
              { id: "old", tag: "ci-old" },
              { version_id: "new", version_tag: "ci-target" },
            ],
          },
        },
        "ci-target",
      ),
    ).toBe("new");
  });

  test("keeps the active Container image identity for a Worker-only candidate", () => {
    expect(
      connectorImageVersionFromHealthz(
        {
          worker_version_id: "active",
          connector_image_version: "station-old",
        },
        "active",
      ),
    ).toBe("station-old");
    expect(() =>
      connectorImageVersionFromHealthz(
        {
          worker_version_id: "different",
          connector_image_version: "station-old",
        },
        "active",
      ),
    ).toThrow("Active Gateway version changed");
  });

  test("finds uploaded version id from wrangler upload output", () => {
    expect(
      findUploadedVersionId(`
      Uploaded salix-vm-gateway-staging (2.77 sec)
      Worker Version ID: 96939cf4-4ab4-4498-bd68-f39415cfb1d4
      To deploy this version to production traffic use the command wrangler versions deploy
    `),
    ).toBe("96939cf4-4ab4-4498-bd68-f39415cfb1d4");
  });

  test("validates healthz payload metadata", () => {
    expect(
      validateHealthzPayload(
        {
          worker_version_id: "version-1",
          gateway_build_id: "build-1",
          connector_image_version: "connector-1",
        },
        {
          candidateId: "version-1",
          gatewayBuildId: "build-1",
          connectorImageVersion: "connector-1",
        },
      ),
    ).toEqual([]);

    expect(
      validateHealthzPayload(
        {
          worker_version_id: "wrong",
          gateway_build_id: "build-1",
          connector_image_version: "connector-1",
        },
        {
          candidateId: "version-1",
          gatewayBuildId: "build-1",
          connectorImageVersion: "connector-1",
        },
      ),
    ).toHaveLength(1);
  });

  test("builds Salix release request from config JSON", () => {
    expect(
      salixReleaseRequest(
        JSON.stringify({
          web: {
            api_base_url: "https://salix.example.com///",
            api_token: "secret",
          },
        }),
        {
          candidateId: "version-1",
          releaseId: "ci-staging-42-3",
          releaseKind: "gateway_only",
        },
      ),
    ).toEqual({
      api: "https://salix.example.com",
      token: "secret",
      body: {
        desired_worker_version_id: "version-1",
        worker_release_id: "ci-staging-42-3",
        worker_release_kind: "gateway_only",
      },
    });
  });

  test("image release stops on unsettled starts and unprotected Container disks", () => {
    const digest = `sha256:${"a".repeat(64)}`;
    const applications = [
      { id: "unrelated", name: "another-app" },
      {
        id: "gateway-app",
        name: "salix-vm-gateway-staging-sandbox-staging",
        image: `registry.cloudflare.com/account/image@${digest}`,
      },
    ];
    expect(
      containerApplicationId(
        applications,
        "salix-vm-gateway-staging-sandbox-staging",
      ),
    ).toBe("gateway-app");
    expect(
      containerApplicationDigest(
        applications,
        "salix-vm-gateway-staging-sandbox-staging",
      ),
    ).toBe(digest);
    expect(optionalContainerApplicationId(
      applications,
      "salix-vm-gateway-staging-sandboxstandard1-staging",
    )).toBe("");
    expect(optionalContainerApplicationId([
      ...applications,
      { id: "new-app", name: "salix-vm-gateway-staging-sandboxstandard1-staging" },
    ], "salix-vm-gateway-staging-sandboxstandard1-staging")).toBe("new-app");

    expect(
      checkImageReleasePage({
        data: [{ group_id: "group-one", gateway_attempt_count: 0 }],
        next_cursor: "cursor-two",
      }),
    ).toBe("cursor-two");
    expect(() =>
      checkImageReleasePage({
        data: [{ group_id: "group-one", gateway_attempt_count: 1 }],
        next_cursor: null,
      }),
    ).toThrow("unsettled Gateway start");
    expect(() => checkImageReleasePage({
      data: [{ group_id: "group-one", provider: "cloudflare", profile_key: "cf-standard-2", resource_name: "salix-owned", status: "archiving", archive_recorded: false, gateway_attempt_count: 0 }],
      next_cursor: null,
    })).toThrow("unfinished archive");
    expect(() =>
      requireInactiveContainerInstances([{ id: "instance-one", kind: "instance", state: "inactive" }]),
    ).toThrow("1 active or unknown Container instances remain");
  });

  test("stopped Container needs one exact owner with a recorded archive", () => {
    const inventory = flattenContainerInstances([{
      instances: [{ id: "deployment-1", current_placement: { status: { health: "stopped" } } }],
      durable_objects: [],
    }, {
      instances: [],
      durable_objects: [{ id: "do-1", name: "salix-owned", deployment_id: "deployment-1" }],
    }]);
    const owner = { group_id: "group-one", provider: "cloudflare", resource_name: "salix-owned", status: "archived", archive_recorded: true };
    expect(runningContainerOwners(inventory, [owner])).toEqual([]);
    expect(() => requireInactiveContainerInstances(inventory, [owner])).not.toThrow();
    expect(() => requireInactiveContainerInstances(inventory, [{ ...owner, archive_recorded: false }]))
      .toThrow("2 active or unknown Container instances remain");
    const failed = flattenContainerInstances([{
      instances: [{ id: "deployment-failed", current_placement: { status: { container_status: "failed" } } }],
      durable_objects: [{ id: "do-failed", name: "salix-owned", deployment_id: "deployment-failed" }],
    }]);
    expect(() => requireInactiveContainerInstances(failed, [owner])).not.toThrow();
    expect(() => requireInactiveContainerInstances(flattenContainerInstances([{
      instances: [],
      durable_objects: [{ id: "orphan", name: "salix-owned", deployment_id: "missing" }],
    }]))).toThrow("1 active or unknown Container instances remain");
  });

  test("image probe signature matches Gateway authorization", async () => {
    const encoded = JSON.stringify({ operation: "probe-1", action: "status" });
    const path = "/internal/v1/sandboxes/probe-1/proxy/archive";
    const headers = signedGatewayHeaders(
      "test-secret",
      "POST",
      path,
      encoded,
      "1780000000",
      "nonce-one",
      "request-one",
    );
    const expected = await signRequest(
      "test-secret",
      "POST",
      path,
      "1780000000",
      "nonce-one",
      new TextEncoder().encode(encoded).buffer,
    );
    expect(headers["x-salix-signature"]).toBe(expected);
  });
});
