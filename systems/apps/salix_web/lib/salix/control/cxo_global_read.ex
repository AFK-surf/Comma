defmodule Salix.Control.CxoGlobalRead do
  @moduledoc """
  Salix's side of an Organization's CXO global read
  (`BridgeForTeams.CxoGlobalRead` is the authority): the `cxo_global_read`
  flag on the tenant's `"cxo"` Groups (`Salix.Control.Groups`) and the target
  projection (`SalixStore.CxoReadTargets`).

  `apply/2` takes the whole answer BridgeForTeams built from nothing:

    * `"enabled" => false`: each named `"cxo"` Group gets `cxo_global_read:
      false` first, then every target row of the tenant is deleted.
    * `"enabled" => true`: the targets are written first (the tenant's whole
      set, replaced in one transaction), then each named `"cxo"` Group gets
      the flag it is given (`true` for the active one, `false` for an
      archived one).

  A target is kept only when its Group exists in the tenant, is not hidden (a
  Collaborative Task's Group), and is no `"cxo"` or `"privacy"` Group. The
  Group is read only when it first becomes a target; one already in the
  projection is kept without a read. A
  target Group that does not exist (yet) is left out and named in
  `"missing"`, and so is a `"cxo"` Group that must be turned on: BridgeForTeams
  retries the sync until it exists. A hidden Group or one of a refused kind is
  left out and named in `"rejected"`. A Group id of another tenant, an unknown target kind
  or a malformed time refuses the whole request and writes nothing.
  """

  require Logger

  alias Salix.Control.Groups
  alias SalixStore.{CxoReadTargets, Ids}

  @max_targets 10_000
  @refused_kinds ~w(cxo privacy)

  @doc """
  Applies one CXO global read sync for `tenant_id`. `request`:

      %{
        "enabled" => boolean,
        "cxo_groups" => [%{"group_id" => id, "enabled" => boolean}],
        "targets" => [%{"group_id" => id, "target_kind" => kind, "visible_from" => DateTime}]
      }

  `{:ok, %{"targets" => count, "missing" => ids, "rejected" => ids}}`, or
  `{:error, {:bad_request, message}}` for a request that can never apply,
  or the storage error.
  """
  @spec apply(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply(tenant_id, request, opts \\ [])

  def apply(tenant_id, %{"enabled" => enabled} = request, opts) when is_boolean(enabled) do
    with :ok <- valid_tenant(tenant_id),
         {:ok, cxo_groups} <- cxo_groups(tenant_id, request["cxo_groups"] || []),
         {:ok, targets} <- targets(tenant_id, if(enabled, do: request["targets"] || [], else: [])) do
      if enabled,
        do: enable(tenant_id, cxo_groups, targets, Keyword.get(opts, :get_group, &Groups.get/1)),
        else: disable(tenant_id, cxo_groups)
    end
  end

  def apply(_tenant_id, _request, _opts),
    do: {:error, {:bad_request, "invalid cxo global read request"}}

  # Turning off never waits for a Group: one that is gone has no flag.
  defp disable(tenant_id, cxo_groups) do
    with :ok <- set_flags(tenant_id, Enum.map(cxo_groups, &{elem(&1, 0), false}), []),
         :ok <- CxoReadTargets.clear(tenant_id) do
      {:ok, %{"targets" => 0, "missing" => [], "rejected" => []}}
    end
  end

  defp enable(tenant_id, cxo_groups, targets, get_group) do
    with {:ok, existing} <- CxoReadTargets.group_ids(tenant_id),
         {:ok, kept, missing, rejected} <- admissible(tenant_id, targets, existing, get_group),
         :ok <- CxoReadTargets.replace(tenant_id, kept) do
      flags_missing =
        case set_flags(tenant_id, cxo_groups, []) do
          :ok -> {:ok, []}
          {:missing, ids} -> {:ok, ids}
          {:error, _reason} = error -> error
        end

      with {:ok, flag_missing} <- flags_missing do
        {:ok,
         %{
           "targets" => length(kept),
           "missing" => Enum.sort(missing ++ flag_missing),
           "rejected" => Enum.sort(rejected)
         }}
      end
    end
  end

  # A `"cxo"` Group that must be turned on and does not exist yet is missing;
  # one that must be turned off and is gone has nothing to turn off.
  defp set_flags(_tenant_id, [], []), do: :ok
  defp set_flags(_tenant_id, [], missing), do: {:missing, Enum.reverse(missing)}

  defp set_flags(tenant_id, [{group_id, enabled} | rest], missing) do
    case Groups.set_cxo_global_read(group_id, tenant_id, enabled) do
      {:ok, _group} ->
        set_flags(tenant_id, rest, missing)

      {:error, :not_found} ->
        set_flags(tenant_id, rest, if(enabled, do: [group_id | missing], else: missing))

      {:error, _reason} = error ->
        error
    end
  end

  # A Group already in the projection passed this check when it became a
  # target, and what it checks does not change: its tenant and kind are fixed
  # when it is made, and a Collaborative Task's Group is made hidden. Only a
  # new target is read, so a sync of an unchanged set reads no Group.
  defp admissible(tenant_id, targets, existing, get_group) do
    Enum.reduce_while(targets, {:ok, [], [], []}, fn target, {:ok, kept, missing, rejected} ->
      verdict =
        if MapSet.member?(existing, target.group_id),
          do: :ok,
          else: admit(get_group.(target.group_id), tenant_id)

      case verdict do
        :ok -> {:cont, {:ok, [target | kept], missing, rejected}}
        :missing -> {:cont, {:ok, kept, [target.group_id | missing], rejected}}
        :rejected -> {:cont, {:ok, kept, missing, [target.group_id | rejected]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, kept, missing, rejected} -> {:ok, Enum.reverse(kept), missing, rejected}
      error -> error
    end
  end

  defp admit({:ok, %{"tenant_id" => tenant_id} = group}, tenant_id) do
    cond do
      group["project_kind"] in @refused_kinds -> refused("kind")
      group["hidden"] == true or group["purpose"] == "collaboration" -> refused("hidden")
      true -> :ok
    end
  end

  defp admit({:ok, _group}, _tenant_id), do: refused("tenant")
  defp admit({:error, :not_found}, _tenant_id), do: :missing
  defp admit({:error, _reason} = error, _tenant_id), do: error

  defp refused(reason) do
    Logger.warning("salix_cxo_global_read_target_refused", reason: reason)
    :rejected
  end

  defp valid_tenant(tenant_id) do
    if is_binary(tenant_id) and Ids.valid_tenant_id?(tenant_id),
      do: :ok,
      else: {:error, {:bad_request, "invalid tenant_id"}}
  end

  defp cxo_groups(tenant_id, groups) when is_list(groups) do
    Enum.reduce_while(groups, {:ok, []}, fn
      %{"group_id" => group_id, "enabled" => enabled}, {:ok, acc}
      when is_binary(group_id) and is_boolean(enabled) ->
        if Ids.valid_group_id_for_tenant?(group_id, tenant_id),
          do: {:cont, {:ok, [{group_id, enabled} | acc]}},
          else: {:halt, {:error, {:bad_request, "cxo group must belong to the tenant"}}}

      _other, _acc ->
        {:halt, {:error, {:bad_request, "invalid cxo group"}}}
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp cxo_groups(_tenant_id, _groups), do: {:error, {:bad_request, "invalid cxo groups"}}

  defp targets(_tenant_id, targets) when is_list(targets) and length(targets) > @max_targets,
    do: {:error, {:bad_request, "at most #{@max_targets} targets"}}

  defp targets(tenant_id, targets) when is_list(targets) do
    Enum.reduce_while(targets, {:ok, %{}}, fn target, {:ok, acc} ->
      case target(tenant_id, target) do
        {:ok, target} -> {:cont, {:ok, Map.put(acc, target.group_id, target)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, by_group} -> {:ok, by_group |> Map.values() |> Enum.sort_by(& &1.group_id)}
      error -> error
    end
  end

  defp targets(_tenant_id, _targets), do: {:error, {:bad_request, "invalid targets"}}

  defp target(tenant_id, %{
         "group_id" => group_id,
         "target_kind" => kind,
         "visible_from" => %DateTime{} = visible_from
       })
       when is_binary(group_id) do
    cond do
      not Ids.valid_group_id_for_tenant?(group_id, tenant_id) ->
        {:error, {:bad_request, "target group must belong to the tenant"}}

      kind not in CxoReadTargets.kinds() ->
        {:error, {:bad_request, "unknown target kind"}}

      true ->
        {:ok,
         %{
           group_id: group_id,
           target_kind: kind,
           visible_from: DateTime.shift_zone!(visible_from, "Etc/UTC")
         }}
    end
  end

  defp target(_tenant_id, _target), do: {:error, {:bad_request, "invalid target"}}
end
