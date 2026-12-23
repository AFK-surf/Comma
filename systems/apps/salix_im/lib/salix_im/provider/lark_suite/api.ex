defmodule SalixIM.Provider.LarkSuite.API do
  @moduledoc """
  Narrow Req-based adapter for the Feishu and Lark OpenAPI surface used by Salix IM.

  Feishu does not publish an Elixir server SDK. The official
  [larksuite/cli](https://github.com/larksuite/cli) is a Go executable with a
  user-facing credential store, not an embeddable Elixir server library. Its IM
  contracts are still used as a conformance reference for bot/user identity,
  bounded pagination, sender-name opt-in, safe resource paths, and retry/error
  behavior. Keeping the required HTTP surface here makes that handwritten
  boundary replaceable and keeps provider/tool code free of raw protocol
  details.
  """

  alias SalixIM.Ports.ProviderAppStore

  @read_retries 2
  @resource_receive_timeout_ms 120_000
  @default_token_ttl_seconds 3_600
  @token_expiry_skew_seconds 60
  @token_rejection_codes [99_991_661, 99_991_663, 99_991_665, 99_991_677]

  def init_cache(region) do
    table =
      SystemsRuntime.ETS.new(region.token_cache_table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    :ok = region.app_availability.create_cache()
    {:ok, %{token_cache_table: table}}
  end

  def as_user(connect, user_access_token) when is_map(connect) and is_binary(user_access_token),
    do: Map.put(connect, "user_access_token", user_access_token)

  def tenant_access_token(%{"user_access_token" => token}, _region)
      when is_binary(token) and token != "",
      do: {:ok, token}

  # A member connect (`member_only`, `SalixIM.Provider`) acts only as its
  # member. Without the member's token it has no identity: it never falls
  # back to an app token, its app id, or a key made from the app's secret,
  # even where the tenant has an app.
  def tenant_access_token(%{"member_only" => true}, region),
    do: {:error, member_only_error(region)}

  def tenant_access_token(%{"tenant_access_token" => token}, _region)
      when is_binary(token) and token != "",
      do: {:ok, token}

  def tenant_access_token(connect, region) when is_map(connect) do
    with {:ok, app} <- tenant_app(connect, region),
         app_id <- app_id_for(connect, app),
         app_secret <- str(app["app_secret"]),
         :ok <- ensure_value(app_id, "#{region.product} app id is not configured"),
         :ok <- ensure_value(app_secret, "#{region.product} app secret is not configured") do
      cached_tenant_access_token(connect, app_id, app_secret, region)
    end
  end

  def app_id(%{"member_only" => true}, region), do: {:error, member_only_error(region)}

  def app_id(connect, region) when is_map(connect) do
    with {:ok, app} <- tenant_app(connect, region),
         app_id <- app_id_for(connect, app),
         :ok <- ensure_value(app_id, "#{region.product} app id is not configured"),
         do: {:ok, app_id}
  end

  def resource_ref_signing_key(%{"member_only" => true} = connect, region) do
    tenant_id = str(connect["tenant_id"])
    group_id = str(connect["group_id"])
    connect_id = str(connect["connect_id"])

    with true <- tenant_id != "" and group_id != "" and connect_id != "",
         {:ok, key} <- SalixStore.Crypto.derived_key("lark-member-resource-ref-v1") do
      input =
        region.resource_ref_key_domain <>
          <<0>> <>
          "member" <>
          <<0>> <>
          tenant_id <>
          <<0>> <>
          group_id <>
          <<0>> <>
          connect_id

      {:ok, :crypto.mac(:hmac, :sha256, key, input)}
    else
      false ->
        {:error,
         "#{region.product} member resource_ref signing requires non-empty tenant_id, group_id, and connect_id"}

      {:error, _reason} ->
        {:error, "#{region.product} member resource_ref signing secret is not configured"}
    end
  end

  def resource_ref_signing_key(connect, region) when is_map(connect) do
    with {:ok, app} <- tenant_app(connect, region),
         app_id <- app_id_for(connect, app),
         app_secret <- str(app["app_secret"]),
         :ok <- ensure_value(app_id, "#{region.product} app id is not configured"),
         :ok <- ensure_value(app_secret, "#{region.product} app secret is not configured") do
      {:ok,
       :crypto.mac(
         :hmac,
         :sha256,
         app_secret,
         region.resource_ref_key_domain <> <<0>> <> app_id
       )}
    end
  end

  defp member_only_error(region),
    do:
      "#{region.provider}-member acts only as the member who signed in, and this call has no member identity"

  def reset_token_cache(region) do
    case SystemsRuntime.ETS.whereis(region.token_cache_table) do
      :undefined -> :ok
      table -> SystemsRuntime.ETS.delete_all_objects(table)
    end

    :ok
  end

  def get(connect, path, params \\ %{}, region),
    do:
      request(connect, :get, path, [params: compact(params), read_retries: @read_retries], region)

  def post(connect, path, body, region) do
    result = request(connect, :post, path, [json: body], region)
    SalixIM.MentionReplyLatency.provider_post(region.provider, connect, path, result)
    result
  end

  def post_read(connect, path, body, region),
    do:
      request(
        connect,
        :post,
        path,
        [json: body, read_retries: @read_retries, safe_retry: true],
        region
      )

  def put(connect, path, body, region), do: request(connect, :put, path, [json: body], region)

  def patch(connect, path, body, region), do: request(connect, :patch, path, [json: body], region)

  def delete(connect, path, region), do: request(connect, :delete, path, region)

  def delete(connect, path, body, region),
    do: request(connect, :delete, path, [json: body], region)

  def upload_image(connect, filename, stream, size, region) do
    fields = %{
      image_type: "message",
      image: {stream, filename: Path.basename(filename), size: size}
    }

    request(
      connect,
      :post,
      "/im/v1/images",
      [form_multipart: fields, plugins: [SalixIM.Multipart]],
      region
    )
    |> extract_key("image_key", "#{region.product} image upload response missing image_key")
  end

  def upload_file(connect, filename, stream, size, region) do
    fields = %{
      file_type: file_type(filename),
      file_name: Path.basename(filename),
      file: {stream, filename: Path.basename(filename), size: size}
    }

    request(
      connect,
      :post,
      "/im/v1/files",
      [form_multipart: fields, plugins: [SalixIM.Multipart]],
      region
    )
    |> extract_key("file_key", "#{region.product} upload response missing file_key")
  end

  def upload_doc_media(
        connect,
        filename,
        stream,
        size,
        parent_type,
        parent_node,
        document_id,
        region
      )
      when parent_type in ["docx_image", "docx_file"] do
    fields = %{
      file_name: Path.basename(filename),
      parent_type: parent_type,
      parent_node: parent_node,
      size: Integer.to_string(size),
      extra: Jason.encode!(%{"drive_route_token" => document_id}),
      file: {stream, filename: Path.basename(filename), size: size}
    }

    request(
      connect,
      :post,
      "/drive/v1/medias/upload_all",
      [form_multipart: fields, plugins: [SalixIM.Multipart]],
      region
    )
    |> extract_key("file_token", "#{region.product} media upload response missing file_token")
  end

  def stream_message_resource(connect, message_id, file_key, resource_type, into, region)
      when resource_type in ["image", "file"] and is_function(into, 2) do
    stream_get(
      connect,
      "/im/v1/messages/#{segment(message_id)}/resources/#{segment(file_key)}",
      %{type: resource_type},
      into,
      region
    )
  end

  def stream_get(connect, path, params, into, region) when is_function(into, 2) do
    with {:ok, token} <- tenant_access_token(connect, region) do
      result = do_stream_get(connect, path, params, into, token, region)

      if stream_token_rejected?(result, region) and refreshable_token?(connect) do
        invalidate_cached_token(connect, region)

        with {:ok, refreshed_token} <- tenant_access_token(connect, region) do
          do_stream_get(connect, path, params, into, refreshed_token, region)
        end
      else
        result
      end
    end
  end

  def stream_signed_url("https://" <> _ = signed_url, into, _region) when is_function(into, 2) do
    Req.get(signed_url,
      retry: false,
      redirect: false,
      receive_timeout: @resource_receive_timeout_ms,
      decode_body: false,
      into: into
    )
  end

  def stream_signed_url(_url, _into, region),
    do: {:error, "#{region.product} download URL must use HTTPS"}

  defp do_stream_get(connect, path, params, into, token, region) do
    Req.get(
      url(connect, path, region),
      params: compact(params),
      headers: auth(token),
      retry: false,
      receive_timeout: @resource_receive_timeout_ms,
      decode_body: false,
      into: into
    )
  end

  defp request(connect, method, path, opts \\ [], region) do
    with {:ok, token} <- tenant_access_token(connect, region) do
      result = do_request(connect, method, path, Keyword.put(opts, :headers, auth(token)), region)

      if token_rejected?(result) and refreshable_token?(connect) do
        invalidate_cached_token(connect, region)

        with {:ok, refreshed_token} <- tenant_access_token(connect, region) do
          do_request(
            connect,
            method,
            path,
            Keyword.put(opts, :headers, auth(refreshed_token)),
            region
          )
        end
      else
        result
      end
    end
  end

  defp request_without_auth(connect, method, path, opts, region),
    do: do_request(connect, method, path, opts, region)

  defp do_request(connect, method, path, opts, region) do
    opts =
      if path in ["/bot/v3/info", "/auth/v3/tenant_access_token/internal"] do
        SalixStore.OAuth.Adapters.LarkSuite.auth_timeouts() ++ opts
      else
        opts
      end

    retries = Keyword.get(opts, :read_retries, 0)
    safe_retry? = Keyword.get(opts, :safe_retry, false)
    opts = Keyword.drop(opts, [:read_retries, :safe_retry])
    execute_request(connect, method, path, opts, retries, safe_retry?, region)
  end

  defp execute_request(connect, method, path, opts, retries_left, safe_retry?, region) do
    request_opts =
      opts
      |> Keyword.put(:method, method)
      |> Keyword.put(:url, url(connect, path, region))
      |> Keyword.put(:retry, false)

    case Req.request(request_opts) do
      {:ok, %{status: status}}
      when (method == :get or safe_retry?) and retries_left > 0 and
             (status == 429 or status in 500..599) ->
        SystemsClock.sleep(25 * (@read_retries - retries_left + 1))
        execute_request(connect, method, path, opts, retries_left - 1, safe_retry?, region)

      {:error, _reason} when (method == :get or safe_retry?) and retries_left > 0 ->
        SystemsClock.sleep(25 * (@read_retries - retries_left + 1))
        execute_request(connect, method, path, opts, retries_left - 1, safe_retry?, region)

      response ->
        decode_response(response, if(safe_retry?, do: :get, else: method), region)
    end
  end

  defp cached_tenant_access_token(connect, app_id, app_secret, region) do
    key = token_cache_key(connect, app_id, app_secret, region)

    case read_cached_token(key, region) do
      {:ok, token} ->
        {:ok, token}

      :miss ->
        SystemsRuntime.Proc.global_trans(
          {{region.api, :tenant_token, key}, SystemsRuntime.Proc.self()},
          fn ->
            case read_cached_token(key, region) do
              {:ok, token} ->
                {:ok, token}

              :miss ->
                mint_and_cache_tenant_access_token(connect, app_id, app_secret, key, region)
            end
          end
        )
    end
  end

  defp mint_and_cache_tenant_access_token(connect, app_id, app_secret, key, region) do
    request_without_auth(
      connect,
      :post,
      "/auth/v3/tenant_access_token/internal",
      [
        json: %{"app_id" => app_id, "app_secret" => app_secret},
        read_retries: @read_retries,
        safe_retry: true
      ],
      region
    )
    |> case do
      {:ok, body} when is_map(body) ->
        token = body["tenant_access_token"] || get_in(body, ["data", "tenant_access_token"])
        expires_in = body["expire"] || get_in(body, ["data", "expire"])

        if is_binary(token) and token != "" do
          cache_token(key, token, expires_in, region)
          {:ok, token}
        else
          {:error, "#{region.product} tenant_access_token response missing token"}
        end

      {:error, reason} ->
        {:error, "#{region.product} tenant_access_token request failed: #{reason}"}

      other ->
        other
    end
  end

  defp read_cached_token(key, region) do
    table = token_cache_table(region)
    now_ms = SystemsClock.monotonic_time(:millisecond)

    case SystemsRuntime.ETS.lookup(table, key) do
      [{^key, token, expires_at_ms}] when expires_at_ms > now_ms -> {:ok, token}
      [_expired] -> SystemsRuntime.ETS.delete(table, key) && :miss
      [] -> :miss
    end
  end

  defp cache_token(key, token, expires_in, region) do
    ttl_seconds =
      expires_in
      |> int_or(@default_token_ttl_seconds)
      |> max(@token_expiry_skew_seconds + 1)
      |> Kernel.-(@token_expiry_skew_seconds)

    expires_at_ms = SystemsClock.monotonic_time(:millisecond) + ttl_seconds * 1_000
    true = SystemsRuntime.ETS.insert(token_cache_table(region), {key, token, expires_at_ms})
    :ok
  end

  defp token_cache_key(connect, app_id, app_secret, region) do
    secret_fingerprint = :crypto.hash(:sha256, app_secret)
    {base_url(connect, region), app_id, secret_fingerprint}
  end

  defp invalidate_cached_token(connect, region) do
    with {:ok, app} <- tenant_app(connect, region) do
      app_id = app_id_for(connect, app)
      app_secret = str(app["app_secret"])

      SystemsRuntime.ETS.delete(
        token_cache_table(region),
        token_cache_key(connect, app_id, app_secret, region)
      )
    end

    :ok
  end

  defp token_cache_table(region) do
    case SystemsRuntime.ETS.whereis(region.token_cache_table) do
      :undefined ->
        raise "#{region.product} tenant token cache is not started"

      table ->
        table
    end
  end

  defp refreshable_token?(connect),
    do:
      not Enum.any?(
        [connect["user_access_token"], connect["tenant_access_token"]],
        &(is_binary(&1) and &1 != "")
      )

  defp token_rejected?({:error, message}) when is_binary(message),
    do: Enum.any?(@token_rejection_codes, &String.contains?(message, "error #{&1} "))

  defp token_rejected?(_result), do: false

  defp stream_token_rejected?({:ok, response}, region) do
    body = response.private[region.error_body_key] || response.body

    case body do
      body when is_binary(body) ->
        case Jason.decode(body) do
          {:ok, %{"code" => code}} -> code in @token_rejection_codes
          _ -> false
        end

      %{"code" => code} ->
        code in @token_rejection_codes

      _ ->
        false
    end
  end

  defp stream_token_rejected?(_result, _region), do: false

  defp decode_response(
         {:ok, %{status: status, body: %{"code" => 0, "data" => data}}},
         _method,
         _region
       )
       when status in 200..299,
       do: {:ok, data}

  defp decode_response({:ok, %{status: status, body: %{"code" => 0} = body}}, _method, _region)
       when status in 200..299,
       do: {:ok, body}

  defp decode_response({:ok, %{status: status}}, method, region)
       when method in [:post, :put, :patch, :delete] and status in 500..599,
       do:
         {:error,
          "#{region.product} write outcome unknown after HTTP #{status}; do not blindly retry without a read-after-write check"}

  defp decode_response(
         {:ok, %{status: status, body: %{"code" => code, "msg" => msg}} = response},
         _method,
         region
       ),
       do: {:error, provider_error(code, msg, status, log_id(response), region)}

  # Any other answer. Req decodes only an `application/json` body, so a JSON
  # body of another content type is decoded here. Of a body of another shape
  # only its integer code is kept: its text may hold content.
  defp decode_response({:ok, %{status: status} = response}, _method, region) do
    log_id = log_id(response)

    case json_body(response.body) do
      %{"code" => code, "msg" => msg} when is_integer(code) and code != 0 and is_binary(msg) ->
        {:error, provider_error(code, msg, status, log_id, region)}

      %{"code" => code} when is_integer(code) and code != 0 ->
        {:error, provider_error(code, nil, status, log_id, region)}

      _ ->
        {:error, "#{region.product} HTTP #{status}" <> log_id_suffix(log_id)}
    end
  end

  defp decode_response({:error, reason}, method, region)
       when method in [:post, :put, :patch, :delete],
       do:
         {:error,
          "#{region.product} write outcome unknown; do not blindly retry without a read-after-write check: #{inspect(reason)}"}

  defp decode_response({:error, reason}, _method, region),
    do: {:error, "#{region.product} request failed: #{inspect(reason)}"}

  defp json_body(body) when is_map(body), do: body

  defp json_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> nil
    end
  end

  defp json_body(_body), do: nil

  # Feishu's id of the request: the `x-tt-logid` header, or the envelope's
  # `error.log_id`. Kept only as a short alphanumeric token.
  defp log_id(response) do
    headers = Map.get(response, :headers, %{})

    header =
      if is_map(headers),
        do: List.wrap(Map.get(headers, "x-tt-logid")),
        else: for({"x-tt-logid", value} <- List.wrap(headers), do: value)

    body =
      case json_body(Map.get(response, :body)) do
        %{"error" => %{"log_id" => id}} -> [id]
        _ -> []
      end

    Enum.find(header ++ body, &(is_binary(&1) and &1 =~ ~r/\A[A-Za-z0-9]{1,64}\z/))
  end

  defp log_id_suffix(nil), do: ""
  defp log_id_suffix(log_id), do: " (log_id #{log_id})"

  defp external_chat_action(region),
    do:
      " The bot cannot read an external chat, and no app permission changes that. Read it as a member who signed in: pass account (#{region.provider}.list_accounts). A member who has not signed in can do so through oauth.request_authorization."

  def external_chat_rejected?(reason) when is_binary(reason),
    do: String.contains?(reason, "error 230027") and String.contains?(reason, "external chat")

  def external_chat_rejected?(_reason), do: false

  alias SalixStore.OAuth.LarkSuite.ScopeCatalog

  @doc """
  A scope the refusal in `reason` asks for that an app can be given: of a list of
  alternatives ("One of the following scopes is required: [...]"), the first that is not
  retired. Nil when the refusal names none.
  """
  def missing_scope(reason) when is_binary(reason) do
    reason |> missing_scope_alternatives() |> Enum.find(&(not ScopeCatalog.retired?(&1)))
  end

  def missing_scope(_reason), do: nil

  @doc """
  A user-identity scope the refusal in `reason` asks for: of the listed
  alternatives, the first active user-grantable scope in `ScopeCatalog`
  (filtering out retired and app/tenant-only scopes).
  """
  def missing_user_scope(reason) when is_binary(reason) do
    reason
    |> missing_scope_alternatives()
    |> Enum.find(&ScopeCatalog.user_grantable?/1)
  end

  def missing_user_scope(_reason), do: nil

  @doc "Every scope the refusal in `reason` names, any one of which serves, as the platform lists them."
  def missing_scope_alternatives(reason) when is_binary(reason) do
    case Regex.run(~r/(?:scopes is required|under the user identity): \[([^\]]*)\]/, reason) do
      [_match, listed] ->
        listed |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.filter(&scope_name?/1)

      nil ->
        case Regex.run(~r/need scope: ([\w:\-]+(?:\.[\w:\-]+)*)/, reason) do
          [_match, scope] -> [scope]
          nil -> []
        end
    end
  end

  def missing_scope_alternatives(_reason), do: []

  defp scope_name?(name), do: name =~ ~r/^[\w:\-]+(?:\.[\w:\-]+)*$/

  def provider_error(code, msg, status, log_id \\ nil, region) do
    action =
      case code do
        99_991_679 ->
          " Missing #{region.product} user permission; reauthorize the user account with the required user capability or user scope and ensure the app enables it as a user scope and publishes a new version."

        code
        when code in [99_991_672, 230_027] or
               (code == 234_019 and region.provider == "feishu") ->
          " Missing #{region.product} permission or an unpublished app version; import the required scope JSON, publish, and reinstall the app."

        code when code in [230_002, 234_004] ->
          " Add this bot to the target chat before retrying."

        code when code in [40_004, 40_014] ->
          " The app's Contacts & organization data scope does not include this department or user; expand the administrator-granted data range, publish, and reinstall the app."

        code when code in [14_005, 234_002] and region.provider == "feishu" ->
          " The bot cannot access this message resource, or the file was deleted; verify chat membership and the message/file pair. Do not retry unchanged."

        234_003 ->
          " The file_key does not belong to this message_id; use the pair returned by the same history item."

        230_006 ->
          " Enable the Bot capability in #{region.product} Developer Console and publish the app."

        230_013 ->
          " Add the user to the app availability range and publish the app version."

        230_046 ->
          " This chat only allows owners or administrators to Pin messages."

        234_009 ->
          " This resource is unavailable in the current external chat."

        234_037 ->
          " #{region.product} message resources larger than 100 MB cannot be downloaded."

        234_038 ->
          " This chat or message is in restricted/confidential mode and blocks resource download."

        code when code in [230_050, 234_040] ->
          " The bot cannot see this message; check whether new members may view chat history."

        code
        when code in [2_889_902, 1_770_032, 131_006] or
               (code == 1_063_002 and region.provider == "feishu") ->
          " This identity may not open the document. Do not retry unchanged."

        code when code in [2_889_906, 2_889_914, 1_770_002, 131_005] ->
          " The document does not exist, was deleted, or the token is wrong. Check the link."

        99_991_400 ->
          " #{region.product} rate limit reached; wait before retrying."

        _ ->
          ""
      end

    action =
      if code == 99_991_679 do
        case missing_user_scope(msg) do
          nil ->
            action

          scope ->
            " This sign-in lacks the #{region.product} user permission #{scope}; reauthorize with that user scope (and ensure the app enables it as a user scope and publishes a new version)."
        end
      else
        case missing_scope(msg) do
          nil ->
            action

          scope ->
            " The app lacks the #{region.product} permission #{scope}; add it and publish a new app version. An app made by a scan gets it by a new scan that updates the app."
        end
      end

    action = if external_chat?(code, msg), do: external_chat_action(region), else: action

    message = if is_nil(msg), do: "", else: ": #{msg}"

    "#{region.product} API error #{code} (HTTP #{status})#{message}.#{action}" <>
      log_id_suffix(log_id)
  end

  # The app identity cannot open an external chat, whatever its scopes.
  defp external_chat?(230_027, msg) when is_binary(msg), do: msg =~ "external chats"
  defp external_chat?(_code, _msg), do: false

  defp extract_key({:ok, body}, key, message) when is_map(body) do
    value = Map.get(body, key) || get_in(body, ["data", key])

    if is_binary(value) and value != "",
      do: {:ok, value},
      else: {:error, message}
  end

  defp extract_key(other, _key, _message), do: other

  # A connect made by a scan carries its own App Secret, as a Lark connect
  # does; any other takes the tenant's Feishu app.
  defp tenant_app(connect, %{provider: "lark"}) do
    if str(connect["app_secret"]) == "",
      do: {:error, "Lark app secret is not configured"},
      else: {:ok, connect}
  end

  # Feishu connects made by a scan carry a secret. Other connects use the tenant app.
  defp tenant_app(%{"app_secret" => secret} = connect, _region)
       when is_binary(secret) and secret != "",
       do: {:ok, %{"app_id" => str(connect["app_id"]), "app_secret" => secret}}

  defp tenant_app(connect, region) do
    case ProviderAppStore.get_feishu_tenant_app(str(connect["tenant_id"]), str(connect["app_id"])) do
      {:ok, app} when is_map(app) ->
        case {str(app["app_id"]), str(connect["app_id"])} do
          {"", _connect_app_id} -> {:ok, app}
          {app_id, app_id} -> {:ok, app}
          _ -> {:error, "#{region.product} tenant app does not match connect app_id"}
        end

      _ ->
        {:error, "#{region.product} tenant app is not configured"}
    end
  end

  defp app_id_for(connect, app) do
    case str(app["app_id"]) do
      "" -> str(connect["app_id"])
      app_id -> app_id
    end
  end

  defp auth(token), do: [{"authorization", "Bearer " <> token}]

  defp url(connect, path, region),
    do:
      String.trim_trailing(base_url(connect, region), "/") <>
        "/" <> String.trim_leading(path, "/")

  defp base_url(_connect, %{provider: "lark"} = region),
    do: SystemsRuntime.get_env(:salix_im, region.api_base_env, region.api_base)

  defp base_url(_connect, region) do
    :salix_im
    |> SystemsRuntime.get_env(region.api_base_env, region.api_base)
    |> str()
    |> case do
      "" -> region.api_base
      base -> String.trim_trailing(base, "/")
    end
  end

  defp compact(params),
    do:
      params
      |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
      |> Map.new()

  defp segment(value), do: value |> str() |> URI.encode_www_form()

  defp ensure_value("", message), do: {:error, message}
  defp ensure_value(_value, _message), do: :ok

  defp file_type(path) do
    case Path.extname(path) |> String.downcase() do
      ".mp4" -> "mp4"
      ".mp3" -> "mp3"
      ".wav" -> "wav"
      ".pdf" -> "pdf"
      ".doc" -> "doc"
      ".docx" -> "docx"
      ".xls" -> "xls"
      ".xlsx" -> "xlsx"
      ".ppt" -> "ppt"
      ".pptx" -> "pptx"
      _ -> "stream"
    end
  end

  defp str(nil), do: ""
  defp str(value) when is_binary(value), do: String.trim(value)
  defp str(value), do: value |> to_string() |> String.trim()

  defp int_or(value, _default) when is_integer(value), do: value

  defp int_or(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> default
    end
  end

  defp int_or(_value, default), do: default
end
