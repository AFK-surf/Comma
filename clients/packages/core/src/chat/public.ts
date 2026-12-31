// What a UI may use of chat (`@comma/core/chat`): the message shapes the core sends and the pure helpers that word
// and lay them out. Effect-free, and no requests: the conversation itself is the core's (its `chat` topics and calls).
export * from "./model/protocol";
export * from "./model/dictation";
export {
  isPictureOf,
  sharedScreenFileName,
  sharedScreenLine,
  type ScreenPictureType,
} from "./model/screenShare";
export * from "./model/userMessageText";
export * from "./model/attachmentQuota";
export * from "./model/attachmentFailure";
export * from "./model/forwardMessage";
export { projectionToChannelState } from "./view-state";
export * from "./model/mentionSerialization";
export * from "./model/visibleReplyPresentation";
export * from "./model/inlineElementContract";
export * from "./model/inlineMedia";
export * from "./model/channelStateChange";
export { taskActivity, transcriptMessages } from "./model/taskActivity";
export {
  CHAT_TASK_LIST_THRESHOLD,
  messageTaskPresentations,
  sameMessageTaskPresentation,
  stripRedundantInlineTaskLists,
  type MessageTaskPresentation,
  type PresentedChatTask,
} from "./model/taskPresentations";
export {
  STATION_RUNTIME_NAMES,
  STATION_RUNTIME_VENDORS,
  stationRunEfforts,
  taskRunOptions,
  type TaskRunOption,
} from "./model/taskRunOptions";
export { TASK_TURN_FAILED, unwrapProviderApiError } from "./model/turnFailure";
export type { ChatTurnFailure, ChatTurnFailureReason } from "@comma/chat-contract";
export {
  QUICK_CHAT_MESSAGE_TYPE,
  STALE_WARNING_BACKOFF_MS,
  announcesTasks,
  asksRouter,
  idleConversationChannelState,
  createdTasksOf,
  messageReading,
  normalizeServerMessages,
  replyState,
  taskRun,
  toConversationProjection,
} from "./model/conversationChannel";
export type * from "./model/conversationChannel";
export { resolveTaskRef, type TaskRef } from "../task-ref";
export type { CommaLocalFileRef } from "./api";

/** A transcript reference whose Group has been resolved before opening it. */
export type ResolvedConversationRef =
  import("./model/conversationChannel").ChatConversationRef &
    import("../task-ref").TaskRef;
