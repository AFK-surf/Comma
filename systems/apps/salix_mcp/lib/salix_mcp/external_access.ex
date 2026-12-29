defmodule SalixMCP.ExternalAccess do
  @moduledoc """
  Which tools of an MCP binding an Agent may call while it answers a chat with
  outside members (`SalixAgent.ExternalChatPolicy`), and how the server learns
  which chat that is.

  An administrator sets `external_access` on the binding (the admin binding
  API, never an Agent's `mcp_manager`): the names of the tools, and a signing
  secret shared with the server. A tool is `external_safe` when it is named
  there and the server declares it read-only. A change of the binding's target
  removes the mark, so an administrator reviews the new server first. The
  secret is stored with the binding and is in no answer of the API.

  Each such call carries two headers, made here and never by the model:

    * `X-Comma-Origin`: base64url (no padding) of a JSON object with
      `tenant_id`, `provider`, `connect_id`, `chat_id`, `tool` (the one tool
      this origin is good for), `external` (`true`) and `issued_at` (Unix
      seconds);
    * `X-Comma-Origin-Signature`: `sha256=` and the lowercase hex HMAC-SHA256
      of the `X-Comma-Origin` value under the secret.

  `sender_id` is added only in a private chat, where it is the person who
  wrote the message, as the provider delivered it. A group chat, and a batch
  of several people's messages, never names one person: the server must not
  give a group what one member may see.

  Only a remote streamable HTTP server that Comma calls directly can take the
  headers for one call, so any other binding is refused, and so are a disabled
  or changed mark, a tool no longer read-only and a missing secret.
  """

  alias SalixAgent.{ExternalChatPolicy, Principal}
  alias SalixMCP.{HostedServices, Store}

  @max_tools 100
  @min_secret_bytes 32
  @refused "This tool is not available in a chat with people outside the organization."

  @doc """
  The `external_access` a binding update leaves: `:unchanged` when the update
  does not name it, `nil` to remove it, or the new value. An update without a
  secret keeps the stored one.
  """
  @spec update(map(), map() | nil) :: {:ok, :unchanged | nil | map()} | {:error, term()}
  def update(attrs, current) do
    case Map.fetch(attrs, "external_access") do
      :error -> {:ok, :unchanged}
      {:ok, nil} -> {:ok, nil}
      {:ok, %{} = access} -> put(access, current || %{})
      {:ok, _other} -> bad_request("external_access must be an object or null")
    end
  end

  defp put(access, current) do
    tools = access["tools"]
    secret = access["signing_secret"] || current["signing_secret"]

    cond do
      tools == [] ->
        {:ok, nil}

      not (is_list(tools) and length(tools) <= @max_tools and
               Enum.all?(tools, &(is_binary(&1) and String.trim(&1) != ""))) ->
        bad_request("external_access.tools must list up to #{@max_tools} tool names")

      not (is_binary(secret) and byte_size(secret) >= @min_secret_bytes) ->
        bad_request(
          "external_access.signing_secret must be at least #{@min_secret_bytes} characters"
        )

      true ->
        {:ok, %{"tools" => Enum.uniq(tools), "signing_secret" => secret}}
    end
  end

  defp bad_request(message), do: {:error, {:bad_request, message}}

  @doc "What the API answers of a binding's `external_access`: no secret."
  @spec public(map()) :: map()
  def public(%{"external_access" => %{"tools" => tools}} = binding),
    do: Map.put(binding, "external_access", %{"tools" => tools, "signing_configured" => true})

  def public(binding), do: Map.delete(binding, "external_access")

  @doc "Whether `tool` (as the server listed it) of `binding` is marked and read-only."
  @spec external_safe?(map(), map()) :: boolean()
  def external_safe?(binding, tool),
    do: read_only?(tool) and tool["name"] in (get_in(binding, ["external_access", "tools"]) || [])

  @doc "Whether the server declares `tool` read-only."
  @spec read_only?(map()) :: boolean()
  def read_only?(tool) do
    annotations = tool["annotations"] || %{}
    annotations["readOnlyHint"] == true or annotations["read_only_hint"] == true
  end

  @doc """
  The headers a call of `tool_name` carries in this round: `{:ok, nil}` for a
  round that answers no external chat, the signed origin for one that does, or
  an error when this binding or tool is not for external chats.
  """
  @spec headers(map(), String.t(), map()) :: {:ok, map() | nil} | {:error, String.t()}
  def headers(binding, tool_name, ctx) do
    cond do
      chat = ExternalChatPolicy.scope(ctx) -> signed(binding, tool_name, chat, ctx)
      ExternalChatPolicy.unbound?(ctx) -> {:error, @refused}
      # A round whose policy cannot be read calls nothing
      # (`SalixAgent.SessionToolDispatch`).
      true -> {:ok, nil}
    end
  end

  defp signed(binding, tool_name, chat, ctx) do
    tools = get_in(binding, ["connection", "discovered", "tools"]) || []

    # The secret is only in the stored record, which is also the live mark.
    with {:ok, stored} <-
           Store.get_binding(binding["tenant_id"], binding["group_id"], binding["binding_id"]),
         %{} = tool <- Enum.find(tools, &(&1["name"] == tool_name)),
         true <- stored["enabled"] != false and external_safe?(stored, tool),
         secret when is_binary(secret) <- get_in(stored, ["external_access", "signing_secret"]),
         true <- takes_headers?(stored) do
      origin =
        chat
        |> Map.take(~w(provider connect_id chat_id))
        |> Map.merge(%{
          "tenant_id" => stored["tenant_id"],
          "tool" => tool_name,
          "external" => true,
          "issued_at" => SystemsClock.system_time(:second)
        })
        |> put_sender(chat, ctx)
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      signature = :crypto.mac(:hmac, :sha256, secret, origin) |> Base.encode16(case: :lower)

      {:ok, %{"X-Comma-Origin" => origin, "X-Comma-Origin-Signature" => "sha256=" <> signature}}
    else
      _refused -> {:error, @refused}
    end
  end

  defp takes_headers?(stored) do
    with false <- HostedServices.per_requester?(stored["mcp_id"]),
         "server" <- stored["placement"],
         {:ok, definition} <- Store.get_definition(stored["mcp_id"], stored["tenant_id"]),
         {:ok, entry} <- Store.target_entry(definition, stored) do
      SalixMCP.Config.entry_kind(entry) == :remote and
        (entry["transport"] || "streamable-http") == "streamable-http"
    else
      _other -> false
    end
  end

  # The writer of a private chat's message, from the sealed origin of the turn
  # and through the chat's own connect. Nobody else's name is ever put here.
  defp put_sender(origin, %{"chat_type" => "p2p"} = chat, ctx) do
    connect_id = chat["connect_id"]

    case Principal.from_origin(SalixStore.ActingPerson.person(ctx)) do
      {:provider_user, ^connect_id, sender} -> Map.put(origin, "sender_id", sender)
      _nobody -> origin
    end
  end

  defp put_sender(origin, _group, _ctx), do: origin
end
