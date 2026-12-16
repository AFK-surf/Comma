defmodule BillingCore.HostedModels do
  @moduledoc """
  Hosted model policies: which platform-hosted models a billing account may
  use (docs/billing-models.md#hosted-model-allowance).

  One row per key in `billing_hosted_model_policies`, read by primary key on
  every check. There is no cache, so a changed policy applies to the next
  call. Keys:

    * `package:<package_code>`: accounts with a live subscription to the package.
    * `class:team_workspace`: self-serve Team Workspace organizations.
    * `class:cft`: other organizations.
    * `class:personal_free`: personal accounts without a live subscription.
    * `account:ba_teams_<org_id>`: an override for one organization.

  A policy is `%{"mode" => "unrestricted"}` or an allowlist:
  `%{"mode" => "allowlist", "models" => [catalog_id], "families" =>
  [%{"vendor" => v, "family" => f}], "default_model" => catalog_id}`.
  Catalog matching is the caller's work (`SalixAgent.Models`). This module
  owns storage and the account-to-policy resolution.

  `BillingCore.Entitlements.Policy` `llm_models` is not this authority.
  """

  require Logger

  @table "billing_hosted_model_policies"
  # Revisions come from one sequence: a removed and recreated row never
  # reuses a revision that an old compare-and-set could still name.
  @revision_seq "billing_hosted_model_policies_revision_seq"
  @classes ~w(team_workspace cft personal_free)
  @live_statuses ~w(active trialing past_due unpaid paused)
  # A package that is sold only with a hosted model policy. A missing row
  # refuses its calls; it never means unrestricted.
  @policy_required_packages ~w(comma_personal)
  # Subscriptions whose status follows a payment channel.
  @channel_sources ~w(stripe_subscription apple_subscription google_subscription)
  @max_models 200
  @max_families 50
  @max_text 200
  @query_timeout 1_000

  @unrestricted %{"mode" => "unrestricted"}

  @default_dsf_4_1_policy %{
    "mode" => "allowlist",
    "models" => [
      "deepseek-flash",
      "deepseek-v4.1-flash-1214",
      "deepseek-v4-1-flash-1017",
      "deepseek-v4.1-flash"
    ],
    "families" => [],
    "default_model" => "deepseek-flash"
  }

  @doc "The unrestricted policy."
  def unrestricted, do: @unrestricted

  @doc """
  The DeepSeek V4.1 Flash allowlist preset. The Comma Personal package is
  seeded with it. An admin applies it to `class:team_workspace` when the
  organization overrides are in place.
  """
  def default_dsf_4_1_policy, do: @default_dsf_4_1_policy

  @doc "Whether `key` names a policy row."
  def valid_key?("package:" <> code), do: text?(code)
  def valid_key?("class:" <> class), do: class in @classes
  def valid_key?("account:ba_teams_" <> org_id), do: text?(org_id)
  def valid_key?(_key), do: false

  @doc """
  Validate and normalize a policy. Allowlist models and families are trimmed
  and deduplicated in their given order. An allowlist must name at least one model or
  family and a `default_model`. Whether the default is in the effective set
  is checked against the catalog by the caller.
  """
  @spec normalize(term()) :: {:ok, map()} | {:error, :invalid_hosted_model_policy}
  def normalize(%{"mode" => "unrestricted"} = policy) when map_size(policy) == 1,
    do: {:ok, @unrestricted}

  def normalize(%{"mode" => "allowlist"} = policy) do
    with [] <- Map.keys(policy) -- ~w(mode models families default_model),
         {:ok, models} <- models(Map.get(policy, "models", [])),
         {:ok, families} <- families(Map.get(policy, "families", [])),
         true <- models != [] or families != [],
         default when is_binary(default) <- policy["default_model"],
         true <- text?(default) do
      {:ok,
       %{
         "mode" => "allowlist",
         "models" => models,
         "families" => families,
         "default_model" => String.trim(default)
       }}
    else
      _ -> {:error, :invalid_hosted_model_policy}
    end
  end

  def normalize(_policy), do: {:error, :invalid_hosted_model_policy}

  defp models(models) when is_list(models) and length(models) <= @max_models do
    if Enum.all?(models, &text?/1),
      do: {:ok, models |> Enum.map(&String.trim/1) |> Enum.uniq()},
      else: :error
  end

  defp models(_models), do: :error

  defp families(families) when is_list(families) and length(families) <= @max_families do
    if Enum.all?(families, &family?/1) do
      {:ok,
       families
       |> Enum.map(
         &%{"vendor" => String.trim(&1["vendor"]), "family" => String.trim(&1["family"])}
       )
       |> Enum.uniq()}
    else
      :error
    end
  end

  defp families(_families), do: :error

  defp family?(%{"vendor" => vendor, "family" => family} = entry) when map_size(entry) == 2,
    do: text?(vendor) and text?(family)

  defp family?(_entry), do: false

  @doc "Read one policy row: `{:ok, %{key, policy, revision, updated_at, updated_by_command_id}}`."
  @spec get(String.t(), keyword()) ::
          {:ok, map()} | {:error, :not_found | :invalid_key | :hosted_model_policy_unavailable}
  def get(key, opts \\ []) do
    if valid_key?(key) do
      case query(
             opts,
             "SELECT key, policy, revision, updated_at, updated_by_command_id FROM #{@table} WHERE key = $1",
             [key]
           ) do
        {:ok, [row]} -> {:ok, record(row)}
        {:ok, []} -> {:error, :not_found}
        {:error, _} -> {:error, :hosted_model_policy_unavailable}
      end
    else
      {:error, :invalid_key}
    end
  end

  @doc """
  Write one policy row if its revision is still `expected_revision`. With
  `expected_revision: nil` the row must not exist yet. Answers the new row,
  or `{:error, :conflict}` (HTTP 409) when the stored revision differs. Each
  write takes a new revision from a sequence shared by all rows, so revisions
  rise strictly and are never reused.
  `opts[:command_id]` records the admin command that wrote it.
  """
  @spec put(String.t(), map(), non_neg_integer() | nil, keyword()) ::
          {:ok, map()}
          | {:error,
             :conflict
             | :invalid_key
             | :invalid_hosted_model_policy
             | :hosted_model_policy_unavailable}
  def put(key, policy, expected_revision, opts \\ []) do
    command_id = Keyword.get(opts, :command_id)

    with true <- valid_key?(key) || {:error, :invalid_key},
         true <- expected_revision?(expected_revision) || {:error, :conflict},
         {:ok, policy} <- normalize(policy) do
      {statement, params} =
        if expected_revision == nil do
          {"""
           INSERT INTO #{@table} (key, policy, revision, updated_at, updated_by_command_id)
           VALUES ($1, $2, nextval('#{@revision_seq}'), $3, $4)
           ON CONFLICT (key) DO NOTHING
           RETURNING key, policy, revision, updated_at, updated_by_command_id
           """, [key, policy, SystemsClock.utc_now(), command_id]}
        else
          {"""
           UPDATE #{@table}
           SET policy = $2, revision = nextval('#{@revision_seq}'), updated_at = $3,
               updated_by_command_id = $4
           WHERE key = $1 AND revision = $5
           RETURNING key, policy, revision, updated_at, updated_by_command_id
           """, [key, policy, SystemsClock.utc_now(), command_id, expected_revision]}
        end

      case query(opts, statement, params) do
        {:ok, [row]} -> {:ok, record(row)}
        {:ok, []} -> {:error, :conflict}
        {:error, _} -> {:error, :hosted_model_policy_unavailable}
      end
    end
  end

  defp expected_revision?(nil), do: true
  defp expected_revision?(revision), do: is_integer(revision) and revision > 0

  @doc """
  Remove an organization override (`account:` key) if its revision is still
  `expected_revision`. Package and class rows cannot be removed: a missing
  required row refuses calls.
  """
  @spec delete(String.t(), pos_integer(), keyword()) ::
          :ok | {:error, :conflict | :invalid_key | :hosted_model_policy_unavailable}
  def delete(key, expected_revision, opts \\ [])

  def delete("account:" <> _ = key, expected_revision, opts)
      when is_integer(expected_revision) do
    if valid_key?(key) do
      case query(
             opts,
             "DELETE FROM #{@table} WHERE key = $1 AND revision = $2 RETURNING key",
             [key, expected_revision]
           ) do
        {:ok, [_]} -> :ok
        {:ok, []} -> {:error, :conflict}
        {:error, _} -> {:error, :hosted_model_policy_unavailable}
      end
    else
      {:error, :invalid_key}
    end
  end

  def delete(_key, _expected_revision, _opts), do: {:error, :invalid_key}

  @doc """
  The policy that governs `account_id`, read in one query:

    1. A Team Workspace member account (`ba_team_ws_*`) resolves to its
       organization through `team_workspace_member_caps`, and to the
       organization billing account through `team_workspace_pools`. The cap
       and the pool must name the same pool account.
    2. An organization uses `account:ba_teams_<org_id>` when present, else
       `class:team_workspace` when the organization account is
       `teams_self_serve`, else `class:cft`. The organization account must
       be a `bridge` account of the same organization; without a row, only
       the `ba_teams_<org_id>` placeholder is allowed, and it is not
       self-serve.
    3. A personal account uses the `package:` row of each live subscription.
       A Stripe or store subscription is live by status; any other
       subscription only while one of its Cycles covers now.
       A package without a row is unrestricted, except a package in
       #{inspect(@policy_required_packages)}, which fails closed. Live
       subscriptions whose policies differ (a legacy plan beside Comma
       Personal) fail closed. Without a live subscription it uses
       `class:personal_free`.

  Answers `{:ok, %{key: key, policy: policy, revision: revision}}`, or
  `{:error, reason}` when the policy cannot be decided. Callers refuse the
  call on error.
  """
  @spec resolve(String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def resolve(account_id, opts \\ [])

  def resolve(account_id, opts) when is_binary(account_id) and account_id != "" do
    params = [account_id, @live_statuses, SystemsClock.utc_now(), @channel_sources]

    case query(opts, resolve_sql(), params) do
      {:ok, [row]} -> decide(account_id, row)
      {:ok, _} -> {:error, :hosted_model_policy_unavailable}
      {:error, _} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  def resolve(_account_id, _opts), do: {:error, :missing_account}

  # A store or Stripe subscription is live while its status is. Any other
  # subscription (a redeem code, a manual term) keeps status `active` after
  # its term, so it is live only while one of its Cycles covers now.
  defp resolve_sql do
    """
    WITH cap AS (
      SELECT c.org_id, c.pool_billing_account_id
      FROM team_workspace_member_caps c
      WHERE c.member_billing_account_id = $1
      LIMIT 2
    ),
    pool AS (
      SELECT p.pool_billing_account_id, p.org_billing_account_id
      FROM team_workspace_pools p
      WHERE left($1, 11) = 'ba_team_ws_' AND p.org_id = (SELECT org_id FROM cap LIMIT 1)
    ),
    org_account AS (
      SELECT CASE
        WHEN left($1, 11) = 'ba_team_ws_' THEN (SELECT org_billing_account_id FROM pool)
        ELSE $1
      END AS id
    ),
    owner AS (
      SELECT a.teams_self_serve, a.surface, a.product_owner_type, a.product_owner_id
      FROM billing_accounts a
      WHERE a.id = (SELECT id FROM org_account)
    ),
    org AS (
      SELECT CASE
        WHEN left($1, 11) = 'ba_team_ws_' THEN (SELECT org_id FROM cap LIMIT 1)
        WHEN left($1, 9) = 'ba_teams_' THEN substr($1, 10)
        WHEN left($1, 10) = 'bridge-ba-' THEN (
          SELECT o.product_owner_id FROM owner o
          WHERE o.surface = 'bridge' AND o.product_owner_type = 'organization'
        )
      END AS org_id
    ),
    packages AS (
      SELECT DISTINCT s.package_code
      FROM billing_subscriptions s
      WHERE s.billing_account_id = $1 AND s.status = ANY($2::text[])
        AND (
          s.source_type = ANY($4::text[])
          OR EXISTS (
            SELECT 1 FROM billing_subscription_cycles c
            WHERE c.subscription_id = s.id AND c.status <> 'replaced'
              AND c.period_start <= $3 AND c.period_end > $3
          )
        )
    )
    SELECT
      (SELECT count(*) FROM cap),
      (SELECT org_id FROM org),
      (SELECT pool_billing_account_id FROM cap LIMIT 1),
      (SELECT pool_billing_account_id FROM pool),
      (SELECT id FROM org_account),
      (SELECT jsonb_build_object(
         'self_serve', o.teams_self_serve, 'surface', o.surface,
         'owner_type', o.product_owner_type, 'owner_id', o.product_owner_id)
       FROM owner o),
      COALESCE((SELECT array_agg(package_code ORDER BY package_code) FROM packages), '{}'::text[]),
      COALESCE((
        SELECT jsonb_object_agg(p.key, jsonb_build_object('policy', p.policy, 'revision', p.revision))
        FROM #{@table} p
        WHERE p.key IN ('class:team_workspace', 'class:cft', 'class:personal_free')
           OR p.key = 'account:ba_teams_' || (SELECT org_id FROM org)
           OR p.key IN (SELECT 'package:' || package_code FROM packages)
      ), '{}'::jsonb)
    """
  end

  defp decide(account_id, [
         cap_count,
         org_id,
         cap_pool,
         pool_pool,
         org_account_id,
         owner,
         packages,
         rows
       ]) do
    member? = String.starts_with?(account_id, "ba_team_ws_")
    org? = member? or BillingCore.TeamWorkspacePools.org_account?(account_id)

    cond do
      member? and
          not (cap_count == 1 and text?(org_id) and is_binary(pool_pool) and pool_pool == cap_pool) ->
        Logger.error("hosted model policy owner unresolved: member cap and pool disagree")
        {:error, :hosted_model_owner_unresolved}

      org? and not text?(org_id) ->
        Logger.error("hosted model policy owner unresolved: no organization")
        {:error, :hosted_model_owner_unresolved}

      org? ->
        case self_serve(org_account_id, org_id, owner) do
          {:ok, self_serve?} ->
            override = "account:ba_teams_" <> org_id
            class = if self_serve?, do: "class:team_workspace", else: "class:cft"

            cond do
              Map.has_key?(rows, override) -> row(rows, override)
              Map.has_key?(rows, class) -> row(rows, class)
              true -> missing(class)
            end

          :error ->
            Logger.error("hosted model policy owner unresolved: organization account mismatch")
            {:error, :hosted_model_owner_unresolved}
        end

      packages == [] ->
        if Map.has_key?(rows, "class:personal_free"),
          do: row(rows, "class:personal_free"),
          else: missing("class:personal_free")

      true ->
        personal(packages, rows)
    end
  end

  defp decide(_account_id, _row), do: {:error, :hosted_model_policy_unavailable}

  # The organization account must be a `bridge` organization account of the
  # same organization. Without a row, only the `ba_teams_<org_id>`
  # placeholder that an organization without its own account records
  # (`TeamWorkspacePools.resolve_org_billing_account_id/2`) is allowed; it is
  # not self-serve, because a self-serve organization always has its row.
  defp self_serve(org_account_id, org_id, nil),
    do: if(org_account_id == "ba_teams_" <> org_id, do: {:ok, false}, else: :error)

  defp self_serve(_org_account_id, org_id, %{
         "surface" => "bridge",
         "owner_type" => "organization",
         "owner_id" => org_id,
         "self_serve" => self_serve?
       }),
       do: {:ok, self_serve? == true}

  defp self_serve(_org_account_id, _org_id, _owner), do: :error

  defp personal(packages, rows) do
    resolved =
      Enum.map(packages, fn code ->
        key = "package:" <> code

        cond do
          Map.has_key?(rows, key) -> row(rows, key)
          code in @policy_required_packages -> missing(key)
          true -> {:ok, %{key: key, policy: @unrestricted, revision: 0}}
        end
      end)

    case Enum.find(resolved, &match?({:error, _}, &1)) do
      {:error, _} = error ->
        error

      nil ->
        case resolved |> Enum.map(fn {:ok, entry} -> entry end) |> Enum.uniq_by(& &1.policy) do
          [entry] ->
            {:ok, entry}

          _ ->
            Logger.error("hosted model policy conflict: live subscriptions disagree")
            {:error, :hosted_model_policy_conflict}
        end
    end
  end

  defp row(rows, key) do
    %{"policy" => policy, "revision" => revision} = Map.fetch!(rows, key)

    case normalize(policy) do
      {:ok, policy} ->
        {:ok, %{key: key, policy: policy, revision: revision}}

      {:error, _} ->
        Logger.error("hosted model policy row is invalid key=#{key}")
        {:error, :hosted_model_policy_invalid}
    end
  end

  defp missing(key) do
    Logger.error("hosted model policy row is missing key=#{key}")
    {:error, :hosted_model_policy_missing}
  end

  @doc """
  The LLM price components of `(provider, sku)` with a price in effect at
  `at`. The admin console requires the components of a model's
  outbound route before it saves a policy that names the model.
  """
  @spec priced_components(String.t(), String.t(), DateTime.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, :hosted_model_policy_unavailable}
  def priced_components(provider, sku, at \\ SystemsClock.utc_now(), opts \\ [])
      when is_binary(provider) and is_binary(sku) do
    case query(
           opts,
           """
           SELECT DISTINCT component
           FROM meter_pricing_catalog
           WHERE resource_kind = 'llm' AND provider = $1 AND sku = $2
             AND effective_at <= $3 AND (expires_at IS NULL OR expires_at > $3)
           ORDER BY component
           """,
           [provider, sku, at]
         ) do
      {:ok, rows} -> {:ok, Enum.map(rows, fn [component] -> component end)}
      {:error, _} -> {:error, :hosted_model_policy_unavailable}
    end
  end

  defp record([key, policy, revision, updated_at, command_id]) do
    %{
      key: key,
      policy: policy,
      revision: revision,
      updated_at: updated_at,
      updated_by_command_id: command_id
    }
  end

  defp query(opts, statement, params) do
    repo = opts[:repo] || SystemsRuntime.get_env(:billing_core, :repo, BillingCore.Repo)
    sql = opts[:sql_runner] || Ecto.Adapters.SQL

    case sql.query!(repo, statement, params, timeout: @query_timeout) do
      %{rows: rows} when is_list(rows) -> {:ok, rows}
      other -> {:error, {:unexpected_result, other}}
    end
  rescue
    exception -> {:error, {exception.__struct__, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp text?(value),
    do: is_binary(value) and String.trim(value) != "" and byte_size(value) <= @max_text
end
