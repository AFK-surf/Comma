defmodule CommaWeb.CollaborationDocImports do
  @moduledoc """
  Read-only snapshots of Feishu or Lark documents in a Team Workspace's Task
  together.

    * `POST /v1/comma/collaborations/:group_id/:task_id/doc-imports` `{url}`:
      the host or an active member copies the Docx document at `url` (a
      `/docx/` link, or a `/wiki/` link of a node that holds a Docx document)
      into the Task's read-only imports folder
      (`SalixAgent.CollaborationPolicy.imports_folder/1`) as
      `doc-<provider>-<doc_token>.md`. The link's host names the provider:
      `feishu.cn` and `larkoffice.com` are Feishu, `larksuite.com` is Lark;
      any other link is `400` `invalid_doc_url` and no request leaves. The
      document is read only with the person's own sign-in of their own Team
      Workspace (`Credentials`): its `<provider>-member` binding, owned by them
      and made with the organization's app. Never with the app's tenant token,
      the host's sign-in or another member's. The file is a YAML front matter
      the server writes (`kind: "doc_snapshot"`, `provider`, `doc_token`,
      `source_url`, `title`, `revision_id`, `imported_by`, `imported_at`), then
      the document's Markdown, at most `SalixStore.Blob.max_bytes/0` in all,
      without its embedded images. The person's own Message in the Task names
      the file, never the document's title. Importing the same document again refreshes it, with the
      sign-in of the person who imports it now. Answers `201` with the front
      matter and `path`.
    * `DELETE …/doc-imports/:slug` (`<provider>-<doc_token>`): the person who
      imported the snapshot last, or the host, removes it.

  Answers `404` to anyone who cannot reach the Task, `403` for a personal
  Workspace's Task, a person with no Team Workspace of its organization, or a
  removal by someone else, `409` `task_closed` for an import into a closed
  Task (a removal still works there), `403` `doc_scope_missing` when the
  sign-in lacks a scope the read needs, `409`
  `feishu_not_connected` / `lark_not_connected` (or
  `…_reauthorization_required`) without a usable sign-in of the person's own,
  `422` `unsupported_doc_type` for what is not a Docx document, and `413`
  `doc_too_large`.
  """

  import Plug.Conn

  require Logger

  alias SalixAgent.{AgentWorkspace, CollaborationPolicy, Workspace}
  alias SalixIM.Provider.LarkSuite.Docs

  @slug ~r/\A(feishu|lark)-([A-Za-z0-9_-]{8,64})\z/

  @doc "The most bytes one snapshot file holds, front matter included."
  def max_bytes, do: SalixStore.Blob.max_bytes()

  def import(conn, group_id, task_id) do
    run(conn, fn user, session ->
      with {:ok, url, region} <- params(body(conn)),
           {:ok, scope} <- scope(user, session, group_id, task_id),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           {:ok, token} <- credentials().token(region.provider, scope.importer, user["id"]),
           {:ok, doc} <- snapshot(region, token, url),
           meta = front_matter(doc, url, user),
           file = render(meta, doc["content"]),
           :ok <- within_limit(file),
           path = doc_path(task_id, region.provider, doc["doc_token"]),
           refreshed? = match?({:ok, _}, AgentWorkspace.stat(worker, path)),
           # The person may have left, or the Task closed, while it was read.
           {:ok, _scope} <- scope(user, session, group_id, task_id),
           {:ok, _file} <- Workspace.write(worker, path, file, idempotency_key: request_id()) do
        announce(user, session, group_id, task_id, announcement(meta, refreshed?), [
          %{"name" => Path.basename(path), "path" => path}
        ])

        {:ok, 201, Map.put(meta, "path", path)}
      end
    end)
  end

  def remove(conn, group_id, task_id, slug) do
    run(conn, fn user, session ->
      with {:ok, provider, doc_token} <- valid_slug(slug),
           {:ok, scope} <- scope(user, session, group_id, task_id, require_open: false),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           path = doc_path(task_id, provider, doc_token),
           {:ok, meta} <- read_front_matter(worker, path),
           :ok <- may_remove(scope, meta, user),
           {:ok, _} <- Workspace.delete(worker, path, idempotency_key: request_id()) do
        announce(user, session, group_id, task_id, removed_text(provider, path), [])
        {:ok, 200, %{"removed" => true}}
      end
    end)
  end

  # Read with the person's token alone; a refused token is theirs to renew.
  defp snapshot(region, token, url) do
    case Docs.snapshot(region, token, url) do
      {:error, :reauthorization_required} ->
        {:error,
         if(region.provider == "lark",
           do: :lark_reauthorization_required,
           else: :feishu_reauthorization_required
         )}

      result ->
        result
    end
  end

  defp scope(user, session, group_id, task_id, opts \\ []),
    do: Comma.Collaborations.team_import_scope(user, session, group_id, task_id, opts)

  # --- Input

  defp params(%{"url" => url}) when is_binary(url) do
    url = String.trim(url)

    case Docs.snapshot_region(url) do
      {:ok, region} -> {:ok, url, region}
      {:error, :invalid_doc_url} -> {:error, :invalid_doc_url}
    end
  end

  defp params(_body), do: {:error, {:bad_request, "url is required"}}

  defp valid_slug(slug) when is_binary(slug) do
    case Regex.run(@slug, slug) do
      [_, provider, doc_token] -> {:ok, provider, doc_token}
      _ -> {:error, :not_found}
    end
  end

  defp valid_slug(_slug), do: {:error, :not_found}

  defp doc_path(task_id, provider, doc_token),
    do:
      CollaborationPolicy.imports_folder(task_id) <>
        "doc-" <> provider <> "-" <> doc_token <> ".md"

  # --- The file

  defp front_matter(doc, url, user) do
    %{
      "kind" => "doc_snapshot",
      "provider" => doc["provider"],
      "doc_token" => doc["doc_token"],
      "source_url" => source_url(url),
      "title" => doc["title"] |> to_string() |> String.replace(~r/\p{Cc}+/u, " "),
      "revision_id" => doc["revision_id"],
      "imported_by" => user["id"],
      "imported_at" =>
        SystemsClock.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  @front_matter_keys ~w(kind provider doc_token source_url title revision_id imported_by imported_at)

  # Each value is one JSON scalar, which YAML reads as the same value: a
  # title or link cannot end the front matter or add a key.
  defp render(meta, content) do
    lines = for key <- @front_matter_keys, do: key <> ": " <> yaml_value(meta[key])
    Enum.join(["---" | lines] ++ ["---", "", content], "\n")
  end

  defp yaml_value(value) when is_binary(value) or is_integer(value) or is_nil(value),
    do: Jason.encode!(value)

  defp yaml_value(value), do: value |> to_string() |> Jason.encode!()

  # The link without its query or fragment, which can carry a share code.
  defp source_url(url) do
    uri = URI.parse(url)
    URI.to_string(%URI{scheme: uri.scheme, host: uri.host, path: uri.path})
  end

  defp within_limit(file) do
    if byte_size(file) <= max_bytes(), do: :ok, else: {:error, :too_large}
  end

  defp read_front_matter(worker, path) do
    with {:ok, body} <- Workspace.read(worker, path),
         ["---", rest] <- String.split(body, "\n", parts: 2),
         [header, _content] <- String.split(rest, "\n---\n", parts: 2) do
      {:ok,
       header
       |> String.split("\n")
       |> Enum.reduce(%{}, fn line, acc ->
         with [key, value] <- String.split(line, ": ", parts: 2),
              true <- key in @front_matter_keys,
              {:ok, value} <- Jason.decode(value) do
           Map.put(acc, key, value)
         else
           _ -> acc
         end
       end)}
    else
      _ -> {:error, :not_found}
    end
  end

  defp may_remove(%{host?: true}, _meta, _user), do: :ok
  defp may_remove(_scope, %{"imported_by" => id}, %{"id" => id}) when is_binary(id), do: :ok
  defp may_remove(_scope, _meta, _user), do: {:error, :forbidden}

  # A Task together's own Worker: its workspace holds the Task's folder.
  defp task_worker(workspace, task_id) do
    case SalixIM.Conversations.get_group_conversation_record(
           workspace["default_group_id"],
           task_id
         ) do
      {:ok,
       %{
         "kind" => "agent_task",
         "metadata" => %{"collaboration" => %{}},
         "task_worker_agent_id" => worker
       }}
      when is_binary(worker) and worker != "" ->
        {:ok, worker}

      _other ->
        {:error, :not_found}
    end
  end

  defp request_id,
    do: "doc-import-" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)

  # --- Announcement

  # The person's own Message in the Task: everyone in it reads it, and its
  # Worker learns of the snapshot. The snapshot is kept whether or not it goes.
  defp announce(user, session, group_id, task_id, text, files) do
    with {:error, reason} <-
           Comma.CollaborationForwards.post(
             user,
             session,
             group_id,
             task_id,
             text,
             files,
             request_id()
           ) do
      Logger.warning("doc snapshot announcement not sent reason=#{inspect(reason)}")
    end

    :ok
  end

  # The text names no title: a document's editors write its title, and a
  # host's Message is a Task command, so an `@Comma` in it would wake the
  # Worker as the host. The title is in the file.
  defp announcement(meta, refreshed?) do
    verb = if refreshed?, do: "Refreshed", else: "Imported"
    "#{verb} a read-only snapshot of a #{product(meta["provider"])} document."
  end

  defp removed_text(provider, path),
    do: "Removed the read-only snapshot of a #{product(provider)} document: #{path}."

  defp product("lark"), do: "Lark"
  defp product(_feishu), do: "Feishu"

  # --- HTTP

  defp credentials,
    do: SystemsRuntime.get_env(:comma_web, :collaboration_doc_credentials, __MODULE__.Credentials)

  defp run(conn, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case fun.(user, session) do
          {:ok, status, body} -> json(conn, status, body)
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp error(conn, {:bad_request, message}), do: json(conn, 400, %{error: message})
  defp error(conn, :invalid_doc_url), do: json(conn, 400, %{error: "invalid_doc_url"})
  defp error(conn, :forbidden), do: json(conn, 403, %{error: "forbidden"})
  defp error(conn, {:conflict, code}), do: json(conn, 409, %{error: code})

  defp error(conn, reason) when reason in [:not_found, :workspace_not_found],
    do: json(conn, 404, %{error: "not_found"})

  defp error(conn, reason)
       when reason in [
              :feishu_not_connected,
              :lark_not_connected,
              :feishu_reauthorization_required,
              :lark_reauthorization_required
            ],
       do: json(conn, 409, %{error: to_string(reason)})

  defp error(conn, :unsupported_doc_type),
    do:
      json(conn, 422, %{
        error: "unsupported_doc_type",
        message:
          "Only Feishu or Lark documents (Docx) and wiki pages that hold one can be imported."
      })

  defp error(conn, :doc_not_found), do: json(conn, 422, %{error: "doc_not_found"})
  defp error(conn, :doc_access_denied), do: json(conn, 403, %{error: "doc_access_denied"})

  defp error(conn, {:doc_scope_missing, scope}),
    do: json(conn, 403, %{error: "doc_scope_missing", scope: scope})

  defp error(conn, :too_large),
    do: json(conn, 413, %{error: "doc_too_large", limit_bytes: max_bytes()})

  defp error(conn, {:billing_unavailable, decision}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, {:provider, _message}), do: json(conn, 502, %{error: "doc_fetch_failed"})

  defp error(conn, reason) do
    Logger.warning("doc snapshot failed reason=#{inspect(reason)}")
    json(conn, 503, %{error: "collaborations_unavailable"})
  end

  defp body(conn) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> %{}
      params when is_map(params) -> params
      _ -> %{}
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defmodule Credentials do
    @moduledoc """
    The person's own Feishu or Lark user access token in their own Team
    Workspace's Group: its `<provider>-member` binding, owned by them
    (`{:comma_user, user_id}`) and made with the organization's app
    (`app_source` kind `tenant_oauth_app`), refreshed by
    `Salix.Bindings.MCPCredentials`. Reads no other Group and falls back to no
    other identity: without one it is `:<provider>_not_connected`, and a
    sign-in that must be renewed is `:<provider>_reauthorization_required`.
    """

    alias Salix.Control.OAuthBindings

    def token(provider, %{"salix_tenant_id" => tenant, "salix_group_id" => group}, user_id)
        when provider in ~w(feishu lark) and is_binary(tenant) and is_binary(group) and
               is_binary(user_id) do
      owner = SalixAgent.Principal.encode!({:comma_user, user_id})

      with {:ok, binding} <- member_binding(group, provider),
           true <- binding["owner"] == owner and binding["enabled"] != false,
           {:ok, connection} <- SalixStore.OAuth.get(binding["connection_id"]),
           true <- organization_grant?(connection, tenant, provider, owner),
           :ok <- active(connection, provider),
           {:ok, %{"TOKEN" => token}} when is_binary(token) and token != "" <-
             Salix.Bindings.MCPCredentials.resolve_internal(%{
               "tenant_id" => tenant,
               "group_id" => group,
               "owner" => owner,
               "oauth_binding_refs" => %{
                 "TOKEN" => %{
                   "binding_id" => binding["binding_id"],
                   "provider" => provider,
                   "credential" => "access_token",
                   "expected_connection_id" => binding["connection_id"]
                 }
               }
             }) do
        {:ok, token}
      else
        {:error, {:missing_oauth, reason}} ->
          if reason |> to_string() |> String.contains?("authoriz"),
            do: {:error, reauthorization(provider)},
            else: {:error, not_connected(provider)}

        {:error, reason}
        when reason in [:feishu_reauthorization_required, :lark_reauthorization_required] ->
          {:error, reason}

        _other ->
          {:error, not_connected(provider)}
      end
    end

    def token(provider, _importer, _user_id), do: {:error, not_connected(provider)}

    defp member_binding(group, provider) do
      alias_name = provider <> "-member"

      case Enum.find(
             OAuthBindings.list(group),
             &(&1["provider"] == provider and &1["alias"] == alias_name)
           ) do
        nil -> {:error, not_connected(provider)}
        binding -> {:ok, binding}
      end
    end

    defp organization_grant?(connection, tenant, provider, owner) do
      connection["tenant"] == tenant and connection["provider"] == provider and
        connection["owner"] == owner and
        match?(%{"kind" => "tenant_oauth_app"}, connection["app_source"])
    end

    defp active(%{"status" => status}, provider)
         when status in ["reauthorization_required", "revoked"],
         do: {:error, reauthorization(provider)}

    defp active(_connection, _provider), do: :ok

    defp not_connected("feishu"), do: :feishu_not_connected
    defp not_connected(_lark), do: :lark_not_connected

    defp reauthorization("feishu"), do: :feishu_reauthorization_required
    defp reauthorization(_lark), do: :lark_reauthorization_required
  end
end
