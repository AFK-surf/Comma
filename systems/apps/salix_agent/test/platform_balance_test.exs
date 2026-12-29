defmodule SalixAgent.PlatformBalanceTest do
  @moduledoc """
  The platform's model account balances reach the low-balance alert's gauge:
  the lowest balance of the platform's DeepSeek, Moonshot/Kimi and OpenRouter
  keys, per provider and currency, read with each key. Other providers' keys
  are not read.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.{AccountPool, PlatformBalance}
  alias SalixAgent.SubscriptionStore, as: Store

  setup do
    platform = AccountPool.platform_tenant()
    previous = SystemsRuntime.get_env(:salix_agent, :platform_balance)

    SystemsRuntime.put_env(:salix_agent, :platform_balance,
      req_options: [plug: {Req.Test, __MODULE__}]
    )

    on_exit(fn ->
      Store.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [platform])

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :platform_balance, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :platform_balance)
    end)

    for {key, base_url, model} <- [
          {"sk-deepseek-low-0123456789", "https://api.deepseek.com", "deepseek-chat"},
          {"sk-deepseek-high-0123456789", "https://api.deepseek.com/v1", "deepseek-reasoner"},
          {"sk-openai-0123456789", "https://api.openai.com/v1", "gpt-6-sol"}
        ] do
      {:ok, _} =
        AccountPool.create(platform, %{
          "credential_kind" => "provider_api_key",
          "source" => "custom",
          "api_key" => key,
          "base_url" => base_url,
          "protocol" => "chat_completions",
          "models" => [model]
        })
    end

    owner = SystemsRuntime.Proc.self()
    id = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:salix, :llm, :platform_account_balance],
        fn _event, measurements, metadata, _ ->
          if SystemsRuntime.Proc.self() == owner,
            do: SystemsRuntime.Proc.send(owner, {:balance, metadata, measurements.balance})
        end,
        nil
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)
    :ok
  end

  test "publishes the lowest DeepSeek balance per currency, read with each key" do
    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "api.deepseek.com"
      assert conn.request_path == "/user/balance"

      balance =
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer sk-deepseek-low-0123456789"] -> "812.50"
          ["Bearer sk-deepseek-high-0123456789"] -> "20000.00"
        end

      Req.Test.json(conn, %{
        "is_available" => true,
        "balance_infos" => [
          %{
            "currency" => "CNY",
            "total_balance" => balance,
            "granted_balance" => "0.00",
            "topped_up_balance" => balance
          }
        ]
      })
    end)

    assert %{{"deepseek", "cny"} => 812.5} == PlatformBalance.emit()
    assert_received {:balance, %{provider: "deepseek", kind: "cny"}, 812.5}
    refute_received {:balance, _, _}
  end

  test "ignores an exhausted secondary currency when a multi-currency account is funded in another" do
    Req.Test.stub(__MODULE__, fn conn ->
      infos =
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer sk-deepseek-low-0123456789"] ->
            [
              %{"currency" => "CNY", "total_balance" => "1775.65"},
              %{"currency" => "USD", "total_balance" => "-0.01"}
            ]

          ["Bearer sk-deepseek-high-0123456789"] ->
            [
              %{"currency" => "CNY", "total_balance" => "0.00"},
              %{"currency" => "USD", "total_balance" => "500.00"}
            ]
        end

      Req.Test.json(conn, %{"is_available" => true, "balance_infos" => infos})
    end)

    assert %{{"deepseek", "cny"} => 1775.65, {"deepseek", "usd"} => 500.0} ==
             PlatformBalance.emit()

    assert_received {:balance, %{provider: "deepseek", kind: "cny"}, 1775.65}
    assert_received {:balance, %{provider: "deepseek", kind: "usd"}, 500.0}
    refute_received {:balance, _, _}
  end

  test "still publishes a below-threshold gauge when a multi-currency account is exhausted in every currency" do
    Req.Test.stub(__MODULE__, fn conn ->
      infos =
        case Plug.Conn.get_req_header(conn, "authorization") do
          ["Bearer sk-deepseek-low-0123456789"] ->
            [
              %{"currency" => "USD", "total_balance" => "-0.01"},
              %{"currency" => "CNY", "total_balance" => "0.00"}
            ]

          ["Bearer sk-deepseek-high-0123456789"] ->
            [
              %{"currency" => "CNY", "total_balance" => "369.06"},
              %{"currency" => "USD", "total_balance" => "-0.01"}
            ]
        end

      Req.Test.json(conn, %{"is_available" => false, "balance_infos" => infos})
    end)

    assert %{{"deepseek", "cny"} => 0.0} == PlatformBalance.emit()
    assert_received {:balance, %{provider: "deepseek", kind: "cny"}, 0.0}
    refute_received {:balance, _, _}
  end

  test "publishes Moonshot balances in their platform's currency and OpenRouter's lower limit" do
    platform = AccountPool.platform_tenant()

    for {key, base_url, model} <- [
          {"sk-kimi-cn-0123456789", "https://api.moonshot.cn/v1", "kimi-k2"},
          {"sk-kimi-intl-0123456789", "https://api.moonshot.ai/v1", "kimi-k2"},
          {"sk-or-v1-0123456789", "https://openrouter.ai/api/v1", "openai/gpt-6"}
        ] do
      {:ok, _} =
        AccountPool.create(platform, %{
          "credential_kind" => "provider_api_key",
          "source" => "custom",
          "api_key" => key,
          "base_url" => base_url,
          "protocol" => "chat_completions",
          "models" => [model]
        })
    end

    Req.Test.stub(__MODULE__, fn conn ->
      case {conn.host, conn.request_path} do
        {"api.deepseek.com", "/user/balance"} ->
          Req.Test.json(conn, %{
            "balance_infos" => [%{"currency" => "CNY", "total_balance" => "5000.00"}]
          })

        {"api.moonshot.cn", "/v1/users/me/balance"} ->
          Req.Test.json(conn, %{
            "code" => 0,
            "status" => true,
            "data" => %{"available_balance" => 650.5, "cash_balance" => 650.5}
          })

        {"api.moonshot.ai", "/v1/users/me/balance"} ->
          Req.Test.json(conn, %{
            "code" => 0,
            "status" => true,
            "data" => %{"available_balance" => 320.0}
          })

        {"openrouter.ai", "/api/v1/credits"} ->
          Req.Test.json(conn, %{"data" => %{"total_credits" => 500, "total_usage" => 380.25}})

        {"openrouter.ai", "/api/v1/key"} ->
          Req.Test.json(conn, %{"data" => %{"limit" => nil, "limit_remaining" => nil}})
      end
    end)

    assert %{
             {"deepseek", "cny"} => 5000.0,
             {"kimi", "cny"} => 650.5,
             {"kimi", "usd"} => 320.0,
             {"openrouter", "usd"} => 119.75
           } == PlatformBalance.emit()

    assert_received {:balance, %{provider: "kimi", kind: "cny"}, 650.5}
    assert_received {:balance, %{provider: "openrouter", kind: "usd"}, 119.75}
  end

  test "an OpenRouter key that cannot read the account publishes its own remaining limit" do
    {:ok, _} =
      AccountPool.create(AccountPool.platform_tenant(), %{
        "credential_kind" => "provider_api_key",
        "source" => "custom",
        "api_key" => "sk-or-v1-limited-0123456789",
        "base_url" => "https://openrouter.ai/api/v1",
        "protocol" => "chat_completions",
        "models" => ["openai/gpt-6"]
      })

    Req.Test.stub(__MODULE__, fn conn ->
      case {conn.host, conn.request_path} do
        {"openrouter.ai", "/api/v1/credits"} ->
          conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "forbidden"})

        {"openrouter.ai", "/api/v1/key"} ->
          Req.Test.json(conn, %{"data" => %{"limit" => 200, "limit_remaining" => 42.5}})

        _ ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{})
      end
    end)

    assert %{{"openrouter", "usd"} => 42.5} == PlatformBalance.emit()
  end

  test "a failed read publishes nothing, so the gauge keeps its last value" do
    Req.Test.stub(__MODULE__, fn conn ->
      conn |> Plug.Conn.put_status(401) |> Req.Test.json(%{"error" => %{"message" => "bad key"}})
    end)

    assert %{} == PlatformBalance.emit()
    refute_received {:balance, _, _}
  end
end
