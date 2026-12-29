import { SearchIcon, SunIcon } from "@comma/ui/components/icons";
import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type MouseEvent,
  type ReactNode,
} from "react";
import { BftApiError, BftUnauthenticatedError, type BftRunChecks } from "./api";
import { FlashNotice } from "./flash";
import { documentLocale, messagesFor, type Messages } from "./messages";
import { projectHref } from "./navSpec";
import { useApi, useResource } from "./resource";
import { navigate, useSearch } from "./router";
import {
  allSlackCredentialsValid,
  buildSlackCredentialsDraft,
  EMPTY_SLACK_CREDENTIAL_VALUES,
  normalizeSlackCredentialInput,
  SLACK_CREDENTIAL_FIELDS,
  validateSlackCredential,
  type SlackCredentialIssue,
  type SlackCredentialKey,
  type SlackCredentialValues,
} from "./slackSetup";
import {
  DEFAULT_SLACK_BOT_NAME,
  isValidSlackConfigToken,
  MAX_SLACK_BOT_NAME_LENGTH,
  previewSlackBotName,
  type BftSlackJoinChannelResult,
  type BftSlackPublicChannel,
  type BftTeamOnboarding,
} from "./teamOnboardingApi";
import "./teamOnboarding.css";

type ChannelMode = "on" | "at";
type ThemeMode = "light" | "dark";
type SetupStep = "name" | "code" | "manual_create" | "manual_creds";
type ManifestState = {
  key: string;
  status: "loading" | "ready" | "fallback";
  url: string | null;
};
type TeamOnboardingMessages = Messages["teamOnboarding"];

const MAX_JOIN_BATCH = 10;
const MAX_DONE_ROWS = 5;
const SLACK_APPS_URL = "https://api.slack.com/apps";

function resolveInitialTheme(search: string): ThemeMode {
  const param = new URLSearchParams(search).get("theme");
  if (param === "dark" || param === "light") return param;
  if (
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-color-scheme: dark)").matches
  ) {
    return "dark";
  }
  return "light";
}

function errorText(error: unknown, fallback: string): string {
  if (error instanceof BftApiError && error.message.trim()) return error.message;
  if (error instanceof Error && error.message.trim()) return error.message;
  return fallback;
}

function isForbiddenError(error: unknown): boolean {
  return error instanceof BftApiError && error.status === 403;
}

function isTruthyFlag(value: unknown): boolean {
  return value === true || value === "true";
}

function formatCredentialIssue(
  issue: SlackCredentialIssue,
  t: TeamOnboardingMessages
): string {
  switch (issue.kind) {
    case "none":
      return "";
    case "trimmed":
      return t.credTrimmed;
    case "duplicate_secret":
      return t.credDuplicateSecret;
    case "swapped":
      return t.credSwapped(issue.matchedLabel);
    case "format":
      return t.credFormatError(issue.field);
  }
}

export function buildOpenSlackHref(appId: string | null | undefined): string {
  const trimmed = appId?.trim();
  return trimmed
    ? `https://slack.com/app_redirect?app=${encodeURIComponent(trimmed)}`
    : "https://app.slack.com/client";
}

function CommaMark() {
  return (
    <svg aria-hidden="true" className="to-logo" fill="currentColor" viewBox="0 0 48 48">
      <path d="M24.0293 4.44182C35.2292 4.44193 44.3086 13.5212 44.3086 24.7211C44.3086 26.2292 44.141 27.698 43.8271 29.1117C43.7274 29.5609 43.0935 29.5949 42.8828 29.186C41.9591 27.3916 40.5289 25.8315 38.6514 24.7475C33.4379 21.7378 26.7689 23.5256 23.7588 28.7387C20.7499 33.9519 22.5373 40.6193 27.75 43.6293C27.798 43.657 27.8462 43.6845 27.8945 43.7113C28.2968 43.9348 28.2441 44.5646 27.792 44.6498C26.5728 44.8795 25.3151 45.0004 24.0293 45.0004C12.8294 45.0004 3.75017 35.9209 3.75 24.7211C3.75001 13.5212 12.8293 4.44182 24.0293 4.44182ZM27.5752 30.475C29.5842 26.9956 34.0342 25.803 37.5137 27.8119C40.8501 29.7385 42.081 33.9084 40.4053 37.3158C40.4099 37.3203 40.4144 37.3251 40.4189 37.3295C40.3568 37.4447 40.2857 37.5685 40.2051 37.6977C40.1952 37.715 40.1858 37.7331 40.1758 37.7504C39.7991 38.4028 39.3363 38.9749 38.8105 39.4604C37.1152 41.2376 34.3055 43.2112 30.4131 43.7602C30.2618 43.7814 30.1769 43.5981 30.29 43.4955C30.9997 42.8536 31.8303 42.0905 32.6543 41.2846C31.8262 41.1437 31.0084 40.8571 30.2383 40.4125C26.7589 38.4036 25.5665 33.9545 27.5752 30.475Z" />
    </svg>
  );
}

function BrandLogo({ kind }: { kind: "slack" | "github" | "monoid" }) {
  if (kind === "slack") {
    return (
      <svg
        aria-hidden="true"
        className="to-logo"
        fill="currentColor"
        viewBox="0 0 24 24"
      >
        <path
          d="M6.36125 14.5772C6.36125 15.7106 5.44597 16.6266 4.3135 16.6266C3.18104 16.6266 2.26576 15.7106 2.26576 14.5772C2.26576 13.4439 3.18104 12.5279 4.3135 12.5279H6.36125V14.5772ZM7.38512 14.5772C7.38512 13.4439 8.3004 12.5279 9.43286 12.5279C10.5653 12.5279 11.4806 13.4439 11.4806 14.5772V19.7006C11.4806 20.834 10.5653 21.75 9.43286 21.75C8.3004 21.75 7.38512 20.834 7.38512 19.7006V14.5772Z"
          fill="currentColor"
        />
        <path
          d="M9.43262 6.34872C8.30016 6.34872 7.38488 5.43272 7.38488 4.29936C7.38488 3.166 8.30016 2.25 9.43262 2.25C10.5651 2.25 11.4804 3.166 11.4804 4.29936V6.34872H9.43262ZM9.43262 7.38893C10.5651 7.38893 11.4804 8.30493 11.4804 9.43829C11.4804 10.5717 10.5651 11.4877 9.43262 11.4877H4.29775C3.16528 11.4877 2.25 10.5717 2.25 9.43829C2.25 8.30493 3.16528 7.38893 4.29775 7.38893H9.43262Z"
          fill="currentColor"
        />
        <path
          d="M17.639 9.43829C17.639 8.30493 18.5543 7.38893 19.6867 7.38893C20.8192 7.38893 21.7345 8.30493 21.7345 9.43829C21.7345 10.5717 20.8192 11.4877 19.6867 11.4877H17.639V9.43829ZM16.6151 9.43829C16.6151 10.5717 15.6998 11.4877 14.5674 11.4877C13.4349 11.4877 12.5196 10.5717 12.5196 9.43829V4.29936C12.5196 3.166 13.4349 2.25 14.5674 2.25C15.6998 2.25 16.6151 3.166 16.6151 4.29936V9.43829Z"
          fill="currentColor"
        />
        <path
          d="M14.5674 17.6513C15.6998 17.6513 16.6151 18.5673 16.6151 19.7006C16.6151 20.834 15.6998 21.75 14.5674 21.75C13.4349 21.75 12.5196 20.834 12.5196 19.7006V17.6513H14.5674ZM14.5674 16.6266C13.4349 16.6266 12.5196 15.7106 12.5196 14.5772C12.5196 13.4439 13.4349 12.5279 14.5674 12.5279H19.7023C20.8347 12.5279 21.75 13.4439 21.75 14.5772C21.75 15.7106 20.8347 16.6266 19.7023 16.6266H14.5674Z"
          fill="currentColor"
        />
      </svg>
    );
  }
  if (kind === "github") {
    return (
      <svg
        aria-hidden="true"
        className="to-logo"
        fill="currentColor"
        viewBox="0 0 24 24"
      >
        <path d="M12 1.95068C17.525 1.95068 22 6.42568 22 11.9507C21.9995 14.0459 21.3419 16.0883 20.1198 17.7902C18.8977 19.4922 17.1727 20.768 15.1875 21.4382C14.6875 21.5382 14.5 21.2257 14.5 20.9632C14.5 20.6257 14.5125 19.5507 14.5125 18.2132C14.5125 17.2757 14.2 16.6757 13.8375 16.3632C16.0625 16.1132 18.4 15.2632 18.4 11.4257C18.4 10.3257 18.0125 9.43818 17.375 8.73818C17.475 8.48818 17.825 7.46318 17.275 6.08818C17.275 6.08818 16.4375 5.81318 14.525 7.11318C13.725 6.88818 12.875 6.77568 12.025 6.77568C11.175 6.77568 10.325 6.88818 9.525 7.11318C7.6125 5.82568 6.775 6.08818 6.775 6.08818C6.225 7.46318 6.575 8.48818 6.675 8.73818C6.0375 9.43818 5.65 10.3382 5.65 11.4257C5.65 15.2507 7.975 16.1132 10.2 16.3632C9.9125 16.6132 9.65 17.0507 9.5625 17.7007C8.9875 17.9632 7.55 18.3882 6.65 16.8757C6.4625 16.5757 5.9 15.8382 5.1125 15.8507C4.275 15.8632 4.775 16.3257 5.125 16.5132C5.55 16.7507 6.0375 17.6382 6.15 17.9257C6.35 18.4882 7 19.5632 9.5125 19.1007C9.5125 19.9382 9.525 20.7257 9.525 20.9632C9.525 21.2257 9.3375 21.5257 8.8375 21.4382C6.8458 20.7752 5.11342 19.502 3.88611 17.799C2.65881 16.096 1.9989 14.0498 2 11.9507C2 6.42568 6.475 1.95068 12 1.95068Z" />
      </svg>
    );
  }
  return (
    <svg aria-hidden="true" className="to-logo" fill="currentColor" viewBox="0 0 24 24">
      <path
        d="M6.6 1.5h10.8a5.1 5.1 0 0 1 5.1 5.1v10.8a5.1 5.1 0 0 1-5.1 5.1H6.6a5.1 5.1 0 0 1-5.1-5.1V6.6a5.1 5.1 0 0 1 5.1-5.1ZM7.95 9.95a1.55 1.55 0 1 0 0 3.1 1.55 1.55 0 0 0 0-3.1Zm8.1 0a1.55 1.55 0 1 0 0 3.1 1.55 1.55 0 0 0 0-3.1ZM4.8 16a.85.85 0 0 0 0 1.7h1.4a.85.85 0 0 0 0-1.7H4.8Zm13 0a.85.85 0 0 0 0 1.7h1.4a.85.85 0 0 0 0-1.7h-1.4Z"
        fillRule="evenodd"
      />
    </svg>
  );
}

function Icon({
  name,
  small = false,
}: {
  name:
    | "check"
    | "alert"
    | "ring"
    | "out"
    | "hash"
    | "redo"
    | "moon"
    | "eye"
    | "eye-off"
    | "chevron"
    | "lock"
    | "plus"
    | "next"
    | "enter";
  small?: boolean;
}) {
  return (
    <svg
      aria-hidden="true"
      className={small ? "to-i to-i-sm" : "to-i"}
      viewBox="0 0 16 16"
    >
      {name === "check" ? <path d="m3.5 8.5 3 3 6-7" /> : null}
      {name === "alert" ? (
        <>
          <circle cx="8" cy="8" r="5.75" />
          <path d="M8 5.25v3.25M8 10.75v.05" />
        </>
      ) : null}
      {name === "ring" ? <circle cx="8" cy="8" r="5.25" /> : null}
      {name === "out" ? <path d="M5.25 4.5h6.25v6.25M11.25 4.75 4.5 11.5" /> : null}
      {name === "hash" ? (
        <path d="M6.5 2.75 5 13.25M11 2.75 9.5 13.25M2.75 5.75h10.75M2.5 10.25h10.75" />
      ) : null}
      {name === "redo" ? (
        <path d="M12.9 8a4.9 4.9 0 1 1-1.5-3.5l1.35 1.25M12.9 2.9v2.95H9.95" />
      ) : null}
      {name === "moon" ? (
        <path d="M13.25 9.5A5.6 5.6 0 0 1 6.5 2.75a5.6 5.6 0 1 0 6.75 6.75Z" />
      ) : null}
      {name === "eye" ? (
        <>
          <path d="M1.75 8s2.25-4 6.25-4 6.25 4 6.25 4-2.25 4-6.25 4-6.25-4-6.25-4Z" />
          <circle cx="8" cy="8" r="1.75" />
        </>
      ) : null}
      {name === "eye-off" ? (
        <>
          <path d="M2.25 2.25 13.75 13.75" />
          <path d="M6.6 6.6a1.75 1.75 0 0 0 2.8 2.8" />
          <path d="M4.2 4.9C2.6 6 1.75 8 1.75 8s2.25 4 6.25 4c1.25 0 2.35-.35 3.3-.9" />
          <path d="M9.6 4.25c2.6.6 4.65 3.75 4.65 3.75s-.55 1-1.6 1.95" />
        </>
      ) : null}
      {name === "chevron" ? <path d="m4.5 6.25 3.5 3.5 3.5-3.5" /> : null}
      {name === "lock" ? (
        <>
          <rect height="6.25" rx="1.5" width="9" x="3.5" y="7.25" />
          <path d="M5.5 7.25V5.5a2.5 2.5 0 0 1 5 0v1.75" />
        </>
      ) : null}
      {name === "plus" ? <path d="M8 3.25v9.5M3.25 8h9.5" /> : null}
      {name === "next" ? <path d="m6.25 4.5 3.5 3.5-3.5 3.5" /> : null}
      {name === "enter" ? (
        <path d="M12.25 3.75v3.5a2 2 0 0 1-2 2H4.5M6.75 6.75 4.25 9.25l2.5 2.5" />
      ) : null}
    </svg>
  );
}

/**
 * S1a: with a keyboard, the default name arrives selected (type to replace,
 * Enter to keep). Touch is left alone so the keyboard does not cover the page.
 * Module-level so React calls it once per mount, not on every render.
 */
function selectNameOnDesktop(node: HTMLInputElement | null) {
  if (!node || typeof window.matchMedia !== "function") return;
  if (!window.matchMedia("(hover: hover) and (pointer: fine)").matches) return;
  node.focus({ preventScroll: true });
  node.select();
}

interface GateDisplay {
  id: string;
  tone: "" | "ok" | "bad";
  label: string;
  meta: string;
}

type TokenDiagnosis =
  | "pending"
  | "unknown"
  | "token_invalid"
  | "slack_api_error"
  | "pass";
type FailedDiagnosis =
  | null
  | "credentials"
  | "token_invalid"
  | "slack_api_error"
  | "scopes_missing"
  | "scopes_unknown";

function isScopesUnknownState(
  data: BftTeamOnboarding,
  checks: BftRunChecks | null
): boolean {
  const scopeGate = checks?.checks.gates.find((g) => g.gate_id === "scopes");
  if (scopeGate?.reason_class === "scopes_unknown") return true;
  if (
    data.slack.connect_id &&
    data.slack.scope_status === "unknown" &&
    data.milestones.slack_oauth_installed.status === "unknown"
  ) {
    return true;
  }
  return false;
}

function collectMissingScopes(
  data: BftTeamOnboarding,
  checks: BftRunChecks | null
): string[] {
  const scopeGate = checks?.checks.gates.find((g) => g.gate_id === "scopes");
  const fromGate =
    scopeGate?.reason_class !== "scopes_unknown" &&
    Array.isArray(scopeGate?.evidence.missing_scopes)
      ? (scopeGate.evidence.missing_scopes as unknown[]).filter(
          (item): item is string => typeof item === "string" && item.trim().length > 0
        )
      : [];
  const merged = new Set<string>([...data.slack.missing_scopes, ...fromGate]);
  return [...merged].toSorted();
}

function arePrereqGatesConfirmedOk(checks: BftRunChecks | null): boolean {
  if (!checks) return false;
  const byId = new Map(checks.checks.gates.map((g) => [g.gate_id, g]));
  return (
    byId.get("credentials")?.status === "ok" &&
    byId.get("token_live")?.status === "ok" &&
    byId.get("scopes")?.status === "ok"
  );
}

function diagnoseToken(
  checks: BftRunChecks | null,
  checking: boolean,
  checkError: string | null
): TokenDiagnosis {
  if (checking) return "pending";
  if (checkError || !checks) return "unknown";
  const tokenGate = checks.checks.gates.find((g) => g.gate_id === "token_live");
  if (!tokenGate) return "unknown";
  if (tokenGate.status === "ok") return "pass";
  if (tokenGate.status === "fail") {
    if (tokenGate.reason_class === "slack_api_error") return "slack_api_error";
    return "token_invalid";
  }
  return "unknown";
}

function deriveFailedDiagnosis(
  data: BftTeamOnboarding,
  checks: BftRunChecks | null,
  checking: boolean,
  checkError: string | null,
  missingScopes: readonly string[],
  scopesUnknown: boolean
): FailedDiagnosis {
  const credGate = checks?.checks.gates.find((g) => g.gate_id === "credentials");
  if (!checking && !checkError && credGate?.status === "fail") {
    if (credGate.reason_class === "oauth_incomplete" && !data.slack.installed) {
      return null;
    }
    return "credentials";
  }
  const tokenDiag = diagnoseToken(checks, checking, checkError);
  if (tokenDiag === "token_invalid") return "token_invalid";
  if (tokenDiag === "slack_api_error") return "slack_api_error";
  const tokenGate = checks?.checks.gates.find((g) => g.gate_id === "token_live");
  if (
    !checking &&
    !checkError &&
    tokenGate &&
    (tokenGate.status === "skipped" || tokenGate.status === "unavailable")
  ) {
    return "slack_api_error";
  }
  if (scopesUnknown) return "scopes_unknown";
  const scopeGate = checks?.checks.gates.find((g) => g.gate_id === "scopes");
  if (
    missingScopes.length > 0 ||
    (!checking && !checkError && scopeGate?.status === "fail")
  ) {
    return "scopes_missing";
  }
  return null;
}

function deriveGates(
  data: BftTeamOnboarding,
  checks: BftRunChecks | null,
  checking: boolean,
  checkError: string | null,
  missingScopes: readonly string[],
  scopesUnknown: boolean,
  t: TeamOnboardingMessages
): GateDisplay[] {
  const byId = new Map((checks?.checks.gates ?? []).map((g) => [g.gate_id, g]));
  const credGate = byId.get("credentials");
  const scopeGate = byId.get("scopes");
  const channelGate = byId.get("channels_joined");

  const credTone: "" | "ok" | "bad" =
    checking || checkError || !credGate
      ? ""
      : credGate.status === "ok"
        ? "ok"
        : credGate.status === "fail"
          ? "bad"
          : "";
  const credMeta = checking
    ? t.gateChecking
    : credTone === "bad"
      ? t.gateCredentialsFail
      : checkError || credGate?.status === "skipped"
        ? t.gateUnknown
        : "";

  const tokenDiag = diagnoseToken(checks, checking, checkError);
  const tokenTone: "" | "ok" | "bad" =
    tokenDiag === "pass"
      ? "ok"
      : tokenDiag === "token_invalid" || tokenDiag === "slack_api_error"
        ? "bad"
        : "";
  const tokenLabel =
    tokenDiag === "pass"
      ? t.gateTokenOk
      : tokenDiag === "token_invalid"
        ? t.gateTokenFail
        : t.gateTokenPending;
  const tokenMeta =
    tokenDiag === "pending"
      ? t.gateChecking
      : tokenDiag === "unknown" || tokenDiag === "slack_api_error"
        ? t.gateUnknown
        : "";

  const scopesFailed =
    !scopesUnknown &&
    (missingScopes.length > 0 ||
      (!checking && !checkError && scopeGate?.status === "fail"));
  const scopesPassed =
    !checking &&
    !checkError &&
    !scopesUnknown &&
    !scopesFailed &&
    scopeGate?.status === "ok" &&
    data.slack.scope_status === "known";
  const scopeTone: "" | "ok" | "bad" = scopesFailed ? "bad" : scopesPassed ? "ok" : "";
  const scopeLabel = scopesFailed
    ? t.gateScopesFail
    : scopesPassed
      ? t.gateScopesOk
      : t.gateScopesPending;
  const scopeMeta = checking
    ? t.gateChecking
    : scopesUnknown
      ? t.gateScopesUnknown
      : scopesFailed
        ? missingScopes.length > 0
          ? t.gateScopesMissingCount(missingScopes.length)
          : t.gateScopesUnknown
        : scopesPassed
          ? ""
          : t.gateUnknown;

  const blockedAbove =
    credTone === "bad" || tokenTone === "bad" || scopeTone === "bad" || scopesUnknown;
  const gateCount =
    typeof channelGate?.evidence.channels_joined === "number"
      ? channelGate.evidence.channels_joined
      : null;
  const gateTruncated = isTruthyFlag(channelGate?.evidence.truncated);

  let channelTone: "" | "ok" | "bad" = "";
  let channelMeta = "";
  if (checking) {
    channelMeta = t.gateChecking;
  } else if (blockedAbove) {
    channelMeta = t.gateChannelsBlocked;
  } else if (checkError || !channelGate || channelGate.status === "skipped") {
    channelMeta = t.gateUnknown;
  } else if (channelGate.status === "fail") {
    channelTone = "bad";
    channelMeta = t.gateUnknown;
  } else if (gateTruncated && (gateCount === null || gateCount === 0)) {
    channelMeta = t.gateUnknown;
  } else if (gateCount !== null && gateCount > 0) {
    channelTone = "ok";
    channelMeta = gateTruncated
      ? t.gateChannelsAtLeast(gateCount)
      : t.gateChannelsCount(gateCount);
  } else if (channelGate.status === "needs_manual" || gateCount === 0) {
    channelMeta = t.gateChannelsCount(0);
  } else {
    channelMeta = t.gateUnknown;
  }

  return [
    { id: "credentials", tone: credTone, label: t.gateCredentials, meta: credMeta },
    { id: "token_live", tone: tokenTone, label: tokenLabel, meta: tokenMeta },
    { id: "scopes", tone: scopeTone, label: scopeLabel, meta: scopeMeta },
    {
      id: "channels_joined",
      tone: channelTone,
      label: t.gateChannels,
      meta: channelMeta,
    },
  ];
}

function GateList({
  gates,
  ariaLabel,
}: {
  gates: readonly GateDisplay[];
  ariaLabel: string;
}) {
  return (
    <ul aria-label={ariaLabel} className="to-gates">
      {gates.map((gate) => (
        <li className="to-row" data-s={gate.tone} key={gate.id}>
          <Icon
            name={gate.tone === "ok" ? "check" : gate.tone === "bad" ? "alert" : "ring"}
          />
          <span className="to-name">{gate.label}</span>
          <span className="to-value">{gate.meta}</span>
        </li>
      ))}
    </ul>
  );
}

function Spinner() {
  return <i aria-hidden="true" className="to-spin" />;
}

function Message({ action, children }: { action?: ReactNode; children: ReactNode }) {
  return (
    <div className="to-msg" data-tone="bad" role="alert">
      <Icon name="alert" />
      <span>{children}</span>
      {action}
    </div>
  );
}

/** Click-away for a popover (desktop) and the dimmed backdrop of a sheet (mobile). */
function Scrim({ onClose }: { onClose: () => void }) {
  return (
    <button
      aria-hidden="true"
      className="to-scrim"
      onClick={onClose}
      tabIndex={-1}
      type="button"
    />
  );
}

/**
 * The one frame every state renders into. It keeps its place in the tree from
 * stage to stage, so the rail moves on from where it was; only the words and
 * the controls (keyed by stage) are replaced.
 */
function Stage({
  alt,
  busy,
  children,
  closed,
  lead,
  onToggleTheme,
  orgLabel,
  pathname,
  progress = 0,
  railEnd,
  solo,
  stage,
  t,
  theme,
  title,
}: {
  /** The other way to do this step, under the words. */
  alt?: ReactNode;
  busy?: boolean;
  children?: ReactNode;
  /** S5: Slack slides over to Comma. */
  closed?: boolean;
  lead: string;
  onToggleTheme: () => void;
  orgLabel: string;
  pathname?: string;
  /** How far the rail is filled, 0 to 1. */
  progress?: number;
  railEnd?: ReactNode;
  /** System states: one narrow column. */
  solo?: boolean;
  stage: string;
  t: TeamOnboardingMessages;
  theme: ThemeMode;
  title: string;
}) {
  return (
    <div className="to-root" data-stage={stage} data-theme={theme}>
      <header className="to-bar">
        <span className="to-org">{orgLabel}</span>
        <button
          aria-label={theme === "dark" ? t.switchToLight : t.switchToDark}
          className="to-btn to-gh to-ic"
          onClick={onToggleTheme}
          type="button"
        >
          {theme === "dark" ? <SunIcon className="to-i" /> : <Icon name="moon" />}
        </button>
      </header>
      <div className="to-app">
        {pathname ? <FlashNotice pathname={pathname} /> : null}
        <main aria-busy={busy} className="to-stage" data-solo={solo ? "" : undefined}>
          <div className="to-rail" data-closed={closed ? "" : undefined}>
            <CommaMark />
            <span
              aria-hidden="true"
              className="to-rail-line"
              style={{ "--to-p": progress } as CSSProperties}
            />
            <span className="to-rail-track">
              <span className="to-rail-end">
                {railEnd ?? <BrandLogo kind="slack" />}
              </span>
            </span>
          </div>
          <div className="to-head to-in" key={`head-${stage}`}>
            <h1 tabIndex={-1}>{title}</h1>
            <p className="to-lead">{lead}</p>
          </div>
          {children ? (
            <div className="to-work to-in" key={`work-${stage}`}>
              {children}
            </div>
          ) : null}
          {alt ? (
            <div className="to-alt to-in" key={`alt-${stage}`}>
              {alt}
            </div>
          ) : null}
        </main>
      </div>
    </div>
  );
}

export function TeamOnboardingPage({ pathname }: { pathname: string }) {
  const api = useApi();
  const search = useSearch();
  const allMessages = messagesFor(documentLocale());
  const t = allMessages.teamOnboarding;

  const explicitOrg = useMemo(() => {
    const value = new URLSearchParams(search).get("org")?.trim();
    return value ? value : undefined;
  }, [search]);

  const [theme, setTheme] = useState<ThemeMode>(() => resolveInitialTheme(search));
  const toggleTheme = useCallback(
    () => setTheme((prev) => (prev === "dark" ? "light" : "dark")),
    []
  );

  const [session, retrySession] = useResource(
    explicitOrg ? "team-onboarding:session-skip" : "team-onboarding:session",
    async (signal) => {
      if (explicitOrg) return null;
      return api.session(signal);
    }
  );

  const sessionOrgs = session.state === "ready" ? (session.data?.orgs ?? []) : [];
  const resolvedOrg =
    explicitOrg ?? (sessionOrgs.length === 1 ? sessionOrgs[0]?.slug : undefined);

  if (resolvedOrg) {
    return (
      <TeamOnboardingWorkspace
        key={resolvedOrg}
        onToggleTheme={toggleTheme}
        org={resolvedOrg}
        pathname={pathname}
        productName={allMessages.productName}
        t={t}
        theme={theme}
      />
    );
  }

  const frame = { onToggleTheme: toggleTheme, orgLabel: "Comma", t, theme };

  if (session.state === "error" && session.error instanceof BftUnauthenticatedError) {
    return (
      <Stage
        {...frame}
        lead={t.signInLead}
        solo
        stage="sign-in"
        title={t.signInTitle}
      />
    );
  }

  if (session.state === "loading") {
    return (
      <Stage
        {...frame}
        busy
        lead={t.loadingLead}
        solo
        stage="loading"
        title={t.loadingTitle}
      />
    );
  }

  if (session.state === "error") {
    return (
      <Stage
        {...frame}
        lead={errorText(session.error, t.sessionErrorFallback)}
        solo
        stage="session-error"
        title={t.sessionErrorTitle}
      >
        <footer className="to-foot">
          <button
            className="to-btn to-pri"
            onClick={() => retrySession()}
            type="button"
          >
            {t.retry}
          </button>
        </footer>
      </Stage>
    );
  }

  if (sessionOrgs.length > 1) {
    return (
      <Stage
        {...frame}
        lead={t.pickOrgLead}
        solo
        stage="pick-org"
        title={t.pickOrgTitle}
      >
        <section className="to-panel">
          <ul className="to-group to-tools to-ledger">
            {sessionOrgs.map((item) => (
              <li key={item.slug}>
                <button
                  className="to-row to-row-btn to-fold-btn"
                  onClick={() =>
                    navigate(`/onboarding/team?org=${encodeURIComponent(item.slug)}`)
                  }
                  type="button"
                >
                  <span className="to-name">{item.name}</span>
                  <code className="to-value">{item.slug}</code>
                  <Icon name="next" small />
                </button>
              </li>
            ))}
          </ul>
        </section>
      </Stage>
    );
  }

  return (
    <Stage {...frame} lead={t.noOrgsLead} solo stage="no-org" title={t.noOrgsTitle}>
      <footer className="to-foot">
        <a className="to-btn to-pri" href="/signup/teams?mode=new&from=dashboard">
          {t.createOrg}
        </a>
      </footer>
    </Stage>
  );
}

function TeamOnboardingWorkspace({
  org,
  pathname,
  theme,
  onToggleTheme,
  t,
  productName,
}: {
  org: string;
  pathname: string;
  theme: ThemeMode;
  onToggleTheme: () => void;
  t: TeamOnboardingMessages;
  productName: string;
}) {
  const api = useApi();

  const mountedRef = useRef(true);
  const activeOrgRef = useRef(org);
  activeOrgRef.current = org;
  const onboardingSeqRef = useRef(0);
  const checkSeqRef = useRef(0);
  const channelsSeqRef = useRef(0);
  const joinSeqRef = useRef(0);
  const tokenInputRef = useRef<HTMLInputElement | null>(null);
  const pendingInstallReturnKeyRef = useRef<string | null>(null);
  const onboardingReportTriggeredKeyRef = useRef<string | null>(null);
  const wizardCompletedOrgRef = useRef<string | null>(null);
  const wizardCompletePromiseRef = useRef<{
    org: string;
    promise: Promise<boolean>;
  } | null>(null);
  const navIntentSeqRef = useRef(0);
  const pendingPopupRef = useRef<Window | null>(null);

  const closePendingPopup = useCallback(() => {
    const popup = pendingPopupRef.current;
    pendingPopupRef.current = null;
    if (popup && !popup.closed) {
      popup.close();
    }
  }, []);

  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
      closePendingPopup();
    };
  }, [closePendingPopup]);

  const [completingWizard, setCompletingWizard] = useState(false);
  const [wizardCompleteError, setWizardCompleteError] = useState<string | null>(null);

  useEffect(() => {
    wizardCompletedOrgRef.current = null;
    wizardCompletePromiseRef.current = null;
    navIntentSeqRef.current += 1;
    closePendingPopup();
    setCompletingWizard(false);
    setWizardCompleteError(null);
  }, [org, closePendingPopup]);

  const ensureWizardCompleted = useCallback(
    async (targetOrg: string): Promise<boolean> => {
      if (wizardCompletedOrgRef.current === targetOrg) {
        return true;
      }
      const inFlight = wizardCompletePromiseRef.current;
      if (inFlight && inFlight.org === targetOrg) {
        return inFlight.promise;
      }
      setCompletingWizard(true);
      setWizardCompleteError(null);
      const promise = api
        .completeWizard(targetOrg)
        .then(() => {
          if (mountedRef.current && activeOrgRef.current === targetOrg) {
            wizardCompletedOrgRef.current = targetOrg;
            setWizardCompleteError(null);
          }
          return true;
        })
        .catch((error: unknown) => {
          if (mountedRef.current && activeOrgRef.current === targetOrg) {
            setWizardCompleteError(errorText(error, t.wizardCompleteFailed));
          }
          return false;
        })
        .finally(() => {
          if (wizardCompletePromiseRef.current?.promise === promise) {
            wizardCompletePromiseRef.current = null;
          }
          if (mountedRef.current && activeOrgRef.current === targetOrg) {
            setCompletingWizard(false);
          }
        });
      wizardCompletePromiseRef.current = { org: targetOrg, promise };
      return promise;
    },
    [api, t.wizardCompleteFailed]
  );

  const handleS5DashboardLinkClick = useCallback(
    (href: string) => async (event: MouseEvent<HTMLAnchorElement>) => {
      if (event.defaultPrevented || event.button !== 0) {
        return;
      }
      const targetOrg = org;
      const isNewTabClick = (event.metaKey || event.ctrlKey) && !event.altKey;
      const hasModifier =
        event.metaKey || event.ctrlKey || event.shiftKey || event.altKey;

      if (wizardCompletedOrgRef.current === targetOrg) {
        if (hasModifier) return;
        event.preventDefault();
        navigate(href);
        return;
      }

      if (hasModifier && !isNewTabClick) {
        return;
      }

      event.preventDefault();
      closePendingPopup();
      const popup = isNewTabClick ? window.open("", "_blank") : null;
      if (popup) {
        popup.opener = null;
        pendingPopupRef.current = popup;
      }
      const intentSeq = ++navIntentSeqRef.current;
      const completed = await ensureWizardCompleted(targetOrg);
      if (popup && pendingPopupRef.current === popup) {
        pendingPopupRef.current = null;
      }
      const stillValid =
        completed &&
        mountedRef.current &&
        activeOrgRef.current === targetOrg &&
        wizardCompletedOrgRef.current === targetOrg &&
        navIntentSeqRef.current === intentSeq;

      if (stillValid) {
        if (isNewTabClick) {
          if (popup) {
            if (!popup.closed) {
              popup.location.assign(href);
            }
          } else {
            navigate(href);
          }
        } else {
          navigate(href);
        }
      } else if (popup && !popup.closed) {
        popup.close();
      }
    },
    [closePendingPopup, ensureWizardCompleted, org]
  );

  const [data, setData] = useState<BftTeamOnboarding | null>(null);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState<unknown>(null);

  const fetchOnboarding = useCallback(
    async (signal?: AbortSignal): Promise<BftTeamOnboarding | null> => {
      const seq = ++onboardingSeqRef.current;
      try {
        const result = await api.teamOnboarding(org, signal);
        if (
          !mountedRef.current ||
          signal?.aborted ||
          seq !== onboardingSeqRef.current
        ) {
          return null;
        }
        setData(result);
        setLoadError(null);
        setLoading(false);
        return result;
      } catch (error) {
        if (
          !mountedRef.current ||
          signal?.aborted ||
          seq !== onboardingSeqRef.current
        ) {
          return null;
        }
        setLoadError(error);
        setLoading(false);
        throw error;
      }
    },
    [api, org]
  );

  useEffect(() => {
    const controller = new AbortController();
    setLoading(true);
    setLoadError(null);
    void fetchOnboarding(controller.signal).catch(() => undefined);
    return () => controller.abort();
  }, [fetchOnboarding]);

  useEffect(() => {
    document.title = data
      ? `${t.pageTitle} · ${data.org.name}`
      : `${t.pageTitle} · ${productName}`;
  }, [data, productName, t.pageTitle]);

  // Unknown-status check evaluated BEFORE ensure-swarm and all rendering branches.
  const isStatusUnknown = Boolean(
    data &&
    (data.milestones.default_swarm_ready.status === "unknown" ||
      (!data.slack.connect_id &&
        (data.slack.status === "unknown" || data.next_action === "retry_status_check")))
  );

  // Explicit idempotent default Swarm provisioning
  const ensuredOnceRef = useRef(false);
  const [ensuringSwarm, setEnsuringSwarm] = useState(false);
  const [ensureSwarmError, setEnsureSwarmError] = useState<string | null>(null);

  const triggerEnsureSwarm = useCallback(async () => {
    setEnsuringSwarm(true);
    setEnsureSwarmError(null);
    try {
      await api.ensureTeamOnboardingSwarm(org);
      await fetchOnboarding();
    } catch (error) {
      if (!mountedRef.current) return;
      setEnsureSwarmError(errorText(error, t.swarmInitFailed));
    } finally {
      if (mountedRef.current) setEnsuringSwarm(false);
    }
  }, [api, fetchOnboarding, org, t.swarmInitFailed]);

  useEffect(() => {
    if (!data || isStatusUnknown) return;
    if (
      data.project !== null ||
      data.milestones.default_swarm_ready.status !== "known" ||
      !data.can_create_project
    ) {
      return;
    }
    if (ensuredOnceRef.current) return;
    ensuredOnceRef.current = true;
    void triggerEnsureSwarm();
  }, [data, isStatusUnknown, triggerEnsureSwarm]);

  // True 403 detection from admin-gated endpoints
  const [adminForbidden, setAdminForbidden] = useState(false);

  // Progressive disclosure setup states (S1a name -> S1b code -> S2a -> S2b -> S3)
  const [setupStep, setSetupStep] = useState<SetupStep>("name");
  const [botNameInput, setBotNameInput] = useState(DEFAULT_SLACK_BOT_NAME);
  const [manifestState, setManifestState] = useState<ManifestState | null>(null);
  const manifestCacheRef = useRef<ManifestState | null>(null);
  const [configToken, setConfigToken] = useState("");
  const [showConfigToken, setShowConfigToken] = useState(false);
  const [tokenBlurred, setTokenBlurred] = useState(false);
  const [slackOpened, setSlackOpened] = useState(false);
  const [creatingFromToken, setCreatingFromToken] = useState(false);
  const [tokenError, setTokenError] = useState<string | null>(null);
  const [tokenTimedOut, setTokenTimedOut] = useState(false);
  const [rateLimitSeconds, setRateLimitSeconds] = useState(0);
  const [locked502AppId, setLocked502AppId] = useState("");
  const [createdInSession, setCreatedInSession] = useState(false);
  const [notYetInstalledHint, setNotYetInstalledHint] = useState(false);

  // S2b manual credentials state
  const [refilling, setRefilling] = useState(false);
  const [vals, setVals] = useState<SlackCredentialValues>(
    EMPTY_SLACK_CREDENTIAL_VALUES
  );
  const [trimmed, setTrimmed] = useState<Partial<Record<SlackCredentialKey, boolean>>>(
    {}
  );
  const [blurred, setBlurred] = useState<Partial<Record<SlackCredentialKey, boolean>>>(
    {}
  );
  const [savingConnect, setSavingConnect] = useState(false);
  const [setupError, setSetupError] = useState<string | null>(null);

  // Bot self-checks state + latched failure diagnosis
  const [botChecks, setBotChecks] = useState<BftRunChecks | null>(null);
  const [checkingBot, setCheckingBot] = useState(false);
  const [checkError, setCheckError] = useState<string | null>(null);
  const [latchedDiagnosis, setLatchedDiagnosis] = useState<FailedDiagnosis>(null);
  const [showAllDiagChecks, setShowAllDiagChecks] = useState(false);
  const [statusPopoverOpen, setStatusPopoverOpen] = useState(false);
  const autoCheckedKeyRef = useRef<string | null>(null);

  // Public channels, selection, and S5 done state (isolated per projectId:connectId)
  const [channels, setChannels] = useState<BftSlackPublicChannel[] | null>(null);
  const [channelsTruncated, setChannelsTruncated] = useState(false);
  const [channelsLoading, setChannelsLoading] = useState(false);
  const [channelsError, setChannelsError] = useState<string | null>(null);
  const [query, setQuery] = useState("");
  const [picks, setPicks] = useState<Record<string, ChannelMode>>({});
  const [openMenuChannelId, setOpenMenuChannelId] = useState<string | null>(null);
  const [joining, setJoining] = useState(false);
  const [joinError, setJoinError] = useState<string | null>(null);
  const [joinResults, setJoinResults] = useState<BftSlackJoinChannelResult[] | null>(
    null
  );
  const [joinedInSession, setJoinedInSession] = useState(false);
  const [sessionJoinedNames, setSessionJoinedNames] = useState<string[]>([]);
  const [addingMoreChannels, setAddingMoreChannels] = useState(false);
  const [toolsExpanded, setToolsExpanded] = useState(false);

  // Real 429 countdown timer
  useEffect(() => {
    if (rateLimitSeconds <= 0) return;
    const timer = window.setTimeout(() => {
      setRateLimitSeconds((prev) => Math.max(0, prev - 1));
    }, 1000);
    return () => window.clearTimeout(timer);
  }, [rateLimitSeconds]);

  // Close popovers/sheets on Escape
  useEffect(() => {
    if (!statusPopoverOpen && !openMenuChannelId) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") {
        setStatusPopoverOpen(false);
        setOpenMenuChannelId(null);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [statusPopoverOpen, openMenuChannelId]);

  const projectId = data?.project?.id ?? null;
  const connectId = data?.slack.connect_id ?? null;
  const connectKey = projectId && connectId ? `${projectId}:${connectId}` : "";
  const prevConnectKeyRef = useRef<string>(connectKey);

  const clearCredentialDraft = useCallback(() => {
    setVals(EMPTY_SLACK_CREDENTIAL_VALUES);
    setTrimmed({});
    setBlurred({});
    setSetupError(null);
  }, []);

  const resetConnectState = useCallback(
    (nextKey: string) => {
      prevConnectKeyRef.current = nextKey;
      checkSeqRef.current += 1;
      channelsSeqRef.current += 1;
      joinSeqRef.current += 1;
      autoCheckedKeyRef.current = null;
      onboardingReportTriggeredKeyRef.current = null;
      if (pendingInstallReturnKeyRef.current !== nextKey) {
        pendingInstallReturnKeyRef.current = null;
      }
      setRefilling(false);
      setLocked502AppId("");
      setNotYetInstalledHint(false);
      clearCredentialDraft();
      setBotChecks(null);
      setCheckingBot(false);
      setCheckError(null);
      setLatchedDiagnosis(null);
      setShowAllDiagChecks(false);
      setStatusPopoverOpen(false);
      setAdminForbidden(false);
      setChannels(null);
      setChannelsTruncated(false);
      setChannelsLoading(false);
      setChannelsError(null);
      setQuery("");
      setPicks({});
      setOpenMenuChannelId(null);
      setJoining(false);
      setJoinError(null);
      setJoinResults(null);
      setJoinedInSession(false);
      setSessionJoinedNames([]);
      setAddingMoreChannels(false);
      setToolsExpanded(false);
    },
    [clearCredentialDraft]
  );

  useEffect(() => {
    if (prevConnectKeyRef.current === connectKey) return;
    resetConnectState(connectKey);
  }, [connectKey, resetConnectState]);

  const runBotChecks = useCallback(
    async (projId: string, connId: string, latestData?: BftTeamOnboarding | null) => {
      const seq = ++checkSeqRef.current;
      const targetKey = `${projId}:${connId}`;
      setCheckingBot(true);
      setCheckError(null);
      try {
        const result = await api.runSlackBotChecks(org, projId, connId);
        if (
          !mountedRef.current ||
          seq !== checkSeqRef.current ||
          prevConnectKeyRef.current !== targetKey
        ) {
          return;
        }
        setBotChecks(result);
        const refData = latestData ?? data;
        if (refData) {
          const nextUnknown = isScopesUnknownState(refData, result);
          const nextMissing = collectMissingScopes(refData, result);
          const nextDiag = deriveFailedDiagnosis(
            refData,
            result,
            false,
            null,
            nextMissing,
            nextUnknown
          );
          if (nextDiag !== null) {
            setLatchedDiagnosis(nextDiag);
          } else if (arePrereqGatesConfirmedOk(result)) {
            setLatchedDiagnosis(null);
          }
        }
      } catch (error) {
        if (
          !mountedRef.current ||
          seq !== checkSeqRef.current ||
          prevConnectKeyRef.current !== targetKey
        ) {
          return;
        }
        if (isForbiddenError(error)) {
          setAdminForbidden(true);
          return;
        }
        setBotChecks(null);
        setCheckError(errorText(error, t.checkErrorFallback));
      } finally {
        if (mountedRef.current && seq === checkSeqRef.current) {
          setCheckingBot(false);
        }
      }
    },
    [api, data, org, t.checkErrorFallback]
  );

  const refreshAndRecheck = useCallback(async () => {
    setCheckingBot(true);
    setCheckError(null);
    setSetupError(null);
    setNotYetInstalledHint(false);
    try {
      const fresh = await fetchOnboarding();
      if (!mountedRef.current || !fresh) return;
      if (fresh.project && fresh.slack.connect_id) {
        const freshKey = `${fresh.project.id}:${fresh.slack.connect_id}`;
        if (prevConnectKeyRef.current !== freshKey) {
          resetConnectState(freshKey);
        }
        if (
          !fresh.slack.installed &&
          fresh.slack.status !== "installed" &&
          fresh.milestones.slack_oauth_installed.status !== "unknown" &&
          fresh.slack.missing_scopes.length === 0
        ) {
          setNotYetInstalledHint(true);
          setCheckingBot(false);
          return;
        }
        autoCheckedKeyRef.current = freshKey;
        await runBotChecks(fresh.project.id, fresh.slack.connect_id, fresh);
      } else {
        if (prevConnectKeyRef.current !== "") {
          resetConnectState("");
        }
        setCheckingBot(false);
      }
    } catch (error) {
      if (!mountedRef.current) return;
      setCheckingBot(false);
      setCheckError(errorText(error, t.checkErrorFallback));
    }
  }, [fetchOnboarding, resetConnectState, runBotChecks, t.checkErrorFallback]);

  const shouldAutoCheck = Boolean(
    !isStatusUnknown &&
    !adminForbidden &&
    projectId &&
    connectId &&
    (data?.slack.installed ||
      data?.slack.status === "installed" ||
      data?.milestones.slack_oauth_installed.status === "unknown" ||
      (data?.slack.missing_scopes.length ?? 0) > 0)
  );

  useEffect(() => {
    if (!shouldAutoCheck || !projectId || !connectId) return;
    const key = `${projectId}:${connectId}`;
    if (autoCheckedKeyRef.current === key) return;
    autoCheckedKeyRef.current = key;
    void runBotChecks(projectId, connectId);
  }, [shouldAutoCheck, projectId, connectId, runBotChecks]);

  // Unified diagnosis
  const scopesUnknown = useMemo(
    () => (data ? isScopesUnknownState(data, botChecks) : false),
    [data, botChecks]
  );
  const missingScopes = useMemo(
    () => (data ? collectMissingScopes(data, botChecks) : []),
    [data, botChecks]
  );
  const liveDiagnosis = useMemo(
    () =>
      data
        ? deriveFailedDiagnosis(
            data,
            botChecks,
            checkingBot,
            checkError,
            missingScopes,
            scopesUnknown
          )
        : null,
    [data, botChecks, checkingBot, checkError, missingScopes, scopesUnknown]
  );
  const activeDiagnosis: FailedDiagnosis =
    liveDiagnosis ?? (checkingBot || checkError ? latchedDiagnosis : null);

  const prereqChecksReady = Boolean(
    !checkingBot && !checkError && arePrereqGatesConfirmedOk(botChecks)
  );

  const isConnectedHealthy = Boolean(
    !isStatusUnknown && data?.slack.installed && activeDiagnosis === null
  );

  // S3: Auto-recheck once when user returns to this tab after clicking Install to Slack
  const isStageS3 = Boolean(
    !isStatusUnknown &&
    !adminForbidden &&
    data?.project &&
    data.slack.connect_id &&
    !data.slack.installed &&
    activeDiagnosis === null &&
    !refilling &&
    !locked502AppId
  );

  useEffect(() => {
    if (!isStageS3 || !connectKey) return;
    const handleVisibility = () => {
      if (
        document.visibilityState === "visible" &&
        pendingInstallReturnKeyRef.current === connectKey &&
        !checkingBot
      ) {
        pendingInstallReturnKeyRef.current = null;
        void refreshAndRecheck();
      }
    };
    document.addEventListener("visibilitychange", handleVisibility);
    return () => document.removeEventListener("visibilitychange", handleVisibility);
  }, [isStageS3, connectKey, checkingBot, refreshAndRecheck]);

  const loadChannels = useCallback(
    async (projId: string, connId: string, signal?: AbortSignal) => {
      const seq = ++channelsSeqRef.current;
      const targetKey = `${projId}:${connId}`;
      setChannelsLoading(true);
      setChannelsError(null);
      try {
        const result = await api.slackPublicChannels(org, projId, connId, signal);
        if (
          !mountedRef.current ||
          signal?.aborted ||
          seq !== channelsSeqRef.current ||
          prevConnectKeyRef.current !== targetKey
        ) {
          return;
        }
        setChannels(result.channels);
        setChannelsTruncated(result.truncated);
      } catch (error) {
        if (
          !mountedRef.current ||
          signal?.aborted ||
          seq !== channelsSeqRef.current ||
          prevConnectKeyRef.current !== targetKey
        ) {
          return;
        }
        if (isForbiddenError(error)) {
          setAdminForbidden(true);
          return;
        }
        setChannelsError(errorText(error, t.channelsLoadFailed));
      } finally {
        if (mountedRef.current && !signal?.aborted && seq === channelsSeqRef.current) {
          setChannelsLoading(false);
        }
      }
    },
    [api, org, t.channelsLoadFailed]
  );

  useEffect(() => {
    if (!isConnectedHealthy || adminForbidden || !projectId || !connectId) {
      return;
    }
    const controller = new AbortController();
    void loadChannels(projectId, connectId, controller.signal);
    return () => controller.abort();
  }, [isConnectedHealthy, adminForbidden, projectId, connectId, loadChannels]);

  const gates = useMemo(
    () =>
      data
        ? deriveGates(
            data,
            botChecks,
            checkingBot,
            checkError,
            missingScopes,
            scopesUnknown,
            t
          )
        : [],
    [data, botChecks, checkingBot, checkError, missingScopes, scopesUnknown, t]
  );

  const channelById = useMemo(
    () => new Map((channels ?? []).map((c) => [c.id, c])),
    [channels]
  );

  const resolveChannelName = useCallback(
    (result: BftSlackJoinChannelResult): string => {
      const fromResult = result.name?.trim();
      if (fromResult) return fromResult;
      const fromList = channelById.get(result.channel_id)?.name?.trim();
      return fromList || result.channel_id;
    },
    [channelById]
  );

  const botNamePreview = useMemo(
    () => previewSlackBotName(botNameInput),
    [botNameInput]
  );
  const effectiveBotName = botNamePreview.appName;
  const isManualSetup =
    !data?.slack.connect_id &&
    (setupStep === "manual_create" || setupStep === "manual_creds");
  const manifestKey = data?.project?.id
    ? `${org}:${data.project.id}:${effectiveBotName}`
    : "";

  // Fetch effectiveBotName-scoped Slack manifest link for manual S2a/S2b (including default "Comma")
  useEffect(() => {
    if (!isManualSetup || !data?.project?.id || !manifestKey) {
      return;
    }
    const cached = manifestCacheRef.current;
    if (
      cached &&
      cached.key === manifestKey &&
      (cached.status === "ready" || cached.status === "fallback")
    ) {
      setManifestState(cached);
      return;
    }
    const loadingState: ManifestState = {
      key: manifestKey,
      status: "loading",
      url: null,
    };
    manifestCacheRef.current = loadingState;
    setManifestState(loadingState);
    const controller = new AbortController();
    void api
      .slackManifest(org, data.project.id, effectiveBotName, controller.signal)
      .then((manifest) => {
        if (controller.signal.aborted || !mountedRef.current) return;
        const createUrl = manifest?.create_url?.trim() || null;
        const next: ManifestState = createUrl
          ? { key: manifestKey, status: "ready", url: createUrl }
          : { key: manifestKey, status: "fallback", url: null };
        manifestCacheRef.current = next;
        setManifestState(next);
      })
      .catch(() => {
        if (controller.signal.aborted || !mountedRef.current) return;
        const next: ManifestState = {
          key: manifestKey,
          status: "fallback",
          url: null,
        };
        manifestCacheRef.current = next;
        setManifestState(next);
      });
    return () => controller.abort();
  }, [api, data?.project?.id, effectiveBotName, isManualSetup, manifestKey, org]);

  // S1b single-code submit handler (auto-triggered on valid paste, Enter, or retry)
  const submitConfigToken = async (rawToken?: string) => {
    if (!data?.project || creatingFromToken || rateLimitSeconds > 0) return;
    const cleaned = (rawToken ?? configToken).trim();
    if (!isValidSlackConfigToken(cleaned)) {
      setTokenBlurred(true);
      return;
    }
    setCreatingFromToken(true);
    setTokenError(null);
    setTokenTimedOut(false);
    try {
      const res = await api.createSlackConnectFromConfigToken(org, data.project.id, {
        config_token: cleaned,
        app_name: effectiveBotName,
        inbound_agent_id: null,
        member_scope: "organization",
      });
      if (!mountedRef.current) return;
      setConfigToken("");
      setTokenBlurred(false);
      setCreatedInSession(true);
      const returnedConnectId =
        typeof res.connect.connect_id === "string" && res.connect.connect_id.trim()
          ? res.connect.connect_id.trim()
          : null;
      if (res.oauth_url) {
        if (returnedConnectId) {
          pendingInstallReturnKeyRef.current = `${data.project.id}:${returnedConnectId}`;
        }
        window.open(res.oauth_url, "_blank", "noopener,noreferrer");
      }
      const fresh = await fetchOnboarding();
      if (
        res.oauth_url &&
        !returnedConnectId &&
        fresh?.project &&
        fresh.slack.connect_id
      ) {
        pendingInstallReturnKeyRef.current = `${fresh.project.id}:${fresh.slack.connect_id}`;
      }
    } catch (error) {
      if (!mountedRef.current) return;
      if (error instanceof BftApiError) {
        if (error.code === "invalid_manifest") {
          setTokenError(t.tokenErrorInvalidManifest);
          return;
        }
        if (error.status === 422 || error.code === "invalid_configuration_token") {
          setTokenError(t.tokenError422);
          window.requestAnimationFrame(() => tokenInputRef.current?.select());
          return;
        }
        if (error.status === 403 && error.code === "configuration_access_denied") {
          setTokenError(t.tokenError403);
          return;
        }
        if (error.status === 403) {
          setAdminForbidden(true);
          return;
        }
        if (error.status === 429 || error.code === "rate_limited") {
          const wait =
            error.retryAfterSeconds && error.retryAfterSeconds > 0
              ? error.retryAfterSeconds
              : 30;
          setRateLimitSeconds(wait);
          setTokenError(null);
          return;
        }
        if (error.code === "slack_app_created_connect_failed" && error.appId?.trim()) {
          const createdAppId = error.appId.trim();
          clearCredentialDraft();
          setLocked502AppId(createdAppId);
          setVals({ ...EMPTY_SLACK_CREDENTIAL_VALUES, app_id: createdAppId });
          setSetupStep("manual_creds");
          return;
        }
        if (error.status === 504 || error.code === "slack_create_timeout") {
          setTokenTimedOut(true);
          setTokenError(t.tokenError504);
          return;
        }
      }
      setTokenError(t.tokenErrorGeneric);
    } finally {
      if (mountedRef.current) setCreatingFromToken(false);
    }
  };

  // S2b credential repair / manual save handlers
  const isRepairingCredentials = activeDiagnosis === "credentials" && refilling;
  const is502Repair = Boolean(locked502AppId);
  const lockedAppId = is502Repair
    ? locked502AppId
    : isRepairingCredentials
      ? (data?.milestones.slack_app_configured.app_id?.trim() ?? "")
      : "";

  const handleFieldChange = (key: SlackCredentialKey, raw: string) => {
    if (key === "app_id" && lockedAppId) return;
    const normalized = normalizeSlackCredentialInput(raw);
    setVals((prev) => ({ ...prev, [key]: normalized.value }));
    setTrimmed((prev) => ({
      ...prev,
      [key]: normalized.value.length > 0 && (normalized.trimmed || Boolean(prev[key])),
    }));
    setSetupError(null);
  };

  const handleSaveAndInstall = async () => {
    if (!data?.project || savingConnect) return;
    const effectiveVals: SlackCredentialValues = lockedAppId
      ? { ...vals, app_id: lockedAppId }
      : vals;
    if (!allSlackCredentialsValid(effectiveVals)) return;
    const wasRepairing = isRepairingCredentials;
    const requiresAppIdMatch = isRepairingCredentials || is502Repair;
    const expectedAppId = lockedAppId || effectiveVals.app_id;
    setSavingConnect(true);
    setSetupError(null);
    try {
      await api.createSlackConnect(org, data.project.id, {
        ...buildSlackCredentialsDraft(effectiveBotName, effectiveVals),
        inbound_agent_id: null,
        member_scope: "organization",
      });
      if (!mountedRef.current) return;
      setRefilling(false);
      setLocked502AppId("");
      clearCredentialDraft();
      setCreatedInSession(true);
      const updated = await fetchOnboarding();
      const returnedAppId =
        updated?.milestones.slack_app_configured.app_id?.trim() ?? "";
      const appIdMatches = returnedAppId === expectedAppId;
      if (updated?.slack.install_url && (!requiresAppIdMatch || appIdMatches)) {
        if (updated.project && updated.slack.connect_id) {
          pendingInstallReturnKeyRef.current = `${updated.project.id}:${updated.slack.connect_id}`;
        }
        window.open(updated.slack.install_url, "_blank", "noopener,noreferrer");
      }
      if (wasRepairing && updated?.project && updated.slack.connect_id) {
        const freshKey = `${updated.project.id}:${updated.slack.connect_id}`;
        if (prevConnectKeyRef.current !== freshKey) {
          resetConnectState(freshKey);
        }
        autoCheckedKeyRef.current = freshKey;
        await runBotChecks(updated.project.id, updated.slack.connect_id, updated);
      }
    } catch (error) {
      if (!mountedRef.current) return;
      if (isForbiddenError(error)) {
        setAdminForbidden(true);
        return;
      }
      setSetupError(errorText(error, t.saveFailed));
    } finally {
      if (mountedRef.current) setSavingConnect(false);
    }
  };

  const toggleChannel = (channel: BftSlackPublicChannel) => {
    if (joining || channel.is_member) return;
    setJoinError(null);
    setOpenMenuChannelId(null);
    setPicks((prev) => {
      if (Object.hasOwn(prev, channel.id)) {
        const next = { ...prev };
        delete next[channel.id];
        return next;
      }
      if (Object.keys(prev).length >= MAX_JOIN_BATCH) {
        setJoinError(t.maxBatchError(MAX_JOIN_BATCH));
        return prev;
      }
      return {
        ...prev,
        [channel.id]: channel.is_ext_shared === false ? "on" : "at",
      };
    });
  };

  const setChannelMode = (channel: BftSlackPublicChannel, mode: ChannelMode) => {
    if (joining || channel.is_member) return;
    if (mode === "on" && channel.is_ext_shared !== false) return;
    setPicks((prev) =>
      Object.hasOwn(prev, channel.id) ? { ...prev, [channel.id]: mode } : prev
    );
    setOpenMenuChannelId(null);
  };

  const handleJoinSelected = async () => {
    if (!projectId || !connectId || joining || !prereqChecksReady) return;
    const activeKey = `${projectId}:${connectId}`;
    const pickedEntries = Object.entries(picks).filter(([id]) => {
      const ch = channelById.get(id);
      return ch !== undefined && !ch.is_member;
    });
    if (pickedEntries.length === 0) return;

    const triageOnIds: string[] = [];
    const mentionOnlyIds: string[] = [];
    for (const [id, mode] of pickedEntries) {
      const ch = channelById.get(id);
      if (mode === "on" && ch?.is_ext_shared === false) {
        triageOnIds.push(id);
      } else {
        mentionOnlyIds.push(id);
      }
    }

    const seq = ++joinSeqRef.current;
    setJoining(true);
    setJoinError(null);
    setOpenMenuChannelId(null);
    const collectedResults: BftSlackJoinChannelResult[] = [];
    let batchError: string | null = null;

    const commitBatchResults = (results: BftSlackJoinChannelResult[]) => {
      collectedResults.push(...results);
      const joinedOkIds = new Set(results.filter((r) => r.ok).map((r) => r.channel_id));
      if (joinedOkIds.size > 0) {
        setChannels((prev) =>
          prev
            ? prev.map((c) => (joinedOkIds.has(c.id) ? { ...c, is_member: true } : c))
            : prev
        );
        setPicks((prev) => {
          const next = { ...prev };
          for (const id of joinedOkIds) delete next[id];
          return next;
        });
      }
    };

    try {
      if (triageOnIds.length > 0) {
        const res = await api.joinSlackChannels(org, projectId, connectId, {
          channel_ids: triageOnIds,
          enable_triage: true,
        });
        if (
          !mountedRef.current ||
          seq !== joinSeqRef.current ||
          prevConnectKeyRef.current !== activeKey
        ) {
          return;
        }
        commitBatchResults(res.results);
      }
      if (mentionOnlyIds.length > 0) {
        const res = await api.joinSlackChannels(org, projectId, connectId, {
          channel_ids: mentionOnlyIds,
          enable_triage: false,
        });
        if (
          !mountedRef.current ||
          seq !== joinSeqRef.current ||
          prevConnectKeyRef.current !== activeKey
        ) {
          return;
        }
        commitBatchResults(res.results);
      }
    } catch (error) {
      if (
        !mountedRef.current ||
        seq !== joinSeqRef.current ||
        prevConnectKeyRef.current !== activeKey
      ) {
        return;
      }
      if (isForbiddenError(error)) {
        setAdminForbidden(true);
        return;
      }
      batchError = errorText(error, t.joinFailedFallback);
    } finally {
      if (
        mountedRef.current &&
        seq === joinSeqRef.current &&
        prevConnectKeyRef.current === activeKey
      ) {
        const okResults = collectedResults.filter((r) => r.ok);
        if (collectedResults.length > 0) {
          setJoinResults((prev) => [...(prev ?? []), ...collectedResults]);
        }
        const failedItems = collectedResults.filter((r) => !r.ok);
        const itemErrors = failedItems.map(
          (f) => `#${resolveChannelName(f)}: ${f.error?.trim() || t.joinFailedFallback}`
        );
        const combinedErrors = [...(batchError ? [batchError] : []), ...itemErrors];
        if (combinedErrors.length > 0) {
          setJoinError(combinedErrors.join(" / "));
        }
        setJoining(false);
        if (okResults.length > 0) {
          const okNames = okResults.map((r) => resolveChannelName(r));
          setSessionJoinedNames((prev) => {
            const seen = new Set(prev);
            const merged = [...prev];
            for (const name of okNames) {
              if (!seen.has(name)) {
                seen.add(name);
                merged.push(name);
              }
            }
            return merged;
          });
          setJoinedInSession(true);
          setAddingMoreChannels(false);
          // Best-effort non-blocking onboarding report trigger once per connect (keepalive: true, silent on failure)
          if (onboardingReportTriggeredKeyRef.current !== activeKey) {
            onboardingReportTriggeredKeyRef.current = activeKey;
            api.triggerSlackOnboardingReport(org, projectId, {
              connect_id: connectId,
              channel_ids: okResults.slice(0, 2).map((r) => r.channel_id),
            });
          }
          void ensureWizardCompleted(org);
          await runBotChecks(projectId, connectId);
          void fetchOnboarding().catch(() => undefined);
        }
      } else if (mountedRef.current && seq === joinSeqRef.current) {
        setJoining(false);
      }
    }
  };

  const orgLabel = data?.org.name ?? org;
  const frame = { onToggleTheme, orgLabel, pathname, t, theme };

  if (loadError instanceof BftUnauthenticatedError) {
    return (
      <Stage
        {...frame}
        lead={t.signInLead}
        solo
        stage="sign-in"
        title={t.signInTitle}
      />
    );
  }

  if (loading && !data) {
    return (
      <Stage
        {...frame}
        busy
        lead={t.loadingLead}
        solo
        stage="loading"
        title={t.loadingTitle}
      />
    );
  }

  if (loadError || !data) {
    return (
      <Stage
        {...frame}
        lead={errorText(loadError, t.sessionErrorFallback)}
        solo
        stage="load-error"
        title={t.loadErrorTitle}
      >
        <footer className="to-foot">
          <button
            className="to-btn to-pri"
            onClick={() => void fetchOnboarding().catch(() => undefined)}
            type="button"
          >
            {t.retry}
          </button>
        </footer>
      </Stage>
    );
  }

  // Global status unknown (checked BEFORE !data.project & ensure-swarm & S1)
  if (isStatusUnknown) {
    return (
      <Stage
        {...frame}
        lead={t.statusUnknownLead}
        solo
        stage="status-unknown"
        title={t.statusUnknownTitle}
      >
        {checkError ? <Message>{checkError}</Message> : null}
        <footer className="to-foot">
          <button
            aria-busy={checkingBot}
            className="to-btn to-pri"
            disabled={checkingBot}
            onClick={() => void refreshAndRecheck()}
            type="button"
          >
            {checkingBot ? <Spinner /> : null}
            <span>{t.retryStatus}</span>
          </button>
        </footer>
      </Stage>
    );
  }

  // Default Swarm confirmed absent
  if (!data.project) {
    const [title, lead] = ensuringSwarm
      ? ([t.swarmEnsuringTitle, t.swarmEnsuringLead] as const)
      : data.can_create_project
        ? ([t.swarmNeedInitTitle, t.swarmNeedInitLead] as const)
        : ([t.swarmAdminOnlyTitle, t.swarmAdminOnlyLead] as const);
    return (
      <Stage {...frame} lead={lead} solo stage="swarm" title={title}>
        {ensureSwarmError ? <Message>{ensureSwarmError}</Message> : null}
        {data.can_create_project ? (
          <footer className="to-foot">
            <button
              aria-busy={ensuringSwarm}
              className="to-btn to-pri"
              disabled={ensuringSwarm}
              onClick={() => void triggerEnsureSwarm()}
              type="button"
            >
              {ensuringSwarm ? <Spinner /> : null}
              <span>{ensuringSwarm ? t.swarmInitBusy : t.swarmInitAction}</span>
            </button>
          </footer>
        ) : null}
      </Stage>
    );
  }

  const openSlackHref = buildOpenSlackHref(data.milestones.slack_app_configured.app_id);
  const appId = data.milestones.slack_app_configured.app_id?.trim() ?? "";

  // True 403 on Slack management endpoints -> clean read-only status
  if (adminForbidden) {
    return (
      <Stage
        {...frame}
        lead={t.memberReadOnlyLead}
        progress={data.slack.installed ? 1 : 0}
        solo
        stage="read-only"
        title={t.memberReadOnlyTitle}
      >
        <p className="to-note">
          {data.slack.installed
            ? t.memberReadOnlyConnected(data.slack.workspace_name)
            : t.memberReadOnlyPending}
        </p>
        {data.slack.installed ? (
          <footer className="to-foot">
            <a
              className="to-btn to-pri to-li"
              href={openSlackHref}
              rel="noopener noreferrer"
              target="_blank"
            >
              <BrandLogo kind="slack" />
              <span>{t.openSlackAction}</span>
            </a>
          </footer>
        ) : null}
      </Stage>
    );
  }

  // Diagnosis (all four checks folded behind one row)
  if (activeDiagnosis !== null && !(activeDiagnosis === "credentials" && refilling)) {
    const isCredsFailed = activeDiagnosis === "credentials";
    const allowReinstall =
      activeDiagnosis !== "slack_api_error" && Boolean(data.slack.install_url);
    const [title, lead] = (
      {
        credentials: [t.brokenCredentialsTitle, t.brokenCredentialsLead],
        scopes_missing: [t.brokenScopesTitle(missingScopes.length), t.brokenScopesLead],
        scopes_unknown: [t.brokenScopesUnknownTitle, t.brokenScopesUnknownLead],
        slack_api_error: [t.brokenApiTitle, t.brokenApiLead],
        token_invalid: [t.brokenTokenTitle, t.brokenTokenLead],
      } as const
    )[activeDiagnosis];

    return (
      <Stage
        {...frame}
        lead={lead}
        progress={0.75}
        stage={`diag-${activeDiagnosis}`}
        title={title}
      >
        <section className="to-panel">
          <div className="to-body">
            {activeDiagnosis === "scopes_missing" && missingScopes.length > 0 ? (
              <ul className="to-group to-ledger">
                {missingScopes.map((scope) => (
                  <li className="to-row" data-s="bad" key={scope}>
                    <Icon name="alert" />
                    <code className="to-name">{scope}</code>
                  </li>
                ))}
              </ul>
            ) : null}
            <div className="to-group to-fold">
              <button
                aria-expanded={showAllDiagChecks}
                className="to-row to-row-btn to-fold-btn"
                onClick={() => setShowAllDiagChecks((prev) => !prev)}
                type="button"
              >
                <span>
                  {showAllDiagChecks ? t.hideAllChecksLink : t.showAllChecksLink}
                </span>
                <span />
                <Icon name="chevron" small />
              </button>
              {showAllDiagChecks ? (
                <GateList ariaLabel={t.checksAria} gates={gates} />
              ) : null}
            </div>
            {checkError ? <Message>{checkError}</Message> : null}
          </div>
          <footer className="to-foot" data-dock>
            {isCredsFailed ? (
              <button
                className="to-btn to-pri"
                onClick={() => {
                  clearCredentialDraft();
                  if (appId) {
                    setVals({ ...EMPTY_SLACK_CREDENTIAL_VALUES, app_id: appId });
                  }
                  setRefilling(true);
                }}
                type="button"
              >
                {t.editCredentialsAction}
              </button>
            ) : null}
            {allowReinstall && data.slack.install_url ? (
              <a
                className={`to-btn ${isCredsFailed ? "to-se" : "to-pri"} to-li`}
                href={data.slack.install_url}
                rel="noopener noreferrer"
                target="_blank"
              >
                <BrandLogo kind="slack" />
                <span>{t.reinstallAction}</span>
              </a>
            ) : null}
            <button
              aria-busy={checkingBot}
              className={`to-btn ${isCredsFailed || allowReinstall ? "to-gh" : "to-pri"}`}
              disabled={checkingBot || !connectId}
              onClick={() => void refreshAndRecheck()}
              type="button"
            >
              {checkingBot ? <Spinner /> : null}
              <span>{checkingBot ? t.checkingAction : t.recheckAction}</span>
            </button>
          </footer>
        </section>
      </Stage>
    );
  }

  // S4 / S5: Connected & healthy
  if (isConnectedHealthy) {
    const channelGate = botChecks?.checks.gates.find(
      (g) => g.gate_id === "channels_joined"
    );
    const gateJoinedCount =
      typeof channelGate?.evidence.channels_joined === "number"
        ? channelGate.evidence.channels_joined
        : 0;
    const showDoneStage =
      !addingMoreChannels &&
      (joinedInSession || (prereqChecksReady && gateJoinedCount >= 1));
    const validPickedCount = Object.keys(picks).filter((id) => {
      const ch = channelById.get(id);
      return ch !== undefined && !ch.is_member;
    }).length;

    // S5: Done
    if (showDoneStage) {
      // Latest result per channel this session; on a later visit, the channels Comma is in.
      const joinedNow = new Map(
        (joinResults ?? []).filter((r) => r.ok).map((r) => [r.channel_id, r])
      );
      const joinedRows =
        joinedNow.size > 0
          ? [...joinedNow.values()].map((r) => ({
              id: r.channel_id,
              name: resolveChannelName(r),
              mode: r.triage_enabled === true ? t.modeShortTriage : t.modeShortMention,
              note: r.triage_skipped_reason
                ? t.triageSkipReason(r.triage_skipped_reason)
                : "",
              hasSkippedTriage: Boolean(r.triage_skipped_reason),
            }))
          : (channels ?? [])
              .filter((c) => c.is_member)
              .map((c) => ({
                id: c.id,
                name: c.name,
                mode: "",
                note: "",
                hasSkippedTriage: false,
              }));
      const joinedTotal =
        sessionJoinedNames.length > 0 ? sessionJoinedNames.length : gateJoinedCount;
      const shownRows = joinedRows.filter(
        (row, index) => index < MAX_DONE_ROWS || row.hasSkippedTriage
      );
      const hiddenCount = Math.max(0, joinedTotal - shownRows.length);

      const tools = data.milestones.tool_or_monoid_connected;
      const monoidOnline = tools.monoid_connected === true;
      const monoidBoundOffline = !monoidOnline && tools.monoid_bound === true;
      const oauthReady = tools.oauth_connected === true;
      const connectedToolsCount =
        (oauthReady ? 1 : 0) + (monoidOnline || monoidBoundOffline ? 1 : 0);
      const githubToolsHref = projectHref(org, data.project.id, "/plugins");
      const monoidToolsHref = projectHref(org, data.project.id, "/stillfail");

      return (
        <Stage
          {...frame}
          closed
          lead={t.doneLead}
          progress={1}
          stage="s5"
          title={t.doneTitleCount(joinedTotal)}
        >
          <section className="to-panel">
            <div className="to-body">
              <ul className="to-group to-ledger">
                {shownRows.map((row) => (
                  <li className="to-row" key={row.id}>
                    <Icon name="hash" />
                    <span className="to-name">
                      <b>{row.name}</b>
                      {row.note ? <small>{row.note}</small> : null}
                    </span>
                    <span className="to-value">{row.mode}</span>
                  </li>
                ))}
                {shownRows.length > 0 && hiddenCount > 0 ? (
                  <li className="to-row">
                    <span />
                    <span className="to-value">{t.doneMoreChannels(hiddenCount)}</span>
                  </li>
                ) : null}
                <li>
                  <button
                    className="to-row to-row-btn"
                    onClick={() => {
                      closePendingPopup();
                      navIntentSeqRef.current += 1;
                      setAddingMoreChannels(true);
                    }}
                    type="button"
                  >
                    <Icon name="plus" />
                    <span>{t.addMoreChannelsLink}</span>
                  </button>
                </li>
              </ul>

              {joinError ? (
                <Message
                  action={
                    validPickedCount === 0 ? null : checkingBot ? (
                      <button disabled type="button">
                        {t.checkingAction}
                      </button>
                    ) : !prereqChecksReady ? (
                      <button onClick={() => void refreshAndRecheck()} type="button">
                        {t.recheckAction}
                      </button>
                    ) : (
                      <button
                        disabled={joining}
                        onClick={() => void handleJoinSelected()}
                        type="button"
                      >
                        {t.retry}
                      </button>
                    )
                  }
                >
                  {joinError}
                </Message>
              ) : null}

              {wizardCompleteError ? (
                <Message
                  action={
                    <button
                      disabled={completingWizard}
                      onClick={() => void ensureWizardCompleted(org)}
                      type="button"
                    >
                      {t.retry}
                    </button>
                  }
                >
                  {wizardCompleteError}
                </Message>
              ) : null}
            </div>
            <footer className="to-foot" data-dock>
              <a
                className="to-btn to-pri to-li"
                href={openSlackHref}
                rel="noopener noreferrer"
                target="_blank"
              >
                <BrandLogo kind="slack" />
                <span>{t.openSlackAction}</span>
              </a>
            </footer>
          </section>

          <section className="to-panel">
            <div className="to-group to-tools">
              <button
                aria-expanded={toolsExpanded}
                className="to-row to-row-btn to-fold-btn"
                onClick={() => setToolsExpanded((prev) => !prev)}
                type="button"
              >
                <span>{t.toolsTitle}</span>
                <span className="to-value">
                  {connectedToolsCount > 0
                    ? t.toolsConnectedCount(connectedToolsCount)
                    : t.toolsOptionalTag}
                </span>
                <Icon name="chevron" small />
              </button>
              {toolsExpanded ? (
                <ul>
                  <li className="to-row">
                    <BrandLogo kind="github" />
                    <span className="to-name">
                      <b>GitHub</b>
                      <small>{t.toolGithubDesc}</small>
                    </span>
                    {oauthReady ? (
                      <span className="to-ok">
                        <Icon name="check" />
                        {t.toolConnected}
                      </span>
                    ) : (
                      <a
                        aria-label={t.toolConnectAria("GitHub")}
                        className="to-btn to-se to-sm"
                        href={githubToolsHref}
                        onClick={handleS5DashboardLinkClick(githubToolsHref)}
                      >
                        {t.toolConnect}
                      </a>
                    )}
                  </li>
                  <li className="to-row">
                    <BrandLogo kind="monoid" />
                    <span className="to-name">
                      <b>{t.toolMonoidName}</b>
                      <small>{t.toolMonoidDesc}</small>
                    </span>
                    {monoidOnline ? (
                      <span className="to-ok">
                        <Icon name="check" />
                        {t.toolMonoidOnline}
                      </span>
                    ) : monoidBoundOffline ? (
                      <span className="to-value">{t.toolMonoidBoundOffline}</span>
                    ) : (
                      <a
                        aria-label={t.toolConnectAria(t.toolMonoidName)}
                        className="to-btn to-se to-sm"
                        href={monoidToolsHref}
                        onClick={handleS5DashboardLinkClick(monoidToolsHref)}
                      >
                        {t.toolConnect}
                      </a>
                    )}
                  </li>
                </ul>
              ) : null}
            </div>
          </section>
        </Stage>
      );
    }

    // S4: Channel picker
    const showSearch = (channels?.length ?? 0) > 8;
    const filteredChannels = (channels ?? []).filter((channel) =>
      channel.name.toLowerCase().includes(query.trim().toLowerCase().replace(/^#/, ""))
    );
    const waitingOnChecks = validPickedCount > 0 && !prereqChecksReady && checkingBot;

    const railEnd = checkingBot ? (
      <span aria-busy="true" className="to-status">
        <Spinner />
        <span>{t.checkingAction}</span>
      </span>
    ) : checkError ? (
      <button
        className="to-status"
        data-tone="bad"
        onClick={() => void refreshAndRecheck()}
        type="button"
      >
        <Icon name="alert" />
        <span>{t.statusCheckFailed}</span>
      </button>
    ) : prereqChecksReady ? (
      <>
        <button
          aria-expanded={statusPopoverOpen}
          aria-haspopup="dialog"
          className="to-status"
          onClick={() => setStatusPopoverOpen((prev) => !prev)}
          type="button"
        >
          <BrandLogo kind="slack" />
          <span>{t.statusConnected}</span>
        </button>
        {statusPopoverOpen ? (
          <>
            <Scrim onClose={() => setStatusPopoverOpen(false)} />
            <dialog aria-label={t.checksAria} className="to-popover" open>
              <div className="to-pop-head">
                <span>{t.checksTitle}</span>
                <button
                  aria-label={t.recheckAction}
                  className="to-btn to-gh to-ic"
                  disabled={!connectId}
                  onClick={() => void refreshAndRecheck()}
                  type="button"
                >
                  <Icon name="redo" />
                </button>
              </div>
              <GateList ariaLabel={t.checksAria} gates={gates} />
            </dialog>
          </>
        ) : null}
      </>
    ) : null;

    return (
      <Stage
        {...frame}
        lead={t.channelsLead}
        progress={1}
        railEnd={railEnd}
        stage="s4"
        title={t.channelsTitle}
      >
        <section className="to-panel">
          <div className="to-body">
            {showSearch ? (
              <label className="to-well to-find">
                <SearchIcon className="to-i" />
                <input
                  aria-label={t.searchChannelsAria}
                  autoComplete="off"
                  onChange={(event) => setQuery(event.target.value)}
                  placeholder={t.searchChannelsPlaceholder}
                  value={query}
                />
              </label>
            ) : null}

            {channelsError ? (
              <Message
                action={
                  <button
                    onClick={() =>
                      connectId && void loadChannels(data.project!.id, connectId)
                    }
                    type="button"
                  >
                    {t.retry}
                  </button>
                }
              >
                {channelsError}
              </Message>
            ) : null}

            {channelsLoading && channels === null ? (
              <p aria-busy="true" className="to-note">
                {t.channelsLoading}
              </p>
            ) : channels === null ? null : filteredChannels.length === 0 ? (
              <p className="to-note">
                {query.trim() ? t.channelsEmptySearch : t.channelsEmpty}
              </p>
            ) : (
              <ul className="to-group to-chs">
                {filteredChannels.map((channel) => {
                  const selected = Object.hasOwn(picks, channel.id);
                  const lockedMentionOnly = channel.is_ext_shared !== false;
                  const mode: ChannelMode = lockedMentionOnly
                    ? "at"
                    : (picks[channel.id] ?? "on");
                  const menuOpen = openMenuChannelId === channel.id;
                  const hint =
                    channel.is_ext_shared === true
                      ? t.channelExternalHint
                      : channel.is_ext_shared === null
                        ? t.channelSharingUnknownHint
                        : t.channelMembersCount(channel.num_members);
                  return (
                    <li
                      className="to-ch"
                      data-member={channel.is_member ? "true" : undefined}
                      data-on={selected ? "true" : undefined}
                      key={channel.id}
                    >
                      {channel.is_member ? null : (
                        <>
                          <input
                            aria-label={`#${channel.name}`}
                            checked={selected}
                            className="to-hit"
                            disabled={joining}
                            onChange={() => toggleChannel(channel)}
                            type="checkbox"
                          />
                          <span aria-hidden="true" className="to-box">
                            <Icon name="check" />
                          </span>
                        </>
                      )}
                      <span aria-hidden="true" className="to-glyph">
                        <Icon name="hash" />
                        <Icon name="check" />
                      </span>
                      <span className="to-cn">
                        <b>{channel.name}</b>
                        <small>{hint}</small>
                      </span>
                      <span className="to-tail">
                        {channel.is_member ? (
                          <span>{t.channelMember}</span>
                        ) : lockedMentionOnly ? (
                          <span className="to-lock">
                            <Icon name="lock" small />
                            <span>{t.modeShortMention}</span>
                          </span>
                        ) : selected ? (
                          <button
                            aria-expanded={menuOpen}
                            aria-haspopup="menu"
                            aria-label={t.channelModeAria(channel.name)}
                            className="to-mode to-in"
                            disabled={joining}
                            onClick={() =>
                              setOpenMenuChannelId(menuOpen ? null : channel.id)
                            }
                            type="button"
                          >
                            <span>
                              {mode === "on" ? t.modeShortTriage : t.modeShortMention}
                            </span>
                            <Icon name="chevron" small />
                          </button>
                        ) : null}
                        {channel.is_member || selected ? null : (
                          <span aria-hidden="true" className="to-add">
                            <Icon name="plus" />
                          </span>
                        )}

                        {menuOpen && !lockedMentionOnly ? (
                          <>
                            <Scrim onClose={() => setOpenMenuChannelId(null)} />
                            <div
                              aria-label={t.channelModeAria(channel.name)}
                              className="to-popover"
                              role="menu"
                            >
                              <p aria-hidden="true" className="to-sheet-title">
                                {t.channelModeAria(channel.name)}
                              </p>
                              {(["on", "at"] as const).map((option) => (
                                <button
                                  aria-checked={mode === option}
                                  className="to-opt"
                                  key={option}
                                  onClick={() => setChannelMode(channel, option)}
                                  role="menuitemradio"
                                  type="button"
                                >
                                  <span className="to-name">
                                    <b>
                                      {option === "on" ? t.modeTriage : t.modeMention}
                                    </b>
                                    <small>
                                      {option === "on"
                                        ? t.modeTriageDesc
                                        : t.modeMentionDesc}
                                    </small>
                                  </span>
                                  {mode === option ? <Icon name="check" /> : null}
                                </button>
                              ))}
                            </div>
                          </>
                        ) : null}
                      </span>
                    </li>
                  );
                })}
              </ul>
            )}

            {channelsTruncated ? (
              <p className="to-note to-list-note">
                {t.channelsTruncated} <code>{t.inviteBotCommand}</code>
              </p>
            ) : null}
            <p className="to-note to-list-note">
              {t.privateChannelNotePrefix} <code>{t.inviteBotCommand}</code>
            </p>

            {joinError ? <Message>{joinError}</Message> : null}
          </div>

          <footer className="to-foot" data-dock>
            <button
              aria-busy={joining || (validPickedCount > 0 && checkingBot)}
              className="to-btn to-pri to-li"
              disabled={validPickedCount === 0 || joining || !prereqChecksReady}
              onClick={() => void handleJoinSelected()}
              type="button"
            >
              {joining || waitingOnChecks ? <Spinner /> : <BrandLogo kind="slack" />}
              <span>
                {joining
                  ? t.joiningAction
                  : validPickedCount === 0
                    ? t.joinSelectedIdleAction
                    : !prereqChecksReady
                      ? t.checkingAction
                      : t.joinSelectedAction(validPickedCount)}
              </span>
            </button>
            {validPickedCount === 0 ? (
              <a
                className="to-btn to-gh"
                href={openSlackHref}
                rel="noopener noreferrer"
                target="_blank"
              >
                {t.skipChannelsLink}
              </a>
            ) : null}
          </footer>
        </section>
      </Stage>
    );
  }

  // S3: Install to Workspace (has connect_id, not yet installed, not refilling, not 502)
  if (isStageS3) {
    const missingInstallUrl = !data.slack.install_url;
    return (
      <Stage
        {...frame}
        alt={
          <button
            className="to-link"
            onClick={() => {
              clearCredentialDraft();
              setRefilling(true);
            }}
            type="button"
          >
            {t.refill}
          </button>
        }
        lead={createdInSession ? t.step3NewLead : t.step3ResumeLead}
        progress={0.75}
        stage="s3"
        title={t.step3Title}
      >
        <section className="to-panel">
          <div className="to-body">
            <ul className="to-group to-ledger">
              {appId ? (
                <li className="to-row" data-pair>
                  <span>App ID</span>
                  <code>{appId}</code>
                </li>
              ) : null}
              <li className="to-row" data-pair>
                <span>{t.step3AuthLabel}</span>
                <span>
                  {notYetInstalledHint ? t.step3NotYetInstalled : t.step3AuthWaiting}
                </span>
              </li>
            </ul>
            {missingInstallUrl ? <Message>{t.installUrlMissing}</Message> : null}
            {checkError ? <Message>{checkError}</Message> : null}
          </div>
          <footer className="to-foot" data-dock>
            {data.slack.install_url ? (
              <a
                className="to-btn to-pri to-li to-ri"
                href={data.slack.install_url}
                onClick={() => {
                  if (connectKey) pendingInstallReturnKeyRef.current = connectKey;
                  setNotYetInstalledHint(false);
                }}
                rel="noopener noreferrer"
                target="_blank"
              >
                <BrandLogo kind="slack" />
                <span>{t.installAction}</span>
                <Icon name="out" />
              </a>
            ) : (
              <button className="to-btn to-pri to-li" disabled type="button">
                <BrandLogo kind="slack" />
                <span>{t.installAction}</span>
              </button>
            )}
            <button
              aria-busy={checkingBot}
              className="to-btn to-gh"
              disabled={checkingBot}
              onClick={() => void refreshAndRecheck()}
              type="button"
            >
              {checkingBot ? <Spinner /> : null}
              <span>
                {missingInstallUrl ? t.refreshStatus : t.checkInstalledAction}
              </span>
            </button>
          </footer>
        </section>
      </Stage>
    );
  }

  // S2b: Manual 4 credentials (or 502 repair / credentials_incomplete repair)
  const manifestMatchesKey = Boolean(manifestKey && manifestState?.key === manifestKey);
  const manifestLoading =
    isManualSetup && (!manifestMatchesKey || manifestState?.status === "loading");
  const manifestCreateUrl = !manifestMatchesKey
    ? null
    : manifestState?.status === "ready"
      ? manifestState.url
      : manifestState?.status === "fallback"
        ? data.slack.manifest_create_url
        : null;
  const isStageS2b =
    refilling ||
    is502Repair ||
    (!data.slack.connect_id && setupStep === "manual_creds");
  if (isStageS2b) {
    const effectiveVals: SlackCredentialValues = lockedAppId
      ? { ...vals, app_id: lockedAppId }
      : vals;
    const readyToSave = allSlackCredentialsValid(effectiveVals);
    const busy = savingConnect || checkingBot;
    const canUseToken =
      !data.slack.connect_id && !is502Repair && !isRepairingCredentials;
    const canGoBack = isRepairingCredentials || (refilling && data.slack.connect_id);

    return (
      <Stage
        {...frame}
        alt={
          canUseToken || canGoBack ? (
            <button
              className="to-link"
              onClick={() => {
                clearCredentialDraft();
                if (canUseToken) setSetupStep("code");
                else setRefilling(false);
              }}
              type="button"
            >
              {canUseToken
                ? t.switchToTokenLink
                : isRepairingCredentials
                  ? t.backToDiagnosisAction
                  : t.backToInstallAction}
            </button>
          ) : null
        }
        lead={is502Repair ? t.token502Lead : t.step2Body}
        progress={0.5}
        stage="s2b"
        title={is502Repair ? t.token502Title : t.step2Title}
      >
        <section className="to-panel">
          <div className="to-body">
            <div className="to-group to-ledger">
              {!isRepairingCredentials && !is502Repair ? (
                <div className="to-row" data-s="ok">
                  <Icon name="check" />
                  <span>{t.appCreatedSummary}</span>
                  {manifestLoading ? (
                    <button aria-busy="true" className="to-link" disabled type="button">
                      {t.step1Reopen}
                    </button>
                  ) : manifestCreateUrl ? (
                    <a
                      className="to-link"
                      href={manifestCreateUrl}
                      rel="noopener noreferrer"
                      target="_blank"
                    >
                      {t.step1Reopen}
                    </a>
                  ) : null}
                </div>
              ) : null}
              {SLACK_CREDENTIAL_FIELDS.map((field) => {
                const state = validateSlackCredential(
                  field.key,
                  effectiveVals,
                  trimmed
                );
                const value = effectiveVals[field.key];
                const locked = field.key === "app_id" && Boolean(lockedAppId);
                const showState =
                  state.status !== "bad" ||
                  state.immediate ||
                  Boolean(blurred[field.key]) ||
                  value.length > 24;
                const status = showState ? state.status : "";
                const errId = `to-err-${field.key}`;
                return (
                  <label className="to-cred" data-s={status} key={field.key}>
                    <b>{field.label}</b>
                    <input
                      aria-describedby={errId}
                      aria-invalid={status === "bad"}
                      autoCapitalize="off"
                      autoComplete="off"
                      name={field.key}
                      onBlur={() =>
                        value && setBlurred((prev) => ({ ...prev, [field.key]: true }))
                      }
                      onChange={(event) =>
                        handleFieldChange(field.key, event.target.value)
                      }
                      placeholder={
                        field.secret
                          ? t.credSecretExample
                          : t.credExample(field.example)
                      }
                      readOnly={locked}
                      spellCheck={false}
                      type={field.secret ? "password" : "text"}
                      value={value}
                    />
                    <Icon
                      name={locked ? "lock" : status === "bad" ? "alert" : "check"}
                    />
                    <small id={errId}>
                      {showState ? formatCredentialIssue(state.issue, t) : ""}
                    </small>
                  </label>
                );
              })}
            </div>
            {setupError ? <Message>{setupError}</Message> : null}
          </div>
          <footer className="to-foot">
            <button
              aria-busy={busy}
              className="to-btn to-pri to-li"
              disabled={!readyToSave || busy}
              onClick={() => void handleSaveAndInstall()}
              type="button"
            >
              {busy ? <Spinner /> : <BrandLogo kind="slack" />}
              <span>
                {savingConnect
                  ? t.savingAction
                  : checkingBot
                    ? t.checkingAction
                    : t.saveAndInstallAction}
              </span>
            </button>
          </footer>
        </section>
      </Stage>
    );
  }

  // S2a: Manual create app (what Comma prefilled, one button, one way past it)
  if (!data.slack.connect_id && setupStep === "manual_create") {
    return (
      <Stage
        {...frame}
        alt={
          <button
            className="to-link"
            onClick={() => setSetupStep("code")}
            type="button"
          >
            {t.switchToTokenLink}
          </button>
        }
        lead={t.step1Body}
        progress={0.35}
        stage="s2a"
        title={t.step1Title}
      >
        <section className="to-panel">
          <div className="to-body">
            {manifestLoading || manifestCreateUrl ? (
              <ul className="to-group to-ledger">
                {t.step1Prefilled.map((item) => (
                  <li className="to-row" data-s="ok" key={item}>
                    <Icon name="check" />
                    <span>{item}</span>
                    <span className="to-value">{t.step1PrefilledTag}</span>
                  </li>
                ))}
              </ul>
            ) : (
              <Message>{t.step1ManifestUnavailable}</Message>
            )}
          </div>
          <footer className="to-foot" data-dock>
            {manifestLoading ? (
              <button
                aria-busy="true"
                className="to-btn to-pri to-li"
                disabled
                type="button"
              >
                <Spinner />
                <span>{t.step1Open}</span>
              </button>
            ) : manifestCreateUrl ? (
              <a
                className="to-btn to-pri to-li to-ri"
                href={manifestCreateUrl}
                onClick={() => setSetupStep("manual_creds")}
                rel="noopener noreferrer"
                target="_blank"
              >
                <BrandLogo kind="slack" />
                <span>{t.step1Open}</span>
                <Icon name="out" />
              </a>
            ) : null}
            <button
              className="to-btn to-gh"
              onClick={() => setSetupStep("manual_creds")}
              type="button"
            >
              {t.skipCreateAppLink}
            </button>
          </footer>
        </section>
      </Stage>
    );
  }

  // S1a: Name your Slack bot (new default landing, zero developer jargon)
  if (!data.slack.connect_id && setupStep === "name") {
    return (
      <Stage
        {...frame}
        lead={t.nameStepLead}
        progress={0}
        stage="s1a"
        title={t.nameStepTitle}
      >
        <form
          className="to-panel"
          onSubmit={(event) => {
            event.preventDefault();
            setSetupStep("code");
          }}
        >
          <div className="to-body to-id-body">
            <label className="to-id">
              <input
                aria-describedby="to-bot-handle"
                aria-label={t.nameFieldLabel}
                autoComplete="off"
                className="to-id-name"
                enterKeyHint="next"
                id="to-bot-name"
                maxLength={MAX_SLACK_BOT_NAME_LENGTH}
                name="bot_name"
                onChange={(event) => setBotNameInput(event.target.value)}
                placeholder={DEFAULT_SLACK_BOT_NAME}
                ref={selectNameOnDesktop}
                spellCheck={false}
                type="text"
                value={botNameInput}
              />
              <span
                className="to-id-as"
                data-s={botNamePreview.fellBackToDefault ? "fallback" : undefined}
                id="to-bot-handle"
              >
                <em className="to-at">{`@${botNamePreview.handle}`}</em>
                <span>
                  {!botNamePreview.fellBackToDefault
                    ? t.namePreviewHint
                    : /[a-z0-9]/i.test(botNameInput)
                      ? t.namePreviewReserved
                      : t.namePreviewFallback}
                </span>
              </span>
            </label>
          </div>
          <footer className="to-foot" data-dock>
            <button className="to-btn to-pri to-ri" type="submit">
              <span>{t.nameSubmitAction}</span>
              <span className="to-key">
                <Icon name="enter" small />
              </span>
            </button>
          </footer>
        </form>
      </Stage>
    );
  }

  // S1b: Open Slack to generate one-time code, paste to auto-create
  const tokenValid = isValidSlackConfigToken(configToken);
  const tokenEmpty = configToken.length === 0;
  const activeTokenErr =
    rateLimitSeconds > 0
      ? t.tokenError429(rateLimitSeconds)
      : (tokenError ??
        (tokenBlurred && !tokenEmpty && !tokenValid ? t.tokenFormatError : null));
  const showManualCodeSubmit =
    !tokenTimedOut && !creatingFromToken && tokenValid && rateLimitSeconds === 0;
  // One ink button at a time: Slack until it has been opened or a code is in,
  // then whatever finishes the paste.
  const slackIsNext = !slackOpened && !tokenValid;
  const leaveCodeStep = (next: SetupStep) => {
    setTokenError(null);
    setTokenTimedOut(false);
    setSetupStep(next);
  };

  return (
    <Stage
      {...frame}
      alt={
        <>
          <button
            className="to-link"
            disabled={creatingFromToken}
            onClick={() => leaveCodeStep("name")}
            type="button"
          >
            {t.renameBotAction}
          </button>
          <button
            className="to-link"
            onClick={() => leaveCodeStep("manual_create")}
            type="button"
          >
            {t.switchToManualLink}
          </button>
        </>
      }
      lead={t.codeStepLead}
      progress={0.25}
      stage="s1b"
      title={t.codeStepTitle(effectiveBotName)}
    >
      <section className="to-panel">
        <div className="to-body to-ways-body">
          <ol className="to-ways">
            <li className="to-way">
              <BrandLogo kind="slack" />
              <p className="to-way-say">
                <b>{t.codeWhere}</b>
                <small>{t.codeWhich}</small>
              </p>
              <a
                className={`to-btn ${slackIsNext ? "to-pri" : "to-se"} to-ri`}
                href={SLACK_APPS_URL}
                onClick={() => {
                  setSlackOpened(true);
                  // Slack opens in a new tab; the caret waits here for the code.
                  tokenInputRef.current?.focus({ preventScroll: true });
                }}
                rel="noopener noreferrer"
                target="_blank"
              >
                <span>{t.codeOpenSlackAction}</span>
                <Icon name="out" />
              </a>
            </li>
            <li className="to-way">
              <CommaMark />
              <label className="to-label" htmlFor="to-config-token">
                {t.codeFieldLabel}
              </label>
              <div
                className="to-well to-token"
                data-s={activeTokenErr ? "bad" : undefined}
              >
                <input
                  aria-describedby="to-token-err"
                  aria-invalid={Boolean(activeTokenErr)}
                  autoCapitalize="off"
                  autoComplete="off"
                  id="to-config-token"
                  name="config_token"
                  onBlur={() => setTokenBlurred(true)}
                  onChange={(event) => {
                    setConfigToken(event.target.value.trim());
                    setTokenError(null);
                    setTokenTimedOut(false);
                  }}
                  onKeyDown={(event) => {
                    if (event.key === "Enter") {
                      event.preventDefault();
                      void submitConfigToken(configToken);
                    }
                  }}
                  onPaste={(event) => {
                    const pasted = event.clipboardData.getData("text").trim();
                    if (!pasted) return;
                    if (
                      isValidSlackConfigToken(pasted) &&
                      !creatingFromToken &&
                      rateLimitSeconds === 0
                    ) {
                      event.preventDefault();
                      setConfigToken(pasted);
                      setTokenBlurred(false);
                      setTokenError(null);
                      setTokenTimedOut(false);
                      void submitConfigToken(pasted);
                    }
                  }}
                  placeholder="xoxe…"
                  readOnly={creatingFromToken}
                  ref={tokenInputRef}
                  spellCheck={false}
                  type={showConfigToken ? "text" : "password"}
                  value={configToken}
                />
                <button
                  aria-label={showConfigToken ? t.tokenHideAria : t.tokenShowAria}
                  className="to-btn to-gh to-ic"
                  onClick={() => setShowConfigToken((prev) => !prev)}
                  type="button"
                >
                  <Icon name={showConfigToken ? "eye-off" : "eye"} />
                </button>
              </div>
              <div className="to-slot">
                {creatingFromToken ? (
                  <output className="to-msg">
                    <Spinner />
                    <span>{t.codeCreatingAction(effectiveBotName)}</span>
                  </output>
                ) : activeTokenErr ? null : (
                  <p className="to-note">{t.codeNeverStored}</p>
                )}
                <div id="to-token-err" role="alert">
                  {!creatingFromToken && activeTokenErr ? (
                    <div className="to-msg" data-tone="bad">
                      <Icon name="alert" />
                      <span>{activeTokenErr}</span>
                      {tokenTimedOut ? (
                        <a
                          href={SLACK_APPS_URL}
                          rel="noopener noreferrer"
                          target="_blank"
                        >
                          {t.tokenOpenSlackApps}
                        </a>
                      ) : null}
                    </div>
                  ) : null}
                </div>
              </div>
              {tokenTimedOut || showManualCodeSubmit ? (
                <div className="to-way-acts">
                  {tokenTimedOut ? (
                    <>
                      <button
                        className="to-btn to-pri"
                        onClick={() => {
                          setTokenTimedOut(false);
                          setTokenError(null);
                          setSetupStep("manual_creds");
                        }}
                        type="button"
                      >
                        {t.token504AlreadyExists}
                      </button>
                      <button
                        className="to-btn to-se"
                        onClick={() => {
                          setTokenTimedOut(false);
                          setTokenError(null);
                          void submitConfigToken(configToken);
                        }}
                        type="button"
                      >
                        {t.token504Retry}
                      </button>
                    </>
                  ) : (
                    <button
                      aria-busy={creatingFromToken}
                      className="to-btn to-pri"
                      disabled={
                        !tokenValid || creatingFromToken || rateLimitSeconds > 0
                      }
                      onClick={() => void submitConfigToken(configToken)}
                      type="button"
                    >
                      {t.codeSubmitAction}
                    </button>
                  )}
                </div>
              ) : null}
            </li>
          </ol>
        </div>
      </section>
    </Stage>
  );
}
