import { messages } from "@comma/i18n";
import { Effect, FiberHandle, SubscriptionRef } from "effect";
import { AdminApi, AdminApiError, type ModelControlCommand } from "./adminApi";
import { AdminBrowser } from "./adminBrowser";
import { makeConfirmation, makeFailures, type ConfirmationChange } from "./adminModel";
import { makeFreeRouterEditor } from "./FreeRouterModelsModel";
import { makePlanPoliciesModel } from "./HostedModelsModel";
import type {
  Catalog,
  PackageMultiplier,
  PlatformDefaults,
  Provider,
  Providers,
  Resolution,
} from "./modelControlSchemas";

const fieldLabels = new Map<string, () => string>([
  ["text", messages.admin_models_slot_text],
  ["image", messages.admin_models_slot_image],
  ["video", messages.admin_models_slot_video],
  ["audio", messages.admin_models_slot_audio],
  ["voice", messages.admin_models_slot_voice],
  ["router", messages.admin_models_slot_router],
  ["worker", messages.admin_models_slot_worker],
  ["summary", messages.admin_models_slot_summary],
  ["media", messages.admin_models_slot_media],
  ["llm", messages.admin_models_slot_llm],
  ["input", messages.admin_models_slot_input],
  ["output", messages.admin_models_slot_output],
  ["enabled", messages.admin_models_slot_enabled],
]);
export function modelFieldLabel(field: string) {
  return fieldLabels.get(field)?.() ?? field;
}

export const modelTabs = [
  "Providers",
  "Models & Pricing",
  "Plans",
  "Platform Defaults",
] as const;
export type ModelTab = (typeof modelTabs)[number];
type Resource<A> = { readonly data?: A; readonly error?: string };

export const makeModelsProvidersModel = Effect.gen(function* () {
  const api = yield* AdminApi;
  const browser = yield* AdminBrowser;
  const failures = yield* makeFailures;
  const confirmation = yield* makeConfirmation;
  const hosted = yield* makePlanPoliciesModel(true);
  const free = yield* makeFreeRouterEditor(true);
  const href = new URL(yield* browser.href);
  const previous = href.searchParams.get("section");
  const initialTab =
    href.searchParams.get("model_tab") === "defaults" || previous === "free-models"
      ? "Platform Defaults"
      : previous === "hosted-models"
        ? "Plans"
        : "Providers";
  const tab = yield* SubscriptionRef.make<ModelTab>(initialTab);
  const providers = yield* SubscriptionRef.make<Resource<Providers>>({});
  const catalog = yield* SubscriptionRef.make<Resource<Catalog>>({});
  const packages = yield* SubscriptionRef.make<Resource<readonly PackageMultiplier[]>>(
    {}
  );
  const defaults = yield* SubscriptionRef.make<Resource<PlatformDefaults>>({});
  const profile = yield* SubscriptionRef.make<Resource<Provider>>({});
  const preview = yield* SubscriptionRef.make<Resource<Resolution>>({});
  const profileRead = yield* FiberHandle.make();
  const previewRead = yield* FiberHandle.make();
  const mainRead = yield* FiberHandle.make();
  const catalogRead = yield* FiberHandle.make();

  const load = <A, E>(
    ref: SubscriptionRef.SubscriptionRef<Resource<A>>,
    request: Effect.Effect<A, E>
  ) =>
    SubscriptionRef.set(ref, {}).pipe(
      Effect.andThen(request),
      Effect.matchEffect({
        onSuccess: (data) => SubscriptionRef.set(ref, { data }),
        onFailure: (error) =>
          failures
            .read(error, messages.admin_models_load_error())
            .pipe(
              Effect.flatMap((message) =>
                message ? SubscriptionRef.set(ref, { error: message }) : Effect.void
              )
            ),
      })
    );
  const loadCatalog = FiberHandle.run(
    catalogRead,
    load(catalog, api.getModelCatalog)
  ).pipe(Effect.asVoid);
  const loadTab = (value: ModelTab) => {
    switch (value) {
      case "Providers":
        return load(providers, api.listProviderProfiles);
      case "Models & Pricing":
        return loadCatalog;
      case "Plans":
        return load(
          packages,
          api.listPackageMultipliers.pipe(Effect.map(({ data }) => data))
        );
      case "Platform Defaults":
        return load(defaults, api.getPlatformDefaults);
    }
  };

  let hostedOpened = false;
  const select = (value: ModelTab) =>
    Effect.gen(function* () {
      yield* SubscriptionRef.set(tab, value);
      if (value === "Plans" && !hostedOpened) {
        hostedOpened = true;
        yield* hosted.reload;
      }
      yield* FiberHandle.run(mainRead, loadTab(value));
    });
  yield* select(initialTab);

  const review = (
    command: ModelControlCommand,
    title: string,
    target: string,
    changes: readonly ConfirmationChange[],
    onSaved: () => void,
    explanation?: string
  ) => {
    let code: string;
    let refresh = Effect.void;
    switch (command.kind) {
      case "provider-create":
        code = "create-provider:platform";
        refresh = loadTab("Providers");
        break;
      case "provider-update":
      case "provider-delete":
        code = `${command.kind === "provider-update" ? "update" : "delete"}-provider:${command.id}`;
        refresh = loadTab("Providers");
        break;
      case "defaults":
        code = "update-platform-defaults:platform";
        refresh = loadTab("Platform Defaults");
        break;
      case "multiplier":
        code = `update-package-multipliers:${command.row.package_code}:${command.row.version}`;
        refresh = loadTab("Plans");
        break;
      case "purchasable":
        code = `update-package-purchasable:${command.row.package_code}:${command.row.version}`;
        break;
    }
    return confirmation.open({
      title,
      ...(explanation ? { explanation } : {}),
      typed: target,
      changes,
      destructive: command.kind === "provider-delete",
      keyPrefix: code,
      run: (idempotencyKey, reason) => {
        const metadata = { confirmation: code, idempotencyKey, reason };
        const write =
          command.kind === "purchasable"
            ? api.writePackagePurchasable(command, metadata).pipe(
                Effect.flatMap((saved) =>
                  SubscriptionRef.update(packages, (current) => {
                    if (!current.data) return current;
                    return {
                      ...current,
                      data: current.data.map((row) =>
                        row.package_code === saved.package_code &&
                        row.version === saved.version
                          ? {
                              ...row,
                              stripe_synced: saved.stripe_synced,
                              provider_price_id: saved.provider_price_id,
                              purchasable: saved.purchasable,
                              purchasable_editable: saved.purchasable_editable,
                            }
                          : row
                      ),
                    };
                  })
                )
              )
            : api.writeModelControl(command, metadata).pipe(Effect.asVoid);
        return write.pipe(
          Effect.catch((error) => {
            if (
              error instanceof AdminApiError &&
              error.status === 409 &&
              error.code === "model_in_use"
            ) {
              return Effect.fail(messages.admin_models_in_use());
            }
            if (command.kind === "purchasable" && error instanceof AdminApiError) {
              if (error.status === 422 && error.code === "provider_price_not_synced") {
                return Effect.fail(messages.admin_models_stripe_unsynced());
              }
              if (error.status === 409 && error.code === "admin_command_in_progress") {
                return Effect.fail(messages.admin_models_sale_in_progress());
              }
              if (
                (error.status === 504 &&
                  error.code === "stripe_price_update_timed_out") ||
                (error.status === 503 && error.code === "stripe_price_update_uncertain")
              ) {
                return Effect.fail(messages.admin_models_sale_retry_or_refresh());
              }
              if (
                error.status === 503 &&
                error.code === "stripe_price_reconciliation_required"
              ) {
                return Effect.fail(
                  messages.admin_models_sale_reconciliation_required()
                );
              }
              if (
                error.status === 503 &&
                (error.code === "stripe_not_configured" ||
                  error.code === "stripe_price_update_failed")
              ) {
                return Effect.fail(messages.admin_models_stripe_unavailable());
              }
            }
            return failures.command(error).pipe(Effect.flatMap(Effect.fail));
          }),
          Effect.andThen(Effect.sync(onSaved)),
          Effect.andThen(refresh)
        );
      },
    });
  };

  return {
    tab,
    providers,
    catalog,
    packages,
    defaults,
    profile,
    preview,
    select,
    confirmation,
    hosted,
    free,
    review,
    loadCatalog,
    openProfile: (id: string) =>
      FiberHandle.run(profileRead, load(profile, api.getProviderProfile(id))).pipe(
        Effect.asVoid
      ),
    clearPreview: FiberHandle.clear(previewRead).pipe(
      Effect.andThen(SubscriptionRef.set(preview, {}))
    ),
    resolve: (plan: string, model: string) =>
      FiberHandle.run(previewRead, load(preview, api.resolveModel(plan, model))).pipe(
        Effect.asVoid
      ),
  };
});

export type ModelsProvidersModel = Effect.Success<typeof makeModelsProvidersModel>;
