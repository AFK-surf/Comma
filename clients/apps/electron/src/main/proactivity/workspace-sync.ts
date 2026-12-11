// Which workspace lanes F, T and R work in, whether the server's Proactivity flag is on for the account, and whether T
// and R may (REQ-ARCH-02): the client core's active workspace (its id and kind), its workspace list's
// `proactivityEnabled`, and its owner's automatic messages switch. Proactivity is made late in Main's start (after the
// session settles), so what the core says before it exists is kept and applied when it attaches.

/** Lane F's service as this sees it (`ProactivityService`). */
export interface WorkspaceLane {
  setAuthorization(identity: {
    sessionId: string | undefined;
    workspaceId: string | undefined;
  }): void;
  /** The server's Proactivity flag for the account: off, nothing of the lane runs. */
  setFeatureEnabled(enabled: boolean): void | Promise<void>;
}

/** Lanes T and R's service as this sees it (`ProactiveProposalsService`). */
export interface WorkspaceProposals extends WorkspaceLane {
  setEligibility(next: {
    soleMemberPersonal: boolean;
    automaticMessages: boolean;
  }): void;
}

export interface ProactivityWorkspaceSyncDeps {
  /** The signed-in session's id, or undefined. */
  sessionId: () => string | undefined;
  /**
   * Watches the owner's automatic messages for a workspace (the core's `proactive` topic): calls `onValue` with each
   * value; the returned function stops it.
   */
  watchAutomatic: (
    workspaceId: string,
    onValue: (value: unknown) => void
  ) => (() => void) | undefined;
}

/** A personal workspace: its kind, or none from an older server that omits it there. */
export function isPersonalWorkspaceKind(kind: string | undefined) {
  return kind === undefined || kind === "standard";
}

export class ProactivityWorkspaceSync {
  readonly #deps: ProactivityWorkspaceSyncDeps;
  #workspace: { id: string | undefined; kind: string | undefined } = {
    id: undefined,
    kind: undefined,
  };
  /** The server's flag, as the core's latest workspace list said (off until it says so). */
  #featureEnabled = false;
  #lane: WorkspaceLane | undefined;
  #proposals: WorkspaceProposals | undefined;
  /**
   * What the automatic messages watch is for (the session and workspace: its answers are for them alone), and its
   * stop. A new session or workspace starts another; until it answers, T and R are off.
   */
  #watched:
    | { sessionId: string | undefined; id: string | undefined; personal: boolean }
    | undefined;
  #stopWatch: (() => void) | undefined;

  constructor(deps: ProactivityWorkspaceSyncDeps) {
    this.#deps = deps;
  }

  /** The client core names its active workspace (or none). */
  workspaceChanged(workspace: { id: string | undefined; kind: string | undefined }) {
    this.#workspace = { ...workspace };
    this.sync();
  }

  /** The core's workspace list says whether the server's flag is on for the account. */
  featureChanged(enabled: boolean) {
    this.#featureEnabled = enabled;
    this.#applyFeature();
  }

  /** Proactivity exists now: it takes the latest workspace and flag at once. */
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

  /**
   * The session changed (its id, when the caller has it already): the same workspace under it, none while signed
   * out (a new authorization epoch when either differs).
   */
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
