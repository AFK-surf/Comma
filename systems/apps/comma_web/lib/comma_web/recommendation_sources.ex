defmodule CommaWeb.RecommendationSources do
  @moduledoc false

  alias CommaWeb.RecommendationSourceCatalog

  # These apps read through Salix OAuth Group bindings only. An active Composio
  # account for one of them is never a Routine source, with or without a
  # native binding.
  @native_only_apps ~w(github linear notion slack)

  def discover(workspace), do: discover(workspace, workspace["owner_user_id"], "member", [])

  def discover(workspace, user_id, mode \\ "member"),
    do: discover(workspace, user_id, mode, [])

  def discover(
        %{"salix_tenant_id" => tenant_id, "default_group_id" => group_id} = workspace,
        user_id,
        mode,
        existing_sources
      )
      when mode in ~w(generic member) and is_list(existing_sources) do
    with :ok <- member_scope(workspace, user_id),
         native = discover_oauth(tenant_id, group_id),
         asc = discover_app_store_connect(tenant_id, group_id),
         {:ok, composio} <- discover_composio(workspace, user_id, existing_sources) do
      {:ok,
       (native ++ asc ++ composio)
       |> Enum.uniq_by(& &1["connectionId"])
       |> Enum.sort_by(&{&1["appName"], &1["label"], &1["connectionId"]})
       |> Enum.take(12)}
    end
  end

  @doc """
  Returns member-only OAuth providers (`feishu`, `lark`) that have personal
  bindings under a non-canonical alias while lacking the canonical alias that
  Routine reads (`RecommendationPreviewCatalog.binding_alias/1`).
  """
  def alias_mismatches(group_id) when is_binary(group_id) and group_id != "" do
    group_id
    |> Salix.Control.OAuthBindings.list()
    |> alias_mismatches_from_bindings()
  end

  def alias_mismatches(_), do: %{}

  @doc false
  def alias_mismatches_from_bindings(bindings) when is_list(bindings) do
    tracked =
      Enum.filter(bindings, fn binding ->
        provider = to_string(binding["provider"] || "")
        CommaWeb.RecommendationPreviewCatalog.member_only?(provider)
      end)

    canonical_present =
      for binding <- tracked,
          provider = to_string(binding["provider"] || ""),
          owner = binding["owner"],
          owner not in [nil, ""],
          to_string(binding["alias"] || "") ==
            CommaWeb.RecommendationPreviewCatalog.binding_alias(provider),
          into: MapSet.new(),
          do: {provider, owner}

    tracked
    |> Enum.filter(fn binding ->
      provider = to_string(binding["provider"] || "")
      alias_ = to_string(binding["alias"] || "")
      owner = binding["owner"]
      canonical = CommaWeb.RecommendationPreviewCatalog.binding_alias(provider)

      owner not in [nil, ""] and alias_ != "" and alias_ != canonical and
        not MapSet.member?(canonical_present, {provider, owner})
    end)
    |> Enum.group_by(&to_string(&1["provider"]), &to_string(&1["alias"]))
    |> Map.new(fn {provider, aliases} -> {provider, aliases |> Enum.uniq() |> Enum.sort()} end)
  end

  defp member_scope(%{"owner_user_id" => user_id}, user_id) when is_binary(user_id), do: :ok
  defp member_scope(_, _), do: {:error, :forbidden}

  defp discover_oauth(_tenant_id, group_id) do
    group_id
    |> Salix.Control.OAuthBindings.list()
    |> Enum.filter(fn binding ->
      (CommaWeb.RecommendationPreviewCatalog.managed?(binding["provider"]) or
         CommaWeb.RecommendationPreviewCatalog.member_only?(binding["provider"])) and
        binding["alias"] ==
          CommaWeb.RecommendationPreviewCatalog.binding_alias(binding["provider"]) and
        binding["status"] == "active" and
        binding["enabled"] != false
    end)
    |> Enum.map(fn binding ->
      source(
        "managed_oauth",
        binding["provider"],
        binding["binding_id"],
        if(present?(binding["provider_account_name"]),
          do: binding["provider_account_name"],
          else: RecommendationSourceCatalog.app_name(binding["provider"])
        ),
        %{"toolkit" => binding["provider"]}
      )
    end)
  end

  defp discover_app_store_connect(tenant_id, group_id) do
    if Salix.Control.Plugins.plugin_enabled?(tenant_id, group_id, "app-store-connect") do
      case asc_account_mod().get_active_account(tenant_id, group_id) do
        {:ok, %{"binding_id" => binding_id} = account} when is_binary(binding_id) ->
          if present?(clean(binding_id)) do
            label =
              if present?(clean(account["default_app_name"])),
                do: clean(account["default_app_name"]),
                else: RecommendationSourceCatalog.app_name("app_store_connect")

            [
              source(
                "app_store_connect",
                "app_store_connect",
                binding_id,
                label,
                %{"toolkit" => "app_store_connect"}
              )
            ]
          else
            []
          end

        _ ->
          []
      end
    else
      []
    end
  end

  defp asc_account_mod,
    do:
      SystemsRuntime.get_env(
        :comma_web,
        :recommendation_asc_account_mod,
        SalixAgent.AppStoreConnect.Account
      )

  defp discover_composio(
         %{"salix_tenant_id" => tenant_id, "default_group_id" => group_id} = workspace,
         user_id,
         existing_sources
       ) do
    case Salix.Composio.list_all_group_connected_accounts(tenant_id, group_id) do
      {:ok, accounts} when is_list(accounts) ->
        excluded = Comma.Recommendations.excluded_composio_accounts(workspace["id"], user_id)

        usable =
          accounts
          |> Enum.filter(&(&1["user_id"] == group_id))
          |> Enum.flat_map(&usable_composio_account/1)
          |> Enum.reject(&MapSet.member?(excluded, &1.id))

        bindings =
          workspace
          |> CommaWeb.MemberSourceAdoption.adopt(user_id, usable)
          |> Map.drop(@native_only_apps)

        {:ok,
         usable
         |> selected_accounts(bindings)
         |> Enum.map(&composio_source/1)}

      {:error, :not_configured} ->
        if existing_composio_choice?(workspace["id"], user_id, existing_sources),
          do: {:error, {:composio_source_discovery_failed, :not_configured}},
          else: {:ok, []}

      {:error, reason} ->
        {:error, {:composio_source_discovery_failed, reason}}

      other ->
        {:error, {:composio_source_discovery_failed, other}}
    end
  end

  # A saved Composio Slack source or consent is not a Routine choice: Slack
  # reads use the managed binding, so it neither requires Composio nor
  # surfaces a Composio account.
  defp existing_composio_choice?(workspace_id, user_id, sources) do
    Enum.any?(sources, fn source ->
      source["kind"] == "composio" and source["appId"] not in @native_only_apps
    end) or map_size(composio_bindings(workspace_id, user_id)) > 0
  end

  defp composio_bindings(workspace_id, user_id) do
    workspace_id
    |> Comma.MemberSourceConsents.bindings(user_id)
    |> Map.drop(@native_only_apps)
  end

  # Every account the member consented to is its own source; a toolkit
  # without consent keeps its newest account.
  defp selected_accounts(accounts, bindings) do
    candidates = Map.new(newest_account_per_toolkit(accounts), &{&1.toolkit, [&1]})

    bindings
    |> Enum.reduce(candidates, fn {toolkit, ids}, selected ->
      Map.put(
        selected,
        toolkit,
        Enum.map(ids, fn id ->
          Enum.find(accounts, &(&1.toolkit == toolkit and &1.id == id)) ||
            %{toolkit: toolkit, id: id}
        end)
      )
    end)
    |> Map.values()
    |> List.flatten()
  end

  defp usable_composio_account(account) when is_map(account) do
    status = clean(account["status"]) |> String.downcase()

    toolkit =
      clean(get_in(account, ["toolkit", "slug"]) || account["toolkit_slug"] || account["toolkit"])
      |> String.downcase()

    id = clean(account["id"] || account["connected_account_id"])

    if status in ["active", "connected", "ready"] and present?(toolkit) and present?(id) and
         RecommendationSourceCatalog.supported_composio_toolkit?(toolkit) and
         toolkit not in @native_only_apps,
       do: [%{toolkit: toolkit, id: id, connected_at: connected_at(account)}],
       else: []
  end

  defp usable_composio_account(_account), do: []

  # Composio can retain several active accounts after reauthorization. Select
  # the newest per toolkit to avoid duplicate facts. Without timestamps, the
  # first listed account wins. Native OAuth sources use Group bindings above.
  defp newest_account_per_toolkit(accounts) do
    accounts
    |> Enum.with_index()
    |> Enum.sort_by(fn {account, index} -> {-account.connected_at, index} end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq_by(& &1.toolkit)
  end

  defp connected_at(account) do
    [account["created_at"], account["updated_at"]]
    |> Enum.find_value(0, fn
      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} -> DateTime.to_unix(datetime, :millisecond)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp composio_source(%{toolkit: toolkit, id: id}),
    do: source("composio", toolkit, id, toolkit, %{"toolkit" => toolkit})

  defp source(kind, app, connection_id, label, private) do
    Map.merge(
      %{
        "appId" => app,
        "appName" => RecommendationSourceCatalog.app_name(app),
        "connectionId" => connection_id,
        "kind" => kind,
        "label" => label
      },
      private
    )
  end

  defp clean(nil), do: ""
  defp clean(value) when is_binary(value), do: String.trim(value)
  defp clean(value), do: value |> to_string() |> String.trim()
  defp present?(value), do: is_binary(value) and value != ""
end
