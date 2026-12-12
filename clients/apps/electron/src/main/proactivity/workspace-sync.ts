// Bind eligibility to the current identity generation so a stale workspace list cannot authorize another user.

export interface WorkspaceLane {
  setAuthorization(identity: {
    sessionId: string | undefined;
    workspaceId: string | undefined;
  }): void;
  setFeatureEnabled(enabled: boolean): void | Promise<void>;
}

export interface WorkspaceProposals extends WorkspaceLane {
  setEligibility(next: {
    soleMemberPersonal: boolean;
    automaticMessages: boolean;
  }): void;
}

export interface ProactivityWorkspaceSyncDeps {
  sessionId: () => string | undefined;
  watchAutomatic: (
    workspaceId: string,
    onValue: (value: unknown) => void
  ) => (() => void) | undefined;
}

export function isPersonalWorkspaceKind(kind: string | undefined) {
  return kind === undefined || kind === "standard";
}

export class ProactivityWorkspaceSync {
  readonly #deps: ProactivityWorkspaceSyncDeps;
  #workspace: { id: string | undefined; kind: string | undefined } = {
    id: undefined,
    kind: undefined,
  };
  #featureEnabled = false;
  #lane: WorkspaceLane | undefined;
  #proposals: WorkspaceProposals | undefined;
  #watched:
    | { sessionId: string | undefined; id: string | undefined; personal: boolean }
    | undefined;
  #stopWatch: (() => void) | undefined;

  constructor(deps: ProactivityWorkspaceSyncDeps) {
    this.#deps = deps;
  }

  workspaceChanged(workspace: { id: string | undefined; kind: string | undefined }) {
    this.#workspace = { ...workspace };
    this.sync();
  }

  featureChanged(enabled: boolean) {
    this.#featureEnabled = enabled;
    this.#applyFeature();
  }

  attach(targets: {
    lane?: WorkspaceLane | undefined;
    proposals?: WorkspaceProposals | undefined;
  }) {
    this.#lane = targets.lane;
    this.#proposals = targets.proposals;
    this.#watched = undefined;
    this.sync();
    this.#applyFeature();
  }

  #applyFeature() {
    const enabled = this.#featureEnabled;
    void Promise.resolve(this.#lane?.setFeatureEnabled(enabled)).catch(() => undefined);
    void Promise.resolve(this.#proposals?.setFeatureEnabled(enabled)).catch(
      () => undefined
    );
  }

  sync(sessionId: string | undefined = this.#deps.sessionId()) {
    const workspaceId = sessionId ? this.#workspace.id : undefined;
    const identity = { sessionId, workspaceId };
    this.#lane?.setAuthorization(identity);
    const proposals = this.#proposals;
    if (!proposals) return;
    proposals.setAuthorization(identity);
    const personal = isPersonalWorkspaceKind(this.#workspace.kind);
    const watched = this.#watched;
    if (
      watched &&
      watched.sessionId === sessionId &&
      watched.id === workspaceId &&
      watched.personal === personal
    )
      return;
    const watch = { sessionId, id: workspaceId, personal };
    this.#watched = watch;
    this.#stopWatch?.();
    this.#stopWatch = undefined;
    // Off until the owner's switch is read for this session and workspace.
    proposals.setEligibility({
      soleMemberPersonal: personal,
      automaticMessages: false,
    });
    if (!workspaceId || !personal) return;
    this.#stopWatch = this.#deps.watchAutomatic(workspaceId, (value) => {
      if (this.#watched !== watch || this.#proposals !== proposals) return;
      const answer = value as { kind?: unknown; enabled?: unknown } | null;
      proposals.setEligibility({
        soleMemberPersonal: true,
        automaticMessages: answer?.kind === "ready" && answer.enabled === true,
      });
    });
  }

  close() {
    this.#stopWatch?.();
    this.#stopWatch = undefined;
  }
}
