// Hosted model policies: which platform-hosted models each plan, and each Organization override, may run
// (docs/billing-models.md#hosted-model-allowance). An editor holds one policy row: its saved policy and
// revision, the draft, and the server's preview of the draft (the catalog models it names, whether a platform
// key serves each, and the price rows of each key's billing provider and SKU). A save writes the row at the
// revision the editor read.
import { Effect, Exit, FiberHandle, Scope, SubscriptionRef } from "effect";
import {
  AdminApi,
  type AdminCommandMetadata,
  type HostedModelCatalogItem,
  type HostedModelFamilyRef,
  type HostedModelPolicy,
  type HostedModelPolicyRow,
  type HostedModelPreview,
  type HostedModelsOrganization,
  type HostedModelsOverview,
} from "./adminApi";
import {
  AdminShellLinks,
  makeConfirmation,
  makeFailures,
  type Confirmation,
  type Failures,
} from "./adminModel";
import { messages } from "@comma/i18n";

/** The hosted model policies the Plans tab edits, in page order. */
export const hostedModelPlanKeys = [
  "package:comma_personal",
  "class:team_workspace",
  "class:personal_free",
  "package:comma_plus",
  "package:comma_pro",
  "package:comma_ultra",
  "class:cft",
] as const;

export type HostedModelPlanKey = (typeof hostedModelPlanKeys)[number];

// The server uses all models for these plans when no policy row exists.
const plansWithUnrestrictedDefault = new Set<HostedModelPlanKey>([
  "package:comma_plus",
  "package:comma_pro",
  "package:comma_ultra",
]);

export const hostedModelPlanLabel = (key: string): string => {
  switch (key) {
    case "package:comma_personal":
      return messages.admin_hosted_plan_personal();
    case "class:team_workspace":
      return messages.admin_hosted_plan_team();
    case "class:personal_free":
      return messages.admin_hosted_plan_free();
    case "package:comma_plus":
      return "Plus";
    case "package:comma_pro":
      return "Pro";
    case "package:comma_ultra":
      return "Ultra";
    case "class:cft":
      return "CFT";
    default:
      return key;
  }
};

/** The server's confirmation for a plan row write. */
export const hostedModelPlanConfirmation = (key: string) =>
  `update-hosted-models:${key}`;

const unrestricted: HostedModelPolicy = { mode: "unrestricted" };

export interface HostedPolicyEditorState {
  readonly catalog: ReadonlyArray<HostedModelCatalogItem>;
  readonly draft: HostedModelPolicy;
  readonly missingRowPolicy: HostedModelPolicy | null;
  readonly preset: HostedModelPolicy;
  readonly preview: HostedModelPreview | undefined;
  readonly previewError: string | undefined;
  /** The catalog search. */
  readonly query: string;
  readonly revision: number | null;
  readonly saved: HostedModelPolicy | null;
}

export interface HostedPolicyEditor {
  readonly state: SubscriptionRef.SubscriptionRef<HostedPolicyEditorState>;
  readonly setMode: (mode: HostedModelPolicy["mode"]) => Effect.Effect<void>;
  readonly toggleModel: (id: string) => Effect.Effect<void>;
  readonly toggleFamily: (family: HostedModelFamilyRef) => Effect.Effect<void>;
  readonly setDefault: (id: string) => Effect.Effect<void>;
  readonly applyPreset: Effect.Effect<void>;
  readonly setQuery: (query: string) => Effect.Effect<void>;
  readonly discard: Effect.Effect<void>;
  readonly ensurePreview: Effect.Effect<void>;
  /** Takes a newly saved row as the saved state. */
  readonly saved: (row: HostedModelPolicyRow) => Effect.Effect<void>;
}

/** Whether the draft differs from the saved policy or the plan's default. */
export function hostedPolicyChanged(state: HostedPolicyEditorState) {
  return (
    JSON.stringify(state.draft) !==
    JSON.stringify(state.saved ?? state.missingRowPolicy)
  );
}

/** Whether the server's preview of the draft has no save error. */
export function hostedPolicySavable(state: HostedPolicyEditorState) {
  if (state.draft.mode === "unrestricted") return true;
  return state.preview !== undefined && state.preview.errors.length === 0;
}

/** A one-line summary of a policy, for reviews and the Organization card. */
export function hostedPolicySummary(
  policy: HostedModelPolicy | null | undefined
): string {
  if (!policy) return messages.admin_hosted_no_row();
  if (policy.mode === "unrestricted") return messages.admin_hosted_unrestricted();
  const names = [
    ...policy.models,
    ...policy.families.map((family) => `${family.vendor}/${family.family}`),
  ];
  return messages.admin_hosted_allowlist_summary({
    count: String(names.length),
    default_model: policy.default_model,
  });
}

/** The catalog models of a family, for the review before it is added. */
export function hostedFamilyModels(
  catalog: ReadonlyArray<HostedModelCatalogItem>,
  family: HostedModelFamilyRef
) {
  return catalog.filter(
    (model) => model.vendor === family.vendor && model.family === family.family
  );
}

/** The distinct `(vendor, family)` pairs of the catalog that match the search. */
export function hostedFamilies(state: HostedPolicyEditorState) {
  const seen = new Map<string, HostedModelFamilyRef>();
  for (const model of hostedCatalogMatches(state, Number.POSITIVE_INFINITY)) {
    if (!model.vendor || !model.family) continue;
    const key = `${model.vendor}/${model.family}`;
    if (!seen.has(key)) seen.set(key, { family: model.family, vendor: model.vendor });
  }
  return [...seen.values()].slice(0, 20);
}

/** The catalog models that match the search, platform-served first. */
export function hostedCatalogMatches(state: HostedPolicyEditorState, limit = 40) {
  const query = state.query.trim().toLowerCase();
  if (!query) return [];
  return state.catalog
    .filter((model) =>
      [model.id, model.name, model.vendor, model.family].some((value) =>
        value?.toLowerCase().includes(query)
      )
    )
    .toSorted((a, b) => Number(b.platform_served) - Number(a.platform_served))
    .slice(0, limit);
}

const allowlist = (policy: HostedModelPolicy) =>
  policy.mode === "allowlist"
    ? policy
    : { mode: "allowlist" as const, models: [], families: [], default_model: "" };

const sameFamily = (a: HostedModelFamilyRef, b: HostedModelFamilyRef) =>
  a.vendor === b.vendor && a.family === b.family;

/** Makes an editor of one policy row; its preview follows every draft change. */
export const makeHostedPolicyEditor = (input: {
  readonly catalog: ReadonlyArray<HostedModelCatalogItem>;
  readonly deferPreview?: boolean;
  /** The draft to start from when it differs from the saved policy. */
  readonly draft?: HostedModelPolicy;
  readonly missingRowPolicy?: HostedModelPolicy;
  readonly preset: HostedModelPolicy;
  readonly revision: number | null;
  readonly saved: HostedModelPolicy | null;
}): Effect.Effect<
  HostedPolicyEditor,
  never,
  AdminApi | AdminShellLinks | Scope.Scope
> =>
  Effect.gen(function* () {
    const api = yield* AdminApi;
    const failures = yield* makeFailures;
    const missingRowPolicy = input.missingRowPolicy ?? null;
    const state = yield* SubscriptionRef.make<HostedPolicyEditorState>({
      catalog: input.catalog,
      draft: input.draft ?? input.saved ?? missingRowPolicy ?? unrestricted,
      missingRowPolicy,
      preset: input.preset,
      preview: undefined,
      previewError: undefined,
      query: "",
      revision: input.revision,
      saved: input.saved,
    });
    const previewing = yield* FiberHandle.make();

    const refreshPreview = Effect.gen(function* () {
      const { draft } = yield* SubscriptionRef.get(state);
      yield* SubscriptionRef.update(state, (current) => ({
        ...current,
        preview: undefined,
        previewError: undefined,
      }));
      if (draft.mode === "unrestricted") return;
      yield* api.previewHostedModels(draft).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            failures.read(error, messages.admin_hosted_preview_error()).pipe(
              Effect.flatMap((message) =>
                SubscriptionRef.update(state, (current) => ({
                  ...current,
                  previewError: message,
                }))
              )
            ),
          onSuccess: (preview) =>
            SubscriptionRef.update(state, (current) =>
              JSON.stringify(current.draft) === JSON.stringify(draft)
                ? { ...current, preview }
                : current
            ),
        })
      );
    });

    const edit = (
      change: (
        draft: HostedModelPolicy,
        saved: HostedModelPolicy | null
      ) => HostedModelPolicy
    ) =>
      SubscriptionRef.update(state, (current) => ({
        ...current,
        draft: change(current.draft, current.saved),
      })).pipe(
        Effect.andThen(FiberHandle.run(previewing, refreshPreview)),
        Effect.asVoid
      );

    const ensurePreview = Effect.gen(function* () {
      const { draft, preview } = yield* SubscriptionRef.get(state);
      if (draft.mode === "allowlist" && preview === undefined) {
        yield* FiberHandle.run(previewing, refreshPreview, { onlyIfMissing: true });
      }
    });
    if (!input.deferPreview) yield* ensurePreview;

    const editor: HostedPolicyEditor = {
      state,
      setMode: (mode) =>
        edit((draft) =>
          mode === "unrestricted"
            ? unrestricted
            : draft.mode === "allowlist"
              ? draft
              : input.preset
        ),
      toggleModel: (id) =>
        edit((draft) => {
          const policy = allowlist(draft);
          const models = policy.models.includes(id)
            ? policy.models.filter((model) => model !== id)
            : [...policy.models, id];
          return {
            ...policy,
            models,
            default_model: policy.default_model || id,
          };
        }),
      toggleFamily: (family) =>
        edit((draft) => {
          const policy = allowlist(draft);
          const families = policy.families.some((entry) => sameFamily(entry, family))
            ? policy.families.filter((entry) => !sameFamily(entry, family))
            : [...policy.families, family];
          return { ...policy, families };
        }),
      setDefault: (id) => edit((draft) => ({ ...allowlist(draft), default_model: id })),
      applyPreset: edit(() => input.preset),
      setQuery: (query) =>
        SubscriptionRef.update(state, (current) => ({ ...current, query })),
      // One write of the saved policy, then its preview.
      discard: edit((_draft, saved) => saved ?? missingRowPolicy ?? unrestricted),
      ensurePreview,
      saved: (row) =>
        SubscriptionRef.update(state, (current) => ({
          ...current,
          draft: row.policy ?? missingRowPolicy ?? unrestricted,
          revision: row.revision,
          saved: row.policy,
        })),
    };
    return editor;
  });

/** Opens the review of an editor's draft and saves it through `write` on confirmation. */
export const reviewHostedPolicy = (options: {
  readonly confirmation: Confirmation;
  readonly editor: HostedPolicyEditor;
  readonly failures: Failures;
  readonly keyPrefix: string;
  readonly label: string;
  readonly onSaved: (row: HostedModelPolicyRow) => Effect.Effect<void>;
  readonly typed: string;
  readonly write: (
    policy: HostedModelPolicy,
    expectedRevision: number | null,
    metadata: Pick<AdminCommandMetadata, "idempotencyKey" | "reason">
  ) => Effect.Effect<HostedModelPolicyRow, unknown>;
}) =>
  Effect.gen(function* () {
    const current = yield* SubscriptionRef.get(options.editor.state);
    if (!hostedPolicyChanged(current) || !hostedPolicySavable(current)) return;
    const { draft, missingRowPolicy, revision, saved } = current;
    yield* options.confirmation.open({
      changes: [
        {
          label: options.label,
          before: hostedPolicySummary(saved ?? missingRowPolicy),
          after: hostedPolicySummary(draft),
        },
      ],
      explanation: messages.admin_hosted_explanation(),
      keyPrefix: options.keyPrefix,
      run: (key, reason) =>
        Effect.gen(function* () {
          const row = yield* options
            .write(draft, revision, { idempotencyKey: key, reason })
            .pipe(
              Effect.catch((error) =>
                options.failures
                  .command(error)
                  .pipe(Effect.flatMap((message) => Effect.fail(message)))
              )
            );
          yield* options.editor.saved(row);
          yield* options.onSaved(row);
        }),
      title: messages.admin_hosted_save_title({ name: options.label }),
      typed: options.typed,
    });
  });

export interface HostedModelsState {
  readonly error: string | undefined;
  readonly notice: string | undefined;
  readonly overview: HostedModelsOverview | undefined;
  readonly selected: HostedModelPlanKey;
}

export interface HostedModelsModel {
  readonly state: SubscriptionRef.SubscriptionRef<HostedModelsState>;
  readonly editors: SubscriptionRef.SubscriptionRef<
    Partial<Record<HostedModelPlanKey, HostedPolicyEditor>>
  >;
  readonly confirmation: Confirmation;
  readonly reload: Effect.Effect<void>;
  readonly select: (key: HostedModelPlanKey) => Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly review: Effect.Effect<void>;
}

export const makeHostedModelsModel = makePlanPoliciesModel();

export function makePlanPoliciesModel(defer = false) {
  return Effect.gen(function* () {
    const api = yield* AdminApi;
    const failures = yield* makeFailures;
    const confirmation = yield* makeConfirmation;
    const scope = yield* Effect.scope;
    const services = yield* Effect.context<AdminApi | AdminShellLinks>();
    const state = yield* SubscriptionRef.make<HostedModelsState>({
      error: undefined,
      notice: undefined,
      overview: undefined,
      selected: hostedModelPlanKeys[0],
    });
    const editors = yield* SubscriptionRef.make<
      Partial<Record<HostedModelPlanKey, HostedPolicyEditor>>
    >({});
    const loading = yield* FiberHandle.make();
    let editorScope: Scope.Closeable | undefined;

    const update = (change: (current: HostedModelsState) => HostedModelsState) =>
      SubscriptionRef.update(state, change);

    const previewSelected = Effect.gen(function* () {
      const { selected } = yield* SubscriptionRef.get(state);
      const editor = (yield* SubscriptionRef.get(editors))[selected];
      if (editor) yield* editor.ensurePreview;
    });

    const load = Effect.gen(function* () {
      yield* update((current) => ({
        ...current,
        error: undefined,
        overview: undefined,
      }));
      yield* api.getHostedModels.pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            failures
              .read(error, messages.admin_hosted_load_error())
              .pipe(
                Effect.flatMap((message) =>
                  message
                    ? update((current) => ({ ...current, error: message }))
                    : Effect.void
                )
              ),
          onSuccess: (overview) =>
            Effect.gen(function* () {
              // The editors of an earlier load stop their previews with their Scope.
              if (editorScope) yield* Scope.close(editorScope, Exit.void);
              const child = yield* Scope.fork(scope);
              editorScope = child;
              const next: Partial<Record<HostedModelPlanKey, HostedPolicyEditor>> = {};
              for (const key of hostedModelPlanKeys) {
                const row = overview.policies.find((policy) => policy.key === key);
                next[key] = yield* makeHostedPolicyEditor({
                  catalog: overview.catalog,
                  deferPreview: true,
                  ...(plansWithUnrestrictedDefault.has(key)
                    ? { missingRowPolicy: unrestricted }
                    : {}),
                  preset: overview.preset,
                  revision: row?.revision ?? null,
                  saved: row?.policy ?? null,
                }).pipe(Scope.provide(child), Effect.provideContext(services));
              }
              yield* SubscriptionRef.set(editors, next);
              yield* update((current) => ({ ...current, overview }));
              yield* previewSelected;
            }),
        })
      );
    });
    const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
    if (!defer) yield* reload;

    const model: HostedModelsModel = {
      state,
      editors,
      confirmation,
      reload,
      select: (selected) =>
        update((current) => ({ ...current, selected })).pipe(
          Effect.andThen(previewSelected)
        ),
      dismissNotice: update((current) => ({ ...current, notice: undefined })),
      review: Effect.gen(function* () {
        const { selected } = yield* SubscriptionRef.get(state);
        const editor = (yield* SubscriptionRef.get(editors))[selected];
        if (!editor) return;
        yield* reviewHostedPolicy({
          confirmation,
          editor,
          failures,
          keyPrefix: "hosted-models",
          label: hostedModelPlanLabel(selected),
          onSaved: () =>
            update((current) => ({
              ...current,
              notice: messages.admin_hosted_saved(),
            })),
          typed: selected,
          write: (policy, expectedRevision, metadata) =>
            api.updateHostedModels(selected, {
              ...metadata,
              confirmation: hostedModelPlanConfirmation(selected),
              expectedRevision,
              policy,
            }),
        });
      }),
    };
    return model;
  });
}

// ── An Organization's override ─────────────────────────────────────────────────────────────────────────────

export type OrganizationHostedModelsView =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | { readonly status: "ready"; readonly organization: HostedModelsOrganization };

export interface OrganizationHostedModelsState {
  /** The override being edited; undefined while none is. */
  readonly editor: HostedPolicyEditor | undefined;
  readonly notice:
    | { readonly message: string; readonly tone: "error" | "success" }
    | undefined;
  readonly view: OrganizationHostedModelsView;
}

export interface OrganizationHostedModelsModel {
  readonly state: SubscriptionRef.SubscriptionRef<OrganizationHostedModelsState>;
  readonly confirmation: Confirmation;
  readonly reload: Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  /** Opens the override editor, from the override, else the policy in effect. */
  readonly edit: Effect.Effect<void>;
  readonly cancelEdit: Effect.Effect<void>;
  readonly review: Effect.Effect<void>;
  /** Reviews removing the override: the Organization uses its class row again. */
  readonly reviewRemove: Effect.Effect<void>;
}

export const organizationHostedModelsConfirmation = (orgId: string) =>
  `update-org-hosted-models:${orgId}`;
export const organizationHostedModelsRemoveConfirmation = (orgId: string) =>
  `delete-org-hosted-models:${orgId}`;

export const makeOrganizationHostedModelsModel = (orgId: string) =>
  Effect.gen(function* () {
    const api = yield* AdminApi;
    const failures = yield* makeFailures;
    const confirmation = yield* makeConfirmation;
    const scope = yield* Effect.scope;
    const services = yield* Effect.context<AdminApi | AdminShellLinks>();
    const state = yield* SubscriptionRef.make<OrganizationHostedModelsState>({
      editor: undefined,
      notice: undefined,
      view: { status: "loading" },
    });
    const loading = yield* FiberHandle.make();
    let editorScope: Scope.Closeable | undefined;

    const update = (
      change: (current: OrganizationHostedModelsState) => OrganizationHostedModelsState
    ) => SubscriptionRef.update(state, change);

    const closeEditor = Effect.gen(function* () {
      const open = editorScope;
      editorScope = undefined;
      yield* update((current) => ({ ...current, editor: undefined }));
      if (open) yield* Scope.close(open, Exit.void);
    });

    const load = Effect.gen(function* () {
      yield* update((current) => ({ ...current, view: { status: "loading" } }));
      yield* api.getOrganizationHostedModels(orgId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            failures.read(error, messages.admin_hosted_load_error()).pipe(
              Effect.flatMap((message) =>
                update((current) => ({
                  ...current,
                  view: {
                    status: "error",
                    message: message ?? messages.admin_hosted_load_error(),
                  },
                }))
              )
            ),
          onSuccess: (organization) =>
            update((current) => ({
              ...current,
              view: { status: "ready", organization },
            })),
        })
      );
    });
    const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
    yield* reload;

    const ready = Effect.map(SubscriptionRef.get(state), (current) =>
      current.view.status === "ready" ? current.view.organization : undefined
    );

    const finished = (message: string) =>
      closeEditor.pipe(
        Effect.andThen(
          update((current) => ({ ...current, notice: { message, tone: "success" } }))
        ),
        Effect.andThen(reload)
      );

    const model: OrganizationHostedModelsModel = {
      state,
      confirmation,
      reload,
      dismissNotice: update((current) => ({ ...current, notice: undefined })),
      edit: Effect.gen(function* () {
        const organization = yield* ready;
        if (!organization) return;
        yield* closeEditor;
        const overview = yield* api.getHostedModels.pipe(
          Effect.catch((error) =>
            failures.read(error, messages.admin_hosted_load_error()).pipe(
              Effect.flatMap((message) =>
                update((current) => ({
                  ...current,
                  notice: {
                    message: message ?? messages.admin_hosted_load_error(),
                    tone: "error",
                  },
                }))
              ),
              Effect.as(undefined)
            )
          )
        );
        if (!overview) return;
        const child = yield* Scope.fork(scope);
        editorScope = child;
        const override = organization.override;
        // A new override starts from the policy the Organization runs now, as
        // an allowlist; the editor previews that one draft.
        const start = organization.effective.policy;
        const editor = yield* makeHostedPolicyEditor({
          catalog: overview.catalog,
          preset: overview.preset,
          revision: override?.revision ?? null,
          saved: override?.policy ?? null,
          ...(override
            ? {}
            : { draft: start?.mode === "allowlist" ? start : overview.preset }),
        }).pipe(Scope.provide(child), Effect.provideContext(services));
        yield* update((current) => ({ ...current, editor }));
      }),
      cancelEdit: closeEditor,
      review: Effect.gen(function* () {
        const { editor } = yield* SubscriptionRef.get(state);
        if (!editor) return;
        yield* reviewHostedPolicy({
          confirmation,
          editor,
          failures,
          keyPrefix: "org-hosted-models",
          label: messages.admin_hosted_org_override(),
          onSaved: () => finished(messages.admin_hosted_saved()),
          typed: orgId,
          write: (policy, expectedRevision, metadata) =>
            api.updateOrganizationHostedModels(orgId, {
              ...metadata,
              confirmation: organizationHostedModelsConfirmation(orgId),
              expectedRevision,
              policy,
            }),
        });
      }),
      reviewRemove: Effect.gen(function* () {
        const organization = yield* ready;
        const override = organization?.override;
        if (!organization || !override?.revision) return;
        const revision = override.revision;
        yield* confirmation.open({
          changes: [
            {
              label: messages.admin_hosted_org_override(),
              before: hostedPolicySummary(override.policy),
              after: hostedPolicySummary(organization.default.policy),
            },
          ],
          destructive: true,
          explanation: messages.admin_hosted_remove_explanation(),
          keyPrefix: "org-hosted-models-remove",
          run: (key, reason) =>
            api
              .deleteOrganizationHostedModels(orgId, revision, {
                confirmation: organizationHostedModelsRemoveConfirmation(orgId),
                idempotencyKey: key,
                reason,
              })
              .pipe(
                Effect.catch((error) =>
                  failures
                    .command(error)
                    .pipe(Effect.flatMap((message) => Effect.fail(message)))
                ),
                Effect.andThen(finished(messages.admin_hosted_removed()))
              ),
          title: messages.admin_hosted_remove_title(),
          typed: orgId,
        });
      }),
    };
    return model;
  });
