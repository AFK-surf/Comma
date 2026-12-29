defmodule BridgeForTeams.OrgTopup do
  @moduledoc "CFT prepaid credit purchases, saved cards, and auto top-up settings."

  require Logger

  alias BillingCommerce.TeamWorkspacePool
  alias BillingCore.{TeamsAccess, TeamWorkspacePools}
  alias BillingStripe.Payments
  alias BridgeForTeams.{Observability, OrgAutoTopupWorker, Orgs}
  alias Ecto.Adapters.SQL

  @credits_per_cent 10_000
  @checkout_events ~w(checkout.session.completed checkout.session.async_payment_succeeded)
  @auto_events ~w(payment_intent.succeeded payment_intent.payment_failed)

  def create_topup_checkout(org, params, base_url) do
    cents = params["amount_cents"]
    save_card = Map.get(params, "save_card", false)

    with :ok <- require_topup_available(org),
         true <- valid_cents?(cents) and is_boolean(save_card),
         {:ok, customer} <- ensure_customer(org) do
      return_url = billing_return_url(org, base_url)

      BillingStripe.create_checkout_session(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id,
        customer_id: customer.provider_customer_id,
        mode: "payment",
        amount_cents: cents,
        product_name: "Organization prepaid credits",
        metadata:
          Map.put(
            metadata(org, "org_prepaid_topup"),
            "credits",
            to_string(cents * @credits_per_cent)
          ),
        payment_method_types: if(save_card, do: ["card"]),
        setup_future_usage: if(save_card, do: "off_session"),
        success_url: return_url <> "?topup=success",
        cancel_url: return_url <> "?topup=cancel",
        idempotency_key: "teams:topup:checkout:" <> SystemsRuntime.Proc.uuid()
      })
    else
      false -> {:error, :invalid_topup_amount}
      error -> error
    end
  end

  def create_setup_checkout(org, base_url) do
    with :ok <- require_topup_available(org),
         {:ok, customer} <- ensure_customer(org) do
      return_url = billing_return_url(org, base_url)

      BillingStripe.create_checkout_session(%{
        billing_account_id: org.billing_account_id,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org.id,
        customer_id: customer.provider_customer_id,
        mode: "setup",
        payment_method_types: ["card"],
        metadata: metadata(org, "org_card_setup"),
        success_url: return_url <> "?card=success",
        cancel_url: return_url <> "?card=cancel",
        idempotency_key: "teams:card:checkout:" <> SystemsRuntime.Proc.uuid()
      })
    end
  end

  defp require_topup_available(org) do
    case TeamsAccess.self_serve_seat_price_synced?(org.billing_account_id) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, :teams_self_serve_account}
      error -> error
    end
  end

  defp billing_return_url(org, base_url),
    do: base_url <> "/orgs/" <> URI.encode(org.slug) <> "/settings/billing"

  def create_setup_intent(org) do
    with :ok <- require_topup_available(org),
         {:ok, customer} <- ensure_customer(org),
         {:ok, %{"client_secret" => secret}} <-
           stripe(:create_setup_intent, [
             %{
               customer: customer.provider_customer_id,
               usage: "off_session",
               payment_method_types: ["card"],
               metadata: metadata(org, "org_card_setup")
             }
           ]) do
      {:ok, %{client_secret: secret}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_setup_intent}
    end
  end

  def get_billing_overview(org) do
    now = SystemsClock.utc_now()
    pool_id = TeamWorkspacePools.pool_billing_account_id(org.id)

    [[expiring, prepaid]] =
      SQL.query!(
        repo(),
        """
        SELECT COALESCE(SUM(GREATEST(remaining_credits, 0)) FILTER (WHERE expires_at IS NOT NULL), 0)::bigint,
               COALESCE(SUM(GREATEST(remaining_credits, 0)) FILTER (WHERE expires_at IS NULL), 0)::bigint
        FROM credit_grants
        WHERE billing_account_id = $1 AND status = 'active' AND valid_from <= $2
          AND (expires_at IS NULL OR expires_at > $2)
        """,
        [pool_id, now]
      ).rows

    config = settings(org.id)

    {:ok,
     %{
       topup_available: require_topup_available(org) == :ok,
       remaining_credits: expiring + prepaid,
       expiring_credits: expiring,
       prepaid_credits: prepaid,
       payment_method: %{
         has_payment_method: is_binary(config.payment_method),
         brand: config.brand,
         last4: config.last4
       },
       auto_topup: public_settings(config),
       recent_auto_topups: OrgAutoTopupWorker.recent(org.id)
     }}
  end

  @doc """
  Saves the auto top-up settings. When the saved settings are enabled, checks
  the pool once after commit: a pool already below its threshold is charged now,
  not at the next debit. Returns the settings after that check and the job it
  started (`triggered_topup`, or `nil`).
  """
  def update_auto_topup(org, params, actor_user) do
    repo = repo()

    with {:ok, _} <- TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id, repo: repo),
         {:ok, {updated, audit_id}} <- save_auto_topup(repo, org, params, actor_user) do
      {:ok, after_save(org, updated, audit_id)}
    end
  end

  defp after_save(org, %{enabled: true}, audit_id) do
    job = start_auto_topup(org.id, audit_id)
    org.id |> settings() |> public_settings() |> Map.put(:triggered_topup, job)
  end

  defp after_save(_org, updated, _audit_id), do: Map.put(updated, :triggered_topup, nil)

  defp start_auto_topup(org_id, audit_id) do
    OrgAutoTopupWorker.run_after_settings(org_id, audit_id)
  rescue
    _ ->
      Logger.warning("Organization auto top-up could not start after settings")
      nil
  catch
    _, _ ->
      Logger.warning("Organization auto top-up could not start after settings")
      nil
  end

  defp save_auto_topup(repo, org, params, actor_user) do
    repo.transaction(fn ->
      current = settings(org.id, " FOR UPDATE")
      enabled = Map.get(params, "enabled", current.enabled)
      threshold = Map.get(params, "threshold_credits", current.threshold_credits)
      amount = Map.get(params, "amount_credits", current.amount_credits)
      cap = Map.get(params, "monthly_cap_credits", current.monthly_cap_credits)

      with :ok <- if(enabled, do: require_topup_available(org), else: :ok),
           :ok <- validate_settings(current, enabled, threshold, amount, cap),
           clear_pause = params["enabled"] == true,
           :ok <- store_settings(org.id, enabled, threshold, amount, cap, clear_pause),
           updated = public_settings(settings(org.id)),
           {:ok, audit} <-
             Observability.record_audit(%{
               org_id: org.id,
               actor_user_id: actor_user.id,
               actor_label: actor_user.id,
               action: "billing_auto_topup.updated",
               resource_type: "billing_auto_topup",
               resource_id: org.id,
               result: "ok",
               metadata: updated
             }) do
        {updated, to_string(audit.id)}
      else
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end

  defp validate_settings(current, enabled, threshold, amount, cap) do
    max_credits = limit(:max_config_credits, 50_000_000_000)

    cond do
      not is_boolean(enabled) ->
        {:error, :invalid_auto_topup}

      not is_nil(threshold) and not (is_integer(threshold) and threshold in 0..max_credits) ->
        {:error, :invalid_auto_topup}

      not is_nil(amount) and not valid_amount?(amount) ->
        {:error, :invalid_auto_topup}

      not is_nil(cap) and not (is_integer(cap) and cap in 1..max_credits) ->
        {:error, :invalid_auto_topup}

      is_integer(amount) and is_integer(cap) and amount > cap ->
        {:error, :invalid_auto_topup}

      enabled and not is_binary(current.payment_method) ->
        {:error, :payment_method_required}

      enabled and Enum.any?([threshold, amount, cap], &is_nil/1) ->
        {:error, :invalid_auto_topup}

      true ->
        :ok
    end
  end

  defp valid_amount?(credits),
    do:
      is_integer(credits) and rem(credits, @credits_per_cent) == 0 and
        valid_cents?(div(credits, @credits_per_cent))

  defp valid_cents?(cents),
    do:
      is_integer(cents) and cents > 0 and cents >= limit(:min_cents, 500) and
        cents <= limit(:max_cents, 5_000_000)

  defp limit(key, default) do
    :bridge_for_teams_core
    |> SystemsRuntime.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end

  defp store_settings(org_id, enabled, threshold, amount, cap, clear_pause) do
    SQL.query!(
      repo(),
      """
      UPDATE team_workspace_pools
      SET auto_topup_enabled = $2, auto_topup_threshold_credits = $3,
          auto_topup_amount_credits = $4, auto_topup_monthly_cap_credits = $5,
          auto_topup_paused_reason = CASE WHEN $6 THEN NULL ELSE auto_topup_paused_reason END,
          auto_topup_paused_at = CASE WHEN $6 THEN NULL ELSE auto_topup_paused_at END,
          updated_at = $7
      WHERE org_id = $1
      """,
      [org_id, enabled, threshold, amount, cap, clear_pause, SystemsClock.utc_now()]
    )

    :ok
  end

  defp settings(org_id, lock \\ "") do
    row =
      SQL.query!(
        repo(),
        """
        SELECT auto_topup_enabled, auto_topup_threshold_credits, auto_topup_amount_credits,
               auto_topup_monthly_cap_credits, auto_topup_paused_reason, auto_topup_paused_at,
               stripe_default_payment_method_id, stripe_payment_method_brand, stripe_payment_method_last4
        FROM team_workspace_pools WHERE org_id = $1
        """ <> lock,
        [org_id]
      ).rows

    [enabled, threshold, amount, cap, reason, paused_at, method, brand, last4] =
      List.first(row, [false, nil, nil, nil, nil, nil, nil, nil, nil])

    %{
      enabled: enabled,
      threshold_credits: threshold,
      amount_credits: amount,
      monthly_cap_credits: cap,
      paused_reason: reason,
      paused_at: paused_at,
      payment_method: method,
      brand: brand,
      last4: last4
    }
  end

  defp public_settings(settings), do: Map.drop(settings, [:payment_method, :brand, :last4])

  @doc "Prepares Stripe reads before the webhook journal transaction."
  def prepare(%{
        "type" => "checkout.session.completed",
        "data" => %{"object" => %{"mode" => "setup"}}
      }),
      do: {:ok, fn -> {:ok, %{ignored: true}} end}

  def prepare(%{"id" => event_id, "type" => type, "data" => %{"object" => object}} = event) do
    case {type, get_in(object, ["metadata", "kind"])} do
      {type, "org_prepaid_topup"} when type in @checkout_events ->
        prepare_checkout(event, object)

      {"setup_intent.succeeded", "org_card_setup"} ->
        prepare_setup(event, object)

      {"customer.updated", _} ->
        prepare_portal_update(event, object)

      {type, "personal_auto_topup"} when type in @auto_events ->
        OrgAutoTopupWorker.prepare_personal_event(type, object, event_id)

      {type, "org_auto_topup"} when type in @auto_events ->
        with {:ok, org} <- webhook_org(event, object) do
          OrgAutoTopupWorker.prepare_event(org, type, object, event_id)
        end

      _ ->
        :unhandled
    end
  end

  defp prepare_checkout(_event, %{"payment_status" => status}) when status != "paid",
    do: {:ok, fn -> {:ok, %{ignored: true, reason: :payment_not_complete}} end}

  defp prepare_checkout(
         event,
         %{"mode" => "payment", "payment_status" => "paid", "currency" => "usd"} = session
       ) do
    with {:ok, org} <- webhook_org(event, session),
         pi when is_binary(pi) <- stripe_id(session["payment_intent"]),
         {:ok, %{amount: amount, currency: "usd"} = payment} <- Payments.intent(pi),
         true <- amount == session["amount_total"],
         {:ok, credits} <- captured_credits(session["metadata"], amount),
         true <- stripe_id(session["customer"]) == payment.customer_id,
         {:ok, card} <- checkout_card(org, payment, event) do
      {:ok,
       fn ->
         with {:ok, result} <- issue(org, "manual", pi, credits, payment, event["id"]),
              :ok <- store_card(org, card) do
           {:ok, result}
         end
       end}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_org_topup_payment}
    end
  end

  defp prepare_checkout(_event, _session), do: {:error, :invalid_org_topup_payment}

  defp prepare_setup(event, %{"status" => "succeeded", "usage" => "off_session"} = intent) do
    with {:ok, org} <- webhook_org(event, intent),
         {:ok, card} <-
           prepare_card(
             org,
             stripe_id(intent["customer"]),
             stripe_id(intent["payment_method"]),
             event
           ) do
      {:ok, fn -> with :ok <- store_card(org, card), do: {:ok, %{payment_method_saved: true}} end}
    end
  end

  defp prepare_setup(_event, _intent), do: {:error, :invalid_setup_intent}

  defp checkout_card(org, %{setup_future_usage: "off_session"} = payment, event),
    do: prepare_card(org, payment.customer_id, payment.payment_method_id, event)

  defp checkout_card(_org, _payment, _event), do: {:ok, nil}

  defp prepare_portal_update(
         %{
           "id" => event_id,
           "created" => at,
           "data" => %{
             "previous_attributes" => %{"invoice_settings" => %{"default_payment_method" => _}}
           }
         } = event,
         %{"id" => customer}
       ) do
    with {:ok, org_id} <- saved_card_org(customer),
         {:ok, :bridge} <- BillingStripe.Ownership.resolve(event),
         true <- newer_card_event?(org_id, at, event_id),
         {:ok, card} <- current_default_card(customer) do
      {:ok,
       fn ->
         :ok = store_card(%{id: org_id}, Map.merge(card, %{at: at, event_id: event_id}))
         {:ok, %{card_updated: true}}
       end}
    else
      {:error, _} = error -> error
      _ -> {:ok, fn -> {:ok, %{ignored: true}} end}
    end
  end

  defp prepare_portal_update(_event, _object), do: {:ok, fn -> {:ok, %{ignored: true}} end}

  defp saved_card_org(customer) do
    case SQL.query!(
           repo(),
           """
           SELECT p.org_id
           FROM billing_provider_customers c
           JOIN team_workspace_pools p ON p.org_billing_account_id = c.billing_account_id
           WHERE c.surface = 'bridge' AND c.provider = 'stripe' AND c.provider_context = 'default'
             AND c.provider_customer_id = $1 AND c.status = 'active'
             AND p.stripe_payment_method_event_at IS NOT NULL
           LIMIT 1
           """,
           [customer]
         ).rows do
      [[org_id]] -> {:ok, org_id}
      [] -> :not_found
    end
  end

  @doc false
  def current_default_card(customer) do
    with {:ok, response} <-
           stripe(:retrieve_customer, [
             customer,
             %{expand: ["invoice_settings.default_payment_method"]}
           ]) do
      case get_in(response, ["invoice_settings", "default_payment_method"]) do
        %{
          "id" => id,
          "type" => "card",
          "customer" => ^customer,
          "card" => %{"brand" => brand, "last4" => last4}
        } ->
          {:ok, %{method: id, brand: brand, last4: last4}}

        _ ->
          {:ok, %{method: nil, brand: nil, last4: nil}}
      end
    end
  end

  defp prepare_card(org, customer, method, %{"id" => event_id, "created" => at})
       when is_binary(customer) and is_binary(method) and is_integer(at) do
    with {:ok, _} <- TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id, repo: repo()) do
      if newer_card_event?(org.id, at, event_id) do
        with {:ok,
              %{
                "type" => "card",
                "customer" => ^customer,
                "card" => %{"brand" => brand, "last4" => last4}
              }} <-
               stripe(:retrieve_payment_method, [method, %{}]),
             {:ok, _} <-
               stripe(
                 :update_customer,
                 [customer, %{invoice_settings: %{default_payment_method: method}}],
                 idempotency_key: "teams:card:#{event_id}"
               ) do
          {:ok, %{method: method, brand: brand, last4: last4, at: at, event_id: event_id}}
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_payment_method}
        end
      else
        {:ok, nil}
      end
    end
  end

  defp prepare_card(_org, _customer, _method, _event), do: {:error, :invalid_payment_method}

  defp newer_card_event?(org_id, at, event_id) do
    [[current, current_id]] =
      SQL.query!(
        repo(),
        "SELECT stripe_payment_method_event_at, stripe_payment_method_event_id FROM team_workspace_pools WHERE org_id = $1",
        [org_id]
      ).rows

    is_nil(current) or {at, event_id} > {current, current_id}
  end

  defp store_card(_org, nil), do: :ok

  defp store_card(org, card) do
    SQL.query!(
      repo(),
      """
      UPDATE team_workspace_pools
      SET stripe_default_payment_method_id = $2::text, stripe_payment_method_brand = $3,
          stripe_payment_method_last4 = $4, stripe_payment_method_event_at = $5,
          stripe_payment_method_event_id = $6, updated_at = $7,
          auto_topup_paused_reason = CASE WHEN $2 IS NULL AND auto_topup_enabled
            THEN 'payment_method_removed' ELSE auto_topup_paused_reason END,
          auto_topup_paused_at = CASE WHEN $2 IS NULL AND auto_topup_enabled
            THEN $7 ELSE auto_topup_paused_at END,
          auto_topup_enabled = auto_topup_enabled AND $2 IS NOT NULL
      WHERE org_id = $1 AND (stripe_payment_method_event_at IS NULL OR
        (stripe_payment_method_event_at, stripe_payment_method_event_id) < ($5, $6))
      """,
      [
        org.id,
        card.method,
        card.brand,
        card.last4,
        card.at,
        card.event_id,
        SystemsClock.utc_now()
      ]
    )

    :ok
  end

  defp webhook_org(event, object) do
    metadata = object["metadata"]
    customer = stripe_id(object["customer"])

    with {:ok, :bridge} <- BillingStripe.Ownership.resolve(event),
         {:ok, org} <- Orgs.get_org(metadata["org_id"]),
         true <- org.billing_account_id == metadata["billing_account_id"],
         {:ok, %{provider_customer_id: ^customer}} when is_binary(customer) <-
           BillingCommerce.get_active_provider_customer(%{
             billing_account_id: org.billing_account_id,
             provider: "stripe"
           }) do
      {:ok, org}
    else
      _ -> {:error, :org_topup_owner_mismatch}
    end
  end

  @doc false
  def issue(org, kind, pi, credits, payment, event_id) do
    with {:ok, grant} <-
           TeamWorkspacePool.issue_prepaid_topup_grant(%{
             org_id: org.id,
             credits: credits,
             idempotency_key: "stripe:" <> pi,
             source_id: pi,
             source_event_id: event_id,
             metadata: %{"stripe_payment_intent_id" => pi, "topup_kind" => kind}
           }),
         :ok <-
           if(grant.idempotent, do: :ok, else: Payments.compensate_initial(payment, event_id)) do
      {:ok, grant}
    end
  end

  defp captured_credits(%{"credits" => credits}, amount)
       when is_binary(credits) and is_integer(amount) and amount > 0 do
    case Integer.parse(credits) do
      {value, ""} when value == amount * @credits_per_cent -> {:ok, value}
      _ -> {:error, :org_topup_amount_mismatch}
    end
  end

  defp captured_credits(_, _), do: {:error, :org_topup_amount_mismatch}

  @doc false
  def metadata(org, kind),
    do: %{
      "surface" => "bridge",
      "kind" => kind,
      "org_id" => org.id,
      "billing_account_id" => org.billing_account_id
    }

  @doc false
  def stripe(action, args, opts \\ []) do
    api = SystemsRuntime.get_env(:billing_stripe, :stripe_api, BillingStripe.StripityAPI)
    key = SystemsRuntime.get_env(:billing_stripe, :secret_key)

    if is_binary(key) and key != "" and Code.ensure_loaded?(api) and
         function_exported?(api, action, length(args) + 1) do
      apply(api, action, args ++ [[api_key: key, response_as: :map] ++ opts])
    else
      {:error, :stripe_not_configured}
    end
  end

  defp ensure_customer(org) do
    BillingStripe.ensure_customer(%{
      billing_account_id: org.billing_account_id,
      surface: "bridge",
      product_owner_type: "organization",
      product_owner_id: org.id,
      display_name: org.name,
      actor_type: "org_topup",
      actor_id: org.id
    })
  end

  defp stripe_id(%{"id" => id}), do: id
  defp stripe_id(id) when is_binary(id), do: id
  defp stripe_id(_), do: nil

  defp repo, do: SystemsRuntime.fetch_env!(:billing_commerce, :repo)
end
