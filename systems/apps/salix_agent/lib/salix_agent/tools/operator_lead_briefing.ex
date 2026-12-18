defmodule SalixAgent.Tools.OperatorLeadBriefing do
  @moduledoc """
  `swarm.slack_lead_briefing`: the retired Operator daily briefing tool.
  Both actions (`"set_enabled"`, `"send"`) refuse and send nothing. The tool
  and its disclosure are removed with the Operator code.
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
       "Retired: Operator daily briefings are no longer sent, and every action of this tool is refused.",
       schema(), &__MODULE__.call/2, @auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  @doc false
  # Retired with the Operator daily briefing: no action sends, toggles or
  # records anything.
  def call(_args, _ctx),
    do: raise("#{@tool} is retired: Operator daily briefings are no longer sent")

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
          "description" => "Retired: every action is refused."
        },
        "connect_id" => %{
          "type" => "string",
          "description" => "Slack connect ID of this Swarm."
        },
        "enabled" => %{
          "type" => "boolean",
          "description" => "Retired; ignored."
        },
        "source_message_id" => %{
          "type" => "string",
          "description" => "Optional source_message_id when multiple person messages exist."
        },
        "items" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 15,
          "description" => "Retired; ignored.",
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
