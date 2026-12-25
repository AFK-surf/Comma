defmodule SalixAgent.PolicyDecoder do
  @moduledoc """
  Single-authority fail-closed policy decoder and agent policy resolver for
  `SalixAgent` round policies.

  Decoding reads the policy value from `ctx[key]` (atom or string) or
  `ctx[:tool_disclosure][key]` (atom or string). Missing (`nil`), non-map
  contexts, or unrecognized values decode to `:unresolved` so callers fail
  closed.
  """

  @policy_keys [
    :guest_policy,
    :collaboration_policy,
    :privacy_cft_policy,
    :cross_swarm_ask_policy,
    :cxo_dreaming_policy,
    :group_triage_policy
  ]

  @unresolved_policies Map.new(@policy_keys, &{&1, :unresolved})

  @doc """
  Decodes `key` from `ctx` (or `ctx[:tool_disclosure]`) against `allowed_atoms`.
  Returns `:unresolved` when missing, malformed, or unknown.
  """
  @spec decode(term(), atom(), [atom()]) :: atom()
  def decode(ctx, key, allowed_atoms)
      when is_map(ctx) and is_atom(key) and is_list(allowed_atoms) do
    raw = value(ctx, key) || nested_value(ctx, :tool_disclosure, key)
    normalize(raw, allowed_atoms)
  end

  def decode(_ctx, _key, _allowed_atoms), do: :unresolved

  @doc """
  Single-authority resolver for all six round policies from an agent's identity
  and purpose (`%{agent_id, tenant_id, group_id, purpose}`).

  Reads the Group record once via `SalixAgent.GroupContext.get/2` unless the
  caller supplies `:group` (`{:ok, group | nil}` or `{:error, reason}`):
    * its own read takes a missing Group record as `nil` (no Group). A supplied
      `{:error, :not_found}` is not `nil`: it fails closed as below, and
      `SalixAgent.Loops.Capabilities` relies on that;
    * any other failed read, and any supplied `{:error, reason}`, fails
      `collaboration_policy` and `privacy_cft_policy` closed to `:unresolved`;
    * a `nil` / non-map `agent_info` fails all six policies closed to `:unresolved`.

  Returns `{policies_map, privacy_cft_scope}`.
  """
  @spec resolve_agent_policies(map() | nil, keyword()) :: {%{atom() => atom()}, map() | nil}
  def resolve_agent_policies(agent_info, opts \\ [])

  def resolve_agent_policies(agent_info, opts) when is_map(agent_info) do
    agent_id = value(agent_info, :agent_id)
    tenant_id = value(agent_info, :tenant_id)
    group_id = value(agent_info, :group_id)
    purpose = value(agent_info, :purpose)

    group_result =
      case Keyword.fetch(opts, :group) do
        {:ok, result} -> result
        :error -> read_group(group_id, tenant_id)
      end

    {collab_policy, privacy_policy, privacy_scope} =
      case group_result do
        {:ok, group} ->
          collab = resolve_collaboration_policy(purpose, group)
          {privacy, scope} = resolve_privacy_cft_policy(agent_id, purpose, group)
          {collab, privacy, scope}

        {:error, _reason} ->
          {:unresolved, :unresolved, nil}
      end

    policies = %{
      guest_policy: SalixAgent.GuestPolicy.policy_for_purpose(purpose),
      collaboration_policy: collab_policy,
      privacy_cft_policy: privacy_policy,
      cross_swarm_ask_policy: SalixAgent.CrossSwarmAskPolicy.resolve(purpose),
      cxo_dreaming_policy: SalixAgent.CxoDreamingPolicy.resolve(purpose),
      group_triage_policy: SalixAgent.GroupTriagePolicy.resolve(purpose)
    }

    {policies, privacy_scope}
  end

  def resolve_agent_policies(_agent_info, _opts), do: {@unresolved_policies, nil}

  @doc """
  Extracts any already-resolved round policy values from `ctx` (or
  `ctx[:tool_disclosure]`) as string-keyed entries for cross-boundary tool
  contexts (e.g. `SalixIM.Provider.current_tool_context/0`).
  """
  @spec extract_policies(map()) :: %{String.t() => String.t()}
  def extract_policies(ctx) when is_map(ctx) do
    Enum.reduce(@policy_keys, %{}, fn key, acc ->
      case value(ctx, key) || nested_value(ctx, :tool_disclosure, key) do
        val when is_atom(val) and not is_nil(val) ->
          Map.put(acc, Atom.to_string(key), Atom.to_string(val))

        val when is_binary(val) and val != "" ->
          Map.put(acc, Atom.to_string(key), val)

        _ ->
          acc
      end
    end)
  end

  def extract_policies(_ctx), do: %{}

  @doc """
  Explicit `:ordinary` defaults for all round policies, for offline/dump/test
  callers that construct a synthetic context outside `SalixAgent.RoundConfig`.
  """
  @spec ordinary_defaults() :: %{atom() => :ordinary}
  def ordinary_defaults do
    Map.new(@policy_keys, &{&1, :ordinary})
  end

  @doc """
  Fills missing round policy keys on `ctx` with `:ordinary` without overwriting
  any key already present on `ctx` (atom or string) or `ctx[:tool_disclosure]`.
  """
  @spec with_ordinary_defaults(map()) :: map()
  def with_ordinary_defaults(ctx) when is_map(ctx) do
    Enum.reduce(@policy_keys, ctx, fn key, acc ->
      if present?(acc, key) do
        acc
      else
        Map.put(acc, key, :ordinary)
      end
    end)
  end

  defp resolve_collaboration_policy(purpose, round_group) do
    case SalixAgent.CollaborationPolicy.policy_for_purpose(purpose) do
      :ordinary ->
        case round_group do
          %{"purpose" => "collaboration"} -> :sandbox_restricted
          _ -> :ordinary
        end

      policy ->
        policy
    end
  end

  defp resolve_privacy_cft_policy(agent_id, purpose, round_group) do
    project_kind = if is_map(round_group), do: round_group["project_kind"]

    scope =
      if is_binary(agent_id) and agent_id != "" and
           SalixAgent.PrivacyCftPolicy.privacy_purpose?(purpose) do
        case SalixStore.PrivacyCftBindings.worker_scope(agent_id) do
          {:ok, %{"agent_id" => ^agent_id} = scope} -> scope
          _none_or_error -> nil
        end
      end

    {SalixAgent.PrivacyCftPolicy.resolve(purpose, project_kind, scope), scope}
  end

  defp read_group(group_id, tenant_id)
       when is_binary(group_id) and group_id != "" and is_binary(tenant_id) and tenant_id != "" do
    case SalixAgent.GroupContext.get(group_id, tenant_id) do
      {:ok, group} -> {:ok, group}
      {:error, :not_found} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_group(_group_id, _tenant_id), do: {:ok, nil}

  defp present?(ctx, key) do
    Map.has_key?(ctx, key) or Map.has_key?(ctx, Atom.to_string(key)) or
      not is_nil(nested_value(ctx, :tool_disclosure, key))
  end

  defp normalize(value, allowed_atoms) when is_atom(value) do
    if value in allowed_atoms, do: value, else: :unresolved
  end

  defp normalize(value, allowed_atoms) when is_binary(value) do
    Enum.find(allowed_atoms, :unresolved, &(Atom.to_string(&1) == value))
  end

  defp normalize(_other, _allowed_atoms), do: :unresolved

  defp value(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} when not is_nil(val) -> val
      _ -> Map.get(map, Atom.to_string(key))
    end
  end

  defp nested_value(map, parent_key, child_key) do
    case value(map, parent_key) do
      nested when is_map(nested) -> value(nested, child_key)
      _ -> nil
    end
  end
end
