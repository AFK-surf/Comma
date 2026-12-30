import { Schema as S } from "effect";
import { FreeRouterPolicy } from "./adminSchemas";

const text = S.String;
const optionalText = S.optional(S.NullOr(text));
const dictionary = S.Record(text, S.Unknown);
const multipliers = S.Record(text, text);
const connection = S.Struct({
  endpoint: S.optional(text),
  protocol: S.optional(text),
  auth_scheme: S.optional(text),
});
const provider = {
  id: text,
  version: text,
  name: optionalText,
  source: text,
  key_hint: optionalText,
  disabled: S.Boolean,
  priority: S.Finite,
  disabled_models: S.Array(text),
  connection,
  route_overrides: S.optional(S.NullOr(dictionary)),
};
const ProviderSummary = S.Struct({
  ...provider,
  served_models: S.optional(S.Array(S.Unknown)),
  offered_models: S.optional(S.Array(S.Struct({ id: text, name: optionalText }))),
});
export const Provider = S.Struct({
  ...provider,
  models: S.optional(S.NullOr(S.Array(text))),
});
export type Provider = typeof Provider.Type;
export const Providers = S.Struct({
  profiles: S.Array(ProviderSummary),
  truncated: S.Boolean,
});
export type Providers = typeof Providers.Type;
export const DeletedProvider = S.Struct({ id: text, deleted: S.Literal(true) });

const price = S.Struct({
  component: text,
  provider: text,
  meter_unit: text,
  usd_micros_per_unit: text,
});
const route = S.Struct({
  profile_id: text,
  profile_name: optionalText,
  source: text,
  priority: S.Finite,
  request_model: optionalText,
  protocol: optionalText,
  state: S.Literals(["serving", "profile_disabled", "model_disabled"]),
  route_override: S.optional(S.NullOr(dictionary)),
});
const Model = S.Struct({
  logical_model_id: text,
  name: optionalText,
  vendor: optionalText,
  family: optionalText,
  input: S.optional(S.Array(text)),
  output: S.optional(S.Array(text)),
  prices: S.Array(price),
  routes: S.Array(route),
});
export type CatalogModel = typeof Model.Type;
export const Catalog = S.Struct({ data: S.Array(Model), truncated: S.Boolean });
export type Catalog = typeof Catalog.Type;

export const PackageMultiplier = S.Struct({
  package_code: text,
  version: text,
  kind: text,
  editable: S.Boolean,
  default_multiplier: text,
  baseline_credit_multipliers: multipliers,
  credit_multipliers_override: S.NullOr(multipliers),
  effective_credit_multipliers: multipliers,
  override_revision: S.Finite,
  override_updated_at: optionalText,
  override_updated_by_command_id: optionalText,
  surface: optionalText,
  package_name: optionalText,
  billing_period: optionalText,
  amount_minor: S.optional(S.NullOr(S.Finite)),
  currency: optionalText,
  grant_credits: S.optional(S.NullOr(S.Finite)),
  stripe_synced: S.optional(S.Boolean),
  provider_price_id: optionalText,
  purchasable: S.optional(S.Boolean),
  purchasable_editable: S.optional(S.Boolean),
});
export type PackageMultiplier = typeof PackageMultiplier.Type;
export const PackageMultipliers = S.Struct({ data: S.Array(PackageMultiplier) });

const pin = S.Struct({
  profile_id: text,
  model: text,
  fallback_model: optionalText,
  protocol: optionalText,
  reasoning_effort: optionalText,
  context_tokens: S.optional(S.NullOr(S.Finite)),
  max_tokens: S.optional(S.NullOr(S.Finite)),
  images: S.optional(S.NullOr(S.Boolean)),
});
export const PlatformDefaults = S.Struct({
  name: optionalText,
  tiers: S.Record(text, S.NullOr(pin)),
  routing: S.optional(S.NullOr(dictionary)),
  media_defaults: S.Struct({
    image: optionalText,
    video: optionalText,
    "3d": optionalText,
    voice: optionalText,
    audio: S.optional(S.NullOr(pin)),
  }),
  free_router_models: FreeRouterPolicy,
});
export type PlatformDefaults = typeof PlatformDefaults.Type;

export const Resolution = S.Struct({
  plan_code: text,
  logical_model_id: text,
  allowed: S.Boolean,
  admitted: S.Boolean,
  credit_multiplier: text,
  prices: S.Array(price),
  provider_chain: S.Array(
    S.Struct({
      key_id: text,
      source: text,
      protocol: text,
      provider: text,
      sku: text,
      request_model: text,
    })
  ),
});
export type Resolution = typeof Resolution.Type;
