defmodule BridgeForTeams.TeamWorkspaceAdminGeneral do
  @moduledoc """
  Organization profile and model policy writes from a Team Comma Workspace
  (Comma app requests and Agent tool calls).

  Each write authorizes the principal live with
  `TeamWorkspaceAdminAuth.run_org_action/5` (owner or admin) and writes through
  `Orgs.update_org/3` in the same transaction. That keeps the
  `Organization.changeset/2` rules (`OrgSlug`, icon, locale, model choice
  shape), the Team Workspace projection (`TeamWorkspaceProjection`), and the
  audit row, which carries the Comma `source`, `comma_user_id`, and
  `workspace_id`.

    * `update_org_general/4` writes only `name`, `slug`, `icon`, and
      `default_locale`.
    * `update_org_models/4` writes only `allowed_models`,
      `default_router_model`, and `default_task_model`. Salix checks each new
      choice before the transaction (`Models.choose/3`), with the rules of the
      CFT dashboard: a choice kept from the stored allowed list needs no new
      check, a default must be one of the allowed models when the list is not
      empty, and while the org has a platform Router a
      `default_router_model` change is ignored (refused when it is the only
      field).

  Any other field is refused (`:unsupported_field`), so internal fields such as
  `status`, `billing_account_id`, and `salix_tenant_id` never pass through. An
  absent field keeps its stored value.

  Results are plain data, safe over `:erpc`. Refusals:

    * an authorization denial of `TeamWorkspaceAdminAuth` (an atom);
    * `{code, %{"fields" => %{field => [message]}}}` for a refused value, with
      `code` one of `validation_codes/0`;
    * `:models_unavailable` when Salix cannot check a model choice;
    * `:update_failed` for any other write failure.
  """

  alias BridgeForTeams.{Models, Orgs, TeamWorkspaceAdminAuth, TeamWorkspaceProjection}
  alias BridgeForTeams.Schema.Organization

  @general_fields ~w(name slug icon default_locale)
  @model_fields ~w(allowed_models default_router_model default_task_model)
  @default_fields ~w(default_router_model default_task_model)
  # Same bounds as the CFT dashboard model settings.
  @max_allowed_models 500
  @max_salix_checks 20

  @validation_codes [
    :slug_taken,
    :reserved_slug,
    :invalid_slug,
    :invalid_name,
    :invalid_icon,
    :invalid_locale,
    :invalid_model_settings,
    :default_model_not_allowed,
    :unsupported_field,
    :empty_update,
    :invalid_organization
  ]

  @doc "Codes of a refused value (`{code, details}`)."
  @spec validation_codes() :: [atom()]
  def validation_codes, do: @validation_codes

  @doc """
  Update the org profile: `name`, `slug`, `icon` (an inline image data URL,
  or nil or `""` to clear it), and `default_locale`. Needs `:update_org`.
  Returns the general DTO (`general_dto/1`).
  """
  @spec update_org_general(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_org_general(principal, org_ref, attrs, opts \\ [])

  def update_org_general(principal, org_ref, attrs, opts) when is_map(attrs) do
    principal
    |> write(org_ref, :update_org, fn _ctx -> take_fields(attrs, @general_fields) end, opts)
    |> dto(&general_dto/1)
  end

  def update_org_general(_principal, _org_ref, _attrs, _opts),
    do: {:error, {:empty_update, %{"fields" => %{}}}}

  @doc """
  Update the org model policy: `allowed_models` (a list of model choices,
  `[]` allows every model), `default_router_model`, and `default_task_model`
  (a model choice, or nil for the platform model). Needs `:manage_models`.
  Returns the model policy DTO (`model_policy_dto/1`).
  """
  @spec update_org_models(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_org_models(principal, org_ref, attrs, opts \\ [])

  def update_org_models(principal, org_ref, attrs, opts) when is_map(attrs) do
    # One request id for the unlocked check and the locked write.
    opts = Keyword.put_new_lazy(opts, :request_id, &SystemsRuntime.Proc.uuid/0)

    # Salix checks the choices outside the transaction, so no Salix call holds
    # the org and membership locks. The write re-authorizes under the locks.
    with {:ok, ctx} <-
           TeamWorkspaceAdminAuth.authorize_org_action(principal, org_ref, :manage_models, opts),
         {:ok, params} <- take_fields(attrs, @model_fields),
         {:ok, choices, platform_router?} <- choose_models(ctx.org, params) do
      principal
      |> write(org_ref, :manage_models, &model_changes(&1.org, choices, platform_router?), opts)
      |> dto(&model_policy_dto/1)
    end
  end

  def update_org_models(_principal, _org_ref, _attrs, _opts),
    do: {:error, {:empty_update, %{"fields" => %{}}}}

  @doc "The org profile as plain data (no icon bytes)."
  @spec general_dto(Organization.t()) :: map()
  def general_dto(%Organization{} = org) do
    icon_hash = TeamWorkspaceProjection.icon_hash(org.icon)

    %{
      "org_id" => org.id,
      "name" => org.name,
      "slug" => org.slug,
      "default_locale" => org.default_locale,
      "has_icon" => not is_nil(icon_hash),
      "icon_hash" => icon_hash,
      "team_projection_version" => org.team_projection_version || 0
    }
  end

  @doc "The org model policy as plain data."
  @spec model_policy_dto(Organization.t()) :: map()
  def model_policy_dto(%Organization{} = org) do
    %{
      "org_id" => org.id,
      "allowed_models" => org.allowed_models || [],
      "default_router_model" => org.default_router_model,
      "default_task_model" => org.default_task_model,
      "team_projection_version" => org.team_projection_version || 0
    }
  end

  # ---- write ----

  # `changes_fun.(ctx)` gives the attrs under the locks. A refused
  # `Orgs.update_org/3` aborts the transaction, so its refusal rows are
  # recorded after the rollback.
  defp write(principal, org_ref, capability, changes_fun, opts) do
    action = fn ctx ->
      with {:ok, attrs} <- changes_fun.(ctx) do
        audit_opts = TeamWorkspaceAdminAuth.audit_opts(ctx)

        case Orgs.update_org(ctx.org, attrs, audit_opts) do
          {:ok, org} -> {:ok, org}
          {:error, reason} -> {:error, {__MODULE__, :refused, ctx.org, attrs, audit_opts, reason}}
        end
      end
    end

    # `lock_org` takes the org row first, in the order `Memberships` writes
    # take it, before the binding and membership share locks.
    opts = Keyword.put(opts, :lock_org, true)

    case TeamWorkspaceAdminAuth.run_org_action(principal, org_ref, capability, action, opts) do
      {:ok, %Organization{} = org} ->
        TeamWorkspaceProjection.settle_org(org.id)
        {:ok, org}

      {:error, {__MODULE__, :refused, org, attrs, audit_opts, reason}} ->
        :ok = Orgs.record_update_failure(org, attrs, reason, audit_opts)
        {:error, refusal(reason)}

      other ->
        other
    end
  end

  defp dto({:ok, %Organization{} = org}, fun), do: {:ok, fun.(org)}
  defp dto({:error, _reason} = error, _fun), do: error

  defp take_fields(attrs, allowed) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    case Map.keys(attrs) -- allowed do
      [] when map_size(attrs) == 0 ->
        {:error, {:empty_update, %{"fields" => %{}}}}

      [] ->
        {:ok, attrs}

      unsupported ->
        {:error,
         {:unsupported_field, %{"fields" => Map.new(unsupported, &{&1, ["is not supported"]})}}}
    end
  end

  # ---- model choices ----

  # The checked value of each given field, and whether the org has a platform
  # Router (then a `default_router_model` change is ignored).
  defp choose_models(org, params) do
    platform_router? = Models.platform_router(org) != nil

    if platform_router? and Map.keys(params) == ["default_router_model"] do
      invalid_models("default_router_model", "is set by the platform Router")
    else
      params = if platform_router?, do: Map.delete(params, "default_router_model"), else: params
      choose_params(org, params, platform_router?)
    end
  end

  defp choose_params(org, params, platform_router?) do
    catalog = if Enum.any?(params, &needs_check?(&1, org)), do: Models.catalog(), else: nil

    Enum.reduce_while(params, {:ok, %{}}, fn {field, value}, {:ok, acc} ->
      case choose_field(org, field, value, catalog) do
        {:ok, choice} -> {:cont, {:ok, Map.put(acc, field, choice)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, choices} -> {:ok, choices, platform_router?}
      error -> error
    end
  end

  defp needs_check?({"allowed_models", choices}, org) when is_list(choices),
    do: Enum.any?(choices, &(is_map(&1) and Models.normalize(&1) not in stored(org)))

  defp needs_check?({field, %{} = choice}, org),
    do: Models.normalize(choice) != Map.fetch!(org, String.to_existing_atom(field))

  defp needs_check?(_param, _org), do: false

  defp choose_field(org, "allowed_models", choices, catalog)
       when is_list(choices) and length(choices) <= @max_allowed_models do
    if Enum.all?(choices, &is_map/1) do
      choices = choices |> Enum.map(&Models.normalize/1) |> Enum.uniq()
      new = Enum.reject(choices, &(&1 in stored(org) or Models.in_catalog?(&1, catalog)))

      if length(new) > @max_salix_checks,
        do: invalid_models("allowed_models", "has too many models to check"),
        else: choose_each(org, choices, catalog)
    else
      invalid_models("allowed_models", "is invalid")
    end
  end

  defp choose_field(_org, "allowed_models", _choices, _catalog),
    do: invalid_models("allowed_models", "is invalid")

  defp choose_field(_org, _default_field, nil, _catalog), do: {:ok, nil}

  defp choose_field(org, field, %{} = choice, catalog) do
    if Models.normalize(choice) == Map.fetch!(org, String.to_existing_atom(field)),
      do: {:ok, Models.normalize(choice)},
      else: choose_one(org, field, choice, catalog)
  end

  defp choose_field(_org, field, _choice, _catalog), do: invalid_models(field, "is invalid")

  defp choose_each(org, choices, catalog) do
    Enum.reduce_while(choices, {:ok, []}, fn choice, {:ok, acc} ->
      result =
        if choice in stored(org),
          do: {:ok, choice},
          else: choose_one(org, "allowed_models", choice, catalog)

      case result do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, values |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp choose_one(org, field, choice, catalog) do
    case Models.choose(org, choice, catalog || {:error, :not_read}) do
      {:ok, value} -> {:ok, value}
      {:error, reason} when reason in [:unavailable, :timeout] -> {:error, :models_unavailable}
      {:error, _refused} -> invalid_models(field, "is not an available model")
    end
  end

  # Under the locks: the given values, each default checked against the
  # allowed list that the write leaves.
  defp model_changes(%Organization{} = org, choices, platform_router?) do
    allowed = Map.get(choices, "allowed_models", stored(org))
    checked = if platform_router?, do: ["default_task_model"], else: @default_fields

    disallowed =
      Enum.filter(checked, fn field ->
        default = Map.get(choices, field, Map.fetch!(org, String.to_existing_atom(field)))
        default != nil and allowed != [] and default not in allowed
      end)

    if disallowed == [] do
      {:ok, choices}
    else
      {:error,
       {:default_model_not_allowed,
        %{"fields" => Map.new(disallowed, &{&1, ["must be one of the allowed models"]})}}}
    end
  end

  defp stored(%Organization{allowed_models: allowed}), do: allowed || []

  defp invalid_models(field, message),
    do: {:error, {:invalid_model_settings, %{"fields" => %{field => [message]}}}}

  # ---- refusals ----

  defp refusal(%Ecto.Changeset{errors: errors} = changeset) do
    {refusal_code(errors), %{"fields" => field_errors(changeset)}}
  end

  defp refusal(_reason), do: :update_failed

  defp refusal_code(errors) do
    cond do
      error?(errors, :slug, :constraint, :unique) ->
        :slug_taken

      error?(errors, :slug, :validation, :reserved) ->
        :reserved_slug

      Keyword.has_key?(errors, :slug) ->
        :invalid_slug

      Keyword.has_key?(errors, :name) ->
        :invalid_name

      Keyword.has_key?(errors, :icon) ->
        :invalid_icon

      Keyword.has_key?(errors, :default_locale) ->
        :invalid_locale

      Enum.any?(@model_fields, &Keyword.has_key?(errors, String.to_existing_atom(&1))) ->
        :invalid_model_settings

      true ->
        :invalid_organization
    end
  end

  defp error?(errors, field, key, value) do
    Enum.any?(errors, fn
      {^field, {_message, opts}} -> Keyword.get(opts, key) == value
      _other -> false
    end)
  end

  defp field_errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
      Regex.replace(~r/%{(\w+)}/, message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Map.new(fn {field, messages} -> {to_string(field), messages} end)
  end
end
