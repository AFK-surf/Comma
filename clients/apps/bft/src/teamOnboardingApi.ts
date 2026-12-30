import { z } from "zod";

const nullableText = z
  .string()
  .nullable()
  .optional()
  .transform((value) => value ?? null);

const count = z.number().int().nonnegative();
const nullableCount = count
  .nullable()
  .optional()
  .transform((value) => value ?? null);

const nullableBool = z
  .boolean()
  .nullable()
  .optional()
  .transform((value) => value ?? null);

export const teamOnboardingProjectSchema = z.object({
  id: z.string(),
  name: z.string(),
  slug: z.string(),
});

export const teamOnboardingMilestonesSchema = z.object({
  org_and_billing_ready: z.object({
    ready: z.boolean(),
    status: z.string(),
    org_status: nullableText,
    entitlement_mode: nullableText,
    current_credits: z.number().nullable().optional(),
  }),
  default_swarm_ready: z.object({
    ready: z.boolean(),
    status: z.string(),
    project_id: nullableText,
    salix_group_id: nullableText,
    router_ready: nullableBool,
    remote_ready: nullableBool,
  }),
  slack_app_configured: z.object({
    ready: z.boolean(),
    status: z.string(),
    connect_id: nullableText,
    app_id: nullableText,
  }),
  slack_oauth_installed: z.object({
    ready: z.boolean(),
    status: z.string(),
    workspace_name: nullableText,
    missing_scopes: z.array(z.string()).catch([]),
    scope_status: z.string().catch("unknown"),
  }),
  bot_joined_channel: z.object({
    ready: z.boolean(),
    status: z.string(),
    channel_count: nullableCount,
  }),
  tool_or_monoid_connected: z.object({
    ready: z.boolean(),
    status: z.string(),
    optional: z.boolean().catch(true),
    oauth_connected: nullableBool,
    composio_connected: nullableBool,
    monoid_connected: nullableBool,
    monoid_bound: nullableBool,
  }),
  first_activity_seen: z.object({
    ready: z.boolean(),
    status: z.string(),
    slack_activity_seen: nullableBool,
    observed_slack_conversations: nullableCount,
    count_is_lower_bound: nullableBool,
  }),
});

export const teamOnboardingSchema = z.object({
  org: z.object({
    slug: z.string(),
    name: z.string(),
    role: z.string(),
  }),
  project: teamOnboardingProjectSchema.nullable(),
  can_create_project: z.boolean(),
  billing: z.object({
    ready: z.boolean(),
    status: z.string(),
    entitlement_mode: nullableText,
    can_manage: z.boolean(),
    current_credits: z.number().nullable().optional(),
    daily_spend_cap_credits: z.number().nullable().optional(),
    controls_status: nullableText,
  }),
  slack: z.object({
    status: z.string(),
    connected: z.boolean(),
    installed: z.boolean(),
    connect_id: nullableText,
    workspace_name: nullableText,
    bot_name: z.string().nullable().optional(),
    install_url: nullableText,
    manifest_create_url: nullableText,
    missing_scopes: z.array(z.string()).catch([]),
    scope_status: z.string().catch("unknown"),
  }),
  milestones: teamOnboardingMilestonesSchema,
  blocked_stage: nullableText,
  waiting_on: nullableText,
  next_action: nullableText,
});

export const ensureTeamSwarmSchema = z.object({
  project: teamOnboardingProjectSchema,
  created: z.boolean(),
});

export const slackPublicChannelSchema = z.object({
  id: z.string(),
  name: z.string(),
  is_member: z.boolean().catch(false),
  num_members: count.catch(0),
  is_ext_shared: nullableBool,
});

export const slackPublicChannelsSchema = z.object({
  connect_id: z.string(),
  channels: z.array(slackPublicChannelSchema),
  truncated: z.boolean().catch(false),
});

export const slackJoinChannelResultSchema = z.object({
  channel_id: z.string(),
  ok: z.boolean(),
  name: nullableText,
  is_ext_shared: nullableBool,
  triage_enabled: nullableBool,
  triage_skipped_reason: nullableText,
  error: nullableText,
});

export const slackJoinChannelsSchema = z.object({
  connect_id: z.string(),
  triage_enabled: nullableBool,
  results: z.array(slackJoinChannelResultSchema),
});

export const slackFromConfigTokenSchema = z.object({
  connect: z.record(z.string(), z.unknown()),
  oauth_url: z.string(),
  notice: z.string().catch(""),
});

const SLACK_CONFIG_TOKEN_PATTERN = /^\s*xoxe(?:\.xoxp)?-\S+\s*$/;
const MAX_SLACK_CONFIG_TOKEN_BYTES = 4096;

export const DEFAULT_SLACK_BOT_NAME = "Comma";
export const MAX_SLACK_BOT_NAME_LENGTH = 35;

// Mirrors systems/apps/salix_im/lib/salix_im/provider_http.ex @slack_reserved_bot_handles.
const SLACK_RESERVED_BOT_HANDLES = new Set([
  "all",
  "archive",
  "archived",
  "archives",
  "channel",
  "channels",
  "create",
  "delete",
  "deleted-channel",
  "edit",
  "everyone",
  "general",
  "group",
  "groups",
  "here",
  "ja",
  "me",
  "ms",
  "slack",
  "slackbot",
  "today",
  "you",
]);

export interface SlackBotNamePreview {
  appName: string;
  displayName: string;
  handle: string;
  fellBackToDefault: boolean;
}

export function previewSlackBotName(rawName: string): SlackBotNamePreview {
  const trimmed = rawName.trim().slice(0, MAX_SLACK_BOT_NAME_LENGTH);
  const appName = trimmed || DEFAULT_SLACK_BOT_NAME;

  const cleaned = /^[A-Za-z0-9._ -]{1,80}$/.test(appName)
    ? appName
    : appName
        .replace(/[^A-Za-z0-9._ -]+/g, " ")
        .trim()
        .split(/\s+/)
        .filter(Boolean)
        .join(" ")
        .slice(0, 80)
        .replace(/^[._ -]+|[._ -]+$/g, "");

  const candidateHandle = cleaned
    .toLowerCase()
    .replace(/[^a-z0-9._-]/g, "")
    .slice(0, 21);

  const isUsable =
    /[A-Za-z0-9]/.test(cleaned) && !SLACK_RESERVED_BOT_HANDLES.has(candidateHandle);

  const displayName = isUsable ? cleaned : DEFAULT_SLACK_BOT_NAME;
  const handle = isUsable ? candidateHandle : "comma";
  const fellBackToDefault = Boolean(trimmed) && !isUsable;

  return { appName, displayName, handle, fellBackToDefault };
}

export function isValidSlackConfigToken(value: string): boolean {
  if (new TextEncoder().encode(value).length > MAX_SLACK_CONFIG_TOKEN_BYTES) {
    return false;
  }
  if (!SLACK_CONFIG_TOKEN_PATTERN.test(value)) {
    return false;
  }
  const trimmed = value.trim();
  for (let i = 0; i < trimmed.length; i += 1) {
    const code = trimmed.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) {
      return false;
    }
  }
  return true;
}

export type BftTeamOnboarding = z.infer<typeof teamOnboardingSchema>;
export type BftEnsureTeamSwarm = z.infer<typeof ensureTeamSwarmSchema>;
export type BftSlackPublicChannel = z.infer<typeof slackPublicChannelSchema>;
export type BftSlackPublicChannels = z.infer<typeof slackPublicChannelsSchema>;
export type BftSlackJoinChannelResult = z.infer<typeof slackJoinChannelResultSchema>;
export type BftSlackJoinChannels = z.infer<typeof slackJoinChannelsSchema>;
export type BftSlackFromConfigToken = z.infer<typeof slackFromConfigTokenSchema>;
