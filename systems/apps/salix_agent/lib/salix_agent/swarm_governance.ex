defmodule SalixAgent.SwarmGovernance do
  @moduledoc """
  Salix's reading of a CFT organization's strict Swarm governance: the Group
  record's `strict_governance` and `lead_principals`, both written only by the
  CFT sync (`BridgeForTeams.InboundPrincipals`, `BridgeForTeams.SwarmGovernance`).

  A Group without `strict_governance: true` is not governed, and every caller
  behaves as before. A governed Group's leads are its `lead_principals`: the
  provider user keys (`provider_user|<connect_id>|<open_id>`) of the Swarm's one
  explicit lead on each Feishu and Lark connect. The organization owner is not
  in it unless the owner is the lead; the owner manages the Swarm from the CFT
  dashboard.
  """

  alias SalixAgent.Principal

  @doc """
  Whether the Group record is under strict Swarm governance. A `privacy`
  Group never is, whatever it says: there each person's sign-in is theirs
  alone, and no lead's serves anyone else (`Salix.Bindings.IMUserAccounts`).
  """
  @spec strict?(map() | nil) :: boolean()
  def strict?(%{"project_kind" => "privacy"}), do: false
  def strict?(%{"strict_governance" => true}), do: true
  def strict?(_group), do: false

  @doc "Whether the provider user key `key` is one of the Group's leads."
  @spec lead?(map(), String.t() | nil) :: boolean()
  def lead?(group, key) when is_binary(key) and key != "", do: key in lead_keys(group)
  def lead?(_group, _key), do: false

  @doc """
  Whether an OAuth binding (as `Salix.Control.OAuthBindings` details it) is a
  current lead's: its `owner` (a personal credential) is one of the leads'
  provider user keys, or, for a credential with no owner, the person who
  connected it (`authorized_by`) is a lead now: a lead's provider user key
  (`oauth.request_authorization` in a chat) or `bft_user|<id>` with the id in
  `lead_user_ids` (the CFT dashboard). The account's own `provider_account_id`
  is never compared: a sign-in through the tenant's OAuth app has an open_id
  of that app, not of the Swarm's bot app. A binding with neither is nobody's
  and is no lead's.
  """
  @spec lead_binding?(map(), map()) :: boolean()
  def lead_binding?(group, binding) when is_map(binding) do
    case {present(binding["owner"]), present(binding["authorized_by"])} do
      {nil, nil} -> false
      {nil, "bft_user|" <> user_id} -> user_id in lead_user_ids(group)
      {nil, by} -> lead?(group, by)
      {owner, _by} -> lead?(group, owner)
    end
  end

  def lead_binding?(_group, _binding), do: false

  @governed_providers ~w(feishu lark)

  @doc """
  The one governance check of every credential read
  (`SalixAgent.OAuthCredentials`, `Salix.Bindings.MCPCredentials`). The
  provider is the stored binding's (`binding`'s `provider`, and the
  `provider_key` of a binding of another kind), never the caller's: a caller
  that names another provider (`requested_provider`, blank for none) is
  refused with `:provider_mismatch`. A Feishu or Lark credential of
  a Group under strict governance is `:not_lead` unless it is a current
  lead's (`lead_binding?/2` over `attribution`, the binding or its
  connection). `group` is the Group record, or a function that reads it,
  called only for a Feishu or Lark credential; a Group that cannot be read
  is `:group_unavailable`.
  """
  @spec authorize_credential(
          map() | (-> {:ok, map()} | {:error, term()}),
          map(),
          String.t() | nil,
          map()
        ) :: :ok | {:error, :provider_mismatch | :not_lead | :group_unavailable}
  def authorize_credential(group, binding, requested_provider, attribution) do
    stored =
      for key <- ["provider", "provider_key"], value = present(binding[key]), do: value

    requested = present(requested_provider)

    cond do
      stored == [] or (requested != nil and requested not in stored) ->
        {:error, :provider_mismatch}

      Enum.any?(stored, &(&1 in @governed_providers)) ->
        case if(is_function(group, 0), do: group.(), else: {:ok, group || %{}}) do
          {:ok, group} ->
            if not strict?(group) or lead_binding?(group, attribution),
              do: :ok,
              else: {:error, :not_lead}

          {:error, _reason} ->
            {:error, :group_unavailable}
        end

      true ->
        :ok
    end
  end

  @doc "Whether `provider` is one strict governance checks: Feishu and Lark."
  @spec governed_provider?(term()) :: boolean()
  def governed_provider?(provider), do: provider in @governed_providers

  @doc "The CFT user ids of the Group's leads (`lead_user_ids`, written by the CFT sync)."
  @spec lead_user_ids(map()) :: [String.t()]
  def lead_user_ids(%{"lead_user_ids" => ids}) when is_list(ids),
    do: Enum.filter(ids, &is_binary/1)

  def lead_user_ids(_group), do: []

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  @doc """
  The open_ids of the Group's leads on `connect_id`, or on any connect when it
  is `nil`.
  """
  @spec lead_open_ids(map(), String.t() | nil) :: [String.t()]
  def lead_open_ids(group, connect_id) do
    for key <- lead_keys(group),
        {:ok, {:provider_user, lead_connect, open_id}} <- [Principal.decode(key)],
        is_nil(connect_id) or lead_connect == connect_id,
        uniq: true,
        do: open_id
  end

  @doc """
  The provider user key of the person a tool call acts for: the sender, or
  the person a schedule, Loop or API key was made by. `nil` for anyone else.
  """
  @spec requester_key(map()) :: String.t() | nil
  def requester_key(ctx) when is_map(ctx),
    do: ctx |> SalixStore.ActingPerson.origin() |> Principal.from_origin() |> person_key()

  def requester_key(_ctx), do: nil

  @doc """
  The Group record of a tool call's Group, for a governance check: `{:ok, group}`
  (an empty map for a Group that is gone), or `{:error, reason}` when it could
  not be read, so the caller fails closed.
  """
  @spec group(String.t() | nil, String.t() | nil) :: {:ok, map()} | {:error, term()}
  def group(group_id, tenant_id \\ nil)

  def group(group_id, tenant_id) when is_binary(group_id) and group_id != "" do
    case tenant(group_id, tenant_id) do
      nil ->
        {:ok, %{}}

      tenant_id ->
        case SalixAgent.GroupContext.get(group_id, tenant_id) do
          {:ok, group} -> {:ok, group}
          {:error, :not_found} -> {:ok, %{}}
          {:error, _reason} = error -> error
        end
    end
  end

  def group(_group_id, _tenant_id), do: {:ok, %{}}

  defp tenant(_group_id, tenant_id) when is_binary(tenant_id) and tenant_id != "", do: tenant_id

  # A malformed Group id names no Group record.
  defp tenant(group_id, _tenant_id) do
    SalixStore.Ids.tenant_id_from_group!(group_id)
  rescue
    _invalid_id in [ArgumentError, MatchError] -> nil
  end

  defp lead_keys(%{"lead_principals" => keys}) when is_list(keys),
    do: Enum.filter(keys, &is_binary/1)

  defp lead_keys(_group), do: []

  defp person_key({:provider_user, _connect, _user} = principal), do: Principal.encode!(principal)
  defp person_key({:schedule, _id, creator}), do: person_key(creator)
  defp person_key({:api_key, _id, creator}), do: person_key(creator)
  defp person_key(_nobody), do: nil
end
