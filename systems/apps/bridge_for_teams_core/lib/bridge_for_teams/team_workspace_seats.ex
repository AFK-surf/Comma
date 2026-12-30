defmodule BridgeForTeams.TeamWorkspaceSeats do
  @moduledoc "Stripe seat subscriptions and directory admission for self-serve Team Workspaces."

  require Logger

  alias BillingCommerce.{PackageCatalog, PaidCycles, Subscriptions}
  alias BillingCore.TeamsAccess
  alias BillingStripe.{Events, Payments}
  alias BridgeForTeams.{Memberships, OrgCommaAccounts, Repo, TeamWorkspaceAdminAuth, TeamsPricing}
  alias BridgeForTeams.Schema.OrgMembership
  alias Ecto.Adapters.SQL

  @product TeamsAccess.self_serve_seat_product()
  @package elem(@product, 0)
  @products TeamsAccess.self_serve_seat_products()
  @versions Enum.map(@products, &elem(&1, 1))
  @version elem(List.last(@products), 1)
  @lookup elem(List.last(@products), 2)
  @amount 8_000
  @credits_per_seat 80_000_000
  @events ~w(invoice.paid invoice.payment_failed checkout.session.completed checkout.session.async_payment_succeeded customer.subscription.created customer.subscription.updated customer.subscription.deleted customer.subscription.paused customer.subscription.resumed customer.subscription.pending_update_applied customer.subscription.pending_update_expired)

  def catalog do
    %{
      packages: [%{code: @package, surface: "bridge", name: "Team Workspace", status: "active"}],
      versions:
        Enum.map(@products, fn {code, version, lookup} ->
          %{
            package_code: code,
            version: version,
            surface: "bridge",
            name: "Team Workspace",
            kind: "subscription",
            billing_period: "month",
            grant_period: "current_period",
            grant_credits: 0,
            currency: "usd",
            amount_minor: @amount,
            tax_behavior: "exclusive",
            usage_policy: seat_terms(version),
            provider_lookup_key: lookup,
            effective_at: seat_effective_at(version),
            status: "active"
          }
        end)
    }
  end

  defp seat_terms(@version) do
    %{"usage_credits" => %{"external_api" => true, "credit_multipliers" => %{"llm:*" => "0.8"}}}
  end

  defp seat_terms(_), do: %{}

  defp seat_effective_at(@version), do: ~U[2026-12-29 00:00:00Z]
  defp seat_effective_at(_), do: ~U[2026-12-01 00:00:00Z]

  @doc "Sync the seat price on the existing Teams Product. Dry-run does not write."
  def sync(opts \\ []) do
    attempts = Keyword.get(opts, :max_attempts, 3)
    sync_price(opts, attempts)
  end

  @doc "Synchronize the seat price from a release eval command without starting the system."
  def sync_release(opts \\ []) do
    Application.load(:billing_core)
    Application.load(:billing_commerce)
    Application.load(:billing_stripe)
    {:ok, _} = Application.ensure_all_started(:stripity_stripe)

    result =
      Ecto.Migrator.with_repo(BillingCore.Repo, fn repo ->
        sync(Keyword.put(opts, :repo, repo))
      end)

    case result do
      {:ok, {:ok, summary}, _} ->
        summary

      {:ok, {:error, reason}, _} ->
        raise "failed to sync Team Workspace seat pricing: #{inspect(reason)}"

      {:error, reason} ->
        raise "failed to start the billing repo: #{inspect(reason)}"
    end
  end

  defp sync_price(opts, attempts) do
    result =
      with {:ok, config} <- TeamsPricing.config(),
           {:ok, %{"data" => [%{"product" => product}], "has_more" => false}} <-
             config.api.list_prices(
               %{
                 lookup_keys: ["bridge_for_teams_seat"],
                 active: true,
                 limit: 2,
                 expand: ["data.product"]
               },
               config.opts
             ),
           %{"id" => product_id, "metadata" => %{"surface" => "bridge"}} <- product,
           {:ok, prices} <-
             config.api.list_prices(%{lookup_keys: [@lookup], limit: 2}, config.opts),
           {:ok, price} <- resolve_price(prices, product_id, config, opts) do
        sync_mapping(price, product_id, opts)
      else
        {:error, _} = error -> error
        _ -> {:error, :team_seat_product_drift}
      end

    case result do
      {:error, %{source: :stripe, code: code}}
      when attempts > 1 and code in [:api_error, :api_connection_error, :rate_limit_error] ->
        sync_price(opts, attempts - 1)

      other ->
        other
    end
  end

  defp resolve_price(%{"data" => [price], "has_more" => false}, _product, _config, _opts),
    do: {:ok, price}

  defp resolve_price(%{"data" => [], "has_more" => false}, product, config, opts) do
    if opts[:dry_run] do
      {:ok, nil}
    else
      config.api.create_price(
        %{
          product: product,
          currency: "usd",
          unit_amount: @amount,
          recurring: %{interval: "month", interval_count: 1, usage_type: "licensed"},
          lookup_key: @lookup,
          tax_behavior: :exclusive,
          metadata: %{surface: "bridge", package_code: @package, package_version: @version}
        },
        Keyword.put(config.opts, :idempotency_key, "teams:price:#{@lookup}")
      )
    end
  end

  defp resolve_price(_, _, _, _), do: {:error, :team_seat_price_drift}

  defp sync_mapping(nil, _product, _opts), do: {:ok, %{action: :create, lookup_key: @lookup}}

  defp sync_mapping(price, product, opts) do
    with %{
           "id" => id,
           "product" => ^product,
           "active" => true,
           "lookup_key" => @lookup,
           "currency" => "usd",
           "unit_amount" => @amount,
           "tax_behavior" => "exclusive",
           "billing_scheme" => "per_unit",
           "transform_quantity" => nil,
           "recurring" => %{
             "interval" => "month",
             "interval_count" => 1,
             "usage_type" => "licensed"
           }
         } <- price do
      if opts[:dry_run] do
        {:ok, %{action: :reuse, lookup_key: @lookup, provider_price_id: id}}
      else
        with {:ok, _} <- BillingCommerce.sync_local_pricing_catalog(catalog(), opts) do
          BillingCommerce.put_provider_price(%{
            repo: opts[:repo],
            package_code: @package,
            package_version: @version,
            provider: "stripe",
            provider_lookup_key: @lookup,
            provider_price_id: id,
            currency: "usd",
            amount_minor: @amount,
            metadata: %{
              "stripe_product_id" => product,
              "comma_purchasable" => get_in(price, ["metadata", "comma_purchasable"]) == "true"
            }
          })
        end
      end
    else
      _ -> {:error, :team_seat_price_drift}
    end
  end

  @doc "Check expansion under the existing organization row lock."
  def check_capacity(org, :activate) do
    case TeamsAccess.check(org.billing_account_id) do
      {:ok, :self_serve} -> check_capacity(org, :self_serve_activation)
      {:error, :billing_unavailable} = error -> error
      _ -> :ok
    end
  end

  def check_capacity(org, action) when action in [:join, :self_serve_activation] do
    case TeamsAccess.self_serve_seat_limit(org.billing_account_id) do
      {:ok, :unlimited} ->
        :ok

      {:ok, limit} ->
        occupied = Memberships.count_org_members(org.id)
        allowed? = if action == :join, do: occupied < limit, else: occupied <= max(1, limit)

        if allowed?, do: :ok, else: seat_limit_error(limit, occupied)

      error ->
        error
    end
  end

  defp seat_limit_error(limit, occupied),
    do: {:error, {:team_seat_limit_reached, %{seat_limit: limit, occupied_seats: occupied}}}

  def checkout(principal, org_ref, params, return_url) do
    with {:ok, {org, quantity, price}} <-
           admin_command(principal, org_ref, &prepare_checkout(&1, params)) do
      create_checkout(org, quantity, price, return_url)
    end
  end

  def change(principal, org_ref, params) do
    run_change(fn -> admin_command(principal, org_ref, &reserve_change(&1, params)) end)
  end

  def portal(principal, org_ref, return_url) do
    with {:ok, org} <- admin_command(principal, org_ref, &self_serve_org/1) do
      BridgeForTeams.PaidSignup.portal(org, return_url)
    end
  end

  def dashboard_checkout(org, user, params, return_url) do
    with {:ok, {org, quantity, price}} <-
           dashboard_command(org, user, &prepare_checkout(&1, params)) do
      create_checkout(org, quantity, price, return_url)
    end
  end

  def dashboard_change(org, user, params) do
    run_change(fn -> dashboard_command(org, user, &reserve_change(&1, params)) end)
  end

  defp admin_command(principal, org_ref, fun) do
    TeamWorkspaceAdminAuth.run_org_action(
      principal,
      org_ref,
      :manage_seats,
      &fun.(&1.org),
      lock_org: true
    )
  end

  defp dashboard_command(org, user, fun) do
    Repo.transaction(fn ->
      with :ok <- OrgCommaAccounts.lock_org(org.id),
           %OrgMembership{role: role} when role in ["owner", "admin"] <-
             Repo.get_by(OrgMembership, org_id: org.id, user_id: user.id),
           {:ok, result} <- fun.(org) do
        result
      else
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:insufficient_role)
      end
    end)
  end

  defp self_serve_org(org) do
    case TeamsAccess.check(org.billing_account_id) do
      {:ok, :self_serve} -> {:ok, org}
      {:ok, _} -> {:error, :teams_managed_account}
      {:error, :teams_subscription_required} -> {:error, :teams_managed_account}
      error -> error
    end
  end

  defp prepare_checkout(org, params) do
    with {:ok, _} <- self_serve_org(org),
         {:ok, quantity} <- quantity(params),
         :ok <- check_target(org, quantity),
         {:ok, price} <- checkout_price() do
      {:ok, {org, quantity, price}}
    end
  end

  defp check_target(org, quantity) do
    occupied = Memberships.count_org_members(org.id)
    if quantity >= max(1, occupied), do: :ok, else: seat_limit_error(quantity, occupied)
  end

  defp quantity(%{"quantity" => n}) when is_integer(n) and n in 1..2_147_483_647, do: {:ok, n}
  defp quantity(_), do: {:error, :invalid_team_seat_quantity}

  defp price_for_version(version) do
    with {_, ^version, lookup} <- Enum.find(@products, &(elem(&1, 1) == version)),
         {:ok, %{package_code: @package, package_version: ^version, provider_price_id: id}}
         when is_binary(id) <-
           BillingCommerce.get_provider_plan(%{
             surface: "bridge",
             provider: "stripe",
             provider_lookup_key: lookup,
             synced_only: true
           }) do
      {:ok, id}
    else
      _ -> {:error, :team_seat_price_not_configured}
    end
  end

  defp checkout_price do
    now = SystemsClock.utc_now()

    Enum.find_value(
      Enum.reverse(@versions),
      {:error, :team_seat_price_not_configured},
      fn version ->
        with true <- DateTime.compare(now, seat_effective_at(version)) != :lt,
             {:ok, id} <- price_for_version(version) do
          {:ok, {version, id}}
        else
          _ -> nil
        end
      end
    )
  end

  defp mapped_prices do
    for version <- @versions,
        {:ok, id} <- [price_for_version(version)],
        into: %{},
        do: {id, version}
  end

  defp create_checkout(org, quantity, {version, price}, return_url) do
    owner = %{
      billing_account_id: org.billing_account_id,
      product_owner_id: org.id,
      product_owner_type: "organization",
      surface: "bridge"
    }

    with {:ok, customer} <- BillingStripe.ensure_customer(Map.put(owner, :display_name, org.name)) do
      BillingStripe.create_checkout_session(
        Map.merge(owner, %{
          customer_id: customer.provider_customer_id,
          mode: "subscription",
          package_code: @package,
          package_version: version,
          provider_price_id: price,
          tax_behavior: "exclusive",
          billing_mode: "classic",
          quantity: quantity,
          success_url: return_url,
          cancel_url: return_url
        })
      )
    end
  end

  @minimum_charge 50
  @stripe_pending_seconds 23 * 60 * 60
  @renewal_margin_seconds 300
  @request_observation_seconds 300
  @stripe_clock_skew_seconds 60
  @recovery_phases ~w(baselining baselined invoicing restoring)

  defp reserve_change(org, params) do
    with {:ok, _} <- self_serve_org(org),
         {:ok, target} <- quantity(params),
         {:ok, key} <- operation_key(params["operation_key"]) do
      billing_action(org.billing_account_id, fn _account ->
        SQL.query!(
          repo(),
          """
          SELECT s.id FROM billing_subscriptions s
          WHERE s.billing_account_id = $1 AND s.source_type = 'stripe_subscription'
            AND s.package_code = $2 AND s.package_version = ANY($3)
            AND s.source_metadata->'seat_change_receipts' ? $4
          LIMIT 1
          """,
          [org.billing_account_id, @package, @versions, key],
          timeout: 1_000
        ).rows
        |> case do
          [[id]] ->
            replay_change(id, key, target)

          [] ->
            with {:ok, sub} <- current_subscription(org.billing_account_id),
                 {:ok, price} <- price_for_version(sub.package_version) do
              reserve_or_resume(org, sub, target, price, key)
            end
        end
      end)
    end
  end

  defp operation_key(key) when is_binary(key) and byte_size(key) in 8..100 do
    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, key),
      do: {:ok, key},
      else: {:error, :invalid_team_seat_operation_key}
  end

  defp operation_key(_), do: {:error, :invalid_team_seat_operation_key}

  defp replay_change(id, key, target) do
    [[receipt]] =
      query(
        "SELECT source_metadata->'seat_change_receipts'->$2 FROM billing_subscriptions WHERE id = $1",
        [id, key]
      )

    case receipt do
      %{"target_quantity" => ^target} -> {:ok, {:completed, key, receipt}}
      _ -> {:error, :team_seat_operation_key_conflict}
    end
  end

  defp current_subscription(account_id) do
    case query(
           """
           SELECT id, source_id, status, source_metadata, package_version
           FROM billing_subscriptions
           WHERE billing_account_id = $1 AND source_type = 'stripe_subscription'
             AND package_code = $2 AND package_version = ANY($3)
             AND status <> 'canceled'
             AND (status = 'active' OR source_metadata ? 'change_operation')
           ORDER BY (source_metadata ? 'change_operation') DESC, updated_at DESC, id DESC
           LIMIT 1 FOR UPDATE
           """,
           [account_id, @package, @versions]
         ) do
      [[id, source_id, status, metadata, version]] ->
        {:ok,
         %{
           id: id,
           source_id: source_id,
           status: status,
           metadata: metadata,
           package_version: version
         }}

      [] ->
        {:error, :team_seat_subscription_required}
    end
  end

  defp current_cycle(subscription_id) do
    case query(
           """
           SELECT id, period_start, period_end, source_metadata
           FROM billing_subscription_cycles
           WHERE subscription_id = $1 AND status <> 'replaced'
             AND period_start <= $2 AND period_end > $2
           ORDER BY period_start DESC LIMIT 1
           """,
           [subscription_id, SystemsClock.utc_now()]
         ) do
      [[id, starts, ends, metadata]] ->
        {:ok, %{id: id, start: starts, end: ends, metadata: metadata}}

      [] ->
        {:error, :team_seat_paid_cycle_required}
    end
  end

  defp reserve_or_resume(org, sub, target, price, key) do
    case sub.metadata["change_operation"] do
      %{"operation_key" => ^key, "target_quantity" => ^target} = operation ->
        {:ok, operation}

      %{"operation_key" => ^key} ->
        {:error, :team_seat_operation_key_conflict}

      %{} = operation ->
        if recovery_due?(operation),
          do: {:ok, {:recover, operation}},
          else: {:error, :team_seat_change_pending}

      nil when sub.status == "active" ->
        with :ok <- check_target(org, target),
             {:ok, cycle} <- current_cycle(sub.id),
             {:ok, state} <- TeamsAccess.self_serve_seat_state(org.billing_account_id) do
          reserve_operation(sub, cycle, state, target, price, key, org.billing_account_id)
        end

      nil ->
        {:error, :team_seat_subscription_required}
    end
  end

  defp reserve_operation(sub, cycle, state, target, price, key, account_id) do
    from = sub.metadata["quantity"]
    paid = state.paid_quantity
    billed? = target > paid
    sources = cycle.metadata["payment_sources"] || %{}

    cond do
      not is_integer(from) ->
        {:error, :team_seat_subscription_unavailable}

      billed? and Enum.any?(sources, fn {_, source} -> source["state"] == "disputed" end) ->
        {:error, :team_seat_dispute_pending}

      true ->
        operation = %{
          "operation_key" => key,
          "kind" => if(target < from, do: "seat_decrease", else: "seat_increase"),
          "phase" => "reserved",
          "cycle_id" => cycle.id,
          "subscription_id" => sub.source_id,
          "account_id" => account_id,
          "price_id" => price,
          "customer" => sub.metadata["stripe_customer_id"],
          "from_quantity" => from,
          "temporary_quantity" => if(billed?, do: paid),
          "paid_quantity" => paid,
          "target_quantity" => target,
          "billed" => billed?,
          "period_start" => DateTime.to_unix(cycle.start),
          "period_end" => DateTime.to_unix(cycle.end),
          "proration_date" => SystemsClock.system_time(:second)
        }

        save_subscription_metadata(sub.id, Map.put(sub.metadata, "change_operation", operation))
        {:ok, operation}
    end
  end

  defp recovery_due?(%{"phase" => phase} = op)
       when phase in @recovery_phases,
       do: observation_elapsed?(op) or SystemsClock.system_time(:second) >= op["period_end"]

  defp recovery_due?(op), do: SystemsClock.system_time(:second) >= op["period_end"]

  defp run_change(reserve) do
    case reserve.() do
      {:ok, {:recover, op}} ->
        with {:ok, config} <- TeamsPricing.config(),
             {:ok, sub, item} <- read_change_subscription(config, op),
             true <-
               item_period_end(sub, item) != op["period_end"] or
                 recoverable_quantity?(sub, item, op),
             {:ok, {:completed, _}} <- apply_change(config, sub, item, op) do
          case reserve.() do
            {:ok, {:recover, _}} -> {:error, :team_seat_change_pending}
            {:ok, operation} -> submit_change(operation)
            error -> error
          end
        else
          _ -> {:error, :team_seat_change_pending}
        end

      {:ok, operation} ->
        submit_change(operation)

      error ->
        error
    end
  end

  defp submit_change({:completed, key, receipt}), do: receipt_result(key, receipt)

  defp submit_change(%{"operation_key" => key} = op) do
    with {:ok, config} <- TeamsPricing.config(),
         {:ok, sub, item} <- read_change_subscription(config, op) do
      case apply_change(config, sub, item, op) do
        {:ok, {:completed, receipt}} ->
          receipt_result(key, receipt)

        {:ok, :pending} ->
          {:ok, %{operation_key: key, quantity: op["from_quantity"], pending: true}}

        {:error, _} ->
          unknown_change(key)
      end
    else
      {:error, _} -> unknown_change(key)
    end
  end

  defp receipt_result(key, %{"quantity" => quantity, "failure" => nil}),
    do: {:ok, %{operation_key: key, quantity: quantity, pending: false}}

  defp receipt_result(_key, %{"failure" => failure}),
    do: {:error, String.to_existing_atom(failure)}

  defp unknown_change(key),
    do: {:error, {:team_seat_change_unknown, %{operation_key: key}}}

  defp apply_change(config, sub, item, %{"phase" => "reserved"} = op) do
    cond do
      sub["pending_update"] != nil ->
        {:error, :team_seat_change_unknown}

      item_period_end(sub, item) != op["period_end"] ->
        close_renewed_change(config, sub, item, op, :team_seat_period_changed)

      item["quantity"] != op["from_quantity"] ->
        {:error, :team_seat_change_unknown}

      op["billed"] and get_in(sub, ["billing_mode", "type"]) == "flexible" ->
        complete_change(op, item, :team_seat_billing_mode_unsupported)

      not op["billed"] and item["quantity"] == op["target_quantity"] ->
        complete_change(op, item)

      not op["billed"] ->
        send_quantity(config, sub, item, op, "updating", op["target_quantity"], :none)

      true ->
        preflight_increase(config, sub, item, op)
    end
  end

  defp apply_change(config, sub, item, %{"phase" => "restoring"} = op),
    do: restore_original(config, sub, item, op)

  defp apply_change(config, sub, item, %{"phase" => phase} = op)
       when phase in ["baselining", "baselined"] do
    cond do
      item_period_end(sub, item) != op["period_end"] ->
        close_renewed_change(config, sub, item, op, :team_seat_period_changed)

      baseline_uncharged?(sub, op) and item["quantity"] == op["temporary_quantity"] ->
        reject_change(config, sub, item, op, :team_seat_change_rejected)

      baseline_uncharged?(sub, op) and item["quantity"] == op["from_quantity"] and
          observation_elapsed?(op) ->
        complete_change(op, item, :team_seat_change_rejected)

      true ->
        {:error, :team_seat_change_unknown}
    end
  end

  defp apply_change(config, sub, item, op) do
    actual = item["quantity"]
    phase = op["phase"]

    cond do
      phase == "updating" and item_period_end(sub, item) != op["period_end"] ->
        failure = if actual != op["target_quantity"], do: :team_seat_period_changed
        close_renewed_change(config, sub, item, op, failure)

      phase == "updating" and actual == op["target_quantity"] and is_nil(sub["pending_update"]) ->
        complete_change(op, item)

      phase in ["invoicing", "payment_pending"] ->
        reconcile_charge(config, sub, item, op)

      phase == "updating" and actual == op["from_quantity"] and
        is_nil(sub["pending_update"]) and observation_elapsed?(op) ->
        complete_change(op, item, :team_seat_change_rejected)

      true ->
        {:error, :team_seat_change_unknown}
    end
  end

  defp baseline_uncharged?(sub, %{"baseline_invoice_id" => invoice_id}),
    do: is_nil(sub["pending_update"]) and object_id(sub["latest_invoice"]) == invoice_id

  defp baseline_uncharged?(_, _), do: false

  defp preflight_increase(config, sub, item, op) do
    rebase? = item["quantity"] != op["temporary_quantity"]
    now = SystemsClock.system_time(:second)
    size = expected_proration_cents(op, op["paid_quantity"])
    window = op["period_end"] - now

    cond do
      size < @minimum_charge ->
        complete_change(op, item, :team_seat_change_too_small)

      rebase? and window <= @stripe_pending_seconds + @renewal_margin_seconds ->
        complete_change(op, item, :team_seat_period_changed)

      true ->
        with {:ok, preview} <- preview_increase(config, sub, item, op),
             :ok <- validate_collectible_amount(preview, op, item["quantity"]) do
          if rebase? do
            send_quantity(
              config,
              sub,
              item,
              op,
              "baselining",
              op["temporary_quantity"],
              :baseline
            )
          else
            charge_increase(config, sub, item, op, preview)
          end
        else
          {:error, :team_seat_change_too_small} ->
            complete_change(op, item, :team_seat_change_too_small)

          error ->
            error
        end
    end
  end

  defp send_quantity(config, sub, item, op, phase, quantity, stage) do
    extra =
      if stage == :baseline,
        do: %{"baseline_invoice_id" => object_id(sub["latest_invoice"])},
        else: %{}

    with {:ok, next} <- advance_operation(op, phase, extra) do
      case update_quantity(config, sub["id"], item, quantity, next, stage) do
        {:ok, _} ->
          with {:ok, current, current_item} <- read_change_subscription(config, next) do
            # Only the request that wrote the baseline may proceed to the invoice.
            if stage == :baseline and baseline_uncharged?(current, next) and
                 current_item["quantity"] == quantity do
              invoice_increase(config, current, current_item, next)
            else
              apply_change(config, current, current_item, next)
            end
          end

        {:error, %{source: :stripe, code: code}}
        when code in [:invalid_request_error, :card_error] ->
          confirm_rejection(config, next)

        error ->
          error
      end
    end
  end

  defp preview_increase(config, sub, item, op) do
    config.api.preview_invoice(
      %{
        subscription: sub["id"],
        subscription_details: %{
          items: [%{id: item["id"], quantity: op["target_quantity"]}],
          proration_behavior: "always_invoice",
          proration_date: op["proration_date"]
        }
      },
      config.opts
    )
  end

  defp invoice_increase(config, sub, item, op) do
    if item_period_end(sub, item) == op["period_end"] and
         op["period_end"] - SystemsClock.system_time(:second) >
           @stripe_pending_seconds + @renewal_margin_seconds do
      with {:ok, preview} <- preview_increase(config, sub, item, op) do
        charge_increase(config, sub, item, op, preview)
      end
    else
      reject_change(config, sub, item, op, :team_seat_period_changed)
    end
  end

  defp charge_increase(config, sub, item, op, preview) do
    with :ok <- validate_proration(preview, item["id"], op),
         :ok <- validate_collectible_amount(preview, op, op["paid_quantity"]),
         {:ok, next} <-
           advance_operation(op, "invoicing", %{
             "prior_invoice_id" => object_id(sub["latest_invoice"]),
             "subscription_item_id" => item["id"]
           }) do
      case update_quantity(config, sub["id"], item, op["target_quantity"], next, :billed) do
        {:ok, _} ->
          with {:ok, current, current_item} <- read_change_subscription(config, next) do
            reconcile_charge(config, current, current_item, next)
          end

        {:error, %{source: :stripe, code: code}}
        when code in [:invalid_request_error, :card_error] ->
          confirm_rejection(config, next)

        error ->
          error
      end
    else
      {:error, :invalid_team_seat_invoice} ->
        reject_change(config, sub, item, op, :team_seat_proration_mismatch)

      {:error, :team_seat_change_too_small} ->
        reject_change(config, sub, item, op, :team_seat_change_too_small)

      error ->
        error
    end
  end

  defp validate_collectible_amount(preview, op, provider_quantity) do
    lines = invoice_lines(preview)

    adjustment =
      expected_proration_cents(op, provider_quantity) -
        expected_proration_cents(op, op["paid_quantity"])

    other_amount = lines |> Enum.reject(&proration?/1) |> Enum.sum_by(& &1["amount"])
    due = preview["amount_due"]

    if is_integer(due) and due - max(other_amount, 0) - adjustment >= @minimum_charge,
      do: :ok,
      else: {:error, :team_seat_change_too_small}
  end

  defp expected_proration_cents(op, base) do
    duration = op["period_end"] - op["period_start"]
    remaining = op["period_end"] - op["proration_date"]
    seats = op["target_quantity"] - base
    div(seats * @credits_per_seat * max(remaining, 0), duration * 10_000)
  end

  defp reconcile_charge(config, sub, item, op) do
    if item_period_end(sub, item) == op["period_end"] do
      reconcile_current_charge(config, sub, item, op)
    else
      with {:ok, renewal} <- verified_renewal(config, sub, item, op),
           {:ok, old_invoice} <- old_charge_invoice(config, item, op),
           {:ok, outcome} <- renewed_charge_outcome(old_invoice, sub, item, op) do
        change_operation(op, fn local, account ->
          settle_renewed_operation(local, account, sub, item, op, renewal, outcome)
        end)
      end
    end
  end

  defp reconcile_current_charge(config, sub, item, op) do
    invoice_id = op["invoice_id"] || object_id(sub["latest_invoice"])

    cond do
      is_binary(invoice_id) and invoice_id != op["prior_invoice_id"] ->
        with {:ok, invoice} <- config.api.retrieve_invoice(invoice_id, %{}, config.opts),
             :ok <- match_change_invoice(invoice, item, op),
             {:ok, next} <- associate_invoice(op, invoice_id) do
          reconcile_invoice(config, sub, item, next, invoice)
        end

      unsubmitted_charge?(sub, item, op) and observation_elapsed?(op) ->
        reject_change(config, sub, item, op, :team_seat_change_rejected)

      true ->
        {:ok, :pending}
    end
  end

  defp unsubmitted_charge?(sub, item, op) do
    op["phase"] == "invoicing" and is_nil(op["invoice_id"]) and
      is_nil(sub["pending_update"]) and object_id(sub["latest_invoice"]) == op["prior_invoice_id"] and
      item["quantity"] in [op["from_quantity"], op["temporary_quantity"]]
  end

  defp old_charge_invoice(config, item, %{"invoice_id" => id} = op) when is_binary(id) do
    with {:ok, %{"id" => ^id} = invoice} <- config.api.retrieve_invoice(id, %{}, config.opts),
         :ok <- match_change_invoice(invoice, item, op) do
      {:ok, invoice}
    else
      {:error, _} -> unresolved_old_charge(op, :associated_invoice_unverified)
      _ -> unresolved_old_charge(op, :associated_invoice_missing)
    end
  end

  defp old_charge_invoice(config, item, %{"phase" => "invoicing"} = op) do
    earliest = op["stage_at"] - @stripe_clock_skew_seconds

    params = %{
      subscription: op["subscription_id"],
      customer: op["customer"],
      created: %{gte: earliest, lt: op["period_end"]},
      limit: 20
    }

    case list_invoices(config, params) do
      {:ok, %{"data" => invoices, "has_more" => false}} ->
        invoices
        |> Enum.filter(&old_charge_header?(&1, op, earliest))
        |> Enum.group_by(&classify_old_charge(&1, item, op))
        |> select_old_charge(op)

      {:ok, _} ->
        unresolved_old_charge(op, :incomplete_invoice_list)

      {:error, _} ->
        unresolved_old_charge(op, :invoice_list_unavailable)
    end
  end

  defp select_old_charge(%{incomplete_lines: [_ | _]}, op),
    do: unresolved_old_charge(op, :incomplete_invoice_lines)

  defp select_old_charge(%{match: [invoice]}, _op), do: {:ok, invoice}

  defp select_old_charge(%{match: [_ | _]}, op),
    do: unresolved_old_charge(op, :ambiguous_invoices)

  defp select_old_charge(%{mismatch: [_ | _]}, op),
    do: unresolved_old_charge(op, :invoice_mismatch)

  defp select_old_charge(_candidates, _op), do: {:ok, nil}

  defp unresolved_old_charge(op, reason) do
    Logger.error("team_seat_old_charge_unresolved",
      stripe_subscription_id: op["subscription_id"],
      operation_key: op["operation_key"],
      period_end: op["period_end"],
      reason: reason
    )

    {:error, :team_seat_change_unknown}
  end

  # Use the same Stripe SDK and options as the billing adapter.
  defp list_invoices(%{api: BillingStripe.StripityAPI, opts: opts}, params),
    do: Stripe.Invoice.list(params, opts)

  defp list_invoices(config, params), do: config.api.list_invoices(params, config.opts)

  defp old_charge_header?(invoice, op, earliest) do
    id = invoice["id"]
    created = invoice["created"]

    is_binary(id) and id != op["prior_invoice_id"] and invoice["currency"] == "usd" and
      invoice["billing_reason"] == "subscription_update" and
      subscription_id("invoice.paid", invoice) == op["subscription_id"] and
      object_id(invoice["customer"]) == op["customer"] and
      is_integer(created) and created >= earliest and created < op["period_end"]
  end

  defp classify_old_charge(
         %{"lines" => %{"data" => lines, "has_more" => false}} = invoice,
         item,
         op
       )
       when is_list(lines) do
    if item["id"] == (op["subscription_item_id"] || item["id"]) and
         Enum.all?(lines, &strict_proration_amount?(&1, op)) and
         validate_proration(invoice, item["id"], op) == :ok and
         invoice["total_excluding_tax"] == net_proration(invoice),
       do: :match,
       else: :mismatch
  end

  defp classify_old_charge(_invoice, _item, _op), do: :incomplete_lines

  defp strict_proration_amount?(%{"quantity" => quantity, "amount" => amount} = line, op)
       when is_integer(quantity) and quantity >= 0 and is_integer(amount) do
    expected = expected_proration_cents(op, op["target_quantity"] - quantity)
    proration?(line) and abs(abs(amount) - expected) <= 1
  end

  defp strict_proration_amount?(_, _), do: false

  defp renewed_charge_outcome(%{"status" => "paid"} = invoice, sub, item, op) do
    if zero_collection?(invoice) do
      {:ok, {:failed, :team_seat_change_too_small}}
    else
      with true <- item["quantity"] == op["target_quantity"],
           {:ok, record} when is_map(record) <-
             paid_invoice_snapshot(invoice, sub, item, op["price_id"]),
           true <- DateTime.to_unix(record.payment.paid_at) < op["period_end"] do
        {:ok, {:paid, record}}
      else
        _ -> {:error, :team_seat_change_unknown}
      end
    end
  end

  defp renewed_charge_outcome(%{"status" => "void"}, _sub, _item, _op),
    do: {:ok, {:failed, :team_seat_change_rejected}}

  defp renewed_charge_outcome(nil, _sub, item, op) do
    if item["quantity"] in [op["from_quantity"], op["temporary_quantity"]] and
         item["quantity"] != op["target_quantity"],
       do: {:ok, {:failed, :team_seat_period_changed}},
       else: {:error, :team_seat_change_unknown}
  end

  defp renewed_charge_outcome(_, _, _, _), do: {:error, :team_seat_change_unknown}

  defp reconcile_invoice(config, sub, item, op, invoice) do
    cond do
      invoice["status"] == "void" and is_nil(sub["pending_update"]) ->
        reject_change(config, sub, item, op, :team_seat_change_rejected)

      zero_collection?(invoice) and is_nil(sub["pending_update"]) ->
        reject_change(config, sub, item, op, :team_seat_change_too_small)

      invoice["status"] == "paid" and item["quantity"] == op["target_quantity"] and
          is_nil(sub["pending_update"]) ->
        reconcile_paid_invoice(sub, item, op, invoice)

      true ->
        {:ok, :pending}
    end
  end

  defp reconcile_paid_invoice(sub, item, op, invoice) do
    with {:ok, record} when is_map(record) <-
           paid_invoice_snapshot(invoice, sub, item, op["price_id"]) do
      change_operation(op, fn local, account ->
        with :ok <- record_invoice(op["account_id"], account, sub, item, record) do
          # record_invoice may associate this invoice with this operation before recording it.
          {:ok, refreshed} = subscription_row(op["account_id"], sub["id"])
          metadata = Map.put(refreshed.metadata, "quantity", item["quantity"])
          {updated, receipt} = archive_operation(metadata, op, item["quantity"], nil)
          save_subscription_metadata(local.id, updated)
          {:ok, {:completed, receipt}}
        end
      end)
    else
      _ -> {:error, :team_seat_change_unknown}
    end
  end

  defp zero_collection?(invoice),
    do: invoice["status"] == "paid" and invoice["amount_paid"] == 0

  defp match_change_invoice(invoice, item, op) do
    if invoice["billing_reason"] == "subscription_update" and
         subscription_id("invoice.paid", invoice) == op["subscription_id"] and
         object_id(invoice["customer"]) == op["customer"] do
      validate_proration(invoice, item["id"], op)
    else
      {:error, :team_seat_change_unknown}
    end
  end

  defp associate_invoice(%{"invoice_id" => id} = op, id), do: {:ok, op}

  defp associate_invoice(%{"phase" => "invoicing"} = op, id) do
    advance_operation(op, "payment_pending", %{"invoice_id" => id})
  end

  defp associate_invoice(_, _), do: {:error, :team_seat_change_unknown}

  defp observation_elapsed?(op),
    do: SystemsClock.system_time(:second) - op["stage_at"] >= @request_observation_seconds

  defp confirm_rejection(config, op) do
    with {:ok, sub, item} <- read_change_subscription(config, op),
         true <- is_nil(sub["pending_update"]),
         true <-
           object_id(sub["latest_invoice"]) == op["prior_invoice_id"] or
             op["phase"] != "invoicing",
         true <- op["phase"] != "baselining" or baseline_uncharged?(sub, op) do
      reject_change(config, sub, item, op, :team_seat_change_rejected)
    else
      _ -> {:error, :team_seat_change_unknown}
    end
  end

  defp reject_change(config, sub, item, op, reason) do
    cond do
      item_period_end(sub, item) != op["period_end"] ->
        close_renewed_change(config, sub, item, op, reason)

      item["quantity"] == op["from_quantity"] ->
        complete_change(op, item, reason)

      true ->
        with {:ok, next} <-
               advance_operation(op, "restoring", %{
                 "failure" => Atom.to_string(reason),
                 "restore_invoice_id" => object_id(sub["latest_invoice"])
               }) do
          restore_original(config, sub, item, next)
        end
    end
  end

  defp restore_original(config, sub, item, op) do
    reason = String.to_existing_atom(op["failure"])

    cond do
      item_period_end(sub, item) != op["period_end"] ->
        close_renewed_change(config, sub, item, op, reason)

      not is_nil(sub["pending_update"]) or
          object_id(sub["latest_invoice"]) != op["restore_invoice_id"] ->
        {:error, :team_seat_change_unknown}

      item["quantity"] == op["from_quantity"] ->
        complete_change(op, item, reason)

      item["quantity"] not in [op["temporary_quantity"], op["target_quantity"]] ->
        {:error, :team_seat_change_unknown}

      op["period_end"] - SystemsClock.system_time(:second) <= @renewal_margin_seconds ->
        {:error, :team_seat_change_unknown}

      true ->
        with true <- is_nil(op["rollback_requested"]) or observation_elapsed?(op),
             {:ok, next} <- advance_operation(op, "restoring", %{"rollback_requested" => true}),
             {:ok, _} <-
               update_quantity(config, sub["id"], item, op["from_quantity"], next, :rollback),
             {:ok, checked, restored} <- read_change_subscription(config, next),
             true <- restored["quantity"] == op["from_quantity"] do
          restore_original(config, checked, restored, next)
        else
          _ -> {:error, :team_seat_change_unknown}
        end
    end
  end

  defp close_renewed_change(config, sub, item, op, reason) do
    with {:ok, renewal} <- verified_renewal(config, sub, item, op) do
      change_operation(op, fn local, account ->
        settle_renewed_operation(local, account, sub, item, op, renewal, {:failed, reason})
      end)
    end
  end

  defp verified_renewal(config, sub, item, op) do
    starts = item["current_period_start"] || sub["current_period_start"]
    ends = item_period_end(sub, item)

    with true <- is_integer(starts) and starts >= op["period_end"],
         true <- is_nil(sub["pending_update"]),
         id when is_binary(id) <- object_id(sub["latest_invoice"]),
         {:ok, %{"id" => ^id, "billing_reason" => "subscription_cycle"} = invoice} <-
           config.api.retrieve_invoice(id, %{}, config.opts),
         true <- object_id(invoice["customer"]) == op["customer"],
         {:ok, renewal} when is_map(renewal) <-
           paid_invoice_snapshot(invoice, sub, item, op["price_id"]),
         true <- renewal_matches?(renewal, sub, item, starts, ends) do
      {:ok, renewal}
    else
      _ -> {:error, :team_seat_change_unknown}
    end
  end

  defp renewal_matches?(invoice, sub, item, starts, ends) do
    invoice.object["billing_reason"] == "subscription_cycle" and
      invoice.id == object_id(sub["latest_invoice"]) and not invoice.proration? and
      invoice.quantity == item["quantity"] and
      DateTime.to_unix(invoice.payment.valid_from) == starts and
      DateTime.to_unix(invoice.payment.expires_at) == ends
  end

  defp settle_renewed_operation(local, account, sub, item, op, renewal, outcome) do
    with :ok <- record_invoice(op["account_id"], account, sub, item, renewal),
         :ok <- record_old_charge(local, op, outcome) do
      {metadata, receipt} = archive_renewal(local.metadata, op, renewal, outcome)
      save_subscription_metadata(local.id, metadata)
      {:ok, {:completed, receipt}}
    end
  end

  defp record_old_charge(local, op, {:paid, invoice}) do
    with {:ok, cycle} <- cycle_by_invoice_period(local.id, invoice.payment.expires_at),
         true <- cycle.id == op["cycle_id"] do
      record_allocation(local, cycle, invoice, invoice.quantity - op["paid_quantity"])
    else
      _ -> {:error, :team_seat_change_not_confirmed}
    end
  end

  defp record_old_charge(_local, _op, {:failed, _}), do: :ok

  defp archive_renewal(metadata, op, renewal, outcome) do
    actual = renewal.quantity
    {reason, evidence} = renewal_evidence(op, renewal, outcome)

    metadata
    |> Map.put("quantity", actual)
    |> archive_operation(op, actual, reason, evidence)
  end

  defp renewal_evidence(_op, renewal, {:paid, invoice}),
    do: {nil, %{"invoice_id" => invoice.id, "renewal_invoice_id" => renewal.id}}

  defp renewal_evidence(op, renewal, {:failed, reason}) do
    actual = renewal.quantity
    difference = actual - op["from_quantity"]

    if op["phase"] in ["baselining", "baselined", "invoicing", "payment_pending", "restoring"] and
         actual == op["temporary_quantity"] and difference != 0 do
      reconciliation = %{
        "status" => "needs_review",
        "confirmed_renewal_quantity" => op["from_quantity"],
        "temporary_quantity" => op["temporary_quantity"],
        "actual_renewal_quantity" => actual,
        "invoice_id" => renewal.id,
        "seat_difference" => difference,
        "amount_difference_cents" => difference * @amount,
        "currency" => "usd"
      }

      Logger.error("team_seat_renewal_quantity_mismatch",
        billing_subscription_id: op["subscription_id"],
        stripe_invoice_id: renewal.id,
        confirmed_renewal_quantity: op["from_quantity"],
        temporary_quantity: op["temporary_quantity"],
        actual_renewal_quantity: actual,
        seat_difference: difference,
        amount_difference_cents: difference * @amount,
        reconciliation_status: "needs_review"
      )

      {reason, %{"reconciliation" => reconciliation}}
    else
      {reason, %{}}
    end
  end

  defp read_change_subscription(config, op) do
    with {:ok, sub} <- config.api.retrieve_subscription(op["subscription_id"], %{}, config.opts),
         true <-
           sub["id"] == op["subscription_id"] and object_id(sub["customer"]) == op["customer"],
         {:ok, item} <- seat_item(sub, op["price_id"]) do
      {:ok, sub, item}
    else
      false -> {:error, :team_seat_subscription_unavailable}
      error -> error
    end
  end

  defp advance_operation(op, phase, extra) do
    change_operation(op, fn local, _account ->
      next =
        op
        |> Map.merge(extra)
        |> Map.merge(%{"phase" => phase, "stage_at" => SystemsClock.system_time(:second)})

      save_subscription_metadata(local.id, Map.put(local.metadata, "change_operation", next))
      {:ok, next}
    end)
  end

  defp complete_change(op, item, failure \\ nil) do
    change_operation(op, fn local, _account ->
      metadata = Map.put(local.metadata, "quantity", item["quantity"])
      {updated, receipt} = archive_operation(metadata, op, item["quantity"], failure)
      save_subscription_metadata(local.id, updated)
      {:ok, {:completed, receipt}}
    end)
  end

  defp change_operation(op, change) do
    billing_action(op["account_id"], fn account ->
      with {:ok, local} <- subscription_row(op["account_id"], op["subscription_id"]),
           true <- local.metadata["change_operation"] == op do
        change.(local, account)
      else
        _ -> {:error, :team_seat_change_unknown}
      end
    end)
  end

  defp archive_operation(metadata, op, quantity, failure, evidence \\ %{}) do
    receipt =
      Map.merge(evidence, %{
        "target_quantity" => op["target_quantity"],
        "quantity" => quantity,
        "failure" => if(failure, do: Atom.to_string(failure))
      })

    receipts = Map.put(metadata["seat_change_receipts"] || %{}, op["operation_key"], receipt)

    {metadata |> Map.put("seat_change_receipts", receipts) |> Map.delete("change_operation"),
     receipt}
  end

  defp update_quantity(config, id, item, target, op, stage) do
    params = %{items: [%{id: item["id"], quantity: target}], proration_behavior: "none"}

    params =
      if stage == :billed do
        Map.merge(params, %{
          proration_behavior: "always_invoice",
          payment_behavior: "pending_if_incomplete",
          proration_date: op["proration_date"]
        })
      else
        params
      end

    opts =
      Keyword.put(
        config.opts,
        :idempotency_key,
        "teams:seats:#{id}:#{op["operation_key"]}:#{stage}"
      )

    config.api.update_subscription(id, params, opts)
  end

  @doc false
  def prepare(%{"id" => event_id, "type" => type, "data" => %{"object" => object}} = event)
      when type in @events do
    metadata = Events.billing_metadata(object)

    prices = mapped_prices()

    with true <- map_size(prices) > 0 and seat_event?(object, metadata, prices),
         id when is_binary(id) <- subscription_id(type, object),
         revision = subscription_revision(id),
         {:ok, config} <- TeamsPricing.config(),
         {:ok, sub} <- config.api.retrieve_subscription(id, %{}, config.opts),
         {:ok, item} <- seat_item(sub, prices),
         price = object_id(item["price"]),
         {:ok, {sub, item, revision}} <-
           prepare_terminal_event(config, event, sub, item, revision),
         {:ok, invoice} <- prepare_invoice(config, event, sub, item, price),
         {:ok, renewed_operation} <-
           prepare_renewed_operation(config, invoice, sub, item, revision) do
      account_id = get_in(sub, ["metadata", "billing_account_id"])

      {:ok,
       fn ->
         billing_action(account_id, fn account ->
           with :ok <- validate_owner(sub, account, account_id),
                :ok <- check_revision(id, revision),
                :ok <-
                  apply_prepared_invoice(
                    account_id,
                    account,
                    sub,
                    item,
                    invoice,
                    renewed_operation
                  ),
                {:ok, result} <- mirror(account_id, sub, item, event_id, invoice) do
             {:ok, result}
           end
         end)
       end}
    else
      {:error, :team_seat_price_not_configured} -> :unhandled
      false -> :unhandled
      nil -> :unhandled
      {:error, _} = error -> error
    end
  end

  def prepare(_), do: :unhandled

  defp prepare_renewed_operation(config, %{proration?: true} = invoice, sub, item, revision) do
    op = revision_operation(revision)

    if is_map(op) and op["phase"] in ["invoicing", "payment_pending"] and
         DateTime.to_unix(invoice.payment.expires_at) == op["period_end"] and
         item_period_end(sub, item) != op["period_end"] do
      with {:ok, renewal} <- verified_renewal(config, sub, item, op),
           {:ok, %{"id" => id} = matched} when id == invoice.id <-
             old_charge_invoice(config, item, op),
           {:ok, {:paid, _} = outcome} <- renewed_charge_outcome(matched, sub, item, op) do
        {:ok, {op, renewal, outcome}}
      else
        _ -> {:error, :team_seat_change_not_confirmed}
      end
    else
      {:ok, nil}
    end
  end

  defp prepare_renewed_operation(config, %{proration?: false} = renewal, sub, item, revision) do
    op = revision_operation(revision)
    starts = item["current_period_start"] || sub["current_period_start"]

    with %{"phase" => "invoicing", "temporary_quantity" => temporary} <- op,
         true <- is_nil(op["invoice_id"]) and is_nil(sub["pending_update"]),
         true <- is_integer(starts) and starts >= op["period_end"],
         true <- is_integer(temporary) and temporary != op["from_quantity"],
         true <- renewal.quantity == temporary,
         true <- renewal_matches?(renewal, sub, item, starts, item_period_end(sub, item)),
         {:ok, old_invoice} <- old_charge_invoice(config, item, op),
         {:ok, {:failed, _} = outcome} <- renewed_charge_outcome(old_invoice, sub, item, op) do
      {:ok, {op, renewal, outcome}}
    else
      # The verified renewal can be recorded while the old operation remains open.
      _ -> {:ok, nil}
    end
  end

  defp prepare_renewed_operation(_config, _invoice, _sub, _item, _revision), do: {:ok, nil}

  defp apply_prepared_invoice(account_id, account, sub, item, invoice, nil),
    do: record_invoice(account_id, account, sub, item, invoice)

  defp apply_prepared_invoice(account_id, account, sub, item, _invoice, {op, renewal, outcome}) do
    with {:ok, local} <- subscription_row(account_id, sub["id"]),
         {:ok, {:completed, _}} <-
           settle_renewed_operation(local, account, sub, item, op, renewal, outcome) do
      :ok
    end
  end

  # Provider I/O must finish before the webhook journal takes the Billing lock.
  defp prepare_terminal_event(
         config,
         %{"type" => "customer.subscription.updated"},
         sub,
         item,
         revision
       ) do
    op = revision_operation(revision)

    case op do
      %{"phase" => phase} when phase in @recovery_phases ->
        if item_period_end(sub, item) == op["period_end"] and
             object_id(sub["customer"]) == op["customer"] and
             recoverable_quantity?(sub, item, op) do
          # Stripe retries failed webhook deliveries. Give the live command time to
          # advance before using the same recovery transition as a command retry.
          with true <- observation_elapsed?(op),
               {:ok, {:completed, _}} <- apply_change(config, sub, item, op),
               current_revision = subscription_revision(sub["id"]),
               {:ok, checked, checked_item} <- read_change_subscription(config, op) do
            {:ok, {checked, checked_item, current_revision}}
          else
            false -> {:error, :team_seat_change_pending}
            error -> error
          end
        else
          {:ok, {sub, item, revision}}
        end

      _ ->
        {:ok, {sub, item, revision}}
    end
  end

  defp prepare_terminal_event(config, event, sub, item, revision) do
    op = revision_operation(revision)
    type = event["type"]
    object = event["data"]["object"]

    invoice_id =
      case type do
        "customer.subscription.pending_update_expired" -> object_id(object["latest_invoice"])
        "invoice.paid" -> object["id"]
        _ -> nil
      end

    matching? =
      is_map(op) and op["phase"] in ["invoicing", "payment_pending", "restoring"] and
        is_binary(invoice_id) and invoice_id != op["prior_invoice_id"] and
        (op["invoice_id"] || object_id(sub["latest_invoice"])) == invoice_id and
        is_nil(sub["pending_update"])

    if matching? do
      with {:ok, invoice} <- config.api.retrieve_invoice(invoice_id, %{}, config.opts) do
        terminal? =
          (type == "customer.subscription.pending_update_expired" and invoice["status"] == "void") or
            (type == "invoice.paid" and zero_collection?(invoice))

        if terminal? do
          reconcile_terminal_event(config, sub, item, op, invoice)
        else
          {:ok, {sub, item, revision}}
        end
      end
    else
      {:ok, {sub, item, revision}}
    end
  end

  defp recoverable_quantity?(sub, item, %{"phase" => "restoring"} = op) do
    is_nil(sub["pending_update"]) and
      object_id(sub["latest_invoice"]) == op["restore_invoice_id"] and
      item["quantity"] in [op["from_quantity"], op["temporary_quantity"], op["target_quantity"]]
  end

  defp recoverable_quantity?(sub, item, %{"phase" => "invoicing"} = op),
    do: unsubmitted_charge?(sub, item, op)

  defp recoverable_quantity?(sub, item, %{"phase" => phase} = op)
       when phase in ["baselining", "baselined"],
       do:
         baseline_uncharged?(sub, op) and
           item["quantity"] in [op["from_quantity"], op["temporary_quantity"]]

  defp recoverable_quantity?(_sub, _item, _op), do: false

  defp revision_operation([[_id, _updated_at, metadata]]), do: metadata["change_operation"]
  defp revision_operation([]), do: nil

  defp reconcile_terminal_event(config, sub, item, op, invoice) do
    with :ok <- match_change_invoice(invoice, item, op),
         {:ok, next} <- terminal_operation(op, invoice["id"]),
         {:ok, {:completed, _}} <- settle_terminal_invoice(config, sub, item, next, invoice),
         revision = subscription_revision(sub["id"]),
         {:ok, checked, checked_item} <- read_change_subscription(config, op) do
      {:ok, {checked, checked_item, revision}}
    end
  end

  defp terminal_operation(%{"phase" => "restoring", "invoice_id" => id} = op, id), do: {:ok, op}
  defp terminal_operation(op, id), do: associate_invoice(op, id)

  defp settle_terminal_invoice(config, sub, item, %{"phase" => "restoring"} = op, _invoice),
    do: restore_original(config, sub, item, op)

  defp settle_terminal_invoice(config, sub, item, op, invoice),
    do: reconcile_invoice(config, sub, item, op, invoice)

  defp seat_event?(object, metadata, prices) do
    metadata["package_code"] == @package or
      Enum.any?(
        get_in(object, ["items", "data"]) || [],
        &Map.has_key?(prices, object_id(&1["price"]))
      ) or
      Enum.any?(get_in(object, ["lines", "data"]) || [], &Map.has_key?(prices, line_price(&1)))
  end

  defp subscription_id("customer.subscription." <> _, object), do: object["id"]

  defp subscription_id(_, object),
    do:
      object_id(
        get_in(object, ["parent", "subscription_details", "subscription"]) ||
          object["subscription"]
      )

  defp seat_item(sub, price) do
    case get_in(sub, ["items", "data"]) do
      [%{"id" => id, "quantity" => n} = item] when is_binary(id) and is_integer(n) and n >= 0 ->
        actual = object_id(item["price"])

        if actual == price or (is_map(price) and Map.has_key?(price, actual)),
          do: {:ok, item},
          else: {:error, :team_seat_price_mismatch}

      _ ->
        {:error, :team_seat_subscription_unavailable}
    end
  end

  defp prepare_invoice(
         config,
         %{"type" => "invoice.paid", "data" => %{"object" => object}},
         sub,
         item,
         price
       ) do
    with {:ok, invoice} <- config.api.retrieve_invoice(object["id"], %{}, config.opts) do
      paid_invoice_snapshot(invoice, sub, item, price)
    end
  end

  defp prepare_invoice(_config, _event, _sub, _item, _price), do: {:ok, nil}

  defp paid_invoice_snapshot(invoice, sub, item, price) do
    with true <- invoice["status"] == "paid" and invoice["currency"] == "usd",
         true <- subscription_id("invoice.paid", invoice) == sub["id"],
         [line] <- Enum.filter(invoice_lines(invoice), &(&1["amount"] > 0)),
         true <- line_price(line) == price and line_item_id(line) == item["id"],
         qty when is_integer(qty) and qty > 0 <- line["quantity"],
         %{"start" => starts, "end" => ends}
         when is_integer(starts) and is_integer(ends) and ends > starts <-
           line["period"],
         {:ok, payment} when is_map(payment) <- Payments.invoice_payment(invoice),
         true <- payment.currency == "usd" and payment.customer_id == object_id(sub["customer"]) do
      {:ok,
       %{
         object: invoice,
         id: invoice["id"],
         quantity: qty,
         proration?: proration?(line),
         payment:
           Map.merge(payment, %{
             teams_seats: qty,
             valid_from: DateTime.from_unix!(starts),
             expires_at: DateTime.from_unix!(ends)
           })
       }}
    else
      {:ok, :not_stripe_payment} -> {:ok, nil}
      {:error, _} = error -> error
      _ -> {:error, :invalid_team_seat_invoice}
    end
  end

  defp invoice_lines(%{"lines" => %{"data" => lines, "has_more" => false}}), do: lines
  defp invoice_lines(_), do: []

  defp line_price(line),
    do: get_in(line, ["pricing", "price_details", "price"]) || object_id(line["price"])

  defp line_item_id(line),
    do:
      get_in(line, ["parent", "subscription_item_details", "subscription_item"]) ||
        get_in(line, ["parent", "invoice_item_details", "subscription_item"]) ||
        line["subscription_item"]

  defp proration?(line),
    do:
      line["proration"] == true or
        get_in(line, ["parent", "subscription_item_details", "proration"]) == true or
        get_in(line, ["parent", "invoice_item_details", "proration"]) == true

  defp validate_proration(invoice, item, op) do
    lines = Enum.filter(invoice_lines(invoice), &(proration?(&1) and &1["amount"] != 0))
    expected = expected_proration_cents(op, op["paid_quantity"])

    with [debit] <- Enum.filter(lines, &(&1["amount"] > 0)),
         credits = Enum.filter(lines, &(&1["amount"] < 0)),
         true <- valid_proration_credit?(credits, op["paid_quantity"]),
         true <- length(lines) == length(credits) + 1,
         true <- Enum.all?(lines, &valid_proration_line?(&1, item, op)),
         true <- debit["quantity"] == op["target_quantity"],
         net = net_proration(invoice),
         true <- net > 0 and abs(net - expected) <= 1 do
      :ok
    else
      _ -> {:error, :invalid_team_seat_invoice}
    end
  end

  defp valid_proration_credit?([], 0), do: true
  defp valid_proration_credit?([%{"quantity" => paid}], paid), do: paid > 0
  defp valid_proration_credit?(_, _), do: false

  defp valid_proration_line?(line, item, op) do
    line_item_id(line) == item and line_price(line) == op["price_id"] and
      line["period"] == %{"start" => op["proration_date"], "end" => op["period_end"]}
  end

  defp record_invoice(_account_id, _account, _sub, _item, nil), do: :ok

  defp record_invoice(account_id, account, sub, item, %{proration?: true} = invoice) do
    with {:ok, local} <- subscription_row(account_id, sub["id"]),
         {:ok, cycle} <- cycle_by_invoice_period(local.id, invoice.payment.expires_at) do
      if recorded?(cycle, invoice.id) do
        :ok
      else
        op = local.metadata["change_operation"] || %{}

        with true <- op["billed"] == true and op["cycle_id"] == cycle.id,
             true <- op["phase"] in ["invoicing", "payment_pending"],
             true <- (op["invoice_id"] || object_id(sub["latest_invoice"])) == invoice.id,
             true <- invoice.id != op["prior_invoice_id"],
             true <-
               op["target_quantity"] == invoice.quantity and item["quantity"] == invoice.quantity,
             :ok <- match_change_invoice(invoice.object, item, op),
             total when is_integer(total) <- invoice.object["total_excluding_tax"],
             true <- total >= net_proration(invoice.object) do
          correlated = Map.merge(op, %{"invoice_id" => invoice.id, "phase" => "payment_pending"})

          save_subscription_metadata(
            local.id,
            Map.put(local.metadata, "change_operation", correlated)
          )

          record_allocation(local, cycle, invoice, invoice.quantity - op["paid_quantity"])
        else
          false -> {:error, :team_seat_change_not_confirmed}
          {:error, _} = error -> error
          _ -> {:error, :invalid_team_seat_invoice}
        end
      end
    else
      {:error, :not_found} ->
        # A proration invoice can reach the webhook journal before its base cycle.
        if account.pending,
          do: {:error, :team_seat_paid_cycle_required},
          else: {:error, :team_seat_change_not_confirmed}
    end
  end

  defp record_invoice(account_id, account, sub, item, invoice) do
    invoice_paid? =
      is_integer(invoice.object["total_excluding_tax"]) and
        invoice.object["total_excluding_tax"] >= invoice.quantity * @amount and
        invoice.object["billing_reason"] in ["subscription_create", "subscription_cycle"] and
        DateTime.diff(invoice.payment.expires_at, invoice.payment.valid_from, :second) in (28 *
                                                                                             86_400)..(31 *
                                                                                                         86_400)

    with true <- invoice_paid?,
         {:ok, version} <- Map.fetch(mapped_prices(), object_id(item["price"])),
         {:ok, existing_key} <- purchase_key(account_id, account, sub, item, invoice, version),
         {:ok, %{subscription: local, cycles: [cycle]}} <-
           Subscriptions.create_subscription(%{
             billing_account_id: account_id,
             product_owner_type: "organization",
             product_owner_id: account.org,
             surface: "bridge",
             package_code: @package,
             package_version: version,
             source_type: "stripe_subscription",
             source_id: sub["id"],
             source_event_id: invoice.id,
             idempotency_key: "stripe:subscription:" <> sub["id"],
             subscription_checkout_key: existing_key,
             source_metadata: %{"stripe_customer_id" => object_id(sub["customer"])},
             periods: [
               %{
                 cycle_key: invoice.id,
                 valid_from: invoice.payment.valid_from,
                 expires_at: invoice.payment.expires_at
               }
             ]
           }) do
      record_allocation(local, cycle, invoice, invoice.quantity)
    else
      false -> {:error, :invalid_team_seat_invoice}
      :error -> {:error, :team_seat_price_mismatch}
      {:error, _} = error -> error
    end
  end

  defp purchase_key(account_id, account, sub, item, invoice, version) do
    case subscription_row(account_id, sub["id"]) do
      {:ok, _} ->
        {:ok, nil}

      {:error, :not_found} ->
        pending = account.pending || %{}
        expected = pending["request"] || %{}
        key = pending["key"]

        if is_binary(key) and get_in(sub, ["metadata", "subscription_checkout_key"]) == key and
             pending["plan"] == expected["provider_price_id"] and
             expected["package_code"] == @package and
             expected["package_version"] == version and
             expected["provider_price_id"] == object_id(item["price"]) and
             expected["customer_id"] == object_id(sub["customer"]) and
             expected["quantity"] == invoice.quantity and item["quantity"] == invoice.quantity do
          {:ok, key}
        else
          {:error, :team_seat_checkout_mismatch}
        end
    end
  end

  defp record_allocation(local, cycle, invoice, increment) do
    query(
      """
      UPDATE billing_subscription_cycles
      SET source_metadata = jsonb_set(
        source_metadata, '{team_seat_invoice_quantities}',
        COALESCE(source_metadata->'team_seat_invoice_quantities', '{}'::jsonb) ||
          jsonb_build_object($2::text, $3::bigint)
      )
      WHERE id = $1 AND NOT (COALESCE(source_metadata->'payment_sources', '{}'::jsonb) ? $2)
      """,
      [cycle.id, invoice.id, increment]
    )

    with {:ok, package} <-
           PackageCatalog.get_package_version(%{
             package_code: @package,
             version: local.package_version
           }),
         {:ok, _} <-
           PaidCycles.record_invoice(
             local,
             package,
             invoice.id,
             Map.put(invoice.payment, :cycle_ids, [cycle.id]),
             invoice.payment.paid_at
           ) do
      :ok
    end
  end

  defp cycle_by_invoice_period(subscription_id, ends) do
    case query(
           """
           SELECT id, source_metadata FROM billing_subscription_cycles
           WHERE subscription_id = $1 AND period_end = $2 AND status <> 'replaced'
           FOR UPDATE
           """,
           [subscription_id, ends]
         ) do
      [[id, metadata]] -> {:ok, %{id: id, metadata: metadata}}
      _ -> {:error, :not_found}
    end
  end

  defp recorded?(cycle, id), do: Map.has_key?(cycle.metadata["payment_sources"] || %{}, id)

  defp net_proration(invoice) do
    invoice |> invoice_lines() |> Enum.filter(&proration?/1) |> Enum.sum_by(& &1["amount"])
  end

  defp mirror(account_id, sub, item, event_id, invoice) do
    case subscription_row(account_id, sub["id"]) do
      {:ok, local} ->
        actual = item["quantity"]
        operation = local.metadata["change_operation"]

        metadata =
          Map.merge(local.metadata, %{
            "quantity" => actual,
            "cancel_at_period_end" => sub["cancel_at_period_end"] == true
          })

        metadata =
          cond do
            abandoned_baseline_renewed?(operation, sub, item, invoice) ->
              reason =
                if operation["phase"] == "restoring",
                  do: String.to_existing_atom(operation["failure"]),
                  else: :team_seat_period_changed

              {completed, _} = archive_renewal(metadata, operation, invoice, {:failed, reason})
              completed

            operation_settled?(operation, item, sub) ->
              {completed, _} = archive_operation(metadata, operation, actual, nil)
              completed

            true ->
              metadata
          end

        save_subscription_metadata(local.id, metadata)

        Subscriptions.set_provider_subscription_status(%{
          source_id: sub["id"],
          source_event_id: event_id,
          status: sub["status"]
        })

      {:error, :not_found} ->
        {:ok, %{ignored: true, reason: :team_seat_first_invoice_pending}}
    end
  end

  defp abandoned_baseline_renewed?(%{"phase" => phase} = op, sub, item, invoice)
       when phase in ["baselining", "baselined", "restoring"] and is_map(invoice) do
    starts = item["current_period_start"] || sub["current_period_start"]

    is_integer(starts) and starts >= op["period_end"] and is_nil(sub["pending_update"]) and
      renewal_matches?(invoice, sub, item, starts, item_period_end(sub, item))
  end

  defp abandoned_baseline_renewed?(_, _, _, _), do: false

  defp operation_settled?(
         %{"target_quantity" => actual} = op,
         %{"quantity" => actual} = item,
         sub
       ) do
    is_nil(sub["pending_update"]) and
      ((op["phase"] == "updating" and item_period_end(sub, item) == op["period_end"]) or
         (op["phase"] == "payment_pending" and billed_operation_recorded?(op)))
  end

  defp operation_settled?(_, _, _), do: false

  defp billed_operation_recorded?(op) do
    [[recorded?]] =
      query(
        """
        SELECT EXISTS (
          SELECT 1 FROM billing_subscription_cycles
          WHERE id = $1 AND source_metadata->'payment_sources' ? $2
        )
        """,
        [op["cycle_id"], op["invoice_id"]]
      )

    recorded?
  end

  defp subscription_revision(source_id) do
    query(
      """
      SELECT id, updated_at, source_metadata FROM billing_subscriptions
      WHERE source_type = 'stripe_subscription' AND source_id = $1
        AND package_code = $2 AND package_version = ANY($3)
      """,
      [source_id, @package, @versions]
    )
  end

  defp check_revision(id, expected) do
    if subscription_revision(id) == expected,
      do: :ok,
      else: {:error, :team_seat_subscription_changed}
  end

  defp subscription_row(account_id, source_id) do
    case query(
           """
           SELECT id, billing_account_id, source_metadata, package_version FROM billing_subscriptions
           WHERE billing_account_id = $1 AND source_id = $2 AND source_type = 'stripe_subscription'
             AND package_code = $3 AND package_version = ANY($4)
           FOR UPDATE
           """,
           [account_id, source_id, @package, @versions]
         ) do
      [[id, account, metadata, version]] ->
        {:ok,
         %{id: id, billing_account_id: account, metadata: metadata, package_version: version}}

      [] ->
        {:error, :not_found}
    end
  end

  defp validate_owner(sub, account, account_id) do
    with %{
           "surface" => "bridge",
           "billing_account_id" => ^account_id,
           "product_owner_type" => "organization",
           "product_owner_id" => org
         }
         when org == account.org <- sub["metadata"],
         {:ok, customer} <-
           BillingCommerce.get_active_provider_customer(%{
             billing_account_id: account_id,
             provider: "stripe"
           }),
         true <- customer.provider_customer_id == object_id(sub["customer"]) do
      :ok
    else
      _ -> {:error, :team_seat_subscription_owner_mismatch}
    end
  end

  defp billing_action(account_id, fun) do
    repo().transaction(fn ->
      result =
        case query(
               """
               SELECT product_owner_id, subscription_checkout FROM billing_accounts
               WHERE id = $1 AND surface = 'bridge' AND teams_self_serve AND NOT teams_subscription_required
               FOR UPDATE
               """,
               [account_id]
             ) do
          [[org, pending]] -> fun.(%{org: org, pending: pending})
          [] -> {:error, :teams_managed_account}
        end

      case result do
        {:ok, value} -> value
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end

  defp save_subscription_metadata(id, metadata) do
    query("UPDATE billing_subscriptions SET source_metadata = $2 WHERE id = $1", [id, metadata])
  end

  defp item_period_end(sub, item), do: item["current_period_end"] || sub["current_period_end"]

  defp object_id(%{"id" => id}), do: id
  defp object_id(id), do: id

  defp query(sql, args), do: SQL.query!(repo(), sql, args, timeout: 1_000).rows
  defp repo, do: SystemsRuntime.fetch_env!(:billing_commerce, :repo)
end
