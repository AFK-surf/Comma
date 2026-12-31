defmodule CommaWeb.PersonalMeetingPort do
  @moduledoc """
  Comma-side port implementation for `SalixMeet.Ports.CommaChat`.

  Connects personal Google Meet bot lifecycle events to:
  - `Comma.PersonalMeetings` per-workspace bot settings
  - Canonical personal Meeting Tasks (`kind: "task"`, `metadata.cloud_meeting`)
  - Real-time `Comma.LiveStatuses` status projection
  - Isolated audio + transcript + summary artifact publishing into the Router
    agent's workspace (`AgentWorkspace.prepare_isolated_copy_entry/4`, no
    cross-agent blob ref sharing) so attachments bind cleanly into the Meeting Task
  """

  @behaviour SalixMeet.Ports.CommaChat

  require Logger

  alias Comma.{LiveStatuses, PersonalMeetings, Workspaces}
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixIM.{ConversationServer, Conversations, TaskConversationInput}

  @impl true
  def post(group_id, conversation_id, agent_id, idempotency_key, content) do
    ConversationServer.append_group_conversation_agent_message(
      group_id,
      conversation_id,
      agent_id,
      %{
        "content" => content,
        "client_request_id" => idempotency_key,
        "delivery_filter" => %{"participant_ids" => []}
      }
    )
  end

  @impl true
  def personal_settings(group_id, user_id) do
    PersonalMeetings.lookup_for_group(group_id, user_id)
  end

  @impl true
  def ensure_meeting_task(group_id, attrs) when is_binary(group_id) and is_map(attrs) do
    with {:ok, %{"kind" => kind} = workspace} when kind not in ["guest", "team"] <-
           Workspaces.get_by_group(group_id),
         {:ok, worker_id} <- CommaWeb.AgentManagement.workspace_task_agent(workspace) do
      router_id = present(attrs["agent_id"]) || workspace["router_agent_id"]
      owner_id = present(attrs["user_id"]) || workspace["owner_user_id"]
      meeting_id = attrs["meeting_id"]
      request_id = "cloud-meeting:" <> meeting_id
      title = present(attrs["title"]) || "Google Meet"
      lang = attrs["language"] || "en"

      initial_text =
        if Comma.Locale.zh?(lang),
          do: "正在派遣 #{attrs["bot_name"]} 加入会议…",
          else: "Sending #{attrs["bot_name"]} to join the meeting…"

      task_attrs = %{
        "client_request_id" => request_id,
        "title" => title,
        "content" => "Cloud meeting recording",
        "owner_user_id" => owner_id,
        "conversation_metadata" => %{
          "cloud_meeting" => %{
            "meeting_id" => meeting_id,
            "meet_url" => attrs["meet_url"],
            "platform" => "google_meet",
            "bot_name" => attrs["bot_name"],
            "origin" => attrs["origin"] || "direct_ui",
            "origin_conversation_id" => present(attrs["origin_conversation_id"]),
            "phase" => "joining"
          }
        },
        "schedule" => %{"schedule_id" => nil, "command" => "Cloud meeting recording"},
        "initial_message_attrs" => %{
          "actor_type" => "agent",
          "agent_id" => router_id,
          "content" => initial_text,
          "client_request_id" => request_id <> ":entry",
          "metadata" => %{"message_type" => "meeting_context"}
        }
      }

      with {:ok, id} <-
             ConversationServer.reserve_task_conversation_id(
               group_id,
               router_id,
               worker_id,
               task_attrs
             ) do
        case Conversations.get_group_conversation(group_id, id) do
          {:ok, %{"status" => "archived"}} ->
            {:ok, id}

          {:ok, _existing} ->
            {:ok, id}

          _ ->
            with {:ok, _} <-
                   TaskConversationInput.create_with_id(
                     group_id,
                     id,
                     router_id,
                     worker_id,
                     task_attrs,
                     initial_delivery: :context
                   ) do
              {:ok, id}
            end
        end
      end
    else
      _ -> {:ok, nil}
    end
  rescue
    exception ->
      Logger.warning(
        "personal meeting task creation failed group=#{group_id}: #{Exception.message(exception)}"
      )

      {:ok, nil}
  end

  @impl true
  def sync_live_status(group_id, state, phase)
      when is_binary(group_id) and is_map(state) and is_binary(phase) do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => kind, "id" => workspace_id}} when kind not in ["guest", "team"] ->
        meeting_id = state["meeting_id"] || ""

        if meeting_id != "" do
          key = "meeting:" <> meeting_id
          lang = get_in(state, ["comma_ref", "language"]) || "en"
          bot_name = present(state["bot_name"]) || "Comma"
          title = truncate(present(state["title"]) || "Google Meet", 80)
          task_id = present(get_in(state, ["comma_ref", "task_conversation_id"]))

          if phase in ~w(done failed cancelled) do
            _ =
              LiveStatuses.end_status(group_id, %{
                "key" => key,
                "outcome" => phase,
                "title" => title,
                "subtitle" => live_subtitle(phase, bot_name, lang),
                "dismiss_after_seconds" => 15
              })
          else
            _ =
              LiveStatuses.upsert(
                workspace_id,
                group_id,
                %{
                  "key" => key,
                  "category" => "progress",
                  "status" => "active",
                  "accent" => if(phase == "in_meeting", do: "green", else: "brand"),
                  "title" => title,
                  "subtitle" => live_subtitle(phase, bot_name, lang),
                  "compact_label" => live_compact(phase, lang),
                  "ttl_minutes" => 240,
                  "stale_minutes" => 30
                },
                conversation_id: task_id
              )
          end

          sync_meeting_task(group_id, task_id, state, phase)
        end

        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp sync_meeting_task(_group_id, nil, _state, _phase), do: :ok

  defp sync_meeting_task(group_id, task_id, state, phase) do
    case Conversations.get_group_conversation(group_id, task_id) do
      {:ok, %{"status" => status}} when status in ["archived", "deleted"] ->
        :ok

      {:ok, conversation} ->
        conv_status = conversation["status"]
        metadata = if is_map(conversation["metadata"]), do: conversation["metadata"], else: %{}
        cloud = if is_map(metadata["cloud_meeting"]), do: metadata["cloud_meeting"], else: %{}

        updated_cloud =
          cloud
          |> Map.put("phase", phase)
          |> maybe_put_present("meeting_id", present(state["meeting_id"]))

        updates = %{"metadata" => Map.put(metadata, "cloud_meeting", updated_cloud)}

        updates =
          case terminal_task_status(phase) do
            nil when conv_status == "failed" and phase == "joining" ->
              Map.put(updates, "status", "active")

            nil ->
              updates

            task_status ->
              Map.put(updates, "status", task_status)
          end

        _ = ConversationServer.update_group_conversation(group_id, task_id, updates)
        :ok

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp terminal_task_status("done"), do: "completed"
  defp terminal_task_status("failed"), do: "failed"
  defp terminal_task_status("cancelled"), do: "cancelled"
  defp terminal_task_status(_phase), do: nil

  defp maybe_put_present(map, _key, nil), do: map
  defp maybe_put_present(map, key, value), do: Map.put(map, key, value)

  @impl true
  def publish_artifacts(meeting_id, state, artifacts)
      when is_binary(meeting_id) and is_map(state) and is_map(artifacts) do
    router_id = present(get_in(state, ["comma_ref", "agent_id"]))
    meeting_agent_id = present(state["meeting_agent_id"])

    if is_nil(router_id) do
      {:ok, []}
    else
      dir = "/artifacts/meetings/" <> meeting_id
      stem = artifact_stem(state, meeting_id)

      writes =
        []
        |> maybe_add_text_write(dir <> "/" <> stem <> ".summary.md", artifacts["summary_md"])
        |> maybe_add_text_write(
          dir <> "/" <> stem <> ".transcript.txt",
          artifacts["transcript_txt"]
        )
        |> maybe_add_text_write(
          dir <> "/" <> stem <> ".transcript.json",
          artifacts["transcript_json"]
        )

      case prepare_writes(router_id, writes) do
        {:ok, prepared_events, prepared_paths} ->
          case maybe_prepare_audio_copy(
                 meeting_agent_id,
                 router_id,
                 state,
                 artifacts["retain_audio"] == true,
                 dir <> "/" <> stem <> ".ogg"
               ) do
            {:ok, audio_events, audio_paths} ->
              all_events = prepared_events ++ audio_events
              all_paths = prepared_paths ++ audio_paths

              case all_events do
                [] ->
                  {:ok, []}

                events ->
                  case AgentActor.commit_workspace_operation(
                         router_id,
                         "cloud-meeting-artifacts:" <> meeting_id,
                         %{"meeting_id" => meeting_id},
                         events
                       ) do
                    {:ok, _} ->
                      {:ok,
                       Enum.map(all_paths, fn path ->
                         %{"type" => "file", "path" => path, "file_name" => Path.basename(path)}
                       end)}

                    {:error, reason} ->
                      if provably_uncommitted_commit_error?(reason) do
                        Enum.each(all_events, &AgentWorkspace.discard_prepared_write/1)
                      end

                      Logger.warning(
                        "personal meeting artifact commit failed #{meeting_id}: #{inspect(reason)}"
                      )

                      {:error, reason}
                  end
              end

            {:error, reason} ->
              Enum.each(prepared_events, &AgentWorkspace.discard_prepared_write/1)

              Logger.warning(
                "personal meeting audio copy failed #{meeting_id}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          Logger.warning(
            "personal meeting artifact prepare failed #{meeting_id}: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  rescue
    exception ->
      Logger.warning(
        "personal meeting artifact publish exception #{meeting_id}: #{Exception.message(exception)}"
      )

      {:error, {:publish_artifacts_exception, Exception.message(exception)}}
  end

  defp maybe_add_text_write(writes, path, body) when is_binary(body) do
    if String.trim(body) != "", do: writes ++ [{path, body}], else: writes
  end

  defp maybe_add_text_write(writes, _path, _body), do: writes

  defp prepare_writes(agent_id, writes) do
    Enum.reduce_while(writes, {:ok, [], []}, fn {path, body}, {:ok, events, paths} ->
      case AgentWorkspace.prepare_managed_write(agent_id, path, body) do
        {:ok, event} ->
          {:cont, {:ok, events ++ [event], paths ++ [path]}}

        {:error, reason} ->
          Enum.each(events, &AgentWorkspace.discard_prepared_write/1)
          {:halt, {:error, reason}}
      end
    end)
  end

  defp provably_uncommitted_commit_error?(:uuid_mismatch), do: true
  defp provably_uncommitted_commit_error?(:hash_mismatch), do: true
  defp provably_uncommitted_commit_error?(:destination_exists), do: true
  defp provably_uncommitted_commit_error?(:precondition_failed), do: true
  defp provably_uncommitted_commit_error?({:bad_request, _}), do: true
  defp provably_uncommitted_commit_error?(:missing_source), do: true
  defp provably_uncommitted_commit_error?(_reason), do: false

  defp maybe_prepare_audio_copy(meeting_agent_id, router_id, state, true, dst_path)
       when is_binary(meeting_agent_id) and is_binary(router_id) do
    case present(get_in(state, ["artifacts", "audio", "path"])) do
      nil ->
        {:ok, [], []}

      audio_path ->
        case AgentWorkspace.entry(meeting_agent_id, audio_path) do
          {:error, :not_found} ->
            {:ok, [], []}

          {:ok, entry} ->
            case AgentWorkspace.prepare_isolated_copy_entry(
                   meeting_agent_id,
                   router_id,
                   dst_path,
                   entry
                 ) do
              {:ok, event} -> {:ok, [event], [dst_path]}
              {:error, :not_found} -> {:ok, [], []}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp maybe_prepare_audio_copy(_meeting_agent_id, _router_id, _state, _retain, _dst_path),
    do: {:ok, [], []}

  defp artifact_stem(state, meeting_id) do
    raw =
      present(get_in(state, ["summary", "title"])) ||
        present(state["title"]) ||
        meeting_id

    slug =
      raw
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9\p{Han}]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, 48)

    if slug == "", do: meeting_id, else: slug
  end

  defp live_subtitle(phase, bot_name, lang),
    do: localized_live_subtitle(phase, bot_name, Comma.Locale.zh?(lang))

  defp localized_live_subtitle("joining", bot_name, true),
    do: truncate("#{bot_name} 正在加入会议", 100)

  defp localized_live_subtitle("joining", bot_name, false),
    do: truncate("#{bot_name} is joining", 100)

  defp localized_live_subtitle("waiting_room", bot_name, true),
    do: truncate("#{bot_name} 正在等待准入", 100)

  defp localized_live_subtitle("waiting_room", bot_name, false),
    do: truncate("#{bot_name} waiting for host", 100)

  defp localized_live_subtitle("in_meeting", bot_name, true),
    do: truncate("#{bot_name} 正在录制会议", 100)

  defp localized_live_subtitle("in_meeting", bot_name, false),
    do: truncate("#{bot_name} recording", 100)

  defp localized_live_subtitle("processing", _bot_name, true), do: "正在生成会议纪要"
  defp localized_live_subtitle("processing", _bot_name, false), do: "Preparing meeting notes"
  defp localized_live_subtitle("done", _bot_name, true), do: "会议纪要已生成"
  defp localized_live_subtitle("done", _bot_name, false), do: "Meeting notes ready"
  defp localized_live_subtitle("cancelled", _bot_name, true), do: "会议已取消"
  defp localized_live_subtitle("cancelled", _bot_name, false), do: "Meeting cancelled"
  defp localized_live_subtitle("failed", _bot_name, true), do: "未能完成会议录制"
  defp localized_live_subtitle("failed", _bot_name, false), do: "Meeting recording failed"
  defp localized_live_subtitle(_phase, bot_name, _zh?), do: truncate(bot_name, 100)

  defp live_compact(phase, lang), do: localized_live_compact(phase, Comma.Locale.zh?(lang))

  defp localized_live_compact("joining", true), do: "加入中"
  defp localized_live_compact("joining", false), do: "Joining"
  defp localized_live_compact("waiting_room", true), do: "等待准入"
  defp localized_live_compact("waiting_room", false), do: "Lobby"
  defp localized_live_compact("in_meeting", true), do: "录制中"
  defp localized_live_compact("in_meeting", false), do: "Recording"
  defp localized_live_compact("processing", true), do: "整理中"
  defp localized_live_compact("processing", false), do: "Notes"
  defp localized_live_compact(_phase, _zh?), do: "Meet"

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_), do: nil

  defp truncate(str, max) when is_binary(str) do
    if String.length(str) <= max, do: str, else: String.slice(str, 0, max)
  end
end
