defmodule SalixAgent.ScheduleContext do
  @moduledoc """
  The context provider that shows a Router its own schedules
  (`schedule.create`) after they change, so it checks a reminder it
  promises, changes or describes against the schedules that exist.

  A Router keeps reminders for many people and often changes them over a long
  conversation. `schedule.list` shows them only when the Router thinks to
  call it. In production a Router deleted a team's daily and weekly
  schedules to rebuild them, rebuilt only the daily one over the next dozen
  turns, and went on promising the weekly one.

  Its state (`known["schedules"]`) holds a digest of the listed definitions
  and the compaction boundary it saw them at. The whole list is sent when the
  digest changes, or after compaction once the Router has schedules;
  otherwise nothing. A Router that has never had a schedule is told nothing.
  A recurring schedule's firing changes no definition, so it sends nothing; a
  one-shot (`run_at`) schedule is deleted after it fires, so the next
  activation lists the schedules without it. A failed read keeps
  the state, so the next activation retries. Nothing here wakes a Session.

  Each Router activation reads the Router's own agent-owned rows through the
  schedules store (`list_by_agents/1`, indexed by `agent_id`). At most
  #{60} schedules are listed, each with its prompt cut to #{160} characters.
  """

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession

  @provider "schedules"
  @max_listed 60
  @max_prompt_chars 160

  @doc "The provider state key."
  def provider, do: @provider

  @doc """
  `{messages, state}` for the activation about to run. `known` is the
  provider state map the Session adopted last time. The state is empty when
  the provider does not apply.
  """
  def prepare(session, session_config, known) do
    previous = known[@provider] || %{}

    with true <- router?(session_config),
         agent_id when is_binary(agent_id) and agent_id != "" <- agent_id(session, session_config),
         mod when not is_nil(mod) <- SystemsRuntime.get_env(:salix_agent, :schedules_mod) do
      case list(mod, agent_id) do
        {:ok, schedules} ->
          paused? =
            SalixAgent.GroupContext.operator_paused_for_agent?(
              agent_id,
              value(session_config, :group_id)
            )

          entries =
            schedules
            |> Enum.filter(&(Map.get(&1, "receiver", "agent") == "agent"))
            |> Enum.sort_by(&{&1["created_at"] || 0, &1["id"]})
            |> Enum.map(&entry(&1, paused?))

          state =
            %{"digest" => digest(entries), "count" => length(entries)}
            |> put_present("compacted_through", compacted_through(session))

          {messages(previous, state, entries), state}

        :unavailable ->
          {[], previous}
      end
    else
      _ -> {[], %{}}
    end
  end

  defp router?(session_config) when is_map(session_config),
    do: value(session_config, :role) in ["router", :router]

  defp router?(_session_config), do: false

  defp agent_id(session, session_config) do
    value(session_config, :agent_id) ||
      if InternalSession.is_session(session),
        do: InternalSession.agent_id(session),
        else: is_map(session) && value(session, :agent_id)
  end

  defp list(mod, agent_id) do
    case mod.list_by_agents([agent_id]) do
      {:ok, schedules} when is_list(schedules) -> {:ok, Enum.filter(schedules, &is_map/1)}
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp messages(previous, state, _entries) when previous == state, do: []

  # A Router that has never had a schedule needs no list.
  defp messages(previous, %{"count" => 0}, _entries) when previous == %{}, do: []

  defp messages(_previous, _state, entries), do: [payload(entries)]

  @doc false
  def payload(entries) do
    shown = Enum.take(entries, @max_listed)
    more = length(entries) - length(shown)

    lines =
      case shown do
        [] ->
          ["You have no schedules now."]

        _ ->
          Enum.map(shown, &line/1) ++
            if(more > 0, do: ["… and #{more} more; schedule.list shows them all."], else: [])
      end

    content =
      Enum.join(
        [
          "Your schedule.create schedules now. This list replaces any earlier one in your context. " <>
            "Check it before you promise, change or describe such a reminder. " <>
            "Task and Loop schedules and the daily brief also fire but are not listed here."
          | lines
        ],
        "\n"
      )

    %{
      "runtime_message_id" => "schedules:" <> SystemsRuntime.Proc.uuid(),
      "runtime_message_type" => "runtime_guidance",
      "content_kind" => "model_context",
      "summary" => "Router schedules changed",
      "content" => content,
      "created_at" => SystemsClock.system_time(:second),
      "source_refs" => %{"providers" => [@provider]}
    }
  end

  # The definition only: a firing moves `last_run` and `updated_at`, which
  # must not resend the list.
  defp entry(schedule, operator_paused?) do
    status =
      case schedule["status"] || "active" do
        "active" when operator_paused? -> "paused_by_operator"
        other -> other
      end

    %{
      "id" => schedule["id"],
      "timing" => timing(schedule),
      "status" => status,
      "name" => schedule["name"],
      "prompt" => schedule |> Map.get("prompt", "") |> to_string() |> excerpt()
    }
  end

  defp line(entry) do
    status =
      case entry["status"] do
        "active" -> ""
        "paused_by_operator" -> " [paused (AI colleague paused)]"
        other -> " [#{other}]"
      end

    name = if is_binary(entry["name"]) and entry["name"] != "", do: " #{entry["name"]}:", else: ""
    "- #{entry["id"]} | #{entry["timing"]}#{status} |#{name} #{entry["prompt"]}"
  end

  defp timing(%{"cron" => cron} = schedule) when is_binary(cron) and cron != "",
    do: "cron `#{cron}` (#{schedule["timezone"] || "UTC"})"

  defp timing(%{"interval_minutes" => minutes}) when is_integer(minutes),
    do: "every #{minutes} min"

  defp timing(%{"run_at" => run_at}) when is_integer(run_at) do
    case DateTime.from_unix(run_at, :millisecond) do
      {:ok, at} -> "once at #{at |> DateTime.truncate(:second) |> DateTime.to_iso8601()}"
      _ -> "once"
    end
  end

  defp timing(_schedule), do: "unknown timing"

  defp excerpt(text) do
    text = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) > @max_prompt_chars,
      do: String.slice(text, 0, @max_prompt_chars) <> "…",
      else: text
  end

  defp digest(entries) do
    :crypto.hash(:sha256, Jason.encode!(entries))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  defp compacted_through(session) when InternalSession.is_session(session),
    do: InternalSession.compacted_through(session)

  defp compacted_through(session) when is_map(session), do: value(session, :compacted_through)
  defp compacted_through(_session), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp value(_map, _key), do: nil
end
