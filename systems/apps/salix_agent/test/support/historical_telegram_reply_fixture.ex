defmodule SalixAgent.HistoricalTelegramReplyFixture do
  require SystemsRuntime.Proc

  @moduledoc """
  Deterministic provider for replaying an old Telegram reply through the real
  runtime before switching to the live model. Owns the provider response format;
  the E2E asserts captured delivery and settled state, not generated transcripts.
  """
  @behaviour SalixAgent.LLM

  @impl true
  def complete(_messages, _tools) do
    capture_pid = SystemsRuntime.fetch_env!(:salix_agent, :live_llm_test_capture_pid)
    owner_ref = SystemsRuntime.Proc.monitor(capture_pid)

    SystemsRuntime.Proc.send(
      capture_pid,
      {:historical_reply_request, SystemsRuntime.Proc.self()}
    )

    SystemsRuntime.Proc.receive do
      {:historical_reply, response} ->
        SystemsRuntime.Proc.demonitor(owner_ref, [:flush])
        response

      {:DOWN, ^owner_ref, :process, ^capture_pid, _reason} ->
        raise "test process exited before replaying the earlier Telegram response"
    end
  end

  def respond(pid, id, args) do
    SystemsRuntime.Proc.send(
      pid,
      {:historical_reply, {:assistant, "", [%{id: id, name: "call", args: args}]}}
    )
  end

  def finish(pid) do
    SystemsRuntime.Proc.send(
      pid,
      {:historical_reply,
       {:assistant, "", [%{id: "historical-end", name: "end_turn", args: %{"outcome" => "done"}}]}}
    )
  end
end
