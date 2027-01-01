// What a UI sees of the core: its topics (what each one's value is) and its calls (what each takes and answers). The
// one source for both sides: the core checks what UIs send against it, and the React binding (@comma/core-client) is
// typed by it. No Effect and no zod here, so a UI package can import it.
import type { ScreenPosture, ScreenPostureId } from "./screen-postures.ts";
import type { TaskStatusBucket, VisibleTaskStatusBucket } from "@comma/i18n";
import type { RecommendationEnvelope } from "@comma/recommendation-contract";
import type {
  CommaConnectorToken,
  CommaConversation,
  CommaConversationKind,
  CommaConversationPreview,
  CommaDeviceInstall,
  ComputeLocalMapping,
  ComputeLocalWorkloadTarget,
  ComputeLocalWorkloads,
  ComputeRecoveredBinding,
} from "./comma/api-schemas.ts";
import type {
  ChatAssistantDraft,
  ChatCommandReceipt,
  ChatDeviceSetupOffer,
  ChatLeasedAttachInput,
  ChatLeasedAttachLocalFilesInput,
  ChatLeasedAttachLocalPathsInput,
  ChatLocalPathMode,
  ChatLeasedTarget,
  ChatMessage,
  ChatPendingSend,
  ChatReadGroupImageInput,
  ChatReleaseInput,
  ChatRetainInput,
  ChatRuntimeSnapshot,
  ChatSkill,
  ChatTarget,
  ChatTaskAction,
  ChatTaskActivity,
  ChatTaskRunChoice,
  ChatThreadScope,
  ChatThreadSummary,
  ChatWorkspaceResolution,
  ChatWorkspaceSkillsInput,
} from "@comma/chat-contract";
import type {
  SessionAbsenceExpectation,
  SessionAuthAttemptRef,
  SessionLifecycleExpectation,
  SessionLifecycleSnapshot,
  SessionOperationResult,
  SignedInSessionSnapshot,
  SignedOutSessionSnapshot,
  TerminalSessionSnapshot,
} from "@comma/session-contract";
import type { ConversationChannelState } from "./chat/model/conversationChannel.ts";

import type { TaskRef } from "./task-ref.ts";
export type { TaskRef } from "./task-ref.ts";

/** How a topic's params are kept (the kernel's ParamSpec): `req` must be given; `def` is "" when absent. */
type Param = readonly ["string", "req" | "def"];

/** Every topic, by name, with its params. */
export const TOPICS = {
  /**
   * This device's session as the core knows it: the core runs the session lifecycle (the web's and Electron's), so its
   * full snapshot (phase, principal, indeterminate problem), the sign-in under way and guest imports too.
   */
  session: {},
  /** The account's default workspace while it is provisioned (the onboarding waits for it). */
  onboardingWorkspace: {},
  /** The account's chat with Comma: its default workspace's Group chat, or with `workspace` that workspace's. */
  workspaceChat: { workspace: ["string", "def"] },
  /** The onboarding's apps step: the workspace's integrations, most-connected first. */
  onboardingApps: {},
  /** Concrete starter tasks for empty Router chat (computer-discovered when Desktop reported context, else task-first starters). */
  onboardingTasks: { workspace: ["string", "req"], locale: ["string", "def"] },
  /** A workspace's plugin catalog: `workspace`, or with none the one `prefer` names when it can have plugins, else the first that can. */
  plugins: { workspace: ["string", "def"], prefer: ["string", "def"] },
  /** An installed plugin's connections for this person, and an account confirmation under way. */
  pluginSources: { workspace: ["string", "req"], plugin: ["string", "req"] },
  /** An installed plugin's tool groups (the families of its MCP's tools) and which the workspace has on. */
  pluginToolGroups: { workspace: ["string", "req"], plugin: ["string", "req"] },
  /** The still.fail stations a plugin connected (`Plugin.stations`), each to disconnect on its own; checked every 2 s while any waits to connect, for at most 10 minutes. */
  pluginStations: { workspace: ["string", "req"], plugin: ["string", "req"] },
  /** The MCP servers a workspace connected by address. */
  mcpServers: { workspace: ["string", "req"] },
  /** What went wrong with an install the person started, to be said once, by one window (`plugin.notice.claim`). */
  pluginNotices: {},
  /** The App Store Connect plugin's account in `workspace`: connected or not, its apps and the default app. */
  ascStatus: { workspace: ["string", "req"] },
  /**
   * The launch readiness of the default app of `workspace`'s App Store Connect account: one line per view, each with
   * how it reads at a glance (`AscSummary`), in `locale` (`en` where empty), read while it shows.
   */
  ascSummary: { workspace: ["string", "req"], locale: ["string", "def"] },
  /**
   * One App Store Connect view of the sidebar (`AscViewName`) for `app` (the default app where empty), read while it
   * shows; `country` is the ASO market (`us` where empty).
   */
  ascView: {
    workspace: ["string", "req"],
    view: ["string", "req"],
    app: ["string", "def"],
    country: ["string", "def"],
  },
  /**
   * The App Store screenshots of `app` (the default app where empty) for one version (`version`, the one being
   * prepared where empty) and language (`locale`), by device: read while they show, and again after an upload or a
   * removal made from them.
   */
  ascScreenshots: {
    workspace: ["string", "req"],
    app: ["string", "def"],
    version: ["string", "def"],
    locale: ["string", "def"],
  },
  /**
   * A workspace's tasks and chats (the product inbox): `workspace`, or with none the one in focus (`tasks.focus`),
   * else the first. Kept on the device; read again while it is shown and whenever the server says the list changed.
   * With `hosted` "1", the Tasks the workspace's stations host are among them, each by its last change (`host`).
   */
  tasks: { workspace: ["string", "def"], hosted: ["string", "def"] },
  /**
   * A workspace's Task Feed (chronological Task milestone and outcome stream): `workspace` (empty follows the
   * workspace in focus, else the first), `attention` ("1" for attention-only items, "" for all). Kept on the device;
   * read again while shown and whenever the workspace's group stream says its Tasks changed.
   */
  taskFeed: { workspace: ["string", "def"], attention: ["string", "def"] },
  /**
   * Usage and billing for a workspace: `prefer`, or the first. The plans, the workspace's balance and subscription. Read
   * while it is shown, again on `billing.refresh`, and on a backoff after a return from Stripe (`billing.returned`).
   */
  billing: { prefer: ["string", "def"] },
  /**
   * This installation's Drive files whose path or space matches `query` (none: all), newest first, at most `limit`
   * (1–500). Desktop only: the core indexes the local Drive node's metadata while one is shown, again after the node
   * changes (150 ms after the last change) and every 20 s; `driveSearch.retry` reads it now.
   */
  driveSearch: { query: ["string", "def"], limit: ["string", "req"] },
  /**
   * Drive: the spaces of this installation's Drive node (desktop only) and the System Files of the workspace the app
   * works in, with their files. While shown, the node's state is read again every 1.5 s while it starts, and once it is
   * ready its listing every 20 s, after the node's files change (150 ms after the last change), and on `drive.refresh`.
   */
  drive: {},
  /** Workspaces currently verified to mount this computer's local Synchronicity Drive node (desktop only). */
  driveLocalScope: {},
  /** The Compute page's local node clock (desktop only): `tick` grows every 5 s while shown. */
  computeTick: {},
  /** Whether a workspace is low on credits and the person has not closed that warning: read once a minute while shown. */
  creditWarning: { workspace: ["string", "req"] },
  /**
   * A subscription a personal workspace depends on that was signed out, until it is signed in again, and whether the
   * person closed its notice for this sign-out: read once when shown, again on `providerWarning.refresh` and after
   * this device reads the workspace's profiles again. No timer.
   */
  providerWarning: { workspace: ["string", "req"] },
  /** Telegram for the account's one workspace (`workspace` in its value, which WeChat and Signal show too). */
  telegram: {},
  /** A workspace's WeChat connection and the attempt under way (checked every 3 s while it waits on the person). */
  wechat: { workspace: ["string", "req"] },
  /** A workspace's Signal chats, unused codes and number (read every 3 s while a code is unused). */
  signal: { workspace: ["string", "req"] },
  /** A workspace's iMessage over Photon shared lines and the attempt under way (read every 3 s while it waits on the person). */
  imessage: { workspace: ["string", "req"] },
  /** A workspace's LINE link to Comma's LINE account and the attempt under way (read every 3 s while it waits on the person). */
  line: { workspace: ["string", "req"] },
  /** A workspace's Linear link, its organization's installation and the connect under way (read every 1.5 s while it waits on Linear). */
  linear: { workspace: ["string", "req"] },
  /** Settings › Inbound API: the workspace's Router API keys (`prefer`, else the first workspace). */
  routerKeys: { prefer: ["string", "def"] },
  /** Settings › Task requests: requests to the workspace (`prefer`, else the first) and the person's own sends. */
  taskRequests: { prefer: ["string", "def"] },
  /** The account's invites to Collaborative Tasks and the ones it is a member of (People, Inbox). */
  collaborations: {},
  /** The people of a Collaborative Task the account hosts (`workspace`'s Task `task`); none for any other Task. */
  taskMembers: { workspace: ["string", "req"], task: ["string", "req"] },
  /** Settings › Tailscale: a workspace's tailnet node (`prefer`, else the first workspace; read every 3 s while it waits). */
  tailnet: { prefer: ["string", "def"] },
  /**
   * A Group's Task label catalog. Read when a surface opens it (or its `key` changes: the labels it shows changed);
   * `mode` "known" reads only while nothing is kept (the many small readers).
   */
  taskLabels: {
    group: ["string", "req"],
    key: ["string", "def"],
    mode: ["string", "def"],
  },
  /** How many of the Group's first page of Tasks carry each label (read again when `key` changes). */
  taskLabelCounts: { group: ["string", "req"], key: ["string", "def"] },
  /**
   * An Agent's requests to a person in a Conversation, for its request cards: read, then followed live while a
   * surface shows the Conversation.
   */
  agentRequests: { group: ["string", "req"], conversation: ["string", "req"] },
  /**
   * The pending location requests the person's own messages led to, in every Group. A phone or computer follows it while
   * the app is open and answers them with `agentRequests.shareLocation` while the person shares their location
   * (`locationSharing`) and the system allows it to read its position.
   */
  agentLocationRequests: {},
  /**
   * Whether this device sends its position with each message the person sends (Settings). The device reads its
   * position while this is on and the app is open, and gives it to `locationSharing.report`.
   */
  locationSharing: {},
  /** Settings › Condensed Workspace: the shared facts of the Group of the workspace `prefer` (else the first). */
  condensedWorkspace: { prefer: ["string", "def"] },
  /** Settings › Voice: the verified caller numbers and voice API keys of the workspace `prefer` (else the first). */
  voice: { prefer: ["string", "def"] },
  /** The desktop's voice call to the Router (voice-call.ts). */
  voiceCall: {},
  deviceSetup: {},
  /**
   * Settings › Devices: the computers of the workspace `prefer` (else the first), with this computer (`local`, its id)
   * read wherever it falls in the list. Read every 15 s while shown. Each `visit` (the page opened again) checks
   * stale Agent runtimes once; without a `visit` (another page listing the computers) nothing is checked.
   */
  devices: {
    prefer: ["string", "def"],
    local: ["string", "def"],
    visit: ["string", "def"],
  },
  /**
   * Stations: the Comma account as its stations know it and its workspaces (read once while shown), or why this app
   * reaches no station.
   */
  stationsHome: {},
  /**
   * A workspace's stations (`workspace`): each one's name and presence at Comma, kept current by the workspace's
   * station events while shown, and this device's own connection to it (`comma/mesh/1`).
   */
  stations: { workspace: ["string", "req"] },
  /**
   * The chats the viewer has on a workspace's stations, by day of their last activity (pinned ones first), kept current
   * by each station's events while shown.
   */
  stationChats: { workspace: ["string", "req"] },
  /** The cards and questions on a workspace's stations waiting for the viewer, oldest asked first. */
  stationDecisions: { workspace: ["string", "req"] },
  /** Jobs and services on a workspace's stations that have run for an hour or more. */
  stationJobs: { workspace: ["string", "req"] },
  /**
   * Settings › Compute: the environments and workloads of the workspace `prefer` (else the first), the page after
   * `after`. Read every 5 s while something prepares (at most 60 reads), unless `shared` ("1": the page drives reads
   * with `compute.observe`).
   */
  compute: {
    prefer: ["string", "def"],
    after: ["string", "def"],
    shared: ["string", "def"],
  },
  /** A workspace's skills (kept on the device; read when shown if older than 5 minutes). */
  skills: { workspace: ["string", "req"] },
  /**
   * Routines: a workspace's daily briefing (`workspace`, or with none the first) as Home and Settings show it (`timezone` the device's, `locale` the app's: a
   * language change reads it again). Read again while a run is under way, while sources are discovered, after the
   * daily delivery, and when a window comes back; `reads: "once"` (a glance, as the composer's mention list) reads
   * only once.
   */
  recommendations: {
    workspace: ["string", "def"],
    timezone: ["string", "def"],
    locale: ["string", "def"],
    reads: ["string", "def"],
  },
  /** Home Spaces & Home Widgets layout for a workspace, synced over SSE with offline cache. */
  homeLayout: {
    workspace: ["string", "def"],
  },
  /** The reader's marks of one `kind` on this device (seen needs-review Tasks, deleted and unread Inbox rows). */
  marks: { kind: ["string", "req"] },
  /** The 画质 the account chose for its views of computers' screens on this device (`devices.chooseScreenQuality`). */
  screenQuality: {},
  /**
   * The workspace a surface works in: `prefer` when the account has it, else the one the app works in
   * (`workspace.select`), else its first (read again when shown).
   */
  workspace: { prefer: ["string", "def"] },
  /** All workspaces the signed-in account belongs to, plus the active workspace id. */
  workspaces: {},
  /** Pending team workspace invitations waiting for the signed-in person's acceptance. */
  teamWorkspaceInvitations: {},
  /** Same-org colleagues for a team workspace (`workspace`: team workspace id, or active). */
  teamColleagues: { workspace: ["string", "def"] },
  /**
   * Settings › Team Workspace: the org overview of a Team Workspace the account works in (`GET …/team-admin/overview`).
   * Read when first shown, on `teamAdmin.refresh` (including throttled refreshes when entering Usage), and after each
   * `teamAdmin.*` write.
   */
  teamAdmin: { workspace: ["string", "req"] },
  /**
   * Settings › Team Workspace › Members: one page of the org member directory (`GET …/team-admin/members`), at most
   * `limit` (1–100, default 50) rows from `offset`, matching `query` (email or name). Read when first shown, on
   * `teamAdmin.refresh`, and after each member write.
   */
  teamAdminMembers: {
    workspace: ["string", "req"],
    query: ["string", "def"],
    offset: ["string", "def"],
    limit: ["string", "def"],
  },
  /** The signed-in account's profile (kept on the device; read again whenever a surface first shows it). */
  profile: {},
  /** The account's open sessions, this one first (read whenever a surface first shows it). */
  accountSessions: {},
  /** A file downloaded to the device (`source`: its `FileSource` as JSON), as `downloads.start` reads it. */
  download: { source: ["string", "req"] },
  /**
   * A file a media element reads in ranges (`source`: its `FileSource` as JSON, `type`: the `audio/*`, `video/*` or
   * `image/*` type to read it as), open while a window shows the topic.
   */
  fileStream: { source: ["string", "req"], type: ["string", "req"] },
  /**
   * The connection's recovery, while a window shows it: the session cannot be used for now (the server could not be
   * reached, or the product's lease is not given), and the core finds it out again at 0, 1, 3, 10 and 30 seconds.
   * `trying` through the burst, `exhausted` once it stopped until `session.recover`; null while none is needed.
   */
  sessionRecovery: {},
  /**
   * The desktop app's own update (Electron): checked at start and each hour, a failed check again after 5 and 30
   * seconds; one found is downloaded at once and then offered until the app restarts. The web has none.
   */
  appUpdate: {},
  /**
   * A link's rich preview in workspace `workspace` (`source` the briefing source it came from): read once, kept 5
   * minutes (a failed read 1 minute, unless the server said it has none), at most 64 kept.
   */
  linkPreview: {
    workspace: ["string", "req"],
    href: ["string", "req"],
    source: ["string", "def"],
    read: ["string", "def"],
  },
  /**
   * A task's preview where a chat mentions it (group `group`, conversation `conversation`), asked for each `read` (the
   * UI counts it up each time its card opens): read again only once the one kept is old, 20 seconds while the task
   * runs and 5 minutes once it ended; at most 128 kept.
   */
  /**
   * The Tasks a message can mention in Group `group` (the composer's @ menu): not archived, with a title, newest first.
   * Read when first shown and kept a minute; each new read of the list in focus reads the shown ones again.
   */
  mentionTasks: { group: ["string", "req"] },
  /**
   * The Slack channels and people the composer's @ menu lists for a workspace: channels the person joined first, then
   * by name; people by name. Null until the first answer, empty without a Slack grant of theirs.
   */
  slackDirectory: { workspace: ["string", "req"] },
  /** Who is in a Slack channel, by Slack user id: null until the first page, then as the pages come. */
  slackChannelMembers: { workspace: ["string", "req"], channel: ["string", "req"] },
  /**
   * Follow-ups the server suggests for the settled turn ending in assistant message `message` of conversation
   * `conversation` (Group `group`), written in `locale` unless the conversation's own language decides: at most four,
   * the most likely first. Asked once per turn and locale; null until the answer, empty when there are none.
   */
  chatSuggestions: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    message: ["string", "req"],
    locale: ["string", "req"],
  },
  /**
   * The bound Worker of each Task `ids` names (comma-separated, at most 2) in Group `group`: the reply slot's activity
   * focus, from each Task's participant feed while shown.
   */
  taskWorkers: { group: ["string", "req"], ids: ["string", "def"] },
  /**
   * The ready browser, if any, that participant `participant` runs for conversation `conversation` of workspace
   * `workspace`: read while shown, every 10 s and on `sessionBrowser.refresh`.
   */
  sessionBrowser: {
    workspace: ["string", "req"],
    conversation: ["string", "req"],
    participant: ["string", "req"],
  },
  /**
   * One viewer's session with an agent's browser (`agent`, `session`) in workspace `workspace`: its tabs, the selected
   * tab's frames and who controls it, streamed while shown (a stream that ends is opened again 250 ms later; one that
   * fails stops). `viewer` names this viewing: each panel that opens is a new one.
   */
  browserView: {
    workspace: ["string", "req"],
    agent: ["string", "req"],
    session: ["string", "req"],
    viewer: ["string", "req"],
  },
  /**
   * A chat message's generated UI: attachment `index` of message `message` (conversation `conversation`, Group
   * `group`), read when first shown and kept; a failure that time can fix is read once more 2 s later. A new `read`
   * (a retry) reads a failed one again.
   */
  dynamicUi: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    message: ["string", "req"],
    index: ["string", "req"],
    read: ["string", "def"],
  },
  /**
   * What a chat message's generated UI saved on this device, by its `key` (kept with the account; at most 256 keys,
   * the least recently saved go first).
   */
  dynamicUiState: { key: ["string", "req"] },
  /**
   * A Group's agent Tasks for the read-only Task panel a chat hosts (`group`, its own session may be a read-only Group
   * session): pages of 20 conversations, read when shown and not kept after; `groupTasks.more` reads the next. A new
   * `read` (a retry) reads from the start.
   */
  groupTasks: { group: ["string", "def"], read: ["string", "def"] },
  /** A Task's preview with its Worker for the Task panel, read once for each `read` (a refresh) and not kept after. */
  groupTask: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    read: ["string", "def"],
  },
  taskPreview: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    read: ["string", "def"],
  },
  /**
   * A task's conversation as a read-only preview, the last `limit` messages (empty: all), for the task as it is now
   * (`version`, and `status`: whether it ended). Kept 20 seconds while the task runs and 5 minutes once it ended; a
   * new `read` (a retry) reads again a preview that failed.
   */
  taskConversation: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    limit: ["string", "def"],
    version: ["string", "def"],
    status: ["string", "def"],
    read: ["string", "def"],
  },
  /** The owner's automatic proactive messages, for the workspace `prefer` (else the first). */
  proactive: { prefer: ["string", "def"] },
  /**
   * Settings › Model & API: the model catalog, the profiles (subscriptions and API keys) of the workspace `prefer`
   * (else the first), its Router Agent and its default Task model. Read when shown and on `models.refresh`.
   */
  models: { prefer: ["string", "def"] },
  /**
   * A workspace's Router Agent (its name and reply style), read once for each `read` (the UI counts it up to read the
   * name again).
   */
  router: { workspace: ["string", "req"], read: ["string", "def"] },
  /**
   * Tasks a surface refers to (`ids`, comma-separated) in `group`: from the list in focus when it has them with a
   * version, else from the account's bounded summary cache, read in batches. Every read of the list makes the cached
   * facts stale (they are read again). `peek` "1" reads nothing, it shows what is known.
   */
  taskSummaries: {
    group: ["string", "req"],
    ids: ["string", "def"],
    peek: ["string", "def"],
  },
  /**
   * The Tasks `workspace`'s stations host (else the one in focus's), as the stations last reported them: kept on the
   * device, read again while shown and whenever the workspace's task stream says they changed.
   */
  stationTasks: { workspace: ["string", "def"] },
  /** Settings › Archived tasks: the archived Tasks of `workspace` (else the one in focus), 50 at a time. */
  archivedTasks: { workspace: ["string", "def"] },
  /**
   * Coding Task `task`'s pull request, as the core last learned it from the server (coding-pull-requests.ts): the same
   * for every surface of the Task.
   */
  codingPullRequest: { workspace: ["string", "req"], task: ["string", "req"] },
  /**
   * The same, and while a surface shows it with its window in front (subscribed only then), an open pull request's
   * status is read every 30 s until its checks finish and GitHub has said whether it merges.
   */
  codingPullRequestWatch: { workspace: ["string", "req"], task: ["string", "req"] },
  /** The Tasks pinned in `group`, read while shown and again after a pin changes. */
  taskPins: { group: ["string", "req"] },
  /** Settings › Shared tasks: the active public links of `workspace`'s Group (else the one in focus's). */
  taskShares: { workspace: ["string", "def"] },
  /** One Task's public link, read when a surface opens it (each opening its own `visit`). */
  taskShare: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    visit: ["string", "def"],
  },
  /**
   * The Mini Apps of `workspace`: its own apps and the apps it installed, read when shown and on `miniApps.refresh`
   * (each new `read` reads again).
   */
  miniApps: { workspace: ["string", "req"], read: ["string", "def"] },
  /**
   * One Mini App as `workspace` sees it: the app, its latest 50 Versions and its link (the owner's), read when shown
   * and on `miniApp.refresh`; a change made here shows at once.
   */
  miniApp: {
    workspace: ["string", "req"],
    app: ["string", "req"],
    read: ["string", "def"],
  },
  /**
   * An app's `icon_url`, `cover_url` or one of its `screenshot_urls` as an image the page can show, read with the
   * account's session and the access path (`workspace`, or a link's `link` token) while shown. A URL names one
   * Version's image, which never changes, so a read is kept for the account's session.
   */
  miniAppImage: {
    url: ["string", "req"],
    workspace: ["string", "def"],
    link: ["string", "def"],
    collaborationGroup: ["string", "def"],
    collaborationTask: ["string", "def"],
  },
  /** A Group's Task-board arrangement (kept on the device; read again when shown). */
  taskOrder: { group: ["string", "req"] },
  /**
   * One participant's session history in a conversation: pages read on demand (`history.load`), and while it is
   * shown, the server's live stream of what it does (each reconnect replays from the last checkpoint).
   */
  history: {
    group: ["string", "req"],
    conversation: ["string", "req"],
    participant: ["string", "req"],
  },
  /**
   * The conversations UIs show: each retained one's messages, sends, draft and attachments, with the presentation
   * fences of `surface` (a window). Retaining one (`chat.retain`) keeps it in sync.
   */
  chat: { surface: ["string", "def"] },
  /**
   * A window's view of one conversation: its messages, sends, draft and attachments as the window (`surface`) shows
   * them. Subscribing retains the conversation for that window; letting go releases it. The `chatView.*` calls act on
   * it.
   */
  chatView: {
    workspace: ["string", "req"],
    group: ["string", "req"],
    conversation: ["string", "req"],
    surface: ["string", "req"],
    scope: ["string", "def"],
  },
  /** Active threads in a Router Chat (`user_chat`), sorted by `lastReplyAt DESC, rootMessageId DESC`. */
  routerThreads: {
    workspace: ["string", "req"],
    group: ["string", "req"],
    conversation: ["string", "req"],
    unreadOnly: ["string", "def"],
    platform: ["string", "def"],
    includeMuted: ["string", "def"],
  },
  /** One Router Chat thread's root message, replies, streaming draft, pending sends, and local draft. */
  routerThreadMessages: {
    workspace: ["string", "req"],
    group: ["string", "req"],
    conversation: ["string", "req"],
    rootMessageId: ["string", "req"],
  },
  /** The notices for messages conversations gained lately (at most 50), for Electron's Main to show. */
  chatAppended: {},
  /** Local files sends committed lately (at most 50), for Electron's Main to mark bound. */
  chatCommittedFiles: {},
  /**
   * Electron's meeting recorder: the meeting offered or recorded now, its capture, its Task's sync and the receipt of
   * the recording saved last. Main senses meetings and captures audio; the core decides (meeting-recorder.ts).
   */
  meetingRecorder: {},
  /** Personal cloud meeting bot settings and active/recent sessions for the resolved personal workspace. */
  personalMeetings: { prefer: ["string", "def"] },
  /** Upcoming and in-progress calendar meetings from bound calendar plugins. */
  upcomingMeetings: { prefer: ["string", "def"] },
  /** What people set going on this device and the core has not finished (the kernel's). */
  doing: {},
} as const satisfies Record<string, Record<string, Param>>;

export type TopicName = keyof typeof TOPICS;

/** A plugin as the Comma API describes it. */
export interface Plugin {
  id: string;
  name: string;
  summary: string;
  description?: string | undefined;
  brand?: string | null | undefined;
  category: string;
  installed: boolean;
  locked: boolean;
  credentialSetup?: PluginCredentialSetup | null | undefined;
  /** Its MCP has tool groups to switch on and off (`pluginToolGroups`). */
  toolGroups?: boolean | undefined;
  /** It connects still.fail stations, listed and disconnected one by one (`pluginStations`). */
  stations?: boolean | undefined;
  mcps: { id: string; name: string }[];
  skills: { id: string; name: string }[];
}

export interface PluginCredentialSetup {
  key: string;
  label: string;
  helpUrl: string;
  /** `show`: nothing is asked; `value` is shown for the member to copy. `oauth_code`: two-step OAuth code paste. */
  format?: "show" | "oauth_code" | undefined;
  value?: string | undefined;
  attemptId?: string | undefined;
  error?: string | undefined;
}

export interface PluginInstallAnswer {
  authorizationUrl?: string;
  authorizationState?: string;
  failure?: PluginFailureReason;
  message?: string;
}

/** Where an install was started: the Plugins page, or the onboarding (which calls a plugin an app). */
export type PluginInstallOrigin = "plugins" | "onboarding";

/** What is under way for a plugin on this device. */
/**
 * `authorizing`: an install or reconnect waits on its owner in the browser; `verifying`: the core is asking the server
 * whether that is done.
 */
export type PluginActivity =
  | "idle"
  | "installing"
  /** An install waits on its owner to confirm in Lark the app the code makes (`scan`). */
  | "scanning"
  | "authorizing"
  | "verifying"
  | "reauthorizing"
  | "uninstalling";

export type PluginRow = Plugin & {
  activity: PluginActivity;
  /** While `scanning`: the link to show as a QR code; step `member` is the member's own sign-in after the scan. */
  scan?: { url: string; step?: "member" };
  /** The connection whose reconnect request is in flight. */
  reauthorizing?: string;
};

export interface ErrorBody {
  code: string;
  message: string;
  status?: number;
}

export type SessionValue = (
  | { phase: "unknown" }
  | { phase: "signed_out" }
  | { phase: "signed_in"; userId: string; audience: string; sessionId: string }
) & {
  /** The server refused a request for this session (401, or 409 naming the session). */
  rejected?: { sessionId: string; status: 401 | 409; at: number };
  /**
   * The session lifecycle's snapshot as the core's lifecycle published it.
   * `phase` above stays the account's: unchanged while one is under way.
   */
  lifecycle?: SessionLifecycleSnapshot;
  /** The sign-in under way: what a login screen continues, in any window or tab. */
  attempt?: SessionAttempt | null;
  /** An address that must wait before another code is requested (counted down on the core's clock). */
  emailCooldown?: SessionEmailCooldown | null;
  /** Guest chats imported into a registered account since the core started (the core's web lifecycle only). */
  guestImports?: number;
  /**
   * The other accounts signed in on this device, set aside while another is in use (`session.switchAccount` makes
   * one the account in use). Absent where a device keeps only one (the web).
   */
  accounts?: SessionAccount[];
};

/** An account signed in on this device besides the one in use. */
export interface SessionAccount {
  userId: string;
  email: string;
}

/** A sign-in under way: its ref (fencing every call that continues it), and the code it waits for, if one. */
export interface SessionAttempt {
  ref: SessionAuthAttemptRef;
  method: "email" | "google" | "apple" | "guest";
  /** Only public presentation data. Attempt credentials stay inside the core. */
  captcha?: { challengeId: string; url: string };
  /**
   * The emailed code's challenge (`email_login`), or a Google account's or Apple ID's link to an existing one
   * (`google_link`, `apple_link`).
   */
  challenge?: {
    challengeId: string;
    purpose: "email_login" | "google_link" | "apple_link";
    email?: string;
    /** The code no longer works: another must be requested. */
    expired?: true;
    /** Seconds until another code may be sent (absent: now). */
    resendInSeconds?: number;
    /** The last code checked did not get the server's answer (unreachable): the same code may be sent again. */
    retrySameCode?: true;
  };
}

/** An address the server refused codes for a while: seconds until one may be requested again. */
export interface SessionEmailCooldown {
  email: string;
  seconds: number;
}

/** `session.email.request`'s answer: the challenge the emailed code answers (`code` only from a development server). */
export interface SessionEmailChallenge {
  attempt: SessionAuthAttemptRef;
  challengeId: string;
  code?: string;
  /** How long the code lasts, and how soon another may be sent (Electron's server says). */
  expiresInSeconds?: number;
  resendAfterSeconds?: number;
  /** The code under way for the address, which still works: no new one was sent. */
  resumed?: true;
}

/** `session.google.attempt`'s answer: what the page's Google button is rendered with. */
export interface SessionGoogleAttempt {
  attempt: SessionAuthAttemptRef;
  clientId: string;
  nonce: string;
  providerAttemptId: string;
}

/** `session.google.complete`'s answer: signed in, or the Google account must be linked with an emailed code first. */
export type SessionGoogleSignIn =
  | { snapshot: SignedInSessionSnapshot; status: "signed_in" }
  | {
      attempt: SessionAuthAttemptRef;
      challengeId: string;
      code?: string;
      email: string;
      status: "otp_required";
    };

export type OnboardingWorkspace =
  /** `unreachable`: the last request did not get an answer (offline). */
  | { status: "preparing"; unreachable?: boolean }
  | { status: "ready"; workspaceId: string }
  | { status: "unavailable" };

export type OnboardingPluginConnection = "idle" | "connecting" | "connected";

export interface OnboardingPluginRow {
  id: string;
  name: string;
  summary: string;
  brand: string | null | undefined;
  connection: OnboardingPluginConnection;
  /** An install by a scan (Lark, Feishu) waiting on the member: the link they confirm. */
  scan?: { url: string; step?: "member" };
}

export type OnboardingPluginList =
  | { status: "preparing"; unreachable?: boolean }
  | { status: "loading" }
  | { status: "ready"; rows: OnboardingPluginRow[] }
  | { status: "unavailable" };

export interface PluginCategory {
  /** A stable id made from the catalog's category. */
  id: string;
  /** The catalog's name for it; null for the integrations, which the UI names. */
  name: string | null;
  plugins: string[];
}

export type PluginsValue =
  | { status: "loading" }
  /** No workspace can have plugins. */
  | { status: "empty" }
  /** Nothing was read yet and the last read failed; `plugins.refresh` tries again (the core also does, by itself). */
  | { status: "error"; workspace: string | null; error: ErrorBody }
  | {
      status: "ready";
      workspace: string;
      /** The catalog, in its own order, as last read (kept on the device). */
      plugins: PluginRow[];
      /** Ids of the installed ones. */
      installed: string[];
      /** The rest, by category, in catalog order. */
      categories: PluginCategory[];
    };

export interface PluginSourceAccount {
  id: string;
  label?: string | null | undefined;
  state: "ready" | "needs_reauthorization";
}

export interface PluginSource {
  bindingId?: string | undefined;
  connectionId: string;
  toolkit: string;
  kind:
    | "composio"
    | "managed_oauth"
    | "native_mcp_oauth"
    | "im_connect"
    | "oauth_code_paste";
  state:
    | "ready"
    | "needs_confirmation"
    | "needs_authorization"
    | "needs_reauthorization";
  selectedAccountId?: string | null;
  accountLabels?: string[] | undefined;
  accounts?: PluginSourceAccount[] | undefined;
  candidates: { id: string }[];
  /** MCP OAuth grants name the plugin MCPs they authorize. */
  mcpIds?: string[];
  /** The scopes a member's own Lark or Feishu bot lacks; Reconnect scans again to update the app. */
  missingScopes?: string[];
  /** Bound personal IM identity metadata (4A directory-email verification status). */
  account?:
    | {
        name?: string | null | undefined;
        openId?: string | null | undefined;
        verificationMethod?: string | null | undefined;
        workspaceName?: string | null | undefined;
      }
    | null
    | undefined;
  metadata?: {
    ccuBalance?: number | null | undefined;
    consumptionRateHourly?: number | null | undefined;
    activeVmCount?: number | undefined;
  };
}

export interface PluginAccountConfirmation {
  state: string;
  toolkit: string;
  connectionId: string;
  identity: string;
}

export interface PluginSourcesValue {
  /** Every connection the plugin reports; null until the first read. */
  sources: PluginSource[] | null;
  /** Why the last read, confirmation, or removal failed. */
  error: "load_failed" | "confirm_failed" | "not_personal" | "remove_failed" | null;
  confirmation: PluginAccountConfirmation | null;
  pending:
    | { type: "prepare"; accountId: string }
    | { type: "confirm" }
    | { type: "remove"; accountId: string }
    | null;
}

export interface PluginToolGroup {
  id: string;
  name: string;
  /** The heading it is listed under; groups of one category come together. */
  category?: string | undefined;
  enabled: boolean;
}

/** A still.fail station a plugin connected: its device (`id` is the backend `device_id`). */
export interface PluginStation {
  /** Backend `device_id` from `SalixEnv.StillfailDevices.list/1`. */
  id: string;
  /** What the station called itself as it connected (its still.fail workspace and name); null before it did. */
  name: string | null;
  connected: boolean;
  /** When it last connected (ISO time); null when it never did. */
  connectedAt: string | null;
  /** Its still.fail workspace's name; null before it connected. */
  workspace: string | null;
  /** The workspace's emoji; null where it has none. */
  emoji: string | null;
  /** What the station itself is called (the one Comma reaches the workspace through); null before it connected. */
  station: string | null;
  /** How many stations the workspace has; null where the station does not say. */
  stationCount: number | null;
  /** Each station of the workspace (a Task can be sent to one); undefined where the station does not say. */
  stations?: readonly { id: string; name: string }[];
  /** Runtimes and model ids the station accepts for new Tasks, when reported. */
  taskModels?: Record<string, string[]>;
}

export interface PluginStationsValue {
  /** Null until the first read. */
  stations: PluginStation[] | null;
  /** Why the last read or disconnect failed. */
  error: "load_failed" | "disconnect_failed" | null;
  /** The station being disconnected now; one at a time per plugin. */
  pending: string | null;
}

export interface PluginToolGroupsValue {
  /** Every group the plugin's MCP offers, in its order (none for most plugins); null until the first read. */
  groups: PluginToolGroup[] | null;
  /** Why the last read or change failed. */
  error: "load_failed" | "save_failed" | null;
  /** The group being turned on or off now; one change at a time per plugin. */
  pending: string | null;
}

export interface McpServer {
  id: string;
  name: string;
  url?: string | undefined;
  status: "connected" | "needs_authorization" | "failed";
  /** How many tools it was last seen to offer. */
  tools: number;
}

// App Store Connect (`ascStatus`, `ascView`): the server's own shapes, field for field
// (`/v1/comma/workspaces/:workspace/plugins/app-store-connect/...`), so a view reads what the server said.

/** Why an App Store Connect read gave nothing: the plugin is off, no account is signed in, it must sign in again, or the read failed. */
export type AscProblem =
  | "plugin_disabled"
  | "not_connected"
  | "reauthorization_required"
  | "load_failed";

export interface AscApp {
  id: string;
  name: string;
  bundle_id: string;
  sku?: string | null | undefined;
  primary_locale?: string | null | undefined;
  /** The App Store's own icon of the app, where the store lists it. */
  icon_url?: string | null | undefined;
}

export interface AscStatus {
  plugin_enabled: boolean;
  connected: boolean;
  needs_reauthorization: boolean;
  has_vendor_number: boolean;
  default_app_id: string | null;
  default_app_name: string | null;
  default_bundle_id: string | null;
  default_app_icon_url?: string | null | undefined;
  apps: AscApp[];
}

export type AscStatusValue =
  | { status: "loading" }
  | { status: "ready"; data: AscStatus }
  | { status: "error"; problem: AscProblem };

/** How a summary line reads at a glance: needs the person, under way, or fine. */
export type AscSummaryTone = "attention" | "progress" | "neutral";

/** One view's line of the launch readiness summary, in the person's language. */
export interface AscSummaryItem {
  view: AscViewName;
  text: string;
  tone: AscSummaryTone;
}

export interface AscSummary {
  app_id: string;
  cached: boolean;
  generated_at?: string | null | undefined;
  items: AscSummaryItem[];
}

export type AscSummaryValue =
  | { status: "loading" }
  | { status: "ready"; data: AscSummary; reading: boolean }
  | { status: "error"; problem: AscProblem };

/** One App Store screenshot: its file, its size in pixels, Apple's processing state and an https thumbnail. */
export interface AscScreenshot {
  id: string;
  file_name: string | null;
  file_size: number | null;
  width: number | null;
  height: number | null;
  state: string | null;
  image_url: string | null;
}

/** The screenshots of one device size (`display_type`, Apple's `APP_IPHONE_67` and so on), in store order. */
export interface AscScreenshotSet {
  id: string;
  display_type: string | null;
  screenshots: AscScreenshot[];
}

/** A version's screenshots in one language; `editable` says whether they can change (a version being prepared). */
export interface AscScreenshots {
  app_id: string;
  version_id: string;
  version_string?: string | null;
  app_store_state?: string | null;
  editable: boolean;
  version_localization_id: string | null;
  locale: string;
  max_per_set?: number;
  sets: AscScreenshotSet[];
}

/** `uploading`: how many files are on their way up from this window. */
export type AscScreenshotsValue =
  | { status: "loading" }
  | { status: "ready"; data: AscScreenshots; reading: boolean; uploading: number }
  | { status: "error"; problem: AscProblem };

export interface AscBetaGroupRef {
  id: string;
  name: string | null;
  is_internal_group: boolean;
}

export interface AscBuild {
  id: string;
  app_version: string | null;
  build_number: string | null;
  processing_state: string | null;
  expired: boolean;
  expiration_date: string | null;
  expires_in_days: number | null;
  uploaded_date: string | null;
  internal_build_state: string | null;
  external_build_state: string | null;
  beta_review_state: string | null;
  beta_groups: AscBetaGroupRef[];
  what_to_test: { id: string; locale: string | null; whats_new: string | null }[];
}

export interface AscBetaGroup {
  id: string;
  name: string | null;
  is_internal_group: boolean;
  has_access_to_all_builds?: boolean | undefined;
  public_link_enabled: boolean;
  public_link: string | null;
  public_link_limit_enabled?: boolean | undefined;
  public_link_limit?: number | null | undefined;
  feedback_enabled?: boolean | undefined;
  created_date?: string | null | undefined;
  tester_count: number;
}

export interface AscBetaTester {
  id: string;
  email: string | null;
  first_name: string | null;
  last_name: string | null;
  invite_type: string | null;
  state: string | null;
  beta_group_ids: string[];
}

export interface AscTestflight {
  app_id: string;
  builds: AscBuild[];
  beta_groups: AscBetaGroup[];
  beta_testers: AscBetaTester[];
}

export interface AscLocalization {
  id: string;
  locale: string | null;
  name?: string | null | undefined;
  subtitle?: string | null | undefined;
  description?: string | null | undefined;
  keywords?: string | null | undefined;
  promotional_text?: string | null | undefined;
  whats_new?: string | null | undefined;
}

export interface AscMetadata {
  app_id: string;
  editable_version: {
    id: string;
    version_string: string | null;
    app_store_state: string | null;
  } | null;
  live_version: {
    id: string;
    version_string: string | null;
    app_store_state: string | null;
  } | null;
  app_infos: { id: string; localizations: AscLocalization[] }[];
  versions: {
    id: string;
    version_string: string | null;
    app_store_state: string | null;
    editable: boolean;
    localizations: AscLocalization[];
  }[];
}

export interface AscCustomerReview {
  id: string;
  rating: number;
  title: string | null;
  body: string | null;
  reviewer_nickname: string | null;
  territory: string | null;
  created_date: string | null;
  response: {
    id: string;
    response_body: string | null;
    state: string | null;
    last_modified_date: string | null;
  } | null;
}

export interface AscChartPlacement {
  device: "iphone" | "ipad";
  rank: number | null;
  in_top_limit: boolean;
  chart_size: number;
}

export interface AscAso {
  app_id: string;
  country: string;
  metadata: AscMetadata | null;
  reviews: { reviews: AscCustomerReview[] } | null;
  analytics: { ongoing_enabled: boolean; status: string | null } | null;
  store_listing: {
    name: string | null;
    version: string | null;
    average_user_rating: number | null;
    user_rating_count: number | null;
    primary_genre: string | null;
  } | null;
  category_rankings: {
    country: string;
    chart: string;
    limit: number;
    primary_genre: string | null;
    checked_at: string;
    iphone: AscChartPlacement;
    ipad: AscChartPlacement;
  } | null;
  keyword_ranks: {
    country: string;
    limit: number;
    checked_at: string;
    rankings: {
      keyword: string;
      rank: number | null;
      in_top_limit: boolean;
      total_results: number;
    }[];
  } | null;
}

export interface AscReviewSubmission {
  id: string;
  platform: string | null;
  state: string | null;
  submitted_date: string | null;
  unresolved_issues: boolean;
  app_store_version: {
    id: string;
    version_string: string | null;
    app_store_state: string | null;
  } | null;
  items: {
    id: string;
    state: string | null;
    item_type: string | null;
    target_id?: string | null | undefined;
  }[];
}

export interface AscAppReview {
  /** The app the submissions are of (its App Store Connect id). */
  app_id?: string | undefined;
  submissions: AscReviewSubmission[];
  review_detail: {
    id: string;
    version_id?: string | null | undefined;
    contact_first_name: string | null;
    contact_last_name: string | null;
    contact_email: string | null;
    contact_phone: string | null;
    demo_account_required: boolean;
    demo_account_name: string | null;
    has_demo_password: boolean;
    notes: string | null;
  } | null;
}

/** With `vendor_available` false (no vendor number yet), only `reason` comes with it. */
export interface AscSalesReports {
  vendor_available: boolean;
  reason?: string | undefined;
  start_date?: string | undefined;
  end_date?: string | undefined;
  last_7_days_units?: number | null | undefined;
  last_30_days_units?: number | null | undefined;
  total_units?: number | undefined;
  proceeds_by_currency?: Record<string, number> | undefined;
  units_by_country?: Record<string, number> | undefined;
  daily_series?:
    | { date: string; units: number; proceeds_by_currency?: Record<string, number> }[]
    | undefined;
  recent?:
    | { date: string; units: number; proceeds_by_currency?: Record<string, number> }[]
    | undefined;
}

export interface AscXcodeCloud {
  configured: boolean;
  ci_product_name?: string | null | undefined;
  workflows: {
    id: string;
    name: string | null;
    description?: string | null | undefined;
    is_enabled: boolean;
    /** Whether the workflow builds without its cache by default. */
    clean?: boolean | undefined;
    last_modified_date?: string | null | undefined;
  }[];
  build_runs: AscXcodeCloudRun[];
  /** The branches and tags a build can start from: branches first, `main`/`master` on top. */
  git_references?: AscGitReference[] | undefined;
}

export interface AscGitReference {
  id: string;
  name: string | null;
  canonical_name?: string | null | undefined;
  kind: "BRANCH" | "TAG" | string | null;
}

/** What App Store Connect counted wrong in a build run or one of its actions, as it names the counts. */
export interface AscIssueCounts {
  errors?: number | null | undefined;
  warnings?: number | null | undefined;
  analyzerWarnings?: number | null | undefined;
  testFailures?: number | null | undefined;
}

export interface AscXcodeCloudRun {
  id: string;
  number: number | null;
  execution_progress: string | null;
  completion_status: string | null;
  start_reason?: string | null | undefined;
  cancel_reason?: string | null | undefined;
  is_pull_request_build?: boolean | undefined;
  workflow_id?: string | null | undefined;
  workflow_name: string | null;
  git_reference?: string | null | undefined;
  git_reference_kind?: string | null | undefined;
  created_date?: string | null | undefined;
  started_date?: string | null | undefined;
  finished_date?: string | null | undefined;
  issue_counts?: AscIssueCounts | null | undefined;
  source_commit?:
    | {
        sha: string | null;
        message: string | null;
        author: string | null;
        html_url: string | null;
      }
    | null
    | undefined;
}

/** One Xcode Cloud build run in detail: its actions (build, test, archive), each with its issues and test results. */
export interface AscXcodeCloudBuild {
  build_run: AscXcodeCloudRun;
  actions: {
    id: string;
    name: string | null;
    action_type: string | null;
    completion_status: string | null;
    issue_counts?: AscIssueCounts | null | undefined;
    issues: {
      id: string;
      issue_type: string | null;
      message: string | null;
      file_path: string | null;
      line_number: number | null;
    }[];
    test_results: {
      id: string;
      class_name: string | null;
      name: string | null;
      status: string | null;
      message: string | null;
      file_path: string | null;
      line_number: number | null;
    }[];
  }[];
}

export interface AscAppInfo {
  app_id?: string | undefined;
  app_infos: {
    id: string;
    app_store_state: string | null;
    primary_category: string | null;
    secondary_category?: string | null | undefined;
  }[];
  availability: {
    available_in_new_territories: boolean;
    available_territory_count: number;
    total_territory_count: number;
  } | null;
  price_schedule: { base_territory: string | null; manual_price_count: number } | null;
}

export interface AscIap {
  in_app_purchases: {
    id: string;
    name: string | null;
    product_id: string | null;
    in_app_purchase_type: string | null;
    state: string | null;
  }[];
  subscription_groups: {
    id: string;
    reference_name: string | null;
    subscriptions: {
      id: string;
      name: string | null;
      product_id: string | null;
      subscription_period: string | null;
      state: string | null;
    }[];
  }[];
}

export interface AscAppClips {
  app_clips: {
    id: string;
    bundle_id: string | null;
    default_experiences: {
      id: string;
      action: string | null;
      localizations: { id: string; locale: string | null; subtitle: string | null }[];
    }[];
  }[];
}

/** What each sidebar view reads, by view. */
export interface AscViewData {
  testflight: AscTestflight;
  aso: AscAso;
  "app-review": AscAppReview;
  "sales-reports": AscSalesReports;
  "xcode-cloud": AscXcodeCloud;
  "app-info": AscAppInfo;
  iap: AscIap;
  "app-clips": AscAppClips;
}

export type AscViewName = keyof AscViewData;

/** One view's read: `loading` before its first answer; `ready` with what the server said; `error` with why nothing shows. */
export type AscViewValue = {
  [V in AscViewName]: {
    view: V;
    status: "loading" | "ready" | "error";
    data: AscViewData[V] | null;
    problem: AscProblem | null;
    readAt: number | null;
    /** A read is under way for what shows (`asc.refresh`, or after a change). */
    reading: boolean;
    /**
     * The change being made from it now (`asc.act`), one at a time: its target's id (a build, a review), or its path.
     * Its read already shows what the change makes of it, and goes back if App Store Connect refuses it.
     */
    acting: string | null;
  };
}[AscViewName];

export interface McpServersValue {
  /** Null until the first read. */
  servers: McpServer[] | null;
  /** Omitted outside Team Workspaces and by servers that do not return the organization catalog. */
  organizationServers?: OrganizationMcpServer[];
  /** The last read failed. */
  error: "load_failed" | null;
}

export interface OrganizationMcpServer {
  id: string;
  name: string;
  url: string | null;
  transport: string | null;
  bound: boolean;
  bound_groups_count: number;
}

/** Why an install or reconnect failed, as the UI words it. */
export type PluginFailureReason =
  | "busy"
  | "not_configured"
  | "forbidden"
  | "not_found"
  | "unavailable"
  | "credential_rejected"
  | "generic";

export interface PluginNotice {
  id: number;
  /** The Workspace of the core-owned operation, even when another Workspace is now in focus. */
  workspace: string;
  /** `authorize`: the next step of an install needs its owner in the browser again (`url`), for one window to open. */
  kind:
    | "install_failed"
    | "install_timed_out"
    | "authorization_timed_out"
    | "reauthorized"
    | "reauthorize_failed"
    | "uninstall_failed"
    | "not_personal"
    | "authorize"
    | "configure"
    | "scan_failed";
  origin: PluginInstallOrigin;
  plugin: string;
  /** The reauthorized connection id (e.g. `gmail-composio`), for `reauthorized`. */
  connection?: string;
  reason?: PluginFailureReason;
  /** Why an uninstall failed, without the request diagnostic. */
  failure?: Pick<ErrorBody, "code" | "status">;
  /** What the server said for a scan that failed. */
  message?: string;
  /** Where to authorize, for `authorize`. */
  url?: string;
  /** Why a scan ended without an app, for `scan_failed`. */
  scan?: "denied" | "expired" | "failed";
  /** `member`: the scan that failed was the member's own sign-in; the plugin itself is installed. */
  scanStep?: "member";
  /** A credential form's metadata only. Never contains the submitted values. */
  configuration?: {
    workspace: string;
    plugin: Plugin;
    operation?: "install" | "reauthorize";
    connectionId?: string;
    bindingId?: string;
    setup: PluginCredentialSetup;
  };
}

export type MeetingPhase =
  | "awaiting_recording"
  | "recording"
  | "paused"
  | "saving"
  | "processing"
  | "saved"
  | "dismissed"
  | "discarded";

/**
 * Where a Loop Task's Background Loop stands: `pending` until the Task's Worker has created it, `active`, `paused`
 * (`reason` says why; `waiting` while the Task waits for the person) or `ended` (`reason` says why).
 */
export type TaskLoopState = "pending" | "active" | "paused" | "ended";
export type TaskLoopPauseReason =
  | "waiting"
  | "budget"
  | "exited"
  | "failed"
  | "quota"
  | "undeliverable";
export type TaskLoopEndReason =
  | "completed"
  | "cancelled"
  | "failed"
  | "max_runs"
  | "ends_at";
/** A paused Loop's reason, or an ended one's. */
export type TaskLoopReason = TaskLoopPauseReason | TaskLoopEndReason;

/**
 * How a timed Loop repeats, folded once for every client (like `statusBucket`); each words it in its own language.
 * `interval`: evenly spaced runs (`every_minutes`, or a cron stepping minutes or hours that divide the hour or the
 * day). `weekly`: `days` 0 = Sunday … 6 = Saturday, sorted, each once. `custom`: any other cron, which clients show as
 * it is (`TaskLoopCadence.cron`).
 */
export type TaskRecurrencePattern =
  | { kind: "interval"; minutes: number }
  | { kind: "hourly"; minute: number }
  | { kind: "daily"; hour: number; minute: number }
  | { kind: "weekdays"; hour: number; minute: number }
  | { kind: "weekly"; days: number[]; hour: number; minute: number }
  | { kind: "monthly"; day: number; hour: number; minute: number }
  | { kind: "custom" };

/**
 * What wakes a Loop Task's Loop, as the person asked: every `everyMinutes`, at each time of `cron` on the wall clock
 * of `timezone` (IANA), or on `events` (the Router's short words for what triggers it). Exactly one of the three is
 * set; `pattern` with `everyMinutes` or `cron` only.
 */
export interface TaskLoopCadence {
  pattern?: TaskRecurrencePattern | undefined;
  everyMinutes?: number | undefined;
  cron?: string | undefined;
  timezone?: string | undefined;
  events?: string | undefined;
}

/**
 * A Loop Task's Loop (`taskLoop` reads it from the Comma API's `loop`): what the person asked for and how its Background
 * Loop stands. Times are unix ms.
 */
export interface TaskLoop {
  state: TaskLoopState;
  /** With `paused` and `ended` only. */
  reason?: TaskLoopReason | undefined;
  /** Absent only when it is a cadence this client does not know yet. */
  cadence?: TaskLoopCadence | undefined;
  /** The end the person asked for: after this many runs, at this time, or once this condition holds. */
  maxRuns?: number | undefined;
  endsAt?: number | undefined;
  until?: string | undefined;
  startedAt: number;
  /** Runs (wakes of the Task's Worker) so far. */
  wakeCount: number;
  /** Absent before the first run. */
  lastWakeAt?: number | undefined;
  /** An active cron Loop's next run only. */
  nextRunAt?: number | undefined;
  /** With `ended` only. */
  endedAt?: number | undefined;
}

/** A task or chat in a workspace's list. */
export interface ProductInboxItem extends TaskRef {
  meetingPhase?: MeetingPhase | undefined;
  archiveAvailability?: { allowed: boolean; reason: string | null } | undefined;
  archiveVersion?: number | undefined;
  /** `<group>:<conversation>`; a station-hosted Task's: `station:<station>:<thread>`. */
  id: string;
  source: "salix.conversation" | "station.chat";
  /** A Task a station hosts (`source` "station.chat"): its station's chat, which `conversationId` stands in for. */
  host?: ProductInboxHost | undefined;
  /** What this Task cannot take from here (a station-hosted one: archiving, pinning, a share link); none when absent. */
  unsupported?: TaskAction[] | undefined;
  workspaceId: string;
  workspaceName: string;
  kind: "user_chat" | "agent_task";
  /** Requesting platform from the canonical summary; absent when not recorded. */
  origin?: string | undefined;
  /** Execution target when a Comma-initiated Task runs on a connected Monoid (`still.fail`) station. */
  runsOn?: ProductInboxRunsOn | undefined;
  /** Set when this Task builds a Comma Mini App. */
  miniApp?:
    | {
        appId: string;
        name?: string | undefined;
        latestVersion?: number | undefined;
      }
    | undefined;
  /** Set when this Task's primary deliverable is generating or editing an image. */
  imageGeneration?: boolean | undefined;
  labels?: string[] | undefined;
  /** A coding Task's pull request, as last read from GitHub; absent where it has none. */
  pullRequest?:
    | { number: number; state: "open" | "draft" | "merged" | "closed"; url: string }
    | undefined;
  clientPlatform?: string | undefined;
  /** Who sent the Task Request this Task was accepted from (`origin` is `task_request`). */
  requestedBy?: TaskRequester | undefined;
  /** A Task together: the User ids of its people, its host first (at most the first 8). */
  together?: string[] | undefined;
  /** A Task together: how many people it has now, its host included; `together` may name fewer. */
  togetherCount?: number | undefined;
  /**
   * The Message the Task was created from, such as the person's Home request the Router answered with this Task.
   * Quick Chat reads it to show its sent words becoming the Task in the Notch.
   */
  parentMessageId?: string | undefined;
  /** The version an acceptance of the Task's review names, while it waits for one. */
  reviewVersion?: number | undefined;
  /** A Loop still runs the Task: it has a `loop` that has not ended. */
  scheduled?: boolean | undefined;
  /** For a Loop Task (one a Loop runs or ran) only. */
  loop?: TaskLoop | undefined;
  /** The model the Task runs on, when known. */
  model?: TaskModelSummary | undefined;
  /** When the Task's latest run started (Unix milliseconds); absent for a Task from before it was kept. */
  runStartedAt?: number | undefined;
  /** When the Task was created (Unix milliseconds); absent where its server did not say. */
  createdAt?: number | undefined;
  /**
   * The text of the Task's latest Agent Message, its Worker's reply or the Router's brief or request,
   * as plain words on one line. Absent before one, and for a station-hosted Task.
   */
  latestAgentText?: string | undefined;
  /** First sentence of the Router thread this Task was created from, when authorized. */
  originThreadPreview?: string | undefined;
  /** Root message id of that originating Router thread, when known. */
  originThreadRootMessageId?: string | undefined;
  /** Latest human speaker & message excerpt in a Collaborative Task (`together`). */
  latestCollabMessage?:
    | {
        userId?: string | undefined;
        userName?: string | undefined;
        text: string;
      }
    | undefined;
  title: string;
  status: string;
  /** True while an optimistic status write (`tasks.setStatus` / `tasks.archive`) is still unsettled on this item. */
  statusPending?: boolean | undefined;
  /** The section `status` folds into on every client (`taskStatusBucket`), and whether it failed. Said by the topic. */
  statusBucket?: TaskStatusBucket | undefined;
  statusFailed?: boolean | undefined;
  updatedAt: number;
}

/** What a person does to a Task from its list or its page, beyond its conversation. */
export type TaskAction = ChatTaskAction;

/** Where a Comma-initiated Task runs when delegated to a Monoid (`still.fail`) station. */
export interface ProductInboxRunsOn {
  kind: "stillfail";
  deviceId?: string | undefined;
  workspace?: string | undefined;
}

/** Where a Task a station hosts runs: the station's chat, and what this device knows of its machine. */
export interface ProductInboxHost {
  station: string;
  thread: string;
  /** The machine's name, and whether it is online; null where this device knows none. */
  machine: { name: string; online: boolean } | null;
  model: string | null;
  runtime: string | null;
}

export type ProductInboxListSource = ProductInboxListResult["source"];

export interface TaskWorkspace {
  group_id: string;
  id: string;
  name: string;
}

/**
 * A workspace's list. `source`: `live-sync` read from the server this run, `cache` as kept on the device (the last read
 * failed, or none finished yet), `unavailable`/`error` nothing to show and why (`errorCode`).
 */
export interface ProductInboxListResult {
  items: ProductInboxItem[];
  source: "cache" | "live-sync" | "unavailable" | "error";
  activeWorkspaceId?: string | undefined;
  hasMore?: boolean | undefined;
  lastSyncedAt?: number | undefined;
  nextCursor?: string | undefined;
  errorCode?:
    | "network_unavailable"
    | "protocol_mismatch"
    | "session_product_lease_unavailable"
    | "utility_unavailable"
    | "unknown"
    | undefined;
  /** The HTTP status the server refused the last read with, when it answered one. */
  errorStatus?: number | undefined;
  workspaces?: TaskWorkspace[] | undefined;
}

export type TaskFeedTriggerKind =
  | "brief"
  | "follow_up"
  | "loop_run"
  | "run"
  | "unknown";

export interface TaskFeedMilestone {
  title: string;
  at?: number | undefined;
  messageId?: string | undefined;
}

export interface TaskFeedMedia {
  attachmentId: string;
  mimeType?: string | undefined;
  width?: number | undefined;
  height?: number | undefined;
  filename?: string | undefined;
}

export interface TaskFeedFile {
  name: string;
  mimeType?: string | undefined;
}

export interface TaskFeedPullRequest {
  number: number;
  state: "open" | "draft" | "merged" | "closed";
  url: string;
}

export interface TaskFeedEntry {
  id: string;
  conversationId: string;
  groupId: string;
  clusterKey: string;
  triggerKind: TaskFeedTriggerKind;
  triggerText?: string | undefined;
  taskTitle: string;
  taskStatus: string;
  statusBucket: TaskStatusBucket;
  taskUpdatedAt: number;
  reviewVersion?: number | undefined;
  origin?: string | undefined;
  isLoop: boolean;
  loopKind?: string | undefined;
  occurredAt: number;
  milestones: readonly TaskFeedMilestone[];
  milestoneCount: number;
  outcomeMessageId?: string | undefined;
  outcomeText?: string | undefined;
  media: readonly TaskFeedMedia[];
  files: readonly TaskFeedFile[];
  pullRequest?: TaskFeedPullRequest | undefined;
}

export type TaskFeedSource = "live" | "cache" | "error" | "unavailable";

export type TaskFeedErrorCode =
  | "network_unavailable"
  | "protocol_mismatch"
  | "session_product_lease_unavailable"
  | "utility_unavailable"
  | "unknown";

export interface TaskFeedSnapshot {
  workspaceId: string | null;
  groupId: string | null;
  entries: readonly TaskFeedEntry[];
  hasMore: boolean;
  nextCursor?: string | undefined;
  lastSeenAt?: number | undefined;
  loaded: boolean;
  source: TaskFeedSource;
  errorCode?: TaskFeedErrorCode | undefined;
}

/** A plan or credit pack on sale, as the Comma API describes it. */
export interface BillingPlan {
  credit_multipliers?: Record<string, string>;
  plan_key: string;
  package_code: string;
  package_version: string;
  mode: "payment" | "subscription";
  name: string;
  currency: string;
  amount_minor: number;
  grant_credits: number;
  grant_period?: string | null | undefined;
  billing_period?: string | null | undefined;
  /** The App Store product that sells it; absent where the server does not sell through the App Store. */
  apple_product_id?: string | null | undefined;
}

export interface BillingGrant {
  id: string;
  package_code: string | null;
  package_version: string | null;
  /** The credits the grant was issued with. An older server does not send it. */
  original_credits?: number | undefined;
  remaining_credits: number;
  valid_from: string;
  expires_at?: string | null | undefined;
  source_type: string;
  source_id: string | null;
  /** Whether a redeemed subscription cycle has another scheduled cycle after it. Absent when unknown or not applicable. */
  has_next_cycle?: boolean | null | undefined;
}

export interface BillingSubscription {
  package_code: string;
  package_version: string;
  status: "active" | "trialing" | "past_due" | "unpaid" | "paused";
  source_id: string;
  /**
   * Who sells and renews it: `stripe` (the web's checkout and portal), `apple` or `google` (that store's own
   * management), `comma` (a redeemed code). An older server does not send it.
   */
  provider?: string | undefined;
  plan?: BillingPlan | null | undefined;
  source_metadata?:
    | {
        cancel_at_period_end?: boolean | undefined;
        current_period_end?: number | null | undefined;
        scheduled_plan?:
          | { package_code: string; package_version: string; effective_at: number }
          | null
          | undefined;
      }
    | undefined;
}

export interface BillingTeamPool {
  status?: string | null | undefined;
  org_name?: string | null | undefined;
  purchased_seats?: number | null | undefined;
  pool_total_credits?: number | null | undefined;
  pool_used_credits?: number | null | undefined;
  pool_remaining_credits?: number | null | undefined;
  /** Of the pool's remaining credits, those from prepaid packs. An older server does not send them. */
  pool_prepaid_credits?: number | null | undefined;
  cft_billed_separately?: boolean | undefined;
  member_cap_credits?: number | null | undefined;
  member_used_credits?: number | null | undefined;
  member_remaining_credits?: number | null | undefined;
  effective_remaining_credits?: number | null | undefined;
  cap_is_custom?: boolean | undefined;
  period_start?: string | null | undefined;
  period_end?: string | null | undefined;
}

/** A workspace's balance and subscription. */
export interface BillingSummary {
  held_credits?: number;
  available_credits?: number;
  billing_account_id: string;
  /** The credits that pay for everything, hosted models included. */
  current_credits: number;
  /** The credits that pay only for cloud sandboxes and storage. An older server does not send them. */
  non_llm_credits?: number | undefined;
  non_llm_credits_expires_at?: string | null | undefined;
  workspace_kind?: WorkspaceKind | undefined;
  org_id?: string | null | undefined;
  org_name?: string | null | undefined;
  managed_by_org?: boolean | undefined;
  team_pool?: BillingTeamPool | null | undefined;
  active_subscription?: BillingSubscription | null | undefined;
  active_grants: BillingGrant[];
}

/** The credits the active grants started with, and how much of that is left (0–100, rounded). */
export interface CreditAllowance {
  percent: number;
  total: number;
}

/**
 * The current subscription cycle's credits: how much of what its grants were
 * issued with is used (0–100, rounded), when they expire, and the credits
 * outside them (signup grants, credit packs). Null without a subscription
 * grant, or when the server does not say what a grant was issued with.
 */
export interface PlanUsage {
  usedPercent: number;
  /** The earliest expiry of the cycle's grants: an annual plan's monthly grant expires before it renews. */
  resetsAt: string | null;
  /**
   * Whether the subscription ends when these credits expire (`true`) instead of resetting (`false`),
   * or `null` when whether another cycle follows cannot be determined (show only this batch's expiry date).
   */
  ends: boolean | null;
  otherCredits: number;
}

export type BillingValue =
  | { status: "loading" }
  /** Nothing could be read (`billing.refresh` tries again). */
  | { status: "unavailable" }
  | {
      status: "ready";
      workspace: { id: string; name: string };
      plans: BillingPlan[];
      summary: BillingSummary;
      allowance: CreditAllowance | null;
      planUsage: PlanUsage | null;
      /** The workspace's credits have no limit, as on a self-hosted instance. */
      unlimited: boolean;
      /** What this app's store sells; null where the app does not sell through one. */
      store: BillingStore | null;
    };

/**
 * The plans this app's store sells (`billing.storePurchase`), with the price the store words for this person, by plan
 * key. A plan the store does not sell, or whose price is not read yet, is absent.
 */
export interface BillingStore {
  provider: "apple" | "google";
  prices: Record<string, string>;
}

/** What a store purchase came to: recorded (the credits are there), waiting (on someone's approval, or on the server), given up, or rejected as unrecordable. */
export type StorePurchaseResult = {
  status: "recorded" | "pending" | "cancelled" | "unrecordable";
};

/**
 * A subscription the workspace depends on whose provider signed it out (`GET …/provider-warning`): it serves nothing
 * until the person signs in again.
 */
export interface ProviderWarning {
  /** The profile to sign in again. */
  profileId: string;
  /** Its catalog source (`claude`, `codex`). */
  provider: string;
  /** The profile's name or account, when it has one. */
  accountLabel: string | null;
  /** One sign-out of the profile: a dismissal holds for it alone. */
  epoch: string;
  /** The person closed this sign-out's notice: the account menu still leads to the sign-in. */
  dismissed: boolean;
}

export interface CreditWarning {
  percent: number;
  /** 0: no usable credits remain, including after every grant expired. */
  threshold: 0 | 5 | 10 | 50;
  /**
   * A Team Workspace's stop, by what ran out: the org's shared pool or this member's cap. Only a team warning has it,
   * always at threshold 0. It holds until the org adds credits: it cannot be dismissed.
   */
  scope?: "team_pool_exhausted" | "team_member_cap" | undefined;
}

/**
 * What a Team Workspace's member has run out of: the org's shared pool, else their own cap. A suspended pool (the
 * member is no longer in the org) or one not read says nothing.
 */
export function teamExhaustion(summary: BillingSummary): CreditWarning["scope"] {
  const pool = summary.team_pool;
  if (!pool || pool.status === "suspended") return undefined;
  if (
    typeof pool.pool_remaining_credits === "number" &&
    pool.pool_remaining_credits <= 0
  )
    return "team_pool_exhausted";
  if (
    typeof pool.member_remaining_credits === "number" &&
    pool.member_remaining_credits <= 0
  )
    return "team_member_cap";
  return undefined;
}

/** What changing to a plan would do, priced by Stripe. */
export interface BillingChangePreview {
  amount_minor: number;
  currency: string;
  proration_date: number;
  current_price_id: string;
  period_end: number;
  effect: "upgrade" | "downgrade" | "keep_current";
}

/** Where Stripe sends the person back to: the API's return page, with the app's environment. */
export interface BillingAutoTopupSettings {
  enabled: boolean;
  threshold_credits?: number;
  pack_version?: string;
  monthly_cap_credits?: number;
  payment_method_id?: string;
}

export type BillingAutoTopupUpdate =
  | { enabled: false }
  | (Required<Omit<BillingAutoTopupSettings, "enabled" | "payment_method_id">> & {
      enabled: true;
    });

export interface BillingReturn {
  apiBase: string;
  environment: string;
}

export interface TelegramIntegration {
  bot_url: string | null;
  bot_username: string | null;
  configured: boolean;
  link: {
    telegram_user_id: string;
    telegram_username: string | null;
    connection_id?: string | undefined;
    connected_at: number;
    updated_at: number;
  } | null;
  connection_active?: boolean | undefined;
  official_login_available: boolean;
  workspace_id: string;
  workspace_name: string;
}

/**
 * `workspace`: the account's one workspace (null until read, or when it has not exactly one: `error`). `attempt`: the
 * login under way (its state); `checks`: how many times the core has read it since, each a moment for the UI to see
 * whether its login window was closed (`telegram.cancel` with `closed`).
 */
export interface TelegramValue {
  workspace: string | null;
  state: TelegramIntegration | null;
  attempt: string | null;
  checks: number;
  error: boolean;
  busy: boolean;
}

/** Comma installed as an agent in one Linear organization (docs/architecture/DOMAIN_CONCEPTS.md#linear-agent-installation). */
export interface LinearInstallation {
  id: string;
  organization_id: string;
  organization_name: string | null;
  organization_url_key: string | null;
  /** This workspace installed Comma there and can remove it for everyone. */
  installer: boolean;
  /** Linear uninstalled Comma; connecting again installs it. */
  revoked: boolean;
  installed_at: string;
  updated_at: string;
}

/** The workspace's own Linear account in that organization: issues this person delegates become Tasks here. */
export interface LinearMember {
  id: string;
  linear_user_id: string;
  linear_user_name: string | null;
  linear_user_email: string | null;
  completion_state_policy: "unchanged" | "in_review" | "done";
  linked_at: string;
  updated_at: string;
}

export interface LinearIntegration {
  configured: boolean;
  installation: LinearInstallation | null;
  member: LinearMember | null;
  completion_state_policies: string[];
  workspace_id: string;
  workspace_name: string;
}

/**
 * `attempt`: the install under way (its state); `checks`: how many times the core has read the installation since,
 * each a moment for the UI to see whether the install window was closed (`linear.cancel` with `closed`).
 */
export interface LinearValue {
  state: LinearIntegration | null;
  attempt: string | null;
  checks: number;
  error: boolean;
  busy: boolean;
}

export interface WeChatConnection {
  connect_id: string;
  status: "pending" | "prepared" | "connected" | "error";
  login_status:
    | "wait"
    | "scaned"
    | "need_verifycode"
    | "expired"
    | "verify_code_blocked"
    | "binded_redirect"
    | "confirmed";
  connection_active: boolean;
  qrcode_url: string | null;
  expires_at: number;
  wechat_id?: string | undefined;
  bot_user_id?: string | undefined;
  connected_at?: number | undefined;
}

export interface WeChatIntegration {
  connection: WeChatConnection | null;
  pending: WeChatConnection | null;
}

/** `state` is null until the first read; `error`: the last read or change failed (`wechat.refresh` reads again). */
export interface WeChatValue {
  state: WeChatIntegration | null;
  error: boolean;
  busy: boolean;
}

export interface SignalAccount {
  e164?: string | null | undefined;
  state?: string | null | undefined;
  scope?: string | null | undefined;
}

export interface SignalIntegration {
  account?: SignalAccount | null | undefined;
  bindings: {
    binding_id: string;
    kind: "user" | "group";
    peer: string;
    display_name?: string | null | undefined;
    bound_at?: number | null | undefined;
    number?: string | null | undefined;
  }[];
  pending_claims: { claim_id: string; expires_at: number }[];
}

export interface SignalNumber {
  override?: SignalAccount | null | undefined;
  platform?: SignalAccount | null | undefined;
  effective?: SignalAccount | null | undefined;
}

/** `error`: the last read failed (`signal.refresh` reads again). */
export interface SignalValue {
  integration: SignalIntegration | null;
  number: SignalNumber | null;
  error: boolean;
  busy: boolean;
}

/** A new connection code: the message to send from Signal, and the number to send it to. Never kept. */
export interface SignalCode {
  claimId: string;
  command: string;
  number: string;
}

export interface IMessageAttempt {
  code: string;
  /** Unix seconds; the server drops the attempt after ten minutes. */
  expires_at: number;
  transport: "relay" | "photon";
  /** The phone number or email the code must come from. */
  sender_handle?: string | null | undefined;
  /** The Photon line to send the code to. */
  line_handle?: string | null | undefined;
}

export interface IMessageIntegration {
  photon_configured: boolean;
  connection_active: boolean;
  photon_online: boolean;
  pending_claim: IMessageAttempt | null;
  link: {
    sender_handle: string;
    transport: "relay" | "photon";
    connection_id: string;
    /** Unix seconds. */
    connected_at: number;
  } | null;
}

/** `state` is null until the first read; `error`: the last read failed (`imessage.refresh` reads again). */
export interface IMessageValue {
  state: IMessageIntegration | null;
  error: boolean;
  busy: boolean;
}

export interface LineAttempt {
  code: string;
  /** Unix seconds; the server drops the attempt after ten minutes. */
  expires_at: number;
  /** Opens a chat with Comma's LINE account with `link <code>` typed in. */
  message_url: string;
}

export interface LineIntegration {
  /** Comma's LINE account is set up on this deployment. */
  configured: boolean;
  basic_id?: string | null | undefined;
  add_friend_url?: string | null | undefined;
  connection_active: boolean;
  pending_claim: LineAttempt | null;
  link: {
    line_user_id: string;
    line_display_name?: string | null | undefined;
    connection_id: string;
    /** Unix seconds. */
    connected_at: number;
  } | null;
}

/** `state` is null until the first read; `error`: the last read failed (`line.refresh` reads again). */
export interface LineValue {
  state: LineIntegration | null;
  error: boolean;
  busy: boolean;
}

export type {
  CreatedWorkspaceApiKey,
  WorkspaceApiKey,
  WorkspaceApiKeyDraft,
} from "./workspace-api-keys.ts";

/** A Router API key as listed: never its plaintext. */
export interface RouterKey {
  key_id: string;
  name: string;
  prefix: string;
  status: "active" | "disabled";
  created_by?: string | undefined;
  created_at?: number | undefined;
  updated_at?: number | undefined;
  expires_at?: number | null | undefined;
  last_used_at?: number | null | undefined;
  post_message_url?: string | undefined;
}

/** A key just created, with its plaintext: answered to the caller only. */
export type RouterKeyCreated = RouterKey & { key: string; post_message_url: string };

/**
 * The workspace's node in its own Tailscale network. `login_url` is present while the node waits for a tailnet admin
 * to approve it: whoever opens it adds the node to their tailnet.
 */
export interface TailnetStatus {
  enabled: boolean;
  state:
    | "disabled"
    | "idle"
    | "starting"
    | "needs_login"
    | "needs_approval"
    | "running"
    | "error";
  approved: boolean;
  login_url: string | null;
  tailnet: string | null;
  node_name: string | null;
  login_name: string | null;
  node_tags: string[];
  addresses: string[];
  key_expiry: string | null;
  error: { code: string | null; message: string | null } | null;
  settings: TailnetSettings;
  updated_at: string | null;
}

export interface TailnetSettings {
  tags: string[];
  accept_routes: boolean;
  expected_tailnet: string | null;
}

/** A device in the tailnet that the workspace's node sees. */
export interface TailnetPeer {
  name: string;
  dns_name: string | null;
  ips: string[];
  os: string | null;
  online: boolean;
  tags: string[];
  routes: string[];
}

/** `status` is null until the first read; `error`: the last read failed (`tailnet.refresh` reads again). */
export interface TailnetValue {
  workspace: string | null;
  status: TailnetStatus | null;
  peers: TailnetPeer[] | null;
  error: boolean;
  busy: boolean;
}

export interface TaskRequestPerson {
  id: string;
  name: string | null;
  email: string | null;
  /** Their avatar's revision, when they have one. */
  avatar_id?: string | null | undefined;
}

export type TaskRequestMode = "review" | "auto_accept";
export type TaskRequestStatus =
  | "pending"
  | "accepted"
  | "declined"
  | "withdrawn"
  | "expired";

/**
 * Where an accepted request's Task runs, as the New task window chooses it: Comma's cloud (on a catalog model, or the
 * workspace's Task model without one), a coding sandbox with a GitHub repository, or one of the workspace's stations
 * on one of its runtimes. A null cloud model chooses the built-in model explicitly.
 */
export type TaskRequestRun =
  | { kind: "cloud"; model?: string | null; effort?: string }
  | {
      kind: "sandbox";
      repo: { owner: string; name: string; baseRef?: string };
      provider: string;
      model?: string;
      effort?: string;
      accountId?: string;
    }
  | {
      kind: "station";
      station: string;
      provider: string;
      model?: string;
      effort?: string;
    };

/** Who may send requests to the workspace: an open invite (`invited`, with its link) or a person's grant. */
export interface TaskRequestGrant {
  id: string;
  status: "invited" | "active" | "revoked";
  mode: TaskRequestMode;
  daily_limit: number;
  pending_limit: number;
  grantee: TaskRequestPerson | null;
  invite_url?: string | undefined;
  invite_expires_at?: number | null | undefined;
  created_at: number | null;
  /** When the person took the invite (seconds): they joined the account's People then. */
  accepted_at?: number | null | undefined;
  /** Taken from the owner's own invite link, not made back when the owner took someone else's. */
  from_invite?: boolean | undefined;
}

export interface CftRequestSource {
  kind: string;
  org_name: string | null;
  swarm_name: string | null;
  destination: {
    provider: string;
    chat_id: string | null;
    thread_id: string | null;
  } | null;
  reply: {
    status:
      | "pending_review"
      | "publishing"
      | "published"
      | "published_confirmed"
      | "suppressed"
      | "publish_uncertain";
    draft: string | null;
    published_content: string | null;
    published_at: number | null;
  } | null;
}

/** Sender-owned lifecycle state on a sent Task Request (independent of recipient's internal Task status). */
export type TaskRequestSenderStatus =
  | "pending"
  | "accepted"
  | "replied"
  | "completed"
  | "cancelled"
  | "declined"
  | "expired"
  | "archived";

/** Sender-owned actions on a sent Task Request. */
export type TaskRequestSentAction = "complete" | "cancel" | "archive" | "unarchive";

/** A request someone sent to the workspace. */
export interface TaskRequestIncoming {
  id: string;
  sender: TaskRequestPerson | null;
  title: string;
  content: string;
  status: TaskRequestStatus;
  decline_reason: string | null;
  task: { group_id: string | null; id: string } | null;
  /** The recipient's own Task status (for recipient-side lists, e.g. filtering archived Tasks). */
  task_status?: string | null | undefined;
  /** True when the sender cancelled this request on their own side. */
  sender_cancelled?: boolean | undefined;
  /** Unix seconds when the recipient archived this ended non-task request. */
  recipient_archived_at?: number | null | undefined;
  created_at: number | null;
  expires_at: number | null;
  cft?: CftRequestSource | undefined;
}

/** A workspace whose invite the person accepted: where they may send. */
export interface TaskRequestTarget {
  grant_id: string;
  workspace: {
    id: string;
    name: string | null;
    owner: TaskRequestPerson | null;
  };
  mode: TaskRequestMode;
  daily_limit: number;
  pending_limit: number;
  sent_today: number;
  pending: number;
}

/** A request the person sent, with its sender-side lifecycle state and any reported reply. */
export interface TaskRequestSent {
  id: string;
  workspace: TaskRequestTarget["workspace"] | null;
  title: string;
  content: string;
  status: TaskRequestStatus;
  /** Sender-side lifecycle state, independent of the recipient's internal Task status. */
  sender_status?: TaskRequestSenderStatus | undefined;
  /** Unix seconds when the sender archived this request, or null. */
  sender_archived_at?: number | null | undefined;
  decline_reason: string | null;
  /** Backwards-compatible status projection derived from `sender_status`. */
  task_status: string | null;
  /** The words the recipient's Router chose to report back, once reported. */
  reply: string | null;
  created_at: number | null;
  /** When the owner decided (accepted or declined). */
  decided_at: number | null;
  /** When the sender-side status or reported reply last changed. */
  task_updated_at: number | null;
}

/** A chat app's account (a Slack user) linked to the person's Comma account: Routers serving it act as them. */
export interface ProviderUserLink {
  id: string;
  provider: string;
  name: string | null;
  /** The chat account's email, as the chat app says it. */
  email: string | null;
  /** The organization it is in: a Slack workspace, or a Lark or Feishu tenant, else the Comma for Teams organization. */
  workspace: string | null;
  /** The bot it is linked through. */
  bot: string | null;
  linked_at: number | null;
}

/**
 * A person the account works with (People): they may send requests to the workspace, the account may send requests to
 * a workspace of theirs, or both. Made from the lists of `TaskRequestsValue`; nothing of its own is stored.
 */
export interface TaskRequestContact {
  /** Their user id. */
  id: string;
  name: string | null;
  email: string | null;
  /** Where their avatar is read, when they have one. */
  avatar: FileSource | null;
  /** Their grant to send requests to the workspace, with how the workspace takes them. */
  sends: { grant: string; mode: TaskRequestMode } | null;
  /** Their workspaces the account may send requests to; `full` when one takes no more now. */
  receives: { grant: string; workspace: string | null; full: boolean }[];
  /** Their requests waiting for the owner's decision, and the one that came first. */
  waiting: { count: number; first: string } | null;
  /** When the two last had to do with each other (seconds): the latest request either way, else the grant. */
  lastAt: number | null;
  /** The title of the latest request either way, if any. */
  lastTitle: string | null;
  /** A colleague the Team Workspace's owner blocked: they send it no requests until unblocked. */
  blocked?: true | undefined;
}

/** A person of a Collaborative Task and where they are in it. */
export interface CollaborationMember {
  /** The seat's id: what the host's resend names. */
  id?: string | undefined;
  person: TaskRequestPerson | null;
  /** The host's view of a seat no account took yet: the address it invited (someone not yet on Comma). */
  invited_email?: string | undefined;
  /** The name a guest gave when they joined by the emailed link without an account. */
  guest_name?: string | null | undefined;
  /** When the emailed link of a seat no account took stops opening (ISO 8601). */
  invite_expires_at?: string | null | undefined;
  status: "invited" | "active" | "declined" | "left" | "removed";
}

/** A Collaborative Task another person hosts, as one of the people it was started with sees it. */
export interface Collaboration {
  /** The invite's id: what joining, declining and leaving name. */
  id: string;
  status: "invited" | "active";
  title: string;
  /** The host's Task: its Workspace and Group are the host's, which the member reaches through this Task alone. */
  task: { id: string; group_id: string; workspace_id: string };
  host: TaskRequestPerson | null;
  members: CollaborationMember[];
  /** Its invited and active people besides its host. */
  member_count?: number | undefined;
  invited_at: number | null;
  /** The underlying Task's status (e.g. "active", "completed", "cancelled", "archived"), when reported by the server. */
  task_status?: string | null | undefined;
}

/** How many people one add to a Task together names at most (`collaborations.add`; the server's own bound). */
export const COLLABORATION_MAX_ADDED_PEOPLE = 20;

/** How long a note sent with a message into a Task together may be (`collaborations.forward`; the server's own bound). */
export const FORWARD_NOTE_MAX_CHARS = 2_000;

/**
 * Whether a hosted Task together takes people after it starts (`open`: a Team Workspace's Task started since open
 * membership), how many invited and active people it may hold besides its host (`limit`), and how many it holds now.
 */
export interface CollaborationMembership {
  open: boolean;
  limit: number;
  count: number;
}

/** `members` is null until the first read; empty for a Task that is not a Collaborative Task. */
export interface TaskMembersValue {
  members: CollaborationMember[] | null;
  /** As the server last said with the members; null until then or when it did not say. */
  membership?: CollaborationMembership | null | undefined;
}

/**
 * A Team Workspace's Task together a Message of the account's own Router chat or Task can be sent into
 * (`collaborations.forwardTargets`): one it hosts or is an active member of.
 */
export interface CollaborationForwardTarget {
  groupId: string;
  taskId: string;
  /** The account's own Team Workspace the Task opens in. */
  workspaceId: string;
  title: string;
  /** Its people, its host included. */
  memberCount: number;
  /**
   * Its first people, its host first (at most 8; `memberCount` says how many there are): their User id, and the name
   * and avatar the Task gives them where it does (a Task the account joined; one it hosts names only the ids).
   */
  people: CollaborationForwardPerson[];
  /** The account hosts it. */
  hosted: boolean;
  /**
   * The latest it is known to have been active (ms since the epoch): its last change for a Task the account hosts,
   * when the account was invited for one it joined (the memberships list says no more).
   */
  activeAt: number;
}

/** One of a `CollaborationForwardTarget`'s people. */
export interface CollaborationForwardPerson {
  id: string;
  name: string | null;
  avatar: FileSource | null;
}

/** `items` is null until the first read; `error`: the last read failed (`collaborations.refresh`). */
export interface CollaborationsValue {
  items: Collaboration[] | null;
  error: boolean;
}

export interface CftPersonalLink {
  org_id: string;
  org_name: string;
  linked_at: string | null;
}

export interface CftSwarmTargetGroup {
  org_id: string;
  org_name: string;
  swarms: { swarm_id: string; name: string }[];
}

export interface SentSwarmRequest {
  id: string;
  title: string;
  content: string;
  status:
    | "pending"
    | "queued"
    | "running"
    | "completed"
    | "failed"
    | "cancelled"
    | "dispatch_uncertain";
  report_content: string | null;
  created_at: number;
  recipient: { org_name: string; swarm_name: string; dashboard_url: string | null };
}

/** Each list is null until its first read; `error`: the last read of one failed (`taskRequests.refresh`). */
export interface TaskRequestsValue {
  workspace: string | null;
  /** The workspace's requests still waiting for its owner. */
  incoming: TaskRequestIncoming[] | null;
  /** Loaded requests in every status. */
  received: TaskRequestIncoming[] | null;
  incomingNextCursor?: string | null | undefined;
  /** Pending rows from the first page before older pages or direct reads. */
  incomingPageCount?: number | undefined;
  grants: TaskRequestGrant[] | null;
  targets: TaskRequestTarget[] | null;
  sent: TaskRequestSent[] | null;
  swarmSent?: { data: SentSwarmRequest[]; next_cursor: string | null } | undefined;
  swarmTargets?: CftSwarmTargetGroup[] | undefined;
  cftPersonalLinks?: CftPersonalLink[] | undefined;
  /** The person's linked chat accounts. */
  links: ProviderUserLink[] | null;
  /** How the workspace takes its owner's own requests, sent from a linked chat account. */
  own: TaskRequestMode | null;
  /** The people of the lists above, the latest first; null until both grants and targets are read. */
  people: TaskRequestContact[] | null;
  /** In a Team Workspace, the colleagues its owner blocked from sending requests to it; null elsewhere or unread. */
  blocked?: TaskRequestPerson[] | null | undefined;
  error: boolean;
}

/** `keys` is null until the first read; `error`: the last read failed (`routerKeys.refresh`). */
export interface RouterKeysValue {
  workspace: string | null;
  keys: RouterKey[] | null;
  error: boolean;
}

export type TaskLabel = {
  id: string;
  name: string;
  color: string;
  description?: string | undefined;
  created_at?: number | undefined;
  updated_at?: number | undefined;
  [key: string]: unknown;
};

export type TaskLabelProposal = {
  id: string;
  op: "create" | "update" | "delete" | "apply";
  payload: {
    labels?:
      | { id?: string | undefined; name: string; color: string; description: string }[]
      | undefined;
    conversation_id?: string | undefined;
    conversation_title?: string | undefined;
    [key: string]: unknown;
  };
  status: "pending" | "approved" | "rejected";
  application_status?: "pending" | "applied" | "conflict" | undefined;
  application_error?: string | undefined;
  summary?: string | undefined;
  proposed_by?:
    | {
        agent_id?: string | undefined;
        session_id?: string | undefined;
        [key: string]: unknown;
      }
    | undefined;
  /** The chat the Router was answering when it proposed; that chat offers the confirmation too. */
  source_conversation_id?: string | undefined;
  created_at?: number | undefined;
  resolved_at?: number | null | undefined;
  [key: string]: unknown;
};

export type TaskLabelApprovalPolicy = "ask" | "auto";

export type TaskLabelCatalog = {
  approval_policy: TaskLabelApprovalPolicy;
  labels: TaskLabel[];
  proposals: TaskLabelProposal[];
  colors: string[];
  updated_at?: number | undefined;
  [key: string]: unknown;
};

/** `catalog` as kept (null until read); `loading`: the first read is under way; `error`: the last read failed. */
export interface TaskLabelsValue {
  catalog: TaskLabelCatalog | null;
  error: boolean;
  loading: boolean;
}

/**
 * An Agent's request to a person in a Conversation (a Capability Request), as its card shows it. The server owns its
 * status and outcome; the first decision wins, and every device sees it. Connecting an account
 * (`oauth_authorization`), sharing a location (`location`) and using a phone (`computer_use_start`) have cards.
 */
export type AgentRequest =
  | AgentOAuthRequest
  | AgentLocationRequest
  | AgentPhoneRequest
  | AgentPluginRequest
  | AgentTaskCreateRequest
  | AgentBrowserControlRequest;

interface AgentRequestBase {
  id: string;
  /** `expired`: its deadline passed with no decision. `cancelled`: the Agent withdrew it. */
  status: "pending" | "completed" | "expired" | "cancelled" | "failed";
  /** Unix milliseconds. */
  expiresAt: number | null;
  createdAt: number | null;
  /** The person's message the Agent's turn served: the card sits under the reply to it. */
  sourceMessageId: string | null;
}

/** The Agent asks for this device's position, once. Neither the card nor the stream carries the coordinates. */
export interface AgentLocationRequest extends AgentRequestBase {
  type: "location";
  /** How a completed request ended. */
  outcome: "shared" | "declined" | null;
  location: {
    /** Why the Agent asks, in its words. */
    reason: string;
  };
}

export interface AgentLocationRequestsValue {
  requests: { id: string; group: string; conversation: string }[];
}

export interface LocationSharingValue {
  enabled: boolean;
}

/**
 * An Agent asks to use a person's phone in this Conversation (Salix's `env.android` on a computer's own phone). Only
 * the owner of the computer the phone is on allows or denies it (`agentRequests.decide`).
 */
export interface AgentPhoneRequest extends AgentRequestBase {
  type: "computer_use_start";
  outcome: "allowed" | "denied" | null;
  phone: { title: string; target: string; deviceId: string };
}

/**
 * A Router asks to install a plugin in the Workspace (`plugin.request_install`). The card installs it as the Plugins
 * page does (`plugin.install`); any install of it ends the request on the server.
 */
export interface AgentPluginRequest extends AgentRequestBase {
  type: "plugin_install";
  outcome: "installed" | "declined" | null;
  plugin: {
    id: string;
    name: string;
    /** Why the Agent asks, in its words. */
    reason: string;
    brand: string | null;
    /** The Workspace it goes into. */
    workspace: string;
  };
}

/**
 * An Agent paused cloud browser mutations (`browser.request_control`) and asks the person to take over (for sign-in,
 * 2FA, or a manual step) and return control when finished.
 */
export interface AgentBrowserControlRequest extends AgentRequestBase {
  type: "browser_control";
  outcome: "returned" | "closed" | null;
  browser: {
    agentId: string;
    sessionId: string;
    url: string | null;
    title: string | null;
  };
}

/** What a New task card created when the person confirmed it. */
export interface AgentTaskCreateResult {
  kind: "task" | "request" | "together";
  conversationId?: string;
  groupId?: string;
  requestId?: string;
  targetLabel?: string;
  modelLabel?: string;
}

/**
 * A Router asks the person to pick parameters (machine or recipient, kind, and model) for a new Task
 * (`task.request_create`, e.g. from `/new-task`). The card creates it and reports completion so the Router resumes.
 */
export interface AgentTaskCreateRequest extends AgentRequestBase {
  type: "task_create";
  outcome: "created" | "declined" | null;
  taskCreate: {
    prompt: string;
    title: string | null;
    result: AgentTaskCreateResult | null;
  };
}

export interface AgentOAuthRequest extends AgentRequestBase {
  type: "oauth_authorization";
  /** How a completed request ended. */
  outcome: "connected" | "declined" | null;
  oauth: {
    provider: string;
    alias: string;
    /** Why the Agent asks, in its words. */
    reason: string;
    scopes: string[];
    /** The page to authorize on, while the request waits. */
    authorizationUrl?: string;
    /** The account it connected. */
    account?: string;
    /** What a secret is called, in the Agent's words. */
    label?: string;
    /** What the person fills in on the card first, while the request waits. */
    input?: AgentRequestInput;
  };
}

/**
 * `secret`: a value such as an API key, which ends the request. `app`: the Workspace's own app, after which the
 * request waits on the provider's page as any other.
 */
/** One value a secret asks for: shown as typed unless `secret`, and may be left empty when `optional`. */
export interface AgentRequestField {
  name: string;
  label: string;
  secret: boolean;
  optional: boolean;
}

export type AgentRequestInput =
  /** A secret with `fields` asks for each of them; without, for one value. */
  | { kind: "secret"; label?: string; helpUrl?: string; fields?: AgentRequestField[] }
  | { kind: "app"; helpUrl?: string; redirectUri?: string }
  /** A CLI login in a Task's sandbox: a device code to confirm on the page, a page alone, or a page's code to paste. */
  | { kind: "device"; code: string }
  | { kind: "open" }
  | { kind: "paste" };

export interface AgentRequestsValue {
  requests: AgentRequest[];
  /** Nothing read yet. */
  loading: boolean;
  /** The last read failed; the stream retries. */
  error: boolean;
}

export type CondensedWorkspace = {
  enabled: boolean;
  revision: number;
  statements: { id: string; text: string }[];
  bytes: number;
  recommended_max_bytes: number;
  max_bytes: number;
  removed_ids?: string[] | undefined;
  [key: string]: unknown;
};

/** `state` is null until read; `error`: the last read failed (no workspace, or no answer). */
export interface CondensedWorkspaceValue {
  group: string | null;
  state: CondensedWorkspace | null;
  error: boolean;
}

export interface VoiceKey {
  key_id: string;
  name: string;
  prefix: string;
  status: "active" | "disabled";
  created_by?: string | undefined;
  created_at?: number | undefined;
  updated_at?: number | undefined;
  expires_at?: number | null | undefined;
  last_used_at?: number | null | undefined;
  sessions_url?: string | undefined;
  readiness_url?: string | undefined;
}

/** A voice key just created, with its plaintext: answered to the caller only. */
export type VoiceKeyCreated = VoiceKey & { key: string; sessions_url: string };

export interface VoiceIntegration {
  lines: string[];
  numbers: {
    e164: string;
    carrier?: string | null | undefined;
    line?: string | null | undefined;
    verified_at?: number | null | undefined;
    pin_set: boolean;
    pin_locked_until?: number | null | undefined;
    status: "verified" | "locked";
  }[];
  /** Phone calls: needs a platform line. */
  readiness: { ready: boolean; reason?: string | null | undefined };
  /** Calls over the voice API (the desktop's, voice clients'): no line needed. Absent from older servers. */
  call_readiness?:
    | { ready: boolean; reason?: string | null | undefined }
    | null
    | undefined;
  sessions_url?: string | null | undefined;
  readiness_url?: string | null | undefined;
  preferences: VoicePreferences;
  /** The preset voice names. */
  voices: string[];
}

/** A short spoken sample of a call voice: base64 audio of `contentType`. */
export interface VoicePreview {
  contentType: string;
  audio: string;
}

/** A call voice: a preset by name, or the workspace's custom voice. */
export type VoiceChoice = { kind: "preset"; name: string } | { kind: "custom" };

/** What a workspace's calls speak with (null voice: the platform's), and whether they speak as the Router. */
export interface VoicePreferences {
  voice: VoiceChoice | null;
  custom_voice: {
    name: string;
    description: string;
    /** Names this voice's samples a client keeps; a new voice has a new one. Absent from older servers. */
    sample_key?: string | null | undefined;
  } | null;
  router_calls: boolean;
}

/** What the Router is doing on a call (`call.state`): hearing the caller, talking, thinking, or doing delegated work. */
export type VoiceCallState = "listening" | "speaking" | "thinking" | "working";

/**
 * How the Router takes a call (`call.mode`): talking (`voice`), or doing work on a computer with little speech, its
 * steps shown as text (`cua`).
 */
export type VoiceCallMode = "voice" | "cua";

/**
 * One turn of a call's live captions: consecutive transcript fragments of one speaker (`caller` or `agent`), newest
 * last. `final` is false while the turn's latest fragment may still change.
 */
export interface VoiceCallTranscript {
  id: number;
  role: "caller" | "agent";
  text: string;
  final: boolean;
}

/** Work the Router took on during a call (`delegation.updated`), with the Task it runs as, when it has one. */
export interface VoiceCallDelegation {
  id: string;
  status: "started" | "progress" | "done" | "failed";
  summary: string | null;
  taskId: string | null;
  taskTitle: string | null;
  /** The `id` of the `voiceCall.sendCommand` that made it, as Salix echoes it; null for spoken requests. */
  clientRequestId: string | null;
}

/** A local file on the caller's computer presented during a voice call (`call.file`). */
export interface VoiceCallFile {
  id: string;
  deviceId: string;
  path: string;
  label?: string;
}

/**
 * The desktop's voice call: none (`idle`), dialled and waiting for the Router (`calling`), talking (`connected`,
 * since `connectedAt`, epoch ms), or the socket dropped and the call is being resumed (`reconnecting`, at most 15 s).
 * `available` is whether this app can call at all (the desktop's).
 */
export interface VoiceCallValue {
  available: boolean;
  phase: "idle" | "calling" | "connected" | "reconnecting";
  /** This app's number for the call, new for each; null while idle. A request or a hang-up can name it. */
  generation: number | null;
  /** The server's id for the active voice call (`session.started.call_id`); null while idle or calling. */
  callId: string | null;
  /**
   * The call takes text only (`initialMode` `cua`): the window plays and records nothing, and Main keeps the socket
   * alive. False while idle.
   */
  textOnly: boolean;
  workspace: string | null;
  muted: boolean;
  connectedAt: number | null;
  /** The name the call speaks as (the Router's, or `Comma`), once Salix says; null before. */
  agentName: string | null;
  /** Whether the call speaks as the Router; null until Salix says. */
  routerCall: boolean | null;
  /** What the Router is doing; null until Salix says. */
  callState: VoiceCallState | null;
  /** How the Router takes the call, as Salix last said (`call.mode`); `voice` until it says otherwise. */
  callMode: VoiceCallMode;
  /** The computer a `cua` call works on, as Salix last said; null when it said none or the call is `voice`. */
  callDeviceId: string | null;
  /** The newest turns of the call's captions, oldest first (at most 40). */
  transcripts: readonly VoiceCallTranscript[];
  /** The call's delegations, oldest first: every one still running and the 8 newest finished. */
  delegations: readonly VoiceCallDelegation[];
  /** Local files presented during the call (`call.file`, at most 8, deduplicated by id). */
  files?: readonly VoiceCallFile[];
  /** Why the last call ended unexpectedly (e.g. `"billing_unavailable"`), cleared on next start, hang-up, account change, or `voiceCall.dismissEnd`. */
  lastEnd?: {
    id: number;
    phase: "calling" | "connected";
    reason: string;
  } | null;
}

/** What the window's call audio measured (`voiceCall.reportAudio`), sent to Salix as `client.metrics`. */
export interface VoiceCallAudioStats {
  /** Times the Router's audio ran out since the call began. */
  underruns: number;
  /** How much of the Router's audio is held back to absorb late frames, in ms. */
  bufferMs: number;
  /** How much the Router's frames vary in arrival time, in ms. */
  jitterMs: number;
}

/** Each half is null until read; its error is whether its last read failed (`voice.refresh`). */
export interface VoiceValue {
  workspace: string | null;
  integration: VoiceIntegration | null;
  keys: VoiceKey[] | null;
  integrationError: boolean;
  keysError: boolean;
}

export interface DeviceRuntime {
  provider: string;
  device_runtime_id: string;
  readiness_checked_at?: number | undefined;
  readiness_valid_until?: number | undefined;
  auth?:
    | {
        mode?: string | undefined;
        backend?: string | undefined;
        status?: string | undefined;
      }
    | undefined;
  status?: string | undefined;
  version?: string | undefined;
  issue?: string | undefined;
  message?: string | undefined;
}

export interface Device {
  disconnected_at?: number | null | undefined;
  system_info?:
    | {
        client_source?: string | undefined;
        hostname?: string | undefined;
        cpu_model?: string | undefined;
        memory_total?: number | undefined;
        os_type?: string | undefined;
        os_version?: string | undefined;
      }
    | undefined;
  device_id: string;
  /** What it was set up as: absent for a computer, `stillfail` for a still.fail station. */
  device_kind?: string | null | undefined;
  name: string;
  alias?: string | null | undefined;
  status: "connected" | "disconnected";
  allows_operations: boolean;
  /** The computer's one access value (a server from before says only `allows_operations`). */
  access?: DeviceAccess | undefined;
  /** The station its Connector proved it runs; absent until one did. */
  station_id?: string | null | undefined;
  /**
   * Whether that station serves the computer's display on the mesh. When an older server leaves it out, the core infers
   * it from the platform (`screenSaid`: `darwin` or no OS true, another OS false); such a true only lets the client try.
   */
  screen_view?: boolean | undefined;
  /** Whether it takes Tasks: `ready`, `offline`, `device_needs_station`, `station_outdated` (or a later reason). */
  tasks_readiness?: string | undefined;
  /** The models its station's profiles enable, by runtime. */
  task_models?: Record<string, string[]> | undefined;
  os?: string | undefined;
  arch?: string | undefined;
  updated_at?: number | undefined;
  device_runtimes: DeviceRuntime[];
}

/** A one-time command that installs a station and adds its computer to a workspace, until `expiresAt` (Unix s). */
export interface DeviceEnrollment {
  command: string;
  expiresAt: number;
}

/** How far the workspace's agents may go on a computer: nothing, reading, or everything. */
export type DeviceAccess = "off" | "read" | "full";

/** A computer as shown: each runtime says whether its readiness still holds now (`fresh`). */
export type ShownDevice = Omit<Device, "device_runtimes"> & {
  isCommaDevice?: boolean;
  /**
   * A still.fail station (`device_kind` `stillfail`): it takes Tasks with the models it reports (`task_models`), has no
   * access value and answers no coding-agent check, so the core never checks it.
   */
  isStillfailStation?: boolean;
  device_runtimes: (DeviceRuntime & { fresh: boolean })[];
};

export interface DevicesValue {
  workspace: string | null;
  /** The signed-in person's own computers that connected at least once. */
  devices: ShownDevice[];
  /** The workspace's Cloud VM, shown apart (null: it has none). */
  cloud: ShownDevice | null;
  hasMore: boolean;
  /** The first read (or a page asked for) is under way. */
  loading: boolean;
  /** The last read failed. */
  failed: boolean;
  /** Runtime checks under way or failed, by computer. */
  checks: Record<string, "pending" | "failed">;
}

/** The Comma account as stations know it, and its workspaces. */
export interface StationsHomeValue {
  /**
   * unavailable: this app reaches no station; signed_out: no one is signed in; loading: the first read is under way
   * with nothing kept; error: it failed with nothing kept (`reason`).
   */
  state: "unavailable" | "signed_out" | "loading" | "ready" | "error";
  reason?: string;
  account: { id: string; email: string; name: string } | null;
  workspaces: { id: string; name: string; role: string }[];
}

/**
 * This device's connection to a station: being opened, open, being opened again after it went, or not open (why in
 * `message`; tried again shortly).
 */
export type StationLinkState = "connecting" | "online" | "reconnecting" | "offline";

/** How an open connection to a station runs: straight to it, through an iroh relay, or through Salix (the last resort). */
export type StationVia = "direct" | "relay" | "salix";

export interface StationRow {
  /** Its endpoint id. */
  id: string;
  name: string;
  version: string | null;
  /** Connected to Comma now (its presence). */
  present: boolean;
  /** When it was enrolled (Unix seconds), and by whom. */
  enrolledAt: number | null;
  enrolledBy: string | null;
  /** `via` while it is online, once the endpoint said. */
  link: { state: StationLinkState; message?: string; via?: StationVia };
  /** True when `/overview` reported Salix Connector authentication rejection (`auth_required`). */
  connectorAuthRequired?: boolean;
  /** True when `/overview` completed in this workspace with 0 runnable profiles. */
  noModels?: boolean;
}

export interface StationsValue {
  workspace: string;
  stations: StationRow[];
  /** This device's connections to the stations of the person's own computers, when the host keeps them. */
  ownComputers?: {
    id: string;
    name?: string;
    deviceId?: string;
    link: StationRow["link"];
    connectorAuthRequired?: boolean;
    noModels?: boolean;
  }[];
  /** The first read is under way with nothing kept. */
  loading: boolean;
  /** Why the last read failed. */
  error?: string;
}

/**
 * How a station's agent stands: at work (`running`, `queued`), done, asking (`needs_you`), failed (`failure` says how),
 * stopped (unexpectedly or on request), not started, or waiting on something it watches (`waiting`, `watching`).
 * `detail`: what it needs, what it finished with, or what it waits for, in its own words.
 */
export interface StationAgentState {
  status:
    | "running"
    | "queued"
    | "done"
    | "needs_you"
    | "failed"
    | "stopped_unexpectedly"
    | "stopped"
    | "idle"
    | "waiting"
    | "watching";
  detail?: string;
  failure?: "rate_limit" | "auth" | "model" | "exited" | "other";
}

/** One chat on a station, as the Stations list shows it. */
export interface StationChatItem {
  /** The chat's session key on its station. */
  id: string;
  station: string;
  stationName: string;
  /** Reached now (this device's connection to it is open, or it is connected to Comma). */
  stationOnline: boolean;
  thread: number | null;
  title: string | null;
  unread: boolean;
  /** Everything in it is done and seen: it shows faded. */
  settled: boolean;
  /** What its dot says: failed, waiting for someone, at work, or done and unread. */
  tone: "alert" | "wait" | "busy" | "done" | null;
  /** The line under the title: a question waiting (its first line), an agent's state, or done. */
  line:
    | { kind: "decision"; text: string }
    | { kind: "agent"; state: StationAgentState }
    | { kind: "done" }
    | null;
  /** Its last message, on one line (empty: only files). */
  preview: string | null;
}

export interface StationChatDay {
  /** Days before today (-1: the pinned chats). */
  daysAgo: number;
  /** That day's weekday (0 Sunday) and date, in this device's time zone. */
  weekday: number;
  month: number;
  day: number;
  pinned: boolean;
  items: StationChatItem[];
}

export interface StationChatsValue {
  workspace: string;
  /** A reachable station's chats are not read yet. */
  loading: boolean;
  days: StationChatDay[];
}

/** A card's or question's options, recommended ones last. */
export interface StationCardShown {
  type: string;
  options?: { label: string; detail?: string; recommended?: boolean }[];
  placeholder?: string;
  /** Who decides: the viewer, someone else (by name or email), or no one yet. */
  decider: { kind: "you" } | { kind: "other"; name: string } | { kind: "none" };
}

export interface StationDecisionMessage {
  seq: number;
  author: string;
  text: string;
}

/** A card, or an agent's question, waiting for the viewer. */
export interface StationDecision {
  station: string;
  stationName: string;
  session: string;
  thread: number;
  seq: number;
  title: string | null;
  /** Set aside on this device: listed last. */
  deferred: boolean;
  message: StationDecisionMessage;
  /** The messages just before it. */
  before: StationDecisionMessage[];
  card: StationCardShown;
}

export interface StationDecisionsValue {
  workspace: string;
  loading: boolean;
  items: StationDecision[];
}

export interface StationLongJob {
  id: string;
  name: string;
  state: string;
  station: string;
  /** Its station's name, when the workspace has more than one. */
  stationName: string | null;
  /** The chat it belongs to: its title, and whether it is archived; null when it is in none. */
  chat: { title: string | null; archived: boolean } | null;
  /** How long it has run. */
  age: { unit: "seconds" | "minutes" | "hours" | "days"; n: number };
}

export interface StationJobsValue {
  workspace: string;
  /** Services (they listen on a port), then jobs; an empty group is left out. */
  groups: { kind: "services" | "jobs"; jobs: StationLongJob[] }[];
}

/** A profile a new Task can run on (`stations.profiles`): its runtimes, and its models (none: the runtime's own). */
export interface StationProfile {
  id: string;
  name: string;
  runtimes: string[];
  /** The model it runs when none is chosen. */
  model: string | null;
  models: string[];
  /** Runtime-reported model capabilities from `check.modelEfforts`: runtime -> model -> levels. */
  modelEfforts?: Record<string, Record<string, string[]>>;
}

/** What a person may set a Task's status to (`stations.setStatus`). */
export type StationTaskMark = "done" | "cancelled" | "in_progress";

/** A file a message carries, where the station keeps it. */
export interface StationAttachment {
  name: string;
  path: string;
  size: number;
}

/** What a station's device tools allow Comma's agents: nothing, reading files, or everything. */
export type StationToolsAccess = "off" | "read" | "full";

/** A runtime that a station can update in place (`POST /updates`). */
export type StationRuntimeUpdateKind = "claude" | "codex" | "cursor" | "copilot";

/** One runtime's update status as reported by a station (`GET /overview`, `POST /updates`). */
export interface StationRuntimeUpdate {
  id: string;
  name: string;
  installed: boolean;
  version?: string | undefined;
  latest?: string | undefined;
  newer: boolean;
  updatable: boolean;
  note?: string | undefined;
  state: "idle" | "updating" | "failed";
  progress?: string | undefined;
  percent?: number | undefined;
  done?: string | undefined;
  message?: string | undefined;
}

/** A one-time enrollment for a new station: the command that installs and enrolls it, until `expiresAt` (Unix s). */
export interface StationEnrollment {
  token: string;
  command: string;
  expiresAt: number;
}

export interface ComputeWorkload {
  id: string;
  environment_id: string;
  name?: string | undefined;
  revision?: number | undefined;
  generation?: number | undefined;
  deletion?:
    | {
        phase: string;
        request_id: string;
        error?: string | null | undefined;
        [key: string]: unknown;
      }
    | null
    | undefined;
  location?:
    | {
        provider: string;
        registration_id?: string | undefined;
        allocation_id?: string | undefined;
        /** The Comma Device of an Agent VMM registration (the devices list's `device_id`). */
        device_id?: string | undefined;
      }
    | undefined;
  actions?:
    | { rename: boolean; delete: boolean | null; retry?: boolean | undefined }
    | undefined;
  uses?:
    | {
        kind: string;
        id: string;
        label?: string | undefined;
        relation_id?: string | undefined;
      }[]
    | undefined;
  uses_truncated?: boolean | undefined;
  runtime_policy?:
    | {
        image?: string | null | undefined;
        entrypoint?: string[] | null | undefined;
        command?: string[] | null | undefined;
        egress_mode?: string | null | undefined;
        resources: {
          pid_max?: number | undefined;
          writable_quota_bytes?: number | undefined;
        };
      }
    | undefined;
  owner?:
    | { kind: string; workload_id: string; environment_id: string }
    | null
    | undefined;
  kind: string;
  desired_state?: string | undefined;
  observed_state: string;
  phase?:
    | "stopped"
    | "draining"
    | "action_required"
    | "ready"
    | "waiting_connection"
    | "allocating"
    | "starting"
    | "unknown"
    | "deleting"
    | "deleted"
    | "cloud_retired"
    | undefined;
  phase_observed_at?: string | undefined;
  updated_at?: string | undefined;
  /** Why the current generation is not ready yet; `retryable: false` needs an action. */
  problem?:
    | {
        code:
          | "capacity_unavailable"
          | "image_unavailable"
          | "runtime_instance_changed"
          | "host_unreachable"
          | "other";
        retryable: boolean;
      }
    | null
    | undefined;
}

export interface ComputeProjection {
  can_manage?: boolean | undefined;
  workspace_name?: string | null | undefined;
  environments: {
    id: string;
    desired_state: string;
    observed_state: string;
    can_create?: boolean | undefined;
    create_unavailable_reason?: string | null | undefined;
  }[];
  workloads: ComputeWorkload[];
  next_workload_cursor?: string | null | undefined;
}

/**
 * `creation`: a Shell asked for whose answer has not come (its request id is kept on the device); `accepted`: the
 * Shell the last creation made, until the list shows it; `error`: the last read failed.
 */
export interface ComputeValue {
  workspace: string | null;
  projection: ComputeProjection | null;
  error: boolean;
  creation: {
    requestId: string;
    environmentId: string;
    name?: string | undefined;
  } | null;
  accepted: ComputeWorkload | null;
  /** A creation receipt or recovered creation detail could not be read; the list may still be current. */
  creationReadError?: boolean | undefined;
  /** The current visit exhausted its read budget while an observation is still unresolved. */
  observationPaused?: boolean | undefined;
  /** The one outgoing deletion currently observed; per-target request metadata remains authoritative. */
  deletion?:
    | {
        workloadId: string;
        requestId: string;
        generation?: number | undefined;
        uncertain: boolean;
        canContinue?: boolean | undefined;
        terminal?: { phase: string; proof?: unknown } | undefined;
        workload?: ComputeWorkload | undefined;
      }
    | null
    | undefined;
}

/** `message_id`: the Message whose text matched, when the server names it. */
export interface TaskSearchResult {
  content_match?:
    | {
        highlights: { end: number; start: number }[];
        message_id?: string | undefined;
        snippet: string;
      }
    | undefined;
  conversation_id: string;
  highlights: { end: number; start: number }[];
  matched_field: "title" | "content";
  message_id?: string | undefined;
  snippet: string;
  title: string;
  updated_at?: number | undefined;
}

/** The Messages of one Task that match a query, oldest first. `invalid`: the query is too short or refused (400). */
export interface TaskMessageSearchValue {
  status: "ready" | "error" | "invalid";
  messageIds: string[];
}

/** A search's answer. `invalid`: the query is too short, or the server refused it (400). */
export interface TaskSearchValue {
  status: "ready" | "error" | "invalid";
  scope: { groupId: string; workspaceId: string } | null;
  results: TaskSearchResult[];
}

/** A file or image an Agent attached to a Task Message (`taskFiles.list`): its bytes are attachment `index` of `message_id`. */
export interface TaskFile {
  conversation_id: string;
  task_title: string;
  message_id: string;
  seq: number;
  index: number;
  type: "file" | "image";
  file_name: string;
  mime_type: string | null;
  size: number;
  /** When the Message was sent, in ms. */
  created_at: number;
  /** A Task together's file: its place in the Task's own folder, read from there instead of a Message. */
  path?: string;
}

/**
 * A page of Task files, newest first. `indexing`: the server is still indexing the files of older Messages after a
 * release; `error`: it could not answer.
 */
export interface TaskFilesValue {
  status: "ready" | "indexing" | "error";
  files: TaskFile[];
  nextCursor: string | null;
  /**
   * A Team Workspace's Task together: the read-only repository snapshots in its imports folder, which `files` then
   * leaves out, and the person's own Workspace that lists repositories to import. Absent on any other Task.
   */
  repoSnapshots?: TaskRepoSnapshots;
  /**
   * A Team Workspace's Task together: the account may import Feishu or Lark documents into it, and the snapshots it
   * holds, which `files` then leaves out. Absent for every other Task (a personal Workspace's Task together included).
   */
  docImports?: TaskDocImports | undefined;
}

/** A Task together's read-only GitHub repository snapshots, and where the person imports one from. */
export interface TaskRepoSnapshots {
  /** The person's own Team Workspace: its GitHub connection lists the repositories (`coding.repos`) and imports. */
  workspaceId: string;
  snapshots: RepoSnapshot[];
  /**
   * The changes a sandbox returned to the Task's folder (outside `imports/`), each one a pull request the person may
   * review and open against a snapshot. Absent while there are none.
   */
  changes?: RepoSnapshotChanges[];
}

/** A sandbox's change to a repository snapshot: its `changes.tar.gz`, and the `deleted.txt` beside it if any. */
export interface RepoSnapshotChanges {
  /** The added and modified files at their repository paths, as a Task file path. */
  changesPath: string;
  /** One deleted repository path per line, in the same folder; null when the sandbox deleted nothing. */
  deletedPath: string | null;
}

/** What a sandbox's change to a snapshot is, as the server computed it (`collaborations.previewRepoSnapshotPr`). */
export interface RepoSnapshotPrPreview {
  /** What the person reviewed: the pull request is opened only of this. */
  proposalSha256: string;
  owner: string;
  repo: string;
  /** The branch the pull request goes into: the snapshot's `ref`. */
  baseRef: string;
  baseSha: string;
  files: RepoSnapshotPrFile[];
  additions: number;
  deletions: number;
  /**
   * The files whose change is not shown whole (`binary` or `truncated`): the person confirms them before the pull
   * request can be opened.
   */
  unshown: string[];
}

/** One file of a snapshot's change. Line counts and `patch` are null where the server did not diff it. */
export interface RepoSnapshotPrFile {
  path: string;
  status: "added" | "modified" | "deleted";
  additions: number | null;
  deletions: number | null;
  binary: boolean;
  truncated: boolean;
  /** A unified diff against the snapshot. */
  patch: string | null;
}

/** The pull request a person opened of a snapshot's change (`collaborations.createRepoSnapshotPr`). */
export interface RepoSnapshotPr {
  url: string;
  number: number;
  branch: string;
}

/**
 * One repository snapshot: `repo-<owner>__<repo>.tar.gz` in the Task's imports folder, as its metadata file
 * (`repo-<owner>__<repo>.json`) describes it.
 */
export interface RepoSnapshot {
  /** `<owner>__<repo>` in lower case: what a removal names. */
  slug: string;
  owner: string;
  repo: string;
  /** The branch, tag or commit it was imported at. */
  ref: string;
  /** The commit `ref` named when it was imported. */
  baseSha: string;
  sizeBytes: number;
  /** The user who imported it. */
  importedBy: string;
  /** When, as ISO 8601. */
  importedAt: string;
  /** The tarball, as a file of the Task's folder (opened and downloaded as one). */
  file: TaskFile;
  /** The person imported it or hosts the Task: they may remove it. */
  removable: boolean;
}

/** Whether the account may import document snapshots into a Task together (`collaborations.docImportAccess`). */
export interface TaskDocImportAccess {
  /** The account hosts the Task: it may remove any snapshot, not only its own. */
  host: boolean;
}

/** A Team Task together's document snapshots, as its folder holds them (`TaskFilesValue.docImports`). */
export interface TaskDocImports extends TaskDocImportAccess {
  snapshots: TaskDocSnapshot[];
}

/**
 * A read-only snapshot of one Feishu or Lark document in a Team Task together's folder, as the front matter the server
 * wrote says (`@comma/core/doc-snapshots`). Its file opens as any of the Task's files.
 */
export interface TaskDocSnapshot {
  /** `<provider>-<doc_token>`: what `collaborations.deleteDocSnapshot` names. */
  slug: string;
  provider: "feishu" | "lark";
  /** The document's title when it was imported; null when the header could not be read. */
  title: string | null;
  /** The link it was imported from, without its query: what a refresh imports again. */
  sourceUrl: string | null;
  /** The User id of who imported or last refreshed it. */
  importedBy: string | null;
  /** ISO 8601. */
  importedAt: string | null;
  /** The account may remove it: it imported it last, or it hosts the Task. */
  removable: boolean;
  file: TaskFile;
}

/** A Task file search's answer, as `TaskSearchValue`; `indexing` as in `TaskFilesValue`. */
export interface TaskFileSearchValue {
  status: "ready" | "error" | "invalid" | "indexing";
  scope: { groupId: string; workspaceId: string } | null;
  files: TaskFile[];
}

export type Skill = {
  skill_id: string;
  name: string;
  description?: string | undefined;
  location: string;
  source?: string | undefined;
  activation?: string | undefined;
  [key: string]: unknown;
};

export type SkillDetail = Skill & { content: string; files: string[] };

interface LinkPerson {
  /** Their avatar, read as a `link-preview-avatar` file; none from an older server, or for a host Comma does not read. */
  avatarRef?: string | null;
  avatarUrl: string | null;
  name: string;
}

/** A link's rich preview, one shape per provider (`linkPreview`). */
export type LinkPreview =
  | {
      kind: "web_page";
      href: string;
      title: string;
      description: string | null;
      siteName: string;
      image: string | null;
      icon: string | null;
    }
  | {
      kind: "outlook_message" | "outlook_event";
      href: string;
      excerpt: string;
      sender: string | null;
      startsAt: number | null;
      title: string;
      receivedAt?: number | null;
      recipients?: string | null;
      body?: string | null;
    }
  | {
      kind: "gmail_message";
      href: string;
      title: string;
      sender: string | null;
      recipients?: string | null;
      receivedAt?: number | null;
      excerpt: string;
      body?: string | null;
    }
  | {
      kind: "github_pull_request";
      href: string;
      additions: number | null;
      author: {
        avatarRef?: string | null;
        avatarUrl: string | null;
        login: string;
      } | null;
      changedFiles: number | null;
      deletions: number | null;
      number: number;
      repository: string;
      state: "open" | "closed" | "merged" | "draft";
      title: string;
      updatedAt: number | null;
    }
  | {
      kind: "linear_issue";
      href: string;
      assignee: LinkPerson | null;
      identifier: string;
      priority: number | null;
      priorityLabel: string | null;
      project: string | null;
      state: {
        color: string | null;
        name: string;
        type: "triage" | "backlog" | "unstarted" | "started" | "completed" | "canceled";
      } | null;
      team: string | null;
      title: string;
      updatedAt: number | null;
    }
  | {
      kind: "notion_page";
      href: string;
      archived: boolean;
      createdAt: number | null;
      icon: string | null;
      parent: "workspace" | "database" | "page";
      title: string;
      updatedAt: number | null;
    }
  | {
      kind: "google_calendar_event";
      href: string;
      allDay: boolean;
      attendeeCount: number | null;
      endsAt: number | null;
      location: string | null;
      meetingUrl: string | null;
      organizer: { name: string } | null;
      startsAt: number | null;
      status: "confirmed" | "tentative" | "cancelled";
      title: string;
      updatedAt: number | null;
    }
  | {
      kind: "slack_message";
      href: string;
      author: LinkPerson | null;
      channel: { id: string; name: string | null };
      postedAt: number | null;
      text: string;
    }
  | {
      kind: "google_drive_file";
      href: string;
      fileKind:
        | "document"
        | "spreadsheet"
        | "presentation"
        | "form"
        | "folder"
        | "pdf"
        | "file";
      modifiedAt: number | null;
      owner: LinkPerson | null;
      size: number | null;
      title: string;
    }
  | {
      kind: "stillfail_chat";
      href: string;
      ref: string;
      title: string;
      stationName: string | null;
      status: "need" | "running" | "done" | "failed";
      note: string | null;
      updatedAt: number | null;
      offline: boolean;
      messages: {
        seq: number;
        authorKind: "agent" | "person";
        author: string | null;
        text: string;
        createdAt: number | null;
        card: {
          type: string;
          choice: string | null;
          closed: boolean;
          options: string[];
        } | null;
      }[];
    };

/**
 * The app's update: `downloading` while one found is downloaded, with how far it got in percent (`progress`, null
 * until the host first says); `ready` once one waits for a restart.
 */
export type AppUpdateValue = {
  downloading: boolean;
  progress: number | null;
  ready: { productName: string; version: string } | null;
};

/** A task's conversation preview: `messages` the last read (shown while a newer one loads, or after one failed). */
export type TaskConversationValue = {
  status: "loading" | "ready" | "failed";
  messages?: ChatMessage[];
};

/** `revoked`: the server no longer shows this task to the account (403 or 404); `failed`: it could not be read now. */
/** A Task's bound Worker, as its participant feed says. `active`: working now (a waiting or stopped one is not). */
export interface TaskWorker {
  /** Stable avatar identity: the public actor ID, else the Participant ID. */
  avatarId: string;
  name: string;
  participantId: string;
  active: boolean;
  /** Stopped with an error and not working again yet, so the Task waits on nobody until it is retried or reported. */
  failed?: boolean;
  /** The maker of the model it runs (`comma` for Comma's own), whose mark stands for it; absent when not known. */
  vendor?: string;
  /** The canonical tool the Worker is actively executing (e.g. `image.generate`), when active. */
  toolName?: string;
}

/** `taskWorkers`' value, by Task id: its Worker, null when none is bound yet; absent before its feed said. */
export type TaskWorkersValue = Record<string, TaskWorker | null>;

/**
 * Where a chat file's bytes are (`files.read`): a message's attachment (its position `index`), an agent's blob, or a
 * file uploaded to the group (`/uploads/…`).
 */
export type FileSource =
  | {
      source: "attachment";
      group: string;
      conversation: string;
      message: string;
      index: number;
    }
  | {
      source: "agent-blob";
      group: string;
      agent: string;
      blobRef: { hash: string; kind: "blob"; size: number; uuid: string };
    }
  | { source: "group-file"; group: string; path: string; task?: string | undefined }
  /** The signed-in person's avatar at a revision of their profile. */
  | { source: "avatar"; revision: string }
  /** The avatar of the person who sent a Task request to the workspace, for its owner. */
  | { source: "sender-avatar"; workspace: string; request: string; revision: string }
  /** The avatar of the person a request the signed-in person sent went to. */
  | {
      source: "recipient-avatar";
      request: string;
      revision: string;
      workspace?: string;
    }
  /** The avatar of a person the signed-in person may send requests to, through their grant. */
  | { source: "target-avatar"; grant: string; revision: string; workspace?: string }
  /** The avatar of a person who holds an active grant on the signed-in person's workspace. */
  | { source: "grant-avatar"; workspace: string; grant: string; revision: string }
  /** The avatar of a Team colleague (the owner of `colleague`, another Team Workspace of the same org). */
  | {
      source: "colleague-avatar";
      workspace: string;
      colleague: string;
      revision: string;
    }
  /** The avatar of a person in a Collaborative Task the signed-in person hosts or joined. */
  | {
      source: "collaboration-avatar";
      group: string;
      task: string;
      user: string;
      revision: string;
    }
  /** The avatar of an AI cursor requester on a Whiteboard. */
  | {
      source: "whiteboard-avatar";
      group: string;
      board: string;
      user: string;
      revision: string;
    }
  /** The avatar of a person on a link preview or of a GitHub repository owner, by the reference the server signed (`avatarRef`). */
  | { source: "link-preview-avatar"; ref: string }
  /** A Team Workspace's org icon, at the `icon_hash` its overview names (`revision`). */
  | { source: "team-icon"; workspace: string; revision: string }
  /** A Team Workspace's org icon as any of its members reads it (`orgIconUrl`), at its `orgIconHash` (`revision`). */
  | { source: "org-icon"; workspace: string; revision: string }
  /** A signed UI CAS media asset (`/v1/comma/cas/ui/...`) rendered by Declarative / CIR views. */
  | { source: "ui-cas-media"; path: string };

/** A chat file's bytes, and the type the server gave them ("" when none). */
export interface FileBytes {
  bytes: Uint8Array;
  type: string;
}

/** One span of a chat file (`files.readRange`): its bytes, the file's type, and the whole file's size. */
export interface FileRange extends FileBytes {
  size: number;
}

/**
 * `dynamicUi`'s value: the widget's JSON (`ui`), or why it cannot show: `load`, it could not be read; `display`, it is
 * over 256 KiB or no JSON.
 */
export type DynamicUiValue =
  | { status: "loading" }
  | { status: "ready"; ui: unknown }
  | { status: "failed"; kind: "load" | "display"; reason: string };

/** `dynamicUiState`'s value: the widget's own state and its cards' progress, each as JSON text; null when none was saved. */
export interface DynamicUiStateValue {
  state: string | null;
  cards: string | null;
}

/** A Slack channel the composer's @ menu lists (`slackDirectory`). */
export type SlackChannel = {
  id: string;
  name: string;
  /** The person joined it. */
  member: boolean;
  teamId: string;
};

/** A person in Slack the composer's @ menu lists (`slackDirectory`). */
export type SlackPerson = {
  id: string;
  name: string;
  handle: string;
  /** Reads their avatar through `link-preview-avatar`; none without one. */
  avatarRef: string | null;
  teamId: string;
};

export type SlackDirectory = { channels: SlackChannel[]; people: SlackPerson[] };

export interface OnboardingTaskRequiredPlugin {
  id: string;
  name: string;
  brand: string;
  installed: boolean;
}

export interface OnboardingTaskCard {
  id: string;
  title: string;
  reason: string | null;
  prompt: string;
  brand: string;
  requiredPlugins: OnboardingTaskRequiredPlugin[];
}

export interface OnboardingTasksValue {
  source: "computer" | "starter";
  deviceName: string | null;
  observedAt: number | null;
  tasks: OnboardingTaskCard[];
}

export interface OnboardingComputerContextInput {
  workspace: string;
  deviceName?: string | null;
  platform?: "macos" | "windows" | "linux" | null;
  installedApps?: string[];
  activeRepos?: Array<{
    name: string;
    branch?: string | null;
    remoteHost?: string | null;
    updatedAt?: number | null;
  }>;
  recentDocs?: Array<{
    name: string;
    ext?: string | null;
    updatedAt?: number | null;
  }>;
}

/** A follow-up the person can send next (`chatSuggestions`): `label` names it, `prompt` is the message itself. */
export interface ChatSuggestion {
  id: string;
  label: string;
  prompt: string;
}

/** A Task a message can mention (`mentionTasks`); `updatedAt` is 0 when the server gave none. */
export interface MentionTask {
  id: string;
  status: string;
  /** The state of the Task's Loop, for its status bucket. */
  loopState?: string | undefined;
  title: string;
  updatedAt: number;
}

/** A participant's browser as the server describes it. */
export interface SessionBrowserBinding {
  agent_id: string;
  session_id: string;
  status: string;
  control: "agent" | "handoff_pending" | "human" | "disconnected";
  busy: boolean;
  shared_storage?: boolean | undefined;
  storage_error?: string | null | undefined;
  updated_at: string;
}

/** Current cloud Registration facts; local request execution belongs to native. */
export type ComputeNodeRegistrationValue = {
  hostBound?: boolean;
  deviceId?: string;
  connected?: boolean;
  status: "processing" | "ready" | "stopped" | "action_required" | "removed";
  workActivity: "idle" | "active" | "unknown";
  errorCode?: string;
  shellPhase?:
    | "not_initialized"
    | "preparing"
    | "ready"
    | "failed"
    | "deleting"
    | "deleted";
};

export type ComputeNodeAuthorizationValue = {
  descriptor: string | undefined;
  registrationId: string;
};

/** The session lease desktop Main acts for, named in its calls (`computeNode.*`, `connector.*`). */
export type HostSessionLease = {
  audience: string;
  authorityInstanceId: string;
  generation: number;
  sessionId: string;
};

/** A shown `browserView`, as its topic names it. */
export type BrowserViewRef = {
  workspace: string;
  agent: string;
  session: string;
  viewer: string;
};

/** What a browser viewer is doing: reading its tabs, connecting, who controls the tab, or the stream stopped. */
export type BrowserViewStatus =
  | "loading"
  | "connecting"
  | "agent"
  | "human"
  | "waiting"
  | "disconnected";

/**
 * Why a browser viewer stopped or refused: its tabs, stream, a control command or input failed, input piled up, or
 * the browser still runs an earlier operation (`busy`).
 */
export type BrowserViewError =
  | "tabs"
  | "stream"
  | "control"
  | "queueFull"
  | "input"
  | "busy";

/** One of a browser's tabs. */
export interface BrowserViewTab {
  tab_id: string;
  title: string;
  url: string;
}

export interface BrowserViewDialog {
  id?: string | number | undefined;
  type: string;
  message: string;
  default_prompt?: string | null | undefined;
}

/**
 * An input the person sends a browser they control (the server's CDP-shaped events, text to type, or an http(s)
 * address the tab goes to).
 */
export type BrowserViewInput =
  | { type: "text"; text: string }
  | { type: "navigate"; url: string }
  | {
      type: "keyDown" | "keyUp";
      key: string;
      code: string;
      keyCode: number;
      modifiers: number;
    }
  | {
      type: "mousePressed" | "mouseReleased" | "mouseMoved" | "mouseWheel";
      x: number;
      y: number;
      button: "none" | "left" | "right" | "middle";
      clickCount: number;
      buttons?: number;
      modifiers: number;
      deltaX?: number;
      deltaY?: number;
    };

/**
 * `browserView`'s value: the tabs and the selected one, who controls it, whether this viewer does, the browser's last
 * storage problem (absent until the server said), what failed, whether a control command is under way, and the newest
 * frame (JPEG, base64; `seq` grows with each).
 */
export interface BrowserViewValue {
  tabs: BrowserViewTab[];
  tab: string;
  status: BrowserViewStatus;
  controlling: boolean;
  storageError?: string | null;
  error: BrowserViewError | null;
  pending: boolean;
  switchingTab?: boolean | undefined;
  dialogPending?: boolean;
  dialog?: BrowserViewDialog | null;
  restoredText?: string | undefined;
  restoredTab?: string | undefined;
  restoredTextSeq?: number | undefined;
  closed?: boolean;
  frame: { seq: number; data: string; width: number; height: number } | null;
}

/** `sessionBrowser`'s value: the ready browser, or none (`browser: null`); null before the first read answered. */
export type SessionBrowserValue = { browser: SessionBrowserBinding | null } | null;

/** A Task in the Task panel's list; `updatedAt` as the server gave it (0 when it gave none). */
export interface GroupTask {
  id: string;
  title: string;
  status: string;
  updatedAt: number;
  activityStatus: string;
  loop?: TaskLoop | undefined;
}

/** A Task a station hosts (a chat on the station's own page), as the station last reported it to Comma. */
export interface StationTask {
  /** `station:<station>:<thread>`. */
  id: string;
  station: string;
  /** The Device that runs the station. */
  device: string | null;
  thread: string;
  title: string | null;
  status: string;
  createdBy: string | null;
  createdAt: number | null;
  lastActivityAt: number | null;
  runtime: string | null;
  model: string | null;
  /** The Group's label ids a person set on it (kept by its station). */
  labels: string[];
  /**
   * The machine that hosts it, as this device knows the workspace's stations (a desktop keeps them linked): its name,
   * and whether it is online (connected to Comma, or reached by this device). Null where none is known (an app that
   * reaches no station).
   */
  machine: { name: string; online: boolean } | null;
}

/**
 * `stationTasks`' value: `state` `ready` once read this run, `kept` while what the device kept shows (before the read,
 * or after it failed: `failed` then), `unavailable` without a workspace.
 */
export interface StationTasksValue {
  state: "ready" | "kept" | "unavailable";
  failed?: boolean;
  tasks: StationTask[];
}

/**
 * `groupTasks`' value: null while the first page is read; `failed`, it could not be read (nothing of before shown).
 * `more`: `idle` while a next page can be read, `loading` while it is, `failed` when it could not be (the list stays).
 */
export type GroupTasksValue =
  | null
  | { status: "failed" }
  | {
      status: "ready";
      tasks: GroupTask[];
      more: "none" | "idle" | "loading" | "failed";
    };

/** `groupTask`'s value: null while read; `failed`, it could not be read now. */
export type GroupTaskValue =
  | null
  | { status: "ready"; preview: CommaConversationPreview; loop?: TaskLoop }
  | { status: "failed" };

export type TaskPreviewValue =
  | { status: "loading" }
  | { status: "ready"; preview: CommaConversationPreview }
  | { status: "revoked" }
  | { status: "failed" };

/** `missing`: the server has no preview of the link (or could not read it); the generic card is the answer. */
export type LinkPreviewValue =
  | { status: "loading" }
  | { status: "ready"; preview: LinkPreview }
  | { status: "missing" };

export type MarkKind =
  | "taskReviewSeen"
  | "inboxDeleted"
  | "inboxUnread"
  | "chatTaskDismissed"
  | "codingPullRequestPromptDismissed";

/** Id → the projection revision (`updatedAt`) at which the mark was made. */
export interface MarksValue {
  marks: Record<string, number>;
}

/** The Group chat of a workspace (`workspaceChat`). */
export interface WorkspaceChat {
  workspaceId: string;
  groupId: string;
  conversationId: string;
  createdAt?: number | undefined;
  updatedAt?: number | undefined;
}

/**
 * `workspaceChat`: `chat` is the chat resolved, or (`kept`) the one this device found before, shown until the server
 * confirms or replaces it (it stays through an `error`). `provisioning`: the workspace being made, and how long the
 * core waits before it asks again. `hidden`: the account has no such workspace; `unauthorized`: the session ended.
 */
export interface WorkspaceChatValue {
  status: "loading" | "provisioning" | "ready" | "hidden" | "unauthorized" | "error";
  chat: WorkspaceChat | null;
  kept: boolean;
  provisioning?: { workspaceId: string; groupId: string; retryAfterSeconds: number };
}

export {
  getWorkspaceCapabilities,
  type WorkspaceCapability,
} from "./workspace-capabilities.ts";

export type WorkspaceKind = "standard" | "guest" | "team";

export interface WorkspaceSummary {
  id: string;
  groupId: string;
  name: string;
  kind?: WorkspaceKind | undefined;
  orgId?: string | null | undefined;
  orgName?: string | null | undefined;
  /** A Team Workspace's org: none on other kinds, and from a server before them. */
  orgSlug?: string | undefined;
  /** Its org icon, a `/v1` path versioned by `orgIconHash`. */
  orgIconUrl?: string | undefined;
  orgIconHash?: string | undefined;
  /** For showing or hiding admin UI only: the server authorizes every org change itself. */
  orgRole?: "owner" | "admin" | "member" | undefined;
  orgStatus?: string | undefined;
  /** Present only when the workspace is not yet ready (e.g. "provisioning" or "suspended"). */
  status?: "provisioning" | "failed" | "suspended" | undefined;
  cftConnected?: boolean | undefined;
}

/**
 * The name a workspace is shown by wherever several are told apart: a team workspace by its organization, a guest
 * workspace by its own name, the person's own by `personal` (in the reader's language).
 */
export function workspaceLabel(
  workspace: Pick<WorkspaceSummary, "kind" | "name" | "orgName">,
  personal: string
): string {
  if (workspace.kind === "team") return workspace.orgName || workspace.name || personal;
  if (workspace.kind === "guest") return workspace.name || personal;
  return personal;
}

/**
 * A workspace's name with who pays for what is done in it, where a send or a call starts: a team workspace says its
 * organization pays (`Acme · Company funded`), the person's own needs no more than its name.
 */
export function workspaceFundedLabel(
  workspace: Pick<WorkspaceSummary, "kind" | "name" | "orgName">,
  personal: string,
  companyFunded: string
): string {
  const label = workspaceLabel(workspace, personal);
  return workspace.kind === "team" ? `${label} · ${companyFunded}` : label;
}

// The native Notch contract allows 2048 characters; one truncated line shows far fewer.
export const MAX_NOTCH_PROGRESS_LENGTH = 200;

/**
 * Picks the single-line progress shown under a running Task's title in the
 * Notch: a live Worker step when valid, otherwise the Task's latest agent text,
 * or "" when neither adds anything beyond the title.
 */
export function selectNotchProgress({
  latestAgentText,
  step,
  title,
}: {
  latestAgentText?: string | undefined;
  step?: string | undefined;
  title: string;
}): string {
  return (
    normalizeNotchProgress(step, title) ||
    normalizeNotchProgress(latestAgentText, title)
  );
}

function normalizeNotchProgress(text: string | undefined, title: string): string {
  if (!text) return "";
  const singleLine = text.replace(/\s+/g, " ").trim();
  if (!singleLine) return "";
  const normalizedTitle = title.replace(/\s+/g, " ").trim();
  if (normalizedTitle && singleLine.toLowerCase() === normalizedTitle.toLowerCase()) {
    return "";
  }
  const codePoints = Array.from(singleLine);
  return codePoints.length > MAX_NOTCH_PROGRESS_LENGTH
    ? codePoints.slice(0, MAX_NOTCH_PROGRESS_LENGTH).join("").trimEnd()
    : singleLine;
}

/** `workspace`: null when the account has none. */
export interface ResolvedWorkspace {
  status: "loading" | "ready" | "error";
  workspace: WorkspaceSummary | null;
  /**
   * With no `prefer`: whether a workspace was ever selected (`workspace.select`) for this account, rather than the
   * first one taken by default.
   */
  selected?: boolean;
  /**
   * The team workspace the app worked in left the account's list (the person left the organization or was removed).
   * `workspace` is then null and nothing falls back to another workspace until one is selected (`workspace.select`).
   */
  lost?: WorkspaceSummary;
}

export interface WorkspacesValue {
  status: "loading" | "ready" | "error";
  activeWorkspaceId: string | null;
  workspaces: WorkspaceSummary[];
  /** As `ResolvedWorkspace.lost`: `activeWorkspaceId` is then null. */
  lost?: WorkspaceSummary;
  /**
   * Whether the server lets this account create a Team Workspace (the Team Workspace feature flag). Absent until the
   * list was read; a server that does not say lets it not.
   */
  canCreateTeamWorkspace?: boolean;
  /** Effective account flags from the workspace list or the last successful desktop settings update. */
  proactivityEnabled?: true;
  pointToAskEnabled?: true;
}

export interface TeamWorkspaceInvitation {
  bindingId: string;
  bindingVersion: number;
  orgId: string;
  orgName: string;
  commaEmail: string;
  invitedAt: string | null;
  /** The admin who sent the invitation; null when unknown. */
  invitedByName: string | null;
  invitedByEmail: string | null;
}

/** What `teamWorkspaces.checkSlug` answers: the slug as the server keeps it, and why it is not free. */
export interface TeamWorkspaceSlugAvailability {
  available: boolean;
  normalizedSlug: string;
  reason: "invalid_format" | "reserved" | "taken" | null;
}

/** A Team Workspace `teamWorkspaces.create` made, with its Organization. */
export interface CreatedTeamWorkspace {
  workspace: WorkspaceSummary;
  organization: { id: string; name: string; slug: string };
}

export interface TeamWorkspaceInvitationsValue {
  status: "loading" | "ready" | "error";
  degraded: boolean;
  invitations: TeamWorkspaceInvitation[];
}

export interface TeamColleague {
  bftUserId: string;
  commaUserId?: string | null | undefined;
  workspaceId?: string | null | undefined;
  name: string | null;
  email: string | null;
  /** Where their avatar is read, when they have one. */
  avatar: FileSource | null;
  connected: boolean;
}

export interface TeamColleaguesValue {
  status: "loading" | "ready" | "error";
  workspaceId: string | null;
  colleagues: TeamColleague[];
}

/** A person's role in a Comma for Teams organization. */
export type TeamOrgRole = "owner" | "admin" | "member";

/** A model the org allows or defaults to, as CFT labels it. `choice` is the stored choice, sent back as it is. */
export interface TeamAdminModelOption {
  key: string | null;
  label: string | null;
  choice: unknown;
}

/** The org profile of a Team Workspace's organization (`overview.general`). Every member sees it. */
export interface TeamAdminGeneral {
  org_id: string;
  name: string;
  slug: string;
  status?: string | null | undefined;
  default_locale: string | null;
  has_icon: boolean;
  /** Changes with the icon: the revision a surface reads the icon at (`team-icon` file source). */
  icon_hash: string | null;
  icon_etag?: string | null | undefined;
  my_role: TeamOrgRole;
  member_count: number;
  owner_count: number;
  admin_count: number;
  billing_tier: "managed" | "self_serve" | "unmanaged" | null;
  billing_available: boolean;
  subscription_active: boolean | null;
  seat_limit: number | null;
  /** The CFT dashboard sign-in link for this org (its settings for an owner or admin); null when not configured. */
  cft_dashboard_url: string | null;
}

/** Seat accounting: a seat is an org membership; a Team Workspace binding takes no further seat. */
export interface TeamAdminSeats {
  seat_consumption_rule: string;
  /** Null for an unmanaged org or while billing is unknown; 0 for self-serve. */
  purchased_seats: number | null;
  directory_member_count: number;
  occupied_seats: number;
  /** Managed orgs only. */
  remaining_seats: number | null;
  over_purchased_seats: boolean;
  /**
   * The most members the org may have now: the seats paid for, narrowed at once by a decrease waiting for renewal or
   * an increase not paid yet. Null when the org is not limited by seats (managed elsewhere, or seats not sold).
   */
  seat_limit?: number | null | undefined;
  /** The seat count a change under way asks for (a decrease waiting for renewal, or an increase waiting for payment). */
  pending_target?: number | null | undefined;
  /** The operation key of that change, for an owner or admin to resume it with the same key. */
  pending_operation_key?: string | null | undefined;
  active_bindings_count: number;
  pending_bindings_count: number;
}

export interface TeamAdminCapabilities {
  can_update_org: boolean;
  can_manage_members: boolean;
  /** Whether an invitation now has a free seat. Absent from an older server, which did not limit by seats. */
  can_invite?: boolean | undefined;
  /** Whether the viewer may buy, add or remove self-serve seats (`teamAdmin.seatCheckout`, `teamAdmin.changeSeats`). */
  can_manage_seats?: boolean | undefined;
  /** Whether the org still sells credit top-ups; false once its seats are sold by the seat. */
  can_topup?: boolean | undefined;
  can_manage_models: boolean;
  /** False for the org's only owner, who must hand the role on first. */
  can_leave_org: boolean;
  is_sole_owner: boolean;
}

export interface TeamAdminModelPolicy {
  /** Empty: every model is allowed. */
  allowed_models: TeamAdminModelOption[];
  default_router_model: TeamAdminModelOption | null;
  default_task_model: TeamAdminModelOption | null;
}

/** The live role's capabilities; the model policy and counts for an owner or admin only (null for a member). */
export interface TeamAdminPermissions {
  my_role: TeamOrgRole;
  capabilities: TeamAdminCapabilities;
  model_policy: TeamAdminModelPolicy | null;
  department_count: number | null;
  search_grant_count: number | null;
}

/** Whether SSO is on; its connection summary for an owner or admin only. No secret is ever in it. */
export interface TeamAdminSecurity {
  sso_enabled: boolean;
  provider?: string | null | undefined;
  allowed_domains?: string[] | undefined;
  default_role?: string | null | undefined;
  client_secret_configured?: boolean | undefined;
  last_verified_at?: string | null | undefined;
  cft_security_url?: string | null | undefined;
}

export type TeamAdminPoolStatus =
  | "not_provisioned"
  | "no_active_window"
  | "active"
  | "exhausted";

/** The org credit pool this period. Credits are millionths of a US dollar; the amounts for an owner or admin only. */
export interface TeamAdminPool {
  status: TeamAdminPoolStatus;
  period_start: string | null;
  period_end: string | null;
  granted_credits?: number | undefined;
  used_credits?: number | undefined;
  remaining_credits?: number | undefined;
  expiring_credits?: number | undefined;
  prepaid_credits?: number | undefined;
  default_member_cap_credits?: number | undefined;
}

/** The viewer's own monthly cap and use in this Team Workspace. */
export interface TeamAdminMemberUsage {
  status?: string | null | undefined;
  cap_credits: number | null;
  cap_is_custom: boolean;
  monthly_used_credits: number;
  remaining_credits: number | null;
  effective_remaining_credits?: number | null | undefined;
}

/** `team_pool_exhausted` wins over `member_cap_exhausted`: an empty pool refuses every member. */
export type TeamAdminExhaustion =
  | "none"
  | "team_pool_exhausted"
  | "member_cap_exhausted";

export interface TeamAdminUsage {
  billing_tier: "managed" | "self_serve" | "unmanaged" | null;
  /** An older self-serve org without seat billing. Kept for older servers; the seat fields say the rest. */
  upgrade_placeholder?: boolean | undefined;
  /**
   * The Stripe status of the self-serve seat subscription (`active`, `past_due`, `unpaid`, `paused`, `trialing`), or
   * null when none runs: the org buys its first seats through `teamAdmin.seatCheckout`.
   */
  seat_subscription_status?: string | null | undefined;
  can_topup?: boolean | undefined;
  payer_label_kind: string;
  /** False while the usage snapshot cannot be read. */
  available: boolean;
  pool: TeamAdminPool | null;
  me: TeamAdminMemberUsage | null;
  exhaustion_state: TeamAdminExhaustion | null;
}

/** This Workspace's own plugins (Comma side); `available: false` when they could not be read. */
export interface TeamAdminPlugins {
  available: boolean;
  catalog_count?: number | undefined;
  installed_count?: number | undefined;
  installed?:
    | { id: string; name: string; category?: string | null | undefined }[]
    | undefined;
}

export interface TeamAdminSkills {
  available: boolean;
  count?: number | undefined;
}

export interface TeamAdminMcp {
  available: boolean;
  count?: number | undefined;
  by_status?:
    | { connected: number; needs_authorization: number; failed: number }
    | undefined;
  servers?:
    | { id: string; name: string; status: string; tools?: number | undefined }[]
    | undefined;
}

/** `GET /v1/comma/workspaces/:ws/team-admin/overview`, shaped by the viewer's live role. */
export interface TeamAdminOverview {
  workspace_id: string;
  general: TeamAdminGeneral;
  seats: TeamAdminSeats;
  permissions: TeamAdminPermissions;
  security: TeamAdminSecurity;
  usage: TeamAdminUsage;
  plugins: TeamAdminPlugins;
  skills: TeamAdminSkills;
  mcp: TeamAdminMcp;
}

/**
 * `teamAdmin`: `overview` is the last one read (kept through a failed read). `error`: the code of the last failed read
 * (`forbidden`, `not_team_workspace`, `bft_subsystem_unavailable`…), null after a read succeeds.
 */
export interface TeamAdminValue {
  status: "loading" | "ready" | "error";
  workspace: string;
  overview: TeamAdminOverview | null;
  error: string | null;
}

export interface TeamAdminMemberBinding {
  binding_id: string;
  binding_status: string;
  binding_version: number;
  comma_email: string | null;
  team_workspace_id: string | null;
}

/** One member row. The detail fields only on every row for an owner or admin, and on the viewer's own row. */
export interface TeamAdminMember {
  bft_user_id: string;
  name: string | null;
  email: string | null;
  role: TeamOrgRole;
  joined_at: string | null;
  is_self: boolean;
  user_status?: string | null | undefined;
  sso_provider?: string | null | undefined;
  binding?: TeamAdminMemberBinding | null | undefined;
  usage?:
    | {
        cap_credits: number | null;
        cap_is_custom: boolean;
        monthly_used_credits: number;
        remaining_credits: number | null;
      }
    | null
    | undefined;
  /** Where their avatar is read, when their Team Workspace is active and they have one. */
  avatar?: FileSource | null | undefined;
}

export interface TeamAdminMemberPage {
  view: "admin" | "directory";
  members: TeamAdminMember[];
  total: number;
  limit: number;
  offset: number;
  next_offset: number | null;
  query: string | null;
}

/** `teamAdminMembers`: as `teamAdmin`, for one page of the member directory. */
export interface TeamAdminMembersValue {
  status: "loading" | "ready" | "error";
  workspace: string;
  page: TeamAdminMemberPage | null;
  error: string | null;
}

/** `PATCH …/team-admin/general` answer: the org profile as saved. */
export interface TeamAdminGeneralSaved {
  org_id: string;
  name: string;
  slug: string;
  default_locale: string | null;
  has_icon: boolean;
  icon_hash: string | null;
  team_projection_version: number;
}

/** `PATCH …/team-admin/models` answer: the model policy as saved (stored choices). */
export interface TeamAdminModelsSaved {
  org_id: string;
  allowed_models: unknown[];
  default_router_model: unknown;
  default_task_model: unknown;
  team_projection_version: number;
}

/** Why a slug cannot be taken; null when it can. */
export type TeamSlugUnavailable = "invalid_format" | "reserved" | "taken";

export interface TeamSlugAvailability {
  /** The slug as CFT normalized it. */
  slug: string;
  available: boolean;
  reason: TeamSlugUnavailable | null;
}

/** `POST /v1/comma/workspaces/:ws/leave` answer: the account left the org; the Workspace is suspended. */
export interface TeamWorkspaceLeft {
  status: string;
  org_id: string;
  workspace_id: string;
  binding_version: number | null;
  sync: string | null;
}

/** A member write's answer as CFT gives it (`member`, `outcome`, `removed`, `sync`); read again after it. */
export type TeamAdminMemberWrite = Record<string, unknown>;

/** A Stripe page to open: the first seats' checkout or the seat subscription's portal. */
export interface TeamSeatSession {
  url: string;
}

/**
 * A seat change the server took. `pending` is an increase whose prorated invoice waits for payment (Stripe keeps it
 * for 23 hours): `quantity` is still the seats paid for, and no other change is taken until it settles.
 */
export interface TeamSeatChange {
  operation_key: string;
  quantity: number;
  pending: boolean;
}

/** The signed-in account's profile. `locale`: the account's app language, null until a device reports one. */
export interface Profile {
  id: string;
  email: string;
  name?: string | null | undefined;
  avatar_id?: string | null | undefined;
  locale?: string | null | undefined;
}

/** `error`: the read failed and nothing is kept (`profile.refresh` reads again). */
export interface ProfileValue {
  status: "loading" | "ready" | "error";
  profile: Profile | null;
}

/** One of the account's open sessions: where it signed in (as the server knows it), and whether it is this one. */
export interface AccountSession {
  id: string;
  deviceLabel: string | null;
  clientKind: string | null;
  clientPlatform: string | null;
  /** Epoch seconds. */
  authenticatedAt: number | null;
  lastSeenAt: number | null;
  current: boolean;
}

/**
 * A file downloaded to the device: `ready` with its `path` in the host's download directory, `downloading` with what
 * arrived of `total` (null while not known), `failed` (`network`: worth starting again; `unavailable`: the server
 * refused it, has it no more, or it was not the file asked for), or `idle`.
 */
export interface DownloadValue {
  status: "idle" | "downloading" | "ready" | "failed";
  received: number;
  total: number | null;
  path: string | null;
  failure: "network" | "unavailable" | null;
  /** How many times the file was asked to start or stop: a state with a higher count came after such a call. */
  asked: number;
}

/**
 * A file a media element plays: `ready` with the `url` it reads in ranges, `opening`, `failed` (not a file that can be
 * read in ranges, or its URL could not be opened), or `unsupported` (a file the host can only read whole, with
 * `files.read`). On the desktop app the URL is Main's, which adds the session's credential to each read and is
 * forgotten once no window shows the topic; elsewhere it is the server's media URL for an attachment, which names the
 * session and expires on its own (it is minted again while shown).
 */
export interface FileStreamValue {
  status: "opening" | "ready" | "failed" | "unsupported";
  url: string | null;
}

/** `error`: the first read failed (`accountSessions.refresh` reads again). */
export interface AccountSessionsValue {
  status: "loading" | "ready" | "error";
  sessions: AccountSession[];
}

/** `error`: nothing is kept and the last read failed (`skills.refresh` reads again). */
export interface SkillsValue {
  status: "loading" | "ready" | "error";
  skills: Skill[];
}

/**
 * `failure`: the briefing could not be read (`unavailable`), or a refresh was refused by the hourly budget
 * (`rate_limited`, until a run starts or a new briefing arrives). `discovering`: the first source listing is awaited.
 */
export interface RecommendationsValue {
  /** The workspace shown: `workspace`, or with none the first. */
  workspace: string | null;
  envelope: RecommendationEnvelope | null;
  failure: "unavailable" | "rate_limited" | null;
  discovering: boolean;
  /** The server confirmed an active run in this session. */
  serverRefreshing?: true;
  /** A refresh someone asked for is under way. */
  refreshing: boolean;
}

export interface HomeSpaceThemePoint {
  x: number;
  y: number;
}

export interface HomeSpaceTheme {
  mode: "auto" | "light" | "dark";
  points: HomeSpaceThemePoint[];
  intensity: number;
  grain: number;
  preset?: string | undefined;
}

export interface HomeSpace {
  id: string;
  workspace_id: string;
  name: string;
  icon: string;
  theme: HomeSpaceTheme;
  sort_order: number;
  is_default: boolean;
  revision: number;
  created_at: number;
  updated_at: number;
}

export type HomeWidgetKind = "builtin" | "loop_ui" | "schedule_ui" | "custom_ui";
export type HomeWidgetSize = "small" | "medium" | "large";
export type HomeWidgetPhase = "working" | "pinned" | "done" | "archived";

export interface HomeWidgetRecord {
  widget_id: string;
  key: string;
  value: unknown;
  updated_at: number;
  by: string;
}

export interface HomeWidget {
  id: string;
  workspace_id: string;
  space_id: string;
  kind: HomeWidgetKind;
  size: HomeWidgetSize;
  sort_order: number;
  col: number;
  title: string;
  icon?: string | null | undefined;
  phase: HomeWidgetPhase;
  placement_owner: "user" | "agent";
  ui_ref?: string | null | undefined;
  ui_payload?: Record<string, unknown> | null | undefined;
  view_rev: number;
  loop_id?: string | null | undefined;
  schedule_id?: string | null | undefined;
  source_conversation_id?: string | null | undefined;
  source_loop_task_id?: string | null | undefined;
  source_message_id?: string | null | undefined;
  builtin_type?: string | null | undefined;
  state_json: Record<string, unknown>;
  records: HomeWidgetRecord[];
  revision: number;
  created_at: number;
  updated_at: number;
}

export interface HomeWidgetRefreshResult {
  status: "refreshed" | "queued" | "in_progress";
  mode: "loop" | "onboarding" | "builtin" | "background";
  deduped: boolean;
  widget_id: string;
  widget?: HomeWidget | undefined;
}

export interface HomeLayoutValue {
  workspace: string | null;
  loaded: boolean;
  spaces: HomeSpace[];
  widgets: HomeWidget[];
  dismissedBuiltinTypes: string[];
  dismissedLoopConversationIds: string[];
  activeSpaceId: string | null;
  revision: number;
  failure: "unavailable" | null;
  refreshingWidgetIds?: readonly string[] | undefined;
}

export type ProactiveValue =
  | { kind: "loading" }
  /** Automatic messages belong to the workspace owner's Home conversation. */
  | { kind: "owner-only" }
  | { kind: "failed" }
  | { kind: "ready"; groupId: string; enabled: boolean };
export type ModelProtocol = "anthropic" | "chat_completions" | "responses";

/** A source in the model catalog: a provider API, or a consumer subscription. */
export interface ModelSource {
  name: string;
  vendor?: string | undefined;
  kind: "api_key" | "subscription";
  base_url?: string | null | undefined;
  /** The profile names its own endpoint, as Azure and custom ones do. */
  endpoint_required?: boolean | undefined;
  protocols?: ModelProtocol[] | undefined;
}

/** A model Comma can route, and the request id and protocol each source expects for it. */
export interface CatalogModel {
  id: string;
  name: string;
  /** The line a model belongs to within its maker, such as "Opus" or "GPT mini". */
  family?: string | undefined;
  vendor: string;
  release_date?: string | undefined;
  listed?: boolean | undefined;
  in_catalog?: boolean | undefined;
  efforts: string[];
  images?: boolean | undefined;
  context_tokens?: number | undefined;
  max_tokens?: number | undefined;
  routes: Record<string, { model: string; protocol: ModelProtocol }>;
  /** Per plan, a route only a subscription account that lists the model among its `models` serves. */
  listed_routes?:
    | Record<string, { model: string; protocol: ModelProtocol }>
    | undefined;
}

export interface ModelCatalog {
  sources: Record<string, ModelSource>;
  models: CatalogModel[];
}

export type AgentSelection =
  | { kind: "builtin" }
  | {
      kind: "catalog";
      model: string;
      reasoning_effort: string | null;
      /** May this agent bill API-key profiles once subscriptions run out. */
      allow_paid: boolean;
      /** The one profile this agent keeps to; null lets the system choose. */
      profile_id: string | null;
    }
  /** The model a compute runtime runs with its own sign-in, such as Codex on a VM; no profile serves it. */
  | { kind: "runtime"; model: string; reasoning_effort: string | null };

/** The model a Task runs when it names none: Comma's own, or a catalog model. */
export type TaskModelSelection = Exclude<AgentSelection, { kind: "runtime" }>;

/**
 * Where a Task runs when the Router names no place: inside Comma's cloud (`salix`, the default), a sandbox of the
 * Task's own (where sandboxes are set up), the workspace's Cloud VM (where they are not), or one of the workspace's
 * computers (a station).
 */
export type TaskPlace =
  | { kind: "salix" }
  | { kind: "sandbox" }
  | { kind: "cloud_vm" }
  | { kind: "station"; device_id: string };

/** A repository the workspace's connected GitHub account reaches (`coding.repos`). */
export interface CodingRepo {
  owner: string;
  name: string;
  defaultBranch: string | null;
  private: boolean;
}

/** One file of a coding session's changes: its unified diff, when it was not left out for size. */
export interface CodingFileChange {
  path: string;
  status: string;
  additions: number;
  deletions: number;
  patch: string | null;
}

/** The pull request of a session branch: where it stands, whether it merges cleanly, and its checks where known. */
export interface CodingPullRequest {
  url: string;
  number: number | null;
  /** Its title; null only for the moment after one is made here, before it is read again. */
  title: string | null;
  /** Its description; null before it is read (one just made here). */
  body: string | null;
  /** The commit its head is at, which a merge names; null before it is read (one just made here). */
  headSha: string | null;
  state: "open" | "draft" | "merged" | "closed";
  mergeable: "mergeable" | "conflicting" | "unknown";
  /**
   * Its checks while open, where GitHub has any: the rest of `total` after `passed` and `failed` still run. `skipped`
   * counts the passed ones GitHub skipped.
   */
  checks: { passed: number; failed: number; skipped: number; total: number } | null;
  /** Merged, and the branch has commits made after its last one: a new pull request would propose them. */
  newCommits: boolean;
}

/**
 * What the core knows of a coding Task's pull request, for every surface of the Task (`codingPullRequest`): `known`
 * once a read of the whole branch's changes, of its status, or a request about it answered; `pr` null where the branch
 * has none; `busy` while a request that opens, edits or merges it is on its way, from any surface.
 */
export interface CodingPullRequestValue {
  known: boolean;
  pr: CodingPullRequest | null;
  busy: boolean;
}

/** One commit of a session branch: its full sha, its message's first line, its author's name, when it was committed. */
export interface CodingCommit {
  sha: string;
  title: string;
  author: string;
  /** ISO 8601; null where the source did not say. */
  at: string | null;
}

/**
 * A coding session's changes (`coding.changes`): `truncated` when files or patches were left out for size;
 * `pullRequest` the branch's pull request, where it has one and the source could say (read with the whole branch
 * only); `commits` the branch's commits past its base, the newest first; `uncommitted` whether its sandbox has
 * changes not committed yet.
 */
export interface CodingChanges {
  source: "sandbox" | "github";
  base: string | null;
  branch: string | null;
  truncated: boolean;
  files: CodingFileChange[];
  pullRequest: CodingPullRequest | null;
  commits: CodingCommit[];
  uncommitted: boolean;
}

/**
 * Where a coding session stands (`coding.session`): its repository and branch, and its sandbox: `starting`, `ready`,
 * `stopped` (shut down while idle; a reply starts a new one), `lost`, `failed` (`reason`) or `ended`.
 */
/** The tokens a coding Session's model calls used: input includes the cached part. */
export interface CodingSlotUsage {
  slot?: string | undefined;
  isPrimary?: boolean | undefined;
  unreadable?: boolean | undefined;
  partial?: boolean | undefined;
  usage?:
    | {
        modelCalls: number;
        inputTokens: number;
        cachedTokens: number;
        outputTokens: number;
        model: string | null;
      }
    | null
    | undefined;
  modelCalls?: number | undefined;
  inputTokens?: number | undefined;
  cachedTokens?: number | undefined;
  outputTokens?: number | undefined;
  model?: string | null | undefined;
}

export interface CodingUsage {
  modelCalls: number;
  inputTokens: number;
  cachedTokens: number;
  outputTokens: number;
  model: string | null;
  models?: string[] | undefined;
  partial?: boolean | undefined;
  bySlot?: Record<string, CodingSlotUsage> | undefined;
}

/** What a tool step did, as the page shows it. */
export type CodingStepBody =
  | { kind: "command"; command: string }
  | { kind: "edit"; path: string; diff: string }
  | { kind: "patch"; diff: string }
  | { kind: "read"; path: string; lines: string | null }
  | { kind: "args"; text: string };

/** One step of a group: a tool call with its result, or the model's thinking. */
export type CodingStep =
  | {
      kind: "tool";
      id: string;
      tool: string;
      /** Its first meaningful argument: the command, path, pattern or query. */
      hint: string;
      body: CodingStepBody;
      result: string | null;
      /** No result yet: still running, or cut off. */
      pending: boolean;
      failed: boolean;
      durationMs: number | null;
    }
  | { kind: "thinking"; id: string; text: string };

/**
 * An item of a coding Session's execution history: what a person or the Task said, what the agent wrote, or a run of
 * tool steps and thinking between them.
 */
export type CodingHistoryItem =
  | { kind: "received"; id: string; text: string; at: string | null }
  | { kind: "text"; id: string; text: string; at: string | null }
  | {
      kind: "group";
      id: string;
      steps: CodingStep[];
      failures: number;
      pending: number;
    };

/** A page of a coding Session's execution history, from its sandbox. `available` is false while it is not running. */
export interface CodingHistory {
  available: boolean;
  /** The index of its first entry; earlier ones are read with `before: start`. */
  start: number;
  total: number;
  items: CodingHistoryItem[];
  usage: CodingUsage | null;
}

export interface CodingSession {
  repo: { owner: string; name: string; baseRef: string | null; branch: string | null };
  state: "starting" | "ready" | "stopped" | "lost" | "failed" | "ended";
  reason: string | null;
}

export interface CodingKeepaliveQuota {
  limit: number;
  occupied: number;
}

/**
 * The person's member sandbox keepalive in a workspace (`coding.keepalive`): `active` while the sandbox runs and one of
 * their active Tasks holds an unexpired keepalive lease, `until` (ISO 8601) the latest expiry, `taskCount` how many
 * Tasks hold one and `taskIds` the first 200 of them. For active Team Workspace managers, `eligible` is true and
 * `quota` / member cap reference are included.
 */
export interface CodingKeepalive {
  active: boolean;
  until: string | null;
  taskCount: number;
  taskIds: string[];
  eligible?: boolean | undefined;
  quota?: CodingKeepaliveQuota | null | undefined;
  memberCapCredits?: number | null | undefined;
  memberRemainingCredits?: number | null | undefined;
}

export interface CodingTaskKeepaliveResult {
  keepaliveUntil: string | null;
  quota?: CodingKeepaliveQuota | null | undefined;
}

export interface CodingTaskKeepalive {
  active: boolean;
  keepaliveUntil: string | null;
  sandboxKind: "member_coding_sandbox" | "coding_sandbox" | null;
  eligible: boolean;
  quota?: CodingKeepaliveQuota | null | undefined;
  memberCapCredits?: number | null | undefined;
  memberRemainingCredits?: number | null | undefined;
}

/** How the Router writes to people: default concise answers, or casual chat messages. */
export type ReplyStyle = "default" | "chat";

export interface SettingsAgent {
  agent_id: string;
  name: string;
  role: "router" | "worker";
  /** The Router's reply style; a server older than the setting leaves it out (the default). */
  reply_style?: ReplyStyle | undefined;
  selection?: AgentSelection | undefined;
  /** The model in effect, for choices the catalog does not describe. */
  model?: string | null | undefined;
  model_display_name?: string | null | undefined;
  reasoning_effort?: string | null | undefined;
  /** Set for workers that run in an external runtime, such as Codex on a VM. */
  runtime?:
    | { kind: string; provider: string; protocols?: ModelProtocol[] | undefined }
    | undefined;
}

export interface AgentModels {
  workspace_id: string;
  agents: { router: SettingsAgent };
  /** The workspace's default Task model. */
  task_model: { selection: TaskModelSelection };
  /** The catalog models a Team Workspace can run on the platform. Absent in other Workspaces. */
  cloud_task_model_ids?: string[] | undefined;
  /**
   * The workspace's default place to run Tasks; Comma's cloud when a server does not say. `sandboxes` is true where
   * the deployment has Task sandboxes: a sandbox is then a place to offer, and the Cloud VM is retired.
   * `cloud_vm_station` is the Cloud VM's device id where it is on an Agent VMM Host: a place names it as that station.
   * `sandbox_runtimes` are the runtimes a new sandbox can run on the accounts the workspace lends it, with none
   * selected; a server that does not say gives no limit.
   */
  task_place: {
    place: TaskPlace;
    sandboxes?: boolean;
    cloud_vm_retired?: boolean;
    cloud_vm_station?: string;
    sandbox_runtimes?: string[];
  };
}

/** A profile: one credential the system may route model requests through, a signed-in subscription or an API key. */
export interface ModelProfile {
  id: string;
  credential_kind: "subscription_oauth" | "provider_api_key";
  /** Catalog source id, or the provider preset of an API key outside the catalog. */
  source: string;
  provider?: string | undefined;
  name?: string | null | undefined;
  email?: string | null | undefined;
  key_hint?: string | null | undefined;
  disabled: boolean;
  status: string;
  version: string;
  /**
   * Model ids the profile serves, as its source spells them: those a Custom endpoint listed when connected, or those
   * a ChatGPT or Claude subscription last listed (hourly).
   */
  models?: string[] | null | undefined;
  /** Metadata the Profile's source supplies for its listed models. */
  model_info?:
    | Record<
        string,
        {
          name?: string | undefined;
          listed?: boolean | undefined;
          efforts?: string[] | undefined;
          images?: boolean | undefined;
          context_tokens?: number | undefined;
          max_tokens?: number | undefined;
        }
      >
    | undefined;
  /** Model ids turned off for this profile; it serves none of them. */
  disabled_models?: string[] | undefined;
  /** A ChatGPT plan goes on with its credits once a window is used up. */
  use_credits?: boolean | undefined;
  /** An API key's endpoint; `protocol` is its wire name, such as `openai_responses`. */
  connection?:
    | { endpoint?: string | undefined; protocol?: string | undefined }
    | null
    | undefined;
  /** A quota reset whose result is not confirmed yet. */
  reset_attempt?: { request_id: string; outcome: string } | null | undefined;
  quota?:
    | {
        plan_type?: string | null | undefined;
        /** When the server last read the quota from the provider. */
        observed_at?: string | null | undefined;
        reset_credits?: { available_count: number } | null | undefined;
        /** The resets the plan holds, a kind each (`QuotaResetKind`). */
        resets?: QuotaResetOffer[] | undefined;
        /** Credits a ChatGPT plan has beyond its windows, as the provider last said. */
        credits?:
          | {
              has_credits: boolean;
              unlimited: boolean;
              balance?: string | null | undefined;
            }
          | null
          | undefined;
        windows?:
          | {
              period: string;
              remaining_percent?: number | null | undefined;
              reset_at?: string | null | undefined;
              /** Set when the window covers one model, as Gemini reports per model. */
              model?: string | null | undefined;
            }[]
          | undefined;
      }
    | null
    | undefined;
}

/**
 * What one reset gives back: the 5-hour limit, the week, all limits, what one model used of the week (Claude's Fable
 * reset), or a ChatGPT reset credit.
 */
export type QuotaResetKind = "session" | "weekly" | "model" | "full" | "credit";

/** One kind of reset a plan holds. */
export interface QuotaResetOffer {
  kind: QuotaResetKind;
  /** The model a `model` reset gives back to. */
  model?: string | null | undefined;
  /** How many are left. */
  left: number;
  /** When each ends (ISO), where the provider says. */
  expiries?: string[] | undefined;
  /** One can be used now; else only once its limit is reached. */
  usable: boolean;
}

/**
 * A plan window the profile row meters: what is left (0–100). `model`: a week one model has to itself under the
 * account's (Claude's Fable), named by `model`.
 */
export interface QuotaMeter {
  window: "5h" | "week" | "model";
  percent: number;
  resetAt?: string;
  /** The model a `model` window is of, as the provider names it (Fable). */
  model?: string;
}

/** A profile as Settings shows it, with what the core works out from it and the catalog. */
export type ShownProfile = ModelProfile & {
  /** A signed-in plan (else an API key). */
  subscription: boolean;
  /** Agents' requests may run on it: it is on and, for a plan, signed in. */
  usable: boolean;
  /** The Add profile tile it came from (its id). */
  preset: string | null;
  /** A Custom key on TokenDance's gateway, as one-click connect saves it. */
  tokenDance: boolean;
  meters: QuotaMeter[];
  /** The models it can serve, turned off or not, and the id it requests each by. */
  servable: { model: string; request: string }[];
};

/**
 * A model an Agent may run on: the catalog's, then the ids a Custom endpoint listed that the catalog does not know
 * (`custom`), which run as listed.
 */
export type ShownModel = CatalogModel & {
  custom?: true;
  /** The usable profiles that serve it (it is not turned off for them). */
  serving: string[];
};

/** A cloud Task can choose a catalog model or the built-in model. */
export type CloudTaskModel =
  | (Pick<CatalogModel, "id" | "name" | "vendor" | "family"> & {
      efforts?: string[];
    })
  | { id: null; explicit?: true };

/** The order of sandbox runtimes in the task picker, including with older servers. */
export const SANDBOX_TASK_RUNTIMES = ["codex", "claude"] as const;

/** A runtime default or a model on a selected subscription. */
export interface SandboxTaskRun {
  runtime: (typeof SANDBOX_TASK_RUNTIMES)[number];
  accountId?: string;
  accountName?: string;
  model?: string;
  modelName?: string;
  modelFamily?: string;
  efforts?: string[];
}

/** One tile in the Add profile grid. A vendor whose plan can stand in for an API key carries both sources. */
export interface ProviderPreset {
  id: string;
  group: "labs" | "china" | "gateways" | "cloud" | "inference" | "local";
  /** Brand key for the provider's mark. */
  brand: string;
  /** Catalog source of its API key. */
  keySource?: string;
  /** Catalog source of its subscription. */
  subscriptionSource?: string;
  /** Its plan signs in with a device code (the page shows the code) rather than in the browser. */
  deviceSignIn?: boolean;
  /** Its API key is the plan's: a call uses the plan's quota, not a per-use bill. */
  keyUsesPlan?: boolean;
  /** Used when the catalog does not name the source, as for local endpoints. */
  name?: string;
  baseUrl?: boolean;
  keyOptional?: boolean;
  /** An endpoint outside the catalog: its models are listed when it connects; `protocol` fixes its protocol. */
  discover?: { protocol?: ModelProtocol; placeholder: string };
}

/** `catalog`, `profiles` and `agents` are null until read; `error`: the last read failed (`models.refresh`). */
export interface ModelsValue {
  workspace: string | null;
  catalog: ModelCatalog | null;
  /** The Add profile tiles for this catalog. */
  presets: ProviderPreset[];
  profiles: ShownProfile[] | null;
  /** Another page of profiles is there (`models.moreProfiles`). */
  moreProfiles: boolean;
  models: ShownModel[];
  cloudTaskModels: CloudTaskModel[];
  sandboxTaskRuns: SandboxTaskRun[];
  agents: AgentModels | null;
  error: boolean;
}

/** A subscription sign-in under way: a device code to show, or a page that hands back a code to paste. */
export interface SubscriptionSignIn {
  id: string;
  url: string;
  expires_at: string;
  mode?: "device" | "callback" | undefined;
  user_code?: string | undefined;
  interval?: number | undefined;
}

/** Why a local file's registration failed (`localFiles.register`'s `local_file_unavailable`, its `detail`). */
export interface LocalFileRegistrationFailure {
  /** `rejected`: no route was made, the bytes may go; `ambiguous`: the server may hold one, they stay. */
  outcome: "ambiguous" | "rejected";
  retryable: boolean;
  /** The Connector must be issued a new token (its owner is missing) before the file is picked again. */
  remediation?: "reissue_connector_token";
}

/**
 * Which step a recording's transcription failed at (`detail.kind` of `transcription_failed`), to report it without its
 * text: the audio is over 256 MiB, two are already in flight, no answer in time, the request could not be made, an
 * answer that is not one, a stream that ended without one, or the server's own failure.
 */
export type TranscriptionFailureKind =
  | "too_large"
  | "busy"
  | "timeout"
  | "unavailable"
  | "unexpected"
  | "interrupted"
  | "server";

/** A meeting recording's transcript (`recordings.transcribe`): the whole text, and each chunk's from where it starts. */
export interface RecordingTranscript {
  transcript: string;
  duration_seconds: number;
  chunks: { index: number; offset_seconds: number; transcript: string }[];
}

/** The most UTF-8 bytes a Quick Chat message takes; the server refuses longer text (400), so Main sends none. */
export const QUICK_CHAT_TEXT_MAX_BYTES = 16_000;
/** The longest first message `coding.start` takes: its words and the lines naming its files. */
export const CODING_START_TEXT_MAX = 16_000;

/** A ticket for live dictation (`quickChat.dictationTicket`): open `url` with `?ticket=` before `expires_at`. */
export interface QuickChatDictationTicket {
  url: string;
  ticket: string;
  /** Unix seconds. */
  expires_at: number;
}

/** A Quick Chat message accepted by Home (`quickChat.sendMessage`). The Router may create a Task afterward. */
export interface QuickChatMessage {
  workspace_id: string;
  group_id: string;
  /** The Workspace's Home. */
  conversation_id: string;
  /** The server's explicit receipt for this request, independent of the conversation's latest message. */
  message_id: string;
}

export interface QuotaReset {
  /** `unavailable`: the provider refused one for now (a cooldown). */
  outcome:
    | "reset"
    | "already_redeemed"
    | "nothing_to_reset"
    | "no_credit"
    | "unavailable";
  /** Whether the quota was read again after it. */
  quota_refreshed: boolean;
}

/** A Task's facts as a reference to it shows them. */
/** The model a Task runs on, as its summary and list carry it. */
export interface TaskModelSummary {
  kind: "platform" | "catalog" | "runtime";
  name?: string | undefined;
  provider?: string | undefined;
  vendor?: string | undefined;
}

export interface TaskSummary {
  id: string;
  group_id: string;
  kind: "user_chat" | "agent_task";
  status: string;
  /** The section `status` folds into on every client (`taskStatusBucket`), and whether it failed. Said by the topic. */
  status_bucket?: TaskStatusBucket | undefined;
  status_failed?: boolean | undefined;
  /** True while an optimistic status write (`tasks.setStatus` / `tasks.archive`) is still unsettled. */
  status_pending?: boolean | undefined;
  title: string;
  /** The version an archive names. */
  updated_at?: number | undefined;
  /** Salix optimistic review version (`updated_at` ms while `ready_for_review`). */
  review_version?: number | undefined;
  /** Whether it can be archived now; absent while the cached facts are not confirmed. */
  archive_availability?: { allowed: boolean; reason: string | null } | undefined;
  archived_at?: number | undefined;
  archived_from_status?: string | undefined;
  /** The section `archived_from_status` folds into: where an archived list shows the Task. Said by `archivedTasks`. */
  archived_from_bucket?: TaskStatusBucket | undefined;
  labels?: string[] | undefined;
  origin?: string | undefined;
  runs_on?:
    | {
        kind: "stillfail";
        device_id?: string | undefined;
        workspace?: string | undefined;
      }
    | undefined;
  mini_app?:
    | {
        app_id: string;
        name?: string | undefined;
        latest_version?: number | undefined;
      }
    | undefined;
  image_generation?: boolean | undefined;
  client_platform?: string | undefined;
  /** Who sent the Task Request this Task was accepted from (`origin` is `task_request`). */
  requested_by?: string | undefined;
  /** The sender's User id, to tell apart two senders with one name. */
  requested_by_id?: string | undefined;
  /** A Task together: the User ids of its people, its host first (at most the first 8). */
  together?: string[] | undefined;
  /** A Task together: how many people it has now, its host included. */
  together_count?: number | undefined;
  /** Their avatar, read as a `sender-avatar` file of this request at this revision. */
  requested_by_avatar?:
    | { workspace: string; request: string; revision: string }
    | undefined;
  /** For a Loop Task only: the same value as a list item's `loop` (so camelCase inside). */
  loop?: TaskLoop | undefined;
  /** The model the Task runs on, when known. */
  model?: TaskModelSummary | undefined;
  /** When the Task's latest run started (Unix milliseconds); absent for a Task from before it was kept. */
  run_started_at?: number | undefined;
}

/** The sender of the Task Request a Task was accepted from, as the Task's owner sees them. */
export interface TaskRequester {
  name: string;
  /** Their User id; absent on a Task from before it was kept. */
  id?: string | undefined;
  /** Their avatar, read as a `sender-avatar` file of this request at this revision. */
  avatar?: { workspace: string; request: string; revision: string } | undefined;
}

export interface TaskSummariesValue {
  /** Those of the ids asked for that are known, in the order asked. */
  summaries: TaskSummary[];
  /**
   * Some id asked for is not known yet and the server has not answered for it:
   * its absence from `summaries` does not mean the Task is gone. Absent when
   * every id is known or answered.
   */
  pending?: true;
}

/** A paged Settings list of a workspace's Group. */
interface GroupPage {
  /** The workspace it lists; null when there is none. */
  workspace: TaskWorkspace | null;
  hasMore: boolean;
  /** A page is being read. */
  loading: boolean;
  /** Why the last read failed. */
  error: string | null;
}

export interface ArchivedTasksValue extends GroupPage {
  tasks: TaskSummary[];
}

/** An active public link in a Group's list. */
export interface SharedTask {
  /** The Task's conversation id. */
  id: string;
  title: string;
  /** Seconds. */
  shared_at: number;
  artifact_count: number;
}

export interface TaskSharesValue extends GroupPage {
  shares: SharedTask[];
}

/** The owner's view of a Task's public link. */
export interface TaskShare {
  url: string;
  created_at: number;
  shared_at: number;
  message_count: number;
  artifact_count: number;
  has_newer_messages: boolean;
}

export type TaskShareValue =
  | { status: "loading" | "failed"; share: null }
  | { status: "ready"; share: TaskShare | null };

/** The owner's view of a document's public link: the version it shows is attachment `index` of `message_id`. */
export interface DocumentShare {
  url: string;
  file_name: string;
  message_id: string;
  index: number;
  /** Seconds. */
  created_at: number;
  shared_at: number;
}

/** An active public link to a document, in a Group's list. */
export interface SharedDocument {
  url: string;
  fileName: string;
  /** The document's Task: its conversation id and title. */
  conversation: string;
  task: string;
  /** Seconds. */
  shared_at: number;
}

export interface TaskOrderValue {
  /** Bucket → conversation ids, as the Group keeps them (with this device's drops not yet saved). */
  orders: Record<string, string[]>;
  /**
   * The Group's Tasks in the list in focus, a section per shown status in the order every surface shows them (in
   * progress, needs review, done, cancelled; empty ones too), each in board order: those the bucket's order does
   * not name yet (new or moved here since) first, in list order, then the named ones in their order.
   */
  sections: TaskOrderSection[];
}

export interface TaskOrderSection {
  bucket: VisibleTaskStatusBucket;
  /** Conversation ids. */
  ids: string[];
}

export interface DoingItem {
  call: string;
  params: Record<string, string>;
  since: number;
  stage: "running" | "failed";
  error?: ErrorBody;
}

/** A Mini App's visibility: only its Workspace's members (`private`), the Workspace, or anyone with its link. */
export type MiniAppVisibility = "private" | "workspace" | "link";

/** A Mini App as the Comma API describes it to one Workspace (`grants` are that Workspace's). */
export interface MiniApp {
  id: string;
  slug: string;
  workspace_id: string;
  name: string;
  description: string;
  icon_url: string | null;
  /** The shown Version's cover: a small screenshot of its first screen, for the Apps gallery. */
  cover_url: string | null;
  /** The shown Version's screenshots, in order, for its details page. */
  screenshot_urls: string[];
  repo: { owner: string; name: string } | null;
  visibility: MiniAppVisibility;
  status: "active" | "disabled";
  live_version: number | null;
  latest_version: number | null;
  /** Who made the app: its creating User, or who asked the Router for it. `avatar_url` reads as `miniAppImage`. */
  author: { name: string; avatar_url: string | null };
  capabilities: string[];
  egress: string[];
  secrets: string[];
  grants: string[];
  installed: boolean;
  install: { pinned_version: number | null } | null;
  /** The stores the manifest of the Version this viewer runs declares. */
  storage: ("app" | "user" | "device")[];
  /** Whether the Version this viewer runs has a backend. */
  has_backend: boolean;
  created_at: string;
  updated_at: string;
}

/** One immutable build of a Mini App. */
export interface MiniAppVersion {
  number: number;
  state: "uploading" | "ready" | "failed";
  commit: string | null;
  digest: string | null;
  has_backend: boolean;
  conversation_id: string | null;
  message_seq: number | null;
  notes: string | null;
  created_at: string;
  live: boolean;
}

/** A Mini App's share link. */
export interface MiniAppLink {
  token: string;
  url: string;
  created_at: string;
}

/** `miniApps`: a Workspace's own and installed apps. */
export interface MiniAppsValue {
  status: "loading" | "ready" | "failed";
  apps: MiniApp[];
  error: string | null;
}

/** `miniApp`: one app with its Versions and link (null: none, or not the owner's to see). */
export interface MiniAppValue {
  status: "loading" | "ready" | "failed" | "missing";
  app: MiniApp | null;
  versions: MiniAppVersion[];
  link: MiniAppLink | null;
  error: string | null;
}

/** `miniAppImage`: the image as a `data:` URL (null: there is none to show there, or it could not be read). */
export interface MiniAppImageValue {
  status: "loading" | "ready";
  src: string | null;
}

/** Where an opened app runs from: a Workspace that owns or installed it, a link, or a collaborative Task. */
export type MiniAppVia =
  | { workspace: string }
  | { token: string }
  | { collaboration: { group: string; task: string } };

/** The platform a host runs apps on. */
export type MiniAppPlatform = "mac" | "web" | "ios" | "android";

/** An opened app: what its host needs to start the frame, bound to one session id the core checks on every call. */
export interface MiniAppSessionInfo {
  session: string;
  app: MiniApp;
  version: number;
  digest: string;
  guest: boolean;
  /** iOS does not disclose the viewer to the app. */
  viewer: { id: string; name: string; avatarUrl: string | null; guest: boolean } | null;
  /** The manifest's capabilities this platform and viewer can use. */
  capabilities: string[];
  grants: string[];
  storage: ("app" | "user" | "device")[];
  /** Whether the opened Version has a backend for `backend.fetch`. */
  backend: boolean;
}

/** A Mini App bundle's files. */
export interface MiniAppBundle {
  digest: string;
  files: { path: string; mime: string; data: Uint8Array }[];
}

/** The error codes an app sees. */
export type MiniAppErrorCode =
  | "unsupported"
  | "not_granted"
  | "denied"
  | "signup_required"
  | "app_paused"
  | "rate_limited"
  | "invalid"
  | "not_found"
  | "conflict"
  | "quota_exceeded"
  | "failed"
  | "unavailable";

/**
 * What `miniApps.invoke` decided: `done` with the op's value; `host` the host does the effect itself (the core allowed
 * it); `grant` the viewer has not granted `capability` yet (the host shows the grant sheet); `confirm` the op needs a
 * click in host UI each time (the host asks, then calls again with `confirmed`); `error` the app's error.
 */
export type MiniAppInvokeResult =
  | { status: "done"; value: unknown }
  | { status: "host"; op: string; args: unknown }
  | { status: "grant"; capability: string }
  | { status: "confirm"; capability: string; op: string; args: unknown }
  | { status: "error"; code: MiniAppErrorCode; message: string };

/** Each topic's value. */
export interface TopicValues {
  driveSearch: DriveSearchValue;
  drive: DriveValue;
  driveLocalScope: { workspaceIds: string[] };
  computeTick: { tick: number };
  session: SessionValue;
  onboardingWorkspace: OnboardingWorkspace;
  workspaceChat: WorkspaceChatValue;
  onboardingApps: OnboardingPluginList;
  onboardingTasks: OnboardingTasksValue | null;
  plugins: PluginsValue;
  pluginSources: PluginSourcesValue;
  pluginToolGroups: PluginToolGroupsValue;
  pluginStations: PluginStationsValue;
  mcpServers: McpServersValue;
  pluginNotices: { notices: PluginNotice[] };
  ascStatus: AscStatusValue;
  ascSummary: AscSummaryValue;
  ascView: AscViewValue;
  ascScreenshots: AscScreenshotsValue;
  /** Null until the first read settles when the device kept nothing: loading, not an empty list. */
  tasks: ProductInboxListResult | null;
  taskFeed: TaskFeedSnapshot;
  stationTasks: StationTasksValue;
  billing: BillingValue;
  creditWarning: CreditWarning | null;
  providerWarning: ProviderWarning | null;
  telegram: TelegramValue;
  wechat: WeChatValue;
  signal: SignalValue;
  imessage: IMessageValue;
  line: LineValue;
  linear: LinearValue;
  routerKeys: RouterKeysValue;
  taskRequests: TaskRequestsValue;
  collaborations: CollaborationsValue;
  taskMembers: TaskMembersValue;
  tailnet: TailnetValue;
  taskLabels: TaskLabelsValue;
  taskLabelCounts: Record<string, number> | null;
  agentRequests: AgentRequestsValue;
  agentLocationRequests: AgentLocationRequestsValue;
  locationSharing: LocationSharingValue;
  condensedWorkspace: CondensedWorkspaceValue;
  voice: VoiceValue;
  voiceCall: VoiceCallValue;
  deviceSetup: import("./device-setup/controller.ts").SetupValue;
  devices: DevicesValue;
  stationsHome: StationsHomeValue;
  stations: StationsValue;
  stationChats: StationChatsValue;
  stationDecisions: StationDecisionsValue;
  stationJobs: StationJobsValue;
  compute: ComputeValue;
  skills: SkillsValue;
  recommendations: RecommendationsValue;
  homeLayout: HomeLayoutValue;
  linkPreview: LinkPreviewValue;
  sessionRecovery: "trying" | "exhausted" | null;
  appUpdate: AppUpdateValue;
  mentionTasks: MentionTask[] | null;
  chatSuggestions: ChatSuggestion[] | null;
  slackDirectory: SlackDirectory | null;
  slackChannelMembers: string[] | null;
  taskWorkers: TaskWorkersValue;
  sessionBrowser: SessionBrowserValue;
  browserView: BrowserViewValue;
  dynamicUi: DynamicUiValue;
  dynamicUiState: DynamicUiStateValue;
  groupTasks: GroupTasksValue;
  groupTask: GroupTaskValue;
  taskPreview: TaskPreviewValue;
  taskConversation: TaskConversationValue;
  profile: ProfileValue;
  accountSessions: AccountSessionsValue;
  download: DownloadValue;
  fileStream: FileStreamValue;
  workspace: ResolvedWorkspace;
  workspaces: WorkspacesValue;
  teamWorkspaceInvitations: TeamWorkspaceInvitationsValue;
  teamColleagues: TeamColleaguesValue;
  teamAdmin: TeamAdminValue;
  teamAdminMembers: TeamAdminMembersValue;
  marks: MarksValue;
  /** None: 自动. */
  screenQuality: { quality: ScreenQuality | null };
  proactive: ProactiveValue;
  models: ModelsValue;
  /** Null until read (and while a read fails). */
  router: { agent: string; name: string; reply_style?: ReplyStyle | undefined } | null;
  taskSummaries: TaskSummariesValue;
  codingPullRequest: CodingPullRequestValue;
  codingPullRequestWatch: CodingPullRequestValue;
  archivedTasks: ArchivedTasksValue;
  taskPins: TaskPinsValue;
  taskShares: TaskSharesValue;
  taskShare: TaskShareValue;
  miniApps: MiniAppsValue;
  miniApp: MiniAppValue;
  miniAppImage: MiniAppImageValue;
  taskOrder: TaskOrderValue;
  history: SessionHistoryValue;
  chat: { session: ChatSessionIdentity; snapshot: ChatRuntimeSnapshot };
  chatView: ChatViewValue;
  routerThreads: RouterThreadsValue;
  routerThreadMessages: RouterThreadMessagesValue;
  chatAppended: { appended: ChatAppendedValue[] };
  chatCommittedFiles: { committed: ChatCommittedFilesValue[] };
  meetingRecorder: MeetingRecorderValue;
  personalMeetings: PersonalMeetingsValue;
  upcomingMeetings: UpcomingMeetingsValue;
  doing: { doing: DoingItem[] };
}

/** A topic as a UI subscribes to it. */
export type TopicOf<N extends TopicName> = { topic: N } & {
  [P in keyof (typeof TOPICS)[N]]?: string;
};

/** A screen's clipboard as a view carries it: text, or a PNG picture (its bytes beside the JSON). */
export type ScreenClip =
  | { type: "text"; text: string }
  | { type: "png"; data: Uint8Array };

/**
 * What a screen's view says as it goes (`devices.openScreenView`'s progress): `open` first, with the view's id for
 * `devices.sendToScreenView` and the clipboard's types a view that drives it carries (none: no clipboard); a `config`
 * before the frames it describes (`description`: the avcC, base64); each frame (`data`: AVCC, its bytes beside the
 * JSON); the station's `state`; the screen's `clipboard` as a copy is made on it (only while the view drives); and its
 * system output, asked with `audio`: `audioConfig` once (48 kHz stereo; `codec` PCM16, or Opus to a view that asked
 * it from a computer that encodes it), then each 20 ms `audio` packet (`data`: PCM's 3840 bytes, interleaved
 * little-endian, or one Opus packet; `ts` its capture time, µs).
 */
export type ScreenViewEvent =
  | { type: "open"; view: number; clipboard?: readonly ("text" | "png")[] }
  | { type: "clipboard"; clip: ScreenClip }
  | { type: "audioConfig"; codec: ScreenAudioCodec }
  | { type: "audio"; ts: number; data: Uint8Array }
  | {
      type: "config";
      codec: string;
      width: number;
      height: number;
      description: string;
    }
  | { type: "video"; key: boolean; ts: number; data: Uint8Array }
  | {
      type: "state";
      state: {
        /** Whether the view drives now: its first state, and the answer to each switch. */
        control?: boolean;
        /** Why Control asked of the open view was not let. */
        refused?: string;
        /** In the first state: Watch and Control switch on the open view (`devices.sendToScreenView`'s `control`). */
        switches?: boolean;
        /** How late its frames are, in ms: capture to drawn, and capture to sent (each second while frames come). */
        latency?: { frame: number; before: number };
        /** Round trip on the view's chosen path, in ms. */
        rtt?: number;
        /** Outbound packet loss on the view's chosen path over recent traffic, in % (0..100). */
        loss?: number;
        /** How its pictures are made: what captures them, the encoder's name, whether it is the hardware's. */
        video?: { capture: string; encoder?: string; hardware?: boolean };
        /**
         * The screen's pointer, from a source whose pictures leave it out (the desktop's): 0..1 of the picture, its
         * shape a CSS cursor's name (`none`: hidden).
         */
        cursor?: { x: number; y: number; shape: string };
        /** Who else looks, and who drives: a later station's, optional. */
        viewers?: readonly unknown[];
        controlledBy?: unknown;
        /** It ended: `finished`, or what went wrong. */
        ended?: string;
        /** An explicit capture refusal waits for a person to retry. A lost connection has no code here. */
        endedCode?: "screen_refused";
        /** The apps it really shows, and how many of their windows are on screen. */
        apps?: readonly string[];
        windows?: number;
        /** Said every so often: a still screen sends nothing else. */
        alive?: boolean;
        /** How a device stands: which way it is turned, a foldable's pose. */
        orientation?: 0 | 90 | 180 | 270;
        pose?: "closed" | "book" | "open";
        /** A foldable's hinge angle now, 0 closed to 180 open, where its station says (one that takes any angle). */
        hinge?: number;
        /**
         * Its picture is as the panel draws it, never turned (`orientation` says how its UI stands on it): a foldable
         * whose station sweeps its hinge, in a view that is not a peek. Its UI's own turn plays on it live.
         */
        panel?: boolean;
        /** In the first state: the station logs its frames' times; each `ack` says the page's (`sendToScreenView`). */
        timing?: boolean;
        /**
         * Whether an agent's lease on the device lasts: said after the first state, and as one starts or ends. A
         * station from before says nothing of it.
         */
        agent?: boolean;
        /** Where that agent's finger is as it presses, moves and lifts: 0..1 of the picture. */
        agentPointer?: { x: number; y: number; down: boolean };
      };
    };

/**
 * A view's 画质 besides 自动 (still.fail's `quality`): 流畅, 高清 or 原画. It sets the picture's bounds the view asks
 * and, at the station, how high its bit rate goes (流畅 lower) and whether its picture is made smaller for a slow link
 * (原画 never). A station from before lets it be, as 自动.
 */
export type ScreenQuality = "smooth" | "hd" | "original";
/** The codec a view's sound comes in (`ScreenViewEvent` `audioConfig`). */
export type ScreenAudioCodec = "pcm_s16le" | "opus";

/** What a station can do to debug an app on a device. */
export const SCREEN_DEBUG_ACTIONS = [
  "restart",
  "screenshot",
  "record",
  "install",
  "appearance",
] as const;
export type ScreenDebugAction = (typeof SCREEN_DEBUG_ACTIONS)[number];
/** What a station says of a debug action: only what each says. */
export type ScreenDebugAnswer = {
  recording?: boolean | undefined;
  appearance?: "light" | "dark" | undefined;
  app?: string | undefined;
  name?: string | undefined;
};

/**
 * One line of a device's running app's log (the station's screens/app-logs.ts): `seq` counts from the first its station
 * read; `level` as the device says it (`Info`, `Error`, `Fault`; logcat's `Warning`…); `app` its process or tag; `crash`
 * where it says the app crashed or ended on a signal.
 */
export type ScreenLogLine = {
  seq: number;
  at: string;
  level: string;
  app: string;
  pid?: number;
  text: string;
  crash?: true;
};

/**
 * What a device's app log says as it goes (`devices.openScreenLogs`'s progress): its `filter` first, then its `lines`
 * as they come, with how many the station `dropped` before them (past its rate, or while the page read slowly).
 */
export type ScreenLogEvent =
  | { type: "filter"; mode: "app" | "all"; app?: string }
  | { type: "lines"; lines: ScreenLogLine[]; dropped?: number };

/** A device's screen id: an Android device's serial, or an iOS Simulator's UDID. */
export type ScreenDeviceId = `android:${string}` | `simulator:${string}`;

/**
 * An Android device or an iOS Simulator a computer's station lists (`devices.listScreens`): its id for
 * `devices.openScreenView`, and what it can do.
 */
export type ListedScreen = {
  /** Hardware model from the simulator device type, independent of its instance name. */
  model?: string | undefined;
  /** Its place: another device may take it once this one goes (an emulator's port), or the device across its boots (a simulator's UDID). */
  id: ScreenDeviceId;
  /** This running device, which what views and closes it names: `id` alone may be another's by then. */
  instance: string;
  /** What its computer calls it (an AVD's name, a simulator's). */
  name: string;
  title: string;
  width: number;
  height: number;
  /** It can be previewed (a card's `peek`). */
  peek: boolean;
  capabilities: {
    input: "touch";
    buttons: string[];
    /**
     * Its screen's panels, each corner's radius a share of its width. `curves`, where the station knows them closer (a
     * simulator's mask): each corner as CSS's `superellipse(k)` on a radius of `reach`, a share of the width.
     */
    panels: {
      width: number;
      height: number;
      corners: [number, number, number, number];
      curves?: ScreenCornerCurves | undefined;
    }[];
    /**
     * An iOS Simulator's case and buttons as Xcode has them on its Mac, one for each panel; none where it has none (an
     * Android device, a Mac without Xcode's DeviceKit): `panels` then. Their pictures: `devices.screenDeviceChrome`.
     */
    chrome?: ScreenChromePanel[] | undefined;
    /** The ways a foldable can stand. */
    poses?: ("closed" | "book" | "open")[] | undefined;
    /** Its hinge takes any angle (`{t:"hinge", degrees, ms}`), not only `poses`: an iPhone Duo Simulator's. */
    hinge?: boolean | undefined;
    /** A person may close it for good (`devices.closeScreenDevice`). */
    closable?: boolean | undefined;
    /** Its running app's logs can be read (`devices.openScreenLogs`); none from a station before. */
    logs?: boolean | undefined;
    /**
     * What debugs an app on it from this client (`devices.screenDebug` and those by it), and the ends of the files it
     * installs; none from a station before, or for a computer's own screen or a phone.
     */
    debug?: { actions: ScreenDebugAction[]; install: string[] } | undefined;
  };
  /** A real phone, a person's (an emulator is not). */
  phone?: boolean;
  /** An agent's lease on it lasts now. */
  agent?: boolean;
  /**
   * How a device whose hinge takes any angle (an iPhone Duo, `capabilities.hinge`) can be shown and held
   * (`screen-postures.ts`); a view moves to one with `devices.sendToScreenView`'s `posture`. None for other devices: a
   * foldable that takes only its `poses` (an Android one) folds by them.
   */
  postures?: ScreenPosture[];
};

/**
 * One panel of an iOS Simulator's case (the station's `sim-chrome.ts`), upright as its framebuffer is, in the case's own
 * points: `key` names its pictures (the same where panels have the same case), `width`×`height` its framebuffer in pixels,
 * `screen` where the picture goes in `frame`, `corners` the panel's (shares of its width; empty where not known).
 */
export type ScreenChromePanel = {
  key: string;
  width: number;
  height: number;
  frame: { width: number; height: number };
  screen: { x: number; y: number; width: number; height: number };
  corners: number[];
  /** Its corners as superellipses, where its mask says them (as a panel's `curves`). */
  curves?: ScreenCornerCurves | undefined;
  buttons: ScreenChromeButton[];
};

/** A panel's corners, top left and then round it, each as CSS's `superellipse(k)` on a radius of `reach` (a share of its width). */
export type ScreenCornerCurves = [
  ScreenCornerCurve,
  ScreenCornerCurve,
  ScreenCornerCurve,
  ScreenCornerCurve,
];
export type ScreenCornerCurve = { reach: number; k: number };

/**
 * A button of the case, where it rests in its panel's frame and the way it goes in when pressed (`dx`, `dy`); `front`: on
 * the case's face (a home button), not behind it; `page` and `usage`: its HID usage (none: it is only drawn).
 */
export type ScreenChromeButton = {
  name: string;
  x: number;
  y: number;
  width: number;
  height: number;
  dx: number;
  dy: number;
  front?: boolean | undefined;
  page?: number | undefined;
  usage?: number | undefined;
};

/** A panel's case pictures turned as asked, PNGs in base64: the case with the panel cut out, and each button up and down. */
export type ScreenChromePictures = {
  body: string;
  buttons: Record<string, { up: string; down?: string | undefined }>;
};

/**
 * A phone on a computer's station's adb, as its owner chooses (`devices.chooseScreenPhones`): what adb says of it
 * (nothing is asked of the phone before it is shown), whether it is shown, whether agents may use it, and its screen's
 * id once it is one.
 */
export type ListedPhone = {
  serial: string;
  /** adb's word: `device`, `unauthorized`, `offline`; `absent` for one chosen that is not there now. */
  state: string;
  model: string | null;
  transport: "usb" | "wifi";
  shown: boolean;
  agents: boolean;
  screen?: string;
};

/** A computer's phones: whether its station takes USB phones, and each one. */
export type ListedPhones = { usb: boolean; list: ListedPhone[] };

/** Each call's params and answer. */
export interface Calls {
  "session.captcha.answer": {
    params: {
      attempt: SessionAuthAttemptRef;
      challengeId: string;
      token: string | null;
    };
    result: boolean;
  };
  "deviceSetup.start": { params: { workspace: string }; result: null };
  "deviceSetup.event": {
    params: import("./device-setup/controller.ts").SetupInput;
    result: null;
  };
  "deviceSetup.remove": { params: { workspace: string; device: string }; result: null };
  // The session lifecycle (the core runs it on the web and in Electron). Each answers the session contract's
  // result: a failure is a typed error with its recovery, never a thrown one. `expected` and `attempt` fence a call
  // made from a session that has changed since (another tab signed in, a newer attempt replaced this one).
  /** Emails a sign-in code. */
  "session.email.request": {
    /** `resend`: another code, even while the one under way for the address still works. */
    params: { email: string; expected: SessionAbsenceExpectation; resend?: true };
    result: SessionOperationResult<SessionEmailChallenge, "request_email_login">;
  };
  /** Signs in with the emailed code. */
  "session.email.verify": {
    params: { attempt: SessionAuthAttemptRef; challengeId: string; code: string };
    result: SessionOperationResult<SignedInSessionSnapshot, "verify_email_login">;
  };
  /** Starts a Google sign-in: what the page's Google button needs. */
  "session.google.attempt": {
    params: { expected: SessionAbsenceExpectation };
    result: SessionOperationResult<SessionGoogleAttempt, "sign_in_with_google">;
  };
  /** Signs in with the credential the page's Google button gave. */
  "session.google.complete": {
    params: {
      attempt: SessionAuthAttemptRef;
      credential: string;
      nonce: string;
      providerAttemptId: string;
    };
    result: SessionOperationResult<SessionGoogleSignIn, "sign_in_with_google">;
  };
  /** Signs in with Google in Main's window (Electron): the attempt, the window and the exchange in one call. */
  "session.google.desktop": {
    params: { expected: SessionAbsenceExpectation };
    result: SessionOperationResult<SessionGoogleSignIn, "sign_in_with_google">;
  };
  /** Links the Google account to the existing one with the emailed code, and signs in. */
  "session.google.linkVerify": {
    params: { attempt: SessionAuthAttemptRef; challengeId: string; code: string };
    result: SessionOperationResult<SignedInSessionSnapshot, "verify_google_link">;
  };
  /** Signs in with Apple (the iPhone): the server's attempt, the app's Sign in with Apple sheet and the exchange. */
  "session.apple": {
    params: { expected: SessionAbsenceExpectation };
    result: SessionOperationResult<SessionGoogleSignIn, "sign_in_with_apple">;
  };
  /** Links the Apple ID to the existing account with the emailed code, and signs in. */
  "session.apple.linkVerify": {
    params: { attempt: SessionAuthAttemptRef; challengeId: string; code: string };
    result: SessionOperationResult<SignedInSessionSnapshot, "verify_apple_link">;
  };
  /** Whether the server offers guest sessions (any failure: no). */
  "session.guest.availability": { params: Record<string, never>; result: boolean };
  /** Starts a guest session (solving the server's proof of work). */
  "session.guest.start": {
    params: { expected: SessionAbsenceExpectation };
    result: SessionOperationResult<SignedInSessionSnapshot, "start_guest_session">;
  };
  /** Ends the guest session to sign up: its chat is imported into the next registered account signed in. */
  "session.guest.signUp": {
    params: { expected: SessionLifecycleExpectation };
    result: SessionOperationResult<SignedOutSessionSnapshot, "begin_guest_sign_up">;
  };
  /**
   * Takes over a guest import the page's adapter noted before the page used the core (its localStorage marker, when
   * the claim it names expires): once, as the page moves over. True when kept.
   */
  "session.guest.handOverImport": {
    params: { expiresAtEpochSeconds: number };
    result: boolean;
  };
  /** Signs in with a Telegram Mini App launch (its signed init data, never kept). */
  "session.telegram": {
    params: { initData: string; groupId: string };
    result: "signed_in" | "failed" | "account_mismatch";
  };
  /** Gives up the sign-in under way. */
  "session.cancelAuth": {
    params: { attempt: SessionAuthAttemptRef };
    result: SessionOperationResult<SignedOutSessionSnapshot, "cancel_auth_attempt">;
  };
  /** Signs out. */
  "session.signOut": {
    params: { expected: SessionLifecycleExpectation };
    result: SessionOperationResult<SignedOutSessionSnapshot, "sign_out">;
  };
  /**
   * Adds another account (bearer hosts): the account in use stays signed in, set aside (`session` `accounts`), and the
   * session is signed out for the next sign-in.
   */
  "session.addAccount": {
    params: { expected: SessionLifecycleExpectation };
    result: SessionOperationResult<SignedOutSessionSnapshot, "add_account">;
  };
  /**
   * Makes a kept account (`session` `accounts`) the one in use, without signing in again; the one in use before is
   * kept. A sign-in under way is given up.
   */
  "session.switchAccount": {
    params: { userId: string };
    result: SessionOperationResult<SignedInSessionSnapshot, "switch_account">;
  };
  /** Signs a kept account (`session` `accounts`) out of this device; its data on the device is deleted. */
  "session.signOutAccount": {
    params: { userId: string };
    result: SessionOperationResult<null, "sign_out_account">;
  };
  /**
   * The server refused one of the page's own product requests (401: no session; 409: another one), made for the
   * session `sessionId` at `generation`: as for one of the core's, when that is the lease given now.
   */
  "session.rejected": {
    params: { sessionId: string; generation: number; status: 401 | 409 };
    result: null;
  };
  /** Finds out again what the Cookie holds, now (the person asked: a recovery ticket used up is renewed). */
  "session.recover": { params: Record<string, never>; result: null };
  /**
   * Checks the session against the server (a page came back: focus, online, pageshow). `expected` is the session the
   * page shows; with none, the core's own.
   */
  "session.reconcile": {
    params: {
      reason: "focus" | "peer_mutation";
      expected?: SessionLifecycleExpectation;
    };
    result: SessionOperationResult<TerminalSessionSnapshot, "reconcile">;
  };
  /** Reads the plugin catalog again now; with no workspace, the list of workspaces. */
  "plugins.refresh": { params: { workspace: string }; result: null };
  /** Installs a plugin; `authorizationUrl` is where its owner authorizes it, when it needs that (the UI opens it). */
  "plugin.install": {
    params: {
      workspace: string;
      plugin: string;
      origin?: PluginInstallOrigin;
      /** Transient submission. Never persisted or published to topics. */
      configValues?: Record<string, string>;
      attemptId?: string;
      mode?: string;
      /** This desktop's device in the workspace, for a plugin that runs on it (the Mac apps). */
      deviceId?: string;
    };
    result: PluginInstallAnswer;
  };
  "plugin.reauthorize": {
    params: {
      workspace: string;
      plugin: string;
      connection?: string;
      bindingId?: string;
      attemptId?: string;
      mode?: "add" | "repair";
      accountId?: string;
      configValues?: Record<string, string>;
      origin?: PluginInstallOrigin;
    };
    result: PluginInstallAnswer;
  };
  "plugin.uninstall": { params: { workspace: string; plugin: string }; result: null };
  /** Stops an install or reconnect under way (its authorization is let go); when `state` is given, only that authorization is stopped. */
  "plugin.cancel": {
    params: { workspace: string; plugin: string; state?: string };
    result: null;
  };
  /** Checks an authorization under way and refreshes any shown `pluginStations` list now (a window got the focus back from the browser or closed a connect-line dialog). */
  "plugin.authorization.check": { params: Record<string, never>; result: null };
  /** Takes a notice to say: true for the one window that gets it. */
  "plugin.notice.claim": { params: { id: number }; result: boolean };
  /** Connects an MCP server by its address; `authorizationUrl` is where to sign in, when it asks for that (the UI opens it). */
  "mcpServer.add": {
    params: { workspace: string; url: string; name?: string };
    result: { authorizationUrl?: string };
  };
  /** Connects a listed MCP server again; `authorizationUrl` as for `mcpServer.add`. */
  "mcpServer.connect": {
    params: { workspace: string; server: string };
    result: { authorizationUrl?: string };
  };
  "mcpServer.remove": { params: { workspace: string; server: string }; result: null };
  "mcpServer.bind": {
    params: { workspace: string; server: string };
    result: { authorizationUrl?: string };
  };
  "mcpServer.editDefinition": {
    params: {
      workspace: string;
      server: string;
      name: string;
      url: string;
      transport: string;
    };
    result: null;
  };
  "mcpServer.removeDefinition": {
    params: { workspace: string; server: string };
    result: null;
  };
  "mcpServers.refresh": { params: { workspace: string }; result: null };
  /** Turns one tool group of an installed plugin on or off for the workspace (`pluginToolGroups`). */
  /**
   * A change in App Store Connect from a sidebar view, made only after the person confirmed it there: `POST` of the
   * view's `op` with `body`, for `app` (the default app where not given). The view is read again after it.
   */
  "asc.act": {
    params: {
      workspace: string;
      view: AscViewName;
      op: string;
      app?: string;
      body: Record<string, unknown>;
    };
    result: null;
  };
  /**
   * Signs the workspace's App Store Connect account in: the server starts a Task whose browser the person signs in
   * with (`task_started`, the Task to show), or answers `connected` when it already is (its views are read again).
   */
  "asc.connect": {
    params: { workspace: string; locale?: string };
    result:
      | { status: "connected" }
      | { status: "task_started"; groupId: string; conversationId: string };
  };
  /**
   * One Xcode Cloud build run in detail (`xcode-cloud/builds/:id`), read when the person asks why it failed: its
   * actions with their issues and test results. Nothing is kept: each call reads it again.
   */
  "asc.xcodeCloud.build": {
    params: { workspace: string; build: string };
    result: AscXcodeCloudBuild;
  };
  /**
   * Uploads one PNG or JPEG (at most 10 MB) as a screenshot of `displayType` for the version and language the
   * `ascScreenshots` topic of the same `app`, `version` and `locale` shows; that topic counts it as on its way and
   * reads again once it is in.
   */
  "asc.screenshots.upload": {
    params: {
      workspace: string;
      app?: string;
      version?: string;
      locale: string;
      displayType: string;
      name: string;
      type: string;
      bytes: Uint8Array;
    };
    result: null;
  };
  /**
   * Removes one screenshot of a version that can still change: it leaves the `ascScreenshots` topic of the same
   * `app`, `version` and `locale` at once and comes back if App Store Connect refuses.
   */
  "asc.screenshots.delete": {
    params: {
      workspace: string;
      app?: string;
      version?: string;
      locale: string;
      screenshot: string;
    };
    result: null;
  };
  /** The app the sidebar's App Store Connect views show when none is named. */
  "asc.defaultApp.set": { params: { workspace: string; app: string }; result: null };
  /** Reads App Store Connect again now: one view (`view`, `app`, `country`), or the account's status. */
  "asc.refresh": {
    params: { workspace: string; view?: AscViewName; app?: string; country?: string };
    result: null;
  };
  "plugin.toolGroup.set": {
    params: { workspace: string; plugin: string; group: string; enabled: boolean };
    result: null;
  };
  /** Disconnects one still.fail station the plugin connected; the plugin and its other stations stay (`pluginStations`). */
  "plugin.station.disconnect": {
    params: { workspace: string; plugin: string; station: string };
    result: null;
  };
  "plugin.sources.refresh": {
    params: { workspace: string; plugin: string };
    result: null;
  };
  "plugin.sources.prepare": {
    params: {
      workspace: string;
      plugin: string;
      toolkit: string;
      account: string;
      mode?: "add" | "switch";
    };
    result: null;
  };
  "plugin.sources.confirm": {
    params: { workspace: string; plugin: string };
    result: null;
  };
  "plugin.sources.remove": {
    params: { workspace: string; plugin: string; toolkit: string; account: string };
    result: null;
  };
  "plugin.sources.cancel": {
    params: { workspace: string; plugin: string };
    result: null;
  };
  /** The workspace the UI shows: `tasks` with no workspace follows it. */
  "tasks.focus": { params: { workspace: string }; result: null };
  /** Reads the list again now; with `conversations`, also those tasks exactly (one just changed). */
  "tasks.refresh": {
    params: { workspace?: string; conversations?: string[] };
    result: null;
  };
  /** Reads the list's next page. */
  "tasks.more": { params: { workspace?: string }; result: null };
  /** Reads the first page of a workspace's Task Feed again now. */
  "taskFeed.refresh": {
    params: { workspace?: string; attention?: boolean };
    result: null;
  };
  /** Reads the next page of a workspace's Task Feed from `cursor` and appends deduplicated entries. */
  "taskFeed.loadMore": {
    params: { workspace?: string; attention?: boolean; cursor: string };
    result: null;
  };
  /** Advances the persisted `lastSeenAt` watermark (Unix ms) for a workspace's Task Feed monotonically. */
  "taskFeed.markSeen": {
    params: { workspace?: string; at: number };
    result: { lastSeenAt: number };
  };
  /** Reads a Task's complete milestone activity timeline via `view=activity` pagination and `taskActivity()`. */
  "taskFeed.activity": {
    params: { groupId: string; conversationId: string };
    result: ChatTaskActivity | null;
  };
  /** Reads the next page of the Task panel's list `groupTasks {group, read}`, unless one is read now. */
  "groupTasks.more": { params: { group: string; read?: string }; result: null };
  /**
   * Shows a task with the status a person just chose (`archived`, or a manual end status) before the server has it;
   * the change's own request settles it (`tasks.stage.settle`). It ends once the server reports that status or a
   * later version of the task.
   */
  "tasks.stage": {
    params: {
      groupId: string;
      conversationId: string;
      status: string;
      version?: number;
    };
    result: { stage: number };
  };
  /** The staged change was accepted (it stays until the server shows it) or refused (it is dropped). */
  "tasks.stage.settle": { params: { stage: number; accepted: boolean }; result: null };
  /**
   * Archives or unarchives a Task at `version`. An archive leaves every list at once and comes back if refused; a
   * conflict (409) reads the Task again. One at a time per Task: another while one is under way does nothing and
   * answers false.
   */
  "tasks.archive": {
    params: {
      group: string;
      conversation: string;
      action: "archive" | "unarchive";
      version: number;
    };
    result: boolean;
  };
  /**
   * Ends an open Task by hand as `completed` or `cancelled` at `version`. Staged on every list at once and rolled back
   * if refused; a conflict (409) reads the Task again. One at a time per Task: another while one is under way does
   * nothing and answers false.
   */
  "tasks.setStatus": {
    params: {
      group: string;
      conversation: string;
      status: "completed" | "cancelled";
      version: number;
    };
    result: boolean;
  };
  /**
   * Quick Chat sends `text` to the Home of `workspace`, else the Workspace in focus. A retry keeps the selected
   * Workspace, `client_request_id` and original text. The accepted message is returned without waiting for the
   * Router to answer or create a Task. A 5xx, timeout or network failure retries once with the same Home and request.
   */
  "quickChat.sendMessage": {
    params: {
      client_request_id: string;
      text: string;
      workspace?: string;
      screen_context?: import("@comma/chat-contract").ScreenContext;
      local_files?: import("./chat/api.ts").CommaLocalFileRef[];
      reply_to_message_id?: string;
    };
    result: QuickChatMessage;
  };
  /**
   * Shows `text` in the Home of `workspace`, when a window has it open, as a message being sent while Quick Chat
   * prepares its final words; again, it replaces them. It makes no request. `quickChat.sendMessage` with the same
   * `client_request_id` sends that message with the words it gives, and `quickChat.failPreparation` ends it as a
   * failed one. The caller ends each message it showed.
   */
  "quickChat.prepareMessage": {
    params: { client_request_id: string; text: string; workspace: string };
    result: null;
  };
  /** Ends a message `quickChat.prepareMessage` showed as a failed one, which keeps its words for a retry. */
  "quickChat.failPreparation": {
    params: { client_request_id: string; workspace: string };
    result: null;
  };
  /**
   * A one-minute, single-use ticket for live dictation's socket (`url`): the words as they are spoken. Fails
   * (503) where the server has no live speech recognition.
   */
  "quickChat.dictationTicket": {
    params: Record<string, never>;
    result: QuickChatDictationTicket;
  };
  /** Renames a Task: at most 200 characters. */
  "tasks.rename": {
    params: { group: string; conversation: string; title: string };
    result: null;
  };
  /** Accepts a Task's review at `reviewVersion` (the version the member saw): the Task is done. */
  "tasks.accept": {
    params: { group: string; conversation: string; reviewVersion: number };
    result: null;
  };
  /** Stops a Task its Worker runs. */
  "tasks.cancel": { params: { group: string; conversation: string }; result: null };
  /** Pins or unpins a Task in its Group: shown at once, and read again once the server answered. */
  "tasks.pin": {
    params: { group: string; conversation: string; pinned: boolean };
    result: null;
  };
  /** Reads the archived list's first page again. */
  "archivedTasks.refresh": { params: { workspace?: string }; result: null };
  /** Reads the archived list's next page. */
  "archivedTasks.more": { params: { workspace?: string }; result: null };
  "taskShares.refresh": { params: { workspace?: string }; result: null };
  "taskShares.more": { params: { workspace?: string }; result: null };
  /** Reads a Task's link again. */
  "taskShare.refresh": {
    params: { group: string; conversation: string };
    result: null;
  };
  /** Shares the Task, or moves its link's cutoff to the latest message: the link. */
  "taskShare.publish": {
    params: { group: string; conversation: string };
    result: TaskShare;
  };
  /** Replaces the link (the previous URL stops working): the new one. */
  "taskShare.reset": {
    params: { group: string; conversation: string };
    result: TaskShare;
  };
  /** Stops sharing the Task; it leaves the Shared tasks list. */
  "taskShare.revoke": { params: { group: string; conversation: string }; result: null };
  /** A document's public link; null where it is not shared. A document is its Task and its file name. */
  "documentShare.get": {
    params: { group: string; conversation: string; fileName: string };
    result: DocumentShare | null;
  };
  /** Shares the version of a document that attachment `index` of `message` holds, or moves its link there. */
  "documentShare.publish": {
    params: { group: string; conversation: string; message: string; index: number };
    result: DocumentShare;
  };
  /** Replaces the document's link (the previous URL stops working): the new one. */
  "documentShare.reset": {
    params: { group: string; conversation: string; fileName: string };
    result: DocumentShare;
  };
  /** Stops sharing the document. */
  "documentShare.revoke": {
    params: { group: string; conversation: string; fileName: string };
    result: null;
  };
  /** One page of a Group's active document links, most recently shared first; `cursor` asks for the next. */
  "documentShares.list": {
    params: { group: string; cursor?: string };
    result: { shares: SharedDocument[]; cursor: string | null };
  };
  /** Reads a Workspace's apps again. */
  "miniApps.refresh": { params: { workspace: string }; result: null };
  /** Reads one app again. */
  "miniApp.refresh": { params: { workspace: string; app: string }; result: null };
  /** Makes an app (and its repository from the template when `repo` is not given). */
  "miniApps.create": {
    params: {
      workspace: string;
      name: string;
      description?: string;
      repo?: { owner: string; name: string };
    };
    result: MiniApp;
  };
  "miniApps.update": {
    params: {
      workspace: string;
      app: string;
      name?: string;
      description?: string;
      visibility?: MiniAppVisibility;
    };
    result: MiniApp;
  };
  /** Deletes an app with its Versions, storage, link and Installs (its repository stays). */
  "miniApps.delete": { params: { workspace: string; app: string }; result: null };
  /**
   * Makes `version` (the Version the viewer previewed in the build Task) live: the server opens the Task's pull request
   * when it has none, accepts the review and merges the pull request at that Version's commit.
   */
  "miniApps.publish": {
    params: {
      workspace: string;
      app: string;
      group: string;
      conversation: string;
      reviewVersion: number;
      version: number;
      visibility?: MiniAppVisibility;
    };
    result: MiniApp;
  };
  "miniApps.rollback": {
    params: { workspace: string; app: string; version: number };
    result: MiniApp;
  };
  "miniApps.disable": { params: { workspace: string; app: string }; result: MiniApp };
  "miniApps.enable": { params: { workspace: string; app: string }; result: MiniApp };
  /** Shares the app by link: the link. */
  "miniApps.link.publish": {
    params: { workspace: string; app: string };
    result: MiniAppLink;
  };
  /** Replaces the link (the previous one stops working). */
  "miniApps.link.reset": {
    params: { workspace: string; app: string };
    result: MiniAppLink;
  };
  "miniApps.link.revoke": { params: { workspace: string; app: string }; result: null };
  /** Sets the capabilities `workspace` grants the app (Settings > Apps revokes here). */
  "miniApps.grants.set": {
    params: { workspace: string; app: string; grants: string[] };
    result: MiniApp;
  };
  "miniApps.secret.set": {
    params: { workspace: string; app: string; name: string; value: string };
    result: { secrets: string[] };
  };
  "miniApps.secret.delete": {
    params: { workspace: string; app: string; name: string };
    result: { secrets: string[] };
  };
  /** Adds a shared app to `workspace` (an Install that follows the live Version, or pins one). */
  "miniApps.install": {
    params: { workspace: string; token: string; pinnedVersion?: number };
    result: MiniApp;
  };
  "miniApps.uninstall": { params: { workspace: string; app: string }; result: null };
  /** Makes a new app from a shared one's source and starts its Coding Task. */
  "miniApps.remix": {
    params: { workspace: string; token: string };
    result: { app: MiniApp; task: { group_id: string; conversation_id: string } };
  };
  "miniApps.report": {
    params: { workspace: string; app: string; reason: string };
    result: null;
  };
  /** What a link opens: the app (no secrets, no repository) and its live Version. */
  "miniApps.link.resolve": {
    params: { token: string };
    result: { app: MiniApp; version: number };
  };
  /** Opens an app to run in a frame of this window: the session every later call names. */
  "miniApps.session.open": {
    params: {
      app: string;
      via: MiniAppVia;
      platform: MiniAppPlatform;
      version?: number;
    };
    result: MiniAppSessionInfo;
  };
  "miniApps.session.close": { params: { session: string }; result: null };
  /** The opened Version's files (kept by digest). */
  "miniApps.bundle": { params: { session: string }; result: MiniAppBundle };
  /**
   * One call of an opened app's frame: the app is the session's, never one the frame names. `confirmed` only from the
   * host's own confirm sheet.
   */
  "miniApps.invoke": {
    params: { session: string; op: string; args: unknown; confirmed?: boolean };
    result: MiniAppInvokeResult;
  };
  /** The viewer allowed `capability` on the grant sheet: kept on the Install (or the app), or for a link this run. */
  "miniApps.grant": {
    params: { session: string; capability: string };
    result: { grants: string[] };
  };
  /** The workspace the app works in from now on, on every window (kept with the account until it signs out). */
  "workspace.select": { params: { workspace: string }; result: null };
  /**
   * Re-reads the signed-in account's workspace list (after a load error, or a window coming back); with
   * `minIntervalMs`, not when the last read began that recently.
   */
  "workspace.refresh": { params: { minIntervalMs?: number }; result: null };
  "workspace.updateDesktopFlags": {
    params: { proactivity_enabled: boolean } | { point_to_ask_enabled: boolean };
    result: null;
  };
  /** Re-reads pending team workspace invitations. */
  "teamWorkspaceInvitations.refresh": {
    params: { minIntervalMs?: number };
    result: null;
  };
  /** Accepts a pending team workspace invitation and provisions the team workspace. */
  "teamWorkspaceInvitations.accept": {
    params: { bindingId: string; bindingVersion: number };
    result: { workspace: WorkspaceSummary | null };
  };
  /** Declines a pending team workspace invitation. */
  "teamWorkspaceInvitations.decline": {
    params: { bindingId: string; bindingVersion: number };
    result: null;
  };
  /**
   * Reads every shown `teamAdmin` (and, unless `overviewOnly`, `teamAdminMembers`) of `workspace` again.
   * `minIntervalMs` enforces a cooldown window and in-flight coalescing, scheduling one trailing read at the
   * earliest allowed instant unless cancelled with `cancel: true` (e.g. when leaving Usage).
   * When `reuseColdStart` is true (a direct Usage entry that just opened a fresh client subscription), an
   * overview read started by `teamAdmin`'s cold `start()` hook is reused once instead of scheduling a duplicate
   * trailing read, while a warm Store-cached replay still refreshes immediately once past cooldown.
   */
  "teamAdmin.refresh": {
    params: {
      workspace: string;
      overviewOnly?: boolean;
      minIntervalMs?: number;
      cancel?: boolean;
      reuseColdStart?: boolean;
    };
    result: null;
  };
  /**
   * Saves the org profile (owner or admin): only the given fields change. `icon`: an inline PNG, JPEG, GIF or WebP data
   * URL of at most 512,000 characters, or null to clear it. Fails with the server's code (`slug_taken`,
   * `reserved_slug`, `invalid_slug`, `invalid_name`, `invalid_icon`, `invalid_locale`, `insufficient_role`…).
   */
  "teamAdmin.updateGeneral": {
    params: {
      workspace: string;
      name?: string;
      slug?: string;
      icon?: string | null;
      defaultLocale?: string | null;
    };
    result: TeamAdminGeneralSaved;
  };
  /** Saves the org model policy (owner or admin): `allowedModels` `[]` allows every model; a default null is the platform's. */
  "teamAdmin.updateModels": {
    params: {
      workspace: string;
      allowedModels?: unknown[];
      defaultRouterModel?: unknown;
      defaultTaskModel?: unknown;
    };
    result: TeamAdminModelsSaved;
  };
  /** Whether a new org slug can be taken (rate limited per account: fails with `rate_limited`). */
  "teamAdmin.checkSlug": { params: { slug: string }; result: TeamSlugAvailability };
  /**
   * The account leaves the org of Team Workspace `workspace`, which suspends that Workspace (its data stays for a
   * re-invite); the workspace list is read again. Fails with `sole_owner_must_transfer` for the org's only owner.
   */
  "teamAdmin.leave": { params: { workspace: string }; result: TeamWorkspaceLeft };
  /** Invites a person to the org with a Team Workspace (owner or admin; `role` admin needs an owner). */
  "teamAdmin.inviteMember": {
    params: {
      workspace: string;
      email: string;
      role?: TeamOrgRole;
      commaEmail?: string;
      capCredits?: number;
    };
    result: TeamAdminMemberWrite;
  };
  /** Changes a member's org role. Fails with `last_owner` for the only owner. */
  "teamAdmin.updateMemberRole": {
    params: { workspace: string; bftUserId: string; role: TeamOrgRole };
    result: TeamAdminMemberWrite;
  };
  /** Sets a member's monthly credit cap, or resets it to the org default (`resetToDefault`). */
  "teamAdmin.updateMemberCap": {
    params: {
      workspace: string;
      bftUserId: string;
      capCredits?: number;
      resetToDefault?: boolean;
    };
    result: TeamAdminMemberWrite;
  };
  /** Suspends a member's Team Workspace and keeps the membership. */
  "teamAdmin.unbindMember": {
    params: { workspace: string; bftUserId: string };
    result: TeamAdminMemberWrite;
  };
  /** Removes a member from the org. */
  "teamAdmin.removeMember": {
    params: { workspace: string; bftUserId: string };
    result: TeamAdminMemberWrite;
  };
  /**
   * The Stripe checkout of a self-serve org's first seats (`quantity` at least the members it has, and at least 1).
   * Fails with `team_seat_limit_reached` (detail `seat_limit`, `occupied_seats`) under that, or
   * `subscription_already_exists` / `subscription_checkout_pending` when seats are already sold or being bought.
   */
  "teamAdmin.seatCheckout": {
    params: { workspace: string; quantity: number };
    result: TeamSeatSession;
  };
  /**
   * Sets the seat count of a running seat subscription. An increase is charged at once (prorated); a decrease applies
   * at renewal and narrows the seat limit at once. `operationKey` (8–100 of `A-Za-z0-9_-`) names one intent: a retry
   * of it sends the same key. Fails with `team_seat_change_unknown` (503, detail `operation_key`) when the outcome is
   * not known yet: send the same key and quantity again.
   */
  "teamAdmin.changeSeats": {
    params: { workspace: string; quantity: number; operationKey: string };
    result: TeamSeatChange;
  };
  /** The Stripe portal of the seat subscription: invoices, payment method, cancel. */
  "teamAdmin.seatPortal": {
    params: { workspace: string };
    result: TeamSeatSession;
  };
  /**
   * Whether a new Team Workspace can take `slug` (`GET /v1/comma/me/team-workspaces/slug-availability`). A slug out of
   * format is answered `invalid_format` without asking the server.
   */
  "teamWorkspaces.checkSlug": {
    params: { slug: string };
    result: TeamWorkspaceSlugAvailability;
  };
  /**
   * Creates a self-serve Team Workspace and its Organization (`POST /v1/comma/me/team-workspaces`), then reads the
   * workspace list again and makes the new workspace the one the app works in. A repeat with the same name and slug
   * after a failure sends the same idempotency key, so it resumes the same Organization. Fails with the server's code:
   * `invalid_name`, `invalid_slug`, `reserved_slug`, `slug_taken`, `idempotency_key_conflict`, `rate_limited`,
   * `self_serve_org_limit_reached`, `forbidden`, or a 503 code.
   */
  "teamWorkspaces.create": {
    params: { name: string; slug?: string };
    result: CreatedTeamWorkspace;
  };
  /** Connects with a same-org colleague in a team workspace for People task requests. */
  "teamColleagues.connect": {
    params: {
      workspace: string;
      targetWorkspaceId: string;
    };
    result: null;
  };
  /**
   * A drop on the Task board: `visible`, the bucket's shown cards in their new order, takes the slots they held among
   * the stored ones (hidden Tasks keep theirs). Shown at once; saved one write at a time per bucket, the newest drop
   * only. Fails when its save failed (the arrangement stays); answers when saved or replaced by a newer drop.
   */
  "taskOrder.set": {
    params: { group: string; bucket: string; visible: string[] };
    result: null;
  };
  /**
   * Reads `workspace`'s balance again now (a window got the focus back). Without `workspace`, reads each shown
   * `billing` topic again; one whose read is still running waits for that read.
   */
  "billing.refresh": { params: { workspace?: string }; result: null };
  /** The person came back from Stripe: the balance is read again on a backoff for about 30 s, until it changes. */
  "billing.returned": { params: { workspace: string }; result: null };
  /** A Stripe checkout for a plan or credit pack; the UI opens `url`. */
  "billing.checkout": {
    params: { workspace: string; plan: string; return: BillingReturn };
    result: { url: string };
  };
  "billing.getAutoTopup": {
    params: { workspace: string };
    result: BillingAutoTopupSettings;
  };
  "billing.setAutoTopup": {
    params: { workspace: string; settings: BillingAutoTopupUpdate };
    result: BillingAutoTopupSettings;
  };
  /** The Stripe customer portal; the UI opens `url`. */
  "billing.portal": {
    params: { workspace: string; return: BillingReturn };
    result: { url: string };
  };
  /** What changing the subscription to `plan` would do, and the id its change is to be made with. */
  "billing.previewChange": {
    params: { workspace: string; plan: string };
    result: { preview: BillingChangePreview; request: string };
  };
  /** Changes the subscription as previewed; an upgrade answers the `url` to pay at. The balance is read again. */
  "billing.change": {
    params: {
      workspace: string;
      plan: string;
      preview: BillingChangePreview;
      request: string;
      return: BillingReturn;
    };
    result: { url: string | null };
  };
  /** Cancels the subscription's renewal; the balance is read again. */
  "billing.cancelRenewal": { params: { workspace: string }; result: null };
  /** Redeems a code; the balance is read again. */
  "billing.redeem": { params: { workspace: string; code: string }; result: null };
  /** Closes the credit warning shown for a workspace until its grants change or it gets lower. */
  "billing.dismissWarning": { params: { workspace: string }; result: null };
  /**
   * Reads a workspace's provider warning again: the UI asks when its window is focused and when a chat stops on a
   * sign-in. With `minIntervalMs`, not within that long of the workspace's last read.
   */
  "providerWarning.refresh": {
    params: { workspace: string; minIntervalMs?: number };
    result: null;
  };
  /** Closes the notice of the provider warning shown for a workspace, for this sign-out of its profile. */
  "providerWarning.dismiss": {
    params: { workspace: string; profileId: string; epoch: string };
    result: null;
  };
  /**
   * Buys a plan or credit pack through this app's store for `workspace`'s Billing Account. A paid purchase is reported
   * to the server, and finished once it is recorded; one the server could not record yet stays with the store
   * (`billing.storeSettle`). Fails `unsupported` where the app sells through no store, and with the server's code
   * (`subscription_active_elsewhere`) when another channel's subscription runs.
   */
  "billing.storePurchase": {
    params: { workspace: string; plan: string };
    result: StorePurchaseResult;
  };
  /**
   * Reports the store's unfinished transactions (the app asks at launch and when the store hands it one: a renewal,
   * an approved Ask to Buy), through `workspace` or the account's first. Answers how many were recorded.
   */
  "billing.storeSettle": {
    params: { workspace?: string };
    result: { recorded: number };
  };
  /** Restores purchases: asks the store again, then settles what it hands back. */
  "billing.storeRestore": {
    params: { workspace: string };
    result: { recorded: number };
  };
  /** Opens the store's own subscription management. */
  "billing.storeManage": { params: Record<string, never>; result: null };
  /** Reads the workspace and Telegram again. */
  "telegram.refresh": { params: Record<string, never>; result: null };
  /** Starts Telegram's official login; the UI opens `authorizationUrl`, and the core follows the login from there. */
  "telegram.connect": {
    params: { environment: string };
    result: { authorizationUrl: string };
  };
  /** Cancels the login under way; `closed` when its window was closed (shown as a failure). */
  "telegram.cancel": { params: { closed?: boolean }; result: null };
  "telegram.disconnect": { params: Record<string, never>; result: null };
  "condensedWorkspace.setEnabled": {
    params: { group: string; enabled: boolean };
    result: null;
  };
  "condensedWorkspace.apply": {
    params: {
      group: string;
      operations: (
        | { op: "add"; text: string }
        | { op: "replace"; id: string; text: string }
        | { op: "remove"; id: string }
      )[];
    };
    result: null;
  };
  /** Reads the first page and this computer again now (a window got the focus back). */
  /** Reads Compute again now, with a fresh allowance of reads. */
  /**
   * The command palette's Task search: `query` in the Group `group` (with `prefer` its workspace), or with no group the
   * workspace `prefer`'s (else the first). Waits 180 ms first; the page cancels it when the query changes.
   */
  "search.tasks": {
    params: { query: string; group?: string; prefer?: string };
    result: TaskSearchValue;
  };
  /** The Messages of the Task `conversation` that match `query`, oldest first: a Task opened from a hit steps through them. */
  "search.taskMessages": {
    params: { query: string; group: string; conversation: string };
    result: TaskMessageSearchValue;
  };
  /** The command palette's Task file search: file names containing `query`, scoped as `search.tasks`. */
  "search.taskFiles": {
    params: { query: string; group?: string; prefer?: string };
    result: TaskFileSearchValue;
  };
  /** One page of the files Agents attached to the Group's Tasks, newest first; `conversation` keeps one Task's. */
  "taskFiles.list": {
    params: { group: string; conversation?: string; cursor?: string };
    result: TaskFilesValue;
  };
  /** A window came back: briefings last read a minute or more ago are read again. */
  "recommendations.revisit": { params: Record<string, never>; result: null };
  /** Home shown again: discovery checks start over and the briefing is read at once. */
  /**
   * Enrolls this device's Drive node (`nk`, its public key) in the Workspace's network: the zone to bind, or null while
   * the network is not ready.
   */
  /** Reads a shown `slackDirectory` again when what is kept ran out (the @ menu opened or typed in). */
  "slackDirectory.reread": { params: { workspace: string }; result: null };
  /** Reads the Drive index again now (after a failure the person retries). */
  "driveSearch.retry": { params: Record<string, never>; result: null };
  /** Reads a shown `sessionBrowser` now (the browser panel's refresh), and every 10 s from then. */
  "sessionBrowser.refresh": {
    params: { workspace: string; conversation: string; participant: string };
    result: null;
  };
  /** Issues a Linux installation command for the current member's Workspace. */
  "computeNode.installCommand": {
    params: { workspaceId: string; requestId: string };
    result: { command: string; expiresAt: string };
  };
  /** Authorizes installing a compute node (idempotent by `requestId`): its one-time descriptor. Main's only. */
  "computeNode.authorize": {
    params: { workspaceId: string; requestId: string; lease: HostSessionLease };
    result: ComputeNodeAuthorizationValue;
  };
  /** Authorizes the operation's install again: a new descriptor. Main's only. */
  "computeNode.retry": {
    params: { workspaceId: string; registrationId: string; lease: HostSessionLease };
    result: ComputeNodeAuthorizationValue;
  };
  /** Reads the install operation once. Main's only. */
  "computeNode.inspect": {
    params: { workspaceId: string; registrationId: string; lease: HostSessionLease };
    result: ComputeNodeRegistrationValue;
  };
  /** Enables or disables the node. Main's only. */
  "computeNode.configure": {
    params: {
      workspaceId: string;
      registrationId: string;
      enabled: boolean;
      lease: HostSessionLease;
    };
    result: ComputeNodeRegistrationValue;
  };
  /** Revokes the node's registration. Main's only. */
  "computeNode.revoke": {
    params: { workspaceId: string; registrationId: string; lease: HostSessionLease };
    result: ComputeNodeRegistrationValue;
  };
  /** The Registration bound to the original client request. Main's only. */
  "computeNode.requestRegistration": {
    params: { workspaceId: string; requestId: string; lease: HostSessionLease };
    result: { registrationId: string };
  };
  "computeNode.cancelRequest": {
    params: { workspaceId: string; requestId: string; lease: HostSessionLease };
    result: { registrationId: string; hostBound: boolean };
  };
  /** What this account may do with the local workloads `targets` name. Main's only. */
  "computeNode.localMappings": {
    params: {
      workspaceId: string;
      targets: ComputeLocalWorkloadTarget[];
      lease: HostSessionLease;
    };
    result: ComputeLocalMapping[];
  };
  /** A page of a local workload target's workloads, after `afterId`. Main's only. */
  "computeNode.localWorkloads": {
    params: {
      workspaceId: string;
      target: ComputeLocalWorkloadTarget;
      afterId?: string;
      lease: HostSessionLease;
    };
    result: ComputeLocalWorkloads;
  };
  /** The recovery challenges for local registrations. Main's only. */
  "computeNode.recoveryCandidates": {
    params: { workspaceId: string; registrationIds: string[]; lease: HostSessionLease };
    result: ComputeRecoveredBinding[];
  };
  /**
   * A Connector credential for the workspace: for a device `name`d, which must first connect within
   * `registrationExpiresInSeconds` when given. The app's own channel only (desktop Main, the Android app).
   */
  "connector.createToken": {
    params: {
      workspaceId: string;
      expiresInSeconds?: number;
      stableDeviceId?: string;
      name?: string;
      registrationExpiresInSeconds?: number;
      lease: HostSessionLease;
    };
    result: CommaConnectorToken;
  };
  /** Revokes a Connector credential, given up after `timeoutMs` (at most 10 s). The app's own channel only. */
  "connector.revokeToken": {
    params: {
      workspaceId: string;
      token: string;
      timeoutMs?: number;
      lease: HostSessionLease;
    };
    result: null;
  };
  /**
   * A Comma device's Connector token and voice key, for the phone that sets it up (all or nothing). `offer`: the setup
   * offer it answers. The app's own channel only.
   */
  "connector.provisionDevice": {
    params: {
      workspaceId: string;
      name: string;
      offer?: string;
      lease: HostSessionLease;
    };
    result: {
      deviceId: string;
      connectorToken: string;
      connectUrl: string;
      voiceKeyId: string;
      voiceKey: string;
      voiceServer: string;
      voiceGroup: string;
      offerUpdated: boolean;
    };
  };
  /** Revokes a Comma device's Connector token (when given) and voice key (by id, or by its name). The app's only. */
  "connector.unprovisionDevice": {
    params: {
      workspaceId: string;
      deviceId: string;
      connectorToken?: string;
      voiceKeyId?: string;
      lease: HostSessionLease;
    };
    result: null;
  };
  /** Settings › Devices' install command: a Connector credential, or a station enrollment. Main's only. */
  "connector.deviceInstall": {
    params: {
      workspaceId: string;
      name: string;
      alias: string;
      lease: HostSessionLease;
    };
    result: CommaDeviceInstall;
  };
  /** Shows `tab` of a shown `browserView`; control of the tab before it is let go. */
  "browserView.selectTab": {
    params: BrowserViewRef & { tab: string };
    result: null;
  };
  /** Reads a shown `browserView`'s tabs again and opens its stream again, letting go of control. */
  "browserView.reconnect": { params: BrowserViewRef; result: null };
  /**
   * A control command on the selected tab (`take_control`, `return_control`, `close`, `clear_storage`), ignored while
   * one is under way; a failure is the view's `error`. `closed`: the browser is closed now.
   */
  "browserView.command": {
    params: BrowserViewRef & {
      operation: "take_control" | "return_control" | "close" | "clear_storage";
    };
    result: { closed: boolean };
  };
  /**
   * Sends `input` to the selected tab while this viewer controls it: one at a time, in order, at most 32 waiting
   * (more is the view's `queueFull` error). A failure lets go of control. After a `navigate`, the tabs are read again
   * so the view names the new address.
   */
  "browserView.input": {
    params: BrowserViewRef & { input: BrowserViewInput; tab?: string };
    result: boolean;
  };
  /** Acknowledges consumption of `restoredText` at `seq` so remounts never re-fill it. */
  "browserView.ackRestoredText": {
    params: BrowserViewRef & { seq: number };
    result: null;
  };
  /** Responds to a JavaScript dialog (`alert`/`confirm`/`prompt`) on the selected tab, serialized with input drain. */
  "browserView.dialog": {
    params: BrowserViewRef & {
      tab: string;
      dialogId?: string;
      action: "accept" | "dismiss";
      promptText?: string;
    };
    result: { closed: boolean };
  };
  /** Reads the Drive node's state now (after a restart), and polls it again while it starts. */
  /** Reads Drive again now (a window came back to the front). */
  "drive.refresh": { params: Record<string, never>; result: null };
  /** Lists another device's copies, or this one's, and how diverged paths read. */
  "drive.setView": {
    params: { originDeviceId?: string; versionPolicy?: DriveVersionPolicy };
    result: null;
  };
  /** Reads the copies of a diverged path into its file (`versions`). */
  "drive.versions": { params: { file: string }; result: DriveFileVersion[] };
  /** Settles a diverged path on one of its copies. */
  "drive.settle": { params: { file: string; version: string }; result: null };
  /** Takes the cluster's newest copy of paths into this device's folder. */
  "drive.adoptNewest": { params: { files: string[] }; result: null };
  /** Deletes files; a System Files entry only if it still holds what was read (`changed` when it did not). */
  "drive.delete": {
    params: { files: string[]; expectedHashes?: Record<string, string> };
    result: null;
  };
  "drive.keepOffline": {
    params: { files: string[]; keepOffline: boolean };
    result: null;
  };
  /** Publishes a folder the person picks as a new space; null when they dismissed the dialog. */
  "drive.addSpace": {
    params: Record<string, never>;
    result: { space: string; name: string; path: string } | null;
  };
  "drive.renameSpace": { params: { space: string; name: string }; result: null };
  /** Stops publishing or keeping a copy of a space here; its files on disk stay. */
  "drive.removeSpace": { params: { space: string }; result: null };
  /** Mirrors a space on this device or stops; what the sync did goes into the history. */
  "drive.setSpaceSynced": {
    params: { space: string; synced: boolean };
    result: DriveAdoptionCounts | null;
  };
  /** What syncing a published space would do, without writing. */
  "drive.planSpaceSync": { params: { space: string }; result: DriveAdoptionCounts };
  /** Takes the cluster's copy for every failed sync line still open. */
  "drive.retrySync": { params: Record<string, never>; result: null };
  /** Brings a node that could not start down and up again. */
  "drive.restart": { params: Record<string, never>; result: null };
  /** A file's bytes. */
  "drive.read": {
    params: { file: string };
    result: { bytes: Uint8Array; mediaType: string };
  };
  /** Writes a file of at most 10 MB into a space; a System Files entry only if it still holds `expectedHash`. */
  "drive.write": {
    params: {
      space: string;
      folderPath?: string;
      name: string;
      bytes: Uint8Array;
      expectedHash?: string;
    };
    result: { file: string };
  };
  /** Finds one file of a space by its path without reading the rest (a link to it). */
  "drive.reveal": { params: { space: string; path: string }; result: { file: string } };
  /**
   * Downloads a file as a transfer: saved into Downloads on the desktop, or its bytes for the page to save on the
   * web. Fails as the transfer does.
   */
  "drive.download": { params: { file: string }; result: DriveDownloaded };
  /**
   * Downloads a selection of files preserving their folder structure: on desktop into a single folder inside
   * Downloads (with an opaque handle to reveal it); on web as a single `.zip` archive containing the folder tree.
   */
  "drive.downloadBatch": {
    params: {
      files: readonly string[];
      baseFolderPath?: string;
      rootFolderName?: string;
    };
    result: DriveBatchDownloaded;
  };
  /**
   * Uploads files into a space, at `folderPath` and each file's `relativeDir` under it, each as a transfer; answers
   * once all have ended. Local-node uploads carry a `ref` staged with Main (Electron); hosted writable spaces (such as
   * a Team Workspace's Organization Drive) carry raw `bytes`.
   */
  "drive.upload": {
    params: {
      space: string;
      folderPath?: string;
      /** When given, the upload is rejected if the active workspace changed before enqueueing. */
      workspaceId?: string;
      files: (
        | { ref: string; name: string; relativeDir?: string }
        | { bytes: Uint8Array; name: string; relativeDir?: string }
      )[];
    };
    result: { uploaded: number; failed: number };
  };
  /** Runs a failed transfer again: a download answers as `drive.download` does, an upload null. Fails as it does. */
  "drive.retryTransfer": {
    params: { transfer: string };
    result: DriveDownloaded | null;
  };
  /** Drops every finished transfer; those still moving stay. */
  "drive.dismissTransfers": { params: Record<string, never>; result: null };
  /** Saves a generated UI's own state (`state`) or its cards' progress (`cards`) as JSON text of at most 32 KiB. */
  "dynamicUiState.save": {
    params: { key: string; kind: "state" | "cards"; text: string };
    result: null;
  };
  /** Marks ids at revisions (`entries`) or at the core's time (`ids`); a mark never moves back. */
  "marks.mark": {
    params: { kind: MarkKind; entries?: [string, number][]; ids?: string[] };
    result: null;
  };
  "marks.unmark": { params: { kind: MarkKind; ids: string[] }; result: null };
  /** Reads the kind again where the server keeps it (`chatTaskDismissed`): the reader came back to the window. */
  "marks.refresh": { params: { kind: MarkKind }; result: null };
  /** Reads the profile again. */
  "profile.refresh": { params: Record<string, never>; result: null };
  /** Saves the name or the app language; answers the saved profile. */
  "profile.update": { params: { name?: string; locale?: string }; result: Profile };
  /** Sends a new avatar image (already cropped); answers the saved profile. */
  "profile.uploadAvatar": {
    params: { bytes: Uint8Array; type: string; name: string };
    result: Profile;
  };
  /** Removes the avatar; answers the saved profile. */
  "profile.removeAvatar": { params: Record<string, never>; result: Profile };
  "accountSessions.refresh": { params: Record<string, never>; result: null };
  /** Signs out one other session. */
  "accountSessions.revoke": { params: { id: string }; result: null };
  /** Signs out every session but this one; answers how many. */
  "accountSessions.revokeOthers": { params: Record<string, never>; result: number };
  /**
   * Mails the account's email a code that confirms deleting the account. Refused (`subscription_active`) while a
   * subscription still renews, and (`sole_owner_must_transfer`, `detail: { orgs: string[] }` with the names the server
   * gave, maybe none) while the account is the only owner of an organization.
   */
  "accountDeletion.requestCode": {
    params: Record<string, never>;
    result: { challengeId: string };
  };
  /**
   * Confirms deletion with the mailed code; every session, this one too, then ends, and the server deletes the
   * account after seven days unless the person signs in again before then. Refused with
   * `invalid_verification_code` (the session stays), `subscription_active` or `sole_owner_must_transfer`.
   */
  "accountDeletion.delete": {
    params: { challengeId: string; code: string };
    result: null;
  };
  /** Mails the account's email a code that starts changing the email the person signs in with. */
  "emailChange.requestCode": {
    params: Record<string, never>;
    result: { challengeId: string };
  };
  /**
   * Checks the account email's code and mails a code to the new `email`. Refused with `invalid_verification_code`,
   * `invalid_email`, `same_email`, `email_taken` (another account has it) or `email_pending_deletion` (the account
   * that has it is waiting to be deleted; `detail.deletion_scheduled_at` says when).
   */
  "emailChange.requestNewCode": {
    params: { email: string; challengeId: string; code: string };
    result: { challengeId: string };
  };
  /**
   * Changes the account's email with the new email's code; the session stays and is checked again. Refused with
   * `invalid_verification_code` or `email_changed` (the email changed meanwhile).
   */
  "emailChange.confirm": {
    params: { challengeId: string; code: string };
    result: { email: string };
  };
  /** Unauthenticated preview of an IM guest Magic Link claim token (provider, masked handle, expiry). */
  "imGuest.claim.preview": {
    params: { token: string };
    result: ImGuestClaimPreviewResult;
  };
  /**
   * Redeems an IM guest Magic Link into the signed-in registered account's Workspace, with bounded retry on
   * `workspace_provisioning` and channel lock contention (`*_link_busy`).
   */
  "imGuest.claim.redeem": {
    params: { token: string; workspaceId?: string; replaceExisting?: boolean };
    result: ImGuestClaimRedeemResult;
  };
  /**
   * Registers the device's APNs token (`token`, of `environment`) for the session `session`, to be told of
   * `workspace`'s Tasks (its `group`). Refused (`session_changed`) when another session is signed in now.
   */
  "notifications.registerDevice": {
    params: {
      session: string;
      workspace: string;
      group: string;
      token: string;
      environment: "sandbox" | "production";
      bundleId: string;
      locale: string;
    };
    result: NotificationRegistration;
  };
  /** Takes this session's device token off the server (done when the server answered). */
  "notifications.unregisterDevice": { params: Record<string, never>; result: null };
  /**
   * Registers a Live Activity token: one that starts the Tasks Live Activity (push-to-start), or with `activity` the
   * token of that running one. `registration` is the app's id for it (a UUID), which the answer carries back.
   */
  "notifications.registerActivity": {
    params: {
      session: string;
      workspace: string;
      group: string;
      token: string;
      environment: "sandbox" | "production";
      bundleId: string;
      locale: string;
      registration: string;
      activity?: string;
    };
    result: NotificationRegistration;
  };
  /** Takes one registration off the server, saying why when it is known. */
  "notifications.unregister": {
    params: {
      id: string;
      reason?:
        | "dismissed"
        | "expired"
        | "finished"
        | "stopped"
        | "disabled"
        | "authority_changed";
    };
    result: null;
  };
  /** The Tasks of `group` the Tasks Live Activity follows now (at most two), as the server picks them. */
  "notifications.taskActivity": { params: { group: string }; result: TaskActivity };
  /**
   * Registers a generalized Live Status Activity token (`live_status_v1`): push-to-start when `activity` and `liveKey`
   * are omitted, or a per-key update token when both are provided.
   */
  "notifications.registerLiveStatus": {
    params: {
      session: string;
      workspace: string;
      group: string;
      token: string;
      environment: "sandbox" | "production";
      bundleId: string;
      locale: string;
      registration: string;
      activity?: string;
      liveKey?: string;
    };
    result: NotificationRegistration;
  };
  /** Takes one generalized Live Status Activity registration off the server, saying why when it is known. */
  "notifications.unregisterLiveStatus": {
    params: {
      id: string;
      reason?:
        | "dismissed"
        | "expired"
        | "finished"
        | "stopped"
        | "disabled"
        | "authority_changed";
    };
    result: null;
  };
  /** The active generalized Live Status items of `group`, as the server keeps them. */
  "notifications.liveStatuses": { params: { group: string }; result: LiveStatuses };
  /** The Router chat's unread replies in `group`. */
  "notifications.routerUnread": { params: { group: string }; result: RouterUnread };
  /** Marks the Router chat read up to the message `messageId` shown: its unread replies after. */
  "notifications.readRouter": {
    params: { group: string; messageId: string; scope?: ChatThreadScope };
    result: RouterUnread;
  };
  /**
   * A one-time pairing the iPhone hands its Apple Watch, which the watch exchanges for a session of its own. Only it
   * crosses to the watch, never this session's credential.
   */
  "accountSessions.pairWatch": {
    params: Record<string, never>;
    result: { pairingId: string; pairingSecret: string; expiresAt: number };
  };
  "recommendations.visit": { params: { workspace: string }; result: null };
  /** Creates the Routines on `timezone` (the onboarding's apps step): the server then generates the first briefing. */
  "recommendations.start": {
    params: { workspace: string; timezone?: string };
    result: null;
  };
  /** Reports privacy-safe desktop metadata so desktop and mobile onboarding can propose real tasks. */
  "onboarding.reportComputerContext": {
    params: OnboardingComputerContextInput;
    result: { ok: boolean; observedAt: number | null };
  };
  /** Asks the server to generate a briefing now; `rateLimited` when the hourly budget refused it. */
  "recommendations.refresh": {
    params: { workspace: string };
    result: { rateLimited: boolean };
  };
  /** Saves the briefing's schedule, auto-enable choice and changed source flags. */
  "recommendations.updateSettings": {
    params: { workspace: string; patch: unknown };
    result: null;
  };
  /** The member no longer needs to see one source item (dismissed or handled from Home). */
  "recommendations.dismiss": {
    params: {
      workspace: string;
      sourceId: string;
      sourceUrl: string;
      reason?: "dismissed" | "handled" | undefined;
    };
    result: null;
  };
  "homeLayout.selectSpace": {
    params: { workspace: string; spaceId: string };
    result: null;
  };
  "homeLayout.createSpace": {
    params: {
      workspace: string;
      id?: string | undefined;
      name: string;
      icon?: string | undefined;
      theme?: HomeSpaceTheme | undefined;
    };
    result: HomeSpace;
  };
  "homeLayout.updateSpace": {
    params: {
      workspace: string;
      spaceId: string;
      patch: {
        name?: string | undefined;
        icon?: string | undefined;
        theme?: HomeSpaceTheme | undefined;
        sortOrder?: number | undefined;
      };
    };
    result: HomeSpace;
  };
  "homeLayout.deleteSpace": {
    params: { workspace: string; spaceId: string };
    result: null;
  };
  "homeLayout.reorderSpaces": {
    params: { workspace: string; spaceIds: string[] };
    result: HomeSpace[];
  };
  "homeLayout.pinWidget": {
    params: {
      workspace: string;
      id?: string | undefined;
      spaceId?: string | undefined;
      kind: HomeWidgetKind;
      size?: HomeWidgetSize | undefined;
      /** Its place in the Space; under all of it without one. */
      sortOrder?: number | undefined;
      col?: number | undefined;
      title?: string | undefined;
      icon?: string | undefined;
      phase?: HomeWidgetPhase | undefined;
      uiRef?: string | undefined;
      uiPayload?: Record<string, unknown> | undefined;
      loopId?: string | undefined;
      scheduleId?: string | undefined;
      sourceConversationId?: string | undefined;
      sourceMessageId?: string | undefined;
      builtinType?: string | undefined;
      stateJson?: Record<string, unknown> | undefined;
    };
    result: HomeWidget;
  };
  "homeLayout.updateWidget": {
    params: {
      workspace: string;
      widgetId: string;
      patch: {
        title?: string | undefined;
        icon?: string | null | undefined;
        phase?: HomeWidgetPhase | undefined;
        size?: HomeWidgetSize | undefined;
        spaceId?: string | undefined;
        sortOrder?: number | undefined;
        col?: number | undefined;
        uiRef?: string | undefined;
        uiPayload?: Record<string, unknown> | undefined;
        stateJson?: Record<string, unknown> | undefined;
        baseViewRev?: number | undefined;
      };
    };
    result: HomeWidget;
  };
  "homeLayout.removeWidget": {
    params: { workspace: string; widgetId: string };
    result: null;
  };
  "homeLayout.refreshWidget": {
    params: { workspace: string; widgetId: string };
    result: HomeWidgetRefreshResult;
  };
  "homeLayout.reorderWidgets": {
    params: {
      workspace: string;
      items: Array<{
        id: string;
        spaceId: string;
        sortOrder: number;
        col?: number | undefined;
        size?: HomeWidgetSize | undefined;
      }>;
    };
    result: HomeWidget[];
  };
  "homeLayout.saveWidgetState": {
    params: {
      workspace: string;
      widgetId: string;
      records?: Record<string, unknown> | undefined;
      stateJson?: Record<string, unknown> | undefined;
    };
    result: HomeWidget;
  };
  "proactive.set": { params: { prefer?: string; enabled: boolean }; result: null };
  /**
   * One page of the Group Router's files under `path` (`/memory/...` or `/imports/...`), in path order; `cursor` is the
   * previous page's `next_cursor`. Files the user may not read are left out.
   */
  "systemFiles.list": {
    params: { group: string; path: string; cursor?: string };
    result: {
      files: {
        path: string;
        size: number;
        hash?: string | null;
        modified_at?: number | null;
      }[];
      next_cursor: string | null;
    };
  };
  /** One text file of the Router, at most 1 MB, with the content `hash` a later write or delete names. */
  "systemFiles.read": {
    params: { group: string; path: string };
    result: { path: string; content: string; size: number; hash?: string | null };
  };
  /**
   * Creates or replaces one memory file; `/imports` and the other paths are read-only. With `expectedHash`, fails with
   * status 409 when the file changed since (or is gone); answers the new `hash`.
   */
  "systemFiles.write": {
    params: { group: string; path: string; content: string; expectedHash?: string };
    result: { path: string; size: number; hash?: string | null };
  };
  /** Deletes one memory file; `expectedHash` as for `systemFiles.write`. */
  "systemFiles.delete": {
    params: { group: string; path: string; expectedHash?: string };
    result: { path: string; deleted: boolean };
  };
  /** The Router's effective instructions, with the content `hash` a later write names. */
  "systemFiles.instructions": {
    params: { group: string };
    result: { content: string; hash?: string | null };
  };
  /**
   * Replaces the Router's instructions; empty content clears them. With `expectedHash`, fails with status 409 when
   * they changed since; answers them and their new `hash`.
   */
  "systemFiles.writeInstructions": {
    params: { group: string; content: string; expectedHash?: string };
    result: { content: string; hash?: string | null };
  };
  "skills.refresh": { params: { workspace: string }; result: null };
  /** One skill's content and the paths of its files. */
  "skills.detail": {
    params: { workspace: string; skill: string };
    result: SkillDetail;
  };
  "skills.file": {
    params: { workspace: string; skill: string; path: string };
    result: { content: string; path: string };
  };
  /** Clears the workspace's shared browser logins. */
  "browser.clearStorage": { params: { workspace: string }; result: null };
  /**
   * Brings the app on this device back to a new install's state: the core stops its work and deletes what it keeps,
   * then its host resets its own part and starts a new core (`ResetPorts`). Electron's core does not answer: its
   * process ends with the reset, and every channel to it closes. Fails `unavailable` where the host cannot reset.
   */
  "app.reset": { params: Record<string, never>; result: null };
  /**
   * Checks for an update now (the menu's Check for Updates): joins the check under way, else checks; one already
   * downloaded answers `ready` at once. `unconfigured`: this build has no update feed. Fails when the check failed.
   */
  "appUpdate.check": {
    params: Record<string, never>;
    result: { outcome: "unconfigured" | "current" | "ready" };
  };
  /** Restarts into the downloaded update; `applied` false when the platform could not start it. */
  "appUpdate.apply": { params: Record<string, never>; result: { applied: boolean } };
  /** The main window came back (focus, the network): a check overdue on the wall clock (after sleep) runs now. */
  "appUpdate.wake": { params: Record<string, never>; result: null };
  "compute.refresh": { params: Record<string, never>; result: null };
  /** The local node ticked: one read if something prepares. */
  "compute.observe": { params: Record<string, never>; result: null };
  /** Creates a Shell; a creation that got no answer is asked again with the same request id. */
  "compute.create": {
    params: { workspace: string; environment: string; name?: string };
    result: ComputeWorkload;
  };
  /** One workload as the server has it now. */
  "compute.workload": {
    params: { workspace: string; id: string };
    result: ComputeWorkload;
  };
  "compute.retry": {
    params: { workspace: string; id: string; generation: number };
    result: ComputeWorkload;
  };
  "compute.rename": {
    params: { workspace: string; id: string; name: string };
    result: ComputeWorkload;
  };
  /** Deletes a workload; `request` the deletion under way, else the one kept on the device, else a new one. */
  "compute.delete": {
    params: {
      workspace: string;
      id: string;
      generation: number;
      request?: string;
      /** A fresh Delete confirmation for an ID-only legacy request, at the displayed generation. */
      confirmLegacy?: boolean;
    };
    result: ComputeWorkload;
  };
  /** A one-time enrollment command for a new station in `workspace` (owners and admins). */
  "stations.enroll": {
    params: { workspace: string; name?: string };
    result: StationEnrollment;
  };
  "stations.rename": {
    params: { workspace: string; station: string; name: string };
    result: null;
  };
  "stations.remove": { params: { workspace: string; station: string }; result: null };
  /**
   * The app is in the foreground again (a phone back from the background): the endpoint binds its sockets anew, which
   * the system may have taken meanwhile. Nothing when no endpoint is bound.
   */
  "stations.wake": { params: Record<string, never>; result: null };
  /** Starts a new chat on `station`, on the first runtime its profiles offer: its session and chat. */
  "stations.newChat": {
    params: { workspace: string; station: string };
    result: { session: string; thread: number };
  };
  /** The profiles a new Task on `station` can run on, with their models. */
  "stations.profiles": {
    params: { workspace: string; station: string };
    result: StationProfile[];
  };
  /**
   * Makes a Task on `station` (its own chat) and sends its first message: its session and chat, and the Task as any
   * Task is named (its Group and its conversation), which opens it. Made again with the same `key` (a call that failed),
   * it is the same Task. Fails `machine_offline` when the station is not reached. The first message carries
   * `attachments` (`stations.upload`), and may be them alone.
   */
  "stations.newTask": {
    params: {
      workspace: string;
      station: string;
      key: string;
      runtime: string;
      profile?: string;
      model?: string;
      effort?: string;
      title?: string;
      text: string;
      attachments?: StationAttachment[];
    };
    result: {
      session: string;
      thread: number;
      groupId: string;
      conversationId: string;
    };
  };
  /** Answers a card with one of its options (an option that closes it closes it). */
  "stations.answer": {
    params: {
      workspace: string;
      station: string;
      thread: number;
      seq: number;
      option: string;
    };
    result: null;
  };
  /** Answers a card, or an agent's question, in words. */
  "stations.reply": {
    params: {
      workspace: string;
      station: string;
      thread: number;
      seq: number;
      text: string;
    };
    result: null;
  };
  /** Says the viewer will not answer it: it leaves the list, on the station. */
  "stations.dismiss": {
    params: { workspace: string; station: string; thread: number; seq: number };
    result: null;
  };
  /** Puts a file on the station for a message to carry (`bytes` base64, at most 8 MB). */
  "stations.upload": {
    params: { workspace: string; station: string; name: string; bytes: string };
    result: StationAttachment;
  };
  /** Sets it aside on this device: it stays, listed last. */
  "stations.defer": {
    params: { workspace: string; station: string; thread: number; seq: number };
    result: null;
  };
  /** What the station's device tools allow now, asked of the station itself. */
  "stations.toolsAccess": {
    params: { workspace: string; station: string };
    result: { access: StationToolsAccess };
  };
  "stations.setToolsAccess": {
    params: { workspace: string; station: string; access: StationToolsAccess };
    result: { access: StationToolsAccess };
  };
  /** Starts updating a runtime (e.g. Claude Code) on a workspace station (`POST /updates`). */
  "stations.updateRuntime": {
    params: {
      workspace: string;
      station?: string | undefined;
      device?: string | undefined;
      runtime: StationRuntimeUpdateKind;
      lang?: string | undefined;
    };
    result: { station: string; item: StationRuntimeUpdate | null };
  };
  /** Reads a runtime's current update status from a workspace station (`GET /overview`). */
  "stations.runtimeUpdateStatus": {
    params: {
      workspace: string;
      station: string;
      runtime: StationRuntimeUpdateKind;
      lang?: string | undefined;
    };
    result: { station: string; item: StationRuntimeUpdate | null };
  };
  "devices.refresh": { params: Record<string, never>; result: null };
  /** Reads the next page. */
  "devices.more": { params: Record<string, never>; result: null };
  /** Asks a computer's Connector to check its Agent runtimes again. */
  "devices.check": { params: { device: string }; result: null };
  /**
   * The command that installs a station on another computer and adds it to `workspace` as the viewer's (any member but
   * a read-only one): it works once, until `expiresAt` (Unix s).
   */
  "devices.enroll": { params: { workspace: string }; result: DeviceEnrollment };
  /** Sets a computer's access (its owner): the access it has now, as it answered. */
  "devices.setAccess": {
    params: { workspace: string; device: string; access: DeviceAccess };
    result: DeviceAccess;
  };
  /**
   * A view of a computer's screen over the mesh, for as long as the call runs (`signal` ends it); it says how it goes
   * as progress (`ScreenViewEvent`). Fails `unsupported` where this app or the computer has no such views, and
   * `unreachable` where the computer's station cannot be reached.
   */
  "devices.openScreenView": {
    params: {
      workspace: string;
      device: string;
      /** What it shows: an app's windows, the display, or a device the station lists (`devices.listScreens`). */
      target: "app" | "display" | ScreenDeviceId;
      /** What the page decodes, the one it would rather have first: `h265`, `h264`, and `jpeg` for a preview. None: H.264. */
      codecs?: string[];
      apps?: string[];
      control: boolean;
      background?: string | undefined;
      /** A preview: it only looks, small and about twice a second. Only of a screen that says `peek`. */
      peek?: boolean;
      /**
       * The page draws the device turned, in 3D (a screen with `postures`): it takes the panel's own picture, never
       * turned, and the state says `panel`. Never of a preview; nothing for a screen without postures.
       */
      panel?: boolean;
      /** The picture's greatest width and height. */
      maxWidth?: number;
      maxHeight?: number;
      /** A device's: the running one it means (`ListedScreen.instance`). */
      instance?: string;
      /**
       * The screen's system output too, where the computer captures it: `opus` where the app decodes Opus (it takes
       * PCM too, from a computer that encodes none). Never of a preview.
       */
      audio?: boolean | "opus";
      /** The 画质 chosen (none: 自动). Never of a preview. */
      quality?: ScreenQuality;
      /**
       * The app's own decoder for this view (the phones'): its configs and frames go to the host's `screenFrames` under
       * this number, not as progress. None: they come as progress.
       */
      sink?: number;
      /**
       * The Task whose sandbox `device` is: the view asks the sandbox to show its screen as it opens and each minute
       * while it is open (`coding.screen`), and fails as that call does. Such a view only looks: `control` is false.
       */
      task?: string;
    };
    result: null;
  };
  /** Keeps the 画质 for the account's views of computers' screens on this device (null: 自动; `screenQuality`). */
  "devices.chooseScreenQuality": {
    params: { quality: ScreenQuality | null };
    result: null;
  };
  /**
   * What a computer shows besides its own screen, where the host reaches own computers (`StationMeshPorts.ownComputers`), read when a person looks: its
   * Android devices and iOS Simulators, the virtual devices and simulators that could start, and why it cannot say where it cannot. Fails `unsupported` where
   * this app has no such views, `unreachable` where the station cannot be reached now.
   */
  "devices.listScreens": {
    params: { workspace: string; device: string };
    result: {
      screens: ListedScreen[];
      avds: string[];
      /** The simulators shut down that could boot. */
      simulators: { udid: string; title: string; model?: string }[];
      unavailable?: string;
      phones?: ListedPhones;
    };
  };
  /**
   * The computer's owner changes its phones: USB on or off (its station's adb then contends with Android Studio's for
   * USB phones), one phone shown or not and whether agents may use it, one over Wi-Fi connected (`host:port`) or let go.
   */
  "devices.chooseScreenPhones": {
    params: {
      workspace: string;
      device: string;
      change:
        | { usb: boolean }
        | { serial: string; shown: boolean; agents?: boolean }
        | { connect: string }
        | { disconnect: string };
    };
    result: ListedPhones & { said?: string };
  };
  /**
   * Starts an Android Virtual Device, or boots an iOS Simulator, on a computer for the person. The id its screen will
   * have, once it has booted: the device listed there under that AVD's or simulator's `name` is the one it started.
   */
  "devices.startScreenDevice": {
    params: { workspace: string; device: string } & (
      | { avd: string }
      | { simulator: string }
    );
    result: { id: string };
  };
  /**
   * One panel's case pictures of an iOS Simulator, turned `turn` quarters clockwise (0..3): the station makes them of what
   * Xcode has on its Mac, and they go only to those who may see the screen.
   */
  "devices.screenDeviceChrome": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      panel: number;
      turn: number;
    };
    result: ScreenChromePictures;
  };
  /**
   * A device's running app's logs, for as long as the call runs (`signal` ends it): its station's `simctl … log stream`
   * or `adb -s <serial> logcat`, which runs only while someone reads it. `mode`: the app's (installed apps on a simulator,
   * the foreground app on Android, or `app`, a bundle id or package) or `all` of the device's. Its lines are progress
   * (`ScreenLogEvent`). Fails `unsupported` where the computer's station has no app logs (one from before, or a computer's
   * own screen), and `screen_ended` with why it ended.
   */
  "devices.openScreenLogs": {
    params: {
      workspace: string;
      device: string;
      screen: ScreenDeviceId;
      instance: string;
      mode?: "app" | "all";
      app?: string;
    };
    result: null;
  };
  /**
   * The newest `lines` (at most 500; default 100) of a device's app log this app has kept, oldest first, as they stand at
   * this call: what an agent is sent with the screen. Of the filter (`mode`, `app`) named, else of the one read last,
   * which may be All. Kept after the pane closes, so they can be old. None where nothing was read or kept since
   * `devices.clearScreenLogTail`.
   */
  "devices.screenLogTail": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      lines?: number;
      mode?: "app" | "all";
      app?: string;
    };
    result: { lines: ScreenLogLine[] };
  };
  /** The person cleared the logs pane: what is kept of the device's app log, for every filter, goes (it is not sent). */
  "devices.clearScreenLogTail": {
    params: { workspace: string; device: string; screen: string };
    result: null;
  };
  /**
   * What debugs an app on a device, each only while this client has a view of it in Control (else `forbidden`): how it
   * stands (`state`: light or dark, whether it records), the running app started again, light or dark set, a recording
   * begun (`panel`: a foldable's). Fails with the station's words.
   */
  "devices.screenDebug": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      instance: string;
      action: "state" | "restart" | "appearance" | "record";
      value?: "light" | "dark";
      panel?: "inner" | "cover";
    };
    result: ScreenDebugAnswer;
  };
  /** The device's screen as a PNG, in its own pixels, saved into Downloads as `name` (null: not saved) and its bytes. */
  "devices.saveScreenPicture": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      instance: string;
      name: string;
    };
    result: {
      png: Uint8Array;
      saved: { downloadRef: string; fileName: string } | null;
    };
  };
  /** Ends the device's recording and saves its movie into Downloads as `name`, written as it comes. */
  "devices.saveScreenRecording": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      instance: string;
      name: string;
    };
    result: { downloadRef: string; fileName: string } | null;
  };
  /** Puts the app in the file (`name`, of the types the device lists) on the device and starts it where it can. */
  "devices.installScreenApp": {
    params: {
      workspace: string;
      device: string;
      screen: string;
      instance: string;
      name: string;
      bytes: Uint8Array;
    };
    result: ScreenDebugAnswer;
  };
  /** Closes a device for good, at the person's word: the running one it names, and no other in its place. */
  "devices.closeScreenDevice": {
    params: { workspace: string; device: string; screen: string; instance: string };
    result: null;
  };
  /**
   * What a view's page says: the last frame it showed, that its decoder needs a key frame, one input event, or Watch
   * (`control: false`) or Control on the open view. The station answers a switch with a `state` of `control` (and
   * `refused` when it does not let Control); the picture goes on as it was.
   */
  "devices.sendToScreenView": {
    params: {
      view: number;
      ack?: number;
      /**
       * With `ack`, where the view's state said `timing`: ms from the page having that frame to its decoder taking it,
       * giving it out, it handed to what shows it, and the `ack`; one not known left out.
       */
      timing?: { decodeIn?: number; decodeOut?: number; shown?: number; ack?: number };
      keyframe?: boolean;
      input?: Record<string, unknown>;
      control?: boolean;
      /**
       * Set the screen's clipboard (a type its `open` named), and with `paste` paste it where its focus is: only a view
       * that drives it, the station checks. Text at most 1 MB, a PNG 8 MB.
       */
      clipboard?: ScreenClip;
      paste?: boolean;
      /**
       * Move the device to one of its `postures`: the core turns its picture straight to the posture's way up, then
       * sweeps its hinge to the posture's opening. Nothing for a screen without postures.
       */
      posture?: ScreenPostureId;
      /** The view's sound off (muted: the computer sends none) or on again; on as a view that asked `audio` opens. */
      sound?: boolean;
    };
    result: null;
  };
  "devices.rename": {
    params: { workspace: string; device: string; name: string };
    result: null;
  };
  "devices.remove": { params: { workspace: string; device: string }; result: null };
  /** One computer read now; null while the workspace has none by that id. */
  "devices.get": {
    params: { workspace: string; device: string };
    result: Device | null;
  };
  /** A Comma device found nearby (`reporter`: this installation): whether the server offers, or offered, it. */
  "devices.reportNearby": {
    params: {
      workspace: string;
      reporter: string;
      request: string;
      device: {
        name: string;
        model: string;
        state: string;
        shortId: string;
        rssi: number;
      };
    };
    result: boolean;
  };
  "devices.setupOffer": {
    params: { workspace: string; offer: string };
    result: ChatDeviceSetupOffer;
  };
  "devices.actOnSetupOffer": {
    params: {
      workspace: string;
      offer: string;
      action: "started" | "dismiss";
      device?: string;
    };
    result: ChatDeviceSetupOffer;
  };
  "voice.refresh": { params: Record<string, never>; result: null };
  /** Sends the SMS code that proves a caller number. */
  "voice.startVerification": {
    params: { workspace: string; e164: string; line?: string };
    result: null;
  };
  "voice.checkCode": {
    params: { workspace: string; e164: string; code: string; line?: string };
    result: null;
  };
  /** Sets a number's PIN; empty removes it. */
  "voice.setPin": {
    params: { workspace: string; e164: string; pin: string };
    result: null;
  };
  "voice.removeNumber": { params: { workspace: string; e164: string }; result: null };
  /** A new voice key (until `expiresAt`, epoch seconds, when given): its plaintext is in this answer only. */
  "voice.createKey": {
    params: { workspace: string; name: string; expiresAt?: number };
    result: VoiceKeyCreated;
  };
  "voice.updateKey": {
    params: {
      workspace: string;
      key: string;
      name?: string;
      status?: "active" | "disabled";
    };
    result: null;
  };
  "voice.deleteKey": { params: { workspace: string; key: string }; result: null };
  /** Changes the call voice and/or Router calls; an absent field keeps its value. */
  "voice.setPreferences": {
    params: { workspace: string; voice?: VoiceChoice | null; routerCalls?: boolean };
    result: null;
  };
  /** A short sample of `voice` (null: the platform's) speaking `language` (a BCP 47 tag). */
  "voice.preview": {
    params: { workspace: string; voice: VoiceChoice | null; language?: string };
    result: VoicePreview;
  };
  /**
   * Calls the Router of `workspace` from this app (the desktop's): answers with the call's number once it is dialled.
   * With `initialMode` `cua` the call asks for `cua` mode (on `deviceId`, when given) as soon as Salix answers, and is
   * text only: its requests come as text (`voiceCall.sendCommand`), and no microphone or speaker is used.
   */
  "voiceCall.start": {
    params: {
      workspace: string;
      initialMode?: VoiceCallMode;
      deviceId?: string | null;
    };
    result: { generation: number };
  };
  /** Asks Salix to take the call in `mode` (`call.mode`); the topic changes when Salix says it did. */
  "voiceCall.setMode": {
    params: { mode: VoiceCallMode; deviceId?: string | null };
    result: null;
  };
  /**
   * Hands `text` (at most 4,096 UTF-8 bytes) to the Router as a request, with no speech (`call.command`): answers once
   * it is sent. Until Salix says the call speaks as the Router it waits (at most 8 do); it fails if the call ends
   * first, does not speak as the Router, is not call `generation` (when given), or is withdrawn by its `id`.
   */
  "voiceCall.sendCommand": {
    params: {
      text: string;
      deviceId?: string | null;
      id?: string;
      generation?: number;
      activeApp?: string;
    };
    result: null;
  };
  /**
   * Takes back a request that still waits (`id` of `voiceCall.sendCommand`; of call `generation`, when given): true if
   * it had not gone.
   */
  "voiceCall.withdrawCommand": {
    params: { id: string; generation?: number };
    result: boolean;
  };
  /**
   * Tells Salix that the Task `taskId` of delegation `delegationId` (each at most 256 UTF-8 bytes; of call
   * `generation`, when given) was cancelled (`call.task_cancelled`), so the delegation frees its place among the call's
   * requests. Sent while connected, and again on a resume until Salix says the delegation ended; with no call, or for
   * another call, it does nothing.
   */
  "voiceCall.taskCancelled": {
    params: { delegationId: string; taskId: string; generation?: number };
    result: null;
  };
  /** Hangs up the call, if any (with `generation`, only that call). */
  "voiceCall.end": {
    params: { generation?: number; textOnly?: boolean; workspace?: string };
    result: null;
  };
  /** Acknowledges `voiceCall.lastEnd` once the UI has presented it so remounts or other windows do not re-toast. */
  "voiceCall.dismissEnd": { params: { id: number }; result: null };
  /** Mutes or unmutes this side of the call. */
  "voiceCall.setMuted": { params: { muted: boolean }; result: null };
  /** The window's latest call audio measures: Salix hears them every 10 s and before a hang-up. */
  "voiceCall.reportAudio": { params: VoiceCallAudioStats; result: null };
  /** Makes the workspace's custom voice from a description and selects it. */
  "voice.createCustomVoice": {
    params: { workspace: string; description: string; name?: string };
    result: null;
  };
  /** Declines an Agent's request; the Agent's waiting call returns that the person declined. */
  "agentRequests.decline": {
    params: { group: string; conversation: string; request: string };
    result: null;
  };
  /** The computer's owner allows or denies an Agent's use of their phone; the Agent's waiting call returns it. */
  "agentRequests.decide": {
    params: { group: string; conversation: string; request: string; approved: boolean };
    result: null;
  };
  /** Records the Task, request, or collaborative Task created from a New task card; the Agent's waiting call returns it. */
  "agentRequests.completeTaskCreate": {
    params: {
      group: string;
      conversation: string;
      request: string;
      kind: "task" | "request" | "together";
      conversationId?: string;
      groupId?: string;
      requestId?: string;
      targetLabel?: string;
      modelLabel?: string;
    };
    result: null;
  };
  /** What the person filled in on a request's card, passed straight to the server and kept nowhere here. */
  "agentRequests.fill": {
    params: {
      group: string;
      conversation: string;
      request: string;
      values:
        | { value: string }
        | { client_id: string; client_secret: string }
        | { fields: Record<string, string> };
    };
    result: null;
  };
  /** This device's position, shared once for a location request, passed straight to the server and kept nowhere here. */
  "agentRequests.shareLocation": {
    params: {
      group: string;
      conversation: string;
      request: string;
      latitude: number;
      longitude: number;
      accuracy?: number;
    };
    result: null;
  };
  /** Turns sharing this device's position with each sent message on or off for a workspace (default: active workspace); off forgets it. */
  "locationSharing.set": {
    params: { enabled: boolean; workspace?: string };
    result: null;
  };
  /**
   * The phone's newest position (`readAt` epoch ms, `accuracy` metres) while sharing is on and the app is in front, or
   * null once it is not. Kept in memory only; ignored while sharing is off.
   */
  "locationSharing.report": {
    params: {
      position: {
        latitude: number;
        longitude: number;
        accuracy?: number | null;
        readAt: number;
      } | null;
    };
    result: null;
  };
  "taskLabels.refresh": { params: { group: string }; result: null };
  "taskLabels.create": {
    params: { group: string; name: string; color?: string; description?: string };
    result: null;
  };
  "taskLabels.update": {
    params: {
      group: string;
      label: string;
      name?: string;
      color?: string;
      description?: string;
    };
    result: null;
  };
  "taskLabels.delete": { params: { group: string; label: string }; result: null };
  /** Replaces a Task's labels with ids from its Group's catalog. */
  "taskLabels.assign": {
    params: { group: string; conversation: string; labels: string[] };
    result: null;
  };
  /** Approves or rejects an Agent's proposal; `autoApprove` also approves later ones without asking. */
  "taskLabels.resolve": {
    params: {
      group: string;
      proposal: string;
      decision: "approve" | "reject";
      autoApprove?: boolean;
    };
    result: null;
  };
  "taskLabels.setPolicy": {
    params: { group: string; policy: TaskLabelApprovalPolicy };
    result: null;
  };
  /** Reads the tailnet status again, and the peers while the node runs. */
  "tailnet.refresh": { params: { workspace: string }; result: null };
  /** Enables or changes the tailnet; the status then has the login link while the node waits. */
  "tailnet.connect": {
    params: { workspace: string } & TailnetSettings;
    result: TailnetStatus;
  };
  /** The node logs out and leaves the tailnet. */
  "tailnet.disconnect": { params: { workspace: string }; result: null };
  "workspaceApiKeys.list": {
    params: { workspace: string };
    result: import("./workspace-api-keys.ts").WorkspaceApiKey[];
  };
  "workspaceApiKeys.create": {
    params: {
      workspace: string;
    } & import("./workspace-api-keys.ts").WorkspaceApiKeyDraft;
    result: import("./workspace-api-keys.ts").CreatedWorkspaceApiKey;
  };
  "workspaceApiKeys.delete": {
    params: { workspace: string; keyId: string };
    result: { deleted: true };
  };
  "routerKeys.refresh": { params: Record<string, never>; result: null };
  /** A new key: its plaintext is in this answer only. */
  "routerKeys.create": {
    params: { workspace: string; name: string };
    result: RouterKeyCreated;
  };
  "routerKeys.rename": {
    params: { workspace: string; key: string; name: string };
    result: null;
  };
  "routerKeys.setStatus": {
    params: { workspace: string; key: string; status: "active" | "disabled" };
    result: null;
  };
  "routerKeys.delete": { params: { workspace: string; key: string }; result: null };
  "taskRequests.refresh": { params: Record<string, never>; result: null };
  "taskRequests.moreIncoming": { params: { workspace: string }; result: null };
  "taskRequests.getIncoming": {
    params: { workspace: string; request: string };
    result: TaskRequestIncoming;
  };
  /** A new invite link for the workspace; it works once, for seven days. */
  "taskRequests.createInvite": {
    params: { workspace: string; mode: TaskRequestMode };
    result: { inviteUrl: string };
  };
  "taskRequests.setMode": {
    params: { workspace: string; grant: string; mode: TaskRequestMode };
    result: null;
  };
  /** How the workspace takes its owner's own requests, sent from a linked chat account. */
  "taskRequests.setOwnMode": {
    params: { workspace: string; mode: TaskRequestMode };
    result: null;
  };
  /** Revokes a grant or an open invite; its waiting requests are declined. */
  "taskRequests.revokeGrant": {
    params: { workspace: string; grant: string };
    result: null;
  };
  /** The owner of a Team Workspace blocks a colleague (by user id) from sending requests to it, or unblocks them. */
  "taskRequests.block": {
    params: { workspace: string; user: string };
    result: null;
  };
  "taskRequests.unblock": {
    params: { workspace: string; user: string };
    result: null;
  };
  /**
   * Accepts a request and creates its Task in the workspace, with the owner's `title` when given.
   */
  "taskRequests.accept": {
    params: {
      workspace: string;
      request: string;
      title?: string;
      /** The owner's edit of the request's words. */
      content?: string;
      /** Where the Task runs and on what; without it, the workspace's defaults. */
      run?: TaskRequestRun;
    };
    result: { task: { group_id: string | null; id: string } | null };
  };
  "taskRequests.cftReply": {
    params: { workspace: string; request: string } & (
      | { action: "publish"; content?: string }
      | { action: "suppress" | "confirm" }
    );
    result: null;
  };
  "taskRequests.decline": {
    params: { workspace: string; request: string; reason?: string };
    result: null;
  };
  /**
   * Whose invite a link (or its token) is, before the person accepts it; `own` when it is the person's own. With
   * `workspace`, `back` is what accepting there gives the inviter: that workspace and the mode their requests run in,
   * or null when they could not send back.
   */
  "taskRequests.invitePreview": {
    params: { invite: string; workspace?: string };
    result: {
      workspace: { id: string; name: string | null; owner: TaskRequestPerson | null };
      own: boolean;
      back: {
        workspace: { id: string; name: string | null };
        mode: "review" | "auto_accept";
      } | null;
      expiresAt: number | null;
    };
  };
  /**
   * Accepts an invite link (or its token) as the signed-in person. With `workspace`, one they own, the inviter may
   * send requests back to it (`reciprocal`), as `taskRequests.invitePreview` says.
   */
  "taskRequests.acceptInvite": {
    params: { invite: string; workspace?: string };
    result: { reciprocal: boolean };
  };
  /** Sends a request through a grant; `key` makes a retry answer the first send. */
  /** `workspace`: the sender's own one it was written in, whose Router hears how it went. */
  "taskRequests.send": {
    params: {
      grant: string;
      content: string;
      title?: string;
      key: string;
      workspace?: string;
    };
    result: { status: TaskRequestStatus };
  };
  "taskRequests.startCftLink": {
    params: { challenge: string };
    result: { request: string };
  };
  "taskRequests.completeCftLink": {
    params: { grant: string; verifier: string };
    result: { link: CftPersonalLink };
  };
  "taskRequests.unlinkCft": {
    params: { org: string };
    result: null;
  };
  "taskRequests.sendSwarm": {
    params: {
      workspace: string;
      org: string;
      swarm: string;
      title: string;
      content: string;
      key: string;
    };
    result: { id: string };
  };
  "taskRequests.swarmDetail": {
    params: { workspace: string; request: string };
    result: SentSwarmRequest;
  };
  "taskRequests.moreSwarmSent": {
    params: { workspace: string; before: string };
    result: { data: SentSwarmRequest[]; next_cursor: string | null };
  };
  "taskRequests.withdraw": {
    params: { request: string; workspace?: string };
    result: null;
  };
  /** Updates the sender's own lifecycle state on a sent request (complete, cancel, archive, unarchive). */
  "taskRequests.updateSent": {
    params: {
      request: string;
      action: TaskRequestSentAction;
      workspace?: string;
    };
    result: TaskRequestSent;
  };
  /** Archives an ended non-task incoming request from the recipient's lists. */
  "taskRequests.archiveIncoming": {
    params: { workspace: string; request: string };
    result: null;
  };
  /** Hides a decided sent request from the sender's lists on the server; leaves the recipient's Task untouched. */
  "taskRequests.hide": {
    params: { request: string; workspace?: string };
    result: null;
  };
  "collaborations.refresh": { params: Record<string, never>; result: null };
  /** Join a Collaborative Task one is invited to, decline the invite, or leave the Task. */
  "collaborations.answer": {
    params: { id: string; answer: "accept" | "decline" | "leave" };
    result: null;
  };
  /** Reads the people of a hosted Task (`taskMembers`) again. */
  "taskMembers.refresh": { params: { task: string }; result: null };
  /** The host takes a member, or an invite not yet answered, out of their Collaborative Task. */
  "collaborations.remove": {
    params: { workspace: string; task: string; person: string };
    result: null;
  };
  /**
   * The host adds people of People (their user ids, at most 20) to a Task together that takes people after it starts
   * (`membership.open`); each is invited, and whoever joins reads the whole Task. All or none: refused with
   * `members_fixed`, `task_closed` or `member_limit_reached` (its `limit` in the error's `detail`).
   */
  "collaborations.add": {
    params: { workspace: string; task: string; people: string[] };
    result: null;
  };
  /**
   * Whether the account may import Feishu or Lark document snapshots into Task `task` of Group `group`: a Team
   * Workspace's Task together it hosts or is an active member of. Null for any other Task.
   */
  "collaborations.docImportAccess": {
    params: { group: string; task: string };
    result: TaskDocImportAccess | null;
  };
  /**
   * Imports a read-only snapshot of the Feishu or Lark document at `url` into a Team Task together, read with the
   * account's own Feishu or Lark sign-in of its Team Workspace; importing the same document again refreshes it. Every
   * active member of the Task can read it. Refused with the server's code: `feishu_not_connected`,
   * `lark_not_connected` (or `…_reauthorization_required`), `doc_scope_missing` (`scope` in `detail`, a string or
   * null), `doc_access_denied`, `doc_not_found`, `unsupported_doc_type`, `doc_too_large`, `invalid_doc_url`,
   * `task_closed` or `doc_fetch_failed`.
   */
  "collaborations.importDocSnapshot": {
    params: { group: string; task: string; url: string };
    result: { path: string; title: string | null };
  };
  /** Removes a snapshot (`TaskDocSnapshot.slug`): its importer or the host may, a closed Task's too. */
  "collaborations.deleteDocSnapshot": {
    params: { group: string; task: string; slug: string };
    result: null;
  };
  /** The host emails a seat given by email a fresh link; it counts toward the host's invite emails of the day. */
  "collaborations.resend": {
    params: { workspace: string; task: string; member: string };
    result: null;
  };
  /**
   * Imports a read-only snapshot of GitHub repository `owner/repo` at `ref` into a Team Workspace's Task together, with
   * the GitHub connection of the person's own Team Workspace (again: replaces it). Refused with `github_not_connected`
   * or `github_reauthorization_required` (409), `repository_too_large` (413), `repository_not_found` (422).
   */
  "collaborations.importRepoSnapshot": {
    params: { group: string; task: string; owner: string; repo: string; ref: string };
    result: null;
  };
  /** Removes a repository snapshot (`slug`) from a Task together: its importer or the host. */
  "collaborations.deleteRepoSnapshot": {
    params: { group: string; task: string; slug: string };
    result: null;
  };
  /**
   * The server's diff of a sandbox's change (`changes`) against repository snapshot `slug` at `baseSha`. Refused with
   * `base_sha_mismatch` or `snapshot_changed` (409), `invalid_changes`, `no_changes`, `changes_not_found` or
   * `workflow_files_not_allowed` (422), `changes_too_large` (413), `task_closed` (409).
   */
  "collaborations.previewRepoSnapshotPr": {
    params: {
      group: string;
      task: string;
      slug: string;
      baseSha: string;
      changes: RepoSnapshotChanges;
    };
    result: RepoSnapshotPrPreview;
  };
  /**
   * Opens a pull request of a previewed change with the person's own GitHub account: one commit on `baseSha` on the
   * new branch `branch`, into the snapshot's ref. Refused as the preview is, and with `proposal_changed`,
   * `branch_exists`, `github_not_connected` or `github_reauthorization_required` (409), `github_write_forbidden`
   * (403), `base_ref_not_branch` or `repository_not_found` (422), `pull_request_failed` (502, with the `branch`
   * already made).
   */
  "collaborations.createRepoSnapshotPr": {
    params: {
      group: string;
      task: string;
      slug: string;
      baseSha: string;
      changes: RepoSnapshotChanges;
      proposalSha256: string;
      branch: string;
      title: string;
      body?: string;
    };
    result: RepoSnapshotPr;
  };
  /**
   * A Task the person hosts with people of People (their user ids): made in the workspace on Comma's built-in model,
   * with its members fixed and each of them invited. Its usage is the workspace's.
   */
  "collaborations.start": {
    params: {
      workspace: string;
      people: string[];
      /** People not yet on Comma, by the address they will sign in with. */
      emails?: string[] | undefined;
      content: string;
      /** Its title; by default the server takes the first line of `content`. */
      title?: string | undefined;
      key: string;
    };
    result: { task: { id: string; group_id: string } };
  };
  /**
   * The Tasks together a Message of Workspace `workspace` can be sent into, the latest first: from a Team Workspace its
   * own; from the person's own Workspace, those of each of their Team Workspaces. None from a guest's Workspace.
   */
  "collaborations.forwardTargets": {
    params: { workspace: string };
    result: { targets: CollaborationForwardTarget[] };
  };
  /**
   * Sends a person's or an Agent's Message of the account's own Router chat or Task (`sourceGroup` /
   * `sourceConversation` / `sourceMessage`) into Task together `task` of `group`, as a Message the account writes
   * there: its words, after `note` (at most 2,000 characters), and the files an Agent attached to it (all, or the
   * `attachments` indexes named; an empty list: none). `key` (at most 128 bytes) makes a retry the same send.
   * Refused with the server's code: `forbidden` (403: not a Team Workspace's Task, or a source of another
   * Organization), `not_found` (404: the account is not in the Task, or may not read the Message), `task_closed`
   * (409), `file_too_large` (413).
   */
  "collaborations.forward": {
    params: {
      group: string;
      task: string;
      sourceGroup: string;
      sourceConversation: string;
      sourceMessage: string;
      note?: string | undefined;
      attachments?: number[] | undefined;
      key: string;
    };
    result: null;
  };
  /** Which chat account a link (or its token) names, before the person confirms it. */
  "taskRequests.linkPreview": {
    params: { link: string };
    result: { provider: string; name: string | null };
  };
  /** Links the chat account a link names to the signed-in person. */
  "taskRequests.acceptLink": { params: { link: string }; result: null };
  "taskRequests.removeLink": { params: { id: string }; result: null };
  /** Reads WeChat again, and finishes an attempt the server holds as prepared. */
  "wechat.refresh": { params: { workspace: string }; result: null };
  /** A new QR code (replacing one under way). */
  "wechat.start": { params: { workspace: string }; result: null };
  /** The pairing code WeChat asked for. */
  "wechat.verify": { params: { workspace: string; code: string }; result: null };
  "wechat.cancel": { params: { workspace: string }; result: null };
  "wechat.disconnect": { params: { workspace: string }; result: null };
  "signal.refresh": { params: { workspace: string }; result: null };
  /** A one-time code to send from a Signal chat: answered to the caller only. */
  "signal.newCode": { params: { workspace: string }; result: SignalCode | null };
  "signal.cancelCode": { params: { workspace: string; claim: string }; result: null };
  "signal.disconnect": { params: { workspace: string; binding: string }; result: null };
  /** The workspace's own number; empty uses the platform's. */
  "signal.setNumber": { params: { workspace: string; number: string }; result: null };
  "imessage.refresh": { params: { workspace: string }; result: null };
  /** Starts a Photon attempt for a phone number (E.164) or Apple Account email; refusals keep the server's code. */
  "imessage.start": { params: { workspace: string; handle?: string }; result: null };
  /** Cancels the attempt under way. */
  "imessage.cancel": { params: { workspace: string }; result: null };
  "imessage.disconnect": { params: { workspace: string }; result: null };
  "line.refresh": { params: { workspace: string }; result: null };
  /** Starts an attempt; the UI opens its `message_url`. */
  "line.start": { params: { workspace: string }; result: null };
  /** Cancels the attempt under way. */
  "line.cancel": { params: { workspace: string }; result: null };
  "line.disconnect": { params: { workspace: string }; result: null };
  /** Reads the workspace's Linear link again. */
  "linear.refresh": { params: { workspace: string }; result: null };
  /** Starts the Linear connect; the UI opens `authorizationUrl`, and the core follows the connect from there. */
  "linear.connect": {
    params: { workspace: string; environment: string };
    result: { authorizationUrl: string };
  };
  /** Stops following the connect under way; `closed` when its window was closed (shown as a failure). */
  "linear.cancel": { params: { workspace: string; closed?: boolean }; result: null };
  /** `member` (default) removes this workspace's link; `organization` removes Comma from the organization (installer only). */
  "linear.disconnect": {
    params: { workspace: string; scope?: "member" | "organization" };
    result: null;
  };
  /** Chooses what happens to the issue when the Task completes; the Task runs where and on what the workspace's defaults say. */
  "linear.updateSettings": {
    params: {
      workspace: string;
      completion_state_policy?: "unchanged" | "in_review" | "done";
    };
    result: null;
  };
  /**
   * Reads Model & API again now: everything (a page whose read is still running waits for that read), or with `only`
   * the profiles.
   */
  "models.refresh": { params: { only?: "profiles" }; result: null };
  /** Reads the Router's settings alone. Catalog and profile availability do not gate this read. */
  "router.refresh": { params: { workspace: string }; result: SettingsAgent };
  /** Reads the next page of profiles. */
  "models.moreProfiles": { params: { workspace: string }; result: null };
  /**
   * Reads the profiles of a workspace whose page shows again, page by page (a bounded number), until `profile`, or
   * with none the first plan of `source` whose sign-in lapsed: that profile as read now, else null.
   */
  "models.findProfile": {
    params: {
      workspace: string;
      profile?: string | undefined;
      source?: string | undefined;
    };
    result: ShownProfile | null;
  };
  /**
   * Changes a profile. A profile's changes go out one at a time, each with the version the last one answered; one
   * refused as a conflict reads the profiles again.
   */
  "models.updateProfile": {
    params: {
      workspace: string;
      profile: string;
      disabled?: boolean;
      /** A ChatGPT plan: go on with its credits once a window is used up. */
      use_credits?: boolean;
      name?: string;
      api_key?: string;
    };
    result: null;
  };
  /**
   * Turns models on or off for a profile, keeping its other choices: shown at once, saved in order; a failed save
   * reads the profiles again.
   */
  "models.offer": {
    params: { workspace: string; profile: string; models: string[]; on: boolean };
    result: null;
  };
  /** Reads a plan's quota again (an API key: the profiles). */
  "models.refreshQuota": {
    params: { workspace: string; profile: string };
    result: null;
  };
  "models.deleteProfile": {
    params: { workspace: string; profile: string };
    result: null;
  };
  /**
   * Spends a quota reset (Codex, or Claude of the chosen `kind`; none: any). Its request id is kept on the device before
   * it is sent and reused until the provider's outcome is known, so it redeems one credit at most. A 409 reads the
   * profiles again.
   */
  "models.resetQuota": {
    params: { workspace: string; profile: string; kind?: QuotaResetKind };
    result: QuotaReset;
  };
  /**
   * Adds an API-key profile. With `discover`, the endpoint's models are listed first and the profile serves them
   * (`no_models` when it lists none). Named `name`, else for the endpoint's host.
   */
  "models.createProfile": {
    params: {
      workspace: string;
      source: string;
      name?: string;
      api_key?: string;
      base_url?: string;
      protocol?: ModelProtocol;
      discover?: boolean;
    };
    result: ModelProfile;
  };
  /** Sets an Agent's model: shown at once, saved in order per Agent; a failure reads the Agents again. */
  "models.setAgentModel": {
    params: { workspace: string; agent: string; selection: AgentSelection };
    result: null;
  };
  /**
   * Sets the model a workspace's Tasks run when they name none: shown at once, saved in order per workspace; a failure
   * reads the Agents again.
   */
  "models.setTaskModel": {
    params: { workspace: string; selection: TaskModelSelection };
    result: null;
  };
  /**
   * Sets where a workspace's Tasks run when the Router names no place: shown at once, saved in order per workspace; a
   * failure (such as the Cloud VM switched off or retired, or a computer not in the workspace) reads the Agents again.
   */
  "models.setTaskPlace": {
    params: { workspace: string; place: TaskPlace };
    result: null;
  };
  /** Sets how a workspace's Router writes to people; a failure reads the Router again. */
  "models.setReplyStyle": {
    params: { workspace: string; style: ReplyStyle };
    result: null;
  };
  /** Renames an Agent; without `agent`, the workspace's Router. */
  "models.renameAgent": {
    params: { workspace: string; agent?: string; name: string };
    result: null;
  };
  /**
   * Starts a subscription's sign-in in the browser: a device code, or a page that hands back a code. `account` and
   * `version` name a profile it renews instead of adding another.
   */
  "models.signIn.begin": {
    params: { workspace: string; provider: string; account?: string; version?: string };
    result: SubscriptionSignIn;
  };
  /**
   * Waits for a device-code sign-in to finish, asking at the interval the server says until it expires
   * (`authorization_expired`); the profiles are read again. Cancelled with the call.
   */
  "models.signIn.wait": {
    params: { workspace: string; attempt: string };
    result: ModelProfile;
  };
  /** Finishes a sign-in with the code (or the whole address) the page handed back; the profiles are read again. */
  "models.signIn.complete": {
    params: { workspace: string; attempt: string; code: string };
    result: ModelProfile;
  };
  /**
   * Signs a Codex or Claude subscription in through the browser, which comes back to the desktop app's loopback
   * listener; the profiles are read again. One at a time (a newer call replaces an earlier one); cancelled with the
   * call. Fails `authorization_port_in_use`, `authorization_denied`, `authorization_expired` (15 minutes, or the
   * session ended) or `authorization_failed`.
   */
  "models.signIn.loopback": {
    params: {
      workspace: string;
      provider: "codex" | "claude";
      account?: string;
      version?: string;
    };
    result: ModelProfile;
  };
  /**
   * Connects TokenDance through the browser (the desktop app): its key, kept by the core, is saved as profile `name`
   * serving every chat model TokenDance lists. One at a time (a newer call replaces an earlier one); cancelled with the
   * call. Fails as `models.signIn.loopback` does, `invalid_model_configuration` (no chat model) or `model_save_failed`.
   */
  "models.tokenDance.connect": {
    params: { workspace: string; name: string };
    result: ModelProfile;
  };
  /**
   * Registers a local file's route for this device's Connector run (Main's picker, AirDrop, the meeting recorder).
   * Fails `local_file_unavailable`, its `detail` a `LocalFileRegistrationFailure`: `rejected` (no route was made) or
   * `ambiguous` (the server may hold it). `intakeId`: the chat intake it is for, which must stay the draft's.
   */
  "localFiles.register": {
    params: {
      workspace: string;
      localFileRef: string;
      connectorRunId: string;
      deviceId: string;
      intakeId?: string;
    };
    result: null;
  };
  /**
   * A meeting recording's transcript (Main, with the saved audio). At most two at once; fails `transcription_failed`
   * with why (the message Main writes beside the audio) and its `detail.kind` (`TranscriptionFailureKind`).
   * `dictation`: Quick Chat's words as plain text, within 10 s.
   */
  "recordings.transcribe": {
    params: { audio: Uint8Array; purpose?: "dictation" };
    result: RecordingTranscript;
  };
  /**
   * Reads a page of a session history: its first 3 records (`preview`, once), its latest 50 (`latest`), or the 50
   * before what is shown (`older`). Answers once the history shows the page, or (its `status` and `error`) why not.
   */
  /** Replaces the view’s draft. */
  "chatView.setDraft": {
    params: ChatViewTarget & { draft: string };
    result: ChatCommandReceipt;
  };
  /** As `chat.prefillDraft`, for the view. */
  "chatView.prefillDraft": {
    params: ChatViewTarget & { draft: string };
    result: ChatCommandReceipt;
  };
  /**
   * Sends `text` (with the draft's attachments, unless `consumeDraft: false`). The draft is reserved at once: edits the
   * window makes after this call are not this message's. Reports `{ accepted: true }` once the message is pending, then
   * answers once its server has it; fails, its draft kept, when an attachment did not upload or was not picked.
   */
  "chatView.send": {
    params: ChatViewTarget & {
      text: string;
      consumeDraft?: false;
      /** The request id the message is sent under; the core makes one when the window names none. */
      clientRequestId?: string;
      replyToMessageId?: string;
      skills?: { location: string }[];
      /** Text sent as attachments, such as Routine items, each with the app it came from, after the text's quotes. */
      attachedTexts?: { source?: string; text: string }[];
      /** Files that go with this message alone, apart from the draft, such as an inspected element's screenshot. */
      files?: { name: string; size: number; bytes: Uint8Array }[];
    };
    result: ChatCommandReceipt;
  };
  "chatView.retry": {
    params: ChatViewTarget & { clientRequestId: string };
    result: ChatCommandReceipt;
  };
  "chatView.discard": {
    params: ChatViewTarget & { clientRequestId: string };
    result: ChatCommandReceipt;
  };
  "chatView.refresh": { params: ChatViewTarget; result: ChatCommandReceipt };
  /**
   * Reads the page of history before the oldest message the view holds (`state.history.hasOlder`); the messages come
   * with the next value. One page at a time.
   */
  "chatView.older": { params: ChatViewTarget; result: ChatCommandReceipt };
  /**
   * Reads a Task's history before the messages the view holds, for its Activity (`state.taskActivity`) alone; the
   * Activity comes with the next values. Nothing when the view holds the Task's first message.
   */
  "chatView.readTaskActivity": { params: ChatViewTarget; result: ChatCommandReceipt };
  "chatView.clearPresentation": { params: ChatViewTarget; result: ChatCommandReceipt };
  "chatView.acceptTaskReview": {
    params: ChatViewTarget & { reviewVersion: number };
    result: ChatCommandReceipt;
  };
  "chatView.setTaskStatus": {
    params: ChatViewTarget & {
      status: "completed" | "cancelled";
      expectedUpdatedAt: number;
    };
    result: ChatCommandReceipt;
  };
  /**
   * Runs the Task on another model, perhaps in another place (`taskRunChoices` lists them). Refused with why: the
   * place or model is not usable, or its computer did not take the Task (`CommaApiError` 422 `task_run_refused`,
   * whose body's `reason` clients word and `message` says otherwise). Where it runs comes with the next values.
   */
  "chatView.setTaskRun": {
    params: ChatViewTarget & { run: ChatTaskRunChoice };
    result: ChatCommandReceipt;
  };
  /**
   * Adds files to the draft: each shows (uploading) in the value with the receipt's revision. With
   * `questionMessageId` they go to that question card's other answer instead (`questionAttachments`), apart from
   * the draft.
   */
  "chatView.attach": {
    params: ChatViewTarget & {
      files: { name: string; size: number; bytes: Uint8Array }[];
      questionMessageId?: string;
    };
    result: ChatCommandReceipt;
  };
  /**
   * Puts what a screen shows into the draft: `picture`, the frame the window showed (made to fit what the server reads
   * back as an image, so a PNG, a JPEG or a WebP, as `pictureType` says and its bytes must agree), as an image named
   * `screen-<HHMMSS>.<png|jpg|webp>` (`screen-<HHMMSS>-marked.…` when `marked`: the person drew boxes on it), and a line that names the screen by its link (`comma:screen/<device>/<screen>`,
   * labelled with `name` and the time it was put into the draft), unless the draft names it already. `files` go with
   * them, such as the app's recent logs. With `message` (what the person wrote beside the screen) nothing goes into the
   * draft: the message is sent at once, the line under it, with the picture and `files` as its own files, and `accepted`
   * is reported as `chatView.send` does. Fails when the chat cannot load or the picture is not of its type.
   */
  "chatView.attachScreen": {
    params: ChatViewTarget & {
      device: string;
      screen: string;
      name?: string;
      picture: Uint8Array;
      pictureType: "image/png" | "image/jpeg" | "image/webp";
      marked?: boolean;
      message?: string;
      files?: { name: string; size: number; bytes: Uint8Array }[];
    };
    result: ChatCommandReceipt;
  };
  /**
   * Adds files a pick left with the host (`localFileRef`) to the draft, of any size the server takes: a host that
   * `uploadsLocalFiles` uploads each from where it is as it is read, and the draft row's id is its ref.
   */
  "chatView.attachLocalFiles": {
    params: ChatViewTarget & {
      files: { localFileRef: string; mediaType: string; name: string; size: number }[];
    };
    result: ChatCommandReceipt;
  };
  /**
   * Adds attachments of messages in the Group to the draft, of any size: the server stores each as a composer file by
   * reference to its blob (`storeConversationFile`), so no bytes pass through the client.
   */
  "chatView.attachConversationFiles": {
    params: ChatViewTarget & {
      files: {
        conversationId: string;
        messageId: string;
        index: number;
        name: string;
        size: number;
      }[];
    };
    result: ChatCommandReceipt;
  };
  /** Removes an attachment from the draft, or from question card `questionMessageId`. */
  "chatView.removeAttachment": {
    params: ChatViewTarget & { attachmentId: string; questionMessageId?: string };
    result: ChatCommandReceipt;
  };
  /**
   * Uploads a failed attachment of the draft (or of question card `questionMessageId`) again; a failed pick's row
   * picks again (Electron's file dialog).
   */
  "chatView.retryAttachment": {
    params: ChatViewTarget & { attachmentId: string; questionMessageId?: string };
    result: ChatCommandReceipt;
  };
  /** Electron's file dialog, for what the draft has room for; false when it has none. */
  "chatView.pickAttachments": { params: ChatViewTarget; result: boolean };
  /**
   * Answers the question card `questionMessageId` asks: one message, in the person's words, that replies to the
   * question and says what was picked. Picks and the other answer can combine; the other answer is `other` (`""`
   * for images alone) with the images added to the card, which go only with it. `skipped` sends a skip instead. The
   * card shows the answer as being sent at once. An answer another device gave first wins: this one fails and the
   * card shows that answer.
   */
  "chatView.answerQuestion": {
    params: ChatViewTarget & {
      questionMessageId: string;
      choiceIds: string[];
      other?: string;
      skipped?: boolean;
    };
    result: ChatCommandReceipt;
  };
  "chat.retain": { params: ChatRetainInput; result: ChatCommandReceipt };
  "chat.release": { params: ChatReleaseInput; result: ChatCommandReceipt };
  "chat.attach": { params: ChatLeasedAttachInput; result: ChatCommandReceipt };
  "chat.attachLocalFiles": {
    params: ChatLeasedAttachLocalFilesInput;
    result: ChatCommandReceipt;
  };
  /** Adds files the message names by their path on this computer: nothing of them uploads (Main's picks and drops). */
  "chat.attachLocalPaths": {
    params: ChatLeasedAttachLocalPathsInput;
    result: ChatCommandReceipt;
  };
  /** The account's default workspace and its chat, or `workspaceId`'s; the chat is made when there is none yet. */
  "chat.resolveWorkspaceChat": {
    params: { workspaceId?: string };
    result: ChatWorkspaceResolution;
  };
  /** Resolves again a `workspaceChat` not found: failed, hidden or refused (the one of `workspace`, or the default one). */
  "workspaceChat.retry": { params: { workspace?: string }; result: null };
  "chat.listSkills": { params: ChatWorkspaceSkillsInput; result: ChatSkill[] };
  /**
   * A conversation read ahead of its opening: its canonical fields (`messages` empty) and its last 24 messages, as a
   * window shows them; read once for each call. Null when those messages are all private delivery records.
   */
  "chat.prepare": {
    params: {
      session?: { sessionId: string; audience: string };
      groupId: string;
      conversationId: string;
    };
    result: { conversation: CommaConversation; messages: ChatMessage[] } | null;
  };
  /**
   * Local-only snapshots for up to 6 conversations already kept on this device: no network request, returns only
   * canonical kept entries with visible transcript messages. `chat.prepare` and live channels still reconcile with
   * the server.
   */
  "chat.peekKept": {
    params: {
      session?: { sessionId: string; audience: string };
      targets: { groupId: string; conversationId: string }[];
    };
    result: { conversation: CommaConversation; messages: ChatMessage[] }[];
  };
  /**
   * The messages around `messageId` (it among them), as a window shows them; read once for each call. A reply that
   * quotes a message the transcript has not loaded reads them.
   */
  "chat.messageContext": {
    params: {
      groupId: string;
      conversationId: string;
      messageId: string;
      conversationKind: CommaConversationKind;
    };
    result: ChatMessage[];
  };
  /**
   * A receipt that the person used a proactive message in Home (`ChatMessage.proactiveReceiptEligible`): they copied
   * its code or opened its link. It carries neither. Answers null whether or not the server took it.
   */
  "chat.recordProactiveInteraction": {
    params: {
      groupId: string;
      conversationId: string;
      messageId: string;
      action: "copied" | "link_opened";
    };
    result: null;
  };
  /** A workspace image's preview, drawn by the host from the server's verified bytes. */
  "chat.readGroupImage": { params: ChatReadGroupImageInput; result: Uint8Array };
  /**
   * A chat file's bytes, for the account's session, up to 10 MB (a larger one plays from `fileStream`); a larger one
   * fails `too_large` without arriving whole. Fails as the server refused it (its code and status), `network` or
   * `timeout`.
   */
  "files.read": { params: FileSource; result: FileBytes };
  /**
   * Up to `length` bytes of a chat file from `offset` (at most 10 MB a call), for a reader that shows part of a file
   * of any size (a text's head, a PDF's pages), with the whole file's size. Fails as `files.read` does.
   */
  "files.readRange": {
    params: { source: FileSource; offset: number; length: number };
    result: FileRange;
  };
  /**
   * A URL a browser downloads a message's attachment from itself, at any size: its media URL, which names the session
   * and expires within hours. Web only: `unsupported` on the desktop (which saves through `files.save`) and for other
   * sources; fails as the server refused it.
   */
  "files.link": { params: FileSource; result: { url: string } };
  /**
   * Saves a chat file into the Downloads folder as `name`, written as it arrives, so a file of any size saves: the saved
   * file's opaque handle and the name it took, or null when it could not be written. Desktop only (`unsupported`
   * elsewhere); fails as the server refused the file (its code and status).
   */
  "files.save": {
    params: { source: FileSource; name: string };
    result: { downloadRef: string; fileName: string } | null;
  };
  /**
   * Downloads a file to the device unless it is there or on its way (`download` says how it goes), named `name`; with
   * `expect`, only a file of that size and SHA-256 is kept.
   */
  "downloads.start": {
    params: {
      source: FileSource;
      name?: string;
      expect?: { size: number; sha256: string };
    };
    /** The `asked` count from which `download` says what came of this call. */
    result: { asked: number };
  };
  /** Stops a download under way; what arrived of it is not kept. */
  "downloads.cancel": { params: { source: FileSource }; result: { asked: number } };
  /** A reply sent with no view of the conversation (Electron Main's notification banner). */
  "chat.sendDetached": {
    params: ChatTarget & { text: string; replyToMessageId?: string };
    result: null;
  };
  /**
   * Puts a file in the workspace's Router chat for a cloud or coding Task to carry (`chat.startTask`, `coding.start`),
   * checked as the composer's attachments are: its workspace file.
   */
  "chat.uploadTaskFile": {
    params: { workspaceId: string; name: string; bytes: Uint8Array };
    result: { name: string; path: string; size: number };
  };
  /**
   * A Task in Comma's cloud with `model`, or the Workspace's Task model without one, its first message `text`, owned
   * by the person. The message names the files `uploads` (`chat.uploadTaskFile`), and may be them alone. Made once
   * under `key`: made again with it (a call that failed), it is the same Task. Answers the Task as soon as it is made; nothing is posted to Home. A placement/model refusal fails
   * `refused` with why; billing denials fail `billing_unavailable` (402) with `detail.reason`.
   */
  "chat.startTask": {
    params: {
      workspaceId: string;
      key: string;
      /** Null chooses the built-in model explicitly in a Team Workspace. */
      model?: { id: string; name: string; effort?: string } | null;
      /** `station`: the id of one of the workspace's stations to run it on; without it, the workspace's own. */
      stillfail?: {
        deviceId: string;
        station?: string;
        provider?: string;
        model?: string;
      };
      /**
       * A cloud Task's computer: one of the person's own connected computers, where its Worker does the local work
       * (`work_device`). It still runs in Comma's cloud, on `model`. Not with `stillfail`.
       */
      computer?: { deviceId: string };
      text: string;
      uploads?: { name: string; path: string }[];
    };
    result: { groupId: string; conversationId: string };
  };
  /** One page (100) of the repositories the workspace's connected GitHub account reaches, recently pushed first. */
  "coding.repos": {
    params: { workspaceId: string; page?: number };
    result: CodingRepo[];
  };
  /** The first page of repositories this account last read for the workspace, or null: shown while `coding.repos` reads again. */
  "coding.cachedRepos": {
    params: { workspaceId: string };
    result: CodingRepo[] | null;
  };
  /** Reads the repositories ahead of the window; nothing within a minute of a read or 30 seconds of a failure. Never fails. */
  "coding.prefetchRepos": {
    params: { workspaceId: string };
    result: null;
  };
  /** The connected account and one page of its GitHub organizations. */
  "coding.repoOwners": {
    params: { workspaceId: string; page?: number };
    result: {
      owners: {
        login: string;
        kind: "user" | "organization";
        avatarUrl: string | null;
        /** Their avatar, read as a `link-preview-avatar` file; none from an older server, or for a host Comma does not read. */
        avatarRef?: string | null;
      }[];
      hasMore: boolean;
    };
  };
  /** Repositories in one owner, with a server-side name search and explicit pagination. */
  "coding.repoSearch": {
    params: {
      workspaceId: string;
      owner: string;
      kind: "user" | "organization";
      query?: string;
      page?: number;
    };
    result: { repos: CodingRepo[]; hasMore: boolean; limited: boolean };
  };
  /** One page (100) of a repository's branch names. */
  "coding.branches": {
    params: { workspaceId: string; owner: string; name: string; page?: number };
    result: string[];
  };
  /** The first page of branches this account last read for the repository, or null. */
  "coding.cachedBranches": {
    params: { workspaceId: string; owner: string; name: string };
    result: string[] | null;
  };
  /**
   * A coding session: a Task, owned by the person, that runs on a cloud sandbox of its own with `repo` checked out
   * (from `baseRef`, else its default branch) and works on a session branch it pushes. `model` names the runtime
   * (`claude` or `codex`, and optionally its model); without one, Codex. The runtime's own default model runs
   * when it names none. `uploads` (`chat.uploadTaskFile`) go with its first message, which may be them alone, and reach
   * the sandbox's session as its uploads. Made once per `key`.
   */
  "coding.start": {
    params: {
      workspaceId: string;
      key: string;
      text: string;
      uploads?: { name: string; path: string }[];
      /** The repository checked out in the sandbox; none for a plain sandbox Task. */
      repo?: { owner: string; name: string; baseRef?: string };
      model?: { provider: "claude" | "codex"; model?: string; effort?: string };
      /** The subscription the sandbox runs on, lent alone (a profile id of the `models` topic). */
      accountId?: string;
    };
    result: { taskId: string; groupId: string };
  };
  /** Where a coding session stands now: its repository and branch, and its sandbox's state. */
  "coding.session": {
    params: { workspaceId: string; taskId: string };
    result: CodingSession;
  };
  /**
   * The session branch's changes against its base: from its sandbox, or from GitHub once the sandbox is gone. With
   * `commit` (a full sha of the branch's), what that commit changed; with `uncommitted`, what is not committed yet.
   */
  "coding.changes": {
    params: {
      workspaceId: string;
      taskId: string;
      commit?: string;
      uncommitted?: boolean;
    };
    result: CodingChanges;
  };
  /** A page of the session's execution history, the latest first: before entry `before` when given. */
  "coding.history": {
    params: { workspaceId: string; taskId: string; before?: number };
    result: CodingHistory;
  };
  /**
   * Opens a pull request of the session branch into its base (or answers the open one): the sandbox pushes and opens
   * it while it runs, Comma opens the pushed branch on GitHub once it is gone. Titled for the Task and described with
   * what it was asked unless `title` and `body` say otherwise. One pull request request runs at a time per Task
   * (`codingPullRequest`'s `busy`); another fails `busy`. What each answers is learned for `codingPullRequest`.
   */
  "coding.pullRequest": {
    params: {
      workspaceId: string;
      taskId: string;
      title?: string;
      body?: string;
      draft?: boolean;
    };
    result: { url: string; number: number | null; title: string | null };
  };
  /** Changes the open pull request's title and description (an empty one clears it), and marks a draft ready. */
  "coding.updatePullRequest": {
    params: {
      workspaceId: string;
      taskId: string;
      title?: string;
      body?: string;
      ready?: boolean;
    };
    result: CodingPullRequest | null;
  };
  /**
   * Merges the open pull request the member confirmed (`number`, at head `headSha`), the first way the repository
   * allows of squash, merge commit and rebase. Refused when the branch's open pull request is another one, or its head
   * moved past `headSha` (commits pushed after it are not merged unseen).
   */
  "coding.mergePullRequest": {
    params: { workspaceId: string; taskId: string; number: number; headSha: string };
    result: { method: string; pullRequest: CodingPullRequest | null };
  };
  /** The person's own member sandbox keepalive in the workspace: one indexed read, made when a view opens. */
  "coding.keepalive": {
    params: { workspaceId: string };
    result: CodingKeepalive;
  };
  /**
   * Releases every keepalive lease on the person's member sandbox: it then stops by its usual idle rules. Answers the
   * keepalive as it stands after, with how many leases were released.
   */
  "coding.releaseKeepalive": {
    params: { workspaceId: string };
    result: CodingKeepalive & { released: number };
  };
  /** Reads a single Task's always-on keepalive status and Team Workspace quota/cap context. */
  "coding.taskKeepalive": {
    params: { workspaceId: string; taskId: string };
    result: CodingTaskKeepalive;
  };
  /** Grants or renews a Task-level always-on keepalive lease (`days` 1..30, default 7) in a Team Workspace. */
  "coding.setTaskKeepalive": {
    params: { workspaceId: string; taskId: string; days?: number | undefined };
    result: CodingTaskKeepaliveResult;
  };
  /** Releases a Task-level always-on keepalive lease in a Team Workspace. */
  "coding.deleteTaskKeepalive": {
    params: { workspaceId: string; taskId: string };
    result: CodingTaskKeepaliveResult;
  };
  /** A single-use link (a minute) to the sandbox's web terminal; fails `sandbox_not_running` when it has none. */
  "coding.terminal": {
    params: { workspaceId: string; taskId: string };
    result: { url: string };
  };
  /**
   * Asks the Task's sandbox to show its screen to the Task's owner, and gives the Device the sandbox runs as, whose
   * display is viewed as a computer's (`devices.openScreenView` with `task`). The sandbox shows it for a few minutes
   * from each ask: a view of it asks by itself as it opens and while it is open. Fails `forbidden` for another member,
   * `sandbox_not_running` when none is ready, `sandbox_has_no_screen` when the sandbox's station serves none, and
   * `sandbox_unreachable` when it could not be told.
   */
  "coding.screen": {
    params: { workspaceId: string; taskId: string };
    result: { deviceId: string };
  };
  /** The language the core words chat's messages in. */
  "chat.locale": { params: { locale: string }; result: null };
  /** This device's id per workspace (Electron's connector), sent with each message. */
  "chat.clientDevices": { params: { devices: Record<string, string> }; result: null };
  /**
   * Files the computer received (AirDrop) for window `surfaceId`: an intake on the draft of the one conversation it
   * shows (the draft is not sent before the intake settles), or why none opens (no single conversation, or a folder).
   */
  "chat.intake.receive": {
    params: { surfaceId: string; files: { name: string; isDirectory: boolean }[] };
    result:
      | { refused: "no_chat" }
      | { refused: "directory"; title: string }
      | { intakeId: string; title: string; workspaceId: string };
  };
  /** Attaches the files Main registered for a received intake to its draft; fails once it is no longer the draft's. */
  "chat.intake.attach": {
    params: {
      intakeId: string;
      items: (
        | { kind: "upload"; name: string; size: number; bytes: Uint8Array }
        | {
            kind: "local_file";
            file: {
              localFileRef: string;
              mediaType: string;
              name: string;
              size: number;
            };
          }
      )[];
    };
    result: ChatCommandReceipt;
  };
  /**
   * Opens an attachment intake (files dropped on a window): the draft's send waits until it settles. `localPathMode`:
   * which of the files that are not images Main names by their path rather than uploads.
   */
  "chat.intake.claim": {
    params: ChatLeasedTarget & { surfaceId: string };
    result: { intakeId: string; localPathMode: ChatLocalPathMode };
  };
  /**
   * The room the intake's draft has; fails when the intake no longer belongs to its draft (checked before each file is
   * registered), or a received intake's window shows another conversation.
   */
  "chat.intake.check": { params: { intakeId: string }; result: ChatIntakeRoom };
  "chat.intake.dialogClosed": { params: { intakeId: string }; result: null };
  "chat.intake.settle": {
    params: {
      intakeId: string;
      outcome: { cancelled: boolean; errorCount: number; errors?: unknown[] };
    };
    result: null;
  };
  "chat.intake.release": { params: { intakeId: string }; result: null };
  "history.load": {
    params: {
      group: string;
      conversation: string;
      participant: string;
      mode: "preview" | "latest" | "older";
    };
    result: null;
  };
  /** A person's control of the meeting shown (`generation` and `meetingKey` as the value said). */
  "meetingRecorder.action": {
    params: {
      action: MeetingRecorderAction;
      meetingKey: string;
      generation: number;
    };
    result: MeetingRecorderValue;
  };
  /** Starts a recording on demand: records an offered meeting, or begins a manual session. */
  "meetingRecorder.startManual": {
    params: {
      generation: number;
      manualOnly?: boolean | undefined;
      occurrenceKey?: string | undefined;
    };
    result: MeetingRecorderValue;
  };
  /** Records from another microphone (null: the system's default). */
  "meetingRecorder.selectMicrophone": {
    params: { deviceId: string | null; meetingKey: string; generation: number };
    result: MeetingRecorderValue;
  };
  /**
   * A person's Retry: sends the account's meeting commands that wait again now, and archives the outputs of meeting
   * Tasks again, showing how it ends even for a meeting whose failure was shown before.
   */
  "meetingRecorder.retryTaskSync": {
    params: {
      occurrenceId?: string | undefined;
      rebindToActive?: boolean | undefined;
    };
    result: MeetingRecorderValue;
  };
  /** Removes a pending or failed local recording sync item from the recovery queue (audio stays on disk/Drive). */
  "meetingRecorder.discardPendingSync": {
    params: { occurrenceId: string };
    result: MeetingRecorderValue;
  };
  /** The main window showed the saved recording's receipt `receiptId`: it is let go. */
  "meetingRecorder.acknowledgeSaved": { params: { receiptId: number }; result: null };
  /** Refreshes personal meeting bot settings and active/recent sessions. */
  "personalMeetings.refresh": { params: { prefer?: string }; result: null };
  /** Signals the main window to open the personal meeting bot join dialog. */
  "personalMeetings.requestJoin": { params: Record<string, never>; result: null };
  /** Dispatches the user's personal cloud meeting bot into a Google Meet URL. */
  "personalMeetings.join": {
    params: {
      groupId: string;
      meetUrl: string;
      title?: string;
      botName?: string;
      language?: string;
      retainAudio?: boolean;
    };
    result: PersonalMeetingItem;
  };
  /** Asks an active personal cloud meeting bot to leave its meeting cleanly. */
  "personalMeetings.leave": {
    params: { groupId: string; meetingId: string };
    result: { meetingId: string; status: string };
  };
  /** Dismisses a failed personal cloud meeting bot alert from floating surfaces. */
  "personalMeetings.dismissFailed": {
    params: { meetingId: string };
    result: null;
  };
  /** Updates personal cloud meeting bot settings with optional optimistic revision. */
  "personalMeetings.updateSettings": {
    params: {
      groupId: string;
      enabled?: boolean;
      botName?: string | null;
      captionLanguage?: string;
      calendarAutojoinMode?: PersonalMeetingAutojoinMode;
      preferLocalWhenDesktopActive?: boolean;
      retainAudio?: boolean;
      revision?: number;
    };
    result: PersonalMeetingSettings;
  };
  /** Refreshes upcoming calendar meetings for the resolved workspace. */
  "upcomingMeetings.refresh": { params: { prefer?: string }; result: null };
  /** Dismisses an upcoming meeting reminder occurrence for the current session. */
  "upcomingMeetings.dismiss": { params: { occurrenceKey: string }; result: null };
  /** Reloads the Router Chat threads list from page 1. */
  "routerThreads.refresh": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      unreadOnly?: boolean;
      platform?: string;
      includeMuted?: boolean;
    };
    result: null;
  };
  /** Loads the next keyset page of Router Chat threads. */
  "routerThreads.loadMore": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      unreadOnly?: boolean;
      platform?: string;
      includeMuted?: boolean;
    };
    result: null;
  };
  /** Loads older replies inside a single Router Chat thread. */
  "routerThreads.loadOlder": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageId: string;
    };
    result: null;
  };
  /** Prefetches up to 2 neighbor threads into the bounded LRU cache, cancelling stale prefetches. */
  "routerThreads.prefetch": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageIds: string[];
    };
    result: null;
  };
  /** Persists the local per-thread composer draft in memory (bounded to 64 threads). */
  "routerThreads.setDraft": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageId: string;
      draft: string;
    };
    result: null;
  };
  /** Sends a reply inside a Router Chat thread, clearing its draft and appending optimistically. */
  "routerThreads.send": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageId: string;
      text?: string;
      clientRequestId?: string;
    };
    result: { messageId: string };
  };
  /** Marks a Router Chat thread read up to `readSeq` or explicitly unread. */
  "routerThreads.markRead": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageId: string;
      readSeq?: number;
      unread?: true;
    };
    result: RouterThreadStateMutation;
  };
  /** Mutes or unmutes a Router Chat thread. */
  "routerThreads.setMuted": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      rootMessageId: string;
      muted: boolean;
    };
    result: RouterThreadStateMutation;
  };
  /** Marks all Router Chat threads read up to `upToSeq` (or current tail). */
  "routerThreads.markAllRead": {
    params: {
      workspace: string;
      group: string;
      conversation: string;
      upToSeq?: number;
    };
    result: { threadsReadAllSeq: number; unreadThreadCount: number };
  };
  /** Reads a Task's whiteboard document and its ETag revision. */
  "whiteboard.get": {
    params: {
      groupId: string;
      boardId: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardCoreGetResult;
  };
  /** Saves a Task's whiteboard document with ETag CAS (`If-Match`). */
  "whiteboard.put": {
    params: {
      groupId: string;
      boardId: string;
      board: unknown;
      ifMatch: string;
      connId?: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardCorePutResult;
  };
  /** Mints a short-lived WebSocket realtime ticket for collaborative whiteboard sessions. */
  "whiteboard.realtimeTicket": {
    params: {
      groupId: string;
      boardId: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardRealtimeTicketResult;
  };
  /** Pins a message attachment into the group's workspace files for a whiteboard node. */
  "whiteboard.pinAttachment": {
    params: {
      groupId: string;
      conversationId: string;
      messageId: string;
      attachmentIndex: number;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardPinnedFile;
  };
  /** Uploads an image file to the group's files for a whiteboard node. */
  "whiteboard.uploadFile": {
    params: {
      groupId: string;
      fileName: string;
      bytes: Uint8Array;
      mimeType?: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardPinnedFile;
  };
  /** Streams a media file (up to 512 MiB, e.g. MOV/M4V/MP4/WebM) via raw PUT. */
  "whiteboard.uploadFileStream": {
    params: {
      groupId: string;
      fileName: string;
      bytes: Uint8Array;
      mimeType?: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: WhiteboardPinnedFile;
  };
  /** Transcodes an Apple image (HEIC/HEIF/TIFF) via the host's native tool (e.g. macOS `sips`). */
  "whiteboard.transcodeImage": {
    params: { bytes: Uint8Array; name: string; mediaType: string };
    result: { bytes: Uint8Array; name: string; mediaType: string };
  };
  /** Exports a trimmed / muted / speed-adjusted video clip to MP4 via backend ffmpeg. */
  "whiteboard.exportVideo": {
    params: {
      workspaceId: string;
      boardId: string;
      groupId?: string;
      scope?: WhiteboardAccessScope;
      task_conversation_id: string;
      source_file_path: string;
      source_title?: string;
      trim_start_ms: number;
      trim_end_ms: number;
      muted: boolean;
      playback_rate: number;
      format?: "mp4";
    };
    result: {
      file_path: string;
      mime_type: string;
      name: string;
      size: number;
      duration_ms: number;
    };
  };
  /** Normalizes Apple HEIC/HEIF/TIFF images on the backend when no local host transcoder exists. */
  "whiteboard.normalizeMedia": {
    params: {
      workspaceId: string;
      boardId: string;
      groupId?: string;
      scope?: WhiteboardAccessScope;
      taskConversationId: string;
      fileName: string;
      bytes: Uint8Array;
      mimeType: string;
    };
    result: {
      file_path: string;
      mime_type: string;
      name: string;
      size: number;
      natural_w: number;
      natural_h: number;
    };
  };
  /** Reads a group file's bytes for a whiteboard node; null when absent or unreadable. */
  "whiteboard.readFile": {
    params: {
      groupId: string;
      filePath: string;
      scope?: WhiteboardAccessScope;
      taskId?: string;
    };
    result: FileBytes | null;
  };
  /** Runs a direct Task-scoped image operation (`remove_bg` / `upscale`) on a whiteboard node. */
  "whiteboard.runImageOp": {
    params: WhiteboardImageOpParams;
    result: WhiteboardImageOpResult;
  };
}

export type CallName = keyof Calls;

/**
 * How a value's lists are known (the kernel's spec): `key` for a list whose items are known by those fields, `byIndex`
 * for one whose items are known by their place (a part of a message, a list that only grows), `item` within its items,
 * `fields` within an object, `each` within every field of a record by ids. A list of objects in a topic's value is the
 * one or the other: a core test fails on one that changed with neither (core-kernel meter.ts).
 */
export type KeyedSpec = {
  key?: string[];
  byIndex?: true;
  item?: KeyedSpec;
  fields?: Record<string, KeyedSpec>;
  each?: KeyedSpec;
};

const byIndex = { byIndex: true } as const;
const byId = { key: ["id"] };
const THREAD_SUMMARY: KeyedSpec = {
  fields: {
    participants: byIndex,
  },
};
/** A chat message's own lists: its parts and attachments, in their order. */
const MESSAGE: KeyedSpec = {
  fields: {
    attachments: byIndex,
    refs: byIndex,
    parts: { byIndex: true, item: { fields: { choices: byIndex } } },
    display: { fields: { files: byIndex, texts: byIndex } },
    threadSummary: THREAD_SUMMARY,
  },
};
/** A conversation's state, as `chat` and `chatView` give it. */
const CHAT_STATE: KeyedSpec = {
  fields: {
    assistantDraft: {
      fields: { markdown: byIndex, sourceMessageIds: byIndex },
    },
    messages: { key: ["messageId"], item: MESSAGE },
    serverMessages: { key: ["messageId"], item: MESSAGE },
    originMessages: { key: ["messageId"], item: MESSAGE },
    pending: { key: ["clientRequestId"], item: { fields: { uploads: byIndex } } },
    draftAttachments: byId,
    participantStatuses: { key: ["participantId"] },
    questionAttachments: { each: byIndex },
    taskActivity: {
      fields: { groups: { byIndex: true, item: { fields: { entries: byIndex } } } },
    },
  },
};

/** The Tasks pinned in a Group, in the order the server keeps them. `error`: the last read failed (the ids kept). */
export interface TaskPinsValue {
  status: "loading" | "ready" | "error";
  ids: string[];
}

/** A push registration the server took: its id, which takes it off again. */
export type NotificationRegistration = { id: string };

/** The Router chat's unread replies: its conversation (null while it has none), how many, and the newest. */
export type RouterUnread = {
  conversationId: string | null;
  unreadCount: number;
  latestMessageId: string | null;
  latestSeq: number;
  latestThreadRootMessageId?: string;
};

/** Paginated list of active Router Chat threads (`routerThreads`). */
export interface RouterThreadsValue {
  status: "loading" | "ready" | "error";
  items: ChatThreadSummary[];
  hasMore: boolean;
  nextCursor: string | null;
  loadingMore: boolean;
  unreadThreadCount: number;
  threadsReadAllSeq: number;
  threadsIndexed: boolean;
  error?: string;
}

/** Single Router Chat thread detail (`routerThreadMessages`). */
export interface RouterThreadMessagesValue {
  status: "loading" | "ready" | "error" | "not-found";
  root: ChatMessage | null;
  summary: ChatThreadSummary | null;
  messages: ChatMessage[];
  pending: ChatPendingSend[];
  assistantDraft?: ChatAssistantDraft;
  hasOlder: boolean;
  loadingOlder: boolean;
  draft: string;
  error?: string;
}

/** Result of `routerThreads.markRead` or `routerThreads.setMuted`. */
export interface RouterThreadStateMutation {
  rootMessageId: string;
  readSeq: number;
  unread: boolean;
  muted: boolean;
  unreadThreadCount: number;
}

/** The Tasks a Live Activity follows. */
export type TaskActivity = {
  tasks: {
    id: string;
    title: string;
    status: string;
    activityStatus?: string;
    updatedAt?: number;
  }[];
};

/** One generalized Live Status Activity item (`live_status_v1`). */
export type LiveStatusItem = {
  key: string;
  workspaceId: string;
  groupId: string;
  conversationId: string | null;
  category:
    | "car"
    | "delivery"
    | "flight"
    | "train"
    | "transit"
    | "package"
    | "order"
    | "timer"
    | "progress";
  status: "active" | "attention" | "done" | "cancelled" | "failed";
  accent: "auto" | "brand" | "green" | "amber" | "blue" | "red" | "neutral";
  title: string;
  subtitle: string | null;
  compactLabel: string | null;
  etaEpochSeconds: number | null;
  progress: number | null;
  stepCurrent: number | null;
  stepTotal: number | null;
  stepLabel: string | null;
  detailLeft: string | null;
  detailRight: string | null;
  staleEpochSeconds: number | null;
  expiresEpochSeconds: number | null;
  startedAtEpochSeconds: number | null;
  dismissAtEpochSeconds: number | null;
  updatedAtEpochSeconds: number;
};

/** Active generalized Live Status items for a group. */
export type LiveStatuses = {
  items: LiveStatusItem[];
};

/** The session a chat value is of (its id and audience); null while the core shows none. */
export type ChatSessionIdentity = { sessionId: string; audience: string } | null;

/**
 * A window's view of one conversation (`chatView`). `revision` orders it against the receipts of the window's calls
 * (a receipt's revision is in every later value). `lease` is the window's hold on the conversation, which Electron's
 * Main is given with files dropped on the window. Null `state` while the conversation is not retained (signed out, or
 * the core is opening the account).
 */
export type ChatViewValue = {
  session: ChatSessionIdentity;
  revision: number;
  draftEpoch: number | null;
  hosted?: boolean;
  lease: { leaseId: string; subscriberId: string } | null;
  state: ConversationChannelState | null;
};

/** The view a `chatView.*` call acts on, as the topic names it, and the session the window acts for. */
export type ChatViewTarget = {
  workspace: string;
  group: string;
  conversation: string;
  surface: string;
  session?: { sessionId: string; audience: string };
};

/** Where each topic's keyed lists are: a change to one item goes out as that item's change. */
export const TOPIC_SPECS: Record<string, KeyedSpec> = {
  workspaces: { fields: { workspaces: byId } },
  meetingRecorder: { fields: { pendingSyncs: { key: ["occurrenceId"] } } },
  personalMeetings: { fields: { meetings: { key: ["meetingId"] } } },
  upcomingMeetings: {
    fields: {
      meetings: {
        key: ["occurrenceKey"],
        item: { fields: { attendees: byIndex } },
      },
    },
  },
  teamWorkspaceInvitations: {
    fields: { invitations: { key: ["bindingId", "bindingVersion"] } },
  },
  teamColleagues: { fields: { colleagues: { key: ["bftUserId"] } } },
  teamAdminMembers: {
    fields: { page: { fields: { members: { key: ["bft_user_id"] } } } },
  },
  plugins: { fields: { plugins: byId, categories: byId } },
  ascStatus: { fields: { data: { fields: { apps: byId } } } },
  ascSummary: { fields: { data: { fields: { items: { key: ["view"] } } } } },
  ascScreenshots: {
    fields: {
      data: {
        fields: { sets: { key: ["id"], item: { fields: { screenshots: byId } } } },
      },
    },
  },
  onboardingApps: { fields: { rows: byId } },
  onboardingTasks: {
    fields: {
      tasks: { key: ["id"], item: { fields: { requiredPlugins: byId } } },
    },
  },
  tasks: { fields: { items: byId, workspaces: byId } },
  taskFeed: {
    fields: {
      entries: {
        key: ["id"],
        item: {
          fields: {
            milestones: byIndex,
            media: { key: ["attachmentId"] },
            files: byIndex,
          },
        },
      },
    },
  },
  pluginNotices: { fields: { notices: byId } },
  pluginSources: {
    fields: {
      sources: {
        key: ["connectionId"],
        item: { fields: { candidates: byId, accounts: byId } },
      },
    },
  },
  pluginToolGroups: { fields: { groups: byId } },
  pluginStations: {
    fields: { stations: { key: ["id"], item: { fields: { stations: byId } } } },
  },
  mcpServers: { fields: { servers: byId, organizationServers: byId } },
  taskSummaries: { fields: { summaries: byId } },
  stationTasks: { fields: { tasks: byId } },
  archivedTasks: { fields: { tasks: byId } },
  taskShares: { fields: { shares: byId } },
  miniApps: { fields: { apps: byId } },
  agentRequests: { fields: { requests: byId } },
  agentLocationRequests: { fields: { requests: byId } },
  miniApp: { fields: { versions: { key: ["number"] } } },
  stations: { fields: { stations: byId, ownComputers: byId } },
  stationChats: {
    fields: {
      days: {
        key: ["daysAgo"],
        item: { fields: { items: { key: ["station", "id"] } } },
      },
    },
  },
  stationDecisions: {
    fields: {
      items: {
        key: ["station", "thread", "seq"],
        item: { fields: { before: byIndex, card: { fields: { options: byIndex } } } },
      },
    },
  },
  stationJobs: {
    fields: { groups: { key: ["kind"], item: { fields: { jobs: byId } } } },
  },
  drive: {
    fields: {
      spaces: byId,
      files: { key: ["spaceId", "id"], item: { fields: { versions: byId } } },
      devices: byId,
      syncHistory: byId,
      transfers: byId,
    },
  },
  driveSearch: { fields: { items: byIndex } },
  models: {
    fields: {
      presets: byId,
      profiles: {
        key: ["id"],
        item: {
          fields: {
            meters: { key: ["window"] },
            servable: byIndex,
            quota: { fields: { windows: byIndex } },
          },
        },
      },
      models: byId,
      cloudTaskModels: byId,
      sandboxTaskRuns: byIndex,
      agents: { fields: { cloud_task_model_ids: byIndex } },
    },
  },
  compute: {
    fields: {
      projection: { fields: { environments: byId, workloads: byId } },
    },
  },
  devices: {
    fields: {
      devices: {
        key: ["device_id"],
        item: { fields: { device_runtimes: { key: ["device_runtime_id"] } } },
      },
      cloud: { fields: { device_runtimes: { key: ["device_runtime_id"] } } },
    },
  },
  deviceSetup: { fields: { state: { fields: { devices: byIndex } } } },
  taskOrder: { fields: { sections: { key: ["bucket"] } } },
  taskRequests: {
    fields: {
      incoming: byId,
      received: byId,
      cftPersonalLinks: { key: ["org_id"] },
      swarmSent: { fields: { data: byId } },
      swarmTargets: {
        key: ["org_id"],
        item: { fields: { swarms: { key: ["swarm_id"] } } },
      },
      targets: { key: ["grant_id"] },
      links: byId,
    },
  },
  taskLabels: { fields: { catalog: { fields: { labels: byId } } } },
  taskMembers: { fields: { members: byIndex } },
  collaborations: {
    fields: { items: { key: ["id"], item: { fields: { members: byIndex } } } },
  },
  recommendations: {
    fields: { envelope: { fields: { settings: { fields: { sources: byIndex } } } } },
  },
  homeLayout: {
    fields: {
      spaces: {
        key: ["id"],
        item: { fields: { theme: { fields: { points: byIndex } } } },
      },
      widgets: {
        key: ["id"],
        item: {
          fields: {
            records: { key: ["key"] },
            ui_payload: { fields: { view: { fields: { children: byIndex } } } },
          },
        },
      },
      dismissedBuiltinTypes: byIndex,
      dismissedLoopConversationIds: byIndex,
      refreshingWidgetIds: byIndex,
    },
  },
  slackDirectory: { fields: { channels: byId, people: byId } },
  routerKeys: { fields: { keys: { key: ["key_id"] } } },
  voice: {
    fields: {
      integration: { fields: { numbers: { key: ["e164"] } } },
      keys: { key: ["key_id"] },
    },
  },
  voiceCall: { fields: { transcripts: byId, delegations: byId, files: byId } },
  signal: {
    fields: {
      integration: {
        fields: { bindings: { key: ["binding_id"] }, pending_claims: byIndex },
      },
    },
  },
  browserView: { fields: { tabs: { key: ["tab_id"] } } },
  billing: { fields: { summary: { fields: { active_grants: byIndex } } } },
  taskConversation: { fields: { messages: { key: ["messageId"], item: MESSAGE } } },
  groupTasks: { fields: { tasks: byId } },
  skills: { fields: { skills: { key: ["skill_id"] } } },
  accountSessions: { fields: { sessions: byId } },
  mentionTasks: byId,
  condensedWorkspace: { fields: { state: { fields: { statements: byIndex } } } },
  chat: {
    fields: {
      snapshot: {
        fields: { sessions: { key: ["key"], item: { fields: { state: CHAT_STATE } } } },
      },
    },
  },
  chatView: { fields: { state: CHAT_STATE } },
  routerThreads: {
    fields: {
      items: { key: ["rootMessageId"], item: THREAD_SUMMARY },
    },
  },
  routerThreadMessages: {
    fields: {
      root: MESSAGE,
      summary: THREAD_SUMMARY,
      messages: { key: ["messageId"], item: MESSAGE },
      pending: { key: ["clientRequestId"], item: { fields: { uploads: byIndex } } },
      assistantDraft: { fields: { markdown: byIndex, sourceMessageIds: byIndex } },
    },
  },
  chatAppended: { fields: { appended: { key: ["seq"] } } },
  chatCommittedFiles: { fields: { committed: { key: ["seq"] } } },
  history: {
    fields: {
      records: byId,
      recentRecords: byId,
      liveRecords: byId,
    },
  },
};

/** A record of a session history: a model turn, a tool call or an input, as the server gives it. */
export interface SessionHistoryRecord {
  id: string;
  kind: string;
  content: unknown;
  input_text?: string | undefined;
  input_source?:
    | {
        provider?:
          | "internal"
          | "telegram"
          | "slack"
          | "feishu"
          | "lark"
          | "wechat"
          | "imessage"
          | "voice"
          | "signal"
          | "line"
          | undefined;
        actor_type?: "user" | "agent" | "system" | undefined;
        conversation_kind?: "user_chat" | "agent_task" | undefined;
        chat_type?: "private" | "group" | "supergroup" | "channel" | undefined;
      }
    | undefined;
  created_at?: number | string | null | undefined;
  timestamp_ms?: number | null | undefined;
  execution?:
    | {
        id: string;
        lane: "model" | "tool";
        started_at_ms: number;
        first_token_at_ms?: number | null | undefined;
        observed_at_ms: number;
        completed_at_ms: number | null;
        duration_ms: number;
        live?: boolean | undefined;
      }
    | null
    | undefined;
}

/** The `history` topic's value. */
export interface SessionHistoryValue {
  groupId: string;
  conversationId: string;
  participantId: string;
  /** The pages read, and what the stream added after them, oldest first. */
  records: SessionHistoryRecord[];
  /** What the stream saw in the last three minutes (by the server's clock). */
  recentRecords: SessionHistoryRecord[];
  /** What runs now. */
  liveRecords: SessionHistoryRecord[];
  /** The server's clock less the device's, fixed per connection. */
  clockOffsetMs: number;
  streamStatus: "connecting" | "live" | "reconnecting" | "closed";
  hasMore: boolean;
  nextBefore: string | null;
  status: "idle" | "loading" | "ready" | "error";
  loaded: "none" | "preview" | "detail";
  error: "unavailable" | "forbidden" | null;
}

/** One single-attachment file message the Router sent in Home during the active voice call. */
export interface CallFileDelivery {
  groupId: string;
  conversationId: string;
  messageId: string;
  voiceCallId: string;
  attachmentIndex: number;
  fileName: string;
  mimeType: string;
  sizeBytes: number;
}

/** The notices for the messages one conversation gained (`chatAppended`): one per message the Router sent. */
export interface ChatAppendedValue {
  seq: number;
  target: ChatTarget;
  notices: {
    messageId: string;
    /** The banner's title: Comma in Home chat, the Task's title in a Task. */
    title: string;
    /** The message's words, as a banner shows them. */
    body: string;
    /** The banner's reply field, in the language the core words chat in. */
    replyPlaceholder: string;
    /** Root message id when this notice is for a Router chat thread reply. */
    threadRootMessageId?: string;
  }[];
  callFileDeliveries?: CallFileDelivery[];
}

/** The room a draft has for an intake's files (`chat.intake.check`). */
export interface ChatIntakeRoom {
  maxFiles: number;
  maxTotalSize: number;
  maxUploadFiles: number;
}

/** Local files one send committed (`chatCommittedFiles`). */
export interface ChatCommittedFilesValue {
  seq: number;
  files: {
    displayName: string;
    localFileRef: string;
    mediaType: string;
    size: number;
  }[];
  committedAtMs: number | null;
}

/** One version of a path on this installation's Drive node, as the policy chose it. */
export interface DriveEntry {
  /** BLAKE3 object root, hex; empty for content-less kinds. */
  contentRoot: string;
  kind: "file" | "dir" | "symlink" | "tombstone" | "socket";
  mtimeMs: number;
  /** The origin whose version the policy selected. */
  origin: string;
  path: string;
  size: number;
  /** More than one means origins disagree and the policy chose a side. */
  versions: number;
}

export interface DriveCatalogItem {
  spaceId: string;
  spaceName: string;
  entry: DriveEntry;
}

/** The Drive node as the page shows it: `revision` grows when the page should read its listing again. */
/** Which copy of a diverged path Drive lists: the newest, or none until someone settles it. */
export type DriveVersionPolicy = "newest" | "strict";

/** A device of the Workspace's Drive cluster: this one (`current`) or another that published files. */
export interface DriveDevice {
  current: boolean;
  id: string;
  label: string;
}

export interface DriveSpace {
  id: string;
  name: string;
  /** False when this node only keeps a copy of the space and publishes none of it. */
  writable?: boolean | undefined;
  /** Served by Comma rather than a device (System Files): no sync switch, no rename or removal. */
  remote?: boolean | undefined;
  /** Where this device publishes the space from, when it does. */
  originPath?: string | undefined;
  /** Whether this device keeps a local copy of the space in sync. */
  synced?: boolean | undefined;
  /** The install's own published folder: always mirrored here, never offered for removal. */
  protected?: boolean | undefined;
  /** The workspace whose hosted Drive this space represents (binds uploads to the workspace shown). */
  workspaceId?: string | undefined;
  /** True when the server reported more entries beyond the client listing cap. */
  truncated?: boolean | undefined;
}

/** One copy of a path in the cluster; a path has several when devices changed it before they reached each other. */
export interface DriveFileVersion {
  contentsHash: string;
  /** This copy is a deletion. */
  deleted?: boolean | undefined;
  deviceId: string;
  id: string;
  modifiedAt: number;
  sizeBytes: number;
}

/** Where a System Files entry comes from, so a read or a save finds it again. */
export type DriveSystemRef =
  /** `hash`: the content last read, which a save or delete names as its precondition. */
  | { kind: "vfs"; group: string; path: string; hash?: string | undefined }
  | { kind: "skill"; skill: string; workspace: string }
  | { kind: "instructions"; group: string; hash?: string | undefined }
  /** A Task file: attachment `index` of a Task Message, read-only. */
  | {
      kind: "task_file";
      group: string;
      conversation: string;
      message: string;
      index: number;
    };

export interface DriveFile {
  id: string;
  spaceId: string;
  name: string;
  /** Directory inside the space, "a/b" for a file at <space>/a/b/<name>; absent at the root. */
  folderPath?: string | undefined;
  /** Names the content: bytes read for one hash are those of the file while it keeps it. */
  contentsHash: string;
  /** The device whose copy is listed. */
  deviceId: string;
  modifiedAt: number;
  sizeBytes: number;
  /** Kept on this device whatever retention says. */
  keepOffline?: boolean | undefined;
  /** Every copy of the path, the listed one first, once `drive.versions` read them. */
  versions?: DriveFileVersion[] | undefined;
  /** How many copies the listing reported, before `versions` were read. */
  versionCount?: number | undefined;
  /** A System Files or Task Files entry, which Comma serves. */
  system?: DriveSystemRef | undefined;
  /** Whether it can be changed or deleted; absent follows its space. */
  writable?: boolean | undefined;
}

/** A line of the sync history: one path, what happened to it, which way, and whether it landed. */
export interface DriveSyncHistoryEntry {
  id: string;
  at: number;
  /** `download`: cluster → this device; `upload`: this device → cluster. */
  direction: "download" | "upload";
  kind: "file" | "folder";
  name: string;
  operation: "added" | "removed" | "updated";
  status: "failed" | "success";
  sizeBytes?: number | undefined;
  /** Why a failed line failed: `conflict`, the cluster holds another copy than this device's. */
  reason?: "conflict" | undefined;
  /** What a failed line points at, so a retry knows which path to redo. */
  fileId?: string | undefined;
  /** A failure since retried. */
  resolved?: boolean | undefined;
}

/** What taking the cluster's files for a space does, in paths. */
export interface DriveAdoptionCounts {
  adopt: number;
  current: number;
  differing: number;
  skipped: number;
}

/** `drive`'s value. `node`: `off` where this installation has no node (the web). */
export interface DriveValue {
  node: { status: "off" | "starting" | "ready" | "error"; reason?: string | undefined };
  spaces: DriveSpace[];
  files: DriveFile[];
  devices: DriveDevice[];
  /** The device whose copies are listed (this one unless another was picked). */
  originDeviceId: string;
  versionPolicy: DriveVersionPolicy;
  /** Whether any space besides the install's own is mirrored on this device. */
  localSyncEnabled: boolean;
  /** The install's own folder on disk. */
  localSyncRoot: string;
  /** Bytes free on that folder's disk, as the system reads them; absent where unread (the web, a failed read). */
  localFreeBytes?: number | undefined;
  /** What sync did here, newest first. */
  syncHistory: DriveSyncHistoryEntry[];
  /** This device's uploads and downloads, newest first. */
  transfers: DriveTransfer[];
}

/** An upload or download of Drive files on this device. */
export interface DriveTransfer {
  id: string;
  direction: "download" | "upload";
  fileName: string;
  /** The file downloaded, or the one an upload made once it has. */
  fileId?: string | undefined;
  /** An upload's space. */
  spaceId?: string | undefined;
  status: "in_progress" | "success" | "error";
  /** A download saved into Downloads (desktop): the saved file's handle. */
  downloadRef?: string | undefined;
}

/** A finished download: saved into Downloads (desktop), or its bytes for the page to save (web). */
export type DriveDownloaded =
  | { transfer: string; saved: { downloadRef: string; fileName: string } }
  | { transfer: string; bytes: Uint8Array; mediaType: string };

/** A finished batch download: a folder in Downloads (desktop) or a `.zip` archive (web). */
export interface DriveBatchDownloaded {
  saved: number;
  failed: number;
  /** Desktop: the created folder in Downloads containing the downloaded tree. */
  folder?: { downloadRef: string; folderName: string };
  /** Web: a single `.zip` archive containing the downloaded folder tree. */
  archive?: { bytes: Uint8Array; fileName: string };
}

/** `driveSearch`'s value. `revision` grows when the index changed; `more`: there are matches past `limit`. */
export interface DriveSearchValue {
  status: "unavailable" | "loading" | "ready" | "error";
  failure?: Pick<ErrorBody, "code" | "status">;
  revision: number;
  items: DriveCatalogItem[];
  more: boolean;
}

/** A meeting the platform sees on the microphone (Main's meeting presence). */
export interface MeetingPresenceMeeting {
  browserTabId?: string | undefined;
  bundleIdentifier: string;
  /** Stable for the lifetime of one call. */
  key: string;
  kind: "native" | "browser" | "manual";
  name: string;
  processId: number;
  since: number;
  /** `ending` while the app has dropped the microphone but its grace runs. */
  status: "active" | "ending";
}

export interface MeetingPresenceState {
  available: boolean;
  meetings: MeetingPresenceMeeting[];
  revision: number;
}

/** Main's audio capture, as its owner reports it (no audio crosses: only this snapshot). */
export interface MeetingCaptureState {
  available: boolean;
  capped: boolean;
  channels: number;
  durationMs: number;
  level: number;
  microphone: "off" | "on" | "unavailable";
  microphoneDeviceId?: string | undefined;
  microphoneChanging?: boolean | undefined;
  permission: "unknown" | "granted" | "suspected_denied";
  reason?: string | undefined;
  revision: number;
  sampleRate: number;
  source?: { kind: "system" } | { kind: "application"; processId: number } | undefined;
  status: "unavailable" | "idle" | "recording" | "paused" | "finalizing";
}

/** A recording saved to Drive. */
export interface MeetingRecording {
  channels: number;
  durationMs: number;
  driveFile: { space: string; path: string };
  file: { mediaType: "audio/wav" | "audio/mp4"; name: string; size: number };
  sampleRate: number;
}

export type MeetingRecorderAction =
  | "start"
  | "dismiss"
  | "pause"
  | "resume"
  | "stop"
  | "discard";

/** A meeting's Task as the server keeps it, with the workspace that opens it. */
export interface MeetingTaskReference {
  groupId: string;
  taskId: string;
  workspaceId: string;
}

/** A finalized local recording still uploading, awaiting Task sync, or needing retry. */
export interface MeetingPendingSyncItem {
  occurrenceId: string;
  title: string;
  archiveDate: string;
  startedAt: number;
  status: "uploading" | "pending" | "error";
  /**
   * Present when the recording has already synced to its Task and archiving its summary outputs did not complete
   * (`missing`: Task settled without outputs; `pending`: timed out waiting; `error`: saving outputs failed).
   * Omitted for upload/submission pending or error items.
   */
  archive?: "missing" | "pending" | "error" | undefined;
  error?: string | undefined;
  uploadProgress?:
    | {
        uploadedParts: number;
        totalParts: number;
      }
    | undefined;
  recording: MeetingRecording;
  task?: MeetingTaskReference | undefined;
  /** Bound workspace identifier for this pending recording, when known. */
  workspaceId?: string | undefined;
  /** Display name of the bound workspace, when resolved from the account's workspace list. */
  workspaceName?: string | undefined;
  /** Kind of the bound workspace (`standard` | `team`), when resolved. */
  workspaceKind?: WorkspaceSummary["kind"] | undefined;
}

/** The `meetingRecorder` topic's value. */
export interface MeetingRecorderValue {
  /** Whether the main window shows (it shows the saved recording's receipt). */
  clientVisible: boolean;
  /** The person hides the floating recorder window. */
  hideRecorder?: boolean | undefined;
  /** True while the person's personal cloud meeting bot is active, suppressing local auto-record. */
  cloudBotActive?: boolean | undefined;
  /** Moves on when the account changes: a control for an older one is refused. */
  generation: number;
  phase: "idle" | "detected" | "starting" | "recording" | "paused" | "saving" | "error";
  revision: number;
  meeting: MeetingPresenceMeeting | null;
  /** Calendar occurrence key when this local recording was started from an upcoming meeting reminder card. */
  occurrenceKey?: string | undefined;
  taskSync?:
    | {
        task?: MeetingTaskReference | undefined;
        status: "pending" | "synced" | "error";
        error?: string | undefined;
      }
    | undefined;
  /** Finalized local recordings still uploading, queued, or failed for the current account. */
  pendingSyncs?: MeetingPendingSyncItem[] | undefined;
  capture: MeetingCaptureState;
  error?: string | undefined;
  saved: {
    receiptId: number;
    summary?: "pending" | "queued" | "error" | undefined;
    summaryError?: string | undefined;
    task?: MeetingTaskReference | undefined;
    smartSummary?: boolean | undefined;
    /**
     * `missing`: the Task ended without attaching its outputs; `pending`: it did not attach them in time; `error`:
     * saving them in Drive failed.
     */
    archive?: "done" | "missing" | "pending" | "error" | undefined;
    recording: MeetingRecording;
  } | null;
}

export type PersonalMeetingAutojoinMode =
  | "off"
  | "selected"
  | "organized_by_me"
  | "external_only"
  | "all_non_solo";

/** Persisted per-user settings for the personal cloud meeting bot. */
export interface PersonalMeetingSettings {
  enabled?: boolean;
  botName: string | null;
  effectiveBotName: string;
  captionLanguage: string;
  calendarAutojoinMode: PersonalMeetingAutojoinMode;
  preferLocalWhenDesktopActive: boolean;
  retainAudio: boolean;
  maxDurationSeconds: number;
  maxActiveMeetings: number;
  revision: number;
}

/** One personal cloud meeting bot session. */
export interface PersonalMeetingItem {
  meetingId: string;
  groupId: string;
  provider: string;
  status: string;
  meetUrl: string | null;
  meetCode: string | null;
  title: string | null;
  botName: string | null;
  conversationId: string | null;
  startedAt: string | null;
  endedAt: string | null;
  errorReason: string | null;
  reasonCode?: string | null | undefined;
}

/** The `personalMeetings` topic's value. */
export interface PersonalMeetingsValue {
  workspace: string | null;
  groupId: string | null;
  supported: boolean;
  settings: PersonalMeetingSettings | null;
  meetings: PersonalMeetingItem[];
  /** Most recent undismissed failed bot session to surface when no bot is active. */
  failedMeeting?: PersonalMeetingItem | null | undefined;
  settingsError: boolean;
  meetingsError: boolean;
  /** Monotonic counter bumped when an accessory surface asks the main window to open the bot join dialog. */
  joinRequestId?: number | undefined;
}

export type UpcomingMeetingPlatform = "google_meet" | "zoom" | "teams" | "lark";

export interface UpcomingMeetingAttendee {
  name?: string | undefined;
  email?: string | undefined;
}

export interface UpcomingMeetingItem {
  id: string;
  occurrenceKey: string;
  title: string;
  startAt: string;
  endAt: string;
  attendeeCount: number;
  attendees?: UpcomingMeetingAttendee[] | undefined;
  meetingUrl: string | null;
  meetingPlatform: UpcomingMeetingPlatform | null;
  meetCode: string | null;
  htmlLink: string | null;
  sourceToolkit: string;
  organizerSelf: boolean;
  botEligible: boolean;
}

/** The `upcomingMeetings` topic's value. */
export interface UpcomingMeetingsValue {
  workspace: string | null;
  groupId: string | null;
  calendarConnected: boolean;
  meetings: UpcomingMeetingItem[];
  dismissedKeys: string[];
  error: boolean;
}

export type ImGuestProvider = "imessage" | "telegram";

export type ImGuestClaimPreviewResult =
  | {
      status: "valid";
      provider: ImGuestProvider;
      peerHint: string;
      expiresAt: number;
    }
  | { status: "invalid" }
  | { status: "unavailable" };

export type ImGuestClaimRedeemResult =
  | {
      status: "connected";
      provider: ImGuestProvider;
      workspaceId: string | null;
      alreadyRedeemed: boolean;
      importStatus: string | null;
      returnUrl: string | null;
    }
  | { status: "channel_already_linked"; provider: ImGuestProvider }
  | { status: "invalid" }
  | { status: "guest_forbidden" }
  | { status: "forbidden" }
  | { status: "busy" }
  | { status: "unavailable" };

export type WhiteboardAccessScope = "workspace" | "collaborator";

export interface WhiteboardRealtimeActor {
  user_id: string;
  display_name: string;
  avatar_url?: string | null;
  color_index?: number;
  role: string;
  is_guest: boolean;
  can_write: boolean;
}

export interface WhiteboardRealtimeTicket {
  ticket: string;
  ws_url: string;
  conn_id: string;
  server_now_ms: number;
  actor: WhiteboardRealtimeActor;
}

export type WhiteboardRealtimeTicketResult =
  | { kind: "ok"; ticket: WhiteboardRealtimeTicket }
  | { kind: "error"; status?: number; message: string; nonRetryable?: boolean };

export type WhiteboardCoreGetResult =
  | { kind: "ok"; board: unknown; revision: string }
  | { kind: "not_found" }
  | { kind: "error"; status?: number; message: string };

export type WhiteboardCorePutResult =
  | { kind: "ok"; board: unknown; revision: string }
  | { kind: "conflict"; board: unknown; revision: string }
  | { kind: "error"; status?: number; message: string };

export interface WhiteboardPinnedFile {
  path: string;
  name: string;
  size: number;
}

export type WhiteboardImageOpAction =
  | "remove_bg"
  | "upscale"
  | "quick_edit"
  | "split_layers";

export interface WhiteboardImageOpParams {
  workspaceId: string;
  boardId: string;
  groupId?: string;
  scope?: WhiteboardAccessScope;
  client_request_id: string;
  task_conversation_id: string;
  action: WhiteboardImageOpAction;
  source_node_id: string;
  source_file_path: string;
  source_title: string;
  node_id?: string;
  prompt?: string;
}

export interface WhiteboardImageOpLayer {
  label?: string;
  file_path: string;
  mime_type: string;
  name?: string;
  size?: number;
  natural_w?: number;
  natural_h?: number;
}

export interface WhiteboardImageOpResult {
  file_path: string;
  mime_type: string;
  name: string;
  size?: number;
  natural_w?: number;
  natural_h?: number;
  action?: WhiteboardImageOpAction;
  source_node_id?: string;
  task_conversation_id?: string;
  layers?: WhiteboardImageOpLayer[];
}
