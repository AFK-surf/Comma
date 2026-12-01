// The org model policy as an owner or admin edits it on Settings › Team Workspace › Permissions, before it is saved
// with `teamAdmin.updateModels`. It follows the server's rules (`BridgeForTeams.TeamWorkspaceAdminGeneral`): an empty
// allowed list allows every model, and while the list is not empty each default must be one of its choices, compared
// whole (model, effort and pay-per-use). A stored choice is sent back as the server gave it, even one the catalog does
// not name.
import type {
  CatalogModel,
  TeamAdminModelOption,
  TeamAdminModelPolicy,
} from "@comma/core-client";

export interface ModelPolicyDraft {
  /** Every platform model is allowed (`allowed_models: []`). */
  all: boolean;
  /** The allowed choices while `all` is off, in their order. Kept while `all` is on, for turning it off again. */
  allowed: TeamAdminModelOption[];
  router: TeamAdminModelOption | null;
  task: TeamAdminModelOption | null;
}

/** A choice's identity: the server's key, or the choice itself where it gave none. */
export function optionKey(option: TeamAdminModelOption): string {
  return option.key ?? JSON.stringify(option.choice);
}

/** The catalog model a choice names, if it names one. */
export function choiceModel(option: TeamAdminModelOption): string | undefined {
  const choice = option.choice as { kind?: unknown; model?: unknown } | null;
  return choice?.kind === "catalog" && typeof choice.model === "string"
    ? choice.model
    : undefined;
}

/** Whether pay-per-use API keys may serve the choice. */
export function allowsPaid(option: TeamAdminModelOption): boolean {
  return (option.choice as { allow_paid?: unknown } | null)?.allow_paid === true;
}

/**
 * The plain choice of a catalog model, as `BridgeForTeams.Models` stores it (`catalog:<model>`, `+paid` when
 * pay-per-use API keys may serve it).
 */
export function catalogChoice(
  model: Pick<CatalogModel, "id" | "name">,
  allowPaid = false
): TeamAdminModelOption {
  return {
    key: `catalog:${model.id}${allowPaid ? "+paid" : ""}`,
    label: model.name,
    choice: { kind: "catalog", model: model.id, allow_paid: allowPaid },
  };
}

/** The same choice with pay-per-use on or off; any other part of it (an effort) stays. */
export function withPaid(
  option: TeamAdminModelOption,
  allowPaid: boolean
): TeamAdminModelOption {
  const choice = {
    ...(option.choice as Record<string, unknown>),
    allow_paid: allowPaid,
  };
  const key = option.key
    ? allowPaid
      ? option.key.includes("+paid")
        ? option.key
        : option.key.replace(/(#.*)?$/, (profile) => `+paid${profile}`)
      : option.key.replace("+paid", "")
    : null;
  return { ...option, key, choice };
}

export function draftOf(policy: TeamAdminModelPolicy): ModelPolicyDraft {
  return {
    all: policy.allowed_models.length === 0,
    allowed: policy.allowed_models,
    router: policy.default_router_model,
    task: policy.default_task_model,
  };
}

const sameOption = (a: TeamAdminModelOption | null, b: TeamAdminModelOption | null) =>
  (a === null ? null : optionKey(a)) === (b === null ? null : optionKey(b));

/** The allowed list the draft saves: none for every model. */
const savedAllowed = (draft: ModelPolicyDraft) => (draft.all ? [] : draft.allowed);

function sameAllowed(a: TeamAdminModelOption[], b: TeamAdminModelOption[]): boolean {
  if (a.length !== b.length) return false;
  const keys = new Set(a.map(optionKey));
  return b.every((option) => keys.has(optionKey(option)));
}

/** The fields that differ from the stored policy, as `teamAdmin.updateModels` takes them; null when none does. */
export function policyChanges(
  policy: TeamAdminModelPolicy,
  draft: ModelPolicyDraft
): {
  allowedModels?: unknown[];
  defaultRouterModel?: unknown;
  defaultTaskModel?: unknown;
} | null {
  const changes: {
    allowedModels?: unknown[];
    defaultRouterModel?: unknown;
    defaultTaskModel?: unknown;
  } = {};
  const allowed = savedAllowed(draft);
  if (!sameAllowed(policy.allowed_models, allowed))
    changes.allowedModels = allowed.map((option) => option.choice);
  if (!sameOption(policy.default_router_model, draft.router))
    changes.defaultRouterModel = draft.router?.choice ?? null;
  if (!sameOption(policy.default_task_model, draft.task))
    changes.defaultTaskModel = draft.task?.choice ?? null;
  return Object.keys(changes).length > 0 ? changes : null;
}

/**
 * What keeps the draft from being saved, as the server would refuse it: a list that allows nothing, and each default
 * that is not one of the allowed choices.
 */
export function policyProblems(draft: ModelPolicyDraft): {
  emptyList: boolean;
  router: boolean;
  task: boolean;
} {
  const allowed = new Set(savedAllowed(draft).map(optionKey));
  const outside = (option: TeamAdminModelOption | null) =>
    option !== null && allowed.size > 0 && !allowed.has(optionKey(option));
  return {
    emptyList: !draft.all && draft.allowed.length === 0,
    router: outside(draft.router),
    task: outside(draft.task),
  };
}

/**
 * Pay-per-use turned on or off for an allowed choice. A default that was that choice follows it, so the change
 * does not leave a default outside the list.
 */
export function togglePaid(
  draft: ModelPolicyDraft,
  option: TeamAdminModelOption,
  allowPaid: boolean
): ModelPolicyDraft {
  const key = optionKey(option);
  const next = withPaid(option, allowPaid);
  const nextKey = optionKey(next);
  const follow = (current: TeamAdminModelOption | null) =>
    current && optionKey(current) === key ? next : current;
  return {
    ...draft,
    // The other choice of the same model may already be listed: it is kept once.
    allowed: draft.allowed
      .map((entry) => (optionKey(entry) === key ? next : entry))
      .filter(
        (entry, index, list) =>
          optionKey(entry) !== nextKey ||
          list.findIndex((other) => optionKey(other) === nextKey) === index
      ),
    router: follow(draft.router),
    task: follow(draft.task),
  };
}

/**
 * Turning "only chosen models" on with nothing chosen yet starts the list with the defaults, so they stay allowed.
 */
export function chooseScope(draft: ModelPolicyDraft, all: boolean): ModelPolicyDraft {
  if (all || draft.allowed.length > 0) return { ...draft, all };
  const seeds = [draft.router, draft.task].filter(
    (option): option is TeamAdminModelOption => option !== null
  );
  return {
    ...draft,
    all,
    allowed: seeds.filter(
      (option, index) =>
        seeds.findIndex((other) => optionKey(other) === optionKey(option)) === index
    ),
  };
}
