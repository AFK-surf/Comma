import type { ChatTaskRunChoice } from "@comma/chat-contract";
import type { ChatTaskRun } from "@comma/core/chat";
import type {
  StationRuntimeUpdate,
  StationRuntimeUpdateKind,
} from "@comma/core/contract";
import { createContext } from "react";

/**
 * A Task chat whose viewer may run the Task on another model: where it runs now, which `task_run_blocked` message is
 * the one that stands (`taskRunBlocked`), and the switch. Absent outside such a chat; the transcript then draws a
 * blocked message as its words.
 */
export type TaskRunSwitch = {
  blockedMessageId: string | undefined;
  run: ChatTaskRun | undefined;
  switchRun: (run: ChatTaskRunChoice) => Promise<unknown>;
  workspaceId: string;
};

export const TaskRunSwitchContext = createContext<TaskRunSwitch | undefined>(undefined);

export type StationRuntimeUpdateResult = {
  station: string;
  item: StationRuntimeUpdate | null;
};

/**
 * Standing station turn failure context for a Task chat: which `task_turn_failed`
 * message currently stands (no switch or newer Worker reply since), whether the
 * viewer can open the model switch dialog, and optional in-app runtime update
 * actions when the Task runs on a reachable station.
 */
export type TaskTurnFailureState = {
  failedMessageId: string | undefined;
  openSwitch?: (() => void) | undefined;
  updateRuntime?:
    | ((runtime: StationRuntimeUpdateKind) => Promise<StationRuntimeUpdateResult>)
    | undefined;
  readRuntimeUpdate?:
    | ((
        station: string,
        runtime: StationRuntimeUpdateKind
      ) => Promise<StationRuntimeUpdateResult>)
    | undefined;
};

export const TaskTurnFailureContext = createContext<TaskTurnFailureState | undefined>(
  undefined
);

/** The message a Task's computer writes when its model cannot start (`SalixWeb.StationTasks`). */
export const TASK_RUN_BLOCKED = "task_run_blocked";
