defmodule CommaCoreTest do
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle, scope: ["Elixir.Comma"]
  import Ecto.Query, only: [from: 2]
  alias Comma.Repo

  defmodule ObservedS3 do
    @behaviour SalixStore.S3
    @observer_key {__MODULE__, :observer}

    def observe_puts(pid), do: SystemsRuntime.PersistentTerm.put(@observer_key, pid)
    def stop_observing, do: SystemsRuntime.PersistentTerm.erase(@observer_key)

    @impl true
    def put(key, body, opts) do
      if pid = SystemsRuntime.PersistentTerm.get(@observer_key, nil),
        do: SystemsRuntime.Proc.send(pid, {:s3_put, key, opts})

      SalixStore.S3.Fake.put(key, body, opts)
    end

    @impl true
    defdelegate put_stream(key, stream, opts), to: SalixStore.S3.Fake

    @impl true
    defdelegate multipart_create(key, opts), to: SalixStore.S3.Fake

    @impl true
    defdelegate multipart_upload_part(key, upload_id, part_number, body),
      to: SalixStore.S3.Fake

    @impl true
    defdelegate multipart_complete(key, upload_id, parts), to: SalixStore.S3.Fake

    @impl true
    defdelegate multipart_abort(key, upload_id), to: SalixStore.S3.Fake

    @impl true
    defdelegate get(key, opts), to: SalixStore.S3.Fake

    @impl true
    defdelegate stream(key, opts), to: SalixStore.S3.Fake

    @impl true
    defdelegate head(key), to: SalixStore.S3.Fake

    @impl true
    defdelegate delete(key, opts), to: SalixStore.S3.Fake

    @impl true
    defdelegate list(prefix, opts), to: SalixStore.S3.Fake
  end

  defmodule RuntimeFake do
    @behaviour Comma.Salix.Client
    @table __MODULE__

    def reset! do
      ensure_table!()
      :ets.delete_all_objects(@table)
      put(:test_pid, SystemsRuntime.Proc.self())
      :ok
    end

    def set_router_reconciliation_result(result),
      do: put(:router_reconciliation_result, result)

    @impl true
    def provision_workspace_scope(workspace) do
      notify({:provision_workspace_scope, workspace["id"]})
      :ok
    end

    @impl true
    def resolve_workspace_scope(workspace) do
      group_id = workspace["default_group_id"]
      key = {:router_conversation_id, group_id}

      # Concurrent callers race to allocate the Group's router conversation id
      # (the "concurrent assistant ensure" test fans out twelve at once). The
      # first insert wins; everyone else reads the id it stored.
      conversation_id =
        get(key) ||
          case put_new(key, SalixStore.Ids.new_conversation_id()) do
            {:ok, allocated} -> allocated
            :exists -> get(key)
          end

      {:ok, Map.put(workspace, "router_conversation_id", conversation_id)}
    end

    @impl true
    def ensure_group_router_conversation(workspace) do
      conversation_id = workspace["router_conversation_id"]
      now = SystemsClock.system_time(:second)

      conversation = %{
        "conversation_id" => conversation_id,
        "group_id" => workspace["default_group_id"],
        "kind" => "user_chat",
        "title" => "Comma",
        "status" => "active",
        "message_count" => 0,
        "created_at" => now,
        "updated_at" => now
      }

      # The conversation record is the atomic "already created" marker, so a
      # check-then-insert cannot let two concurrent callers both create. Only
      # the winner seeds messages and participants; `messages/1` and
      # `participants/1` default to `[]` for a reader that arrives in between.
      case put_new({:conversation, conversation_id}, conversation) do
        {:ok, _conversation} ->
          put({:messages, conversation_id}, [])

          put({:participants, conversation_id}, [
            %{"actor_type" => "user", "user_id" => "current", "state" => "active"},
            %{
              "actor_type" => "agent",
              "agent_id" => workspace["router_agent_id"],
              "state" => "active"
            }
          ])

          update_counter(:create_count)

        :exists ->
          :ok
      end

      case get(:router_reconciliation_result, {:ok, %{"state" => "active"}}) do
        {:ok, _router} -> get_group_conversation(workspace, conversation_id)
        {:error, _reason} = error -> error
      end
    end

    @impl true
    def ensure_group_router_conversation(workspace, opts) do
      with {:ok, conversation} <- ensure_group_router_conversation(workspace),
           {:ok, %{"messages" => messages}} <-
             get_group_conversation_with_messages(workspace, conversation["conversation_id"],
               tail: opts |> Keyword.get(:message_limit, 1_000) |> max(1) |> min(1_000)
             ) do
        {:ok, Map.put(conversation, "messages", messages)}
      end
    end

    @impl true
    def append_group_router_conversation_message(workspace, attrs) do
      notify({:router_message_attrs, workspace["id"], attrs})

      with {:ok, conversation} <- ensure_group_router_conversation(workspace) do
        append_group_conversation_message(
          workspace,
          conversation["conversation_id"],
          attrs
        )
      end
    end

    def set_update_workspace_vm_result(workspace_id, result),
      do: put({:update_workspace_vm_result, workspace_id}, result)

    @impl true
    def update_workspace_vm(workspace, vm) do
      notify({:update_workspace_vm, workspace["id"], vm})
      get({:update_workspace_vm_result, workspace["id"]}, :ok)
    end

    @impl true
    def create_group_conversation(workspace, attrs) do
      request_key = {:create_request, workspace["default_group_id"], attrs["client_request_id"]}

      conversation_id =
        get(request_key) ||
          SalixStore.Ids.new_conversation_id()
          |> tap(&put(request_key, &1))

      unless get({:conversation, conversation_id}) do
        now = SystemsClock.system_time(:second)
        malformed_router_participant? = take_malformed_create?()

        put({:conversation, conversation_id}, %{
          "conversation_id" => conversation_id,
          "group_id" => workspace["default_group_id"],
          "kind" => attrs["kind"] || "user_chat",
          "title" => attrs["title"] || "Conversation",
          "status" => attrs["status"] || "active",
          "message_count" => 0,
          "created_at" => now,
          "updated_at" => now
        })

        put({:messages, conversation_id}, [])

        participants = [
          %{
            "actor_type" => "user",
            "user_id" => attrs["user_id"],
            "state" => "active"
          }
        ]

        participants =
          if malformed_router_participant? do
            participants
          else
            participants ++
              [
                %{
                  "actor_type" => "agent",
                  "agent_id" => workspace["router_agent_id"],
                  "state" => "active"
                }
              ]
          end

        put({:participants, conversation_id}, participants)
      end

      update_counter(:create_count)
      notify({:create_group_conversation, workspace["default_group_id"], attrs})
      {:ok, %{"conversation_id" => conversation_id}}
    end

    @impl true
    def list_group_conversations(workspace, opts) do
      kind = Keyword.get(opts, :kind)

      conversations =
        all()
        |> Enum.flat_map(fn
          {{:conversation, _id}, conversation} -> [conversation]
          _ -> []
        end)
        |> Enum.filter(&(&1["group_id"] == workspace["default_group_id"]))
        |> Enum.filter(&(is_nil(kind) or &1["kind"] == kind))
        |> Enum.reject(&get({:hidden_from_list, &1["conversation_id"]}, false))

      {:ok, %{"data" => conversations, "next_cursor" => nil, "has_more" => false}}
    end

    @impl true
    def get_group_conversation(workspace, conversation_id) do
      update_counter({:get_count, conversation_id})
      expected_group_id = workspace["default_group_id"]

      case take_failure(conversation_id) do
        nil ->
          case get({:conversation, conversation_id}) do
            %{"group_id" => ^expected_group_id} = conversation ->
              {:ok, conversation}

            _ ->
              {:error, :not_found}
          end

        reason ->
          {:error, reason}
      end
    end

    @impl true
    def list_group_conversation_pins(workspace) do
      pins =
        get({:pins, workspace["default_group_id"]}, [])
        |> Enum.sort_by(&{&1["pinned_at"], &1["conversation_id"]}, :desc)

      {:ok, %{"data" => pins, "has_more" => false}}
    end

    @impl true
    def pin_group_conversation(workspace, conversation_id) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        pin = %{
          "conversation_id" => conversation_id,
          "pinned_at" => SystemsClock.system_time(:millisecond)
        }

        pins =
          get({:pins, workspace["default_group_id"]}, [])
          |> Enum.reject(&(&1["conversation_id"] == conversation_id))

        put({:pins, workspace["default_group_id"]}, [pin | pins])
        {:ok, pin}
      end
    end

    @impl true
    def unpin_group_conversation(workspace, conversation_id) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        pins =
          get({:pins, workspace["default_group_id"]}, [])
          |> Enum.reject(&(&1["conversation_id"] == conversation_id))

        put({:pins, workspace["default_group_id"]}, pins)
        :ok
      end
    end

    @impl true
    def update_group_conversation(workspace, conversation_id, attrs) do
      with {:ok, conversation} <- get_group_conversation(workspace, conversation_id) do
        updated =
          conversation
          |> Map.merge(attrs)
          |> Map.put("updated_at", SystemsClock.system_time(:second))

        put({:conversation, conversation_id}, updated)
        {:ok, updated}
      end
    end

    @impl true
    def get_group_conversation_with_messages(workspace, conversation_id, opts) do
      with {:ok, conversation} <- get_group_conversation(workspace, conversation_id) do
        all_messages = get({:messages, conversation_id}, [])

        window_messages =
          case Keyword.get(opts, :tail) do
            tail when is_integer(tail) and tail > 0 -> Enum.take(all_messages, -tail)
            _ -> Enum.take(all_messages, Keyword.get(opts, :limit, 200))
          end

        messages =
          case Keyword.get(opts, :after_seq) do
            after_seq when is_integer(after_seq) ->
              Enum.filter(window_messages, &(is_integer(&1["seq"]) and &1["seq"] > after_seq))

            _ ->
              window_messages
          end

        final_id =
          window_messages
          |> Enum.reverse()
          |> Enum.find_value(fn
            %{"actor_type" => actor_type, "message_id" => id}
            when actor_type in ["agent", "system"] and is_binary(id) ->
              id

            _ ->
              nil
          end)

        put({:last_snapshot_opts, conversation_id}, opts)

        {:ok,
         %{
           "conversation" => conversation,
           "messages" => messages,
           "final_message_id" => final_id
         }}
      end
    end

    @impl true
    def list_group_conversation_message_page(workspace, conversation_id, opts) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        all_messages = get({:messages, conversation_id}, [])
        limit = Keyword.get(opts, :limit, 100)
        before_seq = Keyword.get(opts, :before)
        around_seq = Keyword.get(opts, :around)

        page =
          cond do
            is_integer(before_seq) ->
              all_messages
              |> Enum.filter(&(is_integer(&1["seq"]) and &1["seq"] < before_seq))
              |> Enum.take(-limit)

            is_integer(around_seq) ->
              half = div(limit - 1, 2)

              all_messages
              |> Enum.filter(
                &(is_integer(&1["seq"]) and &1["seq"] >= around_seq - half and
                    &1["seq"] <= around_seq + half)
              )
              |> Enum.take(limit)

            true ->
              Enum.take(all_messages, -limit)
          end

        head_seq = List.first(all_messages) && List.first(all_messages)["seq"]
        tail_seq = List.last(all_messages) && List.last(all_messages)["seq"]
        first_seq = List.first(page) && List.first(page)["seq"]
        last_seq = List.last(page) && List.last(page)["seq"]

        existing_calls = get({:message_page_opts, conversation_id}, [])
        put({:message_page_opts, conversation_id}, existing_calls ++ [opts])

        {:ok,
         %{
           "messages" => page,
           "covered" =>
             if(is_integer(first_seq) and is_integer(last_seq),
               do: %{"first_seq" => first_seq, "last_seq" => last_seq},
               else: nil
             ),
           "has_older" => is_integer(first_seq) and is_integer(head_seq) and first_seq > head_seq,
           "has_newer" => is_integer(last_seq) and is_integer(tail_seq) and last_seq < tail_seq,
           "bounds" =>
             if(is_integer(head_seq) and is_integer(tail_seq),
               do: %{"head_seq" => head_seq, "tail_seq" => tail_seq},
               else: nil
             )
         }}
      end
    end

    @impl true
    def subscribe_group_conversation(workspace, conversation_id, subscriber) do
      with {:ok, conversation} <- get_group_conversation(workspace, conversation_id) do
        subscribers = get({:subscribers, conversation_id}, MapSet.new())
        put({:subscribers, conversation_id}, MapSet.put(subscribers, subscriber))

        {:ok,
         %{
           "owner_pid" =>
             SystemsRuntime.Proc.whereis(Comma.AssistantChats) || SystemsRuntime.Proc.self(),
           "tail_seq" => conversation["message_count"] || 0
         }}
      end
    end

    @impl true
    def ensure_group_conversation_user_participant(workspace, conversation_id, user_id) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        participants = get({:participants, conversation_id}, [])

        participant = %{
          "actor_type" => "user",
          "user_id" => user_id,
          "state" => "active"
        }

        unless Enum.any?(participants, &(&1["actor_type"] == "user" and &1["user_id"] == user_id)) do
          put({:participants, conversation_id}, participants ++ [participant])
        end

        {:ok, participant}
      end
    end

    @impl true
    def reconcile_group_conversation_router_participant(_workspace, conversation_id) do
      update_counter({:router_reconciliation_count, conversation_id})
      get(:router_reconciliation_result, {:ok, %{"state" => "active"}})
    end

    @impl true
    def list_group_conversation_participants(workspace, conversation_id, opts) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        participants = get({:participants, conversation_id}, [])
        limit = Keyword.get(opts, :limit, 50)
        offset = decode_participant_cursor(Keyword.get(opts, :cursor))
        page_participants = Enum.slice(participants, offset, limit)
        next_offset = offset + length(page_participants)
        has_more = next_offset < length(participants)

        update_counter({:participant_list_count, conversation_id})

        page = %{
          "conversation_id" => conversation_id,
          "participants" => page_participants,
          "has_more" => has_more
        }

        page =
          if has_more,
            do: Map.put(page, "next_cursor", encode_participant_cursor(next_offset)),
            else: page

        {:ok, page}
      end
    end

    @impl true
    def get_group_conversation_messages(_workspace, conversation_id),
      do: {:ok, get({:messages, conversation_id}, [])}

    @impl true
    def get_group_conversation_message(_workspace, conversation_id, message_id) do
      case Enum.find(get({:messages, conversation_id}, []), &(&1["message_id"] == message_id)) do
        nil -> {:error, :not_found}
        message -> {:ok, message}
      end
    end

    @impl true
    def append_group_conversation_message(workspace, conversation_id, attrs) do
      with {:ok, _conversation} <- get_group_conversation(workspace, conversation_id) do
        request_id = attrs["client_request_id"]
        messages = get({:messages, conversation_id}, [])

        message =
          Enum.find(messages, &(&1["client_request_id"] == request_id)) ||
            attrs
            |> Map.put("message_id", SalixStore.Ids.new_message_id())
            |> Map.put_new("kind", "message")
            |> Map.put_new("actor_type", "user")
            |> Map.put_new("created_at", SystemsClock.system_time(:second))

        inserted? = message not in messages
        messages = if(inserted?, do: messages ++ [message], else: messages)
        put({:messages, conversation_id}, messages)
        update_conversation_meta(conversation_id, length(messages))

        notify(
          {:append_group_conversation_message, workspace["default_group_id"], conversation_id,
           attrs}
        )

        notify_subscribers(conversation_id, message["message_id"], length(messages))

        if reason = get({:fail_after_append, conversation_id}) do
          put({:fail_after_append, conversation_id}, nil)
          fail_get(conversation_id, reason)
        end

        {:ok,
         %{
           "conversation_id" => conversation_id,
           "message_id" => message["message_id"],
           "inserted" => inserted?
         }}
      end
    end

    @impl true
    def reserve_group_conversation_message(_workspace, conversation_id, attrs) do
      request_id = attrs["client_request_id"]
      key = {:reserved_message, conversation_id, request_id}
      message_id = get(key) || SalixStore.Ids.new_message_id() |> tap(&put(key, &1))
      {:ok, %{"conversation_id" => conversation_id, "message_id" => message_id}}
    end

    @impl true
    def accept_task_review(_workspace, conversation_id, review_version) do
      notify({:accept_task_review, conversation_id, review_version})

      case get({:conversation, conversation_id}) do
        %{
          "kind" => "agent_task",
          "status" => "ready_for_review",
          "updated_at" => ^review_version
        } = conversation ->
          accepted =
            conversation
            |> Map.put("status", "completed")
            |> Map.put("updated_at", review_version + 1)

          put({:conversation, conversation_id}, accepted)
          {:ok, accepted}

        nil ->
          {:error, :not_found}

        _conversation ->
          {:error, :conflict}
      end
    end

    @impl true
    def switch_task_run(_workspace, conversation_id, run, user_id) do
      notify({:switch_task_run, conversation_id, run, user_id})

      case {get({:conversation, conversation_id}), run["runs_on"]} do
        {%{"kind" => "agent_task"}, %{"kind" => "station", "device_id" => "dev-offline"}} ->
          {:error, {:task_run_refused, :device_offline, "that station is not connected now"}}

        {%{"kind" => "agent_task"} = conversation, runs_on} ->
          put({:conversation, conversation_id}, Map.put(conversation, "runs_on", runs_on))
          {:ok, conversation}

        _other ->
          {:error, :not_found}
      end
    end

    @impl true
    def set_task_status(_workspace, conversation_id, status, version, user_id) do
      notify({:set_task_status, conversation_id, status, version, user_id})

      case get({:conversation, conversation_id}) do
        %{"kind" => "agent_task", "updated_at" => ^version} = conversation ->
          ended =
            conversation
            |> Map.put("status", status)
            |> Map.put("updated_at", version + 1)

          put({:conversation, conversation_id}, ended)
          {:ok, ended}

        nil ->
          {:error, :not_found}

        _conversation ->
          {:error, {:conflict, "Task changed; refresh and try again"}}
      end
    end

    @impl true
    def conversation_activity_context(_workspace, conversation_id) do
      {:ok,
       %{
         conversation_id: conversation_id,
         participant_id: SalixStore.Ids.new_participant_id()
       }}
    end

    @impl true
    def suggestion_target(_workspace, conversation_id, _opts) do
      case get({:suggestion_target, conversation_id}) do
        nil ->
          all = get({:messages, conversation_id}, [])
          window = Enum.take(all, -50)

          case List.last(window) do
            %{"message_id" => id} = last ->
              first_seq = window |> List.first() |> Map.get("seq")
              has_older = length(all) > length(window)

              {:ok,
               %{
                 status: :ready,
                 target_message_id: id,
                 target_seq: last["seq"],
                 messages: window,
                 first_seq: first_seq,
                 has_older: has_older
               }}

            _other ->
              {:ok,
               %{
                 status: :ready,
                 target_message_id: nil,
                 target_seq: nil,
                 messages: [],
                 first_seq: nil,
                 has_older: false
               }}
          end

        result ->
          result
      end
    end

    def put_suggestion_target(conversation_id, result),
      do: put({:suggestion_target, conversation_id}, result)

    @impl true
    def list_agent_skills(_workspace), do: {:ok, %{"skills" => []}}

    @impl true
    def write_agent_file(_workspace, path, _body), do: {:ok, %{"path" => path}}

    @impl true
    def read_agent_file(_workspace, _path, _max_bytes), do: {:error, :not_found}

    @impl true
    def read_agent_blob(_workspace, _agent_id, _ref, _max_bytes),
      do: {:error, :not_found}

    # The Loop rows of the Group's Tasks, as `put_task_loops/2` set them.
    @impl true
    def task_loops(workspace, conversation_ids) when length(conversation_ids) <= 50 do
      notify({:task_loops, conversation_ids})
      {:ok, Map.take(get({:task_loops, workspace["default_group_id"]}, %{}), conversation_ids)}
    end

    def put_task_loops(workspace, loops),
      do: put({:task_loops, workspace["default_group_id"]}, loops)

    # The pull requests of the Group's coding Tasks, as `put_task_pull_requests/2` set them; `:raise` fails the read.
    @impl true
    def task_pull_requests(workspace, conversation_ids) when length(conversation_ids) <= 50 do
      case get({:task_pull_requests, workspace["default_group_id"]}, %{}) do
        :raise -> raise "connection not available"
        pull_requests -> {:ok, Map.take(pull_requests, conversation_ids)}
      end
    end

    def put_task_pull_requests(workspace, pull_requests),
      do: put({:task_pull_requests, workspace["default_group_id"]}, pull_requests)

    @impl true
    def get_group_conversation_origin_thread_previews(
          workspace,
          conversation_id,
          parent_message_ids
        )
        when is_list(parent_message_ids) do
      calls = get(:origin_thread_preview_calls, [])

      put(:origin_thread_preview_calls, [
        {workspace["default_group_id"], conversation_id, parent_message_ids} | calls
      ])

      previews =
        get({:origin_thread_previews, workspace["default_group_id"], conversation_id}, %{})

      {:ok, Map.take(previews, parent_message_ids)}
    end

    def put_origin_thread_previews(workspace, conversation_id, previews),
      do: put({:origin_thread_previews, workspace["default_group_id"], conversation_id}, previews)

    def origin_thread_preview_calls, do: Enum.reverse(get(:origin_thread_preview_calls, []))

    def clear_origin_thread_preview_calls, do: put(:origin_thread_preview_calls, [])

    def put_conversation(workspace, attrs \\ %{}) do
      conversation_id = attrs["conversation_id"] || SalixStore.Ids.new_conversation_id()
      now = SystemsClock.system_time(:second)

      conversation =
        attrs
        |> Map.put("conversation_id", conversation_id)
        |> Map.put("group_id", workspace["default_group_id"])
        |> Map.put_new("kind", "agent_task")
        |> Map.put_new("title", "Task")
        |> Map.put_new("status", "running")
        |> Map.put_new("message_count", 0)
        |> Map.put_new("created_at", now)
        |> Map.put_new("updated_at", now)

      put({:conversation, conversation_id}, conversation)
      put({:messages, conversation_id}, [])
      put({:participants, conversation_id}, [])
      conversation
    end

    def put_message(conversation_id, attrs) do
      message =
        attrs
        |> Map.put_new("message_id", SalixStore.Ids.new_message_id())
        |> Map.put_new("kind", "message")
        |> Map.put_new("created_at", SystemsClock.system_time(:second))

      messages = get({:messages, conversation_id}, []) ++ [message]
      put({:messages, conversation_id}, messages)
      update_conversation_meta(conversation_id, length(messages))
      message
    end

    def put_messages(conversation_id, attrs_list) when is_list(attrs_list) do
      messages =
        Enum.map(attrs_list, fn attrs ->
          attrs
          |> Map.put_new("message_id", SalixStore.Ids.new_message_id())
          |> Map.put_new("kind", "message")
          |> Map.put_new("created_at", SystemsClock.system_time(:second))
        end)

      put({:messages, conversation_id}, messages)
      update_conversation_meta(conversation_id, length(messages))
      messages
    end

    def append_agent_message(conversation_id, content) do
      put_message(conversation_id, %{
        "actor_type" => "agent",
        "agent_id" => "fake-agent",
        "content" => [%{"type" => "text", "text" => content}]
      })
    end

    def update_conversation(conversation_id, attrs) do
      conversation = get({:conversation, conversation_id}) |> Map.merge(attrs)
      put({:conversation, conversation_id}, conversation)
      conversation
    end

    def fail_get(conversation_id, reason, attempts \\ 1),
      do: put({:failure, conversation_id}, {reason, attempts})

    def fail_after_append(conversation_id, reason),
      do: put({:fail_after_append, conversation_id}, reason)

    def hide_from_list(conversation_id), do: put({:hidden_from_list, conversation_id}, true)

    def set_now(timestamp) when is_integer(timestamp), do: put(:now, timestamp)
    def advance_now(seconds) when is_integer(seconds), do: set_now(now() + seconds)
    def now, do: get(:now, SystemsClock.system_time(:second))

    def delete_conversation(conversation_id) do
      :ets.delete(@table, {:conversation, conversation_id})
      :ets.delete(@table, {:messages, conversation_id})
      :ets.delete(@table, {:participants, conversation_id})
      :ok
    end

    def replace_participants(conversation_id, participants),
      do: put({:participants, conversation_id}, participants)

    def make_next_creates_malformed(count \\ 1) when is_integer(count) and count > 0,
      do: put(:malformed_create_count, count)

    def get_call_count(conversation_id), do: get({:get_count, conversation_id}, 0)
    def create_count, do: get(:create_count, 0)
    def participants(conversation_id), do: get({:participants, conversation_id}, [])
    def messages(conversation_id), do: get({:messages, conversation_id}, [])
    def last_snapshot_opts(conversation_id), do: get({:last_snapshot_opts, conversation_id})
    def message_page_opts(conversation_id), do: get({:message_page_opts, conversation_id}, [])

    def put_task_run(conversation_id, run), do: put({:task_run, conversation_id}, run)

    @impl true
    def task_run(_workspace, conversation_id) do
      case get({:task_run, conversation_id}) do
        nil -> {:error, :not_found}
        run -> {:ok, run}
      end
    end

    def participant_list_count(conversation_id),
      do: get({:participant_list_count, conversation_id}, 0)

    defp update_conversation_meta(conversation_id, count) do
      case get({:conversation, conversation_id}) do
        nil ->
          :ok

        conversation ->
          put(
            {:conversation, conversation_id},
            conversation
            |> Map.put("message_count", count)
            |> Map.put("updated_at", SystemsClock.system_time(:second))
          )
      end
    end

    defp notify_subscribers(conversation_id, message_id, seq) do
      group_id = get({:conversation, conversation_id})["group_id"]

      Enum.each(get({:subscribers, conversation_id}, MapSet.new()), fn subscriber ->
        SystemsRuntime.Proc.send(
          subscriber,
          {:conversation_message_created, group_id, conversation_id, message_id, seq}
        )
      end)
    end

    defp take_failure(conversation_id) do
      case get({:failure, conversation_id}) do
        {reason, attempts} when attempts > 1 ->
          put({:failure, conversation_id}, {reason, attempts - 1})
          reason

        {reason, 1} ->
          :ets.delete(@table, {:failure, conversation_id})
          reason

        _ ->
          nil
      end
    end

    defp take_malformed_create? do
      case get(:malformed_create_count, 0) do
        count when count > 0 ->
          put(:malformed_create_count, count - 1)
          true

        _ ->
          false
      end
    end

    defp encode_participant_cursor(offset),
      do: offset |> Integer.to_string() |> Base.url_encode64(padding: false)

    defp decode_participant_cursor(nil), do: 0
    defp decode_participant_cursor(""), do: 0

    defp decode_participant_cursor(cursor) do
      with {:ok, value} <- Base.url_decode64(cursor, padding: false),
           {offset, ""} <- Integer.parse(value) do
        offset
      else
        _ -> 0
      end
    end

    defp update_counter(key),
      do: :ets.update_counter(@table, key, {2, 1}, {key, 0})

    defp notify(message),
      do: SystemsRuntime.Proc.send(get(:test_pid, SystemsRuntime.Proc.self()), message)

    # Atomic insert-if-absent, for the two create paths concurrent tests race.
    defp put_new(key, value) do
      ensure_table!()
      if :ets.insert_new(@table, {key, value}), do: {:ok, value}, else: :exists
    end

    defp put(key, value) do
      ensure_table!()
      true = :ets.insert(@table, {key, value})
      value
    end

    defp get(key, default \\ nil) do
      ensure_table!()

      case :ets.lookup(@table, key) do
        [{^key, value}] -> value
        [] -> default
      end
    end

    defp all do
      ensure_table!()
      :ets.tab2list(@table)
    end

    defp ensure_table! do
      case :ets.whereis(@table) do
        :undefined ->
          try do
            :ets.new(@table, [:named_table, :public, read_concurrency: true])
          rescue
            ArgumentError -> @table
          end

        table ->
          table
      end
    end
  end

  setup do
    Process.put(:test_pid, SystemsRuntime.Proc.self())
    RuntimeFake.reset!()

    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    comma_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Comma.Repo, shared: true)

    prev_backend = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_auth = SystemsRuntime.get_env(:comma_core, :auth)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, RuntimeFake)

    SystemsRuntime.put_env(:comma_core, :auth,
      challenge_store: Comma.AuthChallengeStore.Memory,
      email_delivery: Comma.EmailDelivery.Logger,
      secret: "comma-core-test-secret",
      rate_limit_secret: "comma-core-test-rate-limit-secret",
      challenge_ttl_seconds: 900,
      max_attempts: 3,
      session_ttl_seconds: 3600,
      auto_create_users: true,
      resend_cooldown_seconds: 0,
      email_request_limit: 1_000_000,
      ip_request_limit: 1_000_000,
      verification_failure_limit: 1_000_000,
      provider_failure_threshold: 1_000_000,
      expose_codes: true
    )

    ensure_fake_s3!()
    Comma.Migrations.LegacyS3Fixture.reset!()
    Comma.AuthChallengeStore.Memory.reset!()

    on_exit(fn ->
      restore_env(:salix_store, :s3_backend, prev_backend)
      restore_env(:comma_core, :salix_client, prev_client)
      restore_env(:comma_core, :auth, prev_auth)
      Comma.Migrations.LegacyS3Fixture.reset!()
      Comma.AuthChallengeStore.Memory.reset!()
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(comma_owner)
    end)

    :ok
  end

  test "assistant ensure resolves and reuses the Group fixed Router Conversation" do
    {user, workspace, session} = setup_user_workspace("chat-thin@example.com")

    assert {:ok, first} =
             converge_assistant_chat(user, session, workspace["default_group_id"])

    assert {:ok, second} =
             converge_assistant_chat(user, session, workspace["default_group_id"])

    assert first["id"] == second["id"]
    assert first["kind"] == "user_chat"
    assert SalixStore.Ids.valid_conversation_id?(first["id"])
    assert RuntimeFake.create_count() == 1

    {:ok, resolved_workspace} = RuntimeFake.resolve_workspace_scope(workspace)
    assert first["id"] == resolved_workspace["router_conversation_id"]

    assert Enum.any?(RuntimeFake.participants(first["id"]), fn participant ->
             participant["actor_type"] == "agent" and
               participant["agent_id"] == workspace["router_agent_id"]
           end)

    assert Enum.any?(RuntimeFake.participants(first["id"]), fn participant ->
             participant["actor_type"] == "user" and participant["user_id"] == "current"
           end)

    assert first["group_id"] == workspace["default_group_id"]
  end

  test "concurrent assistant ensure converges on the same User x Group Chat" do
    {user, workspace, session} = setup_user_workspace("chat-race@example.com")

    statuses =
      1..12
      |> Task.async_stream(
        fn _ ->
          {:ok, conversation} =
            Comma.AssistantChats.ensure_chat(user, session, workspace["default_group_id"])

          conversation["status"]
        end,
        max_concurrency: 12,
        ordered: false
      )
      |> Enum.map(fn {:ok, status} -> status end)

    assert Enum.uniq(statuses) == ["active"]
    assert RuntimeFake.create_count() == 1

    assert {:ok, conversation} =
             converge_assistant_chat(user, session, workspace["default_group_id"])

    canonical_ids =
      for _ <- 1..12 do
        {:ok, current} =
          Comma.AssistantChats.ensure_chat(user, session, workspace["default_group_id"])

        current["id"]
      end

    assert [_one_id] = Enum.uniq(canonical_ids)
    assert hd(canonical_ids) == conversation["id"]
    assert RuntimeFake.create_count() == 1
  end

  test "Chat send fails closed before append when Router authority is missing, ambiguous, or hidden" do
    for {suffix, reason, expected} <- [
          {"missing", :router_not_configured, :router_not_configured},
          {"ambiguous", :ambiguous_router_participant, :ambiguous_router_participant},
          {"hidden", :not_found, :not_found}
        ] do
      RuntimeFake.reset!()
      {user, workspace, session} = setup_user_workspace("chat-router-#{suffix}@example.com")
      assert {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])
      salix_id = stored_salix_id(chat)
      RuntimeFake.set_router_reconciliation_result({:error, reason})

      assert {:error, ^expected} =
               Comma.Conversations.send_message(
                 user,
                 session,
                 workspace["default_group_id"],
                 chat["id"],
                 %{
                   "client_request_id" => "fail-closed-#{suffix}",
                   "message" => %{"content" => "must not append"}
                 }
               )

      assert RuntimeFake.messages(salix_id) == []
    end
  end

  test "Home router message always forwards server-authenticated user email and ignores client-spoofed requester_email" do
    {user, workspace, session} = setup_user_workspace("authed-sender@example.com")
    assert {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])

    assert {:ok, _conversation} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               chat["id"],
               %{
                 "client_request_id" => "req-requester-email-1",
                 "requester_email" => "spoofed@example.com",
                 "metadata" => %{"requester_email" => "spoofed-meta@example.com"},
                 "message" => %{
                   "content" => "approve",
                   "requester_email" => "spoofed-msg@example.com"
                 }
               }
             )

    workspace_id = workspace["id"]
    assert_received {:router_message_attrs, ^workspace_id, attrs}
    assert attrs["requester_email"] == "authed-sender@example.com"
  end

  test "message source device is resolved in the sending workspace without granting access" do
    {user, workspace, session} = setup_user_workspace("client-device@example.com")
    {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]
    device_id = "dev_client_device"
    foreign_device_id = "dev_foreign_client"

    for {id, group, name} <- [
          {device_id, group_id, "My laptop"},
          {foreign_device_id, SalixStore.Ids.new_group_id(tenant_id), "Other workspace"}
        ] do
      assert {:ok, _, _, _} =
               SalixEnv.Registry.reserve_connector_credential(
                 tenant_id,
                 group,
                 id,
                 "conn_" <> id,
                 nil,
                 %{"name" => name}
               )
    end

    for {reported, expected} <- [
          {device_id, %{"device_id" => device_id, "name" => "My laptop"}},
          {foreign_device_id, nil},
          {"dev_deleted", nil},
          {nil, nil}
        ] do
      assert {:ok, _} =
               Comma.Conversations.send_message(user, session, group_id, chat["id"], %{
                 "client_request_id" => "client-source-#{reported}",
                 "client_device_id" => reported,
                 "metadata" => %{
                   "client_device" => %{"device_id" => foreign_device_id, "name" => "Forged"}
                 },
                 "message" => %{"content" => "this computer"}
               })

      message = RuntimeFake.messages(stored_salix_id(chat)) |> List.last()
      assert get_in(message, ["metadata", "client_device"]) == expected
      refute Map.has_key?(message["metadata"] || %{}, "allows_operations")
    end
  end

  test "a message carries its sender's shared phone position only when it is a position" do
    {user, workspace, session} = setup_user_workspace("client-location@example.com")
    {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])
    read_at = "2026-11-12T03:00:00.000Z"
    tokyo = %{"latitude" => 35.6812, "longitude" => 139.7671, "read_at" => read_at}

    for {reported, expected} <- [
          {Map.put(tokyo, "accuracy_m", 25), Map.put(tokyo, "accuracy_m", 25)},
          {Map.merge(tokyo, %{"accuracy_m" => -1, "altitude" => 40}), tokyo},
          {%{tokyo | "latitude" => 91}, nil},
          {%{tokyo | "read_at" => "yesterday"}, nil},
          {Map.delete(tokyo, "read_at"), nil},
          {nil, nil}
        ] do
      assert {:ok, _} =
               Comma.Conversations.send_message(
                 user,
                 session,
                 workspace["default_group_id"],
                 chat["id"],
                 %{
                   "client_request_id" => "client-location-#{:erlang.phash2(reported)}",
                   "client_location" => reported,
                   "message" => %{"content" => "lunch nearby?"}
                 }
               )

      message = RuntimeFake.messages(stored_salix_id(chat)) |> List.last()
      assert get_in(message, ["metadata", "client_location"]) == expected
    end
  end

  test "a message carries its sender's app language for the server's replies" do
    {user, workspace, session} = setup_user_workspace("message-locale@example.com")
    {:ok, user} = Comma.Accounts.update_user(user["id"], %{"locale" => "zh-CN"})
    {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])

    assert {:ok, _} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               chat["id"],
               %{
                 "client_request_id" => "message-locale",
                 "message" => %{"content" => "join https://meet.google.com/abc-defg-hij"}
               }
             )

    message = RuntimeFake.messages(stored_salix_id(chat)) |> List.last()
    assert message["metadata"]["locale"] == "zh-CN"
  end

  test "Chat send and read use the canonical Salix Conversation identity" do
    {user, workspace, session} = setup_user_workspace("chat-canonical@example.com")
    {:ok, conversation} = converge_assistant_chat(user, session, workspace["default_group_id"])
    salix_id = stored_salix_id(conversation)

    attrs = %{
      "client_request_id" => "chat-send-1",
      "message" => %{"content" => "hello"}
    }

    assert {:ok, first_send} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               conversation["id"],
               attrs
             )

    assert {:ok, second_send} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               conversation["id"],
               attrs
             )

    assert length(first_send["messages"]) == 1
    assert length(second_send["messages"]) == 1
    assert length(RuntimeFake.messages(salix_id)) == 1

    raw_user_id = RuntimeFake.messages(salix_id) |> hd() |> Map.fetch!("message_id")
    RuntimeFake.append_agent_message(salix_id, "done")

    assert first_send["accepted_message_id"] == raw_user_id
    assert second_send["accepted_message_id"] == raw_user_id

    assert {:ok, retried} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               conversation["id"],
               attrs
             )

    assert retried["accepted_message_id"] == raw_user_id
    assert retried["final_message_id"] != raw_user_id

    assert {:ok, detail} =
             Comma.Conversations.get(
               user,
               session,
               workspace["default_group_id"],
               conversation["id"]
             )

    assert Enum.map(detail["messages"], & &1["actor_type"]) == ["user", "agent"]
    assert detail["status"] == "active"
    assert hd(detail["messages"])["message_id"] == raw_user_id
    assert List.last(detail["messages"])["agent_id"] == "fake-agent"
    assert detail["id"] == salix_id
  end

  test "Conversation command matrix accepts only canonical Tasks and the fixed Router Chat" do
    {user, workspace, session} = setup_user_workspace("verbs@example.com")
    {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])

    assert {:error, {:unsupported_for_kind, "user_chat", "patch"}} =
             Comma.Conversations.update(
               user,
               session,
               workspace["default_group_id"],
               chat["id"],
               %{
                 "title" => "local title"
               }
             )

    assert {:error, {:unsupported_for_kind, "user_chat", "cancel"}} =
             Comma.Conversations.cancel(user, session, workspace["default_group_id"], chat["id"])

    external_chat = RuntimeFake.put_conversation(workspace, %{"kind" => "user_chat"})

    assert {:error, :not_found} =
             Comma.Conversations.get(
               user,
               session,
               workspace["default_group_id"],
               external_chat["conversation_id"]
             )

    task = RuntimeFake.put_conversation(workspace)
    task_id = task["conversation_id"]

    assert {:error, :invalid_conversation_title} =
             Comma.Conversations.update(
               user,
               session,
               workspace["default_group_id"],
               task_id,
               %{}
             )

    assert {:error, {:unsupported_for_kind, "agent_task", "cancel"}} =
             Comma.Conversations.cancel(user, session, workspace["default_group_id"], task_id)

    assert {:error, {:unsupported_for_kind, "agent_task", "events"}} =
             Comma.Conversations.events(user, session, workspace["default_group_id"], task_id)
  end

  test "canonical Task pins remain Group-owned and respect restricted Conversation scope" do
    {user, workspace, session} = setup_user_workspace("task-pins@example.com")
    group_id = workspace["default_group_id"]
    pinned_task = RuntimeFake.put_conversation(workspace, %{"title" => "Pinned Task"})
    other_task = RuntimeFake.put_conversation(workspace, %{"title" => "Other Task"})

    assert {:ok, pin} =
             Comma.Conversations.pin_task(
               user,
               session,
               group_id,
               pinned_task["conversation_id"]
             )

    assert pin["conversation"]["id"] == pinned_task["conversation_id"]
    assert pin["conversation"]["group_id"] == group_id

    assert {:ok, _other_pin} =
             Comma.Conversations.pin_task(
               user,
               session,
               group_id,
               other_task["conversation_id"]
             )

    assert {:ok, %{"data" => listed}} =
             Comma.Conversations.list_pinned_tasks(user, session, group_id)

    assert MapSet.new(Enum.map(listed, & &1["conversation"]["id"])) ==
             MapSet.new([pinned_task["conversation_id"], other_task["conversation_id"]])

    restricted_session =
      Map.merge(session, %{
        "restricted" => true,
        "group_id" => group_id,
        "conversation_id" => pinned_task["conversation_id"]
      })

    assert {:ok, %{"data" => [restricted_pin]}} =
             Comma.Conversations.list_pinned_tasks(user, restricted_session, group_id)

    assert restricted_pin["conversation"]["id"] == pinned_task["conversation_id"]

    assert {:error, :forbidden} =
             Comma.Conversations.unpin_task(
               user,
               restricted_session,
               group_id,
               other_task["conversation_id"]
             )

    assert :ok =
             Comma.Conversations.unpin_task(
               user,
               session,
               group_id,
               pinned_task["conversation_id"]
             )

    assert {:ok, %{"data" => [remaining]}} =
             Comma.Conversations.list_pinned_tasks(user, session, group_id)

    assert remaining["conversation"]["id"] == other_task["conversation_id"]
  end

  test "Task rename updates only the canonical title through its Group" do
    {user, workspace, session} = setup_user_workspace("task-rename@example.com")
    group_id = workspace["default_group_id"]
    task = RuntimeFake.put_conversation(workspace, %{"title" => "Original title"})
    task_id = task["conversation_id"]

    assert {:ok, renamed} =
             Comma.Conversations.update(user, session, group_id, task_id, %{
               "title" => "  Renamed Task  "
             })

    assert renamed["id"] == task_id
    assert renamed["group_id"] == group_id
    assert renamed["title"] == "Renamed Task"

    assert {:ok, listed} = Comma.Conversations.list(user, session, group_id)
    assert Enum.find(listed, &(&1["id"] == task_id))["title"] == "Renamed Task"

    assert {:error, :invalid_conversation_title} =
             Comma.Conversations.update(user, session, group_id, task_id, %{"title" => "   "})

    assert {:error, :invalid_conversation_title} =
             Comma.Conversations.update(user, session, group_id, task_id, %{
               "status" => "completed",
               "title" => "Not allowed"
             })
  end

  test "Task list hides report_to parent_task Worker child Tasks while keeping router-reported children and direct reads" do
    {user, workspace, session} = setup_user_workspace("child-task-list@example.com")
    group_id = workspace["default_group_id"]

    parent = RuntimeFake.put_conversation(workspace, %{"title" => "Parent Task"})
    parent_id = parent["conversation_id"]

    hidden_child =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Internal sandbox subtask",
        "worker_child_task" => %{
          "origin_task_conversation_id" => parent_id,
          "report_to" => "parent_task"
        }
      })

    router_child =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Router-reported child task",
        "worker_child_task" => %{
          "origin_task_conversation_id" => parent_id,
          "report_to" => "router"
        }
      })

    assert {:ok, listed} = Comma.Conversations.list(user, session, group_id)
    listed_ids = Enum.map(listed, & &1["id"])

    assert parent_id in listed_ids
    assert router_child["conversation_id"] in listed_ids
    refute hidden_child["conversation_id"] in listed_ids

    # Direct read by id still succeeds for links and shares.
    assert {:ok, fetched} =
             Comma.Conversations.get(user, session, group_id, hidden_child["conversation_id"])

    assert fetched["id"] == hidden_child["conversation_id"]
  end

  test "the Task list hides direct QCC Tasks but step bubbles can read them by ID" do
    {user, workspace, session} = setup_user_workspace("qcc-list@example.com")
    group_id = workspace["default_group_id"]
    %{"conversation_id" => regular} = RuntimeFake.put_conversation(workspace)

    %{"conversation_id" => direct} =
      RuntimeFake.put_conversation(workspace, %{"metadata" => %{"quick_cua_direct" => true}})

    assert {:ok, %{"data" => [%{"id" => ^regular}]}} =
             Comma.Conversations.list_page(user, session, group_id, [])

    assert {:ok, %{"id" => ^direct}} = Comma.Conversations.get(user, session, group_id, direct)

    assert {:ok, %{"id" => ^direct}} =
             Comma.Conversations.preview(user, session, group_id, direct)

    assert {:error, :not_found} =
             Comma.Conversations.preview(user, session, group_id, direct, exclude_quick_cua: true)

    assert {:ok, %{"data" => [%{"id" => ^direct}]}} =
             Comma.Conversations.task_summaries(user, session, group_id, [direct])
  end

  test "Task review acceptance forwards the exact canonical version to Salix" do
    {user, workspace, session} = setup_user_workspace("task-review@example.com")

    task =
      RuntimeFake.put_conversation(workspace, %{
        "status" => "ready_for_review",
        "updated_at" => 42_000
      })

    task_id = task["conversation_id"]

    messages =
      for index <- 1..1_005 do
        %{
          "actor_type" => "agent",
          "content" => [%{"type" => "text", "text" => "review-#{index}"}]
        }
      end

    RuntimeFake.put_messages(task_id, messages)
    RuntimeFake.update_conversation(task_id, %{"updated_at" => 42_000})

    assert {:ok, accepted} =
             Comma.Conversations.accept_task_review(
               user,
               session,
               workspace["default_group_id"],
               task_id,
               %{"review_version" => 42_000},
               message_limit: 24
             )

    settle_receive({:accept_task_review, ^task_id, 42_000})
    assert accepted["id"] == task_id
    assert accepted["status"] == "completed"
    assert accepted["updated_at"] == 42_001
    assert accepted["message_count"] == 1_005
    assert length(accepted["messages"]) == 24

    default_task = RuntimeFake.put_conversation(workspace, %{"status" => "ready_for_review"})
    default_id = default_task["conversation_id"]
    RuntimeFake.put_messages(default_id, messages)
    RuntimeFake.update_conversation(default_id, %{"updated_at" => 43_000})

    assert {:ok, default_accepted} =
             Comma.Conversations.accept_task_review(
               user,
               session,
               workspace["default_group_id"],
               default_id,
               %{"review_version" => 43_000}
             )

    assert default_accepted["status"] == "completed"
    assert default_accepted["message_count"] == 1_005
    assert length(default_accepted["messages"]) == 1_000
  end

  test "incremental conversation reads preserve final_message_id and suggestion_source pages backward until context is sufficient" do
    {user, workspace, session} = setup_user_workspace("bounded-reads@example.com")
    group_id = workspace["default_group_id"]
    {:ok, chat} = Comma.AssistantChats.ensure_chat(user, session, group_id)
    chat_id = chat["id"]

    user_msg = %{
      "seq" => 1,
      "message_id" => SalixStore.Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "text", "text" => "hello"}]
    }

    reply_msg = %{
      "seq" => 2,
      "message_id" => SalixStore.Ids.new_message_id(),
      "actor_type" => "agent",
      "content" => [%{"type" => "text", "text" => "world"}]
    }

    RuntimeFake.put_messages(chat_id, [user_msg, reply_msg])

    assert {:ok, full} =
             Comma.Conversations.get(user, session, group_id, chat_id, message_limit: 24)

    assert full["final_message_id"] == reply_msg["message_id"]

    assert {:ok, caught_up} =
             Comma.Conversations.get(user, session, group_id, chat_id,
               message_limit: 24,
               after_seq: 2
             )

    snapshot_opts = RuntimeFake.last_snapshot_opts(chat_id)
    assert snapshot_opts == [tail: 24, after_seq: 2, reply_previews: true]
    assert caught_up["messages"] == []
    assert caught_up["final_message_id"] == full["final_message_id"]

    assert {:ok, event_snapshot, [], _ctx} =
             Comma.Conversations.events(user, session, group_id, chat_id,
               message_limit: 24,
               after_seq: 2
             )

    assert event_snapshot["messages"] == []
    assert event_snapshot["final_message_id"] == full["final_message_id"]

    # Suggestion sourcing pages backward past non-text records so the user question is not lost.
    sparse_task = RuntimeFake.put_conversation(workspace, %{"status" => "active"})
    sparse_id = sparse_task["conversation_id"]

    sparse_messages =
      [
        %{
          "seq" => 1,
          "message_id" => SalixStore.Ids.new_message_id(),
          "actor_type" => "user",
          "content" => [
            %{"type" => "text", "text" => "Where should we deploy the billing worker?"}
          ]
        }
      ] ++
        for seq <- 2..50 do
          %{
            "seq" => seq,
            "message_id" => SalixStore.Ids.new_message_id(),
            "actor_type" => "system",
            "content" => []
          }
        end ++
        [
          %{
            "seq" => 51,
            "message_id" => SalixStore.Ids.new_message_id(),
            "actor_type" => "agent",
            "content" => [%{"type" => "text", "text" => "Done."}]
          }
        ]

    RuntimeFake.put_messages(sparse_id, sparse_messages)

    assert {:ok, sparse_source} =
             Comma.Conversations.suggestion_source(user, session, group_id, sparse_id)

    # Initial tail page comes from Salix's suggestion_target snapshot; only older page is fetched.
    assert RuntimeFake.message_page_opts(sparse_id) == [[before: 2, limit: 50]]

    owner = SystemsRuntime.Proc.self()

    assert [%{"label" => "Deploy"}] =
             Comma.ChatSuggestions.generate_from_source(
               Map.put(sparse_source, :agent_id, SalixStore.Ids.new_agent_id(group_id)),
               locale: "en",
               request_fun: fn transcript, _source, _locale ->
                 send(owner, {:suggestion_transcript, transcript})
                 [%{"id" => "sug_1", "label" => "Deploy", "prompt" => "Deploy now"}]
               end
             )

    assert_received {:suggestion_transcript,
                     "user: Where should we deploy the billing worker?\nassistant: Done."}

    # Dense chats use the single Salix snapshot window with zero extra page reads.
    dense_task = RuntimeFake.put_conversation(workspace, %{"status" => "active"})
    dense_id = dense_task["conversation_id"]

    dense_messages =
      for seq <- 1..80 do
        %{
          "seq" => seq,
          "message_id" => SalixStore.Ids.new_message_id(),
          "actor_type" => if(rem(seq, 2) == 1, do: "user", else: "agent"),
          "content" => [%{"type" => "text", "text" => "msg-#{seq}"}]
        }
      end

    RuntimeFake.put_messages(dense_id, dense_messages)

    assert {:ok, dense_source} =
             Comma.Conversations.suggestion_source(user, session, group_id, dense_id)

    assert RuntimeFake.message_page_opts(dense_id) == []
    assert length(dense_source.messages) == 50

    # Salix suggestion_target short-circuits message reads on deferred, nil target, and stale message_id.
    gated_task = RuntimeFake.put_conversation(workspace, %{"status" => "active"})
    gated_id = gated_task["conversation_id"]
    gated_msg_id = SalixStore.Ids.new_message_id()

    gated_user_msg = %{
      "seq" => 1,
      "message_id" => SalixStore.Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "text", "text" => "Ship the fix"}]
    }

    gated_reply_msg = %{
      "seq" => 2,
      "message_id" => gated_msg_id,
      "actor_type" => "agent",
      "content" => [%{"type" => "text", "text" => "Done."}]
    }

    # Simulate a newer user turn arriving concurrently after Salix captured the seq <= 2 window.
    concurrent_user_msg = %{
      "seq" => 3,
      "message_id" => SalixStore.Ids.new_message_id(),
      "actor_type" => "user",
      "content" => [%{"type" => "text", "text" => "new user request"}]
    }

    RuntimeFake.put_messages(gated_id, [gated_user_msg, gated_reply_msg, concurrent_user_msg])

    RuntimeFake.put_suggestion_target(
      gated_id,
      {:ok,
       %{
         status: :deferred,
         target_message_id: gated_msg_id,
         target_seq: nil,
         messages: [],
         first_seq: nil,
         has_older: false
       }}
    )

    assert {:ok, %{status: :deferred, target_message_id: ^gated_msg_id, messages: []}} =
             Comma.Conversations.suggestion_source(user, session, group_id, gated_id,
               message_id: gated_msg_id
             )

    # Stale message_id while busy returns :ready (not :deferred) and skips message reads.
    assert {:ok, %{status: :ready, target_message_id: ^gated_msg_id, messages: []}} =
             Comma.Conversations.suggestion_source(user, session, group_id, gated_id,
               message_id: "msg_stale"
             )

    RuntimeFake.put_suggestion_target(
      gated_id,
      {:ok,
       %{
         status: :ready,
         target_message_id: nil,
         target_seq: nil,
         messages: [],
         first_seq: nil,
         has_older: false
       }}
    )

    assert {:ok, %{status: :ready, target_message_id: nil, messages: []}} =
             Comma.Conversations.suggestion_source(user, session, group_id, gated_id)

    assert RuntimeFake.message_page_opts(gated_id) == []

    # Ready window capped at seq <= 2 never leaks seq 3 into the model transcript.
    RuntimeFake.put_suggestion_target(
      gated_id,
      {:ok,
       %{
         status: :ready,
         target_message_id: gated_msg_id,
         target_seq: 2,
         messages: [gated_user_msg, gated_reply_msg],
         first_seq: 1,
         has_older: false
       }}
    )

    assert {:ok, %{status: :ready, target_message_id: ^gated_msg_id, messages: snap_msgs} = snap} =
             Comma.Conversations.suggestion_source(user, session, group_id, gated_id,
               message_id: gated_msg_id
             )

    assert Enum.map(snap_msgs, & &1["seq"]) == [1, 2]
    assert RuntimeFake.message_page_opts(gated_id) == []

    assert [%{"label" => "Verify"}] =
             Comma.ChatSuggestions.generate_from_source(
               Map.put(snap, :agent_id, SalixStore.Ids.new_agent_id(group_id)),
               message_id: gated_msg_id,
               request_fun: fn transcript, _source, _locale ->
                 send(owner, {:capped_transcript, transcript})
                 [%{"id" => "sug_1", "label" => "Verify", "prompt" => "Verify it"}]
               end
             )

    assert_received {:capped_transcript, "user: Ship the fix\nassistant: Done."}

    # Conditional revalidation with known_target_message_id matching Salix's target returns
    # :unchanged / "unchanged" with zero extra page reads and zero model calls.
    assert {:ok, %{status: :unchanged, target_message_id: ^gated_msg_id, messages: []}} =
             Comma.Conversations.suggestion_source(user, session, group_id, gated_id,
               message_id: gated_msg_id,
               known_target_message_id: gated_msg_id
             )

    assert RuntimeFake.message_page_opts(gated_id) == []

    prev_suggestions_enabled = SystemsRuntime.get_env(:comma_core, :chat_suggestions)
    SystemsRuntime.put_env(:comma_core, :chat_suggestions, true)

    on_exit(fn -> restore_env(:comma_core, :chat_suggestions, prev_suggestions_enabled) end)

    assert {:ok, %{status: "unchanged", target_message_id: ^gated_msg_id, data: []}} =
             Comma.ChatSuggestions.generate_response(user, session, group_id, gated_id,
               message_id: gated_msg_id,
               known_target_message_id: gated_msg_id,
               request_fun: fn _transcript, _source, _locale ->
                 send(owner, :unexpected_model_call)
                 [%{"id" => "sug_1", "label" => "Dup", "prompt" => "Dup"}]
               end
             )

    refute_received :unexpected_model_call
  end

  test "manual Task status forwards the user, status and exact version to Salix" do
    {user, workspace, session} = setup_user_workspace("task-status@example.com")
    group_id = workspace["default_group_id"]
    task = RuntimeFake.put_conversation(workspace, %{"status" => "active"})
    task_id = task["conversation_id"]
    RuntimeFake.update_conversation(task_id, %{"updated_at" => 42_000})

    for attrs <- [
          %{"status" => "active", "expected_updated_at" => 42_000},
          %{"status" => "archived", "expected_updated_at" => 42_000},
          %{"status" => "cancelled"},
          %{"status" => "cancelled", "expected_updated_at" => "42000"}
        ] do
      assert {:error, :invalid_task_status} =
               Comma.Conversations.set_task_status(user, session, group_id, task_id, attrs)
    end

    refute_received {:set_task_status, _, _, _, _}

    assert {:ok, ended} =
             Comma.Conversations.set_task_status(user, session, group_id, task_id, %{
               "status" => "cancelled",
               "expected_updated_at" => 42_000
             })

    user_id = user["id"]
    settle_receive({:set_task_status, ^task_id, "cancelled", 42_000, ^user_id})
    assert ended["id"] == task_id
    assert ended["status"] == "cancelled"

    assert {:error, {:conflict, _}} =
             Comma.Conversations.set_task_status(user, session, group_id, task_id, %{
               "status" => "completed",
               "expected_updated_at" => 42_000
             })
  end

  test "a Task's run switch forwards the place, model and user to Salix, and says why one is refused" do
    {user, workspace, session} = setup_user_workspace("task-run@example.com")
    group_id = workspace["default_group_id"]
    task = RuntimeFake.put_conversation(workspace, %{"status" => "active"})
    task_id = task["conversation_id"]
    model = %{"kind" => "catalog", "model" => "claude-opus-5-5", "allow_paid" => true}

    for attrs <- [
          %{},
          %{"model" => model},
          %{"runs_on" => "salix"},
          %{"runs_on" => %{"kind" => "salix"}, "model" => "claude-opus-5-5"},
          %{"runs_on" => %{"kind" => "salix"}, "other" => true}
        ] do
      assert {:error, {:bad_request, "runs_on is required"}} =
               Comma.Conversations.set_task_run(user, session, group_id, task_id, attrs)
    end

    refute_received {:switch_task_run, _, _, _}

    assert {:ok, switched} =
             Comma.Conversations.set_task_run(user, session, group_id, task_id, %{
               "runs_on" => %{"kind" => "salix"},
               "model" => model
             })

    user_id = user["id"]

    settle_receive(
      {:switch_task_run, ^task_id, %{"runs_on" => %{"kind" => "salix"}, "model" => ^model},
       ^user_id}
    )

    assert switched["id"] == task_id

    assert {:error, {:task_run_refused, :device_offline, _message}} =
             Comma.Conversations.set_task_run(user, session, group_id, task_id, %{
               "runs_on" => %{"kind" => "station", "device_id" => "dev-offline"},
               "model" => nil
             })
  end

  test "Task detail includes sandbox and ordinary runs and omits unavailable runs" do
    {user, workspace, session} = setup_user_workspace("coding@example.com")
    group_id = workspace["default_group_id"]

    coding =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Coding Task",
        "runs_on" => %{"kind" => "sandbox"}
      })

    run = %{
      "place" => %{
        "kind" => "sandbox",
        "repo" => %{"owner" => "acme", "name" => "api", "branch" => "comma/abc"},
        "state" => "ready"
      },
      "model" => %{"kind" => "runtime", "provider" => "claude", "name" => "claude-opus-4-5"}
    }

    RuntimeFake.put_task_run(coding["conversation_id"], run)

    assert {:ok, detail} =
             Comma.Conversations.get(user, session, group_id, coding["conversation_id"])

    assert detail["run"] == run

    plain = RuntimeFake.put_conversation(workspace, %{"title" => "Plain Task"})

    assert {:ok, unavailable} =
             Comma.Conversations.get(user, session, group_id, plain["conversation_id"])

    refute Map.has_key?(unavailable, "run")

    plain_run = %{"place" => %{"kind" => "salix"}, "model" => nil}
    RuntimeFake.put_task_run(plain["conversation_id"], plain_run)

    assert {:ok, plain_detail} =
             Comma.Conversations.get(user, session, group_id, plain["conversation_id"])

    assert plain_detail["run"] == plain_run
  end

  test "Task snapshot includes originating Home user message only for authorized initial reads" do
    {user, workspace, session} = setup_user_workspace("task-origin@example.com")
    group_id = workspace["default_group_id"]
    {:ok, home} = converge_assistant_chat(user, session, group_id)
    home_id = home["id"]

    [origin_msg, router_msg, tombstone_msg] =
      RuntimeFake.put_messages(home_id, [
        %{
          "actor_type" => "user",
          "user_id" => user["id"],
          "content" => [%{"type" => "text", "text" => "帮我排查服务日志里的超时告警"}]
        },
        %{
          "actor_type" => "agent",
          "agent_id" => workspace["router_agent_id"],
          "content" => [%{"type" => "text", "text" => "我来开个任务排查"}]
        },
        %{
          "actor_type" => "user",
          "user_id" => user["id"],
          "tombstone" => true,
          "content" => [%{"type" => "text", "text" => "已删除消息"}]
        }
      ])

    task =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "排查超时告警",
        "source_refs" => %{
          "parent_conversation_id" => home_id,
          "parent_message_id" => origin_msg["message_id"]
        }
      })

    task_id = task["conversation_id"]

    assert {:ok, detail} = Comma.Conversations.get(user, session, group_id, task_id)
    assert detail["parent_conversation_id"] == home_id
    assert detail["parent_message"]["message_id"] == origin_msg["message_id"]
    assert detail["parent_message"]["content"] == origin_msg["content"]
    assert Enum.map(detail["parent_messages"], & &1["message_id"]) == [origin_msg["message_id"]]

    # Resumed polls (after_seq) omit parent_message and parent_messages.
    assert {:ok, resumed} =
             Comma.Conversations.get(user, session, group_id, task_id, after_seq: 0)

    refute Map.has_key?(resumed, "parent_message")
    refute Map.has_key?(resumed, "parent_messages")
    refute Map.has_key?(resumed, "parent_conversation_id")

    # Restricted and channel_task_panel sessions never read parent Home messages.
    restricted_session =
      session
      |> Map.put("restricted", true)
      |> Map.put("group_id", group_id)
      |> Map.put("conversation_id", task_id)

    assert {:ok, restricted_detail} =
             Comma.Conversations.get(user, restricted_session, group_id, task_id)

    refute Map.has_key?(restricted_detail, "parent_message")

    panel_session = Map.put(session, "session_source", "channel_task_panel")

    assert {:ok, panel_detail} =
             Comma.Conversations.get(user, panel_session, group_id, task_id)

    refute Map.has_key?(panel_detail, "parent_message")

    # Agent messages, tombstones, and non-router parent conversations are never attached.
    agent_origin_task =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Agent origin",
        "source_refs" => %{
          "parent_conversation_id" => home_id,
          "parent_message_id" => router_msg["message_id"]
        }
      })

    assert {:ok, agent_origin_detail} =
             Comma.Conversations.get(
               user,
               session,
               group_id,
               agent_origin_task["conversation_id"]
             )

    refute Map.has_key?(agent_origin_detail, "parent_message")

    tombstone_origin_task =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Tombstone origin",
        "source_refs" => %{
          "parent_conversation_id" => home_id,
          "parent_message_id" => tombstone_msg["message_id"]
        }
      })

    assert {:ok, tombstone_detail} =
             Comma.Conversations.get(
               user,
               session,
               group_id,
               tombstone_origin_task["conversation_id"]
             )

    refute Map.has_key?(tombstone_detail, "parent_message")

    other_conv = RuntimeFake.put_conversation(workspace, %{"title" => "Other Task"})

    [other_msg] =
      RuntimeFake.put_messages(other_conv["conversation_id"], [
        %{
          "actor_type" => "user",
          "user_id" => user["id"],
          "content" => [%{"type" => "text", "text" => "别的任务的消息"}]
        }
      ])

    other_origin_task =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "Other parent",
        "source_refs" => %{
          "parent_conversation_id" => other_conv["conversation_id"],
          "parent_message_id" => other_msg["message_id"]
        }
      })

    assert {:ok, other_origin_detail} =
             Comma.Conversations.get(
               user,
               session,
               group_id,
               other_origin_task["conversation_id"]
             )

    refute Map.has_key?(other_origin_detail, "parent_message")
    refute Map.has_key?(other_origin_detail, "parent_messages")
  end

  test "Task snapshot includes consecutive Home user origin messages in the same burst" do
    {user, workspace, session} = setup_user_workspace("task-origin-burst@example.com")
    group_id = workspace["default_group_id"]
    {:ok, home} = converge_assistant_chat(user, session, group_id)
    home_id = home["id"]
    base_ts = 1_764_513_500

    [
      _old_user,
      _router_sep,
      _stale_user,
      burst_1,
      burst_2,
      burst_3,
      _after_task_user
    ] =
      RuntimeFake.put_messages(home_id, [
        %{
          "seq" => 1,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts - 300,
          "content" => [%{"type" => "text", "text" => "上一轮旧问题"}]
        },
        %{
          "seq" => 2,
          "actor_type" => "agent",
          "agent_id" => workspace["router_agent_id"],
          "created_at" => base_ts - 290,
          "content" => [%{"type" => "text", "text" => "上一轮已回复"}]
        },
        %{
          "seq" => 3,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts - 3_600,
          "content" => [%{"type" => "text", "text" => "更早超过半小时的消息"}]
        },
        %{
          "seq" => 4,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts,
          "content" => [%{"type" => "text", "text" => "帮我排查接口偶发 504"}]
        },
        %{
          "seq" => 5,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts + 8,
          "content" => [%{"type" => "text", "text" => "重点看近 24 小时慢请求分布"}]
        },
        %{
          "seq" => 6,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts + 15,
          "content" => [%{"type" => "text", "text" => "顺便汇总 webhook 超时原因"}]
        },
        %{
          "seq" => 7,
          "actor_type" => "user",
          "user_id" => user["id"],
          "created_at" => base_ts + 120,
          "content" => [%{"type" => "text", "text" => "建完任务后的新话题"}]
        }
      ])

    burst_task =
      RuntimeFake.put_conversation(workspace, %{
        "title" => "排查连续需求",
        "created_at" => base_ts + 20,
        "source_refs" => %{
          "parent_conversation_id" => home_id,
          "parent_message_id" => burst_2["message_id"]
        }
      })

    assert {:ok, burst_detail} =
             Comma.Conversations.get(user, session, group_id, burst_task["conversation_id"])

    assert Enum.map(burst_detail["parent_messages"], & &1["message_id"]) == [
             burst_1["message_id"],
             burst_2["message_id"],
             burst_3["message_id"]
           ]
  end

  test "canonical Task long transcript, follow-up, and list stay Salix-owned" do
    {user, workspace, session} = setup_user_workspace("task@example.com")
    {:ok, chat} = converge_assistant_chat(user, session, workspace["default_group_id"])
    task = RuntimeFake.put_conversation(workspace, %{"title" => "Long Task"})
    worker_id = SalixStore.Ids.new_agent_id(workspace["default_group_id"])

    RuntimeFake.put_messages(
      task["conversation_id"],
      for index <- 1..1_005 do
        %{
          "actor_type" => "agent",
          "agent_id" => worker_id,
          "content" => [%{"type" => "text", "text" => "task-#{index}"}]
        }
      end
    )

    task_id = task["conversation_id"]

    assert {:ok, detail} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    task_snapshot_opts = RuntimeFake.last_snapshot_opts(task["conversation_id"])
    assert task_snapshot_opts == [tail: 1_000, reply_previews: true]
    assert length(detail["messages"]) == 1_000
    assert detail["message_count"] == 1_005
    assert hd(detail["messages"])["content"] == [%{"type" => "text", "text" => "task-6"}]

    assert Enum.uniq(Enum.map(detail["messages"], & &1["agent_id"])) == [worker_id]

    assert List.last(detail["messages"])["content"] == [
             %{"type" => "text", "text" => "task-1005"}
           ]

    assert detail["id"] == task_id

    assert {:ok, followed_up} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               task_id,
               %{"client_request_id" => "task-follow-up", "message" => %{"content" => "continue"}}
             )

    assert length(followed_up["messages"]) == 1_000
    assert followed_up["message_count"] == 1_006
    assert List.last(followed_up["messages"])["client_request_id"] == "task-follow-up"

    assert {:ok, listed} =
             Comma.Conversations.list(user, session, workspace["default_group_id"])

    assert Enum.map(listed, & &1["kind"]) == ["agent_task"]
    assert Enum.any?(listed, &(&1["id"] == task_id))
    refute Enum.any?(listed, &(&1["id"] == chat["id"]))
  end

  test "Task projection uses the authoritative Conversation status" do
    {user, workspace, session} = setup_user_workspace("task-completion@example.com")

    task =
      RuntimeFake.put_conversation(workspace, %{
        "status" => "completed"
      })

    task_id = task["conversation_id"]

    assert {:ok, initial} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    assert initial["status"] == "completed"

    RuntimeFake.update_conversation(task["conversation_id"], %{"activity_status" => "working"})

    assert {:ok, unchanged} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    assert unchanged["status"] == "completed"

    RuntimeFake.update_conversation(task["conversation_id"], %{"status" => "active"})

    assert {:ok, refreshed} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    assert refreshed["status"] == "active"

    assert {:ok, listed} =
             Comma.Conversations.list(user, session, workspace["default_group_id"])

    assert Enum.find(listed, &(&1["id"] == task_id))["status"] == "active"

    RuntimeFake.update_conversation(task["conversation_id"], %{"title" => "Still active"})

    assert {:ok, still_active} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    assert still_active["status"] == "active"

    RuntimeFake.update_conversation(task["conversation_id"], %{"status" => "failed"})

    assert {:ok, failed} =
             Comma.Conversations.get(user, session, workspace["default_group_id"], task_id)

    assert failed["status"] == "failed"
  end

  test "only a Loop Task reaches clients with its loop, its Loops read once per response" do
    {user, workspace, session} = setup_user_workspace("task-loops@example.com")
    group_id = workspace["default_group_id"]
    put = &RuntimeFake.put_conversation(workspace, &1)["conversation_id"]
    cron = %{"cron" => "0 9 * * *", "timezone" => "Asia/Shanghai"}
    every = %{"every_minutes" => 360}
    events = %{"events" => "new comments on PR #12"}

    # A one-shot Task carries its command; a Task Schedule binding is no Loop.
    one_shot =
      put.(%{
        "status" => "ready_for_review",
        "updated_at" => 41_000,
        "schedule" => %{"schedule_id" => nil, "command" => "Write the report once"}
      })

    scheduled =
      put.(%{
        "status" => "ready_for_review",
        "updated_at" => 42_000,
        "schedule" => %{"schedule_id" => "sch-review", "command" => "Check the site"}
      })

    [pending, active, interval, budget, failed, ended, incidental] =
      for _ <- 1..7, do: put.(%{"status" => "active"})

    RuntimeFake.put_task_loops(workspace, %{
      pending => %{"status" => "pending", "trigger" => cron, "max_runs" => 5, "run_count" => 0},
      active => %{
        "status" => "active",
        "trigger" => cron,
        "ends_at" => 9_000_000,
        "started_at" => 1_000,
        "run_count" => 3,
        "last_run_at" => 5_000,
        "next_run_at" => 90_000
      },
      interval => %{
        "status" => "active",
        "trigger" => every,
        "started_at" => 1_000,
        "run_count" => 1,
        "last_run_at" => 3_000,
        "next_run_at" => 80_000
      },
      budget => %{
        "status" => "paused",
        "paused_by" => "budget",
        "trigger" => events,
        "stop_condition" => "PR #12 is merged",
        "started_at" => 1_000,
        "run_count" => 0,
        "next_run_at" => 70_000
      },
      failed => %{
        "status" => "failed",
        "trigger" => every,
        "started_at" => 1_000,
        "run_count" => 0
      },
      ended => %{
        "status" => "ended",
        "ended_reason" => "max_runs",
        "trigger" => every,
        "max_runs" => 2,
        "started_at" => 1_000,
        "run_count" => 2,
        "ended_at" => 7_000
      },
      # A Loop the Worker made in a plain Task makes no Loop Task.
      incidental => %{"status" => "active", "run_count" => 0}
    })

    expected = %{
      one_shot => nil,
      scheduled => nil,
      incidental => nil,
      pending => %{"state" => "pending", "cadence" => cron, "max_runs" => 5, "wake_count" => 0},
      active => %{
        "state" => "active",
        "cadence" => cron,
        "ends_at" => 9_000_000,
        "started_at" => 1_000,
        "wake_count" => 3,
        "last_wake_at" => 5_000,
        "next_run_at" => 90_000
      },
      # A timed Loop says its next run, an events Loop does not.
      interval => %{
        "state" => "active",
        "cadence" => every,
        "started_at" => 1_000,
        "wake_count" => 1,
        "last_wake_at" => 3_000,
        "next_run_at" => 80_000
      },
      budget => %{
        "state" => "paused",
        "reason" => "budget",
        "cadence" => events,
        "until" => "PR #12 is merged",
        "started_at" => 1_000,
        "wake_count" => 0
      },
      failed => %{
        "state" => "paused",
        "reason" => "failed",
        "cadence" => every,
        "started_at" => 1_000,
        "wake_count" => 0
      },
      ended => %{
        "state" => "ended",
        "reason" => "max_runs",
        "cadence" => every,
        "max_runs" => 2,
        "started_at" => 1_000,
        "wake_count" => 2,
        "ended_at" => 7_000
      }
    }

    ids = Map.keys(expected)
    loops = fn tasks -> Map.new(tasks, &{&1["id"], &1["loop"]}) end

    one_read = fn read ->
      result = read.()
      assert_received {:task_loops, read_ids}
      assert Enum.sort(read_ids) == Enum.sort(ids)
      refute_received {:task_loops, _}
      result
    end

    assert {:ok, listed} = one_read.(fn -> Comma.Conversations.list(user, session, group_id) end)

    assert {:ok, %{"data" => summaries}} =
             one_read.(fn -> Comma.Conversations.task_summaries(user, session, group_id, ids) end)

    # One Task reads its own Loop.
    one_task = fn id, read ->
      assert {:ok, task} = read.()
      assert task["loop"] == expected[id]
      refute Map.has_key?(task, "schedule")
      assert_received({:task_loops, [^id]})
    end

    for id <- ids do
      one_task.(id, fn ->
        with {:ok, pin} <- Comma.Conversations.pin_task(user, session, group_id, id),
             do: {:ok, pin["conversation"]}
      end)

      one_task.(id, fn -> Comma.Conversations.get(user, session, group_id, id) end)
      assert {:ok, preview} = Comma.Conversations.preview(user, session, group_id, id)
      refute Map.has_key?(preview, "loop")
      refute Map.has_key?(preview, "schedule")
    end

    assert {:ok, %{"data" => pins}} =
             one_read.(fn -> Comma.Conversations.list_pinned_tasks(user, session, group_id) end)

    for tasks <- [listed, summaries, Enum.map(pins, & &1["conversation"])] do
      assert loops.(tasks) == expected
      refute Enum.any?(tasks, &Map.has_key?(&1, "schedule"))
    end

    # A recurring Task's runs cannot complete it, so it offers no review.
    assert {:ok, %{"review_version" => 41_000}} =
             Comma.Conversations.get(user, session, group_id, one_shot)

    assert {:ok, read} = Comma.Conversations.get(user, session, group_id, scheduled)
    refute Map.has_key?(read, "review_version")
  end

  test "a coding Task reaches clients with its pull request, and a failed read leaves the list without" do
    {user, workspace, session} = setup_user_workspace("task-pull-requests@example.com")
    group_id = workspace["default_group_id"]
    put = &RuntimeFake.put_conversation(workspace, &1)["conversation_id"]
    coding = put.(%{"status" => "active"})
    plain = put.(%{"status" => "active"})
    url = "https://github.com/acme/api/pull/12"
    pull_request = %{"number" => 12, "state" => "merged", "url" => url}
    RuntimeFake.put_task_pull_requests(workspace, %{coding => pull_request})

    pull_requests = fn tasks ->
      for %{"id" => id} = task <- tasks,
          id in [coding, plain],
          into: %{},
          do: {id, task["pull_request"]}
    end

    assert {:ok, listed} = Comma.Conversations.list(user, session, group_id)
    assert pull_requests.(listed) == %{coding => pull_request, plain => nil}
    refute Map.has_key?(Enum.find(listed, &(&1["id"] == plain)), "pull_request")

    RuntimeFake.put_task_pull_requests(workspace, :raise)

    {result, log} =
      ExUnit.CaptureLog.with_log(fn -> Comma.Conversations.list(user, session, group_id) end)

    assert {:ok, listed} = result
    assert log =~ "task pull requests not read"

    assert pull_requests.(listed) == %{coding => nil, plain => nil}
  end

  test "a Task reaches clients with when its latest run started, when Salix keeps it" do
    {user, workspace, session} = setup_user_workspace("task-runs@example.com")
    group_id = workspace["default_group_id"]
    put = &RuntimeFake.put_conversation(workspace, &1)["conversation_id"]
    ran = put.(%{"status" => "completed", "run_started_at" => 1_700_000_000_000})
    older = put.(%{"status" => "completed"})

    assert {:ok, listed} = Comma.Conversations.list(user, session, group_id)

    assert {:ok, %{"data" => summaries}} =
             Comma.Conversations.task_summaries(user, session, group_id, [ran, older])

    for tasks <- [listed, summaries] do
      runs = Map.new(tasks, &{&1["id"], &1["run_started_at"]})
      assert runs[ran] == 1_700_000_000_000
      assert Map.has_key?(runs, older) and runs[older] == nil
    end
  end

  test "a Task reaches clients with the text of its latest Agent Message, when Salix has one" do
    {user, workspace, session} = setup_user_workspace("task-latest-text@example.com")
    group_id = workspace["default_group_id"]
    put = &RuntimeFake.put_conversation(workspace, &1)["conversation_id"]
    answered = put.(%{"status" => "active", "latest_agent_text" => "Team is the cheapest."})
    silent = put.(%{"status" => "active"})

    assert {:ok, listed} = Comma.Conversations.list(user, session, group_id)
    texts = Map.new(listed, &{&1["id"], &1["latest_agent_text"]})
    assert texts[answered] == "Team is the cheapest."
    refute Map.has_key?(Enum.find(listed, &(&1["id"] == silent)), "latest_agent_text")
  end

  test "origin_thread_preview enriches authorized owner Tasks and never leaks to restricted, guest, or cross-group callers" do
    {owner, workspace, owner_session} = setup_user_workspace("origin-owner@example.com")
    group_id = workspace["default_group_id"]
    {:ok, router_chat} = converge_assistant_chat(owner, owner_session, group_id)
    router_id = router_chat["id"]

    parent_msg_id = SalixStore.Ids.new_message_id()
    root_msg_id = SalixStore.Ids.new_message_id()

    task_id =
      RuntimeFake.put_conversation(workspace, %{
        "status" => "active",
        "source_refs" => %{
          "parent_conversation_id" => router_id,
          "parent_message_id" => parent_msg_id
        }
      })["conversation_id"]

    RuntimeFake.put_origin_thread_previews(workspace, router_id, %{
      parent_msg_id => %{
        "root_message_id" => root_msg_id,
        "preview" => "Please compare the Q4 cloud bills"
      }
    })

    # 1. Authorized workspace owner receives origin_thread_preview & origin_thread_root_message_id
    RuntimeFake.clear_origin_thread_preview_calls()
    assert {:ok, listed} = Comma.Conversations.list(owner, owner_session, group_id)
    owner_task = Enum.find(listed, &(&1["id"] == task_id))
    assert owner_task["origin_thread_preview"] == "Please compare the Q4 cloud bills"
    assert owner_task["origin_thread_root_message_id"] == root_msg_id
    refute Map.has_key?(owner_task, "_parent_conversation_id")
    refute Map.has_key?(owner_task, "_latest_message")
    assert length(RuntimeFake.origin_thread_preview_calls()) == 1

    # 2. Restricted / channel_task_panel session must NOT query or receive origin_thread_preview
    restricted_session =
      owner_session
      |> Map.put("restricted", true)
      |> Map.put("group_id", group_id)
      |> Map.put("conversation_id", task_id)

    RuntimeFake.clear_origin_thread_preview_calls()
    assert {:ok, restricted_list} = Comma.Conversations.list(owner, restricted_session, group_id)
    restricted_task = Enum.find(restricted_list, &(&1["id"] == task_id))
    refute Map.has_key?(restricted_task, "origin_thread_preview")
    refute Map.has_key?(restricted_task, "origin_thread_root_message_id")
    assert RuntimeFake.origin_thread_preview_calls() == []

    panel_session = Map.put(owner_session, "session_source", "channel_task_panel")
    RuntimeFake.clear_origin_thread_preview_calls()
    assert {:ok, panel_list} = Comma.Conversations.list(owner, panel_session, group_id)
    panel_task = Enum.find(panel_list, &(&1["id"] == task_id))
    refute Map.has_key?(panel_task, "origin_thread_preview")
    refute Map.has_key?(panel_task, "origin_thread_root_message_id")
    assert RuntimeFake.origin_thread_preview_calls() == []

    # 3. Cross-group collaboration Task reading a task with parent_conversation_id must NOT query or receive origin_thread_preview
    {guest_user, _guest_ws, _guest_sess} = setup_user_workspace("origin-guest@example.com")
    collab_group_id = SalixStore.Ids.new_group_id(workspace["salix_tenant_id"])
    collab_ws = Map.put(workspace, "default_group_id", collab_group_id)

    collab_task_id =
      RuntimeFake.put_conversation(collab_ws, %{
        "status" => "active",
        "source_refs" => %{
          "parent_conversation_id" => router_id,
          "parent_message_id" => parent_msg_id
        }
      })["conversation_id"]

    Comma.Repo.insert!(%Comma.Data.TaskCollaborator{
      id: "tcb_#{SystemsRuntime.Proc.unique_integer([:positive])}",
      workspace_id: workspace["id"],
      group_id: collab_group_id,
      conversation_id: collab_task_id,
      title: "Collab Task",
      host_user_id: owner["id"],
      user_id: guest_user["id"],
      invited_email: guest_user["email"],
      status: "active"
    })

    RuntimeFake.clear_origin_thread_preview_calls()

    assert {:ok, %{"data" => [collab_task]}} =
             Comma.Conversations.task_summaries(owner, owner_session, group_id, [collab_task_id])

    refute Map.has_key?(collab_task, "origin_thread_preview")
    refute Map.has_key?(collab_task, "origin_thread_root_message_id")
    assert RuntimeFake.origin_thread_preview_calls() == []

    # 4. Reading directly in the collaboration group scope (home_group_id != nil) must also NOT leak
    RuntimeFake.clear_origin_thread_preview_calls()

    assert {:ok, [collab_listed]} =
             Comma.Conversations.list(owner, owner_session, collab_group_id)

    refute Map.has_key?(collab_listed, "origin_thread_preview")
    refute Map.has_key?(collab_listed, "origin_thread_root_message_id")
    assert RuntimeFake.origin_thread_preview_calls() == []
  end

  test "latest_collab_message resolves live User.name without email for collab Tasks and stays absent on solo or agent-latest Tasks" do
    {host, workspace, host_session} = setup_user_workspace("collab-host@example.com")
    {teammate, _ws2, _sess2} = setup_user_workspace("collab-teammate@example.com")

    Comma.Repo.update_all(
      from(u in Comma.Data.User, where: u.id == ^teammate["id"]),
      set: [display_name: "Live Teammate Name"]
    )

    group_id = workspace["default_group_id"]
    put = &RuntimeFake.put_conversation(workspace, &1)["conversation_id"]

    # 1. Collab task with latest human message -> resolves live User.name, no email
    collab_human_id =
      put.(%{
        "status" => "active",
        "metadata" => %{
          "collaboration" => %{"host_user_id" => host["id"], "members" => [teammate["id"]]}
        },
        "latest_agent_text" => "Agent prior reply",
        "latest_message" => %{
          "actor_type" => "user",
          "seq" => 10,
          "text" => "Looks good to ship!",
          "user_id" => teammate["id"],
          "user_name" => "Stale Name"
        }
      })

    # 2. Collab task where Agent replied after human -> no latest_collab_message
    collab_agent_id =
      put.(%{
        "status" => "active",
        "metadata" => %{
          "collaboration" => %{"host_user_id" => host["id"], "members" => [teammate["id"]]}
        },
        "latest_agent_text" => "Shipped to staging.",
        "latest_message" => %{
          "actor_type" => "agent",
          "seq" => 11
        }
      })

    # 3. Solo personal task with human latest_message -> NEVER exposes latest_collab_message
    solo_human_id =
      put.(%{
        "status" => "active",
        "latest_agent_text" => "Agent reply",
        "latest_message" => %{
          "actor_type" => "user",
          "seq" => 3,
          "text" => "Personal note",
          "user_id" => host["id"],
          "user_name" => "Host"
        }
      })

    assert {:ok, listed} = Comma.Conversations.list(host, host_session, group_id)
    by_id = Map.new(listed, &{&1["id"], &1})

    collab_human = by_id[collab_human_id]

    assert collab_human["latest_collab_message"] == %{
             "text" => "Looks good to ship!",
             "user_id" => teammate["id"],
             "user_name" => "Live Teammate Name"
           }

    refute Map.has_key?(collab_human["latest_collab_message"], "email")
    refute Map.has_key?(collab_human, "_latest_message")
    refute Map.has_key?(collab_human, "latest_message")

    refute Map.has_key?(by_id[collab_agent_id], "latest_collab_message")
    refute Map.has_key?(by_id[solo_human_id], "latest_collab_message")
  end

  test "Comma conversations preserve existing billing ownership and fee-control" do
    prev_observer = SystemsRuntime.get_env(:comma_core, :fee_control_observer)
    SystemsRuntime.put_env(:comma_core, :fee_control_observer, SystemsRuntime.Proc.self())
    on_exit(fn -> restore_env(:comma_core, :fee_control_observer, prev_observer) end)

    {user, workspace, session} = setup_user_workspace("billing@example.com", issue_grant?: false)
    issue_billing_grant(workspace)
    {:ok, conversation} = converge_assistant_chat(user, session, workspace["default_group_id"])

    assert {:ok, _sent} =
             Comma.Conversations.send_message(
               user,
               session,
               workspace["default_group_id"],
               conversation["id"],
               %{
                 "client_request_id" => "req-billing",
                 "message" => %{"content" => "bill me"}
               }
             )

    settle_receive(
      {:comma_fee_control_check, %BillingCore.FeeControl.Decision{allowed?: true},
       %{
         "billing_account_id" => billing_account_id,
         "entrypoint" => "conversation_send"
       }}
    )

    assert billing_account_id == workspace["billing_account_id"]

    settle_receive({:append_group_conversation_message, group_id, _salix_id, message_attrs})
    assert group_id == workspace["default_group_id"]
    refute Map.has_key?(message_attrs["metadata"] || %{}, "billing_context")
  end

  test "restricted-session budget is consumed once per Conversation command identity" do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "budget-idempotency@example.com"})

    {:ok, session} =
      Comma.Accounts.create_session(user["id"],
        restricted: true,
        session_source: "ops_api",
        interaction_budget_remaining: 1
      )

    assert {:ok, first} = Comma.Accounts.consume_budget(session, "cnv-public:req-1")
    assert first["interaction_budget_remaining"] == 0

    assert {:ok, retry} = Comma.Accounts.consume_budget(session, "cnv-public:req-1")
    assert retry["interaction_budget_remaining"] == 0

    assert {:error, :budget_exhausted} =
             Comma.Accounts.consume_budget(session, "cnv-public:req-2")
  end

  test "restricted-session budget uses a durable PostgreSQL conditional write" do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "budget-cas@example.com"})

    {:ok, session} =
      Comma.Accounts.create_session(user["id"],
        restricted: true,
        session_source: "ops_api",
        interaction_budget_remaining: 1
      )

    assert {:ok, consumed} = Comma.Accounts.consume_budget(session, "cnv-public:req-cas")
    assert consumed["interaction_budget_remaining"] == 0

    persisted = Repo.get!(Comma.Accounts.AuthSession, session["id"])
    assert persisted.interaction_budget_remaining == 0
    assert Map.has_key?(persisted.consumed_interaction_ids, "cnv-public:req-cas")
  end

  test "concurrent restricted-session commands cannot overspend one durable credit" do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "budget-race@example.com"})

    {:ok, session} =
      Comma.Accounts.create_session(user["id"],
        restricted: true,
        session_source: "ops_api",
        interaction_budget_remaining: 1
      )

    tasks =
      Enum.map(["cnv-public:req-race-a", "cnv-public:req-race-b"], fn operation_id ->
        SystemsRuntime.Task.async(fn -> Comma.Accounts.consume_budget(session, operation_id) end)
      end)

    results = SystemsRuntime.Task.await_many(tasks, :infinity)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, :budget_exhausted}, &1)) == 1

    persisted = Repo.get!(Comma.Accounts.AuthSession, session["id"])
    assert persisted.interaction_budget_remaining == 0
    assert map_size(persisted.consumed_interaction_ids) == 1
  end

  test "normalizes legacy Bridge chat user_chat title to Comma when reading conversations" do
    {user, workspace, session} = setup_user_workspace("legacy-bridge-title@example.com")
    {:ok, ensured} = converge_assistant_chat(user, session, workspace["default_group_id"])
    salix_id = stored_salix_id(ensured)

    assert {:ok, _updated} =
             RuntimeFake.update_group_conversation(workspace, salix_id, %{
               "title" => "Bridge chat"
             })

    assert {:ok, read_back} =
             Comma.Conversations.get(
               user,
               session,
               workspace["default_group_id"],
               ensured["id"]
             )

    assert read_back["kind"] == "user_chat"
    assert read_back["title"] == "Comma"

    assert {:ok, converged_again} =
             converge_assistant_chat(user, session, workspace["default_group_id"])

    assert converged_again["title"] == "Comma"
  end

  test "Workspace group binding revision changes only with the default Group mapping" do
    {_user, workspace, _session} = setup_user_workspace("revision@example.com")
    revision = Comma.Workspaces.group_binding_revision(workspace)

    renamed =
      Map.put(workspace, "name", "Renamed") |> Map.put("updated_at", workspace["updated_at"] + 1)

    assert Comma.Workspaces.group_binding_revision(renamed) == revision

    rotated =
      Map.put(
        workspace,
        "router_agent_id",
        SalixStore.Ids.new_agent_id(workspace["default_group_id"])
      )

    assert Comma.Workspaces.group_binding_revision(rotated) == revision

    remapped =
      Map.put(
        workspace,
        "default_group_id",
        SalixStore.Ids.new_group_id(workspace["salix_tenant_id"])
      )

    refute Comma.Workspaces.group_binding_revision(remapped) == revision
  end

  defp setup_user_workspace(email, opts \\ []) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => email})
    {:ok, created} = Comma.Workspaces.create_for_user(user["id"], %{"name" => email})

    operation =
      Comma.Repo.get_by!(Comma.Data.ExternalOperation,
        operation_type: "workspace_convergence",
        owner_id: created["id"],
        generation: 1
      )

    assert {:ok, %{status: "succeeded"}} =
             Comma.Workers.WorkspaceConvergence.run(operation.operation_id)

    {:ok, workspace} = Comma.Workspaces.get(created["id"])

    if Keyword.get(opts, :issue_grant?, true) do
      issue_billing_grant(workspace)
    end

    {:ok, session} = Comma.Accounts.create_session(user["id"])
    {user, workspace, session}
  end

  defp converge_assistant_chat(user, session, group_id) do
    Comma.AssistantChats.ensure_chat(user, session, group_id)
  end

  defp stored_salix_id(conversation), do: conversation["id"]

  defp ensure_fake_s3! do
    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end
  end

  defp issue_billing_grant(%{"billing_account_id" => account_id, "id" => workspace_id}) do
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 100,
        valid_from: ~U[2026-06-17 00:00:00Z],
        expires_at:
          SystemsClock.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second),
        source_type: "manual_contract",
        source_id: "comma-core-test:#{workspace_id}",
        source_event_id: "comma-core-test:#{workspace_id}",
        idempotency_key: "comma-core-test:#{workspace_id}:2026-07"
      })

    :ok
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)
end
