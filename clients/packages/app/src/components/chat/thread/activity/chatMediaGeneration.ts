import { createContext, useCallback, useMemo, useState } from "react";
import {
  attachmentMediaKindOf,
  conversationMessageTurnKey,
  type ChatActivity,
  type ChatMediaKind,
  type ChatMessage,
  type ChatParticipantStatus,
} from "@comma/core/chat";

/**
 * When the chat shows an image, a video or a sound being made, and which
 * message's one takes the placeholder's place.
 *
 * Each kind is followed by itself: an image and a video made at once have a
 * placeholder each, and a video that arrives ends the video's alone. Nothing
 * here knows how a kind looks (`mediaStage.ts`).
 *
 * A run starts with the first live generator of its kind and ends once every
 * generator has delivered, or the turn settles without. While no run is on, an
 * update costs a few comparisons; while one is, it reads only the messages that
 * came after it started.
 */
export const CHAT_MEDIA_KINDS: readonly ChatMediaKind[] = ["image", "video", "audio"];

const KIND_BY_TOOL: ReadonlyMap<string, ChatMediaKind> = new Map([
  ["image.generate", "image"],
  ["video.generate", "video"],
  ["audio.generate", "audio"],
]);

/** What the tool makes, if it makes media. */
export function generatedMediaKindOf(
  toolName: string | undefined
): ChatMediaKind | undefined {
  return toolName === undefined ? undefined : KIND_BY_TOOL.get(toolName);
}

/** The keys of those who make each kind now. A kind nobody makes is absent. */
export type MediaGenerators = Partial<Record<ChatMediaKind, readonly string[]>>;

/** Nobody makes anything: the one such value, so an idle chat is told at once. */
export const NO_GENERATORS: MediaGenerators = {};
const NO_KEYS: readonly string[] = [];
const NONE: ReadonlySet<string> = new Set();

/** The generator the chat's own activity names, which says no participant. */
export const UNNAMED_GENERATOR_KEY = "__primary__";

/**
 * Who makes media in this conversation now: every participant that says so,
 * else the chat's own activity or status. A Loop's wake is not the chat's work.
 */
export function activeMediaGenerators(
  activity: ChatActivity | undefined,
  participantStatus: ChatParticipantStatus | undefined,
  participantStatuses: readonly ChatParticipantStatus[] | undefined
): MediaGenerators {
  let found: Partial<Record<ChatMediaKind, string[]>> | undefined;
  for (const participant of participantStatuses ?? []) {
    if (participant.state !== "active" || participant.loopWake === true) continue;
    const kind = generatedMediaKindOf(participant.toolName);
    if (!kind) continue;
    const keys = ((found ??= {})[kind] ??= []);
    const key = participant.participantId || UNNAMED_GENERATOR_KEY;
    if (!keys.includes(key)) keys.push(key);
  }
  if (participantStatus?.loopWake === true) return found ?? NO_GENERATORS;
  const own =
    activity?.status === "running" &&
    activity.phase === "execution" &&
    participantStatus?.state !== "stopped" &&
    participantStatus?.state !== "error"
      ? generatedMediaKindOf(activity.toolName)
      : undefined;
  const kind =
    own ??
    (participantStatus?.state === "active"
      ? generatedMediaKindOf(participantStatus.toolName)
      : undefined);
  if (kind && !found?.[kind]) (found ??= {})[kind] = [UNNAMED_GENERATOR_KEY];
  return found ?? NO_GENERATORS;
}

/**
 * True while the conversation still works on its turn: between a tool's end and
 * the message that carries what it made, a placeholder stays.
 */
export function isConversationTurnActive(
  activity: ChatActivity | undefined,
  participantStatus: ChatParticipantStatus | undefined,
  participantStatuses: readonly ChatParticipantStatus[] | undefined,
  streaming: boolean
): boolean {
  if (streaming) return true;
  if (
    activity?.status === "running" &&
    participantStatus?.state !== "stopped" &&
    participantStatus?.state !== "error" &&
    participantStatus?.loopWake !== true
  ) {
    return true;
  }
  if (participantStatus?.state === "active" && participantStatus.loopWake !== true) {
    return true;
  }
  return (
    participantStatuses?.some((p) => p.state === "active" && p.loopWake !== true) ??
    false
  );
}

/** How many attachments of the kind an agent's message carries. */
function mediaCountOf(message: ChatMessage, kind: ChatMediaKind): number {
  if (message.role !== "assistant") return 0;
  let count = 0;
  for (const attachment of message.attachments) {
    if (attachmentMediaKindOf(attachment) === kind) count += 1;
  }
  return count;
}

/** Whether an assistant message after `afterMessageId` already delivered media of `kind`. */
export function hasAssistantMediaAfterMessage(
  messages: readonly ChatMessage[] | undefined,
  afterMessageId: string | undefined,
  kind: ChatMediaKind
): boolean {
  if (!messages || !afterMessageId) return false;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    const message = messages[i]!;
    if (message.messageId === afterMessageId) return false;
    if (mediaCountOf(message, kind) > 0) return true;
  }
  return false;
}

/** One kind being made, from its first live generator on. */
interface MediaRun {
  /** Live at the last update. */
  readonly active: readonly string[];
  /** Everyone who took part, and has not delivered yet or makes another. */
  readonly owing: ReadonlySet<string>;
  /** Of those, who makes another now while the one before has not come yet: that one settles nothing. */
  readonly behind: ReadonlySet<string>;
  /**
   * Those made in a row before any came. Each may be one more or the same one
   * made again, which nothing says: it is not waited for, but lands if it comes.
   */
  readonly spare: number;
  /** The transcript as the run started: what it holds was made before. */
  readonly before: readonly ChatMessage[];
  /** The last message known to be from before the run (`keyOf`). */
  readonly tailKey: string | undefined;
  /** The person's newest message since the run started (`keyOf`). */
  readonly askedKey: string | undefined;
  /** Messages whose media this run has counted. */
  readonly counted: ReadonlySet<string>;
}

export interface MediaGenerationState {
  readonly conversationKey: string;
  readonly runs: Partial<Record<ChatMediaKind, MediaRun>>;
  /** Media that came in live and has not been uncovered yet (`landingKey`). */
  readonly landings: ReadonlySet<string>;
}

export interface MediaGenerationInput {
  readonly conversationKey: string;
  readonly messages: readonly ChatMessage[];
  readonly generators: MediaGenerators;
  readonly isTurnActive: (kind: ChatMediaKind) => boolean;
  readonly isHandingOff?: ((kind: ChatMediaKind) => boolean) | undefined;
  readonly handingOffKeys?: ((kind: ChatMediaKind) => readonly string[]) | undefined;
}

const NO_RUNS: MediaGenerationState["runs"] = {};

const landingKey = (kind: ChatMediaKind, messageId: string) => `${kind}:${messageId}`;

export function createMediaGenerationState(
  conversationKey: string
): MediaGenerationState {
  return { conversationKey, runs: NO_RUNS, landings: NONE };
}

/** Whether the kind's placeholder shows: someone still owes one of it. */
export function isAwaitingMedia(
  state: MediaGenerationState,
  kind: ChatMediaKind
): boolean {
  return (state.runs[kind]?.owing.size ?? 0) > 0;
}

/** A message by a name it keeps when the server gives this device's send its id. */
function keyOf(message: ChatMessage): string {
  return message.actorType === "user"
    ? conversationMessageTurnKey(message)
    : message.messageId;
}

/**
 * Where the messages that came after the run started begin. An older page that
 * loads during the run goes before it, and so does a transcript that was not
 * loaded yet when the run started: that one's history ends with the request, or
 * with what loaded if nobody asked in it.
 */
function firstNewIndex(run: MediaRun, messages: readonly ChatMessage[]): number {
  if (run.tailKey !== undefined) {
    for (let i = messages.length - 1; i >= 0; i -= 1) {
      if (keyOf(messages[i]!) === run.tailKey) return i + 1;
    }
  }
  if (run.before.length === 0) {
    const asked = messages.findLastIndex((message) => message.actorType === "user");
    return asked < 0 ? messages.length : asked + 1;
  }
  // The tail is gone: it was taken back.
  const known = new Set(run.before.map((message) => message.messageId));
  const newest = run.before.at(-1)!.createdAt ?? 0;
  return (
    messages.findLastIndex(
      (message) =>
        known.has(message.messageId) || (message.createdAt ?? newest) < newest
    ) + 1
  );
}

/**
 * Settles `count` of what is owed, each generator's once: the sender's first,
 * then of those who stopped, then of those still live. The rest are spare ones.
 */
function deliver(
  run: MediaRun,
  count: number,
  senderKey: string | undefined
): Pick<MediaRun, "behind" | "owing" | "spare"> {
  const { active } = run;
  const owing = new Set(run.owing);
  const behind = new Set(run.behind);
  const rank = (key: string) => (key === senderKey ? 0 : active.includes(key) ? 2 : 1);
  const order = [...owing].toSorted((a, b) => rank(a) - rank(b)).slice(0, count);
  for (const key of order) {
    if (!behind.delete(key)) owing.delete(key);
  }
  return { behind, owing, spare: Math.max(0, run.spare - (count - order.length)) };
}

function advanceRun(
  previous: MediaRun | undefined,
  kind: ChatMediaKind,
  active: readonly string[],
  messages: readonly ChatMessage[],
  isTurnActive: boolean,
  isHandingOff: boolean,
  handingOffKeys: readonly string[] | undefined,
  arrive: (messageId: string) => void
): MediaRun | undefined {
  if (!previous) {
    if (active.length === 0) return undefined;
    return {
      active,
      owing: new Set(active),
      behind: NONE,
      spare: 0,
      before: messages,
      tailKey: messages.length > 0 ? keyOf(messages.at(-1)!) : undefined,
      askedKey: undefined,
      counted: NONE,
    };
  }

  let run = previous;
  const joined = active.filter((key) => !run.active.includes(key));
  const left = run.active.filter((key) => !active.includes(key));
  if (joined.length > 0 || left.length > 0) {
    const owing = new Set(run.owing);
    const behind = new Set(run.behind);
    let { spare } = run;
    // One generator that is named only now, or no longer, is the same one.
    const renamed =
      joined.length === 1 &&
      left.length === 1 &&
      (joined[0] === UNNAMED_GENERATOR_KEY || left[0] === UNNAMED_GENERATOR_KEY);
    if (renamed) {
      if (owing.delete(left[0]!)) owing.add(joined[0]!);
      if (behind.delete(left[0]!)) behind.add(joined[0]!);
    } else {
      for (const key of left) if (behind.delete(key)) spare += 1;
      for (const key of joined) (owing.has(key) ? behind : owing).add(key);
    }
    run = { ...run, active, owing, behind, spare };
  }

  // What arrived is read before an idle turn ends the run, so one update that
  // brings the tool's end, the message and the idle turn still lands it.
  const from = firstNewIndex(run, messages);
  const tailKey = from > 0 ? keyOf(messages[from - 1]!) : undefined;
  if (tailKey !== run.tailKey) run = { ...run, tailKey };
  let askedKey: string | undefined;
  for (let i = from; i < messages.length; i += 1) {
    const message = messages[i]!;
    if (message.actorType === "user") askedKey = keyOf(message);
    const count = mediaCountOf(message, kind);
    if (count === 0 || run.counted.has(message.messageId)) continue;
    arrive(message.messageId);
    run = {
      ...run,
      ...deliver(run, count, message.actorId),
      counted: new Set(run.counted).add(message.messageId),
    };
  }
  // Drop delegated task keys whose work ended (cancelled, failed, done, or
  // handoff expired) so an unrelated active Router turn never pins a dead
  // placeholder on screen.
  if (handingOffKeys !== undefined || !isHandingOff) {
    let prunedOwing: Set<string> | undefined;
    let prunedBehind: Set<string> | undefined;
    for (const key of run.owing) {
      if (
        key.startsWith("task:") &&
        !active.includes(key) &&
        !(handingOffKeys?.includes(key) ?? false)
      ) {
        (prunedOwing ??= new Set(run.owing)).delete(key);
        if (run.behind.has(key)) (prunedBehind ??= new Set(run.behind)).delete(key);
      }
    }
    if (prunedOwing) {
      run = {
        ...run,
        owing: prunedOwing,
        behind: prunedBehind ?? run.behind,
      };
    }
  }
  const askedAgain = askedKey !== undefined && askedKey !== run.askedKey;
  if (askedKey !== run.askedKey && (active.length > 0 || !isHandingOff)) {
    run = { ...run, askedKey };
  }
  const settled = run.owing.size === 0 && run.spare === 0;
  if (
    active.length === 0 &&
    ((askedAgain && !isHandingOff) || !isTurnActive || settled)
  ) {
    return undefined;
  }
  return run;
}

/** The next state; the same object when nothing changed. Pure. */
export function advanceMediaGeneration(
  previous: MediaGenerationState,
  input: MediaGenerationInput
): MediaGenerationState {
  const { conversationKey, generators, messages } = input;
  let state =
    previous.conversationKey === conversationKey
      ? previous
      : createMediaGenerationState(conversationKey);
  if (state.runs === NO_RUNS && generators === NO_GENERATORS) return state;

  for (const kind of CHAT_MEDIA_KINDS) {
    const before = state.runs[kind];
    const active = generators[kind] ?? NO_KEYS;
    if (!before && active.length === 0) continue;
    let landings: Set<string> | undefined;
    const run = advanceRun(
      before,
      kind,
      active,
      messages,
      input.isTurnActive(kind),
      input.isHandingOff?.(kind) === true,
      input.handingOffKeys?.(kind),
      (messageId) => {
        (landings ??= new Set(state.landings)).add(landingKey(kind, messageId));
      }
    );
    if (run === before && !landings) continue;
    const runs = { ...state.runs };
    if (run) runs[kind] = run;
    else delete runs[kind];
    state = {
      conversationKey,
      runs: Object.keys(runs).length === 0 ? NO_RUNS : runs,
      landings: landings ?? state.landings,
    };
  }
  return state;
}

/** The message's media of that kind is uncovered: it never is again. */
export function endMediaLanding(
  state: MediaGenerationState,
  kind: ChatMediaKind,
  messageId: string
): MediaGenerationState {
  const key = landingKey(kind, messageId);
  if (!state.landings.has(key)) return state;
  const landings = new Set(state.landings);
  landings.delete(key);
  return { ...state, landings };
}

export interface MediaLandings {
  /** Whether the message's media of that kind came in live and is still to be uncovered. */
  readonly isLanding: (kind: ChatMediaKind, messageId: string) => boolean;
  readonly endLanding: (kind: ChatMediaKind, messageId: string) => void;
}

export const MediaLandingContext = createContext<MediaLandings | undefined>(undefined);

/** A followed Task that makes media, as `useDelegatedMediaGeneration` says. */
export interface DelegatedMedia {
  readonly generators: MediaGenerators;
  /** Kinds a Task has made and the Router has not delivered yet. */
  readonly handingOff: ReadonlySet<ChatMediaKind>;
  /** Exact `task:<id>` keys currently held in an unexpired handoff, by kind. */
  readonly handingOffTasks?: MediaGenerators | undefined;
}

function mergeGenerators(own: MediaGenerators, delegated: MediaGenerators | undefined) {
  if (!delegated || delegated === NO_GENERATORS) return own;
  if (own === NO_GENERATORS) return delegated;
  const merged: Partial<Record<ChatMediaKind, readonly string[]>> = { ...own };
  for (const kind of CHAT_MEDIA_KINDS) {
    const keys = delegated[kind];
    if (keys) merged[kind] = [...(own[kind] ?? NO_KEYS), ...keys];
  }
  return merged;
}

export function useMediaGeneration({
  conversationKey,
  enabled = true,
  messages,
  activity,
  participantStatus,
  participantStatuses,
  streaming,
  delegated,
}: {
  conversationKey: string;
  enabled?: boolean | undefined;
  messages: readonly ChatMessage[];
  activity: ChatActivity | undefined;
  participantStatus: ChatParticipantStatus | undefined;
  participantStatuses: readonly ChatParticipantStatus[] | undefined;
  streaming: boolean;
  delegated?: DelegatedMedia | undefined;
}): {
  /** The kinds whose placeholder shows. The same array until they change. */
  awaited: readonly ChatMediaKind[];
  landings: MediaLandings;
} {
  const [state, setState] = useState(() => createMediaGenerationState(conversationKey));
  const next = !enabled
    ? state.conversationKey === conversationKey
      ? state
      : createMediaGenerationState(conversationKey)
    : advanceMediaGeneration(state, {
        conversationKey,
        messages,
        generators: mergeGenerators(
          activeMediaGenerators(activity, participantStatus, participantStatuses),
          delegated?.generators
        ),
        isTurnActive: (kind) =>
          delegated?.generators[kind] !== undefined ||
          delegated?.handingOff.has(kind) === true ||
          isConversationTurnActive(
            activity,
            participantStatus,
            participantStatuses,
            streaming
          ),
        isHandingOff: (kind) => delegated?.handingOff.has(kind) === true,
        handingOffKeys: (kind) => delegated?.handingOffTasks?.[kind] ?? NO_KEYS,
      });
  if (next !== state) setState(next);

  const endLanding = useCallback((kind: ChatMediaKind, messageId: string) => {
    setState((current) => endMediaLanding(current, kind, messageId));
  }, []);
  const landings = useMemo<MediaLandings>(
    () => ({
      isLanding: (kind, messageId) => next.landings.has(landingKey(kind, messageId)),
      endLanding,
    }),
    [endLanding, next.landings]
  );
  const awaitedKey = CHAT_MEDIA_KINDS.filter((kind) =>
    isAwaitingMedia(next, kind)
  ).join();
  const awaited = useMemo(
    () => CHAT_MEDIA_KINDS.filter((kind) => awaitedKey.split(",").includes(kind)),
    [awaitedKey]
  );
  return { awaited, landings };
}
