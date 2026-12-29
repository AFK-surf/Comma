defmodule SalixAgent.ActivityEventTest do
  @moduledoc """
  Execution activities carry English fallback text (`SalixAgent.ActivityEvent`)
  and never use a tool identifier as that text. `env.exec` calls may bring a
  model-authored `description` status for the user; it must surface verbatim
  as the activity `goal` and text, both for direct calls and through the
  "call" envelope, capped in length because the call is inspected before
  dispatcher validation.
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.ActivityEvent

  @pid_key {__MODULE__, :test_pid}

  defmodule TestNotifier do
    @moduledoc false
    @behaviour SalixAgent.Notifier

    @impl true
    def notify(agent_id, event) do
      case SystemsRuntime.PersistentTerm.get({SalixAgent.ActivityEventTest, :test_pid}, nil) do
        nil -> :ok
        pid -> SystemsRuntime.Proc.send(pid, {:notified, agent_id, event})
      end

      :ok
    end
  end

  setup do
    prev_notifier = SystemsRuntime.get_env(:salix_agent, :notifier)
    SystemsRuntime.put_env(:salix_agent, :notifier, TestNotifier)
    SystemsRuntime.PersistentTerm.put(@pid_key, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase(@pid_key)

      if prev_notifier do
        SystemsRuntime.put_env(:salix_agent, :notifier, prev_notifier)
      else
        SystemsRuntime.delete_env(:salix_agent, :notifier)
      end
    end)

    :ok
  end

  defp started_activity(call) do
    :ok = ActivityEvent.tool_calls_started("agent-1", "im-conv-1", [call])
    settle_receive({:notified, "agent-1", {:activity, activity}})
    activity
  end

  for {name, call, expected} <- [
        {"a direct env.exec call surfaces its description label",
         %{
           "id" => "t1",
           "name" => "env.exec",
           "args" => %{"environment" => "e1", "command" => "ls", "description" => "Checking logs"}
         },
         %{
           "phase" => "execution",
           "goal" => "Checking logs",
           "action" => "Checking logs",
           "summary" => "Checking logs",
           "tool_name" => "env.exec"
         }},
        {"an env.exec call through the call envelope surfaces its description",
         %{
           id: "t2",
           name: "call",
           args: %{
             "tool" => "env.exec",
             "params" => %{"command" => "npm test", "description" => "Testing the app"}
           }
         },
         %{"goal" => "Testing the app", "action" => "Testing the app", "tool_name" => "env.exec"}},
        {"an env.exec call without a description keeps the generic text",
         %{
           "id" => "t3",
           "name" => "env.exec",
           "args" => %{"environment" => "e1", "command" => "ls"}
         }, %{"action" => "Running a command", "goal" => nil}},
        {"non-exec tools keep their static labels",
         %{
           "id" => "t6",
           "name" => "fs.read_file",
           "args" => %{"path" => "/notes.md", "description" => "should be ignored"}
         }, %{"action" => "Reading a file", "goal" => nil, "target" => "notes.md"}},
        {"a search names its query",
         %{
           id: "t7",
           name: "call",
           args: %{"tool" => "web.search", "params" => %{"query" => "  北京\n天气 "}}
         }, %{"target" => "北京 天气", "tool_name" => "web.search"}},
        {"a page read names the site of its first page",
         %{
           "id" => "t8",
           "name" => "web.read_pages",
           "args" => %{"urls" => ["https://www.example.com/a?b=1", "https://other.org"]}
         }, %{"target" => "example.com"}},
        {"a page read with single url names its site",
         %{
           "id" => "t8b",
           "name" => "web.read_pages",
           "args" => %{"url" => "  https://www.docs.example.org/guide  "}
         }, %{"target" => "docs.example.org"}},
        {"a page read with comma-separated urls names the first site",
         %{
           "id" => "t8c",
           "name" => "web.read_pages",
           "args" => %{"urls" => " , https://www.first.example.net/p, https://second.org"}
         }, %{"target" => "first.example.net"}},
        {"a page read with empty urls falls back to single url",
         %{
           "id" => "t8d",
           "name" => "web.read_pages",
           "args" => %{"urls" => [], "url" => "https://www.fallback.example.io/doc"}
         }, %{"target" => "fallback.example.io"}},
        {"a page read with blank url names nothing",
         %{
           "id" => "t8e",
           "name" => "web.read_pages",
           "args" => %{"url" => "   "}
         }, %{"target" => nil}},
        {"a page read with non-url string names nothing",
         %{
           "id" => "t8f",
           "name" => "web.read_pages",
           "args" => %{"urls" => ["not-a-url"]}
         }, %{"target" => nil}},
        {"a runtime file read names nothing",
         %{
           "id" => "t9",
           "name" => "fs.read_file",
           "args" => %{"path" => "/.runtime/skills/index.md"}
         }, %{"target" => nil}},
        {"other tools name nothing",
         %{
           "id" => "t10",
           "name" => "env.exec",
           "args" => %{"command" => "cat secret.txt", "path" => "secret.txt"}
         }, %{"target" => nil}}
      ] do
    test name do
      unquote(Macro.escape(call))
      |> started_activity()
      |> assert_fields(unquote(Macro.escape(expected)))
    end
  end

  for {raw, name} <- [
        {"generate_image", "image.generate"},
        {"mcp__studio__generate_image", "image.generate"},
        {"studio.image_generate", "image.generate"},
        {"video.generate", "video.generate"},
        {"mcp__studio__text_to_video", "video.generate"},
        {"mcp__voices__text_to_speech", "audio.generate"},
        {"voices.compose-music", "audio.generate"},
        {"runway.generate_video", "video.generate"},
        {"mcp__fal__text_to_image", "image.generate"},
        {"mcp__studio__generate_images", "image.generate"},
        {"mcp__studio__generate_video_v2", "video.generate"},
        {"mcp__studio__generate_video_from_text", "video.generate"},
        {"mcp__elevenlabs__elevenlabs_text_to_speech", "audio.generate"},
        {"mcp__elevenlabs__text_to_sound_effects", "audio.generate"},
        {"mcp__suno-mcp__suno_generate_music", "audio.generate"},
        {"mcp__studio__generate_video_v2_from_text", "video.generate"},
        {"mcp__studio__generate_video_status", "runtime.tool"},
        {"mcp__studio__generate_video_v2_status", "runtime.tool"},
        {"mcp__studio__generate_video_voices", "runtime.tool"},
        {"mcp__studio__generate_image_prompt", "runtime.tool"},
        {"mcp__studio__cancel_video_generation", "runtime.tool"},
        {"mcp__voices__list_voices", "fs.list_files"},
        {"mcp__voices__speech_to_text", "runtime.tool"},
        {"read_video", "fs.read_file"}
      ] do
    test "a machine's #{raw} reads as #{name}" do
      assert ActivityEvent.external_tool_name(unquote(raw)) == unquote(name)
    end
  end

  test "a plugin's tool that makes media reads as that media, running and failed" do
    call = %{"id" => "p1", "name" => "mcp.voices.text_to_speech", "args" => %{}}
    assert started_activity(call)["tool_name"] == "audio.generate"

    enveloped = %{id: "p2", name: "call", args: %{"tool" => "mcp.studio.generate_video"}}
    assert started_activity(enveloped)["tool_name"] == "video.generate"

    for name <- ["mcp.voices.speech_to_text", "mcp.studio.generate_video_status"] do
      plain = %{"id" => "p3", "name" => name, "args" => %{}}
      assert started_activity(plain)["tool_name"] == name
    end

    :ok =
      ActivityEvent.tool_calls_finished("agent-1", "im-conv-1", [
        %{"id" => "p1", "name" => "mcp.voices.text_to_speech", "error" => true}
      ])

    settle_receive({:notified, "agent-1", {:activity, failed}})
    assert %{"status" => "failed", "tool_name" => "audio.generate"} = failed
  end

  # A nil expectation means the field must be absent from the activity.
  defp assert_fields(activity, expected) do
    for {field, value} <- expected do
      if is_nil(value) do
        refute Map.has_key?(activity, field), "unexpected #{field}: #{inspect(activity)}"
      else
        assert activity[field] == value, "#{field} in #{inspect(activity)}"
      end
    end
  end

  defp thinking_activity(reasoning) do
    :ok = ActivityEvent.thinking("agent-1", "im-conv-1", reasoning)
    settle_receive({:notified, "agent-1", {:activity, activity}})
    activity
  end

  for {name, reasoning, expected} <- [
        {"thinking without reasoning keeps the bare summary", nil,
         %{
           "phase" => "thinking",
           "action" => "Thinking",
           "summary" => "Thinking",
           "summary_class" => "generic"
         }},
        {"thinking surfaces the last reasoning line as the summary",
         "First I looked at the code.\n- Now weighing the tradeoffs",
         %{
           "action" => "Thinking",
           "summary" => "Now weighing the tradeoffs",
           "summary_class" => "public"
         }},
        {"a blank reasoning tail falls back to the bare summary", "   \n  ",
         %{"summary" => "Thinking"}}
      ] do
    test name do
      unquote(reasoning)
      |> thinking_activity()
      |> assert_fields(unquote(Macro.escape(expected)))
    end
  end

  test "Activity v2 carries one complete source activation composite on every frame" do
    response_key =
      "rsp_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)

    source_message_ids = ["source-a", "source-b"]

    scope = %{
      "conversation_id" => "conv-activity-v2",
      "response_identity" => response_key,
      "source_message_ids" => source_message_ids,
      "source_messages" => [
        %{"source_message_id" => "source-a", "message_id" => "message-a"},
        %{"source_message_id" => "source-b", "message_id" => "message-b"}
      ]
    }

    :ok = ActivityEvent.thinking("agent-1", "im-conv-v2", nil, scope)
    settle_receive({:notified, "agent-1", {:activity, thinking}})

    :ok =
      ActivityEvent.tool_calls_started(
        "agent-1",
        "im-conv-v2",
        [%{"id" => "tool-v2", "name" => "fs.read_file", "args" => %{}}],
        scope
      )

    settle_receive({:notified, "agent-1", {:activity, execution}})
    :ok = ActivityEvent.idle("agent-1", "im-conv-v2", scope)
    settle_receive({:notified, "agent-1", {:activity, idle}})
    frames = [thinking, execution, idle]

    assert Enum.all?(frames, &(&1["response_key"] == response_key))
    assert Enum.all?(frames, &(&1["source_message_ids"] == source_message_ids))
    assert Enum.all?(frames, &(&1["conversation_id"] == "conv-activity-v2"))
    assert Enum.uniq(Enum.map(frames, & &1["producer_epoch"])) == [thinking["producer_epoch"]]

    sequences = Enum.map(frames, & &1["sequence"])
    assert sequences == Enum.sort(sequences)
    assert Enum.uniq(sequences) == sequences
  end

  # Every emission maintains the in-memory surface (`SalixAgent.ActivitySurface`)
  # so late subscribers (page refresh, SSE reconnect) can seed the current
  # state; the terminal idle clears its session's entry.
  test "emissions maintain the activity surface until idle clears it" do
    agent_id = SalixAgent.TestSupport.new_agent_id()

    :ok = ActivityEvent.thinking(agent_id, "im-conv-9", "Pondering the plan")

    assert [%{"phase" => "thinking", "summary" => "Pondering the plan"}] =
             SalixAgent.ActivitySurface.list_agent(agent_id)

    :ok =
      ActivityEvent.tool_calls_started(agent_id, "main", [
        %{"id" => "t1", "name" => "env.exec", "args" => %{}}
      ])

    sessions =
      agent_id |> SalixAgent.ActivitySurface.list_agent() |> Enum.map(& &1["session_id"])

    assert Enum.sort(sessions) == ["im-conv-9", "main"]

    :ok = ActivityEvent.idle(agent_id, "im-conv-9")
    assert [%{"session_id" => "main"}] = SalixAgent.ActivitySurface.list_agent(agent_id)

    :ok = ActivityEvent.idle(agent_id, "main")
    assert SalixAgent.ActivitySurface.list_agent(agent_id) == []
  end
end
