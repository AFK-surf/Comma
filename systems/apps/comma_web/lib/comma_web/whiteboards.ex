defmodule CommaWeb.Whiteboards do
  @moduledoc """
  HTTP endpoints for Group VFS Whiteboards and per-edit independent AI Tasks:

    * `GET /v1/comma/groups/:group_id/whiteboards`
    * `GET /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `PUT /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `DELETE /v1/comma/groups/:group_id/whiteboards/:board_id`
    * `POST /v1/comma/workspaces/:workspace_id/whiteboards/:board_id/edit-tasks`
  """

  import Plug.Conn
  require Logger

  alias Comma.Whiteboards

  @max_prompt_bytes 8_000
  @max_title_bytes 256

  # --- Board CRUD

  def list(conn, group_id) do
    with_group_access(conn, group_id, :read, fn group_scope ->
      case Whiteboards.list(group_scope) do
        {:ok, boards} ->
          conn
          |> put_resp_header("cache-control", "no-store")
          |> json(200, %{"whiteboards" => boards})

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
      body = conn.body_params || %{}
      if_match = conn |> get_req_header("if-match") |> List.first()

      case Whiteboards.put(group_scope, board_id, body["board"], if_match: if_match) do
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

  # --- Per-Edit Independent AI Task

  def start_edit_task(conn, workspace_id, board_id) do
    started = SystemsClock.monotonic_time(:millisecond)

    with_workspace_writer(conn, workspace_id, fn workspace, user ->
      body = conn.body_params || %{}

      with :ok <- validate_board_id(board_id),
           {:ok, request_id} <- validate_request_id(body["client_request_id"]),
           {:ok, action} <- validate_action(body["action"]),
           {:ok, source_node_id} <- validate_source_node_id(body["source_node_id"]),
           {:ok, source_file_path} <- validate_source_file_path(body["source_file_path"]),
           {:ok, source_title} <- validate_source_title(body["source_title"]),
           {:ok, prompt} <- validate_prompt(action, body["prompt"]),
           group = workspace.salix_group_id,
           {:ok, router} <- resolve_router(group),
           title = edit_task_title(action, source_title),
           text =
             build_edit_task_text(
               title,
               board_id,
               source_node_id,
               action,
               source_file_path,
               source_title,
               prompt
             ),
           {:ok, created} <-
             task_starter().start_from_window(
               group,
               router,
               user["id"],
               request_id,
               %{text: text}
             ) do
        Logger.info(
          "whiteboard edit task started group=#{group} action=#{action} ms=#{SystemsClock.monotonic_time(:millisecond) - started}"
        )

        json(conn, 201, %{
          "task_id" => created["conversation_id"],
          "group_id" => group,
          "board_id" => board_id,
          "source_node_id" => source_node_id,
          "action" => action,
          "title" => title
        })
      end
    end)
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
                error -> task_error(conn, error)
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

  # --- Edit Task Input Validation & Prompt Construction

  defp validate_board_id(board_id) do
    if Whiteboards.valid_board_id?(board_id),
      do: :ok,
      else: {:error, {:bad_request, "board_id is invalid"}}
  end

  defp validate_request_id(id) when is_binary(id) and byte_size(id) in 1..128, do: {:ok, id}

  defp validate_request_id(_id),
    do: {:error, {:bad_request, "client_request_id is required"}}

  defp validate_action(action) when is_binary(action) do
    if action in Whiteboards.valid_actions(),
      do: {:ok, action},
      else:
        {:error,
         {:bad_request, "action must be one of quick_edit, remove_bg, upscale, split_layers"}}
  end

  defp validate_action(_action),
    do: {:error, {:bad_request, "action is required"}}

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

  defp edit_task_title(action, source_title) do
    prefix =
      case action do
        "remove_bg" -> "移除背景"
        "upscale" -> "超清放大"
        "split_layers" -> "拆分图层"
        "quick_edit" -> "快速编辑"
      end

    if source_title == "" do
      prefix
    else
      "#{prefix} · #{source_title}"
    end
  end

  defp build_edit_task_text(
         title,
         board_id,
         source_node_id,
         action,
         source_file_path,
         source_title,
         prompt
       ) do
    instruction = action_instruction(action, prompt)

    context_tag =
      ~s(<whiteboard_edit_context board_id="#{xml_escape(board_id)}" source_node_id="#{xml_escape(source_node_id)}" action="#{xml_escape(action)}" source_title="#{xml_escape(source_title)}"/>)

    [
      title,
      "",
      instruction,
      "",
      "Source image: (workspace file: #{source_file_path})",
      ~s(Use `image.generate` with `input_image_paths: ["#{source_file_path}"]` and attach the resulting output image as a file block in your reply message.),
      "",
      context_tag
    ]
    |> Enum.join("\n")
  end

  defp action_instruction("remove_bg", extra) do
    base =
      "Remove the background from the source image and output a transparent PNG preserving crisp subject edges and fine details."

    append_extra_prompt(base, extra)
  end

  defp action_instruction("upscale", extra) do
    base =
      "Upscale the source image to high resolution (2x/4x) while preserving fidelity, textures, and sharp details."

    append_extra_prompt(base, extra)
  end

  defp action_instruction("split_layers", extra) do
    base =
      "Separate the source image into clean foreground subject and background layers, outputting each layer as an image file."

    append_extra_prompt(base, extra)
  end

  defp action_instruction("quick_edit", prompt), do: prompt

  defp append_extra_prompt(base, nil), do: base
  defp append_extra_prompt(base, extra), do: base <> "\nAdditional instructions: " <> extra

  defp xml_escape(value) when is_binary(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp resolve_router(group_id) do
    case group_directory().get_group(group_id) do
      {:ok, %{"router_agent_id" => router}} when is_binary(router) -> {:ok, router}
      {:ok, _group} -> {:error, :no_router}
      {:error, reason} -> {:error, {:group, reason}}
    end
  end

  defp task_starter,
    do: SystemsRuntime.get_env(:comma_web, :whiteboard_task_starter, SalixIM.ModelMentionTask)

  defp group_directory,
    do: SystemsRuntime.get_env(:comma_web, :whiteboard_group_directory, SalixIM.GroupDirectory)

  # --- Error responses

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

  defp task_error(conn, {:error, {:bad_request, message}}),
    do: json(conn, 400, %{error: "bad_request", message: message})

  defp task_error(conn, {:error, {:billing_unavailable, decision}}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp task_error(conn, {:error, {:task_model_selection_failed, message}}) do
    {status, body} = CommaWeb.BillingErrors.task_model_selection_response(message)
    json(conn, status, body)
  end

  defp task_error(conn, {:error, {:model, :model_not_allowed_by_org}}),
    do: json(conn, 403, %{error: "model_not_allowed_by_org"})

  defp task_error(conn, {:error, reason}) do
    case SalixIM.ModelMentionTask.refusal_message(reason) do
      {:ok, message} ->
        Logger.info("whiteboard edit task refused reason=#{inspect(reason)}")
        json(conn, 409, %{error: "refused", message: message})

      :error ->
        Logger.warning("whiteboard edit task failed reason=#{inspect(reason)}")
        json(conn, 503, %{error: "task_unavailable"})
    end
  end

  defp format_etag(revision), do: ~s("#{revision}")

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
