defmodule BillingStripe.SubscriptionCheckoutTest do
  use SystemsClock.Case, async: false
  require SystemsClock

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BillingStripe", "Elixir.BillingCore"]

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)

    attrs = %{
      billing_account_id: "ba_checkout_test",
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: "workspace_checkout_test",
      provider_price_id: "price_one"
    }

    :ok = BillingCore.Accounts.ensure_account(attrs)
    %{attrs: attrs}
  end

  test "unknown creation retries the fixed request and holds other plans", %{attrs: attrs} do
    owner = SystemsRuntime.Proc.self()

    timeout = fn request ->
      SystemsRuntime.Proc.send(owner, {:request, request})
      {:error, :timeout}
    end

    unused = fn _ -> flunk("no session was created") end

    assert {:error, :timeout} =
             BillingCommerce.SubscriptionCheckout.create(attrs, timeout, unused)

    settle_receive({:request, first})

    assert {:error, :subscription_checkout_pending} =
             BillingCommerce.SubscriptionCheckout.create(
               %{attrs | provider_price_id: "price_two"},
               timeout,
               unused
             )

    assert {:error, :timeout} =
             BillingCommerce.SubscriptionCheckout.create(attrs, timeout, unused)

    settle_receive({:request, second})
    assert first == second
    assert first["expires_at"] > DateTime.to_unix(SystemsClock.utc_now())
  end

  test "an unknown creation remains exclusive until five minutes after expiry",
       %{attrs: attrs} do
    timeout = fn _ -> {:error, :timeout} end
    unused = fn _ -> flunk("no session was recorded") end
    newer = %{attrs | provider_price_id: "price_new"}

    create = fn request ->
      assert request["provider_price_id"] == "price_new"
      {:ok, %{"id" => "cs_new", "status" => "open"}}
    end

    assert {:error, :timeout} =
             BillingCommerce.SubscriptionCheckout.create(attrs, timeout, unused)

    assert {:error, :subscription_checkout_pending} =
             BillingCommerce.SubscriptionCheckout.create(newer, create, unused)

    set_creation_expiry(attrs.billing_account_id, DateTime.to_unix(SystemsClock.utc_now()) - 120)

    assert {:error, :subscription_checkout_pending} =
             BillingCommerce.SubscriptionCheckout.create(newer, create, unused)

    set_creation_expiry(attrs.billing_account_id, DateTime.to_unix(SystemsClock.utc_now()) - 300)

    assert {:ok, %{"id" => "cs_new"}} =
             BillingCommerce.SubscriptionCheckout.create(newer, create, unused)
  end

  test "subscription retries preserve the first tax and billing mode settings", %{
    attrs: attrs
  } do
    start_checkout_recorder()
    SystemsRuntime.Test.put_env(:billing_stripe, :stripe_api, __MODULE__.TimeoutCheckout)

    personal =
      checkout_attrs(attrs, %{
        mode: "subscription",
        package_code: "comma_personal",
        package_version: "2026-12-monthly",
        tax_behavior: "exclusive"
      })

    SystemsRuntime.Test.put_env(:billing_stripe, :automatic_tax, false)
    assert {:error, :timeout} = BillingStripe.create_checkout_session(personal)

    SystemsRuntime.Test.put_env(:billing_stripe, :automatic_tax, true)
    assert {:error, :timeout} = BillingStripe.create_checkout_session(personal)

    [first, retry] = checkout_requests()
    assert first == retry
    {untaxed, _opts} = first
    assert_no_tax(untaxed)
    refute Map.has_key?(untaxed.subscription_data, :billing_mode)

    enabled =
      Map.merge(personal, %{
        billing_account_id: "ba_tax_enabled",
        product_owner_id: "wsp_tax_enabled",
        billing_mode: "classic"
      })

    :ok = BillingCore.Accounts.ensure_account(enabled)
    assert {:error, :timeout} = BillingStripe.create_checkout_session(enabled)

    SystemsRuntime.Test.put_env(:billing_stripe, :automatic_tax, false)

    assert {:error, :timeout} =
             BillingStripe.create_checkout_session(%{enabled | billing_mode: "flexible"})

    [_, _, first_enabled, retry_enabled] = checkout_requests()
    assert first_enabled == retry_enabled
    {taxed, _opts} = first_enabled
    assert taxed.mode == :subscription
    assert taxed.subscription_data.billing_mode == %{type: "classic"}
    assert taxed.automatic_tax == %{enabled: true}
    assert taxed.billing_address_collection == "required"
    assert taxed.customer_update == %{address: "auto"}
    assert taxed.line_items == [%{price: "price_one", quantity: 1}]
  end

  test "automatic tax leaves CFT renewals, prepaid credits and card setup unchanged", %{
    attrs: attrs
  } do
    start_checkout_recorder()
    SystemsRuntime.Test.put_env(:billing_stripe, :stripe_api, __MODULE__.TimeoutCheckout)

    org =
      checkout_attrs(attrs, %{
        billing_account_id: "ba_tax_cft",
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: "org_tax_cft"
      })

    :ok = BillingCore.Accounts.ensure_account(org)

    renewal =
      Map.merge(org, %{
        mode: "subscription",
        quantity: 100,
        package_code: "bridge_for_teams_seat",
        package_version: "2026-11-quarterly"
      })

    topup =
      org
      |> Map.delete(:provider_price_id)
      |> Map.merge(%{
        mode: "payment",
        idempotency_key: "cft-topup",
        amount_cents: 500,
        product_name: "Organization prepaid credits"
      })

    setup =
      org
      |> Map.delete(:provider_price_id)
      |> Map.merge(%{mode: "setup", idempotency_key: "cft-setup"})

    for enabled <- [true, false] do
      SystemsRuntime.Test.put_env(:billing_stripe, :automatic_tax, enabled)

      for request <- [renewal, topup, setup] do
        assert {:error, :timeout} = BillingStripe.create_checkout_session(request)
      end
    end

    [renewal_req, topup_req, setup_req | retries] = checkout_requests()
    assert [renewal_req, topup_req, setup_req] == retries

    assert {%{mode: :subscription, line_items: [%{price: "price_one", quantity: 100}]}, _} =
             renewal_req

    assert {%{mode: :payment, line_items: [%{price_data: %{unit_amount: 500}}]}, _} = topup_req
    assert {%{mode: :setup}, _} = setup_req

    for {params, _} <- [renewal_req, topup_req, setup_req], do: assert_no_tax(params)
  end

  test "completed session holds until subscription is recorded and confirmed expiry allows a new plan",
       %{attrs: attrs} do
    create = fn _ ->
      {:ok, %{"id" => "cs_one", "url" => "https://checkout.test/one", "status" => "open"}}
    end

    assert {:ok, %{"id" => "cs_one"}} =
             BillingCommerce.SubscriptionCheckout.create(attrs, create, fn _ ->
               flunk("unused")
             end)

    complete = fn _ -> {:ok, %{"id" => "cs_one", "status" => "complete"}} end

    assert {:error, :subscription_checkout_pending} =
             BillingCommerce.SubscriptionCheckout.create(
               %{attrs | provider_price_id: "price_two"},
               create,
               complete
             )

    assert {:ok, %{"status" => "complete"}} =
             BillingCommerce.SubscriptionCheckout.create(attrs, create, complete)

    expired = fn _ -> {:ok, %{"id" => "cs_one", "status" => "expired"}} end

    assert {:error, :subscription_checkout_expired} =
             BillingCommerce.SubscriptionCheckout.create(attrs, create, expired)

    assert {:ok, _} =
             BillingCommerce.SubscriptionCheckout.create(
               %{attrs | provider_price_id: "price_two"},
               create,
               expired
             )
  end

  test "two concurrent plans cannot reserve two subscription Sessions", %{attrs: attrs} do
    account = "ba_checkout_concurrent_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    attrs = %{attrs | billing_account_id: account, product_owner_id: account}
    repo = BillingCore.Repo

    Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
      :ok = BillingCore.Accounts.ensure_account(attrs)
    end)

    owner = SystemsRuntime.Proc.self()

    try do
      first =
        SystemsRuntime.Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
            BillingCommerce.SubscriptionCheckout.create(
              attrs,
              fn request ->
                SystemsRuntime.Proc.send(owner, {:creating, request})

                SystemsClock.vreceive do
                  :continue -> {:ok, %{"id" => "cs_concurrent", "status" => "open"}}
                after
                  5_000 -> {:error, :timeout}
                end
              end,
              fn _ -> flunk("unused") end
            )
          end)
        end)

      settle_receive({:creating, request})

      second =
        SystemsRuntime.Task.async(fn ->
          Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
            BillingCommerce.SubscriptionCheckout.create(
              %{attrs | provider_price_id: "price_two"},
              fn _ -> flunk("second plan reached Stripe") end,
              fn _ -> flunk("unused") end
            )
          end)
        end)

      assert {:error, :subscription_checkout_pending} = settled_await(second)
      SystemsRuntime.Proc.send(first.pid, :continue)
      assert {:ok, %{"id" => "cs_concurrent"}} = settled_await(first)
      assert is_binary(request["idempotency_key"])
    after
      Ecto.Adapters.SQL.Sandbox.unboxed_run(repo, fn ->
        Ecto.Adapters.SQL.query!(
          repo,
          "DELETE FROM credit_balances WHERE billing_account_id = $1",
          [account]
        )

        Ecto.Adapters.SQL.query!(repo, "DELETE FROM billing_accounts WHERE id = $1", [account])
      end)
    end
  end

  defp set_creation_expiry(account, expires_at) do
    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_accounts SET subscription_checkout = jsonb_set(subscription_checkout, '{request,expires_at}', to_jsonb($2::bigint)) WHERE id = $1",
      [account, expires_at]
    )
  end

  defp checkout_attrs(attrs, extra) do
    attrs
    |> Map.merge(%{
      customer_id: "cus_tax",
      success_url: "https://checkout.test/success",
      cancel_url: "https://checkout.test/cancel",
      idempotency_key: "tax-test"
    })
    |> Map.merge(extra)
  end

  defp start_checkout_recorder do
    start_supervised!(%{
      id: BillingStripe.TestAPI.Recorder,
      start: {Agent, :start_link, [fn -> [] end, [name: BillingStripe.TestAPI.Recorder]]}
    })
  end

  defp checkout_requests do
    BillingStripe.TestAPI.Recorder
    |> Agent.get(&Enum.reverse/1)
    |> Enum.map(fn {:checkout, params, opts} -> {params, opts} end)
  end

  defp assert_no_tax(params) do
    refute Map.has_key?(params, :automatic_tax)
    refute Map.has_key?(params, :billing_address_collection)
    refute Map.has_key?(params, :customer_update)
  end

  defmodule TimeoutCheckout do
    @moduledoc false

    def create_checkout_session(params, opts) do
      {:ok, _} = BillingStripe.TestAPI.create_checkout_session(params, opts)
      {:error, :timeout}
    end
  end
end
