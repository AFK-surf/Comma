defmodule Salix.Bindings.IMUserAccounts do
  @moduledoc """
  The Feishu or Lark people who signed in for a Group, for the reads a
  connect makes as one of them (`Salix.Bindings.IMFeishuUserAccounts`,
  `Salix.Bindings.IMLarkUserAccounts`): the Group's OAuth Bindings of the
  provider. A token is resolved, and refreshed when it expires, by the managed
  OAuth owner (`SalixAgent.OAuthCredentials`).

  A sign-in with an `"owner"` belongs to that person: a person's own sign-in
  in a chat (`oauth.request_authorization` without `shared`), and a member's
  own sign-in (alias `<provider>-member`, `CommaWeb.PluginConnections`), made
  with the bot app their scan made or, in a Team Workspace, with the
  organization's app. In a Group that is not under strict governance it is
  listed and resolved only for a read that acts for its owner
  (`acts_for_owner?/2`). For a read for anyone else, or for nobody, it does
  not exist, so one person cannot read as another. A sign-in with no owner
  (`shared: true` in a chat, or an account connected on the CFT dashboard,
  which carries only `authorized_by`) is the whole Group's.

  The team calendar (the picker and the sync of the calendars a team picked,
  `Salix.Bindings.LarkCalendarEnrollment`, `Salix.Bindings.LarkCalendarSource`)
  reads for nobody, so it never uses a person's own sign-in: only the app, a
  shared sign-in and an account connected on the CFT dashboard. Only the
  members' calendars (calendar scope `members`) read one person's own primary
  calendar with that person's own sign-in from a chat, for that person's
  meetings: those reads are marked `"member_calendar" => true`, and
  `Salix.Bindings.LarkCalendarSource` makes them only for the meeting
  calendar that holds that person's own calendar. A member's own sign-in
  (alias `<provider>-member`) stays theirs alone, for these reads too.

  Under the CFT organization's strict Swarm governance (the Group's
  `strict_governance`, `SalixAgent.SwarmGovernance`) only a current lead's
  sign-in exists, for every read (`SwarmGovernance.lead_binding?/2`: who owns
  or connected it, never its open_id, which belongs to the OAuth app), and it
  serves every read the Swarm takes, whoever asks: the lead's people read
  with the lead's account. A member's own sign-in still needs its owner. The
  list reads the Group on each call, and a token is checked again by
  `SalixAgent.OAuthCredentials`, so a sign-in of a person who is no longer the
  lead stops working once the CFT sync writes the new lead, without its token
  being revoked. A Group that cannot be read lists nothing.

  A token resolves only for an account `list/3` gives the same read
  (`access_token/5`), so naming another person's alias does not get past it.

  A `privacy` Group (the CFT organization's privacy bot) has one more rule
  that nothing above changes, not strict governance either: a read sees only
  the read-only sign-in of the person its tool call acts for, through the
  connect the read goes through (`privacy_im.sign_in`,
  `SalixStore.PrivacyCftBindings.sign_in_alias/3`). It is read by its fixed
  id, so the Group's bindings are never listed; a read for nobody sees none.
  """

  alias Salix.Control.{Groups, OAuthBindings}
  alias SalixAgent.{OAuthCredentials, SwarmGovernance}
  alias SalixStore.PrivacyCftBindings

  @doc "The signed-in people of `provider` that a read `acting` for someone may use."
  @spec list(String.t(), String.t(), map()) :: {:ok, [map()]} | {:error, term()}
  def list(provider, group_id, acting) do
    with {:ok, governed?} <- governance(group_id) do
      if governed? == :privacy do
        with {:ok, binding} <- privacy_binding(provider, group_id, acting),
             do: {:ok, binding |> List.wrap() |> Enum.map(&account/1)}
      else
        {
          :ok,
          for %{"provider" => ^provider} = binding <- OAuthBindings.list(group_id),
              visible?(provider, binding, acting, governed? != :any),
              governed? == :any or governed?.(binding) do
            account(binding)
          end
        }
      end
    end
  end

  defp account(binding) do
    %{
      "alias" => binding["alias"],
      "open_id" => binding["provider_account_id"],
      "name" => binding["provider_account_name"],
      "status" => binding["status"]
    }
  end

  @doc """
  The user access token of the account `alias_name`, as the env var
  `env_var` of `provider` resolves it, only when `list/3` gives that account
  to the same read (`acting` names its `"group_id"`): else `{:error, :not_found}`.
  """
  @spec access_token(String.t(), String.t(), String.t(), String.t(), map()) ::
          {:ok, String.t()} | {:error, term()}
  def access_token(provider, env_var, agent_id, alias_name, acting) do
    with {:ok, opts} <- usable(provider, alias_name, acting) do
      entry = %{
        "env_var" => env_var,
        "provider" => provider,
        "alias" => alias_name,
        "value" => "access_token"
      }

      case OAuthCredentials.resolve(agent_id, [entry], opts) do
        {:ok, %{^env_var => token}} -> {:ok, token}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  Whether a read `acting` for someone acts for the owner of `binding`: the
  person of its tool call is the binding's `"owner"`
  (`SalixAgent.OAuthCredentials.usable_by?/2`), or is the provider user who
  writes to the connect the read goes through and whose open_id is the
  binding's account. A member's own bot only takes messages from them, and an
  open_id names one person to one app. A read that acts for nobody (an Agent,
  a schedule no person made) never does.
  """
  @spec acts_for_owner?(map(), map()) :: boolean()
  def acts_for_owner?(binding, acting) do
    person = OAuthCredentials.origin_person(field(acting, "trusted_origin"))

    present?(binding["owner"]) and is_binary(person) and
      (OAuthCredentials.usable_by?(binding, person) or own_bot_user?(person, binding, acting))
  end

  defp own_bot_user?(person, binding, acting) do
    case SalixAgent.Principal.decode(person) do
      {:ok, {:provider_user, connect_id, open_id}} ->
        present?(open_id) and open_id == binding["provider_account_id"] and
          connect_id == field(acting, "connect_id")

      _other ->
        false
    end
  end

  @doc """
  Whether the Group has a member's own sign-in (alias `<provider>-member`)
  made with the organization's own app (`app_source` kind
  `tenant_oauth_app`, `SalixWeb.OAuthFlow`). A sign-in made with a member's
  own scanned bot does not count. It says nothing of who may use the
  sign-in: `access_token/5` still resolves it only for its owner.
  """
  @spec member_connect?(String.t(), String.t()) :: boolean()
  def member_connect?(provider, group_id) do
    alias_name = member_alias(provider)

    privacy?(group_id) == false and
      Enum.any?(OAuthBindings.list(group_id), fn binding ->
        binding["provider"] == provider and binding["alias"] == alias_name and
          binding["enabled"] != false and organization_app_grant?(binding["connection_id"])
      end)
  end

  defp organization_app_grant?(connection_id) when is_binary(connection_id) do
    match?(
      {:ok, %{"app_source" => %{"kind" => "tenant_oauth_app"}}},
      SalixStore.OAuth.get(connection_id)
    )
  end

  defp organization_app_grant?(_connection_id), do: false

  # The options the token resolves with: none for an account `list/3` gives
  # the read; in a `privacy` Group, the one binding read for the person,
  # resolved only for them and without listing the Group.
  defp usable(provider, alias_name, acting) do
    with group_id when is_binary(group_id) and group_id != "" <- field(acting, "group_id"),
         {:ok, governed?} <- governance(group_id) do
      if governed? == :privacy,
        do: usable_privacy(provider, group_id, alias_name, acting),
        else: usable_listed(provider, group_id, alias_name, acting)
    else
      _hidden -> {:error, :not_found}
    end
  end

  defp usable_privacy(provider, group_id, alias_name, acting) do
    case privacy_binding(provider, group_id, acting) do
      {:ok, %{"alias" => ^alias_name, "owner" => owner} = binding} ->
        {:ok, [bindings: [binding], acting_for: owner]}

      _hidden ->
        {:error, :not_found}
    end
  end

  defp usable_listed(provider, group_id, alias_name, acting) do
    with {:ok, accounts} <- list(provider, group_id, acting),
         true <- Enum.any?(accounts, &(&1["alias"] == alias_name)) do
      {:ok, []}
    else
      _hidden -> {:error, :not_found}
    end
  end

  # In a `privacy` Group a read sees one sign-in at most: the read-only
  # sign-in of the person its tool call acts for, made through the connect the
  # read goes through, owned by that person. It is read by its fixed id
  # (`SalixStore.PrivacyCftBindings.sign_in_alias/3`), never by listing the
  # Group, and no governance, shared sign-in or calendar read changes it. A
  # read for nobody, or for anyone else, sees none.
  defp privacy_binding(provider, group_id, acting) do
    person = OAuthCredentials.origin_person(field(acting, "trusted_origin"))

    with true <- is_binary(person),
         {:ok, {:provider_user, connect_id, open_id}} <- SalixAgent.Principal.decode(person),
         true <- connect_id == field(acting, "connect_id"),
         alias_name = PrivacyCftBindings.sign_in_alias(provider, connect_id, open_id),
         binding_id = PrivacyCftBindings.sign_in_binding_id(provider, alias_name),
         {:ok, binding} <- OAuthBindings.get_detail(group_id, binding_id) do
      if binding["provider"] == provider and binding["alias"] == alias_name and
           binding["group_id"] == group_id and present?(binding["owner"]) and
           binding["owner"] == person and binding["enabled"] != false,
         do: {:ok, binding},
         else: {:ok, nil}
    else
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} = error -> error
      _nobody -> {:ok, nil}
    end
  end

  # Whose reads may see `binding`, before strict governance keeps only a
  # lead's: a member's own sign-in only its owner's; another person's own
  # sign-in only its owner's and a members' calendar read's (never the team
  # calendar's), unless the Group is governed, where a lead's serves everyone;
  # a sign-in with no owner every read's.
  defp visible?(provider, binding, acting, governed?) do
    cond do
      binding["alias"] == member_alias(provider) -> acts_for_owner?(binding, acting)
      not present?(binding["owner"]) -> true
      governed? -> true
      true -> acts_for_owner?(binding, acting) or field(acting, "member_calendar") == true
    end
  end

  defp member_alias(provider), do: provider <> "-member"

  # The bindings a governed Group lets a read use: those of its current
  # leads. Any binding of a Group that is not governed.
  # `:privacy` for a `privacy` Group, whatever else it says.
  defp governance(group_id) do
    case Groups.get(group_id) do
      {:ok, %{"project_kind" => "privacy"}} ->
        {:ok, :privacy}

      {:ok, group} ->
        if SwarmGovernance.strict?(group),
          do: {:ok, &SwarmGovernance.lead_binding?(group, &1)},
          else: {:ok, :any}

      {:error, :not_found} ->
        {:ok, :any}

      {:error, _reason} = error ->
        error
    end
  end

  defp privacy?(group_id), do: match?({:ok, :privacy}, governance(group_id))

  defp field(acting, key) when is_map(acting), do: acting[key]
  defp field(_acting, _key), do: nil

  defp present?(value), do: is_binary(value) and value != ""
end
