defmodule SalixAgent.CollaborationPolicy do
  @moduledoc """
  Fail-closed tool allowlist for the Worker of a Collaborative Task.

  A Collaborative Task is hosted in one person's Group and shared with people
  who are not members of it. Its Worker is an Agent of its own (`purpose`
  `collaboration_worker`), not the Group's Task agent: it has no memory of the
  host's other work, and it reaches nothing of the Group. It cannot read or
  write the Group's files, memory, Drive, browser sign-ins, connected accounts,
  MCP servers, stations or other conversations, and it cannot address other
  Agents. It works with what the members write in the Task and with the public
  web, and replies in its own Task (`im_api.internal.send_message` takes only
  a Conversation the Agent is a participant of). New tools stay unavailable to it until this list names them.

  A Collaborative Task that a Team Workspace starts has a Worker with the
  purpose `team_collaboration_worker` (`:team_restricted`). It has the same
  allowlist and, in addition, reads (never writes) the organization's `/org`
  Drive: `fs.read_file`, `fs.stat_file` and `fs.list_files` under `/org`. The
  Organization Drive mount refuses every write by this Worker as well
  (`SalixAgent.OrganizationDriveMount`), and it authorizes a read only for a
  live member of the organization (`CommaWeb.TeamOrganizationDriveAccess`).
  It reaches nothing personal of any person in the Task, the host included:
  no Comma Drive, memory, connected account (no GitHub repository or Mini App
  work, whoever asks), station, device or computer.

  `SalixAgent.AgentControl` keeps the purpose immutable, so the purpose selects
  this policy for every round and every tool call of the Agent.
  """

  @purpose "collaboration_worker"
  @team_purpose "team_collaboration_worker"
  @sandbox_purpose "collaboration_sandbox_worker"
  @worker_policies [:restricted, :team_restricted]

  @allowed ~w(
    help
    tool_call.get_result
    tool_call.get_status
    tool_call.cancel
    web.search
    web.read_pages
    question.request
    ui.create
    im_api.internal.send_message
    im_api.internal.task.create
    im_api.internal.apps.create
    loop.sdk
    loop.build
    loop.create
    loop.get
    loop.pause
    loop.resume
    loop.delete
    fs.read_file
    fs.write_file
    fs.edit_file
    fs.list_files
    fs.stat_file
    fs.delete_file
    fs.copy_file
    fs.move_file
  )

  # Fail-closed allowlist for the Task agent of a Collaborative Task's sandbox
  # sub-tasks (`purpose: "collaboration_sandbox_worker"`). Sandbox containers
  # receive attached files via `task.put`/`task.file` and return outputs via
  # `task.post`/`task.posted_file`; callback Salix tools stay strictly limited
  # to public web search/read and tool status helpers — no Salix VFS (`fs.*`),
  # no IM APIs (`im_api.*`), no Loops, no Memory, no MCP, no host `env.*`.
  @sandbox_allowed ~w(
    help
    tool_call.get_result
    tool_call.get_status
    tool_call.cancel
    web.search
    web.read_pages
  )

  # The Task's own folder in the Worker's workspace: the Worker is an Agent of
  # this Task alone, so its workspace holds nothing of the host's. The mounts
  # the file tools also reach (`/drive`, the host's Comma Drive, and the
  # `/.runtime` projections) stay out: writes stay in `/task/`, while
  # `/.conversation-attachments/` is read-only so the Worker can inspect and
  # copy files returned by its own sandbox sub-tasks into `/task/`.
  # `/task/<task>/imports/` holds the snapshots people import into the Task
  # (a GitHub repository's tarball and its metadata, a Feishu or Lark
  # document's Markdown): the Worker reads them and
  # passes them to sandbox sub-tasks, and never writes, moves or deletes them.
  @task_root "/task/"
  @imports_folder "imports"
  @attachments_root "/.conversation-attachments/"
  @max_task_create_files 20
  @path_args ~w(path prefix from to)

  # A Team Collaborative Task's Worker uses no one's GitHub account, the
  # host's included: no Mini App creation, and (`allowed_call?/3`) no sub-task
  # with a `repo` or a `mini_app`.
  @team_allowed @allowed -- ~w(im_api.internal.apps.create)

  # A Team Collaborative Task's Worker reads the organization's Drive here.
  @org_prefix "/org"
  @org_reads ~w(fs.read_file fs.stat_file fs.list_files)

  @doc "The purpose that marks a Collaborative Task's Worker."
  def purpose, do: @purpose

  @doc "The purpose that marks the Worker of a Collaborative Task a Team Workspace started."
  def team_purpose, do: @team_purpose

  @doc "The purpose that marks a Collaborative Task Group's sandbox sub-task Worker."
  def sandbox_purpose, do: @sandbox_purpose

  @doc "The read-only folder where incoming sub-task attachments are materialized."
  def attachments_root, do: @attachments_root

  def collaboration_purpose?(purpose),
    do: purpose in [@purpose, @team_purpose, @sandbox_purpose]

  def policy_for_purpose(@purpose), do: :restricted
  def policy_for_purpose(@team_purpose), do: :team_restricted
  def policy_for_purpose(@sandbox_purpose), do: :sandbox_restricted
  def policy_for_purpose(_purpose), do: :ordinary

  def allowed_tool?(ctx, name) do
    case policy(ctx) do
      :restricted -> to_string(name || "") in @allowed
      :team_restricted -> to_string(name || "") in @team_allowed
      :sandbox_restricted -> to_string(name || "") in @sandbox_allowed
      :ordinary -> true
      :unresolved -> false
    end
  end

  @doc "The folder a Collaborative Task's Worker reads and writes files in."
  def task_root, do: @task_root

  @doc "The read-only folder of a Task's imported snapshots: `/task/<task>/imports/`."
  def imports_folder(task_id) when is_binary(task_id),
    do: @task_root <> task_id <> "/" <> @imports_folder <> "/"

  @doc """
  Whether `path` is in a Task's imports folder (`/task/<task>/imports/` or
  under it), which a Collaborative Task's Worker only reads.
  """
  def import_path?(path) when is_binary(path) do
    # Empty and `.` segments name the same folder to a reader that collapses them.
    case path |> String.split("/") |> Enum.reject(&(&1 in ["", "."])) do
      ["task", _task, @imports_folder | _rest] -> String.starts_with?(path, "/")
      _other -> false
    end
  end

  def import_path?(_path), do: false

  @doc """
  Whether a call's arguments stay where the round may reach: a Collaborative
  Task's Worker keeps file writes in `task_root/0`, may read/stat or copy from
  `attachments_root/0` into `task_root/0`, never writes, moves or deletes in a
  Task's imports folder (`import_path?/1`), may attach only `task_root/0` files
  to sandbox sub-tasks, and may send only `task_root/0` or `attachments_root/0`
  attachments. A Team Collaborative Task's Worker may also read, stat and list
  under `/org`, and makes no sub-task with a `repo` or a `mini_app`. A
  Collaborative Task sandbox Worker stays on its minimal public allowlist.
  Any other round passes.
  """
  def allowed_call?(ctx, name, args) do
    name = to_string(name || "")

    case policy(ctx) do
      :ordinary ->
        true

      :sandbox_restricted ->
        is_map(args) and name in @sandbox_allowed

      policy when policy in @worker_policies ->
        cond do
          not is_map(args) ->
            false

          policy == :team_restricted and org_read?(name, args) ->
            true

          policy == :team_restricted and not allowed_tool?(ctx, name) ->
            false

          String.starts_with?(name, "fs.") ->
            task_paths?(name, args)

          policy == :team_restricted and name == "im_api.internal.task.create" ->
            is_nil(arg_value(args, "repo")) and is_nil(arg_value(args, "mini_app")) and
              allowed_task_create_args?(args)

          name == "im_api.internal.task.create" ->
            allowed_task_create_args?(args)

          name == "im_api.internal.send_message" ->
            allowed_send_message_args?(args)

          true ->
            true
        end

      :unresolved ->
        false
    end
  end

  # A read-only call that names `/org` or a path under it. Every other file
  # call, writes into `/org` included, keeps to the Task's own folders.
  defp org_read?(name, args) when name in @org_reads do
    key = if name == "fs.list_files", do: "prefix", else: "path"

    Enum.all?(@path_args -- [key], &(arg_value(args, &1) == nil)) and
      org_path?(arg_value(args, key))
  end

  defp org_read?(_name, _args), do: false

  @doc """
  Whether `path` is `/org` or a path under it, with no `.` or `..` segment,
  no empty segment, no backslash and no NUL.
  """
  def org_path?(path) when is_binary(path) do
    path = String.trim_trailing(path, "/")

    cond do
      path == @org_prefix ->
        true

      String.starts_with?(path, @org_prefix <> "/") and String.valid?(path) and
          not String.contains?(path, ["\\", <<0>>]) ->
        path
        |> binary_part(5, byte_size(path) - 5)
        |> String.split("/")
        |> Enum.all?(&(&1 not in ["", ".", ".."]))

      true ->
        false
    end
  end

  def org_path?(_path), do: false

  defp task_paths?("fs.read_file", args), do: readable_path?(arg_value(args, "path"))
  defp task_paths?("fs.stat_file", args), do: readable_path?(arg_value(args, "path"))

  defp task_paths?("fs.copy_file", args) do
    readable_path?(arg_value(args, "from")) and writable_path?(arg_value(args, "to"))
  end

  defp task_paths?("fs.list_files", args), do: task_paths?(:read, "fs.list_files", args)

  defp task_paths?(name, args), do: task_paths?(:write, name, args)

  defp task_paths?(access, name, args) do
    paths = for key <- @path_args, Map.has_key?(args, key), do: args[key]
    allowed? = if access == :write, do: &writable_path?/1, else: &task_path?/1

    # Listing names its folder: an empty prefix would list every mount.
    required =
      case name do
        "fs.list_files" -> ["prefix"]
        "fs.move_file" -> ["from", "to"]
        _other -> []
      end

    Enum.all?(required, &Map.has_key?(args, &1)) and paths != [] and
      Enum.all?(paths, allowed?)
  end

  defp allowed_task_create_args?(args) do
    case arg_value(args, "files") do
      nil ->
        true

      files when is_list(files) and length(files) <= @max_task_create_files ->
        Enum.all?(files, &task_path?/1)

      _other ->
        false
    end
  end

  defp allowed_send_message_args?(args) do
    case arg_value(args, "content") do
      blocks when is_list(blocks) -> Enum.all?(blocks, &allowed_send_block?/1)
      _other -> true
    end
  end

  defp allowed_send_block?(block) when is_map(block) do
    path =
      case arg_value(block, "path") do
        value when is_binary(value) and value != "" ->
          String.trim(value)

        _ ->
          case arg_value(block, "file_ref") do
            ref when is_map(ref) ->
              if arg_value(ref, "environment_id") == "vfs",
                do: arg_value(ref, "path") |> to_string() |> String.trim(),
                else: ""

            _ ->
              ""
          end
      end

    path == "" or readable_path?(path)
  end

  defp allowed_send_block?(_block), do: true

  defp readable_path?(path), do: task_path?(path) or attachment_path?(path)

  defp task_path?(path) when is_binary(path), do: safe_prefixed_path?(path, @task_root)
  defp task_path?(_path), do: false

  # A write names neither the imports folder (`/task/<task>/imports`) nor
  # anything under it.
  defp writable_path?(path) when is_binary(path),
    do: task_path?(path) and not import_path?(path)

  defp writable_path?(_path), do: false

  defp attachment_path?(path) when is_binary(path),
    do: safe_prefixed_path?(path, @attachments_root)

  defp attachment_path?(_path), do: false

  defp safe_prefixed_path?(path, prefix) do
    String.starts_with?(path, prefix) and not String.contains?(path, ["\\", <<0>>]) and
      not Enum.member?(String.split(path, "/"), "..")
  end

  defp arg_value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_atom(key))
    end
  end

  def allowed_disclosure?(ctx, candidate) when is_map(candidate),
    do: allowed_tool?(ctx, candidate["name"])

  @doc """
  Checks both the allowlist/argument rules and host-only mutations for a
  Collaborative Task's Worker:

  - Repo-less, non-Mini-App sandbox sub-tasks (`im_api.internal.task.create`
    without `repo` or `mini_app`) are allowed for all active members and guests
    (billed to the host, no GitHub credentials).
  - Coding sub-tasks with `repo`, Mini App build sub-tasks with `mini_app`,
    and `im_api.internal.apps.create` remain strictly host-only.

  Returns `:ok`, `{:error, :blocked}`, or `{:error, message}` for a polite
  host-only refusal.
  """
  def authorize_call(ctx, name, args) do
    name = to_string(name || "")

    cond do
      not allowed_tool?(ctx, name) or not allowed_call?(ctx, name, args) ->
        {:error, :blocked}

      restricted?(ctx) and not host_command?(ctx) ->
        case host_only_action(name, args) do
          nil -> :ok
          action -> {:error, host_only_message(action)}
        end

      true ->
        :ok
    end
  end

  defp host_only_action("im_api.internal.apps.create", _args), do: "create Mini Apps"

  defp host_only_action("im_api.internal.task.create", args) when is_map(args) do
    cond do
      not is_nil(arg_value(args, "repo")) ->
        "run coding tasks against a GitHub repository or open pull requests"

      not is_nil(arg_value(args, "mini_app")) ->
        "build or deploy Mini Apps"

      true ->
        nil
    end
  end

  defp host_only_action(_name, _args), do: nil

  @doc "Whether a Collaborative Task's Worker round was started by its host."
  def host_command?(ctx) do
    if restricted?(ctx) do
      mod = SystemsRuntime.get_env(:salix_agent, :collaboration_command_mod)
      is_atom(mod) and mod != nil and mod.host_command?(ctx) == true
    else
      true
    end
  end

  @doc """
  Raises unless a Collaborative Task's Worker round was started by its host:
  a Loop runs on the host's credits until stopped, so only the host starts,
  changes or ends one. Any other round passes. With no authority configured,
  a Collaborative Task's Worker changes no Loop.
  """
  def host_command!(ctx) do
    unless host_command?(ctx) do
      raise "Only the host of this Task together can start, change or stop its Loop. " <>
              "Ask the host to directly mention @Comma or reply to you in the Task to confirm; when the host asks you, do it then."
    end

    :ok
  end

  @doc """
  Raises with a polite host-only message naming `action` unless a Collaborative
  Task's Worker round was started by its host.
  """
  def host_command!(ctx, action) when is_binary(action) do
    unless host_command?(ctx) do
      raise host_only_message(action)
    end

    :ok
  end

  defp host_only_message(action) do
    "Only the host of this Collaborative Task can #{action}. " <>
      "Members may discuss and review results; ask the host to directly mention @Comma or reply to you in this Task to confirm."
  end

  @doc "Whether this round runs a Collaborative Task's Worker or sandbox sub-task Worker."
  def restricted?(ctx), do: policy(ctx) in [:restricted, :team_restricted, :sandbox_restricted]

  @doc "Whether this round runs the Worker of a Collaborative Task a Team Workspace started."
  def team?(ctx), do: policy(ctx) == :team_restricted

  @doc """
  Whether this round may read the Organization Drive (`/org`): an ordinary
  round, as before, or a Team Collaborative Task's Worker. No other
  Collaborative Task round reads it.
  """
  def organization_read?(ctx), do: policy(ctx) in [:ordinary, :team_restricted]

  @doc """
  Whether this round may write, edit or delete in the Organization Drive:
  never in a Collaborative Task, whatever the tool.
  """
  def organization_write?(ctx), do: policy(ctx) == :ordinary

  defp policy(ctx) when is_map(ctx) do
    explicit = value(ctx, :collaboration_policy)
    disclosed = nested_value(ctx, :tool_disclosure, :collaboration_policy)

    case explicit || disclosed do
      value when value in [:restricted, "restricted"] -> :restricted
      value when value in [:team_restricted, "team_restricted"] -> :team_restricted
      value when value in [:sandbox_restricted, "sandbox_restricted"] -> :sandbox_restricted
      value when value in [:ordinary, "ordinary"] -> :ordinary
      nil -> :ordinary
      _ -> :unresolved
    end
  end

  defp policy(_ctx), do: :ordinary

  defp value(map, key), do: Map.get(map, key) || Map.get(map, to_string(key))

  defp nested_value(map, parent_key, child_key) do
    case value(map, parent_key) do
      nested when is_map(nested) -> value(nested, child_key)
      _ -> nil
    end
  end
end
