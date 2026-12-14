defmodule SalixAgent.Tools.OperatorLeadBriefing do
  @moduledoc """
  `swarm.slack_lead_briefing`: Operator-only Router tool for managing and
  sending the direct lead's private Slack daily briefing.

  Disclosed only to the Router of a `"standard"` CFT Swarm marked `operator`
  (`SalixAgent.RoundConfig`, `SalixAgent.ToolDisclosure`).

  Two actions:

    * `"set_enabled"` (`connect_id`, `enabled`): the sole persistent toggle
      (default `false`, stored in a `CasRecord`). Only admitted during a
      direct lead's own private chat turn (`asking_people` + `private_chat?` +
      server-side lead email verification).
    * `"send"` (`connect_id`, `items`): sends one concise private Slack DM
      exclusively to the Swarm's direct lead (resolved server-side from
      `project.operator_lead_user_id`), after verifying every item's live root
      and trusted `last_ts` against the ClickHouse mirror and checking
      recurrence counts (`>= 3` independent occurrences on live enabled-channel
      roots). Admitted only when the full activation is either:
      1) a pure `operator_digest_schedule` turn for this Swarm (Mon–Thu in the
         schedule's timezone, when `enabled == true`, with atomic daily claim
         and receipt settlement), or
      2) the direct lead's own private chat turn (manual on-demand briefing,
         isolated from the daily automatic claim and `enabled` flag).
  """

  alias SalixAgent.Tools.{AsyncPolicy, CrossSwarmAsk}

  @tool "swarm.slack_lead_briefing"
  @auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()

  @doc "The tool's name."
  def tool_name, do: @tool

  @doc "True when `group` is a standard CFT Swarm marked as an AI colleague (`operator`)."
  def offered?(%{} = group),
    do: CrossSwarmAsk.standard_swarm?(group) and group["operator"] == true

  def offered?(_group), do: false

  @doc "Live control-group check used by RoundConfig refresh and tool admission."
  def offered_in?(tenant_id, group_id)
      when is_binary(tenant_id) and tenant_id != "" and is_binary(group_id) and group_id != "" do
    case SalixAgent.GroupContext.get(group_id, tenant_id) do
      {:ok, %{} = group} -> offered?(group)
      _other -> false
    end
  end

  def offered_in?(_tenant_id, _group_id), do: false

  def defs do
    [
      {@tool,
       "Manage or send your direct lead's private Slack daily briefing. " <>
         "action=\"set_enabled\" toggles automatic Mon–Thu daily briefings (only from your direct lead's own private chat message). " <>
         "action=\"send\" delivers one concise private Slack DM exclusively to your direct lead after server-side verification of live mirror roots, trusted last_ts deduplication, and >=3 independent recurrence counts (only during a pure Daily review schedule turn on Mon–Thu when enabled, or on your direct lead's own private request). " <>
         "Note: the model groups semantically related threads for recurrence; the server verifies live enabled-channel roots, >=3 independent occurrences, and delivery eligibility.",
       schema(), &__MODULE__.call/2, @auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  @doc false
  def call(args, ctx) when is_map(args) and is_map(ctx) do
    action = text(args["action"])
    connect_id = text(args["connect_id"])

    unless connect_id != "",
      do: raise("'connect_id' is required")

    group_id = admit_operator_router!(ctx)

    case action do
      "set_enabled" ->
        handle_set_enabled(args, ctx, group_id, connect_id)

      "send" ->
        handle_send(args, ctx, group_id, connect_id)

      _other ->
        raise("'action' must be \"set_enabled\" or \"send\"")
    end
  end

  defp handle_set_enabled(args, ctx, group_id, connect_id) do
    unless is_boolean(args["enabled"]),
      do: raise("'enabled' must be a boolean")

    {principal, _origin} = require_private_person_turn!(ctx, text(args["source_message_id"]))

    request = %{
      "tenant_id" => text(ctx[:tenant_id]),
      "group_id" => group_id,
      "connect_id" => connect_id,
      "requester_principal" => principal,
      "enabled" => args["enabled"]
    }

    case adapter().set_briefing_enabled(request) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise refusal(reason)
    end
  end

  defp handle_send(args, ctx, group_id, connect_id) do
    items = args["items"]

    unless is_list(items) and items != [],
      do: raise("'items' must be a non-empty list")

    base = %{
      "tenant_id" => text(ctx[:tenant_id]),
      "group_id" => group_id,
      "agent_id" => text(ctx[:agent_id]),
      "connect_id" => connect_id,
      "items" => items
    }

    request =
      case pure_digest_schedule_origin(ctx, group_id) do
        {:ok, origin} ->
          Map.merge(base, %{
            "mode" => "digest_schedule",
            "digest_origin" => origin
          })

        :not_pure_digest ->
          {principal, _origin} =
            require_private_person_turn!(ctx, text(args["source_message_id"]))

          Map.merge(base, %{
            "mode" => "manual_lead",
            "requester_principal" => principal
          })
      end

    case adapter().send_lead_briefing(request) do
      {:ok, result} -> Jason.encode!(result)
      {:error, reason} -> raise refusal(reason)
    end
  end

  @doc """
  Returns `{:ok, origin}` only when the FULL activation has a single origin and
  it is the sealed `operator_digest_schedule` origin for `group_id` and this
  Router `agent_id`. Any mixed input (another message, task, or person) returns
  `:not_pure_digest`.
  """
  @spec pure_digest_schedule_origin(map(), String.t()) :: {:ok, map()} | :not_pure_digest
  def pure_digest_schedule_origin(ctx, group_id) when is_map(ctx) and is_binary(group_id) do
    agent_id = text(ctx[:agent_id])
    origins = activation_origins(ctx)
    source_ids = activation_source_ids(ctx)

    with [origin] <- origins,
         true <- origin["provider"] == "operator_digest_schedule",
         true <- text(origin["group_id"]) == group_id,
         true <- agent_id == "" or text(origin["agent_id"]) == agent_id,
         true <- length(source_ids) <= 1 do
      {:ok, origin}
    else
      _ -> :not_pure_digest
    end
  end

  defp activation_origins(ctx) do
    case ctx[:trusted_origins] || ctx["trusted_origins"] do
      list when is_list(list) and list != [] -> Enum.filter(list, &is_map/1)
      _ -> List.wrap(SalixStore.ActingPerson.origin(ctx))
    end
  end

  defp activation_source_ids(ctx) do
    ids =
      ctx[:activation_source_message_ids] || ctx["activation_source_message_ids"] ||
        ctx[:source_message_ids] || ctx["source_message_ids"] || []

    ids
    |> List.wrap()
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp require_private_person_turn!(ctx, source_message_id) do
    if length(activation_source_ids(ctx)) > 1 do
      raise "#{@tool} refused (mixed_activation): this turn mixes multiple input sources"
    end

    people =
      case CrossSwarmAsk.asking_people(ctx) do
        [_ | _] = people ->
          people

        [] ->
          raise "#{@tool} is only for your direct lead's private message or a pure Daily review schedule turn"

        :not_people ->
          raise "#{@tool} refused (mixed_activation): this turn mixes schedule/system input with other messages"
      end

    {principal, origin} = CrossSwarmAsk.pick(@tool, people, source_message_id)

    unless private_chat?(origin),
      do: raise("#{@tool} refused (not_private): only your direct lead's private chat is allowed")

    {principal, origin}
  end

  defp admit_operator_router!(ctx) do
    unless text(ctx[:role]) == "router", do: raise("#{@tool} is only for a Swarm's Router")

    group_id = text(ctx[:group_id])

    if offered_in?(text(ctx[:tenant_id]), group_id) do
      group_id
    else
      raise "#{@tool} is not available in this Swarm"
    end
  end

  defp private_chat?(%{"provider" => "slack"} = origin),
    do: text(get_in(origin, ["provider_context", "channel_type"])) == "im"

  defp private_chat?(%{"provider" => provider} = origin) when provider in ["feishu", "lark"],
    do: text(get_in(origin, ["provider_context", "chat_type"])) == "p2p"

  defp private_chat?(_origin), do: false

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :operator_digest_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> mod
      _ -> raise "#{@tool} is not available here"
    end
  end

  defp refusal(:not_lead),
    do: "#{@tool} refused (not_lead): only your direct lead may perform this action"

  defp refusal(:briefing_disabled),
    do: "#{@tool} refused (briefing_disabled): automatic daily lead briefing is disabled"

  defp refusal(:outside_mon_thu_window),
    do:
      "#{@tool} refused (outside_mon_thu_window): automatic daily lead briefing runs only Monday through Thursday in the schedule's time zone"

  defp refusal(:already_delivered_today),
    do: "#{@tool} skipped (already_delivered_today): today's automatic briefing was already sent"

  defp refusal(:in_flight),
    do: "#{@tool} refused (in_flight): today's automatic briefing is already in flight"

  defp refusal(:pending_verification),
    do:
      "#{@tool} refused (pending_verification): a prior send attempt had an uncertain outcome; do not resend automatically"

  defp refusal(:no_eligible_items),
    do: "#{@tool} refused (no_eligible_items): no items passed server-side verification"

  defp refusal(:recurrence_threshold_not_met),
    do:
      "#{@tool} refused (recurrence_threshold_not_met): recurrence items require >= 3 independent verified live roots (>= 7200s apart per channel)"

  defp refusal(:lead_unreachable),
    do: "#{@tool} failed (lead_unreachable): could not resolve the direct lead's Slack user"

  defp refusal(:lead_not_internal),
    do:
      "#{@tool} refused (lead_not_internal): direct lead Slack account failed live internal_only audience verification"

  defp refusal({:receipt_read_failed, reason}),
    do:
      "#{@tool} failed (receipt_read_failed): could not read prior delivery receipts (#{inspect(reason)})"

  defp refusal(:receipt_capacity_exceeded),
    do:
      "#{@tool} refused (receipt_capacity_exceeded): too many unverified pending_verification receipts; resolve pending items before sending more"

  defp refusal(:coverage_incomplete),
    do:
      "#{@tool} refused (coverage_incomplete): mirror or task coverage was incomplete for the requested channel(s), so delivery cannot be verified"

  defp refusal(reason), do: "#{@tool} failed: #{inspect(reason)}"

  defp text(nil), do: ""
  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_atom(value), do: value |> Atom.to_string() |> String.trim()
  defp text(_value), do: ""

  defp schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["action", "connect_id"],
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => ["set_enabled", "send"],
          "description" =>
            "Toggle automatic Mon–Thu daily briefing or send one verified briefing."
        },
        "connect_id" => %{
          "type" => "string",
          "description" => "Slack connect ID of this Swarm."
        },
        "enabled" => %{
          "type" => "boolean",
          "description" => "Required when action=\"set_enabled\"."
        },
        "source_message_id" => %{
          "type" => "string",
          "description" => "Optional source_message_id when multiple person messages exist."
        },
        "items" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 15,
          "description" => "Required when action=\"send\": briefing items verified server-side.",
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ["kind", "dedupe_key", "summary"],
            "properties" => %{
              "kind" => %{
                "type" => "string",
                "enum" => ["commitment", "recurrence", "rule_change"]
              },
              "dedupe_key" => %{
                "type" => "string",
                "description" => "Canonical key slack:<channel_id>:<root_ts>."
              },
              "summary" => %{
                "type" => "string",
                "description" => "Concise plain-language summary (truncated server-side)."
              },
              "needs_verification" => %{"type" => "boolean"},
              "recurrence_dedupe_keys" => %{
                "type" => "array",
                "maxItems" => 20,
                "items" => %{"type" => "string"},
                "description" =>
                  "Required when kind=\"recurrence\": candidate root dedupe_keys verified server-side for >= 3 independent occurrences."
              }
            }
          }
        }
      }
    }
  end
end
