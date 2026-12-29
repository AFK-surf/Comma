import { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import { route, type Method } from "./api.ts";
import type { Ctx } from "./ctx.ts";

const recordSchema = z.object({
  key_id: z.string().min(1),
  name: z.string(),
  prefix: z.string(),
  kind: z.literal("api"),
  status: z.enum(["active", "disabled"]),
  created_by: z.string(),
  created_at: z.number().int().nullable(),
  updated_at: z.number().int().nullable(),
  expires_at: z.number().int().nullable(),
  last_used_at: z.number().int().nullable(),
  base_url: z.string().min(1),
});

export type WorkspaceApiKey = z.output<typeof recordSchema>;
export type CreatedWorkspaceApiKey = WorkspaceApiKey & { key: string };
export type WorkspaceApiKeyDraft = { name: string } & (
  | { expires_at?: string | number; expires_in_days?: never }
  | { expires_at?: never; expires_in_days: 30 | 90 | 365 }
);

const createSchema = recordSchema.extend({ key: z.string().min(1) });
const listSchema = z.array(recordSchema);
const deleteSchema = z.object({ deleted: z.literal(true) });
const workspaceParams = z.object({ workspace: z.string().min(1) });
const createParams = workspaceParams.extend({
  name: z
    .string()
    .trim()
    .min(1)
    .refine((name) => {
      const graphemes = new Intl.Segmenter().segment(name);
      return Array.from(graphemes).length <= 80;
    }),
  expires_at: z.union([z.string().min(1), z.number().int()]).optional(),
  expires_in_days: z.literal([30, 90, 365]).optional(),
});
const deleteParams = workspaceParams.extend({ keyId: z.string().min(1) });

const keysPath = (workspace: string) =>
  route`/v1/comma/workspaces/${workspace}/api-keys`;

export function registerWorkspaceApiKeys(ctx: Ctx): void {
  const request = <S extends z.ZodType>(
    method: Method,
    path: string,
    schema: S,
    body?: unknown
  ) =>
    ctx.session
      .account()
      .pipe(
        Effect.flatMap((account) =>
          ctx.api.request(account, method, path, schema, body)
        )
      );

  const listWorkspaceApiKeys = (params: unknown) => {
    const { workspace } = parseParams(workspaceParams, params);
    return request("GET", keysPath(workspace), listSchema);
  };

  const createWorkspaceApiKey = (params: unknown) => {
    const {
      workspace,
      name,
      expires_at: absolute,
      expires_in_days: days,
    } = parseParams(createParams, params);
    if (absolute !== undefined && days !== undefined)
      return Effect.fail(CoreError.invalid("Supply one expiration option"));
    const now = Math.floor(ctx.now() / 1000);
    const expires_at = days === undefined ? absolute : now + days * 86_400;
    const instant =
      typeof expires_at === "string" ? Date.parse(expires_at) / 1000 : expires_at;
    if (instant !== undefined && !(instant > now))
      return Effect.fail(
        new CoreError("invalid_expiry", "Expiration must be in the future")
      );
    return request(
      "POST",
      keysPath(workspace),
      createSchema,
      expires_at === undefined ? { name } : { name, expires_at }
    );
  };

  const deleteWorkspaceApiKey = (params: unknown) => {
    const { workspace, keyId } = parseParams(deleteParams, params);
    return request(
      "DELETE",
      route`/v1/comma/workspaces/${workspace}/api-keys/${keyId}`,
      deleteSchema
    );
  };

  ctx.kernel.calls({
    "workspaceApiKeys.list": { run: listWorkspaceApiKeys },
    "workspaceApiKeys.create": { doing: true, run: createWorkspaceApiKey },
    "workspaceApiKeys.delete": { doing: true, run: deleteWorkspaceApiKey },
  });
}

function parseParams<S extends z.ZodType>(schema: S, params: unknown): z.output<S> {
  const parsed = schema.safeParse(params);
  if (!parsed.success) throw CoreError.invalid("Invalid API key parameters");
  return parsed.data;
}
