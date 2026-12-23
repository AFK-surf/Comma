defmodule SalixWeb.LLMProxy do
  require SystemsRuntime.Proc

  require SystemsClock

  @moduledoc false

  alias Salix.Control.Groups
  alias SalixAgent.{AgentModel, Control, LLMMetering, ModelChoice}

  @transport_timeout_grace_ms 1_000

  @doc "Resolve an existing current Router and the model it runs; never fall back."
  def resolve_project_router_llm(agent_id) do
    with {:ok, agent} <- Control.get(agent_id),
         {:ok, group} <- Groups.get(agent["group_id"], agent["tenant_id"]),
         true <- group["router_agent_id"] == agent_id,
         {:ok, choice, _source} <- AgentModel.choice(agent),
         {:ok, llm} when is_map(llm) <- ModelChoice.resolve_llm(choice, agent["tenant_id"]) do
      {:ok, Map.put(llm, "model_choice", choice)}
    else
      _ -> {:error, :project_router_model_unavailable}
    end
  end

  @spec resolve_llm(String.t()) :: {:ok, map() | nil} | {:error, term()}
  def resolve_llm(agent_id) do
    case AgentModel.resolve_llm_for_agent(agent_id) do
      {:ok, llm} when is_map(llm) -> {:ok, llm}
      {:error, _} = error -> error
      _ -> default_llm()
    end
  end

  defp default_llm do
    case SystemsRuntime.get_env(:comma_core, :default_agent_template) do
      tmpl when is_map(tmpl) ->
        llm =
          (tmpl["provider_config"] || %{})
          |> Map.put("model", tmpl["model"])
          |> Map.put("max_tokens", tmpl["max_tokens"])
          |> Map.put("context_tokens", tmpl["context_tokens"])
          |> Map.put("credential_scope", "platform")

        {:ok, llm}

      _ ->
        {:ok, nil}
    end
  end

  @doc """
  One proxied completion for an Agent. The fee check fails closed
  (`SalixAgent.LLMMetering.admit/2`):

    * `{:error, :billing_owner_missing}`: no billing owner pays for a call the
      Tenant's own credentials do not serve (with `require_billing_owner:
      true`, every owner field must be present).
    * `{:error, {:billing_unavailable, decision}}`: the fee check refused,
      before dispatch or before a platform key of a platform Router's
      `deduct` route.
    * `{:error, {:billing_check_unavailable, reason}}`: the fee check failed
      or timed out. A call on the Tenant's own credentials goes on instead.

  `skip_metering: true` (without `require_billing_owner`) sends the call
  unmetered; a `deduct` platform Router's route then never spends a
  platform key. `provider_deadline_ms` bounds the fee check and the call
  together, and an expired deadline is `{:error, :provider_timeout}`.
  """
  @spec complete(String.t(), map(), map(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  def complete(agent_id, llm, req, opts \\ %{}) when is_map(llm) and is_map(req) do
    opts = Map.new(opts)
    proxy_req = build_req(agent_id, llm, req, opts)

    # This closure runs after billing authorization. Recompute an absolute
    # deadline here so a slow metering preflight cannot start a provider call
    # with a stale full timeout.
    call = fn admit ->
      case provider_call(llm, proxy_req, opts, admit) do
        {:error, reason, meta} -> {:error, dispatch_error(reason), meta}
        ok -> ok
      end
    end

    if opts[:skip_metering] == true and opts[:require_billing_owner] != true do
      case call.(nil) do
        {:ok, resp, _meta} -> {:ok, resp}
        {:error, reason, _meta} -> {:error, reason}
      end
    else
      complete_metered(agent_id, llm, opts, call)
    end
  end

  @doc false
  def metered(ctx, call) when is_map(ctx) and is_function(call, 0) do
    with {:ok, ctx} <- LLMMetering.admit(ctx) do
      finish_metered(ctx, fn _admit -> served(call) end)
    end
  end

  defp complete_metered(agent_id, llm, opts, call) do
    ctx = meter_context(agent_id, llm, opts)
    tenant_funded? = LLMMetering.tenant_funded_route?(llm)

    with :ok <- require_billing_owner(ctx, opts),
         {:ok, ctx} <- admit(ctx, tenant_funded?, opts[:provider_deadline_ms]) do
      finish_metered(ctx, call)
    end
  end

  defp admit(ctx, tenant_funded?, deadline) when is_integer(deadline) do
    case deadline - SystemsClock.monotonic_time(:millisecond) do
      remaining when remaining > 0 ->
        run_provider_call(
          fn -> LLMMetering.admit(ctx, tenant_funded: tenant_funded?) end,
          remaining
        )

      _ ->
        {:error, :provider_timeout}
    end
  end

  defp admit(ctx, tenant_funded?, _deadline),
    do: LLMMetering.admit(ctx, tenant_funded: tenant_funded?)

  defp require_billing_owner(ctx, %{require_billing_owner: true}) do
    if Enum.all?(
         [
           :billing_account_id,
           :product_owner_type,
           :product_owner_id,
           :salix_tenant_id,
           :salix_group_id,
           :charge_policy
         ],
         fn key ->
           is_binary(ctx[key]) and String.trim(ctx[key]) != ""
         end
       ), do: :ok, else: {:error, :billing_owner_missing}
  end

  defp require_billing_owner(_ctx, _opts), do: :ok

  defp finish_metered(ctx, call) do
    started = SystemsClock.monotonic_time(:millisecond)

    {result, meta} =
      case safe_provider_call(fn -> call.(LLMMetering.platform_admit_fun(ctx)) end) do
        {:ok, resp, meta} -> {{:ok, resp}, meta}
        {:error, reason, meta} -> {{:error, reason}, meta}
        {:error, reason} -> {{:error, reason}, %{}}
        other -> {other, %{}}
      end

    {usage, status, reason} =
      case result do
        {:ok, resp} when is_map(resp) -> {resp["usage"], "ok", nil}
        {:ok, resp} -> {nil, "error", {:unexpected_response, resp}}
        {:error, reason} -> {nil, "error", reason}
        _ -> {nil, "error", :unexpected_result}
      end

    _ =
      LLMMetering.after_llm_call(
        ctx
        |> LLMMetering.served_by(meta)
        |> meter_result(usage, started, status, reason)
      )

    result
  end

  # A legacy `metered/2` call answers `{:ok, resp}` or `{:error, reason}`;
  # it names no dispatch meta.
  defp served(call) do
    case call.() do
      {:ok, resp} -> {:ok, resp, %{}}
      {:error, reason} -> {:error, reason, %{}}
      other -> other
    end
  end

  # A fee refusal before a platform key, with nothing else to serve, is a
  # billing answer for the caller, not a provider failure.
  defp dispatch_error(%{"error_class" => "billing_unavailable"} = error) do
    if SalixAgent.BillingAvailability.denied?(error),
      do: {:billing_unavailable, error},
      else: {:billing_check_unavailable, error}
  end

  defp dispatch_error(reason), do: reason

  @doc false
  def run_provider_call(call, timeout_ms)
      when is_function(call, 0) and is_integer(timeout_ms) and timeout_ms > 0 do
    parent = SystemsRuntime.Proc.self()
    result_ref = SystemsRuntime.Proc.make_ref()

    {pid, monitor_ref} =
      spawn_monitor(fn ->
        result = safe_provider_call(call)
        SystemsRuntime.Proc.send(parent, {result_ref, SystemsRuntime.Proc.self(), result})
      end)

    SystemsClock.vreceive do
      {^result_ref, ^pid, result} ->
        SystemsRuntime.Proc.demonitor(monitor_ref, [:flush])
        result

      {:DOWN, ^monitor_ref, :process, ^pid, reason} ->
        SystemsRuntime.Proc.receive do
          {^result_ref, ^pid, result} -> result
        after
          0 -> {:error, {:provider_exit, reason}}
        end
    after
      timeout_ms ->
        SystemsRuntime.Proc.exit(pid, :kill)
        await_provider_down(monitor_ref, pid)
        flush_provider_result(result_ref, pid)
        {:error, :provider_timeout}
    end
  end

  def run_provider_call(call, _timeout_ms) when is_function(call, 0),
    do: safe_provider_call(call)

  defp await_provider_down(monitor_ref, pid) do
    SystemsClock.vreceive do
      {:DOWN, ^monitor_ref, :process, ^pid, _reason} -> :ok
    after
      1_000 -> SystemsRuntime.Proc.demonitor(monitor_ref, [:flush])
    end
  end

  defp flush_provider_result(result_ref, pid) do
    SystemsRuntime.Proc.receive do
      {^result_ref, ^pid, _result} -> :ok
    after
      0 -> :ok
    end
  end

  defp safe_provider_call(call) do
    call.()
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp transport_timeout(timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0,
    do: timeout_ms + @transport_timeout_grace_ms

  defp transport_timeout(_timeout_ms), do: nil

  defp provider_call(llm, proxy_req, opts, admit) do
    case provider_timeout(opts) do
      :expired ->
        {:error, :provider_timeout, %{}}

      timeout_ms ->
        raw_call = fn ->
          SalixLlm.SiteProxy.complete_served(llm, proxy_req,
            # The monitor below owns the provider deadline. Keep Req's
            # transport timer slightly outside it so a per-transport timeout
            # cannot win the race and expose a different boundary result.
            receive_timeout: transport_timeout(timeout_ms),
            retry: Map.get(opts, :provider_retry, :transient),
            platform_admit: admit
          )
        end

        case run_provider_call(raw_call, timeout_ms) do
          {:error, reason} -> {:error, reason, %{}}
          result -> result
        end
    end
  end

  defp provider_timeout(opts) do
    case opts[:provider_deadline_ms] do
      deadline when is_integer(deadline) ->
        case deadline - SystemsClock.monotonic_time(:millisecond) do
          remaining when remaining > 0 -> remaining
          _ -> :expired
        end

      _ ->
        opts[:provider_timeout_ms]
    end
  end

  defp build_req(agent_id, llm, req, opts) do
    base = %{
      model: llm["model"],
      prompt_cache_key: agent_id,
      messages: req["messages"],
      max_tokens: clamp(req["max_tokens"], opts[:max_tokens_cap], llm["max_tokens"]),
      temperature: req["temperature"],
      top_p: req["top_p"]
    }

    case opts[:cache_prefix_messages] do
      n when is_integer(n) and n > 0 -> Map.put(base, :cache_prefix_messages, n)
      _ -> base
    end
  end

  defp clamp(client, api_cap, template_cap) do
    mt = if is_integer(client), do: client, else: 0
    mt |> clamp_to(api_cap) |> clamp_to(template_cap)
  end

  defp clamp_to(mt, cap) when is_integer(cap) and cap > 0 do
    if mt <= 0 or mt > cap, do: cap, else: mt
  end

  defp clamp_to(mt, _cap), do: mt

  def meter_context(agent_id, llm, opts) do
    %{
      entrypoint: opts[:entrypoint] || "llm_proxy",
      actor_type: opts[:actor_type] || "system",
      agent_id: agent_id,
      salix_agent_id: agent_id,
      provider: llm["provider"] || infer_provider_type(llm["base_url"]),
      credential_scope: llm["credential_scope"],
      protocol: llm["protocol"],
      model: llm["model"],
      started_at_ms: SystemsClock.system_time(:millisecond)
    }
    |> Map.merge(billing_owner(agent_id))
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new()
  end

  defp billing_owner(agent_id) do
    with {:ok, agent} <- Control.get(agent_id),
         {:ok, group} <- Groups.get_for_runtime(agent["group_id"], agent["tenant_id"]),
         owner when is_map(owner) <- group["billing_owner"] do
      %{
        billing_account_id: owner["billing_account_id"],
        surface: owner["surface"],
        product_owner_type: owner["product_owner_type"],
        product_owner_id: owner["product_owner_id"],
        tenant_id: owner["salix_tenant_id"] || agent["tenant_id"],
        group_id: owner["salix_group_id"] || agent["group_id"],
        salix_tenant_id: owner["salix_tenant_id"] || agent["tenant_id"],
        salix_group_id: owner["salix_group_id"] || agent["group_id"],
        charge_policy: owner["charge_policy"]
      }
    else
      _ -> %{tenant_id: nil, group_id: nil, quality: ["billing_owner_missing"]}
    end
  end

  defp meter_result(ctx, usage, started, status, reason) do
    ctx
    |> Map.merge(%{
      status: status,
      duration_ms: SystemsClock.monotonic_time(:millisecond) - started,
      completed_at_ms: SystemsClock.system_time(:millisecond),
      response_kind: "site_proxy",
      usage: normalize_usage(usage),
      error: if(reason, do: inspect(reason))
    })
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp normalize_usage(nil), do: %{}

  defp normalize_usage(usage) when is_map(usage) do
    %{
      "prompt_tokens" => usage["prompt_tokens"] || 0,
      "completion_tokens" => usage["completion_tokens"] || 0,
      "total_tokens" => usage["total_tokens"] || 0,
      "cache_read_input_tokens" => get_in(usage, ["prompt_tokens_details", "cached_tokens"]) || 0,
      "cache_write_input_tokens" => usage["cache_creation_input_tokens"] || 0
    }
  end

  defp normalize_usage(_usage), do: %{}

  defp infer_provider_type(base_url) do
    u = base_url |> to_string() |> String.trim() |> String.downcase()

    cond do
      String.contains?(u, "anthropic.com") -> "anthropic"
      String.contains?(u, "generativelanguage.googleapis.com") -> "gemini"
      String.contains?(u, "x.ai") -> "xai"
      String.contains?(u, "groq.com") -> "groq"
      true -> "openai"
    end
  end
end
