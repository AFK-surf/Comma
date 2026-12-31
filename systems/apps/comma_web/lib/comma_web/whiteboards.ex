defmodule CommaWeb.Whiteboards do
  @moduledoc """
  HTTP endpoints for Group VFS Whiteboards, direct concurrent image ops,
  video clip export, Apple media format normalization, collaborator media write
  primitives, and unified whiteboard participant avatars:

    * `GET /v1/comma/groups/:group_id/whiteboards`
    * `GET /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `PUT /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `DELETE /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `POST /v1/comma/groups/:group_id/whiteboards/:board_id/realtime-ticket`
    * `GET /v1/comma/whiteboards/:group_id/:board_id/avatars/:user_id/:avatar_id`
    * `POST /v1/comma/workspaces/:workspace_id/whiteboards/:board_id/image-ops`
    * `POST /v1/comma/workspaces/:workspace_id/whiteboards/:board_id/video-export`
    * `POST /v1/comma/workspaces/:workspace_id/whiteboards/:board_id/media-normalize`
    * `GET/PUT /v1/comma/collaborations/:group_id/:task_id/whiteboard`
    * `POST /v1/comma/collaborations/:group_id/:task_id/whiteboard/{realtime-ticket,image-ops,video-export,media-normalize,pin-attachment,uploads}`
    * `GET /v1/comma/collaborations/:group_id/:task_id/whiteboard/uploads/:name`
  """

  import Ecto.Query
  import Plug.Conn
  require Logger
  require SystemsRuntime.Proc

  alias Comma.{Repo, Whiteboards}
  alias Comma.Data.TaskCollaborator
  alias Comma.Stations.Members, as: StationMembers
  alias SalixAgent.MediaBilling

  @max_prompt_bytes 8_000
  @max_title_bytes 256
  @direct_image_op_actions ~w(remove_bg upscale quick_edit split_layers)
  @supported_video_extensions ~w(.mp4 .mov .m4v .webm)
  @allowed_playback_rates [0.5, 1.0, 1.5, 2.0]
  @min_trim_span_ms 200
  @video_export_timeout_ms 60_000
  @media_normalize_timeout_ms 30_000
  @max_chroma_key_dimension 8_192
  @max_chroma_key_pixels 67_108_864
  @chroma_key_lut_g "if(gte(y,165),0,if(lte(y,22),x,clip(round(x/(1-y/255)),0,255)))"
  @chroma_key_lut_rb "if(gte(y,165),0,if(lte(y,22),x,clip(round((x-y)/(1-y/255)),0,255)))"
  @chroma_key_lut_a "round(x*clip((165-y)/143,0,1))"
  @chroma_key_vf "format=rgba,format=gbrap,split[orig][calc];" <>
                   "[calc]extractplanes=r+g+b[r][g][b];" <>
                   "[r][b]lut2=c0='max(0,min(x,y)-abs(x-y))'[rb];" <>
                   "[rb][g]blend=all_mode=subtract,mergeplanes=format=gbrap[mask];" <>
                   "[orig][mask]lut2=c0='#{@chroma_key_lut_g}':c1='#{@chroma_key_lut_rb}':c2='#{@chroma_key_lut_rb}':c3='#{@chroma_key_lut_a}',format=rgba"
  @heif_mimes ~w(image/heic image/heif)
  @tiff_mimes ~w(image/tiff)
  @heif_extensions ~w(.heic .heif)
  @tiff_extensions ~w(.tif .tiff)

  # --- Board CRUD

  def list(conn, group_id) do
    with_group_access(conn, group_id, :read, fn group_scope ->
      conn = fetch_query_params(conn)

      list_opts =
        [
          limit: conn.query_params["limit"],
          cursor: conn.query_params["cursor"]
        ]
        |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)

      case Whiteboards.list(group_scope, list_opts) do
        {:ok, %{"whiteboards" => boards, "next_cursor" => next_cursor}} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> json(200, %{"whiteboards" => boards, "next_cursor" => next_cursor})

        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def show(conn, group_id, board_id) do
    with_group_access(conn, group_id, :read, fn group_scope ->
      case Whiteboards.get(group_scope, board_id) do
        {:ok, %{"board" => board, "revision" => revision}} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_resp_header("etag", format_etag(revision))
          |> json(200, %{"board" => board, "revision" => revision})

        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def put(conn, group_id, board_id) do
    with_group_access(conn, group_id, :write, fn group_scope ->
      user = conn.assigns[:comma_user]
      body = conn.body_params || %{}
      if_match = conn |> get_req_header("if-match") |> List.first()

      case Whiteboards.put(group_scope, board_id, body["board"],
             if_match: if_match,
             actor_id: user["id"],
             conn_id: extract_conn_id(conn, body)
           ) do
        {:ok, %{"board" => saved, "revision" => revision}} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_resp_header("etag", format_etag(revision))
          |> json(200, %{"board" => saved, "revision" => revision})

        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def delete(conn, group_id, board_id) do
    with_group_access(conn, group_id, :write, fn group_scope ->
      case Whiteboards.delete(group_scope, board_id) do
        {:ok, result} ->
          json(conn, 200, result)

        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def realtime_ticket(conn, group_id, board_id) do
    with_group_access_with_role(conn, group_id, fn group_scope, user, role_info ->
      with :ok <- validate_board_id(board_id) do
        revision = current_board_revision(group_scope, board_id)

        actor = %{
          "user_id" => user["id"],
          "display_name" => user_display_name(user),
          "avatar_url" => user_avatar_url(group_id, board_id, user),
          "role" => role_info.role,
          "is_guest" => false,
          "can_write" => role_info.can_write
        }

        mint_realtime_ticket_response(conn, %{
          group_id: group_id,
          board_id: board_id,
          auth_kind: "group_member",
          workspace_id: group_scope["id"],
          tenant_id: group_scope["salix_tenant_id"],
          revision: revision,
          actor: actor
        })
      else
        {:error, reason} -> board_error(conn, reason)
      end
    end)
  end

  # --- Unified Whiteboard Participant Avatar

  def avatar(conn, group_id, board_id, target_user_id, avatar_id) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        task_id = extract_task_id_from_board_id(board_id)

        with :ok <- validate_board_id(board_id),
             {:ok, group_scope} <-
               authorize_whiteboard_avatar_caller(user, session, group_id, task_id),
             true <-
               target_user_belongs_to_whiteboard?(group_scope, group_id, task_id, target_user_id),
             {:ok, content_type, body} <- Comma.ProfileAvatar.fetch(target_user_id, avatar_id) do
          conn
          |> put_resp_header("cache-control", "private, max-age=31536000, immutable")
          |> put_resp_content_type(content_type)
          |> send_resp(200, body)
        else
          false ->
            json(conn, 404, %{"error" => "not_found"})

          {:error, :forbidden} ->
            json(conn, 403, %{"error" => "forbidden"})

          {:error, :not_found} ->
            json(conn, 404, %{"error" => "not_found"})

          {:error, {:bad_request, message}} ->
            json(conn, 400, %{"error" => "bad_request", "message" => message})

          {:error, _reason} ->
            json(conn, 503, %{"error" => "avatar_storage_unavailable"})
        end

      _ ->
        json(conn, 401, %{"error" => "unauthorized"})
    end
  end

  @doc """
  Returns true if `target_user_id` is either a member/owner of `group_id`'s
  workspace or a host/active/invited collaborator on `task_id`.
  """
  @spec target_user_belongs_to_whiteboard?(map(), String.t(), String.t() | nil, String.t()) ::
          boolean()
  def target_user_belongs_to_whiteboard?(group_scope, group_id, task_id, target_user_id)
      when is_map(group_scope) and is_binary(group_id) and is_binary(target_user_id) and
             target_user_id != "" do
    owner_match? = group_scope["owner_user_id"] == target_user_id

    workspace_member? =
      case group_scope["salix_tenant_id"] do
        tenant_id when is_binary(tenant_id) and tenant_id != "" ->
          match?({:ok, _role}, StationMembers.role(tenant_id, group_id, target_user_id))

        _ ->
          false
      end

    collaborator_match? =
      is_binary(task_id) and task_id != "" and
        Repo.exists?(
          from(c in TaskCollaborator,
            where:
              c.group_id == ^group_id and
                c.conversation_id == ^task_id and
                (c.host_user_id == ^target_user_id or
                   (c.user_id == ^target_user_id and c.status in ["invited", "active"]))
          )
        )

    owner_match? or workspace_member? or collaborator_match?
  end

  def target_user_belongs_to_whiteboard?(_group_scope, _group_id, _task_id, _target_user_id),
    do: false

  # --- Collaborator Task Whiteboard Endpoints (strictly pinned to canonical wb_<task_id>)

  def collab_show(conn, group_id, task_id) do
    with_collaborator_access(conn, group_id, task_id, [read_only?: true], fn group_scope, _user ->
      board_id = Whiteboards.canonical_task_board_id(task_id)

      case Whiteboards.get(group_scope, board_id) do
        {:ok, %{"board" => board, "revision" => revision}} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> put_resp_header("etag", format_etag(revision))
          |> json(200, %{"board" => board, "revision" => revision})

        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def collab_put(conn, group_id, task_id) do
    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, user ->
      board_id = Whiteboards.canonical_task_board_id(task_id)
      body = conn.body_params || %{}
      if_match = conn |> get_req_header("if-match") |> List.first()

      with :ok <- validate_collaborator_asset_paths(group_scope, board_id, task_id, body["board"]),
           {:ok, %{"board" => saved, "revision" => revision}} <-
             Whiteboards.put(group_scope, board_id, body["board"],
               if_match: if_match,
               actor_id: user["id"],
               conn_id: extract_conn_id(conn, body)
             ) do
        conn
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("etag", format_etag(revision))
        |> json(200, %{"board" => saved, "revision" => revision})
      else
        {:error, reason} ->
          board_error(conn, reason)
      end
    end)
  end

  def collab_realtime_ticket(conn, group_id, task_id) do
    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, user ->
      board_id = Whiteboards.canonical_task_board_id(task_id)
      revision = current_board_revision(group_scope, board_id)

      actor = %{
        "user_id" => user["id"],
        "display_name" => user_display_name(user),
        "avatar_url" => user_avatar_url(group_id, board_id, user),
        "role" => "collaborator",
        "is_guest" => false,
        "can_write" => true
      }

      mint_realtime_ticket_response(conn, %{
        group_id: group_id,
        board_id: board_id,
        task_id: task_id,
        auth_kind: "collaborator",
        workspace_id: group_scope["id"],
        tenant_id: group_scope["salix_tenant_id"],
        revision: revision,
        actor: actor
      })
    end)
  end

  def collab_image_op(conn, group_id, task_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_collaborator_access(conn, group_id, task_id, [closed_status: :forbidden], fn group_scope,
                                                                                      user ->
      body = conn.body_params || %{}

      if is_binary(body["task_conversation_id"]) and body["task_conversation_id"] != "" and
           body["task_conversation_id"] != task_id do
        image_op_error(conn, {:error, :not_found})
      else
        board_id = Whiteboards.canonical_task_board_id(task_id)
        workspace = collab_workspace_context(group_scope, group_id)

        with :ok <- validate_board_id(board_id),
             {:ok, request_id} <- validate_request_id(body["client_request_id"]),
             {:ok, action} <- validate_image_op_action(body["action"]),
             {:ok, user_prompt} <- validate_prompt(action, body["prompt"]),
             {:ok, source_node_id} <- validate_source_node_id(body["source_node_id"]),
             {:ok, node_id} <- validate_optional_node_id(body["node_id"]),
             {:ok, source_file_path} <- validate_source_file_path(body["source_file_path"]),
             {:ok, source_title} <- validate_source_title(body["source_title"]),
             :ok <-
               ensure_board_allows_image_op_source(
                 group_scope,
                 board_id,
                 source_node_id,
                 source_file_path
               ),
             {:ok, stored, output_mime, layers} <-
               run_tracked_image_op(
                 group_id,
                 board_id,
                 task_id,
                 request_id,
                 action,
                 user_prompt,
                 source_node_id,
                 node_id,
                 source_file_path,
                 source_title,
                 workspace,
                 group_scope,
                 user
               ) do
          Logger.info(
            "whiteboard collab image op completed group=#{group_id} action=#{action} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
          )

          json(
            conn,
            200,
            image_op_response_body(
              stored,
              output_mime,
              layers,
              action,
              source_node_id,
              task_id
            )
          )
        else
          error -> image_op_error(conn, error)
        end
      end
    end)
  end

  def collab_video_export(conn, group_id, task_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, _user ->
      body = conn.body_params || %{}
      raw_source_path = Map.get(body, "source_file_path", Map.get(body, "source_path"))

      if is_binary(body["task_conversation_id"]) and body["task_conversation_id"] != "" and
           body["task_conversation_id"] != task_id do
        media_endpoint_error(conn, {:error, :not_found})
      else
        board_id = Whiteboards.canonical_task_board_id(task_id)

        with :ok <- validate_board_id(board_id),
             {:ok, source_file_path} <- validate_source_file_path(raw_source_path),
             {:ok, source_ext} <- validate_source_video_ext(source_file_path),
             {:ok, trim_start_ms, trim_end_ms} <-
               validate_trim_range(body["trim_start_ms"], body["trim_end_ms"]),
             {:ok, muted} <- validate_muted(body["muted"]),
             {:ok, playback_rate} <- validate_playback_rate(body["playback_rate"]),
             {:ok, source_title} <- validate_source_title(body["source_title"]),
             :ok <- ensure_board_references_upload(group_scope, board_id, source_file_path),
             {:ok, ffmpeg} <- find_ffmpeg(),
             {:ok, upload} <- open_source_video(group_scope, source_file_path),
             {:ok, stored, output_duration_ms} <-
               run_video_export(
                 ffmpeg,
                 group_scope,
                 board_id,
                 upload,
                 source_ext,
                 source_title,
                 source_file_path,
                 trim_start_ms,
                 trim_end_ms,
                 muted,
                 playback_rate
               ) do
          Logger.info(
            "whiteboard collab video export completed group=#{group_id} duration_ms=#{output_duration_ms} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
          )

          json(conn, 200, %{
            "file_path" => stored["path"],
            "mime_type" => "video/mp4",
            "name" => stored["name"],
            "size" => stored["size"],
            "duration_ms" => output_duration_ms
          })
        else
          error -> media_endpoint_error(conn, error)
        end
      end
    end)
  end

  def collab_upload(conn, group_id, task_id, name) do
    with_collaborator_access(conn, group_id, task_id, [read_only?: true], fn group_scope, _user ->
      board_id = Whiteboards.canonical_task_board_id(task_id)
      path = "/uploads/" <> to_string(name)

      with :ok <- ensure_board_references_upload(group_scope, board_id, path),
           {:ok, upload} <- Comma.GroupFiles.open_upload(group_scope, name),
           {:ok, conn} <-
             conn
             |> put_resp_header("cache-control", "private, no-store")
             |> CommaWeb.AttachmentDownload.send(upload) do
        conn
      else
        {:error, reason} -> board_error(conn, reason)
      end
    end)
  end

  def collab_pin_attachment(conn, group_id, task_id) do
    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, _user ->
      board_id = Whiteboards.canonical_task_board_id(task_id)
      body = conn.body_params || %{}

      with :ok <- validate_board_id(board_id),
           {:ok, message_id} <- validate_pin_message_id(body["message_id"]),
           {:ok, attachment_index} <- validate_pin_attachment_index(body["attachment_index"]),
           {:ok, attachment} <-
             Comma.ConversationAttachments.open(
               group_scope,
               task_id,
               message_id,
               attachment_index
             ),
           {:ok, stored} <- store_pinned_attachment(group_scope, board_id, attachment) do
        json(conn, 200, %{
          "path" => stored["path"],
          "name" => stored["name"],
          "size" => stored["size"],
          "mime_type" => attachment.content_type,
          "file_name" => attachment.file_name
        })
      else
        error -> media_endpoint_error(conn, error)
      end
    end)
  end

  def collab_upload_media(conn, group_id, task_id) do
    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, _user ->
      conn = fetch_query_params(conn)
      board_id = Whiteboards.canonical_task_board_id(task_id)

      with :ok <- validate_board_id(board_id),
           {:ok, bytes, raw_name, mime_type, kind} <- extract_collab_media_upload(conn),
           scoped_name = build_scoped_collab_upload_filename(board_id, raw_name, mime_type, kind),
           {:ok, stored} <- Comma.GroupFiles.store(group_scope, scoped_name, bytes) do
        json(conn, 200, %{
          "path" => stored["path"],
          "name" => stored["name"],
          "size" => stored["size"],
          "mime_type" => mime_type
        })
      else
        error -> media_endpoint_error(conn, error)
      end
    end)
  end

  def collab_normalize_media(conn, group_id, task_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_collaborator_access(conn, group_id, task_id, [], fn group_scope, _user ->
      conn = fetch_query_params(conn)
      board_id = Whiteboards.canonical_task_board_id(task_id)

      with :ok <- validate_board_id(board_id) do
        do_normalize_media(conn, group_scope, group_id, "wb-upload-#{board_id}-", started)
      else
        error -> media_endpoint_error(conn, error)
      end
    end)
  end

  @doc """
  Validates that any newly added asset upload paths in `board` written by a
  cross-workspace collaborator or external guest are either:

    1. Already referenced in the existing saved `.cboard.json`;
    2. Scoped to this board (`wb-crop-<board_id>-*`, `wb-upload-<board_id>-*`,
       `wb-pin-<board_id>-*`, or legacy `whiteboard-crop-<board_id>-*`) AND
       verified to exist in the Group VFS; or
    3. Verified to be referenced by a message in this Task conversation (`task_id`).

  Unrelated workspace upload paths are rejected with `{:error, :forbidden}`.
  """
  @spec validate_collaborator_asset_paths(map(), String.t(), String.t(), term()) ::
          :ok | {:error, :forbidden}
  def validate_collaborator_asset_paths(
        group_scope,
        board_id,
        task_id,
        %{"nodes" => nodes} = board
      )
      when is_map(group_scope) and is_binary(board_id) and is_binary(task_id) and is_list(nodes) do
    incoming_paths = extract_board_asset_paths(board)

    if MapSet.size(incoming_paths) == 0 do
      :ok
    else
      existing_paths =
        case Whiteboards.get(group_scope, board_id) do
          {:ok, %{"board" => existing_board}} -> extract_board_asset_paths(existing_board)
          _ -> MapSet.new()
        end

      added_paths = MapSet.difference(incoming_paths, existing_paths)

      if MapSet.size(added_paths) == 0 do
        :ok
      else
        check_added_collaborator_paths(group_scope, board_id, task_id, added_paths)
      end
    end
  end

  def validate_collaborator_asset_paths(_group_scope, _board_id, _task_id, _board), do: :ok

  # --- Direct Concurrent Image Ops Inside a Task

  def run_image_op(conn, workspace_id, board_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_workspace_writer(conn, workspace_id, fn workspace, user ->
      session = conn.assigns[:comma_session]
      body = conn.body_params || %{}

      with :ok <- validate_board_id(board_id),
           {:ok, request_id} <- validate_request_id(body["client_request_id"]),
           {:ok, task_conversation_id} <-
             validate_task_conversation_id(body["task_conversation_id"]),
           {:ok, action} <- validate_image_op_action(body["action"]),
           {:ok, user_prompt} <- validate_prompt(action, body["prompt"]),
           {:ok, source_node_id} <- validate_source_node_id(body["source_node_id"]),
           {:ok, node_id} <- validate_optional_node_id(body["node_id"]),
           {:ok, source_file_path} <- validate_source_file_path(body["source_file_path"]),
           {:ok, source_title} <- validate_source_title(body["source_title"]),
           {:ok, group_scope} <-
             authorize_task_conversation(user, session, workspace, task_conversation_id),
           {:ok, stored, output_mime, layers} <-
             run_tracked_image_op(
               workspace.salix_group_id,
               board_id,
               task_conversation_id,
               request_id,
               action,
               user_prompt,
               source_node_id,
               node_id,
               source_file_path,
               source_title,
               workspace,
               group_scope,
               user
             ) do
        Logger.info(
          "whiteboard image op completed group=#{workspace.salix_group_id} action=#{action} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
        )

        json(
          conn,
          200,
          image_op_response_body(
            stored,
            output_mime,
            layers,
            action,
            source_node_id,
            task_conversation_id
          )
        )
      else
        error -> image_op_error(conn, error)
      end
    end)
  end

  # --- Video Clip Export (Trim / Mute / Playback Speed)

  def export_video(conn, workspace_id, board_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_workspace_writer(conn, workspace_id, fn workspace, user ->
      session = conn.assigns[:comma_session]
      body = conn.body_params || %{}
      raw_source_path = Map.get(body, "source_file_path", Map.get(body, "source_path"))

      with :ok <- validate_board_id(board_id),
           {:ok, task_conversation_id} <-
             validate_task_conversation_id(body["task_conversation_id"]),
           {:ok, source_file_path} <- validate_source_file_path(raw_source_path),
           {:ok, source_ext} <- validate_source_video_ext(source_file_path),
           {:ok, trim_start_ms, trim_end_ms} <-
             validate_trim_range(body["trim_start_ms"], body["trim_end_ms"]),
           {:ok, muted} <- validate_muted(body["muted"]),
           {:ok, playback_rate} <- validate_playback_rate(body["playback_rate"]),
           {:ok, source_title} <- validate_source_title(body["source_title"]),
           {:ok, group_scope} <-
             authorize_task_conversation(user, session, workspace, task_conversation_id),
           {:ok, ffmpeg} <- find_ffmpeg(),
           {:ok, upload} <- open_source_video(group_scope, source_file_path),
           {:ok, stored, output_duration_ms} <-
             run_video_export(
               ffmpeg,
               group_scope,
               board_id,
               upload,
               source_ext,
               source_title,
               source_file_path,
               trim_start_ms,
               trim_end_ms,
               muted,
               playback_rate
             ) do
        Logger.info(
          "whiteboard video export completed group=#{workspace.salix_group_id} duration_ms=#{output_duration_ms} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
        )

        json(conn, 200, %{
          "file_path" => stored["path"],
          "mime_type" => "video/mp4",
          "name" => stored["name"],
          "size" => stored["size"],
          "duration_ms" => output_duration_ms
        })
      else
        error -> media_endpoint_error(conn, error)
      end
    end)
  end

  # --- Apple Media Format Normalize (HEIC/HEIF/TIFF -> JPEG/PNG)

  def normalize_media(conn, workspace_id, board_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_workspace_writer(conn, workspace_id, fn workspace, user ->
      conn = fetch_query_params(conn)
      session = conn.assigns[:comma_session]

      with :ok <- validate_board_id(board_id),
           {:ok, task_conversation_id} <-
             validate_task_conversation_id(conn.query_params["task_conversation_id"]),
           {:ok, group_scope} <-
             authorize_task_conversation(user, session, workspace, task_conversation_id) do
        do_normalize_media(conn, group_scope, workspace.salix_group_id, "", started)
      else
        error -> media_endpoint_error(conn, error)
      end
    end)
  end

  defp do_normalize_media(conn, group_scope, group_id, filename_prefix, started) do
    with {:ok, format_kind, raw_name} <- detect_normalize_input(conn),
         {:ok, body, conn} <-
           read_raw_body_bounded(conn, Comma.GroupFiles.max_upload_bytes()),
         {:ok, out_bytes, out_mime} <- run_media_normalize(format_kind, body),
         {:ok, natural_w, natural_h} <- extract_image_dimensions(out_mime, out_bytes),
         out_filename = filename_prefix <> build_normalized_filename(raw_name, out_mime),
         {:ok, stored} <- Comma.GroupFiles.store(group_scope, out_filename, out_bytes) do
      Logger.info(
        "whiteboard media normalize completed group=#{group_id} kind=#{format_kind} mime=#{out_mime} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
      )

      json(conn, 200, %{
        "file_path" => stored["path"],
        "mime_type" => out_mime,
        "name" => stored["name"],
        "size" => stored["size"],
        "natural_w" => natural_w,
        "natural_h" => natural_h
      })
    else
      error -> media_endpoint_error(conn, error)
    end
  end

  # --- Authorization

  defp with_group_access(conn, group_id, access, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case authorize_group_access(user, session, group_id, access) do
          {:ok, group_scope} -> fun.(group_scope)
          {:error, reason} -> board_error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp authorize_group_access(user, session, group_id, access) do
    with :ok <- session_for_access(session, access) do
      case Comma.Workspaces.authorize_group(user, session, group_id) do
        {:ok, group_scope} ->
          {:ok, group_scope}

        {:error, :forbidden} ->
          {:error, :forbidden}

        {:error, :not_found} ->
          authorize_group_member(user, session, group_id, access)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp authorize_group_member(user, session, group_id, access) do
    with {:ok, workspace_map} <- Comma.Workspaces.get_by_group(group_id),
         {:ok, _workspace, role} <- Comma.Stations.member(user, session, workspace_map["id"]) do
      if access == :write and Comma.Stations.Members.read_only_role?(role) do
        {:error, :forbidden}
      else
        {:ok, workspace_map}
      end
    end
  end

  defp with_group_access_with_role(conn, group_id, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case authorize_group_access_with_role(user, session, group_id) do
          {:ok, group_scope, role_info} -> fun.(group_scope, user, role_info)
          {:error, reason} -> board_error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp authorize_group_access_with_role(user, session, group_id) do
    with :ok <- session_for_access(session, :read) do
      case Comma.Workspaces.authorize_group(user, session, group_id) do
        {:ok, group_scope} ->
          {:ok, group_scope, %{role: "owner", can_write: true}}

        {:error, :forbidden} ->
          {:error, :forbidden}

        {:error, :not_found} ->
          with {:ok, workspace_map} <- Comma.Workspaces.get_by_group(group_id),
               {:ok, _workspace, role} <-
                 Comma.Stations.member(user, session, workspace_map["id"]) do
            {:ok, workspace_map,
             %{
               role: to_string(role),
               can_write: not Comma.Stations.Members.read_only_role?(role)
             }}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp with_collaborator_access(conn, group_id, task_id, opts, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        closed_status = Keyword.get(opts, :closed_status, :not_found)
        read_only? = Keyword.get(opts, :read_only?, false)

        with {:ok, group_scope} <-
               Comma.Collaborations.authorize_member(user, session, group_id, task_id),
             :ok <- check_collab_task_access(group_scope, task_id, read_only?, closed_status) do
          fun.(group_scope, user)
        else
          {:error, reason} -> board_error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp check_collab_task_access(group_scope, task_id, true, _closed_status) do
    Comma.Collaborations.readable_task(group_scope, task_id)
  end

  defp check_collab_task_access(group_scope, task_id, false, closed_status) do
    case Comma.Collaborations.open_task(group_scope, task_id) do
      :ok -> :ok
      {:error, {:conflict, "task_closed"}} -> {:error, closed_status}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collab_workspace_context(group_scope, group_id) do
    %{
      id: group_scope["id"],
      salix_group_id: group_id,
      salix_tenant_id: group_scope["salix_tenant_id"],
      salix_router_agent_id: group_scope["router_agent_id"],
      owner_user_id: group_scope["owner_user_id"]
    }
  end

  defp mint_realtime_ticket_response(conn, params) do
    case CommaWeb.WhiteboardRealtimeSocket.mint_ticket(conn, params) do
      {:ok, payload} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(200, payload)

      {:error, :rate_limited, retry_after} ->
        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> json(429, %{"error" => "rate_limited"})

      {:error, _reason} ->
        json(conn, 503, %{"error" => "realtime_unavailable"})
    end
  end

  defp current_board_revision(group_scope, board_id) do
    case Whiteboards.get(group_scope, board_id) do
      {:ok, %{"revision" => revision}} -> revision
      _ -> nil
    end
  end

  defp extract_conn_id(conn, body) do
    raw =
      case body["conn_id"] do
        v when is_binary(v) -> v
        _ -> conn |> get_req_header("x-whiteboard-conn-id") |> List.first()
      end

    case raw do
      v when is_binary(v) ->
        case String.trim(v) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp user_display_name(user) when is_map(user) do
    case user["name"] do
      name when is_binary(name) ->
        case String.trim(name) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp user_display_name(_), do: nil

  defp user_avatar_url(group_id, board_id, %{"id" => user_id, "avatar_id" => avatar_id})
       when is_binary(group_id) and group_id != "" and is_binary(board_id) and board_id != "" and
              is_binary(user_id) and user_id != "" and is_binary(avatar_id) and avatar_id != "" do
    "/v1/comma/whiteboards/#{group_id}/#{board_id}/avatars/#{user_id}/#{avatar_id}"
  end

  defp user_avatar_url(_group_id, _board_id, _user), do: nil

  defp extract_task_id_from_board_id("wb_" <> task_id) when byte_size(task_id) > 0, do: task_id
  defp extract_task_id_from_board_id(_board_id), do: nil

  defp authorize_whiteboard_avatar_caller(user, session, group_id, task_id) do
    with :ok <- session_for_access(session, :read) do
      case authorize_group_access(user, session, group_id, :read) do
        {:ok, group_scope} ->
          {:ok, group_scope}

        {:error, reason} ->
          if is_binary(task_id) do
            Comma.Collaborations.authorize_member(user, session, group_id, task_id)
          else
            {:error, reason}
          end
      end
    end
  end

  # --- Collaborator Asset Path Validation & Media Write Helpers

  defp extract_board_asset_paths(%{"nodes" => nodes}) when is_list(nodes) do
    Enum.reduce(nodes, MapSet.new(), fn
      %{} = node, acc ->
        asset = if is_map(node["asset"]), do: node["asset"], else: %{}
        video = if is_map(node["video"]), do: node["video"], else: %{}

        [asset["file_path"], asset["poster_path"], video["poster_path"], node["source_file_path"]]
        |> Enum.reduce(acc, fn
          path, inner when is_binary(path) and path != "" -> MapSet.put(inner, path)
          _, inner -> inner
        end)

      _, acc ->
        acc
    end)
  end

  defp extract_board_asset_paths(_), do: MapSet.new()

  defp check_added_collaborator_paths(group_scope, board_id, task_id, added_paths) do
    {unchecked, invalid?} =
      Enum.reduce(added_paths, {[], false}, fn path, {rest, bad?} ->
        cond do
          bad? ->
            {rest, true}

          not Whiteboards.valid_upload_path?(path) ->
            {rest, true}

          scoped_board_upload_path?(path, board_id) and vfs_upload_exists?(group_scope, path) ->
            {rest, false}

          true ->
            {[path | rest], false}
        end
      end)

    cond do
      invalid? ->
        {:error, :forbidden}

      unchecked == [] ->
        :ok

      true ->
        msg_paths = task_message_upload_paths(group_scope, task_id)

        if Enum.all?(unchecked, &MapSet.member?(msg_paths, &1)) do
          :ok
        else
          {:error, :forbidden}
        end
    end
  end

  defp scoped_board_upload_path?(path, board_id)
       when is_binary(path) and is_binary(board_id) do
    prefix_len = byte_size("/uploads/") + 22 + 1

    if Whiteboards.valid_upload_path?(path) and byte_size(path) > prefix_len do
      filename = binary_part(path, prefix_len, byte_size(path) - prefix_len)

      Enum.any?(
        ["wb-crop-", "wb-upload-", "wb-pin-", "wb-op-", "wb-export-", "whiteboard-crop-"],
        fn prefix ->
          expected = prefix <> board_id

          String.starts_with?(filename, expected <> "-") or
            String.starts_with?(filename, expected <> ".")
        end
      )
    else
      false
    end
  end

  defp scoped_board_upload_path?(_, _), do: false

  defp vfs_upload_exists?(group_scope, "/uploads/" <> name) do
    match?({:ok, _}, Comma.GroupFiles.open_upload(group_scope, name))
  end

  defp vfs_upload_exists?(_, _), do: false

  defp task_message_upload_paths(group_scope, task_id) do
    collect_task_message_upload_paths(group_scope, task_id, nil, 2, MapSet.new())
  end

  defp collect_task_message_upload_paths(_group_scope, _task_id, _before, 0, acc), do: acc

  defp collect_task_message_upload_paths(group_scope, task_id, before, pages_left, acc) do
    opts = if before, do: [limit: 100, before: before], else: [limit: 100]

    case safe_list_task_messages(group_scope, task_id, opts) do
      {:ok, %{"messages" => messages} = page} when is_list(messages) ->
        next_acc =
          Enum.reduce(messages, acc, fn msg, inner ->
            extract_message_upload_paths(msg, inner)
          end)

        has_older = page["has_older"] == true
        next_before = get_in(page, ["covered", "first_seq"])

        if has_older and is_integer(next_before) and next_before > 1 do
          collect_task_message_upload_paths(
            group_scope,
            task_id,
            Integer.to_string(next_before),
            pages_left - 1,
            next_acc
          )
        else
          next_acc
        end

      _ ->
        acc
    end
  end

  defp safe_list_task_messages(group_scope, task_id, opts) do
    try do
      Comma.Salix.Client.impl().list_group_conversation_message_page(group_scope, task_id, opts)
    rescue
      _ -> {:error, :unavailable}
    catch
      _, _ -> {:error, :unavailable}
    end
  end

  defp extract_message_upload_paths(%{"content" => content}, acc) when is_list(content) do
    Enum.reduce(content, acc, fn
      %{} = block, inner ->
        candidates = [
          block["path"],
          block["file_path"],
          block["workspace_path"],
          get_in(block, ["blob_ref", "path"])
        ]

        inner =
          Enum.reduce(candidates, inner, fn
            p, set when is_binary(p) ->
              if Whiteboards.valid_upload_path?(p), do: MapSet.put(set, p), else: set

            _, set ->
              set
          end)

        case block["text"] do
          text when is_binary(text) -> extract_upload_paths_from_text(text, inner)
          _ -> inner
        end

      text, inner when is_binary(text) ->
        extract_upload_paths_from_text(text, inner)

      _, inner ->
        inner
    end)
  end

  defp extract_message_upload_paths(%{"content" => text}, acc) when is_binary(text) do
    extract_upload_paths_from_text(text, acc)
  end

  defp extract_message_upload_paths(_, acc), do: acc

  defp extract_upload_paths_from_text(text, acc) when is_binary(text) do
    if String.contains?(text, "/uploads/") do
      Regex.scan(~r|/uploads/[A-Za-z0-9_-]{22}-[A-Za-z0-9._-]+|, text)
      |> Enum.reduce(acc, fn [path], set -> MapSet.put(set, path) end)
    else
      acc
    end
  end

  defp validate_pin_message_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    if trimmed != "" and byte_size(trimmed) <= 128,
      do: {:ok, trimmed},
      else: {:error, {:bad_request, "message_id is required"}}
  end

  defp validate_pin_message_id(_), do: {:error, {:bad_request, "message_id is required"}}

  defp validate_pin_attachment_index(idx) when is_integer(idx) and idx >= 0, do: {:ok, idx}

  defp validate_pin_attachment_index(idx) when is_binary(idx) do
    case Integer.parse(String.trim(idx)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, {:bad_request, "attachment_index must be a non-negative integer"}}
    end
  end

  defp validate_pin_attachment_index(_),
    do: {:error, {:bad_request, "attachment_index must be a non-negative integer"}}

  defp store_pinned_attachment(group_scope, board_id, attachment) do
    max_stream = Comma.GroupFiles.max_stream_upload_bytes()
    max_mem = Comma.GroupFiles.max_upload_bytes()

    cond do
      not is_integer(attachment.size) or attachment.size <= 0 ->
        {:error, {:bad_request, "attachment is empty"}}

      attachment.size > max_stream ->
        {:error, :too_large}

      true ->
        pin_name =
          build_scoped_collab_upload_filename(
            board_id,
            attachment.file_name,
            attachment.content_type,
            :pin
          )

        with {:ok, stream} <- Comma.ConversationAttachments.stream(attachment, nil) do
          if attachment.size <= max_mem do
            bytes = IO.iodata_to_binary(Enum.to_list(stream))

            if byte_size(bytes) == 0 do
              {:error, {:bad_request, "attachment is empty"}}
            else
              Comma.GroupFiles.store(group_scope, pin_name, bytes)
            end
          else
            Comma.GroupFiles.store_stream(group_scope, pin_name, attachment.size, stream)
          end
        end
    end
  end

  defp extract_collab_media_upload(conn) do
    params = conn.body_params || %{}
    max_bytes = Comma.GroupFiles.max_upload_bytes()

    case params do
      %{"file" => %Plug.Upload{path: path, filename: filename, content_type: ct}}
      when is_binary(path) ->
        case File.read(path) do
          {:ok, ""} ->
            {:error, {:bad_request, "file is empty"}}

          {:ok, bytes} when byte_size(bytes) > max_bytes ->
            {:error, :too_large}

          {:ok, bytes} ->
            raw_name = filename || conn.query_params["name"] || "upload.png"
            mime = normalize_collab_upload_mime(ct, raw_name)

            kind =
              detect_collab_upload_kind(params["kind"] || conn.query_params["kind"], raw_name)

            {:ok, bytes, raw_name, mime, kind}

          {:error, _} ->
            {:error, {:bad_request, "unreadable upload"}}
        end

      %{"content_base64" => b64} when is_binary(b64) ->
        case decode_base64_tolerant(b64) do
          {:ok, ""} ->
            {:error, {:bad_request, "content_base64 is empty"}}

          {:ok, bytes} when byte_size(bytes) > max_bytes ->
            {:error, :too_large}

          {:ok, bytes} ->
            raw_name = params["filename"] || params["name"] || "upload.png"
            mime = normalize_collab_upload_mime(params["mime_type"], raw_name)

            kind =
              detect_collab_upload_kind(params["kind"] || conn.query_params["kind"], raw_name)

            {:ok, bytes, raw_name, mime, kind}

          :error ->
            {:error, {:bad_request, "content_base64 must be valid base64"}}
        end

      _ ->
        {:error, {:bad_request, "file or content_base64 is required"}}
    end
  end

  defp detect_collab_upload_kind("crop", _raw_name), do: :crop

  defp detect_collab_upload_kind(_kind, raw_name) when is_binary(raw_name) do
    base = Path.basename(raw_name)

    if String.starts_with?(base, "wb-crop-") or String.starts_with?(base, "whiteboard-crop-") do
      :crop
    else
      :upload
    end
  end

  defp detect_collab_upload_kind(_, _), do: :upload

  defp normalize_collab_upload_mime(raw_mime, raw_name) do
    ct = normalize_content_type(raw_mime)

    if ct != "" and ct != "application/octet-stream" do
      ct
    else
      case String.downcase(Path.extname(to_string(raw_name))) do
        ".png" -> "image/png"
        ".jpg" -> "image/jpeg"
        ".jpeg" -> "image/jpeg"
        ".webp" -> "image/webp"
        ".gif" -> "image/gif"
        ".mp4" -> "video/mp4"
        ".mov" -> "video/quicktime"
        ".webm" -> "video/webm"
        _ -> "application/octet-stream"
      end
    end
  end

  defp build_scoped_collab_upload_filename(board_id, raw_name, mime_type, kind) do
    prefix =
      case kind do
        :crop -> "wb-crop-#{board_id}-"
        :pin -> "wb-pin-#{board_id}-"
        _ -> "wb-upload-#{board_id}-"
      end

    raw_base =
      raw_name
      |> to_string()
      |> String.trim()
      |> Path.basename()

    raw_ext = raw_base |> Path.extname() |> String.downcase()

    ext =
      if raw_ext in Comma.GroupFiles.allowed_extensions() do
        raw_ext
      else
        case mime_type do
          "image/png" -> ".png"
          "image/jpeg" -> ".jpg"
          "image/webp" -> ".webp"
          "image/gif" -> ".gif"
          "video/mp4" -> ".mp4"
          "video/quicktime" -> ".mov"
          "video/webm" -> ".webm"
          "application/pdf" -> ".pdf"
          _ -> ".png"
        end
      end

    stem =
      raw_base
      |> Path.rootname()
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 64)
      |> case do
        "" -> "asset"
        "." <> _ -> "asset"
        name -> name
      end

    prefix <> stem <> ext
  end

  defp ensure_board_references_upload(group_scope, board_id, path) do
    if scoped_board_upload_path?(path, board_id) do
      :ok
    else
      with {:ok, %{"board" => board}} <- Whiteboards.get(group_scope, board_id),
           true <- Whiteboards.board_references_upload_path?(board, path) do
        :ok
      else
        _ -> {:error, :not_found}
      end
    end
  end

  defp ensure_board_allows_image_op_source(group_scope, board_id, source_node_id, path) do
    with {:ok, %{"board" => board}} <- Whiteboards.get(group_scope, board_id),
         true <-
           Whiteboards.board_references_upload_path?(board, path) or
             Whiteboards.board_allows_crop_upload_path?(board, board_id, source_node_id, path) do
      :ok
    else
      _ -> {:error, :not_found}
    end
  end

  defp session_for_access(%{"restricted" => true}, _access), do: {:error, :forbidden}
  defp session_for_access(_session, _access), do: :ok

  defp with_workspace_writer(conn, workspace_id, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case Comma.Stations.member(user, session, workspace_id) do
          {:ok, workspace, role} ->
            if Comma.Stations.Members.read_only_role?(role) do
              json(conn, 403, %{error: "forbidden"})
            else
              case fun.(workspace, user) do
                %Plug.Conn{} = done -> done
                {:error, reason} -> board_error(conn, reason)
                other -> board_error(conn, other)
              end
            end

          {:error, :forbidden} ->
            json(conn, 403, %{error: "forbidden"})

          _ ->
            json(conn, 404, %{error: "not_found"})
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  # --- Shared Input Validation

  defp validate_board_id(board_id) do
    if Whiteboards.valid_board_id?(board_id),
      do: :ok,
      else: {:error, {:bad_request, "board_id is invalid"}}
  end

  defp validate_request_id(id) when is_binary(id) and byte_size(id) in 1..128, do: {:ok, id}

  defp validate_request_id(_id),
    do: {:error, {:bad_request, "client_request_id is required"}}

  defp validate_source_node_id(id) when is_binary(id) and byte_size(id) in 1..128,
    do: {:ok, id}

  defp validate_source_node_id(_id),
    do: {:error, {:bad_request, "source_node_id is required"}}

  defp validate_source_file_path(path) do
    if Whiteboards.valid_upload_path?(path),
      do: {:ok, path},
      else: {:error, {:bad_request, "source_file_path must match /uploads/<token>-<name>"}}
  end

  defp validate_source_title(nil), do: {:ok, ""}

  defp validate_source_title(title) when is_binary(title) do
    trimmed = String.trim(title)

    if byte_size(trimmed) <= @max_title_bytes,
      do: {:ok, trimmed},
      else: {:error, {:bad_request, "source_title is too long"}}
  end

  defp validate_source_title(_title),
    do: {:error, {:bad_request, "source_title must be a string"}}

  defp validate_prompt("quick_edit", prompt) when is_binary(prompt) do
    trimmed = String.trim(prompt)

    cond do
      trimmed == "" -> {:error, {:bad_request, "prompt is required for quick_edit"}}
      byte_size(trimmed) > @max_prompt_bytes -> {:error, {:bad_request, "prompt is too long"}}
      true -> {:ok, trimmed}
    end
  end

  defp validate_prompt("quick_edit", _prompt),
    do: {:error, {:bad_request, "prompt is required for quick_edit"}}

  defp validate_prompt(_action, nil), do: {:ok, nil}

  defp validate_prompt(_action, prompt) when is_binary(prompt) do
    trimmed = String.trim(prompt)

    cond do
      trimmed == "" -> {:ok, nil}
      byte_size(trimmed) > @max_prompt_bytes -> {:error, {:bad_request, "prompt is too long"}}
      true -> {:ok, trimmed}
    end
  end

  defp validate_prompt(_action, _prompt),
    do: {:error, {:bad_request, "prompt must be a string"}}

  defp append_extra_prompt(base, nil), do: base
  defp append_extra_prompt(base, extra), do: base <> "\nAdditional instructions: " <> extra

  # --- Direct Image Op Helpers

  defp validate_task_conversation_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    if trimmed != "" and byte_size(id) in 1..128 do
      {:ok, trimmed}
    else
      {:error, {:bad_request, "task_conversation_id is required"}}
    end
  end

  defp validate_task_conversation_id(_id),
    do: {:error, {:bad_request, "task_conversation_id is required"}}

  defp validate_image_op_action(action) when action in @direct_image_op_actions,
    do: {:ok, action}

  defp validate_image_op_action(action) when is_binary(action),
    do:
      {:error,
       {:bad_request, "action must be one of remove_bg, upscale, quick_edit, split_layers"}}

  defp validate_image_op_action(_action),
    do: {:error, {:bad_request, "action is required"}}

  defp validate_optional_node_id(nil), do: {:ok, nil}

  defp validate_optional_node_id(id) when is_binary(id) do
    trimmed = String.trim(id)

    cond do
      trimmed == "" -> {:ok, nil}
      byte_size(trimmed) <= 128 -> {:ok, trimmed}
      true -> {:error, {:bad_request, "node_id is too long"}}
    end
  end

  defp validate_optional_node_id(_id),
    do: {:error, {:bad_request, "node_id must be a string"}}

  defp run_tracked_image_op(
         group_id,
         board_id,
         _task_id,
         request_id,
         action,
         user_prompt,
         source_node_id,
         node_id,
         source_file_path,
         source_title,
         workspace,
         group_scope,
         user
       ) do
    owner_pid = SystemsRuntime.Proc.self()

    requester = %{
      "user_id" => user["id"],
      "name" => user_display_name(user),
      "avatar_url" => user_avatar_url(group_id, board_id, user)
    }

    _ =
      CommaWeb.WhiteboardAiActivity.start(
        group_id,
        board_id,
        %{
          id: request_id,
          phase: "reading",
          source_node_id: source_node_id,
          node_id: node_id,
          worker: image_op_worker(action, nil),
          action_label: image_op_action_label(action, user_prompt),
          requester: requester,
          source_kind: :image_op
        },
        owner_pid
      )

    try do
      result =
        with {:ok, source_mime, source_bytes} <- read_source_image(group_scope, source_file_path),
             {:ok, router_agent_id} <- resolve_image_op_router(workspace, group_scope),
             {:ok, image_config} <- resolve_hosted_image_config(router_agent_id, action),
             _ =
               CommaWeb.WhiteboardAiActivity.update_phase(
                 group_id,
                 board_id,
                 request_id,
                 "working",
                 %{worker: image_op_worker(action, image_config)}
               ),
             billing_owner = fetch_billing_owner(workspace),
             billing_ctx = %{
               agent_id: router_agent_id,
               session_id: "whiteboard:" <> board_id,
               tool_call_id: Jason.encode!([user["id"], request_id, action]),
               billing_context: billing_owner
             } do
          with_image_op_holds(image_op_routes(image_config), billing_ctx, fn ->
            execute_and_store_image_op(
              action,
              board_id,
              user_prompt,
              image_config,
              workspace,
              group_scope,
              router_agent_id,
              user,
              request_id,
              source_title,
              source_file_path,
              source_mime,
              source_bytes,
              billing_owner
            )
          end)
        end

      case result do
        {:ok, _stored, _mime, _layers} ->
          CommaWeb.WhiteboardAiActivity.finish(group_id, board_id, request_id, "done", owner_pid)
          result

        error ->
          CommaWeb.WhiteboardAiActivity.finish(
            group_id,
            board_id,
            request_id,
            "failed",
            owner_pid
          )

          error
      end
    rescue
      e ->
        CommaWeb.WhiteboardAiActivity.finish(
          group_id,
          board_id,
          request_id,
          "canceled",
          owner_pid
        )

        reraise e, __STACKTRACE__
    catch
      kind, reason ->
        CommaWeb.WhiteboardAiActivity.finish(
          group_id,
          board_id,
          request_id,
          "canceled",
          owner_pid
        )

        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp image_op_worker("remove_bg", _config),
    do: %{"kind" => "remove_bg", "label" => "Remove BG"}

  defp image_op_worker("upscale", _config),
    do: %{"kind" => "upscale", "label" => "Upscale"}

  defp image_op_worker("split_layers", _config),
    do: %{"kind" => "split_layers", "label" => "Split Layers"}

  defp image_op_worker("quick_edit", config) do
    %{"kind" => "image_model", "label" => format_image_model_label(config)}
  end

  defp format_image_model_label(%{"model" => model}) when is_binary(model) do
    trimmed =
      model
      |> String.trim()
      |> String.split("/")
      |> List.last()
      |> to_string()
      |> String.trim()

    if trimmed == "", do: "Image", else: String.slice(trimmed, 0, 32)
  end

  defp format_image_model_label(_), do: "Image"

  defp image_op_action_label("quick_edit", prompt) when is_binary(prompt), do: prompt
  defp image_op_action_label(_action, _prompt), do: ""

  defp authorize_task_conversation(user, session, workspace, task_conversation_id) do
    group_id = workspace.salix_group_id
    user_id = user["id"]
    owner_user_id = workspace.owner_user_id

    case Comma.Conversations.authorize_conversation_read(
           user,
           session,
           group_id,
           task_conversation_id
         ) do
      {:ok, group_scope, %{"kind" => "agent_task"}} ->
        {:ok, group_scope}

      {:ok, _group_scope, _other} ->
        {:error, :not_found}

      {:error, :forbidden} ->
        {:error, :forbidden}

      {:error, :not_found} when user_id != owner_user_id ->
        authorize_task_for_workspace_member(session, group_id, task_conversation_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp authorize_task_for_workspace_member(session, group_id, task_conversation_id) do
    with {:ok, group_scope} <- Comma.Workspaces.get_by_group(group_id),
         :ok <- Comma.Workspaces.group_session_scope(session, group_id, task_conversation_id),
         {:ok, group_scope} <- Comma.Salix.Client.impl().resolve_workspace_scope(group_scope),
         true <- SalixStore.Ids.valid_conversation_id?(task_conversation_id),
         {:ok, %{"kind" => "agent_task"}} <-
           Comma.Salix.Client.impl().get_group_conversation(group_scope, task_conversation_id) do
      {:ok, group_scope}
    else
      {:error, :forbidden} -> {:error, :forbidden}
      _ -> {:error, :not_found}
    end
  end

  defp read_source_image(group_scope, source_file_path) do
    with {:ok, fallback_mime} <- source_image_mime(source_file_path) do
      max_bytes = Comma.GroupFiles.max_upload_bytes()

      case Comma.Salix.Client.impl().read_agent_file(group_scope, source_file_path, max_bytes) do
        {:ok, <<>>} ->
          {:error, {:bad_request, "source image is empty"}}

        {:ok, bytes}
        when is_binary(bytes) and byte_size(bytes) > 0 and byte_size(bytes) <= max_bytes ->
          {:ok, detect_image_mime(bytes) || fallback_mime, bytes}

        {:ok, _bytes} ->
          {:error, :too_large}

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, :too_large} ->
          {:error, :too_large}

        {:error, reason} ->
          {:error, {:image_op_failed, reason}}
      end
    end
  end

  defp detect_image_mime(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>), do: "image/png"
  defp detect_image_mime(<<0xFF, 0xD8, 0xFF, _::binary>>), do: "image/jpeg"
  defp detect_image_mime(<<"RIFF", _::little-32, "WEBP", _::binary>>), do: "image/webp"

  defp detect_image_mime(<<version::binary-size(6), _::binary>>)
       when version in ["GIF87a", "GIF89a"],
       do: "image/gif"

  defp detect_image_mime(_), do: nil

  defp image_input_filename(source_file_path, source_mime) do
    basename = Path.basename(source_file_path)
    ext = String.downcase(Path.extname(basename))

    if mime_matches_extension?(source_mime, ext) do
      basename
    else
      stem =
        case Path.rootname(basename) do
          "" -> "image"
          root -> root
        end

      stem <> image_extension_for_mime(source_mime)
    end
  end

  defp mime_matches_extension?("image/png", ".png"), do: true
  defp mime_matches_extension?("image/jpeg", ext) when ext in [".jpg", ".jpeg"], do: true
  defp mime_matches_extension?("image/webp", ".webp"), do: true
  defp mime_matches_extension?("image/gif", ".gif"), do: true
  defp mime_matches_extension?(_, _), do: false

  defp image_extension_for_mime("image/jpeg"), do: ".jpg"
  defp image_extension_for_mime("image/webp"), do: ".webp"
  defp image_extension_for_mime("image/gif"), do: ".gif"
  defp image_extension_for_mime(_), do: ".png"

  defp source_image_mime(path) do
    case String.downcase(Path.extname(path)) do
      ".png" -> {:ok, "image/png"}
      ".jpg" -> {:ok, "image/jpeg"}
      ".jpeg" -> {:ok, "image/jpeg"}
      ".webp" -> {:ok, "image/webp"}
      ".gif" -> {:ok, "image/gif"}
      _ -> {:error, {:bad_request, "source_file_path must be a supported image"}}
    end
  end

  defp resolve_image_op_router(workspace, group_scope) do
    cond do
      is_binary(workspace.salix_router_agent_id) and workspace.salix_router_agent_id != "" ->
        {:ok, workspace.salix_router_agent_id}

      is_binary(group_scope["router_agent_id"]) and group_scope["router_agent_id"] != "" ->
        {:ok, group_scope["router_agent_id"]}

      true ->
        resolve_router(workspace.salix_group_id)
    end
  end

  defp resolve_hosted_image_config(router_agent_id, action) do
    case SalixAgent.HostedModelPolicy.for_agent(router_agent_id) do
      {:ok, policy} ->
        restricted? = SalixAgent.HostedModelPolicy.restricted?(policy)
        not_configured_error = if restricted?, do: :image_not_in_plan, else: :image_unconfigured

        case SalixAgent.MediaResolver.resolve(router_agent_id) do
          {:ok, %{} = media} ->
            effective_media = if restricted?, do: filter_tenant_media(media), else: media
            resolve_action_image_config(effective_media, action, not_configured_error)

          _ ->
            {:error, not_configured_error}
        end

      {:error, _reason} ->
        {:error, :image_unconfigured}
    end
  end

  defp filter_tenant_media(media) do
    image_config =
      case media["image_config"] do
        %{} = cfg -> if MediaBilling.tenant_funded?(cfg), do: cfg, else: %{}
        _ -> %{}
      end

    # Restricted plans use only the trusted tenant image route.
    media
    |> Map.put("image_config", image_config)
    |> Map.put("image_ops_config", %{})
  end

  defp resolve_action_image_config(media, "split_layers", not_configured_error) do
    fg_cfg = SalixAgent.MediaResolver.image_op_config(media, "split_layers_foreground")
    bg_cfg = SalixAgent.MediaResolver.image_op_config(media, "split_layers_background")

    if SalixAgent.MediaResolver.generation_configured?(fg_cfg) and
         SalixAgent.MediaResolver.generation_configured?(bg_cfg) do
      {:ok, %{foreground: fg_cfg, background: bg_cfg}}
    else
      {:error, not_configured_error}
    end
  end

  defp resolve_action_image_config(media, action, not_configured_error) do
    cfg = SalixAgent.MediaResolver.image_op_config(media, action)

    if SalixAgent.MediaResolver.generation_configured?(cfg) do
      {:ok, cfg}
    else
      {:error, not_configured_error}
    end
  end

  defp image_op_routes(%{foreground: fg, background: bg}),
    do: [{"foreground", fg}, {"background", bg}]

  defp image_op_routes(config), do: [{"image", config}]

  defp with_image_op_holds([], _ctx, run), do: run.()

  defp with_image_op_holds([{layer, config} | rest], ctx, run) do
    component = "image:" <> image_op_quality(config)
    ctx_for_layer = %{ctx | tool_call_id: Jason.encode!([ctx.tool_call_id, layer])}

    case MediaBilling.acquire(ctx_for_layer, config, "image", component, "image", 1, 180_000) do
      {:ok, %{idempotent: true}} ->
        {:error, :image_op_already_started}

      {:ok, :exempt} ->
        with_image_op_holds(rest, ctx, run)

      {:ok, job} ->
        finish_image_op(job, fn -> with_image_op_holds(rest, ctx, run) end)

      {:error, _} = error ->
        error
    end
  end

  defp finish_image_op(job, run) do
    with {:ok, _, _, _} = result <- run.(),
         :ok <- MediaBilling.settle(job, 1) do
      result
    else
      {:error, _} = error ->
        MediaBilling.fail(job)
        error
    end
  catch
    kind, reason ->
      MediaBilling.fail(job)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp image_op_quality(config) do
    case config["quality"] do
      quality when quality in ~w(low medium high) -> quality
      _ -> "medium"
    end
  end

  defp image_op_response_body(stored, output_mime, layers, action, source_node_id, task_id) do
    base =
      %{
        "file_path" => stored["path"],
        "mime_type" => output_mime,
        "name" => stored["name"],
        "size" => stored["size"],
        "action" => action,
        "source_node_id" => source_node_id,
        "task_conversation_id" => task_id
      }
      |> maybe_put_dimensions_from_map(stored)

    if is_list(layers), do: Map.put(base, "layers", layers), else: base
  end

  defp maybe_put_dimensions_from_map(map, %{"natural_w" => w, "natural_h" => h})
       when is_integer(w) and w > 0 and w <= @max_chroma_key_dimension and
              is_integer(h) and h > 0 and h <= @max_chroma_key_dimension do
    map
    |> Map.put("natural_w", w)
    |> Map.put("natural_h", h)
  end

  defp maybe_put_dimensions_from_map(map, _), do: map

  defp maybe_put_dimensions(map, bytes) when is_binary(bytes) do
    case parse_image_dimensions(bytes) do
      {:ok, w, h}
      when w > 0 and w <= @max_chroma_key_dimension and h > 0 and h <= @max_chroma_key_dimension ->
        map
        |> Map.put("natural_w", w)
        |> Map.put("natural_h", h)

      _ ->
        map
    end
  end

  @split_layers_timeout_ms 115_000

  defp execute_and_store_image_op(
         "split_layers",
         board_id,
         user_prompt,
         image_config,
         workspace,
         group_scope,
         router_agent_id,
         user,
         request_id,
         source_title,
         source_file_path,
         source_mime,
         source_bytes,
         billing_owner
       ) do
    {fg_config, bg_config} =
      case image_config do
        %{foreground: fg, background: bg} -> {fg, bg}
        single -> {single, single}
      end

    native_transparent? = SalixMedia.ImageGen.supports_transparent_background?(fg_config)

    with {:ok, fg_chroma_ffmpeg} <- preflight_chroma_key_ffmpeg(not native_transparent?) do
      source_dimensions = parse_image_dimensions(source_bytes)

      layer_specs = [
        {:foreground, "split_layers_foreground", fg_config, request_id <> ":foreground",
         fg_chroma_ffmpeg},
        {:background, "split_layers_background", bg_config, request_id <> ":background", nil}
      ]

      parallel_result =
        layer_specs
        |> SystemsClock.async_stream_nolink(
          fn {layer_key, layer_action, layer_config, layer_request_id, layer_chroma_ffmpeg} ->
            {layer_key,
             execute_image_op(
               layer_action,
               user_prompt,
               layer_config,
               workspace,
               router_agent_id,
               user,
               layer_request_id,
               source_file_path,
               source_mime,
               source_bytes,
               chroma_ffmpeg: layer_chroma_ffmpeg,
               billing_owner: billing_owner,
               source_dimensions: source_dimensions
             )}
          end,
          max_concurrency: 2,
          ordered: false,
          timeout: @split_layers_timeout_ms,
          on_timeout: :kill_task
        )
        |> Enum.reduce_while(%{}, fn
          {:ok, {layer_key, {:ok, bytes, mime}}}, acc ->
            {:cont, Map.put(acc, layer_key, {bytes, mime})}

          {:ok, {_layer_key, {:error, _} = error}}, _acc ->
            {:halt, error}

          {:exit, :timeout}, _acc ->
            {:halt, {:error, {:image_op_failed, :timeout}}}

          {:exit, reason}, _acc ->
            {:halt, {:error, {:image_op_failed, reason}}}
        end)

      with %{foreground: {fg_bytes, fg_mime}, background: {bg_bytes, bg_mime}} <- parallel_result,
           fg_display_name =
             build_image_op_filename(
               source_title,
               source_file_path,
               "split_layers_foreground",
               fg_mime
             ),
           bg_display_name =
             build_image_op_filename(
               source_title,
               source_file_path,
               "split_layers_background",
               bg_mime
             ),
           {:ok, fg_stored} <-
             Comma.GroupFiles.store(
               group_scope,
               "wb-op-#{board_id}-" <> fg_display_name,
               fg_bytes
             ),
           {:ok, bg_stored} <-
             Comma.GroupFiles.store(
               group_scope,
               "wb-op-#{board_id}-" <> bg_display_name,
               bg_bytes
             ) do
        fg_stored =
          fg_stored
          |> Map.put("name", fg_display_name)
          |> maybe_put_dimensions(fg_bytes)

        bg_stored =
          bg_stored
          |> Map.put("name", bg_display_name)
          |> maybe_put_dimensions(bg_bytes)

        layers = [
          %{
            "label" => "foreground",
            "file_path" => fg_stored["path"],
            "mime_type" => fg_mime,
            "name" => fg_stored["name"],
            "size" => fg_stored["size"]
          }
          |> maybe_put_dimensions_from_map(fg_stored),
          %{
            "label" => "background",
            "file_path" => bg_stored["path"],
            "mime_type" => bg_mime,
            "name" => bg_stored["name"],
            "size" => bg_stored["size"]
          }
          |> maybe_put_dimensions_from_map(bg_stored)
        ]

        {:ok, fg_stored, fg_mime, layers}
      else
        {:error, _} = error -> error
        other -> {:error, {:image_op_failed, other}}
      end
    end
  end

  defp execute_and_store_image_op(
         action,
         board_id,
         user_prompt,
         image_config,
         workspace,
         group_scope,
         router_agent_id,
         user,
         request_id,
         source_title,
         source_file_path,
         source_mime,
         source_bytes,
         billing_owner
       ) do
    with {:ok, output_bytes, output_mime} <-
           execute_image_op(
             action,
             user_prompt,
             image_config,
             workspace,
             router_agent_id,
             user,
             request_id,
             source_file_path,
             source_mime,
             source_bytes,
             billing_owner: billing_owner
           ),
         display_name =
           build_image_op_filename(source_title, source_file_path, action, output_mime),
         {:ok, stored} <-
           Comma.GroupFiles.store(
             group_scope,
             "wb-op-#{board_id}-" <> display_name,
             output_bytes
           ) do
      stored =
        stored
        |> Map.put("name", display_name)
        |> maybe_put_dimensions(output_bytes)

      {:ok, stored, output_mime, nil}
    end
  end

  defp fetch_billing_owner(workspace) do
    case SalixAgent.GroupContext.get(workspace.salix_group_id, workspace.salix_tenant_id) do
      {:ok, %{"billing_owner" => %{} = bo}} -> bo
      _ -> %{}
    end
  end

  defp execute_image_op(
         action,
         user_prompt,
         image_config,
         workspace,
         router_agent_id,
         user,
         request_id,
         source_file_path,
         source_mime,
         source_bytes,
         exec_opts
       ) do
    native_transparent? = SalixMedia.ImageGen.supports_transparent_background?(image_config)

    needs_chroma_key? =
      not native_transparent? and action in ["remove_bg", "split_layers_foreground"]

    source_dims =
      case Keyword.fetch(exec_opts, :source_dimensions) do
        {:ok, dims} -> dims
        :error -> parse_image_dimensions(source_bytes)
      end

    with {:ok, chroma_ffmpeg} <- resolve_chroma_key_ffmpeg(needs_chroma_key?, exec_opts),
         {:ok, gemini_upscale_size} <-
           resolve_gemini_upscale_size(action, image_config, source_dims) do
      prompt = image_op_prompt(action, user_prompt, native_transparent?)

      input_images = [
        %{
          data: source_bytes,
          mime_type: source_mime,
          filename: image_input_filename(source_file_path, source_mime),
          size: byte_size(source_bytes)
        }
      ]

      billing_context =
        Map.merge(Keyword.fetch!(exec_opts, :billing_owner), %{
          "salix_tenant_id" => workspace.salix_tenant_id,
          "entrypoint" => "whiteboard_image_op",
          "owner_user_id" => user["id"],
          "workspace_id" => workspace.id
        })

      dimension_opts =
        case source_dims do
          {:ok, width, height} ->
            base = [aspect_ratio: aspect_ratio_for_dimensions(width, height)]

            if SalixMedia.ImageGen.supports_size?(image_config),
              do: Keyword.put(base, :size, openai_size_for_dimensions(width, height)),
              else: base

          :error ->
            []
        end

      capability_opts =
        []
        |> then(fn acc ->
          if SalixMedia.ImageGen.supports_input_fidelity?(image_config),
            do: Keyword.put(acc, :input_fidelity, "high"),
            else: acc
        end)
        |> then(fn acc ->
          if native_transparent? and action in ["remove_bg", "split_layers_foreground"],
            do: Keyword.put(acc, :background, "transparent"),
            else: acc
        end)
        |> then(fn acc ->
          if is_binary(gemini_upscale_size),
            do: Keyword.put(acc, :image_size, gemini_upscale_size),
            else: acc
        end)

      output_format = image_op_output_format(action, native_transparent?, source_bytes)

      opts =
        [
          config: image_config,
          format: output_format,
          input_images: input_images,
          allow_api_key: true,
          entrypoint: "whiteboard_image_op",
          model_purpose: :image_generation,
          # The media job settles usage. The LLM seam still records provider usage.
          settlement: "record"
        ] ++ dimension_opts ++ capability_opts

      opts =
        if not MediaBilling.tenant_funded?(image_config) and
             SalixMedia.ImageGen.supports_size?(image_config),
           do: Keyword.put(opts, :quality, image_op_quality(image_config)),
           else: opts

      identity = [
        agent_id: router_agent_id,
        tenant_id: workspace.salix_tenant_id,
        round_id: "whiteboard_image_op:" <> request_id,
        billing_context: billing_context
      ]

      result = dispatch_image_op(prompt, opts, identity)

      case result do
        {:ok, %{b64: b64}} when is_binary(b64) ->
          with {:ok, bytes, output_mime} <- decode_image_op_result(b64),
               :ok <-
                 validate_gemini_upscale_output(bytes, source_dims, gemini_upscale_size) do
            maybe_chroma_key_transparency(bytes, output_mime, chroma_ffmpeg)
          end

        {:ok, %{"b64" => b64}} when is_binary(b64) ->
          with {:ok, bytes, output_mime} <- decode_image_op_result(b64),
               :ok <-
                 validate_gemini_upscale_output(bytes, source_dims, gemini_upscale_size) do
            maybe_chroma_key_transparency(bytes, output_mime, chroma_ffmpeg)
          end

        {:error, reason} ->
          {:error, {:image_op_failed, reason}}

        other ->
          {:error, {:image_op_failed, other}}
      end
    end
  end

  defp resolve_gemini_upscale_size("upscale", image_config, source_dims) do
    if SalixMedia.ImageGen.supports_image_size?(image_config) do
      case source_dims do
        {:ok, width, height} when max(width, height) >= 4096 ->
          {:error, {:bad_request, "source image is already at or above 4K upscale limit"}}

        {:ok, width, height} when max(width, height) > 1024 ->
          {:ok, "4K"}

        {:ok, _width, _height} ->
          {:ok, "2K"}

        :error ->
          {:error, {:bad_request, "could not determine source image dimensions for upscale"}}
      end
    else
      {:ok, nil}
    end
  end

  defp resolve_gemini_upscale_size(_action, _image_config, _source_dims), do: {:ok, nil}

  defp validate_gemini_upscale_output(_bytes, _source_dims, nil), do: :ok

  defp validate_gemini_upscale_output(bytes, {:ok, src_w, src_h}, _tier) do
    case parse_image_dimensions(bytes) do
      {:ok, out_w, out_h}
      when out_w >= src_w and out_h >= src_h and (out_w > src_w or out_h > src_h) ->
        :ok

      _ ->
        {:error, {:image_op_failed, :upscale_not_enlarged}}
    end
  end

  defp validate_gemini_upscale_output(_bytes, _source_dims, _tier),
    do: {:error, {:image_op_failed, :upscale_not_enlarged}}

  defp resolve_chroma_key_ffmpeg(false, _exec_opts), do: {:ok, nil}

  defp resolve_chroma_key_ffmpeg(true, exec_opts) do
    case Keyword.fetch(exec_opts, :chroma_ffmpeg) do
      {:ok, ffmpeg} when is_binary(ffmpeg) and ffmpeg != "" -> {:ok, ffmpeg}
      _ -> preflight_chroma_key_ffmpeg(true)
    end
  end

  defp preflight_chroma_key_ffmpeg(false), do: {:ok, nil}

  defp preflight_chroma_key_ffmpeg(true) do
    case find_ffmpeg() do
      {:ok, ffmpeg} -> {:ok, ffmpeg}
      {:error, _} -> {:error, {:image_op_failed, :ffmpeg_unavailable}}
    end
  end

  defp dispatch_image_op(prompt, opts, identity) do
    case SystemsRuntime.get_env(:comma_web, :whiteboard_image_op_runner) do
      runner when is_function(runner, 3) ->
        runner.(prompt, opts, identity)

      runner when is_atom(runner) and not is_nil(runner) ->
        runner.generate_image(prompt, opts, identity)

      _ ->
        SalixAgent.LLM.generate_image(prompt, opts, identity)
    end
  end

  defp image_op_output_format(action, _native_transparent?, _source_bytes)
       when action in ["remove_bg", "split_layers_foreground"],
       do: "png"

  defp image_op_output_format("split_layers_background", _native_transparent?, _source_bytes),
    do: "jpeg"

  # Only request JPEG for quick_edit/upscale when the source is provably opaque (JPEG),
  # preserving PNG for RGBA PNG, indexed PNG with tRNS, and transparent WebP inputs.
  defp image_op_output_format(_action, _native_transparent?, <<0xFF, 0xD8, _::binary>>),
    do: "jpeg"

  defp image_op_output_format(_action, _native_transparent?, _source_bytes), do: "png"

  defp decode_base64_tolerant(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, _} = ok -> ok
      :error -> Base.decode64(String.replace(b64, ~r/\s+/, ""))
    end
  end

  defp decode_image_op_result(b64) do
    with {:ok, bytes} when byte_size(bytes) > 0 <- decode_base64_tolerant(b64),
         mime when is_binary(mime) <- detect_image_mime(bytes) do
      {:ok, bytes, mime}
    else
      nil -> {:error, {:image_op_failed, :invalid_output_image}}
      _ -> {:error, {:image_op_failed, :invalid_base64}}
    end
  end

  @gemini_aspect_ratios [
    {"1:1", 1.0},
    {"4:5", 4.0 / 5.0},
    {"5:4", 5.0 / 4.0},
    {"3:4", 3.0 / 4.0},
    {"4:3", 4.0 / 3.0},
    {"2:3", 2.0 / 3.0},
    {"3:2", 3.0 / 2.0},
    {"9:16", 9.0 / 16.0},
    {"16:9", 16.0 / 9.0}
  ]

  @openai_image_sizes [
    {"1024x1024", 1.0},
    {"1024x1536", 1024.0 / 1536.0},
    {"1536x1024", 1536.0 / 1024.0}
  ]

  @doc false
  @spec parse_image_dimensions(binary()) :: {:ok, pos_integer(), pos_integer()} | :error
  def parse_image_dimensions(<<137, 80, 78, 71, 13, 10, 26, 10, _::binary>> = bytes),
    do: parse_dimensions_via_group_files("image/png", bytes)

  def parse_image_dimensions(<<0xFF, 0xD8, _::binary>> = bytes),
    do: parse_dimensions_via_group_files("image/jpeg", bytes)

  def parse_image_dimensions(<<"RIFF", _::little-32, "WEBP", _::binary>> = bytes),
    do: parse_dimensions_via_group_files("image/webp", bytes)

  def parse_image_dimensions(<<version::binary-size(6), _::binary>> = bytes)
      when version in ["GIF87a", "GIF89a"],
      do: parse_dimensions_via_group_files("image/gif", bytes)

  def parse_image_dimensions(_), do: :error

  defp parse_dimensions_via_group_files(mime, bytes) do
    case Comma.GroupFiles.image_dimensions(mime, bytes) do
      {:ok, w, h} when is_integer(w) and w > 0 and is_integer(h) and h > 0 -> {:ok, w, h}
      _ -> :error
    end
  end

  @doc false
  @spec aspect_ratio_for_dimensions(pos_integer(), pos_integer()) :: String.t()
  def aspect_ratio_for_dimensions(width, height) when width > 0 and height > 0 do
    ratio = width / height

    {best, _} =
      Enum.min_by(@gemini_aspect_ratios, fn {_label, target} ->
        abs(:math.log(ratio / target))
      end)

    best
  end

  @doc false
  @spec openai_size_for_dimensions(pos_integer(), pos_integer()) :: String.t()
  def openai_size_for_dimensions(width, height) when width > 0 and height > 0 do
    ratio = width / height

    {best, _} =
      Enum.min_by(@openai_image_sizes, fn {_label, target} ->
        abs(:math.log(ratio / target))
      end)

    best
  end

  defp maybe_chroma_key_transparency(bytes, output_mime, nil), do: {:ok, bytes, output_mime}

  defp maybe_chroma_key_transparency(bytes, output_mime, ffmpeg) when is_binary(ffmpeg) do
    with :ok <- validate_chroma_key_dimensions(bytes) do
      apply_chroma_key_ffmpeg(ffmpeg, bytes, output_mime)
    end
  end

  defp validate_chroma_key_dimensions(bytes) do
    case parse_image_dimensions(bytes) do
      {:ok, width, height}
      when width <= @max_chroma_key_dimension and height <= @max_chroma_key_dimension and
             width * height <= @max_chroma_key_pixels ->
        :ok

      {:ok, _width, _height} ->
        {:error, {:image_op_failed, :image_dimensions_exceeded}}

      :error ->
        {:error, {:image_op_failed, :invalid_output_image}}
    end
  end

  defp apply_chroma_key_ffmpeg(ffmpeg, bytes, output_mime) do
    ext =
      case output_mime do
        "image/jpeg" -> ".jpg"
        "image/webp" -> ".webp"
        "image/gif" -> ".gif"
        _ -> ".png"
      end

    with_private_tmp_dir("comma-wb-ckey-", fn dir ->
      input_path = Path.join(dir, "input" <> ext)
      output_path = Path.join(dir, "output.png")
      File.write!(input_path, bytes)

      args = [
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-protocol_whitelist",
        "file",
        "-y",
        "-i",
        input_path,
        "-frames:v",
        "1",
        "-vf",
        @chroma_key_vf,
        output_path
      ]

      with :ok <- run_port_command(ffmpeg, args, @media_normalize_timeout_ms),
           {:ok, out_bytes} when byte_size(out_bytes) > 0 <- File.read(output_path),
           "image/png" <- detect_image_mime(out_bytes) do
        {:ok, out_bytes, "image/png"}
      else
        reason ->
          Logger.warning("whiteboard chroma-key failed reason=#{inspect(reason)}")
          {:error, {:image_op_failed, {:chroma_key_failed, reason}}}
      end
    end)
  end

  defp image_op_prompt("remove_bg", _user_prompt, false),
    do:
      "Keep the exact foreground subject from the input image unchanged in position, pose, proportions, colors, lighting, hair, fur, and fine edge details. Replace only the background with a completely flat, solid, uniform pure magenta (#FF00FF) chroma-key backdrop with zero shadows, gradients, reflections, patterns, or magenta spill or tint on subject fur or edges."

  defp image_op_prompt("remove_bg", _user_prompt, true),
    do:
      "Remove the background cleanly and output a transparent PNG preserving the exact foreground subject, crisp edges, proportions, colors, and fine details without cropping or altering the subject."

  defp image_op_prompt("upscale", _user_prompt, _native_transparent?),
    do:
      "Upscale this image to high resolution with crisp, faithful fine details while preserving the exact composition, colors, typography, and subject without inventing new elements."

  defp image_op_prompt("quick_edit", user_prompt, _native_transparent?)
       when is_binary(user_prompt),
       do:
         "Edit the attached input image precisely according to the user's request. Strictly preserve the original subject's identity, pose, framing, composition, aspect ratio, lighting, and unedited details, applying only the requested change:\n" <>
           user_prompt

  defp image_op_prompt("split_layers_foreground", user_prompt, false) do
    base =
      "Isolate the exact foreground subject from the input image without changing its position, pose, proportions, colors, lighting, or fine edge details. Replace only the background with a completely flat, solid, uniform pure magenta (#FF00FF) chroma-key backdrop with zero shadows, gradients, reflections, patterns, or magenta spill or tint on subject fur or edges."

    append_extra_prompt(base, user_prompt)
  end

  defp image_op_prompt("split_layers_foreground", user_prompt, true) do
    base =
      "Separate the source image cleanly into an isolated foreground subject layer on a transparent PNG background, preserving crisp subject edges, proportions, colors, and fine details."

    append_extra_prompt(base, user_prompt)
  end

  defp image_op_prompt("split_layers_background", user_prompt, _native_transparent?) do
    base =
      "Remove the foreground subject cleanly from the source image and reconstruct a clean, seamless background-only layer preserving the exact original composition, lighting, perspective, and textures."

    append_extra_prompt(base, user_prompt)
  end

  defp image_op_prompt("split_layers", user_prompt, native_transparent?),
    do: image_op_prompt("split_layers_foreground", user_prompt, native_transparent?)

  defp build_image_op_filename(source_title, source_file_path, action, output_mime) do
    suffix =
      case action do
        "remove_bg" -> "-remove-bg"
        "upscale" -> "-upscale"
        "quick_edit" -> "-quick-edit"
        "split_layers" -> "-layer-foreground"
        "split_layers_foreground" -> "-layer-foreground"
        "split_layers_background" -> "-layer-background"
      end

    ext =
      case output_mime do
        "image/webp" -> ".webp"
        "image/jpeg" -> ".jpg"
        _ -> ".png"
      end

    raw_base =
      if is_binary(source_title) and String.trim(source_title) != "" do
        source_title
      else
        source_file_path
        |> Path.basename()
        |> strip_upload_token_prefix()
        |> Path.rootname()
      end

    sanitized =
      raw_base
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 64)
      |> case do
        "" -> "image"
        "." <> _ -> "image"
        name -> name
      end

    sanitized <> suffix <> ext
  end

  defp strip_upload_token_prefix(basename) when byte_size(basename) > 23 do
    if binary_part(basename, 22, 1) == "-" do
      binary_part(basename, 23, byte_size(basename) - 23)
    else
      basename
    end
  end

  defp strip_upload_token_prefix(basename), do: basename

  defp image_op_error(conn, {:error, {:bad_request, message}}),
    do: json(conn, 400, %{"error" => "bad_request", "message" => message})

  defp image_op_error(conn, {:error, :forbidden}),
    do: json(conn, 403, %{"error" => "forbidden"})

  defp image_op_error(conn, {:error, :image_not_in_plan}) do
    json(conn, 403, %{
      "error" => "image_not_in_plan",
      "message" =>
        "image generation is not included in your plan; connect your own Codex subscription to generate images"
    })
  end

  defp image_op_error(conn, {:error, :not_found}),
    do: json(conn, 404, %{"error" => "not_found"})

  defp image_op_error(conn, {:error, :too_large}),
    do: json(conn, 413, %{"error" => "payload_too_large"})

  defp image_op_error(conn, {:error, :file_too_large}),
    do: json(conn, 413, %{"error" => "payload_too_large"})

  defp image_op_error(conn, {:error, :insufficient_credits}),
    do: json(conn, 402, %{"error" => "insufficient_credits"})

  defp image_op_error(conn, {:error, :missing_pricing}),
    do: json(conn, 503, %{"error" => "image_pricing_unavailable"})

  defp image_op_error(conn, {:error, :image_op_already_started}),
    do: json(conn, 409, %{"error" => "image_op_already_started"})

  defp image_op_error(conn, {:error, :image_unconfigured}) do
    json(conn, 503, %{
      "error" => "image_unconfigured",
      "message" => "image generation is not configured for this workspace"
    })
  end

  defp image_op_error(conn, {:error, {:image_op_failed, reason}}) do
    Logger.warning("whiteboard image op failed reason=#{inspect(reason)}")

    json(conn, 503, %{
      "error" => "image_op_failed",
      "message" => "image operation failed"
    })
  end

  defp image_op_error(conn, {:error, reason}) do
    Logger.warning("whiteboard image op unavailable reason=#{inspect(reason)}")

    json(conn, 503, %{
      "error" => "image_op_failed",
      "message" => "image operation failed"
    })
  end

  # --- Video Export & Media Normalize Helpers

  defp validate_source_video_ext(path) do
    ext = path |> Path.extname() |> String.downcase()

    if ext in @supported_video_extensions do
      {:ok, ext}
    else
      {:error,
       {:bad_request, "source_file_path must be a supported video (.mp4, .mov, .m4v, .webm)"}}
    end
  end

  defp validate_trim_range(raw_start, raw_end) do
    start_ms = if is_nil(raw_start), do: 0, else: raw_start

    cond do
      not is_integer(start_ms) or start_ms < 0 ->
        {:error, {:bad_request, "trim_start_ms must be a non-negative integer"}}

      not is_integer(raw_end) or raw_end <= start_ms ->
        {:error, {:bad_request, "trim_end_ms must be an integer greater than trim_start_ms"}}

      raw_end - start_ms < @min_trim_span_ms ->
        {:error,
         {:bad_request, "trim duration must be at least #{@min_trim_span_ms} milliseconds"}}

      true ->
        {:ok, start_ms, raw_end}
    end
  end

  defp validate_muted(nil), do: {:ok, false}
  defp validate_muted(muted) when is_boolean(muted), do: {:ok, muted}
  defp validate_muted(_), do: {:error, {:bad_request, "muted must be a boolean"}}

  defp validate_playback_rate(nil), do: {:ok, 1.0}

  defp validate_playback_rate(rate) when is_integer(rate) or is_float(rate) do
    normalized = rate * 1.0

    if normalized in @allowed_playback_rates do
      {:ok, normalized}
    else
      {:error, {:bad_request, "playback_rate must be one of 0.5, 1.0, 1.5, 2.0"}}
    end
  end

  defp validate_playback_rate(_),
    do: {:error, {:bad_request, "playback_rate must be one of 0.5, 1.0, 1.5, 2.0"}}

  defp find_ffmpeg do
    case SystemsRuntime.get_env(:comma_web, :whiteboard_ffmpeg_path) do
      :unavailable ->
        {:error, :video_export_unavailable}

      path when is_binary(path) and path != "" ->
        {:ok, path}

      _ ->
        case System.find_executable("ffmpeg") do
          nil -> {:error, :video_export_unavailable}
          path -> {:ok, path}
        end
    end
  end

  defp open_source_video(group_scope, "/uploads/" <> upload_name) do
    max_bytes = Comma.GroupFiles.max_stream_upload_bytes()

    case Comma.GroupFiles.open_upload(group_scope, upload_name) do
      {:ok, %{size: size}} when size > max_bytes ->
        {:error, :too_large}

      {:ok, %{size: 0}} ->
        {:error, {:bad_request, "source video is empty"}}

      {:ok, upload} ->
        {:ok, upload}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp open_source_video(_group_scope, _path),
    do: {:error, {:bad_request, "source_file_path must match /uploads/<token>-<name>"}}

  defp run_video_export(
         ffmpeg,
         group_scope,
         board_id,
         upload,
         source_ext,
         source_title,
         source_file_path,
         trim_start_ms,
         trim_end_ms,
         muted,
         playback_rate
       ) do
    max_bytes = Comma.GroupFiles.max_stream_upload_bytes()

    with_private_tmp_dir("comma-wb-video-", fn dir ->
      input_path = Path.join(dir, "input" <> source_ext)
      output_path = Path.join(dir, "output.mp4")

      with :ok <- write_upload_to_file(upload, input_path, max_bytes),
           :ok <-
             transcode_video_clip(
               ffmpeg,
               input_path,
               output_path,
               trim_start_ms,
               trim_end_ms,
               muted,
               playback_rate
             ),
           {:ok, %File.Stat{size: out_size}} when out_size > 0 and out_size <= max_bytes <-
             File.stat(output_path),
           display_name = build_video_export_filename(source_title, source_file_path),
           {:ok, stored} <-
             Comma.GroupFiles.store_stream(
               group_scope,
               "wb-export-#{board_id}-" <> display_name,
               out_size,
               File.stream!(output_path, 65_536)
             ) do
        output_duration_ms = round((trim_end_ms - trim_start_ms) / playback_rate)
        {:ok, Map.put(stored, "name", display_name), output_duration_ms}
      else
        {:ok, %File.Stat{size: out_size}} when out_size > max_bytes ->
          {:error, :too_large}

        {:ok, %File.Stat{}} ->
          {:error, {:video_export_failed, :empty_output}}

        {:error, _reason} = error ->
          error
      end
    end)
  end

  defp write_upload_to_file(upload, dest_path, max_bytes) do
    with {:ok, stream} <- Comma.ConversationAttachments.stream(upload, nil) do
      {:ok, io} = File.open(dest_path, [:write, :binary])

      try do
        Enum.reduce_while(stream, 0, fn chunk, written ->
          next_written = written + byte_size(chunk)

          if next_written > max_bytes do
            {:halt, {:error, :too_large}}
          else
            :ok = IO.binwrite(io, chunk)
            {:cont, next_written}
          end
        end)
        |> case do
          {:error, _} = err -> err
          0 -> {:error, {:bad_request, "source video is empty"}}
          _written -> :ok
        end
      after
        File.close(io)
      end
    end
  end

  defp transcode_video_clip(
         ffmpeg,
         input_path,
         output_path,
         trim_start_ms,
         trim_end_ms,
         muted,
         playback_rate
       ) do
    start_s = format_seconds(trim_start_ms)
    dur_s = format_seconds(trim_end_ms - trim_start_ms)

    base_prefix = [
      "-nostdin",
      "-hide_banner",
      "-loglevel",
      "error",
      "-protocol_whitelist",
      "file"
    ]

    cond do
      playback_rate == 1.0 and not muted ->
        copy_args =
          base_prefix ++
            [
              "-ss",
              start_s,
              "-i",
              input_path,
              "-t",
              dur_s,
              "-c",
              "copy",
              "-movflags",
              "+faststart",
              "-y",
              output_path
            ]

        case run_ffmpeg_to_file(ffmpeg, copy_args, output_path, @video_export_timeout_ms) do
          :ok ->
            :ok

          {:error, :timeout} ->
            {:error, :video_export_timeout}

          {:error, _copy_failed} ->
            fallback_args =
              base_prefix ++
                [
                  "-ss",
                  start_s,
                  "-i",
                  input_path,
                  "-t",
                  dur_s,
                  "-c:v",
                  "libx264",
                  "-preset",
                  "veryfast",
                  "-crf",
                  "20",
                  "-pix_fmt",
                  "yuv420p",
                  "-c:a",
                  "aac",
                  "-movflags",
                  "+faststart",
                  "-y",
                  output_path
                ]

            wrap_video_export_result(
              run_ffmpeg_to_file(ffmpeg, fallback_args, output_path, @video_export_timeout_ms)
            )
        end

      muted ->
        vf_args =
          if playback_rate == 1.0 do
            []
          else
            ["-vf", "setpts=PTS/#{format_rate(playback_rate)}"]
          end

        args =
          base_prefix ++
            ["-ss", start_s, "-t", dur_s, "-i", input_path] ++
            vf_args ++
            [
              "-c:v",
              "libx264",
              "-preset",
              "veryfast",
              "-crf",
              "20",
              "-pix_fmt",
              "yuv420p",
              "-an",
              "-movflags",
              "+faststart",
              "-y",
              output_path
            ]

        wrap_video_export_result(
          run_ffmpeg_to_file(ffmpeg, args, output_path, @video_export_timeout_ms)
        )

      true ->
        rate_str = format_rate(playback_rate)

        with_audio_args =
          base_prefix ++
            [
              "-ss",
              start_s,
              "-t",
              dur_s,
              "-i",
              input_path,
              "-vf",
              "setpts=PTS/#{rate_str}",
              "-af",
              "atempo=#{rate_str}",
              "-c:v",
              "libx264",
              "-preset",
              "veryfast",
              "-crf",
              "20",
              "-pix_fmt",
              "yuv420p",
              "-c:a",
              "aac",
              "-movflags",
              "+faststart",
              "-y",
              output_path
            ]

        case run_ffmpeg_to_file(ffmpeg, with_audio_args, output_path, @video_export_timeout_ms) do
          :ok ->
            :ok

          {:error, :timeout} ->
            {:error, :video_export_timeout}

          {:error, _no_audio_or_filter_err} ->
            no_audio_args =
              base_prefix ++
                [
                  "-ss",
                  start_s,
                  "-t",
                  dur_s,
                  "-i",
                  input_path,
                  "-vf",
                  "setpts=PTS/#{rate_str}",
                  "-c:v",
                  "libx264",
                  "-preset",
                  "veryfast",
                  "-crf",
                  "20",
                  "-pix_fmt",
                  "yuv420p",
                  "-an",
                  "-movflags",
                  "+faststart",
                  "-y",
                  output_path
                ]

            wrap_video_export_result(
              run_ffmpeg_to_file(ffmpeg, no_audio_args, output_path, @video_export_timeout_ms)
            )
        end
    end
  end

  defp wrap_video_export_result(:ok), do: :ok
  defp wrap_video_export_result({:error, :timeout}), do: {:error, :video_export_timeout}
  defp wrap_video_export_result({:error, reason}), do: {:error, {:video_export_failed, reason}}

  defp run_ffmpeg_to_file(executable, args, output_path, timeout_ms) do
    _ = File.rm(output_path)

    with :ok <- run_port_command(executable, args, timeout_ms),
         {:ok, %File.Stat{size: size}} when size > 0 <- File.stat(output_path) do
      :ok
    else
      {:error, :timeout} -> {:error, :timeout}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :empty_output}
    end
  end

  defp format_seconds(ms) when is_integer(ms) do
    :erlang.float_to_binary(ms / 1000.0, decimals: 3)
  end

  defp format_rate(rate) when is_float(rate) do
    :erlang.float_to_binary(rate, [:compact, decimals: 2])
  end

  defp build_video_export_filename(source_title, source_file_path) do
    raw_base =
      if is_binary(source_title) and String.trim(source_title) != "" do
        source_title
      else
        source_file_path
        |> Path.basename()
        |> strip_upload_token_prefix()
        |> Path.rootname()
      end

    sanitized =
      raw_base
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 64)
      |> case do
        "" -> "video"
        "." <> _ -> "video"
        name -> name
      end

    sanitized <> "-clip.mp4"
  end

  defp detect_normalize_input(conn) do
    raw_name = conn.query_params["name"] || ""

    if not is_binary(raw_name) or byte_size(raw_name) > 255 do
      {:error, {:bad_request, "name query parameter is invalid"}}
    else
      content_type =
        conn
        |> get_req_header("content-type")
        |> List.first()
        |> normalize_content_type()

      ext = raw_name |> String.trim() |> Path.extname() |> String.downcase()

      cond do
        content_type in @heif_mimes ->
          {:ok, :heif, raw_name}

        content_type in @tiff_mimes ->
          {:ok, :tiff, raw_name}

        content_type in ["", "application/octet-stream"] and ext in @heif_extensions ->
          {:ok, :heif, raw_name}

        content_type in ["", "application/octet-stream"] and ext in @tiff_extensions ->
          {:ok, :tiff, raw_name}

        true ->
          {:error,
           {:bad_request,
            "unsupported media type; expected image/heic, image/heif, or image/tiff"}}
      end
    end
  end

  defp normalize_content_type(nil), do: ""

  defp normalize_content_type(ct) when is_binary(ct) do
    ct
    |> String.split(";", parts: 2)
    |> List.first()
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  defp read_raw_body_bounded(conn, max_bytes) do
    case Plug.Conn.read_body(conn,
           length: max_bytes + 1,
           read_length: 1_048_576,
           read_timeout: 60_000
         ) do
      {:ok, "", _conn} ->
        {:error, {:bad_request, "request body is empty"}}

      {:ok, body, _conn} when byte_size(body) > max_bytes ->
        {:error, :too_large}

      {:ok, body, conn} ->
        {:ok, body, conn}

      {:more, _partial, _conn} ->
        {:error, :too_large}

      {:error, _reason} ->
        {:error, {:bad_request, "failed to read request body"}}
    end
  end

  defp run_media_normalize(format_kind, body) do
    case SystemsRuntime.get_env(:comma_web, :whiteboard_media_normalizer) do
      runner when is_function(runner, 2) ->
        runner.(format_kind, body)

      runner when is_atom(runner) and not is_nil(runner) ->
        runner.normalize(format_kind, body)

      _ ->
        transcode_apple_image(format_kind, body)
    end
  end

  defp transcode_apple_image(:heif, body) do
    with_private_tmp_dir("comma-wb-heif-", fn dir ->
      input_path = Path.join(dir, "input.heic")
      File.write!(input_path, body)

      cond do
        exec = System.find_executable("heif-dec") ->
          output_path = Path.join(dir, "output.jpg")
          args = ["-q", "90", input_path, output_path]

          case run_port_command(exec, args, @media_normalize_timeout_ms) do
            :ok ->
              case dir |> Path.join("output*.jpg") |> Path.wildcard() |> Enum.sort() do
                [first | _] -> read_normalized_output(first, "image/jpeg")
                [] -> {:error, {:media_normalize_failed, :empty_output}}
              end

            {:error, :timeout} ->
              {:error, :media_normalize_timeout}

            {:error, reason} ->
              {:error, {:media_normalize_failed, reason}}
          end

        exec = System.find_executable("sips") ->
          output_path = Path.join(dir, "output.jpg")

          args = [
            "-s",
            "format",
            "jpeg",
            "-s",
            "formatOptions",
            "90",
            input_path,
            "--out",
            output_path
          ]

          run_normalize_command(exec, args, output_path, "image/jpeg")

        exec = System.find_executable("ffmpeg") ->
          output_path = Path.join(dir, "output.jpg")

          args = [
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-protocol_whitelist",
            "file",
            "-i",
            input_path,
            "-frames:v",
            "1",
            "-an",
            "-map_metadata",
            "-1",
            "-c:v",
            "mjpeg",
            "-q:v",
            "3",
            "-y",
            output_path
          ]

          run_normalize_command(exec, args, output_path, "image/jpeg")

        true ->
          {:error, :media_normalize_unavailable}
      end
    end)
  end

  defp transcode_apple_image(:tiff, body) do
    with_private_tmp_dir("comma-wb-tiff-", fn dir ->
      input_path = Path.join(dir, "input.tiff")
      File.write!(input_path, body)

      cond do
        exec = System.find_executable("ffmpeg") ->
          output_path = Path.join(dir, "output.png")

          args = [
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-protocol_whitelist",
            "file",
            "-f",
            "image2pipe",
            "-c:v",
            "tiff",
            "-max_pixels",
            "40000000",
            "-threads",
            "1",
            "-i",
            input_path,
            "-frames:v",
            "1",
            "-an",
            "-map_metadata",
            "-1",
            "-c:v",
            "png",
            "-y",
            output_path
          ]

          run_normalize_command(exec, args, output_path, "image/png")

        exec = System.find_executable("sips") ->
          output_path = Path.join(dir, "output.png")
          args = ["-s", "format", "png", input_path, "--out", output_path]
          run_normalize_command(exec, args, output_path, "image/png")

        true ->
          {:error, :media_normalize_unavailable}
      end
    end)
  end

  defp run_normalize_command(exec, args, output_path, out_mime) do
    case run_port_command(exec, args, @media_normalize_timeout_ms) do
      :ok -> read_normalized_output(output_path, out_mime)
      {:error, :timeout} -> {:error, :media_normalize_timeout}
      {:error, reason} -> {:error, {:media_normalize_failed, reason}}
    end
  end

  defp read_normalized_output(output_path, out_mime) do
    max_bytes = Comma.GroupFiles.max_upload_bytes()

    case File.read(output_path) do
      {:ok, bytes} when byte_size(bytes) > 0 and byte_size(bytes) <= max_bytes ->
        {:ok, bytes, out_mime}

      {:ok, bytes} when byte_size(bytes) > max_bytes ->
        {:error, :too_large}

      _ ->
        {:error, {:media_normalize_failed, :empty_output}}
    end
  end

  defp extract_image_dimensions(out_mime, out_bytes) do
    with {:ok, w, h} <- Comma.GroupFiles.image_dimensions(out_mime, out_bytes),
         true <- Comma.GroupFiles.valid_image_dimensions?(w, h) do
      {:ok, w, h}
    else
      _ -> {:error, {:media_normalize_failed, :invalid_output_image}}
    end
  end

  defp build_normalized_filename(raw_name, out_mime) do
    ext =
      case out_mime do
        "image/png" -> ".png"
        "image/webp" -> ".webp"
        _ -> ".jpg"
      end

    base =
      raw_name
      |> to_string()
      |> String.trim()
      |> Path.basename()
      |> Path.rootname()
      |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 64)
      |> case do
        "" -> "image"
        "." <> _ -> "image"
        name -> name
      end

    base <> ext
  end

  defp with_private_tmp_dir(prefix, fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        prefix <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
      )

    try do
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end

  defp run_port_command(executable, args, timeout_ms) do
    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :stderr_to_stdout, args: args]
      )

    try do
      await_port_exit(port, SystemsClock.monotonic_time(:millisecond) + timeout_ms, <<>>)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp await_port_exit(port, deadline, output) do
    remaining = max(deadline - SystemsClock.monotonic_time(:millisecond), 0)

    SystemsRuntime.Proc.receive do
      {^port, {:data, chunk}} ->
        next_output =
          if byte_size(output) < 8_192 do
            binary_part(output <> chunk, 0, min(byte_size(output) + byte_size(chunk), 8_192))
          else
            output
          end

        await_port_exit(port, deadline, next_output)

      {^port, {:exit_status, 0}} ->
        :ok

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status, String.trim(output)}}
    after
      remaining ->
        {:error, :timeout}
    end
  end

  defp media_endpoint_error(conn, {:error, {:bad_request, message}}),
    do: json(conn, 400, %{"error" => "bad_request", "message" => message})

  defp media_endpoint_error(conn, {:error, :forbidden}),
    do: json(conn, 403, %{"error" => "forbidden"})

  defp media_endpoint_error(conn, {:error, :not_found}),
    do: json(conn, 404, %{"error" => "not_found"})

  defp media_endpoint_error(conn, {:error, :too_large}),
    do: json(conn, 413, %{"error" => "payload_too_large"})

  defp media_endpoint_error(conn, {:error, :file_too_large}),
    do: json(conn, 413, %{"error" => "payload_too_large"})

  defp media_endpoint_error(conn, {:error, :video_export_unavailable}) do
    json(conn, 503, %{
      "error" => "video_export_unavailable",
      "message" => "video export is unavailable"
    })
  end

  defp media_endpoint_error(conn, {:error, :video_export_timeout}) do
    json(conn, 504, %{
      "error" => "video_export_timeout",
      "message" => "video export timed out"
    })
  end

  defp media_endpoint_error(conn, {:error, {:video_export_failed, reason}}) do
    Logger.warning("whiteboard video export failed reason=#{inspect(reason)}")

    json(conn, 503, %{
      "error" => "video_export_failed",
      "message" => "video export failed"
    })
  end

  defp media_endpoint_error(conn, {:error, :media_normalize_unavailable}) do
    json(conn, 503, %{
      "error" => "media_normalize_unavailable",
      "message" => "media normalization is unavailable"
    })
  end

  defp media_endpoint_error(conn, {:error, :media_normalize_timeout}) do
    json(conn, 504, %{
      "error" => "media_normalize_timeout",
      "message" => "media normalization timed out"
    })
  end

  defp media_endpoint_error(conn, {:error, {:media_normalize_failed, reason}}) do
    Logger.warning("whiteboard media normalize failed reason=#{inspect(reason)}")

    json(conn, 422, %{
      "error" => "media_normalize_failed",
      "message" => "failed to decode image"
    })
  end

  defp media_endpoint_error(conn, {:error, reason}) do
    Logger.warning("whiteboard media request failed reason=#{inspect(reason)}")

    json(conn, 503, %{
      "error" => "media_unavailable",
      "message" => "media operation failed"
    })
  end

  defp resolve_router(group_id) do
    case group_directory().get_group(group_id) do
      {:ok, %{"router_agent_id" => router}} when is_binary(router) -> {:ok, router}
      {:ok, _group} -> {:error, :no_router}
      {:error, reason} -> {:error, {:group, reason}}
    end
  end

  defp group_directory,
    do: SystemsRuntime.get_env(:comma_web, :whiteboard_group_directory, SalixIM.GroupDirectory)

  # --- Error responses

  defp board_error(conn, :precondition_required) do
    json(conn, 428, %{
      "error" => "precondition_required",
      "message" => "If-Match header is required"
    })
  end

  defp board_error(conn, {:revision_conflict, current_revision, current_board}) do
    json(conn, 412, %{
      "error" => "revision_conflict",
      "revision" => current_revision,
      "board" => current_board
    })
  end

  defp board_error(conn, {:bad_request, message}),
    do: json(conn, 400, %{error: "bad_request", message: message})

  defp board_error(conn, :file_too_large),
    do: json(conn, 413, %{error: "file_too_large"})

  defp board_error(conn, :forbidden),
    do: json(conn, 403, %{error: "forbidden"})

  defp board_error(conn, {:forbidden, message}),
    do: json(conn, 403, %{error: "forbidden", message: message})

  defp board_error(conn, :not_found),
    do: json(conn, 404, %{error: "not_found"})

  defp board_error(conn, :workspace_provisioning),
    do: json(conn, 409, %{error: "workspace_provisioning"})

  defp board_error(conn, :workspace_provisioning_failed),
    do: json(conn, 503, %{error: "workspace_provisioning_failed"})

  defp board_error(conn, :workspace_unavailable),
    do: json(conn, 503, %{error: "workspace_unavailable"})

  defp board_error(conn, reason) do
    Logger.warning("whiteboard request failed reason=#{inspect(reason)}")
    json(conn, 503, %{error: "whiteboard_unavailable"})
  end

  defp format_etag(revision), do: ~s("#{revision}")

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
