// Sole-owner personal IM settings and immutable send audit log calls:
//   - GET  /v1/comma/groups/:group_id/personal-im/settings
//   - PUT  /v1/comma/groups/:group_id/personal-im/settings
//   - GET  /v1/comma/groups/:group_id/personal-im/audits
import { lazySchema } from "@comma/chat-contract";
import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  PersonalImSendAudit,
  PersonalImSettings,
  PersonalImTrustedTarget,
} from "./contract.ts";
import type { Ctx } from "./ctx.ts";

const settingsPath = (group: string) =>
  route`/v1/comma/groups/${group}/personal-im/settings`;
const trustedTargetsPath = (
  group: string,
  provider: string,
  targetType: string,
  targetId: string
) => {
  const qs = new URLSearchParams({
    provider,
    target_type: targetType,
    target_id: targetId,
  });
  return `${route`/v1/comma/groups/${group}/personal-im/trusted-targets`}?${qs.toString()}`;
};
const auditsPath = (group: string, limit?: number) => {
  const base = route`/v1/comma/groups/${group}/personal-im/audits`;
  if (typeof limit === "number" && Number.isInteger(limit) && limit > 0) {
    return `${base}?limit=${Math.min(limit, 200)}`;
  }
  return base;
};

const providerSchema = lazySchema(() => z.enum(["feishu", "lark", "slack"]));
const targetTypeSchema = lazySchema(() => z.enum(["chat_id", "open_id"]));
const localeSchema = lazySchema(() => z.enum(["zh_Hans", "en"]));

const trustedTargetSchema = lazySchema(() =>
  z
    .object({
      provider: providerSchema,
      target_type: targetTypeSchema,
      target_id: z.string().min(1).max(256),
      label: z.string().max(256).default(""),
      added_at: z.string().max(128).optional().default(""),
    })
    .strip()
);

const settingsResponseSchema = lazySchema(() =>
  z.object({
    data: z
      .object({
        attribution_suffix_enabled: z.boolean(),
        org_attribution_suffix_forced: z.boolean().default(false),
        org_policy_unavailable: z.boolean().default(false),
        effective_attribution_suffix: z.boolean().optional(),
        attribution_locale: localeSchema.default("zh_Hans"),
        trusted_targets: z.array(trustedTargetSchema).max(50).default([]),
      })
      .strip(),
  })
);

const auditRowSchema = lazySchema(() =>
  z
    .object({
      id: z.string().min(1).max(256),
      provider: providerSchema,
      sender_open_id: z.string().max(256).nullish(),
      target_type: targetTypeSchema,
      target_id: z.string().min(1).max(256),
      reply_to_message_id: z.string().max(256).nullish(),
      content_sha256: z.string().max(128),
      attribution_applied: z.boolean(),
      approval_mode: z.string().max(64),
      request_id: z.string().max(256).nullish(),
      status: z.string().max(64),
      provider_message_id: z.string().max(256).nullish(),
      error_code: z.string().max(256).nullish(),
      inserted_at: z.string().max(128),
    })
    .strip()
);

const auditsResponseSchema = lazySchema(() =>
  z.object({
    data: z.array(auditRowSchema).max(200),
  })
);

function decodeTrustedTarget(
  raw: z.infer<typeof trustedTargetSchema>
): PersonalImTrustedTarget {
  return {
    provider: raw.provider,
    targetType: raw.target_type,
    targetId: raw.target_id,
    label: raw.label,
    addedAt: raw.added_at,
  };
}

function decodeSettings(
  raw: z.infer<typeof settingsResponseSchema>["data"]
): PersonalImSettings {
  return {
    attributionSuffixEnabled: raw.attribution_suffix_enabled,
    orgAttributionSuffixForced: raw.org_attribution_suffix_forced,
    orgPolicyUnavailable: raw.org_policy_unavailable,
    effectiveAttributionSuffix:
      raw.effective_attribution_suffix ??
      (raw.org_attribution_suffix_forced || raw.attribution_suffix_enabled),
    attributionLocale: raw.attribution_locale,
    trustedTargets: raw.trusted_targets.map(decodeTrustedTarget),
  };
}

function decodeAudit(raw: z.infer<typeof auditRowSchema>): PersonalImSendAudit {
  return {
    id: raw.id,
    provider: raw.provider,
    senderOpenId: raw.sender_open_id ?? null,
    targetType: raw.target_type,
    targetId: raw.target_id,
    replyToMessageId: raw.reply_to_message_id ?? null,
    contentSha256: raw.content_sha256,
    attributionApplied: raw.attribution_applied,
    approvalMode: raw.approval_mode,
    requestId: raw.request_id ?? null,
    status: raw.status,
    providerMessageId: raw.provider_message_id ?? null,
    errorCode: raw.error_code ?? null,
    insertedAt: raw.inserted_at,
  };
}

function groupParam(raw: unknown): string {
  const group = (raw as { group?: unknown } | null)?.group;
  if (typeof group !== "string" || group.trim() === "" || group.length > 512) {
    throw CoreError.invalid("group is required");
  }
  return group.trim();
}

export function registerPersonalIm(ctx: Ctx): void {
  ctx.kernel.calls({
    "personalIm.getSettings": {
      run: (p) => {
        const group = groupParam(p);
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(account, "GET", settingsPath(group), settingsResponseSchema)
          ),
          Effect.map((res) => decodeSettings(res.data))
        );
      },
    },
    "personalIm.updateSettings": {
      doing: true,
      run: (p) => {
        const group = groupParam(p);
        const body = (p ?? {}) as {
          attributionSuffixEnabled?: unknown;
          attributionLocale?: unknown;
          trustedTargets?: unknown;
        };
        const payload: Record<string, unknown> = {};
        if (body.attributionSuffixEnabled !== undefined) {
          if (typeof body.attributionSuffixEnabled !== "boolean") {
            throw CoreError.invalid("attributionSuffixEnabled must be a boolean");
          }
          payload.attribution_suffix_enabled = body.attributionSuffixEnabled;
        }
        if (body.attributionLocale !== undefined) {
          if (body.attributionLocale !== "zh_Hans" && body.attributionLocale !== "en") {
            throw CoreError.invalid("attributionLocale must be zh_Hans or en");
          }
          payload.attribution_locale = body.attributionLocale;
        }
        if (body.trustedTargets !== undefined) {
          if (!Array.isArray(body.trustedTargets)) {
            throw CoreError.invalid("trustedTargets must be an array");
          }
          payload.trusted_targets = (
            body.trustedTargets as PersonalImTrustedTarget[]
          ).map((target) => ({
            provider: target.provider,
            target_type: target.targetType,
            target_id: target.targetId,
            label: target.label,
            ...(target.addedAt ? { added_at: target.addedAt } : {}),
          }));
        }
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "PUT",
              settingsPath(group),
              settingsResponseSchema,
              payload
            )
          ),
          Effect.map((res) => decodeSettings(res.data))
        );
      },
    },
    "personalIm.removeTrustedTarget": {
      doing: true,
      run: (p) => {
        const group = groupParam(p);
        const body = (p ?? {}) as {
          provider?: unknown;
          targetType?: unknown;
          targetId?: unknown;
        };
        if (
          body.provider !== "feishu" &&
          body.provider !== "lark" &&
          body.provider !== "slack"
        ) {
          throw CoreError.invalid("provider must be feishu, lark, or slack");
        }
        if (body.targetType !== "chat_id" && body.targetType !== "open_id") {
          throw CoreError.invalid("targetType must be chat_id or open_id");
        }
        if (
          typeof body.targetId !== "string" ||
          body.targetId.trim() === "" ||
          body.targetId.length > 256
        ) {
          throw CoreError.invalid("targetId is required");
        }
        const provider = body.provider;
        const targetType = body.targetType;
        const targetId = body.targetId.trim();
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "DELETE",
              trustedTargetsPath(group, provider, targetType, targetId),
              settingsResponseSchema
            )
          ),
          Effect.map((res) => decodeSettings(res.data))
        );
      },
    },
    "personalIm.listAudits": {
      run: (p) => {
        const group = groupParam(p);
        const rawLimit = (p as { limit?: unknown } | null)?.limit;
        const limit =
          typeof rawLimit === "number" && Number.isInteger(rawLimit) && rawLimit > 0
            ? rawLimit
            : undefined;
        return ctx.session.account().pipe(
          Effect.flatMap((account) =>
            ctx.api.request(
              account,
              "GET",
              auditsPath(group, limit),
              auditsResponseSchema
            )
          ),
          Effect.map((res) => res.data.map(decodeAudit))
        );
      },
    },
  });
}
