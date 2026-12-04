defmodule CommaWeb.CftBridgeTools do
  @moduledoc """
  Comma-side adapter for `SalixAgent.Tools.CftBridge` (`cft.swarms` and
  `cft.send_message`).

  Strictly enforces:
    1. Server-sealed principal `{:comma_user, comma_user_id}` (`CommaWeb.TrustedPrincipal`).
    2. Caller's Group belongs to an active `kind: "team"` Workspace with non-nil
       `org_id` and `bft_user_id` owned by that exact `comma_user_id`.
    3. Delegates to `Comma.Ports.CftBridge`, which fails closed when BFT is
       unavailable.
  """

  alias Comma.Ports.CftBridge
  alias Comma.Workspaces

  def swarms(ctx) do
    with {:ok, org_id, bft_user_id} <- authorize_team_caller(ctx),
         {:ok, swarms} <- CftBridge.list_accessible_swarms(org_id, bft_user_id) do
      {:ok, %{"status" => "ok", "swarms" => swarms}}
    end
  end

  def send_message(%{"swarm_id" => swarm_id, "content" => content} = args, ctx)
      when is_binary(swarm_id) and swarm_id != "" and is_binary(content) and content != "" do
    with {:ok, org_id, bft_user_id} <- authorize_team_caller(ctx),
         {:ok, result} <-
           CftBridge.send_to_swarm(org_id, bft_user_id, swarm_id, %{
             "content" => content,
             "thread_id" => args["thread_id"],
             "source_group_id" => ctx[:group_id],
             "source_message_id" => source_message_id(ctx, args, swarm_id, content)
           }) do
      {:ok, Map.put_new(result, "status", "sent")}
    end
  end

  def send_message(_args, _ctx), do: {:error, :invalid_cft_message}

  defp source_message_id(ctx, args, swarm_id, content) do
    cond do
      is_binary(ctx[:tool_call_id]) and ctx[:tool_call_id] != "" ->
        ctx[:tool_call_id]

      is_binary(ctx[:call_id]) and ctx[:call_id] != "" ->
        ctx[:call_id]

      is_binary(args["idempotency_key"]) and args["idempotency_key"] != "" ->
        args["idempotency_key"]

      is_binary(args["source_message_id"]) and args["source_message_id"] != "" ->
        args["source_message_id"]

      true ->
        turn_prefix =
          if is_binary(ctx[:turn_id]) and ctx[:turn_id] != "", do: ctx[:turn_id], else: "cft"

        digest =
          :crypto.hash(:sha256, "#{swarm_id}:#{args["thread_id"] || ""}:#{content}")
          |> Base.url_encode64(padding: false)
          |> binary_part(0, 16)

        "#{turn_prefix}:#{digest}"
    end
  end

  defp authorize_team_caller(ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    with {:comma_user, comma_user_id} <- CommaWeb.TrustedPrincipal.from_origin(origin),
         {:ok,
          %{
            "kind" => "team",
            "status" => "active",
            "owner_user_id" => ^comma_user_id,
            "org_id" => org_id,
            "bft_user_id" => bft_user_id
          }}
         when is_binary(org_id) and org_id != "" and is_binary(bft_user_id) and bft_user_id != "" <-
           Workspaces.get_by_group(ctx[:group_id]) do
      {:ok, org_id, bft_user_id}
    else
      _ -> {:error, :forbidden}
    end
  end
end
