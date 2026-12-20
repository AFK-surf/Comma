defmodule SalixAgent.InternalSessionStoreWithSessionTest do
  @moduledoc """
  A reader outside the session actor loads the whole state into the kernel.
  `with_session/3` releases it when the reader is done, so a long-lived process
  that reads once and then idles does not keep the state resident until its
  next collection.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{InternalAgentRuntime, InternalSession, InternalSessionStore}

  @session_id "ses1_0000000000000009101"

  setup do
    previous = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :s3_backend, previous) end)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)

    {:ok, _session} =
      SalixAgent.TestSupport.SessionFixture.commit(agent_id, @session_id, [
        %{"type" => "session_created", "session_id" => @session_id},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => @session_id,
          "message_id" => 1,
          "content" => "hello"
        },
        %{
          "type" => "assistant",
          "session_id" => @session_id,
          "message_id" => 2,
          "content" => "hi"
        },
        %{"type" => "ack", "session_id" => @session_id, "last_ack_message_id" => 2}
      ])

    %{agent_id: agent_id}
  end

  test "returns the reader's value and releases the state", %{agent_id: agent_id} do
    assert {:ok, 2} =
             InternalSessionStore.with_session(agent_id, @session_id, fn session ->
               {:ok, InternalSession.last_ack_message_id(session)}
             end)
  end

  test "releases the state when the reader raises", %{agent_id: agent_id} do
    assert_raise RuntimeError, "reader failed", fn ->
      InternalSessionStore.with_session(agent_id, @session_id, fn _session ->
        raise "reader failed"
      end)
    end
  end

  test "passes a missing session through as the read error", %{agent_id: agent_id} do
    assert {:error, :not_found} =
             InternalSessionStore.with_session(agent_id, "ses1_0000000000000009102", fn _ ->
               flunk("the reader must not run")
             end)
  end

  test "runtime readers answer from a released state", %{agent_id: agent_id} do
    assert {:ok, %{"session_id" => @session_id}} =
             InternalAgentRuntime.get_session_summary(agent_id, @session_id)

    assert {:ok, %{"message_count" => 2}} =
             InternalAgentRuntime.session_status(agent_id, @session_id)
  end

  test "InternalSessionActor.format_status/1 redacts session handles and checkpoints" do
    handle = InternalSession.open(%{secret: "secret-session-payload"})

    revision = %InternalSessionStore.Revision{
      cursor: handle,
      state: handle,
      revision: 7,
      pending: %{marker: "secret-pending"}
    }

    actor_state = %SalixAgent.InternalSessionActor{
      agent_id: "agt_1",
      session_id: @session_id,
      revision: revision,
      session_checkpoint: %{secret: "secret-checkpoint"},
      pending_llm: %{secret: "secret-llm"},
      control_prefetch: {:done, %{secret: "secret-prefetch"}}
    }

    formatted = SalixAgent.InternalSessionActor.format_status(%{state: actor_state})
    redacted_text = inspect(formatted)

    assert formatted.state.revision == %{
             revision: 7,
             pending: true,
             state: :redacted,
             cursor: :redacted
           }

    assert formatted.state.session_checkpoint == :redacted
    assert formatted.state.pending_llm == :redacted
    assert formatted.state.control_prefetch == :redacted
    refute redacted_text =~ "secret-session-payload"
    refute redacted_text =~ "secret-pending"
    refute redacted_text =~ "secret-checkpoint"
    refute redacted_text =~ "secret-llm"
    refute redacted_text =~ "secret-prefetch"
  end
end
