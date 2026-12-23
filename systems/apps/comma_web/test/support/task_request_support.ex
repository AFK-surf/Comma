defmodule CommaWeb.TestTaskRequestSupport do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Comma.WorkspaceTestSupport, only: [create_ready_workspace!: 2]
  use Oban.Testing, repo: Comma.Repo
  import SalixAgent.TestSupport.Settle, only: [settle: 0]

  alias SalixAgent.LLM.Mock

  @admin_token "test-token"

  defmodule NonCftBridge do
    def resolve_verified_member_binding(_params), do: {:error, :not_cft_org}
    def verify_provider_link(_params), do: {:error, :not_cft_org}
  end

  defmodule PrivateInbox do
    def send_private(target, message) do
      case CommaWeb.ProviderLinkDelivery.plan(target, :unread) do
        [{mode, _how} | _rest] ->
          send(SystemsRuntime.get_env(:comma_web, :private_inbox), {:private, target, message})
          {:ok, mode}

        [] ->
          {:error, :unsupported}
      end
    end
  end

  defmodule RequestWorker do
    @moduledoc false
    @behaviour SalixAgent.LLM
    use Agent

    def start_link(test),
      do:
        Agent.start_link(
          fn ->
            %{
              test: test,
              steps: [],
              done: MapSet.new(),
              hooked: MapSet.new(),
              routers: MapSet.new()
            }
          end,
          name: __MODULE__
        )

    def watch_router(conversation_id)
        when is_binary(conversation_id) and conversation_id != "",
        do: Agent.update(__MODULE__, &%{&1 | routers: MapSet.put(&1.routers, conversation_id)})

    def answer(step, reply, on_first_call \\ nil),
      do: Agent.update(__MODULE__, &%{&1 | steps: &1.steps ++ [{step, reply, on_first_call}]})

    @impl true
    def complete(messages, _tools) do
      text = inspect(messages, printable_limit: :infinity, limit: :infinity)

      {result, hook} =
        Agent.get_and_update(__MODULE__, fn state ->
          cond do
            Enum.any?(state.routers, &String.contains?(text, &1)) ->
              send(state.test, :router_asked)
              {{done(), nil}, state}

            true ->
              case Enum.find(state.steps, fn {step, _, _} ->
                     text =~ step and not MapSet.member?(state.done, step)
                   end) do
                {step, reply, on_first_call} ->
                  task = extract_task_id(text)

                  {hook, state} =
                    if is_function(on_first_call, 1) and not MapSet.member?(state.hooked, step) do
                      {fn -> on_first_call.(task) end,
                       %{state | hooked: MapSet.put(state.hooked, step)}}
                    else
                      {nil, state}
                    end

                  case reply do
                    reply when is_binary(reply) ->
                      {{{
                          :assistant,
                          "",
                          [
                            %{
                              id: "result-#{SystemsRuntime.Proc.unique_integer([:positive])}",
                              name: "call",
                              args: %{
                                "tool" => "im_api.internal.send_message",
                                "params" => %{
                                  "connect_id" => "internal",
                                  "conversation_id" => task,
                                  "content" => [%{"type" => "text", "text" => reply}]
                                }
                              }
                            }
                          ]
                        }, hook}, %{state | done: MapSet.put(state.done, step)}}

                    # A step the Worker keeps ending without a word: the runtime stops it and
                    # posts its failure report in the Task.
                    :stall ->
                      {{done(), hook}, state}

                    # A step with no reply: the Worker stops in silence.
                    nil ->
                      {{done(%{"no_reply" => true}), hook}, state}
                  end

                _none ->
                  {{done(), nil}, state}
              end
          end
        end)

      if is_function(hook, 0), do: hook.()
      result
    end

    defp extract_task_id(text) do
      case ~r/conversation_id: (cnv\w+)/
           |> Regex.scan(text, capture: :all_but_first)
           |> List.flatten()
           |> Enum.reverse() do
        [task | _] -> task
        [] -> nil
      end
    end

    defp done(args \\ %{}),
      do:
        {:assistant, "",
         [
           %{
             id: "done-#{SystemsRuntime.Proc.unique_integer([:positive])}",
             name: "end_turn",
             args: Map.put(args, "outcome", "done")
           }
         ]}
  end

  defmodule SplitSnapshotSessionActivity do
    @moduledoc false
    @behaviour SalixIM.Ports.SessionActivity

    @env_key :test_split_snapshot_session_activity

    def configure(opts) when is_map(opts) do
      prev = SystemsRuntime.get_env(:salix_im, :session_activity_mod)
      SystemsRuntime.put_env(:salix_im, @env_key, Map.put(opts, :real_mod, prev))
      SystemsRuntime.put_env(:salix_im, :session_activity_mod, __MODULE__)
      prev
    end

    def restore(prev) do
      SystemsRuntime.delete_env(:salix_im, @env_key)
      SystemsRuntime.put_env(:salix_im, :session_activity_mod, prev)
    end

    @impl true
    def get(agent_id, session_id) do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{
          agent_id: ^agent_id,
          session_id: ^session_id,
          activity: activity,
          real_mod: real_mod
        } = cfg ->
          calls = Map.get(cfg, :calls, 0) + 1
          SystemsRuntime.put_env(:salix_im, @env_key, Map.put(cfg, :calls, calls))

          if calls == Map.get(cfg, :trigger_on_call, 2) do
            unless Map.get(cfg, :keep_after_trigger, false) do
              restore(real_mod)
            end

            if is_function(cfg[:on_trigger], 0), do: cfg[:on_trigger].()
          end

          {:ok, activity}

        %{real_mod: real_mod} ->
          real_mod.get(agent_id, session_id)

        _ ->
          {:error, :session_activity_not_configured}
      end
    end

    @impl true
    def subscribe(agent_id, session_id), do: delegate_real(:subscribe, [agent_id, session_id])

    @impl true
    def unsubscribe(agent_id, session_id),
      do: delegate_real(:unsubscribe, [agent_id, session_id])

    @impl true
    def subscription_auth_recovered?(agent_id, activity) do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{real_mod: real_mod} ->
          if function_exported?(real_mod, :subscription_auth_recovered?, 2),
            do: real_mod.subscription_auth_recovered?(agent_id, activity),
            else: false

        _ ->
          false
      end
    end

    defp delegate_real(fun, args) do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{real_mod: real_mod} -> apply(real_mod, fun, args)
        _ -> :ok
      end
    end
  end

  defmodule DelayedAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @env_key :test_delayed_agent_delivery

    def hold(agent_id) when is_binary(agent_id) do
      prev = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)

      SystemsRuntime.put_env(:salix_im, @env_key, %{
        agent_id: agent_id,
        real_mod: prev,
        held: true,
        buffered: []
      })

      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, __MODULE__)
      prev
    end

    def release! do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{real_mod: real_mod, buffered: buffered} = cfg ->
          SystemsRuntime.put_env(:salix_im, @env_key, %{cfg | held: false, buffered: []})
          SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, real_mod)

          for {agent_id, source} <- Enum.reverse(buffered) do
            real_mod.notify_conversation(agent_id, source)
          end

          :ok

        _ ->
          :ok
      end
    end

    def restore(prev) do
      SystemsRuntime.delete_env(:salix_im, @env_key)
      SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, prev)
    end

    @impl true
    def notify_conversation(agent_id, source) do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{agent_id: ^agent_id, held: true, buffered: buffered} = cfg ->
          SystemsRuntime.put_env(:salix_im, @env_key, %{
            cfg
            | buffered: [{agent_id, source} | buffered]
          })

          :ok

        %{real_mod: real_mod} ->
          real_mod.notify_conversation(agent_id, source)

        _ ->
          {:error, :agent_delivery_not_configured}
      end
    end

    @impl true
    def conversation_progress(agent_id, session_id, participant_id),
      do: delegate_real(:conversation_progress, [agent_id, session_id, participant_id])

    @impl true
    def prepare_conversation_input(agent_id),
      do: delegate_real(:prepare_conversation_input, [agent_id])

    @impl true
    def get_session(agent_id, session_id, opts),
      do: delegate_real(:get_session, [agent_id, session_id, opts])

    @impl true
    def get_session_messages(agent_id, session_id),
      do: delegate_real(:get_session_messages, [agent_id, session_id])

    @impl true
    def consult_memory(agent_id, session_id, question, request_id, opts),
      do: delegate_real(:consult_memory, [agent_id, session_id, question, request_id, opts])

    defp delegate_real(fun, args) do
      case SystemsRuntime.get_env(:salix_im, @env_key) do
        %{real_mod: real_mod} -> apply(real_mod, fun, args)
        _ -> {:error, :agent_delivery_not_configured}
      end
    end
  end

  defmodule ControlledTaskStations do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskStations

    @env_key :test_controlled_task_stations

    def configure(opts) when is_map(opts) do
      prev_stations = SystemsRuntime.get_env(:salix_im, :task_stations_mod)
      prev_create = SystemsRuntime.get_env(:salix_im, :task_create_mod)

      SystemsRuntime.put_env(
        :salix_im,
        @env_key,
        Map.merge(
          %{
            standing: {:ok, %{place: :device, connected?: true, sent: 1, vm_status: nil}},
            session: {:ok, %{state: :idle, pending: 0, for_ms: 0, last_failure: nil}}
          },
          opts
        )
      )

      SystemsRuntime.put_env(:salix_im, :task_stations_mod, __MODULE__)

      SystemsRuntime.put_env(
        :salix_im,
        :task_create_mod,
        CommaWeb.TestTaskRequestSupport.ReadyStations
      )

      {prev_stations, prev_create}
    end

    def update(attrs) when is_map(attrs) do
      current = SystemsRuntime.get_env(:salix_im, @env_key) || %{}
      SystemsRuntime.put_env(:salix_im, @env_key, Map.merge(current, attrs))
    end

    def restore({prev_stations, prev_create}) do
      SystemsRuntime.delete_env(:salix_im, @env_key)
      SystemsRuntime.put_env(:salix_im, :task_stations_mod, prev_stations)
      SystemsRuntime.put_env(:salix_im, :task_create_mod, prev_create)
    end

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-1"}

    @impl true
    def joined(row), do: SalixStore.StationTaskSessions.join(row)

    @impl true
    def appended(_group_id, _conversation_id), do: :ok

    @impl true
    def sandbox(_reservation), do: {:error, :no_sandboxes}

    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok

    @impl true
    def standing(_group_id, _conversation_id) do
      (SystemsRuntime.get_env(:salix_im, @env_key) || %{})
      |> Map.get(:standing, :not_station)
    end

    @impl true
    def session_status(_group_id, _conversation_id) do
      (SystemsRuntime.get_env(:salix_im, @env_key) || %{})
      |> Map.get(:session, :unknown)
    end
  end

  defmodule UnreadableMessages do
    @moduledoc false
    defdelegate resolve_workspace_scope(workspace), to: CommaWeb.SalixClient

    def get_group_conversation_with_messages(_scope, _task, _opts), do: {:error, :timeout}
  end

  defmodule ScriptedMessages do
    @moduledoc false
    defdelegate resolve_workspace_scope(workspace), to: CommaWeb.SalixClient

    def get_group_conversation_with_messages(_scope, _task, opts) do
      send(SystemsRuntime.get_env(:comma_web, :test_pid), {:page_read, opts[:after_seq]})

      messages =
        :comma_web
        |> SystemsRuntime.get_env(:test_task_messages)
        |> Enum.filter(&(&1["seq"] > opts[:after_seq]))
        |> Enum.take(opts[:limit])

      {:ok, %{"messages" => messages}}
    end
  end

  defmodule FinishedBeforeBound do
    @moduledoc false
    for {name, arity} <- CommaWeb.SalixClient.__info__(:functions),
        name != :create_requested_task do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: CommaWeb.SalixClient.unquote(name)(unquote_splicing(args))
    end

    def create_requested_task(workspace, attrs, opts) do
      with {:ok, %{"group_id" => group, "conversation_id" => task_id}} = created <-
             CommaWeb.SalixClient.create_requested_task(workspace, attrs, opts) do
        {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group, task_id)
        {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(workspace)

        {:ok, _} =
          SalixIM.ConversationServer.append_group_conversation_agent_message(
            group,
            task_id,
            task["task_worker_agent_id"],
            %{"content" => "Done early.", "client_request_id" => "done-early-" <> task_id}
          )

        {:ok, _} =
          SalixIM.Provider.call_api(
            scope["router_agent_id"],
            "internal",
            "internal.update_conversation",
            %{
              "connect_id" => "internal",
              "params" => %{"conversation_id" => task_id, "status" => "ready_for_review"}
            }
          )

        created
      end
    end
  end

  defmodule FailingObserver do
    @moduledoc false
    def task_status_changed(_snapshot), do: {:error, :enqueue_failed}
  end

  defmodule ReadyStations do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate
    alias Salix.Bindings.AgentConversations, as: Real

    @impl true
    def runs_on(_scope, %{"kind" => "station", "device_id" => id}),
      do: {:ok, %{"kind" => "station", "device_id" => id}}

    def runs_on(scope, request), do: Real.runs_on(scope, request)

    @impl true
    defdelegate create_task_conversation(group, delegator, target, attrs), to: Real
    @impl true
    defdelegate task_worker(scope), to: Real
    @impl true
    defdelegate default_task_model(scope), to: Real
    @impl true
    defdelegate session_model(scope, choice), to: Real
  end

  defmodule PersonalOrgBridge do
    def state, do: SystemsRuntime.get_env(:comma_web, :cft_personal)

    def resolve_verified_member_binding(params) do
      record({:resolve_verified_member_binding, params})
      {:error, :not_bound}
    end

    def resolve_personal_sender(params) do
      record({:resolve_personal_sender, params})
      s = state()
      # The chat user's link changes while the organization answers.
      if rebind = s[:rebind_while_resolving], do: rebind.()
      if s.member?, do: sender(s), else: {:error, :not_member}
    end

    defp sender(s) do
      {:ok,
       %{
         org_id: "org_home",
         org_name: "Acme",
         org_slug: "acme",
         bft_user_id: "bft_alice",
         membership_id: "mem_alice",
         personal_comma_user_id: s.account,
         personal_link_version: s.version,
         allow_cft_to_personal: s.allow,
         project_id: "prj_home",
         swarm_name: "Home Swarm",
         project_role: s.role,
         identity_source: s.identity,
         audience_scope: s.audience,
         team_binding: nil
       }}
    end

    def verify_personal_recipient(
          %{
            org_id: "org_home",
            membership_id: "mem_alice",
            personal_link_version: version,
            comma_user_id: account
          } = params
        ) do
      record({:verify_personal_recipient, params})
      s = state()

      if s.member? and version == s.version and account == s.account,
        do: {:ok, %{allow_cft_to_personal: s.allow, bft_user_id: "bft_alice"}},
        else: {:error, :stale_personal_link}
    end

    # A colleague of Alice's (`:colleagues`, by personal Comma account).
    def verify_personal_recipient(
          %{
            org_id: "org_home",
            membership_id: membership,
            personal_link_version: version,
            comma_user_id: account
          } = params
        ) do
      record({:verify_personal_recipient, params})
      s = state()

      case Enum.find(s[:colleagues] || %{}, fn {_account, m} -> m.membership == membership end) do
        {^account, %{member?: true, version: ^version} = m} ->
          {:ok, %{allow_cft_to_personal: s.allow, bft_user_id: m.bft}}

        _gone_or_changed ->
          {:error, :stale_personal_link}
      end
    end

    # The organization's members with a personal link, in pages of one:
    # Alice and her colleagues, nobody outside the organization.
    def list_org_personal_link_members("org_home", cursor) do
      record({:list_org_personal_link_members, cursor})
      s = state()

      alice =
        if s.member?,
          do: [
            %{
              comma_user_id: s.account,
              bft_user_id: "bft_alice",
              membership_id: "mem_alice",
              personal_link_version: s.version,
              name: "Alice"
            }
          ],
          else: []

      colleagues =
        for {account, m} <- Enum.sort(s[:colleagues] || %{}), m.member? do
          %{
            comma_user_id: account,
            bft_user_id: m.bft,
            membership_id: m.membership,
            personal_link_version: m.version,
            name: m.name
          }
        end

      members = alice ++ colleagues
      at = if cursor, do: Enum.find_index(members, &(&1.membership_id == cursor)) + 1, else: 0

      case Enum.drop(members, at) do
        [member, _more | _] -> {:ok, %{members: [member], next: member.membership_id}}
        page -> {:ok, %{members: page, next: nil}}
      end
    end

    def personal_member_context("org_home", "bft_alice" = id) do
      record({:personal_member_context, id})
      s = state()

      if s.member?,
        do:
          {:ok,
           %{
             membership_id: "mem_alice",
             personal_comma_user_id: s.account,
             personal_link_version: s.version
           }},
        else: {:error, :not_member}
    end

    # Every call's arguments, for the test to read what reached the organization.
    defp record(call) do
      calls = SystemsRuntime.get_env(:comma_web, :cft_calls) || []
      SystemsRuntime.put_env(:comma_web, :cft_calls, calls ++ [call])
    end

    def personal_project_role("org_home", "prj_home", "bft_alice" = id) do
      record({:personal_project_role, id})

      case state().role do
        nil -> {:error, :forbidden}
        role -> {:ok, role}
      end
    end

    def personal_conversation_audience(
          "org_home",
          %{group_id: _group, connect_id: connect} = params
        )
        when is_binary(connect) do
      record({:personal_conversation_audience, params})
      state().audience
    end
  end

  defmodule TeamOnlyBridge do
    def resolve_verified_member_binding(_params), do: {:error, :not_bound}
  end

  defmodule LarkThread do
    def post_text(connect, target, text, mentions, operation_ref) do
      send(
        SystemsRuntime.get_env(:comma_web, :private_inbox),
        {:thread_post, connect["connect_id"], target, text, mentions, operation_ref}
      )

      case SystemsRuntime.get_env(:comma_web, :lark_thread) do
        :lost_answer -> {:error, :timeout}
        _ok -> {:ok, %{"message_id" => "om_reply"}}
      end
    end
  end

  defmodule SlackThread do
    defp state, do: SystemsRuntime.get_env(:comma_web, :slack_thread)

    defp put(change),
      do: SystemsRuntime.put_env(:comma_web, :slack_thread, Map.merge(state(), change))

    def find_message(_tenant, _connect, _channel, _thread, _operation_ref),
      do: {:error, :verification_window_incomplete}

    def post_message(_tenant, _connect, params, nil) do
      s = state()
      ref = get_in(params, ["metadata", "event_payload", "operation_ref"])
      put(%{posted: s.posted ++ [{params["channel"], params["thread_ts"], params["text"], ref}]})

      case s.post do
        # The answer waits until the test lets it come.
        :block ->
          send(SystemsRuntime.get_env(:comma_web, :private_inbox), {:posting, self()})

          receive do
            :release -> {:ok, %{"ts" => "1700.9"}}
          end

        :raise ->
          raise "socket closed"

        :lost_answer ->
          {:error, :timeout}

        :ok ->
          {:ok, %{"ts" => "1700.9"}}
      end
    end

    def upload_files(_agent, _tenant, _connect, _files, _params, _ref), do: {:error, :unused}
  end

  def setup_task_request! do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :im_provider_mod},
            {:salix_agent, :llm},
            {:comma_core, :salix_client},
            {:comma_core, :cft_bridge_mod},
            {:comma_web, :api_token},
            {:comma_web, :provider_link_deliverer},
            {:comma_web, :private_inbox}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, NonCftBridge)
    SystemsRuntime.put_env(:comma_web, :provider_link_deliverer, PrivateInbox)
    SystemsRuntime.put_env(:comma_web, :private_inbox, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  def agent_said(seq, content, metadata \\ %{}),
    do: %{
      "seq" => seq,
      "kind" => "message",
      "actor_type" => "agent",
      "agent_id" => "agt_worker",
      "content" => content,
      "metadata" => metadata
    }

  def files_only!(group, task_id) do
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group, task_id)

    assert {:ok, %{"seq" => _seq}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group,
               task_id,
               task["task_worker_agent_id"],
               %{
                 "content" => [
                   %{
                     "type" => "file",
                     "path" => "/task/chart.png",
                     "file_name" => "chart.png",
                     "blob_ref" => %{"uuid" => "blob-chart", "size" => 2048, "hash" => "h1"}
                   }
                 ],
                 "client_request_id" =>
                   "files-only-#{SystemsRuntime.Proc.unique_integer([:positive])}"
               }
             )

    :ok
  end

  def take_receipt!(group, task_id) do
    assert :ok =
             perform_job(CommaWeb.TaskRequestReceipts, %{
               "group_id" => group,
               "task_id" => task_id
             })
  end

  def tell_jobs(id),
    do: all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"request_id" => id})

  def grant_credits!(workspace) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "task-request-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })
  end

  def report!(owner, id, task_id, content) do
    {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(owner.workspace)

    assert {:ok, %{"status" => "reported"}} =
             CommaWeb.TaskRequestTools.report(
               %{"request_id" => id, "task_id" => task_id, "content" => content},
               %{group_id: scope["default_group_id"]}
             )
  end

  def no_team({:error, :not_bound}), do: {:ok, %{"targets" => []}}
  def no_team(other), do: other

  def run_tell do
    for job <- all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"tell" => true}),
        do: assert(:ok = perform_job(CommaWeb.TaskRequestReceipts, job.args))

    settle()
  end

  def sent_link_token! do
    assert_received {:private, _target, %{url: url}}
    [_, token] = String.split(url, "&link=")
    token
  end

  def sent_link(provider, connect, subject, name, about) do
    group = SalixStore.Ids.new_group_id(SalixAgent.TestSupport.new_tenant_id())

    with {:ok, pending} <-
           Comma.ProviderUserLinks.start(provider, connect, subject, name, about, group_id: group) do
      :ok = Comma.ProviderUserLinks.delivered(pending["id"], "direct_message")
      {:ok, pending}
    end
  end

  def grant!(owner, sender, settings) do
    invite =
      req(owner, :post, "/v1/comma/workspaces/#{owner.workspace["id"]}/task-request-grants",
        json: settings
      )
      |> expect_status(201)

    "http://127.0.0.1:5174/#/settings?category=task-requests&invite=" <> token =
      invite["invite_url"]

    target =
      req(sender, :post, "/v1/comma/task-request-invites/#{token}/accept") |> expect_status(200)

    %{grant_id: target["grant_id"]}
  end

  def tasks(owner) do
    group_id = owner.workspace["default_group_id"]

    req(owner, :get, "/v1/comma/groups/#{group_id}/conversations")
    |> expect_status(200)
    |> Map.fetch!("data")
    |> Enum.filter(&(&1["kind"] == "agent_task"))
  end

  def task_ids(owner), do: Enum.map(tasks(owner), & &1["id"])

  def person(name, opts \\ []) do
    user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{"email" => "#{name}-task-request@example.com", "name" => name}
      )
      |> expect_status(201)

    workspace =
      if opts[:workspace] do
        workspace = create_ready_workspace!(user["id"], %{"name" => "Owner"})
        :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
        CommaWeb.TestWorkers.with_default_worker!(workspace)
      end

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)

    %{user: user, workspace: workspace, token: session["token"]}
  end

  def admin_req(method, path, opts),
    do: http([{"authorization", "Bearer " <> @admin_token}], method, path, opts)

  def req(person, method, path, opts \\ []),
    do: http([{"authorization", "Bearer " <> person.token}], method, path, opts)

  def http(headers, method, path, opts) do
    CommaWeb.TestSupport.RouterClient.request!(method, path, [headers: headers] ++ opts)
  end

  def expect_status(resp, status, body \\ nil) do
    assert resp.status == status, inspect(resp.body)
    if body, do: assert(resp.body == body)
    resp.body
  end

  # A Router chat nobody wrote in yet does not exist.
  def chat_results(group, conversation) do
    case SalixIM.Conversations.list_group_conversation_messages(group, conversation, limit: 50) do
      {:ok, messages} ->
        Enum.filter(
          messages,
          &(get_in(&1, ["metadata", "event_type"]) == "task_request_result")
        )

      {:error, :not_found} ->
        []
    end
  end
end
