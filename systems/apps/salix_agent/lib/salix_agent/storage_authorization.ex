defmodule SalixAgent.StorageAuthorization do
  @moduledoc """
  Hard availability guard for workspace storage mutations.
  """

  alias SalixAgent.{AgentWorkspace, Control, GroupContext, SkillStore}

  @callback authorize_write(map()) :: :ok | {:error, term()}
  @site_doc_event_types MapSet.new([
                          "site_doc_namespace_write",
                          "site_doc_write",
                          "site_doc_delete"
                        ])
  # Comma Drive mutations (`SalixAgent.DriveMount`) are effects outside Salix
  # storage, but they answer to the same availability guard: a Workspace this
  # guard has closed writes nothing on the agent's behalf anywhere.
  @drive_event_types MapSet.new(["drive_write", "drive_delete"])

  @spec authorize_write(map()) :: :ok | {:error, term()}
  def authorize_write(attrs) when is_map(attrs) do
    if storage_mutation?(attrs[:events] || attrs["events"] || []) and impl() != __MODULE__.Noop do
      case resolve_billing_context(attrs) do
        {:ok, nil} ->
          :ok

        {:ok, billing_context} ->
          attrs =
            attrs
            |> Map.put(:billing_context, billing_context)
            |> Map.put("billing_context", billing_context)

          apply(impl(), :authorize_write, [attrs])

        {:error, _reason} = error ->
          error
      end
    else
      :ok
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec prepare_write(String.t(), String.t(), binary(), map() | keyword()) ::
          {:ok, map()} | {:error, term()}
  def prepare_write(agent_id, path, content, context_or_opts \\ %{}) do
    with :ok <- authorize_prepared_write(agent_id, path, context_or_opts) do
      AgentWorkspace.prepare_write(agent_id, path, content)
    end
  end

  @spec prepare_write_stream(
          String.t(),
          String.t(),
          Enumerable.t(),
          map() | keyword(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def prepare_write_stream(agent_id, path, stream, context_or_opts \\ %{}, opts \\ []) do
    with :ok <- authorize_prepared_write(agent_id, path, context_or_opts) do
      AgentWorkspace.prepare_write_stream(agent_id, path, stream, opts)
    end
  end

  @doc false
  def prepare_managed_write(agent_id, path, content, context_or_opts \\ %{}) do
    with :ok <- authorize_prepared_write(agent_id, path, context_or_opts) do
      AgentWorkspace.prepare_managed_write(agent_id, path, content)
    end
  end

  @doc false
  def prepare_managed_write_stream(agent_id, path, stream, context_or_opts \\ %{}) do
    with :ok <- authorize_prepared_write(agent_id, path, context_or_opts) do
      AgentWorkspace.prepare_managed_write_stream(agent_id, path, stream)
    end
  end

  defp storage_mutation?(events), do: Enum.any?(events, &storage_event?/1)

  defp storage_event?(event) when is_map(event) do
    type = event["type"] || event[:type]

    AgentWorkspace.workspace_event?(event) or SkillStore.skill_event?(event) or
      MapSet.member?(@site_doc_event_types, type) or MapSet.member?(@drive_event_types, type)
  end

  defp storage_event?(_event), do: false

  defp authorize_prepared_write(agent_id, path, context_or_opts) do
    authorize_write(%{
      agent_id: agent_id,
      events: [%{"type" => "vfs_write", "path" => path}],
      billing_context: auth_billing_context(context_or_opts),
      entrypoint: auth_value(context_or_opts, :entrypoint, "storage_write"),
      actor_type: auth_value(context_or_opts, :actor_type, "tool")
    })
  end

  defp auth_billing_context(context_or_opts) when is_list(context_or_opts) do
    Keyword.get(context_or_opts, :billing_context, %{})
  end

  defp auth_billing_context(context_or_opts) when is_map(context_or_opts) do
    context_or_opts[:billing_context] || context_or_opts["billing_context"] || %{}
  end

  defp auth_billing_context(_context_or_opts), do: %{}

  defp auth_value(context_or_opts, key, default) when is_list(context_or_opts) do
    Keyword.get(context_or_opts, key, default)
  end

  defp auth_value(context_or_opts, key, default) when is_map(context_or_opts) do
    context_or_opts[key] || context_or_opts[to_string(key)] || default
  end

  defp auth_value(_context_or_opts, _key, default), do: default

  defp resolve_billing_context(attrs) do
    context = attrs[:billing_context] || attrs["billing_context"] || %{}

    if billing_account_id(context) do
      {:ok, context}
    else
      derive_billing_context(attrs)
    end
  end

  defp derive_billing_context(attrs) do
    case attrs[:agent_id] || attrs["agent_id"] do
      agent_id when not is_binary(agent_id) or agent_id == "" ->
        {:ok, nil}

      agent_id ->
        with {:ok, agent} when is_map(agent) <- fetch_agent_record(agent_id),
             {:ok, group_id, tenant_id} <- extract_agent_scope(agent),
             {:ok, group} when is_map(group) <- fetch_group_context(group_id, tenant_id) do
          build_billing_context(group, group_id, tenant_id)
        else
          {:ok, nil} -> {:ok, nil}
          {:error, _reason} = error -> error
        end
    end
  end

  defp fetch_agent_record(agent_id) do
    case Control.get_record(agent_id) do
      {:ok, agent} when is_map(agent) -> {:ok, agent}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, {:billing_context_unavailable, reason}}
      _other -> {:error, {:billing_context_unavailable, :invalid_agent_record}}
    end
  end

  defp extract_agent_scope(agent) do
    group_id = agent["group_id"]
    tenant_id = agent["tenant_id"]

    if is_binary(group_id) and group_id != "" and is_binary(tenant_id) and tenant_id != "" do
      {:ok, group_id, tenant_id}
    else
      {:error, {:billing_context_unavailable, :missing_agent_scope}}
    end
  end

  defp fetch_group_context(group_id, tenant_id) do
    case GroupContext.get(group_id, tenant_id) do
      {:ok, group} when is_map(group) -> {:ok, group}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, {:billing_context_unavailable, reason}}
      _other -> {:error, {:billing_context_unavailable, :invalid_group_context}}
    end
  end

  defp build_billing_context(group, group_id, tenant_id) do
    case group["billing_owner"] do
      %{"billing_account_id" => account_id} = owner
      when is_binary(account_id) and account_id != "" ->
        context =
          %{
            "billing_account_id" => account_id,
            "surface" => owner["surface"],
            "product_owner_type" => owner["product_owner_type"],
            "product_owner_id" => owner["product_owner_id"],
            "tenant_id" => owner["salix_tenant_id"] || tenant_id,
            "group_id" => owner["salix_group_id"] || group_id,
            "salix_tenant_id" => owner["salix_tenant_id"] || tenant_id,
            "salix_group_id" => owner["salix_group_id"] || group_id,
            "charge_policy" => owner["charge_policy"]
          }
          |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
          |> Map.new()

        {:ok, context}

      _no_billing_owner ->
        {:ok, nil}
    end
  end

  defp billing_account_id(context) when is_map(context) do
    case context["billing_account_id"] || context[:billing_account_id] do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp billing_account_id(_context), do: nil

  defp impl do
    SystemsRuntime.get_env(:salix_agent, :storage_authorization_mod, __MODULE__.Noop)
  end

  defmodule Noop do
    @moduledoc false
    @behaviour SalixAgent.StorageAuthorization

    @impl true
    def authorize_write(_attrs), do: :ok
  end

  defmodule BillingCore do
    @moduledoc false
    @behaviour SalixAgent.StorageAuthorization

    @impl true
    def authorize_write(attrs) do
      context = attrs[:billing_context] || %{}
      account_id = context["billing_account_id"] || context[:billing_account_id]
      entrypoint = attrs[:entrypoint] || context["entrypoint"] || "storage_write"
      actor_type = attrs[:actor_type] || context["actor_type"] || "system"

      fee_control = Module.concat([:BillingCore, :FeeControl])
      estimate = estimate_storage(fee_control, attrs)

      request =
        Module.concat([:BillingCore, :FeeControl, :Request])
        |> struct(%{
          billing_account_id: account_id,
          resource_kind: :storage,
          action: :write,
          mode: :enforce,
          estimated_credits: estimate,
          balance_snapshot: attrs[:balance_snapshot] || context["balance_snapshot"] || 0,
          provider: "salix_store",
          sku: "storage_write",
          typed_sink: attrs[:typed_sink],
          source: "storage_authorization",
          source_key: attrs[:source_key] || "storage:#{account_id}:#{entrypoint}",
          row_context: %{
            "billing_account_id" => account_id,
            "surface" => context["surface"] || context[:surface] || "unknown",
            "product_owner_type" =>
              context["product_owner_type"] || context[:product_owner_type] || "unknown",
            "product_owner_id" =>
              context["product_owner_id"] || context[:product_owner_id] || "unknown",
            "tenant_id" => context["salix_tenant_id"] || context[:salix_tenant_id] || "",
            "group_id" => context["salix_group_id"] || context[:salix_group_id] || "",
            "entrypoint" => entrypoint,
            "actor_type" => actor_type
          }
        })

      case apply(fee_control, :authorize, [request]) do
        {:ok, %{allowed?: true}} -> :ok
        {:ok, decision} -> {:error, {:billing_unavailable, decision}}
        {:error, _} = err -> err
      end
    end

    defp estimate_storage(fee_control, %{byte_seconds: quantity} = attrs)
         when is_integer(quantity) and quantity > 0 do
      apply(fee_control, :estimate_list_credits, [
        %{
          provider: attrs[:provider] || "s3",
          sku: attrs[:sku] || "standard",
          resource_kind: :storage
        },
        [%{component: :byte_second, meter_unit: :byte_second, quantity: quantity}]
      ])
    end

    defp estimate_storage(_fee_control, _attrs), do: 1
  end
end
