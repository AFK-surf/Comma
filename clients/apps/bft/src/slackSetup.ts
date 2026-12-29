import type { BftSlackCredentials } from "./api";

export type SlackCredentialKey =
  | "app_id"
  | "client_id"
  | "client_secret"
  | "signing_secret";

export interface SlackCredentialFieldSpec {
  key: SlackCredentialKey;
  label: string;
  example: string;
  secret?: true;
  pattern: RegExp;
}

/**
 * Shared Slack App credential field specs (App ID, Client ID, Client Secret,
 * Signing Secret) reused across SwarmConnectionsPage and TeamOnboardingPage.
 */
export const SLACK_CREDENTIAL_FIELDS: readonly SlackCredentialFieldSpec[] = [
  {
    key: "app_id",
    label: "App ID",
    example: "A08K2M4QX7T",
    pattern: /^A[A-Z0-9]{8,13}$/,
  },
  {
    key: "client_id",
    label: "Client ID",
    example: "7031946258.9184403172655",
    pattern: /^\d{8,16}\.\d{8,16}$/,
  },
  {
    key: "client_secret",
    label: "Client Secret",
    example: "4e1b7c90d2a85f36c1e70b94a8d3f512",
    secret: true,
    pattern: /^[0-9a-f]{32}$/i,
  },
  {
    key: "signing_secret",
    label: "Signing Secret",
    example: "b86f02d7e95a413c8d0f7a21c4e69b35",
    secret: true,
    pattern: /^[0-9a-f]{32}$/i,
  },
] as const;

export type SlackCredentialValues = Record<SlackCredentialKey, string>;

export const EMPTY_SLACK_CREDENTIAL_VALUES: SlackCredentialValues = {
  app_id: "",
  client_id: "",
  client_secret: "",
  signing_secret: "",
};

export type SlackCredentialIssue =
  | { kind: "none" }
  | { kind: "trimmed" }
  | { kind: "duplicate_secret" }
  | { kind: "swapped"; matchedLabel: string }
  | { kind: "format"; field: SlackCredentialKey };

export interface SlackCredentialValidation {
  status: "" | "ok" | "bad";
  immediate?: boolean;
  issue: SlackCredentialIssue;
}

/** Strips accidental whitespace copied from Slack Basic Information. */
export function normalizeSlackCredentialInput(raw: string): {
  value: string;
  trimmed: boolean;
} {
  const value = raw.replace(/\s+/g, "");
  return { value, trimmed: value.length > 0 && value !== raw };
}

export function validateSlackCredential(
  key: SlackCredentialKey,
  values: SlackCredentialValues,
  trimmed: Partial<Record<SlackCredentialKey, boolean>> = {}
): SlackCredentialValidation {
  const spec = SLACK_CREDENTIAL_FIELDS.find((item) => item.key === key);
  const value = values[key] ?? "";
  if (!spec || !value) return { status: "", issue: { kind: "none" } };

  if (spec.pattern.test(value)) {
    if (key === "signing_secret" && value === values.client_secret) {
      return {
        status: "bad",
        immediate: true,
        issue: { kind: "duplicate_secret" },
      };
    }
    return {
      status: "ok",
      issue: trimmed[key] ? { kind: "trimmed" } : { kind: "none" },
    };
  }

  const wrongField = SLACK_CREDENTIAL_FIELDS.find(
    (item) => item.key !== key && !item.secret && item.pattern.test(value)
  );
  if (wrongField) {
    return {
      status: "bad",
      immediate: true,
      issue: { kind: "swapped", matchedLabel: wrongField.label },
    };
  }

  return {
    status: "bad",
    immediate: false,
    issue: { kind: "format", field: key },
  };
}

export function allSlackCredentialsValid(values: SlackCredentialValues): boolean {
  return SLACK_CREDENTIAL_FIELDS.every(
    (field) => validateSlackCredential(field.key, values).status === "ok"
  );
}

export function buildSlackCredentialsDraft(
  appName: string,
  values: SlackCredentialValues
): BftSlackCredentials {
  return {
    app_name: appName.trim() || "Comma",
    app_id: normalizeSlackCredentialInput(values.app_id).value,
    client_id: normalizeSlackCredentialInput(values.client_id).value,
    client_secret: normalizeSlackCredentialInput(values.client_secret).value,
    signing_secret: normalizeSlackCredentialInput(values.signing_secret).value,
  };
}
