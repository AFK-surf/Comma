defmodule CommaWeb.WhiteboardCollabTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Ecto.Query

  alias Comma.{Accounts, CollaborationGuests, Repo, Whiteboards}

  alias Comma.Data.{
    CollaborationGuestSession,
    TaskCollaborator,
    Workspace,
    WorkspaceMembership
  }

  alias CommaWeb.{PubSubNotifier, WhiteboardAiActivity, WhiteboardRealtimeSocket}
  alias SalixStore.Ids

  defmodule FakeSalixVfs do
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(
        fn -> %{store: %{}, conversations: %{}, messages: %{}} end,
        name: __MODULE__
      )
    end

    def put_raw_file(group_id, path, bytes) do
      Agent.update(__MODULE__, fn state ->
        group_files = Map.get(state.store, group_id, %{})
        %{state | store: Map.put(state.store, group_id, Map.put(group_files, path, bytes))}
      end)
    end

    def put_message(group_id, conversation_id, message_id, message) do
      Agent.update(__MODULE__, fn state ->
        conv_msgs = get_in(state.messages, [group_id, conversation_id]) || %{}
        next_conv = Map.put(conv_msgs, message_id, Map.put(message, "message_id", message_id))
        group_msgs = Map.get(state.messages, group_id, %{})

        %{
          state
          | messages:
              Map.put(state.messages, group_id, Map.put(group_msgs, conversation_id, next_conv))
        }
      end)
    end

    def put_conversation(group_id, conversation_id, attrs) do
      Agent.update(__MODULE__, fn state ->
        group_convs = Map.get(state.conversations, group_id, %{})

        conv =
          Map.merge(
            %{
              "conversation_id" => conversation_id,
              "group_id" => group_id,
              "kind" => "agent_task",
              "status" => "running"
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

    def get_group_conversation_message(workspace, conversation_id, message_id) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.messages, [group_id, conversation_id, message_id]) do
          %{} = msg -> {:ok, msg}
          nil -> {:error, :not_found}
        end
      end)
    end

    def list_group_conversation_message_page(workspace, conversation_id, _opts) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        msgs =
          state.messages
          |> get_in([group_id, conversation_id])
          |> case do
            %{} = map -> Map.values(map)
            _ -> []
          end

        {:ok, %{"messages" => msgs, "has_older" => false}}
      end)
    end

    def read_agent_file(workspace, path, max_bytes) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.store, [group_id, path]) do
          bytes when is_binary(bytes) and byte_size(bytes) <= max_bytes -> {:ok, bytes}
          bytes when is_binary(bytes) -> {:error, :too_large}
          nil -> {:error, :not_found}
        end
      end)
    end

    def agent_file_ref(workspace, path) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.store, [group_id, path]) do
          bytes when is_binary(bytes) ->
            {:ok,
             %{
               agent_id: workspace["default_agent_id"] || "agt_wb_test",
               ref: %{"path" => path, "size" => byte_size(bytes)}
             }}

          nil ->
            {:error, :not_found}
        end
      end)
    end

    def stream_agent_blob(workspace, _agent_id, %{"path" => path}, range) do
      group_id = workspace["default_group_id"]

      Agent.get(__MODULE__, fn state ->
        case get_in(state.store, [group_id, path]) do
          bytes when is_binary(bytes) ->
            slice =
              case range do
                nil -> bytes
                {offset, length} -> binary_part(bytes, offset, length)
              end

            {:ok, [slice], byte_size(slice)}

          nil ->
            {:error, :not_found}
        end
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

    def write_agent_file_stream(workspace, path, stream) do
      bytes = IO.iodata_to_binary(Enum.to_list(stream))
      write_agent_file(workspace, path, bytes)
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
  end

  defmodule FakeHostedModelPolicy do
    @behaviour SalixAgent.HostedModelPolicy
    def policy(_account_id), do: {:ok, %{"mode" => "unrestricted"}}
  end

  defmodule FakeMediaResolver do
    @behaviour SalixAgent.MediaResolver

    def resolve(_agent_id) do
      {:ok,
       %{
         "image_config" => %{
           "provider" => "openai",
           "model" => "gpt-image-1",
           "credential_scope" => "platform",
           "provider_config" => %{"base_url" => "https://image.example.test"}
         }
       }}
    end
  end

  defmodule FakeGroupContext do
    @behaviour SalixAgent.GroupContext
    def list(_tenant_id), do: []

    def get(_group_id, _tenant_id),
      do: {:ok, %{"billing_owner" => %{"billing_account_id" => "acct_wb"}}}
  end

  defmodule FakeImageOpRunner do
    @png_bytes <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8,
                 6, 0, 0, 0, 31, 21, 196, 137>>

    def png_bytes, do: @png_bytes

    def generate_image(_prompt, _opts, _identity) do
      {:ok, %{b64: Base.encode64(@png_bytes), mime_type: "image/png"}}
    end
  end

  defmodule ImageBilling do
    def acquire(_request), do: {:ok, %{id: "collab-image-hold"}}
    def settle(_job, 1), do: :ok
    def fail(_job), do: :ok
  end

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    start_supervised!(FakeSalixVfs)
    SystemsRuntime.Test.put_env(:salix_agent, :media_billing_mod, ImageBilling)

    prev =
      for {app, key} <- [
            {:comma_core, :salix_client},
            {:comma_web, :whiteboard_image_op_runner},
            {:salix_agent, :hosted_model_policy_mod},
            {:salix_agent, :media_resolver},
            {:salix_agent, :group_context_mod}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixVfs)
    SystemsRuntime.put_env(:comma_web, :whiteboard_image_op_runner, FakeImageOpRunner)
    SystemsRuntime.put_env(:salix_agent, :hosted_model_policy_mod, FakeHostedModelPolicy)
    SystemsRuntime.put_env(:salix_agent, :media_resolver, FakeMediaResolver)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, FakeGroupContext)

    on_exit(fn ->
      for {app, key, val} <- prev do
        if is_nil(val),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, val)
      end

      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    {host_user, host_session} = user!("Host User")
    {viewer_user, viewer_session} = user!("Viewer User")
    {collab_user, collab_session} = user!("Collab User")
    {_outsider_user, outsider_session} = user!("Outsider User")

    workspace = workspace!(host_user)
    member!(workspace, viewer_user, "viewer")

    task_a = "cnv1_collab_wb_a"
    task_b = "cnv1_collab_wb_b"
    FakeSalixVfs.put_conversation(workspace.salix_group_id, task_a, %{"status" => "running"})
    FakeSalixVfs.put_conversation(workspace.salix_group_id, task_b, %{"status" => "running"})

    collab_row = collaborator!(workspace, host_user, collab_user, task_a)

    {guest_row, guest_session, guest_token} =
      guest!(workspace, host_user, task_a, "guest.wb@example.com", "Guest Alice")

    %{
      workspace: workspace,
      group_id: workspace.salix_group_id,
      task_a: task_a,
      task_b: task_b,
      host_user: host_user,
      host: host_session,
      viewer_user: viewer_user,
      viewer: viewer_session,
      collab_user: collab_user,
      collab: collab_session,
      collab_row: collab_row,
      outsider: outsider_session,
      guest_row: guest_row,
      guest_session: guest_session,
      guest_token: guest_token
    }
  end

  test "durable plane clamps 2030 bad-clock HLCs, blocks zombie nodes via tombstones, prunes >7d tombstones, and broadcasts whiteboard_rev",
       ctx do
    board_id = ctx.task_a
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    server_before_ms = SystemsClock.system_time(:millisecond)
    future_2030_ms = 1_893_456_000_000
    expired_deleted_ms = server_before_ms - Whiteboards.tombstone_ttl_ms() - 60_000

    board_v1 =
      sample_board(board_id, %{
        "nodes" => [
          %{
            "id" => "n_future",
            "kind" => "image",
            "x" => 10.0,
            "y" => 20.0,
            "w" => 100.0,
            "h" => 100.0,
            "hlc" => "#{future_2030_ms}:0007:bad_clock_actor",
            "field_hlcs" => %{
              "rect" => "#{future_2030_ms}:0009:bad_clock_actor",
              "title" => "#{server_before_ms - 100}:0001:good_actor"
            },
            "updated_at_ms" => server_before_ms
          },
          %{
            "id" => "n_zombie",
            "kind" => "image",
            "x" => 0.0,
            "y" => 0.0,
            "w" => 50.0,
            "h" => 50.0,
            "hlc" => "#{server_before_ms - 500}:0001:stale_actor",
            "updated_at_ms" => server_before_ms - 500
          },
          %{
            "id" => "n_reborn",
            "kind" => "image",
            "x" => 5.0,
            "y" => 5.0,
            "w" => 50.0,
            "h" => 50.0,
            "hlc" => "#{server_before_ms}:0005:fresh_actor",
            "updated_at_ms" => server_before_ms
          }
        ],
        "tombstones" => %{
          "n_zombie" => %{
            "hlc" => "#{server_before_ms - 100}:0002:deleter",
            "deleted_at_ms" => server_before_ms - 100
          },
          "n_reborn" => %{
            "hlc" => "#{server_before_ms - 1000}:0001:deleter",
            "deleted_at_ms" => server_before_ms - 1000
          },
          "n_expired_tombstone" => %{
            "hlc" => "#{expired_deleted_ms}:0001:old_deleter",
            "deleted_at_ms" => expired_deleted_ms
          }
        }
      })

    res =
      req(ctx.host, :put, "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}",
        headers: [{"if-match", "none"}, {"x-whiteboard-conn-id", "wbc_origin_1"}],
        json: %{"board" => board_v1}
      )

    server_after_ms = SystemsClock.system_time(:millisecond)

    assert res.status == 200
    saved = res.body["board"]
    rev1 = res.body["revision"]
    assert is_binary(rev1) and byte_size(rev1) == 64

    # Zombie node with node_hlc <= tombstone.hlc was silently discarded; reborn node survived
    node_ids = Enum.map(saved["nodes"], & &1["id"])
    assert "n_future" in node_ids
    assert "n_reborn" in node_ids
    refute "n_zombie" in node_ids

    # Year 2030 clock skew was clamped down to server_now_ms + 5_000
    future_node = Enum.find(saved["nodes"], &(&1["id"] == "n_future"))
    {:ok, {clamped_ms, 7, "bad_clock_actor"}} = Whiteboards.parse_hlc(future_node["hlc"])
    assert clamped_ms >= server_before_ms + Whiteboards.max_clock_skew_ms()
    assert clamped_ms <= server_after_ms + Whiteboards.max_clock_skew_ms()
    assert clamped_ms < future_2030_ms

    {:ok, {rect_clamped_ms, 9, "bad_clock_actor"}} =
      Whiteboards.parse_hlc(future_node["field_hlcs"]["rect"])

    assert rect_clamped_ms == clamped_ms

    # Expired (>7 days) tombstone was auto-pruned; active tombstones kept
    assert Map.has_key?(saved["tombstones"], "n_zombie")
    assert Map.has_key?(saved["tombstones"], "n_reborn")
    refute Map.has_key?(saved["tombstones"], "n_expired_tombstone")

    # Post-commit PubSub broadcast received
    assert_received {:whiteboard_rev,
                     %{
                       board_id: ^board_id,
                       prev_revision: "none",
                       revision: ^rev1,
                       actor_id: actor_id,
                       conn_id: "wbc_origin_1"
                     }}

    assert actor_id == ctx.host_user["id"]
  end

  test "collaborator whiteboard routes enforce canonical wb_<task_id> pinning, cross-task 404, closed 404/403, removed 404, crop image-ops, and CAS",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    board_id_b = Whiteboards.canonical_task_board_id(ctx.task_b)
    collab_url_a = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    collab_url_b = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_b}/whiteboard"
    group_url_a = "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id_a}"

    # Collaborator CANNOT hit group-wide whiteboard endpoints (strictly 404)
    assert req(ctx.collab, :get, group_url_a).status == 404

    assert req(ctx.collab, :put, group_url_a,
             headers: [{"if-match", "none"}],
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status == 404

    # Collaborator CANNOT access another task_b in the same host group (cross-task 404)
    assert req(ctx.collab, :get, collab_url_b).status == 404

    assert req(ctx.collab, :put, collab_url_b,
             headers: [{"if-match", "none"}],
             json: %{"board" => sample_board(board_id_b, %{"conversation_id" => ctx.task_b})}
           ).status == 404

    assert req(ctx.collab, :post, "#{collab_url_b}/realtime-ticket").status == 404

    # Missing If-Match -> 428
    assert req(ctx.collab, :put, collab_url_a,
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status ==
             428

    # Valid PUT with If-Match: "none" -> 200 + ETag (with a board-scoped upload node)
    upload_name = "ABCDEFGHIJKLMNOPQRSTUV-wb-upload-#{board_id_a}-photo.png"
    upload_path = "/uploads/" <> upload_name
    secret_upload_name = "ZZZZZZZZZZZZZZZZZZZZZZ-secret.png"
    secret_upload_path = "/uploads/" <> secret_upload_name
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())
    FakeSalixVfs.put_raw_file(ctx.group_id, secret_upload_path, FakeImageOpRunner.png_bytes())

    # Collaborator CANNOT sneak an unrelated host VFS path onto the board (strictly 403)
    assert req(ctx.collab, :put, collab_url_a,
             headers: [{"if-match", "none"}],
             json: %{
               "board" =>
                 sample_board(board_id_a, %{
                   "conversation_id" => ctx.task_a,
                   "nodes" => [
                     %{
                       "id" => "n_bad",
                       "kind" => "image",
                       "x" => 0.0,
                       "y" => 0.0,
                       "w" => 100.0,
                       "h" => 100.0,
                       "asset" => %{"file_path" => secret_upload_path}
                     }
                   ]
                 })
             }
           ).status == 403

    board_with_upload =
      sample_board(board_id_a, %{
        "conversation_id" => ctx.task_a,
        "nodes" => [
          %{
            "id" => "n_01",
            "kind" => "image",
            "x" => 10.0,
            "y" => 20.0,
            "w" => 100.0,
            "h" => 100.0,
            "asset" => %{"file_path" => upload_path}
          }
        ]
      })

    put_res =
      req(ctx.collab, :put, collab_url_a,
        headers: [{"if-match", "none"}],
        json: %{"board" => board_with_upload}
      )

    assert put_res.status == 200
    rev = put_res.body["revision"]
    assert header(put_res, "etag") == ~s("#{rev}")

    # GET returns board + ETag
    get_res = req(ctx.collab, :get, collab_url_a)
    assert get_res.status == 200
    assert get_res.body["revision"] == rev
    assert header(get_res, "etag") == ~s("#{rev}")

    # Stale If-Match -> 412 with current revision & board
    stale_res =
      req(ctx.collab, :put, collab_url_a,
        headers: [{"if-match", String.duplicate("0", 64)}],
        json: %{"board" => sample_board(board_id_a, %{"title" => "Stale"})}
      )

    assert stale_res.status == 412
    assert stale_res.body["revision"] == rev

    # Realtime ticket for collaborator -> 200, can_write: true, and collaboration avatar_url (not /me/avatar/)
    Repo.insert!(%Comma.Accounts.UserAvatar{
      id: "avt_collab_1",
      user_id: ctx.collab_user["id"],
      object_key: "avatars/avt_collab_1.png",
      content_type: "image/png",
      byte_size: 64,
      status: "active"
    })

    from(u in Comma.Accounts.User, where: u.id == ^ctx.collab_user["id"])
    |> Repo.update_all(set: [avatar_id: "avt_collab_1"])

    ticket_res = req(ctx.collab, :post, "#{collab_url_a}/realtime-ticket")
    assert ticket_res.status == 200
    assert is_binary(ticket_res.body["ticket"])
    assert ticket_res.body["actor"]["can_write"] == true
    assert ticket_res.body["actor"]["role"] == "collaborator"
    assert ticket_res.body["actor"]["is_guest"] == false

    assert ticket_res.body["actor"]["avatar_url"] ==
             "/v1/comma/whiteboards/#{ctx.group_id}/#{board_id_a}/avatars/#{ctx.collab_user["id"]}/avt_collab_1"

    # Unreferenced upload in host group is strictly blocked (404) on image-ops, video-export, and whiteboard/uploads/:name
    assert req(ctx.collab, :post, "#{collab_url_a}/image-ops",
             json: %{
               "client_request_id" => "req_unref_1",
               "action" => "remove_bg",
               "source_node_id" => "n_01",
               "source_file_path" => secret_upload_path
             }
           ).status == 404

    assert req(ctx.collab, :post, "#{collab_url_a}/video-export",
             json: %{
               "source_file_path" => "/uploads/ZZZZZZZZZZZZZZZZZZZZZZ-secret.mp4",
               "trim_start_ms" => 0,
               "trim_end_ms" => 1000
             }
           ).status == 404

    assert req(ctx.collab, :get, "#{collab_url_a}/uploads/#{secret_upload_name}").status == 404

    # Temporary crop upload scoped to this board is allowed on image-ops when source_node_id exists on the board
    crop_upload_path = "/uploads/DDDDDDDDDDDDDDDDDDDDDD-wb-crop-#{board_id_a}-n_01.png"
    other_board_crop_path = "/uploads/EEEEEEEEEEEEEEEEEEEEEE-wb-crop-#{board_id_b}-n_01.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, crop_upload_path, FakeImageOpRunner.png_bytes())
    FakeSalixVfs.put_raw_file(ctx.group_id, other_board_crop_path, FakeImageOpRunner.png_bytes())

    crop_ok =
      req(ctx.collab, :post, "#{collab_url_a}/image-ops",
        json: %{
          "client_request_id" => "req_crop_ok_1",
          "action" => "remove_bg",
          "source_node_id" => "n_01",
          "source_file_path" => crop_upload_path
        }
      )

    assert crop_ok.status == 200
    assert crop_ok.body["task_conversation_id"] == ctx.task_a

    # Crop upload with nonexistent source_node_id -> 404
    assert req(ctx.collab, :post, "#{collab_url_a}/image-ops",
             json: %{
               "client_request_id" => "req_crop_bad_node",
               "action" => "remove_bg",
               "source_node_id" => "n_nonexistent",
               "source_file_path" => crop_upload_path
             }
           ).status == 404

    # Crop upload belonging to another task/board -> strictly 404
    assert req(ctx.collab, :post, "#{collab_url_a}/image-ops",
             json: %{
               "client_request_id" => "req_crop_other_task",
               "action" => "remove_bg",
               "source_node_id" => "n_01",
               "source_file_path" => other_board_crop_path
             }
           ).status == 404

    # Referenced upload is readable via whitelisted collaborator whiteboard/uploads/:name route
    media_res = req(ctx.collab, :get, "#{collab_url_a}/uploads/#{upload_name}")
    assert media_res.status == 200
    assert header(media_res, "cache-control") == "private, no-store"
    assert media_res.body == FakeImageOpRunner.png_bytes()

    # Collaborator image-ops pinned to task_a: mismatched task_conversation_id -> 404
    assert req(ctx.collab, :post, "#{collab_url_a}/image-ops",
             json: %{
               "client_request_id" => "req_cross_1",
               "task_conversation_id" => ctx.task_b,
               "action" => "remove_bg",
               "source_node_id" => "n_01",
               "source_file_path" => upload_path
             }
           ).status == 404

    ok_img =
      req(ctx.collab, :post, "#{collab_url_a}/image-ops",
        json: %{
          "client_request_id" => "req_ok_1",
          "action" => "remove_bg",
          "source_node_id" => "n_01",
          "source_file_path" => upload_path
        }
      )

    assert ok_img.status == 200
    assert ok_img.body["task_conversation_id"] == ctx.task_a

    # Collaborator video-export with mismatched task_conversation_id -> 404
    assert req(ctx.collab, :post, "#{collab_url_a}/video-export",
             json: %{
               "task_conversation_id" => ctx.task_b,
               "source_file_path" => "/uploads/ABCDEFGHIJKLMNOPQRSTUV-clip.mp4",
               "trim_start_ms" => 0,
               "trim_end_ms" => 1000
             }
           ).status == 404

    # Closed (cancelled/archived) task -> read-only GET & uploads stay 200; writes stay 404/403; deleted -> 404
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "cancelled"})
    assert req(ctx.collab, :get, collab_url_a).status == 200
    assert req(ctx.collab, :get, "#{collab_url_a}/uploads/#{upload_name}").status == 200

    assert req(ctx.collab, :put, collab_url_a,
             headers: [{"if-match", rev}],
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status == 404

    assert req(ctx.collab, :post, "#{collab_url_a}/realtime-ticket").status == 404

    assert req(ctx.collab, :post, "#{collab_url_a}/image-ops",
             json: %{
               "client_request_id" => "req_closed_1",
               "action" => "remove_bg",
               "source_node_id" => "n_01",
               "source_file_path" => upload_path
             }
           ).status == 403

    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "deleted"})
    assert req(ctx.collab, :get, collab_url_a).status == 404
    assert req(ctx.collab, :get, "#{collab_url_a}/uploads/#{upload_name}").status == 404

    # Re-open task, then remove collaborator -> uniform 404
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "running"})

    from(c in TaskCollaborator, where: c.id == ^ctx.collab_row.id)
    |> Repo.update_all(set: [status: "removed"])

    assert req(ctx.collab, :get, collab_url_a).status == 404
    assert req(ctx.collab, :post, "#{collab_url_a}/realtime-ticket").status == 404
  end

  test "external email guest whiteboard routes enforce CORS (PUT/If-Match/ETag), canonical wb_<task_id>, CAS, closed 404, and expired/revoked 401",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    wb_url = "/v1/comma/public/collaborations/task/whiteboard"
    ticket_url = "#{wb_url}/realtime-ticket"

    # CORS preflight allows PUT & If-Match and exposes ETag
    preflight = public_req(:options, wb_url)
    assert preflight.status == 204
    assert header(preflight, "access-control-allow-methods") =~ "PUT"
    assert header(preflight, "access-control-allow-headers") =~ "if-match"
    assert header(preflight, "access-control-expose-headers") =~ "etag"

    # Unauthenticated -> 401
    assert public_req(:get, wb_url).status == 401

    # Missing If-Match -> 428
    assert guest_req(ctx.guest_token, :put, wb_url,
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status ==
             428

    # PUT with If-Match: "none" -> 200 with ETag & exposed header (including board-scoped upload)
    upload_name = "BBBBBBBBBBBBBBBBBBBBBB-wb-upload-#{board_id_a}-photo.png"
    upload_path = "/uploads/" <> upload_name
    secret_upload_name = "YYYYYYYYYYYYYYYYYYYYYY-secret.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())

    FakeSalixVfs.put_raw_file(
      ctx.group_id,
      "/uploads/" <> secret_upload_name,
      FakeImageOpRunner.png_bytes()
    )

    guest_board =
      sample_board(board_id_a, %{
        "conversation_id" => ctx.task_a,
        "nodes" => [
          %{
            "id" => "n_guest_1",
            "kind" => "image",
            "x" => 0.0,
            "y" => 0.0,
            "w" => 64.0,
            "h" => 64.0,
            "asset" => %{"file_path" => upload_path}
          }
        ]
      })

    put_res =
      guest_req(ctx.guest_token, :put, wb_url,
        headers: [{"if-match", "none"}],
        json: %{"board" => guest_board}
      )

    assert put_res.status == 200
    rev = put_res.body["revision"]
    assert header(put_res, "etag") == ~s("#{rev}")
    assert header(put_res, "access-control-expose-headers") =~ "etag"

    # Guest whitelisted whiteboard upload route: unreferenced -> 404, referenced -> 200 & Range 206 via query token
    assert public_req(:get, "#{wb_url}/uploads/#{secret_upload_name}?token=#{ctx.guest_token}").status ==
             404

    guest_media = public_req(:get, "#{wb_url}/uploads/#{upload_name}?token=#{ctx.guest_token}")
    assert guest_media.status == 200
    assert guest_media.body == FakeImageOpRunner.png_bytes()

    guest_range =
      public_req(:get, "#{wb_url}/uploads/#{upload_name}?token=#{ctx.guest_token}",
        headers: [{"range", "bytes=0-7"}]
      )

    assert guest_range.status == 206
    assert guest_range.body == binary_part(FakeImageOpRunner.png_bytes(), 0, 8)

    # GET returns the board pinned to canonical wb_<task_a>
    get_res = guest_req(ctx.guest_token, :get, wb_url)
    assert get_res.status == 200
    assert get_res.body["board"]["id"] == board_id_a
    assert header(get_res, "etag") == ~s("#{rev}")

    # Stale If-Match -> 412
    assert guest_req(ctx.guest_token, :put, wb_url,
             headers: [{"if-match", String.duplicate("a", 64)}],
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status == 412

    # Guest realtime ticket -> 200 with is_guest: true, can_write: true
    t_res = guest_req(ctx.guest_token, :post, ticket_url)
    assert t_res.status == 200
    assert t_res.body["actor"]["is_guest"] == true
    assert t_res.body["actor"]["can_write"] == true
    assert t_res.body["actor"]["display_name"] == "Guest Alice"

    # Archived/cancelled task -> read-only GET & uploads stay 200; PUT & realtime-ticket stay 404; deleted -> 404
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "archived"})
    assert guest_req(ctx.guest_token, :get, wb_url).status == 200

    assert public_req(:get, "#{wb_url}/uploads/#{upload_name}?token=#{ctx.guest_token}").status ==
             200

    assert guest_req(ctx.guest_token, :put, wb_url,
             headers: [{"if-match", rev}],
             json: %{"board" => sample_board(board_id_a, %{"conversation_id" => ctx.task_a})}
           ).status == 404

    assert guest_req(ctx.guest_token, :post, ticket_url).status == 404

    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "deleted"})
    assert guest_req(ctx.guest_token, :get, wb_url).status == 404

    assert public_req(:get, "#{wb_url}/uploads/#{upload_name}?token=#{ctx.guest_token}").status ==
             404

    # Re-open task, expire guest session -> 401
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "running"})
    past = DateTime.add(SystemsClock.utc_now(), -60, :second)

    from(s in CollaborationGuestSession, where: s.id == ^ctx.guest_session.id)
    |> Repo.update_all(set: [expires_at: past])

    assert guest_req(ctx.guest_token, :get, wb_url).status == 401

    assert guest_req(ctx.guest_token, :put, wb_url, headers: [{"if-match", rev}], json: %{}).status ==
             401

    assert guest_req(ctx.guest_token, :post, ticket_url).status == 401
  end

  test "realtime WebSocket enforces read-only viewer can_write: false, 4KiB frame bound, token bucket, PubSub rev, instant 4004, silence 4008, and lifetime 4010",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    ticket_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"

    # Non-WS upgrade -> 426; bad ticket -> 401
    assert public_req(:get, "/v1/comma/whiteboard-realtime?ticket=bad").status == 426

    assert public_req(:get, "/v1/comma/whiteboard-realtime?ticket=bad",
             headers: [{"upgrade", "websocket"}]
           ).status == 401

    # Outsider cannot mint ticket -> 404
    assert req(ctx.outsider, :post, ticket_url).status == 404

    # Viewer gets can_write: false
    viewer_ticket_res = req(ctx.viewer, :post, ticket_url)
    assert viewer_ticket_res.status == 200
    assert viewer_ticket_res.body["actor"]["can_write"] == false
    viewer_ticket = viewer_ticket_res.body["ticket"]

    # Ticket is single-use
    {:ok, viewer_init} = WhiteboardRealtimeSocket.redeem_ticket(viewer_ticket)
    assert {:error, :invalid_ticket} = WhiteboardRealtimeSocket.redeem_ticket(viewer_ticket)

    # Owner gets can_write: true
    owner_ticket_res = req(ctx.host, :post, ticket_url)
    assert owner_ticket_res.status == 200
    assert owner_ticket_res.body["actor"]["can_write"] == true
    {:ok, owner_init} = WhiteboardRealtimeSocket.redeem_ticket(owner_ticket_res.body["ticket"])

    # Init owner socket -> subscribes self() to PubSub topic, returns hello with activities (no peers) and no join broadcast
    assert {:push, {:text, hello_json}, owner_state} = WhiteboardRealtimeSocket.init(owner_init)
    hello = Jason.decode!(hello_json)
    assert hello["t"] == "hello"
    assert hello["conn_id"] == owner_init.conn_id
    assert is_integer(hello["server_now_ms"])
    refute Map.has_key?(hello, "peers")
    assert hello["activities"] == []

    owner_conn_id = owner_init.conn_id
    refute_received {:wb_peer_join, ^owner_conn_id, _}

    # Ping -> Pong
    assert {:push, {:text, pong_json}, owner_state} =
             WhiteboardRealtimeSocket.handle_in({~s({"t":"ping"}), opcode: :text}, owner_state)

    assert %{"t" => "pong", "server_now_ms" => _} = Jason.decode!(pong_json)

    # Human cursor frames are ignored and never broadcast
    assert {:ok, owner_state} =
             WhiteboardRealtimeSocket.handle_in(
               {Jason.encode!(%{"t" => "cursor", "x" => 12.5, "y" => 34.0, "seq" => 1}),
                opcode: :text},
               owner_state
             )

    refute_received {:wb_cursor, ^owner_conn_id, _}

    # Owner can send live frames
    assert {:ok, owner_state} =
             WhiteboardRealtimeSocket.handle_in(
               {Jason.encode!(%{
                  "t" => "live",
                  "ops" => [%{"id" => "n1", "x" => 100, "y" => 200, "w" => 300, "h" => 150}]
                }), opcode: :text},
               owner_state
             )

    assert_received {:wb_live, ^owner_conn_id, [%{"id" => "n1", "x" => 100}]}

    # Frame > 4096 bytes rejected with 1009
    oversized = String.duplicate("x", WhiteboardRealtimeSocket.max_frame_bytes() + 1)

    assert {:stop, :normal, {1009, "message_too_big"}, _} =
             WhiteboardRealtimeSocket.handle_in({oversized, opcode: :text}, owner_state)

    # Token bucket: exhaust remaining burst (60 - 1 live already used = 59), 60th silently dropped without disconnecting
    live_frame =
      {Jason.encode!(%{"t" => "live", "ops" => [%{"id" => "n1", "x" => 1, "y" => 2}]}),
       opcode: :text}

    exhausted_state =
      Enum.reduce(1..59, owner_state, fn _, st ->
        assert {:ok, next_st} = WhiteboardRealtimeSocket.handle_in(live_frame, st)
        assert_received {:wb_live, ^owner_conn_id, _}
        next_st
      end)

    assert {:ok, dropped_state} =
             WhiteboardRealtimeSocket.handle_in(live_frame, exhausted_state)

    refute_received {:wb_live, ^owner_conn_id, _}
    assert dropped_state.tokens < 1.0

    # Advance virtual clock 1s -> refills 40 tokens, live passes again
    SystemsClock.advance(1_000)

    assert {:ok, refilled_state} =
             WhiteboardRealtimeSocket.handle_in(live_frame, dropped_state)

    assert_received {:wb_live, ^owner_conn_id, _}

    # PubSub whiteboard_rev forwarded as "rev" frame
    assert {:push, {:text, rev_json}, refilled_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:whiteboard_rev,
                %{
                  board_id: board_id,
                  prev_revision: "none",
                  revision: "abc123",
                  actor_id: ctx.host_user["id"],
                  conn_id: "wbc_other"
                }},
               refilled_state
             )

    assert %{"t" => "rev", "prev_rev" => "none", "rev" => "abc123"} = Jason.decode!(rev_json)

    # 3m silence -> 4008
    SystemsClock.advance(181_000)

    assert {:stop, :normal, {4008, "silent"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, refilled_state)

    # 1h lifetime -> 4010
    assert {:stop, :normal, {4010, "renew"}, _} =
             WhiteboardRealtimeSocket.handle_info(:lifetime, refilled_state)

    # Terminate unregisters subscriber without broadcasting leave
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, refilled_state)
    refute_received {:wb_peer_leave, ^owner_conn_id}

    # Viewer socket: live and cursor silently ignored (can_write: false), no join/leave
    assert {:push, {:text, _}, viewer_state} = WhiteboardRealtimeSocket.init(viewer_init)
    viewer_conn_id = viewer_init.conn_id
    refute_received {:wb_peer_join, ^viewer_conn_id, _}

    assert {:ok, viewer_state} =
             WhiteboardRealtimeSocket.handle_in(
               {Jason.encode!(%{"t" => "live", "ops" => [%{"id" => "n1", "x" => 999}]}),
                opcode: :text},
               viewer_state
             )

    refute_received {:wb_live, ^viewer_conn_id, _}

    assert {:ok, viewer_state} =
             WhiteboardRealtimeSocket.handle_in(
               {Jason.encode!(%{"t" => "cursor", "x" => 5, "y" => 6}), opcode: :text},
               viewer_state
             )

    refute_received {:wb_cursor, ^viewer_conn_id, _}
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, viewer_state)

    # Group member downgraded from writable "member" to read-only "viewer" -> :check kicks with 4004
    {writer_user, writer_session} = user!("Downgraded Writer")
    member!(ctx.workspace, writer_user, "member")
    writer_t = req(writer_session, :post, ticket_url)
    assert writer_t.status == 200
    assert writer_t.body["actor"]["can_write"] == true
    {:ok, writer_init} = WhiteboardRealtimeSocket.redeem_ticket(writer_t.body["ticket"])
    {:push, _, writer_state} = WhiteboardRealtimeSocket.init(writer_init)

    assert {:ok, _} = WhiteboardRealtimeSocket.handle_info(:check, writer_state)

    from(m in WorkspaceMembership,
      where: m.workspace_id == ^ctx.workspace.id and m.user_id == ^writer_user["id"]
    )
    |> Repo.update_all(set: [role: "viewer"])

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, writer_state)

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, writer_state)

    # Collaborator instant revocation, closed task, & removed 60s check -> 4004
    collab_t =
      req(
        ctx.collab,
        :post,
        "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard/realtime-ticket"
      )

    {:ok, collab_init} = WhiteboardRealtimeSocket.redeem_ticket(collab_t.body["ticket"])
    assert collab_init.board_id == board_id
    assert collab_init.task_id == ctx.task_a
    {:push, _, collab_state} = WhiteboardRealtimeSocket.init(collab_init)

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(
               {:collaboration_revoked,
                %{user_id: ctx.collab_user["id"], collaborator_id: ctx.collab_row.id}},
               collab_state
             )

    # Task closed -> collaborator :check returns 4004
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "archived"})

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, collab_state)

    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "running"})

    from(c in TaskCollaborator, where: c.id == ^ctx.collab_row.id)
    |> Repo.update_all(set: [status: "removed"])

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, collab_state)

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, collab_state)

    # Guest instant revocation (:guest_revoked), closed task, & expired 60s check -> 4004
    guest_t =
      guest_req(
        ctx.guest_token,
        :post,
        "/v1/comma/public/collaborations/task/whiteboard/realtime-ticket"
      )

    {:ok, guest_init} = WhiteboardRealtimeSocket.redeem_ticket(guest_t.body["ticket"])
    assert guest_init.board_id == board_id
    assert guest_init.task_id == ctx.task_a
    {:push, _, guest_state} = WhiteboardRealtimeSocket.init(guest_init)

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:guest_revoked, guest_state)

    # Task closed -> guest :check returns 4004
    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "cancelled"})

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, guest_state)

    FakeSalixVfs.put_conversation(ctx.group_id, ctx.task_a, %{"status" => "running"})

    CollaborationGuests.revoke_sessions(ctx.guest_row.id)

    assert {:stop, :normal, {4004, "access_revoked"}, _} =
             WhiteboardRealtimeSocket.handle_info(:check, guest_state)

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, guest_state)
  end

  test "WhiteboardAiActivity enforces lane allocation/reuse, color avoidance, idempotency, monotonic seq, hello.activities snapshot, monitor cancel, and TTL expiry",
       ctx do
    board_id = ctx.task_a
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    # Concurrent activities on same source_node_id allocate lanes 0, 1, 2 and non-colliding colors
    {:ok, a0} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_lane_0",
          phase: "reading",
          source_node_id: "n_hero",
          node_id: "n_out_0",
          worker: %{"kind" => "image_model", "label" => "Nano Banana"},
          action_label: "换成赛博朋克夜景风格",
          requester: %{"user_id" => ctx.host_user["id"], "name" => "Host", "avatar_url" => nil}
        },
        nil
      )

    assert a0["seq"] == 1
    assert a0["lane"] == 0
    assert a0["color_index"] == 0
    assert a0["action_label"] == "换成赛博朋克"

    assert_received {:wb_ai_activity,
                     %{"t" => "ai_activity", "id" => "req_lane_0", "seq" => 1, "lane" => 0}}

    # Idempotency: starting same id again does not allocate a new lane or re-broadcast
    {:ok, a0_dup} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_lane_0",
          phase: "reading",
          source_node_id: "n_hero",
          worker: %{"kind" => "image_model", "label" => "Nano Banana"}
        },
        nil
      )

    assert a0_dup["lane"] == 0
    assert a0_dup["seq"] == 1
    refute_received {:wb_ai_activity, %{"id" => "req_lane_0"}}

    # Second & third concurrent activities on same source_node_id get lanes 1 & 2, and colliding image_model advances color_index
    {:ok, a1} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_lane_1",
          phase: "reading",
          source_node_id: "n_hero",
          worker: %{"kind" => "image_model", "label" => "Nano Banana"},
          action_label: "Make it warm sunset lighting"
        },
        nil
      )

    assert a1["lane"] == 1
    assert a1["color_index"] == 1
    assert a1["action_label"] == "Make it warm sun"
    assert_received {:wb_ai_activity, %{"id" => "req_lane_1", "lane" => 1, "color_index" => 1}}

    {:ok, a2} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_lane_2",
          phase: "reading",
          source_node_id: "n_hero",
          worker: %{"kind" => "remove_bg", "label" => "Remove BG"},
          action_label: "ignored for remove_bg"
        },
        nil
      )

    assert a2["lane"] == 2
    assert a2["color_index"] == 3
    assert a2["action_label"] == ""
    assert_received {:wb_ai_activity, %{"id" => "req_lane_2", "lane" => 2, "color_index" => 3}}

    # Monotonic phase transitions: reading -> working bumps seq; backward reading is ignored
    {:ok, a0_work} =
      WhiteboardAiActivity.update_phase(ctx.group_id, board_id, "req_lane_0", "working")

    assert a0_work["seq"] == 2
    assert a0_work["phase"] == "working"
    assert_received {:wb_ai_activity, %{"id" => "req_lane_0", "seq" => 2, "phase" => "working"}}

    {:ok, a0_still_work} =
      WhiteboardAiActivity.update_phase(ctx.group_id, board_id, "req_lane_0", "reading")

    assert a0_still_work["seq"] == 2
    assert a0_still_work["phase"] == "working"
    refute_received {:wb_ai_activity, %{"id" => "req_lane_0"}}

    # Late-joining socket receives hello.activities snapshot (and no peers)
    owner_ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, owner_init} = WhiteboardRealtimeSocket.redeem_ticket(owner_ticket_res.body["ticket"])
    assert {:push, {:text, hello_json}, owner_state} = WhiteboardRealtimeSocket.init(owner_init)
    hello = Jason.decode!(hello_json)
    refute Map.has_key?(hello, "peers")
    assert Enum.map(hello["activities"], & &1["id"]) == ["req_lane_0", "req_lane_1", "req_lane_2"]

    # Socket pushes ai_activity frames to all viewers including requester
    assert {:push, {:text, pushed_json}, owner_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:wb_ai_activity, Map.put(a0_work, "t", "ai_activity")},
               owner_state
             )

    assert %{"t" => "ai_activity", "id" => "req_lane_0", "phase" => "working"} =
             Jason.decode!(pushed_json)

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, owner_state)

    # Finishing lane 1 immediately frees lane 1 for reuse
    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_lane_1", "done")
    assert_received {:wb_ai_activity, %{"id" => "req_lane_1", "seq" => 2, "phase" => "done"}}

    {:ok, a1_reused} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_lane_reused",
          phase: "reading",
          source_node_id: "n_hero",
          worker: %{"kind" => "upscale", "label" => "Upscale"}
        },
        nil
      )

    assert a1_reused["lane"] == 1
    assert a1_reused["color_index"] == 1
    assert_received {:wb_ai_activity, %{"id" => "req_lane_reused", "lane" => 1}}

    # Clean up remaining non-monitored activities
    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_lane_0", "done")
    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_lane_2", "done")
    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_lane_reused", "done")
    assert_received {:wb_ai_activity, %{"id" => "req_lane_0", "phase" => "done"}}
    assert_received {:wb_ai_activity, %{"id" => "req_lane_2", "phase" => "done"}}
    assert_received {:wb_ai_activity, %{"id" => "req_lane_reused", "phase" => "done"}}

    # Process.monitor: owner crash immediately cancels activity and frees lane
    {:ok, owner_pid} = Agent.start(fn -> :ok end)

    {:ok, mon_act} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_crash_1",
          phase: "working",
          source_node_id: "n_crash",
          worker: %{"kind" => "image_model", "label" => "Image"}
        },
        owner_pid
      )

    assert mon_act["lane"] == 0
    assert_received {:wb_ai_activity, %{"id" => "req_crash_1", "seq" => 1, "phase" => "working"}}

    SystemsRuntime.Proc.exit(owner_pid, :kill)
    settle()

    assert_received {:wb_ai_activity, %{"id" => "req_crash_1", "seq" => 2, "phase" => "canceled"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # TTL renewal & expiry under SystemsClock virtual time (no Process.sleep)
    {:ok, renew_pid} = Agent.start(fn -> :ok end)
    {:ok, non_owner_pid} = Agent.start(fn -> :ok end)

    {:ok, renew_act} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_renew_1",
          phase: "working",
          source_node_id: "n_renew",
          worker: %{"kind" => "image_model", "label" => "Image"}
        },
        renew_pid
      )

    assert_received {:wb_ai_activity, %{"id" => "req_renew_1", "seq" => 1, "phase" => "working"}}

    # Non-owner finish (e.g. concurrent duplicate client_request_id) cannot cancel the live owner's activity
    :ok =
      WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_renew_1", "failed", non_owner_pid)

    refute_received {:wb_ai_activity, %{"id" => "req_renew_1", "phase" => "failed"}}
    assert [%{"id" => "req_renew_1"}] = WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    # 30s tick renewal increments seq, extends expires_at_ms, and broadcasts ai_activity to viewers
    SystemsClock.advance(WhiteboardAiActivity.tick_ms())
    :ok = WhiteboardAiActivity.sweep()

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "req_renew_1",
                       "seq" => 2,
                       "phase" => "working",
                       "expires_at_ms" => renewed_exp
                     }}

    assert renewed_exp > renew_act["expires_at_ms"]
    assert [renewed] = WhiteboardAiActivity.list_active(ctx.group_id, board_id)
    assert renewed["seq"] == 2
    assert renewed["expires_at_ms"] == renewed_exp

    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "req_renew_1", "done", renew_pid)
    assert_received {:wb_ai_activity, %{"id" => "req_renew_1", "seq" => 3, "phase" => "done"}}
    Agent.stop(renew_pid)
    Agent.stop(non_owner_pid)

    {:ok, ttl_act} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id,
        %{
          id: "req_ttl_1",
          phase: "working",
          source_node_id: "n_ttl",
          worker: %{"kind" => "video_model", "label" => "Veo"}
        },
        nil
      )

    assert ttl_act["color_index"] == 2
    assert_received {:wb_ai_activity, %{"id" => "req_ttl_1", "seq" => 1, "phase" => "working"}}

    SystemsClock.advance(WhiteboardAiActivity.ttl_ms() + 1_000)
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []
    :ok = WhiteboardAiActivity.sweep()

    assert_received {:wb_ai_activity, %{"id" => "req_ttl_1", "seq" => 2, "phase" => "canceled"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []
  end

  test "collab_image_op supports quick_edit and split_layers (400 on blank prompt, 200 with reading->working->done broadcasts to owner/collab/guest)",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    collab_url = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    upload_path = "/uploads/CCCCCCCCCCCCCCCCCCCCCC-wb-upload-#{board_id}-hero.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, upload_path, FakeImageOpRunner.png_bytes())

    board_with_upload =
      sample_board(board_id, %{
        "conversation_id" => ctx.task_a,
        "nodes" => [
          %{
            "id" => "n_hero",
            "kind" => "image",
            "x" => 10.0,
            "y" => 20.0,
            "w" => 100.0,
            "h" => 100.0,
            "asset" => %{"file_path" => upload_path}
          }
        ]
      })

    assert req(ctx.collab, :put, collab_url,
             headers: [{"if-match", "none"}],
             json: %{"board" => board_with_upload}
           ).status == 200

    # Blank prompt -> 400
    assert req(ctx.collab, :post, "#{collab_url}/image-ops",
             json: %{
               "client_request_id" => "req_qe_blank",
               "action" => "quick_edit",
               "prompt" => "   ",
               "source_node_id" => "n_hero",
               "source_file_path" => upload_path
             }
           ).status == 400

    # Subscribe to board PubSub and verify owner/collab/guest sockets all receive reading -> working -> done
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    res =
      req(ctx.collab, :post, "#{collab_url}/image-ops",
        json: %{
          "client_request_id" => "req_qe_ok",
          "action" => "quick_edit",
          "prompt" => "换赛博朋克夜景",
          "source_node_id" => "n_hero",
          "node_id" => "n_placeholder_1",
          "source_file_path" => upload_path,
          "source_title" => "Hero"
        }
      )

    assert res.status == 200
    assert res.body["action"] == "quick_edit"
    assert res.body["name"] == "Hero-quick-edit.png"

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "req_qe_ok",
                       "seq" => 1,
                       "phase" => "reading",
                       "source_node_id" => "n_hero",
                       "node_id" => "n_placeholder_1",
                       "action_label" => "换赛博朋克夜"
                     } = reading_frame}

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "req_qe_ok",
                       "seq" => 2,
                       "phase" => "working",
                       "worker" => %{"kind" => "image_model", "label" => "gpt-image-1"}
                     } = working_frame}

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "req_qe_ok",
                       "seq" => 3,
                       "phase" => "done"
                     }}

    # Silent split_layers via collab image-ops -> 200 dual-layer output + reading/working/done broadcasts
    split_res =
      req(ctx.collab, :post, "#{collab_url}/image-ops",
        json: %{
          "client_request_id" => "req_split_collab_1",
          "action" => "split_layers",
          "source_node_id" => "n_hero",
          "source_file_path" => upload_path,
          "source_title" => "Hero"
        }
      )

    assert split_res.status == 200
    assert split_res.body["action"] == "split_layers"
    assert split_res.body["name"] == "Hero-layer-foreground.png"

    assert [
             %{
               "label" => "foreground",
               "file_path" => fg_path,
               "mime_type" => "image/png",
               "name" => "Hero-layer-foreground.png",
               "size" => fg_size
             },
             %{
               "label" => "background",
               "file_path" => bg_path,
               "mime_type" => "image/png",
               "name" => "Hero-layer-background.png",
               "size" => bg_size
             }
           ] = split_res.body["layers"]

    assert fg_path == split_res.body["file_path"]
    assert fg_size == split_res.body["size"]
    assert bg_path != fg_path
    assert bg_size > 0
    assert String.starts_with?(fg_path, "/uploads/")
    assert String.starts_with?(bg_path, "/uploads/")

    assert_received {:wb_ai_activity,
                     %{
                       "id" => "req_split_collab_1",
                       "phase" => "reading",
                       "worker" => %{"kind" => "split_layers", "label" => "Split Layers"}
                     }}

    assert_received {:wb_ai_activity, %{"id" => "req_split_collab_1", "phase" => "working"}}
    assert_received {:wb_ai_activity, %{"id" => "req_split_collab_1", "phase" => "done"}}

    # Verify owner, collaborator, and guest sockets all forward ai_activity frames (never filtered by conn_id)
    for {ticket_res, _role} <- [
          {req(
             ctx.host,
             :post,
             "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
           ), :owner},
          {req(ctx.collab, :post, "#{collab_url}/realtime-ticket"), :collab},
          {guest_req(
             ctx.guest_token,
             :post,
             "/v1/comma/public/collaborations/task/whiteboard/realtime-ticket"
           ), :guest}
        ] do
      {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
      assert init_st.board_id == board_id
      {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)

      for frame <- [reading_frame, working_frame] do
        assert {:push, {:text, json_frame}, _} =
                 WhiteboardRealtimeSocket.handle_info({:wb_ai_activity, frame}, sock_st)

        assert Jason.decode!(json_frame)["id"] == "req_qe_ok"
      end

      assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
    end
  end

  test "member, collaborator, guest, and Chat Salix events all hit the same canonical wb_<task_id> file and PubSub topic",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    assert board_id == "wb_" <> ctx.task_a
    assert Whiteboards.canonical_task_board_id(board_id) == board_id

    group_url = "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}"
    collab_url = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    guest_url = "/v1/comma/public/collaborations/task/whiteboard"

    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    # 1. Ordinary member creates wb_<task_id>
    member_board =
      sample_board(board_id, %{
        "conversation_id" => ctx.task_a,
        "title" => "Shared Canonical Board"
      })

    put_member =
      req(ctx.host, :put, group_url,
        headers: [{"if-match", "none"}],
        json: %{"board" => member_board}
      )

    assert put_member.status == 200
    rev1 = put_member.body["revision"]
    assert_received {:whiteboard_rev, %{board_id: ^board_id, revision: ^rev1}}

    # 2. Collaborator GET & PUT hit the exact same file & revision
    get_collab = req(ctx.collab, :get, collab_url)
    assert get_collab.status == 200
    assert get_collab.body["revision"] == rev1
    assert get_collab.body["board"]["title"] == "Shared Canonical Board"

    put_collab =
      req(ctx.collab, :put, collab_url,
        headers: [{"if-match", rev1}],
        json: %{"board" => Map.put(member_board, "title", "Updated by Collab")}
      )

    assert put_collab.status == 200
    rev2 = put_collab.body["revision"]
    assert_received {:whiteboard_rev, %{board_id: ^board_id, revision: ^rev2}}

    # 3. Guest GET & PUT hit the exact same file & revision (and board.id == wb_<task_id> returns 200, not 400)
    get_guest = guest_req(ctx.guest_token, :get, guest_url)
    assert get_guest.status == 200
    assert get_guest.body["revision"] == rev2
    assert get_guest.body["board"]["title"] == "Updated by Collab"

    put_guest =
      guest_req(ctx.guest_token, :put, guest_url,
        headers: [{"if-match", rev2}],
        json: %{"board" => Map.put(member_board, "title", "Updated by Guest")}
      )

    assert put_guest.status == 200
    rev3 = put_guest.body["revision"]
    assert_received {:whiteboard_rev, %{board_id: ^board_id, revision: ^rev3}}

    # 4. Ordinary member sees guest's update on the exact same board
    get_member = req(ctx.host, :get, group_url)
    assert get_member.status == 200
    assert get_member.body["revision"] == rev3
    assert get_member.body["board"]["title"] == "Updated by Guest"

    # 5. Chat Salix image.generate event with raw conversation_id hits the exact same wb_<task_id> PubSub topic
    ticket_res = req(ctx.host, :post, "#{group_url}/realtime-ticket")
    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)

    assert :ok =
             PubSubNotifier.notify(
               "agt_canonical_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_canonical_1",
                  "goal" => "Draw banner"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_canonical_1", "phase" => "working"}}
    assert WhiteboardAiActivity.count_for_board(ctx.group_id, board_id) == 1

    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "tool_tc_canonical_1", "done")
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_canonical_1", "phase" => "done"}}
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
  end

  test "PubSubNotifier records Salix media activities for late-joining viewers, isolates concurrent workers, and passes through requester/source_node_id",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    other_board_id = Whiteboards.canonical_task_board_id(ctx.task_b)
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    # Without any subscribed whiteboard socket, SalixAgent media tool activity is STILL recorded in ETS
    # (for late-joining viewers), while PubSub broadcast is skipped.
    refute WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)

    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_late_1",
                  "response_key" => "resp_late_1",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_late_join",
                  "goal" => "Generate sunset",
                  "source_node_id" => "n_late_src",
                  "user_id" => ctx.host_user["id"],
                  "display_name" => "Host User"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    refute_received {:wb_ai_activity, _}
    assert WhiteboardAiActivity.has_active_for_board?(ctx.group_id, board_id)
    assert WhiteboardAiActivity.count_for_board(ctx.group_id, board_id) == 1
    refute WhiteboardAiActivity.has_active_for_board?(ctx.group_id, other_board_id)

    # 2 seconds later, a viewer opens the whiteboard -> hello.activities contains the active AI cursor!
    SystemsClock.advance(2_000)

    ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    assert {:push, {:text, hello_json}, sock_st} = WhiteboardRealtimeSocket.init(init_st)
    hello = Jason.decode!(hello_json)

    assert [
             %{
               "id" => "tool_tc_late_join",
               "phase" => "reading",
               "source_node_id" => "n_late_src",
               "requester" => %{
                 "user_id" => late_req_uid,
                 "name" => "Host User"
               }
             }
           ] = hello["activities"]

    assert late_req_uid == ctx.host_user["id"]
    assert WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)

    # Concurrent Salix worker isolation: start a second worker on the same board with a different response_key
    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_late_1",
                  "response_key" => "resp_late_2",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "video.generate",
                  "tool_call_id" => "tc_concurrent_2",
                  "goal" => "生成产品宣传片"
                }}
             )

    :ok = WhiteboardAiActivity.drain()

    assert_received {:wb_ai_activity,
                     %{
                       "id" => "tool_tc_concurrent_2",
                       "phase" => "working",
                       "worker" => %{"kind" => "video_model", "label" => "Video"},
                       "action_label" => "生成产品宣传"
                     }}

    assert WhiteboardAiActivity.count_for_board(ctx.group_id, board_id) == 2

    # Worker 1 goes idle -> ONLY Worker 1 finishes; Worker 2 stays active!
    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_late_1",
                  "response_key" => "resp_late_1",
                  "phase" => "idle",
                  "status" => "idle"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_late_join", "phase" => "done"}}
    refute_received {:wb_ai_activity, %{"id" => "tool_tc_concurrent_2", "phase" => "done"}}

    assert [%{"id" => "tool_tc_concurrent_2"}] =
             WhiteboardAiActivity.list_for_board(ctx.group_id, board_id)

    # Worker 2 goes idle -> Worker 2 finishes and board is clean
    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_late_1",
                  "response_key" => "resp_late_2",
                  "phase" => "idle",
                  "status" => "idle"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_concurrent_2", "phase" => "done"}}
    assert WhiteboardAiActivity.count_for_board(ctx.group_id, board_id) == 0

    # image.generate running -> starts tool_tc_img_1; failed -> finishes failed
    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_img_1",
                  "goal" => "Render hero shot"
                }}
             )

    :ok = WhiteboardAiActivity.drain()

    assert_received {:wb_ai_activity,
                     %{
                       "t" => "ai_activity",
                       "id" => "tool_tc_img_1",
                       "seq" => 1,
                       "phase" => "working",
                       "worker" => %{"kind" => "image_model", "label" => "Image"},
                       "action_label" => "Render hero shot"
                     }}

    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "phase" => "execution",
                  "status" => "failed",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_img_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_img_1", "seq" => 2, "phase" => "failed"}}
    assert WhiteboardAiActivity.active_count(ctx.group_id, board_id) == 0

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
    refute WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)

    # Cross-node viewer tracked via :pg (not in local Registry) still satisfies has_subscribers?/2
    {:ok, remote_viewer} = Agent.start(fn -> :ok end)

    :ok =
      :pg.join(
        WhiteboardRealtimeSocket.pg_scope(),
        {:whiteboard_viewers, ctx.group_id, board_id},
        remote_viewer
      )

    assert WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)

    assert :ok =
             PubSubNotifier.notify(
               "agt_test_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_pg_remote",
                  "goal" => "Cross-node render"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_pg_remote", "phase" => "working"}}

    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "tool_tc_pg_remote", "done")
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_pg_remote", "phase" => "done"}}

    :ok =
      :pg.leave(
        WhiteboardRealtimeSocket.pg_scope(),
        {:whiteboard_viewers, ctx.group_id, board_id},
        remote_viewer
      )

    Agent.stop(remote_viewer)
    refute WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)
  end

  test "real SalixAgent ActivityEvent resolves requester, source_node_id (XML & JSON), and worker.label from source_message_ids and participant",
       ctx do
    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)
    SalixAgent.TestSupport.configure_control_fixtures!()

    SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{
      "name" => "Whiteboard AI Context"
    })

    on_exit(fn ->
      SystemsRuntime.put_env(:salix_store, :s3_backend, previous_s3)
    end)

    {:ok, task} =
      SalixIM.ConversationServer.create_group_conversation(ctx.group_id, %{
        "kind" => "agent_task",
        "title" => "Whiteboard AI Context Task"
      })

    conv_id = task["conversation_id"]
    board_id = Whiteboards.canonical_task_board_id(conv_id)

    {:ok, _user_part} =
      SalixIM.ConversationServer.ensure_group_conversation_user_participant(
        ctx.group_id,
        conv_id,
        %{
          "user_id" => ctx.host_user["id"],
          "state" => "active",
          "notification_filter" => %{"messages" => "none", "statuses" => "none"}
        }
      )

    worker_agent_id = Ids.new_agent_id(ctx.group_id)
    worker_session_id = Ids.new_session_id()

    {:ok, worker_part} =
      SalixIM.ConversationServer.ensure_group_conversation_agent_participant(
        ctx.group_id,
        conv_id,
        %{
          "agent_id" => worker_agent_id,
          "agent_name" => "Studio Artist",
          "role_label" => "worker",
          "state" => "active",
          "payload" => %{"session_id" => worker_session_id},
          "notification_filter" => %{"messages" => "none", "statuses" => "none"}
        }
      )

    # 1. JSON <whiteboard_selection_context> inside user message
    # Without an active WS subscriber, Salix activity records lightweight ETS entry with ZERO DB enrichment
    {:ok, json_msg} =
      SalixIM.ConversationServer.append_group_conversation_message(ctx.group_id, conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.host_user["id"],
        "content" =>
          "Redraw this in watercolor\n<whiteboard_selection_context>{\"node_ids\":[\"n_json_src_1\",\"n_json_src_2\"]}</whiteboard_selection_context>",
        "delivery_filter" => %{"participant_ids" => []}
      })

    refute WhiteboardRealtimeSocket.has_subscribers?(ctx.group_id, board_id)

    assert :ok =
             PubSubNotifier.notify(
               worker_agent_id,
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => conv_id,
                  "participant_id" => worker_part["participant_id"],
                  "agent_id" => worker_agent_id,
                  "session_id" => "sess_real_ctx_1",
                  "response_key" => "resp_real_ctx_1",
                  "source_message_ids" => [json_msg["message_id"]],
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_real_json_ctx",
                  "goal" => "Watercolor repaint"
                }}
             )

    :ok = WhiteboardAiActivity.drain()

    assert [
             %{
               "id" => "tool_tc_real_json_ctx",
               "phase" => "working",
               "source_node_id" => nil,
               "worker" => %{"kind" => "image_model", "label" => "Image"},
               "requester" => nil
             }
           ] = WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    # Once a viewer connects, late-join enrichment resolves source_node_id, requester, and worker.label asynchronously
    ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)
    :ok = WhiteboardAiActivity.drain()

    assert [
             %{
               "id" => "tool_tc_real_json_ctx",
               "phase" => "reading",
               "source_node_id" => "n_json_src_1",
               "worker" => %{"kind" => "image_model", "label" => "Studio Artist"},
               "requester" => %{
                 "user_id" => resolved_uid,
                 "name" => "Host User"
               }
             }
           ] = WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    assert resolved_uid == ctx.host_user["id"]
    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "tool_tc_real_json_ctx", "done")

    # 2. XML <whiteboard_selection_context><node id="..."/></whiteboard_selection_context> (real client format)
    {:ok, xml_msg} =
      SalixIM.ConversationServer.append_group_conversation_message(ctx.group_id, conv_id, %{
        "actor_type" => "user",
        "user_id" => ctx.host_user["id"],
        "content" =>
          "Animate this shot\n<user-reminder>\n<whiteboard_selection_context board_id=\"#{board_id}\" board_title=\"Board\">\n  <node id=\"n_xml_src_9\" title=\"Hero\" file_path=\"/uploads/ABCDEFGHIJKLMNOPQRSTUV-hero.png\" size=\"1024x768\" crop=\"0.00,0.00,1.00,1.00\"/>\n</whiteboard_selection_context>\n</user-reminder>",
        "delivery_filter" => %{"participant_ids" => []}
      })

    assert :ok =
             PubSubNotifier.notify(
               worker_agent_id,
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => conv_id,
                  "participant_id" => worker_part["participant_id"],
                  "agent_id" => worker_agent_id,
                  "session_id" => "sess_real_ctx_2",
                  "response_key" => "resp_real_ctx_2",
                  "source_message_ids" => [xml_msg["message_id"]],
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "video.generate",
                  "tool_call_id" => "tc_real_xml_ctx",
                  "goal" => "Animate hero"
                }}
             )

    :ok = WhiteboardAiActivity.drain()

    assert [
             %{
               "id" => "tool_tc_real_xml_ctx",
               "phase" => "reading",
               "source_node_id" => "n_xml_src_9",
               "worker" => %{"kind" => "video_model", "label" => "Studio Artist"},
               "requester" => %{
                 "user_id" => ^resolved_uid,
                 "name" => "Host User"
               }
             }
           ] = WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id, "tool_tc_real_xml_ctx", "done")
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
  end

  test "salix_tool activity renews TTL past 90s while ActivitySurface is running and cancels after idle or 10m cap",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)

    agent_id = "agt_salix_ttl_1"
    session_id = "sess_salix_ttl_1"

    :ok =
      SalixAgent.ActivitySurface.put(%{
        "agent_id" => agent_id,
        "session_id" => session_id,
        "phase" => "execution",
        "status" => "running",
        "tool_name" => "video.generate"
      })

    assert :ok =
             PubSubNotifier.notify(
               agent_id,
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "agent_id" => agent_id,
                  "session_id" => session_id,
                  "response_key" => "resp_salix_ttl_1",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "video.generate",
                  "tool_call_id" => "tc_long_video_1",
                  "goal" => "Render 120s clip"
                }}
             )

    :ok = WhiteboardAiActivity.drain()

    assert_received {:wb_ai_activity,
                     %{
                       "id" => "tool_tc_long_video_1",
                       "seq" => 1,
                       "phase" => "working",
                       "expires_at_ms" => exp1
                     }}

    # Advance past 90s in 30s tick intervals while ActivitySurface remains running -> renewed asynchronously every sweep
    for expected_seq <- [2, 3, 4] do
      SystemsClock.advance(WhiteboardAiActivity.tick_ms())
      :ok = WhiteboardAiActivity.sweep()
      :ok = WhiteboardAiActivity.drain()

      assert_received {:wb_ai_activity,
                       %{
                         "id" => "tool_tc_long_video_1",
                         "seq" => ^expected_seq,
                         "phase" => "working",
                         "expires_at_ms" => renewed_exp
                       }}

      assert renewed_exp > exp1
    end

    assert [%{"id" => "tool_tc_long_video_1", "seq" => 4}] =
             WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    # Once ActivitySurface goes idle, subsequent expiry cancels cleanly
    :ok =
      SalixAgent.ActivitySurface.put(%{
        "agent_id" => agent_id,
        "session_id" => session_id,
        "phase" => "idle",
        "status" => "idle"
      })

    SystemsClock.advance(WhiteboardAiActivity.ttl_ms() + 1_000)
    :ok = WhiteboardAiActivity.sweep()
    :ok = WhiteboardAiActivity.drain()

    assert_received {:wb_ai_activity,
                     %{
                       "id" => "tool_tc_long_video_1",
                       "seq" => 5,
                       "phase" => "canceled"
                     }}

    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # Hard cap: even if ActivitySurface stays running past 10 minutes, entry stops renewing and cancels
    :ok =
      SalixAgent.ActivitySurface.put(%{
        "agent_id" => agent_id,
        "session_id" => "sess_salix_cap_1",
        "phase" => "execution",
        "status" => "running",
        "tool_name" => "video.generate"
      })

    assert :ok =
             PubSubNotifier.notify(
               agent_id,
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "agent_id" => agent_id,
                  "session_id" => "sess_salix_cap_1",
                  "response_key" => "resp_salix_cap_1",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "video.generate",
                  "tool_call_id" => "tc_long_cap_1",
                  "goal" => "Stuck render"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_long_cap_1", "seq" => 1}}

    SystemsClock.advance(WhiteboardAiActivity.max_salix_ttl_ms() + 1_000)
    :ok = WhiteboardAiActivity.sweep()
    :ok = WhiteboardAiActivity.drain()

    assert_received {:wb_ai_activity,
                     %{"id" => "tool_tc_long_cap_1", "seq" => 2, "phase" => "canceled"}}

    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    :ok =
      SalixAgent.ActivitySurface.put(%{
        "agent_id" => agent_id,
        "session_id" => "sess_salix_cap_1",
        "phase" => "idle",
        "status" => "idle"
      })

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
  end

  test "unified whiteboard avatar routes serve members, collaborators, and guests, and WebSocket rewrites guest requester avatar_url",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    board_id_b = Whiteboards.canonical_task_board_id(ctx.task_b)
    {unrelated_user, _unrelated_session} = user!("Unrelated User")

    # Seed active avatar blobs via ProfileAvatar storage fake
    host_avatar_bytes = FakeImageOpRunner.png_bytes()

    defmodule FakeAvatarStorage do
      def get("avatars/wb_host_avt.png"), do: {:ok, FakeImageOpRunner.png_bytes()}
      def get("avatars/wb_unrelated_avt.png"), do: {:ok, FakeImageOpRunner.png_bytes()}
      def get(_), do: {:error, :not_found}
    end

    prev_avatar_cfg = SystemsRuntime.get_env(:comma_core, :profile_avatar)

    SystemsRuntime.put_env(
      :comma_core,
      :profile_avatar,
      Keyword.merge(prev_avatar_cfg || [], adapter: FakeAvatarStorage, bucket: "wb-test-avatars")
    )

    on_exit(fn ->
      if is_nil(prev_avatar_cfg),
        do: SystemsRuntime.delete_env(:comma_core, :profile_avatar),
        else: SystemsRuntime.put_env(:comma_core, :profile_avatar, prev_avatar_cfg)
    end)

    Repo.insert!(%Comma.Accounts.UserAvatar{
      id: "avt_wb_host_1",
      user_id: ctx.host_user["id"],
      object_key: "avatars/wb_host_avt.png",
      content_type: "image/png",
      byte_size: byte_size(host_avatar_bytes),
      status: "active"
    })

    from(u in Comma.Accounts.User, where: u.id == ^ctx.host_user["id"])
    |> Repo.update_all(set: [avatar_id: "avt_wb_host_1"])

    Repo.insert!(%Comma.Accounts.UserAvatar{
      id: "avt_wb_unrel_1",
      user_id: unrelated_user["id"],
      object_key: "avatars/wb_unrelated_avt.png",
      content_type: "image/png",
      byte_size: byte_size(host_avatar_bytes),
      status: "active"
    })

    # 1. Ordinary Task without any TaskCollaborator row (task_b): realtime-ticket + unified avatar route work (200, not 404)
    member_ticket =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id_b}/realtime-ticket"
      )

    assert member_ticket.status == 200

    expected_member_avatar_url =
      "/v1/comma/whiteboards/#{ctx.group_id}/#{board_id_b}/avatars/#{ctx.host_user["id"]}/avt_wb_host_1"

    assert member_ticket.body["actor"]["avatar_url"] == expected_member_avatar_url

    av_member = req(ctx.viewer, :get, expected_member_avatar_url)
    assert av_member.status == 200
    assert av_member.body == host_avatar_bytes
    assert header(av_member, "cache-control") =~ "immutable"

    # 2. Cross-workspace collaborator fetches host avatar on task_a via unified route -> 200
    av_collab_url =
      "/v1/comma/whiteboards/#{ctx.group_id}/#{board_id_a}/avatars/#{ctx.host_user["id"]}/avt_wb_host_1"

    av_collab = req(ctx.collab, :get, av_collab_url)
    assert av_collab.status == 200
    assert av_collab.body == host_avatar_bytes

    # Outsider -> 404; unrelated target user -> 404
    assert req(ctx.outsider, :get, av_collab_url).status == 404

    assert req(
             ctx.host,
             :get,
             "/v1/comma/whiteboards/#{ctx.group_id}/#{board_id_a}/avatars/#{unrelated_user["id"]}/avt_wb_unrel_1"
           ).status == 404

    # 3. External Guest avatar route (Bearer & ?token=) -> 200; unrelated user -> 404; unauthenticated -> 401
    guest_avatar_url =
      "/v1/comma/public/collaborations/task/whiteboard/avatars/#{ctx.host_user["id"]}/avt_wb_host_1"

    av_guest = guest_req(ctx.guest_token, :get, guest_avatar_url)
    assert av_guest.status == 200
    assert av_guest.body == host_avatar_bytes

    av_guest_query =
      public_req(:get, "#{guest_avatar_url}?token=#{URI.encode_www_form(ctx.guest_token)}")

    assert av_guest_query.status == 200
    assert av_guest_query.body == host_avatar_bytes

    assert guest_req(
             ctx.guest_token,
             :get,
             "/v1/comma/public/collaborations/task/whiteboard/avatars/#{unrelated_user["id"]}/avt_wb_unrel_1"
           ).status == 404

    assert public_req(:get, guest_avatar_url).status == 401

    # 4. WhiteboardRealtimeSocket rewrites requester.avatar_url for Guest in hello.activities and live ai_activity
    {:ok, _act} =
      WhiteboardAiActivity.start(
        ctx.group_id,
        board_id_a,
        %{
          id: "act_guest_av_1",
          phase: "working",
          worker: %{"kind" => "image_model", "label" => "Image"},
          requester: %{
            "user_id" => ctx.host_user["id"],
            "name" => "Host User",
            "avatar_url" => av_collab_url
          }
        },
        self()
      )

    guest_ticket_res =
      guest_req(
        ctx.guest_token,
        :post,
        "/v1/comma/public/collaborations/task/whiteboard/realtime-ticket"
      )

    {:ok, guest_init_st} = WhiteboardRealtimeSocket.redeem_ticket(guest_ticket_res.body["ticket"])

    {:push, {:text, guest_hello_json}, guest_sock_st} =
      WhiteboardRealtimeSocket.init(guest_init_st)

    guest_hello = Jason.decode!(guest_hello_json)

    assert [
             %{
               "id" => "act_guest_av_1",
               "requester" => %{"avatar_url" => ^guest_avatar_url}
             }
           ] = guest_hello["activities"]

    # Live ai_activity frame pushed to guest socket is also rewritten
    live_frame = %{
      "t" => "ai_activity",
      "id" => "act_guest_av_2",
      "requester" => %{
        "user_id" => ctx.host_user["id"],
        "name" => "Host User",
        "avatar_url" => av_collab_url
      }
    }

    assert {:push, {:text, pushed_json}, guest_sock_st} =
             WhiteboardRealtimeSocket.handle_info({:wb_ai_activity, live_frame}, guest_sock_st)

    assert Jason.decode!(pushed_json)["requester"]["avatar_url"] == guest_avatar_url

    :ok = WhiteboardAiActivity.finish(ctx.group_id, board_id_a, "act_guest_av_1", "done", self())
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, guest_sock_st)
  end

  test "SalixAgent execution completed finishes immediately as done and thinking failed / canceled terminates active entries",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)

    # 1. execution + completed immediately broadcasts done (never kept alive to be mis-canceled by :tick)
    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_1",
                  "response_key" => "resp_sm_1",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_complete_1",
                  "goal" => "Draw banner"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_complete_1", "phase" => "working"}}

    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_1",
                  "response_key" => "resp_sm_1",
                  "phase" => "execution",
                  "status" => "completed",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_complete_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_complete_1", "phase" => "done"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # 2. ActivityEvent.llm_failed (phase: "thinking", status: "failed") immediately terminates active entry as failed
    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_2",
                  "response_key" => "resp_sm_2",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "video.generate",
                  "tool_call_id" => "tc_llm_fail_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_llm_fail_1", "phase" => "working"}}

    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_2",
                  "response_key" => "resp_sm_2",
                  "phase" => "thinking",
                  "status" => "failed"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_llm_fail_1", "phase" => "failed"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # 3. Any phase with status: "canceled" terminates active entry as canceled
    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_3",
                  "response_key" => "resp_sm_3",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_cancel_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_cancel_1", "phase" => "working"}}

    assert :ok =
             PubSubNotifier.notify(
               "agt_sm_1",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "session_id" => "sess_sm_3",
                  "response_key" => "resp_sm_3",
                  "phase" => "thinking",
                  "status" => "canceled"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_cancel_1", "phase" => "canceled"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
  end

  test "collaborator whiteboard media write primitives (pin-attachment, uploads, media-normalize) and asset path validation",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    collab_base = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    png_bytes = FakeImageOpRunner.png_bytes()

    # Seed a Task A message containing a downloadable attachment and a workspace upload reference
    chat_upload_path = "/uploads/MMMMMMMMMMMMMMMMMMMMMM-chat-attachment.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, chat_upload_path, png_bytes)

    FakeSalixVfs.put_message(ctx.group_id, ctx.task_a, "msg_wb_att_1", %{
      "agent_id" => "agt_wb_test",
      "content" => [
        %{
          "type" => "image",
          "file_name" => "sketch.png",
          "mime_type" => "image/png",
          "path" => chat_upload_path,
          "blob_ref" => %{
            "uuid" => "blob_uuid_1",
            "hash" => "blob_hash_1",
            "size" => byte_size(png_bytes),
            "path" => chat_upload_path
          }
        }
      ]
    })

    # 1. POST .../whiteboard/pin-attachment pins message attachment to /uploads/<tok>-wb-pin-<board_id>-...
    pin_res =
      req(ctx.collab, :post, "#{collab_base}/pin-attachment",
        json: %{"message_id" => "msg_wb_att_1", "attachment_index" => 0}
      )

    assert pin_res.status == 200
    assert pin_res.body["mime_type"] == "image/png"
    assert pin_res.body["file_name"] == "sketch.png"
    assert is_binary(pin_res.body["name"]) and pin_res.body["name"] != ""
    assert pin_res.body["size"] == byte_size(png_bytes)
    pin_path = pin_res.body["path"]
    assert String.contains?(pin_path, "-wb-pin-#{board_id_a}-")

    # Non-existent message or out-of-range attachment -> 404; outsider -> 404
    assert req(ctx.collab, :post, "#{collab_base}/pin-attachment",
             json: %{"message_id" => "msg_missing", "attachment_index" => 0}
           ).status == 404

    assert req(ctx.outsider, :post, "#{collab_base}/pin-attachment",
             json: %{"message_id" => "msg_wb_att_1", "attachment_index" => 0}
           ).status == 404

    # 2. POST .../whiteboard/uploads (JSON base64) writes board-scoped wb-upload- and wb-crop- paths
    up_res =
      req(ctx.collab, :post, "#{collab_base}/uploads",
        json: %{
          "content_base64" => Base.encode64(png_bytes),
          "filename" => "frame.png",
          "mime_type" => "image/png"
        }
      )

    assert up_res.status == 200
    assert up_res.body["mime_type"] == "image/png"
    assert is_binary(up_res.body["name"]) and up_res.body["name"] != ""
    assert up_res.body["size"] == byte_size(png_bytes)
    upload_path = up_res.body["path"]
    assert String.contains?(upload_path, "-wb-upload-#{board_id_a}-")

    crop_res =
      req(ctx.collab, :post, "#{collab_base}/uploads",
        json: %{
          "content_base64" => Base.encode64(png_bytes),
          "filename" => "crop.png",
          "mime_type" => "image/png",
          "kind" => "crop"
        }
      )

    assert crop_res.status == 200
    crop_path = crop_res.body["path"]
    assert String.contains?(crop_path, "-wb-crop-#{board_id_a}-")

    # 3. POST .../whiteboard/media-normalize works for collaborator and scopes output with wb-upload-<board_id>-
    prev_norm = SystemsRuntime.get_env(:comma_web, :whiteboard_media_normalizer)

    SystemsRuntime.put_env(:comma_web, :whiteboard_media_normalizer, fn :heif, _bytes ->
      {:ok, png_bytes, "image/png"}
    end)

    on_exit(fn ->
      if is_nil(prev_norm),
        do: SystemsRuntime.delete_env(:comma_web, :whiteboard_media_normalizer),
        else: SystemsRuntime.put_env(:comma_web, :whiteboard_media_normalizer, prev_norm)
    end)

    norm_res =
      req(ctx.collab, :post, "#{collab_base}/media-normalize?name=photo.heic",
        headers: [{"content-type", "image/heic"}],
        body: "fake-heic-payload"
      )

    assert norm_res.status == 200
    norm_path = norm_res.body["file_path"]
    assert String.contains?(norm_path, "-wb-upload-#{board_id_a}-")

    # 4. Collaborator PUT succeeds for pinned, uploaded, cropped, normalized, AND verified Task chat attachment paths
    valid_board =
      sample_board(board_id_a, %{
        "conversation_id" => ctx.task_a,
        "nodes" => [
          %{"id" => "n_pin", "kind" => "image", "asset" => %{"file_path" => pin_path}},
          %{"id" => "n_up", "kind" => "image", "asset" => %{"file_path" => upload_path}},
          %{"id" => "n_crop", "kind" => "image", "asset" => %{"file_path" => crop_path}},
          %{"id" => "n_norm", "kind" => "image", "asset" => %{"file_path" => norm_path}},
          %{"id" => "n_chat", "kind" => "image", "asset" => %{"file_path" => chat_upload_path}}
        ]
      })

    put_ok =
      req(ctx.collab, :put, collab_base,
        headers: [{"if-match", "none"}],
        json: %{"board" => valid_board}
      )

    assert put_ok.status == 200
    rev = put_ok.body["revision"]

    # Fake scoped path that does NOT exist in VFS -> strictly 403
    ghost_scoped_path = "/uploads/GGGGGGGGGGGGGGGGGGGGGG-wb-upload-#{board_id_a}-ghost.png"

    assert req(ctx.collab, :put, collab_base,
             headers: [{"if-match", rev}],
             json: %{
               "board" =>
                 sample_board(board_id_a, %{
                   "conversation_id" => ctx.task_a,
                   "nodes" => [
                     %{
                       "id" => "n_ghost",
                       "kind" => "image",
                       "asset" => %{"file_path" => ghost_scoped_path}
                     }
                   ]
                 })
             }
           ).status == 403

    # External Guest PUT also allows verified Task chat attachment and blocks unrelated VFS path with 403
    unrelated_path = "/uploads/UUUUUUUUUUUUUUUUUUUUUU-other-task.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, unrelated_path, png_bytes)

    assert guest_req(ctx.guest_token, :put, "/v1/comma/public/collaborations/task/whiteboard",
             headers: [{"if-match", rev}],
             json: %{
               "board" =>
                 sample_board(board_id_a, %{
                   "conversation_id" => ctx.task_a,
                   "nodes" => [
                     %{
                       "id" => "n_unrel",
                       "kind" => "image",
                       "asset" => %{"file_path" => unrelated_path}
                     }
                   ]
                 })
             }
           ).status == 403

    guest_ok =
      guest_req(ctx.guest_token, :put, "/v1/comma/public/collaborations/task/whiteboard",
        headers: [{"if-match", rev}],
        json: %{
          "board" =>
            sample_board(board_id_a, %{
              "conversation_id" => ctx.task_a,
              "nodes" => [
                %{
                  "id" => "n_chat_guest",
                  "kind" => "image",
                  "asset" => %{"file_path" => chat_upload_path}
                }
              ]
            })
        }
      )

    assert guest_ok.status == 200
  end

  test "video.poster_path is readable by guest/collaborator, allowed in collaborator image-ops, and bounded on PUT",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    collab_base = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    png_bytes = FakeImageOpRunner.png_bytes()

    video_path = "/uploads/VVVVVVVVVVVVVVVVVVVVVV-demo.mp4"
    poster_name = "PPPPPPPPPPPPPPPPPPPPPP-demo-poster.png"
    poster_path = "/uploads/#{poster_name}"
    secret_path = "/uploads/SSSSSSSSSSSSSSSSSSSSSS-private-host-secret.png"

    FakeSalixVfs.put_raw_file(ctx.group_id, video_path, "fake-mp4-bytes")
    FakeSalixVfs.put_raw_file(ctx.group_id, poster_path, png_bytes)
    FakeSalixVfs.put_raw_file(ctx.group_id, secret_path, png_bytes)

    # Host saves a video node with poster stored at node.video.poster_path (not asset.poster_path)
    host_put =
      req(ctx.host, :put, "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id_a}",
        headers: [{"if-match", "none"}],
        json: %{
          "board" =>
            sample_board(board_id_a, %{
              "conversation_id" => ctx.task_a,
              "nodes" => [
                %{
                  "id" => "n_vid_poster",
                  "kind" => "video",
                  "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
                  "video" => %{"poster_path" => poster_path, "duration_ms" => 4_000}
                }
              ]
            })
        }
      )

    assert host_put.status == 200
    rev = host_put.body["revision"]

    # External Guest can fetch video.poster_path -> 200
    guest_poster =
      guest_req(
        ctx.guest_token,
        :get,
        "/v1/comma/public/collaborations/task/whiteboard/uploads/#{poster_name}"
      )

    assert guest_poster.status == 200
    assert guest_poster.body == png_bytes

    # Collaborator can fetch video.poster_path -> 200
    collab_poster = req(ctx.collab, :get, "#{collab_base}/uploads/#{poster_name}")
    assert collab_poster.status == 200
    assert collab_poster.body == png_bytes

    # Collaborator can invoke image-ops using video.poster_path -> 200
    collab_img_op =
      req(ctx.collab, :post, "#{collab_base}/image-ops",
        json: %{
          "client_request_id" => "req_video_poster_op_1",
          "action" => "remove_bg",
          "source_node_id" => "n_vid_poster",
          "source_file_path" => poster_path
        }
      )

    assert collab_img_op.status == 200

    # Collaborator attempting to inject an unauthorized host upload into video.poster_path -> 403
    forged_board =
      sample_board(board_id_a, %{
        "conversation_id" => ctx.task_a,
        "nodes" => [
          %{
            "id" => "n_vid_poster",
            "kind" => "video",
            "asset" => %{"file_path" => video_path, "mime_type" => "video/mp4"},
            "video" => %{"poster_path" => secret_path, "duration_ms" => 4_000}
          }
        ]
      })

    assert req(ctx.collab, :put, collab_base,
             headers: [{"if-match", rev}],
             json: %{"board" => forged_board}
           ).status == 403

    # External Guest attempting to inject an unauthorized host upload into video.poster_path -> 403
    assert guest_req(ctx.guest_token, :put, "/v1/comma/public/collaborations/task/whiteboard",
             headers: [{"if-match", rev}],
             json: %{"board" => forged_board}
           ).status == 403
  end

  test "image-ops and video-export write board-scoped wb-op-/wb-export- VFS prefixes, keep readable names, and allow pre-save collab_upload",
       ctx do
    board_id_a = Whiteboards.canonical_task_board_id(ctx.task_a)
    board_id_b = Whiteboards.canonical_task_board_id(ctx.task_b)
    collab_base = "/v1/comma/collaborations/#{ctx.group_id}/#{ctx.task_a}/whiteboard"
    png_bytes = FakeImageOpRunner.png_bytes()

    # 1. Collaborator uploads a media file -> immediately readable via collab_upload BEFORE .cboard.json is saved
    pre_up =
      req(ctx.collab, :post, "#{collab_base}/uploads",
        json: %{
          "content_base64" => Base.encode64(png_bytes),
          "filename" => "draft.png",
          "mime_type" => "image/png"
        }
      )

    assert pre_up.status == 200
    "/uploads/" <> pre_up_name = pre_up.body["path"]

    pre_get = req(ctx.collab, :get, "#{collab_base}/uploads/#{pre_up_name}")
    assert pre_get.status == 200
    assert pre_get.body == png_bytes

    # Seed board with the uploaded image + a video node so image-ops & video-export have valid sources
    video_name = "VVVVVVVVVVVVVVVVVVVVVV-wb-upload-#{board_id_a}-demo.mp4"
    video_path = "/uploads/" <> video_name
    FakeSalixVfs.put_raw_file(ctx.group_id, video_path, "fake-mp4-source-bytes")

    put_seed =
      req(ctx.collab, :put, collab_base,
        headers: [{"if-match", "none"}],
        json: %{
          "board" =>
            sample_board(board_id_a, %{
              "conversation_id" => ctx.task_a,
              "nodes" => [
                %{
                  "id" => "n_img",
                  "kind" => "image",
                  "asset" => %{"file_path" => pre_up.body["path"]}
                },
                %{"id" => "n_vid", "kind" => "video", "asset" => %{"file_path" => video_path}}
              ]
            })
        }
      )

    assert put_seed.status == 200
    rev = put_seed.body["revision"]

    # 2. Collaborator image-ops (remove_bg + split_layers) writes wb-op-<board_id>-* in VFS,
    #    returns human-readable name, is immediately readable via collab_upload before save, and passes PUT validation
    op_res =
      req(ctx.collab, :post, "#{collab_base}/image-ops",
        json: %{
          "client_request_id" => "req_scoped_op_1",
          "action" => "remove_bg",
          "source_node_id" => "n_img",
          "source_file_path" => pre_up.body["path"],
          "source_title" => "Hero Shot"
        }
      )

    assert op_res.status == 200
    assert op_res.body["name"] == "Hero-Shot-remove-bg.png"

    assert String.contains?(
             op_res.body["file_path"],
             "-wb-op-#{board_id_a}-Hero-Shot-remove-bg.png"
           )

    "/uploads/" <> op_vfs_name = op_res.body["file_path"]
    assert req(ctx.collab, :get, "#{collab_base}/uploads/#{op_vfs_name}").status == 200

    split_res =
      req(ctx.collab, :post, "#{collab_base}/image-ops",
        json: %{
          "client_request_id" => "req_scoped_split_1",
          "action" => "split_layers",
          "source_node_id" => "n_img",
          "source_file_path" => pre_up.body["path"],
          "source_title" => "Hero Shot"
        }
      )

    assert split_res.status == 200
    assert split_res.body["name"] == "Hero-Shot-layer-foreground.png"
    [fg_layer, bg_layer] = split_res.body["layers"]
    assert fg_layer["name"] == "Hero-Shot-layer-foreground.png"
    assert bg_layer["name"] == "Hero-Shot-layer-background.png"
    assert String.contains?(fg_layer["file_path"], "-wb-op-#{board_id_a}-")
    assert String.contains?(bg_layer["file_path"], "-wb-op-#{board_id_a}-")

    # 3. Collaborator video-export writes wb-export-<board_id>-* in VFS, keeps readable name,
    #    and is immediately readable via collab_upload before save
    fake_ffmpeg_dir =
      Path.join(
        System.tmp_dir!(),
        "comma-fake-ffmpeg-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(fake_ffmpeg_dir)
    fake_ffmpeg = Path.join(fake_ffmpeg_dir, "ffmpeg")

    File.write!(fake_ffmpeg, """
    #!/bin/sh
    out=""
    for arg in "$@"; do out="$arg"; done
    printf 'fake-exported-mp4-data' > "$out"
    exit 0
    """)

    File.chmod!(fake_ffmpeg, 0o755)
    prev_ffmpeg = SystemsRuntime.get_env(:comma_web, :whiteboard_ffmpeg_path)
    SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, fake_ffmpeg)

    on_exit(fn ->
      if is_nil(prev_ffmpeg),
        do: SystemsRuntime.delete_env(:comma_web, :whiteboard_ffmpeg_path),
        else: SystemsRuntime.put_env(:comma_web, :whiteboard_ffmpeg_path, prev_ffmpeg)

      File.rm_rf(fake_ffmpeg_dir)
    end)

    exp_res =
      req(ctx.collab, :post, "#{collab_base}/video-export",
        json: %{
          "source_file_path" => video_path,
          "source_title" => "Demo Clip",
          "trim_start_ms" => 0,
          "trim_end_ms" => 2_000
        }
      )

    assert exp_res.status == 200
    assert exp_res.body["name"] == "Demo-Clip-clip.mp4"

    assert String.contains?(
             exp_res.body["file_path"],
             "-wb-export-#{board_id_a}-Demo-Clip-clip.mp4"
           )

    "/uploads/" <> exp_vfs_name = exp_res.body["file_path"]
    exp_get = req(ctx.collab, :get, "#{collab_base}/uploads/#{exp_vfs_name}")
    assert exp_get.status == 200
    assert exp_get.body == "fake-exported-mp4-data"

    # 4. PUT with wb-op- and wb-export- paths succeeds (200); another board's wb-op- stays 404 on collab_upload
    put_with_outputs =
      req(ctx.collab, :put, collab_base,
        headers: [{"if-match", rev}],
        json: %{
          "board" =>
            sample_board(board_id_a, %{
              "conversation_id" => ctx.task_a,
              "nodes" => [
                %{
                  "id" => "n_op",
                  "kind" => "image",
                  "asset" => %{"file_path" => op_res.body["file_path"]}
                },
                %{
                  "id" => "n_exp",
                  "kind" => "video",
                  "asset" => %{"file_path" => exp_res.body["file_path"]}
                }
              ]
            })
        }
      )

    assert put_with_outputs.status == 200

    other_board_op = "OOOOOOOOOOOOOOOOOOOOOO-wb-op-#{board_id_b}-secret.png"
    FakeSalixVfs.put_raw_file(ctx.group_id, "/uploads/" <> other_board_op, png_bytes)
    assert req(ctx.collab, :get, "#{collab_base}/uploads/#{other_board_op}").status == 404
  end

  test "real SalixAgent ActivityEvent transitions without group/conversation_id converge immediately and liveness false cancels without 90s TTL wait",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)
    topic = Whiteboards.pubsub_topic(ctx.group_id, board_id)
    :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

    ticket_res =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, init_st} = WhiteboardRealtimeSocket.redeem_ticket(ticket_res.body["ticket"])
    {:push, _, sock_st} = WhiteboardRealtimeSocket.init(init_st)

    # 1. Parallel image.generate calls stay active together; switching to thinking/messaging/idle
    #    WITHOUT agent_group_id or conversation_id immediately finishes both as "done"
    for tc <- ["tc_par_1", "tc_par_2"] do
      assert :ok =
               PubSubNotifier.notify(
                 "agt_real_1",
                 {:activity,
                  %{
                    "agent_group_id" => ctx.group_id,
                    "conversation_id" => ctx.task_a,
                    "agent_id" => "agt_real_1",
                    "session_id" => "sess_real_1",
                    "phase" => "execution",
                    "status" => "running",
                    "tool_name" => "image.generate",
                    "tool_call_id" => tc
                  }}
               )
    end

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_par_1", "phase" => "working"}}
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_par_2", "phase" => "working"}}
    assert length(WhiteboardAiActivity.list_active(ctx.group_id, board_id)) == 2

    # Real ActivityEvent.idle(agent_id, session_id) omits agent_group_id & conversation_id
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_1",
               {:activity,
                %{
                  "agent_id" => "agt_real_1",
                  "session_id" => "sess_real_1",
                  "phase" => "idle",
                  "status" => "idle"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_par_1", "phase" => "done"}}
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_par_2", "phase" => "done"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # 2. Transition to phase: "thinking" (or non-media tool) without group_id finishes media tool as "done"
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_2",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "agent_id" => "agt_real_2",
                  "session_id" => "sess_real_2",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_think_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_think_1", "phase" => "working"}}

    assert :ok =
             PubSubNotifier.notify(
               "agt_real_2",
               {:activity,
                %{
                  "agent_id" => "agt_real_2",
                  "session_id" => "sess_real_2",
                  "phase" => "thinking",
                  "status" => "running"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_think_1", "phase" => "done"}}

    # 3. Parallel non-media tool in the same turn ([image.generate, fs.read_file]) keeps the
    #    active media cursor running until the turn transitions to thinking/messaging/idle
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_3",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "agent_id" => "agt_real_3",
                  "session_id" => "sess_real_3",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_nonmedia_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_nonmedia_1", "phase" => "working"}}

    # Sibling non-media tool (without group_id, tracked by session_id) must NOT prematurely end it
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_3",
               {:activity,
                %{
                  "agent_id" => "agt_real_3",
                  "session_id" => "sess_real_3",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "fs.read_file",
                  "tool_call_id" => "tc_fs_1"
                }}
             )

    # Sibling non-media tool with group_id + conversation_id must also NOT prematurely end it
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_3",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "fs.read_file",
                  "tool_call_id" => "tc_fs_2"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    refute_received {:wb_ai_activity, %{"id" => "tool_tc_nonmedia_1", "phase" => "done"}}

    assert [%{"id" => "tool_tc_nonmedia_1"}] =
             WhiteboardAiActivity.list_active(ctx.group_id, board_id)

    # Once the turn moves to messaging/thinking/idle, the media cursor finishes as "done"
    assert :ok =
             PubSubNotifier.notify(
               "agt_real_3",
               {:activity,
                %{
                  "agent_id" => "agt_real_3",
                  "session_id" => "sess_real_3",
                  "phase" => "messaging",
                  "status" => "running"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_nonmedia_1", "phase" => "done"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    # 4. Async liveness probe returning alive? == false cancels IMMEDIATELY without waiting 90s TTL
    :ok =
      SalixAgent.ActivitySurface.put(%{
        "agent_id" => "agt_real_4",
        "session_id" => "sess_real_4",
        "phase" => "idle",
        "status" => "idle"
      })

    assert :ok =
             PubSubNotifier.notify(
               "agt_real_4",
               {:activity,
                %{
                  "agent_group_id" => ctx.group_id,
                  "conversation_id" => ctx.task_a,
                  "agent_id" => "agt_real_4",
                  "session_id" => "sess_real_4",
                  "phase" => "execution",
                  "status" => "running",
                  "tool_name" => "image.generate",
                  "tool_call_id" => "tc_probe_fast_1"
                }}
             )

    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_probe_fast_1", "phase" => "working"}}

    # Sweep immediately (0ms elapsed, well before 90s TTL) -> probe sees idle -> cancels right away
    :ok = WhiteboardAiActivity.sweep()
    :ok = WhiteboardAiActivity.drain()
    assert_received {:wb_ai_activity, %{"id" => "tool_tc_probe_fast_1", "phase" => "canceled"}}
    assert WhiteboardAiActivity.list_active(ctx.group_id, board_id) == []

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, sock_st)
  end

  test "WhiteboardRealtimeSocket binds X-Whiteboard-Conn-Id echo suppression to authenticated actor_id for members and guests",
       ctx do
    board_id = Whiteboards.canonical_task_board_id(ctx.task_a)

    # Host socket
    host_ticket =
      req(
        ctx.host,
        :post,
        "/v1/comma/groups/#{ctx.group_id}/whiteboards/#{board_id}/realtime-ticket"
      )

    {:ok, host_init} = WhiteboardRealtimeSocket.redeem_ticket(host_ticket.body["ticket"])
    {:push, _, host_state} = WhiteboardRealtimeSocket.init(host_init)

    # Same actor + same conn_id -> echo suppressed (no push)
    assert {:ok, host_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:whiteboard_rev,
                %{
                  board_id: board_id,
                  prev_revision: "none",
                  revision: "rev_self_1",
                  actor_id: ctx.host_user["id"],
                  conn_id: host_state.conn_id
                }},
               host_state
             )

    assert host_state.revision == "rev_self_1"

    # Different actor spoofing host's conn_id -> MUST push rev frame and scrub spoofed conn_id to nil
    assert {:push, {:text, spoof_json}, host_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:whiteboard_rev,
                %{
                  board_id: board_id,
                  prev_revision: "rev_self_1",
                  revision: "rev_spoof_2",
                  actor_id: ctx.collab_user["id"],
                  conn_id: host_state.conn_id
                }},
               host_state
             )

    assert %{
             "t" => "rev",
             "rev" => "rev_spoof_2",
             "actor_id" => actor_id,
             "conn_id" => nil
           } = Jason.decode!(spoof_json)

    assert actor_id == ctx.collab_user["id"]
    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, host_state)

    # Guest socket: actor_id "guest:<collab.id>" matches state.user_id
    guest_ticket =
      guest_req(
        ctx.guest_token,
        :post,
        "/v1/comma/public/collaborations/task/whiteboard/realtime-ticket"
      )

    {:ok, guest_init} = WhiteboardRealtimeSocket.redeem_ticket(guest_ticket.body["ticket"])
    {:push, _, guest_state} = WhiteboardRealtimeSocket.init(guest_init)
    guest_actor_id = "guest:" <> ctx.guest_row.id

    assert guest_state.user_id == guest_actor_id

    assert {:ok, guest_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:whiteboard_rev,
                %{
                  board_id: board_id,
                  prev_revision: "rev_spoof_2",
                  revision: "rev_guest_3",
                  actor_id: guest_actor_id,
                  conn_id: guest_state.conn_id
                }},
               guest_state
             )

    assert guest_state.revision == "rev_guest_3"

    assert {:push, {:text, host_spoof_json}, guest_state} =
             WhiteboardRealtimeSocket.handle_info(
               {:whiteboard_rev,
                %{
                  board_id: board_id,
                  prev_revision: "rev_guest_3",
                  revision: "rev_host_4",
                  actor_id: ctx.host_user["id"],
                  conn_id: guest_state.conn_id
                }},
               guest_state
             )

    assert %{"t" => "rev", "rev" => "rev_host_4", "conn_id" => nil} =
             Jason.decode!(host_spoof_json)

    assert :ok = WhiteboardRealtimeSocket.terminate(:normal, guest_state)
  end

  # --- Helpers

  defp sample_board(id, overrides) do
    Map.merge(
      %{
        "schema_version" => 1,
        "id" => id,
        "title" => "Collab Board",
        "conversation_id" => id,
        "created_at_ms" => 1_798_218_202_000,
        "updated_at_ms" => 1_798_218_202_000,
        "camera" => %{"x" => 0.0, "y" => 0.0, "zoom" => 1.0},
        "nodes" => []
      },
      overrides
    )
  end

  defp user!(name) do
    n = SystemsRuntime.Proc.unique_integer([:positive])

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "wb-collab-#{n}@example.test",
        "name" => name
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "web", client_platform: "macos")

    {user, session}
  end

  defp workspace!(owner) do
    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    id = "wsp_wb_collab_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))

    ws =
      Repo.insert!(%Workspace{
        id: id,
        owner_user_id: owner["id"],
        billing_owner_id: "wb-collab-test",
        kind: "standard",
        name: "Whiteboard Collab Workspace",
        status: "active",
        salix_tenant_id: tenant_id,
        salix_group_id: group_id,
        group_generation: "wb-collab-test",
        salix_router_agent_id: Ids.new_agent_id(group_id),
        salix_worker_agent_id: Ids.new_agent_id(group_id)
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

  defp collaborator!(workspace, host_user, collab_user, task_id) do
    now = SystemsClock.utc_now()

    Repo.insert!(%TaskCollaborator{
      id: "tcb_wb_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
      workspace_id: workspace.id,
      group_id: workspace.salix_group_id,
      conversation_id: task_id,
      title: "Shared Design Task",
      host_user_id: host_user["id"],
      user_id: collab_user["id"],
      status: "active",
      open_membership: true,
      decided_at: now,
      inserted_at: now,
      updated_at: now
    })
  end

  defp guest!(workspace, host_user, task_id, email, guest_name) do
    now = SystemsClock.utc_now()
    n = SystemsRuntime.Proc.unique_integer([:positive])

    row =
      Repo.insert!(%TaskCollaborator{
        id: "tcb_guest_wb_#{n}",
        workspace_id: workspace.id,
        group_id: workspace.salix_group_id,
        conversation_id: task_id,
        title: "Shared Design Task",
        host_user_id: host_user["id"],
        user_id: nil,
        invited_email: email,
        guest_name: guest_name,
        status: "active",
        open_membership: true,
        decided_at: now,
        inserted_at: now,
        updated_at: now
      })

    raw_token = "cgs_" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(24), padding: false)
    token_hash = :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)

    session =
      Repo.insert!(%CollaborationGuestSession{
        id: "cgs_wb_#{n}",
        collaborator_id: row.id,
        workspace_id: workspace.id,
        group_id: workspace.salix_group_id,
        conversation_id: task_id,
        email: email,
        token_hash: token_hash,
        expires_at: DateTime.add(now, 86_400, :second),
        last_used_at: now,
        inserted_at: now,
        updated_at: now
      })

    {row, session, raw_token}
  end

  defp req(session, method, path, opts \\ []) do
    headers = [{"authorization", "Bearer #{session["token"]}"} | Keyword.get(opts, :headers, [])]

    CommaWeb.TestSupport.RouterClient.request!(
      method,
      path,
      Keyword.merge([retry: false], Keyword.put(opts, :headers, headers))
    )
  end

  defp guest_req(token, method, path, opts \\ []) do
    headers = [{"authorization", "Bearer #{token}"} | Keyword.get(opts, :headers, [])]

    CommaWeb.TestSupport.RouterClient.request!(
      method,
      path,
      Keyword.merge([retry: false], Keyword.put(opts, :headers, headers))
    )
  end

  defp public_req(method, path, opts \\ []) do
    CommaWeb.TestSupport.RouterClient.request!(
      method,
      path,
      Keyword.merge([retry: false], opts)
    )
  end

  defp header(res, name) do
    res.headers
    |> Map.get(name)
    |> List.wrap()
    |> List.first()
  end
end
