import { initializeCommaI18n } from "@comma/i18n";
import type {
  ImGuestClaimPreviewResult,
  ImGuestClaimRedeemResult,
  ResolvedWorkspace,
} from "@comma/core/contract";
import type { SessionLifecycleSnapshot } from "@comma/session-contract";
import { render, screen, waitFor } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { SessionHostController } from "../../../session/controller";
import { CommaSessionHostProvider } from "../../../session/react";
import { ImClaimRoute } from "../ImClaimRoute";

const navigateMock = vi.fn();
const analyticsSpy = vi.fn();

vi.mock("@tanstack/react-router", () => ({
  useNavigate: () => navigateMock,
}));

vi.mock("../../../analytics/client", () => ({
  captureCommaImClaim: (...args: unknown[]) => analyticsSpy(...args),
}));

vi.mock("../../LoginScreen", () => ({
  LoginScreen: ({ guest }: { guest?: unknown }) => (
    <div data-has-guest={guest ? "true" : "false"} data-testid="mock-login-screen">
      Mock login
    </div>
  ),
}));

vi.mock("../../CaptchaChallenge", () => ({
  CaptchaChallenge: () => null,
}));

function makeSnapshot(
  kind: "signed_out" | "guest" | "registered"
): SessionLifecycleSnapshot {
  const base = {
    authority: { authorityInstanceId: "web-test", kind: "web_cookie" as const },
    contractVersion: 1 as const,
    generation: 1,
    revision: 1,
    cleanup: { revocation: "idle" as const },
  };
  if (kind === "signed_out") {
    return {
      ...base,
      phase: "signed_out",
      reason: "no_session",
      principal: null,
      session: null,
    };
  }
  return {
    ...base,
    phase: "signed_in",
    principal:
      kind === "guest"
        ? {
            userId: "user_guest_1",
            email: "g@guest.comma.invalid",
            kind: "guest",
          }
        : {
            userId: "user_reg_1",
            email: "alice@example.com",
            kind: "registered",
          },
    session: {
      audience: "https://api.comma.test",
      expiresAtEpochSeconds: 1_900_000_000,
      sessionId: "sess_1",
    },
  };
}

function makeController(
  initial: SessionLifecycleSnapshot,
  guestBeginSignUp = vi.fn(async () => undefined)
): SessionHostController & { publish(next: SessionLifecycleSnapshot): void } {
  let snapshot = initial;
  const listeners = new Set<(next: SessionLifecycleSnapshot) => void>();
  const signOut = vi.fn(async () => {
    snapshot = makeSnapshot("signed_out");
    for (const listener of listeners) listener(snapshot);
  });
  return {
    apiBaseUrl: "https://api.comma.test",
    authenticator: {
      cancelCurrentAttempt: vi.fn(async () => undefined),
      mountGoogleControl: vi.fn(async () => () => undefined),
      requestEmailLogin: vi.fn(),
      verifyEmailLogin: vi.fn(),
    } as unknown as SessionHostController["authenticator"],
    connectionRecovery: {
      get: () => null,
      subscribe: () => () => undefined,
    },
    getProductTransport: () => undefined,
    guest: {
      availability: async () => false,
      beginSignUp: guestBeginSignUp,
      start: vi.fn(async () => undefined),
      subscribeImported: () => () => undefined,
    },
    initialize: vi.fn(async () => undefined),
    lifecycle: {
      getSnapshot: async () => snapshot,
      getSnapshotSync: () => snapshot,
      reconcile: vi.fn(async () => ({ ok: true, snapshot })),
      signOut: signOut as unknown as SessionHostController["lifecycle"]["signOut"],
      subscribe: (listener: (next: SessionLifecycleSnapshot) => void) => {
        listeners.add(listener);
        return () => listeners.delete(listener);
      },
    } as unknown as SessionHostController["lifecycle"],
    publish(next) {
      snapshot = next;
      for (const listener of listeners) listener(snapshot);
    },
    recover: vi.fn(async () => undefined),
  };
}

function renderClaim({
  token = "cimc_valid_token_123",
  sessionKind = "signed_out",
  previewResult = {
    status: "valid",
    provider: "telegram",
    peerHint: "@alice",
    expiresAt: 1_900_000_000,
  },
  redeemResult = {
    status: "connected",
    provider: "telegram",
    workspaceId: "ws_primary",
    alreadyRedeemed: false,
    importStatus: "queued",
    returnUrl: "https://t.me/CommaTestBot",
  },
  workspace = {
    status: "ready",
    workspace: {
      id: "ws_primary",
      groupId: "grp_primary",
      name: "Alice HQ",
    },
  } as ResolvedWorkspace,
  openReturnUrl = vi.fn(),
}: {
  token?: string;
  sessionKind?: "signed_out" | "guest" | "registered";
  previewResult?: ImGuestClaimPreviewResult;
  redeemResult?: ImGuestClaimRedeemResult | (() => Promise<ImGuestClaimRedeemResult>);
  workspace?: ResolvedWorkspace;
  openReturnUrl?: (url: string) => void;
} = {}) {
  const previewSpy = vi.fn(async (_params: unknown) => previewResult);
  const redeemSpy = vi.fn(async (_params: unknown) =>
    typeof redeemResult === "function" ? redeemResult() : redeemResult
  );
  const scripted = createScriptedCore({
    values: (topic) => (topic.topic === "workspace" ? workspace : undefined),
    calls: (name, params) => {
      if (name === "imGuest.claim.preview") return previewSpy(params);
      if (name === "imGuest.claim.redeem") return redeemSpy(params);
      return null;
    },
  });
  const guestBeginSignUp = vi.fn(async () => undefined);
  const controller = makeController(makeSnapshot(sessionKind), guestBeginSignUp);

  render(
    scripted.wrap(
      <CommaSessionHostProvider controller={controller}>
        <ImClaimRoute openReturnUrl={openReturnUrl} token={token} />
      </CommaSessionHostProvider>
    )
  );

  return { controller, guestBeginSignUp, openReturnUrl, previewSpy, redeemSpy };
}

describe("ImClaimRoute", () => {
  beforeEach(() => {
    initializeCommaI18n(["en"]);
    navigateMock.mockReset();
    analyticsSpy.mockReset();
  });

  afterEach(() => {
    vi.clearAllMocks();
  });

  it("blocks invalid links immediately before asking the user to sign in", async () => {
    renderClaim({
      sessionKind: "signed_out",
      previewResult: { status: "invalid" },
    });

    await waitFor(() => expect(screen.getByTestId("im-claim-invalid")).toBeVisible());
    expect(screen.getByText("This link is no longer valid")).toBeVisible();
    expect(screen.queryByTestId("mock-login-screen")).toBeNull();
    expect(analyticsSpy).toHaveBeenCalledWith("comma_im_claim_viewed", {
      provider: undefined,
      claim_outcome: "invalid",
    });
  });

  it("previews valid links before login and hides Web Guest mode on sign-in", async () => {
    const user = userEvent.setup({ delay: null });
    renderClaim({ sessionKind: "signed_out" });

    await waitFor(() => expect(screen.getByTestId("im-claim-preview")).toBeVisible());
    expect(screen.getByText("Connect Telegram to Comma")).toBeVisible();
    expect(screen.getByText("@alice")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Sign in or create account" }));
    const login = screen.getByTestId("mock-login-screen");
    expect(login).toBeVisible();
    expect(login).toHaveAttribute("data-has-guest", "false");
    expect(analyticsSpy).toHaveBeenCalledWith("comma_im_claim_login_started", {
      provider: "telegram",
    });
  });

  it("routes Web Guest sessions through beginSignUp before redeeming", async () => {
    const user = userEvent.setup({ delay: null });
    const { guestBeginSignUp, redeemSpy } = renderClaim({ sessionKind: "guest" });

    await waitFor(() =>
      expect(screen.getByTestId("im-claim-guest-handoff")).toBeVisible()
    );
    expect(redeemSpy).not.toHaveBeenCalled();

    await user.click(screen.getByRole("button", { name: "Sign in or create account" }));
    expect(guestBeginSignUp).toHaveBeenCalledOnce();
    expect(screen.getByTestId("mock-login-screen")).toBeVisible();
  });

  it("requires explicit anti-phishing confirmation, passes workspaceId, and shows success state", async () => {
    const user = userEvent.setup({ delay: null });
    const { redeemSpy } = renderClaim({ sessionKind: "registered" });

    await waitFor(() => expect(screen.getByTestId("im-claim-confirm")).toBeVisible());
    expect(redeemSpy).not.toHaveBeenCalled();
    expect(screen.getByText("Alice HQ")).toBeVisible();
    expect(screen.getByRole("note")).toHaveTextContent(
      /can send instructions directly to your Comma workspace/
    );

    await user.click(screen.getByRole("button", { name: "Connect Telegram" }));

    await waitFor(() => expect(screen.getByTestId("im-claim-success")).toBeVisible());
    expect(redeemSpy).toHaveBeenCalledWith({
      token: "cimc_valid_token_123",
      workspaceId: "ws_primary",
    });
    expect(screen.getByText("Telegram is connected")).toBeVisible();
    expect(
      screen.getByText(
        "Your preview chat history is being imported into Comma in the background."
      )
    ).toBeVisible();
    expect(screen.getByRole("button", { name: "Return to Telegram" })).toBeVisible();
    await user.click(screen.getByRole("button", { name: "Open Comma" }));
    expect(navigateMock).toHaveBeenCalledWith({ to: "/" });
  });

  it("prompts for explicit replacement on channel_already_linked and retries with replaceExisting", async () => {
    const user = userEvent.setup({ delay: null });
    let callCount = 0;
    const { redeemSpy } = renderClaim({
      sessionKind: "registered",
      redeemResult: async () => {
        callCount += 1;
        if (callCount === 1) {
          return { status: "channel_already_linked", provider: "telegram" };
        }
        return {
          status: "connected",
          provider: "telegram",
          workspaceId: "ws_primary",
          alreadyRedeemed: false,
          importStatus: "completed",
          returnUrl: "https://t.me/CommaTestBot",
        };
      },
    });

    await waitFor(() => expect(screen.getByTestId("im-claim-confirm")).toBeVisible());
    await user.click(screen.getByRole("button", { name: "Connect Telegram" }));

    await waitFor(() => expect(screen.getByTestId("im-claim-replace")).toBeVisible());
    expect(screen.getByText("Replace existing Telegram connection?")).toBeVisible();

    await user.click(screen.getByRole("button", { name: "Replace and connect" }));
    await waitFor(() => expect(screen.getByTestId("im-claim-success")).toBeVisible());
    expect(redeemSpy).toHaveBeenLastCalledWith({
      token: "cimc_valid_token_123",
      workspaceId: "ws_primary",
      replaceExisting: true,
    });
    expect(
      screen.getByText("Your preview chat history has been imported into Comma.")
    ).toBeVisible();
  });

  it("returns iMessage users to the dedicated line instead of a blank sms: composer", async () => {
    const user = userEvent.setup({ delay: null });
    const openReturnUrl = vi.fn();
    renderClaim({
      sessionKind: "registered",
      openReturnUrl,
      previewResult: {
        status: "valid",
        provider: "imessage",
        peerHint: "p***@outlook.sg",
        expiresAt: 1_900_000_000,
      },
      redeemResult: {
        status: "connected",
        provider: "imessage",
        workspaceId: "ws_primary",
        alreadyRedeemed: false,
        importStatus: "queued",
        returnUrl: "sms:+14156054351",
      },
    });

    await waitFor(() => expect(screen.getByTestId("im-claim-confirm")).toBeVisible());
    await user.click(screen.getByRole("button", { name: "Connect iMessage" }));
    await waitFor(() => expect(screen.getByTestId("im-claim-success")).toBeVisible());

    await user.click(screen.getByRole("button", { name: "Return to iMessage" }));
    expect(openReturnUrl).toHaveBeenCalledWith("sms:+14156054351");
  });

  it("omits the Return to iMessage button when no line returnUrl is available", async () => {
    const user = userEvent.setup({ delay: null });
    renderClaim({
      sessionKind: "registered",
      previewResult: {
        status: "valid",
        provider: "imessage",
        peerHint: "p***@outlook.sg",
        expiresAt: 1_900_000_000,
      },
      redeemResult: {
        status: "connected",
        provider: "imessage",
        workspaceId: "ws_primary",
        alreadyRedeemed: false,
        importStatus: "queued",
        returnUrl: null,
      },
    });

    await waitFor(() => expect(screen.getByTestId("im-claim-confirm")).toBeVisible());
    await user.click(screen.getByRole("button", { name: "Connect iMessage" }));
    await waitFor(() => expect(screen.getByTestId("im-claim-success")).toBeVisible());

    expect(screen.queryByRole("button", { name: "Return to iMessage" })).toBeNull();
    expect(screen.getByRole("button", { name: "Open Comma" })).toBeVisible();
  });
});
