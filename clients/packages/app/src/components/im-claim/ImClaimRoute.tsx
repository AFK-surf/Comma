import { useCallback, useEffect, useRef, useState } from "react";
import { useNavigate } from "@tanstack/react-router";
import { commaLogoUrl } from "@comma/config";
import {
  useCall,
  type ImGuestClaimPreviewResult,
  type ImGuestClaimRedeemResult,
  type ImGuestProvider,
} from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { sessionExpectation, sessionPrincipalKind } from "@comma/session-contract";
import { Button } from "@comma/ui/components/Button";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { Text } from "@comma/ui/components/Text";
import { captureCommaImClaim } from "../../analytics/client";
import {
  useSessionHostController,
  useSessionLifecycleSnapshot,
} from "../../session/react";
import { useActiveWorkspace } from "../activeWorkspace";
import { CaptchaChallenge } from "../CaptchaChallenge";
import { LoginScreen } from "../LoginScreen";

type PreviewState = { status: "loading" } | ImGuestClaimPreviewResult;

type RedeemState =
  | { status: "idle" }
  | { status: "submitting" }
  | { status: "needs_replace"; provider: ImGuestProvider }
  | {
      status: "connected";
      provider: ImGuestProvider;
      alreadyRedeemed: boolean;
      importStatus: string | null;
      returnUrl: string | null;
    }
  | {
      status: "failed";
      code: "invalid" | "busy" | "forbidden" | "guest_forbidden" | "unavailable";
    };

function providerDisplayName(
  provider: ImGuestProvider,
  messages: ReturnType<typeof useCommaMessages>
): string {
  return provider === "imessage"
    ? messages.im_claim_provider_imessage()
    : messages.im_claim_provider_telegram();
}

function resolveReturnUrl(
  provider: ImGuestProvider,
  returnUrl: string | null
): string | null {
  if (returnUrl) return returnUrl;
  return provider === "telegram" ? "https://t.me/" : null;
}

/**
 * Unauthenticated-first Magic Link claim route (`/im-claim/:token`).
 *
 * Previews the link before asking the user to sign in, hides Web Guest entry
 * during sign-in, requires explicit confirmation with anti-phishing consequence
 * copy once authenticated, and hands all redemption + bounded retry work to
 * `@comma/core`.
 */
export function ImClaimRoute({
  token,
  openReturnUrl = (url) => window.location.assign(url),
}: {
  token: string;
  openReturnUrl?: (url: string) => void;
}) {
  const messages = useCommaMessages();
  const call = useCall();
  const navigate = useNavigate();
  const controller = useSessionHostController();
  const snapshot = useSessionLifecycleSnapshot(controller.lifecycle);

  const isSignedIn = snapshot.phase === "signed_in";
  const isGuest = isSignedIn && sessionPrincipalKind(snapshot.principal) === "guest";
  const isRegistered = isSignedIn && !isGuest;
  const activeWorkspace = useActiveWorkspace(isRegistered);

  const [preview, setPreview] = useState<PreviewState>({ status: "loading" });
  const [previewAttempt, setPreviewAttempt] = useState(0);
  const [showLogin, setShowLogin] = useState(false);
  const [redeem, setRedeem] = useState<RedeemState>({ status: "idle" });
  const viewedReportedRef = useRef<string | null>(null);
  const submittingRef = useRef(false);

  useEffect(() => {
    void controller.initialize();
  }, [controller]);

  useEffect(() => {
    let active = true;
    setPreview({ status: "loading" });
    void call("imGuest.claim.preview", { token })
      .then((result) => {
        if (!active) return;
        setPreview(result);
      })
      .catch(() => {
        if (!active) return;
        setPreview({ status: "unavailable" });
      });
    return () => {
      active = false;
    };
  }, [call, token, previewAttempt]);

  useEffect(() => {
    if (preview.status === "loading") return;
    if (snapshot.phase === "initializing" || snapshot.phase === "authenticating") {
      return;
    }
    const key = `${token}:${preview.status}`;
    if (viewedReportedRef.current === key) return;
    viewedReportedRef.current = key;
    captureCommaImClaim("comma_im_claim_viewed", {
      provider: preview.status === "valid" ? preview.provider : undefined,
      claim_outcome: preview.status,
    });
  }, [preview, snapshot.phase, token]);

  useEffect(() => {
    if (isRegistered && showLogin) {
      setShowLogin(false);
    }
  }, [isRegistered, showLogin]);

  const openComma = useCallback(() => {
    void navigate({ to: "/" });
  }, [navigate]);

  const handleStartLogin = useCallback(() => {
    if (preview.status === "valid") {
      captureCommaImClaim("comma_im_claim_login_started", {
        provider: preview.provider,
      });
    }
    setShowLogin(true);
  }, [preview]);

  const handleGuestSignUp = useCallback(async () => {
    if (preview.status === "valid") {
      captureCommaImClaim("comma_im_claim_login_started", {
        provider: preview.provider,
      });
    }
    if (controller.guest) {
      await controller.guest.beginSignUp().catch(() => undefined);
    } else if (snapshot.phase === "signed_in") {
      await controller.lifecycle
        .signOut({ expected: sessionExpectation(snapshot) })
        .catch(() => undefined);
    }
    setShowLogin(true);
  }, [controller, preview, snapshot]);

  const handleSwitchAccount = useCallback(async () => {
    if (snapshot.phase !== "signed_in") return;
    await controller.lifecycle
      .signOut({ expected: sessionExpectation(snapshot) })
      .catch(() => undefined);
    setRedeem({ status: "idle" });
    setShowLogin(true);
  }, [controller, snapshot]);

  const handleConfirm = useCallback(
    async (replaceExisting = false) => {
      if (submittingRef.current) return;
      if (preview.status !== "valid") return;
      submittingRef.current = true;
      setRedeem({ status: "submitting" });
      captureCommaImClaim("comma_im_claim_confirmed", {
        provider: preview.provider,
      });
      try {
        const workspaceId = activeWorkspace?.workspace?.id;
        const result: ImGuestClaimRedeemResult = await call("imGuest.claim.redeem", {
          token,
          ...(workspaceId ? { workspaceId } : {}),
          ...(replaceExisting ? { replaceExisting: true } : {}),
        });
        if (result.status === "connected") {
          captureCommaImClaim("comma_im_claim_succeeded", {
            provider: result.provider,
            claim_outcome: result.alreadyRedeemed ? "already_redeemed" : "connected",
          });
          setRedeem({
            status: "connected",
            provider: result.provider,
            alreadyRedeemed: result.alreadyRedeemed,
            importStatus: result.importStatus,
            returnUrl: result.returnUrl,
          });
          return;
        }
        if (result.status === "channel_already_linked") {
          captureCommaImClaim("comma_im_claim_failed", {
            provider: result.provider,
            claim_outcome: "channel_already_linked",
          });
          setRedeem({
            status: "needs_replace",
            provider: result.provider,
          });
          return;
        }
        captureCommaImClaim("comma_im_claim_failed", {
          provider: preview.provider,
          claim_outcome: result.status,
        });
        setRedeem({ status: "failed", code: result.status });
      } catch (error) {
        const code = (error as { code?: unknown } | null)?.code;
        if (code === "signed_out") {
          captureCommaImClaim("comma_im_claim_failed", {
            provider: preview.provider,
            claim_outcome: "signed_out",
          });
          setRedeem({ status: "idle" });
          setShowLogin(true);
          return;
        }
        captureCommaImClaim("comma_im_claim_failed", {
          provider: preview.provider,
          claim_outcome: "unavailable",
        });
        setRedeem({ status: "failed", code: "unavailable" });
      } finally {
        submittingRef.current = false;
      }
    },
    [activeWorkspace?.workspace?.id, call, preview, token]
  );

  // Success screen takes priority so a reload-less flow stays steady.
  if (redeem.status === "connected") {
    const providerLabel = providerDisplayName(redeem.provider, messages);
    const importDone = redeem.importStatus === "completed";
    const returnTarget = resolveReturnUrl(redeem.provider, redeem.returnUrl);
    return (
      <main className="im-claim-shell" data-testid="im-claim-success">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {redeem.alreadyRedeemed
                ? messages.im_claim_success_already_title({
                    provider: providerLabel,
                  })
                : messages.im_claim_success_title({ provider: providerLabel })}
            </Text>
            <p className="im-claim-subtitle">
              {messages.im_claim_success_body({ provider: providerLabel })}
            </p>
          </div>
          {redeem.importStatus ? (
            <output className="im-claim-success-banner">
              {importDone
                ? messages.im_claim_import_completed()
                : messages.im_claim_import_queued()}
            </output>
          ) : null}
          <div className="im-claim-actions">
            {returnTarget ? (
              <Button
                className="im-claim-action-button"
                onPress={() => {
                  openReturnUrl(returnTarget);
                }}
              >
                {messages.im_claim_return_provider({ provider: providerLabel })}
              </Button>
            ) : null}
            <Button
              className="im-claim-action-button"
              hierarchy={returnTarget ? "secondary-gray" : "primary"}
              onPress={openComma}
            >
              {messages.im_claim_open_comma()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  if (preview.status === "loading") {
    return (
      <main aria-busy="true" className="im-claim-shell" data-testid="im-claim-loading">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <LoadingIndicator label={messages.im_claim_loading()} />
          </div>
        </section>
      </main>
    );
  }

  if (preview.status === "invalid") {
    return (
      <main className="im-claim-shell" data-testid="im-claim-invalid">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {messages.im_claim_invalid_title()}
            </Text>
            <p className="im-claim-subtitle">{messages.im_claim_invalid_body()}</p>
          </div>
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              hierarchy="secondary-gray"
              onPress={openComma}
            >
              {messages.im_claim_open_comma()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  if (preview.status === "unavailable") {
    return (
      <main className="im-claim-shell" data-testid="im-claim-unavailable">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {messages.im_claim_unavailable_title()}
            </Text>
            <p className="im-claim-subtitle">{messages.im_claim_unavailable_body()}</p>
          </div>
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              onPress={() => setPreviewAttempt((n) => n + 1)}
            >
              {messages.im_claim_retry()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  const providerLabel = providerDisplayName(preview.provider, messages);

  // Explicit login step (never offers Web Guest mode while claiming an IM guest).
  if (showLogin && !isRegistered) {
    return (
      <div className="im-claim-login-wrap" data-testid="im-claim-login">
        <LoginScreen authenticator={controller.authenticator} />
        <div className="im-claim-login-back">
          <Button
            hierarchy="tertiary-gray"
            onPress={() => setShowLogin(false)}
            size="medium"
          >
            {messages.im_claim_back_to_preview()}
          </Button>
        </div>
        <CaptchaChallenge authenticator={controller.authenticator} />
      </div>
    );
  }

  // Signed out (or session still initializing): preview first, then sign in.
  if (!isSignedIn) {
    return (
      <main className="im-claim-shell" data-testid="im-claim-preview">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {messages.im_claim_preview_title({ provider: providerLabel })}
            </Text>
            <p className="im-claim-subtitle">
              {messages.im_claim_preview_subtitle({ provider: providerLabel })}
            </p>
          </div>
          <div className="im-claim-details">
            <div className="im-claim-detail-row">
              <span className="im-claim-detail-label">
                {messages.im_claim_account_label({ provider: providerLabel })}
              </span>
              <span className="im-claim-detail-value">{preview.peerHint}</span>
            </div>
          </div>
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              isDisabled={snapshot.phase === "initializing"}
              onPress={handleStartLogin}
            >
              {messages.im_claim_continue_sign_in()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  // Signed in as Web Guest: prompt handoff to a registered Comma account.
  if (isGuest) {
    return (
      <main className="im-claim-shell" data-testid="im-claim-guest-handoff">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {messages.im_claim_preview_title({ provider: providerLabel })}
            </Text>
            <p className="im-claim-subtitle">
              {messages.im_claim_guest_notice({ provider: providerLabel })}
            </p>
          </div>
          <div className="im-claim-details">
            <div className="im-claim-detail-row">
              <span className="im-claim-detail-label">
                {messages.im_claim_account_label({ provider: providerLabel })}
              </span>
              <span className="im-claim-detail-value">{preview.peerHint}</span>
            </div>
          </div>
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              onPress={() => void handleGuestSignUp()}
            >
              {messages.im_claim_guest_sign_up()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  // Signed in as registered user: explicit anti-phishing confirmation + workspace target.
  const workspaceLabel =
    activeWorkspace?.workspace?.name?.trim() || messages.im_claim_workspace_default();

  if (redeem.status === "needs_replace") {
    const conflictProvider = providerDisplayName(redeem.provider, messages);
    return (
      <main className="im-claim-shell" data-testid="im-claim-replace">
        <section className="im-claim-card">
          <div className="im-claim-header">
            <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
            <Text as="h1" className="im-claim-title" weight="semibold">
              {messages.im_claim_replace_title({ provider: conflictProvider })}
            </Text>
            <p className="im-claim-subtitle">
              {messages.im_claim_replace_body({
                provider: conflictProvider,
                peerHint: preview.peerHint,
              })}
            </p>
          </div>
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              onPress={() => void handleConfirm(true)}
            >
              {messages.im_claim_replace_action()}
            </Button>
            <Button
              className="im-claim-action-button"
              hierarchy="secondary-gray"
              onPress={() => setRedeem({ status: "idle" })}
            >
              {messages.im_claim_cancel()}
            </Button>
          </div>
        </section>
      </main>
    );
  }

  const failureMessage =
    redeem.status === "failed"
      ? redeem.code === "busy"
        ? messages.im_claim_busy_error()
        : redeem.code === "forbidden" || redeem.code === "guest_forbidden"
          ? messages.im_claim_forbidden_error({ provider: providerLabel })
          : redeem.code === "invalid"
            ? messages.im_claim_invalid_body()
            : messages.im_claim_failed_error({ provider: providerLabel })
      : null;

  return (
    <main className="im-claim-shell" data-testid="im-claim-confirm">
      <section className="im-claim-card">
        <div className="im-claim-header">
          <img alt="Comma" className="im-claim-logo" src={commaLogoUrl} />
          <Text as="h1" className="im-claim-title" weight="semibold">
            {messages.im_claim_confirm_title({ provider: providerLabel })}
          </Text>
          {snapshot.principal.email ? (
            <p className="im-claim-subtitle">
              {messages.im_claim_signed_in_as({ email: snapshot.principal.email })}
            </p>
          ) : null}
        </div>
        <div className="im-claim-details">
          <div className="im-claim-detail-row">
            <span className="im-claim-detail-label">
              {messages.im_claim_account_label({ provider: providerLabel })}
            </span>
            <span className="im-claim-detail-value">{preview.peerHint}</span>
          </div>
          <div className="im-claim-detail-row">
            <span className="im-claim-detail-label">
              {messages.im_claim_workspace_label()}
            </span>
            <span className="im-claim-detail-value">{workspaceLabel}</span>
          </div>
        </div>
        <p className="im-claim-warning" role="note">
          {messages.im_claim_confirm_warning({
            provider: providerLabel,
            peerHint: preview.peerHint,
          })}
        </p>
        {failureMessage ? (
          <p className="im-claim-error" role="alert">
            {failureMessage}
          </p>
        ) : null}
        {redeem.status === "submitting" ? (
          <div className="im-claim-header">
            <LoadingIndicator
              label={messages.im_claim_connecting({ provider: providerLabel })}
            />
          </div>
        ) : (
          <div className="im-claim-actions">
            <Button
              className="im-claim-action-button"
              onPress={() => void handleConfirm(false)}
            >
              {redeem.status === "failed"
                ? messages.im_claim_retry()
                : messages.im_claim_confirm_action({ provider: providerLabel })}
            </Button>
            <Button
              className="im-claim-action-button"
              hierarchy="tertiary-gray"
              onPress={() => void handleSwitchAccount()}
            >
              {messages.im_claim_switch_account()}
            </Button>
          </div>
        )}
      </section>
    </main>
  );
}
