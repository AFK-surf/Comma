defmodule SalixAgent.Tools.CftBridge do
  @moduledoc """
  Router tools for a Team Comma Workspace (`kind: "team"`) to interact with
  its organization's Comma for Teams (CFT) swarms.

  Only exposed when the workspace is a `kind: "team"` workspace. Uses the
  server-sealed `{:comma_user, comma_user_id}` principal and delegates to the
  injected `:salix_agent, :cft_bridge_adapter_mod`, failing closed when
  unconfigured.
  """

  alias SalixAgent.Tools.AsyncPolicy

  @normal_auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()

  def defs do
    [
      {"cft.swarms",
       "List the Comma for Teams (CFT) swarms in this organization that the current team workspace owner is authorized to reach.",
       empty_schema(), &__MODULE__.swarms/2, @normal_auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"cft.send_message",
       "Send a message from this team workspace to an authorized Comma for Teams (CFT) swarm in the same organization.",
       send_message_schema(), &__MODULE__.send_message/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def swarms(_args, ctx) do
    case adapter() do
      {:ok, mod} -> answer(mod.swarms(ctx))
      {:error, reason} -> raise "cft bridge unavailable: #{inspect(reason)}"
    end
  end

  def send_message(args, ctx) do
    case adapter() do
      {:ok, mod} -> answer(mod.send_message(args, ctx))
      {:error, reason} -> raise "cft bridge unavailable: #{inspect(reason)}"
    end
  end

  defp answer({:ok, result}), do: Jason.encode!(result)
  defp answer({:error, reason}), do: raise("cft bridge rejected: #{inspect(reason)}")

  defp adapter do
    case SystemsRuntime.get_env(:salix_agent, :cft_bridge_adapter_mod) do
      mod when is_atom(mod) and not is_nil(mod) -> {:ok, mod}
      _ -> {:error, :cft_bridge_unavailable}
    end
  end

  defp empty_schema,
    do: %{"type" => "object", "additionalProperties" => false, "properties" => %{}}

  defp send_message_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["swarm_id", "content"],
      "properties" => %{
        "swarm_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128},
        "content" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_000},
        "thread_id" => %{"type" => "string", "minLength" => 1, "maxLength" => 128}
      }
    }
  end
end
