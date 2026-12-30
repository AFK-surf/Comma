defmodule SalixWeb.ExternalAPI do
  @moduledoc """
  The external model API (docs/architecture/external-api.md): OpenAI and Anthropic shaped
  `/v1/*` routes that a program outside Comma calls with an `api` key
  (`salix_ak_`, `Salix.Control.GroupApiKeys`).

  Only the platform's credentials serve a call. The route is
  `platform_only`, so `SalixAgent.AccountPool` never falls back to a Profile
  of the key's Tenant. The billing account of the key's Group pays, on the
  billing channel `external_api` (docs/billing-models.md): the fee check
  before the call and the charge after it both carry the channel and the
  call's real resource kind.

  A modality without a metered implementation answers 501.
  `SalixWeb.ExternalAPI.Calls` bounds how many calls run and for how long.
  """

  import Plug.Conn

  require Logger

  alias Salix.Control.GroupApiKeys
  alias SalixAgent.{AccountPool, BillingAvailability, HostedModelPolicy, LLMMetering}
  alias SalixAgent.{Models, PlatformModels}
  alias SalixWeb.ExternalAPI.{Calls, Request, Upstream}
  alias SalixWeb.StationLLM

  @channel "external_api"
  @max_body_bytes 32 * 1024 * 1024
  # The output limit of a request that sets none. The credit estimate and the
  # provider get the same limit, so an answer cannot outgrow its estimate.
  @default_output_tokens 32_000

  @paths %{
    "chat_completions" => "/v1/chat/completions",
    "anthropic" => "/v1/messages",
    "responses" => "/v1/responses"
  }
  @model_paths Map.values(@paths)
  @unmetered ~w(/v1/images /v1/videos /v1/audio /v1/3d /v1/embeddings)

  @doc "The base URL of an OpenAI client. An Anthropic client uses it without `/v1`."
  def base_url, do: SalixWeb.Application.public_base_url() <> "/v1"

  @doc "The most bytes one request body holds."
  def max_body_bytes, do: @max_body_bytes

  @doc "Whether the path is of this API."
  def path?(path), do: under?(path, @model_paths) or under?(path, ["/v1/models" | @unmetered])

  defp under?(path, roots),
    do: Enum.any?(roots, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  @doc """
  Lets the request in when it carries an active `api` key, as a bearer token
  or in `x-api-key`. A path with no metered implementation ends here with 501.
  """
  def admit(conn) do
    conn = put_resp_header(conn, "x-request-id", new_request_id())

    case GroupApiKeys.validate(presented_key(conn)) do
      {:ok, %{"kind" => "api"} = key} ->
        GroupApiKeys.touch_last_used(key["key_id"])

        conn =
          conn
          |> assign(:auth_role, :external_api)
          |> assign(:tenant_id, key["tenant_id"])
          |> assign(:group_api_key, key)

        if under?(conn.request_path, ["/v1/messages/count_tokens" | @unmetered]),
          do: conn |> error(501, "not_implemented", "this endpoint is not available") |> halt(),
          else: conn

      {:error, :unavailable} ->
        conn |> error(503, "unavailable", "try again later") |> halt()

      _other ->
        conn |> error(401, "invalid_api_key", "the API key is not valid") |> halt()
    end
  end

  defp presented_key(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> key] -> key
      _ -> conn |> get_req_header("x-api-key") |> List.first()
    end
  end

  # ---- models ----

  @doc "Serves `GET /v1/models`: what the platform serves and the plan allows."
  def models(conn) do
    case listed(conn, Models.list()) do
      {:ok, models} ->
        json(conn, 200, %{"object" => "list", "data" => models, "has_more" => false})

      {:error, _reason} ->
        error(conn, 503, "unavailable", "the model list is not available")
    end
  end

  @doc "Serves `GET /v1/models/:id`."
  def model(conn, id) do
    candidates =
      case Models.get(id) do
        {:ok, model} -> [model]
        :error -> []
      end

    case listed(conn, candidates) do
      {:ok, [model]} -> json(conn, 200, model)
      {:ok, []} -> model_not_found(conn)
      {:error, _reason} -> error(conn, 503, "unavailable", "the model list is not available")
    end
  end

  defp listed(conn, models) do
    with {:ok, owner} <- billing_owner(conn),
         {:ok, policy} <- HostedModelPolicy.for_account(owner.billing_account_id),
         {:ok, served} <- AccountPool.platform_catalog_protocols(models) do
      {:ok,
       for {model, protocols} <- served, HostedModelPolicy.allows?(policy, model["id"]) do
         public_model(model, protocols)
       end}
    else
      :billing_owner_missing -> {:error, :billing_owner_missing}
      {:error, _reason} = error -> error
    end
  end

  defp public_model(model, protocols) do
    released = released_at(model["release_date"])

    %{
      "id" => model["id"],
      "object" => "model",
      "type" => "model",
      "display_name" => model["name"],
      "owned_by" => model["vendor"],
      "created" => DateTime.to_unix(released),
      "created_at" => DateTime.to_iso8601(released),
      "context_window" => model["context_tokens"],
      "max_output_tokens" => model["max_tokens"],
      "supported_endpoints" => endpoints(protocols)
    }
  end

  defp released_at(date) do
    case is_binary(date) and Date.from_iso8601(date) do
      {:ok, date} -> DateTime.new!(date, ~T[00:00:00])
      _ -> DateTime.from_unix!(0)
    end
  end

  # Chat completions serve every model, at least as text.
  defp endpoints(protocols),
    do:
      ["chat_completions" | protocols]
      |> Enum.uniq()
      |> Enum.map(&@paths[&1])
      |> Enum.reject(&is_nil/1)

  # ---- model calls ----

  @doc "Serves a model call in the wire protocol of its route."
  def serve(%{assigns: %{raw_body_too_large: true}} = conn, _protocol),
    do: error(conn, 413, "request_too_large", "the request body is too large")

  def serve(conn, protocol) do
    with {:ok, request} <- Request.parse(protocol, conn.body_params),
         {:ok, info} <- PlatformModels.model_info(request.model),
         {:ok, [_ | _] = routes} <- AccountPool.platform_routes(request.model),
         request = cap_output(request, info),
         {:ok, plan} <- plan(request, routes),
         {:ok, owner} <- billing_owner(conn),
         {:ok, llm} <- llm(request, plan, info) do
      run(conn, request, plan, llm, meter_context(conn, request, plan, info, owner))
    else
      {:error, {:invalid, code, message}} ->
        error(conn, 400, code, message)

      {:ok, []} ->
        model_not_found(conn)

      {:error, :platform_model_unavailable} ->
        model_not_found(conn)

      :billing_owner_missing ->
        error(conn, 402, "missing_account", "this workspace has no billing account")

      {:error, reason} ->
        Logger.warning("external api model lookup failed: #{inspect(reason)}")
        error(conn, 503, "unavailable", "the model is not available")
    end
  end

  defp cap_output(request, info) do
    asked = request.max_tokens || @default_output_tokens

    case info["max_tokens"] do
      limit when is_integer(limit) and limit > 0 -> %{request | max_tokens: min(asked, limit)}
      _ -> %{request | max_tokens: asked}
    end
  end

  # The routes that speak the request's protocol serve it as it is. Without
  # one, a text-only chat completion is translated.
  defp plan(%{protocol: protocol} = request, routes) do
    protocols = routes |> Enum.map(& &1["protocol"]) |> Enum.uniq()

    cond do
      protocol in protocols ->
        route = Enum.find(routes, &(&1["protocol"] == protocol))
        {:ok, %{route: route, exclude: protocols -- [protocol], text: nil}}

      protocol == "chat_completions" ->
        with {:ok, text} <- Request.text_only(request),
             do: {:ok, %{route: hd(routes), exclude: [], text: text}}

      true ->
        {:error,
         {:invalid, "unsupported_endpoint",
          "this model is served on: " <> Enum.join(endpoints(protocols), ", ")}}
    end
  end

  # `platform_only` keeps the Tenant's own Profiles out of the dispatch.
  defp llm(request, plan, info) do
    %{
      "catalog_model" => request.model,
      "platform_only" => true,
      "model" => plan.route["sku"],
      "provider" => plan.route["provider"],
      "max_tokens" => info["max_tokens"],
      "prompt_caching" => false
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> AccountPool.resolve_config(AccountPool.platform_tenant())
  end

  # The call counts as running until its charge is made, so a node that stops
  # waits for the charge too.
  defp run(conn, request, plan, llm, ctx) do
    case Calls.admit(fn -> call(conn, request, plan, llm, ctx) end) do
      {:ok, conn} ->
        conn

      {:error, :overloaded} ->
        conn
        |> put_resp_header("retry-after", "5")
        |> error(503, "overloaded", "too many requests are running")
    end
  end

  defp call(conn, request, plan, llm, ctx) do
    job = %{
      request: scope_cache_key(request, ctx),
      text: plan.text,
      betas: betas(conn),
      request_id: ctx.request_id,
      interrupt: Calls.stop_message(),
      created: SystemsClock.system_time(:second)
    }

    llm =
      Map.merge(llm, %{
        "exclude_protocols" => plan.exclude,
        "platform_admit" => LLMMetering.platform_admit_fun(ctx)
      })

    started = SystemsClock.monotonic_time(:millisecond)

    dispatch = fn -> AccountPool.dispatch(llm, &Upstream.call(&1, job)) end

    {result, conn, sent?} =
      Upstream.with_client(conn, fn ->
        if request.stream?, do: Calls.stream(dispatch), else: Calls.complete(dispatch)
      end)

    meter(ctx, result, SystemsClock.monotonic_time(:millisecond) - started)

    case result do
      {:ok, %{body: body}} -> json(conn, 200, body)
      {:ok, _streamed} when sent? -> conn
      # The provider failed after it reported usage: charged, with no answer.
      {:ok, _failed} -> refuse(conn, %{})
      {:error, reason} -> refuse(conn, reason)
    end
  end

  # One provider account serves every customer, so a caller's cache key is
  # kept apart from the same key of another Group.
  defp scope_cache_key(%{body: %{"prompt_cache_key" => key}} = request, ctx) do
    scoped =
      :crypto.hash(:sha256, [ctx.salix_group_id, 0, Jason.encode!(key)])
      |> Base.url_encode64(padding: false)

    %{request | body: Map.put(request.body, "prompt_cache_key", scoped)}
  end

  defp scope_cache_key(request, _ctx), do: request

  defp betas(conn) do
    conn
    |> get_req_header("anthropic-beta")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  # ---- billing ----

  defp billing_owner(%{assigns: %{group_api_key: key}}),
    do: StationLLM.billing_owner(%{tenant_id: key["tenant_id"], group_id: key["group_id"]})

  defp meter_context(conn, request, plan, info, owner) do
    [request_id] = get_resp_header(conn, "x-request-id")
    input = Request.estimated_input_tokens(request)
    context = info["context_tokens"]

    %{
      request_id: request_id,
      entrypoint: @channel,
      channel: @channel,
      actor_type: "api_key",
      requester: GroupApiKeys.principal(conn.assigns.group_api_key),
      credential_scope: "platform",
      platform_route: true,
      tenant_account_pool: false,
      catalog_id: request.model,
      provider: plan.route["provider"],
      model: plan.route["sku"],
      protocol: plan.route["protocol"],
      estimated_input_tokens:
        if(is_integer(context) and context > 0, do: min(input, context), else: input),
      max_output_tokens: request.max_tokens,
      started_at_ms: SystemsClock.system_time(:millisecond)
    }
    |> Map.merge(owner)
    |> Map.reject(fn {_key, value} -> is_nil(value) or value == "" end)
  end

  # A refusal of the fee check reached no provider: there is nothing to meter.
  defp meter(_ctx, {:error, %{"error_class" => "billing_unavailable"}}, _duration), do: :ok

  defp meter(ctx, {status, meta}, duration) do
    {usage, outcome} =
      case status do
        :ok -> {meta.usage, meta.outcome}
        :error -> {nil, %{status: "error", error: meta, http_status: meta["status"]}}
      end

    outcome =
      if status == :ok and is_nil(usage) do
        Logger.warning("external api answer has no usage: usage_missing")
        Map.put(outcome, :quality, ["usage_missing"])
      else
        outcome
      end

    ctx
    |> LLMMetering.served_by(meta)
    |> Map.merge(outcome)
    |> Map.merge(%{
      duration_ms: duration,
      completed_at_ms: SystemsClock.system_time(:millisecond),
      response_kind: @channel,
      usage: usage || %{}
    })
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> LLMMetering.after_llm_call()
    |> case do
      {:error, reason} ->
        Logger.error(
          "external api call was not charged: request_id=#{ctx.request_id} " <>
            "usage=#{inspect(usage)} reason=#{inspect(reason)}"
        )

      _charged ->
        :ok
    end
  end

  # ---- answers ----

  # The caller learns what it can act on. A refusal of the platform's own
  # credential, quota or route reads as an unavailable model.
  defp refuse(conn, %{"error_class" => "billing_unavailable"} = reason) do
    if BillingAvailability.denied?(reason) and reason["reason"] != "pricing_unavailable" do
      error(conn, 402, reason["reason"], reason["message"])
    else
      conn
      |> put_resp_header("retry-after", "5")
      |> error(503, "unavailable", "the billing check is not available")
    end
  end

  defp refuse(conn, reason) do
    case reason["status"] do
      status when status in [400, 413, 422] ->
        message = reason["client_message"] || "the model refused the request"
        error(conn, status, "invalid_request", message)

      429 ->
        conn
        |> put_resp_header("retry-after", "5")
        |> error(429, "rate_limited", "the model is busy")

      nil ->
        error(conn, 502, "no_answer", "the model did not answer")

      _status ->
        conn
        |> put_resp_header("retry-after", "5")
        |> error(503, "unavailable", "the model is not available")
    end
  end

  defp model_not_found(conn),
    do: error(conn, 404, "model_not_found", "the model does not exist or is not available")

  defp error(conn, status, code, message) do
    type = error_type(status)

    body =
      if under?(conn.request_path, ["/v1/messages"]) do
        %{"type" => "error", "error" => %{"type" => type, "message" => message, "code" => code}}
      else
        %{"error" => %{"type" => type, "message" => message, "code" => code, "param" => nil}}
      end

    json(conn, status, body)
  end

  defp error_type(status) when status in [400, 413, 422], do: "invalid_request_error"
  defp error_type(401), do: "authentication_error"
  defp error_type(402), do: "billing_error"
  defp error_type(404), do: "not_found_error"
  defp error_type(429), do: "rate_limit_error"
  defp error_type(_status), do: "api_error"

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(body))
  end

  defp new_request_id,
    do: "req-" <> Base.encode16(SystemsRuntime.Proc.random_bytes(16), case: :lower)
end
