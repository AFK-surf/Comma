import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { CaptureResult } from "posthog-js";
import {
  createSessionProblem,
  type SessionLifecycleSnapshot,
} from "@comma/session-contract";
import type { CoreClient } from "@comma/core-client";
import { createCoreSessionHostController } from "../../session/core-session-host-controller";
import {
  beginCommaMessageSend,
  captureCommaChannelsOpened,
  captureCommaImClaim,
  captureCommaPageView,
  captureCommaWidgetFailure,
  commaAnalyticsRoute,
  sanitizeCommaAnalyticsEvent,
  startCommaAnalytics,
  captureCommaRecordingTranscriptionFailed,
  markCommaClientReady,
  reportCommaClientError,
  reportCommaGoogleLoginFailure,
} from "../client";

const sdk = vi.hoisted(() => ({
  init: vi.fn(),
  capture: vi.fn(),
  captureException: vi.fn(),
  identify: vi.fn(),
  register: vi.fn(),
  register_once: vi.fn(),
  get_property: vi.fn((_key: string): unknown => undefined),
  reset: vi.fn(),
  get_distinct_id: vi.fn(() => "anonymous"),
}));
vi.mock("posthog-js", () => ({
  default: { init: sdk.init },
}));

function session(userId?: string): SessionLifecycleSnapshot {
  const common = {
    authority: { authorityInstanceId: "test", kind: "electron_main" as const },
    contractVersion: 1 as const,
    generation: 1,
    revision: 1,
    cleanup: { revocation: "idle" as const },
  };
  return userId
    ? {
        ...common,
        phase: "signed_in",
        principal: { userId, email: "private@example.com" },
        session: {
          audience: "https://comma.test",
          expiresAtEpochSeconds: 1_900_000_000,
          sessionId: "secret-session-id",
        },
      }
    : {
        ...common,
        phase: "signed_out",
        reason: "no_session",
        principal: null,
        session: null,
      };
}

function sanitizedError(error_detail: unknown) {
  return sanitizeCommaAnalyticsEvent({
    uuid: "error-1",
    event: "$exception",
    properties: { error_kind: "unhandled_error", error_detail, $exception_list: [] },
  })?.properties;
}

function preventDefault(event: ErrorEvent) {
  event.preventDefault();
}

let dispose = () => {};
beforeEach(() => {
  localStorage.clear();
  vi.clearAllMocks();
  sdk.init.mockImplementation(() => sdk);
  sdk.get_property.mockReset();
  vi.stubGlobal("COMMA_DEFINED_POSTHOG_KEY", "phc_test");
  vi.stubGlobal("COMMA_DEFINED_POSTHOG_HOST", "https://posthog.comma.test");
  vi.stubGlobal("COMMA_DEFINED_APP_VERSION", "1.2.3");
  vi.stubGlobal("COMMA_DEFINED_BUILD_SHA", "a".repeat(40));
  window.history.replaceState(null, "", "/#/");
});
afterEach(() => {
  dispose();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

function start(userId?: string, initialSnapshot = session(userId)) {
  let listener: ((snapshot: SessionLifecycleSnapshot) => void) | undefined;
  const unsubscribe = vi.fn();
  dispose = startCommaAnalytics({
    enabled: true,
    runtime: "web",
    lifecycle: {
      getSnapshotSync: () => initialSnapshot,
      subscribe: (next) => {
        listener = next;
        return unsubscribe;
      },
    },
  });
  return { publish: (id?: string) => listener?.(session(id)), unsubscribe };
}

describe("Comma client analytics", () => {
  it("captures Main's launch once after session resolution", async () => {
    const launch = { kind: "new_profile" as const, eventId: "stable-main-launch" };
    let publish!: (snapshot: SessionLifecycleSnapshot) => void;
    const initializing = {
      ...session(),
      phase: "initializing" as const,
      principal: null,
      session: null,
    };
    dispose = startCommaAnalytics({
      enabled: true,
      runtime: "electron",
      desktopLaunch: Promise.resolve(launch),
      lifecycle: {
        getSnapshotSync: () => initializing,
        subscribe: (listener) => {
          publish = listener;
          return () => {};
        },
      },
    });
    await Promise.resolve();
    expect(
      sdk.capture.mock.calls.some(([name]) => name === "comma_desktop_launched")
    ).toBe(false);
    publish(session());
    publish(session("new-user"));
    expect(
      sdk.capture.mock.calls.filter(([name]) => name === "comma_desktop_launched")
    ).toEqual([["comma_desktop_launched", { launch_kind: "new_profile" }]]);
  });

  it.each([
    { name: "development", flavor: "dev", selfhost: undefined, key: undefined },
    { name: "self-hosted", flavor: "prod", selfhost: "true", key: undefined },
    { name: "explicitly disabled", flavor: "prod", selfhost: undefined, key: "" },
  ])(
    "keeps the $name Web build from starting the SDK",
    async ({ flavor, selfhost, key }) => {
      vi.stubEnv("COMMA_BUILD_FLAVOR", flavor);
      vi.stubEnv("COMMA_SELFHOST_BUILD", selfhost);
      vi.stubEnv("COMMA_POSTHOG_KEY", key);
      vi.stubEnv("COMMA_POSTHOG_HOST", undefined);
      vi.stubEnv("GITHUB_SHA", "a".repeat(40));
      // Vite loads build plugins in Node, outside this test's DOM module runner.
      const { loadConfigFromFile } = await import("vite");
      const loaded = await loadConfigFromFile(
        // Forge adds its own required fields to the workspace's Vite types;
        // a standalone Web build uses the original Vite environment.
        { command: "build", mode: "production" } as Parameters<
          typeof loadConfigFromFile
        >[0],
        "apps/web/vite.config.ts",
        undefined,
        "silent",
        undefined,
        "runner"
      );
      for (const name of ["COMMA_DEFINED_POSTHOG_KEY", "COMMA_DEFINED_POSTHOG_HOST"])
        vi.stubGlobal(name, JSON.parse(loaded!.config.define![name]));
      start("user-a");
      expect(sdk.init).not.toHaveBeenCalled();
      expect(sdk.identify).not.toHaveBeenCalled();
      expect(sdk.capture).not.toHaveBeenCalled();
    }
  );

  it("reports terminal login infrastructure failures without credentials and ignores cancellation", () => {
    start();
    for (const code of [
      "cancelled",
      "conflict",
      "invalid_challenge",
      "rate_limited",
      "secret-token",
    ])
      reportCommaGoogleLoginFailure(code);
    expect(sdk.captureException).not.toHaveBeenCalled();
    reportCommaGoogleLoginFailure("provider_unavailable");
    expect(sdk.captureException).toHaveBeenCalledWith(expect.any(Error), {
      error_kind: "login_unavailable",
      login_error_code: "provider_unavailable",
      severity: "critical",
    });
    sdk.captureException.mockImplementationOnce(() => {
      throw new Error("analytics offline");
    });
    expect(() => reportCommaGoogleLoginFailure("network_unavailable")).not.toThrow();
  });
  it.each(["COMMA_DEFINED_POSTHOG_KEY", "COMMA_DEFINED_POSTHOG_HOST"])(
    "makes no SDK calls without %s",
    (setting) => {
      vi.stubGlobal(setting, "");
      start();
      expect(sdk.init).not.toHaveBeenCalled();
      beginCommaMessageSend("home")("failed", "server");
      expect(sdk.capture).not.toHaveBeenCalled();
    }
  );

  it.each(["signed_in", "signed_out", "indeterminate"] as const)(
    "waits for actual Electron authority before reporting a %s startup",
    (phase) => {
      let publish: ((snapshot: SessionLifecycleSnapshot) => void) | undefined;
      const actual: SessionLifecycleSnapshot =
        phase === "indeterminate"
          ? {
              ...session("user-a"),
              phase,
              principal: null,
              session: null,
              problem: createSessionProblem("session_probe_unavailable", "initialize"),
            }
          : session(phase === "signed_in" ? "user-a" : undefined);
      // The core's `session` topic, as an Electron window hears it: nothing until the core answers.
      const core = {
        call: async () => null,
        subscribe: (_topic: unknown, onValue: (value: unknown) => void) => {
          publish = (lifecycle) => onValue({ phase: "unknown", lifecycle });
          return () => {
            publish = undefined;
          };
        },
      } as unknown as CoreClient;
      const controller = createCoreSessionHostController({
        apiBaseUrl: "assets://.",
        core,
        host: "electron",
      });
      const stop = startCommaAnalytics({
        enabled: true,
        runtime: "electron",
        lifecycle: controller.lifecycle,
      });
      dispose = () => {
        stop();
        controller.dispose?.();
      };
      markCommaClientReady();
      expect(controller.lifecycle.getSnapshotSync()).toMatchObject({
        authority: { authorityInstanceId: "core" },
        phase: "initializing",
      });
      expect(sdk.reset).not.toHaveBeenCalled();
      expect(sdk.capture).not.toHaveBeenCalled();
      publish?.(actual);
      expect(sdk.capture).toHaveBeenCalledWith("comma_session_state_changed", {
        phase,
        duration_ms: expect.any(Number),
      });
      expect(
        sdk.capture.mock.calls.filter(([event]) => event === "comma_client_opened")
      ).toHaveLength(1);
      expect(
        sdk.capture.mock.calls.filter(([event]) => event === "comma_client_ready")
      ).toHaveLength(1);
      expect(
        sdk.capture.mock.calls.filter(([event]) => event === "$pageview")
      ).toHaveLength(1);
      publish?.(actual);
      expect(
        sdk.capture.mock.calls.filter(([event]) => event === "comma_client_opened")
      ).toHaveLength(1);
    }
  );

  it("waits for session resolution before using persisted identity and restores common properties after reset", () => {
    sdk.get_property.mockImplementation((key) =>
      key === "$user_id" ? "previous-user" : undefined
    );
    const host = start(undefined, {
      ...session(),
      phase: "initializing",
      principal: null,
      session: null,
    });
    expect(sdk.capture).not.toHaveBeenCalled();
    host.publish();
    expect(sdk.reset).toHaveBeenCalledWith(true);
    expect(sdk.register).toHaveBeenLastCalledWith({
      runtime: "web",
      channel: "dev",
      window_role: "main-window",
      app_version: "1.2.3",
      build_sha: "a".repeat(40),
    });
    expect(sdk.capture).toHaveBeenCalledWith("comma_client_opened");
  });

  it("identifies only the stable user id, resets on logout and drops an old account's pending result", () => {
    const host = start("user-a");
    host.publish("user-a");
    expect(sdk.identify.mock.calls).toEqual([
      ["user-a", undefined, expect.objectContaining({ initial_landing_page: "/app" })],
    ]);
    const finish = beginCommaMessageSend("home");
    host.publish();
    host.publish("user-b");
    finish("accepted", "runtime");
    expect(sdk.reset).toHaveBeenCalledWith(true);
    expect(sdk.identify.mock.calls.map(([id]) => id)).toEqual(["user-a", "user-b"]);
    expect(
      sdk.capture.mock.calls.some(([name]) => name === "comma_message_send_accepted")
    ).toBe(false);
    expect(JSON.stringify(sdk.capture.mock.calls)).not.toContain("private@example.com");
    expect(JSON.stringify(sdk.capture.mock.calls)).not.toContain("secret-session-id");
  });

  it("reports a failed send's core error code and never its message", () => {
    const host = start("user-a");
    host.publish("user-a");
    beginCommaMessageSend("route")(
      "failed",
      "runtime",
      Object.assign(new Error("Chat session grp_secret/cnv_secret is not retained."), {
        code: "chat_not_retained",
      })
    );
    beginCommaMessageSend("route")("failed", "runtime", { code: "private text" });
    expect(
      sdk.capture.mock.calls
        .filter(([name]) => name === "comma_message_send_failed")
        .map(([, properties]) => (properties as { error_kind?: string }).error_kind)
    ).toEqual(["chat_not_retained", "other"]);
    expect(JSON.stringify(sdk.capture.mock.calls)).not.toContain("secret");
  });

  it("reports a failed recording transcription by its kind only", () => {
    const host = start("user-a");
    host.publish("user-a");
    captureCommaRecordingTranscriptionFailed({ reason: "too_large" });
    expect(
      sdk.capture.mock.calls.filter(
        ([name]) => name === "comma_recording_transcribe_failed"
      )
    ).toEqual([["comma_recording_transcribe_failed", { error_kind: "too_large" }]]);
  });

  it("reports widget failures by the runtime's own reasons, never a script's text", () => {
    const host = start("user-a");
    host.publish("user-a");
    captureCommaWidgetFailure("part", "Invalid chart data");
    // A script can throw its own data; the report keeps only the class.
    captureCommaWidgetFailure(
      "display",
      "UI script failed: Error: alice@example.com owes 42"
    );
    captureCommaWidgetFailure("part", "Card data needs places");
    captureCommaWidgetFailure("load", "private server text");
    expect(
      sdk.capture.mock.calls
        .filter(([name]) => name === "comma_widget_failed")
        .map(([, properties]) => properties)
    ).toEqual([
      { error_kind: "part", widget_reason: "Invalid chart data" },
      { error_kind: "display", widget_reason: "UI script failed" },
      { error_kind: "part", widget_reason: "Card data invalid" },
      { error_kind: "load", widget_reason: "other" },
    ]);
    expect(JSON.stringify(sdk.capture.mock.calls)).not.toContain("alice");
    expect(
      sanitizeCommaAnalyticsEvent({
        uuid: "widget-1",
        event: "comma_widget_failed",
        properties: { error_kind: "display", widget_reason: "alice@example.com" },
      })?.properties
    ).toEqual({ error_kind: "display" });
    for (let i = 0; i < 60; i++)
      captureCommaWidgetFailure("part", "Invalid text update");
    expect(
      sdk.capture.mock.calls.filter(([name]) => name === "comma_widget_failed")
    ).toHaveLength(50);
  });

  it("deduplicates navigation notifications and strips route identifiers and search values", () => {
    start("user-a");
    window.history.replaceState(
      null,
      "",
      "/?oauth_handle=private#/inbox/ws_secret/grp_secret/cnv_secret?text=private"
    );
    captureCommaPageView();
    window.dispatchEvent(new HashChangeEvent("hashchange"));
    expect(sdk.capture.mock.calls.filter(([event]) => event === "$pageview")).toEqual([
      ["$pageview", { route: "/" }],
      ["$pageview", { route: "/inbox/:workspaceId/:groupId/:conversationId" }],
    ]);
    expect(commaAnalyticsRoute("#/unknown/private?token=private")).toBe("/other");
  });

  it("keeps SDK failure out of the product flow", () => {
    sdk.init.mockImplementationOnce(() => {
      throw new Error("offline");
    });
    expect(() => start()).not.toThrow();
    start("user-a");
    sdk.capture.mockImplementationOnce(() => {
      throw new Error("offline");
    });
    expect(() => beginCommaMessageSend("home")("failed", "server")).not.toThrow();
  });

  it("removes SDK enrichment and rejects unsolicited event families", () => {
    const event: CaptureResult = {
      uuid: "event-1",
      event: "$pageview",
      properties: {
        distinct_id: "user-a",
        route: "/settings",
        token: "phc_test",
        $current_url: "file:///Users/private/app?oauth_handle=secret",
        $referrer: "https://private.test",
        $set_once: { email: "private@example.com" },
        text: "private message",
        source_message_id: "msg1_1234567890123456789",
        email: "private@example.com",
        $elements: [{ text: "private" }],
      },
      $set: { email: "private@example.com" },
      $set_once: { $initial_referrer: "https://private.test" },
    };
    const result = sanitizeCommaAnalyticsEvent(event);
    expect(result?.properties).toEqual({
      distinct_id: "user-a",
      route: "/settings",
      token: "phc_test",
      $current_url: "comma://client/settings",
      $pathname: "/settings",
    });
    expect(JSON.stringify(result)).not.toContain("private");
    expect(sanitizeCommaAnalyticsEvent({ ...event, event: "$autocapture" })).toBeNull();
    expect(sanitizeCommaAnalyticsEvent({ ...event, event: "$snapshot" })).toBeNull();
  });

  it("allows only canonical source Message IDs on visible replies", () => {
    const event: CaptureResult = {
      uuid: "event-1",
      event: "comma_reply_first_visible",
      properties: { source_message_id: "msg1_1234567890123456789" },
    };
    expect(sanitizeCommaAnalyticsEvent(event)?.properties.source_message_id).toBe(
      "msg1_1234567890123456789"
    );
    expect(
      sanitizeCommaAnalyticsEvent({
        ...event,
        properties: { source_message_id: "private prompt" },
      })?.properties
    ).toEqual({});
  });

  it("reports readiness once, only after both UI commit and session resolution", () => {
    const host = start(undefined, {
      ...session(),
      phase: "initializing",
      principal: null,
      session: null,
    });
    markCommaClientReady();
    expect(sdk.capture).not.toHaveBeenCalled();
    host.publish("user-a");
    markCommaClientReady();
    host.publish("user-a");
    expect(
      sdk.capture.mock.calls.filter(([event]) => event === "comma_client_ready")
    ).toEqual([["comma_client_ready", { duration_ms: expect.any(Number) }]]);
  });

  it("anonymizes early errors, deduplicates objects, ignores cancellation and bounds reports", () => {
    start(undefined, {
      ...session(),
      phase: "initializing",
      principal: null,
      session: null,
    });
    const failure = new TypeError("private message");
    reportCommaClientError(failure, "react_uncaught");
    reportCommaClientError(failure, "react_uncaught");
    reportCommaClientError(
      new DOMException("cancelled", "AbortError"),
      "unhandled_rejection"
    );
    expect(sdk.reset).toHaveBeenCalledExactlyOnceWith(true);
    expect(sdk.captureException).toHaveBeenCalledExactlyOnceWith(failure, {
      error_kind: "react_uncaught",
      severity: "critical",
    });
    for (let i = 0; i < 30; i++)
      reportCommaClientError(new Error("private"), "unhandled_error");
    expect(sdk.captureException).toHaveBeenCalledTimes(21);
    const upgraded = new Error("private upgraded");
    reportCommaClientError(upgraded, "unhandled_rejection");
    reportCommaClientError(upgraded, "react_uncaught");
    expect(sdk.captureException).toHaveBeenLastCalledWith(upgraded, {
      error_kind: "react_uncaught",
      severity: "critical",
    });
  });

  it("captures global failures and removes listeners on disposal", () => {
    start("user-a");
    window.dispatchEvent(new ErrorEvent("error", { error: new Error("private") }));
    expect(sdk.captureException).toHaveBeenCalledWith(expect.any(Error), {
      error_kind: "unhandled_error",
      severity: "error",
    });
    window.addEventListener("error", preventDefault);
    dispose();
    window.dispatchEvent(
      new ErrorEvent("error", { cancelable: true, error: new Error("after dispose") })
    );
    window.removeEventListener("error", preventDefault);
    expect(sdk.captureException).toHaveBeenCalledTimes(1);
  });

  it("redacts exception messages, local paths, functions and malformed frames while keeping bundle coordinates", () => {
    const result = sanitizeCommaAnalyticsEvent({
      uuid: "error-1",
      event: "$exception",
      properties: {
        error_kind: "react_uncaught",
        severity: "critical",
        $exception_message: "private message",
        $exception_personURL: "private",
        $exception_list: [
          {
            type: "TypeError",
            value: "private message",
            stacktrace: {
              frames: [
                null,
                {
                  filename:
                    "file:///Users/private/assets/index-abc123.js?token=private",
                  function: "private",
                  lineno: 42,
                  colno: 7,
                },
                { filename: "https://private/secret.ts", lineno: -1 },
                {
                  filename: "https://app.comma.test/assets/client-CG7ocHpJ.js",
                  lineno: 3,
                },
                { filename: "file:///Users/private/secret-notes.js", lineno: 1 },
              ],
            },
          },
        ],
      },
    });
    expect(JSON.stringify(result)).not.toContain("private");
    expect(JSON.stringify(result)).not.toContain("secret");
    const frames = result?.properties.$exception_list[0].stacktrace.frames;
    expect(result?.properties.$exception_list[0].stacktrace.type).toBe("raw");
    expect(frames[1]).toEqual({
      platform: "web:javascript",
      function: "redacted",
      filename: "comma://assets/index-abc123.js",
      lineno: 42,
      colno: 7,
    });
    // Lazy chunks keep their names too; a script outside the bundle's assets does not.
    expect(frames[3].filename).toBe("comma://assets/client-CG7ocHpJ.js");
    expect(frames[4].filename).toBe("redacted");
  });

  it("classifies errors that carry no Error, and core channel failures, without their text", () => {
    start("user-a");
    window.dispatchEvent(
      new ErrorEvent("error", {
        message: "ResizeObserver loop completed with undelivered notifications.",
      })
    );
    window.dispatchEvent(new ErrorEvent("error", { message: "Script error." }));
    reportCommaClientError("private reason", "unhandled_rejection");
    reportCommaClientError(
      Object.assign(new Error("private"), {
        name: "CoreFailed",
        failure: "worker_load",
      }),
      "core_fault"
    );
    reportCommaClientError(
      Object.assign(new Error("private"), { failure: "worker_load" }),
      "core_fault"
    );

    expect(sdk.captureException.mock.calls.map(([, properties]) => properties)).toEqual(
      [
        {
          error_kind: "unhandled_error",
          severity: "error",
          error_detail: "resize_observer_loop",
        },
        {
          error_kind: "unhandled_error",
          severity: "error",
          error_detail: "cross_origin_script",
        },
        {
          error_kind: "unhandled_rejection",
          severity: "error",
          error_detail: "non_error_string",
        },
        { error_kind: "core_fault", severity: "error", error_detail: "worker_load" },
        { error_kind: "core_fault", severity: "error" },
      ]
    );
    // A stand-in has no stack: its own frames would locate the reporter, not the failure.
    expect(sdk.captureException.mock.calls[0]?.[0].stack).toBe("");

    expect(sanitizedError("private detail")?.error_detail).toBeUndefined();
    expect(sanitizedError("resize_observer_loop")?.$exception_fingerprint).not.toBe(
      sanitizedError("cross_origin_script")?.$exception_fingerprint
    );
  });

  it("keeps ResizeObserver loop errors from using up the budget for unhandled errors", () => {
    start("user-a");
    for (let i = 0; i < 25; i++)
      window.dispatchEvent(
        new ErrorEvent("error", { message: "ResizeObserver loop limit exceeded" })
      );
    window.dispatchEvent(new ErrorEvent("error", { error: new Error("private") }));

    const details = sdk.captureException.mock.calls.map(
      ([, properties]) => properties.error_detail
    );
    expect(details.filter((detail) => detail === "resize_observer_loop")).toHaveLength(
      20
    );
    expect(details.at(-1)).toBeUndefined();
    expect(sdk.captureException).toHaveBeenCalledTimes(21);
  });

  it("normalizes IM claim routes without leaking claim tokens and allowlists IM claim events", () => {
    const token = "cimc_secret_claim_token_999";
    const route = commaAnalyticsRoute(`#/im-claim/${token}?utm_source=tg`);
    expect(route).toBe("/im-claim/:token");

    const pageview = sanitizeCommaAnalyticsEvent({
      uuid: "pv-im-claim",
      event: "$pageview",
      properties: {
        route,
        $current_url: `https://app.comma.surf/im-claim/${token}`,
        $pathname: `/im-claim/${token}`,
      },
    });
    expect(pageview?.properties).toMatchObject({
      route: "/im-claim/:token",
      $current_url: "comma://client/im-claim/:token",
      $pathname: "/im-claim/:token",
    });
    expect(JSON.stringify(pageview)).not.toContain("cimc_");

    const claimEvent = sanitizeCommaAnalyticsEvent({
      uuid: "claim-1",
      event: "comma_im_claim_succeeded",
      properties: {
        provider: "telegram",
        claim_outcome: "connected",
        peer_hint: "@alice",
        claim_token: token,
        $current_url: `https://app.comma.surf/im-claim/${token}`,
      },
    });
    expect(claimEvent?.properties).toEqual({
      provider: "telegram",
      claim_outcome: "connected",
    });
    expect(JSON.stringify(claimEvent)).not.toContain("cimc_");
    expect(JSON.stringify(claimEvent)).not.toContain("@alice");

    const invalidProps = sanitizeCommaAnalyticsEvent({
      uuid: "claim-2",
      event: "comma_im_claim_failed",
      properties: {
        provider: "whatsapp",
        claim_outcome: "arbitrary_error_text",
      },
    });
    expect(invalidProps?.properties).toEqual({});

    start("user-im");
    captureCommaImClaim("comma_im_claim_viewed", {
      provider: "telegram",
      claim_outcome: "valid",
    });
    expect(sdk.capture).toHaveBeenCalledWith("comma_im_claim_viewed", {
      provider: "telegram",
      claim_outcome: "valid",
    });
  });

  it("does not identify ephemeral guest sessions in PostHog", () => {
    const guestSnapshot: SessionLifecycleSnapshot = {
      authority: { authorityInstanceId: "test", kind: "web_cookie" },
      contractVersion: 1,
      generation: 1,
      revision: 1,
      cleanup: { revocation: "idle" },
      phase: "signed_in",
      principal: {
        userId: "guest-user-1",
        email: "g@guest.comma.invalid",
        kind: "guest",
      },
      session: {
        audience: "https://comma.test",
        expiresAtEpochSeconds: 1_900_000_000,
        sessionId: "guest-session-id",
      },
    };
    start(undefined, guestSnapshot);
    expect(sdk.identify).not.toHaveBeenCalled();
  });

  it("captures comma_channels_opened after session resolution and allows it through sanitization", () => {
    start("user-a");
    captureCommaChannelsOpened();

    expect(sdk.capture).toHaveBeenCalledWith("comma_channels_opened", {});
    expect(
      sanitizeCommaAnalyticsEvent({
        uuid: "channels-1",
        event: "comma_channels_opened",
        properties: { secret: "drop" },
      })
    ).toEqual({
      uuid: "channels-1",
      event: "comma_channels_opened",
      properties: {},
    });
  });
});
