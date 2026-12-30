import { CommaI18nProvider } from "@comma/i18n/react";
import { render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { TaskPanelReport } from "../TaskPanelReport";

const raw429 =
  "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 429). Nothing more will happen on this Task until it receives a new message.";

describe("TaskPanelReport", () => {
  it("normalizes default Task agent name and localizes worker_task_failure in Latest Reply and Progress", async () => {
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "taskConversation"
          ? {
              status: "ready",
              messages: [
                {
                  messageId: "m_fail",
                  role: "assistant",
                  actorRole: "worker",
                  messageType: "task_turn_failed",
                  turnFailed: {
                    reason: "rate_limit",
                    code: "worker_rate_limit",
                    error: "HTTP 429",
                  },
                  text: raw429,
                  attachments: [],
                  refs: [],
                  createdAt: 1_700_000_000,
                },
              ],
            }
          : undefined,
    });

    render(
      core.wrap(
        <CommaI18nProvider locale="zh-CN">
          <TaskPanelReport
            conversation={{
              activity_status: "idle",
              freshness: { state: "fresh" },
              id: "cnv_1",
              group_id: "grp_1",
              kind: "agent_task",
              status: "failed",
              title: "Task",
              updated_at: 1_700_000_000,
              bound_worker: {
                actor_id: "agt_1",
                name: "Task agent",
                participant_id: "ptp_1",
              },
            }}
            workspaceId="wsp_1"
          />
        </CommaI18nProvider>
      )
    );

    expect(await screen.findByText("Worker 的最新回复")).toBeInTheDocument();
    expect(screen.getAllByText("触发额度或限流").length).toBeGreaterThanOrEqual(2);
    expect(
      screen.getByText(
        "模型服务暂时无法继续处理该请求（HTTP 429），发送新消息即可继续。"
      )
    ).toBeInTheDocument();
    expect(screen.queryByText(/I stopped without a result/)).not.toBeInTheDocument();
    expect(screen.queryByText(/Task agent/)).not.toBeInTheDocument();
  });
});
