import { spawn, type ChildProcessWithoutNullStreams } from "node:child_process";
import { existsSync } from "node:fs";
import { release } from "node:os";
import { dirname } from "node:path";
import log from "electron-log/main";
import { messages } from "@comma/i18n";
import {
  QUICK_CHAT_TEXT_MAX_BYTES,
  selectNotchProgress,
  workspaceLabel,
  type ProductInboxListResult,
  type QuickChatMessage,
  type WorkspacesValue,
} from "@comma/core/contract";
import {
  quickChatShortcutText,
  resolveQuickChatShortcut,
  type NotchHostEvent,
  type NotchTaskItem,
  type QuickChatShortcut,
} from "@comma/native-bridge";
import {
  sameSessionProductLease,
  sessionPrincipalKind,
  sessionProductLease,
  type SessionLifecycleSnapshot,
  type SessionProductLease,
} from "@comma/session-contract";
import type {
  HostCommand,
  QuickCuaAction,
  QuickCuaCommand,
} from "../quick-chat-host/messages";
import { joinSpoken } from "../quick-chat-host/spoken";
import { realMainClock, type MainClock } from "./clock";
import { readMainLocale, type MainLocaleSource } from "./main-locale";
import { NOTCH_TASK_LIST_LENGTH, type MainNotchTasks } from "./notch";
import { labeled, mainWorkspaceLabel, workspaceIn } from "./workspace-label";

/** The Notch as Quick Chat uses it: Main's Tasks, and the reader's clicks on them. */
export interface QuickChatNotch extends MainNotchTasks {
  close(): unknown;
  onEvent(listener: (event: NotchHostEvent) => void): () => void;
}

/** Quick CUA (quick-cua.ts): what the helper says in its Computer mode. */
export interface QuickChatCua {
  /** Hangs up any active non-text-only voice call before Quick CUA takes the microphone. */
  preemptVoiceCall?(workspace?: string): void;
  /** The overlay listens (`epoch`) in `workspace`: it shows that workspace's run, and the call is dialled ahead. */
  listen(epoch: number, workspace: string | undefined): void;
  /** The helper's microphone goes over Live Control's own socket (`audio`): no dictation ticket is asked for it. */
  readonly liveAudio?: boolean;
  /** Skydive hears the person itself: the helper takes no microphone, and shows Skydive's level and cards. */
  readonly skydive?: boolean;
  /** The person's answer (`proceed`: Continue) to the card of the action `commandId` waits on. */
  control?(action: string, value: string): void;
  action?(id: QuickCuaAction["id"]): void;
  confirmReply?(commandId: string, proceed: boolean): void;
  /** The helper's `cuaAudio…` event, of the listening in `workspace`. */
  audio?(event: Record<string, unknown>, workspace: string | undefined): void;
  /** Request the first frame while the helper waits for the final transcript. */
  warm?(workspace: string | undefined, draft?: string): void;
  cancel?(workspace: string): void;
  /** The workspace in focus. */
  workspace(): string | undefined;
  workspaceChanged?(): void;
  /** What was said, for the Router in `workspace` (where the listening began), with optional frontmost app name. */
  submit(
    requestId: string,
    text: string,
    workspace: string | undefined,
    activeApp?: string
  ): unknown;
  /** The stop button or Esc: the run of `workspace` stops; another workspace's goes on. */
  stop(workspace?: string): Promise<void>;
  /** A step's bubble was clicked: its Task opens. */
  openTask(taskId: string): unknown;
  /** Quick CUA closed, or its helper went away. */
  dismiss(): void;
  /** The session changed, or Quick Chat stopped: nothing of the last session goes. */
  sessionEnded(): void;
  /** Quick CUA was turned off: as `sessionEnded`, and the call it made is hung up now. */
  shutDown(): void;
}

type SpawnQuickChatHost = (
  executablePath: string,
  environment: NodeJS.ProcessEnv,
  args: readonly string[]
) => ChildProcessWithoutNullStreams;

export interface QuickChatServiceOptions {
  /**
   * The QuickChatHost executable: on macOS the Swift helper, on Windows the
   * native one (native/windows/QuickChatHost).
   */
  hostPath: string;
  /** Windows: Comma's AppUserModelID, which the helper notifies a failed send as. */
  appUserModelId?: string | undefined;
  notch: QuickChatNotch;
  /** Main's language for the helper and message delivery rows. */
  locale: MainLocaleSource;
  /** The release's app name, which System Settings lists under Microphone. */
  productName: string;
  /** `quickChat.sendMessage` of the client core, admitted for the current session. */
  sendMessage(params: {
    client_request_id: string;
    text: string;
    workspace?: string;
  }): Promise<QuickChatMessage>;
  /**
   * `quickChat.prepareMessage` of the client core: an open Home shows the words
   * as a message being sent, which `sendMessage` of the same request then sends.
   */
  prepareMessage(params: {
    client_request_id: string;
    text: string;
    workspace: string;
  }): Promise<unknown>;
  /** `quickChat.failPreparation` of the client core: that message ends as a failed one. */
  failPreparation(params: {
    client_request_id: string;
    workspace: string;
  }): Promise<unknown>;
  /**
   * The server's transcript of a Quick Chat's M4A audio (`recordings.transcribe`
   * as dictation): of a send, which waits for its turn, or of a pause, which does not.
   */
  transcribe(
    audio: Uint8Array,
    purpose: "dictation" | "quick_chat_send"
  ): Promise<string>;
  /**
   * A ticket for live dictation (`quickChat.dictationTicket`), which the helper opens its socket with.
   * Without it, or when it fails, the helper transcribes clips.
   */
  dictationTicket?: (() => Promise<{ url: string; ticket: string }>) | undefined;
  /** The client core's Task list of the workspace in focus; returns the unsubscribe. */
  subscribeTasks(listener: (list: ProductInboxListResult) => void): () => void;
  /**
   * The client core's workspaces (`workspaces`): where a send goes, and the
   * names the helper's target and the Notch's rows show; returns the unsubscribe.
   */
  subscribeWorkspaces(listener: (value: WorkspacesValue) => void): () => void;
  /** Makes `workspace` the one the app works in, as choosing it in the app does (`workspace.select`). */
  selectWorkspace(workspace: string): Promise<unknown>;
  /** Shows the main window at an app route. */
  openRoute(route: string): void;
  /** Quick CUA, on macOS: its requests, stop and close. Absent, the helper is never asked for it. */
  cua?: QuickChatCua | undefined;
  /** Called before Quick CUA opens (e.g. to dismiss Point-to-Ask and avoid mic/Esc conflicts). */
  onCuaOpen?: (() => void) | undefined;
  /** The person's setting (`quickControlComputerEnabled`): off, Quick CUA neither starts nor takes requests. */
  cuaEnabled?: boolean | undefined;
  /** Whether `listen` can start Quick Chat: its helper is running and ready. */
  onAvailableChanged?: ((available: boolean) => void) | undefined;
  /** The person's setting (`quickChatEnabled`); off, no helper runs. Default on. */
  enabled?: boolean | undefined;
  /** The person's setting (`quickChatShortcut`); null is the platform's double tap. */
  shortcut?: QuickChatShortcut | null | undefined;
  clock?: MainClock | undefined;
  osRelease?: (() => string) | undefined;
  pathExists?: ((path: string) => boolean) | undefined;
  platform?: NodeJS.Platform | undefined;
  /** Unit and E2E runs start no helper, which would take ⌘ and the microphone. */
  isTestRun?: (() => boolean) | undefined;
  spawnHost?: SpawnQuickChatHost | undefined;
}

interface QuickChatHostGeneration {
  readonly child: ChildProcessWithoutNullStreams;
  readonly generation: number;
  readonly startedAt: number;
  buffer: string;
  ready: boolean;
}

/**
 * A failed send is retried only with its original request id and words. `lost`:
 * the team workspace it was meant for is gone, and it goes to no other one.
 */
type SendFailure =
  | "retryable"
  | "too_long"
  | "budget"
  | "budget_member_cap"
  | "budget_team_pool"
  | "refused"
  | "lost";

/** A send's target while the team workspace the app worked in is gone (`WorkspacesValue.lost`). */
const LOST = Symbol("lost");

interface ReadySend {
  requestId: string;
  text: string;
  epoch: number;
  host: QuickChatHostGeneration | undefined;
}

interface FailedSend {
  readonly requestId: string;
  readonly text: string;
  readonly reason: SendFailure;
}

interface MainTask {
  requestId: string;
  item: NotchTaskItem;
  /** A message still preparing, waiting for its turn, or being sent. */
  provisional: boolean;
  ready?: ReadySend | undefined;
  /** The helper is finishing this send's existing transcription queue. */
  preparing?:
    | {
        host: QuickChatHostGeneration;
        text: string;
        cancelTimer: () => void;
      }
    | undefined;
  /**
   * Home shows this send's words as a message being sent since Return
   * (`prepareMessage`): the calls made for it so far, which its send or its
   * failure goes after.
   */
  shownInHome?: Promise<void> | undefined;
  /**
   * Where the send goes: the workspace the app works in at Return. When the
   * list is not read yet, the send takes the
   * one the app works in once its words are ready, waiting for the list
   * (`unplaced`) if needed. Every retry keeps that choice.
   */
  workspace?: string | undefined;
  /** The send waiting for the list to say which workspace is in focus, until a timer fails it. */
  unplaced?:
    | {
        requestId: string;
        text: string;
        epoch: number;
        host: QuickChatHostGeneration | undefined;
        cancelTimer: () => void;
      }
    | undefined;
  /** A send that failed, waiting in the Notch: a click sends it again, or takes it out. */
  failed?: FailedSend | undefined;
  /** The Home message the server accepted for this send. */
  messageId?: string | undefined;
  /** The list id of the Task the Router made from this message: the row now shows that Task. */
  taskId?: string | undefined;
}

/** QuickChatHost is built for macOS 26 (Darwin 25). */
const MINIMUM_DARWIN_MAJOR = 25;
/** Windows 10 2004 (build 19041) and later, which the helper is made and tried for. */
const MINIMUM_WINDOWS_BUILD = 19_041;
const QUICK_CHAT_ENVIRONMENT_KEYS = ["LANG", "LC_ALL", "LC_CTYPE", "PATH"] as const;
/** What a Windows process, Electron's included, needs of its environment to start. */
const WINDOWS_ENVIRONMENT_KEYS = [
  "APPDATA",
  "COMPUTERNAME",
  "ComSpec",
  "HOMEDRIVE",
  "HOMEPATH",
  "LOCALAPPDATA",
  "NUMBER_OF_PROCESSORS",
  "OS",
  "PATH",
  "PATHEXT",
  "PROCESSOR_ARCHITECTURE",
  "ProgramData",
  "ProgramFiles",
  "ProgramFiles(x86)",
  "SystemDrive",
  "SystemRoot",
  "TEMP",
  "TMP",
  "USERDOMAIN",
  "USERNAME",
  "USERPROFILE",
  "windir",
] as const;
/** The helper ends by itself on stdin EOF; after this it is killed. */
const STOP_TIMEOUT_MS = 2_000;
/** From Return: bound the wait for the helper's remaining clip transcripts. */
const PREPARING_TIMEOUT_MS = 30_000;
/** A send made before the workspace list loaded waits this long for it to name the workspace. */
const UNPLACED_TIMEOUT_MS = 30_000;
/** A ticket asked for as Quick CUA opens serves the helper's next ask for this long. */
const TICKET_AHEAD_MS = 30_000;
/**
 * A helper that ends on its own comes back after a delay that doubles up to a
 * minute, so one that cannot run is restarted at most once a minute. One
 * that ran this long first starts over at the shortest delay.
 */
const RESTART_DELAY_MS = 1_000;
const MAX_RESTART_DELAY_MS = 60_000;
const STABLE_RUN_MS = 60_000;
/** The server's `client_request_id`: one id per Return. */
const REQUEST_ID = /^[A-Za-z0-9_-]{16,64}$/u;
const TITLE_LENGTH = 2_048;
const RESULT_MESSAGE_LENGTH = 200;
/** Failed sends wait in the Notch, the newest this many; an older one goes. */
const MAX_FAILED_SENDS = 5;

/**
 * Shows each Return immediately and sends its words to Home in Return order.
 * Words the helper still prepares also show in the open Home from Return, as a
 * message being sent; every such message ends with its send or as a failed one.
 * A successful row opens that Home; real Tasks remain owned by the Task list.
 * Failed sends retain their original workspace, id and words for explicit retry.
 * One helper and one list subscription run for the current signed-in session.
 * Preparation and workspace discovery each have a 30-second deadline; the core
 * bounds each message attempt and retries an unknown result once with the same id.
 * Completed and failed rows retain the existing bounded Notch history.
 */
export class QuickChatService {
  readonly #hostPath: string;
  readonly #appUserModelId: string | undefined;
  readonly #platform: NodeJS.Platform;
  readonly #notch: QuickChatNotch;
  readonly #locale: MainLocaleSource;
  readonly #productName: string;
  readonly #sendMessage: QuickChatServiceOptions["sendMessage"];
  readonly #prepareMessage: QuickChatServiceOptions["prepareMessage"];
  readonly #failPreparation: QuickChatServiceOptions["failPreparation"];
  readonly #transcribe: QuickChatServiceOptions["transcribe"];
  readonly #dictationTicket: QuickChatServiceOptions["dictationTicket"];
  readonly #subscribeTasks: QuickChatServiceOptions["subscribeTasks"];
  readonly #subscribeWorkspaces: QuickChatServiceOptions["subscribeWorkspaces"];
  readonly #selectWorkspace: QuickChatServiceOptions["selectWorkspace"];
  readonly #openRoute: QuickChatServiceOptions["openRoute"];
  readonly #onAvailableChanged: QuickChatServiceOptions["onAvailableChanged"];
  readonly #onCuaOpen: QuickChatServiceOptions["onCuaOpen"];
  readonly #cua: QuickChatCua | undefined;
  #cuaEnabled: boolean;
  /**
   * Quick CUA's listening while its overlay is open: its number (each new listening has the next) and the workspace in
   * focus when it began. Only its requests go, and only there; a change of focus ends it.
   */
  #cuaListening: { epoch: number; workspace: string | undefined } | undefined;
  #cuaListenings = 0;
  /** A ticket asked for as Quick CUA opens: the helper's microphone and its ticket's request start together. */
  #ticketAhead:
    | {
        epoch: number;
        expiresAt: number;
        ticket: Promise<{ url: string; ticket: string }>;
      }
    | undefined;
  #available = false;
  readonly #clock: MainClock;
  readonly #supported: boolean;
  readonly #spawnHost: SpawnQuickChatHost;
  readonly #stopNotchEvents: () => void;
  #closed = false;
  #enabled: boolean;
  #shortcut: QuickChatShortcut | null;
  #lease: SessionProductLease | undefined;
  /** Changes with each session; answers for an earlier one are dropped. */
  #epoch = 0;
  #host: QuickChatHostGeneration | undefined;
  #nextGeneration = 0;
  #cancelRestart: (() => void) | undefined;
  #restartDelay = RESTART_DELAY_MS;
  #unsubscribeTasks: (() => void) | undefined;
  #list: ProductInboxListResult | undefined;
  #unsubscribeWorkspaces: (() => void) | undefined;
  #workspaces: WorkspacesValue | undefined;
  #tasks = new Map<string, MainTask>();
  #requests = new Set<string>();
  #sending: string | undefined;

  constructor({
    hostPath,
    appUserModelId,
    notch,
    locale,
    productName,
    sendMessage,
    prepareMessage,
    failPreparation,
    transcribe,
    dictationTicket,
    subscribeTasks,
    subscribeWorkspaces,
    selectWorkspace,
    openRoute,
    onAvailableChanged,
    onCuaOpen,
    cua,
    cuaEnabled = false,
    enabled = true,
    shortcut = null,
    clock = realMainClock,
    osRelease = release,
    pathExists = existsSync,
    platform = process.platform,
    isTestRun = () => process.env.NODE_ENV === "test",
    spawnHost = defaultSpawnQuickChatHost,
  }: QuickChatServiceOptions) {
    this.#hostPath = hostPath;
    this.#notch = notch;
    this.#locale = locale;
    this.#productName = productName;
    this.#sendMessage = sendMessage;
    this.#prepareMessage = prepareMessage;
    this.#failPreparation = failPreparation;
    this.#transcribe = transcribe;
    this.#dictationTicket = dictationTicket;
    this.#subscribeTasks = subscribeTasks;
    this.#subscribeWorkspaces = subscribeWorkspaces;
    this.#selectWorkspace = selectWorkspace;
    this.#openRoute = openRoute;
    this.#onAvailableChanged = onAvailableChanged;
    this.#onCuaOpen = onCuaOpen;
    this.#enabled = enabled;
    this.#shortcut = shortcut;
    this.#clock = clock;
    this.#spawnHost = spawnHost;
    this.#appUserModelId = appUserModelId;
    this.#platform = platform;
    this.#cua = platform === "darwin" ? cua : undefined;
    this.#cuaEnabled = cuaEnabled;
    this.#supported =
      (platform === "darwin"
        ? Number.parseInt(osRelease().split(".")[0] ?? "", 10) >= MINIMUM_DARWIN_MAJOR
        : platform === "win32" &&
          Number.parseInt(osRelease().split(".")[2] ?? "", 10) >=
            MINIMUM_WINDOWS_BUILD) &&
      !isTestRun() &&
      pathExists(hostPath);
    this.#stopNotchEvents = this.#supported
      ? notch.onEvent((event) => this.#notchEvent(event))
      : () => undefined;
  }

  /** Follows the session: runs for a signed-in account that is not a guest. */
  sessionChanged(snapshot: SessionLifecycleSnapshot) {
    if (this.#closed || !this.#supported) return;
    const lease =
      snapshot.phase === "signed_in" &&
      sessionPrincipalKind(snapshot.principal) === "registered"
        ? sessionProductLease(snapshot)
        : undefined;
    if (
      lease === this.#lease ||
      (lease && this.#lease && sameSessionProductLease(lease, this.#lease))
    ) {
      return;
    }
    this.#end();
    this.#lease = lease;
    if (lease && this.#enabled) this.#begin();
  }

  /** Whether this Mac can run Quick Chat at all (macOS 26 and its helper), which Settings offers. */
  get supported() {
    return this.#supported;
  }

  /**
   * The person's setting: off stops the helper, which then takes neither ⌘
   * nor the microphone, and takes Main's Tasks out of the Notch; on starts it
   * again for a signed-in session.
   */
  setEnabled(enabled: boolean) {
    if (this.#closed || !this.#supported || enabled === this.#enabled) return;
    this.#enabled = enabled;
    this.#end();
    if (enabled && this.#lease) this.#begin();
  }

  /**
   * The person chose what opens Quick Chat: the helper watches the modifier
   * of a double tap, or none for a global shortcut, which Main holds.
   */
  setShortcut(shortcut: QuickChatShortcut | null) {
    if (this.#closed || JSON.stringify(shortcut) === JSON.stringify(this.#shortcut))
      return;
    this.#shortcut = shortcut;
    if (this.#host?.ready) this.#configure(this.#host);
  }

  /**
   * The menu-bar menu's Quick Chat row, or its global shortcut: Quick Chat
   * listens, as after a double tap.
   * False while its helper is not running, and nothing happens.
   */
  listen() {
    const host = this.#host;
    if (this.#closed || !host?.ready) return false;
    // The helper closes Quick CUA's overlay for Quick Chat: its listening ends here at once.
    this.#endCuaListening();
    this.#write(host, { type: "listen" });
    return true;
  }

  /** Quick CUA's menu-bar row or shortcut: the helper listens for work on this Mac. False where it cannot. */
  listenCua() {
    const host = this.#host;
    if (this.#closed || !this.#cua || !this.#cuaEnabled || !host?.ready) return false;
    this.#onCuaOpen?.();
    // Every listening has a number of its own: what an earlier one says late is never this one's.
    const listening = {
      epoch: ++this.#cuaListenings,
      workspace: this.#cua.workspace(),
    };
    this.#cuaListening = listening;
    const liveAudio = this.#cua.liveAudio === true;
    const skydive = this.#cua.skydive === true;
    if (!liveAudio && !skydive && this.#dictationTicket && !this.#freshTicketAhead()) {
      const ticket = this.#dictationTicket();
      ticket.catch(() => {
        if (this.#ticketAhead?.ticket === ticket) this.#ticketAhead = undefined;
      });
      const expiresAt = this.#clock.now() + TICKET_AHEAD_MS;
      this.#ticketAhead = { epoch: this.#epoch, expiresAt, ticket };
    }
    this.#cua.preemptVoiceCall?.(listening.workspace);
    const epoch = listening.epoch;
    this.#write(host, {
      type: "listenCua",
      epoch,
      liveAudio: liveAudio || undefined,
      skydive: skydive || undefined,
    });
    this.#cua.listen(listening.epoch, listening.workspace);
    return true;
  }

  /** Closes the Quick CUA overlay (releasing mic and Esc) while keeping already-running cloud Tasks alive. */
  closeCua() {
    if (this.#closed || !this.#cua) return;
    this.#endCuaListening();
    if (this.#host?.ready) this.#write(this.#host, { type: "cuaClose" });
  }

  /** The workspace in focus changed: Quick CUA's listening in another one ends, and nothing more of it goes. */
  workspaceChanged() {
    this.#cua?.workspaceChanged?.();
    const listening = this.#cuaListening;
    if (!listening || listening.workspace === this.#cua?.workspace()) return;
    this.#endCuaListening();
    if (this.#host?.ready) this.#write(this.#host, { type: "cuaClose" });
  }

  /** Quick CUA's listening ends: its overlay shows nothing more, and nothing more of it goes. */
  #endCuaListening() {
    if (!this.#cuaListening) return;
    this.#cuaListening = undefined;
    this.#cua?.dismiss();
  }

  /** Whether `listenCua` can start Quick CUA: Quick Chat runs, on macOS. */
  get cuaAvailable() {
    return Boolean(this.#cua && this.#cuaEnabled && this.#host?.ready);
  }

  /**
   * The person's setting (`quickControlComputerEnabled`). Turned off, the overlay closes and Quick CUA ends what it has
   * and hangs up the call it made; a call the person made is left alone.
   */
  setCuaEnabled(enabled: boolean) {
    if (this.#closed || enabled === this.#cuaEnabled) return;
    this.#cuaEnabled = enabled;
    if (enabled || !this.#cua) return;
    this.#cuaListening = undefined;
    if (this.#host?.ready) this.#write(this.#host, { type: "cuaClose" });
    this.#cua.shutDown();
  }

  /** What Quick CUA tells the helper: a request's answer, the run, or closing the overlay. */
  tellCua(command: QuickCuaCommand) {
    const host = this.#host;
    if (this.#closed || !this.#cua) return;
    if (command.type === "cuaClose") this.#cuaListening = undefined;
    if (!host?.ready) return;
    this.#write(host, command);
  }

  /** Main's language changed: the helper and delivery rows follow. */
  localeChanged() {
    if (this.#closed) return;
    if (this.#host?.ready) this.#configure(this.#host);
    if (this.#tasks.size === 0) return;
    for (const task of this.#tasks.values()) {
      task.item = { ...task.item, subtitle: this.#subtitle(task) };
    }
    this.#publish();
  }

  close() {
    if (this.#closed) return;
    this.#end();
    this.#lease = undefined;
    this.#closed = true;
    this.#stopNotchEvents();
  }

  #followAvailability() {
    const available = Boolean(this.#host?.ready);
    if (available === this.#available) return;
    this.#available = available;
    this.#onAvailableChanged?.(available);
  }

  #begin() {
    this.#unsubscribeTasks = this.#subscribeTasks((list) => this.#follow(list));
    this.#unsubscribeWorkspaces = this.#subscribeWorkspaces((value) =>
      this.#followWorkspaces(value)
    );
    this.#restartDelay = RESTART_DELAY_MS;
    this.#startHost();
  }

  /** Stops the helper and the list, and takes Main's Tasks out of the Notch. */
  #end() {
    this.#epoch += 1;
    this.#ticketAhead = undefined;
    this.#cuaListening = undefined;
    this.#cua?.sessionEnded();
    this.#cancelRestart?.();
    this.#cancelRestart = undefined;
    this.#stopHost();
    this.#unsubscribeTasks?.();
    this.#unsubscribeTasks = undefined;
    this.#list = undefined;
    this.#unsubscribeWorkspaces?.();
    this.#unsubscribeWorkspaces = undefined;
    this.#workspaces = undefined;
    this.#requests.clear();
    this.#sending = undefined;
    if (this.#tasks.size > 0) {
      for (const task of this.#tasks.values()) {
        task.preparing?.cancelTimer();
        task.unplaced?.cancelTimer();
        this.#failInHome(task);
      }
      this.#tasks.clear();
      this.#publish();
    }
  }

  #startHost() {
    if (this.#closed || !this.#enabled || !this.#lease) return;
    let child: ChildProcessWithoutNullStreams;
    try {
      child = this.#spawnHost(
        this.#hostPath,
        quickChatHostEnvironment(this.#platform),
        []
      );
    } catch (error) {
      log.warn(`QuickChatHost could not start: ${errorMessage(error)}`);
      this.#scheduleRestart();
      return;
    }
    const host: QuickChatHostGeneration = {
      buffer: "",
      child,
      generation: ++this.#nextGeneration,
      ready: false,
      startedAt: this.#clock.now(),
    };
    this.#host = host;
    // Decoded as a stream: a character the pipe splits arrives whole.
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk: Buffer | string) =>
      this.#stdout(host, String(chunk))
    );
    child.stderr.on("data", (chunk: Buffer | string) => {
      const message = String(chunk).trim();
      if (message && this.#host === host) log.warn(`[quick-chat-helper] ${message}`);
    });
    // A helper that went away mid-write ends with its exit.
    child.stdin.on("error", (error) => {
      if (this.#host === host) log.warn(`QuickChatHost stdin failed: ${error.message}`);
    });
    child.on("error", (error) => {
      if (this.#host !== host) return;
      log.warn(`QuickChatHost failed: ${error.message}`);
      this.#lost(host);
    });
    child.on("exit", (code, signal) => {
      if (this.#host !== host) return;
      log.warn(`QuickChatHost exited (${code ?? signal ?? "unknown"}).`);
      this.#lost(host);
    });
  }

  #lost(host: QuickChatHostGeneration) {
    this.#host = undefined;
    this.#followAvailability();
    this.#cuaListening = undefined;
    this.#cua?.dismiss();
    for (const [id, task] of this.#tasks) {
      if (task.preparing?.host === host) {
        this.#failPreparing(
          id,
          task,
          "Quick Chat stopped before the words were ready."
        );
      }
    }
    if (!host.child.killed) host.child.kill();
    if (this.#clock.now() - host.startedAt >= STABLE_RUN_MS) {
      this.#restartDelay = RESTART_DELAY_MS;
    }
    this.#scheduleRestart();
  }

  #scheduleRestart() {
    if (this.#closed || !this.#enabled || !this.#lease || this.#cancelRestart) return;
    const delay = this.#restartDelay;
    this.#restartDelay = Math.min(delay * 2, MAX_RESTART_DELAY_MS);
    this.#cancelRestart = this.#clock.setTimer(delay, () => {
      this.#cancelRestart = undefined;
      this.#startHost();
    });
  }

  #stopHost() {
    const host = this.#host;
    this.#host = undefined;
    this.#followAvailability();
    if (!host || host.child.killed) return;
    // stdin EOF quits the helper; a helper that hangs is killed, on the real clock so it is also while a test clock
    // stands still.
    host.child.stdin.end();
    realMainClock.setTimer(STOP_TIMEOUT_MS, () => {
      if (host.child.exitCode === null && host.child.signalCode === null) {
        host.child.kill();
      }
    });
  }

  #stdout(host: QuickChatHostGeneration, chunk: string) {
    if (this.#host !== host) return;
    host.buffer += chunk;
    for (;;) {
      const newline = host.buffer.indexOf("\n");
      if (newline < 0) return;
      const line = host.buffer.slice(0, newline).trim();
      host.buffer = host.buffer.slice(newline + 1);
      if (!line) continue;
      let event: unknown;
      try {
        event = JSON.parse(line);
      } catch {
        log.warn("QuickChatHost wrote a line that is not JSON.");
        continue;
      }
      this.#event(host, event);
      if (this.#host !== host) return;
    }
  }

  #event(host: QuickChatHostGeneration, event: unknown) {
    if (!isRecord(event)) return;
    if (event.type === "ready") {
      host.ready = true;
      this.#configure(host);
      this.#followAvailability();
      return;
    }
    if (event.type === "preparing" && typeof event.requestId === "string") {
      this.#prepare(host, event.requestId, event.text, event.update === true);
      return;
    }
    if (event.type === "submit" && typeof event.requestId === "string") {
      this.#submit(
        host,
        event.requestId,
        event.text,
        event.draft,
        event.audio,
        event.prepared === true
      );
      return;
    }
    if (event.type === "transcribe" && typeof event.clipId === "string") {
      this.#transcribeClip(host, event.clipId, event.audio, event.waitForSlot === true);
      return;
    }
    if (event.type === "dictationTicket" && typeof event.requestId === "string") {
      this.#giveDictationTicket(host, event.requestId);
      return;
    }
    if (event.type === "cuaWarm") {
      const listening = this.#cuaListening;
      if (
        this.#cua &&
        this.#cuaEnabled &&
        listening &&
        event.epoch === listening.epoch &&
        listening.workspace === this.#cua.workspace()
      ) {
        const draft =
          typeof event.draft === "string" && event.draft.trim()
            ? event.draft.trim()
            : undefined;
        this.#cua.warm?.(listening.workspace, draft);
      }
      return;
    }
    if (String(event.type).startsWith("cuaAudio")) {
      // Live Control's client checks that the focus is still in its workspace.
      const listening = this.#cuaListening;
      if (listening && listening.epoch === event.epoch)
        this.#cua?.audio?.(event, listening.workspace);
      return;
    }
    if (
      this.#cua &&
      event.type === "cuaSubmit" &&
      typeof event.requestId === "string"
    ) {
      const text = typeof event.text === "string" ? event.text.trim() : "";
      if (!REQUEST_ID.test(event.requestId) || !text || !this.#cuaEnabled) {
        this.#answer(
          host,
          event.requestId,
          false,
          "Quick CUA sent an empty or invalid request."
        );
        return;
      }
      // Said in an earlier listening, or the focus left its workspace since: it goes nowhere.
      const listening = this.#cuaListening;
      if (
        !listening ||
        event.epoch !== listening.epoch ||
        listening.workspace !== this.#cua.workspace()
      ) {
        const locale = { locale: readMainLocale(this.#locale) };
        this.#answer(
          host,
          event.requestId,
          false,
          messages.quick_control_computer_moved({}, locale)
        );
        return;
      }
      // A listening with no workspace takes nothing: nothing of it could be stopped.
      if (!listening.workspace) {
        const locale = { locale: readMainLocale(this.#locale) };
        this.#answer(
          host,
          event.requestId,
          false,
          messages.quick_control_computer_unavailable({}, locale)
        );
        return;
      }
      const activeApp =
        typeof event.activeApp === "string" && event.activeApp.trim()
          ? event.activeApp.trim()
          : undefined;
      if (activeApp) {
        void this.#cua.submit(event.requestId, text, listening.workspace, activeApp);
      } else {
        void this.#cua.submit(event.requestId, text, listening.workspace);
      }
      return;
    }
    if (this.#cua && event.type === "cuaStop") {
      // Only the open listening stops, and only its workspace's run: an earlier one's stop arriving late does nothing.
      const listening = this.#cuaListening;
      if (!listening || event.epoch !== listening.epoch) return;
      this.#cuaListening = undefined;
      if (listening.workspace) void this.#cua.stop(listening.workspace);
      // The later cuaDismiss no longer matches. Release the Router call's view now.
      this.#cua.dismiss();
      return;
    }
    if (this.#cua && event.type === "cuaOpenTask" && typeof event.taskId === "string") {
      if (event.taskId && event.taskId.length <= 256)
        void this.#cua.openTask(event.taskId);
      return;
    }
    if (
      event.type === "cuaAction" &&
      this.#cuaListening &&
      event.epoch === this.#cuaListening.epoch &&
      (event.action === "open_debug_settings" || event.action === "switch_live_control")
    ) {
      this.#cua?.action?.(event.action);
      return;
    }
    if (
      this.#cua &&
      event.type === "cuaConfirmReply" &&
      typeof event.commandId === "string" &&
      typeof event.continue === "boolean"
    ) {
      // Only the open listening's card is answered.
      if (!this.#cuaListening || !event.commandId || event.commandId.length > 256)
        return;
      this.#cua.confirmReply?.(event.commandId, event.continue);
      return;
    }
    if (
      this.#cua &&
      event.type === "cuaControl" &&
      this.#cuaListening &&
      event.epoch === this.#cuaListening.epoch &&
      typeof event.action === "string" &&
      typeof event.value === "string"
    ) {
      this.#cua.control?.(event.action, event.value);
      return;
    }
    if (this.#cua && event.type === "cuaDismiss") {
      // An earlier listening closing late leaves the open one alone.
      if (event.epoch !== this.#cuaListening?.epoch) return;
      this.#cuaListening = undefined;
      this.#cua.dismiss();
      return;
    }
    log.warn(`QuickChatHost sent an unknown event: ${String(event.type)}`);
  }

  #configure(host: QuickChatHostGeneration) {
    const locale = { locale: readMainLocale(this.#locale) };
    // Windows keeps a failed send's words for the next Quick Chat, and has no Notch.
    const windows = this.#platform === "win32";
    const shortcut = resolveQuickChatShortcut(
      this.#shortcut,
      windows ? "windows" : "macos"
    );
    this.#write(host, {
      strings: {
        close: messages.quick_chat_close({}, locale),
        listening: messages.quick_chat_listening({}, locale),
        microphoneDenied: windows
          ? messages.quick_chat_microphone_denied_windows({}, locale)
          : messages.quick_chat_microphone_denied(
              { productName: this.#productName },
              locale
            ),
        preparing: messages.quick_chat_preparing({}, locale),
        resume: messages.quick_chat_resume(
          { key: quickChatShortcutText(shortcut, windows ? "windows" : "macos") },
          locale
        ),
        send: messages.quick_chat_send({}, locale),
        sendFailed: windows
          ? messages.quick_chat_send_failed_windows({}, locale)
          : messages.quick_chat_send_failed({}, locale),
        speechUnavailable: messages.quick_chat_speech_unavailable({}, locale),
        ...(this.#cua
          ? {
              cua: {
                label: messages.quick_control_computer_label({}, locale),
                listening: messages.quick_chat_listening({}, locale),
                stop: messages.quick_control_computer_stop({}, locale),
                stopped: messages.quick_control_computer_stopped({}, locale),
                working: messages.quick_control_computer_working({}, locale),
                controls: {
                  resume: messages.skydive_resume({}, locale),
                  paused: messages.skydive_paused({}, locale),
                  mute: messages.skydive_mute({}, locale),
                  unmute: messages.skydive_unmute({}, locale),
                  clear: messages.skydive_clear({}, locale),
                  type: messages.skydive_type({}, locale),
                  send: messages.quick_chat_send({}, locale),
                  copied: messages.skydive_copied({}, locale),
                },
                confirmTitle: messages.quick_control_computer_confirm_title({}, locale),
                confirmContinue: messages.quick_control_computer_confirm_continue(
                  {},
                  locale
                ),
                confirmCancel: messages.quick_control_computer_confirm_cancel(
                  {},
                  locale
                ),
              },
            }
          : {}),
      },
      tap: "tap" in shortcut ? shortcut.tap : null,
      type: "configure",
      ...(windows && this.#appUserModelId
        ? { appUserModelId: this.#appUserModelId }
        : {}),
    });
  }

  /** Show Return immediately while the helper finishes its queued clip transcripts. */
  #prepare(
    host: QuickChatHostGeneration,
    requestId: string,
    input: unknown,
    update: boolean
  ) {
    const text = typeof input === "string" ? input : "";
    if (update) {
      const task = this.#tasks.get(`quick-chat:${requestId}`);
      if (task?.preparing?.host !== host || !oneLine(text)) return;
      // Local finalization can add the last words. Keep them for an explicit retry,
      // without extending Return's deadline or reviving an expired preparation.
      task.preparing.text = text;
      task.item = { ...task.item, title: oneLine(text) };
      this.#publish();
      this.#showInHome(task, text);
      return;
    }
    if (!REQUEST_ID.test(requestId) || !oneLine(text)) {
      this.#answer(
        host,
        requestId,
        false,
        "Quick Chat sent an empty or invalid request."
      );
      return;
    }
    if (
      this.#requests.has(requestId) ||
      [...this.#tasks.values()].some((task) => task.requestId === requestId)
    )
      return;

    this.#requests.add(requestId);
    const id = `quick-chat:${requestId}`;
    const task = this.#showSend(id, requestId, text);
    if (this.#target() === LOST) {
      this.#refuseLost(id, requestId, text, host);
      return;
    }
    const cancelTimer = this.#clock.setTimer(PREPARING_TIMEOUT_MS, () => {
      if (this.#tasks.get(id) === task && task.preparing?.host === host) {
        this.#failPreparing(id, task, "Quick Chat took too long to prepare the words.");
      }
    });
    task.preparing = { host, text, cancelTimer };
    this.#showInHome(task, text);
  }

  /**
   * Shows a preparing send's words in the open Home, or replaces them. A send
   * whose workspace is not known at Return shows there once it is sent.
   */
  #showInHome(task: MainTask, text: string) {
    const workspace = task.workspace;
    if (!workspace) return;
    const client_request_id = task.requestId;
    const epoch = this.#epoch;
    task.shownInHome = (task.shownInHome ?? Promise.resolve())
      .then(() =>
        // Another session's Home never shows these words.
        epoch === this.#epoch
          ? this.#prepareMessage({ client_request_id, text, workspace })
          : undefined
      )
      .then(
        () => undefined,
        (error: unknown) =>
          log.warn(`Quick Chat's words were not shown in Home: ${errorMessage(error)}`)
      );
  }

  /** Ends what Home shows for a send that does not go out now, as a failed message. */
  #failInHome(task: MainTask) {
    const shown = task.shownInHome;
    const workspace = task.workspace;
    if (!shown || !workspace) return;
    task.shownInHome = undefined;
    const client_request_id = task.requestId;
    void shown
      .then(() => this.#failPreparation({ client_request_id, workspace }))
      .catch((error: unknown) =>
        log.warn(`Quick Chat's message in Home was not ended: ${errorMessage(error)}`)
      );
  }

  /** A failed preparation needs an explicit click; a late prepared submit is ignored. */
  #failPreparing(id: string, task: MainTask, message: string) {
    const preparing = task.preparing;
    if (!preparing) return;
    preparing.cancelTimer();
    task.preparing = undefined;
    this.#requests.delete(task.requestId);
    this.#fail(id, task.requestId, preparing.text, "retryable");
    this.#answer(preparing.host, task.requestId, false, message);
  }

  #showSend(id: string, requestId: string, text: string) {
    const target = this.#target();
    const workspace = typeof target === "string" ? target : undefined;
    const groupId = workspaceIn(this.#workspaces, workspace)?.groupId;
    const task: MainTask = {
      requestId,
      item: {
        conversationId: id,
        groupId: groupId ?? id,
        id,
        status: "in_progress",
        subtitle: this.#sendingLabel(),
        title: oneLine(text),
        updatedAt: this.#clock.now(),
        workspaceId: workspace ?? id,
      },
      provisional: true,
      workspace,
    };
    this.#tasks.set(id, task);
    this.#publish({ notify: true });
    return task;
  }

  /**
   * Return in Quick Chat: the Notch shows the send in this same turn, titled
   * with the words. The client core sends it to Home with the server's
   * transcript of the audio when the helper sent it (base64 M4A). `draft` is
   * the text the audio continues.
   */
  #submit(
    host: QuickChatHostGeneration,
    requestId: string,
    input: unknown,
    draftInput: unknown,
    audioInput: unknown,
    prepared: boolean
  ) {
    const id = `quick-chat:${requestId}`;
    const preparingTask = this.#tasks.get(id);
    // Prepared sends must consume their live preparation, in this helper generation.
    // This also rejects late results after timeout, failure-row eviction or a retry.
    if (prepared && preparingTask?.preparing?.host !== host) return;
    const text = typeof input === "string" ? input : "";
    const title = oneLine(text);
    if (!REQUEST_ID.test(requestId) || !title) {
      if (prepared && preparingTask) {
        this.#failPreparing(
          id,
          preparingTask,
          "Quick Chat sent an empty or invalid request."
        );
        return;
      }
      this.#answer(
        host,
        requestId,
        false,
        "Quick Chat sent an empty or invalid request."
      );
      return;
    }
    // A request already under way answers once.
    if (prepared && preparingTask?.preparing) {
      preparingTask.preparing.cancelTimer();
      preparingTask.preparing = undefined;
      preparingTask.item = { ...preparingTask.item, title };
      this.#publish();
    } else {
      if (this.#requests.has(requestId) || this.#tasks.has(id)) return;
      this.#requests.add(requestId);
      this.#showSend(id, requestId, text);
      if (this.#target() === LOST) {
        this.#refuseLost(id, requestId, text, host);
        return;
      }
    }

    const epoch = this.#epoch;
    if (typeof audioInput !== "string" || !audioInput) {
      this.#queue(requestId, id, text, epoch, host);
      return;
    }
    const draft = typeof draftInput === "string" ? draftInput : "";
    this.#transcribe(
      new Uint8Array(Buffer.from(audioInput, "base64")),
      "quick_chat_send"
    )
      .then(
        (transcript) => {
          const words = transcript.trim();
          return words ? joinSpoken(draft, words) : text;
        },
        (error: unknown) => {
          log.warn(`Quick Chat's audio was not transcribed: ${errorMessage(error)}`);
          return text;
        }
      )
      .then((words) => {
        if (epoch !== this.#epoch) return;
        const provisional = this.#tasks.get(id);
        const heard = oneLine(words);
        if (provisional && heard && heard !== provisional.item.title) {
          provisional.item = { ...provisional.item, title: heard };
          this.#publish();
        }
        this.#queue(requestId, id, words, epoch, host);
      });
  }

  /** The ticket asked ahead in this session while fresh. */
  #freshTicketAhead() {
    const ahead = this.#ticketAhead;
    if (ahead?.epoch === this.#epoch && this.#clock.now() < ahead.expiresAt)
      return ahead;
  }

  /**
   * A ticket for the helper's live dictation, answered once: without `url` when there is none. The ticket asked ahead
   * in this session goes once while fresh; when it failed, one is asked for at once.
   */
  #giveDictationTicket(host: QuickChatHostGeneration, requestId: string) {
    if (!REQUEST_ID.test(requestId)) return;
    const epoch = this.#epoch;
    const ask = () =>
      (epoch === this.#epoch && this.#dictationTicket?.()) ||
      Promise.reject(new Error("no live dictation"));
    const asked = this.#freshTicketAhead()?.ticket.catch(ask) ?? ask();
    this.#ticketAhead = undefined;
    void asked.then(
      ({ url, ticket }) => {
        if (epoch === this.#epoch)
          this.#write(host, { type: "dictationTicket", requestId, url, ticket });
      },
      (error: unknown) => {
        log.warn(`Quick Chat has no live dictation: ${errorMessage(error)}`);
        if (epoch === this.#epoch)
          this.#write(host, { type: "dictationTicket", requestId });
      }
    );
  }

  /**
   * One Quick Chat clip (base64 M4A): the helper shows these words in its place.
   * Clips finishing a send wait for transcription admission; background clips do not.
   * Each is answered once, with null when it was not transcribed.
   */
  #transcribeClip(
    host: QuickChatHostGeneration,
    clipId: string,
    audioInput: unknown,
    waitForSlot: boolean
  ) {
    if (!REQUEST_ID.test(clipId)) return;
    const answer = (text: string | null) =>
      this.#write(host, { clipId, text, type: "transcript" });
    if (typeof audioInput !== "string" || !audioInput) {
      answer(null);
      return;
    }
    this.#transcribe(
      new Uint8Array(Buffer.from(audioInput, "base64")),
      waitForSlot ? "quick_chat_send" : "dictation"
    ).then(
      (transcript) => answer(transcript.trim()),
      (error: unknown) => {
        log.warn(`A Quick Chat pause was not transcribed: ${errorMessage(error)}`);
        answer(null);
      }
    );
  }

  /** Queue prepared words. The first unfinished Return owns the next send. */
  #queue(
    requestId: string,
    id: string,
    text: string,
    epoch: number,
    host?: QuickChatHostGeneration
  ) {
    const row = this.#tasks.get(id);
    if (!row || epoch !== this.#epoch) return;
    if (Buffer.byteLength(text) > QUICK_CHAT_TEXT_MAX_BYTES) {
      this.#requests.delete(requestId);
      this.#fail(id, requestId, text, "too_long");
      if (host) this.#answer(host, requestId, false, "The words are too long to send.");
      return;
    }
    if (!row.workspace) {
      const target = this.#target();
      if (target === LOST) {
        this.#refuseLost(id, requestId, text, host);
        return;
      }
      if (!target) {
        this.#waitForWorkspace(id, row, { requestId, text, epoch, host });
        return;
      }
      row.workspace = target;
    }
    row.ready = { requestId, text, epoch, host };
    this.#drain();
  }

  #drain() {
    if (this.#sending) return;
    const next = [...this.#tasks].find(([, row]) => row.provisional);
    if (!next) return;
    const [id, row] = next;
    const send = row.ready;
    // A later transcript cannot overtake an earlier Return still being prepared.
    if (!send || row.preparing || row.unplaced) return;
    this.#sending = id;
    row.ready = undefined;
    const { requestId, text, epoch, host } = send;
    const params = {
      client_request_id: requestId,
      text,
      ...(row.workspace ? { workspace: row.workspace } : {}),
    };
    // The send puts these words in the message Home already shows, so it goes after the calls that showed it.
    const shown = row.shownInHome;
    // Keep cleanup ownership until the core has completed the send.
    (shown
      ? shown.then(() =>
          epoch === this.#epoch
            ? this.#sendMessage(params)
            : Promise.reject(new Error("The session ended before the send."))
        )
      : this.#sendMessage(params)
    ).then(
      (message) => {
        if (epoch !== this.#epoch) return;
        this.#requests.delete(requestId);
        this.#sending = undefined;
        row.shownInHome = undefined;
        row.provisional = false;
        row.messageId = message.message_id;
        row.item = {
          ...row.item,
          conversationId: message.conversation_id,
          groupId: message.group_id,
          workspaceId: message.workspace_id,
          status: "sent",
          subtitle: this.#subtitle(row),
        };
        this.#followTasks();
        this.#publish();
        if (host) this.#answer(host, requestId, true);
        this.#drain();
      },
      (error: unknown) => {
        if (epoch !== this.#epoch) return;
        this.#requests.delete(requestId);
        this.#sending = undefined;
        log.warn(`Quick Chat could not send its message: ${errorMessage(error)}`);
        this.#fail(id, requestId, text, failureOf(error));
        if (host) this.#answer(host, requestId, false, errorMessage(error));
      }
    );
  }

  /** The send's row stays, as a failed send of this moment, until a click. */
  #fail(id: string, requestId: string, text: string, reason: SendFailure) {
    // The row is there: only the session's end takes a send under way out, and that is another epoch.
    const task = this.#tasks.get(id)!;
    task.provisional = false;
    task.ready = undefined;
    task.failed = { reason, requestId, text };
    this.#failInHome(task);
    task.item = {
      ...task.item,
      status: "failed",
      subtitle: this.#subtitle(task),
      updatedAt: this.#clock.now(),
    };
    this.#publish();
    this.#drain();
  }

  /**
   * A retryable send goes out again with the same words and id; a refusal is dismissed.
   */
  #clickedFailed(id: string, task: MainTask, failed: FailedSend) {
    if (failed.reason !== "retryable") {
      this.#tasks.delete(id);
      this.#publish();
      return;
    }
    // An explicit retry joins after sends already waiting, with its original identity.
    this.#tasks.delete(id);
    this.#tasks.set(id, task);
    const requestId = failed.requestId;
    this.#requests.add(requestId);
    task.requestId = requestId;
    task.provisional = true;
    task.failed = undefined;
    task.item = {
      ...task.item,
      status: "in_progress",
      subtitle: this.#sendingLabel(),
      updatedAt: this.#clock.now(),
    };
    this.#publish();
    this.#queue(requestId, id, failed.text, this.#epoch);
  }

  #answer(
    host: QuickChatHostGeneration,
    requestId: string,
    ok: boolean,
    message?: string
  ) {
    this.#write(host, {
      ...(message ? { message: message.slice(0, RESULT_MESSAGE_LENGTH) } : {}),
      ok,
      requestId,
      type: "result",
    });
  }

  #write(host: QuickChatHostGeneration, command: HostCommand) {
    if (this.#host !== host || host.child.killed || !host.child.stdin.writable) return;
    try {
      host.child.stdin.write(`${JSON.stringify(command)}\n`);
    } catch (error) {
      log.warn(`QuickChatHost could not be written to: ${errorMessage(error)}`);
    }
  }

  #follow(list: ProductInboxListResult) {
    this.#list = list;
    if (this.#followTasks()) this.#publish();
  }

  /**
   * The workspaces changed: the helper's target follows, rows show their
   * workspace's name, and a send waiting for the list goes where it says.
   */
  #followWorkspaces(value: WorkspacesValue) {
    this.#workspaces = value;
    if (this.#tasks.size > 0) this.#publish();
    if (value.status !== "ready") return;
    for (const [id, task] of this.#tasks) {
      const unplaced = task.unplaced;
      if (!unplaced) continue;
      const target = this.#target();
      if (!target) continue;
      unplaced.cancelTimer();
      task.unplaced = undefined;
      if (target === LOST) {
        this.#refuseLost(id, unplaced.requestId, unplaced.text, unplaced.host);
        continue;
      }
      task.workspace = target;
      this.#queue(unplaced.requestId, id, unplaced.text, unplaced.epoch, unplaced.host);
    }
  }

  /**
   * Where a send goes: the workspace the app works in; LOST when it is a team
   * workspace the account no longer has (it goes to no other); undefined while
   * the list is not read.
   */
  #target(): string | typeof LOST | undefined {
    const value = this.#workspaces;
    if (value?.status !== "ready") return undefined;
    if (value.lost) return LOST;
    return value.activeWorkspaceId ?? undefined;
  }

  /** The send's workspace is gone: it fails for good, and its words go nowhere else. */
  #refuseLost(
    id: string,
    requestId: string,
    text: string,
    host: QuickChatHostGeneration | undefined
  ) {
    const task = this.#tasks.get(id);
    if (task?.preparing) {
      task.preparing.cancelTimer();
      task.preparing = undefined;
    }
    this.#requests.delete(requestId);
    this.#fail(id, requestId, text, "lost");
    if (host)
      this.#answer(
        host,
        requestId,
        false,
        "The company workspace is no longer available."
      );
  }

  /**
   * A ready send without a workspace waits for the list, then keeps its current
   * focus or first workspace for every retry. If no workspace becomes known
   * within the deadline, the row becomes retryable.
   */
  #waitForWorkspace(
    id: string,
    task: MainTask,
    send: {
      requestId: string;
      text: string;
      epoch: number;
      host: QuickChatHostGeneration | undefined;
    }
  ) {
    const cancelTimer = this.#clock.setTimer(UNPLACED_TIMEOUT_MS, () => {
      if (this.#tasks.get(id) !== task || !task.unplaced) return;
      task.unplaced = undefined;
      this.#requests.delete(send.requestId);
      this.#fail(id, send.requestId, send.text, "retryable");
      if (send.host)
        this.#answer(
          send.host,
          send.requestId,
          false,
          "Quick Chat has no workspace yet."
        );
    });
    task.unplaced = { ...send, cancelTimer };
  }

  /**
   * A sent message that the Router answered with a Task becomes that Task: the
   * row keeps its id and place, and shows the Task's title and progress (the
   * Notch shows the renderer's row of the Task in its place). The row leaves when
   * the list says the Task stopped running, as the renderer's rows do. A Task
   * the list does not hold, such as one of another workspace, leaves the row as
   * it is. Returns whether a row changed.
   */
  #followTasks() {
    const items = this.#list?.items;
    if (!items) return false;
    let changed = false;
    for (const [id, row] of this.#tasks) {
      if (!row.messageId) continue;
      const task = row.taskId
        ? items.find((item) => item.id === row.taskId)
        : items
            .filter(
              (item) =>
                item.kind === "agent_task" && item.parentMessageId === row.messageId
            )
            .toSorted((a, b) => a.updatedAt - b.updatedAt)[0];
      if (!task) continue;
      if (task.statusBucket !== "in_progress") {
        this.#tasks.delete(id);
        changed = true;
        continue;
      }
      const subtitle = selectNotchProgress({
        latestAgentText: task.latestAgentText,
        title: task.title,
      });
      const progressText = subtitle || undefined;
      if (
        row.taskId === task.id &&
        row.item.title === task.title &&
        row.item.status === "in_progress" &&
        row.item.subtitle === subtitle &&
        row.item.progressText === progressText
      )
        continue;
      row.taskId = task.id;
      const { progressText: _prev, ...itemRest } = row.item;
      row.item = {
        ...itemRest,
        ...(progressText ? { progressText } : {}),
        conversationId: task.conversationId,
        groupId: task.groupId,
        workspaceId: task.workspaceId,
        status: "in_progress",
        subtitle,
        title: task.title,
        updatedAt: Math.max(row.item.updatedAt, task.updatedAt),
      };
      changed = true;
    }
    return changed;
  }

  #publish(options: { notify?: boolean } = {}) {
    this.#bound();
    const locale = readMainLocale(this.#locale);
    this.#notch.setMainTasks(
      [...this.#tasks.values()].map((task) => {
        const wsId =
          task.workspace ??
          (task.failed?.reason === "lost" ? this.#workspaces?.lost?.id : undefined);
        if (task.taskId && !task.provisional && !task.failed) {
          const wsCount =
            this.#workspaces?.status === "ready"
              ? this.#workspaces.workspaces.length + (this.#workspaces.lost ? 1 : 0)
              : 0;
          const ws = wsCount >= 2 ? workspaceIn(this.#workspaces, wsId) : undefined;
          const name = ws ? workspaceLabel(ws, "").trim() : "";
          if (!name) return { ...task.item, standsFor: task.taskId };
          if (!task.item.subtitle) {
            return { ...task.item, standsFor: task.taskId, subtitle: name };
          }
          if (task.item.subtitle === name) {
            const { progressText: _prev, ...itemRest } = task.item;
            return { ...itemRest, standsFor: task.taskId, subtitle: name };
          }
          return {
            ...task.item,
            standsFor: task.taskId,
            subtitle: labeled(name, task.item.subtitle, locale),
          };
        }
        // With several workspaces, each row says which one it went to.
        const label = mainWorkspaceLabel(this.#workspaces, wsId, locale);
        const item = label
          ? { ...task.item, subtitle: labeled(label, task.item.subtitle, locale) }
          : task.item;
        return task.taskId ? { ...item, standsFor: task.taskId } : item;
      }),
      options
    );
  }

  /**
   * Of the messages sent, the newest NOTCH_TASK_LIST_LENGTH stay; of the failed
   * sends, the newest MAX_FAILED_SENDS. Every send under way stays.
   */
  #bound() {
    this.#keepNewest(
      (task) => !task.provisional && !task.failed,
      NOTCH_TASK_LIST_LENGTH
    );
    this.#keepNewest((task) => task.failed !== undefined, MAX_FAILED_SENDS);
  }

  #keepNewest(of: (task: MainTask) => boolean, count: number) {
    // Newest first; among rows of one moment, the one added last.
    const rows = [...this.#tasks]
      .filter(([, task]) => of(task))
      .toReversed()
      .toSorted(([, a], [, b]) => b.item.updatedAt - a.item.updatedAt);
    for (const [id] of rows.slice(count)) this.#tasks.delete(id);
  }

  #sendingLabel() {
    return messages.quick_chat_sending({}, { locale: readMainLocale(this.#locale) });
  }

  /** The line under a row's title: delivery in progress, sent, its Task running, or the failure reason. */
  #subtitle(task: MainTask) {
    const locale = { locale: readMainLocale(this.#locale) };
    switch (task.failed?.reason) {
      case "retryable":
        return messages.quick_chat_task_failed({}, locale);
      case "too_long":
        return messages.quick_chat_task_too_long({}, locale);
      case "budget":
        return messages.quick_chat_task_budget({}, locale);
      case "budget_member_cap":
        return messages.billing_team_member_cap_title({}, locale);
      case "budget_team_pool":
        return messages.billing_team_pool_exhausted_title({}, locale);
      case "refused":
        return messages.quick_chat_task_refused({}, locale);
      case "lost":
        return messages.quick_chat_task_workspace_lost({}, locale);
      case undefined:
        if (task.provisional) return this.#sendingLabel();
        if (task.taskId) return task.item.subtitle;
        return task.messageId ? messages.quick_chat_sent({}, locale) : "";
    }
  }

  /**
   * A sent message opens Home in the workspace it was sent to; once the Router
   * made a Task of it, the row opens that Task's chat, as a click on the
   * renderer's Task rows does. A failed row retries or dismisses. The renderer
   * owns clicks on its own Task rows.
   */
  #notchEvent(event: NotchHostEvent) {
    if (event.type !== "action" || event.payload?.action !== "task:open") return;
    const id = event.payload.value;
    const task = id ? this.#tasks.get(id) : undefined;
    if (!id || !task || task.provisional || !this.#notch.showsMainTask(id)) return;
    if (task.failed) {
      this.#clickedFailed(id, task, task.failed);
      return;
    }
    Promise.resolve(this.#notch.close()).catch(() => undefined);
    const { conversationId, groupId, workspaceId } = task.item;
    // The main window switches to the workspace the message went to only now, on this click: Quick Chat's target
    // changed nothing in it. Home's chat resolver and the Task's route get the workspace too.
    void this.#selectWorkspace(workspaceId)
      .catch((error: unknown) => {
        log.warn(
          `Quick Chat could not select its message's workspace: ${errorMessage(error)}`
        );
      })
      .then(() =>
        this.#openRoute(
          task.taskId
            ? `/inbox/${[workspaceId, groupId, conversationId].map(encodeURIComponent).join("/")}`
            : `/?workspace=${encodeURIComponent(workspaceId)}`
        )
      );
  }
}

/** The words as one line: every run of whitespace is one space. */
function oneLine(text: string) {
  return clip(text.replace(/\s+/gu, " ").trim());
}

/** At most the Notch's title length, never ending in half a surrogate pair. */
function clip(text: string) {
  if (text.length <= TITLE_LENGTH) return text;
  const head = text.slice(0, TITLE_LENGTH);
  return /[\uD800-\uDBFF]$/u.test(head) ? head.slice(0, -1) : head;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/** An ordinary message refusal never authorizes sending the words under a new id. */
function failureOf(error: unknown): SendFailure {
  const status = isRecord(error) && typeof error.status === "number" ? error.status : 0;
  if (status === 402) {
    const detail = isRecord(error) && isRecord(error.detail) ? error.detail : undefined;
    const scope =
      typeof detail?.exhaustion_scope === "string"
        ? detail.exhaustion_scope
        : undefined;
    if (scope === "team_member_cap") return "budget_member_cap";
    if (scope === "team_pool_exhausted" || scope === "org_spend_cap_exceeded")
      return "budget_team_pool";
    return "budget";
  }
  if (status >= 400 && status < 500) return "refused";
  return "retryable";
}

function quickChatHostEnvironment(
  platform: NodeJS.Platform,
  source = process.env
): NodeJS.ProcessEnv {
  const environment: NodeJS.ProcessEnv = {};
  const keys =
    platform === "win32" ? WINDOWS_ENVIRONMENT_KEYS : QUICK_CHAT_ENVIRONMENT_KEYS;
  for (const key of keys) {
    const value = source[key];
    if (value !== undefined) environment[key] = value;
  }
  return environment;
}

function defaultSpawnQuickChatHost(
  executablePath: string,
  environment: NodeJS.ProcessEnv,
  args: readonly string[]
) {
  return spawn(executablePath, args, {
    cwd: dirname(executablePath),
    env: environment,
    stdio: ["pipe", "pipe", "pipe"],
  });
}
