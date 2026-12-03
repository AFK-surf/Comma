defmodule SalixAgent.DecideFixture do
  @moduledoc false
  import ExUnit.Callbacks
  @behaviour Plug

  def start_provider do
    endpoint = provider_endpoint()

    json =
      Jason.decode!(
        Jason.encode!(%{
          "decide" => %{
            "endpoint" => endpoint,
            "api_key" => "test-decide-secret",
            "model" => "jev-fixture"
          }
        })
      )

    for {:salix_agent, :decide, config} <- SalixStore.ConfigJson.app_env(json) do
      put_env(:decide, config)
    end

    endpoint
  end

  defp provider_endpoint do
    server =
      start_supervised!(
        {Bandit,
         plug: {__MODULE__, SystemsRuntime.Proc.self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/v1/systemone"
  end

  def put_env(key, value) do
    old = SystemsRuntime.get_env(:salix_agent, key)
    SystemsRuntime.put_env(:salix_agent, key, value)

    cleanup = fn ->
      if is_nil(old),
        do: SystemsRuntime.delete_env(:salix_agent, key),
        else: SystemsRuntime.put_env(:salix_agent, key, old)
    end

    on_exit(cleanup)
  end

  def args(state \\ "meeting decisions") do
    %{
      "state" => state,
      "questions" => %{
        "source" => %{
          "type" => "choice",
          "instructions" => "Choose the source or none",
          "criteria" => %{"meetings" => "Meeting decisions", "none" => "No match"}
        },
        "relevant" => %{"type" => "noul", "instructions" => "Is this relevant?"},
        "priority" => %{
          "type" => "score",
          "instructions" => "Rate urgency",
          "criteria" => ["Routine", "Urgent"]
        }
      }
    }
  end

  @impl true
  def init(pid), do: pid
  @impl true
  def call(conn, pid) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    body = Jason.decode!(raw)

    SystemsRuntime.Proc.send(
      pid,
      {:decision_request, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
       body}
    )

    state =
      case body["state"] do
        %{"message" => %{"text" => text}} -> text
        value -> value
      end

    if state == "slow", do: SystemsRuntime.Proc.sleep(3_000)

    case SystemsRuntime.get_env(:salix_agent, :decide_fixture_delay_ms) do
      delay when is_integer(delay) -> SystemsRuntime.Proc.sleep(delay)
      _ -> :ok
    end

    cond do
      state == "redirect" ->
        conn
        |> Plug.Conn.put_resp_header("location", "/unexpected")
        |> Plug.Conn.send_resp(302, "")

      state == "rate" ->
        Plug.Conn.send_resp(conn, 429, "test-decide-secret")

      state == "large" ->
        Plug.Conn.send_resp(conn, 200, String.duplicate("x", 70_000))

      true ->
        answers =
          Map.new(body["questions"], fn {key, q} ->
            a =
              case q["type"] do
                "choice" ->
                  choice =
                    if state == "unknown",
                      do: "unauthorized",
                      else: q["criteria"] |> Map.keys() |> Enum.sort() |> hd()

                  confidence = if state == "uncertain", do: 0.01, else: 0.81239

                  %{
                    "type" => "choice",
                    "choice" => choice,
                    "confidence" => confidence,
                    "probabilities" =>
                      Map.new(q["criteria"], fn {candidate, _description} ->
                        {candidate,
                         if(candidate == choice,
                           do: 0.9,
                           else: 0.1 / (map_size(q["criteria"]) - 1)
                         )}
                      end)
                  }

                "noul" ->
                  fixed = SystemsRuntime.get_env(:salix_agent, :decide_noul_probabilities, %{})

                  relevant =
                    case SystemsRuntime.get_env(:salix_agent, :decide_selected_miniskill) do
                      nil ->
                        state != "no-match"

                      selected ->
                        Enum.any?(body["state"]["miniskills"], fn skill ->
                          skill["id"] == key and skill["name"] == selected
                        end)
                    end

                  probability =
                    Map.get_lazy(fixed, key, fn -> if(relevant, do: 0.92349, else: 0.1) end)

                  %{"type" => "noul", "noul" => probability}

                "score" ->
                  %{
                    "type" => "score",
                    "score" => 0.8,
                    "confidence" => 0.7,
                    "probabilities" => %{"0" => 0.2, "1" => 0.8}
                  }
              end

            {key, a}
          end)

        answers = if state == "missing", do: %{}, else: answers

        response = %{
          "model" => "jev-fixture-resolved",
          "answers" => answers,
          "usage" => %{"input_tokens" => 123, "output_tokens" => 7}
        }

        response =
          if state == "cloudflare",
            do: %{"success" => true, "errors" => [], "messages" => [], "result" => response},
            else: response

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  defmodule Meter do
    def before_llm_call(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :decide_test_pid),
        {:decision_meter_before, fact}
      )

      case SystemsRuntime.get_env(:salix_agent, :decide_test_deny) do
        %{} = decision -> {:error, {:billing_unavailable, decision}}
        deny when deny in [nil, false] -> :ok
        _deny -> {:error, :denied}
      end
    end

    def after_llm_call(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :decide_test_pid),
        {:decision_meter_after, fact}
      )

      :ok
    end
  end

  defmodule Archive do
    def record(fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_agent, :decide_test_pid),
        {:decision_archive, fact}
      )

      :ok
    end
  end
end
