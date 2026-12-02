defmodule BridgeForTeams.ChatIdentity do
  @moduledoc """
  Which organization member a chat user is, for Comma for Teams paths that act
  for them (`BridgeForTeams.TeamWorkspaceBridge.resolve_verified_member_binding/1`) and
  for the check before their chat link is confirmed
  (`BridgeForTeams.TeamWorkspaceBridge.verify_provider_link/1`).

  The organization's own record decides, independent of any personal link:

    * Feishu and Lark: the member whose `OrgSsoIdentity` is that provider
      subject;
    * Slack: the active member whose user email is the email Slack gives for
      a full member of the connect's workspace (`verified_email`, read by Comma
      with `users:read.email`), only from a connect whose people are the
      organization's (not `member_scope: "external"`).

  The caller fails closed when that identity cannot be read
  (`identity_unavailable`): an unread identity is never "not a member".

  A chat user's `Comma.ProviderUserLinks` link names a Comma account. For a
  member it must be the member's own: their active Team binding's account or
  their personal link's account (`OrgMembership.personal_comma_user_id`, which
  may be another account of the same person), or, while they have neither, an
  account no other member of the organization holds
  (`BridgeForTeams.OrgCommaAccounts`). Anything else is `{:error, :identity_conflict}`: the link never
  overrides the organization's identity. A chat user the organization does
  not know is taken through their link only when it was confirmed privately
  (`link_confirmed`).
  """

  import Ecto.Query

  alias BridgeForTeams.{OrgCommaAccounts, Repo}

  alias BridgeForTeams.Schema.{
    OrgMemberCommaBinding,
    OrgMembership,
    OrgSsoIdentity,
    Organization,
    User
  }

  @doc """
  The member a chat user is in `org_id`: `{:ok, user_id}`, `:none`, or
  `{:error, :identity_unavailable}` when a Feishu or Lark id's kind cannot be
  told (no valid sealed `provider_subject_type` and no `ou_`/`on_` prefix):
  such an id is never taken for "not a member". A member whose user is not
  `active` is `{:error, :member_inactive}`, never `:none`. `provider` is the
  live connect's.
  """
  @spec member(Ecto.UUID.t(), String.t() | nil, map()) ::
          {:ok, Ecto.UUID.t()} | :none | {:error, :identity_unavailable | :member_inactive}
  def member(org_id, provider, params) when provider in ["feishu", "lark"] do
    subject = text(params[:subject])

    with true <- subject != "",
         {:ok, subject_type} <- subject_type(provider, params[:provider_subject_type], subject) do
      from(i in OrgSsoIdentity,
        join: m in OrgMembership,
        on: m.org_id == i.org_id and m.user_id == i.user_id,
        join: u in User,
        on: u.id == i.user_id,
        where:
          i.org_id == ^org_id and i.provider == ^provider and
            i.provider_subject_type == ^subject_type and i.provider_subject == ^subject,
        distinct: true,
        select: {i.user_id, u.status},
        limit: 2
      )
      |> Repo.all()
      |> one()
    else
      false -> :none
      :error -> {:error, :identity_unavailable}
    end
  end

  def member(org_id, "slack", params) do
    case text(params[:verified_email]) do
      "" ->
        :none

      email ->
        # `users.email` is citext: the match ignores case.
        from(u in User,
          join: m in OrgMembership,
          on: m.user_id == u.id and m.org_id == ^org_id,
          where: u.email == ^email,
          select: {u.id, u.status},
          limit: 2
        )
        |> Repo.all()
        |> one()
    end
  end

  def member(_org_id, _provider, _params), do: :none

  @doc "The member's active Team binding (with its Team Workspace), or `nil`."
  @spec active_binding(Ecto.UUID.t(), Ecto.UUID.t()) :: OrgMemberCommaBinding.t() | nil
  def active_binding(org_id, user_id) do
    from(b in OrgMemberCommaBinding,
      where:
        b.org_id == ^org_id and b.user_id == ^user_id and b.status == "active" and
          not is_nil(b.comma_user_id) and not is_nil(b.team_workspace_id),
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  Whether the Comma account a chat user's link names may be member
  `user_id`'s: `:ok` or `{:error, :identity_conflict}`. No link is `:ok`.
  `binding` is the member's active Team binding (`active_binding/2`) or `nil`;
  the member's personal link is read live.
  """
  @spec check_link(Ecto.UUID.t(), Ecto.UUID.t(), OrgMemberCommaBinding.t() | nil, term()) ::
          :ok | {:error, :identity_conflict}
  def check_link(org_id, user_id, binding, comma_user_id) do
    case text(comma_user_id) do
      "" ->
        :ok

      account ->
        own =
          Enum.reject(
            [binding_account(binding), personal_account(org_id, user_id)],
            &is_nil/1
          )

        cond do
          account in own ->
            :ok

          own != [] ->
            {:error, :identity_conflict}

          OrgCommaAccounts.held_by_another_member?(org_id, user_id, account) ->
            {:error, :identity_conflict}

          true ->
            :ok
        end
    end
  end

  defp binding_account(%OrgMemberCommaBinding{comma_user_id: account}) when is_binary(account),
    do: account

  defp binding_account(_binding), do: nil

  defp personal_account(org_id, user_id) do
    from(m in OrgMembership,
      join: u in User,
      on: u.id == m.user_id,
      join: o in Organization,
      on: o.id == m.org_id,
      where:
        m.org_id == ^org_id and m.user_id == ^user_id and not is_nil(m.personal_comma_user_id) and
          u.status == "active" and o.status == "active",
      select: m.personal_comma_user_id
    )
    |> Repo.one()
  end

  @doc "The active Team binding of the member a privately confirmed link names, or `nil`."
  @spec linked_binding(Ecto.UUID.t(), String.t()) :: OrgMemberCommaBinding.t() | nil
  def linked_binding(org_id, comma_user_id) do
    from(b in OrgMemberCommaBinding,
      where:
        b.org_id == ^org_id and b.comma_user_id == ^comma_user_id and b.status == "active" and
          not is_nil(b.team_workspace_id),
      limit: 2
    )
    |> Repo.all()
    |> case do
      [%OrgMemberCommaBinding{} = binding] -> binding
      _ -> nil
    end
  end

  @doc """
  The active member whose personal link or active Team binding names
  `comma_user_id` (a privately confirmed link's account), or `nil`. One Comma
  account belongs to at most one member of an organization
  (`BridgeForTeams.OrgCommaAccounts`).
  """
  @spec linked_member(Ecto.UUID.t(), String.t()) :: Ecto.UUID.t() | nil
  def linked_member(org_id, comma_user_id) do
    personal =
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        where:
          m.org_id == ^org_id and m.personal_comma_user_id == ^comma_user_id and
            u.status == "active",
        select: m.user_id,
        limit: 2
      )
      |> Repo.all()

    case personal do
      [member_id] ->
        member_id

      [] ->
        case linked_binding(org_id, comma_user_id) do
          %OrgMemberCommaBinding{user_id: member_id} -> member_id
          nil -> nil
        end

      _many ->
        nil
    end
  end

  # An explicit type must be one of the identity's; Feishu and Lark ids say
  # their type by prefix.
  defp subject_type(_provider, raw_type, _subject) when is_binary(raw_type) do
    if raw_type in OrgSsoIdentity.subject_types(), do: {:ok, raw_type}, else: :error
  end

  defp subject_type(_provider, nil, subject) do
    cond do
      String.starts_with?(subject, "ou_") -> {:ok, "open_id"}
      String.starts_with?(subject, "on_") -> {:ok, "union_id"}
      true -> :error
    end
  end

  defp subject_type(_provider, _raw_type, _subject), do: :error

  # A member whose user is stopped is refused, never taken for "not a
  # member": that would let their chat link stand in for them.
  defp one([{user_id, "active"}]), do: {:ok, user_id}
  defp one([{_user_id, _stopped}]), do: {:error, :member_inactive}
  defp one(_none_or_many), do: :none

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(_value), do: ""
end
