defmodule SalixWeb.CodingSandboxesTest do
  @moduledoc """
  The lifecycle of a coding Task's sandbox (`SalixWeb.CodingSandboxes`): made on
  L4ES with the Task's connect credential as a secret and a GitHub grant
  whose token stays out of the sandbox, its station invited once it connects, shut down when idle or when
  the Task ends, and replaced when the Task has work for it again. L4ES,
  GitHub, the station and the Task are fakes.
  """
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.SalixWeb", "Elixir.SalixEnv"]

  import ExUnit.CaptureLog

  alias SalixEnv.Registry
  alias SalixStore.CodingSandboxes, as: Store
  alias SalixStore.{Compute.WorkloadCredential, StationTaskSessions}
  alias SalixWeb.{CodingSandboxes, StationTasks}
  alias SalixWeb.CodingSandboxes.Keepalive
  alias SalixWeb.Migrations.LostSandboxNotices

  @start [:salix_web, :sandbox, :start]
  @end_event [:salix_web, :sandbox, :end]
  @records [:salix_web, :sandbox, :fleet, :records]
  @oldest_starting [:salix_web, :sandbox, :fleet, :oldest_starting]

  defmodule GitHub do
    @moduledoc false
    # The Group's token: one that does not expire, unless a test gives another
    # (`{token, expires_at}`).
    def token(_tenant, _group) do
      case SystemsRuntime.get_env(:salix_web, :coding_test_github_token) do
        {token, at} -> {:ok, %{token: token, expires_at: at}}
        nil -> {:ok, %{token: "ghu_group_token", expires_at: nil}}
      end
    end

    def user("ghu_group_token"),
      do: {:ok, %{login: "octo", id: 7, email: "7+octo@users.noreply.github.com"}}

    def repo(_token, "acme", "api"),
      do: {:ok, %{full_name: "acme/api", default_branch: "main", private: true, push: true}}

    def repo(_token, _owner, _name), do: {:error, :not_found}

    def pull_request("ghu_group_token", "acme", "api", "comma/code"),
      do:
        {:ok,
         %{
           url: "https://github.com/acme/api/pull/7",
           number: 7,
           title: "Make the API faster",
           body: "What the Task was asked, at length.",
           head_sha: String.duplicate("a", 40),
           state: "open",
           mergeable: "mergeable",
           checks: %{passed: 98, failed: 0, total: 100},
           new_commits: false
         }}
  end

  defmodule NoGitHub do
    @moduledoc "The Group's GitHub, with no account connected."
    def token(_tenant, _group), do: {:error, :github_not_connected}
  end

  defmodule ReauthGitHub do
    @moduledoc "The Group's GitHub, whose OAuth grant requires signing in again."
    def token(_tenant, _group), do: {:error, :github_reauthorization_required}
  end

  defmodule UnavailableGitHub do
    @moduledoc "The Group's GitHub when credential resolution fails transiently."
    def token(_tenant, _group), do: {:error, :github_unavailable}
  end

  defmodule Signer do
    @moduledoc false
    def sign(claims) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:signed, claims}
      )

      {:ok, "assertion-for-" <> claims.workspace_id}
    end
  end

  defmodule Billing do
    @moduledoc "A fee control that refuses every VM start, and keeps what it was asked."
    def authorize_vm(attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:authorized, attrs}
      )

      {:error,
       {:billing_unavailable,
        %BillingCore.FeeControl.Decision{reason: "insufficient_credits", allowed?: false}}}
    end
  end

  defmodule BillingOutage do
    @moduledoc "A fee control that does not answer."
    def authorize_vm(attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:billing_timeout, attrs}
      )

      {:error, :timeout}
    end
  end

  defmodule Metering do
    @moduledoc "A meter that keeps each interval it is given."
    def meter_vm_interval(attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:metered, attrs}
      )

      {:ok, :metered}
    end
  end

  defmodule LedgerMetering do
    @moduledoc """
    A ledger that keeps each interval once by its billing account and source
    key, as the charge store does. It fails before writing as often as `:coding_test_meter_fails`
    says, and writes but answers an error as often as
    `:coding_test_meter_lost_acks` says (an answer lost on its way).
    """
    def meter_vm_interval(attrs) do
      if take(:coding_test_meter_fails) do
        {:error, :unavailable}
      else
        ledger = SystemsRuntime.get_env(:salix_web, :coding_test_ledger, MapSet.new())
        key = {attrs.owner_snapshot["billing_account_id"], attrs.source_key}

        if not MapSet.member?(ledger, key) do
          SystemsRuntime.put_env(:salix_web, :coding_test_ledger, MapSet.put(ledger, key))

          SystemsRuntime.Proc.send(
            SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
            {:metered, attrs}
          )
        end

        if take(:coding_test_meter_lost_acks), do: {:error, :timeout}, else: {:ok, :metered}
      end
    end

    defp take(key) do
      case SystemsRuntime.get_env(:salix_web, key, 0) do
        n when n > 0 ->
          SystemsRuntime.put_env(:salix_web, key, n - 1)
          true

        _ ->
          false
      end
    end
  end

  defmodule Task do
    @moduledoc false
    use Agent

    def start_link(participants),
      do:
        SystemsRuntime.Agent.start_link(
          fn -> %{participants: participants, messages: [], status: "active"} end,
          name: __MODULE__
        )

    def messages, do: SystemsRuntime.Agent.get(__MODULE__, & &1.messages)
    def set_status(status), do: SystemsRuntime.Agent.update(__MODULE__, &%{&1 | status: status})

    def set_status(conversation, status),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, {:status, conversation}, status))

    def refuse_appends(reason),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :refuse, reason))

    def owner(_group, _conversation), do: {:ok, "usr_owner"}

    def task(_group, _conversation),
      do: {:ok, %{"created_by_agent_id" => "agt_router"}}

    def status(_group, conversation) do
      case SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :unreadable)) do
        nil ->
          status =
            SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, {:status, conversation}, &1.status))

          case SystemsRuntime.Agent.get_and_update(__MODULE__, &Map.pop(&1, :after_status)) do
            nil -> :ok
            fun -> fun.()
          end

          if match?({:error, _}, status), do: status, else: {:ok, status}

        reason ->
          {:error, reason}
      end
    end

    def after_next_status(fun),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :after_status, fun))

    # As the store: one Message per `client_request_id`.
    def append(_group, _conversation, _agent, attrs) do
      SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
        case Enum.find(state.messages, &(&1["client_request_id"] == attrs["client_request_id"])) do
          nil when is_map_key(state, :refuse) ->
            {{:error, state.refuse}, state}

          nil ->
            message = Map.put(attrs, "seq", length(state.messages) + 1)
            {{:ok, message}, %{state | messages: state.messages ++ [message]}}

          message ->
            {{:ok, message}, state}
        end
      end)
    end

    def messages_after(_group, _conversation, after_seq, limit) do
      case read_failure(:messages_after) do
        nil -> {:ok, messages() |> Enum.filter(&(&1["seq"] > after_seq)) |> Enum.take(limit)}
        reason -> {:error, reason}
      end
    end

    # The store turns these reads of the Task's Messages away (`:messages_after`, `:last`).
    def fail_reads(reads, reason) do
      failing = Map.new(reads, &{&1, reason})
      SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :failing, failing))
    end

    def answer_reads, do: SystemsRuntime.Agent.update(__MODULE__, &Map.delete(&1, :failing))

    defp read_failure(read),
      do: SystemsRuntime.Agent.get(__MODULE__, &get_in(&1, [:failing, read]))

    def recent(_group, _conversation, limit) do
      case SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :unreadable)) do
        nil -> {:ok, messages() |> Enum.reverse() |> Enum.take(limit)}
        reason -> {:error, reason}
      end
    end

    def unreadable(reason),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :unreadable, reason))

    def readable, do: SystemsRuntime.Agent.update(__MODULE__, &Map.delete(&1, :unreadable))

    def last(_group, _conversation) do
      case {read_failure(:last), List.last(messages())} do
        {nil, nil} -> {:error, :not_found}
        {nil, message} -> {:ok, message}
        {reason, _} -> {:error, reason}
      end
    end

    def participants(_group, _conversation),
      do: {:ok, SystemsRuntime.Agent.get(__MODULE__, & &1.participants)}

    def turn_ended(_group, _conversation, _seq), do: {:ok, "ready_for_review"}
  end

  defmodule Author do
    @moduledoc "The product's word on who a Task's owner is."
    def identity("usr_ann"), do: {:ok, %{name: "Ann Lee", email: "ann@example.com"}}
    def identity("usr_owner"), do: {:ok, %{name: "Owner", email: "owner@example.com"}}
    def identity(_user), do: {:error, :not_found}
  end

  defmodule Answers do
    @moduledoc "L4ES's next answers to a method (`{status, json}`), given once each before its usual one."
    use Agent

    def start_link(_), do: SystemsRuntime.Agent.start_link(fn -> %{} end, name: __MODULE__)

    def push(method, status, json),
      do:
        SystemsRuntime.Agent.update(
          __MODULE__,
          &Map.update(&1, method, [{status, json}], fn q -> q ++ [{status, json}] end)
        )

    def take(method) do
      SystemsRuntime.Agent.get_and_update(__MODULE__, fn answers ->
        case Map.get(answers, method, []) do
          [next | rest] -> {next, Map.put(answers, method, rest)}
          [] -> {nil, answers}
        end
      end)
    end

    def create_volume(path, attrs) do
      key = {:volume, path <> "/" <> attrs["name"]}

      SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
        if Map.has_key?(state, key) do
          {{409, %{"error" => "A volume named #{attrs["name"]} already exists."}}, state}
        else
          volume = Map.merge(attrs, %{"volume_id" => "volume-id", "state" => "new"})
          {{201, volume}, Map.put(state, key, volume)}
        end
      end)
    end

    def volume(path), do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, {:volume, path}))

    def sandbox(path), do: SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, {:sandbox, path}))

    def save_sandbox(path, attrs) do
      SystemsRuntime.Agent.get_and_update(__MODULE__, fn state ->
        saved = Map.merge(Map.get(state, {:sandbox, path}, %{}), attrs)
        {saved, Map.put(state, {:sandbox, path}, saved)}
      end)
    end

    def delete_sandbox(path),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.delete(&1, {:sandbox, path}))

    # The L4ES workspace's lifecycle: active at epoch 0 until a test or a
    # lifecycle request changes it.
    def workspace(path),
      do:
        SystemsRuntime.Agent.get(
          __MODULE__,
          &Map.get(&1, {:workspace, path}, %{"comma_state" => "active", "comma_epoch" => 0})
        )

    def put_workspace(path, attrs) do
      merged = Map.merge(workspace(path), attrs)
      SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, {:workspace, path}, merged))
    end

    # As L4ES applies a lifecycle action to the workspace and its sandboxes:
    # `{status, json}`.
    def lifecycle(path, %{"action" => action} = body) do
      %{"comma_state" => state, "comma_epoch" => epoch} = ws = workspace(path)
      applied = ws["comma_binding_version"] || 0
      version = body["binding_version"]

      cond do
        is_integer(version) and version < applied ->
          {409,
           %{
             "code" => "stale_binding_version",
             "comma_epoch" => epoch,
             "comma_binding_version" => applied
           }}

        action == "suspend" and state == "retiring" ->
          {409,
           %{
             "code" => "workspace_retired",
             "state" => "retiring",
             "settled" => false,
             "pending_sandboxes" => 1
           }}

        true ->
          {200, apply_lifecycle(path, action, state, epoch, max(version || 0, applied), applied)}
      end
    end

    defp apply_lifecycle(path, action, state, epoch, version, applied) do
      {next, epoch} =
        case {action, state} do
          {"suspend", "active"} -> {"suspended", epoch + 1}
          {"resume", "suspended"} -> {"active", epoch + 1}
          # A newer binding resumed while active: its suspension never came.
          {"resume", "active"} when version > applied -> {"active", epoch + 1}
          {"retire", s} when s not in ["retiring", "retired"] -> {"retired", epoch + 1}
          {_action, s} -> {s, epoch}
        end

      stops? = action == "suspend" or (action == "resume" and version > applied)

      SystemsRuntime.Agent.update(__MODULE__, fn st ->
        st
        |> Map.put({:workspace, path}, %{
          "comma_state" => next,
          "comma_epoch" => epoch,
          "comma_binding_version" => version
        })
        |> Map.new(fn
          {{:sandbox, p} = k, saved} when stops? ->
            if String.starts_with?(p, path <> "/"),
              do: {k, Map.put(saved, "state", "stopped")},
              else: {k, saved}

          other ->
            other
        end)
        |> Map.reject(fn
          {{:sandbox, p}, _saved} -> action == "retire" and String.starts_with?(p, path <> "/")
          _other -> false
        end)
      end)

      %{"state" => next, "comma_epoch" => epoch, "fenced" => stops?, "settled" => true}
    end
  end

  defmodule Station do
    @moduledoc "The sandbox's station: what it is asked, and how it answers `task.status` (`status/1`)."
    use Agent

    def start_link(_), do: SystemsRuntime.Agent.start_link(fn -> %{} end, name: __MODULE__)
    def status(answer), do: status(:default, answer)

    def status(task, answer),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, task, answer))

    def leave_answer(answer),
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :leave_answer, answer))

    def distinct_sessions,
      do: SystemsRuntime.Agent.update(__MODULE__, &Map.put(&1, :distinct_sessions, true))

    def request(_run_id, method, params, _opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:asked, method, params}
      )

      case method do
        "task.invite" ->
          SystemsRuntime.get_env(
            :salix_web,
            :coding_invite_result,
            {:ok,
             %{
               "session" =>
                 if(SystemsRuntime.Agent.get(__MODULE__, & &1[:distinct_sessions]),
                   do: "ember:" <> params["task"],
                   else: "ember:c-1"
                 )
             }}
          )

        "task.put" ->
          {:ok, %{"through" => params["through"]}}

        "task.leave" ->
          answer =
            if params["release_worktree"], do: %{"worktree_released" => true}, else: %{}

          SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, :leave_answer, {:ok, answer}))

        "task.status" ->
          {:ok, SystemsRuntime.Agent.get(__MODULE__, &Map.get(&1, params["task"], &1[:default]))}

        "task.history" ->
          {:ok,
           %{
             "start" => 40,
             "total" => 41,
             "entries" => [%{"kind" => "assistant", "text" => "Made the API faster."}],
             "usage" => %{
               "modelCalls" => 36,
               "inputTokens" => 52_000,
               "cachedTokens" => 1_700_000,
               "outputTokens" => 9_100,
               "model" => nil
             }
           }}

        "task.diff" ->
          {:ok,
           %{
             "base" => "main",
             "branch" => "comma/code",
             "truncated" => false,
             "commits" => [],
             "uncommitted" => false,
             "files" => [
               %{
                 "path" => "lib/api.ex",
                 "status" => "modified",
                 "additions" => 2_470,
                 "deletions" => 876
               },
               %{
                 "path" => "test/api_test.exs",
                 "status" => "added",
                 "additions" => 206,
                 "deletions" => 120
               }
             ]
           }}
      end
    end
  end

  setup do
    SalixWeb.TestSupport.CodingSandboxes.park_left!()

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Coding"})
    {:ok, group} = Salix.Control.Groups.create(%{"name" => "Coding"}, tenant["tenant_id"])

    {:ok, worker} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Worker", "role" => "worker"},
        tenant["tenant_id"]
      )

    start_supervised!(
      {Task,
       [
         %{
           "participant_id" => "ptp_worker",
           "actor_type" => "agent",
           "agent_id" => worker["agent_id"],
           "role_label" => "worker",
           "state" => "active"
         }
       ]}
    )

    start_supervised!(Station)
    test_pid = SystemsRuntime.Proc.self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      # A stop is a POST too: it is told apart as "STOP".
      method = if String.ends_with?(conn.request_path, "/stop"), do: "STOP", else: conn.method

      SystemsRuntime.Proc.send(
        test_pid,
        {:l4es, method, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"),
         if(body == "", do: nil, else: Jason.decode!(body))}
      )

      workspace = List.first(Regex.run(~r{^/api/workspaces/[^/]+}, conn.request_path) || [])
      epoch = Plug.Conn.get_req_header(conn, "x-comma-epoch")

      if epoch != [],
        do: SystemsRuntime.Proc.send(test_pid, {:l4es_epoch, method, conn.request_path, epoch})

      # A GET's answer is its path's: the create asks L4ES several things at once,
      # and an answer for one must not reach another.
      if method == "GET" and SystemsRuntime.get_env(:salix_web, :observe_repo_checkout) do
        SystemsRuntime.Proc.send(test_pid, {:repo_checked_out, SalixStore.Repo.checked_out?()})
      end

      case Answers.take({method, conn.request_path}) ||
             if(method != "GET", do: Answers.take(method)) do
        {200, json} when method == "PATCH" ->
          Answers.save_sandbox(conn.request_path, Map.merge(Jason.decode!(body), json))
          Req.Test.json(conn, json)

        {status, json} ->
          Req.Test.json(Plug.Conn.put_status(conn, status), json)

        nil ->
          write? = method != "GET" and not String.ends_with?(conn.request_path, "/lifecycle")

          case if(workspace && write?, do: fenced(Answers.workspace(workspace), epoch)) do
            nil ->
              default_answer(conn, if(body == "", do: %{}, else: Jason.decode!(body)))

            code ->
              %{"comma_epoch" => current} = Answers.workspace(workspace)
              json = %{"code" => code, "comma_epoch" => current}
              Req.Test.json(Plug.Conn.put_status(conn, 409), json)
          end
      end
    end)

    Req.Test.set_req_test_to_shared()
    start_supervised!(Answers)

    for {key, value} <- [
          l4es: [url: "https://l4es.test", req_options: [plug: {Req.Test, __MODULE__}]],
          l4es_assertion_signer: Signer,
          coding_github: GitHub,
          coding_test_pid: test_pid,
          station_tasks: [conversations: Task, connector: Station]
        ],
        do: SystemsRuntime.put_env(:salix_web, key, value)

    previous = SystemsRuntime.get_env(:salix_store, :compute_workload_credential_secret)

    SystemsRuntime.put_env(
      :salix_store,
      :compute_workload_credential_secret,
      String.duplicate("s", 32)
    )

    on_exit(fn ->
      for key <- [
            :l4es,
            :l4es_assertion_signer,
            :coding_github,
            :coding_test_pid,
            :coding_test_github_token,
            :station_tasks,
            :coding_git_author,
            :coding_members,
            :coding_test_meter_fails,
            :coding_test_meter_lost_acks,
            :coding_test_ledger,
            :vm_authorization_mod
          ],
          do: SystemsRuntime.delete_env(:salix_web, key)

      if previous,
        do: SystemsRuntime.put_env(:salix_store, :compute_workload_credential_secret, previous),
        else: SystemsRuntime.delete_env(:salix_store, :compute_workload_credential_secret)
    end)

    reservation = %{
      tenant_id: tenant["tenant_id"],
      group_id: group["group_id"],
      conversation_id: "cnv_code",
      device_id: Store.device_id("cnv_code"),
      agent_id: worker["agent_id"],
      start: %{
        "requester" => worker["agent_id"] <> "@agents.salix",
        "runtime" => "claude",
        "repo" => %{
          "owner" => "acme",
          "name" => "api",
          "base_ref" => "main",
          "branch" => "comma/code"
        }
      },
      repo: %{"owner" => "acme", "name" => "api", "base_ref" => "main", "branch" => "comma/code"}
    }

    start_supervised!(SalixWeb.L4ESRecent)
    SalixWeb.L4ESRecent.forget(reservation.group_id)
    {:ok, reservation: reservation}
  end

  # As L4ES answers a write naming an epoch (`x-comma-epoch`): one that names
  # none is refused once the workspace has had a lifecycle change.
  defp fenced(%{"comma_epoch" => 0}, []), do: nil
  defp fenced(%{"comma_epoch" => _}, []), do: "workspace_epoch_mismatch"

  defp fenced(%{"comma_state" => state, "comma_epoch" => current}, [epoch]) do
    cond do
      state in ["retiring", "retired"] -> "workspace_retired"
      state == "suspended" -> "workspace_suspended"
      String.to_integer(epoch) != current -> "workspace_epoch_mismatch"
      true -> nil
    end
  end

  defp default_answer(
         %Plug.Conn{method: "POST", path_info: ["api", "workspaces", _, "volumes"]} = conn,
         body
       ) do
    {status, volume} = Answers.create_volume(conn.request_path, body)
    Req.Test.json(Plug.Conn.put_status(conn, status), volume)
  end

  defp default_answer(
         %Plug.Conn{method: "GET", path_info: ["api", "workspaces", _, "volumes", _]} = conn,
         _body
       ) do
    case Answers.volume(conn.request_path) do
      nil -> Req.Test.json(Plug.Conn.put_status(conn, 404), %{})
      volume -> Req.Test.json(conn, volume)
    end
  end

  defp default_answer(conn, body) do
    workspace? = Regex.match?(~r{^/api/workspaces/[^/]+$}, conn.request_path)

    cond do
      workspace? and conn.method == "GET" ->
        Req.Test.json(conn, Answers.workspace(conn.request_path))

      String.ends_with?(conn.request_path, "/lifecycle") ->
        path = String.replace_suffix(conn.request_path, "/lifecycle", "")
        {status, json} = Answers.lifecycle(path, body)
        Req.Test.json(Plug.Conn.put_status(conn, status), json)

      true ->
        default_sandbox_answer(conn, body)
    end
  end

  defp default_sandbox_answer(conn, body) do
    case if(String.ends_with?(conn.request_path, "/stop"), do: "STOP", else: conn.method) do
      "POST" ->
        # As L4ES answers: 201 for a sandbox made now, 200 for one that
        # exists (a stopped one started again from its disk).
        status =
          if body["name"] && String.ends_with?(conn.request_path, "/sandboxes") do
            path = conn.request_path <> "/" <> body["name"]
            existed? = Answers.sandbox(path) != nil
            Answers.save_sandbox(path, body)
            if existed?, do: 200, else: 201
          else
            201
          end

        Req.Test.json(Plug.Conn.put_status(conn, status), %{"state" => "scheduled"})

      "GET" ->
        case Answers.sandbox(conn.request_path) do
          nil ->
            Req.Test.json(Plug.Conn.put_status(conn, 404), %{})

          saved ->
            Req.Test.json(
              conn,
              saved |> Map.put("state", "running") |> Map.put_new("github_pending", false)
            )
        end

      "PATCH" ->
        Req.Test.json(
          conn,
          Answers.save_sandbox(conn.request_path, Map.put_new(body, "github_pending", false))
        )

      "DELETE" ->
        Answers.delete_sandbox(conn.request_path)
        Req.Test.json(conn, %{"github_pending" => false})

      method when method in ["PUT", "STOP"] ->
        Req.Test.json(conn, %{"github_pending" => false})
    end
  end

  # The Task's sandbox in L4ES; a stopped one keeps its name as its disk's.
  defp sandbox_path(r) do
    spec = workload(r).spec
    "/api/workspaces/comma:#{r.group_id}/sandboxes/#{spec["sandbox"] || spec["disk"]}"
  end

  defp workload(r) do
    {:ok, w} = Store.get_by_conversation(r.tenant_id, r.conversation_id)
    w
  end

  # The sandbox metrics' events, sent to the test as they are emitted.
  defp watch_telemetry! do
    pid = SystemsRuntime.Proc.self()
    handler = "coding-sandboxes-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler,
        [@start, @end_event, @records, @oldest_starting],
        fn event, measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:telemetry, event, measurements, metadata})
        end,
        pid
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp drain_telemetry do
    receive do
      {:telemetry, _, _, _} -> drain_telemetry()
    after
      0 -> :ok
    end
  end

  defp due!(r) do
    _ = if pid = Process.whereis(CodingSandboxes), do: :sys.get_state(pid)
    w = workload(r)
    {:ok, _} = Store.update(w.id, fn w -> {:ok, Map.put(w.spec, "next_check_at", "0")} end)
    CodingSandboxes.check_due()
    workload(r)
  end

  # The sandbox's station connects; with `task_models`, it says which models it runs per runtime.
  defp connect!(r, task_models \\ nil), do: CodingSandboxes.connected(register!(r, task_models))

  # Its connection is registered, as the socket registers it before the station
  # is sent its accounts and the Workload is marked ready.
  defp register!(r, task_models \\ nil) do
    spec = workload(r).spec
    transport = spec["transport_id"]

    meta = %{
      "tenant_id" => r.tenant_id,
      "group_id" => r.group_id,
      "device_id" => r.device_id,
      "connector_id" => spec["connector_id"],
      "workload_id" => workload(r).id,
      "workload_generation" => workload(r).generation,
      "name" => "Coding sandbox"
    }

    meta =
      if task_models,
        do: Map.put(meta, "capabilities", %{"tasks" => 2, "task_models" => task_models}),
        else: meta

    {:ok, ^transport, record} = Registry.connect("test-node", meta, transport_id: transport)

    %{
      tenant_id: r.tenant_id,
      group_id: r.group_id,
      device_id: r.device_id,
      connector_run_id: record["connector_run_id"],
      workload_id: workload(r).id,
      workload_generation: workload(r).generation
    }
  end

  defp router_task!(r) do
    id = SalixStore.Ids.new_conversation_id()
    r = %{r | conversation_id: id, device_id: Store.device_id(id)}

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => r.group_id, "name" => "Router", "role" => "router"},
        r.tenant_id
      )

    {:ok, _} = Salix.Control.Groups.update(r.group_id, %{"router_agent_id" => router["agent_id"]})

    {:ok, seed} =
      SalixIM.ConversationSeedInput.prepare(r.group_id, r.conversation_id, %{
        "messages" => [],
        "conversation" => %{
          "kind" => "agent_task",
          "runs_on" => %{"kind" => "sandbox", "device_id" => r.device_id},
          "repo" => r.repo,
          "participants" => [
            %{"actor_type" => "agent", "agent_id" => router["agent_id"], "role_label" => "router"}
          ]
        }
      })

    {:ok, _} =
      SalixIM.ConversationServer.seed_group_conversation_transcript(
        r.group_id,
        r.conversation_id,
        seed
      )

    SystemsRuntime.put_env(:salix_im, :task_stations_mod, SalixWeb.StationTasks)
    {router["agent_id"], r}
  end

  defp update_github(router, r, github) do
    SalixIM.Provider.call_api(router, "internal", "internal.task.update", %{
      "connect_id" => "internal",
      "params" => %{"conversation_id" => r.conversation_id, "github" => github}
    })
  end

  defmodule ProductTasks do
    @moduledoc "The fake Tasks (`Task`), but a Task conversation is the one Salix holds."
    for {name, arity} <- Task.__info__(:functions),
        name not in [:task, :child_spec, :start_link] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Task.unquote(name)(unquote_splicing(args))
    end

    # A test may write the Task's owner afterwards, as an update could.
    def task(group, conversation) do
      with {:ok, task} <- SalixWeb.StationTasks.Conversations.task(group, conversation) do
        case SystemsRuntime.get_env(:salix_web, :coding_test_task_owner) do
          nil -> {:ok, task}
          owner -> {:ok, Map.put(task, "owner_user_id", owner)}
        end
      end
    end
  end

  defmodule SharedMembers do
    @moduledoc false
    def role(_tenant, _group, "usr_member"), do: {:ok, "member"}
    def role(_tenant, _group, "usr_viewer"), do: {:ok, "viewer"}
    def role(_tenant, _group, "usr_plain"), do: {:ok, "user"}

    # An admin who manages the Group's stations, until a test demotes them.
    def role(_tenant, _group, "usr_admin") do
      if SystemsRuntime.get_env(:salix_web, :coding_test_admin_demoted, false),
        do: {:ok, "user"},
        else: {:ok, "admin"}
    end

    def role(_tenant, _group, _user), do: :none
    def read_only_role?(role), do: role == "viewer"
    def manager_role?(role), do: role in ["member", "admin"]

    # The Group's organization quotas are its own tenant's, unless a test says.
    def canonical_quota_tenant(tenant, group) do
      case SystemsRuntime.get_env(:salix_web, :coding_test_quota_tenants, %{}) do
        %{^group => :raise} -> raise "the product store did not answer"
        %{^group => answer} -> answer
        _ -> {:ok, tenant}
      end
    end

    def personal_sandbox_owner?(tenant, group, user) do
      SystemsRuntime.get_env(:salix_web, :coding_test_owner_admitted, true) and
        role(tenant, group, user) == {:ok, "member"}
    end
  end

  defp shared_member!(r) do
    previous = SystemsRuntime.get_env(:salix_store, :station_members, [])
    SystemsRuntime.put_env(:salix_store, :station_members, [SharedMembers])
    on_exit(fn -> SystemsRuntime.put_env(:salix_store, :station_members, previous) end)

    %{
      r
      | device_id: Store.device_id(Store.member_key(r.group_id, "usr_member"))
    }
    |> Map.put(:member_user_id, "usr_member")
  end

  defp shared_repo(r, conversation, name, branch) do
    repo = %{"owner" => "acme", "name" => name, "base_ref" => "main", "branch" => branch}
    %{r | conversation_id: conversation, repo: repo, start: Map.put(r.start, "repo", repo)}
  end

  test "a plain Task starts an empty proxy and two coding Tasks hot attach with isolated grants and facts",
       %{reservation: r} do
    Station.distinct_sessions()
    plain_id = SalixStore.Ids.new_conversation_id()
    a_id = SalixStore.Ids.new_conversation_id()
    b_id = SalixStore.Ids.new_conversation_id()

    plain =
      shared_member!(%{
        r
        | conversation_id: plain_id,
          repo: nil,
          start: Map.delete(r.start, "repo")
      })

    a = shared_repo(plain, a_id, "api", "comma/a")
    b = shared_repo(plain, b_id, "web", "comma/b")
    assert :ok = CodingSandboxes.reserve(plain)
    assert %{generation: 1} = first = due!(plain)

    path = sandbox_path(plain)

    assert %{
             "github" => %{"repos" => %{}, "push_refs" => []},
             "metadata" => %{"comma_owner_user_id" => "usr_member"}
           } = Answers.sandbox(path)

    assert :ok = connect!(plain)
    due!(plain)
    assert_received {:asked, "task.invite", %{"task" => ^plain_id}}

    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    assert_received {:l4es, "PUT", _, _, %{"token" => "ghu_group_token"}}
    assert_received {:asked, "task.invite", %{"task" => ^a_id}}
    empty = %{"repos" => %{}, "push_refs" => []}
    assert_received {:l4es, "PATCH", ^path, _, %{"github" => ^empty}}

    assert_received {:l4es, "PATCH", ^path, _,
                     %{"github" => %{"repo_push_refs" => %{"acme/api" => _}}}}

    assert :ok = CodingSandboxes.reserve(b)
    Answers.push("PATCH", 200, %{"github_pending" => true})
    due!(b)
    assert_received {:l4es, "PATCH", ^path, _, %{"github" => both_grants}}
    refute_received {:asked, "task.invite", %{"task" => ^b_id}}

    assert {:error, :sandbox_github_pending} =
             StationTasks.invite_with_run(%{
               tenant_id: b.tenant_id,
               group_id: b.group_id,
               device_id: b.device_id,
               conversation_id: b_id,
               start: b.start
             })

    refute_received {:asked, "task.invite", %{"task" => ^b_id}}
    Answers.save_sandbox(path, %{"github" => both_grants, "github_pending" => false})

    assert {:ok, _} =
             Store.update(Store.task_ref(workload(b)), fn w ->
               {:ok, Map.put(w.spec, "next_check_at", "0")}
             end)

    due!(b)
    assert_received {:asked, "task.invite", %{"task" => ^b_id}}

    for task <- [plain, a, b] do
      assert %{id: id, generation: 1, allocation_id: allocation_id} = workload(task)
      assert {id, allocation_id} == {first.id, first.allocation_id}
    end

    assert Answers.sandbox(path)["github"] == %{
             "repos" => %{"acme/api" => "write", "acme/web" => "write"},
             "push_refs" => [],
             "repo_push_refs" => %{
               "acme/api" => ["refs/heads/comma/a"],
               "acme/web" => ["refs/heads/comma/b"]
             }
           }

    at = SystemsClock.utc_now()

    :ok =
      CodingSandboxes.remember(
        a.tenant_id,
        a.conversation_id,
        %{"changes" => {:ok, %{"additions" => 7}}},
        at
      )

    :ok =
      CodingSandboxes.remember(
        b.tenant_id,
        b.conversation_id,
        %{"changes" => {:ok, %{"additions" => 4}}},
        at
      )

    assert get_in(workload(a).spec, ["facts", "changes", "value", "additions"]) == 7
    assert get_in(workload(b).spec, ["facts", "changes", "value", "additions"]) == 4

    Task.set_status(a.conversation_id, "cancelled")
    assert :ok = CodingSandboxes.task_status(a.group_id, a.conversation_id, "cancelled")
    due!(b)
    assert workload(a).spec["state"] == "ended"
    assert workload(b).spec["state"] == "ready"

    assert Answers.sandbox(path)["github"]["repo_push_refs"] == %{
             "acme/web" => ["refs/heads/comma/b"]
           }

    refute_received {:l4es, "STOP", _, _, _}
  end

  test "the shared GitHub grant removes remote refs even if Cue missed the previous PATCH receipt",
       %{reservation: r} do
    plain = plain_shared!(r)
    a = shared_repo(plain, plain.conversation_id, "api", "feature/a")
    b = shared_repo(plain, SalixStore.Ids.new_conversation_id(), "api", "feature/b")
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert :ok = CodingSandboxes.reserve(b)

    path = sandbox_path(a)
    local = workload(a).spec["github_grant"]

    changed =
      put_in(local, ["repo_push_refs", "acme/api"], [
        "refs/heads/feature/a",
        "refs/heads/feature/b"
      ])

    Answers.save_sandbox(path, %{"github" => changed, "github_pending" => false})
    Task.set_status(b.conversation_id, "cancelled")
    CodingSandboxes.task_status(b.group_id, b.conversation_id, "cancelled")
    assert due!(b).spec["attachment_status"] == "ended"
    assert workload(a).spec["github_grant"] == local
    assert Answers.sandbox(path)["github"] == local
  end

  test "a rejected shared GitHub ACL fails and notifies the Task once",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)

    path = sandbox_path(plain)
    Answers.push({"PATCH", path}, 400, %{"error" => "Invalid GitHub ACL."})

    assert due!(a).spec["attachment_status"] == "failed"
    refute_received {:asked, "task.invite", %{"task" => ^id}}
    due!(plain)

    assert [_notice] =
             Enum.filter(Task.messages(), &String.contains?(&1["content"], "HTTP 400"))

    assert workload(plain).spec["state"] == "ready"
  end

  test "pending GitHub permissions expire without disturbing the other shared Task",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)
    path = sandbox_path(plain)
    Answers.push({"PATCH", path}, 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "active"
    assert is_binary(workload(a).spec["github_wait_at"])

    SystemsClock.advance(301_000)
    assert {:ok, _} = Registry.heartbeat(workload(plain).spec["connector_run_id"])
    Answers.save_sandbox(path, %{"github_pending" => true})
    # Token refresh also reports the outstanding proxy update.
    Answers.push("PUT", 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "failed"
    refute_received {:asked, "task.invite", %{"task" => ^id}}

    assert [_notice] =
             Enum.filter(Task.messages(), &String.contains?(&1["content"], "start deadline"))

    assert workload(plain).spec["state"] == "ready"
  end

  test "a shared Task retrying after GitHub deadline or carrier loss gets a fresh GitHub wait budget",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)
    path = sandbox_path(plain)
    Answers.push({"PATCH", path}, 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "active"
    first_wait = workload(a).spec["github_wait_at"]
    assert is_binary(first_wait)

    # 1. Timeout fails the attachment and clears github_wait_at.
    SystemsClock.advance(301_000)
    assert {:ok, _} = Registry.heartbeat(workload(plain).spec["connector_run_id"])
    Answers.save_sandbox(path, %{"github_pending" => true})
    Answers.push("PUT", 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "failed"
    assert workload(a).spec["github_wait_at"] == nil

    # 2. Even if an older row still carries a stale github_wait_at, reopening via task_status
    # resets the wait budget instead of expiring on the first check.
    assert {:ok, _} =
             Store.update(Store.task_ref(workload(a)), fn live ->
               {:ok, Map.put(live.spec, "github_wait_at", first_wait)}
             end)

    assert {:ok, _} =
             Task.append(a.group_id, id, nil, %{
               "kind" => "message",
               "actor_type" => "user",
               "content" => "reopen and retry",
               "client_request_id" => "user-reopen-1"
             })

    assert :ok = CodingSandboxes.task_status(a.group_id, id, "active")
    assert workload(a).spec["attachment_status"] == "reopening"
    assert workload(a).spec["github_wait_at"] == nil

    SystemsClock.advance(301_000)
    assert {:ok, _} = Registry.heartbeat(workload(plain).spec["connector_run_id"])
    Answers.save_sandbox(path, %{"github_pending" => true})
    Answers.push("PUT", 200, %{"github_pending" => true})
    Answers.push({"PATCH", path}, 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "active"
    second_wait = workload(a).spec["github_wait_at"]
    assert is_binary(second_wait) and second_wait != first_wait

    # 3. Carrier loss moves the waiting task to idle and clears github_wait_at;
    # waking from idle after >5 minutes must not immediately expire.
    assert {:ok, _} =
             Store.update(Store.task_ref(workload(a)), fn live ->
               {:ok, Map.put(live.spec, "github_wait_at", first_wait)}
             end)

    Answers.push({"GET", path}, 404, %{})
    assert due!(plain).spec["state"] == "lost"
    assert due!(a).spec["attachment_status"] == "idle"
    assert workload(a).spec["github_wait_at"] == nil

    # Also test waking directly from idle if an older row still held a stale github_wait_at.
    assert {:ok, _} =
             Store.update(Store.task_ref(workload(a)), fn live ->
               {:ok, Map.put(live.spec, "github_wait_at", first_wait)}
             end)

    assert {:ok, _} =
             Task.append(a.group_id, id, nil, %{
               "kind" => "message",
               "actor_type" => "user",
               "content" => "wake after carrier loss",
               "client_request_id" => "user-wake-1"
             })

    SystemsClock.advance(301_000)
    assert :ok = CodingSandboxes.appended(a.group_id, id)
    assert workload(a).spec["attachment_status"] == "active"
    assert workload(a).spec["github_wait_at"] == nil

    # Restart carrier after loss and verify the first pending check starts a fresh wait budget
    # instead of immediately expiring against the stale timestamp.
    assert due!(a).spec["state"] == "starting"
    assert due!(a).spec["state"] == "starting"
    connect!(a)
    next_path = sandbox_path(a)
    Answers.save_sandbox(next_path, %{"github_pending" => true})
    Answers.push("PUT", 200, %{"github_pending" => true})
    Answers.push({"PATCH", next_path}, 200, %{"github_pending" => true})
    assert due!(a).spec["attachment_status"] == "active"
    third_wait = workload(a).spec["github_wait_at"]
    assert is_binary(third_wait) and third_wait != first_wait and third_wait != second_wait
  end

  test "a shared Task fails fast when the Workspace has no GitHub account connected",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    SystemsRuntime.put_env(:salix_web, :coding_github, NoGitHub)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)

    assert due!(a).spec["attachment_status"] == "failed"
    assert workload(a).spec["github_wait_at"] == nil
    refute_received {:asked, "task.invite", %{"task" => ^id}}

    assert [_notice] =
             Enum.filter(
               Task.messages(),
               &String.contains?(&1["content"], "no GitHub account connected")
             )

    refute Enum.any?(Task.messages(), &String.contains?(&1["content"], "start deadline"))
    assert workload(plain).spec["state"] == "ready"
  end

  test "a shared Task fails fast when the Workspace GitHub connection needs reauthorization",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    SystemsRuntime.put_env(:salix_web, :coding_github, ReauthGitHub)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)

    assert due!(a).spec["attachment_status"] == "failed"
    assert workload(a).spec["github_wait_at"] == nil
    refute_received {:asked, "task.invite", %{"task" => ^id}}

    assert [_notice] =
             Enum.filter(
               Task.messages(),
               &String.contains?(&1["content"], "needs signing in again")
             )

    refute Enum.any?(Task.messages(), &String.contains?(&1["content"], "start deadline"))
    assert workload(plain).spec["state"] == "ready"
  end

  test "a shared Task keeps waiting on transient GitHub credential unavailability",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    SystemsRuntime.put_env(:salix_web, :coding_github, UnavailableGitHub)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)

    assert due!(a).spec["attachment_status"] == "active"
    assert is_binary(workload(a).spec["github_wait_at"])
    refute_received {:asked, "task.invite", %{"task" => ^id}}
    assert Task.messages() == []
    assert workload(plain).spec["state"] == "ready"
  end

  test "a shared Task failing again on the same carrier generation after a reply posts a fresh notice",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    SystemsRuntime.put_env(:salix_web, :coding_github, NoGitHub)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    assert :ok = CodingSandboxes.reserve(a)
    first_gen = workload(plain).generation

    assert due!(a).spec["attachment_status"] == "failed"

    first_notices =
      Enum.filter(
        Task.messages(),
        &String.contains?(&1["content"], "no GitHub account connected")
      )

    assert length(first_notices) == 1

    # Reply retries on the same carrier generation (plain keeps carrier alive).
    assert {:ok, _} =
             Task.append(a.group_id, id, nil, %{
               "kind" => "message",
               "actor_type" => "user",
               "content" => "retry please",
               "client_request_id" => "user-retry-1"
             })

    assert :ok = CodingSandboxes.appended(a.group_id, id)
    assert due!(a).spec["attachment_status"] == "failed"
    assert workload(plain).generation == first_gen

    second_notices =
      Enum.filter(
        Task.messages(),
        &String.contains?(&1["content"], "no GitHub account connected")
      )

    assert length(second_notices) == 2
  end

  test "a shared check does not hold a DB connection while calling L4ES", %{reservation: r} do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)

    SystemsRuntime.put_env(:salix_web, :observe_repo_checkout, true)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :observe_repo_checkout) end)

    assert due!(a).spec["invited"] == true
    assert_received {:repo_checked_out, false}
    refute_received {:repo_checked_out, true}
  end

  test "only authenticated product creates reuse a member sandbox at the workspace limit",
       %{reservation: r} do
    %{r: r, router: router} = worker_in_task!(r)
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    assert {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, 1)
    on_exit(fn -> SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, nil) end)

    attrs = %{
      "content" => "Run a build",
      "client_request_id" => "at-capacity",
      "runs_on" => %{"kind" => "sandbox"},
      "owner_user_id" => "usr_member"
    }

    assert {:error, _} = SalixIM.TaskPlacement.create_task_conversation(r.group_id, router, attrs)

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.TaskPlacement.create_task_conversation(r.group_id, router, attrs, %{
               requester_user_id: "usr_member"
             })

    assert %{id: carrier} = workload(%{a | conversation_id: id})
    assert carrier == workload(a).id
    assert Store.live_count(r.tenant_id, r.group_id) == 1

    assert {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, 2)

    assert {:ok, %{"conversation_id" => isolated_id}} =
             SalixIM.TaskPlacement.create_task_conversation(
               r.group_id,
               router,
               Map.put(attrs, "client_request_id", "without-creator")
             )

    assert %{kind: "coding_sandbox"} = workload(%{a | conversation_id: isolated_id})
  end

  test "shared terminal links are returned only to the sandbox owner", %{reservation: r} do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    task = a.conversation_id
    assert %{^task => _url} = CodingSandboxes.terminal_urls(r.group_id, [task], "usr_member")
    assert %{} == CodingSandboxes.terminal_urls(r.group_id, [task], "usr_other")
    assert %{} == CodingSandboxes.terminal_urls(r.group_id, [task])
  end

  test "an interrupted station detach keeps ending and revokes GitHub before it retries",
       %{reservation: r} do
    a = plain_shared!(r)
    id = SalixStore.Ids.new_conversation_id()
    b = shared_repo(a, id, "api", "comma/ending")
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)
    due!(a)

    Task.set_status(id, "cancelled")
    Station.leave_answer({:error, :timeout})
    CodingSandboxes.task_status(b.group_id, id, "cancelled")
    assert due!(b).spec["attachment_status"] == "ending"
    assert {:ok, [_]} = SalixStore.StationTaskSessions.of_task(b.group_id, id)
    assert get_in(Answers.sandbox(sandbox_path(a)), ["github", "repos"]) == %{}

    Station.leave_answer({:ok, %{"worktree_released" => true}})
    SystemsClock.advance(30_001)
    assert %{spec: %{"attachment_status" => "ended", "worktree_released" => true}} = due!(b)
    assert {:ok, []} = SalixStore.StationTaskSessions.of_task(b.group_id, id)
    assert workload(a).spec["state"] == "ready"
    next = SalixStore.Ids.new_conversation_id()
    assert Store.task_device(a.tenant_id, a.group_id, next, "usr_member", b.repo) == a.device_id
  end

  test "a Station leave without confirmed branch release isolates the next Task",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    for {reply, index} <- Enum.with_index([%{}, %{"worktree_released" => false}]) do
      id = SalixStore.Ids.new_conversation_id()
      a = shared_repo(plain, id, "api", "feature/unconfirmed-#{index}")
      assert :ok = CodingSandboxes.reserve(a)
      due!(a)
      assert_received {:asked, "task.invite", %{"task" => ^id}}

      Station.leave_answer({:ok, reply})
      Task.set_status(id, "completed")
      CodingSandboxes.task_status(a.group_id, id, "completed")
      assert due!(a).spec["attachment_status"] == "ended"
      next = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
      assert {:ok, reserved} = CodingSandboxes.reserve(Map.put(next, :return_device, true))
      assert reserved != a.device_id
      assert workload(a).spec["worktree_released"] == false

      assert_received {:asked, "task.leave",
                       %{"task" => ^id, "release_worktree" => true, "repo" => repo}}

      assert repo == Map.take(a.repo, ~w(owner name branch))
    end
  end

  test "completion while a shared machine is stopped leaves the old branch unconfirmed",
       %{reservation: r} do
    plain = plain_shared!(r)
    id = plain.conversation_id
    a = shared_repo(plain, id, "api", "feature/retained")
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}

    Task.set_status(id, "ready_for_review")
    Station.status(id, %{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    CodingSandboxes.task_status(a.group_id, id, "ready_for_review")
    assert %{spec: %{"state" => "stopped", "disk" => disk}} = stopped = due!(a)
    assert {:ok, _} = Registry.mark_disconnected(stopped.spec["connector_run_id"])

    Task.set_status(id, "completed")
    CodingSandboxes.task_status(a.group_id, id, "completed")
    assert %{spec: %{"attachment_status" => "ended"}} = due!(a)
    refute_received {:asked, "task.leave", _}

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert {:ok, reserved} = CodingSandboxes.reserve(Map.put(b, :return_device, true))
    assert reserved != a.device_id
    assert workload(a).spec["worktree_released"] == false
    assert workload(b).kind == "coding_sandbox"

    c = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "feature/other")
    assert {:ok, reused} = CodingSandboxes.reserve(Map.put(c, :return_device, true))
    assert reused == a.device_id

    # Remake records the new disk name after L4ES accepts deletion of the old disk.
    assert {:ok, _} =
             Store.update(stopped.id, &{:ok, Map.put(&1.spec, "disk", disk <> "-replacement")})

    next = SalixStore.Ids.new_conversation_id()
    assert Store.task_device(a.tenant_id, a.group_id, next, "usr_member", a.repo) == a.device_id
  end

  test "five online Station leave errors end the attachment without reusing its branch", %{
    reservation: r
  } do
    plain = plain_shared!(r)
    id = plain.conversation_id
    a = shared_repo(plain, id, "api", "feature/unreleased")
    c = shared_repo(plain, SalixStore.Ids.new_conversation_id(), "web", "feature/other")
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(c)
    due!(a)
    connect!(a)
    due!(a)

    Task.set_status(id, "cancelled")
    Station.leave_answer({:error, :timeout})
    CodingSandboxes.task_status(a.group_id, id, "cancelled")

    for _ <- 1..4 do
      assert due!(a).spec["attachment_status"] == "ending"
      SystemsClock.advance(30_001)
    end

    assert %{spec: %{"attachment_status" => "ended"}} = due!(a)
    assert {:ok, []} = SalixStore.StationTaskSessions.of_task(a.group_id, id)

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert {:ok, reserved} = CodingSandboxes.reserve(Map.put(b, :return_device, true))
    assert reserved != a.device_id
    assert workload(a).spec["worktree_released"] == false
    assert workload(c).spec["state"] == "ready"
    assert Answers.sandbox(sandbox_path(c))["github"]["repos"] == %{"acme/web" => "write"}
  end

  test "shared ACL merging preserves exact exceptions to wildcard access" do
    alias SalixStore.CodingSandboxes.GitHubACL, as: ACL

    grant = fn acl ->
      assert {:ok, validated} = ACL.validate(acl)
      validated
    end

    read_all = grant.(%{"repos" => %{"acme/*" => "read"}})
    api = grant.(%{"repos" => %{"acme/api" => "write"}, "push_refs" => ["refs/heads/a"]})

    assert ACL.merge([read_all, api]) == %{
             "repos" => %{"acme/*" => "read", "acme/api" => "write"},
             "push_refs" => [],
             "repo_push_refs" => %{"acme/api" => ["refs/heads/a"]}
           }

    wildcard =
      grant.(%{
        "repos" => %{"acme/*" => "write", "acme/secret" => "read"},
        "repo_push_refs" => %{"acme/api" => []}
      })

    web = grant.(%{"repos" => %{"acme/web" => "write"}, "push_refs" => ["refs/heads/b"]})
    merged = ACL.merge([wildcard, web])
    assert merged["repos"]["acme/secret"] == "read"
    assert merged["repo_push_refs"]["acme/api"] == []
    assert merged["repo_push_refs"]["acme/*"] == ["refs/**"]

    refute ACL.includes?(ACL.merge([api]), grant.(%{"repos" => %{"acme/api" => "write"}}))
    assert ACL.includes?(ACL.merge([api]), grant.(%{"repos" => %{"acme/api" => "read"}}))
  end

  test "an expired shared claim cannot renew or release its successor", %{reservation: r} do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    id = workload(a).id

    {:ok, [first]} = Store.claim_due(1, 120_000)
    assert first.id == id
    SystemsClock.advance(121_000)

    {:ok, [second]} = Store.claim_due(1, 120_000)
    assert second.id == id
    assert second.spec["check_claim"] != first.spec["check_claim"]
    assert {:error, :stale_check} = Store.renew_check(first, 120_000)
    assert {:error, :stale_check} = Store.release_check(first)
    assert {:ok, live} = Store.get(id)
    assert live.spec["check_claim"] == second.spec["check_claim"]
    assert {:ok, _} = Store.release_check(second)
  end

  test "a shared Task can replace its GitHub fragment without changing another Task's grant",
       %{reservation: r} do
    {router, r} = router_task!(r)
    a = shared_member!(r)
    b = shared_repo(a, SalixStore.Ids.new_conversation_id(), "other", "comma/b")
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)
    due!(a)

    grant = %{
      "repos" => %{"ACME/docs" => "write", "acme/other" => "read"},
      "graphql" => "all",
      "anonymous" => false,
      "user" => true
    }

    assert {:ok, %{"github" => ^grant, "next_action" => receipt}} =
             update_github(router, a, grant)

    assert receipt =~ "queues the merged ACL"
    due!(a)

    assert %{
             "repos" => %{"acme/docs" => "write", "acme/other" => "write"},
             "push_refs" => [],
             "repo_push_refs" => %{
               "acme/docs" => ["refs/**"],
               "acme/other" => ["refs/heads/comma/b"]
             },
             "graphql" => "all",
             "user" => true
           } = Answers.sandbox(sandbox_path(a))["github"]

    assert {:ok, %{"github" => false}} = update_github(router, a, false)
    due!(a)
    assert Answers.sandbox(sandbox_path(a))["github"]["repos"] == %{"acme/other" => "write"}
  end

  test "a task in review cannot stop a shared carrier with an active attachment",
       %{reservation: r} do
    Station.distinct_sessions()

    a =
      shared_member!(%{
        r
        | conversation_id: SalixStore.Ids.new_conversation_id(),
          repo: nil,
          start: Map.delete(r.start, "repo")
      })

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    Answers.put_workspace(workspace_path(a), %{"comma_epoch" => 2})
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)
    due!(a)
    path = sandbox_path(a)
    sandboxes = "/api/workspaces/comma:#{a.group_id}/sandboxes"
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => _}}
    refute_received {:l4es, "POST", ^sandboxes, _, %{"name" => _}}

    Task.set_status(a.conversation_id, "ready_for_review")
    Station.status(a.conversation_id, %{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    Station.status(b.conversation_id, %{"state" => "idle", "pending" => 0, "for_ms" => 180_000})

    for task <- [a, b],
        do: CodingSandboxes.task_status(task.group_id, task.conversation_id, "ready_for_review")

    due!(a)
    assert workload(a).spec["attachment_status"] == "idle"
    assert workload(b).spec["attachment_status"] == "active"
    refute_received {:l4es, "STOP", _, _, _}

    Station.status(b.conversation_id, %{"state" => "idle", "pending" => 0, "for_ms" => 7_200_000})
    CodingSandboxes.task_status(b.group_id, b.conversation_id, "ready_for_review")
    Answers.push("STOP", 503, %{"error" => "retry"})
    assert %{"state" => "stopped", "leftover" => [%{"epoch" => 2}]} = due!(b).spec
    assert_received {:l4es, "STOP", stop_path, _, _}
    assert stop_path == path <> "/stop"
    assert_received {:l4es_epoch, "STOP", ^stop_path, ["2"]}
    assert due!(b).spec["leftover"] == []
    assert_received {:l4es_epoch, "STOP", ^stop_path, ["2"]}
  end

  test "a lost shared carrier informs each active Task once",
       %{reservation: r} do
    Station.distinct_sessions()

    a =
      shared_member!(%{
        r
        | conversation_id: SalixStore.Ids.new_conversation_id(),
          repo: nil,
          start: Map.delete(r.start, "repo")
      })

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)
    due!(a)

    path = sandbox_path(a)
    Answers.push({"GET", path}, 200, %{"state" => "lost"})
    assert due!(a).spec["state"] == "lost"
    due!(a)
    due!(b)

    notices =
      Enum.filter(Task.messages(), &String.contains?(&1["content"], "stopped unexpectedly"))

    assert length(notices) == 2
    assert Enum.uniq_by(notices, & &1["client_request_id"]) == notices
    assert workload(a).spec["state"] == "lost"
    assert workload(b).spec["state"] == "lost"
  end

  test "giving a Task with nothing new does not wake a lost shared carrier before its notice",
       %{reservation: r} do
    Station.distinct_sessions()

    a =
      shared_member!(%{
        r
        | conversation_id: SalixStore.Ids.new_conversation_id(),
          repo: nil,
          start: Map.delete(r.start, "repo")
      })

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)
    due!(a)
    settle()

    path = sandbox_path(a)
    Answers.push({"GET", path}, 200, %{"state" => "lost"})
    assert due!(a).spec["state"] == "lost"

    :ok = StationTasks.give(a.group_id, a.conversation_id, a.device_id)
    settle()

    due!(a)
    due!(b)

    notices =
      Enum.filter(Task.messages(), &String.contains?(&1["content"], "stopped unexpectedly"))

    assert length(notices) == 2
    assert workload(a).generation == 1
    assert workload(a).spec["state"] == "lost"
    assert workload(b).spec["state"] == "lost"
  end

  test "a Salix start wakes no stopped shared sandbox whose station had all of the Task",
       %{reservation: r} do
    a = plain_shared!(r)
    id = a.conversation_id
    sandboxes = "/api/workspaces/comma:#{a.group_id}/sandboxes"

    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    run_id = workload(a).spec["connector_run_id"]
    due!(a)
    settle()
    assert_received {:l4es, "POST", ^sandboxes, _, _}

    reply!(a, "Make the API faster")
    :ok = StationTasks.appended(a.group_id, id)
    settle()
    assert_received {:asked, "task.put", %{"through" => 1}}

    view = %{tenant_id: a.tenant_id, group_id: a.group_id, device_id: a.device_id}

    assert {:ok, %{"seq" => 2}} =
             StationTasks.post(view, %{
               "task" => id,
               "session" => "ember:" <> id,
               "text" => "Made the API faster.",
               "key" => "k1",
               "declared" => "all_done"
             })

    :ok = StationTasks.appended(a.group_id, id)
    settle()
    assert_received {:asked, "task.put", %{"through" => 2}}

    Task.set_status(id, "ready_for_review")
    Station.status(id, %{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    SystemsClock.advance(180_000)
    CodingSandboxes.task_status(a.group_id, id, "ready_for_review")
    assert due!(a).spec["state"] == "stopped"
    {:ok, _device} = Registry.mark_disconnected(run_id)

    forget_other_groups_sessions!(a.group_id)
    :ok = StationTasks.give_all()
    settle()
    due!(a)
    assert workload(a).generation == 1
    assert workload(a).spec["state"] == "stopped"
    refute_received {:l4es, "POST", ^sandboxes, _, _}

    Task.set_status(id, "active")
    reply!(a, "Now the docs")
    :ok = StationTasks.give_all()
    settle()
    due!(a)
    assert workload(a).generation == 2
  end

  # `StationTasks.give_all/0` gives every station Session in the database.
  # Tests do not empty the database between them, so it would also start a
  # giver for each Session that earlier tests left. With enough of them they
  # use up the shared sandbox connection and this test's giver fails to check
  # it out. Only this test's Group is kept.
  defp forget_other_groups_sessions!(group) do
    SalixStore.Repo.query!("DELETE FROM station_task_sessions WHERE group_id <> $1", [group])
  end

  defp plain_shared!(r) do
    Station.distinct_sessions()

    shared_member!(%{
      r
      | conversation_id: SalixStore.Ids.new_conversation_id(),
        repo: nil,
        start: Map.delete(r.start, "repo")
    })
  end

  test "an idle member sandbox wakes with its existing volume", %{reservation: r} do
    a = plain_shared!(r)
    id = a.conversation_id
    volumes = "/api/workspaces/comma:#{a.group_id}/volumes"
    sandboxes = "/api/workspaces/comma:#{a.group_id}/sandboxes"
    Answers.put_workspace(workspace_path(a), %{"comma_epoch" => 7})

    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    assert_received {:l4es, "POST", ^volumes, _, %{"name" => volume}}
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => name, "volume" => ^volume}}
    assert_received {:l4es_epoch, "POST", ^volumes, ["7"]}
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["7"]}
    volume_path = volumes <> "/" <> volume
    connect!(a)
    due!(a)

    Station.status(id, %{"state" => "idle", "pending" => 0, "for_ms" => 7_200_000})
    CodingSandboxes.task_status(a.group_id, id, "ready_for_review")
    assert due!(a).spec["state"] == "stopped"

    reply!(a)
    assert :ok = CodingSandboxes.wake(a.group_id, a.device_id, id)
    assert due!(a).generation == 2
    due!(a)
    assert_received {:l4es, "POST", ^volumes, _, %{"name" => ^volume}}
    assert_received {:l4es, "GET", ^volume_path, _, nil}
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => ^name, "volume" => ^volume}}
    assert_received {:l4es_epoch, "POST", ^volumes, ["7"]}
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["7"]}
    refute_received {:l4es, "DELETE", _, _, _}
    connect!(a)
    assert due!(a).spec["state"] == "ready"
  end

  test "a volume conflict requires a matching live volume and respects workspace fences",
       %{reservation: r} do
    name = "persist-test"
    volumes = "/api/workspaces/comma:#{r.group_id}/volumes"
    volume_path = volumes <> "/" <> name
    opts = [mount_path: "/persist", size_limit_gib: 20]
    conflict = "A volume named #{name} already exists."

    Answers.push({"POST", volumes}, 409, %{"error" => conflict})

    assert {:error, {:refused, 409, ^conflict}} =
             SalixWeb.L4ES.ensure_volume(r.group_id, name, opts)

    assert_received {:l4es, "GET", ^volume_path, _, nil}

    assert {:ok, _} =
             SalixWeb.L4ES.ensure_volume(r.group_id, name, Keyword.put(opts, :size_limit_gib, 10))

    assert {:error, {:refused, 409, ^conflict}} =
             SalixWeb.L4ES.ensure_volume(r.group_id, name, opts)

    assert_received {:l4es, "GET", ^volume_path, _, nil}

    Answers.push({"GET", volume_path}, 200, %{
      "mount_path" => "/persist",
      "size_limit_gib" => 20,
      "state" => "deleting"
    })

    assert {:error, {:refused, 409, ^conflict}} =
             SalixWeb.L4ES.ensure_volume(r.group_id, name, opts)

    assert_received {:l4es, "GET", ^volume_path, _, nil}

    Answers.push({"POST", volumes}, 409, %{
      "code" => "workspace_epoch_mismatch",
      "comma_epoch" => 8
    })

    assert {:error, {:workspace_epoch_mismatch, 8}} =
             SalixWeb.L4ES.ensure_volume(r.group_id, name, opts)

    refute_received {:l4es, "GET", ^volume_path, _, nil}
  end

  test "volume creation honors suspension and retirement without creating a sandbox",
       %{reservation: r} do
    a = plain_shared!(r)
    workspace = workspace_path(a)
    volumes = workspace <> "/volumes"
    sandboxes = workspace <> "/sandboxes"
    tenant = a.tenant_id
    group = a.group_id

    SystemsRuntime.put_env(:salix_web, :sandbox_admission, __MODULE__.ResumeFenced)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :sandbox_admission) end)
    assert {:ok, 0} = SalixWeb.L4ES.workspace_epoch(group)
    Answers.put_workspace(workspace, %{"comma_state" => "suspended", "comma_epoch" => 1})
    assert :ok = CodingSandboxes.reserve(a)

    assert due!(a).spec["reason"] =~ "workspace_suspended"
    assert_received {:l4es_epoch, "POST", ^volumes, ["0"]}
    assert_received {:resume_fenced, ^tenant, ^group}
    refute_received {:l4es, "POST", ^sandboxes, _, _}

    Answers.put_workspace(workspace, %{"comma_state" => "retired", "comma_epoch" => 2})
    assert due!(a).spec["reason"] =~ "workspace_retired"
    assert_received {:l4es_epoch, "POST", ^volumes, ["2"]}
    refute_received {:resume_fenced, ^tenant, ^group}
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "a stale volume write fences a decided run and retries at the current epoch",
       %{reservation: r} do
    a = plain_shared!(r)
    workspace = workspace_path(a)
    volumes = workspace <> "/volumes"
    sandboxes = workspace <> "/sandboxes"
    Answers.put_workspace(workspace, %{"comma_epoch" => 7})
    Answers.push({"POST", sandboxes}, 503, %{"error" => "temporarily unavailable"})
    assert :ok = CodingSandboxes.reserve(a)
    stale = due!(a)
    assert stale.spec["l4es_epoch"] == 7
    assert stale.spec["created"] == false
    assert_received {:l4es_epoch, "POST", ^volumes, ["7"]}
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => name, "volume" => volume}}
    {:ok, credential} = WorkloadCredential.issue_connect(stale.id, stale.generation)

    Answers.put_workspace(workspace, %{"comma_epoch" => 8})
    assert due!(a).generation == stale.generation + 1
    assert_received {:l4es_epoch, "POST", ^volumes, ["7"]}
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)

    assert due!(a).spec["created"] == true
    assert_received {:l4es_epoch, "POST", ^volumes, ["8"]}
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["8"]}
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => ^name, "volume" => ^volume}}
  end

  test "a member sandbox keeps its name when another sandbox holds its volume",
       %{reservation: r} do
    a = plain_shared!(r)
    sandboxes = "/api/workspaces/comma:#{a.group_id}/sandboxes"
    error = "The sandbox's persistent volume is attached to active sandbox old-holder."
    Answers.push({"POST", sandboxes}, 409, %{"error" => error})

    assert :ok = CodingSandboxes.reserve(a)
    first = due!(a)
    assert first.spec["state"] == "starting"
    assert first.spec["reason"] == error
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => name, "volume" => volume}}
    assert first.spec["disk"] == name

    assert due!(a).spec["created"] == true
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => ^name, "volume" => ^volume}}
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "members get a volume and bypass returns to the same volume and sandbox", %{reservation: r} do
    a = plain_shared!(r)
    volume_path = "/api/workspaces/comma:#{a.group_id}/volumes"
    sandbox_path = "/api/workspaces/comma:#{a.group_id}/sandboxes"

    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    assert_received {:l4es, "POST", ^volume_path, [_], volume_request}
    volume = volume_request["name"]
    assert volume =~ ~r/^[a-z][a-z0-9-]{0,30}$/
    assert volume_request["mount_path"] == "/persist"
    assert volume_request["size_limit_gib"] == 20

    assert_received {:l4es, "POST", ^sandbox_path, [_], mounted}
    main = mounted["name"]
    assert mounted["volume"] == volume
    assert mounted["semi_persistent"] == true
    assert mounted["env"]["COMMA_PERSIST_DIR"] == "/persist"
    connect!(a)
    due!(a)

    settings = SystemsRuntime.fetch_env!(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(settings, :persist_bypass, true))
    lose_and_wake_shared!(a)
    due!(a)

    assert_received {:l4es, "POST", ^sandbox_path, [_], bypass}
    assert bypass["name"] != main
    refute Map.has_key?(bypass, "volume")
    refute Map.has_key?(bypass["env"], "COMMA_PERSIST_DIR")
    refute_received {:l4es, "POST", ^volume_path, _, _}
    connect!(a)
    due!(a)

    SystemsRuntime.put_env(:salix_web, :l4es, settings)
    lose_and_wake_shared!(a)
    due!(a)

    existing_volume = volume_path <> "/" <> volume
    assert_received {:l4es, "POST", ^volume_path, [_], %{"name" => ^volume}}
    assert_received {:l4es, "GET", ^existing_volume, [_], nil}
    assert_received {:l4es, "POST", ^sandbox_path, [_], %{"name" => ^main, "volume" => ^volume}}
    refute_received {:l4es, "DELETE", _, _, _}
  end

  defp lose_and_wake_shared!(r) do
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "lost"})
    assert due!(r).spec["state"] == "lost"
    due!(r)
    reply!(r)
    CodingSandboxes.wake(r.group_id, r.device_id, r.conversation_id)
    assert due!(r).spec["state"] == "starting"
  end

  test "a parked checkout still holds the branch when its Task finishes on bypass",
       %{reservation: r} do
    plain = plain_shared!(r)
    id = plain.conversation_id
    a = shared_repo(plain, id, "api", "feature/parked-active")
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    original = workload(a).spec["disk"]

    settings = SystemsRuntime.fetch_env!(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(settings, :persist_bypass, true))
    assert :ok = SalixStore.StationTaskSessions.leave(a.group_id, id, a.device_id)
    lose_and_wake_shared!(a)
    due!(a)
    connect!(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    assert workload(a).spec["disk"] != original
    assert get_in(workload(a).spec, ["persist_standby_disk", "disk"]) == original

    Station.leave_answer({:ok, %{"worktree_released" => true}})
    Task.set_status(id, "completed")
    CodingSandboxes.task_status(a.group_id, id, "completed")
    assert %{spec: %{"attachment_status" => "ended"}} = due!(a)
    SystemsRuntime.put_env(:salix_web, :l4es, settings)
    next = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert {:ok, reserved} = CodingSandboxes.reserve(Map.put(next, :return_device, true))
    assert reserved == Store.device_id(next.conversation_id)
    assert workload(next).kind == "coding_sandbox"

    other = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "feature/other")
    assert {:ok, shared} = CodingSandboxes.reserve(Map.put(other, :return_device, true))
    assert shared == a.device_id
    assert due!(other).spec["state"] == "starting"
    assert due!(other).spec["disk"] == original
  end

  test "a branch held on the parked persistent disk cannot attach before switching back",
       %{reservation: r} do
    plain = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(plain)
    due!(plain)
    connect!(plain)
    due!(plain)

    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "feature/parked")
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    volume_disk = workload(a).spec["disk"]

    Station.leave_answer({:ok, %{"worktree_released" => false}})
    Task.set_status(id, "completed")
    CodingSandboxes.task_status(a.group_id, id, "completed")
    assert %{spec: %{"attachment_status" => "ended", "worktree_released" => false}} = due!(a)

    # Older attachments record their outstanding checkout as a scalar.
    assert {:ok, _} =
             Store.update(Store.task_ref(workload(a)), fn task ->
               {:ok, Map.delete(task.spec, "worktree_sandboxes")}
             end)

    settings = SystemsRuntime.fetch_env!(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(settings, :persist_bypass, true))
    lose_and_wake_shared!(plain)
    assert due!(plain).spec["disk"] != volume_disk
    connect!(plain)
    due!(plain)

    SystemsRuntime.put_env(:salix_web, :l4es, settings)
    lose_and_wake_shared!(plain)

    next = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert {:ok, reserved} = CodingSandboxes.reserve(Map.put(next, :return_device, true))
    assert reserved == Store.device_id(next.conversation_id)
    assert workload(next).kind == "coding_sandbox"

    other = shared_repo(plain, SalixStore.Ids.new_conversation_id(), "api", "feature/other")
    assert {:ok, shared} = CodingSandboxes.reserve(Map.put(other, :return_device, true))
    assert shared == plain.device_id
    assert due!(plain).spec["disk"] == volume_disk
  end

  test "a shared Task is reinvited and told once when its local disk is reset", %{reservation: r} do
    a = plain_shared!(r)
    id = a.conversation_id
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    assert workload(a).spec["invited"] == true

    assert :ok = SalixStore.StationTaskSessions.leave(a.group_id, id, a.device_id)
    lose_and_wake_shared!(a)
    assert workload(a).generation == 2

    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    new_id = b.conversation_id
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    connect!(a)

    reset = %{
      "state" => "running",
      "volume_id" => "volume-id",
      "data_status" => "retained",
      "data_reused" => false,
      "data_reset" => true,
      "github_pending" => false
    }

    Answers.push({"GET", sandbox_path(a)}, 503, %{"error" => "temporarily unavailable"})
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    assert_received {:asked, "task.invite", %{"task" => ^new_id}}
    assert {:ok, [_]} = SalixStore.StationTaskSessions.of_task(a.group_id, id)
    assert cold_disk_notices() == []

    Store.mark_tasks_due(workload(a))
    Answers.push({"GET", sandbox_path(a)}, 200, reset)
    due!(a)
    assert workload(a).spec["cold_disk_generation"] == 2
    assert is_nil(workload(b).spec["cold_disk_generation"])

    Store.mark_tasks_due(workload(a))
    Answers.push({"GET", sandbox_path(a)}, 200, reset)
    due!(a)
    assert [notice] = cold_disk_notices()
    assert notice["content"] =~ "restored /persist volume"
    assert notice["content"] =~ "background processes"
    assert notice["content"] =~ "$HOME"

    lose_and_wake_shared!(a)
    due!(a)
    connect!(a)

    retained = %{reset | "data_reused" => true, "data_reset" => false}
    Answers.push({"GET", sandbox_path(a)}, 200, retained)
    due!(a)
    assert cold_disk_notices() == [notice]
  end

  test "a carried Task gets the cold-disk notice when it becomes active after reinvite",
       %{reservation: r} do
    a = plain_shared!(r)
    id = a.conversation_id
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}

    assert :ok = SalixStore.StationTaskSessions.leave(a.group_id, id, a.device_id)
    lose_and_wake_shared!(a)
    due!(a)
    connect!(a)
    Task.set_status(id, "ready_for_review")
    path = sandbox_path(a)

    reset = %{
      "state" => "running",
      "volume_id" => "volume-id",
      "data_reused" => false,
      "github_pending" => false
    }

    Answers.push({"GET", path}, 200, reset)
    due!(a)
    assert_received {:asked, "task.invite", %{"task" => ^id}}
    assert workload(a).spec["invited_generation"] == 2
    assert cold_disk_notices() == []

    reply!(a)
    Task.set_status(id, "active")
    Store.mark_tasks_due(workload(a))
    Answers.push({"GET", path}, 200, reset)
    due!(a)
    assert [_notice] = cold_disk_notices()
    refute_received {:asked, "task.invite", %{"task" => ^id}}
  end

  defp cold_disk_notices do
    Enum.filter(Task.messages(), &String.contains?(&1["content"], "fresh local disk"))
  end

  test "a stopped shared sandbox cannot wake after its member loses write access", %{
    reservation: r
  } do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)

    assert {:ok, _} =
             Store.update(workload(a).id, fn w ->
               {:ok, Map.merge(w.spec, %{"state" => "stopped", "sandbox" => nil})}
             end)

    SystemsRuntime.put_env(:salix_web, :coding_test_owner_admitted, false)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_test_owner_admitted) end)
    sandboxes = "/api/workspaces/comma:#{a.group_id}/sandboxes"
    volumes = "/api/workspaces/comma:#{a.group_id}/volumes"
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => _}}
    assert_received {:l4es, "POST", ^volumes, _, %{"name" => _}}
    reply!(a)
    CodingSandboxes.wake(a.group_id, a.device_id, a.conversation_id)
    due!(a)
    due!(a)
    assert workload(a).generation == 1
    assert workload(a).spec["attachment_status"] == "failed"
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    refute_received {:l4es, "POST", ^volumes, _, _}
  end

  test "a stopped shared sandbox retries a billing timeout but settles a refusal",
       %{reservation: r} do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    # The previous run's asynchronous delivery must finish before we stop it.
    settle()

    assert {:ok, _} =
             Store.update(workload(a).id, fn w ->
               {:ok, Map.merge(w.spec, %{"state" => "stopped", "sandbox" => nil})}
             end)

    assert {:ok, _} =
             Salix.Control.Groups.update(
               a.group_id,
               %{
                 "billing_owner" => %{"billing_account_id" => "ba_sandbox", "surface" => "comma"}
               },
               a.tenant_id
             )

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, BillingOutage)
    reply!(a)
    CodingSandboxes.wake(a.group_id, a.device_id, a.conversation_id)
    assert due!(a).spec["attachment_status"] == "active"
    group = a.group_id
    assert_received {:billing_timeout, %{group_id: ^group}}
    assert workload(a).generation == 1
    assert {:ok, until, _} = DateTime.from_iso8601(workload(a).spec["next_check_at"])
    assert DateTime.compare(until, SystemsClock.utc_now()) == :gt

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)

    SystemsClock.advance(DateTime.diff(until, SystemsClock.utc_now(), :millisecond))
    CodingSandboxes.check_due()
    assert workload(a).spec["attachment_status"] == "failed"
    assert workload(a).generation == 1
    assert Enum.any?(Task.messages(), &String.contains?(&1["content"], "Not enough credits"))

    # A member's shared sandbox is never a refused one of a Task: its state is said as it is.
    {:ok, carrier} = Store.get(workload(a).id)

    {:ok, _} =
      Store.update(
        carrier.id,
        &{:ok,
         Map.merge(&1.spec, %{
           "billing_refused_generation" => carrier.generation,
           "billing_refused_seq" => 1_000
         })}
      )

    assert {"stopped", nil} = standing!(a)
  end

  test "a new reservation survives a publication gap on an older ready sandbox", %{reservation: r} do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)

    ten_minutes_ago =
      SystemsClock.utc_now() |> DateTime.add(-600, :second) |> DateTime.to_iso8601()

    assert {:ok, _} =
             Store.update(workload(a).id, &{:ok, Map.put(&1.spec, "state_at", ten_minutes_ago)})

    id = SalixStore.Ids.new_conversation_id()
    b = %{a | conversation_id: id}
    Task.set_status(id, {:error, :not_found})
    assert :ok = CodingSandboxes.reserve(b)
    due!(b)
    assert workload(b).spec["attachment_status"] == "active"
    refute_received {:asked, "task.invite", %{"task" => ^id}}

    Task.set_status(id, "active")
    CodingSandboxes.appended(b.group_id, id)
    assert due!(b).generation == 1
    assert_received {:asked, "task.invite", %{"task" => ^id}}
  end

  test "more than four Tasks hot attach and a failed notice cannot block healthy work", %{
    reservation: r
  } do
    a = plain_shared!(r)
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)

    tasks =
      for _ <- 1..6 do
        task = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
        assert :ok = CodingSandboxes.reserve(task)
        task
      end

    due!(a)

    for task <- tasks do
      id = task.conversation_id
      assert_received {:asked, "task.invite", %{"task" => ^id}}
      assert workload(task).generation == 1
    end

    {unreadable, [healthy]} = Enum.split(tasks, 5)

    for task <- [a | unreadable],
        do: Task.set_status(task.conversation_id, {:error, :unavailable})

    Answers.push({"GET", sandbox_path(a)}, 200, %{"state" => "lost"})
    assert due!(a).spec["state"] == "lost"
    due!(a)
    assert [%{"content" => text}] = Task.messages()
    assert text =~ "stopped unexpectedly"

    reply!(healthy)
    CodingSandboxes.wake(healthy.group_id, healthy.device_id, healthy.conversation_id)
    assert due!(healthy).generation == 2
  end

  test "a second Task on the same repository branch uses a separate sandbox", %{reservation: r} do
    a = shared_member!(r)
    assert :ok = CodingSandboxes.reserve(a)
    id = SalixStore.Ids.new_conversation_id()
    repo = Map.put(a.repo, "owner", "ACME")
    b = %{a | conversation_id: id, repo: repo}
    isolated = Store.device_id(id)

    assert Store.task_device(b.tenant_id, b.group_id, id, b.member_user_id, repo) == isolated
    assert {:ok, ^isolated} = CodingSandboxes.reserve(Map.put(b, :return_device, true))
    refute Store.shared?(workload(b))
    assert workload(a).id != workload(b).id
  end

  test "only the active writable member with a default account qualifies for shared placement",
       %{reservation: r} do
    shared = shared_member!(r)
    group = %{"tenant_id" => r.tenant_id, "group_id" => r.group_id, "purpose" => "workspace"}
    member = Store.member(group, "usr_member", nil)

    assert member == "usr_member"
    assert Store.member(group, "usr_viewer", nil) == nil
    assert Store.member(group, nil, nil) == nil
    assert Store.member(Map.put(group, "purpose", "collaboration"), member, nil) == nil
    assert Store.member(group, member, "account_pin") == nil

    assert :ok = CodingSandboxes.reserve(r)
    legacy = workload(r)
    assert Store.task_device(r.tenant_id, r.group_id, r.conversation_id, member) == r.device_id
    assert :ok = CodingSandboxes.reserve(%{shared | device_id: r.device_id})
    assert workload(r).id == legacy.id
    refute Store.shared?(workload(r))
  end

  test "a Router-created coding Task with no branch grants write access to its generated branch",
       %{reservation: r} do
    {router, r} = router_task!(r)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "create-code-with-generated-branch",
               "params" => %{
                 "content" => "Make the API faster.",
                 "agent_id" => r.agent_id,
                 "runs_on" => %{"kind" => "sandbox"},
                 "repo" => %{"owner" => "acme", "name" => "api"}
               }
             })

    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, id)
    branch = task["repo"]["branch"]
    assert "comma/" <> suffix = branch
    assert suffix != ""
    created = %{r | conversation_id: id}
    w = due!(created)
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes/#{w.spec["sandbox"]}"

    assert Answers.sandbox(path)["github"] == %{
             "repos" => %{"acme/api" => "write"},
             "push_refs" => ["refs/heads/" <> branch]
           }

    assert w.spec["start"]["repo"]["branch"] == branch
  end

  test "a Task without a repository gets a sandbox with no GitHub grant, token or git identity, and stops idle",
       %{reservation: r} do
    r = %{r | repo: nil, start: Map.delete(r.start, "repo")}
    # A GitHub account any ask would fail on: none is made.
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_unknown", nil})
    assert :ok = CodingSandboxes.reserve(r)
    w = due!(r)
    assert w.spec["state"] == "starting"
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes"
    assert_received {:l4es, "POST", ^path, _, body}
    assert Map.keys(body["secrets"]) == ["SALIX_WORKLOAD_CREDENTIAL"]
    refute Map.has_key?(body, "github")
    refute Map.has_key?(body, "github_token")
    assert Map.keys(body["env"]) == ["SALIX_SERVER"]
    assert w.spec["repo"] == nil
    assert w.spec["github_expires_at"] == nil

    connect!(r)
    assert_received {:asked, "task.invite", %{"start" => start}}
    refute Map.has_key?(start, "repo")
    assert workload(r).spec["state"] == "ready"

    # Idle for 2 hours: stopped, with no repository work to report.
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    due!(r)
    assert workload(r).spec["state"] == "stopped"
    assert Task.messages() == []
    refute_received {:l4es, "PUT", _, _, _}
  end

  test "a Router-created Task with runs_on sandbox and no repo gets a sandbox without GitHub",
       %{reservation: r} do
    {router, r} = router_task!(r)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_unknown", nil})

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "create-plain-sandbox",
               "params" => %{
                 "content" => "Convert the videos to MP4.",
                 "agent_id" => r.agent_id,
                 "runs_on" => %{"kind" => "sandbox"}
               }
             })

    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, id)
    assert task["runs_on"] == %{"kind" => "sandbox", "device_id" => Store.device_id(id)}
    refute task["repo"]
    created = %{r | conversation_id: id}
    w = due!(created)
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes/#{w.spec["sandbox"]}"
    refute Map.has_key?(Answers.sandbox(path), "github")
    refute Map.has_key?(w.spec["start"], "repo")
  end

  test "a plain sandbox Task is switched to another runtime model on its sandbox: a new Session takes the old one's place",
       %{reservation: r} do
    {router, coding} = router_task!(r)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_unknown", nil})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_invite_result) end)

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "create-plain-sandbox-switch",
               "params" => %{
                 "content" => "Convert the videos to MP4.",
                 "agent_id" => r.agent_id,
                 "runs_on" => %{"kind" => "sandbox"}
               }
             })

    r = %{r | conversation_id: id, device_id: Store.device_id(id)}
    due!(r)
    # Its station runs Claude Code alone, it says (`task_models`).
    connect!(r, %{"claude" => ["claude-opus-5-5"]})
    assert_received {:asked, "task.invite", %{"task" => ^id, "start" => first}}
    refute Map.has_key?(first, "replace")
    assert {:ok, [%{session: "ember:c-1"}]} = StationTaskSessions.of_task(r.group_id, id)

    switch = fn model ->
      SalixIM.TaskRun.switch(
        r.group_id,
        id,
        %{"runs_on" => %{"kind" => "sandbox"}, "model" => model},
        "usr_ann"
      )
    end

    # A model, or a runtime, its station has not said it runs is refused before the station is asked.
    assert {:error, {:placement, {:model, {:not_on_station, %{"claude" => _}}}}} =
             switch.(%{"kind" => "runtime", "provider" => "claude", "model" => "claude-nope"})

    assert {:error, {:placement, {:model, {:not_on_station, %{"claude" => _}}}}} =
             switch.(%{"kind" => "runtime", "provider" => "codex"})

    refute_received {:asked, "task.invite", _}

    SystemsRuntime.put_env(:salix_web, :coding_invite_result, {:ok, %{"session" => "ember:c-2"}})
    place = %{"kind" => "sandbox", "device_id" => r.device_id}
    assert {:ok, %{"runs_on" => ^place}} = switch.(%{"kind" => "runtime", "provider" => "claude"})

    # The same sandbox's station replaces its Session with one of the new model; no station leaves.
    assert_received {:asked, "task.invite",
                     %{
                       "task" => ^id,
                       "replace" => true,
                       "start" => %{"runtime" => "claude"} = start
                     }}

    refute Map.has_key?(start, "repo")
    refute_received {:asked, "task.leave", _}

    assert {:ok, [%{session: "ember:c-2", start: %{"runtime" => "claude"}}]} =
             StationTaskSessions.of_task(r.group_id, id)

    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, id)
    assert task["runs_on"] == place
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(r.group_id, id)

    assert Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) == SalixIM.TaskRun.message_type())
           )

    # Its sandbox's station gone, the Task takes no Session now: a Message to it starts the sandbox.
    {:ok, _device} = Registry.mark_disconnected(workload(r).spec["connector_run_id"])

    assert {:error, {:station, :sandbox_not_running}} =
             switch.(%{"kind" => "runtime", "provider" => "claude", "model" => "claude-opus-5-5"})

    refute_received {:asked, "task.invite", _}

    # A coding Task is not switched: its Session holds the checkout.
    assert {:error, {:bad_request, "a coding Task runs on its own sandbox" <> _}} =
             SalixIM.TaskRun.switch(
               coding.group_id,
               coding.conversation_id,
               %{
                 "runs_on" => %{"kind" => "sandbox"},
                 "model" => %{"kind" => "runtime", "provider" => "claude"}
               },
               "usr_ann"
             )
  end

  defmodule InterruptedAfterSandbox do
    @moduledoc "Reserves the Task and its sandbox as the product does, then stops before the Task is written."
    @product Salix.Bindings.AgentConversations
    defdelegate session_model(scope, choice), to: @product
    defdelegate runs_on(scope, request), to: @product
    defdelegate personal_computers(scope), to: @product
    defdelegate external_choice_messages(scope, origin, limit), to: @product
    defdelegate task_worker(scope), to: @product
    defdelegate default_task_model(scope), to: @product
    defdelegate platform_routing(), to: @product
    defdelegate select_model(context, policy, content), to: @product
    defdelegate task_status_changed(conversation), to: @product

    def create_task_conversation(group_id, delegator, target, attrs) do
      {:ok, id, _attrs} =
        SalixIM.ConversationServer.reserve_task_conversation(group_id, delegator, target, attrs)

      :ok =
        CodingSandboxes.reserve(%{
          tenant_id: SalixStore.Ids.tenant_id_from_group!(group_id),
          group_id: group_id,
          conversation_id: id,
          repo: nil,
          agent_id: target,
          start: %{}
        })

      {:error, :interrupted}
    end
  end

  # The Router, the conversation the user asked in, and the Router's Task made
  # from it, inside Salix, with this Worker (as `SalixIM.Provider.Internal`
  # makes it from a trusted origin); and the Worker's `internal.task.create`.
  defp worker_in_task!(r) do
    {router, r} = router_task!(r)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_unknown", nil})

    sandboxes_mod = SystemsRuntime.get_env(:salix_agent, :sandboxes_mod)
    SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, SalixWeb.L4ES)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :cloud_vm_retired)

      if sandboxes_mod,
        do: SystemsRuntime.put_env(:salix_agent, :sandboxes_mod, sandboxes_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
    end)

    {:ok, %{"conversation_id" => home}} =
      SalixIM.ConversationServer.create_group_conversation(r.group_id, %{
        "kind" => "agent_task",
        "title" => "Where the user asked"
      })

    create = fn agent, params, task ->
      SalixIM.Provider.call_api(agent, "internal", "internal.task.create", %{
        "connect_id" => "internal",
        "tool_call_id" =>
          "worker-" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
        "params" => params,
        "tool_context" => %{"task_conversation_id" => task}
      })
    end

    %{
      r: r,
      router: router,
      home: home,
      parent: worker_parent_task!(r, router, home, "create-parent"),
      create: create
    }
  end

  # `refs` adds to the Task's source refs (nil takes one out); `extra` to
  # its create.
  defp worker_parent_task!(r, router, home, request_id, refs \\ %{}, extra \\ %{}) do
    command = "Summarize the videos in /inbox."

    parent_attrs =
      Map.merge(extra, %{
        "content" => command,
        "client_request_id" => request_id,
        "schedule" => %{"schedule_id" => nil, "command" => command},
        "source_refs" =>
          %{
            "parent_conversation_id" => home,
            "origin_agent_id" => router,
            "origin_chat" => %{
              "provider" => "internal",
              "conversation_kind" => "user_chat",
              "conversation_id" => home
            }
          }
          |> Map.merge(refs)
          |> Map.reject(fn {_key, value} -> is_nil(value) end),
        "initial_message_attrs" => %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-" <> request_id
        }
      })

    {:ok, parent} =
      SalixIM.ConversationServer.reserve_task_conversation_id(
        r.group_id,
        router,
        r.agent_id,
        parent_attrs
      )

    {:ok, %{"conversation_id" => ^parent}} =
      SalixIM.TaskConversationInput.create_with_id(
        r.group_id,
        parent,
        router,
        r.agent_id,
        parent_attrs
      )

    parent
  end

  test "a Worker in its Task creates child Tasks in a sandbox or inside Salix, delegated to the Router, whose results go to the Task's own parent; such a Task creates none",
       %{reservation: r} do
    %{r: r, router: router, home: home, parent: parent, create: create} = worker_in_task!(r)

    machine_work = %{
      "content" => "Convert the videos to MP4.",
      "runs_on" => %{"kind" => "sandbox"}
    }

    # The Group's Cloud VM is not retired: a Worker still creates a child Task.
    # A sandbox of its own, its parent the conversation the Worker's Task came
    # from (where the Router delivers its result), the Worker's Task its
    # origin, the Router its delegator.
    assert {:ok, %{"conversation_id" => child}} = create.(r.agent_id, machine_work, parent)
    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, child)
    assert task["runs_on"] == %{"kind" => "sandbox", "device_id" => Store.device_id(child)}
    assert task["source_refs"]["parent_conversation_id"] == home
    assert task["source_refs"]["origin_task_conversation_id"] == parent
    assert task["source_refs"]["origin_agent_id"] == r.agent_id
    refute Map.has_key?(task["source_refs"], "report_to")

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(r.group_id, child)

    assert %{"notification_filter" => %{"messages" => "all"}} =
             Enum.find(participants, &(&1["agent_id"] == router))

    assert Enum.any?(
             participants,
             &(&1["agent_id"] == router and &1["role_label"] == "delegator")
           )

    [child_worker] =
      for %{"role_label" => "worker", "agent_id" => id} <- participants, do: id

    # Two levels: the Worker's Task creates none, in a sandbox or inside Salix.
    assert {:error, "task_depth: " <> _} = create.(child_worker, machine_work, child)
    assert {:error, "task_depth: " <> _} = create.(child_worker, %{"content" => "More."}, child)

    # Inside Salix: named, or by leaving runs_on out without a repository.
    for params <- [
          %{machine_work | "runs_on" => %{"kind" => "salix"}},
          Map.delete(machine_work, "runs_on")
        ] do
      assert {:ok, %{"conversation_id" => salix_child}} = create.(r.agent_id, params, parent)
      {:ok, salix_task} = SalixIM.Conversations.get_group_conversation(r.group_id, salix_child)
      refute match?(%{"kind" => "sandbox"}, salix_task["runs_on"])
      assert salix_task["source_refs"]["origin_task_conversation_id"] == parent
    end

    # Only a plain Task in a sandbox or inside Salix, from within the Worker's own Task.
    for runs_on <- [
          %{"kind" => "station", "device_id" => "dev-a"},
          %{"kind" => "cloud_vm"},
          %{"kind" => "default"}
        ] do
      assert {:error, refusal} =
               create.(r.agent_id, %{machine_work | "runs_on" => runs_on}, parent)

      assert refusal =~ "runs in a sandbox or inside Salix"
    end

    for {key, value} <- [
          {"loop", %{}},
          {"schedule", %{"cron" => "0 9 * * *", "timezone" => "UTC"}},
          {"agent_id", child_worker},
          {"mini_app", %{"app_id" => "app_1"}},
          {"execution_requests", []}
        ] do
      assert {:error, refusal} = create.(r.agent_id, Map.put(machine_work, key, value), parent)
      assert refusal =~ "not #{key}"
    end

    assert {:error, "a Worker creates a Task only from within its own Task"} =
             create.(r.agent_id, machine_work, SalixStore.Ids.new_conversation_id())

    assert {:error, "a Worker creates a Task only from within its own Task"} =
             create.(r.agent_id, machine_work, nil)

    # Where the Cloud VM is retired, the same.
    SystemsRuntime.put_env(:salix_agent, :cloud_vm_retired, true)
    assert {:ok, %{"conversation_id" => _}} = create.(r.agent_id, machine_work, parent)
  end

  test "a Worker's dedup_key names one child Task within its Task, and report_to parent_task keeps the Router silent",
       %{reservation: r} do
    %{r: r, router: router, home: home, parent: parent, create: create} = worker_in_task!(r)

    quiet = %{
      "content" => "Convert the videos to MP4.",
      "runs_on" => %{"kind" => "sandbox"},
      "dedup_key" => " convert-videos ",
      "report_to" => "parent_task"
    }

    assert {:ok, %{"conversation_id" => child, "inserted" => true}} =
             create.(r.agent_id, quiet, parent)

    # Asked again in a later turn (another tool call), with the key as given
    # or trimmed: the same Task, not another.
    assert {:ok, %{"conversation_id" => ^child, "deduplicated" => true, "inserted" => false}} =
             create.(r.agent_id, quiet, parent)

    assert {:ok, %{"conversation_id" => ^child}} =
             create.(r.agent_id, %{quiet | "dedup_key" => "convert-videos"}, parent)

    # The same key for different work is refused, naming the Task it made.
    assert {:error, conflict} = create.(r.agent_id, %{quiet | "content" => "Other work."}, parent)

    assert %{"error" => "task_dedup_conflict", "existing_task" => %{"conversation_id" => ^child}} =
             Jason.decode!(conflict)

    # Another Task's Worker may use the same key for its own child Task.
    other_parent = worker_parent_task!(r, router, home, "create-other-parent")
    assert {:ok, %{"conversation_id" => other_child}} = create.(r.agent_id, quiet, other_parent)
    refute other_child == child

    # Reported to the Worker's Task: the Router delegates it silently.
    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, child)
    assert task["source_refs"]["report_to"] == "parent_task"
    assert task["source_refs"]["origin_task_conversation_id"] == parent

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(r.group_id, child)

    assert %{
             "role_label" => "delegator",
             "notification_filter" => %{"messages" => "none", "statuses" => "none"}
           } = Enum.find(participants, &(&1["agent_id"] == router))

    for bad <- ["   ", String.duplicate("k", 129), "convert\nvideos", <<0xFF>>, 7] do
      assert {:error, "dedup_key " <> _} =
               create.(r.agent_id, %{quiet | "dedup_key" => bad}, parent)
    end

    assert {:error, ~s(report_to must be "router" or "parent_task")} =
             create.(r.agent_id, %{quiet | "report_to" => "home"}, parent)

    # A Router names neither.
    assert {:error, "dedup_key and report_to are for a Task that a Worker creates"} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "router-dedup",
               "params" => Map.put(quiet, "runs_on", %{"kind" => "sandbox"})
             })
  end

  test "a parent Task's Worker following up on its own sandbox child Task routes to and reopens the child Worker despite sharing agent_id",
       %{reservation: r} do
    %{r: r, router: router, home: home, create: create} = worker_in_task!(r)

    station_tasks_env = SystemsRuntime.get_env(:salix_web, :station_tasks, [])

    SystemsRuntime.put_env(
      :salix_web,
      :station_tasks,
      Keyword.put(station_tasks_env, :conversations, SalixWeb.StationTasks.Conversations)
    )

    on_exit(fn -> SystemsRuntime.put_env(:salix_web, :station_tasks, station_tasks_env) end)

    assert {:ok, shared_worker} =
             Salix.Bindings.AgentConversations.task_worker(%{
               tenant_id: r.tenant_id,
               group_id: r.group_id
             })

    shared_r = %{r | agent_id: shared_worker}
    parent = worker_parent_task!(shared_r, router, home, "create-shared-parent")

    assert {:ok, %{"conversation_id" => child}} =
             create.(
               shared_worker,
               %{
                 "content" => "Build the first replica.",
                 "runs_on" => %{"kind" => "sandbox"},
                 "report_to" => "parent_task"
               },
               parent
             )

    assert {:ok, %{"participants" => child_participants}} =
             SalixIM.Conversations.list_group_conversation_participants(r.group_id, child)

    assert Enum.any?(
             child_participants,
             &(&1["role_label"] == "worker" and &1["agent_id"] == shared_worker)
           )

    # Child sandbox Worker finishes turn 1 and enters ready_for_review.
    assert {:ok, %{"seq" => reply_seq}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               r.group_id,
               child,
               shared_worker,
               %{
                 "content" => [%{"type" => "text", "text" => "First replica ready."}],
                 "client_request_id" => "child-worker-r1"
               }
             )

    assert {:ok, "ready_for_review"} =
             SalixIM.ConversationServer.coding_turn_ended(r.group_id, child, reply_seq)

    assert {:ok, %{"status" => "ready_for_review"}} =
             SalixIM.Conversations.get_group_conversation(r.group_id, child)

    # Parent Task's Worker sends a follow-up to its own child Task. Even though
    # both Tasks share shared_worker, the follow-up is authored as the child's
    # delegator (Router), lists the child Worker in recipients, reopens the
    # child Task to active, and makes the sandbox owe an answer.
    assert {:ok, send_result} =
             SalixIM.Provider.call_api(shared_worker, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "tool_call_id" => "parent-followup-1",
               "tool_context" => round_context(shared_r, parent),
               "params" => %{
                 "conversation_id" => child,
                 "content" => [%{"type" => "text", "text" => "Keep optimizing toward 1:1."}]
               }
             })

    assert [%{"agent_id" => ^shared_worker, "role_label" => "worker"}] =
             send_result["recipients"]

    assert {:ok, %{"status" => "active"} = reopened_child} =
             SalixIM.Conversations.get_group_conversation(r.group_id, child)

    assert {:ok, followup_message} =
             SalixIM.Conversations.get_group_conversation_message(
               r.group_id,
               child,
               send_result["message_id"]
             )

    assert followup_message["agent_id"] == router

    assert {:ok, true} =
             SalixWeb.StationTasks.worker_owes_answer?(r.group_id, child, shared_worker)

    assert reopened_child["worker_child_task"]["origin_task_conversation_id"] == parent

    # By contrast, a message sent from within the child Task itself still runs
    # as the child Worker (not the delegator).
    assert {:ok, child_self_send} =
             SalixIM.Provider.call_api(shared_worker, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "tool_call_id" => "child-worker-r2",
               "tool_context" => round_context(shared_r, child),
               "params" => %{
                 "conversation_id" => child,
                 "content" => [%{"type" => "text", "text" => "Updated replica attached."}]
               }
             })

    assert {:ok, child_reply} =
             SalixIM.Conversations.get_group_conversation_message(
               r.group_id,
               child,
               child_self_send["message_id"]
             )

    assert child_reply["agent_id"] == shared_worker

    assert {:ok, false} =
             SalixWeb.StationTasks.worker_owes_answer?(r.group_id, child, shared_worker)
  end

  # The Worker's round in its Task, as the runtime gives it: a trusted origin
  # in the Task and the source Message the round answers.
  defp round_context(r, task, nth \\ 0) do
    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(r.group_id, task, limit: 5)

    command = Enum.at(messages, nth)

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(r.group_id, task)

    worker = Enum.find(participants, &SalixIM.TaskSessionSlots.primary_worker?/1)

    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        task,
        command["message_id"],
        worker["participant_id"]
      )

    %{
      "acting" => %{
        "kind" => "person",
        "origin" => %{
          "provider" => "internal",
          "conversation_kind" => "agent_task",
          "agent_group_id" => r.group_id,
          "conversation_id" => task,
          "message_id" => command["message_id"],
          "participant_id" => worker["participant_id"]
        },
        "source_message_id" => source
      }
    }
  end

  test "a Worker's child Task made in its round names the conversation its Task was asked in, not the Worker's Task",
       %{reservation: r} do
    %{r: r, home: home, parent: parent} = worker_in_task!(r)

    assert {:ok, %{"conversation_id" => child}} =
             SalixIM.Provider.call_api(r.agent_id, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "worker-round-child",
               "params" => %{"content" => "Draft the notes.", "runs_on" => %{"kind" => "salix"}},
               "tool_context" => round_context(r, parent)
             })

    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, child)
    refs = task["source_refs"]
    assert refs["parent_conversation_id"] == home
    # The Worker's Task names no Message of the conversation it came from, so
    # neither does its child: none of the Worker's own Task's Messages.
    refute Map.has_key?(refs, "parent_message_id")
    assert refs["origin_task_conversation_id"] == parent

    assert refs["origin_chat"] == %{
             "provider" => "internal",
             "conversation_kind" => "user_chat",
             "conversation_id" => home
           }
  end

  test "a Worker's child Task names the Router Session of the Worker's Task and answers its reply source",
       %{reservation: r} do
    %{r: r, router: router, home: home, create: create} = worker_in_task!(r)
    router_session = SalixStore.Ids.new_session_id()

    reply_source = %{
      "provider" => "slack",
      "connect_id" => "imc_slack",
      "channel_id" => "C1",
      "thread_ts" => "1700000000.000100",
      "source_message_id" => "slack-source-1"
    }

    parent =
      worker_parent_task!(
        r,
        router,
        home,
        "routed-parent",
        %{"origin_session_id" => router_session, "task_reply_source" => reply_source},
        %{"origin_session_id" => router_session}
      )

    router_session_of = fn task ->
      {:ok, %{"participants" => participants}} =
        SalixIM.Conversations.list_group_conversation_participants(r.group_id, task)

      get_in(Enum.find(participants, &(&1["agent_id"] == router)), ["payload", "session_id"])
    end

    assert {:ok, %{"conversation_id" => child}} =
             create.(
               r.agent_id,
               %{"content" => "Draft the notes.", "runs_on" => %{"kind" => "salix"}},
               parent
             )

    {:ok, %{"source_refs" => refs}} =
      SalixIM.Conversations.get_group_conversation(r.group_id, child)

    assert refs["origin_session_id"] == router_session
    assert refs["task_reply_source"] == reply_source
    # The Router takes part in both through the same Session.
    assert router_session_of.(child) == router_session_of.(parent)
  end

  test "a dedup_key create from a Worker's Task with no parent of its own is made again from a later round, in its sandbox",
       %{reservation: r} do
    %{r: r, router: router, home: home} = worker_in_task!(r)
    {:ok, _limit} = SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, 1)
    on_exit(fn -> SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, nil) end)

    root =
      worker_parent_task!(r, router, home, "root-parent", %{
        "parent_conversation_id" => nil,
        "origin_chat" => nil
      })

    # A second Message the Worker's next round answers.
    {:ok, _} =
      SalixIM.ConversationServer.append_group_conversation_agent_message(
        r.group_id,
        root,
        router,
        %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => router,
          "content" => "Also keep the originals.",
          "client_request_id" => "root-follow-up"
        }
      )

    work = %{
      "content" => "Convert the videos.",
      "runs_on" => %{"kind" => "sandbox"},
      "dedup_key" => "convert"
    }

    create_in = fn round, params ->
      SalixIM.Provider.call_api(r.agent_id, "internal", "internal.task.create", %{
        "connect_id" => "internal",
        "tool_call_id" => "worker-round-#{round}",
        "params" => params,
        "tool_context" => round_context(r, root, round)
      })
    end

    SystemsRuntime.put_env(:salix_im, :task_create_mod, InterruptedAfterSandbox)
    assert {:error, ":interrupted"} = create_in.(0, work)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)

    assert {:ok, %{"conversation_id" => child, "inserted" => true}} = create_in.(1, work)
    assert SalixStore.CodingSandboxes.live_count(r.tenant_id, r.group_id) == 1

    {:ok, %{"source_refs" => refs}} =
      SalixIM.Conversations.get_group_conversation(r.group_id, child)

    assert refs["parent_conversation_id"] == root
    refute Map.has_key?(refs, "parent_message_id")

    assert {:error, conflict} = create_in.(1, %{work | "content" => "Other work."})

    assert %{"error" => "task_dedup_conflict", "existing_task" => %{"conversation_id" => ^child}} =
             Jason.decode!(conflict)
  end

  test "a Loop's Worker creates a child Task inside Salix where the Cloud VM is not retired and no sandbox is set up",
       %{reservation: r} do
    # Exercise host calls directly without the runtime adopting the placeholder ELF.
    # Suspend before `worker_in_task!/1` starts the Worker's Server so no in-flight
    # adoption for `r.agent_id` can bump the loop's incarnation or fail-load it.
    :ok = :sys.suspend(SalixAgent.Loops.Reconciler, :infinity)
    on_exit(:loop_reconciler_cleanup, fn -> :sys.resume(SalixAgent.Loops.Reconciler) end)

    %{r: r, parent: parent} = worker_in_task!(r)
    SystemsRuntime.delete_env(:salix_agent, :sandboxes_mod)
    previous = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SalixIM.Provider)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)

    refute SalixAgent.Sandboxes.enabled?()
    refute SalixAgent.Sandboxes.cloud_vm_retired?(r.group_id)

    elf = <<0x7F, ?E, ?L, ?F, 1, 2, 3>>
    {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(r.agent_id, "/loops/main.elf", elf)

    {:ok, _} =
      SalixAgent.AgentWorkspace.seed_operation(r.agent_id, "child-task-loop", %{}, [event])

    {:ok, loop} =
      SalixAgent.Loops.create(
        %{
          agent_id: r.agent_id,
          session_id: SalixStore.Ids.new_session_id(),
          role: "worker",
          acting:
            {:person,
             %{
               "provider" => "internal",
               "conversation_kind" => "agent_task",
               "conversation_id" => parent
             }, nil}
        },
        %{"path" => "/loops/main.elf"}
      )

    on_exit(:loop_reconciler_cleanup, fn ->
      _ = SalixStore.Loops.delete_agent_owned(loop["loop_id"], r.agent_id)
      :sys.resume(SalixAgent.Loops.Reconciler)
    end)

    {:ok, record} = SalixStore.Loops.get(loop["loop_id"])
    assert record["task_conversation_id"] == parent

    ref = %{
      loop_id: record["id"],
      incarnation: record["incarnation"],
      agent_id: record["agent_id"],
      session_id: record["session_id"],
      tenant_id: record["tenant_id"],
      group_id: record["group_id"],
      task_conversation_id: record["task_conversation_id"],
      name: record["name"],
      creator: SalixAgent.Loops.creator(record)
    }

    # The Loop's real host-call entry: its disclosure offers the creation.
    assert {:ok, %{"content" => content}} =
             SalixAgent.Loops.Capabilities.call(ref, "im_api.internal.task.create", %{
               "connect_id" => "internal",
               "content" => "Summarize this run's findings.",
               "dedup_key" => "run-1"
             })

    assert %{"conversation_id" => child} = Jason.decode!(content)
    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, child)
    refute match?(%{"kind" => "sandbox"}, task["runs_on"])
    assert task["source_refs"]["origin_task_conversation_id"] == parent
  end

  test "a child Task's report refs cannot be changed by a generic update, and they hold its depth",
       %{reservation: r} do
    %{r: r, router: router, home: home, parent: parent, create: create} = worker_in_task!(r)
    other = worker_parent_task!(r, router, home, "create-other-task")

    assert {:ok, %{"conversation_id" => child}} =
             create.(
               r.agent_id,
               %{
                 "content" => "Convert the videos.",
                 "runs_on" => %{"kind" => "sandbox"},
                 "dedup_key" => "convert",
                 "report_to" => "parent_task"
               },
               parent
             )

    {:ok, %{"source_refs" => refs}} =
      SalixIM.Conversations.get_group_conversation(r.group_id, child)

    for changed <- [
          Map.put(refs, "origin_task_conversation_id", other),
          Map.put(refs, "report_to", "router"),
          Map.delete(refs, "report_to"),
          Map.put(refs, "dedup", %{"key" => "other", "command_digest" => "x"})
        ] do
      assert {:error, {:bad_request, message}} =
               SalixIM.ConversationServer.update_group_conversation(r.group_id, child, %{
                 "source_refs" => changed
               })

      assert message =~ "are product-owned"
    end

    # The same refs kept verbatim are no change.
    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation(r.group_id, child, %{
               "source_refs" => refs
             })

    # A Task with an origin Task creates none, whoever its maker was; one
    # from before that whose maker is gone creates none either.
    origin_only =
      worker_parent_task!(r, router, home, "origin-only", %{
        "origin_task_conversation_id" => parent
      })

    gone_maker =
      worker_parent_task!(r, router, home, "gone-maker", %{
        "origin_agent_id" => SalixStore.Ids.new_agent_id(r.group_id)
      })

    for task <- [origin_only, gone_maker] do
      assert {:error, "task_depth: " <> _} =
               create.(
                 r.agent_id,
                 %{"content" => "More.", "runs_on" => %{"kind" => "salix"}},
                 task
               )
    end
  end

  # As an older node's actor could take it: a generic update that replaces a
  # Task's source refs (no protected keys there).
  defp replace_source_refs_as_older_node!(r, task, refs) do
    previous = SystemsRuntime.get_env(:salix_im, :protected_source_ref_contracts)
    SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, [])

    try do
      {:ok, _} =
        SalixIM.ConversationServer.update_group_conversation(r.group_id, task, %{
          "source_refs" => refs
        })
    after
      SystemsRuntime.put_env(:salix_im, :protected_source_ref_contracts, previous)
    end

    {:ok, %{"source_refs" => stored}} =
      SalixIM.Conversations.get_group_conversation(r.group_id, task)

    assert stored == refs
  end

  test "a Worker's child Task holds its depth and its dedup_key command by its own record, whatever its source refs become",
       %{reservation: r} do
    %{r: r, parent: parent, create: create} = worker_in_task!(r)

    work = %{
      "content" => "Convert the videos.",
      "runs_on" => %{"kind" => "salix"},
      "dedup_key" => "convert"
    }

    assert {:ok, %{"conversation_id" => routed}} = create.(r.agent_id, work, parent)

    assert {:ok, %{"conversation_id" => reporting}} =
             create.(
               r.agent_id,
               %{work | "dedup_key" => "report"} |> Map.put("report_to", "parent_task"),
               parent
             )

    {:ok, task} = SalixIM.Conversations.get_group_conversation(r.group_id, routed)

    assert task["worker_child_task"] == %{
             "origin_task_conversation_id" => parent,
             "report_to" => "router",
             "dedup" => %{
               "key" => "convert",
               "command_digest" => task["source_refs"]["dedup"]["command_digest"]
             }
           }

    # Their provenance refs lost, or another command's digest written there.
    replace_source_refs_as_older_node!(r, routed, %{
      "dedup" => %{"key" => "convert", "command_digest" => "another-command"}
    })

    replace_source_refs_as_older_node!(r, reporting, %{})

    for child <- [routed, reporting] do
      {:ok, %{"participants" => participants}} =
        SalixIM.Conversations.list_group_conversation_participants(r.group_id, child)

      [child_worker] = for %{"role_label" => "worker", "agent_id" => id} <- participants, do: id

      assert {:error, "task_depth: " <> _} =
               create.(
                 child_worker,
                 %{"content" => "More.", "runs_on" => %{"kind" => "salix"}},
                 child
               )
    end

    assert {:ok, %{"conversation_id" => ^routed, "deduplicated" => true}} =
             create.(r.agent_id, work, parent)

    assert {:error, conflict} = create.(r.agent_id, %{work | "content" => "Other work."}, parent)
    assert %{"error" => "task_dedup_conflict"} = Jason.decode!(conflict)

    # The Worker's own Task, made by the Router, still creates them.
    assert {:ok, _} =
             create.(
               r.agent_id,
               %{"content" => "One more.", "runs_on" => %{"kind" => "salix"}},
               parent
             )
  end

  test "a dedup_key create that was interrupted after its reservation is made again; a deleted one is not",
       %{reservation: r} do
    %{r: r, parent: parent, create: create} = worker_in_task!(r)

    defmodule InterruptedCreate do
      @moduledoc "Reserves the Task as the product does, then stops before making it."
      @product Salix.Bindings.AgentConversations
      defdelegate session_model(scope, choice), to: @product
      defdelegate runs_on(scope, request), to: @product
      defdelegate personal_computers(scope), to: @product
      defdelegate external_choice_messages(scope, origin, limit), to: @product
      defdelegate task_worker(scope), to: @product
      defdelegate default_task_model(scope), to: @product
      defdelegate platform_routing(), to: @product
      defdelegate select_model(context, policy, content), to: @product
      defdelegate task_status_changed(conversation), to: @product

      def create_task_conversation(group_id, delegator, target, attrs) do
        {:ok, _id, _attrs} =
          SalixIM.ConversationServer.reserve_task_conversation(group_id, delegator, target, attrs)

        {:error, :interrupted}
      end
    end

    work = %{
      "content" => "Convert the videos.",
      "title" => "Convert",
      "runs_on" => %{"kind" => "sandbox"},
      "dedup_key" => "convert"
    }

    SystemsRuntime.put_env(:salix_im, :task_create_mod, InterruptedCreate)
    assert {:error, ":interrupted"} = create.(r.agent_id, work, parent)

    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)

    assert {:ok, %{"conversation_id" => child, "inserted" => true}} =
             create.(r.agent_id, work, parent)

    # Found again: where it is and its status, with no claim that anything was
    # sent now, and the title this call gave, not the Task's own since.
    {:ok, _} =
      SalixIM.ConversationServer.update_group_conversation(r.group_id, child, %{
        "title" => "Renamed by someone"
      })

    assert {:ok, again} = create.(r.agent_id, work, parent)
    assert %{"conversation_id" => ^child, "deduplicated" => true, "title" => "Convert"} = again
    refute Map.has_key?(again, "sent")
    assert again["delivery_status"] == "exists"

    # A place with more in it than its kind is refused.
    assert {:error, refusal} =
             create.(
               r.agent_id,
               %{work | "runs_on" => %{"kind" => "sandbox", "repo" => %{"owner" => "acme"}}},
               parent
             )

    assert refusal =~ "nothing else in it"

    # A deleted Task is not made again under its key.
    :ok = SalixIM.ConversationServer.delete_group_conversation(r.group_id, child)
    assert {:error, _gone} = create.(r.agent_id, work, parent)
    assert {:error, :not_found} = SalixIM.Conversations.get_group_conversation(r.group_id, child)
  end

  test "a dedup_key create interrupted after its sandbox took the Group's last place is made again from another Session, in that sandbox",
       %{reservation: r} do
    %{r: r, parent: parent} = worker_in_task!(r)
    {:ok, _limit} = SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, 1)
    on_exit(fn -> SalixWeb.L4ES.put_sandbox_limit(r.tenant_id, nil) end)

    work = %{
      "content" => "Convert the videos.",
      "runs_on" => %{"kind" => "sandbox"},
      "dedup_key" => "convert"
    }

    create_in = fn session ->
      SalixIM.Provider.call_api(r.agent_id, "internal", "internal.task.create", %{
        "connect_id" => "internal",
        "tool_call_id" => "worker-" <> session,
        "params" => work,
        "tool_context" => %{"task_conversation_id" => parent, "session_id" => session}
      })
    end

    SystemsRuntime.put_env(:salix_im, :task_create_mod, InterruptedAfterSandbox)
    assert {:error, ":interrupted"} = create_in.(SalixStore.Ids.new_session_id())
    assert SalixStore.CodingSandboxes.live_count(r.tenant_id, r.group_id) == 1

    # Another Session of the Worker asks again: the same command, under the
    # same reservation, in the sandbox it holds already.
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Salix.Bindings.AgentConversations)

    assert {:ok, %{"conversation_id" => child, "inserted" => true}} =
             create_in.(SalixStore.Ids.new_session_id())

    assert SalixStore.CodingSandboxes.live_count(r.tenant_id, r.group_id) == 1

    assert {:ok, %{spec: %{"conversation_id" => ^child}}} =
             SalixStore.CodingSandboxes.get_by_conversation(r.tenant_id, child)

    # A different Task still finds the Group's one place taken.
    assert {:error, refusal} =
             SalixIM.Provider.call_api(r.agent_id, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "tool_call_id" => "worker-other",
               "params" => %{work | "dedup_key" => "other"},
               "tool_context" => %{"task_conversation_id" => parent}
             })

    assert refusal =~ "sandbox"
  end

  test "the Router replaces a coding Task's ACL through L4ES and a restart keeps it",
       %{reservation: r} do
    {router, r} = router_task!(r)
    :ok = CodingSandboxes.reserve(r)
    w = due!(r)
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes/#{w.spec["sandbox"]}"
    assert_received {:l4es, "POST", _, _, _}

    github = %{
      "repos" => %{"acme/api" => "write", "acme/docs" => "read"},
      "push_refs" => ["refs/heads/comma/code"],
      "anonymous" => false
    }

    {:ok, manual} = SalixIM.Provider.provider_manual("internal", router)
    operation = Enum.find(manual["apis"], &(&1["name"] == "internal.task.update"))

    assert :ok =
             SalixAgent.Tools.validate_schema(
               %{"conversation_id" => r.conversation_id, "github" => github},
               operation["input_schema"]
             )

    assert {:ok, %{"updated" => true, "github" => ^github}} = update_github(router, r, github)
    assert_received {:l4es, "PATCH", ^path, _, %{"github" => ^github}}
    assert workload(r).generation == w.generation
    refute_received {:l4es, "POST", _, _, _}
    refute_received {:l4es, "PUT", _, _, _}

    connect!(r)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert due!(r).generation == 2
    assert Answers.sandbox(path)["github"] == github
  end

  test "the Router can remove a stopped sandbox's grant without a restart restoring it",
       %{reservation: r} do
    {router, r} = router_task!(r)
    stopped!(r)
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes/#{workload(r).spec["disk"]}"

    assert {:ok, %{"github" => false, "updated" => true}} = update_github(router, r, false)
    assert_received {:l4es, "PATCH", ^path, _, %{"github" => false}}
    assert due!(r).spec["created"] == true
    assert Answers.sandbox(path)["github"] == false
  end

  test "ACL refusals and an unavailable sandbox are returned without claiming success",
       %{reservation: r} do
    {router, r} = router_task!(r)
    :ok = CodingSandboxes.reserve(r)
    assert {:error, waiting} = update_github(router, r, %{})
    assert waiting =~ "not been created"
    refute_received {:l4es, "PATCH", _, _, _}

    w = due!(r)
    path = "/api/workspaces/comma:#{r.group_id}/sandboxes/#{w.spec["sandbox"]}"
    original = Answers.sandbox(path)["github"]
    Answers.push("PATCH", 400, %{"error" => "Invalid GitHub ACL."})
    assert {:error, error} = update_github(router, r, %{"repos" => %{"acme/api" => "admin"}})
    assert error =~ "Invalid GitHub ACL."
    assert Answers.sandbox(path)["github"] == original

    Answers.push("PATCH", 503, %{"error" => "Try again later"})
    assert {:error, error} = update_github(router, r, false)
    assert error =~ "503"
    assert Answers.sandbox(path)["github"] == original

    Answers.push("PATCH", 404, %{})
    assert {:error, ":not_found"} = update_github(router, r, false)
  end

  test "ACL updates require the Task's Router participant and reject unrelated parameters",
       %{reservation: r} do
    {router, r} = router_task!(r)
    :ok = CodingSandboxes.reserve(r)
    due!(r)

    assert {:error, role_error} = update_github(r.agent_id, r, false)
    assert role_error =~ "agent role"

    {:ok, other_router} =
      SalixAgent.Control.create(
        %{"group_id" => r.group_id, "name" => "Other Router", "role" => "router"},
        r.tenant_id
      )

    assert {:error, participant_error} = update_github(other_router["agent_id"], r, false)
    assert participant_error =~ "not a Conversation participant"

    {:ok, other_group} = Salix.Control.Groups.create(%{"name" => "Other"}, r.tenant_id)

    {:ok, foreign_router} =
      SalixAgent.Control.create(
        %{"group_id" => other_group["group_id"], "name" => "Foreign Router", "role" => "router"},
        r.tenant_id
      )

    assert {:error, "conversation not found"} =
             update_github(foreign_router["agent_id"], r, false)

    assert {:error, "github must be an ACL object or false"} = update_github(router, r, true)

    assert {:error, _} =
             SalixIM.Provider.call_api(router, "internal", "internal.task.update", %{
               "connect_id" => "internal",
               "params" => %{
                 "conversation_id" => r.conversation_id,
                 "github" => false,
                 "command" => "Change something else"
               }
             })

    refute_received {:l4es, "PATCH", _, _, _}
  end

  test "a reserved sandbox is made on L4ES with its connect credential and a GitHub grant",
       %{reservation: r} do
    assert :ok = CodingSandboxes.reserve(r)
    w = due!(r)
    group = r.group_id
    path = "/api/workspaces/comma:#{group}/sandboxes"
    name = CodingSandboxes.sandbox_name("cnv_code", 1)

    assert_received {:signed, %{workspace_id: ^group}}

    assert_received {:l4es, "POST", ^path, ["Bearer assertion-for-" <> ^group], body}
    assert body["name"] == name
    assert body["keep"] == true
    assert body["semi_persistent"] == true
    refute Map.has_key?(body, "volume")
    refute Map.has_key?(body["env"], "COMMA_PERSIST_DIR")
    volume_path = "/api/workspaces/comma:#{group}/volumes"
    refute_received {:l4es, "POST", ^volume_path, _, _}
    assert body["image"] == "comma-coding"
    # The token goes to L4ES's proxy, not into the sandbox: the Task's
    # repository, pushes to its branch only.
    assert Map.keys(body["secrets"]) == ["SALIX_WORKLOAD_CREDENTIAL"]
    assert body["github_token"] == "ghu_group_token"

    assert body["github"] == %{
             "repos" => %{"acme/api" => "write"},
             "push_refs" => ["refs/heads/comma/code"]
           }

    assert body["env"]["COMMA_GIT_USER_NAME"] == "octo"
    # What a later start of the same sandbox asks again: nothing of the generation.
    assert body["metadata"] == %{"task" => "cnv_code", "workload" => w.id}

    # The credential connects as this Workload, of this generation.
    assert {:ok, %{id: id}} =
             WorkloadCredential.verify_connect(body["secrets"]["SALIX_WORKLOAD_CREDENTIAL"])

    assert id == w.id
    assert w.spec["sandbox"] == name
    assert w.spec["disk"] == name
    assert w.spec["state"] == "starting"
  end

  test "every create carries the configured node labels, [] when unconfigured",
       %{reservation: r} do
    group = r.group_id
    path = "/api/workspaces/comma:#{group}/sandboxes"

    :ok = CodingSandboxes.reserve(r)
    due!(r)
    assert_received {:l4es, "POST", ^path, _, body}
    assert body["labels"] == []

    config = SystemsRuntime.get_env(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(config, :labels, ["metal"]))
    other = %{r | conversation_id: "cnv_other", device_id: Store.device_id("cnv_other")}
    :ok = CodingSandboxes.reserve(other)
    due!(other)
    assert_received {:l4es, "POST", ^path, _, body}
    assert body["labels"] == ["metal"]
  end

  test "it commits as the Comma user who owns the Task, else as the GitHub account",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_git_author, Author)
    group = r.group_id
    path = "/api/workspaces/comma:#{group}/sandboxes"

    # The owner the Task was made for.
    :ok = CodingSandboxes.reserve(Map.put(r, :requester, "usr_ann"))
    due!(r)
    assert_received {:l4es, "POST", ^path, _, body}
    assert body["env"]["COMMA_GIT_USER_NAME"] == "Ann Lee"
    assert body["env"]["COMMA_GIT_USER_EMAIL"] == "ann@example.com"

    # A Task made with no requester: its conversation's owner.
    other = %{r | conversation_id: "cnv_other", device_id: Store.device_id("cnv_other")}
    :ok = CodingSandboxes.reserve(other)
    due!(other)
    assert_received {:l4es, "POST", ^path, _, body}
    assert body["env"]["COMMA_GIT_USER_EMAIL"] == "owner@example.com"

    # A repo-less sandbox never receives the host's personal email or name in env.
    repoless = %{
      r
      | conversation_id: "cnv_repoless",
        device_id: Store.device_id("cnv_repoless"),
        repo: nil
    }

    :ok = CodingSandboxes.reserve(Map.put(repoless, :requester, "usr_ann"))
    due!(repoless)
    assert_received {:l4es, "POST", ^path, _, body}
    refute Map.has_key?(body["env"], "COMMA_GIT_USER_NAME")
    refute Map.has_key?(body["env"], "COMMA_GIT_USER_EMAIL")
  end

  test "with a release's image manifest, the workspace gets that image, its older ones removed",
       %{reservation: r} do
    manifest =
      "https://cue-release.test/coding-sandbox/inputs/#{SystemsRuntime.Proc.unique_integer([:positive])}.json"

    manifest_path = URI.parse(manifest).path

    config = SystemsRuntime.get_env(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(config, :image_manifest, manifest))
    sha = String.duplicate("ab", 32)
    name = "comma-" <> String.slice(sha, 0, 12)
    images = "/api/workspaces/comma:#{r.group_id}/images"

    # Not published yet: the sandbox waits, and says why.
    :ok = CodingSandboxes.reserve(r)
    Answers.push({"GET", manifest_path}, 404, %{})
    w = due!(r)
    assert w.spec["state"] == "starting"
    assert w.spec["reason"] =~ "not published yet"
    refute_received {:l4es, "POST", "/api/workspaces/" <> _, _, _}

    # Published without a dm-verity descriptor: L4ES could not boot it.
    Answers.push({"GET", manifest_path}, 200, %{"rootfs_sha256" => sha})
    assert due!(r).spec["reason"] =~ "dm-verity"
    refute_received {:l4es, "POST", "/api/workspaces/" <> _, _, _}

    verity = %{
      "root_hash" => String.duplicate("cd", 32),
      "salt" => String.duplicate("ef", 32),
      "data_blocks" => 6
    }

    Answers.push({"GET", manifest_path}, 200, %{"rootfs_sha256" => sha, "verity" => verity})

    Answers.push({"GET", images}, 200, %{
      "images" => [%{"name" => "comma-0123456789ab", "sha256" => "00"}]
    })

    due!(r)
    assert_received {:l4es, "DELETE", path, _, _}
    assert path == images <> "/comma-0123456789ab"

    assert_received {:l4es, "POST", ^images, _,
                     %{"name" => ^name, "url" => url, "sha256" => ^sha, "verity" => ^verity}}

    assert url == "https://cue-release.test/coding-sandbox/" <> sha
    assert_received {:l4es, "POST", _, _, %{"image" => ^name}}

    # Made so lately, nothing is asked again.
    assert_received {:l4es, "GET", ^images, _, _}
    assert {:ok, ^name} = SalixWeb.L4ES.ensure_image(r.group_id)
    refute_received {:l4es, "GET", ^images, _, _}

    # Once forgotten, a workspace that has it only uses it.
    SalixWeb.L4ESRecent.forget(r.group_id)
    Answers.push({"GET", images}, 200, %{"images" => [%{"name" => name, "sha256" => sha}]})
    assert {:ok, ^name} = SalixWeb.L4ES.ensure_image(r.group_id)
    assert_received {:l4es, "GET", ^images, _, _}
    refute_received {:l4es, "POST", ^images, _, _}
  end

  test "an image refused for a stale remembered epoch before the generation decided one is asked again",
       %{reservation: r} do
    manifest =
      "https://cue-release.test/coding-sandbox/inputs/#{SystemsRuntime.Proc.unique_integer([:positive])}.json"

    config = SystemsRuntime.get_env(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(config, :image_manifest, manifest))
    sha = String.duplicate("34", 32)
    images = workspace_path(r) <> "/images"
    sandboxes = workspace_path(r) <> "/sandboxes"

    Answers.push({"GET", URI.parse(manifest).path}, 200, %{
      "rootfs_sha256" => sha,
      "verity" => %{
        "root_hash" => String.duplicate("cd", 32),
        "salt" => String.duplicate("ef", 32),
        "data_blocks" => 6
      }
    })

    for _ <- 1..2, do: Answers.push({"GET", images}, 200, %{"images" => []})
    # Another node suspended and resumed the workspace; this one remembers epoch 0.
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})
    SalixWeb.L4ESRecent.remember({:epoch, r.group_id, :current}, 0)
    :ok = CodingSandboxes.reserve(r)
    before = workload(r)

    w = capture_log(fn -> due!(r) end) && workload(r)
    assert_received {:l4es_epoch, "POST", ^images, ["0"]}
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    assert w.generation == before.generation
    assert w.spec["state"] == "starting"

    w = due!(r)
    assert_received {:l4es_epoch, "POST", ^images, ["2"]}
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
    assert w.spec["l4es_epoch"] == 2
  end

  test "an image removed in L4ES since this node remembered it is added again, and the Task does not fail",
       %{reservation: r} do
    manifest =
      "https://cue-release.test/coding-sandbox/inputs/#{SystemsRuntime.Proc.unique_integer([:positive])}.json"

    config = SystemsRuntime.get_env(:salix_web, :l4es)
    SystemsRuntime.put_env(:salix_web, :l4es, Keyword.put(config, :image_manifest, manifest))
    sha = String.duplicate("12", 32)
    name = "comma-" <> String.slice(sha, 0, 12)
    images = "/api/workspaces/comma:#{r.group_id}/images"
    sandboxes = "/api/workspaces/comma:#{r.group_id}/sandboxes"

    verity = %{
      "root_hash" => String.duplicate("cd", 32),
      "salt" => String.duplicate("ef", 32),
      "data_blocks" => 6
    }

    Answers.push({"GET", URI.parse(manifest).path}, 200, %{
      "rootfs_sha256" => sha,
      "verity" => verity
    })

    # This node added the image lately; another release's node removed it since.
    SalixWeb.L4ESRecent.remember({:image, r.group_id, sha}, name)
    :ok = CodingSandboxes.reserve(r)
    Answers.push({"POST", sandboxes}, 400, %{"error" => "There is no image #{name}."})
    w = due!(r)
    assert_received {:l4es, "POST", ^sandboxes, _, %{"image" => ^name}}
    refute_received {:l4es, "GET", ^images, _, _}
    assert w.spec["state"] == "starting"
    assert w.spec["reason"] =~ "There is no image"
    assert Task.messages() == []

    # The next create asks L4ES again, adds the image and makes the sandbox.
    Answers.push({"GET", images}, 200, %{"images" => []})
    w = due!(r)
    assert_received {:l4es, "GET", ^images, _, _}
    assert_received {:l4es, "POST", ^images, _, %{"name" => ^name, "sha256" => ^sha}}
    assert_received {:l4es, "POST", ^sandboxes, _, %{"image" => ^name}}
    assert w.spec["created"] == true
  end

  defmodule Members do
    @moduledoc "The Workspace's members, as the product names them."
    def members(_tenant, _group),
      do:
        {:ok,
         [
           %{subject: "usr_kept", email: "kept@example.com"},
           %{subject: "usr_new", email: "new@example.com"}
         ]}
  end

  test "the Workspace's members become the L4ES workspace's before a sandbox is made",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_members, Members)
    :ok = CodingSandboxes.reserve(r)
    members = "/api/workspaces/comma:#{r.group_id}/members"

    Answers.push({"GET", members}, 200, %{
      "members" => [
        %{"provider" => "comma", "subject" => "usr_gone"},
        %{"provider" => "comma", "subject" => "usr_kept"}
      ]
    })

    w = due!(r)

    assert_received {:l4es, "POST", ^members, _,
                     %{"subject" => "usr_new", "email" => "new@example.com"}}

    assert_received {:l4es, "DELETE", path, _, _}
    assert path == members <> "/usr_gone"
    refute_received {:l4es, "POST", ^members, _, %{"subject" => "usr_kept"}}
    assert_received {:l4es, "POST", "/api/workspaces/comma:" <> _, _, %{"name" => _}}
    assert w.spec["created"] == true

    # The same members, synced lately: nothing is asked again; others are synced.
    assert_received {:l4es, "GET", ^members, _, _}
    {:ok, same} = Members.members(nil, nil)
    assert :ok = SalixWeb.L4ES.set_members(r.group_id, Enum.reverse(same), epoch: 0)
    refute_received {:l4es, "GET", ^members, _, _}

    Answers.push({"GET", members}, 200, %{
      "members" => [%{"provider" => "comma", "subject" => "usr_kept"}]
    })

    assert :ok = SalixWeb.L4ES.set_members(r.group_id, [%{subject: "usr_kept"}], epoch: 0)
    assert_received {:l4es, "GET", ^members, _, _}

    # Returning to a previous set must restore it, not reuse that set's old cache entry.
    Answers.push({"GET", members}, 200, %{
      "members" => [%{"provider" => "comma", "subject" => "usr_kept"}]
    })

    assert :ok = SalixWeb.L4ES.set_members(r.group_id, same, epoch: 0)
    assert_received {:l4es, "GET", ^members, _, _}
    assert_received {:l4es, "POST", ^members, _, %{"subject" => "usr_new"}}
  end

  test "members L4ES could not take hold no sandbox back", %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_members, Members)
    :ok = CodingSandboxes.reserve(r)

    Answers.push({"GET", "/api/workspaces/comma:#{r.group_id}/members"}, 503, %{
      "error" => "unavailable"
    })

    w = due!(r)
    assert_received {:l4es, "POST", "/api/workspaces/comma:" <> _, _, %{"name" => _}}
    assert w.spec["created"] == true
  end

  defp workspace_path(r), do: "/api/workspaces/comma:#{r.group_id}"
  defp lifecycle_path(r), do: workspace_path(r) <> "/lifecycle"

  test "Workspace suspension fences the member's run and new work resumes its disk", %{
    reservation: r
  } do
    a = plain_shared!(r)
    b = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "comma/after-resume")
    assert :ok = CodingSandboxes.reserve(a)
    starting = due!(a)
    name = starting.spec["disk"]
    path = sandbox_path(a)
    connect!(a)
    assert :ok = CodingSandboxes.reserve(b)
    assert due!(b).spec["state"] == "ready"
    assert workload(b).id == starting.id

    assert_received {:l4es, "POST", _, _,
                     %{"name" => ^name, "secrets" => %{"SALIX_WORKLOAD_CREDENTIAL" => credential}}}

    assert :ok = CodingSandboxes.suspend_group(a.tenant_id, a.group_id)
    assert %{"state" => "stopped"} = Answers.sandbox(path)
    stopped = workload(a)
    assert stopped.generation == starting.generation + 1
    assert %{"state" => "stopped", "disk" => ^name} = stopped.spec
    assert workload(b).generation == stopped.generation
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)

    assert :ok = CodingSandboxes.resume_group(a.tenant_id, a.group_id)
    assert due!(a).spec["state"] == "stopped"
    sandboxes = workspace_path(a) <> "/sandboxes"
    refute_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}

    reply!(a)
    assert :ok = CodingSandboxes.wake(a.group_id, a.device_id, a.conversation_id)
    assert due!(a).generation == stopped.generation + 1
    assert %{"disk" => ^name, "l4es_epoch" => 2} = due!(a).spec
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
    connect!(a)
    due!(a)
    assert_received {:l4es_epoch, "PUT", _, ["2"]}
    assert_received {:l4es_epoch, "PATCH", ^path, ["2"]}
  end

  test "Workspace retirement fences a shared run and refuses another attachment", %{
    reservation: r
  } do
    a = plain_shared!(r)
    b = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "comma/b")
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    starting = due!(a)

    Answers.push({"POST", lifecycle_path(a)}, 200, %{
      "state" => "retiring",
      "settled" => false,
      "pending_sandboxes" => 1
    })

    assert {:error, {:sandbox_unavailable, {:not_settled, 1}}} =
             CodingSandboxes.retire_group(a.tenant_id, a.group_id)

    retiring = workload(a)
    assert %{"retiring" => true, "state" => "ended"} = retiring.spec
    assert retiring.generation == starting.generation + 1
    assert %{"retiring" => true} = workload(b).spec

    new_task = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "comma/c")
    assert {:error, :retired} = CodingSandboxes.reserve(new_task)
    assert :ok = CodingSandboxes.retire_group(a.tenant_id, a.group_id)
    assert %{"retired" => true, "disk" => nil} = workload(a).spec
    assert %{"retired" => true} = workload(b).spec
    assert {:error, :retired} = CodingSandboxes.reserve(new_task)
    assert {:error, :retired} = Store.advance(starting.id)

    reply!(b)
    assert :ok = CodingSandboxes.wake(b.group_id, b.device_id, b.conversation_id)
    assert due!(b).generation == retiring.generation
    sandboxes = workspace_path(a) <> "/sandboxes"
    assert_received {:l4es, "POST", ^sandboxes, _, _}
    refute_received {:l4es, "POST", ^sandboxes, _, _}
  end

  test "an unanswered shared create at an older Workspace epoch fences its run and keeps attachments",
       %{reservation: r} do
    a = plain_shared!(r)
    b = shared_repo(a, SalixStore.Ids.new_conversation_id(), "api", "comma/b")
    assert :ok = CodingSandboxes.reserve(a)
    assert :ok = CodingSandboxes.reserve(b)
    before = due!(a)
    name = before.spec["disk"]
    assert {:ok, credential} = WorkloadCredential.issue_connect(before.id, before.generation)
    assert {:ok, _} = WorkloadCredential.verify_connect(credential)

    assert {:ok, _} = Store.update(before.id, &{:ok, Map.put(&1.spec, "created", false)})
    Answers.put_workspace(workspace_path(a), %{"comma_epoch" => 2})

    capture_log(fn -> due!(a) end)
    next = workload(a)
    assert %{"state" => "starting", "disk" => ^name, "l4es_epoch" => nil} = next.spec
    assert next.generation == before.generation + 1
    assert next.allocation_id != before.allocation_id
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)
    assert workload(b).id == before.id
    assert workload(b).generation == next.generation

    assert %{"disk" => ^name, "l4es_epoch" => 2} = due!(a).spec
    sandboxes = workspace_path(a) <> "/sandboxes"
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
  end

  test "a suspension has L4ES fence the workspace, then fences the run and its credential",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    started = due!(r)
    connect!(r)

    assert_received {:l4es, "POST", "/api/workspaces/comma:" <> _, _,
                     %{"name" => name, "secrets" => %{"SALIX_WORKLOAD_CREDENTIAL" => credential}}}

    lifecycle = lifecycle_path(r)
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert_received {:l4es, "POST", ^lifecycle, _, %{"action" => "suspend"}}
    assert Answers.workspace(workspace_path(r))["comma_state"] == "suspended"
    assert Answers.sandbox(workspace_path(r) <> "/sandboxes/" <> name)["state"] == "stopped"

    w = workload(r)
    assert w.spec["state"] == "stopped"
    assert w.spec["disk"] == name
    assert w.generation == started.generation + 1
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)

    # Run again by its job: L4ES answers it settled, and the run is not fenced again.
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert workload(r).generation == w.generation
  end

  test "a suspension L4ES has not settled is run again", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)

    Answers.push({"POST", lifecycle_path(r)}, 200, %{
      "state" => "suspended",
      "settled" => false,
      "pending_sandboxes" => 1
    })

    assert {:error, {:sandbox_unavailable, {:not_settled, 1}}} =
             CodingSandboxes.suspend_group(r.tenant_id, r.group_id)

    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
  end

  test "a suspension fences the credential of a sandbox that already stopped, and keeps its state",
       %{reservation: r} do
    ended = ended!(r)
    {:ok, credential} = WorkloadCredential.issue_connect(ended.id, ended.generation)
    assert {:ok, _} = WorkloadCredential.verify_connect(credential)

    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    w = workload(r)
    assert w.spec["state"] == "ended"
    assert w.generation == ended.generation + 1
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)
  end

  test "a create that read the epoch before L4ES fenced the workspace is refused, and deletes nothing",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_members, Members)
    :ok = CodingSandboxes.reserve(r)
    # This node read epoch 0; another suspended the workspace in L4ES since.
    assert {:ok, 0} = SalixWeb.L4ES.workspace_epoch(r.group_id)
    Answers.put_workspace(workspace_path(r), %{"comma_state" => "suspended", "comma_epoch" => 1})

    w = capture_log(fn -> due!(r) end) && workload(r)
    sandboxes = workspace_path(r) <> "/sandboxes"
    members = workspace_path(r) <> "/members"
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}
    refute_received {:l4es, "DELETE", _, _, _}
    refute_received {:l4es, "POST", ^members, _, _}
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false
    assert w.spec["reason"] =~ "workspace_suspended"

    # Asked again at the epoch its run was decided at, and nothing resumes
    # the workspace.
    capture_log(fn -> due!(r) end)
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}
    refute_received {:l4es, "POST", "/api/workspaces/" <> _, _, %{"action" => _}}
  end

  defmodule ResumeFenced do
    @moduledoc "A Workspace admitted here, told when L4ES holds its workspace suspended."
    def admitted?(_tenant, _group), do: true

    def resume_fenced(tenant, group) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.get_env(:salix_web, :coding_test_pid),
        {:resume_fenced, tenant, group}
      )

      :ok
    end
  end

  test "a create L4ES refuses as suspended in a Workspace admitted here asks for its resumption",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, ResumeFenced)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :sandbox_admission) end)
    :ok = CodingSandboxes.reserve(r)
    assert {:ok, 0} = SalixWeb.L4ES.workspace_epoch(r.group_id)
    Answers.put_workspace(workspace_path(r), %{"comma_state" => "suspended", "comma_epoch" => 1})

    w = capture_log(fn -> due!(r) end) && workload(r)
    tenant = r.tenant_id
    group = r.group_id
    assert_received {:resume_fenced, ^tenant, ^group}
    assert w.spec["state"] == "starting"
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "a remake deletes only under the epoch it read", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    w = due!(r)
    sandbox = sandbox_path(r)

    Answers.push("POST", 409, %{
      "error" =>
        "disk_gib is fixed for this sandbox; create a new sandbox to change its disk layout."
    })

    {:ok, _} = Store.update(w.id, fn w -> {:ok, Map.merge(w.spec, %{"created" => false})} end)

    capture_log(fn -> due!(r) end)
    assert_received {:l4es_epoch, "DELETE", ^sandbox, ["0"]}
  end

  test "a check of a generation a suspension fenced asks L4ES for no sandbox", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    stale = workload(r)
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert workload(r).spec["state"] == "stopped"

    capture_log(fn -> CodingSandboxes.check(stale) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    assert workload(r).spec["sandbox"] == nil
  end

  defmodule Refused do
    @moduledoc "A Workspace that may run no sandbox."
    def admitted?(_tenant, _group), do: false
  end

  test "a Workspace suspended after its sandbox was placed gets none made", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, Refused)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :sandbox_admission) end)

    w = due!(r)
    sandboxes = workspace_path(r) <> "/sandboxes"
    refute_received {:l4es, "POST", ^sandboxes, _, _}
    assert w.spec["state"] == "failed"
  end

  test "with sandboxes off here, a suspension still fences the runs and answers that L4ES is owed",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    before = workload(r)
    SystemsRuntime.put_env(:salix_web, :l4es, [])

    assert {:error, {:sandbox_unavailable, :l4es_disabled}} =
             CodingSandboxes.suspend_group(r.tenant_id, r.group_id)

    assert workload(r).generation == before.generation + 1
    refute_received {:l4es, _, _, _, _}
  end

  test "a retirement has L4ES retire the workspace, then retires each Workload, and no wake restarts one",
       %{reservation: r} do
    ended = ended!(r)

    Answers.push({"POST", lifecycle_path(r)}, 200, %{
      "state" => "retiring",
      "settled" => false,
      "pending_sandboxes" => 1
    })

    assert {:error, {:sandbox_unavailable, {:not_settled, 1}}} =
             CodingSandboxes.retire_group(r.tenant_id, r.group_id)

    w = workload(r)
    assert w.spec["state"] == "ended"
    assert w.spec["retiring"] == true
    refute w.spec["retired"]
    assert w.generation == ended.generation + 1

    assert :ok = CodingSandboxes.retire_group(r.tenant_id, r.group_id)
    lifecycle = lifecycle_path(r)
    assert_received {:l4es, "POST", ^lifecycle, _, %{"action" => "retire"}}
    w = workload(r)
    assert w.spec["retired"] == true
    refute Map.has_key?(w.spec, "retiring")
    assert w.spec["disk"] == nil
    assert w.generation == ended.generation + 1

    # The Task taken up again, with a reply: no next run of a retired Workload.
    Task.set_status("active")
    reply!(r)
    capture_log(fn -> :ok = CodingSandboxes.wake(r.group_id, r.device_id) end)
    assert workload(r).generation == w.generation
  end

  test "a reactivated Workspace's L4ES workspace is resumed at its binding version",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id, binding_version: 2)
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 3)
    lifecycle = lifecycle_path(r)

    assert_received {:l4es, "POST", ^lifecycle, _,
                     %{"action" => "suspend", "binding_version" => 2}}

    assert_received {:l4es, "POST", ^lifecycle, _,
                     %{"action" => "resume", "binding_version" => 3}}

    assert %{"comma_state" => "active", "comma_epoch" => 2} =
             Answers.workspace(workspace_path(r))
  end

  test "a suspension older than a resumption L4ES applied is done, and fences no run",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 4)
    before = workload(r)

    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id, binding_version: 3)
    assert Answers.workspace(workspace_path(r))["comma_state"] == "active"
    assert workload(r).generation == before.generation
  end

  test "a suspension has L4ES fence a workspace this node has no Workload of",
       %{reservation: r} do
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    lifecycle = lifecycle_path(r)
    assert_received {:l4es, "POST", ^lifecycle, _, %{"action" => "suspend"}}
    assert Answers.workspace(workspace_path(r))["comma_state"] == "suspended"
  end

  test "a suspension of a workspace L4ES is still retiring is not settled", %{reservation: r} do
    Answers.put_workspace(workspace_path(r), %{"comma_state" => "retiring", "comma_epoch" => 1})

    assert {:error, {:sandbox_unavailable, {:not_settled, 1}}} =
             CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
  end

  test "a create refused while its sandbox stops deletes no disk, even once it stopped",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    w = due!(r)
    sandbox = sandbox_path(r)
    {:ok, _} = Store.update(w.id, fn w -> {:ok, Map.merge(w.spec, %{"created" => false})} end)

    Answers.push("POST", 409, %{
      "error" => "The sandbox is still stopping; retry start after it has stopped."
    })

    # Stopped between the refusal and the read.
    Answers.push({"GET", sandbox}, 200, %{"state" => "stopped"})

    w = capture_log(fn -> due!(r) end) && workload(r)
    refute_received {:l4es, "DELETE", _, _, _}
    assert w.spec["disk"] == CodingSandboxes.sandbox_name("cnv_code", 1)
    assert w.spec["reason"] =~ "still stopping"

    # The next check starts it from its kept disk.
    assert due!(r).spec["created"] == true
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "a stop L4ES refuses for a fenced workspace leaves nothing to stop again",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    # Another node suspended the workspace in L4ES, which stopped the sandbox.
    Answers.put_workspace(workspace_path(r), %{"comma_state" => "suspended", "comma_epoch" => 1})

    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    w = due!(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    stop = workspace_path(r) <> "/sandboxes/" <> name <> "/stop"
    assert_received {:l4es_epoch, "STOP", ^stop, ["0"]}
    assert w.spec["state"] == "ended"
    assert w.spec["leftover"] == []
  end

  # A Task's sandbox, made at the workspace's epoch `epoch`, runs; the Task ends.
  defp ended_at_epoch!(r, epoch, after_start) do
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => epoch})
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    after_start.()
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    capture_log(fn -> due!(r) end) && workload(r)
  end

  test "a stop refused for an epoch after its run's is done, and never sent at that epoch",
       %{reservation: r} do
    # Another node suspended and resumed the workspace since the run was made
    # at epoch 1: L4ES stopped that run, and the sandbox may run for another.
    w =
      ended_at_epoch!(r, 1, fn ->
        Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 3})
      end)

    stop = sandbox_path(r) <> "/stop"
    assert_received {:l4es_epoch, "STOP", ^stop, ["1"]}
    refute_received {:l4es_epoch, "STOP", ^stop, ["3"]}
    assert w.spec["state"] == "ended"
    assert w.spec["leftover"] == []
  end

  test "a stop of a run recorded without its epoch is sent at epoch 0, never at a later one",
       %{reservation: r} do
    # A run from before runs kept their epoch ran at 0. The workspace was
    # suspended and resumed since, to epoch 2: L4ES stopped that run, and the
    # same sandbox may run for a later one.
    w =
      ended_at_epoch!(r, 0, fn ->
        {:ok, _} = Store.update(workload(r).id, &{:ok, Map.delete(&1.spec, "l4es_epoch")})
        Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})
      end)

    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    stop = workspace_path(r) <> "/sandboxes/" <> name <> "/stop"
    assert_received {:l4es_epoch, "STOP", ^stop, ["0"]}
    refute_received {:l4es_epoch, "STOP", ^stop, ["2"]}
    assert w.spec["leftover"] == []
  end

  test "a run made at epoch 2 is stopped at 2, whatever epoch this node remembers",
       %{reservation: r} do
    w =
      ended_at_epoch!(r, 2, fn ->
        # Made by another node; this one still remembers epoch 0.
        SalixWeb.L4ESRecent.remember({:epoch, r.group_id, :current}, 0)
      end)

    stop = sandbox_path(r) <> "/stop"
    assert_received {:l4es_epoch, "STOP", ^stop, ["2"]}
    assert w.spec["leftover"] == []
  end

  test "a create asked again after a suspension and resumption starts the next generation",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    assert before.spec["l4es_epoch"] == 0
    # Its create was never answered; the workspace was suspended and resumed
    # since. The Task's last Message is a status a wake would not start for.
    {:ok, _} = Store.update(before.id, &{:ok, Map.put(&1.spec, "created", false)})
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})
    system_message!(r, "provider status")

    capture_log(fn -> due!(r) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}
    w = workload(r)
    assert w.generation > before.generation
    assert w.spec["state"] == "starting"
    assert w.spec["l4es_epoch"] == nil

    # The next generation is decided at the workspace's epoch now.
    assert due!(r).spec["l4es_epoch"] == 2
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
  end

  test "a create recorded before runs kept their epoch is asked again at 0",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)

    {:ok, _} =
      Store.update(before.id, fn w ->
        {:ok, w.spec |> Map.delete("l4es_epoch") |> Map.put("created", false)}
      end)

    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})

    capture_log(fn -> due!(r) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}
    refute_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
    assert workload(r).generation > before.generation
    assert due!(r).spec["l4es_epoch"] == 2
  end

  test "a check that read an older epoch writes nothing over the epoch another decided",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    stale = workload(r)
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 1})
    made = due!(r)
    assert made.spec["l4es_epoch"] == 1

    # A slower check of the same generation read epoch 0 before.
    SalixWeb.L4ESRecent.remember({:epoch, r.group_id, :current}, 0)
    capture_log(fn -> CodingSandboxes.check(stale) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    refute_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}
    w = workload(r)
    assert w.spec["l4es_epoch"] == 1
    assert w.spec["sandbox"] == made.spec["sandbox"]
    assert w.generation == made.generation
  end

  test "a check that read the disk before a remake writes nothing over the new one",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    stale = workload(r)
    made = due!(r)
    name = made.spec["sandbox"]
    sandboxes = workspace_path(r) <> "/sandboxes"
    assert_received {:l4es, "POST", ^sandboxes, _, %{"name" => ^name}}

    # Remade on a new disk in the same generation and epoch.
    {:ok, _} =
      Store.update(made.id, fn w ->
        {:ok, Map.merge(w.spec, %{"disk" => name <> "-r1", "created" => false})}
      end)

    capture_log(fn -> CodingSandboxes.check(stale) end)
    refute_received {:l4es, "POST", ^sandboxes, _, %{"name" => ^name}}
    assert workload(r).spec["disk"] == name <> "-r1"
  end

  # A Workload whose create, made at epoch 0, was never answered; the
  # workspace was suspended and resumed since, to epoch 2.
  defp unanswered_across_epochs!(r) do
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    {:ok, _} = Store.update(before.id, &{:ok, Map.put(&1.spec, "created", false)})
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})
    workload(r)
  end

  test "a next generation started for a later epoch is fenced by a suspension, and no resumption starts it",
       %{reservation: r} do
    before = unanswered_across_epochs!(r)
    capture_log(fn -> due!(r) end)
    assert workload(r).generation > before.generation

    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert workload(r).spec["state"] == "stopped"
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id)

    assert %{"comma_epoch" => 4} = Answers.workspace(workspace_path(r))
    capture_log(fn -> due!(r) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    refute_received {:l4es_epoch, "POST", ^sandboxes, ["4"]}
    assert workload(r).spec["state"] == "stopped"
  end

  test "a next generation started for a later epoch keeps no start budget of its remade run",
       %{reservation: r} do
    before = unanswered_across_epochs!(r)
    # Remade 290 s ago, within its start budget.
    remade = DateTime.add(SystemsClock.utc_now(), -290, :second) |> DateTime.to_iso8601()
    {:ok, _} = Store.update(before.id, &{:ok, Map.put(&1.spec, "remade_at", remade)})
    capture_log(fn -> due!(r) end)
    w = workload(r)
    assert w.generation > before.generation
    assert w.spec["remade_at"] == nil

    # Past the remade run's budget, within the next generation's.
    SystemsClock.advance(20_000)
    w = due!(r)
    assert w.spec["state"] == "starting"
    sandboxes = workspace_path(r) <> "/sandboxes"
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
  end

  test "two checks of the same generation refused for a later epoch start one next generation",
       %{reservation: r} do
    stale = unanswered_across_epochs!(r)
    capture_log(fn -> CodingSandboxes.check(stale) end)
    next = workload(r)
    assert next.generation > stale.generation

    capture_log(fn -> CodingSandboxes.check(stale) end)
    assert workload(r).generation == next.generation
  end

  test "a resumption fences a stopped run recorded before runs kept their epoch",
       %{reservation: r} do
    stopped = idle_stopped!(r)
    {:ok, _} = Store.update(stopped.id, &{:ok, Map.delete(&1.spec, "l4es_epoch")})
    {:ok, credential} = WorkloadCredential.issue_connect(stopped.id, stopped.generation)

    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
    assert workload(r).generation == stopped.generation + 1
    assert {:error, :invalid_workload_credential} = WorkloadCredential.verify_connect(credential)
  end

  test "a stopped disk's ACL is written at the workspace's epoch now, a running one's at its run's",
       %{reservation: r} do
    acl = %{"repos" => %{"acme/api" => "read"}}
    stopped = idle_stopped!(r)
    path = workspace_path(r) <> "/sandboxes/" <> stopped.spec["disk"]
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id)

    assert {:ok, _} = CodingSandboxes.update_github(r.group_id, r.conversation_id, acl)
    assert_received {:l4es_epoch, "PATCH", ^path, ["2"]}
  end

  test "a running sandbox's ACL names its run's epoch, and a later one's sandbox gets none",
       %{reservation: r} do
    acl = %{"repos" => %{"acme/api" => "read"}}
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    path = sandbox_path(r)
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})

    assert {:error, {:workspace_epoch_mismatch, 2}} =
             CodingSandboxes.update_github(r.group_id, r.conversation_id, acl)

    assert_received {:l4es_epoch, "PATCH", ^path, ["0"]}
    refute_received {:l4es_epoch, "PATCH", ^path, ["2"]}
  end

  test "a token replaced late names its run's epoch, and no later run's sandbox gets it",
       %{reservation: r} do
    expires = SystemsClock.system_time(:millisecond) + 180_000
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_group_token", expires})
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 1})
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    path = sandbox_path(r) <> "/github_token"
    # The workspace was suspended and resumed since, at epoch 3.
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 3})

    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_next", expires + 1})
    SystemsClock.advance(135_000)
    capture_log(fn -> CodingSandboxes.check_due() end)
    assert_received {:l4es_epoch, "PUT", ^path, ["1"]}
    refute_received {:l4es_epoch, "PUT", ^path, ["3"]}
    assert workload(r).spec["github_expires_at"] == expires
  end

  test "a create refused until its sandbox stops to change its image keeps its disk",
       %{reservation: r} do
    stopped!(r)

    Answers.push("POST", 409, %{
      "error" => "Stop the sandbox before changing image, CPU, env, labels, or required_secrets."
    })

    w = capture_log(fn -> due!(r) end) && workload(r)
    refute_received {:l4es, "DELETE", _, _, _}
    assert w.spec["disk"] == CodingSandboxes.sandbox_name("cnv_code", 1)
    assert due!(r).spec["created"] == true
  end

  test "a resumption whose answer was lost fences the runs of before when asked again",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    connect!(r)
    # L4ES fenced the workspace for the newer binding; its answer never came.
    Answers.lifecycle(workspace_path(r), %{"action" => "resume", "binding_version" => 5})

    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
    w = workload(r)
    assert w.generation == before.generation + 1
    assert w.spec["state"] == "stopped"
  end

  test "a resumption asked again fences no run made at the resumed epoch since",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)

    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    made = due!(r)
    assert made.spec["l4es_epoch"] == 1

    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
    w = workload(r)
    assert w.generation == made.generation
    assert w.spec["sandbox"] == made.spec["sandbox"]
  end

  # Fable seat, R7: a check on another node makes the second Workload's
  # sandbox at the next epoch while the resumption fences the first here.
  test "a sandbox made at the next epoch during a fenced resumption keeps its Workload",
       %{reservation: r} do
    other = %{r | conversation_id: "cnv_other", device_id: Store.device_id("cnv_other")}
    :ok = CodingSandboxes.reserve(r)
    :ok = CodingSandboxes.reserve(other)

    # Fenced in id order: the first has a sandbox, so its fence counts an end
    # (the hook); the second is still starting, with none.
    [first, second] = Enum.sort_by([r, other], &workload(&1).id)

    {:ok, _} =
      Store.update(workload(second).id, fn w ->
        {:ok, Map.put(w.spec, "next_check_at", "9999-12-31T00:00:00Z")}
      end)

    assert is_binary(due!(first).spec["sandbox"])
    stale = workload(second)
    assert stale.spec["state"] == "starting"
    assert is_nil(stale.spec["sandbox"])

    fired = :counters.new(1, [])
    handler = "race-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:salix_web, :sandbox, :end],
        fn _event, _measurements, _metadata, _config ->
          if :counters.get(fired, 1) == 0 do
            :counters.add(fired, 1, 1)
            CodingSandboxes.check(stale)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {result, _log} =
      with_log(fn ->
        CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
      end)

    assert result == :ok
    assert :counters.get(fired, 1) == 1
    assert %{"comma_state" => "active", "comma_epoch" => 1} = Answers.workspace(workspace_path(r))

    sandboxes = workspace_path(r) <> "/sandboxes"
    name = CodingSandboxes.sandbox_name(second.conversation_id, stale.generation)
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["1"]}
    assert Answers.sandbox(sandboxes <> "/" <> name)["state"] != "stopped"

    # Made at the resumed epoch, it is not fenced: its Workload still holds it.
    w = workload(second)
    assert w.spec["sandbox"] == name
    assert w.generation == stale.generation
  end

  test "a newer binding resumed while L4ES held the workspace active fences each run here",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    connect!(r)

    # Its suspension reached neither node: L4ES fences it in a next epoch.
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
    assert %{"comma_state" => "active", "comma_epoch" => 1} = Answers.workspace(workspace_path(r))
    w = workload(r)
    assert w.generation == before.generation + 1
    assert w.spec["state"] == "stopped"

    # Run again, it fences nothing more.
    assert :ok = CodingSandboxes.resume_group(r.tenant_id, r.group_id, binding_version: 5)
    assert workload(r).generation == w.generation
  end

  test "with sandboxes off here, a resumption of a Group with Workloads is retried",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    SystemsRuntime.put_env(:salix_web, :l4es, [])

    assert {:error, {:sandbox_unavailable, :l4es_disabled}} =
             CodingSandboxes.resume_group(r.tenant_id, r.group_id)
  end

  # Fable seat, R8: the workspace is active at epoch 2 after a suspension and
  # resumption on another node, and this node still remembers epoch 0. The
  # Task's last Message is an event (its status, published when it was made
  # active again), which wakes nothing.
  test "a first create refused for a stale remembered epoch still gets the Task its sandbox",
       %{reservation: r} do
    Answers.put_workspace(workspace_path(r), %{"comma_epoch" => 2})
    SalixWeb.L4ESRecent.remember({:epoch, r.group_id, :current}, 0)

    {:ok, _} =
      Task.append(r.group_id, r.conversation_id, nil, %{
        "kind" => "app_event",
        "actor_type" => "system",
        "content" => "active",
        "client_request_id" => "status-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    :ok = CodingSandboxes.reserve(r)
    before = workload(r)
    assert before.spec["state"] == "starting"

    capture_log(fn -> due!(r) end)
    sandboxes = workspace_path(r) <> "/sandboxes"
    # The create named the remembered epoch, and L4ES refused it.
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["0"]}

    # The Task still has a sandbox on its way, in a next generation...
    w = workload(r)
    assert w.spec["state"] == "starting"
    assert w.generation > before.generation

    # ...made at the workspace's epoch now.
    capture_log(fn -> due!(r) end)
    assert_received {:l4es_epoch, "POST", ^sandboxes, ["2"]}
  end

  test "a coding Task's terminal link names the sandbox its creates make", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    url = "https://l4es.test/t/comma:#{r.group_id}/#{name}"

    assert CodingSandboxes.terminal_urls(r.group_id, ["cnv_code", "cnv_none"]) == %{
             "cnv_code" => url
           }

    # Made, the sandbox is the one the link names.
    assert due!(r).spec["sandbox"] == name
    assert CodingSandboxes.terminal_urls(r.group_id, ["cnv_code"]) == %{"cnv_code" => url}
  end

  test "its station is invited to the Task once it connects, and only once", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    assert_received {:asked, "task.invite",
                     %{"task" => "cnv_code", "start" => %{"repo" => %{"name" => "api"}}}}

    assert workload(r).spec["state"] == "ready"
    assert workload(r).spec["invited"] == true
    assert {:ok, [%{session: "ember:c-1"}]} = StationTaskSessions.of_task(r.group_id, "cnv_code")

    connect!(r)
    refute_received {:asked, "task.invite", _}
  end

  test "a delayed old connector initialization cannot mark its replacement ready, and is logged",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    w = workload(r)

    old = %{
      tenant_id: r.tenant_id,
      group_id: r.group_id,
      device_id: r.device_id,
      workload_id: w.id,
      workload_generation: w.generation,
      connector_run_id: "old-run"
    }

    {:ok, _} =
      Store.update(w.id, fn current ->
        {:ok, Map.merge(current.spec, %{"state" => "stopped", "invited" => true})}
      end)

    {:ok, next} = Store.advance(w.id)

    # The one trace of a station that connected without readying its Workload.
    log = capture_log(fn -> :ok = CodingSandboxes.connected(old) end)
    assert log =~ "station connected but its Workload was not marked ready"

    assert log =~
             "tenant=#{r.tenant_id} device=#{r.device_id} workload=#{w.id} generation=#{w.generation} run=old-run"

    assert workload(r).generation == next.generation
    assert workload(r).spec["state"] == "starting"
    refute workload(r).spec["connector_run_id"] == "old-run"
  end

  test "an unknown invitation keeps its carrier and sends no Task input until the Session is recovered",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_invite_result, {:error, :timeout})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_invite_result) end)
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    connect!(r)
    assert_received {:asked, "task.invite", _}
    assert workload(r).spec["state"] == "ready"
    assert workload(r).spec["invite_outcome"] == "unknown"
    refute_received {:asked, "task.put", _}
    refute_received {:l4es, "STOP", _, _, _}
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == before.generation
    SystemsRuntime.put_env(:salix_web, :coding_invite_result, {:error, "recovery refused"})
    due!(r)
    assert workload(r).spec["invite_outcome"] == "unknown"
    assert workload(r).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}
    SystemsRuntime.delete_env(:salix_web, :coding_invite_result)
    connect!(r)
    assert workload(r).spec["invited"] == true
    assert workload(r).generation == before.generation

    assert {:ok, [%{session: "ember:c-1"}]} =
             StationTaskSessions.of_task(r.group_id, r.conversation_id)
  end

  test "a refused invitation cannot replace its carrier until its stop is confirmed", %{
    reservation: r
  } do
    SystemsRuntime.put_env(:salix_web, :coding_invite_result, {:error, "model unavailable"})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_invite_result) end)
    :ok = CodingSandboxes.reserve(r)
    before = due!(r)
    Answers.push("STOP", 503, %{"error" => "unknown delete"})
    connect!(r)
    assert workload(r).spec["state"] == "failed"
    refute workload(r).spec["leftover"] == []
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == before.generation
    due!(r)
    assert workload(r).spec["leftover"] == []
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == before.generation + 1
  end

  test "a Task in review stops its sandbox after 3 idle minutes and reports work left on its disk",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    # Still finishing its turn: the sandbox stays.
    Station.status(%{"state" => "running", "pending" => 0, "for_ms" => 0})
    Task.set_status("ready_for_review")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "ready_for_review")
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    # Idle for a moment: it stays for a follow-up, checked again when 3 minutes are up.
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 1_000, "unpushed" => true})
    checked = due!(r)
    assert checked.spec["state"] == "ready"
    {:ok, at, 0} = DateTime.from_iso8601(checked.spec["next_check_at"])
    assert_in_delta DateTime.diff(at, SystemsClock.utc_now(), :millisecond), 179_000, 5_000
    refute_received {:l4es, "STOP", _, _, _}

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 180_000, "unpushed" => true})
    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
    assert [%{"content" => text}] = Task.messages()
    assert text =~ "commits that were not pushed"
    assert text =~ "They stay on its disk"

    # A reply starts it again from its disk.
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == 2
  end

  test "a turn its Session ends leaves its token use, change totals and pull request for the Task's panel",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    refute workload(r).spec["facts"]

    view = %{tenant_id: r.tenant_id, group_id: r.group_id, device_id: r.device_id}

    assert {:ok, %{"seq" => _}} =
             SalixWeb.StationTasks.post(view, %{
               "task" => "cnv_code",
               "session" => "ember:c-1",
               "text" => "Made the API faster.",
               "key" => "k1",
               "declared" => "all_done"
             })

    facts = settle_until(fn -> workload(r).spec["facts"] end)
    # The token use comes with any history page: a page of one entry is asked for.
    assert_received {:asked, "task.history", %{"limit" => 1, "task" => "cnv_code"}}
    assert facts["usage"]["value"]["modelCalls"] == 36
    assert facts["changes"]["value"] == %{"files" => 2, "additions" => 2_676, "deletions" => 996}

    assert %{"number" => 7, "state" => "open", "checks" => %{"passed" => 98}} =
             facts["pull_request"]["value"]

    # Its description is the pull request's own to show: it is not kept.
    refute Map.has_key?(facts["pull_request"]["value"], "body")
  end

  test "what a read keeps stays until a read that started later keeps its own", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    later = SystemsClock.utc_now()
    earlier = DateTime.add(later, -1, :second)
    totals = fn files -> %{"files" => files, "additions" => 10 * files, "deletions" => files} end

    :ok =
      CodingSandboxes.remember(r.tenant_id, "cnv_code", %{"changes" => {:ok, totals.(3)}}, later)

    # A read that started first answers last: what the later one kept stays. A part
    # it did not read is not kept; a pull request it read as none is.
    :ok =
      CodingSandboxes.remember(
        r.tenant_id,
        "cnv_code",
        %{"changes" => {:ok, totals.(1)}, "usage" => :error, "pull_request" => {:ok, nil}},
        earlier
      )

    facts = workload(r).spec["facts"]
    assert facts["changes"]["value"] == totals.(3)
    refute Map.has_key?(facts, "usage")
    assert facts["pull_request"] == %{"at" => DateTime.to_iso8601(earlier), "value" => nil}
  end

  test "a history page that says no token use leaves the kept one", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    at = SystemsClock.utc_now()
    usage = %{"modelCalls" => 2, "inputTokens" => 10, "cachedTokens" => 0, "outputTokens" => 1}

    :ok =
      CodingSandboxes.remember(
        r.tenant_id,
        "cnv_code",
        %{"usage" => CodingSandboxes.usage_part(%{"usage" => usage})},
        at
      )

    :ok =
      CodingSandboxes.remember(
        r.tenant_id,
        "cnv_code",
        %{"usage" => CodingSandboxes.usage_part(%{"entries" => []})},
        DateTime.add(at, 1, :second)
      )

    assert workload(r).spec["facts"]["usage"]["value"] == usage

    # A page that says nil usage never erases previously recorded monotonic usage.
    :ok =
      CodingSandboxes.remember(
        r.tenant_id,
        "cnv_code",
        %{"usage" => CodingSandboxes.usage_part(%{"usage" => nil})},
        DateTime.add(at, 2, :second)
      )

    assert workload(r).spec["facts"]["usage"]["value"] == usage
  end

  test "a sandbox of a Task that ended without its sandbox knowing stops once idle",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Task.set_status("completed")
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "an idle sandbox stops after 2 hours with uncommitted and unpushed work left on its disk",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    hours = &(&1 * 3_600_000)

    Station.status(%{
      "state" => "idle",
      "pending" => 0,
      "for_ms" => hours.(1),
      "dirty" => true,
      "unpushed" => true
    })

    assert due!(r).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    Station.status(%{
      "state" => "idle",
      "pending" => 0,
      "for_ms" => hours.(2),
      "dirty" => true,
      "unpushed" => true
    })

    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
    assert [%{"content" => text}] = Task.messages()
    assert text =~ "uncommitted changes and commits that were not pushed"
    assert text =~ "They stay on its disk"
  end

  test "an idle sandbox with published work stops after 2 hours without a local-work notice",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Station.status(%{
      "state" => "idle",
      "pending" => 0,
      "for_ms" => 2 * 3_600_000,
      "dirty" => false,
      "unpushed" => false
    })

    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
    assert Task.messages() == []
  end

  # A station that restarted reports a Session it has not loaded since as idle
  # with no time, and one it no longer holds as `gone`: Salix times the quiet
  # itself, and a busy answer starts that clock again.
  test "a sandbox whose station gives no idle time stops 2 hours after Salix first saw it quiet",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    unloaded = %{"state" => "idle", "pending" => 0, "for_ms" => nil}

    Station.status(unloaded)
    assert quiet_ready_after?(r, 0)
    assert quiet_ready_after?(r, 3_600_000)

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 1_000})
    assert quiet_ready_after?(r, 60_000)
    assert workload(r).spec["quiet_at"] == nil

    Station.status(unloaded)
    assert quiet_ready_after?(r, 0)
    assert is_integer(workload(r).spec["quiet_at"])

    Station.status(%{"state" => "running", "pending" => 0, "for_ms" => 1_000})
    assert quiet_ready_after?(r, 60_000)
    assert workload(r).spec["quiet_at"] == nil

    Station.status(%{"state" => "gone", "pending" => 0, "for_ms" => nil})
    assert quiet_ready_after?(r, 0)
    assert quiet_ready_after?(r, 7_199_000)
    refute_received {:l4es, "STOP", _, _, _}

    Station.status(unloaded)
    refute quiet_ready_after?(r, 1_000)
    assert workload(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  # Where its Sessions stand cannot be read: that alone stops nothing, but a
  # Task that ended ends its sandbox, and a sandbox with no Session of the
  # Task bound to it any more is timed as quiet.
  test "a sandbox whose Sessions cannot be read stops once its Task ended", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{})

    assert quiet_ready_after?(r, 3 * 3_600_000)
    assert workload(r).spec["quiet_at"] == nil
    refute_received {:l4es, "STOP", _, _, _}

    Task.set_status("completed")
    refute quiet_ready_after?(r, 0)
    assert workload(r).spec["state"] == "ended"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "a sandbox no Session of its Task is bound to any more stops 2 hours later",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{})
    assert {:ok, [_ | _]} = StationTaskSessions.of_task(r.group_id, r.conversation_id)
    :ok = StationTaskSessions.leave(r.group_id, r.conversation_id, r.device_id)

    assert quiet_ready_after?(r, 0)
    assert quiet_ready_after?(r, 7_199_000)
    refute_received {:l4es, "STOP", _, _, _}

    refute quiet_ready_after?(r, 1_000)
    stopped = workload(r)
    assert stopped.spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}

    # The station gave the Task up: a reply starts no sandbox it would not be
    # given to.
    reply!(r)
    :ok = CodingSandboxes.appended(r.group_id, r.conversation_id)
    assert workload(r).generation == stopped.generation
    assert workload(r).spec["state"] == "stopped"
  end

  test "a Session that gives its idle time bounds the quiet of a Task whose other Session gives none" do
    status = %{
      state: :idle,
      pending: 0,
      for_ms: nil,
      slots: [%{slot: "lead", for_ms: 500}, %{slot: "qa", for_ms: nil}]
    }

    assert CodingSandboxes.quiet_ms(status, 3 * 3_600_000) == 500

    assert CodingSandboxes.quiet_ms(%{status | slots: [%{slot: "qa", for_ms: nil}]}, 60_000) ==
             60_000

    assert CodingSandboxes.quiet_ms(%{state: :gone, pending: 0, for_ms: nil}, -5) == 0
  end

  defp quiet_ready_after?(r, ms) do
    SystemsClock.advance(ms)
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])
    ready_after?(r, 0)
  end

  # The sandbox is made, connects, and is stopped as idle: the Workload stopped.
  defp idle_stopped!(r) do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    stopped = due!(r)
    assert stopped.spec["state"] == "stopped"
    assert_received {:l4es, "POST", _, _, _}
    assert_received {:l4es, "STOP", _, _, _}
    stopped
  end

  defp stopped!(r) do
    idle_stopped!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
  end

  # A person replies in the Task: the Message after what Salix last said in it.
  defp reply!(r, text \\ "Try again") do
    {:ok, _} =
      Task.append(r.group_id, r.conversation_id, nil, %{
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "usr_owner",
        "content" => text,
        "client_request_id" => "reply-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    :ok
  end

  test "a stopped sandbox whose Workspace cannot pay stays stopped, and its Task is told once",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    stopped = due!(r)
    assert stopped.spec["state"] == "stopped"
    assert Task.messages() == []

    {:ok, _} =
      Salix.Control.Groups.update(
        r.group_id,
        %{"billing_owner" => %{"billing_account_id" => "ba_sandbox", "surface" => "comma"}},
        r.tenant_id
      )

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)

    # With no Message to name the refused work, nothing is recorded.
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation
    assert workload(r).spec["state"] == "stopped"
    assert {"stopped", nil} = standing!(r)
    assert [%{"content" => text}] = Task.messages()
    assert text =~ "The sandbox cannot start: Not enough credits"
    # The sku authorized is the one this sandbox is metered on.
    assert_received {:authorized, %{sku: "sandbox-" <> _, provider: "l4es", action: :start}}

    # Each new delegation refused again is recorded by its own seq, though
    # the Task was told once.
    for _ <- 1..2 do
      reply!(r)
      work = List.last(Task.messages())["seq"]
      :ok = CodingSandboxes.wake(r.group_id, r.device_id)
      assert List.last(Task.messages())["seq"] == work
      assert workload(r).spec["billing_refused_generation"] == stopped.generation
      assert workload(r).spec["billing_refused_seq"] == work
      assert {"stopped", ^work} = standing!(r)
    end

    # A fee control that does not answer leaves it stopped too, says so once,
    # and records no refusal.
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, BillingOutage)
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation
    assert {"stopped", nil} = standing!(r)
    assert List.last(Task.messages())["content"] =~ "billing is temporarily unavailable"

    # Credits added, and a reply: the next wake starts it again.
    SystemsRuntime.delete_env(:salix_web, :vm_authorization_mod)
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation + 1
  end

  defp standing!(r) do
    {:ok, standing} = StationTasks.standing(r.group_id, r.conversation_id)
    {standing.vm_status, Map.get(standing, :billing_refused_seq)}
  end

  test "a billing refusal holds for its generation only: credits added start the next one",
       %{reservation: r} do
    stopped = idle_stopped!(r)
    billed!(r, "ba_sandbox")
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    reply!(r)
    work = List.last(Task.messages())["seq"]
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert {"stopped", ^work} = standing!(r)

    SystemsRuntime.delete_env(:salix_web, :vm_authorization_mod)
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    next = workload(r)
    assert next.generation == stopped.generation + 1
    assert next.spec["billing_refused_generation"] == nil
    assert next.spec["billing_refused_seq"] == nil
    assert {"starting", nil} = standing!(r)

    # A refusal recorded for an older generation, as an older release may
    # leave, says nothing of this one, starting or stopped.
    for state <- ["starting", "stopped"] do
      {:ok, _} =
        Store.update(next.id, fn w ->
          {:ok,
           Map.merge(w.spec, %{
             "state" => state,
             "billing_refused_generation" => stopped.generation,
             "billing_refused_seq" => 1_000
           })}
        end)

      assert {^state, nil} = standing!(r)
    end
  end

  defmodule Restricted do
    @moduledoc "A Workspace that may run no sandbox, as `check/2` says."
    def check(_tenant, _group), do: {:error, :restricted}
  end

  defmodule AdmissionUnread do
    @moduledoc "An admission whose Group cannot be read now."
    def check(_tenant, _group), do: {:error, :unavailable}
  end

  test "a refusal is recorded only once the Task was told; an admission that cannot be read is none",
       %{reservation: r} do
    stopped = idle_stopped!(r)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :sandbox_admission) end)
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, Restricted)
    reply!(r)
    work = List.last(Task.messages())["seq"]

    # The notice was not written: nothing silences the wait.
    Task.refuse_appends(:timeout)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).spec["billing_refused_generation"] == nil
    assert {"stopped", nil} = standing!(r)

    SystemsRuntime.Agent.update(Task, &Map.delete(&1, :refuse))
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).spec["billing_refused_generation"] == stopped.generation
    assert {"stopped", ^work} = standing!(r)

    # A Group that cannot be read is no refusal: the old one is cleared, nothing starts.
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, AdmissionUnread)
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation
    assert workload(r).spec["billing_refused_seq"] == nil
    assert {"stopped", nil} = standing!(r)
    assert List.last(Task.messages())["content"] =~ "billing is temporarily unavailable"
  end

  test "a keepalive refusal is never a recorded one; a stop L4ES did not confirm is never silenced",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_sandbox")
    running!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    Answers.push("STOP", 503, %{"error" => "unavailable"})
    failed = alive_due!(r, 16 * 60_000)
    assert failed.spec["state"] == "failed"
    assert failed.spec["billing_refused_generation"] == nil
    assert [_ | _] = failed.spec["leftover"]
    assert {"failed", nil} = standing!(r)

    # A new delegation refused again, the Task told: the unconfirmed stop still shows.
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).spec["billing_refused_generation"] == failed.generation
    assert {"failed", nil} = standing!(r)

    # Credits added: the next generation cannot start until the stop is
    # confirmed, and the refusal no longer holds.
    SystemsRuntime.delete_env(:salix_web, :vm_authorization_mod)
    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == failed.generation
    assert workload(r).spec["billing_refused_generation"] == nil
    assert workload(r).spec["billing_refused_seq"] == nil

    # The stop confirmed, a later refusal the Task was told is recorded.
    {:ok, _} = Store.update(failed.id, &{:ok, Map.put(&1.spec, "leftover", [])})
    assert {"failed", nil} = standing!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    reply!(r)
    work = List.last(Task.messages())["seq"]
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == failed.generation
    assert {"failed", ^work} = standing!(r)
  end

  test "a keepalive refusal whose notice was not written still shows as failed", %{reservation: r} do
    ledger!()
    billed!(r, "ba_sandbox")
    running!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    Task.refuse_appends(:timeout)
    failed = alive_due!(r, 16 * 60_000)
    assert failed.spec["state"] == "failed"
    assert failed.spec["billing_refused_generation"] == nil
    assert {"failed", nil} = standing!(r)
  end

  test "a lost sandbox whose wake billing refused stands refused for that work",
       %{reservation: r} do
    lost = lost!(r)
    assert lost.spec["state"] == "lost"
    assert {"lost", nil} = standing!(r)

    billed!(r, "ba_sandbox")
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    reply!(r)
    work = List.last(Task.messages())["seq"]
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == lost.generation
    assert workload(r).spec["billing_refused_generation"] == lost.generation
    assert workload(r).spec["billing_refused_seq"] == work
    assert {"lost", ^work} = standing!(r)
  end

  test "a Task with work for its stopped sandbox starts the same sandbox from its disk, as the next generation",
       %{reservation: r} do
    stopped!(r)
    w = due!(r)
    assert w.generation == 2
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name, "secrets" => secrets}}
    assert w.spec["sandbox"] == name
    assert w.spec["created"] == true

    # Its station connects with this generation's credential only.
    assert {:ok, %{generation: 2}} =
             WorkloadCredential.verify_connect(secrets["SALIX_WORKLOAD_CREDENTIAL"])

    assert w.spec["invited"] == true
  end

  test "a woken sandbox's station is given the Task once its Workload is ready, not when it says hello",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    reply!(r, "First")
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert_received {:asked, "task.put", %{"messages" => [%{"text" => "First"}]}}

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"

    # A reply wakes it: the next generation starts from its disk, which holds
    # the model key of the generation before.
    reply!(r, "Second")
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert due!(r).generation == 2

    # Its station connects and says hello before it was sent this generation's
    # accounts: it is given nothing yet.
    connection = register!(r)
    hello = %{"tasks" => [%{"task" => "cnv_code", "fetched" => 1}]}
    assert {:ok, %{}} = StationTasks.hello(connection, hello)
    settle()
    assert workload(r).spec["state"] == "starting"
    refute_received {:asked, "task.put", _}

    # Marked ready, after its accounts were sent, it is given the reply.
    :ok = CodingSandboxes.connected(connection)
    settle()
    assert workload(r).spec["state"] == "ready"
    assert_received {:asked, "task.put", %{"messages" => [%{"text" => "Second"}]}}
  end

  test "a Salix start wakes no stopped sandbox whose station took the Task's last Message: its own result",
       %{reservation: r} do
    took_all_and_stopped!(r)

    # Salix starts again: the station has had all of the Task, so no sandbox starts.
    forget_other_groups_sessions!(r.group_id)
    :ok = StationTasks.give_all()
    settle()
    assert workload(r).generation == 1
    assert workload(r).spec["state"] == "stopped"
    refute_received {:l4es, "POST", _, _, _}

    # A person's next Message, which the station has not had, wakes it.
    reply!(r, "Now the docs")
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert workload(r).generation == 2
  end

  # Each read that decides a Salix start's wake can be turned away while a
  # node starts and gives every Task at once. That wakes nothing: the giver
  # asks again once the store answers, and decides then.
  test "a Salix start that cannot read what its station had wakes nothing until it can",
       %{reservation: r} do
    took_all_and_stopped!(r)

    # A person's Message is stored, but its station never took it.
    reply!(r, "Now the docs")

    Task.fail_reads([:messages_after, :last], :pool_timeout)
    forget_other_groups_sessions!(r.group_id)
    :ok = StationTasks.give_all()
    settle()
    assert workload(r).generation == 1
    refute_received {:l4es, "POST", _, _, _}

    Task.answer_reads()
    settle_after(1_000)
    assert workload(r).generation == 2
  end

  test "a Salix start that cannot read the Task's last Message wakes nothing for a notice",
       %{reservation: r} do
    took_all_and_stopped!(r)

    # Salix's own notice is the Message the station has not had: no work.
    {:ok, _} =
      StationTasks.notice(r.group_id, "cnv_code", r.agent_id, "test", "The sandbox stopped.")

    Task.fail_reads([:last], :pool_timeout)
    forget_other_groups_sessions!(r.group_id)
    :ok = StationTasks.give_all()
    settle()
    assert workload(r).generation == 1

    Task.answer_reads()
    settle_after(1_000)
    assert workload(r).generation == 1
    refute_received {:l4es, "POST", _, _, _}
  end

  test "a Salix start that cannot read whether the Task ended wakes nothing for an ended Task",
       %{reservation: r} do
    took_all_and_stopped!(r)
    reply!(r, "Thanks")
    Task.set_status("completed")

    Task.unreadable(:pool_timeout)
    forget_other_groups_sessions!(r.group_id)
    :ok = StationTasks.give_all()
    settle()
    assert workload(r).generation == 1

    Task.readable()
    settle_after(1_000)
    assert workload(r).generation == 1
    refute_received {:authorized, _}
  end

  # The sandbox ran, its station took the Task through the Worker's own
  # result, and it stopped idle: its station is not connected.
  defp took_all_and_stopped!(r) do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    assert_received {:l4es, "POST", _, _, _}

    reply!(r, "Make the API faster")
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert_received {:asked, "task.put", %{"through" => 1}}

    # The Worker posts its result, and its station is given it back.
    view = %{tenant_id: r.tenant_id, group_id: r.group_id, device_id: r.device_id}

    assert {:ok, %{"seq" => 2}} =
             StationTasks.post(view, %{
               "task" => "cnv_code",
               "session" => "ember:c-1",
               "text" => "Made the API faster.",
               "key" => "k1",
               "declared" => "all_done"
             })

    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert_received {:asked, "task.put", %{"through" => 2}}

    # Idle, the sandbox stops and its station goes.
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"
    {:ok, _device} = Registry.mark_disconnected(workload(r).spec["connector_run_id"])
    :ok
  end

  test "a woken sandbox's run is timed from its station's connection and metered when it stops, as the first was",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :vm_metering_mod, Metering)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :vm_metering_mod) end)

    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    SystemsClock.advance(60_000)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"
    assert_received {:metered, %{source_key: "vm:l4es:" <> first, duration_seconds: 60}}
    assert String.contains?(first, ":1:")
    assert workload(r).spec["ready_at"] == nil

    # The next generation, started from its disk: its station's connection
    # sets the run's ready time again, and its stop meters this run.
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    due!(r)
    SystemsClock.advance(5_000)
    connect!(r)
    woken = workload(r)
    assert woken.generation == 2
    assert is_integer(woken.spec["ready_at"])

    SystemsClock.advance(90_000)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"

    assert_received {:metered, %{source_key: "vm:l4es:" <> second, duration_seconds: seconds}}
    assert String.contains?(second, ":2:")
    assert seconds == 90
  end

  test "a sandbox still stopping is waited for, its disk kept, and started once it stopped",
       %{reservation: r} do
    stopped!(r)
    sandbox = sandbox_path(r)
    Answers.push("POST", 409, %{"error" => "The sandbox is still stopping."})
    Answers.push({"GET", sandbox}, 200, %{"state" => "stopping"})
    Answers.push({"GET", sandbox}, 200, %{"state" => "stopping"})
    w = due!(r)
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false
    refute_received {:l4es, "DELETE", _, _, _}

    w = due!(r)
    assert_received {:l4es, "POST", _, _, _}
    assert_received {:l4es, "POST", _, _, _}
    assert w.spec["created"] == true
  end

  test "a sandbox L4ES refuses to start as asked is deleted with its disk and made again",
       %{reservation: r} do
    stopped!(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    Answers.push("POST", 409, %{"error" => "disk_gib is fixed for this sandbox."})
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "stopped"})
    w = due!(r)
    assert_received {:l4es, "DELETE", path, _, _}
    assert path =~ name
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false

    # Made again on a new disk, by a new name: L4ES keeps the deleted one's
    # until its node confirms the delete.
    remade = CodingSandboxes.sandbox_name("cnv_code", w.generation) <> "-r1"
    w = due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}
    assert_received {:l4es, "POST", _, _, %{"name" => ^remade}}
    assert w.spec["sandbox"] == remade
    assert w.spec["created"] == true
  end

  test "a woken sandbox still pending on its disk after 480 s is made again on a new disk, and the Task is told",
       %{reservation: r} do
    stopped!(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    sandbox = sandbox_path(r)
    # The node that holds its disk is draining: L4ES accepts the start and
    # holds the sandbox for that node for 900 s.
    pinned = %{"state" => "pending", "data_status" => "retained"}
    for _ <- 1..17, do: Answers.push({"GET", sandbox}, 200, pinned)
    w = due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}
    assert w.spec["created"] == true

    # Until L4ES would have stopped a start that no node has room for (420 s),
    # the sandbox is left to it, past the 5-minute start budget too.
    for _ <- 1..15 do
      SystemsClock.advance(30_000)
      w = due!(r)
      assert w.spec["state"] == "starting"
      assert w.spec["created"] == true
    end

    refute_received {:l4es, "DELETE", _, _, _}
    assert Task.messages() == []

    SystemsClock.advance(30_000)
    w = due!(r)
    assert_received {:l4es, "DELETE", path, _, _}
    assert path =~ name
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false
    assert w.spec["reason"] =~ "no node took it within 480 s"
    assert is_binary(w.spec["remade_at"])
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "made again on a new disk"
    assert told =~ "unpushed commits"

    # The draining node keeps the old name until it confirms the destroy, which
    # a node down for maintenance does not do for hours: the new sandbox takes
    # a name of its own, which any node takes. Its start budget runs from the
    # remake: 630 s after the wake it is still starting.
    remade = CodingSandboxes.sandbox_name("cnv_code", w.generation) <> "-r1"
    SystemsClock.advance(30_000)
    w = due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^remade}}
    refute_received {:l4es, "POST", _, _, %{"name" => ^name}}
    assert w.spec["sandbox"] == remade
    assert w.spec["created"] == true

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "scheduled",
      "data_status" => "unknown"
    })

    SystemsClock.advance(120_000)
    w = due!(r)
    assert w.spec["state"] == "starting"
    refute_received {:l4es, "DELETE", _, _, _}
    connect!(r)
    assert workload(r).spec["state"] == "ready"
    assert length(Task.messages()) == 1
  end

  test "a woken sandbox that no node has room for keeps its disk, and a reply starts it from that disk",
       %{reservation: r} do
    stopped!(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    sandbox = sandbox_path(r)
    # Every node is full. L4ES's read answers as for a draining node until
    # L4ES gives the start up, 420 s after it, and keeps the disk.
    pinned = %{"state" => "pending", "data_status" => "retained"}
    for _ <- 1..13, do: Answers.push({"GET", sandbox}, 200, pinned)
    due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}

    for _ <- 1..13 do
      SystemsClock.advance(30_000)
      assert due!(r).spec["state"] == "starting"
    end

    Answers.push({"GET", sandbox}, 200, %{
      "state" => "stopped",
      "data_status" => "retained",
      "failure" => "no capacity"
    })

    SystemsClock.advance(30_000)
    w = due!(r)
    assert w.spec["state"] == "failed"
    assert w.spec["remade_at"] == nil
    refute_received {:l4es, "DELETE", _, _, _}
    assert [%{"content" => told}] = Task.messages()

    assert told ==
             "The sandbox could not run: the sandbox stopped: no capacity. Reply to try again."

    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "a woken sandbox placed after the start budget has 5 minutes more to connect",
       %{reservation: r} do
    stopped!(r)
    sandbox = sandbox_path(r)
    pinned = %{"state" => "pending", "data_status" => "retained"}
    for _ <- 1..11, do: Answers.push({"GET", sandbox}, 200, pinned)
    due!(r)

    for _ <- 1..11 do
      SystemsClock.advance(30_000)
      due!(r)
    end

    # Its node has room again 360 s after the wake and takes it, with its disk.
    Answers.push({"GET", sandbox}, 200, %{"state" => "scheduled", "data_status" => "retained"})
    SystemsClock.advance(30_000)
    assert due!(r).spec["state"] == "starting"
    connect!(r)
    assert workload(r).spec["state"] == "ready"
    refute_received {:l4es, "DELETE", _, _, _}
    assert Task.messages() == []
  end

  test "a woken sandbox whose delete L4ES refuses keeps its disk, and its start fails",
       %{reservation: r} do
    stopped!(r)
    sandbox = sandbox_path(r)
    pinned = %{"state" => "pending", "data_status" => "retained"}
    for _ <- 1..17, do: Answers.push({"GET", sandbox}, 200, pinned)
    Answers.push("DELETE", 503, %{"error" => "unavailable"})
    due!(r)

    for _ <- 1..16 do
      SystemsClock.advance(30_000)
      due!(r)
    end

    assert_received {:l4es, "DELETE", _, _, _}
    w = workload(r)
    assert w.spec["created"] == false
    assert w.spec["remade_at"] == nil
    assert Task.messages() == []

    # The delete is not asked again: the start is given up, with the disk.
    SystemsClock.advance(30_000)
    assert due!(r).spec["state"] == "failed"
    refute_received {:l4es, "DELETE", _, _, _}
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "the sandbox did not start after it waited for its disk's node"
    refute told =~ "made again"
  end

  test "a woken sandbox whose node is dead is left to L4ES, which moves it within the start budget",
       %{reservation: r} do
    stopped!(r)
    sandbox = sandbox_path(r)
    # L4ES holds the sandbox for its dead node for 120 s, then another node
    # takes it with a new disk: Salix deletes nothing meanwhile.
    pinned = %{"state" => "pending", "data_status" => "retained"}
    for _ <- 1..5, do: Answers.push({"GET", sandbox}, 200, pinned)
    Answers.push({"GET", sandbox}, 200, %{"state" => "scheduled", "data_status" => "missing"})
    due!(r)

    for _ <- 1..5 do
      SystemsClock.advance(30_000)
      assert due!(r).spec["created"] == true
    end

    refute_received {:l4es, "DELETE", _, _, _}
    connect!(r)
    assert workload(r).spec["state"] == "ready"
    assert Task.messages() == []
  end

  test "a new sandbox that no node has room for fails at the start budget, and nothing is deleted",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    sandbox = sandbox_path(r)
    # No disk of its own waits on a node (`unknown`): only the start budget
    # bounds the wait, not the remake.
    waiting = %{"state" => "pending", "data_status" => "unknown"}
    for _ <- 1..2, do: Answers.push({"GET", sandbox}, 200, waiting)
    SystemsClock.advance(290_000)
    assert due!(r).spec["state"] == "starting"

    SystemsClock.advance(20_000)
    assert due!(r).spec["state"] == "failed"
    refute_received {:l4es, "DELETE", _, _, _}
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "did not start within 5 minutes (no L4ES node had room for it)"
  end

  test "a start that runs out of its budget says what it waited for", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    sandbox = sandbox_path(r)

    # No node had room: the Task is told so, not only that 5 minutes passed.
    Answers.push({"GET", sandbox}, 200, %{"state" => "pending", "data_status" => "unknown"})
    SystemsClock.advance(30_000)
    assert due!(r).spec["reason"] == "no L4ES node had room for it"

    # A node took it and it runs, but its station has not connected.
    Answers.push({"GET", sandbox}, 200, %{"state" => "running", "data_status" => "unknown"})
    SystemsClock.advance(30_000)
    assert due!(r).spec["reason"] == "the sandbox runs, but its station has not connected"

    SystemsClock.advance(300_000)
    assert due!(r).spec["state"] == "failed"

    assert [%{"content" => told}] = Task.messages()

    assert told ==
             "The sandbox could not run: the sandbox did not start within 5 minutes " <>
               "(the sandbox runs, but its station has not connected). Reply to try again."
  end

  test "a station with no account for the Task's runtime says which account the workspace lacks",
       %{reservation: r} do
    SystemsRuntime.put_env(
      :salix_web,
      :coding_invite_result,
      {:error, "task.invite: no claude profile configured"}
    )

    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_invite_result) end)
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    assert workload(r).spec["state"] == "failed"
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "the workspace lends a sandbox no claude account"
    assert told =~ "Settings > Model & API"
  end

  # The Task ends with its sandbox up, as a Router completes it.
  defp ended!(r) do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    ended = due!(r)
    assert ended.spec["state"] == "ended"
    ended
  end

  defp reopen!(r) do
    Task.set_status("active")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "active")
    due!(r)
  end

  defp system_message!(r, text) do
    {:ok, _} =
      Task.append(r.group_id, r.conversation_id, nil, %{
        "kind" => "app_event",
        "actor_type" => "system",
        "content" => text,
        "metadata" => %{"event_type" => "provider.status"},
        "client_request_id" => "system-#{text}"
      })

    :ok
  end

  defp worker_message!(r, content) do
    {:ok, _} =
      Task.append(r.group_id, r.conversation_id, nil, %{
        "actor_type" => "agent",
        "agent_id" => r.agent_id,
        "content" => content,
        "client_request_id" => "worker-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    :ok
  end

  test "a Task reopened after a Message that the end stopped wakes its sandbox once",
       %{reservation: r} do
    ended = ended!(r)
    reply!(r, "One more thing")
    system_message!(r, "active")

    woken = reopen!(r)
    assert woken.generation == ended.generation + 1
    assert woken.spec["state"] == "starting"
    assert woken.spec["reopened"] == nil

    # The status published again finds the next generation on its way.
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "active")
    assert due!(r).generation == woken.generation
  end

  test "the status published to a Task's provider starts no sandbox", %{reservation: r} do
    ended = ended!(r)
    reply!(r, "Never reached the station")
    system_message!(r, "completed")

    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == ended.generation
    assert workload(r).spec["state"] == "ended"
  end

  test "a Message in a Task that ended wakes no sandbox: the Router answers it",
       %{reservation: r} do
    stopped = idle_stopped!(r)

    # The Router ends the Task and posts its last word right after: the Task's
    # actor publishes the status (`task_status/3`) and gives the stations the
    # Message (which wakes the stopped sandbox it is given to) before any check
    # runs. A person's follow-up on the ended Task asks for no sandbox either,
    # whichever way it ended.
    for status <- ~w(completed cancelled failed archived) do
      Task.set_status(status)
      :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", status)
      worker_message!(r, "Done: the API is faster.")
      :ok = CodingSandboxes.wake(r.group_id, r.device_id)
      assert workload(r).generation == stopped.generation
      reply!(r, "Thanks")
      :ok = CodingSandboxes.wake(r.group_id, r.device_id)
      assert workload(r).generation == stopped.generation
    end

    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ended"
    refute_received {:l4es, "POST", _, _, _}
    refute_received {:l4es, "STOP", _, _, _}
    refute Enum.any?(Task.messages(), &match?(%{"metadata" => %{"kind" => "sandbox_notice"}}, &1))
  end

  test "a Task that ends after a wake read its status ends the next generation before its sandbox is made",
       %{reservation: r} do
    stopped = idle_stopped!(r)

    # A person replies, and the Router ends the Task while the wake decides
    # the fee: the end marks the stopped generation, which the wake replaces.
    reply!(r, "One more thing")

    Task.after_next_status(fn ->
      Task.set_status("completed")
      :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    end)

    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation + 1

    assert due!(r).spec["state"] == "ended"
    refute_received {:l4es, "POST", _, _, _}
    refute_received {:l4es, "STOP", _, _, _}
  end

  test "a woken sandbox whose Task cannot be read is kept: the next check reads it again",
       %{reservation: r} do
    stopped = idle_stopped!(r)
    reply!(r, "One more thing")

    # The Task's store does not answer: the wake is not held back by that,
    # and the generation it makes is not ended by it either.
    Task.unreadable(:timeout)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == stopped.generation + 1

    held = due!(r)
    assert held.spec["state"] == "starting"
    assert held.spec["end"] == true
    assert held.spec["sandbox"] == nil
    assert held.spec["next_check_at"] != nil
    refute_received {:l4es, "POST", _, _, _}
    refute Enum.any?(Task.messages(), &match?(%{"metadata" => %{"kind" => "sandbox_notice"}}, &1))

    Task.readable()
    made = due!(r)
    assert made.spec["end"] == nil
    assert made.spec["state"] == "starting"
    assert made.spec["sandbox"] != nil
    assert_received {:l4es, "POST", _, _, _}
  end

  test "a woken sandbox whose Task cannot be read for 5 minutes fails, and the Task says so",
       %{reservation: r} do
    watch_telemetry!()
    stopped = idle_stopped!(r)
    drain_telemetry()
    reply!(r, "One more thing")
    Task.unreadable(:timeout)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert due!(r).spec["state"] == "starting"

    SystemsClock.advance(301_000)
    failed = due!(r)
    assert failed.generation == stopped.generation + 1
    assert failed.spec["state"] == "failed"
    assert failed.spec["end"] == nil
    refute_received {:l4es, "POST", _, _, _}

    assert %{
             "metadata" => %{"kind" => "sandbox_notice"},
             "content" =>
               "The sandbox could not run: the Task's status was not read within 5 minutes. Reply to try again."
           } = List.last(Task.messages())

    # A wake given up on is a failed start; no sandbox was made, so none ended.
    assert_received {:telemetry, @start, %{duration: _}, %{kind: :wake, outcome: :failed}}
    refute_received {:telemetry, @end_event, _, _}
  end

  test "a stopped sandbox whose ended Task cannot be read is ended, not failed",
       %{reservation: r} do
    idle_stopped!(r)
    SystemsClock.advance(301_000)

    # The Task ends, and its status is then not read: the stopped generation
    # was not starting, so there is no start to give up on and no notice.
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    Task.unreadable(:timeout)
    CodingSandboxes.check_due()

    assert workload(r).spec["state"] == "ended"
    refute_received {:l4es, "POST", _, _, _}
    assert Task.messages() == []
  end

  test "a Task reopened with nothing unanswered starts nothing", %{reservation: r} do
    ended = ended!(r)
    assert reopen!(r).generation == ended.generation

    reply!(r)
    worker_message!(r, "Done")
    system_message!(r, "active")
    settled = reopen!(r)
    assert settled.generation == ended.generation
    assert settled.spec["state"] == "ended"
    assert settled.spec["reopened"] == nil
  end

  test "Salix's notice is no work for a reopened Task, and milestones are no answer",
       %{reservation: r} do
    ended = ended!(r)

    {:ok, _} =
      StationTasks.notice(r.group_id, "cnv_code", r.agent_id, "test", "The sandbox stopped.")

    assert reopen!(r).generation == ended.generation

    reply!(r)
    worker_message!(r, [%{"type" => "milestone", "title" => "Reading"}])
    assert reopen!(r).generation == ended.generation + 1
  end

  test "a child Task's report is work for a reopened Task: its sandbox wakes", %{reservation: r} do
    ended = ended!(r)

    {:ok, _} =
      Task.append(r.group_id, r.conversation_id, nil, %{
        "kind" => "message",
        "actor_type" => "system",
        "content" => "The child Task you created is now ready_for_review.",
        "metadata" => %{
          "message_type" => SalixIM.ChildTaskReport.message_type(),
          "child_task_status" => "ready_for_review"
        },
        "client_request_id" => "child-task-report"
      })

    assert {:ok, true} = StationTasks.worker_owes_answer?(r.group_id, "cnv_code", r.agent_id)
    assert reopen!(r).generation == ended.generation + 1
  end

  test "a Task that ends again before the check starts nothing", %{reservation: r} do
    ended = ended!(r)
    reply!(r)
    Task.set_status("active")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "active")
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")

    settled = due!(r)
    assert settled.generation == ended.generation
    assert settled.spec["state"] == "ended"
    assert settled.spec["reopened"] == nil
    refute_received {:authorized, _}
  end

  test "a Task that ends after the check read it active runs nothing", %{reservation: r} do
    ended = ended!(r)
    reply!(r)

    # The end finds the Workload still `ended`, so it marks nothing, and the
    # wake then makes the next generation.
    Task.after_next_status(fn ->
      Task.set_status("completed")
      :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    end)

    woken = reopen!(r)
    assert woken.generation == ended.generation + 1
    assert woken.spec["state"] == "starting"
    assert woken.spec["sandbox"] == nil

    settled = due!(r)
    assert settled.generation == woken.generation
    assert settled.spec["state"] == "ended"
    assert settled.spec["sandbox"] == nil
  end

  test "a reopened Task that stays active goes on after the check of its end",
       %{reservation: r} do
    ended = ended!(r)
    reply!(r)
    woken = reopen!(r)
    assert woken.generation == ended.generation + 1
    assert due!(r).spec["end"] == nil
    assert due!(r).spec["state"] == "starting"
    assert workload(r).spec["sandbox"] != nil
  end

  test "a reopened Task that cannot be read starts nothing until it can", %{reservation: r} do
    ended = ended!(r)
    reply!(r)
    Task.unreadable(:timeout)

    held = reopen!(r)
    assert held.generation == ended.generation
    assert held.spec["reopened"] == true
    assert held.spec["next_check_at"] != nil

    Task.readable()
    assert due!(r).generation == ended.generation + 1
  end

  test "a reopened Task waits for the old run's stop before the next generation",
       %{reservation: r} do
    ended = ended!(r)
    reply!(r)
    {:ok, _} = Store.update(ended.id, &{:ok, Map.put(&1.spec, "leftover", ["t-old"])})
    Answers.push("STOP", 503, %{"error" => "unknown stop"})

    held = reopen!(r)
    assert held.generation == ended.generation
    assert held.spec["reopened"] == true
    # Recorded before runs kept their epoch: its run was at 0.
    assert [%{"name" => "t-old", "epoch" => 0}] = held.spec["leftover"]
  end

  test "a refused start for a reopened Task stays as it is and tells the Task", %{reservation: r} do
    ended = ended!(r)
    reply!(r)

    {:ok, _} =
      Salix.Control.Groups.update(
        r.group_id,
        %{"billing_owner" => %{"billing_account_id" => "ba_sandbox", "surface" => "comma"}},
        r.tenant_id
      )

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)

    work = List.last(Task.messages())["seq"]
    refused = reopen!(r)
    assert refused.generation == ended.generation
    assert refused.spec["state"] == "ended"
    assert refused.spec["reopened"] == nil
    assert refused.spec["billing_refused_generation"] == ended.generation
    assert %{"metadata" => %{"kind" => "sandbox_notice"}} = List.last(Task.messages())
    assert {"ended", ^work} = standing!(r)
  end

  @image_broke "reading system image: error decoding response body: end of file before message length reached"

  test "a new sandbox L4ES failed to start is made again as a new one, and the Task is not told",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    first = due!(r).spec["sandbox"]
    assert_received {:l4es, "POST", _, _, %{"name" => ^first}}

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "data_status" => "unknown",
      "failure" => @image_broke
    })

    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "failed"})
    w = due!(r)
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false
    assert w.spec["reason"] =~ "L4ES failed to start it: reading system image"
    assert_received {:l4es, "DELETE", path, _, _}
    assert path =~ first

    # Made again under a name of its own; its station connects.
    w = due!(r)
    remade = w.spec["sandbox"]
    refute remade == first
    assert_received {:l4es, "POST", _, _, %{"name" => ^remade}}
    connect!(r)
    assert workload(r).spec["state"] == "ready"
    assert Task.messages() == []
  end

  test "a woken sandbox L4ES failed to start on its disk fails at once, keeping the disk",
       %{reservation: r} do
    stopped!(r)
    due!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "data_status" => "retained",
      "failure" => @image_broke
    })

    assert due!(r).spec["state"] == "failed"
    refute_received {:l4es, "DELETE", _, _, _}
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "The sandbox could not run: the sandbox stopped: reading system image"
  end

  test "a woken sandbox whose disk ran fails at once though L4ES reports its data unknown",
       %{reservation: r} do
    # A node's reboot resets the data status to unknown while the disk is
    # still there: Salix knows the disk ran, and keeps it.
    stopped!(r)
    due!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "data_status" => "unknown",
      "failure" => @image_broke
    })

    assert due!(r).spec["state"] == "failed"
    refute_received {:l4es, "DELETE", _, _, _}
    assert [%{"content" => _told}] = Task.messages()
  end

  test "a sandbox recorded before disk generations were kept is never remade on a failed start",
       %{reservation: r} do
    # A Workload from an earlier release has no `disk_generation`: its disk may
    # hold the Task's work whatever L4ES reports (a reboot reports `unknown`),
    # so it is kept.
    :ok = CodingSandboxes.reserve(r)
    due!(r)

    {:ok, _} =
      Store.update(workload(r).id, fn w -> {:ok, Map.delete(w.spec, "disk_generation")} end)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "data_status" => "unknown",
      "failure" => @image_broke
    })

    assert due!(r).spec["state"] == "failed"
    refute_received {:l4es, "DELETE", _, _, _}
  end

  test "a woken sandbox whose disk L4ES reports missing is made again when it fails to start",
       %{reservation: r} do
    stopped!(r)
    due!(r)
    failed = %{"state" => "failed", "data_status" => "missing", "failure" => @image_broke}
    Answers.push({"GET", sandbox_path(r)}, 200, failed)
    Answers.push({"GET", sandbox_path(r)}, 200, failed)
    w = due!(r)
    assert w.spec["state"] == "starting"
    assert w.spec["created"] == false
    assert_received {:l4es, "DELETE", _, _, _}
    assert Task.messages() == []
  end

  test "a retry runs within the first start's budget: past it, the start fails",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    failed = %{"state" => "failed", "data_status" => "unknown", "failure" => @image_broke}
    Answers.push({"GET", sandbox_path(r)}, 200, failed)
    Answers.push({"GET", sandbox_path(r)}, 200, failed)
    assert due!(r).spec["created"] == false

    # The remake sets no new budget: 5 minutes after the first start, it fails.
    SystemsClock.advance(301_000)
    w = due!(r)
    assert w.spec["state"] == "failed"
    assert [%{"content" => told}] = Task.messages()

    assert told =~
             "did not start within 5 minutes (the sandbox is made again: L4ES failed to start it"
  end

  test "a new sandbox L4ES fails to start again and again fails after two more tries",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)

    for _ <- 1..2 do
      failed = %{"state" => "failed", "data_status" => "unknown", "failure" => @image_broke}
      Answers.push({"GET", sandbox_path(r)}, 200, failed)
      Answers.push({"GET", sandbox_path(r)}, 200, failed)
      assert due!(r).spec["created"] == false
      assert due!(r).spec["created"] == true
    end

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "data_status" => "unknown",
      "failure" => @image_broke
    })

    assert due!(r).spec["state"] == "failed"
    assert [%{"content" => told}] = Task.messages()
    assert told =~ "the sandbox stopped: reading system image"
  end

  test "a ready sandbox that L4ES stopped is lost", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "stopped"})
    assert due!(r).spec["state"] == "lost"
  end

  test "a ready sandbox whose station stays disconnected for 5 minutes fails, and the Task says so",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    run = workload(r).spec["connector_run_id"]
    {:ok, _} = Registry.heartbeat(run)
    {:ok, _device} = Registry.mark_disconnected(run)

    assert ready_after?(r, 299_000)

    log =
      capture_log(fn ->
        refute ready_after?(r, 2_000)
      end)

    assert_received {:l4es, "STOP", _, _, _}
    assert log =~ "coding sandbox station liveness timeout; stopping sandbox:"
    assert log =~ "mode=isolated"
    assert log =~ "ready_at="
    assert log =~ "heartbeat_at="
    assert log =~ "unheard_at=nil"
    assert log =~ "silent_ms="
    assert log =~ "vm_status=\"running\""

    assert [%{"content" => "The sandbox could not run: its station stopped answering" <> _}] =
             Task.messages()
  end

  test "a shared sandbox whose station stops answering logs structured timing before stopping",
       %{reservation: r} do
    Station.distinct_sessions()

    a =
      shared_member!(%{
        r
        | conversation_id: SalixStore.Ids.new_conversation_id(),
          repo: nil,
          start: Map.delete(r.start, "repo")
      })

    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)

    run = workload(a).spec["connector_run_id"]
    {:ok, _} = Registry.heartbeat(run)
    {:ok, _} = Registry.mark_disconnected(run)

    SystemsClock.advance(301_000)
    Answers.push({"GET", sandbox_path(a)}, 200, %{"state" => "running"})

    log =
      capture_log(fn ->
        assert due!(a).spec["state"] == "failed"
      end)

    assert_received {:l4es, "STOP", _, _, _}
    assert log =~ "coding sandbox station liveness timeout; stopping sandbox:"
    assert log =~ "mode=shared"
    assert log =~ "ready_at="
    assert log =~ "heartbeat_at="
    assert log =~ "unheard_at="
    assert log =~ "silent_ms=301000"
    assert log =~ "device_status=\"disconnected\""
    assert log =~ "vm_status=\"running\""
  end

  test "a ready sandbox whose station keeps reconnecting but never answers a heartbeat fails",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])

    # Each connection is admitted and dropped 45 s later without a heartbeat.
    for _ <- 1..3 do
      {:ok, _} = Registry.mark_disconnected(workload(r).spec["connector_run_id"])
      SystemsClock.advance(45_000)
      connect!(r)
      assert ready_after?(r, 45_000)
    end

    assert ready_after?(r, 29_000)
    refute ready_after?(r, 2_000)
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "real check_due stops a ready sandbox that reconnects every 45s without heartbeats while a healthy sandbox stays ready",
       %{reservation: r} do
    healthy = %{
      r
      | conversation_id: "cnv_code_healthy",
        device_id: Store.device_id("cnv_code_healthy")
    }

    :ok = CodingSandboxes.reserve(r)
    :ok = CodingSandboxes.reserve(healthy)
    due!(r)
    due!(healthy)
    connect!(r)
    connect!(healthy)
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])
    {:ok, _} = Registry.heartbeat(workload(healthy).spec["connector_run_id"])

    initial_next_check = workload(r).spec["next_check_at"]
    assert is_binary(initial_next_check)

    # Flapping sandbox reconnects every 45 s without answering heartbeats;
    # real check_due/0 (without due!/1) must still claim and stop it once >300 s elapses.
    for round <- 1..6 do
      {:ok, _} = Registry.mark_disconnected(workload(r).spec["connector_run_id"])
      SystemsClock.advance(45_000)
      connect!(r)
      {:ok, _} = Registry.heartbeat(workload(healthy).spec["connector_run_id"])

      assert workload(r).spec["next_check_at"] <= initial_next_check,
             "round #{round} reconnect pushed next_check_at forward"

      CodingSandboxes.check_due()
      assert workload(r).spec["state"] == "ready"
      assert workload(healthy).spec["state"] == "ready"
    end

    # At 299 s (270 s + 29 s): still before the 300 s liveness deadline.
    SystemsClock.advance(29_000)
    {:ok, _} = Registry.heartbeat(workload(healthy).spec["connector_run_id"])
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ready"
    assert workload(healthy).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    # At 301 s (just past the 300 s silence window and initial next_check_at):
    # real check_due/0 immediately claims and stops only the silent sandbox once
    # and writes one sandbox_notice, while the healthy sandbox stays ready.
    SystemsClock.advance(2_000)
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "running"})
    Answers.push({"GET", sandbox_path(healthy)}, 200, %{"state" => "running"})
    {:ok, _} = Registry.heartbeat(workload(healthy).spec["connector_run_id"])
    CodingSandboxes.check_due()

    assert workload(r).spec["state"] == "failed"
    assert workload(healthy).spec["state"] == "ready"
    expected_stop_path = sandbox_path(r) <> "/stop"
    assert_received {:l4es, "STOP", ^expected_stop_path, _, _}
    refute_received {:l4es, "STOP", _, _, _}

    assert Enum.count(Task.messages(), fn m ->
             get_in(m, ["metadata", "kind"]) == "sandbox_notice"
           end) == 1
  end

  test "reconnecting a ready sandbox preserves an earlier scheduled next_check_at",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    earlier =
      SystemsClock.utc_now() |> DateTime.add(60_000, :millisecond) |> DateTime.to_iso8601()

    {:ok, _} =
      Store.update(workload(r).id, fn w ->
        {:ok, Map.put(w.spec, "next_check_at", earlier)}
      end)

    connect!(r)
    assert workload(r).spec["next_check_at"] == earlier
  end

  test "a ready sandbox whose station answers heartbeats stays ready", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    for _ <- 1..10 do
      {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])
      assert ready_after?(r, 60_000)
    end

    refute_received {:l4es, "STOP", _, _, _}
  end

  test "a ready sandbox whose station was never heard since rollout is counted from the first check",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    # Connected before Salix recorded heartbeats: no `heartbeat_at` yet.
    assert ready_after?(r, 600_000)
    assert ready_after?(r, 299_000)
    refute ready_after?(r, 2_000)
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "a ready sandbox whose station's device cannot be read keeps running", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])

    key = SalixStore.Keys.ctl_group_device(r.tenant_id, r.group_id, r.device_id)
    :ok = SalixStore.S3.Fake.blackhole({:fail, 503, :get, key})
    on_exit(fn -> SalixStore.S3.Fake.clear_blackhole() end)

    log = capture_log(fn -> assert ready_after?(r, 301_000) end)
    assert log =~ "station liveness is unknown"
    assert workload(r).spec["unheard_at"] == nil
    refute_received {:l4es, "STOP", _, _, _}

    # Once the device reads again, its silence is known and the sandbox fails.
    :ok = SalixStore.S3.Fake.clear_blackhole()
    refute ready_after?(r, 0)
    assert_received {:l4es, "STOP", _, _, _}
  end

  # Advances the clock, runs the sandbox's check with L4ES saying it runs, and
  # says whether it is still ready.
  defp ready_after?(r, ms) do
    SystemsClock.advance(ms)
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "running"})
    due!(r).spec["state"] == "ready"
  end

  defp flush_asked do
    receive do
      {:asked, _, _} -> flush_asked()
    after
      0 -> :ok
    end
  end

  defp lost!(r) do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "stopped"})
    due!(r)
  end

  test "a lost sandbox tells its active Task once, keeps its disk and starts nothing",
       %{reservation: r} do
    lost = lost!(r)
    assert lost.spec["state"] == "lost"
    assert lost.spec["disk"]

    assert due!(r).spec["lost_notice"] == nil

    assert [
             %{
               "content" => notice,
               "agent_id" => agent_id,
               "metadata" => %{"kind" => "sandbox_notice"}
             }
           ] = Task.messages()

    assert agent_id == r.agent_id
    assert notice =~ "has not completed"
    assert notice =~ "nothing is run again on its own"

    # A station that cannot be given a Message asks for its sandbox: the
    # notice wakes none, and another check says nothing more.
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == lost.generation
    assert workload(r).spec["state"] == "lost"
    assert due!(r).spec["state"] == "lost"
    assert [_notice] = Task.messages()
  end

  test "a lost sandbox's notice that was not written is written at a later check; a reply wakes the sandbox",
       %{reservation: r} do
    Task.refuse_appends(:timeout)
    lost = lost!(r)
    assert lost.spec["state"] == "lost"

    assert due!(r).spec["lost_notice"] == true
    assert workload(r).spec["next_check_at"] != nil
    assert Task.messages() == []

    SystemsRuntime.Agent.update(Task, &Map.delete(&1, :refuse))
    assert due!(r).spec["lost_notice"] == nil
    assert [%{"metadata" => %{"kind" => "sandbox_notice"}}] = Task.messages()

    reply!(r)
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert workload(r).generation == lost.generation + 1
    assert workload(r).spec["state"] == "starting"
  end

  # A sandbox lost before its Task was told: no notice due, no check due.
  defp lost_long_ago!(r) do
    lost = lost!(r)

    {:ok, _} =
      Store.update(lost.id, fn w ->
        {:ok, w.spec |> Map.delete("lost_notice") |> Map.put("next_check_at", nil)}
      end)

    workload(r)
  end

  test "the pass tells an active Task of a sandbox lost long ago once, and starts nothing",
       %{reservation: r} do
    lost = lost_long_ago!(r)
    flush_asked()

    assert {:ok, _counts} = LostSandboxNotices.run()
    marked = workload(r)

    assert Map.delete(marked.spec, "lost_notice") |> Map.delete("next_check_at") ==
             Map.delete(lost.spec, "next_check_at")

    CodingSandboxes.check_due()
    assert [%{"metadata" => %{"kind" => "sandbox_notice"}}] = Task.messages()
    assert Task.status("", "") == {:ok, "active"}

    assert {:ok, _counts} = LostSandboxNotices.run()
    CodingSandboxes.check_due()
    assert [_notice] = Task.messages()

    assert workload(r).generation == lost.generation
    assert workload(r).spec["state"] == "lost"
    refute_received {:asked, _, _}
  end

  test "the pass tells no Task in review, and marks nothing but lost sandboxes",
       %{reservation: r} do
    lost_long_ago!(r)
    Task.set_status("ready_for_review")
    assert {:ok, _counts} = LostSandboxNotices.run()
    CodingSandboxes.check_due()
    assert Task.messages() == []

    {:ok, _} = Store.update(workload(r).id, &{:ok, Map.put(&1.spec, "state", "stopped")})
    assert {:ok, _counts} = LostSandboxNotices.run()
    assert workload(r).spec["lost_notice"] == nil
  end

  defp stored(id) do
    {:ok, w} = Store.get(id)
    w
  end

  # A second Task's sandbox, lost before its Task was told.
  defp other_lost!(r) do
    other = %{r | conversation_id: "cnv_other", device_id: Store.device_id("cnv_other")}
    :ok = CodingSandboxes.reserve(other)

    {:ok, _} =
      Store.update(workload(other).id, fn w ->
        {:ok, Map.merge(w.spec, %{"state" => "lost", "next_check_at" => nil})}
      end)

    workload(other)
  end

  test "the pass for one Workload tells its Task once and leaves another lost Workload alone",
       %{reservation: r} do
    lost = lost_long_ago!(r)
    other = other_lost!(r)
    target = [workload: lost.id, generation: lost.generation]

    assert {:ok, %{marked: 1, pages: 1, cursor: id, done: true}} = LostSandboxNotices.run(target)
    assert id == lost.id
    CodingSandboxes.check_due()
    assert [_notice] = Task.messages()

    assert {:ok, %{marked: 1}} = LostSandboxNotices.run(target)
    CodingSandboxes.check_due()
    assert [_notice] = Task.messages()

    untouched = stored(other.id)
    assert untouched.spec == other.spec
    assert untouched.generation == other.generation
  end

  test "the pass for one Workload refuses another generation or state and changes nothing",
       %{reservation: r} do
    lost = lost_long_ago!(r)

    assert {:error, :stale_generation} =
             LostSandboxNotices.run(workload: lost.id, generation: lost.generation + 1)

    assert workload(r).spec == lost.spec

    {:ok, _} = Store.update(lost.id, &{:ok, Map.put(&1.spec, "state", "stopped")})

    assert {:error, :not_lost} =
             LostSandboxNotices.run(workload: lost.id, generation: lost.generation)

    assert workload(r).spec["lost_notice"] == nil
  end

  test "the pass stops at its page budget and goes on from its cursor", %{reservation: r} do
    lost = lost_long_ago!(r)
    other = other_lost!(r)

    assert {:ok, %{marked: 1, pages: 1, cursor: cursor, done: false}} =
             LostSandboxNotices.run(page: 1, max_pages: 1)

    assert is_binary(cursor)

    assert {:ok, %{done: true}} = LostSandboxNotices.run(after: cursor, page: 1, max_pages: 1000)
    assert stored(lost.id).spec["lost_notice"] == true
    assert stored(other.id).spec["lost_notice"] == true
  end

  test "a lost sandbox of a Task in review says nothing: nobody waits on it", %{reservation: r} do
    Task.set_status("ready_for_review")
    assert lost!(r).spec["state"] == "lost"
    assert due!(r).spec["lost_notice"] == nil
    assert Task.messages() == []
  end

  test "a sandbox L4ES did not stop when its Task ended is stopped at the next checks",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    name = due!(r).spec["sandbox"]
    Answers.push("STOP", 503, %{"error" => "unavailable"})
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    CodingSandboxes.check_due()

    w = workload(r)
    assert w.spec["state"] == "ended"
    assert w.spec["leftover"] == [%{"name" => name, "epoch" => 0}]
    assert w.spec["next_check_at"]
    assert_received {:l4es, "STOP", _, _, _}

    w = due!(r)
    assert_received {:l4es, "STOP", path, _, _}
    assert path =~ name
    assert w.spec["leftover"] == []
    assert w.spec["next_check_at"] == nil
  end

  test "a create that was not answered is asked again by its name", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    name = CodingSandboxes.sandbox_name("cnv_code", 1)
    Answers.push("POST", 503, %{"error" => "unavailable"})

    # Its name is kept before the create is asked, so it is not lost.
    w = due!(r)
    assert w.spec["sandbox"] == name
    assert w.spec["created"] == false

    # Asked again: L4ES answers the sandbox it made, if it made it.
    w = due!(r)
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}
    assert_received {:l4es, "POST", _, _, %{"name" => ^name}}
    assert w.spec["created"] == true
    assert w.spec["state"] == "starting"
  end

  test "a Task status it has already left does not end its sandbox", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    # A recovered publication of an earlier `failed`, after a message reopened the Task.
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "failed")
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "starting"
    refute workload(r).spec["end"]
  end

  test "an ended Task gives up its sandbox", %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ended"
    assert_received {:l4es, "STOP", _, _, _}

    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "active")
    assert workload(r).spec["state"] == "ended"
  end

  test "a sandbox's start is timed from its reservation to its station's connection, by generation, and the end of its run is counted",
       %{reservation: r} do
    watch_telemetry!()
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    SystemsClock.advance(12_000)
    connect!(r)
    assert_received {:telemetry, @start, %{duration: made}, %{kind: :create, outcome: :ok}}
    assert made >= 12_000
    # The same run connecting again is not another start.
    connect!(r)
    refute_received {:telemetry, @start, _, _}

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert due!(r).spec["state"] == "stopped"
    assert_received {:telemetry, @end_event, %{}, %{state: "stopped"}}

    # Started again for a Message: the next generation's start is a wake.
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    due!(r)
    SystemsClock.advance(4_000)
    connect!(r)
    assert_received {:telemetry, @start, %{duration: woken}, %{kind: :wake, outcome: :ok}}
    assert woken >= 4_000 and woken < 12_000

    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ended"
    assert_received {:telemetry, @end_event, %{}, %{state: "ended"}}
    refute_received {:telemetry, @start, _, _}
  end

  test "the fleet gauges count sandboxes by state, and when the oldest started starting",
       %{reservation: r} do
    import Ecto.Query, only: [from: 2]

    # Earlier tests' sandboxes left in starting would be the oldest here.
    SalixStore.Repo.update_all(
      from(w in SalixStore.Compute.Workload,
        where: w.kind in ^Store.kinds(),
        update: [set: [spec: fragment("jsonb_set(?, '{state}', '\"stopped\"')", w.spec)]]
      ),
      []
    )

    watch_telemetry!()
    :ok = CodingSandboxes.reserve(r)
    # The record keeps microseconds; the gauge has whole milliseconds.
    reserved_at = SystemsClock.system_time(:microsecond) / 1_000_000
    SystemsClock.advance(30_000)
    assert :ok = CodingSandboxes.FleetMetrics.emit()
    assert_received {:telemetry, @records, %{count: starting}, %{state: "starting"}}
    assert starting >= 1
    assert_received {:telemetry, @records, %{count: _}, %{state: "lost"}}
    assert_received {:telemetry, @oldest_starting, %{timestamp_seconds: since}, %{}}
    assert_in_delta since, reserved_at, 0.001

    due!(r)
    connect!(r)
    drain_telemetry()
    assert :ok = CodingSandboxes.FleetMetrics.emit()
    assert_received {:telemetry, @records, %{count: ready}, %{state: "ready"}}
    assert ready >= 1
    # With nothing starting, the time of publishing: a node that stops
    # publishing leaves a value whose age grows.
    assert_received {:telemetry, @oldest_starting, %{timestamp_seconds: since}, %{}}
    assert since == SystemsClock.system_time(:millisecond) / 1_000
  end

  test "a sandbox that does not connect within 5 minutes fails, and the Task says so",
       %{reservation: r} do
    watch_telemetry!()
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    SystemsClock.advance(301_000)
    assert due!(r).spec["state"] == "failed"
    assert_received {:l4es, "STOP", _, _, _}
    assert_received {:telemetry, @start, %{duration: gave_up}, %{kind: :create, outcome: :failed}}
    assert gave_up >= 301_000
    assert_received {:telemetry, @end_event, %{}, %{state: "failed"}}

    assert [
             %{
               "content" =>
                 "The sandbox could not run: the sandbox did not start within 5 minutes" <>
                   _
             }
           ] =
             Task.messages()
  end

  test "the notice of a failed start does not start the sandbox again; a reply does",
       %{reservation: r} do
    SystemsRuntime.put_env(:salix_web, :coding_github, NoGitHub)
    :ok = CodingSandboxes.reserve(r)
    failed = due!(r)
    assert failed.spec["state"] == "failed"

    assert [
             %{
               "content" =>
                 "The sandbox could not run: the Workspace has no GitHub account connected. Reply to try again.",
               "metadata" => %{"kind" => "sandbox_notice"}
             }
           ] = Task.messages()

    # The notice is a Message of the Task, and the Task's actor tells the
    # stations of each one added, as of a reply. The sandbox's station never
    # took the Task, so the Message asks for a sandbox that will
    # (`CodingSandboxes.appended/2`): the notice must not be one that does.
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert workload(r).generation == failed.generation
    assert workload(r).spec["state"] == "failed"
    CodingSandboxes.check_due()
    assert [_notice] = Task.messages()

    # A reply starts it again: the start fails as before, and is said again.
    reply!(r)
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()
    assert workload(r).generation == failed.generation + 1
    assert due!(r).spec["state"] == "failed"
    assert [_notice, _reply, %{"metadata" => %{"kind" => "sandbox_notice"}}] = Task.messages()
  end

  test "a Task that ends while its sandbox still starts ends the run; that is no failed start",
       %{reservation: r} do
    watch_telemetry!()
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    CodingSandboxes.check_due()
    assert workload(r).spec["state"] == "ended"
    assert_received {:telemetry, @end_event, %{}, %{state: "ended"}}
    refute_received {:telemetry, @start, _, _}
  end

  test "a token that expires is replaced in L4ES shortly before it does", %{reservation: r} do
    expires = SystemsClock.system_time(:millisecond) + 180_000
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_group_token", expires})
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    path =
      "/api/workspaces/comma:#{r.group_id}/sandboxes/#{workload(r).spec["sandbox"]}/github_token"

    # Not due yet: the next check is when it is, before the usual 5 minutes.
    w = due!(r)
    refute_received {:l4es, "PUT", _, _, _}
    {:ok, at, _} = DateTime.from_iso8601(w.spec["next_check_at"])
    assert DateTime.to_unix(at, :millisecond) == expires - 45_000

    # Then the credential store has the next token, and L4ES gets it.
    later = expires + :timer.hours(8)
    SystemsRuntime.put_env(:salix_web, :coding_test_github_token, {"ghu_next", later})
    SystemsClock.advance(135_000)
    CodingSandboxes.check_due()
    assert_received {:l4es, "PUT", ^path, _, %{"token" => "ghu_next"}}
    assert workload(r).spec["github_expires_at"] == later
  end

  test "without L4ES no sandbox is reserved", %{reservation: r} do
    SystemsRuntime.delete_env(:salix_web, :l4es)
    assert {:error, :sandbox_unavailable} = CodingSandboxes.reserve(r)
  end

  test "a parked coding sandbox wakes on task_loop_wake and delivers the wake message via task.put",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    w1 = due!(r)
    connect!(r)
    assert workload(r).spec["state"] == "ready"

    # Park the sandbox as stopped (simulating an idle/parked sandbox).
    {:ok, _} =
      Store.update(w1.id, fn current ->
        {:ok, Map.merge(current.spec, %{"state" => "stopped", "sandbox" => nil})}
      end)

    # An ordinary system message is passed over by worker_owes_answer?, while
    # task_loop_wake counts as unanswered work for the Worker.
    {:ok, _} =
      Task.append(r.group_id, "cnv_code", nil, %{
        "kind" => "message",
        "actor_type" => "system",
        "content" => "ordinary system status",
        "client_request_id" => "sys-ordinary"
      })

    assert {:ok, false} = StationTasks.worker_owes_answer?(r.group_id, "cnv_code", r.agent_id)

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", nil, %{
        "kind" => "message",
        "actor_type" => "system",
        "content" => "Loop wake: PR #99 opened",
        "metadata" => %{"message_type" => "task_loop_wake", "loop_id" => "lop_99"},
        "delivery_filter" => %{"participant_ids" => ["ptp_worker"]},
        "client_request_id" => "loop-wake-99"
      })

    assert {:ok, true} = StationTasks.worker_owes_answer?(r.group_id, "cnv_code", r.agent_id)

    # Reopening or appending wakes the parked sandbox to a new generation.
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "active")
    CodingSandboxes.check_due()
    w2 = workload(r)
    assert w2.generation == w1.generation + 1

    # Once the new generation starts and connects, task.put delivers the wake message.
    _ = due!(r)
    connect!(r)
    :ok = StationTasks.appended(r.group_id, "cnv_code")
    settle()

    assert_received {:asked, "task.put", %{"messages" => put_messages}}

    assert Enum.any?(put_messages, fn msg ->
             msg["text"] == "Loop wake: PR #99 opened" and
               msg["author"] == %{"kind" => "ember", "id" => "system"}
           end)
  end

  test "completed sandbox Loop Task is reclaimed immediately as ended even with a trailing task_loop_wake",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    w1 = due!(r)
    connect!(r)
    assert workload(r).spec["state"] == "ready"

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", nil, %{
        "kind" => "message",
        "actor_type" => "system",
        "content" => "Final loop wake",
        "metadata" => %{"message_type" => "task_loop_wake", "loop_id" => "lop_final"},
        "client_request_id" => "wake-final"
      })

    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")

    assert due!(r).spec["state"] == "ended"
    assert_received {:l4es, "STOP", _, _, _}

    # A completed Task is not woken again even with a trailing task_loop_wake.
    :ok = CodingSandboxes.wake(r.group_id, Store.device_id("cnv_code"))
    assert workload(r).generation == w1.generation
    assert workload(r).spec["state"] == "ended"
  end

  test "active Loop sandbox parks after 3 minutes despite a Router receipt note, but stays ready on a real task_command",
       %{reservation: r} do
    defmodule ActiveTaskLoops do
      @behaviour SalixIM.Ports.TaskLoops
      @impl true
      def request_task_loop(_), do: {:error, :unused}
      @impl true
      def task_loops(_group_id, ids) do
        {:ok,
         Map.new(ids, fn id ->
           {id,
            %{
              "loop_id" => "lop_idle_3m",
              "status" => "active",
              "trigger" => %{"events" => "PR review"},
              "run_count" => 0
            }}
         end)}
      end

      @impl true
      def end_task_loops(_group_id, _id, _reason), do: :ok
      @impl true
      def delete_task_loops(_group_id, _id), do: {:ok, 0}
    end

    previous_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, ActiveTaskLoops)

    on_exit(fn ->
      if previous_loops,
        do: SystemsRuntime.put_env(:salix_im, :task_loops_mod, previous_loops),
        else: SystemsRuntime.delete_env(:salix_im, :task_loops_mod)
    end)

    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    # Worker finished setup, then Router posted an ordinary acknowledgement note.
    {:ok, _} =
      Task.append(r.group_id, "cnv_code", r.agent_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => r.agent_id,
        "content" => "Loop active.",
        "metadata" => %{"declared" => "all_done"},
        "client_request_id" => "worker-setup"
      })

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", "agt_router", %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => "Thanks, relayed to user.",
        "client_request_id" => "router-ack"
      })

    # Real task_command keeps sandbox ready at 3 minutes...
    {:ok, _} =
      Task.append(r.group_id, "cnv_code", "agt_router", %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => "Also check lint errors.",
        "metadata" => %{"message_type" => "task_command"},
        "client_request_id" => "router-cmd"
      })

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    assert due!(r).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    # ...while once Worker answers and Router only posts a non-command receipt, 3 minutes parks it.
    {:ok, _} =
      Task.append(r.group_id, "cnv_code", r.agent_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => r.agent_id,
        "content" => "Updated loop to check lint too.",
        "metadata" => %{"declared" => "all_done"},
        "client_request_id" => "worker-cmd-done"
      })

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", "agt_router", %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => "Got it, informed user.",
        "client_request_id" => "router-ack-2"
      })

    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "restarting a completed sandbox Loop Task back to active wakes a new generation and parks as stopped after 3 minutes idle",
       %{reservation: r} do
    defmodule RestartedActiveTaskLoops do
      @behaviour SalixIM.Ports.TaskLoops
      @impl true
      def request_task_loop(_), do: {:error, :unused}
      @impl true
      def task_loops(_group_id, ids) do
        {:ok,
         Map.new(ids, fn id ->
           {id,
            %{
              "loop_id" => "lop_restarted",
              "status" => "active",
              "trigger" => %{"events" => "PR review"},
              "run_count" => 0
            }}
         end)}
      end

      @impl true
      def end_task_loops(_group_id, _id, _reason), do: :ok
      @impl true
      def delete_task_loops(_group_id, _id), do: {:ok, 0}
    end

    previous_loops = SystemsRuntime.get_env(:salix_im, :task_loops_mod)
    SystemsRuntime.put_env(:salix_im, :task_loops_mod, RestartedActiveTaskLoops)

    on_exit(fn ->
      if previous_loops,
        do: SystemsRuntime.put_env(:salix_im, :task_loops_mod, previous_loops),
        else: SystemsRuntime.delete_env(:salix_im, :task_loops_mod)
    end)

    :ok = CodingSandboxes.reserve(r)
    w1 = due!(r)
    connect!(r)

    # First generation completes and is reclaimed as ended.
    Task.set_status("completed")
    :ok = CodingSandboxes.task_status(r.group_id, "cnv_code", "completed")
    assert due!(r).spec["state"] == "ended"
    assert_received {:l4es, "STOP", _, _, _}

    # Restarting the Loop Task sets it active and appends a new command -> wakes gen 2.
    Task.set_status("active")

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", "agt_router", %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => "agt_router",
        "content" => "Resume watching PRs.",
        "metadata" => %{"message_type" => "task_command"},
        "client_request_id" => "router-restart-cmd"
      })

    :ok = CodingSandboxes.wake(r.group_id, Store.device_id("cnv_code"))
    assert workload(r).generation == w1.generation + 1
    _w2 = due!(r)
    connect!(r)

    {:ok, _} =
      Task.append(r.group_id, "cnv_code", r.agent_id, %{
        "kind" => "message",
        "actor_type" => "agent",
        "agent_id" => r.agent_id,
        "content" => "Restarted loop active.",
        "metadata" => %{"declared" => "all_done"},
        "client_request_id" => "worker-restarted"
      })

    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 180_000})
    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  # --- Runtime keepalive and segmented metering (SalixWeb.CodingSandboxes.Keepalive)

  defp alive_due!(r, ms) do
    SystemsClock.advance(ms)
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])
    Store.mark_tasks_due(workload(r))
    due!(r)
  end

  defp running_shared!(r) do
    a = r |> plain_shared!() |> Map.put(:requester, "usr_member") |> seats!()
    assert :ok = CodingSandboxes.reserve(a)
    due!(a)
    connect!(a)
    due!(a)
    assert workload(a).spec["state"] == "ready"
    a
  end

  defmodule QuietMetering do
    @moduledoc "A meter that takes every interval."
    def meter_vm_interval(_attrs), do: {:ok, :metered}
  end

  # The Group's organization (its own tenant here) has `limit` always-on
  # seats, and its time is charged to a billing account through a meter.
  defp seats!(r, limit \\ 10) do
    # The app's fee control needs a billing store; a test that asks for one sets its own.
    if SystemsRuntime.get_env(:salix_web, :vm_authorization_mod) ==
         SalixWeb.VMAuthorization.BillingCore,
       do:
         SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, SalixWeb.VMAuthorization.Noop)

    if is_nil(SystemsRuntime.get_env(:salix_web, :vm_metering_mod)) do
      SystemsRuntime.put_env(:salix_web, :vm_metering_mod, QuietMetering)
      on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :vm_metering_mod) end)
    end

    {:ok, group} = Salix.Control.Groups.get(r.group_id)

    if get_in(group, ["billing_owner", "billing_account_id"]) in [nil, ""],
      do: billed!(r, "ba_sandbox")

    {:ok, _} = Keepalive.put_limit(r.tenant_id, limit)
    r
  end

  # The intervals metered since the last call, as `{source_key, ms}`.
  defp metered_segments(acc \\ []) do
    receive do
      {:metered, %{source_key: key, interval_start_ms: s, interval_end_ms: e}} ->
        metered_segments([{key, e - s} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp keepalive_notices do
    Enum.filter(Task.messages(), &String.contains?(&1["content"], "renew the keepalive"))
  end

  test "a Task's keepalive holds the shared sandbox past its idle limit, reminds once, and only it renews",
       %{reservation: r} do
    a = running_shared!(r)
    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)

    assert {:ok, %{"keepalive_until" => iso}} =
             Keepalive.set(a.group_id, a.conversation_id, 30)

    until = workload(a).spec["keepalive_until"]
    {:ok, at, _} = DateTime.from_iso8601(iso)
    assert DateTime.to_unix(at, :millisecond) == until

    idle = %{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000}
    Station.status(a.conversation_id, idle)
    Station.status(b.conversation_id, idle)
    alive_due!(a, 1_000)

    assert workload(b).spec["attachment_status"] == "idle"
    assert workload(a).spec["attachment_status"] == "active"
    assert workload(a).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    # Another Task's work renews no lease.
    reply!(b)
    CodingSandboxes.appended(b.group_id, b.conversation_id)
    assert workload(a).spec["keepalive_until"] == until

    # Less than 72 hours before it expires: one notice for this lease.
    alive_due!(a, 27 * 86_400_000 - 60_000)
    assert keepalive_notices() == []
    alive_due!(a, 60_000)
    assert [_] = keepalive_notices()
    alive_due!(a, 300_000)
    assert [_] = keepalive_notices()
    assert workload(a).spec["state"] == "ready"

    # The owner releases every lease: the usual idle limit stops the sandbox.
    assert {:ok, 1} = Keepalive.release_all(a.tenant_id, a.group_id, "usr_member")
    assert Keepalive.status(a.tenant_id, a.group_id, "usr_member").active == false
    assert due!(a).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "an ended Task loses its lease, and an expired lease stops the sandbox by its idle limit",
       %{reservation: r} do
    a = running_shared!(r)
    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 1)
    assert {:ok, _} = Keepalive.set(b.group_id, b.conversation_id, 30)

    Task.set_status(b.conversation_id, "completed")
    CodingSandboxes.task_status(b.group_id, b.conversation_id, "completed")
    due!(a)
    assert workload(b).spec["attachment_status"] == "ended"
    assert workload(b).spec["keepalive_until"] == nil
    assert {:error, :task_detached} = Keepalive.set(b.group_id, b.conversation_id, 30)

    idle = %{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000}
    Station.status(a.conversation_id, idle)
    assert alive_due!(a, 3_600_000).spec["state"] == "ready"
    assert Keepalive.status(a.tenant_id, a.group_id, "usr_member").active

    assert alive_due!(a, 86_400_000).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "a Worker sets and releases only its own Task's keepalive", %{reservation: r} do
    %{r: r, home: home, parent: parent} = worker_in_task!(r)

    keepalive = fn params, task ->
      SalixIM.Provider.call_api(r.agent_id, "internal", "internal.task.keepalive", %{
        "connect_id" => "internal",
        "params" => params,
        "tool_context" => %{"task_conversation_id" => task}
      })
    end

    # Its Task does not run on a managed sandbox yet.
    assert {:error, "Only a Task on a managed sandbox" <> _} =
             keepalive.(%{"keepalive" => true}, parent)

    # The member whose sandbox it is grants it.
    m = %{r | conversation_id: parent} |> shared_member!() |> seats!()
    {:ok, _} = Store.create(Map.put(m, :workspace, "comma:" <> r.group_id))

    assert {:ok, %{"keepalive_until" => until, "conversation_id" => ^parent}} =
             keepalive.(%{"keepalive" => true, "days" => 3}, parent)

    assert is_binary(until)
    assert is_integer(workload(m).spec["keepalive_until"])

    assert {:error, "pass keepalive" <> _} =
             keepalive.(%{"keepalive" => true, "days" => 31}, parent)

    # A Task it is not the Worker of is not its own.
    assert {:error, _} = keepalive.(%{"keepalive" => true}, home)

    assert {:ok, %{"keepalive_until" => nil}} = keepalive.(%{"keepalive" => false}, parent)
    assert workload(m).spec["keepalive_until"] == nil
  end

  test "an isolated sandbox holds a keepalive past its idle limit until it stops or expires",
       %{reservation: r} do
    r = r |> shared_member!() |> Map.delete(:member_user_id) |> Map.put(:requester, "usr_member")
    r = %{r | device_id: Store.device_id(r.conversation_id)} |> seats!()

    assert {:error, :no_sandbox} =
             Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")

    running!(r)

    assert {:error, :invalid_days} =
             Keepalive.set(r.group_id, r.conversation_id, 31, actor: "usr_member")

    assert {:ok, %{"keepalive_until" => iso}} =
             Keepalive.set(r.group_id, r.conversation_id, 4, actor: "usr_member")

    assert is_binary(iso)
    assert workload(r).spec["keepalive_quota_tenant"] == r.tenant_id

    # Idle well past its limit: the lease holds it, and one notice comes before it expires.
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    assert alive_due!(r, 23 * 3_600_000).spec["state"] == "ready"
    assert keepalive_notices() == []
    assert alive_due!(r, 2 * 3_600_000).spec["state"] == "ready"
    assert [_] = keepalive_notices()

    assert %{"occupied" => 1, "workloads" => [%{"kind" => "coding_sandbox"}]} =
             Keepalive.usage(r.tenant_id)

    assert %{"occupied" => 1} = Keepalive.usage(r.tenant_id)

    # The lease expires: the usual idle limit stops the sandbox and clears it.
    assert alive_due!(r, 3 * 86_400_000).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
    assert workload(r).spec["keepalive_until"] == nil
    assert workload(r).spec["keepalive_reminded_for"] == nil
    assert %{"occupied" => 0} = Keepalive.usage(r.tenant_id)

    assert {:error, :sandbox_not_running} =
             Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")
  end

  test "an isolated sandbox's stop clears its lease, and an operator's release lets it stop",
       %{reservation: r} do
    r = r |> shared_member!() |> Map.delete(:member_user_id) |> Map.put(:requester, "usr_member")
    r = %{r | device_id: Store.device_id(r.conversation_id)} |> seats!()
    running!(r)
    assert {:ok, _} = Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")
    id = workload(r).id
    assert {:error, :not_found} = Keepalive.release_workload("tnt_other", id)
    assert {:ok, 1} = Keepalive.release_workload(r.tenant_id, id)
    assert workload(r).spec["keepalive_until"] == nil
    idle_stop!(r, 60_000)

    # A lease on the next run is cleared by that run's stop too.
    reply!(r, "go on")
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    due!(r)
    connect!(r)
    assert {:ok, _} = Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")
    Task.set_status(r.conversation_id, "completed")
    CodingSandboxes.task_status(r.group_id, r.conversation_id, "completed")
    assert due!(r).spec["state"] == "ended"
    assert workload(r).spec["keepalive_until"] == nil
  end

  test "an isolated sandbox lost while leased tells its Task the lease is gone", %{reservation: r} do
    r = r |> shared_member!() |> Map.delete(:member_user_id) |> Map.put(:requester, "usr_member")
    r = %{r | device_id: Store.device_id(r.conversation_id)} |> seats!()
    running!(r)
    assert {:ok, _} = Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "lost"})
    assert due!(r).spec["state"] == "lost"
    assert workload(r).spec["keepalive_until"] == nil
    due!(r)

    assert [_] =
             Enum.filter(
               Task.messages(),
               &String.contains?(&1["content"], "Any keepalive on this sandbox was released")
             )
  end

  test "a shared Session that only waits stops at 2 hours of one wait unless it holds a keepalive",
       %{reservation: r} do
    a = running_shared!(r)

    waiting = fn ms ->
      Station.status(a.conversation_id, %{"state" => "waiting", "pending" => 0, "for_ms" => ms})
    end

    waiting.(3 * 3_600_000)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    assert alive_due!(a, 60_000).spec["state"] == "ready"

    assert {:ok, %{"keepalive_until" => nil}} =
             Keepalive.set(a.group_id, a.conversation_id, false)

    # The station counts each wait; a turn ends one, so the next counts from zero.
    waiting.(110 * 60_000)
    assert alive_due!(a, 1_000).spec["state"] == "ready"
    Station.status(a.conversation_id, %{"state" => "running", "pending" => 0, "for_ms" => 0})
    assert alive_due!(a, 5 * 60_000).spec["state"] == "ready"
    waiting.(10 * 60_000)
    assert alive_due!(a, 10 * 60_000).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}

    waiting.(2 * 3_600_000)
    assert alive_due!(a, 60_000).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
  end

  test "an isolated Session that waits again after a turn, or after a wake, is not stopped early",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{"state" => "waiting", "pending" => 0, "for_ms" => 110 * 60_000})
    assert alive_due!(r, 60_000).spec["state"] == "ready"

    reply!(r, "one more thing")
    CodingSandboxes.appended(r.group_id, r.conversation_id)
    Station.status(%{"state" => "running", "pending" => 0, "for_ms" => 0})
    assert alive_due!(r, 5 * 60_000).spec["state"] == "ready"
    Station.status(%{"state" => "waiting", "pending" => 0, "for_ms" => 10 * 60_000})
    assert alive_due!(r, 10 * 60_000).spec["state"] == "ready"

    Station.status(%{"state" => "waiting", "pending" => 0, "for_ms" => 121 * 60_000})
    assert alive_due!(r, 60_000).spec["state"] == "stopped"

    # A reply wakes it; its Session waits on its watch again.
    reply!(r, "start the watch again")
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert due!(r).generation == 2
    connect!(r)
    Station.status(%{"state" => "waiting", "pending" => 0, "for_ms" => 30_000})
    assert alive_due!(r, 60_000).spec["state"] == "ready"
  end

  test "a lease of 3 days or less gets no expiry notice, and its renewals none either",
       %{reservation: r} do
    a = running_shared!(r)
    Station.status(a.conversation_id, %{"state" => "waiting", "pending" => 0, "for_ms" => 0})

    for days <- [1, 1, 3] do
      assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, days)
      alive_due!(a, 1_000)
    end

    assert keepalive_notices() == []
  end

  test "a release counts only the leases it released", %{reservation: r} do
    a = running_shared!(r)
    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    assert {:ok, _} = Keepalive.set(b.group_id, b.conversation_id, 30)
    assert {:ok, _} = Keepalive.set(b.group_id, b.conversation_id, false)

    assert {1, [_]} =
             Store.keepalive_leases(workload(a), SystemsClock.system_time(:millisecond))

    assert {:ok, 1} = Keepalive.release_all(a.tenant_id, a.group_id, "usr_member")
    assert {:ok, 0} = Keepalive.release_all(a.tenant_id, a.group_id, "usr_member")
  end

  test "a lease set on an idle attachment makes it active and holds the sandbox",
       %{reservation: r} do
    a = running_shared!(r)
    b = %{a | conversation_id: SalixStore.Ids.new_conversation_id()}
    assert :ok = CodingSandboxes.reserve(b)
    due!(a)
    idle = %{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000}
    Station.status(a.conversation_id, idle)
    Station.status(b.conversation_id, %{"state" => "running", "pending" => 0, "for_ms" => 0})
    alive_due!(a, 1_000)
    assert workload(a).spec["attachment_status"] == "idle"

    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    assert workload(a).spec["attachment_status"] == "active"

    Station.status(b.conversation_id, idle)
    assert alive_due!(b, 1_000).spec["state"] == "ready"
    assert workload(a).spec["attachment_status"] == "active"
    assert workload(b).spec["attachment_status"] == "idle"
    assert Keepalive.status(a.tenant_id, a.group_id, "usr_member").active
  end

  test "a lost run loses every lease on the sandbox", %{reservation: r} do
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    Answers.push({"GET", sandbox_path(a)}, 200, %{"state" => "lost"})
    assert due!(a).spec["state"] == "lost"
    assert workload(a).spec["keepalive_until"] == nil
    refute Keepalive.status(a.tenant_id, a.group_id, "usr_member").active
    assert {:error, :sandbox_not_running} = Keepalive.set(a.group_id, a.conversation_id, 30)
  end

  defp ledger!(fails \\ 0, lost_acks \\ 0) do
    SystemsRuntime.put_env(:salix_web, :vm_metering_mod, LedgerMetering)
    SystemsRuntime.put_env(:salix_web, :coding_test_ledger, MapSet.new())
    SystemsRuntime.put_env(:salix_web, :coding_test_meter_fails, fails)
    SystemsRuntime.put_env(:salix_web, :coding_test_meter_lost_acks, lost_acks)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :vm_metering_mod) end)
  end

  defp running!(r) do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    Station.status(%{"state" => "running", "pending" => 0, "for_ms" => 0})
    workload(r).spec["ready_at"]
  end

  defp idle_stop!(r, ms) do
    SystemsClock.advance(ms)
    Station.status(%{"state" => "idle", "pending" => 0, "for_ms" => 3 * 3_600_000})
    {:ok, _} = Registry.heartbeat(workload(r).spec["connector_run_id"])
    assert due!(r).spec["state"] == "stopped"
  end

  @min 60_000

  test "a running sandbox is metered in fixed 15-minute segments, each charged to the owner at its start",
       %{reservation: r} do
    ledger!()

    owner = fn account ->
      {:ok, _} =
        Salix.Control.Groups.update(
          r.group_id,
          %{"billing_owner" => %{"billing_account_id" => account, "surface" => "comma"}},
          r.tenant_id
        )
    end

    owner.("ba_first")
    ready = running!(r)

    alive_due!(r, 10 * @min)
    assert [] = metered_segments()

    alive_due!(r, 6 * @min)
    first_end = ready + 15 * @min

    assert_received {:metered,
                     %{
                       interval_start_ms: ^ready,
                       interval_end_ms: ^first_end,
                       duration_seconds: 900,
                       owner_snapshot: %{"billing_account_id" => "ba_first"}
                     }}

    # The Workspace is billed to another account from now: the open segment
    # stays with the owner at its start.
    owner.("ba_second")
    alive_due!(r, 15 * @min)
    second_end = ready + 30 * @min

    assert_received {:metered,
                     %{
                       interval_start_ms: ^first_end,
                       interval_end_ms: ^second_end,
                       owner_snapshot: %{"billing_account_id" => "ba_first"}
                     }}

    idle_stop!(r, 5 * @min)

    assert_received {:metered,
                     %{
                       interval_start_ms: ^second_end,
                       duration_seconds: 360,
                       owner_snapshot: %{"billing_account_id" => "ba_second"}
                     }}

    assert [] = metered_segments()
    assert workload(r).spec["meter_cursor_ms"] == nil
  end

  test "a segment the ledger took but whose answer was lost is charged once, and the next is not cut",
       %{reservation: r} do
    ledger!(0, 1)
    ready = running!(r)

    # The segment is queued with the cursor's move, and stays queued while
    # the meter's answer is lost.
    alive_due!(r, 16 * @min)
    assert workload(r).spec["meter_cursor_ms"] == ready + 15 * @min
    assert [%{"from" => ^ready}] = workload(r).spec["pending_meters"]

    alive_due!(r, 5 * @min)
    assert workload(r).spec["pending_meters"] == nil

    alive_due!(r, 15 * @min)
    assert workload(r).spec["meter_cursor_ms"] == ready + 30 * @min

    assert [{key_a, 900_000}, {key_b, 900_000}] = metered_segments()
    assert String.ends_with?(key_a, ":#{ready}:#{ready + 15 * @min}")
    assert String.ends_with?(key_b, ":#{ready + 15 * @min}:#{ready + 30 * @min}")
  end

  test "a segment the meter did not take is metered at the next check, and a backlog closes in order",
       %{reservation: r} do
    ledger!(1)
    ready = running!(r)

    alive_due!(r, 16 * @min)
    assert [] = metered_segments()
    assert [_] = workload(r).spec["pending_meters"]

    # A check after a long gap closes each segment due, one after another.
    alive_due!(r, 20 * @min)
    assert [{_, 900_000}, {_, 900_000}] = metered_segments()
    assert workload(r).spec["meter_cursor_ms"] == ready + 30 * @min

    idle_stop!(r, @min)
    assert [{_, 420_000}] = metered_segments()
  end

  test "the fee control is asked every 15 minutes even while the meter fails, and its refusal stops the sandbox",
       %{reservation: r} do
    ledger!(1_000)

    {:ok, _} =
      Salix.Control.Groups.update(
        r.group_id,
        %{"billing_owner" => %{"billing_account_id" => "ba_sandbox", "surface" => "comma"}},
        r.tenant_id
      )

    running!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    assert alive_due!(r, 16 * @min).spec["state"] == "failed"
    assert_received {:authorized, %{entrypoint: "sandbox_keepalive"}}
    assert_received {:l4es, "STOP", _, _, _}
    assert [] = metered_segments()
  end

  test "a stop's last segment the meter did not take is metered at a later check",
       %{reservation: r} do
    ledger!()
    ready = running!(r)
    SystemsRuntime.put_env(:salix_web, :coding_test_meter_fails, 2)
    idle_stop!(r, 10 * @min)
    assert [] = metered_segments()
    assert [%{"from" => ^ready, "to" => to}] = workload(r).spec["pending_meters"]
    assert to == ready + 10 * @min

    SystemsClock.advance(31_000)
    CodingSandboxes.check_due()
    assert [{key, 600_000}] = metered_segments()
    assert String.ends_with?(key, ":#{ready}:#{to}")
    assert workload(r).spec["pending_meters"] == nil
  end

  test "a segment the fee control refuses releases every keepalive and stops the sandbox; an outage does not",
       %{reservation: r} do
    {:ok, _} =
      Salix.Control.Groups.update(
        r.group_id,
        %{"billing_owner" => %{"billing_account_id" => "ba_sandbox", "surface" => "comma"}},
        r.tenant_id
      )

    ledger!()
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    Station.status(a.conversation_id, %{"state" => "idle", "pending" => 0, "for_ms" => 0})

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, BillingOutage)
    assert alive_due!(a, 16 * @min).spec["state"] == "ready"
    assert is_integer(workload(a).spec["keepalive_until"])
    assert [{_, 900_000}] = metered_segments()

    # The refused segment is metered once; the stop meters from its end.
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    assert alive_due!(a, 16 * @min).spec["state"] == "failed"
    assert_received {:authorized, %{entrypoint: "sandbox_keepalive", provider: "l4es"}}
    assert_received {:l4es, "STOP", _, _, _}
    assert [{_, 900_000}, {_, 120_000}] = metered_segments()
    assert workload(a).spec["keepalive_until"] == nil
  end

  defmodule UnlimitedBilling do
    @moduledoc "A fee control whose account is recorded at no charge (`allowed_unlimited`)."
    def authorize_vm(attrs) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_web, :coding_test_pid),
        {:authorized, attrs}
      )

      if attrs[:require_metered], do: SalixWeb.VMAuthorization.metered_refusal(), else: :ok
    end
  end

  defmodule GrantPendingBilling do
    @moduledoc "A fee control whose organization pool waits for its month's grant."
    def authorize_vm(_attrs), do: {:error, :pool_grant_pending}
  end

  test "a grant takes a seat of the organization, by a manager, charged to credits; others hold none",
       %{reservation: r} do
    a = running_shared!(r)
    set = fn opts -> Keepalive.set(a.group_id, a.conversation_id, 30, opts) end

    quota = fn answer ->
      SystemsRuntime.put_env(:salix_web, :coding_test_quota_tenants, %{a.group_id => answer})
    end

    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_test_quota_tenants) end)

    # A personal Workspace or a privacy Swarm keeps nothing running; a release is always taken.
    quota.({:denied, :keepalive_enterprise_only})
    assert {:error, :keepalive_enterprise_only} = set.([])
    quota.({:denied, :keepalive_disallowed_in_privacy_swarm})
    assert {:error, :keepalive_disallowed_in_privacy_swarm} = set.([])

    assert {:ok, %{"keepalive_until" => nil}} =
             Keepalive.set(a.group_id, a.conversation_id, false)

    # A Team Workspace in a tenant of its own takes its organization's seats and sandbox limit.
    org = "tnt_org_" <> SystemsRuntime.Proc.uuid()
    quota.({:ok, org})
    assert {:error, {:keepalive_limit_reached, 0}} = set.([])
    {:ok, _} = Keepalive.put_limit(org, 1)
    {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(org, 7)
    assert SalixWeb.L4ES.max_sandboxes(a.tenant_id, a.group_id) == 7

    assert {:error, :keepalive_forbidden} = set.(actor: "usr_viewer")
    assert {:error, :keepalive_forbidden} = set.(actor: "usr_stranger")
    assert {:ok, _} = set.([])
    assert workload(a).spec["keepalive_quota_tenant"] == org

    assert %{"limit" => 1, "occupied" => 1, "workloads" => [%{"task_count" => 1} = seat]} =
             Keepalive.usage(org)

    assert seat["group_id"] == a.group_id
    assert %{"occupied" => 0} = Keepalive.usage(a.tenant_id)

    # The time must be charged to credits from the grant on.
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, UnlimitedBilling)
    assert {:error, :keepalive_requires_metered_billing} = set.([])
    assert_received {:authorized, %{require_metered: true, entrypoint: "sandbox_keepalive_grant"}}
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, GrantPendingBilling)
    assert {:error, :pool_grant_pending} = set.([])
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
    assert {:error, {:billing_unavailable, %{reason: "insufficient_credits"}}} = set.([])
    SystemsRuntime.delete_env(:salix_web, :vm_authorization_mod)
    meter = SystemsRuntime.get_env(:salix_web, :vm_metering_mod)
    SystemsRuntime.delete_env(:salix_web, :vm_metering_mod)
    assert {:error, :keepalive_metering_unconfigured} = set.([])
    SystemsRuntime.put_env(:salix_web, :vm_metering_mod, meter)
    billed!(a, nil)
    assert {:error, :keepalive_requires_metered_billing} = set.([])
    billed!(a, "ba_sandbox")

    # The operator releases the sandbox's leases within its organization only.
    assert {:error, :not_found} = Keepalive.release_workload(a.tenant_id, workload(a).id)
    assert {:ok, 1} = Keepalive.release_workload(org, workload(a).id)
    assert %{"occupied" => 0} = Keepalive.usage(org)

    # A Collaborative Task Group's sandbox runs for its Task only.
    {:ok, _} = Salix.Control.Groups.update(a.group_id, %{"purpose" => "collaboration"})
    assert {:error, :keepalive_not_supported_in_collaboration} = set.([])
  end

  test "a sandbox holding a seat loses its leases once its time is not charged to credits, and runs on; a pool waiting for its grant changes nothing",
       %{reservation: r} do
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    Station.status(a.conversation_id, %{"state" => "running", "pending" => 0, "for_ms" => 0})

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, GrantPendingBilling)
    assert alive_due!(a, 16 * @min).spec["state"] == "ready"
    assert is_integer(workload(a).spec["keepalive_until"])

    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, UnlimitedBilling)
    assert alive_due!(a, 16 * @min).spec["state"] == "ready"
    assert_received {:authorized, %{entrypoint: "sandbox_keepalive", require_metered: true}}
    refute_received {:l4es, "STOP", _, _, _}
    assert workload(a).spec["keepalive_until"] == nil
    assert %{"occupied" => 0} = Keepalive.usage(a.tenant_id)

    # The next check asks without a seat, and the work goes on.
    assert alive_due!(a, 16 * @min).spec["state"] == "ready"
    assert_received {:authorized, %{entrypoint: "sandbox_keepalive", require_metered: false}}
  end

  test "a Worker's keepalive is its Task requester's, read from the Task a product made; a manager's grant renews only while they manage",
       %{reservation: r} do
    %{r: r, router: router} = worker_in_task!(r)
    r = r |> shared_member!() |> seats!()
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_test_admin_demoted) end)

    SystemsRuntime.put_env(:salix_web, :station_tasks,
      conversations: ProductTasks,
      connector: Station
    )

    create = fn key, context ->
      {:ok, %{"conversation_id" => id}} =
        SalixIM.TaskPlacement.create_task_conversation(
          r.group_id,
          router,
          %{
            "content" => "Watch the queue",
            "client_request_id" => key,
            "runs_on" => %{"kind" => "sandbox"}
          },
          context
        )

      id
    end

    # What the Worker API asks for its own Task (`internal.task.keepalive`).
    keepalive = fn task, days -> Keepalive.set(r.group_id, task, days) end

    # An admin's own Task: its sandbox names no requester; the Task does.
    by_admin = create.("by-admin", %{requester_user_id: "usr_admin"})

    assert %{kind: "coding_sandbox", spec: %{"requester" => nil}} =
             workload(%{r | conversation_id: by_admin})

    assert {:ok, %{"keepalive_until" => until}} = keepalive.(by_admin, 30)
    assert is_binary(until)

    by_user = create.("by-user", %{requester_user_id: "usr_plain"})
    assert {:error, :keepalive_forbidden} = keepalive.(by_user, 30)

    # A Task whose owner comes from its parent (its sandbox's requester too)
    # names no protected requester: only a manager's explicit grant.
    {:ok, %{"conversation_id" => child}} =
      SalixIM.TaskPlacement.create_task_conversation(r.group_id, router, %{
        "content" => "Keep the preview up",
        "client_request_id" => "child-of-admin",
        "runs_on" => %{"kind" => "sandbox"},
        "owner_user_id" => "usr_admin"
      })

    assert %{kind: "coding_sandbox", spec: %{"requester" => "usr_admin"}} =
             workload(%{r | conversation_id: child})

    assert {:error, :keepalive_forbidden} = keepalive.(child, 30)
    assert {:ok, _} = Keepalive.set(r.group_id, child, 30, actor: "usr_admin")

    # Who asked is written when the Task is made; an owner written later does not grant.
    SystemsRuntime.put_env(:salix_web, :coding_test_task_owner, "usr_admin")
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_test_task_owner) end)
    assert {:error, :keepalive_forbidden} = keepalive.(by_user, 30)
    SystemsRuntime.delete_env(:salix_web, :coding_test_task_owner)

    # A Task asked for in a chat whose person maps to no one: only a
    # manager's explicit grant, which its Worker then renews.
    from_chat = create.("from-chat", %{})
    chat = %{r | conversation_id: from_chat}
    assert {:error, :keepalive_forbidden} = keepalive.(from_chat, 30)

    # An owner written later names no one either.
    SystemsRuntime.put_env(:salix_web, :coding_test_task_owner, "usr_admin")
    assert {:error, :keepalive_forbidden} = keepalive.(from_chat, 30)
    SystemsRuntime.delete_env(:salix_web, :coding_test_task_owner)

    assert {:error, :keepalive_forbidden} =
             Keepalive.set(r.group_id, from_chat, 30, actor: "usr_plain")

    assert {:ok, _} = Keepalive.set(r.group_id, from_chat, 30, actor: "usr_admin")
    assert workload(chat).spec["keepalive_authorized_by"] == "usr_admin"
    SystemsClock.advance(60_000)
    assert {:ok, _} = keepalive.(from_chat, 7)
    assert workload(chat).spec["keepalive_authorized_by"] == "usr_admin"

    SystemsRuntime.put_env(:salix_web, :coding_test_admin_demoted, true)
    assert {:error, :keepalive_forbidden} = keepalive.(from_chat, 30)
    SystemsRuntime.put_env(:salix_web, :coding_test_admin_demoted, false)

    # A release forgets who granted it: the Worker cannot set it again alone.
    assert {:ok, %{"keepalive_until" => nil}} = keepalive.(from_chat, false)
    assert workload(chat).spec["keepalive_authorized_by"] == nil
    assert {:error, :keepalive_forbidden} = keepalive.(from_chat, 30)
  end

  test "a shared Task that fails loses its lease, and a reply does not bring it back",
       %{reservation: r} do
    plain = running_shared!(r)
    id = SalixStore.Ids.new_conversation_id()
    a = shared_repo(plain, id, "api", "comma/a")
    SystemsRuntime.put_env(:salix_web, :coding_github, NoGitHub)
    assert :ok = CodingSandboxes.reserve(a)
    assert {:ok, %{"keepalive_until" => until}} = Keepalive.set(a.group_id, id, 30)
    assert is_binary(until)
    SystemsClock.advance(1_000)
    assert due!(a).spec["attachment_status"] == "failed"
    assert workload(a).spec["keepalive_until"] == nil
    assert %{"occupied" => 0} = Keepalive.usage(a.tenant_id)

    SystemsRuntime.put_env(:salix_web, :coding_github, GitHub)
    reply!(a)
    CodingSandboxes.appended(a.group_id, id)
    assert workload(a).spec["keepalive_until"] == nil
    assert %{"occupied" => 0} = Keepalive.usage(a.tenant_id)
  end

  test "an isolated sandbox claimed for an idle stop grants no lease in that run, and its check finishes the stop",
       %{reservation: r} do
    r = r |> shared_member!() |> Map.delete(:member_user_id) |> Map.put(:requester, "usr_member")
    r = %{r | device_id: Store.device_id(r.conversation_id)} |> seats!()
    running!(r)
    w = workload(r)
    assert {:ok, _} = Store.claim_idle_stop(w.id, w.generation, &Keepalive.held?/1)

    assert {:error, :sandbox_unavailable} =
             Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")

    # However long the stop takes, the run grants nothing; its check stops it.
    SystemsClock.advance(10 * @min)

    assert {:error, :sandbox_unavailable} =
             Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")

    assert due!(r).spec["state"] == "stopped"
    assert_received {:l4es, "STOP", _, _, _}
    assert workload(r).spec["stopping_for_idle"] == nil

    reply!(r, "go on")
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    due!(r)
    connect!(r)
    assert {:ok, _} = Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")
  end

  test "a check that finds an earlier run's time unmetered leaves the next run and its lease alone",
       %{reservation: r} do
    r = r |> shared_member!() |> Map.delete(:member_user_id) |> Map.put(:requester, "usr_member")
    r = %{r | device_id: Store.device_id(r.conversation_id)} |> seats!()
    running!(r)
    earlier = workload(r)
    idle_stop!(r, @min)

    # The next run is still starting, and already holds a lease.
    reply!(r, "go on")
    :ok = CodingSandboxes.wake(r.group_id, r.device_id)
    assert %{generation: next, spec: %{"state" => "starting"}} = due!(r)
    assert next == earlier.generation + 1
    assert {:ok, _} = Keepalive.set(r.group_id, r.conversation_id, 30, actor: "usr_member")

    # The earlier run's 15-minute check answers only now: it ends there.
    SystemsClock.advance(16 * @min)

    assert {:stale, ^earlier} =
             Keepalive.settle(earlier, fn _w, _fun -> :error end, fn _spec, _owner ->
               SalixWeb.VMAuthorization.metered_refusal()
             end)

    assert %{generation: ^next, spec: %{"state" => "starting"} = spec} = workload(r)
    assert is_integer(spec["keepalive_until"])
  end

  test "a grant fails closed when the product cannot name the organization; the sandbox limit falls back to the Group's tenant",
       %{reservation: r} do
    a = running_shared!(r)
    {:ok, _} = SalixWeb.L4ES.put_sandbox_limit(a.tenant_id, 3)
    SystemsRuntime.put_env(:salix_web, :coding_test_quota_tenants, %{a.group_id => :raise})
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :coding_test_quota_tenants) end)

    assert capture_log(fn ->
             assert {:error, :quota_tenant_unavailable} =
                      Keepalive.set(a.group_id, a.conversation_id, 30)

             assert SalixWeb.L4ES.max_sandboxes(a.tenant_id, a.group_id) == 3
           end) =~ "quota tenant was not read"
  end

  test "a Task's lease is set and released only through its own Group, within the seats that hold it",
       %{reservation: r} do
    a = running_shared!(r)
    {:ok, other} = Salix.Control.Groups.create(%{"name" => "Other"}, a.tenant_id)
    assert {:error, :no_sandbox} = Keepalive.set(other["group_id"], a.conversation_id, 30)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    assert %{"limit" => 10} = Keepalive.limit(a.tenant_id)

    assert {:error, :no_sandbox} =
             Keepalive.release_task(a.tenant_id, other["group_id"], a.conversation_id)

    assert {:error, :not_found} =
             Keepalive.release_task("tnt_elsewhere", a.group_id, a.conversation_id)

    assert {:ok, %{"keepalive_until" => nil}} =
             Keepalive.release_task(a.tenant_id, a.group_id, a.conversation_id)

    assert %{"occupied" => 0} = Keepalive.usage(a.tenant_id)
  end

  test "a sandbox without a lease runs on whatever route its time takes", %{reservation: r} do
    billed!(r, "ba_sandbox")
    ledger!()
    running!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, UnlimitedBilling)
    assert alive_due!(r, 16 * @min).spec["state"] == "ready"
    assert_received {:authorized, %{entrypoint: "sandbox_keepalive", require_metered: false}}
  end

  test "a billed segment stays queued while no meter is configured, and is metered once one is",
       %{reservation: r} do
    billed!(r, "ba_sandbox")
    ready = running!(r)
    alive_due!(r, 16 * @min)
    assert [%{"from" => ^ready}] = workload(r).spec["pending_meters"]

    ledger!()
    SystemsClock.advance(31_000)
    CodingSandboxes.check_due()
    assert [{_, 900_000}] = metered_segments()
    assert workload(r).spec["pending_meters"] == nil
  end

  defmodule BillingRaises do
    @moduledoc "A fee control that raises."
    def authorize_vm(_attrs), do: raise("fee control crashed")
  end

  defp billed!(r, account) do
    {:ok, _} =
      Salix.Control.Groups.update(
        r.group_id,
        %{"billing_owner" => %{"billing_account_id" => account, "surface" => "comma"}},
        r.tenant_id
      )
  end

  defp metered_ms, do: metered_segments() |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  for {layout, lost} <- [{:shared, 0}, {:shared, 1}, {:isolated, 1}] do
    test "a refusal at minute 16 meters 16 minutes, #{layout}, #{lost} lost answer",
         %{reservation: r} do
      ledger!(0, unquote(lost))
      billed!(r, "ba_sandbox")

      target =
        case unquote(layout) do
          :shared ->
            running_shared!(r)

          :isolated ->
            running!(r)
            r
        end

      SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, Billing)
      assert alive_due!(target, 16 * @min).spec["state"] == "failed"
      assert_received {:l4es, "STOP", _, _, _}
      assert metered_ms() == 16 * @min
    end
  end

  test "a fee control that raises leaves the queued segment as written: an idle stop meters 16 minutes",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_sandbox")
    running!(r)
    SystemsRuntime.put_env(:salix_web, :vm_authorization_mod, BillingRaises)

    capture_log(fn -> idle_stop!(r, 16 * @min) end)
    assert metered_ms() == 16 * @min
  end

  test "a new billing account takes effect from the next check that moves the cursor",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_first")
    ready = running!(r)
    SystemsClock.advance(18 * @min)
    billed!(r, "ba_second")
    alive_due!(r, 2 * @min)
    alive_due!(r, 10 * @min)
    boundary = ready + 15 * @min

    assert_received {:metered,
                     %{
                       interval_start_ms: ^ready,
                       owner_snapshot: %{"billing_account_id" => "ba_first"}
                     }}

    assert_received {:metered,
                     %{
                       interval_start_ms: ^boundary,
                       owner_snapshot: %{"billing_account_id" => "ba_second"}
                     }}
  end

  test "a sandbox lost before its check queued a full segment is still metered on the 15-minute grid",
       %{reservation: r} do
    ledger!()
    ready = running!(r)
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "lost"})
    assert alive_due!(r, 16 * @min).spec["state"] == "lost"
    assert [{key_a, 900_000}, {key_b, 60_000}] = metered_segments()
    assert String.ends_with?(key_a, ":#{ready}:#{ready + 15 * @min}")
    assert String.ends_with?(key_b, ":#{ready + 15 * @min}:#{ready + 16 * @min}")
  end

  defmodule WorkerShutdownDuringMeter do
    @moduledoc "A meter call during which the checking process is shut down."
    def meter_vm_interval(_attrs), do: exit(:shutdown)
  end

  for interrupt <- [false, true] do
    test "a stopped sandbox delivers its queued metering after the meter recovers, interrupted=#{interrupt}",
         %{reservation: r} do
      ledger!(2)
      ready = running!(r)
      idle_stop!(r, 10 * @min)
      assert [%{"from" => ^ready}] = workload(r).spec["pending_meters"]
      assert [] = metered_segments()
      SystemsClock.advance(31_000)

      if unquote(interrupt) do
        SystemsRuntime.put_env(:salix_web, :vm_metering_mod, WorkerShutdownDuringMeter)
        assert catch_exit(CodingSandboxes.check_due()) == :shutdown
        assert is_binary(workload(r).spec["next_check_at"])
        SystemsRuntime.put_env(:salix_web, :vm_metering_mod, LedgerMetering)
      end

      for advance <- [0, 5 * @min, 24 * 60 * @min] do
        SystemsClock.advance(advance)
        CodingSandboxes.check_due()
      end

      assert [{_, 600_000}] = metered_segments()
      assert workload(r).spec["pending_meters"] == nil
    end
  end

  test "a Session that waits on one slot while another went idle a short while ago has waited that long" do
    status = %{
      state: :running,
      pending: 0,
      for_ms: 600_000,
      slots: [
        %{state: :waiting, pending: 0, for_ms: 3 * 3_600_000},
        %{state: :idle, pending: 0, for_ms: 600_000}
      ]
    }

    assert {:waiting, 600_000} = Keepalive.waiting(status)
  end

  test "a Workspace suspension meters the fenced run on the 15-minute grid, once",
       %{reservation: r} do
    ledger!()
    ready = running!(r)
    SystemsClock.advance(20 * @min)
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)

    assert [{key_a, 900_000}, {key_b, 300_000}] = metered_segments()
    assert String.ends_with?(key_a, ":#{ready}:#{ready + 15 * @min}")
    assert String.ends_with?(key_b, ":#{ready + 15 * @min}:#{ready + 20 * @min}")
    assert %{"state" => "stopped", "meter_cursor_ms" => nil} = workload(r).spec
    assert workload(r).spec["pending_meters"] == nil

    # Run again by its job: the run is not fenced or metered again.
    assert :ok = CodingSandboxes.suspend_group(r.tenant_id, r.group_id)
    assert [] = metered_segments()
  end

  test "a Workspace suspension releases the member sandbox's leases and meters its run",
       %{reservation: r} do
    ledger!()
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    SystemsClock.advance(16 * @min)
    assert :ok = CodingSandboxes.suspend_group(a.tenant_id, a.group_id)

    assert workload(a).spec["state"] == "stopped"
    assert workload(a).spec["keepalive_until"] == nil
    assert [{_, 900_000}, {_, 60_000}] = metered_segments()
  end

  test "a retirement keeps the fenced run's unmetered segments queued until the meter takes them",
       %{reservation: r} do
    ledger!(2)
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    SystemsClock.advance(16 * @min)
    assert :ok = CodingSandboxes.retire_group(a.tenant_id, a.group_id)

    retired = workload(a)
    assert %{"retired" => true, "state" => "ended"} = retired.spec
    assert retired.spec["keepalive_until"] == nil
    assert [%{"to" => _}, %{"to" => _}] = retired.spec["pending_meters"]
    assert is_binary(retired.spec["next_check_at"])
    assert [] = metered_segments()

    due!(a)
    assert workload(a).spec["pending_meters"] == nil
    assert [{_, 900_000}, {_, 60_000}] = metered_segments()
  end

  defp refuse_admission! do
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, Refused)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_web, :sandbox_admission) end)
  end

  defp machine_spec(a) do
    {:ok, w} = Store.get(workload(a).id)
    w.spec
  end

  defp machine_check_at(a), do: machine_spec(a)["next_check_at"]

  test "a stopped member sandbox of a Workspace that may run none is not checked again",
       %{reservation: r} do
    a = running_shared!(r)
    assert :ok = CodingSandboxes.suspend_group(a.tenant_id, a.group_id)
    refuse_admission!()

    assert due!(a).spec["state"] == "stopped"
    assert machine_check_at(a) == nil
  end

  test "a running member sandbox waits while its Workspace's admission reads no",
       %{reservation: r} do
    ledger!()
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)
    refuse_admission!()

    assert due!(a).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}
    assert is_integer(workload(a).spec["keepalive_until"])
    assert is_binary(machine_check_at(a))
    assert [] = metered_segments()
  end

  test "a lost member sandbox of a Workspace that may run none tells its Task once, then rests",
       %{reservation: r} do
    a = running_shared!(r)
    Answers.push({"GET", sandbox_path(a)}, 200, %{"state" => "lost"})
    due!(a)
    assert is_map(machine_spec(a)["lost_run"])
    refuse_admission!()

    # A notice not written keeps the check due; once written, it is not.
    Task.unreadable(:timeout)
    due!(a)
    assert is_binary(machine_check_at(a))
    Task.readable()

    SystemsClock.advance(@min + 1_000)
    due!(a)
    assert Enum.any?(Task.messages(), &String.contains?(&1["content"], "stopped unexpectedly"))
    assert machine_check_at(a) == nil
  end

  test "a resumption that fences an older epoch's run releases its leases, and only then",
       %{reservation: r} do
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)

    # Its suspension never came here: L4ES ended the run in a next epoch.
    assert :ok = CodingSandboxes.resume_group(a.tenant_id, a.group_id, binding_version: 5)
    assert workload(a).spec["state"] == "stopped"
    assert workload(a).spec["keepalive_until"] == nil

    # A new run at the new epoch holds a new lease, which running the
    # resumption again keeps.
    reply!(a)
    assert :ok = CodingSandboxes.wake(a.group_id, a.device_id, a.conversation_id)
    due!(a)
    due!(a)
    connect!(a)
    assert due!(a).spec["state"] == "ready"
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)

    assert :ok = CodingSandboxes.resume_group(a.tenant_id, a.group_id, binding_version: 5)
    assert workload(a).spec["state"] == "ready"
    assert is_integer(workload(a).spec["keepalive_until"])
    settle()
  end

  defmodule AdmittedOnce do
    @moduledoc "An admission read that answers yes once, then no, as a Group read that timed out."
    def admitted?(_tenant, _group) do
      n = SystemsRuntime.get_env(:salix_web, :coding_test_admissions, 0)
      SystemsRuntime.put_env(:salix_web, :coding_test_admissions, n + 1)
      n == 0
    end
  end

  test "a segment's fee control does not read admission again: a failed second read keeps the run and its lease",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_sandbox")
    a = running_shared!(r)
    assert {:ok, _} = Keepalive.set(a.group_id, a.conversation_id, 30)

    SystemsRuntime.put_env(:salix_web, :coding_test_admissions, 0)
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, AdmittedOnce)

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_web, :sandbox_admission)
      SystemsRuntime.delete_env(:salix_web, :coding_test_admissions)
    end)

    assert alive_due!(a, 16 * @min).spec["state"] == "ready"
    refute_received {:l4es, "STOP", _, _, _}
    assert is_integer(workload(a).spec["keepalive_until"])
    assert [{_, 900_000}] = metered_segments()
  end

  test "a segment cut while the Group cannot be read is queued without an owner and charged to the right one later",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_sandbox")
    ready = running!(r)
    SalixStore.S3.Fake.blackhole({:fail, 503, :get, SalixStore.Keys.ctl_group(r.group_id)})
    on_exit(&SalixStore.S3.Fake.clear_blackhole/0)

    # The first segment keeps the owner read at ready; nothing else is decided.
    assert alive_due!(r, 16 * @min).spec["state"] == "ready"

    assert_received {:metered,
                     %{
                       interval_start_ms: ^ready,
                       owner_snapshot: %{"billing_account_id" => "ba_sandbox"}
                     }}

    assert workload(r).spec["meter_owner"] == nil
    assert workload(r).spec["auth_checked_at"] == ready

    # The next one is queued with no owner, and stays queued while unread.
    assert alive_due!(r, 15 * @min).spec["state"] == "ready"
    second = ready + 15 * @min
    assert [%{"from" => ^second, "owner" => nil}] = workload(r).spec["pending_meters"]
    assert [] = metered_segments()

    SalixStore.S3.Fake.clear_blackhole()
    alive_due!(r, @min)
    second_end = ready + 30 * @min

    assert_received {:metered,
                     %{
                       interval_start_ms: ^second,
                       interval_end_ms: ^second_end,
                       owner_snapshot: %{"billing_account_id" => "ba_sandbox"}
                     }}

    assert [] = metered_segments()
    w = workload(r)
    assert w.spec["pending_meters"] == nil

    assert %{"from" => ^second_end, "owner" => %{"billing_account_id" => "ba_sandbox"}} =
             w.spec["meter_owner"]

    assert w.spec["auth_checked_at"] > ready
  end

  test "a segment whose owner was read after an outage is charged to that account, also when the Group changes before its retry",
       %{reservation: r} do
    ledger!()
    billed!(r, "ba_first")
    ready = running!(r)
    SalixStore.S3.Fake.blackhole({:fail, 503, :get, SalixStore.Keys.ctl_group(r.group_id)})
    on_exit(&SalixStore.S3.Fake.clear_blackhole/0)

    alive_due!(r, 16 * @min)
    alive_due!(r, 15 * @min)
    second = ready + 15 * @min
    assert [%{"from" => ^second, "owner" => nil}] = workload(r).spec["pending_meters"]

    # Read again, the owner is written into the queue before the meter is
    # asked; the ledger keeps the charge but its answer is lost.
    SalixStore.S3.Fake.clear_blackhole()
    SystemsRuntime.put_env(:salix_web, :coding_test_meter_lost_acks, 1)
    alive_due!(r, @min)

    assert [%{"from" => ^second, "owner" => %{"billing_account_id" => "ba_first"}}] =
             workload(r).spec["pending_meters"]

    billed!(r, "ba_second")
    alive_due!(r, @min)
    assert workload(r).spec["pending_meters"] == nil

    assert_received {:metered,
                     %{
                       interval_start_ms: ^second,
                       duration_seconds: 900,
                       owner_snapshot: %{"billing_account_id" => "ba_first"}
                     }}

    refute_received {:metered, %{interval_start_ms: ^second}}
  end

  test "running sandbox going @gone sanitizes failure and L4ES last_stop_diagnostics array without leaking unknown text",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "failure" => "internal host alpha crashed",
      "last_stop_diagnostics" => ["kernel OOM", "secret node trace"]
    })

    w = due!(r)
    assert w.spec["state"] == "lost"
    assert w.spec["reason"] =~ "kernel OOM"
    refute w.spec["reason"] =~ "internal host alpha crashed"
    refute w.spec["reason"] =~ "secret node trace"

    # Lost notice is written on the next check with the sanitized reason.
    due!(r)

    assert [notice] =
             Enum.filter(
               Task.messages(),
               &String.contains?(&1["content"], "stopped unexpectedly")
             )

    assert notice["content"] =~ "kernel OOM"
    refute notice["content"] =~ "internal host alpha crashed"
    refute notice["content"] =~ "secret node trace"
  end

  test "running sandbox going @gone maps exact L4ES failure values and never substring-matches 'no room left' as OOM",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "failed",
      "failure" => "no room left",
      "last_stop_diagnostics" => []
    })

    w = due!(r)
    assert w.spec["state"] == "lost"
    assert w.spec["reason"] == "the sandbox ended outside Comma (failed)"
    refute w.spec["reason"] =~ "OOM"
    refute w.spec["reason"] =~ "no room left"
    due!(r)

    # Wake Gen 2 and verify exact L4ES fixed failure values map cleanly.
    reply!(r)
    assert :ok = CodingSandboxes.wake(r.group_id, workload(r).spec["device_id"])
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "lost",
      "failure" => "node dead",
      "last_stop_diagnostics" => []
    })

    w2 = due!(r)
    assert w2.spec["state"] == "lost"
    assert w2.spec["reason"] == "the sandbox ended outside Comma (lost: host node unavailable)"
  end

  test "running sandbox entering transitional stopping state ignores stale last_stop_diagnostics",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "stopping",
      "last_stop_diagnostics" => ["kernel OOM"]
    })

    w = due!(r)
    assert w.spec["state"] == "lost"
    assert w.spec["reason"] == "the sandbox ended outside Comma (stopping)"
    refute w.spec["reason"] =~ "kernel OOM"

    due!(r)

    assert [notice] =
             Enum.filter(
               Task.messages(),
               &String.contains?(&1["content"], "stopped unexpectedly")
             )

    assert notice["content"] =~ "the sandbox ended outside Comma (stopping)"
    refute notice["content"] =~ "kernel OOM"
  end

  test "heartbeat timeout reason includes 5-minute silence, mem_mib RAM spec, and OOM cause", %{
    reservation: r
  } do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)
    run = workload(r).spec["connector_run_id"]
    {:ok, _} = Registry.heartbeat(run)
    {:ok, _device} = Registry.mark_disconnected(run)

    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "running", "mem_mib" => 4096})

    capture_log(fn ->
      refute ready_after?(r, 301_000)
    end)

    assert [%{"content" => content}] = Task.messages()
    assert content =~ "its station stopped answering and did not come back"
    assert content =~ "5 minutes without a heartbeat"
    assert content =~ "4 GiB RAM"
    assert content =~ "OOM"
  end

  test "cross-generation restart after failed/lost emits one [Sandbox Recovery] notice with real L4ES array, mem_mib, and data_reused/data_reset",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    # Gen 1 dies as lost.
    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "failed", "failure" => "oom_killed"})
    assert due!(r).spec["state"] == "lost"
    due!(r)

    # User replies -> wakes Gen 2.
    reply!(r)
    assert :ok = CodingSandboxes.wake(r.group_id, workload(r).spec["device_id"])

    # L4ES POST during restart returns data_status="retained" with no data_reused/data_reset yet.
    Answers.push({"POST", workspace_path(r) <> "/sandboxes"}, 201, %{
      "name" => "sbx-gen2",
      "state" => "starting",
      "mem_mib" => 4096,
      "data_status" => "retained",
      "last_stop_diagnostics" => ["kernel OOM"]
    })

    due!(r)

    # At ready (connected/1), L4ES GET returns the real disk facts: data_reused=false, data_reset=true.
    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "running",
      "mem_mib" => 4096,
      "data_status" => "retained",
      "data_reused" => false,
      "data_reset" => true,
      "last_stop_diagnostics" => ["kernel OOM", "systemd unit failure", "secret-node-7"]
    })

    connect!(r)

    recovery_notices =
      Enum.filter(Task.messages(), &String.contains?(&1["content"], "[Sandbox Recovery]"))

    assert [notice] = recovery_notices
    assert notice["content"] =~ "lost: kernel OOM, systemd unit failure"
    assert notice["content"] =~ "4 GiB RAM"
    assert notice["content"] =~ "Disk: fresh"
    refute notice["content"] =~ "Disk: reused"
    refute notice["content"] =~ "secret-node-7"

    # Reconnecting in the same generation does not emit a duplicate notice.
    connect!(r)

    assert length(
             Enum.filter(Task.messages(), &String.contains?(&1["content"], "[Sandbox Recovery]"))
           ) == 1
  end

  test "cross-generation restart retries [Sandbox Recovery] notice after transient L4ES GET failure",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "lost"})
    assert due!(r).spec["state"] == "lost"
    due!(r)

    reply!(r)
    assert :ok = CodingSandboxes.wake(r.group_id, workload(r).spec["device_id"])
    due!(r)

    # Simulate transient L4ES GET failure during connected/1.
    Answers.push({"GET", sandbox_path(r)}, 503, %{"error" => "unavailable"})
    connect!(r)
    assert workload(r).spec["prev_end_state"] == "lost"
    refute Enum.any?(Task.messages(), &String.contains?(&1["content"], "[Sandbox Recovery]"))

    # Next ready check succeeds and delivers [Sandbox Recovery].
    Answers.push({"GET", sandbox_path(r)}, 200, %{
      "state" => "running",
      "mem_mib" => 4096,
      "data_reused" => true,
      "last_stop_diagnostics" => ["kernel panic"]
    })

    due!(r)

    assert [notice] =
             Enum.filter(Task.messages(), &String.contains?(&1["content"], "[Sandbox Recovery]"))

    assert notice["content"] =~ "lost: kernel panic"
    assert notice["content"] =~ "4 GiB RAM"
    assert notice["content"] =~ "Disk: reused"
    assert workload(r).spec["prev_end_state"] == nil
  end

  test "cross-generation restart with legacy L4ES (no last_stop_diagnostics) emits no [Sandbox Recovery] notice",
       %{reservation: r} do
    :ok = CodingSandboxes.reserve(r)
    due!(r)
    connect!(r)

    Answers.push({"GET", sandbox_path(r)}, 200, %{"state" => "lost"})
    assert due!(r).spec["state"] == "lost"
    due!(r)

    reply!(r)
    assert :ok = CodingSandboxes.wake(r.group_id, workload(r).spec["device_id"])
    due!(r)
    connect!(r)

    refute Enum.any?(Task.messages(), &String.contains?(&1["content"], "[Sandbox Recovery]"))
  end
end
