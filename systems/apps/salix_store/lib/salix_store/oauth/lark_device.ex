defmodule SalixStore.OAuth.LarkDevice do
  @moduledoc """
  A Feishu or Lark user sign-in by a device code (RFC 8628), as the official
  larksuite/cli `auth login` does: the person confirms a link in Feishu or
  Lark, and the app gets their user access token. It needs no redirect URI,
  so it works with the app a scan made (`SalixIM.Provider.Lark.Registration`),
  which has nobody in the Developer Console to register one.

  The app is the client: its App ID and App Secret authenticate both steps.
  The tokens refresh like any other sign-in of the provider
  (`SalixStore.OAuth.Adapters.Feishu.refresh/2`, `...Lark.refresh/2`).
  """

  alias SalixStore.OAuth.Adapter

  @accounts %{
    "feishu" => "https://accounts.feishu.cn",
    "lark" => "https://accounts.larksuite.com"
  }
  @api %{
    "feishu" => "https://open.feishu.cn/open-apis",
    "lark" => "https://open.larksuite.com/open-apis"
  }

  # What a member's own sign-in with the app reads for their Routine
  # (`CommaWeb.RecommendationLarkMemberSource`): messages that mention them
  # and their direct messages, the chats those are in, and calendar events
  # that wait for their answer. The names are the platform's user scopes, as
  # the official larksuite/cli asks for them.
  @routine_scopes ~w(
    search:message
    im:message.group_msg:get_as_user
    im:message.p2p_msg:get_as_user
    im:chat:read
    calendar:calendar.event:read
  )

  # A member's sign-in also asks for what the connect's own reads and edits
  # as them need (documents, wiki, meetings, Minutes, tables): the adapter's
  # `default_scopes/0` and every `on_demand_scopes/0` need. `offline_access`
  # is no scope of the app: `begin/3` adds it.
  @member_scopes Map.new(
                   [
                     {"feishu", SalixStore.OAuth.Adapters.Feishu},
                     {"lark", SalixStore.OAuth.Adapters.Lark}
                   ],
                   fn {provider, adapter} ->
                     on_demand = adapter.on_demand_scopes() |> Map.values() |> List.flatten()

                     {provider,
                      Enum.uniq(@routine_scopes ++ adapter.default_scopes() ++ on_demand) --
                        ["offline_access"]}
                   end
                 )

  # The read-only user scopes of a privacy bot's sign-in (`privacy_readonly_scopes/1`):
  # documents and their comments and media, wiki, Drive, spreadsheets, Base
  # and Minutes, read only. Nothing that writes, sends or administers. Every
  # name is one the adapter already asks for as a user scope (its default
  # sign-in or its `tables` need), checked when this module compiles: a name
  # the platform does not know makes the sign-in page refuse the whole request.
  @privacy_readonly_scopes ~w(
    docx:document:readonly
    docs:document.comment:read
    docs:document.media:download
    search:docs:read
    space:document:retrieve
    wiki:wiki:readonly
    wiki:node:read
    wiki:node:retrieve
    wiki:space:read
    wiki:space:retrieve
    drive:drive:readonly
    drive:drive.metadata:readonly
    drive:drive.search:readonly
    drive:drive:version:readonly
    sheets:spreadsheet:readonly
    bitable:app:readonly
    minutes:minutes:readonly
    minutes:minutes.basic:read
    minutes:minutes.artifacts:read
    minutes:minutes.search:read
  )

  for {provider, adapter} <- [
        {"feishu", SalixStore.OAuth.Adapters.Feishu},
        {"lark", SalixStore.OAuth.Adapters.Lark}
      ] do
    known = adapter.default_scopes() ++ Map.fetch!(adapter.on_demand_scopes(), "tables")

    case @privacy_readonly_scopes -- known do
      [] ->
        :ok

      unknown ->
        raise "#{provider} privacy scopes not offered as user scopes: #{inspect(unknown)}"
    end
  end

  @doc """
  The user scopes a member's own sign-in with an app of `provider`
  (`"feishu"` or `"lark"`) asks for: what their Routine reads, and what the
  connect's own reads and edits as them need. The app must offer every one
  as a user scope: the sign-in page refuses a request that names a scope the
  app does not offer.
  """
  @spec member_scopes(String.t()) :: [String.t()]
  def member_scopes(provider) when is_map_key(@member_scopes, provider),
    do: @member_scopes[provider]

  @doc """
  The read-only user scopes a privacy bot's sign-in asks for, the same for
  Feishu and Lark. `begin/3` adds `offline_access`.
  """
  @spec privacy_readonly_scopes(String.t()) :: [String.t()]
  def privacy_readonly_scopes(provider) when is_map_key(@accounts, provider),
    do: @privacy_readonly_scopes

  # The operations a privacy chat's Worker runs with that sign-in
  # (`privacy_readonly_api_names/1`), each with the user scopes it reads
  # with. Reads only: no write, comment, access request, media download,
  # chat, message, directory or calendar operation. Each scope is one of
  # `@privacy_readonly_scopes`, checked when this module compiles.
  @privacy_readonly_operations %{
    "fetch_doc" => ~w(docx:document:readonly wiki:node:read wiki:node:retrieve),
    "list_doc_comments" => ~w(docs:document.comment:read),
    "list_wiki_spaces" => ~w(wiki:wiki:readonly wiki:space:read wiki:space:retrieve),
    "list_wiki_nodes" => ~w(wiki:wiki:readonly wiki:node:read wiki:node:retrieve),
    "get_base" => ~w(bitable:app:readonly),
    "list_base_fields" => ~w(bitable:app:readonly),
    "list_base_records" => ~w(bitable:app:readonly),
    "get_sheet" => ~w(sheets:spreadsheet:readonly),
    "get_sheet_range" => ~w(sheets:spreadsheet:readonly),
    "get_minute" => ~w(minutes:minutes:readonly minutes:minutes.basic:read),
    "list_minutes" => ~w(minutes:minutes.search:read minutes:minutes.basic:read),
    "search_docs" => ~w(search:docs:read space:document:retrieve),
    "list_drive_files" =>
      ~w(drive:drive:readonly drive:drive.metadata:readonly space:document:retrieve)
  }

  for {operation, scopes} <- @privacy_readonly_operations,
      scope <- scopes,
      scope not in @privacy_readonly_scopes do
    raise "privacy operation #{operation} reads with #{scope}, not a privacy read-only scope"
  end

  @doc """
  The operations a privacy chat's Worker runs as the person with their
  read-only sign-in (`privacy_readonly_scopes/1`), as `<provider>.<operation>`,
  the same for Feishu and Lark.
  """
  @spec privacy_readonly_api_names(String.t()) :: [String.t()]
  def privacy_readonly_api_names(provider) when is_map_key(@accounts, provider),
    do:
      for(
        operation <- Enum.sort(Map.keys(@privacy_readonly_operations)),
        do: provider <> "." <> operation
      )

  def privacy_readonly_api_names(_provider), do: []

  @doc "The user scopes each operation of `privacy_readonly_api_names/1` reads with."
  @spec privacy_readonly_operation_scopes() :: %{String.t() => [String.t()]}
  def privacy_readonly_operation_scopes, do: @privacy_readonly_operations

  @type begun :: %{
          device_code: String.t(),
          url: String.t(),
          interval_s: pos_integer(),
          expires_in_s: pos_integer()
        }

  @doc """
  Asks for a device code for `scopes` with `app`. The answer has the link the
  person confirms in Feishu or Lark.
  """
  @spec begin(String.t(), map(), [String.t()]) :: {:ok, begun()} | {:error, term()}
  def begin(provider, app, scopes) when is_map_key(@accounts, provider) do
    with :ok <- client(app) do
      scope = Enum.uniq(scopes ++ ["offline_access"]) |> Enum.join(" ")

      case request(provider, "device_authorization_url", "/oauth/v1/device_authorization",
             form: [client_id: app["client_id"], scope: scope],
             auth: {:basic, app["client_id"] <> ":" <> app["client_secret"]}
           ) do
        {:ok, %{"device_code" => code} = body} when is_binary(code) and code != "" ->
          url = body["verification_uri_complete"] || body["verification_uri"]

          if is_binary(url) and url != "" do
            {:ok,
             %{
               device_code: code,
               url: url,
               interval_s: positive(body["interval"], 5),
               expires_in_s: positive(body["expires_in"], 240)
             }}
          else
            {:error, "#{provider} oauth: device authorization returned no link"}
          end

        {:ok, %{"error" => error}} when is_binary(error) ->
          {:error, {:device_refused, String.slice(error, 0, 64)}}

        {:ok, _body} ->
          {:error, "#{provider} oauth: device authorization returned no code"}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Asks once whether the person confirmed. `:pending` and `:slow_down` ask
  again later; `{:error, :denied | :expired}` ends the sign-in. Confirmed, it
  answers the tokens and the account as a code exchange does.
  """
  @spec poll(String.t(), map(), String.t()) ::
          {:ok, %{String.t() => map()}} | :pending | :slow_down | {:error, term()}
  def poll(provider, app, device_code)
      when is_map_key(@accounts, provider) and is_binary(device_code) do
    with :ok <- client(app) do
      case request(provider, "device_token_url", "/oauth/v3/token",
             form: [
               grant_type: "urn:ietf:params:oauth:grant-type:device_code",
               device_code: device_code,
               client_id: app["client_id"],
               client_secret: app["client_secret"]
             ]
           ) do
        {:ok, %{"access_token" => token} = body} when is_binary(token) and token != "" ->
          with {:ok, account} <- account(provider, token) do
            {:ok, %{"tokens" => tokens(body), "account" => account}}
          end

        {:ok, %{"error" => "authorization_pending"}} ->
          :pending

        {:ok, %{"error" => "slow_down"}} ->
          :slow_down

        # Throttled (HTTP 429): ask again later.
        {:error, :throttled} ->
          :slow_down

        {:ok, %{"error" => "access_denied"}} ->
          {:error, :denied}

        {:ok, %{"error" => "expired_token"}} ->
          {:error, :expired}

        {:ok, %{"error" => error}} when is_binary(error) ->
          {:error, {:device_refused, String.slice(error, 0, 64)}}

        {:ok, _body} ->
          {:error, "#{provider} oauth: token response missing access_token"}

        {:error, _} = error ->
          error
      end
    end
  end

  defp account(provider, token) do
    case Req.request(
           [
             method: :get,
             url: Adapter.endpoint(provider, "api_url", @api[provider] <> "/authen/v1/user_info"),
             auth: {:bearer, token}
           ] ++ base_options()
         ) do
      {:ok, %{status: 200, body: %{"code" => 0, "data" => %{"open_id" => open_id} = user}}}
      when is_binary(open_id) and open_id != "" ->
        {:ok,
         %{
           "provider_account_id" => open_id,
           "provider_account_name" => user["name"] || user["en_name"] || open_id,
           "metadata" => %{
             "open_id" => open_id,
             "union_id" => user["union_id"],
             "name" => user["name"],
             "email" => user["enterprise_email"] || user["email"],
             "tenant_key" => user["tenant_key"]
           }
         }}

      _ ->
        {:error, "#{provider} oauth: user info response missing open_id"}
    end
  end

  defp tokens(body),
    do: %{
      "access_token" => body["access_token"],
      "refresh_token" => body["refresh_token"],
      "token_type" => body["token_type"] || "Bearer",
      "scopes" => Adapter.split_scopes(body["scope"], ~r/\s+/),
      "expires_at" => Adapter.expires_at_ms(body["expires_in"]),
      "refresh_expires_at" => Adapter.expires_at_ms(body["refresh_token_expires_in"])
    }

  # The accounts service answers OAuth errors with a 4xx and an `error` body;
  # those are answers, not failures. Bodies can carry credentials: only safe
  # classifications leave here.
  defp request(provider, key, path, opts) do
    case Req.request(
           [method: :post, url: Adapter.endpoint(provider, key, @accounts[provider] <> path)] ++
             base_options() ++ opts
         ) do
      # Throttled, with or without a JSON body: ask again later.
      {:ok, %{status: 429}} ->
        {:error, :throttled}

      {:ok, %{status: status, body: body}} when status in 200..499 and is_map(body) ->
        {:ok, body}

      {:ok, %{status: status}} ->
        {:error, "#{provider} oauth: provider returned HTTP #{status}"}

      {:error, _} ->
        {:error, "#{provider} oauth: provider request failed"}
    end
  end

  defp base_options,
    do:
      [
        receive_timeout: 15_000,
        retry: false,
        redirect: false,
        headers: [{"accept", "application/json"}]
      ] ++ SystemsRuntime.get_env(:salix_store, :lark_device_http_options, [])

  defp client(app) do
    if Adapter.blank?(app["client_id"]) or Adapter.blank?(app["client_secret"]),
      do: {:error, "oauth: client credentials are required"},
      else: :ok
  end

  defp positive(value, _default) when is_integer(value) and value > 0, do: value
  defp positive(_value, default), do: default
end
