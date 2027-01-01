defmodule Salix.Control.DriveBindings do
  @moduledoc """
  Per-group Drive bindings: which Synchronicity org, network and space a
  group's agents reach as `/drive`, and the org API key they reach it with
  (`docs/tools-integrations.md`).

  A binding's `source` says who owns it: `"comma"` when Comma's Workspace
  convergence minted the key and wrote the row, `"manual"` when an operator
  entered an org key in the Salix dashboard (the path a BridgeForTeams
  deployment uses). The api_key is write-only in every view.

  `handle/1` is the hot path the agent's mount takes: the binding, its
  effective control-plane origin (its own `base_url`, else the tenant's or
  the deployment's `Salix.Control.DriveSettings`), and the key, as a
  `Salix.Drive.Handle`.
  """

  alias Salix.Control.{DriveSettings, Groups, Store}
  alias Salix.Drive.Handle
  alias SalixStore.DriveBindings, as: Data

  @default_network "default"
  # The space the Comma desktop app publishes as the install's Drive.
  @default_space "comma-drive"

  @doc """
  The enabled, complete binding of `group_id` with its api_key, the one the
  agent mount may use; `{:error, :not_configured}` for a disabled or
  incomplete row as much as for a missing one. A writer deciding whether a
  row exists reads `stored/1` instead.
  """
  def get(group_id) when is_binary(group_id) do
    case Data.get(group_id) do
      {:ok, rec} -> if complete?(rec), do: {:ok, rec}, else: {:error, :not_configured}
      {:error, :not_found} -> {:error, :not_configured}
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  @doc """
  The binding of `group_id` as stored, with its api_key, whether or not it is
  enabled or complete: what an owner (Comma's convergence) consults before
  writing. `{:error, :not_found}` when there is no row.
  """
  @spec stored(String.t()) :: {:ok, map()} | {:error, :not_found | :unavailable}
  def stored(group_id) when is_binary(group_id) do
    Data.get(group_id)
  rescue
    _exception -> {:error, :unavailable}
  end

  @doc "The redacted view of the binding of `group_id`, for dashboards and APIs."
  def view(group_id) when is_binary(group_id) do
    case Data.get(group_id) do
      {:ok, rec} -> binding_json(rec)
      {:error, :not_found} -> binding_json(nil)
    end
  rescue
    _exception -> binding_json(nil)
  end

  @doc """
  The handle the agent mount reaches the group's Drive with, or
  `{:error, :not_configured}` when the group has no enabled binding or no
  control-plane origin resolves for it.
  """
  @spec handle(String.t()) :: {:ok, Handle.t()} | {:error, :not_configured | :unavailable}
  def handle(group_id) when is_binary(group_id) do
    with {:ok, rec} <- get(group_id),
         {:ok, base_url} <- base_url(group_id, rec) do
      {:ok,
       %Handle{
         group_id: group_id,
         base_url: base_url,
         org_slug: rec["org_slug"],
         network: rec["network"],
         space: rec["space"],
         token: rec["api_key"],
         source: rec["source"],
         sync_org_id: rec["sync_org_id"],
         req_options: SystemsRuntime.get_env(:salix_web, :drive_req_options, [])
       }}
    end
  end

  @doc """
  Resolves the effective control-plane `base_url` for `rec` (its own `base_url`,
  else the tenant's or deployment's `DriveSettings`), distinguishing
  `:not_configured` from a transient `:unavailable` store read.
  """
  @spec effective_base_url(String.t(), map()) ::
          {:ok, String.t()} | {:error, :not_configured | :unavailable}
  def effective_base_url(group_id, rec) when is_binary(group_id) and is_map(rec) do
    base_url(group_id, rec)
  rescue
    _exception -> {:error, :unavailable}
  end

  @doc """
  Create/update the binding of `group_id`. `attrs` may carry `"org_slug"`,
  `"network"` (default `#{@default_network}`), `"space"` (default
  `#{@default_space}`), `"base_url"` (blank means the Drive settings apply),
  `"api_key"` (write-only; omitting it keeps the stored one), `"api_key_id"`,
  `"retired_key_ids"` (ids of earlier keys still to be revoked; omitting it
  keeps the stored list), `"source"` (`comma | manual`, default `manual`) and
  `"enabled"`.
  """
  def put(group_id, attrs) when is_binary(group_id) do
    attrs = if is_map(attrs), do: attrs, else: %{}

    cond do
      attrs["if_comma_enabled"] == true ->
        transact_comma_put(group_id, :comma_enabled, attrs)

      attrs["if_comma_source"] == true ->
        transact_comma_put(group_id, :comma_source, attrs)

      true ->
        current = read_record(group_id) || %{}

        with {:ok, rec} <- build_record(group_id, attrs, current) do
          {:ok, _stored} = Data.put(group_id, rec)
          {:ok, binding_json(rec)}
        end
    end
  rescue
    _exception -> {:error, :unavailable}
  end

  defp transact_comma_put(group_id, mode, attrs) do
    case Data.transact_comma_put(group_id, mode, &build_record(group_id, attrs, &1)) do
      {:ok, stored} -> {:ok, binding_json(stored)}
      {:error, {:validation, err}} -> {:error, err}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, :operator_owned} -> {:error, :operator_owned}
    end
  end

  defp build_record(group_id, attrs, current) do
    cond do
      Map.has_key?(attrs, "if_api_key") and
          (not Store.present?(attrs["if_api_key"]) or current["api_key"] != attrs["if_api_key"]) ->
        {:error, :stale_api_key}

      attrs["if_not_exists"] == true and current != %{} ->
        {:error, :concurrent_binding_update}

      Map.has_key?(attrs, "if_prev_api_key_id") and
          (current == %{} or
             String.trim(to_string(current["api_key_id"] || "")) !=
               String.trim(to_string(attrs["if_prev_api_key_id"] || ""))) ->
        {:error, :concurrent_binding_update}

      Map.has_key?(attrs, "if_prev_sync_org_id") and
          (current == %{} or
             String.trim(to_string(current["sync_org_id"] || "")) !=
               String.trim(to_string(attrs["if_prev_sync_org_id"] || ""))) ->
        {:error, :concurrent_binding_update}

      Map.has_key?(attrs, "if_prev_org_slug") and
          (current == %{} or
             String.trim(to_string(current["org_slug"] || "")) !=
               String.trim(to_string(attrs["if_prev_org_slug"] || ""))) ->
        {:error, :concurrent_binding_update}

      true ->
        do_build_record(group_id, attrs, current)
    end
  end

  defp do_build_record(group_id, attrs, current) do
    invalidate_comma_key? =
      attrs["invalidate_comma_key"] == true and attrs["if_comma_enabled"] == true and
        text(attrs, current, "source", "manual") == "comma"

    api_key = if invalidate_comma_key?, do: "", else: text(attrs, current, "api_key")
    org_slug = text(attrs, current, "org_slug")
    sync_org_id = text(attrs, current, "sync_org_id")
    api_key_id = if invalidate_comma_key?, do: "", else: text(attrs, current, "api_key_id")
    source = text(attrs, current, "source", "manual")

    enabled =
      if Map.has_key?(attrs, "enabled"),
        do: attrs["enabled"] != false,
        else: current["enabled"] != false

    {network, space} =
      if attrs["fill_defaults"] == true do
        {
          if(Store.present?(current["network"]), do: current["network"], else: @default_network),
          if(Store.present?(current["space"]), do: current["space"], else: @default_space)
        }
      else
        {
          text(attrs, current, "network", @default_network),
          text(attrs, current, "space", @default_space)
        }
      end

    retired_key_ids =
      if invalidate_comma_key? do
        current_key_id = String.trim(to_string(current["api_key_id"] || ""))

        attrs_with_retired =
          if current_key_id != "" do
            Map.update(
              attrs,
              "add_retired_key_ids",
              [current_key_id],
              &[current_key_id | List.wrap(&1)]
            )
          else
            attrs
          end

        retired_key_ids(attrs_with_retired, current, "")
      else
        retired_key_ids(attrs, current, api_key_id)
      end

    with {:ok, base_url_input} <- resolve_base_url_input(group_id, attrs, current),
         :ok <- if(invalidate_comma_key?, do: :ok, else: required(api_key, "api_key")),
         :ok <- required(org_slug, "org_slug"),
         :ok <- label(org_slug, "org_slug"),
         :ok <- label(network, "network"),
         :ok <- required(space, "space"),
         :ok <- source_known(source),
         {:ok, base_url} <- optional_base_url(base_url_input) do
      {:ok,
       %{
         "base_url" => base_url,
         "org_slug" => org_slug,
         "sync_org_id" => sync_org_id,
         "network" => network,
         "space" => space,
         "api_key" => api_key,
         "api_key_id" => api_key_id,
         "retired_key_ids" => retired_key_ids,
         "source" => source,
         "enabled" => enabled,
         "updated_at" => Store.now()
       }}
    end
  end

  defp resolve_base_url_input(group_id, %{"fill_defaults" => true} = attrs, current) do
    if Store.present?(current["base_url"]) do
      {:ok, String.trim(current["base_url"])}
    else
      case effective_base_url(group_id, current) do
        {:ok, _resolved} ->
          {:ok, ""}

        {:error, :not_configured} ->
          {:ok, String.trim(to_string(attrs["default_base_url"] || ""))}

        {:error, :unavailable} ->
          {:error, :unavailable}
      end
    end
  end

  defp resolve_base_url_input(_group_id, attrs, current) do
    {:ok, text(attrs, current, "base_url")}
  end

  def delete(group_id) when is_binary(group_id) do
    Data.delete(group_id)
  rescue
    _exception -> {:error, :unavailable}
  end

  defp base_url(group_id, rec) do
    if Store.present?(rec["base_url"]) do
      {:ok, rec["base_url"]}
    else
      with {:ok, tenant_id} <- resolve_group_tenant_id(group_id) do
        case DriveSettings.get(tenant_id) do
          {:ok, %{"base_url" => base_url}} -> {:ok, base_url}
          {:error, _} = error -> error
        end
      end
    end
  end

  defp resolve_group_tenant_id(group_id) do
    case Groups.get(group_id) do
      {:ok, group} -> {:ok, group["tenant_id"]}
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp read_record(group_id) do
    case Data.get(group_id) do
      {:ok, rec} -> rec
      _ -> nil
    end
  rescue
    _exception -> nil
  end

  defp complete?(rec) when is_map(rec),
    do:
      rec["enabled"] != false and Store.present?(rec["api_key"]) and
        Store.present?(rec["org_slug"]) and Store.present?(rec["network"]) and
        Store.present?(rec["space"])

  defp complete?(_rec), do: false

  defp text(attrs, current, key, default \\ "") do
    value =
      if Map.has_key?(attrs, key),
        do: attrs[key],
        else: current[key]

    case String.trim(to_string(value || "")) do
      "" -> default
      trimmed -> trimmed
    end
  end

  # Non-blank strings, in order, without repeats; explicit `retired_key_ids`
  # replaces the stored list, while `add_retired_key_ids` /
  # `remove_retired_key_ids` and key rotation operate on the locked row's list.
  defp retired_key_ids(attrs, current, new_api_key_id) do
    if Map.has_key?(attrs, "retired_key_ids") do
      normalize_retired_list(attrs["retired_key_ids"])
    else
      current_retired = normalize_retired_list(current["retired_key_ids"])
      current_key_id = String.trim(to_string(current["api_key_id"] || ""))

      rotated =
        if Store.present?(current_key_id) and Store.present?(new_api_key_id) and
             current_key_id != new_api_key_id,
           do: [current_key_id],
           else: []

      added = normalize_retired_list(attrs["add_retired_key_ids"])
      removed = MapSet.new(normalize_retired_list(attrs["remove_retired_key_ids"]))
      deferred_set = MapSet.new(normalize_retired_list(attrs["defer_retired_key_ids"]))

      base =
        (current_retired ++ rotated ++ added)
        |> Enum.uniq()
        |> Enum.reject(&(&1 == new_api_key_id or MapSet.member?(removed, &1)))

      if MapSet.size(deferred_set) == 0 do
        base
      else
        {to_back, keep_front} = Enum.split_with(base, &MapSet.member?(deferred_set, &1))
        keep_front ++ to_back
      end
    end
  end

  defp normalize_retired_list(value) do
    value
    |> List.wrap()
    |> Enum.map(&String.trim(to_string(&1 || "")))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp required("", key), do: {:error, {:bad_request, "#{key} is required"}}
  defp required(_value, _key), do: :ok

  # Org slugs and network names are DNS labels on the control plane; refusing
  # anything else here keeps a typo out of a URL.
  defp label(value, key) do
    if Regex.match?(~r/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/, value),
      do: :ok,
      else: {:error, {:bad_request, "#{key} must be a DNS label of 1..63 [a-z0-9-]"}}
  end

  defp source_known(source) do
    if source in Data.sources(),
      do: :ok,
      else: {:error, {:bad_request, "source must be one of #{Enum.join(Data.sources(), ", ")}"}}
  end

  defp optional_base_url(""), do: {:ok, ""}

  defp optional_base_url(value) do
    case DriveSettings.normalize_base_url(value) do
      {:ok, base_url} -> {:ok, base_url}
      {:error, message} -> {:error, {:bad_request, message}}
    end
  end

  defp binding_json(rec) do
    rec = rec || %{}

    %{
      "configured" => complete?(rec),
      "enabled" => rec["enabled"] != false and Store.present?(rec["api_key"]),
      "api_key_configured" => Store.present?(rec["api_key"]),
      "api_key_id" => rec["api_key_id"] || "",
      "retired_key_ids" => List.wrap(rec["retired_key_ids"]),
      "base_url" => rec["base_url"] || "",
      "org_slug" => rec["org_slug"] || "",
      "sync_org_id" => rec["sync_org_id"] || "",
      "network" => rec["network"] || "",
      "space" => rec["space"] || "",
      "source" => rec["source"] || "",
      "updated_at" => rec["updated_at"]
    }
  end
end
