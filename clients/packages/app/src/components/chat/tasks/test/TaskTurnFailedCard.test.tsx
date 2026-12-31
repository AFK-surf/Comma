import { renderWithLocale } from "../../../../test/renderWithLocale";
import { TASK_TURN_FAILED, type ChatMessage } from "@comma/core/chat";
import { CommaI18nProvider } from "@comma/i18n/react";
import { advance } from "@comma/test-utils/fake-clock";
import { render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { describe, expect, it, vi } from "vitest";
import { TaskTurnFailedCard } from "../TaskTurnFailedCard";
import { TaskTurnFailureContext } from "../taskRunSwitch";

const CLAUDE_OUTDATED_DETAIL =
  "Claude Code 2.1.72 does not support this model; version 2.1.280 or newer is required. Run 'claude update', or update the Claude desktop app, then try again.";

function failedMessage(
  overrides: Partial<ChatMessage> & {
    turnFailed: NonNullable<ChatMessage["turnFailed"]>;
  }
): ChatMessage {
  return {
    attachments: [],
    createdAt: 1_700_000_000_000,
    delivery: "sent",
    messageId: "msg_failed",
    messageType: TASK_TURN_FAILED,
    parts: [{ kind: "markdown", text: `⚠️ 这一轮出错：${overrides.turnFailed.error}` }],
    refs: [],
    role: "assistant",
    source: "server",
    text: `⚠️ 这一轮出错：${overrides.turnFailed.error}`,
    ...overrides,
  };
}

describe("TaskTurnFailedCard", () => {
  it("runs one-click Claude Code update with progress and completion when station update is available", async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const openSwitch = vi.fn();
    const updateRuntime = vi.fn(async () => ({
      station: "st_1",
      item: {
        id: "claude",
        name: "Claude Code",
        installed: true,
        version: "2.1.72",
        latest: "2.1.337",
        newer: true,
        updatable: true,
        state: "updating" as const,
        progress: "正在下载",
        percent: 45,
      },
    }));
    const readRuntimeUpdate = vi.fn(async () => ({
      station: "st_1",
      item: {
        id: "claude",
        name: "Claude Code",
        installed: true,
        version: "2.1.337",
        latest: "2.1.337",
        newer: false,
        updatable: true,
        state: "idle" as const,
      },
    }));

    const message = failedMessage({
      turnFailed: {
        reason: "failed",
        error: CLAUDE_OUTDATED_DETAIL,
        code: "claude_code_version_too_old",
      },
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{
            failedMessageId: "msg_failed",
            openSwitch,
            updateRuntime,
            readRuntimeUpdate,
          }}
        >
          <TaskTurnFailedCard message={message} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    const updateButton = screen.getByRole("button", { name: "更新 Claude Code" });
    expect(
      screen.queryByRole("button", { name: "复制 claude update" })
    ).not.toBeInTheDocument();

    await user.click(updateButton);
    expect(updateRuntime).toHaveBeenCalledWith("claude");
    expect(
      screen.getByRole("button", { name: "正在更新 Claude Code（45%）…" })
    ).toBeDisabled();

    await advance(2_000);
    expect(readRuntimeUpdate).toHaveBeenCalledWith("st_1", "claude");
    expect(
      screen.getByText("Claude Code 已更新至 v2.1.337，回复即可继续。")
    ).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "更新 Claude Code" })
    ).not.toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: "换模型" }));
    expect(openSwitch).toHaveBeenCalledTimes(1);
  });

  it("refreshes a failed runtime update without retrying", async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const message = failedMessage({
      turnFailed: {
        reason: "failed",
        error: CLAUDE_OUTDATED_DETAIL,
        code: "claude_code_version_too_old",
      },
    });
    const updateRuntime = vi.fn(async () => {
      throw Object.assign(new Error("GET /v1/ took too long"), { code: "timeout" });
    });
    const { switchLocale } = renderWithLocale(
      <TaskTurnFailureContext.Provider
        value={{
          failedMessageId: "msg_failed",
          openSwitch: vi.fn(),
          updateRuntime,
          readRuntimeUpdate: vi.fn(),
        }}
      >
        <TaskTurnFailedCard message={message} />
      </TaskTurnFailureContext.Provider>,
      "zh-CN"
    );
    await user.click(screen.getByRole("button", { name: "更新 Claude Code" }));
    const detail = await screen.findByText("请求超时，重试。");
    switchLocale("en");
    expect(detail).toHaveTextContent("The request timed out. Try again.");
    expect(updateRuntime).toHaveBeenCalledTimes(1);
  });

  it("reveals the copy fallback when in-app update fails", async () => {
    const user = userEvent.setup({ advanceTimers: vi.advanceTimersByTime });
    const updateRuntime = vi.fn(async () => {
      throw new Error("只有 workspace 的 owner 或管理员能更新 station 和它的运行时");
    });
    const message = failedMessage({
      turnFailed: {
        reason: "failed",
        error: CLAUDE_OUTDATED_DETAIL,
        code: "claude_code_version_too_old",
      },
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{
            failedMessageId: "msg_failed",
            openSwitch: vi.fn(),
            updateRuntime,
            readRuntimeUpdate: vi.fn(),
          }}
        >
          <TaskTurnFailedCard message={message} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    await user.click(screen.getByRole("button", { name: "更新 Claude Code" }));
    expect(
      await screen.findByText(
        "只有 workspace 的 owner 或管理员能更新 station 和它的运行时"
      )
    ).toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "复制 claude update" })
    ).toBeInTheDocument();
  });

  it("falls back to copy command when in-app update is unavailable (e.g. sandbox)", () => {
    const message = failedMessage({
      turnFailed: {
        reason: "failed",
        error: CLAUDE_OUTDATED_DETAIL,
        code: "claude_code_version_too_old",
      },
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch: vi.fn() }}
        >
          <TaskTurnFailedCard message={message} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(
      screen.queryByRole("button", { name: "更新 Claude Code" })
    ).not.toBeInTheDocument();
    expect(
      screen.getByRole("button", { name: "复制 claude update" })
    ).toBeInTheDocument();
  });

  it("omits recovery actions once the failure is no longer standing", () => {
    const message = failedMessage({
      turnFailed: {
        reason: "failed",
        error: CLAUDE_OUTDATED_DETAIL,
        code: "claude_code_version_too_old",
      },
    });

    render(
      <CommaI18nProvider locale="en">
        <TaskTurnFailureContext.Provider
          value={{
            failedMessageId: undefined,
            openSwitch: vi.fn(),
            updateRuntime: vi.fn(),
            readRuntimeUpdate: vi.fn(),
          }}
        >
          <TaskTurnFailedCard message={message} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    const card = screen.getByTestId("task-turn-failed");
    expect(card).toHaveAttribute("data-standing", "false");
    expect(card).not.toHaveAttribute("role");
    expect(screen.getByText("Claude Code is out of date")).toBeInTheDocument();
    expect(screen.queryByRole("button")).not.toBeInTheDocument();
  });

  it("renders localized zh-CN copy for worker_task_failure codes and hides Switch model for non-switchable billing stops", () => {
    const openSwitch = vi.fn();
    const rateLimit = failedMessage({
      turnFailed: {
        reason: "rate_limit",
        code: "worker_rate_limit",
        error: "HTTP 429",
      },
    });
    const view = render(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch }}
        >
          <TaskTurnFailedCard message={rateLimit} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(screen.getByText("触发额度或限流")).toBeInTheDocument();
    expect(
      screen.getByText(
        "模型服务暂时无法继续处理该请求（HTTP 429），发送新消息即可继续。"
      )
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "换模型" })).toBeInTheDocument();

    const credits = failedMessage({
      turnFailed: {
        reason: "failed",
        code: "worker_insufficient_credits",
        error: "",
      },
    });
    view.rerender(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch }}
        >
          <TaskTurnFailedCard message={credits} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(screen.getByText("Comma 额度已用完")).toBeInTheDocument();
    expect(
      screen.getByText("这次请求由 Comma 额度支付。补充额度或升级套餐后重试。")
    ).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "换模型" })).not.toBeInTheDocument();

    const guard = failedMessage({
      turnFailed: {
        reason: "no_result",
        code: "worker_guard_parked",
        error: "",
      },
    });
    view.rerender(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch }}
        >
          <TaskTurnFailedCard message={guard} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(screen.getByText("这一轮未返回结果")).toBeInTheDocument();
    expect(
      screen.getByText("模型回复没有继续推进，已自动停止。发送新消息即可继续。")
    ).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "换模型" })).not.toBeInTheDocument();

    const timeout = failedMessage({
      turnFailed: {
        reason: "failed",
        code: "worker_timeout",
        error: "",
      },
    });
    view.rerender(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch }}
        >
          <TaskTurnFailedCard message={timeout} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(screen.getByText("模型请求失败")).toBeInTheDocument();
    expect(
      screen.getByText("模型响应超时，已停止本次请求。发送新消息即可继续。")
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "换模型" })).toBeInTheDocument();

    const timeoutProducing = failedMessage({
      turnFailed: {
        reason: "failed",
        code: "worker_timeout_producing",
        error: "",
      },
    });
    view.rerender(
      <CommaI18nProvider locale="zh-CN">
        <TaskTurnFailureContext.Provider
          value={{ failedMessageId: "msg_failed", openSwitch }}
        >
          <TaskTurnFailedCard message={timeoutProducing} />
        </TaskTurnFailureContext.Provider>
      </CommaI18nProvider>
    );

    expect(screen.getByText("模型请求失败")).toBeInTheDocument();
    expect(
      screen.getByText(
        "模型仍在生成内容时达到单次请求时间上限，已停止本次请求。发送新消息即可继续。"
      )
    ).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "换模型" })).toBeInTheDocument();
  });
});
