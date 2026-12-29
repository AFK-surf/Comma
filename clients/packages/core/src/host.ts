// What differs per platform, as Effects. Electron's host (hosts/node.ts) runs in a utility process: its requests go to
// Main, which adds the bearer it alone holds (the `/v1` proxy), its database is node:sqlite. The web's (hosts/web.ts)
// runs in a dedicated worker: its requests carry the session cookie, which JavaScript cannot read, and its database
// is SQLite's WASM build on OPFS. Tests use testing/index.ts's FakeHost. No session credential reaches the core: a
// request names the session it belongs to, and the host refuses it once that session is not the current one; the
// session lifecycle the core runs names the host's credentials by reference only (`BearerVault`). Waiting is not the
// host's: the core sleeps on Effect's Clock.
import {
  HostError,
  type ClientId,
  type CoreMessage,
  type Sql,
  type SqlError,
} from "@comma/core-kernel";
import type { SessionLifecycleSnapshot } from "@comma/session-contract";
import type { Effect, Scope } from "effect";
import type { DriveEntry, StationVia } from "./contract.ts";
import type { AbuseChallenge, NativeAbuseProof } from "./session/abuse.ts";
import type {
  AppleGrant,
  AppRelease,
  AppUpdateStatus,
  BearerVault,
  BearerVaultChange,
  ChatPickAnswer,
  ChatPickRequest,
  CredentialRef,
  GoogleGrant,
  ClientKind,
  ClientPlatform,
  MeetingAnswer,
  MeetingEvent,
  MeetingOp,
  MeetingOps,
  SavedStream,
  SessionAuthorityResume,
  VoiceCallSocketEvent,
  VoiceCallSocketOp,
} from "./hosts/utility-protocol.ts";

export type {
  AppleGrant,
  AppRelease,
  AppUpdateStatus,
  ClientKind,
  ClientPlatform,
  BearerCredential,
  BearerVault,
  BearerVaultChange,
  ChatPickAnswer,
  ChatPickedItem,
  ChatPickRequest,
  CredentialRef,
  GoogleGrant,
  SessionAuthorityResume,
  MeetingAnswer,
  MeetingCaptureState,
  MeetingEvent,
  MeetingFailure,
  MeetingLocalFile,
  MeetingOp,
  MeetingOps,
  MeetingPreferences,
  MeetingPresenceMeeting,
  MeetingPresenceState,
  MeetingRecording,
  SavedStream,
  VoiceCallSocketEvent,
  VoiceCallSocketOp,
} from "./hosts/utility-protocol.ts";

/** The session a request belongs to (no credential in it). */
/** Where Main reads a file's bytes: the API's GET `path` under the session `lease`, or a signed `url` (no credential). */
export type FileRead = { path: string; lease: SessionLease } | { url: string };
/**
 * Where a stream's bytes are read: as a file read (`FileRead`), or by the core (`core`, its `fileSource` as JSON: a file
 * of a Task a station hosts, which only the core reaches), which Main asks for each range (`files.readRange`).
 */
export type StreamRead = FileRead | { core: string };

export interface SessionLease {
  audience: string;
  authorityInstanceId: string;
  generation: number;
  sessionId: string;
}

export interface ApiRequest {
  method: string;
  /** From `/v1`, with its query. */
  path: string;
  headers: [string, string][];
  body: Uint8Array | null;
  /**
   * The body is the bytes of this file a pick left with the host (`lfi1_…`), read as the request sends them, so the
   * file is never held whole (`body` is then null). Only a host that `uploadsLocalFiles` is given one.
   */
  localFileRef?: string;
  /** The session it is made for: refused by the host when that is not the current one. */
  lease: SessionLease;
}

export interface ApiResponse {
  status: number;
  headers: [string, string][];
  body: Uint8Array;
}

/** The next piece of what streams: null once it ended. */
export type Pull<A> = { readonly take: Effect.Effect<A | null, HostError> };

/** A response whose body arrives in chunks (an event stream). */
export interface StreamResponse {
  status: number;
  headers: [string, string][];
  body: Pull<Uint8Array>;
}

export interface LegacyWorkspaceTasks {
  workspace: { id: string; group_id: string; name: string };
  /** The conversations as the server answered them, newest first. */
  conversations: unknown[];
}

/**
 * A request to the session lifecycle's auth endpoints (`/v1/comma/auth/*`, and the guest import): no lease, as it is
 * what makes or ends a session. The Cookie goes with it (`credentials: include`); `expectedSessionId` is the session
 * the lifecycle believes the Cookie names (`none`, `unknown`, or an id), sent in `authHeaders`.
 */
export interface AuthRequest {
  method: "GET" | "POST";
  path: string;
  headers: [string, string][];
  body: Uint8Array | null;
  /** Public unauthenticated endpoint: omit cookies, session headers, and referrers. */
  anonymous?: true;
  /** The Cookie transport (the web): the session the Cookie is expected to name. */
  expectedSessionId?: string;
  /**
   * The bearer transport (Electron): which credential the host attaches, by its reference (`BearerVault`). None: the
   * request carries no credential (a sign-in).
   */
  credential?: CredentialRef;
}

/** An auth request's headers as the server must see them: its own, and the Cookie transport's session headers. */
export function authHeaders(request: AuthRequest): [string, string][] {
  return [
    ...request.headers,
    ["x-comma-expected-auth-session-id", request.expectedSessionId ?? "none"],
    ["x-comma-session-lifecycle-version", "1"],
    ["x-comma-session-transport", "cookie"],
  ];
}

/** What a host has not got at all (a browser without Web Locks). */
export class HostUnsupported extends HostError {}

/** A BroadcastChannel: what is posted reaches the other contexts that opened the same name, not this one. */
export interface HintChannel {
  post(message: unknown): void;
  listen(listener: (message: unknown) => void): () => void;
  close(): void;
}

/** What the web session lifecycle coordinates with besides its requests (all of it works in a worker). */
export interface WebSessionPorts {
  /** The Comma API's origin: the session's audience, and the name of its lock, channel and record. */
  readonly apiOrigin: string;
  /** The browser's user agent (the sign-in requests say the platform). */
  readonly userAgent: string;
  /**
   * Waits for the exclusive Web Lock `name` and answers its release. Interrupted, it stops waiting. Fails
   * `HostUnsupported` where there are no Web Locks.
   */
  lock(name: string): Effect.Effect<() => void, HostError>;
  /** The BroadcastChannel `name`. */
  channel(name: string): HintChannel;
  /** SHA-256 of each input's UTF-8 bytes, in order (the guest proof of work). */
  sha256(inputs: readonly string[]): Effect.Effect<Uint8Array[], HostError>;
}

/**
 * What the bearer session lifecycle needs of its host besides `authFetch`: Electron's Main (over the utility process),
 * or the Android app.
 */
export interface BearerSessionPorts {
  /** The Comma API's origin: the only audience whose credentials are used. */
  readonly apiOrigin: string;
  /** The kind of client the sign-in requests name (Electron unless given). */
  readonly clientKind?: ClientKind | undefined;
  /** The operating system the sign-in requests name. */
  readonly clientPlatform: ClientPlatform;
  /**
   * Where the host's gate is (the last snapshot the core before this one published, and the session its lease is
   * open for, or null): the core continues that authority, so a restart that finds the same session keeps its lease.
   */
  readonly resumed?: SessionAuthorityResume | undefined;
  /** The credential store, read again from its file. */
  readonly vault: Effect.Effect<BearerVault, HostError>;
  /**
   * Changes the credential store. `quarantine` answers whether it is queued; the others the store after the change,
   * or null when it changed under the core (nothing written). Fails when the write's outcome is unknown.
   */
  change(
    change: BearerVaultChange
  ): Effect.Effect<BearerVault | boolean | null, HostError>;
  /**
   * The snapshot the core publishes and the lease it gives with it (null: none). Told before any UI or request acts on
   * it: the host opens or closes its own gate (the `/v1` proxy, its native consumers) on it, in the order told.
   */
  gate(snapshot: SessionLifecycleSnapshot, lease: SessionLease | null): void;
  /**
   * The platform's Google sign-in (Main's OAuth window, Android's account chooser); interrupted, it closes. A host
   * without one (the iPhone) offers no Google sign-in.
   */
  google?(input: {
    clientId: string;
    nonce: string;
  }): Effect.Effect<GoogleGrant, HostError>;
  /** Tells the Google window how the sign-in ended (its success or failure page). */
  googleDone?(grant: string, ok: boolean): Effect.Effect<void>;
  /** The iPhone's Sign in with Apple sheet, for the server's client and nonce; interrupted, it closes. */
  apple?(input: {
    clientId: string;
    nonce: string;
  }): Effect.Effect<AppleGrant, HostError>;
  /** Mobile platform evidence for this exact server challenge; no account bearer is exposed. */
  abuseProof?(challenge: AbuseChallenge): Effect.Effect<NativeAbuseProof, HostError>;
  /** Mobile host digests for the bounded PoW solver. */
  sha256?(inputs: readonly string[]): Effect.Effect<Uint8Array[], HostError>;
  /** Native mobile's isolated hosted CAPTCHA page; interrupted, it closes. */
  captcha?(input: {
    url: string;
    challengeId: string;
  }): Effect.Effect<string | null, HostError>;
}

/** Whether the person is at this computer (Main reads the system's idle time and its windows and settings). */
export interface Presence {
  /** Seconds since the last keyboard or pointer input. */
  idleSeconds: number;
  /** A Router reply in Home reaches the person now: the main window is open and Router notifications are on. */
  homeRepliesShown: boolean;
}

/** The page a loopback listener shows the browser that came back to it. */
export type LoopbackPage = "received" | "denied" | "invalid";

/** A browser that came back to a loopback listener: the address it asked for, and the page it is shown. */
export interface LoopbackVisit {
  readonly url: string;
  /** Shows `page` (`received` 200, the others 400); done once the page went out. */
  reply(page: LoopbackPage): Effect.Effect<void>;
}

/** A listener on the loopback address, open while its scope is. */
export interface Loopback {
  /** The port it took (the one asked for, or the system's choice for 0). */
  readonly port: number;
  /**
   * The next GET of its path from `localhost:<port>` or `127.0.0.1:<port>`. Anything else (another path, method or
   * host) the listener answers itself, with a not-found page.
   */
  readonly next: Effect.Effect<LoopbackVisit, HostError>;
}

/** A request to a provider outside the Comma API: no credential, no cookie, no redirect followed. */
export interface ProviderRequest {
  url: string;
  method: "POST";
  headers: [string, string][];
  body: Uint8Array;
  /** The most bytes its answer may have: a longer one fails. */
  maxBytes: number;
}

/** `HostError.message` a `Host.readMediaUrl` implementation fails with when the response exceeds `maxBytes`. */
export const MEDIA_TOO_LARGE_ERROR = "media_too_large";

/** A credential-free GET of a signed media URL (`Host.readMediaUrl`), bounded to `maxBytes`. */
export interface MediaReadRequest {
  url: string;
  headers: [string, string][];
  /** The most bytes its answer may have: a longer one fails with `HostError(MEDIA_TOO_LARGE_ERROR)`. */
  maxBytes: number;
}

/** The desktop app's own updates (Electron: Main's Velopack feed). The core decides when to use them. */
export interface AppUpdatePorts {
  readonly status: Effect.Effect<AppUpdateStatus, HostError>;
  /** The newest release, or null when this one is current. */
  readonly check: Effect.Effect<AppRelease | null, HostError>;
  /** Downloads `release`: true once it is on disk. */
  download(release: AppRelease): Effect.Effect<boolean, HostError>;
  /** Told how far a download got, in percent (0–100), as it goes. */
  onProgress(listener: (percent: number) => void): () => void;
  /** Quits and restarts into a downloaded release: false when the platform could not start it. */
  apply(release: AppRelease): Effect.Effect<boolean, HostError>;
}

/**
 * What the desktop app offers the core besides requests (Electron): Main's (the person's presence, the system browser,
 * bringing the app to the front, the app's updates, the chat file picker) and its own process's (a loopback listener a browser returns to, a provider's
 * request). The web has none.
 */
export interface DesktopPorts {
  /** The app's URL scheme and product name, as a provider names this app. */
  readonly app: { urlScheme: string; productName: string };
  readonly presence: Effect.Effect<Presence, HostError>;
  /** Opens `url` in the system browser. */
  openExternal(url: string): Effect.Effect<void, HostError>;
  /** Brings the app to the front after a browser authorization (its return link). */
  readonly returnToApp: Effect.Effect<void>;
  /**
   * Main's file dialog on a window, for a chat intake the core opened (`ChatPickRequest`). Interrupted, Main registers
   * no more files for it (an open dialog stays until the person closes it).
   */
  pickAttachments(request: ChatPickRequest): Effect.Effect<ChatPickAnswer, HostError>;
  /**
   * Saves `content` into the Downloads folder as `fileName` (optionally inside
   * `relativeDir`): the saved file's opaque handle and the name it took, or
   * null when it could not be saved.
   */
  saveDownload(
    fileName: string,
    content: Uint8Array,
    relativeDir?: string
  ): Effect.Effect<{ downloadRef: string; fileName: string } | null, HostError>;
  /**
   * Allocates a unique directory inside the Downloads folder for a batch
   * download: its opaque handle (revealable in Finder/Explorer) and actual
   * directory name, or null when it could not be created.
   */
  allocateDownloadDir(
    folderName: string
  ): Effect.Effect<{ downloadRef: string; dirName: string } | null, HostError>;
  /**
   * Begins saving a file the core reads itself a part at a time (a file of a Task a station hosts) into the Downloads
   * folder as `fileName`: its `id`. `saveWrite` writes each part in order, once the one before it is written;
   * `saveClose` with `keep` puts the file in place (its opaque handle and the name it took, or null when it could not
   * be saved), without it leaves nothing of it.
   */
  saveOpen(fileName: string): Effect.Effect<{ id: number }, HostError>;
  saveWrite(id: number, bytes: Uint8Array): Effect.Effect<void, HostError>;
  saveClose(
    id: number,
    keep: boolean
  ): Effect.Effect<{ downloadRef: string; fileName: string } | null, HostError>;
  /**
   * A URL a window's media element reads a file from, in the ranges it asks for, typed `type`: the API's GET `path`,
   * to each read of which Main adds the credential of `lease` and which it refuses once that session is not the current
   * one, or a signed `url`, which Main reads with no credential. Open until `closeStream`.
   */
  openStream(input: StreamRead & { type: string }): Effect.Effect<string, HostError>;
  /** Main forgets a URL `openStream` gave. */
  closeStream(url: string): Effect.Effect<void, HostError>;
  /**
   * Saves a file into the Downloads folder as `fileName`, written as it arrives: the API's GET `path` read under
   * `lease`, or a signed `url`. The saved file's opaque handle and the name it took, the server's refusal (`status`,
   * `code`), or null when it could not be written.
   */
  saveStream(
    input: FileRead & { fileName: string }
  ): Effect.Effect<SavedStream, HostError>;
  /**
   * Listens on `127.0.0.1:<port>` (0: any free port) for GETs of `path`, with the pages of `source`'s sign-in. Fails
   * `authorization_port_in_use` when the port is taken.
   */
  listen(input: {
    port: number;
    path: string;
    source: "subscription" | "byok";
  }): Effect.Effect<Loopback, HostError, Scope.Scope>;
  providerFetch(request: ProviderRequest): Effect.Effect<ApiResponse, HostError>;
  /** SHA-256 of `input`'s UTF-8 bytes. */
  sha256(input: string): Effect.Effect<Uint8Array, HostError>;
  /** The app's own updates (none: this app does not update itself). */
  readonly updates?: AppUpdatePorts;
}

/**
 * Electron's meeting recorder parts in Main: the audio capture and its recorder window, meeting presence, the local
 * file store and Drive. The core decides (meeting-recorder.ts); Main tells it what it sees and does what it says.
 */
export interface MeetingPorts {
  /** A command for Main: its answer, or a failure Main named; fails when Main could not answer at all. */
  command<O extends MeetingOp>(
    op: O,
    input: MeetingOps[O]["input"]
  ): Effect.Effect<MeetingAnswer<O>, HostError>;
  /** What Main saw, from now on (Main tells it again after the core restarts). */
  listen(listener: (event: MeetingEvent) => void): void;
}

/**
 * The `comma.voice.v1` socket of the desktop's voice call (voice-call.ts), held by Main: it carries the voice key, the
 * call's audio goes between it and the window's speaker and microphone, and its text messages come to the core.
 */
export interface VoiceCallPorts {
  command(op: VoiceCallSocketOp): void;
  /** What the socket did, from now on. */
  listen(listener: (event: VoiceCallSocketEvent) => void): void;
}

export function header(
  response: { headers: [string, string][] },
  name: string
): string | undefined {
  const lower = name.toLowerCase();
  return response.headers.find(([k]) => k.toLowerCase() === lower)?.[1];
}

/** An image's bytes and media type. */
export interface ImageBytes {
  bytes: Uint8Array;
  mediaType: string;
}

/** An image file's bytes, name and media type. */
export interface NamedImageBytes extends ImageBytes {
  name: string;
}

/** A space of this installation's Drive node, as the node keeps it beside what this install decided about it. */
export interface LocalDriveSpace {
  id: string;
  /** This install's own name for the space; empty when it goes by its id. */
  label: string;
  /** Whether the cluster's files for a space this node publishes are written into its folder as they appear. */
  autoAdopt: boolean;
  /** Where a replica materializes the space; empty when this node keeps no local copy of it. */
  checkoutPath: string;
  /** The local directory this node publishes the space from; empty for a replica. */
  sourcePath: string;
  sourcePaused?: boolean | undefined;
  /** Whether this node keeps a durable copy (a replica) of the space. */
  replica: boolean;
  /** Whether this node owns a source that accepts changes. */
  writable: boolean;
}

/** What the core reads of this installation's Drive node (Electron: the synchronicity daemon Main runs). */
export interface LocalDriveState {
  status: "unavailable" | "starting" | "ready" | "error";
  reason?: string | undefined;
  /** The space this install publishes from its local root. */
  defaultSpace: string;
  spaces: LocalDriveSpace[];
  /** This node's origin (`key:…` until a zone names it), and the trusted origins it knows, its own first. */
  origin: string;
  origins: string[];
  /** What this machine calls itself. */
  deviceName: string;
  /** The membership zone naming this node; empty while it is named by its key. */
  domain: string;
  /** The folder this install publishes its default space from. */
  localRoot: string;
  /** Bytes free to this account on the disk holding `localRoot`, as the system reads them; absent where unread. */
  localFreeBytes?: number | undefined;
  /** Paths kept on this device whatever retention says, as `<space>/<path>`. */
  pins: string[];
}

export interface LocalDriveListInput {
  space: string;
  policy: string;
  limit: number;
  cursor?: string | undefined;
  /** Only the entries under this path. */
  prefix?: string | undefined;
}

export interface LocalDriveListResult {
  entries: DriveEntry[];
  /** Empty at the end of the listing. */
  nextCursor: string;
}

/** One version of a path the cluster holds: who stands behind it, its content, its place in the node's order. */
export interface LocalDriveVersion {
  /** Origins asserting it, by prefix. */
  attestors: string[];
  /** `tombstone` for a deletion. */
  kind: string;
  /** Content root, hex; empty for a tombstone. */
  root: string;
  seq: number;
  size: number;
}

/** What changing the node does, op by op; each fails when the node refuses or is not running. */
export interface LocalDriveOps {
  versions: { input: { space: string; path: string }; result: LocalDriveVersion[] };
  /** At most 1 MiB of a version of a path (`policy`: `newest` or `origin=<id>`), and the object it came from. */
  read: {
    input: {
      space: string;
      path: string;
      policy: string;
      offset: number;
      length: number;
    };
    result: {
      content: Uint8Array;
      contentRoot: string;
      size: number;
      offset: number;
      eof: boolean;
    };
  };
  write: { input: { space: string; path: string; content: Uint8Array }; result: null };
  delete: { input: { space: string; path: string }; result: null };
  /** Takes the version `select` names into this device's folder; `skipped` when the node left the path alone. */
  adopt: {
    input: { space: string; path: string; select: string; automatic?: boolean };
    result: { skipped: boolean };
  };
  /** What taking the cluster's files for a whole space would do (`dryRun`), or did. */
  adoptTree: {
    input: { space: string; dryRun: boolean; replace: boolean };
    result: { adopt: number; current: number; differing: number; skipped: number };
  };
  pin: { input: { space: string; path: string; action: "add" | "rm" }; result: null };
  /** Publishes a local folder as a space. */
  sourceAdd: { input: { space: string; path: string }; result: null };
  sourceRemove: { input: { space: string }; result: null };
  /** Keeps a replica of a space at `checkoutPath`, or none (""). */
  replicaSet: { input: { space: string; checkoutPath: string }; result: null };
  setSpaceSettings: {
    input: { space: string; label?: string; syncEnabled?: boolean };
    result: LocalDriveState;
  };
  restart: { input: Record<string, never>; result: LocalDriveState };
  /** Names the node by the Workspace's zone; it restarts under it. */
  setDomain: { input: { domain: string }; result: LocalDriveState };
  /** The folder the person picked in the system's dialog; null when they dismissed it. */
  pickFolder: { input: Record<string, never>; result: string | null };
  /**
   * Streams a version of a path into the Downloads folder as `fileName`: the saved file's opaque handle and the name
   * it took, or null when it could not be saved.
   */
  saveDownload: {
    input: {
      space: string;
      path: string;
      policy: string;
      fileName: string;
      relativeDir?: string | undefined;
    };
    result: { downloadRef: string; fileName: string } | null;
  };
  /** Imports a file a window staged with Main (its opaque `ref`) into a space at `path`, streamed from disk. */
  importStaged: { input: { space: string; path: string; ref: string }; result: null };
  /** Main forgets staged files: nothing will import them again. */
  releaseStaged: { input: { refs: string[] }; result: null };
}

export type LocalDriveOp = keyof LocalDriveOps;

/** This installation's Drive node: its state, a space's listing by pages, its changes, and when its files changed. */
export interface LocalDrivePorts {
  readonly state: Effect.Effect<LocalDriveState, HostError>;
  list(input: LocalDriveListInput): Effect.Effect<LocalDriveListResult, HostError>;
  run<O extends LocalDriveOp>(
    op: O,
    input: LocalDriveOps[O]["input"]
  ): Effect.Effect<LocalDriveOps[O]["result"], HostError>;
  /** Told when the node's files changed (a burst of commits tells many times). */
  onChange(listener: () => void): () => void;
}

/** A request to a station over its direct connection: an admin API path (`/sessions`, `/threads/7/entries`). */
/** How the core names a station to its links: that station in one workspace, whose credential it goes by. */
export const stationLink = (workspace: string, station: string) =>
  `${station}@${workspace}`;

export interface StationRequest {
  method: string;
  path: string;
  headers: [string, string][];
  /** The request's bytes, or as they come for as long as the request is open (a screen's view). */
  body: Uint8Array | AsyncIterable<Uint8Array> | null;
}

/**
 * This device's endpoint on the mesh (`comma/mesh/1`, the `@comma/mesh` package), open while its scope is: one
 * connection per station, opened by the first request or `connect` and again after it went. A station is named by
 * its endpoint id.
 */
/**
 * Whether a station link's failure is the station refusing the member credential it was given (the mesh's
 * `unauthorized`, which a failure's message begins with: hosts/mesh.ts). Read from the message, which is what a
 * recorded host keeps of a failure.
 */
export const stationRefused = (failure: HostError): boolean =>
  failure.message.startsWith("unauthorized: ");

/** Where a station's endpoint may be reached, as the control plane says while it is online. */
export interface StationReach {
  relayUrl: string | null;
  addrs: readonly string[];
}

/** Comma's client relay socket for a workspace's Group: where it is, and the single-use ticket that opens it. */
export interface StationRelayTicket {
  url: string;
  ticket: string;
}

export interface StationLinks {
  /** This device's endpoint id: the device a member credential names. */
  readonly id: string;
  /**
   * The member credential `station` is given from now on: at its next hello, and when it says the one it has
   * expired. The core keeps it fresh before each connection and request, and gives a new one when the station
   * refuses the one it kept (`stationRefused`).
   */
  credential(station: string, credential: string): void;
  /**
   * Where `station` may be found, as the control plane last said (its home relay and direct addresses): hints for its
   * next connection. The station is still known by its key; without hints the endpoint finds it by id.
   */
  reach(station: string, reach: StationReach): void;
  /**
   * Connects to `station` (its hello answered), or finds the connection open. What it succeeds with ends when that
   * connection closes.
   */
  connect(station: string): Effect.Effect<Effect.Effect<void>, HostError>;
  /**
   * Opens a new connection to `station` beside the open one, which carries nothing though it is still open (the
   * station's process was killed and started again), and puts it in that one's place, closing the old (what was on it
   * fails). `wanted` is asked once the new one opened; false keeps the old one. True when it was replaced; false when
   * none was open, none opened, or it was not wanted. Absent: the host cannot (each connection then lasts until its
   * own idle timeout).
   */
  refresh?(station: string, wanted: () => boolean): Effect.Effect<boolean, HostError>;
  /**
   * Asks `station` on the open connection whether it is still there: succeeds once the question is written (a stream
   * to write it on may be a while coming), with what waits for its answer: true once the station answered, false once
   * the connection went. A station gone with the connection still open answers nothing; the caller gives it up after
   * its own while. Absent: the host cannot.
   */
  ping?(station: string): Effect.Effect<Effect.Effect<boolean>, HostError>;
  /** Closes the open connection to `station`, given up on: the next `connect` opens another. */
  drop?(station: string): Effect.Effect<void>;
  /** One request; its body arrives as it comes, open while the scope is. */
  request(
    station: string,
    request: StationRequest
  ): Effect.Effect<StreamResponse, HostError, Scope.Scope>;
  /**
   * How the open connection to `station` runs once that is not `last`: at once when it differs already, else at its
   * next change; `closed` when none is open or once it went. Null: the endpoint does not say.
   */
  nextVia(
    station: string,
    last: StationVia | null
  ): Effect.Effect<{ via: StationVia | null; closed: boolean } | null, HostError>;
  /**
   * Carries this device's packets to `workspace`'s stations through Salix, the relay of last resort, on the socket
   * `ticket` opens: it succeeds once Salix took this endpoint's id there, with what ends when the socket closes, and
   * the socket closes with the scope. Absent: the endpoint is not reached through Salix.
   */
  relay?(
    workspace: string,
    ticket: StationRelayTicket
  ): Effect.Effect<Effect.Effect<void>, HostError, Scope.Scope>;
  /** The device is awake again (`MeshEndpoint.networkChange`). Absent: the endpoint needs no telling. */
  networkChange?(): Effect.Effect<void>;
}

/** Direct connections to stations (Electron's host: iroh). A host without them reaches no station. */
export interface StationMeshPorts {
  /** Binds this device's endpoint with `secretKey` (32 bytes, kept by the core) and the relays and order of ways the control plane named. */
  open(input: {
    secretKey: Uint8Array;
    relays: readonly string[];
    routePolicy?: string | undefined;
  }): Effect.Effect<StationLinks, HostError, Scope.Scope>;
  /**
   * The core keeps every station of the signed-in account's workspaces linked, shown or not (stations/always.ts). A
   * host that is plugged in and stays on (the desktop app) says so.
   */
  readonly alwaysLinked?: boolean;
  /**
   * Also keeps a connection to the desktop stations of the person's own computers in each shown workspace, and views
   * their screens over it (screen-views.ts): every app with the mesh. They are in no roster: the Devices list names
   * them.
   */
  readonly ownComputers?: boolean;
  /** Stations are reached through Salix alone (Settings › Debug, to test that path): no other way is tried. */
  readonly salixOnly?: boolean;
}

/**
 * Files downloaded to the host's own storage, each under a path the core names (`<account>/<file>`, relative to the
 * host's download directory). The bytes go from the network to the file inside the host; the core decides what is
 * read, when, what is kept, and whether it is the file it asked for. Every answer is JSON, so a record can replay it.
 */
export interface DownloadPorts {
  /**
   * Makes `request` (the session's credential added, as `fetch` does). A 200 begins a download to `path` (its `id`);
   * any other status opens none.
   */
  open(
    request: ApiRequest,
    path: string
  ): Effect.Effect<{ id: number; status: number; total: number | null }, HostError>;
  /**
   * Direct credential-free GET of a blob-store signed media URL (`downloads.start`), streaming straight to `path`
   * without routing bytes through the Comma API server. Absent on hosts that cannot open external signed URLs.
   */
  openUrl?:
    | ((
        url: string,
        path: string,
        lease: SessionLease
      ) => Effect.Effect<
        { id: number; status: number; total: number | null },
        HostError
      >)
    | undefined;
  /**
   * Writes what arrives: how much is written so far, or, once the body is whole, the file put in place of what was at
   * its path, with its size and SHA-256 (lower-case hex).
   */
  step(
    id: number
  ): Effect.Effect<{ received: number } | { size: number; sha256: string }, HostError>;
  /** Gives a download up: nothing of it stays. */
  close(id: number): Effect.Effect<void, HostError>;
  /**
   * Begins writing a file the core reads itself a part at a time (a file of a Task a station hosts) to `path`: its
   * `id`. `append` writes each part in order (how much is written so far); `finish` puts the file in place of what was
   * at its path, as a download's is (its size and SHA-256, lower-case hex); `close` gives it up.
   */
  create(path: string): Effect.Effect<{ id: number }, HostError>;
  append(id: number, bytes: Uint8Array): Effect.Effect<{ received: number }, HostError>;
  finish(id: number): Effect.Effect<{ size: number; sha256: string }, HostError>;
  /** Removes `path`: a file, or a directory with all under it. */
  remove(path: string): Effect.Effect<void, HostError>;
  /** Removes every top-level directory but `keep` (an account's); everything when it is null. */
  retain(keep: string | null): Effect.Effect<void, HostError>;
}

/**
 * What brings this device's app back to a new install's state (the core's `app.reset`): the core's data, then the
 * host's own part.
 */
export interface ResetPorts {
  /** Deletes every value and every database the core keeps on this device (the core let its databases go first). */
  readonly clear: Effect.Effect<void, HostError>;
  /**
   * The host's own part, after `clear`: its state back to a new install's, and a new core in place of this one
   * (Electron: Main closes its windows and services, deletes what they keep and starts them again as at launch, with
   * a new core process). It does not return to a core whose process ends with it.
   */
  readonly restart: Effect.Effect<void, HostError>;
}

/** What the core's requests say about the app making them (`x-comma-client`). */
export interface ClientIdentity {
  readonly kind: ClientKind | "web";
  readonly platform: ClientPlatform;
  /** The app's version, where the host knows it. */
  readonly version?: string | undefined;
}

/**
 * A screen view's pictures to the app's decoder. `kind`: 1 an H.264 config, 2 an H.265 one (`bytes` its avcC or hvcC,
 * `width` and `height` the picture's), 3 a frame, 4 a key frame (`bytes` its access unit, `ts` its time). The app copies
 * `bytes` during the call.
 */
export interface ScreenFramePorts {
  frame(
    sink: number,
    kind: number,
    ts: number,
    width: number,
    height: number,
    bytes: Uint8Array
  ): void;
}

export interface Host {
  /** The app the core runs in, as its requests report it. A host without one reports only its capabilities. */
  readonly client?: ClientIdentity | undefined;
  /** Foreground BLE setup and secure revocation records. Unavailable on unsupported hosts. */
  readonly deviceSetup?: DeviceSetupPort;
  /** A request to the Comma API, with the session's credential added by the host. */
  fetch(request: ApiRequest): Effect.Effect<ApiResponse, HostError>;
  /**
   * A direct credential-free GET of a blob-store signed media URL (`files.read` / `files.readRange`), so attachment
   * bytes stream from object storage instead of passing through the Comma API server. Absent on hosts that cannot read
   * external signed URLs directly.
   */
  readMediaUrl?(request: MediaReadRequest): Effect.Effect<ApiResponse, HostError>;
  /**
   * Picks upload as they reach a draft, in parts read with `readLocalFile` (Electron, whose picks leave files with
   * Main; the phone apps, whose picks stay with the provider that gave them). `fetch` also sends a request's
   * `localFileRef` as its body.
   */
  readonly uploadsLocalFiles?: boolean;
  /**
   * `length` bytes from `offset` of a file a pick left with the app (its `localFileRef`): what goes up to a station,
   * a part at a time. Absent where the app cannot read its picks so.
   */
  readLocalFile?(
    ref: string,
    offset: number,
    length: number
  ): Effect.Effect<Uint8Array, HostError>;
  /** As `fetch`, its body read as it arrives, open while the scope is. */
  fetchStream(
    request: ApiRequest
  ): Effect.Effect<StreamResponse, HostError, Scope.Scope>;

  /** Small values kept on this device by key, whoever is signed in. */
  storageGet(key: string): Effect.Effect<Uint8Array | null, HostError>;
  storageSet(key: string, value: Uint8Array): Effect.Effect<void, HostError>;
  storageDelete(key: string): Effect.Effect<void, HostError>;

  /** A signed-in account's database by name, made empty if it is not there. Fails when it cannot be opened. */
  openDb(name: string): Effect.Effect<Sql, HostError | SqlError>;
  /** A database in memory, for an account whose file cannot be opened: kept this run only. */
  readonly memoryDb: Effect.Effect<Sql, HostError | SqlError>;
  /** An account's database gone (it signed out). */
  deleteDb(name: string): Effect.Effect<void, HostError>;

  /**
   * The Tasks a host kept before the core (Electron's `comma.sqlite`), per workspace, for an account: brought over once,
   * when the account's database is new. A host without one has none.
   */
  legacyTasks?(
    audience: string,
    userId: string
  ): Effect.Effect<LegacyWorkspaceTasks[], HostError>;

  /**
   * An image the server gave, drawn again by the platform's own decoder (Electron's Main, the web worker's
   * `createImageBitmap`) into a preview a UI may show: a UI never draws the server's bytes itself. A host without one
   * shows no previews of workspace images.
   */
  renderImagePreview?(input: ImageBytes): Effect.Effect<Uint8Array, HostError>;
  /** A HEIC/HEIF image as JPEG for an upload (macOS). A host without one refuses such files. */
  transcodeImage?(input: NamedImageBytes): Effect.Effect<NamedImageBytes, HostError>;
  /**
   * A request to the session lifecycle's auth endpoints, with the browser's session Cookie (`AuthRequest`). Only the
   * web's host has it: the core runs the session there (`sessionSource: "core"`).
   */
  authFetch?(request: AuthRequest): Effect.Effect<ApiResponse, HostError>;
  /** The web session lifecycle's lock, hint channel and digests (with `authFetch`). */
  readonly webSession?: WebSessionPorts;
  /** The Electron session lifecycle's credential store, gate and Google window (with `authFetch`): Main's. */
  readonly bearerSession?: BearerSessionPorts;
  /** The desktop app's ports (Electron's): none on the web. */
  readonly desktop?: DesktopPorts;
  /** Electron's meeting recorder parts (Main's). A host without them records no meetings. */
  readonly meeting?: MeetingPorts;
  /** The voice call socket (Main's, Electron only). A host without it makes no voice calls. */
  readonly voiceCall?: VoiceCallPorts;

  /** This installation's Drive node (drive-catalog.ts). Only Electron's host has one. */
  readonly localDrive?: LocalDrivePorts;

  /** Direct connections to stations (stations/). Only Electron's host has them. */
  readonly stationMesh?: StationMeshPorts;
  /**
   * Hands a screen view's pictures to the app's own decoder (the phones'): a view opened with a `sink` gives its configs
   * and frames here, as numbers and bytes, instead of as the call's progress (screen-views.ts).
   */
  readonly screenFrames?: ScreenFramePorts;
  /** Files of any size downloaded to the device's storage (downloads.ts). Only the Android app's host has them. */
  readonly downloads?: DownloadPorts;
  /** The platform's in-app purchases (billing.ts). Only a phone app that sells through its store has them. */
  readonly store?: StorePorts;

  /** Bringing the app back to a new install's state (`app.reset`). Only Electron's host has it. */
  readonly reset?: ResetPorts | undefined;

  randomBytes(buf: Uint8Array): void;

  /**
   * Resumes after the host's next turn (the event loop ran what else was waiting: a UI's messages, a host answer).
   * Long work yields with it, and work that gathers what one moment asks waits one. It is a host answer, so a recorded
   * run notes where each turn came between its inputs.
   */
  readonly yieldTurn: Effect.Effect<void>;

  /** Delivers a message to one connected UI. */
  emit(client: ClientId, message: CoreMessage): void;

  /**
   * Where the session comes from: `core`, the core runs the session lifecycle itself, with `authFetch` and the host's
   * ports: the web's (session/web-lifecycle.ts, `webSession`) or Electron's (session/electron-lifecycle.ts,
   * `bearerSession`); `host`, a test tells the core each change (`Core.observeSession`).
   */
  readonly sessionSource: "host" | "core";
}

/** A product as the device's store sells it: its price as the store words it for this person. */
export interface StoreProduct {
  id: string;
  displayPrice: string;
}

/** A transaction the store verified on the device. `id`: what the server reads it from the store by. */
export interface StoreTransaction {
  id: string;
  productId: string;
}

/**
 * What a purchase came to: paid (`transaction`, not yet finished), waiting for someone's approval (Ask to Buy, a
 * payment the bank holds), or given up by the person.
 */
export type StorePurchase =
  | { status: "purchased"; transaction: StoreTransaction }
  | { status: "pending" }
  | { status: "cancelled" };

/**
 * The platform's in-app purchases (StoreKit, Play Billing). The server records a transaction from the store's own
 * answer, then the core finishes it here: a transaction left unfinished is reported again (`unfinished`).
 */
export interface StorePorts {
  readonly provider: "apple" | "google";
  /** The products of `ids` the store sells; one it does not is left out. */
  products(ids: readonly string[]): Effect.Effect<StoreProduct[], HostError>;
  /** Buys a product for the Billing Account that `accountToken` names. */
  purchase(input: {
    productId: string;
    accountToken: string;
  }): Effect.Effect<StorePurchase, HostError>;
  /** The verified transactions not yet finished: paid, and perhaps not yet recorded. */
  readonly unfinished: Effect.Effect<StoreTransaction[], HostError>;
  finish(transaction: string): Effect.Effect<void, HostError>;
  /** Asks the store again for what this store account bought (restore purchases). */
  readonly sync: Effect.Effect<void, HostError>;
  /** Opens the store's own subscription management. */
  readonly manage: Effect.Effect<void, HostError>;
}

/** Native operations never pass through a renderer. Each setup has a fresh session locator. */
export interface DeviceSetupPort {
  call(
    op:
      | "start"
      | "next"
      | "stopScan"
      | "connect"
      | "read"
      | "notify"
      | "write"
      | "disconnect"
      | "close"
      | "records"
      | "put"
      | "remove",
    input: Record<string, unknown>
  ): Effect.Effect<unknown, HostError>;
}
