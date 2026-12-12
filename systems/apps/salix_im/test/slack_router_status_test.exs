defmodule SalixIM.SlackRouterStatusTest do
  use SystemsClock.Case, async: false

  use SystemsClock.Test, scope: ["Elixir.Salix"]
  alias SalixIM.{SlackRouterStatusActor}
  alias SalixIM.Provider.Slack
  alias SalixStore.Keys

  defmodule SessionDelivery do
    @behaviour SalixIM.Ports.AgentDelivery
    @behaviour SalixIM.Ports.SessionActivity

    use Agent

    def start_link(_opts),
      do:
        Agent.start_link(
          fn -> %{sessions: %{}, activity_reads: [], subscriptions: MapSet.new()} end,
          name: __MODULE__
        )

    def put(agent_id, session_id, session) do
      Agent.update(__MODULE__, &put_in(&1, [:sessions, {agent_id, session_id}], session))
    end

    def reset_activity_reads,
      do: Agent.update(__MODULE__, &Map.put(&1, :activity_reads, []))

    def activity_reads,
      do: Agent.get(__MODULE__, &Enum.reverse(&1.activity_reads))

    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(_agent_id, _payload, _opts), do: {:error, :not_supported}

    @impl true
    def get_session(agent_id, session_id, _opts) do
      case Agent.get(__MODULE__, &Map.get(&1.sessions, {agent_id, session_id})) do
        nil -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
        session -> {:ok, session}
      end
    end

    def get_session_activity(agent_id, session_id) do
      Agent.update(
        __MODULE__,
        &Map.update!(&1, :activity_reads, fn reads -> [{agent_id, session_id} | reads] end)
      )

      case get_session(agent_id, session_id, []) do
        {:ok, session} ->
          activity = SalixAgent.SessionActivity.project(session)

          {:ok,
           Map.put(
             activity,
             "_active_source_message_ids",
             List.wrap(session["_active_source_message_ids"])
           )}

        {:error, _reason} = error ->
          error
      end
    end

    @impl true
    def get(agent_id, session_id), do: get_session_activity(agent_id, session_id)

    @impl true
    def get_session_messages(agent_id, session_id), do: get_session(agent_id, session_id, [])

    @impl true
    def subscribe(agent_id, session_id) do
      subscriber = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subscriptions, fn subscriptions ->
          MapSet.put(subscriptions, {agent_id, session_id, subscriber})
        end)
      )

      :ok
    end

    @impl true
    def unsubscribe(agent_id, session_id) do
      subscriber = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subscriptions, fn subscriptions ->
          MapSet.delete(subscriptions, {agent_id, session_id, subscriber})
        end)
      )

      :ok
    end

    def notify(agent_id, session_id) do
      __MODULE__
      |> Agent.get(
        &Enum.filter(&1.subscriptions, fn {id, sid, _pid} ->
          id == agent_id and sid == session_id
        end)
      )
      |> Enum.each(fn {_id, _sid, pid} ->
        SystemsRuntime.Proc.send(pid, {:session_activity_updated, agent_id, session_id})
      end)
    end

    def subscribed?(agent_id, session_id, subscriber),
      do:
        Agent.get(
          __MODULE__,
          &MapSet.member?(&1.subscriptions, {agent_id, session_id, subscriber})
        )
  end

  defmodule SlackMock do
    use Agent

    import Plug.Conn

    def start_link(_opts),
      do:
        Agent.start_link(
          fn ->
            %{requests: [], fail_next_status?: false, permanent_status_error?: false}
          end,
          name: __MODULE__
        )

    def requests, do: Agent.get(__MODULE__, &Enum.reverse(&1.requests))

    def fail_next_status,
      do: Agent.update(__MODULE__, &Map.put(&1, :fail_next_status?, true))

    def fail_status_permanently,
      do: Agent.update(__MODULE__, &Map.put(&1, :permanent_status_error?, true))

    defp oversized_loading_message?(params) do
      params
      |> Map.get("loading_messages", "[]")
      |> Jason.decode!()
      |> Enum.any?(&(String.length(&1) > 50))
    end

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw_body, conn} = read_body(conn)
      method = Enum.join(conn.path_info, "/")

      request = %{
        method: method,
        params: URI.decode_query(raw_body),
        authorization: conn |> get_req_header("authorization") |> List.first()
      }

      failure =
        Agent.get_and_update(__MODULE__, fn state ->
          failure =
            cond do
              method == "api/assistant.threads.setStatus" and
                  oversized_loading_message?(request.params) ->
                :invalid_arguments

              state.permanent_status_error? and method == "api/assistant.threads.setStatus" ->
                :invalid_arguments

              state.fail_next_status? and method == "api/assistant.threads.setStatus" ->
                :rate_limited

              true ->
                nil
            end

          {failure,
           %{
             state
             | requests: [request | state.requests],
               fail_next_status?: state.fail_next_status? and failure != :rate_limited
           }}
        end)

      case failure do
        :rate_limited ->
          conn
          |> put_resp_header("retry-after", "1")
          |> put_resp_content_type("application/json")
          |> send_resp(429, Jason.encode!(%{"ok" => false, "error" => "rate_limited"}))

        :invalid_arguments ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "ok" => false,
              "error" => "invalid_arguments",
              "detail" => "private provider detail",
              "response_metadata" => %{
                "messages" => [
                  "[ERROR] must be less than 51 characters [json-pointer:/loading_messages/0]",
                  "private echoed status text"
                ]
              }
            })
          )

        nil ->
          body =
            case method do
              "api/conversations.info" ->
                channel = request.params["channel"] || "C-1"

                if String.starts_with?(channel, "D") do
                  %{
                    "ok" => true,
                    "channel" => %{
                      "id" => channel,
                      "is_im" => true,
                      "user" => "U_EXT"
                    }
                  }
                else
                  %{
                    "ok" => true,
                    "channel" => %{
                      "id" => channel,
                      "is_channel" => true,
                      "is_ext_shared" => true
                    }
                  }
                end

              "api/users.info" ->
                %{
                  "ok" => true,
                  "user" => %{
                    "id" => request.params["user"] || "U_EXT",
                    "team_id" => "T_OTHER",
                    "is_restricted" => true
                  }
                }

              _ ->
                %{"ok" => true}
            end

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(body))
      end
    end
  end

  setup do
    SalixStore.S3.Fake.reset()
    start_supervised!(SessionDelivery)
    start_supervised!(SlackMock)

    start_supervised!(
      {Registry, keys: :unique, name: SalixIM.SlackRouterStatusRegistry},
      id: SalixIM.SlackRouterStatusRegistry
    )

    start_supervised!(
      {DynamicSupervisor, name: SalixIM.SlackRouterStatusFleetSup, strategy: :one_for_one},
      id: SalixIM.SlackRouterStatusFleetSup
    )

    start_supervised!(
      {SystemsRuntime.TaskSupervisor, name: SalixIM.SlackRouterStatusTaskSupervisor},
      id: SalixIM.SlackRouterStatusTaskSupervisor
    )

    env_keys = [
      :agent_delivery_mod,
      :session_activity_mod,
      :slack_api_base_url,
      :slack_router_status_placement,
      :slack_router_status_refresh_ms
    ]

    previous_env = Map.new(env_keys, &{&1, SystemsRuntime.get_env(:salix_im, &1)})
    port = start_bandit_retry!()

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SessionDelivery)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, SessionDelivery)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    SystemsRuntime.put_env(
      :salix_im,
      :slack_router_status_placement,
      SalixIM.SlackRouterStatusPlacement.LocalFleet
    )

    SystemsRuntime.put_env(:salix_im, :slack_router_status_refresh_ms, 10_000)

    on_exit(fn ->
      Enum.each(previous_env, fn {key, value} -> restore_env(key, value) end)
    end)

    suffix = SystemsRuntime.Proc.unique_integer([:positive])
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    connect_id = "slack-status-#{suffix}"
    agent_id = SalixStore.Ids.new_agent_id(group_id)

    connect = %{
      "tenant_id" => tenant_id,
      "group_id" => group_id,
      "connect_id" => connect_id,
      "provider" => "slack",
      "workspace_id" => "TSTATUS",
      "bot_token" => "xoxb-status-test",
      "oauth_completed_at" => SystemsClock.system_time(:millisecond)
    }

    router =
      SalixAgent.TestSupport.create_control_agent!(agent_id, %{
        "group_id" => group_id,
        "tenant_id" => tenant_id,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{"router_agent_id" => agent_id})
    session_id = router["router_session_id"]

    {:ok, _connect} =
      SalixStore.CasRecord.create(Keys.ctl_im_connect(group_id, connect_id), connect)

    SessionDelivery.put(agent_id, session_id, working_session())

    {:ok,
     connect: connect,
     tenant_id: tenant_id,
     group_id: group_id,
     connect_id: connect_id,
     agent_id: agent_id,
     session_id: session_id}
  end

  test "shows plain phrases, clears on stop, and reactivates the window", context do
    actor = start_actor(context)
    activate(actor, context, 1)

    assert eventually(fn -> length(status_requests()) == 1 end)
    assert last_status() == "is thinking..."

    assert eventually(fn ->
             SessionDelivery.subscribed?(context.agent_id, context.session_id, actor)
           end)

    SessionDelivery.reset_activity_reads()
    put_router_activity(context, "idle", "paused")
    assert eventually(fn -> last_status() == "" end)

    put_router_activity(context, "active", "waiting", %{
      "wait" => %{"reason" => "async tool call still running: ssh.exec"}
    })

    assert eventually(fn -> last_status() == "is still working on it..." end)

    put_router_activity(context, "active", "execution")
    assert eventually(fn -> last_status() == "is working on it..." end)

    put_router_activity(context, "active", "messaging")
    assert eventually(fn -> last_status() == "is writing a reply..." end)

    put_router_activity(context, "idle", "paused")

    assert eventually(fn ->
             target_status(window(context)["targets"], 1) == "" and last_status() == ""
           end)

    settled_request_count = length(SlackMock.requests())
    SystemsClock.sleep(100)
    assert length(SlackMock.requests()) == settled_request_count

    SessionDelivery.put(
      context.agent_id,
      context.session_id,
      working_session(["source-1-7"])
    )

    activate(actor, context, 1, 7)

    assert eventually(fn -> target_status(window(context)["targets"], 1) == "is thinking..." end)

    statuses = Enum.map(status_requests(), & &1.params["status"])
    refute Enum.any?(statuses, &String.contains?(&1, ["ssh.exec", "waiting:", "error"]))

    assert Enum.uniq(Enum.map(SlackMock.requests(), & &1.method)) == [
             "api/assistant.threads.setStatus"
           ]
  end

  test "shows only generic work while the activation holds another thread's source",
       context do
    SessionDelivery.put(
      context.agent_id,
      context.session_id,
      working_session(["source-1-1", "source-from-another-thread"])
    )

    actor = start_actor(context)
    activate(actor, context, 1)

    assert eventually(fn -> last_status() == "is working on it..." end)

    put_router_activity(context, "active", "waiting", %{
      "wait" => %{"reason" => "async tool call still running: im_api.slack.reply_message"},
      "_active_source_message_ids" => ["source-1-1", "source-from-another-thread"]
    })

    SystemsClock.sleep(100)
    statuses = status_requests() |> Enum.map(& &1.params["status"]) |> Enum.uniq()
    assert statuses == ["is working on it..."]

    # The thread's own earlier and newer sources are not another thread.
    put_router_activity(context, "active", "thinking", %{
      "_active_source_message_ids" => ["source-1-1"]
    })

    activate(actor, context, 1, 2)

    put_router_activity(context, "active", "messaging", %{
      "_active_source_message_ids" => ["source-1-1", "source-1-2"]
    })

    assert eventually(fn -> last_status() == "is writing a reply..." end)
  end

  test "an error clears the status and adds one warning reaction", context do
    actor = start_actor(context)
    activate(actor, context, 1)

    assert eventually(fn -> last_status() == "is thinking..." end)

    put_router_activity(context, "idle", "failed")

    assert eventually(fn ->
             last_status() == "" and length(reaction_requests()) == 1
           end)

    assert [%{params: reaction}] = reaction_requests()

    assert reaction == %{
             "channel" => "CSTATUS",
             "timestamp" => timestamp(1),
             "name" => "warning"
           }

    # Later activity updates of the same failed turn do not react again.
    put_router_activity(context, "idle", "failed")
    SessionDelivery.notify(context.agent_id, context.session_id)
    SystemsClock.sleep(100)

    assert length(reaction_requests()) == 1
    refute Enum.any?(status_requests(), &String.starts_with?(&1.params["status"], "error"))
  end

  test "clears a status that has not changed for the stale bound", context do
    SystemsRuntime.put_env(:salix_im, :slack_router_status_stale_ms, 60_000)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :slack_router_status_stale_ms) end)

    actor = start_actor(context)
    activate(actor, context, 1)

    assert eventually(fn -> last_status() == "is thinking..." end)

    assert eventually(fn ->
             last_status() == "" and
               Enum.any?(window(context)["targets"], &(&1["stale_status"] == "is thinking..."))
           end)

    # The same activity does not bring the stuck status back.
    cleared_count = length(status_requests())
    SessionDelivery.notify(context.agent_id, context.session_id)
    SystemsClock.sleep(100)
    assert length(status_requests()) == cleared_count

    # A changed step shows again.
    put_router_activity(context, "active", "messaging")
    assert eventually(fn -> last_status() == "is writing a reply..." end)
  end

  test "keeps status for up to 20 threads and evicts the oldest", context do
    threads = 1..21

    SessionDelivery.put(
      context.agent_id,
      context.session_id,
      working_session(Enum.map(threads, &"source-#{&1}-#{&1}"))
    )

    actor = start_actor(context)

    Enum.each(threads, fn index ->
      activate(actor, context, index)

      assert eventually(fn ->
               target_status(window(context)["targets"], index) == "is working on it..."
             end)
    end)

    targets = window(context)["targets"]
    assert length(targets) == 20
    assert target_status(targets, 1) == nil
    assert Enum.all?(2..21, &(target_status(targets, &1) == "is working on it..."))

    evicted = Enum.filter(status_requests(), &(&1.params["thread_ts"] == timestamp(1)))
    assert List.last(evicted).params["status"] == ""
  end

  describe "requests for the bot" do
    test "a top-level mention gets :eyes: that goes once its turn ends silently", context do
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention", %{one_on_one: true})

      assert eventually(fn -> marks("add") == [timestamp(1)] end)
      assert eventually(fn -> last_status() == "is thinking..." end)

      # :eyes: goes out before the first status write.
      assert first_request_index("api/reactions.add") <
               first_request_index("api/assistant.threads.setStatus")

      put_router_activity(context, "idle", "paused")

      assert eventually(fn -> marks("remove") == [timestamp(1)] and last_status() == "" end)
      assert requests_of(context, 1) == []
    end

    test "a DM shows the status only, and :eyes: at once when Slack refuses it", context do
      actor = start_actor(context)
      request(actor, context, 1, 1, "direct")

      assert eventually(fn -> last_status() == "is thinking..." end)
      assert marks("add") == []

      SlackMock.fail_status_permanently()
      SessionDelivery.put(context.agent_id, context.session_id, working_session(["source-2-2"]))
      request(actor, context, 2, 2, "direct")

      # The fallback comes with the failed write, not with the next refresh.
      assert eventually(fn -> marks("add") == [timestamp(2)] end)
      assert status_requests_for(2) == 1
    end

    test "a DM waiting for a status retry gets :eyes: at once", context do
      SlackMock.fail_next_status()
      actor = start_actor(context)
      request(actor, context, 1, 1, "direct")
      assert eventually(fn -> status_requests_for(1) == 1 end)

      # Every write waits for Slack's Retry-After: the new DM cannot show its status now.
      SessionDelivery.put(context.agent_id, context.session_id, working_session(["source-2-2"]))
      request(actor, context, 2, 2, "direct")

      assert eventually(fn -> timestamp(2) in marks("add") end)
    end

    test "a plain reply is a request only in a one-to-one thread", context do
      SessionDelivery.put(context.agent_id, context.session_id, working_session(["source-1-2"]))
      actor = start_actor(context)

      # One person with the bot: shown by status, no :eyes:.
      request(actor, context, 1, 2, "thread", %{one_on_one: true})
      assert eventually(fn -> last_status() == "is thinking..." end)

      assert [%{"source_message_id" => "source-1-2", "mode" => "status"}] =
               requests_of(context, 1)

      # A thread of several, or a reply that mentions someone else: thread
      # talk, delivered to the Router with no request.
      request(actor, context, 1, 3, "thread", %{one_on_one: false})
      request(actor, context, 1, 4, "thread", %{one_on_one: true, mentions_others: true})
      request(actor, context, 2, 5, "none")
      SystemsClock.settle()

      assert Enum.map(requests_of(context, 1), & &1["source_message_id"]) == ["source-1-2"]

      refute Enum.any?(
               target_of(context, 1)["source_message_ids"],
               &(&1 in ["source-1-3", "source-1-4"])
             )

      assert target_of(context, 2) == nil
      assert marks("add") == []

      # A mention or a card answer in a thread of several gets :eyes:.
      request(actor, context, 1, 6, "mention", %{one_on_one: false})
      request(actor, context, 1, 7, "card", %{one_on_one: false})
      assert eventually(fn -> marks("add") == [timestamp(6), timestamp(7)] end)
    end

    test "bystander talk the Router reads shows nothing", context do
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)
      put_router_activity(context, "idle", "paused")
      assert eventually(fn -> marks("remove") == [timestamp(1)] and last_status() == "" end)
      settled = length(status_requests())

      request(actor, context, 1, 2, "thread")
      request(actor, context, 1, 3, "thread")

      put_router_activity(context, "active", "thinking", %{
        "_active_source_message_ids" => ["source-1-2", "source-1-3"]
      })

      SystemsClock.settle()

      assert marks("add") == [timestamp(1)]
      assert requests_of(context, 1) == []
      assert length(status_requests()) == settled
    end

    test "a request behind other work shows queued, and a reply removes its :eyes:", context do
      SessionDelivery.put(context.agent_id, context.session_id, working_session(["source-other"]))
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")

      assert eventually(fn ->
               last_status() == "is queued..." and marks("add") == [timestamp(1)]
             end)

      put_router_activity(context, "active", "thinking", %{
        "_active_source_message_ids" => ["source-1-1"]
      })

      assert eventually(fn -> last_status() == "is thinking..." end)

      SlackRouterStatusActor.provider_reply_sent(actor, "CSTATUS", timestamp(1))
      assert eventually(fn -> marks("remove") == [timestamp(1)] end)
      assert requests_of(context, 1) == []
    end

    test "an idle Router shows no queued status", context do
      put_router_activity(context, "idle", "paused")
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)
      SystemsClock.sleep(100)
      assert status_requests() == []
    end

    test "a reply before any read ends the requests queued before it", context do
      put_router_activity(context, "idle", "paused")
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)

      # The Router answered faster than a read could show it working.
      SlackRouterStatusActor.provider_reply_sent(actor, "CSTATUS", timestamp(1))

      assert eventually(fn -> marks("remove") == [timestamp(1)] end)
      assert requests_of(context, 1) == []
      refute Enum.any?(status_requests(), &(&1.params["status"] == "is queued..."))
    end

    test "two requests of one thread each keep their own :eyes:", context do
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> last_status() == "is thinking..." end)

      # Queued while the Router answers the first one.
      request(actor, context, 1, 2, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1), timestamp(2)] end)

      SlackRouterStatusActor.provider_reply_sent(actor, "CSTATUS", timestamp(1))
      assert eventually(fn -> marks("remove") == [timestamp(1)] end)
      assert Enum.map(requests_of(context, 1), & &1["source_message_id"]) == ["source-1-2"]

      put_router_activity(context, "active", "thinking", %{
        "_active_source_message_ids" => ["source-1-2"]
      })

      SystemsClock.settle()
      assert marks("remove") == [timestamp(1)]

      put_router_activity(context, "idle", "paused")
      assert eventually(fn -> marks("remove") == [timestamp(1), timestamp(2)] end)
    end

    test "a turn too short to read still removes :eyes:", context do
      SystemsRuntime.put_env(:salix_im, :slack_router_status_unseen_ms, 1_000)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :slack_router_status_unseen_ms) end)

      put_router_activity(context, "idle", "paused")
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)
      SystemsClock.sleep(100)
      assert marks("remove") == []

      # The idle Router never showed it: after the unseen bound it ends.
      assert eventually(fn -> marks("remove") == [timestamp(1)] end)
    end

    test "a request waiting behind other work expires after the live bound", context do
      SystemsRuntime.put_env(:salix_im, :slack_router_status_request_live_ms, 60_000)

      on_exit(fn ->
        SystemsRuntime.delete_env(:salix_im, :slack_router_status_request_live_ms)
      end)

      SessionDelivery.put(context.agent_id, context.session_id, working_session(["source-other"]))
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)

      # Reads that show the Router busy elsewhere do not keep it alive.
      SessionDelivery.notify(context.agent_id, context.session_id)
      assert eventually(fn -> marks("remove") == [timestamp(1)] end)
    end

    test "a Task thread whose Worker has not started keeps :eyes: until the reply", context do
      SystemsRuntime.put_env(:salix_im, :slack_router_status_unseen_ms, 1_000)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :slack_router_status_unseen_ms) end)

      actor = start_actor(context)

      SlackRouterStatusActor.activate_conversation(
        actor,
        context.connect,
        %{
          channel_id: "CSTATUS",
          thread_ts: timestamp(1),
          message_ts: timestamp(2),
          source_message_id: "source-1-2",
          assignment: "mention"
        },
        context.agent_id,
        "cnv1_not_started"
      )

      assert eventually(fn -> marks("add") == [timestamp(2)] end)
      # Past the unseen bound of a Router request.
      SystemsClock.sleep(5_000)
      assert marks("remove") == []

      SlackRouterStatusActor.provider_reply_sent(actor, "CSTATUS", timestamp(1))
      assert eventually(fn -> marks("remove") == [timestamp(2)] end)
    end

    test "an error removes :eyes: and adds one warning", context do
      actor = start_actor(context)
      request(actor, context, 1, 1, "mention")
      assert eventually(fn -> marks("add") == [timestamp(1)] end)

      put_router_activity(context, "idle", "failed")

      assert eventually(fn ->
               marks("remove") == [timestamp(1)] and
                 Enum.any?(reaction_requests(), &(&1.params["name"] == "warning"))
             end)
    end
  end

  defp start_actor(context, owner_agent_id \\ nil) do
    owner_agent_id = owner_agent_id || context.agent_id
    {:ok, pid} = SalixIM.SlackRouterStatus.ensure_actor_local(context.connect_id, owner_agent_id)
    pid
  end

  defp activate(actor, context, thread_index, message_index \\ nil) do
    message_index = message_index || thread_index

    SlackRouterStatusActor.activate(
      actor,
      context.connect,
      %{
        channel_id: "CSTATUS",
        thread_ts: timestamp(thread_index),
        message_ts: timestamp(message_index),
        source_message_id: "source-#{thread_index}-#{message_index}"
      },
      context.agent_id,
      context.session_id
    )
  end

  defp request(actor, context, thread_index, message_index, assignment, extra \\ %{}) do
    SlackRouterStatusActor.activate(
      actor,
      context.connect,
      Map.merge(
        %{
          channel_id: "CSTATUS",
          thread_ts: timestamp(thread_index),
          message_ts: timestamp(message_index),
          source_message_id: "source-#{thread_index}-#{message_index}",
          assignment: assignment,
          one_on_one: false
        },
        extra
      ),
      context.agent_id,
      context.session_id
    )
  end

  defp first_request_index(method),
    do: Enum.find_index(SlackMock.requests(), &(&1.method == method))

  defp marks(action) do
    SlackMock.requests()
    |> Enum.filter(&(&1.method == "api/reactions.#{action}" and &1.params["name"] == "eyes"))
    |> Enum.map(& &1.params["timestamp"])
  end

  defp target_of(context, thread_index) do
    Enum.find(window(context)["targets"] || [], &(&1["thread_ts"] == timestamp(thread_index)))
  end

  defp requests_of(context, thread_index),
    do: (target_of(context, thread_index) || %{})["requests"]

  defp status_requests_for(thread_index) do
    status_requests() |> Enum.count(&(&1.params["thread_ts"] == timestamp(thread_index)))
  end

  defp target_status(targets, thread_index) when is_list(targets) do
    targets
    |> Enum.find(&(&1["thread_ts"] == timestamp(thread_index)))
    |> case do
      nil -> nil
      target -> target["last_status"]
    end
  end

  defp target_status(_targets, _thread_index), do: nil

  test "operator Group allows status writes in mixed/ext-shared Slack channels, blocks external 1:1 DMs without retrying, and ordinary Swarm does zero audience reads",
       context do
    # Ordinary Swarm writes status with zero conversations.info audience reads.
    actor = start_actor(context)
    activate(actor, context, 1)
    assert eventually(fn -> length(status_requests()) == 1 end)

    assert Enum.filter(SlackMock.requests(), &(&1.method == "api/conversations.info")) == []

    # Flip the Group to an AI colleague (operator: true): mixed/ext-shared
    # channel (`is_channel: true, is_ext_shared: true`) is allowed to update status.
    {:ok, _} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(context.group_id),
        &Map.put(&1, "operator", true)
      )

    put_router_activity(context, "active", "thinking", %{
      "_active_source_message_ids" => ["source-1-1", "source-other"]
    })

    assert eventually(fn -> length(status_requests()) == 2 end)

    # Now activate an external 1:1 DM (`D-EXT`, `is_im: true`, external user):
    # status and warning reaction writes are blocked with rejected_projection and zero retries.
    SlackRouterStatusActor.activate(
      actor,
      context.connect,
      %{
        channel_id: "D-EXT",
        thread_ts: timestamp(2),
        message_ts: timestamp(1),
        source_message_id: "source-2-1"
      },
      context.agent_id,
      context.session_id
    )

    put_router_activity(context, "active", "thinking", %{
      "_active_source_message_ids" => ["source-2-1"]
    })

    assert eventually(fn ->
             case target_of(context, 2) do
               %{"rejected_projection" => rejected} when is_map(rejected) -> true
               _ -> false
             end
           end)

    assert status_requests_for(2) == 0

    # Trigger session error to verify warning reaction write is also blocked on the external DM.
    put_router_activity(context, "error", "error", %{
      "_active_source_message_ids" => ["source-2-1"]
    })

    assert eventually(fn ->
             case target_of(context, 2) do
               %{"warned_source_message_id" => "source-2-1"} -> true
               _ -> false
             end
           end)

    assert status_requests_for(2) == 0
    assert reaction_requests() == []

    # Verify rejected_projection prevents retries on subsequent clock ticks.
    before_count =
      Enum.count(SlackMock.requests(), &(&1.method == "api/conversations.info"))

    SystemsClock.run_for(30_000)

    after_count =
      Enum.count(SlackMock.requests(), &(&1.method == "api/conversations.info"))

    assert after_count == before_count
  end

  defp status_requests do
    Enum.filter(SlackMock.requests(), &(&1.method == "api/assistant.threads.setStatus"))
  end

  defp reaction_requests do
    Enum.filter(SlackMock.requests(), &(&1.method == "api/reactions.add"))
  end

  defp window(context) do
    case SalixStore.CasRecord.get(Keys.ctl_im_slack_router_status_window(context.connect_id)) do
      {:ok, record} -> record
      {:error, _reason} -> nil
    end
  end

  defp working_session(source_message_ids \\ ["source-1-1"]) do
    %{
      "status" => "active",
      "activity_status" => "thinking",
      "_active_source_message_ids" => source_message_ids,
      "messages" => [],
      "async_tool_calls" => %{}
    }
  end

  defp put_router_activity(context, status, activity_status, extra \\ %{}) do
    session =
      Map.merge(
        %{
          "status" => status,
          "activity_status" => activity_status,
          "_active_source_message_ids" => ["source-1-1"],
          "messages" => []
        },
        extra
      )

    SessionDelivery.put(context.agent_id, context.session_id, session)
    SessionDelivery.notify(context.agent_id, context.session_id)
  end

  defp last_status do
    case List.last(status_requests()) do
      %{params: %{"status" => status}} -> status
      _other -> nil
    end
  end

  defp timestamp(index),
    do: "1800000#{String.pad_leading(Integer.to_string(index), 3, "0")}.000001"

  # Settles until the condition holds; it fails on clock time if it never does.
  defp eventually(fun, _retries \\ nil), do: settle_until(fun)

  defp start_bandit_retry! do
    SalixIM.TestSupport.BanditServer.start_plug!(SlackMock)
  end

  defp restore_env(key, nil), do: SystemsRuntime.delete_env(:salix_im, key)
  defp restore_env(key, value), do: SystemsRuntime.put_env(:salix_im, key, value)
end
