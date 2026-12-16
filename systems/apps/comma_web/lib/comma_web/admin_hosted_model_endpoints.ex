defmodule CommaWeb.AdminHostedModelEndpoints do
  @moduledoc """
  Comma Admin for hosted model policies (`BillingCore.HostedModels`,
  docs/billing-models.md#hosted-model-allowance):

    * `GET /v1/comma/admin/billing/hosted-models` reads the plan rows
      (`package:comma_personal`, `class:team_workspace`,
      `class:personal_free`, `class:cft`), the DeepSeek V4.1 Flash preset and
      the model catalog, each model with whether a platform key serves it.
    * `POST /v1/comma/admin/billing/hosted-models/preview` resolves a policy
      without saving it: the catalog models it names, whether a platform key
      serves each, the billing `(provider, sku)` of each serving key and its
      priced components, and the save errors it would get.
    * `PUT /v1/comma/admin/billing/hosted-models` writes one plan row.
    * `GET /v1/comma/admin/organizations/:org_id/hosted-models` reads the
      Organization's override `account:ba_teams_<org_id>`, the class row it
      uses without one, and the policy in effect.
    * `PUT` and `DELETE` on the same path set and remove the override.

  Every write is a receipted human Admin command
  (`Comma.Admin.run_human_receipted_external_command/8`, audit action
  `update_model_selection_policy`): it needs `reason`, `idempotency_key` and
  the exact `confirmation`, and writes only while the row is still at
  `expected_revision` (`null` for a row that does not exist). Another
  revision answers 409 `revision_conflict`. The same idempotency key answers
  its first result again. The row records the command in
  `updated_by_command_id`. The deployment bearer (`:ops`) can read, not write.

  An allowlist saves only when it can serve: its models and families name
  catalog models, at least one of them a platform key serves, its
  `default_model` is one of those, and each `(provider, sku)` a platform key
  sends for them (`SalixAgent.AccountPool.platform_routes/1`) has a token
  price in effect for every component metering charges and the model's
  catalog price names: `input`, `output`, and `cache_read`, `cache_write`
  where named. A `(provider, sku)` that metering prices by context tier
  (`BillingCore.Pricing.context_tiered?/2`) needs both tiers of each; any
  other needs the bare component. A route or price
  that cannot be read refuses the save (`hosted_model_routes_unavailable`),
  apart from a model no platform key serves, which stays in the list and is
  not offered until one does.
  """

  alias BillingCore.HostedModels
  alias Comma.Ports.CftBridge
  alias SalixAgent.{AccountPool, Models}

  @action "update_model_selection_policy"
  @plan_keys ~w(package:comma_personal class:team_workspace class:personal_free class:cft)
  @plan_fields ~w(key policy expected_revision reason idempotency_key confirmation)
  @org_fields ~w(policy expected_revision reason idempotency_key confirmation)
  @delete_fields ~w(expected_revision reason idempotency_key confirmation)
  # Token components metering prices (`BillingCore.LLMMetering`); a model
  # needs a price for each its catalog price names, at least input and output.
  @token_components ~w(input output cache_read cache_write cache_write_1h)
  @context_tiers ~w(short_context long_context)

  @doc "The plan rows, the preset, and the catalog."
  @spec list() :: {:ok, map()} | {:error, term()}
  def list do
    with {:ok, rows} <- read_rows(@plan_keys) do
      {:ok,
       %{
         "policies" => rows,
         "preset" => HostedModels.default_dsf_4_1_policy(),
         "catalog" => catalog()
       }}
    end
  end

  @doc "What saving `policy` would resolve to (see the module doc)."
  @spec preview(map()) :: {:ok, map()} | {:error, term()}
  def preview(%{"policy" => policy} = body) when map_size(body) == 1 do
    with {:ok, policy} <- normalize(policy), do: {:ok, resolution(policy)}
  end

  def preview(_body), do: {:error, :invalid_hosted_model_policy}

  @doc "Write one plan row (`PUT /v1/comma/admin/billing/hosted-models`)."
  @spec put_plan(Plug.Conn.t()) :: {:ok, map()} | {:error, term()}
  def put_plan(conn) do
    attrs = body(conn)

    run(conn, attrs, "billing_policy", to_string(attrs["key"]), fn attrs ->
      with :ok <- only_fields(attrs, @plan_fields),
           key when key in @plan_keys <- attrs["key"] || {:error, :invalid_key},
           {:ok, expected} <- expected_revision(attrs["expected_revision"], :nullable),
           {:ok, policy} <- savable(attrs["policy"]) do
        prepared(
          {:put, key, policy, expected},
          "billing_policy",
          key,
          "update-hosted-models:#{key}"
        )
      else
        {:error, _reason} = error -> error
        _other_key -> {:error, :invalid_key}
      end
    end)
  end

  @doc "The Organization's override, default, and effective policy."
  @spec get_org(String.t()) :: {:ok, map()} | {:error, term()}
  def get_org(org_id) do
    with {:ok, org} <- CftBridge.get_org_for_admin(org_id) do
      account = org_account(org)
      key = override_key(org)

      with {:ok, override} <- read_row(key),
           {:ok, default_key} <- default_key(account, org.id),
           {:ok, default} <- read_row(default_key) do
        effective =
          case HostedModels.resolve(account) do
            {:ok, %{key: key, policy: policy, revision: revision}} ->
              %{"key" => key, "policy" => policy, "revision" => revision}

            {:error, reason} ->
              %{"error" => to_string(reason)}
          end

        {:ok,
         %{
           "org_id" => org.id,
           "key" => key,
           "override" => override,
           "default" => default || %{"key" => default_key, "policy" => nil, "revision" => nil},
           "effective" => effective
         }}
      end
    end
  end

  @doc "Set the Organization's override."
  @spec put_org(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def put_org(conn, org_id) do
    run(conn, body(conn), "organization", org_id, fn attrs ->
      with :ok <- only_fields(attrs, @org_fields),
           {:ok, expected} <- expected_revision(attrs["expected_revision"], :nullable),
           {:ok, policy} <- savable(attrs["policy"]),
           {:ok, org} <- CftBridge.get_org_for_admin(org_id) do
        prepared(
          {:put, override_key(org), policy, expected},
          "organization",
          org.id,
          "update-org-hosted-models:#{org.id}"
        )
      end
    end)
  end

  @doc "Remove the Organization's override: it uses its class row again."
  @spec delete_org(Plug.Conn.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def delete_org(conn, org_id) do
    run(conn, body(conn), "organization", org_id, fn attrs ->
      with :ok <- only_fields(attrs, @delete_fields),
           {:ok, expected} <- expected_revision(attrs["expected_revision"], :required),
           {:ok, org} <- CftBridge.get_org_for_admin(org_id) do
        prepared(
          {:delete, override_key(org), expected},
          "organization",
          org.id,
          "delete-org-hosted-models:#{org.id}"
        )
      end
    end)
  end

  @doc "The HTTP status of an error of these endpoints, or nil."
  @spec http_status(term()) :: pos_integer() | nil
  def http_status(:revision_conflict), do: 409
  def http_status(:not_found), do: 404
  def http_status(:hosted_model_policy_unavailable), do: 503

  def http_status({reason, _details})
      when reason in [
             :unknown_hosted_models,
             :unknown_hosted_model_families,
             :hosted_model_policy_unservable,
             :hosted_model_routes_unavailable,
             :default_model_not_served,
             :hosted_model_pricing_missing
           ],
      do: 422

  def http_status(reason)
      when reason in [:invalid_hosted_model_policy, :invalid_key, :invalid_expected_revision],
      do: 422

  def http_status(_reason), do: nil

  @doc "The Admin command telemetry outcome of an error of these endpoints, or nil."
  @spec telemetry_outcome(term()) :: :conflict | :rejected | :unavailable | nil
  def telemetry_outcome(reason) do
    case http_status(reason) do
      409 -> :conflict
      422 -> :rejected
      503 -> :unavailable
      _ -> nil
    end
  end

  # ── commands ─────────────────────────────────────────────────────────

  defp run(conn, attrs, target_type, target_id, prepare) do
    case {conn.assigns[:admin_actor], conn.assigns[:comma_user]} do
      {:comma_user, actor} when is_map(actor) ->
        Comma.Admin.run_human_receipted_external_command(
          actor,
          @action,
          attrs,
          target_type,
          target_id,
          fn attrs, _actor, _contract -> prepare.(attrs) end,
          &execute/2,
          fn command_id, _command ->
            case Comma.Admin.receipt_result(command_id) do
              {:ok, result} -> {:already_applied, result}
              {:error, _reason} = error -> error
            end
          end
        )

      _ ->
        {:error, :forbidden}
    end
  end

  defp prepared(command, target_type, target_id, confirmation) do
    fingerprint =
      case command do
        {:put, key, policy, expected} ->
          %{"key" => key, "policy" => policy, "expected_revision" => expected}

        {:delete, key, expected} ->
          %{"key" => key, "delete" => true, "expected_revision" => expected}
      end

    {:ok,
     %{
       command: command,
       target_type: target_type,
       target_id: target_id,
       expected_confirmation: confirmation,
       fingerprint: fingerprint
     }}
  end

  defp execute(command_id, {:put, key, policy, expected}) do
    case HostedModels.put(key, policy, expected, command_id: command_id) do
      {:ok, row} -> receipt(command_id, public_row(row))
      {:error, :conflict} -> applied(command_id, key)
      {:error, _reason} = error -> error
    end
  end

  defp execute(command_id, {:delete, key, expected}) do
    case HostedModels.delete(key, expected) do
      :ok ->
        receipt(command_id, %{"key" => key, "deleted" => true})

      {:error, :conflict} ->
        case HostedModels.get(key) do
          {:error, :not_found} -> {:error, :revision_conflict}
          {:ok, _row} -> {:error, :revision_conflict}
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  # A write that committed before its answer was lost: the row names this
  # command, so the same key answers it again instead of a conflict.
  defp applied(command_id, key) do
    case HostedModels.get(key) do
      {:ok, %{updated_by_command_id: ^command_id} = row} -> receipt(command_id, public_row(row))
      {:ok, _row} -> {:error, :revision_conflict}
      {:error, :not_found} -> {:error, :revision_conflict}
      {:error, _reason} = error -> error
    end
  end

  defp receipt(command_id, result) do
    with :ok <- Comma.Admin.record_receipt(command_id, %{"result" => result}),
         do: {:ok, result}
  end

  # ── validation ───────────────────────────────────────────────────────

  defp savable(policy) do
    with {:ok, policy} <- normalize(policy) do
      case policy do
        %{"mode" => "unrestricted"} -> {:ok, policy}
        _allowlist -> check_allowlist(policy)
      end
    end
  end

  defp normalize(policy) when is_map(policy) do
    case HostedModels.normalize(policy) do
      {:ok, policy} -> {:ok, policy}
      {:error, _reason} -> {:error, :invalid_hosted_model_policy}
    end
  end

  defp normalize(_policy), do: {:error, :invalid_hosted_model_policy}

  defp check_allowlist(policy) do
    resolution = resolution(policy)

    case resolution["errors"] do
      [] -> {:ok, policy}
      [%{"code" => code} = error | _] -> {:error, {String.to_existing_atom(code), error}}
    end
  end

  # The catalog models a policy names, what serves each, and the errors a
  # save would get, in the order the save checks them.
  defp resolution(%{"mode" => "unrestricted"} = policy),
    do: %{"policy" => policy, "models" => [], "served" => [], "errors" => []}

  defp resolution(policy) do
    unknown = Enum.reject(policy["models"], &match?({:ok, _}, Models.get(&1)))

    unknown_families =
      Enum.reject(policy["families"], fn family ->
        Enum.any?(
          Models.list(),
          &(&1["vendor"] == family["vendor"] and &1["family"] == family["family"])
        )
      end)

    models =
      for id <- List.wrap(Models.policy_model_ids(policy)) do
        {:ok, model} = Models.get(id)
        {routes, unread} = routes(model)

        %{
          "id" => id,
          "name" => model["name"],
          "vendor" => model["vendor"],
          "family" => model["family"],
          "listed" => policy["models"] |> Enum.member?(id),
          "served" => routes != [],
          "unread" => unread,
          "routes" => routes
        }
      end

    served = for %{"served" => true, "id" => id} <- models, do: id
    unread = for %{"unread" => reason, "id" => id} when is_binary(reason) <- models, do: id

    unpriced =
      for %{"served" => true, "routes" => routes, "id" => id} <- models,
          %{"missing_components" => [_ | _]} = route <- routes,
          do: Map.put(route, "model", id)

    errors =
      [
        unknown != [] &&
          %{"code" => "unknown_hosted_models", "models" => unknown},
        unknown_families != [] &&
          %{"code" => "unknown_hosted_model_families", "families" => unknown_families},
        # A route or price that cannot be read is not "no platform key".
        unread != [] &&
          %{"code" => "hosted_model_routes_unavailable", "models" => unread},
        (unread == [] and served == []) &&
          %{"code" => "hosted_model_policy_unservable"},
        (unread == [] and served != [] and policy["default_model"] not in served) &&
          %{
            "code" => "default_model_not_served",
            "default_model" => policy["default_model"],
            "served" => served
          },
        unpriced != [] &&
          %{
            "code" => "hosted_model_pricing_missing",
            "routes" =>
              Enum.map(unpriced, &Map.take(&1, ~w(model provider sku missing_components)))
          }
      ]
      |> Enum.filter(&is_map/1)

    %{
      "policy" => policy,
      "models" => Enum.map(models, &Map.delete(&1, "unread")),
      "served" => served,
      "errors" => errors
    }
  end

  # Each platform key that serves the model, with the token components its
  # billing `(provider, sku)` has a price for now (`priced?/3`). Answers `{routes, nil}`, or `{[], reason}` when
  # the keys or the prices cannot be read.
  defp routes(model) do
    required = required_components(model)
    now = SystemsClock.utc_now()

    with {:ok, routes} <- AccountPool.platform_routes(model["id"]) do
      Enum.reduce_while(routes, {[], nil}, fn route, {acc, nil} ->
        case token_prices(route["provider"], route["sku"], now) do
          {:ok, priced} ->
            entry = %{
              "provider" => route["provider"],
              "sku" => route["sku"],
              "source" => route["source"],
              "priced_components" => priced,
              "missing_components" =>
                Enum.reject(
                  required,
                  &priced?(
                    &1,
                    priced,
                    BillingCore.Pricing.context_tiered?(route["provider"], route["sku"])
                  )
                )
            }

            {:cont, {acc ++ [entry], nil}}

          {:error, _reason} ->
            {:halt, {[], "pricing_unavailable"}}
        end
      end)
    else
      {:error, _reason} -> {[], "routes_unavailable"}
    end
  end

  defp required_components(model) do
    named = (model["price"] || %{}) |> Map.keys() |> Enum.filter(&(&1 in @token_components))
    Enum.uniq(~w(input output) ++ named)
  end

  # A context-tiered `(provider, sku)` needs both tiers, whatever bare price
  # it has; any other needs the bare component (`BillingCore.Pricing`).
  defp priced?(component, priced, true),
    do: Enum.all?(@context_tiers, &((component <> ":" <> &1) in priced))

  defp priced?(component, priced, false), do: component in priced

  # The token components of `(provider, sku)` with a price in effect at `at`.
  defp token_prices(provider, sku, at) do
    repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

    case Ecto.Adapters.SQL.query(
           repo,
           """
           SELECT DISTINCT component
           FROM meter_pricing_catalog
           WHERE resource_kind = 'llm' AND provider = $1 AND sku = $2 AND meter_unit = 'token'
             AND effective_at <= $3 AND (expires_at IS NULL OR expires_at > $3)
           ORDER BY component
           """,
           [provider, sku, at],
           timeout: 1_000
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [component] -> component end)}
      {:error, _reason} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  defp catalog do
    served =
      case AccountPool.platform_catalog_models(Models.list()) do
        {:ok, models} -> MapSet.new(models, & &1["id"])
        {:error, _reason} -> MapSet.new()
      end

    for model <- Models.list() do
      %{
        "id" => model["id"],
        "name" => model["name"],
        "vendor" => model["vendor"],
        "family" => model["family"],
        "platform_served" => MapSet.member?(served, model["id"])
      }
    end
  end

  # ── rows ─────────────────────────────────────────────────────────────

  defp read_rows(keys) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      case read_row(key) do
        {:ok, nil} -> {:cont, {:ok, acc ++ [%{"key" => key, "policy" => nil, "revision" => nil}]}}
        {:ok, row} -> {:cont, {:ok, acc ++ [row]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp read_row(key) do
    case HostedModels.get(key) do
      {:ok, row} -> {:ok, public_row(row)}
      {:error, :not_found} -> {:ok, nil}
      {:error, _reason} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  defp public_row(row) do
    %{
      "key" => row.key,
      "policy" => row.policy,
      "revision" => row.revision,
      "updated_at" => row.updated_at,
      "updated_by_command_id" => row.updated_by_command_id
    }
  end

  defp org_account(org), do: org.billing_account_id || "ba_teams_" <> org.id
  defp override_key(org), do: "account:ba_teams_" <> org.id

  # The class row an Organization uses without an override, as
  # `BillingCore.HostedModels.resolve/2` picks it: `class:team_workspace`
  # for a self-serve Organization account, else `class:cft`.
  defp default_key(account, org_id) do
    repo = SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)

    case Ecto.Adapters.SQL.query(
           repo,
           """
           SELECT teams_self_serve FROM billing_accounts
           WHERE id = $1 AND surface = 'bridge' AND product_owner_type = 'organization'
             AND product_owner_id = $2
           """,
           [account, org_id],
           timeout: 1_000
         ) do
      {:ok, %{rows: [[true]]}} -> {:ok, "class:team_workspace"}
      {:ok, %{rows: _rows}} -> {:ok, "class:cft"}
      {:error, _reason} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  # ── input ────────────────────────────────────────────────────────────

  defp body(conn), do: (conn.body_params || %{}) |> Map.delete("admin_command_id")

  defp only_fields(attrs, fields) do
    if Map.keys(attrs) -- fields == [], do: :ok, else: {:error, :invalid_hosted_model_policy}
  end

  defp expected_revision(nil, :nullable), do: {:ok, nil}

  defp expected_revision(revision, _mode) when is_integer(revision) and revision > 0,
    do: {:ok, revision}

  defp expected_revision(_revision, _mode), do: {:error, :invalid_expected_revision}
end
