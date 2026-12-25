defmodule CommaWeb.WhiteboardsTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo, Whiteboards}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  defmodule FakeSalixVfs do
    use Agent

    def start_link do
      Agent.start_link(fn -> %{} end, name: __MODULE__)
    end

    def stop do
      case Process.whereis(__MODULE__) do
        pid when is_pid(pid) -> Agent.stop(pid)
        nil -> :ok
      end
    end

    def list_agent_files(workspace, dir, _opts) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn store ->
        files =
          store
          |> Map.get(group_id, %{})
          |> Enum.filter(fn {path, _bytes} -> String.starts_with?(path, dir) end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {path, bytes} ->
            %{
              "path" => path,
              "size" => byte_size(bytes),
              "hash" => Whiteboards.revision_for(bytes)
            }
          end)

        {:ok, %{"files" => files, "next_cursor" => nil}}
      end)
    end

    def read_agent_file(workspace, path, max_bytes) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn store ->
        case get_in(store, [group_id, path]) do
          bytes when is_binary(bytes) and byte_size(bytes) <= max_bytes -> {:ok, bytes}
          bytes when is_binary(bytes) -> {:error, :too_large}
          nil -> {:error, :not_found}
        end
      end)
    end

    def write_agent_file(workspace, path, bytes) do
      group_id = workspace["default_group_id"]

      Agent.update(__MODULE__, fn store ->
        group_files = Map.get(store, group_id, %{})
        Map.put(store, group_id, Map.put(group_files, path, bytes))
      end)

      {:ok, %{"path" => path, "size" => byte_size(bytes)}}
    end

    def delete_agent_file(workspace, path, _opts) do
      group_id = workspace["default_group_id"]

      Agent.get_and_update(__MODULE__, fn store ->
        group_files = Map.get(store, group_id, %{})

        if Map.has_key?(group_files, path) do
          {{:ok, %{"deleted" => true}}, Map.put(store, group_id, Map.delete(group_files, path))}
        else
          {{:error, :not_found}, store}
        end
      end)
    end
  end

  defmodule FakeGroupDirectory do
    def get_group(group_id),
      do: {:ok, %{"group_id" => group_id, "router_agent_id" => "agt_router_#{group_id}"}}
  end

  defmodule FakeTaskStarter do
    use Agent

    def start_link do
      Agent.start_link(fn -> %{calls: [], by_request_id: %{}, seq: 0} end, name: __MODULE__)
    end

    def stop do
      case Process.whereis(__MODULE__) do
        pid when is_pid(pid) -> Agent.stop(pid)
        nil -> :ok
      end
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

    def start_from_window(group_id, router, user_id, request_id, asked) do
      Agent.get_and_update(__MODULE__, fn state ->
        call = %{
          group_id: group_id,
          router: router,
          user_id: user_id,
          request_id: request_id,
          asked: asked
        }

        case Map.fetch(state.by_request_id, {group_id, user_id, request_id}) do
          {:ok, existing_task_id} ->
            {{:ok, %{"conversation_id" => existing_task_id}},
             %{state | calls: [call | state.calls]}}

          :error ->
            seq = state.seq + 1
            task_id = "cnv1_wb_task_#{seq}"

            next_state = %{
              state
              | seq: seq,
                calls: [call | state.calls],
                by_request_id:
                  Map.put(state.by_request_id, {group_id, user_id, request_id}, task_id)
            }

            {{:ok, %{"conversation_id" => task_id}}, next_state}
        end
      end)
    end
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)

    {:ok, _} = FakeSalixVfs.start_link()
    {:ok, _} = FakeTaskStarter.start_link()

    prev_salix = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_starter = SystemsRuntime.get_env(:comma_web, :whiteboard_task_starter)
    prev_dir = SystemsRuntime.get_env(:comma_web, :whiteboard_group_directory)

    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixVfs)
    SystemsRuntime.put_env(:comma_web, :whiteboard_task_starter, FakeTaskStarter)
    SystemsRuntime.put_env(:comma_web, :whiteboard_group_directory, FakeGroupDirectory)

    on_exit(fn ->
      restore_env(:comma_core, :salix_client, prev_salix)
      restore_env(:comma_web, :whiteboard_task_starter, prev_starter)
      restore_env(:comma_web, :whiteboard_group_directory, prev_dir)
      FakeTaskStarter.stop()
      FakeSalixVfs.stop()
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

    # Empty list -> 200 {"whiteboards": []}
    assert %{status: 200, body: %{"whiteboards" => []}} = request(:get, list_url, ctx.owner)
    assert %{status: 200, body: %{"whiteboards" => []}} = request(:get, list_url, ctx.viewer)

    # Viewer cannot PUT or DELETE -> 403
    assert %{status: 403} = request(:put, board_url, ctx.viewer, json: %{"board" => board})
    assert %{status: 403} = request(:delete, board_url, ctx.viewer)

    # Owner PUT -> 200 with ETag
    resp = request(:put, board_url, ctx.owner, json: %{"board" => board})
    assert resp.status == 200
    rev = resp.body["revision"]
    assert rev =~ ~r/\A[0-9a-f]{16}\z/
    assert header(resp, "etag") == ~s("#{rev}")

    # Viewer can GET board and list
    get_resp = request(:get, board_url, ctx.viewer)
    assert get_resp.status == 200
    assert get_resp.body["revision"] == rev
    assert header(get_resp, "etag") == ~s("#{rev}")

    assert %{status: 200, body: %{"whiteboards" => [%{"id" => "wb_auth_01", "revision" => ^rev}]}} =
             request(:get, list_url, ctx.viewer)

    # Member can update with matching If-Match, and delete
    updated = sample_board("wb_auth_01", %{"title" => "Member Edit"})

    put_resp =
      request(:put, board_url, ctx.member,
        json: %{"board" => updated},
        headers: [{"if-match", ~s("#{rev}")}]
      )

    assert put_resp.status == 200
    assert put_resp.body["revision"] != rev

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

    # Delete is idempotent -> 200 {"deleted": true}
    assert %{status: 200, body: %{"deleted" => true}} = request(:delete, board_url, ctx.owner)
    assert %{status: 404} = request(:get, board_url, ctx.owner)
    assert %{status: 200, body: %{"deleted" => true}} = request(:delete, board_url, ctx.owner)
  end

  test "edit-tasks enforces viewer 403, validates all 4 actions, requires prompt for quick_edit, and is idempotent on client_request_id",
       ctx do
    url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_edit_01/edit-tasks"
    upload_path = valid_upload_path("cloak.png")

    base = %{
      "client_request_id" => "wb-edit-req-1",
      "action" => "remove_bg",
      "source_node_id" => "n_01",
      "source_file_path" => upload_path,
      "source_title" => "斗篷外套-奶白色柔和版"
    }

    # Unauthenticated -> 401
    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(:post, url, json: base, retry: false)

    # Viewer -> 403
    assert %{status: 403} = request(:post, url, ctx.viewer, json: base)

    # Outsider -> 404
    assert %{status: 404} = request(:post, url, ctx.outsider, json: base)

    # Invalid action -> 400
    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "action", "unknown_op"))

    # Invalid source_file_path -> 400
    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.put(base, "source_file_path", "/etc/passwd")
             )

    # quick_edit missing/blank prompt -> 400
    assert %{status: 400} =
             request(:post, url, ctx.owner, json: Map.put(base, "action", "quick_edit"))

    assert %{status: 400} =
             request(:post, url, ctx.owner,
               json: Map.merge(base, %{"action" => "quick_edit", "prompt" => "   "})
             )

    # All 4 actions succeed with 201 and pass workspace file + whiteboard_edit_context
    for {action, extra} <- [
          {"remove_bg", %{}},
          {"upscale", %{}},
          {"split_layers", %{}},
          {"quick_edit", %{"prompt" => "Change background to warm studio light"}}
        ] do
      payload =
        base
        |> Map.put("action", action)
        |> Map.put("client_request_id", "wb-req-#{action}")
        |> Map.merge(extra)

      resp = request(:post, url, ctx.owner, json: payload)
      assert resp.status == 201
      assert is_binary(resp.body["task_id"])
      assert resp.body["group_id"] == ctx.group_id
      assert resp.body["board_id"] == "wb_edit_01"
      assert resp.body["source_node_id"] == "n_01"
      assert resp.body["action"] == action
      assert is_binary(resp.body["title"]) and resp.body["title"] != ""
    end

    # Verify calls handed to SalixIM.ModelMentionTask.start_from_window/5
    calls = FakeTaskStarter.calls()
    assert length(calls) == 4

    for call <- calls do
      assert call.group_id == ctx.group_id
      assert call.user_id == ctx.owner_user["id"]
      assert call.asked[:text] =~ "(workspace file: #{upload_path})"
      assert call.asked[:text] =~ "<whiteboard_edit_context "
      assert call.asked[:text] =~ ~s(board_id="wb_edit_01")
      assert call.asked[:text] =~ ~s(source_node_id="n_01")
    end

    # Idempotency on client_request_id returns same task_id
    first = request(:post, url, ctx.owner, json: Map.put(base, "client_request_id", "idem-1"))
    second = request(:post, url, ctx.owner, json: Map.put(base, "client_request_id", "idem-1"))
    assert first.status == 201
    assert second.status == 201
    assert first.body["task_id"] == second.body["task_id"]
  end

  test "standard (personal) workspace supports full whiteboard CRUD and edit-tasks", %{
    owner_user: owner_user,
    owner: owner_session
  } do
    personal_ws = workspace!(owner_user, "standard")
    list_url = "/v1/comma/groups/#{personal_ws.salix_group_id}/whiteboards"
    board_url = "#{list_url}/wb_personal_01"
    board = sample_board("wb_personal_01")

    assert %{status: 200, body: %{"whiteboards" => []}} = request(:get, list_url, owner_session)

    put_resp = request(:put, board_url, owner_session, json: %{"board" => board})
    assert put_resp.status == 200
    assert %{status: 200, body: %{"board" => ^board}} = request(:get, board_url, owner_session)

    edit_url =
      "/v1/comma/workspaces/#{personal_ws.id}/whiteboards/wb_personal_01/edit-tasks"

    edit_resp =
      request(:post, edit_url, owner_session,
        json: %{
          "client_request_id" => "personal-edit-1",
          "action" => "upscale",
          "source_node_id" => "n_01",
          "source_file_path" => valid_upload_path("personal.png"),
          "source_title" => "Personal Image"
        }
      )

    assert edit_resp.status == 201
    assert edit_resp.body["group_id"] == personal_ws.salix_group_id
    assert edit_resp.body["title"] == "超清放大 · Personal Image"
  end

  test "restricted sessions are rejected with 403 on all whiteboard read, write, delete, and edit-task routes",
       ctx do
    {:ok, restricted_session} =
      Accounts.create_session(ctx.owner_user["id"],
        restricted: true,
        session_source: "ops_api"
      )

    list_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards"
    board_url = "#{list_url}/wb_restricted_01"
    edit_url = "/v1/comma/workspaces/#{ctx.workspace.id}/whiteboards/wb_restricted_01/edit-tasks"
    board = sample_board("wb_restricted_01")

    assert %{status: 200} = request(:put, board_url, ctx.owner, json: %{"board" => board})

    assert %{status: 403} = request(:get, list_url, restricted_session)
    assert %{status: 403} = request(:get, board_url, restricted_session)

    assert %{status: 403} =
             request(:put, board_url, restricted_session, json: %{"board" => board})

    assert %{status: 403} = request(:delete, board_url, restricted_session)

    assert %{status: 403} =
             request(:post, edit_url, restricted_session,
               json: %{
                 "client_request_id" => "restricted-edit-1",
                 "action" => "remove_bg",
                 "source_node_id" => "n_01",
                 "source_file_path" => valid_upload_path("restricted.png")
               }
             )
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
