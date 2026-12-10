defmodule SalixAgent.Tools.Collaborations do
  @moduledoc """
  Router tools for a Comma Workspace owner's Collaborative Task invitations:
  listing invitations/active collaborations in the current Workspace domain
  (personal or Team Workspace organization) and accepting or declining a pending
  invitation on the owner's explicit instruction.

  The product adapter (`:collaboration_adapter_mod`) enforces server-sealed
  owner principal checks and domain isolation.
  """

  alias SalixAgent.Tools.AsyncPolicy

  @normal_auto_wait_seconds AsyncPolicy.normal_tool_auto_wait_seconds()

  @error_messages %{
    "owner_required" =>
      "Only the Workspace owner, writing directly in this conversation, can list or respond to Collaborative Task invitations.",
    "workspace_not_found" => "No active Comma Workspace is associated with this conversation.",
    "inactive_account" => "The Workspace owner's account is not active.",
    "not_found" =>
      "No matching Collaborative Task invitation was found in this Workspace domain.",
    "conflict" =>
      "That Collaborative Task invitation is no longer pending or its Task is already closed.",
    "forbidden" => "You do not have access to join this Collaborative Task.",
    "invalid_params" => "A required argument is missing or not valid.",
    "unavailable" => "Collaboration tools are not configured on this runtime."
  }

  def defs do
    [
      {"collaboration.list",
       "List the user's Comma Collaborative Task invitations and active collaborations in this domain (personal or current Team Workspace organization). " <>
         "Use this to find pending invitation IDs (status: invited) before calling collaboration.accept or collaboration.decline. " <>
         "Returns metadata only (collaboration_id, status, title, task_id, host, member_count, invited_at), never raw Task conversation text.",
       list_schema(), &__MODULE__.list/2, @normal_auto_wait_seconds,
       [safety: "read", roles: ["router"], runtimes: [:internal]]},
      {"collaboration.accept",
       "Accept a pending Comma Collaborative Task invitation (by collaboration_id from collaboration.list) for the user, joining them to the host's Collaborative Task. " <>
         "Only call this after the user explicitly asks or confirms to accept this invitation in the current conversation; never accept automatically or during a background wake.",
       decide_schema(), &__MODULE__.accept/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]},
      {"collaboration.decline",
       "Decline a pending Comma Collaborative Task invitation (by collaboration_id from collaboration.list) for the user. " <>
         "Only call this after the user explicitly asks or confirms to decline this invitation in the current conversation; never decline automatically or during a background wake.",
       decide_schema(), &__MODULE__.decline/2, @normal_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def list(args, ctx), do: call(:list, args, ctx)
  def accept(args, ctx), do: call(:accept, args, ctx)
  def decline(args, ctx), do: call(:decline, args, ctx)

  defp call(fun, args, ctx) do
    case adapter() do
      nil ->
        failure(:unavailable)

      mod ->
        case apply(mod, fun, [args || %{}, ctx]) do
          {:ok, %{} = result} -> Jason.encode!(result)
          {:error, reason} -> failure(reason)
        end
    end
  end

  defp adapter, do: SystemsRuntime.get_env(:salix_agent, :collaboration_adapter_mod)

  defp failure(reason) do
    code = if is_atom(reason), do: Atom.to_string(reason), else: to_string(reason)
    message = Map.get(@error_messages, code, "The collaboration action failed (#{code}).")
    body = %{"code" => code, "message" => message}
    {:tool_failure, Jason.encode!(body), code, "user_reportable", message, []}
  end

  defp list_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "status" => %{
          "type" => "string",
          "enum" => ["invited", "active", "all"],
          "description" =>
            "Optional filter: invited (pending invitations), active, or all (default)."
        }
      }
    }
  end

  defp decide_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["collaboration_id"],
      "properties" => %{
        "collaboration_id" => %{
          "type" => "string",
          "minLength" => 1,
          "maxLength" => 128,
          "description" => "The collaboration_id returned by collaboration.list."
        }
      }
    }
  end
end
