defmodule SalixAgent.PlatformBalance do
  @moduledoc """
  The prepaid balance of the platform's model accounts at the providers that
  give an API key its balance (DeepSeek, Moonshot/Kimi and OpenRouter),
  published as the gauge `salix.llm.platform_account.balance{provider, kind}`
  (`kind` is the currency, `cny` or `usd`), so operators hear of a low balance
  before the account runs out (`platform_model_account_low_balance`). An
  account that has run out is the `platform_model_account_failed` alert's.

  Every 5 minutes each node reads the balance of every enabled platform API
  key that one of these providers serves (at most the bounded page of
  `SalixAgent.SubscriptionStore.usable_api_keys/1`) and publishes, per
  provider and currency, the lowest balance among them:

    * DeepSeek: `GET /user/balance`. When one account returns multiple
      currency wallets in `balance_infos` (for example, a funded CNY wallet
      alongside an exhausted USD wallet), only that account's primary wallet
      (the highest balance relative to its alert threshold) is counted so an
      unused secondary currency does not trigger a false low-balance alert.
    * Moonshot/Kimi: `GET /v1/users/me/balance` `available_balance`, CNY at
      `api.moonshot.cn` and USD at `api.moonshot.ai`.
    * OpenRouter: USD, the lower of the account's remaining credits
      (`GET /api/v1/credits`, readable by a key that the account owner or an
      admin created) and the key's remaining spending cap (`GET /api/v1/key`
      `limit_remaining`, absent for a key without a cap).

  A failed read publishes nothing: the gauge keeps its last value. Other
  providers expose no balance to an API key and are not read; their refusals
  reach `platform_model_account_failed` only.

  Settings of `:salix_agent, :platform_balance` (`req_options`) are for tests.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixAgent.{AccountPool, LLMProvider}
  alias SalixAgent.SubscriptionStore, as: Store

  @interval_ms 300_000
  # Match the thresholds in `platform-model-account-low-balance.v1.json.tmpl`
  # so multi-currency `balance_infos` pick the account's active wallet.
  @low_thresholds %{"cny" => 1_000.0, "usd" => 140.0}
  @currencies Map.keys(@low_thresholds)

  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, schedule()}

  @impl true
  def handle_info(:poll, _state) do
    emit()
    {:noreply, schedule()}
  end

  defp schedule, do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :poll, @interval_ms)

  @doc """
  Read the balances and publish the lowest per provider and currency.
  Returns the published `%{{provider, currency} => balance}`.
  """
  @spec emit() :: %{{String.t(), String.t()} => float()}
  def emit do
    tenant = AccountPool.platform_tenant()

    lowest =
      case Store.usable_api_keys(tenant) do
        {:ok, records} ->
          for record <- records,
              {provider, base} <- [balance_source(record)],
              {:ok, key} <- [api_key(tenant, record)],
              {currency, balance} <- read(provider, base, key),
              reduce: %{} do
            acc -> Map.update(acc, {provider, currency}, balance, &min(&1, balance))
          end

        _ ->
          %{}
      end

    for {{provider, currency}, balance} <- lowest do
      SystemsRuntime.Telemetry.execute(
        [:salix, :llm, :platform_account_balance],
        %{balance: balance},
        %{provider: provider, kind: currency}
      )
    end

    lowest
  rescue
    exception ->
      Logger.warning("platform balance skipped", exception: inspect(exception.__struct__))
      %{}
  end

  # The provider whose balance a key can read and the `%URI{}` of its API
  # host, whatever path the Profile's endpoint carries; nil for the others.
  defp balance_source(record) do
    record["endpoints"]
    |> Kernel.||(%{})
    |> Map.values()
    |> Enum.find_value(fn endpoint ->
      case URI.parse(to_string(endpoint)) do
        %URI{scheme: scheme, host: host} = uri
        when scheme in ["http", "https"] and is_binary(host) ->
          case balance_provider(record["source"], host) do
            nil -> nil
            provider -> {provider, %URI{uri | path: nil, query: nil, fragment: nil}}
          end

        _ ->
          nil
      end
    end)
  end

  defp balance_provider(source, host) do
    cond do
      source == "deepseek" or LLMProvider.infer_provider(%{base_url: host}) == "deepseek" ->
        "deepseek"

      source in ["moonshotai", "moonshotai-cn"] or String.contains?(host, "moonshot") ->
        "kimi"

      source == "openrouter" or String.ends_with?(host, "openrouter.ai") ->
        "openrouter"

      true ->
        nil
    end
  end

  defp api_key(tenant, record) do
    case Store.open(tenant, record["id"], record["credentials"]) do
      {:ok, %{"api_key" => key}} when is_binary(key) and key != "" -> {:ok, key}
      _ -> :error
    end
  end

  # DeepSeek reports its wallets per currency.
  defp read("deepseek", base, key) do
    case get(base, "/user/balance", key) do
      {:ok, %{"balance_infos" => infos}} when is_list(infos) ->
        infos
        |> parse_balances()
        |> select_balance()

      _ ->
        []
    end
  end

  # Moonshot reports one balance in the currency of its platform: CNY at
  # api.moonshot.cn, USD at api.moonshot.ai.
  defp read("kimi", base, key) do
    currency = if String.ends_with?(base.host, ".cn"), do: "cny", else: "usd"

    case get(base, "/v1/users/me/balance", key) do
      {:ok, %{"status" => true, "data" => %{"available_balance" => balance}}} ->
        for value <- [number(balance)], value != nil, do: {currency, value}

      _ ->
        []
    end
  end

  # OpenRouter credits are USD. `/credits` gives the account balance to a key
  # its owner or an admin created; `/key` gives the key's own spending cap,
  # which stops the key the same way. The lower of the two is published.
  defp read("openrouter", base, key) do
    account =
      case get(base, "/api/v1/credits", key) do
        {:ok, %{"data" => %{"total_credits" => total, "total_usage" => usage}}} ->
          with total when total != nil <- number(total),
               usage when usage != nil <- number(usage),
               do: total - usage

        _ ->
          nil
      end

    cap =
      case get(base, "/api/v1/key", key) do
        {:ok, %{"data" => %{"limit_remaining" => remaining}}} -> number(remaining)
        _ -> nil
      end

    case Enum.reject([account, cap], &is_nil/1) do
      [] -> []
      balances -> [{"usd", Enum.min(balances)}]
    end
  end

  defp get(%URI{} = base, path, key) do
    options =
      [
        headers: [{"authorization", "Bearer " <> key}, {"accept", "application/json"}],
        retry: false,
        redirect: false,
        receive_timeout: 10_000,
        connect_options: [timeout: 5_000]
      ]
      |> Keyword.merge(
        SystemsRuntime.get_env(:salix_agent, :platform_balance, [])[:req_options] || []
      )

    case Req.get(URI.to_string(%URI{base | path: path}), options) do
      {:ok, %{status: 200, body: %{} = body}} -> {:ok, body}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp number(value) when is_number(value), do: value / 1

  defp number(value) when is_binary(value) do
    case value |> String.trim() |> Float.parse() do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp number(_value), do: nil

  defp parse_balances(infos) do
    for %{"currency" => currency, "total_balance" => total} <- infos,
        code when code in @currencies <- [String.downcase(to_string(currency))],
        balance when balance != nil <- [number(to_string(total))],
        do: {code, balance}
  end

  defp select_balance([]), do: []

  defp select_balance(balances) do
    [
      Enum.max_by(balances, fn {code, balance} ->
        {balance / Map.fetch!(@low_thresholds, code), currency_tie_rank(code)}
      end)
    ]
  end

  defp currency_tie_rank("cny"), do: 1
  defp currency_tie_rank(_), do: 0
end
