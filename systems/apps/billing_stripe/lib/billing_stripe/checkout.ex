defmodule BillingStripe.Checkout do
  @moduledoc "Stripe checkout session command."

  @spec create_session(map()) :: {:ok, map()} | {:error, term()}
  def create_session(attrs) when is_map(attrs) do
    BillingStripe.Telemetry.observe(
      :stripe_checkout,
      BillingStripe.Telemetry.surface(attrs),
      fn ->
        # Keep the first reservation's tax choice on replays of the same Stripe request.
        automatic_tax? =
          SystemsRuntime.get_env(:billing_stripe, :automatic_tax, false) == true and
            (attrs[:tax_behavior] || attrs["tax_behavior"]) == "exclusive"

        attrs = attrs |> Map.delete("automatic_tax") |> Map.put(:automatic_tax, automatic_tax?)

        if (attrs[:mode] || attrs["mode"] || "subscription") == "subscription" do
          BillingCommerce.SubscriptionCheckout.create(
            attrs,
            &do_create_session/1,
            &retrieve_session/1
          )
        else
          do_create_session(attrs)
        end
      end
    )
  end

  defp do_create_session(attrs) do
    with {:ok, config} <- config(),
         {:ok, mode} <- checkout_mode(attrs),
         {:ok, line_item} <- line_item(attrs, mode) do
      idempotency_key = required(attrs, :idempotency_key)
      metadata = metadata(attrs, mode)

      params =
        %{
          mode: stripe_mode(mode),
          success_url: required(attrs, :success_url),
          cancel_url: required(attrs, :cancel_url),
          line_items: if(line_item, do: [line_item]),
          payment_method_types: attrs[:payment_method_types] || attrs["payment_method_types"],
          customer: attrs[:customer_id] || attrs["customer_id"],
          client_reference_id: required(attrs, :billing_account_id),
          metadata: metadata,
          expires_at: attrs[:expires_at] || attrs["expires_at"]
        }
        |> put_provider_metadata(mode, metadata, attrs)
        |> put_automatic_tax(mode, attrs)
        |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
        |> Map.new()

      case config.api.create_checkout_session(params, stripe_opts(config, idempotency_key)) do
        {:ok, session} -> {:ok, public_session(session)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp put_automatic_tax(params, "setup", _attrs), do: params

  defp put_automatic_tax(params, _mode, attrs) do
    if (attrs[:automatic_tax] || attrs["automatic_tax"]) == true do
      params =
        Map.merge(params, %{
          automatic_tax: %{enabled: true},
          billing_address_collection: "required"
        })

      if is_binary(params.customer) and params.customer != "",
        do: Map.put(params, :customer_update, %{address: "auto"}),
        else: params
    else
      params
    end
  end

  defp checkout_mode(attrs) do
    case attrs[:mode] || attrs["mode"] || "subscription" do
      mode when mode in ["subscription", "payment", "setup"] -> {:ok, mode}
      _ -> {:error, :invalid_checkout_mode}
    end
  end

  defp line_item(_attrs, "setup"), do: {:ok, nil}

  defp line_item(attrs, mode) do
    price = attrs[:provider_price_id] || attrs["provider_price_id"]
    cents = attrs[:amount_cents] || attrs["amount_cents"]
    name = attrs[:product_name] || attrs["product_name"]

    cond do
      is_binary(price) ->
        {:ok, %{price: price, quantity: attrs[:quantity] || attrs["quantity"] || 1}}

      mode == "payment" and is_integer(cents) and cents > 0 and is_binary(name) ->
        {:ok,
         %{
           quantity: 1,
           price_data: %{unit_amount: cents, currency: "usd", product_data: %{name: name}}
         }}

      true ->
        {:error, :provider_price_required}
    end
  end

  defp metadata(attrs, mode) do
    %{
      "billing_account_id" => required(attrs, :billing_account_id),
      "surface" => required(attrs, :surface),
      "product_owner_type" => required(attrs, :product_owner_type),
      "product_owner_id" => required(attrs, :product_owner_id),
      "package_code" => attrs[:package_code] || attrs["package_code"],
      "package_version" => attrs[:package_version] || attrs["package_version"]
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> then(&Map.merge(attrs[:metadata] || attrs["metadata"] || %{}, &1))
    |> require_catalog_metadata(attrs, mode)
    |> then(fn metadata ->
      if mode == "subscription",
        do: Map.put(metadata, "subscription_checkout_key", required(attrs, :idempotency_key)),
        else: metadata
    end)
    |> then(fn metadata ->
      # A product's analytics opt-out of the checkout request, read back by its webhook.
      if (attrs[:analytics_opt_out] || attrs["analytics_opt_out"]) == true,
        do: Map.put(metadata, "analytics_opt_out", "true"),
        else: metadata
    end)
    |> stringify_metadata()
  end

  @doc "Read the current Stripe Checkout Session status."
  def retrieve_session(id) do
    with {:ok, config} <- config(),
         {:ok, session} <-
           config.api.retrieve_checkout_session(id, %{}, api_key: config.secret_key) do
      {:ok, public_session(session)}
    end
  end

  defp stripe_mode("subscription"), do: :subscription
  defp stripe_mode("payment"), do: :payment
  defp stripe_mode("setup"), do: :setup

  defp require_catalog_metadata(metadata, attrs, mode) do
    if mode == "subscription" or
         is_binary(attrs[:provider_price_id] || attrs["provider_price_id"]) do
      required(attrs, :package_code)
      required(attrs, :package_version)
    end

    metadata
  end

  defp put_provider_metadata(params, "subscription", metadata, attrs) do
    mode = attrs[:billing_mode] || attrs["billing_mode"]
    data = %{metadata: metadata}

    data =
      if mode in ["classic", "flexible"],
        do: Map.put(data, :billing_mode, %{type: mode}),
        else: data

    Map.put(params, :subscription_data, data)
  end

  defp put_provider_metadata(params, "setup", metadata, _attrs),
    do: Map.put(params, :setup_intent_data, %{metadata: metadata})

  defp put_provider_metadata(params, "payment", metadata, attrs) do
    data = %{metadata: metadata}
    usage = attrs[:setup_future_usage] || attrs["setup_future_usage"]
    data = if usage == "off_session", do: Map.put(data, :setup_future_usage, usage), else: data
    Map.put(params, :payment_intent_data, data)
  end

  defp stringify_metadata(metadata) do
    Map.new(metadata, fn {key, value} -> {key, to_string(value)} end)
  end

  defp config do
    case SystemsRuntime.get_env(:billing_stripe, :secret_key) do
      key when is_binary(key) and key != "" ->
        {:ok,
         %{
           secret_key: key,
           api: SystemsRuntime.get_env(:billing_stripe, :stripe_api, BillingStripe.StripityAPI)
         }}

      _ ->
        {:error, :stripe_not_configured}
    end
  end

  defp stripe_opts(config, idempotency_key) do
    [api_key: config.secret_key, idempotency_key: idempotency_key]
  end

  defp required(attrs, key),
    do:
      attrs[key] || attrs[to_string(key)] || raise(ArgumentError, "missing checkout field #{key}")

  defp public_session(session) do
    %{
      "id" => session_value(session, :id),
      "url" => session_value(session, :url),
      "provider" => "stripe",
      "status" => session_value(session, :status),
      "expires_at" => session_value(session, :expires_at)
    }
  end

  defp session_value(session, key) when is_map(session),
    do: Map.get(session, key) || Map.get(session, to_string(key))
end
