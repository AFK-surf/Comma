defmodule CommaWeb.WhiteboardsTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo, Whiteboards}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  defmodule FakeSalixVfs do
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn -> %{store: %{}, conversations: %{}, read_paths: [], list_calls: 0} end,
        name: __MODULE__
      )
    end

    def reset_counters do
      Agent.update(__MODULE__, &%{&1 | read_paths: [], list_calls: 0})
    end

    def read_paths, do: Agent.get(__MODULE__, &Enum.reverse(&1.read_paths))
    def list_calls, do: Agent.get(__MODULE__, & &1.list_calls)

    def put_raw_file(group_id, path, bytes) do
      Agent.update(__MODULE__, fn state ->
        group_files = Map.get(state.store, group_id, %{})
        %{state | store: Map.put(state.store, group_id, Map.put(group_files, path, bytes))}
      end)
    end

    def get_raw_file(group_id, path) do
      Agent.get(__MODULE__, &get_in(&1.store, [group_id, path]))
    end

    def put_conversation(group_id, conversation_id, attrs) do
      Agent.update(__MODULE__, fn state ->
        group_convs = Map.get(state.conversations, group_id, %{})

        conv =
          Map.merge(
            %{
              "conversation_id" => conversation_id,
              "group_id" => group_id,
              "kind" => "agent_task"
            },
            attrs
          )

        %{
          state
          | conversations:
              Map.put(state.conversations, group_id, Map.put(group_convs, conversation_id, conv))
        }
      end)
    end

    def resolve_workspace_scope(workspace) when is_map(workspace), do: {:ok, workspace}

    def get_group_conversation(workspace, conversation_id) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.conversations, [group_id, conversation_id]) do
          %{} = conv -> {:ok, conv}
          nil -> {:error, :not_found}
        end
      end)
    end

    def list_agent_files(workspace, dir, opts) do
      group_id = workspace["default_group_id"]
      limit = Keyword.get(opts, :limit, 100)

      Agent.get_and_update(__MODULE__, fn state ->
        files =
          state.store
          |> Map.get(group_id, %{})
          |> Enum.filter(fn {path, _bytes} -> String.starts_with?(path, dir) end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.take(limit)
          |> Enum.map(fn {path, bytes} ->
            %{
              "path" => path,
              "size" => byte_size(bytes),
              "hash" => Whiteboards.revision_for(bytes)
            }
          end)

        {{:ok, %{"files" => files, "next_cursor" => nil}},
         %{state | list_calls: state.list_calls + 1}}
      end)
    end

    def read_agent_file(workspace, path, max_bytes) do
      group_id = workspace["default_group_id"]

      Agent.get_and_update(__MODULE__, fn state ->
        result =
          case get_in(state.store, [group_id, path]) do
            bytes when is_binary(bytes) and byte_size(bytes) <= max_bytes -> {:ok, bytes}
            bytes when is_binary(bytes) -> {:error, :too_large}
            nil -> {:error, :not_found}
          end

        {result, %{state | read_paths: [path | state.read_paths]}}
      end)
    end

    def write_agent_file(workspace, path, bytes) do
      group_id = workspace["default_group_id"]

      Agent.update(__MODULE__, fn state ->
        group_files = Map.get(state.store, group_id, %{})
        %{state | store: Map.put(state.store, group_id, Map.put(group_files, path, bytes))}
      end)

      {:ok, %{"path" => path, "size" => byte_size(bytes)}}
    end

    def agent_file_ref(workspace, path) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.store, [group_id, path]) do
          bytes when is_binary(bytes) ->
            {:ok,
             %{
               agent_id: "agt_router_#{group_id}",
               ref: %{"size" => byte_size(bytes), "path" => path}
             }}

          nil ->
            {:error, :not_found}
        end
      end)
    end

    def stream_agent_blob(workspace, _agent_id, %{"path" => path}, _range) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.store, [group_id, path]) do
          bytes when is_binary(bytes) -> {:ok, [bytes], byte_size(bytes)}
          nil -> {:error, :not_found}
        end
      end)
    end

    def write_agent_file_stream(workspace, path, stream) do
      try do
        bytes = Enum.into(stream, <<>>)
        write_agent_file(workspace, path, bytes)
      rescue
        err in ArgumentError -> {:error, err}
      end
    end

    def write_agent_file_conditional(workspace, path, bytes, opts) do
      group_id = workspace["default_group_id"]
      if_match = Keyword.get(opts, :if_match)

      Agent.get_and_update(__MODULE__, fn state ->
        group_files = Map.get(state.store, group_id, %{})
        current = Map.get(group_files, path)

        case if_match do
          "none" ->
            if is_nil(current) do
              next_store = Map.put(state.store, group_id, Map.put(group_files, path, bytes))
              {{:ok, %{"path" => path, "size" => byte_size(bytes)}}, %{state | store: next_store}}
            else
              {{:error, :conflict}, state}
            end

          "*" ->
            next_store = Map.put(state.store, group_id, Map.put(group_files, path, bytes))
            {{:ok, %{"path" => path, "size" => byte_size(bytes)}}, %{state | store: next_store}}

          expected when is_binary(expected) and expected != "" ->
            if is_binary(current) and Whiteboards.revision_for(current) == expected do
              next_store = Map.put(state.store, group_id, Map.put(group_files, path, bytes))
              {{:ok, %{"path" => path, "size" => byte_size(bytes)}}, %{state | store: next_store}}
            else
              {{:error, :conflict}, state}
            end

          _ ->
            {{:error, :precondition_required}, state}
        end
      end)
    end

    def delete_agent_file(workspace, path, _opts) do
      group_id = workspace["default_group_id"]

      Agent.get_and_update(__MODULE__, fn state ->
        group_files = Map.get(state.store, group_id, %{})

        if Map.has_key?(group_files, path) do
          next_store = Map.put(state.store, group_id, Map.delete(group_files, path))
          {{:ok, %{"deleted" => true}}, %{state | store: next_store}}
        else
          {{:error, :not_found}, state}
        end
      end)
    end
  end

  defmodule FakeGroupDirectory do
    def get_group(group_id),
      do: {:ok, %{"group_id" => group_id, "router_agent_id" => "agt_router_#{group_id}"}}
  end

  defmodule FakeHostedModelPolicy do
    @behaviour SalixAgent.HostedModelPolicy
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{"mode" => "unrestricted"} end, name: __MODULE__)
    end

    def set_policy(policy), do: Agent.update(__MODULE__, fn _ -> policy end)

    @impl true
    def policy(_account_id), do: {:ok, Agent.get(__MODULE__, & &1)}
  end

  defmodule FakeMediaResolver do
    @behaviour SalixAgent.MediaResolver
    use Agent

    @default_image_config %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "https://image.example.test"}
    }

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> {:ok, %{"image_config" => @default_image_config}} end,
        name: __MODULE__
      )
    end

    def set_result(result), do: Agent.update(__MODULE__, fn _ -> result end)
    def default_image_config, do: @default_image_config

    @impl true
    def resolve(_agent_id), do: Agent.get(__MODULE__, & &1)
  end

  defmodule FakeGroupContext do
    @behaviour SalixAgent.GroupContext
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn -> %{"billing_owner" => %{"billing_account_id" => "acct_wb_test"}} end,
        name: __MODULE__
      )
    end

    @impl true
    def list(_tenant_id), do: []

    @impl true
    def get(_group_id, _tenant_id), do: {:ok, Agent.get(__MODULE__, & &1)}
  end

  defmodule FakeImageOpRunner do
    use Agent

    @png_bytes <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8,
                 6, 0, 0, 0, 31, 21, 196, 137>>

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn ->
          %{
            calls: [],
            reply: {:ok, %{b64: Base.encode64(@png_bytes), mime_type: "image/png"}}
          }
        end,
        name: __MODULE__
      )
    end

    def png_bytes, do: @png_bytes
    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
    def reset_calls, do: Agent.update(__MODULE__, &%{&1 | calls: []})
    def set_reply(reply), do: Agent.update(__MODULE__, &%{&1 | reply: reply})

    def generate_image(prompt, opts, identity) do
      Agent.get_and_update(__MODULE__, fn state ->
        call = %{prompt: prompt, opts: opts, identity: identity}
        {state.reply, %{state | calls: [call | state.calls]}}
      end)
    end
  end

  defmodule ImageBilling do
    def acquire(request) do
      case SystemsRuntime.get_env(:comma_web, :test_image_billing) do
        nil -> {:ok, %{id: request.idempotency_key}}
        callback -> callback.(request)
      end
    end

    def settle(%{observer: observer, id: id}, quantity) do
      send(observer, {:settle_image, id, quantity})
      :ok
    end

    def settle(_job, _quantity), do: :ok

    def fail(%{observer: observer, id: id}) do
      send(observer, {:release_image, id})
      :ok
    end

    def fail(_job), do: :ok
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)

    start_supervised!(FakeSalixVfs)
    start_supervised!(FakeHostedModelPolicy)
    start_supervised!(FakeMediaResolver)
    start_supervised!(FakeGroupContext)
    start_supervised!(FakeImageOpRunner)

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_dir = SystemsRuntime.get_env(:comma_web, :whiteboard_group_directory)
    prev_runner = SystemsRuntime.get_env(:comma_web, :whiteboard_image_op_runner)
    prev_ffmpeg = SystemsRuntime.get_env(:comma_web, :whiteboard_ffmpeg_path)
    prev_normalizer = SystemsRuntime.get_env(:comma_web, :whiteboard_media_normalizer)
    prev_policy = SystemsRuntime.get_env(:salix_agent, :hosted_model_policy_mod)
    prev_media = SystemsRuntime.get_env(:salix_agent, :media_resolver)
    prev_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    prev_billing = SystemsRuntime.get_env(:salix_agent, :media_billing_mod)

    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixVfs)
    SystemsRuntime.put_env(:comma_web, :whiteboard_group_directory, FakeGroupDirectory)
    SystemsRuntime.put_env(:comma_web, :whiteboard_image_op_runner, FakeImageOpRunner)
    SystemsRuntime.delete_env(:comma_web, :whiteboard_ffmpeg_path)
    SystemsRuntime.delete_env(:comma_web, :whiteboard_media_normalizer)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, FakeHostedModelPolicy)
    SystemsRuntime.put_env(:salix_agent, :media_resolver, FakeMediaResolver)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, FakeGroupContext)
    SystemsRuntime.put_env(:salix_agent, :media_billing_mod, ImageBilling)

    on_exit(fn ->
      restore_env(:comma_core, :salix_client, prev_salix)
      restore_env(:comma_web, :whiteboard_group_directory, prev_dir)
      restore_env(:comma_web, :whiteboard_image_op_runner, prev_runner)
      restore_env(:comma_web, :whiteboard_ffmpeg_path, prev_ffmpeg)
      restore_env(:comma_web, :whiteboard_media_normalizer, prev_normalizer)
      restore_env(:salix_agent, :hosted_model_policy_mod, prev_policy)
      restore_env(:salix_agent, :media_resolver, prev_media)
      restore_env(:salix_agent, :group_context_mod, prev_group_ctx)
      restore_env(:salix_agent, :media_billing_mod, prev_billing)
      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    {owner_user, owner_session} = user!()
    {viewer_user, viewer_session} = user!()
    {member_user, member_session} = user!()
    {_outsider_user, outsider_session} = user!()

    workspace = workspace!(owner_user)
    member!(workspace, viewer_user, "viewer")
    member!(workspace, member_user, "member")

    %{
      workspace: workspace,
      group_id: workspace.salix_group_id,
      owner_user: owner_user,
      owner: owner_session,
      viewer: viewer_session,
      member: member_session,
      outsider: outsider_session
    }
  end

  defp restore_env(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore_env(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp valid_upload_path(name \\ "cloak.png"),
    do: "/uploads/ABCDEFGHIJKLMNOPQRSTUV-#{name}"

  defp sample_board(id, overrides \\ %{}) do
    Map.merge(
      %{
        "schema_version" => 1,
        "id" => id,
        "title" => "白板",
        "conversation_id" => "cnv1_home",
        "created_at_ms" => 1_798_218_202_000,
        "updated_at_ms" => 1_798_218_202_000,
        "camera" => %{"x" => 0.0, "y" => 0.0, "zoom" => 1.0},
        "nodes" => [
          %{
            "id" => "n_01",
            "kind" => "image",
            "title" => "斗篷外套-奶白色柔和版",
            "x" => 120.0,
            "y" => 80.0,
            "w" => 420.0,
            "h" => 420.0,
            "natural_w" => 2048,
            "natural_h" => 2048,
            "z_index" => 1,
            "locked" => false,
            "asset" => %{"file_path" => valid_upload_path(), "mime_type" => "image/png"},
            "crop" => %{"u0" => 0.0, "v0" => 0.0, "u1" => 1.0, "v1" => 1.0},
            "pending_task" => nil,
            "updated_at_ms" => 1_798_218_202_000
          }
        ]
      },
      overrides
    )
  end

  test "board CRUD enforces real auth boundaries (unauth 401, outsider 404, viewer read-only 403, member/owner rw)",
       ctx do
    list_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards"
    board_url = "#{list_url}/wb_auth_01"
    board = sample_board("wb_auth_01")

    # Unauthenticated -> 401
    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:get, list_url, retry: false)

    # Outsider -> 404
    assert %{status: 404} = request(:get, list_url, ctx.outsider)
    assert %{status: 404} = request(:put, board_url, ctx.outsider, json: %{"board" => board})

    # Empty list -> 200 {"whiteboards": [], "next_cursor": nil}
    assert %{status: 200, body: %{"whiteboards" => [], "next_cursor" => nil}} =
             request(:get, list_url, ctx.owner)

    assert %{status: 200, body: %{"whiteboards" => [], "next_cursor" => nil}} =
             request(:get, list_url, ctx.viewer)

    # Viewer cannot PUT or DELETE -> 403
    assert %{status: 403} =
             request(:put, board_url, ctx.viewer,
               json: %{"board" => board},
               headers: [{"if-match", ~s("none")}]
             )

    assert %{status: 403} = request(:delete, board_url, ctx.viewer)

    # Missing If-Match -> 428 Precondition Required
    missing_if_match = request(:put, board_url, ctx.owner, json: %{"board" => board})
    assert missing_if_match.status == 428
    assert missing_if_match.body["error"] == "precondition_required"
    assert missing_if_match.body["message"] == "If-Match header is required"

    # Owner PUT with If-Match: "none" -> 200 with 64-hex ETag
    resp =
      request(:put, board_url, ctx.owner,
        json: %{"board" => board},
        headers: [{"if-match", ~s("none")}]
      )

    assert resp.status == 200
    rev = resp.body["revision"]
    assert rev =~ ~r/\A[0-9a-f]{64}\z/
    assert header(resp, "etag") == ~s("#{rev}")

    # Second create with If-Match: "none" -> 412 with current board & 64-hex revision
    dup_create =
      request(:put, board_url, ctx.owner,
        json: %{"board" => board},
        headers: [{"if-match", ~s("none")}]
      )

    assert dup_create.status == 412
    assert dup_create.body["error"] == "revision_conflict"
    assert dup_create.body["revision"] == rev
    assert dup_create.body["board"] == board

    # Viewer can GET board and list (in 1 single VFS read of _index.json)
    get_resp = request(:get, board_url, ctx.viewer)
    assert get_resp.status == 200
    assert get_resp.body["revision"] == rev
    assert header(get_resp, "etag") == ~s("#{rev}")

    FakeSalixVfs.reset_counters()

    assert %{
             status: 200,
             body: %{
               "whiteboards" => [%{"id" => "wb_auth_01", "revision" => ^rev}],
               "next_cursor" => nil
             }
           } = request(:get, list_url, ctx.viewer)

    assert FakeSalixVfs.read_paths() == ["/whiteboards/_index.json"]
    assert FakeSalixVfs.list_calls() == 0

    # Member can update with matching If-Match, and delete
    updated = sample_board("wb_auth_01", %{"title" => "Member Edit"})

    put_resp =
      request(:put, board_url, ctx.member,
        json: %{"board" => updated},
        headers: [{"if-match", ~s("#{rev}")}]
      )

    assert put_resp.status == 200
    assert put_resp.body["revision"] != rev
    assert put_resp.body["revision"] =~ ~r/\A[0-9a-f]{64}\z/

    # Stale If-Match returns 412 with current revision & board
    conflict_resp =
      request(:put, board_url, ctx.owner,
        json: %{"board" => board},
        headers: [{"if-match", ~s("#{rev}")}]
      )

    assert conflict_resp.status == 412
    assert conflict_resp.body["error"] == "revision_conflict"
    assert conflict_resp.body["revision"] == put_resp.body["revision"]
    assert conflict_resp.body["board"]["title"] == "Member Edit"

    # Delete is idempotent -> 200 {"deleted": true} and removes board from _index.json
    assert %{status: 200, body: %{"deleted" => true}} = request(:delete, board_url, ctx.owner)
    assert %{status: 404} = request(:get, board_url, ctx.owner)
    assert %{status: 200, body: %{"deleted" => true}} = request(:delete, board_url, ctx.owner)

    assert %{status: 200, body: %{"whiteboards" => [], "next_cursor" => nil}} =
             request(:get, list_url, ctx.owner)
  end

  test "GET /whiteboards supports O(1) _index.json read and limit/cursor pagination over >100 boards",
       ctx do
    list_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards"

    boards_map =
      for i <- 1..110, into: %{} do
        id = "wb_http_" <> String.pad_leading(Integer.to_string(i), 3, "0")

        {id,
         %{
           "id" => id,
           "title" => "HTTP Board #{i}",
           "conversation_id" => "cnv1_home",
           "node_count" => 1,
           "updated_at_ms" => 1_798_000_000_000 + i,
           "revision" => String.duplicate("b", 64)
         }}
      end

    FakeSalixVfs.put_raw_file(
      ctx.group_id,
      Whiteboards.index_path(),
      Jason.encode!(%{"schema_version" => 1, "boards" => boards_map})
    )

    FakeSalixVfs.reset_counters()

    page1 = request(:get, "#{list_url}?limit=60", ctx.owner)
    assert page1.status == 200
    assert length(page1.body["whiteboards"]) == 60
    assert is_binary(page1.body["next_cursor"])

    page2 =
      request(:get, "#{list_url}?limit=60&cursor=#{page1.body["next_cursor"]}", ctx.owner)

    assert page2.status == 200
    assert length(page2.body["whiteboards"]) == 50
    assert page2.body["next_cursor"] == nil

    all_ids = Enum.map(page1.body["whiteboards"] ++ page2.body["whiteboards"], & &1["id"])
    assert length(all_ids) == 110
    assert length(Enum.uniq(all_ids)) == 110
    assert FakeSalixVfs.read_paths() == ["/whiteboards/_index.json", "/whiteboards/_index.json"]
    assert FakeSalixVfs.list_calls() == 0
  end

  test "standard (personal) workspace supports full whiteboard CRUD", %{
    owner_user: owner_user,
    owner: owner_session
  } do
    personal_ws = workspace!(owner_user, "standard")
    list_url = "/v1/comma/groups/#{personal_ws.salix_group_id}/whiteboards"
    board_url = "#{list_url}/wb_personal_01"
    board = sample_board("wb_personal_01")

    assert %{status: 200, body: %{"whiteboards" => [], "next_cursor" => nil}} =
             request(:get, list_url, owner_session)

    put_resp =
      request(:put, board_url, owner_session,
        json: %{"board" => board},
        headers: [{"if-match", ~s("none")}]
      )

    assert put_resp.status == 200
    assert %{status: 200, body: %{"board" => ^board}} = request(:get, board_url, owner_session)
  end

  test "restricted sessions are rejected with 403 on all whiteboard read, write, and delete routes",
       ctx do
    {:ok, restricted_session} =
      Accounts.create_session(ctx.owner_user["id"],
        restricted: true,
        session_source: "ops_api"
      )

    list_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards"
    board_url = "#{list_url}/wb_restricted_01"
    board = sample_board("wb_restricted_01")

    assert %{status: 200} =
             request(:put, board_url, ctx.owner,
               json: %{"board" => board},
               headers: [{"if-match", ~s("none")}]
             )

    assert %{status: 403} = request(:get, list_url, restricted_session)
    assert %{status: 403} = request(:get, board_url, restricted_session)

    assert %{status: 403} =
             request(:put, board_url, restricted_session,
               json: %{"board" => board},
               headers: [{"if-match", ~s("none")}]
             )

    assert %{status: 403} = request(:delete, board_url, restricted_session)
  end

  test "image-ops enforces auth, agent_task ownership, parameter validation, and source file limits",
       ctx do
    task_id = Ids.new_conversation_id()
    chat_id = Ids.new_conversation_id()
    other_ws = workspace!(ctx.owner_user)
    other_task_id = Ids.new_conversation_id()

    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})
    FakeSalixVfs.put_conversation(ctx.group_id, chat_id, %{"kind" => "user_chat"})

    FakeSalixVfs.put_conversation(other_ws.salix_group_id, other_task_id, %{
      "kind" => "agent_task"
    })

    upload_path = valid_upload_path("cloak.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())

    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_imgop_01/image-ops"

    base = %{
      "client_request_id" => "wb-op-req-1",
      "task_conversation_id" => task_id,
      "action" => "remove_bg",
      "source_node_id" => "n_01",
      "source_file_path" => upload_path,
      "source_title" => "Cloak"
    }

    # Unauthenticated -> 401
    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:post, url, json: base, retry: false)

    # Viewer -> 403
    assert %{status: 403} = request(:post, url, ctx.viewer, json: base)

    # Outsider -> 404
    assert %{status: 404} = request(:post, url, ctx.outsider, json: base)

    # Restricted session -> 403
    {:ok, restricted_session} =
      Accounts.create_session(ctx.owner_user["id"],
        restricted: true,
        session_source: "ops_api"
      )

    assert %{status: 403} = request(:post, url, restricted_session, json: base)

    # Non-agent_task (user_chat) -> 404
    assert %{status: 404} =
             request(:post, url, ctx.owner, json: Map.put(base, "task_conversation_id", chat_id))

    # Unknown conversation -> 404
    assert %{status: 404} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "task_conversation_id", Ids.new_conversation_id())
             )

    # Task from another workspace -> 404
    assert %{status: 404} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "task_conversation_id", other_task_id)
             )

    # Parameter validation -> 400
    assert %{status: 400} =
             request(
               :post,
               "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/_index/image-ops",
               ctx.owner,
               json: base
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "client_request_id", ""))

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "task_conversation_id", "   "))

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "action", "quick_edit"))

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.merge(base, %{"action" => "quick_edit", "prompt" => "   "})
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "action", "invalid_action"))

    split_res =
      request(:post, url, ctx.owner,
        json: Map.merge(base, %{"client_request_id" => "req_split_1", "action" => "split_layers"})
      )

    assert split_res.status == 200
    assert split_res.body["action"] == "split_layers"
    assert split_res.body["mime_type"] == "image/png"
    assert String.ends_with?(split_res.body["name"], "-layer-foreground.png")

    assert [
             %{
               "label" => "foreground",
               "file_path" => fg_path,
               "mime_type" => "image/png",
               "name" => fg_name,
               "size" => fg_size
             },
             %{
               "label" => "background",
               "file_path" => bg_path,
               "mime_type" => "image/png",
               "name" => bg_name,
               "size" => bg_size
             }
           ] = split_res.body["layers"]

    assert fg_path == split_res.body["file_path"]
    assert fg_name == split_res.body["name"]
    assert fg_size == split_res.body["size"]
    assert String.ends_with?(bg_name, "-layer-background.png")
    assert bg_path != fg_path
    assert bg_size > 0
    assert String.starts_with?(fg_path, "/uploads/")
    assert String.starts_with?(bg_path, "/uploads/")

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "source_node_id", ""))

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", "/etc/passwd")
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", valid_upload_path("notes.txt"))
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_title", String.duplicate("a", 257))
             )

    # Missing source file -> 404
    assert %{status: 404} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", valid_upload_path("missing.png"))
             )

    # Oversized source file -> 413
    oversized_path = valid_upload_path("huge.png")

    FakeSalixVfs.put_raw_file(
      ctx.group_id,
      oversized_path,
      :binary.copy("x", Comma.GroupFiles.max_upload_bytes() + 1)
    )

    assert %{status: 413} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", oversized_path)
             )

    # Non-owner workspace member (writer) with valid agent_task -> 200
    member_resp = request(:post, url, ctx.member, json: base)
    assert member_resp.status == 200
    assert member_resp.body["action"] == "remove_bg"
    assert member_resp.body["task_conversation_id"] == task_id
  end

  test "image-ops enforces hosted model plan policy (403) and unconfigured media (503)", ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    upload_path = valid_upload_path("policy.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())

    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_policy_01/image-ops"

    payload = %{
      "client_request_id" => "wb-op-policy-1",
      "task_conversation_id" => task_id,
      "action" => "remove_bg",
      "source_node_id" => "n_01",
      "source_file_path" => upload_path
    }

    # Restricted plan + platform credential -> 403 image_not_in_plan
    FakeHostedModelPolicy.set_policy(%{"mode" => "restricted", "allowed_models" => []})
    resp = request(:post, url, ctx.owner, json: payload)
    assert resp.status == 403
    assert resp.body["error"] == "image_not_in_plan"
    assert is_binary(resp.body["message"])

    # Restricted plan + tenant credential -> 200 allowed
    tenant_cfg = Map.put(FakeMediaResolver.default_image_config(), "credential_scope", "tenant")
    FakeMediaResolver.set_result({:ok, %{"image_config" => tenant_cfg}})
    tenant_resp = request(:post, url, ctx.owner, json: payload)
    assert tenant_resp.status == 200

    # Unrestricted plan + unconfigured media -> 503 image_unconfigured
    FakeHostedModelPolicy.set_policy(%{"mode" => "unrestricted"})
    FakeMediaResolver.set_result({:ok, nil})
    unconf_resp = request(:post, url, ctx.owner, json: payload)
    assert unconf_resp.status == 503
    assert unconf_resp.body["error"] == "image_unconfigured"
    assert is_binary(unconf_resp.body["message"])
  end

  test "image-ops runs remove_bg (format png) and upscale, stores to GroupFiles, and handles concurrent calls",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    upload_path = valid_upload_path("cloak.png")
    source_bytes = FakeImageOpRunner.png_bytes()
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, source_bytes)

    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_ops_01/image-ops"

    FakeImageOpRunner.reset_calls()

    # Concurrent remove_bg + upscale on the same board and task (no shared lock)
    t1 =
      Task.async(fn ->
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-concurrent-1",
            "task_conversation_id" => task_id,
            "action" => "remove_bg",
            "source_node_id" => "n_01",
            "source_file_path" => upload_path,
            "source_title" => "Cloak Coat"
          }
        )
      end)

    t2 =
      Task.async(fn ->
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-concurrent-2",
            "task_conversation_id" => task_id,
            "action" => "upscale",
            "source_node_id" => "n_02",
            "source_file_path" => upload_path,
            "source_title" => "Cloak Coat"
          }
        )
      end)

    [r1, r2] = Task.await_many([t1, t2], :infinity)

    assert r1.status == 200
    assert r1.body["action"] == "remove_bg"
    assert r1.body["mime_type"] == "image/png"
    assert r1.body["name"] == "Cloak-Coat-remove-bg.png"
    assert r1.body["size"] == byte_size(FakeImageOpRunner.png_bytes())
    assert r1.body["source_node_id"] == "n_01"
    assert r1.body["task_conversation_id"] == task_id
    assert r1.body["natural_w"] == 1
    assert r1.body["natural_h"] == 1
    assert Whiteboards.valid_upload_path?(r1.body["file_path"])

    assert FakeSalixVfs.get_raw_file(ctx.group_id, r1.body["file_path"]) ==
             FakeImageOpRunner.png_bytes()

    assert r2.status == 200
    assert r2.body["action"] == "upscale"
    assert r2.body["mime_type"] == "image/png"
    assert r2.body["name"] == "Cloak-Coat-upscale.png"
    assert r2.body["size"] == byte_size(FakeImageOpRunner.png_bytes())
    assert r2.body["natural_w"] == 1
    assert r2.body["natural_h"] == 1
    assert r2.body["source_node_id"] == "n_02"
    assert r2.body["task_conversation_id"] == task_id
    assert Whiteboards.valid_upload_path?(r2.body["file_path"])
    assert r1.body["file_path"] != r2.body["file_path"]

    assert FakeSalixVfs.get_raw_file(ctx.group_id, r2.body["file_path"]) ==
             FakeImageOpRunner.png_bytes()

    calls = FakeImageOpRunner.calls()
    assert length(calls) == 2

    for call <- calls do
      assert Keyword.get(call.opts, :format) == "png"
      assert Keyword.get(call.opts, :allow_api_key) == true
      assert Keyword.get(call.opts, :entrypoint) == "whiteboard_image_op"

      assert [%{data: ^source_bytes, mime_type: "image/png"}] =
               Keyword.get(call.opts, :input_images)

      assert call.identity[:agent_id] == ctx.workspace.salix_router_agent_id
      assert call.identity[:billing_context]["billing_account_id"] == "acct_wb_test"
      assert call.identity[:billing_context]["entrypoint"] == "whiteboard_image_op"
    end

    # Silent quick_edit passes user prompt directly to hosted runner and broadcasts reading -> working -> done
    topic = Whiteboards.pubsub_topic(ctx.group_id, "wb_ops_01")
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)
    FakeImageOpRunner.reset_calls()

    qe_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-quick-edit-1",
          "task_conversation_id" => task_id,
          "action" => "quick_edit",
          "prompt" => "Replace background with dusk skyline",
          "source_node_id" => "n_01",
          "node_id" => "n_qe_placeholder",
          "source_file_path" => upload_path,
          "source_title" => "Cloak Coat"
        }
      )

    assert qe_resp.status == 200
    assert qe_resp.body["action"] == "quick_edit"
    assert qe_resp.body["name"] == "Cloak-Coat-quick-edit.png"

    assert [%{prompt: qe_prompt, opts: qe_opts}] = FakeImageOpRunner.calls()
    assert qe_prompt =~ "Replace background with dusk skyline"
    assert [%{data: ^source_bytes, mime_type: "image/png"}] = Keyword.get(qe_opts, :input_images)
    assert Keyword.get(qe_opts, :aspect_ratio) == "1:1"
    assert Keyword.get(qe_opts, :input_fidelity) == "high"

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "wb-op-quick-edit-1",
                       "seq" => 1,
                       "phase" => "reading",
                       "node_id" => "n_qe_placeholder"
                     }}

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "wb-op-quick-edit-1",
                       "seq" => 2,
                       "phase" => "working",
                       "worker" => %{"kind" => "image_model", "label" => "gpt-image-1"}
                     }}

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "wb-op-quick-edit-1",
                       "seq" => 3,
                       "phase" => "done"
                     }}
  end

  test "parse_image_dimensions derives aspect_ratio and OpenAI size for portrait PNG (1122x1402)" do
    portrait_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1122::32, 1402::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    assert {:ok, 1122, 1402} = CommaWeb.Whiteboards.parse_image_dimensions(portrait_png)
    assert CommaWeb.Whiteboards.aspect_ratio_for_dimensions(1122, 1402) == "4:5"
    assert CommaWeb.Whiteboards.openai_size_for_dimensions(1122, 1402) == "1024x1536"

    landscape_gif = <<"GIF89a", 1600::little-16, 900::little-16, 0, 0, 0>>
    assert {:ok, 1600, 900} = CommaWeb.Whiteboards.parse_image_dimensions(landscape_gif)
    assert CommaWeb.Whiteboards.aspect_ratio_for_dimensions(1600, 900) == "16:9"
    assert CommaWeb.Whiteboards.openai_size_for_dimensions(1600, 900) == "1536x1024"
  end

  test "image-ops sends OpenAI transparent/high-fidelity options and portrait dimensions for gpt-image-1 and gpt-image-1.5",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    portrait_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1122::32, 1402::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    upload_path = valid_upload_path("portrait.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, portrait_png)
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_openai_bg/image-ops"

    for model <- ["gpt-image-1", "gpt-image-1.5"] do
      FakeMediaResolver.set_result(
        {:ok,
         %{
           "image_config" => %{
             "provider" => "openai",
             "model" => model,
             "credential_scope" => "platform",
             "provider_config" => %{"base_url" => "https://image.example.test"}
           }
         }}
      )

      FakeImageOpRunner.reset_calls()

      resp =
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-openai-rmbg-#{model}",
            "task_conversation_id" => task_id,
            "action" => "remove_bg",
            "source_node_id" => "n_01",
            "source_file_path" => upload_path
          }
        )

      assert resp.status == 200
      assert [%{opts: opts}] = FakeImageOpRunner.calls()
      assert Keyword.get(opts, :background) == "transparent"
      assert Keyword.get(opts, :input_fidelity) == "high"
      assert Keyword.get(opts, :size) == "1024x1536"
      assert Keyword.get(opts, :aspect_ratio) == "4:5"
      assert [%{data: ^portrait_png, mime_type: "image/png"}] = Keyword.get(opts, :input_images)

      assert FakeSalixVfs.get_raw_file(ctx.group_id, resp.body["file_path"]) ==
               FakeImageOpRunner.png_bytes()
    end
  end

  test "image-ops routes per-action image_ops_config, passes Gemini 2K on upscale, splits layer configs, and enforces tenant isolation under restricted plans",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    portrait_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1122::32, 1402::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    upload_path = valid_upload_path("routing-src.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, portrait_png)
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_op_routing/image-ops"

    openai_default = %{
      "provider" => "openai",
      "model" => "gpt-image-1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "https://openai.example.test/v1"}
    }

    gemini_fast = %{
      "provider" => "gemini",
      "model" => "nano-banana-2.1",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "https://gemini.example.test/v1beta"}
    }

    FakeMediaResolver.set_result(
      {:ok,
       %{
         "image_config" => openai_default,
         "image_ops_config" => %{
           "quick_edit" => gemini_fast,
           "upscale" => gemini_fast,
           "split_layers_background" => gemini_fast
         }
       }}
    )

    # 1. quick_edit routes to Gemini override while remove_bg falls back to OpenAI image_config
    FakeImageOpRunner.reset_calls()

    qe_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-qe",
          "task_conversation_id" => task_id,
          "action" => "quick_edit",
          "prompt" => "Change lighting to golden hour",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert qe_resp.status == 200
    assert [%{opts: qe_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(qe_opts, :config) == gemini_fast
    assert Keyword.get(qe_opts, :aspect_ratio) == "4:5"
    refute Keyword.has_key?(qe_opts, :size)
    refute Keyword.has_key?(qe_opts, :image_size)

    # 2. upscale on Gemini requests image_size: "4K" for >1024px sources and "2K" for <=1024px,
    # verifies enlarged output, and rejects shrunken/unchanged output without storing
    enlarged_4k_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 2244::32, 2804::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(enlarged_4k_png), mime_type: "image/png"}}
    )

    FakeImageOpRunner.reset_calls()

    up_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-up",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert up_resp.status == 200
    assert [%{opts: up_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(up_opts, :config) == gemini_fast
    assert Keyword.get(up_opts, :image_size) == "4K"
    refute Keyword.has_key?(up_opts, :size)
    assert FakeSalixVfs.get_raw_file(ctx.group_id, up_resp.body["file_path"]) == enlarged_4k_png

    # Smaller output from Gemini upscale fails and does not store a file
    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(FakeImageOpRunner.png_bytes()), mime_type: "image/png"}}
    )

    FakeImageOpRunner.reset_calls()

    shrunk_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-up-shrunk",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert shrunk_resp.status == 503
    assert shrunk_resp.body["error"] == "image_op_failed"

    # Mixed dimension change (wider but shorter: 2048x512 vs 1122x1402) also fails without storing
    mixed_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 2048::32, 512::32, 8, 6, 0, 0, 0, 0,
        0, 0, 0>>

    FakeImageOpRunner.set_reply({:ok, %{b64: Base.encode64(mixed_png), mime_type: "image/png"}})
    FakeImageOpRunner.reset_calls()

    mixed_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-up-mixed",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert mixed_resp.status == 503
    assert mixed_resp.body["error"] == "image_op_failed"

    small_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 512::32, 512::32, 8, 6, 0, 0, 0, 0,
        0, 0, 0>>

    enlarged_2k_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1024::32, 1024::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    small_path = valid_upload_path("routing-small.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, small_path, small_png)

    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(enlarged_2k_png), mime_type: "image/png"}}
    )

    FakeImageOpRunner.reset_calls()

    up_small_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-up-small",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => small_path
        }
      )

    assert up_small_resp.status == 200
    assert [%{opts: up_small_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(up_small_opts, :image_size) == "2K"

    # Restore default runner reply for subsequent assertions
    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(FakeImageOpRunner.png_bytes()), mime_type: "image/png"}}
    )

    # Already >= 4K source fails pre-dispatch with 400 and zero paid runner calls
    large_4k_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 4096::32, 4096::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    large_4k_path = valid_upload_path("routing-4k.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, large_4k_path, large_4k_png)
    FakeImageOpRunner.reset_calls()

    up_4k_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-up-4k",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => large_4k_path
        }
      )

    assert up_4k_resp.status == 400
    assert FakeImageOpRunner.calls() == []

    # 3. remove_bg falls back to OpenAI default
    FakeImageOpRunner.reset_calls()

    rm_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-rmbg",
          "task_conversation_id" => task_id,
          "action" => "remove_bg",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert rm_resp.status == 200
    assert [%{opts: rm_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(rm_opts, :config) == openai_default
    assert Keyword.get(rm_opts, :background) == "transparent"

    # 4. split_layers routes foreground to OpenAI default and background to Gemini override
    FakeImageOpRunner.reset_calls()

    split_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-split",
          "task_conversation_id" => task_id,
          "action" => "split_layers",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert split_resp.status == 200
    calls = FakeImageOpRunner.calls()
    assert length(calls) == 2

    by_round =
      Map.new(calls, fn call ->
        suffix = call.identity[:round_id] |> String.split(":") |> List.last()
        {suffix, call.opts}
      end)

    assert Keyword.get(by_round["foreground"], :config) == openai_default
    assert Keyword.get(by_round["foreground"], :background) == "transparent"
    assert Keyword.get(by_round["background"], :config) == gemini_fast
    refute Keyword.has_key?(by_round["background"], :background)

    # 5. Restricted plan clears image_ops_config (even if spoofed with credential_scope=tenant)
    # and falls back only to a trusted tenant-scoped image_config
    tenant_codex = Map.put(openai_default, "credential_scope", "tenant")
    spoofed_gemini = Map.put(gemini_fast, "credential_scope", "tenant")

    FakeMediaResolver.set_result(
      {:ok,
       %{
         "image_config" => tenant_codex,
         "image_ops_config" => %{"quick_edit" => spoofed_gemini}
       }}
    )

    FakeHostedModelPolicy.set_policy(%{"mode" => "restricted", "allowed_models" => []})
    FakeImageOpRunner.reset_calls()

    restricted_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-route-restricted",
          "task_conversation_id" => task_id,
          "action" => "quick_edit",
          "prompt" => "Make sky purple",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert restricted_resp.status == 200
    assert [%{opts: restricted_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(restricted_opts, :config) == tenant_codex
  end

  test "image-ops routes gpt-image-2 remove_bg and split_layers foreground through unmixed chroma-key transparency and fails closed on errors",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    gpt2_cfg = %{
      "provider" => "openai",
      "model" => "gpt-image-2",
      "credential_scope" => "platform",
      "provider_config" => %{
        "account_pool" => "codex",
        "base_url" => "https://image.example.test"
      }
    }

    FakeMediaResolver.set_result({:ok, %{"image_config" => gpt2_cfg}})

    portrait_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1122::32, 1402::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    upload_path = valid_upload_path("subject-gpt2.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, portrait_png)
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_gpt2_bg/image-ops"

    ffmpeg = System.find_executable("ffmpeg")
    assert is_binary(ffmpeg)

    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "wb-gpt2-ckey-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    # 14x1 RGBA test strip covering every magenta-excess chroma-key boundary:
    # (0,0)  pure magenta (255,0,255,255) -> (0,0,0,0)
    # (1,0)  noisy magenta (250,8,248,255) -> (0,0,0,0)
    # (2,0)  LLM noisy magenta (238,18,230,255) -> (0,0,0,0)
    # (3,0)  dark gray cat fur (90,90,90,255) -> unchanged opaque (90,90,90,255)
    # (4,0)  mid gray cat fur (128,128,128,255) -> unchanged opaque (128,128,128,255)
    # (5,0)  silver gray cat fur (140,140,140,255) -> unchanged opaque (140,140,140,255)
    # (6,0)  light gray cat fur (180,180,180,255) -> unchanged opaque (180,180,180,255)
    # (7,0)  50% gray fur anti-aliased edge (198,70,198,255) -> semi-transparent, unmixed neutral gray ~141
    # (8,0)  50% dark anti-aliased edge (148,20,148,255) -> semi-transparent, unmixed dark gray ~40
    # (9,0)  pink nose foreground (220,165,185,255) -> unchanged opaque (220,165,185,255)
    # (10,0) green eye foreground (60,160,50,255) -> unchanged opaque (60,160,50,255)
    # (11,0) rose-red foreground (240,40,150,255) -> unchanged opaque (240,40,150,255)
    # (12,0) violet foreground (130,50,200,255) -> unchanged opaque (130,50,200,255)
    # (13,0) already-transparent pixel (0,0,0,0) -> stays (0,0,0,0)
    raw_strip_path = Path.join(tmp_dir, "strip.rgba")
    magenta_png_path = Path.join(tmp_dir, "magenta_strip.png")

    File.write!(
      raw_strip_path,
      <<
        255,
        0,
        255,
        255,
        250,
        8,
        248,
        255,
        238,
        18,
        230,
        255,
        90,
        90,
        90,
        255,
        128,
        128,
        128,
        255,
        140,
        140,
        140,
        255,
        180,
        180,
        180,
        255,
        198,
        70,
        198,
        255,
        148,
        20,
        148,
        255,
        220,
        165,
        185,
        255,
        60,
        160,
        50,
        255,
        240,
        40,
        150,
        255,
        130,
        50,
        200,
        255,
        0,
        0,
        0,
        0
      >>
    )

    {_, 0} =
      System.cmd(ffmpeg, [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgba",
        "-s",
        "14x1",
        "-i",
        raw_strip_path,
        magenta_png_path
      ])

    magenta_png = File.read!(magenta_png_path)
    FakeImageOpRunner.set_reply({:ok, %{b64: Base.encode64(magenta_png), mime_type: "image/png"}})

    assert_unmixed_rgba = fn stored_png, tag ->
      assert is_binary(stored_png) and stored_png != magenta_png

      assert <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 14::32, 1::32, _bit_depth, 6,
               _::binary>> = stored_png

      out_png_path = Path.join(tmp_dir, "out-#{tag}.png")
      File.write!(out_png_path, stored_png)

      {raw_rgba, 0} =
        System.cmd(ffmpeg, [
          "-nostdin",
          "-hide_banner",
          "-loglevel",
          "error",
          "-i",
          out_png_path,
          "-f",
          "rawvideo",
          "-pix_fmt",
          "rgba",
          "-"
        ])

      assert <<
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               0,
               90,
               90,
               90,
               255,
               128,
               128,
               128,
               255,
               140,
               140,
               140,
               255,
               180,
               180,
               180,
               255,
               gray_edge_r,
               gray_edge_g,
               gray_edge_b,
               gray_edge_a,
               dark_edge_r,
               dark_edge_g,
               dark_edge_b,
               dark_edge_a,
               220,
               165,
               185,
               255,
               60,
               160,
               50,
               255,
               240,
               40,
               150,
               255,
               130,
               50,
               200,
               255,
               0,
               0,
               0,
               0
             >> = raw_rgba

      # 50% silver-gray fur edge unmixes cleanly back to neutral gray ~140-141 with zero green/pink cast
      assert gray_edge_a > 40 and gray_edge_a < 120
      assert abs(gray_edge_r - 141) <= 2
      assert abs(gray_edge_g - 141) <= 2
      assert abs(gray_edge_b - 141) <= 2
      assert abs(gray_edge_r - gray_edge_g) <= 2 and abs(gray_edge_b - gray_edge_g) <= 2

      # 50% dark edge unmixes cleanly back to neutral dark gray ~40 (no bright purple halo or green cast)
      assert dark_edge_a > 40 and dark_edge_a < 120
      assert abs(dark_edge_r - 40) <= 2
      assert abs(dark_edge_g - 40) <= 2
      assert abs(dark_edge_b - 40) <= 2
      assert abs(dark_edge_r - dark_edge_g) <= 2 and abs(dark_edge_b - dark_edge_g) <= 2
    end

    # 1. remove_bg omits background & input_fidelity and keys unmixed RGBA
    FakeImageOpRunner.reset_calls()

    rmbg_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-rmbg-1",
          "task_conversation_id" => task_id,
          "action" => "remove_bg",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert rmbg_resp.status == 200
    assert rmbg_resp.body["mime_type"] == "image/png"
    assert [%{opts: rmbg_opts}] = FakeImageOpRunner.calls()
    refute Keyword.has_key?(rmbg_opts, :background)
    refute Keyword.has_key?(rmbg_opts, :input_fidelity)
    assert Keyword.get(rmbg_opts, :size) == "1024x1536"
    assert Keyword.get(rmbg_opts, :aspect_ratio) == "4:5"

    assert_unmixed_rgba.(
      FakeSalixVfs.get_raw_file(ctx.group_id, rmbg_resp.body["file_path"]),
      "rmbg"
    )

    # 2. split_layers keys foreground layer while leaving background layer untouched
    FakeImageOpRunner.reset_calls()

    split_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-split-1",
          "task_conversation_id" => task_id,
          "action" => "split_layers",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert split_resp.status == 200
    assert [fg_layer, bg_layer] = split_resp.body["layers"]
    assert fg_layer["label"] == "foreground"
    assert bg_layer["label"] == "background"

    calls = FakeImageOpRunner.calls()
    assert length(calls) == 2

    for call <- calls do
      refute Keyword.has_key?(call.opts, :background)
      refute Keyword.has_key?(call.opts, :input_fidelity)
    end

    assert_unmixed_rgba.(
      FakeSalixVfs.get_raw_file(ctx.group_id, fg_layer["file_path"]),
      "split-fg"
    )

    assert FakeSalixVfs.get_raw_file(ctx.group_id, bg_layer["file_path"]) == magenta_png

    # 3. Fail-fast when ffmpeg is unavailable (both :unavailable override and real stripped PATH):
    #    remove_bg and split_layers return 503 with zero upstream runner calls and zero stored files
    prev_ffmpeg = SystemsRuntime.get_env(:comma_web, :whiteboard_ffmpeg_path)
    SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, :unavailable)

    try do
      before_files = Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{})))

      for action <- ["remove_bg", "split_layers"] do
        FakeImageOpRunner.reset_calls()

        unavail_resp =
          request(:post, url, ctx.owner,
            json: %{
              "client_request_id" => "wb-op-gpt2-no-ffmpeg-#{action}",
              "task_conversation_id" => task_id,
              "action" => action,
              "source_node_id" => "n_01",
              "source_file_path" => upload_path
            }
          )

        assert unavail_resp.status == 503
        assert FakeImageOpRunner.calls() == []
      end

      assert Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{}))) ==
               before_files
    after
      restore_env(:comma_web, :whiteboard_ffmpeg_path, prev_ffmpeg)
    end

    # 3b. Real stripped PATH without :whiteboard_ffmpeg_path override must also fail-fast
    #     before spawning parallel split_layers tasks (zero background-layer upstream calls)
    empty_path_dir = Path.join(tmp_dir, "empty-bin")
    File.mkdir_p!(empty_path_dir)
    prev_path = System.get_env("PATH")
    SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, nil)
    System.put_env("PATH", empty_path_dir)

    try do
      before_files = Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{})))

      for idx <- 1..3 do
        FakeImageOpRunner.reset_calls()

        stripped_resp =
          request(:post, url, ctx.owner,
            json: %{
              "client_request_id" => "wb-op-gpt2-stripped-path-split-#{idx}",
              "task_conversation_id" => task_id,
              "action" => "split_layers",
              "source_node_id" => "n_01",
              "source_file_path" => upload_path
            }
          )

        assert stripped_resp.status == 503
        assert FakeImageOpRunner.calls() == []
      end

      assert Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{}))) ==
               before_files
    after
      if is_binary(prev_path),
        do: System.put_env("PATH", prev_path),
        else: System.delete_env("PATH")

      restore_env(:comma_web, :whiteboard_ffmpeg_path, prev_ffmpeg)
    end

    # 4. Fail-closed when ffmpeg fails: returns 503 and never persists raw magenta output
    failing_ffmpeg = Path.join(tmp_dir, "fail-ffmpeg.sh")
    File.write!(failing_ffmpeg, "#!/bin/sh\nexit 1\n")
    File.chmod!(failing_ffmpeg, 0o755)

    SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, failing_ffmpeg)

    try do
      before_files = Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{})))

      fail_resp =
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-gpt2-ffmpeg-fail",
            "task_conversation_id" => task_id,
            "action" => "remove_bg",
            "source_node_id" => "n_01",
            "source_file_path" => upload_path
          }
        )

      assert fail_resp.status == 503
      after_files = Agent.get(FakeSalixVfs, &Map.keys(Map.get(&1.store, ctx.group_id, %{})))
      assert after_files == before_files
    after
      restore_env(:comma_web, :whiteboard_ffmpeg_path, prev_ffmpeg)
    end

    # 5. Dimension cap rejects >8192px output before invoking ffmpeg
    oversized_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 8193::32, 16::32, 8, 6, 0, 0, 0, 0,
        0, 0, 0>>

    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(oversized_png), mime_type: "image/png"}}
    )

    oversized_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-oversized",
          "task_conversation_id" => task_id,
          "action" => "remove_bg",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert oversized_resp.status == 503

    # 6. Magic-byte MIME sniffing detects true JPEG bytes even if provider claims image/png,
    #    and rejects non-image payload bytes
    jpeg_bytes =
      <<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0xFF, 0xD9>>

    FakeImageOpRunner.reset_calls()
    FakeImageOpRunner.set_reply({:ok, %{b64: Base.encode64(jpeg_bytes), mime_type: "image/png"}})

    jpeg_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-jpeg-sniff",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert jpeg_resp.status == 200
    assert jpeg_resp.body["mime_type"] == "image/jpeg"
    assert String.ends_with?(jpeg_resp.body["name"], ".jpg")
    # Source is RGBA PNG, so upscale conservatively keeps format: "png"
    assert [%{opts: upscale_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(upscale_opts, :format) == "png"

    # When source is JPEG (provably opaque), upscale requests format: "jpeg"
    jpeg_upload_path = valid_upload_path("photo.jpg")
    FakeSalixVfs.put_raw_file(ctx.group_id, jpeg_upload_path, jpeg_bytes)
    FakeImageOpRunner.reset_calls()

    jpeg_src_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-jpeg-src-upscale",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => jpeg_upload_path
        }
      )

    assert jpeg_src_resp.status == 200
    assert [%{opts: jpeg_src_opts}] = FakeImageOpRunner.calls()
    assert Keyword.get(jpeg_src_opts, :format) == "jpeg"

    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64("not-valid-image-bytes"), mime_type: "image/png"}}
    )

    invalid_resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-gpt2-invalid-bytes",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert invalid_resp.status == 503
  end

  test "image-ops detects true MIME from magic bytes and aligns input_images filename extension",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_magic_mime/image-ops"

    jpeg_bytes =
      <<0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 0xFF, 0xD9>>

    jpeg_as_png_path = valid_upload_path("photo_misnamed.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, jpeg_as_png_path, jpeg_bytes)

    FakeImageOpRunner.reset_calls()

    resp_jpeg =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-magic-jpeg-1",
          "task_conversation_id" => task_id,
          "action" => "quick_edit",
          "prompt" => "warm lighting",
          "source_node_id" => "n_01",
          "source_file_path" => jpeg_as_png_path
        }
      )

    assert resp_jpeg.status == 200
    assert [%{opts: jpeg_opts}] = FakeImageOpRunner.calls()

    assert [%{data: ^jpeg_bytes, mime_type: "image/jpeg", filename: jpeg_filename}] =
             Keyword.get(jpeg_opts, :input_images)

    assert jpeg_filename == Path.rootname(Path.basename(jpeg_as_png_path)) <> ".jpg"

    webp_bytes = <<"RIFF", 16::little-32, "WEBP", "VP8 ", 4::little-32, 0, 0, 0, 0>>
    webp_as_png_path = valid_upload_path("banner_misnamed.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, webp_as_png_path, webp_bytes)

    FakeImageOpRunner.reset_calls()

    resp_webp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-magic-webp-1",
          "task_conversation_id" => task_id,
          "action" => "upscale",
          "source_node_id" => "n_02",
          "source_file_path" => webp_as_png_path
        }
      )

    assert resp_webp.status == 200
    assert [%{opts: webp_opts}] = FakeImageOpRunner.calls()

    assert [%{data: ^webp_bytes, mime_type: "image/webp", filename: webp_filename}] =
             Keyword.get(webp_opts, :input_images)

    assert webp_filename == Path.rootname(Path.basename(webp_as_png_path)) <> ".webp"

    # Non-image path extensions are still rejected even if bytes look like PNG
    pdf_path = valid_upload_path("doc.pdf")
    FakeSalixVfs.put_raw_file(ctx.group_id, pdf_path, FakeImageOpRunner.png_bytes())

    resp_pdf =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-magic-pdf-1",
          "task_conversation_id" => task_id,
          "action" => "remove_bg",
          "source_node_id" => "n_03",
          "source_file_path" => pdf_path
        }
      )

    assert resp_pdf.status == 400

    # 0-byte source images are rejected before invoking the image model
    empty_path = valid_upload_path("empty.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, empty_path, <<>>)
    FakeImageOpRunner.reset_calls()

    resp_empty =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-magic-empty-1",
          "task_conversation_id" => task_id,
          "action" => "remove_bg",
          "source_node_id" => "n_04",
          "source_file_path" => empty_path
        }
      )

    assert resp_empty.status == 400
    assert resp_empty.body["error"] == "bad_request"
    assert resp_empty.body["message"] =~ "source image is empty"
    assert FakeImageOpRunner.calls() == []
  end

  test "image-ops uses chroma-key magenta prompt for Gemini remove_bg and keys true alpha via ffmpeg",
       ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    gemini_cfg = %{
      "provider" => "gemini",
      "model" => "gemini-2.5-flash-image-preview",
      "credential_scope" => "platform",
      "provider_config" => %{"base_url" => "https://gemini.example.test"}
    }

    FakeMediaResolver.set_result({:ok, %{"image_config" => gemini_cfg}})

    portrait_png =
      <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 1122::32, 1402::32, 8, 6, 0, 0, 0,
        0, 0, 0, 0>>

    upload_path = valid_upload_path("subject.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, portrait_png)
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_gemini_bg/image-ops"

    ffmpeg = System.find_executable("ffmpeg")

    if is_binary(ffmpeg) do
      # Generate a real 16x16 PNG: solid #FF00FF magenta background with a solid green 6x6 center box
      tmp_dir =
        Path.join(
          System.tmp_dir!(),
          "wb-ckey-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
        )

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      magenta_png_path = Path.join(tmp_dir, "magenta_fg.png")

      {_, 0} =
        System.cmd(ffmpeg, [
          "-nostdin",
          "-hide_banner",
          "-loglevel",
          "error",
          "-y",
          "-f",
          "lavfi",
          "-i",
          "color=c=0xFF00FF:s=16x16:d=1",
          "-vf",
          "drawbox=x=5:y=5:w=6:h=6:color=0x00CC00:t=fill",
          "-frames:v",
          "1",
          magenta_png_path
        ])

      magenta_png = File.read!(magenta_png_path)

      FakeImageOpRunner.set_reply(
        {:ok, %{b64: Base.encode64(magenta_png), mime_type: "image/png"}}
      )

      FakeImageOpRunner.reset_calls()

      resp =
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-gemini-rmbg-1",
            "task_conversation_id" => task_id,
            "action" => "remove_bg",
            "source_node_id" => "n_01",
            "source_file_path" => upload_path
          }
        )

      assert resp.status == 200
      assert resp.body["mime_type"] == "image/png"

      assert [%{opts: opts}] = FakeImageOpRunner.calls()
      assert Keyword.get(opts, :aspect_ratio) == "4:5"
      refute Keyword.has_key?(opts, :background)
      refute Keyword.has_key?(opts, :input_fidelity)
      refute Keyword.has_key?(opts, :size)

      stored_png = FakeSalixVfs.get_raw_file(ctx.group_id, resp.body["file_path"])
      assert is_binary(stored_png) and stored_png != magenta_png
      # PNG IHDR color type byte (offset 25) must be 6 (RGBA)
      assert <<137, 80, 78, 71, 13, 10, 26, 10, 13::32, "IHDR", 16::32, 16::32, _bit_depth, 6,
               _::binary>> = stored_png

      # Decode raw RGBA pixels via ffmpeg and verify corner (0,0) has Alpha=0 and center (8,8) has Alpha=255
      out_png_path = Path.join(tmp_dir, "out.png")
      File.write!(out_png_path, stored_png)

      {raw_rgba, 0} =
        System.cmd(ffmpeg, [
          "-nostdin",
          "-hide_banner",
          "-loglevel",
          "error",
          "-i",
          out_png_path,
          "-f",
          "rawvideo",
          "-pix_fmt",
          "rgba",
          "-"
        ])

      assert byte_size(raw_rgba) == 16 * 16 * 4
      <<_r0, _g0, _b0, corner_alpha, _::binary>> = raw_rgba
      assert corner_alpha == 0

      center_offset = (8 * 16 + 8) * 4
      <<_::binary-size(^center_offset), _rc, _gc, _bc, center_alpha, _::binary>> = raw_rgba
      assert center_alpha == 255
    else
      FakeImageOpRunner.reset_calls()

      resp =
        request(:post, url, ctx.owner,
          json: %{
            "client_request_id" => "wb-op-gemini-rmbg-1",
            "task_conversation_id" => task_id,
            "action" => "remove_bg",
            "source_node_id" => "n_01",
            "source_file_path" => upload_path
          }
        )

      assert resp.status == 503
      assert FakeImageOpRunner.calls() == []
    end
  end

  test "image-ops preholds both layers, settles each, and releases on failure", ctx do
    upload_path = valid_upload_path("billing.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_billing/image-ops"

    run = fn request_id, action ->
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => request_id,
          "task_conversation_id" => task_id,
          "action" => action,
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )
    end

    owner = SystemsRuntime.Proc.self()

    allow = fn request ->
      send(owner, {:hold_image, request})
      {:ok, %{id: request.idempotency_key, observer: owner}}
    end

    SystemsRuntime.Test.put_env(:comma_web, :test_image_billing, allow)
    assert run.("billing-split", "split_layers").status == 200

    assert_received {:hold_image,
                     %{
                       billing_account_id: "acct_wb_test",
                       resource_kind: "image",
                       component: "image:medium",
                       meter_unit: "image",
                       quantity: 1,
                       idempotency_key: first
                     }}

    assert_received {:hold_image,
                     %{component: "image:medium", quantity: 1, idempotency_key: second}}

    assert first != second
    assert_received {:settle_image, ^first, 1}
    assert_received {:settle_image, ^second, 1}
    assert Enum.all?(FakeImageOpRunner.calls(), &(&1.opts[:quality] == "medium"))

    FakeImageOpRunner.set_reply({:error, :provider_unavailable})
    assert run.("billing-failure", "remove_bg").status == 503
    assert_received {:hold_image, %{idempotency_key: failed}}
    assert_received {:release_image, ^failed}
    refute_received {:settle_image, ^failed, _}

    FakeImageOpRunner.reset_calls()

    SystemsRuntime.Test.put_env(:comma_web, :test_image_billing, fn request ->
      [_agent, _session, call] = Jason.decode!(request.idempotency_key)

      case Jason.decode!(call) do
        [_, "foreground"] -> allow.(request)
        [_, "background"] -> {:error, :insufficient_credits}
      end
    end)

    assert run.("billing-insufficient", "split_layers").status == 402
    assert_received {:hold_image, %{idempotency_key: held}}
    assert_received {:release_image, ^held}
    assert FakeImageOpRunner.calls() == []

    SystemsRuntime.Test.put_env(:comma_web, :test_image_billing, fn _ ->
      {:error, :missing_pricing}
    end)

    assert run.("billing-missing-price", "remove_bg").body["error"] == "image_pricing_unavailable"
    assert FakeImageOpRunner.calls() == []

    FakeMediaResolver.set_result(
      {:ok,
       %{
         "image_config" => %{
           "provider" => "openai",
           "model" => "gpt-image-2",
           "provider_config" => %{"account_pool" => "codex"},
           "account_pool_tenant" => ctx.workspace.salix_tenant_id
         }
       }}
    )

    FakeImageOpRunner.set_reply(
      {:ok, %{b64: Base.encode64(FakeImageOpRunner.png_bytes()), mime_type: "image/png"}}
    )

    assert run.("tenant-codex", "upscale").status == 200
    assert length(FakeImageOpRunner.calls()) == 1
  end

  test "image-ops split_layers executes foreground and background in parallel", ctx do
    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    upload_path = valid_upload_path("layered.png")
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_split_par/image-ops"

    parent = SystemsRuntime.Proc.self()
    {:ok, barrier} = Agent.start_link(fn -> [] end)

    SystemsRuntime.put_env(:comma_web, :whiteboard_image_op_runner, fn _prompt, _opts, identity ->
      round_id = identity[:round_id]
      caller = SystemsRuntime.Proc.self()

      waiters =
        Agent.get_and_update(barrier, fn pids ->
          next = [caller | pids]
          {next, next}
        end)

      if length(waiters) == 2 do
        Enum.each(waiters, &send(&1, :both_started))
        send(parent, :parallel_overlap_confirmed)
      end

      receive do
        :both_started -> :ok
      end

      {:ok,
       %{b64: Base.encode64(FakeImageOpRunner.png_bytes() <> round_id), mime_type: "image/png"}}
    end)

    resp =
      request(:post, url, ctx.owner,
        json: %{
          "client_request_id" => "wb-op-split-par-1",
          "task_conversation_id" => task_id,
          "action" => "split_layers",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert resp.status == 200
    assert_received :parallel_overlap_confirmed
    assert [%{"label" => "foreground"}, %{"label" => "background"}] = resp.body["layers"]
  end

  test "video-export enforces auth, task ownership, parameter bounds, path traversal defense, and 503 when ffmpeg missing",
       ctx do
    task_id = Ids.new_conversation_id()
    chat_id = Ids.new_conversation_id()
    other_ws = workspace!(ctx.owner_user)
    other_task_id = Ids.new_conversation_id()

    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})
    FakeSalixVfs.put_conversation(ctx.group_id, chat_id, %{"kind" => "user_chat"})

    FakeSalixVfs.put_conversation(other_ws.salix_group_id, other_task_id, %{
      "kind" => "agent_task"
    })

    video_path = valid_upload_path("clip.mp4")
    FakeSalixVfs.put_raw_file(ctx.group_id, video_path, <<0, 0, 0, 24, "ftypmp42">>)

    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_vid_01/video-export"

    base = %{
      "task_conversation_id" => task_id,
      "source_file_path" => video_path,
      "trim_start_ms" => 0,
      "trim_end_ms" => 1_000,
      "muted" => false,
      "playback_rate" => 1.0,
      "source_title" => "Demo Clip"
    }

    # Auth boundaries
    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:post, url, json: base, retry: false)

    assert %{status: 403} = request(:post, url, ctx.viewer, json: base)
    assert %{status: 404} = request(:post, url, ctx.outsider, json: base)

    {:ok, restricted_session} =
      Accounts.create_session(ctx.owner_user["id"],
        restricted: true,
        session_source: "ops_api"
      )

    assert %{status: 403} = request(:post, url, restricted_session, json: base)

    # Task ownership & kind boundaries
    assert %{status: 404} =
             request(:post, url, ctx.owner, json: Map.put(base, "task_conversation_id", chat_id))

    assert %{status: 404} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "task_conversation_id", other_task_id)
             )

    # Missing source file -> 404
    assert %{status: 404} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", valid_upload_path("missing.mp4"))
             )

    # Parameter validation & path traversal -> 400
    assert %{status: 400} =
             request(
               :post,
               "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/_index/video-export",
               ctx.owner,
               json: base
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", "/uploads/../../etc/passwd")
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", valid_upload_path("photo.png"))
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "trim_start_ms", -1))

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.merge(base, %{"trim_start_ms" => 500, "trim_end_ms" => 500})
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.merge(base, %{"trim_start_ms" => 100, "trim_end_ms" => 250})
             )

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "muted", "yes"))

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "playback_rate", 3.0))

    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "playback_rate", 0.25))

    # Unavailable ffmpeg -> 503 video_export_unavailable
    SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, :unavailable)
    resp = request(:post, url, ctx.owner, json: base)
    assert resp.status == 503
    assert resp.body["error"] == "video_export_unavailable"
  end

  test "video-export performs real ffmpeg trim, mute, and 2x speed export and stores mp4 to GroupFiles",
       ctx do
    ffmpeg = System.find_executable("ffmpeg")
    assert is_binary(ffmpeg), "ffmpeg must be installed to run real video-export tests"

    task_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})

    video_with_audio = generate_test_video!(ffmpeg, with_audio: true)
    video_only = generate_test_video!(ffmpeg, with_audio: false)

    audio_video_path = valid_upload_path("source.mp4")
    silent_video_path = valid_upload_path("silent.mp4")
    FakeSalixVfs.put_raw_file(ctx.group_id, audio_video_path, video_with_audio)
    FakeSalixVfs.put_raw_file(ctx.group_id, silent_video_path, video_only)

    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_vid_real/video-export"

    # 1. Trim [200, 1200] at 1.0x unmuted (fast stream copy path)
    trim_resp =
      request(:post, url, ctx.owner,
        json: %{
          "task_conversation_id" => task_id,
          "source_file_path" => audio_video_path,
          "trim_start_ms" => 200,
          "trim_end_ms" => 1_200,
          "muted" => false,
          "playback_rate" => 1.0,
          "source_title" => "Demo Clip"
        }
      )

    assert trim_resp.status == 200
    assert trim_resp.body["mime_type"] == "video/mp4"
    assert trim_resp.body["name"] == "Demo-Clip-clip.mp4"
    assert trim_resp.body["duration_ms"] == 1_000
    assert Whiteboards.valid_upload_path?(trim_resp.body["file_path"])

    trim_bytes = FakeSalixVfs.get_raw_file(ctx.group_id, trim_resp.body["file_path"])
    assert is_binary(trim_bytes) and byte_size(trim_bytes) == trim_resp.body["size"]
    assert trim_resp.body["size"] > 0

    # 2. Trim [0, 1600] muted -> 0 audio streams
    mute_resp =
      request(:post, url, ctx.member,
        json: %{
          "task_conversation_id" => task_id,
          "source_file_path" => audio_video_path,
          "trim_start_ms" => 0,
          "trim_end_ms" => 1_600,
          "muted" => true,
          "playback_rate" => 1.0
        }
      )

    assert mute_resp.status == 200
    assert mute_resp.body["mime_type"] == "video/mp4"
    assert mute_resp.body["name"] == "source-clip.mp4"
    assert mute_resp.body["duration_ms"] == 1_600
    mute_bytes = FakeSalixVfs.get_raw_file(ctx.group_id, mute_resp.body["file_path"])
    assert is_binary(mute_bytes) and byte_size(mute_bytes) == mute_resp.body["size"]

    if ffprobe = System.find_executable("ffprobe") do
      probe = probe_video!(ffprobe, mute_bytes)
      assert probe.audio_streams == 0
      assert probe.video_streams == 1
    end

    # 3. 2x speed on video with audio -> output_duration_ms == 1000 and real duration ~1.0s
    speed_resp =
      request(:post, url, ctx.owner,
        json: %{
          "task_conversation_id" => task_id,
          "source_file_path" => audio_video_path,
          "trim_start_ms" => 0,
          "trim_end_ms" => 2_000,
          "muted" => false,
          "playback_rate" => 2.0
        }
      )

    assert speed_resp.status == 200
    assert speed_resp.body["duration_ms"] == 1_000
    speed_bytes = FakeSalixVfs.get_raw_file(ctx.group_id, speed_resp.body["file_path"])
    assert is_binary(speed_bytes) and byte_size(speed_bytes) == speed_resp.body["size"]

    if ffprobe = System.find_executable("ffprobe") do
      probe = probe_video!(ffprobe, speed_bytes)
      assert probe.video_streams == 1
      assert probe.audio_streams == 1
      assert probe.duration_s >= 0.7 and probe.duration_s <= 1.3
    end

    # 4. 2x speed unmuted on a video without an audio stream -> falls back cleanly to -an
    silent_speed_resp =
      request(:post, url, ctx.owner,
        json: %{
          "task_conversation_id" => task_id,
          "source_file_path" => silent_video_path,
          "trim_start_ms" => 0,
          "trim_end_ms" => 2_000,
          "muted" => false,
          "playback_rate" => 2
        }
      )

    assert silent_speed_resp.status == 200
    assert silent_speed_resp.body["duration_ms"] == 1_000
  end

  test "media-normalize enforces auth, size bounds, content-type validation, and converts TIFF & HEIC",
       ctx do
    task_id = Ids.new_conversation_id()
    chat_id = Ids.new_conversation_id()
    FakeSalixVfs.put_conversation(ctx.group_id, task_id, %{"kind" => "agent_task"})
    FakeSalixVfs.put_conversation(ctx.group_id, chat_id, %{"kind" => "user_chat"})

    base_url =
      "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_norm_01/media-normalize"

    url = "#{base_url}?task_conversation_id=#{task_id}&name=IMG_001.HEIC"

    # Auth boundaries
    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:post, url,
               body: "fake-heic",
               headers: [{"content-type", "image/heic"}],
               retry: false
             )

    assert %{status: 403} =
             request(:post, url, ctx.viewer,
               body: "fake-heic",
               headers: [{"content-type", "image/heic"}]
             )

    assert %{status: 404} =
             request(:post, url, ctx.outsider,
               body: "fake-heic",
               headers: [{"content-type", "image/heic"}]
             )

    assert %{status: 404} =
             request(
               :post,
               "#{base_url}?task_conversation_id=#{chat_id}&name=IMG_001.HEIC",
               ctx.owner,
               body: "fake-heic",
               headers: [{"content-type", "image/heic"}]
             )

    # Unsupported media type -> 400
    assert %{status: 400} =
             request(
               :post,
               "#{base_url}?task_conversation_id=#{task_id}&name=notes.txt",
               ctx.owner,
               body: "hello",
               headers: [{"content-type", "application/octet-stream"}]
             )

    # Empty body -> 400
    assert %{status: 400} =
             request(:post, url, ctx.owner,
               body: "",
               headers: [{"content-type", "image/heic"}]
             )

    # Oversized body (> 10 MiB) -> 413
    oversized = :binary.copy("a", Comma.GroupFiles.max_upload_bytes() + 1)

    assert %{status: 413} =
             request(:post, url, ctx.owner,
               body: oversized,
               headers: [{"content-type", "image/heic"}]
             )

    # Real ffmpeg TIFF -> PNG normalization with real dimension extraction
    ffmpeg = System.find_executable("ffmpeg")
    assert is_binary(ffmpeg), "ffmpeg must be installed to run real TIFF normalization test"
    tiff_bytes = generate_test_tiff!(ffmpeg, 32, 24)

    tiff_resp =
      request(
        :post,
        "#{base_url}?task_conversation_id=#{task_id}&name=scan.tiff",
        ctx.owner,
        body: tiff_bytes,
        headers: [{"content-type", "image/tiff"}]
      )

    assert tiff_resp.status == 200
    assert tiff_resp.body["mime_type"] == "image/png"
    assert tiff_resp.body["name"] == "scan.png"
    assert tiff_resp.body["natural_w"] == 32
    assert tiff_resp.body["natural_h"] == 24
    assert Whiteboards.valid_upload_path?(tiff_resp.body["file_path"])

    stored_png = FakeSalixVfs.get_raw_file(ctx.group_id, tiff_resp.body["file_path"])
    assert is_binary(stored_png) and byte_size(stored_png) == tiff_resp.body["size"]
    assert <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>> = stored_png

    # HEIC normalization via injectable runner (verifying Plug.Parsers passes image/heic raw body)
    SystemsRuntime.put_env(:comma_web, :whiteboard_media_normalizer, fn :heif, raw ->
      assert raw == "fake-heic-payload"
      {:ok, FakeImageOpRunner.png_bytes(), "image/png"}
    end)

    heic_resp =
      request(:post, url, ctx.owner,
        body: "fake-heic-payload",
        headers: [{"content-type", "image/heic"}]
      )

    assert heic_resp.status == 200
    assert heic_resp.body["mime_type"] == "image/png"
    assert heic_resp.body["name"] == "IMG_001.png"
    assert heic_resp.body["natural_w"] == 1
    assert heic_resp.body["natural_h"] == 1
    assert Whiteboards.valid_upload_path?(heic_resp.body["file_path"])

    assert FakeSalixVfs.get_raw_file(ctx.group_id, heic_resp.body["file_path"]) ==
             FakeImageOpRunner.png_bytes()
  end

  # --- Media Test Fixtures

  defp generate_test_video!(ffmpeg, opts) do
    with_audio = Keyword.get(opts, :with_audio, true)

    dir =
      Path.join(
        System.tmp_dir!(),
        "wb-vid-fixture-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(dir)
      out = Path.join(dir, "fixture.mp4")

      args =
        if with_audio do
          [
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=blue:s=160x120:d=2",
            "-f",
            "lavfi",
            "-i",
            "anullsrc=r=44100:cl=mono",
            "-t",
            "2",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-y",
            out
          ]
        else
          [
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-f",
            "lavfi",
            "-i",
            "color=c=blue:s=160x120:d=2",
            "-t",
            "2",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-an",
            "-y",
            out
          ]
        end

      {_, 0} = System.cmd(ffmpeg, args, stderr_to_stdout: true)
      File.read!(out)
    after
      File.rm_rf(dir)
    end
  end

  defp generate_test_tiff!(ffmpeg, w, h) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "wb-tiff-fixture-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(dir)
      out = Path.join(dir, "fixture.tiff")

      args = [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        "color=c=red:s=#{w}x#{h}:d=1",
        "-frames:v",
        "1",
        "-c:v",
        "tiff",
        "-y",
        out
      ]

      {_, 0} = System.cmd(ffmpeg, args, stderr_to_stdout: true)
      File.read!(out)
    after
      File.rm_rf(dir)
    end
  end

  defp probe_video!(ffprobe, bytes) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "wb-probe-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    try do
      File.mkdir_p!(dir)
      path = Path.join(dir, "probe.mp4")
      File.write!(path, bytes)

      {out, 0} =
        System.cmd(
          ffprobe,
          [
            "-v",
            "error",
            "-show_entries",
            "stream=codec_type:format=duration",
            "-of",
            "json",
            path
          ],
          stderr_to_stdout: true
        )

      decoded = Jason.decode!(out)
      streams = decoded["streams"] || []
      duration_s = decoded |> get_in(["format", "duration"]) |> String.to_float()

      %{
        video_streams: Enum.count(streams, &(&1["codec_type"] == "video")),
        audio_streams: Enum.count(streams, &(&1["codec_type"] == "audio")),
        duration_s: duration_s
      }
    after
      File.rm_rf(dir)
    end
  end

  # --- Helpers

  defp request(method, url, session, opts \\ []) do
    headers = [{"authorization", "Bearer #{session["token"]}"}] ++ Keyword.get(opts, :headers, [])
    opts = opts |> Keyword.put(:headers, headers) |> Keyword.put(:retry, false)
    CommaWeb.TestSupport.RouterClient.request!(method, url, opts)
  end

  defp header(%{headers: headers}, name) when is_map(headers) do
    case Map.get(headers, name) do
      [val | _] -> val
      val when is_binary(val) -> val
      _ -> nil
    end
  end

  defp header(%{headers: headers}, name) when is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(to_string(k)) == name, do: v
    end)
  end

  defp user! do
    email = "wb-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
    {:ok, user} = Accounts.create_user(%{"email" => email})

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    {user, session}
  end

  defp workspace!(owner, kind \\ "standard") do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_wb_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        name: "Whiteboard Test WS",
        owner_user_id: owner["id"],
        billing_owner_id: "wb-test",
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "wb-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        kind: kind,
        status: "active"
      })

    member!(ws, owner, "owner")
    ws
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end
end
